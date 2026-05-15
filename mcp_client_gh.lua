-- mcp_client_gh.lua: Built-in GitHub CLI (gh) MCP client
-- Uses the shared process manager under the live event loop, optional dir=,
-- and restricted flag injection checks. Requires `gh` on PATH (and auth via
-- GH_TOKEN / gh auth login on the host).
-- Includes gh_api body (--input -), gh_pr_comment / gh_issue_comment.

local process_manager = require "process_manager"
local json = require "fan.json"
local lfs = require "lfs"

local M = {}
local mt = {}
mt.__index = mt

local MAX_OUTPUT = 50 * 1024
local GH_WAIT_CAP = 30

-- Block shell/flag injection in restricted mode (string args scanned).
local BLOCKED_PATTERNS = {
    "%-%-force", "%-f%s", "%-f$",
    "rm%s+%-rf", "sudo", "curl%s", "wget%s",
    "eval%s", "bash%s%-c", "sh%s%-c",
}

local function shell_quote(s)
    if not s or s == "" then return "''" end
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function check_safety(args_str)
    for _, pat in ipairs(BLOCKED_PATTERNS) do
        if args_str:match(pat) then
            return false, "dangerous gh operation blocked (restricted sandbox)"
        end
    end
    return true
end

local function safe_arg(s)
    if not s or s == "" then return nil end
    if s:match("[;&|`$(){}%s]") then return nil end
    if s:match("^%-") then return nil end
    return s
end

local function resolve_gh_bin()
    local search = {}
    local seen = {}
    local function add(p)
        if p and p ~= "" and not seen[p] then
            seen[p] = true
            table.insert(search, p)
        end
    end
    local env_path = os.getenv("PATH") or ""
    for p in env_path:gmatch("[^:]+") do add(p) end
    add("/usr/local/bin")
    add("/opt/homebrew/bin")
    add("/usr/bin")
    add("/bin")
    add("/usr/sbin")
    add("/sbin")

    for _, dir in ipairs(search) do
        local full = dir .. "/gh"
        local attr = lfs.attributes(full)
        if attr and attr.mode == "file" then
            return full
        end
    end
    return nil
end

-- Run `gh ...` through the shared one-shot process lifecycle.
-- output [, err]
local function run_gh(cwd, args, stdin_data)
    local gh_bin = resolve_gh_bin()
    if not gh_bin then
        return nil, "gh executable not found (checked PATH and common bin dirs)"
    end

    local cmd = shell_quote(gh_bin) .. " " .. args .. " 2>&1"
    if cwd and cwd ~= "" then
        cmd = "cd " .. shell_quote(cwd) .. " && " .. cmd
    end
    local result, spawn_err = process_manager.run({
        command = {"/bin/sh", "-c", cmd},
        stdin = stdin_data,
        timeout = GH_WAIT_CAP,
        capture_limit = MAX_OUTPUT,
        process_group = true,
        owner = {kind = "gh"},
    })
    if not result then
        return nil, "failed to execute gh: " .. tostring(spawn_err)
    end
    local output = result.stdout
    if result.truncated then output = output .. "\n... [truncated at 50KB]" end
    if result.timed_out then
        return output, "gh timed out after " .. tostring(GH_WAIT_CAP) .. "s"
    end
    local exit_code = result.exit_code
    if exit_code ~= 0 then
        local err = "gh exited with code " .. tostring(exit_code)
        if output:find("not logged into", 1, true) or output:find("authentication", 1, true) then
            err = err .. " (gh auth required: set GH_TOKEN or run `gh auth login` on the host)"
        end
        return output, err
    end
    return output
end

local DIR_PROP = {
    type = "string",
    description = "subdirectory of the workspace to use as cwd (relative, no leading /). Omit to use workspace root.",
}

local function props_with_dir(extra)
    local p = {dir = DIR_PROP}
    if extra then
        for k, v in pairs(extra) do p[k] = v end
    end
    return p
end

local TOOLS = {
    {
        name = "gh_auth_status",
        description = "Show gh authentication status (gh auth status).",
        inputSchema = {type = "object", properties = props_with_dir(), required = json.array()},
    },
    {
        name = "gh_repo_view",
        description = "View repository metadata (gh repo view). Optional repo like owner/name.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                repo = {type = "string", description = "owner/name (default: current repo from cwd)"},
                json = {type = "boolean", description = "if true, request JSON fields (name,owner,url,defaultBranchRef)"},
            }),
        },
    },
    {
        name = "gh_pr_list",
        description = "List pull requests (gh pr list).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                state = {type = "string", description = "open|closed|merged|all (default open)"},
                limit = {type = "integer", description = "max PRs (default 20)"},
                author = {type = "string", description = "filter by author login"},
            }),
        },
    },
    {
        name = "gh_pr_view",
        description = "View a pull request (gh pr view). number or URL or branch.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                pr = {type = "string", description = "PR number, URL, or head branch (required)"},
                comments = {type = "boolean", description = "include comments"},
            }),
            required = json.array({"pr"}),
        },
    },
    {
        name = "gh_pr_create",
        description = "Create a pull request (gh pr create). Restricted sandbox blocks --force-style flags only; still requires host gh auth.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                title = {type = "string", description = "PR title (required)"},
                body = {type = "string", description = "PR body"},
                base = {type = "string", description = "base branch"},
                head = {type = "string", description = "head branch"},
                draft = {type = "boolean", description = "create as draft"},
            }),
            required = json.array({"title"}),
        },
    },
    {
        name = "gh_issue_list",
        description = "List issues (gh issue list).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                state = {type = "string", description = "open|closed|all (default open)"},
                limit = {type = "integer", description = "max issues (default 20)"},
                label = {type = "string", description = "filter by label"},
            }),
        },
    },
    {
        name = "gh_issue_view",
        description = "View an issue (gh issue view).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                issue = {type = "string", description = "issue number or URL (required)"},
                comments = {type = "boolean", description = "include comments"},
            }),
            required = json.array({"issue"}),
        },
    },
    {
        name = "gh_issue_create",
        description = "Create an issue (gh issue create).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                title = {type = "string", description = "issue title (required)"},
                body = {type = "string", description = "issue body"},
                label = {type = "string", description = "comma-separated labels"},
            }),
            required = json.array({"title"}),
        },
    },
    {
        name = "gh_run_list",
        description = "List GitHub Actions runs (gh run list).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                limit = {type = "integer", description = "max runs (default 10)"},
                workflow = {type = "string", description = "workflow name or file"},
                status = {type = "string", description = "queued|in_progress|completed|…"},
            }),
        },
    },
    {
        name = "gh_pr_comment",
        description = "Comment on a pull request (gh pr comment). Requires host gh auth.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                pr = {type = "string", description = "PR number, URL, or head branch (required)"},
                body = {type = "string", description = "comment body (required)"},
            }),
            required = json.array({"pr", "body"}),
        },
    },
    {
        name = "gh_issue_comment",
        description = "Comment on an issue (gh issue comment). Requires host gh auth.",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                issue = {type = "string", description = "issue number or URL (required)"},
                body = {type = "string", description = "comment body (required)"},
            }),
            required = json.array({"issue", "body"}),
        },
    },
    {
        name = "gh_api",
        description = "Call GitHub REST API via gh api (GET by default). path is required, e.g. repos/owner/name. Query string is allowed inside path (e.g. orgs/foo/repos?per_page=100&page=2). Optional body is JSON string (or raw) sent as request body via --input - for POST/PUT/PATCH. paginate=true fetches all pages via --paginate (GET/HEAD only).",
        inputSchema = {
            type = "object",
            properties = props_with_dir({
                path = {type = "string", description = "API path without leading slash, e.g. repos/octocat/hello-world; query string allowed (per_page/page/…)"},
                method = {type = "string", description = "HTTP method (default GET)"},
                body = {type = "string", description = "request body (JSON string preferred); piped to gh api --input -"},
                field = {type = "string", description = "optional jq-like --jq expression for filtering"},
                paginate = {type = "boolean", description = "fetch all pages via gh api --paginate (GET/HEAD only)"},
            }),
            required = json.array({"path"}),
        },
    },
}

local tool_handlers = {}

function tool_handlers.gh_auth_status(cwd, _args)
    return run_gh(cwd, "auth status")
end

function tool_handlers.gh_repo_view(cwd, args)
    local parts = {"repo", "view"}
    local repo = safe_arg(args.repo)
    if repo then parts[#parts + 1] = repo end
    if args.json then
        parts[#parts + 1] = "--json"
        parts[#parts + 1] = "name,owner,url,description,defaultBranchRef,isPrivate"
    end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_pr_list(cwd, args)
    local parts = {"pr", "list"}
    local limit = tonumber(args.limit) or 20
    if limit < 1 then limit = 1 end
    if limit > 100 then limit = 100 end
    parts[#parts + 1] = "--limit"
    parts[#parts + 1] = tostring(math.floor(limit))
    local state = safe_arg(args.state)
    if state then
        parts[#parts + 1] = "--state"
        parts[#parts + 1] = state
    end
    local author = safe_arg(args.author)
    if author then
        parts[#parts + 1] = "--author"
        parts[#parts + 1] = author
    end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_pr_view(cwd, args)
    local pr = args.pr
    if type(pr) == "number" then
        pr = tostring(math.floor(pr))
    elseif type(pr) ~= "string" or pr == "" then
        return nil, "pr required (number, URL, or branch)"
    end
    -- digits, branch, or URL; no shell metacharacters / flag injection
    if pr:match("[;&|`$(){}%s]") or pr:match("^%-") then
        return nil, "invalid pr"
    end
    local parts = {"pr", "view", shell_quote(pr)}
    if args.comments then parts[#parts + 1] = "--comments" end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_pr_create(cwd, args)
    local title = args.title
    if type(title) ~= "string" or title == "" then return nil, "title required" end
    local parts = {"pr", "create", "--title", shell_quote(title)}
    if type(args.body) == "string" and args.body ~= "" then
        parts[#parts + 1] = "--body"
        parts[#parts + 1] = shell_quote(args.body)
    else
        parts[#parts + 1] = "--body"
        parts[#parts + 1] = shell_quote("")
    end
    local base = safe_arg(args.base)
    if base then parts[#parts + 1] = "--base"; parts[#parts + 1] = base end
    local head = safe_arg(args.head)
    if head then parts[#parts + 1] = "--head"; parts[#parts + 1] = head end
    if args.draft then parts[#parts + 1] = "--draft" end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_issue_list(cwd, args)
    local parts = {"issue", "list"}
    local limit = tonumber(args.limit) or 20
    if limit < 1 then limit = 1 end
    if limit > 100 then limit = 100 end
    parts[#parts + 1] = "--limit"
    parts[#parts + 1] = tostring(math.floor(limit))
    local state = safe_arg(args.state)
    if state then parts[#parts + 1] = "--state"; parts[#parts + 1] = state end
    local label = safe_arg(args.label)
    if label then parts[#parts + 1] = "--label"; parts[#parts + 1] = label end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_issue_view(cwd, args)
    local issue = args.issue
    if type(issue) == "number" then issue = tostring(math.floor(issue)) end
    if type(issue) ~= "string" or issue == "" then return nil, "issue required" end
    if issue:match("[;&|`$(){}%s]") or issue:match("^%-") then return nil, "invalid issue" end
    local parts = {"issue", "view", shell_quote(issue)}
    if args.comments then parts[#parts + 1] = "--comments" end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_issue_create(cwd, args)
    local title = args.title
    if type(title) ~= "string" or title == "" then return nil, "title required" end
    local parts = {"issue", "create", "--title", shell_quote(title)}
    if type(args.body) == "string" then
        parts[#parts + 1] = "--body"
        parts[#parts + 1] = shell_quote(args.body)
    else
        parts[#parts + 1] = "--body"
        parts[#parts + 1] = shell_quote("")
    end
    local label = safe_arg(args.label)
    if label then parts[#parts + 1] = "--label"; parts[#parts + 1] = label end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_run_list(cwd, args)
    local parts = {"run", "list"}
    local limit = tonumber(args.limit) or 10
    if limit < 1 then limit = 1 end
    if limit > 50 then limit = 50 end
    parts[#parts + 1] = "--limit"
    parts[#parts + 1] = tostring(math.floor(limit))
    local workflow = safe_arg(args.workflow)
    if workflow then parts[#parts + 1] = "--workflow"; parts[#parts + 1] = workflow end
    local status = safe_arg(args.status)
    if status then parts[#parts + 1] = "--status"; parts[#parts + 1] = status end
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_pr_comment(cwd, args)
    local pr = args.pr
    if type(pr) == "number" then
        pr = tostring(math.floor(pr))
    elseif type(pr) ~= "string" or pr == "" then
        return nil, "pr required (number, URL, or branch)"
    end
    if pr:match("[;&|`$(){}%s]") or pr:match("^%-") then
        return nil, "invalid pr"
    end
    local body = args.body
    if type(body) ~= "string" or body == "" then
        return nil, "body required"
    end
    local parts = {"pr", "comment", shell_quote(pr), "--body", shell_quote(body)}
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_issue_comment(cwd, args)
    local issue = args.issue
    if type(issue) == "number" then
        issue = tostring(math.floor(issue))
    elseif type(issue) ~= "string" or issue == "" then
        return nil, "issue required"
    end
    if issue:match("[;&|`$(){}%s]") or issue:match("^%-") then
        return nil, "invalid issue"
    end
    local body = args.body
    if type(body) ~= "string" or body == "" then
        return nil, "body required"
    end
    local parts = {"issue", "comment", shell_quote(issue), "--body", shell_quote(body)}
    return run_gh(cwd, table.concat(parts, " "))
end

function tool_handlers.gh_api(cwd, args)
    local path = args.path
    if type(path) ~= "string" or path == "" then return nil, "path required" end
    -- REST path with optional query string (?key=value&key2=value...). Path is
    -- shell_quoted before exec, so the extra chars carry no shell risk.
    -- Also allow search-query chars: + (space), : (qualifier), % (pct-encoding), " (phrase).
    if not path:match("^[%w%._%-%/=?&,:%\"+%%]+$") then return nil, "invalid api path" end
    local method = (type(args.method) == "string" and args.method ~= "") and args.method:upper() or "GET"
    local allowed = {GET = true, HEAD = true, POST = true, PUT = true, PATCH = true, DELETE = true}
    if not allowed[method] then return nil, "invalid method (GET/HEAD/POST/PUT/PATCH/DELETE)" end

    local body = nil
    if args.body ~= nil then
        if type(args.body) == "string" then
            body = args.body
        elseif type(args.body) == "table" then
            local ok_enc, enc = pcall(json.encode, args.body)
            if not ok_enc or type(enc) ~= "string" then
                return nil, "body table could not be JSON-encoded"
            end
            body = enc
        else
            return nil, "body must be a string or object"
        end
    end
    if body and (method == "GET" or method == "HEAD") then
        return nil, "body not allowed with " .. method
    end

    local paginate = args.paginate == true
    if paginate and method ~= "GET" and method ~= "HEAD" then
        return nil, "paginate is only supported with GET/HEAD"
    end

    local parts = {"api", shell_quote(path), "--method", method}
    if paginate then
        parts[#parts + 1] = "--paginate"
    end
    if body then
        parts[#parts + 1] = "--input"
        parts[#parts + 1] = "-"
    end
    if type(args.field) == "string" and args.field ~= "" then
        -- --jq expression: quote whole value
        parts[#parts + 1] = "--jq"
        parts[#parts + 1] = shell_quote(args.field)
    end
    return run_gh(cwd, table.concat(parts, " "), body)
end

function M.connect(opts)
    opts = opts or {}
    local cwd = opts.cwd
    if not cwd or cwd == "" then return nil, "cwd required" end
    local client = setmetatable({
        _cwd = cwd,
        _unrestricted = opts.unrestricted and true or false,
        _initialized = true,
        _disconnected = false,
        _tools = nil,
        _server_info = {name = "builtin-gh"},
    }, mt)
    return client
end

function mt:list_tools()
    if not self._initialized then return nil, "not initialized" end
    self._tools = TOOLS
    return TOOLS
end

local function resolve_cwd(base, dir)
    if not dir or dir == "" then return base end
    if type(dir) ~= "string" then return nil, "dir must be a string" end
    if dir:match("%.%.") then return nil, "path traversal not allowed in dir" end
    if dir:match("^/") then return nil, "dir must be relative" end
    if dir:match("[;&|`$(){}]") then return nil, "invalid dir" end
    return base .. "/" .. dir
end

function mt:call_tool(name, arguments)
    if not self._initialized then return nil, "not initialized" end
    arguments = arguments or {}
    local handler = tool_handlers[name]
    if not handler then
        return nil, "unknown gh tool: " .. tostring(name)
    end

    if not self._unrestricted then
        -- Free-text fields (title/body/api body/jq) are shell-quoted later; skip scan.
        local skip_keys = {title = true, body = true, dir = true, field = true}
        local check_parts = {name}
        for k, v in pairs(arguments) do
            if type(v) == "string" and not skip_keys[k] then
                check_parts[#check_parts + 1] = v
            end
        end
        local safe, err = check_safety(table.concat(check_parts, " "))
        if not safe then return nil, err end
    end

    local cwd, cwd_err = resolve_cwd(self._cwd, arguments.dir)
    if not cwd then return nil, cwd_err end

    local output, exec_err = handler(cwd, arguments)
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
    return {content = content}
end

function mt:call(method, params, timeout)
    return {result = json.object()}, nil
end

function mt:notify(method, params)
end

function mt:diagnostic()
    if not self._initialized then return " [not initialized]" end
    local out = run_gh(self._cwd, "auth status")
    if out and out:match("%S") then
        return " [gh: " .. out:gsub("%s+", " "):sub(1, 60) .. "]"
    end
    return " [gh]"
end

function mt:close()
    self._initialized = false
end

return M
