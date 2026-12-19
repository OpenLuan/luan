-- agent_tool_schemas.lua: OpenAI-style tool schemas + visibility filter (tools_for).
-- Split from agent_tools.lua so schema edits do not thrash the execute_tool facade.

local json = require "fan.json"
local chat_history = require "chat_history"
local agent_tools_fs_util = require "agent_tools_fs_util"
local get_bash_command_allowlist = agent_tools_fs_util.get_bash_command_allowlist

local SANDBOX_UNRESTRICTED = os.getenv("SANDBOX_UNRESTRICTED") == "1"

local M = {}

-- find tool is multi-line so description/glob docs stay editable (single 1k+ line broke edit_file).
local FIND_TOOL = {type = "function", ["function"] = {
    name = "find",
    description = "Recursive name lookup under path. name: plain text = basename substring; if it contains * ? or [ then shell glob (*.swift, **/*.lua; ** crosses /). type: f|d|l. Skips heavy dirs unless path= is inside them; FILE_SCAN_SKIP_DIRS in the site .env adds directory names for both find and grep. Caps results (default 200, max 500). Prefer over list_files for deep name search; use grep for content.",
    parameters = {type = "object", properties = {
        path = {type = "string", description = "start directory relative to workspace root (default empty = root)"},
        name = {type = "string", description = "plain = basename substring; with * ? [ = shell glob (*.swift, **/*.lua). Empty = all"},
        type = {type = "string", description = "optional type filter: f (file), d (directory), l (symlink)"},
        max_depth = {type = "integer", description = "max directory depth from path (default 20, max 50)"},
        limit = {type = "integer", description = "max results to return (default 200, max 500)"},
        offset = {type = "integer", description = "0-based result index for pagination (default 0)"},
    }},
}}

local TOOLS = {
    {type = "function", ["function"] = {
        name = "list_files",
        description = "List files and directories. Supports listing multiple directories in one call. Each directory returns at most 500 entries; when capped the result is {entries, truncated:true, shown, total, hint} instead of a bare array. Large JSON (over ~context_length/3, default 4KB) spills to tmp/list_files_...json as {type:\"path\", path, size} — use read_file on path.",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "single directory path relative to workspace root, empty for root"},
            paths = {type = "array", items = {type = "string"}, description = "multiple directory paths to list at once"},
        }},
    }},
    FIND_TOOL,
    {type = "function", ["function"] = {
        name = "file_history",
        description = "List successful file-write history for the current site, newest first, with optional path filtering. Set include_details=true to return complete arguments and results for each operation. For the first page, omit before_id; for later pages, pass the positive next_before_id returned by the previous page.",
        parameters = {type = "object", properties = {
            include_details = {type = "boolean", description = "include complete operation arguments and results, default false"},
            before_id = {type = "integer", description = "optional exclusive older-than id cursor. Omit this field for the first page; for subsequent pages, pass the positive next_before_id returned by the previous page. Do not use 0 or negative values."},
            limit = {type = "integer", description = "list page size, default 20, max 100"},
            path = {type = "string", description = "optional exact original path argument filter"},
        }},
    }},
    {type = "function", ["function"] = {
        name = "read_ai_skill",
        description = "Read exactly one file from the named AI skill requested by the user. The automatic system-prompt metadata list does not restrict explicit skill references. Defaults to SKILL.md. If SKILL.md references another file, read that file only when needed by passing its one-level path. Never bulk-read a skill directory; reads documentation only and never overrides normal tool permissions or safety rules.",
        parameters = {type = "object", properties = {
            name = {type = "string", description = "skill directory name under .skills; use the explicitly referenced name without substituting another skill"},
            path = {type = "string", description = "optional one-level file name under the skill directory; defaults to SKILL.md; no subdirectories or path traversal"},
        }, required = {"name"}},
    }},
    {type = "function", ["function"] = {
        name = "read_file",
        description = "Read text file content without trimming its final newline. Supports line range with from_line/to_line (1-based). Returns numbered lines (no fixed per-line cap) and preserves the file's final newline when the returned range reaches the last line. Overall reply ~40KB: mid-line over-budget keeps a line prefix; [!] notes truncation — do not use truncated text as edit_file old_content. Cannot read non-UTF-8.",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "file path relative to workspace root"},
            from_line = {type = "integer", description = "start line number (1-based, inclusive)"},
            to_line = {type = "integer", description = "end line number (1-based, inclusive)"},
        }, required = {"path"}},
    }},
    {type = "function", ["function"] = {
        name = "edit_file",
        description = "Replace lines from_line..to_line (1-based, inclusive) with new_content. old_content anchors the edit (per-line trim of leading/trailing whitespace; not truncated read_file output). old_content must cover the requested range unless allow_range_anchor=true. Same-file multi-edits: higher line numbers first (bottom-up).",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "file path"},
            from_line = {type = "integer", description = "start line to replace (1-based, inclusive)"},
            to_line = {type = "integer", description = "end line to replace (1-based, inclusive)"},
            old_content = {type = "string", description = "anchor text matching the requested range; not truncated"},
            new_content = {type = "string", description = "replacement content (can be multiple lines)"},
            allow_range_anchor = {type = "boolean", description = "explicitly allow short old_content to anchor a wider range; defaults to false"},
            preserve_empty_lines = {type = "boolean", description = "defaults to true: explicit old_content/new_content of \\n or \\r\\n represents one empty line; set false only for legacy parsing when necessary"},
        }, required = {"path", "from_line", "to_line", "old_content", "new_content"}},
    }},
    {type = "function", ["function"] = {
        name = "create_file",
        description = "Create or overwrite a file with content. Static-like extensions (js/css/html/images/...) outside static/ are rejected unless force=true (not for slug web access) or the path is under a linked (symlink) directory.",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "file path"},
            content = {type = "string", description = "file content"},
            force = {type = "boolean", description = "if true, skip static/ placement check for non-public project assets"},
        }, required = {"path", "content"}},
    }},
    {type = "function", ["function"] = {
        name = "create_dir",
        description = "Create a directory",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "directory path"},
        }, required = {"path"}},
    }},
    {type = "function", ["function"] = {
        name = "delete_file",
        description = "Move a file or directory into the current slug's hidden .trash recycle bin. The result explicitly includes recycle_path. Items inside .trash cannot be deleted with this tool; use the File Manager's Empty Recycle Bin action for permanent deletion.",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "file or directory path outside .trash"},
        }, required = {"path"}},
    }},
    {type = "function", ["function"] = {
        name = "recognize_image",
        description = "Recognize an image by automatically appending it as a synthetic user message and continuing with a vision-capable model. path must refer to an image file in the current workspace.",
        parameters = {type = "object", properties = {
            path = {type = "string", description = "workspace-relative image path (png, jpg, jpeg, webp, or gif)"},
        }, required = {"path"}},
    }},
    {type = "function", ["function"] = {
        name = "get_logs",
        description = "Get recent logs for the current site, including print() output, compile errors, and runtime errors. count is clamped to 1–100 (default 20). Each message is truncated at ~2000 chars with a [!] marker. Large JSON (over ~context_length/3, default 4KB) spills to tmp/logs_...json as {type:\"path\", path, size} — use read_file on path.",
        parameters = {type = "object", properties = {
            count = {type = "integer", description = "number of recent log entries for the current site (default 20, max 100)"},
        }},
    }},
    {type = "function", ["function"] = {
        name = "grep",
        description = [[Search file contents using the native synchronous scanner; returns path:line matches.
plain=true (default): literal text; literal `|` and `\|` separate OR terms. plain=false: POSIX extended regular expression.
Supports directory and individual regular-file scans, binary-file skipping, pagination (offset/limit), and native heavy-directory/file-size bounds. Uses the same heavy-directory list as find, including tmp; FILE_SCAN_SKIP_DIRS in the site .env adds comma/space-separated directory names. An explicit path inside a skipped directory still works. Large results spill to tmp/ as {type:"path", path, size}; use read_file on path.]],
        parameters = {type = "object", properties = {
            pattern = {type = "string", description = "search text; | ORs terms. plain=true literal; plain=false POSIX extended regular expression"},
            path = {type = "string", description = "dir or file (workspace-relative; empty = root). Set to a heavy dir to search inside it"},
            plain = {type = "boolean", description = "true/omit = literal; false = POSIX extended regular expression"},
            offset = {type = "integer", description = "0-based match index (default 0)"},
            limit = {type = "integer", description = "page size (default 50, max 200)"},
        }, required = {"pattern"}},
    }},
    {type = "function", ["function"] = {
        name = "http_request",
        description = "Make an HTTP request. Supports absolute URLs or relative paths (e.g. /slug/endpoint) resolved to the local server. Default transport is fan.http. If fingerprint is set, uses curlimp with that browser TLS/HTTP2 impersonation target (e.g. chrome150, chrome-latest, firefox133). impersonate and target are accepted as aliases for fingerprint. For redirects (3xx): fan.http mode follows only when follow_redirects=true; curlimp mode follows internally. ssl_verify controls TLS peer/host certificate verification for this request and defaults to false. Optional timeout (seconds, default 60; capped by user tool_timeout setting). Response body handling: text Content-Types are transcoded to UTF-8; other types are returned as-is when valid UTF-8, or spilled to tmp/ otherwise. Set no_charset_convert=true to skip transcoding. NOT suitable for downloading binary files or large responses (>1MB).",
        parameters = {type = "object", properties = {
            url = {type = "string", description = "request URL (absolute or relative path starting with /)"},
            method = {type = "string", description = "HTTP method: GET, POST, PUT, DELETE, HEAD (default GET)"},
            headers = {type = "object", description = "request headers"},
            body = {type = "string", description = "request body (for POST/PUT)"},
            follow_redirects = {type = "boolean", description = "fan.http mode: automatically follow 3xx redirects (default false); curlimp follows internally"},
            ssl_verify = {type = "boolean", description = "verify TLS peer and host certificates; defaults to false"},
            timeout = {type = "number", description = "request timeout in seconds (default 60; capped by user tool_timeout setting)"},
            max_redirects = {type = "integer", description = "maximum fan.http redirects to follow (default 5)"},
            no_charset_convert = {type = "boolean", description = "if true, skip charset transcoding entirely; body is returned as-is when valid UTF-8, or spilled to tmp/ otherwise (default false)"},
            fingerprint = {type = "string", description = "curlimp browser fingerprint target; when set, use curlimp instead of fan.http (e.g. chrome150, chrome-latest, firefox133)"},
            impersonate = {type = "string", description = "alias for fingerprint"},
            target = {type = "string", description = "alias for fingerprint / curlimp target"},
        }, required = {"url"}},
    }},
    {type = "function", ["function"] = {
        name = "manage_cron",
        description = "Manage scheduled cron jobs. max_runs limits scheduled dispatches only; manual runs bypass the limit and do not count. Zero or omitted means unlimited and scheduling auto-disables at the limit. For type=agent: set name, schedule, prompt, provider, max_iterations. For type=http: set name, schedule, method, url_path, http_body. For type=lua: set name, schedule, script (runs in site sandbox). For complex logic, prefer type='lua'. For 'agent' type, prefer exec_module over http_request for internal endpoints. Example: action=create, name='Fetch RSS', type='http', schedule='*/10 * * * *', method='GET', url_path='api/fetch'",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list, create, update, or delete"},
            id = {type = "string", description = "job id (required for update/delete)"},
            name = {type = "string", description = "human-readable job name, e.g. 'Daily cleanup'"},
            type = {type = "string", description = "agent (runs AI prompt), http (calls site endpoint), or lua (runs Lua script in site sandbox)"},
            schedule = {type = "string", description = "cron expression: minute hour day month weekday, e.g. '*/10 * * * *' for every 10min"},
            prompt = {type = "string", description = "AI prompt text (only for type=agent)"},
            provider = {type = "string", description = "AI provider name for agent jobs (optional)"},
            max_iterations = {type = "integer", description = "maximum agent tool-call rounds per single agent execution (optional; not a total run limit)"},
            max_runs = {type = "integer", description = "maximum scheduled executions for this cron job; manual runs bypass the limit and do not count; zero or omitted means unlimited; auto-disables scheduling at the limit; enabled=true after exhaustion resets the count"},
            script = {type = "string", description = "Lua script code to execute in site sandbox (only for type=lua). Has access to all sandbox APIs: fan.http, json, require(), etc."},
            method = {type = "string", description = "HTTP method GET/POST/PUT/DELETE (only for type=http)"},
            url_path = {type = "string", description = "endpoint path relative to site, e.g. 'api/fetch' (only for type=http)"},
            http_body = {type = "string", description = "HTTP request body string (only for type=http, for POST/PUT)"},
            enabled = {type = "boolean", description = "true to enable, false to disable"},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "toggle_preview",
        description = "Show or hide the site preview panel (iframe). show=true opens preview (default page: index.html or INDEX_PAGE); show=false closes preview back to files (does not enter 'none'). Optionally pass path to open a specific page instead of the default index. Path is relative to the site root (e.g. 'page.html' or 'docs/api.html'). Do NOT include '/static/' prefix — it will be stripped with a warning. Returns {ok, view: 'preview'|'files'|'none', url?}; 'none' only appears if the user hid both panels via the UI cycle.",
        parameters = {type = "object", properties = {
            show = {type = "boolean", description = "true to show (default), false to hide"},
            path = {type = "string", description = "optional page path relative to site root to open instead of default index (e.g. 'page.html'). Do not include /static/ prefix."},
        }},
    }},
    {type = "function", ["function"] = {
        name = "toggle_cron",
        description = "Show or hide the cron jobs panel. Returns {ok, view: 'cron'|'files'}",
        parameters = {type = "object", properties = {
            show = {type = "boolean", description = "true to show (default), false to hide"},
        }},
    }},
    {type = "function", ["function"] = {
        name = "reload_lua",
        description = "Reload the current site's Lua environment. Use after modifying that site's handle/*.lua, module/*.lua, or .env files to apply changes.",
        parameters = {type = "object", properties = json.object()},
    }},
    {type = "function", ["function"] = {
        name = "reload_ui",
        description = "Reload the open admin panels: files list, preview iframe, and cron panel. By default, preview reloads its current page URL; pass to_index=true to reload the site's default index page. The preview is checked before loading and returns the refreshed view and URL.",
        parameters = {type = "object", properties = {
            to_index = {type = "boolean", description = "whether to reload the site's default index page instead of the current preview page (default false)"},
        }},
    }},
    {type = "function", ["function"] = {
        name = "exec_js",
        description = "Execute JavaScript in the preview iframe via window.eval() and return the result. The code will be shown to the user for approval before execution — write clean, readable code. The user may deny execution. Can read DOM (e.g. document.querySelector('#app').innerHTML), inspect state, or trigger actions. Note: uses eval() so 'return' is not allowed — use the last expression as the result (e.g. '1 + 1' not 'return 1 + 1').",
        parameters = {type = "object", properties = {
            code = {type = "string", description = "JavaScript code to execute via eval(). Must be readable — user reviews it before approval. Do NOT use 'return' statements; the value of the last expression is the result."},
        }, required = {"code"}},
    }},
    {type = "function", ["function"] = {
        name = "get_console_logs",
        description = "Get captured console output (log/warn/error/info) and uncaught errors from the preview iframe. Only works when the page is loaded with '?_preview=1' URL parameter (which injects the capture script). Use after reload_ui or page interactions to check for runtime errors. clear=true clears the log buffer after reading (default false — logs are kept). If no useful logs are found here, try get_logs to check server-side logs for clues.",
        parameters = {type = "object", properties = {
            clear = {type = "boolean", description = "Whether to clear the log buffer after reading (default: false)"},
        }},
    }},
    {type = "function", ["function"] = {
        name = "exec_lua",
        description = "Run Lua in the site sandbox for compute/IO/tests — not for rewriting project text (use edit_file/create_file). Lua file writes need explicit user auth this turn and a git commit first. Sandbox APIs available. timeout default 60s (upper bound = user tool_timeout setting). Large results may spill to tmp/ as {type:\"path\",...}.",
        parameters = {type = "object", properties = {
            script = {type = "string", description = "Lua code to execute. Use 'return ...' to get results back."},
            timeout = {type = "number", description = "wall-clock timeout in seconds (default 60; capped by user tool_timeout setting)"},
        }, required = {"script"}},
    }},
    {type = "function", ["function"] = {
        name = "exec_module",
        description = "Call a module method in the site sandbox (compute/IO/tests). Not for bulk source rewrites — same auth+commit gate as exec_lua. args: string/number/boolean/nil. timeout default 60s (upper bound = user tool_timeout setting). Large results may spill to tmp/.",
        parameters = {type = "object", properties = {
            module_name = {type = "string", description = "module name (file in module/ without .lua extension)"},
            method_name = {type = "string", description = "function name exported by the module"},
            args = {type = "array", items = json.object(), description = "arguments to pass (string, number, boolean, or null)"},
            timeout = {type = "number", description = "wall-clock timeout in seconds (default 60; capped by user tool_timeout setting)"},
        }, required = {"module_name", "method_name"}},
    }},
    {type = "function", ["function"] = {
        name = "get_lua_api_docs",
        description = "Get API documentation for a built-in Lua sandbox module or site concept.",
        parameters = {type = "object", properties = {
            module = {type = "string", description = "module/topic: openssl, openssl.digest, openssl.hmac, openssl.cipher, openssl.pkey, openssl.x509, openssl.bn, md5, base64, fan.sleep, fan.http, fan.tcp, fan.udp, fan.tcpd (deprecated), fan.udpd (deprecated), fan.httpd, fan.stream, fan.objectbuf, json, lfs, orm, sqlite3, websocket, ai_client, list_providers, get_user_providers, get_user_prefs, provider_configuration, zlib, iconv, mcp, req, resp, os, io, sandbox, modules, env, webpage, tools, chat_ui"},
        }, required = {"module"}},
    }},
    {type = "function", ["function"] = {
        name = "luan_generate_image",
        description = "Generate image(s) via a provider that supports image modality (models.image). Adapters: GLM /images/generations, OpenAI Images (gpt-image-*, url or b64→data-URL), grok-console. Downloads into static/gen/ when possible. Remote URLs may be watermarked + expiring.",
        parameters = {type = "object", properties = {
            prompt = {type = "string", description = "image prompt"},
            provider = {type = "string", description = "provider name (optional; picks first image-capable)"},
            model = {type = "string", description = "override image model"},
            n = {type = "integer", description = "number of images (default 1)"},
            size = {type = "string", description = "e.g. 1024x1024"},
        }, required = {"prompt"}},
    }},
    {type = "function", ["function"] = {
        name = "luan_generate_video",
        description = "Generate video via a provider that supports video modality (models.video). Async create+poll: GLM /videos/generations + /async-result/{id}; OpenAI Sora POST/GET /videos (+ /content with Bearer); grok-console. Downloads mp4 into static/gen/ (OpenAI content uses auth_bearer). Remote URLs may expire.",
        parameters = {type = "object", properties = {
            prompt = {type = "string", description = "video prompt"},
            provider = {type = "string", description = "provider name (optional)"},
            model = {type = "string", description = "override video model"},
            wait = {type = "boolean", description = "if true, poll until done or timeout (default true)"},
            max_wait = {type = "integer", description = "max seconds to poll when wait=true (default 180)"},
            poll_interval = {type = "integer", description = "poll interval seconds (default 5)"},
            first_frame_url = {type = "string", description = "optional first-frame URL for image-to-video"},
        }, required = {"prompt"}},
    }},
    {type = "function", ["function"] = {
        name = "provider",
        description = "Provider and model management. Safe incremental action tool: list_models, list, get, add, update, delete/remove, reorder. scope=user|global (default user); global requires root. Full set_user/set_global replacement is disabled to avoid data loss.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list_models, list, get, add, update, delete/remove, reorder. get_user/get_global are read-only aliases for list."},
            scope = {type = "string", description = "user or global; default user. global requires root."},
            id = {type = "string", description = "stable provider id from list/get; preferred selector for get/update/delete."},
            name = {type = "string", description = "provider name selector; use only when id is unavailable."},
            ref = {type = "string", description = "legacy sanitized provider ref selector; use only when id/name are unavailable."},
            provider = {type = "object", description = "provider object/patch for add/update. update only changes supplied fields; secret placeholders/empty secret fields do not erase existing secrets."},
            order = {type = "array", items = {type = "string"}, description = "provider ids/names/refs in desired leading order for reorder; omitted providers are appended unchanged."},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "notify_workspace_agent",
        description = "Send a notification to the workspace agent. Use when something important happens that the admin should know about (e.g. anomaly detected, task completed with issues, external event).",
        parameters = {type = "object", properties = {
            message = {type = "string", description = "notification message for the workspace agent"},
        }, required = {"message"}},
    }},
    {type = "function", ["function"] = {
        name = "memory",
        description = "Durable memory for this site. Memory is expensive because every entry is injected into future prompts. Store only short, high-value facts that must survive across sessions; content must be no more than 128 Unicode characters. Total stored memory is checked against 1% of provider context length for panel writes; over-budget writes require compressing and confirming the replacement, while prompt injection does not automatically omit or truncate entries. Do not store current plans, TODOs, progress, test/debug notes, detailed designs, specs, changelogs, or information already in files/docs/manifest. Put detailed content in files and store at most a short file reference; when uncertain, do not write memory.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list, search, get, add, update, or delete"},
            id = {type = "string"},
            key = {type = "string", description = "stable key / exact lookup key"},
            q = {type = "string", description = "search query (search action)"},
            category = {type = "string", description = "preference|constraint|fact|decision|todo|note"},
            tags = {type = "array", items = {type = "string"}},
            content = {type = "string", description = "short memory text; maximum 128 Unicode characters"},
            importance = {type = "integer", description = "1-5"},
            limit = {type = "integer"},
            offset = {type = "integer"},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "todo",
        description = "Session todo board actions. action=list|add|update|remove. Use add before complex work; update status=done (or complete) to finish and promote next; remove cancels.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list, add, update, or remove"},
            id = {type = "string"},
            title = {type = "string"},
            details = {type = "string"},
            status = {type = "string", description = "pending, in_progress, done, complete, or completed"},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "widget",
        description = "Persistent Chat UI widget actions. action=states|list|catalog|get|save|delete|restore. states reads AI-visible fields; catalog lists cross-site persistent widgets (WA); list/get/delete accept slug/source_slug for owning site db; restore can mount and optionally pin target=workspace. save is a complete replacement: body is required and must be a direct Chat UI component node whose type is one of vbox,hbox,grid,scroll,divider,spacer,label,text,markdown,badge,code,icon,image,video,progress,kv,list,table,tabs,button,button_group,link,webview,chart,textfield,textarea,select,checkbox,date; do not nest a full UI envelope inside body. strip, model, and runtime/runtime_ref are separate fields; omitted optional fields clear stored values.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "states, list, catalog, get, save, delete, or restore"},
            card_ids = {type = "array", items = {type = "string"}, description = "states action filter"},
            id = {type = "string", description = "widget_id / ui.id"},
            widget_id = {type = "string", description = "alias for id"},
            q = {type = "string"},
            limit = {type = "integer"},
            offset = {type = "integer"},
            sort = {type = "string", description = "updated_at|id"},
            per_site = {type = "integer", description = "catalog: max widgets per site"},
            strip = {type = "object"},
            body = {type = "object", description = "Required for save. Direct Chat UI component node with a supported type; not a complete envelope."},
            model = {type = "object"},
            runtime_ref = {type = "string"},
            runtime = {type = "string", description = "alias of runtime_ref (save)"},
            target = {type = "string", description = "restore/save target, e.g. workspace"},
            placement_id = {type = "string"},
            layout = {type = "object"},
            title = {type = "string"},
            slug = {type = "string", description = "owning site slug for cross-site list/get/save/delete/restore"},
            source_slug = {type = "string", description = "alias of slug"},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "list_mcp_tools",
        description = "List available tools from a connected MCP server. Returns the server's tool definitions with names, descriptions, and input schemas. Large responses (JSON over ~context_length/3, default 4KB) spill to tmp/mcp_tools_...json as {type:\"path\", path, size} — use read_file on path.",
        parameters = {type = "object", properties = {
            server = {type = "string", description = "MCP server name as configured in Settings (e.g. 'xcode')"},
        }, required = {"server"}},
    }},
    {type = "function", ["function"] = {
        name = "call_mcp_tool",
        description = "Call a tool on a connected MCP server. Use list_mcp_tools first to discover available tools and their argument schemas. Large results (JSON over ~context_length/3, default 4KB) spill to tmp/mcp_call_...json as {type:\"path\", path, size} — use read_file on path.",
        parameters = {type = "object", properties = {
            server = {type = "string", description = "MCP server name"},
            tool_name = {type = "string", description = "name of the tool to call on the MCP server"},
            arguments = {type = "object", description = "tool-specific arguments (schema from list_mcp_tools); required, use {} when the target tool has no arguments"},
        }, required = {"server", "tool_name", "arguments"}},
    }},
    {type = "function", ["function"] = {
        name = "bash",
        description = "Execute a shell command via /bin/sh -c. Root only. With SANDBOX_UNRESTRICTED=1: full host FS; cwd is workspace-relative by default even when it starts with /, and absolute_cwd=true enables a host absolute cwd. Without it: only commands in system bash_command_allowlist, no shell metacharacters; optional cwd is a subdirectory under the current slug workspace (leading / = workspace root; rejects ..; workspace symlinks allowed). absolute_cwd is rejected outside unrestricted mode. Child PATH comes from Settings → Sandbox → Bash PATH (default includes /opt/homebrew/bin and /usr/local/bin). Synchronous execution returns combined stdout+stderr, exit code and truncation flag, capped at 64KB. With background=true, returns a job id immediately; result includes top-level timeout_ms and timeout_enabled plus the same fields on process, and deadline_at (Unix seconds) only when enabled. Do not wait or repeatedly poll: agent-originated background jobs automatically deliver a process get (View process) notification when finished. Continue other work, or end the turn if nothing else is ready. Background timeout defaults to 0 (unlimited); an explicit timeout_ms accepts any finite positive integer milliseconds with no tool_timeout or Settings maximum cap. 0 means no timeout; negative, non-integer, or non-finite values are rejected. Use process for needed progress inspection or cancellation, not completion polling. Background capture, concurrency and result retention limits come from Settings → Sandbox. Large JSON spills to tmp/bash_...json. Prefer dedicated tools for file ops.",
        parameters = {type = "object", properties = {
            command = {type = "string", description = "shell command to execute; successfully started commands are appended to .bash_history at the site workspace root, which can be reviewed with read_file or grep"},
            cwd = {type = "string", description = "working directory; /path is workspace-relative by default"},
            absolute_cwd = {type = "boolean", description = "unrestricted only: interpret a leading / in cwd as a host absolute path (default false)"},
            timeout_ms = {type = "integer", description = "Synchronous: omitted defaults to 30000ms and remains capped by the user tool_timeout. Background: omitted defaults to no timeout; explicit timeout_ms accepts any finite positive integer number of milliseconds with no tool_timeout or Settings maximum cap. 0 means no timeout. Negative, non-integer, or non-finite values are rejected."},
            background = {type = "boolean", description = "start a background job and return immediately. Do not wait or repeatedly poll process: agent-originated jobs automatically deliver a process get (View process) notification when finished. Continue other work or end the turn if nothing else is ready. Use process only for needed progress inspection or cancellation. Jobs survive turn end, not app restart. Default false"},
        }, required = {"command"}},
    }},
    {type = "function", ["function"] = {
        name = "process",
        description = "Manage background Bash jobs for the current user and slug. Root only. list returns up to 5 matching jobs by default, prioritizing running jobs first and then the most recently started completed jobs; pass limit to request 1-100 jobs using the same priority. get returns immediately when wait_seconds is omitted or 0; explicitly set wait_seconds (0-270), e.g. 30, as a maximum wait. It checks process status during the wait and returns early when the process finishes; at the deadline it returns the current snapshot even if still running. This optional wait does not change the job execution timeout. get returns current_system_time as the current Unix time. get returns status metadata plus stdout_path/stderr_path and byte counts, never inline logs. Empty stderr omits stderr_path and stderr_bytes and sets stderr_note to 'no stderr'. Paths are workspace-relative tmp/ files containing complete raw snapshots at get time; use read_file with line ranges or grep to inspect them (binary output needs binary-aware processing). If log_complete=false, the job is still running: do not wait or repeatedly poll; agent-originated background jobs automatically deliver a process get (View process) notification on completion. Use get for an explicitly needed progress snapshot or kill to cancel. Exported files remain tmp/ artifacts after job expiry/restart; clean up when unneeded. Capture/export failures return an error, not truncated output. kill terminates a running job. Metadata includes timeout_ms (0 means no timeout), timeout_enabled, deadline_at and preview-truncation flags. In-memory job records expire on access and do not survive restart.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list, get, or kill. Results include close_reason, termination_source and terminated_by_user_id when available. user_ui means the user explicitly clicked Kill; agent_tool means a process kill tool call; api means an authenticated API control; timeout/cancelled are not user kills. Unknown origin must not be attributed to the user."},
            limit = {type = "integer", description = "list only: number of matching jobs to return; defaults to 5; allowed range 1-100"},
            wait_seconds = {type = "number", description = "get only: optional maximum wait in seconds; omitted or 0 returns immediately. Set explicitly, e.g. 30; allowed range 0-270. Checks process status during the wait and returns early when it finishes. This does not change the job execution timeout."},
            id = {type = "integer", description = "process id returned by background bash; required for get/kill"},
        }, required = {"action"}},
    }},
    {type = "function", ["function"] = {
        name = "fork",
        description = "Main-thread fork collaboration actions. action=list|create|dispatch|result|delete. Tool-created forks are ephemeral and must be deleted after result. Parallel only for disjoint paths or read-only work.",
        parameters = {type = "object", properties = {
            action = {type = "string", description = "list, create, dispatch, result, or delete"},
            include_hidden = {type = "boolean"},
            thread_id = {type = "string", description = "fork thread id; omit for dispatch/create to create a new fork"},
            prompt = {type = "string", description = "dispatch prompt. If the prompt refers to any specific workspace file or directory, you MUST use the @ file-reference syntax (for example @/docs/api.md or @/src/); never use a plain unprefixed workspace path. Rewrite user-provided plain paths to @ references without guessing or substituting paths."},
            images = {type = "array", items = {anyOf = {
                {type = "string", description = "Persisted media/{filename} reference"},
                {type = "object", properties = {mime = {type = "string"}, data = {type = "string"}}, required = {"mime", "data"}},
            }}, description = "Optional images for dispatch. Each item is {mime, data} with base64 or data URL, or a persisted media/{filename} reference."},
            title = {type = "string"},
            keep_history = {type = "boolean"},
            provider = {type = "string"},
            model = {type = "string"},
        }, required = {"action"}},
    }},
}

-- Schemas exposed only when the caller has role=root. Provider global actions
-- are root-checked in the handler because provider is also used for user actions.
local ROOT_ONLY_TOOLS = {
    process = true,
    list_mcp_tools = true,
    call_mcp_tool = true,
}

-- Main-thread only: fork collaboration tool (not BACKGROUND_TOOLS / not on forks).
local MAIN_ONLY_TOOLS = {
    fork = true,
}

local DEFAULT_THREAD_ID = (chat_history and chat_history.DEFAULT_THREAD_ID) or "main"
-- Soft cap for tool-created ephemeral forks (align with max running threads).
local MAX_EPHEMERAL_FORKS = 3

-- Schemas that need full SANDBOX_UNRESTRICTED=1 (host FS breakout). bash is
-- handled separately: root always sees it when unrestricted OR allowlist set.
local UNRESTRICTED_TOOLS = {
    -- bash is not listed here; see tools_for()
}

local CLIENT_TOOL_NAMES = {
    toggle_preview = true,
    toggle_cron = true,
    reload_ui = true,
    exec_js = true,
    get_console_logs = true,
}

-- Ensure all tool schemas have a typed `required` array (OpenAI requires it)
for _, tool in ipairs(TOOLS) do
    local fn = tool["function"]
    if fn and fn.parameters then
        if type(fn.parameters.required) == "table" then
            fn.parameters.required = json.array(fn.parameters.required)
        else
            fn.parameters.required = json.array()
        end
        if type(fn.parameters.properties) ~= "table" then
            fn.parameters.properties = json.object()
        end
    end
end

-- Background / fork runners: exclude client tools AND main-only fork tool
-- so forks cannot recurse into fork orchestration.
local BACKGROUND_TOOLS = {}
for _, tool in ipairs(TOOLS) do
    local fn = tool["function"]
    local nm = fn and fn.name or ""
    if not CLIENT_TOOL_NAMES[nm] and not MAIN_ONLY_TOOLS[nm] then
        table.insert(BACKGROUND_TOOLS, tool)
    end
end

-- Return a filtered tool schema list visible to `user_id`. Strips ROOT_ONLY_TOOLS
-- for non-root users. bash: root + scoped unrestricted or non-empty allowlist.
-- opts.background=true uses BACKGROUND_TOOLS as the base (excludes client-only + fork).
-- opts.thread_id: non-main strips MAIN_ONLY_TOOLS (fork cannot be used on forks).
-- opts.slug and opts.unrestricted_for provide slug-scoped sandbox policy.
-- user_role_is_root: function(user_id) -> boolean (injected from agent_tools facade).
function M.tools_for(user_id, opts, user_role_is_root)
    opts = opts or {}
    local base = opts.background and BACKGROUND_TOOLS or TOOLS
    local is_root = false
    if type(user_role_is_root) == "function" then
        is_root = user_role_is_root(user_id) and true or false
    end
    local unrestricted = is_root and SANDBOX_UNRESTRICTED
    local allowlist = nil
    local tid = opts.thread_id
    if chat_history and chat_history.normalize_thread_id then
        local n = chat_history.normalize_thread_id(tid)
        if n then tid = n end
    end
    if tid == nil or tid == "" then tid = DEFAULT_THREAD_ID end
    local is_main = (tid == DEFAULT_THREAD_ID)
    local out = {}
    for _, tool in ipairs(base) do
        local fn = tool["function"]
        local nm = fn and fn.name or ""
        if MAIN_ONLY_TOOLS[nm] and not is_main then
            -- skip: fork tools only on main thread
        elseif nm == "bash" then
            if is_root then
                local bash_unrestricted = type(opts.unrestricted_for) == "function"
                    and opts.unrestricted_for("bash") or unrestricted
                if bash_unrestricted then
                    table.insert(out, tool)
                else
                    if allowlist == nil then allowlist = get_bash_command_allowlist() end
                    if #allowlist > 0 then table.insert(out, tool) end
                end
            end
        elseif UNRESTRICTED_TOOLS[nm] then
            if unrestricted then table.insert(out, tool) end
        elseif ROOT_ONLY_TOOLS[nm] then
            if is_root then table.insert(out, tool) end
        else
            table.insert(out, tool)
        end
    end
    return out
end

M.TOOLS = TOOLS
M.BACKGROUND_TOOLS = BACKGROUND_TOOLS
M.MAIN_ONLY_TOOLS = MAIN_ONLY_TOOLS
M.ROOT_ONLY_TOOLS = ROOT_ONLY_TOOLS
M.UNRESTRICTED_TOOLS = UNRESTRICTED_TOOLS
M.CLIENT_TOOL_NAMES = CLIENT_TOOL_NAMES
M.DEFAULT_THREAD_ID = DEFAULT_THREAD_ID
M.MAX_EPHEMERAL_FORKS = MAX_EPHEMERAL_FORKS
M.FIND_TOOL = FIND_TOOL

return M
