// chat-engine.js — Shared chat logic for slug agent (admin) and workspace agent

/**
 * Keep synthetic recognize_image usage visually attached to the tool result.
 * This changes display order only; persisted/provider message order is untouched.
 */
function orderChatMessagesForDisplay(list) {
    if (!Array.isArray(list) || list.length < 3) return list;
    const out = list.slice();
    for (let i = 0; i + 2 < out.length; i++) {
        const tool = out[i];
        const image = out[i + 1];
        const usage = out[i + 2];
        if (!tool || tool.role !== "tool" || !image || image.role !== "user"
            || !Array.isArray(image.content) || !usage || usage.role !== "usage") continue;
        let toolPayload = null;
        if (typeof tool.content === "string") {
            try { toolPayload = JSON.parse(tool.content); } catch (_) {}
        }
        if (!toolPayload || toolPayload.recognized_image !== true
            || !toolPayload.synthetic_user_message) continue;
        const hasImage = image.content.some(part => part && part.type === "image");
        if (!hasImage) continue;
        out.splice(i + 1, 2, usage, image);
        i += 2;
    }
    return out;
}
// Both apps import this module and provide their specific handlers via options.
// Transport: /_shared/connection.js; popup: /_shared/conversation-popup.js.

// ---- SSE / stream helpers (shared by admin + agent app event handlers) ----
/** Mid-loop compact uses final=false or continue=true — not end of turn. */
function isChatTurnFinalDone(event) {
    if (!event || event.type !== "done") return false;
    return event.final !== false && event.continue !== true;
}

// Stream-incomplete responses are persisted server-side as normal assistant history plus a recovery marker.
// The client renders the durable message and ordinary error event like any other turn.

/** Build a provider model <select> option list for both chat surfaces. */
function buildModelSelectOptions(models) {
    const modelMap = {};
    const opts = (Array.isArray(models) ? models : []).map(m => {
        if (typeof m === "string") {
            modelMap[m] = {id: m};
            return `<option value="${esc(m)}">${esc(m)}</option>`;
        }
        if (!m || !m.id) return "";
        modelMap[m.id] = m;
        let label;
        if (m.display_name && m.display_name !== m.id) {
            label = m.display_name + "  (" + m.id + ")";
        } else {
            label = m.id;
        }
        const extras = [];
        if (m.context_length) extras.push((m.context_length / 1000).toFixed(0) + "k ctx");
        if (m.supports_tools === false) extras.push("no tools");
        if (m.preview) extras.push("preview");
        if (extras.length) label += "  (" + extras.join(", ") + ")";
        return `<option value="${esc(m.id)}">${esc(label)}</option>`;
    }).filter(Boolean);
    const selectLabel = window.LuanI18n ? window.LuanI18n.t("Select model") : "Select model";
    return {
        modelMap,
        html: `<option value="">-- ${esc(selectLabel)} --</option>` + opts.join(""),
    };
}

/** Build optimistic content in the same order as multimodal.build_user_content. */
function buildOptimisticUserContent(text, images, docs) {
    const annotatedText = (typeof window.chatSkillAnnotateContent === "function")
        ? window.chatSkillAnnotateContent(text)
        : text;
    if ((!images || !images.length) && (!docs || !docs.length)) return annotatedText;
    const parts = [];
    if (annotatedText) parts.push({ type: "text", text: annotatedText });
    (docs || []).forEach(doc => parts.push({ type: "document", mime: doc.mime, data: doc.data }));
    (images || []).forEach(img => parts.push({ type: "image", mime: img.mime, data: img.data }));
    return parts;
}

function stripSkillReferenceAnnotation(text) {
    if (typeof text !== "string") return text;
    return text.replace(/^\[AI skill references:[^\n]*\]\n/, "");
}

/** Compare user content while allowing local attachment data to become a durable path. */
function userContentsEqual(a, b) {
    if (a === b) return true;
    if (a == null || b == null) return false;
    if (typeof a === "string" || typeof b === "string") {
        return typeof a === "string" && typeof b === "string"
            && stripSkillReferenceAnnotation(a) === stripSkillReferenceAnnotation(b);
    }
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) {
        const pa = a[i], pb = b[i];
        if (!pa || !pb || pa.type !== pb.type) return false;
        if (pa.type === "text") {
            if (stripSkillReferenceAnnotation(pa.text || "") !== stripSkillReferenceAnnotation(pb.text || "")) return false;
        } else if (pa.type === "image" || pa.type === "document") {
            const fallbackMime = pa.type === "image" ? "image/png" : "application/octet-stream";
            if ((pa.mime || fallbackMime).toLowerCase() !== (pb.mime || fallbackMime).toLowerCase()) return false;
            const aData = pa.data || "", bData = pb.data || "";
            const aPath = pa.path || "", bPath = pb.path || "";
            if ((!aData && !aPath) || (!bData && !bPath)) return false;
            if (aData && bData && aData !== bData) return false;
            if (aPath && bPath && aPath !== bPath) return false;
            if ((aData && bPath) || (aPath && bData)) continue;
        } else if (JSON.stringify(pa) !== JSON.stringify(pb)) {
            return false;
        }
    }
    return true;
}

// ---- Think Tag Parser ----
// Streaming think tag state machine. Call processChunk() with each chunk.
// Returns {thinkContent, normalContent} for rendering.
function createThinkTagParser() {
    let inThinkTag = false;
    return {
        get inThinkTag() { return inThinkTag; },
        set inThinkTag(v) { inThinkTag = v; },
        reset() { inThinkTag = false; },
        // Process a text chunk. Calls callbacks for think and normal content.
        processChunk(text, onContent, onThink) {
            while (text) {
                if (!inThinkTag) {
                    const idx = text.indexOf("<think>");
                    if (idx !== -1) {
                        const before = text.slice(0, idx);
                        if (before) onContent(before);
                        inThinkTag = true;
                        text = text.slice(idx + 7);
                    } else {
                        onContent(text);
                        text = "";
                    }
                } else {
                    const idx = text.indexOf("</think>");
                    if (idx !== -1) {
                        const thinkContent = text.slice(0, idx);
                        if (thinkContent) onThink(thinkContent);
                        inThinkTag = false;
                        text = text.slice(idx + 8);
                    } else {
                        onThink(text);
                        text = "";
                    }
                }
            }
        }
    };
}

// ---- Retry Countdown ----
function createRetryCountdown() {
    let timer = null;
    return {
        get timer() { return timer; },
        start(el, attempt, maxRetries, retryAt, reason, retryAtMs) {
            if (timer) clearInterval(timer);
            const update = () => {
                const remainingMs = retryAtMs != null
                    ? Math.max(0, retryAtMs - Date.now())
                    : Math.max(0, (retryAt - Math.floor(Date.now() / 1000)) * 1000);
                const remaining = Math.ceil(remainingMs / 1000);
                const retryReason = reason ? ` — ${reason}` : "";
                el.innerHTML = "";
                if (remaining <= 0) {
                    el.textContent = `Retrying (${attempt}/${maxRetries})...${retryReason}`;
                    clearInterval(timer);
                    timer = null;
                } else {
                    el.textContent = `Retrying (${attempt}/${maxRetries}) in ${remaining}s${retryReason}`;
                }
            };
            update();
            timer = setInterval(update, 1000);
        },
        cancel() {
            if (timer) { clearInterval(timer); timer = null; }
        }
    };
}

// ---- Exec JS Approval Dialog ----
function showExecJsConfirm(code, mode) {
    const autoApprove = mode === "auto_approve";
    const autoLabel = autoApprove ? "Auto-approve" : "Auto-deny";
    return new Promise((resolve) => {
        const overlay = document.createElement("div");
        overlay.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.5);z-index:99999;display:flex;align-items:center;justify-content:center";
        const dialog = document.createElement("div");
        dialog.style.cssText = "background:#1e1e2e;color:#cdd6f4;border-radius:8px;padding:24px;max-width:700px;width:90%;font-family:monospace;box-shadow:0 4px 24px rgba(0,0,0,.4)";
        dialog.innerHTML = `<div style="font-weight:bold;margin-bottom:12px;color:#f38ba8;font-size:14px">⚠ exec_js requires approval</div>
<pre style="background:#313244;padding:12px;border-radius:4px;overflow-x:auto;font-size:12px;max-height:300px;overflow-y:auto;white-space:pre-wrap;word-break:break-word">${code.replace(/&/g,"&amp;").replace(/</g,"&lt;")}</pre>
<div style="margin-top:14px;display:flex;gap:8px;flex-wrap:wrap">
<button id="ej-once" style="padding:6px 14px;border-radius:4px;border:none;background:#a6e3a1;color:#1e1e2e;cursor:pointer">Allow once</button>
<button id="ej-session" style="padding:6px 14px;border-radius:4px;border:none;background:#89b4fa;color:#1e1e2e;cursor:pointer">Allow this session</button>
<button id="ej-deny" style="padding:6px 14px;border-radius:4px;border:none;background:#f38ba8;color:#1e1e2e;cursor:pointer">Deny</button>
</div>
<div id="ej-timer" style="margin-top:8px;font-size:11px;color:#6c7086">${autoLabel} in 30s</div>`;
        overlay.appendChild(dialog);
        document.body.appendChild(overlay);
        let countdown = 30;
        const timer = setInterval(() => {
            if (document.hidden) return;
            countdown--;
            const el = document.getElementById("ej-timer");
            if (el) el.textContent = `${autoLabel} in ${countdown}s`;
            if (countdown <= 0) { cleanup(); resolve(autoApprove ? "once" : "timeout"); }
        }, 1000);
        function cleanup() { clearInterval(timer); overlay.remove(); }
        dialog.querySelector("#ej-once").onclick = () => { cleanup(); resolve("once"); };
        dialog.querySelector("#ej-session").onclick = () => { cleanup(); resolve("session"); };
        dialog.querySelector("#ej-deny").onclick = () => { cleanup(); resolve("deny"); };
    });
}

// ---- Send Button ----
// Two-line layout: primary label centered, shortcut under it as (KEY) in small type.
// Keys are full uppercase (ESC, ENTER, CTRL+ENTER).
function formatSendKeyHint(raw) {
    const s = (raw || localStorage.getItem("chat_send_key") || "enter").toString();
    return s.split("+").map((part) => part.trim().toUpperCase()).filter(Boolean).join("+");
}

function updateSendButtonBase(btnId, loading, sendKeyLabel) {
    const btn = document.getElementById(btnId);
    if (!btn) return;
    if (loading) {
        btn.innerHTML = `<span class="send-label">■</span><span class="send-key-hint">(ESC)</span>`;
        btn.classList.add("stop-btn");
    } else {
        const key = formatSendKeyHint(sendKeyLabel);
        const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
        btn.innerHTML = `<span class="send-label">${tr("Send")}</span><span class="send-key-hint">(${key})</span>`;
        btn.classList.remove("stop-btn");
    }
}

// ---- Network / fetch error message for chat UI ----
// Browser TypeError "Failed to fetch" when server is down is opaque; rewrite it.
function formatChatNetworkError(err, fallback) {
    const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
    const offlineMsg = tr("Unable to reach the server. Please check that the service is running and try again.");
    const raw = (err && (err.message || err.error)) || fallback || "Request failed";
    const s = String(raw);
    // Chromium: "Failed to fetch"; Firefox: "NetworkError when attempting to fetch resource."
    // Safari: "Load failed" / "The Internet connection appears to be offline."
    if (/failed to fetch|networkerror|load failed|internet connection appears to be offline|network request failed/i.test(s)) {
        return offlineMsg;
    }
    if (typeof navigator !== "undefined" && navigator.onLine === false) {
        return offlineMsg;
    }
    return s;
}

// ---- Usage Display ----

function formatTokenCount(n) {
    if (n >= 1000000) return (n / 1000000).toFixed(1).replace(/\.0$/, "") + "M";
    if (n >= 10000) return Math.round(n / 1000) + "K";
    if (n >= 1000) return (n / 1000).toFixed(1).replace(/\.0$/, "") + "K";
    return String(n);
}

/**
 * Update the usage badge element.
 * Main text: compact "85.4K / 1024K (8%)"
 * Tooltip (title): full detail including cache stats.
 */
function updateUsageDisplay(elId, usage, providers, providerName) {
    const el = document.getElementById(elId);
    if (!el) return;
    if (!usage) {
        el.textContent = "";
        el.title = "";
        return;
    }
    const p = usage.prompt_tokens || 0;
    const c = usage.completion_tokens || 0;
    const total = p + c;
    const cached = usage.cached_tokens || 0;
    const cacheCreation = usage.cache_creation_tokens || 0;
    const provider = (providers || []).find(pr => pr.name === providerName) || (providers || [])[0];
    const ctx = provider && Number(provider.context_length);
    const maxOutput = provider && Number(provider.max_tokens);
    const availableCtx = Number.isFinite(ctx) && ctx > 0
        ? Math.max(0, ctx - (Number.isFinite(maxOutput) && maxOutput > 0 ? maxOutput : 0))
        : null;

    // Main text — compact. The denominator is the input budget after reserving
    // the provider's configured maximum output tokens.
    let text;
    if (availableCtx != null) {
        const pct = availableCtx > 0 ? Math.round(total / availableCtx * 100) : 0;
        text = `${formatTokenCount(total)} / ${formatTokenCount(availableCtx)} (${pct}%)`;
    } else {
        text = `${formatTokenCount(p)} in / ${formatTokenCount(c)} out`;
    }
    el.textContent = text;

    // Tooltip — full detail
    const tipParts = [`${total.toLocaleString()} tokens`];
    if (availableCtx != null) {
        tipParts[0] += ` / ${availableCtx.toLocaleString()} input budget`;
        if (Number.isFinite(ctx) && ctx > 0) tipParts.push(`context window: ${ctx.toLocaleString()}`);
        if (Number.isFinite(maxOutput) && maxOutput > 0) tipParts.push(`max output: ${maxOutput.toLocaleString()}`);
    }
    tipParts.push(`prompt: ${p.toLocaleString()}, completion: ${c.toLocaleString()}`);
    if (cached > 0) tipParts.push(`cached: ${cached.toLocaleString()}`);
    if (cacheCreation > 0) tipParts.push(`cache write: ${cacheCreation.toLocaleString()}`);
    el.title = tipParts.join("\n");
}

// ---- Chat Auto-Scroll ----
// Stick-to-bottom must NOT re-measure distance *after* content grew: a single
// tall insert (tool cell, UI card, markdown block) can push the previous bottom
// more than the threshold, so "near bottom?" becomes false and scrolling stops
// even though the user never left the bottom. Track sticky on scroll events and
// re-pin while sticky when content or children resize.
var CHAT_NEAR_BOTTOM_PX = 80;
var _chatScrollStates = (typeof WeakMap !== "undefined") ? new WeakMap() : null;

function chatIsNearBottom(container) {
    if (!container) return false;
    return container.scrollHeight - container.scrollTop - container.clientHeight < CHAT_NEAR_BOTTOM_PX;
}

function _chatScrollPin(container, st) {
    if (!container) return;
    if (st) st._prog = true;
    container.scrollTop = container.scrollHeight;
    // Clear programmatic flag after layout; scroll listener ignores _prog.
    if (st) {
        if (typeof requestAnimationFrame === "function") {
            requestAnimationFrame(function () {
                requestAnimationFrame(function () { st._prog = false; });
            });
        } else {
            setTimeout(function () { st._prog = false; }, 0);
        }
    }
}

function _chatScrollEnsure(container) {
    if (!container || !_chatScrollStates) return null;
    var st = _chatScrollStates.get(container);
    if (st) return st;

    st = {
        sticky: chatIsNearBottom(container),
        // User is scrolling inside a child (reasoning body, cards, ...) — the
        // container geometry does not change, so stickiness must be suspended
        // explicitly or re-pin would yank the page back to the bottom.
        inChild: false,
        _prog: false,
        ro: null,
        mo: null,
        onScroll: null,
    };
    _chatScrollStates.set(container, st);

    // Capture phase: scroll events on descendants (reasoning bodies, card
    // lists, ...) bubble nowhere, so listen in capture to see them. Scrolling
    // inside a child means the user is reading content — detach from bottom.
    st.onScroll = function (ev) {
        if (st._prog) return;
        if (!container.isConnected) return;
        if (ev && ev.target && ev.target !== container) {
            st.inChild = true;
            st.sticky = false;
            return;
        }
        st.inChild = false;
        st.sticky = chatIsNearBottom(container);
    };
    container.addEventListener("scroll", st.onScroll, { passive: true, capture: true });

    function rePinIfSticky() {
        if (st.inChild || !st.sticky || !container.isConnected) return;
        _chatScrollPin(container, st);
    }

    if (typeof ResizeObserver !== "undefined") {
        st.ro = new ResizeObserver(function () { rePinIfSticky(); });
        // Container size (panel resize) and each direct child (message/card growth).
        try { st.ro.observe(container); } catch (e) {}
        for (var i = 0; i < container.children.length; i++) {
            try { st.ro.observe(container.children[i]); } catch (e2) {}
        }
    }

    if (typeof MutationObserver !== "undefined") {
        st.mo = new MutationObserver(function (records) {
            if (st.ro) {
                for (var r = 0; r < records.length; r++) {
                    var rec = records[r];
                    if (rec.type !== "childList") continue;
                    var added = rec.addedNodes;
                    for (var a = 0; a < added.length; a++) {
                        var n = added[a];
                        if (n && n.nodeType === 1) {
                            try { st.ro.observe(n); } catch (e3) {}
                        }
                    }
                }
            }
            rePinIfSticky();
        });
        st.mo.observe(container, { childList: true });
    }

    return st;
}

// opts.force — pin regardless of sticky (e.g. after renderChat captured wasNearBottom).
function chatAutoScroll(container, opts) {
    if (!container) return;
    var st = _chatScrollEnsure(container);
    var force = opts && opts.force;
    // First paint / no WeakMap: fall back to geometry.
    if (!st) {
        if (force || chatIsNearBottom(container)) container.scrollTop = container.scrollHeight;
        return;
    }
    // User is reading inside a child (reasoning body, cards, ...): the container
    // geometry still looks "near bottom", but re-pinning would yank them away.
    // force (renderChat recovery) must respect this too — P4 reconcile keeps DOM
    // in place, so skipping the pin loses nothing.
    if (st.inChild) return;
    // User scrolled back to bottom between updates — re-stick.
    if (!st.sticky && chatIsNearBottom(container)) st.sticky = true;
    if (force) st.sticky = true;
    if (st.sticky || force) _chatScrollPin(container, st);
}

// ---- Streaming Content Appender ----
// Creates appendContentChunk / appendThinkChunk helpers for a message array.
// opts: {messages, renderFn, containerId, getLoading, setLoading, setThinking}

// Programmatic scroll of a child element (e.g. reasoning body auto-follow while
// streaming). Only pins the child when the user is following the bottom, and
// marks _prog so the capture scroll listener does not treat it as user input.
function chatChildAutoScroll(container, el) {
    if (!el || !container) return;
    var st = _chatScrollStates ? _chatScrollStates.get(container) : null;
    // Not tracked: fall back to plain geometry pin.
    if (!st) { el.scrollTop = el.scrollHeight; return; }
    // User is reading inside this (or another) child or left the bottom:
    // do not fight them by forcing the child to its end.
    if (st.inChild || !st.sticky) return;
    st._prog = true;
    el.scrollTop = el.scrollHeight;
    if (typeof requestAnimationFrame === "function") {
        requestAnimationFrame(function () {
            requestAnimationFrame(function () { st._prog = false; });
        });
    } else {
        setTimeout(function () { st._prog = false; }, 0);
    }
}

function createStreamingAppender(opts) {
    let streamingEl = null;
    let reasoningEl = null;

    function appendContentChunk(text) {
        if (!text) return;
        opts.setThinking(false);
        // After thinking, streamingEl is cleared; reuse open stream assistant.
        const last = opts.messages[opts.messages.length - 1];
        if (last && last.role === "assistant" && last.id == null) {
            last.content = (last.content || "") + text;
            if (streamingEl) {
                streamingEl.innerHTML = renderMarkdown(last.content);
                chatAutoScroll(document.getElementById(opts.containerId));
            } else {
                opts.renderFn();
                const container = document.getElementById(opts.containerId);
                streamingEl = container ? container.querySelector(".chat-assistant:last-of-type") : null;
                reasoningEl = null;
            }
            return;
        }
        opts.messages.push({role: "assistant", content: text});
        opts.renderFn();
        const container = document.getElementById(opts.containerId);
        streamingEl = container ? container.lastElementChild : null;
        reasoningEl = null;
    }

    function appendThinkChunk(text) {
        if (!text) return;
        const last = opts.messages[opts.messages.length - 1];
        const isNewMsg = !(last && last.role === "assistant");
        if (isNewMsg) {
            opts.messages.push({role: "assistant", content: "", reasoning: text});
        } else {
            last.reasoning = (last.reasoning || "") + text;
        }
        streamingEl = null;
        const msgIdx = opts.messages.length - 1;
        if (!reasoningEl || isNewMsg) {
            opts.renderFn();
            const container = document.getElementById(opts.containerId);
            const details = container.querySelectorAll(".chat-reasoning");
            const lastDetails = details[details.length - 1];
            reasoningEl = lastDetails ? lastDetails.querySelector(".reasoning-body") : null;
        } else {
            const body = opts.messages[msgIdx].reasoning || "";
            reasoningEl.innerHTML = renderMarkdown(body, { plain: true });
            chatChildAutoScroll(document.getElementById(opts.containerId), reasoningEl);
            chatAutoScroll(document.getElementById(opts.containerId));
        }
    }

    return {
        appendContentChunk,
        appendThinkChunk,
        reset() { streamingEl = null; reasoningEl = null; },
        get streamingEl() { return streamingEl; }
    };
}

// ---- Message timestamps (user send / assistant receive = chat_message.created_at) ----
/** Format unix seconds for a chat bubble footer. Same-day → time only. */
function formatChatMsgTime(ts) {
    const n = Number(ts);
    if (!n) return "";
    try {
        const d = new Date(n * 1000);
        if (isNaN(d.getTime())) return "";
        const now = new Date();
        const sameDay = d.getFullYear() === now.getFullYear()
            && d.getMonth() === now.getMonth()
            && d.getDate() === now.getDate();
        if (sameDay) {
            return d.toLocaleTimeString(undefined, {
                hour: "2-digit", minute: "2-digit", second: "2-digit",
            });
        }
        if (d.getFullYear() === now.getFullYear()) {
            return d.toLocaleString(undefined, {
                month: "short", day: "numeric",
                hour: "2-digit", minute: "2-digit", second: "2-digit",
            });
        }
        return d.toLocaleString(undefined, {
            year: "numeric", month: "short", day: "numeric",
            hour: "2-digit", minute: "2-digit", second: "2-digit",
        });
    } catch (_) {
        return "";
    }
}

// ---- Chat message info popover (provider extra usage stats) ----------------
// Injected once; shared by admin + agent chat.
(function injectChatMsgInfoStyles() {
    if (typeof document === "undefined" || document.getElementById("chat-msg-info-styles")) return;
    const st = document.createElement("style");
    st.id = "chat-msg-info-styles";
    st.textContent =
        ".chat-msg-info-btn{display:inline-block;margin-left:6px;padding:0 4px;border:0;" +
        "border-radius:4px;background:transparent;color:inherit;font-size:10px;line-height:1.4;" +
        "cursor:pointer;opacity:.85;vertical-align:baseline;user-select:none;-webkit-user-select:none}" +
        ".chat-msg-info-btn:hover{opacity:1;background:rgba(127,127,127,.18)}" +
        ".chat-msg-info-pop-backdrop{position:fixed;inset:0;z-index:9990;background:rgba(0,0,0,.55);" +
        "display:flex;align-items:center;justify-content:center;padding:24px}" +
        ".chat-msg-info-pop{position:relative;width:min(620px,100%);max-width:100%;" +
        "max-height:78vh;overflow:auto;box-sizing:border-box;padding:14px 18px 16px;border-radius:12px;" +
        "border:1px solid rgba(127,127,127,.25);background:var(--surface,#1c1e26);" +
        "color:var(--text,#e8e8ea);box-shadow:0 12px 40px rgba(0,0,0,.5);font-size:12px;line-height:1.55}" +
        ".chat-msg-info-pop h4{margin:0 0 6px;font-size:12px;font-weight:700;letter-spacing:.3px;opacity:.85}" +
        ".chat-msg-info-pop table{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}" +
        ".chat-msg-info-pop td{padding:3px 6px;border-bottom:1px solid rgba(127,127,127,.12)}" +
        ".chat-msg-info-pop td.k{color:inherit;opacity:.55;white-space:nowrap;width:1%;padding-left:0;vertical-align:top}" +
        ".chat-msg-info-pop td.v{text-align:right;word-break:break-word}" +
        ".chat-msg-info-close{position:absolute;top:6px;right:8px;padding:2px 9px;border:0;border-radius:6px;" +
        "background:transparent;color:inherit;font-size:15px;line-height:1.3;cursor:pointer;opacity:.7}" +
        ".chat-msg-info-close:hover{opacity:1;background:rgba(127,127,127,.18)}" +
        ".chat-msg-info-pop details{margin-top:10px}" +
        ".chat-msg-info-pop summary{cursor:pointer;opacity:.7;font-weight:600}" +
        ".chat-msg-info-pop pre{white-space:pre-wrap;word-break:break-all;margin:6px 0 0;padding:8px;" +
        "border-radius:6px;background:rgba(0,0,0,.28);max-height:320px;overflow:auto;font-size:11px;line-height:1.45}";
    (document.head || document.documentElement).appendChild(st);
    document.addEventListener("click", () => closeChatMsgInfoPops());
    document.addEventListener("keydown", (ev) => {
        if (ev.key === "Escape" && closeChatMsgInfoPops()) {
            ev.preventDefault();
            ev.stopPropagation();
        }
    }, true);
})();

const CHAT_MSG_INFO_KEYS = [
    "tok_s", "decode_tok_s", "ttft_s", "prompt_tps", "end_to_end_tok_s",
    "finish_reason", "generation_mode", "mtp_depth", "accepted_drafts",
    "rejected_drafts", "verify_calls", "drafted_tokens", "correction_tokens",
    "bonus_tokens", "cached_tokens", "cache_source", "ssd_cache_hit",
    "session_id", "context_len", "remaining_context_tokens", "server_seed",
    "request_id", "active_memory_bytes", "peak_memory_bytes",
];

function closeChatMsgInfoPops() {
    const pops = document.querySelectorAll(".chat-msg-info-pop-backdrop, .chat-msg-info-pop");
    pops.forEach(p => {
        if (p.parentNode) p.parentNode.removeChild(p);
    });
    return pops.length > 0;
}

function appendChatMsgInfoButton(el, usage, model, timeText) {
    if (!el || !usage) return;
    const hasInfo = Boolean(usage.raw_stats || usage.reasoning_tokens
        || usage.cost != null || usage.traffic_type || usage.cached_tokens || usage.cache_read_input_tokens
        || usage.cache_creation_tokens || usage.cache_creation_input_tokens);
    const oldBtn = el.querySelector(".chat-msg-info-btn");
    if (oldBtn) oldBtn.remove();
    if (!hasInfo) return;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "chat-msg-info-btn";
    btn.title = "Response details";
    btn.textContent = "ℹ";
    btn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        if (document.querySelector(".chat-msg-info-pop-backdrop")) { closeChatMsgInfoPops(); return; }
        const backdrop = document.createElement("div");
        backdrop.className = "chat-msg-info-pop-backdrop";
        const pop = document.createElement("div");
        pop.className = "chat-msg-info-pop";
        pop.innerHTML = chatMsgInfoPopoverHtml(usage, model, timeText);
        const closeBtn = document.createElement("button");
        closeBtn.type = "button";
        closeBtn.className = "chat-msg-info-close";
        closeBtn.textContent = "×";
        closeBtn.title = "Close";
        closeBtn.addEventListener("click", (e2) => { e2.stopPropagation(); closeChatMsgInfoPops(); });
        pop.insertBefore(closeBtn, pop.firstChild);
        pop.addEventListener("click", (e2) => e2.stopPropagation());
        backdrop.appendChild(pop);
        backdrop.addEventListener("click", closeChatMsgInfoPops);
        document.body.appendChild(backdrop);
    });
    el.appendChild(btn);
}

function chatMsgCostAmount(v) {
    if (typeof v === "number" || typeof v === "string") return v;
    if (v && typeof v === "object") return v.amount ?? v.value;
    return null;
}

function formatChatMsgCost(v) {
    const amount = chatMsgCostAmount(v);
    if (amount == null || amount === "") return "";
    const n = Number(amount);
    return Number.isFinite(n) ? n.toFixed(5) : "";
}

function chatMsgCopilotAiu(usage) {
    const value = Number(usage && usage.raw_stats && usage.raw_stats.copilot_usage
        && usage.raw_stats.copilot_usage.total_nano_aiu);
    return Number.isFinite(value) && value >= 0 ? value / 1000000000 : null;
}

function chatMsgInfoPopoverHtml(usage, model, timeText) {
    const escH = (s) => String(s == null ? "" : s)
        .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
    const fmt = (n) => typeof formatTokenCount === "function" ? formatTokenCount(n) : n;
    // Non-integer numbers → one decimal place (tok/s, ttft_s, ...).
    const fmtNum = (v) => (typeof v === "number" && !Number.isInteger(v)) ? v.toFixed(1) : String(v);
    const fmtCost = formatChatMsgCost;
    const copilotAiu = chatMsgCopilotAiu(usage);
    let html = "";
    if (model) html += `<h4>${escH(model)}</h4>`;
    if (timeText) html += `<div style="opacity:.5;margin-bottom:6px">${escH(timeText)}</div>`;
    const usageRows = [
        ["prompt", usage.prompt_tokens, fmt], ["completion", usage.completion_tokens, fmt],
        ["total", usage.total_tokens, fmt], ["cached", usage.cached_tokens, fmt],
        ["reasoning", usage.reasoning_tokens, fmt], ["cache created", usage.cache_creation_tokens, fmt],
        ["traffic", usage.traffic_type, String],
    ];
    if (copilotAiu != null) usageRows.push(["AIU", copilotAiu.toFixed(6), String]);
    else usageRows.push(["cost", usage.cost, fmtCost]);
    const filteredUsageRows = usageRows.filter(r => r[1] != null);
    if (filteredUsageRows.length) {
        html += "<table>";
        for (const r of filteredUsageRows) {
            const label = r[0] === "cost" && typeof tr === "function" ? tr("Cost")
                : r[0] === "AIU" && typeof tr === "function" ? tr("AIU")
                : r[0] === "traffic" ? (typeof tr === "function" ? tr("Traffic type") : "Traffic type") : r[0];
            html += `<tr><td class="k">${escH(label)}</td><td class="v">${escH(r[2](r[1]))}</td></tr>`;
        }
        html += "</table>";
    }
    const stats = usage.raw_stats;
    if (stats && typeof stats === "object") {
        const rows = [];
        for (const k of CHAT_MSG_INFO_KEYS) {
            const v = stats[k];
            if (v === undefined || v === null || v === "") continue;
            const vs = typeof v === "object" ? JSON.stringify(v) : fmtNum(v);
            rows.push([k, vs]);
        }
        if (rows.length) {
            html += `<h4 style="margin-top:10px">Provider stats</h4><table>`;
            for (const r of rows) html += `<tr><td class="k">${escH(r[0])}</td><td class="v">${escH(r[1])}</td></tr>`;
            html += "</table>";
        }
    }
    html += `<details><summary>Raw JSON</summary><pre>${escH(JSON.stringify(usage, null, 2))}</pre></details>`;
    return html;
}

/** Direct-child .chat-msg-time footer inside the bubble.
 *  Bubbles show only receive time and optional returned model. Per-request
 *  usage is rendered separately as a role=usage message immediately after the
 *  related assistant/tool/widget content. */
function setChatMsgTime(el, ts, usage, model) {
    if (!el) return;
    usage = null;
    model = null;
    const text = formatChatMsgTime(ts);
    let timeEl = null;
    if (el.children) {
        for (let i = 0; i < el.children.length; i++) {
            const c = el.children[i];
            if (c && c.classList && c.classList.contains("chat-msg-time")) {
                timeEl = c;
                break;
            }
        }
    }
    if (!text && !usage && !model) {
        if (timeEl && timeEl.parentNode) timeEl.parentNode.removeChild(timeEl);
        if (el.dataset) delete el.dataset.createdAt;
        return;
    }
    const fmt = (n) => typeof formatTokenCount === "function" ? formatTokenCount(n) : n;
    // Build display: "10:23:45 · gpt-4.1 ↑84K ↓649 ↻12K ⊕51K 0.42000"
    let metaText = "";
    let cacheReadText = "";
    let cacheWriteText = "";
    let cacheReadStart = -1;
    let cacheWriteStart = -1;
    if (model) metaText += " · " + String(model);
    if (usage) {
        const p = usage.prompt_tokens || 0;
        const c = usage.completion_tokens || 0;
        const cached = usage.cached_tokens || usage.cache_read_input_tokens || 0;
        const cacheCreated = usage.cache_creation_tokens || usage.cache_creation_input_tokens || 0;
        if (p || c) metaText += " ↑" + fmt(p) + " ↓" + fmt(c);
        if (cached) {
            cacheReadText = " ↻" + fmt(cached);
            cacheReadStart = (text || "").length + metaText.length;
            metaText += cacheReadText;
        }
        if (cacheCreated) {
            cacheWriteText = " ⊕" + fmt(cacheCreated);
            cacheWriteStart = (text || "").length + metaText.length;
            metaText += cacheWriteText;
        }
        const costText = formatChatMsgCost(usage.cost);
        if (costText) metaText += " " + costText;
    }
    const fullText = (text || "") + metaText;
    const key = String(Math.floor(Number(ts) || 0)) + (metaText || "");
    const hasInfo = Boolean(usage && (usage.raw_stats || usage.reasoning_tokens
        || usage.cost != null || usage.traffic_type || usage.cached_tokens || usage.cache_read_input_tokens
        || usage.cache_creation_tokens || usage.cache_creation_input_tokens));
    if (el.dataset && el.dataset.createdAt === key && timeEl && timeEl._timeText === fullText) {
        return;
    }
    if (!timeEl) {
        timeEl = document.createElement("div");
        timeEl.className = "chat-msg-time";
        el.appendChild(timeEl);
    }
    timeEl.textContent = fullText;
    const cacheParts = [];
    if (cacheReadStart >= 0) cacheParts.push({start: cacheReadStart, text: cacheReadText, className: "chat-msg-cache-read"});
    if (cacheWriteStart >= 0) cacheParts.push({start: cacheWriteStart, text: cacheWriteText, className: "chat-msg-cache-write"});
    if (cacheParts.length) {
        timeEl.textContent = "";
        let cursor = 0;
        for (const part of cacheParts) {
            timeEl.appendChild(document.createTextNode(fullText.slice(cursor, part.start)));
            const cacheEl = document.createElement("span");
            cacheEl.className = part.className;
            cacheEl.textContent = part.text;
            timeEl.appendChild(cacheEl);
            cursor = part.start + part.text.length;
        }
        timeEl.appendChild(document.createTextNode(fullText.slice(cursor)));
    }
    timeEl._timeText = fullText;
    const oldBtn = timeEl.querySelector(".chat-msg-info-btn");
    if (oldBtn) oldBtn.remove();
    if (hasInfo && !oldBtn) {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "chat-msg-info-btn";
        btn.title = "Response details";
        btn.textContent = "ℹ";
        btn.addEventListener("click", (ev) => {
            ev.stopPropagation();
            if (document.querySelector(".chat-msg-info-pop-backdrop")) { closeChatMsgInfoPops(); return; }
            const backdrop = document.createElement("div");
            backdrop.className = "chat-msg-info-pop-backdrop";
            const pop = document.createElement("div");
            pop.className = "chat-msg-info-pop";
            pop.innerHTML = chatMsgInfoPopoverHtml(usage, model, fullText);
            const closeBtn = document.createElement("button");
            closeBtn.type = "button";
            closeBtn.className = "chat-msg-info-close";
            closeBtn.textContent = "×";
            closeBtn.title = "Close";
            closeBtn.addEventListener("click", (e2) => { e2.stopPropagation(); closeChatMsgInfoPops(); });
            pop.insertBefore(closeBtn, pop.firstChild);
            pop.addEventListener("click", (e2) => e2.stopPropagation());
            backdrop.appendChild(pop);
            document.body.appendChild(backdrop);
        });
        timeEl.appendChild(btn);
    } else if (!hasInfo && oldBtn) {
        oldBtn.parentNode.removeChild(oldBtn);
    }
    if (el.dataset) el.dataset.createdAt = key;
}

// ---- Context Menu (Copy content/widget / interrupt tool result) ----
// opts (optional):
//   onInterruptToolCall(toolCallId) -> void|Promise  — clear large result, keep call/result pair
//   isBusy() -> boolean                               — disable while agent runs
//
// Copy targets: user/assistant prose (data-raw preferred), widget cards (data-raw or visible text).
function setChatMsgCopyRaw(el, text) {
    if (!el) return;
    if (text == null || text === "") {
        if (el.dataset) delete el.dataset.raw;
        return;
    }
    el.dataset.raw = String(text);
}

function chatMsgCopyText(msgEl) {
    if (!msgEl) return "";
    if (msgEl.dataset && msgEl.dataset.raw != null && msgEl.dataset.raw !== "") {
        return String(msgEl.dataset.raw);
    }
    // Widget card: prefer card body text (skip pure chrome if possible).
    const card = (msgEl.classList && msgEl.classList.contains("chat-ui-card"))
        ? msgEl
        : (msgEl.querySelector && msgEl.querySelector(".chat-ui-card"));
    if (card) {
        if (card.dataset && card.dataset.raw) return String(card.dataset.raw);
        const body = card.querySelector(".chat-ui-card-body");
        const strip = card.querySelector(".chat-ui-card-strip");
        const parts = [];
        if (strip) {
            const st = (strip.innerText || strip.textContent || "").trim();
            if (st) parts.push(st);
        }
        if (body) {
            const bt = (body.innerText || body.textContent || "").trim();
            if (bt) parts.push(bt);
        }
        if (parts.length) return parts.join("\n");
        return (card.innerText || card.textContent || "").trim();
    }
    return (msgEl.innerText || msgEl.textContent || "").trim();
}

function setupChatContextMenu(containerId, opts) {
    const container = document.getElementById(containerId);
    if (!container) return;
    opts = opts || {};
    const tr = (s) => (window.LuanI18n ? window.LuanI18n.t(s) : s);

    function copyText(text) {
        if (text == null) text = "";
        text = String(text);
        if (navigator.clipboard && navigator.clipboard.writeText) {
            return navigator.clipboard.writeText(text).catch(function () {
                // fall through to execCommand
                const ta = document.createElement("textarea");
                ta.value = text;
                ta.style.cssText = "position:fixed;opacity:0";
                document.body.appendChild(ta);
                ta.select();
                try { document.execCommand("copy"); } catch (e) { /* ignore */ }
                ta.remove();
            });
        }
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.style.cssText = "position:fixed;opacity:0";
        document.body.appendChild(ta);
        ta.select();
        document.execCommand("copy");
        ta.remove();
    }

    function showMenu(e, items) {
        if (!items || !items.length) return;
        e.preventDefault();
        const menu = document.createElement("div");
        menu.className = "chat-context-menu";
        menu.style.cssText = `position:fixed;left:${e.clientX}px;top:${e.clientY}px;z-index:99999`;
        items.forEach((item) => {
            const el = document.createElement("div");
            el.className = "chat-context-item" + (item.danger ? " danger" : "") + (item.disabled ? " disabled" : "");
            el.textContent = item.label;
            if (!item.disabled) {
                el.onclick = async () => {
                    menu.remove();
                    try { await item.action(); } catch (err) { console.warn("context menu action failed", err); }
                };
            }
            menu.appendChild(el);
        });
        document.body.appendChild(menu);
        const dismiss = (ev) => {
            if (!menu.contains(ev.target)) {
                menu.remove();
                document.removeEventListener("mousedown", dismiss);
            }
        };
        setTimeout(() => document.addEventListener("mousedown", dismiss), 0);
    }

    container.addEventListener("contextmenu", (e) => {
        // Allow native copy when user already selected text.
        if (window.getSelection && window.getSelection().toString()) return;

        const toolEl = e.target.closest(".chat-tool-call[data-tool-call-id], .sa-tool-call[data-tool-call-id]");
        if (toolEl && typeof opts.onInterruptToolCall === "function") {
            const id = toolEl.dataset.toolCallId;
            const busy = typeof opts.isBusy === "function" && opts.isBusy();
            // Running state: cell hasn't rendered a tool result yet.
            const hasResult = toolEl.classList.contains("has-result")
                && toolEl.getAttribute("data-tool-sig")
                && !toolEl.querySelector(".loading-dots");
            const running = busy && !hasResult;
            const items = [{
                label: busy
                    ? tr("Clear tool result (wait for idle)")
                    : tr("Clear tool result (mark interrupted)"),
                danger: true,
                disabled: busy || !id,
                action: () => opts.onInterruptToolCall(id),
            }];
            // Kill process: only when a real external process may be running
            // (running turn) and the caller opts in (root admin only). The
            // canKillToolProcess predicate is evaluated at click time so role
            // gating reflects the current session, not module-load time.
            const canKill = typeof opts.canKillToolProcess === "function"
                ? opts.canKillToolProcess()
                : (typeof opts.onKillToolProcess === "function");
            if (typeof opts.onKillToolProcess === "function" && canKill && running && id) {
                items.push({
                    label: tr("Kill process"),
                    danger: true,
                    action: () => opts.onKillToolProcess(id),
                });
            }
            showMenu(e, items);
            return;
        }

        // Content (user/assistant prose) + widget cards. Skip loading/reasoning chrome.
        const msgEl = e.target.closest(
            ".chat-msg.chat-user, .chat-msg.chat-assistant, .chat-msg.chat-assistant-card, .chat-msg.chat-notification"
        );
        if (!msgEl) return;
        const text = chatMsgCopyText(msgEl);
        if (!text) return;
        showMenu(e, [{
            label: tr("Copy"),
            action: () => copyText(text),
        }]);
    });
}

// Same interrupted placeholder as server-side repair_interrupted_tool_calls.
const TOOL_RESULT_INTERRUPTED = JSON.stringify({
    error: "interrupted: tool call was not completed",
});

// Keep assistant.tool_calls + role=tool pairing; replace the result body with an
// interrupted placeholder so large payloads leave the AI context without breaking
// provider tool-call pairing rules.
// Returns a new array when something changed; otherwise the same reference.
function interruptToolCallResult(messages, toolCallId) {
    if (!Array.isArray(messages) || !toolCallId) return messages;

    let changed = false;
    let foundResult = false;
    let ownerIdx = -1;
    const out = [];

    for (const msg of messages) {
        if (!msg || typeof msg !== "object") continue;

        if (
            ownerIdx < 0
            && msg.role === "assistant"
            && Array.isArray(msg.tool_calls)
            && msg.tool_calls.some((tc) => tc && tc.id === toolCallId)
        ) {
            ownerIdx = out.length;
        }

        if (msg.role === "tool" && msg.tool_call_id === toolCallId) {
            foundResult = true;
            if (msg.content === TOOL_RESULT_INTERRUPTED && msg.duration_ms == null) {
                out.push(msg);
                continue;
            }
            changed = true;
            const next = Object.assign({}, msg);
            next.content = TOOL_RESULT_INTERRUPTED;
            delete next.duration_ms;
            out.push(next);
            continue;
        }

        out.push(msg);
    }

    // Call exists but result message missing (corrupt history) — insert placeholder
    // after the owning assistant's consecutive tool results so the pair stays valid.
    if (!foundResult && ownerIdx >= 0) {
        let insertAt = ownerIdx + 1;
        while (insertAt < out.length && out[insertAt] && out[insertAt].role === "tool") {
            insertAt++;
        }
        out.splice(insertAt, 0, {
            role: "tool",
            tool_call_id: toolCallId,
            content: TOOL_RESULT_INTERRUPTED,
        });
        return out;
    }

    return changed ? out : messages;
}
