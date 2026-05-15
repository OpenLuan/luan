/**
 * Shared streaming conversation popup component.
 * Used by /_agent/ (slug dispatch popup).
 *
 * Usage:
 *   const popup = createConversationPopup({
 *     title: "My Agent",
 *     url: "/api/sites/slug/chat",   // SSE/WS endpoint
 *     position: {x: 100, y: 100},    // optional initial position
 *     adminLink: "/_admin/...",       // optional link in header
 *     onClose: () => {},              // called when user closes
 *     onDone: () => {},               // called on "done" event
 *     onStop: () => {},               // optional stop button handler
 *   });
 *   popup.close();  // programmatic close
 *
 * Requires: marked (for markdown), createConnection (from /_shared/connection.js)
 */
function createConversationPopup(opts) {
    const popup = document.createElement("div");
    popup.className = "conv-popup";
    const x = opts.position ? opts.position.x : Math.max(50, (window.innerWidth - 420) / 2);
    const y = opts.position ? opts.position.y : Math.max(50, window.innerHeight * 0.1);
    popup.style.left = x + "px";
    popup.style.top = y + "px";

    const adminLinkHtml = opts.adminLink
        ? `<a class="conv-popup-admin-link" href="${opts.adminLink}" target="_blank" title="Open in admin">⚙</a>`
        : "";

    const stopBtnHtml = opts.onStop
        ? `<button class="conv-popup-stop" title="Stop">&#9632;</button>`
        : "";

    popup.innerHTML = `<div class="conv-popup-header">
        <span class="conv-popup-title">${escPopup(opts.title || "Agent")}</span>
        <span class="conv-popup-status">connecting...</span>
        ${adminLinkHtml}
        ${stopBtnHtml}
        <button class="conv-popup-close">&times;</button>
    </div><div class="conv-popup-body"></div>`;

    document.body.appendChild(popup);

    const header = popup.querySelector(".conv-popup-header");
    const statusEl = popup.querySelector(".conv-popup-status");
    const body = popup.querySelector(".conv-popup-body");
    const closeBtn = popup.querySelector(".conv-popup-close");
    const stopBtn = popup.querySelector(".conv-popup-stop");

    // --- Stop ---
    if (stopBtn && opts.onStop) {
        stopBtn.onclick = () => {
            opts.onStop();
            stopBtn.disabled = true;
            statusEl.textContent = "stopping...";
        };
    }

    // --- Drag ---
    let dragX, dragY, startLeft, startTop;
    header.addEventListener("mousedown", e => {
        if (e.target.closest("button, a")) return;
        dragX = e.clientX; dragY = e.clientY;
        startLeft = popup.offsetLeft; startTop = popup.offsetTop;
        const overlay = document.createElement("div");
        overlay.style.cssText = "position:fixed;inset:0;z-index:99999;cursor:grab;";
        document.body.appendChild(overlay);
        const onMove = ev => {
            const dx = ev.clientX - dragX, dy = ev.clientY - dragY;
            const minVis = 40;
            const maxL = window.innerWidth - minVis;
            popup.style.left = Math.max(minVis - popup.offsetWidth, Math.min(maxL, startLeft + dx)) + "px";
            popup.style.top  = Math.max(0, Math.min(window.innerHeight - header.offsetHeight, startTop + dy)) + "px";
        };
        const onUp = () => {
            document.removeEventListener("mousemove", onMove);
            document.removeEventListener("mouseup", onUp);
            overlay.remove();
        };
        document.addEventListener("mousemove", onMove);
        document.addEventListener("mouseup", onUp);
    });

    // --- Tool detail toggle ---
    // Prefer HTML from formatToolResult (edit_file source diff); else pretty JSON.
    function toggleToolDetail(div) {
        const existing = div.nextElementSibling;
        if (existing && existing.classList && existing.classList.contains("conv-popup-tool-detail")) {
            existing.remove();
            return;
        }
        const wrap = document.createElement("div");
        wrap.className = "conv-popup-tool-detail";
        if (div._detailHtml) {
            wrap.classList.add("tool-detail-html");
            wrap.innerHTML = div._detailHtml;
        } else {
            const pre = document.createElement("pre");
            pre.style.margin = "0";
            pre.style.whiteSpace = "pre-wrap";
            try { pre.textContent = JSON.stringify(JSON.parse(div._detail), null, 2); } catch { pre.textContent = div._detail || ""; }
            wrap.appendChild(pre);
        }
        div.after(wrap);
        chatAutoScroll(body, { force: true });
    }

    // --- State ---
    let conn = null;
    let streamingEl = null;
    let streamingText = "";
    let inThinkTag = false;
    let replayHistory = null;

    // --- Helpers ---
    function removeThinking() {
        const t = body.querySelector(".conv-popup-thinking");
        if (t) t.remove();
    }

    function appendContent(text) {
        if (!text) return;
        const prevReasoning = body.querySelector(".conv-popup-reasoning:last-of-type");
        if (prevReasoning && !streamingEl) prevReasoning.open = false;
        if (!streamingEl) {
            const div = document.createElement("div");
            div.className = "conv-popup-msg conv-popup-assistant";
            div.innerHTML = renderMarkdown(text);
            body.appendChild(div);
            streamingEl = div;
            streamingText = text;
        } else {
            streamingText += text;
            streamingEl.innerHTML = renderMarkdown(streamingText);
        }
    }

    function appendThink(text) {
        if (!text) return;
        streamingEl = null;
        streamingText = "";
        let details = body.querySelector(".conv-popup-reasoning:last-of-type");
        if (!details || details.nextElementSibling) {
            details = document.createElement("details");
            details.className = "conv-popup-msg conv-popup-reasoning";
            details.open = true;
            const summary = document.createElement("summary");
            summary.textContent = "Reasoning";
            details.appendChild(summary);
            const pre = document.createElement("div");
            pre.className = "conv-popup-reasoning-body";
            pre.textContent = text;
            details.appendChild(pre);
            body.appendChild(details);
        } else {
            details.querySelector(".conv-popup-reasoning-body").textContent += text;
        }
    }

    function formatUserContent(content) {
        if (typeof content === "string") return content || "";
        if (!Array.isArray(content)) return content == null ? "" : String(content);
        const texts = content.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
        const nImg = content.filter(p => p && p.type === "image").length;
        if (nImg > 0) {
            const tag = "[" + nImg + " image" + (nImg > 1 ? "s" : "") + "]";
            return texts ? (texts + "\n" + tag) : tag;
        }
        return texts;
    }

    function renderHistoryMsg(msg) {
        if (msg.role === "user") {
            const div = document.createElement("div");
            div.className = "conv-popup-msg conv-popup-user";
            div.textContent = formatUserContent(msg.content);
            body.appendChild(div);
        } else if (msg.role === "assistant") {
            let rawContent = (msg.content || "").trim();
            let reasoning = msg.reasoning || "";
            const thinkMatch = rawContent.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
            if (thinkMatch) {
                reasoning = (reasoning ? reasoning + "\n" : "") + thinkMatch[1];
                rawContent = rawContent.slice(thinkMatch[0].length);
            }
            if (reasoning) {
                const details = document.createElement("details");
                details.className = "conv-popup-msg conv-popup-reasoning";
                const summary = document.createElement("summary");
                summary.textContent = "Reasoning";
                details.appendChild(summary);
                const pre = document.createElement("div");
                pre.className = "conv-popup-reasoning-body";
                pre.textContent = reasoning;
                details.appendChild(pre);
                body.appendChild(details);
            }
            if (rawContent) {
                const div = document.createElement("div");
                div.className = "conv-popup-msg conv-popup-assistant";
                div.innerHTML = renderMarkdown(rawContent);
                body.appendChild(div);
            }
            if (msg.tool_calls) {
                msg.tool_calls.forEach(tc => {
                    const div = document.createElement("div");
                    div.className = "conv-popup-tool";
                    if (typeof formatToolCall === "function") {
                        div.innerHTML = formatToolCall(tc);
                    } else {
                        const name = tc.function ? tc.function.name : (tc.name || "");
                        div.textContent = "\u{1F527} " + name;
                    }
                    const args = tc.function ? tc.function.arguments : "";
                    if (args && args !== "{}") {
                        div.style.cursor = "pointer";
                        div._detail = args;
                        div.onclick = () => toggleToolDetail(div);
                    }
                    body.appendChild(div);
                });
            }
        }
    }

    // --- Event handling ---
    function handleEvent(evt) {
        if (evt.type === "history_begin") {
            replayHistory = [];
            body.innerHTML = "";
            statusEl.textContent = evt.active ? "running..." : "loading...";
            return;
        } else if (evt.type === "history_messages") {
            if (!replayHistory) replayHistory = [];
            const rows = Array.isArray(evt.messages) ? evt.messages : [];
            rows.forEach(msg => replayHistory.push(msg));
            return;
        } else if (evt.type === "history_end") {
            const rows = replayHistory || [];
            body.innerHTML = "";
            rows.forEach(msg => renderHistoryMsg(msg));
            replayHistory = null;
            statusEl.textContent = evt.active ? "running..." : "idle";
            chatAutoScroll(body, { force: true });
            return;
        }
        if (evt.type === "history") {
            body.innerHTML = "";
            (evt.messages || []).forEach(m => renderHistoryMsg(m));
            statusEl.textContent = evt.active ? "running..." : "idle";
            chatAutoScroll(body, { force: true });
        } else if (evt.type === "replay_end") {
            statusEl.textContent = "connected";
        } else if (evt.type === "connected") {
            statusEl.textContent = "running...";
        } else if (evt.type === "user_message") {
            removeThinking();
            const div = document.createElement("div");
            div.className = "conv-popup-msg conv-popup-user";
            div.textContent = formatUserContent(evt.content);
            body.appendChild(div);
            chatAutoScroll(body, { force: true });
        } else if (evt.type === "chunk") {
            statusEl.textContent = "streaming...";
            removeThinking();
            let text = evt.content;
            while (text) {
                if (!inThinkTag) {
                    const idx = text.indexOf("<think>");
                    if (idx !== -1) {
                        const before = text.slice(0, idx);
                        if (before) appendContent(before);
                        inThinkTag = true;
                        text = text.slice(idx + 7);
                    } else {
                        appendContent(text);
                        text = "";
                    }
                } else {
                    const idx = text.indexOf("</think>");
                    if (idx !== -1) {
                        const thinkContent = text.slice(0, idx);
                        if (thinkContent) appendThink(thinkContent);
                        inThinkTag = false;
                        text = text.slice(idx + 8);
                    } else {
                        appendThink(text);
                        text = "";
                    }
                }
            }
            chatAutoScroll(body);
        } else if (evt.type === "thinking_content") {
            removeThinking();
            statusEl.textContent = "reasoning...";
            let el = body.querySelector(".conv-popup-reasoning:last-of-type");
            if (!el || el.nextElementSibling) {
                el = document.createElement("details");
                el.className = "conv-popup-msg conv-popup-reasoning";
                el.open = true;
                const sum = document.createElement("summary");
                sum.textContent = "Reasoning";
                el.appendChild(sum);
                const pre = document.createElement("div");
                pre.className = "conv-popup-reasoning-body";
                el.appendChild(pre);
                body.appendChild(el);
            }
            el.querySelector(".conv-popup-reasoning-body").textContent += evt.content;
            chatAutoScroll(body);
        } else if (evt.type === "thinking") {
            if (!body.querySelector(".conv-popup-thinking")) {
                const div = document.createElement("div");
                div.className = "conv-popup-thinking";
                div.textContent = "Thinking";
                body.appendChild(div);
                chatAutoScroll(body);
            }
            statusEl.textContent = "thinking...";
        } else if (evt.type === "assistant_end") {
            streamingEl = null;
            streamingText = "";
        } else if (evt.type === "tool_call") {
            removeThinking();
            // Tool execution in progress — more accurate than "Thinking".
            let thinkEl = body.querySelector(".conv-popup-thinking");
            if (!thinkEl) {
                thinkEl = document.createElement("div");
                thinkEl.className = "conv-popup-thinking";
                body.appendChild(thinkEl);
            }
            thinkEl.textContent = "Running tools";
            statusEl.textContent = "running tools...";
            const div = document.createElement("div");
            div.className = "conv-popup-tool";
            const argsStr = evt.arguments || "";
            div.dataset.toolCallId = evt.id || evt.tool_call_id || "";
            if (typeof formatToolCall === "function") {
                div.innerHTML = formatToolCall({function: {name: evt.name || "", arguments: argsStr}});
            } else {
                let label = evt.name || "";
                try { const a = JSON.parse(argsStr); if (a.path) label += " " + a.path; } catch {}
                div.textContent = "\u{1F527} " + label;
            }
            if (argsStr && argsStr !== "{}") {
                div.style.cursor = "pointer";
                div._detail = argsStr;
                div.onclick = () => toggleToolDetail(div);
            }
            body.appendChild(div);
            chatAutoScroll(body);
        } else if (evt.type === "tool_result") {
            // Prefer updating the matching tool_call cell with duration; keep result popup optional.
            const callId = evt.tool_call_id || "";
            let callEl = null;
            if (callId) {
                body.querySelectorAll(".conv-popup-tool").forEach(el => {
                    if (el.dataset.toolCallId === callId) callEl = el;
                });
            }
            if (callEl && typeof formatToolCall === "function") {
                const argsStr = evt.arguments || "";
                const content = evt.content || "";
                const toolName = evt.name || "";
                callEl.innerHTML = formatToolCall({function: {name: toolName, arguments: argsStr}}, evt.duration_ms, content);
                callEl.style.cursor = "pointer";
                callEl._detail = content || argsStr;
                // Prefer formatted result (edit_file source diff) when opening detail.
                if (content && typeof formatToolResultFull === "function") {
                    callEl._detailHtml = formatToolResultFull(content, toolName, argsStr);
                } else if (content && typeof formatToolResult === "function") {
                    callEl._detailHtml = formatToolResult(content, toolName, argsStr);
                } else {
                    callEl._detailHtml = null;
                }
                callEl.onclick = () => toggleToolDetail(callEl);
            }
            // Summary stays on the call cell; click expands formatToolResult HTML.
            // Do not append a second full-result row (nowrap strip kills multi-line diffs).
            removeThinking();
            chatAutoScroll(body);
        } else if (evt.type === "retrying") {
            let el = body.querySelector(".conv-popup-thinking");
            if (!el) { el = document.createElement("div"); el.className = "conv-popup-thinking"; body.appendChild(el); }
            const remainingMs = evt.retry_at_ms != null
                ? Math.max(0, evt.retry_at_ms - Date.now())
                : Math.max(0, ((evt.retry_at || 0) - Math.floor(Date.now() / 1000)) * 1000);
            const remaining = Math.ceil(remainingMs / 1000);
            const reason = evt.reason ? ` — ${evt.reason}` : "";
            el.textContent = remaining > 0
                ? `Retrying (${evt.attempt}/${evt.max_retries}) in ${remaining}s${reason}`
                : `Retrying (${evt.attempt}/${evt.max_retries})...${reason}`;
            statusEl.textContent = "retrying...";
        } else if (evt.type === "provider_failover") {
            let el = body.querySelector(".conv-popup-thinking");
            if (!el) { el = document.createElement("div"); el.className = "conv-popup-thinking"; body.appendChild(el); }
            el.textContent = (evt.failed || "provider") + " failed, trying next...";
        } else if (evt.type === "done") {
            streamingEl = null;
            // Mid-loop compact: final=false / continue=true — not turn end.
            const isFinalDone = (typeof isChatTurnFinalDone === "function")
                ? isChatTurnFinalDone(evt)
                : (evt.final !== false && evt.continue !== true);
            if (!isFinalDone) {
                statusEl.textContent = "compacting...";
                // Keep stop button; turn continues after summary.
                return;
            }
            removeThinking();
            statusEl.textContent = "done";
            if (opts.onDone) opts.onDone(evt);
        } else if (evt.type === "error") {
            removeThinking();
            const div = document.createElement("div");
            div.className = "conv-popup-error";
            div.textContent = "Error: " + (evt.content || "unknown");
            body.appendChild(div);
            chatAutoScroll(body, { force: true });
            statusEl.textContent = "error";
        }
    }

    // --- Connect ---
    conn = createConnection({
        url: opts.url,
        threadId: opts.threadId,
        reconnectDelay: 3000,
        onEvent: handleEvent,
        onOpen() { statusEl.textContent = "connected"; },
    });
    conn.start();

    // --- Close ---
    function close() {
        if (conn) { conn.disconnect(); conn = null; }
        popup.remove();
        if (opts.onClose) opts.onClose();
    }

    closeBtn.onclick = close;

    return { el: popup, close, handleEvent };
}

function escPopup(s) {
    if (!s) return "";
    return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}
