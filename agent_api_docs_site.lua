-- agent_api_docs_site.lua: req/resp/os/io/sandbox/modules/env/webpage/tools static docs.
return {
    ["req"] = [[req — HTTP_REQUEST object passed to onGet/onPost/onWebSocket.
Properties:
- req.path (string) — request path, without the query string
- req.query (string) — raw query string after "?"; preserves order, duplicates, and encoding
- req.method (string) — "GET", "POST", etc.
- req.params (table) — decoded query + form parameters; form values win on key collisions (NOT JSON body)
- req.body (string) — raw request body. Parse JSON with fan.json.decode(req.body)
- req.headers (table) — lowercased header keys
- req.http_version (string) — HTTP version, such as "1.1"
- req.remote_addr / req.remoteip (string) — peer address when provided by the backend
- req.user (table) — {id, username, display_name, role} (always present; site routes require login)
Methods:
- req:query_values(name) — new array of every decoded URL-query value for name, in wire order; excludes form-body values
- req:available() — return available input stream length
- req:read() — read data buf from input stream, nil if no data]],
    ["resp"] = [[resp — HTTP_RESPONSE object passed to onGet/onPost.
Methods:
- resp:addheader(key, value) — add a response header
- resp:reply(status_code, msg, body?) — send complete response
- resp:reply_start(status_code, msg) — begin chunked/streaming response
- resp:reply_chunk(data) — send a chunk of data
- resp:reply_end() — end chunked response
reply() and reply_start/reply_chunk/reply_end are mutually exclusive.
Handlers can also just return a value: string -> body, table -> JSON.]],
    ["os"] = [[os module (sandboxed). Only safe functions are exposed:
- os.time([table]) — current time or time from table
- os.date([format, time]) — format date/time
- os.clock() — disabled; calling it raises an error directing you to utils.gettime()
- os.difftime(t2, t1) — difference in seconds
- os.remove(path) — delete a file (path sandboxed to workspace)
- os.rename(old, new) — rename/move (both paths sandboxed)
NOT available: os.execute, os.exit, os.getenv, os.tmpname. Use utils.gettime() for precise wall-clock time.]],
    ["io"] = [[io module (sandboxed). All paths resolved relative to site workspace root.
Paths starting with "/" are absolute within sandbox (e.g. "/.env" -> workspaces/{slug}/.env).
".." path traversal is blocked.
- io.open(path, mode) — open a file (modes: "r", "w", "a", "rb", "wb", etc.)
- io.lines(path) — iterate lines of a file
Example:
  local f = io.open("data/cache.json", "w")
  f:write(fan.json.encode(data)); f:close()]],
    ["sandbox"] = [[Lua sandbox (Lua 5.3 + native bitwise & | ~ << >>).
Available libs: string, table, math, os, io, lfs, fan.json, fan.http,
fan.sleep(sec), fan.tcp, fan.udp, fan.httpd, fan.stream, fan.objectbuf, fan.data2hex, fan.hex2data, fan.log,
fan.tcpd and fan.udpd are deprecated compatibility APIs; use fan.tcp and fan.udp for new code.
sqlite3 (sqlite3.open, sqlite3.open_memory), orm, ENV, _S, ai_client,
error, assert, rawget, rawset, rawequal, rawlen,
openssl (digest, hmac, cipher, bn, pkey, x509, base64, hex, random), md5, base64.
Coroutine-based (yield until ready): fan.http, fan.sleep(sec), fan.tcp, fan.udp, fan.httpd, fan.stream.
fan.objectbuf is synchronous (CPU encode/decode, no yield).
No bit32 library — use native operators.]],
    ["modules"] = [[Module / handler / _S system.

Handler scripts (handle/*.lua): define onGet(req, resp), onPost(req, resp), onWebSocket(req, resp).
Return a table for JSON, a string for text. Handlers can also use resp:reply().
JSON returns: never bare `{}` for empty arrays/objects — use json.array() / json.object()
  (or json.encode fails / reply errors with "ambiguous empty table").
  local items = json.array(); table.insert(items, x); return { items = items }
Routes use prefix fallback: handle/user.lua matches /{slug}/user and /{slug}/user/1, /{slug}/user/1/posts.
More specific handlers win: handle/user/profile.lua beats handle/user.lua for /{slug}/user/profile.

Modules (module/*.lua): reusable code. require("name") loads module/name.lua. Do NOT use require("module/name").
  -- module/mylib.lua
  local M = {}
  function M.hello(name) return "Hi, " .. name end
  return M
Module-level locals persist across requests (cached on first require, reset on reload).
If a module has the same name as a site module (e.g. module/json.lua), require("json") inside
that module loads the site module; use require("fan.json") for the C JSON module.
Use exec_module to call methods directly without HTTP overhead.

_S — process-lifetime shared references across requests AND reload_lua:
  _S.db = _S.db or sqlite3.open("main.db")  -- reuse db across reloads
_S is NOT durable storage: references survive reload_lua, but are lost on server
restart or site deletion. File-backed database contents persist independently;
in-memory database contents do not.
Use _S primarily for resources that must be reused, such as opened db connections,
and small bounded state. Do NOT retain large datasets, complete HTTP responses,
test/probe results, histories, or unbounded caches in _S. Its strong references
keep those objects and their nested data alive, so GC cannot reclaim them even
across reload_lua. A restart loses the data rather than making it durable.
Persist large or important results to files/databases; keep only small summaries,
IDs, or paths in _S. Bound any cache by size/TTL, evict expired entries, and close
unused resource handles before clearing their references.
Reusing opened db handles helps avoid duplicate opens and "database is locked"
errors after reload; it does not make arbitrary data stored in _S persistent.

Hot reload: after modifying the current site's handle/*.lua, module/*.lua, or .env, call reload_lua to apply the changes.

Cross-site invoke (same owner):
  local result, err = invoke("other_slug", "module_name", "method_name", arg1, ...)
Returns method's return values, or nil + error. The target slug must differ from the current slug;
  invoking the current slug is rejected with "cannot invoke current slug".

notify_cron_creator(message) — available only inside a Lua cron job; queues a notification for the thread that created this job.
  notify_cron_creator("anomaly detected: 500 errors spiking")
Returns true, or nil + error. The target thread is stored by the server when the job is created and cannot be selected by the script.

Agent-only notification:
notify_workspace_agent(message) is an Agent tool, not a Lua sandbox function.
    ["env"] = [[.env file at workspace root (KEY=VALUE per line, # comments).
Built-in keys:
- INDEX_PAGE — default page for /{slug}/ (default: index.html). If main page is not index.html,
  set INDEX_PAGE accordingly or the site root will 404.
- CACHE_STATIC — "1"/"true" enables Cache-Control max-age=3600 for static files (default: 0).
File Manager options are global workspace settings, not slug .env keys:
- file_manager.show_dotfiles — controls dotfiles/dirs in list_files (admin + agent), default false.
  It hides names starting with "." except .env and .shared. Linked entries and anything under a
  linked path are always listed. "." / ".." are never listed.
- file_manager.theme — code editor theme, configured in Admin Settings.
Custom keys accessible via ENV.KEY_NAME in handlers.
Editing .env auto-reloads the site.]],
    -- Webpage mode: [display:] HTML embedded in workspace webview placements (legacy).
    -- Prefer Chat UI Schema widgets + [widget:id WxH] / place_widget for dashboards.
    ["webpage"] = [==[Webpage display pages (LEGACY webview) — pages marked [display:] open as workspace webview placements (iframes via open_page).
Prefer Chat UI Schema widgets with persistent:true and [widget:WIDGET_ID WIDTHxHEIGHT] for interactive dashboards; use [display:] only when a real multi-page HTML surface is required.
Do not confuse with Chat UI Schema "widgets" (JSON cards + get_widget_* / place_widget).
- No nav bars, sidebars, or page chrome — only core webpage content.
- Structure: <body style="margin:0;padding:0;background:transparent"><div class="webpage">...</div></body>
- html/body: transparent bg, zero margin/padding.
- .webpage owns the content background, fills the iframe edge-to-edge.
  Direct children touching edges have no padding/margin. Internal elements use normal spacing.
- Think embeddable dashboard card, not standalone website.
- When returning [display:] markers, include suggested dimensions:
    [display:filename.html 400x300]
  Path is relative to site root (NO slug prefix). Files in static/ are served at /{slug}/filename,
  so use [display:filename.html] not [display:/{slug}/filename.html] or [display:static/filename.html].
  Examples: [display:index.html 800x600], [display:dashboard.html 400x300]
- Preferred alternative: save_widget / durable card then [widget:my-card 400x300] so the workspace agent can place_widget.]==],
    ["tools"] = [[Tool usage notes (details for select tools — most are self-documented via their tool schema).
For Chat UI cards/widgets, call get_lua_api_docs("chat_ui").

LARGE TOOL RESULTS (context protection):
  Inline budget is ~current provider context_length/3 (encoded JSON bytes/chars; fallback 4KB when
  context_length is unknown). Over the budget, the full body is written under workspace tmp/
  and the tool returns a path pointer: {ok, type:"path", path:"tmp/<prefix>_....json", size}.
  Applies to: list_files, get_logs, reload_lua logs, exec_lua, exec_module, bash, list_mcp_tools,
  call_mcp_tool, http_request (encode_and_maybe_spill; see http_request note for status-based cap).
  Do NOT assume truncation of the payload body — use read_file on path to inspect the full result.
  invoke() results are in-process and are NOT spilled; only values returned via exec_* enter context.

list_files: max 500 entries per directory; when capped returns
  {entries, truncated:true, shown, total, hint} instead of a bare array. Large JSON may spill (above).

find: recursive name lookup (path, name, type=f|d|l, max_depth, limit/offset).
  name: plain text = basename substring; with * ? [ = shell glob (*.swift, **/*.lua; ** crosses dirs).
  Skips heavy dirs (node_modules, .git, conversations_history, …) when descending; set path= inside
  a skipped tree to search there. Prefer find for deep name search; list_files for one directory;
  grep for content. Results are text lines "type\\tpath" with pagination footer.

get_logs: returns recent logs for the current site, including print() output, compile errors, and runtime errors. count is clamped 1–100 (default 20). Each log message is truncated at ~2000 chars with a [!] marker.
  Large arrays may spill (above). reload_lua also returns recent logs from the current site environment with the same message cap + spill.

http_request: supports relative paths starting with / (resolved to local server). Example: url="/{slug}/api/data".
  Default transport is fan.http. Pass fingerprint (alias impersonate/target) to use curlimp with that browser target (e.g. chrome150).
  ssl_verify is a boolean controlling TLS peer/host certificate verification for this request; it defaults to false when omitted.
  Optional timeout (seconds, default 60, max 120).
  Inline budget: 2xx → context_length/3 (fallback 4KB); non-2xx / missing status → 512 bytes
  (error pages should not consume a large context share).
  Small: {status, type:"data", body, ...}. Spilled: {ok, type:"path", path:"tmp/http_....json",
  size, status} — status is on the pointer; read_file path for full body/headers.

manage_cron: url_path is relative to site root WITHOUT slug prefix.
  Wrong: url_path="{slug}/fetch" -> /{slug}/{slug}/fetch (404)
  Correct: url_path="fetch" -> /{slug}/fetch
  Types: "http" (uses internal token, works for all sites), "lua", "agent".
  max_iterations limits tool-call rounds within one agent execution; max_runs limits scheduled executions only.
  max_runs=0 or omitted means unlimited; reaching a positive max_runs automatically disables scheduling.
  Manual runs bypass max_runs and do not increment run_count or re-enable scheduling.
  Explicitly updating enabled=true on an exhausted job resets run_count to 0 for a new execution cycle.
  For complex logic, prefer "lua". For "agent", prefer exec_module over http_request for internal endpoints.

exec_js: runs JavaScript in the live preview iframe. Requires user authorization (code is shown for approval).
  Result truncated to 4096 chars. Use for: reading page content (document.body.innerText),
  checking state (document.title), simulating clicks/typing, verifying changes.

get_console_logs: retrieves captured console output and uncaught errors from preview iframe.
  Auto-clears buffer (pass clear:false to keep). Use after reload_ui or exec_js to find runtime errors.

exec_lua / exec_module: run sandbox code / module methods for compute/IO/tests — NEVER as a text editor (use edit_file/create_file for source/text). Lua file writes require explicit user auth this turn + git commit first. Small returns are inlined
  ({ok, result} or {ok, results:[...]}). When encoded JSON exceeds the inline budget (context/3),
  full payload is written to tmp/exec_...json and the tool returns
  {ok, type:"path", path:"tmp/exec_...", size} (same path pattern as http_request).
  Use read_file on path to inspect. Optional timeout (seconds, default 60, max 300) is a
  wall-clock budget: fan.http timeout is capped by remaining time; fan.sleep max 5s per call.
  Example:
  exec_module("mylib", "hello", ["world"]) -> {ok, result:"Hi, world"}.

bash (root only): full host access when SANDBOX_UNRESTRICTED=1; otherwise only commands
  listed in system config bash_command_allowlist, no shell metacharacters (;|&`$()<>).
  Restricted optional cwd = subdir under current slug workspace (leading / = workspace
  root; rejects ..; workspace symlinks allowed). Capture capped at 64KB (truncated=true).
  Large JSON payloads spill to tmp/bash_...json like other tools.
  background=true returns immediately with process.id. Deliberately detached jobs survive
  turn end but not application restart. Background Bash defaults to no timeout; explicit
  timeout_ms accepts any finite positive integer in milliseconds without a default/maximum
  policy cap and is not limited by tool_timeout. 0 means no timeout; negative, non-integer,
  or non-finite values are rejected. Synchronous bash retains its existing default and
  user tool_timeout cap. Background results expose timeout_ms and timeout_enabled at the
  top level and in process; deadline_at is a Unix-seconds value present only when enabled.
  Output capture, concurrency and result retention are configured by root in Settings → Sandbox.

process (root only): action=list|get|kill, id required for get/kill. Scoped to current
  user and slug. list includes running and retained jobs. get returns metadata plus
  stdout_path and byte counts, never inline output. stderr_path/stderr_bytes are omitted
  when stderr is empty; stderr_note="no stderr" explicitly reports this snapshot has none.
  These workspace-relative tmp/ files contain complete raw snapshots,
  not bounded previews. Read them with
  read_file line ranges or search with grep; binary logs require binary-aware processing.
  log_complete=false means the job is running: call get again for a newer snapshot.
  Exported snapshots remain ordinary tmp/ artifacts after job expiry/restart; clean up
  when no longer needed. Full-log capture/export failures return an explicit error.
  Results include exit status, timeout/kill/preview-truncation flags, timeout_ms
  (0 = no timeout), timeout_enabled, and deadline_at (Unix seconds, only when enabled).
  Finished results expire on access; retained results are bounded globally by configured count and age.

edit_file same-path batches: always bottom-up (high→low from_line).
  Runtime always executes same-path edit_file bottom-up among their slots;
  history/UI use that order. Edits whose absolute line numbers may have shifted
  (a later-executed edit above changed line count) get a short note.
  Prefer old_content; re-read before a new batch.
  Match compares old_content to the file line-for-line after trimming leading/trailing
  whitespace per line (and trailing CR). By default, old_content must have exactly
  `to_line - from_line + 1` lines; mismatched ranges fail before content search.
  Set `allow_range_anchor=true` only when intentionally using a short anchor for a
  wider range; partial/relocate/sparse behavior is then enabled explicitly.
  When span matches, byte-identical leading/trailing lines between old_content and
  new_content are trimmed and from/to shrink (indent-only deltas are kept — not treated
  as unchanged). Fully identical old/new blocks are no-ops. Pure inserts with no
  remaining old lines are not trimmed.

list_mcp_tools / call_mcp_tool (root only): full MCP payloads may be large; over the inline budget
  they spill to tmp/mcp_tools_... or tmp/mcp_call_....json — use read_file on path.

reload_ui: ALWAYS call after modifying files/cron/content. If a panel you want refreshed isn't open,
  open it first with toggle_preview or toggle_cron. Preview reloads its current page by default;
  pass to_index:true to reload the site's default index page instead.]],
}
