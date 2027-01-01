const API = "/_api";
let agentProcessPanel = null;
let agentProcessAllowed = false;
let agentProcessConnectionGeneration = 0;

function ensureAgentProcessPanel() {
    if (!agentProcessAllowed) return null;
    if (agentProcessPanel) return agentProcessPanel;
    if (typeof createProcessPanel !== "function") return null;
    agentProcessPanel = createProcessPanel({
        host: document.getElementById("chat-panel"),
        onError: message => window.alert(message),
        sendProcess: message => agentConn && agentConn.sendWebSocket(message),
    });
    return agentProcessPanel;
}
document.addEventListener("click", event => {
    const liveButton = event.target.closest("[data-process-tool-call-id]");
    if (liveButton) {
        event.preventDefault();
        event.stopPropagation();
        const panel = ensureAgentProcessPanel();
        if (panel && panel.openProcessByToolCallId) panel.openProcessByToolCallId(liveButton.dataset.processToolCallId);
        return;
    }
    const button = event.target.closest("[data-full-process-log-id]");
    if (!button || (button.dataset.processSlug && button.dataset.processSlug !== WA_SLUG)) return;
    event.preventDefault();
    event.stopPropagation();
    const panel = ensureAgentProcessPanel();
    if (panel && panel.openProcess) panel.openProcess({id: Number(button.dataset.fullProcessLogId)});
}, true);

// Unified chat route (v2): same as site agents. Canvas still uses /workspace-agent/*.
const WA_SLUG = "__workspace_agent__";
const WA_CHAT = "/sites/" + WA_SLUG + "/chat";
const WA_CHAT_STOP = WA_CHAT + "/stop";
const WA_CHAT_TOOL_RESULT = WA_CHAT + "/tool_result";

// Input history — isolated per user (workspace agent is a single chat surface)
let currentUserId = null;
let inputHistory = [];
let inputHistoryIndex = -1;
let inputHistoryDraft = "";
// Active chat thread (main or IM fork). Persisted per user.
let waThreadId = "main";
// Per-thread provider/model memory (server-driven via providers_snapshot).
let _lastSnapshotKey = "";        // "slug#thread" of the last applied providers_snapshot
let chatCustomModelsEnabled = false;
let _chatSelectedModel = "";

function inputHistoryStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "input_history:" + uid + ":workspace_agent";
}
function waThreadStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "wa_thread:" + uid;
}
function loadWaThreadId() {
    try {
        const t = localStorage.getItem(waThreadStorageKey());
        if (t && typeof t === "string") waThreadId = t;
    } catch {}
}
function updateChatInputThreadState() {
    const isFork = getChatThreadId() !== "main";
    const chatPanel = document.getElementById("chat-panel");
    if (chatPanel) chatPanel.classList.toggle("fork-thread", isFork);
}
function setWaThreadId(tid) {
    waThreadId = tid || "main";
    try { localStorage.setItem(waThreadStorageKey(), waThreadId); } catch {}
    updateChatInputThreadState();
}

function loadInputHistory() {
    const key = inputHistoryStorageKey();
    try {
        inputHistory = JSON.parse(localStorage.getItem(key) || "[]");
        if (!Array.isArray(inputHistory)) inputHistory = [];
    } catch {
        inputHistory = [];
    }
    // One-shot migrate legacy global key when this user has no workspace-agent history yet.
    if (inputHistory.length === 0 && currentUserId != null) {
        try {
            const legacyRaw = localStorage.getItem("input_history");
            if (legacyRaw != null) {
                let legacy = [];
                try {
                    legacy = JSON.parse(legacyRaw);
                } catch {
                    legacy = [];
                }
                if (Array.isArray(legacy) && legacy.length > 0) {
                    const max = 1000;
                    inputHistory = legacy.length > max ? legacy.slice(legacy.length - max) : legacy.slice();
                    localStorage.setItem(key, JSON.stringify(inputHistory));
                }
                localStorage.removeItem("input_history");
            }
        } catch {
            // ignore quota / private mode
        }
    }
    inputHistoryIndex = -1;
    inputHistoryDraft = "";
}

// Append-only: browse only fills the input; send pushes a new tail entry.
function pushInputHistory(text) {
    if (!text.trim()) return;
    if (inputHistory.length > 0 && inputHistory[inputHistory.length - 1] === text) return;
    inputHistory.push(text);
    const max = 1000;
    if (inputHistory.length > max) inputHistory = inputHistory.slice(inputHistory.length - max);
    localStorage.setItem(inputHistoryStorageKey(), JSON.stringify(inputHistory));
    inputHistoryIndex = -1;
}

// Markdown: see /_shared/markdown.js (renderMarkdown / configureMarkedChat).

let messages = [];
let loading = false;
let activeTaskCount = 0;
let activeTasks = [];
let thinking = false;
let reasoningOpenSet = new Set();
const agentThinkParser = createThinkTagParser();
let sessionId = null;
let chunkTimer = null;
let queuedMessages = [];
let aiProviders = [];
let chatProviders = null; // SSE-pushed enabled providers for chat select

// Compat aliases over waThreadId (single source of truth; no second WA_SLUG/chatThreadId).
function getChatThreadId() {
    return waThreadId || "main";
}
function withChatThread(body) {
    const b = body && typeof body === "object" ? Object.assign({}, body) : {};
    b.thread_id = getChatThreadId();
    return b;
}

// Fork thread tabs (main + IM forks). Simplified vs _admin (no slug sidebar dots).
let chatThreads = []; // [{id,title,ui_hidden,running,ephemeral,...}]
let chatThreadRunning = {}; // thread_id → true|false
let chatThreadUnread = {}; // thread_id → true
let chatThreadEphemeral = {}; // thread_id → true
const WA_EXPIRY_TTL_MS = 5 * 60 * 1000;
const WA_EXPIRY_FLASH_MS = 60 * 1000;
const waThreadExpiry = new Map();
const waThreadExpiryDuration = new Map();
let waExpiryTimer = null;

function updateWorkspaceExpiryProgress() {
    const bar = document.getElementById("chat-expiry-progress");
    if (!bar) return;
    const expiry = waThreadExpiry.get(getChatThreadId());
    if (expiry == null) {
        bar.classList.add("hidden");
        bar.classList.remove("is-final-minute");
        bar.style.width = "0%";
        bar.setAttribute("aria-hidden", "true");
        return;
    }
    const remaining = Math.max(0, expiry - Date.now());
    bar.classList.remove("hidden");
    bar.classList.toggle("is-final-minute", remaining <= WA_EXPIRY_FLASH_MS);
    const duration = waThreadExpiryDuration.get(getChatThreadId()) || WA_EXPIRY_TTL_MS;
    bar.style.width = Math.max(0, Math.min(100, remaining / duration * 100)) + "%";
    bar.setAttribute("aria-hidden", "false");
    bar.setAttribute("aria-valuemin", "0");
    bar.setAttribute("aria-valuemax", String(WA_EXPIRY_TTL_MS));
    bar.setAttribute("aria-valuenow", String(remaining));
    bar.title = "Prompt cache expiry: " + Math.ceil(remaining / 1000) + "s remaining";
}

function armWorkspaceExpiry(threadId, ttlSeconds) {
    if (!threadId || Number(ttlSeconds) === 0) {
        if (threadId) {
            waThreadExpiry.delete(threadId);
            waThreadExpiryDuration.delete(threadId);
        }
        updateWorkspaceExpiryProgress();
        return;
    }
    const ttl = Number(ttlSeconds);
    const ttlMs = Number.isFinite(ttl) && ttl >= 1 ? Math.floor(ttl * 1000) : WA_EXPIRY_TTL_MS;
    waThreadExpiry.set(threadId, Date.now() + ttlMs);
    waThreadExpiryDuration.set(threadId, ttlMs);
    updateWorkspaceExpiryProgress();
    if (!waExpiryTimer) {
        waExpiryTimer = setInterval(() => {
            for (const [id, expiry] of waThreadExpiry) {
                if (expiry <= Date.now()) waThreadExpiry.delete(id);
            }
            updateWorkspaceExpiryProgress();
            if (waThreadExpiry.size === 0) {
                clearInterval(waExpiryTimer);
                waExpiryTimer = null;
            }
        }, 1000);
    }
}

function isEphemeralChatThread(threadId) {
    if (!threadId || threadId === "main") return false;
    if (chatThreadEphemeral[threadId] === true) return true;
    if (Array.isArray(chatThreads)) {
        for (let i = 0; i < chatThreads.length; i++) {
            const t = chatThreads[i];
            if (t && t.id === threadId && t.ephemeral) return true;
        }
    }
    return false;
}

function setChatThreadRunning(threadId, running, opts) {
    if (!threadId) return;
    if (running) {
        chatThreadRunning[threadId] = true;
        // A new turn supersedes the previous finished turn's expiry countdown.
        // The next final done event will arm a fresh expiry for this thread.
        waThreadExpiry.delete(threadId);
        waThreadExpiryDuration.delete(threadId);
        updateWorkspaceExpiryProgress();
        if (chatThreadUnread[threadId]) delete chatThreadUnread[threadId];
    } else {
        const wasRunning = chatThreadRunning[threadId] === true;
        if (wasRunning || Object.prototype.hasOwnProperty.call(chatThreadRunning, threadId)) {
            chatThreadRunning[threadId] = false;
        }
        if (wasRunning && !isEphemeralChatThread(threadId) && opts && opts.finishEvent === true) {
            armWorkspaceExpiry(threadId, opts.promptCacheTtl);
        }
        if (wasRunning && threadId !== getChatThreadId() && !isEphemeralChatThread(threadId)) {
            chatThreadUnread[threadId] = true;
        }
    }
}

function renderChatThreadTabs() {
    const tabs = document.getElementById("chat-thread-tabs");
    if (!tabs) return;
    const list = Array.isArray(chatThreads) ? chatThreads.filter(t => t && !t.ui_hidden && !t.archived) : [];
    const hasMain = list.some(t => t.id === "main");
    const rows = hasMain ? list : [{ id: "main", title: "Main" }].concat(list);
    tabs.innerHTML = "";
    for (let i = 0; i < rows.length; i++) {
        const t = rows[i];
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "chat-thread-tab" + (t.id === getChatThreadId() ? " active" : "");
        btn.title = t.title || t.id;
        btn.dataset.threadId = t.id;
        let running;
        if (Object.prototype.hasOwnProperty.call(chatThreadRunning, t.id)) {
            running = chatThreadRunning[t.id] === true;
        } else {
            running = !!t.running;
        }
        const unread = !running && !!chatThreadUnread[t.id];
        if (running || unread) {
            const dot = document.createElement("span");
            dot.className = "chat-thread-dot" + (unread ? " unread" : "");
            dot.title = unread ? "Finished — not viewed yet" : "Running";
            btn.appendChild(dot);
        }
        const title = document.createElement("span");
        title.className = "chat-thread-title";
        title.textContent = t.title || (t.id === "main" ? "Main" : t.id);
        btn.appendChild(title);
        if (t.id !== "main") {
            const x = document.createElement("span");
            x.className = "chat-thread-x";
            x.textContent = "×";
            x.title = "Close tab";
            x.addEventListener("click", function (ev) {
                ev.stopPropagation();
                closeChatThreadTab(t.id);
            });
            btn.appendChild(x);
        }
        btn.addEventListener("click", function () {
            if (t.id !== getChatThreadId()) switchChatThread(t.id);
        });
        tabs.appendChild(btn);
    }
    const forkBtn = document.createElement("button");
    forkBtn.type = "button";
    forkBtn.className = "chat-thread-tab chat-thread-fork";
    forkBtn.id = "btn-chat-thread-fork";
    forkBtn.title = "Fork current conversation into a new tab";
    forkBtn.textContent = "Fork";
    forkBtn.addEventListener("click", function (ev) {
        ev.stopPropagation();
        forkCurrentThread();
    });
    tabs.appendChild(forkBtn);
}

async function refreshChatThreads(opts) {
    const includeHidden = !!(opts && opts.includeHidden);
    try {
        const res = await postJSON(WA_CHAT, withChatThread({
            list_threads: true,
            include_hidden: includeHidden || undefined,
        }));
        if (!res || !res.ok) return;
        const data = await res.json().catch(() => null);
        if (!data || data.ok === false) return;
        chatThreads = Array.isArray(data.threads) ? data.threads : [];
        const prevRunning = chatThreadRunning;
        chatThreadRunning = {};
        chatThreadEphemeral = {};
        for (let i = 0; i < chatThreads.length; i++) {
            const t = chatThreads[i];
            if (!t || !t.id) continue;
            if (t.running) chatThreadRunning[t.id] = true;
            if (t.ephemeral) chatThreadEphemeral[t.id] = true;
        }
        for (const id of Object.keys(prevRunning)) {
            if (prevRunning[id] === true && chatThreadRunning[id] !== true) {
                chatThreadRunning[id] = false;
                if (!isEphemeralChatThread(id) && id !== getChatThreadId()) {
                    chatThreadUnread[id] = true;
                }
            }
        }
        // Drop unread for threads no longer visible.
        const visible = {};
        for (let i = 0; i < chatThreads.length; i++) {
            const t = chatThreads[i];
            if (t && t.id && !t.ui_hidden && !t.archived) visible[t.id] = true;
        }
        visible.main = true;
        for (const id of Object.keys(chatThreadUnread)) {
            if (!visible[id]) delete chatThreadUnread[id];
        }
        renderChatThreadTabs();
    } catch (e) { /* ignore */ }
}

async function switchChatThread(threadId) {
    if (!threadId || threadId === getChatThreadId()) return;
    setWaThreadId(threadId);
    updateWorkspaceExpiryProgress();
    delete chatThreadUnread[threadId];
    messages = [];
    loading = false;
    thinking = false;
    sessionId = null;
    clearExecToolRunning();
    if (chatCardRegistry) chatCardRegistry.markAllOutdated();
    if (chatUiEventBus) chatUiEventBus.dropAll();
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    if (chatList && typeof chatList.clear === "function") chatList.clear();
    const chatEl = document.getElementById("chat-messages");
    if (chatEl) chatEl.innerHTML = "";
    updateSendButton();
    renderMessages();
    renderChatThreadTabs();
    connectAgent();
}

async function closeChatThreadTab(threadId) {
    if (!threadId || threadId === "main") return;
    const running = !!(chatThreadRunning[threadId]);
    let stop = false;
    if (running) {
        if (!confirm("This thread is still running. Stop it and close the tab?")) return;
        stop = true;
    }
    try {
        const res = await postJSON(WA_CHAT, {
            close_thread: true,
            target_thread_id: threadId,
            stop: stop || undefined,
            thread_id: threadId,
        });
        if (!res || !res.ok) {
            const err = res ? await res.json().catch(() => null) : null;
            showToast((err && err.error) || "Close failed", true);
            return;
        }
    } catch (e) {
        showToast((e && e.message) || "Close failed", true);
        return;
    }
    delete chatThreadUnread[threadId];
    delete chatThreadRunning[threadId];
    if (getChatThreadId() === threadId) {
        await switchChatThread("main");
    }
    await refreshChatThreads();
}

function formatClosedThreadWhen(ts) {
    const n = Number(ts);
    if (!n) return "";
    try {
        const d = new Date(n * 1000);
        if (isNaN(d.getTime())) return "";
        return d.toLocaleString();
    } catch (_) {
        return "";
    }
}

async function loadClosedThreadsList() {
    const res = await postJSON(WA_CHAT, {
        list_threads: true,
        include_hidden: true,
        thread_id: getChatThreadId(),
    });
    if (!res || !res.ok) return [];
    const data = await res.json().catch(() => null);
    const all = (data && data.threads) || [];
    return all.filter(t => t && t.ui_hidden && !t.archived && t.id !== "main");
}

function renderClosedThreadsList(hidden) {
    const list = document.getElementById("closed-threads-list");
    if (!list) return;
    list.innerHTML = "";
    if (!hidden || !hidden.length) {
        const empty = document.createElement("div");
        empty.className = "closed-threads-empty";
        empty.textContent = "No closed threads";
        list.appendChild(empty);
        return;
    }
    for (let i = 0; i < hidden.length; i++) {
        const t = hidden[i];
        const row = document.createElement("div");
        row.className = "closed-thread-item";
        row.dataset.threadId = t.id;

        const meta = document.createElement("div");
        meta.className = "closed-thread-meta";
        const title = document.createElement("div");
        title.className = "closed-thread-title";
        title.textContent = t.title || t.id;
        const sub = document.createElement("div");
        sub.className = "closed-thread-sub";
        const when = formatClosedThreadWhen(t.updated_at || t.created_at);
        sub.textContent = when ? (t.id + " · " + when) : t.id;
        meta.appendChild(title);
        meta.appendChild(sub);

        const actions = document.createElement("div");
        actions.className = "closed-thread-actions";

        const reopenBtn = document.createElement("button");
        reopenBtn.type = "button";
        reopenBtn.className = "primary";
        reopenBtn.textContent = "Reopen";
        reopenBtn.addEventListener("click", function () {
            reopenClosedThreadById(t.id, reopenBtn);
        });

        const delBtn = document.createElement("button");
        delBtn.type = "button";
        delBtn.className = "danger";
        delBtn.textContent = "Delete";
        delBtn.addEventListener("click", function () {
            deleteClosedThreadById(t, delBtn);
        });

        actions.appendChild(reopenBtn);
        actions.appendChild(delBtn);
        row.appendChild(meta);
        row.appendChild(actions);
        list.appendChild(row);
    }
}

async function showClosedThreadsDialog() {
    const dialog = document.getElementById("dialog-closed-threads");
    const list = document.getElementById("closed-threads-list");
    if (!dialog || !list) return;
    list.innerHTML = '<div class="closed-threads-empty">Loading…</div>';
    if (typeof dialog.showModal === "function") dialog.showModal();
    else dialog.setAttribute("open", "");
    try {
        const hidden = await loadClosedThreadsList();
        renderClosedThreadsList(hidden);
    } catch (e) {
        list.innerHTML = "";
        const err = document.createElement("div");
        err.className = "closed-threads-empty";
        err.textContent = (e && e.message) || "Failed to load closed threads";
        list.appendChild(err);
    }
}

async function reopenClosedThreadById(threadId, btn) {
    if (!threadId) return;
    if (btn) btn.disabled = true;
    try {
        const res = await postJSON(WA_CHAT, {
            open_thread: true,
            target_thread_id: threadId,
            thread_id: threadId,
        });
        if (!res || !res.ok) {
            const err = res ? await res.json().catch(() => null) : null;
            showToast((err && err.error) || "Reopen failed", true);
            if (btn) btn.disabled = false;
            return;
        }
        const dialog = document.getElementById("dialog-closed-threads");
        if (dialog && dialog.open) dialog.close();
        await refreshChatThreads();
        await switchChatThread(threadId);
    } catch (e) {
        showToast((e && e.message) || "Reopen failed", true);
        if (btn) btn.disabled = false;
    }
}

async function deleteClosedThreadById(thread, btn) {
    if (!thread || !thread.id) return;
    const label = thread.title || thread.id;
    const msg = "Permanently delete closed thread \"" + label + "\"?\n"
        + "Messages will be archived under conversations_history/, then the thread is removed.";
    const ok = (typeof confirmModal === "function")
        ? await confirmModal(msg)
        : confirm(msg);
    if (!ok) return;
    if (btn) btn.disabled = true;
    try {
        const res = await postJSON(WA_CHAT, {
            delete_thread: true,
            target_thread_id: thread.id,
            thread_id: thread.id,
        });
        if (!res || !res.ok) {
            const err = res ? await res.json().catch(() => null) : null;
            showToast((err && err.error) || "Delete failed", true);
            if (btn) btn.disabled = false;
            return;
        }
        const del = await res.json().catch(() => null);
        if (del && del.ok === false) {
            showToast(del.error || "Delete failed", true);
            if (btn) btn.disabled = false;
            return;
        }
        delete chatThreadUnread[thread.id];
        delete chatThreadRunning[thread.id];
        if (getChatThreadId() === thread.id) {
            await switchChatThread("main");
        }
        await refreshChatThreads();
        showToast(del && del.archive
            ? "Deleted (archived: " + del.archive + ")"
            : "Deleted");
        try {
            const hidden = await loadClosedThreadsList();
            renderClosedThreadsList(hidden);
            if (!hidden.length) {
                const dialog = document.getElementById("dialog-closed-threads");
                if (dialog && dialog.open) dialog.close();
            }
        } catch (_) {
            const dialog = document.getElementById("dialog-closed-threads");
            if (dialog && dialog.open) dialog.close();
        }
    } catch (e) {
        showToast((e && e.message) || "Delete failed", true);
        if (btn) btn.disabled = false;
    }
}

// Fork current thread as a full copy (trim later via Rollback in the new tab).
async function forkCurrentThread() {
    const forkBtn = document.getElementById("btn-chat-thread-fork");
    if (forkBtn) forkBtn.disabled = true;
    try {
        const res = await postJSON(WA_CHAT, {
            fork_thread: true,
            from_thread_id: getChatThreadId(),
            thread_id: getChatThreadId(),
        });
        if (!res || !res.ok) {
            const err = res ? await res.json().catch(() => null) : null;
            showToast((err && err.error) || "Fork failed", true);
            return;
        }
        const data = await res.json().catch(() => null);
        if (!data || !data.ok || !data.thread_id) {
            showToast((data && data.error) || "Fork failed", true);
            return;
        }
        await refreshChatThreads();
        await switchChatThread(data.thread_id);
    } catch (e) {
        showToast((e && e.message) || "Fork failed", true);
    } finally {
        const b = document.getElementById("btn-chat-thread-fork");
        if (b) b.disabled = false;
    }
}
// Canvas placements: id -> {id, kind:"widget", source_slug, widget_id, layout, ...}
// Legacy webview/iframe placements are dropped (product: webview widget nodes only).
// WA_SLUG defined at top of file.
let placements = {};
let frames = {}; // legacy alias kept empty
let frameCounter = 0;
let layoutLocked = false;  // set from server state in loadFrames()
let workspaceCardRegistry = (typeof createCardRegistry === "function") ? createCardRegistry() : null;
let workspaceUiEventBus = null;
// card_id -> source_slug for workspace event routing
const workspaceCardSlug = Object.create(null);

function stablePlacementId(sourceSlug, widgetId) {
    const s = String(sourceSlug || WA_SLUG).replace(/[^\w._-]/g, "_");
    const w = String(widgetId || "widget").replace(/[^\w._-]/g, "_");
    return "p:" + s + ":" + w;
}

function syncFramesFromPlacements() {
    frames = {};
}

function saveFrames() {
    syncFramesFromPlacements();
    let bg = null;
    try { const raw = localStorage.getItem("ws_bg"); if (raw) bg = JSON.parse(raw); } catch {}
    const chatCollapsed = localStorage.getItem("sa_chat_collapsed") === "1";
    // Do not persist full ui seeds — hydrate from site widgets API on load.
    const placementsOut = {};
    Object.keys(placements).forEach(id => {
        const p = placements[id];
        if (!p) return;
        if (p.kind === "webview" || (!p.widget_id && p.url)) return; // drop legacy
        const src = p.source_slug || p.slug || WA_SLUG;
        const wid = p.widget_id || p.id || id;
        placementsOut[id] = {
            id: p.id || id,
            kind: "widget",
            source_slug: src,
            widget_id: wid,
            title: p.title,
            layout: p.layout,
            pinned: p.pinned !== false,
        };
    });
    fetch(API + "/workspace-agent/workspace", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({placements: placementsOut, frames: {}, frameCounter, bg, chatCollapsed, layout_locked: layoutLocked}),
    }).catch(() => {});
}

async function fetchWidgetUi(sourceSlug, widgetId) {
    if (!widgetId) return null;
    const slug = sourceSlug || WA_SLUG;
    try {
        const r = await fetch(API + "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(widgetId));
        if (!r.ok) {
            // WA-only fallback for older pins without source_slug
            if (slug !== WA_SLUG) return null;
            const r2 = await fetch(API + "/workspace-agent/widgets/" + encodeURIComponent(widgetId));
            if (!r2.ok) return null;
            const data2 = await r2.json();
            if (data2 && data2.ui) {
                data2.ui.source_slug = data2.ui.source_slug || WA_SLUG;
                return data2.ui;
            }
            return null;
        }
        const data = await r.json();
        if (data && data.ui) {
            data.ui.source_slug = data.ui.source_slug || slug;
            return data.ui;
        }
        if (data && (data.body || data.strip)) {
            return {
                version: 1,
                id: widgetId,
                persistent: true,
                source_slug: slug,
                strip: data.strip,
                body: data.body,
                runtime: data.runtime_ref || data.runtime,
            };
        }
    } catch (e) { /* optional */ }
    return null;
}

async function openWidgetRuntime(sourceSlug, widgetId) {
    const slug = sourceSlug || WA_SLUG;
    try {
        const r = await fetch(
            API + "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(widgetId) + "/open",
            {
                method: "POST",
                headers: {"Content-Type": "application/json"},
                body: "{}",
                credentials: "same-origin",
            }
        );
        if (!r.ok) return null;
        return await r.json();
    } catch (e) {
        return null;
    }
}

function ensureWorkspaceUiEventBus() {
    if (workspaceUiEventBus || typeof createUiEventBus !== "function") return workspaceUiEventBus;
    workspaceUiEventBus = createUiEventBus({ registry: workspaceCardRegistry });
    workspaceUiEventBus.setSend(function (payload) {
        if (!payload || payload.type !== "ui_event_batch") return false;
        const cardId = payload.card_id;
        const slug = cardId && workspaceCardSlug[cardId];
        const url = slug && cardId
            ? API + "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(cardId) + "/event"
            : "";
        return sendWidgetEventBatch(url, payload, function (data) {
            if (!data) return;
            if (data.ok === false) {
                const errS = String(data.error || "ui_event failed");
                const el = workspaceCardRegistry && workspaceCardRegistry.get(cardId);
                if (data.broken || errS.indexOf("broken") === 0) {
                    if (el && workspaceCardRegistry && typeof workspaceCardRegistry.markBroken === "function") {
                        workspaceCardRegistry.markBroken(el, data.broken_error || errS.replace(/^broken:\s*/, ""));
                    }
                }
                if (workspaceUiEventBus && typeof workspaceUiEventBus.dropCard === "function") {
                    workspaceUiEventBus.dropCard(cardId);
                }
                console.warn("[ui_event_error]", cardId, errS);
                return;
            }
            // The channel broadcast owns client_actions; this response only
            // updates the initiating canvas immediately.
            if (data.patch) applyWorkspaceWidgetPatch(data.patch, { runClientActions: false });
        }, function (err) {
            if (workspaceUiEventBus && typeof workspaceUiEventBus.dropCard === "function") {
                workspaceUiEventBus.dropCard(cardId);
            }
            console.warn("[ui_event_transport_error]", cardId, err);
        });
    });
    const root = document.getElementById("workspace-frames");
    if (root) workspaceUiEventBus.bind(root);
    return workspaceUiEventBus;
}

function applyWorkspaceWidgetPatch(patch, opts) {
    if (!patch || !patch.card_id || typeof applyUiPatch !== "function") return;
    opts = opts || {};
    if (patch.set && typeof rememberUiPatchSet === "function") {
        rememberUiPatchSet(patch.card_id, patch.set);
    }
    const el = workspaceCardRegistry && workspaceCardRegistry.get(patch.card_id);
    if (el) applyUiPatch(el, patch, { bus: workspaceUiEventBus, force: !!patch.force });
    // Also patch chat copy of the same card if present
    if (typeof chatCardRegistry !== "undefined" && chatCardRegistry) {
        const chatEl = chatCardRegistry.get(patch.card_id);
        if (chatEl && chatEl !== el && typeof chatUiEventBus !== "undefined") {
            applyUiPatch(chatEl, patch, { bus: chatUiEventBus, force: !!patch.force });
        }
    }
    if (opts.runClientActions !== false && patch.client_actions && typeof runClientActions === "function") {
        runClientActions(patch.client_actions, {
            registry: workspaceCardRegistry,
            toast: null,
            sendChat: function (text) {
                if (typeof sendMessage === "function") sendMessage(text);
            },
        });
    }
}

async function hydrateWidgetPlacements() {
    const ids = Object.keys(placements);
    const tasks = [];
    for (const id of ids) {
        const p = placements[id];
        if (!p) continue;
        if (p.kind === "webview") continue;
        p.kind = "widget";
        p.source_slug = p.source_slug || p.slug || WA_SLUG;
        p.widget_id = p.widget_id || p.id || id;
        if (p.ui && p.ui.body) continue;
        const src = p.source_slug;
        const wid = p.widget_id;
        tasks.push(fetchWidgetUi(src, wid).then(ui => {
            if (ui) {
                p.ui = ui;
                if (!p.title && ui.strip && ui.strip.label) p.title = ui.strip.label;
            }
        }));
    }
    if (tasks.length) await Promise.all(tasks);
}

async function loadFrames() {
    try {
        const r = await fetch(API + "/workspace-agent/workspace");
        if (r.ok) {
            const data = await r.json();
            if (data) {
                placements = {};
                if (data.placements && typeof data.placements === "object") {
                    Object.keys(data.placements).forEach(id => {
                        const p = data.placements[id];
                        if (!p) return;
                        // Drop legacy iframe placements client-side too.
                        if (p.kind === "webview" || (!p.widget_id && p.url)) return;
                        p.id = p.id || id;
                        p.kind = "widget";
                        p.source_slug = p.source_slug || p.slug || WA_SLUG;
                        p.widget_id = p.widget_id || p.id || id;
                        placements[id] = p;
                    });
                }
                syncFramesFromPlacements();
                frameCounter = data.frameCounter || 0;
                if (data.layout_locked !== undefined) {
                    layoutLocked = data.layout_locked;
                    document.getElementById("workspace").classList.toggle("layout-locked", layoutLocked);
                }
                if (data.background) {
                    applyWorkspaceBgFromState(data.background);
                } else {
                    applyWorkspaceBgFromState(null);
                }
                if (data.chatCollapsed !== undefined) {
                    document.getElementById("chat-panel").classList.toggle("collapsed", data.chatCollapsed);
                }
                await hydrateWidgetPlacements();
                renderWorkspace();
                if (typeof refreshWidgetLibrary === "function") refreshWidgetLibrary();
            }
        }
    } catch {}
}

function esc(s) { const d = document.createElement("div"); d.textContent = s; return d.innerHTML; }

function postJSON(url, data) {
    return fetch(API + url, {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify(data),
    }).catch(() => {});
}

function makeOverlay(cursor) {
    const ov = document.createElement("div");
    ov.style.cssText = "position:fixed;inset:0;z-index:9999;cursor:" + cursor + ";";
    document.body.appendChild(ov);
    return ov;
}

function updateWorkspaceVisibility() {
    const container = document.getElementById("workspace-frames");
    const empty = document.getElementById("workspace-empty");
    if (Object.keys(placements).length === 0) {
        empty.style.display = "flex";
        container.style.display = "none";
    } else {
        empty.style.display = "none";
        container.style.display = "";
    }
}

function handleTasksStatus(tasks) {
    activeTasks = tasks || [];
    activeTaskCount = activeTasks.filter(t => t.status === "running").length;
    updateTaskBadge();
}

function updateTaskBadge() {
    const title = document.querySelector(".chat-title");
    if (!title) return;
    let badge = title.querySelector(".task-badge");
    if (activeTaskCount > 0) {
        if (!badge) {
            badge = document.createElement("span");
            badge.className = "task-badge";
            badge.addEventListener("click", showTasksPopup);
            title.appendChild(badge);
        }
        badge.textContent = activeTaskCount;
    } else if (badge) {
        badge.remove();
    }
}

function showTasksPopup(e) {
    e.stopPropagation();
    const existing = document.querySelector(".tasks-status-popup");
    if (existing) { existing.remove(); return; }
    if (!activeTasks.length) return;
    const popup = document.createElement("div");
    popup.className = "tasks-status-popup";
    const items = activeTasks.map(t => {
        const icon = t.status === "running" ? "⏳" : t.status === "completed" ? "✅" : t.status === "error" ? "❌" : "🚫";
        const elapsed = t.status === "running" ? ` (${Math.round((Date.now()/1000 - t.started_at))}s)` : "";
        return `<div class="tasks-popup-item">${icon} <b>${t.slug}</b> <span class="tasks-popup-id">${t.id}</span>${elapsed}</div>`;
    }).join("");
    popup.innerHTML = items;
    document.body.appendChild(popup);
    const rect = e.target.getBoundingClientRect();
    popup.style.top = (rect.bottom + 6) + "px";
    popup.style.right = (window.innerWidth - rect.right) + "px";
    setTimeout(() => {
        const close = (ev) => { if (!popup.contains(ev.target)) { popup.remove(); document.removeEventListener("mousedown", close); } };
        document.addEventListener("mousedown", close);
    }, 0);
}

// Auth + init (auth first so input history key uses real user id, not "anon")
(async function init() {
    try {
        const r = await fetch(API + "/auth/me");
        if (!r.ok) throw new Error();
        const me = await r.json();
        currentUserId = me.id;
        agentProcessAllowed = me.role === "root";
        loadInputHistory();
        loadWaThreadId();
        updateChatInputThreadState();
    } catch {
        location.href = "/_login.html?redirect=/_agent/index.html";
        return;
    }
    try {
        const r = await fetch(API + "/config");
        if (r.ok) {
            const cfg = await r.json();
            // aiProviders is now populated by SSE providers_snapshot event.
            // Kept only as a legacy fallback until first snapshot arrives.
            if (!aiProviders.length && Array.isArray(cfg.ai_providers)) {
                aiProviders = cfg.ai_providers;
            }
            execJsMode = cfg.exec_js_mode || "auto_deny";
            window._defaultProviderSlugAgent = cfg.default_provider_slug_agent || "";
        }
    } catch {}
    // Sync keyboard prefs from server.
    try {
        const pr = await fetch(API + "/user/prefs");
        if (pr.ok) {
            const prefs = await pr.json();
            if (prefs && prefs.chat_send_key) localStorage.setItem("chat_send_key", prefs.chat_send_key);
            if (prefs && prefs.keybindings) {
                try { localStorage.setItem("luan_keybindings", JSON.stringify(prefs.keybindings)); } catch (e) {}
            }
        }
    } catch {}
    await loadFrames();
    await refreshChatThreads();
    const processPanel = ensureAgentProcessPanel();
    if (processPanel) {
        processPanel.setSlug(WA_SLUG);
        processPanel.refresh();
    }
    connectAgent();
})();

// Provider/Model select
// Chat provider list is driven by the SSE providers_snapshot event now.
// This helper only keeps the global aiProviders var in sync — it does NOT
// render the select (SSE does that via applyChatProvidersSnapshot).
function loadProviderSelect() {
    // No-op: retained so existing callers don't error.
    // Select is populated by SSE providers_snapshot.
}

// Ephemeral chat providers list pushed by SSE. Source-of-truth for
// #provider-select. Remote-hands bind: SSE is proxied to the client so
// this reflects the client-side providers, not the remote host.
function applyChatProvidersSnapshot(event) {
    if (!event || !Array.isArray(event.providers)) return;
    chatProviders = event.providers;
    if (typeof event.allow_custom_model === "boolean") {
        chatCustomModelsEnabled = event.allow_custom_model;
    }
    const select = document.getElementById("provider-select");
    if (!select) return;
    const providers = event.providers.filter(p => {
        if (p.disabled) return false;
        if (!Array.isArray(p.modalities) || !p.modalities.length) return true;
        return p.modalities.indexOf("text") >= 0 || p.modalities.indexOf("chat") >= 0;
    });
    if (!providers.length) {
        select.innerHTML = '<option value="" disabled selected>No providers available</option>';
        updateModelSelect();
        return;
    }
    // Detect a chat switch (slug is always WA here, but thread changes): on a
    // thread switch the sticky select value belongs to the previous fork and
    // must not leak in as a fallback. Same-thread re-pushes keep it.
    const snapKey = WA_SLUG + "#" + getChatThreadId();
    const sameChat = (snapKey === _lastSnapshotKey);
    _lastSnapshotKey = snapKey;
    const currentValue = sameChat ? (select.value || "") : "";
    select.innerHTML = providers.map(p => {
        const prefix = p.global ? '[Global] ' : '';
        const modelSuffix = p.model ? ' (' + esc(p.model) + ')' : '';
        return `<option value="${esc(p.name)}">${prefix}${esc(p.name || 'default')}${modelSuffix}</option>`;
    }).join("");
    // Server-remembered choice for this thread wins; then the sticky value
    // (same-thread re-push); then localStorage; then account default.
    const selected = event.selected_provider || "";
    if (event.thread_id) {
        _chatSelectedModel = event.selected_model || "";
    }
    const saved = localStorage.getItem("sa_provider");
    const preferred = selected || currentValue || saved || (event.default_provider || "");
    if (preferred && [...select.options].some(o => o.value === preferred)) {
        select.value = preferred;
    }
    updateModelSelect();
}

function updateModelSelect() {
    const modelSelect = document.getElementById("model-select");
    const providerName = document.getElementById("provider-select").value || "";
    const provider = (chatProviders || []).find(p => p.name === providerName);
    const models = chatCustomModelsEnabled && provider && Array.isArray(provider.custom_models)
        ? provider.custom_models : [];
    if (!models.length) {
        modelSelect.style.display = "none";
        modelSelect.innerHTML = "";
        return;
    }
    modelSelect.innerHTML = buildModelSelectOptions(models).html;
    const preferred = _chatSelectedModel || (provider && provider.model) || "";
    modelSelect.value = models.some(m => (typeof m === "string" ? m : m && m.id) === preferred)
        ? preferred : "";
    modelSelect.style.display = "";
}

function getModel() {
    const s = document.getElementById("model-select");
    return (s.style.display !== "none" && s.value) ? s.value : undefined;
}

async function agentApi(method, path, body) {
    const opts = { method, headers: {}, credentials: "same-origin" };
    if (body !== undefined) {
        opts.headers["Content-Type"] = "application/json";
        opts.body = JSON.stringify(body);
    }
    const resp = await fetch(API + path, opts);
    const text = await resp.text();
    let data;
    try { data = JSON.parse(text); } catch { data = null; }
    if (!resp.ok) {
        const msg = (data && data.error) ? data.error : (text.length < 200 ? text : resp.statusText);
        const err = new Error(msg);
        err.status = resp.status;
        err.data = data;
        throw err;
    }
    if (!data) throw new Error("Invalid response from server");
    return data;
}

function getAgentProviderContextLength() {
    try {
        const name = document.getElementById("provider-select")?.value;
        const list = chatProviders || [];
        const p = list.find(x => x && x.name === name) || list[0];
        return (p && p.context_length) ? Number(p.context_length) : null;
    } catch { return null; }
}

let wsMemoryPanel = null;
function getWsMemoryPanel() {
    if (!wsMemoryPanel && window.LuanMemoryPanel) {
        wsMemoryPanel = window.LuanMemoryPanel.createMemoryPanel({
            scope: "site",
            getSlug: () => "__workspace_agent__",
            api: agentApi,
            getContextLength: getAgentProviderContextLength,
            tr: (s) => (window.LuanI18n ? window.LuanI18n.t(s) : s),
            toast: (m) => { try { console.log(m); } catch {} },
        });
    }
    return wsMemoryPanel;
}
const btnMemory = document.getElementById("btn-memory");
if (btnMemory) {
    btnMemory.onclick = async () => {
        const panel = getWsMemoryPanel();
        if (!panel) return;
        try { await panel.open(); } catch (e) { console.error(e); }
    };
}

// Chat connection
let agentConn = null;

function connectAgent() {
    const processConnectionGeneration = ++agentProcessConnectionGeneration;
    if (agentConn) { if (agentProcessPanel) agentProcessPanel.onTransportClose(); agentConn.disconnect(); }
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    // Drop hanging tool timers from previous connection (restart / reconnect).
    clearExecToolRunning();
    let streamingEl = null;
    let reasoningEl = null;
    let replaying = false;
    // history_begin..history_end: append only, render once at end.
    let loadingHistory = false;
    // Same as admin connectChat: avoid replaying completed stream chunks as a
    // short ghost assistant bubble when history ends mid-turn (often last=tool).
    let replaySkipStream = false;

    function historyEndsWithCompletedAssistantTurn(msgs) {
        if (!Array.isArray(msgs) || !msgs.length) return false;
        const last = msgs[msgs.length - 1];
        if (!last) return false;
        if (last.role === "tool") return true;
        if (last.role === "assistant" && (last.tool_calls || (last.content && String(last.content).length))) {
            return true;
        }
        return false;
    }

    function clearChatStreamMarkers() {
        const container = document.getElementById("chat-messages");
        if (!container) return;
        const nodes = container.querySelectorAll("[data-chat-stream='1']");
        for (let i = 0; i < nodes.length; i++) nodes[i].removeAttribute("data-chat-stream");
    }

    /** Drop UI-fence code blocks from a prose segment (segment batch already carries a card). */
    function stripStreamingUiFenceHtml(html) {
        if (!html || !/language-(?:ui|cell|json-ui)\b/.test(html)) return html;
        const tmp = document.createElement("div");
        tmp.innerHTML = html;
        tmp.querySelectorAll("pre > code.language-ui, pre > code.language-cell, pre > code.language-json-ui").forEach((code) => {
            const pre = code.parentElement;
            if (pre) pre.remove();
        });
        return tmp.innerHTML;
    }

    function hideStreamingUiFenceHtml(html) {
        if (!html || html.indexOf("chat-ui-card") !== -1
            || !/language-(?:ui|cell|json-ui)\b/.test(html)) return html;
        const tmp = document.createElement("div");
        tmp.innerHTML = html;
        const blocks = tmp.querySelectorAll("pre > code.language-ui, pre > code.language-cell, pre > code.language-json-ui");
        blocks.forEach((code) => {
            const pre = code.parentElement;
            if (pre) pre.outerHTML = streamWidgetLoadingHtml(null);
        });
        return tmp.innerHTML;
    }

    function normalizeStreamSegs(html) {
        if (!html) return [];
        let segs = null;
        if (typeof splitAssistantHtml === "function") segs = splitAssistantHtml(html);
        if (segs && segs.length) {
            const hasCard = segs.some((s) => s.type === "card");
            return segs.map((s) => {
                if (s.type !== "card") {
                    const clean = hasCard ? stripStreamingUiFenceHtml(s.html) : hideStreamingUiFenceHtml(s.html);
                    return { type: "html", html: clean };
                }
                let id = null;
                const m = /data-ui-id="([^"]*)"/.exec(s.html || "");
                if (m) id = m[1];
                return { type: "card", html: s.html, id: id };
            }).filter((s) => s.type === "card" || s.html);
        }
        // No card in this render: any ui fence becomes a single loading placeholder.
        html = hideStreamingUiFenceHtml(html);
        if (html.indexOf("chat-ui-card") !== -1) {
            const tmp = document.createElement("div");
            tmp.innerHTML = html;
            if (tmp.children.length === 1
                && tmp.firstElementChild
                && tmp.firstElementChild.classList
                && tmp.firstElementChild.classList.contains("chat-ui-card")) {
                const c = tmp.firstElementChild;
                return [{ type: "card", html: c.outerHTML, id: c.getAttribute("data-ui-id") }];
            }
        }
        return [{ type: "html", html: html }];
    }

    function streamWidgetLoadingHtml(id) {
        const label = window.LuanI18n ? window.LuanI18n.t("Loading…") : "Loading…";
        const suffix = id ? " · " + esc(id) : "";
        return `<div class="chat-ui-stream-widget-loading" role="status" aria-live="polite"><span class="chat-ui-stream-widget-spinner" aria-hidden="true"></span><span>${esc(label)}${esc(suffix)}</span></div>`;
    }

    /**
     * Paint streaming assistant content without full renderMessages.
     * Cards with data-ui-id stay in-document (reorder only) so webview iframes do not reload.
     */
    function paintStreamingContent(html) {
        const container = document.getElementById("chat-messages");
        if (!container) return;
        if (chatList) chatList.setLoading(false);
        else {
            const loadingEl = container.querySelector(".chat-loading");
            if (loadingEl && loadingEl.parentNode) loadingEl.parentNode.removeChild(loadingEl);
        }

        const segs = normalizeStreamSegs(html).map((seg) => {
            if (seg.type !== "card") return seg;
            return { type: "card", html: streamWidgetLoadingHtml(seg.id), id: seg.id };
        });
        const hasStreamingWidget = segs.some((seg) => seg.type === "card");
        if (!segs.length) {
            if (!hasStreamingWidget && (thinking || loading)) updateThinkingIndicator();
            return;
        }

        const lastMsg = messages[messages.length - 1];
        const mk = chatList
            ? (lastMsg && lastMsg.role === "assistant"
                ? chatList.ensureStreamKey(lastMsg)
                : (chatList.currentStreamAssistantKey() || chatList.beginStreamAssistant()))
            : null;
        const streamNodes = () => Array.from(container.querySelectorAll(":scope > [data-chat-stream='1']"))
            .filter((node) => !chatList || chatList.ownsMessageNode(mk, node));

        // Widget placeholder stage: a fence that is not yet reparsed into a card renders as a
        // bare loading placeholder. If a card placeholder already exists for this stream, keep
        // it (it carries the widget id) and drop every other stream bubble so only one shows.
        if (segs.length === 1 && segs[0].type === "html") {
            const probe = document.createElement("div");
            probe.innerHTML = segs[0].html || "";
            const onlyChild = probe.children.length === 1 ? probe.firstElementChild : null;
            if (onlyChild && onlyChild.classList
                && onlyChild.classList.contains("chat-ui-stream-widget-loading")) {
                const cardPlaceholder = streamNodes().find((n) =>
                    n.classList.contains("chat-assistant-card") && n.querySelector(".chat-ui-stream-widget-loading"));
                if (cardPlaceholder) {
                    const leftovers = streamNodes();
                    for (let i = 0; i < leftovers.length; i++) {
                        const n = leftovers[i];
                        if (n !== cardPlaceholder && n.parentNode) n.parentNode.removeChild(n);
                    }
                    streamingEl = cardPlaceholder;
                    if (!hasStreamingWidget && (thinking || loading)) updateThinkingIndicator();
                    chatAutoScroll(container);
                    return;
                }
            }
        }

        if (segs.length === 1 && segs[0].type === "html") {
            let el = streamingEl;
            if (el && chatList && !chatList.ownsMessageNode(mk, el)) el = null;
            if (chatList && mk) {
                const keyed = chatList.get(chatList.partKey(mk, "prose", 0));
                if (keyed && keyed.isConnected) el = keyed;
            }
            // Never reuse a card wrap as a prose bubble (id-less cards used to leak here).
            const elIsCard = el && (
                (el.classList && (el.classList.contains("chat-assistant-card")
                    || el.classList.contains("chat-ui-card")))
                || (el.querySelector && el.querySelector(".chat-ui-card"))
            );
            if (!el || !el.isConnected || el.getAttribute("data-chat-stream") !== "1" || elIsCard) {
                el = document.createElement("div");
                el.setAttribute("data-chat-stream", "1");
                if (chatList) chatList.placeBeforeLoading(el);
                else container.appendChild(el);
            }
            el.className = "chat-msg chat-assistant markdown-body";
            if (el.getAttribute("data-stream-html") !== segs[0].html) {
                el.innerHTML = segs[0].html;
                el.setAttribute("data-stream-html", segs[0].html);
            }
            // A widget fence can flip between card and code-block while tokens arrive;
            // drop leftover stream bubbles so only one placeholder stays visible.
            const leftoverNodes = streamNodes();
            for (let i = 0; i < leftoverNodes.length; i++) {
                const n = leftoverNodes[i];
                if (n === el) continue;
                const nHasCard = (n.classList && (n.classList.contains("chat-assistant-card")
                        || n.classList.contains("chat-ui-card")))
                    || (n.querySelector && n.querySelector(".chat-ui-card"));
                if (nHasCard && typeof chatUiParkCard === "function") chatUiParkCard(n);
                else if (n.parentNode) n.parentNode.removeChild(n);
            }
            streamingEl = el;
            if (chatList && mk) chatList.register(chatList.partKey(mk, "prose", 0), el);
            if (!hasStreamingWidget && (thinking || loading)) updateThinkingIndicator();
            chatAutoScroll(container);
            return;
        }

        // Cards without data-ui-id must NOT enter freeProse — reusing them as prose drops
        // markdown-body / bubble styles (tables look unstyled until full refresh).
        const old = streamNodes();
        const cardWrapById = Object.create(null);
        const freeCards = [];
        const freeProse = [];
        for (let i = 0; i < old.length; i++) {
            const n = old[i];
            const isCardWrap = (n.classList && (n.classList.contains("chat-assistant-card")
                    || n.classList.contains("chat-ui-card")))
                || (n.querySelector && n.querySelector(".chat-ui-card"));
            if (isCardWrap) {
                const card = (n.classList && n.classList.contains("chat-ui-card"))
                    ? n
                    : (n.querySelector && n.querySelector(".chat-ui-card"));
                const id = card && card.getAttribute && card.getAttribute("data-ui-id");
                if (id) cardWrapById[id] = n;
                else freeCards.push(n);
            } else {
                freeProse.push(n);
            }
        }

        const frag = [];
        let proseIdx = 0;
        let lastProse = null;
        for (let si = 0; si < segs.length; si++) {
            const seg = segs[si];
            if (seg.type === "card") {
                let wrap = seg.id && cardWrapById[seg.id];
                if (wrap) {
                    delete cardWrapById[seg.id];
                    wrap.className = "chat-msg chat-assistant-card";
                    if (wrap.getAttribute("data-stream-html") !== (seg.html || "")) {
                        wrap.innerHTML = seg.html || "";
                        wrap.setAttribute("data-stream-html", seg.html || "");
                        wrap.setAttribute("data-card-seed-html", seg.html || "");
                        if (typeof chatUiHydrateWebviewFrames === "function") {
                            chatUiHydrateWebviewFrames(wrap);
                        }
                        if (chatCardRegistry) {
                            const c = wrap.querySelector(".chat-ui-card[data-ui-id]");
                            if (c) chatCardRegistry.register(c, c.getAttribute("data-ui-id"));
                        }
                    }
                    frag.push(wrap);
                } else {
                    wrap = freeCards.shift();
                    if (!wrap || !wrap.isConnected) {
                        wrap = document.createElement("div");
                    }
                    wrap.className = "chat-msg chat-assistant-card";
                    wrap.setAttribute("data-chat-stream", "1");
                    if (wrap.getAttribute("data-stream-html") !== (seg.html || "")) {
                        wrap.innerHTML = seg.html || "";
                        wrap.setAttribute("data-stream-html", seg.html || "");
                        if (typeof chatUiHydrateWebviewFrames === "function") {
                            chatUiHydrateWebviewFrames(wrap);
                        }
                        if (chatCardRegistry) {
                            const c = wrap.querySelector(".chat-ui-card[data-ui-id]");
                            if (c) chatCardRegistry.register(c, c.getAttribute("data-ui-id"));
                        }
                    }
                    frag.push(wrap);
                }
            } else {
                let prose = freeProse[proseIdx++];
                // Guard: never paint prose into a leftover card wrap.
                if (!prose || !prose.isConnected
                    || (prose.classList && (prose.classList.contains("chat-assistant-card")
                        || prose.classList.contains("chat-ui-card")))
                    || (prose.querySelector && prose.querySelector(".chat-ui-card"))) {
                    prose = document.createElement("div");
                }
                prose.className = "chat-msg chat-assistant markdown-body";
                prose.setAttribute("data-chat-stream", "1");
                if (prose.getAttribute("data-stream-html") !== seg.html) {
                    prose.innerHTML = seg.html || "";
                    prose.setAttribute("data-stream-html", seg.html || "");
                }
                frag.push(prose);
                lastProse = prose;
            }
        }

        for (; proseIdx < freeProse.length; proseIdx++) {
            const n = freeProse[proseIdx];
            if (n && n.parentNode) n.parentNode.removeChild(n);
        }
        for (let ci = 0; ci < freeCards.length; ci++) {
            const n = freeCards[ci];
            if (!n) continue;
            if (typeof chatUiParkCard === "function") chatUiParkCard(n);
            else if (n.parentNode) n.parentNode.removeChild(n);
        }
        for (const id in cardWrapById) {
            if (!Object.prototype.hasOwnProperty.call(cardWrapById, id)) continue;
            const n = cardWrapById[id];
            if (!n) continue;
            if (typeof chatUiParkCard === "function") chatUiParkCard(n);
            else if (n.parentNode) n.parentNode.removeChild(n);
        }

        for (let i = 0; i < frag.length; i++) {
            const node = frag[i];
            node.setAttribute("data-chat-stream", "1");
            if (i === 0) {
                if (chatList) chatList.placeBeforeLoading(node);
                else container.appendChild(node);
            } else {
                const prev = frag[i - 1];
                if (node.parentNode !== container || prev.nextSibling !== node) {
                    if (prev.nextSibling) container.insertBefore(node, prev.nextSibling);
                    else if (chatList) chatList.placeBeforeLoading(node);
                    else container.appendChild(node);
                }
            }
        }

        if (chatList && mk) chatList.registerStreamSegs(mk, segs, frag);
        streamingEl = lastProse || frag[frag.length - 1] || null;
        if (chatCardRegistry && typeof reapplyUiPatches === "function") {
            reapplyUiPatches(chatCardRegistry, { bus: chatUiEventBus });
        }
        if (!hasStreamingWidget && (thinking || loading)) updateThinkingIndicator();
        chatAutoScroll(container);
    }

    function appendContentChunk(text) {
        if (!text) return;
        thinking = false;
        const last = messages[messages.length - 1];
        if (last && last.role === "assistant" && last.id == null) {
            if (chatList) chatList.ensureStreamKey(last);
            last.content = (last.content || "") + text;
            paintStreamingContent(renderMarkdown(last.content));
            return;
        }
        clearChatStreamMarkers();
        const row = { role: "assistant", content: text };
        if (chatList) row._listKey = chatList.beginStreamAssistant();
        messages.push(row);
        paintStreamingContent(renderMarkdown(text));
    }

    // forceNew: start a fresh details after tool result / new assistant (do not reuse prior block).
    function ensureLiveReasoningEl(forceNew) {
        const container = document.getElementById("chat-messages");
        if (!container) return null;
        const last = messages[messages.length - 1];
        const mk = chatList
            ? (last && last.role === "assistant"
                ? chatList.ensureStreamKey(last)
                : (chatList.currentStreamAssistantKey() || chatList.beginStreamAssistant()))
            : null;
        if (!forceNew && reasoningEl && reasoningEl.isConnected
            && (!chatList || chatList.ownsMessageNode(mk, reasoningEl.closest(".chat-reasoning")))) return reasoningEl;
        if (!forceNew && chatList && mk) {
            const details = chatList.get(chatList.partKey(mk, "reasoning"));
            if (details) {
                reasoningEl = details.querySelector(".reasoning-body") || details;
                return reasoningEl;
            }
        }
        if (chatList) chatList.setLoading(false);
        else {
            const loadingEl = container.querySelector(".chat-loading");
            if (loadingEl && loadingEl.parentNode) loadingEl.parentNode.removeChild(loadingEl);
        }
        const details = document.createElement("details");
        details.className = "chat-msg chat-reasoning";
        details.open = true;
        const summary = document.createElement("summary");
        summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
        details.appendChild(summary);
        const pre = document.createElement("div");
        pre.className = "reasoning-body";
        details.appendChild(pre);
        let programmatic = true;
        details.addEventListener("toggle", () => {
            if (programmatic) return;
            if (details.open) details.setAttribute("data-user-open", "1");
            else details.removeAttribute("data-user-open");
        });
        setTimeout(() => { programmatic = false; }, 0);
        if (chatList) chatList.placeBeforeLoading(details);
        else container.appendChild(details);
        reasoningEl = pre;
        if (chatList && mk) chatList.register(chatList.partKey(mk, "reasoning"), details);
        if (thinking || loading) updateThinkingIndicator();
        return reasoningEl;
    }

    function appendThinkChunk(text) {
        if (!text) return;
        const last = messages[messages.length - 1];
        const isNewMsg = !(last && last.role === "assistant" && last.id == null);
        if (isNewMsg) {
            clearChatStreamMarkers();
            const row = { role: "assistant", content: "", reasoning: text };
            if (chatList) row._listKey = chatList.beginStreamAssistant();
            messages.push(row);
        } else {
            if (chatList) chatList.ensureStreamKey(last);
            last.reasoning = (last.reasoning || "") + text;
        }
        streamingEl = null;
        // Never full-renderMessages for reasoning — park/rebuild still janks iframes.
        const body = (messages[messages.length - 1] && messages[messages.length - 1].reasoning) || "";
        if (!body.trim()) return; // Keep whitespace chunks in data, not as empty details.
        const bodyEl = ensureLiveReasoningEl(isNewMsg);
        if (!bodyEl) return;
        bodyEl.textContent = body;
        chatChildAutoScroll(document.getElementById("chat-messages"), bodyEl);
        chatAutoScroll(document.getElementById("chat-messages"));
    }

    /** Append one live tool-call row without full chat rebuild. */
    function appendLiveToolCallCell(tc) {
        if (!tc) return false;
        const container = document.getElementById("chat-messages");
        if (!container) return false;
        if (tc.id && String(tc.id).indexOf("uiobs_") === 0) return true;
        const toolName = (tc.function && tc.function.name) || tc.name || "";
        if (!toolName) return false;
        const timedRunning = (typeof isTimedRunningTool === "function")
            ? isTimedRunningTool(toolName)
            : (toolName === "exec_lua" || toolName === "exec_module"
                || toolName === "call_mcp_tool" || toolName === "list_mcp_tools");
        // The server sends tool_started at the real serial execution boundary.
        if (tc.id && execToolStartedAt[tc.id]) {
            tc._runningMeta = execToolStartedAt[tc.id];
        }
        const existing = (tc.id && chatList) ? chatList.getTool(tc.id) : null;
        if (existing) {
            tc._el = existing;
            if (timedRunning && loading) {
                existing.classList.add("has-result");
                if (typeof formatToolCall === "function") {
                    existing.innerHTML = formatToolCall(tc, null, null);
                }
                existing.onclick = (e) => openToolPopup(toolName, null, (tc.function && tc.function.arguments) || tc.arguments, e);
            }
            ensureExecRunningTimer();
            return true;
        }
        if (chatList) chatList.setLoading(false);
        else {
            const loadingEl = container.querySelector(".chat-loading");
            if (loadingEl && loadingEl.parentNode) loadingEl.parentNode.removeChild(loadingEl);
        }
        const div = document.createElement("div");
        if (tc.id) div.dataset.toolCallId = tc.id;
        if (toolName === "dispatch_agent_task") {
            let tcArgs = {};
            try { tcArgs = JSON.parse((tc.function && tc.function.arguments) || tc.arguments || "{}"); } catch (e) {}
            div.className = "sa-tool-call dispatch-clickable";
            div.onclick = (e) => openSlugChat(tcArgs.slug, e);
        } else if (timedRunning && loading) {
            div.className = "sa-tool-call has-result";
            div.onclick = (e) => openToolPopup(toolName, null, (tc.function && tc.function.arguments) || tc.arguments, e);
        } else {
            div.className = "sa-tool-call";
        }
        if (typeof formatToolCall === "function") {
            div.innerHTML = formatToolCall(tc, null, null);
        } else {
            div.innerHTML = formatAdminToolCall(tc);
        }
        tc._el = div;
        if (chatList) chatList.placeBeforeLoading(div);
        else container.appendChild(div);
        if (chatList && tc.id) chatList.register(chatList.partKey(null, "tc", tc.id), div);
        if (thinking || loading) updateThinkingIndicator();
        ensureExecRunningTimer();
        return true;
    }

    /**
     * Zero-reconcile: paint durable assistant prose without renderMessages/commitDesired.
     * For turns that never streamed (max-iterations / length warning after tools).
     */
    function appendDurableAssistantBubble(msg) {
        if (!msg || msg.role !== "assistant") return false;
        let content = msg.content == null ? "" : String(msg.content);
        if (!content) return true;
        const container = document.getElementById("chat-messages");
        if (!container || typeof renderMarkdown !== "function") return false;

        const thinkMatch = content.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
        if (thinkMatch) content = content.slice(thinkMatch[0].length);
        content = content.replace(/<tool_call>[\s\S]*?<\/tool_call>/g, "").trim();
        if (!content) return true;

        if (chatList) {
            if (msg.id != null && msg.id !== "") chatList.retargetAssistantIfNeeded(msg);
            else chatList.ensureStreamKey(msg);
        }
        const mk = chatList
            ? (msg._listKey
                || (msg.id != null && msg.id !== "" ? ("id:" + String(msg.id)) : chatList.msgKey(msg)))
            : null;

        const html = renderMarkdown(content);
        const segs = (typeof splitAssistantHtml === "function") ? splitAssistantHtml(html) : null;

        // Already have prose under this key: update if content differs (stale stream HTML).
        if (chatList && mk) {
            const existing = chatList.get(chatList.partKey(mk, "prose", 0));
            if (existing && existing.isConnected) {
                const want = (segs && segs[0] && segs[0].type !== "card")
                    ? (segs[0].html || "")
                    : html;
                if (existing.getAttribute("data-render-html") !== want
                    && existing.getAttribute("data-stream-html") !== want) {
                    existing.className = "chat-msg chat-assistant markdown-body";
                    existing.innerHTML = want;
                    existing.setAttribute("data-render-html", want);
                }
                if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(existing, content);
                else existing.dataset.raw = content;
                if (typeof setChatMsgTime === "function") setChatMsgTime(existing, msg.created_at, msg.usage, msg.model);
                if (thinking || loading) updateThinkingIndicator();
                return true;
            }
        }

        function placeNode(el) {
            if (chatList) chatList.placeBeforeLoading(el);
            else container.appendChild(el);
        }

        if (segs && segs.length) {
            let proseN = 0;
            for (let si = 0; si < segs.length; si++) {
                const seg = segs[si];
                if (!seg) continue;
                if (seg.type === "card") {
                    let cid = null;
                    const m = /data-ui-id="([^"]*)"/.exec(seg.html || "");
                    if (m) cid = m[1];
                    const ck = (chatList && mk) ? chatList.partKey(mk, "card", cid || "x") : null;
                    if (ck) {
                        const got = chatList.get(ck);
                        if (got && got.isConnected) {
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got, content);
                            else if (got.dataset) got.dataset.raw = content;
                            continue;
                        }
                    }
                    const wrap = document.createElement("div");
                    wrap.className = "chat-msg chat-assistant-card";
                    wrap.innerHTML = seg.html || "";
                    if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(wrap, content);
                    else wrap.dataset.raw = content;
                    if (typeof chatUiHydrateWebviewFrames === "function") {
                        chatUiHydrateWebviewFrames(wrap);
                    }
                    if (cid && chatCardRegistry) {
                        const c = wrap.querySelector(".chat-ui-card[data-ui-id]");
                        if (c) chatCardRegistry.register(c, cid);
                    }
                    placeNode(wrap);
                    if (chatList && ck) chatList.register(ck, wrap);
                } else {
                    const pk = (chatList && mk) ? chatList.partKey(mk, "prose", proseN) : null;
                    if (pk) {
                        const got = chatList.get(pk);
                        if (got && got.isConnected) {
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got, content);
                            else if (got.dataset) got.dataset.raw = content;
                            if (proseN === 0 && typeof setChatMsgTime === "function") {
                                setChatMsgTime(got, msg.created_at, msg.usage, msg.model);
                            }
                            proseN += 1;
                            continue;
                        }
                    }
                    const div = document.createElement("div");
                    div.className = "chat-msg chat-assistant markdown-body";
                    div.innerHTML = seg.html || "";
                    if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(div, content);
                    else div.dataset.raw = content;
                    if (proseN === 0 && typeof setChatMsgTime === "function") {
                        setChatMsgTime(div, msg.created_at, msg.usage, msg.model);
                    }
                    placeNode(div);
                    if (chatList && pk) chatList.register(pk, div);
                    proseN += 1;
                }
            }
        } else {
            const pk = (chatList && mk) ? chatList.partKey(mk, "prose", 0) : null;
            const div = document.createElement("div");
            div.className = "chat-msg chat-assistant markdown-body";
            div.innerHTML = html;
            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(div, content);
            else div.dataset.raw = content;
            if (typeof setChatMsgTime === "function") setChatMsgTime(div, msg.created_at, msg.usage, msg.model);
            placeNode(div);
            if (chatList && pk) chatList.register(pk, div);
        }

        if (thinking || loading) updateThinkingIndicator();
        return true;
    }

    /** Update an existing tool-call cell when tool result arrives. */
    function patchLiveToolResultCell(msg, event) {
        if (!msg || !msg.tool_call_id) return false;
        const container = document.getElementById("chat-messages");
        if (!container) return false;
        const id = String(msg.tool_call_id);
        let el = chatList ? chatList.getTool(id) : null;
        if (!el) {
            el = container.querySelector(`.sa-tool-call[data-tool-call-id="${CSS.escape(id)}"]`);
            if (el && chatList) chatList.register(chatList.partKey(null, "tc", id), el);
        }
        if (!el) return false;
        if (typeof tryRenderToolTreeCard === "function" && tryRenderToolTreeCard(msg.content)) {
            return false;
        }
        if (msg.tool_call_id && execToolStartedAt[msg.tool_call_id]) {
            delete execToolStartedAt[msg.tool_call_id];
        }
        const toolName = (event && event.name) || "";
        let args = null;
        let matchedTc = null;
        for (let i = messages.length - 1; i >= 0; i--) {
            const m = messages[i];
            if (m.role === "assistant" && m.tool_calls) {
                for (let j = 0; j < m.tool_calls.length; j++) {
                    if (m.tool_calls[j].id === msg.tool_call_id) {
                        matchedTc = m.tool_calls[j];
                        args = matchedTc.function ? matchedTc.function.arguments : matchedTc.arguments;
                        break;
                    }
                }
            }
            if (matchedTc) break;
        }
        const name = toolName || (matchedTc && matchedTc.function && matchedTc.function.name) || (matchedTc && matchedTc.name) || "";
        if (matchedTc && typeof formatToolCall === "function") {
            el.innerHTML = formatToolCall(
                matchedTc,
                msg.duration_ms != null ? msg.duration_ms : null,
                msg.content
            );
        }
        let isError = false;
        let isWarning = false;
        try { const p = JSON.parse(msg.content); if (p && p.error) isError = true; else if (p && p.warning) isWarning = true; } catch (e) {}
        if (name === "dispatch_agent_task") {
            let tcArgs = {};
            try { tcArgs = JSON.parse(args || "{}"); } catch (e) {}
            el.className = "sa-tool-call dispatch-clickable";
            el.onclick = (e) => openSlugChat(tcArgs.slug, e);
        } else {
            el.className = "sa-tool-call has-result" + (isError ? " has-error" : isWarning ? " has-warning" : "");
            el.onclick = (e) => openToolPopup(name, msg.content, args, e);
        }
        ensureExecRunningTimer();
        return true;
    }

    agentConn = createConnection({
        url: API + WA_CHAT,
        threadId: getChatThreadId(),
        reconnectDelay: 2000,
        onOpen(transport) {
            const panel = ensureAgentProcessPanel();
            if (panel) panel.onTransportOpen(transport);
        },
        onEvent(event) {
            if (event.type === "process_result") {
                const panel = ensureAgentProcessPanel();
                if (panel) panel.onProcessResult(event);
                return;
            }
            if (event.type === "process_log" || event.type === "process_log_error") {
                const panel = ensureAgentProcessPanel();
                if (panel) panel.onLogEvent(event);
                return;
            }
            if (event.type === "process_update") {
                if (event.slug === WA_SLUG && agentProcessPanel) {
                    agentProcessPanel.setProcesses(WA_SLUG, event.processes);
                }
                return;
            }
            // Refresh visible tabs only when a new scheduled turn explicitly revives one.
            if (event.type === "connected" && event.thread_visible === true) {
                Promise.resolve(refreshChatThreads()).catch(() => {});
            }

            // Shared bus may deliver all fork threads. Drop other-thread frames
            // except tasks_status / site_deleted / ui_* (site-level) and done (tab dots).
            function isOtherThreadEvent(ev) {
                return !!(ev && ev.thread_id && ev.thread_id !== getChatThreadId());
            }
            if (event.type === "done" && isOtherThreadEvent(event)) {
                const otherFinal = (typeof isChatTurnFinalDone === "function")
                    ? isChatTurnFinalDone(event)
                    : (event.final !== false && event.continue !== true);
                if (otherFinal && event.thread_id) {
                    setChatThreadRunning(event.thread_id, false);
                    renderChatThreadTabs();
                }
                return;
            }
            if (event.type !== "done"
                && event.type !== "tasks_status"
                && event.type !== "site_deleted"
                && event.type !== "ui_patch"
                && event.type !== "ui_broken"
                && event.type !== "ui_event_error"
                && event.type !== "ui_sync"
                && isOtherThreadEvent(event)) {
                if (event.type === "connected" && event.thread_id) {
                    setChatThreadRunning(event.thread_id, true);
                    renderChatThreadTabs();
                }
                return;
            }

            if (event.type === "tasks_status") {
                handleTasksStatus(event.tasks);
            } else if (event.type === "site_deleted") {
                closeFramesBySlug(event.slug);
            } else if (event.type === "history_begin") {
                messages = [];
                loadingHistory = true;
                // Map-only: keep current DOM until history_end. There rebindFromDom +
                // renderMessages/commitDesired key-diffs (drop orphans, reuse ids).
                if (chatList) chatList.clear();
                streamingEl = null;
                reasoningEl = null;
                if (event.session_id) sessionId = event.session_id;
                if (event.usage) updateUsage(event.usage);
                if (event.tasks) handleTasksStatus(event.tasks);
                // Always reset timers on history_begin; active turn re-seeds during paint.
                clearExecToolRunning();
                // Restore the server-owned start time for the tool that is actually running.
                const activeTool = event.active_tool;
                if (activeTool && activeTool.id && Number(activeTool.started_at) > 0) {
                    const activeName = activeTool.name || "";
                    let activeArgs = {};
                    try { activeArgs = JSON.parse(activeTool.arguments || "{}"); } catch (e) {}
                    const activeTimeout = (typeof getToolRunningTimeoutSec === "function")
                        ? getToolRunningTimeoutSec(activeName, activeArgs) : null;
                    execToolStartedAt[activeTool.id] = {
                        startedAt: Number(activeTool.started_at) * 1000,
                        timeoutSec: activeTimeout,
                    };
                }
                if (event.active) {
                    loading = true;
                    thinking = true;
                    replaying = true;
                    setChatThreadRunning(getChatThreadId(), true);
                } else {
                    loading = false;
                    thinking = false;
                    replaying = false;
                    replaySkipStream = false;
                    setChatThreadRunning(getChatThreadId(), false);
                }
                renderChatThreadTabs();
                updateSendButton();
            } else if (event.type === "history_messages") {
                // Batched history rows (connect stream). Append only; paint at history_end.
                const list = Array.isArray(event.messages) ? event.messages : [];
                for (let i = 0; i < list.length; i++) {
                    const ev = list[i];
                    if (!ev || !ev.role) continue;
                    messages.push({
                        role: ev.role,
                        id: ev.id,
                        content: ev.content,
                        reasoning: ev.reasoning,
                        model: ev.model,
                        tool_calls: ev.tool_calls,
                        tool_call_id: ev.tool_call_id,
                        duration_ms: ev.duration_ms,
                        created_at: ev.created_at,
                        usage: ev.usage,
                    });
                }
            } else if (event.type === "message") {
                const msg = {
                    role: event.role,
                    id: event.id,
                    content: event.content,
                    reasoning: event.reasoning,
                    model: event.model,
                    tool_calls: event.tool_calls,
                    tool_call_id: event.tool_call_id,
                    duration_ms: event.duration_ms,
                    created_at: event.created_at,
                    usage: event.usage,
                };
                if (!loadingHistory && msg.role === "tool" && event.name === "fork") {
                    Promise.resolve(refreshChatThreads()).catch(() => {});
                }
                if (loadingHistory) {
                    messages.push(msg);
                } else if (msg.id != null) {
                    const idx = messages.findIndex(m => m.id === msg.id);
                    if (idx >= 0) {
                        messages[idx] = Object.assign({}, messages[idx], msg);
                    } else if (msg.role === "user") {
                        let merged = false;
                        for (let i = messages.length - 1; i >= 0; i--) {
                            if (messages[i].role === "user" && messages[i].id == null
                                && userContentsEqual(messages[i].content, msg.content)) {
                                const prevKey = messages[i]._listKey || (chatList ? chatList.msgKey(messages[i], i) : null);
                                messages[i] = Object.assign({}, messages[i], msg);
                                if (chatList && prevKey && msg.id != null) {
                                    chatList.retarget(prevKey, "id:" + String(msg.id));
                                    messages[i]._listKey = "id:" + String(msg.id);
                                }
                                merged = true;
                                break;
                            }
                        }
                        if (!merged) messages.push(msg);
                    } else if (msg.role === "tool" && msg.tool_call_id) {
                        const tidx = messages.findIndex(m => m.role === "tool" && m.tool_call_id === msg.tool_call_id);
                        if (tidx >= 0) {
                            // Retarget chatList key from "tool:<tid>" to "id:<serverId>"
                            // so renderChat reuses the same DOM row after the durable
                            // tool message merges an id in (parity with the user branch
                            // above; fixes the "client-tool cell flashes then vanishes
                            // until reload" bug).
                            const prevKey = messages[tidx]._listKey
                                || (chatList ? chatList.msgKey(messages[tidx], tidx) : null);
                            messages[tidx] = Object.assign({}, messages[tidx], msg);
                            if (chatList && prevKey && msg.id != null) {
                                chatList.retarget(prevKey, "id:" + String(msg.id));
                                messages[tidx]._listKey = "id:" + String(msg.id);
                            }
                        } else {
                            messages.push(msg);
                        }
                    } else if (msg.role === "assistant") {
                        // Stream assistant has no id until durable type=message.
                        const last = messages[messages.length - 1];
                        if (last && last.role === "assistant" && last.id == null) {
                            messages[messages.length - 1] = Object.assign({}, last, msg);
                            if (chatList) chatList.retargetAssistantIfNeeded(messages[messages.length - 1]);
                        } else {
                            messages.push(msg);
                            if (chatList) chatList.retargetAssistantIfNeeded(msg);
                        }
                    } else {
                        messages.push(msg);
                    }
                } else {
                    messages.push(msg);
                }
                if (!loadingHistory) {
                    if (msg.role === "tool" && (event.name === "open_page" || event.name === "place_widget" || event.name === "close_page" || event.name === "set_layout")) {
                        loadFrames();
                    } else if (msg.role === "tool" && event.name === "set_background") {
                        fetch(API + "/workspace-agent/workspace").then(r => r.ok ? r.json() : null).then(data => {
                            if (data && data.background) applyWorkspaceBgFromState(data.background);
                            else if (data) applyWorkspaceBgFromState(null);
                        }).catch(() => {});
                    }
                    // Durable tool results may follow Resume after the old live cell was
                    // detached. Reconcile the full list so the placeholder is replaced.
                    let light = false;
                    if (msg.role === "tool" && msg.tool_call_id) {
                        // Durable tool messages are the normal completion path for
                        // server tools. Stop live elapsed tracking before rendering
                        // the completed cell, including later tools in the batch.
                        delete execToolStartedAt[msg.tool_call_id];
                        light = false;
                    } else if (msg.role === "user" && msg.id != null) {
                        // Optimistic bubble may already exist; retarget tmp → id if needed.
                        if (chatList) {
                            const uk = chatList.msgKey(msg);
                            const el = uk && chatList.get(uk);
                            light = !!(el && el.isConnected);
                        } else {
                            light = true;
                        }
                    } else if (msg.role === "assistant") {
                        light = true;
                        if (chatList) chatList.retargetAssistantIfNeeded(msg);
                        if (msg.reasoning && msg.reasoning.trim()) {
                            const rk = chatList && chatList.partKey(chatList.msgKey(msg), "reasoning");
                            const details = rk && chatList.get(rk);
                            if (!details || !details.isConnected) light = false;
                        }
                        if (Array.isArray(msg.tool_calls)) {
                            for (let ti = 0; ti < msg.tool_calls.length; ti++) {
                                const tc = msg.tool_calls[ti];
                                if (!tc || !tc.id) continue;
                                const hasCell = (chatList && chatList.getTool(tc.id))
                                    || document.querySelector(
                                        `.sa-tool-call[data-tool-call-id="${CSS.escape(String(tc.id))}"]`
                                    );
                                if (!hasCell && !appendLiveToolCallCell(tc)) light = false;
                            }
                        }
                        // No live stream (e.g. max-iterations warning): zero-reconcile append.
                        // Always call append when !streamingEl + content (create or patch).
                        if (msg.content && !streamingEl) {
                            if (!appendDurableAssistantBubble(msg)) light = false;
                        }
                        // Patch time + usage/model onto existing assistant bubble (stream lacked durable metadata).
                        if (light && (msg.created_at || msg.usage || msg.model)) {
                            // Find the exact bubble for this msg via chatList key, not global last.
                            let targetBubble = null;
                            if (chatList) {
                                if (msg.id != null && msg.id !== "") chatList.retargetAssistantIfNeeded(msg);
                                const mk = msg._listKey
                                    || (msg.id != null && msg.id !== "" ? ("id:" + String(msg.id)) : chatList.msgKey(msg));
                                if (mk) targetBubble = chatList.get(chatList.partKey(mk, "prose", 0));
                            }
                            if (targetBubble && typeof setChatMsgTime === "function") {
                                setChatMsgTime(targetBubble, msg.created_at, msg.usage, msg.model);
                            }
                        }
                    }
                    if (!light) {
                        renderMessages();
                        scrollMessages();
                    } else {
                        updateThinkingIndicator();
                        chatAutoScroll(document.getElementById("chat-messages"));
                    }
                }
            } else if (event.type === "history_end") {
                loadingHistory = false;
                if (event.active) {
                    replaying = true;
                    replaySkipStream = historyEndsWithCompletedAssistantTurn(messages);
                }
                updateSendButton();
                // history_begin cleared the key map only. Rebind existing keyed DOM so
                // renderMessages/commitDesired can key-diff without full wipe.
                if (chatList && typeof chatList.rebindFromDom === "function") {
                    chatList.rebindFromDom();
                }
                stripTrailingMaxIterationsWarnLocal(messages);
                streamingEl = null;
                reasoningEl = null;
                renderMessages();
                scrollMessages();
            } else if (event.type === "history") {
                messages = Array.isArray(event.messages) ? event.messages : [];
                // After mid-loop compact, event_buffer may lack a "connected" event —
                // restore session id from history so tool-result POSTs still match.
                if (event.session_id) sessionId = event.session_id;
                if (event.usage) updateUsage(event.usage);
                if (event.tasks) handleTasksStatus(event.tasks);
                // Always reset timers on full history packet; active turn re-seeds during paint.
                clearExecToolRunning();
                if (chatList) {
                    chatList.clear();
                    if (typeof chatList.rebindFromDom === "function") chatList.rebindFromDom();
                }
                stripTrailingMaxIterationsWarnLocal(messages);
                streamingEl = null;
                reasoningEl = null;
                if (event.active) {
                    loading = true;
                    thinking = true;
                    replaying = true;
                    replaySkipStream = historyEndsWithCompletedAssistantTurn(messages);
                    setChatThreadRunning(getChatThreadId(), true);
                } else {
                    loading = false;
                    thinking = false;
                    replaying = false;
                    replaySkipStream = false;
                    setChatThreadRunning(getChatThreadId(), false);
                }
                renderChatThreadTabs();
                updateSendButton();
                renderMessages();
                scrollMessages();
            } else if (event.type === "replay_end") {
                replaying = false;
                replaySkipStream = false;
            } else if (event.type === "connected") {
                sessionId = event.session_id;
                setChatThreadRunning(getChatThreadId(), true);
                renderChatThreadTabs();
                if (!loading) { loading = true; thinking = true; updateSendButton(); renderMessages(); }
            } else if (event.type === "chunk") {
                if (replaying && replaySkipStream) return;
                if (agentRetryCountdown.timer) { agentRetryCountdown.cancel(); }
                if (thinking) thinking = false;
                clearTimeout(chunkTimer);
                chunkTimer = setTimeout(() => {
                    if (loading) {
                        thinking = true;
                        // Footer only — do not full rebuild after idle gap.
                        updateThinkingIndicator();
                    }
                }, 2000);
                agentThinkParser.processChunk(event.content, appendContentChunk, appendThinkChunk);
                chatAutoScroll(document.getElementById("chat-messages"));
            } else if (event.type === "assistant_end") {
                if (replaying) replaySkipStream = true;
                streamingEl = null;
                thinking = true;
                clearTimeout(chunkTimer);
                // Footer only — full rebuild reloads webviews.
                updateThinkingIndicator();
            } else if (event.type === "thinking") {
                if (replaying) replaySkipStream = false;
                if (!loading) loading = true;
                thinking = true;
                clearTimeout(chunkTimer);
                updateSendButton();
                updateThinkingIndicator();
            } else if (event.type === "thinking_content") {
                if (replaying && replaySkipStream) return;
                if (thinking) thinking = false;
                appendThinkChunk(event.content || "");
            } else if (event.type === "tool_call") {
                // Keep reasoningEl so later thinking_content can re-find / patch without full rebuild.
                streamingEl = null;
                thinking = true;
                // Live progress; durable assistant+tool_calls may already be in messages.
                const tc = {id: event.id || event.tool_call_id, function: {name: event.name, arguments: event.arguments}};
                if (tc.id && messages.some(m => m.tool_calls && m.tool_calls.some(t => t.id === tc.id))) {
                    const existingAssistant = messages.find(m => m.role === "assistant" && Array.isArray(m.tool_calls)
                        && m.tool_calls.some(t => t && t.id === tc.id));
                    const existingToolCall = existingAssistant && existingAssistant.tool_calls.find(t => t && t.id === tc.id);
                    if (existingToolCall && !appendLiveToolCallCell(existingToolCall)) renderMessages();
                    return;
                }
                const last = messages[messages.length - 1];
                if (last && last.role === "assistant" && !last.tool_calls) {
                    last.tool_calls = [tc];
                } else if (last && last.role === "assistant" && last.tool_calls) {
                    last.tool_calls.push(tc);
                } else {
                    messages.push({role: "assistant", tool_calls: [tc]});
                }
                if (!appendLiveToolCallCell(tc)) renderMessages();
                else chatAutoScroll(document.getElementById("chat-messages"));
            } else if (event.type === "tool_started") {
                const id = event.tool_call_id || event.id;
                if (id && Number(event.started_at_ms || event.started_at) > 0) {
                    const started = Number(event.started_at_ms || event.started_at * 1000);
                    const startedName = event.name || "";
                    let startedArgs = {};
                    try { startedArgs = JSON.parse(event.arguments || "{}"); } catch (e) {}
                    const startedTimeout = (typeof getToolRunningTimeoutSec === "function")
                        ? getToolRunningTimeoutSec(startedName, startedArgs) : null;
                    execToolStartedAt[id] = {startedAt: started, timeoutSec: startedTimeout};
                    const el = document.querySelector(`.sa-tool-call[data-tool-call-id="${CSS.escape(String(id))}"]`);
                    if (el) {
                        const tc = messages.flatMap(m => Array.isArray(m.tool_calls) ? m.tool_calls : [])
                            .find(t => t && String(t.id) === String(id));
                        if (tc) {
                            tc._runningMeta = execToolStartedAt[id];
                            el.innerHTML = formatToolCall(tc, null, null);
                        }
                    }
                    ensureExecRunningTimer();
                }
            } else if (event.type === "pending_tool") {
                // Replay has no server waiter; only live events need client execution.
                if (replaying) return;
                handleClientTool(event);
            } else if (event.type === "tool_result") {
                // Legacy; prefer type=message role=tool.
                const existing = messages.findIndex(m => m.role === "tool" && m.tool_call_id === event.tool_call_id);
                const row = {role: "tool", tool_call_id: event.tool_call_id, content: event.content, duration_ms: event.duration_ms, id: event.id};
                if (existing >= 0) messages[existing] = Object.assign({}, messages[existing], row);
                else messages.push(row);
                if (event.name === "open_page" || event.name === "place_widget" || event.name === "close_page" || event.name === "set_layout") {
                    loadFrames();
                } else if (event.name === "set_background") {
                    fetch(API + "/workspace-agent/workspace").then(r => r.ok ? r.json() : null).then(data => {
                        if (data && data.background) applyWorkspaceBgFromState(data.background);
                        else if (data) applyWorkspaceBgFromState(null);
                    }).catch(() => {});
                }
                if (!patchLiveToolResultCell(row, event)) renderMessages();
                else chatAutoScroll(document.getElementById("chat-messages"));
            } else if (event.type === "user_message") {
                const last = messages[messages.length - 1];
                if (last && last.role === "user" && userContentsEqual(last.content, event.content)) {
                    last.content = event.content;
                    if (event.id != null) {
                        const prevKey = last._listKey || (chatList ? chatList.msgKey(last) : null);
                        last.id = event.id;
                        if (chatList && prevKey) {
                            chatList.retarget(prevKey, "id:" + String(event.id));
                            last._listKey = "id:" + String(event.id);
                        }
                    }
                    // Optimistic bubble already shown; id assign needs no rebuild.
                } else {
                    messages.push({role: "user", content: event.content, id: event.id});
                    renderMessages();
                }
            } else if (event.type === "queued_message") {
                queuedMessages.push({slug: event.slug, summary: event.summary});
                renderMessages();
            } else if (event.type === "done") {
                if (agentRetryCountdown.timer) { agentRetryCountdown.cancel(); }
                const hasFullMessages = Array.isArray(event.messages);
                if (hasFullMessages) {
                    const liveTools = messages.filter(m => m && m.role === "tool" && m.tool_call_id);
                    const liveToolCalls = [];
                    messages.forEach(message => {
                        if (!message || message.role !== "assistant" || !Array.isArray(message.tool_calls)) return;
                        message.tool_calls.forEach(toolCall => {
                            if (toolCall && toolCall.id && !liveToolCalls.some(item => item.id === toolCall.id)) {
                                liveToolCalls.push(toolCall);
                            }
                        });
                    });
                    const nextMessages = event.messages.slice();
                    let nextAssistant = null;
                    for (let i = nextMessages.length - 1; i >= 0; i--) {
                        if (nextMessages[i] && nextMessages[i].role === "assistant") {
                            nextAssistant = nextMessages[i];
                            break;
                        }
                    }
                    if (nextAssistant && liveToolCalls.length) {
                        if (!Array.isArray(nextAssistant.tool_calls)) nextAssistant.tool_calls = [];
                        liveToolCalls.forEach(toolCall => {
                            if (!nextAssistant.tool_calls.some(item => item && item.id === toolCall.id)) {
                                nextAssistant.tool_calls.push(toolCall);
                            }
                        });
                    }
                    const nextToolIds = new Set(nextMessages
                        .filter(m => m && m.role === "tool" && m.tool_call_id)
                        .map(m => m.tool_call_id));
                    liveTools.forEach(tool => {
                        if (!nextToolIds.has(tool.tool_call_id)) nextMessages.push(tool);
                    });
                    messages = nextMessages;
                    stripTrailingMaxIterationsWarnLocal(messages);
                }
                // Mid-loop compact: final=false / continue=true — keep stop UI.
                const isFinalDone = (typeof isChatTurnFinalDone === "function")
                    ? isChatTurnFinalDone(event)
                    : (event.final !== false && event.continue !== true);
                if (isFinalDone) {
                    queuedMessages = [];
                    loading = false;
                    thinking = false;
                    agentThinkParser.reset();
                    clearTimeout(chunkTimer);
                    streamingEl = null;
                    reasoningEl = null;
                    replaying = false;
                    replaySkipStream = false;
                    // Stop hanging elapsed badges when turn ends without a tool result.
                    clearExecToolRunning({ stripBadges: !hasFullMessages });
                    setChatThreadRunning(getChatThreadId(), false, {
                        finishEvent: isFinalDone,
                        promptCacheTtl: event.prompt_cache_ttl,
                    });
                } else {
                    loading = true;
                    thinking = true;
                    streamingEl = null;
                }
                updateSendButton();
                // Stream already painted; full rebuild only when server replaces history.
                // Missing durable assistant bubble → zero-reconcile append.
                if (hasFullMessages) {
                    renderMessages();
                } else {
                    let needPaint = false;
                    let didAppend = false;
                    if (isFinalDone) {
                        const last = messages[messages.length - 1];
                        if (last && last.role === "assistant" && last.content) {
                            if (appendDurableAssistantBubble(last)) didAppend = true;
                            else needPaint = true;
                        }
                    }
                    if (needPaint) {
                        renderMessages();
                    } else if (isFinalDone) {
                        const c = document.getElementById("chat-messages");
                        if (c) {
                            c.querySelectorAll("details.chat-reasoning").forEach((d) => {
                                if (d.getAttribute("data-user-open") !== "1") d.open = false;
                            });
                        }
                    }
                    updateThinkingIndicator();
                    chatAutoScroll(
                        document.getElementById("chat-messages"),
                        (needPaint || didAppend) ? { force: true } : undefined
                    );
                }
                if (isFinalDone) {
                    if (event.usage) updateUsage(event.usage);
                    renderChatThreadTabs();
                }
            } else if (event.type === "retrying") {
                loading = true;
                thinking = true;
                clearTimeout(chunkTimer);
                updateSendButton();
                updateThinkingIndicator();
                const container = document.getElementById("chat-messages");
                let el = (chatList && chatList.getLoading()) || (container && container.querySelector(".chat-loading"));
                if (el) {
                    if (chatList) chatList.register(chatList.partKey(null, "loading"), el);
                    agentRetryCountdown.start(el, event.attempt, event.max_retries, event.retry_at, event.reason, event.retry_at_ms);
                }
            } else if (event.type === "providers_snapshot") {
                // Ephemeral: rebuild provider select from the SSE-carried list.
                applyChatProvidersSnapshot(event);
            } else if (event.type === "ui_patch") {
                if (!event.card_id || typeof applyUiPatch !== "function") return;
                // Both hosts consume the same ui_patch protocol; each mounted card
                // is applied with the bus/registry that owns that DOM instance.
                const chatEl = chatCardRegistry && chatCardRegistry.get(event.card_id);
                const wsElPatch = workspaceCardRegistry && workspaceCardRegistry.get(event.card_id);
                if (wsElPatch && wsElPatch !== chatEl) {
                    applyWorkspaceWidgetPatch(event);
                } else if (chatEl) {
                    applyUiPatch(chatEl, event, { bus: chatUiEventBus });
                    if (event.client_actions && typeof runClientActions === "function") {
                        runClientActions(event.client_actions, {
                            registry: chatCardRegistry,
                            toast: typeof showToast === "function" ? showToast : null,
                            sendChat: function (text) {
                                const input = document.getElementById("chat-input");
                                if (input) {
                                    input.value = text;
                                    if (typeof sendMessage === "function") sendMessage();
                                }
                            },
                            reloadChat: function () {
                                if (typeof loadHistory === "function") loadHistory();
                                else window.location.reload();
                            },
                        });
                    }
                }
            } else if (event.type === "ui_broken") {
                if (!event.card_id) return;
                const el = chatCardRegistry && chatCardRegistry.get(event.card_id);
                if (el && chatCardRegistry && typeof chatCardRegistry.markBroken === "function") {
                    chatCardRegistry.markBroken(el, event.error);
                }
                const wsBroken = workspaceCardRegistry && workspaceCardRegistry.get(event.card_id);
                if (wsBroken && workspaceCardRegistry && typeof workspaceCardRegistry.markBroken === "function") {
                    workspaceCardRegistry.markBroken(wsBroken, event.error);
                }
                if (chatUiEventBus && typeof chatUiEventBus.dropCard === "function") {
                    chatUiEventBus.dropCard(event.card_id);
                }
            } else if (event.type === "ui_event_error") {
                console.warn("[ui_event_error]", event.card_id, event.error);
                const errS = String(event.error || "");
                if (event.card_id && (errS.indexOf("broken") === 0 || errS.indexOf("broken:") >= 0)) {
                    const el = chatCardRegistry && chatCardRegistry.get(event.card_id);
                    if (el && chatCardRegistry && typeof chatCardRegistry.markBroken === "function") {
                        chatCardRegistry.markBroken(el, errS.replace(/^broken:\s*/, ""));
                    }
                    const wsBroken2 = workspaceCardRegistry && workspaceCardRegistry.get(event.card_id);
                    if (wsBroken2 && workspaceCardRegistry && typeof workspaceCardRegistry.markBroken === "function") {
                        workspaceCardRegistry.markBroken(wsBroken2, errS.replace(/^broken:\s*/, ""));
                    }
                    if (chatUiEventBus && typeof chatUiEventBus.dropCard === "function") {
                        chatUiEventBus.dropCard(event.card_id);
                    }
                }
            } else if (event.type === "error") {
                const errorText = String(event.content);
                const translatedError = window.LuanI18n ? window.LuanI18n.t(errorText) : errorText;
                messages.push({role: "assistant", content: "[Error] " + translatedError});
                loading = false;
                thinking = false;
                clearTimeout(chunkTimer);
                streamingEl = null;
                replaying = false;
                replaySkipStream = false;
                clearExecToolRunning();
                updateSendButton();
                renderMessages();
            }
        },
        // SSE end without history_end: paint buffered rows (same as admin proxy chat).
        onStreamEnd() {
            if (processConnectionGeneration === agentProcessConnectionGeneration) {
                const panel = ensureAgentProcessPanel();
                if (panel) panel.onTransportClose();
            }
            if (!loadingHistory) return;
            loadingHistory = false;
            replaying = false;
            replaySkipStream = false;
            updateSendButton();
            if (chatList && typeof chatList.rebindFromDom === "function") {
                chatList.rebindFromDom();
            }
            streamingEl = null;
            reasoningEl = null;
            renderMessages();
            scrollMessages();
        },
    });
    if (chatUiEventBus) {
        chatUiEventBus.setSend(function (payload) {
            if (agentConn && typeof agentConn.send === "function") {
                return agentConn.send(payload);
            }
            return false;
        });
        chatUiEventBus.setRegistry(chatCardRegistry);
    }
    agentConn.start();
}

// Client tool execution
let execJsApprovedUntil = 0;
let execJsMode = "auto_deny";

async function handleClientTool(event) {
    const name = event.name;
    let args = {};
    try { args = JSON.parse(event.arguments || "{}"); } catch {}

    // Prefer session id carried on the event (survives compact / late connect).
    // Never treat non-string (null/undefined) as valid — JSON null would 500 the server.
    if (typeof event.session_id === "string" && event.session_id) {
        sessionId = event.session_id;
    }
    const sid = (typeof event.session_id === "string" && event.session_id)
        || (typeof sessionId === "string" && sessionId)
        || null;
    const toolCallId = event.tool_call_id || event.id;
    if (!sid || !toolCallId) {
        console.warn("pending_tool missing session_id or tool_call_id", event, "sessionId=", sessionId);
        return;
    }

    const liveToolCall = {
        id: toolCallId,
        name: name,
        function: {name: name, arguments: event.arguments || "{}"},
    };
    let toolCallOwner = null;
    for (let i = messages.length - 1; i >= 0; i--) {
        const candidate = messages[i];
        if (candidate.role === "assistant") {
            if (!Array.isArray(candidate.tool_calls)) candidate.tool_calls = [];
            if (!candidate.tool_calls.some(tc => tc && tc.id === toolCallId)) {
                candidate.tool_calls.push(liveToolCall);
            }
            toolCallOwner = candidate;
            break;
        }
    }
    if (!toolCallOwner) {
        messages.push({role: "assistant", content: "", tool_calls: [liveToolCall]});
    }
    if (typeof appendLiveToolCallCell === "function") {
        appendLiveToolCallCell(liveToolCall);
    } else {
        renderMessages();
    }

    let result;
    if (name === "open_page") {
        result = await execOpenPage(args);
    } else if (name === "place_widget") {
        result = await execPlaceWidget(args);
    } else if (name === "close_page" || name === "close_placement") {
        result = execClosePage(args);
    } else if (name === "reload_page") {
        result = execReloadPage(args);
    } else if (name === "set_layout") {
        result = execSetLayout(args);
    } else if (name === "lock_layout") {
        layoutLocked = true;
        document.getElementById("workspace").classList.toggle("layout-locked", true);
        postJSON("/workspace-agent/workspace", {layout_locked: true});
        result = JSON.stringify({ok: true});
    } else if (name === "unlock_layout") {
        layoutLocked = false;
        document.getElementById("workspace").classList.toggle("layout-locked", false);
        postJSON("/workspace-agent/workspace", {layout_locked: false});
        result = JSON.stringify({ok: true});
    } else if (name === "exec_js") {
        if (execJsMode === "auto_approve") {
            execJsApprovedUntil = Infinity;
        }
        if (execJsApprovedUntil === Infinity || Date.now() < execJsApprovedUntil) {
            result = execJs(args);
        } else {
            const decision = await showExecJsConfirm(args.code || "", execJsMode);
            if (decision === "deny") {
                result = JSON.stringify({error: "user denied exec_js"});
            } else if (decision === "timeout") {
                result = JSON.stringify({error: "user authorization timed out (exec_js requires user approval in the browser)"});
            } else {
                if (decision === "session") execJsApprovedUntil = Infinity;
                result = execJs(args);
            }
        }
    } else if (name === "get_console_logs") {
        result = execGetConsoleLogs(args);
    } else {
        result = JSON.stringify({error: "unknown client tool"});
    }

    const toolMsg = {role: "tool", tool_call_id: toolCallId, content: result};
    const existingTool = messages.findIndex(m => m.role === "tool" && m.tool_call_id === toolCallId);
    if (existingTool >= 0) messages[existingTool] = Object.assign({}, messages[existingTool], toolMsg);
    else messages.push(toolMsg);
    if (typeof patchLiveToolResultCell === "function") {
        if (!patchLiveToolResultCell(toolMsg, {name: name})) renderMessages();
    } else {
        renderMessages();
    }

    try {
        const resp = await fetch(API + WA_CHAT_TOOL_RESULT, {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({
                session_id: sid,
                tool_call_id: toolCallId,
                content: result,
                thread_id: getChatThreadId(),
            }),
        });
        if (!resp.ok) {
            console.warn("tool-result post failed", resp.status, await resp.text().catch(() => ""));
        }
    } catch (e) {
        console.warn("tool-result post error", e);
    }
}

// Canvas placement management (widget only; iframe open_page retired)
async function execOpenPage(args) {
    return JSON.stringify({
        ok: false,
        deprecated: true,
        error: "open_page is retired: workspace iframe placements are disabled. "
            + "Pin a persistent Chat UI widget (place_widget) or embed pages via a widget body node type=webview.",
    });
}

async function execPlaceWidget(args) {
    const widgetId = args.widget_id || args.id;
    if (!widgetId) return JSON.stringify({error: "widget_id required"});
    const sourceSlug = args.source_slug || args.slug || WA_SLUG;
    const placeId = args.placement_id || stablePlacementId(sourceSlug, widgetId);
    const prev = placements[placeId];
    // Explicit agent layout is respected; default / library pin cascades to avoid overlap.
    let layout;
    if (args.layout && (args.layout.x != null || args.layout.y != null)) {
        layout = {
            x: args.layout.x != null ? args.layout.x : 5,
            y: args.layout.y != null ? args.layout.y : 5,
            width: args.layout.width != null ? args.layout.width : 40,
            height: args.layout.height != null ? args.layout.height : 50,
            z: args.layout.z || 1,
            unit: args.layout.unit || "%",
            transform: args.layout.transform || "",
        };
        // Still avoid total overlap if placing a brand-new id without coords intent:
        // when only width/height given with zeros, cascade.
        if (!prev && args.layout.x == null && args.layout.y == null) {
            layout = allocatePlacementLayout(layout);
        }
    } else if (prev && prev.layout) {
        layout = prev.layout;
    } else {
        layout = allocatePlacementLayout({ x: 5, y: 5, width: 40, height: 50, z: 1, unit: "%" });
    }
    placements[placeId] = {
        id: placeId,
        kind: "widget",
        source_slug: sourceSlug,
        widget_id: widgetId,
        title: args.title || (prev && prev.title) || widgetId,
        layout,
        pinned: args.pinned !== false,
        ui: args.ui || (prev && prev.ui) || null,
    };
    if (!placements[placeId].ui) {
        const ui = await fetchWidgetUi(sourceSlug, widgetId);
        if (ui) {
            placements[placeId].ui = ui;
            if ((!args.title && !(prev && prev.title)) && ui.strip && ui.strip.label) {
                placements[placeId].title = ui.strip.label;
            }
        }
    }
    syncFramesFromPlacements();
    renderWorkspace();
    saveFrames();
    if (typeof refreshWidgetLibrary === "function") refreshWidgetLibrary();
    return JSON.stringify({
        ok: true,
        id: placeId,
        kind: "widget",
        widget_id: widgetId,
        source_slug: sourceSlug,
        workspace_synced: true,
        hint: "Widget placed and workspace synchronized automatically; no separate refresh command is needed. Call get_workspace only if you need to verify the current placements.",
    });
}

function execClosePage(args) {
    const container = document.getElementById("workspace-frames");
    const closed = [], notFound = [];
    const ids = [];
    if (Array.isArray(args.ids)) {
        for (const id of args.ids) if (id) ids.push(String(id));
    } else if (args.id) {
        ids.push(String(args.id));
    }
    // Also accept widget_id (+ optional source_slug/slug) to unpin without knowing placement id.
    const widgetId = args.widget_id || args.widgetId;
    if (widgetId) {
        const srcFilter = args.source_slug || args.slug || null;
        for (const [pid, p] of Object.entries(placements)) {
            if (!p) continue;
            const wid = p.widget_id || p.id;
            if (wid !== widgetId) continue;
            if (srcFilter && (p.source_slug || p.slug || WA_SLUG) !== srcFilter) continue;
            ids.push(pid);
        }
    }
    const uniq = [...new Set(ids)];
    if (uniq.length === 0) {
        return JSON.stringify({error: "id, ids, or widget_id required"});
    }
    for (const id of uniq) {
        if (!placements[id] && !frames[id]) { notFound.push(id); continue; }
        delete placements[id];
        delete frames[id];
        delete frameNav[id];
        const el = container.querySelector(`.frame-container[data-id="${id}"]`);
        if (el) el.remove();
        closed.push(id);
    }
    updateWorkspaceVisibility();
    saveFrames();
    if (typeof refreshWidgetLibrary === "function") refreshWidgetLibrary();
    if (notFound.length > 0 && closed.length === 0) {
        return JSON.stringify({error: "placement not found: " + notFound.join(", ")});
    }
    return JSON.stringify({ok: true, closed, ...(notFound.length > 0 ? {not_found: notFound} : {})});
}

async function execReloadPage(args) {
    const ids = args.ids || (args.id ? [args.id] : []);
    if (ids.length === 0) return JSON.stringify({error: "id or ids required"});
    const reloaded = [], notFound = [];
    for (const id of ids) {
        const p = placements[id];
        if (!p) { notFound.push(id); continue; }
        const wid = p.widget_id || p.id;
        const src = p.source_slug || WA_SLUG;
        const ui = await fetchWidgetUi(src, wid);
        if (ui && placements[id]) placements[id].ui = ui;
        const el = document.querySelector(`.frame-container[data-id="${CSS.escape(id)}"]`);
        if (el) {
            const body = el.querySelector(".placement-widget-body");
            if (body) {
                body.dataset.uiSig = "";
                body.dataset.empty = "";
                body.dataset.opened = "";
            }
        }
        renderWorkspace();
        reloaded.push(id);
    }
    if (notFound.length > 0 && reloaded.length === 0) return JSON.stringify({error: "placement not found: " + notFound.join(", ")});
    return JSON.stringify({ok: true, reloaded, ...(notFound.length > 0 ? {not_found: notFound} : {})});
}

function closeFramesBySlug(slug) {
    const container = document.getElementById("workspace-frames");
    let changed = false;
    for (const id of Object.keys(placements)) {
        const p = placements[id];
        if (p && (p.source_slug === slug || p.slug === slug)) {
            delete placements[id];
            delete frames[id];
            delete frameNav[id];
            const el = container.querySelector(`.frame-container[data-id="${id}"]`);
            if (el) el.remove();
            changed = true;
        }
    }
    if (changed) {
        updateWorkspaceVisibility();
        saveFrames();
        if (typeof refreshWidgetLibrary === "function") refreshWidgetLibrary();
    }
}

function execSetLayout(args) {
    const specs = args.placements || args.frames;
    if (!Array.isArray(specs) || specs.length === 0) {
        return JSON.stringify({error: "frames or placements array is required"});
    }
    const errors = [];
    const animate = args.animate !== false;
    for (const spec of specs) {
        const p = placements[spec.id] || frames[spec.id];
        if (!p) { errors.push("unknown id: " + spec.id); continue; }
        const layout = {
            x: spec.x, y: spec.y,
            width: spec.width, height: spec.height,
            z: spec.z || 1,
            unit: spec.unit || "%",
            transform: spec.transform || "",
        };
        if (placements[spec.id]) placements[spec.id].layout = layout;
        if (frames[spec.id]) frames[spec.id].layout = layout;
    }
    syncFramesFromPlacements();
    if (animate) {
        document.querySelectorAll(".frame-container").forEach(el => {
            el.style.transition = "left 0.4s ease, top 0.4s ease, width 0.4s ease, height 0.4s ease, transform 0.4s ease";
        });
        specs.forEach(spec => {
            const el = document.querySelector(`.frame-container[data-id="${spec.id}"]`);
            if (!el) return;
            const u = spec.unit || "%";
            el.style.left = spec.x + u;
            el.style.top = spec.y + u;
            el.style.width = spec.width + u;
            el.style.height = spec.height + u;
            if (spec.z) el.style.zIndex = spec.z;
            el.style.transform = spec.transform || "";
        });
        setTimeout(() => {
            document.querySelectorAll(".frame-container").forEach(el => { el.style.transition = ""; });
        }, 450);
    } else {
        renderWorkspace();
    }
    saveFrames();
    if (errors.length) return JSON.stringify({ok: true, warnings: errors});
    return JSON.stringify({ok: true});
}

function getFrameWindow(id) {
    const el = document.querySelector('.frame-container[data-id="' + id + '"] iframe');
    if (!el) return null;
    try { return el.contentWindow; } catch { return null; }
}

function execJs(args) {
    return JSON.stringify({
        ok: false,
        deprecated: true,
        error: "exec_js is retired with workspace iframes. Use widget runtime or admin site preview.",
    });
}

function execGetConsoleLogs(args) {
    return JSON.stringify({
        ok: false,
        deprecated: true,
        error: "get_console_logs is retired with workspace iframes.",
    });
}

let frameZ = 10;
const frameNav = {};

function applyFrameLayoutStyle(el, layout) {
    const l = layout || {x: 0, y: 0, width: 100, height: 100, z: 1, unit: "%"};
    const u = l.unit || "%";
    el.style.position = "absolute";
    el.style.left = l.x + u;
    el.style.top = l.y + u;
    el.style.width = l.width + u;
    el.style.height = l.height + u;
    el.style.zIndex = String(l.z || 1);
    if (l.transform) {
        el.style.transform = l.transform;
        el.style.transformStyle = "preserve-3d";
    } else {
        el.style.transform = "";
        el.style.transformStyle = "";
    }
}

// --- Magnetic snap (drag + resize) ---
const SNAP_THRESHOLD = 8; // px
const SNAP_GAP = 8;       // preferred gap between cards when "near"

function collectSnapTargets(container, excludeEl) {
    const cw = container.offsetWidth;
    const ch = container.offsetHeight;
    const xLines = []; // { pos, guide }
    const yLines = [];
    // Canvas edges + center
    xLines.push({ pos: 0, guide: 0 });
    xLines.push({ pos: cw / 2, guide: cw / 2 });
    xLines.push({ pos: cw, guide: cw });
    yLines.push({ pos: 0, guide: 0 });
    yLines.push({ pos: ch / 2, guide: ch / 2 });
    yLines.push({ pos: ch, guide: ch });
    const others = [...container.querySelectorAll(".frame-container")].filter(f => f !== excludeEl);
    others.forEach(other => {
        const ol = other.offsetLeft, ot = other.offsetTop;
        const ow = other.offsetWidth, oh = other.offsetHeight;
        // edges + center
        xLines.push({ pos: ol, guide: ol });
        xLines.push({ pos: ol + ow / 2, guide: ol + ow / 2 });
        xLines.push({ pos: ol + ow, guide: ol + ow });
        // gap-aligned outer edges (place my left at other.right + gap, etc.)
        xLines.push({ pos: ol - SNAP_GAP, guide: ol });
        xLines.push({ pos: ol + ow + SNAP_GAP, guide: ol + ow });
        yLines.push({ pos: ot, guide: ot });
        yLines.push({ pos: ot + oh / 2, guide: ot + oh / 2 });
        yLines.push({ pos: ot + oh, guide: ot + oh });
        yLines.push({ pos: ot - SNAP_GAP, guide: ot });
        yLines.push({ pos: ot + oh + SNAP_GAP, guide: ot + oh });
    });
    return { xLines, yLines, cw, ch };
}

/** Pick nearest target within threshold; returns {delta, guide} or null. */
function nearestSnap(value, lines, threshold) {
    let best = null;
    for (let i = 0; i < lines.length; i++) {
        const d = lines[i].pos - value;
        const ad = Math.abs(d);
        if (ad <= threshold && (!best || ad < best.ad)) {
            best = { delta: d, guide: lines[i].guide, ad };
        }
    }
    return best;
}

/**
 * Snap a moving box. edges: which edges participate {left,right,top,bottom,cx,cy}.
 * For drag all true; for resize only the moving sides.
 * Returns { left, top, width, height, guides:[{axis,pos}] }.
 */
function computeSnap(box, targets, opts) {
    opts = opts || {};
    const thr = opts.threshold != null ? opts.threshold : SNAP_THRESHOLD;
    const edges = opts.edges || { left: true, right: true, top: true, bottom: true, cx: true, cy: true };
    let left = box.left, top = box.top, width = box.width, height = box.height;
    const guides = [];
    if (opts.disabled) {
        return { left, top, width, height, guides };
    }

    // X axis: try left, right, center — pick best single delta for the whole box
    // when moving (preserve width). For resize, adjust the active edge only.
    const resizeX = opts.resizeX; // 'l' | 'r' | null
    const resizeY = opts.resizeY; // 't' | 'b' | null

    if (resizeX === "l") {
        const hit = nearestSnap(left, targets.xLines, thr);
        if (hit) {
            const newLeft = left + hit.delta;
            const newW = width - hit.delta;
            if (newW >= (opts.minW || 180)) {
                left = newLeft;
                width = newW;
                guides.push({ axis: "v", pos: hit.guide });
            }
        }
    } else if (resizeX === "r") {
        const right = left + width;
        const hit = nearestSnap(right, targets.xLines, thr);
        if (hit) {
            const newW = width + hit.delta;
            if (newW >= (opts.minW || 180)) {
                width = newW;
                guides.push({ axis: "v", pos: hit.guide });
            }
        }
    } else {
        // drag: consider left, right, cx — choose smallest |delta|
        const cands = [];
        if (edges.left) {
            const h = nearestSnap(left, targets.xLines, thr);
            if (h) cands.push(h);
        }
        if (edges.right) {
            const h = nearestSnap(left + width, targets.xLines, thr);
            if (h) cands.push(h);
        }
        if (edges.cx) {
            const h = nearestSnap(left + width / 2, targets.xLines, thr);
            if (h) cands.push(h);
        }
        if (cands.length) {
            cands.sort((a, b) => a.ad - b.ad);
            left += cands[0].delta;
            guides.push({ axis: "v", pos: cands[0].guide });
        }
    }

    if (resizeY === "t") {
        const hit = nearestSnap(top, targets.yLines, thr);
        if (hit) {
            const newTop = top + hit.delta;
            const newH = height - hit.delta;
            if (newH >= (opts.minH || 120)) {
                top = newTop;
                height = newH;
                guides.push({ axis: "h", pos: hit.guide });
            }
        }
    } else if (resizeY === "b") {
        const bottom = top + height;
        const hit = nearestSnap(bottom, targets.yLines, thr);
        if (hit) {
            const newH = height + hit.delta;
            if (newH >= (opts.minH || 120)) {
                height = newH;
                guides.push({ axis: "h", pos: hit.guide });
            }
        }
    } else {
        const cands = [];
        if (edges.top) {
            const h = nearestSnap(top, targets.yLines, thr);
            if (h) cands.push(h);
        }
        if (edges.bottom) {
            const h = nearestSnap(top + height, targets.yLines, thr);
            if (h) cands.push(h);
        }
        if (edges.cy) {
            const h = nearestSnap(top + height / 2, targets.yLines, thr);
            if (h) cands.push(h);
        }
        if (cands.length) {
            cands.sort((a, b) => a.ad - b.ad);
            top += cands[0].delta;
            guides.push({ axis: "h", pos: cands[0].guide });
        }
    }

    // Clamp lightly inside canvas (allow slight overflow for feel)
    if (targets.cw > 0) {
        if (left + width < 20) left = 20 - width;
        if (left > targets.cw - 20) left = targets.cw - 20;
    }
    if (targets.ch > 0) {
        if (top + height < 20) top = 20 - height;
        if (top > targets.ch - 20) top = targets.ch - 20;
    }

    return { left, top, width, height, guides };
}

function createSnapGuideLayer(container) {
    const guides = [];
    return {
        show(list) {
            this.clear();
            (list || []).forEach(g => {
                const el = document.createElement("div");
                el.className = "snap-guide snap-guide-" + g.axis + (g.gap ? " snap-guide-gap" : "");
                if (g.axis === "v") el.style.left = g.pos + "px";
                else el.style.top = g.pos + "px";
                container.appendChild(el);
                guides.push(el);
            });
        },
        clear() {
            guides.forEach(g => g.remove());
            guides.length = 0;
        },
    };
}

/** Find a %-layout that does not heavily overlap existing placements. */
function allocatePlacementLayout(preferred) {
    const base = preferred || { x: 5, y: 5, width: 40, height: 50, z: 1, unit: "%", transform: "" };
    const layout = {
        x: Number(base.x) || 5,
        y: Number(base.y) || 5,
        width: Number(base.width) || 40,
        height: Number(base.height) || 50,
        z: base.z || 1,
        unit: base.unit || "%",
        transform: base.transform || "",
    };
    if (base && (base.x != null || base.y != null) && preferred && preferred.__exact) {
        return layout;
    }
    // If caller passed explicit layout (agent set_layout path), respect it when
    // both x and y provided via args.layout from agent — detect by preferred having
    // been user-supplied: we only cascade when using defaults.
    const ids = Object.keys(placements);
    if (!ids.length) return layout;

    const overlaps = (a, b) => {
        const ax2 = a.x + a.width, ay2 = a.y + a.height;
        const bx2 = b.x + b.width, by2 = b.y + b.height;
        const gap = 1; // %
        return !(ax2 + gap <= b.x || bx2 + gap <= a.x || ay2 + gap <= b.y || by2 + gap <= a.y);
    };

    const existing = ids.map(id => {
        const l = placements[id] && placements[id].layout;
        if (!l) return null;
        return {
            x: Number(l.x) || 0,
            y: Number(l.y) || 0,
            width: Number(l.width) || 40,
            height: Number(l.height) || 50,
        };
    }).filter(Boolean);

    // Try cascade offsets
    for (let step = 0; step < 24; step++) {
        const cand = {
            x: Math.min(55, layout.x + step * 3),
            y: Math.min(45, layout.y + step * 3),
            width: layout.width,
            height: layout.height,
        };
        let hit = false;
        for (let i = 0; i < existing.length; i++) {
            if (overlaps(cand, existing[i])) { hit = true; break; }
        }
        if (!hit) {
            layout.x = cand.x;
            layout.y = cand.y;
            layout.z = (existing.length + 1);
            return layout;
        }
    }
    // Fallback: bottom-right-ish
    layout.x = Math.min(55, 5 + (existing.length % 6) * 4);
    layout.y = Math.min(45, 5 + Math.floor(existing.length / 6) * 4);
    layout.z = existing.length + 1;
    return layout;
}

function bindFrameChrome(el, id) {
    if (el.dataset.bound === "1") return;
    el.dataset.bound = "1";

    const iframe = el.querySelector("iframe");
    if (iframe) {
        iframe.addEventListener("load", () => {
            try {
                const doc = iframe.contentDocument;
                if (!doc) return;
                const style = doc.createElement("style");
                style.textContent = "::-webkit-scrollbar{display:none}html,body{scrollbar-width:none}";
                doc.head.appendChild(style);
            } catch {}
            try {
                const currentUrl = iframe.contentWindow.location.href;
                if (!frameNav[id]) {
                    frameNav[id] = { stack: [currentUrl], index: 0, navigating: false };
                } else {
                    const nav = frameNav[id];
                    if (nav.navigating) {
                        nav.navigating = false;
                    } else {
                        nav.stack = nav.stack.slice(0, nav.index + 1);
                        nav.stack.push(currentUrl);
                        nav.index = nav.stack.length - 1;
                    }
                }
                const nav = frameNav[id];
                const canBack = nav.index > 0;
                const canFwd = nav.index < nav.stack.length - 1;
                const backBtn = el.querySelector(".frame-back");
                const fwdBtn = el.querySelector(".frame-forward");
                if (backBtn) { backBtn.disabled = !canBack; backBtn.style.display = (!canBack && !canFwd) ? "none" : ""; }
                if (fwdBtn) { fwdBtn.disabled = !canFwd; fwdBtn.style.display = (!canBack && !canFwd) ? "none" : ""; }
            } catch {}
        });
    }

    const closeBtn = el.querySelector(".frame-close");
    if (closeBtn) {
        closeBtn.onclick = () => {
            // Unpin placement only — persistent widget stays in store
            delete placements[id];
            delete frames[id];
            delete frameNav[id];
            el.remove();
            updateWorkspaceVisibility();
            saveFrames();
            if (typeof refreshWidgetLibrary === "function") refreshWidgetLibrary();
        };
    }

    const backBtn = el.querySelector(".frame-back");
    if (backBtn) {
        backBtn.onclick = () => {
            const nav = frameNav[id];
            if (!nav || nav.index <= 0) return;
            const frameIframe = el.querySelector("iframe");
            if (!frameIframe) return;
            nav.index--;
            nav.navigating = true;
            frameIframe.contentWindow.history.back();
        };
    }

    const fwdBtn = el.querySelector(".frame-forward");
    if (fwdBtn) {
        fwdBtn.onclick = () => {
            const nav = frameNav[id];
            if (!nav || nav.index >= nav.stack.length - 1) return;
            const frameIframe = el.querySelector("iframe");
            if (!frameIframe) return;
            nav.index++;
            nav.navigating = true;
            frameIframe.contentWindow.history.forward();
        };
    }

    const openTabBtn = el.querySelector(".frame-open-tab");
    if (openTabBtn) {
        openTabBtn.onclick = () => {
            const frameIframe = el.querySelector("iframe");
            if (!frameIframe) return;
            try {
                window.open(frameIframe.contentWindow.location.href, "_blank");
            } catch {
                window.open(frameIframe.src, "_blank");
            }
        };
    }

    el.addEventListener("mousedown", () => {
        el.style.zIndex = ++frameZ;
    });

    // Drag via header (magnetic snap to peers + canvas)
    const header = el.querySelector(".frame-header");
    if (header) {
        header.addEventListener("mousedown", e => {
            if (e.target.tagName === "BUTTON") return;
            if (layoutLocked) return;
            e.preventDefault();
            el.style.zIndex = ++frameZ;
            el.classList.add("is-dragging");
            const startX = e.clientX, startY = e.clientY;
            const startLeft = el.offsetLeft, startTop = el.offsetTop;
            const elW = el.offsetWidth, elH = el.offsetHeight;
            const container = document.getElementById("workspace-frames");
            const targets = collectSnapTargets(container, el);
            const guideLayer = createSnapGuideLayer(container);
            const overlay = document.createElement("div");
            overlay.style.cssText = "position:fixed;inset:0;z-index:9999;cursor:grabbing;";
            document.body.appendChild(overlay);
            const onMove = ev => {
                let newLeft = startLeft + ev.clientX - startX;
                let newTop = startTop + ev.clientY - startY;
                const disableSnap = !!(ev.shiftKey);
                const snapped = computeSnap(
                    { left: newLeft, top: newTop, width: elW, height: elH },
                    targets,
                    { disabled: disableSnap, minW: elW, minH: elH }
                );
                el.style.left = snapped.left + "px";
                el.style.top = snapped.top + "px";
                guideLayer.show(snapped.guides);
            };
            const onUp = (ev) => {
                document.removeEventListener("mousemove", onMove);
                document.removeEventListener("mouseup", onUp);
                overlay.remove();
                el.classList.remove("is-dragging");
                // Final snap with slightly larger threshold unless Shift held
                if (!ev.shiftKey) {
                    const targets2 = collectSnapTargets(container, el);
                    const snapped = computeSnap(
                        { left: el.offsetLeft, top: el.offsetTop, width: el.offsetWidth, height: el.offsetHeight },
                        targets2,
                        { threshold: SNAP_THRESHOLD + 4 }
                    );
                    el.style.left = snapped.left + "px";
                    el.style.top = snapped.top + "px";
                }
                guideLayer.clear();
                syncFrameLayout(id, el);
            };
            document.addEventListener("mousemove", onMove);
            document.addEventListener("mouseup", onUp);
        });
    }

    // Resize handles with magnetic snap on the moving edge(s)
    el.querySelectorAll(".frame-resize").forEach(handle => {
        handle.addEventListener("mousedown", e => {
            if (layoutLocked) return;
            e.preventDefault();
            e.stopPropagation();
            el.style.zIndex = ++frameZ;
            el.classList.add("is-resizing");
            const startX = e.clientX, startY = e.clientY;
            const startW = el.offsetWidth, startH = el.offsetHeight;
            const startLeft = el.offsetLeft, startTop = el.offsetTop;
            const isR = handle.classList.contains("frame-resize-r") || handle.classList.contains("frame-resize-br") || handle.classList.contains("frame-resize-tr");
            const isL = handle.classList.contains("frame-resize-l") || handle.classList.contains("frame-resize-bl") || handle.classList.contains("frame-resize-tl");
            const isB = handle.classList.contains("frame-resize-b") || handle.classList.contains("frame-resize-br") || handle.classList.contains("frame-resize-bl");
            const isT = handle.classList.contains("frame-resize-t") || handle.classList.contains("frame-resize-tl") || handle.classList.contains("frame-resize-tr");
            const cursor = (handle.classList.contains("frame-resize-br") || handle.classList.contains("frame-resize-tl")) ? "nwse-resize" :
                (handle.classList.contains("frame-resize-bl") || handle.classList.contains("frame-resize-tr")) ? "nesw-resize" :
                (isR || isL) ? "ew-resize" : "ns-resize";
            const container = document.getElementById("workspace-frames");
            const targets = collectSnapTargets(container, el);
            const guideLayer = createSnapGuideLayer(container);
            const overlay = document.createElement("div");
            overlay.style.cssText = `position:fixed;inset:0;z-index:9999;cursor:${cursor};`;
            document.body.appendChild(overlay);
            const minW = el.classList.contains("placement-widget") ? 180 : 200;
            const minH = el.classList.contains("placement-widget") ? 120 : 100;
            const onMove = ev => {
                let left = startLeft, top = startTop, width = startW, height = startH;
                if (isR) width = Math.max(minW, startW + ev.clientX - startX);
                if (isL) {
                    const dx = ev.clientX - startX;
                    width = Math.max(minW, startW - dx);
                    left = startLeft + startW - width;
                }
                if (isB) height = Math.max(minH, startH + ev.clientY - startY);
                if (isT) {
                    const dy = ev.clientY - startY;
                    height = Math.max(minH, startH - dy);
                    top = startTop + startH - height;
                }
                const disableSnap = !!(ev.shiftKey);
                const snapped = computeSnap(
                    { left, top, width, height },
                    targets,
                    {
                        disabled: disableSnap,
                        minW,
                        minH,
                        resizeX: isL ? "l" : (isR ? "r" : null),
                        resizeY: isT ? "t" : (isB ? "b" : null),
                    }
                );
                el.style.left = snapped.left + "px";
                el.style.top = snapped.top + "px";
                el.style.width = snapped.width + "px";
                el.style.height = snapped.height + "px";
                guideLayer.show(snapped.guides);
            };
            const onUp = (ev) => {
                document.removeEventListener("mousemove", onMove);
                document.removeEventListener("mouseup", onUp);
                overlay.remove();
                el.classList.remove("is-resizing");
                if (!ev.shiftKey) {
                    const targets2 = collectSnapTargets(container, el);
                    const snapped = computeSnap(
                        { left: el.offsetLeft, top: el.offsetTop, width: el.offsetWidth, height: el.offsetHeight },
                        targets2,
                        {
                            threshold: SNAP_THRESHOLD + 4,
                            minW,
                            minH,
                            resizeX: isL ? "l" : (isR ? "r" : null),
                            resizeY: isT ? "t" : (isB ? "b" : null),
                        }
                    );
                    el.style.left = snapped.left + "px";
                    el.style.top = snapped.top + "px";
                    el.style.width = snapped.width + "px";
                    el.style.height = snapped.height + "px";
                }
                guideLayer.clear();
                syncFrameLayout(id, el);
            };
            document.addEventListener("mousemove", onMove);
            document.addEventListener("mouseup", onUp);
        });
    });
}

// Incremental workspace paint: reuse hosts so resize / set_layout / loadFrames
// do not destroy and reload every webview (felt like full re-render).
function renderWorkspace() {
    ensureWorkspaceUiEventBus();
    ensureWorkspaceLayoutResizeObserver();
    const container = document.getElementById("workspace-frames");
    const empty = document.getElementById("workspace-empty");
    const ids = Object.keys(placements);

    if (ids.length === 0) {
        empty.style.display = "flex";
        container.style.display = "none";
        container.innerHTML = "";
        return;
    }

    empty.style.display = "none";
    container.style.display = "";
    container.style.position = "relative";
    container.style.perspective = "1200px";
    container.className = "";

    const keep = new Set(ids);
    container.querySelectorAll(".frame-container").forEach(el => {
        if (!keep.has(el.dataset.id)) el.remove();
    });

    ids.forEach(id => {
        const p = placements[id];
        if (!p) return;
        // Widget-only canvas
        p.kind = "widget";
        p.source_slug = p.source_slug || p.slug || WA_SLUG;
        p.widget_id = p.widget_id || p.id || id;
        let el = container.querySelector(`.frame-container[data-id="${CSS.escape(id)}"]`);
        if (!el) {
            el = document.createElement("div");
            el.className = "frame-container placement-widget";
            el.dataset.id = id;
            el.dataset.kind = "widget";
            el.innerHTML =
                `<div class="frame-header">` +
                `<span class="frame-title"></span>` +
                `<span class="frame-slug"></span>` +
                `<button class="frame-header-btn frame-close" data-id="${esc(id)}" title="Unpin (keeps widget)">&times;</button>` +
                `</div>` +
                `<div class="placement-widget-body"></div>` +
                `<div class="frame-resize frame-resize-t"></div>` +
                `<div class="frame-resize frame-resize-tl"></div>` +
                `<div class="frame-resize frame-resize-tr"></div>` +
                `<div class="frame-resize frame-resize-l"></div>` +
                `<div class="frame-resize frame-resize-r"></div>` +
                `<div class="frame-resize frame-resize-b"></div>` +
                `<div class="frame-resize frame-resize-bl"></div>` +
                `<div class="frame-resize frame-resize-br"></div>`;
            container.appendChild(el);
            bindFrameChrome(el, id);
        }

        applyFrameLayoutStyle(el, p.layout);
        const titleEl = el.querySelector(".frame-title");
        if (titleEl) titleEl.textContent = p.title || p.widget_id || "";
        const slugEl = el.querySelector(".frame-slug");
        if (slugEl) slugEl.textContent = p.source_slug || "";
        mountWidgetPlacement(el, p);
    });
}

function cloneUiForWorkspacePlacement(ui) {
    if (!ui || typeof ui !== "object") return ui;
    try { return JSON.parse(JSON.stringify(ui)); } catch (e) { return ui; }
}

function mountWidgetPlacement(el, p) {
    const body = el.querySelector(".placement-widget-body");
    if (!body) return;
    ensureWorkspaceUiEventBus();
    const src = p.source_slug || WA_SLUG;
    const wid = p.widget_id || p.id;
    let ui = cloneUiForWorkspacePlacement(p.ui);
    if (!ui) {
        if (!body.dataset.empty) {
            body.dataset.empty = "1";
            body.innerHTML = `<div class="placement-widget-missing">Widget <code>${esc(src)}/${esc(wid)}</code> — no UI seed. Pin from Library or place_widget after save.</div>`;
        }
        // Async hydrate once
        if (!body.dataset.hydrating) {
            body.dataset.hydrating = "1";
            fetchWidgetUi(src, wid).then(fetched => {
                body.dataset.hydrating = "";
                if (fetched && placements[p.id || el.dataset.id]) {
                    placements[p.id || el.dataset.id].ui = fetched;
                    body.dataset.uiSig = "";
                    mountWidgetPlacement(el, placements[p.id || el.dataset.id]);
                }
            });
        }
        return;
    }
    const sig = JSON.stringify({id: ui.id || wid, slug: src, strip: ui.strip && ui.strip.label, t: ui.body && ui.body.type});
    if (body.dataset.uiSig === sig && body.querySelector(".chat-ui-card")) {
        // Still ensure runtime open once per mount
        if (!body.dataset.opened) {
            body.dataset.opened = "1";
            openAndPatchWidget(src, wid, body);
        }
        return;
    }
    body.dataset.uiSig = sig;
    body.dataset.empty = "";
    body.dataset.opened = "";
    let html = null;
    try {
        if (typeof renderChatUiCard === "function") html = renderChatUiCard(ui);
        else if (typeof tryRenderToolTreeCard === "function") html = tryRenderToolTreeCard(ui);
    } catch (e) {
        body.innerHTML = `<div class="placement-widget-missing">Render error: ${esc(String(e.message || e))}</div>`;
        return;
    }
    if (!html) {
        body.innerHTML = `<div class="placement-widget-missing">Cannot render widget UI</div>`;
        return;
    }
    body.innerHTML = html;
    const card = body.querySelector(".chat-ui-card") || body;
    if (card && card.classList) card.classList.add("chat-ui-card--workspace-placement");
    const cardBody = body.querySelector(".chat-ui-card-body");
    if (cardBody && cardBody.classList) cardBody.classList.add("chat-ui-card-body--workspace-placement");
    const cardId = (ui && ui.id) || wid;
    workspaceCardSlug[cardId] = src;
    if (workspaceCardRegistry && typeof workspaceCardRegistry.register === "function") {
        try { workspaceCardRegistry.register(card, cardId); } catch (e) {
            try { workspaceCardRegistry.register(card); } catch (e2) {}
        }
    }
    if (typeof chatUiHydrateLists === "function") chatUiHydrateLists(body);
    if (typeof chatUiHydrateTables === "function") chatUiHydrateTables(body);
    if (typeof chatUiHydrateCharts === "function") chatUiHydrateCharts(body);
    // Canvas is a sibling of #chat-messages — nest scrollers must forward leftover wheel.
    if (typeof chatUiBindWheelChain === "function") {
        chatUiBindWheelChain(body);
        const cardBody = body.querySelector(".chat-ui-card-body");
        if (cardBody) chatUiBindWheelChain(cardBody);
    }
    if (typeof reapplyUiPatches === "function" && workspaceCardRegistry) {
        try {
            reapplyUiPatches(workspaceCardRegistry, { bus: workspaceUiEventBus });
        } catch (e) {}
    }
    body.dataset.opened = "1";
    openAndPatchWidget(src, wid, body);
}

async function openAndPatchWidget(sourceSlug, widgetId, bodyEl) {
    const res = await openWidgetRuntime(sourceSlug, widgetId);
    if (!res) return;
    if (res.ui && bodyEl) {
        // Prefer live ui from open when seed was thin
        const pId = bodyEl.closest(".frame-container") && bodyEl.closest(".frame-container").dataset.id;
        if (pId && placements[pId] && res.ui) {
            placements[pId].ui = res.ui;
            if (res.ui.strip && res.ui.strip.label && placements[pId]) {
                placements[pId].title = placements[pId].title || res.ui.strip.label;
            }
        }
    }
    if (res.patch) applyWorkspaceWidgetPatch(res.patch);
    if (res.broken && workspaceCardRegistry) {
        const el = workspaceCardRegistry.get(widgetId);
        if (el && typeof workspaceCardRegistry.markBroken === "function") {
            workspaceCardRegistry.markBroken(el, res.broken_error || "runtime error");
        }
    }
}

function syncFrameLayout(id, el) {
    const container = document.getElementById("workspace-frames");
    const cw = container.offsetWidth, ch = container.offsetHeight;
    if (!cw || !ch) return;
    // Preserve CSS transform from prior set_layout / agent animation (drag only moves left/top).
    const prev = (placements[id] && placements[id].layout)
        || (frames[id] && frames[id].layout)
        || {};
    const liveTransform = (el.style && el.style.transform) || prev.transform || "";
    const layout = {
        x: parseFloat((el.offsetLeft / cw * 100).toFixed(2)),
        y: parseFloat((el.offsetTop / ch * 100).toFixed(2)),
        width: parseFloat((el.offsetWidth / cw * 100).toFixed(2)),
        height: parseFloat((el.offsetHeight / ch * 100).toFixed(2)),
        z: parseInt(el.style.zIndex) || prev.z || 1,
        unit: "%",
        transform: liveTransform,
    };
    if (placements[id]) placements[id].layout = layout;
    if (frames[id]) frames[id].layout = layout;
    // Critical: drag/resize write left/top/width/height in px. If we leave px on the
    // element, only residual % axes (e.g. width) track container resize → overlap.
    // Re-apply as % so geometry scales uniformly with the workspace.
    applyFrameLayoutStyle(el, layout);
    saveFrames();
}

/** Re-apply all placement % layouts (e.g. after workspace/container resize). */
function reapplyAllPlacementLayouts() {
    const container = document.getElementById("workspace-frames");
    if (!container) return;
    container.querySelectorAll(".frame-container").forEach(el => {
        const id = el.dataset.id;
        const p = id && placements[id];
        if (p && p.layout) applyFrameLayoutStyle(el, p.layout);
    });
}

let _wsLayoutRo = null;
let _wsLayoutRoTimer = null;
let _wsLayoutWinBound = false;
function ensureWorkspaceLayoutResizeObserver() {
    const container = document.getElementById("workspace-frames");
    if (!container) return;
    const onResize = () => {
        if (_wsLayoutRoTimer) clearTimeout(_wsLayoutRoTimer);
        _wsLayoutRoTimer = setTimeout(reapplyAllPlacementLayouts, 32);
    };
    // Always keep a window listener (chat panel / browser chrome).
    if (!_wsLayoutWinBound && typeof window !== "undefined") {
        window.addEventListener("resize", onResize);
        _wsLayoutWinBound = true;
    }
    if (typeof ResizeObserver === "undefined") return;
    if (_wsLayoutRo) return;
    _wsLayoutRo = new ResizeObserver(onResize);
    _wsLayoutRo.observe(container);
}

// --- Widget Library (cross-slug catalog) ---
let libraryItems = [];
let librarySearchTimer = null;
let libraryLoadSeq = 0;

function setLibraryCollapsed(collapsed) {
    const lib = document.getElementById("widget-library");
    const exp = document.getElementById("btn-library-expand");
    if (lib) lib.classList.toggle("collapsed", !!collapsed);
    if (exp) exp.classList.toggle("hidden", !collapsed);
    try { localStorage.setItem("ws_library_collapsed", collapsed ? "1" : "0"); } catch (_) {}
}

async function refreshWidgetLibrary() {
    const listEl = document.getElementById("widget-library-list");
    if (!listEl) return;
    const seq = ++libraryLoadSeq;
    const q = (document.getElementById("library-search") && document.getElementById("library-search").value || "").trim();
    let url = API + "/workspace-agent/widget-catalog";
    if (q) url += "?q=" + encodeURIComponent(q);
    try {
        const r = await fetch(url, { credentials: "same-origin" });
        if (!r.ok) throw new Error("HTTP " + r.status);
        const data = await r.json();
        if (seq !== libraryLoadSeq) return;
        libraryItems = (data && data.items) || [];
        renderWidgetLibrary();
    } catch (e) {
        if (seq !== libraryLoadSeq) return;
        listEl.innerHTML = '<p class="hint">Failed to load catalog: ' + esc(String(e.message || e)) + "</p>";
    }
}

function renderWidgetLibrary() {
    const listEl = document.getElementById("widget-library-list");
    if (!listEl) return;
    const items = libraryItems || [];
    if (!items.length) {
        listEl.innerHTML = '<p class="hint">No persistent widgets yet. Save one with persistent:true on any site.</p>';
        return;
    }
    const groups = {};
    const order = [];
    items.forEach(it => {
        const slug = it.source_slug || WA_SLUG;
        if (!groups[slug]) {
            groups[slug] = { name: it.site_name || slug, items: [] };
            order.push(slug);
        }
        groups[slug].items.push(it);
    });
    let html = "";
    order.forEach(slug => {
        const g = groups[slug];
        html += '<div class="library-group">';
        html += '<div class="library-group-title">' + esc(g.name) + ' <span style="opacity:.6">/' + esc(slug) + "</span></div>";
        g.items.forEach(it => {
            const label = (it.strip && (it.strip.label || it.strip.title)) || it.widget_id || it.id;
            const icon = it.strip && it.strip.icon ? it.strip.icon + " " : "";
            const placed = !!it.placed;
            html += '<div class="library-item" data-lib-slug="' + esc(slug) + '" data-lib-id="' + esc(it.widget_id || it.id) + '">';
            html += '<div class="library-item-info"><span class="library-item-label">' + icon + esc(String(label)) + "</span>";
            html += '<code class="library-item-id">' + esc(it.widget_id || it.id) + "</code></div>";
            html += '<button type="button" class="btn-small' + (placed ? " pinned" : "") + '" data-lib-pin="' + esc(slug) + '" data-lib-wid="' + esc(it.widget_id || it.id) + '">' + (placed ? "Pinned" : "Pin") + "</button>";
            html += "</div>";
        });
        html += "</div>";
    });
    listEl.innerHTML = html;
    listEl.querySelectorAll("[data-lib-pin]").forEach(btn => {
        btn.onclick = async () => {
            const slug = btn.dataset.libPin;
            const wid = btn.dataset.libWid;
            if (!slug || !wid) return;
            btn.disabled = true;
            try {
                await execPlaceWidget({ source_slug: slug, widget_id: wid });
            } finally {
                btn.disabled = false;
                refreshWidgetLibrary();
            }
        };
    });
}

function initWidgetLibrary() {
    const collapsed = (() => { try { return localStorage.getItem("ws_library_collapsed") === "1"; } catch (_) { return false; } })();
    setLibraryCollapsed(collapsed);
    const toggle = document.getElementById("btn-library-toggle");
    const expand = document.getElementById("btn-library-expand");
    const refresh = document.getElementById("btn-library-refresh");
    const search = document.getElementById("library-search");
    if (toggle) toggle.onclick = () => setLibraryCollapsed(true);
    if (expand) expand.onclick = () => { setLibraryCollapsed(false); refreshWidgetLibrary(); };
    if (refresh) refresh.onclick = () => refreshWidgetLibrary();
    if (search) {
        search.oninput = () => {
            clearTimeout(librarySearchTimer);
            librarySearchTimer = setTimeout(refreshWidgetLibrary, 250);
        };
    }
    refreshWidgetLibrary();
}

// Message rendering
// Per-conversation UI card registry (ui.id supersede / outdated)
let chatCardRegistry = (typeof createCardRegistry === "function") ? createCardRegistry() : null;
// Message-keyed DOM registry (incremental chat list; full render rebinds)
let chatList = (typeof createChatList === "function")
    ? createChatList({ containerId: "chat-messages" })
    : null;
let chatUiEventBus = (typeof createUiEventBus === "function")
    ? createUiEventBus({ registry: chatCardRegistry })
    : null;
if (chatUiEventBus && typeof document !== "undefined") {
    chatUiEventBus.bind(document);
}

// Running long tools (exec_*/MCP/bash): toolCallId → {startedAt, timeoutSec?} for live elapsed badge.
let execToolStartedAt = {};
let execRunningTimer = null;
/** Drop live elapsed map + interval (session end / idle / reconnect). */
function clearExecToolRunning(opts) {
    const stripBadges = !!(opts && opts.stripBadges);
    const ids = stripBadges ? Object.keys(execToolStartedAt || {}) : null;
    execToolStartedAt = {};
    if (execRunningTimer) {
        clearInterval(execRunningTimer);
        execRunningTimer = null;
    }
    // Orphaned running cells (no tool result after stop/restart): remove live duration badge.
    if (stripBadges && ids && ids.length) {
        for (let i = 0; i < ids.length; i++) {
            const id = ids[i];
            if (!id) continue;
            const el = document.querySelector(
                `.sa-tool-call[data-tool-call-id="${CSS.escape(String(id))}"] .tool-duration`
            );
            if (el && el.parentNode) el.parentNode.removeChild(el);
        }
    }
}

/** Footer thinking indicator without full rebuild (chat-list loading key). */
function updateThinkingIndicator() {
    const container = document.getElementById("chat-messages");
    if (!container) return;
    const label = window.LuanI18n ? LuanI18n.t("Thinking") : "Thinking";
    if (chatList) {
        if (thinking) {
            let existing = chatList.getLoading() || container.querySelector(".chat-loading");
            if (!existing) {
                existing = chatList.setLoading(true, () => {
                    const div = document.createElement("div");
                    div.className = "chat-msg chat-loading";
                    div.textContent = label;
                    const dots = document.createElement("span");
                    dots.className = "loading-dots";
                    div.appendChild(dots);
                    return div;
                });
                chatAutoScroll(container);
            } else {
                if (existing.firstChild && existing.firstChild.nodeType === 3) {
                    existing.firstChild.nodeValue = label;
                } else {
                    const dots = existing.querySelector(".loading-dots");
                    existing.textContent = label;
                    if (dots) existing.appendChild(dots);
                    else {
                        const d2 = document.createElement("span");
                        d2.className = "loading-dots";
                        existing.appendChild(d2);
                    }
                }
                chatList.register(chatList.partKey(null, "loading"), existing);
            }
        } else {
            chatList.setLoading(false);
        }
        return;
    }
    const existing = container.querySelector(".chat-loading");
    if (thinking) {
        if (!existing) {
            const div = document.createElement("div");
            div.className = "chat-msg chat-loading";
            div.textContent = label;
            const dots = document.createElement("span");
            dots.className = "loading-dots";
            div.appendChild(dots);
            container.appendChild(div);
            chatAutoScroll(container);
        } else if (existing.firstChild) {
            existing.firstChild.nodeValue = label;
        }
    } else if (existing) {
        existing.remove();
    }
}

function renderMessages() {
    const container = document.getElementById("chat-messages");
    if (!container) return;
    const wasNearBottom = chatIsNearBottom(container);

    // Fallback without chat-list: legacy full wipe + card stash.
    if (!chatList || typeof chatList.ensure !== "function" || typeof chatList.commitDesired !== "function") {
        _renderMessagesLegacyFull(container, wasNearBottom);
        return;
    }

    // P4: key-diff reconcile — keep keyed DOM (including live cards/webviews).
    const displayMessages = typeof orderChatMessagesForDisplay === "function"
        ? orderChatMessagesForDisplay(messages) : messages;
    chatList.bindMessageKeys(displayMessages);
    const toolResultMap = {};
    const toolDurationMap = {};
    displayMessages.forEach(msg => {
        if (msg.role === "tool" && msg.tool_call_id) {
            toolResultMap[msg.tool_call_id] = msg.content;
            if (msg.duration_ms != null) toolDurationMap[msg.tool_call_id] = msg.duration_ms;
        }
    });

    const desired = [];
    const keptCardIds = Object.create(null);

    function markHtml(el, html, attr) {
        attr = attr || "data-render-html";
        if (el.getAttribute(attr) === html) return false;
        el.innerHTML = html;
        el.setAttribute(attr, html);
        return true;
    }

    displayMessages.forEach((msg, i) => {
        if (msg.role === "usage") {
            const uk = chatList.msgKey(msg, i);
            const got = chatList.ensure(uk, () => {
                const div = document.createElement("div");
                div.className = "chat-msg chat-msg-usage";
                return div;
            });
            const usage = msg.usage || {};
            const fmt = (n) => typeof formatTokenCount === "function" ? formatTokenCount(n || 0) : String(n || 0);
            const p = usage.prompt_tokens || 0;
            const c = usage.completion_tokens || 0;
            const cached = usage.cached_tokens || usage.cache_read_input_tokens || 0;
            const cacheCreated = usage.cache_creation_tokens || usage.cache_creation_input_tokens || 0;
            const time = typeof formatChatMsgTime === "function" ? formatChatMsgTime(msg.created_at) : "";
            let text = time ? time + " " : "";
            if (msg.model) text += "· " + String(msg.model) + " ";
            text += "↑" + fmt(p) + " ↓" + fmt(c);
            if (cached) text += " ↻" + fmt(cached);
            if (cacheCreated) text += " ⊕" + fmt(cacheCreated);
            const ttft = Number(usage.ttft_s)
                || Number(usage.raw_stats && usage.raw_stats.ttft_s) || 0;
            if (ttft > 0) text += " · " + (window.LuanI18n ? LuanI18n.t("TTFT") : "TTFT") + " " + ttft.toFixed(1) + "s";
            const durationMs = Number(msg.duration_ms) || 0;
            if (durationMs > 0 && c > 0) {
                const tokPerSecond = c * 1000 / durationMs;
                const speed = tokPerSecond >= 1000 ? fmt(tokPerSecond) : tokPerSecond.toFixed(1);
                text += " · " + speed + " tok/s";
            }
            const copilotAiu = typeof chatMsgCopilotAiu === "function" ? chatMsgCopilotAiu(usage) : null;
            if (copilotAiu != null) {
                text += " · " + copilotAiu.toFixed(6) + " "
                    + (window.LuanI18n ? window.LuanI18n.t("AIU") : "AIU");
            } else if (typeof formatChatMsgCost === "function") {
                const costText = formatChatMsgCost(usage.cost);
                if (costText) text += " · " + costText;
            }
            got.el.textContent = "";
            const cacheParts = [];
            if (cached) cacheParts.push({text: " ↻" + fmt(cached), className: "chat-msg-cache-read"});
            if (cacheCreated) cacheParts.push({text: " ⊕" + fmt(cacheCreated), className: "chat-msg-cache-write"});
            if (cacheParts.length) {
                let cursor = 0;
                for (const part of cacheParts) {
                    const cacheAt = text.indexOf(part.text, cursor);
                    got.el.appendChild(document.createTextNode(text.slice(cursor, cacheAt)));
                    const cacheEl = document.createElement("span");
                    cacheEl.className = part.className;
                    cacheEl.textContent = part.text;
                    got.el.appendChild(cacheEl);
                    cursor = cacheAt + part.text.length;
                }
                got.el.appendChild(document.createTextNode(text.slice(cursor)));
            } else {
                got.el.textContent = text;
            }
            got.el.title = JSON.stringify(usage, null, 2);
            if (typeof appendChatMsgInfoButton === "function") appendChatMsgInfoButton(got.el, usage, msg.model, text);
            desired.push(uk);
        } else if (msg.role === "user") {
            const text = userMessagePlainText(msg.content);
            if (typeof msg.content === "string" && text.startsWith("[task_notification]")) {
                const body = text.slice("[task_notification]".length).trim();
                const entries = body.split("\n---\n");
                const base = chatList.msgKey(msg, i);
                entries.forEach((entry, ei) => {
                    const lines = entry.trim().split("\n");
                    const meta = lines[0] || "";
                    const slugMatch = meta.match(/slug=([^,\s]+)/);
                    const typeMatch = meta.match(/type=([^,\s]+)/);
                    const slug = slugMatch ? slugMatch[1] : "";
                    const ntype = typeMatch ? typeMatch[1] : "";
                    const result = lines.slice(1).join("\n").replace(/^Result:\s*/, "");
                    const statusIcon = ntype === "task_error" ? "❌" : ntype === "notify" ? "💬" : "✅";
                    const nk = base + "/task:" + ei;
                    const got = chatList.ensure(nk, () => {
                        const div = document.createElement("div");
                        div.className = "sa-tool-call has-result";
                        return div;
                    });
                    const sig = statusIcon + "\0" + slug + "\0" + ntype + "\0" + result;
                    if (got.isNew || got.el.getAttribute("data-task-sig") !== sig) {
                        got.el.className = "sa-tool-call has-result" + (ntype === "task_error" ? " has-error" : "");
                        got.el.innerHTML = `<span class="tool-icon">${statusIcon}</span><span class="tool-label">${esc(slug)}</span><span class="tool-args">${esc(ntype)}</span>`;
                        got.el.onclick = (e) => openToolPopup(slug + " — " + ntype, result, null, e);
                        got.el.setAttribute("data-task-sig", sig);
                    }
                    desired.push(nk);
                });
            } else {
                const uk = chatList.msgKey(msg, i);
                const got = chatList.ensure(uk, () => {
                    const div = document.createElement("div");
                    div.className = "chat-msg chat-user";
                    return div;
                });
                const rawSig = Array.isArray(msg.content)
                    ? JSON.stringify(msg.content)
                    : String(msg.content == null ? "" : msg.content);
                if (got.isNew || got.el.getAttribute("data-user-sig") !== rawSig) {
                    fillUserBubble(got.el, msg.content, msg.created_at);
                    got.el.setAttribute("data-user-sig", rawSig);
                } else if (typeof setChatMsgTime === "function") {
                    setChatMsgTime(got.el, msg.created_at, msg.usage, msg.model);
                }
                desired.push(uk);
            }
        } else if (msg.role === "assistant") {
            let reasoning = msg.reasoning || "";
            let rawContent = msg.content || "";
            const thinkMatch = rawContent.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
            if (thinkMatch) {
                reasoning = (reasoning ? reasoning + "\n" : "") + thinkMatch[1];
                rawContent = rawContent.slice(thinkMatch[0].length);
            }
            const mk = chatList.msgKey(msg, i);

            if (reasoning.trim()) {
                const rk = chatList.partKey(mk, "reasoning");
                const got = chatList.ensure(rk, () => {
                    const details = document.createElement("details");
                    details.className = "chat-msg chat-reasoning";
                    const summary = document.createElement("summary");
                    summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
                    details.appendChild(summary);
                    const pre = document.createElement("div");
                    pre.className = "reasoning-body";
                    details.appendChild(pre);
                    return details;
                });
                const details = got.el;
                const isStreaming = loading && i === messages.length - 1;
                if (got.isNew) {
                    let programmatic = true;
                    details.addEventListener("toggle", () => {
                        if (programmatic) return;
                        if (details.open) {
                            reasoningOpenSet.add(i);
                            details.setAttribute("data-user-open", "1");
                        } else {
                            reasoningOpenSet.delete(i);
                            details.removeAttribute("data-user-open");
                        }
                    });
                    setTimeout(() => { programmatic = false; }, 0);
                }
                // Collapse earlier auto-opened reasoning so only the live stream stays open.
                // (Turn-end collapse below is only a fallback; mid-turn messages would
                //  otherwise keep every streamed reasoning bubble open at once.)
                if (isStreaming) {
                    const c = document.getElementById("chat-messages");
                    if (c) {
                        c.querySelectorAll("details.chat-reasoning").forEach((d) => {
                            if (d !== details && d.getAttribute("data-user-open") !== "1") d.open = false;
                        });
                    }
                }
                details.open = !!(isStreaming || reasoningOpenSet.has(i) || details.getAttribute("data-user-open") === "1");
                const pre = details.querySelector(".reasoning-body") || details;
                if (pre.textContent !== reasoning) pre.textContent = reasoning;
                if (isStreaming) chatChildAutoScroll(document.getElementById("chat-messages"), pre);
                desired.push(rk);
            }

            const content = rawContent.replace(/<tool_call>[\s\S]*?<\/tool_call>/g, "").trim();
            if (content) {
                const html = renderMarkdown(content);
                const segs = (typeof splitAssistantHtml === "function") && splitAssistantHtml(html);
                if (segs) {
                    let proseN = 0;
                    segs.forEach(seg => {
                        if (seg.type === "card") {
                            let cid = null;
                            const m = /data-ui-id="([^"]*)"/.exec(seg.html || "");
                            if (m) cid = m[1];
                            const ck = chatList.partKey(mk, "card", cid || "x");
                            const got = chatList.ensure(ck, () => {
                                const wrap = document.createElement("div");
                                wrap.className = "chat-msg chat-assistant-card";
                                return wrap;
                            });
                            const liveCard = cid && got.el.querySelector
                                ? got.el.querySelector('.chat-ui-card[data-ui-id="' + CSS.escape(cid) + '"]')
                                : (got.el.querySelector && got.el.querySelector(".chat-ui-card"));
                            const sameSeed = got.el.getAttribute("data-card-seed-html") === (seg.html || "");
                            if (got.isNew || !liveCard || !sameSeed) {
                                got.el.className = "chat-msg chat-assistant-card";
                                got.el.innerHTML = seg.html || "";
                                got.el.setAttribute("data-card-seed-html", seg.html || "");
                                if (typeof chatUiHydrateWebviewFrames === "function") {
                                    chatUiHydrateWebviewFrames(got.el);
                                }
                            } else if (cid) {
                                keptCardIds[cid] = true;
                            }
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, content);
                            else got.el.dataset.raw = content;
                            if (cid) {
                                const c = got.el.querySelector(".chat-ui-card[data-ui-id]");
                                if (c && chatCardRegistry) chatCardRegistry.register(c, cid);
                            }
                            desired.push(ck);
                        } else {
                            const pk = chatList.partKey(mk, "prose", proseN);
                            const got = chatList.ensure(pk, () => {
                                const wrap = document.createElement("div");
                                wrap.className = "chat-msg chat-assistant markdown-body";
                                return wrap;
                            });
                            got.el.className = "chat-msg chat-assistant markdown-body";
                            markHtml(got.el, seg.html || "");
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, content);
                            else got.el.dataset.raw = content;
                            if (proseN === 0 && typeof setChatMsgTime === "function") {
                                setChatMsgTime(got.el, msg.created_at, msg.usage, msg.model);
                            }
                            desired.push(pk);
                            proseN += 1;
                        }
                    });
                } else {
                    const pk = chatList.partKey(mk, "prose", 0);
                    const got = chatList.ensure(pk, () => {
                        const div = document.createElement("div");
                        div.className = "chat-msg chat-assistant markdown-body";
                        return div;
                    });
                    got.el.className = "chat-msg chat-assistant markdown-body";
                    if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, content);
                    else got.el.dataset.raw = content;
                    markHtml(got.el, html);
                    if (typeof setChatMsgTime === "function") setChatMsgTime(got.el, msg.created_at, msg.usage, msg.model);
                    desired.push(pk);
                }
            }

            if (msg.tool_calls) {
                msg.tool_calls.forEach((tc, ti) => {
                    const tcId = tc.id;
                    if (tcId && String(tcId).indexOf("uiobs_") === 0) return;
                    const resultContent = tcId ? toolResultMap[tcId] : null;
                    const tcName = tc.function ? tc.function.name : (tc.name || "");
                    const timedRunning = (typeof isTimedRunningTool === "function")
                        ? isTimedRunningTool(tcName)
                        : (tcName === "exec_lua" || tcName === "exec_module"
                            || tcName === "call_mcp_tool" || tcName === "list_mcp_tools");
                    const hasResult = resultContent !== undefined && resultContent !== null;
                    if (!hasResult && tcId && execToolStartedAt[tcId]) {
                        tc._runningMeta = execToolStartedAt[tcId];
                    } else if (tcId && execToolStartedAt[tcId] && (hasResult || !loading)) {
                        delete execToolStartedAt[tcId];
                    }

                    const tcKey = tcId
                        ? chatList.partKey(null, "tc", tcId)
                        : ("tmp:tc:" + i + ":" + ti);

                    const treeCardHtml = (hasResult && typeof tryRenderToolTreeCard === "function")
                        ? tryRenderToolTreeCard(resultContent)
                        : null;
                    if (treeCardHtml) {
                        const got = chatList.ensure(tcKey, () => {
                            const wrap = document.createElement("div");
                            wrap.className = "chat-msg chat-assistant-card";
                            return wrap;
                        });
                        if (tcId) got.el.dataset.toolCallId = tcId;
                        const liveTree = got.el.querySelector && got.el.querySelector(".chat-ui-card");
                        if (got.isNew || !liveTree) {
                            got.el.className = "chat-msg chat-assistant-card";
                            got.el.innerHTML = treeCardHtml;
                            if (typeof chatUiHydrateWebviewFrames === "function") {
                                chatUiHydrateWebviewFrames(got.el);
                            }
                        } else {
                            const cid = liveTree.getAttribute("data-ui-id");
                            if (cid) keptCardIds[cid] = true;
                        }
                        if (hasResult) {
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, resultContent);
                            else got.el.dataset.raw = String(resultContent);
                        }
                        tc._el = got.el;
                        desired.push(tcKey);
                        return;
                    }

                    const got = chatList.ensure(tcKey, () => {
                        const div = document.createElement("div");
                        div.className = "sa-tool-call";
                        return div;
                    });
                    const div = got.el;
                    if (tcId) div.dataset.toolCallId = tcId;
                    const durationMs = tcId ? toolDurationMap[tcId] : null;
                    const sig = String(tcName) + "\0" + String(durationMs) + "\0"
                        + (hasResult ? String(resultContent) : "") + "\0"
                        + (timedRunning && !hasResult && loading ? "1" : "0");
                    if (got.isNew || div.getAttribute("data-tool-sig") !== sig) {
                        if (tcName === "dispatch_agent_task") {
                            let tcArgs = {};
                            try { tcArgs = JSON.parse((tc.function ? tc.function.arguments : tc.arguments) || "{}"); } catch (e) {}
                            div.className = "sa-tool-call dispatch-clickable";
                            div.onclick = (e) => openSlugChat(tcArgs.slug, e);
                        } else if (hasResult) {
                            let isError = false; let isWarning = false;
                            try { const p = JSON.parse(resultContent); if (p && p.error) isError = true; else if (p && p.warning) isWarning = true; } catch (e) {}
                            div.className = "sa-tool-call has-result" + (isError ? " has-error" : isWarning ? " has-warning" : "");
                            div.onclick = (e) => openToolPopup(tc.function ? tc.function.name : "", resultContent, tc.function ? tc.function.arguments : null, e);
                        } else if (timedRunning && loading) {
                            div.className = "sa-tool-call has-result";
                            div.onclick = (e) => openToolPopup(tcName, null, tc.function ? tc.function.arguments : null, e);
                        } else {
                            div.className = "sa-tool-call";
                            div.onclick = null;
                        }
                        let html;
                        if (typeof formatToolCall === "function") {
                            html = formatToolCall(tc, durationMs, hasResult ? resultContent : null);
                        } else {
                            html = formatAdminToolCall(tc);
                            if (durationMs != null && typeof formatToolDuration === "function") {
                                const d = formatToolDuration(durationMs);
                                if (d) html += `<span class="tool-duration" title="tool duration">${esc(d)}</span>`;
                            }
                        }
                        div.innerHTML = html;
                        div.setAttribute("data-tool-sig", sig);
                    }
                    tc._el = div;
                    desired.push(tcKey);
                });
            }
        }
    });

    if (queuedMessages && queuedMessages.length > 0) {
        queuedMessages.forEach((q, qi) => {
            const qk = "tmp:queued:" + String(q.slug || "") + ":" + qi;
            const got = chatList.ensure(qk, () => {
                const div = document.createElement("div");
                div.className = "sa-tool-call sa-queued";
                return div;
            });
            const sig = String(q.slug || "") + "\0" + String(q.summary || "");
            if (got.isNew || got.el.getAttribute("data-queued-sig") !== sig) {
                got.el.className = "sa-tool-call sa-queued";
                got.el.innerHTML = `<span class="tool-icon">⏳</span><span class="tool-label">${esc(q.slug || "")}</span><span class="tool-args">${esc(q.summary || "")}</span>`;
                got.el.setAttribute("data-queued-sig", sig);
            }
            desired.push(qk);
        });
    }

    if (thinking) {
        const lk = chatList.partKey(null, "loading");
        const label = window.LuanI18n ? LuanI18n.t("Thinking") : "Thinking";
        const got = chatList.ensure(lk, () => {
            const div = document.createElement("div");
            div.className = "chat-msg chat-loading";
            const dots = document.createElement("span");
            dots.className = "loading-dots";
            div.appendChild(dots);
            return div;
        });
        got.el.className = "chat-msg chat-loading";
        if (got.el.firstChild && got.el.firstChild.nodeType === 3) {
            got.el.firstChild.nodeValue = label;
        } else {
            const dots = got.el.querySelector(".loading-dots");
            got.el.textContent = label;
            if (dots) got.el.appendChild(dots);
            else {
                const d2 = document.createElement("span");
                d2.className = "loading-dots";
                got.el.appendChild(d2);
            }
        }
        desired.push(lk);
    }

    chatList.commitDesired(desired, {
        onRemove: function (el) {
            if (!el) return;
            const card = (el.classList && el.classList.contains("chat-ui-card"))
                ? el
                : (el.querySelector && el.querySelector(".chat-ui-card[data-ui-id]"));
            if (card && typeof chatUiParkCard === "function") {
                chatUiParkCard(el);
            }
        },
    });

    if (chatCardRegistry) chatCardRegistry.bindContainer(container);
    if (chatCardRegistry && typeof reapplyUiPatches === "function") {
        reapplyUiPatches(chatCardRegistry, { bus: chatUiEventBus, skipIds: keptCardIds });
    }
    chatAutoScroll(container, wasNearBottom ? { force: true } : undefined);
    ensureExecRunningTimer();
    updateAgentResumeBar();
}

/** Legacy wipe path used only when createChatList is unavailable. */
function _renderMessagesLegacyFull(container, wasNearBottom) {
    if (!container) container = document.getElementById("chat-messages");
    if (!container) return;
    if (wasNearBottom == null) wasNearBottom = chatIsNearBottom(container);
    const liveCardStash = (typeof detachLiveChatUiCards === "function")
        ? detachLiveChatUiCards(container)
        : null;
    container.innerHTML = "";
    if (chatCardRegistry) chatCardRegistry.reset();

    const displayMessages = typeof orderChatMessagesForDisplay === "function"
        ? orderChatMessagesForDisplay(messages) : messages;
    const toolResultMap = {};
    const toolDurationMap = {};
    displayMessages.forEach(msg => {
        if (msg.role === "tool" && msg.tool_call_id) {
            toolResultMap[msg.tool_call_id] = msg.content;
            if (msg.duration_ms != null) toolDurationMap[msg.tool_call_id] = msg.duration_ms;
        }
    });

    displayMessages.forEach((msg, i) => {
        if (msg.role === "usage") {
            const div = document.createElement("div");
            div.className = "chat-msg chat-msg-usage";
            const usage = msg.usage || {};
            const fmt = (n) => typeof formatTokenCount === "function" ? formatTokenCount(n || 0) : String(n || 0);
            const p = usage.prompt_tokens || 0;
            const c = usage.completion_tokens || 0;
            const cached = usage.cached_tokens || usage.cache_read_input_tokens || 0;
            const cacheCreated = usage.cache_creation_tokens || usage.cache_creation_input_tokens || 0;
            let text = typeof formatChatMsgTime === "function" ? formatChatMsgTime(msg.created_at) + " " : "";
            if (msg.model) text += "· " + String(msg.model) + " ";
            text += "↑" + fmt(p) + " ↓" + fmt(c);
            if (cached) text += " ↻" + fmt(cached);
            if (cacheCreated) text += " ⊕" + fmt(cacheCreated);
            const ttft = Number(usage.ttft_s)
                || Number(usage.raw_stats && usage.raw_stats.ttft_s) || 0;
            if (ttft > 0) text += " · " + (window.LuanI18n ? LuanI18n.t("TTFT") : "TTFT") + " " + ttft.toFixed(1) + "s";
            const durationMs = Number(msg.duration_ms) || 0;
            if (durationMs > 0 && c > 0) text += " · " + (c * 1000 / durationMs).toFixed(1) + " tok/s";
            div.textContent = "";
            const cacheParts = [];
            if (cached) cacheParts.push({text: " ↻" + fmt(cached), className: "chat-msg-cache-read"});
            if (cacheCreated) cacheParts.push({text: " ⊕" + fmt(cacheCreated), className: "chat-msg-cache-write"});
            if (cacheParts.length) {
                let cursor = 0;
                for (const part of cacheParts) {
                    const cacheAt = text.indexOf(part.text, cursor);
                    div.appendChild(document.createTextNode(text.slice(cursor, cacheAt)));
                    const cacheEl = document.createElement("span");
                    cacheEl.className = part.className;
                    cacheEl.textContent = part.text;
                    div.appendChild(cacheEl);
                    cursor = cacheAt + part.text.length;
                }
                div.appendChild(document.createTextNode(text.slice(cursor)));
            } else {
                div.textContent = text;
            }
            div.title = JSON.stringify(usage, null, 2);
            if (typeof appendChatMsgInfoButton === "function") appendChatMsgInfoButton(div, usage, msg.model, text);
            container.appendChild(div);
        } else if (msg.role === "user") {
            const text = userMessagePlainText(msg.content);
            if (typeof msg.content === "string" && text.startsWith("[task_notification]")) {
                const body = text.slice("[task_notification]".length).trim();
                const entries = body.split("\n---\n");
                entries.forEach(entry => {
                    const lines = entry.trim().split("\n");
                    const meta = lines[0] || "";
                    const slugMatch = meta.match(/slug=([^,\s]+)/);
                    const typeMatch = meta.match(/type=([^,\s]+)/);
                    const slug = slugMatch ? slugMatch[1] : "";
                    const ntype = typeMatch ? typeMatch[1] : "";
                    const result = lines.slice(1).join("\n").replace(/^Result:\s*/, "");
                    const statusIcon = ntype === "task_error" ? "❌" : ntype === "notify" ? "💬" : "✅";
                    const div = document.createElement("div");
                    div.className = "sa-tool-call has-result" + (ntype === "task_error" ? " has-error" : "");
                    div.innerHTML = `<span class="tool-icon">${statusIcon}</span><span class="tool-label">${esc(slug)}</span><span class="tool-args">${esc(ntype)}</span>`;
                    div.onclick = (e) => openToolPopup(slug + " — " + ntype, result, null, e);
                    container.appendChild(div);
                });
            } else {
                const div = document.createElement("div");
                fillUserBubble(div, msg.content, msg.created_at);
                container.appendChild(div);
            }
        } else if (msg.role === "assistant") {
            let reasoning = msg.reasoning || "";
            let rawContent = msg.content || "";
            const thinkMatch = rawContent.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
            if (thinkMatch) {
                reasoning = (reasoning ? reasoning + "\n" : "") + thinkMatch[1];
                rawContent = rawContent.slice(thinkMatch[0].length);
            }
            if (reasoning.trim()) {
                const details = document.createElement("details");
                details.className = "chat-msg chat-reasoning";
                const isStreaming = loading && i === messages.length - 1;
                if (isStreaming || reasoningOpenSet.has(i)) details.open = true;
                let programmatic = true;
                details.addEventListener("toggle", () => {
                    if (programmatic) return;
                    if (details.open) reasoningOpenSet.add(i);
                    else reasoningOpenSet.delete(i);
                });
                setTimeout(() => { programmatic = false; }, 0);
                const summary = document.createElement("summary");
                summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
                details.appendChild(summary);
                const pre = document.createElement("div");
                pre.className = "reasoning-body";
                pre.textContent = reasoning;
                details.appendChild(pre);
                container.appendChild(details);
            }
            const content = rawContent.replace(/<tool_call>[\s\S]*?<\/tool_call>/g, "").trim();
            if (content) {
                const html = renderMarkdown(content);
                const segs = (typeof splitAssistantHtml === "function") && splitAssistantHtml(html);
                if (segs) {
                    let proseN = 0;
                    segs.forEach(seg => {
                        const wrap = document.createElement("div");
                        if (seg.type === "card") {
                            wrap.className = "chat-msg chat-assistant-card";
                        } else {
                            wrap.className = "chat-msg chat-assistant markdown-body";
                        }
                        wrap.innerHTML = seg.html;
                        if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(wrap, content);
                        else wrap.dataset.raw = content;
                        if (seg.type !== "card" && proseN === 0 && typeof setChatMsgTime === "function") {
                            setChatMsgTime(wrap, msg.created_at, msg.usage, msg.model);
                        }
                        if (seg.type !== "card") proseN += 1;
                        container.appendChild(wrap);
                    });
                } else {
                    const div = document.createElement("div");
                    div.className = "chat-msg chat-assistant markdown-body";
                    div.innerHTML = html;
                    if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(div, content);
                    else div.dataset.raw = content;
                    if (typeof setChatMsgTime === "function") setChatMsgTime(div, msg.created_at, msg.usage, msg.model);
                    container.appendChild(div);
                }
            }
            if (msg.tool_calls) {
                msg.tool_calls.forEach(tc => {
                    const tcId = tc.id;
                    // Hide send-time pseudo get_widget_states inject (uiobs_*)
                    if (tcId && String(tcId).indexOf("uiobs_") === 0) return;
                    const div = document.createElement("div");
                    if (tcId) div.dataset.toolCallId = tcId;
                    const resultContent = tcId ? toolResultMap[tcId] : null;
                    const tcName = tc.function ? tc.function.name : (tc.name || "");
                    const timedRunning = (typeof isTimedRunningTool === "function")
                        ? isTimedRunningTool(tcName)
                        : (tcName === "exec_lua" || tcName === "exec_module"
                            || tcName === "call_mcp_tool" || tcName === "list_mcp_tools");
                    const hasResult = resultContent !== undefined && resultContent !== null;
                    if (!hasResult && tcId && execToolStartedAt[tcId]) {
                        tc._runningMeta = execToolStartedAt[tcId];
                    } else if (tcId && execToolStartedAt[tcId] && (hasResult || !loading)) {
                        delete execToolStartedAt[tcId];
                    }
                    // Interactive tree ui (e.g. restore_widget) → inline card, not tool popup.
                    const treeCardHtml = (hasResult && typeof tryRenderToolTreeCard === "function")
                        ? tryRenderToolTreeCard(resultContent)
                        : null;
                    if (treeCardHtml) {
                        const wrap = document.createElement("div");
                        wrap.className = "chat-msg chat-assistant-card";
                        if (tcId) wrap.dataset.toolCallId = tcId;
                        wrap.innerHTML = treeCardHtml;
                        if (hasResult) {
                            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(wrap, resultContent);
                            else wrap.dataset.raw = String(resultContent);
                        }
                        container.appendChild(wrap);
                        return;
                    }
                    if (tcName === "dispatch_agent_task") {
                        let tcArgs = {};
                        try { tcArgs = JSON.parse((tc.function ? tc.function.arguments : tc.arguments) || "{}"); } catch {}
                        div.className = "sa-tool-call dispatch-clickable";
                        div.onclick = (e) => openSlugChat(tcArgs.slug, e);
                    } else if (hasResult) {
                        let isError = false; let isWarning = false;
                        try { const p = JSON.parse(resultContent); if (p && p.error) isError = true; else if (p && p.warning) isWarning = true; } catch {}
                        div.className = "sa-tool-call has-result" + (isError ? " has-error" : isWarning ? " has-warning" : "");
                        div.onclick = (e) => openToolPopup(tc.function ? tc.function.name : "", resultContent, tc.function ? tc.function.arguments : null, e);
                    } else if (timedRunning && loading) {
                        // Running long tool: clickable to inspect call arguments.
                        div.className = "sa-tool-call has-result";
                        div.onclick = (e) => openToolPopup(tcName, null, tc.function ? tc.function.arguments : null, e);
                    } else {
                        div.className = "sa-tool-call";
                    }
                    const durationMs = tcId ? toolDurationMap[tcId] : null;
                    let html;
                    if (typeof formatToolCall === "function") {
                        html = formatToolCall(tc, durationMs, hasResult ? resultContent : null);
                    } else {
                        html = formatAdminToolCall(tc);
                        if (durationMs != null && typeof formatToolDuration === "function") {
                            const d = formatToolDuration(durationMs);
                            if (d) html += `<span class="tool-duration" title="tool duration">${esc(d)}</span>`;
                        }
                    }
                    div.innerHTML = html;
                    container.appendChild(div);
                });
            }
        }
    });

    if (queuedMessages && queuedMessages.length > 0) {
        queuedMessages.forEach(q => {
            const div = document.createElement("div");
            div.className = "sa-tool-call sa-queued";
            div.innerHTML = `<span class="tool-icon">⏳</span><span class="tool-label">${esc(q.slug || "")}</span><span class="tool-args">${esc(q.summary || "")}</span>`;
            container.appendChild(div);
        });
    }

    if (thinking) {
        const div = document.createElement("div");
        div.className = "chat-msg chat-loading";
        div.textContent = window.LuanI18n ? LuanI18n.t("Thinking") : "Thinking";
        const dots = document.createElement("span");
        dots.className = "loading-dots";
        div.appendChild(dots);
        container.appendChild(div);
    }

    let reattachedIds = null;
    if (liveCardStash && typeof reattachLiveChatUiCards === "function") {
        reattachedIds = reattachLiveChatUiCards(container, liveCardStash);
    }
    if (chatCardRegistry) chatCardRegistry.bindContainer(container);
    if (chatCardRegistry && typeof reapplyUiPatches === "function") {
        reapplyUiPatches(chatCardRegistry, { bus: chatUiEventBus, skipIds: reattachedIds });
    }
    // Force when pre-render was near bottom: full wipe resets scrollTop and would
    // clear sticky via the scroll listener without an explicit force pin.
    chatAutoScroll(container, wasNearBottom ? { force: true } : undefined);
    ensureExecRunningTimer();
    updateAgentResumeBar();
}

function ensureExecRunningTimer() {
    // Safety net: never keep ticking after the turn is idle (missed clear / reconnect race).
    if (!loading && Object.keys(execToolStartedAt || {}).length) {
        clearExecToolRunning({ stripBadges: true });
        return;
    }
    // Tick live elapsed (/ budget when present) for running long-tool cells.
    const runningIds = Object.keys(execToolStartedAt || {});
    if (runningIds.length > 0) {
        if (!execRunningTimer) {
            execRunningTimer = setInterval(() => {
                // Drop map if session ended while timer was already scheduled.
                if (!loading) {
                    clearExecToolRunning({ stripBadges: true });
                    return;
                }
                const ids = Object.keys(execToolStartedAt || {});
                if (!ids.length) {
                    clearInterval(execRunningTimer);
                    execRunningTimer = null;
                    return;
                }
                ids.forEach(id => {
                    const meta = execToolStartedAt[id];
                    if (!meta) return;
                    const el = document.querySelector(
                        `.sa-tool-call[data-tool-call-id="${CSS.escape(id)}"] .tool-duration`
                    );
                    if (!el) return;
                    const elapsed = Math.max(0, Date.now() - meta.startedAt);
                    const text = (typeof formatExecRunningDuration === "function")
                        ? formatExecRunningDuration(elapsed, meta.timeoutSec)
                        : (Math.round(elapsed / 1000) + "s"
                            + (meta.timeoutSec != null && Number(meta.timeoutSec) > 0
                                ? (" / " + meta.timeoutSec + "s") : ""));
                    el.textContent = text;
                });
            }, 250);
        }
    } else if (execRunningTimer) {
        clearInterval(execRunningTimer);
        execRunningTimer = null;
    }
}

if (typeof setupChatContextMenu === "function") {
    setupChatContextMenu("chat-messages", {
        isBusy: () => !!loading,
        onInterruptToolCall: async (toolCallId) => {
            if (!toolCallId || loading) return;
            if (typeof interruptToolCallResult !== "function") return;
            const next = interruptToolCallResult(messages, toolCallId);
            if (next === messages) return;
            messages = next;
            renderMessages();
            try {
                await postJSON(WA_CHAT, withChatThread({ save: true, messages: messages }));
            } catch (e) {
                console.warn("save after interrupt tool result failed", e);
            }
        },
    });
}

function formatAdminToolCall(tc) {
    const name = tc.function ? tc.function.name : (tc.name || "");
    let args = {};
    try { args = JSON.parse((tc.function ? tc.function.arguments : tc.arguments) || "{}"); } catch {}
    const icons = {list_sites:"📋",create_site:"➕",delete_site:"🗑️",read_site_manifest:"📄",dispatch_agent_task:"🚀",get_task_status:"📊",get_agent_messages:"💬",list_providers:"🔌",open_page:"🔗",close_page:"✖",reload_page:"🔄",set_layout:"📐",cancel_task:"⏹"};
    const icon = icons[name] || "🔧";
    let detail = "";
    if (args.slug) detail = args.slug;
    if (args.name) detail = args.name;
    if (args.prompt) detail += (detail ? " — " : "") + (args.prompt.length > 60 ? args.prompt.substring(0, 60) + "…" : args.prompt);
    if (args.path) detail += (detail ? " " : "") + args.path;
    return `<span class="tool-icon">${icon}</span><span class="tool-label">${esc(name)}</span>${detail ? `<span class="tool-args">${esc(detail)}</span>` : ""}`;
}

function formatDetail(title, content, argsStr) {
    if (title === "bash" && typeof formatToolResultFull === "function") {
        return formatToolResultFull(content, title, argsStr);
    }
    let parsed = null;
    if (content != null && content !== "") {
        try { parsed = JSON.parse(content); } catch {}
    }
    let args = null;
    if (argsStr) { try { args = JSON.parse(argsStr); } catch {} }
    // Running exec_* / MCP: no result yet — still show call arguments.
    if (!parsed && (title === "exec_lua" || title === "exec_module" || title === "call_mcp_tool" || title === "list_mcp_tools") && args) {
        if (typeof formatToolResult === "function") {
            return formatToolResult(null, title, argsStr);
        }
        if (title === "exec_lua" && args.script) {
            return `<h3>Lua</h3><span class="tool-meta">⏳ running</span><details open><summary>Script</summary><pre>${esc(args.script)}</pre></details>`;
        }
        if (title === "exec_module") {
            const callArgs = args.args !== undefined ? args.args : args.params;
            return `<h3>Exec</h3><span class="tool-meta">⏳ running</span><div>${esc(args.module_name || "")}.${esc(args.method_name || "")}()</div>`
                + (callArgs !== undefined ? `<details open><summary>Args</summary><pre>${esc(JSON.stringify(callArgs, null, 2))}</pre></details>` : "");
        }
        if (title === "call_mcp_tool") {
            let detail = `<h3>MCP</h3><span class="tool-meta">⏳ running</span><div>${esc(args.server || "")}::${esc(args.tool_name || "")}</div>`;
            if (args.arguments && Object.keys(args.arguments).length > 0) {
                detail += `<details open><summary>Arguments</summary><pre>${esc(JSON.stringify(args.arguments, null, 2))}</pre></details>`;
            }
            return detail;
        }
        if (title === "list_mcp_tools") {
            return `<h3>MCP list</h3><span class="tool-meta">⏳ running</span><div>Server: ${esc(args.server || "")}</div>`;
        }
    }
    if (!parsed) return `<h3>${esc(title)}</h3><div class="markdown-body">${renderMarkdown(content || "")}</div>`;

    if (parsed.error === "Files inside .trash are read-only." && typeof formatToolResult === "function") {
        return formatToolResult(content, title, argsStr);
    }

    // edit_file: shared source-file diff + highlight (result.diff preferred).
    if (title === "edit_file" && typeof formatToolResult === "function") {
        return formatToolResult(content, "edit_file", argsStr);
    }

    if (title === "recognize_image" && typeof formatToolResult === "function") {
        return formatToolResult(content, title, argsStr);
    }

    // widget: shared formatter adds an inline "Open widget" button on durable
    // save/get/restore results (wired by openToolPopup below).
    if (title === "widget" && typeof formatToolResult === "function") {
        return formatToolResult(content, "widget", argsStr);
    }

    if (parsed.error && title !== "exec_js" && title !== "exec_lua" && title !== "edit_file") return `<h3>${esc(title)}</h3><div class="detail-error">❌ ${esc(parsed.error)}</div>`;

    if (title === "list_providers" && parsed.providers) {
        const rows = parsed.providers.map(p =>
            `<tr><td>${esc(p.name)}${p.name === parsed.current ? ' <span class="detail-badge">active</span>' : ''}</td><td>${esc(p.type || "")}</td><td>${esc(p.model || "")}</td></tr>`
        ).join("");
        return `<h3>Providers</h3><table class="detail-table"><tr><th>Name</th><th>Type</th><th>Model</th></tr>${rows}</table>`;
    }

    if (title === "get_task_status") {
        const tasks = parsed.tasks || [parsed];
        const statusIcon = s => s === "completed" ? "✅" : s === "running" ? "⏳" : s === "error" ? "❌" : s === "cancelled" ? "⏹" : "•";
        const rows = tasks.map(t =>
            `<tr><td>${statusIcon(t.status)} ${esc(t.status || "")}</td><td>${esc(t.slug || "")}</td><td>${esc(t.id || "")}</td>${t.result ? `<td>${esc(t.result.substring(0, 100))}</td>` : "<td></td>"}</tr>`
        ).join("");
        return `<h3>Tasks</h3><table class="detail-table"><tr><th>Status</th><th>Slug</th><th>ID</th><th>Result</th></tr>${rows}</table>`;
    }

    if (title === "dispatch_agent_task" && parsed.ok) {
        return `<h3>Task Dispatched</h3><div class="detail-ok">✓ <strong>${esc(parsed.slug || "")}</strong> — ${esc(parsed.task_id || "")}</div>`;
    }

    if (title === "list_sites" && Array.isArray(parsed)) {
        if (!parsed.length) return `<h3>Sites</h3><div class="detail-empty">No sites</div>`;
        const rows = parsed.map(s => `<tr><td>${esc(s.slug || "")}</td><td>${esc(s.name || "")}</td><td>${esc(s.manifest ? s.manifest.split("\n")[0] : "")}</td></tr>`).join("");
        return `<h3>Sites</h3><table class="detail-table"><tr><th>Slug</th><th>Name</th><th>Manifest</th></tr>${rows}</table>`;
    }

    if (title === "create_site" && parsed.ok) {
        return `<h3>Site Created</h3><div class="detail-ok">✓ <strong>${esc(parsed.slug || "")}</strong> — ${esc(parsed.name || "")}</div>`;
    }

    if (title === "delete_site" && parsed.ok) {
        return `<h3>Site Deleted</h3><div class="detail-ok">✓ ${esc(parsed.slug || "")}${parsed.files_removed ? " (files removed)" : ""}</div>`;
    }

    if (title === "cancel_task" && parsed.ok) {
        return `<h3>Task Cancelled</h3><div class="detail-ok">✓ ${esc(parsed.task_id || "")}</div>`;
    }

    if (title === "read_site_manifest") {
        if (parsed && parsed.content) {
            return `<h3>${esc(parsed.path || "Manifest")}</h3><pre>${esc(parsed.content)}</pre>`;
        }
        const lines = content.split("\n");
        let header = "Manifest";
        let body = content;
        if (lines[0] && lines[0].startsWith("---")) {
            const m = lines[0].match(/^--- (.+?) \|/);
            if (m) header = m[1];
            body = lines.slice(1).join("\n");
        }
        return `<h3>${esc(header)}</h3><pre>${esc(body)}</pre>`;
    }

    if (title === "get_console_logs" && Array.isArray(parsed)) {
        if (!parsed.length) return `<h3>Console</h3><div class="detail-empty">No logs</div>`;
        const rows = parsed.map(l => {
            const lvl = (l.level || l.type || "log").toLowerCase();
            const cls = lvl === "error" ? "color:#c00" : lvl === "warn" ? "color:#a60" : "";
            return `<div style="${cls}">[${esc(lvl)}] ${esc(l.message || l.msg || l.text || JSON.stringify(l))}</div>`;
        }).join("");
        return `<h3>Console</h3><div style="font-family:monospace;font-size:12px;line-height:1.6">${rows}</div>`;
    }

    if (title === "exec_js") {
        let codeBlock = "";
        if (args && args.code) {
            codeBlock = `<details open><summary>Code</summary><pre>${esc(args.code)}</pre></details>`;
        }
        let resultBlock = "";
        if (parsed.error) {
            resultBlock = `<div class="detail-error">❌ ${esc(parsed.error)}</div>`;
        } else if (parsed.result !== undefined) {
            resultBlock = `<details open><summary>Result</summary><pre>${esc(String(parsed.result))}</pre></details>`;
        } else {
            const display = typeof parsed === "string" ? parsed : JSON.stringify(parsed, null, 2);
            resultBlock = `<details open><summary>Result</summary><pre>${esc(display)}</pre></details>`;
        }
        return `<h3>JS</h3>${codeBlock}${resultBlock}`;
    }

    if (title === "exec_lua") {
        let codeBlock = "";
        if (args && args.script) {
            codeBlock = `<details open><summary>Script</summary><pre>${esc(args.script)}</pre></details>`;
        }
        let resultBlock = "";
        if (parsed.error) {
            resultBlock = `<div class="detail-error">❌ ${esc(parsed.error)}</div>`;
        } else if (parsed.result !== undefined) {
            resultBlock = `<details open><summary>Result</summary><pre>${esc(String(parsed.result))}</pre></details>`;
        } else {
            const display = typeof parsed === "string" ? parsed : JSON.stringify(parsed, null, 2);
            resultBlock = `<details open><summary>Result</summary><pre>${esc(display)}</pre></details>`;
        }
        return `<h3>Lua</h3>${codeBlock}${resultBlock}`;
    }

    if (title === "get_workspace" && parsed.frames) {
        const frames = Array.isArray(parsed.frames) ? parsed.frames : Object.values(parsed.frames);
        if (!frames.length) return `<h3>Workspace</h3><div class="detail-empty">No frames open</div>`;
        const rows = frames.map(f => `<tr><td>${esc(f.slug || "")}</td><td>${esc(f.path || "")}</td><td>${esc(f.title || "")}</td><td>${f.layout ? f.layout.width + "×" + f.layout.height : ""}</td></tr>`).join("");
        return `<h3>Workspace</h3><table class="detail-table"><tr><th>Slug</th><th>Path</th><th>Title</th><th>Size</th></tr>${rows}</table>`;
    }

    if (title === "open_page" && parsed && parsed.ok) {
        let info = `<div class="detail-ok">✓ Opened</div>`;
        if (args) {
            const rows = [];
            if (args.slug) rows.push(`<tr><td>Slug</td><td>${esc(args.slug)}</td></tr>`);
            if (args.path) rows.push(`<tr><td>Path</td><td>${esc(args.path)}</td></tr>`);
            if (args.title) rows.push(`<tr><td>Title</td><td>${esc(args.title)}</td></tr>`);
            if (parsed.id) rows.push(`<tr><td>ID</td><td>${esc(parsed.id)}</td></tr>`);
            if (parsed.url) rows.push(`<tr><td>URL</td><td>${esc(parsed.url)}</td></tr>`);
            if (rows.length) info += `<table class="detail-table">${rows.join("")}</table>`;
        }
        return `<h3>Open Page</h3>${info}`;
    }

    if (title === "close_page" && parsed && parsed.ok) {
        const id = args && args.id ? args.id : "";
        return `<h3>Close Page</h3><div class="detail-ok">✓ Closed ${esc(id)}</div>`;
    }

    if (title === "set_layout" && parsed && parsed.ok) {
        let info = `<div class="detail-ok">✓ Layout updated</div>`;
        if (args && args.frames && Array.isArray(args.frames)) {
            const rows = args.frames.map(f =>
                `<tr><td>${esc(f.id || "")}</td><td>${f.x ?? ""},${f.y ?? ""}</td><td>${f.width ?? ""}×${f.height ?? ""}${f.unit || "%"}</td></tr>`
            ).join("");
            info += `<table class="detail-table"><tr><th>ID</th><th>Position</th><th>Size</th></tr>${rows}</table>`;
        }
        if (parsed.warnings) info += `<div class="detail-error">${esc(parsed.warnings.join(", "))}</div>`;
        return `<h3>Set Layout</h3>${info}`;
    }

    if (parsed && parsed.ok) {
        let detail = "";
        if (parsed.view) detail = parsed.view;
        if (parsed.reloaded) detail = parsed.reloaded.join(", ");
        return `<h3>${esc(title)}</h3><div class="detail-ok">✓${detail ? " " + esc(detail) : ""}</div>`;
    }

    return `<h3>${esc(title)}</h3><pre>${esc(JSON.stringify(parsed, null, 2))}</pre>`;
}


let toolPopupZ = 2000;
const toolPopups = {};
function formatAgentToolPopup(title, content, argsStr) {
    if (typeof formatToolResultFull === "function") {
        return formatToolResultFull(content, title, argsStr);
    }
    return formatDetail(title, content, argsStr);
}

function openToolPopup(title, content, argsStr, event) {
    const hydrateToolPopup = popup => {
        if (title === "recognize_image" && typeof hydrateRecognizeImagePreview === "function") {
            const body = popup.querySelector(".tool-popup-body");
            hydrateRecognizeImagePreview(body, chatMediaUrl, (src, alt) => openChatImagePreview([src], 0, alt));
        }
    };
    if (toolPopups[title]) {
        const existing = toolPopups[title];
        existing.querySelector(".tool-popup-body").innerHTML = formatAgentToolPopup(title, content, argsStr);
        hydrateToolPopup(existing);
        wirePopupWidgetOpen(existing, title);
        existing.style.zIndex = ++toolPopupZ;
        return;
    }

    const popup = document.createElement("div");
    popup.className = "tool-popup";
    const x = Math.min(event.clientX, window.innerWidth - 420);
    const y = Math.min(event.clientY, window.innerHeight - 320);
    popup.style.left = Math.max(0, x) + "px";
    popup.style.top = Math.max(0, y) + "px";
    popup.style.zIndex = ++toolPopupZ;

    popup.innerHTML = `<div class="tool-popup-header">
        <span class="popup-slug">${esc(title)}</span>
        <button class="popup-close">&times;</button>
    </div><div class="tool-popup-body">${formatAgentToolPopup(title, content, argsStr)}</div>`;

    document.body.appendChild(popup);
    toolPopups[title] = popup;
    hydrateToolPopup(popup);
    wirePopupWidgetOpen(popup, title);

    const header = popup.querySelector(".tool-popup-header");
    const closeBtn = popup.querySelector(".popup-close");

    let dragX, dragY, startLeft, startTop;
    header.addEventListener("mousedown", e => {
        if (e.target.closest("button, a")) return;
        dragX = e.clientX; dragY = e.clientY;
        startLeft = popup.offsetLeft; startTop = popup.offsetTop;
        popup.style.zIndex = ++toolPopupZ;
        const overlay = document.createElement("div");
        overlay.style.cssText = "position:fixed;inset:0;z-index:9999;cursor:grab;";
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

    closeBtn.onclick = () => { popup.remove(); delete toolPopups[title]; };

    setTimeout(() => {
        const onClickOutside = (e) => {
            if (!popup.contains(e.target)) {
                popup.remove();
                delete toolPopups[title];
                document.removeEventListener("mousedown", onClickOutside);
            }
        };
        document.addEventListener("mousedown", onClickOutside);
    }, 0);
}

// "Open widget" button injected by formatToolResult (widget save/get/restore):
// pin the widget onto the workspace canvas instead of only showing its id.
function wirePopupWidgetOpen(popup, title) {
    const btn = popup && popup.querySelector(".tool-widget-open");
    if (!btn) return;
    btn.onclick = () => {
        const slug = btn.dataset.widgetSlug;
        const id = btn.dataset.widgetId;
        if (!slug || !id) return;
        const label = btn.dataset.widgetLabel || id;
        popup.remove();
        delete toolPopups[title];
        execPlaceWidget({ widget_id: id, source_slug: slug, title: label }).then((res) => {
            let err = null;
            try { const p = JSON.parse(res); if (p && p.error) err = p.error; } catch (_) {}
            if (err) {
                const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
                showToast(tr("Open widget failed: ") + err, true);
            }
        });
    };
}

function scrollMessages() {
    chatAutoScroll(document.getElementById("chat-messages"), { force: true });
}

function updateUsage(usage) {
    const providerName = document.getElementById("provider-select").value;
    updateUsageDisplay("usage", usage, chatProviders || [], providerName);
}

function agentMessageHasAiText(m) {
    if (!m || m.role !== "assistant") return false;
    const c = m.content;
    if (typeof c === "string") return c.trim().length > 0;
    if (Array.isArray(c)) {
        for (let i = 0; i < c.length; i++) {
            const p = c[i];
            if (typeof p === "string" && p.trim()) return true;
            if (p && typeof p === "object" && p.type === "text" && String(p.text || "").trim()) return true;
        }
    }
    return false;
}

/** Server max-iterations stop note. Do not match normal replies that merely discuss it. */
function isMaxIterationsWarnMessage(m) {
    if (!m || m.role !== "assistant") return false;
    const c = typeof m.content === "string" ? m.content.trim() : "";
    return /^\[Warning\]\s+Reached max iterations \(\d+\)\.\s+Click Resume to continue\.?$/.test(c);
}

function stripTrailingMaxIterationsWarnLocal(list) {
    if (!Array.isArray(list)) return false;
    let changed = false;
    while (list.length > 0 && isMaxIterationsWarnMessage(list[list.length - 1])) {
        list.pop();
        changed = true;
    }
    return changed;
}

function latestAgentToolBatchIncomplete() {
    if (!Array.isArray(messages)) return false;
    let assistantIndex = -1;
    let expected = null;
    for (let i = messages.length - 1; i >= 0; i--) {
        const m = messages[i];
        if (!m || m.role === "notification" || m.role === "usage") continue;
        if (m.role === "assistant" && Array.isArray(m.tool_calls) && m.tool_calls.length) {
            assistantIndex = i;
            expected = new Set(m.tool_calls.filter(tc => tc && tc.id).map(tc => String(tc.id)));
            break;
        }
        if (m.role !== "tool") break;
    }
    if (assistantIndex < 0 || !expected || expected.size === 0) return false;
    for (let i = assistantIndex + 1; i < messages.length; i++) {
        const m = messages[i];
        if (!m || m.role === "notification" || m.role === "usage") continue;
        if (m.role !== "tool") break;
        if (m.tool_call_id) expected.delete(String(m.tool_call_id));
    }
    return expected.size > 0;
}

function shouldShowAgentResume() {
    if (loading) return false;
    if (!Array.isArray(messages) || !messages.length) return false;
    for (let i = messages.length - 1; i >= 0; i--) {
        const m = messages[i];
        if (!m) continue;
        if (m.role === "notification" || m.role === "usage") continue;
        if (m.role === "tool") return true;
        if (m.role === "assistant") {
            if (isMaxIterationsWarnMessage(m)) return true;
            // tool_calls present means tools were invoked but no result followed — resume.
            if (m.tool_calls && m.tool_calls.length) return true;
            if (agentMessageHasAiText(m)) return false;
            return false;
        }
        return false;
    }
    return false;
}

function updateAgentResumeBar() {
    const bar = document.getElementById("chat-resume-bar");
    const btn = document.getElementById("btn-chat-resume");
    if (!bar) return;
    const show = shouldShowAgentResume();
    bar.classList.toggle("hidden", !show);
    if (btn) btn.disabled = !!loading || !show;
    const tr = window.LuanI18n ? LuanI18n.t : null;
    const hint = bar.querySelector(".chat-resume-hint");
    if (hint && tr) {
        const last = Array.isArray(messages) && messages.length
            ? messages[messages.length - 1]
            : null;
        if (isMaxIterationsWarnMessage(last)) {
            hint.textContent = tr("Reached max iterations. Resume to continue from the last tool result.");
        } else {
            hint.textContent = tr("Conversation stopped mid-turn (e.g. after a tool result). Resume to continue.");
        }
    }
    if (btn && tr) {
        btn.innerHTML = "▶ " + tr("Resume");
    }
}

// Re-dispatch durable history through the agent loop (no new user message).
async function resumeAgent() {
    if (loading || !shouldShowAgentResume()) return;
    // Local UX: drop max-iter bubble immediately (server also strips DB).
    if (stripTrailingMaxIterationsWarnLocal(messages)) {
        renderMessages();
    }
    loading = true;
    thinking = true;
    updateSendButton();
    renderMessages();
    chatAutoScroll(document.getElementById("chat-messages"), { force: true });

    const provider = document.getElementById("provider-select").value || undefined;
    const model = getModel();
    try {
        const resp = await fetch(API + WA_CHAT, {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify(withChatThread({
                resume: true,
                provider,
                model,
                client_tools: ["open_page", "place_widget", "close_page", "close_placement", "reload_page", "set_layout", "lock_layout", "unlock_layout", "exec_js", "get_console_logs"],
            })),
        });
        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            const httpMsg = err.error || resp.statusText || "Resume failed";
            const msg = (typeof formatChatNetworkError === "function")
                ? formatChatNetworkError(httpMsg, httpMsg)
                : httpMsg;
            messages.push({role: "assistant", content: `[Error] ${msg}`});
            loading = false; thinking = false;
            clearExecToolRunning();
            updateSendButton(); renderMessages();
        } else {
            const ack = await resp.json().catch(() => null);
            if (ack && ack.session_id) sessionId = ack.session_id;
        }
    } catch (e) {
        const msg = (typeof formatChatNetworkError === "function")
            ? formatChatNetworkError(e, "Resume failed")
            : ((e && e.message) || "Resume failed");
        messages.push({role: "assistant", content: `[Error] ${msg}`});
        loading = false; thinking = false;
        clearExecToolRunning();
        updateSendButton(); renderMessages();
    }
}

function updateSendButton() {
    updateSendButtonBase("btn-send", loading);
    updateAgentResumeBar();
}

const agentRetryCountdown = createRetryCountdown();

// Multimodal attach (aligned with site agent _admin compose)
// Each image: { mime, data (raw base64), preview (data URL) }
let chatPendingImages = [];
const CHAT_MAX_IMAGES = 4;
const CHAT_MAX_IMAGE_BYTES = 4.5 * 1024 * 1024;
const CHAT_MAX_SOURCE_BYTES = 20 * 1024 * 1024;
const CHAT_MIN_IMAGE_DIM = 8;
const CHAT_COMPRESS_MAX_EDGE = 1600;
const CHAT_COMPRESS_QUALITY_START = 0.86;
const CHAT_COMPRESS_QUALITY_MIN = 0.5;
// Each document: { mime, data (raw base64), name, size }
let chatPendingDocs = [];
const CHAT_MAX_DOCS = 2;
const CHAT_MAX_DOC_BYTES = 11 * 1024 * 1024;
const CHAT_DOC_MIMES = {
    "application/pdf": true,
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": true,
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": true,
};
// Extension fallback: some browsers (Safari, older systems) report an empty or
// generic file.type (e.g. application/octet-stream) for PDF/docx/xlsx.
const CHAT_DOC_EXT = {
    ".pdf": "application/pdf",
    ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
};
const CHAT_ATTACH_ACCEPT = "image/png,image/jpeg,image/webp,image/gif,"
    + "application/pdf,.pdf,"
    + "application/vnd.openxmlformats-officedocument.wordprocessingml.document,.docx,"
    + "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,.xlsx";

// Resolve a document's mime from file.type, falling back to the file extension.
function docMimeFromFile(file) {
    if (!file) return "";
    if (file.type && CHAT_DOC_MIMES[file.type]) return file.type;
    const m = /\.([a-z0-9]+)$/i.exec(file.name || "");
    if (m) {
        const ext = "." + m[1].toLowerCase();
        if (CHAT_DOC_EXT[ext]) return CHAT_DOC_EXT[ext];
    }
    return "";
}

function showToast(msg, kind) {
    const text = (window.LuanI18n ? LuanI18n.t(String(msg || "")) : String(msg || ""));
    // Legacy callers pass `true` for errors.
    if (kind === true) kind = "error";
    if (kind !== "error" && kind !== "success") kind = undefined;
    if (!kind && /(fail|error|denied|invalid|失败|错误)/i.test(text)) kind = "error";
    // Render inside the top-most open dialog so its backdrop cannot cover it.
    const dialogs = Array.from(document.querySelectorAll("dialog[open]"));
    const host = dialogs.length ? dialogs[dialogs.length - 1] : document.body;
    let stack = host.querySelector(":scope > .agent-toast-stack");
    if (!stack) {
        stack = document.createElement("div");
        stack.className = "agent-toast-stack";
        stack.style.cssText = "position:fixed;top:16px;left:50%;transform:translateX(-50%);"
            + "display:flex;flex-direction:column;align-items:center;gap:8px;z-index:2147483647;pointer-events:none;";
        host.appendChild(stack);
    }
    const bg = kind === "error" ? "#c0392b" : kind === "success" ? "#2e7d32" : "#333";
    const t = document.createElement("div");
    t.setAttribute("role", kind === "error" ? "alert" : "status");
    t.textContent = text;
    t.style.cssText = "background:" + bg + ";color:#fff;padding:8px 16px;border-radius:6px;font-size:13px;"
        + "max-width:min(480px,90vw);box-shadow:0 4px 12px rgba(0,0,0,.25);pointer-events:auto;word-break:break-word;";
    stack.appendChild(t);
    setTimeout(() => {
        t.remove();
        if (!stack.children.length) stack.remove();
    }, kind === "error" ? 6000 : 2500);
}

function base64BinaryLength(b64) {
    if (!b64) return 0;
    const clean = String(b64).replace(/\s+/g, "");
    const pad = clean.endsWith("==") ? 2 : clean.endsWith("=") ? 1 : 0;
    return Math.max(0, Math.floor(clean.length * 3 / 4) - pad);
}

function isWithinImageByteLimit(b64) {
    return base64BinaryLength(b64) <= CHAT_MAX_IMAGE_BYTES;
}

function canvasToDataUrl(canvas, mime, quality) {
    try {
        if (mime === "image/jpeg" || mime === "image/webp") return canvas.toDataURL(mime, quality);
        return canvas.toDataURL(mime);
    } catch (_) {
        return "";
    }
}

function chooseOutputMime(srcMime) {
    const m = (srcMime || "").toLowerCase();
    if (m === "image/jpeg" || m === "image/jpg") return "image/jpeg";
    if (m === "image/webp") return "image/webp";
    return "image/png";
}

function compressImageDataUrl(dataUrl, srcMime, width, height) {
    return new Promise((resolve, reject) => {
        const img = new Image();
        img.onload = () => {
            const srcW = width || img.naturalWidth || 0;
            const srcH = height || img.naturalHeight || 0;
            if (srcW < CHAT_MIN_IMAGE_DIM || srcH < CHAT_MIN_IMAGE_DIM) {
                reject(new Error("image too small (min " + CHAT_MIN_IMAGE_DIM + "×" + CHAT_MIN_IMAGE_DIM + " px)"));
                return;
            }

            const srcMatch = String(dataUrl || "").match(/^data:([^;]+);base64,(.+)$/);
            const srcB64 = srcMatch ? srcMatch[2] : "";
            const srcOk = srcB64 && isWithinImageByteLimit(srcB64);
            if ((srcMime || "").toLowerCase() === "image/gif") {
                if (!srcOk) {
                    reject(new Error("image too large (max ~4.5MB)"));
                    return;
                }
                resolve({ mime: "image/gif", data: srcB64, preview: dataUrl, width: srcW, height: srcH });
                return;
            }
            if (srcOk && Math.max(srcW, srcH) <= CHAT_COMPRESS_MAX_EDGE) {
                let mime = (srcMime || "image/png").toLowerCase();
                if (mime === "image/jpg") mime = "image/jpeg";
                resolve({ mime, data: srcB64, preview: dataUrl, width: srcW, height: srcH });
                return;
            }

            const scale = Math.min(1, CHAT_COMPRESS_MAX_EDGE / Math.max(srcW, srcH));
            const outW = Math.max(1, Math.round(srcW * scale));
            const outH = Math.max(1, Math.round(srcH * scale));
            let work = document.createElement("canvas");
            work.width = outW;
            work.height = outH;
            const wctx = work.getContext("2d", { alpha: true });
            if (!wctx) {
                reject(new Error("image compress failed"));
                return;
            }
            wctx.drawImage(img, 0, 0, outW, outH);

            let mime = chooseOutputMime(srcMime);
            let quality = CHAT_COMPRESS_QUALITY_START;
            let encoded = canvasToDataUrl(work, mime, quality);
            if ((!encoded || !encoded.startsWith("data:")) && mime === "image/webp") {
                mime = "image/jpeg";
                encoded = canvasToDataUrl(work, mime, quality);
            }
            let m = encoded.match(/^data:([^;]+);base64,(.+)$/);

            while (m && m[2] && !isWithinImageByteLimit(m[2]) && (mime === "image/jpeg" || mime === "image/webp") && quality > CHAT_COMPRESS_QUALITY_MIN) {
                quality = Math.max(CHAT_COMPRESS_QUALITY_MIN, Math.round((quality - 0.08) * 100) / 100);
                encoded = canvasToDataUrl(work, mime, quality);
                m = encoded.match(/^data:([^;]+);base64,(.+)$/);
                if (quality <= CHAT_COMPRESS_QUALITY_MIN) break;
            }

            while (m && m[2] && !isWithinImageByteLimit(m[2]) && work.width > CHAT_MIN_IMAGE_DIM && work.height > CHAT_MIN_IMAGE_DIM) {
                const nextW = Math.max(CHAT_MIN_IMAGE_DIM, Math.round(work.width * 0.85));
                const nextH = Math.max(CHAT_MIN_IMAGE_DIM, Math.round(work.height * 0.85));
                if (nextW === work.width && nextH === work.height) break;
                const next = document.createElement("canvas");
                next.width = nextW;
                next.height = nextH;
                const nctx = next.getContext("2d", { alpha: true });
                if (!nctx) {
                    reject(new Error("image compress failed"));
                    return;
                }
                nctx.drawImage(work, 0, 0, nextW, nextH);
                work = next;
                encoded = canvasToDataUrl(work, mime, quality);
                m = encoded.match(/^data:([^;]+);base64,(.+)$/);

                if (m && m[2] && !isWithinImageByteLimit(m[2]) && (mime === "image/jpeg" || mime === "image/webp") && quality > CHAT_COMPRESS_QUALITY_MIN) {
                    quality = Math.max(CHAT_COMPRESS_QUALITY_MIN, Math.round((quality - 0.05) * 100) / 100);
                    encoded = canvasToDataUrl(work, mime, quality);
                    m = encoded.match(/^data:([^;]+);base64,(.+)$/);
                }
            }

            if (!m || !m[2]) {
                reject(new Error("image compress failed"));
                return;
            }
            if (!isWithinImageByteLimit(m[2])) {
                reject(new Error("image too large after compression"));
                return;
            }
            resolve({ mime, data: m[2], preview: encoded, width: work.width, height: work.height });
        };
        img.onerror = () => reject(new Error("invalid image data"));
        img.src = dataUrl;
    });
}

function updateChatPreviewImage(dlg) {
    if (!dlg) return;
    const img = dlg.querySelector(".chat-image-preview-img");
    if (!img) return;
    const list = Array.isArray(dlg.__previewSources) ? dlg.__previewSources : [];
    if (!list.length) return;
    let idx = Number(dlg.__previewIndex);
    if (Number.isNaN(idx)) idx = 0;
    idx = Math.max(0, Math.min(list.length - 1, idx));
    dlg.__previewIndex = idx;
    img.src = list[idx];
    img.alt = dlg.__previewAlt || "preview";
}

function openChatImagePreview(sources, startIndex, alt) {
    const list = Array.isArray(sources) ? sources.slice() : (sources ? [sources] : []);
    if (!list.length) return;
    let idx = Number(startIndex);
    if (Number.isNaN(idx)) idx = 0;
    idx = Math.max(0, Math.min(list.length - 1, idx));
    if (!list[idx]) {
        idx = list.findIndex(Boolean);
        if (idx < 0) return;
    }

    let dlg = document.getElementById("chat-image-preview-dialog");
    if (!dlg) {
        dlg = document.createElement("dialog");
        dlg.id = "chat-image-preview-dialog";
        dlg.className = "chat-image-preview-dialog";
        dlg.innerHTML = `
            <div class="chat-image-preview-wrap">
                <img class="chat-image-preview-img" alt="">
                <button type="button" class="chat-image-preview-close" title="Close">&times;</button>
            </div>
        `;
        dlg.addEventListener("click", (e) => {
            if (e.target === dlg) dlg.close();
        });
        dlg.addEventListener("keydown", (e) => {
            if (!dlg.__previewSources || !dlg.__previewSources.length) return;
            if (e.key !== "ArrowRight" && e.key !== "ArrowLeft") return;
            e.preventDefault();
            const dir = e.key === "ArrowRight" ? 1 : -1;
            const srcs = dlg.__previewSources;
            let i = Number(dlg.__previewIndex) || 0;
            for (let n = 0; n < srcs.length; n++) {
                i = (i + dir + srcs.length) % srcs.length;
                if (srcs[i]) {
                    dlg.__previewIndex = i;
                    updateChatPreviewImage(dlg);
                    return;
                }
            }
        });
        const closeBtn = dlg.querySelector(".chat-image-preview-close");
        if (closeBtn) closeBtn.addEventListener("click", () => dlg.close());
        document.body.appendChild(dlg);
    }

    dlg.__previewSources = list;
    dlg.__previewIndex = idx;
    dlg.__previewAlt = alt || "preview";
    updateChatPreviewImage(dlg);
    if (!dlg.open) dlg.showModal();
}

/** Media file URL for the workspace-agent chat (media/ is never public). */
function chatMediaPath(path) {
    let value = String(path || "").replace(/\\/g, "/");
    const marker = "/media/";
    const markerIndex = value.indexOf(marker);
    if (markerIndex >= 0) value = value.slice(markerIndex + 1);
    return value.replace(/^\/+/, "");
}

function chatMediaUrl(path) {
    return API + "/sites/" + WA_SLUG + "/files/" + chatMediaPath(path).split("/").map(encodeURIComponent).join("/") + "?raw=1";
}

function fillUserBubble(div, c, createdAt) {
    div.className = "chat-msg chat-user";
    div.textContent = "";
    if (Array.isArray(c)) {
        const imgs = c.filter(p => p && p.type === "image" && (p.data || p.path));
        const docs = c.filter(p => p && p.type === "document" && (p.data || p.path));
        const texts = c.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
        if (imgs.length) {
            const row = document.createElement("div");
            row.className = "chat-user-images";
            const gallery = imgs.map(p => p.path ? chatMediaUrl(p.path) : "data:" + (p.mime || "image/png") + ";base64," + p.data);
            imgs.forEach((p, idx) => {
                const img = document.createElement("img");
                img.src = gallery[idx];
                img.alt = "attached";
                img.className = "chat-click-preview";
                img.addEventListener("click", () => openChatImagePreview(gallery, idx, "attached"));
                row.appendChild(img);
            });
            div.appendChild(row);
        }
        if (docs.length) {
            const row = document.createElement("div");
            row.className = "chat-user-docs";
            docs.forEach((p) => {
                const chip = document.createElement("span");
                chip.className = "chat-doc-chip";
                const icon = document.createElement("span");
                icon.className = "chat-doc-icon";
                icon.textContent = "📄";
                const name = document.createElement("span");
                name.className = "chat-doc-name";
                name.textContent = String(p.path || "").split("/").pop() || "document";
                chip.appendChild(icon);
                chip.appendChild(name);
                row.appendChild(chip);
            });
            div.appendChild(row);
        }
        if (texts) {
            const t = document.createElement("div");
            t.textContent = texts;
            div.appendChild(t);
        }
        div.dataset.raw = texts || ("[" + imgs.length + " image(s)" + (docs.length ? ", " + docs.length + " document(s)" : "") + "]");
    } else {
        div.textContent = c == null ? "" : String(c);
        div.dataset.raw = c == null ? "" : String(c);
    }
    if (typeof setChatMsgTime === "function") setChatMsgTime(div, createdAt);
}

function userMessagePlainText(content) {
    if (typeof content === "string") return content;
    if (Array.isArray(content)) {
        return content.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
    }
    return content == null ? "" : String(content);
}

function userContentPreview(content, maxLen) {
    maxLen = maxLen || 80;
    let s = "";
    if (typeof content === "string") {
        s = content;
    } else if (Array.isArray(content)) {
        const texts = content.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
        const nImg = content.filter(p => p && p.type === "image").length;
        const nDoc = content.filter(p => p && p.type === "document").length;
        s = texts;
        const tags = [];
        if (nImg > 0) tags.push("[" + nImg + " image" + (nImg > 1 ? "s" : "") + "]");
        if (nDoc > 0) tags.push("[" + nDoc + " document" + (nDoc > 1 ? "s" : "") + "]");
        if (tags.length) s = s ? (s + " " + tags.join(" ")) : tags.join(" ");
    } else if (content != null) {
        s = String(content);
    }
    s = s.replace(/\s+/g, " ").trim();
    if (s.length > maxLen) return s.slice(0, maxLen) + "…";
    return s || "(empty)";
}


function renderChatAttachmentPreviews() {
    const el = document.getElementById("chat-image-previews");
    if (!el) return;
    if (!chatPendingImages.length && !chatPendingDocs.length) {
        el.innerHTML = "";
        el.classList.add("hidden");
        return;
    }
    el.classList.remove("hidden");
    const gallery = chatPendingImages.map((img) => img.preview || "");
    el.innerHTML = chatPendingImages.map((img, i) =>
        `<div class="chat-image-chip"><img src="${img.preview}" alt="" data-preview-idx="${i}"><button type="button" data-img-idx="${i}" title="Remove">&times;</button></div>`
    ).join("")
    + chatPendingDocs.map((doc, i) =>
        `<div class="chat-doc-chip" title="${esc(doc.name || "document")}"><span class="chat-doc-icon">&#128196;</span><span class="chat-doc-name">${esc(doc.name || "document")}</span><button type="button" data-doc-idx="${i}" title="Remove">&times;</button></div>`
    ).join("");
    el.querySelectorAll("img[data-preview-idx]").forEach((im) => {
        const idx = Number(im.dataset.previewIdx);
        im.addEventListener("click", () => openChatImagePreview(gallery, Number.isNaN(idx) ? 0 : idx, "pending image"));
    });
    el.querySelectorAll("button[data-img-idx]").forEach((btn) => {
        btn.addEventListener("click", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const idx = Number(btn.dataset.imgIdx);
            if (!Number.isNaN(idx)) {
                chatPendingImages.splice(idx, 1);
                renderChatAttachmentPreviews();
            }
        });
    });
    el.querySelectorAll("button[data-doc-idx]").forEach((btn) => {
        btn.addEventListener("click", (e) => {
            e.preventDefault();
            e.stopPropagation();
            const idx = Number(btn.dataset.docIdx);
            if (!Number.isNaN(idx)) {
                chatPendingDocs.splice(idx, 1);
                renderChatAttachmentPreviews();
            }
        });
    });
}

// Back-compat alias used by older call sites.
function renderChatImagePreviews() {
    renderChatAttachmentPreviews();
}

function clearChatPendingImages() {
    chatPendingImages = [];
    renderChatAttachmentPreviews();
}

function clearChatPendingDocs() {
    chatPendingDocs = [];
    renderChatAttachmentPreviews();
}

function restoreUserContentToComposer(content) {
    const input = document.getElementById("chat-input");
    if (typeof content === "string") {
        if (input) input.value = content;
        clearChatPendingImages();
        clearChatPendingDocs();
        return;
    }
    if (!Array.isArray(content)) {
        if (input) input.value = content == null ? "" : String(content);
        clearChatPendingImages();
        clearChatPendingDocs();
        return;
    }
    const texts = content.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
    if (input) input.value = texts;
    const imgs = content.filter(p => p && p.type === "image" && (p.data || p.path)).slice(0, CHAT_MAX_IMAGES);
    const docs = content.filter(p => p && p.type === "document" && (p.data || p.path)).slice(0, CHAT_MAX_DOCS);
    if (!imgs.length && !docs.length) {
        chatPendingImages = [];
        chatPendingDocs = [];
        renderChatAttachmentPreviews();
        return;
    }
    // path references are fetched back from the media endpoint as data URLs.
    Promise.all(imgs.map(async (p) => {
        const mime = (p.mime || "image/png").toLowerCase() === "image/jpg" ? "image/jpeg" : (p.mime || "image/png");
        if (p.path) {
            try {
                const resp = await fetch(chatMediaUrl(p.path));
                if (!resp.ok) return null;
                const blob = await resp.blob();
                const preview = await new Promise((resolve, reject) => {
                    const fr = new FileReader();
                    fr.onload = () => resolve(String(fr.result || ""));
                    fr.onerror = () => reject(new Error("read failed"));
                    fr.readAsDataURL(blob);
                });
                const m = preview.match(/^data:([^;]+);base64,(.+)$/);
                if (!m) return null;
                return { mime: m[1].toLowerCase(), data: m[2], preview };
            } catch (e) {
                return null;
            }
        }
        return { mime, data: p.data, preview: "data:" + mime + ";base64," + p.data };
    })).then(list => {
        chatPendingImages = list.filter(Boolean);
        renderChatAttachmentPreviews();
    });
    if (docs.length) {
        Promise.all(docs.map(async (p) => {
            const mime = (p.mime || "application/pdf").toLowerCase();
            const name = String(p.path || "").split("/").pop() || "document";
            if (p.path) {
                try {
                    const resp = await fetch(chatMediaUrl(p.path));
                    if (!resp.ok) return null;
                    const blob = await resp.blob();
                    const dataUrl = await new Promise((resolve, reject) => {
                        const fr = new FileReader();
                        fr.onload = () => resolve(String(fr.result || ""));
                        fr.onerror = () => reject(new Error("read failed"));
                        fr.readAsDataURL(blob);
                    });
                    const m = dataUrl.match(/^data:([^;]+);base64,(.+)$/);
                    if (!m) return null;
                    return { mime: m[1].toLowerCase(), data: m[2], name, size: 0 };
                } catch (e) {
                    return null;
                }
            }
            return { mime, data: p.data, name, size: 0 };
        })).then(list => {
            chatPendingDocs = list.filter(Boolean);
            renderChatAttachmentPreviews();
        });
    }
}

function fileToChatDoc(file) {
    return new Promise((resolve, reject) => {
        const mime = docMimeFromFile(file);
        if (!mime) {
            reject(new Error("unsupported document (pdf/docx/xlsx only)"));
            return;
        }
        if (file.size > CHAT_MAX_DOC_BYTES) {
            reject(new Error("document too large (max ~11MB)"));
            return;
        }
        const reader = new FileReader();
        reader.onload = () => {
            const dataUrl = String(reader.result || "");
            const m = dataUrl.match(/^data:([^;]+);base64,(.+)$/);
            if (!m) { reject(new Error("read failed")); return; }
            resolve({ mime: mime, data: m[2], name: file.name || "document", size: file.size });
        };
        reader.onerror = () => reject(new Error("read failed"));
        reader.readAsDataURL(file);
    });
}

async function addChatDocumentsFromFiles(fileList) {
    const files = Array.from(fileList || []).filter(f => !!docMimeFromFile(f));
    for (const f of files) {
        if (chatPendingDocs.length >= CHAT_MAX_DOCS) {
            showToast("Max " + CHAT_MAX_DOCS + " documents per message", true);
            break;
        }
        try {
            const doc = await fileToChatDoc(f);
            chatPendingDocs.push(doc);
        } catch (e) {
            showToast(e.message || "Could not attach document", true);
        }
    }
    renderChatAttachmentPreviews();
}

/** Route picked files to image vs document attachment queues. */
async function addChatAttachmentFiles(fileList) {
    const files = Array.from(fileList || []);
    const imgs = files.filter(f => f && f.type && f.type.startsWith("image/"));
    const docs = files.filter(f => !!docMimeFromFile(f));
    if (imgs.length) await addChatImagesFromFiles(imgs);
    if (docs.length) await addChatDocumentsFromFiles(docs);
    renderChatAttachmentPreviews();
}

function fileToChatImage(file) {
    return new Promise((resolve, reject) => {
        if (!file || !file.type || !file.type.startsWith("image/")) {
            reject(new Error("not an image"));
            return;
        }
        if (file.size > CHAT_MAX_SOURCE_BYTES) {
            reject(new Error("image too large (max source ~20MB)"));
            return;
        }
        const reader = new FileReader();
        reader.onload = () => {
            const dataUrl = String(reader.result || "");
            const m = dataUrl.match(/^data:([^;]+);base64,(.+)$/);
            if (!m) { reject(new Error("read failed")); return; }
            let mime = m[1].toLowerCase();
            if (mime === "image/jpg") mime = "image/jpeg";
            compressImageDataUrl(dataUrl, mime)
                .then(resolve)
                .catch((err) => reject(err instanceof Error ? err : new Error("image compress failed")));
        };
        reader.onerror = () => reject(new Error("read failed"));
        reader.readAsDataURL(file);
    });
}

async function addChatImagesFromFiles(fileList) {
    const files = Array.from(fileList || []).filter(f => f && f.type && f.type.startsWith("image/"));
    for (const f of files) {
        if (chatPendingImages.length >= CHAT_MAX_IMAGES) {
            showToast("Max " + CHAT_MAX_IMAGES + " images per message", true);
            break;
        }
        try {
            const img = await fileToChatImage(f);
            chatPendingImages.push(img);
        } catch (e) {
            showToast(e.message || "Could not attach image", true);
        }
    }
    renderChatImagePreviews();
}

/** Append optimistic user bubble without full chat rebuild. */
function appendOptimisticUserBubble(content, createdAt) {
    const container = document.getElementById("chat-messages");
    if (!container) return false;
    try {
        const loadingEl = container.querySelector(".chat-loading");
        if (loadingEl && loadingEl.parentNode) loadingEl.parentNode.removeChild(loadingEl);
        const div = document.createElement("div");
        const ts = createdAt != null ? createdAt : Math.floor(Date.now() / 1000);
        fillUserBubble(div, content, ts);
        container.appendChild(div);
        if (chatList && typeof chatList.register === "function") {
            const tmpKey = "tmp:user:" + String(Date.now()) + ":" + String(Math.random()).slice(2, 8);
            const last = messages[messages.length - 1];
            if (last && last.role === "user" && last.id == null) {
                last._listKey = tmpKey;
                if (last.created_at == null) last.created_at = ts;
            }
            chatList.register(tmpKey, div);
        }
        return true;
    } catch (e) {
        return false;
    }
}

// Send / Stop — message + optional images/documents (append API; not full history replace)
async function sendMessage() {
    if (loading) { stopAgent(); return; }
    const input = document.getElementById("chat-input");
    const text = input ? input.value.trim() : "";
    const images = chatPendingImages.slice();
    const docs = chatPendingDocs.slice();
    if (!text && !images.length && !docs.length) return;

    if (text) pushInputHistory(text);
    const optimistic = buildOptimisticUserContent(text || "", images, docs);
    const sentAt = Math.floor(Date.now() / 1000);
    messages.push({ role: "user", content: optimistic, created_at: sentAt });
    if (input) input.value = "";
    clearChatPendingImages();
    clearChatPendingDocs();
    loading = true;
    thinking = true;
    updateSendButton();
    if (!appendOptimisticUserBubble(optimistic, sentAt)) renderMessages();
    else {
        // Re-add thinking indicator after optimistic append.
        renderMessages();
    }
    chatAutoScroll(document.getElementById("chat-messages"), { force: true });

    const provider = document.getElementById("provider-select").value || undefined;
    const model = getModel();
    const body = withChatThread({
        message: text || "",
        provider,
        model,
        client_tools: ["open_page", "place_widget", "close_page", "close_placement", "reload_page", "set_layout", "lock_layout", "unlock_layout", "exec_js", "get_console_logs"],
    });
    if (images.length) {
        body.images = images.map(img => ({ mime: img.mime, data: img.data }));
    }
    if (docs.length) {
        body.documents = docs.map(doc => ({ mime: doc.mime, data: doc.data }));
    }
    try {
        const resp = await fetch(API + WA_CHAT, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(body),
        });
        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            const httpMsg = err.error || resp.statusText || "Request failed";
            const msg = (typeof formatChatNetworkError === "function")
                ? formatChatNetworkError(httpMsg, httpMsg)
                : httpMsg;
            // Drop optimistic user bubble on hard failure so user can resend.
            const last = messages[messages.length - 1];
            if (last && last.role === "user" && last.id == null && userContentsEqual(last.content, optimistic)) {
                messages.pop();
            }
            messages.push({ role: "assistant", content: `[Error] ${msg}` });
            loading = false; thinking = false;
            clearExecToolRunning();
            updateSendButton(); renderMessages();
            // Restore composer so images/text are not lost.
            restoreUserContentToComposer(optimistic);
        } else {
            // Capture session_id from the ack so tool-result POSTs work even if
            // the SSE/WS "connected" event is delayed or lost after compact.
            const ack = await resp.json().catch(() => null);
            if (ack && ack.session_id) sessionId = ack.session_id;
        }
    } catch (e) {
        const msg = (typeof formatChatNetworkError === "function")
            ? formatChatNetworkError(e, "Request failed")
            : ((e && e.message) || "Request failed");
        const last = messages[messages.length - 1];
        if (last && last.role === "user" && last.id == null && userContentsEqual(last.content, optimistic)) {
            messages.pop();
        }
        messages.push({ role: "assistant", content: `[Error] ${msg}` });
        loading = false; thinking = false;
        clearExecToolRunning();
        updateSendButton(); renderMessages();
        restoreUserContentToComposer(optimistic);
    }
}

function stopAgent() {
    if (sessionId) {
        postJSON(WA_CHAT_STOP, withChatThread({session_id: sessionId}));
    }
}

async function clearChat() {
    if (!(await confirmClearConversation())) return;
    if (chatCardRegistry) chatCardRegistry.markAllOutdated();
    if (chatUiEventBus) chatUiEventBus.dropAll();
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    if (typeof clearListScrollCache === "function") clearListScrollCache();
    try { await postJSON(WA_CHAT, withChatThread({clear: true})); } catch {}
    messages = [];
    loading = false;
    thinking = false;
    reasoningOpenSet.clear();
    clearExecToolRunning();
    clearChatPendingImages();
    clearChatPendingDocs();
    if (chatList && typeof chatList.clear === "function") chatList.clear();
    if (chatCardRegistry && typeof chatCardRegistry.reset === "function") chatCardRegistry.reset();
    const chatEl = document.getElementById("chat-messages");
    if (chatEl) chatEl.innerHTML = "";
    renderMessages();
}

async function rollbackChat() {
    if (loading) return;

    let history = [];
    let currentUserMsgs = null;
    try {
        const res = await postJSON(WA_CHAT, withChatThread({list_history: true}));
        const data = await res.json();
        history = data.history || [];
        currentUserMsgs = data.current_user_messages || null;
    } catch(e) {}

    const sources = [];
    if (currentUserMsgs && currentUserMsgs.length > 0) {
        // Prefer server-side user list (always reflects DB truth).
        sources.push({label: "Current", current: true, userMsgs: currentUserMsgs});
    } else if (messages.filter(m => m.role === "user").length > 0) {
        // Fallback to memory if server did not return current_user_messages.
        const userMsgs = [];
        messages.forEach((m, i) => {
            if (m.role === "user") userMsgs.push({index: i, preview: userContentPreview(m.content, 80)});
        });
        sources.push({label: "Current", current: true, userMsgs});
    }
    history.forEach(arch => {
        if (arch.user_messages && arch.user_messages.length > 0) {
            sources.push({
                label: arch.filename.replace(".json", "").replace(/_/g, " "),
                filename: arch.filename,
                userMsgs: arch.user_messages,
            });
        }
    });

    if (sources.length === 0) return;

    const select = document.getElementById("rollback-source-select");
    select.innerHTML = "";
    sources.forEach((src, idx) => {
        const opt = document.createElement("option");
        opt.value = idx;
        opt.textContent = src.label;
        select.appendChild(opt);
    });

    // Fetch archive messages on demand (lazy load on click).
    async function fetchArchiveMessages(filename) {
        const res = await postJSON(WA_CHAT, withChatThread({get_history: filename}));
        const data = await res.json();
        return data.messages || [];
    }

    function renderRollbackList() {
        const list = document.getElementById("rollback-list");
        list.innerHTML = "";
        const src = sources[select.value];
        if (!src) return;

        src.userMsgs.forEach((um) => {
            const item = document.createElement("div");
            item.className = "rollback-item";
            item.textContent = um.preview;
            item.onclick = async () => {
                const confirmMsg = src.current
                    ? "Roll back to before this message? The current conversation is archived first, then this message and everything after will be deleted."
                    : "Restore to before this message from archived conversation? Current chat will be replaced.";
                if (!await confirmModal(confirmMsg)) return;

                if (src.current) {
                    // Server-side truncate: no full download needed.
                    try {
                        const res = await postJSON(WA_CHAT, withChatThread({rollback_to: um.index}));
                        const data = await res.json();
                        if (data.removed_content != null) {
                            restoreUserContentToComposer(data.removed_content);
                        }
                    } catch(e) {
                        showToast("Rollback failed");
                        return;
                    }
                } else {
                    let fullMessages;
                    try {
                        fullMessages = await fetchArchiveMessages(src.filename);
                    } catch(e) {
                        showToast("Failed to load archive");
                        return;
                    }
                    const target = fullMessages[um.index];
                    if (!target) { showToast("Archive changed; reopen Rollback"); return; }
                    messages = fullMessages.slice(0, um.index);
                    postJSON(WA_CHAT, withChatThread({save: true, messages: messages}));
                    restoreUserContentToComposer(target.content);
                    renderMessages();
                }
                document.getElementById("dialog-rollback").close();
            };
            list.appendChild(item);
        });
        const endItem = document.createElement("div");
        endItem.className = "rollback-item rollback-item-end";
        endItem.textContent = "— end of conversation —";
        endItem.onclick = async () => {
            if (src.current) { document.getElementById("dialog-rollback").close(); return; }
            if (!await confirmModal("Restore full archived conversation? Current chat will be replaced.")) return;
            let fullMessages;
            try {
                fullMessages = await fetchArchiveMessages(src.filename);
            } catch(e) {
                showToast("Failed to load archive");
                return;
            }
            messages = fullMessages.slice();
            postJSON(WA_CHAT, withChatThread({save: true, messages: messages}));
            renderMessages();
            document.getElementById("dialog-rollback").close();
        };
        list.appendChild(endItem);
    }

    select.onchange = renderRollbackList;
    renderRollbackList();
    document.getElementById("dialog-rollback").showModal();
}

// Panel collapse/expand
function collapsePanel() {
    document.getElementById("chat-panel").classList.add("collapsed");
    localStorage.setItem("sa_chat_collapsed", "1");
    saveFrames();
}

function expandPanel() {
    document.getElementById("chat-panel").classList.remove("collapsed");
    localStorage.setItem("sa_chat_collapsed", "0");
    saveFrames();
}

function togglePanel() {
    const panel = document.getElementById("chat-panel");
    if (panel.classList.contains("collapsed")) expandPanel();
    else collapsePanel();
}

if (localStorage.getItem("sa_chat_collapsed") === "1") {
    document.getElementById("chat-panel").classList.add("collapsed");
}

// Chat panel resize
(function initChatResize() {
    const panel = document.getElementById("chat-panel");

    // restore saved geometry (bottom always stays anchored at 76px via CSS)
    const savedW = localStorage.getItem("sa_chat_width");
    const savedT = localStorage.getItem("sa_chat_top");
    if (savedW) panel.style.width = savedW + "px";
    if (savedT) panel.style.top = savedT + "px";

    function saveGeometry() {
        localStorage.setItem("sa_chat_width", parseInt(panel.style.width || panel.offsetWidth));
        localStorage.setItem("sa_chat_top",   parseInt(panel.style.top   || panel.offsetTop));
    }

    function startResize(e, resizeW, resizeH) {
        e.preventDefault();
        const startX  = e.clientX, startY = e.clientY;
        const startW  = panel.offsetWidth;
        const startT  = panel.offsetTop;
        const cursor  = resizeW && resizeH ? "nwse-resize" : resizeW ? "col-resize" : "row-resize";
        const ov      = makeOverlay(cursor);

        const onMove = ev => {
            const dx = startX - ev.clientX;
            const dy = startY - ev.clientY;
            if (resizeW) {
                let w = startW + dx;
                w = Math.max(320, Math.min(w, window.innerWidth * 0.8));
                panel.style.width = w + "px";
            }
            if (resizeH) {
                // only move top; bottom stays anchored at 76px
                const bottomPx = window.innerHeight - 76;
                let t = startT - dy;
                t = Math.max(8, Math.min(t, bottomPx - 200));
                panel.style.top = t + "px";
            }
            // Chat panel size changes the workspace canvas width — keep % layouts coherent.
            if (typeof reapplyAllPlacementLayouts === "function") reapplyAllPlacementLayouts();
        };
        const onUp = () => {
            document.removeEventListener("mousemove", onMove);
            document.removeEventListener("mouseup", onUp);
            ov.remove();
            saveGeometry();
            if (typeof reapplyAllPlacementLayouts === "function") reapplyAllPlacementLayouts();
        };
        document.addEventListener("mousemove", onMove);
        document.addEventListener("mouseup", onUp);
    }

    document.getElementById("chat-resize-left")
        .addEventListener("mousedown", e => startResize(e, true,  false));
    document.getElementById("chat-resize-top")
        .addEventListener("mousedown", e => startResize(e, false, true));
    document.getElementById("chat-resize-topleft")
        .addEventListener("mousedown", e => startResize(e, true,  true));
})();

// Workspace background settings
let currentBgState = null;
function applyWorkspaceBgFromState(cfg) {
    currentBgState = cfg;
    const ws = document.getElementById("workspace");
    let layer = document.getElementById("workspace-bg-layer");
    if (!layer) {
        layer = document.createElement("div");
        layer.id = "workspace-bg-layer";
        ws.insertBefore(layer, ws.firstChild);
    }
    if (!cfg || cfg.type === "default") { ws.removeAttribute("style"); layer.style.cssText = "display:none;"; return; }
    if (cfg.type === "color") {
        const r = parseInt(cfg.color.slice(1,3),16), g = parseInt(cfg.color.slice(3,5),16), b = parseInt(cfg.color.slice(5,7),16);
        const a = (cfg.opacity || 100) / 100;
        ws.style.cssText = `background: rgba(${r},${g},${b},${a}); background-image: none;`;
        layer.style.cssText = "display:none;";
    } else if (cfg.type === "image") {
        const a = (cfg.imageOpacity || 100) / 100;
        const fill = cfg.fill || "cover";
        let size = fill === "stretch" ? "100% 100%" : fill === "repeat" ? "auto" : fill;
        let repeat = fill === "repeat" ? "repeat" : "no-repeat";
        ws.style.cssText = "background: transparent; background-image: none;";
        layer.style.cssText = `position:absolute;inset:0;z-index:0;pointer-events:none;background-image:url(${cfg.imageUrl});background-size:${size};background-repeat:${repeat};background-position:center;opacity:${a};`;
    }
}

(function initBgDialog() {
    const dlg = document.getElementById("dialog-bg");
    const radios = dlg.querySelectorAll('input[name="bg-type"]');
    const colorOpts = document.getElementById("bg-color-opts");
    const imageOpts = document.getElementById("bg-image-opts");
    const colorOpacityRange = document.getElementById("bg-color-opacity");
    const colorOpacityVal = document.getElementById("bg-color-opacity-val");
    const imageOpacityRange = document.getElementById("bg-image-opacity");
    const imageOpacityVal = document.getElementById("bg-image-opacity-val");

    function showSection() {
        const v = dlg.querySelector('input[name="bg-type"]:checked').value;
        colorOpts.classList.toggle("hidden", v !== "color");
        imageOpts.classList.toggle("hidden", v !== "image");
    }
    radios.forEach(r => r.addEventListener("change", showSection));
    colorOpacityRange.addEventListener("input", () => { colorOpacityVal.textContent = colorOpacityRange.value + "%"; });
    imageOpacityRange.addEventListener("input", () => { imageOpacityVal.textContent = imageOpacityRange.value + "%"; });

    window.openBgDialog = function() {
        const raw = localStorage.getItem("ws_bg");
        let cfg = {type: "default", color: "#f0f0f0", opacity: 100, imageUrl: "", fill: "cover", imageOpacity: 100};
        if (raw) try { cfg = {...cfg, ...JSON.parse(raw)}; } catch {}
        dlg.querySelector(`input[name="bg-type"][value="${cfg.type}"]`).checked = true;
        document.getElementById("bg-color-val").value = cfg.color || "#f0f0f0";
        colorOpacityRange.value = cfg.opacity || 100;
        colorOpacityVal.textContent = (cfg.opacity || 100) + "%";
        document.getElementById("bg-image-url").value = cfg.imageUrl || "";
        document.getElementById("bg-image-fill").value = cfg.fill || "cover";
        imageOpacityRange.value = cfg.imageOpacity || 100;
        imageOpacityVal.textContent = (cfg.imageOpacity || 100) + "%";
        showSection();
        dlg.showModal();
    }


    const dropZone = document.getElementById("bg-image-drop");
    const fileInput = document.getElementById("bg-image-file");
    const urlInput = document.getElementById("bg-image-url");

    function handleImageFile(file) {
        if (!file || !file.type.startsWith("image/")) return;
        const form = new FormData();
        form.append("file", file);
        fetch(API + "/workspace-agent/background", {method: "POST", body: form})
            .then(r => r.json())
            .then(data => { if (data.url) urlInput.value = data.url; })
            .catch(() => {});
    }

    dropZone.addEventListener("click", () => fileInput.click());
    fileInput.addEventListener("change", () => { if (fileInput.files[0]) handleImageFile(fileInput.files[0]); });
    dropZone.addEventListener("dragover", e => { e.preventDefault(); dropZone.classList.add("drag-over"); });
    dropZone.addEventListener("dragleave", () => dropZone.classList.remove("drag-over"));
    dropZone.addEventListener("drop", e => {
        e.preventDefault();
        dropZone.classList.remove("drag-over");
        const file = e.dataTransfer.files[0];
        if (file) handleImageFile(file);
    });

    document.getElementById("btn-bg-cancel").onclick = () => dlg.close();
    document.getElementById("btn-bg-apply").onclick = () => {
        const type = dlg.querySelector('input[name="bg-type"]:checked').value;
        const cfg = {
            type,
            color: document.getElementById("bg-color-val").value,
            opacity: parseInt(colorOpacityRange.value),
            imageUrl: document.getElementById("bg-image-url").value,
            fill: document.getElementById("bg-image-fill").value,
            imageOpacity: parseInt(imageOpacityRange.value),
        };
        localStorage.setItem("ws_bg", JSON.stringify(cfg));
        applyWorkspaceBgFromState(cfg);
        postJSON("/workspace-agent/workspace", {background: cfg});
        dlg.close();
    };
    dlg.addEventListener("click", e => {
        if (e.target !== dlg) return;
        const rect = dlg.getBoundingClientRect();
        const inside = e.clientX >= rect.left && e.clientX <= rect.right
            && e.clientY >= rect.top && e.clientY <= rect.bottom;
        if (!inside) dlg.close();
    });
})();

// Workspace context menu (right-click)
(function initContextMenu() {
    const ws = document.getElementById("workspace");
    const menu = document.createElement("div");
    menu.id = "ws-context-menu";
    menu.style.cssText = "position:fixed;display:none;background:#fff;border:1px solid #ddd;border-radius:6px;box-shadow:0 4px 12px rgba(0,0,0,0.15);z-index:10000;padding:4px 0;min-width:160px;font-size:13px;";
    document.body.appendChild(menu);

    function updateLockClass() {
        ws.classList.toggle("layout-locked", layoutLocked);
    }
    updateLockClass();

    function hideMenu() { menu.style.display = "none"; }
    document.addEventListener("click", hideMenu);

    document.addEventListener("contextmenu", e => {
        const t = e.target;
        if (!t.closest("#workspace")) return;
        if (t.closest("#chat-panel")) return;
        if (t.closest("iframe")) return;
        if (t.closest(".frame-container") && !t.closest(".frame-header")) return;
        e.preventDefault();
        const bgItem = `<div class="ws-ctx-item" data-action="background">Background</div>`;
        menu.innerHTML = `<div class="ws-ctx-item" data-action="lock">${layoutLocked ? "Unlock Layout" : "Lock Layout"}</div>${bgItem}`;
        menu.style.display = "block";
        menu.style.left = e.clientX + "px";
        menu.style.top = e.clientY + "px";
    });

    menu.addEventListener("click", e => {
        const item = e.target.closest(".ws-ctx-item");
        if (!item) return;
        if (item.dataset.action === "lock") {
            layoutLocked = !layoutLocked;
            updateLockClass();
            postJSON("/workspace-agent/workspace", {layout_locked: layoutLocked});
        } else if (item.dataset.action === "background") {
            openBgDialog();
        }
        hideMenu();
    });
})();

// Event bindings
document.getElementById("btn-send").onclick = sendMessage;
(function setupAgentResume() {
    const btn = document.getElementById("btn-chat-resume");
    if (btn) btn.onclick = () => { resumeAgent(); };
})();

// Persist the chat provider/model choice for WA + current thread (server-side).
// Server keys it by scope (shared "*" or WA slug) then thread_id and broadcasts
// a fresh providers_snapshot. Each fork thread remembers its own choice.
function saveChatProviderChoice() {
    const provider = document.getElementById("provider-select").value || "";
    const model = getModel() || "";
    agentApi("PUT", "/user/chat-provider", {
        slug: WA_SLUG, thread_id: getChatThreadId(), provider: provider, model: model,
    }).catch(() => {});
}

document.getElementById("btn-admin").onclick = () => window.open("/_admin/", "_blank");
document.getElementById("btn-clear").onclick = clearChat;
document.getElementById("btn-rollback").onclick = rollbackChat;
try { initWidgetLibrary(); } catch (e) { console.warn("widget library init", e); }
(function () {
    const btn = document.getElementById("btn-chat-thread-closed");
    if (btn) btn.onclick = () => showClosedThreadsDialog();
    const closeBtn = document.getElementById("btn-closed-threads-close");
    if (closeBtn) {
        closeBtn.onclick = () => {
            const d = document.getElementById("dialog-closed-threads");
            if (d) d.close();
        };
    }
})();
document.getElementById("btn-rollback-cancel").onclick = () => document.getElementById("dialog-rollback").close();
document.getElementById("btn-collapse").onclick = collapsePanel;
document.getElementById("btn-expand").onclick = togglePanel;
document.getElementById("provider-select").onchange = function() {
    localStorage.setItem("sa_provider", this.value);
    _chatSelectedModel = "";
    updateModelSelect();
    saveChatProviderChoice();
};
document.getElementById("model-select").onchange = function() {
    _chatSelectedModel = this.value || "";
    saveChatProviderChoice();
};
document.getElementById("chat-input").addEventListener("keydown", e => {
    if (e.key === "Escape" && loading) { e.preventDefault(); stopAgent(); return; }
    if (e.key === "Escape" && !loading) {
        e.preventDefault();
        e.target.blur();
        return;
    }
    if (e.key === "Enter" && !e.isComposing && !loading) {
        const key = localStorage.getItem("chat_send_key") || "enter";
        const match = (key === "enter" && !e.shiftKey && !e.ctrlKey && !e.metaKey)
            || (key === "shift+enter" && e.shiftKey && !e.ctrlKey && !e.metaKey)
            || (key === "ctrl+enter" && (e.ctrlKey || e.metaKey));
        if (match) { e.preventDefault(); sendMessage(); }
    }
    // Input history: walk only; do not clear index on other keys (edits stay local
    // until send → pushInputHistory append). Same contract as admin chat-input.
    if (e.key === "ArrowUp" && e.target.selectionStart === 0) {
        if (inputHistoryIndex === -1) inputHistoryDraft = e.target.value;
        if (inputHistoryIndex < inputHistory.length - 1) {
            inputHistoryIndex++;
            e.target.value = inputHistory[inputHistory.length - 1 - inputHistoryIndex];
        }
        e.preventDefault();
    }
    if (e.key === "ArrowDown" && e.target.selectionEnd === e.target.value.length) {
        if (inputHistoryIndex > 0) {
            inputHistoryIndex--;
            e.target.value = inputHistory[inputHistory.length - 1 - inputHistoryIndex];
        } else if (inputHistoryIndex === 0) {
            inputHistoryIndex = -1;
            e.target.value = inputHistoryDraft;
        }
        e.preventDefault();
    }
});
updateSendButton();

// Image attach / paste for multimodal chat (aligned with site agent)
(function setupChatImages() {
    const btn = document.getElementById("btn-chat-attach");
    const fileInput = document.getElementById("chat-image-input");
    const input = document.getElementById("chat-input");
    if (btn) {
        btn.title = "Attach image or document (pdf/docx/xlsx)";
        btn.setAttribute("aria-label", "Attach image or document");
    }
    if (fileInput) fileInput.accept = CHAT_ATTACH_ACCEPT;
    if (btn && fileInput) {
        btn.addEventListener("click", () => fileInput.click());
        fileInput.addEventListener("change", async () => {
            await addChatAttachmentFiles(fileInput.files);
            fileInput.value = "";
        });
    }
    if (input) {
        input.addEventListener("paste", async (e) => {
            const items = e.clipboardData && e.clipboardData.items;
            if (!items) return;
            const imgs = [];
            const docs = [];
            for (const it of items) {
                if (it.kind !== "file") continue;
                const f = it.getAsFile();
                if (!f) continue;
                if (f.type && f.type.startsWith("image/")) imgs.push(f);
                else if (docMimeFromFile(f)) docs.push(f);
            }
            if (!imgs.length && !docs.length) return;
            e.preventDefault();
            if (imgs.length) await addChatImagesFromFiles(imgs);
            if (docs.length) await addChatDocumentsFromFiles(docs);
        });
    }
})();

// Drag-drop: images → chat attach chips; other files → upload to .shared
(function() {
    const inputArea = document.getElementById("chat-input-area");
    const input = document.getElementById("chat-input");
    const progress = document.getElementById("upload-progress");
    inputArea.addEventListener("dragover", e => { e.preventDefault(); inputArea.classList.add("drop-active"); });
    inputArea.addEventListener("dragleave", e => { if (!inputArea.contains(e.relatedTarget)) inputArea.classList.remove("drop-active"); });
    inputArea.addEventListener("drop", async e => {
        e.preventDefault();
        inputArea.classList.remove("drop-active");
        if (!e.dataTransfer.files.length) return;
        const files = Array.from(e.dataTransfer.files);
        const imageFiles = files.filter(f => f && f.type && f.type.startsWith("image/"));
        const docFiles = files.filter(f => !!docMimeFromFile(f));
        const otherFiles = files.filter(f => !(f && f.type && f.type.startsWith("image/")) && !docMimeFromFile(f));
        if (imageFiles.length || docFiles.length) {
            await addChatAttachmentFiles(imageFiles.concat(docFiles));
        }
        if (!otherFiles.length) {
            if ((imageFiles.length || docFiles.length) && input) input.focus();
            return;
        }
        const total = otherFiles.length;
        let done = 0;
        progress.textContent = `Uploading 0/${total}...`;
        progress.classList.remove("hidden");
        const uploaded = [];
        for (const file of otherFiles) {
            const form = new FormData();
            form.append("file", file);
            form.append("no_overwrite", "1");
            try {
                const r = await fetch(API + "/shared/files", {
                    method: "POST",
                    body: form,
                });
                if (r.ok) {
                    const result = await r.json();
                    uploaded.push(result.path);
                }
            } catch {}
            done++;
            progress.textContent = `Uploading ${done}/${total}...`;
        }
        progress.classList.add("hidden");
        if (uploaded.length) {
            const ref = uploaded.map(p => "[shared:" + p + "]").join(" ");
            input.value = input.value ? input.value + "\n" + ref : ref;
            input.focus();
        } else if (imageFiles.length && input) {
            input.focus();
        }
    });
})();

// Slug chat popup
const slugPopups = {};

function openSlugChat(slug, event) {
    if (slugPopups[slug]) {
        slugPopups[slug].el.style.zIndex = 1001;
        return;
    }

    const x = Math.min(event.clientX, window.innerWidth - 420);
    const y = Math.min(event.clientY, window.innerHeight - 370);

    const dispatchThread = "dispatch_" + String(slug);
    const popup = createConversationPopup({
        title: slug,
        url: API + "/sites/" + encodeURIComponent(slug) + "/chat",
        threadId: dispatchThread,
        position: {x: Math.max(0, x), y: Math.max(0, y)},
        adminLink: "/_admin/index.html#site/" + encodeURIComponent(slug),
        onClose() { delete slugPopups[slug]; },
    });
    slugPopups[slug] = popup;
}

// ---- Keybindings (global single-key shortcuts) ----
if (typeof LuanKeybindings !== "undefined") LuanKeybindings.setup({
    focus_input: function () {
        const input = document.getElementById("chat-input");
        if (input) input.focus();
    },
    scroll_down: function () {
        const el = document.getElementById("chat-messages");
        if (el) el.scrollBy({ top: el.clientHeight * 0.6, behavior: "smooth" });
    },
    scroll_up: function () {
        const el = document.getElementById("chat-messages");
        if (el) el.scrollBy({ top: -el.clientHeight * 0.6, behavior: "smooth" });
    },
    scroll_bottom: function () {
        const el = document.getElementById("chat-messages");
        if (el) el.scrollTop = el.scrollHeight;
    },
    scroll_top: function () {
        const el = document.getElementById("chat-messages");
        if (el) el.scrollTop = 0;
    },
    new_chat: function () {
        if (typeof clearHistory === "function") clearHistory();
    },
    stop: function () {
        if (loading && typeof stopAgent === "function") stopAgent();
    },
    resend: function () {
        if (typeof shouldShowAgentResume === "function" && shouldShowAgentResume()) {
            const btn = document.getElementById("btn-chat-resume");
            if (btn) btn.click();
        }
    },
    show_shortcuts: function () {
        LuanKeybindings.showHelp();
    },
});


