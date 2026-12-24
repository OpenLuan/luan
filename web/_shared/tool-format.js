/**
 * Shared tool call/result formatters for conversation UI.
 * Used by /_admin/app.js, /_agent/app.js, and conversation-popup.js.
 *
 * Requires no dependencies — pure HTML string builders.
 *
 * Custom cell schema (optional on tool result JSON):
 *   {
 *     "ok": true,
 *     "ui": {
 *       "icon": "📊",                 // cell icon (emoji/text)
 *       "label": "Report",            // cell bold label
 *       "path": "optional/path",      // monospace path-like text
 *       "meta": "badge text",         // small meta badge
 *       "title": "Detail title",      // popup header (optional)
 *       "text": "plain detail body",  // popup plain text
 *       "code": "…",                  // popup <pre> block
 *       "fields": [                   // popup key/value rows
 *         {"label":"Status","value":"ok"},
 *         {"label":"Count","value":"3"}
 *       ]
 *     }
 *   }
 * Alias: top-level "cell" is treated like "ui".
 * When present, formatToolCall(tc, durationMs, resultContent) uses it for the
 * cell strip; formatToolResult uses it for the detail dialog.
 */

/** Render terminal-style CR/backspace within a line, without ANSI interpretation. */
function formatProcessStreamText(text) {
    const lines = [];
    let cells = [], cursor = 0;
    for (const part of String(text).split(/([\r\n\b])/)) {
        if (part === "\r") cursor = 0;
        else if (part === "\b") cursor = Math.max(0, cursor - 1);
        else if (part === "\n") { lines.push(cells.join("") + "\n"); cells = []; cursor = 0; }
        else for (const character of part) cells[cursor++] = character;
    }
    return lines.join("") + cells.join("");
}

/** Format tool duration for cell badge, e.g. 42ms / 1.2s / 3m12s */
function formatToolDuration(ms) {
    if (ms == null || ms === "" || isNaN(Number(ms))) return "";
    ms = Math.max(0, Math.round(Number(ms)));
    if (ms < 1000) return ms + "ms";
    if (ms < 60000) {
        const s = ms / 1000;
        return (s < 10 ? s.toFixed(1) : Math.round(s)) + "s";
    }
    const m = Math.floor(ms / 60000);
    const s = Math.round((ms % 60000) / 1000);
    return m + "m" + String(s).padStart(2, "0") + "s";
}

/** Wall-clock budget for exec_lua / exec_module (seconds). Default 60, max 300. */
function getExecTimeoutSec(args) {
    let t = args && args.timeout != null ? Number(args.timeout) : 60;
    if (!isFinite(t) || t < 1) t = 60;
    if (t > 300) t = 300;
    return t;
}

/**
 * Running badge text.
 * - with timeoutSec > 0: "1.2s / 60s"
 * - without budget (MCP etc.): "1.2s" only
 */
function formatExecRunningDuration(elapsedMs, timeoutSec) {
    const elapsed = formatToolDuration(elapsedMs) || "0ms";
    const t = timeoutSec != null ? Number(timeoutSec) : NaN;
    if (!isFinite(t) || t <= 0) return elapsed;
    const allowed = formatToolDuration(t * 1000) || "";
    return allowed ? (elapsed + " / " + allowed) : elapsed;
}

/** Optional running budget for long tools. null = show elapsed only (no / timeout). */
function getToolRunningTimeoutSec(toolName, args) {
    if (toolName === "exec_lua" || toolName === "exec_module") {
        return getExecTimeoutSec(args);
    }
    // MCP tools: no fixed wall budget; optional args.timeout if caller set one.
    if (toolName === "call_mcp_tool" || toolName === "list_mcp_tools") {
        if (args && args.timeout != null) {
            const t = Number(args.timeout);
            if (isFinite(t) && t > 0) return t;
        }
        return null;
    }
    // Background bash defaults to no timeout; an explicit timeout is not capped by tool_timeout.
    if (toolName === "bash") {
        if (args && args.background === true) {
            if (args.timeout_ms == null) return null;
            const backgroundMs = Number(args.timeout_ms);
            if (!Number.isFinite(backgroundMs) || !Number.isInteger(backgroundMs) || backgroundMs <= 0) return null;
            return backgroundMs / 1000;
        }
        // Synchronous bash keeps its existing 30s default and display cap.
        let ms = 30000;
        if (args && args.timeout_ms != null) {
            const n = Number(args.timeout_ms);
            if (isFinite(n) && n > 0) ms = n;
        }
        if (ms < 100) ms = 100;
        if (ms > 300000) ms = 300000;
        return ms / 1000;
    }
    return null;
}

/** Tools that show a live elapsed badge while waiting for result. */
function isTimedRunningTool(toolName) {
    return toolName === "exec_lua"
        || toolName === "exec_module"
        || toolName === "call_mcp_tool"
        || toolName === "list_mcp_tools"
        || toolName === "bash";
}

function _toolEsc(s) {
    return String(s == null ? "" : s).replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
}

/** Extract custom UI schema from a tool result payload (string or object). */
function parseToolUiSchema(resultContent) {
    if (resultContent == null || resultContent === "") return null;
    let parsed = resultContent;
    if (typeof resultContent === "string") {
        try { parsed = JSON.parse(resultContent); } catch (e) { return null; }
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
    const ui = parsed.ui || parsed.cell || null;
    if (!ui || typeof ui !== "object" || Array.isArray(ui)) return null;
    return ui;
}

/** Build chat tool-call cell HTML from a ui schema. */
function formatToolCallFromUi(ui, durationMs) {
    if (!ui) return null;
    const esc = _toolEsc;
    const path = s => s ? `<span class="tool-path">${esc(s)}</span>` : "";
    const meta = s => s ? `<span class="tool-meta">${esc(s)}</span>` : "";
    const icon = ui.icon != null && String(ui.icon) !== "" ? String(ui.icon) : "🔧";
    const label = ui.label != null && String(ui.label) !== "" ? String(ui.label) : "Tool";
    let pathText = ui.path != null ? String(ui.path) : (ui.subtitle != null ? String(ui.subtitle) : "");
    let metaText = ui.meta != null ? String(ui.meta) : (ui.badge != null ? String(ui.badge) : "");
    if (pathText.length > 120) pathText = pathText.slice(0, 120) + "…";
    if (metaText.length > 80) metaText = metaText.slice(0, 80) + "…";
    const dur = formatToolDuration(durationMs);
    const durHtml = dur ? `<span class="tool-duration" title="tool duration">${esc(dur)}</span>` : "";
    return `<span class="tool-icon">${esc(icon)}</span><span class="tool-label">${esc(label)}</span>${path(pathText)}${meta(metaText)}` + durHtml;
}

/** Build tool-result dialog HTML from a ui schema. Falls back to null if nothing useful. */
function formatToolResultFromUi(ui, parsed) {
    if (!ui) return null;
    const esc = _toolEsc;
    const parts = [];
    const title = ui.title != null ? String(ui.title) : (ui.label != null ? String(ui.label) : "");
    if (title) {
        parts.push(`<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(title)}</span>`);
    } else if (parsed && parsed.ok) {
        parts.push(`<span class="tool-result-ok">✓</span>`);
    }
    if (Array.isArray(ui.fields) && ui.fields.length) {
        const rows = ui.fields.slice(0, 40).map(function (f) {
            if (!f || typeof f !== "object") return "";
            const k = f.label != null ? f.label : (f.key != null ? f.key : "");
            const v = f.value != null ? f.value : (f.text != null ? f.text : "");
            return `<div class="tool-ui-field"><span class="tool-ui-field-k">${esc(k)}</span><span class="tool-ui-field-v">${esc(v)}</span></div>`;
        }).filter(Boolean).join("");
        if (rows) parts.push(`<div class="tool-ui-fields">${rows}</div>`);
    }
    if (ui.text != null && String(ui.text) !== "") {
        const t = String(ui.text);
        const shown = t.length > 8000 ? t.slice(0, 8000) + "\n…" : t;
        parts.push(`<div class="tool-result-text tool-ui-text">${esc(shown).replace(/\n/g, "<br>")}</div>`);
    }
    if (ui.code != null && String(ui.code) !== "") {
        const c = String(ui.code);
        const shown = c.length > 12000 ? c.slice(0, 12000) + "\n…" : c;
        parts.push(`<details class="tool-result-section" open><summary>Detail</summary><pre class="tool-result-code">${esc(shown)}</pre></details>`);
    }
    if (parts.length === 0) return null;
    return parts.join("");
}

/**
 * @param {object} tc tool call
 * @param {number=} durationMs
 * @param {string|object=} resultContent optional tool result — when it contains ui/cell, drives the cell
 */
function formatToolCall(tc, durationMs, resultContent) {
    const name = (tc.function && tc.function.name) || tc.name || "";
    let args = {};
    try { args = JSON.parse((tc.function && tc.function.arguments) || tc.arguments || "{}"); } catch(e) {}
    const esc = _toolEsc;
    const tr = s => window.LuanI18n ? LuanI18n.t(s) : s;
    const path = s => s ? `<span class="tool-path">${esc(s)}</span>` : "";
    const meta = s => s ? `<span class="tool-meta">${esc(s)}</span>` : "";
    let dur = formatToolDuration(durationMs != null ? durationMs : tc.duration_ms);
    // Running long tools: elapsed (and optional budget) via _runningMeta {startedAt, timeoutSec?}
    if (!dur && tc && tc._runningMeta) {
        const m = tc._runningMeta;
        const elapsed = Math.max(0, Date.now() - (m.startedAt || Date.now()));
        let tsec = m.timeoutSec;
        if (tsec === undefined && (name === "exec_lua" || name === "exec_module")) {
            tsec = getExecTimeoutSec(args);
        }
        dur = formatExecRunningDuration(elapsed, tsec);
    }
    const durHtml = dur ? `<span class="tool-duration" title="tool duration">${esc(dur)}</span>` : "";
    let cellStatusClass = "tool-cell-status-pending";
    let cellStatusLabel = tr("Waiting");
    const cellResult = resultContent != null ? resultContent : (tc && tc._resultContent);
    if (cellResult != null) {
        let result = cellResult;
        if (typeof result === "string") {
            try { result = JSON.parse(result); } catch (_) { result = null; }
        }
        if (result && result.warning) {
            cellStatusClass = "tool-cell-status-warning";
            cellStatusLabel = tr("Warning");
        } else if (result && (result.error || result.ok === false || result.cancelled || result.timed_out || (result.exit_code != null && Number(result.exit_code) !== 0))) {
            cellStatusClass = "tool-cell-status-error";
            cellStatusLabel = tr("Failed");
        } else {
            cellStatusClass = "tool-cell-status-ok";
            cellStatusLabel = tr("Done");
        }
    } else if (tc && tc._runningMeta) {
        cellStatusClass = "tool-cell-status-running";
        cellStatusLabel = tr("Running");
    }
    const cellStatus = `<span class="tool-cell-status ${cellStatusClass}" title="${esc(cellStatusLabel)}">${esc(cellStatusLabel)}</span>`;

    function bodyFallback() {
        const argStr = ((tc.function && tc.function.arguments) || tc.arguments || "").substring(0, 60);
        return `<span class="tool-icon">🔧</span><span class="tool-label">${esc(name)}</span><span class="tool-path">${esc(argStr)}</span>`;
    }

    // Prefer custom schema from tool result when present (legacy strip fields or strip).
    const uiFromResult = parseToolUiSchema(resultContent != null ? resultContent : (tc && tc._resultContent));
    if (uiFromResult) {
        const stripSrc = (uiFromResult.strip && typeof uiFromResult.strip === "object")
            ? uiFromResult.strip
            : uiFromResult;
        if (stripSrc.label != null || stripSrc.icon != null || stripSrc.path != null || stripSrc.meta != null
            || stripSrc.subtitle != null || stripSrc.badge != null) {
            const fromStrip = formatToolCallFromUi(stripSrc, durationMs != null ? durationMs : tc.duration_ms);
            if (fromStrip) return fromStrip + cellStatus;
        }
    }
    // Args may also carry a one-shot ui (rare; for client-side tools).
    if (args && args.ui && typeof args.ui === "object") {
        const fromArgs = formatToolCallFromUi(args.ui, durationMs != null ? durationMs : tc.duration_ms);
        if (fromArgs) return fromArgs + cellStatus;
    }

    let body;
    switch (name) {
        case "file_history": {
            let result = cellResult;
            if (typeof result === "string") { try { result = JSON.parse(result); } catch (_) { result = null; } }
            const count = result && Array.isArray(result.entries) ? result.entries.length : null;
            const target = args.path || "";
            const badge = count == null ? tr("List") : count + " " + tr("Records");
            body = `<span class="tool-icon">🕘</span><span class="tool-label">${esc(tr("File history"))}</span>${path(target)}${meta(badge)}`;
            break;
        }
        case "read_file": {
            let range = "";
            if (args.from_line && args.to_line) range = `L${args.from_line}-${args.to_line}`;
            else if (args.from_line) range = `L${args.from_line}+`;
            body = `<span class="tool-icon">📄</span><span class="tool-label">${tr("Read")}</span>${path(args.path)}${meta(range)}`;
            break;
        }
        case "edit_file": {
            const range = args.from_line && args.to_line ? `L${args.from_line}-${args.to_line}` : "";
            body = `<span class="tool-icon">✏️</span><span class="tool-label">${tr("Edit")}</span>${path(args.path)}${meta(range)}`;
            break;
        }
        case "create_file":
            body = `<span class="tool-icon">➕</span><span class="tool-label">${tr("Create")}</span>${path(args.path)}`;
            break;
        case "update_file":
            body = `<span class="tool-icon">📝</span><span class="tool-label">${tr("Update")}</span>${path(args.path)}`;
            break;
        case "delete_file":
            body = `<span class="tool-icon">🗑️</span><span class="tool-label">${tr("Delete")}</span>${path(args.path)}`;
            break;
        case "create_dir":
            body = `<span class="tool-icon">📁</span><span class="tool-label">${tr("Create dir")}</span>${path(args.path)}`;
            break;
        case "list_files":
            body = `<span class="tool-icon">📂</span><span class="tool-label">${tr("List")}</span>${path(args.path || "/")}`;
            break;
        case "find": {
            const m = [];
            if (args.name) m.push(args.name);
            if (args.type) m.push("type=" + args.type);
            if (args.max_depth != null) m.push("depth=" + args.max_depth);
            body = `<span class="tool-icon">🔎</span><span class="tool-label">Find</span>${path(args.path || "/")}${meta(m.join(" "))}`;
            break;
        }
        case "grep":
            body = `<span class="tool-icon">🔍</span><span class="tool-label">Grep</span><span class="tool-grep-content"><span class="tool-grep-pattern">"${esc(args.pattern || "")}"</span>${args.path ? ` <span class="tool-grep-location">in ${esc(args.path)}</span>` : ""}</span>`;
            break;
        case "get_logs":
            body = `<span class="tool-icon">📋</span><span class="tool-label">Logs</span>${args.count ? meta("(" + args.count + ")") : ""}`;
            break;
        case "http_request": {
            const fp = args.fingerprint || args.impersonate || args.target;
            body = `<span class="tool-icon">🌐</span><span class="tool-label">${esc((args.method || "GET").toUpperCase())}</span>${path(args.url)}${fp ? meta("fp=" + String(fp)) : ""}`;
            break;
        }
        case "manage_cron":
            body = `<span class="tool-icon">⏰</span><span class="tool-label">Cron ${esc(args.action || "")}</span>${args.name ? path('"' + args.name + '"') : ""}`;
            break;
        case "exec_lua": {
            const code = (args.script || "").substring(0, 60);
            body = `<span class="tool-icon">🧪</span><span class="tool-label">Lua</span><span class="tool-path">${esc(code)}${args.script && args.script.length > 60 ? "…" : ""}</span>`;
            break;
        }
        case "exec_module": {
            let execArgs = "";
            const rawArgs = args.args !== undefined ? args.args : args.params;
            if (rawArgs !== undefined) {
                const s = JSON.stringify(rawArgs);
                execArgs = s.length > 50 ? s.substring(0, 50) + "…" : s;
            }
            body = `<span class="tool-icon">⚙️</span><span class="tool-label">Exec</span><span class="tool-path">${esc(args.module_name || "")}.${esc(args.method_name || "")}(${esc(execArgs)})</span>`;
            break;
        }
        case "list_mcp_tools":
            body = `<span class="tool-icon">🤖</span><span class="tool-label">MCP list</span><span class="tool-path">${esc(args.server || "")}</span>`;
            break;
        case "call_mcp_tool": {
            let mcpArgs = "";
            if (args.arguments) {
                const s = JSON.stringify(args.arguments);
                mcpArgs = s.length > 50 ? s.substring(0, 50) + "…" : s;
            }
            let result = resultContent != null ? resultContent : tc._resultContent;
            if (typeof result === "string") { try { result = JSON.parse(result); } catch (_) { result = null; } }
            const loggedTool = ["ssh_exec", "ssh_attach"].includes(args.tool_name)
                || (args.server === "git" && String(args.tool_name || "").startsWith("git_"));
            const payload = result && result.result;
            const processes = payload && Array.isArray(payload.processes) && payload.processes.length
                ? payload.processes : payload && payload.process_id != null ? [{id: payload.process_id}] : [];
            const logButton = loggedTool && processes.length
                ? processes.map((process, index) => `<button type="button" class="tool-view-process-log" data-full-process-log-id="${esc(String(process.id))}">${esc(tr("View process log"))}${processes.length > 1 ? ` ${index + 1}` : ""}</button>`).join("")
                : loggedTool && !result && tc.id
                    ? `<button type="button" class="tool-view-process-log tool-view-process-log-live" data-process-tool-call-id="${esc(String(tc.id))}">${esc(tr("View process log"))}</button>` : "";
            body = `<span class="tool-icon">🤖</span><span class="tool-label">MCP</span><span class="tool-path">${esc(args.server || "")}::${esc(args.tool_name || "")}(${esc(mcpArgs)})</span>${logButton}`;
            break;
        }
        case "exec_js": {
            const code = (args.code || "").substring(0, 50);
            body = `<span class="tool-icon">💻</span><span class="tool-label">JS</span><span class="tool-path">${esc(code)}${args.code && args.code.length > 50 ? "…" : ""}</span>`;
            break;
        }
        case "toggle_preview":
            body = `<span class="tool-icon">👁️</span><span class="tool-label">Toggle preview</span>`;
            break;
        case "toggle_cron":
            body = `<span class="tool-icon">⏰</span><span class="tool-label">Toggle cron</span>`;
            break;
        case "reload_lua":
            body = `<span class="tool-icon">🔄</span><span class="tool-label">Reload Lua</span>`;
            break;
        case "reload_ui":
            body = `<span class="tool-icon">🔄</span><span class="tool-label">Reload UI</span>`;
            break;
        case "get_console_logs":
            body = `<span class="tool-icon">🖥️</span><span class="tool-label">Console logs</span>`;
            break;
        case "get_lua_api_docs":
            body = `<span class="tool-icon">📖</span><span class="tool-label">Lua API</span>${path(args.module)}`;
            break;
        case "notify_workspace_agent":
            body = `<span class="tool-icon">📢</span><span class="tool-label">Notify</span>${meta((args.message || "").substring(0, 40))}`;
            break;
        case "provider": {
            const act = String(args.action || "");
            const labels = {
                list_models: "Models",
                list: "Provider list",
                get: "Provider get",
                add: "Provider add",
                update: "Provider update",
                delete: "Provider delete",
                remove: "Provider delete",
                reorder: "Provider reorder",
                get_user: "User providers",
                get_global: "Global providers",
                set_user: "Provider set disabled",
                set_global: "Provider set disabled",
            };
            const m = [];
            if (args.scope) m.push(String(args.scope));
            if (args.id) m.push("id=" + String(args.id).substring(0, 12));
            if (args.name) m.push(String(args.name));
            if (Array.isArray(args.order)) m.push(String(args.order.length) + " ordered");
            if (Array.isArray(args.providers)) m.push(String(args.providers.length) + " providers");
            body = `<span class="tool-icon">🤖</span><span class="tool-label">${esc(tr(labels[act] || ("Provider " + act)))}</span>${meta(m.join(" "))}`;
            break;
        }
        case "memory": {
            const act = String(args.action || "");
            const labels = { list: "Memory list", search: "Memory search", get: "Memory get", add: "Memory add", update: "Memory update", delete: "Memory delete" };
            const m = [];
            if (args.category) m.push(args.category);
            if (args.key) m.push("key=" + args.key);
            if (args.id) m.push("id=" + args.id);
            if (args.q) m.push('"' + String(args.q).substring(0, 40) + '"');
            if (args.content) {
                const preview = String(args.content).replace(/\s+/g, " ").substring(0, 48);
                m.push(preview + (String(args.content).length > 48 ? "…" : ""));
            }
            body = `<span class="tool-icon">🧠</span><span class="tool-label">${esc(tr(labels[act] || ("Memory " + act)))}</span>${meta(m.join(" · "))}`;
            break;
        }
        case "todo": {
            const act = String(args.action || "");
            const st = args.status ? String(args.status) : "";
            const doneish = act === "update" && /^(done|complete|completed)$/i.test(st);
            const labels = { list: "Todo list", add: "Todo add", update: doneish ? "Todo done" : "Todo update", remove: "Todo remove" };
            const det = args.details != null ? String(args.details).replace(/\s+/g, " ").substring(0, 40) : "";
            body = `<span class="tool-icon">✅</span><span class="tool-label">${esc(tr(labels[act] || ("Todo " + act)))}</span>${args.title ? path(args.title) : ""}${args.id ? meta(args.id) : ""}${st ? meta(st) : ""}${det ? meta(det + (String(args.details).length > 40 ? "…" : "")) : ""}`;
            break;
        }
        case "widget": {
            const act = String(args.action || "");
            const labels = { states: "Widget states", list: "List widgets", get: "Get widget", save: "Save widget", restore: "Restore widget", delete: "Delete widget" };
            body = `<span class="tool-icon">🧩</span><span class="tool-label">${esc(tr(labels[act] || ("Widget " + act)))}</span>${args.id ? path(args.id) : args.q ? path(args.q) : ""}${args.target ? meta(args.target) : ""}`;
            break;
        }
        case "fork": {
            const act = String(args.action || "");
            const labels = { list: "Fork list", create: "Fork create", dispatch: "Fork dispatch", result: "Fork result", delete: "Fork delete" };
            const m = [];
            if (args.include_hidden === true) m.push("include_hidden");
            if (args.keep_history === true) m.push("keep_history");
            if (act === "dispatch" && args.prompt) {
                const prev = String(args.prompt).replace(/\s+/g, " ").substring(0, 48);
                m.push(prev + (String(args.prompt).length > 48 ? "…" : ""));
            }
            body = `<span class="tool-icon">🔀</span><span class="tool-label">${esc(tr(labels[act] || ("Fork " + act)))}</span>${path(args.thread_id || (act === "dispatch" ? "new" : args.title || ""))}${meta(m.join(" · "))}`;
            break;
        }
        case "process": {
            const labels = { list: "List background processes", get: "View process", kill: "Stop process" };
            let result = resultContent != null ? resultContent : tc._resultContent;
            if (typeof result === "string") { try { result = JSON.parse(result); } catch (_) { result = null; } }
            const job = result && (result.process || result);
            const states = { running: "Running", completed: "Completed", failed: "Failed", timed_out: "Timed out", killed: "Killed" };
            const summary = result && Array.isArray(result.processes) ? result.processes.length + " " + tr("processes")
                : result && result.error ? tr("Process operation failed") : job && job.status ? tr(states[job.status] || job.status) : "";
            body = `<span class="tool-icon">◷</span><span class="tool-label">${esc(tr(labels[args.action || "list"] || "Process"))}</span>${args.id != null ? path("#" + args.id) : ""}${meta(summary)}`;
            break;
        }
        case "bash": {
            const cmd = String(args.command || "").replace(/\s+/g, " ").substring(0, 80);
            let result = resultContent != null ? resultContent : tc._resultContent;
            if (typeof result === "string") { try { result = JSON.parse(result); } catch (_) { result = null; } }
            const background = args.background === true || (result && result.background === true);
            const job = result && result.process;
            const badge = background ? `<span class="tool-background-badge">◷ ${esc(tr("BACKGROUND"))}</span>` : "";
            const m = [];
            if (job && job.id != null) m.push("#" + job.id);
            if (args.cwd) m.push("cwd=" + args.cwd);
            const processId = job && job.id != null ? job.id
                : result && result.process_id != null ? result.process_id : null;
            const logButton = processId != null
                ? `<button type="button" class="tool-view-process-log" data-full-process-log-id="${esc(String(processId))}">${esc(tr("View process log"))}</button>`
                : !result && tc && tc.id
                    ? `<button type="button" class="tool-view-process-log tool-view-process-log-live" data-process-tool-call-id="${esc(String(tc.id))}">${esc(tr("View process log"))}</button>`
                    : "";
            body = `<span class="tool-icon">${background ? "◷" : "⌨️"}</span><span class="tool-label">Bash</span>${badge}<span class="tool-path">${esc(cmd)}${args.command && args.command.length > 80 ? "…" : ""}</span>${meta(m.join(" · "))}${logButton}`;
            break;
        }
        case "open_page":
            body = `<span class="tool-icon">🖼️</span><span class="tool-label">Open page</span>${path((args.slug || "") + (args.path ? "/" + args.path : ""))}${args.title ? meta(args.title) : ""}`;
            break;
        case "place_widget":
            body = `<span class="tool-icon">📌</span><span class="tool-label">Place widget</span>${path(args.widget_id || args.id || "")}${args.title ? meta(args.title) : ""}`;
            break;
        case "close_page":
        case "close_placement":
            body = `<span class="tool-icon">❎</span><span class="tool-label">Close placement</span>${meta(args.id || (Array.isArray(args.ids) ? args.ids.join(",") : "") || "")}`;
            break;
        case "reload_page":
            body = `<span class="tool-icon">🔄</span><span class="tool-label">Reload placement</span>${meta(args.id || (Array.isArray(args.ids) ? args.ids.join(",") : "") || "")}`;
            break;
        case "set_layout":
            body = `<span class="tool-icon">📐</span><span class="tool-label">Set layout</span>${meta(String((args.placements || args.frames || []).length || 0) + " items")}`;
            break;
        case "get_workspace":
            body = `<span class="tool-icon">🗂️</span><span class="tool-label">Get workspace</span>`;
            break;
        case "lock_layout":
            body = `<span class="tool-icon">🔒</span><span class="tool-label">Lock layout</span>`;
            break;
        case "unlock_layout":
            body = `<span class="tool-icon">🔓</span><span class="tool-label">Unlock layout</span>`;
            break;
        case "im_send_text": {
            const prev = (args.text || "").replace(/\s+/g, " ").substring(0, 60);
            body = `<span class="tool-icon">💬</span><span class="tool-label">IM text</span>${prev ? meta(prev + ((args.text || "").length > 60 ? "…" : "")) : ""}`;
            break;
        }
        case "im_send_image":
            body = `<span class="tool-icon">🖼️</span><span class="tool-label">IM image</span>${args.path ? path(args.path) : args.url ? path(args.url.substring(0, 60)) : ""}${args.caption ? meta(args.caption.substring(0, 40)) : ""}`;
            break;
        case "im_send_voice":
            body = `<span class="tool-icon">🎤</span><span class="tool-label">IM voice</span>${args.path ? path(args.path) : ""}`;
            break;
        case "im_send_file":
            body = `<span class="tool-icon">📎</span><span class="tool-label">IM file</span>${args.file_name ? path(args.file_name) : args.path ? path(args.path) : ""}`;
            break;
        case "im_send_video":
            body = `<span class="tool-icon">🎬</span><span class="tool-label">IM video</span>${args.path ? path(args.path) : args.url ? path(args.url.substring(0, 60)) : ""}${args.caption ? meta(args.caption.substring(0, 40)) : ""}`;
            break;
        case "im_send_typing":
            body = `<span class="tool-icon">⌨️</span><span class="tool-label">IM typing</span>${args.active === false ? meta("cancel") : ""}`;
            break;
        case "generate_image": // legacy history
        case "luan_generate_image": {
            const prev = (args.prompt || "").replace(/\s+/g, " ").substring(0, 50);
            body = `<span class="tool-icon">🎨</span><span class="tool-label">Generate image</span>${prev ? meta(prev + ((args.prompt || "").length > 50 ? "…" : "")) : ""}`;
            break;
        }
        case "generate_video": // legacy history
        case "luan_generate_video": {
            const prev = (args.prompt || "").replace(/\s+/g, " ").substring(0, 50);
            body = `<span class="tool-icon">🎥</span><span class="tool-label">Generate video</span>${prev ? meta(prev + ((args.prompt || "").length > 50 ? "…" : "")) : ""}`;
            break;
        }
        default:
            body = bodyFallback();
            break;
    }
    return body + cellStatus + durHtml;
}
// Split hunk text into display lines (empty string → one blank line when count>0).
function editFileHunkLines(text, count) {
    if (count != null && Number(count) === 0) return [];
    if (text == null) return [];
    const s = String(text).replace(/\r/g, "");
    if (s === "") return (count == null || Number(count) > 0) ? [""] : [];
    return s.split("\n");
}

// Source-file style unified diff: line gutters + red/green highlight.
// startLine = applied from_line (1-based) for both old/new numbering at window start.
function formatEditFileSourceDiff(esc, hunks, startLine) {
    if (!Array.isArray(hunks) || !hunks.length) return "";
    let oldNo = Math.max(1, Number(startLine) || 1);
    let newNo = oldNo;
    const rows = [];
    const pushRow = (kind, mark, text, oLn, nLn) => {
        const o = oLn != null ? String(oLn) : "";
        const n = nLn != null ? String(nLn) : "";
        rows.push(
            `<div class="diff-line diff-${kind}">` +
            `<span class="diff-gutter" aria-hidden="true">` +
            `<span class="diff-ln-old">${esc(o)}</span>` +
            `<span class="diff-ln-new">${esc(n)}</span>` +
            `</span>` +
            `<span class="diff-mark">${esc(mark)}</span>` +
            `<span class="diff-code">${esc(text)}</span>` +
            `</div>`
        );
    };
    for (const h of hunks) {
        if (!h || typeof h !== "object") continue;
        const op = h.op || "replace";
        const oldLs = editFileHunkLines(h.old_text, h.old_count);
        const newLs = editFileHunkLines(h.new_text, h.new_count);
        if (op === "equal") {
            for (const line of oldLs) {
                pushRow("ctx", " ", line, oldNo, newNo);
                oldNo++;
                newNo++;
            }
        } else if (op === "insert") {
            for (const line of newLs) {
                pushRow("add", "+", line, null, newNo);
                newNo++;
            }
        } else if (op === "delete") {
            for (const line of oldLs) {
                pushRow("del", "-", line, oldNo, null);
                oldNo++;
            }
        } else {
            for (const line of oldLs) {
                pushRow("del", "-", line, oldNo, null);
                oldNo++;
            }
            for (const line of newLs) {
                pushRow("add", "+", line, null, newNo);
                newNo++;
            }
        }
    }
    if (!rows.length) return "";
    return `<div class="tool-file-diff"><div class="tool-file-diff-body">${rows.join("")}</div></div>`;
}

// Build unified hunks from old/new args via LCS (legacy results without plan.diff).
function editFileLcsHunks(oldLines, newLines) {
    const m = oldLines.length, n = newLines.length;
    const dp = Array.from({ length: m + 1 }, () => new Array(n + 1).fill(0));
    for (let i = 1; i <= m; i++) {
        for (let j = 1; j <= n; j++) {
            dp[i][j] = oldLines[i - 1] === newLines[j - 1]
                ? dp[i - 1][j - 1] + 1
                : Math.max(dp[i - 1][j], dp[i][j - 1]);
        }
    }
    // Walk LCS into reverse ops, then merge into hunks.
    const ops = [];
    let i = m, j = n;
    while (i > 0 || j > 0) {
        if (i > 0 && j > 0 && oldLines[i - 1] === newLines[j - 1]) {
            ops.push({ op: "equal", old: oldLines[i - 1], neu: newLines[j - 1] });
            i--; j--;
        } else if (j > 0 && (i === 0 || dp[i][j - 1] >= dp[i - 1][j])) {
            ops.push({ op: "insert", neu: newLines[j - 1] });
            j--;
        } else {
            ops.push({ op: "delete", old: oldLines[i - 1] });
            i--;
        }
    }
    ops.reverse();
    const hunks = [];
    for (const o of ops) {
        const last = hunks[hunks.length - 1];
        if (o.op === "equal") {
            if (last && last.op === "equal") {
                last.old_text += (last.old_count ? "\n" : "") + o.old;
                last.new_text += (last.new_count ? "\n" : "") + o.neu;
                last.old_count++;
                last.new_count++;
            } else {
                hunks.push({ op: "equal", old_text: o.old, new_text: o.neu, old_count: 1, new_count: 1 });
            }
        } else if (o.op === "insert") {
            if (last && (last.op === "insert" || last.op === "replace")) {
                last.new_text += (last.new_count ? "\n" : "") + o.neu;
                last.new_count++;
                if (last.op === "insert" && last.old_count > 0) last.op = "replace";
            } else if (last && last.op === "delete") {
                last.op = "replace";
                last.new_text = o.neu;
                last.new_count = 1;
            } else {
                hunks.push({ op: "insert", old_text: "", new_text: o.neu, old_count: 0, new_count: 1 });
            }
        } else {
            if (last && (last.op === "delete" || last.op === "replace")) {
                last.old_text += (last.old_count ? "\n" : "") + o.old;
                last.old_count++;
            } else {
                hunks.push({ op: "delete", old_text: o.old, new_text: "", old_count: 1, new_count: 0 });
            }
        }
    }
    return hunks;
}

// Process tools share a readable snapshot view across Admin and Agent.
function formatProcessToolResult(result, args) {
    const esc = _toolEsc;
    const tr = text => window.LuanI18n ? LuanI18n.t(text) : text;
    const action = (args && args.action) || "list";
    const labels = { running: "Running", completed: "Completed", failed: "Failed", timed_out: "Timed out", killed: "Killed" };
    const field = (label, value) => value == null || value === "" ? "" : `<div class="tool-bash-field"><dt>${esc(tr(label))}</dt><dd>${esc(String(value))}</dd></div>`;
    const note = text => `<p class="tool-process-note">${esc(tr(text))}</p>`;
    if (!result) return note("Waiting for process result…");
    if (result.error || result.ok === false) {
        const errors = { not_found: "Background process not found.", forbidden: "You are not allowed to view this process log.", full_log_unavailable: "Full process log is unavailable; complete history cannot be shown.", log_export_failed: "Unable to export process log files.", "background process not found": "Background process not found.", "background process already ended": "Background process already ended.", "process requires root role": "Process management requires root access." };
        return `<div class="tool-process-error" role="status">${esc(tr("Process operation failed"))}: ${esc(tr(errors[result.error] || String(result.error || "Unknown error")))}</div>`;
    }
    if (result.type === "path" && result.path) {
        return `<div class="tool-process-result">${note("Process result is too large to display here. Open the saved file for full output.")}<code>${esc(result.path)}</code>${field("Result size", result.size == null ? null : result.size + " bytes")}</div>`;
    }
    const jobs = Array.isArray(result.processes) ? result.processes : [result.process || result];
    const isList = Array.isArray(result.processes);
    const cards = jobs.map(job => {
        const state = String(job.status || "unknown");
        const stateClass = Object.prototype.hasOwnProperty.call(labels, state) ? state : "unknown";
        const owner = job.owner || {};
        const timeout = job.timeout_enabled === false || Number(job.timeout_ms) === 0
            ? tr("No timeout") : job.timeout_ms != null ? String(job.timeout_ms) + "ms" : null;
        const fields = field("Elapsed time", job.duration_ms == null ? null : formatToolDuration(Number(job.duration_ms)))
            + field("Exit code", job.exit_code) + field("Timeout policy", timeout)
            + field("Working directory", job.cwd) + field("Thread", owner.thread_id) + field("Slug", owner.slug);
        const command = job.command ? `<pre class="tool-process-command">${esc(String(job.command))}</pre>` : "";
        const flags = (job.truncated && !job.log_snapshot ? note("Tool output preview was truncated. Use Open full log to view the complete retained log.") : "")
            + (job.timed_out && state !== "timed_out" ? note("Timed out") : "")
            + (job.killed && state !== "killed" ? note("Killed") : "");
        let output = "";
        let previewLimited = false;
        if (!isList) {
            for (const stream of ["stdout", "stderr"]) {
                if (typeof job[stream] === "string" && job[stream].length) {
                    const value = job[stream];
                    const preview = formatProcessStreamText(value.length > 3000 ? value.substring(0, 3000) + "\n…" : value);
                    if (value.length > 3000) previewLimited = true;
                    output += `<details class="tool-process-output" open><summary>${esc(tr(stream === "stdout" ? "Standard output" : "Standard error"))}</summary><pre class="tool-result-code tool-process-stream" style="white-space:pre;overflow:auto;overflow-wrap:normal;word-break:normal">${esc(preview)}</pre></details>`;
                }
            }
            if (job.stdout_path || job.stderr_path) {
                for (const stream of ["stdout", "stderr"]) {
                    if (job[stream + "_path"]) output += `<div class="tool-process-note"><strong>${esc(stream)}</strong> <code>${esc(job[stream + "_path"])}</code> · ${esc(String(job[stream + "_bytes"] || 0))} bytes</div>`;
                }
            }
            if (job.stderr_note) output += note(String(job.stderr_note));
            if (!output) output = note(typeof job.stdout === "string" || typeof job.stderr === "string"
                ? "No captured output." : "Output was not included in this operation. Use View process to retrieve captured output.");
        }
        const previewNote = previewLimited
            ? note("Tool output preview was truncated. Use Open full log to view the complete retained log.") : "";
        const fullLog = Number.isSafeInteger(Number(job.id)) && Number(job.id) > 0 && owner.slug
            ? `<button type="button" class="tool-process-full-log" data-full-process-log-id="${esc(String(job.id))}" data-process-slug="${esc(owner.slug)}">${esc(tr("Open full log"))}</button>` : "";
        return `<article class="tool-process-card"><header><strong>${esc(tr("Process"))} #${esc(String(job.id == null ? (args && args.id) || "—" : job.id))}</strong><span class="tool-process-status is-${stateClass}">${esc(tr(labels[state] || state))}</span></header>${command}<dl class="tool-bash-fields">${fields}</dl>${flags}${previewNote}${fullLog}${output}</article>`;
    }).join("");
    const title = isList ? tr("Background processes") + " · " + jobs.length
        : tr(action === "kill" ? "Process termination result" : "Process details");
    const running = isList ? jobs.filter(job => job.status === "running").length : 0;
    return `<section class="tool-process-result"><h3>${esc(title)}</h3>${isList ? `<p class="tool-process-note">${esc(tr("Running"))}: ${running} · ${esc(tr("Finished"))}: ${jobs.length - running}</p>` : ""}${jobs.length ? cards : note("No background processes.")}${note("Snapshot at tool execution. For live logs, open the background-process panel.")}</section>`;
}

// Recovery-only history: render the returned snapshot, never poll or fetch automatically.
function formatFileHistoryResult(parsed, args) {
    const esc = _toolEsc;
    const tr = text => window.LuanI18n ? window.LuanI18n.t(text) : text;
    const rows = Array.isArray(parsed.entries) ? parsed.entries : [];
    const time = value => {
        const date = new Date(Number(value) * 1000);
        return value != null && Number.isFinite(date.getTime()) ? date.toLocaleString() : "—";
    };
    const pretty = value => {
        if (typeof value !== "string") return JSON.stringify(value, null, 2);
        try { return JSON.stringify(JSON.parse(value), null, 2); } catch (_) { return value; }
    };
    const section = (label, value, open) => value == null ? "" :
        `<details class="tool-detail-section"${open ? " open" : ""}><summary>${esc(tr(label))}</summary><pre class="tool-detail-code">${esc(pretty(value))}</pre></details>`;
    const labels = {create_file: "Create file", edit_file: "Edit file", create_dir: "Create directory", delete_file: "Delete file"};
    const cards = rows.filter(row => row && typeof row === "object").map(row => {
        const state = row.status === "error" ? "error" : row.status === "completed" ? "ok" : "pending";
        const stateLabel = state === "error" ? "Failed" : state === "ok" ? "Done" : "Pending";
        const fields = [["File", row.path || "—"], ["Started", time(row.started_at)],
            ["Finished", time(row.finished_at)], ["Thread", row.thread_id || "main"],
            ["Tool call ID", row.tool_call_id || "—"]];
        const fieldHtml = fields.map(([key,value]) => `<div><dt>${esc(tr(key))}</dt><dd>${esc(value)}</dd></div>`).join("");
        let details = "";
        if (row.arguments != null || row.result != null) {
            let recordedArgs = null;
            try { recordedArgs = JSON.parse(row.arguments); } catch (_) {}
            if (recordedArgs && typeof recordedArgs === "object") {
                details += section("File content", recordedArgs.content, true);
                details += section("Old content", recordedArgs.old_content, false);
                details += section("New content", recordedArgs.new_content, true);
            }
            details += section("Recorded arguments", row.arguments, false);
            details += section("Recorded result", row.result, true);
            if (row.status === "pending") details += `<p class="tool-process-note">${esc(tr("Pending record: the operation may or may not have completed."))}</p>`;
        } else {
            details = `<p class="tool-process-note">${esc(tr("Arguments"))}: ${esc(row.arguments_bytes == null ? "—" : row.arguments_bytes)} B · ${esc(tr("Result"))}: ${esc(row.result_bytes == null ? "—" : row.result_bytes)} B</p>`;
        }
        return `<article class="tool-process-card"><header><strong>#${esc(row.id)} · ${esc(tr(labels[row.tool_name] || row.tool_name || "File operation"))}</strong><span class="tool-process-status is-${state}">${esc(tr(stateLabel))}</span></header><dl class="tool-bash-fields">${fieldHtml}</dl>${details}</article>`;
    }).join("");
    const filter = args && args.path ? `<p class="tool-process-note">${esc(tr("File"))}: ${esc(args.path)}</p>` : "";
    const offset = parsed.has_more ? `<p class="tool-process-note">${esc(tr("More records available. Next offset"))}: ${esc(parsed.next_offset)}</p>` : "";
    return `<section class="tool-process-result"><h3>${esc(tr("File history"))} · ${rows.length}</h3><p class="tool-process-note">${esc(tr("For data-loss recovery only. This is an audit, not a backup."))}</p>${filter}${cards || `<p class="tool-process-note">${esc(tr("No file operations found."))}</p>`}${offset}</section>`;
}

function formatToolResultFull(content, toolName, argsStr) {
    const esc = _toolEsc;
    const tr = s => window.LuanI18n ? window.LuanI18n.t(s) : s;
    const name = String(toolName || "tool");
    let parsedArgs = null;
    let rawArgsText = argsStr == null ? "" : String(argsStr);
    if (rawArgsText !== "") {
        try { parsedArgs = JSON.parse(rawArgsText); } catch (_) {}
    }
    let argsHtml = `<span class="tool-detail-empty">${esc(tr("No arguments"))}</span>`;
    if (rawArgsText !== "") {
        let argsText = rawArgsText;
        try { argsText = JSON.stringify(parsedArgs, null, 2); } catch (_) {}
        argsHtml = esc(argsText);
    }
    let friendlyArgs = "";
    if (name === "bash" && parsedArgs && typeof parsedArgs === "object" && !Array.isArray(parsedArgs)) {
        const rows = [];
        const addRow = (label, value) => {
            if (value == null || value === "") return;
            const display = typeof value === "boolean" ? (value ? tr("Yes") : tr("No")) : String(value);
            rows.push(`<div class="tool-ui-field"><span class="tool-ui-field-k">${esc(tr(label))}</span><span class="tool-ui-field-v">${esc(display)}</span></div>`);
        };
        addRow("Command", parsedArgs.command);
        addRow("Working directory", parsedArgs.cwd);
        addRow("Background", parsedArgs.background);
        addRow("Timeout", parsedArgs.timeout_ms == null ? null : String(parsedArgs.timeout_ms) + "ms");
        addRow("Absolute host path", parsedArgs.absolute_cwd);
        if (rows.length) friendlyArgs = `<div class="tool-ui-fields tool-bash-arguments-summary">${rows.join("")}</div>`;
    }

    let resultText = content == null ? tr("No result yet") : String(content);
    let resultLabel = content == null ? tr("Pending") : tr("Raw result");
    try { resultText = JSON.stringify(JSON.parse(resultText), null, 2); } catch (_) {}
    const status = content == null ? "pending" : (() => {
        try {
            const value = JSON.parse(String(content));
            if (value && (value.error || value.ok === false || value.cancelled || value.timed_out || (value.exit_code != null && Number(value.exit_code) !== 0))) return "error";
            if (value && value.warning) return "warning";
        } catch (_) {}
        return "success";
    })();
    const statusClass = status === "error" ? "tool-detail-status-error" : status === "warning" ? "tool-detail-status-warning" : status === "pending" ? "tool-detail-status-pending" : "tool-detail-status-ok";
    const size = content == null ? "" : ` · ${String(content).length.toLocaleString()} ${tr("chars")}`;
    let formatted = "";
    if (content != null && typeof formatToolResult === "function") {
        // Popup already surfaces raw arguments in its own Arguments section
        // below; suppress the args re-print inside inline formatters so the
        // Formatted view stays focused on results.
        try { formatted = formatToolResult(content, toolName, argsStr, { omitArgs: true }) || ""; } catch (_) { formatted = ""; }
    }
    const formattedBlock = formatted
        ? `<details class="tool-detail-section" open><summary>${esc(tr("Formatted view"))}</summary><div class="tool-detail-formatted">${formatted}</div></details>`
        : "";
    // Bash arguments get a readable summary first, while Raw JSON remains
    // available for exact replay/debugging. Other tools keep the existing view.
    const argsBody = friendlyArgs
        ? friendlyArgs + `<details class="tool-detail-section"><summary>${esc(tr("Raw JSON"))}</summary><pre class="tool-result-code tool-detail-code">${argsHtml}</pre></details>`
        : `<pre class="tool-result-code tool-detail-code">${argsHtml}</pre>`;
    const argsBlock = `<details class="tool-detail-section"><summary>${esc(tr("Arguments"))}</summary>${argsBody}</details>`;
    const rawOpen = content == null ? " open" : "";
    return `<div class="tool-detail-header"><div><strong>${esc(name)}</strong><span class="tool-detail-subtitle">${esc(tr("Complete execution details"))}${esc(size)}</span></div><span class="tool-detail-status ${statusClass}">${esc(tr(status))}</span></div>` +
        formattedBlock +
        argsBlock +
        `<details class="tool-detail-section"${rawOpen}><summary>${esc(resultLabel)}</summary><pre class="tool-result-code tool-detail-code">${esc(resultText)}</pre></details>`;
}

function formatToolResult(content, toolName, argsStr, opts) {
    const esc = _toolEsc;
    const tr = s => window.LuanI18n ? window.LuanI18n.t(s) : s;
    // opts.omitArgs: called from popup (formatToolResultFull), which already
    // renders a dedicated Arguments section — inline formatters must not
    // re-print raw call args (script/command/params/argsBlock) here.
    // Meta headers (module.method(), server::tool) stay: they are labels, not
    // JSON replays. edit_file keeps args in-context: old_content/new_content
    // are woven into the diff/error view, not standalone arg dumps.
    const omitArgs = !!(opts && opts.omitArgs);
    let parsed = null;
    // Many tools (grep/find/list_files text mode, get_lua_api_docs, …) return
    // plain text, not JSON. Only attempt a parse — and only warn on failure —
    // when the payload actually looks like JSON, to avoid noisy console errors.
    const looksJson = typeof content === "string"
        && /^[\s]*[{[]/.test(content);
    if (looksJson) {
        try { parsed = JSON.parse(content); } catch(e) {
            console.warn("[formatToolResult] JSON.parse content failed:", e.message, content && content.substring(0, 200));
            // Retry after sanitizing control characters (legacy data may contain raw tabs etc.)
            try { parsed = JSON.parse(content.replace(/[\x00-\x1f]/g, m => m === '\n' ? '\\n' : m === '\t' ? '    ' : '')); } catch(e2) { console.warn("[formatToolResult] JSON.parse retry failed:", e2.message); }
        }
    }
    let args = null;
    if (argsStr) { try { args = JSON.parse(argsStr); } catch(e) { console.warn("[formatToolResult] JSON.parse args failed:", e.message); } }

    // Localize stable recycle-bin diagnostics for display, not wire/history data.
    if (parsed && parsed.error === "Files inside .trash are read-only.") {
        return `<div class="tool-result-error">❌ ${esc(tr("Files inside .trash are read-only."))}</div>`;
    }

    // Custom cell/result schema from tool payload (ui / cell) — tree body or legacy flat.
    const uiSchema = parseToolUiSchema(parsed || content);
    if (uiSchema) {
        const norm = normalizeUi(uiSchema);
        if (norm && norm.form === "tree" && norm.body) {
            // Dialog body only (strip already used by formatToolCall); no nested card chrome.
            const bodyHtml = renderNode(norm.body, { depth: 0, count: 0 });
            if (bodyHtml) return bodyHtml;
        }
        const fromUi = formatToolResultFromUi(uiSchema, parsed);
        if (fromUi) return fromUi;
    }

    if (toolName === "file_history" && parsed && !parsed.error && parsed.type !== "path") {
        return formatFileHistoryResult(parsed, args);
    }
    if (toolName === "process") return formatProcessToolResult(parsed, args);

    // Large tool payloads may spill to workspace tmp/ as {type:"path", path, size}.
    // http_request has its own richer path UI below; handle the generic case here first.
    if (parsed && parsed.type === "path" && parsed.path && toolName !== "http_request") {
        const size = parsed.size != null ? ` (${parsed.size} bytes)` : "";
        return `<span class="tool-result-ok">✓</span><span class="tool-result-text">Result saved to ${esc(parsed.path)}${esc(size)}</span>`;
    }

    if (toolName === "recognize_image" && parsed && parsed.synthetic_user_message
        && Array.isArray(parsed.synthetic_user_message.content)) {
        const parts = parsed.synthetic_user_message.content;
        const images = parts.filter(p => p && p.type === "image" && (p.path || p.data));
        const imageHtml = images.map(function (p) {
            const ref = p.path || "";
            const src = p.data
                ? "data:" + (p.mime || "image/png") + ";base64," + p.data
                : "";
            return `<div class="tool-recognize-image" data-media-path="${esc(ref)}" data-image-data="${esc(src)}"><div class="tool-recognize-image-placeholder">🖼️ ${esc(ref || tr("recognized image"))}</div></div>`;
        }).join("");
        const text = parts.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
        return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(tr("Image sent to vision"))}</span>${text ? `<div class="tool-result-text">${esc(text)}</div>` : ""}${imageHtml}`;
    }

    if ((toolName === "find" || toolName === "grep") && parsed?.cancelled === true) {
        return `<div class="tool-result-error">⏹ ${esc(tr("File scan cancelled"))}</div>`;
    }
    if ((toolName === "exec_lua" || toolName === "exec_module") && parsed?.cancelled === true) {
        return `<div class="tool-result-error">⏹ ${esc(tr("Lua execution cancelled"))}</div>`;
    }
    const customErrorTools = ["exec_js", "exec_lua", "exec_module", "http_request", "list_mcp_tools", "call_mcp_tool", "bash", "edit_file"];
    if (parsed && parsed.error && !customErrorTools.includes(toolName) && !(toolName && toolName.startsWith("im_send_")) && !["generate_image", "generate_video", "luan_generate_image", "luan_generate_video"].includes(toolName)) {
        return `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
    }

    if (parsed && parsed.ok && ["create_file","update_file"].includes(toolName)) {
        let header = parsed.path ? `<span class="tool-result-text">${esc(parsed.path)}${parsed.total_lines ? " (" + parsed.total_lines + " lines)" : ""}</span>` : "";
        let contentBlock = "";
        if (args && args.content) {
            const c = args.content.length > 3000 ? args.content.substring(0, 3000) + "\n…" : args.content;
            contentBlock = `<details class="tool-result-section" open><summary>Content</summary><pre class="tool-result-code">${esc(c)}</pre></details>`;
        }
        return `<span class="tool-result-ok">✓</span>${header}${contentBlock}`;
    }

    if (toolName === "edit_file" && parsed && parsed.ok) {
        // Prefer server-side plan diff (result.diff). Fall back to LCS on args.
        const pathStr = parsed.path || (args && args.path) || "";
        const from = parsed.from_line != null ? parsed.from_line : (args && args.from_line);
        const to = parsed.to_line != null ? parsed.to_line : (args && args.to_line);
        const bits = [];
        if (from != null && to != null) bits.push(`L${from}-${to}`);
        else if (from != null) bits.push(`L${from}`);
        if (parsed.strategy) bits.push(String(parsed.strategy));
        if (parsed.total_lines != null) bits.push(parsed.total_lines + " lines");
        if (parsed.noop) bits.push("noop");
        if (parsed.trimmed) bits.push("trimmed");
        let header =
            `<div class="tool-file-diff-head">` +
            `<span class="tool-result-ok">✓</span>` +
            `<span class="tool-file-diff-path">${esc(pathStr)}</span>` +
            (bits.length ? `<span class="tool-file-diff-meta">${esc(bits.join(" · "))}</span>` : "") +
            `</div>`;
        if (parsed.request_from_line != null) {
            header += `<div class="tool-meta">requested L${esc(String(parsed.request_from_line))}-${esc(String(parsed.request_to_line != null ? parsed.request_to_line : parsed.request_from_line))} → applied L${esc(String(from))}-${esc(String(to))}</div>`;
        }
        if (parsed.warning) {
            header += `<div class="tool-file-diff-warning">⚠ ${esc(String(parsed.warning))}</div>`;
        }
        if (parsed.note) {
            header += `<div class="tool-meta">${esc(String(parsed.note))}</div>`;
        }

        let diffBlock = "";
        const planDiff = parsed.diff;
        if (planDiff && Array.isArray(planDiff.hunks) && planDiff.hunks.length > 0) {
            diffBlock = formatEditFileSourceDiff(esc, planDiff.hunks, from);
        }

        if (!diffBlock && args && (args.old_content != null || args.new_content != null)) {
            const oldLines = editFileHunkLines(args.old_content || "", null);
            const newLines = editFileHunkLines(args.new_content || "", null);
            const hunks = editFileLcsHunks(oldLines, newLines);
            diffBlock = formatEditFileSourceDiff(esc, hunks, from);
        }

        return `${header}${diffBlock}`;
    }

    if (toolName === "edit_file" && parsed && parsed.error) {
        let detail = `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        const mismatch = parsed.old_content_mismatch;
        const translate = (text) => window.LuanI18n && typeof window.LuanI18n.t === "function" ? window.LuanI18n.t(text) : text;
        if (mismatch) {
            const inline = mismatch.inline_diff && Array.isArray(mismatch.inline_diff.segments)
                && mismatch.inline_diff.segments.length > 0 ? mismatch.inline_diff : null;
            if (inline && Array.isArray(inline.segments)) {
                const omission = bytes => `<span class="tool-meta"> ⟨${esc(String(bytes))} B⟩ </span>`;
                const parts = inline.segments.map(segment => {
                    const literal = esc(JSON.stringify(String(segment.text == null ? "" : segment.text)));
                    const label = segment.op === "delete" ? translate("Expected old_content")
                        : segment.op === "insert" ? translate("Current file content") : "=";
                    const content = segment.op === "delete" ? `<del style="background:#fee2e2;color:#991b1b">${literal}</del>`
                        : segment.op === "insert" ? `<ins style="background:#dcfce7;color:#166534;text-decoration:none">${literal}</ins>` : literal;
                    return (segment.omitted_before_bytes > 0 ? omission(segment.omitted_before_bytes) : "")
                        + esc(label) + ": " + content
                        + (segment.omitted_bytes > 0 ? omission(segment.omitted_bytes) : "");
                });
                detail += `<pre class="tool-result-code">${esc("L" + inline.line + " · B" + inline.byte_column)}\n${parts.join("\n")}</pre>`;
            }
            if (mismatch.expected_old_content != null) detail += `<details class="tool-result-section"${inline ? "" : " open"}><summary>${esc(translate("Expected old_content"))}</summary><pre class="tool-result-code">${esc(mismatch.expected_old_content)}</pre></details>`;
            if (mismatch.current_file_content != null) detail += `<details class="tool-result-section"${inline ? "" : " open"}><summary>${esc(translate("Current file content"))}</summary><pre class="tool-result-code">${esc(mismatch.current_file_content)}</pre></details>`;
            if (mismatch.diff && Array.isArray(mismatch.diff.hunks) && mismatch.diff.hunks.length > 0) {
                const fullDiff = formatEditFileSourceDiff(esc, mismatch.diff.hunks, parsed.diff_at || args.from_line);
                detail += inline ? `<details class="tool-result-section"><summary>${esc(translate("Expected old_content") + " → " + translate("Current file content"))}</summary>${fullDiff}</details>` : fullDiff;
            }
        }
        if (args && args.old_content) detail += `<details class="tool-result-section"><summary>Requested old_content (full)</summary><pre class="tool-result-code">${esc(args.old_content)}</pre></details>`;
        if (args && args.new_content) detail += `<details class="tool-result-section"><summary>new_content</summary><pre class="tool-result-code">${esc(args.new_content)}</pre></details>`;
        return detail;
    }

    if (parsed && parsed.ok && ["delete_file","create_dir","manage_cron"].includes(toolName)) {
        let detail = "";
        if (parsed.path) detail = parsed.path;
        if (parsed.total_lines) detail += ` (${parsed.total_lines} lines)`;
        return `<span class="tool-result-ok">✓</span>${detail ? `<span class="tool-result-text">${esc(detail)}</span>` : ""}`;
    }

    if (toolName === "exec_lua" && (args || (parsed && (parsed.ok || parsed.error)))) {
        let scriptBlock = "";
        if (!omitArgs && args && args.script) {
            const s = args.script.length > 3000 ? args.script.substring(0, 3000) + "\n…" : args.script;
            scriptBlock = `<details class="tool-result-section" open><summary>Script</summary><pre class="tool-result-code">${esc(s)}</pre></details>`;
        }
        let resultBlock = "";
        let icon = '<span class="tool-result-ok">✓</span>';
        if (!parsed) {
            icon = '<span class="tool-meta">⏳ running</span>';
            resultBlock = `<div class="tool-result-text">No result yet — showing call arguments.</div>`;
        } else if (parsed.error) {
            icon = '<span class="tool-result-error">✗</span>';
            resultBlock = `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        } else if (parsed.results) {
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(JSON.stringify(parsed.results, null, 2))}</pre></details>`;
        } else if (parsed.result !== undefined) {
            const r = typeof parsed.result === "object" ? JSON.stringify(parsed.result, null, 2) : String(parsed.result);
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(r)}</pre></details>`;
        }
        return `${icon}${scriptBlock}${resultBlock}`;
    }

    if (toolName === "bash") {
        // Setup / allowlist errors have no process fields; cancel/timeout keep stdout + exit.
        if (parsed && parsed.error && !parsed.cancelled && parsed.exit_code == null && !parsed.stdout) {
            return `<div class="tool-result-error">❌ ${esc(tr(parsed.error))}</div>`;
        }
        let cmdBlock = "";
        if (!omitArgs && args && args.command) {
            const c = args.command.length > 3000 ? args.command.substring(0, 3000) + "\n…" : args.command;
            cmdBlock = `<details class="tool-result-section"><summary>${esc(tr("Command"))}</summary><pre class="tool-result-code">${esc(c)}</pre></details>`;
        }
        if (parsed && parsed.background === true && parsed.process) {
            const job = parsed.process;
            const owner = job.owner || {};
            const state = String(job.status || "running");
            const stateLabels = { running: "Running", completed: "Completed", failed: "Failed", timed_out: "Timed out", killed: "Killed" };
            const failed = parsed.ok === false || ["failed", "timed_out", "killed"].includes(state);
            const fields = [
                ["Process ID", job.id != null ? "#" + job.id : "—"],
                ["Status at launch", tr(stateLabels[state] || state)],
                ["Thread", owner.thread_id],
                ["Slug", owner.slug],
                ["Launch time", formatToolDuration(parsed.duration_ms)],
            ];
            const timeoutMs = job.timeout_ms != null ? job.timeout_ms : parsed.timeout_ms;
            const timeoutEnabled = typeof job.timeout_enabled === "boolean"
                ? job.timeout_enabled
                : typeof parsed.timeout_enabled === "boolean"
                    ? parsed.timeout_enabled
                    : timeoutMs != null ? Number(timeoutMs) > 0 : null;
            const timeoutLabel = timeoutEnabled === false
                ? tr("No timeout")
                : timeoutEnabled === true && Number.isFinite(Number(timeoutMs))
                    ? String(timeoutMs) + "ms"
                    : "—";
            fields.push(["Timeout policy", timeoutLabel]);
            const metadata = fields.filter(([, value]) => value != null && value !== "").map(([label, value]) => `<div class="tool-bash-field"><dt>${esc(tr(label))}</dt><dd>${esc(String(value))}</dd></div>`).join("");
            const logButton = job.id != null
                ? `<button type="button" class="tool-view-process-log" data-full-process-log-id="${esc(String(job.id))}">${esc(tr("View process log"))}</button>` : "";
            return `<div class="tool-bash-background-result${failed ? " is-error" : ""}">` +
                `<div class="tool-bash-background-heading"><span class="tool-background-badge">◷ ${esc(tr("BACKGROUND"))}</span><strong>${esc(tr(failed ? "Background task stopped" : "Background task started"))}</strong></div>` +
                `<dl class="tool-bash-fields">${metadata}</dl>` + logButton +
                `<p class="tool-bash-background-note">${esc(tr("Launch snapshot only. Check the background-process panel or process tool for live status and output."))}</p></div>${cmdBlock}`;
        }
        if (!parsed) {
            return `<span class="tool-meta">${esc(tr(args && args.background === true ? "Starting background task…" : "Waiting for Bash result…"))}</span>${cmdBlock}`;
        }
        const exit = parsed && parsed.exit_code != null ? parsed.exit_code : "?";
        const exitClass = (parsed && parsed.exit_code === 0 && !parsed.cancelled && !parsed.timed_out)
            ? "tool-result-ok" : "tool-result-error";
        const exitBadge = `<span class="${exitClass}">exit ${esc(String(exit))}</span>`;
        const flags = [];
        if (parsed && parsed.cancelled) flags.push(`<span class="tool-result-error">cancelled</span>`);
        if (parsed && parsed.timed_out) flags.push(`<span class="tool-result-error">timed out</span>`);
        if (parsed && parsed.truncated) flags.push(`<span class="tool-meta">truncated</span>`);
        if (parsed && parsed.disconnect) flags.push(`<span class="tool-meta">disconnected</span>`);
        const flagsBlock = flags.length ? ` ${flags.join(" ")}` : "";
        const logButton = parsed && parsed.process_id != null
            ? `<button type="button" class="tool-view-process-log" data-full-process-log-id="${esc(String(parsed.process_id))}">${esc(tr("View process log"))}</button>` : "";
        const errLine = (parsed && (parsed.cancelled || parsed.killed) && parsed.error)
            ? `<div class="tool-result-error">❌ ${esc(tr(parsed.error))}</div>` : "";
        let outBlock = "";
        let errBlock = "";
        let outputPreviewLimited = false;
        let errorPreviewLimited = false;
        if (parsed && parsed.stdout) {
            outputPreviewLimited = parsed.stdout.length > 3000;
            const s = formatProcessStreamText(outputPreviewLimited ? parsed.stdout.substring(0, 3000) + "\n…" : parsed.stdout);
            outBlock = `<details class="tool-result-section" open><summary>${esc(tr("Standard output"))}</summary><pre class="tool-result-code tool-process-stream" style="white-space:pre;overflow:auto;overflow-wrap:normal;word-break:normal">${esc(s)}</pre></details>`;
        }
        if (parsed && parsed.stderr) {
            errorPreviewLimited = parsed.stderr.length > 3000;
            const s = formatProcessStreamText(errorPreviewLimited ? parsed.stderr.substring(0, 3000) + "\n…" : parsed.stderr);
            errBlock = `<details class="tool-result-section" open><summary>${esc(tr("Standard error"))}</summary><pre class="tool-result-code tool-process-stream" style="white-space:pre;overflow:auto;overflow-wrap:normal;word-break:normal">${esc(s)}</pre></details>`;
        }
        const fullLogHint = outputPreviewLimited || errorPreviewLimited
            ? `<p class="tool-process-note">${esc(tr("This is a limited output preview. Open the background-process panel and select this process to load the full log."))}</p>` : "";
        return `${errLine}${exitBadge}${flagsBlock}${logButton}${cmdBlock}${fullLogHint}${outBlock}${errBlock}`;
    }

    if (toolName === "exec_module" && (args || (parsed && (parsed.ok || parsed.error)))) {
        let header = args ? `<span class="tool-result-text">${esc(args.module_name || "")}.${esc(args.method_name || "")}()</span>` : "";
        let paramsBlock = "";
        if (!omitArgs) {
            // Tool schema uses args; keep params for older payloads.
            const callArgs = args && (args.args !== undefined ? args.args : args.params);
            if (callArgs !== undefined) {
                paramsBlock = `<details class="tool-result-section" open><summary>Args</summary><pre class="tool-result-code">${esc(JSON.stringify(callArgs, null, 2))}</pre></details>`;
            }
            if (args && args.timeout != null) {
                paramsBlock += `<div class="tool-result-text">timeout: ${esc(String(args.timeout))}s</div>`;
            }
        }
        let resultBlock = "";
        let icon = '<span class="tool-result-ok">✓</span>';
        if (!parsed) {
            icon = '<span class="tool-meta">⏳ running</span>';
            resultBlock = `<div class="tool-result-text">No result yet — showing call arguments.</div>`;
        } else if (parsed.error) {
            icon = '<span class="tool-result-error">✗</span>';
            resultBlock = `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        } else if (parsed.results) {
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(JSON.stringify(parsed.results, null, 2))}</pre></details>`;
        } else if (parsed.result !== undefined) {
            const r = typeof parsed.result === "object" ? JSON.stringify(parsed.result, null, 2) : String(parsed.result);
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(r)}</pre></details>`;
        }
        return `${icon}${header}${paramsBlock}${resultBlock}`;
    }

    if (toolName === "list_mcp_tools" && (parsed || args)) {
        const header = args && args.server ? `<span class="tool-result-text">${esc(args.server)}</span>` : "";
        if (!parsed) {
            return `<span class="tool-meta">⏳ running</span>${header}<div class="tool-result-text">No result yet.</div>`;
        }
        if (parsed.error) {
            return `<span class="tool-result-ok">✓</span>${header}<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        }
        const tools = Array.isArray(parsed.tools) ? parsed.tools : [];
        const count = `<span class="tool-result-text">${tools.length} tools</span>`;
        const lines = tools.map(t => {
            const desc = t.description ? " — " + String(t.description).split("\n")[0].substring(0, 120) : "";
            return esc(t.name || "") + esc(desc);
        }).join("\n");
        const listBlock = tools.length
            ? `<details class="tool-result-section" open><summary>Tools (${tools.length})</summary><pre class="tool-result-code">${lines}</pre></details>`
            : "";
        return `<span class="tool-result-ok">✓</span>${header} ${count}${listBlock}`;
    }

    if (toolName === "call_mcp_tool" && (parsed || args)) {
        // Translate stable CDP diagnostics only at display time; keep wire/history intact.
        const localizeCdpError = text => String(text).replace(
            /^(\[error\] )?(evaluate timeout must be a finite number greater than 0 and at most 300 seconds|CDP 命令超时: ([^\n]+))$/gm,
            (match, prefix, message, method) => (prefix || "") + (method
                ? tr("CDP command timed out: {method}").replace("{method}", () => method)
                : tr("evaluate timeout must be a finite number greater than 0 and at most 300 seconds"))
        );
        let header = args ? `<span class="tool-result-text">${esc(args.server || "")}::${esc(args.tool_name || "")}</span>` : "";
        let argsBlock = "";
        if (!omitArgs && args && args.arguments && Object.keys(args.arguments).length > 0) {
            argsBlock = `<details class="tool-result-section"${!parsed ? " open" : ""}><summary>Arguments</summary><pre class="tool-result-code">${esc(JSON.stringify(args.arguments, null, 2))}</pre></details>`;
        }
        let resultBlock = "";
        let icon = '<span class="tool-result-ok">✓</span>';
        if (!parsed) {
            icon = '<span class="tool-meta">⏳ running</span>';
            resultBlock = `<div class="tool-result-text">No result yet — showing call arguments.</div>`;
        } else if (parsed.error) {
            resultBlock = `<div class="tool-result-error">❌ ${esc(localizeCdpError(String(parsed.error)))}</div>`;
        } else if (parsed.result !== undefined) {
            let display = parsed.result;
            if (display && typeof display === "object" && Array.isArray(display.content)) {
                const textParts = display.content.filter(c => c && c.type === "text" && c.text != null).map(c => c.text);
                if (textParts.length > 0) display = textParts.join("\n");
            }
            const r = localizeCdpError(typeof display === "object" ? JSON.stringify(display, null, 2) : String(display));
            const truncated = r.length > 4000 ? r.substring(0, 4000) + "\n…" : r;
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(truncated)}</pre></details>`;
        }
        const processId = parsed && parsed.result && parsed.result.process_id;
        const logButton = args && ["ssh_exec", "ssh_attach"].includes(args.tool_name) && processId != null
            ? `<button type="button" class="tool-view-process-log" data-full-process-log-id="${esc(String(processId))}">${esc(tr("View process log"))}</button>` : "";
        return `${icon}${header}${logButton}${argsBlock}${resultBlock}`;
    }


    if (toolName === "list_files") {
        if (Array.isArray(parsed)) {
            const items = parsed.map(f => `<span class="tool-file-item">${f.is_dir ? "📁" : "📄"} ${esc(f.name)}</span>`);
            return `<div class="tool-result-filelist">${items.join("")}</div>`;
        }
        if (parsed && Array.isArray(parsed.entries)) {
            const items = parsed.entries.map(f => `<span class="tool-file-item">${f.is_dir ? "📁" : "📄"} ${esc(f.name)}</span>`);
            const cap = parsed.truncated
                ? `<span class="tool-meta">showing ${parsed.shown || parsed.entries.length} of ${parsed.total || "?"}</span>`
                : "";
            return `${cap}<div class="tool-result-filelist">${items.join("")}</div>`;
        }
    }

    if (toolName === "read_file") {
        if (parsed && parsed.content) {
            // Legacy JSON format
            const header = parsed.path ? `<span class="tool-result-text">${esc(parsed.path)}${parsed.total_lines ? " (" + parsed.total_lines + " lines)" : ""}</span>` : "";
            return `${header}<pre class="tool-result-code">${esc(parsed.content)}</pre>`;
        }
        // Plain text format: first line is header "--- path | lines ---"
        const lines = content.split("\n");
        let header = "";
        let body = content;
        if (lines[0] && lines[0].startsWith("---")) {
            const m = lines[0].match(/^--- (.+?) \|/);
            header = m ? `<span class="tool-result-text">${esc(m[1])}</span>` : "";
            body = lines.slice(1).join("\n");
        }
        return `${header}<pre class="tool-result-code">${esc(body)}</pre>`;
    }

    if (toolName === "grep") {
        // Header: show request parameters
        let header = "";
        if (args) {
            const parts = [];
            if (args.pattern) parts.push(`pattern: "${esc(args.pattern)}"`);
            if (args.path) parts.push(`path: ${esc(args.path)}`);
            if (args.plain === false) parts.push("plain: false (pattern)");
            else parts.push("plain: true (literal)");
            if (args.offset) parts.push(`offset: ${args.offset}`);
            if (args.limit) parts.push(`limit: ${args.limit}`);
            if (parts.length) header = `<div class="tool-result-meta">${parts.join(" · ")}</div>`;
        }
        if (Array.isArray(parsed)) {
            // Legacy JSON format
            if (!parsed.length) return `${header}<span class="tool-result-text">No matches</span>`;
            const lines = parsed.map(r => `${esc(r.file)}:${r.line}\t${esc(r.text)}`).join("\n");
            return `${header}<pre class="tool-result-code">${lines}</pre>`;
        }
        // Plain text format
        return `${header}<pre class="tool-result-code">${esc(content)}</pre>`;
    }

    if (toolName === "http_request" && parsed) {
        let urlInfo = args ? `<span class="tool-result-text">${esc((args.method || "GET").toUpperCase())} ${esc(args.url || "")}</span>` : "";
        const transportBits = [];
        if (parsed.transport) transportBits.push(parsed.transport);
        if (parsed.fingerprint) transportBits.push(`fp=${parsed.fingerprint}`);
        const transportInfo = transportBits.length ? meta(transportBits.join(" ")) : "";
        if (parsed.error) return `${urlInfo}${transportInfo}<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        const status = parsed.status ? `<span class="tool-http-status">${parsed.status}</span> ` : "";
        if (parsed.type === "path") {
            const savePath = parsed.body_path || parsed.path || "";
            const saveSize = parsed.body_size != null ? parsed.body_size : parsed.size;
            const sizeStr = saveSize != null ? ` (${saveSize} bytes)` : "";
            return `${status}${urlInfo}${transportInfo}<span class="tool-result-text">Response saved to ${esc(savePath)}${sizeStr}</span>`;
        }
        const body = parsed.body || parsed.content || JSON.stringify(parsed);
        return `${status}${urlInfo}${transportInfo}<pre class="tool-result-code">${esc(typeof body === "string" ? body : JSON.stringify(body, null, 2))}</pre>`;
    }

    if (toolName === "get_logs" || toolName === "get_console_logs" || toolName === "reload_lua") {
        let logs = parsed;
        if (parsed && parsed.logs) logs = parsed.logs;
        if (!Array.isArray(logs)) {
            try { logs = JSON.parse(content); } catch(e) { logs = null; }
        }
        if (Array.isArray(logs) && logs.length > 0) {
            const rows = logs.map(l => {
                if (typeof l === "string") {
                    const m = l.match(/^\[(\w+)\]\s*(.*)/);
                    const lvl = m ? m[1].toLowerCase() : "info";
                    const cls = lvl === "error" ? "log-error" : lvl === "warn" ? "log-warn" : "log-info";
                    return `<div class="log-row ${cls}"><span class="log-level">${esc(lvl)}</span><span class="log-msg">${esc(m ? m[2] : l)}</span></div>`;
                }
                const lvl = (l.level || l.type || "info").toLowerCase();
                const cls = lvl === "error" ? "log-error" : lvl === "warn" ? "log-warn" : "log-info";
                const time = l.time || l.timestamp || "";
                const msg = l.msg || l.message || l.text || JSON.stringify(l);
                return `<div class="log-row ${cls}"><span class="log-time">${esc(time)}</span><span class="log-level">${esc(lvl)}</span><span class="log-msg">${esc(msg)}</span></div>`;
            }).join("");
            return `<div class="log-viewer">${rows}</div>`;
        }
        if (Array.isArray(logs) && logs.length === 0) return `<span class="tool-result-text">No logs</span>`;
        if (parsed && parsed.message) return `<span class="tool-result-text">${esc(parsed.message)}</span>`;
        return `<span class="tool-result-text">No logs</span>`;
    }

    if (toolName === "get_lua_api_docs" && parsed) {
        if (parsed.documentation) {
            return `<span class="tool-result-text">${esc(parsed.module || "")}</span><pre class="tool-result-code">${esc(parsed.documentation)}</pre>`;
        }
        if (parsed.members) {
            const rows = parsed.members.map(m => `${esc(m.name)} (${esc(m.type)})`).join("\n");
            return `<span class="tool-result-text">${esc(parsed.module || "")}</span><pre class="tool-result-code">${rows}</pre>`;
        }
    }

    if (toolName === "exec_js") {
        let codeBlock = "";
        if (args && args.code) {
            codeBlock = `<details class="tool-result-section" open><summary>Code</summary><pre class="tool-result-code">${esc(args.code)}</pre></details>`;
        }
        let resultBlock = "";
        if (parsed && parsed.error) {
            resultBlock = `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        } else if (parsed && parsed.result !== undefined) {
            resultBlock = `<details class="tool-result-section" open><summary>Result</summary><pre class="tool-result-code">${esc(String(parsed.result))}</pre></details>`;
        }
        return `${codeBlock}${resultBlock}`;
    }

    if (parsed && parsed.ok && ["toggle_preview","toggle_cron","reload_ui","notify_workspace_agent","delete_file","open_page","place_widget","close_placement","lock_layout","unlock_layout"].includes(toolName)) {
        let detail = "";
        if (parsed.view) detail = parsed.view;
        if (parsed.reloaded) detail = parsed.reloaded.join(", ");
        return `<span class="tool-result-ok">✓</span>${detail ? ` <span class="tool-result-text">${esc(detail)}</span>` : ""}`;
    }

    if (toolName === "provider" && parsed && !parsed.error) {
        const providerLine = function (p) {
            const bits = [];
            if (p.id) bits.push("id=" + String(p.id).substring(0, 12));
            if (p.type) bits.push(p.type);
            if (Array.isArray(p.modalities) && p.modalities.length) bits.push(p.modalities.join("/"));
            if (p.model_slots) {
                const slots = [];
                if (p.model_slots.text) slots.push("text=" + p.model_slots.text);
                if (p.model_slots.image) slots.push("image=" + p.model_slots.image);
                if (p.model_slots.video) slots.push("video=" + p.model_slots.video);
                if (slots.length) bits.push(slots.join(" "));
            } else if (p.models) {
                const slots = [];
                if (p.models.text) slots.push("text=" + p.models.text);
                if (p.models.image) slots.push("image=" + p.models.image);
                if (p.models.video) slots.push("video=" + p.models.video);
                if (slots.length) bits.push(slots.join(" "));
            }
            return String(p.name || "?") + (bits.length ? " | " + bits.join(" · ") : "");
        };
        if (Array.isArray(parsed.providers)) {
            const rows = parsed.providers.slice(0, 20).map(function (p) {
                return esc(providerLine(p));
            }).join("\n");
            const more = parsed.providers.length > 20 ? `\n… (+${parsed.providers.length - 20} more)` : "";
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${parsed.providers.length} providers${parsed.scope ? " (" + esc(parsed.scope) + ")" : ""}</span>`;
            return rows ? `${header}<pre class="tool-result-code">${rows}${more}</pre>` : header;
        }
        if (parsed.provider) {
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(parsed.action || "provider")}${parsed.scope ? " (" + esc(parsed.scope) + ")" : ""}</span>`;
            return `${header}<pre class="tool-result-code">${esc(providerLine(parsed.provider))}</pre>`;
        }
        if (parsed.ok) {
            const detail = parsed.count != null ? String(parsed.count) + " providers" : "ok";
            return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(detail)}</span>`;
        }
    }

    if (toolName === "widget" && parsed && !parsed.error) {
        if (Array.isArray(parsed.widgets)) {
            const rows = parsed.widgets.slice(0, 30).map(function (w) {
                const bits = [];
                if (w.mounted) bits.push("mounted");
                if (w.placed) bits.push("placed");
                if (w.updated_at) bits.push(String(w.updated_at));
                return esc(String(w.id || w.widget_id || "?") + (bits.length ? " | " + bits.join(" · ") : ""));
            }).join("\n");
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${parsed.widgets.length} widgets</span>`;
            return rows ? `${header}<pre class="tool-result-code">${rows}</pre>` : header;
        }
        if (parsed.ok || parsed.id || parsed.widget_id) {
            const id = parsed.id || parsed.widget_id || (args && args.id) || "";
            const detail = id ? String(id) : "ok";
            let html = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(detail)}</span>`;
            // Persistent single-widget results (save/get/restore) get an inline
            // "Open widget" button; the caller wires the click to its own UI
            // (admin: widget view dialog, agent: workspace canvas pin).
            const action = args && String(args.action || "");
            const slug = parsed.source_slug || (args && (args.source_slug || args.slug)) || "";
            if (id && slug && action !== "delete") {
                const label = (parsed.strip && parsed.strip.label) || (args && args.title) || id;
                const btnText = window.LuanI18n ? window.LuanI18n.t("Open widget") : "Open widget";
                html += ` <button type="button" class="tool-widget-open" data-widget-slug="${esc(slug)}" data-widget-id="${esc(id)}" data-widget-label="${esc(label)}">${esc(btnText)}</button>`;
            }
            return html;
        }
    }

    // memory results
    if (toolName === "memory") {
        const action = args && String(args.action || "");
        if (action === "list" || action === "search") {
            const items = (parsed && Array.isArray(parsed.items)) ? parsed.items : [];
            const total = parsed && parsed.total != null ? parsed.total : items.length;
            const rows = items.slice(0, 30).map(function (it) {
                const badges = [];
                if (it.category) badges.push(it.category);
                if (it.key) badges.push("key=" + it.key);
                if (it.importance != null) badges.push("i=" + it.importance);
                const head = badges.length ? "[" + badges.join("][") + "] " : "";
                const body = String(it.content || "").replace(/\s+/g, " ");
                const preview = body.length > 120 ? body.slice(0, 120) + "…" : body;
                return esc(head + preview);
            }).join("\n");
            const more = items.length > 30 ? `\n… (+${items.length - 30} more on this page)` : "";
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${items.length}/${total} entries</span>`;
            if (!items.length) return header + ` <span class="tool-result-text">(empty)</span>`;
            return `${header}<pre class="tool-result-code">${rows}${more}</pre>`;
        }
        if (action === "get" && parsed && !parsed.error) {
            const it = parsed.item || parsed;
            if (it && (it.content != null || it.id || it.key)) {
                const meta = [];
                if (it.id) meta.push("id=" + it.id);
                if (it.key) meta.push("key=" + it.key);
                if (it.category) meta.push(it.category);
                if (it.importance != null) meta.push("i=" + it.importance);
                const body = String(it.content || "");
                const shown = body.length > 2000 ? body.slice(0, 2000) + "\n…" : body;
                return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(meta.join(" · "))}</span><pre class="tool-result-code">${esc(shown)}</pre>`;
            }
        }
        if (parsed && parsed.ok && ["add", "update", "delete"].includes(action)) {
            const bits = [];
            if (action === "add") bits.push("added");
            else if (action === "update") bits.push("updated");
            else bits.push("deleted");
            const id = parsed.id || (args && (args.key || args.id)) || "";
            if (id) bits.push(String(id));
            if (args && args.key && String(args.key) !== String(id)) bits.push("key=" + args.key);
            if (args && args.content) {
                const prev = String(args.content).replace(/\s+/g, " ");
                bits.push(prev.length > 80 ? prev.slice(0, 80) + "…" : prev);
            }
            return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(bits.join(" · "))}</span>`;
        }
    }

    // todo results
    if (toolName === "todo") {
        const action = args && String(args.action || "");
        if (action === "list") {
            const items = (parsed && Array.isArray(parsed.items)) ? parsed.items : [];
            const active = items.filter(function (it) { return it.status === "in_progress"; }).length;
            const rows = items.map(function (it) {
                const st = it.status || "pending";
                const title = String(it.title || "").replace(/\s+/g, " ");
                const det = it.details ? " — " + String(it.details).replace(/\s+/g, " ").slice(0, 80) : "";
                return `[${st}] ${it.id || "?"} | ${title}${det}`;
            }).join("\n");
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${items.length} items${active ? " · " + active + " in_progress" : ""}</span>`;
            if (!items.length) return header + ` <span class="tool-result-text">(empty)</span>`;
            return `${header}<pre class="tool-result-code">${esc(rows)}</pre>`;
        }
        if (parsed && parsed.ok && ["add", "update", "remove"].includes(action)) {
            const bits = [];
            if (action === "add") bits.push("added");
            else if (action === "update") bits.push(parsed.next ? "done→next" : "updated");
            else bits.push("removed");
            const id = parsed.id || (args && args.id) || "";
            if (id) bits.push("id=" + id);
            if (args && args.title) bits.push(String(args.title).replace(/\s+/g, " ").slice(0, 48));
            if (args && args.status) bits.push(String(args.status));
            if (parsed.next && parsed.next.id) {
                let n = "next " + parsed.next.id;
                if (parsed.next.title) n += " (" + String(parsed.next.title).replace(/\s+/g, " ").slice(0, 40) + ")";
                bits.push(n);
            }
            return `<span class="tool-result-ok">✓</span>${bits.length ? `<span class="tool-result-text">${esc(bits.join(" · "))}</span>` : ""}`;
        }
    }

    // fork — main-thread collaboration tool
    if (toolName === "fork") {
        const action = args && String(args.action || "");
        let argsBlock = "";
        if (!omitArgs && args && typeof args === "object") {
            const rows = [];
            if (action === "list" && args.include_hidden === true) rows.push(["include_hidden", "true"]);
            if (action === "create" || action === "dispatch") {
                if (args.title) rows.push(["title", String(args.title)]);
                if (args.keep_history === true) rows.push(["keep_history", "true"]);
            }
            if (args.thread_id) rows.push(["thread_id", String(args.thread_id)]);
            if (action === "dispatch" && args.prompt) {
                const p = String(args.prompt);
                rows.push(["prompt", p.length > 2000 ? p.slice(0, 2000) + "…" : p]);
            }
            if (rows.length) {
                const fields = rows.map(function (r) {
                    return `<div class="tool-ui-field"><span class="tool-ui-field-k">${esc(r[0])}</span><span class="tool-ui-field-v">${esc(r[1])}</span></div>`;
                }).join("");
                argsBlock = `<details class="tool-result-section" open><summary>Args</summary><div class="tool-ui-fields">${fields}</div></details>`;
            }
        }

        if (!parsed) return `<span class="tool-meta">⏳ running</span>${argsBlock}<div class="tool-result-text">No result yet — showing call arguments.</div>`;
        if (parsed.error) return `${argsBlock}<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;

        if (action === "list") {
            const items = Array.isArray(parsed.threads) ? parsed.threads : [];
            const caps = [];
            if (parsed.ephemeral_count != null) caps.push(`ephemeral ${parsed.ephemeral_count}/${parsed.max_ephemeral != null ? parsed.max_ephemeral : "?"}`);
            if (parsed.running_count != null) caps.push(`running ${parsed.running_count}/${parsed.max_running != null ? parsed.max_running : "?"}`);
            const header = `<span class="tool-result-ok">✓</span><span class="tool-result-text">${items.length} forks${caps.length ? " · " + caps.join(" · ") : ""}</span>`;
            if (!items.length) return `${header}${argsBlock} <span class="tool-result-text">(none)</span>`;
            const rows = items.map(function (t) {
                const badges = [];
                if (t.running) badges.push("running");
                if (t.ephemeral) badges.push("ephemeral");
                if (t.ui_hidden) badges.push("hidden");
                if (t.archived) badges.push("archived");
                const head = badges.length ? "[" + badges.join("][") + "] " : "";
                const title = String(t.title || t.id || "").replace(/\s+/g, " ");
                const extra = t.parent_thread_id ? " ← " + t.parent_thread_id : "";
                return esc(head + (t.id || "?") + " | " + title + extra);
            }).join("\n");
            return `${header}${argsBlock}<pre class="tool-result-code">${rows}</pre>`;
        }

        if (action === "create") {
            const bits = ["created"];
            if (parsed.thread_id) bits.push(String(parsed.thread_id));
            if (parsed.ephemeral) bits.push("ephemeral");
            if (parsed.keep_history) bits.push("keep_history");
            if (parsed.copied != null) bits.push("copied=" + parsed.copied);
            if (parsed.note) bits.push(String(parsed.note));
            return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(bits.join(" · "))}</span>${argsBlock}`;
        }

        if (action === "dispatch") {
            const bits = [];
            if (parsed.completed) bits.push("completed");
            else if (parsed.running) bits.push("running");
            else bits.push("dispatched");
            if (parsed.thread_id) bits.push(String(parsed.thread_id));
            if (parsed.created) bits.push("created");
            if (parsed.ephemeral) bits.push("ephemeral");
            if (parsed.keep_history) bits.push("keep_history");
            if (parsed.copied != null) bits.push("copied=" + parsed.copied);
            if (parsed.note) bits.push(String(parsed.note));
            return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(bits.join(" · "))}</span>${argsBlock}`;
        }

        if (action === "result") {
            const bits = [];
            if (parsed.pending) bits.push("pending");
            else if (parsed.incomplete) bits.push("incomplete");
            else if (parsed.empty) bits.push("empty");
            else bits.push("done");
            if (parsed.thread_id) bits.push(String(parsed.thread_id));
            if (parsed.ephemeral) bits.push("ephemeral");
            const icon = parsed.pending ? `<span class="tool-meta">⏳</span>` : (parsed.incomplete ? `<span class="tool-result-error">⚠</span>` : `<span class="tool-result-ok">✓</span>`);
            let body = `${icon}<span class="tool-result-text">${esc(bits.join(" · "))}</span>${argsBlock}`;
            if (parsed.hint) body += `<div class="tool-meta">${esc(String(parsed.hint))}</div>`;
            const text = parsed.content != null ? String(parsed.content) : (parsed.partial_content != null ? String(parsed.partial_content) : "");
            if (text) {
                const shown = text.length > 8000 ? text.slice(0, 8000) + "\n…" : text;
                const label = parsed.partial_content && !parsed.content ? "Partial" : "Content";
                body += `<details class="tool-result-section" open><summary>${label}</summary><pre class="tool-result-code">${esc(shown)}</pre></details>`;
            }
            return body;
        }

        if (action === "delete") {
            const bits = ["deleted"];
            if (parsed.thread_id) bits.push(String(parsed.thread_id));
            if (parsed.was_running) bits.push("was_running");
            if (parsed.ephemeral) bits.push("ephemeral");
            return `<span class="tool-result-ok">✓</span><span class="tool-result-text">${esc(bits.join(" · "))}</span>${argsBlock}`;
        }
    }

    // im_send_* results
    if (toolName && toolName.startsWith("im_send_") && parsed) {
        if (parsed.error && !parsed.ok) {
            return `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        }
        const icon = parsed.ok ? '<span class="tool-result-ok">✓</span>' : '<span class="tool-result-error">✗</span>';
        const bits = [];
        if (parsed.skipped) bits.push(parsed.duplicate ? "duplicate" : "skipped");
        if (parsed.capped) bits.push("cap reached");
        if (parsed.delivered_n != null) bits.push("sent " + parsed.delivered_n + "/" + (parsed.max || "∞"));
        if (parsed.note) bits.push(String(parsed.note).substring(0, 80));
        let detail = bits.length ? `<span class="tool-result-text">${esc(bits.join(" · "))}</span>` : "";
        // Show what was sent
        let contentBlock = "";
        if (toolName === "im_send_text" && args && args.text) {
            const t = args.text.length > 500 ? args.text.substring(0, 500) + "…" : args.text;
            contentBlock = `<details class="tool-result-section" open><summary>Message</summary><pre class="tool-result-code">${esc(t)}</pre></details>`;
        } else if (toolName === "im_send_image") {
            const src = (args && args.path) || (args && args.url) || "";
            if (src) contentBlock = `<div class="tool-result-meta">📷 ${esc(src)}</div>`;
            if (args && args.caption) contentBlock += `<div class="tool-result-meta">Caption: ${esc(args.caption.substring(0, 200))}</div>`;
        } else if (toolName === "im_send_file") {
            const fname = (args && args.file_name) || (args && args.path) || "";
            if (fname) contentBlock = `<div class="tool-result-meta">📎 ${esc(fname)}</div>`;
        } else if (toolName === "im_send_voice") {
            const src = (args && args.path) || "";
            if (src) contentBlock = `<div class="tool-result-meta">🎤 ${esc(src)}</div>`;
            if (args && args.playtime_ms) contentBlock += `<div class="tool-result-meta">Duration: ${Math.round(args.playtime_ms / 1000)}s</div>`;
        } else if (toolName === "im_send_video") {
            const src = (args && args.path) || (args && args.url) || "";
            if (src) contentBlock = `<div class="tool-result-meta">🎬 ${esc(src)}</div>`;
            if (args && args.caption) contentBlock += `<div class="tool-result-meta">Caption: ${esc(args.caption.substring(0, 200))}</div>`;
        } else if (toolName === "im_send_typing") {
            const active = args && args.active === false ? "cancelled" : "active";
            contentBlock = `<div class="tool-result-meta">⌨️ typing ${esc(active)}</div>`;
        }
        return `${icon}${detail}${contentBlock}`;
    }

    // luan_generate_image / luan_generate_video results (legacy generate_* names kept for history rendering)
    if (["generate_image", "generate_video", "luan_generate_image", "luan_generate_video"].includes(toolName) && parsed) {
        if (parsed.error) {
            return `<div class="tool-result-error">❌ ${esc(parsed.error)}</div>`;
        }
        const icon = parsed.ok ? '<span class="tool-result-ok">✓</span>' : '<span class="tool-result-error">✗</span>';
        const bits = [];
        if (parsed.provider) bits.push(parsed.provider);
        if (parsed.model) bits.push(parsed.model);
        if (parsed.task_status) bits.push(parsed.task_status);
        if (parsed.timed_out) bits.push("timed out");
        let header = `${icon}${bits.length ? `<span class="tool-result-text">${esc(bits.join(" · "))}</span>` : ""}`;
        // Prompt
        if (args && args.prompt) {
            const p = args.prompt.length > 200 ? args.prompt.substring(0, 200) + "…" : args.prompt;
            header += `<div class="tool-result-meta">Prompt: ${esc(p)}</div>`;
        }
        let mediaBlock = "";
        if (toolName === "generate_image" || toolName === "luan_generate_image") {
            const urls = parsed.urls || [];
            const paths = parsed.paths || [];
            if (urls.length) {
                const imgs = urls.map(function(u) {
                    return `<div class="tool-gen-media"><img src="${esc(u)}" alt="generated" style="max-width:240px;max-height:240px;border-radius:6px;margin:4px 0;" loading="lazy"/><div class="tool-result-meta">${esc(u)}</div></div>`;
                }).join("");
                mediaBlock = `<div class="tool-gen-gallery">${imgs}</div>`;
            }
            if (paths.length) {
                mediaBlock += `<div class="tool-result-meta">Paths: ${esc(paths.join(", "))}</div>`;
            }
        } else {
            // luan_generate_video
            const videoUrls = parsed.video_urls || [];
            const videoPaths = parsed.video_paths || [];
            const coverUrls = parsed.cover_urls || [];
            if (videoUrls.length) {
                const vids = videoUrls.map(function(u) {
                    return `<div class="tool-gen-media"><video src="${esc(u)}" controls style="max-width:320px;max-height:240px;border-radius:6px;margin:4px 0;"></video><div class="tool-result-meta">${esc(u)}</div></div>`;
                }).join("");
                mediaBlock = `<div class="tool-gen-gallery">${vids}</div>`;
            }
            if (coverUrls.length) {
                const covers = coverUrls.map(function(u) {
                    return `<img src="${esc(u)}" alt="cover" style="max-width:120px;max-height:120px;border-radius:4px;margin:2px;" loading="lazy"/>`;
                }).join("");
                mediaBlock += `<div class="tool-result-meta">Covers: ${covers}</div>`;
            }
            if (videoPaths.length) {
                mediaBlock += `<div class="tool-result-meta">Paths: ${esc(videoPaths.join(", "))}</div>`;
            }
        }
        return `${header}${mediaBlock}`;
    }

    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        const s = JSON.stringify(parsed, null, 2);
        return `<pre class="tool-result-code">${esc(s)}</pre>`;
    }

    if (content != null && content.length > 300) {
        return `<pre class="tool-result-code">${esc(content)}</pre>`;
    }

    return `<span class="tool-result-text">${esc(content || "")}</span>`;
}

/* ── Chat UI Schema (normalize + renderNode) ───────────────────────────── */

/** Known layout / display / interactive component types (tree body). */
var CHAT_UI_COMPONENT_TYPES = {
    vbox: 1, hbox: 1, grid: 1, scroll: 1, popup: 1, divider: 1, spacer: 1,
    label: 1, text: 1, markdown: 1, badge: 1, code: 1, icon: 1,
    image: 1, video: 1, progress: 1, kv: 1, list: 1, table: 1, tabs: 1,
    button: 1, button_group: 1, link: 1, webview: 1, chart: 1,
    textfield: 1, textarea: 1, select: 1, checkbox: 1, date: 1
};
var CHAT_UI_CHART_KINDS = {
    bar: 1, line: 1, area: 1, pie: 1, donut: 1,
    // financial
    candlestick: 1, ohlc: 1, volume: 1
};
var CHAT_UI_CHART_MAX_POINTS = 120;
var CHAT_UI_CHART_MAX_SERIES = 8;
var CHAT_UI_CHART_PALETTE = [
    "#89b4fa", "#a6e3a1", "#f9e2af", "#f38ba8",
    "#cba6f7", "#94e2d5", "#fab387", "#74c7ec"
];
/** Up / down colors for candlestick & volume (override via node.upColor / downColor). */
var CHAT_UI_CHART_UP = "#26a69a";
var CHAT_UI_CHART_DOWN = "#ef5350";

var CHAT_UI_MAX_DEPTH = 8;
var CHAT_UI_MAX_NODES = 80;
var CHAT_UI_MAX_CHILDREN = 30;
/** Max items kept in list/table data (UI rows are a fixed pool, not 1:1 with data). */
var CHAT_UI_MAX_LIST_DATA = 2000;
/** Fixed DOM row pool for virtual list (UI nodes stay ~constant). */
var CHAT_UI_LIST_VIEWPORT_ROWS = 12;
/** Default row height px for virtual spacer math (overridable via node.rowHeight). */
var CHAT_UI_LIST_ROW_HEIGHT = 32;
/** Backward-compatible alias: viewport-sized render cap when not virtualizing. */
var CHAT_UI_MAX_LIST_ITEMS = CHAT_UI_LIST_VIEWPORT_ROWS;
var CHAT_UI_MAX_TABLE_COLS = 12;
var CHAT_UI_MAX_ID_LEN = 128;
var CHAT_UI_MAX_DATA_IMAGE = 65536; // 64KB

var CHAT_UI_TEXTFIELD_INPUTS = {
    text: 1, number: 1, password: 1, email: 1, search: 1, tel: 1, url: 1,
    date: 1, time: 1, "datetime-local": 1
};
var CHAT_UI_DATE_INPUTS = { date: 1, time: 1, "datetime-local": 1 };

function isComponentType(type) {
    return !!type && !!CHAT_UI_COMPONENT_TYPES[String(type)];
}

function hasV1Fields(ui) {
    if (!ui || typeof ui !== "object") return false;
    return ui.icon != null || ui.label != null || ui.path != null || ui.subtitle != null
        || ui.meta != null || ui.badge != null || ui.title != null
        || ui.text != null || ui.code != null
        || (Array.isArray(ui.fields) && ui.fields.length > 0);
}

/** Strip fields from a flat/v1-ish object (icon/label/path/meta aliases). */
function pickStripFields(ui) {
    if (!ui || typeof ui !== "object") return null;
    var strip = null;
    function set(k, v) {
        if (v == null || v === "") return;
        if (!strip) strip = {};
        strip[k] = v;
    }
    set("icon", ui.icon);
    set("label", ui.label);
    if (ui.path != null) set("path", ui.path);
    else set("path", ui.subtitle);
    if (ui.meta != null) set("meta", ui.meta);
    else set("meta", ui.badge);
    return strip;
}

function nonEmptyId(id) {
    if (typeof id !== "string") return null;
    var s = id.trim();
    if (!s) return null;
    if (s.length > CHAT_UI_MAX_ID_LEN) s = s.slice(0, CHAT_UI_MAX_ID_LEN);
    return s;
}

/**
 * Normalize ui schema. Detection ignores any ui.version field — tree vs flat is structural only.
 * Tree: body.type or root type is a known component. Flat: legacy strip fields on root.
 * opts.messageId — when tree id missing, client may use "auto:"+messageId for display
 *   (server persist path rewrites history; do not invent random ids on every render).
 */
function normalizeUi(ui, opts) {
    if (!ui || typeof ui !== "object" || Array.isArray(ui)) return null;
    opts = opts || {};

    var isTree = isComponentType(ui.type)
        || (ui.body && typeof ui.body === "object" && !Array.isArray(ui.body) && isComponentType(ui.body.type));

    if (isTree) {
        var body = null;
        if (ui.body && typeof ui.body === "object" && !Array.isArray(ui.body)) {
            body = ui.body;
        } else if (isComponentType(ui.type)) {
            // Bare tree on ui root: copy node fields only (drop envelope keys).
            body = {};
            for (var bk in ui) {
                if (!Object.prototype.hasOwnProperty.call(ui, bk)) continue;
                if (bk === "version" || bk === "id" || bk === "persistent" || bk === "flush"
                    || bk === "width" || bk === "maxWidth"
                    || bk === "strip" || bk === "sources" || bk === "body"
                    || bk === "outdated" || bk === "runtime" || bk === "ok"
                    || bk === "cell" || bk === "ui") continue;
                body[bk] = ui[bk];
            }
            if (!body.type) body = null;
        }
        var strip = null;
        if (ui.strip && typeof ui.strip === "object" && !Array.isArray(ui.strip)) {
            strip = ui.strip;
        } else if (ui.body) {
            // Nested body envelope may still carry legacy strip aliases at root.
            strip = pickStripFields(ui);
        } else {
            strip = null;
        }
        var sources = (ui.sources && typeof ui.sources === "object" && !Array.isArray(ui.sources))
            ? ui.sources
            : {};
        var id = nonEmptyId(ui.id);
        if (!id && opts.messageId != null && String(opts.messageId) !== "") {
            id = "auto:" + String(opts.messageId);
        }
        // Client never invents fresh auto ids without messageId (server rewrites on persist).
        // Envelope width/maxWidth shrink the whole card chrome (not only body node).
        var envWidth = chatUiCssSize(ui.width, { allowFull: true, allowAuto: true });
        var envMaxWidth = chatUiCssSize(ui.maxWidth, {});
        return {
            form: "tree",
            id: id,
            persistent: !!ui.persistent,
            flush: !!ui.flush,
            width: envWidth,
            maxWidth: envMaxWidth,
            strip: strip,
            sources: sources,
            body: body,
            outdated: !!ui.outdated,
            broken: !!ui.broken,
            broken_error: ui.broken_error != null ? String(ui.broken_error) : null,
            runtime: ui.runtime || null
        };
    }

    if (hasV1Fields(ui)) {
        return {
            form: "flat",
            flat: ui,
            id: nonEmptyId(ui.id)
        };
    }
    return null;
}

/** Detect schema form without full normalize: "tree" | "flat" | null. */
function detectUiVersion(ui) {
    if (!ui || typeof ui !== "object" || Array.isArray(ui)) return null;
    if (isComponentType(ui.type)) return "tree";
    if (ui.body && typeof ui.body === "object" && isComponentType(ui.body.type)) return "tree";
    if (hasV1Fields(ui)) return "flat";
    return null;
}

/* ── style whitelist → class + safe inline ──────────────────────────────── */

function chatUiClampNum(n, min, max, fallback) {
    var v = Number(n);
    if (!isFinite(v)) return fallback;
    if (v < min) v = min;
    if (v > max) v = max;
    return v;
}

/**
 * Structured size → CSS length for width/height constraints.
 * number → px (0–2000); "420px" → px; "50%" → percent 1–100;
 * "full"|"fill" → 100% if allowFull; "auto" if allowed.
 * Returns null if invalid; "full"|"auto" as tokens when requested.
 */
function chatUiCssSize(val, opts) {
    opts = opts || {};
    if (val == null || val === "") return null;
    if (typeof val === "string") {
        var s = val.trim().toLowerCase();
        if (opts.allowFull && (s === "full" || s === "fill")) return opts.fullAsCss ? "100%" : "full";
        if (opts.allowAuto && s === "auto") return "auto";
        var pm = s.match(/^(\d+(?:\.\d+)?)\s*%$/);
        if (pm) {
            var pct = chatUiClampNum(pm[1], 1, 100, null);
            return pct != null ? (pct + "%") : null;
        }
        var pxm = s.match(/^(\d+(?:\.\d+)?)\s*px$/);
        if (pxm) return chatUiClampNum(pxm[1], 0, 2000, 0) + "px";
        if (isFinite(Number(s))) {
            return chatUiClampNum(s, 0, 2000, 0) + "px";
        }
        return null;
    }
    if (typeof val === "number" && isFinite(val)) {
        return chatUiClampNum(val, 0, 2000, 0) + "px";
    }
    return null;
}

/**
 * Map style token object (+ container gap) to class list and inline CSS.
 * Only structured tokens — no free-form CSS strings.
 */
function chatUiStyleToAttrs(style, extras) {
    style = style && typeof style === "object" ? style : {};
    extras = extras || {};
    var classes = [];
    var inline = [];

    var gap = extras.gap != null ? extras.gap : style.gap;
    if (gap != null) {
        var g = chatUiClampNum(gap, 0, 64, null);
        if (g != null) inline.push("gap:" + g + "px");
    }
    if (style.pad != null) {
        var p = chatUiClampNum(style.pad, 0, 48, null);
        if (p != null) inline.push("padding:" + p + "px");
    }
    if (style.padX != null || style.padY != null) {
        var px = style.padX != null ? chatUiClampNum(style.padX, 0, 48, 0) : 0;
        var py = style.padY != null ? chatUiClampNum(style.padY, 0, 48, 0) : 0;
        inline.push("padding:" + py + "px " + px + "px");
    }
    var align = style.align;
    if (align === "start" || align === "center" || align === "end" || align === "stretch") {
        classes.push("chat-ui-align-" + align);
    }
    var justify = style.justify;
    if (justify === "start" || justify === "center" || justify === "end" || justify === "between") {
        classes.push("chat-ui-justify-" + justify);
    }
    if (style.grow != null) {
        var gr = chatUiClampNum(style.grow, 0, 10, null);
        if (gr != null) {
            inline.push("flex-grow:" + gr);
            if (gr > 0) classes.push("chat-ui-grow");
        }
    }
    if (style.shrink != null) {
        var sh = chatUiClampNum(style.shrink, 0, 10, null);
        if (sh != null) inline.push("flex-shrink:" + sh);
    }
    // width/height: "full"|"fill"|"auto"|px number|"420px"|"50%" (percent 1–100)
    var widthCss = chatUiCssSize(style.width, { allowFull: true, allowAuto: true });
    if (widthCss === "full") classes.push("chat-ui-width-full");
    else if (widthCss && widthCss !== "auto") inline.push("width:" + widthCss);
    var maxWCss = chatUiCssSize(style.maxWidth, {});
    if (maxWCss) inline.push("max-width:" + maxWCss);
    var heightCss = chatUiCssSize(style.height, { allowFull: true, allowAuto: true, fullAsCss: true });
    if (heightCss) inline.push("height:" + heightCss);
    var minHCss = chatUiCssSize(style.minHeight, { allowFull: true, fullAsCss: true });
    if (minHCss) inline.push("min-height:" + minHCss);
    var maxHCss = chatUiCssSize(style.maxHeight, { allowFull: true, fullAsCss: true });
    if (maxHCss) inline.push("max-height:" + maxHCss);
    if (style.wrap) classes.push("chat-ui-wrap");
    if (style.muted) classes.push("chat-ui-muted");
    var tone = style.tone;
    if (tone === "ok" || tone === "warn" || tone === "danger" || tone === "info" || tone === "default") {
        classes.push("chat-ui-tone-" + tone);
    }
    var size = style.size;
    if (size === "sm" || size === "md" || size === "lg") {
        classes.push("chat-ui-size-" + size);
    }
    var weight = style.weight;
    if (weight === "normal" || weight === "semibold" || weight === "bold") {
        classes.push("chat-ui-weight-" + weight);
    }
    if (style.mono) classes.push("chat-ui-mono");

    return {
        className: classes.join(" "),
        styleAttr: inline.length ? inline.join(";") : ""
    };
}

function chatUiOpenTag(tag, className, styleAttr, extraAttrs) {
    var attrs = "";
    if (className) attrs += ` class="${_toolEsc(className)}"`;
    if (styleAttr) attrs += ` style="${_toolEsc(styleAttr)}"`;
    if (extraAttrs) attrs += extraAttrs;
    return "<" + tag + attrs + ">";
}

function chatUiNodeAttrs(node, baseClass, styleExtras) {
    var sa = chatUiStyleToAttrs(node && node.style, styleExtras);
    var cls = baseClass + (sa.className ? " " + sa.className : "");
    var extra = "";
    if (node && node.id != null && String(node.id) !== "") {
        extra += ` data-node-id="${_toolEsc(String(node.id))}"`;
    }
    if (node && node.ai) extra += ` data-ai="1"`;
    return { className: cls, styleAttr: sa.styleAttr, extra: extra };
}

/** Sanitize image src (relative path, https, or small data:image). */
function chatUiSafeImageSrc(src) {
    if (src == null) return null;
    var s = String(src).trim();
    if (!s) return null;
    if (/^javascript:/i.test(s) || /^file:/i.test(s) || /^vbscript:/i.test(s)) return null;
    if (/^https:\/\//i.test(s)) return s;
    if (/^data:image\/(png|jpeg|jpg|webp|gif);base64,/i.test(s)) {
        if (s.length > CHAT_UI_MAX_DATA_IMAGE + 64) return null;
        return s;
    }
    // Site-relative: static/..., /slug/..., ./..., no scheme
    if (/^[a-zA-Z0-9_./@%+-]+$/.test(s) || s.charAt(0) === "/") {
        if (s.indexOf("://") !== -1) return null;
        return s;
    }
    return null;
}

/**
 * Sanitize video src: https or site-relative path.
 * No data:/blob:/javascript:/file:/http: (large payloads + XSS surface).
 * Query strings allowed for signed CDN URLs (e.g. GLM watermark mp4).
 */
function chatUiSafeVideoSrc(src) {
    if (src == null) return null;
    var s = String(src).trim();
    if (!s || s.length > 8000) return null;
    if (/^javascript:/i.test(s) || /^file:/i.test(s) || /^vbscript:/i.test(s)
        || /^data:/i.test(s) || /^blob:/i.test(s)) return null;
    if (/^https:\/\//i.test(s)) return s;
    if (/^\/\//.test(s) || /^http:/i.test(s)) return null;
    if (s.indexOf("://") !== -1) return null;
    // Relative / absolute path; allow ?query & = for signed URLs on same-origin paths
    if (s.charAt(0) === "/") return s;
    if (/^[a-zA-Z0-9_./@%+\-?&=]+$/.test(s)) return s;
    return null;
}

/**
 * Sanitize iframe webview URL: https only, or same-origin relative path.
 * No data:/javascript:/file:/http:/protocol-relative //.
 */
function chatUiSafeWebviewSrc(src) {
    if (src == null) return null;
    var s = String(src).trim();
    if (!s || s.length > 4000) return null;
    if (/^javascript:/i.test(s) || /^file:/i.test(s) || /^vbscript:/i.test(s)
        || /^data:/i.test(s) || /^blob:/i.test(s)) return null;
    if (/^https:\/\//i.test(s)) return s;
    // Reject scheme-relative //host (would load attacker origin)
    if (/^\/\//.test(s) || s.indexOf("://") !== -1) return null;
    // Site-relative path or bare relative (no scheme)
    if (s.charAt(0) === "/") return s;
    if (/^[a-zA-Z0-9_./@%+-]+$/.test(s)) return s;
    return null;
}

function chatUiRenderChildren(children, ctx) {
    if (!Array.isArray(children) || !children.length) return "";
    var out = "";
    var n = Math.min(children.length, CHAT_UI_MAX_CHILDREN);
    var childCtx = { depth: ctx.depth + 1, count: ctx.count };
    for (var i = 0; i < n; i++) {
        out += renderNode(children[i], childCtx);
        if (childCtx.count >= CHAT_UI_MAX_NODES) break;
    }
    ctx.count = childCtx.count;
    return out;
}

/** Normalize list item → {text, meta, key} for render/patch/click payload. */
function chatUiNormalizeListItem(it) {
    if (it == null) return null;
    if (typeof it === "string" || typeof it === "number") {
        return { text: String(it), meta: "", key: "" };
    }
    if (typeof it !== "object") return null;
    var text = it.text != null ? it.text
        : (it.title != null ? it.title
            : (it.label != null ? it.label : ""));
    var meta = it.meta != null ? it.meta
        : (it.subtitle != null ? it.subtitle
            : (it.badge != null ? it.badge : ""));
    var key = it.key != null ? it.key
        : (it.id != null ? it.id : "");
    return {
        text: text != null ? String(text) : "",
        meta: meta != null && meta !== "" ? String(meta) : "",
        key: key != null && key !== "" ? String(key) : ""
    };
}

/** Cap list/table data arrays (data layer; UI row pool is separate). */
function chatUiCapListData(items) {
    if (!Array.isArray(items)) return [];
    if (items.length <= CHAT_UI_MAX_LIST_DATA) return items;
    return items.slice(0, CHAT_UI_MAX_LIST_DATA);
}

function chatUiListRowHeight(elOrNode) {
    var h = CHAT_UI_LIST_ROW_HEIGHT;
    if (elOrNode && typeof elOrNode === "object") {
        var raw = elOrNode.rowHeight != null ? elOrNode.rowHeight
            : (elOrNode.getAttribute ? elOrNode.getAttribute("data-row-height") : null);
        var n = Number(raw);
        if (isFinite(n) && n >= 20 && n <= 120) h = n;
    }
    return h;
}

/** Build one list-item element HTML. selectable → data-list-index + clickable class. */
function chatUiListItemHtml(it, index, selectable) {
    var n = chatUiNormalizeListItem(it);
    if (!n) n = { text: "", meta: "", key: "" };
    var cls = "chat-ui-list-item";
    var extra = ` data-list-index="${index}"`;
    if (selectable) {
        cls += " chat-ui-list-item--clickable";
        if (n.key) extra += ` data-list-key="${_toolEsc(n.key)}"`;
        extra += ` role="button" tabindex="0"`;
    }
    return `<div class="${cls}"${extra}>`
        + `<span class="chat-ui-list-text">${_toolEsc(n.text)}</span>`
        + (n.meta
            ? `<span class="chat-ui-list-meta">${_toolEsc(n.meta)}</span>` : "")
        + `</div>`;
}

/**
 * Bind one existing row DOM node to data[index] (UI/data separation).
 * Fixed pool reuses the same nodes; only text/meta/attrs change.
 */
function chatUiBindListRow(row, it, index, selectable) {
    if (!row) return;
    var n = chatUiNormalizeListItem(it);
    if (!n) n = { text: "", meta: "", key: "" };
    var wantClick = !!selectable;
    var hasClick = row.classList.contains("chat-ui-list-item--clickable");
    if (wantClick !== hasClick) {
        if (wantClick) {
            row.classList.add("chat-ui-list-item--clickable");
            row.setAttribute("role", "button");
            row.setAttribute("tabindex", "0");
        } else {
            row.classList.remove("chat-ui-list-item--clickable");
            row.removeAttribute("role");
            row.removeAttribute("tabindex");
            row.removeAttribute("data-list-key");
        }
    }
    row.setAttribute("data-list-index", String(index));
    if (wantClick && n.key) row.setAttribute("data-list-key", n.key);
    else row.removeAttribute("data-list-key");

    var textEl = row.querySelector(".chat-ui-list-text");
    if (!textEl) {
        textEl = document.createElement("span");
        textEl.className = "chat-ui-list-text";
        row.insertBefore(textEl, row.firstChild);
    }
    if (textEl.textContent !== n.text) textEl.textContent = n.text;
    var metaEl = row.querySelector(".chat-ui-list-meta");
    if (n.meta) {
        if (!metaEl) {
            metaEl = document.createElement("span");
            metaEl.className = "chat-ui-list-meta";
            row.appendChild(metaEl);
        }
        if (metaEl.textContent !== n.meta) metaEl.textContent = n.meta;
    } else if (metaEl) {
        metaEl.parentNode.removeChild(metaEl);
    }
}

/**
 * Virtual list shell (stable scroll):
 *   phantom (fixed height = total * rowHeight) is the only in-flow scroll metric
 *   viewport lives INSIDE phantom (absolute + translateY) so abs rows never expand
 *   the scroller's scrollHeight (sibling absolute overflow caused wheel runaway).
 */
function chatUiEnsureListShell(el, poolSize, selectable) {
    if (!el) return null;
    el.classList.add("chat-ui-list--virtual");
    var viewport = null, phantom = null, dataScript = null;
    var ci, ch;
    for (ci = 0; ci < el.children.length; ci++) {
        ch = el.children[ci];
        if (!ch.classList) continue;
        if (ch.classList.contains("chat-ui-list-viewport")) viewport = ch;
        else if (ch.classList.contains("chat-ui-list-phantom")) phantom = ch;
        else if (ch.classList.contains("chat-ui-list-data")) dataScript = ch;
    }
    if (phantom && !viewport) {
        for (ci = 0; ci < phantom.children.length; ci++) {
            ch = phantom.children[ci];
            if (ch.classList && ch.classList.contains("chat-ui-list-viewport")) {
                viewport = ch;
                break;
            }
        }
    }
    // Rebuild when missing parts, legacy spacers, or viewport not nested in phantom
    var needRebuild = !viewport || !phantom || el.querySelector(".chat-ui-list-spacer-top")
        || (viewport.parentNode !== phantom);
    if (needRebuild) {
        var keep = [];
        if (dataScript) keep.push(dataScript);
        while (el.firstChild) el.removeChild(el.firstChild);
        for (var ki = 0; ki < keep.length; ki++) el.appendChild(keep[ki]);
        phantom = document.createElement("div");
        phantom.className = "chat-ui-list-phantom";
        // Do not aria-hidden: viewport (interactive rows) is nested inside.
        viewport = document.createElement("div");
        viewport.className = "chat-ui-list-viewport";
        phantom.appendChild(viewport);
        el.appendChild(phantom);
    }
    // Drop leftover spacers / stray sibling viewports if any
    for (ci = el.children.length - 1; ci >= 0; ci--) {
        ch = el.children[ci];
        if (!ch.classList) continue;
        if (ch.classList.contains("chat-ui-list-spacer-top")
            || ch.classList.contains("chat-ui-list-spacer-bottom")
            || ch.classList.contains("chat-ui-list-viewport")) {
            el.removeChild(ch);
        }
    }
    while (viewport.children.length < poolSize) {
        var tmp = document.createElement("div");
        tmp.innerHTML = chatUiListItemHtml({ text: "" }, viewport.children.length, selectable);
        if (tmp.firstChild) viewport.appendChild(tmp.firstChild);
        else break;
    }
    while (viewport.children.length > poolSize) {
        viewport.removeChild(viewport.lastChild);
    }
    var rows = [];
    for (var i = 0; i < viewport.children.length; i++) rows.push(viewport.children[i]);
    return { viewport: viewport, phantom: phantom, rows: rows };
}

/** Locked row height for a list instance (never changes mid-scroll). */
function chatUiListLockedRowHeight(el) {
    if (!el) return CHAT_UI_LIST_ROW_HEIGHT;
    if (el._chatUiListRowHeightLocked && el._chatUiListRowHeight >= 16) {
        return el._chatUiListRowHeight;
    }
    var attr = Number(el.getAttribute("data-row-height"));
    if (isFinite(attr) && attr >= 20 && attr <= 120) {
        el._chatUiListRowHeight = attr;
        el._chatUiListRowHeightLocked = true;
        return attr;
    }
    var base = chatUiListRowHeight(el);
    el._chatUiListRowHeight = base;
    el._chatUiListRowHeightLocked = true;
    return base;
}

function chatUiListApplyViewportHeight(el, rh) {
    if (!el) return;
    var h = (CHAT_UI_LIST_VIEWPORT_ROWS * (rh || chatUiListLockedRowHeight(el)));
    el.style.maxHeight = h + "px";
    el.style.height = h + "px"; // fixed viewport box — avoids content-driven growth
}

/**
 * Paint viewport from data starting at startIndex.
 * Phantom height = total*rh is only written when total/rh change (stable scroll metrics).
 * Viewport uses translateY only — never mutates spacers during scroll.
 */
function chatUiPaintListViewport(el, data, startIndex, selectable) {
    if (!el) return false;
    var arr = Array.isArray(data) ? data : [];
    var pool = CHAT_UI_LIST_VIEWPORT_ROWS;
    var shell = chatUiEnsureListShell(el, pool, selectable);
    if (!shell) return false;
    var total = arr.length;
    var rh = chatUiListLockedRowHeight(el);
    if (startIndex < 0) startIndex = 0;
    var maxStart = Math.max(0, total - pool);
    if (startIndex > maxStart) startIndex = maxStart;

    var i, absIdx, row;
    for (i = 0; i < shell.rows.length; i++) {
        row = shell.rows[i];
        absIdx = startIndex + i;
        if (absIdx < total) {
            row.style.display = "";
            row.style.height = rh + "px";
            row.style.minHeight = rh + "px";
            row.style.maxHeight = rh + "px";
            row.style.boxSizing = "border-box";
            row.style.overflow = "hidden";
            chatUiBindListRow(row, arr[absIdx], absIdx, selectable);
        } else {
            row.style.display = "none";
            row.removeAttribute("data-list-index");
            row.removeAttribute("data-list-key");
        }
    }

    // Update phantom only when metrics change — critical to avoid scroll feedback loops.
    var totalPx = Math.max(total * rh, 0);
    if (shell.phantom) {
        if (shell.phantom._chatUiTotalPx !== totalPx) {
            shell.phantom.style.height = totalPx + "px";
            shell.phantom.style.minHeight = totalPx + "px";
            shell.phantom._chatUiTotalPx = totalPx;
        }
    }
    if (shell.viewport) {
        // Keep pool pinned to content coordinates for current window
        var ty = startIndex * rh;
        if (shell.viewport._chatUiTy !== ty) {
            shell.viewport.style.transform = "translateY(" + ty + "px)";
            shell.viewport._chatUiTy = ty;
        }
    }
    el.setAttribute("data-list-start", String(startIndex));
    el.setAttribute("data-list-total", String(total));
    el.setAttribute("data-row-height", String(rh));
    el._chatUiListData = arr;
    el._chatUiListSelectable = !!selectable;
    return true;
}

function chatUiListStartFromScroll(el) {
    var rh = chatUiListLockedRowHeight(el);
    if (rh < 1) rh = CHAT_UI_LIST_ROW_HEIGHT;
    var scrollTop = el.scrollTop || 0;
    var start = Math.floor(scrollTop / rh + 1e-6);
    if (start < 0) start = 0;
    return start;
}

/** Client-only list scroll offsets (survive DOM rebuild / WS reconnect). */
var lastListScrollTops = Object.create(null);

function chatUiListScrollKey(el) {
    if (!el || !el.getAttribute) return "";
    var nodeId = el.getAttribute("data-node-id") || "";
    if (!nodeId) return "";
    var card = el.closest ? el.closest(".chat-ui-card[data-ui-id]") : null;
    var cardId = card ? (card.getAttribute("data-ui-id") || "") : "";
    if (!cardId) return "";
    return cardId + "\0" + nodeId;
}

function chatUiRememberListScroll(el) {
    var key = chatUiListScrollKey(el);
    if (!key) return;
    lastListScrollTops[key] = el.scrollTop || 0;
}

/** Restore remembered scrollTop after metrics exist; return start index. */
function chatUiRestoreListScrollOffset(el) {
    if (!el) return 0;
    var key = chatUiListScrollKey(el);
    if (!key) return 0;
    var top = lastListScrollTops[key];
    if (top == null || !(top > 0)) return 0;
    var max = Math.max(0, (el.scrollHeight || 0) - (el.clientHeight || 0));
    if (top > max) top = max;
    if (Math.abs((el.scrollTop || 0) - top) > 0.5) el.scrollTop = top;
    return chatUiListStartFromScroll(el);
}

function clearListScrollCache(cardId) {
    if (cardId == null || cardId === "") {
        lastListScrollTops = Object.create(null);
        return;
    }
    var prefix = String(cardId) + "\0";
    var k;
    for (k in lastListScrollTops) {
        if (Object.prototype.hasOwnProperty.call(lastListScrollTops, k)
            && k.indexOf(prefix) === 0) {
            delete lastListScrollTops[k];
        }
    }
}

function chatUiScheduleListPaint(el) {
    if (!el || el._chatUiListPaintScheduled) return;
    el._chatUiListPaintScheduled = true;
    var run = function () {
        el._chatUiListPaintScheduled = false;
        if (el._chatUiListPainting) return;
        if (!el.classList || !el.classList.contains("chat-ui-list--virtual")) return;
        var data = el._chatUiListData;
        if (!Array.isArray(data)) return;
        var start = chatUiListStartFromScroll(el);
        var prev = parseInt(el.getAttribute("data-list-start") || "0", 10) || 0;
        if (start === prev) return;
        el._chatUiListPainting = true;
        try {
            chatUiPaintListViewport(el, data, start, !!el._chatUiListSelectable);
        } finally {
            el._chatUiListPainting = false;
        }
    };
    if (typeof requestAnimationFrame === "function") requestAnimationFrame(run);
    else setTimeout(run, 16);
}

function chatUiOnListScroll(e) {
    var el = e && e.currentTarget;
    if (!el) return;
    chatUiRememberListScroll(el);
    chatUiScheduleListPaint(el);
}

/** Normalize wheel delta to pixels. */
function chatUiWheelDeltaY(ev, el) {
    var dy = ev.deltaY;
    if (ev.deltaMode === 1) dy *= 16; // lines
    else if (ev.deltaMode === 2) dy *= (el && el.clientHeight) || 32; // pages
    return dy;
}

/** True if el can still scroll in the sign of dy (dy<0 = up). */
function chatUiCanScrollY(el, dy) {
    if (!el) return false;
    var max = (el.scrollHeight || 0) - (el.clientHeight || 0);
    if (max <= 1) return false;
    var top = el.scrollTop || 0;
    if (dy < 0) return top > 0.5;
    if (dy > 0) return top < max - 0.5;
    return false;
}

/**
 * Preferred outer chat history scroller. Workspace canvas is a sibling of the
 * chat panel, so wheel cannot bubble there — callers must forward explicitly.
 */
function chatUiFindChatHistoryScroller() {
    var cm = typeof document !== "undefined" ? document.getElementById("chat-messages") : null;
    if (cm && (cm.scrollHeight - cm.clientHeight) > 1) return cm;
    return null;
}

/**
 * Apply wheel delta to an element; returns true if scroll position changed.
 */
function chatUiApplyWheelScroll(el, ev) {
    if (!el || !ev) return false;
    var dy = chatUiWheelDeltaY(ev, el);
    if (!dy || !chatUiCanScrollY(el, dy)) return false;
    var max = Math.max(0, (el.scrollHeight || 0) - (el.clientHeight || 0));
    var top = el.scrollTop || 0;
    var next = top + dy;
    if (next < 0) next = 0;
    if (next > max) next = max;
    if (Math.abs(next - top) < 0.5) return false;
    el.scrollTop = next;
    return true;
}

/**
 * When nested UI cannot absorb the wheel, forward to #chat-messages (canvas
 * widgets / overscroll-contain ancestors cannot rely on bubbling alone).
 */
function chatUiForwardWheelToChat(ev, fromEl) {
    var chat = chatUiFindChatHistoryScroller();
    if (!chat) return false;
    if (fromEl && chat.contains(fromEl)) return false;
    if (!chatUiApplyWheelScroll(chat, ev)) return false;
    if (ev && ev.preventDefault) ev.preventDefault();
    if (ev && ev.stopPropagation) ev.stopPropagation();
    return true;
}

/**
 * Bind wheel chain on a scroll container: scroll self when possible, else
 * forward to chat history (or let bubble if no chat scroller).
 */
function chatUiBindWheelChain(el, opts) {
    if (!el || el._chatUiWheelChainBound) return;
    el._chatUiWheelChainBound = true;
    opts = opts || {};
    el.addEventListener("wheel", function (ev) {
        var dy = chatUiWheelDeltaY(ev, el);
        if (!dy) return;
        if (chatUiCanScrollY(el, dy)) {
            if (chatUiApplyWheelScroll(el, ev)) {
                ev.preventDefault();
                if (opts.stopWhileScrolling !== false) ev.stopPropagation();
                if (typeof opts.onScroll === "function") opts.onScroll();
            }
            return;
        }
        // Cannot scroll this node — prefer chat (sibling panels / contain).
        if (chatUiForwardWheelToChat(ev, el)) return;
        // No chat target: leave default so ancestors may scroll.
    }, { passive: false });
}

/**
 * Pointer drag + wheel for virtual lists.
 * Wheel is only trapped while the list can actually scroll in that direction;
 * otherwise forward to chat history (canvas is not an ancestor of chat).
 */
function chatUiBindListDragScroll(el) {
    if (!el || el._chatUiListDragBound) return;
    el._chatUiListDragBound = true;
    var drag = null;

    function onDown(ev) {
        if (!el.classList.contains("chat-ui-list--scroll")) return;
        if (ev.pointerType === "mouse" && ev.button !== 0) return;
        // Nothing to drag-scroll when content fits.
        if ((el.scrollHeight - el.clientHeight) <= 0) return;
        drag = {
            id: ev.pointerId,
            y: ev.clientY,
            top: el.scrollTop,
            moved: false
        };
        try { el.setPointerCapture(ev.pointerId); } catch (eCap) { /* ignore */ }
        el.classList.add("chat-ui-list--dragging");
    }
    function onMove(ev) {
        if (!drag || ev.pointerId !== drag.id) return;
        var dy = ev.clientY - drag.y;
        if (!drag.moved && Math.abs(dy) < 3) return;
        drag.moved = true;
        var max = Math.max(0, el.scrollHeight - el.clientHeight);
        var next = drag.top - dy;
        if (next < 0) next = 0;
        if (next > max) next = max;
        el.scrollTop = next;
        chatUiRememberListScroll(el);
        ev.preventDefault();
    }
    function onUp(ev) {
        if (!drag || (ev && ev.pointerId !== drag.id)) return;
        if (drag.moved) {
            el._chatUiListSuppressClick = true;
            setTimeout(function () { el._chatUiListSuppressClick = false; }, 50);
        }
        drag = null;
        el.classList.remove("chat-ui-list--dragging");
    }

    // Manual wheel only when list can scroll in the wheel direction.
    function onWheel(ev) {
        // Also handle non-scroll class lists so short lists forward to chat
        // when nested under overscroll-contain / canvas siblings.
        var max = el.scrollHeight - el.clientHeight;
        var dy = chatUiWheelDeltaY(ev, el);
        if (!dy) return;
        var can = el.classList.contains("chat-ui-list--scroll") && max > 0 && chatUiCanScrollY(el, dy);
        if (can) {
            var top = el.scrollTop || 0;
            var next = top + dy;
            if (next < 0) next = 0;
            if (next > max) next = max;
            ev.preventDefault();
            ev.stopPropagation();
            if (Math.abs(next - top) >= 0.5) {
                el.scrollTop = next;
                chatUiRememberListScroll(el);
                chatUiScheduleListPaint(el);
            }
            return;
        }
        // Cannot scroll list → forward to chat (needed on workspace canvas).
        chatUiForwardWheelToChat(ev, el);
    }

    el.addEventListener("pointerdown", onDown, { passive: true });
    el.addEventListener("pointermove", onMove, { passive: false });
    el.addEventListener("pointerup", onUp, { passive: true });
    el.addEventListener("pointercancel", onUp, { passive: true });
    el.addEventListener("lostpointercapture", onUp, { passive: true });
    el.addEventListener("wheel", onWheel, { passive: false });
}

function chatUiBindListScroll(el) {
    if (!el) return;
    if (!el._chatUiListScrollBound) {
        el.addEventListener("scroll", chatUiOnListScroll, { passive: true });
        el._chatUiListScrollBound = true;
    }
    chatUiBindListDragScroll(el);
}

/**
 * After HTML mount: load data from embedded JSON script and enable virtual scroll.
 * Idempotent — safe to call on every bindContainer.
 */
function chatUiHydrateListElement(el) {
    if (!el || !el.classList || !el.classList.contains("chat-ui-list")) return false;
    var selectable = el.classList.contains("chat-ui-list--selectable")
        || !!(el.getAttribute("data-node-id"));
    var data = el._chatUiListData;
    if (!Array.isArray(data)) {
        var script = null;
        for (var i = 0; i < el.children.length; i++) {
            if (el.children[i].classList && el.children[i].classList.contains("chat-ui-list-data")) {
                script = el.children[i];
                break;
            }
        }
        if (!script) script = el.querySelector("script.chat-ui-list-data");
        if (script && script.textContent) {
            try {
                data = JSON.parse(script.textContent);
            } catch (e) { data = null; }
        }
    }
    if (!Array.isArray(data)) {
        data = [];
        var rows = el.querySelectorAll(".chat-ui-list-item");
        for (var ri = 0; ri < rows.length; ri++) {
            if (rows[ri].style.display === "none") continue;
            var te = rows[ri].querySelector(".chat-ui-list-text");
            var me = rows[ri].querySelector(".chat-ui-list-meta");
            data.push({
                text: te ? te.textContent : "",
                meta: me ? me.textContent : "",
                key: rows[ri].getAttribute("data-list-key") || ""
            });
        }
    }
    data = chatUiCapListData(data);
    el.classList.add("chat-ui-list--virtual");
    // Reset height lock when (re)hydrating so schema rowHeight can apply once
    el._chatUiListRowHeightLocked = false;
    el._chatUiListRowHeight = null;
    var rh = chatUiListLockedRowHeight(el);
    if (data.length > CHAT_UI_LIST_VIEWPORT_ROWS) {
        el.classList.add("chat-ui-list--scroll");
        chatUiListApplyViewportHeight(el, rh);
        chatUiBindListScroll(el);
    } else {
        el.classList.remove("chat-ui-list--scroll");
        el.style.maxHeight = "";
        el.style.height = "";
        el.scrollTop = 0;
        // Short lists still need wheel→chat forward (canvas is not a chat ancestor).
        chatUiBindListDragScroll(el);
    }
    // Phantom metrics first, then restore remembered offset (DOM rebuild / reconnect).
    var ok = chatUiPaintListViewport(el, data, 0, selectable);
    if (data.length > CHAT_UI_LIST_VIEWPORT_ROWS) {
        var start = chatUiRestoreListScrollOffset(el);
        if (start > 0) {
            ok = chatUiPaintListViewport(el, data, start, selectable) || ok;
        }
    }
    return ok;
}

/** Hydrate all virtual lists under a card/container. */
function chatUiHydrateLists(root) {
    if (!root || !root.querySelectorAll) return 0;
    var lists = root.querySelectorAll(".chat-ui-list");
    var n = 0;
    for (var i = 0; i < lists.length; i++) {
        if (chatUiHydrateListElement(lists[i])) n++;
    }
    return n;
}

/**
 * Set list data and (re)paint. UI uses fixed row pool; data can be much larger.
 */
function chatUiPatchListElement(el, items, selectable) {
    if (!el) return false;
    var arr = chatUiCapListData(items);
    var script = el.querySelector("script.chat-ui-list-data");
    try {
        var json = JSON.stringify(arr);
        if (json && json.length < 800000) {
            if (!script) {
                script = document.createElement("script");
                script.type = "application/json";
                script.className = "chat-ui-list-data";
                el.insertBefore(script, el.firstChild);
            }
            script.textContent = json;
        }
    } catch (eSync) { /* ignore */ }
    // New data: allow one re-lock of row height from attr
    el._chatUiListRowHeightLocked = false;
    if (el.querySelector && el.querySelector(".chat-ui-list-phantom")) {
        el.querySelector(".chat-ui-list-phantom")._chatUiTotalPx = null;
    }
    if (arr.length > CHAT_UI_LIST_VIEWPORT_ROWS) {
        el.classList.add("chat-ui-list--scroll");
        chatUiBindListScroll(el);
    } else {
        el.classList.remove("chat-ui-list--scroll");
        el.style.maxHeight = "";
        el.style.height = "";
        el.scrollTop = 0;
        chatUiBindListDragScroll(el);
    }
    // Paint metrics first, then restore scroll across remount/reconnect.
    var ok = chatUiPaintListViewport(el, arr, 0, selectable);
    if (arr.length > CHAT_UI_LIST_VIEWPORT_ROWS) {
        chatUiListApplyViewportHeight(el, el._chatUiListRowHeight);
        var start = 0;
        if (el.scrollTop > 0) {
            start = chatUiListStartFromScroll(el);
        } else {
            start = chatUiRestoreListScrollOffset(el);
        }
        if (start > 0) {
            ok = chatUiPaintListViewport(el, arr, start, selectable) || ok;
        }
        chatUiRememberListScroll(el);
    }
    return ok;
}

/** Incremental kv rows (same index-stable strategy; kv stays small). */
function chatUiPatchKvElement(el, items) {
    if (!el) return false;
    var arr = Array.isArray(items) ? items : [];
    var lim = Math.min(arr.length, 40);
    var kids = el.children;
    var i, row, it, k, v, kEl, vEl;
    for (i = 0; i < lim; i++) {
        it = arr[i];
        k = "";
        v = "";
        if (it && typeof it === "object") {
            k = it.label != null ? String(it.label) : (it.key != null ? String(it.key) : "");
            v = it.value != null ? String(it.value) : (it.text != null ? String(it.text) : "");
        }
        row = kids[i];
        if (!row || !row.classList || !row.classList.contains("chat-ui-kv-row")) {
            var wrap = document.createElement("div");
            wrap.innerHTML = `<div class="chat-ui-kv-row">`
                + `<span class="chat-ui-kv-k">${_toolEsc(k)}</span>`
                + `<span class="chat-ui-kv-v">${_toolEsc(v)}</span></div>`;
            row = wrap.firstChild;
            if (!row) continue;
            if (kids[i]) el.insertBefore(row, kids[i]);
            else el.appendChild(row);
        } else {
            kEl = row.querySelector(".chat-ui-kv-k");
            vEl = row.querySelector(".chat-ui-kv-v");
            if (kEl && kEl.textContent !== k) kEl.textContent = k;
            if (vEl && vEl.textContent !== v) vEl.textContent = v;
        }
    }
    while (el.children.length > lim) {
        el.removeChild(el.lastChild);
    }
    return true;
}

/** Normalize table column: string or {key,label|title,width?} */
function chatUiNormalizeTableCol(c, i) {
    if (c == null) return { key: String(i), label: String(i) };
    if (typeof c === "string" || typeof c === "number") {
        var s = String(c);
        return { key: s, label: s };
    }
    if (typeof c !== "object") return { key: String(i), label: String(i) };
    var key = c.key != null ? String(c.key)
        : (c.id != null ? String(c.id)
            : (c.field != null ? String(c.field) : String(i)));
    var label = c.label != null ? String(c.label)
        : (c.title != null ? String(c.title)
            : (c.text != null ? String(c.text) : key));
    return { key: key, label: label };
}

function chatUiTableCellText(row, col) {
    if (row == null) return "";
    if (typeof row === "string" || typeof row === "number") return String(row);
    if (typeof row !== "object") return "";
    var v = row[col.key];
    if (v == null && Array.isArray(row.cells)) v = row.cells[col._i];
    if (v == null && Array.isArray(row)) v = row[col._i];
    if (v != null && typeof v === "object") {
        return String(v.text != null ? v.text : (v.value != null ? v.value : ""));
    }
    return v != null ? String(v) : "";
}

/** Resolve columns array (explicit or infer from first row). */
function chatUiResolveTableCols(columns, rows) {
    var cols = Array.isArray(columns) ? columns : [];
    var arr = Array.isArray(rows) ? rows : [];
    var cLim = Math.min(cols.length, CHAT_UI_MAX_TABLE_COLS);
    var i, col, nCols, norm;
    nCols = cLim;
    if (nCols === 0 && arr[0] && typeof arr[0] === "object" && !Array.isArray(arr[0])) {
        var inferred = Object.keys(arr[0]);
        nCols = Math.min(inferred.length, CHAT_UI_MAX_TABLE_COLS);
        cols = [];
        for (i = 0; i < nCols; i++) cols.push({ key: inferred[i], label: inferred[i] });
    }
    norm = [];
    nCols = Math.min(cols.length || nCols, CHAT_UI_MAX_TABLE_COLS);
    if (nCols === 0) {
        // at least one column so spacer colspan works
        norm.push({ key: "0", label: "", _i: 0 });
        return norm;
    }
    for (i = 0; i < nCols; i++) {
        col = chatUiNormalizeTableCol(cols[i], i);
        col._i = i;
        norm.push(col);
    }
    return norm;
}

function chatUiTableRowKey(row) {
    if (row && typeof row === "object" && !Array.isArray(row)) {
        if (row.key != null) return String(row.key);
        if (row.id != null) return String(row.id);
    }
    return "";
}

/** Bind one <tr> pool node to data[index]. */
function chatUiBindTableRow(tr, row, index, cols, selectable) {
    if (!tr) return;
    var nCols = cols.length;
    var j, col, td, text, key;
    // Ensure cell count matches columns
    while (tr.children.length < nCols) {
        td = document.createElement("td");
        tr.appendChild(td);
    }
    while (tr.children.length > nCols) {
        tr.removeChild(tr.lastChild);
    }
    for (j = 0; j < nCols; j++) {
        col = cols[j];
        col._i = j;
        text = chatUiTableCellText(row, col);
        td = tr.children[j];
        if (td.textContent !== text) td.textContent = text;
    }
    tr.setAttribute("data-table-index", String(index));
    key = chatUiTableRowKey(row);
    if (selectable) {
        tr.classList.add("chat-ui-table-row--clickable");
        tr.setAttribute("role", "button");
        tr.setAttribute("tabindex", "0");
        if (key) tr.setAttribute("data-table-key", key);
        else tr.removeAttribute("data-table-key");
    } else {
        tr.classList.remove("chat-ui-table-row--clickable");
        tr.removeAttribute("role");
        tr.removeAttribute("tabindex");
        tr.removeAttribute("data-table-key");
    }
    tr.style.display = "";
    tr.style.height = "";
}

function chatUiTableRowHeight(elOrNode) {
    return chatUiListRowHeight(elOrNode);
}

/**
 * Find wrap/table/scroll/tbody parts.
 * wrap = .chat-ui-table-wrap (has data-node-id); table = table.chat-ui-table
 */
function chatUiTableParts(el) {
    if (!el) return null;
    var wrap = el;
    if (el.classList && el.classList.contains("chat-ui-table") && el.closest) {
        wrap = el.closest(".chat-ui-table-wrap") || el.parentElement || el;
    }
    var table = wrap.classList && wrap.classList.contains("chat-ui-table")
        ? wrap
        : (wrap.querySelector ? wrap.querySelector("table.chat-ui-table") : null);
    if (!table && el.tagName && el.tagName.toLowerCase() === "table") table = el;
    if (!table) return null;
    var scroll = wrap.querySelector
        ? wrap.querySelector(".chat-ui-table-scroll")
        : null;
    if (!scroll && wrap !== table) {
        // scroll may be wrap itself when classed
        if (wrap.classList && wrap.classList.contains("chat-ui-table--scroll")) scroll = wrap;
    }
    if (!scroll) scroll = wrap;
    var thead = table.tHead || table.querySelector("thead");
    var tbody = table.tBodies && table.tBodies[0]
        ? table.tBodies[0]
        : table.querySelector("tbody");
    return { wrap: wrap, table: table, scroll: scroll, thead: thead, tbody: tbody };
}

function chatUiEnsureTableShell(wrap, cols, poolSize, selectable) {
    if (!wrap) return null;
    wrap.classList.add("chat-ui-table-wrap", "chat-ui-table--virtual");
    if (selectable) wrap.classList.add("chat-ui-table--selectable");
    var parts = chatUiTableParts(wrap);
    var table = parts && parts.table;
    var scroll = parts && parts.scroll;
    var thead, tbody, i, j, tr, td, col;
    var nCols = cols.length || 1;

    if (!table) {
        // Build full structure
        while (wrap.firstChild) {
            // keep data script
            if (wrap.firstChild.classList
                && wrap.firstChild.classList.contains("chat-ui-table-data")) {
                break;
            }
            // if first is script keep it by moving later — collect scripts
            break;
        }
        // Preserve data scripts
        var keepScripts = [];
        var ch, next;
        ch = wrap.firstChild;
        while (ch) {
            next = ch.nextSibling;
            if (ch.classList && ch.classList.contains("chat-ui-table-data")) {
                keepScripts.push(ch);
            }
            ch = next;
        }
        wrap.innerHTML = "";
        for (i = 0; i < keepScripts.length; i++) wrap.appendChild(keepScripts[i]);
        scroll = document.createElement("div");
        scroll.className = "chat-ui-table-scroll";
        table = document.createElement("table");
        table.className = "chat-ui-table";
        thead = document.createElement("thead");
        tbody = document.createElement("tbody");
        table.appendChild(thead);
        table.appendChild(tbody);
        scroll.appendChild(table);
        wrap.appendChild(scroll);
    } else {
        thead = table.tHead || table.querySelector("thead");
        tbody = table.tBodies && table.tBodies[0]
            ? table.tBodies[0]
            : table.querySelector("tbody");
        if (!thead) {
            thead = document.createElement("thead");
            table.insertBefore(thead, table.firstChild);
        }
        if (!tbody) {
            tbody = document.createElement("tbody");
            table.appendChild(tbody);
        }
        if (!scroll || scroll === wrap) {
            // ensure dedicated scroll container
            if (!wrap.querySelector(".chat-ui-table-scroll")) {
                scroll = document.createElement("div");
                scroll.className = "chat-ui-table-scroll";
                wrap.insertBefore(scroll, table);
                scroll.appendChild(table);
            } else {
                scroll = wrap.querySelector(".chat-ui-table-scroll");
            }
        }
    }

    // Header
    var headRow = thead.rows[0];
    if (!headRow) {
        headRow = document.createElement("tr");
        thead.appendChild(headRow);
    }
    while (headRow.children.length < nCols) {
        headRow.appendChild(document.createElement("th"));
    }
    while (headRow.children.length > nCols) {
        headRow.removeChild(headRow.lastChild);
    }
    for (j = 0; j < nCols; j++) {
        col = cols[j] || { label: "" };
        if (headRow.children[j].textContent !== String(col.label || "")) {
            headRow.children[j].textContent = col.label || "";
        }
    }

    // Body structure: spacer-top, pool rows, spacer-bottom
    function ensureSpacer(cls) {
        var found = null;
        for (i = 0; i < tbody.children.length; i++) {
            if (tbody.children[i].classList
                && tbody.children[i].classList.contains(cls)) {
                found = tbody.children[i];
                break;
            }
        }
        if (!found) {
            found = document.createElement("tr");
            found.className = cls;
            found.setAttribute("aria-hidden", "true");
            var std = document.createElement("td");
            std.colSpan = nCols;
            std.style.padding = "0";
            std.style.border = "0";
            found.appendChild(std);
        } else {
            var std2 = found.children[0];
            if (std2) std2.colSpan = nCols;
        }
        return found;
    }
    var top = ensureSpacer("chat-ui-table-spacer-top");
    var bottom = ensureSpacer("chat-ui-table-spacer-bottom");

    // Collect existing data rows (not spacers)
    var poolRows = [];
    for (i = 0; i < tbody.children.length; i++) {
        tr = tbody.children[i];
        if (tr.classList && (tr.classList.contains("chat-ui-table-spacer-top")
            || tr.classList.contains("chat-ui-table-spacer-bottom"))) continue;
        if (tr.classList && tr.classList.contains("chat-ui-table-row")) {
            poolRows.push(tr);
        }
    }
    // Rebuild tbody order: top, pool, bottom
    while (tbody.firstChild) tbody.removeChild(tbody.firstChild);
    tbody.appendChild(top);
    while (poolRows.length < poolSize) {
        tr = document.createElement("tr");
        tr.className = "chat-ui-table-row";
        for (j = 0; j < nCols; j++) tr.appendChild(document.createElement("td"));
        poolRows.push(tr);
    }
    while (poolRows.length > poolSize) poolRows.pop();
    for (i = 0; i < poolRows.length; i++) tbody.appendChild(poolRows[i]);
    tbody.appendChild(bottom);

    return {
        wrap: wrap,
        table: table,
        scroll: scroll,
        thead: thead,
        tbody: tbody,
        top: top,
        bottom: bottom,
        rows: poolRows,
        nCols: nCols
    };
}

function chatUiPaintTableViewport(wrap, rows, columns, startIndex, selectable) {
    if (!wrap) return false;
    var arr = Array.isArray(rows) ? rows : [];
    var cols = chatUiResolveTableCols(columns, arr);
    var pool = CHAT_UI_LIST_VIEWPORT_ROWS;
    var shell = chatUiEnsureTableShell(wrap, cols, pool, selectable);
    if (!shell) return false;
    var rh = chatUiTableRowHeight(wrap);
    var total = arr.length;
    if (startIndex < 0) startIndex = 0;
    var maxStart = Math.max(0, total - pool);
    if (startIndex > maxStart) startIndex = maxStart;

    var i, absIdx, tr;
    for (i = 0; i < shell.rows.length; i++) {
        tr = shell.rows[i];
        absIdx = startIndex + i;
        if (absIdx < total) {
            chatUiBindTableRow(tr, arr[absIdx], absIdx, cols, selectable);
            tr.style.height = rh + "px";
        } else {
            tr.style.display = "none";
            tr.removeAttribute("data-table-index");
            tr.removeAttribute("data-table-key");
        }
    }
    var topPx = total > pool ? startIndex * rh : 0;
    var bottomPx = total > pool ? Math.max(0, (total - startIndex - pool) * rh) : 0;
    var topTd = shell.top && shell.top.children[0];
    var botTd = shell.bottom && shell.bottom.children[0];
    if (topTd) topTd.style.height = topPx + "px";
    if (botTd) botTd.style.height = bottomPx + "px";
    if (shell.top) shell.top.style.height = "";
    wrap.setAttribute("data-table-start", String(startIndex));
    wrap.setAttribute("data-table-total", String(total));
    wrap._chatUiTableData = arr;
    wrap._chatUiTableColumns = cols;
    wrap._chatUiTableSelectable = !!selectable;
    // store columns json for patch
    try {
        wrap.setAttribute("data-columns", JSON.stringify(cols.map(function (c) {
            return { key: c.key, label: c.label };
        })).slice(0, 4000));
    } catch (eCol) { /* ignore */ }
    return true;
}

function chatUiTableStartFromScroll(wrap) {
    var parts = chatUiTableParts(wrap);
    var scroll = parts && parts.scroll ? parts.scroll : wrap;
    var rh = chatUiTableRowHeight(wrap);
    var start = Math.floor((scroll.scrollTop || 0) / rh);
    if (start < 0) start = 0;
    return start;
}

function chatUiOnTableScroll(e) {
    var scroll = e && e.currentTarget;
    if (!scroll) return;
    var wrap = scroll.classList && scroll.classList.contains("chat-ui-table-wrap")
        ? scroll
        : (scroll.closest ? scroll.closest(".chat-ui-table-wrap") : null);
    if (!wrap || !wrap.classList.contains("chat-ui-table--virtual")) return;
    var data = wrap._chatUiTableData;
    if (!Array.isArray(data)) return;
    var start = chatUiTableStartFromScroll(wrap);
    var prev = parseInt(wrap.getAttribute("data-table-start") || "0", 10) || 0;
    if (start === prev) return;
    chatUiPaintTableViewport(
        wrap, data, wrap._chatUiTableColumns, start, !!wrap._chatUiTableSelectable
    );
}

function chatUiBindTableScroll(wrap) {
    if (!wrap) return;
    var parts = chatUiTableParts(wrap);
    var scroll = parts && parts.scroll ? parts.scroll : wrap;
    if (!scroll._chatUiTableScrollBound) {
        scroll.addEventListener("scroll", chatUiOnTableScroll, { passive: true });
        scroll._chatUiTableScrollBound = true;
    }
    // Always chain wheel: scroll table when possible, else forward to #chat-messages.
    chatUiBindWheelChain(scroll, {
        onScroll: function () {
            chatUiOnTableScroll({ target: scroll });
        }
    });
}

function chatUiSyncTableDataScript(wrap, rows, columns) {
    if (!wrap) return;
    var script = null;
    for (var i = 0; i < wrap.children.length; i++) {
        if (wrap.children[i].classList
            && wrap.children[i].classList.contains("chat-ui-table-data")) {
            script = wrap.children[i];
            break;
        }
    }
    try {
        var payload = {
            columns: Array.isArray(columns) ? columns : [],
            rows: Array.isArray(rows) ? rows : []
        };
        var json = JSON.stringify(payload);
        if (!json || json.length >= 800000) return;
        if (!script) {
            script = document.createElement("script");
            script.type = "application/json";
            script.className = "chat-ui-table-data";
            wrap.insertBefore(script, wrap.firstChild);
        }
        script.textContent = json;
    } catch (e) { /* ignore */ }
}

function chatUiReadTableDataScript(wrap) {
    if (!wrap) return null;
    var script = wrap.querySelector
        ? wrap.querySelector("script.chat-ui-table-data")
        : null;
    if (!script && wrap.children) {
        for (var i = 0; i < wrap.children.length; i++) {
            if (wrap.children[i].classList
                && wrap.children[i].classList.contains("chat-ui-table-data")) {
                script = wrap.children[i];
                break;
            }
        }
    }
    if (!script || !script.textContent) return null;
    try {
        return JSON.parse(script.textContent);
    } catch (e) {
        return null;
    }
}

/**
 * Set table data and paint fixed row pool (UI/data separation).
 * el may be wrap or table element.
 */
function chatUiPatchTableElement(el, rows, columns, selectable) {
    if (!el) return false;
    var parts = chatUiTableParts(el);
    var wrap = parts ? parts.wrap : el;
    var arr = chatUiCapListData(Array.isArray(rows) ? rows : []);
    var cols = columns;
    if (!Array.isArray(cols)) {
        try {
            var raw = wrap.getAttribute("data-columns");
            if (raw) cols = JSON.parse(raw);
        } catch (e) { cols = null; }
        if (!Array.isArray(cols) && Array.isArray(wrap._chatUiTableColumns)) {
            cols = wrap._chatUiTableColumns;
        }
    }
    cols = chatUiResolveTableCols(cols, arr);
    chatUiSyncTableDataScript(wrap, arr, cols);
    var start = 0;
    if (wrap.classList.contains("chat-ui-table--virtual")) {
        var sc = parts && parts.scroll;
        if (sc && sc.scrollTop > 0) start = chatUiTableStartFromScroll(wrap);
    }
    if (arr.length > CHAT_UI_LIST_VIEWPORT_ROWS) {
        wrap.classList.add("chat-ui-table--scroll");
        var rh = chatUiTableRowHeight(wrap);
        var maxH = CHAT_UI_LIST_VIEWPORT_ROWS * rh + 28; // + header approx
        var scrollEl = (parts && parts.scroll) || wrap;
        if (scrollEl && scrollEl.classList
            && scrollEl.classList.contains("chat-ui-table-scroll")) {
            scrollEl.style.maxHeight = maxH + "px";
        } else {
            wrap.style.maxHeight = maxH + "px";
        }
        chatUiBindTableScroll(wrap);
    } else {
        wrap.classList.remove("chat-ui-table--scroll");
        var scrollEl2 = wrap.querySelector
            ? wrap.querySelector(".chat-ui-table-scroll")
            : null;
        if (scrollEl2) {
            scrollEl2.style.maxHeight = "";
            scrollEl2.scrollTop = 0;
        }
        wrap.style.maxHeight = "";
        start = 0;
        // Short tables still forward wheel to chat (sprint planning etc. on canvas).
        chatUiBindTableScroll(wrap);
    }
    return chatUiPaintTableViewport(wrap, arr, cols, start, selectable);
}

function chatUiHydrateTableElement(el) {
    if (!el || !el.classList) return false;
    var wrap = el.classList.contains("chat-ui-table-wrap")
        ? el
        : (el.closest ? el.closest(".chat-ui-table-wrap") : null);
    if (!wrap || !wrap.classList.contains("chat-ui-table-wrap")) return false;
    var selectable = wrap.classList.contains("chat-ui-table--selectable")
        || !!(wrap.getAttribute("data-node-id"));
    var payload = chatUiReadTableDataScript(wrap);
    var rows = null;
    var cols = null;
    if (payload && typeof payload === "object") {
        rows = payload.rows;
        cols = payload.columns;
    }
    if (!Array.isArray(rows)) {
        if (Array.isArray(wrap._chatUiTableData)) rows = wrap._chatUiTableData;
    }
    if (!Array.isArray(cols)) {
        try {
            var raw = wrap.getAttribute("data-columns");
            if (raw) cols = JSON.parse(raw);
        } catch (e) { cols = null; }
        if (!Array.isArray(cols) && Array.isArray(wrap._chatUiTableColumns)) {
            cols = wrap._chatUiTableColumns;
        }
    }
    // No script / memory: recover from already-painted tbody (schema HTML on first
    // history paint). Empty [] would wipe visible rows via chatUiPatchTableElement.
    if (!Array.isArray(rows)) {
        rows = [];
        var parts0 = chatUiTableParts(wrap);
        var tbody0 = parts0 && parts0.tbody;
        var colKeys = [];
        if (Array.isArray(cols)) {
            for (var ck = 0; ck < cols.length; ck++) {
                colKeys.push(cols[ck] && cols[ck].key != null ? String(cols[ck].key) : String(ck));
            }
        } else if (parts0 && parts0.thead) {
            var ths = parts0.thead.querySelectorAll("th");
            cols = [];
            for (var thi = 0; thi < ths.length; thi++) {
                var lab = ths[thi].textContent || "";
                var key = "c" + thi;
                cols.push({ key: key, label: lab });
                colKeys.push(key);
            }
        }
        if (tbody0) {
            var trs = tbody0.querySelectorAll("tr.chat-ui-table-row");
            for (var ri = 0; ri < trs.length; ri++) {
                if (trs[ri].style && trs[ri].style.display === "none") continue;
                var tds = trs[ri].querySelectorAll("td");
                if (!tds.length) continue;
                var row = {};
                var rkey = trs[ri].getAttribute("data-table-key");
                if (rkey) row.key = rkey;
                for (var ti = 0; ti < tds.length; ti++) {
                    var k = colKeys[ti] != null ? colKeys[ti] : ("c" + ti);
                    row[k] = tds[ti].textContent || "";
                }
                rows.push(row);
            }
        }
    }
    rows = chatUiCapListData(rows);
    wrap.classList.add("chat-ui-table--virtual");
    return chatUiPatchTableElement(wrap, rows, cols, selectable);
}

function chatUiHydrateTables(root) {
    if (!root || !root.querySelectorAll) return 0;
    var wraps = root.querySelectorAll(".chat-ui-table-wrap");
    var n = 0;
    for (var i = 0; i < wraps.length; i++) {
        if (chatUiHydrateTableElement(wraps[i])) n++;
    }
    return n;
}

/* ── Chart (SVG bar/line/area/pie/donut) ─────────────────────────────────── */

function chatUiChartKind(node) {
    var k = node && (node.chart != null ? node.chart
        : (node.kind != null ? node.kind
            : (node.chartType != null ? node.chartType : "bar")));
    k = String(k || "bar").toLowerCase().trim();
    if (k === "doughnut") k = "donut";
    if (k === "column") k = "bar";
    // financial aliases
    if (k === "kline" || k === "k" || k === "candle" || k === "candles" || k === "stock") k = "candlestick";
    if (k === "vol") k = "volume";
    if (!CHAT_UI_CHART_KINDS[k]) k = "bar";
    return k;
}

function chatUiChartIsFinancial(kind) {
    return kind === "candlestick" || kind === "ohlc" || kind === "volume";
}

/** Parse one OHLC(V) bar from object / array / number. */
function chatUiChartParseCandle(it) {
    if (it == null) return null;
    if (typeof it === "number" || typeof it === "string") {
        var v0 = chatUiChartNum(it);
        return { o: v0, h: v0, l: v0, c: v0, v: 0 };
    }
    if (Array.isArray(it)) {
        // [o,h,l,c] or [o,h,l,c,v]
        if (it.length >= 4) {
            return {
                o: chatUiChartNum(it[0]),
                h: chatUiChartNum(it[1]),
                l: chatUiChartNum(it[2]),
                c: chatUiChartNum(it[3]),
                v: it.length >= 5 ? chatUiChartNum(it[4]) : 0
            };
        }
        return null;
    }
    if (typeof it !== "object") return null;
    var o = it.o != null ? it.o : (it.open != null ? it.open : (it.Open != null ? it.Open : null));
    var h = it.h != null ? it.h : (it.high != null ? it.high : (it.High != null ? it.High : null));
    var l = it.l != null ? it.l : (it.low != null ? it.low : (it.Low != null ? it.Low : null));
    var c = it.c != null ? it.c : (it.close != null ? it.close : (it.Close != null ? it.Close : null));
    var vol = it.v != null ? it.v : (it.volume != null ? it.volume : (it.vol != null ? it.vol : 0));
    // single value fallback
    if (o == null && c == null && it.value != null) {
        var vv = chatUiChartNum(it.value);
        return { o: vv, h: vv, l: vv, c: vv, v: chatUiChartNum(vol) };
    }
    if (o == null && c != null) o = c;
    if (c == null && o != null) c = o;
    if (h == null) h = Math.max(chatUiChartNum(o), chatUiChartNum(c));
    if (l == null) l = Math.min(chatUiChartNum(o), chatUiChartNum(c));
    o = chatUiChartNum(o); h = chatUiChartNum(h); l = chatUiChartNum(l); c = chatUiChartNum(c);
    // ensure h/l envelope
    h = Math.max(h, o, c);
    l = Math.min(l, o, c);
    return { o: o, h: h, l: l, c: c, v: chatUiChartNum(vol) };
}

function chatUiChartColor(i, override) {
    if (override != null && String(override).trim() !== "") {
        var c = String(override).trim();
        // Allow #rgb/#rrggbb or simple named css colors only
        if (/^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(c)) return c;
        if (/^[a-zA-Z]{3,20}$/.test(c)) return c;
    }
    return CHAT_UI_CHART_PALETTE[i % CHAT_UI_CHART_PALETTE.length];
}

function chatUiChartNum(v) {
    var n = Number(v);
    return isFinite(n) ? n : 0;
}

/**
 * Coerce JSON array or array-like object ({"0":...,"1":...} / 1-based) to real Array.
 * Runtime Lua tables sometimes round-trip as objects if not tagged json.array().
 */
function chatUiCoerceArray(v) {
    if (Array.isArray(v)) return v;
    if (!v || typeof v !== "object") return null;
    var keys = Object.keys(v);
    if (!keys.length) return [];
    var nums = [];
    for (var i = 0; i < keys.length; i++) {
        if (!/^\d+$/.test(keys[i])) return null;
        nums.push(parseInt(keys[i], 10));
    }
    nums.sort(function (a, b) { return a - b; });
    var out = [];
    // support 0-based or 1-based dense keys
    var start = nums[0] === 1 && nums[nums.length - 1] === nums.length ? 1 : 0;
    if (start === 0 && nums[0] !== 0) {
        // sparse / weird — still pack in sorted order
        for (i = 0; i < nums.length; i++) out.push(v[String(nums[i])]);
        return out;
    }
    var end = nums[nums.length - 1];
    for (i = start; i <= end; i++) {
        if (Object.prototype.hasOwnProperty.call(v, String(i))) out.push(v[String(i)]);
        else out.push(null);
    }
    return out;
}

/**
 * Normalize chart data from several agent-friendly shapes:
 * - labels[] + series[{name,data|values,color?}]  (canonical cartesian)
 * - labels[] + values[]                           (single series)
 * - items[{label|x|name, value|y}] or [{label, values[]}]
 * Financial (candlestick/ohlc/volume):
 * - candles|ohlc|bars[{o,h,l,c,v?} | [o,h,l,c,v?]] + optional labels
 * - items with open/high/low/close
 * - series[0].data as candle objects
 * Caps: CHAT_UI_CHART_MAX_POINTS / CHAT_UI_CHART_MAX_SERIES
 */
function chatUiNormalizeChartData(node, kindHint) {
    node = node && typeof node === "object" ? node : {};
    var kind = kindHint || chatUiChartKind(node);
    var labels = [];
    var series = [];
    var candles = null;
    var i, j, it, s, data, name, color;

    function pushSeries(nm, arr, col) {
        arr = chatUiCoerceArray(arr);
        if (!arr) return;
        var out = [];
        for (var k = 0; k < Math.min(arr.length, CHAT_UI_CHART_MAX_POINTS); k++) {
            out.push(chatUiChartNum(arr[k]));
        }
        series.push({
            name: nm != null && String(nm) !== "" ? String(nm) : ("S" + (series.length + 1)),
            data: out,
            color: col != null ? String(col) : ""
        });
    }

    function lookLikeCandle(x) {
        if (!x || typeof x !== "object") return false;
        if (Array.isArray(x) && x.length >= 4) return true;
        return x.o != null || x.open != null || x.h != null || x.high != null
            || x.l != null || x.low != null || x.c != null || x.close != null;
    }

    var labelsIn = chatUiCoerceArray(node.labels);
    if (labelsIn) {
        for (i = 0; i < Math.min(labelsIn.length, CHAT_UI_CHART_MAX_POINTS); i++) {
            labels.push(labelsIn[i] != null ? String(labelsIn[i]) : String(i + 1));
        }
    }

    // --- Financial path ---
    var finSrc = null;
    var cnd = chatUiCoerceArray(node.candles);
    var ohlcA = chatUiCoerceArray(node.ohlc);
    var barsA = chatUiCoerceArray(node.bars);
    var itemsA = chatUiCoerceArray(node.items);
    var valuesA = chatUiCoerceArray(node.values);
    if (cnd && cnd.length) finSrc = cnd;
    else if (ohlcA && ohlcA.length) finSrc = ohlcA;
    else if (barsA && barsA.length && chatUiChartIsFinancial(kind)) finSrc = barsA;
    else if (itemsA && itemsA.length && lookLikeCandle(itemsA[0])) {
        finSrc = itemsA;
    } else if (Array.isArray(node.series) && node.series[0] && typeof node.series[0] === "object") {
        var s0data = chatUiCoerceArray(node.series[0].data);
        if (s0data && s0data.length && lookLikeCandle(s0data[0])) finSrc = s0data;
    } else if (chatUiChartIsFinancial(kind) && valuesA && valuesA.length && lookLikeCandle(valuesA[0])) {
        finSrc = valuesA;
    }

    if (finSrc || chatUiChartIsFinancial(kind)) {
        var src = finSrc || (Array.isArray(node.items) ? node.items : []);
        candles = [];
        var finLabs = [];
        for (i = 0; i < Math.min(src.length, CHAT_UI_CHART_MAX_POINTS); i++) {
            it = src[i];
            var cd = chatUiChartParseCandle(it);
            if (!cd) continue;
            candles.push(cd);
            if (it && typeof it === "object" && !Array.isArray(it)) {
                var lb = it.label != null ? it.label
                    : (it.t != null ? it.t
                        : (it.time != null ? it.time
                            : (it.date != null ? it.date
                                : (it.x != null ? it.x : null))));
                finLabs.push(lb != null ? String(lb) : "");
            } else {
                finLabs.push("");
            }
        }
        if (!labels.length) {
            for (i = 0; i < candles.length; i++) {
                labels.push(finLabs[i] ? finLabs[i] : String(i + 1));
            }
        } else if (labels.length < candles.length) {
            for (i = labels.length; i < candles.length; i++) {
                labels.push(finLabs[i] ? finLabs[i] : String(i + 1));
            }
        } else if (labels.length > candles.length) {
            labels = labels.slice(0, candles.length);
        }
        // volume series helper from candles when kind=volume without separate values
        if (kind === "volume" && candles.length) {
            var vols = [];
            for (i = 0; i < candles.length; i++) vols.push(candles[i].v);
            // if all zero and node.values is numbers, use values
            var allZ = true;
            for (i = 0; i < vols.length; i++) if (vols[i]) { allZ = false; break; }
            if (allZ && Array.isArray(node.values) && !lookLikeCandle(node.values[0])) {
                vols = [];
                for (i = 0; i < Math.min(node.values.length, CHAT_UI_CHART_MAX_POINTS); i++) {
                    vols.push(chatUiChartNum(node.values[i]));
                }
                while (candles.length < vols.length) {
                    candles.push({ o: 0, h: 0, l: 0, c: 0, v: vols[candles.length] || 0 });
                }
                for (i = 0; i < candles.length && i < vols.length; i++) candles[i].v = vols[i];
            }
            series = [{ name: "volume", data: vols, color: "" }];
        } else if (candles.length) {
            // expose close as series for legend/tooltip fallback
            var closes = [];
            for (i = 0; i < candles.length; i++) closes.push(candles[i].c);
            series = [{ name: "close", data: closes, color: "" }];
        }
        return { labels: labels, series: series, candles: candles };
    }

    // --- Cartesian path ---
    if (Array.isArray(node.series) && node.series.length) {
        for (i = 0; i < Math.min(node.series.length, CHAT_UI_CHART_MAX_SERIES); i++) {
            s = node.series[i];
            if (s == null) continue;
            if (typeof s === "number" || typeof s === "string") continue;
            if (typeof s !== "object") continue;
            name = s.name != null ? s.name : (s.label != null ? s.label : (s.key != null ? s.key : null));
            color = s.color != null ? s.color : (s.tone != null ? s.tone : null);
            data = Array.isArray(s.data) ? s.data
                : (Array.isArray(s.values) ? s.values
                    : (Array.isArray(s.y) ? s.y : null));
            if (data) pushSeries(name, data, color);
        }
    }

    if (!series.length && Array.isArray(node.values)) {
        pushSeries(node.name != null ? node.name : "value", node.values, node.color);
    }

    if (!series.length && Array.isArray(node.items) && node.items.length) {
        var itemHasMulti = false;
        for (i = 0; i < Math.min(node.items.length, CHAT_UI_CHART_MAX_POINTS); i++) {
            it = node.items[i];
            if (it && typeof it === "object" && (Array.isArray(it.values) || Array.isArray(it.data))) {
                itemHasMulti = true;
                break;
            }
        }
        if (itemHasMulti) {
            var maxV = 0;
            var catLabels = [];
            var valueRows = [];
            for (i = 0; i < Math.min(node.items.length, CHAT_UI_CHART_MAX_POINTS); i++) {
                it = node.items[i];
                if (!it || typeof it !== "object") continue;
                catLabels.push(it.label != null ? String(it.label)
                    : (it.name != null ? String(it.name)
                        : (it.x != null ? String(it.x) : String(i + 1))));
                data = Array.isArray(it.values) ? it.values
                    : (Array.isArray(it.data) ? it.data : []);
                valueRows.push(data);
                if (data.length > maxV) maxV = data.length;
            }
            if (!labels.length) labels = catLabels;
            maxV = Math.min(maxV, CHAT_UI_CHART_MAX_SERIES);
            for (j = 0; j < maxV; j++) {
                var col = [];
                for (i = 0; i < valueRows.length; i++) {
                    col.push(chatUiChartNum(valueRows[i][j]));
                }
                var sn = (Array.isArray(node.seriesNames) && node.seriesNames[j] != null)
                    ? node.seriesNames[j] : ("S" + (j + 1));
                pushSeries(sn, col, null);
            }
        } else {
            var vals = [];
            var labs = [];
            for (i = 0; i < Math.min(node.items.length, CHAT_UI_CHART_MAX_POINTS); i++) {
                it = node.items[i];
                if (it == null) continue;
                if (typeof it === "number" || typeof it === "string") {
                    labs.push(String(i + 1));
                    vals.push(chatUiChartNum(it));
                    continue;
                }
                if (typeof it !== "object") continue;
                labs.push(it.label != null ? String(it.label)
                    : (it.name != null ? String(it.name)
                        : (it.x != null ? String(it.x)
                            : (it.key != null ? String(it.key) : String(i + 1)))));
                vals.push(chatUiChartNum(
                    it.value != null ? it.value
                        : (it.y != null ? it.y
                            : (it.v != null ? it.v : 0))
                ));
            }
            if (!labels.length) labels = labs;
            pushSeries(node.name != null ? node.name : "value", vals, node.color);
        }
    }

    if (!series.length && Array.isArray(node.series)) {
        var allNum = true;
        for (i = 0; i < node.series.length; i++) {
            if (typeof node.series[i] === "object" && node.series[i] !== null) {
                allNum = false;
                break;
            }
        }
        if (allNum && node.series.length) {
            pushSeries(node.name != null ? node.name : "value", node.series, node.color);
        }
    }

    var maxLen = 0;
    for (i = 0; i < series.length; i++) {
        if (series[i].data.length > maxLen) maxLen = series[i].data.length;
    }
    if (!labels.length) {
        for (i = 0; i < maxLen; i++) labels.push(String(i + 1));
    } else if (labels.length < maxLen) {
        for (i = labels.length; i < maxLen; i++) labels.push(String(i + 1));
    } else if (labels.length > maxLen && maxLen > 0) {
        labels = labels.slice(0, maxLen);
    }
    for (i = 0; i < series.length; i++) {
        while (series[i].data.length < labels.length) series[i].data.push(0);
        if (series[i].data.length > labels.length) {
            series[i].data = series[i].data.slice(0, labels.length);
        }
    }

    return { labels: labels, series: series, candles: null };
}

function chatUiChartNiceMax(maxV) {
    if (!(maxV > 0)) return 1;
    var exp = Math.pow(10, Math.floor(Math.log(maxV) / Math.LN10));
    var f = maxV / exp;
    var nf = f <= 1 ? 1 : (f <= 2 ? 2 : (f <= 5 ? 5 : 10));
    return nf * exp;
}

function chatUiChartEscAttr(s) {
    return _toolEsc(s == null ? "" : String(s));
}

function chatUiChartAutoHeight(node) {
    if (!node || typeof node !== "object") return false;
    function truthyAuto(v) {
        if (v === true) return true;
        if (typeof v === "string") {
            var s = v.trim().toLowerCase();
            return s === "true" || s === "auto" || s === "fill" || s === "100%";
        }
        return false;
    }
    return truthyAuto(node.height) || truthyAuto(node.fill) || truthyAuto(node.autoHeight);
}

function chatUiChartHeightValue(node, fallback) {
    var fb = fallback || 200;
    if (chatUiChartAutoHeight(node)) {
        var hv = node && node.height;
        return (hv != null && isFinite(Number(hv))) ? chatUiClampNum(hv, 80, 480, fb) : fb;
    }
    return chatUiClampNum(node && node.height != null ? node.height : fallback, 80, 480, fb);
}

/** Build inner SVG markup for a normalized chart. */
function chatUiChartSvgHtml(kind, data, opts) {
    opts = opts || {};
    var W = 400;
    var H = chatUiClampNum(opts.height != null ? opts.height : 200, 80, 480, 200);
    // Use viewBox so CSS width:100% scales cleanly
    var labels = data.labels || [];
    var series = data.series || [];
    var candles = Array.isArray(data.candles) ? data.candles : null;
    var stacked = !!opts.stacked && (kind === "bar" || kind === "area");
    var isPie = kind === "pie" || kind === "donut";
    var isFin = chatUiChartIsFinancial(kind);
    // Multi-series cartesian, or pie/donut categories: reserve legend row when enabled
    var showLegend = opts.legend !== false && !isFin && (isPie || series.length > 1);
    var title = opts.title != null ? String(opts.title) : "";
    var upCol = opts.upColor ? chatUiChartColor(0, opts.upColor) : CHAT_UI_CHART_UP;
    var downCol = opts.downColor ? chatUiChartColor(1, opts.downColor) : CHAT_UI_CHART_DOWN;
    var n = labels.length;
    if (isFin && candles && candles.length) n = candles.length;
    var esc = chatUiChartEscAttr;
    var i, j, s, v, x, y, w, h, pts;
    var empty = isFin ? (!n || !candles || !candles.length) : (!n || !series.length);
    var preserve = opts.autoHeight ? ' preserveAspectRatio="none"' : "";

    if (empty) {
        return `<svg class="chat-ui-chart-svg" viewBox="0 0 ${W} ${H}"${preserve} role="img" aria-label="empty chart">`
            + `<text x="${W / 2}" y="${H / 2}" text-anchor="middle" class="chat-ui-chart-empty">no data</text>`
            + `</svg>`;
    }

    var padL = 36;
    var padR = 12;
    var padT = title ? 28 : 12;
    var padB = 28;
    var legendH = 0;
    if (showLegend) {
        legendH = 18;
        padB += legendH;
    }
    var plotW = W - padL - padR;
    var plotH = H - padT - padB;
    if (plotW < 40) plotW = 40;
    if (plotH < 40) plotH = 40;

    // extents
    var maxV = 0;
    var minV = 0;
    if (kind === "pie" || kind === "donut") {
        // pie uses first series absolute values
        for (i = 0; i < series[0].data.length; i++) {
            maxV += Math.abs(series[0].data[i]);
        }
        if (!(maxV > 0)) maxV = 1;
    } else if (isFin && candles && candles.length) {
        if (kind === "volume") {
            minV = 0;
            for (i = 0; i < candles.length; i++) {
                v = Math.abs(candles[i].v || 0);
                if (v > maxV) maxV = v;
            }
            maxV = chatUiChartNiceMax(maxV);
        } else {
            minV = Infinity;
            maxV = -Infinity;
            for (i = 0; i < candles.length; i++) {
                if (candles[i].h > maxV) maxV = candles[i].h;
                if (candles[i].l < minV) minV = candles[i].l;
            }
            if (!isFinite(minV) || !isFinite(maxV)) { minV = 0; maxV = 1; }
            if (minV === maxV) { minV -= 1; maxV += 1; }
            // pad 5%
            var pad = (maxV - minV) * 0.05;
            minV -= pad;
            maxV += pad;
            // nice-ish
            var span = maxV - minV;
            var nice = chatUiChartNiceMax(span);
            // keep relative; only expand max if needed
            if (nice > span) maxV = minV + nice;
        }
    } else if (stacked) {
        for (i = 0; i < n; i++) {
            var sum = 0;
            for (j = 0; j < series.length; j++) sum += Math.max(0, series[j].data[i] || 0);
            if (sum > maxV) maxV = sum;
        }
        maxV = chatUiChartNiceMax(maxV);
    } else {
        for (j = 0; j < series.length; j++) {
            for (i = 0; i < series[j].data.length; i++) {
                v = series[j].data[i];
                if (v > maxV) maxV = v;
                if (v < minV) minV = v;
            }
        }
        if (minV >= 0) {
            maxV = chatUiChartNiceMax(maxV);
            minV = 0;
        } else {
            var ext = Math.max(Math.abs(maxV), Math.abs(minV));
            ext = chatUiChartNiceMax(ext);
            maxV = ext;
            minV = -ext;
        }
    }
    var range = maxV - minV;
    if (!(range > 0)) range = 1;

    function yAt(val) {
        return padT + plotH * (1 - ((val - minV) / range));
    }
    function xAt(idx, nCat) {
        if (nCat <= 1) return padL + plotW / 2;
        return padL + (plotW * idx) / (nCat - 1);
    }

    var parts = [];
    parts.push(`<svg class="chat-ui-chart-svg" viewBox="0 0 ${W} ${H}"${preserve} role="img" aria-label="${esc(title || kind + " chart")}">`);
    if (title) {
        parts.push(`<text x="${padL}" y="16" class="chat-ui-chart-title">${esc(title)}</text>`);
    }

    if (kind === "pie" || kind === "donut") {
        var cx = W / 2;
        var cy = padT + (H - padT - (showLegend ? legendH + 8 : 8)) / 2;
        var R = Math.min(plotW, plotH) / 2 - 4;
        if (R < 20) R = 20;
        var r0 = kind === "donut" ? R * 0.55 : 0;
        var total = 0;
        var pieData = series[0].data;
        for (i = 0; i < pieData.length; i++) total += Math.abs(pieData[i]);
        if (!(total > 0)) total = 1;
        var angle = -Math.PI / 2;
        for (i = 0; i < n; i++) {
            var slice = Math.abs(pieData[i] || 0) / total;
            var a0 = angle;
            var a1 = angle + slice * Math.PI * 2;
            if (slice <= 0) continue;
            // full circle special-case
            var large = (a1 - a0) > Math.PI ? 1 : 0;
            var x0 = cx + R * Math.cos(a0);
            var y0 = cy + R * Math.sin(a0);
            var x1 = cx + R * Math.cos(a1);
            var y1 = cy + R * Math.sin(a1);
            var col = chatUiChartColor(i, null);
            // Prefer per-label color from series[i] if multi-series pie? use palette by index
            if (series.length === 1 && series[0].color) col = chatUiChartColor(i, null);
            var d;
            if (slice >= 0.9999) {
                // two-arc full circle
                d = `M ${cx + R} ${cy} A ${R} ${R} 0 1 1 ${cx - R} ${cy} A ${R} ${R} 0 1 1 ${cx + R} ${cy}`;
                if (r0 > 0) {
                    d += ` M ${cx + r0} ${cy} A ${r0} ${r0} 0 1 0 ${cx - r0} ${cy} A ${r0} ${r0} 0 1 0 ${cx + r0} ${cy}`;
                }
            } else if (r0 > 0) {
                var ix0 = cx + r0 * Math.cos(a0);
                var iy0 = cy + r0 * Math.sin(a0);
                var ix1 = cx + r0 * Math.cos(a1);
                var iy1 = cy + r0 * Math.sin(a1);
                d = `M ${x0} ${y0} A ${R} ${R} 0 ${large} 1 ${x1} ${y1}`
                    + ` L ${ix1} ${iy1} A ${r0} ${r0} 0 ${large} 0 ${ix0} ${iy0} Z`;
            } else {
                d = `M ${cx} ${cy} L ${x0} ${y0} A ${R} ${R} 0 ${large} 1 ${x1} ${y1} Z`;
            }
            var tip = labels[i] + ": " + (pieData[i] != null ? pieData[i] : 0);
            parts.push(`<path d="${d}" fill="${col}" class="chat-ui-chart-slice chat-ui-chart-hit"`
                + ` data-chart-index="${i}" data-chart-label="${esc(labels[i] || "")}"`
                + ` data-chart-value="${esc(pieData[i] != null ? pieData[i] : 0)}"`
                + ` data-chart-tip="${esc(tip)}">`
                + `<title>${esc(tip)}</title></path>`);
            angle = a1;
        }
        // pie legend uses labels
        if (opts.legend !== false) {
            var ly = H - 14;
            var lx = padL;
            for (i = 0; i < Math.min(n, 8); i++) {
                var pc = chatUiChartColor(i, null);
                parts.push(`<rect x="${lx}" y="${ly - 8}" width="8" height="8" rx="1" fill="${pc}"/>`);
                parts.push(`<text x="${lx + 12}" y="${ly}" class="chat-ui-chart-legend-text">${esc(labels[i])}</text>`);
                lx += 12 + Math.min(70, 8 + labels[i].length * 6) + 10;
                if (lx > W - 40) break;
            }
        }
        parts.push("</svg>");
        return parts.join("");
    }

    // axes (cartesian + financial)
    parts.push(`<line x1="${padL}" y1="${padT}" x2="${padL}" y2="${padT + plotH}" class="chat-ui-chart-axis"/>`);
    parts.push(`<line x1="${padL}" y1="${padT + plotH}" x2="${padL + plotW}" y2="${padT + plotH}" class="chat-ui-chart-axis"/>`);
    // 3 horizontal grid lines
    for (i = 0; i <= 2; i++) {
        var gv = minV + (range * i) / 2;
        y = yAt(gv);
        parts.push(`<line x1="${padL}" y1="${y}" x2="${padL + plotW}" y2="${y}" class="chat-ui-chart-grid"/>`);
        var glabel = Math.abs(gv) >= 1000 ? (Math.round(gv / 100) / 10) + "k"
            : (Math.round(gv * 100) / 100);
        parts.push(`<text x="${padL - 4}" y="${y + 3}" text-anchor="end" class="chat-ui-chart-tick">${esc(glabel)}</text>`);
    }
    // x labels (skip some if dense)
    var step = n <= 8 ? 1 : (n <= 16 ? 2 : Math.ceil(n / 8));
    var catCenter = function (idx) {
        if (kind === "bar" || isFin) return padL + (plotW * (idx + 0.5)) / Math.max(1, n);
        return xAt(idx, n);
    };
    for (i = 0; i < n; i += step) {
        x = catCenter(i);
        var lab = labels[i] != null ? String(labels[i]) : String(i + 1);
        if (lab.length > 8) lab = lab.slice(0, 7) + "…";
        parts.push(`<text x="${x}" y="${padT + plotH + 14}" text-anchor="middle" class="chat-ui-chart-tick">${esc(lab)}</text>`);
    }

    // --- Financial: candlestick / ohlc / volume ---
    if (isFin && candles && candles.length) {
        var slotW = plotW / n;
        var bodyW = Math.max(2, slotW * 0.55);
        for (i = 0; i < n; i++) {
            var cd = candles[i];
            var cxC = padL + slotW * i + slotW / 2;
            var up = cd.c >= cd.o;
            col = up ? upCol : downCol;
            var tipFin;
            if (kind === "volume") {
                v = Math.abs(cd.v || 0);
                var yTopV = yAt(v);
                var yBotV = padT + plotH;
                h = Math.max(1, yBotV - yTopV);
                tipFin = (labels[i] || (i + 1)) + " vol " + v;
                parts.push(`<rect x="${cxC - bodyW / 2}" y="${yTopV}" width="${bodyW}" height="${h}" rx="1" fill="${col}"`
                    + ` fill-opacity="0.75" class="chat-ui-chart-volume chat-ui-chart-hit"`
                    + ` data-chart-index="${i}" data-chart-label="${esc(labels[i] || "")}"`
                    + ` data-chart-value="${esc(v)}" data-chart-o="${esc(cd.o)}" data-chart-h="${esc(cd.h)}"`
                    + ` data-chart-l="${esc(cd.l)}" data-chart-c="${esc(cd.c)}" data-chart-v="${esc(cd.v)}"`
                    + ` data-chart-tip="${esc(tipFin)}"><title>${esc(tipFin)}</title></rect>`);
            } else {
                var yH = yAt(cd.h);
                var yL = yAt(cd.l);
                var yO = yAt(cd.o);
                var yC = yAt(cd.c);
                tipFin = (labels[i] || (i + 1))
                    + " O" + cd.o + " H" + cd.h + " L" + cd.l + " C" + cd.c
                    + (cd.v ? (" V" + cd.v) : "");
                // wick
                parts.push(`<line x1="${cxC}" y1="${yH}" x2="${cxC}" y2="${yL}" stroke="${col}" stroke-width="1.25" class="chat-ui-chart-wick"/>`);
                if (kind === "ohlc") {
                    var tick = Math.max(3, bodyW / 2);
                    parts.push(`<line x1="${cxC - tick}" y1="${yO}" x2="${cxC}" y2="${yO}" stroke="${col}" stroke-width="1.5" class="chat-ui-chart-ohlc"/>`);
                    parts.push(`<line x1="${cxC}" y1="${yC}" x2="${cxC + tick}" y2="${yC}" stroke="${col}" stroke-width="1.5" class="chat-ui-chart-ohlc"/>`);
                } else {
                    // candlestick body
                    var topB = Math.min(yO, yC);
                    var botB = Math.max(yO, yC);
                    var bh = Math.max(1, botB - topB);
                    parts.push(`<rect x="${cxC - bodyW / 2}" y="${topB}" width="${bodyW}" height="${bh}" rx="1" fill="${col}"`
                        + ` class="chat-ui-chart-candle"/>`);
                }
                // invisible hit rect full slot height of wick range
                var hitTop = Math.min(yH, yL);
                var hitH = Math.max(8, Math.abs(yL - yH));
                parts.push(`<rect x="${cxC - slotW / 2}" y="${hitTop}" width="${Math.max(bodyW, slotW * 0.9)}" height="${hitH}"`
                    + ` fill="transparent" class="chat-ui-chart-hit"`
                    + ` data-chart-index="${i}" data-chart-label="${esc(labels[i] || "")}"`
                    + ` data-chart-value="${esc(cd.c)}" data-chart-o="${esc(cd.o)}" data-chart-h="${esc(cd.h)}"`
                    + ` data-chart-l="${esc(cd.l)}" data-chart-c="${esc(cd.c)}" data-chart-v="${esc(cd.v)}"`
                    + ` data-chart-tip="${esc(tipFin)}"><title>${esc(tipFin)}</title></rect>`);
            }
        }
    } else if (kind === "bar") {
        var groupW = plotW / n;
        var gap = groupW * 0.18;
        var inner = groupW - gap;
        if (stacked) {
            for (i = 0; i < n; i++) {
                var base = 0;
                var bx = padL + groupW * i + gap / 2;
                var bw = Math.max(2, inner);
                for (j = 0; j < series.length; j++) {
                    v = Math.max(0, series[j].data[i] || 0);
                    if (!(v > 0)) continue;
                    var y1s = yAt(base + v);
                    var y0s = yAt(base);
                    h = Math.max(1, y0s - y1s);
                    col = chatUiChartColor(j, series[j].color);
                    var tipB = series[j].name + " / " + labels[i] + ": " + v;
                    parts.push(`<rect x="${bx}" y="${y1s}" width="${bw}" height="${h}" rx="2" fill="${col}"`
                        + ` class="chat-ui-chart-bar chat-ui-chart-hit"`
                        + ` data-chart-index="${i}" data-chart-series="${j}"`
                        + ` data-chart-series-name="${esc(series[j].name)}"`
                        + ` data-chart-label="${esc(labels[i] || "")}" data-chart-value="${esc(v)}"`
                        + ` data-chart-tip="${esc(tipB)}">`
                        + `<title>${esc(tipB)}</title></rect>`);
                    base += v;
                }
            }
        } else {
            var sw = inner / Math.max(1, series.length);
            for (i = 0; i < n; i++) {
                for (j = 0; j < series.length; j++) {
                    v = series[j].data[i] || 0;
                    var barX = padL + groupW * i + gap / 2 + sw * j;
                    var barW = Math.max(2, sw * 0.9);
                    var yTop = yAt(Math.max(v, 0));
                    var yBot = yAt(Math.min(v, 0));
                    if (minV >= 0) {
                        yBot = padT + plotH;
                        yTop = yAt(v);
                    }
                    h = Math.max(1, yBot - yTop);
                    col = chatUiChartColor(j, series[j].color);
                    var tipB2 = series[j].name + " / " + labels[i] + ": " + v;
                    parts.push(`<rect x="${barX}" y="${yTop}" width="${barW}" height="${h}" rx="2" fill="${col}"`
                        + ` class="chat-ui-chart-bar chat-ui-chart-hit"`
                        + ` data-chart-index="${i}" data-chart-series="${j}"`
                        + ` data-chart-series-name="${esc(series[j].name)}"`
                        + ` data-chart-label="${esc(labels[i] || "")}" data-chart-value="${esc(v)}"`
                        + ` data-chart-tip="${esc(tipB2)}">`
                        + `<title>${esc(tipB2)}</title></rect>`);
                }
            }
        }
    } else if (kind === "line" || kind === "area") {
        for (j = 0; j < series.length; j++) {
            col = chatUiChartColor(j, series[j].color);
            pts = [];
            for (i = 0; i < n; i++) {
                x = xAt(i, n);
                y = yAt(series[j].data[i] || 0);
                pts.push(x + "," + y);
            }
            var poly = pts.join(" ");
            if (kind === "area") {
                var baseY = yAt(Math.max(0, minV));
                var firstX = xAt(0, n);
                var lastX = xAt(n - 1, n);
                var areaPts = firstX + "," + baseY + " " + poly + " " + lastX + "," + baseY;
                parts.push(`<polygon points="${areaPts}" fill="${col}" fill-opacity="0.22" stroke="none" class="chat-ui-chart-area"/>`);
            }
            parts.push(`<polyline points="${poly}" fill="none" stroke="${col}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" class="chat-ui-chart-line"/>`);
            for (i = 0; i < n; i++) {
                x = xAt(i, n);
                y = yAt(series[j].data[i] || 0);
                var tipL = series[j].name + " / " + labels[i] + ": " + (series[j].data[i] || 0);
                parts.push(`<circle cx="${x}" cy="${y}" r="4" fill="${col}" class="chat-ui-chart-dot chat-ui-chart-hit"`
                    + ` data-chart-index="${i}" data-chart-series="${j}"`
                    + ` data-chart-series-name="${esc(series[j].name)}"`
                    + ` data-chart-label="${esc(labels[i] || "")}"`
                    + ` data-chart-value="${esc(series[j].data[i] || 0)}"`
                    + ` data-chart-tip="${esc(tipL)}">`
                    + `<title>${esc(tipL)}</title></circle>`);
            }
        }
    }

    if (showLegend) {
        var legY = H - 6;
        var legX = padL;
        for (j = 0; j < series.length; j++) {
            col = chatUiChartColor(j, series[j].color);
            parts.push(`<rect x="${legX}" y="${legY - 8}" width="8" height="8" rx="1" fill="${col}"/>`);
            parts.push(`<text x="${legX + 12}" y="${legY}" class="chat-ui-chart-legend-text">${esc(series[j].name)}</text>`);
            legX += 12 + Math.min(90, 8 + String(series[j].name).length * 6) + 12;
            if (legX > W - 20) break;
        }
    }

    parts.push("</svg>");
    return parts.join("");
}

/**
 * Serialize chart data into a hidden JSON script (for patch rebind).
 * Returns {html, dataScript extras attrs}
 */
function chatUiChartInnerHtml(node) {
    var kind = chatUiChartKind(node);
    var data = chatUiNormalizeChartData(node, kind);
    var autoHeight = chatUiChartAutoHeight(node);
    var height = chatUiChartHeightValue(node, 200);
    var title = node.title != null ? String(node.title) : "";
    var legend = node.legend;
    var stacked = !!node.stacked;
    var upColor = node.upColor != null ? node.upColor : (node.up_color != null ? node.up_color : null);
    var downColor = node.downColor != null ? node.downColor : (node.down_color != null ? node.down_color : null);
    var svg = chatUiChartSvgHtml(kind, data, {
        height: height,
        autoHeight: autoHeight,
        title: title,
        legend: legend,
        stacked: stacked,
        upColor: upColor,
        downColor: downColor
    });
    var payload = {
        chart: kind,
        labels: data.labels,
        series: data.series,
        candles: data.candles || null,
        title: title,
        legend: legend !== false,
        stacked: stacked,
        height: height,
        autoHeight: autoHeight,
        fill: autoHeight,
        upColor: upColor || "",
        downColor: downColor || ""
    };
    var dataScript = "";
    try {
        var js = JSON.stringify(payload);
        if (js && js.length < 200000) {
            dataScript = `<script type="application/json" class="chat-ui-chart-data">${js.replace(/</g, "\\u003c")}</script>`;
        }
    } catch (eCh) { dataScript = ""; }
    return dataScript + svg;
}

function chatUiReadChartDataScript(el) {
    if (!el || !el.querySelector) return null;
    var sc = el.querySelector("script.chat-ui-chart-data");
    if (!sc) return null;
    try {
        return JSON.parse(sc.textContent || "null");
    } catch (e) {
        return null;
    }
}

/** Patch chart host: accept full node-like object or {labels,series,candles,...}. */
function chatUiPatchChartElement(el, value, prop) {
    if (!el || !el.classList || !el.classList.contains("chat-ui-chart")) return false;
    var cur = chatUiReadChartDataScript(el) || {};
    var curLabels = chatUiCoerceArray(cur.labels) || [];
    var curSeries = chatUiCoerceArray(cur.series) || [];
    var curCandles = chatUiCoerceArray(cur.candles);
    var next = {
        chart: cur.chart || "bar",
        labels: curLabels.slice(),
        series: curSeries.slice(),
        candles: curCandles && curCandles.length ? curCandles.slice() : null,
        title: cur.title || "",
        legend: cur.legend !== false,
        stacked: !!cur.stacked,
        height: cur.height || 200,
        autoHeight: cur.autoHeight === true || cur.fill === true,
        upColor: cur.upColor || "",
        downColor: cur.downColor || ""
    };

    function applyNorm(obj, kindOverride) {
        var k = kindOverride || next.chart;
        var seed = { chart: k, labels: next.labels };
        if (obj.labels != null) seed.labels = chatUiCoerceArray(obj.labels) || obj.labels;
        if (obj.series != null) seed.series = chatUiCoerceArray(obj.series) || obj.series;
        if (obj.values != null) seed.values = chatUiCoerceArray(obj.values) || obj.values;
        if (obj.items != null) seed.items = chatUiCoerceArray(obj.items) || obj.items;
        if (obj.candles != null) seed.candles = chatUiCoerceArray(obj.candles) || obj.candles;
        if (obj.ohlc != null) seed.ohlc = chatUiCoerceArray(obj.ohlc) || obj.ohlc;
        if (obj.bars != null) seed.bars = chatUiCoerceArray(obj.bars) || obj.bars;
        var norm = chatUiNormalizeChartData(seed, k);
        if (norm.labels && norm.labels.length) next.labels = norm.labels;
        if (norm.series) next.series = norm.series;
        next.candles = norm.candles || null;
    }

    function applyObj(obj) {
        if (!obj || typeof obj !== "object") return;
        if (obj.chart != null || obj.kind != null || obj.chartType != null) {
            next.chart = chatUiChartKind(obj);
        }
        if (obj.title != null) next.title = String(obj.title);
        if (obj.legend != null) next.legend = !!obj.legend;
        if (obj.stacked != null) next.stacked = !!obj.stacked;
        if (obj.upColor != null) next.upColor = String(obj.upColor);
        if (obj.downColor != null) next.downColor = String(obj.downColor);
        if (obj.fill != null || obj.autoHeight != null) {
            next.autoHeight = chatUiChartAutoHeight({ fill: obj.fill, height: obj.autoHeight });
        }
        if (obj.height != null) {
            var objHeightIsNum = isFinite(Number(obj.height));
            if (objHeightIsNum) next.height = chatUiClampNum(obj.height, 80, 480, next.height);
            if (chatUiChartAutoHeight(obj)) next.autoHeight = true;
            else next.autoHeight = false;
        }
        if (obj.labels != null || obj.series != null || obj.values != null || obj.items != null
            || obj.candles != null || obj.ohlc != null || obj.bars != null) {
            applyNorm(obj, next.chart);
        }
    }

    // Coerce array-like patch payloads once (Lua/json edge cases)
    if (value != null && typeof value === "object") {
        var coercedVal = chatUiCoerceArray(value);
        if (coercedVal && (prop === "labels" || prop === "series" || prop === "values"
            || prop === "items" || prop === "candles" || prop === "ohlc" || prop === "bars"
            || prop == null || prop === "")) {
            value = coercedVal;
        }
    }

    if (prop === "labels" && (Array.isArray(value) || chatUiCoerceArray(value))) {
        var labArr = Array.isArray(value) ? value : chatUiCoerceArray(value);
        next.labels = labArr.map(function (x, idx) {
            return x != null ? String(x) : String(idx + 1);
        }).slice(0, CHAT_UI_CHART_MAX_POINTS);
        if (next.candles && next.candles.length) {
            if (next.labels.length > next.candles.length) {
                next.labels = next.labels.slice(0, next.candles.length);
            }
        } else {
            var L = next.labels.length;
            for (var si = 0; si < next.series.length; si++) {
                var d = Array.isArray(next.series[si].data) ? next.series[si].data.slice() : [];
                while (d.length < L) d.push(0);
                if (d.length > L) d = d.slice(0, L);
                next.series[si] = {
                    name: next.series[si].name,
                    data: d,
                    color: next.series[si].color || ""
                };
            }
        }
    } else if (prop === "series" || prop === "values" || prop === "items"
        || prop === "candles" || prop === "ohlc" || prop === "bars") {
        // Assigning OHLC arrays implies financial chart if kind still cartesian
        if ((prop === "candles" || prop === "ohlc" || prop === "bars")
            && !chatUiChartIsFinancial(next.chart)) {
            next.chart = "candlestick";
        }
        var tmp = { labels: next.labels, chart: next.chart };
        tmp[prop] = value;
        applyNorm(tmp, next.chart);
    } else if (prop === "chart" || prop === "kind" || prop === "chartType") {
        next.chart = chatUiChartKind({ chart: value });
        applyNorm({
            labels: next.labels,
            series: next.series,
            candles: next.candles
        }, next.chart);
    } else if (prop === "title") {
        next.title = value == null ? "" : String(value);
    } else if (prop === "legend") {
        next.legend = !!value;
    } else if (prop === "stacked") {
        next.stacked = !!value;
    } else if (prop === "upColor" || prop === "up_color") {
        next.upColor = value == null ? "" : String(value);
    } else if (prop === "downColor" || prop === "down_color") {
        next.downColor = value == null ? "" : String(value);
    } else if (prop === "height") {
        if (chatUiChartAutoHeight({ height: value })) {
            next.autoHeight = true;
        } else {
            next.autoHeight = false;
            next.height = chatUiClampNum(value, 80, 480, next.height);
        }
    } else if (prop === "fill" || prop === "autoHeight") {
        next.autoHeight = value === true || value === "true" || value === "auto" || value === "fill" || value === "100%";
    } else if (value && typeof value === "object" && !Array.isArray(value) && !chatUiCoerceArray(value)) {
        applyObj(value);
    } else if (Array.isArray(value) || chatUiCoerceArray(value)) {
        var arrV = Array.isArray(value) ? value : chatUiCoerceArray(value);
        // Bare array on financial chart → candles; else values
        if (chatUiChartIsFinancial(next.chart)
            || (arrV[0] && typeof arrV[0] === "object"
                && (arrV[0].o != null || arrV[0].open != null || Array.isArray(arrV[0])))) {
            if (!chatUiChartIsFinancial(next.chart)) next.chart = "candlestick";
            applyNorm({ labels: next.labels, candles: arrV }, next.chart);
        } else {
            applyNorm({ labels: next.labels, values: arrV }, next.chart);
        }
    } else {
        return false;
    }

    var svg = chatUiChartSvgHtml(next.chart, {
        labels: next.labels,
        series: next.series,
        candles: next.candles
    }, {
        height: next.height,
        autoHeight: !!next.autoHeight,
        title: next.title,
        legend: next.legend,
        stacked: next.stacked,
        upColor: next.upColor,
        downColor: next.downColor
    });
    var dataScript = "";
    try {
        var js = JSON.stringify({
            chart: next.chart,
            labels: next.labels,
            series: next.series,
            candles: next.candles,
            title: next.title,
            legend: next.legend !== false,
            stacked: !!next.stacked,
            height: next.height,
            autoHeight: !!next.autoHeight,
            fill: !!next.autoHeight,
            upColor: next.upColor || "",
            downColor: next.downColor || ""
        });
        if (js && js.length < 200000) {
            dataScript = `<script type="application/json" class="chat-ui-chart-data">${js.replace(/</g, "\\u003c")}</script>`;
        }
    } catch (eP) { dataScript = ""; }
    el.innerHTML = dataScript + svg;
    el.setAttribute("data-chart-kind", next.chart);
    // Keep host class in sync with kind (chat-ui-chart--bar / --candlestick / …)
    if (el.classList) {
        var kinds = ["bar", "line", "area", "pie", "donut", "candlestick", "ohlc", "volume"];
        for (var ki = 0; ki < kinds.length; ki++) {
            el.classList.remove("chat-ui-chart--" + kinds[ki]);
        }
        el.classList.add("chat-ui-chart--" + next.chart);
        el.classList.toggle("chat-ui-chart--auto", !!next.autoHeight);
        el.classList.toggle("chat-ui-chart--fill", !!next.autoHeight);
    }
    if (next.autoHeight) {
        el.style.minHeight = next.height + "px";
        el.style.height = "100%";
    } else if (next.height) {
        el.style.minHeight = next.height + "px";
        el.style.height = "";
    }
    // innerHTML wiped tooltip node — force rebind
    el._chatUiChartBound = false;
    el._chatUiChartTip = null;
    if (typeof chatUiBindChartElement === "function") chatUiBindChartElement(el);
    return true;
}

/** Floating tooltip + pointer class for one chart host. */
function chatUiBindChartElement(el) {
    if (!el || !el.classList || !el.classList.contains("chat-ui-chart")) return false;
    if (el._chatUiChartBound) return true;
    el._chatUiChartBound = true;
    el.classList.add("chat-ui-chart--interactive");

    function ensureTip() {
        var tip = el._chatUiChartTip;
        if (tip && tip.parentNode) return tip;
        tip = document.createElement("div");
        tip.className = "chat-ui-chart-tooltip";
        tip.setAttribute("aria-hidden", "true");
        el.appendChild(tip);
        el._chatUiChartTip = tip;
        return tip;
    }

    function hideTip() {
        var tip = el._chatUiChartTip;
        if (tip) {
            tip.style.opacity = "0";
            tip.style.pointerEvents = "none";
        }
    }

    function showTip(hit, clientX, clientY) {
        if (!hit) return;
        var text = hit.getAttribute("data-chart-tip") || "";
        if (!text) return;
        var tip = ensureTip();
        tip.textContent = text;
        tip.style.opacity = "1";
        tip.style.pointerEvents = "none";
        var rect = el.getBoundingClientRect();
        var x = clientX - rect.left + 12;
        var y = clientY - rect.top - 8;
        // keep inside
        var tw = tip.offsetWidth || 80;
        var th = tip.offsetHeight || 24;
        if (x + tw > rect.width - 4) x = clientX - rect.left - tw - 12;
        if (y < 4) y = clientY - rect.top + 16;
        if (y + th > rect.height - 4) y = rect.height - th - 4;
        tip.style.left = Math.max(4, x) + "px";
        tip.style.top = Math.max(4, y) + "px";
    }

    el.addEventListener("pointermove", function (e) {
        var t = e.target;
        if (!t || !t.closest) return;
        var hit = t.closest(".chat-ui-chart-hit");
        if (!hit || !el.contains(hit)) {
            hideTip();
            return;
        }
        showTip(hit, e.clientX, e.clientY);
    }, true);
    el.addEventListener("pointerleave", function () {
        hideTip();
    }, true);
    return true;
}

function chatUiHydrateCharts(root) {
    if (!root || !root.querySelectorAll) return 0;
    var nodes = root.querySelectorAll(".chat-ui-chart");
    var n = 0;
    for (var i = 0; i < nodes.length; i++) {
        if (chatUiBindChartElement(nodes[i])) n++;
    }
    return n;
}

/**
 * Render a single layout/display/interactive node to HTML.
 * Interactive controls render in disabled/read-only form (P0); events in P1.
 * @param {object} node
 * @param {{depth?:number,count?:number}=} ctx
 * @returns {string}
 */
function renderNode(node, ctx) {
    if (!node || typeof node !== "object" || Array.isArray(node)) return "";
    ctx = ctx || { depth: 0, count: 0 };
    if (ctx.depth > CHAT_UI_MAX_DEPTH || ctx.count >= CHAT_UI_MAX_NODES) return "";
    if (node.visible === false) return "";

    var type = node.type != null ? String(node.type) : "";
    if (!isComponentType(type)) return "";
    ctx.count++;

    var esc = _toolEsc;
    var a, inner, items, i, it, k, v, src, pct, variant;

    switch (type) {
        case "vbox":
        case "hbox": {
            a = chatUiNodeAttrs(node, "chat-ui-" + type, { gap: node.gap });
            inner = chatUiRenderChildren(node.children, ctx);
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra) + inner + "</div>";
        }
        case "popup": {
            var popupOpen = node.open === true;
            var popupPlacement = ["center", "top", "bottom", "left", "right"].indexOf(String(node.placement || "center")) >= 0
                ? String(node.placement || "center") : "center";
            var popupWidth = chatUiCssSize(node.width, { allowFull: false, allowAuto: false }) || "520px";
            var popupMaxWidth = chatUiCssSize(node.maxWidth, { allowFull: false, allowAuto: false }) || "calc(100vw - 32px)";
            var popupHeight = chatUiCssSize(node.height, { allowFull: false, allowAuto: false });
            var popupMaxHeight = chatUiCssSize(node.maxHeight, { allowFull: false, allowAuto: false }) || "calc(100vh - 32px)";
            a = chatUiNodeAttrs(node, "chat-ui-popup-host" + (popupOpen ? " chat-ui-popup-host--open" : ""));
            var popupExtra = a.extra
                + ` data-popup-open="${popupOpen ? "1" : "0"}"`
                + ` data-popup-placement="${esc(popupPlacement)}"`
                + ` data-popup-modal="${node.modal !== false ? "1" : "0"}"`
                + ` data-popup-close-backdrop="${node.closeOnBackdrop !== false ? "1" : "0"}"`
                + ` data-popup-close-escape="${node.closeOnEscape !== false ? "1" : "0"}"`;
            var popupDialogStyle = "width:" + popupWidth + ";max-width:" + popupMaxWidth + ";max-height:" + popupMaxHeight;
            if (popupHeight) popupDialogStyle += ";height:" + popupHeight;
            var popupTitle = node.title != null ? String(node.title) : "";
            var popupTitleId = node.id ? "chat-ui-popup-title-" + nonEmptyId(node.id).replace(/[^a-zA-Z0-9_-]/g, "_") : "";
            var popupCloseLabel = window.LuanI18n ? window.LuanI18n.t("Close") : "Close";
            var popupAriaLabel = window.LuanI18n ? window.LuanI18n.t("Popup") : "Popup";
            var popupHeader = popupTitle
                ? `<div class="chat-ui-popup-header"><div class="chat-ui-popup-title"${popupTitleId ? ` id="${esc(popupTitleId)}"` : ""}>${esc(popupTitle)}</div><button type="button" class="chat-ui-popup-close" data-popup-close="1" aria-label="${esc(popupCloseLabel)}">×</button></div>`
                : `<button type="button" class="chat-ui-popup-close chat-ui-popup-close--floating" data-popup-close="1" aria-label="${esc(popupCloseLabel)}">×</button>`;
            inner = chatUiRenderChildren(node.children, ctx);
            var ariaExtra = popupTitleId ? ` aria-labelledby="${esc(popupTitleId)}"` : ` aria-label="${esc(popupAriaLabel)}"`;
            return chatUiOpenTag("div", a.className, a.styleAttr, popupExtra)
                + `<div class="chat-ui-popup-backdrop" data-popup-backdrop="1"></div>`
                + `<div class="chat-ui-popup-dialog chat-ui-popup-dialog--${popupPlacement}" role="dialog" aria-modal="${node.modal !== false ? "true" : "false"}"${ariaExtra} style="${popupDialogStyle}">`
                + popupHeader + `<div class="chat-ui-popup-body">${inner}</div></div></div>`;
        }
        case "grid": {
            var cols = chatUiClampNum(node.columns != null ? node.columns : 2, 1, 6, 2);
            a = chatUiNodeAttrs(node, "chat-ui-grid", { gap: node.gap });
            var gStyle = (a.styleAttr ? a.styleAttr + ";" : "")
                + "grid-template-columns:repeat(" + cols + ",minmax(0,1fr))";
            inner = chatUiRenderChildren(node.children, ctx);
            return chatUiOpenTag("div", a.className, gStyle, a.extra) + inner + "</div>";
        }
        case "scroll": {
            a = chatUiNodeAttrs(node, "chat-ui-scroll", { gap: node.gap });
            var maxH = node.maxHeight != null ? chatUiClampNum(node.maxHeight, 40, 800, 240) : 240;
            var sStyle = (a.styleAttr ? a.styleAttr + ";" : "") + "max-height:" + maxH + "px";
            inner = chatUiRenderChildren(node.children, ctx);
            return chatUiOpenTag("div", a.className, sStyle, a.extra) + inner + "</div>";
        }
        case "divider":
            a = chatUiNodeAttrs(node, "chat-ui-divider");
            return chatUiOpenTag("hr", a.className, a.styleAttr, a.extra + " /");
        case "spacer": {
            // Default size applies as min cross-axis gap; hbox CSS overrides width:100%/fixed height.
            var sp = chatUiClampNum(node.size != null ? node.size : 8, 0, 128, 8);
            a = chatUiNodeAttrs(node, "chat-ui-spacer");
            var spStyle = (a.styleAttr ? a.styleAttr + ";" : "")
                + "flex-basis:" + sp + "px;min-width:" + sp + "px;min-height:" + sp + "px";
            return chatUiOpenTag("div", a.className, spStyle, a.extra) + "</div>";
        }
        case "label": {
            a = chatUiNodeAttrs(node, "chat-ui-label");
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra)
                + esc(node.text != null ? node.text : "") + "</div>";
        }
        case "text": {
            a = chatUiNodeAttrs(node, "chat-ui-text");
            var t = node.text != null ? String(node.text) : "";
            if (t.length > 8000) t = t.slice(0, 8000) + "…";
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra)
                + esc(t).replace(/\n/g, "<br>") + "</div>";
        }
        case "markdown": {
            a = chatUiNodeAttrs(node, "chat-ui-markdown");
            var md = node.text != null ? String(node.text) : "";
            if (md.length > 8000) md = md.slice(0, 8000) + "…";
            var mdHtml = "";
            // Use marked.parse only — avoid renderMarkdown whole-message ui-card re-entry.
            if (typeof window !== "undefined" && window.marked && typeof window.marked.parse === "function") {
                try {
                    mdHtml = window.marked.parse(md);
                } catch (e) {
                    mdHtml = esc(md).replace(/\n/g, "<br>");
                }
            } else {
                mdHtml = esc(md).replace(/\n/g, "<br>");
            }
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra) + mdHtml + "</div>";
        }
        case "badge": {
            a = chatUiNodeAttrs(node, "chat-ui-badge");
            return chatUiOpenTag("span", a.className, a.styleAttr, a.extra)
                + esc(node.text != null ? node.text : "") + "</span>";
        }
        case "code": {
            a = chatUiNodeAttrs(node, "chat-ui-code");
            var c = node.text != null ? String(node.text) : "";
            if (c.length > 12000) c = c.slice(0, 12000) + "\n…";
            var lang = node.language ? ` data-lang="${esc(node.language)}"` : "";
            return chatUiOpenTag("pre", a.className, a.styleAttr, a.extra + lang)
                + esc(c) + "</pre>";
        }
        case "icon": {
            a = chatUiNodeAttrs(node, "chat-ui-icon");
            return chatUiOpenTag("span", a.className, a.styleAttr, a.extra)
                + esc(node.text != null ? node.text : "") + "</span>";
        }
        case "image": {
            src = chatUiSafeImageSrc(node.src);
            a = chatUiNodeAttrs(node, "chat-ui-image");
            if (!src) {
                return chatUiOpenTag("div", a.className + " chat-ui-image-missing", a.styleAttr, a.extra)
                    + esc(node.alt != null ? node.alt : "image") + "</div>";
            }
            var imgExtra = a.extra + ` src="${esc(src)}"`
                + ` alt="${esc(node.alt != null ? node.alt : "")}"`;
            if (node.width != null && isFinite(Number(node.width))) {
                imgExtra += ` width="${chatUiClampNum(node.width, 1, 2000, 1)}"`;
            }
            if (node.height != null && isFinite(Number(node.height))) {
                imgExtra += ` height="${chatUiClampNum(node.height, 1, 2000, 1)}"`;
            }
            var fit = node.fit;
            var imgStyle = a.styleAttr || "";
            if (fit === "cover" || fit === "contain" || fit === "fill") {
                imgStyle = (imgStyle ? imgStyle + ";" : "") + "object-fit:" + fit;
            }
            return chatUiOpenTag("img", a.className, imgStyle, imgExtra + " /");
        }
        case "video": {
            // HTML5 <video>: src|url https or site-relative; optional poster (image rules).
            var vSrc = chatUiSafeVideoSrc(
                node.src != null ? node.src : (node.url != null ? node.url : "")
            );
            a = chatUiNodeAttrs(node, "chat-ui-video");
            var vH = null;
            if (node.height != null && isFinite(Number(node.height))) {
                vH = chatUiClampNum(node.height, 80, 800, 240);
            }
            var vStyle = a.styleAttr || "";
            if (vH != null) {
                vStyle = (vStyle ? vStyle + ";" : "") + "height:" + vH + "px";
            }
            if (!vSrc) {
                return chatUiOpenTag("div", a.className + " chat-ui-video-missing", vStyle, a.extra)
                    + esc(node.alt != null ? node.alt
                        : (node.title != null ? node.title : "video"))
                    + "</div>";
            }
            var vExtra = a.extra + ` src="${esc(vSrc)}"`
                + ` playsinline`
                + ` preload="${esc(node.preload === "none" || node.preload === "metadata" || node.preload === "auto" ? node.preload : "metadata")}"`;
            // controls default on unless controls===false
            if (node.controls !== false) vExtra += " controls";
            if (node.muted === true || node.autoplay === true) vExtra += " muted";
            if (node.autoplay === true) vExtra += " autoplay";
            if (node.loop === true) vExtra += " loop";
            if (node.poster != null) {
                var poster = chatUiSafeImageSrc(node.poster);
                if (poster) vExtra += ` poster="${esc(poster)}"`;
            }
            if (node.width != null && isFinite(Number(node.width))) {
                vExtra += ` width="${chatUiClampNum(node.width, 1, 2000, 1)}"`;
            }
            if (vH != null) {
                vExtra += ` height="${vH}"`;
            }
            var vFit = node.fit;
            if (vFit === "cover" || vFit === "contain" || vFit === "fill") {
                vStyle = (vStyle ? vStyle + ";" : "") + "object-fit:" + vFit;
            }
            return chatUiOpenTag("video", a.className, vStyle, vExtra)
                + esc(node.alt != null ? node.alt : "video not supported")
                + "</video>";
        }
        case "webview": {
            // Embedded iframe: src|url (https or site-relative), height 80..800 (default 320).
            var wvSrc = chatUiSafeWebviewSrc(
                node.src != null ? node.src : (node.url != null ? node.url : "")
            );
            a = chatUiNodeAttrs(node, "chat-ui-webview");
            var wvH = chatUiClampNum(
                node.height != null ? node.height : (node.maxHeight != null ? node.maxHeight : 320),
                80, 800, 320
            );
            var wvStyle = (a.styleAttr ? a.styleAttr + ";" : "") + "height:" + wvH + "px";
            if (!wvSrc) {
                return chatUiOpenTag("div", a.className + " chat-ui-webview--empty", wvStyle, a.extra)
                    + esc(node.title != null ? node.title : (node.text != null ? node.text : "webview"))
                    + "</div>";
            }
            var wvTitle = node.title != null ? String(node.title)
                : (node.text != null ? String(node.text) : "webview");
            // data-src only: real src is set after park/reattach so placeholder
            // iframes never load (would steal focus / flash) before live replace.
            var frameExtra = ` data-src="${esc(wvSrc)}"`
                + ` title="${esc(wvTitle)}"`
                + ` sandbox="allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox"`
                + ` referrerpolicy="no-referrer-when-downgrade"`;
            return chatUiOpenTag("div", a.className, wvStyle, a.extra)
                + `<iframe class="chat-ui-webview-frame"${frameExtra}></iframe>`
                + "</div>";
        }
        case "progress": {
            a = chatUiNodeAttrs(node, "chat-ui-progress");
            var val = node.value != null ? Number(node.value) : 0;
            if (!isFinite(val)) val = 0;
            // Spec is 0..1; also accept 0..100 from demos/agents
            if (val > 1 && val <= 100) val = val / 100;
            if (val < 0) val = 0;
            if (val > 1) val = 1;
            pct = Math.round(val * 100);
            var label = node.label != null ? String(node.label) : (pct + "%");
            var labelLock = node.label != null ? ` data-label-locked="1"` : "";
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra + labelLock + ` role="progressbar" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100"`)
                + `<div class="chat-ui-progress-track"><div class="chat-ui-progress-bar" style="width:${pct}%"></div></div>`
                + `<div class="chat-ui-progress-label">${esc(label)}</div>`
                + "</div>";
        }
        case "chart": {
            // SVG chart: bar|line|area|pie|donut|candlestick|ohlc|volume.
            var chKind = chatUiChartKind(node);
            var chAuto = chatUiChartAutoHeight(node);
            var chH = chatUiChartHeightValue(node, 200);
            var chClass = "chat-ui-chart chat-ui-chart--" + chKind + (chAuto ? " chat-ui-chart--auto chat-ui-chart--fill" : "");
            a = chatUiNodeAttrs(node, chClass);
            var chStyle = a.styleAttr ? (a.styleAttr + ";") : "";
            chStyle += chAuto ? ("height:100%;min-height:" + chH + "px") : ("min-height:" + chH + "px");
            var chExtra = a.extra + ` data-chart-kind="${esc(chKind)}"`;
            return chatUiOpenTag("div", a.className, chStyle, chExtra)
                + chatUiChartInnerHtml(node)
                + "</div>";
        }
        case "kv": {
            a = chatUiNodeAttrs(node, "chat-ui-kv");
            items = Array.isArray(node.items) ? node.items : (Array.isArray(node.fields) ? node.fields : []);
            inner = "";
            for (i = 0; i < Math.min(items.length, 40); i++) {
                it = items[i];
                if (!it || typeof it !== "object") continue;
                k = it.label != null ? it.label : (it.key != null ? it.key : "");
                v = it.value != null ? it.value : (it.text != null ? it.text : "");
                inner += `<div class="chat-ui-kv-row">`
                    + `<span class="chat-ui-kv-k">${esc(k)}</span>`
                    + `<span class="chat-ui-kv-v">${esc(v)}</span>`
                    + `</div>`;
            }
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra) + inner + "</div>";
        }
        case "list": {
            // UI/data separation: fixed viewport row pool; full data stored for scroll rebind.
            // selectable: explicit true, or list has id (row click → list.onclick with item)
            var listSelectable = !!(node && (node.selectable === true
                || (node.id != null && String(node.id) !== "")));
            var listData = chatUiCapListData(Array.isArray(node.items) ? node.items : []);
            var listRh = chatUiListRowHeight(node);
            var listPool = CHAT_UI_LIST_VIEWPORT_ROWS;
            var listNeedScroll = listData.length > listPool;
            var listMaxH = listPool * listRh;
            a = chatUiNodeAttrs(node, "chat-ui-list chat-ui-list--virtual"
                + (listSelectable ? " chat-ui-list--selectable" : "")
                + (listNeedScroll ? " chat-ui-list--scroll" : ""));
            var listExtra = a.extra
                + ` data-row-height="${listRh}"`
                + ` data-list-total="${listData.length}"`
                + ` data-list-start="0"`;
            // Embed full data in a JSON script tag (UI only mounts fixed pool rows).
            var listDataScript = "";
            try {
                var listJson = JSON.stringify(listData);
                // Keep payload bounded (~data cap * modest item size)
                if (listJson && listJson.length < 800000) {
                    listDataScript = `<script type="application/json" class="chat-ui-list-data">${listJson.replace(/</g, "\\u003c")}</script>`;
                }
            } catch (eListData) { listDataScript = ""; }
            var listStyle = a.styleAttr || "";
            if (listNeedScroll) {
                // Fixed box (height+max-height) so content never reflows the scroller
                listStyle = (listStyle ? listStyle + ";" : "")
                    + "max-height:" + listMaxH + "px;height:" + listMaxH + "px";
            }
            // phantom = sole in-flow scroll height; viewport nested inside (absolute)
            var listPhantomH = listData.length * listRh;
            inner = listDataScript
                + `<div class="chat-ui-list-phantom" style="height:${listPhantomH}px">`
                + `<div class="chat-ui-list-viewport" style="transform:translateY(0)">`;
            for (i = 0; i < listPool; i++) {
                if (i < listData.length) {
                    inner += chatUiListItemHtml(listData[i], i, listSelectable);
                } else {
                    var emptyHtml = chatUiListItemHtml({ text: "" }, i, listSelectable);
                    inner += emptyHtml.replace("<div ", '<div style="display:none" ');
                }
            }
            inner += `</div></div>`;
            return chatUiOpenTag("div", a.className, listStyle, listExtra)
                + inner + "</div>";
        }
        case "table": {
            // UI/data separation: fixed tbody row pool; full rows in JSON script.
            var tableSelectable = !!(node && (node.selectable === true
                || (node.id != null && String(node.id) !== "")));
            var tRows = chatUiCapListData(Array.isArray(node.rows) ? node.rows
                : (Array.isArray(node.items) ? node.items : []));
            var tCols = chatUiResolveTableCols(
                Array.isArray(node.columns) ? node.columns : [], tRows);
            var tRh = chatUiTableRowHeight(node);
            var tPool = CHAT_UI_LIST_VIEWPORT_ROWS;
            var tNeedScroll = tRows.length > tPool;
            var tMaxH = tPool * tRh + 28;
            a = chatUiNodeAttrs(node, "chat-ui-table-wrap chat-ui-table--virtual"
                + (tableSelectable ? " chat-ui-table--selectable" : "")
                + (tNeedScroll ? " chat-ui-table--scroll" : ""));
            var tExtra = a.extra
                + ` data-row-height="${tRh}"`
                + ` data-table-total="${tRows.length}"`
                + ` data-table-start="0"`;
            try {
                tExtra += ` data-columns="${esc(JSON.stringify(tCols.map(function (c) {
                    return { key: c.key, label: c.label };
                })).slice(0, 4000))}"`;
            } catch (eCols) { /* ignore */ }
            var tDataScript = "";
            try {
                var tJson = JSON.stringify({ columns: tCols.map(function (c) {
                    return { key: c.key, label: c.label };
                }), rows: tRows });
                if (tJson && tJson.length < 800000) {
                    tDataScript = `<script type="application/json" class="chat-ui-table-data">${tJson.replace(/</g, "\\u003c")}</script>`;
                }
            } catch (eTd) { tDataScript = ""; }
            var tStyle = a.styleAttr || "";
            // head
            var theadHtml = "<thead><tr>";
            for (i = 0; i < tCols.length; i++) {
                theadHtml += `<th>${esc(tCols[i].label || "")}</th>`;
            }
            theadHtml += "</tr></thead>";
            // fixed pool body + spacers
            var tbodyHtml = "<tbody>"
                + `<tr class="chat-ui-table-spacer-top" aria-hidden="true"><td colspan="${tCols.length}" style="padding:0;border:0;height:0"></td></tr>`;
            for (i = 0; i < tPool; i++) {
                if (i < tRows.length) {
                    var row = tRows[i];
                    var rkey = chatUiTableRowKey(row);
                    var trCls = "chat-ui-table-row"
                        + (tableSelectable ? " chat-ui-table-row--clickable" : "");
                    var trEx = ` data-table-index="${i}" style="height:${tRh}px"`;
                    if (tableSelectable) {
                        trEx += ` role="button" tabindex="0"`;
                        if (rkey) trEx += ` data-table-key="${esc(rkey)}"`;
                    }
                    tbodyHtml += `<tr class="${trCls}"${trEx}>`;
                    for (var tj = 0; tj < tCols.length; tj++) {
                        tCols[tj]._i = tj;
                        tbodyHtml += `<td>${esc(chatUiTableCellText(row, tCols[tj]))}</td>`;
                    }
                    tbodyHtml += "</tr>";
                } else {
                    tbodyHtml += `<tr class="chat-ui-table-row" style="display:none">`;
                    for (var tj2 = 0; tj2 < tCols.length; tj2++) tbodyHtml += "<td></td>";
                    tbodyHtml += "</tr>";
                }
            }
            var tBot = Math.max(0, (tRows.length - tPool) * tRh);
            tbodyHtml += `<tr class="chat-ui-table-spacer-bottom" aria-hidden="true"><td colspan="${tCols.length}" style="padding:0;border:0;height:${tBot}px"></td></tr></tbody>`;
            var scrollStyle = tNeedScroll ? ` style="max-height:${tMaxH}px"` : "";
            return chatUiOpenTag("div", a.className, tStyle, tExtra)
                + tDataScript
                + `<div class="chat-ui-table-scroll"${scrollStyle}>`
                + `<table class="chat-ui-table">${theadHtml}${tbodyHtml}</table>`
                + `</div></div>`;
        }
        case "tabs": {
            a = chatUiNodeAttrs(node, "chat-ui-tabs");
            var tabItems = Array.isArray(node.tabs) ? node.tabs
                : (Array.isArray(node.items) ? node.items : []);
            var activeKey = node.value != null ? String(node.value)
                : (node.active != null ? String(node.active) : "");
            var tabBtns = "";
            var tabPanels = "";
            var firstKey = "";
            for (i = 0; i < Math.min(tabItems.length, 12); i++) {
                it = tabItems[i];
                if (!it || typeof it !== "object") continue;
                var tKey = it.key != null ? String(it.key)
                    : (it.id != null ? String(it.id) : String(i));
                if (!firstKey) firstKey = tKey;
                var tLabel = it.label != null ? String(it.label)
                    : (it.title != null ? String(it.title)
                        : (it.text != null ? String(it.text) : tKey));
                var isActive = activeKey !== "" ? (tKey === activeKey) : (i === 0);
                tabBtns += `<button type="button" class="chat-ui-tab${isActive ? " chat-ui-tab--active" : ""}"`
                    + ` data-tab-key="${esc(tKey)}" role="tab" aria-selected="${isActive ? "true" : "false"}">`
                    + esc(tLabel) + `</button>`;
                var panelInner = "";
                if (it.body && typeof it.body === "object") {
                    var pctx = { depth: ctx.depth + 1, count: ctx.count };
                    panelInner = renderNode(it.body, pctx);
                    ctx.count = pctx.count;
                } else if (Array.isArray(it.children)) {
                    panelInner = chatUiRenderChildren(it.children, ctx);
                } else if (it.text != null) {
                    panelInner = `<div class="chat-ui-text">${esc(String(it.text))}</div>`;
                }
                tabPanels += `<div class="chat-ui-tab-panel${isActive ? " chat-ui-tab-panel--active" : ""}"`
                    + ` data-tab-key="${esc(tKey)}" role="tabpanel"${isActive ? "" : " hidden"}>`
                    + panelInner + `</div>`;
            }
            if (activeKey === "" && firstKey) activeKey = firstKey;
            return chatUiOpenTag("div", a.className, a.styleAttr,
                a.extra + ` data-active-tab="${esc(activeKey)}"`)
                + `<div class="chat-ui-tab-list" role="tablist">${tabBtns}</div>`
                + `<div class="chat-ui-tab-panels">${tabPanels}</div></div>`;
        }
        case "button_group": {
            a = chatUiNodeAttrs(node, "chat-ui-button-group", { gap: node.gap != null ? node.gap : 8 });
            // buttons[] shorthand → children of type button
            var bgChildren = node.children;
            if ((!Array.isArray(bgChildren) || !bgChildren.length) && Array.isArray(node.buttons)) {
                bgChildren = node.buttons.map(function (b) {
                    if (!b || typeof b !== "object") return null;
                    if (b.type) return b;
                    var nb = {};
                    for (var bk in b) {
                        if (Object.prototype.hasOwnProperty.call(b, bk)) nb[bk] = b[bk];
                    }
                    nb.type = "button";
                    return nb;
                }).filter(Boolean);
            }
            inner = chatUiRenderChildren(bgChildren, ctx);
            return chatUiOpenTag("div", a.className, a.styleAttr, a.extra) + inner + "</div>";
        }
        case "button": {
            variant = node.variant || "secondary";
            if (variant !== "primary" && variant !== "secondary" && variant !== "danger" && variant !== "ghost") {
                variant = "secondary";
            }
            var loading = !!node.loading;
            a = chatUiNodeAttrs(node, "chat-ui-btn chat-ui-btn-" + variant
                + (loading ? " chat-ui-btn--loading" : ""));
            var btnExtra = a.extra + ` type="button"`;
            if (node.disabled || loading) btnExtra += " disabled";
            if (loading) btnExtra += ` aria-busy="true"`;
            // confirm on node, or nested under action.confirm (Action shorthand)
            var confirmMsg = node.confirm;
            if (confirmMsg == null && node.action && typeof node.action === "object" && node.action.confirm) {
                confirmMsg = node.action.confirm;
            }
            if (confirmMsg) btnExtra += ` data-confirm="${esc(confirmMsg)}"`;
            // Mark that this button carries a structured action (debug / future client-only)
            if (node.action && typeof node.action === "object" && node.action.type) {
                btnExtra += ` data-action-type="${esc(String(node.action.type))}"`;
            }
            var btnText = esc(node.text != null ? node.text : "");
            if (loading) {
                btnText = `<span class="chat-ui-btn-spinner" aria-hidden="true"></span>`
                    + `<span class="chat-ui-btn-label">${btnText}</span>`;
            }
            return chatUiOpenTag("button", a.className, a.styleAttr, btnExtra)
                + btnText + "</button>";
        }
        case "link": {
            a = chatUiNodeAttrs(node, "chat-ui-link");
            var href = node.href != null ? String(node.href) : "";
            // Only allow http(s) or relative paths
            if (!/^https:\/\//i.test(href) && href.charAt(0) !== "/" && !/^[a-zA-Z0-9_./@%+-]+$/.test(href)) {
                href = "";
            }
            if (/^javascript:/i.test(href) || /^file:/i.test(href)) href = "";
            var linkExtra = a.extra;
            if (href) {
                linkExtra += ` href="${esc(href)}" target="_blank" rel="noopener noreferrer"`;
            }
            return chatUiOpenTag(href ? "a" : "span", a.className, a.styleAttr, linkExtra)
                + esc(node.text != null ? node.text : href) + (href ? "</a>" : "</span>");
        }
        case "textfield":
        case "textarea":
        case "date": {
            var fieldType = type === "date" ? "date" : type;
            a = chatUiNodeAttrs(node, "chat-ui-" + (fieldType === "date" ? "date" : fieldType)
                + (fieldType === "date" ? " chat-ui-textfield" : ""));
            var valStr = node.text != null ? node.text : (node.value != null ? node.value : "");
            var ph = node.placeholder != null ? ` placeholder="${esc(node.placeholder)}"` : "";
            var ro = "";
            if (node.disabled) ro += " disabled";
            if (node.readonly) ro += " readonly";
            if (fieldType === "textarea") {
                var rows = chatUiClampNum(node.rows != null ? node.rows : 3, 1, 30, 3);
                return chatUiOpenTag("textarea", a.className, a.styleAttr, a.extra + ph + ro + ` rows="${rows}"`)
                    + esc(valStr) + "</textarea>";
            }
            // date node: input mode date|time|datetime-local (default date)
            // textfield: input / inputType / input_type whitelist
            var inp;
            if (type === "date") {
                inp = node.input != null ? String(node.input)
                    : (node.inputType != null ? String(node.inputType)
                        : (node.input_type != null ? String(node.input_type) : "date"));
                inp = inp.toLowerCase();
                if (inp === "datetime") inp = "datetime-local";
                if (!CHAT_UI_DATE_INPUTS[inp]) inp = "date";
            } else {
                inp = node.input != null ? String(node.input)
                    : (node.inputType != null ? String(node.inputType)
                        : (node.input_type != null ? String(node.input_type) : "text"));
                inp = inp.toLowerCase();
                if (!CHAT_UI_TEXTFIELD_INPUTS[inp]) inp = "text";
            }
            return chatUiOpenTag("input", a.className, a.styleAttr,
                a.extra + ph + ro + ` type="${esc(inp)}" value="${esc(valStr)}"` + " /");
        }
        case "select": {
            var multi = !!(node.multiple || node.multi);
            a = chatUiNodeAttrs(node, "chat-ui-select" + (multi ? " chat-ui-select--multiple" : ""));
            items = Array.isArray(node.options) ? node.options : (Array.isArray(node.items) ? node.items : []);
            // value: string, or array when multiple
            var selSet = {};
            if (multi && Array.isArray(node.value)) {
                for (i = 0; i < node.value.length; i++) selSet[String(node.value[i])] = 1;
            } else if (multi && Array.isArray(node.values)) {
                for (i = 0; i < node.values.length; i++) selSet[String(node.values[i])] = 1;
            } else {
                var selOne = node.value != null ? String(node.value)
                    : (node.text != null ? String(node.text) : "");
                if (selOne !== "") selSet[selOne] = 1;
            }
            inner = "";
            for (i = 0; i < Math.min(items.length, 40); i++) {
                it = items[i];
                var optVal = "";
                var optLabel = "";
                if (it != null && typeof it === "object") {
                    optVal = it.value != null ? String(it.value) : (it.id != null ? String(it.id) : "");
                    optLabel = it.label != null ? String(it.label) : (it.text != null ? String(it.text) : optVal);
                } else {
                    optVal = String(it);
                    optLabel = optVal;
                }
                inner += `<option value="${esc(optVal)}"${selSet[optVal] ? " selected" : ""}>${esc(optLabel)}</option>`;
            }
            var sizeAttr = multi
                ? ` size="${chatUiClampNum(node.size != null ? node.size : Math.min(items.length || 3, 8), 2, 12, 4)}"`
                : "";
            var selExtra = a.extra + (node.disabled ? " disabled" : "")
                + (multi ? " multiple" : "") + sizeAttr;
            return chatUiOpenTag("select", a.className, a.styleAttr, selExtra)
                + inner + "</select>";
        }
        case "checkbox": {
            a = chatUiNodeAttrs(node, "chat-ui-checkbox");
            var checked = node.checked || node.value === true ? " checked" : "";
            var cbDis = node.disabled ? " disabled" : "";
            return chatUiOpenTag("label", a.className, a.styleAttr, a.extra)
                + `<input type="checkbox"${cbDis}${checked} />`
                + `<span class="chat-ui-checkbox-label">${esc(node.text != null ? node.text : (node.label != null ? node.label : ""))}</span>`
                + "</label>";
        }
        default:
            return "";
    }
}

/**
 * Remove only extra root-level closing braces / escaped whitespace after a
 * complete UI JSON root. Strings and nested structures are not modified.
 */
function trimUiSchemaRootTail(src) {
    var t = String(src == null ? "" : src).trim();
    var depth = 0, inStr = false, escC = false;
    for (var i = 0; i < t.length; i++) {
        var c = t.charAt(i);
        if (inStr) {
            if (escC) { escC = false; continue; }
            if (c === "\\") { escC = true; continue; }
            if (c === "\"") inStr = false;
            continue;
        }
        if (c === "\"") { inStr = true; continue; }
        if (c === "{" || c === "[") { depth++; continue; }
        if (c === "}" || c === "]") {
            depth--;
            if (depth === 0) {
                var tail = t.slice(i + 1);
                if (/^(?:\s|\\[nrt]|})*$/.test(tail)) return t.slice(0, i + 1);
                return t;
            }
        }
    }
    return t;
}

/**
 * Light repair for UI fence JSON only: trailing commas + missing root `}`
 * (common model mistakes). Does not invent keys.
 */
function repairUiSchemaJsonText(src) {
    if (src == null) return "";
    var t = String(src).replace(/^\uFEFF/, "").trim();
    if (!t) return t;
    t = trimUiSchemaRootTail(t);
    t = t.replace(/,(\s*[}\]])/g, "$1");
    // Escape raw control chars inside strings (common in runtime snippets) while
    // keeping the existing missing-brace repair scoped to explicit UI schemas.
    var out = "";
    var depth = 0;
    var inStr = false;
    var escC = false;
    var changed = false;
    for (var i = 0; i < t.length; i++) {
        var c = t.charAt(i);
        if (inStr) {
            if (escC) { out += c; escC = false; continue; }
            if (c === "\\") { out += c; escC = true; continue; }
            if (c === "\"") { out += c; inStr = false; continue; }
            if (c === "\n") { out += "\\n"; changed = true; continue; }
            if (c === "\r") { out += "\\r"; changed = true; continue; }
            if (c === "\t") { out += "\\t"; changed = true; continue; }
            out += c;
            continue;
        }
        out += c;
        if (c === "\"") { inStr = true; continue; }
        if (c === "{") depth++;
        else if (c === "}") depth = Math.max(0, depth - 1);
    }
    if (!inStr && depth > 0 && depth <= 8) {
        out += new Array(depth + 1).join("}");
        changed = true;
    }
    return changed ? out : t;
}

function parseUiSchemaJson(src) {
    var t = src == null ? "" : String(src).trim();
    if (!t) return null;
    try { return JSON.parse(t); } catch (e0) { /* repair */ }
    // Some model fences append escaped whitespace after the closed root object.
    // Strip only \n/\r/\t outside the JSON root; never alter string contents.
    var escapedTail = t.replace(/(?:\\[nrt])+$/, "");
    if (escapedTail !== t) {
        try { return JSON.parse(escapedTail); } catch (eTail) { /* continue repair */ }
        t = escapedTail;
    }
    var fixed = repairUiSchemaJsonText(t);
    if (fixed === t) return null;
    try { return JSON.parse(fixed); } catch (e1) { return null; }
}

/** Hoist envelope fields models often nest under body (runtime, strip). */
function normalizeUiEnvelopeShape(obj) {
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) return obj;
    var body = obj.body;
    if (!body || typeof body !== "object" || Array.isArray(body)) return obj;
    // runtime belongs on envelope, not body node
    if (obj.runtime == null && body.runtime != null) {
        obj.runtime = body.runtime;
        try { delete body.runtime; } catch (e) { body.runtime = undefined; }
    }
    // strip.subtitle → strip.path (path is what the strip renderer shows)
    if (obj.strip && typeof obj.strip === "object" && !Array.isArray(obj.strip)) {
        if (obj.strip.path == null && obj.strip.subtitle != null) {
            obj.strip.path = obj.strip.subtitle;
        }
    }
    return obj;
}

/**
 * Extract ui schema from:
 * - { ui: {...} } / { cell: {...} }
 * - bare tree { type, children } / { body: { type, ... } } (version field ignored)
 * - bare legacy flat { icon, label, ... }
 * String payloads: light JSON repair (trailing commas / missing braces) then parse.
 */
function extractUiSchema(payload) {
    if (payload == null) return null;
    let obj = payload;
    if (typeof payload === "string") {
        obj = parseUiSchemaJson(payload);
        if (!obj) return null;
    }
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) return null;
    obj = normalizeUiEnvelopeShape(obj);
    if (obj.ui && typeof obj.ui === "object" && !Array.isArray(obj.ui)) {
        return { ui: normalizeUiEnvelopeShape(obj.ui), root: obj };
    }
    if (obj.cell && typeof obj.cell === "object" && !Array.isArray(obj.cell)) {
        return { ui: normalizeUiEnvelopeShape(obj.cell), root: obj };
    }
    // tree bare root or envelope (ignore version; structure only)
    if (isComponentType(obj.type)
        || (obj.body && typeof obj.body === "object" && !Array.isArray(obj.body)
            && isComponentType(obj.body.type))) {
        return { ui: obj, root: obj };
    }
    // legacy flat fields
    if (hasV1Fields(obj)) {
        return { ui: obj, root: obj };
    }
    return null;
}

/** Render tree normalized card (strip + body). */
function renderTreeChatUiCard(norm) {
    if (!norm || norm.form !== "tree") return null;
    var stripHtml = null;
    if (norm.strip && typeof norm.strip === "object") {
        var st = norm.strip;
        if (st.icon != null || st.label != null || st.path != null || st.meta != null
            || st.subtitle != null || st.badge != null) {
            stripHtml = formatToolCallFromUi(st, null);
        }
    }
    var bodyHtml = "";
    if (norm.body) {
        bodyHtml = renderNode(norm.body, { depth: 0, count: 0 });
    }
    if (!stripHtml && !bodyHtml) return null;

    var classes = "chat-ui-card chat-ui-card--tree";
    if (norm.outdated) classes += " chat-ui-card--outdated";
    if (norm.broken) classes += " chat-ui-card--broken";
    if (norm.persistent) classes += " chat-ui-card--persistent";

    var cardStyle = "";
    if (norm.width && norm.width !== "auto") {
        if (norm.width === "full") classes += " chat-ui-width-full";
        else cardStyle += "width:" + norm.width + ";";
    }
    if (norm.maxWidth) cardStyle += "max-width:" + norm.maxWidth + ";";

    var extra = "";
    if (norm.id) extra += ` data-ui-id="${_toolEsc(norm.id)}"`;
    if (norm.outdated) extra += ` data-ui-state="outdated"`;
    else if (norm.broken) extra += ` data-ui-state="broken"`;
    else extra += ` data-ui-state="active"`;
    if (norm.persistent) extra += ` data-ui-persistent="1"`;
    if (norm.broken && norm.broken_error) {
        extra += ` data-ui-broken-error="${_toolEsc(norm.broken_error)}"`;
        extra += ` title="${_toolEsc("Broken: " + norm.broken_error)}"`;
    }
    if (cardStyle) extra += ` style="${_toolEsc(cardStyle)}"`;

    var html = `<div class="${classes}"${extra}>`;
    if (stripHtml) {
        html += `<div class="chat-ui-card-strip">${stripHtml}</div>`;
    }
    if (bodyHtml) {
        var bodyCls = "chat-ui-card-body";
        if (!stripHtml) bodyCls += " chat-ui-card-body--solo";
        // Envelope flush:true → no body chrome padding (edge-to-edge body, e.g. webview)
        if (norm.flush) bodyCls += " chat-ui-card-body--flush";
        html += `<div class="${bodyCls}">${bodyHtml}</div>`;
    }
    if (norm.broken && norm.broken_error) {
        html += `<div class="chat-ui-broken-banner" role="alert">${_toolEsc(norm.broken_error)}</div>`;
    }
    html += `</div>`;
    return html;
}

/**
 * Render a standalone chat card for assistant markdown (or whole-message JSON).
 * Supports tree layout and legacy flat strip.
 * @param {string|object} payload
 * @param {{messageId?:string}=} opts
 * @returns {string|null}
 */
function renderChatUiCard(payload, opts) {
    const extracted = extractUiSchema(payload);
    if (!extracted) return null;
    const norm = normalizeUi(extracted.ui, opts || {});
    if (!norm) return null;

    if (norm.form === "tree") {
        return renderTreeChatUiCard(norm);
    }

    // legacy flat path (unchanged behavior)
    const ui = norm.flat;
    const strip = formatToolCallFromUi(ui, null);
    if (!strip) return null;
    const detail = formatToolResultFromUi(ui, extracted.root);
    let html = `<div class="chat-ui-card"`;
    if (norm.id) html += ` data-ui-id="${_toolEsc(norm.id)}"`;
    html += `>`;
    html += `<div class="chat-ui-card-strip">${strip}</div>`;
    if (detail) {
        html += `<div class="chat-ui-card-body">${detail}</div>`;
    }
    html += `</div>`;
    return html;
}

/**
 * Tool result with interactive tree Chat UI (body / bare component) → full card HTML
 * for inline mount. Returns null for strip-only / flat cells (keep tool popup).
 */
function tryRenderToolTreeCard(resultContent) {
    if (resultContent == null || resultContent === "") return null;
    var extracted = null;
    try {
        extracted = extractUiSchema(resultContent);
    } catch (eExt) {
        return null;
    }
    if (!extracted || !extracted.ui) return null;
    var ui = extracted.ui;
    var body = ui.body;
    var isTree = (body && typeof body === "object" && !Array.isArray(body)
            && isComponentType(body.type))
        || isComponentType(ui.type);
    if (!isTree) return null;
    return renderChatUiCard(ui);
}

/**
 * Per-conversation card registry: same ui.id keeps one active mount;
 * earlier mounts become outdated (no history delete).
 */
function createCardRegistry() {
    var byId = Object.create(null);
    var all = [];

    function disableControls(el) {
        try {
            var ctrls = el.querySelectorAll("button, input, textarea, select");
            for (var i = 0; i < ctrls.length; i++) {
                ctrls[i].disabled = true;
                ctrls[i].setAttribute("tabindex", "-1");
            }
        } catch (e) { /* ignore */ }
    }

    /** Always-visible runtime error line on the card. */
    function ensureBrokenBanner(el, errMsg) {
        if (!el || !el.querySelector) return;
        var msg = errMsg != null ? String(errMsg) : "";
        var ban = el.querySelector(".chat-ui-broken-banner");
        if (!msg) {
            if (ban && ban.parentNode) ban.parentNode.removeChild(ban);
            return;
        }
        if (!ban) {
            ban = document.createElement("div");
            ban.className = "chat-ui-broken-banner";
            ban.setAttribute("role", "alert");
            el.appendChild(ban);
        }
        ban.textContent = msg;
    }

    function markOutdated(el) {
        if (!el || !el.classList) return;
        el.classList.add("chat-ui-card--outdated");
        el.setAttribute("data-ui-state", "outdated");
        disableControls(el);
    }

    /** Runtime Lua error: freeze card, no further ui_event; show error banner. */
    function markBroken(el, errMsg) {
        if (!el || !el.classList) return;
        el.classList.add("chat-ui-card--broken");
        el.setAttribute("data-ui-state", "broken");
        if (errMsg != null && String(errMsg) !== "") {
            el.setAttribute("data-ui-broken-error", String(errMsg));
            el.setAttribute("title", "Broken: " + String(errMsg));
            ensureBrokenBanner(el, errMsg);
        }
        disableControls(el);
    }

    return {
        /** Register a mounted card element; supersedes previous same id. */
        register: function (el, id) {
            if (!el) return null;
            var key = id != null ? String(id).trim() : "";
            if (!key) key = el.getAttribute("data-ui-id") || "";
            if (!key) return null;
            var prev = byId[key];
            if (prev && prev !== el) {
                markOutdated(prev);
            }
            byId[key] = el;
            if (all.indexOf(el) === -1) all.push(el);
            el.setAttribute("data-ui-id", key);
            if (el.classList.contains("chat-ui-card--broken")) {
                el.setAttribute("data-ui-state", "broken");
                disableControls(el);
                var be = el.getAttribute("data-ui-broken-error");
                if (be) ensureBrokenBanner(el, be);
            } else if (!el.classList.contains("chat-ui-card--outdated")) {
                el.setAttribute("data-ui-state", "active");
            }
            return el;
        },
        get: function (id) {
            if (id == null) return null;
            return byId[String(id)] || null;
        },
        markOutdated: markOutdated,
        markBroken: markBroken,
        /** Mark every registered mount outdated (clear / rollback / dispose). */
        markAllOutdated: function () {
            for (var i = 0; i < all.length; i++) markOutdated(all[i]);
            byId = Object.create(null);
            all = [];
        },
        /** Drop handles without touching DOM (after container.innerHTML wipe). */
        reset: function () {
            byId = Object.create(null);
            all = [];
        },
        /**
         * Scan container for .chat-ui-card[data-ui-id] oldest→newest;
         * last occurrence of each id stays active.
         */
        bindContainer: function (container) {
            this.reset();
            if (!container || !container.querySelectorAll) return;
            var cards = container.querySelectorAll(".chat-ui-card[data-ui-id]");
            for (var i = 0; i < cards.length; i++) {
                this.register(cards[i], cards[i].getAttribute("data-ui-id"));
            }
            // Virtual list/table: load data script + bind scroll (UI pool is fixed).
            if (typeof chatUiHydrateLists === "function") chatUiHydrateLists(container);
            if (typeof chatUiHydrateTables === "function") chatUiHydrateTables(container);
            if (typeof chatUiHydrateCharts === "function") chatUiHydrateCharts(container);
        },
        ids: function () {
            return Object.keys(byId);
        },
        size: function () {
            return Object.keys(byId).length;
        }
    };
}

/* ── Client event queue + ui_patch apply (P1) ───────────────────────────── */

var CHAT_UI_CHANGE_THROTTLE_MS = 1000;

/** Shared transport for Widget event batches. Hosts differ only in the
 * response/patch adapter and in which channel receives the broadcast. */
function sendWidgetEventBatch(url, payload, onResult, onError) {
    if (typeof url !== "string" || !url || !payload || payload.type !== "ui_event_batch") return false;
    fetch(url, {
        method: "POST",
        headers: {"Content-Type": "application/json; charset=utf-8"},
        body: JSON.stringify({ events: payload.events || [] }),
        credentials: "same-origin",
    }).then(async function (r) {
        var data = null;
        try { data = JSON.parse(await r.text()); } catch (_) { data = null; }
        if (typeof onResult === "function") onResult(data, r);
    }).catch(function (err) {
        if (typeof onError === "function") onError(err);
    });
    return true;
}

/**
 * Per-conversation UI event bus:
 * - coalesce onchange per card_id+node_id
 * - throttle ~1s; flush on button click (changes first, click last)
 * - applyUiPatch skips focused / queued editors unless force
 *
 * opts.send(payload) — required; typically chatConn.send
 * opts.registry — optional CardRegistry (skip outdated/broken cards)
 */
function createUiEventBus(opts) {
    opts = opts || {};
    var sendFn = opts.send;
    var registry = opts.registry || null;
    var throttleMs = opts.throttleMs != null ? opts.throttleMs : CHAT_UI_CHANGE_THROTTLE_MS;
    // queues[cardId] = { order: [nodeId...], map: {nodeId: value}, timer }
    var queues = Object.create(null);
    var rootEl = null;
    var bound = false;

    function isInactiveCard(cardEl) {
        if (!cardEl) return true;
        if (cardEl.classList.contains("chat-ui-card--outdated")) return true;
        if (cardEl.classList.contains("chat-ui-card--broken")) return true;
        var st = cardEl.getAttribute("data-ui-state");
        if (st === "outdated" || st === "broken") return true;
        return false;
    }

    /** Only handle cards owned by this bus's registry (element identity).
     *  Prevents chat document-level bus from stealing Widgets preview clicks
     *  (and double-firing when the same ui.id is mounted in two places). */
    function ownsCard(cardEl) {
        if (!cardEl) return false;
        if (!registry || typeof registry.get !== "function") return true;
        var id = cardEl.getAttribute("data-ui-id") || "";
        if (!id) return false;
        return registry.get(id) === cardEl;
    }

    function cardIdOf(el) {
        var card = el && el.closest ? el.closest(".chat-ui-card[data-ui-id]") : null;
        if (!card || isInactiveCard(card) || !ownsCard(card)) return null;
        return card.getAttribute("data-ui-id") || null;
    }

    function nodeIdOf(el) {
        if (!el) return null;
        var withId = el.closest ? el.closest("[data-node-id]") : null;
        if (!withId) return null;
        var id = withId.getAttribute("data-node-id");
        return id && String(id) !== "" ? String(id) : null;
    }

    function ensureQueue(cardId) {
        if (!queues[cardId]) {
            queues[cardId] = { order: [], map: Object.create(null), timer: null };
        }
        return queues[cardId];
    }

    function clearTimer(q) {
        if (q && q.timer) {
            clearTimeout(q.timer);
            q.timer = null;
        }
    }

    function scheduleFlush(cardId) {
        var q = queues[cardId];
        if (!q) return;
        clearTimer(q);
        q.timer = setTimeout(function () {
            q.timer = null;
            flushCard(cardId, null);
        }, throttleMs);
    }

    function queueChange(cardId, nodeId, value) {
        if (!cardId || !nodeId) return;
        var q = ensureQueue(cardId);
        if (!(nodeId in q.map)) q.order.push(nodeId);
        q.map[nodeId] = value;
        scheduleFlush(cardId);
    }

    function takeQueuedEvents(cardId) {
        var q = queues[cardId];
        if (!q) return [];
        clearTimer(q);
        var events = [];
        for (var i = 0; i < q.order.length; i++) {
            var nid = q.order[i];
            events.push({ node_id: nid, event: "change", value: q.map[nid] });
        }
        q.order = [];
        q.map = Object.create(null);
        return events;
    }

    function flushCard(cardId, clickEvent) {
        if (!cardId) return false;
        if (registry && typeof registry.get === "function") {
            var el = registry.get(cardId);
            // Not in this registry → another bus owns the mount (e.g. preview vs chat).
            if (!el) return false;
            if (isInactiveCard(el)) {
                // Drop queue for outdated/broken card
                if (queues[cardId]) {
                    clearTimer(queues[cardId]);
                    delete queues[cardId];
                }
                return false;
            }
        }
        var events = takeQueuedEvents(cardId);
        if (clickEvent) events.push(clickEvent);
        if (!events.length) return false;
        if (typeof sendFn !== "function") return false;
        return !!sendFn({
            type: "ui_event_batch",
            card_id: cardId,
            events: events
        });
    }

    function readControlValue(el) {
        if (!el) return null;
        var tag = (el.tagName || "").toLowerCase();
        if (tag === "input") {
            if (el.type === "checkbox") return !!el.checked;
            return el.value;
        }
        if (tag === "textarea") return el.value;
        if (tag === "select") {
            if (el.multiple) {
                var vals = [];
                for (var si = 0; si < el.options.length; si++) {
                    if (el.options[si].selected) vals.push(el.options[si].value);
                }
                return vals;
            }
            return el.value;
        }
        return null;
    }

    function onInput(e) {
        var t = e.target;
        if (!t) return;
        var tag = (t.tagName || "").toLowerCase();
        if (tag !== "input" && tag !== "textarea" && tag !== "select") return;
        if (tag === "input" && t.type === "checkbox") return; // handled on change
        // multi-select: prefer change event (input is noisy / incomplete on some browsers)
        if (tag === "select" && t.multiple) return;
        var cardId = cardIdOf(t);
        var nodeId = nodeIdOf(t);
        if (!cardId || !nodeId) return;
        queueChange(cardId, nodeId, readControlValue(t));
    }

    function onChange(e) {
        var t = e.target;
        if (!t) return;
        var tag = (t.tagName || "").toLowerCase();
        if (tag !== "select" && !(tag === "input" && t.type === "checkbox")
            && !(tag === "input" && (t.type === "date" || t.type === "time" || t.type === "datetime-local"))) {
            return;
        }
        var cardId = cardIdOf(t);
        var nodeId = nodeIdOf(t);
        if (!cardId || !nodeId) return;
        queueChange(cardId, nodeId, readControlValue(t));
    }

    function fireListItemClick(listItem, e) {
        if (!listItem) return false;
        var listEl = listItem.closest(".chat-ui-list[data-node-id]");
        var listCard = listItem.closest(".chat-ui-card[data-ui-id]");
        if (!listEl || !listCard || isInactiveCard(listCard) || !ownsCard(listCard)) return false;
        // Drag-to-scroll: suppress the click that ends a drag gesture
        if (listEl._chatUiListSuppressClick) return false;
        var listCardId = listCard.getAttribute("data-ui-id");
        var listNodeId = listEl.getAttribute("data-node-id");
        if (!listCardId || !listNodeId) return false;
        if (e && e.preventDefault) e.preventDefault();
        var idx = parseInt(listItem.getAttribute("data-list-index"), 10);
        if (!isFinite(idx) || idx < 0) idx = 0;
        var rowKey = listItem.getAttribute("data-list-key") || "";
        var rowText = "";
        var te = listItem.querySelector(".chat-ui-list-text");
        if (te) rowText = te.textContent || "";
        flushCard(listCardId, {
            node_id: listNodeId,
            event: "click",
            value: { index: idx, key: rowKey, text: rowText }
        });
        return true;
    }

    function fireTableRowClick(row, e) {
        if (!row) return false;
        var tableWrap = row.closest(".chat-ui-table-wrap[data-node-id], .chat-ui-table[data-node-id]");
        // node id is on wrap (render); fall back to closest wrap with data-node-id
        if (!tableWrap) tableWrap = row.closest("[data-node-id].chat-ui-table-wrap");
        if (!tableWrap) {
            var tbl = row.closest("table.chat-ui-table");
            if (tbl) tableWrap = tbl.closest("[data-node-id]");
        }
        var listCard = row.closest(".chat-ui-card[data-ui-id]");
        if (!tableWrap || !listCard || isInactiveCard(listCard) || !ownsCard(listCard)) return false;
        var listCardId = listCard.getAttribute("data-ui-id");
        var listNodeId = tableWrap.getAttribute("data-node-id");
        if (!listCardId || !listNodeId) return false;
        if (e && e.preventDefault) e.preventDefault();
        var idx = parseInt(row.getAttribute("data-table-index"), 10);
        if (!isFinite(idx) || idx < 0) idx = 0;
        var rowKey = row.getAttribute("data-table-key") || "";
        var cells = [];
        var tds = row.querySelectorAll("td");
        for (var ci = 0; ci < tds.length; ci++) cells.push(tds[ci].textContent || "");
        flushCard(listCardId, {
            node_id: listNodeId,
            event: "click",
            value: { index: idx, key: rowKey, cells: cells, text: cells.join(" | ") }
        });
        return true;
    }

    function activateTab(tabsEl, key, e) {
        if (!tabsEl || key == null) return false;
        var card = tabsEl.closest(".chat-ui-card[data-ui-id]");
        if (!card || isInactiveCard(card)) return false;
        var cardId = card.getAttribute("data-ui-id");
        var nodeId = tabsEl.getAttribute("data-node-id");
        key = String(key);
        tabsEl.setAttribute("data-active-tab", key);
        var tabs = tabsEl.querySelectorAll(".chat-ui-tab");
        var panels = tabsEl.querySelectorAll(".chat-ui-tab-panel");
        var i, k;
        for (i = 0; i < tabs.length; i++) {
            k = tabs[i].getAttribute("data-tab-key") || "";
            if (k === key) {
                tabs[i].classList.add("chat-ui-tab--active");
                tabs[i].setAttribute("aria-selected", "true");
            } else {
                tabs[i].classList.remove("chat-ui-tab--active");
                tabs[i].setAttribute("aria-selected", "false");
            }
        }
        for (i = 0; i < panels.length; i++) {
            k = panels[i].getAttribute("data-tab-key") || "";
            if (k === key) {
                panels[i].classList.add("chat-ui-tab-panel--active");
                panels[i].removeAttribute("hidden");
            } else {
                panels[i].classList.remove("chat-ui-tab-panel--active");
                panels[i].setAttribute("hidden", "");
            }
        }
        if (nodeId && cardId) {
            // Immediate change (tab switch) — also notify runtime onchange
            if (e && e.preventDefault) e.preventDefault();
            flushCard(cardId, { node_id: nodeId, event: "change", value: key });
        }
        return true;
    }

    function fireChartHitClick(hit, e) {
        if (!hit) return false;
        var chartEl = hit.closest(".chat-ui-chart[data-node-id]");
        var card = hit.closest(".chat-ui-card[data-ui-id]");
        if (!chartEl || !card || isInactiveCard(card) || !ownsCard(card)) return false;
        var cardId = card.getAttribute("data-ui-id");
        var nodeId = chartEl.getAttribute("data-node-id");
        if (!cardId || !nodeId) return false;
        if (e && e.preventDefault) e.preventDefault();
        var idx = parseInt(hit.getAttribute("data-chart-index"), 10);
        if (!isFinite(idx) || idx < 0) idx = 0;
        var seriesIdx = hit.getAttribute("data-chart-series");
        var payload = {
            index: idx,
            label: hit.getAttribute("data-chart-label") || "",
            value: hit.getAttribute("data-chart-value") != null
                ? Number(hit.getAttribute("data-chart-value"))
                : null,
            text: hit.getAttribute("data-chart-tip") || "",
            key: hit.getAttribute("data-chart-label") || String(idx)
        };
        if (seriesIdx != null && seriesIdx !== "") {
            payload.series = parseInt(seriesIdx, 10);
            payload.seriesName = hit.getAttribute("data-chart-series-name") || "";
        }
        // OHLC fields when present (candlestick / ohlc / volume)
        var o = hit.getAttribute("data-chart-o");
        var h = hit.getAttribute("data-chart-h");
        var l = hit.getAttribute("data-chart-l");
        var c = hit.getAttribute("data-chart-c");
        var vv = hit.getAttribute("data-chart-v");
        if (o != null) payload.o = Number(o);
        if (h != null) payload.h = Number(h);
        if (l != null) payload.l = Number(l);
        if (c != null) payload.c = Number(c);
        if (vv != null) payload.v = Number(vv);
        if (payload.o != null || payload.h != null || payload.l != null || payload.c != null) {
            payload.open = payload.o;
            payload.high = payload.h;
            payload.low = payload.l;
            payload.close = payload.c;
            payload.volume = payload.v;
        }
        flushCard(cardId, {
            node_id: nodeId,
            event: "click",
            value: payload
        });
        return true;
    }

    function firePopupClose(el, e, reason) {
        var popup = el && el.closest ? el.closest(".chat-ui-popup-host[data-node-id]") : null;
        if (!popup || !ownsCard(popup.closest(".chat-ui-card[data-ui-id]"))) return false;
        if (popup.getAttribute("data-popup-close-backdrop") !== "1" && reason === "backdrop") return false;
        var card = popup.closest(".chat-ui-card[data-ui-id]");
        var cardId = card && card.getAttribute("data-ui-id");
        var nodeId = popup.getAttribute("data-node-id");
        if (!cardId || !nodeId) return false;
        if (e && e.preventDefault) e.preventDefault();
        if (e && e.stopPropagation) e.stopPropagation();
        return flushCard(cardId, { node_id: nodeId, event: "close", value: { reason: reason || "close" } });
    }

    function onClick(e) {
        var t = e.target;
        if (!t || !t.closest) return;
        var popupClose = t.closest('[data-popup-close="1"]');
        if (popupClose && firePopupClose(popupClose, e, "button")) return;
        var popupBackdrop = t.closest('[data-popup-backdrop="1"]');
        if (popupBackdrop && firePopupClose(popupBackdrop, e, "backdrop")) return;
        // List row click (before button — row is not a button.chat-ui-btn)
        var listItem = t.closest(".chat-ui-list-item--clickable[data-list-index]");
        if (listItem && fireListItemClick(listItem, e)) {
            if (e.stopPropagation) e.stopPropagation();
            return;
        }
        var tableRow = t.closest(".chat-ui-table-row--clickable[data-table-index]");
        if (tableRow && fireTableRowClick(tableRow, e)) {
            if (e.stopPropagation) e.stopPropagation();
            return;
        }
        var chartHit = t.closest(".chat-ui-chart-hit[data-chart-index]");
        if (chartHit && fireChartHitClick(chartHit, e)) {
            if (e.stopPropagation) e.stopPropagation();
            return;
        }
        var tabBtn = t.closest(".chat-ui-tab[data-tab-key]");
        if (tabBtn) {
            var tabsRoot = tabBtn.closest(".chat-ui-tabs[data-node-id], .chat-ui-tabs");
            if (tabsRoot) {
                var tabCard = tabsRoot.closest(".chat-ui-card[data-ui-id]");
                if (tabCard && !ownsCard(tabCard)) return;
                activateTab(tabsRoot, tabBtn.getAttribute("data-tab-key"), e);
                if (e.stopPropagation) e.stopPropagation();
                return;
            }
        }
        var btn = t.closest("button.chat-ui-btn[data-node-id]");
        if (!btn || btn.disabled) return;
        var card = btn.closest(".chat-ui-card[data-ui-id]");
        if (!card || isInactiveCard(card) || !ownsCard(card)) return;
        var cardId = card.getAttribute("data-ui-id");
        var nodeId = btn.getAttribute("data-node-id");
        if (!cardId || !nodeId) return;
        e.preventDefault();
        if (e.stopPropagation) e.stopPropagation();
        var confirmMsg = btn.getAttribute("data-confirm");
        if (confirmMsg) {
            if (!window.confirm(confirmMsg)) return;
        }
        flushCard(cardId, { node_id: nodeId, event: "click" });
    }

    function onKeyDown(e) {
        if (!e) return;
        if (e.key === "Escape" || e.key === "Esc") {
            var openPopups = rootEl && rootEl.querySelectorAll
                ? rootEl.querySelectorAll('.chat-ui-popup-host--open[data-popup-close-escape="1"]') : [];
            if (openPopups && openPopups.length) {
                firePopupClose(openPopups[openPopups.length - 1], e, "escape");
                return;
            }
        }
        if (e.key !== "Enter" && e.key !== " " && e.key !== "Spacebar") return;
        var t = e.target;
        if (!t || !t.closest) return;
        var listItem = t.closest(".chat-ui-list-item--clickable[data-list-index]");
        if (listItem && fireListItemClick(listItem, e)) {
            if (e.stopPropagation) e.stopPropagation();
            return;
        }
        var tableRow = t.closest(".chat-ui-table-row--clickable[data-table-index]");
        if (tableRow && fireTableRowClick(tableRow, e)) {
            if (e.stopPropagation) e.stopPropagation();
        }
    }

    function bind(root) {
        unbind();
        rootEl = root || (typeof document !== "undefined" ? document : null);
        if (!rootEl || !rootEl.addEventListener) return;
        rootEl.addEventListener("input", onInput, true);
        rootEl.addEventListener("change", onChange, true);
        rootEl.addEventListener("click", onClick, true);
        rootEl.addEventListener("keydown", onKeyDown, true);
        bound = true;
    }

    function unbind() {
        if (!bound || !rootEl) return;
        rootEl.removeEventListener("input", onInput, true);
        rootEl.removeEventListener("change", onChange, true);
        rootEl.removeEventListener("click", onClick, true);
        rootEl.removeEventListener("keydown", onKeyDown, true);
        rootEl = null;
        bound = false;
    }

    function dropCard(cardId) {
        if (!cardId || !queues[cardId]) return;
        clearTimer(queues[cardId]);
        delete queues[cardId];
    }

    function dropAll() {
        for (var id in queues) {
            if (Object.prototype.hasOwnProperty.call(queues, id)) {
                clearTimer(queues[id]);
            }
        }
        queues = Object.create(null);
    }

    function hasPending(cardId, nodeId) {
        var q = queues[cardId];
        if (!q) return false;
        if (nodeId == null) return q.order.length > 0;
        return Object.prototype.hasOwnProperty.call(q.map, nodeId);
    }

    return {
        bind: bind,
        unbind: unbind,
        flushCard: flushCard,
        queueChange: queueChange,
        dropCard: dropCard,
        dropAll: dropAll,
        hasPending: hasPending,
        setSend: function (fn) { sendFn = fn; },
        setRegistry: function (reg) { registry = reg; }
    };
}

/* ── Last ui_patch.set per card (survives renderChat DOM rebuild) ───────── */
// History messages keep schema seeds; live values live server-side + here.
// After full chat re-render, reapplyUiPatches restores the active card DOM.
var lastUiPatchSets = Object.create(null);

function rememberUiPatchSet(cardId, setMap) {
    if (!cardId || !setMap || typeof setMap !== "object") return;
    var id = String(cardId);
    var prev = lastUiPatchSets[id];
    if (!prev) {
        prev = Object.create(null);
        lastUiPatchSets[id] = prev;
    }
    var k;
    for (k in setMap) {
        if (Object.prototype.hasOwnProperty.call(setMap, k)) {
            prev[k] = setMap[k];
        }
    }
}

function clearUiPatchCache(cardId) {
    if (cardId == null || cardId === "") {
        lastUiPatchSets = Object.create(null);
        return;
    }
    delete lastUiPatchSets[String(cardId)];
}

/**
 * Re-apply cached sets onto currently active mounts (force).
 * Call after bindContainer / renderChat so history schema does not flash forever.
 * opts.skipIds — map/set of card ids that kept their live DOM (do not re-force patch;
 *   avoids reloading webview iframes / wiping focus after detach/reattach).
 */
function reapplyUiPatches(registry, opts) {
    if (!registry || typeof registry.get !== "function") return 0;
    opts = opts || {};
    var skip = opts.skipIds || null;
    var n = 0;
    var id, set, el;
    for (id in lastUiPatchSets) {
        if (!Object.prototype.hasOwnProperty.call(lastUiPatchSets, id)) continue;
        if (skip && (skip[id] || (typeof skip.has === "function" && skip.has(id)))) continue;
        set = lastUiPatchSets[id];
        if (!set) continue;
        el = registry.get(id);
        if (!el) continue;
        n += applyUiPatch(el, { set: set, force: true, card_id: id }, opts) || 0;
    }
    return n;
}

/**
 * Hidden host still inside document.body. Moving iframes here (not removeChild
 * into a detached fragment) avoids browser iframe reload on reattach.
 * Keep real size (not 1×1): lazy/offscreen heuristics may unload tiny iframes.
 */
function chatUiGetCardParkHost() {
    if (typeof document === "undefined" || !document.body) return null;
    var host = document.getElementById("chat-ui-card-park");
    if (!host) {
        host = document.createElement("div");
        host.id = "chat-ui-card-park";
        host.setAttribute("aria-hidden", "true");
        // Off-screen but non-collapsed: unload heuristics often kill 1×1 / display:none
        // / visibility:hidden iframes. Keep real size; only translate off-screen.
        host.style.cssText = "position:fixed;left:-10000px;top:0;width:800px;height:600px;"
            + "overflow:hidden;opacity:0;pointer-events:none;";
        document.body.appendChild(host);
    }
    return host;
}

function chatUiParkCard(el) {
    if (!el) return;
    var park = chatUiGetCardParkHost();
    if (park) {
        try { park.appendChild(el); return; } catch (ePark) { /* fall through */ }
    }
    if (el.parentNode) el.parentNode.removeChild(el);
}

function chatUiDropCard(el) {
    if (!el) return;
    if (el.parentNode) el.parentNode.removeChild(el);
}

/**
 * Before full chat re-render / local innerHTML replace: park live .chat-ui-card
 * nodes so wipe does not destroy interactive widget state (iframe, list scroll,
 * focus, runtime-patched DOM). Prefer parking in-document (see chatUiGetCardParkHost).
 *
 * Returns stash: { byId: {id→el}, orphans: [el…] }
 */
function detachLiveChatUiCards(container) {
    var stash = { byId: Object.create(null), orphans: [] };
    if (!container || !container.querySelectorAll) return stash;
    var cards = container.querySelectorAll(".chat-ui-card");
    var i, el, id;
    for (i = 0; i < cards.length; i++) {
        el = cards[i];
        id = el.getAttribute("data-ui-id");
        if (id) stash.byId[id] = el;
        else stash.orphans.push(el);
    }
    for (id in stash.byId) {
        if (!Object.prototype.hasOwnProperty.call(stash.byId, id)) continue;
        chatUiParkCard(stash.byId[id]);
    }
    for (i = 0; i < stash.orphans.length; i++) {
        chatUiParkCard(stash.orphans[i]);
    }
    return stash;
}

function chatUiReviveCard(live) {
    if (!live || !live.classList) return;
    live.classList.remove("chat-ui-card--outdated");
    if (live.getAttribute("data-ui-state") === "outdated") {
        live.setAttribute("data-ui-state", "active");
    }
}

function chatUiReplaceWithLive(fresh, live) {
    if (!fresh || !live || live === fresh) return live || fresh;
    var parent = fresh.parentNode;
    if (!parent) return live;
    parent.replaceChild(live, fresh);
    chatUiReviveCard(live);
    return live;
}

/**
 * Assign iframe.src from data-src for frames that are not yet loaded.
 * Skips frames that already have a non-blank src (live reattached mounts).
 */
function chatUiHydrateWebviewFrames(root) {
    if (!root || !root.querySelectorAll) return;
    var frames = root.querySelectorAll("iframe.chat-ui-webview-frame[data-src]");
    var i, f, want, cur;
    for (i = 0; i < frames.length; i++) {
        f = frames[i];
        want = f.getAttribute("data-src");
        if (!want) continue;
        want = chatUiSafeWebviewSrc(want);
        if (!want) continue;
        cur = f.getAttribute("src") || "";
        if (cur && cur !== "about:blank") continue;
        try { f.src = want; } catch (eHyd) { /* ignore */ }
    }
}

/**
 * After re-render: replace freshly painted schema cards with stashed live nodes.
 * Id cards: last occurrence of each id (active mount).
 * Orphan cards (no id): match remaining fresh orphans in document order.
 * Unmatched parked cards are dropped (no longer in history).
 * Returns map of reattached keys → true (for reapplyUiPatches skipIds).
 */
function reattachLiveChatUiCards(container, stash) {
    var reattached = Object.create(null);
    if (!container || !stash || !container.querySelectorAll) return reattached;
    // Accept legacy stash shape { [id]: el } from older callers.
    var byId = stash.byId;
    var orphans = stash.orphans;
    if (!byId) {
        byId = stash;
        orphans = [];
    }
    if (!byId) byId = Object.create(null);
    if (!orphans) orphans = [];

    var cards = container.querySelectorAll(".chat-ui-card");
    var lastIdx = Object.create(null);
    var i, id, fresh, live;
    for (i = 0; i < cards.length; i++) {
        id = cards[i].getAttribute("data-ui-id");
        if (id) lastIdx[id] = i;
    }
    var usedOrphans = 0;
    for (i = 0; i < cards.length; i++) {
        fresh = cards[i];
        id = fresh.getAttribute("data-ui-id");
        if (id && byId[id] && lastIdx[id] === i) {
            live = byId[id];
            delete byId[id];
            chatUiReplaceWithLive(fresh, live);
            reattached[id] = true;
        } else if (!id && usedOrphans < orphans.length) {
            live = orphans[usedOrphans++];
            chatUiReplaceWithLive(fresh, live);
            reattached["orphan:" + (usedOrphans - 1)] = true;
        }
    }
    // Drop unmatched parked nodes (not in new tree).
    for (id in byId) {
        if (Object.prototype.hasOwnProperty.call(byId, id)) chatUiDropCard(byId[id]);
    }
    for (i = usedOrphans; i < orphans.length; i++) {
        chatUiDropCard(orphans[i]);
    }
    // New placeholders use data-src only; load after live replace so we never
    // briefly navigate a throwaway iframe (focus steal / flash).
    chatUiHydrateWebviewFrames(container);
    return reattached;
}

/**
 * Set root.innerHTML while preserving live .chat-ui-card nodes (streaming path).
 * opts: { registry, bus } — re-register ids under root + reapply patches (skip reattached).
 * Does not hydrate lists/tables (reattached nodes keep state; full renderChat hydrates).
 */
function setInnerHTMLPreserveLiveCards(root, html, opts) {
    if (!root) return null;
    opts = opts || {};
    var stash = detachLiveChatUiCards(root);
    root.innerHTML = html == null ? "" : String(html);
    var reattached = reattachLiveChatUiCards(root, stash);
    var reg = opts.registry;
    if (reg && typeof reg.register === "function") {
        var cards = root.querySelectorAll(".chat-ui-card[data-ui-id]");
        for (var i = 0; i < cards.length; i++) {
            reg.register(cards[i], cards[i].getAttribute("data-ui-id"));
        }
    }
    if (reg && typeof reapplyUiPatches === "function") {
        reapplyUiPatches(reg, { bus: opts.bus || null, skipIds: reattached });
    }
    return reattached;
}

/**
 * Apply ui_patch set map to a mounted card element.
 * Keys: "nodeId.prop" or "strip.meta" etc.
 * Skips editors that are focused or have pending local change unless force.
 * Skips outdated/broken cards entirely.
 */
function applyUiPatch(cardEl, patch, opts) {
    if (!cardEl || !patch || typeof patch !== "object") return 0;
    if (cardEl.classList.contains("chat-ui-card--outdated")) return 0;
    if (cardEl.classList.contains("chat-ui-card--broken")) return 0;
    var st = cardEl.getAttribute("data-ui-state");
    if (st === "outdated" || st === "broken") return 0;
    opts = opts || {};
    var setMap = patch.set || patch;
    if (!setMap || typeof setMap !== "object") return 0;
    var force = !!(patch.force || opts.force);
    var bus = opts.bus || null;
    var cardId = cardEl.getAttribute("data-ui-id") || patch.card_id || "";
    // Cache even if some props fail (e.g. missing node); reapply after remount.
    if (cardId) {
        var _has = false, _k;
        for (_k in setMap) {
            if (Object.prototype.hasOwnProperty.call(setMap, _k)) { _has = true; break; }
        }
        if (_has) rememberUiPatchSet(cardId, setMap);
    }
    var applied = 0;
    var active = (typeof document !== "undefined") ? document.activeElement : null;

    function findNode(nodeId) {
        if (!nodeId) return null;
        try {
            return cardEl.querySelector('[data-node-id="' + String(nodeId).replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"]');
        } catch (e) {
            return null;
        }
    }

    function isEditorEl(el) {
        if (!el) return false;
        var tag = (el.tagName || "").toLowerCase();
        if (tag === "textarea" || tag === "select") return true;
        if (tag === "input") {
            var ty = (el.type || "text").toLowerCase();
            return ty === "text" || ty === "search" || ty === "email" || ty === "password"
                || ty === "number" || ty === "tel" || ty === "url" || ty === "checkbox"
                || ty === "date" || ty === "time" || ty === "datetime-local";
        }
        return false;
    }

    function shouldSkipEditor(nodeId, el) {
        if (force) return false;
        if (!isEditorEl(el)) return false;
        if (active && (active === el || el.contains(active))) return true;
        if (bus && cardId && typeof bus.hasPending === "function" && bus.hasPending(cardId, nodeId)) return true;
        return false;
    }

    function setSelectValue(el, value) {
        if (!el || (el.tagName || "").toLowerCase() !== "select") return false;
        if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
        if (el.multiple) {
            var set = {};
            var arr = Array.isArray(value) ? value : (value == null || value === "" ? [] : [value]);
            var ai;
            for (ai = 0; ai < arr.length; ai++) set[String(arr[ai])] = 1;
            for (ai = 0; ai < el.options.length; ai++) {
                el.options[ai].selected = !!set[String(el.options[ai].value)];
            }
            return true;
        }
        var next = value == null ? "" : String(value);
        // Only assign when option exists; otherwise keep selection (avoid blanking).
        if (next !== "") {
            var foundOpt = false;
            for (var oi = 0; oi < el.options.length; oi++) {
                if (String(el.options[oi].value) === next) { foundOpt = true; break; }
            }
            if (!foundOpt) return false;
        }
        if (el.value !== next) el.value = next;
        return true;
    }

    function rebuildSelectOptions(el, options, preferValue) {
        if (!el || (el.tagName || "").toLowerCase() !== "select") return false;
        if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
        var arr = Array.isArray(options) ? options : [];
        var prevSet = {};
        var prevSingle = "";
        if (el.multiple) {
            for (var pi = 0; pi < el.options.length; pi++) {
                if (el.options[pi].selected) prevSet[String(el.options[pi].value)] = 1;
            }
            if (Array.isArray(preferValue)) {
                prevSet = {};
                for (pi = 0; pi < preferValue.length; pi++) prevSet[String(preferValue[pi])] = 1;
            }
        } else {
            prevSingle = preferValue != null ? String(preferValue) : String(el.value || "");
        }
        var html = "";
        var lim = Math.min(arr.length, 40);
        var oi, it, optVal, optLabel;
        for (oi = 0; oi < lim; oi++) {
            it = arr[oi];
            optVal = "";
            optLabel = "";
            if (it != null && typeof it === "object") {
                optVal = it.value != null ? String(it.value) : (it.id != null ? String(it.id) : "");
                optLabel = it.label != null ? String(it.label) : (it.text != null ? String(it.text) : optVal);
            } else {
                optVal = String(it);
                optLabel = optVal;
            }
            html += `<option value="${_toolEsc(optVal)}">${_toolEsc(optLabel)}</option>`;
        }
        el.innerHTML = html;
        if (el.multiple) {
            for (oi = 0; oi < el.options.length; oi++) {
                if (prevSet[String(el.options[oi].value)]) el.options[oi].selected = true;
            }
        } else if (prevSingle !== "") {
            for (oi = 0; oi < el.options.length; oi++) {
                if (String(el.options[oi].value) === prevSingle) {
                    el.value = prevSingle;
                    break;
                }
            }
        }
        return true;
    }

    function setProp(el, prop, value) {
        if (!el) return false;
        prop = String(prop || "");
        var tag = (el.tagName || "").toLowerCase();

        // text/value aliases: never wipe <select> / structural hosts via textContent
        if (prop === "text" || prop === "label") {
            if (tag === "select") {
                return setSelectValue(el, value);
            }
            // tabs: active key is value; never assign textContent (destroys panels/tables).
            if (el.classList && el.classList.contains("chat-ui-tabs")) {
                var tkeyTxt = value == null ? "" : String(value);
                el.setAttribute("data-active-tab", tkeyTxt);
                var tbsT = el.querySelectorAll(".chat-ui-tab");
                var pnsT = el.querySelectorAll(".chat-ui-tab-panel");
                var tiT, tkT;
                for (tiT = 0; tiT < tbsT.length; tiT++) {
                    tkT = tbsT[tiT].getAttribute("data-tab-key") || "";
                    if (tkT === tkeyTxt) {
                        tbsT[tiT].classList.add("chat-ui-tab--active");
                        tbsT[tiT].setAttribute("aria-selected", "true");
                    } else {
                        tbsT[tiT].classList.remove("chat-ui-tab--active");
                        tbsT[tiT].setAttribute("aria-selected", "false");
                    }
                }
                for (tiT = 0; tiT < pnsT.length; tiT++) {
                    tkT = pnsT[tiT].getAttribute("data-tab-key") || "";
                    if (tkT === tkeyTxt) {
                        pnsT[tiT].classList.add("chat-ui-tab-panel--active");
                        pnsT[tiT].removeAttribute("hidden");
                    } else {
                        pnsT[tiT].classList.remove("chat-ui-tab-panel--active");
                        pnsT[tiT].setAttribute("hidden", "");
                    }
                }
                return true;
            }
            // Layout / data hosts: textContent would wipe children (tables, lists, …).
            if (el.classList && (
                el.classList.contains("chat-ui-list")
                || el.classList.contains("chat-ui-table-wrap")
                || el.classList.contains("chat-ui-table")
                || el.classList.contains("chat-ui-kv")
                || el.classList.contains("chat-ui-chart")
                || el.classList.contains("chat-ui-vbox")
                || el.classList.contains("chat-ui-hbox")
                || el.classList.contains("chat-ui-grid")
                || el.classList.contains("chat-ui-scroll")
                || el.classList.contains("chat-ui-button-group")
                || el.classList.contains("chat-ui-webview")
                || el.classList.contains("chat-ui-video")
            )) {
                return false;
            }
            if (tag === "input") {
                if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
                el.value = value == null ? "" : String(value);
            } else if (tag === "textarea") {
                if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
                el.value = value == null ? "" : String(value);
            } else if (tag === "button") {
                var btnLabel = el.querySelector(".chat-ui-btn-label");
                if (btnLabel) btnLabel.textContent = value == null ? "" : String(value);
                else el.textContent = value == null ? "" : String(value);
            } else if (el.classList && el.classList.contains("chat-ui-markdown")) {
                var md = value == null ? "" : String(value);
                if (md.length > 8000) md = md.slice(0, 8000) + "…";
                var mdHtml = "";
                if (typeof window !== "undefined" && window.marked && typeof window.marked.parse === "function") {
                    try { mdHtml = window.marked.parse(md); }
                    catch (eMd) { mdHtml = _toolEsc(md).replace(/\n/g, "<br>"); }
                } else {
                    mdHtml = _toolEsc(md).replace(/\n/g, "<br>");
                }
                el.innerHTML = mdHtml;
            } else if (el.classList && el.classList.contains("chat-ui-progress")) {
                var pl = el.querySelector(".chat-ui-progress-label");
                if (pl) {
                    pl.textContent = value == null ? "" : String(value);
                    if (value != null && String(value) !== "") el.setAttribute("data-label-locked", "1");
                }
            } else {
                // Prefer text container children
                var textHost = el.classList.contains("chat-ui-label") || el.classList.contains("chat-ui-text")
                    || el.classList.contains("chat-ui-badge") || el.classList.contains("chat-ui-icon")
                    ? el : el.querySelector(".chat-ui-label, .chat-ui-text, .chat-ui-badge, .chat-ui-checkbox-label");
                if (textHost) textHost.textContent = value == null ? "" : String(value);
                else el.textContent = value == null ? "" : String(value);
            }
            return true;
        }
        if (prop === "value") {
            // progress bar (div.chat-ui-progress)
            if (el.classList && el.classList.contains("chat-ui-progress")) {
                var pval = Number(value);
                if (!isFinite(pval)) pval = 0;
                // Accept 0..1 or 0..100 (demo-friendly)
                if (pval > 1 && pval <= 100) pval = pval / 100;
                if (pval < 0) pval = 0;
                if (pval > 1) pval = 1;
                var ppct = Math.round(pval * 100);
                el.setAttribute("aria-valuenow", String(ppct));
                var bar = el.querySelector(".chat-ui-progress-bar");
                if (bar) bar.style.width = ppct + "%";
                var plab = el.querySelector(".chat-ui-progress-label");
                if (plab && !el.getAttribute("data-label-locked")) {
                    plab.textContent = ppct + "%";
                }
                return true;
            }
            // tabs: switch active panel by key
            if (el.classList && el.classList.contains("chat-ui-tabs")) {
                var tkey = value == null ? "" : String(value);
                el.setAttribute("data-active-tab", tkey);
                var tbs = el.querySelectorAll(".chat-ui-tab");
                var pns = el.querySelectorAll(".chat-ui-tab-panel");
                var ti, tk;
                for (ti = 0; ti < tbs.length; ti++) {
                    tk = tbs[ti].getAttribute("data-tab-key") || "";
                    if (tk === tkey) {
                        tbs[ti].classList.add("chat-ui-tab--active");
                        tbs[ti].setAttribute("aria-selected", "true");
                    } else {
                        tbs[ti].classList.remove("chat-ui-tab--active");
                        tbs[ti].setAttribute("aria-selected", "false");
                    }
                }
                for (ti = 0; ti < pns.length; ti++) {
                    tk = pns[ti].getAttribute("data-tab-key") || "";
                    if (tk === tkey) {
                        pns[ti].classList.add("chat-ui-tab-panel--active");
                        pns[ti].removeAttribute("hidden");
                    } else {
                        pns[ti].classList.remove("chat-ui-tab-panel--active");
                        pns[ti].setAttribute("hidden", "");
                    }
                }
                return true;
            }
            if (tag === "select") {
                return setSelectValue(el, value);
            }
            if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
            if (tag === "input" || tag === "textarea") {
                el.value = value == null ? "" : String(value);
                return true;
            }
            return false;
        }
        if (prop === "options" || (prop === "items" && tag === "select")) {
            return rebuildSelectOptions(el, value, null);
        }
        if (prop === "checked") {
            if (shouldSkipEditor(el.getAttribute("data-node-id"), el)) return false;
            var inp = tag === "input" ? el : el.querySelector('input[type="checkbox"]');
            if (inp) {
                inp.checked = !!value;
                return true;
            }
            return false;
        }
        if (prop === "variant") {
            var btnV = null;
            if (tag === "button") btnV = el;
            else if (el.classList && el.classList.contains("chat-ui-btn")) btnV = el;
            else if (el.querySelector) btnV = el.querySelector("button.chat-ui-btn");
            if (!btnV) return false;
            var vv = value == null ? "secondary" : String(value);
            if (vv !== "primary" && vv !== "secondary" && vv !== "danger" && vv !== "ghost") {
                vv = "secondary";
            }
            btnV.classList.remove(
                "chat-ui-btn-primary", "chat-ui-btn-secondary",
                "chat-ui-btn-danger", "chat-ui-btn-ghost"
            );
            btnV.classList.add("chat-ui-btn-" + vv);
            return true;
        }
        if (prop === "loading") {
            if (tag !== "button" && !(el.classList && el.classList.contains("chat-ui-btn"))) return false;
            var btn = tag === "button" ? el : el.querySelector("button.chat-ui-btn") || el;
            var on = !!value;
            if (on) {
                btn.classList.add("chat-ui-btn--loading");
                btn.setAttribute("aria-busy", "true");
                btn.disabled = true;
                if (!btn.querySelector(".chat-ui-btn-spinner")) {
                    var cur = btn.querySelector(".chat-ui-btn-label");
                    var labelText = cur ? cur.textContent : btn.textContent;
                    btn.innerHTML = '<span class="chat-ui-btn-spinner" aria-hidden="true"></span>'
                        + '<span class="chat-ui-btn-label"></span>';
                    var lab = btn.querySelector(".chat-ui-btn-label");
                    if (lab) lab.textContent = labelText || "";
                }
            } else {
                btn.classList.remove("chat-ui-btn--loading");
                btn.removeAttribute("aria-busy");
                // keep disabled only if data-disabled-locked? simple: enable unless still has disabled attr from model
                // disabled prop is separate; only clear disabled if not explicitly set via last disabled patch
                if (!btn.hasAttribute("data-force-disabled")) btn.disabled = false;
                var spin = btn.querySelector(".chat-ui-btn-spinner");
                var lab2 = btn.querySelector(".chat-ui-btn-label");
                if (spin || lab2) {
                    btn.textContent = lab2 ? (lab2.textContent || "") : btn.textContent;
                }
            }
            return true;
        }
        if (prop === "disabled") {
            var targets = [];
            var tg = tag;
            if (tg === "button" || tg === "input" || tg === "textarea" || tg === "select") targets.push(el);
            else {
                var found = el.querySelectorAll("button, input, textarea, select");
                for (var i = 0; i < found.length; i++) targets.push(found[i]);
            }
            for (var j = 0; j < targets.length; j++) {
                targets[j].disabled = !!value;
                if (value) targets[j].setAttribute("data-force-disabled", "1");
                else targets[j].removeAttribute("data-force-disabled");
            }
            return targets.length > 0;
        }
        if (prop === "visible") {
            el.style.display = value === false ? "none" : "";
            return true;
        }
        if (prop === "open") {
            if (!el.classList || !el.classList.contains("chat-ui-popup-host")) return false;
            var popupIsOpen = value === true;
            el.setAttribute("data-popup-open", popupIsOpen ? "1" : "0");
            el.classList.toggle("chat-ui-popup-host--open", popupIsOpen);
            return true;
        }
        if (prop === "placement") {
            if (!el.classList || !el.classList.contains("chat-ui-popup-host")) return false;
            var popupPos = ["center", "top", "bottom", "left", "right"].indexOf(String(value || "center")) >= 0
                ? String(value || "center") : "center";
            var popupDialog = el.querySelector(".chat-ui-popup-dialog");
            if (popupDialog) {
                popupDialog.classList.remove("chat-ui-popup-dialog--center", "chat-ui-popup-dialog--top", "chat-ui-popup-dialog--bottom", "chat-ui-popup-dialog--left", "chat-ui-popup-dialog--right");
                popupDialog.classList.add("chat-ui-popup-dialog--" + popupPos);
            }
            el.setAttribute("data-popup-placement", popupPos);
            return true;
        }
        if (prop === "title") {
            if (!el.classList || !el.classList.contains("chat-ui-popup-host")) return false;
            var titleText = value == null ? "" : String(value);
            var titleEl = el.querySelector(".chat-ui-popup-title");
            var dialogForTitle = el.querySelector(".chat-ui-popup-dialog");
            if (!dialogForTitle) return false;
            if (titleText !== "") {
                if (!titleEl) {
                    var header = document.createElement("div");
                    header.className = "chat-ui-popup-header";
                    var newTitle = document.createElement("div");
                    newTitle.className = "chat-ui-popup-title";
                    var popupNodeId = el.getAttribute("data-node-id") || "popup";
                    var titleId = "chat-ui-popup-title-" + String(popupNodeId).replace(/[^a-zA-Z0-9_-]/g, "_");
                    newTitle.id = titleId;
                    var close = document.createElement("button");
                    close.type = "button";
                    close.className = "chat-ui-popup-close";
                    close.setAttribute("data-popup-close", "1");
                    close.setAttribute("aria-label", window.LuanI18n ? window.LuanI18n.t("Close") : "Close");
                    close.textContent = "×";
                    header.appendChild(newTitle);
                    header.appendChild(close);
                    var oldClose = dialogForTitle.querySelector(".chat-ui-popup-close--floating");
                    if (oldClose) oldClose.remove();
                    dialogForTitle.insertBefore(header, dialogForTitle.querySelector(".chat-ui-popup-body"));
                    titleEl = newTitle;
                    dialogForTitle.setAttribute("aria-labelledby", titleId);
                    dialogForTitle.removeAttribute("aria-label");
                }
                titleEl.textContent = titleText;
                return true;
            }
            if (titleEl) {
                var headerEl = titleEl.closest(".chat-ui-popup-header");
                if (headerEl) headerEl.remove();
                var floating = document.createElement("button");
                floating.type = "button";
                floating.className = "chat-ui-popup-close chat-ui-popup-close--floating";
                floating.setAttribute("data-popup-close", "1");
                floating.setAttribute("aria-label", window.LuanI18n ? window.LuanI18n.t("Close") : "Close");
                floating.textContent = "×";
                dialogForTitle.insertBefore(floating, dialogForTitle.firstChild);
                dialogForTitle.removeAttribute("aria-labelledby");
                dialogForTitle.setAttribute("aria-label", window.LuanI18n ? window.LuanI18n.t("Popup") : "Popup");
                return true;
            }
            return false;
        }
        if (prop === "width" || prop === "maxWidth" || prop === "height" || prop === "maxHeight") {
            if (!el.classList || !el.classList.contains("chat-ui-popup-host")) return false;
            var sizedDialog = el.querySelector(".chat-ui-popup-dialog");
            if (!sizedDialog) return false;
            var sizedValue = chatUiCssSize(value, { allowFull: false, allowAuto: false });
            if (!sizedValue) return false;
            var cssProp = prop.charAt(0).toLowerCase() + prop.slice(1);
            sizedDialog.style[cssProp] = sizedValue;
            return true;
        }
        if (prop === "modal" || prop === "closeOnBackdrop" || prop === "closeOnEscape") {
            if (!el.classList || !el.classList.contains("chat-ui-popup-host")) return false;
            var flag = value === true ? "1" : "0";
            var attr = prop === "modal" ? "data-popup-modal" : (prop === "closeOnBackdrop" ? "data-popup-close-backdrop" : "data-popup-close-escape");
            el.setAttribute(attr, flag);
            if (prop === "modal") {
                var dialog = el.querySelector(".chat-ui-popup-dialog");
                if (dialog) dialog.setAttribute("aria-modal", value === true ? "true" : "false");
            }
            return true;
        }
        if (prop === "placeholder") {
            if ("placeholder" in el) {
                el.placeholder = value == null ? "" : String(value);
                return true;
            }
            return false;
        }
        if (prop === "src" || prop === "url") {
            // webview iframe
            if (el.classList && el.classList.contains("chat-ui-webview")) {
                var frame = el.querySelector("iframe.chat-ui-webview-frame");
                var wvSafe = chatUiSafeWebviewSrc(value);
                if (!wvSafe) {
                    el.classList.add("chat-ui-webview--empty");
                    if (frame) {
                        frame.removeAttribute("src");
                        frame.style.display = "none";
                    }
                    return true;
                }
                el.classList.remove("chat-ui-webview--empty");
                if (!frame) {
                    frame = document.createElement("iframe");
                    frame.className = "chat-ui-webview-frame";
                    frame.setAttribute("sandbox",
                        "allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox");
                    frame.setAttribute("loading", "lazy");
                    frame.setAttribute("referrerpolicy", "no-referrer-when-downgrade");
                    el.textContent = "";
                    el.appendChild(frame);
                }
                frame.style.display = "";
                frame.src = wvSafe;
                return true;
            }
            // HTML5 video
            if (el.classList && el.classList.contains("chat-ui-video")
                || tag === "video") {
                var vid = tag === "video" ? el : el.querySelector("video.chat-ui-video");
                if (!vid && el.classList && el.classList.contains("chat-ui-video")
                    && (el.tagName || "").toLowerCase() === "video") {
                    vid = el;
                }
                if (!vid || (vid.tagName || "").toLowerCase() !== "video") return false;
                var vSafe = chatUiSafeVideoSrc(value);
                if (!vSafe) {
                    vid.removeAttribute("src");
                    try { vid.load(); } catch (eV) {}
                    return true;
                }
                vid.src = vSafe;
                try { vid.load(); } catch (eV2) {}
                return true;
            }
            if (prop === "poster") {
                // handled below only for video — fall through if not
            }
            var img = tag === "img" ? el : el.querySelector("img.chat-ui-image");
            if (!img && el.classList && el.classList.contains("chat-ui-image")) img = el;
            if (!img || (img.tagName || "").toLowerCase() !== "img") return false;
            var safe = chatUiSafeImageSrc(value);
            if (!safe) return false;
            img.src = safe;
            return true;
        }
        if (prop === "poster") {
            var vidP = tag === "video" ? el
                : (el.classList && el.classList.contains("chat-ui-video")
                    ? el
                    : el.querySelector("video.chat-ui-video"));
            if (!vidP || (vidP.tagName || "").toLowerCase() !== "video") return false;
            var post = chatUiSafeImageSrc(value);
            if (!post) {
                vidP.removeAttribute("poster");
                return true;
            }
            vidP.setAttribute("poster", post);
            return true;
        }
        if (prop === "href") {
            if (tag !== "a" && !(el.classList && el.classList.contains("chat-ui-link"))) return false;
            var aEl = tag === "a" ? el : el;
            var href = value != null ? String(value) : "";
            if (!/^https:\/\//i.test(href) && href.charAt(0) !== "/" && !/^[a-zA-Z0-9_./@%+-]+$/.test(href)) {
                href = "";
            }
            if (/^javascript:/i.test(href) || /^file:/i.test(href)) href = "";
            if (href) {
                if (aEl.tagName && aEl.tagName.toLowerCase() === "a") aEl.setAttribute("href", href);
            } else if (aEl.removeAttribute) {
                aEl.removeAttribute("href");
            }
            return true;
        }
        if (prop === "style" || prop.indexOf("style.") === 0) {
            // Apply whitelist style tokens as classes / limited inline (tone etc.)
            var styleObj = null;
            if (prop === "style" && value && typeof value === "object") {
                styleObj = value;
            } else if (prop.indexOf("style.") === 0) {
                styleObj = {};
                var sk = prop.slice(6);
                styleObj[sk] = value;
            }
            if (!styleObj) return false;
            var tone = styleObj.tone;
            if (tone != null) {
                var tones = ["ok", "warn", "danger", "info", "default"];
                for (var ti = 0; ti < tones.length; ti++) {
                    el.classList.remove("chat-ui-tone-" + tones[ti]);
                }
                if (tones.indexOf(String(tone)) >= 0) {
                    el.classList.add("chat-ui-tone-" + String(tone));
                }
            }
            if (styleObj.muted != null) {
                if (styleObj.muted) el.classList.add("chat-ui-muted");
                else el.classList.remove("chat-ui-muted");
            }
            if (styleObj.size === "sm" || styleObj.size === "md" || styleObj.size === "lg") {
                el.classList.remove("chat-ui-size-sm", "chat-ui-size-md", "chat-ui-size-lg");
                el.classList.add("chat-ui-size-" + styleObj.size);
            }
            return true;
        }
        if (prop === "items" || prop === "rows") {
            // list / kv: index-stable incremental update (no full innerHTML wipe)
            if (el.classList.contains("chat-ui-list")) {
                var sel = el.classList.contains("chat-ui-list--selectable")
                    || !!(el.getAttribute("data-node-id"));
                return chatUiPatchListElement(el, value, sel);
            }
            if (el.classList.contains("chat-ui-kv")) {
                return chatUiPatchKvElement(el, value);
            }
            // chart: items shorthand
            if (el.classList.contains("chat-ui-chart")) {
                return chatUiPatchChartElement(el, value, "items");
            }
            // table: rows or items alias → rebind fixed pool from data
            if (el.classList.contains("chat-ui-table-wrap") || el.classList.contains("chat-ui-table")) {
                var tWrap = el.classList.contains("chat-ui-table-wrap")
                    ? el
                    : (el.closest ? el.closest(".chat-ui-table-wrap") : el);
                if (!tWrap) return false;
                var tSel = tWrap.classList.contains("chat-ui-table--selectable")
                    || !!(tWrap.getAttribute("data-node-id"));
                return chatUiPatchTableElement(tWrap, value, null, tSel);
            }
            return false;
        }
        if (prop === "columns") {
            var tWrap2 = el.classList.contains("chat-ui-table-wrap")
                ? el
                : (el.closest ? el.closest(".chat-ui-table-wrap") : null);
            if (!tWrap2) {
                var tableEl2 = el.classList.contains("chat-ui-table")
                    ? el
                    : el.querySelector("table.chat-ui-table");
                tWrap2 = tableEl2 && tableEl2.closest
                    ? tableEl2.closest(".chat-ui-table-wrap")
                    : null;
            }
            if (!tWrap2) return false;
            var rowsKeep = Array.isArray(tWrap2._chatUiTableData)
                ? tWrap2._chatUiTableData
                : null;
            if (!rowsKeep) {
                var pl = chatUiReadTableDataScript(tWrap2);
                if (pl && Array.isArray(pl.rows)) rowsKeep = pl.rows;
            }
            var tSel2 = tWrap2.classList.contains("chat-ui-table--selectable")
                || !!(tWrap2.getAttribute("data-node-id"));
            return chatUiPatchTableElement(
                tWrap2, rowsKeep || [], value, tSel2
            );
        }
        // chart host: all prop updates go through chart patcher (incl. bare arrays)
        if (el.classList && el.classList.contains("chat-ui-chart")) {
            return chatUiPatchChartElement(el, value, prop === "data" ? null : prop);
        }
        return false;
    }

    function applyStrip(prop, value) {
        var strip = cardEl.querySelector(".chat-ui-card-strip");
        if (!strip) return false;
        if (prop === "meta" || prop === "badge") {
            var meta = strip.querySelector(".tool-meta");
            if (!meta) {
                meta = document.createElement("span");
                meta.className = "tool-meta";
                strip.appendChild(meta);
            }
            meta.textContent = value == null ? "" : String(value);
            return true;
        }
        if (prop === "label") {
            var lab = strip.querySelector(".tool-label");
            if (lab) { lab.textContent = value == null ? "" : String(value); return true; }
        }
        if (prop === "path" || prop === "subtitle") {
            var path = strip.querySelector(".tool-path");
            if (!path) {
                path = document.createElement("span");
                path.className = "tool-path";
                strip.appendChild(path);
            }
            path.textContent = value == null ? "" : String(value);
            return true;
        }
        if (prop === "icon") {
            var icon = strip.querySelector(".tool-icon");
            if (icon) { icon.textContent = value == null ? "" : String(value); return true; }
        }
        return false;
    }

    // Two-pass: structural props (options/items) first, then value/text/etc.
    // Avoids select value apply before options rebuild in the same patch.
    function applyKey(key, val) {
        var parts = String(key).split(".");
        if (parts.length < 2) return false;
        var head = parts[0];
        var prop = parts.slice(1).join(".");
        if (head === "strip") {
            return applyStrip(prop, val);
        }
        var nodeEl = findNode(head);
        if (!nodeEl) return false;
        return setProp(nodeEl, prop, val);
    }

    function isStructuralProp(key) {
        var parts = String(key).split(".");
        if (parts.length < 2) return false;
        var prop = parts.slice(1).join(".");
        return prop === "options" || prop === "items" || prop === "rows" || prop === "columns"
            || prop === "labels" || prop === "series" || prop === "values" || prop === "data"
            || prop === "candles" || prop === "ohlc" || prop === "bars";
    }

    function structuralRank(key) {
        var prop = String(key).split(".").slice(1).join(".");
        if (prop === "columns") return 0;
        if (prop === "options") return 1;
        if (prop === "labels") return 2;
        if (prop === "items" || prop === "rows" || prop === "series" || prop === "values"
            || prop === "data" || prop === "candles" || prop === "ohlc" || prop === "bars") return 3;
        return 4;
    }
    var key;
    var structuralKeys = [];
    for (key in setMap) {
        if (!Object.prototype.hasOwnProperty.call(setMap, key)) continue;
        if (isStructuralProp(key)) structuralKeys.push(key);
    }
    structuralKeys.sort(function (a, b) { return structuralRank(a) - structuralRank(b); });
    for (var ski = 0; ski < structuralKeys.length; ski++) {
        if (applyKey(structuralKeys[ski], setMap[structuralKeys[ski]])) applied++;
    }
    for (key in setMap) {
        if (!Object.prototype.hasOwnProperty.call(setMap, key)) continue;
        if (isStructuralProp(key)) continue;
        if (applyKey(key, setMap[key])) applied++;
    }
    return applied;
}

/**
 * Run client_actions from a ui_patch (Action shorthand side-effects).
 * opts:
 *   - sendChat(text) optional: inject text as a user chat message
 *   - reloadUi() optional
 *   - reloadChat() optional
 *   - registry optional CardRegistry (for dismiss / replace_card)
 *   - toast(msg, isError) optional
 */
function runClientActions(actions, opts) {
    if (!Array.isArray(actions) || !actions.length) return 0;
    opts = opts || {};
    var n = 0;
    for (var i = 0; i < actions.length; i++) {
        var a = actions[i];
        if (!a || typeof a !== "object") continue;
        var t = String(a.type || "");
        try {
            if (t === "open_url" && a.url) {
                var u = String(a.url);
                if (/^javascript:/i.test(u) || /^file:/i.test(u)) continue;
                window.open(u, "_blank", "noopener,noreferrer");
                n++;
            } else if (t === "copy") {
                var txt = a.text != null ? String(a.text) : "";
                if (typeof navigator !== "undefined" && navigator.clipboard && navigator.clipboard.writeText) {
                    navigator.clipboard.writeText(txt).catch(function () {});
                } else if (typeof document !== "undefined") {
                    var ta = document.createElement("textarea");
                    ta.value = txt;
                    ta.style.position = "fixed";
                    ta.style.left = "-9999px";
                    document.body.appendChild(ta);
                    ta.select();
                    try { document.execCommand("copy"); } catch (e1) { /* ignore */ }
                    document.body.removeChild(ta);
                }
                n++;
            } else if (t === "dismiss") {
                var cid = a.card_id;
                if (cid && opts.registry && typeof opts.registry.get === "function") {
                    var el = opts.registry.get(cid);
                    if (el) {
                        el.classList.add("chat-ui-card--outdated");
                        el.setAttribute("data-ui-state", "outdated");
                        if (typeof opts.registry.markOutdated === "function") {
                            opts.registry.markOutdated(el);
                        }
                    }
                }
                n++;
            } else if (t === "send_chat" && a.text) {
                if (typeof opts.sendChat === "function") {
                    opts.sendChat(String(a.text));
                    n++;
                }
            } else if (t === "reload_ui") {
                if (typeof opts.reloadUi === "function") opts.reloadUi();
                else if (typeof window.reloadPreview === "function") window.reloadPreview();
                n++;
            } else if (t === "reload_chat") {
                if (typeof opts.reloadChat === "function") opts.reloadChat();
                else if (typeof window.location !== "undefined") window.location.reload();
                n++;
            } else if (t === "toast") {
                var msg = a.text != null ? String(a.text) : "";
                var isErr = a.level === "error" || a.level === "danger";
                if (typeof opts.toast === "function") opts.toast(msg, isErr);
                else if (typeof window.showToast === "function") window.showToast(msg, isErr);
                else if (msg) console.log("[ui action]", a.level || "info", msg);
                n++;
            } else if (t === "replace_card" && a.ui && opts.registry) {
                var rid = a.card_id;
                var cardEl = rid && typeof opts.registry.get === "function" ? opts.registry.get(rid) : null;
                if (cardEl && typeof window.renderChatUiCard === "function") {
                    var html = window.renderChatUiCard(a.ui);
                    if (html) {
                        var wrap = document.createElement("div");
                        wrap.innerHTML = html;
                        var neu = wrap.firstElementChild;
                        if (neu) {
                            cardEl.replaceWith(neu);
                            if (typeof opts.registry.register === "function") {
                                opts.registry.register(neu);
                            } else if (typeof opts.registry.bindContainer === "function") {
                                // re-scan parent
                                var parent = neu.parentElement;
                                if (parent) opts.registry.bindContainer(parent);
                            }
                        }
                    }
                }
                n++;
            } else if (t === "refetch") {
                // P4 sources.http — no-op until sources poll lands
                n++;
            }
        } catch (eAct) {
            console.warn("[runClientActions]", t, eAct);
        }
    }
    return n;
}

// Browser globals (non-module scripts share one window)
if (typeof window !== "undefined") {
    window.parseToolUiSchema = parseToolUiSchema;
    window.extractUiSchema = extractUiSchema;
    window.normalizeUi = normalizeUi;
    window.detectUiVersion = detectUiVersion;
    window.isComponentType = isComponentType;
    window.renderNode = renderNode;
    window.createCardRegistry = createCardRegistry;
    window.createUiEventBus = createUiEventBus;
    window.applyUiPatch = applyUiPatch;
    window.rememberUiPatchSet = rememberUiPatchSet;
    window.clearUiPatchCache = clearUiPatchCache;
    window.clearListScrollCache = clearListScrollCache;
    window.reapplyUiPatches = reapplyUiPatches;
    window.detachLiveChatUiCards = detachLiveChatUiCards;
    window.reattachLiveChatUiCards = reattachLiveChatUiCards;
    window.setInnerHTMLPreserveLiveCards = setInnerHTMLPreserveLiveCards;
    window.chatUiHydrateWebviewFrames = chatUiHydrateWebviewFrames;
    window.chatUiHydrateLists = chatUiHydrateLists;
    window.chatUiHydrateTables = chatUiHydrateTables;
    window.chatUiHydrateCharts = chatUiHydrateCharts;
    window.chatUiBindChartElement = chatUiBindChartElement;
    window.chatUiBindWheelChain = chatUiBindWheelChain;
    window.chatUiParkCard = chatUiParkCard;
    window.runClientActions = runClientActions;
    window.hydrateRecognizeImagePreview = function (root, mediaUrl, previewFn) {
        if (!root || typeof mediaUrl !== "function") return;
        root.querySelectorAll(".tool-recognize-image").forEach(function (box) {
            const path = box.getAttribute("data-media-path") || "";
            const dataSrc = box.getAttribute("data-image-data") || "";
            const src = dataSrc || (path ? mediaUrl(path) : "");
            if (!src) return;
            const img = document.createElement("img");
            img.className = "tool-recognize-image-preview";
            img.alt = "recognized image";
            img.src = src;
            img.addEventListener("click", function (event) {
                event.stopPropagation();
                if (typeof previewFn === "function") previewFn(src, img.alt);
            });
            box.replaceChildren(img);
        });
    };
    window.formatToolCallFromUi = formatToolCallFromUi;
    window.formatToolResultFromUi = formatToolResultFromUi;
    window.renderChatUiCard = renderChatUiCard;
    window.tryRenderToolTreeCard = tryRenderToolTreeCard;
    window.formatToolCall = formatToolCall;
    window.formatToolResult = formatToolResult;
    window.formatToolResultFull = formatToolResultFull;
    window.formatToolDuration = formatToolDuration;
}
