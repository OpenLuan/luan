-- mcp_client_git.lua: Built-in Git MCP client
-- Provides git operations as MCP tools through the shared process manager.
--
-- Callers must run under a live fan event loop (HTTP request coroutine, or
-- fan.loop in one-shot scripts). The manager yields while subprocesses run;
-- without a loop the wait never completes.
--
-- Safety: by default, dangerous patterns (force, reset --hard, etc.) are
-- blocked. When connect({unrestricted=true}) is used (root + SANDBOX_UNRESTRICTED=1),
-- the block list is skipped and force/hard-reset style options are enabled.
--
-- History rewrite / integration tools (rebase, merge, cherry-pick, revert) are
-- non-interactive only: GIT_EDITOR/GIT_SEQUENCE_EDITOR=true so git never waits
-- on a TTY editor. Interactive rebase (-i) is intentionally unsupported.
--
-- git_bisect is manual good/bad only (no bisect run — agents loop tests themselves).
-- git_worktree path/new_path are site-workspace-relative (resolved to absolute under
-- client cwd before git); force needs unrestricted. worktree add skips LFS smudge via -c.
--
-- Read-only helpers: git_grep, git_ls_files, git_describe, git_shortlog.
-- git_mv renames (force overwrite needs unrestricted). git_restore --worktree discards
-- uncommitted changes (needs unrestricted); --staged only unstages (safe).
-- git_submodule: status/add/init/update/sync/deinit + foreach (restricted command
-- whitelist; allowed commands may modify submodule state or local configuration).
-- add/update use the network wait cap. None rewrite the main repo history.

local process_manager = require "process_manager"
local agent_tools_fs_util = require "agent_tools_fs_util"
local json = require "fan.json"

local M = {}
local mt = {}
mt.__index = mt

local MAX_OUTPUT = 50 * 1024  -- 50KB truncation
local GIT_WAIT_CAP = 10       -- seconds; local ops: kill + error if still running
local GIT_NET_WAIT_CAP = 120  -- seconds; network ops (fetch/pull/push/clone)
-- Longer local cap for rebase/merge of larger histories
local GIT_HIST_WAIT_CAP = 60

-- Env for non-interactive commit-message / sequence editing (continue after resolve)
local NO_EDITOR_ENV = {
    GIT_EDITOR = "true",
    GIT_SEQUENCE_EDITOR = "true",
    GIT_MERGE_AUTOEDIT = "no",
}

-- Dangerous patterns that should be blocked in restricted mode
local BLOCKED_PATTERNS = {
    "%-%-force", "%-f%s", "%-f$",
    "reset%-%-hard", "clean%-%-f", "clean%-%-fd",
    "push.*%-%-force", "push.*%-f[%s]",
    "branch%s+%-D", "checkout%.%.",
    "rm%-%-rf", "filter%-branch",
    "rebase%s+%-i", "rebase%-%-interactive",
}

local function shell_quote(s)
    if not s or s == "" then return "''" end
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function has_dangerous_pattern(args_str)
    for _, pat in ipairs(BLOCKED_PATTERNS) do
        if args_str:match(pat) then return true end
    end
    return false
end

local function safe_arg(s)
    -- Only allow safe argument values (no shell metacharacters, no flag injection)
    if not s or s == "" then return nil end
    if s:match("[;&|`$(){}%s]") then return nil end  -- shell metacharacters + whitespace
    if s:match("^%-") then return nil end             -- leading dash (flag injection)
    return s
end

-- Commit-ish / ref: allow ~ ^ @{} / : common rev syntax; still block shell injection.
-- Always paired with shell_quote when building the command line.
local function safe_ref(s)
    if not s or s == "" then return nil end
    if type(s) ~= "string" then return nil end
    if s:match("[\n\r;|&`$]") then return nil end
    if s:match("^%-") then return nil end  -- flag injection if unquoted; still reject
    -- Disallow path traversal segments used as ref tricks
    if s:match("%.%./") or s:match("/%.%.") then return nil end
    return s
end

local function safe_path(p)
    if type(p) ~= "string" or p == "" then return nil, "invalid path" end
    if p:match("%.%.") then return nil, "path traversal not allowed: " .. p end
    if p:match("^/") then return nil, "path must be relative: " .. p end
    if p:match("[\n\r;|&`$]") then return nil, "invalid path: " .. p end
    return p
end

local function normalize_path_slashes(p)
    if type(p) ~= "string" then return "" end
    local s = p:gsub("\\", "/"):gsub("/+", "/")
    if #s > 1 then s = s:gsub("/$", "") end
    return s
end

-- Resolve git_worktree path against the site workspace root (not repo cwd).
-- Relative → <workspace>/<path> absolute (git accepts abs worktree paths).
-- Absolute allowed only when allow_abs and path is under workspace (remove/list paste).
-- Returns: abs_path, workspace_rel, err
local function resolve_worktree_path(workspace_root, path, opts)
    opts = opts or {}
    if type(path) ~= "string" or path == "" then
        return nil, nil, "invalid path"
    end
    if path:match("[\n\r;|&`$]") then
        return nil, nil, "invalid path: " .. path
    end
    local ws = normalize_path_slashes(workspace_root or "")
    if ws == "" then
        return nil, nil, "workspace root required for worktree path"
    end

    if path:match("^/") or path:match("^%a:[/\\]") then
        if not opts.allow_abs then
            return nil, nil, "path must be workspace-relative (no absolute path): " .. path
        end
        local abs = normalize_path_slashes(path)
        if abs:match("/%.%.%/") or abs:match("/%.%.$") or abs:match("^%.%./") then
            return nil, nil, "path traversal not allowed: " .. path
        end
        if abs ~= ws and abs:sub(1, #ws + 1) ~= (ws .. "/") then
            return nil, nil,
                "absolute path must be under site workspace (" .. ws .. "): " .. path
        end
        local rel = (abs == ws) and "." or abs:sub(#ws + 2)
        return abs, rel, nil
    end

    if path:match("%.%.") then
        return nil, nil, "path traversal not allowed: " .. path
    end
    local rel = path:gsub("^%./", "")
    if rel == "" or rel == "." then
        return nil, nil, "invalid path"
    end
    if rel:match("^/") then
        return nil, nil, "invalid path: " .. path
    end
    return ws .. "/" .. rel, rel, nil
end

-- Command-level LFS bypass for checkout-heavy ops (do not rewrite repo config).
-- Quote empty process= so the next -c is not eaten as its value by the shell/git.
local function git_lfs_skip_c_flags()
    return "-c filter.lfs.required=false"
        .. " -c filter.lfs.smudge=" .. shell_quote("cat")
        .. " -c filter.lfs.process=" .. shell_quote("")
        .. " -c filter.lfs.clean=" .. shell_quote("cat") .. " "
end

local function quote_paths(paths)
    if not paths or #paths == 0 then return nil, "paths required" end
    local quoted = {}
    for _, p in ipairs(paths) do
        local sp, err = safe_path(p)
        if not sp then return nil, err end
        quoted[#quoted + 1] = shell_quote(sp)
    end
    return table.concat(quoted, " ")
end

-- Run git through the shared one-shot process lifecycle.
-- Same contract as before: output [, err]. err set when exit_code ~= 0.
-- wait_cap: seconds before termination (default GIT_WAIT_CAP; network ops pass more).
-- extra_env: optional table of KEY=value overrides merged into the child env.
local function git_child_env(extra_env)
    -- Match the Bash tool: Settings → Sandbox → Bash PATH is authoritative
    -- for host-side child processes, including git-lfs filters.
    local env = {PATH = agent_tools_fs_util.get_bash_path()}
    local proxy = require("global_http_proxy").bash_env()
    for key, value in pairs(proxy or {}) do env[key] = value end
    local ok_ca, ssl_ca = pcall(require, "ssl_ca")
    if ok_ca and type(ssl_ca) == "table" and type(ssl_ca.bash_env) == "function" then
        for key, value in pairs(ssl_ca.bash_env() or {}) do env[key] = value end
    end
    if type(extra_env) == "table" then
        for key, value in pairs(extra_env) do
            env[key] = value
        end
    end
    return env
end

-- A weak coroutine map avoids shared-client races without changing every handler.
local call_scopes = setmetatable({}, {__mode = "k"})

-- Filter proxy secrets before bounded capture and full-log spooling, including
-- secrets split across pipe reads. Each stream retains only a possible prefix.
local function proxy_scrubber(env)
    local secrets, seen = {}, {}
    local function add(value)
        if value and value ~= "" and not seen[value] then
            seen[value] = true; secrets[#secrets + 1] = value
        end
    end
    for _, key in ipairs({"http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"}) do
        local url = env[key]
        if type(url) == "string" then
            add(url)
            local credentials = url:match("^%a[%w+.-]*://([^/]+)@")
            if credentials then
                add(credentials)
                local password = credentials:match("^[^:]*:(.*)$")
                add(password)
                if password then add((password:gsub("%%(%x%x)", function(hex)
                    return string.char(tonumber(hex, 16))
                end))) end
            end
        end
    end
    table.sort(secrets, function(a, b) return #a > #b end)
    if #secrets == 0 then return function(_, data) return data end end
    local pending = {stdout = "", stderr = ""}
    return function(stream, data, final)
        local text = pending[stream] .. data
        local output, position = {}, 1
        while position <= #text do
            local matched, partial
            for _, secret in ipairs(secrets) do
                if text:sub(position, position + #secret - 1) == secret then matched = secret; break end
                local remaining = #text - position + 1
                if not final and remaining < #secret and secret:sub(1, remaining) == text:sub(position) then partial = true end
            end
            if matched then output[#output + 1] = "***"; position = position + #matched
            elseif partial then break
            else output[#output + 1] = text:sub(position, position); position = position + 1 end
        end
        pending[stream] = text:sub(position)
        return table.concat(output)
    end
end

local function run_git(cwd, args, wait_cap, extra_env)
    local cap = tonumber(wait_cap) or GIT_WAIT_CAP
    local cmd = "git -C " .. shell_quote(cwd) .. " " .. args .. " 2>&1"
    local env = git_child_env(extra_env)
    local opts = {
        command = {"/bin/sh", "-c", cmd}, env = env,
        timeout = cap, capture_limit = MAX_OUTPUT, process_group = true,
        owner = {kind = "git"}, output_filter = proxy_scrubber(env),
    }
    local scope = call_scopes[coroutine.running()]
    opts.is_cancelled = scope and scope.context.is_stopped or nil
    if opts.is_cancelled and opts.is_cancelled() then return nil, "git execution cancelled" end
    local result, spawn_err
    if scope and scope.user_id and type(scope.slug) == "string" and scope.slug ~= "" then
        local background = require "background_process"
        opts.owner = {kind = "git", user_id = scope.user_id, slug = scope.slug,
            tool_call_id = scope.context.tool_call_id, thread_id = scope.context.thread_id}
        opts.foreground = true
        opts.cwd = cwd
        -- Never expose arguments (which can contain credentials) in metadata.
        opts.display_command = "git " .. (args:match("^([%w_-]+)") or "command")
        local job
        job, spawn_err = background.start(opts)
        if job then
            result, spawn_err = background.wait(job)
            local snapshot = background.get(scope.user_id, scope.slug, job.id, false)
            scope.processes[#scope.processes + 1] = snapshot or job
        end
    else
        -- Standalone clients without authenticated ownership remain compatible.
        result, spawn_err = process_manager.run(opts)
    end
    if not result then
        return nil, "failed to execute git: " .. tostring(spawn_err)
    end
    local output = result.stdout or ""
    if result.cancelled or result.killed then return output, "git execution cancelled" end
    if result.truncated then output = output .. "\n... [truncated at 50KB]" end
    if result.timed_out then
        return output, "git timed out after " .. tostring(cap) .. "s"
    end
    local exit_code = result.exit_code
    if exit_code ~= 0 then
        local err = "git exited with code " .. tostring(exit_code)
        -- Hint when agent forgot dir= for a nested/linked repo
        if output:find("not a git repository", 1, true) then
            -- Scan cwd for subdirs containing .git (including symlinks)
            local candidates = {}
            pcall(function()
                for name in lfs.dir(cwd) do
                    if name ~= "." and name ~= ".." then
                        local sub = cwd .. "/" .. name
                        local attr = lfs.attributes(sub)
                        if attr and attr.mode == "directory" then
                            local git_attr = lfs.attributes(sub .. "/.git")
                            if git_attr then
                                candidates[#candidates + 1] = name
                            end
                        end
                    end
                end
            end)
            if #candidates > 0 then
                table.sort(candidates)
                err = err .. " (cwd=" .. tostring(cwd)
                    .. " is not a git repo; repos found: " .. table.concat(candidates, ", ")
                    .. " — pass dir=\"<name>\")"
            else
                err = err .. " (cwd=" .. tostring(cwd)
                    .. "; if the repo is in a subdirectory, pass dir=\"<subdir>\", e.g. dir=\"iosrepo\")"
            end
        end
        -- Conflict / in-progress hints for history tools
        if output:find("CONFLICT", 1, true)
            or output:find("fix the conflicts", 1, true)
            or output:find("You must edit all merge conflicts", 1, true)
            or output:find("after resolving the conflicts", 1, true) then
            err = err .. " (conflicts: resolve files, git_add paths, then continue via action=continue)"
        end
        return output, err
    end
    return output
end

-- Common param: operate on a git repo in a workspace subdirectory.
-- Base cwd is the site workspace root (often NOT itself a git repo). Nested
-- clones / linked host dirs must be selected via dir, e.g. dir="iosrepo".
local DIR_PROP = {
    type = "string",
    description = "subdirectory of the workspace that contains the .git repo (relative, no leading /). Omit only if the workspace root itself is a git repo. Example: dir=\"iosrepo\" for workspace/iosrepo/.git",
}

local function props_with_dir(extra)
    local p = {dir = DIR_PROP}
    if extra then
        for k, v in pairs(extra) do p[k] = v end
    end
    return p
end

-- Tool definitions (MCP format)
local TOOLS = {
    {
        name = "git_status",
        description = "Show working tree status in short format (--porcelain=v1 -b). If the repo is not at the workspace root, pass dir (e.g. dir=\"iosrepo\").",
        inputSchema = {type = "object", properties = props_with_dir(), required = json.array()},
    },
    {
        name = "git_diff",
        description = "Show changes. Default: unstaged worktree. staged=true for index. Optional base/head refs for range diff (base...head or base head). Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                staged = {type = "boolean", description = "show staged changes instead of unstaged"},
                path = {type = "string", description = "restrict to a specific file path"},
                base = {type = "string", description = "base commit-ish for range diff"},
                head = {type = "string", description = "head commit-ish for range diff (default HEAD when base set)"},
                stat = {type = "boolean", description = "show diffstat only"},
                name_only = {type = "boolean", description = "show only changed paths"},
            }),
        },
    },
    {
        name = "git_log",
        description = "Show commit log. Returns recent commits in oneline format. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                count = {type = "integer", description = "number of commits to show (default 20)"},
                path = {type = "string", description = "restrict to a specific file path"},
                ref = {type = "string", description = "start from this ref (default HEAD)"},
                all = {type = "boolean", description = "all branches (--all)"},
                graph = {type = "boolean", description = "include ASCII graph"},
            }),
        },
    },
    {
        name = "git_branch",
        description = "List, create, delete, rename, or set upstream for branches. set_upstream configures local tracking without pushing. Use dir when the repo is in a subdirectory. force=true on delete uses -D (unrestricted only). Switch branches with git_switch or git_checkout.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "list (default), create, delete, rename, set_upstream", enum = {"list", "create", "delete", "rename", "set_upstream"}},
                name = {type = "string", description = "branch name (required for create/delete/rename/set_upstream)"},
                new_name = {type = "string", description = "new name (required for rename)"},
                upstream = {type = "string", description = "upstream ref for set_upstream, e.g. origin/main"},
                all = {type = "boolean", description = "include remote-tracking branches (list only)"},
                force = {type = "boolean", description = "force delete with -D (delete only; requires unrestricted sandbox)"},
                start_point = {type = "string", description = "start point ref for create (optional)"},
            }),
        },
    },
    {
        name = "git_add",
        description = "Stage file contents. Pass paths to add specific files, or all=true for git add -A (tracked+untracked under repo). Use update=true for git add -u (tracked only). Prefer explicit paths over all=true.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                paths = {type = "array", items = {type = "string"}, description = "paths to stage"},
                all = {type = "boolean", description = "stage all changes (git add -A)"},
                update = {type = "boolean", description = "stage modifications/deletes to tracked files only (-u)"},
                intent_to_add = {type = "boolean", description = "record only intent to add (-N)"},
            }),
        },
    },
    {
        name = "git_rm",
        description = "Remove files from the working tree and from the index (git rm). cached=true keeps the working tree file (unstage+stop tracking). force=true for -f (unrestricted only).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                paths = {type = "array", items = {type = "string"}, description = "paths to remove (required)"},
                cached = {type = "boolean", description = "only remove from index (--cached)"},
                recursive = {type = "boolean", description = "allow directory removal (-r)"},
                force = {type = "boolean", description = "force remove (-f); requires unrestricted sandbox"},
            }),
            required = json.array({"paths"}),
        },
    },
    {
        name = "git_commit",
        description = "Create a commit. With paths: stage those files then commit. Without paths: commit only what is already staged (does not auto-add untracked). Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                message = {type = "string", description = "commit message (required)"},
                paths = {type = "array", items = {type = "string"}, description = "files to stage before commit; omit or empty to commit only already-staged changes"},
                amend = {type = "boolean", description = "amend the last commit (keeps previous message unless a new message is intended via -m)"},
                allow_empty = {type = "boolean", description = "allow empty commit (--allow-empty)"},
                no_verify = {type = "boolean", description = "bypass pre-commit and commit-msg hooks (--no-verify)"},
            }),
            required = {"message"},
        },
    },
    {
        name = "git_stash",
        description = "Stash management: list, push, pop, apply, drop, show, clear. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "list (default), push, pop, apply, drop, show, clear", enum = {"list", "push", "pop", "apply", "drop", "show", "clear"}},
                message = {type = "string", description = "stash message (push only)"},
                index = {type = "integer", description = "stash index (pop/apply/drop/show, default 0)"},
                include_untracked = {type = "boolean", description = "include untracked files on push (-u)"},
            }),
        },
    },
    {
        name = "git_switch",
        description = "Switch branches with git switch. Use create=true to create and switch to a new branch; start_point is only valid with create=true. Unlike git_checkout, this tool never restores files. force=true requires unrestricted sandbox.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                branch = {type = "string", description = "branch name to switch to (required)"},
                create = {type = "boolean", description = "create the branch before switching (-c)"},
                start_point = {type = "string", description = "start point ref for create (e.g. 'origin/main'); only used with create=true"},
                force = {type = "boolean", description = "force switch (--discard-changes); requires unrestricted sandbox"},
            }),
            required = json.array({"branch"}),
        },
    },
    {
        name = "git_checkout",
        description = "Switch branches or restore files. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                branch = {type = "string", description = "branch name to switch to"},
                create = {type = "boolean", description = "create the branch before switching (-b)"},
                start_point = {type = "string", description = "start point ref for create (e.g. 'origin/main'); only used with create=true"},
                path = {type = "string", description = "restore a specific file instead of switching branches"},
                ref = {type = "string", description = "ref to restore from (used with path, default HEAD)"},
                force = {type = "boolean", description = "force checkout (-f); requires unrestricted sandbox"},
            }),
        },
    },
    {
        name = "git_remote",
        description = "Manage remotes and fetch/pull/push. push with set_upstream=true runs --set-upstream; force=true on push enables --force (unrestricted only). pull supports rebase/ff_only. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "list (default), add, remove, push, pull, fetch, url", enum = {"list", "add", "remove", "push", "pull", "fetch", "url"}},
                remote = {type = "string", description = "remote name (default 'origin')"},
                url = {type = "string", description = "remote URL (add only)"},
                branch = {type = "string", description = "branch name (push/pull/fetch)"},
                set_upstream = {type = "boolean", description = "push --set-upstream (push only)"},
                force = {type = "boolean", description = "force push with --force (push only; requires unrestricted sandbox)"},
                force_with_lease = {type = "boolean", description = "push --force-with-lease (safer than force; unrestricted only)"},
                rebase = {type = "boolean", description = "pull --rebase (pull only)"},
                ff_only = {type = "boolean", description = "pull --ff-only (pull only)"},
                tags = {type = "boolean", description = "fetch/push tags (--tags)"},
                prune = {type = "boolean", description = "fetch --prune"},
            }),
        },
    },
    {
        name = "git_show",
        description = "Show the contents of a commit or file at a given ref. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                ref = {type = "string", description = "commit ref, tag, or branch (default HEAD)"},
                path = {type = "string", description = "show a specific file at this ref"},
                stat = {type = "boolean", description = "show diffstat instead of full diff"},
            }),
        },
    },
    {
        name = "git_init",
        description = "Initialize a new git repository. Defaults to workspace root; pass dir to init inside a subdirectory.",
        inputSchema = {type = "object", properties = props_with_dir(), required = json.array()},
    },
    {
        name = "git_config",
        description = "Get or set git configuration values. Writes are repo-local only; global writes are rejected. Use key/value to set (local), or just key to read (optionally global=true). Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                key = {type = "string", description = "config key, e.g. user.name, user.email"},
                value = {type = "string", description = "config value to set (omit to read; write is always repo-local)"},
                global = {type = "boolean", description = "read from --global (default false). Cannot be used when writing (value set)."},
            }),
            required = json.array({"key"}),
        },
    },
    {
        name = "git_clone",
        description = "Clone a remote git repository into a subdirectory of the workspace. After clone, operate on it with other tools using dir=<dest>.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                url = {type = "string", description = "repository URL to clone (https or git)"},
                dest = {type = "string", description = "destination directory relative to workspace (required, must not exist)"},
                branch = {type = "string", description = "branch or tag to check out (default: repository default)"},
                depth = {type = "integer", description = "create a shallow clone with the given depth"},
            }),
            required = json.array({"url", "dest"}),
        },
    },
    {
        name = "git_reset",
        description = "Reset current HEAD to the specified state. mode=soft|mixed|hard (default mixed). hard requires unrestricted sandbox. Use dir when the repo is in a subdirectory.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                mode = {type = "string", description = "soft, mixed (default), or hard", enum = {"soft", "mixed", "hard"}},
                ref = {type = "string", description = "commit ref to reset to (default HEAD)"},
                paths = {type = "array", items = {type = "string"}, description = "optional paths for path-limited mixed reset (unstages files without moving HEAD)"},
            }),
        },
    },
    {
        name = "git_rebase",
        description = "Rebase current branch. action=start (default)|continue|abort|skip|onto. Non-interactive only (no -i). start: rebase onto upstream. onto: git rebase --onto <onto> <upstream_range|upstream> [branch]. On conflicts: resolve, git_add, action=continue.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "start (default), continue, abort, skip, onto", enum = {"start", "continue", "abort", "skip", "onto"}},
                upstream = {type = "string", description = "upstream base for start (required); also fallback for onto's upstream if upstream_range omitted"},
                branch = {type = "string", description = "optional branch tip to rebase (start/onto)"},
                onto = {type = "string", description = "new base for action=onto (required when action=onto)"},
                upstream_range = {type = "string", description = "limit commits for --onto: rebase --onto <onto> <upstream_range> [branch]"},
                autosquash = {type = "boolean", description = "--autosquash (start; still non-interactive, no -i)"},
            }),
        },
    },
    {
        name = "git_merge",
        description = "Merge branches. action=start (default)|abort|continue. Pass branch (or commits) to merge. Non-interactive; supply message for non-ff merges. On conflicts: resolve, git_add, action=continue.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "start (default), abort, continue", enum = {"start", "abort", "continue"}},
                branch = {type = "string", description = "branch or commit-ish to merge (start)"},
                message = {type = "string", description = "merge commit message (-m)"},
                no_ff = {type = "boolean", description = "create a merge commit (--no-ff)"},
                ff_only = {type = "boolean", description = "only allow fast-forward (--ff-only)"},
                squash = {type = "boolean", description = "squash merge (--squash); commit separately after"},
            }),
        },
    },
    {
        name = "git_cherry_pick",
        description = "Cherry-pick commit(s). action=start (default)|continue|abort|skip. commits: array of SHAs/refs (order preserved). mainline for merge commits. On conflicts: resolve, git_add, continue.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "start (default), continue, abort, skip", enum = {"start", "continue", "abort", "skip"}},
                commits = {type = "array", items = {type = "string"}, description = "commit-ish list to pick (start)"},
                mainline = {type = "integer", description = "parent number for merge commits (-m)"},
                no_commit = {type = "boolean", description = "apply changes without committing (-n)"},
            }),
        },
    },
    {
        name = "git_revert",
        description = "Revert commit(s). action=start (default)|continue|abort|skip. commits: array of SHAs/refs. Uses non-interactive editor (keeps default revert message). On conflicts: resolve, git_add, continue.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "start (default), continue, abort, skip", enum = {"start", "continue", "abort", "skip"}},
                commits = {type = "array", items = {type = "string"}, description = "commit-ish list to revert (start)"},
                mainline = {type = "integer", description = "parent number for merge commits (-m / --mainline)"},
                no_commit = {type = "boolean", description = "apply reverse changes without committing (-n)"},
            }),
        },
    },
    {
        name = "git_tag",
        description = "List, create, or delete tags. create with message makes an annotated tag. force recreate requires unrestricted sandbox.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "list (default), create, delete", enum = {"list", "create", "delete"}},
                name = {type = "string", description = "tag name (create/delete)"},
                ref = {type = "string", description = "commit-ish to tag (create, default HEAD)"},
                message = {type = "string", description = "annotated tag message (-a -m); omit for lightweight tag"},
                force = {type = "boolean", description = "force create/move tag (-f); unrestricted only"},
                list_pattern = {type = "string", description = "optional fnmatch pattern for list"},
            }),
        },
    },
    {
        name = "git_blame",
        description = "Show line-by-line authorship for a file (git blame).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                path = {type = "string", description = "file path (required)"},
                ref = {type = "string", description = "revision to blame (default working tree / HEAD)"},
            }),
            required = json.array({"path"}),
        },
    },
    {
        name = "git_reflog",
        description = "Show reflog entries (default HEAD). Useful after rebase/reset.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                ref = {type = "string", description = "ref whose reflog to show (default HEAD)"},
                count = {type = "integer", description = "max entries (default 20)"},
            }),
        },
    },
    {
        name = "git_clean",
        description = "Remove untracked files. Default dry_run=true (safe preview). force=true actually deletes and requires unrestricted sandbox. directories=true adds -d.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                dry_run = {type = "boolean", description = "preview only (-n); default true when force is not set"},
                force = {type = "boolean", description = "actually remove (-f); requires unrestricted sandbox"},
                directories = {type = "boolean", description = "also remove untracked directories (-d)"},
                ignored = {type = "boolean", description = "also remove ignored files (-x)"},
                paths = {type = "array", items = {type = "string"}, description = "optional path limiters"},
            }),
        },
    },
    {
        name = "git_rev_parse",
        description = "Resolve revisions (git rev-parse). abbrev_ref=true for symbolic name; short=true for short SHA.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                rev = {type = "string", description = "revision to parse (default HEAD)"},
                abbrev_ref = {type = "boolean", description = "--abbrev-ref"},
                short = {type = "boolean", description = "--short"},
                verify = {type = "boolean", description = "--verify (fail if invalid)"},
            }),
        },
    },
    {
        name = "git_worktree",
        description = "Manage linked working trees. action=list|add|remove|move|lock|unlock|prune. path/new_path are relative to the site workspace root (not the repo dir); resolved to absolute paths under the workspace before git. add skips LFS smudge via command-level -c (does not rewrite repo config). After add, use other tools with dir=<workspace-relative path>. remove/move/lock/unlock also accept an absolute path if it is under the site workspace (e.g. paste from worktree list when the tree was created inside the workspace). force requires unrestricted sandbox. Cannot place trees outside the workspace (no .. / host paths like iosrepo_tree).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "list (default), add, remove, move, lock, unlock, prune", enum = {"list", "add", "remove", "move", "lock", "unlock", "prune"}},
                path = {type = "string", description = "worktree path (add/remove/move/lock/unlock); workspace-relative, no ..; remove/move/lock/unlock may also use abs path under workspace"},
                new_path = {type = "string", description = "destination path (move only); workspace-relative, no .."},
                ref = {type = "string", description = "commit-ish to check out (add; default HEAD)"},
                branch = {type = "string", description = "create/reset branch -b <branch> at ref (add)"},
                detach = {type = "boolean", description = "detached HEAD (add --detach)"},
                force = {type = "boolean", description = "force remove/add locked or dirty tree (-f); unrestricted only"},
                reason = {type = "string", description = "lock reason (lock only)"},
                verbose = {type = "boolean", description = "list -v / prune -v"},
            }),
        },
    },
    {
        name = "git_bisect",
        description = "Binary-search the commit that introduced a bug. Manual only (no bisect run): LLM/tests mark good|bad each step. action=start|good|bad|skip|reset|log|replay. start may take bad+good bounds; then checkout mid commits until first bad. Always reset when done.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "start, good, bad, skip, reset, log, replay", enum = {"start", "good", "bad", "skip", "reset", "log", "replay"}},
                bad = {type = "string", description = "bad revision (start and/or bad action)"},
                good = {type = "string", description = "good revision (start and/or good action); single ref"},
                goods = {type = "array", items = {type = "string"}, description = "additional known-good revs for start (optional)"},
                rev = {type = "string", description = "revision for good/bad/skip when not using bad/good fields (marks that commit instead of current HEAD)"},
                path = {type = "string", description = "bisect replay log file path (replay only; relative)"},
                no_checkout = {type = "boolean", description = "start --no-checkout (rare; expert)"},
            }),
        },
    },
    {
        name = "git_grep",
        description = "Search tracked file contents (git grep). Regex by default; word/ignore-case options. Optionally limit to a ref (searches that commit's tree) and/or paths. Returns file:line matches.",
        inputSchema = {
            type = "object",
            required = {"pattern"},
            properties = props_with_dir({
                pattern = {type = "string", description = "search pattern (POSIX extended regex unless fixed=true)"},
                fixed = {type = "boolean", description = "treat pattern as a literal string (-F)"},
                ignore_case = {type = "boolean", description = "case-insensitive (-i)"},
                word = {type = "boolean", description = "match whole words (-w)"},
                line_number = {type = "boolean", description = "show line numbers (-n); default true"},
                count = {type = "boolean", description = "show only match counts per file (-c)"},
                files_with_matches = {type = "boolean", description = "show only file names with matches (-l)"},
                ref = {type = "string", description = "search this commit-ish tree instead of the working tree"},
                paths = {type = "array", items = {type = "string"}, description = "restrict search to these pathspecs"},
                max_count = {type = "integer", description = "max matches per file (-m)"},
            }),
        },
    },
    {
        name = "git_ls_files",
        description = "List files git knows about (git ls-files). Default: tracked files. Use others/modified/deleted/stage or ignored to change the view. Optional pathspecs.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                cached = {type = "boolean", description = "show cached/tracked files (default view)"},
                others = {type = "boolean", description = "show untracked files (--others)"},
                modified = {type = "boolean", description = "show modified files (-m)"},
                deleted = {type = "boolean", description = "show deleted files (-d)"},
                stage = {type = "boolean", description = "show staged contents with mode/oid (-s)"},
                ignored = {type = "boolean", description = "with others: show ignored files (-i, needs a pathspec or --exclude-standard)"},
                paths = {type = "array", items = {type = "string"}, description = "restrict to these pathspecs"},
            }),
        },
    },
    {
        name = "git_describe",
        description = "Describe a commit using the most recent reachable tag (git describe). tags=true also considers lightweight tags; all=true considers any ref.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                ref = {type = "string", description = "commit-ish to describe (default HEAD)"},
                tags = {type = "boolean", description = "use any tag, incl. lightweight (--tags)"},
                all = {type = "boolean", description = "use any ref, incl. branches (--all)"},
                long = {type = "boolean", description = "always show long format (--long)"},
                dirty = {type = "boolean", description = "append -dirty if working tree has changes (--dirty)"},
                contains = {type = "boolean", description = "find the tag that comes after the commit (--contains)"},
            }),
        },
    },
    {
        name = "git_shortlog",
        description = "Summarize commits per author (git shortlog). Defaults to -s -n (count per author, sorted). Read-only; runs with a non-paging log source.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                ref = {type = "string", description = "start ref/range (default HEAD)"},
                numbered = {type = "boolean", description = "sort by commit count (-n); default true"},
                summary = {type = "boolean", description = "commit count only (-s); default true"},
                email = {type = "boolean", description = "show author email (-e)"},
                count = {type = "integer", description = "limit number of commits scanned (-n<count> on log source)"},
            }),
        },
    },
    {
        name = "git_mv",
        description = "Move or rename a tracked file/directory (git mv). Stages the rename. force=true overwrites the destination (requires unrestricted sandbox).",
        inputSchema = {
            type = "object",
            required = {"source", "dest"},
            properties = props_with_dir({
                source = {type = "string", description = "source path (relative)"},
                dest = {type = "string", description = "destination path (relative)"},
                force = {type = "boolean", description = "overwrite existing destination (-f); requires unrestricted sandbox"},
            }),
        },
    },
    {
        name = "git_restore",
        description = "Restore working tree files (git restore). Default: discard unstaged worktree changes from a source (default HEAD/index). staged=true unstages (restores index from HEAD). Discarding worktree changes is destructive: requires unrestricted sandbox unless staged-only.",
        inputSchema = {
            type = "object",
            required = {"paths"},
            properties = props_with_dir({
                paths = {type = "array", items = {type = "string"}, description = "paths to restore (required)"},
                staged = {type = "boolean", description = "restore the index (unstage) (--staged)"},
                worktree = {type = "boolean", description = "restore the working tree (--worktree); default when staged not set"},
                source = {type = "string", description = "restore content from this commit-ish (--source)"},
            }),
        },
    },
    {
        name = "git_submodule",
        description = "Manage submodules (git submodule). action=status (default)|add|init|update|sync|foreach|deinit. add/update fetch remotes (network). foreach runs a restricted whitelisted command in each submodule; allowed commands may modify submodule state or local configuration.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                action = {type = "string", description = "status (default), add, init, update, sync, foreach, deinit", enum = {"status", "add", "init", "update", "sync", "foreach", "deinit"}},
                url = {type = "string", description = "repository URL (add only)"},
                path = {type = "string", description = "submodule path: destination for add; limit for status/init/update/sync/deinit"},
                branch = {type = "string", description = "track this branch (add --branch)"},
                init = {type = "boolean", description = "update --init (initialize before update)"},
                recursive = {type = "boolean", description = "recurse into nested submodules (--recursive)"},
                remote = {type = "boolean", description = "update --remote (track the submodule's remote branch)"},
                command = {type = "string", description = "restricted whitelisted command for foreach; may modify submodule state or local configuration (e.g. 'git status', 'git config', 'pwd')"},
                force = {type = "boolean", description = "add/update/deinit --force (does not touch main repo history)"},
            }),
        },
    },
}

-- Tool handlers
local tool_handlers = {}

function tool_handlers.git_status(cwd, args)
    return run_git(cwd, "status --porcelain=v1 -b")
end

function tool_handlers.git_diff(cwd, args)
    local cmd = "diff"
    if args.stat then cmd = cmd .. " --stat" end
    if args.name_only then cmd = cmd .. " --name-only" end
    if args.staged then cmd = cmd .. " --staged" end
    if args.base and args.base ~= "" then
        local base = safe_ref(args.base)
        if not base then return nil, "invalid base ref" end
        local head = args.head and args.head ~= "" and safe_ref(args.head) or nil
        if args.head and args.head ~= "" and not head then return nil, "invalid head ref" end
        cmd = cmd .. " " .. shell_quote(base)
        if head then cmd = cmd .. " " .. shell_quote(head) end
    end
    if args.path and args.path ~= "" then
        local sp, err = safe_path(args.path)
        if not sp then return nil, err end
        cmd = cmd .. " -- " .. shell_quote(sp)
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_log(cwd, args)
    local count = args.count or 20
    if type(count) ~= "number" then count = tonumber(count) or 20 end
    count = math.floor(count)
    if count < 1 then count = 1 end
    if count > 500 then count = 500 end
    local cmd = "log --oneline -n " .. tostring(count)
    if args.graph then cmd = cmd .. " --graph" end
    if args.all then cmd = cmd .. " --all" end
    local ref = args.ref or "HEAD"
    if not args.all then
        local r = safe_ref(ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    elseif args.ref and args.ref ~= "" and args.ref ~= "HEAD" then
        local r = safe_ref(args.ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    end
    if args.path and args.path ~= "" then
        local sp, err = safe_path(args.path)
        if not sp then return nil, err end
        cmd = cmd .. " -- " .. shell_quote(sp)
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_branch(cwd, args)
    local action = args.action or "list"
    if action == "list" then
        local cmd = "branch"
        if args.all then cmd = cmd .. " -a" end
        return run_git(cwd, cmd)
    elseif action == "create" then
        local name = safe_arg(args.name)
        if not name then return nil, "name required for create" end
        local cmd = "branch " .. shell_quote(name)
        if args.start_point and args.start_point ~= "" then
            local sp = safe_ref(args.start_point)
            if not sp then return nil, "invalid start_point" end
            cmd = cmd .. " " .. shell_quote(sp)
        end
        return run_git(cwd, cmd)
    elseif action == "delete" then
        local name = safe_arg(args.name)
        if not name then return nil, "name required for delete" end
        if args.force then
            if not args._unrestricted then
                return nil, "force branch delete requires unrestricted sandbox"
            end
            return run_git(cwd, "branch -D " .. shell_quote(name))
        end
        return run_git(cwd, "branch -d " .. shell_quote(name))
    elseif action == "set_upstream" then
        local name = safe_arg(args.name)
        if not name then return nil, "name required for set_upstream" end
        local upstream = safe_ref(args.upstream)
        if not upstream then return nil, "upstream required for set_upstream" end
        return run_git(cwd, "branch --set-upstream-to=" .. shell_quote(upstream)
            .. " " .. shell_quote(name))
    elseif action == "rename" then
        local name = safe_arg(args.name)
        local new_name = safe_arg(args.new_name)
        if not name then return nil, "name required for rename" end
        if not new_name then return nil, "new_name required for rename" end
        return run_git(cwd, "branch -m " .. shell_quote(name) .. " " .. shell_quote(new_name))
    end
    return nil, "unknown branch action: " .. tostring(action)
end

function tool_handlers.git_add(cwd, args)
    if args.all then
        return run_git(cwd, "add -A")
    end
    if args.update then
        local cmd = "add -u"
        if args.paths and #args.paths > 0 then
            local q, err = quote_paths(args.paths)
            if not q then return nil, err end
            cmd = cmd .. " -- " .. q
        end
        return run_git(cwd, cmd)
    end
    if not args.paths or #args.paths == 0 then
        return nil, "paths required (or set all=true / update=true)"
    end
    local q, err = quote_paths(args.paths)
    if not q then return nil, err end
    local cmd = "add"
    if args.intent_to_add then cmd = cmd .. " -N" end
    cmd = cmd .. " -- " .. q
    return run_git(cwd, cmd)
end

function tool_handlers.git_rm(cwd, args)
    if not args.paths or #args.paths == 0 then return nil, "paths required" end
    local q, err = quote_paths(args.paths)
    if not q then return nil, err end
    local cmd = "rm"
    if args.cached then cmd = cmd .. " --cached" end
    if args.recursive then cmd = cmd .. " -r" end
    if args.force then
        if not args._unrestricted then
            return nil, "force rm requires unrestricted sandbox"
        end
        cmd = cmd .. " -f"
    end
    cmd = cmd .. " -- " .. q
    return run_git(cwd, cmd)
end

function tool_handlers.git_commit(cwd, args)
    if not args.message or args.message == "" then return nil, "message required" end
    -- Stage only when paths are explicitly provided. Empty/omitted paths = commit
    -- already-staged changes only (never implicit add -A, which can pull in
    -- .shared symlinks, nested clones, and other untracked noise).
    if args.paths and #args.paths > 0 then
        local q, err = quote_paths(args.paths)
        if not q then return nil, err end
        local out, aerr = run_git(cwd, "add -- " .. q)
        if aerr then return out, aerr end
    end
    -- Commit: always pass -m (required). On amend, still update message with -m
    -- rather than combining -m with --no-edit (which conflict).
    local cmd = "commit -m " .. shell_quote(args.message)
    if args.amend then cmd = cmd .. " --amend" end
    if args.allow_empty then cmd = cmd .. " --allow-empty" end
    if args.no_verify then cmd = cmd .. " --no-verify" end
    return run_git(cwd, cmd)
end

function tool_handlers.git_stash(cwd, args)
    local action = args.action or "list"
    if action == "list" then
        return run_git(cwd, "stash list")
    elseif action == "push" then
        local cmd = "stash push"
        if args.include_untracked then cmd = cmd .. " -u" end
        if args.message and args.message ~= "" then
            cmd = cmd .. " -m " .. shell_quote(args.message)
        end
        return run_git(cwd, cmd)
    elseif action == "pop" or action == "apply" or action == "drop" or action == "show" then
        local idx = args.index or 0
        if type(idx) ~= "number" then idx = tonumber(idx) or 0 end
        idx = math.floor(idx)
        if idx < 0 then return nil, "invalid stash index" end
        local spec = "stash@{" .. tostring(idx) .. "}"
        return run_git(cwd, "stash " .. action .. " " .. shell_quote(spec))
    elseif action == "clear" then
        return run_git(cwd, "stash clear")
    end
    return nil, "unknown stash action: " .. tostring(action)
end

function tool_handlers.git_switch(cwd, args)
    local branch = safe_arg(args.branch)
    if not branch then return nil, "branch required" end
    local cmd = "switch"
    if args.force then
        if not args._unrestricted then
            return nil, "force switch requires unrestricted sandbox"
        end
        cmd = cmd .. " --discard-changes"
    end
    if args.create then
        cmd = cmd .. " -c " .. shell_quote(branch)
        if args.start_point and args.start_point ~= "" then
            local sp = safe_ref(args.start_point)
            if not sp then return nil, "invalid start_point" end
            cmd = cmd .. " " .. shell_quote(sp)
        end
        return run_git(cwd, cmd)
    end
    if args.start_point and args.start_point ~= "" then
        return nil, "start_point requires create=true"
    end
    return run_git(cwd, cmd .. " " .. shell_quote(branch))
end

function tool_handlers.git_checkout(cwd, args)
    if args.path and args.path ~= "" then
        local sp, err = safe_path(args.path)
        if not sp then return nil, err end
        local ref = safe_ref(args.ref or "HEAD")
        if not ref then return nil, "invalid ref" end
        return run_git(cwd, "checkout " .. shell_quote(ref) .. " -- " .. shell_quote(sp))
    end
    local branch = safe_arg(args.branch)
    if not branch then return nil, "branch required" end
    local cmd = "checkout"
    if args.force then
        if not args._unrestricted then
            return nil, "force checkout requires unrestricted sandbox"
        end
        cmd = cmd .. " -f"
    end
    if args.create then
        cmd = cmd .. " -b " .. shell_quote(branch)
        if args.start_point and args.start_point ~= "" then
            local sp = safe_ref(args.start_point)
            if not sp then return nil, "invalid start_point" end
            cmd = cmd .. " " .. shell_quote(sp)
        end
        return run_git(cwd, cmd)
    end
    if args.start_point and args.start_point ~= "" then
        return nil, "start_point requires create=true"
    end
    return run_git(cwd, cmd .. " " .. shell_quote(branch))
end

function tool_handlers.git_remote(cwd, args)
    local action = args.action or "list"
    local remote = safe_arg(args.remote or "origin")
    if not remote then return nil, "invalid remote name" end
    if action == "list" then
        return run_git(cwd, "remote -v")
    elseif action == "add" then
        if not args.url or args.url == "" then return nil, "url required for add" end
        if args.url:match("[;&|`$(){}]") then return nil, "invalid url" end
        if args.url:match("^%-") then return nil, "invalid url (leading dash)" end
        return run_git(cwd, "remote add " .. shell_quote(remote) .. " " .. shell_quote(args.url))
    elseif action == "remove" then
        return run_git(cwd, "remote remove " .. shell_quote(remote))
    elseif action == "url" then
        return run_git(cwd, "remote get-url " .. shell_quote(remote))
    elseif action == "fetch" then
        local cmd = "fetch " .. shell_quote(remote)
        if args.prune then cmd = cmd .. " --prune" end
        if args.tags then cmd = cmd .. " --tags" end
        if args.branch and args.branch ~= "" then
            local b = safe_arg(args.branch)
            if not b then return nil, "invalid branch name" end
            cmd = cmd .. " " .. shell_quote(b)
        end
        return run_git(cwd, cmd, GIT_NET_WAIT_CAP)
    elseif action == "pull" then
        local cmd = "pull"
        if args.rebase then cmd = cmd .. " --rebase" end
        if args.ff_only then cmd = cmd .. " --ff-only" end
        cmd = cmd .. " " .. shell_quote(remote)
        if args.branch and args.branch ~= "" then
            local b = safe_arg(args.branch)
            if not b then return nil, "invalid branch name" end
            cmd = cmd .. " " .. shell_quote(b)
        end
        return run_git(cwd, cmd, GIT_NET_WAIT_CAP, NO_EDITOR_ENV)
    elseif action == "push" then
        local cmd = "push"
        -- Validate branch refspec once; reuse for force hint + delete check + cmd.
        local b
        if args.branch and args.branch ~= "" then
            b = safe_arg(args.branch)
            if not b then return nil, "invalid branch name" end
        end
        if args.force or args.force_with_lease then
            if not args._unrestricted then
                local flag = args.force_with_lease and "--force-with-lease" or "--force"
                local manual = "git push " .. flag .. " " .. remote
                if b then manual = manual .. " " .. b end
                return nil, "force push requires unrestricted sandbox; "
                    .. "please push manually in the project directory instead: "
                    .. "cd " .. shell_quote(cwd) .. " && " .. manual
            end
            if args.force_with_lease then
                cmd = cmd .. " --force-with-lease"
            else
                cmd = cmd .. " --force"
            end
        end
        -- Block remote branch deletion via empty-source refspec ("push origin :branch").
        -- Same policy as git_branch -D: requires unrestricted sandbox.
        if b and b:match("^:") and not args._unrestricted then
            return nil, "remote branch deletion via push refspec (':branch') "
                .. "requires unrestricted sandbox; delete branches manually "
                .. "in the project directory: cd " .. shell_quote(cwd)
                .. " && git push " .. remote .. " " .. b
        end
        if args.tags then cmd = cmd .. " --tags" end
        if args.set_upstream then
            if not b then return nil, "branch required when set_upstream=true" end
            cmd = cmd .. " --set-upstream"
        end
        cmd = cmd .. " " .. shell_quote(remote)
        if b then cmd = cmd .. " " .. shell_quote(b) end
        return run_git(cwd, cmd, GIT_NET_WAIT_CAP)
    end
    return nil, "unknown remote action: " .. tostring(action)
end

function tool_handlers.git_show(cwd, args)
    local ref = safe_ref(args.ref or "HEAD")
    if not ref then return nil, "invalid ref" end
    local cmd = "show"
    if args.stat then cmd = cmd .. " --stat" end
    cmd = cmd .. " " .. shell_quote(ref)
    if args.path and args.path ~= "" then
        local sp, err = safe_path(args.path)
        if not sp then return nil, err end
        cmd = cmd .. " -- " .. shell_quote(sp)
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_init(cwd, args)
    return run_git(cwd, "init")
end

function tool_handlers.git_config(cwd, args)
    if not args.key or args.key == "" then return nil, "key required" end
    -- Only allow dotted identifiers (e.g. user.name, core.autocrlf)
    if not args.key:match("^[%w][%w._%-]*$") then return nil, "invalid config key" end
    -- Never write to global git config (would mutate the host user's ~/.gitconfig).
    if args.value and args.global then
        return nil, "writing global git config is not allowed; omit global or write without value for local only"
    end
    local cmd = "config"
    if args.global then cmd = cmd .. " --global" end
    if args.value then
        return run_git(cwd, cmd .. " " .. args.key .. " " .. shell_quote(args.value))
    else
        return run_git(cwd, cmd .. " " .. args.key)
    end
end

function tool_handlers.git_clone(cwd, args)
    if not args.url or args.url == "" then return nil, "url required" end
    if not args.dest or args.dest == "" then return nil, "dest required" end
    -- dest must be a safe relative subdirectory (same rules as resolve_cwd)
    if args.dest:match("%.%.") then return nil, "path traversal not allowed in dest" end
    if args.dest:match("^/") then return nil, "dest must be relative" end
    if args.dest:match("[;&|`$(){}]") then return nil, "invalid dest" end
    -- URL must not be a shell injection or a local absolute path
    if args.url:match("[;&|`$(){}]") then return nil, "invalid url" end
    if args.url:match("^%-") then return nil, "invalid url (leading dash)" end

    local cmd = "clone"
    if args.branch and args.branch ~= "" then
        local b = safe_arg(args.branch)
        if not b then return nil, "invalid branch name" end
        cmd = cmd .. " --branch " .. b
    end
    if args.depth and tonumber(args.depth) then
        cmd = cmd .. " --depth " .. tostring(math.floor(tonumber(args.depth)))
    end
    cmd = cmd .. " " .. shell_quote(args.url) .. " " .. shell_quote(args.dest)
    return run_git(cwd, cmd, GIT_NET_WAIT_CAP)
end

function tool_handlers.git_reset(cwd, args)
    local mode = args.mode or "mixed"
    if mode ~= "soft" and mode ~= "mixed" and mode ~= "hard" then
        return nil, "invalid mode (soft|mixed|hard)"
    end
    if mode == "hard" and not args._unrestricted then
        return nil, "hard reset requires unrestricted sandbox; use mixed reset + stash push instead"
    end

    -- Path-limited reset: only mixed makes sense; never moves HEAD.
    if args.paths and #args.paths > 0 then
        if mode ~= "mixed" then
            return nil, "path-limited reset only supports mode=mixed"
        end
        local q, err = quote_paths(args.paths)
        if not q then return nil, err end
        return run_git(cwd, "reset -- " .. q)
    end

    local ref = safe_ref(args.ref or "HEAD")
    if not ref then return nil, "invalid ref" end
    return run_git(cwd, "reset --" .. mode .. " " .. shell_quote(ref))
end

function tool_handlers.git_rebase(cwd, args)
    local action = args.action or "start"
    if action == "continue" or action == "abort" or action == "skip" then
        return run_git(cwd, "rebase --" .. action, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
    end
    if action == "onto" then
        -- git rebase --onto <newbase> <upstream> [branch]
        local newbase = safe_ref(args.onto)
        if not newbase then return nil, "onto required for action=onto (new base commit-ish)" end
        local upstream = safe_ref(args.upstream_range or args.upstream)
        if not upstream then
            return nil, "upstream_range (or upstream) required for action=onto"
        end
        local cmd = "rebase --onto " .. shell_quote(newbase) .. " " .. shell_quote(upstream)
        if args.branch and args.branch ~= "" then
            local b = safe_arg(args.branch)
            if not b then return nil, "invalid branch" end
            cmd = cmd .. " " .. shell_quote(b)
        end
        return run_git(cwd, cmd, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
    end
    -- start: git rebase <upstream> [branch]
    local upstream = safe_ref(args.upstream)
    if not upstream then return nil, "upstream required for rebase start" end
    local cmd = "rebase"
    if args.autosquash then cmd = cmd .. " --autosquash" end
    cmd = cmd .. " " .. shell_quote(upstream)
    if args.branch and args.branch ~= "" then
        local b = safe_arg(args.branch)
        if not b then return nil, "invalid branch" end
        cmd = cmd .. " " .. shell_quote(b)
    end
    return run_git(cwd, cmd, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
end

function tool_handlers.git_merge(cwd, args)
    local action = args.action or "start"
    if action == "abort" then
        return run_git(cwd, "merge --abort", GIT_HIST_WAIT_CAP)
    end
    if action == "continue" then
        -- git merge --continue uses GIT_EDITOR for the message if needed
        return run_git(cwd, "merge --continue", GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
    end
    local branch = safe_ref(args.branch)
    if not branch then return nil, "branch required for merge start" end
    if args.no_ff and args.ff_only then
        return nil, "no_ff and ff_only are mutually exclusive"
    end
    local cmd = "merge"
    if args.no_ff then cmd = cmd .. " --no-ff" end
    if args.ff_only then cmd = cmd .. " --ff-only" end
    if args.squash then cmd = cmd .. " --squash" end
    if args.message and args.message ~= "" then
        cmd = cmd .. " -m " .. shell_quote(args.message)
    end
    cmd = cmd .. " " .. shell_quote(branch)
    return run_git(cwd, cmd, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
end

function tool_handlers.git_cherry_pick(cwd, args)
    local action = args.action or "start"
    if action == "continue" or action == "abort" or action == "skip" then
        return run_git(cwd, "cherry-pick --" .. action, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
    end
    if not args.commits or #args.commits == 0 then
        return nil, "commits required for cherry-pick start"
    end
    local parts = {}
    for _, c in ipairs(args.commits) do
        local r = safe_ref(c)
        if not r then return nil, "invalid commit: " .. tostring(c) end
        parts[#parts + 1] = shell_quote(r)
    end
    local cmd = "cherry-pick"
    if args.no_commit then cmd = cmd .. " -n" end
    if args.mainline and tonumber(args.mainline) then
        cmd = cmd .. " -m " .. tostring(math.floor(tonumber(args.mainline)))
    end
    cmd = cmd .. " " .. table.concat(parts, " ")
    return run_git(cwd, cmd, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
end

function tool_handlers.git_revert(cwd, args)
    local action = args.action or "start"
    if action == "continue" or action == "abort" or action == "skip" then
        return run_git(cwd, "revert --" .. action, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
    end
    if not args.commits or #args.commits == 0 then
        return nil, "commits required for revert start"
    end
    local parts = {}
    for _, c in ipairs(args.commits) do
        local r = safe_ref(c)
        if not r then return nil, "invalid commit: " .. tostring(c) end
        parts[#parts + 1] = shell_quote(r)
    end
    local cmd = "revert"
    if args.no_commit then cmd = cmd .. " -n" end
    -- -m is --mainline (parent number for merge commits), not a commit message
    if args.mainline and tonumber(args.mainline) then
        cmd = cmd .. " -m " .. tostring(math.floor(tonumber(args.mainline)))
    end
    cmd = cmd .. " -- " .. table.concat(parts, " ")
    -- GIT_EDITOR=true keeps the prepared default revert message without a TTY
    return run_git(cwd, cmd, GIT_HIST_WAIT_CAP, NO_EDITOR_ENV)
end

function tool_handlers.git_tag(cwd, args)
    local action = args.action or "list"
    if action == "list" then
        local cmd = "tag -l"
        if args.list_pattern and args.list_pattern ~= "" then
            -- patterns can contain * ; quote tightly, block shell metas beyond glob
            local pat = args.list_pattern
            if pat:match("[\n\r;|&`$]") then return nil, "invalid list_pattern" end
            cmd = cmd .. " " .. shell_quote(pat)
        end
        return run_git(cwd, cmd)
    elseif action == "create" then
        local name = safe_arg(args.name)
        if not name then return nil, "name required for create" end
        local cmd = "tag"
        if args.force then
            if not args._unrestricted then
                return nil, "force tag requires unrestricted sandbox"
            end
            cmd = cmd .. " -f"
        end
        if args.message and args.message ~= "" then
            cmd = cmd .. " -a -m " .. shell_quote(args.message)
        end
        cmd = cmd .. " " .. shell_quote(name)
        if args.ref and args.ref ~= "" then
            local r = safe_ref(args.ref)
            if not r then return nil, "invalid ref" end
            cmd = cmd .. " " .. shell_quote(r)
        end
        return run_git(cwd, cmd, GIT_WAIT_CAP, NO_EDITOR_ENV)
    elseif action == "delete" then
        local name = safe_arg(args.name)
        if not name then return nil, "name required for delete" end
        return run_git(cwd, "tag -d " .. shell_quote(name))
    end
    return nil, "unknown tag action: " .. tostring(action)
end

function tool_handlers.git_blame(cwd, args)
    if not args.path or args.path == "" then return nil, "path required" end
    local sp, err = safe_path(args.path)
    if not sp then return nil, err end
    local cmd = "blame"
    if args.ref and args.ref ~= "" then
        local r = safe_ref(args.ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    end
    cmd = cmd .. " -- " .. shell_quote(sp)
    return run_git(cwd, cmd)
end

function tool_handlers.git_reflog(cwd, args)
    local count = args.count or 20
    if type(count) ~= "number" then count = tonumber(count) or 20 end
    count = math.floor(count)
    if count < 1 then count = 1 end
    if count > 200 then count = 200 end
    local cmd = "reflog -n " .. tostring(count)
    if args.ref and args.ref ~= "" then
        local r = safe_ref(args.ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_clean(cwd, args)
    local force = args.force and true or false
    -- Default dry-run when force is not set (safe preview)
    local dry_run = args.dry_run
    if dry_run == nil then dry_run = not force end
    if force and not args._unrestricted then
        return nil, "git clean -f requires unrestricted sandbox; use dry_run=true to preview"
    end
    if not force and not dry_run then
        return nil, "refusing to clean without dry_run=true or force=true"
    end
    local cmd = "clean"
    if dry_run then cmd = cmd .. " -n" end
    if force then cmd = cmd .. " -f" end
    if args.directories then cmd = cmd .. " -d" end
    if args.ignored then cmd = cmd .. " -x" end
    if args.paths and #args.paths > 0 then
        local q, err = quote_paths(args.paths)
        if not q then return nil, err end
        cmd = cmd .. " -- " .. q
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_rev_parse(cwd, args)
    local rev = safe_ref(args.rev or "HEAD")
    if not rev then return nil, "invalid rev" end
    local cmd = "rev-parse"
    if args.verify then cmd = cmd .. " --verify" end
    if args.abbrev_ref then cmd = cmd .. " --abbrev-ref" end
    if args.short then cmd = cmd .. " --short" end
    cmd = cmd .. " " .. shell_quote(rev)
    return run_git(cwd, cmd)
end

function tool_handlers.git_worktree(cwd, args)
    local action = args.action or "list"
    -- Site workspace root (MCP client cwd). path is resolved here, not against repo cwd.
    local workspace = args._workspace_root or cwd

    local function wt_path(raw, allow_abs)
        local abs, rel, err = resolve_worktree_path(workspace, raw, {allow_abs = allow_abs and true or false})
        if not abs then return nil, nil, err end
        return abs, rel, nil
    end

    if action == "list" then
        local cmd = "worktree list"
        if args.verbose then cmd = cmd .. " -v" end
        return run_git(cwd, cmd)
    elseif action == "add" then
        if not args.path or args.path == "" then return nil, "path required for worktree add" end
        -- add: workspace-relative only (delivers dir=<path> under site root)
        local abs, rel, perr = wt_path(args.path, false)
        if not abs then return nil, perr end
        if args.branch and args.detach then
            return nil, "branch and detach are mutually exclusive"
        end
        -- Skip LFS smudge for this checkout only (no repo config mutation).
        local cmd = git_lfs_skip_c_flags() .. "worktree add"
        if args.force then
            if not args._unrestricted then
                return nil, "force worktree add requires unrestricted sandbox"
            end
            cmd = cmd .. " -f"
        end
        if args.detach then
            cmd = cmd .. " --detach"
        elseif args.branch and args.branch ~= "" then
            local b = safe_arg(args.branch)
            if not b then return nil, "invalid branch name" end
            cmd = cmd .. " -b " .. shell_quote(b)
        end
        cmd = cmd .. " " .. shell_quote(abs)
        if args.ref and args.ref ~= "" then
            local r = safe_ref(args.ref)
            if not r then return nil, "invalid ref" end
            cmd = cmd .. " " .. shell_quote(r)
        end
        local out, err = run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
        -- Annotate success so agents know workspace-relative dir= for follow-up tools.
        if not err then
            local meta = string.format(
                "\n[worktree] path_requested=%s path_resolved=%s workspace_dir=%s",
                tostring(args.path), abs, rel or args.path
            )
            out = (out or "") .. meta
        elseif type(out) == "string"
            and (out:find("git-lfs", 1, true) or out:find("filter-process", 1, true)) then
            err = err .. " (LFS filter still failed after command-level skip;"
                .. " install git-lfs on host PATH or relax filter.lfs in repo config)"
        end
        return out, err
    elseif action == "remove" then
        if not args.path or args.path == "" then return nil, "path required for worktree remove" end
        local abs, _, perr = wt_path(args.path, true)
        if not abs then return nil, perr end
        local cmd = "worktree remove"
        if args.force then
            if not args._unrestricted then
                return nil, "force worktree remove requires unrestricted sandbox"
            end
            cmd = cmd .. " --force"
        end
        cmd = cmd .. " " .. shell_quote(abs)
        return run_git(cwd, cmd)
    elseif action == "move" then
        if not args.path or args.path == "" then return nil, "path required for worktree move" end
        if not args.new_path or args.new_path == "" then return nil, "new_path required for worktree move" end
        local abs, _, perr = wt_path(args.path, true)
        if not abs then return nil, perr end
        -- Destination must be workspace-relative (same as add) so trees stay in sandbox.
        local nabs, _, nerr = wt_path(args.new_path, false)
        if not nabs then return nil, nerr end
        return run_git(cwd, "worktree move " .. shell_quote(abs) .. " " .. shell_quote(nabs))
    elseif action == "lock" then
        if not args.path or args.path == "" then return nil, "path required for worktree lock" end
        local abs, _, perr = wt_path(args.path, true)
        if not abs then return nil, perr end
        local cmd = "worktree lock"
        if args.reason and args.reason ~= "" then
            cmd = cmd .. " --reason " .. shell_quote(args.reason)
        end
        cmd = cmd .. " " .. shell_quote(abs)
        return run_git(cwd, cmd)
    elseif action == "unlock" then
        if not args.path or args.path == "" then return nil, "path required for worktree unlock" end
        local abs, _, perr = wt_path(args.path, true)
        if not abs then return nil, perr end
        return run_git(cwd, "worktree unlock " .. shell_quote(abs))
    elseif action == "prune" then
        local cmd = "worktree prune"
        if args.verbose then cmd = cmd .. " -v" end
        return run_git(cwd, cmd)
    end
    return nil, "unknown worktree action: " .. tostring(action)
end

function tool_handlers.git_bisect(cwd, args)
    local action = args.action
    if not action or action == "" then
        return nil, "action required (start|good|bad|skip|reset|log|replay)"
    end
    if action == "log" then
        return run_git(cwd, "bisect log")
    elseif action == "reset" then
        local cmd = "bisect reset"
        if args.rev and args.rev ~= "" then
            local r = safe_ref(args.rev)
            if not r then return nil, "invalid rev" end
            cmd = cmd .. " " .. shell_quote(r)
        end
        return run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
    elseif action == "replay" then
        if not args.path or args.path == "" then return nil, "path required for bisect replay" end
        local sp, perr = safe_path(args.path)
        if not sp then return nil, perr end
        return run_git(cwd, "bisect replay " .. shell_quote(sp), GIT_HIST_WAIT_CAP)
    elseif action == "start" then
        local cmd = "bisect start"
        if args.no_checkout then cmd = cmd .. " --no-checkout" end
        -- git bisect start [<bad> [<good>...]]
        local bad = args.bad
        if bad and bad ~= "" then
            local b = safe_ref(bad)
            if not b then return nil, "invalid bad ref" end
            cmd = cmd .. " " .. shell_quote(b)
            local good = args.good
            if good and good ~= "" then
                local g = safe_ref(good)
                if not g then return nil, "invalid good ref" end
                cmd = cmd .. " " .. shell_quote(g)
            end
            if args.goods and #args.goods > 0 then
                for _, gref in ipairs(args.goods) do
                    local g = safe_ref(gref)
                    if not g then return nil, "invalid good ref in goods" end
                    cmd = cmd .. " " .. shell_quote(g)
                end
            end
        elseif (args.good and args.good ~= "") or (args.goods and #args.goods > 0) then
            return nil, "start with good/goods also requires bad (or call start then good/bad separately)"
        end
        return run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
    elseif action == "good" or action == "bad" or action == "skip" then
        -- Prefer explicit bad/good field, then rev, else mark current HEAD
        local rev = nil
        if action == "bad" and args.bad and args.bad ~= "" then
            rev = args.bad
        elseif action == "good" and args.good and args.good ~= "" then
            rev = args.good
        elseif args.rev and args.rev ~= "" then
            rev = args.rev
        end
        local cmd = "bisect " .. action
        if rev then
            local r = safe_ref(rev)
            if not r then return nil, "invalid rev" end
            cmd = cmd .. " " .. shell_quote(r)
        end
        return run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
    end
    return nil, "unknown bisect action: " .. tostring(action)
        .. " (run is not supported; mark good/bad after each test step)"
end

function tool_handlers.git_grep(cwd, args)
    if not args.pattern or args.pattern == "" then return nil, "pattern required" end
    if args.pattern:match("[\n\r]") then return nil, "invalid pattern" end
    local cmd = "grep"
    if args.fixed then cmd = cmd .. " -F" else cmd = cmd .. " -E" end
    if args.ignore_case then cmd = cmd .. " -i" end
    if args.word then cmd = cmd .. " -w" end
    if args.count then
        cmd = cmd .. " -c"
    elseif args.files_with_matches then
        cmd = cmd .. " -l"
    elseif args.line_number ~= false then
        cmd = cmd .. " -n"
    end
    if args.max_count ~= nil then
        local m = math.floor(tonumber(args.max_count) or 0)
        if m < 1 then return nil, "invalid max_count" end
        cmd = cmd .. " -m " .. tostring(m)
    end
    cmd = cmd .. " -e " .. shell_quote(args.pattern)
    if args.ref and args.ref ~= "" then
        local r = safe_ref(args.ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    end
    if args.paths and #args.paths > 0 then
        local q, err = quote_paths(args.paths)
        if not q then return nil, err end
        cmd = cmd .. " -- " .. q
    end
    -- git grep exits 1 when there are no matches; treat that as empty result, not error.
    local out, err = run_git(cwd, cmd)
    if err and out ~= nil and not out:find("fatal", 1, true) then
        return out ~= "" and out or "(no matches)"
    end
    return out, err
end

function tool_handlers.git_ls_files(cwd, args)
    local cmd = "ls-files"
    if args.stage then cmd = cmd .. " -s" end
    if args.others then cmd = cmd .. " --others" end
    if args.modified then cmd = cmd .. " -m" end
    if args.deleted then cmd = cmd .. " -d" end
    if args.cached then cmd = cmd .. " -c" end
    if args.ignored then
        cmd = cmd .. " -i --exclude-standard"
    elseif args.others then
        cmd = cmd .. " --exclude-standard"
    end
    if args.paths and #args.paths > 0 then
        local q, err = quote_paths(args.paths)
        if not q then return nil, err end
        cmd = cmd .. " -- " .. q
    end
    local out = run_git(cwd, cmd)
    if out ~= nil and out == "" then return "(no files)" end
    return out
end

function tool_handlers.git_describe(cwd, args)
    local cmd = "describe"
    if args.tags then cmd = cmd .. " --tags" end
    if args.all then cmd = cmd .. " --all" end
    if args.long then cmd = cmd .. " --long" end
    if args.contains then cmd = cmd .. " --contains" end
    if args.dirty then cmd = cmd .. " --dirty" end
    if args.ref and args.ref ~= "" then
        local r = safe_ref(args.ref)
        if not r then return nil, "invalid ref" end
        cmd = cmd .. " " .. shell_quote(r)
    end
    return run_git(cwd, cmd)
end

function tool_handlers.git_shortlog(cwd, args)
    local src = "log --no-merges"
    if args.count ~= nil then
        local n = math.floor(tonumber(args.count) or 0)
        if n < 1 then return nil, "invalid count" end
        src = src .. " -n " .. tostring(n)
    end
    local ref = args.ref
    if ref and ref ~= "" then
        local r = safe_ref(ref)
        if not r then return nil, "invalid ref" end
        src = src .. " " .. shell_quote(r)
    else
        src = src .. " HEAD"
    end
    local sl = "shortlog"
    if args.summary ~= false then sl = sl .. " -s" end
    if args.numbered ~= false then sl = sl .. " -n" end
    if args.email then sl = sl .. " -e" end
    -- Pipe git log into git shortlog so it never tries to read a TTY / start a pager.
    return run_git(cwd, src .. " | git -C " .. shell_quote(cwd) .. " " .. sl)
end

function tool_handlers.git_mv(cwd, args)
    local src, serr = safe_path(args.source)
    if not src then return nil, serr or "source required" end
    local dst, derr = safe_path(args.dest)
    if not dst then return nil, derr or "dest required" end
    local cmd = "mv"
    if args.force then
        if not args._unrestricted then
            return nil, "git mv -f (overwrite) requires unrestricted sandbox"
        end
        cmd = cmd .. " -f"
    end
    cmd = cmd .. " -- " .. shell_quote(src) .. " " .. shell_quote(dst)
    return run_git(cwd, cmd)
end

function tool_handlers.git_restore(cwd, args)
    if not args.paths or #args.paths == 0 then return nil, "paths required" end
    local q, qerr = quote_paths(args.paths)
    if not q then return nil, qerr end
    local staged = args.staged and true or false
    local worktree = args.worktree
    if worktree == nil then worktree = not staged end
    -- Discarding worktree changes is irreversible; gate to unrestricted.
    if worktree and not args._unrestricted then
        return nil, "git restore --worktree discards uncommitted changes; requires unrestricted sandbox (staged=true unstages safely)"
    end
    local cmd = "restore"
    if staged then cmd = cmd .. " --staged" end
    if worktree then cmd = cmd .. " --worktree" end
    if args.source and args.source ~= "" then
        local r = safe_ref(args.source)
        if not r then return nil, "invalid source" end
        cmd = cmd .. " --source " .. shell_quote(r)
    end
    cmd = cmd .. " -- " .. q
    return run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
end

function tool_handlers.git_submodule(cwd, args)
    local action = args.action or "status"
    local path
    if args.path and args.path ~= "" then
        local sp, perr = safe_path(args.path)
        if not sp then return nil, perr end
        path = sp
    end
    if action == "status" then
        local cmd = "submodule status"
        if args.recursive then cmd = cmd .. " --recursive" end
        if path then cmd = cmd .. " -- " .. shell_quote(path) end
        return run_git(cwd, cmd)
    elseif action == "init" then
        local cmd = "submodule init"
        if path then cmd = cmd .. " -- " .. shell_quote(path) end
        return run_git(cwd, cmd)
    elseif action == "sync" then
        local cmd = "submodule sync"
        if args.recursive then cmd = cmd .. " --recursive" end
        if path then cmd = cmd .. " -- " .. shell_quote(path) end
        return run_git(cwd, cmd)
    elseif action == "update" then
        local cmd = "submodule update"
        if args.init then cmd = cmd .. " --init" end
        if args.recursive then cmd = cmd .. " --recursive" end
        if args.remote then cmd = cmd .. " --remote" end
        if args.force then cmd = cmd .. " --force" end
        if path then cmd = cmd .. " -- " .. shell_quote(path) end
        return run_git(cwd, cmd, GIT_NET_WAIT_CAP, NO_EDITOR_ENV)
    elseif action == "add" then
        if not args.url or args.url == "" then return nil, "url required for add" end
        if args.url:match("[\n\r;&|`$(){}]") then return nil, "invalid url" end
        if args.url:match("^%-") then return nil, "invalid url (leading dash)" end
        local cmd = "submodule add"
        if args.force then cmd = cmd .. " --force" end
        if args.branch and args.branch ~= "" then
            local b = safe_arg(args.branch)
            if not b then return nil, "invalid branch name" end
            cmd = cmd .. " -b " .. shell_quote(b)
        end
        cmd = cmd .. " -- " .. shell_quote(args.url)
        if path then cmd = cmd .. " " .. shell_quote(path) end
        return run_git(cwd, cmd, GIT_NET_WAIT_CAP, NO_EDITOR_ENV)
    elseif action == "deinit" then
        local cmd = "submodule deinit"
        if args.force then cmd = cmd .. " --force" end
        if path then
            cmd = cmd .. " -- " .. shell_quote(path)
        else
            cmd = cmd .. " --all"
        end
        return run_git(cwd, cmd)
    elseif action == "foreach" then
        if not args.command or args.command == "" then
            return nil, "command required for foreach"
        end
        -- Allow only commands from the restricted whitelist; shell metacharacters are blocked.
        if args.command:match("[\n\r;&|`$(){}<>]") then
            return nil, "invalid foreach command (no shell metacharacters allowed)"
        end
        local head = args.command:match("^%s*(%S+)")
        local git_sub = head == "git" and (args.command:match("^%s*git%s+(%S+)") or "") or nil
        local allowed_plain = {pwd = true, echo = true, ["true"] = true}
        local allowed_git = {
            status = true, log = true, diff = true, show = true, branch = true,
            describe = true, ["rev-parse"] = true, remote = true, config = true,
            ["ls-files"] = true, tag = true, blame = true, shortlog = true, reflog = true,
        }
        local ok = false
        if head == "git" then
            ok = allowed_git[git_sub] or false
        else
            ok = allowed_plain[head] or false
        end
        if not ok then
            return nil, "foreach command not allowed (restricted whitelist: git status/log/diff/show/branch/describe/rev-parse/remote/config/ls-files/tag/blame/shortlog/reflog, or pwd/echo)"
        end
        local cmd = "submodule foreach"
        if args.recursive then cmd = cmd .. " --recursive" end
        cmd = cmd .. " " .. shell_quote(args.command)
        return run_git(cwd, cmd, GIT_HIST_WAIT_CAP)
    end
    return nil, "unknown submodule action: " .. tostring(action)
        .. " (status|add|init|update|sync|foreach|deinit)"
end

-- Validate tool arguments for dangerous patterns (skipped when unrestricted)
local function check_safety(args_str)
    if not args_str or args_str == "" then return true end
    if has_dangerous_pattern(args_str) then
        return false, "dangerous git operation blocked"
    end
    return true
end

-- Connect: create a git client for the given cwd.
-- Does NOT require cwd to be a git repo (git_init needs to work on non-repos).
-- Individual tools will return errors if git commands fail.
-- opts.unrestricted=true (root + SANDBOX_UNRESTRICTED=1): skip BLOCKED_PATTERNS
-- and allow force push / force branch delete / hard reset via explicit flags.
function M.connect(opts)
    opts = opts or {}
    local cwd = opts.cwd
    if not cwd or cwd == "" then return nil, "cwd required" end

    local client = setmetatable({
        _cwd = cwd,
        _user_id = opts.user_id,
        _slug = opts.slug,
        _unrestricted = opts.unrestricted and true or false,
        _initialized = true,
        _disconnected = false,
        _tools = nil,
        _server_info = {name = "builtin-git"},
    }, mt)
    return client
end

function mt:list_tools()
    if not self._initialized then return nil, "not initialized" end
    self._tools = TOOLS
    return TOOLS
end

-- Resolve effective cwd from base + optional relative dir.
-- dir must be a relative path within base (no ".." components, no leading /).
local function resolve_cwd(base, dir)
    if not dir or dir == "" then return base end
    if type(dir) ~= "string" then return nil, "dir must be a string" end
    if dir:match("%.%.") then return nil, "path traversal not allowed in dir" end
    if dir:match("[;&|`$(){}]") then return nil, "invalid dir" end

    -- Absolute path: try to match against a symlink/subdir under base.
    if dir:match("^/") then
        local resolved = dir:gsub("/+$", "")
        -- Check if it's literally base/something (subpath of workspace)
        if resolved:sub(1, #base + 1) == base .. "/" then
            local rel = resolved:sub(#base + 2)
            if rel ~= "" and not rel:match("%.%.") then
                return base .. "/" .. rel
            end
        end
        -- Check if a symlink under base points to this absolute path (inode match)
        local matched_name
        local target_attr = lfs.attributes(resolved)
        if target_attr then
            pcall(function()
                for name in lfs.dir(base) do
                    if name ~= "." and name ~= ".." then
                        local sub = base .. "/" .. name
                        local sattr = lfs.symlinkattributes(sub)
                        if sattr and sattr.mode == "link" then
                            local sub_real = lfs.attributes(sub)
                            if sub_real and sub_real.dev == target_attr.dev
                                and sub_real.ino == target_attr.ino then
                                matched_name = name
                            end
                        end
                    end
                end
            end)
        end
        if matched_name then
            return base .. "/" .. matched_name
        end
        return nil, "dir must be relative (absolute path given: " .. dir
            .. "); use the directory name under your workspace, e.g. dir=\""
            .. (dir:match("([^/]+)/?$") or "repo") .. "\""
    end

    return base .. "/" .. dir
end

-- Lazy-built allowed-keys map: tool name → set of schema property keys.
-- Rejects typos/unsupported args early instead of silently ignoring them.
local _allowed_args_cache
local function allowed_args_for(name)
    if not _allowed_args_cache then
        _allowed_args_cache = {}
        for _, tool in ipairs(TOOLS) do
            local set = {}
            local props = tool.inputSchema and tool.inputSchema.properties
            if props then
                for k in pairs(props) do set[k] = true end
            end
            _allowed_args_cache[tool.name] = set
        end
    end
    return _allowed_args_cache[name]
end

function mt:call_tool(name, arguments, context)
    if not self._initialized then return nil, "not initialized" end
    arguments = arguments or {}

    local handler = tool_handlers[name]
    if not handler then
        return nil, "unknown git tool: " .. tostring(name)
    end

    -- Reject unknown argument keys (typos, unsupported options).
    -- Internal flags are derived from the client, never accepted from callers.
    local allowed = allowed_args_for(name)
    if allowed then
        for k in pairs(arguments) do
            if type(k) == "string" and not allowed[k] then
                local keys = {}
                for ak in pairs(allowed) do keys[#keys + 1] = ak end
                table.sort(keys)
                return nil, "unknown argument for " .. name .. ": " .. k
                    .. " (allowed: " .. table.concat(keys, ", ") .. ")"
            end
        end
    end

    -- Safety check: inspect flag-like string arguments for dangerous patterns.
    -- Unrestricted clients (root + SANDBOX_UNRESTRICTED=1) skip the block list
    -- so force push / hard reset / -D etc. can be used intentionally.
if not self._unrestricted then
        -- Free-text fields that are always shell_quoted by handlers (not flag injection vectors)
        -- Free-text fields that handlers always shell_quote or validate specifically
        -- (not flag-injection vectors), so exempt them from the block-pattern scan.
        local skip_keys = {
            message = true, value = true, dir = true, reason = true,
            pattern = true, command = true, source = true, url = true,
        }
        local check_parts = {name}
        for k, v in pairs(arguments) do
            if type(v) == "string" and not skip_keys[k] then
                check_parts[#check_parts + 1] = v
            end
        end
        local args_str = table.concat(check_parts, " ")
        local safe, err = check_safety(args_str)
        if not safe then return nil, err end
    end

    -- Resolve effective working directory (optionally into a subdir of the base)
    local cwd, cwd_err = resolve_cwd(self._cwd, arguments.dir)
    if not cwd then return nil, cwd_err end

    -- Handlers that gate force/hard options check args._unrestricted.
    -- git_worktree resolves path against site workspace (self._cwd), not repo cwd.
    -- Do not mutate caller's table.
    local call_args = arguments
    if self._unrestricted or name == "git_worktree" then
        call_args = {}
        for k, v in pairs(arguments) do call_args[k] = v end
        if self._unrestricted then call_args._unrestricted = true end
        if name == "git_worktree" then call_args._workspace_root = self._cwd end
    end

    -- Coroutine-local contexts isolate concurrent calls, including pooled clients.
    -- Restore the previous scope on success/error so nested calls remain safe.
    local thread = coroutine.running()
    local previous = call_scopes[thread]
    local scope = {user_id = self._user_id, slug = self._slug,
        context = {tool_call_id = context and context.tool_call_id,
            thread_id = context and context.thread_id,
            is_stopped = context and context.is_stopped}, processes = json.array()}
    call_scopes[thread] = scope
    local ok, output, exec_err = pcall(handler, cwd, call_args)
    call_scopes[thread] = previous
    if not ok then exec_err = tostring(output); output = nil end

    -- Format as MCP tool result
    local content = json.array()
    if output and output ~= "" then
        table.insert(content, {type = "text", text = output})
    end
    if exec_err then
        table.insert(content, {type = "text", text = "[error] " .. exec_err})
    end
    if #content == 0 then
        table.insert(content, {type = "text", text = "(no output)"})
    end

    local result = {content = content}
    if #scope.processes > 0 then
        result.processes = scope.processes
        result.process = scope.processes[#scope.processes]
        result.process_id = result.process.id
    end
    return result
end

function mt:call(method, params, timeout)
    -- Stub: git client doesn't use JSON-RPC
    return {result = json.object()}, nil
end

function mt:notify(method, params)
    -- Stub: no-op
end

function mt:diagnostic()
    if not self._initialized then return " [not initialized]" end
    local branch, _ = run_git(self._cwd, "rev-parse --abbrev-ref HEAD")
    if branch and branch:match("%S") then
        return " [git: " .. branch:gsub("%s+$", "") .. "]"
    end
    return " [git: no repo]"
end

function mt:close()
    self._initialized = false
end

return M
