const API = "/_api";


function copyToClipboard(text) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
        return navigator.clipboard.writeText(text);
    }
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    document.body.removeChild(ta);
    return Promise.resolve();
}

const TIMEZONES = [
    "UTC",
    "Asia/Shanghai", "Asia/Tokyo", "Asia/Seoul", "Asia/Singapore", "Asia/Hong_Kong", "Asia/Taipei",
    "Asia/Kolkata", "Asia/Dubai", "Asia/Bangkok",
    "Europe/London", "Europe/Paris", "Europe/Berlin", "Europe/Moscow",
    "America/New_York", "America/Chicago", "America/Denver", "America/Los_Angeles",
    "America/Sao_Paulo", "Australia/Sydney", "Pacific/Auckland",
];

// Input history — isolated per user + site slug (localStorage key includes both)
let inputHistory = [];
let inputHistoryIndex = -1;
let inputHistoryDraft = "";

function getInputHistorySize() {
    return parseInt(localStorage.getItem("input_history_size")) || 1000;
}

function inputHistoryStorageKey(slug) {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    const s = slug || (currentSite && currentSite.slug) || "_none";
    return "input_history:" + uid + ":" + s;
}

function loadInputHistory(slug) {
    const key = inputHistoryStorageKey(slug);
    try {
        inputHistory = JSON.parse(localStorage.getItem(key) || "[]");
        if (!Array.isArray(inputHistory)) inputHistory = [];
    } catch {
        inputHistory = [];
    }
    // One-shot migrate legacy global key -> first opened slug that has no history of its own.
    // Only claim legacy when this bucket is empty; leave it for a later empty slug otherwise.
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
                    const max = getInputHistorySize();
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

function trimInputHistory() {
    const max = getInputHistorySize();
    if (inputHistory.length > max) {
        inputHistory = inputHistory.slice(inputHistory.length - max);
        localStorage.setItem(inputHistoryStorageKey(), JSON.stringify(inputHistory));
    }
}

// Append-only: never rewrite an existing entry. Browse (ArrowUp/Down) only
// copies into the input; edits stay in the box until send, then push a new tail.
function pushInputHistory(text) {
    if (!text.trim()) return;
    if (inputHistory.length > 0 && inputHistory[inputHistory.length - 1] === text) return;
    inputHistory.push(text);
    const max = getInputHistorySize();
    if (inputHistory.length > max) inputHistory = inputHistory.slice(inputHistory.length - max);
    localStorage.setItem(inputHistoryStorageKey(), JSON.stringify(inputHistory));
    // Leave browse mode after send (index points at old slots; list may have grown).
    inputHistoryIndex = -1;
}

// Unsent chat-input draft — per user + site slug (survives site switch)
function inputDraftStorageKey(slug) {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    const s = slug || (currentSite && currentSite.slug) || "_none";
    return "input_draft:" + uid + ":" + s;
}

function saveInputDraft(slug) {
    const input = document.getElementById("chat-input");
    if (!input) return;
    const key = inputDraftStorageKey(slug);
    const text = input.value;
    try {
        if (text) localStorage.setItem(key, text);
        else localStorage.removeItem(key);
    } catch {
        // ignore quota / private mode
    }
}

function loadInputDraft(slug) {
    const input = document.getElementById("chat-input");
    if (!input) return;
    let text = "";
    try {
        text = localStorage.getItem(inputDraftStorageKey(slug)) || "";
    } catch {
        text = "";
    }
    input.value = text;
    inputHistoryIndex = -1;
    inputHistoryDraft = "";
}

function clearInputDraft(slug) {
    try {
        localStorage.removeItem(inputDraftStorageKey(slug));
    } catch {}
}

// Markdown: see /_shared/markdown.js (renderMarkdown / configureMarkedChat).

function encPath(p) { return p.split("/").map(encodeURIComponent).join("/"); }

let currentSite = null;
let siteAgentStatsCache = null;
let currentPath = "";
let currentFile = null;
// Baseline content for dirty detection (close prompts when editor differs).
let editorBaseline = null;
let currentUserRole = null;
let currentUserId = null;
let currentUserTimezone = null;
let aiProviders = [];
let chatProviders = null; // SSE-pushed enabled providers for chat select (never includes disabled)
let userProviders = [];
let mcpServers = [];
let serviceConnections = [];
let serviceConnectionEditId = null;
let serviceConnectionDraftIndex = null;
let mcpEditIndex = null;
let panelSlug = { files: null, preview: null, cron: null, widgets: null };
function getIframeConsoleLogs(clear) {
    try {
        const win = document.getElementById("site-iframe").contentWindow;
        if (!win || !win.__console_logs__) return [];
        const logs = win.__console_logs__.slice();
        if (clear === true) win.__console_logs__.length = 0;
        return logs;
    } catch(e) { return []; }
}

// opts: { signal?: AbortSignal } — optional fetch abort (Messaging load / Refresh).
async function api(method, path, body, opts) {
    const fetchOpts = { method, headers: {} };
    if (opts && opts.signal) fetchOpts.signal = opts.signal;
    if (body !== undefined) {
        fetchOpts.headers["Content-Type"] = "application/json";
        fetchOpts.body = JSON.stringify(body);
    }
    const resp = await fetch(API + path, fetchOpts);
    const text = await resp.text();
    let data;
    try { data = JSON.parse(text); } catch { data = null; }
    if (!resp.ok) {
        const msg = (data && data.error) ? data.error : (text.length < 200 ? text : resp.statusText);
        const err = new Error(tr(String(msg)));
        err.status = resp.status;
        err.data = data;
        throw err;
    }
    if (!data) throw new Error("Invalid response from server");
    return data;
}

// Sites
let allSitesCache = [];
let siteReorderTimer = null;
let siteListFilter = "all";
try { siteListFilter = localStorage.getItem("site_list_filter") || "all"; } catch {}
if (["unread", "running"].includes(siteListFilter)) siteListFilter = "activity";
if (!["all", "activity", "recent"].includes(siteListFilter)) siteListFilter = "all";
const recentSiteTimes = new Map();
let recentSiteTimer = null, recentSiteOwner = null;
const RECENT_SITE_WINDOW = 86400;
function recentSiteStorageKey() { return "site_chat_recent:" + String(currentUserId ?? "anon"); }
function loadRecentSiteTimes() {
    const key = recentSiteStorageKey();
    if (recentSiteOwner !== key) { recentSiteTimes.clear(); recentSiteOwner = key; }
    let raw;
    try { raw = localStorage.getItem(key); } catch (_) { return; }
    const next = new Map();
    try {
        const data = JSON.parse(raw || "{}");
        const now = Date.now() / 1000;
        if (data && typeof data === "object" && !Array.isArray(data)) {
            for (const [slug, ts] of Object.entries(data)) {
                if (typeof ts === "number" && Number.isFinite(ts) && ts > now - RECENT_SITE_WINDOW && ts <= now) next.set(slug, ts);
            }
        }
    } catch (_) {}
    recentSiteTimes.clear();
    for (const [slug, ts] of next) recentSiteTimes.set(slug, ts);
}
function mergeRecentSiteTimes() {
    const previous = recentSiteOwner === recentSiteStorageKey() ? new Map(recentSiteTimes) : new Map();
    loadRecentSiteTimes();
    const now = Date.now() / 1000;
    for (const [slug, ts] of previous) {
        if (ts > now - RECENT_SITE_WINDOW && ts <= now) recentSiteTimes.set(slug, Math.max(ts, recentSiteTimes.get(slug) || 0));
    }
}
function persistRecentSiteTimes() {
    try { localStorage.setItem(recentSiteStorageKey(), JSON.stringify(Object.fromEntries(recentSiteTimes))); } catch (_) {}
}
function recordRecentSiteActivity(slug, timestamp) {
    if (!slug || currentUserId == null) return;
    const now = Date.now() / 1000;
    const ts = typeof timestamp === "number" ? Math.min(timestamp, now) : now;
    if (!Number.isFinite(ts) || ts <= now - RECENT_SITE_WINDOW) return;
    mergeRecentSiteTimes();
    recentSiteTimes.set(slug, Math.max(ts, recentSiteTimes.get(slug) || 0));
    persistRecentSiteTimes();
    if (siteListFilter === "recent") renderSiteList();
}
function syncRecentSiteRefresh() {
    if (recentSiteTimer) clearInterval(recentSiteTimer);
    recentSiteTimer = null;
    if (currentUserId == null) return;
    loadRecentSiteTimes();
    if (siteListFilter === "recent" && !document.hidden) {
        renderSiteList();
        recentSiteTimer = setInterval(() => { loadRecentSiteTimes(); renderSiteList(); }, 60000);
    }
}
document.addEventListener("visibilitychange", syncRecentSiteRefresh);
window.addEventListener("storage", event => { if (event.key === recentSiteStorageKey() || event.key === null) { loadRecentSiteTimes(); if (siteListFilter === "recent") renderSiteList(); } });
window.addEventListener("pagehide", () => { if (recentSiteTimer) clearInterval(recentSiteTimer); recentSiteTimer = null; });
window.addEventListener("pageshow", syncRecentSiteRefresh);
// Sidebar folder layout (user.config.site_sidebar). Flat by default.
// Shape: { folders:[{id,name,collapsed}], root:[{type,id|slug}], children:{[folderId]:[slug]} }
let siteSidebar = { folders: [], root: [], children: {} };
let siteSidebarCtxMenu = null;

// Sidebar activity: green = chat session running; yellow = finished but not viewed.
// running: Set<slug>; unread: Set<slug> (localStorage-backed for refresh).
// Per-thread finished-unviewed dots: site_chat_thread_unread:{uid}:{slug} → {threadId:true}.
const siteChatRunning = new Set();
const siteChatUnread = new Set();
let adminStatusConn = null;

// Finished-unviewed dots: yellow = fresh (within ~5min conversation-cache window),
// grey = expired but still not viewed. Per-fork (thread) countdown — each finished
// thread expires independently. The slug cell's flash/expire tracks the EARLIEST-
// expiring live fork under that slug. Persisted so a refresh keeps the countdowns.
// Shape:
//   siteUnreadExpiry: Map<slug, Map<threadId, epochMs>>   — live (yellow) forks
//   siteUnreadStale:  Map<slug, Set<threadId>>            — expired-but-unread (grey) forks
const SITE_UNREAD_TTL_MS = 5 * 60 * 1000;
const SITE_UNREAD_FLASH_MS = 60 * 1000; // flash the cell in the final minute
const siteUnreadExpiry = new Map(); // slug → Map<threadId, epoch ms>
const siteUnreadExpiryDuration = new Map(); // slug → Map<threadId, duration ms>
const siteUnreadStale = new Map();  // slug → Set<threadId>
let siteUnreadTickTimer = null;

function siteUnreadExpiryStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "site_chat_unread_expiry:" + uid;
}

function siteUnreadExpiryDurationStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "site_chat_unread_expiry_duration:" + uid;
}

function siteUnreadStaleStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "site_chat_unread_stale:" + uid;
}

function loadSiteUnreadExpiryFromStorage() {
    siteUnreadExpiry.clear();
    siteUnreadExpiryDuration.clear();
    siteUnreadStale.clear();
    // Grey (expired-but-unread) forks — persisted separately from the live countdowns.
    try {
        const rawS = localStorage.getItem(siteUnreadStaleStorageKey());
        const objS = rawS ? JSON.parse(rawS) : null;
        if (objS && typeof objS === "object" && !Array.isArray(objS)) {
            for (const slug of Object.keys(objS)) {
                const arr = objS[slug];
                if (!Array.isArray(arr)) continue;
                const s = new Set();
                for (const tid of arr) { if (tid) s.add(String(tid)); }
                if (s.size > 0) siteUnreadStale.set(slug, s);
            }
        }
    } catch {}
    try {
        const rawD = localStorage.getItem(siteUnreadExpiryDurationStorageKey());
        const objD = rawD ? JSON.parse(rawD) : null;
        if (objD && typeof objD === "object" && !Array.isArray(objD)) {
            for (const slug of Object.keys(objD)) {
                const threads = objD[slug];
                if (!threads || typeof threads !== "object") continue;
                const durations = new Map();
                for (const tid of Object.keys(threads)) {
                    const duration = Number(threads[tid]);
                    if (tid && Number.isFinite(duration) && duration > 0) durations.set(tid, duration);
                }
                if (durations.size > 0) siteUnreadExpiryDuration.set(slug, durations);
            }
        }
    } catch {}
    try {
        const raw = localStorage.getItem(siteUnreadExpiryStorageKey());
        const obj = raw ? JSON.parse(raw) : null;
        if (obj && typeof obj === "object" && !Array.isArray(obj)) {
            const now = Date.now();
            for (const slug of Object.keys(obj)) {
                const threads = obj[slug];
                if (!threads || typeof threads !== "object") continue;
                const m = new Map();
                for (const tid of Object.keys(threads)) {
                    const t = Number(threads[tid]);
                    if (!tid) continue;
                    if (t > now) {
                        m.set(tid, t); // still live → yellow
                    } else {
                        markForkStale(slug, tid); // expired while away → grey (unread kept)
                    }
                }
                if (m.size > 0) siteUnreadExpiry.set(slug, m);
            }
        }
    } catch {}
    persistSiteUnreadStale();
}

function persistSiteUnreadExpiry() {
    try {
        const out = {};
        for (const [slug, m] of siteUnreadExpiry) {
            if (!slug || !m || m.size === 0) continue;
            const inner = {};
            for (const [tid, t] of m) {
                if (tid && t) inner[tid] = t;
            }
            if (Object.keys(inner).length) out[slug] = inner;
        }
        const key = siteUnreadExpiryStorageKey();
        const durationKey = siteUnreadExpiryDurationStorageKey();
        if (Object.keys(out).length === 0) {
            localStorage.removeItem(key);
            localStorage.removeItem(durationKey);
        } else {
            localStorage.setItem(key, JSON.stringify(out));
            const durationOut = {};
            for (const [slug, durations] of siteUnreadExpiryDuration) {
                if (!slug || !durations || durations.size === 0) continue;
                const innerDurations = {};
                for (const [tid, duration] of durations) {
                    if (tid && duration > 0) innerDurations[tid] = duration;
                }
                if (Object.keys(innerDurations).length) durationOut[slug] = innerDurations;
            }
            localStorage.setItem(durationKey, JSON.stringify(durationOut));
        }
    } catch {}
}

function persistSiteUnreadStale() {
    try {
        const out = {};
        for (const [slug, s] of siteUnreadStale) {
            if (!slug || !s || s.size === 0) continue;
            out[slug] = [...s];
        }
        const key = siteUnreadStaleStorageKey();
        if (Object.keys(out).length === 0) localStorage.removeItem(key);
        else localStorage.setItem(key, JSON.stringify(out));
    } catch {}
}

// Move a fork into the grey (expired-but-unread) set.
function markForkStale(slug, threadId) {
    if (!slug || !threadId) return;
    let s = siteUnreadStale.get(slug);
    if (!s) { s = new Set(); siteUnreadStale.set(slug, s); }
    s.add(String(threadId));
}

// Remove a fork from the grey set (viewed / restarted / deleted). threadId omitted = all.
function clearForkStale(slug, threadId) {
    if (!slug) return;
    const s = siteUnreadStale.get(slug);
    if (!s) return;
    if (threadId == null) {
        siteUnreadStale.delete(slug);
    } else {
        s.delete(String(threadId));
        if (s.size === 0) siteUnreadStale.delete(slug);
    }
    persistSiteUnreadStale();
}

function slugHasLiveExpiry(slug) {
    const m = siteUnreadExpiry.get(slug);
    return !!(m && m.size > 0);
}

function slugHasStale(slug) {
    const s = siteUnreadStale.get(slug);
    return !!(s && s.size > 0);
}

// Earliest (soonest) fork expiry under a slug, or null if none.
function earliestUnreadExpiry(slug) {
    const m = siteUnreadExpiry.get(slug);
    if (!m || m.size === 0) return null;
    let min = null;
    for (const t of m.values()) {
        if (min == null || t < min) min = t;
    }
    return min;
}

// Unread expiry is display-only. Server-side expiry compact is scheduled when the
// Agent turn finishes; the browser never initiates an AI request from this ticker.

// (Re)start the display countdown for one finished fork (called on each new finish).
// ttlSeconds comes from the server's provider/model prompt-cache setting when known.
function armSiteUnreadExpiry(slug, threadId, ttlSeconds) {
    if (!slug || !threadId) return;
    let m = siteUnreadExpiry.get(slug);
    if (!m) { m = new Map(); siteUnreadExpiry.set(slug, m); }
    let durations = siteUnreadExpiryDuration.get(slug);
    if (!durations) { durations = new Map(); siteUnreadExpiryDuration.set(slug, durations); }
    const ttl = Number(ttlSeconds);
    const ttlMs = Number.isFinite(ttl) && ttl >= 1 ? Math.floor(ttl * 1000) : SITE_UNREAD_TTL_MS;
    const expiry = Date.now() + ttlMs;
    m.set(threadId, expiry);
    durations.set(threadId, ttlMs);
    persistSiteUnreadExpiry();
    ensureSiteUnreadTick();
}

// Drop one fork's countdown (viewed / expired). Clears slug flash when none remain.
function clearSiteUnreadExpiry(slug, threadId) {
    if (!slug) return;
    const m = siteUnreadExpiry.get(slug);
    if (!m) return;
    let changed = false;
    if (threadId == null) {
        // Clear all forks for the slug.
        if (m.size > 0) changed = true;
        siteUnreadExpiry.delete(slug);
        siteUnreadExpiryDuration.delete(slug);
    } else if (m.delete(threadId)) {
        changed = true;
        const durations = siteUnreadExpiryDuration.get(slug);
        if (durations) {
            durations.delete(threadId);
            if (durations.size === 0) siteUnreadExpiryDuration.delete(slug);
        }
        if (m.size === 0) siteUnreadExpiry.delete(slug);
    }
    if (changed) persistSiteUnreadExpiry();
    if (!siteUnreadExpiry.has(slug)) {
        const esc = (window.CSS && CSS.escape) ? CSS.escape(slug) : slug;
        const li = document.querySelector('#site-list li.site-item[data-slug="' + esc + '"]');
        if (li) li.classList.remove("slug-expiring");
        // No live countdown left for this slug → drop its finish banner too.
        removeFinishAlert(slug);
    }
}

// Apply/clear the final-minute flashing on a slug cell.
function applySiteUnreadFlash(slug, flashing) {
    const esc = (window.CSS && CSS.escape) ? CSS.escape(slug) : slug;
    const li = document.querySelector('#site-list li.site-item[data-slug="' + esc + '"]');
    if (li) li.classList.toggle("slug-expiring", !!flashing);
}

// One shared 1s ticker: flash cells whose earliest fork nears expiry, auto-clear each
// fork at 0 (simulates the server conversation cache expiring). Stops itself when idle.
function updateChatExpiryProgress() {
    const bar = document.getElementById("chat-expiry-progress");
    if (!bar) return;
    const slug = currentSite && currentSite.slug;
    const threadId = typeof getChatThreadId === "function" ? getChatThreadId() : "main";
    const expiryMap = slug ? siteUnreadExpiry.get(slug) : null;
    const durationMap = slug ? siteUnreadExpiryDuration.get(slug) : null;
    const expiry = expiryMap ? expiryMap.get(threadId) : null;
    const duration = durationMap && durationMap.get(threadId) || SITE_UNREAD_TTL_MS;
    if (expiry == null) {
        bar.classList.add("hidden");
        bar.classList.remove("is-final-minute");
        bar.style.width = "0%";
        bar.setAttribute("aria-hidden", "true");
        return;
    }
    const remaining = Math.max(0, expiry - Date.now());
    const percent = Math.max(0, Math.min(100, remaining / duration * 100));
    bar.classList.remove("hidden");
    bar.classList.toggle("is-final-minute", remaining <= SITE_UNREAD_FLASH_MS);
    bar.style.width = percent + "%";
    bar.setAttribute("aria-hidden", "false");
    bar.setAttribute("aria-valuemin", "0");
    bar.setAttribute("aria-valuemax", String(SITE_UNREAD_TTL_MS));
    bar.setAttribute("aria-valuenow", String(remaining));
    bar.title = "Prompt cache expiry: " + Math.ceil(remaining / 1000) + "s remaining";
}

function ensureSiteUnreadTick() {
    if (siteUnreadTickTimer) return;
    siteUnreadTickTimer = setInterval(() => {
        if (siteUnreadExpiry.size === 0) {
            // Drop any lingering finish banner whose slug no longer has a live
            // countdown, then stop the timer.
            updateFinishAlertCountdowns();
            updateChatExpiryProgress();
            clearInterval(siteUnreadTickTimer);
            siteUnreadTickTimer = null;
            return;
        }
        const now = Date.now();
        // Collect expired (slug, thread) pairs; flash by earliest remaining per slug.
        const expiredPairs = [];
        for (const [slug, m] of siteUnreadExpiry) {
            let earliest = null;
            for (const [tid, t] of m) {
                if (t - now <= 0) expiredPairs.push([slug, tid]);
                else if (earliest == null || t < earliest) earliest = t;
            }
            if (earliest != null) {
                applySiteUnreadFlash(slug, earliest - now <= SITE_UNREAD_FLASH_MS);
            }
        }
        for (const [slug, tid] of expiredPairs) {
            expireSiteUnread(slug, tid);
        }
        // Refresh countdowns and the input-area expiry progress bar.
        updateFinishAlertCountdowns();
        updateChatExpiryProgress();
    }, 1000);
}

// One fork's countdown hit 0: it becomes GREY (expired but still unread). The yellow
// countdown is dropped; the thread's unread dot stays until actually viewed.
function expireSiteUnread(slug, threadId) {
    if (!slug || !threadId) return;
    clearSiteUnreadExpiry(slug, threadId); // remove live (yellow) countdown
    markForkStale(slug, threadId);         // keep as grey unread
    persistSiteUnreadStale();
    refreshAllSiteStatusDots();
}

function siteUnreadStorageKey() {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "site_chat_unread:" + uid;
}

function threadUnreadStorageKey(slug) {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "site_chat_thread_unread:" + uid + ":" + (slug || "");
}

function loadSiteUnreadFromStorage() {
    siteChatUnread.clear();
    try {
        const raw = localStorage.getItem(siteUnreadStorageKey());
        const arr = raw ? JSON.parse(raw) : [];
        if (Array.isArray(arr)) arr.forEach((s) => { if (s) siteChatUnread.add(s); });
    } catch {}
}

function persistSiteUnread() {
    try {
        localStorage.setItem(siteUnreadStorageKey(), JSON.stringify([...siteChatUnread]));
    } catch {}
}

// Load finished-unviewed thread map for a slug (does not touch chatThreadUnread).
function loadThreadUnreadMap(slug) {
    const map = {};
    if (!slug) return map;
    try {
        const raw = localStorage.getItem(threadUnreadStorageKey(slug));
        const obj = raw ? JSON.parse(raw) : null;
        if (obj && typeof obj === "object" && !Array.isArray(obj)) {
            for (const id of Object.keys(obj)) {
                if (obj[id] && id) map[id] = true;
            }
        }
    } catch {}
    return map;
}

function persistThreadUnreadMap(slug, map) {
    if (!slug) return;
    try {
        const out = {};
        if (map && typeof map === "object") {
            for (const id of Object.keys(map)) {
                if (map[id] && id) out[id] = true;
            }
        }
        const key = threadUnreadStorageKey(slug);
        if (Object.keys(out).length === 0) localStorage.removeItem(key);
        else localStorage.setItem(key, JSON.stringify(out));
    } catch {}
}

function persistCurrentThreadUnread() {
    if (currentSite && currentSite.slug) {
        persistThreadUnreadMap(currentSite.slug, chatThreadUnread);
    }
}

// Mark a thread finished-unviewed for a slug (works even when that site is not open).
// Ensures slug-level yellow stays until every such thread is viewed.
function markThreadUnread(slug, threadId, ttlSeconds) {
    if (!slug || !threadId) return;
    if (currentSite && currentSite.slug === slug) {
        chatThreadUnread[threadId] = true;
        persistThreadUnreadMap(slug, chatThreadUnread);
    } else {
        const map = loadThreadUnreadMap(slug);
        map[threadId] = true;
        persistThreadUnreadMap(slug, map);
    }
    if (!siteChatUnread.has(slug)) {
        siteChatUnread.add(slug);
        persistSiteUnread();
    }
    // New finish for this fork → back to yellow: drop any prior grey mark, restart timer.
    clearForkStale(slug, threadId);
    const existing = siteUnreadExpiry.get(slug);
    if (Number(ttlSeconds) === 0) {
        clearSiteUnreadExpiry(slug, threadId);
    } else if (ttlSeconds != null || !existing || !existing.has(threadId)) {
        armSiteUnreadExpiry(slug, threadId, ttlSeconds);
    }
    refreshAllSiteStatusDots();
}

function clearThreadUnread(slug, threadId) {
    if (!slug || !threadId) return;
    // Viewing clears unread state; the selected thread's expiry remains available
    // to the composer progress bar until the server-side expiry window ends.
    clearForkStale(slug, threadId);
    let map;
    if (currentSite && currentSite.slug === slug) {
        if (chatThreadUnread[threadId]) {
            delete chatThreadUnread[threadId];
            persistThreadUnreadMap(slug, chatThreadUnread);
        }
        map = chatThreadUnread;
    } else {
        map = loadThreadUnreadMap(slug);
        if (map[threadId]) {
            delete map[threadId];
            persistThreadUnreadMap(slug, map);
        }
    }
    // Drop slug yellow when no finished-unviewed threads remain (incl. other-site restart).
    let any = false;
    for (const id in map) {
        if (map[id]) { any = true; break; }
    }
    if (!any) {
        let changed = false;
        for (const s of relatedMirrorSlugs(slug)) {
            if (siteChatUnread.delete(s)) changed = true;
            clearForkStale(s);
        }
        if (changed) {
            persistSiteUnread();
            refreshAllSiteStatusDots();
        }
    }
}

// Render sub-dots (green running + unread) inside the status dot container. The unread
// dot is yellow when the slug still has a live countdown fork, or grey when only expired-
// but-unviewed (stale) forks remain. A running thread AND an unread fork show both dots.
// Container hidden only when neither is present.
function paintStatusDot(dot, running, unread, stale, titles) {
    if (!dot) return;
    let gd = dot.querySelector(".dot-running");
    let yd = dot.querySelector(".dot-unread");
    if (!gd) {
        gd = document.createElement("span");
        gd.className = "dot dot-running";
        dot.appendChild(gd);
    }
    if (!yd) {
        yd = document.createElement("span");
        yd.className = "dot dot-unread";
        dot.appendChild(yd);
    }
    gd.classList.toggle("hidden", !running);
    yd.classList.toggle("hidden", !unread);
    // Grey only when unread AND no live (yellow) fork remains.
    yd.classList.toggle("dot-stale", !!(unread && stale));
    dot.classList.toggle("hidden", !running && !unread);
    const parts = [];
    if (running && titles && titles.running) parts.push(titles.running);
    if (unread && titles) {
        if (stale && titles.stale) parts.push(titles.stale);
        else if (titles.unread) parts.push(titles.unread);
    }
    dot.title = parts.join(" · ");
}

function applySiteStatusDot(li, slug) {
    if (!li || !slug) return;
    let dot = li.querySelector(".site-status-dot");
    if (!dot) {
        dot = document.createElement("span");
        dot.className = "site-status-dot";
        dot.setAttribute("aria-hidden", "true");
        li.appendChild(dot);
    }
    const running = siteChatRunning.has(slug);
    const unread = siteChatUnread.has(slug);
    // Grey when unread but no live countdown fork left (all under this slug expired).
    const stale = unread && !slugHasLiveExpiry(slug);
    const trDot = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
    paintStatusDot(dot, running, unread, stale, {
        running: trDot("Agent running"),
        unread: trDot("Finished — not viewed yet"),
        stale: trDot("Finished — expired, not viewed yet"),
    });
}

// Folder aggregate: green if any child running; unread if any child unread.
// Grey unread only when NO child has a live countdown fork. (Expanded → hide.)
function applyFolderStatusDot(li, folderId) {
    if (!li || !folderId) return;
    let dot = li.querySelector(".site-status-dot");
    if (!dot) {
        dot = document.createElement("span");
        dot.className = "site-status-dot";
        dot.setAttribute("aria-hidden", "true");
        li.appendChild(dot);
    }
    const folder = (siteSidebar.folders || []).find((f) => f && f.id === folderId);
    if (folder && !folder.collapsed) {
        dot.classList.add("hidden");
        dot.querySelectorAll(".dot").forEach((d) => d.classList.add("hidden"));
        dot.title = "";
        return;
    }
    const kids = (siteSidebar.children && siteSidebar.children[folderId]) || [];
    let running = false;
    let unread = false;
    let anyLive = false;
    for (const slug of kids) {
        if (!slug) continue;
        if (siteChatRunning.has(slug)) running = true;
        if (siteChatUnread.has(slug)) unread = true;
        if (slugHasLiveExpiry(slug)) anyLive = true;
    }
    const stale = unread && !anyLive;
    const trDot = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
    paintStatusDot(dot, running, unread, stale, {
        running: trDot("Agent running in folder"),
        unread: trDot("Finished — not viewed yet (in folder)"),
        stale: trDot("Finished — expired, not viewed yet (in folder)"),
    });
}

function refreshAllSiteStatusDots() {
    const list = document.getElementById("site-list");
    if (!list) return;
    const now = Date.now();
    list.querySelectorAll("li.site-item[data-slug]").forEach((li) => {
        applySiteStatusDot(li, li.dataset.slug);
        // Re-apply final-minute flash after list rebuilds (earliest fork under the slug).
        const t = earliestUnreadExpiry(li.dataset.slug);
        const remaining = t ? (t - now) : 0;
        li.classList.toggle("slug-expiring",
            !!(t && remaining > 0 && remaining <= SITE_UNREAD_FLASH_MS));
    });
    list.querySelectorAll("li.site-folder[data-folder-id]").forEach((li) => {
        applyFolderStatusDot(li, li.dataset.folderId);
    });
    if (siteListFilter !== "all") renderSiteList();
}

/** Browser Notification when a site agent finishes (green → yellow unread). */
function siteChatFinishedNotifyTitle() {
    return (window.LuanI18n && LuanI18n.t) ? LuanI18n.t("Agent finished") : "Agent finished";
}

function siteDisplayLabel(slug) {
    if (!slug) return "";
    const site = (allSitesCache || []).find((s) => s && s.slug === slug);
    if (site && site.name) return site.name + " (/" + slug + ")";
    return "/" + slug;
}

// Finish notify prefs (browser-local). Default: main only.
// Kinds: main | fork (manual tabs) | im | cron. Ephemeral/tool forks never notify.
const FINISH_NOTIFY_STORAGE_KEY = "luan.finishNotify";
const FINISH_NOTIFY_DEFAULTS = { main: true, fork: false, im: false, cron: false };

function loadFinishNotifyPrefs() {
    const out = Object.assign({}, FINISH_NOTIFY_DEFAULTS);
    try {
        const raw = localStorage.getItem(FINISH_NOTIFY_STORAGE_KEY);
        if (!raw) return out;
        const parsed = JSON.parse(raw);
        if (parsed && typeof parsed === "object") {
            if (typeof parsed.main === "boolean") out.main = parsed.main;
            if (typeof parsed.fork === "boolean") out.fork = parsed.fork;
            if (typeof parsed.im === "boolean") out.im = parsed.im;
            if (typeof parsed.cron === "boolean") out.cron = parsed.cron;
        }
    } catch (e) { /* keep defaults */ }
    return out;
}

function saveFinishNotifyPrefs(prefs) {
    const p = Object.assign({}, FINISH_NOTIFY_DEFAULTS, prefs || {});
    try {
        localStorage.setItem(FINISH_NOTIFY_STORAGE_KEY, JSON.stringify({
            main: !!p.main,
            fork: !!p.fork,
            im: !!p.im,
            cron: !!p.cron,
        }));
    } catch (e) { /* ignore */ }
    return p;
}

function applyFinishNotifyPrefsToForm() {
    const p = loadFinishNotifyPrefs();
    const set = (id, v) => {
        const el = document.getElementById(id);
        if (el) el.checked = !!v;
    };
    set("cfg-notify-main", p.main);
    set("cfg-notify-fork", p.fork);
    set("cfg-notify-im", p.im);
    set("cfg-notify-cron", p.cron);
}

function readFinishNotifyPrefsFromForm() {
    const g = (id, def) => {
        const el = document.getElementById(id);
        return el ? !!el.checked : def;
    };
    return saveFinishNotifyPrefs({
        main: g("cfg-notify-main", true),
        fork: g("cfg-notify-fork", false),
        im: g("cfg-notify-im", false),
        cron: g("cfg-notify-cron", false),
    });
}

/** Classify thread for finish-notify prefs. */
function finishNotifyKind(threadId) {
    if (!threadId || threadId === "main") return "main";
    if (typeof threadId === "string") {
        if (threadId.indexOf("im_") === 0) return "im";
        if (threadId.indexOf("cron_") === 0) return "cron";
    }
    return "fork";
}

/** Whether banner/OS notify is enabled for this thread (ephemeral always off). */
function shouldFinishNotify(threadId, opts) {
    if (opts && opts.silent) return false;
    if (threadId && typeof isEphemeralChatThread === "function" && isEphemeralChatThread(threadId)) {
        return false;
    }
    if (opts && opts.ephemeral) return false;
    const kind = finishNotifyKind(threadId);
    const prefs = loadFinishNotifyPrefs();
    if (kind === "main") return prefs.main !== false;
    if (kind === "im") return !!prefs.im;
    if (kind === "cron") return !!prefs.cron;
    return !!prefs.fork;
}

// Chrome/Safari only show the permission prompt from a user gesture. Calling
// requestPermission() on bare page load is ignored and leaves permission "default",
// so finish events never produce a system notification (yellow dots still work).
let browserNotifyGestureBound = false;
// Pending: { slug, threadId? } — keep thread so prefs still apply after grant.
const pendingFinishNotifies = [];

function ensureBrowserNotifyPermission(fromUserGesture) {
    if (typeof Notification === "undefined") return Promise.resolve("unsupported");
    if (Notification.permission === "granted" || Notification.permission === "denied") {
        return Promise.resolve(Notification.permission);
    }
    // Without a gesture, do not call requestPermission — browsers suppress the prompt.
    if (!fromUserGesture) return Promise.resolve("default");
    try {
        return Notification.requestPermission().then((p) => p || "default").catch(() => "default");
    } catch (e) {
        return Promise.resolve("default");
    }
}

function flushPendingFinishNotifies() {
    if (typeof Notification === "undefined" || Notification.permission !== "granted") return;
    const items = pendingFinishNotifies.splice(0, pendingFinishNotifies.length);
    for (const it of items) {
        if (!it || !it.slug) continue;
        if (!shouldFinishNotify(it.threadId, it)) continue;
        fireBrowserFinishNotification(it.slug, it.threadId);
    }
}

function primeBrowserNotifyOnUserGesture() {
    if (browserNotifyGestureBound) return;
    browserNotifyGestureBound = true;
    const onGesture = () => {
        document.removeEventListener("pointerdown", onGesture, true);
        document.removeEventListener("keydown", onGesture, true);
        ensureBrowserNotifyPermission(true).then((p) => {
            if (p === "granted") flushPendingFinishNotifies();
        });
    };
    document.addEventListener("pointerdown", onGesture, true);
    document.addEventListener("keydown", onGesture, true);
}

function finishNotifyBody(slug, threadId) {
    const trN = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
    let base = siteDisplayLabel(slug) + " — " + trN("Finished — not viewed yet");
    const kind = finishNotifyKind(threadId);
    if (kind === "im") base += " · " + trN("IM");
    else if (kind === "cron") base += " · " + trN("Cron");
    else if (kind === "fork" && threadId) base += " · " + trN("Fork");
    return base;
}

// Prominent in-app banner: macOS/Chrome often deliver system notifications only to
// Notification Center (no banner) when the page is focused or Focus mode is on.
// The banner stays for the 5-min conversation-cache window with a live countdown,
// then disappears (same TTL as the slug's yellow dot). Viewing/expiry removes it.
function finishAlertCountdownText(remainingMs) {
    const trN = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
    const secs = Math.max(0, Math.ceil(remainingMs / 1000));
    const mm = Math.floor(secs / 60);
    const ss = secs % 60;
    const clock = mm + ":" + (ss < 10 ? "0" + ss : String(ss));
    // e.g. "Est. expiry 4:59" — estimated time left before the cached conversation expires.
    return trN("Est. expiry") + " " + clock;
}

// Update (or remove) the countdown on every live finish banner. Called from the
// 1s unread tick so no extra timer is needed. A banner is removed once its slug
// has no live (yellow) countdown left — viewed, or expired to grey.
function updateFinishAlertCountdowns() {
    const host = document.getElementById("site-finish-alert-host");
    if (!host) return;
    const now = Date.now();
    host.querySelectorAll(".site-finish-alert[data-slug]").forEach((card) => {
        const slug = card.dataset.slug;
        const expiry = earliestUnreadExpiry(slug);
        const cd = card.querySelector(".site-finish-alert-countdown");
        if (expiry == null) {
            if (cd) cd.remove();
            return;
        }
        const remaining = expiry - now;
        if (remaining <= 0) { card.remove(); return; }
        if (cd) cd.textContent = finishAlertCountdownText(remaining);
    });
}

// Remove any finish banner(s) for a slug (viewed / expired).
function removeFinishAlert(slug) {
    if (!slug || typeof document === "undefined") return;
    const id = "site-finish-alert:" + slug;
    const el = document.getElementById(id);
    if (el) el.remove();
}

function showInAppFinishAlert(slug, threadId) {
    if (!slug || typeof document === "undefined") return;
    try {
        let host = document.getElementById("site-finish-alert-host");
        if (!host) {
            host = document.createElement("div");
            host.id = "site-finish-alert-host";
            host.setAttribute("aria-live", "polite");
            document.body.appendChild(host);
        }
        // One card per slug (replace older finish for same site).
        const id = "site-finish-alert:" + slug;
        const prev = document.getElementById(id);
        if (prev) prev.remove();

        const card = document.createElement("div");
        card.id = id;
        card.className = "site-finish-alert";
        card.dataset.slug = slug;
        card.setAttribute("role", "status");

        const title = document.createElement("div");
        title.className = "site-finish-alert-title";
        title.textContent = siteChatFinishedNotifyTitle();

        const body = document.createElement("div");
        body.className = "site-finish-alert-body";
        body.textContent = finishNotifyBody(slug, threadId);

        const expiry0 = earliestUnreadExpiry(slug);
        let countdown = null;
        if (expiry0 != null) {
            countdown = document.createElement("div");
            countdown.className = "site-finish-alert-countdown";
            countdown.textContent = finishAlertCountdownText(expiry0 - Date.now());
        }

        const actions = document.createElement("div");
        actions.className = "site-finish-alert-actions";

        const openBtn = document.createElement("button");
        openBtn.type = "button";
        openBtn.className = "site-finish-alert-open";
        openBtn.textContent = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t("Open") : "Open";
        openBtn.addEventListener("click", (e) => {
            e.preventDefault();
            e.stopPropagation();
            try {
                const site = (allSitesCache || []).find((s) => s && s.slug === slug);
                if (site && typeof selectSite === "function") selectSite(site);
            } catch (err) {}
            card.remove();
        });

        const dismissBtn = document.createElement("button");
        dismissBtn.type = "button";
        dismissBtn.className = "site-finish-alert-dismiss";
        dismissBtn.textContent = "×";
        dismissBtn.title = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t("Close") : "Close";
        dismissBtn.addEventListener("click", (e) => {
            e.preventDefault();
            e.stopPropagation();
            card.remove();
        });

        actions.appendChild(openBtn);
        actions.appendChild(dismissBtn);
        card.appendChild(title);
        card.appendChild(body);
        if (countdown) card.appendChild(countdown);
        card.appendChild(actions);
        host.appendChild(card);

        // Keep the tick running so the countdown updates even if no dot flashes yet.
        ensureSiteUnreadTick();
    } catch (e) { /* banner optional */ }
}

// Unified chat bus lives on this slug; WA finishes often in the background.
// Demote green/idle only — never yellow, banner, or OS notify for WA itself.
function isWorkspaceAgentSlug(slug) {
    return slug === "__workspace_agent__";
}

function fireBrowserFinishNotification(slug, threadId) {
    if (!slug || isWorkspaceAgentSlug(slug) || typeof Notification === "undefined") return false;
    if (Notification.permission !== "granted") return false;
    if (!shouldFinishNotify(threadId)) return false;
    try {
        const opts = {
            body: finishNotifyBody(slug, threadId),
            tag: "luan-site-chat-done:" + slug,
            renotify: true,
            // Stay until user interacts when the OS allows (helps vs silent NC-only delivery).
            requireInteraction: true,
        };
        try {
            // Optional; ignored if unsupported / no icon.
            opts.icon = "/_admin/favicon.ico";
        } catch (e) {}
        const n = new Notification(siteChatFinishedNotifyTitle(), opts);
        n.onclick = () => {
            try { window.focus(); } catch (e) {}
            try {
                const site = (allSitesCache || []).find((s) => s && s.slug === slug);
                if (site && typeof selectSite === "function") selectSite(site);
            } catch (e) {}
            try { n.close(); } catch (e) {}
        };
        return true;
    } catch (e) {
        return false;
    }
}

// opts.threadId: classify main/fork/im/cron for finish-notify prefs (default main-only).
// opts.silent / ephemeral: never banner/OS notify.
function notifySiteChatFinished(slug, opts) {
    if (!slug || isWorkspaceAgentSlug(slug)) {
        return;
    }
    const threadId = opts && opts.threadId;
    if (opts && (opts.silent || opts.ephemeral)) {
        return;
    }

    // Always show the in-app banner. Finish preferences control the optional
    // browser/OS notification, not this reliable in-page indicator.
    showInAppFinishAlert(slug, threadId);

    if (!shouldFinishNotify(threadId, opts)) return;
    if (typeof Notification === "undefined") return;
    if (Notification.permission === "granted") {
        fireBrowserFinishNotification(slug, threadId);
        return;
    }
    if (Notification.permission === "denied") return;
    // permission === "default": queue system notify until user gesture grants.
    pendingFinishNotifies.push({
        slug: slug,
        threadId: threadId || null,
        ephemeral: !!(opts && opts.ephemeral),
        silent: !!(opts && opts.silent),
    });
    primeBrowserNotifyOnUserGesture();
}

// opts.silent: demote green only (tool/ephemeral fork finished — no yellow/notify).
// opts.threadId: when known, finish-notify prefs apply (default: main only).
function setSiteChatRunning(slug, running, opts) {
    if (!slug) return;
    const wasRunning = siteChatRunning.has(slug);
    if (running) {
        siteChatRunning.add(slug);
        // NOTE: do NOT clear unread here — yellow (finished, unviewed) can coexist
        // with green. A new run on the same slug keeps the yellow dot until viewed.
    } else {
        siteChatRunning.delete(slug);
        // Site-level running → idle. For the site the user is currently viewing,
        // per-thread handlers (setChatThreadRunning) decide yellow/notify with tab
        // context. For OTHER sites we have no thread context here — a finish the
        // user cannot see → mark unread + notify (unless silent; WA gated in mark*).
        if (wasRunning && !(opts && opts.silent)) {
            const viewingSlug = currentSite && currentSite.slug;
            let viewing = viewingSlug === slug;
            if (!viewing && viewingSlug) {
                viewing = relatedMirrorSlugs(slug).has(viewingSlug);
            }
            if (!viewing) {
                markSiteThreadFinished(slug, false, opts);
            }
        }
    }
    // Refresh this site + all folders (cheap; folder aggregate may change).
    refreshAllSiteStatusDots();
}

// A thread on `slug` finished. Mark the slug yellow + browser notify unless the
// finished thread's tab is the one being viewed. Green + yellow may coexist.
// opts.silent: tool/ephemeral forks — no yellow, no banner/OS notify (main polls fork_result).
// opts.threadId: main|fork|im|cron finish-notify prefs (default main only).
// __workspace_agent__: green demotion only (frequent background turns).
function markSiteThreadFinished(slug, threadViewed, opts) {
    if (!slug) return;
    if (!opts || opts.finishEvent !== true) {
        return;
    }
    // silent / WA: green-only (no yellow, no banner/OS notify).
    if ((opts && opts.silent) || isWorkspaceAgentSlug(slug)) {
        refreshAllSiteStatusDots();
        return;
    }
    const threadId = opts && opts.threadId;
    // Keep the per-thread expiry for the composer progress bar even when the
    // finished tab is currently visible. TTL 0 explicitly disables expiry.
    if (opts && Number(opts.promptCacheTtl) === 0) {
        clearSiteUnreadExpiry(slug, threadId || "__slug__");
    } else {
        armSiteUnreadExpiry(slug, threadId || "__slug__", opts && opts.promptCacheTtl);
    }
    // The active tab is already visible; do not create a redundant banner or
    // unread marker, but retain its expiry countdown for the selected tab.
    if (threadViewed) {
        refreshAllSiteStatusDots();
        return;
    }
    if (!siteChatUnread.has(slug)) {
        siteChatUnread.add(slug);
        persistSiteUnread();
    }
    // The in-app finish banner is shown for ordinary finishes that are not
    // currently being viewed.
    notifySiteChatFinished(slug, opts || { threadId: threadId });
    refreshAllSiteStatusDots();
}

function relatedMirrorSlugs(slug) {
    const out = new Set();
    if (!slug) return out;
    out.add(slug);
    for (const site of (allSitesCache || [])) {
        if (!site || !site.slug) continue;
        const kind = site.kind || "local";
        const isProxy = kind === "proxy" || kind === "remote_hands";
        if (isProxy && site.local_slug === slug) {
            out.add(site.slug);
            continue;
        }
        if (isProxy && site.slug === slug && site.local_slug) {
            out.add(site.local_slug);
            continue;
        }
        if (!isProxy && site.slug === slug) {
            continue;
        }
        if (!isProxy) {
            const key = rhBindStorageKey(site.slug);
            let raw = null;
            try { raw = localStorage.getItem(key); } catch {}
            if (raw) {
                try {
                    const b = JSON.parse(raw);
                    if (b && b.remote_slug === slug) {
                        out.add(site.slug);
                    }
                } catch {}
            }
        }
    }
    return out;
}

// Only visible tabs (and main) drive slug yellow. Closed/hidden/archived/deleted
// thread ids must not keep a yellow site dot when the tab bar shows no unread.
function threadIdVisibleForUnread(threadId) {
    if (!threadId) return false;
    if (threadId === "main") return true;
    if (!Array.isArray(chatThreads)) return true;
    // Before first list_threads: empty array — keep map entries until refresh prunes.
    if (chatThreads.length === 0) return true;
    for (let i = 0; i < chatThreads.length; i++) {
        const t = chatThreads[i];
        if (t && t.id === threadId && !t.ui_hidden && !t.archived) return true;
    }
    return false;
}

// Drop unread marks for threads no longer shown as open tabs (closed/deleted/orphans).
// Call after list_threads when chatThreads is authoritative for visible tabs.
function pruneThreadUnreadToVisibleTabs() {
    if (!currentSite || !currentSite.slug) return false;
    if (!Array.isArray(chatThreads)) return false;
    const known = new Set(["main"]);
    for (let i = 0; i < chatThreads.length; i++) {
        const t = chatThreads[i];
        if (t && t.id && !t.ui_hidden && !t.archived) known.add(t.id);
    }
    let changed = false;
    for (const id of Object.keys(chatThreadUnread)) {
        if (!known.has(id)) {
            delete chatThreadUnread[id];
            changed = true;
        }
    }
    if (changed) persistCurrentThreadUnread();
    return changed;
}

// Reconcile the current site's slug-level yellow with per-thread unread map.
// Call after restore/view/finish; visible-tab map is source of truth while site is open.
function syncSlugUnreadFromThreads() {
    if (!currentSite || !currentSite.slug) return;
    const slug = currentSite.slug;
    let anyUnread = false;
    for (const id in chatThreadUnread) {
        if (chatThreadUnread[id] === true && threadIdVisibleForUnread(id)) {
            anyUnread = true;
            break;
        }
    }
    let changed = false;
    if (anyUnread) {
        if (!siteChatUnread.has(slug)) { siteChatUnread.add(slug); changed = true; }
    } else {
        const related = relatedMirrorSlugs(slug);
        for (const s of related) {
            if (siteChatUnread.delete(s)) changed = true;
            clearForkStale(s);
        }
    }
    if (changed) {
        persistSiteUnread();
        refreshAllSiteStatusDots();
    }
    persistCurrentThreadUnread();
}

function applyRunningSnapshot(runningList) {
    const next = new Set(Array.isArray(runningList) ? runningList.filter(Boolean) : []);
    // Slugs that disappeared from running without an idle event: treat as finished.
    for (const slug of [...siteChatRunning]) {
        if (!next.has(slug)) setSiteChatRunning(slug, false);
    }
    for (const slug of next) setSiteChatRunning(slug, true);
}

function connectAdminStatusChannel() {
    if (adminStatusConn) {
        try { adminStatusConn.disconnect(); } catch {}
        adminStatusConn = null;
    }
    if (typeof createConnection !== "function") return;
    adminStatusConn = createConnection({
        // Unified chat bus (slug kept as __workspace_agent__); status + site events dual-publish here.
        url: API + "/sites/__workspace_agent__/chat",
        reconnectDelay: 3000,
        onEvent(event) {
            if (!event || !event.type) return;
            if (event.type === "slug_chat_status_snapshot") {
                applyRunningSnapshot(event.running);
                if (Array.isArray(event.running_threads)) {
                    const next = new Set();
                    for (let i = 0; i < event.running_threads.length; i++) {
                        const rt = event.running_threads[i];
                        if (!rt || !rt.thread_id) continue;
                        if (currentSite && rt.slug && rt.slug !== currentSite.slug) continue;
                        next.add(rt.thread_id);
                    }
                    // Threads that dropped out of the running snapshot: finished.
                    for (const id of Object.keys(chatThreadRunning)) {
                        if (chatThreadRunning[id] === true && !next.has(id)) {
                            setChatThreadRunning(id, false);
                        }
                    }
                    next.forEach((id) => setChatThreadRunning(id, true));
                    renderChatThreadTabs();
                }
                return;
            }
            if (event.type === "history" && Array.isArray(event.running_slugs)) {
                applyRunningSnapshot(event.running_slugs);
                return;
            }
            if (event.type === "slug_chat_status" && event.slug) {
                if (event.state === "running" || (event.state === "idle" && siteChatRunning.has(event.slug))) recordRecentSiteActivity(event.slug);
                // Prefer thread_state for the open site so setChatThreadRunning can
                // recompute site green from ALL forks (idle on one tab ≠ site idle).
                if (event.ephemeral && event.thread_id) {
                    chatThreadEphemeral[event.thread_id] = true;
                }
                if (event.thread_id && currentSite && event.slug === currentSite.slug) {
                    const ts = event.thread_state || event.state;
                    const threadOpts = event.finish_event === true ? {
                        finishEvent: true,
                        threadId: event.thread_id,
                        promptCacheTtl: event.prompt_cache_ttl,
                    } : undefined;
                    setChatThreadRunning(event.thread_id, ts === "running", threadOpts);
                    renderChatThreadTabs();
                } else if (event.state === "running") {
                    setSiteChatRunning(event.slug, true);
                    // Another site's tab restarted: drop its finished-unviewed mark.
                    if (event.thread_id) clearThreadUnread(event.slug, event.thread_id);
                } else if (event.state === "idle") {
                    // Tool/ephemeral forks: green only — main owns result via fork_result.
                    // WA: green demotion only (no yellow/banner; finishes often in background).
                    if (event.ephemeral || isWorkspaceAgentSlug(event.slug)) {
                        setSiteChatRunning(event.slug, false, {
                            silent: true,
                            threadId: event.thread_id || null,
                            ephemeral: !!event.ephemeral,
                        });
                    } else {
                        const finishOpts = event.finish_event === true ? {
                            finishEvent: true,
                            threadId: event.thread_id || "main",
                            promptCacheTtl: event.prompt_cache_ttl,
                        } : undefined;
                        setSiteChatRunning(event.slug, false, finishOpts);
                        if (event.finish_event === true && (!currentSite || currentSite.slug !== event.slug)) {
                            markSiteThreadFinished(event.slug, false, finishOpts);
                        } else if (event.finish_event !== true) {
                        }
                    }
                }
                return;
            }
            if (event.type === "site_deleted" && event.slug) {
                mergeRecentSiteTimes();
                recentSiteTimes.delete(event.slug);
                persistRecentSiteTimes();
                siteChatRunning.delete(event.slug);
                if (siteChatUnread.delete(event.slug)) persistSiteUnread();
                clearSiteUnreadExpiry(event.slug);
                clearForkStale(event.slug);
                try { localStorage.removeItem(threadUnreadStorageKey(event.slug)); } catch (_) {}
                // Drop deleted slug from sidebar layout so it does not reappear as an orphan entry.
                pruneSiteFromSidebar(event.slug);
                refreshAllSiteStatusDots();
                return;
            }
            if (event.type === "site_renamed" && event.old_slug) {
                mergeRecentSiteTimes();
                const recentTime = recentSiteTimes.get(event.old_slug);
                recentSiteTimes.delete(event.old_slug);
                persistRecentSiteTimes();
                if (event.new_slug && recentTime) recordRecentSiteActivity(event.new_slug, recentTime);
                const wasRun = siteChatRunning.has(event.old_slug);
                const wasUnread = siteChatUnread.has(event.old_slug);
                // Snapshot the per-fork countdown + grey sets before clearing the old slug.
                const oldExpiryMap = siteUnreadExpiry.get(event.old_slug);
                const migratedExpiry = (oldExpiryMap && oldExpiryMap.size)
                    ? new Map(oldExpiryMap) : null;
                const oldStaleSet = siteUnreadStale.get(event.old_slug);
                const migratedStale = (oldStaleSet && oldStaleSet.size)
                    ? new Set(oldStaleSet) : null;
                siteChatRunning.delete(event.old_slug);
                siteChatUnread.delete(event.old_slug);
                clearSiteUnreadExpiry(event.old_slug);
                clearForkStale(event.old_slug);
                const oldThreadMap = loadThreadUnreadMap(event.old_slug);
                try { localStorage.removeItem(threadUnreadStorageKey(event.old_slug)); } catch (_) {}
                if (event.new_slug) {
                    if (wasRun) siteChatRunning.add(event.new_slug);
                    if (wasUnread) siteChatUnread.add(event.new_slug);
                    if (migratedExpiry) {
                        const now = Date.now();
                        const m = new Map();
                        for (const [tid, t] of migratedExpiry) {
                            if (tid && t > now) m.set(tid, t);
                        }
                        if (m.size) {
                            siteUnreadExpiry.set(event.new_slug, m);
                            persistSiteUnreadExpiry();
                            ensureSiteUnreadTick();
                        }
                    }
                    if (migratedStale && migratedStale.size) {
                        siteUnreadStale.set(event.new_slug, migratedStale);
                        persistSiteUnreadStale();
                    }
                    if (Object.keys(oldThreadMap).length) {
                        persistThreadUnreadMap(event.new_slug, oldThreadMap);
                    }
                    renameSiteInSidebar(event.old_slug, event.new_slug);
                } else {
                    pruneSiteFromSidebar(event.old_slug);
                }
                persistSiteUnread();
                refreshAllSiteStatusDots();
            }
        },
    });
    adminStatusConn.start();
}

function normalizeSidebar(raw, sites) {
    const siteSlugs = new Set((sites || []).map((s) => s && s.slug).filter(Boolean));
    const sb = (raw && typeof raw === "object") ? raw : {};
    const folders = [];
    const folderIds = new Set();
    if (Array.isArray(sb.folders)) {
        for (const f of sb.folders) {
            if (!f || typeof f !== "object") continue;
            if (typeof f.id !== "string" || !f.id || typeof f.name !== "string" || !f.name) continue;
            if (folderIds.has(f.id)) continue;
            folderIds.add(f.id);
            folders.push({ id: f.id, name: String(f.name).slice(0, 64), collapsed: !!f.collapsed });
        }
    }
    const used = new Set();
    const children = {};
    for (const f of folders) children[f.id] = [];
    if (sb.children && typeof sb.children === "object") {
        for (const [fid, list] of Object.entries(sb.children)) {
            if (!folderIds.has(fid) || !Array.isArray(list)) continue;
            for (const slug of list) {
                if (typeof slug === "string" && siteSlugs.has(slug) && !used.has(slug)) {
                    used.add(slug);
                    children[fid].push(slug);
                }
            }
        }
    }
    const root = [];
    const seenFolder = new Set();
    if (Array.isArray(sb.root)) {
        for (const item of sb.root) {
            if (!item || typeof item !== "object") continue;
            if (item.type === "folder" && typeof item.id === "string" && folderIds.has(item.id) && !seenFolder.has(item.id)) {
                seenFolder.add(item.id);
                root.push({ type: "folder", id: item.id });
            } else if (item.type === "site" && typeof item.slug === "string" && siteSlugs.has(item.slug) && !used.has(item.slug)) {
                used.add(item.slug);
                root.push({ type: "site", slug: item.slug });
            }
        }
    }
    for (const f of folders) {
        if (!seenFolder.has(f.id)) root.push({ type: "folder", id: f.id });
    }
    // Append any sites not placed yet, preserving server sort_order (sites array order).
    for (const s of (sites || [])) {
        if (s && s.slug && !used.has(s.slug)) {
            root.push({ type: "site", slug: s.slug });
        }
    }
    return { folders, root, children };
}

function flattenSidebarSlugs(sb) {
    const out = [];
    const foldersById = {};
    (sb.folders || []).forEach((f) => { foldersById[f.id] = f; });
    for (const item of (sb.root || [])) {
        if (item.type === "site" && item.slug) out.push(item.slug);
        else if (item.type === "folder" && item.id) {
            const kids = (sb.children && sb.children[item.id]) || [];
            for (const slug of kids) if (slug) out.push(slug);
        }
    }
    return out;
}

function pruneSiteFromSidebar(slug) {
    if (!slug || !siteSidebar) return;
    siteSidebar.root = (siteSidebar.root || []).filter((it) => !(it.type === "site" && it.slug === slug));
    if (siteSidebar.children) {
        for (const fid of Object.keys(siteSidebar.children)) {
            siteSidebar.children[fid] = (siteSidebar.children[fid] || []).filter((s) => s !== slug);
        }
    }
}

function renameSiteInSidebar(oldSlug, newSlug) {
    if (!oldSlug || !newSlug || !siteSidebar) return;
    for (const item of (siteSidebar.root || [])) {
        if (item.type === "site" && item.slug === oldSlug) item.slug = newSlug;
    }
    if (siteSidebar.children) {
        for (const fid of Object.keys(siteSidebar.children)) {
            siteSidebar.children[fid] = (siteSidebar.children[fid] || []).map((s) => s === oldSlug ? newSlug : s);
        }
    }
}

function ensureSitesInSidebar(sites) {
    const known = new Set();
    for (const item of (siteSidebar.root || [])) {
        if (item.type === "site" && item.slug) known.add(item.slug);
    }
    if (siteSidebar.children) {
        for (const list of Object.values(siteSidebar.children)) {
            (list || []).forEach((s) => known.add(s));
        }
    }
    for (const s of (sites || [])) {
        if (s && s.slug && !known.has(s.slug)) {
            siteSidebar.root.push({ type: "site", slug: s.slug });
            known.add(s.slug);
        }
    }
    // Drop unknown slugs
    const valid = new Set((sites || []).map((s) => s && s.slug).filter(Boolean));
    siteSidebar.root = (siteSidebar.root || []).filter((it) => {
        if (it.type === "site") return valid.has(it.slug);
        return true;
    });
    if (siteSidebar.children) {
        for (const fid of Object.keys(siteSidebar.children)) {
            siteSidebar.children[fid] = (siteSidebar.children[fid] || []).filter((s) => valid.has(s));
        }
    }
}

function newFolderId() {
    return "f_" + Math.random().toString(36).slice(2, 10) + Date.now().toString(36).slice(-4);
}

async function promptModal(message, opts) {
    opts = opts || {};
    return new Promise((resolve) => {
        const dlg = document.createElement("dialog");
        dlg.className = "confirm-modal";
        dlg.style.cssText = "padding:0;border:1px solid #ccc;border-radius:6px;min-width:320px;max-width:480px;box-shadow:0 4px 20px rgba(0,0,0,0.15);";
        const title = opts.title || tr("Folder");
        const okLabel = opts.okLabel || tr("OK");
        const cancelLabel = opts.cancelLabel || tr("Cancel");
        const initial = opts.value != null ? String(opts.value) : "";
        const placeholder = opts.placeholder || "";
        dlg.innerHTML = `
            <div style="padding:14px 18px;border-bottom:1px solid #eee;font-weight:600;font-size:14px;">${esc(title)}</div>
            <div style="padding:18px;font-size:13px;line-height:1.5;color:#333;">
                <div style="margin-bottom:10px;white-space:pre-wrap;">${esc(message)}</div>
                <input type="text" class="prompt-modal-input" placeholder="" style="width:100%;box-sizing:border-box;padding:8px 10px;border:1px solid #ccc;border-radius:4px;font-size:13px;">
            </div>
            <div style="padding:10px 14px;border-top:1px solid #eee;display:flex;justify-content:flex-end;gap:8px;background:#fafafa;">
                <button type="button" class="prompt-modal-cancel" style="padding:6px 14px;border:1px solid #ccc;background:#fff;border-radius:4px;cursor:pointer;font-size:13px;">${esc(cancelLabel)}</button>
                <button type="button" class="prompt-modal-ok" style="padding:6px 14px;border:0;background:#0066cc;color:#fff;border-radius:4px;cursor:pointer;font-size:13px;">${esc(okLabel)}</button>
            </div>`;
        document.body.appendChild(dlg);
        let done = false;
        const finish = (result) => {
            if (done) return;
            done = true;
            try { dlg.close(); } catch {}
            dlg.remove();
            resolve(result);
        };
        const input = dlg.querySelector(".prompt-modal-input");
        input.value = initial;
        input.placeholder = placeholder;
        const ok = () => {
            const v = (input.value || "").trim();
            if (!v) { input.focus(); return; }
            finish(v);
        };
        dlg.querySelector(".prompt-modal-ok").addEventListener("click", ok);
        dlg.querySelector(".prompt-modal-cancel").addEventListener("click", () => finish(null));
        dlg.addEventListener("cancel", (e) => { e.preventDefault(); finish(null); });
        dlg.addEventListener("click", (e) => { if (e.target === dlg) finish(null); });
        input.addEventListener("keydown", (e) => {
            if (e.key === "Enter") { e.preventDefault(); ok(); }
        });
        dlg.showModal();
        setTimeout(() => { input.focus(); input.select(); }, 0);
    });
}

// ---------------------------------------------------------------------------
// Remote hands: bind local ordinary site → remote proxy entry (device-code)
// ---------------------------------------------------------------------------
const RH_BIND_STORAGE_PREFIX = "remote_hands_binding:";

function rhBindStorageKey(slug) {
    return RH_BIND_STORAGE_PREFIX + String(slug || "");
}

function loadRhBinding(slug) {
    try {
        const raw = localStorage.getItem(rhBindStorageKey(slug));
        return raw ? JSON.parse(raw) : null;
    } catch {
        return null;
    }
}

function saveRhBinding(slug, data) {
    try {
        localStorage.setItem(rhBindStorageKey(slug), JSON.stringify(data));
    } catch (e) {
        console.warn("saveRhBinding", e);
    }
}

function clearRhBinding(slug) {
    try { localStorage.removeItem(rhBindStorageKey(slug)); } catch {}
}

function normalizeRemoteBaseUrl(input) {
    let u = String(input || "").trim();
    if (!u) return null;
    // Only add https:// when no "scheme://" is given; other schemes (ftp://) stay invalid.
    if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(u)) u = "https://" + u;
    try {
        const parsed = new URL(u);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
        // strip trailing slash
        return parsed.origin + (parsed.pathname === "/" ? "" : parsed.pathname.replace(/\/$/, ""));
    } catch {
        return null;
    }
}

async function startRemoteHandsBind(site) {
    if (!site || !site.slug) return;
    if ((site.kind || "local") === "proxy" || site.kind === "remote_hands") {
        showToast(tr("Proxy sites cannot bind as local."), "error");
        return;
    }
    const existing = loadRhBinding(site.slug);
    if (existing && existing.device_token) {
        const go = await confirmModal(
            tr("This site already has a remote binding. Start a new bind? (Old local token stays until you clear it.)"),
            { title: tr("Connect to remote"), okLabel: tr("Continue") }
        );
        if (!go) return;
    }
    const remoteUrl = await promptModal(tr("Remote base URL (e.g. https://remote.example.com)"), {
        title: tr("Connect to remote…"),
        placeholder: "https://",
        okLabel: tr("Connect"),
    });
    if (!remoteUrl) return;
    const base = normalizeRemoteBaseUrl(remoteUrl);
    if (!base) {
        showToast(tr("Invalid remote URL"), "error");
        return;
    }

    let waitDlg = null;
    let pollTimer = null;
    let cancelled = false;
    const closeWait = () => {
        cancelled = true;
        if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }
        if (waitDlg) {
            try { waitDlg.close(); } catch {}
            waitDlg.remove();
            waitDlg = null;
        }
    };

    try {
        const body = {
            remote_base_url: base,
            local_slug: site.slug,
            local_display_name: site.name || site.slug,
            client: { product: "luan-admin", version: "1" },
        };
        // Same-origin backend relay (no browser cross-origin fetch/CORS here).
        const data = await api("POST", "/remote-hands/client/bind/request", body);
        if (!data || !data.device_code || !data.binding_code) {
            throw new Error(tr("Invalid bind/request response"));
        }

        const openUri = data.verification_uri_complete
            || ((data.verification_uri || (base + "/_/remote-hands/bind")) + "?code=" + encodeURIComponent(data.binding_code));
        try { window.open(openUri, "_blank", "noopener,noreferrer"); } catch {}

        waitDlg = document.createElement("dialog");
        waitDlg.className = "confirm-modal";
        waitDlg.style.cssText = "padding:0;border:1px solid #ccc;border-radius:6px;min-width:320px;max-width:480px;box-shadow:0 4px 20px rgba(0,0,0,0.15);";
        waitDlg.innerHTML = `
            <div style="padding:14px 18px;border-bottom:1px solid #eee;font-weight:600;font-size:14px;">${esc(tr("Waiting for remote confirmation…"))}</div>
            <div style="padding:18px;font-size:13px;line-height:1.55;color:#333;">
                <div style="margin-bottom:8px;">${esc(tr("Binding code"))}: <strong class="code">${esc(data.binding_code)}</strong></div>
                <div style="margin-bottom:8px;color:#666;">${esc(tr("A new tab should open on the remote. Log in there and confirm."))}</div>
                <div id="rh-wait-status" style="color:#666;">${esc(tr("Polling…"))}</div>
            </div>
            <div style="padding:10px 14px;border-top:1px solid #eee;display:flex;justify-content:flex-end;gap:8px;background:#fafafa;">
                <button type="button" class="rh-wait-cancel" style="padding:6px 14px;border:1px solid #ccc;background:#fff;border-radius:4px;cursor:pointer;font-size:13px;">${esc(tr("Cancel"))}</button>
            </div>`;
        document.body.appendChild(waitDlg);
        waitDlg.querySelector(".rh-wait-cancel").onclick = () => closeWait();
        try { waitDlg.showModal(); } catch { waitDlg.setAttribute("open", ""); }

        const intervalMs = Math.max(3, Number(data.interval) || 5) * 1000;
        const statusEl = () => waitDlg && waitDlg.querySelector("#rh-wait-status");

        const pollOnce = async () => {
            if (cancelled) return;
            try {
                const pdata = await api("POST", "/remote-hands/client/bind/poll", {
                    remote_base_url: base,
                    device_code: data.device_code,
                });
                if (pdata && pdata.device_token) {
                    const binding = {
                        local_slug: site.slug,
                        // The URL entered by the user is authoritative; do not
                        // replace it with the remote server's inferred origin.
                        remote_base_url: base,
                        remote_slug: pdata.remote_slug,
                        device_token: pdata.device_token,
                        binding_id: pdata.binding_id,
                        bound_at: Date.now(),
                    };
                    saveRhBinding(site.slug, binding);
                    // Start host-side hands worker (hello/symbol/ping → remote online)
                    // api() already prefixes API="/_api") — do not pass "/_api/..." again.
                    try {
                        await api("POST", "/remote-hands/worker/start", {
                            local_slug: binding.local_slug,
                            remote_base_url: binding.remote_base_url,
                            remote_slug: binding.remote_slug,
                            device_token: binding.device_token,
                            binding_id: binding.binding_id,
                        });
                    } catch (we) {
                        console.warn("hands worker start", we);
                    }
                    if (statusEl()) statusEl().textContent = tr("Bound to") + " " + (pdata.remote_slug || "");
                    showToast(tr("Bound to remote") + ": " + (pdata.remote_slug || ""), "success");
                    renderSiteList();
                    setTimeout(closeWait, 800);
                    return;
                }
                const err = pdata && pdata.error;
                if (err === "authorization_pending" || err === "slow_down") {
                    if (statusEl()) statusEl().textContent = tr("Waiting for approval…");
                    const delay = err === "slow_down" ? intervalMs * 2 : intervalMs;
                    pollTimer = setTimeout(pollOnce, delay);
                    return;
                }
                // Terminal failures stay in the wait dialog (red status line);
                // the user closes it with Cancel.
                const failInDialog = (text) => {
                    const el = statusEl();
                    if (el) { el.textContent = text; el.style.color = "#c62828"; el.setAttribute("role", "alert"); }
                    else showToast(text, "error");
                    if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }
                };
                if (err === "access_denied") {
                    failInDialog(tr("Remote denied the binding"));
                    return;
                }
                if (err === "expired_token") {
                    failInDialog(tr("Binding code expired; try again"));
                    return;
                }
                if (statusEl()) statusEl().textContent = err || tr("Polling…");
                pollTimer = setTimeout(pollOnce, intervalMs);
            } catch (e) {
                if (statusEl()) statusEl().textContent = String(e.message || e);
                pollTimer = setTimeout(pollOnce, intervalMs);
            }
        };
        pollTimer = setTimeout(pollOnce, intervalMs);
    } catch (e) {
        closeWait();
        showToast(String(e.message || e), "error");
    }
}

const SLUG_ACCESS_TABS = ["api_tokens", "mcp_servers", "service_connections", "skills", "status"];
const SLUG_ACCESS_TAB_STORAGE_PREFIX = "luan_slug_access_tab:";
function rememberSlugAccessTab(slug, key) {
    if (!slug || !SLUG_ACCESS_TABS.includes(key)) return;
    try { localStorage.setItem(SLUG_ACCESS_TAB_STORAGE_PREFIX + slug, key); } catch (e) {}
}
function getRememberedSlugAccessTab(slug) {
    if (!slug) return "api_tokens";
    try {
        const key = localStorage.getItem(SLUG_ACCESS_TAB_STORAGE_PREFIX + slug);
        return SLUG_ACCESS_TABS.includes(key) ? key : "api_tokens";
    } catch (e) {
        return "api_tokens";
    }
}

let slugAccessDraft = null;

function hideSiteSidebarCtxMenu() {
    if (siteSidebarCtxMenu) {
        siteSidebarCtxMenu.remove();
        siteSidebarCtxMenu = null;
    }
}

function slugAccessSection(title, items, key, editable) {
    const rows = (Array.isArray(items) ? items : [])
        .map((item, index) => ({ item, index }))
        .filter((entry) => !(key === "mcp_servers" || key === "service_connections") || entry.item.enabled !== false);
    if (!rows.length) return `<section class="slug-access-section"><p class="hint">${esc(tr("None configured"))}</p></section>`;
    const html = rows.map((entry) => {
        const item = entry.item;
        const index = entry.index;
        const id = `slug-access-${key}-${index}`;
        const label = item.name || item.path || item.prefix || String(item.id || "");
        const rawMeta = item.path && item.name ? `${item.path} · ${item.description || ""}` : (item.prefix ? item.prefix : (item.transport || item.type || ""));
        const meta = rawMeta === label ? "" : rawMeta;
        const builtin = item.builtin ? " · " + tr("built-in transport") : "";
        const allSites = key === "api_tokens" && item.all_sites;
        const disabled = !editable || allSites ? " disabled" : "";
        const checked = item.allowed ? " checked" : "";
        const scope = allSites ? " · " + tr("All sites") : "";
        return `<label class="slug-access-row"><input type="checkbox" data-access-key="${esc(key)}" data-access-index="${index}" id="${esc(id)}"${checked}${disabled}><span><strong>${esc(label)}</strong><small>${esc(meta)}${esc(builtin)}${esc(scope)}</small></span></label>`;
    }).join("");
    return `<section class="slug-access-section"><div class="slug-access-list">${html}</div></section>`;
}

function renderSiteStatusTable(stats) {
    const data = stats || emptySiteUsageStats();
    const num = (value) => Number(value) || 0;
    const cachePercent = (input, cached) => input > 0 ? `${((cached / input) * 100).toFixed(2)}%` : "—";
    const rows = [
        ["Input", data.prompt_tokens],
        ["Cache Read", data.cached_tokens],
        ["Input Cache %", cachePercent(num(data.prompt_tokens), num(data.cached_tokens))],
        ["Output", data.completion_tokens],
        ["Total Tokens", data.total_tokens != null ? data.total_tokens : num(data.prompt_tokens) + num(data.completion_tokens)],
        ["Cache Create", data.cache_creation_tokens],
        ["Turns", data.turns],
        ["API Calls", data.call_count],
        ["Function Calls", data.function_calls],
    ];
    const costText = data.estimated_cost != null ? `${data.currency || "USD"} ${Number(data.estimated_cost).toFixed(6)}` : "—";
    let html = `<div class="slug-access-status-section"><table class="usage-cc-table slug-access-status-table"><thead><tr><th>${esc(tr("Metric"))}</th><th>${esc(tr("Value"))}</th></tr></thead><tbody>`;
    rows.forEach(([label, value]) => {
        html += `<tr><td>${esc(tr(label))}</td><td class="slug-access-status-number">${esc(typeof value === "string" ? value : Number(value || 0).toLocaleString())}</td></tr>`;
    });
    html += `<tr><td>${esc(tr("Estimated Cost"))}</td><td class="slug-access-status-number">${esc(costText)}</td></tr>`;
    html += "</tbody></table></div>";

    const models = Array.isArray(data.models) ? data.models : [];
    if (models.length) {
        const deleteHeader = `<th>${esc(tr("Actions"))}</th>`;
        html += `<div class="slug-access-status-section"><h4>${esc(tr("By model"))}</h4><table class="usage-cc-table slug-access-model-table"><thead><tr><th>${esc(tr("Model"))}</th><th>${esc(tr("Input"))}</th><th>${esc(tr("Cache Read"))}</th><th>${esc(tr("Input Cache %"))}</th><th>${esc(tr("Output"))}</th><th>${esc(tr("Cache Create"))}</th><th>${esc(tr("Total Tokens"))}</th><th>${esc(tr("Calls"))}</th><th>${esc(tr("Cost"))}</th>${deleteHeader}</tr></thead><tbody>`;
        models.forEach((model, index) => {
            const input = num(model.prompt_tokens);
            const output = num(model.completion_tokens);
            const cached = num(model.cached_tokens);
            const total = model.total_tokens != null ? num(model.total_tokens) : input + output;
            const modelCost = model.estimated_cost != null ? `${model.currency || data.currency || "USD"} ${Number(model.estimated_cost).toFixed(6)}` : "—";
            const deleteButton = `<button type="button" class="site-usage-model-delete" data-model-index="${index}" title="${esc(tr("Delete usage cell"))}" aria-label="${esc(tr("Delete usage cell"))}">×</button>`;
            html += `<tr><td>${esc(model.model || "unknown")}</td><td class="slug-access-status-number">${input.toLocaleString()}</td><td class="slug-access-status-number">${cached.toLocaleString()}</td><td class="slug-access-status-number">${cachePercent(input, cached)}</td><td class="slug-access-status-number">${output.toLocaleString()}</td><td class="slug-access-status-number">${num(model.cache_creation_tokens).toLocaleString()}</td><td class="slug-access-status-number">${total.toLocaleString()}</td><td class="slug-access-status-number">${num(model.call_count).toLocaleString()}</td><td class="slug-access-status-number">${esc(modelCost)}</td><td class="site-usage-model-delete-cell">${deleteButton}</td></tr>`;
        });
        html += "</tbody></table></div>";
    }
    html += `<div class="slug-access-status-actions"><button type="button" id="slug-access-reset-stats" class="site-usage-reset">${esc(tr("Reset"))}</button></div>`;
    return html;
}

function renderSlugUnrestrictedScopes() {
    if (!slugAccessDraft) return;
    const data = slugAccessDraft.data;
    const root = document.getElementById("slug-unrestricted-scopes");
    if (!root) return;
    if (data.can_manage_unrestricted_scopes !== true) {
        root.innerHTML = "";
        return;
    }
    const labels = {
        files: tr("Files"),
        bash: tr("Bash"),
        git: tr("Git"),
        lua: tr("Lua runtime"),
        ssh: tr("SSH --delete"),
    };
    const descriptions = {
        files: tr("Allow file tools to use host paths outside this slug workspace."),
        bash: tr("Allow bash to use unrestricted host paths and shell syntax."),
        git: tr("Allow dangerous Git operations for this slug."),
        lua: tr("Allow site Lua to use host os, io, lfs, and process functions."),
        ssh: tr("Allow ssh_sync to delete remote files not present in the local source."),
    };
    const scopes = data.unrestricted_scopes || {};
    const names = Array.isArray(data.unrestricted_scope_names) ? data.unrestricted_scope_names : Object.keys(labels);
    const disabled = data.global_unrestricted === true;
    root.innerHTML = `<section class="slug-unrestricted-scope-section"><strong>${esc(tr("Unrestricted scopes"))}</strong><span class="hint">${esc(disabled ? tr("Global unrestricted mode is active; these saved slug settings are currently overridden.") : tr("Enable only the unrestricted capabilities required by this slug."))}</span><div class="slug-unrestricted-scope-list">${names.map((name) => `<label class="slug-unrestricted-scope-row"><input type="checkbox" data-unrestricted-scope="${esc(name)}"${scopes[name] ? " checked" : ""}${disabled ? " disabled" : ""}><span><strong>${esc(labels[name] || name)}</strong><small>${esc(descriptions[name] || "")}</small></span></label>`).join("")}</div></section>`;
}

function syncSlugAccessDraftFromDom() {
    if (!slugAccessDraft || !slugAccessDraft.data) return;
    const data = slugAccessDraft.data;
    ["api_tokens", "mcp_servers", "service_connections", "skills"].forEach((key) => {
        if (!Array.isArray(data[key])) return;
        data[key].forEach((item, index) => {
            const input = document.querySelector(`[data-access-key="${key}"][data-access-index="${index}"]`);
            if (input) item.allowed = !!input.checked;
        });
    });
    if (data.can_manage_unrestricted_scopes === true && data.global_unrestricted !== true) {
        if (!data.unrestricted_scopes || typeof data.unrestricted_scopes !== "object") data.unrestricted_scopes = {};
        for (const name of (data.unrestricted_scope_names || ["files", "bash", "git", "lua", "ssh"])) {
            const input = document.querySelector(`[data-unrestricted-scope="${name}"]`);
            if (input) data.unrestricted_scopes[name] = !!input.checked;
        }
    }
}

function renderSlugAccessTab(key) {
    if (!slugAccessDraft) return;
    const data = slugAccessDraft.data;
    renderSlugUnrestrictedScopes();
    const body = document.getElementById("slug-access-body");
    const editableRoot = data.can_manage_root_resources === true;
    const visibleTabs = editableRoot
        ? ["api_tokens", "mcp_servers", "service_connections", "skills", "status"]
        : ["api_tokens", "skills", "status"];
    const activeKey = visibleTabs.includes(key) ? key : "api_tokens";
    document.querySelectorAll(".slug-access-tab").forEach((tab) => {
        tab.classList.toggle("hidden", !visibleTabs.includes(tab.dataset.accessTab));
    });
    const panels = visibleTabs.map((panelKey) => { 
        let content;
        if (panelKey === "status") {
            content = renderSiteStatusTable(siteAgentStatsCache);
        } else {
            const editable = panelKey === "api_tokens" || panelKey === "skills" || editableRoot;
            const note = panelKey === "api_tokens"
                ? `<p class="hint slug-access-panel-note">${esc(tr("Checked API tokens can access this site. Unchecked tokens cannot access this site."))}</p>`
                : panelKey === "mcp_servers"
                    ? `<p class="hint slug-access-panel-note">${esc(tr("Checked MCP servers can be used by this site. Unchecked servers cannot be used by this site."))}</p>`
                    : panelKey === "service_connections"
                        ? `<p class="hint slug-access-panel-note">${esc(tr("Checked service connections can be used by this site. Unchecked connections cannot be used by this site."))}</p>`
                        : panelKey === "skills"
                            ? `<p class="hint slug-access-panel-note">${esc(tr("Checked skills are automatically pre-injected into new conversations. Unchecked skills can still be referenced manually with /skill-name."))}</p>`
                            : "";
            content = note + slugAccessSection("", data[panelKey], panelKey, editable);
        }
        return `<div class="slug-access-panel${panelKey === activeKey ? " active" : ""}" data-access-panel="${panelKey}">${content}</div>`;
    }).join("");
    const hostNote = slugAccessDraft.proxy
        ? `<p class="hint">${esc(tr("API tokens control remote access. Skills and execution permissions are saved on the client host."))}</p>`
        : "";
    body.innerHTML = hostNote + panels;
    document.querySelectorAll(".slug-access-tab").forEach((tab) => {
        const selected = tab.dataset.accessTab === activeKey;
        tab.classList.toggle("active", selected);
        tab.setAttribute("aria-selected", selected ? "true" : "false");
    });
    const reset = document.getElementById("slug-access-reset-stats");
    if (reset) reset.onclick = resetSiteAgentStats;
    document.querySelectorAll(".site-usage-model-delete").forEach((button) => {
        button.onclick = () => deleteSiteAgentModelStats(Number(button.dataset.modelIndex));
    });
}

document.querySelectorAll(".slug-access-tab").forEach((tab) => {
    tab.onclick = () => {
        const key = tab.dataset.accessTab;
        syncSlugAccessDraftFromDom();
        if (slugAccessDraft) rememberSlugAccessTab(slugAccessDraft.slug, key);
        if (key === "status" && slugAccessDraft && !siteAgentStatsCache) {
            loadSiteAgentStats(slugAccessDraft.slug).then(() => renderSlugAccessTab("status")).catch(() => renderSlugAccessTab("status"));
        } else {
            renderSlugAccessTab(key);
        }
    };
});

async function openSlugAccess(site) {
    if (!site || !site.slug) return;
    const dialog = document.getElementById("dialog-slug-access");
    const body = document.getElementById("slug-access-body");
    const title = document.getElementById("slug-access-title");
    if (!dialog || !body) return;
    title.textContent = tr("Permission and status") + " — /" + site.slug;
    body.innerHTML = `<p class="hint">${esc(tr("Loading…"))}</p>`;
    siteAgentStatsCache = null;
    try {
        const isProxy = site.kind === "proxy" || site.kind === "remote_hands";
        const [remoteAccess, clientAccess] = await Promise.all([
            api("GET", "/slugs/" + encodeURIComponent(site.slug) + "/access"),
            isProxy ? api("GET", "/sites/" + encodeURIComponent(site.slug) + "/execution-access") : Promise.resolve(null),
            loadSiteAgentStats(site.slug),
        ]);
        const data = clientAccess ? { ...clientAccess, api_tokens: remoteAccess.api_tokens, can_manage_tokens: remoteAccess.can_manage_tokens } : remoteAccess;
        slugAccessDraft = { slug: site.slug, data, proxy: isProxy };
        const rememberedTab = getRememberedSlugAccessTab(site.slug);
        renderSlugAccessTab(rememberedTab);
        if (window.LuanI18n && typeof LuanI18n.apply === "function") LuanI18n.apply(dialog);
        dialog.showModal();
        const activeTab = dialog.querySelector(`.slug-access-tab[data-access-tab="${rememberedTab}"]`);
        if (activeTab && !activeTab.classList.contains("hidden")) activeTab.focus();
    } catch (err) {
        // The dialog is not open yet; nothing to anchor an inline message to.
        showToast(err.message || String(err), "error");
    }
}

async function saveSlugAccess() {
    if (!slugAccessDraft) return;
    syncSlugAccessDraftFromDom();
    const data = slugAccessDraft.data;
    const collect = (key) => (Array.isArray(data[key]) ? data[key] : []).map((item, index) => {
        const input = document.querySelector(`[data-access-key="${key}"][data-access-index="${index}"]`);
        const out = { allowed: !!(input && input.checked) };
        if (key === "api_tokens") out.id = item.id;
        else if (key === "mcp_servers") out.name = item.name;
        else if (key === "skills") out.path = item.path;
        else out.id = item.id;
        return out;
    });
    const payload = { api_tokens: collect("api_tokens"), skills: collect("skills") };
    if (data.can_manage_root_resources === true) {
        payload.mcp_servers = collect("mcp_servers");
        payload.service_connections = collect("service_connections");
    }
    if (data.can_manage_unrestricted_scopes === true && data.global_unrestricted !== true) {
        const scopes = {};
        for (const name of (data.unrestricted_scope_names || ["files", "bash", "git", "lua", "ssh"])) {
            const input = document.querySelector(`[data-unrestricted-scope="${name}"]`);
            scopes[name] = !!(input && input.checked);
        }
        payload.unrestricted_scopes = scopes;
    }
    try {
        if (slugAccessDraft.proxy) {
            const clientPayload = { ...payload };
            delete clientPayload.api_tokens;
            await api("PUT", "/sites/" + encodeURIComponent(slugAccessDraft.slug) + "/execution-access", clientPayload);
            await api("PUT", "/slugs/" + encodeURIComponent(slugAccessDraft.slug) + "/access", { api_tokens: payload.api_tokens });
        } else {
            await api("PUT", "/slugs/" + encodeURIComponent(slugAccessDraft.slug) + "/access", payload);
        }
        document.getElementById("dialog-slug-access").close();
        showToast(tr("Access saved"), "success");
    } catch (err) {
        showInlineMessage(document.getElementById("slug-access-body"), tr("Save failed") + ": " + (err.message || String(err)), "error");
    }
}

document.getElementById("btn-slug-access-cancel").onclick = (event) => {
    event.preventDefault();
    event.stopPropagation();
    const dialog = document.getElementById("dialog-slug-access");
    if (dialog && dialog.open) dialog.close();
};
document.getElementById("btn-slug-access-save").onclick = saveSlugAccess;

function showSiteSidebarCtxMenu(x, y, items) {
    hideSiteSidebarCtxMenu();
    const menu = document.createElement("div");
    menu.className = "site-ctx-menu";
    items.forEach((it) => {
        if (it === "—") {
            const sep = document.createElement("div");
            sep.className = "site-ctx-sep";
            menu.appendChild(sep);
            return;
        }
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "site-ctx-item" + (it.danger ? " danger" : "");
        btn.textContent = it.label;
        btn.onclick = (e) => {
            e.preventDefault();
            e.stopPropagation();
            hideSiteSidebarCtxMenu();
            try { it.onClick(); } catch (err) { console.warn(err); }
        };
        menu.appendChild(btn);
    });
    document.body.appendChild(menu);
    // Keep inside viewport
    const rect = menu.getBoundingClientRect();
    let left = x, top = y;
    if (left + rect.width > window.innerWidth - 4) left = Math.max(4, window.innerWidth - rect.width - 4);
    if (top + rect.height > window.innerHeight - 4) top = Math.max(4, window.innerHeight - rect.height - 4);
    menu.style.left = left + "px";
    menu.style.top = top + "px";
    siteSidebarCtxMenu = menu;
}

function buildSiteItemEl(site) {
    const li = document.createElement("li");
    li.className = "site-item";
    const isProxy = (site.kind || "local") === "proxy" || site.kind === "remote_hands";
    const bindingStatus = site.binding_status || (isProxy ? "active" : "");
    const isDeactivated = isProxy && bindingStatus === "deactivated";
    const localBinding = !isProxy ? loadRhBinding(site.slug) : null;
    const isBoundLocal = !!(localBinding && localBinding.device_token);
    if (isProxy) {
        li.classList.add("site-proxy");
        if (site.online) li.classList.add("site-proxy-online");
        if (isDeactivated) li.classList.add("site-proxy-deactivated");
    } else if (isBoundLocal) {
        li.classList.add("site-local-bound");
    }
    const initial = (site.name || site.slug || "?").trim().charAt(0) || "?";
    let nameText = site.name;
    if (isDeactivated) {
        nameText = `${site.name} (${tr("disconnected")})`;
    }
    li.innerHTML = `<span class="drag-handle" title="Drag to reorder" draggable="false">⋮⋮</span><span class="initial" title="${esc(site.name)} (/${esc(site.slug)})">${esc(initial)}</span><span class="name">${esc(nameText)}</span><span class="slug">/${esc(site.slug)}</span><span class="site-status-dot hidden" aria-hidden="true"></span>`;
    li.dataset.slug = site.slug;
    li.dataset.kind = "site";
    if (isProxy) li.dataset.siteKind = "proxy";
    if (isDeactivated) li.dataset.bindingStatus = "deactivated";
    li.draggable = true;
    let title = site.name + " (/" + site.slug + ")";
    if (isProxy) {
        if (isDeactivated) title += " · " + tr("disconnected");
        else title += site.online ? " · online" : " · offline";
        if (site.local_slug) title += " → " + site.local_slug;
    } else if (isBoundLocal) {
        title += " · " + tr("bound");
        if (localBinding.remote_slug) {
            title += " → " + localBinding.remote_slug;
        }
    }
    li.title = title;
    if (currentSite && currentSite.slug === site.slug) li.classList.add("active");
    applySiteStatusDot(li, site.slug);
    li.onclick = (e) => {
        if (li.classList.contains("dragging") || li._suppressClick) return;
        if (e.target.closest(".drag-handle")) return;
        selectSite(site);
    };
    li.addEventListener("contextmenu", async (e) => {
        e.preventDefault();
        e.stopPropagation();
        const items = [
            "—",
            {
                label: tr("Move to…"),
                onClick: async () => {
                    await moveSiteToFolderPrompt(site.slug);
                },
            },
            {
                label: tr("Remove from folder"),
                onClick: () => {
                    moveSiteToRoot(site.slug);
                    renderSiteList();
                    persistSiteOrder();
                },
            },
        ];
        if (!isProxy) {
            items.push("—");
            items.push({
                label: tr("Connect to remote…"),
                onClick: () => { startRemoteHandsBind(site); },
            });
            const rh = loadRhBinding(site.slug);
            if (rh && rh.device_token) {
                // Check worker running state to decide Pause vs Resume.
                let workerRunning = false;
                try {
                    const ws = await api("GET", "/remote-hands/worker/status?slug=" + encodeURIComponent(site.slug));
                    workerRunning = !!(ws && ws.running);
                } catch {}
                if (workerRunning) {
                    items.push({
                        label: tr("Pause connection to remote"),
                        onClick: async () => {
                            try {
                                await api("POST", "/remote-hands/worker/stop", { local_slug: site.slug });
                                showToast(tr("Paused connection to remote"));
                            } catch (err) {
                                showToast(err.message || String(err));
                            }
                        },
                    });
                } else {
                    items.push({
                        label: tr("Resume connection to remote"),
                        onClick: async () => {
                            try {
                                await api("POST", "/remote-hands/worker/start", {
                                    local_slug: rh.local_slug || site.slug,
                                    remote_base_url: rh.remote_base_url,
                                    remote_slug: rh.remote_slug,
                                    device_token: rh.device_token,
                                    binding_id: rh.binding_id,
                                });
                                showToast(tr("Resumed connection to remote"));
                            } catch (err) {
                                showToast(err.message || String(err));
                            }
                        },
                    });
                }
                items.push({
                    label: tr("Disconnect from remote…"),
                    onClick: async () => {
                        const go = await confirmModal(
                            tr("Disconnect this site from remote? The remote binding and local token will be revoked."),
                            { title: tr("Disconnect from remote"), okLabel: tr("Disconnect") }
                        );
                        if (!go) return;
                        try {
                            await api("POST", "/remote-hands/client/unbind", { local_slug: site.slug });
                            clearRhBinding(site.slug);
                            showToast(tr("Disconnected from remote"));
                            await loadSites();
                        } catch (err) {
                            showToast(err.message || String(err));
                        }
                    },
                });
            }
        } else {
            items.push("—");
            if (!isDeactivated) {
                items.push({
                    label: tr("Disconnect remote…"),
                    onClick: async () => {
                        const go = await confirmModal(
                            tr("Unbind this proxy slug? The client device token will be revoked."),
                            { title: tr("Disconnect remote"), okLabel: tr("Disconnect") }
                        );
                        if (!go) return;
                        try {
                            await api("POST", "/remote-hands/unbind", { remote_slug: site.slug });
                            if (site.local_slug) {
                                clearRhBinding(site.local_slug);
                            }
                            showToast(tr("Disconnected") + ": " + site.slug);
                            await loadSites();
                        } catch (err) {
                            showToast(err.message || String(err));
                        }
                    },
                });
            }
            items.push({
                label: tr("Delete proxy entry…"),
                onClick: async () => {
                    const go = await confirmModal(
                        tr("Permanently delete this proxy entry? This cannot be undone."),
                        { title: tr("Delete proxy"), okLabel: tr("Delete") }
                    );
                    if (!go) return;
                    try {
                        await api("DELETE", "/sites/" + site.slug);
                        showToast(tr("Deleted") + ": " + site.slug);
                        if (currentSite && currentSite.slug === site.slug) {
                            currentSite = null;
                            document.getElementById("site-view").classList.add("hidden");
                            document.getElementById("empty-state").classList.remove("hidden");
                        }
                        await loadSites();
                    } catch (err) {
                        showToast(err.message || String(err));
                    }
                },
            });
        }
        showSiteSidebarCtxMenu(e.clientX, e.clientY, items);
    });
    return li;
}

function buildFolderEl(folder) {
    const li = document.createElement("li");
    li.className = "site-folder" + (folder.collapsed ? " collapsed" : "");
    li.dataset.kind = "folder";
    li.dataset.folderId = folder.id;
    li.draggable = true;
    const kids = (siteSidebar.children && siteSidebar.children[folder.id]) || [];

    const handle = document.createElement("span");
    handle.className = "drag-handle";
    handle.title = "Drag to reorder";
    handle.draggable = false;
    handle.textContent = "⋮⋮";

    const toggle = document.createElement("button");
    toggle.type = "button";
    toggle.className = "folder-toggle";
    toggle.setAttribute("aria-label", "Toggle folder");
    toggle.title = tr("Toggle folder");
    toggle.textContent = folder.collapsed ? "▸" : "▾";

    const icon = document.createElement("span");
    icon.className = "folder-icon";
    icon.setAttribute("aria-hidden", "true");
    icon.textContent = "📁";

    const nameEl = document.createElement("span");
    nameEl.className = "folder-name";
    nameEl.textContent = folder.name;

    const countEl = document.createElement("span");
    countEl.className = "folder-count";
    countEl.textContent = String(kids.length);

    const statusDot = document.createElement("span");
    statusDot.className = "site-status-dot hidden";
    statusDot.setAttribute("aria-hidden", "true");

    li.appendChild(handle);
    li.appendChild(toggle);
    li.appendChild(icon);
    li.appendChild(nameEl);
    li.appendChild(countEl);
    li.appendChild(statusDot);
    li.title = folder.name;
    applyFolderStatusDot(li, folder.id);

    toggle.onclick = (e) => {
        e.preventDefault();
        e.stopPropagation();
        folder.collapsed = !folder.collapsed;
        li.classList.toggle("collapsed", folder.collapsed);
        toggle.textContent = folder.collapsed ? "▸" : "▾";
        toggleFolderChildrenVisibility(folder.id, !folder.collapsed);
        applyFolderStatusDot(li, folder.id);
        persistSiteOrder(); // save collapsed state
    };
    li.onclick = (e) => {
        if (li.classList.contains("dragging") || li._suppressClick) return;
        if (e.target.closest(".drag-handle") || e.target.closest(".folder-toggle")) return;
        toggle.click();
    };
    li.addEventListener("contextmenu", (e) => {
        e.preventDefault();
        e.stopPropagation();
        showSiteSidebarCtxMenu(e.clientX, e.clientY, [
            {
                label: tr("Rename folder"),
                onClick: async () => {
                    const name = await promptModal(tr("Folder name"), { title: tr("Rename folder"), value: folder.name, okLabel: tr("Save") });
                    if (!name) return;
                    folder.name = name.slice(0, 64);
                    renderSiteList();
                    persistSiteOrder();
                },
            },
            {
                label: tr("Delete folder"),
                danger: true,
                onClick: async () => {
                    if (!await confirmModal(tr("Delete this folder? Sites inside will move to the top level."), { title: tr("Delete folder"), okLabel: tr("Delete"), danger: true })) return;
                    deleteFolder(folder.id);
                    renderSiteList();
                    persistSiteOrder();
                },
            },
        ]);
    });
    return li;
}

function toggleFolderChildrenVisibility(folderId, visible) {
    const list = document.getElementById("site-list");
    if (!list) return;
    list.querySelectorAll(`li.site-item[data-folder-id="${CSS.escape ? CSS.escape(folderId) : folderId}"]`).forEach((el) => {
        el.classList.toggle("folder-child-hidden", !visible);
    });
}

function moveSiteToRoot(slug) {
    if (!slug) return;
    // Remove from children
    if (siteSidebar.children) {
        for (const fid of Object.keys(siteSidebar.children)) {
            siteSidebar.children[fid] = (siteSidebar.children[fid] || []).filter((s) => s !== slug);
        }
    }
    // Ensure in root (keep relative position: append if missing)
    const inRoot = (siteSidebar.root || []).some((it) => it.type === "site" && it.slug === slug);
    if (!inRoot) siteSidebar.root.push({ type: "site", slug });
}

function moveSiteIntoFolder(slug, folderId, beforeSlug, opts) {
    if (!slug || !folderId) return;
    // Remove from root and all folders
    siteSidebar.root = (siteSidebar.root || []).filter((it) => !(it.type === "site" && it.slug === slug));
    if (!siteSidebar.children) siteSidebar.children = {};
    for (const fid of Object.keys(siteSidebar.children)) {
        siteSidebar.children[fid] = (siteSidebar.children[fid] || []).filter((s) => s !== slug);
    }
    if (!siteSidebar.children[folderId]) siteSidebar.children[folderId] = [];
    const arr = siteSidebar.children[folderId];
    if (beforeSlug) {
        const idx = arr.indexOf(beforeSlug);
        if (idx >= 0) arr.splice(idx, 0, slug);
        else arr.push(slug);
    } else {
        arr.push(slug);
    }
    // Context-menu "Move to…" expands so the user can see the result; drag-drop keeps collapse state.
    if (!opts || opts.expand !== false) {
        const folder = (siteSidebar.folders || []).find((f) => f.id === folderId);
        if (folder) folder.collapsed = false;
    }
}

async function moveSiteToFolderPrompt(slug) {
    const folders = siteSidebar.folders || [];
    if (folders.length === 0) {
        showToast(tr("No folders yet — create one first"));
        return;
    }
    // Simple chooser dialog
    return new Promise((resolve) => {
        const dlg = document.createElement("dialog");
        dlg.className = "confirm-modal";
        dlg.style.cssText = "padding:0;border:1px solid #ccc;border-radius:6px;min-width:320px;max-width:480px;box-shadow:0 4px 20px rgba(0,0,0,0.15);";
        const head = document.createElement("div");
        head.style.cssText = "padding:14px 18px;border-bottom:1px solid #eee;font-weight:600;font-size:14px;";
        head.textContent = tr("Move to folder");
        const body = document.createElement("div");
        body.style.cssText = "padding:18px;font-size:13px;";
        const select = document.createElement("select");
        select.className = "move-folder-select";
        select.style.cssText = "width:100%;padding:8px;border:1px solid #ccc;border-radius:4px;font-size:13px;";
        const topOpt = document.createElement("option");
        topOpt.value = "";
        topOpt.textContent = tr("(Top level)");
        select.appendChild(topOpt);
        folders.forEach((f) => {
            const opt = document.createElement("option");
            opt.value = f.id;
            opt.textContent = f.name;
            select.appendChild(opt);
        });
        body.appendChild(select);
        const actions = document.createElement("div");
        actions.style.cssText = "padding:10px 14px;border-top:1px solid #eee;display:flex;justify-content:flex-end;gap:8px;background:#fafafa;";
        const cancelBtn = document.createElement("button");
        cancelBtn.type = "button";
        cancelBtn.className = "move-cancel";
        cancelBtn.style.cssText = "padding:6px 14px;border:1px solid #ccc;background:#fff;border-radius:4px;cursor:pointer;font-size:13px;";
        cancelBtn.textContent = tr("Cancel");
        const okBtn = document.createElement("button");
        okBtn.type = "button";
        okBtn.className = "move-ok";
        okBtn.style.cssText = "padding:6px 14px;border:0;background:#0066cc;color:#fff;border-radius:4px;cursor:pointer;font-size:13px;";
        okBtn.textContent = tr("Move");
        actions.appendChild(cancelBtn);
        actions.appendChild(okBtn);
        dlg.appendChild(head);
        dlg.appendChild(body);
        dlg.appendChild(actions);
        document.body.appendChild(dlg);
        let done = false;
        const finish = (v) => {
            if (done) return;
            done = true;
            try { dlg.close(); } catch {}
            dlg.remove();
            resolve(v);
        };
        cancelBtn.onclick = () => finish(null);
        okBtn.onclick = () => {
            const fid = select.value;
            if (!fid) moveSiteToRoot(slug);
            else moveSiteIntoFolder(slug, fid);
            renderSiteList();
            persistSiteOrder();
            finish(true);
        };
        dlg.addEventListener("cancel", (e) => { e.preventDefault(); finish(null); });
        dlg.showModal();
    });
}

function deleteFolder(folderId) {
    if (!folderId) return;
    const kids = (siteSidebar.children && siteSidebar.children[folderId]) || [];
    // Place children at the folder's position in root
    const newRoot = [];
    for (const item of (siteSidebar.root || [])) {
        if (item.type === "folder" && item.id === folderId) {
            for (const slug of kids) newRoot.push({ type: "site", slug });
        } else {
            newRoot.push(item);
        }
    }
    siteSidebar.root = newRoot;
    siteSidebar.folders = (siteSidebar.folders || []).filter((f) => f.id !== folderId);
    if (siteSidebar.children) delete siteSidebar.children[folderId];
}

async function createSiteFolder() {
    const name = await promptModal(tr("Folder name"), {
        title: tr("New folder"),
        placeholder: tr("e.g. Work, Personal"),
        okLabel: tr("Create"),
    });
    if (!name) return;
    const id = newFolderId();
    if (!siteSidebar.folders) siteSidebar.folders = [];
    if (!siteSidebar.children) siteSidebar.children = {};
    if (!siteSidebar.root) siteSidebar.root = [];
    siteSidebar.folders.push({ id, name: name.slice(0, 64), collapsed: false });
    siteSidebar.children[id] = [];
    // Insert at top of root for visibility
    siteSidebar.root.unshift({ type: "folder", id });
    renderSiteList();
    persistSiteOrder();
}

function siteMatchesListFilter(slug) {
    if (siteListFilter === "activity") return siteChatUnread.has(slug) || siteChatRunning.has(slug);
    if (siteListFilter === "recent") {
        const ts = recentSiteTimes.get(slug), now = Date.now() / 1000;
        return Number.isFinite(ts) && ts > now - RECENT_SITE_WINDOW && ts <= now;
    }
    return true;
}

function updateSiteListFilterControls() {
    document.querySelectorAll(".sidebar-site-filter-btn").forEach((button) => {
        const active = button.dataset.siteFilter === siteListFilter;
        button.classList.toggle("active", active);
        button.setAttribute("aria-pressed", active ? "true" : "false");
    });
}

function setSiteListFilter(filter) {
    if (!["all", "activity", "recent"].includes(filter)) return;
    siteListFilter = filter;
    try { localStorage.setItem("site_list_filter", filter); } catch {}
    updateSiteListFilterControls();
    syncRecentSiteRefresh();
    renderSiteList();
}

document.querySelectorAll(".sidebar-site-filter-btn").forEach((button) => {
    button.setAttribute("aria-pressed", button.dataset.siteFilter === siteListFilter ? "true" : "false");
    button.onclick = () => setSiteListFilter(button.dataset.siteFilter);
});
updateSiteListFilterControls();

function renderSiteList() {
    const list = document.getElementById("site-list");
    if (!list) return;
    const bySlug = {};
    allSitesCache.forEach((s) => { bySlug[s.slug] = s; });
    const foldersById = {};
    (siteSidebar.folders || []).forEach((f) => { foldersById[f.id] = f; });

    list.innerHTML = "";
    let visibleCount = 0;
    for (const item of (siteSidebar.root || [])) {
        if (item.type === "folder" && item.id && foldersById[item.id]) {
            const folder = foldersById[item.id];
            const kids = (siteSidebar.children && siteSidebar.children[folder.id]) || [];
            const visibleKids = kids.filter((slug) => bySlug[slug] && siteMatchesListFilter(slug));
            if (siteListFilter !== "all" && visibleKids.length === 0) continue;
            list.appendChild(buildFolderEl(folder));
            for (const slug of visibleKids) {
                const site = bySlug[slug];
                const li = buildSiteItemEl(site);
                li.dataset.folderId = folder.id;
                li.classList.add("in-folder");
                if (folder.collapsed) li.classList.add("folder-child-hidden");
                list.appendChild(li);
                visibleCount++;
            }
        } else if (item.type === "site" && item.slug && bySlug[item.slug] && siteMatchesListFilter(item.slug)) {
            list.appendChild(buildSiteItemEl(bySlug[item.slug]));
            visibleCount++;
        }
    }
    // Safety: any site not rendered (shouldn't happen after normalize) — append
    const rendered = new Set([...list.querySelectorAll("li.site-item")].map((li) => li.dataset.slug));
    for (const s of allSitesCache) {
        if (!rendered.has(s.slug) && siteMatchesListFilter(s.slug)) {
            list.appendChild(buildSiteItemEl(s));
            visibleCount++;
        }
    }
    if (siteListFilter !== "all" && visibleCount === 0) {
        const empty = document.createElement("li");
        empty.className = "sidebar-site-filter-empty";
        empty.textContent = siteListFilter === "activity" ? tr("No unread or running sites")
            : tr("No conversations in the last 24 hours");
        list.appendChild(empty);
    }
    setupSiteListDnD(list);
}

async function loadSites() {
    const [sites, prefs] = await Promise.all([
        api("GET", "/sites"),
        api("GET", "/user/prefs").catch(() => ({})),
    ]);
    allSitesCache = Array.isArray(sites) ? sites.slice() : [];
    if (typeof refreshLuaConsoleSites === "function") refreshLuaConsoleSites();
    siteSidebar = normalizeSidebar(prefs && prefs.site_sidebar, allSitesCache);
    ensureSitesInSidebar(allSitesCache);
    renderSiteList();
    // Sync keyboard prefs from server to localStorage on load.
    if (prefs && prefs.chat_send_key) localStorage.setItem("chat_send_key", prefs.chat_send_key);
    if (prefs && prefs.keybindings) {
        try { localStorage.setItem("luan_keybindings", JSON.stringify(prefs.keybindings)); } catch (e) {}
        if (typeof LuanKeybindings !== "undefined" && _kbHandle && _kbHandle.reload) _kbHandle.reload();
    }
}

function setupSiteListDnD(list) {
    if (list._dndBound) return;
    list._dndBound = true;

    list.addEventListener("dragstart", (e) => {
        const li = e.target.closest("li");
        if (!li || !list.contains(li)) return;
        // Don't start drag from interactive controls
        if (e.target.closest("button")) return;
        li.classList.add("dragging");
        e.dataTransfer.effectAllowed = "move";
        // Browser drag ghost is a bitmap snapshot. Clone with the same box size and
        // two-line site layout (name + slug) so it doesn't collapse to one line.
        try {
            const ghost = li.cloneNode(true);
            ghost.classList.remove("dragging", "active", "folder-child-hidden");
            ghost.classList.add("site-drag-ghost");
            const w = Math.max(li.offsetWidth, 120);
            const h = Math.max(li.offsetHeight, 36);
            ghost.style.cssText = [
                "position:fixed",
                "top:0",
                "left:-10000px",
                "width:" + w + "px",
                "height:" + h + "px",
                "box-sizing:border-box",
                "padding:10px 12px",
                "margin:0",
                "opacity:0.55",
                "pointer-events:none",
                "background:rgba(69,71,90,0.75)",
                "border-radius:6px",
                "color:#cdd6f4",
                "font-size:14px",
                "line-height:1.3",
                "overflow:hidden",
                "list-style:none",
                "z-index:99999",
            ].join(";");
            const gName = ghost.querySelector(".name");
            const gSlug = ghost.querySelector(".slug");
            if (gName) {
                gName.style.display = "block";
                gName.style.overflow = "hidden";
                gName.style.textOverflow = "ellipsis";
                gName.style.whiteSpace = "nowrap";
            }
            if (gSlug) {
                gSlug.style.display = "block";
                gSlug.style.fontSize = "11px";
                gSlug.style.color = "#6c7086";
                gSlug.style.marginTop = "2px";
            }
            const gInit = ghost.querySelector(".initial");
            if (gInit) gInit.style.display = "none";
            const gDot = ghost.querySelector(".site-status-dot");
            if (gDot) gDot.style.display = "none";
            const gHandle = ghost.querySelector(".drag-handle");
            if (gHandle) gHandle.style.display = "none";
            document.body.appendChild(ghost);
            // Force layout before capture
            void ghost.offsetHeight;
            const rect = li.getBoundingClientRect();
            e.dataTransfer.setDragImage(ghost, Math.min(e.clientX - rect.left, w - 4), Math.min(e.clientY - rect.top, h - 4));
            setTimeout(() => { try { ghost.remove(); } catch (_) {} }, 0);
        } catch (_) {
            try {
                const img = new Image();
                img.src = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";
                e.dataTransfer.setDragImage(img, 0, 0);
            } catch (__) {}
        }
        const kind = li.dataset.kind || "site";
        // When dragging a folder, hide its children temporarily and remember them
        if (kind === "folder") {
            const fid = li.dataset.folderId;
            const escFid = (typeof CSS !== "undefined" && CSS.escape) ? CSS.escape(fid) : String(fid).replace(/"/g, '\\"');
            li._dragChildren = [...list.querySelectorAll(`li.site-item[data-folder-id="${escFid}"]`)];
            li._dragChildren.forEach((c) => {
                c.classList.add("folder-child-hidden");
                c.classList.add("dragging-with-folder");
            });
        }
        // Keep site folder membership during drag; dragover updates it based on drop position.
        const payload = kind === "folder"
            ? JSON.stringify({ kind: "folder", id: li.dataset.folderId })
            : JSON.stringify({ kind: "site", slug: li.dataset.slug, folderId: li.dataset.folderId || "" });
        try {
            e.dataTransfer.setData("text/plain", payload);
            e.dataTransfer.setData("application/x-luan-site", payload);
        } catch (_) {}
        li._suppressClick = false;
        hideSiteSidebarCtxMenu();
    });

    list.addEventListener("dragend", (e) => {
        const li = e.target.closest("li");
        // Some browsers skip drop; honor nest highlight here so membership is correct.
        const overFolder = list.querySelector("li.site-folder.drag-over-folder");
        if (li && li.dataset.kind === "site" && overFolder) {
            const fid = overFolder.dataset.folderId;
            li.dataset.folderId = fid;
            li.classList.add("in-folder");
            let insertAfter = overFolder;
            let n = overFolder.nextElementSibling;
            while (n && n !== li && n.dataset.kind === "site" && n.dataset.folderId === fid) {
                insertAfter = n;
                n = n.nextElementSibling;
            }
            if (insertAfter.nextSibling) list.insertBefore(li, insertAfter.nextSibling);
            else list.appendChild(li);
            const folder = (siteSidebar.folders || []).find((f) => f.id === fid);
            const collapsed = folder ? !!folder.collapsed : overFolder.classList.contains("collapsed");
            li.classList.toggle("folder-child-hidden", collapsed);
        }
        if (li) {
            li.classList.remove("dragging");
            li._suppressClick = true;
            setTimeout(() => { li._suppressClick = false; }, 0);
            // Re-insert folder children after the folder header at its new position
            if (li.dataset.kind === "folder" && Array.isArray(li._dragChildren)) {
                let ref = li;
                for (const c of li._dragChildren) {
                    c.classList.remove("dragging-with-folder");
                    const collapsed = li.classList.contains("collapsed");
                    c.classList.toggle("folder-child-hidden", collapsed);
                    if (ref.nextSibling) list.insertBefore(c, ref.nextSibling);
                    else list.appendChild(c);
                    ref = c;
                }
                li._dragChildren = null;
            }
        }
        list.querySelectorAll(".drag-over-folder, .drag-insert-before, .drag-insert-after").forEach((el) => {
            el.classList.remove("drag-over-folder", "drag-insert-before", "drag-insert-after");
        });
        // Rebuild model from DOM, re-render so collapsed visibility is consistent, then persist
        rebuildSidebarFromDom(list);
        renderSiteList();
        persistSiteOrder();
    });

    // Skip hidden collapsed children when reading "previous" for membership.
    function getPrevVisibleSibling(el) {
        let p = el ? el.previousElementSibling : null;
        while (p && (p.classList.contains("folder-child-hidden") || p.classList.contains("dragging-with-folder") || p === el)) {
            p = p.previousElementSibling;
        }
        return p;
    }

    // After a site is repositioned, infer folder membership from neighbors.
    // Collapsed folder: ONLY explicit drag-over-folder (pointer on the folder row) nests.
    // Sitting after a collapsed folder is always root order.
    function syncDraggingSiteFolder(dragging) {
        if (!dragging || dragging.dataset.kind !== "site") return;
        const overFolder = list.querySelector("li.site-folder.drag-over-folder");
        if (overFolder) {
            dragging.dataset.folderId = overFolder.dataset.folderId;
            dragging.classList.add("in-folder");
            return;
        }
        const prev = getPrevVisibleSibling(dragging);
        // After collapsed folder → always root (never auto-join collapsed groups)
        if (prev && prev.dataset.kind === "folder" && prev.classList.contains("collapsed")) {
            dragging.dataset.folderId = "";
            dragging.classList.remove("in-folder", "folder-child-hidden");
            return;
        }
        // After expanded folder header → first child of that folder
        if (prev && prev.dataset.kind === "folder" && !prev.classList.contains("collapsed")) {
            dragging.dataset.folderId = prev.dataset.folderId;
            dragging.classList.add("in-folder");
            dragging.classList.remove("folder-child-hidden");
            return;
        }
        // After a visible site that is already in an expanded folder → same folder
        if (
            prev && prev.dataset.kind === "site" && prev.dataset.folderId
            && prev.classList.contains("in-folder")
            && !prev.classList.contains("folder-child-hidden")
        ) {
            // Guard: if that folder is collapsed, do not join via adjacency
            const escFid = (typeof CSS !== "undefined" && CSS.escape)
                ? CSS.escape(prev.dataset.folderId)
                : String(prev.dataset.folderId).replace(/"/g, '\\"');
            const folderEl = list.querySelector(`li.site-folder[data-folder-id="${escFid}"]`);
            if (folderEl && folderEl.classList.contains("collapsed")) {
                dragging.dataset.folderId = "";
                dragging.classList.remove("in-folder", "folder-child-hidden");
                return;
            }
            dragging.dataset.folderId = prev.dataset.folderId;
            dragging.classList.add("in-folder");
            dragging.classList.remove("folder-child-hidden");
            return;
        }
        // Root
        dragging.dataset.folderId = "";
        dragging.classList.remove("in-folder", "folder-child-hidden");
    }

    list.addEventListener("dragover", (e) => {
        e.preventDefault();
        e.dataTransfer.dropEffect = "move";
        const dragging = list.querySelector("li.dragging");
        if (!dragging) return;

        list.querySelectorAll(".drag-over-folder, .drag-insert-before, .drag-insert-after").forEach((el) => {
            el.classList.remove("drag-over-folder", "drag-insert-before", "drag-insert-after");
        });

        const over = e.target.closest("li");
        // Nest only when pointer is ON a folder row (not merely after it).
        // Collapsed: only middle band; edges reorder around the folder without joining.
        // Expanded: same middle-band rule.
        if (
            dragging.dataset.kind === "site" &&
            over && over.dataset.kind === "folder" &&
            over !== dragging
        ) {
            const box = over.getBoundingClientRect();
            const rel = (e.clientY - box.top) / Math.max(box.height, 1);
            if (rel > 0.3 && rel < 0.7) {
                over.classList.add("drag-over-folder");
                dragging.dataset.folderId = over.dataset.folderId;
                dragging.classList.add("in-folder");
                return;
            }
        }

        // Reorder among visible items (skip hidden children of collapsed folders)
        const after = getSiteDragAfterElement(list, e.clientY, dragging);
        if (after == null) {
            list.appendChild(dragging);
        } else if (after !== dragging) {
            list.insertBefore(dragging, after);
        }
        syncDraggingSiteFolder(dragging);
    });

    list.addEventListener("drop", (e) => {
        e.preventDefault();
        const dragging = list.querySelector("li.dragging");
        if (!dragging) return;
        const overFolder = list.querySelector("li.site-folder.drag-over-folder");
        if (dragging.dataset.kind === "site" && overFolder) {
            const fid = overFolder.dataset.folderId;
            // Mark for rebuild: place as last child of this folder
            dragging.dataset.folderId = fid;
            dragging.classList.add("in-folder");
            // Move after last sibling of this folder (include hidden collapsed kids)
            let insertAfter = overFolder;
            let n = overFolder.nextElementSibling;
            while (n && n !== dragging && n.dataset.kind === "site" && n.dataset.folderId === fid) {
                insertAfter = n;
                n = n.nextElementSibling;
            }
            if (insertAfter.nextSibling) list.insertBefore(dragging, insertAfter.nextSibling);
            else list.appendChild(dragging);
            // Keep collapse state. If collapsed, hide the newly dropped site too —
            // previously we auto-expanded and only the new item showed (old kids stayed hidden).
            const folder = (siteSidebar.folders || []).find((f) => f.id === fid);
            const collapsed = folder ? !!folder.collapsed : overFolder.classList.contains("collapsed");
            dragging.classList.toggle("folder-child-hidden", collapsed);
            if (!collapsed) {
                toggleFolderChildrenVisibility(fid, true);
            }
        } else {
            syncDraggingSiteFolder(dragging);
        }
    });

    // Prevent click after drag on the same element.
    list.addEventListener("click", (e) => {
        const li = e.target.closest("li");
        if (li && li._suppressClick) {
            e.stopPropagation();
            e.preventDefault();
        }
    }, true);

    // Close context menu on outside click / escape
    if (!list._ctxCloseBound) {
        list._ctxCloseBound = true;
        document.addEventListener("click", () => hideSiteSidebarCtxMenu());
        document.addEventListener("keydown", (e) => {
            if (e.key === "Escape") hideSiteSidebarCtxMenu();
        });
    }
}

function getSiteDragAfterElement(container, y, dragging) {
    const els = [...container.querySelectorAll("li:not(.dragging):not(.folder-child-hidden)")];
    // When dragging a folder, skip over its own children (they move with it conceptually via rebuild)
    let closest = { offset: Number.NEGATIVE_INFINITY, element: null };
    for (const child of els) {
        if (dragging && dragging.dataset.kind === "folder" && child.dataset.folderId === dragging.dataset.folderId) {
            continue;
        }
        const box = child.getBoundingClientRect();
        const offset = y - box.top - box.height / 2;
        if (offset < 0 && offset > closest.offset) {
            closest = { offset, element: child };
        }
    }
    return closest.element;
}

// Read current visual order from DOM into siteSidebar model.
// Expanded folder: sites after header with folderId/in-folder stay as children until a root site.
// Collapsed folder: ONLY pre-existing hidden members (folder-child-hidden) stay as children.
// A visible site after a collapsed folder is always root — never auto-join collapsed groups.
function rebuildSidebarFromDom(list) {
    if (!list) list = document.getElementById("site-list");
    if (!list) return;
    const foldersById = {};
    (siteSidebar.folders || []).forEach((f) => { foldersById[f.id] = f; });

    const root = [];
    const children = {};
    for (const f of (siteSidebar.folders || [])) children[f.id] = [];

    const items = [...list.children].filter((el) => el.tagName === "LI" && !el.classList.contains("dragging-with-folder"));
    let activeFolder = null;
    let activeCollapsed = false;
    for (const el of items) {
        if (el.dataset.kind === "folder") {
            const fid = el.dataset.folderId;
            if (fid && foldersById[fid]) {
                root.push({ type: "folder", id: fid });
                activeFolder = fid;
                activeCollapsed = el.classList.contains("collapsed");
                foldersById[fid].collapsed = activeCollapsed;
            } else {
                activeFolder = null;
                activeCollapsed = false;
            }
        } else if (el.dataset.slug) {
            const slug = el.dataset.slug;
            const marked = el.dataset.folderId === activeFolder || el.classList.contains("in-folder");
            // Collapsed: only keep members that are still hidden children of this folder
            // (explicit drop-into sets folderId + folder-child-hidden). A visible site after
            // a collapsed folder must stay at root.
            const keepInCollapsed = activeCollapsed
                && marked
                && el.dataset.folderId === activeFolder
                && el.classList.contains("folder-child-hidden");
            const keepInExpanded = !activeCollapsed && marked;
            if (activeFolder && (keepInCollapsed || keepInExpanded)) {
                children[activeFolder].push(slug);
                el.dataset.folderId = activeFolder;
                el.classList.add("in-folder");
            } else {
                // After expanded folder a root site closes the group.
                // After collapsed folder keep activeFolder so later hidden kids still attach.
                if (!activeCollapsed) {
                    activeFolder = null;
                    activeCollapsed = false;
                }
                el.dataset.folderId = "";
                el.classList.remove("in-folder", "folder-child-hidden");
                root.push({ type: "site", slug });
            }
        }
    }
    siteSidebar.root = root;
    siteSidebar.children = children;
    // Refresh folder count badges without full re-render
    for (const f of (siteSidebar.folders || [])) {
        const escFid = (typeof CSS !== "undefined" && CSS.escape) ? CSS.escape(f.id) : String(f.id).replace(/"/g, '\\"');
        const badge = list.querySelector(`li.site-folder[data-folder-id="${escFid}"] .folder-count`);
        if (badge) badge.textContent = String((children[f.id] || []).length);
    }
}

async function persistSiteOrder() {
    const list = document.getElementById("site-list");
    // If called right after renderSiteList, model is already authoritative —
    // only rebuild from DOM when the list still has live drag markers.
    if (list && list.querySelector("li.dragging, li.drag-over-folder, li.dragging-with-folder")) {
        rebuildSidebarFromDom(list);
    }
    const slugs = flattenSidebarSlugs(siteSidebar);
    // Include any sites missing from model (safety)
    const seen = new Set(slugs);
    allSitesCache.forEach((s) => {
        if (s && s.slug && !seen.has(s.slug)) slugs.push(s.slug);
    });
    // Allow empty slugs when only folder layout is being saved.
    if (siteReorderTimer) clearTimeout(siteReorderTimer);
    siteReorderTimer = setTimeout(async () => {
        siteReorderTimer = null;
        try {
            await api("POST", "/sites/reorder", { slugs, sidebar: siteSidebar });
            if (slugs.length > 0) {
                const bySlug = {};
                allSitesCache.forEach((s) => { bySlug[s.slug] = s; });
                allSitesCache = slugs.map((slug, i) => {
                    const s = bySlug[slug] || { slug };
                    s.sort_order = i + 1;
                    return s;
                });
            }
        } catch (e) {
            console.warn("site reorder failed", e);
            try { await loadSites(); } catch (_) {}
        }
    }, 50);
}

function emptySiteUsageStats() {
    return {
        prompt_tokens: 0,
        completion_tokens: 0,
        total_tokens: 0,
        cached_tokens: 0,
        cache_creation_tokens: 0,
        turns: 0,
        function_calls: 0,
        call_count: 0,
        models: [],
    };
}


async function loadSiteAgentStats(slug) {
    if (!slug) {
        siteAgentStatsCache = emptySiteUsageStats();
        return siteAgentStatsCache;
    }
    try {
        const stats = await api("GET", "/sites/" + encodeURIComponent(slug) + "/agent-stats");
        if (currentSite && currentSite.slug === slug) siteAgentStatsCache = stats || emptySiteUsageStats();
        return siteAgentStatsCache;
    } catch (_) {
        if (currentSite && currentSite.slug === slug) siteAgentStatsCache = emptySiteUsageStats();
        return siteAgentStatsCache;
    }
}

async function deleteSiteAgentModelStats(modelIndex) {
    const slug = slugAccessDraft && slugAccessDraft.slug;
    const model = siteAgentStatsCache && Array.isArray(siteAgentStatsCache.models)
        ? siteAgentStatsCache.models[modelIndex]
        : null;
    if (!slug || !model || !model.model) return;
    const ok = await confirmModal(
        tr("Delete usage data for this model? This cannot be undone. If this model is currently in use, new usage data may appear after deletion; you can retry later.") + "\n" + model.model
    );
    if (!ok) return;
    try {
        await api("DELETE", "/sites/" + encodeURIComponent(slug) + "/agent-stats/model/" + encodeURIComponent(model.model));
        await loadSiteAgentStats(slug);
        if (slugAccessDraft && slugAccessDraft.slug === slug) renderSlugAccessTab("status");
        showToast(tr("Usage model deleted"));
    } catch (e) {
        showToast(e && e.message ? e.message : String(e));
    }
}

async function resetSiteAgentStats() {
    const slug = currentSite && currentSite.slug;
    if (!slug) return;
    const ok = await confirmModal(
        tr("Reset lifetime usage stats for this site? This cannot be undone.")
    );
    if (!ok) return;
    const resetBtn = document.getElementById("slug-access-reset-stats");
    if (resetBtn) resetBtn.disabled = true;
    try {
        await api("DELETE", "/sites/" + encodeURIComponent(slug) + "/agent-stats");
        siteAgentStatsCache = emptySiteUsageStats();
        if (slugAccessDraft && slugAccessDraft.slug === slug) renderSlugAccessTab("status");
        showToast(tr("Usage stats reset"));
    } catch (e) {
        showToast(e && e.message ? e.message : String(e));
    } finally {
        if (resetBtn) resetBtn.disabled = false;
    }
}

function selectSite(site, skipHash) {
    if (!site || !site.slug) return;
    // Same-site re-entry: click sets location.hash → hashchange → restoreFromHash →
    // selectSite(site, true). Without this guard, connectChat runs twice per click.
    if (currentSite && currentSite.slug === site.slug) {
        if (!chatConn) connectChat(site.slug);
        if (!skipHash) {
            const h = "site/" + site.slug;
            if (location.hash.replace(/^#/, "") !== h) location.hash = h;
        }
        if (typeof closeMobileSidebar === "function") closeMobileSidebar();
        return;
    }

    const fromSlug = currentSite && currentSite.slug;
    const t0 = chatPerf.now();
    const prevKids = chatPerf.chatChildCount();
    const prevMsgs = Array.isArray(chatMessages) ? chatMessages.length : 0;
    chatPerf.mark("selectSite:begin", {
        from: fromSlug || null,
        to: site && site.slug,
        prevMsgs,
        prevChatKids: prevKids,
        skipHash: !!skipHash,
    });

    let t = chatPerf.now();
    if (chatConn) { if (chatProcessPanel) chatProcessPanel.onTransportClose(); chatConn.disconnect(); chatConn = null; }
    chatPerf.mark("selectSite:disconnect", { ms: +(chatPerf.now() - t).toFixed(1) });

    // Persist unsent text and attachment selections for the site we are leaving
    // (per user+slug; attachments remain in memory only and vanish on refresh).
    t = chatPerf.now();
    if (currentSite && currentSite.slug) {
        saveInputDraft(currentSite.slug);
        saveChatAttachmentDraft(currentSite.slug);
    }
    chatAttachmentEpoch++;
    // Drop list scroll offsets from previous site (card ids can collide across sites).
    if (typeof clearListScrollCache === "function") clearListScrollCache();
    currentSite = site;
    currentPath = "";
    clearEditorState();
    loadInputHistory(site.slug);
    loadInputDraft(site.slug);
    loadChatAttachmentDraft(site.slug);
    chatMessages = [];
    chatLoading = false;
    chatThinking = false;
    chatStopping = false;
    chatSessionId = null;
    isChatSender = false;
    chatThreadId = "main";
    updateChatExpiryProgress();
    _autoHookCfg = null;
    loadAutoHook();
    updateAutoHookVisibility(); // back to main thread → show Auto-Hook widget again
    chatThreads = [];
    chatThreadRunning = {};
    chatThreadEphemeral = {};
    // Restore finished-unviewed fork marks for this site (do not wipe on enter).
    // Opening defaults to main; only main is considered "viewed" below.
    chatThreadUnread = loadThreadUnreadMap(site.slug);
    clearExecToolRunning();
    reasoningOpenSet.clear();
    reasoningScrollMap.clear();
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    if (chatList && typeof chatList.clear === "function") chatList.clear();
    panelSlug = { files: null, preview: null, cron: null, widgets: null };
    chatProviders = null; // reset until new SSE pushes snapshot
    // Clear usage label and delta baseline when switching sites.
    _lastChatUsage = null;
    if (typeof updateChatItemCount === "function") updateChatItemCount();
    if (typeof updateUsageDisplay === "function") updateUsageDisplay("chat-usage", null, chatProviders || [], "");
    else document.getElementById("chat-usage").textContent = "";
    updateSendButton();
    chatPerf.mark("selectSite:state", { ms: +(chatPerf.now() - t).toFixed(1) });

    t = chatPerf.now();
    // Wipe previous site chat DOM in one shot (P4 prune of large histories is costly).
    const chatEl = document.getElementById("chat-messages");
    if (chatEl) chatEl.innerHTML = "";
    if (chatCardRegistry && typeof chatCardRegistry.reset === "function") chatCardRegistry.reset();
    renderChat();
    chatPerf.mark("selectSite:renderChat-empty", {
        ms: +(chatPerf.now() - t).toFixed(1),
        kids: chatPerf.chatChildCount(),
    });

    t = chatPerf.now();
    // Show this site's pending mirror only (server will resync via history).
    renderPendingList();
    // Drop previous site's todo overlay until the new slug's todo_update arrives.
    setTodoItems(site.slug, []);
    const processPanel = ensureChatProcessPanel();
    if (processPanel) processPanel.setSlug(site.slug);
    refreshSiteProcesses(site.slug);
    document.getElementById("empty-state").classList.add("hidden");
    document.getElementById("config-view").classList.add("hidden");
    document.getElementById("config-view-backdrop").classList.add("hidden");
    document.getElementById("site-view").classList.remove("hidden");
    document.getElementById("site-title").textContent = site.name + " (/" + site.slug + ")";
    document.getElementById("btn-open-site").onclick = () => window.open("/" + site.slug + "/", "_blank");
    document.getElementById("chat-panel").classList.remove("hidden");
    syncHeaderPanelButtons();
    // Proxy sites have no local DOCROOT: hide host-only +Link (root symlink).
    const linkBtn = document.getElementById("btn-link-dir");
    if (linkBtn) {
        const isProxy = (site.kind || "local") === "proxy" || site.kind === "remote_hands";
        if (isProxy || currentUserRole !== "root") linkBtn.classList.add("hidden");
        else linkBtn.classList.remove("hidden");
    }
    setContentView(loadSavedContentView());
    // editor already cleared via clearEditorState() above
    if (!document.getElementById("cron-panel").classList.contains("hidden")) {
        loadCronJobs();
    }
    // Widgets panel is site-scoped: drop stale list + open preview when switching slug.
    const widgetsPanel = document.getElementById("widgets-panel");
    if (widgetsPanel && !widgetsPanel.classList.contains("hidden")) {
        widgetsData = null;
        widgetsLiveData = null;
        panelSlug.widgets = site.slug;
        const wSearch = document.getElementById("widgets-search-input");
        if (wSearch) wSearch.value = "";
        const wDlg = document.getElementById("dialog-widget-view");
        if (wDlg && wDlg.open) wDlg.close();
        widgetViewCtx = null;
        if (widgetPreviewRegistry && typeof widgetPreviewRegistry.reset === "function") {
            widgetPreviewRegistry.reset();
        }
        const durableEl = document.getElementById("widgets-durable");
        const liveEl = document.getElementById("widgets-live");
        if (durableEl) durableEl.innerHTML = '<p class="hint">Loading…</p>';
        if (liveEl) liveEl.innerHTML = "";
        loadWidgets();
    }
    chatPerf.mark("selectSite:panels", { ms: +(chatPerf.now() - t).toFixed(1) });

    // Thread tabs for this site (main + forks); non-blocking.
    // Opening the site views the default tab (main) only — clear that thread's
    // yellow, keep other forks' finished-unviewed marks + slug yellow if any remain.
    clearThreadUnread(site.slug, "main");
    syncSlugUnreadFromThreads();
    renderChatThreadTabs();
    refreshChatThreads().catch(() => {});
    // Chat WS first: loadFiles/loadSites/agent-stats share the server event loop.
    // Kicking them before connectChat queues the upgrade behind file-list work on
    // large sites (looks like multi-second openMs even after accept-before-open_db).
    t = chatPerf.now();
    // Slug yellow follows per-thread unread (syncSlugUnreadFromThreads), not a
    // blanket clear — other forks may still be finished-unviewed.
    connectChat(site.slug);
    chatPerf.mark("selectSite:connectChat", { ms: +(chatPerf.now() - t).toFixed(1) });

    const deferredSlug = site.slug;
    const kickSideLoads = () => {
        if (!currentSite || currentSite.slug !== deferredSlug) return;
        loadSiteAgentStats(deferredSlug);
        loadFiles();
        loadSites();
    };
    if (typeof queueMicrotask === "function") queueMicrotask(kickSideLoads);
    else setTimeout(kickSideLoads, 0);
    chatPerf.mark("selectSite:sideLoads(deferred)", { slug: deferredSlug });

    if (!skipHash) location.hash = "site/" + site.slug;
    if (typeof closeMobileSidebar === "function") closeMobileSidebar();
    if (typeof isMobileAdminLayout === "function" && isMobileAdminLayout()
        && typeof ensureMobileAgentPane === "function") {
        ensureMobileAgentPane();
    } else if (typeof setMobilePane === "function") {
        setMobilePane("files");
    }
    chatPerf.mark("selectSite:end", {
        totalMs: +(chatPerf.now() - t0).toFixed(1),
        to: site && site.slug,
    });
}

// Content view: "files" | "preview" | "none" (hide both file tree and preview)
const CONTENT_VIEW_KEY = "content_view";
const CONTENT_VIEWS = { files: true, preview: true, none: true };

function loadSavedContentView() {
    const saved = localStorage.getItem(CONTENT_VIEW_KEY);
    return CONTENT_VIEWS[saved] ? saved : "files";
}

function getContentView() {
    const previewPanel = document.getElementById("preview-panel");
    const filePanel = document.getElementById("file-panel");
    if (!previewPanel.classList.contains("hidden")) return "preview";
    if (!filePanel.classList.contains("hidden")) return "files";
    return "none";
}

// Segment control (None / Files / Preview) — highlight the active view.
function updateViewSegment() {
    const seg = document.getElementById("view-segment");
    if (!seg) return;
    const cur = getContentView();
    seg.querySelectorAll("button").forEach(b => {
        const active = b.dataset.view === cur;
        b.classList.toggle("active", active);
        b.setAttribute("aria-current", active ? "true" : "false");
    });
}

const PANEL_LAYOUT = {
    "file-panel": {key: "file", min: 280, defaultWidth: 320},
    "preview-panel": {key: "preview", min: 320, defaultWidth: 640},
    "editor-panel": {key: "editor", min: 320, defaultWidth: 640},
    "chat-panel": {key: "agent", min: 280, defaultWidth: 420},
    "cron-panel": {key: "cron", min: 350, defaultWidth: 400},
    "widgets-panel": {key: "widgets", min: 360, defaultWidth: 420},
};
const PANEL_LAYOUT_IDS = Object.keys(PANEL_LAYOUT);

function panelLayoutWidth(id, fallback) {
    const spec = PANEL_LAYOUT[id];
    const saved = parseInt(localStorage.getItem("panel_width:" + spec.key), 10);
    return Number.isFinite(saved) && saved >= spec.min ? saved : fallback || spec.defaultWidth;
}

function visibleLayoutPanels() {
    return PANEL_LAYOUT_IDS
        .map(id => document.getElementById(id))
        .filter(panel => panel && !panel.classList.contains("hidden"));
}

function reconcilePanelLayout() {
    const content = document.getElementById("site-content");
    if (!content) return;
    const mobile = typeof isMobileAdminLayout === "function" && isMobileAdminLayout();
    content.querySelectorAll(".panel-resize-handle").forEach(handle => handle.remove());
    if (mobile) {
        PANEL_LAYOUT_IDS.forEach(id => {
            const panel = document.getElementById(id);
            if (!panel) return;
            panel.style.width = "";
            panel.style.minWidth = "";
            panel.style.flex = "";
            panel.style.flexBasis = "";
            panel.style.flexGrow = "";
        });
        updateViewSegment();
        return;
    }

    const panels = visibleLayoutPanels();
    const widths = new Map();
    panels.forEach(panel => {
        const spec = PANEL_LAYOUT[panel.id];
        widths.set(panel.id, panelLayoutWidth(panel.id, panel.offsetWidth || spec.defaultWidth));
    });
    const handleWidth = Math.max(0, panels.length - 1) * 12;
    const available = Math.max(0, content.clientWidth - handleWidth);
    let totalWidth = Array.from(widths.values()).reduce((sum, width) => sum + width, 0);
    let excess = totalWidth - available;
    // A panel that was manually widened must also yield space on viewport
    // resize. Keep each panel's minimum, but do not let a stale saved width
    // make a later panel permanently unreachable.
    for (const id of PANEL_LAYOUT_IDS) {
        if (excess <= 0) break;
        const panel = document.getElementById(id);
        if (!panel || panel.classList.contains("hidden")) continue;
        const spec = PANEL_LAYOUT[id];
        const current = widths.get(id);
        const reduction = Math.min(excess, Math.max(0, current - spec.min));
        widths.set(id, current - reduction);
        excess -= reduction;
        totalWidth -= reduction;
    }
    if (panels.length > 0 && totalWidth < available) {
        const last = panels[panels.length - 1];
        widths.set(last.id, widths.get(last.id) + available - totalWidth);
    }

    panels.forEach((panel, index) => {
        const spec = PANEL_LAYOUT[panel.id];
        const width = Math.max(spec.min, Math.round(widths.get(panel.id)));
        panel.style.minWidth = spec.min + "px";
        panel.style.width = width + "px";
        panel.style.flex = "0 0 " + width + "px";
        if (index === 0) return;
        const handle = document.createElement("div");
        handle.className = "panel-resize-handle";
        handle.dataset.leftPanel = panels[index - 1].id;
        handle.dataset.rightPanel = panel.id;
        content.insertBefore(handle, panel);
        bindPanelResizeHandle(handle);
    });
    updateViewSegment();
}

function bindPanelResizeHandle(handle) {
    handle.addEventListener("pointerdown", (event) => {
        if (event.button !== undefined && event.button !== 0) return;
        event.preventDefault();
        const left = document.getElementById(handle.dataset.leftPanel);
        const right = document.getElementById(handle.dataset.rightPanel);
        if (!left || !right) return;
        const leftSpec = PANEL_LAYOUT[left.id];
        const rightSpec = PANEL_LAYOUT[right.id];
        const startX = event.clientX;
        const leftStart = left.offsetWidth;
        const rightStart = right.offsetWidth;
        let finished = false;
        try { handle.setPointerCapture(event.pointerId); } catch (e) {}
        startDrag("col-resize");
        const onMove = (moveEvent) => {
            const rawDelta = moveEvent.clientX - startX;
            const minDelta = leftSpec.min - leftStart;
            const maxDelta = rightStart - rightSpec.min;
            const delta = Math.max(minDelta, Math.min(maxDelta, rawDelta));
            const leftWidth = leftStart + delta;
            const rightWidth = rightStart - delta;
            left.style.width = leftWidth + "px";
            left.style.flexBasis = leftWidth + "px";
            right.style.width = rightWidth + "px";
            right.style.flexBasis = rightWidth + "px";
            right.style.flexGrow = "0";
        };
        const onUp = () => {
            if (finished) return;
            finished = true;
            try { handle.releasePointerCapture(event.pointerId); } catch (e) {}
            endDrag();
            handle.removeEventListener("pointermove", onMove);
            handle.removeEventListener("pointerup", onUp);
            handle.removeEventListener("pointercancel", onUp);
            handle.removeEventListener("lostpointercapture", onUp);
            localStorage.setItem("panel_width:" + leftSpec.key, Math.round(left.offsetWidth));
            localStorage.setItem("panel_width:" + rightSpec.key, Math.round(right.offsetWidth));
            reconcilePanelLayout();
        };
        handle.addEventListener("pointermove", onMove);
        handle.addEventListener("pointerup", onUp);
        handle.addEventListener("pointercancel", onUp);
        handle.addEventListener("lostpointercapture", onUp);
    });
}

function updateChatWidthHandle() {
    reconcilePanelLayout();
}

let panelLayoutObserverInstalled = false;
let panelLayoutObserverFrame = 0;
function installPanelLayoutObserver() {
    if (typeof MutationObserver === "undefined" || panelLayoutObserverInstalled) return;
    const panels = PANEL_LAYOUT_IDS
        .map(id => document.getElementById(id))
        .filter(Boolean);
    if (!panels.length) return;
    panelLayoutObserverInstalled = true;
    const scheduleLayout = () => {
        if (panelLayoutObserverFrame) return;
        panelLayoutObserverFrame = requestAnimationFrame(() => {
            panelLayoutObserverFrame = 0;
            reconcilePanelLayout();
        });
    };
    const observer = new MutationObserver(scheduleLayout);
    panels.forEach(panel => observer.observe(panel, {attributes: true, attributeFilter: ["class"]}));
    const content = document.getElementById("site-content");
    if (content && typeof ResizeObserver !== "undefined") {
        let previousWidth = -1;
        const sizeObserver = new ResizeObserver(() => {
            const width = content.clientWidth;
            if (width === previousWidth) return;
            previousWidth = width;
            // Sidebar collapse/drag changes the container, not the window.
            // Schedule outside observer delivery to avoid resize feedback loops.
            scheduleLayout();
        });
        sizeObserver.observe(content);
    }
}

window.addEventListener("resize", () => {
    if (typeof reconcilePanelLayout === "function") reconcilePanelLayout();
});

// Preview navigation: own back/forward stack per slug (iframe history would
// mix with the admin page's joint session history), and remember the last
// preview URL per slug so switching Files/None → Preview returns to it.
const PREVIEW_URL_KEY_PREFIX = "preview_url:";
const previewNav = { slug: null, stack: [], index: -1, pending: null };

function previewHomeUrl(slug) {
    return "/" + slug + "/?_preview=1";
}

// Normalize to a same-slug path with _preview=1; null when outside the slug.
function normalizePreviewUrl(slug, href) {
    try {
        const u = new URL(href, window.location.origin);
        if (u.origin !== window.location.origin) return null;
        if (u.pathname !== "/" + slug && u.pathname.indexOf("/" + slug + "/") !== 0) return null;
        if (u.searchParams.get("_preview") !== "1") u.searchParams.set("_preview", "1");
        return u.pathname + u.search + u.hash;
    } catch (e) {
        return null;
    }
}

function loadRememberedPreviewUrl(slug) {
    let saved = null;
    try { saved = localStorage.getItem(PREVIEW_URL_KEY_PREFIX + slug); } catch (e) {}
    return (saved && normalizePreviewUrl(slug, saved)) || previewHomeUrl(slug);
}

function resetPreviewNav(slug) {
    previewNav.slug = slug;
    previewNav.stack = [];
    previewNav.index = -1;
    previewNav.pending = null;
    updatePreviewNavButtons();
}

function updatePreviewNavButtons() {
    const back = document.getElementById("btn-preview-back");
    const fwd = document.getElementById("btn-preview-forward");
    const urlEl = document.getElementById("preview-nav-url");
    if (back) back.disabled = previewNav.index <= 0;
    if (fwd) fwd.disabled = previewNav.index < 0 || previewNav.index >= previewNav.stack.length - 1;
    if (urlEl) {
        const cur = previewNav.stack[previewNav.index] || "";
        // Hide the internal _preview flag from the address label.
        urlEl.textContent = cur.replace(/([?&])_preview=1(&|$)/, (m, a, b) => (b ? a : "")).replace(/\?$/, "");
        urlEl.title = urlEl.textContent;
    }
}

// Navigate without adding entries to the admin page's history.
function navigatePreviewFrame(url) {
    const iframe = document.getElementById("site-iframe");
    try {
        if (iframe.contentWindow && iframe.contentWindow.location.href !== "about:blank") {
            iframe.contentWindow.location.replace(url);
            return;
        }
    } catch (e) { /* cross-origin page: fall back to src */ }
    iframe.src = url;
}

// Show the remembered page for slug (or home on first visit).
function openPreviewRemembered(slug) {
    const iframe = document.getElementById("site-iframe");
    if (panelSlug.preview !== slug || previewNav.slug !== slug) {
        iframe.src = "about:blank";
        panelSlug.preview = slug;
        resetPreviewNav(slug);
    }
    const target = loadRememberedPreviewUrl(slug);
    setTimeout(() => {
        if (!currentSite || currentSite.slug !== slug || panelSlug.preview !== slug) return;
        if (document.getElementById("preview-panel").classList.contains("hidden")) return;
        navigatePreviewFrame(target);
    }, 50);
}

function previewGo(delta) {
    const next = previewNav.index + delta;
    if (next < 0 || next >= previewNav.stack.length) return;
    previewNav.pending = next;
    navigatePreviewFrame(previewNav.stack[next]);
}

// Record every load (links clicked inside the page, agent tools, reloads).
function onPreviewFrameLoad() {
    const iframe = document.getElementById("site-iframe");
    const slug = panelSlug.preview;
    if (!slug) return;
    let href = null;
    try { href = iframe.contentWindow && iframe.contentWindow.location.href; } catch (e) { href = null; }
    if (!href || href === "about:blank") return;
    const url = normalizePreviewUrl(slug, href);
    if (!url) return;
    if (previewNav.slug !== slug) resetPreviewNav(slug);
    if (previewNav.pending != null && previewNav.stack[previewNav.pending] === url) {
        previewNav.index = previewNav.pending;
    } else if (previewNav.stack[previewNav.index] !== url) {
        previewNav.stack = previewNav.stack.slice(0, previewNav.index + 1);
        previewNav.stack.push(url);
        if (previewNav.stack.length > 100) previewNav.stack.shift();
        previewNav.index = previewNav.stack.length - 1;
    }
    previewNav.pending = null;
    try { localStorage.setItem(PREVIEW_URL_KEY_PREFIX + slug, url); } catch (e) {}
    updatePreviewNavButtons();
}

function initPreviewNav() {
    const iframe = document.getElementById("site-iframe");
    if (!iframe || iframe.dataset.navBound) return;
    iframe.dataset.navBound = "1";
    iframe.addEventListener("load", onPreviewFrameLoad);
    document.getElementById("btn-preview-back").onclick = () => previewGo(-1);
    document.getElementById("btn-preview-forward").onclick = () => previewGo(1);
    document.getElementById("btn-preview-reload").onclick = () => {
        try { iframe.contentWindow.location.reload(); }
        catch (e) { if (previewNav.stack[previewNav.index]) iframe.src = previewNav.stack[previewNav.index]; }
    };
    document.getElementById("btn-preview-home").onclick = () => {
        if (currentSite) navigatePreviewFrame(previewHomeUrl(currentSite.slug));
    };
}
initPreviewNav();

function setContentView(view) {
    if (!CONTENT_VIEWS[view]) view = "files";
    const filePanel = document.getElementById("file-panel");
    const editorPanel = document.getElementById("editor-panel");
    const previewPanel = document.getElementById("preview-panel");

    if (view === "preview") {
        filePanel.classList.add("hidden");
        editorPanel.classList.add("hidden");
        previewPanel.classList.remove("hidden");
        if (currentSite) openPreviewRemembered(currentSite.slug);
    } else if (view === "none") {
        filePanel.classList.add("hidden");
        editorPanel.classList.add("hidden");
        previewPanel.classList.add("hidden");
    } else {
        // files
        previewPanel.classList.add("hidden");
        filePanel.classList.remove("hidden");
        // Keep editor visible if a file is open
        if (currentFile) editorPanel.classList.remove("hidden");
    }
    localStorage.setItem(CONTENT_VIEW_KEY, view);
    updateViewSegment();
    updateChatWidthHandle();
    // Mobile: "none" hides files+preview — open Agent so the main area is not blank.
    if (view === "none" && typeof ensureMobileAgentPane === "function") {
        ensureMobileAgentPane();
    }
    return getContentView();
}

// Leaving files/editor with dirty buffer: ask save/discard; draft kept on
// discard so reopen restores. Returns false when the switch was aborted.
async function confirmLeaveEditorIfDirty() {
    if (getContentView() !== "files" || !isEditorDirty()) return true;
    const ok = await confirmModal(
        tr("You have unsaved changes. Save before leaving the editor?"),
        { title: tr("Unsaved changes"), okLabel: tr("Save"), cancelLabel: tr("Discard") }
    );
    if (ok) {
        try {
            await saveFile();
        } catch (e) {
            showToast(String(e.message || e));
            return false;
        }
    } else if (currentFile && currentSite) {
        writeEditorDraft(
            currentSite.slug,
            currentFile,
            editorBaseline,
            document.getElementById("editor").value
        );
    }
    return true;
}

// Cycle: files → preview → none → files (kept for tool/back-compat; the
// segment control selects views directly).
async function togglePreview() {
    const cur = getContentView();
    const next = cur === "files" ? "preview" : cur === "preview" ? "none" : "files";
    if (!(await confirmLeaveEditorIfDirty())) return;
    setContentView(next);
}

// Files
function formatFileSize(bytes) {
    if (bytes < 1024) return bytes + " B";
    if (bytes < 1048576) return (bytes / 1024).toFixed(1) + " KB";
    return (bytes / 1048576).toFixed(1) + " MB";
}

// Browser-previewable image extensions (svg stays text editor via textExts).
const IMAGE_EXTS = /\.(png|jpe?g|gif|webp|bmp|ico|avif)$/i;

function isImageFile(name) {
    return IMAGE_EXTS.test(name || "");
}

// Fail closed until configuration loads: unknown filenames still require confirmation.
let confirmUnsupportedFileOpen = true;
let textFilenamePatterns = [];
let defaultTextFilenamePatterns = [];
let fileManagerOpenConfigPromise = null;

function applyFileManagerOpenConfig(config) {
    confirmUnsupportedFileOpen = config.confirm_unsupported_files !== false;
    defaultTextFilenamePatterns = Array.isArray(config.default_text_filename_patterns) ? config.default_text_filename_patterns.slice() : [];
    textFilenamePatterns = Array.isArray(config.text_filename_patterns) ? config.text_filename_patterns.slice() : defaultTextFilenamePatterns.slice();
}

// Greedy glob matching, without regular expressions or exponential backtracking.
function filenameGlobMatches(name, pattern) {
    if (typeof name !== "string" || typeof pattern !== "string" || !pattern || /[/\\\x00-\x1f\x7f]/.test(name + pattern)) return false;
    const text = Array.from(name), glob = Array.from(pattern);
    let i = 0, j = 0, star = -1, retry = 0;
    while (i < text.length) {
        if (j < glob.length && glob[j] !== "*" && (glob[j] === "?" || glob[j] === text[i])) { i++; j++; }
        else if (j < glob.length && glob[j] === "*") { star = j++; retry = i; }
        else if (star !== -1) { j = star + 1; i = ++retry; }
        else return false;
    }
    while (glob[j] === "*") j++;
    return j === glob.length;
}

function matchesTextFilenamePattern(name) {
    return textFilenamePatterns.some(pattern => filenameGlobMatches(name, pattern));
}

function loadFileManagerOpenConfig() {
    if (!fileManagerOpenConfigPromise) {
        fileManagerOpenConfigPromise = api("GET", "/config").then(cfg => {
            applyFileManagerOpenConfig((cfg && cfg.file_manager) || {});
        }).catch(() => {
            fileManagerOpenConfigPromise = null;
        });
    }
    return fileManagerOpenConfigPromise;
}

function fileRawUrl(name) {
    const filePath = currentPath ? currentPath + "/" + name : name;
    return API + "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "?raw=1";
}

function chatFilePath(path) {
    let value = String(path || "").replace(/\\/g, "/");
    const marker = "/media/";
    const markerIndex = value.indexOf(marker);
    if (markerIndex >= 0) value = value.slice(markerIndex + 1);
    return value.replace(/^\/+/, "");
}

function chatFileRawUrl(path) {
    return API + "/sites/" + currentSite.slug + "/files/" + encPath(chatFilePath(path)) + "?raw=1";
}

function downloadFile(name) {
    const url = fileRawUrl(name);
    const a = document.createElement("a");
    a.href = url;
    a.download = name;
    a.click();
}

function previewImageFile(name) {
    openChatImagePreview([fileRawUrl(name)], 0, name);
}

async function loadFiles() {
    const siteSlug = currentSite && currentSite.slug;
    if (!siteSlug) return;
    await loadFileManagerOpenConfig();
    if (!currentSite || currentSite.slug !== siteSlug) return;
    if (panelSlug.files !== siteSlug) {
        document.getElementById("file-list").innerHTML = "";
        currentPath = "";
        clearEditorState();
        panelSlug.files = siteSlug;
    }
    const pathParam = currentPath ? "?path=" + encodeURIComponent(currentPath) : "";
    const files = await api("GET", "/sites/" + siteSlug + "/files" + pathParam);
    if (!currentSite || currentSite.slug !== siteSlug) return;
    const list = document.getElementById("file-list");
    const pathDisplay = currentPath || "/";
    document.getElementById("current-path").textContent = pathDisplay;

    list.innerHTML = "";

    if (currentPath) {
        const li = document.createElement("li");
        li.innerHTML = `<span class="icon">\u{1F4C1}</span><span class="name">..</span>`;
        li.onclick = () => {
            const parts = currentPath.split("/");
            parts.pop();
            currentPath = parts.join("/");
            loadFiles();
        };
        list.appendChild(li);
    }

    files.forEach(entry => {
        const li = document.createElement("li");
        if (entry.is_link) li.classList.add("is-link");
        // Full file name may be truncated by ellipsis — expose it on hover.
        li.title = entry.name;
        // Linked dirs keep folder look with a link badge; plain chain alone is too easy to miss.
        let iconHtml;
        if (entry.is_link) {
            const base = entry.is_dir ? "\u{1F4C1}" : "\u{1F4C4}";
            iconHtml = `<span class="icon icon-link" title="Linked local path">${base}<span class="link-badge">\u{1F517}</span></span>`;
        } else {
            iconHtml = `<span class="icon">${entry.is_dir ? "\u{1F4C1}" : "\u{1F4C4}"}</span>`;
        }
        const sizeStr = entry.is_dir ? "" : `<span class="file-size">${formatFileSize(entry.size)}</span>`;
        const linkMark = entry.is_link ? `<span class="link-tag" title="symlink to host path">link</span>` : "";
        li.innerHTML = `${iconHtml}<span class="name">${esc(entry.name)}</span>${linkMark}${sizeStr}<button class="more-btn" title="More">⋯</button>`;
        li.querySelector(".more-btn").onclick = (e) => { e.stopPropagation(); showFileContextMenu(e, entry); };
        li.oncontextmenu = (e) => { e.preventDefault(); e.stopPropagation(); showFileContextMenu(e, entry); };
        li.onclick = () => {
            li.querySelector(".icon").classList.add("loading");
            if (entry.is_dir) {
                currentPath = currentPath ? currentPath + "/" + entry.name : entry.name;
                loadFiles().finally(() => {
                    li.querySelector(".icon").classList.remove("loading");
                });
            } else if (/\.(zip|tar|tar\.gz|tgz|gz)$/i.test(entry.name)) {
                li.querySelector(".icon").classList.remove("loading");
                const filePath = currentPath ? currentPath + "/" + entry.name : entry.name;
                chooseExtractTarget(entry.name).then(target => {
                    if (!target) return;
                    extractEntry(filePath, target);
                });
            } else if (isImageFile(entry.name)) {
                // Preview common images in lightbox (no binary-editor confirm).
                previewImageFile(entry.name);
                li.querySelector(".icon").classList.remove("loading");
            } else if (entry.size > 1048576) {
                downloadFile(entry.name);
                li.querySelector(".icon").classList.remove("loading");
            } else {
                const textExts = /\.(lua|js|json|html|css|xml|svg|txt|md|yaml|yml|toml|ini|conf|cfg|sh|bash|zsh|py|rb|php|java|c|h|cpp|hpp|ts|tsx|jsx|rs|go|sql|csv|log|env|gitignore|htaccess|map|lock|less|scss|sass|styl|pug|ejs|hbs|vue|svelte|astro|wasm\.map)$/i;
                if (!textExts.test(entry.name)) {
                    if (!confirmUnsupportedFileOpen || matchesTextFilenamePattern(entry.name)) {
                        openFile(entry.name).finally(() => {
                            li.querySelector(".icon").classList.remove("loading");
                        });
                        return;
                    }
                    const warning = tr("File {filename} may not be a text file. Binary content may display incorrectly or be corrupted if saved. Open it in the editor anyway?").replace("{filename}", entry.name);
                    li.querySelector(".icon").classList.remove("loading");
                    confirmModal(warning).then(ok => {
                        if (ok) {
                            li.querySelector(".icon").classList.add("loading");
                            return openFile(entry.name);
                        }
                    }).finally(() => {
                        li.querySelector(".icon").classList.remove("loading");
                    });
                } else {
                    openFile(entry.name).finally(() => {
                        li.querySelector(".icon").classList.remove("loading");
                    });
                }
            }
        };
        list.appendChild(li);
    });
}

function isEditorDirty() {
    if (!currentFile) return false;
    const el = document.getElementById("editor");
    if (!el) return false;
    return el.value !== (editorBaseline == null ? "" : editorBaseline);
}

function editorDraftStorageKey(slug, path) {
    const uid = currentUserId != null ? String(currentUserId) : "anon";
    return "editor_draft:" + uid + ":" + (slug || "") + ":" + (path || "");
}

function readEditorDraft(slug, path) {
    try {
        const raw = localStorage.getItem(editorDraftStorageKey(slug, path));
        if (!raw) return null;
        const d = JSON.parse(raw);
        if (!d || typeof d.after !== "string") return null;
        return {
            before: typeof d.before === "string" ? d.before : "",
            after: d.after,
        };
    } catch {
        return null;
    }
}

function writeEditorDraft(slug, path, before, after) {
    try {
        localStorage.setItem(
            editorDraftStorageKey(slug, path),
            JSON.stringify({ before: before == null ? "" : before, after: after == null ? "" : after })
        );
    } catch {}
}

function clearEditorDraft(slug, path) {
    try {
        localStorage.removeItem(editorDraftStorageKey(slug, path));
    } catch {}
}

function updateEditorDirtyUI() {
    const dirty = isEditorDirty();
    const nameEl = document.getElementById("editor-filename");
    const badge = document.getElementById("editor-unsaved");
    if (nameEl && currentFile) {
        nameEl.textContent = currentFile + (dirty ? " •" : "");
    }
    if (badge) badge.classList.toggle("hidden", !dirty);
    if (currentFile && currentSite && dirty) {
        const el = document.getElementById("editor");
        writeEditorDraft(currentSite.slug, currentFile, editorBaseline, el ? el.value : "");
    }
}

function clearEditorState(opts) {
    const discardDraft = opts && opts.discardDraft;
    if (discardDraft && currentFile && currentSite) {
        clearEditorDraft(currentSite.slug, currentFile);
    }
    const filePanel = document.getElementById("file-panel");
    const panel = document.getElementById("editor-panel");
    if (panel && !panel.classList.contains("hidden") && filePanel) {
        localStorage.setItem("panel_width:editor", Math.round(panel.offsetWidth));
        localStorage.setItem("panel_width:file", Math.round(filePanel.offsetWidth));
    }
    currentFile = null;
    editorBaseline = null;
    if (panel) panel.classList.add("hidden");
    if (typeof updateChatWidthHandle === "function") updateChatWidthHandle();
    const badge = document.getElementById("editor-unsaved");
    if (badge) badge.classList.add("hidden");
    const nameEl = document.getElementById("editor-filename");
    if (nameEl) nameEl.textContent = "";
    setEditorMode(null);
    updateEditorHighlight("");
}

const EDITOR_LANGUAGES = {
    lua: "lua", js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "javascript",
    ts: "typescript", tsx: "typescript", py: "python", rb: "ruby", php: "php",
    java: "java", c: "c", h: "c", cc: "cpp", cpp: "cpp", hpp: "cpp",
    cs: "csharp", go: "go", rs: "rust", swift: "swift", kt: "kotlin",
    json: "json", html: "xml", htm: "xml", xml: "xml", svg: "xml", vue: "xml",
    svelte: "xml", astro: "xml", css: "css", scss: "scss", sass: "scss", less: "less",
    md: "markdown", markdown: "markdown", sh: "bash", bash: "bash", zsh: "bash",
    sql: "sql", yaml: "yaml", yml: "yaml", toml: "ini", ini: "ini", conf: "ini", cfg: "ini",
};

/* Highlight.js supplies the language grammars; this map only normalizes file extensions. */

function editorLanguage(path) {
    const name = String(path || "").toLowerCase().split("/").pop();
    if (name === ".env" || name === ".gitignore" || name === ".htaccess") return "bash";
    const dot = name.lastIndexOf(".");
    return dot >= 0 ? (EDITOR_LANGUAGES[name.slice(dot + 1)] || "plaintext") : "plaintext";
}

function editorEscape(value) {
    return String(value == null ? "" : value)
        .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
        .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}

const EDITOR_HIGHLIGHT_MAX = 256 * 1024;
let editorHighlightFrame = 0;
let editorHighlightPending = null;
let fileManagerTheme = "github-light";

function applyFileManagerTheme(theme) {
    const allowed = ["github-light", "github-dark", "atom-one-dark", "monokai", "nord"];
    fileManagerTheme = allowed.includes(theme) ? theme : "github-light";
    const highlight = document.getElementById("editor-highlight");
    if (highlight) {
        highlight.dataset.theme = fileManagerTheme;
        highlight.className = "fm-theme-" + fileManagerTheme;
    }
}

function highlightEditorCode(source, language) {
    if (language === "plaintext" || source.length > EDITOR_HIGHLIGHT_MAX) return editorEscape(source);
    if (!window.hljs || typeof window.hljs.highlight !== "function") return editorEscape(source);
    try {
        return window.hljs.highlight(source, {language, ignoreIllegals: true}).value;
    } catch (e) {
        return editorEscape(source);
    }
}

function setEditorMode(path, value) {
    const wrap = document.getElementById("editor-wrap");
    if (!wrap) return;
    const source = String(value == null ? "" : value);
    const usePlaintextEditor = Boolean(path) &&
        (editorLanguage(path) === "plaintext" || source.length > EDITOR_HIGHLIGHT_MAX);
    wrap.classList.toggle("editor-plaintext", usePlaintextEditor);
}

function syncEditorHighlightScroll() {
    const editor = document.getElementById("editor");
    const highlight = document.getElementById("editor-highlight");
    const content = highlight?.querySelector(".editor-highlight-content");
    if (!editor || !highlight || !content) return;
    // The textarea is the only scroll source. A pre has a different scroll
    // range (notably for trailing blank lines), so copying scrollTop clamps.
    highlight.scrollTop = 0;
    highlight.scrollLeft = 0;
    content.style.transform = `translate(${-editor.scrollLeft}px, ${-editor.scrollTop}px)`;
}

function updateEditorHighlight(value) {
    const highlight = document.getElementById("editor-highlight");
    if (!highlight) return;
    const source = String(value == null ? "" : value);
    setEditorMode(currentFile, source);
    if (document.getElementById("editor-wrap")?.classList.contains("editor-plaintext")) {
        if (editorHighlightFrame) cancelAnimationFrame(editorHighlightFrame);
        editorHighlightFrame = 0;
        editorHighlightPending = null;
        highlight.textContent = "";
        return;
    }
    if (editorHighlightFrame) cancelAnimationFrame(editorHighlightFrame);
    editorHighlightPending = source;
    editorHighlightFrame = requestAnimationFrame(() => {
        editorHighlightFrame = 0;
        const pendingSource = editorHighlightPending;
        editorHighlightPending = null;
        const content = document.createElement("span");
        content.className = "editor-highlight-content";
        content.innerHTML = highlightEditorCode(pendingSource, editorLanguage(currentFile)) + "\u200b";
        highlight.replaceChildren(content);
        syncEditorHighlightScroll();
    });
}

async function openFile(name) {
    const filePath = currentPath ? currentPath + "/" + name : name;
    if (currentFile && isEditorDirty()) {
        const ok = await confirmModal(
            tr("You have unsaved changes. Save before opening another file?"),
            { title: tr("Unsaved changes"), okLabel: tr("Save"), cancelLabel: tr("Discard") }
        );
        if (ok) {
            try {
                await saveFile();
            } catch (e) {
                showToast(String(e.message || e));
                return;
            }
        } else if (currentSite) {
            // Persist draft for the file we are leaving; do not clear it.
            writeEditorDraft(
                currentSite.slug,
                currentFile,
                editorBaseline,
                document.getElementById("editor").value
            );
        }
    }

    const data = await api("GET", "/sites/" + currentSite.slug + "/files/" + encPath(filePath));
    const serverContent = data.content || "";
    let content = serverContent;
    const draft = readEditorDraft(currentSite.slug, filePath);
    if (draft && draft.after !== serverContent) {
        if (draft.before === serverContent) {
            // Server still matches last-known clean text → restore draft as dirty.
            content = draft.after;
        } else {
            const useLatest = await confirmModal(
                tr("This file changed on the server since your unsaved draft. Open the latest version? (Cancel restores your draft.)"),
                {
                    title: tr("Unsaved draft"),
                    okLabel: tr("Open latest"),
                    cancelLabel: tr("Restore draft"),
                }
            );
            if (useLatest) {
                clearEditorDraft(currentSite.slug, filePath);
            } else {
                content = draft.after;
            }
        }
    } else if (draft) {
        // Draft matches server (or empty after) — drop stale draft.
        clearEditorDraft(currentSite.slug, filePath);
    }

    currentFile = filePath;
    // Baseline is always server content so restored drafts stay dirty until save.
    editorBaseline = serverContent;
    const filePanel = document.getElementById("file-panel");
    const editorPanel = document.getElementById("editor-panel");
    if (filePanel && editorPanel && !filePanel.classList.contains("hidden")) {
        const savedFileWidth = panelLayoutWidth("file-panel", filePanel.offsetWidth || 280);
        const savedEditorWidth = panelLayoutWidth("editor-panel", editorPanel.offsetWidth || 640);
        filePanel.style.width = savedFileWidth + "px";
        filePanel.style.flexBasis = savedFileWidth + "px";
        editorPanel.style.width = savedEditorWidth + "px";
        editorPanel.style.flexBasis = savedEditorWidth + "px";
    }
    editorPanel.classList.remove("hidden");
    if (typeof updateChatWidthHandle === "function") updateChatWidthHandle();
    setEditorMode(filePath);
    document.getElementById("editor").value = content;
    updateEditorHighlight(content);
    updateEditorDirtyUI();
}

async function saveFile() {
    if (!currentFile) return;
    const content = document.getElementById("editor").value;
    await api("PUT", "/sites/" + currentSite.slug + "/files/" + encPath(currentFile), { content });
    editorBaseline = content;
    clearEditorDraft(currentSite.slug, currentFile);
    updateEditorDirtyUI();
    showToast(tr("Saved"));
}

async function closeEditor() {
    if (!currentFile) {
        clearEditorState();
        return;
    }
    if (isEditorDirty()) {
        const ok = await confirmModal(
            tr("You have unsaved changes. Save before closing?"),
            { title: tr("Unsaved changes"), okLabel: tr("Save"), cancelLabel: tr("Discard") }
        );
        if (ok) {
            try {
                await saveFile();
            } catch (e) {
                showToast(String(e.message || e));
                return;
            }
            clearEditorState();
            return;
        }
        // Discard close → drop draft
        clearEditorState({ discardDraft: true });
        return;
    }
    clearEditorState();
}

async function deleteEntry(entry) {
    const path = currentPath ? currentPath + "/" + entry.name : entry.name;
    const isLink = !!entry.is_link;
    const verb = isLink ? "Unlink" : "Delete";
    const prompt = isLink
        ? "Unlink " + path + "?\nRemoves the symlink only; the original file is not touched."
        : "Delete " + path + "?";
    if (!await confirmModal(prompt, { title: verb, okLabel: verb, danger: true })) return;
    await api("DELETE", "/sites/" + currentSite.slug + "/files/" + encPath(path));
    if (currentSite) clearEditorDraft(currentSite.slug, path);
    if (currentFile === path) {
        clearEditorState();
    }
    loadFiles();
}

/** Insert "@<path>" reference into the agent chat composer at the caret (file ⋯ menu). */
function insertFileRefToChat(filePath) {
    const panel = document.getElementById("chat-panel");
    if (panel && panel.classList.contains("hidden")) toggleChat();
    const input = document.getElementById("chat-input");
    if (!input) return;
    const v = input.value || "";
    const start = input.selectionStart != null ? input.selectionStart : v.length;
    const end = input.selectionEnd != null ? input.selectionEnd : start;
    const prefix = v.slice(0, start);
    const suffix = v.slice(end);
    // Keep the reference separated from adjacent text: pad left unless the
    // char before the caret is whitespace/"@", pad right unless the char
    // after the caret is whitespace.
    const normalizedPath = String(filePath || "").replace(/^\/+/, "");
    let ins = "@/" + normalizedPath;
    if (prefix !== "" && !/[\s@]$/.test(prefix)) ins = " " + ins;
    if (suffix !== "" && !/^\s/.test(suffix)) ins += " ";
    input.value = prefix + ins + suffix;
    const caret = prefix.length + ins.length;
    input.focus();
    input.setSelectionRange(caret, caret);
}

// ---- Chat file @ mention: type "@" in the composer for a file/dir picker ----
// The token is the caret-adjacent whitespace-free run starting with "@"
// (e.g. "@handle/api"). Its path part selects the directory to list ("" = site
// root); typing filters entries locally; picking a dir keeps the picker open one
// level deeper, picking a file inserts "@path" and closes.
let _cfmEl = null;
const cfmState = {
    active: false,   // picker is open
    dir: null,       // directory currently listed (null until first load)
    filter: "",      // local substring filter from the token
    tokenStart: 0,   // input index where the "@token" being replaced starts
    items: [],       // filtered entries rendered in the DOM (capped)
    selected: 0,
    loading: false,
    loadSeq: 0,
    loadedKey: "",   // "slug::dir" whose listing is cached (avoid refetch)
    all: [],
};
const CFM_MAX_ITEMS = 50;

function cfmEl() {
    if (_cfmEl) return _cfmEl;
    const el = document.createElement("div");
    el.id = "chat-file-mention";
    el.className = "chat-file-mention hidden";
    el.innerHTML = '<div class="cfm-header"></div><div class="cfm-items"></div><div class="cfm-empty hidden"></div>';
    document.body.appendChild(el);
    _cfmEl = el;
    return el;
}

function cfmParseToken(input) {
    const v = input.value;
    const pos = input.selectionStart;
    if (pos == null) return null;
    let start = pos;
    while (start > 0 && !/\s/.test(v.charAt(start - 1))) start--;
    const token = v.slice(start, pos);
    if (token.charAt(0) !== "@") return null;
    const q = token.slice(1).replace(/^\/+/, "");
    const idx = q.lastIndexOf("/");
    return { start, dir: idx >= 0 ? q.slice(0, idx) : "", filter: idx >= 0 ? q.slice(idx + 1) : q };
}

async function cfmLoadDir(slug, dir) {
    const pathParam = dir ? "?path=" + encodeURIComponent(dir) : "";
    return await api("GET", "/sites/" + slug + "/files" + pathParam);
}

function cfmUpdate() {
    const input = document.getElementById("chat-input");
    if (!input) { cfmClose(); return; }
    const tok = cfmParseToken(input);
    if (!tok) { cfmClose(); return; }
    const st = cfmState;
    const slug = (currentSite && currentSite.slug) || "";
    const key = slug + "::" + tok.dir;
    st.dir = tok.dir;
    st.filter = tok.filter;
    st.tokenStart = tok.start;
    st.active = true;
    if (st.loadedKey !== key) {
        st.loading = true;
        st.items = [];
        st.selected = 0;
        cfmRender();
        const seq = ++st.loadSeq;
        cfmLoadDir(slug, tok.dir).then(entries => {
            if (seq !== st.loadSeq) return;
            st.loading = false;
            st.loadedKey = key;
            st.all = Array.isArray(entries) ? entries : [];
            cfmRender();
        }).catch(() => {
            if (seq !== st.loadSeq) return;
            st.loading = false;
            st.loadedKey = key;
            st.all = [];
            cfmRender();
        });
    } else {
        cfmRender();
    }
}

function cfmRender() {
    const el = cfmEl();
    const st = cfmState;
    if (!st.active) { el.classList.add("hidden"); return; }
    const input = document.getElementById("chat-input");
    el.classList.remove("hidden");
    el.querySelector(".cfm-header").textContent = st.dir ? st.dir + "/" : "/";
    const itemsEl = el.querySelector(".cfm-items");
    const emptyEl = el.querySelector(".cfm-empty");
    if (st.loading) {
        itemsEl.innerHTML = "";
        emptyEl.textContent = "Loading…";
        emptyEl.classList.remove("hidden");
        cfmPosition(input);
        return;
    }
    const q = st.filter.toLowerCase();
    const list = (st.all || []).filter(e => !q || (e.name && e.name.toLowerCase().indexOf(q) !== -1));
    st.items = list.slice(0, CFM_MAX_ITEMS);
    st.selected = 0;
    if (!st.items.length) {
        itemsEl.innerHTML = "";
        emptyEl.textContent = q ? "No matches" : "No files here";
        emptyEl.classList.remove("hidden");
        cfmPosition(input);
        return;
    }
    emptyEl.classList.add("hidden");
    const frag = document.createDocumentFragment();
    st.items.forEach((e, i) => {
        const div = document.createElement("div");
        div.className = "cfm-item" + (i === 0 ? " cfm-selected" : "");
        div.dataset.i = String(i);
        const icon = e.is_link
            ? (e.is_dir ? "\u{1F4C1}\u{1F517}" : "\u{1F4C4}\u{1F517}")
            : (e.is_dir ? "\u{1F4C1}" : "\u{1F4C4}");
        div.innerHTML = '<span class="cfm-icon">' + icon
            + '</span><span class="cfm-name">' + esc(e.name) + (e.is_dir ? "/" : "") + '</span>';
        frag.appendChild(div);
    });
    itemsEl.innerHTML = "";
    itemsEl.appendChild(frag);
    cfmPosition(input);
}

function cfmPosition(input) {
    const el = cfmEl();
    const r = input.getBoundingClientRect();
    const width = Math.max(r.width, 260);
    el.style.width = width + "px";
    el.style.left = Math.max(8, Math.min(r.left, window.innerWidth - width - 8)) + "px";
    // Composer sits at the panel bottom, so prefer opening upward; flip below if
    // there is no room above.
    const top = r.top - el.offsetHeight - 4;
    el.style.top = (top >= 8 ? top : r.bottom + 4) + "px";
}

function cfmNavigate(delta) {
    const st = cfmState;
    if (!st.items.length) return;
    st.selected = (st.selected + delta + st.items.length) % st.items.length;
    const rows = cfmEl().querySelectorAll(".cfm-item");
    rows.forEach((row, i) => row.classList.toggle("cfm-selected", i === st.selected));
    const sel = rows[st.selected];
    if (sel) sel.scrollIntoView({ block: "nearest" });
}

function cfmAccept(i) {
    const st = cfmState;
    const e = st.items && st.items[i];
    if (!e) return;
    const input = document.getElementById("chat-input");
    const v = input.value;
    const caret = input.selectionStart;
    const path = (st.dir ? st.dir + "/" : "") + e.name;
    const insert = "@/" + path + (e.is_dir ? "/" : "");
    let suffix = v.slice(caret);
    if (suffix && !/^\s/.test(suffix)) suffix = " " + suffix;
    input.value = v.slice(0, st.tokenStart) + insert + suffix;
    const newCaret = st.tokenStart + insert.length;
    input.focus();
    input.setSelectionRange(newCaret, newCaret);
    if (e.is_dir) {
        // Token is now "@path/" — reparse from the new caret to descend.
        cfmUpdate();
        return;
    }
    cfmClose();
    // value was set programmatically — persist the draft right away.
    if (currentSite && currentSite.slug) saveInputDraft(currentSite.slug);
}

function cfmClose() {
    const st = cfmState;
    st.active = false;
    st.items = [];
    if (_cfmEl) _cfmEl.classList.add("hidden");
}

function cfmKeydown(e) {
    const st = cfmState;
    if (!st.active) return false;
    const key = e.key;
    if (key === "ArrowUp") { e.preventDefault(); cfmNavigate(-1); return true; }
    if (key === "ArrowDown") { e.preventDefault(); cfmNavigate(1); return true; }
    if (key === "Tab") { e.preventDefault(); if (st.items.length) cfmAccept(st.selected); return true; }
    if (key === "Enter" && !e.isComposing) {
        if (st.items.length) { e.preventDefault(); cfmAccept(st.selected); return true; }
        cfmClose(); // empty list — let Enter fall through to send.
        return false;
    }
    if (key === "Escape") { e.preventDefault(); cfmClose(); return true; }
    return false;
}

(function setupChatFileMention() {
    const input = document.getElementById("chat-input");
    if (!input) return;
    input.addEventListener("input", () => cfmUpdate());
    window.addEventListener("resize", () => { if (cfmState.active) cfmPosition(input); });
    window.addEventListener("scroll", () => { if (cfmState.active) cfmPosition(input); }, true);
    document.addEventListener("mousedown", (e) => {
        if (!cfmState.active) return;
        const el = _cfmEl;
        if (el && el.contains(e.target)) return;
        if (e.target === input || input.contains(e.target)) return;
        cfmClose();
    });
    cfmEl().addEventListener("mousedown", (e) => {
        const row = e.target.closest(".cfm-item");
        if (!row) return;
        e.preventDefault(); // keep input focused
        cfmAccept(Number(row.dataset.i));
    });
})();

// File context menu
let _fileCtxMenu = null;
function closeFileContextMenu() {
    if (_fileCtxMenu) { _fileCtxMenu.remove(); _fileCtxMenu = null; }
    document.removeEventListener("click", closeFileContextMenu);
    document.removeEventListener("keydown", _fileCtxEsc);
}
function _fileCtxEsc(e) { if (e.key === "Escape") closeFileContextMenu(); }

function showFileContextMenu(e, entry) {
    closeFileContextMenu();
    const menu = document.createElement("div");
    menu.className = "file-context-menu";
    const filePath = currentPath ? currentPath + "/" + entry.name : entry.name;
    const isArchive = /\.(zip|tar|tar\.gz|tgz|gz)$/i.test(entry.name);

    const items = [];
    items.push({label: tr("Rename"), action: () => renameEntry(entry)});
    items.push({label: tr("Move"), action: () => moveEntry(entry)});
    if (!entry.is_dir && isImageFile(entry.name)) {
        items.push({label: tr("Preview"), action: () => previewImageFile(entry.name)});
    }
    items.push({label: tr("Show in Finder"), action: () => revealFileInFinder(filePath)});
    if (!entry.is_dir) items.push({label: tr("Download"), action: () => downloadFile(entry.name)});
    // Open in browser for files under static/ directory
    if (!entry.is_dir && filePath.startsWith("static/")) {
        const publicPath = filePath.slice(7); // strip "static/"
        items.push({label: tr("Open in Browser"), action: () => {
            window.open("/" + currentSite.slug + "/" + publicPath, "_blank");
        }});
    }
    if (isArchive) items.push({label: tr("Extract"), action: () => extractEntry(filePath)});
    items.push({label: tr("@ Send to Chat"), action: () => insertFileRefToChat(filePath)});
    items.push({label: tr("Copy Path"), action: () => copyFileRealPath(filePath, false)});
    if (entry.is_link) {
        items.push({label: tr("Copy Link Target"), action: () => copyFileRealPath(filePath, true)});
    }
    items.push({sep: true});
    items.push({label: tr(entry.is_link ? "Unlink" : "Delete"), action: () => deleteEntry(entry), danger: true});

    items.forEach(item => {
        if (item.sep) { const d = document.createElement("div"); d.className = "ctx-sep"; menu.appendChild(d); return; }
        const div = document.createElement("div");
        div.className = "ctx-item" + (item.danger ? " danger" : "");
        div.textContent = item.label;
        div.onclick = () => { closeFileContextMenu(); item.action(); };
        menu.appendChild(div);
    });

    document.body.appendChild(menu);
    // Position: clamp to viewport
    const x = Math.min(e.clientX, window.innerWidth - menu.offsetWidth - 8);
    const y = Math.min(e.clientY, window.innerHeight - menu.offsetHeight - 8);
    menu.style.left = x + "px";
    menu.style.top = y + "px";
    _fileCtxMenu = menu;
    setTimeout(() => {
        document.addEventListener("click", closeFileContextMenu);
        document.addEventListener("keydown", _fileCtxEsc);
    }, 0);
}

async function revealFileInFinder(filePath) {
    try {
        await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "/reveal");
    } catch (error) {
        showToast(error && error.message ? error.message : tr("Show in Finder is unavailable"));
    }
}

async function renameEntry(entry) {
    const newName = prompt("New name:", entry.name);
    if (!newName || newName === entry.name) return;
    if (newName.includes("/")) { showToast("Use Move for changing directory"); return; }
    const oldPath = currentPath ? currentPath + "/" + entry.name : entry.name;
    const newPath = currentPath ? currentPath + "/" + newName : newName;
    try {
        await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(oldPath) + "/rename", {new_path: newPath});
        if (currentFile === oldPath) currentFile = newPath;
        showToast(tr("Renamed"));
        loadFiles();
    } catch (e) { showToast(tr("Rename failed") + ": " + (e.message || "error")); }
}

async function moveEntry(entry) {
    const oldPath = currentPath ? currentPath + "/" + entry.name : entry.name;
    const dest = await showMoveDirPicker(oldPath, entry.name);
    if (!dest && dest !== "") return;
    const newPath = dest ? dest + "/" + entry.name : entry.name;
    if (newPath === oldPath) return;
    try {
        await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(oldPath) + "/rename", {new_path: newPath});
        if (currentFile === oldPath) currentFile = newPath;
        showToast(tr("Moved to") + " " + (dest || "/"));
        loadFiles();
    } catch (e) { showToast(tr("Move failed") + ": " + (e.message || "error")); }
}

function showMoveDirPicker(oldPath, fileName) {
    return new Promise(resolve => {
        const dlg = document.createElement("dialog");
        dlg.style.cssText = "min-width:340px;max-width:440px;border-radius:8px;border:1px solid #ddd;padding:0;box-shadow:0 8px 32px rgba(0,0,0,.18)";
        let browsePath = "";
        const render = async () => {
            const dirs = await api("GET", "/sites/" + currentSite.slug + "/files" + (browsePath ? "?path=" + encodeURIComponent(browsePath) : ""));
            const dirList = dirs.filter(d => d.is_dir);
            const pathDisplay = "/" + (browsePath || "");
            dlg.innerHTML = `
                <div style="padding:14px 18px 10px;border-bottom:1px solid #eee">
                    <div style="font-weight:600;font-size:14px;margin-bottom:6px">Move "${esc(fileName)}" to:</div>
                    <div style="font-size:12px;color:#666;font-family:monospace">${esc(pathDisplay)}</div>
                </div>
                <ul class="move-dir-list" style="list-style:none;padding:4px;margin:0;max-height:260px;overflow-y:auto"></ul>
                <div style="padding:10px 18px;border-top:1px solid #eee;display:flex;justify-content:flex-end;gap:8px">
                    <button class="move-cancel" style="padding:6px 14px;border:1px solid #ddd;border-radius:4px;background:#fff;cursor:pointer">Cancel</button>
                    <button class="move-here" style="padding:6px 14px;border:none;border-radius:4px;background:#2563eb;color:#fff;cursor:pointer">Move here</button>
                </div>`;
            const list = dlg.querySelector(".move-dir-list");
            if (browsePath) {
                const li = document.createElement("li");
                li.style.cssText = "padding:7px 12px;cursor:pointer;border-radius:4px;font-size:13px;display:flex;align-items:center;gap:6px";
                li.innerHTML = `<span>\u{1F4C1}</span><span>..</span>`;
                li.onmouseenter = () => li.style.background = "#f0f4ff";
                li.onmouseleave = () => li.style.background = "";
                li.onclick = () => { const p = browsePath.split("/"); p.pop(); browsePath = p.join("/"); render(); };
                list.appendChild(li);
            }
            dirList.forEach(d => {
                const dirPath = browsePath ? browsePath + "/" + d.name : d.name;
                if (dirPath === oldPath) return; // can't move into itself
                const li = document.createElement("li");
                li.style.cssText = "padding:7px 12px;cursor:pointer;border-radius:4px;font-size:13px;display:flex;align-items:center;gap:6px";
                li.innerHTML = `<span>\u{1F4C1}</span><span>${esc(d.name)}</span>`;
                li.onmouseenter = () => li.style.background = "#f0f4ff";
                li.onmouseleave = () => li.style.background = "";
                li.onclick = () => { browsePath = dirPath; render(); };
                list.appendChild(li);
            });
            if (dirList.length === 0 && !browsePath) {
                const li = document.createElement("li");
                li.style.cssText = "padding:7px 12px;font-size:12px;color:#999";
                li.textContent = "(no subdirectories)";
                list.appendChild(li);
            }
            dlg.querySelector(".move-cancel").onclick = () => { dlg.close(); dlg.remove(); resolve(null); };
            dlg.querySelector(".move-here").onclick = () => { dlg.close(); dlg.remove(); resolve(browsePath); };
        };
        document.body.appendChild(dlg);
        dlg.showModal();
        dlg.addEventListener("close", () => { dlg.remove(); resolve(null); });
        render();
    });
}

function chooseExtractTarget(fileName) {
    return new Promise(resolve => {
        const dlg = document.createElement("dialog");
        dlg.style.cssText = "min-width:360px;max-width:460px;border-radius:8px;border:1px solid #ddd;padding:0;box-shadow:0 8px 32px rgba(0,0,0,.18)";
        dlg.innerHTML = `
            <div style="padding:16px 18px 10px;border-bottom:1px solid #eee">
                <div style="font-weight:600;font-size:15px">${esc(tr("Extract archive"))}</div>
                <div style="font-size:13px;color:#666;margin-top:6px">${esc(fileName)}</div>
            </div>
            <div style="padding:14px 18px;display:flex;flex-direction:column;gap:8px">
                <button class="extract-current" style="padding:9px 12px;text-align:left;border:1px solid #d0d7de;border-radius:6px;background:#fff;cursor:pointer">${esc(tr("Extract to current directory"))}</button>
                <button class="extract-subdir" style="padding:9px 12px;text-align:left;border:1px solid #d0d7de;border-radius:6px;background:#fff;cursor:pointer">${esc(tr("Extract to same-named folder"))}</button>
            </div>
            <div style="padding:10px 18px;border-top:1px solid #eee;display:flex;justify-content:flex-end">
                <button class="extract-cancel" style="padding:6px 14px;border:1px solid #ddd;border-radius:4px;background:#fff;cursor:pointer">${esc(tr("Cancel"))}</button>
            </div>`;
        const finish = value => { dlg.close(); dlg.remove(); resolve(value); };
        dlg.querySelector(".extract-current").onclick = () => finish("current");
        dlg.querySelector(".extract-subdir").onclick = () => finish("subdir");
        dlg.querySelector(".extract-cancel").onclick = () => finish(null);
        dlg.addEventListener("cancel", e => { e.preventDefault(); finish(null); }, {once: true});
        document.body.appendChild(dlg);
        dlg.showModal();
    });
}

function chooseExtractConflict(conflicts) {
    return new Promise(resolve => {
        const dlg = document.createElement("dialog");
        dlg.style.cssText = "min-width:380px;max-width:520px;border-radius:8px;border:1px solid #ddd;padding:0;box-shadow:0 8px 32px rgba(0,0,0,.18)";
        const shown = conflicts.slice(0, 8).map(item => `<li>${esc(item)}</li>`).join("");
        const extra = conflicts.length > 8 ? `<li>${esc(tr("and more"))}</li>` : "";
        dlg.innerHTML = `
            <div style="padding:16px 18px 10px;border-bottom:1px solid #eee">
                <div style="font-weight:600;font-size:15px">${esc(tr("Archive conflicts detected"))}</div>
                <div style="font-size:13px;color:#666;margin-top:6px">${esc(tr("The following files already exist and may be overwritten:"))}</div>
                <ul style="font-size:12px;max-height:120px;overflow:auto;margin:8px 0 0;padding-left:20px">${shown}${extra}</ul>
            </div>
            <div style="padding:14px 18px;display:flex;flex-direction:column;gap:8px">
                <button class="extract-overwrite" style="padding:9px 12px;text-align:left;border:1px solid #d0d7de;border-radius:6px;background:#fff;cursor:pointer">${esc(tr("Overwrite same-named files"))}</button>
                <button class="extract-new-dir" style="padding:9px 12px;text-align:left;border:1px solid #d0d7de;border-radius:6px;background:#fff;cursor:pointer">${esc(tr("Extract to a new directory"))}</button>
            </div>
            <div style="padding:10px 18px;border-top:1px solid #eee;display:flex;justify-content:flex-end">
                <button class="extract-cancel" style="padding:6px 14px;border:1px solid #ddd;border-radius:4px;background:#fff;cursor:pointer">${esc(tr("Cancel"))}</button>
            </div>`;
        const finish = value => { dlg.close(); dlg.remove(); resolve(value); };
        dlg.querySelector(".extract-overwrite").onclick = () => finish("current");
        dlg.querySelector(".extract-new-dir").onclick = () => finish("subdir");
        dlg.querySelector(".extract-cancel").onclick = () => finish(null);
        dlg.addEventListener("cancel", e => { e.preventDefault(); finish(null); }, {once: true});
        document.body.appendChild(dlg);
        dlg.showModal();
    });
}

async function extractEntry(filePath, target) {
    const fileName = filePath.split("/").pop();
    let selected = target || await chooseExtractTarget(fileName);
    if (!selected) return;
    let overwrite = false;
    try {
        let preview = await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "/extract/preview", {target: selected});
        if (selected === "current" && preview.has_conflicts) {
            selected = await chooseExtractConflict(preview.conflicts || []);
            if (!selected) return;
            overwrite = selected === "current";
            preview = await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "/extract/preview", {target: selected});
        }
        await api("POST", "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "/extract", {target: selected, overwrite});
        showToast(tr("Extracted"));
        loadFiles();
    } catch (e) {
        showToast(tr("Extract failed: ") + (e.message || "unknown error"));
    }
}

// Fetch the file's absolute on-disk path from the server and copy it to the
// clipboard. linkTarget=true copies the symlink's raw target instead.
async function copyFileRealPath(filePath, linkTarget) {
    try {
        const res = await api("GET", "/sites/" + currentSite.slug + "/files/" + encPath(filePath) + "/realpath");
        const value = linkTarget ? res.link_target : res.path;
        if (!value) { showToast(linkTarget ? "No link target" : "No path"); return; }
        await copyToClipboard(value);
        showToast("Copied: " + value);
    } catch (e) { showToast("Copy failed: " + (e.message || "error")); }
}

function newFile() {
    const name = prompt("File name:");
    if (!name) return;
    const path = currentPath ? currentPath + "/" + name : name;
    api("POST", "/sites/" + currentSite.slug + "/files", { path, content: "" }).then(() => loadFiles());
}

function newDir() {
    const name = prompt("Directory name:");
    if (!name) return;
    const path = currentPath ? currentPath + "/" + name : name;
    api("POST", "/sites/" + currentSite.slug + "/files", { path, is_dir: true }).then(() => loadFiles());
}

function linkDir() {
    if (currentUserRole !== "root") {
        showToast(tr("Root only"));
        return;
    }
    if (currentSite && ((currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands")) {
        showToast(tr("Proxy sites cannot create host links"));
        return;
    }
    const target = prompt("Absolute path of local file or directory to link:");
    if (!target) return;
    if (!target.startsWith("/")) {
        showToast("Path must be absolute (start with /)");
        return;
    }
    let name = prompt("Link name in workspace:", target.replace(/\/+$/, "").split("/").pop() || "link");
    if (!name) return;
    if (name.includes("/")) {
        showToast("Link name cannot contain /");
        return;
    }
    const path = currentPath ? currentPath + "/" + name : name;
    api("POST", "/sites/" + currentSite.slug + "/files", { path, is_link: true, target })
        .then(() => {
            showToast("Linked");
            loadFiles();
        })
        .catch(e => showToast("Link failed: " + (e.message || "error")));
}

let fileUploadInFlight = false;

function setFileUploadUiIdle() {
    const panel = document.getElementById("file-panel");
    const progress = document.getElementById("file-upload-progress");
    const bar = document.getElementById("file-upload-progress-bar");
    const label = document.getElementById("file-upload-progress-label");
    if (panel) panel.classList.remove("uploading", "drop-active");
    if (progress) { progress.classList.add("hidden"); progress.setAttribute("aria-hidden", "true"); }
    if (bar) bar.style.width = "0%";
    if (label) label.textContent = "Uploading…";
}

function setFileUploadUiBusy(pct, text) {
    const panel = document.getElementById("file-panel");
    const progress = document.getElementById("file-upload-progress");
    const bar = document.getElementById("file-upload-progress-bar");
    const label = document.getElementById("file-upload-progress-label");
    if (panel) panel.classList.add("uploading");
    if (progress) { progress.classList.remove("hidden"); progress.setAttribute("aria-hidden", "false"); }
    if (bar) bar.style.width = Math.max(0, Math.min(100, pct || 0)) + "%";
    if (label) label.textContent = text || "Uploading…";
}

function xhrPostForm(url, formData, onProgress) {
    return new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open("POST", url, true);
        xhr.withCredentials = true;
        xhr.upload.onprogress = (e) => {
            if (!onProgress) return;
            if (e.lengthComputable) onProgress(e.loaded, e.total);
            else onProgress(e.loaded, 0);
        };
        xhr.onload = () => resolve({ status: xhr.status, text: xhr.responseText || "" });
        xhr.onerror = () => reject(new Error("network error"));
        xhr.onabort = () => reject(new Error("upload aborted"));
        xhr.send(formData);
    });
}

function setupFileDropZone() {
    const panel = document.getElementById("file-panel");
    panel.addEventListener("dragover", (e) => {
        e.preventDefault();
        if (fileUploadInFlight) return;
        panel.classList.add("drop-active");
    });
    panel.addEventListener("dragleave", (e) => {
        if (!panel.contains(e.relatedTarget)) panel.classList.remove("drop-active");
    });
    panel.addEventListener("drop", async (e) => {
        e.preventDefault();
        panel.classList.remove("drop-active");
        if (fileUploadInFlight || !currentSite || !e.dataTransfer.files.length) return;
        const dropPath = currentPath;
        const siteSlug = currentSite.slug;
        const files = Array.from(e.dataTransfer.files);
        if (!files.length) return;

        fileUploadInFlight = true;
        const totalBytes = files.reduce((sum, f) => sum + (f.size || 0), 0) || 1;
        let completedBytes = 0;
        let failed = 0;

        const updateOverall = (fileIndex, fileLoaded, fileTotal, fileName) => {
            const curTotal = fileTotal || files[fileIndex].size || 0;
            const curLoaded = Math.min(fileLoaded || 0, curTotal || fileLoaded || 0);
            const overall = completedBytes + curLoaded;
            const pct = Math.min(99, Math.round(overall / totalBytes * 100));
            const n = files.length;
            const prefix = n > 1 ? (fileIndex + 1) + "/" + n + " " : "";
            setFileUploadUiBusy(pct, "Uploading " + prefix + fileName + " · " + pct + "%");
        };

        setFileUploadUiBusy(0, "Uploading 0%");
        try {
            for (let i = 0; i < files.length; i++) {
                const file = files[i];
                const form = new FormData();
                form.append("file", file);
                form.append("path", dropPath ? dropPath + "/" + file.name : file.name);
                form.append("no_overwrite", "1");
                updateOverall(i, 0, file.size || 0, file.name);
                try {
                    const resp = await xhrPostForm(
                        API + "/sites/" + siteSlug + "/files",
                        form,
                        (loaded, total) => updateOverall(i, loaded, total || file.size || 0, file.name)
                    );
                    if (resp.status < 200 || resp.status >= 300) failed++;
                } catch (_) {
                    failed++;
                }
                completedBytes += file.size || 0;
            }
            setFileUploadUiBusy(100, failed ? ("Done · " + failed + " failed") : "Done");
            await loadFiles();
        } finally {
            setTimeout(() => {
                setFileUploadUiIdle();
                fileUploadInFlight = false;
            }, failed ? 900 : 250);
        }
    });
}


// Site CRUD
let pendingSiteArchive = null;
let siteImportInFlight = false;
let newSiteMode = "menu";
let cloneOperationId = null;
let clonePollTimer = null;
let autoCloneIdentity = {name: "", slug: ""};
let newSiteFolderId = null;

async function finishNewSite(site) {
    const folderId = newSiteFolderId;
    if (!site || !site.slug) return;
    try {
        await loadSites();
        if (folderId && (siteSidebar.folders || []).some((folder) => folder.id === folderId)) {
            moveSiteIntoFolder(site.slug, folderId);
            renderSiteList();
            // Persist before selectSite schedules another loadSites() with server prefs.
            if (siteReorderTimer) { clearTimeout(siteReorderTimer); siteReorderTimer = null; }
            await api("POST", "/sites/reorder", {
                slugs: flattenSidebarSlugs(siteSidebar), sidebar: siteSidebar,
            });
        }
    } catch (e) {
        // Creation succeeded; do not report a failed create/import/clone or retry it.
        showToast(tr("Site created, but sidebar layout could not be saved") + ": " + e.message);
    }
    selectSite(site);
}

function cloneProjectNameFromUrl(value) {
    let url = (value || "").trim().replace(/[\\/]+$/, "");
    if (!url) return "";
    const hash = url.lastIndexOf("#");
    if (hash >= 0) url = url.slice(0, hash);
    const query = url.lastIndexOf("?");
    if (query >= 0) url = url.slice(0, query);
    const slash = Math.max(url.lastIndexOf("/"), url.lastIndexOf(":"));
    let name = slash >= 0 ? url.slice(slash + 1) : url;
    try { name = decodeURIComponent(name); } catch (_) {}
    if (name.toLowerCase().endsWith(".git")) name = name.slice(0, -4);
    return name.trim();
}

function cloneSlugFromProjectName(name) {
    return (name || "")
        .replace(/[^a-zA-Z0-9_-]+/g, "-")
        .replace(/-+/g, "-")
        .replace(/^[^a-zA-Z0-9]+/, "")
        .slice(0, 128);
}

function updateCloneIdentityFromUrl() {
    const url = document.getElementById("input-clone-url");
    const nameInput = document.getElementById("input-clone-name");
    const slugInput = document.getElementById("input-clone-slug");
    if (!url || !nameInput || !slugInput) return;
    const name = cloneProjectNameFromUrl(url.value);
    const slug = cloneSlugFromProjectName(name);
    if (!name || !slug) return;
    if (!nameInput.value.trim() || nameInput.value.trim() === autoCloneIdentity.name) nameInput.value = name;
    if (!slugInput.value.trim() || slugInput.value.trim() === autoCloneIdentity.slug) slugInput.value = slug;
    autoCloneIdentity = {name, slug};
}

function setNewSiteMode(mode) {
    newSiteMode = mode;
    const menu = document.getElementById("new-site-menu");
    const empty = document.getElementById("new-site-empty-form");
    const clone = document.getElementById("new-site-clone-form");
    const upload = document.getElementById("site-upload-zone");
    if (menu) menu.classList.toggle("hidden", mode !== "menu");
    if (empty) empty.classList.toggle("hidden", mode !== "empty" && mode !== "archive");
    if (clone) clone.classList.toggle("hidden", mode !== "clone");
    if (upload) upload.classList.toggle("hidden", mode !== "archive");
    const btn = document.getElementById("btn-confirm-site");
    if (btn && !siteImportInFlight && !cloneOperationId) btn.textContent = mode === "clone" ? tr("Clone") : mode === "archive" ? tr("Import") : tr("Create");
}

function showNewSiteDialog() {
    // Snapshot the selected site's group before asynchronous creation starts.
    newSiteFolderId = (siteSidebar.folders || []).find((folder) =>
        currentSite && (siteSidebar.children?.[folder.id] || []).includes(currentSite.slug))?.id || null;
    document.getElementById("input-site-name").value = "";
    document.getElementById("input-site-slug").value = "";
    ["input-clone-url", "input-clone-name", "input-clone-slug", "input-clone-branch"].forEach(id => { const el = document.getElementById(id); if (el) el.value = ""; });
    const depth = document.getElementById("input-clone-depth");
    if (depth) depth.value = "1";
    const status = document.getElementById("site-upload-status");
    if (status) { status.textContent = ""; status.classList.add("hidden"); status.style.color = ""; }
    const cloneStatus = document.getElementById("clone-status");
    if (cloneStatus) { cloneStatus.textContent = ""; cloneStatus.classList.add("hidden"); cloneStatus.style.color = ""; }
    const cloneLog = document.getElementById("clone-log");
    if (cloneLog) { cloneLog.textContent = ""; cloneLog.classList.add("hidden"); }
    pendingSiteArchive = null;
    siteImportInFlight = false;
    cloneOperationId = null;
    autoCloneIdentity = {name: "", slug: ""};
    if (clonePollTimer) { clearTimeout(clonePollTimer); clonePollTimer = null; }
    setSiteImportUiIdle();
    setNewSiteMode("menu");
    const btn = document.getElementById("btn-confirm-site");
    if (btn) { btn.textContent = tr("Create"); btn.disabled = false; }
    document.getElementById("dialog-new-site").showModal();
}

async function downloadCurrentSite() {
    if (!currentSite) return;
    try {
        const resp = await fetch(API + "/sites/" + currentSite.slug + "/download", {credentials: "same-origin"});
        if (!resp.ok) {
            const text = await resp.text();
            alert("Download failed: " + (text || resp.status));
            return;
        }
        const blob = await resp.blob();
        const cd = resp.headers.get("Content-Disposition") || "";
        const m = cd.match(/filename=([^;]+)/);
        const filename = (m && m[1].trim().replace(/^"(.*)"$/, "$1")) || (currentSite.slug + ".luansite.tar.gz");
        const a = document.createElement("a");
        a.href = URL.createObjectURL(blob);
        a.download = filename;
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(a.href), 5000);
    } catch (e) {
        alert("Download failed: " + e.message);
    }
}

function uploadStatusEl() { return document.getElementById("site-upload-status"); }
function showUploadStatus(msg, isError) {
    const status = uploadStatusEl();
    if (!status) return;
    status.textContent = msg;
    status.classList.toggle("hidden", !msg);
    status.style.color = isError ? "#c62828" : "";
}

function setSiteImportUiIdle() {
    const zone = document.getElementById("site-upload-zone");
    const progress = document.getElementById("site-upload-progress");
    const bar = document.getElementById("site-upload-progress-bar");
    const label = document.getElementById("site-upload-progress-label");
    const pick = document.getElementById("btn-pick-site-archive");
    const cancel = document.getElementById("btn-cancel-site");
    if (zone) zone.classList.remove("uploading");
    if (progress) { progress.classList.add("hidden"); progress.setAttribute("aria-hidden", "true"); }
    if (bar) bar.style.width = "0%";
    if (label) label.textContent = "Uploading…";
    if (pick) pick.disabled = false;
    if (cancel) cancel.disabled = false;
}

function setSiteImportUiBusy(pct, text) {
    const zone = document.getElementById("site-upload-zone");
    const progress = document.getElementById("site-upload-progress");
    const bar = document.getElementById("site-upload-progress-bar");
    const label = document.getElementById("site-upload-progress-label");
    const pick = document.getElementById("btn-pick-site-archive");
    const cancel = document.getElementById("btn-cancel-site");
    const btn = document.getElementById("btn-confirm-site");
    if (zone) zone.classList.add("uploading");
    if (progress) { progress.classList.remove("hidden"); progress.setAttribute("aria-hidden", "false"); }
    if (bar) bar.style.width = Math.max(0, Math.min(100, pct || 0)) + "%";
    if (label) label.textContent = text || "Uploading…";
    if (pick) pick.disabled = true;
    if (cancel) cancel.disabled = true;
    if (btn) btn.disabled = true;
}

function setPendingSiteArchive(file) {
    if (siteImportInFlight) return;
    pendingSiteArchive = file || null;
    const btn = document.getElementById("btn-confirm-site");
    const nameInput = document.getElementById("input-site-name");
    if (file) {
        showUploadStatus("Selected: " + file.name + " (" + Math.round(file.size / 1024) + " KB). Fill Name/Slug above (optional) and click Import.");
        if (btn) { btn.textContent = "Import"; btn.disabled = false; }
        if (nameInput) nameInput.required = false;
    } else {
        showUploadStatus("");
        if (btn) { btn.textContent = "Create"; btn.disabled = false; }
        if (nameInput) nameInput.required = true;
    }
}

function xhrPostFile(url, file, onProgress) {
    return new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open("POST", url, true);
        xhr.withCredentials = true;
        xhr.setRequestHeader("Content-Type", "application/octet-stream");
        xhr.upload.onprogress = (e) => {
            if (!onProgress) return;
            if (e.lengthComputable) {
                onProgress(Math.round(e.loaded / e.total * 100), e.loaded, e.total);
            } else {
                onProgress(null, e.loaded, 0);
            }
        };
        xhr.onload = () => {
            resolve({ status: xhr.status, text: xhr.responseText || "" });
        };
        xhr.onerror = () => reject(new Error("network error"));
        xhr.onabort = () => reject(new Error("upload aborted"));
        xhr.send(file);
    });
}

async function importPendingSiteArchive() {
    const file = pendingSiteArchive;
    if (!file || siteImportInFlight) return false;
    siteImportInFlight = true;
    const slugOverride = document.getElementById("input-site-slug").value.trim();
    const nameOverride = document.getElementById("input-site-name").value.trim();
    const btn = document.getElementById("btn-confirm-site");
    if (btn) { btn.disabled = true; btn.textContent = "Importing…"; }
    showUploadStatus("");
    setSiteImportUiBusy(0, "Uploading 0%");
    try {
        const params = new URLSearchParams();
        if (slugOverride) params.set("slug", slugOverride);
        if (nameOverride) params.set("name", nameOverride);
        const url = API + "/sites/upload" + (params.toString() ? "?" + params.toString() : "");
        const resp = await xhrPostFile(url, file, (pct, loaded, total) => {
            if (pct == null) {
                const mb = (loaded / 1024 / 1024).toFixed(1);
                setSiteImportUiBusy(Math.min(95, Math.round(loaded / Math.max(file.size, 1) * 100)), "Uploading " + mb + " MB");
            } else {
                setSiteImportUiBusy(Math.min(99, pct), "Uploading " + pct + "%");
            }
        });
        setSiteImportUiBusy(100, "Importing…");
        let data = null;
        try { data = JSON.parse(resp.text); } catch (_) {}
        if (resp.status < 200 || resp.status >= 300) {
            showUploadStatus("Import failed: " + ((data && data.error) || resp.text || resp.status), true);
            setSiteImportUiIdle();
            if (btn) { btn.disabled = false; btn.textContent = "Import"; }
            return false;
        }
        pendingSiteArchive = null;
        document.getElementById("dialog-new-site").close();
        setSiteImportUiIdle();
        await finishNewSite(data);
        return true;
    } catch (e) {
        showUploadStatus("Import failed: " + e.message, true);
        setSiteImportUiIdle();
        if (btn) { btn.disabled = false; btn.textContent = "Import"; }
        return false;
    } finally {
        siteImportInFlight = false;
    }
}

function updateCloneLog(logs) {
    const log = document.getElementById("clone-log");
    if (!log || !logs) return;
    const changed = log.textContent !== logs;
    log.textContent = logs;
    log.classList.remove("hidden");
    if (changed) log.scrollTop = log.scrollHeight;
}

async function pollCloneStatus() {
    if (!cloneOperationId) return;
    try {
        const data = await api("GET", "/sites/clone/" + encodeURIComponent(cloneOperationId));
        updateCloneLog(data.logs);
        const status = document.getElementById("clone-status");
        if (status) {
            status.textContent = tr("Clone status: ") + tr(data.status || "unknown") + (data.error ? " — " + data.error : "");
            status.classList.remove("hidden");
            status.style.color = data.status === "failed" ? "#c62828" : "";
        }
        if (data.status === "completed") {
            const site = data.site;
            cloneOperationId = null;
            if (site) { document.getElementById("dialog-new-site").close(); await finishNewSite(site); }
            return;
        }
        if (data.status === "failed" || data.status === "cancelled") {
            const btn = document.getElementById("btn-confirm-site");
            if (btn) { btn.disabled = false; btn.textContent = tr("Clone"); }
            cloneOperationId = null;
            return;
        }
        clonePollTimer = setTimeout(pollCloneStatus, 800);
    } catch (e) {
        const status = document.getElementById("clone-status");
        if (status) { status.textContent = tr("Clone status unavailable: ") + e.message; status.classList.remove("hidden"); status.style.color = "#c62828"; }
        clonePollTimer = setTimeout(pollCloneStatus, 2000);
    }
}

async function startCloneSite() {
    if (cloneOperationId) return;
    const url = document.getElementById("input-clone-url").value.trim();
    const name = document.getElementById("input-clone-name").value.trim();
    const slug = document.getElementById("input-clone-slug").value.trim();
    const branch = document.getElementById("input-clone-branch").value.trim();
    const depth = Number(document.getElementById("input-clone-depth").value || 1);
    const status = document.getElementById("clone-status");
    if (!url || !slug) { if (status) { status.textContent = tr("Repository URL and slug are required"); status.classList.remove("hidden"); status.style.color = "#c62828"; } return; }
    const btn = document.getElementById("btn-confirm-site");
    if (btn) { btn.disabled = true; btn.textContent = tr("Cloning…"); }
    if (status) { status.textContent = tr("Preparing clone…"); status.classList.remove("hidden"); status.style.color = ""; }
    try {
        const data = await api("POST", "/sites/clone", {url, name, slug, branch: branch || undefined, depth});
        cloneOperationId = data.operation_id;
        await pollCloneStatus();
    } catch (e) {
        if (status) { status.textContent = tr("Clone failed: ") + e.message; status.classList.remove("hidden"); status.style.color = "#c62828"; }
        if (btn) { btn.disabled = false; btn.textContent = tr("Clone"); }
    }
}

async function cancelCloneSite() {
    if (!cloneOperationId) return;
    const id = cloneOperationId;
    cloneOperationId = null;
    if (clonePollTimer) { clearTimeout(clonePollTimer); clonePollTimer = null; }
    try { await api("POST", "/sites/clone/" + encodeURIComponent(id) + "/cancel"); } catch (_) {}
    const status = document.getElementById("clone-status");
    if (status) { status.textContent = tr("Clone cancelled"); status.classList.remove("hidden"); }
    const btn = document.getElementById("btn-confirm-site");
    if (btn) { btn.disabled = false; btn.textContent = tr("Clone"); }
}

async function createSite(opts) {
    if (siteImportInFlight || cloneOperationId) return;
    if (newSiteMode === "clone") { await startCloneSite(); return; }
    if (pendingSiteArchive) {
        await importPendingSiteArchive();
        return;
    }
    const name = document.getElementById("input-site-name").value.trim();
    const slug = document.getElementById("input-site-slug").value.trim();
    if (!name) return;
    try {
        const body = { name, slug: slug || undefined, ...opts };
        const site = await api("POST", "/sites", body);
        document.getElementById("dialog-new-site").close();
        await finishNewSite(site);
    } catch (e) {
        if (e.status === 409 && e.data && e.data.conflict === "workspace_exists") {
            document.getElementById("dialog-new-site").close();
            pendingConflictSlug = e.data.slug;
            document.getElementById("dialog-conflict").showModal();
        } else {
            alert(e.message);
        }
    }
}

let pendingConflictSlug = null;

function resolveConflict(mode) {
    document.getElementById("dialog-conflict").close();
    if (!pendingConflictSlug) return;
    document.getElementById("input-site-slug").value = pendingConflictSlug;
    if (mode === "reuse") {
        createSite({ reuse: true });
    } else if (mode === "reset") {
        createSite({ reuse: true, reset: true });
    }
    pendingConflictSlug = null;
}

async function deleteSite() {
    if (!currentSite) return;
    const isProxy = (currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands";
    const msg = isProxy
        ? tr("Permanently delete proxy entry") + " '" + currentSite.name + "'? " + tr("This cannot be undone.")
        : "Move '" + currentSite.name + "' to recycle bin?";
    if (!await confirmModal(msg)) return;
    const deletedSlug = currentSite.slug;
    await api("DELETE", "/sites/" + deletedSlug);
    // Drop local pending/todo mirrors so same-slug recreate does not flash stale UI.
    pendingBySlug[deletedSlug] = null;
    setTodoItems(deletedSlug, []);
    if (chatConn) { if (chatProcessPanel) chatProcessPanel.onTransportClose(); chatConn.disconnect(); chatConn = null; }
    currentSite = null;
    clearEditorState();
    document.getElementById("site-view").classList.add("hidden");
    document.getElementById("empty-state").classList.remove("hidden");
    loadSites();
}

function showRenameSiteDialog() {
    if (!currentSite) return;
    document.getElementById("input-rename-name").value = currentSite.name || "";
    const slugInput = document.getElementById("input-rename-slug");
    slugInput.value = currentSite.slug || "";
    const isProxy = (currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands";
    // Proxy: display name only — slug is bound to remote_binding.
    slugInput.disabled = !!isProxy;
    document.getElementById("dialog-rename-site").showModal();
}

async function renameSite() {
    if (!currentSite) return;
    const name = document.getElementById("input-rename-name").value.trim();
    const isProxy = (currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands";
    const slug = isProxy ? currentSite.slug : document.getElementById("input-rename-slug").value.trim();
    if (!name || !slug) return;
    if (slug === currentSite.slug && name === currentSite.name) {
        document.getElementById("dialog-rename-site").close();
        return;
    }
    if (!isProxy && slug !== currentSite.slug) {
        if (!await confirmModal("Renaming the slug from '" + currentSite.slug + "' to '" + slug + "' will move the workspace folder and stop any active chat session. Continue?")) return;
    }
    try {
        const oldSlug = currentSite.slug;
        const body = isProxy ? { name } : { name, slug };
        const updated = await api("PUT", "/sites/" + oldSlug, body);
        document.getElementById("dialog-rename-site").close();
        if (oldSlug !== updated.slug) {
            // Server drops pending for the old key on stop; clear local mirror too.
            pendingBySlug[oldSlug] = null;
            setTodoItems(oldSlug, []);
        }
        const newSite = {...currentSite, name: updated.name, slug: updated.slug};
        if (chatConn) { if (chatProcessPanel) chatProcessPanel.onTransportClose(); chatConn.disconnect(); chatConn = null; }
        await loadSites();
        selectSite(newSite);
    } catch (e) {
        alert(e.message);
    }
}

// Utilities
function esc(str) {
    const d = document.createElement("div");
    d.textContent = str;
    return d.innerHTML;
}

function tr(str) {
    return window.LuanI18n ? LuanI18n.t(str) : str;
}

// Toasts render inside the top-most open modal <dialog> (top layer) so they are
// not hidden under its backdrop, and sit at the top-center of the viewport.
// kind: "error" | "success" | undefined; error-looking messages auto-detect.
function showToast(msg, kind) {
    const text = tr(msg);
    // Legacy callers pass `true` for errors.
    if (kind === true) kind = "error";
    if (kind !== "error" && kind !== "success") kind = undefined;
    if (!kind && /(fail|error|denied|invalid|失败|错误)/i.test(String(text))) kind = "error";
    const dialogs = Array.from(document.querySelectorAll("dialog[open]"));
    const host = dialogs.length ? dialogs[dialogs.length - 1] : document.body;
    let stack = host.querySelector(":scope > .toast-stack");
    if (!stack) {
        stack = document.createElement("div");
        stack.className = "toast-stack";
        host.appendChild(stack);
    }
    const t = document.createElement("div");
    t.className = "toast" + (kind ? " toast-" + kind : "");
    t.setAttribute("role", kind === "error" ? "alert" : "status");
    t.textContent = text;
    stack.appendChild(t);
    setTimeout(() => {
        t.remove();
        if (!stack.children.length) stack.remove();
    }, kind === "error" ? 6000 : 2500);
}

// Inline message next to the control that triggered it. Reuses one element
// per anchor; pass an empty msg to clear.
function showInlineMessage(anchor, msg, kind) {
    if (!anchor) return;
    let box = anchor.nextElementSibling;
    if (!box || !box.classList.contains("inline-alert")) {
        if (!msg) return;
        box = document.createElement("div");
        box.className = "inline-alert";
        anchor.insertAdjacentElement("afterend", box);
    }
    if (!msg) { box.remove(); return; }
    box.className = "inline-alert inline-alert-" + (kind || "error");
    box.setAttribute("role", kind === "error" || !kind ? "alert" : "status");
    box.textContent = tr(msg);
}

// Chat / Agent
let chatMessages = [];
// Running long tools (exec_*/MCP/bash): toolCallId → {startedAt, timeoutSec?} for live elapsed badge.
let execToolStartedAt = {};
let execRunningTimer = null;
/** Drop live elapsed map + interval (session end / idle / reconnect / site switch). */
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
                `.chat-tool-call[data-tool-call-id="${CSS.escape(String(id))}"] .tool-duration`
            );
            if (el && el.parentNode) el.parentNode.removeChild(el);
        }
    }
}
let chatLoading = false;
let chatThinking = false;
let chatStopping = false;
let reasoningOpenSet = new Set();
let reasoningScrollMap = new Map();
const chatThinkParser = createThinkTagParser();
let chunkTimer = null;
let chatConn = null;
let chatSessionId = null;
let isChatSender = false;
// Per-site chat thread (fork tabs). Default "main".
let chatThreadId = "main";
let chatThreads = []; // [{id,title,ui_hidden,running,ephemeral,...}]
let chatThreadRunning = {}; // thread_id → true (running) | false (explicitly stopped)
let chatThreadUnread = {}; // thread_id → true (finished while not the active tab)
// Tool-created forks (ephemeral=true): no finish yellow / browser notify (main uses fork_result).
let chatThreadEphemeral = {}; // thread_id → true
const ACTIVE_FORK_THREAD_KEY = "luan_active_fork_thread:";

function activeForkThreadKey(slug) {
    return ACTIVE_FORK_THREAD_KEY + String(currentUserId || "anonymous") + ":" + String(slug || "");
}

function loadActiveForkThread(slug) {
    if (!slug) return "";
    try { return localStorage.getItem(activeForkThreadKey(slug)) || ""; } catch (_) { return ""; }
}

function saveActiveForkThread(slug, threadId) {
    if (!slug) return;
    try {
        if (threadId && threadId !== "main" && isRestorableForkThreadId(threadId)) {
            localStorage.setItem(activeForkThreadKey(slug), threadId);
        } else if (!threadId || threadId === "main") {
            localStorage.removeItem(activeForkThreadKey(slug));
        }
    } catch (_) {}
}

function isRestorableForkThreadId(threadId) {
    const id = String(threadId || "");
    return !!id && id !== "main" && id.indexOf("im_") !== 0 && id.indexOf("cron_") !== 0;
}

function isRestorableForkThread(thread) {
    if (!thread || !thread.id || !isRestorableForkThreadId(thread.id)) return false;
    if (thread.ui_hidden || thread.archived || thread.ephemeral) return false;
    return true;
}

function getRestorableForkThread(slug) {
    const wanted = loadActiveForkThread(slug);
    if (!wanted) return null;
    for (let i = 0; i < chatThreads.length; i++) {
        const thread = chatThreads[i];
        if (thread && thread.id === wanted && isRestorableForkThread(thread)) return thread;
    }
    saveActiveForkThread(slug, null);
    return null;
}

function getChatThreadId() {
    return chatThreadId || "main";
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

// Slug green = ANY fork tab running (not only the active tab).
function anyChatThreadRunning() {
    for (const id in chatThreadRunning) {
        if (chatThreadRunning[id] === true) return true;
    }
    if (Array.isArray(chatThreads)) {
        for (let i = 0; i < chatThreads.length; i++) {
            const t = chatThreads[i];
            if (!t || !t.id) continue;
            // Explicit client map wins (including explicit false).
            if (Object.prototype.hasOwnProperty.call(chatThreadRunning, t.id)) continue;
            if (t.running) return true;
        }
    }
    return false;
}

// Recompute sidebar green for the open site from per-thread running map.
// history_begin(active=false) on an idle fork must NOT clear green while main still runs.
function syncSlugRunningFromThreads(slug) {
    if (!slug) return;
    if (currentSite && currentSite.slug && currentSite.slug !== slug) return;
    if (anyChatThreadRunning()) {
        setSiteChatRunning(slug, true);
        return;
    }
    // Demote green only when we have per-thread entries and none are running.
    // Empty map → keep existing siteChatRunning (admin snapshot / other sources).
    let tracked = 0;
    for (const _id in chatThreadRunning) { tracked++; break; }
    if (tracked > 0) setSiteChatRunning(slug, false);
}

// Single transition point for per-thread dots: green (running) → yellow (unread)
// when a non-active thread finishes; viewing the tab clears yellow. Also drives
// the slug-level yellow/green dots so the sidebar reflects fork tabs.
function setChatThreadRunning(threadId, running, opts) {
    if (!threadId) return;
    if (running) {
        chatThreadRunning[threadId] = true;
        // A new turn supersedes the previous finished turn's expiry countdown.
        // The next final done event will arm a fresh expiry for this thread.
        if (currentSite && currentSite.slug) {
            clearSiteUnreadExpiry(currentSite.slug, threadId);
        }
        if (chatThreadUnread[threadId] && currentSite && currentSite.slug) {
            clearThreadUnread(currentSite.slug, threadId);
            syncSlugUnreadFromThreads();
        }
    } else {
        const wasRunning = chatThreadRunning[threadId] === true;
        // Avoid inserting bare false for never-run tabs (idle fork history): that
        // would make sync think "all tracked threads idle" and wipe site green
        // while main still runs with only snapshot-level knowledge.
        if (wasRunning || Object.prototype.hasOwnProperty.call(chatThreadRunning, threadId)) {
            chatThreadRunning[threadId] = false;
        }
        if (wasRunning) {
            const silent = isEphemeralChatThread(threadId);
            const viewed = threadId === getChatThreadId();
            const isFinishEvent = !!(opts && opts.finishEvent);
            const finOpts = Object.assign({ threadId: threadId, silent: silent, ephemeral: silent }, opts || {});
            if (silent) {
                // Tool fork: drop any stale yellow; no banner/OS notify.
                if (chatThreadUnread[threadId] && currentSite && currentSite.slug) {
                    clearThreadUnread(currentSite.slug, threadId);
                    syncSlugUnreadFromThreads();
                }
            } else if (isFinishEvent && !viewed && currentSite && currentSite.slug) {
                markThreadUnread(currentSite.slug, threadId, finOpts.promptCacheTtl);
                markSiteThreadFinished(currentSite.slug, false, finOpts);
            } else if (isFinishEvent && currentSite && currentSite.slug) {
                markSiteThreadFinished(currentSite.slug, true, finOpts);
            }
        }
    }
    if (currentSite && currentSite.slug) {
        syncSlugRunningFromThreads(currentSite.slug);
    }
}

function withChatThread(body) {
    const b = body && typeof body === "object" ? Object.assign({}, body) : {};
    b.thread_id = getChatThreadId();
    return b;
}

function renderChatThreadTabs() {
    const tabs = document.getElementById("chat-thread-tabs");
    if (!tabs) return;
    const list = Array.isArray(chatThreads) ? chatThreads.filter(t => t && !t.ui_hidden && !t.archived) : [];
    // Always show main even if list empty (pre-list_threads).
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
        // running: explicit client state wins over (possibly stale) server list flag.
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
    // Dashed "Fork" pill at end of tab row — click forks current thread into a solid tab.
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
    if (!currentSite) return;
    const includeHidden = !!(opts && opts.includeHidden);
    try {
        const res = await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({
            list_threads: true,
            include_hidden: includeHidden || undefined,
        }));
        if (!res || !res.ok) return;
        chatThreads = Array.isArray(res.threads) ? res.threads : [];
        const prevRunning = chatThreadRunning;
        chatThreadRunning = {};
        chatThreadEphemeral = {};
        for (let i = 0; i < chatThreads.length; i++) {
            const t = chatThreads[i];
            if (!t || !t.id) continue;
            if (t.running) chatThreadRunning[t.id] = true;
            if (t.ephemeral) chatThreadEphemeral[t.id] = true;
        }
        // Threads that were running and no longer are: finished while we were not
        // watching the event stream → mark unread + notify unless active / ephemeral.
        for (const id of Object.keys(prevRunning)) {
            if (prevRunning[id] === true && chatThreadRunning[id] !== true) {
                chatThreadRunning[id] = false;
                if (currentSite && currentSite.slug) {
                    if (isEphemeralChatThread(id)) {
                        if (chatThreadUnread[id]) {
                            clearThreadUnread(currentSite.slug, id);
                        }
                    } else if (id !== getChatThreadId()) {
                        // A refresh can observe a stale running snapshot, but it has no
                        // provider TTL or completion event. Let the real done event own
                        // unread state and finish UI instead of creating a fallback.
                    } else {
                        // The active thread's real done event owns finish UI. A refresh
                        // fallback must not recreate it with the default five-minute TTL.
                    }
                }
            }
        }
        // Ensure active thread still exists / visible; if hidden, keep id for reopen.
        // Drop unread for closed/deleted threads so slug yellow matches visible tabs.
        pruneThreadUnreadToVisibleTabs();
        renderChatThreadTabs();
        syncSlugUnreadFromThreads();
        if (currentSite && currentSite.slug) syncSlugRunningFromThreads(currentSite.slug);
        const restore = getRestorableForkThread(currentSite.slug);
        if (restore && restore.id !== getChatThreadId()) await switchChatThread(restore.id);
    } catch (e) { /* ignore */ }
}

async function switchChatThread(threadId) {
    if (!currentSite || !threadId) return;
    if (threadId === getChatThreadId()) return;
    chatThreadId = threadId;
    const selectedThread = chatThreads.find(t => t && t.id === threadId);
    if (threadId === "main" || isRestorableForkThread(selectedThread)) {
        saveActiveForkThread(currentSite.slug, threadId === "main" ? null : threadId);
    }
    // Auto-Hook is main-thread only — hide/show the widget when switching tabs.
    updateAutoHookVisibility();
    // Opening the tab counts as viewing: clear its unread (yellow) dot, then
    // reconcile the slug dot with any remaining unviewed fork tabs.
    clearThreadUnread(currentSite.slug, threadId);
    updateChatExpiryProgress();
    syncSlugUnreadFromThreads();
    chatMessages = [];
    chatLoading = false;
    chatThinking = false;
    chatStopping = false;
    chatSessionId = null;
    isChatSender = false;
    clearExecToolRunning();
    _lastChatUsage = null;
    if (typeof updateUsageDisplay === "function") {
        updateUsageDisplay("chat-usage", null, chatProviders || [], "");
    }
    // Drop card mounts from the previous thread (persistent widgets stay server-side).
    if (chatCardRegistry) chatCardRegistry.markAllOutdated();
    if (chatUiEventBus) chatUiEventBus.dropAll();
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    // chatList.clear() is map-only (keeps DOM for reconnect key-diff). Thread switch
    // must wipe the container or the previous thread's bubbles stay on screen when
    // reconnect is slow / fails.
    if (chatList && typeof chatList.clear === "function") chatList.clear();
    const chatEl = document.getElementById("chat-messages");
    if (chatEl) chatEl.innerHTML = "";
    updateSendButton();
    renderChat();
    renderChatThreadTabs();
    // Reconnect chat bus for the new thread (must pass slug — bare connectChat() → /sites/undefined/chat).
    if (typeof connectChat === "function") connectChat(currentSite.slug);
}

async function closeChatThreadTab(threadId) {
    if (!currentSite || !threadId || threadId === "main") return;
    const running = !!(chatThreadRunning[threadId]);
    let stop = false;
    if (running) {
        if (!confirm("This thread is still running. Stop it and close the tab?")) return;
        stop = true;
    }
    try {
        await api("POST", "/sites/" + currentSite.slug + "/chat", {
            close_thread: true,
            target_thread_id: threadId,
            stop: stop || undefined,
            thread_id: threadId,
        });
    } catch (e) {
        showToast((e && e.message) || tr("Close failed"), true);
        return;
    }
    // Only after successful close: drop local running/unread and reconcile slug.
    clearThreadUnread(currentSite.slug, threadId);
    delete chatThreadRunning[threadId];
    syncSlugUnreadFromThreads();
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
    if (!currentSite) return [];
    const res = await api("POST", "/sites/" + currentSite.slug + "/chat", {
        list_threads: true,
        include_hidden: true,
        thread_id: getChatThreadId(),
    });
    const all = (res && res.threads) || [];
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
    if (!currentSite) return;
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
    if (!currentSite || !threadId) return;
    if (btn) btn.disabled = true;
    try {
        await api("POST", "/sites/" + currentSite.slug + "/chat", {
            open_thread: true,
            target_thread_id: threadId,
            thread_id: threadId,
        });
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
    if (!currentSite || !thread || !thread.id) return;
    const label = thread.title || thread.id;
    const msg = "Permanently delete closed thread \"" + label + "\"?\n"
        + "Messages will be archived under conversations_history/, then the thread is removed.";
    const ok = (typeof confirmModal === "function")
        ? await confirmModal(msg)
        : confirm(msg);
    if (!ok) return;
    if (btn) btn.disabled = true;
    try {
        const del = await api("POST", "/sites/" + currentSite.slug + "/chat", {
            delete_thread: true,
            target_thread_id: thread.id,
            thread_id: thread.id,
        });
        if (!del || !del.ok) {
            showToast((del && del.error) || tr("Delete failed"), true);
            if (btn) btn.disabled = false;
            return;
        }
        clearThreadUnread(currentSite.slug, thread.id);
        delete chatThreadRunning[thread.id];
        if (getChatThreadId() === thread.id) {
            await switchChatThread("main");
        } else {
            syncSlugUnreadFromThreads();
        }
        await refreshChatThreads();
        showToast(del.archive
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
        showToast((e && e.message) || tr("Delete failed"), true);
        if (btn) btn.disabled = false;
    }
}

async function reopenClosedThread() {
    return showClosedThreadsDialog();
}

// Fork current thread as a full copy (trim later via Rollback in the new tab).
async function forkCurrentThread() {
    if (!currentSite) return;
    const forkBtn = document.getElementById("btn-chat-thread-fork");
    if (forkBtn) forkBtn.disabled = true;
    try {
        const res = await api("POST", "/sites/" + currentSite.slug + "/chat", {
            fork_thread: true,
            from_thread_id: getChatThreadId(),
            thread_id: getChatThreadId(),
        });
        if (!res || !res.ok || !res.thread_id) {
            showToast((res && res.error) || tr("Fork failed"), true);
            return;
        }
        await refreshChatThreads();
        await switchChatThread(res.thread_id);
    } catch (e) {
        showToast((e && e.message) || tr("Fork failed"), true);
    } finally {
        const b = document.getElementById("btn-chat-thread-fork");
        if (b) b.disabled = false;
    }
}

// Perf traces for slug switch / history paint. Enable:
//   localStorage.luan_chat_perf = "1"  or  ?chat_perf=1
// Always logs phases ≥16ms; with flag on, logs every phase.
const chatPerf = (function () {
    function enabled() {
        try {
            if (typeof location !== "undefined" && /(?:^|[?&])chat_perf=1(?:&|$)/.test(location.search || "")) return true;
            if (typeof localStorage !== "undefined" && localStorage.getItem("luan_chat_perf") === "1") return true;
        } catch (e) { /* ignore */ }
        return false;
    }
    function now() {
        return (typeof performance !== "undefined" && performance.now) ? performance.now() : Date.now();
    }
    function mark(label, extra) {
        const ms = extra && extra.ms;
        const force = enabled();
        if (!force && (ms == null || ms < 16)) return;
        try {
            if (extra !== undefined) console.info("[chat-perf]", label, extra);
            else console.info("[chat-perf]", label);
        } catch (e) { /* ignore */ }
    }
    function chatChildCount() {
        const c = document.getElementById("chat-messages");
        return c ? c.children.length : 0;
    }
    return { enabled: enabled, now: now, mark: mark, chatChildCount: chatChildCount };
})();
// Single pending user blob per site slug (string). Server owns queue lifecycle
// (append / mid-turn drain / merge on next idle send). This map is UI-only.
// Further sends while busy append into the same string (blank-line separated).
let pendingBySlug = {}; // slug → string | null/undefined
// Session todo overlay (server authoritative via todo_update SSE).
let chatTodoPanel = null;
function ensureChatTodoPanel() {
    if (chatTodoPanel) return chatTodoPanel;
    if (typeof createTodoPanel !== "function") return null;
    const host = document.getElementById("chat-panel");
    if (!host) return null;
    chatTodoPanel = createTodoPanel({ host: host, doneKeepMs: 10000 });
    return chatTodoPanel;
}
function setTodoItems(slug, items) {
    // Panel is shared across sites; ignore stale updates after a site switch.
    if (slug && currentSite && currentSite.slug !== slug) return;
    const panel = ensureChatTodoPanel();
    if (panel) panel.setItems(items || []);
}
let chatProcessPanel = null;
function ensureChatProcessPanel() {
    if (currentUserRole !== "root") return null;
    if (chatProcessPanel) return chatProcessPanel;
    if (typeof createProcessPanel !== "function") return null;
    const host = document.getElementById("chat-panel");
    if (!host) return null;
    chatProcessPanel = createProcessPanel({
        host: host,
        onError: message => showToast(message),
        sendProcess: message => chatConn && chatConn.sendWebSocket(message),
    });
    return chatProcessPanel;
}
document.addEventListener("click", event => {
    const liveButton = event.target.closest("[data-process-tool-call-id]");
    if (liveButton && currentSite) {
        event.preventDefault();
        event.stopPropagation();
        const panel = ensureChatProcessPanel();
        if (panel && panel.openProcessByToolCallId) panel.openProcessByToolCallId(liveButton.dataset.processToolCallId);
        return;
    }
    const button = event.target.closest("[data-full-process-log-id]");
    if (!button || !currentSite || currentUserRole !== "root") return;
    const processSlug = button.dataset.processSlug;
    const isProxy = currentSite.kind === "proxy" || currentSite.kind === "remote_hands";
    // Buttons from current-page Bash results omit processSlug; use current scope.
    // Remote tool snapshots retain the worker's bound local scope.
    if (processSlug && processSlug !== currentSite.slug && !(isProxy && currentSite.local_slug && processSlug === currentSite.local_slug)) return;
    event.preventDefault();
    event.stopPropagation();
    const panel = ensureChatProcessPanel();
    if (panel && panel.openProcess) panel.openProcess({id: Number(button.dataset.fullProcessLogId)});
}, true);
function setProcessSnapshot(slug, processes) {
    if (!currentSite || currentSite.slug !== slug) return;
    const panel = ensureChatProcessPanel();
    if (panel) panel.setProcesses(slug, processes || []);
}
function refreshSiteProcesses(slug) {
    const panel = ensureChatProcessPanel();
    if (panel) panel.refresh(slug);
}
// Quick replies shared across all sites (user prefs).
let quickReplies = [];

function syncHeaderPanelButtons() {
    const chat = document.getElementById("chat-panel");
    const cron = document.getElementById("cron-panel");
    const widgets = document.getElementById("widgets-panel");
    const chatVisible = chat && !chat.classList.contains("hidden");
    const cronVisible = cron && !cron.classList.contains("hidden");
    const widgetsVisible = widgets && !widgets.classList.contains("hidden");
    const agent = document.getElementById("btn-agent");
    const cronBtn = document.getElementById("btn-cron");
    const widgetsBtn = document.getElementById("btn-widgets");
    if (agent) agent.classList.toggle("active", !!chatVisible);
    if (cronBtn) cronBtn.classList.toggle("active", !!cronVisible);
    if (widgetsBtn) widgetsBtn.classList.toggle("active", !!widgetsVisible);
    if (typeof reconcilePanelLayout === "function") reconcilePanelLayout();
}

async function toggleChat() {
    const panel = document.getElementById("chat-panel");
    const mobile = typeof isMobileAdminLayout === "function" && isMobileAdminLayout();
    if (mobile) {
        // Mobile: always show chat pane (Agent button / bottom nav)
        panel.classList.remove("hidden");
        if (currentSite && !chatConn) connectChat(currentSite.slug);
        if (typeof setMobilePane === "function") setMobilePane("chat");
        updateChatWidthHandle();
        syncHeaderPanelButtons();
        return;
    }
    if (panel.classList.contains("hidden")) {
        panel.classList.remove("hidden");
        if (currentSite && !chatConn) {
            connectChat(currentSite.slug);
        }
    } else {
        panel.classList.add("hidden");
    }
    updateChatWidthHandle();
    syncHeaderPanelButtons();
}
// Per-conversation UI card registry (ui.id supersede / outdated)
let chatCardRegistry = (typeof createCardRegistry === "function") ? createCardRegistry() : null;
// Message-keyed DOM registry (incremental chat list; full render rebinds)
let chatList = (typeof createChatList === "function")
    ? createChatList({ containerId: "chat-messages" })
    : null;
// Event bus for ui_event_batch (send wired in connectChat)
let chatUiEventBus = (typeof createUiEventBus === "function")
    ? createUiEventBus({ registry: chatCardRegistry })
    : null;
if (chatUiEventBus && typeof document !== "undefined") {
    chatUiEventBus.bind(document);
}

async function clearChat() {
    if (!currentSite) return;
    // Two-step guard (shared helper): archive to conversations_history/ then wipe.
    if (!(await confirmClearConversation())) return;
    try {
        await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({clear: true}));
    } catch (e) {
        showToast("Clear failed: " + (e.message || e));
        return;
    }
    // Drop local pending/UI state only after the server confirms the archive+clear.
    pendingBySlug[currentSite.slug] = null;
    renderPendingList();
    setTodoItems(currentSite.slug, []);
    if (chatCardRegistry) chatCardRegistry.markAllOutdated();
    if (chatUiEventBus) chatUiEventBus.dropAll();
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    if (typeof clearListScrollCache === "function") clearListScrollCache();
    // Server clear does not always push a full empty history paint — clear UI immediately.
    chatMessages = [];
    chatLoading = false;
    chatThinking = false;
    chatStopping = false;
    chatSessionId = null;
    isChatSender = false;
    reasoningOpenSet.clear();
    reasoningScrollMap.clear();
    clearExecToolRunning();
    if (chatList && typeof chatList.clear === "function") chatList.clear();
    if (chatCardRegistry && typeof chatCardRegistry.reset === "function") chatCardRegistry.reset();
    const chatEl = document.getElementById("chat-messages");
    if (chatEl) chatEl.innerHTML = "";
    updateSendButton();
    renderChat();
    if (typeof updateUsageDisplay === "function") updateUsageDisplay("chat-usage", null, chatProviders || [], "");
}

async function rollbackChat() {
    if (chatLoading) return;
    if (!currentSite) return;

    // Lightweight summaries only: {filename, user_messages:[{index,preview}]}.
    // Full archive messages are fetched lazily on click (get_history) to avoid
    // downloading every conversation up front.
    // current_user_messages: server-side user list from DB (not memory-dependent).
    let history = [];
    let currentUserMsgs = null;
    try {
        const res = await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({list_history: true}));
        history = res.history || [];
        currentUserMsgs = res.current_user_messages || null;
    } catch(e) {}

    const sources = [];
    if (currentUserMsgs && currentUserMsgs.length > 0) {
        // Prefer server-side user list (always reflects DB truth).
        sources.push({ label: "Current", current: true, userMsgs: currentUserMsgs });
    } else if (chatMessages.filter(m => m.role === "user").length > 0) {
        // Fallback to memory if server did not return current_user_messages.
        const userMsgs = [];
        chatMessages.forEach((m, i) => {
            if (m.role === "user") userMsgs.push({ index: i, preview: userContentPreview(m.content, 80) });
        });
        sources.push({ label: "Current", current: true, userMsgs });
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
        const res = await api("POST", "/sites/" + currentSite.slug + "/chat", {get_history: filename});
        return res.messages || [];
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
                        const res = await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({rollback_to: um.index}));
                        if (chatCardRegistry) chatCardRegistry.markAllOutdated();
                        if (res.removed_content != null) {
                            restoreUserContentToComposer(res.removed_content);
                            if (currentSite) saveInputDraft(currentSite.slug);
                        }
                    } catch(e) {
                        showToast("Rollback failed: " + (e.message || e));
                        return;
                    }
                } else {
                    let messages;
                    try {
                        messages = await fetchArchiveMessages(src.filename);
                    } catch(e) {
                        showToast("Failed to load archive");
                        return;
                    }
                    const target = messages[um.index];
                    if (!target) { showToast("Archive changed; reopen Rollback"); return; }
                    if (chatCardRegistry) chatCardRegistry.markAllOutdated();
                    chatMessages = messages.slice(0, um.index);
                    api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({save: true, messages: chatMessages})).catch(() => {});
                    restoreUserContentToComposer(target.content);
                    if (currentSite) saveInputDraft(currentSite.slug);
                    renderChat();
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
            let messages;
            try {
                messages = await fetchArchiveMessages(src.filename);
            } catch(e) {
                showToast("Failed to load archive");
                return;
            }
            chatMessages = messages.slice();
            api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({save: true, messages: chatMessages})).catch(() => {});
            renderChat();
            document.getElementById("dialog-rollback").close();
        };
        list.appendChild(endItem);
    }

    select.onchange = renderRollbackList;
    renderRollbackList();
    document.getElementById("dialog-rollback").showModal();
}

// Set true when this tab starts manual compact; final compact done may auto-flush pending.
let chatCompactFlushPending = false;
let quickReplyAfterCompact = null;
let quickReplyCompactRequested = false;
let quickReplyCompactFollowupStarted = false;

// Compact completion can race its HTTP response with the SSE done event. Keep the
// handoff idempotent: whichever completion path observes the quick reply first owns it.
function flushQuickReplyAfterCompact(slug) {
    if (!quickReplyAfterCompact || !currentSite || currentSite.slug !== slug
        || typeof sendChatImmediate !== "function") return false;
    const quickReply = quickReplyAfterCompact;
    quickReplyAfterCompact = null;
    quickReplyCompactFollowupStarted = true;
    Promise.resolve(sendChatImmediate(quickReply.text, {
        slug,
        provider: quickReply.provider,
        model: quickReply.model,
    })).then(function (started) {
        if (!started && !chatLoading && !getPendingText(slug)) {
            setPendingText(slug, quickReply.text);
        }
    }).catch(function (err) {
        console.warn("quick reply after compact failed", err);
        if (!chatLoading && !getPendingText(slug)) setPendingText(slug, quickReply.text);
    });
    return true;
}

async function compactChat() {
    if (chatLoading || chatMessages.length === 0 || !currentSite) {
        quickReplyAfterCompact = null;
        quickReplyCompactRequested = false;
        quickReplyCompactFollowupStarted = false;
        return false;
    }

    let retryMsg = null;
    const lastMsg = chatMessages[chatMessages.length - 1];
    if (lastMsg && lastMsg.role === "assistant" && lastMsg.content && /\[Error\]/.test(lastMsg.content) && /token|limit|too long|context.*(length|window)/i.test(lastMsg.content)) {
        const lastUserIdx = chatMessages.map((m, i) => m.role === "user" ? i : -1).filter(i => i >= 0).pop();
        if (lastUserIdx !== undefined) {
            retryMsg = chatMessages[lastUserIdx].content;
            chatMessages = chatMessages.slice(0, lastUserIdx);
        }
    }

    try { await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({archive: true})); } catch(e) {}

    chatLoading = "compact";
    chatThinking = true;
    isChatSender = true;
    chatCompactFlushPending = true;
    updateSendButton();
    renderChat();

    try {
        const provider = document.getElementById("chat-provider-select").value || undefined;
        const model = getSelectedModel();
        const cpList = chatProviders || [];
        const providerObj = cpList.find(pr => pr.name === provider) || cpList[0];
        const compactBody = withChatThread({compact: true, client_tools: ["toggle_preview", "toggle_cron", "reload_ui", "exec_js", "get_console_logs"], provider, model});
        // Errors are no longer persisted (live-event only), so the server cannot
        // re-detect a context-limit failure from history. The client already knows
        // (retryMsg set): tell the server to drop the trailing user turn from the
        // compact input, then re-attach it to the composer below.
        if (retryMsg != null) compactBody.compact_drop_trailing_user = true;
        if (providerObj && providerObj.context_length) compactBody.context_length = providerObj.context_length;
        const result = await api("POST", "/sites/" + currentSite.slug + "/chat", compactBody);
        if (result.session_id) chatSessionId = result.session_id;
        // The SSE done event normally performs this handoff. This call is a
        // harmless no-op when SSE already consumed it, and covers the race where
        // the POST response arrives after the completion event was missed.
        if (quickReplyCompactRequested) flushQuickReplyAfterCompact(currentSite.slug);
        // If the SSE path already started the follow-up, do not clear its
        // optimistic user row when the compact POST response arrives late.
        if (!quickReplyCompactFollowupStarted) {
            chatMessages = [];
            renderChat();
        }
        quickReplyCompactRequested = false;
        quickReplyCompactFollowupStarted = false;
        if (retryMsg != null) {
            restoreUserContentToComposer(retryMsg);
            if (currentSite) saveInputDraft(currentSite.slug);
        }
    } catch (e) {
        quickReplyAfterCompact = null;
        quickReplyCompactRequested = false;
        quickReplyCompactFollowupStarted = false;
        chatCompactFlushPending = false;
        chatMessages.push({role: "assistant", content: "[Error] " + (e.message || "Compact failed")});
        chatLoading = false;
        chatThinking = false;
        chatStopping = false;
        isChatSender = false;
        clearExecToolRunning();
        updateSendButton();
        renderChat();
    }
}


function showToolResult(toolName, content, argsStr) {
    if (toolName === "manage_cron") {
        if (document.getElementById("cron-panel").classList.contains("hidden")) toggleCron();
        else loadCronJobs();
        return;
    }
    let dlg = document.getElementById("tool-result-dialog");
    if (!dlg) {
        dlg = document.createElement("dialog");
        dlg.id = "tool-result-dialog";
        dlg.innerHTML = '<div class="tool-result-dialog-body"></div>';
        dlg.addEventListener("click", e => { if (e.target === dlg) dlg.close(); });
        document.body.appendChild(dlg);
    }
    const body = dlg.querySelector(".tool-result-dialog-body");
    body.innerHTML = typeof formatToolResultFull === "function"
        ? formatToolResultFull(content, toolName, argsStr)
        : formatToolResult(content, toolName, argsStr);
    if (toolName === "recognize_image" && typeof hydrateRecognizeImagePreview === "function") {
        hydrateRecognizeImagePreview(body, path => currentSite && fileRawUrl(path), (src, alt) => openChatImagePreview([src], 0, alt));
    }
    wireToolWidgetOpen(dlg);
    dlg.showModal();
}

// Open a single persistent widget result directly from its tool cell. Lists and
// destructive results still use the normal tool-result dialog.
function directWidgetResultInfo(toolName, content, argsStr) {
    if (toolName !== "widget" || content == null) return null;
    let parsed = null;
    let args = null;
    try { parsed = typeof content === "string" ? JSON.parse(content) : content; } catch (_) { return null; }
    try { args = argsStr ? JSON.parse(argsStr) : null; } catch (_) { args = null; }
    const action = args && String(args.action || "");
    if (!parsed || parsed.error || !["save", "get", "restore"].includes(action)) return null;
    const id = parsed.id || parsed.widget_id || (args && (args.id || args.widget_id));
    const slug = parsed.source_slug || (args && (args.source_slug || args.slug));
    if (!id || !slug) return null;
    const strip = parsed.strip && typeof parsed.strip === "object" ? parsed.strip : null;
    const label = (strip && (strip.label || strip.title)) || (args && args.title) || id;
    return { slug: String(slug), id: String(id), label: String(label) };
}

function openAdminToolResult(toolName, content, argsStr) {
    const info = directWidgetResultInfo(toolName, content, argsStr);
    if (info) {
        openWidgetView(info.slug, info.id, info.label, false);
        return;
    }
    showToolResult(toolName, content, argsStr);
}

// "Open widget" button injected by formatToolResult for widget save/get/restore
// results → open the full widget view dialog directly (no copy/paste needed).
function wireToolWidgetOpen(rootEl) {
    const btn = rootEl && rootEl.querySelector(".tool-widget-open");
    if (!btn) return;
    btn.onclick = () => {
        const slug = btn.dataset.widgetSlug;
        const id = btn.dataset.widgetId;
        if (!slug || !id) return;
        const dlg = document.getElementById("tool-result-dialog");
        if (dlg && dlg.open) dlg.close();
        openWidgetView(slug, id, btn.dataset.widgetLabel || id);
    };
}

let chatImageCtxMenu = null;
function closeChatImageContextMenu() {
    if (chatImageCtxMenu) {
        chatImageCtxMenu.remove();
        chatImageCtxMenu = null;
    }
}

async function setChatAttachmentIgnored(msg, partIndex, ignored) {
    if (!currentSite || !msg || msg.role !== "user" || !Array.isArray(msg.content)) return;
    if (typeof msg.id !== "number") {
        showToast(tr("Cannot update attachment: message is not saved yet"), true);
        return;
    }
    const oldContent = msg.content;
    const nextContent = oldContent.map((part, idx) => {
        if (!part || typeof part !== "object") return part;
        const copy = Object.assign({}, part);
        if (idx === partIndex && (copy.type === "image" || copy.type === "document")) {
            if (ignored) copy.ignored = true;
            else delete copy.ignored;
        }
        return copy;
    });
    msg.content = nextContent;
    renderChat();
    try {
        await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({
            update_user_content: true,
            message_id: msg.id,
            content: nextContent,
        }));
    } catch (e) {
        msg.content = oldContent;
        renderChat();
        showToast(tr("Failed to update attachment:") + " " + (e.message || e), true);
    }
}

function docDownloadExt(mime) {
    const m = String(mime || "").toLowerCase();
    if (m === "application/vnd.openxmlformats-officedocument.wordprocessingml.document") return ".docx";
    if (m === "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet") return ".xlsx";
    return ".pdf";
}

function showChatAttachmentContextMenu(e, msg, partIndex, part) {
    e.preventDefault();
    e.stopPropagation();
    closeChatImageContextMenu();
    const menu = document.createElement("div");
    menu.className = "file-context-menu chat-image-context-menu";
    const ignored = part && part.ignored === true;
    const isDoc = part && part.type === "document";
    const item = document.createElement("div");
    item.className = "ctx-item";
    item.textContent = ignored
        ? (isDoc ? tr("Send to AI") : tr("Send image to AI"))
        : (isDoc ? tr("Ignore for AI") : tr("Ignore image for AI"));
    item.onclick = () => {
        closeChatImageContextMenu();
        setChatAttachmentIgnored(msg, partIndex, !ignored);
    };
    menu.appendChild(item);
    if (isDoc) {
        const dl = document.createElement("div");
        dl.className = "ctx-item";
        dl.textContent = tr("Download");
        dl.onclick = () => {
            closeChatImageContextMenu();
            const name = String(part.path || "").split("/").pop() || ("attachment" + docDownloadExt(part.mime));
            if (part.path) {
                const a = document.createElement("a");
                a.href = chatFileRawUrl(part.path);
                a.download = name;
                a.click();
            } else if (part.data) {
                const a = document.createElement("a");
                a.href = "data:" + (part.mime || "application/pdf") + ";base64," + part.data;
                a.download = name;
                a.click();
            }
        };
        menu.appendChild(dl);
    }
    document.body.appendChild(menu);
    const x = Math.min(e.clientX, window.innerWidth - menu.offsetWidth - 8);
    const y = Math.min(e.clientY, window.innerHeight - menu.offsetHeight - 8);
    menu.style.left = x + "px";
    menu.style.top = y + "px";
    chatImageCtxMenu = menu;
    setTimeout(() => {
        const close = () => closeChatImageContextMenu();
        document.addEventListener("click", close, { once: true });
        document.addEventListener("keydown", (ev) => { if (ev.key === "Escape") close(); }, { once: true });
    }, 0);
}

async function hydrateAdminChatWidget(card) {
    if (!card || !card.getAttribute) return;
    const id = card.getAttribute("data-ui-id");
    const slug = currentSite && currentSite.slug;
    if (!id || !slug || card.getAttribute("data-ui-persistent") !== "1"
        || card.getAttribute("data-runtime-opened") === "1") return;
    card.setAttribute("data-runtime-opened", "1");
    try {
        const res = await api("POST", "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id) + "/open", {});
        const stillCurrent = card.isConnected
            && (!chatCardRegistry || chatCardRegistry.get(id) === card);
        if (stillCurrent && res && res.patch && typeof applyUiPatch === "function") {
            if (res.patch.set && typeof rememberUiPatchSet === "function") {
                rememberUiPatchSet(res.patch.card_id || id, res.patch.set);
            }
            applyUiPatch(card, res.patch, { bus: chatUiEventBus, force: !!res.patch.force });
        }
        if (stillCurrent && res && res.broken && chatCardRegistry && typeof chatCardRegistry.markBroken === "function") {
            chatCardRegistry.markBroken(card, res.broken_error || "runtime error");
        }
    } catch (e) {
        card.removeAttribute("data-runtime-opened");
        console.warn("[chat_widget_open]", slug, id, e && e.message ? e.message : e);
    }
}

function hydrateAdminChatWidgets(container) {
    if (!container || !container.querySelectorAll) return;
    container.querySelectorAll(".chat-ui-card[data-ui-id]").forEach(hydrateAdminChatWidget);
}

function renderChat() {
    const container = document.getElementById("chat-messages");
    if (!container) return;
    const t0 = chatPerf.now();
    const wasNearBottom = chatIsNearBottom(container);
    const msgN = Array.isArray(chatMessages) ? chatMessages.length : 0;
    const kidsBefore = container.children.length;
    if (typeof updateChatItemCount === "function") updateChatItemCount();

    // Fallback without chat-list: legacy full wipe + card stash.
    if (!chatList || typeof chatList.ensure !== "function" || typeof chatList.commitDesired !== "function") {
        const liveCardStash = (typeof detachLiveChatUiCards === "function")
            ? detachLiveChatUiCards(container)
            : null;
        container.innerHTML = "";
        if (chatCardRegistry) chatCardRegistry.reset();
        _renderChatLegacyBody(container);
        let reattachedIds = null;
        if (liveCardStash && typeof reattachLiveChatUiCards === "function") {
            reattachedIds = reattachLiveChatUiCards(container, liveCardStash);
        }
        if (chatCardRegistry) chatCardRegistry.bindContainer(container);
        if (chatCardRegistry && typeof reapplyUiPatches === "function") {
            reapplyUiPatches(chatCardRegistry, { bus: chatUiEventBus, skipIds: reattachedIds });
        }
        // Force when pre-render was near bottom: DOM wipe can reset scrollTop and
        // would otherwise clear sticky via the scroll listener.
        chatAutoScroll(container, wasNearBottom ? { force: true } : undefined);
        ensureExecRunningTimer();
        updateChatResumeBar();
        chatPerf.mark("renderChat:legacy", {
            ms: +(chatPerf.now() - t0).toFixed(1),
            msgs: msgN,
            kidsBefore,
            kidsAfter: container.children.length,
        });
        return;
    }

    // P4: key-diff reconcile — keep keyed DOM (including live cards/webviews).
    // Note: streamingEl/reasoningEl live inside connectChat closure; do not touch here.
    const displayMessages = typeof orderChatMessagesForDisplay === "function"
        ? orderChatMessagesForDisplay(chatMessages) : chatMessages;
    const tBind = chatPerf.now();
    chatList.bindMessageKeys(displayMessages);
    chatPerf.mark("renderChat:bindKeys", {
        ms: +(chatPerf.now() - tBind).toFixed(1),
        msgs: msgN,
    });

    // buildDesired: tool maps + per-msg ensure/sig/markdown (between bindKeys and commitDesired).
    const tBuild = chatPerf.now();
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

    function fillUserBubble(div, msg, createdAt) {
        const c = msg && msg.content;
        div.className = "chat-msg chat-user";
        div.textContent = "";
        if (Array.isArray(c)) {
            const imgs = [];
            c.forEach((p, partIndex) => {
                if (p && p.type === "image" && (p.data || p.path)) imgs.push({ part: p, partIndex });
            });
            const docs = [];
            c.forEach((p, partIndex) => {
                if (p && p.type === "document" && (p.data || p.path)) docs.push({ part: p, partIndex });
            });
            const texts = c.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
            if (imgs.length) {
                const row = document.createElement("div");
                row.className = "chat-user-images";
                const gallery = imgs.map(x => x.part.path ? chatFileRawUrl(x.part.path) : "data:" + (x.part.mime || "image/png") + ";base64," + x.part.data);
                imgs.forEach((x, idx) => {
                    const p = x.part;
                    const img = document.createElement("img");
                    img.src = gallery[idx];
                    img.alt = p.ignored === true ? "attached (ignored for AI)" : "attached";
                    img.title = p.ignored === true ? tr("Ignored for AI. Right-click to send again.") : tr("Right-click to ignore for AI");
                    img.className = "chat-click-preview" + (p.ignored === true ? " chat-image-ignored" : "");
                    img.addEventListener("click", () => openChatImagePreview(gallery, idx, "attached"));
                    img.addEventListener("contextmenu", (e) => showChatAttachmentContextMenu(e, msg, x.partIndex, p));
                    row.appendChild(img);
                });
                div.appendChild(row);
            }
            if (docs.length) {
                const row = document.createElement("div");
                row.className = "chat-user-docs";
                docs.forEach((x) => {
                    const p = x.part;
                    const chip = document.createElement("span");
                    chip.className = "chat-doc-chip" + (p.ignored === true ? " chat-doc-ignored" : "");
                    chip.title = p.ignored === true ? tr("Ignored for AI. Right-click to send again.") : tr("Right-click to ignore for AI");
                    const icon = document.createElement("span");
                    icon.className = "chat-doc-icon";
                    icon.textContent = "📄";
                    const name = document.createElement("span");
                    name.className = "chat-doc-name";
                    name.textContent = String(p.path || "").split("/").pop() || "document";
                    chip.appendChild(icon);
                    chip.appendChild(name);
                    chip.addEventListener("contextmenu", (ev) => showChatAttachmentContextMenu(ev, msg, x.partIndex, p));
                    chip.addEventListener("click", (ev) => showChatAttachmentContextMenu(ev, msg, x.partIndex, p));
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

    let lastToolCalls = [];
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
            if (ttft > 0) text += " · " + tr("TTFT") + " " + ttft.toFixed(1) + "s";
            const durationMs = Number(msg.duration_ms) || 0;
            if (durationMs > 0 && c > 0) {
                const tokPerSecond = c * 1000 / durationMs;
                const speed = tokPerSecond >= 1000 ? fmt(tokPerSecond) : tokPerSecond.toFixed(1);
                text += " · " + speed + " tok/s";
            }
            const copilotAiu = typeof chatMsgCopilotAiu === "function" ? chatMsgCopilotAiu(usage) : null;
            if (copilotAiu != null) {
                text += " · " + copilotAiu.toFixed(6) + " " + (typeof tr === "function" ? tr("AIU") : "AIU");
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
            const hasInfo = Boolean(usage.raw_stats || usage.reasoning_tokens
                || usage.cost != null || usage.traffic_type || usage.cached_tokens || usage.cache_read_input_tokens
                || usage.cache_creation_tokens || usage.cache_creation_input_tokens);
            const oldBtn = got.el.querySelector(".chat-msg-info-btn");
            if (oldBtn) oldBtn.remove();
            if (hasInfo) {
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
                    pop.innerHTML = chatMsgInfoPopoverHtml(usage, msg.model, text);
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
                got.el.appendChild(btn);
            }
            desired.push(uk);
        } else if (msg.role === "user") {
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
                fillUserBubble(got.el, msg, msg.created_at);
                got.el.setAttribute("data-user-sig", rawSig);
            } else if (typeof setChatMsgTime === "function") {
                setChatMsgTime(got.el, msg.created_at, msg.usage, msg.model);
            }
            desired.push(uk);
        } else if (msg.role === "notification") {
            const nk = chatList.msgKey(msg, i);
            const got = chatList.ensure(nk, () => {
                const div = document.createElement("div");
                div.className = "chat-msg chat-notification markdown-body";
                return div;
            });
            const html = renderMarkdown(msg.content || "");
            got.el.className = "chat-msg chat-notification markdown-body";
            if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, msg.content || "");
            else got.el.dataset.raw = msg.content == null ? "" : String(msg.content);
            markHtml(got.el, html);
            desired.push(nk);
        } else if (msg.role === "assistant") {
            let content = msg.content || "";
            let toolCalls = msg.tool_calls || [];
            let reasoning = msg.reasoning || "";
            const mk = chatList.msgKey(msg, i);

            const thinkMatch = content.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
            if (thinkMatch) {
                reasoning = (reasoning ? reasoning + "\n" : "") + thinkMatch[1];
                content = content.slice(thinkMatch[0].length);
            }
            content = content.trim();

            if (reasoning.trim()) {
                const rk = chatList.partKey(mk, "reasoning");
                const got = chatList.ensure(rk, () => {
                    const details = document.createElement("details");
                    details.className = "chat-msg chat-reasoning";
                    const summary = document.createElement("summary");
                    summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
                    details.appendChild(summary);
                    const pre = document.createElement("div");
                    pre.className = "reasoning-body markdown-body";
                    details.appendChild(pre);
                    return details;
                });
                const details = got.el;
                const isStreaming = chatLoading && i === chatMessages.length - 1;
                if (got.isNew) {
                    let programmatic = true;
                    details.addEventListener("toggle", () => {
                        if (programmatic) return;
                        if (details.open) {
                            reasoningOpenSet.add(i);
                            details.setAttribute("data-user-open", "1");
                        } else {
                            reasoningOpenSet.delete(i);
                            reasoningScrollMap.delete(i);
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
                // Must assign both true and false: P4 reuses DOM that stayed open while streaming.
                details.open = !!(isStreaming || reasoningOpenSet.has(i) || details.getAttribute("data-user-open") === "1");
                const pre = details.querySelector(".reasoning-body") || details;
                const rHtml = renderMarkdown(reasoning, { plain: true });
                if (markHtml(pre, rHtml, "data-render-reasoning")) {
                    /* updated */
                }
                if (isStreaming) {
                    chatChildAutoScroll(document.getElementById("chat-messages"), pre);
                    reasoningEl = pre;
                } else {
                    const saved = reasoningScrollMap.get(i);
                    if (saved != null) pre.scrollTop = saved;
                    if (got.isNew) {
                        pre.addEventListener("scroll", () => {
                            reasoningScrollMap.set(i, pre.scrollTop);
                        });
                    }
                }
                desired.push(rk);
            }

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
                            // Full assistant content for copy (widget + mixed messages).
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
                            // Time only on first prose segment (message receive time).
                            if (proseN === 0 && typeof setChatMsgTime === "function") {
                                setChatMsgTime(got.el, msg.created_at, msg.usage, msg.model);
                            }
                            if (chatLoading && i === chatMessages.length - 1) streamingEl = got.el;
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
                    if (chatLoading && i === chatMessages.length - 1) streamingEl = got.el;
                    desired.push(pk);
                }
            }

            lastToolCalls = [];
            toolCalls.forEach((tc, ti) => {
                if (tc.id && String(tc.id).indexOf("uiobs_") === 0) return;
                const toolName = (tc.function && tc.function.name) || tc.name || "";
                const resultContent = tc.id ? toolResultMap[tc.id] : null;
                const durationMs = tc.id ? toolDurationMap[tc.id] : null;
                const timedRunning = (typeof isTimedRunningTool === "function")
                    ? isTimedRunningTool(toolName)
                    : (toolName === "exec_lua" || toolName === "exec_module"
                        || toolName === "call_mcp_tool" || toolName === "list_mcp_tools");
                const hasResult = resultContent !== undefined && resultContent !== null;
                if (!hasResult && tc.id && execToolStartedAt[tc.id]) {
                    tc._runningMeta = execToolStartedAt[tc.id];
                } else if (tc.id && execToolStartedAt[tc.id] && (hasResult || !chatLoading)) {
                    delete execToolStartedAt[tc.id];
                }

                const tcKey = tc.id
                    ? chatList.partKey(null, "tc", tc.id)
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
                    if (tc.id) got.el.dataset.toolCallId = tc.id;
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
                    // Tool-result widget: copy tool payload when available.
                    if (hasResult) {
                        if (typeof setChatMsgCopyRaw === "function") setChatMsgCopyRaw(got.el, resultContent);
                        else got.el.dataset.raw = String(resultContent);
                    }
                    tc._el = got.el;
                    lastToolCalls.push(tc);
                    desired.push(tcKey);
                    return;
                }

                const got = chatList.ensure(tcKey, () => {
                    const div = document.createElement("div");
                    div.className = "chat-msg chat-tool-call";
                    return div;
                });
                const div = got.el;
                div.className = "chat-msg chat-tool-call";
                if (tc.id) div.dataset.toolCallId = tc.id;
                const sig = String(toolName) + "\0" + String(durationMs) + "\0"
                    + (hasResult ? String(resultContent) : "") + "\0"
                    + (timedRunning && !hasResult && chatLoading ? "1" : "0");
                if (got.isNew || div.getAttribute("data-tool-sig") !== sig) {
                    div.innerHTML = formatToolCall(tc, durationMs, hasResult ? resultContent : null);
                    div.setAttribute("data-tool-sig", sig);
                    div.onclick = null;
                }
                // Always derive visual state from the current result. The cell class is
                // reset above on every reconciliation, so this must not depend on sig changes.
                div.classList.remove("has-error", "has-warning", "has-result");
                if (hasResult) {
                    let isError = false;
                    let isWarning = false;
                    try {
                        const p = JSON.parse(resultContent);
                        if (p && p.error) isError = true;
                        else if (p && p.warning) isWarning = true;
                    } catch (e) {}
                    if (isError) {
                        div.classList.add("has-error");
                        div.classList.add("has-result");
                        div.onclick = () => openAdminToolResult(toolName, resultContent, tc.function.arguments);
                    } else {
                        if (isWarning) div.classList.add("has-warning");
                        div.classList.add("has-result");
                        div.onclick = () => openAdminToolResult(toolName, resultContent, tc.function.arguments);
                    }
                } else if (timedRunning && chatLoading) {
                    div.classList.add("has-result");
                    div.onclick = () => showToolResult(toolName, null, tc.function.arguments);
                }
                tc._el = div;
                lastToolCalls.push(tc);
                desired.push(tcKey);
            });
        }
        // role === "tool": results shown on tool-call cells
    });

    if (chatThinking) {
        const lk = chatList.partKey(null, "loading");
        const label = chatLoadingLabel();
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
            // Keep trailing .loading-dots if present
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

    chatPerf.mark("renderChat:buildDesired", {
        ms: +(chatPerf.now() - tBuild).toFixed(1),
        msgs: msgN,
        desired: desired.length,
    });

    const tCommit = chatPerf.now();
    chatList.commitDesired(desired, {
        onRemove: function (el) {
            if (!el) return;
            // Park live cards so webviews can be revived if key returns this session.
            const card = (el.classList && el.classList.contains("chat-ui-card"))
                ? el
                : (el.querySelector && el.querySelector(".chat-ui-card[data-ui-id]"));
            if (card && typeof chatUiParkCard === "function") {
                chatUiParkCard(el);
            }
        },
    });
    chatPerf.mark("renderChat:commitDesired", {
        ms: +(chatPerf.now() - tCommit).toFixed(1),
        desired: desired.length,
        kidsBefore,
        kidsAfter: container.children.length,
    });

    const tCards = chatPerf.now();
    if (chatCardRegistry) chatCardRegistry.bindContainer(container);
    hydrateAdminChatWidgets(container);
    // Live cards kept in-place: skip re-applying patches that would thrash focused fields.
    if (chatCardRegistry && typeof reapplyUiPatches === "function") {
        reapplyUiPatches(chatCardRegistry, { bus: chatUiEventBus, skipIds: keptCardIds });
    }
    chatPerf.mark("renderChat:cards", { ms: +(chatPerf.now() - tCards).toFixed(1) });
    // Force when pre-render was near bottom: commitDesired may shift layout past threshold.
    chatAutoScroll(container, wasNearBottom ? { force: true } : undefined);
    ensureExecRunningTimer();
    updateChatResumeBar();
    chatPerf.mark("renderChat:total", {
        ms: +(chatPerf.now() - t0).toFixed(1),
        msgs: msgN,
        desired: desired.length,
        kidsAfter: container.children.length,
        slug: currentSite && currentSite.slug,
    });
}

/** Legacy wipe path used only when createChatList is unavailable. */
function _renderChatLegacyBody(container) {
    const displayMessages = typeof orderChatMessagesForDisplay === "function"
        ? orderChatMessagesForDisplay(chatMessages) : chatMessages;
    const toolResultMap = {};
    const toolDurationMap = {};
    displayMessages.forEach(msg => {
        if (msg.role === "tool" && msg.tool_call_id) {
            toolResultMap[msg.tool_call_id] = msg.content;
            if (msg.duration_ms != null) toolDurationMap[msg.tool_call_id] = msg.duration_ms;
        }
    });
    let lastToolCalls = [];
    displayMessages.forEach((msg, i) => {
        if (msg.role === "user") {
            const div = document.createElement("div");
            // Inline (fillUserBubble is nested in renderChat; not in scope here).
            div.className = "chat-msg chat-user";
            const c = msg.content;
            if (Array.isArray(c)) {
                const imgs = [];
                c.forEach((p, partIndex) => {
                    if (p && p.type === "image" && (p.data || p.path)) imgs.push({ part: p, partIndex });
                });
                const docs = [];
                c.forEach((p, partIndex) => {
                    if (p && p.type === "document" && (p.data || p.path)) docs.push({ part: p, partIndex });
                });
                const texts = c.filter(p => p && p.type === "text").map(p => p.text || "").join("\n");
                if (imgs.length) {
                    const row = document.createElement("div");
                    row.className = "chat-user-images";
                    const gallery = imgs.map(x => x.part.path ? chatFileRawUrl(x.part.path) : "data:" + (x.part.mime || "image/png") + ";base64," + x.part.data);
                    imgs.forEach((x, idx) => {
                        const p = x.part;
                        const img = document.createElement("img");
                        img.src = gallery[idx];
                        img.alt = p.ignored === true ? "attached (ignored for AI)" : "attached";
                        img.title = p.ignored === true ? tr("Ignored for AI. Right-click to send again.") : tr("Right-click to ignore for AI");
                        img.className = "chat-click-preview" + (p.ignored === true ? " chat-image-ignored" : "");
                        img.addEventListener("click", () => openChatImagePreview(gallery, idx, "attached"));
                        img.addEventListener("contextmenu", (e) => showChatAttachmentContextMenu(e, msg, x.partIndex, p));
                        row.appendChild(img);
                    });
                    div.appendChild(row);
                }
                if (docs.length) {
                    const row = document.createElement("div");
                    row.className = "chat-user-docs";
                    docs.forEach((x) => {
                        const p = x.part;
                        const chip = document.createElement("span");
                        chip.className = "chat-doc-chip" + (p.ignored === true ? " chat-doc-ignored" : "");
                        chip.title = p.ignored === true ? tr("Ignored for AI. Right-click to send again.") : tr("Right-click to ignore for AI");
                        const icon = document.createElement("span");
                        icon.className = "chat-doc-icon";
                        icon.textContent = "📄";
                        const name = document.createElement("span");
                        name.className = "chat-doc-name";
                        name.textContent = String(p.path || "").split("/").pop() || "document";
                        chip.appendChild(icon);
                        chip.appendChild(name);
                        chip.addEventListener("contextmenu", (ev) => showChatAttachmentContextMenu(ev, msg, x.partIndex, p));
                        chip.addEventListener("click", (ev) => showChatAttachmentContextMenu(ev, msg, x.partIndex, p));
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
            if (typeof setChatMsgTime === "function") setChatMsgTime(div, msg.created_at, msg.usage, msg.model);
            container.appendChild(div);
        } else if (msg.role === "notification") {
            const div = document.createElement("div");
            div.className = "chat-msg chat-notification markdown-body";
            div.innerHTML = renderMarkdown(msg.content || "");
            container.appendChild(div);
        } else if (msg.role === "assistant") {
            let content = msg.content || "";
            let toolCalls = msg.tool_calls || [];
            let reasoning = msg.reasoning || "";
            const thinkMatch = content.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
            if (thinkMatch) {
                reasoning = (reasoning ? reasoning + "\n" : "") + thinkMatch[1];
                content = content.slice(thinkMatch[0].length);
            }
            content = content.trim();
            if (reasoning.trim()) {
                const details = document.createElement("details");
                details.className = "chat-msg chat-reasoning";
                const isStreaming = chatLoading && i === chatMessages.length - 1;
                details.open = !!(isStreaming || reasoningOpenSet.has(i));
                let programmatic = true;
                details.addEventListener("toggle", () => {
                    if (programmatic) return;
                    if (details.open) {
                        reasoningOpenSet.add(i);
                        details.setAttribute("data-user-open", "1");
                    } else {
                        reasoningOpenSet.delete(i);
                        reasoningScrollMap.delete(i);
                        details.removeAttribute("data-user-open");
                    }
                });
                setTimeout(() => { programmatic = false; }, 0);
                const summary = document.createElement("summary");
                summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
                details.appendChild(summary);
                const pre = document.createElement("div");
                pre.className = "reasoning-body markdown-body";
                pre.innerHTML = renderMarkdown(reasoning, { plain: true });
                details.appendChild(pre);
                container.appendChild(details);
                if (isStreaming) chatChildAutoScroll(container, pre);
                else {
                    const saved = reasoningScrollMap.get(i);
                    if (saved != null) pre.scrollTop = saved;
                    pre.addEventListener("scroll", () => { reasoningScrollMap.set(i, pre.scrollTop); });
                }
            }
            if (content) {
                const html = renderMarkdown(content);
                const segs = (typeof splitAssistantHtml === "function") && splitAssistantHtml(html);
                if (segs) {
                    let proseN = 0;
                    segs.forEach(seg => {
                        const wrap = document.createElement("div");
                        if (seg.type === "card") wrap.className = "chat-msg chat-assistant-card";
                        else wrap.className = "chat-msg chat-assistant markdown-body";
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
            lastToolCalls = [];
            toolCalls.forEach(tc => {
                if (tc.id && String(tc.id).indexOf("uiobs_") === 0) return;
                const div = document.createElement("div");
                div.className = "chat-msg chat-tool-call";
                if (tc.id) div.dataset.toolCallId = tc.id;
                const toolName = tc.function.name;
                const resultContent = tc.id ? toolResultMap[tc.id] : null;
                const durationMs = tc.id ? toolDurationMap[tc.id] : null;
                const timedRunning = (typeof isTimedRunningTool === "function")
                    ? isTimedRunningTool(toolName)
                    : (toolName === "exec_lua" || toolName === "exec_module"
                        || toolName === "call_mcp_tool" || toolName === "list_mcp_tools");
                const hasResult = resultContent !== undefined && resultContent !== null;
                if (tc.id && execToolStartedAt[tc.id] && (hasResult || !chatLoading)) {
                    delete execToolStartedAt[tc.id];
                } else if (tc.id && execToolStartedAt[tc.id]) {
                    tc._runningMeta = execToolStartedAt[tc.id];
                }
                const treeCardHtml = (hasResult && typeof tryRenderToolTreeCard === "function")
                    ? tryRenderToolTreeCard(resultContent)
                    : null;
                if (treeCardHtml) {
                    const wrap = document.createElement("div");
                    wrap.className = "chat-msg chat-assistant-card";
                    if (tc.id) wrap.dataset.toolCallId = tc.id;
                    wrap.innerHTML = treeCardHtml;
                    tc._el = wrap;
                    lastToolCalls.push(tc);
                    container.appendChild(wrap);
                    return;
                }
                div.innerHTML = formatToolCall(tc, durationMs, hasResult ? resultContent : null);
                if (hasResult) {
                    let isError = false;
                    let isWarning = false;
                    try { const p = JSON.parse(resultContent); if (p && p.error) isError = true; else if (p && p.warning) isWarning = true; } catch (e) {}
                    if (isError) {
                        div.classList.add("has-error");
                        div.classList.add("has-result");
                        div.onclick = () => openAdminToolResult(toolName, resultContent, tc.function.arguments);
                    } else {
                        if (isWarning) div.classList.add("has-warning");
                        div.classList.add("has-result");
                        div.onclick = () => openAdminToolResult(toolName, resultContent, tc.function.arguments);
                    }
                } else if (timedRunning && chatLoading) {
                    div.classList.add("has-result");
                    div.onclick = () => showToolResult(toolName, null, tc.function.arguments);
                }
                tc._el = div;
                lastToolCalls.push(tc);
                container.appendChild(div);
            });
        }
    });
    if (chatThinking) {
        const div = document.createElement("div");
        div.className = "chat-msg chat-loading";
        div.textContent = chatLoadingLabel();
        const dots = document.createElement("span");
        dots.className = "loading-dots";
        div.appendChild(dots);
        container.appendChild(div);
    }
}

function ensureExecRunningTimer() {
    // Safety net: never keep ticking after the turn is idle (missed clear / reconnect race).
    if (!chatLoading && Object.keys(execToolStartedAt || {}).length) {
        clearExecToolRunning({ stripBadges: true });
        return;
    }
    const runningIds = Object.keys(execToolStartedAt || {});
    if (runningIds.length > 0) {
        if (!execRunningTimer) {
            execRunningTimer = setInterval(() => {
                // Drop map if session ended while timer was already scheduled.
                if (!chatLoading) {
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
                    const el = document.querySelector(`.chat-tool-call[data-tool-call-id="${CSS.escape(id)}"] .tool-duration`);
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

setupChatContextMenu("chat-messages", {
    isBusy: () => !!chatLoading,
    onInterruptToolCall: async (toolCallId) => {
        if (!toolCallId || chatLoading || !currentSite) return;
        if (typeof interruptToolCallResult !== "function") return;
        const next = interruptToolCallResult(chatMessages, toolCallId);
        if (next === chatMessages) return;
        chatMessages = next;
        renderChat();
        try {
await api("POST", "/sites/" + currentSite.slug + "/chat", withChatThread({ save: true, messages: chatMessages }));
        } catch (e) {
            console.warn("save after interrupt tool result failed", e);
        }
    },
    // Root-only: kill the external process (e.g. running bash) that is backing
    // the given tool call. Server matches by owner.tool_call_id and only kills
    // registry entries that are still active. canKillToolProcess is called at
    // right-click time so gating reflects the current session (currentUserRole
    // is null at script load; set after /me returns).
    canKillToolProcess: () => currentUserRole === "root",
    onKillToolProcess: async (toolCallId) => {
        if (currentUserRole !== "root") return;
        if (!toolCallId) return;
        try {
            if (!currentSite) return;
            const r = await api("POST", "/sites/" + encodeURIComponent(currentSite.slug) + "/tool-process/kill", { tool_call_id: toolCallId });
            if (r && r.closed) {
                if (typeof showToast === "function") {
                    showToast("Killed " + r.closed + " process(es)", "info");
                }
            }
        } catch (e) {
            const msg = (e && e.message) ? e.message : String(e);
            if (typeof showToast === "function") {
                showToast("Kill failed: " + msg, "error");
            } else {
                console.warn("kill tool process failed", e);
            }
        }
    },
});

let execJsApprovedUntil = 0;

async function executeClientTool(name, argsStr) {
    const args = JSON.parse(argsStr || "{}");
    if (name === "toggle_preview") {
        // Explicit show/hide — do not cycle through "none" (UI button does that)
        const show = args.show !== false;
        let warning = null;
        if (show) {
            let pagePath = args.path || "";
            // Strip /static/ prefix if mistakenly included
            if (pagePath.replace(/^\//, "").startsWith("static/")) {
                pagePath = pagePath.replace(/^\/?static\//, "");
                warning = "path should not include '/static/' prefix — it has been stripped. Use bare filename (e.g. 'page.html') next time.";
            }
            // Build the target URL to probe
            const targetUrl = pagePath
                ? "/" + currentSite.slug + "/" + pagePath.replace(/^\//, "")
                : "/" + currentSite.slug + "/";
            // Probe the page exists before loading
            let probeOk = false;
            try {
                const probe = await fetch(targetUrl, {method: "GET", cache: "no-store"});
                probeOk = probe.ok || probe.status === 304;
            } catch (e) { probeOk = false; }
            if (!probeOk) {
                const desc = pagePath
                    ? "page '" + pagePath + "' not found (probe " + targetUrl + " failed)"
                    : "default page not found (probe " + targetUrl + " failed). Create index.html or set INDEX_PAGE in .env";
                return JSON.stringify({error: desc});
            }
            if (pagePath) {
                // Open a specific page instead of default index
                const iframe = document.getElementById("site-iframe");
                const previewPanel = document.getElementById("preview-panel");
                const filePanel = document.getElementById("file-panel");
                const editorPanel = document.getElementById("editor-panel");
                filePanel.classList.add("hidden");
                editorPanel.classList.add("hidden");
                previewPanel.classList.remove("hidden");
                if (currentSite) panelSlug.preview = currentSite.slug;
                const url = targetUrl + "?_preview=1";
                iframe.src = url;
                localStorage.setItem(CONTENT_VIEW_KEY, "preview");
                updateViewSegment();
                updateChatWidthHandle();
                const result = {ok: true, view: "preview", url};
                if (warning) result.warning = warning;
                return JSON.stringify(result);
            }
            setContentView("preview");
        } else {
            if (getContentView() === "preview") setContentView("files");
        }
        const result = {ok: true, view: getContentView()};
        if (warning) result.warning = warning;
        return JSON.stringify(result);
    } else if (name === "toggle_cron") {
        const show = args.show !== false;
        const panel = document.getElementById("cron-panel");
        const isHidden = panel.classList.contains("hidden");
        if (show && isHidden) toggleCron();
        else if (!show && !isHidden) toggleCron();
        return JSON.stringify({ok: true, view: panel.classList.contains("hidden") ? "files" : "cron"});
    } else if (name === "reload_ui") {
        const panels = ["files"];
        loadFiles();
        const iframe = document.getElementById("site-iframe");
        let previewUrl = null;
        if (!document.getElementById("preview-panel").classList.contains("hidden")) {
            const toIndex = args.to_index === true;
            const defaultPageUrl = "/" + currentSite.slug + "/";
            let pageUrl = null;
            if (!toIndex) {
                try {
                    const currentHref = iframe.contentWindow && iframe.contentWindow.location.href;
                    if (currentHref && currentHref !== "about:blank") {
                        const currentUrl = new URL(currentHref, window.location.origin);
                        if (currentUrl.pathname.indexOf(defaultPageUrl) === 0) {
                            pageUrl = currentUrl.pathname + currentUrl.search + currentUrl.hash;
                        }
                    }
                } catch (e) { /* use iframe.src or the default page below */ }
                if (!pageUrl && iframe.src && iframe.src !== "about:blank") {
                    try {
                        const srcUrl = new URL(iframe.src, window.location.origin);
                        if (srcUrl.pathname.indexOf(defaultPageUrl) === 0) {
                            pageUrl = srcUrl.pathname + srcUrl.search + srcUrl.hash;
                        }
                    } catch (e) { /* use the default page below */ }
                }
            }
            if (!pageUrl) pageUrl = defaultPageUrl;
            const needsProbe = toIndex || pageUrl === defaultPageUrl;
            if (needsProbe) {
                // Probe the target page before loading it — fail loudly if missing.
                // GET (not HEAD) so handler-based routes and static serving answer the
                // same way the iframe would; no _preview param keeps the body un-injected.
                let ok = false;
                try {
                    const probe = await fetch(pageUrl, {method: "GET", cache: "no-store"});
                    ok = probe.ok || probe.status === 304;
                } catch (e) { ok = false; }
                if (!ok) {
                    const targetDescription = toIndex ? "default page" : "current preview page";
                    return JSON.stringify({error: targetDescription + " not found for site '" + currentSite.slug + "' (probe " + pageUrl + " failed)."});
                }
            }
            const previewTarget = new URL(pageUrl, window.location.origin);
            if (previewTarget.searchParams.get("_preview") !== "1") previewTarget.searchParams.set("_preview", "1");
            previewUrl = previewTarget.pathname + previewTarget.search + previewTarget.hash;
            if (panelSlug.preview !== currentSite.slug) {
                iframe.src = "about:blank";
                panelSlug.preview = currentSite.slug;
                setTimeout(() => { iframe.src = previewUrl; }, 50);
            } else {
                iframe.src = previewUrl;
            }
            panels.push("preview");
        }
        if (!document.getElementById("cron-panel").classList.contains("hidden")) {
            loadCronJobs();
            panels.push("cron");
        }
        const widgetsPanelReload = document.getElementById("widgets-panel");
        if (widgetsPanelReload && !widgetsPanelReload.classList.contains("hidden")) {
            loadWidgets();
            panels.push("widgets");
        }
        return JSON.stringify({ok: true, reloaded: panels, url: previewUrl});
    } else if (name === "get_console_logs") {
        const logs = getIframeConsoleLogs(args.clear);
        if (logs.length === 0) return JSON.stringify({ok: true, logs: [], message: "No console output"});
        const formatted = logs.map(l => `[${l.level}] ${l.text}`);
        return JSON.stringify({ok: true, count: logs.length, logs: formatted});
    } else if (name === "exec_js") {
        const mode = (document.getElementById("cfg-exec-js-mode") || {}).value || "auto_deny";
        if (mode === "auto_approve") {
            execJsApprovedUntil = Infinity;
        }
        if (execJsApprovedUntil !== Infinity && Date.now() >= execJsApprovedUntil) {
            const decision = await showExecJsConfirm(args.code || "", mode);
            if (decision === "deny") {
                return JSON.stringify({error: "user denied exec_js"});
            } else if (decision === "timeout") {
                return JSON.stringify({error: "user authorization timed out (exec_js requires user approval in the browser)"});
            } else if (decision === "session") {
                execJsApprovedUntil = Infinity;
            }
        }
        const iframe = document.getElementById("site-iframe");
        if (document.getElementById("preview-panel").classList.contains("hidden")) {
            setContentView("preview");
        }
        try {
            const win = iframe.contentWindow;
            if (!win) return JSON.stringify({error: "iframe not accessible"});
            const result = win.eval(args.code);
            return JSON.stringify({ok: true, result: String(result == null ? "null" : result).slice(0, 4096)});
        } catch (e) {
            return JSON.stringify({error: e.message});
        }
    }
    return JSON.stringify({error: "unknown client tool"});
}

// Loading footer label: distinguish thinking vs tool execution.
// Open = current turn has tool_calls without a matching tool result yet.
function chatHasOpenToolCalls() {
    const haveResult = {};
    for (let i = 0; i < chatMessages.length; i++) {
        const m = chatMessages[i];
        if (m.role === "tool" && m.tool_call_id) haveResult[m.tool_call_id] = true;
    }
    for (let i = chatMessages.length - 1; i >= 0; i--) {
        const m = chatMessages[i];
        if (m.role === "user") break;
        if (m.role === "assistant" && m.tool_calls) {
            for (let j = 0; j < m.tool_calls.length; j++) {
                const id = m.tool_calls[j].id;
                if (id && !haveResult[id]) return true;
            }
        }
    }
    return false;
}

function chatLoadingLabel() {
    const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
    if (chatStopping) return tr("Stopping");
    if (chatLoading === "compact") return tr("Compacting");
    if (chatLoading === "streaming") return tr("Streaming");
    if (chatHasOpenToolCalls()) return tr("Running tools");
    return tr("Thinking");
}

function updateThinkingIndicator() {
    const container = document.getElementById("chat-messages");
    if (!container) return;
    const label = chatLoadingLabel();
    if (chatList) {
        if (chatThinking) {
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
                if (existing.firstChild) existing.firstChild.nodeValue = label;
                else existing.textContent = label;
                if (chatList) chatList.register(chatList.partKey(null, "loading"), existing);
            }
        } else {
            chatList.setLoading(false);
        }
        return;
    }
    const existing = container.querySelector(".chat-loading");
    if (chatThinking) {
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

const chatRetryCountdown = createRetryCountdown();

// Show Resume when the turn is idle but history ends mid-turn (tool result,
// assistant with only tool_calls, or a persisted user row that was not answered).
// Also when the last row is a max-iterations system note — Resume strips that
// note and re-dispatches clean history.
function chatMessageHasAiText(m) {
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

/** Drop trailing max-iter warn from local history (server strips DB on resume). */
function stripTrailingMaxIterationsWarnLocal(list) {
    if (!Array.isArray(list)) return false;
    let changed = false;
    while (list.length > 0 && isMaxIterationsWarnMessage(list[list.length - 1])) {
        list.pop();
        changed = true;
    }
    return changed;
}

function lastChatResumeMessage(skipCount) {
    if (!Array.isArray(chatMessages) || !chatMessages.length) return null;
    let skipped = 0;
    for (let i = chatMessages.length - 1; i >= 0; i--) {
        const m = chatMessages[i];
        if (!m || m.role === "notification" || m.role === "usage") continue;
        if (skipped < (skipCount || 0)) {
            skipped++;
            continue;
        }
        return m;
    }
    return null;
}

function isAssistantErrorMessage(m) {
    if (!m || m.role !== "assistant") return false;
    const c = typeof m.content === "string" ? m.content.trim() : "";
    return c.startsWith("[Error]") || c.startsWith("Error:");
}

function latestChatToolBatchIncomplete() {
    if (!Array.isArray(chatMessages)) return false;
    let assistantIndex = -1;
    let expected = null;
    for (let i = chatMessages.length - 1; i >= 0; i--) {
        const m = chatMessages[i];
        if (!m || m.role === "notification" || m.role === "usage") continue;
        if (m.role === "assistant" && Array.isArray(m.tool_calls) && m.tool_calls.length) {
            assistantIndex = i;
            expected = new Set(m.tool_calls.filter(tc => tc && tc.id).map(tc => String(tc.id)));
            break;
        }
        if (m.role !== "tool") break;
    }
    if (assistantIndex < 0 || !expected || expected.size === 0) return false;
    for (let i = assistantIndex + 1; i < chatMessages.length; i++) {
        const m = chatMessages[i];
        if (!m || m.role === "notification" || m.role === "usage") continue;
        if (m.role !== "tool") break;
        if (m.tool_call_id) expected.delete(String(m.tool_call_id));
    }
    return expected.size > 0;
}

function shouldShowChatResume() {
    if (chatLoading) return false;
    if (!currentSite) return false;
    const last = lastChatResumeMessage();
    if (!last) return false;
    if (last.role === "user") return true;
    if (last.role === "tool") return true;
    if (last.role === "assistant") {
        // Max-iter / error / tool_calls / empty assistant are not final replies.
        if (isMaxIterationsWarnMessage(last)) return true;
        if (isAssistantErrorMessage(last)) return true;
        if (last.tool_calls && last.tool_calls.length) return true;
        if (!chatMessageHasAiText(last)) return true;
        return false;
    }
    return false;
}

function updateChatResumeBar() {
    const bar = document.getElementById("chat-resume-bar");
    const btn = document.getElementById("btn-chat-resume");
    if (!bar) return;
    const show = shouldShowChatResume();
    bar.classList.toggle("hidden", !show);
    if (btn) btn.disabled = !!chatLoading || !show;
    const tr = window.LuanI18n ? LuanI18n.t : null;
    const hint = bar.querySelector(".chat-resume-hint");
    if (hint && tr) {
        const last = lastChatResumeMessage();
        if (isMaxIterationsWarnMessage(last)) {
            const prev = lastChatResumeMessage(1);
            if (prev && prev.role === "tool") {
                hint.textContent = tr("Reached max iterations. Resume to continue from the last tool result.");
            } else if (prev && prev.role === "user") {
                hint.textContent = tr("Reached max iterations. Resume to continue from the unanswered user message.");
            } else {
                hint.textContent = tr("Reached max iterations. Resume to continue.");
            }
        } else if (last && last.role === "user") {
            hint.textContent = tr("Conversation has an unanswered user message. Resume to continue.");
        } else if (isAssistantErrorMessage(last)) {
            hint.textContent = tr("Conversation ended with an error. Resume to continue.");
        } else {
            hint.textContent = tr("Conversation stopped mid-turn (e.g. after a tool result). Resume to continue.");
        }
    }
    if (btn && tr) {
        btn.innerHTML = "▶ " + tr("Resume");
    }
}

// Re-dispatch durable history through the agent loop (no new user message).
async function resumeChat() {
    if (chatLoading || !shouldShowChatResume() || !currentSite) return;
    const slug = currentSite.slug;
    // Local UX: drop max-iter bubble immediately (server also strips DB).
    if (stripTrailingMaxIterationsWarnLocal(chatMessages)) {
        renderChat();
    }
    chatLoading = true;
    chatThinking = true;
    chatStopping = false;
    isChatSender = true;
    updateSendButton();
    updateThinkingIndicator();
    chatAutoScroll(document.getElementById("chat-messages"), { force: true });

    try {
        const provider = document.getElementById("chat-provider-select").value || undefined;
        const model = getSelectedModel();
        const body = withChatThread({
            resume: true,
            site_name: currentSite.name,
            client_tools: ["toggle_preview", "toggle_cron", "reload_ui", "exec_js", "get_console_logs"],
            provider,
            model,
        });
        const result = await api("POST", "/sites/" + slug + "/chat", body);
        if (!currentSite || currentSite.slug !== slug) return;
        if (result && result.session_id) chatSessionId = result.session_id;
    } catch (e) {
        if (!currentSite || currentSite.slug !== slug) return;
        chatLoading = false;
        chatThinking = false;
        chatStopping = false;
        isChatSender = false;
        clearExecToolRunning();
        const msg = (typeof formatChatNetworkError === "function")
            ? formatChatNetworkError(e, "Resume failed")
            : (e.message || "Resume failed");
        chatMessages.push({ role: "assistant", content: "[Error] " + msg });
        updateSendButton();
        renderChat();
    }
}

function updateSendButton() {
    updateSendButtonBase("btn-send-chat", chatLoading);
    updateChatResumeBar();
}

let _lastChatUsage = null;
function updateChatUsage(usage) {
    if (usage) _lastChatUsage = usage;
    const providerName = document.getElementById("chat-provider-select").value;
    updateUsageDisplay("chat-usage", usage, chatProviders || [], providerName);
}

function stopChat() {
    if (chatSessionId && currentSite) {
        chatStopping = true;
        updateThinkingIndicator();
        fetch(API + "/sites/" + currentSite.slug + "/chat/stop", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({session_id: chatSessionId, thread_id: getChatThreadId()}),
        }).catch(() => {});
    }
}

function connectChat(slug) {
    slug = slug || (currentSite && currentSite.slug);
    if (!slug) return;
    if (chatConn) { if (chatProcessPanel) chatProcessPanel.onTransportClose(); chatConn.disconnect(); chatConn = null; }
    // New site/session: drop previous card live-state cache (connect sync will refill).
    if (typeof clearUiPatchCache === "function") clearUiPatchCache();
    // Drop hanging tool timers from previous connection (restart / site switch / reconnect).
    clearExecToolRunning();
    isChatSender = false;
    chatSessionId = null;
    let streamingEl = null;
    let reasoningEl = null;
    let replaying = false;
    // seq is per chat session (server restarts at 1 each turn). Must reset when
    // session_id changes; never advance watermark from history.last_seq before
    // event_buffer replay (that would drop the whole replay).
    let seenSessionId = null;
    let seenEventSeq = 0;
    let lastMessageId = 0;
    // history_begin..history_end: append only, render once at end (avoid O(N²) full redraws).
    let loadingHistory = false;
    // During event_buffer replay after history: skip stream chunks that already
    // belong to a completed assistant turn in DB. History often ends on a tool
    // result, so the old "last is assistant" check let the first old chunk
    // through as a short ghost bubble (e.g. "测试") until final done refresh.
    // thinking → new AI generation not yet in history (apply chunks);
    // assistant_end → that generation finished (skip further old chunks).
    let replaySkipStream = false;
    // End-to-end chat open timing: connect → transport open → history stream → first paint.
    const tConnect0 = chatPerf.now();
    let tOpenAt = 0;
    let tHistBeginAt = 0;
    let histMsgCount = 0;
    let openTransport = null;
    chatPerf.mark("connectChat:start", { slug, t: +tConnect0.toFixed(1) });

    function noteEventSession(sessionId) {
        if (!sessionId) return;
        if (sessionId !== seenSessionId) {
            seenSessionId = sessionId;
            seenEventSeq = 0;
        }
    }

    function historyEndsWithCompletedAssistantTurn(msgs) {
        if (!Array.isArray(msgs) || !msgs.length) return false;
        const last = msgs[msgs.length - 1];
        if (!last) return false;
        if (last.role === "usage" || last.role === "tool") return true;
        if (last.role === "assistant" && (last.tool_calls || (last.content && String(last.content).length))) {
            return true;
        }
        return false;
    }

    function messageFromEvent(event) {
        if (!event || !event.role) return null;
        const m = { role: event.role };
        if (event.id != null) m.id = event.id;
        if (event.content !== undefined) m.content = event.content;
        if (event.reasoning != null) m.reasoning = event.reasoning;
        if (event.model != null) m.model = event.model;
        if (event.tool_calls) m.tool_calls = event.tool_calls;
        if (event.tool_call_id) m.tool_call_id = event.tool_call_id;
        if (event.duration_ms != null) m.duration_ms = event.duration_ms;
        if (event.created_at != null) m.created_at = event.created_at;
        if (event.usage != null) m.usage = event.usage;
        return m;
    }

    // Idempotent apply: prefer stable server id; merge optimistic user / stream assistant (no id).
    function upsertChatMessage(msg) {
        if (!msg || !msg.role) return;
        if (msg.id != null) {
            const id = msg.id;
            if (typeof id === "number" && id > lastMessageId) lastMessageId = id;
            const idx = chatMessages.findIndex(m => m.id === id);
            if (idx >= 0) {
                chatMessages[idx] = Object.assign({}, chatMessages[idx], msg);
                if (chatList) chatList.retargetAssistantIfNeeded(chatMessages[idx]);
                return;
            }
            if (msg.role === "user") {
                for (let i = chatMessages.length - 1; i >= 0; i--) {
                    const m = chatMessages[i];
                    if (m.role === "user" && m.id == null && userContentsEqual(m.content, msg.content)) {
                        const prevKey = m._listKey || (chatList ? chatList.msgKey(m, i) : null);
                        chatMessages[i] = Object.assign({}, m, msg);
                        // Keep optimistic user bubble DOM: tmp:user → id:{serverId}.
                        if (chatList && prevKey && msg.id != null) {
                            chatList.retarget(prevKey, "id:" + String(msg.id));
                            chatMessages[i]._listKey = "id:" + String(msg.id);
                        }
                        return;
                    }
                }
            }
            if (msg.role === "tool" && msg.tool_call_id) {
                const tidx = chatMessages.findIndex(m => m.role === "tool" && m.tool_call_id === msg.tool_call_id);
                if (tidx >= 0) {
                    // Client-tool cells are first pushed with no id (see
                    // pending_tool handler), so their chatList key is
                    // "tool:<tool_call_id>". When the durable tool message
                    // arrives with an id, retarget the list key to "id:<id>"
                    // so the next renderChat sees the same row instead of a
                    // ghost insert (would drop the old DOM and possibly fail
                    // to build the new one — the "one-frame flash" bug).
                    const prevKey = chatMessages[tidx]._listKey
                        || (chatList ? chatList.msgKey(chatMessages[tidx], tidx) : null);
                    chatMessages[tidx] = Object.assign({}, chatMessages[tidx], msg);
                    if (chatList && prevKey && msg.id != null) {
                        chatList.retarget(prevKey, "id:" + String(msg.id));
                        chatMessages[tidx]._listKey = "id:" + String(msg.id);
                    }
                    return;
                }
            }
            // Stream assistant has no id until durable type=message; replace trailing open row.
            if (msg.role === "assistant") {
                const last = chatMessages[chatMessages.length - 1];
                if (last && last.role === "assistant" && last.id == null) {
                    chatMessages[chatMessages.length - 1] = Object.assign({}, last, msg);
                    if (chatList) chatList.retargetAssistantIfNeeded(chatMessages[chatMessages.length - 1]);
                    return;
                }
            }
        }
        chatMessages.push(msg);
        if (chatList) chatList.retargetAssistantIfNeeded(msg);
    }

    function removeOptimisticUser(text) {
        for (let i = chatMessages.length - 1; i >= 0; i--) {
            const msg = chatMessages[i];
            if (msg && msg.role === "user" && msg.id == null && userContentsEqual(msg.content, text)) {
                chatMessages.splice(i, 1);
                return true;
            }
        }
        return false;
    }

    // Clear stream ownership so later turns do not reuse/reorder prior bubbles.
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

    /** Segment streaming HTML: prose vs .chat-ui-card (with optional data-ui-id). */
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
     * Paint streaming assistant content without full renderChat.
     * Cards with data-ui-id stay in-document and are only reordered (never park/innerHTML),
     * so webview iframes do not reload on every token.
     */
    function paintStreamingContent(html) {
        const container = document.getElementById("chat-messages");
        if (!container) return;
        // Only drop registered thinking footer; retry footers stay until re-registered/ended.
        if (chatList) chatList.setLoading(false);
        else {
            const loading = container.querySelector(".chat-loading");
            if (loading && loading.parentNode) loading.parentNode.removeChild(loading);
        }

        const segs = normalizeStreamSegs(html).map((seg) => {
            if (seg.type !== "card") return seg;
            return { type: "card", html: streamWidgetLoadingHtml(seg.id), id: seg.id };
        });
        const hasStreamingWidget = segs.some((seg) => seg.type === "card");
        if (!segs.length) {
            if (!hasStreamingWidget && (chatThinking || chatLoading)) updateThinkingIndicator();
            return;
        }

        const lastMsg = chatMessages[chatMessages.length - 1];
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
                    if (!hasStreamingWidget && (chatThinking || chatLoading)) updateThinkingIndicator();
                    chatAutoScroll(container);
                    return;
                }
            }
        }

        // Pure prose path: single bubble, no cards — cheap innerHTML.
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
            if (!hasStreamingWidget && (chatThinking || chatLoading)) updateThinkingIndicator();
            chatAutoScroll(container);
            return;
        }

        // Prefer keyed card wraps from chatList when available.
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
        if (chatList && mk) {
            for (let si0 = 0; si0 < segs.length; si0++) {
                const s0 = segs[si0];
                if (s0.type === "card" && s0.id) {
                    const keyed = chatList.get(chatList.partKey(mk, "card", s0.id));
                    if (keyed) cardWrapById[s0.id] = keyed;
                }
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
            // Still referenced in frag? skip
            let used = false;
            for (let fi = 0; fi < frag.length; fi++) {
                if (frag[fi] === cardWrapById[id]) { used = true; break; }
            }
            if (used) continue;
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
        if (!hasStreamingWidget && (chatThinking || chatLoading)) updateThinkingIndicator();
        chatAutoScroll(container);
    }

    function appendContentChunk(text) {
        if (!text) return;
        chatThinking = false;
        // After thinking/tool_call, streamingEl is cleared; reuse open stream assistant
        // and append a content bubble in-place (never full renderChat for tokens).
        const last = chatMessages[chatMessages.length - 1];
        if (last && last.role === "assistant" && last.id == null) {
            if (chatList) chatList.ensureStreamKey(last);
            last.content = (last.content || "") + text;
            paintStreamingContent(renderMarkdown(last.content));
            return;
        }
        clearChatStreamMarkers();
        const row = { role: "assistant", content: text };
        if (chatList) row._listKey = chatList.beginStreamAssistant();
        chatMessages.push(row);
        paintStreamingContent(renderMarkdown(text));
    }

    // forceNew: start a fresh details after tool result / new assistant (do not reuse prior block).
    function ensureLiveReasoningEl(forceNew) {
        const container = document.getElementById("chat-messages");
        if (!container) return null;
        const last = chatMessages[chatMessages.length - 1];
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
        // Create one details block without full chat rebuild (keeps webview mounts).
        if (chatList) chatList.setLoading(false);
        else {
            const loading = container.querySelector(".chat-loading");
            if (loading && loading.parentNode) loading.parentNode.removeChild(loading);
        }
        const details = document.createElement("details");
        details.className = "chat-msg chat-reasoning";
        details.open = true; // live stream: expand until done (then auto-collapse unless user-open)
        const summary = document.createElement("summary");
        summary.textContent = window.LuanI18n ? LuanI18n.t("Reasoning") : "Reasoning";
        details.appendChild(summary);
        const pre = document.createElement("div");
        pre.className = "reasoning-body markdown-body";
        details.appendChild(pre);
        // Track manual open/close so done/renderChat does not force-close user intent.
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
        if (chatThinking || chatLoading) updateThinkingIndicator();
        return reasoningEl;
    }

    function appendThinkChunk(text) {
        if (!text) return;
        const last = chatMessages[chatMessages.length - 1];
        const isNewMsg = !(last && last.role === "assistant" && last.id == null);
        if (isNewMsg) {
            clearChatStreamMarkers();
            const row = { role: "assistant", content: "", reasoning: text };
            if (chatList) row._listKey = chatList.beginStreamAssistant();
            chatMessages.push(row);
        } else {
            if (chatList) chatList.ensureStreamKey(last);
            last.reasoning = (last.reasoning || "") + text;
        }
        streamingEl = null;
        const msgIdx = chatMessages.length - 1;
        // Never full-renderChat for reasoning — park/rebuild still janks iframes.
        const body = chatMessages[msgIdx].reasoning || "";
        if (!body.trim()) return; // Keep whitespace chunks in data, not as empty details.
        const bodyEl = ensureLiveReasoningEl(isNewMsg);
        if (!bodyEl) return;
        bodyEl.innerHTML = renderMarkdown(body, { plain: true });
        chatChildAutoScroll(document.getElementById("chat-messages"), bodyEl);
        chatAutoScroll(document.getElementById("chat-messages"));
    }

    /** Append one live tool-call row without full chat rebuild. Returns false if fallback needed. */
    function appendLiveToolCallCell(tc) {
        if (!tc) return false;
        const container = document.getElementById("chat-messages");
        if (!container) return false;
        // Hide send-time pseudo inject
        if (tc.id && String(tc.id).indexOf("uiobs_") === 0) return true;
        const toolName = (tc.function && tc.function.name) || tc.name || "";
        if (!toolName || typeof formatToolCall !== "function") return false;
        const timedRunning = (typeof isTimedRunningTool === "function")
            ? isTimedRunningTool(toolName)
            : (toolName === "exec_lua" || toolName === "exec_module"
                || toolName === "call_mcp_tool" || toolName === "list_mcp_tools");
        // The server sends tool_started at the real serial execution boundary.
        if (tc.id && execToolStartedAt[tc.id]) {
            tc._runningMeta = execToolStartedAt[tc.id];
        }
        // Existing cell: keep DOM, still refresh running meta / HTML when needed.
        const existing = (tc.id && chatList) ? chatList.getTool(tc.id) : null;
        if (existing) {
            tc._el = existing;
            if (timedRunning && chatLoading) {
                existing.classList.add("has-result");
                existing.innerHTML = formatToolCall(tc, null, null);
                existing.onclick = () => showToolResult(toolName, null, (tc.function && tc.function.arguments) || tc.arguments);
            }
            ensureExecRunningTimer();
            return true;
        }
        // Drop registered loading footer before append; renderChat would recreate it.
        if (chatList) chatList.setLoading(false);
        else {
            const loading = container.querySelector(".chat-loading");
            if (loading && loading.parentNode) loading.parentNode.removeChild(loading);
        }
        const div = document.createElement("div");
        div.className = "chat-msg chat-tool-call";
        if (tc.id) div.dataset.toolCallId = tc.id;
        div.innerHTML = formatToolCall(tc, null, null);
        if (timedRunning && chatLoading) {
            div.classList.add("has-result");
            div.onclick = () => showToolResult(toolName, null, (tc.function && tc.function.arguments) || tc.arguments);
        }
        tc._el = div;
        if (chatList) chatList.placeBeforeLoading(div);
        else container.appendChild(div);
        if (chatList && tc.id) chatList.register(chatList.partKey(null, "tc", tc.id), div);
        if (chatThinking || chatLoading) updateThinkingIndicator();
        ensureExecRunningTimer();
        return true;
    }

    /**
     * Zero-reconcile: paint durable assistant prose without renderChat/commitDesired.
     * For turns that never streamed (max-iterations / length warning after tools).
     * Registers + placeBeforeLoading only; does not touch other keyed rows.
     * @returns {boolean} false if caller should fall back to full renderChat
     */
    function appendDurableAssistantBubble(msg) {
        if (!msg || msg.role !== "assistant") return false;
        let content = msg.content == null ? "" : String(msg.content);
        if (!content) return true;
        const container = document.getElementById("chat-messages");
        if (!container || typeof renderMarkdown !== "function") return false;

        // Match renderChat: peel leading <think>…</think> into reasoning (content only painted here).
        const thinkMatch = content.match(/^\s*<think>([\s\S]*?)<\/think>\s*/);
        if (thinkMatch) content = content.slice(thinkMatch[0].length);
        content = content.trim();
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

        // Already have prose under this key: update if content differs (do not skip warning
        // text when a wrong retarget left stale stream HTML on the durable id).
        if (chatList && mk) {
            const existing = chatList.get(chatList.partKey(mk, "prose", 0));
            if (existing && existing.isConnected) {
                const segs0 = (typeof splitAssistantHtml === "function") ? splitAssistantHtml(html) : null;
                const want = (segs0 && segs0[0] && segs0[0].type !== "card")
                    ? (segs0[0].html || "")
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
                if (chatThinking || chatLoading) updateThinkingIndicator();
                return true;
            }
        }
        const segs = (typeof splitAssistantHtml === "function") ? splitAssistantHtml(html) : null;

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
                        if (got && got.isConnected) continue;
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

        if (chatThinking || chatLoading) updateThinkingIndicator();
        return true;
    }

    /** Update an existing tool-call cell when tool result arrives (avoid full rebuild). */
    function patchLiveToolResultCell(msg, event) {
        if (!msg || !msg.tool_call_id) return false;
        const container = document.getElementById("chat-messages");
        if (!container) return false;
        const id = String(msg.tool_call_id);
        let el = chatList ? chatList.getTool(id) : null;
        if (!el) {
            el = container.querySelector(`.chat-tool-call[data-tool-call-id="${CSS.escape(id)}"]`);
            if (el && chatList) chatList.register(chatList.partKey(null, "tc", id), el);
        }
        if (!el) return false;
        // Tree-card tools (restore_widget etc.) need full re-render for interactive body.
        if (typeof tryRenderToolTreeCard === "function" && tryRenderToolTreeCard(msg.content)) {
            return false;
        }
        if (msg.tool_call_id && execToolStartedAt[msg.tool_call_id]) {
            delete execToolStartedAt[msg.tool_call_id];
        }
        const toolName = (event && event.name) || "";
        let args = null;
        // Find matching tool_call args from chatMessages
        for (let i = chatMessages.length - 1; i >= 0; i--) {
            const m = chatMessages[i];
            if (m.role === "assistant" && m.tool_calls) {
                for (let j = 0; j < m.tool_calls.length; j++) {
                    if (m.tool_calls[j].id === msg.tool_call_id) {
                        args = m.tool_calls[j].function && m.tool_calls[j].function.arguments;
                        if (typeof formatToolCall === "function") {
                            el.innerHTML = formatToolCall(
                                m.tool_calls[j],
                                msg.duration_ms != null ? msg.duration_ms : null,
                                msg.content
                            );
                        }
                        break;
                    }
                }
            }
        }
        let isError = false;
        let isWarning = false;
        try { const p = JSON.parse(msg.content); if (p && p.error) isError = true; else if (p && p.warning) isWarning = true; } catch (e) {}
        el.classList.add("has-result");
        if (isError) el.classList.add("has-error");
        else { el.classList.remove("has-error"); if (isWarning) el.classList.add("has-warning"); }
        const nameForClick = toolName || ((el.querySelector(".tool-label") || {}).textContent) || "";
        el.onclick = () => openAdminToolResult(nameForClick, msg.content, args);
        ensureExecRunningTimer();
        return true;
    }

    // Capture conn locally so a stale site's late events never disconnect the
    // newer chatConn created after a site switch.
    // Proxy chat: browser WS → hands slug_chat tunnel → local chat WS only.
    // Hands online is required; do not degrade to HTTP SSE slug_proxy.
    const isProxySite = currentSite
        && ((currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands");
const conn = createConnection({
        url: API + "/sites/" + slug + "/chat",
        threadId: getChatThreadId(),
        reconnectDelay: 2000,
        wsOnly: !!isProxySite,
        onOpen(transport) {
            const processPanel = ensureChatProcessPanel();
            if (processPanel) processPanel.onTransportOpen(transport);
            tOpenAt = chatPerf.now();
            openTransport = transport || null;
            chatPerf.mark("connectChat:open", {
                slug,
                transport: openTransport,
                // ms = connect→open (WS handshake / SSE start). ≥16ms logs without flag.
                ms: +(tOpenAt - tConnect0).toFixed(1),
                sinceConnectMs: +(tOpenAt - tConnect0).toFixed(1),
            });
        },
        onEvent(event) {
            if (!currentSite || currentSite.slug !== slug) {
                if (chatConn === conn) {
                    chatConn.disconnect();
                    chatConn = null;
                } else {
                    try { conn.disconnect(); } catch (_) {}
                }
                return;
            }

            if (event.type === "process_result") {
                const panel = ensureChatProcessPanel();
                const isProxy = currentSite.kind === "proxy" || currentSite.kind === "remote_hands";
                if (panel) panel.onProcessResult(isProxy ? Object.assign({}, event, { slug: slug }) : event);
                return;
            }
            if (event.type === "process_log" || event.type === "process_log_error") {
                const panel = ensureChatProcessPanel();
                const isProxy = currentSite.kind === "proxy" || currentSite.kind === "remote_hands";
                if (panel) panel.onLogEvent(event.type === "process_log" && isProxy ? Object.assign({}, event, { slug: slug }) : event);
                return;
            }

            if (event.type === "process_update") {
                // Proxy chat frames retain the worker's local slug; the connection
                // itself is already bound to this selected proxy site.
                const isProxy = currentSite.kind === "proxy" || currentSite.kind === "remote_hands";
                setProcessSnapshot(isProxy ? slug : event.slug, event.processes);
                return;
            }

            // A new scheduled turn may revive a tab that was previously closed.
            if (event.type === "connected" && event.thread_visible === true) {
                Promise.resolve(refreshChatThreads()).catch(() => {});
            }

            // Expiry compaction is server-side; the browser only renders the finished event.

            // Shared site bus delivers all fork threads. Drop other-thread frames BEFORE
            // seq watermark (other threads must not advance this tab's seenEventSeq).
            // (chunk/thinking/tool_call historically omitted thread_id — server now stamps it.)
            // Exceptions: done still updates green dots; ui_* is site-level.
            function isOtherThreadEvent(ev) {
                return !!(ev && ev.thread_id && ev.thread_id !== getChatThreadId());
            }
            if (event.type === "done" && isOtherThreadEvent(event)) {
                const otherFinal = (typeof isChatTurnFinalDone === "function")
                    ? isChatTurnFinalDone(event)
                    : (event.final !== false && event.continue !== true);
                if (otherFinal && event.thread_id) {
                    setChatThreadRunning(event.thread_id, false, {
                        finishEvent: true,
                        promptCacheTtl: event.prompt_cache_ttl,
                    });
                    renderChatThreadTabs();
                }
                return;
            }
            if (event.type !== "done"
                && event.type !== "ui_patch"
                && event.type !== "ui_broken"
                && event.type !== "ui_event_error"
                && event.type !== "ui_sync"
                && event.type !== "ws_open"
                && event.type !== "slug_chat_status"
                && event.type !== "slug_chat_status_snapshot"
                && isOtherThreadEvent(event)) {
                if (event.type === "connected" && event.thread_id) {
                    setChatThreadRunning(event.thread_id, true);
                    renderChatThreadTabs();
                }
                return;
            }

            // Seq is session-scoped. Bind watermark to session_id first, then drop
            // only duplicates within that session. Do NOT use history.last_seq to
            // advance the watermark (replay still needs those buffered events).
            if (event.session_id) {
                noteEventSession(event.session_id);
            }
            if (event.type !== "history" && event.type !== "history_begin" && event.type !== "history_end"
                && event.type !== "history_messages" && event.type !== "message" && typeof event.seq === "number") {
                if (event.seq <= seenEventSeq) {
                    if (event.type === "done") {
                    }
                    return;
                }
                seenEventSeq = event.seq;
            }
            if (event.type === "history_begin") {
                // Shared site bus may deliver other threads; only paint active tab.
                tHistBeginAt = chatPerf.now();
                histMsgCount = 0;
                chatPerf.mark("connectChat:history_begin", {
                    slug,
                    transport: openTransport,
                    // ms = open→begin (server prep + first history packet). ≥16ms logs without flag.
                    ms: tOpenAt ? +(tHistBeginAt - tOpenAt).toFixed(1) : +(tHistBeginAt - tConnect0).toFixed(1),
                    sinceConnectMs: +(tHistBeginAt - tConnect0).toFixed(1),
                    sinceOpenMs: tOpenAt ? +(tHistBeginAt - tOpenAt).toFixed(1) : null,
                    active: !!event.active,
                });
                if (event.session_id) {
                    noteEventSession(event.session_id);
                    chatSessionId = event.session_id;
                } else if (!event.active) {
                    seenSessionId = null;
                    seenEventSeq = 0;
                }
                chatMessages = [];
                lastMessageId = 0;
                // Map-only: keep current DOM until history_end. There rebindFromDom +
                // renderChat/commitDesired key-diffs (drop compact orphans, reuse ids).
                if (chatList) chatList.clear();
                streamingEl = null;
                reasoningEl = null;
                loadingHistory = true;
                // chatMessages was just cleared; refresh the badge (history_end
                // re-renders with the loaded rows and refreshes it again).
                if (typeof updateChatItemCount === "function") updateChatItemCount();
                if (event.usage) updateChatUsage(event.usage);
                setPendingText(
                    slug,
                    Object.prototype.hasOwnProperty.call(event, "pending") ? event.pending : null
                );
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
                // active reflects THIS thread only. Never map idle history onto site-level
                // green — another fork may still be running (main→idle-fork switch).
                if (event.active) {
                    chatLoading = true;
                    chatThinking = true;
                    replaying = true;
                    setChatThreadRunning(getChatThreadId(), true);
                } else {
                    chatLoading = false;
                    chatThinking = false;
                    chatStopping = false;
                    isChatSender = false;
                    replaying = false;
                    replaySkipStream = false;
                    setChatThreadRunning(getChatThreadId(), false);
                    clearTimeout(chunkTimer);
                }
                renderChatThreadTabs();
                updateSendButton();
            } else if (event.type === "history_messages") {
                // Batched history rows (connect stream). Append only; paint at history_end.
                // Ignore batches for other fork tabs if thread_id is present.
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                if (!loadingHistory) return;
                const list = Array.isArray(event.messages) ? event.messages : [];
                for (let i = 0; i < list.length; i++) {
                    const msg = messageFromEvent(list[i]);
                    if (!msg) continue;
                    if (typeof msg.id === "number" && msg.id > lastMessageId) lastMessageId = msg.id;
                    chatMessages.push(msg);
                    histMsgCount += 1;
                }
            } else if (event.type === "message") {
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                const msg = messageFromEvent(event);
                if (msg && !loadingHistory && msg.role === "tool" && event.name === "fork") {
                    Promise.resolve(refreshChatThreads()).catch(() => {});
                }
                if (msg) {
                    if (loadingHistory) {
                        // Ordered unique rows from DB — append only; paint at history_end.
                        // Keep single type=message for live/legacy; batches use history_messages.
                        if (typeof msg.id === "number" && msg.id > lastMessageId) lastMessageId = msg.id;
                        chatMessages.push(msg);
                        histMsgCount += 1;
                    } else {
                        if (msg.role === "user" || msg.role === "assistant") recordRecentSiteActivity(slug, msg.created_at);
                        upsertChatMessage(msg);
                        if (msg.role === "user" && typeof msg.content === "string" && getPendingText(slug) === msg.content) {
                            setPendingText(slug, null);
                        }
                        if (msg.role === "tool" && event.name === "manage_cron") {
                            if (document.getElementById("cron-panel").classList.contains("hidden")) toggleCron();
                            else loadCronJobs();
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
                        } else if (msg.role === "user") {
                            // Immediate send already painted an optimistic bubble (then retargeted
                            // to id:…). Pending drain has no bubble yet — must paint.
                            if (chatList) {
                                const uk = chatList.msgKey(msg);
                                const el = uk && chatList.get(uk);
                                light = !!(el && el.isConnected);
                            } else {
                                light = false;
                            }
                        } else if (msg.role === "assistant") {
                            // Stream already painted content/reasoning; durable row often only adds id/tool_calls.
                            light = true;
                            if (msg.reasoning && msg.reasoning.trim()) {
                                const rk = chatList && chatList.partKey(chatList.msgKey(msg), "reasoning");
                                const details = rk && chatList.get(rk);
                                if (!details || !details.isConnected) light = false;
                            }
                            if (Array.isArray(msg.tool_calls)) {
                                for (let ti = 0; ti < msg.tool_calls.length; ti++) {
                                    const tc = msg.tool_calls[ti];
                                    if (!tc || !tc.id) continue;
                                    const hasCell = document.querySelector(
                                        `.chat-tool-call[data-tool-call-id="${CSS.escape(String(tc.id))}"]`
                                    );
                                    if (!hasCell && !appendLiveToolCallCell(tc)) light = false;
                                }
                            }
                            // No live stream (e.g. max-iterations warning after tools): zero-reconcile
                            // append — do not full renderChat/commitDesired (O(n) key-diff).
                            // Always call append when !streamingEl + content (create or patch prose).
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
                            renderChat();
                            chatAutoScroll(document.getElementById("chat-messages"));
                        } else {
                            updateThinkingIndicator();
                            chatAutoScroll(document.getElementById("chat-messages"));
                        }
                    }
                }
            } else if (event.type === "history_end") {
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                loadingHistory = false;
                if (typeof event.last_id === "number") lastMessageId = Math.max(lastMessageId, event.last_id);
                if (event.active) {
                    replaying = true;
                    replaySkipStream = historyEndsWithCompletedAssistantTurn(chatMessages);
                }
                updateSendButton();
                const tEnd = chatPerf.now();
                chatPerf.mark("connectChat:history_end", {
                    slug,
                    transport: openTransport,
                    msgs: chatMessages.length,
                    histMsgs: histMsgCount || chatMessages.length,
                    active: !!event.active,
                    // ms = history_begin→end (network stream + client append of messages).
                    ms: tHistBeginAt ? +(tEnd - tHistBeginAt).toFixed(1) : +(tEnd - tConnect0).toFixed(1),
                    sinceConnectMs: +(tEnd - tConnect0).toFixed(1),
                    sinceOpenMs: tOpenAt ? +(tEnd - tOpenAt).toFixed(1) : null,
                    streamMs: tHistBeginAt ? +(tEnd - tHistBeginAt).toFixed(1) : null,
                });
                chatPerf.mark("history_end:beforeRender", {
                    slug,
                    msgs: chatMessages.length,
                    kids: chatPerf.chatChildCount(),
                    active: !!event.active,
                });
                const tHist = chatPerf.now();
                // history_begin cleared the key map only. Rebind existing keyed DOM so
                // renderChat/commitDesired can key-diff: keep matching rows (reconnect
                // webview reuse), drop orphans (mid-loop compact old messages).
                // Do NOT wipe container here — that would remount every card.
                if (chatList && typeof chatList.rebindFromDom === "function") {
                    chatList.rebindFromDom();
                }
                stripTrailingMaxIterationsWarnLocal(chatMessages);
                streamingEl = null;
                reasoningEl = null;
                renderChat();
                const tPaint = chatPerf.now();
                chatPerf.mark("history_end:afterRender", {
                    slug,
                    ms: +(tPaint - tHist).toFixed(1),
                    msgs: chatMessages.length,
                    kids: chatPerf.chatChildCount(),
                });
                // Full path: connect → open → stream → first paint (what user feels when switching sites).
                chatPerf.mark("connectChat:firstPaint", {
                    slug,
                    transport: openTransport,
                    msgs: chatMessages.length,
                    kids: chatPerf.chatChildCount(),
                    // ms = connect→first paint (primary UX metric).
                    ms: +(tPaint - tConnect0).toFixed(1),
                    sinceConnectMs: +(tPaint - tConnect0).toFixed(1),
                    sinceOpenMs: tOpenAt ? +(tPaint - tOpenAt).toFixed(1) : null,
                    openMs: tOpenAt ? +(tOpenAt - tConnect0).toFixed(1) : null,
                    streamMs: tHistBeginAt ? +(tEnd - tHistBeginAt).toFixed(1) : null,
                    renderMs: +(tPaint - tHist).toFixed(1),
                    waitOpenToBeginMs: (tOpenAt && tHistBeginAt) ? +(tHistBeginAt - tOpenAt).toFixed(1) : null,
                });
                chatAutoScroll(document.getElementById("chat-messages"), { force: true });
            } else if (event.type === "history") {
                // Legacy single-packet history (proxy / older servers).
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                if (event.session_id) {
                    noteEventSession(event.session_id);
                    chatSessionId = event.session_id;
                } else if (!event.active) {
                    seenSessionId = null;
                    seenEventSeq = 0;
                }
                chatMessages = Array.isArray(event.messages) ? event.messages : [];
                lastMessageId = 0;
                // Map-only + rebind: commitDesired key-diffs against existing keyed DOM
                // (same as history_end). Avoid full wipe so matching webviews survive.
                if (chatList) {
                    chatList.clear();
                    if (typeof chatList.rebindFromDom === "function") chatList.rebindFromDom();
                }
                stripTrailingMaxIterationsWarnLocal(chatMessages);
                streamingEl = null;
                reasoningEl = null;
                for (const m of chatMessages) {
                    if (typeof m.id === "number" && m.id > lastMessageId) lastMessageId = m.id;
                }
                if (event.usage) updateChatUsage(event.usage);
                setPendingText(
                    slug,
                    Object.prototype.hasOwnProperty.call(event, "pending") ? event.pending : null
                );
                // Always reset timers on full history packet; active turn re-seeds during paint.
                clearExecToolRunning();
                if (event.active) {
                    chatLoading = true;
                    chatThinking = true;
                    replaying = true;
                    setChatThreadRunning(getChatThreadId(), true);
                    replaySkipStream = historyEndsWithCompletedAssistantTurn(chatMessages);
                } else {
                    chatLoading = false;
                    chatThinking = false;
                    chatStopping = false;
                    isChatSender = false;
                    replaying = false;
                    replaySkipStream = false;
                    setChatThreadRunning(getChatThreadId(), false);
                    clearTimeout(chunkTimer);
                }
                renderChatThreadTabs();
                updateSendButton();
                const tHist = chatPerf.now();
                renderChat();
                const tPaint = chatPerf.now();
                chatPerf.mark("connectChat:firstPaint", {
                    slug,
                    transport: openTransport,
                    legacy: true,
                    msgs: chatMessages.length,
                    kids: chatPerf.chatChildCount(),
                    ms: +(tPaint - tConnect0).toFixed(1),
                    openMs: tOpenAt ? +(tOpenAt - tConnect0).toFixed(1) : null,
                    renderMs: +(tPaint - tHist).toFixed(1),
                    sinceOpenMs: tOpenAt ? +(tPaint - tOpenAt).toFixed(1) : null,
                });
                chatAutoScroll(document.getElementById("chat-messages"), { force: true });
            } else if (event.type === "pending_update") {
                // Ignore other threads on shared site bus.
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                setPendingText(slug, event.pending);
            } else if (event.type === "todo_update") {
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                setTodoItems(slug, event.items || []);
            } else if (event.type === "replay_end") {
                replaying = false;
                replaySkipStream = false;
                // After reconnect into an active turn, this tab must run client tools.
                if (chatLoading) isChatSender = true;
            } else if (event.type === "connected") {
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                if (event.session_id) chatSessionId = event.session_id;
                noteEventSession(event.session_id);
                // setChatThreadRunning → syncSlugRunningFromThreads (site green).
                setChatThreadRunning(getChatThreadId(), true);
                renderChatThreadTabs();
                // Live session owner for pending_tool (reload_ui / exec_js).
                isChatSender = true;
                if (!chatLoading) {
                    chatLoading = true;
                    chatThinking = true;
                    updateSendButton();
                    renderChat();
                }
            } else if (event.type === "user_message") {
                // Legacy alias: treat as durable user message without id.
                // Other-thread frames already dropped by isOtherThreadEvent.
                upsertChatMessage({ role: "user", content: event.content });
                if (typeof event.content === "string" && getPendingText(slug) === event.content) {
                    setPendingText(slug, null);
                }
                renderChat();
                // Respect the user's current scroll position; live messages must
                // not pull a reader away from an older part of the conversation.
            } else if (event.type === "notification") {
                upsertChatMessage({ role: "notification", content: event.content, id: event.id });
                renderChat();
            } else if (event.type === "done") {
                if (event.thread_id && event.thread_id !== getChatThreadId()) {
                    // Still refresh per-thread dots for other tabs (green → yellow unread).
                    const otherFinal = (typeof isChatTurnFinalDone === "function")
                        ? isChatTurnFinalDone(event)
                        : (event.final !== false && event.continue !== true);
                    if (otherFinal && event.thread_id) {
                        setChatThreadRunning(event.thread_id, false, {
                            finishEvent: true,
                            promptCacheTtl: event.prompt_cache_ttl,
                        });
                        renderChatThreadTabs();
                    }
                    return;
                }
                if (chatRetryCountdown.timer) { chatRetryCountdown.cancel(); }
                // Prefer packetized messages already applied; only replace if legacy payload present.
                const hasFullMessages = Array.isArray(event.messages);
                if (hasFullMessages) {
                    const liveTools = chatMessages.filter(m => m && m.role === "tool" && m.tool_call_id);
                    const liveToolCalls = [];
                    chatMessages.forEach(message => {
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
                    chatMessages = nextMessages;
                    stripTrailingMaxIterationsWarnLocal(chatMessages);
                }
                if (typeof event.last_id === "number") lastMessageId = Math.max(lastMessageId, event.last_id);
                // Mid-loop compact: final=false / continue=true — keep stop UI.
                const isFinalDone = (typeof isChatTurnFinalDone === "function")
                    ? isChatTurnFinalDone(event)
                    : (event.final !== false && event.continue !== true);
                if (Object.prototype.hasOwnProperty.call(event, "pending")) {
                    setPendingText(slug, event.pending);
                } else if (isFinalDone) {
                    // Final done without pending ⇒ server has no leftover blob.
                    setPendingText(slug, null);
                }
                if (isFinalDone) {
                    chatLoading = false;
                    chatThinking = false;
                    chatStopping = false;
                    chatThinkParser.reset();
                    clearTimeout(chunkTimer);
                    isChatSender = false;
                    streamingEl = null;
                    reasoningEl = null;
                    replaying = false;
                    replaySkipStream = false;
                    // Thread idle only; site green stays if another fork is still running.
                    setChatThreadRunning(getChatThreadId(), false, {
                        finishEvent: true,
                        promptCacheTtl: event.prompt_cache_ttl,
                    });
                    renderChatThreadTabs();
                    // Stop hanging elapsed badges when turn ends without a tool result.
                    clearExecToolRunning({ stripBadges: !hasFullMessages });
                } else {
                    chatLoading = true;
                    chatThinking = true;
                    streamingEl = null;
                    reasoningEl = null;
                    setChatThreadRunning(getChatThreadId(), true);
                }
                updateSendButton();
                // Stream already painted the turn; full rebuild only when server replaces history.
                // Missing durable assistant bubble (max-iterations warn) → zero-reconcile append.
                if (hasFullMessages) {
                    renderChat();
                } else {
                    let needPaint = false;
                    let didAppend = false;
                    if (isFinalDone) {
                        const last = chatMessages[chatMessages.length - 1];
                        if (last && last.role === "assistant" && last.content) {
                            // appendDurableAssistantBubble creates or patches prose; false → full paint.
                            if (appendDurableAssistantBubble(last)) didAppend = true;
                            else needPaint = true;
                        }
                    }
                    if (needPaint) {
                        renderChat();
                    } else if (isFinalDone) {
                        // Collapse auto-opened reasoning from the live stream (P4 keeps DOM).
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
                if (event.compact) {
                    const el = document.getElementById("chat-usage");
                    if (el) el.textContent = "";
                } else if (event.usage) {
                    updateChatUsage(event.usage);
                }
                if (isFinalDone) {
                    loadFiles();
                    if (!event.compact && currentSite && currentSite.slug === slug) {
                        loadSiteAgentStats(slug);
                    }
                    // Manual compact is busy like a turn; mid-compact text is server pending.
                    // Compact ends without mid-loop drain — initiator tab flushes once.
                    // Stop leftover still waits for the next idle user send.
                    if (event.compact && !event.stopped && quickReplyAfterCompact
                        && currentSite && currentSite.slug === slug) {
                        flushQuickReplyAfterCompact(slug);
                    } else if (event.compact && event.stopped) {
                        quickReplyAfterCompact = null;
                        quickReplyCompactRequested = false;
                        quickReplyCompactFollowupStarted = false;
                        chatCompactFlushPending = false;
                    } else if (event.compact && !event.stopped && chatCompactFlushPending
                        && currentSite && currentSite.slug === slug
                        && typeof sendChatImmediate === "function") {
                        chatCompactFlushPending = false;
                        const pend = (typeof event.pending === "string" && event.pending)
                            ? event.pending
                            : getPendingText(slug);
                        if (pend) {
                            setPendingText(slug, null);
                            Promise.resolve(sendChatImmediate(pend, { slug })).then(function (started) {
                                // false: early bail / site switch (enqueue path re-sets mirror).
                                if (!started && !chatLoading && !getPendingText(slug)) {
                                    setPendingText(slug, pend);
                                }
                            }).catch(function (err) {
                                console.warn("auto-send pending after compact failed", err);
                                if (!chatLoading && !getPendingText(slug)) setPendingText(slug, pend);
                            });
                        }
                    } else if (chatCompactFlushPending) {
                        // Stop / non-compact final done: drop flag; keep server leftover.
                        chatCompactFlushPending = false;
                    }
                }
            } else if (event.type === "usage") {
                updateChatUsage(event.usage);
                if (typeof updateChatItemCount === "function") updateChatItemCount();
            } else if (event.type === "chunk") {
                if (replaying && replaySkipStream) return;
                if (chatRetryCountdown.timer) { chatRetryCountdown.cancel(); }
                if (chatLoading !== "streaming") {
                    chatLoading = "streaming";
                    chatThinking = true;
                    updateThinkingIndicator();
                }
                chatThinkParser.processChunk(event.content, appendContentChunk, appendThinkChunk);
                const msgs = document.getElementById("chat-messages");
                chatAutoScroll(msgs);
            } else if (event.type === "assistant_end") {
                if (replaying) replaySkipStream = true;
                streamingEl = null;
                // Keep reasoningEl so later thinking_content can patch without full rebuild.
                // The assistant text stream is over; drop the "streaming" flag so the
                // footer label switches to Running tools / Thinking during tool exec.
                if (chatLoading === "streaming") chatLoading = true;
                chatThinking = true;
                clearTimeout(chunkTimer);
                updateThinkingIndicator();
            } else if (event.type === "thinking") {
                // Next model iteration (not yet in history) — apply following stream.
                if (replaying) replaySkipStream = false;
                // Next iteration begins: clear "streaming" so the footer label
                // reflects the actual phase (Running tools / Thinking) instead
                // of sticking on "Streaming" through the tool-execution gap.
                chatLoading = true;
                chatThinking = true;
                clearTimeout(chunkTimer);
                updateSendButton();
                // Footer label only — do not full-rebuild (preserves webview/list mounts).
                updateThinkingIndicator();
            } else if (event.type === "retrying") {
                chatLoading = true;
                chatThinking = true;
                clearTimeout(chunkTimer);
                updateSendButton();
                const container = document.getElementById("chat-messages");
                let el = (chatList && chatList.getLoading()) || container.querySelector(".chat-loading");
                if (!el) { el = document.createElement("div"); el.className = "chat-msg chat-loading"; container.appendChild(el); }
                if (chatList) chatList.register(chatList.partKey(null, "loading"), el);
                chatRetryCountdown.start(el, event.attempt, event.max_retries, event.retry_at, event.reason, event.retry_at_ms);
                chatAutoScroll(container);
            } else if (event.type === "provider_failover") {
                const container = document.getElementById("chat-messages");
                let el = (chatList && chatList.getLoading()) || container.querySelector(".chat-loading");
                if (!el) { el = document.createElement("div"); el.className = "chat-msg chat-loading"; container.appendChild(el); }
                if (chatList) chatList.register(chatList.partKey(null, "loading"), el);
                el.textContent = (event.failed || "provider") + " failed, trying next...";
                chatAutoScroll(container);
            } else if (event.type === "providers_snapshot") {
                // Ephemeral: rebuild chat provider select from the server that
                // actually runs the turn. On remote-hands bind this SSE is
                // proxied to the client, so the list stays consistent.
                applyChatProvidersSnapshot(event);
            } else if (event.type === "thinking_content") {
                // Do not full-renderChat per token — that remounts widgets even with live-DOM stash.
                if (replaying && replaySkipStream) return;
                if (chatThinking) { chatThinking = false; updateThinkingIndicator(); }
                appendThinkChunk(event.content || "");
            } else if (event.type === "tool_call") {
                // Live-only progress indicator. Durable assistant+tool_calls already arrived as type=message.
                // Keep reasoningEl so later thinking_content can re-find / patch without full rebuild.
                streamingEl = null;
                chatThinking = true;
                if (event.id && chatMessages.some(m => m.tool_calls && m.tool_calls.some(t => t.id === event.id))) {
                    const existingAssistant = chatMessages.find(m => m.role === "assistant" && Array.isArray(m.tool_calls)
                        && m.tool_calls.some(t => t && t.id === event.id));
                    const existingToolCall = existingAssistant && existingAssistant.tool_calls.find(t => t && t.id === event.id);
                    if (existingToolCall && !appendLiveToolCallCell(existingToolCall)) renderChat();
                    return;
                }
                const last = chatMessages[chatMessages.length - 1];
                const tc = {id: event.id, function: {name: event.name, arguments: event.arguments}};
                if (last && last.role === "assistant" && !last.tool_calls) {
                    last.tool_calls = [tc];
                } else if (last && last.role === "assistant" && last.tool_calls) {
                    last.tool_calls.push(tc);
                } else {
                    // If durable assistant message already has this tool, skip ghost row.
                    chatMessages.push({role: "assistant", tool_calls: [tc]});
                }
                // Prefer appending one tool cell over full chat rebuild (keeps webview/list mounts).
                if (!appendLiveToolCallCell(tc)) renderChat();
                else {
                    updateThinkingIndicator();
                    chatAutoScroll(document.getElementById("chat-messages"));
                }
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
                    const el = document.querySelector(`.chat-tool-call[data-tool-call-id="${CSS.escape(String(id))}"]`);
                    if (el) {
                        const tc = chatMessages.flatMap(m => Array.isArray(m.tool_calls) ? m.tool_calls : [])
                            .find(t => t && String(t.id) === String(id));
                        if (tc) {
                            tc._runningMeta = execToolStartedAt[id];
                            el.innerHTML = formatToolCall(tc, null, null);
                        }
                    }
                    ensureExecRunningTimer();
                }
            } else if (event.type === "tool_result") {
                // Legacy / rare path; prefer type=message role=tool.
                const toolMsg = {
                    role: "tool",
                    id: event.id,
                    tool_call_id: event.tool_call_id,
                    content: event.content,
                    duration_ms: event.duration_ms,
                };
                upsertChatMessage(toolMsg);
                chatThinking = true;
                if (event.name === "manage_cron") {
                    if (document.getElementById("cron-panel").classList.contains("hidden")) toggleCron();
                    else loadCronJobs();
                }
                if (!patchLiveToolResultCell(toolMsg, event)) renderChat();
                else {
                    updateThinkingIndicator();
                    chatAutoScroll(document.getElementById("chat-messages"));
                }
            } else if (event.type === "assistant") {
                // Stream already painted; durable id assign needs no rebuild.
                upsertChatMessage({ role: "assistant", content: event.content, id: event.id });
                updateThinkingIndicator();
            } else if (event.type === "pending_tool") {
                // Only the live owner of the session should run client tools.
                // Replayed pending_tool after reconnect would re-exec without a result channel.
                if (event.thread_id && event.thread_id !== getChatThreadId()) return;
                if (replaying || !isChatSender) return;
                (async () => {
                    if (typeof event.session_id === "string" && event.session_id) {
                        chatSessionId = event.session_id;
                    }
                    const sid = (typeof event.session_id === "string" && event.session_id)
                        || (typeof chatSessionId === "string" && chatSessionId)
                        || null;
                    const toolCallId = event.tool_call_id || event.id;
                    if (!sid || !toolCallId) {
                        console.warn("pending_tool missing session_id or tool_call_id", event, "chatSessionId=", chatSessionId);
                        // Still try to surface a local error bubble; server will time out without POST.
                        return;
                    }
                    const liveToolCall = {
                        id: toolCallId,
                        name: event.name,
                        function: {name: event.name, arguments: event.arguments || "{}"},
                    };
                    let toolCallOwner = null;
                    for (let i = chatMessages.length - 1; i >= 0; i--) {
                        const candidate = chatMessages[i];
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
                        chatMessages.push({role: "assistant", content: "", tool_calls: [liveToolCall]});
                    }
                    appendLiveToolCallCell(liveToolCall);
                    const result = await executeClientTool(event.name, event.arguments);
                    const toolMsg = {role: "tool", tool_call_id: toolCallId, content: result};
                    const existingTool = chatMessages.findIndex(m => m.role === "tool" && m.tool_call_id === toolCallId);
                    if (existingTool >= 0) chatMessages[existingTool] = Object.assign({}, chatMessages[existingTool], toolMsg);
                    else chatMessages.push(toolMsg);
                    if (!patchLiveToolResultCell(toolMsg, {name: event.name})) renderChat();
                    else chatAutoScroll(document.getElementById("chat-messages"));
                    try {
                        const r = await fetch(API + "/sites/" + slug + "/chat/tool_result", {
                            method: "POST",
                            headers: {"Content-Type": "application/json"},
                            body: JSON.stringify({session_id: sid, tool_call_id: toolCallId, content: result}),
                        });
                        if (!r.ok) console.warn("tool_result post failed", r.status, await r.text().catch(() => ""));
                    } catch (e) {
                        console.warn("tool_result post error", e);
                    }
                })();
            } else if (event.type === "ui_patch") {
                if (!event.card_id || typeof applyUiPatch !== "function") return;
                // Mount onmount may publish before the card HTML is registered — cache set always.
                if (event.set && typeof rememberUiPatchSet === "function") {
                    rememberUiPatchSet(event.card_id, event.set);
                }
                const el = chatCardRegistry && chatCardRegistry.get(event.card_id);
                if (el) applyUiPatch(el, event, { bus: chatUiEventBus });
                // Action shorthand client side-effects (open_url, copy, send_chat, …)
                if (event.client_actions && typeof runClientActions === "function") {
                    runClientActions(event.client_actions, {
                        registry: chatCardRegistry,
                        toast: typeof showToast === "function" ? showToast : null,
                        sendChat: function (text) {
                            if (typeof sendChatImmediate === "function") {
                                sendChatImmediate(text, {});
                            }
                        },
                        reloadUi: function () {
                            if (typeof reloadPreview === "function") reloadPreview();
                            else if (typeof reload_ui === "function") { /* no-op in browser */ }
                        },
                        reloadChat: function () {
                            if (typeof loadChatHistory === "function") loadChatHistory();
                        },
                    });
                }
            } else if (event.type === "ui_broken") {
                if (!event.card_id) return;
                const el = chatCardRegistry && chatCardRegistry.get(event.card_id);
                if (el && chatCardRegistry && typeof chatCardRegistry.markBroken === "function") {
                    chatCardRegistry.markBroken(el, event.error);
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
                    if (chatUiEventBus && typeof chatUiEventBus.dropCard === "function") {
                        chatUiEventBus.dropCard(event.card_id);
                    }
                }
            } else if (event.type === "error") {
                const errorText = event.error || event.content || event.message || "Chat request failed";
                chatMessages.push({role: "assistant", content: "[Error] " + tr(String(errorText))});
                chatLoading = false;
                chatThinking = false;
                clearTimeout(chunkTimer);
                isChatSender = false;
                clearExecToolRunning();
                updateSendButton();
                renderChat();
            }
        },
        // Stream/tunnel dropped mid-history without history_end: paint buffered rows.
        onStreamEnd() {
            if (chatConn === conn && currentSite && currentSite.slug === slug) {
                const processPanel = ensureChatProcessPanel();
                if (processPanel) processPanel.onTransportClose();
            }
            if (!loadingHistory) return;
            if (!currentSite || currentSite.slug !== slug) return;
            loadingHistory = false;
            replaying = false;
            replaySkipStream = false;
            updateSendButton();
            // Same as history_end: rebind keyed DOM so commitDesired can prune orphans
            // after a map-only clear (tunnel drop mid history_begin..history_end).
            if (chatList && typeof chatList.rebindFromDom === "function") {
                chatList.rebindFromDom();
            }
            streamingEl = null;
            reasoningEl = null;
            renderChat();
            chatAutoScroll(document.getElementById("chat-messages"), { force: true });
        },
    });
    chatConn = conn;
    if (chatUiEventBus) {
        chatUiEventBus.setSend(function (payload) {
            const eventCardId = payload && payload.card_id;
            const eventUrl = eventCardId
                ? API + "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(eventCardId) + "/event"
                : "";
            return sendWidgetEventBatch(eventUrl, payload, function (data) {
                // The channel broadcast is the single owner of client_actions;
                // apply the HTTP response only as an immediate state update.
                if (data && data.ok && data.patch) {
                    const el = chatCardRegistry && chatCardRegistry.get(eventCardId);
                    if (el) applyUiPatch(el, data.patch, { bus: chatUiEventBus });
                } else if (data && data.ok === false) {
                    if (chatUiEventBus && typeof chatUiEventBus.dropCard === "function") {
                        chatUiEventBus.dropCard(eventCardId);
                    }
                    console.warn("[ui_event_error]", eventCardId, data.error || "ui_event failed");
                }
            }, function (err) {
                if (chatUiEventBus && typeof chatUiEventBus.dropCard === "function") {
                    chatUiEventBus.dropCard(eventCardId);
                }
                console.warn("[ui_event_transport_error]", eventCardId, err);
            });
        });
        chatUiEventBus.setRegistry(chatCardRegistry);
    }
    chatConn.start();
}

// ---- Pending user blob (UI mirror only) ----
// Server holds one string per slug/thread; further busy sends append with "\n\n".
// Do not auto-start from leftover on reconnect/site switch/Stop (server merges on
// next idle send). Exception: after manual compact done, flush mid-compact queue.

function getPendingText(slug) {
    const key = slug || (currentSite && currentSite.slug);
    if (!key) return null;
    const t = pendingBySlug[key];
    return (typeof t === "string" && t) ? t : null;
}

function setPendingText(slug, text) {
    const key = slug || (currentSite && currentSite.slug);
    if (!key) return;
    if (typeof text === "string" && text) pendingBySlug[key] = text;
    else pendingBySlug[key] = null;
    if (currentSite && currentSite.slug === key) renderPendingList();
}

function renderPendingList() {
    const el = document.getElementById("chat-pending-list");
    if (!el) return;
    const text = getPendingText();
    if (!text) {
        el.innerHTML = "";
        el.classList.remove("has-items");
        return;
    }
    el.classList.add("has-items");
    const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
    // One-line preview: newlines → " / ", then CSS ellipsis truncates overflow.
    const oneLine = text.replace(/\s*\n+\s*/g, " / ").replace(/\s+/g, " ").trim();
    el.innerHTML = `<div class="chat-pending-item" title="${esc(text + "\n\n" + tr("Click to withdraw and edit"))}">`
        + `<span class="pending-badge">${esc(tr("Queued"))}</span>`
        + `<span class="pending-text">${esc(oneLine)}</span>`
        + `<span class="pending-hint">${esc(tr("Withdraw"))}</span>`
        + `</div>`;
    const node = el.querySelector(".chat-pending-item");
    if (node) node.addEventListener("click", () => { withdrawPending(); });
}

// Append to the single pending blob (optimistic + server). Busy-path only.
async function enqueuePendingOnServer(text, slug) {
    const key = slug || (currentSite && currentSite.slug);
    const t = (text || "").trim();
    if (!key || !t) return null;
    const cur = getPendingText(key);
    setPendingText(key, cur ? (cur + "\n\n" + t) : t);
    try {
        const result = await api("POST", "/sites/" + key + "/chat", withChatThread({ message: t }));
        if (result && typeof result.pending === "string") setPendingText(key, result.pending);
        return result;
    } catch (e) {
        console.warn("enqueue pending failed", e);
        return null;
    }
}

async function withdrawPending() {
    if (!currentSite) return;
    const slug = currentSite.slug;
    let text = getPendingText(slug);
    try {
        const res = await api("POST", "/sites/" + slug + "/chat", withChatThread({ cancel_pending: true }));
        if (res && typeof res.text === "string" && res.text) text = res.text;
    } catch (e) {
        console.warn("cancel_pending failed", e);
    }
    setPendingText(slug, null);
    if (!text) return;
    const input = document.getElementById("chat-input");
    if (!input) return;
    const existing = input.value;
    // Pending ABOVE any existing draft.
    input.value = existing.trim()
        ? text.replace(/\s*$/, "") + "\n\n" + existing.replace(/^\s*/, "")
        : text;
    input.focus();
    const caret = text.length;
    try { input.setSelectionRange(caret, caret); } catch (_) {}
    saveInputDraft(slug);
}

// opts.slug — optional hard target; refuse if currentSite moved away.
// Pending image attachments for the next send (not persisted across refresh).
// Attachments are isolated per slug in memory so switching away and back restores
// the draft without leaking binary data into another slug.
// Each: { mime, data (raw base64), preview (data URL) }
let chatPendingImages = [];
let chatPendingDocs = [];
const chatAttachmentDrafts = new Map(); // slug -> { images, docs }
let chatAttachmentEpoch = 0; // invalidates async file reads after a slug switch
const CHAT_MAX_IMAGES = 4;
const CHAT_MAX_IMAGE_BYTES = 4.5 * 1024 * 1024;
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
// Reject huge sources before FileReader loads them into memory.
const CHAT_MAX_SOURCE_BYTES = 20 * 1024 * 1024;
// Upstream vision APIs (e.g. Responses) reject images smaller than 8×8.
const CHAT_MIN_IMAGE_DIM = 8;
// Frontend pre-compress policy: keep detail but cap longest edge and encoded payload.
const CHAT_COMPRESS_MAX_EDGE = 1600;
const CHAT_COMPRESS_QUALITY_START = 0.86;
const CHAT_COMPRESS_QUALITY_MIN = 0.5;

function base64BinaryLength(b64) {
    if (!b64) return 0;
    // Ignore whitespace; padding reduces decoded size by 1–2 bytes.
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
    // PNG (and GIF if forced through canvas) stay PNG to preserve alpha.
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
            // Canvas re-encode drops GIF animation; keep original when already valid.
            if ((srcMime || "").toLowerCase() === "image/gif") {
                if (!srcOk) {
                    reject(new Error("image too large (max ~4.5MB)"));
                    return;
                }
                resolve({ mime: "image/gif", data: srcB64, preview: dataUrl, width: srcW, height: srcH });
                return;
            }
            // Already small enough and within edge cap: keep original bytes.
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
            // Some browsers cannot encode WebP via canvas; fall back to JPEG.
            if ((!encoded || !encoded.startsWith("data:")) && mime === "image/webp") {
                mime = "image/jpeg";
                encoded = canvasToDataUrl(work, mime, quality);
            }
            let m = encoded.match(/^data:([^;]+);base64,(.+)$/);

            // First try lowering quality (for jpeg/webp), then progressive downscale.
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

function renderChatAttachmentPreviews() {
    const el = document.getElementById("chat-image-previews");
    if (!el) return;
    if (!chatPendingImages.length && !chatPendingDocs.length) {
        el.innerHTML = "";
        el.classList.add("hidden");
        return;
    }
    el.classList.remove("hidden");
    // Keep indices aligned with chatPendingImages/chatPendingDocs (do not filter).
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
                saveChatAttachmentDraft(currentSite && currentSite.slug);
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
                saveChatAttachmentDraft(currentSite && currentSite.slug);
                renderChatAttachmentPreviews();
            }
        });
    });
}

// Back-compat alias used by older call sites.
function renderChatImagePreviews() {
    renderChatAttachmentPreviews();
}

function saveChatAttachmentDraft(slug) {
    if (!slug) return;
    if (!chatPendingImages.length && !chatPendingDocs.length) {
        chatAttachmentDrafts.delete(slug);
        return;
    }
    chatAttachmentDrafts.set(slug, {
        images: chatPendingImages.slice(),
        docs: chatPendingDocs.slice(),
    });
}

function loadChatAttachmentDraft(slug) {
    const draft = slug ? chatAttachmentDrafts.get(slug) : null;
    chatPendingImages = draft && Array.isArray(draft.images) ? draft.images.slice() : [];
    chatPendingDocs = draft && Array.isArray(draft.docs) ? draft.docs.slice() : [];
    renderChatAttachmentPreviews();
}

function clearChatPendingImages() {
    chatPendingImages = [];
    saveChatAttachmentDraft(currentSite && currentSite.slug);
    renderChatAttachmentPreviews();
}

function clearChatPendingDocs() {
    chatPendingDocs = [];
    saveChatAttachmentDraft(currentSite && currentSite.slug);
    renderChatAttachmentPreviews();
}

function openChatImagePreview(sources, startIndex, alt) {
    // Keep caller indices; do not filter array holes (would desync startIndex).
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
            const list = dlg.__previewSources;
            let i = Number(dlg.__previewIndex) || 0;
            for (let n = 0; n < list.length; n++) {
                i = (i + dir + list.length) % list.length;
                if (list[i]) {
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
    const newSrc = list[idx];
    // Clear previous image immediately so stale content is never shown while loading.
    if (img.src !== newSrc) img.src = "";
    img.src = newSrc;
    img.alt = dlg.__previewAlt || "preview";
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
    const epoch = chatAttachmentEpoch;
    const files = Array.from(fileList || []).filter(f => f && f.type && f.type.startsWith("image/"));
    for (const f of files) {
        if (epoch !== chatAttachmentEpoch) return;
        if (chatPendingImages.length >= CHAT_MAX_IMAGES) {
            showToast("Max " + CHAT_MAX_IMAGES + " images per message", true);
            break;
        }
        try {
            const img = await fileToChatImage(f);
            if (epoch !== chatAttachmentEpoch) return;
            chatPendingImages.push(img);
        } catch (e) {
            if (epoch !== chatAttachmentEpoch) return;
            showToast(e.message || "Could not attach image", true);
        }
    }
    if (epoch === chatAttachmentEpoch) {
        saveChatAttachmentDraft(currentSite && currentSite.slug);
        renderChatAttachmentPreviews();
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
    const epoch = chatAttachmentEpoch;
    const files = Array.from(fileList || []).filter(f => !!docMimeFromFile(f));
    for (const f of files) {
        if (epoch !== chatAttachmentEpoch) return;
        if (chatPendingDocs.length >= CHAT_MAX_DOCS) {
            showToast("Max " + CHAT_MAX_DOCS + " documents per message", true);
            break;
        }
        try {
            const doc = await fileToChatDoc(f);
            if (epoch !== chatAttachmentEpoch) return;
            chatPendingDocs.push(doc);
        } catch (e) {
            if (epoch !== chatAttachmentEpoch) return;
            showToast(e.message || "Could not attach document", true);
        }
    }
    if (epoch === chatAttachmentEpoch) {
        saveChatAttachmentDraft(currentSite && currentSite.slug);
        renderChatAttachmentPreviews();
    }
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

/** One-line preview for rollback list / drafts (never "[object Object]"). */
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
        if (nImg > 0) {
            const tag = "[" + nImg + " image" + (nImg > 1 ? "s" : "") + "]";
            s = s ? (s + " " + tag) : tag;
        }
        if (nDoc > 0) {
            const tag = "[" + nDoc + " document" + (nDoc > 1 ? "s" : "") + "]";
            s = s ? (s + " " + tag) : tag;
        }
    } else if (content != null) {
        s = String(content);
    }
    s = s.replace(/\s+/g, " ").trim();
    if (s.length > maxLen) return s.slice(0, maxLen) + "…";
    return s || "(empty)";
}

/** Put user content into composer: text → textarea, images/docs → attach chips. */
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
                const resp = await fetch(chatFileRawUrl(p.path));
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
                    const resp = await fetch(chatFileRawUrl(p.path));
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


/* User messages are painted optimistically; upsertChatMessage merges the durable SSE echo. */

// Document support by provider channel. Returns "" (placeholder only),
// "pdf" (pdf direct, others placeholder) or "all" (pdf/docx/xlsx direct).
function chatProviderDocSupport() {
    const name = document.getElementById("chat-provider-select").value || "";
    const p = (Array.isArray(chatProviders) ? chatProviders : []).find(x => x.name === name);
    const type = (p && p.type) || "";
    if (type === "openai-responses") return "all";
    if (type === "anthropic" || type === "sap_ai_core" || type === "gemini") return "pdf";
    return "";
}

/** Toast a heads-up when documents cannot be read by the current channel. */
function warnDocChannelIfNeeded(docs) {
    if (!docs || !docs.length) return;
    const support = chatProviderDocSupport();
    if (support === "") {
        showToast("Current provider channel cannot read documents — the model only sees an attachment placeholder. Switch to a Responses/Anthropic/Gemini provider to analyze documents.", true);
    } else if (support === "pdf" && docs.some(d => (d.mime || "") !== "application/pdf")) {
        showToast("This provider reads PDF only — docx/xlsx attachments appear as placeholders.", true);
    }
}

// Keep optimistic-user cleanup available to the top-level send path. The chat
// initialization code also has a local helper, but sendChatImmediate may run
// outside that initialization closure.
function removeOptimisticUser(text) {
    for (let i = chatMessages.length - 1; i >= 0; i--) {
        const msg = chatMessages[i];
        if (msg && msg.role === "user" && msg.id == null && userContentsEqual(msg.content, text)) {
            chatMessages.splice(i, 1);
            return true;
        }
    }
    return false;
}

async function sendChatImmediate(text, opts) {
    const slug = (opts && opts.slug) || (currentSite && currentSite.slug);
    const images = (opts && opts.images) || [];
    const docs = (opts && opts.docs) || [];
    const requestProvider = opts && opts.provider ? opts.provider : undefined;
    const requestModel = opts && opts.model ? opts.model : undefined;
    const hasImages = images.length > 0;
    const hasDocs = docs.length > 0;
    if ((!text && !hasImages && !hasDocs) || !slug) return false;
    if (!currentSite || currentSite.slug !== slug) return false;
    if (text) pushInputHistory(text);
    if (chatLoading) {
        if (hasImages || hasDocs) {
            showToast("Attachments cannot be queued while busy; wait or stop first", true);
            return false;
        }
        await enqueuePendingOnServer(text, slug);
        return false;
    }

    if (!Array.isArray(chatMessages)) chatMessages = [];
    if (stripTrailingMaxIterationsWarnLocal(chatMessages)) {
        renderChat();
    }
    // Paint the user's message immediately. The durable SSE echo is merged by
    // upsertChatMessage, which retargets this temporary row to the server id.
    const optimisticUser = {
        role: "user",
        content: buildOptimisticUserContent(text || "", images, docs),
    };
    chatMessages.push(optimisticUser);
    renderChat();
    chatLoading = true;
    chatThinking = true;
    chatStopping = false;
    isChatSender = true;
    updateSendButton();
    updateThinkingIndicator();
    chatAutoScroll(document.getElementById("chat-messages"), { force: true });

    const siteName = currentSite.name;
    try {
        const provider = requestProvider || document.getElementById("chat-provider-select").value || undefined;
        const model = requestModel || getSelectedModel();
const body = withChatThread({
            message: text || "",
            site_name: siteName,
            client_tools: ["toggle_preview", "toggle_cron", "reload_ui", "exec_js", "get_console_logs"],
            provider,
            model,
        });
        if (hasImages) {
            body.images = images.map(img => ({ mime: img.mime, data: img.data }));
        }
        if (hasDocs) {
            body.documents = docs.map(doc => ({ mime: doc.mime, data: doc.data }));
            warnDocChannelIfNeeded(docs);
        }
        const result = await api("POST", "/sites/" + slug + "/chat", body);
        if (!currentSite || currentSite.slug !== slug) {
            if (!(result && result.queued) && (hasImages || hasDocs)) {
                chatAttachmentDrafts.delete(slug);
            }
            return false;
        }
        if (result && result.queued) {
            // Server busy — move the optimistic row back to pending text.
            removeOptimisticUser(optimisticUser.content);
            chatLoading = false;
            chatThinking = false;
            chatStopping = false;
            isChatSender = false;
            clearExecToolRunning();
            if (typeof result.pending === "string") setPendingText(slug, result.pending);
            else {
                const cur = getPendingText(slug);
                setPendingText(slug, cur ? (cur + "\n\n" + text) : text);
            }
            updateSendButton();
            renderChat();
            return false;
        }
        if (result && result.session_id) chatSessionId = result.session_id;
        if (hasImages) clearChatPendingImages();
        if (hasDocs) clearChatPendingDocs();
        return true;
    } catch (e) {
        if (!currentSite || currentSite.slug !== slug) return false;
        chatLoading = false;
        chatThinking = false;
        chatStopping = false;
        isChatSender = false;
        clearExecToolRunning();
        if (e.status === 409) {
            removeOptimisticUser(optimisticUser.content);
            updateSendButton();
            renderChat();
            if (hasImages || hasDocs) {
                restoreUserContentToComposer(optimisticUser.content);
                showToast(e.message || "Cannot send attachments while busy", true);
            } else {
                await enqueuePendingOnServer(text, slug);
            }
            return false;
        }
        const msg = (typeof formatChatNetworkError === "function")
            ? formatChatNetworkError(e, "Request failed")
            : (e.message || "Request failed");
        removeOptimisticUser(optimisticUser.content);
        restoreUserContentToComposer(optimisticUser.content);
        chatMessages.push({ role: "assistant", content: "[Error] " + msg });
        updateSendButton();
        renderChat();
        return false;
    }
}

// opts.forceStop — Stop button always stops; keyboard send while busy enqueues.
async function sendChat(opts) {
    const forceStop = opts && opts.forceStop;
    const input = document.getElementById("chat-input");
    const text = input ? input.value.trim() : "";
    const images = chatPendingImages.slice();
    const docs = chatPendingDocs.slice();

    if (chatLoading) {
        if (forceStop) { stopChat(); return; }
        if (images.length || docs.length) {
            showToast("Attachments cannot be queued while busy; wait or stop first", true);
            return;
        }
        if (text && currentSite) {
            input.value = "";
            clearInputDraft(currentSite.slug);
            await enqueuePendingOnServer(text, currentSite.slug);
        }
        return;
    }

    if ((!text && !images.length && !docs.length) || !currentSite) return;
    input.value = "";
    clearInputDraft(currentSite.slug);
    await sendChatImmediate(text, { images, docs });
}

// ---- Quick replies (shared across all slugs; GET/PUT /user/quick-replies) ----
let quickRepliesSaveTimer = null;
let quickRepliesSaving = false;

function normalizeQuickReplies(list) {
    if (!Array.isArray(list)) return [];
    const out = [];
    const seen = new Set();
    for (const item of list) {
        const text = typeof item === "string" ? item.trim() : (item && typeof item.text === "string" ? item.text.trim() : "");
        if (!text || text.length > 500 || seen.has(text)) continue;
        const provider = item && typeof item === "object" && typeof item.provider === "string" ? item.provider.trim() : "";
        const model = item && typeof item === "object" && typeof item.model === "string" ? item.model.trim() : "";
        const compact = !!(item && typeof item === "object" && item.compact);
        seen.add(text);
        out.push({ text, provider, model, compact });
        if (out.length >= 50) break;
    }
    return out;
}

function renderQuickReplies() {
    const el = document.getElementById("chat-quick-replies");
    if (!el) return;
    const list = normalizeQuickReplies(quickReplies);
    if (!list.length) {
        el.innerHTML = "";
        el.classList.add("hidden");
        return;
    }
    el.classList.remove("hidden");
    el.innerHTML = list.map((item, i) => {
        const label = item.text.length > 40 ? item.text.slice(0, 40) + "…" : item.text;
        const modelLabel = item.model ? ` · ${item.model}` : "";
        return `<button type="button" class="quick-reply-chip" data-idx="${i}" title="${esc(item.text + modelLabel)}">${esc(label)}</button>`;
    }).join("");
    el.querySelectorAll(".quick-reply-chip").forEach((btn) => {
        btn.addEventListener("click", () => {
            const idx = Number(btn.dataset.idx);
            const item = list[idx];
            if (!item || !currentSite) return;
            if (chatLoading) {
                showToast(tr("Please wait for the current response to finish"), true);
                return;
            }
            if (item.compact) {
                quickReplyAfterCompact = {
                    text: item.text,
                    provider: item.provider,
                    model: item.model,
                };
                quickReplyCompactRequested = true;
                quickReplyCompactFollowupStarted = false;
                compactChat();
            } else {
                sendChatImmediate(item.text, { provider: item.provider, model: item.model });
            }
        });
    });
}

function collectQuickRepliesEditor() {
    const container = document.getElementById("cfg-quick-replies-list");
    if (!container) return [];
    const out = [];
    container.querySelectorAll(".cfg-quick-reply-row").forEach((row) => {
        const input = row.querySelector("input[type=text]");
        const provider = row.querySelector(".cfg-qr-provider");
        const model = row.querySelector(".cfg-qr-model");
        const compact = row.querySelector(".cfg-qr-compact input[type=checkbox]");
        const text = input ? input.value.trim() : "";
        if (text) out.push({
            text,
            provider: provider ? provider.value : "",
            model: model ? model.value : "",
            compact: !!(compact && compact.checked),
        });
    });
    return normalizeQuickReplies(out);
}

function quickReplyProviderOptions(selected) {
    const providers = (Array.isArray(chatProviders) ? chatProviders : []).filter((p) => {
        if (!p || p.disabled) return false;
        if (!Array.isArray(p.modalities) || !p.modalities.length) return true;
        return p.modalities.includes("text") || p.modalities.includes("chat");
    });
    return `<option value="">${esc(tr("Current chat provider"))}</option>` + providers.map((p) =>
        `<option value="${esc(p.name || "")}"${p.name === selected ? " selected" : ""}>${esc(p.name || "")}</option>`
    ).join("");
}

function quickReplyModelOptions(providerName, selected) {
    const provider = (Array.isArray(chatProviders) ? chatProviders : []).find((p) => p.name === providerName);
    const models = provider && Array.isArray(provider.custom_models) ? provider.custom_models : [];
    return `<option value="">${esc(tr("Provider default model"))}</option>` + models.map((m) => {
        const id = typeof m === "string" ? m : (m && m.id) || "";
        return `<option value="${esc(id)}"${id === selected ? " selected" : ""}>${esc(id)}</option>`;
    }).join("");
}

async function persistQuickReplies(list, opts) {
    const clean = normalizeQuickReplies(list);
    const immediate = opts && opts.immediate;
    const apply = async () => {
        if (quickRepliesSaving) {
            clearTimeout(quickRepliesSaveTimer);
            quickRepliesSaveTimer = setTimeout(() => {
                persistQuickReplies(collectQuickRepliesEditor(), { immediate: true });
            }, 80);
            return;
        }
        quickRepliesSaving = true;
        // Errors show under the settings editor list; the chat strip has no form.
        const qrList = document.getElementById("cfg-quick-replies-list");
        try {
            const res = await api("PUT", "/user/quick-replies", { quick_replies: clean });
            quickReplies = normalizeQuickReplies(
                res && res.quick_replies != null ? res.quick_replies : clean
            );
            renderQuickReplies();
            showInlineMessage(qrList, "");
        } catch (e) {
            console.warn("save quick replies failed", e);
            if (qrList && qrList.offsetParent) showInlineMessage(qrList, tr("Failed to save quick replies") + ": " + (e.message || e), "error");
            else showToast(tr("Failed to save quick replies") + ": " + (e.message || e), "error");
        } finally {
            quickRepliesSaving = false;
        }
    };
    clearTimeout(quickRepliesSaveTimer);
    if (immediate) await apply();
    else quickRepliesSaveTimer = setTimeout(apply, 350);
}

function renderQuickRepliesEditor(list) {
    const container = document.getElementById("cfg-quick-replies-list");
    if (!container) return;
    const items = normalizeQuickReplies(list != null ? list : quickReplies);
    const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
    if (!items.length) {
        container.innerHTML = `<p class="hint">${esc(tr("No quick replies yet."))}</p>`;
        return;
    }
    container.innerHTML = items.map((item, i) => {
        return `<div class="cfg-quick-reply-row" data-idx="${i}">`
            + `<input type="text" value="${esc(item.text)}" maxlength="500">`
            + `<select class="cfg-qr-provider" title="${esc(tr("Provider"))}">${quickReplyProviderOptions(item.provider)}</select>`
            + `<select class="cfg-qr-model" title="${esc(tr("Model"))}">${quickReplyModelOptions(item.provider, item.model)}</select>`
            + `<label class="cfg-qr-compact"><input type="checkbox"${item.compact ? " checked" : ""}> ${esc(tr("Compact first"))}</label>`
            + `<button type="button" class="cfg-qr-up" title="${esc(tr("Move up"))}">↑</button>`
            + `<button type="button" class="cfg-qr-down" title="${esc(tr("Move down"))}">↓</button>`
            + `<button type="button" class="cfg-qr-del" title="${esc(tr("Remove"))}">×</button>`
            + `</div>`;
    }).join("");
    container.querySelectorAll(".cfg-quick-reply-row").forEach((row) => {
        const idx = Number(row.dataset.idx);
        const input = row.querySelector("input[type=text]");
        const provider = row.querySelector(".cfg-qr-provider");
        const model = row.querySelector(".cfg-qr-model");
        const compact = row.querySelector(".cfg-qr-compact input[type=checkbox]");
        const scheduleSave = () => persistQuickReplies(collectQuickRepliesEditor());
        const saveNow = () => persistQuickReplies(collectQuickRepliesEditor(), { immediate: true });
        input.addEventListener("input", scheduleSave);
        input.addEventListener("change", saveNow);
        provider.addEventListener("change", () => {
            model.innerHTML = quickReplyModelOptions(provider.value, "");
            saveNow();
        });
        model.addEventListener("change", saveNow);
        compact.addEventListener("change", saveNow);
        row.querySelector(".cfg-qr-del").onclick = () => {
            const next = collectQuickRepliesEditor();
            next.splice(idx, 1);
            quickReplies = next;
            renderQuickRepliesEditor(next);
            renderQuickReplies();
            persistQuickReplies(next, { immediate: true });
        };
        row.querySelector(".cfg-qr-up").onclick = () => {
            if (idx <= 0) return;
            const next = collectQuickRepliesEditor();
            const tmp = next[idx - 1];
            next[idx - 1] = next[idx];
            next[idx] = tmp;
            quickReplies = next;
            renderQuickRepliesEditor(next);
            renderQuickReplies();
            persistQuickReplies(next, { immediate: true });
        };
        row.querySelector(".cfg-qr-down").onclick = () => {
            const next = collectQuickRepliesEditor();
            if (idx >= next.length - 1) return;
            const tmp = next[idx + 1];
            next[idx + 1] = next[idx];
            next[idx] = tmp;
            quickReplies = next;
            renderQuickRepliesEditor(next);
            renderQuickReplies();
            persistQuickReplies(next, { immediate: true });
        };
    });
}

function addQuickReplyFromEditor() {
    const input = document.getElementById("cfg-quick-reply-input");
    if (!input) return;
    const text = input.value.trim();
    if (!text) return;
    const next = collectQuickRepliesEditor();
    next.push(text);
    quickReplies = normalizeQuickReplies(next);
    renderQuickRepliesEditor(quickReplies);
    renderQuickReplies();
    input.value = "";
    input.focus();
    persistQuickReplies(quickReplies, { immediate: true });
}

async function loadQuickReplies() {
    try {
        const res = await api("GET", "/user/quick-replies");
        quickReplies = normalizeQuickReplies(res && res.quick_replies);
    } catch {
        quickReplies = [];
    }
    renderQuickReplies();
}

async function loadQuickRepliesEditor() {
    await loadQuickReplies();
    renderQuickRepliesEditor(quickReplies);
}

// ---- Auto-Hook (conversation "did you finish?" auto-send; per-slug prefs) ----
// Service-side: after an interactive site-agent turn, if the last reply lacks
// the safety word, auto-send the configured text up to max_auto_sends times.
// UI here only configures the current site's independent setting.
let _autoHookCfg = null;

function normalizeAutoHook(cfg) {
    cfg = cfg && typeof cfg === "object" ? cfg : {};
    return {
        enabled: cfg.enabled === true,
        auto_send_text: typeof cfg.auto_send_text === "string" ? cfg.auto_send_text : "",
        safety_word: typeof cfg.safety_word === "string" ? cfg.safety_word : "",
        max_auto_sends: Math.max(1, parseInt(cfg.max_auto_sends, 10) || 1),
    };
}

async function loadAutoHook() {
    const el = document.getElementById("chat-auto-hook");
    const slug = currentSite && currentSite.slug;
    if (!el || !slug) return;
    let cfg = {};
    try {
        const prefs = await api("GET", "/user/prefs?slug=" + encodeURIComponent(slug));
        if (!currentSite || currentSite.slug !== slug) return;
        cfg = normalizeAutoHook(prefs && prefs.auto_hook_by_slug && prefs.auto_hook_by_slug[slug]);
    } catch (e) {
        // keep defaults; non-fatal
    }
    if (!currentSite || currentSite.slug !== slug) return;
    _autoHookCfg = cfg;
    renderAutoHook(cfg);
}

function renderAutoHook(cfg) {
    const el = document.getElementById("chat-auto-hook");
    if (!el) return;
    const toggle = document.getElementById("ah-toggle");
    if (toggle) toggle.classList.toggle("is-enabled", !!cfg.enabled);
    const enabled = document.getElementById("ah-enabled");
    const summary = document.getElementById("ah-summary");
    if (enabled) enabled.checked = cfg.enabled;
    const safety = document.getElementById("ah-safety");
    if (safety) safety.value = cfg.safety_word;
    const text = document.getElementById("ah-text");
    if (text) text.value = cfg.auto_send_text;
    const max = document.getElementById("ah-max");
    if (max) max.value = cfg.max_auto_sends;
    if (summary) {
        if (!cfg.enabled) {
            summary.textContent = tr("off");
        } else {
            const parts = [];
            if (cfg.safety_word) parts.push(tr("completion:") + " " + cfg.safety_word);
            parts.push(tr("max") + " " + cfg.max_auto_sends);
            summary.textContent = parts.join(" · ");
        }
    }
}

function collectAutoHook() {
    return normalizeAutoHook({
        enabled: document.getElementById("ah-enabled").checked,
        safety_word: document.getElementById("ah-safety").value,
        auto_send_text: document.getElementById("ah-text").value,
        max_auto_sends: document.getElementById("ah-max").value,
    });
}

async function saveAutoHook() {
    const cfg = collectAutoHook();
    const actions = document.querySelector("#ah-body .chat-auto-hook-actions");
    showInlineMessage(actions, "");
    if (!currentSite || !currentSite.slug) return;
    const slug = currentSite.slug;
    try {
        await api("PUT", "/user/prefs?slug=" + encodeURIComponent(slug), { auto_hook_by_slug: {[slug]: cfg} });
        _autoHookCfg = cfg;
        renderAutoHook(cfg);
        const body = document.getElementById("ah-body");
        if (body) body.classList.add("hidden");
        showToast("Auto-Hook saved", "success");
    } catch (e) {
        showInlineMessage(actions, tr("Failed to save Auto-Hook") + ": " + (e.message || e), "error");
    }
}

function updateChatInputThreadState() {
    const isFork = getChatThreadId() !== "main";
    const chatPanel = document.getElementById("chat-panel");
    if (chatPanel) chatPanel.classList.toggle("fork-thread", isFork);
}

function updateAutoHookVisibility() {
    updateChatInputThreadState();
    const el = document.getElementById("chat-auto-hook");
    if (!el) return;
    const isProxy = currentSite
        && ((currentSite.kind || "local") === "proxy" || currentSite.kind === "remote_hands");
    // Connect-to-remote starts from a client-side ordinary local_slug, which
    // owns the agent loop and Auto-Hook. The remote_slug is only a proxy entry
    // on the remote side, so do not show the client Auto-Hook widget there.
    el.classList.toggle("hidden", !!isProxy || getChatThreadId() !== "main");
}

function initAutoHook() {
    const el = document.getElementById("chat-auto-hook");
    if (!el) return;
    const body = document.getElementById("ah-body");
    const toggle = document.getElementById("ah-toggle");
    if (toggle) toggle.onclick = () => body.classList.toggle("hidden");
    const save = document.getElementById("ah-save");
    if (save) save.onclick = saveAutoHook;
    const cancel = document.getElementById("ah-cancel");
    if (cancel) cancel.onclick = () => {
        renderAutoHook(_autoHookCfg || normalizeAutoHook());
        body.classList.add("hidden");
    };
    // Re-render summary when UI language changes (dynamic text uses tr()).
    document.addEventListener("luan:i18n-applied", () => {
        if (_autoHookCfg) renderAutoHook(_autoHookCfg);
    });
    loadAutoHook();
    updateAutoHookVisibility();
}

// Users
let allUsers = [];

async function loadUsers() {
    try {
        allUsers = await api("GET", "/users");
        filterAndRenderUsers();
    } catch (e) {
        document.getElementById("users-list").innerHTML = '<p class="hint">Login as admin to manage users</p>';
    }
}

function filterAndRenderUsers() {
    const query = (document.getElementById("user-filter-input").value || "").toLowerCase();
    const filtered = query ? allUsers.filter(u => u.username.toLowerCase().includes(query)) : allUsers;
    renderUsers(filtered);
}

let selectedUserIds = new Set();

function renderUsers(users) {
    const container = document.getElementById("users-list");
    if (!users || users.length === 0) {
        container.innerHTML = '<p class="hint">' + esc(tr("No users yet. Add one below.")) + '</p>';
        updateBatchBar();
        return;
    }
    container.innerHTML = users.map(u => {
        const isRoot = u.role === "root";
        const disabled = u.disabled ? true : false;

        let checkboxHtml = "";
        if (isRoot) {
            checkboxHtml = `<span class="user-checkbox-placeholder"></span>`;
        } else {
            const checked = selectedUserIds.has(u.id) ? "checked" : "";
            checkboxHtml = `<input type="checkbox" class="user-checkbox" data-id="${u.id}" ${checked}>`;
        }

        let roleHtml = `<span class="user-role ${u.role === 'admin' ? 'admin' : ''}">${esc(tr(u.role))}</span>`;
        if (currentUserRole === "root" && !isRoot) {
            roleHtml = `<select class="user-role-select" onchange="changeUserRole(${u.id}, this.value)">
                <option value="user" ${u.role === 'user' ? 'selected' : ''}>${tr("user")}</option>
                <option value="admin" ${u.role === 'admin' ? 'selected' : ''}>${tr("admin")}</option>
            </select>`;
        }

        let toggleHtml = "";
        if (!isRoot) {
            const canToggle = currentUserRole === "root" || (currentUserRole === "admin" && u.role === "user");
            if (canToggle) {
                toggleHtml = disabled
                    ? `<button class="user-enable-btn" onclick="toggleUserDisabled(${u.id}, false)">${tr("Enable")}</button>`
                    : `<button class="user-disable-btn" onclick="toggleUserDisabled(${u.id}, true)">${tr("Disable")}</button>`;
            }
        }

        let deleteHtml = "";
        if (currentUserRole === "root" && !isRoot) {
            deleteHtml = `<button onclick="deleteUser(${u.id})" title="${tr("Delete")}">×</button>`;
        }

        let resetPassHtml = "";
        if (!isRoot && u.id !== currentUserId) {
            resetPassHtml = `<button class="user-reset-pass" onclick="resetUserPassword(${u.id}, '${esc(u.username)}')" title="${tr("Reset Password")}">Pass</button>`;
        }

        return `<div class="user-item ${disabled ? 'user-disabled' : ''}">
            ${checkboxHtml}
            <span class="user-name">${esc(u.username)}</span>
            ${roleHtml}
            ${resetPassHtml}
            ${toggleHtml}
            ${deleteHtml}
        </div>`;
    }).join("");

    container.querySelectorAll(".user-checkbox").forEach(cb => {
        cb.onchange = () => {
            const id = parseInt(cb.dataset.id);
            if (cb.checked) selectedUserIds.add(id);
            else selectedUserIds.delete(id);
            updateBatchBar();
        };
    });
    updateBatchBar();
}

function updateBatchBar() {
    const actions = document.getElementById("user-batch-actions");
    const count = selectedUserIds.size;
    if (count === 0) {
        actions.classList.add("hidden");
    } else {
        actions.classList.remove("hidden");
        document.getElementById("user-batch-count").textContent = count + tr(" selected");
        document.getElementById("btn-batch-delete").classList.toggle("hidden", currentUserRole !== "root");
    }
}

function selectAllUsers() {
    allUsers.forEach(u => { if (u.role !== "root") selectedUserIds.add(u.id); });
    filterAndRenderUsers();
}

function deselectAllUsers() {
    selectedUserIds.clear();
    filterAndRenderUsers();
}

async function resetUserPassword(userId, username) {
    const newPass = prompt(tr("Enter new password for") + " " + username + " " + tr("(min 4 chars):"));
    if (!newPass) return;
    if (newPass.length < 4) { showUserListError(tr("Password must be at least 4 characters")); return; }
    showUserListError("");
    try {
        await api("PUT", "/users/" + userId, {password: newPass});
        showToast(tr("Password updated for") + " " + username, "success");
    } catch (e) {
        showUserListError(tr("Failed:") + " " + (e.message || tr("Unknown error")));
    }
}

async function batchEnable() {
    for (const id of selectedUserIds) {
        try { await api("PUT", "/users/" + id, {disabled: false}); } catch(e) {}
    }
    selectedUserIds.clear();
    loadUsers();
}

async function batchDisable() {
    for (const id of selectedUserIds) {
        try { await api("PUT", "/users/" + id, {disabled: true}); } catch(e) {}
    }
    selectedUserIds.clear();
    loadUsers();
}

async function batchDelete() {
    if (!await confirmModal("Delete " + selectedUserIds.size + " users?")) return;
    for (const id of selectedUserIds) {
        try { await api("DELETE", "/users/" + id); } catch(e) {}
    }
    selectedUserIds.clear();
    loadUsers();
}

async function addUser() {
    const form = document.querySelector(".user-add-form");
    showInlineMessage(form, "");
    const username = document.getElementById("user-input-name").value.trim();
    const password = document.getElementById("user-input-pass").value;
    const role = document.getElementById("user-input-role").value;
    if (!username || !password) return showInlineMessage(form, "Username and password required", "error");
    try {
        await api("POST", "/users", {username, password, role});
        document.getElementById("user-input-name").value = "";
        document.getElementById("user-input-pass").value = "";
        loadUsers();
        showToast("User created", "success");
    } catch (e) {
        showInlineMessage(form, tr("Error: ") + e.message, "error");
    }
}

// Row actions (role/disable/delete/password) report errors under the user list.
function showUserListError(msg) {
    showInlineMessage(document.getElementById("users-list"), msg, "error");
}

async function changeUserRole(id, role) {
    showUserListError("");
    try {
        await api("PUT", "/users/" + id, {role});
        loadUsers();
    } catch (e) {
        showUserListError(tr("Error: ") + e.message);
        loadUsers();
    }
}

async function toggleUserDisabled(id, disabled) {
    showUserListError("");
    try {
        await api("PUT", "/users/" + id, {disabled});
        loadUsers();
    } catch (e) {
        showUserListError(tr("Error: ") + e.message);
    }
}

async function deleteUser(id) {
    if (!await confirmModal("Delete this user?")) return;
    showUserListError("");
    try {
        await api("DELETE", "/users/" + id);
        loadUsers();
    } catch (e) {
        showUserListError(tr("Error: ") + e.message);
    }
}

// Config
const SETTINGS_TAB_STORAGE_KEY = "luan_settings_last_tab";
const SETTINGS_TABS = ["general", "file-manager", "quick-replies", "account", "ai", "keyboard", "messaging", "mcp", "service-connections", "sandbox", "users", "usage", "model-pricing", "caches", "diagnostics", "maintenance"];
function rememberSettingsTab(tabName) {
    if (!SETTINGS_TABS.includes(tabName)) return;
    try { localStorage.setItem(SETTINGS_TAB_STORAGE_KEY, tabName); } catch (e) {}
}
function getRememberedSettingsTab() {
    try {
        const tabName = localStorage.getItem(SETTINGS_TAB_STORAGE_KEY);
        return SETTINGS_TABS.includes(tabName) ? tabName : "general";
    } catch (e) {
        return "general";
    }
}
function setGlobalHttpProxyStatus(configured, enabled = true) {
    const status = document.getElementById("cfg-global-http-proxy-status");
    if (!status) return;
    const key = configured ? (enabled ? "Enabled" : "Disabled") : "Not configured";
    status.dataset.i18n = key;
    status.dataset.i18nText0 = key;
    status.textContent = window.LuanI18n ? LuanI18n.t(key) : key;
}

let _hashBeforeSettings = null;
// When true, hashchange for settings/* only updates the tab UI (already switched).
let _settingsTabHashOnly = false;
async function showConfig(tabName, skipHash) {
    if (typeof tabName !== "string" || !tabName) tabName = getRememberedSettingsTab();
    rememberSettingsTab(tabName);
    // Only save the hash on first open (not when re-entered via hashchange)
    if (_hashBeforeSettings === null) {
        _hashBeforeSettings = location.hash || null;
    }
    if (typeof closeMobileSidebar === "function") closeMobileSidebar();
    const configView = document.getElementById("config-view");
    const alreadyOpen = configView && !configView.classList.contains("hidden");
    document.getElementById("config-view-backdrop").classList.remove("hidden");
    configView.classList.remove("hidden");
    // Settings already open + tab switch (or hashchange after tab click): do NOT re-run
    // the full prefs/providers load — that races Messaging's /im/* and leaves "Loading…".
    if (alreadyOpen && typeof tabName === "string") {
        switchConfigTab(tabName);
        if (typeof syncMobileBottomNav === "function") syncMobileBottomNav("settings");
        if (typeof syncMobileHeaderControls === "function") syncMobileHeaderControls("settings");
        if (!skipHash) location.hash = "settings/" + tabName;
        return;
    }
    // First open: paint target tab shell immediately.
    // Messaging: kick /im/* right away — do NOT wait for providers/users (that race left
    // deep-link #settings/messaging stuck on "Loading…" until Refresh).
    if (typeof tabName === "string") switchConfigTab(tabName, { skipLoad: true });
    if (typeof syncMobileBottomNav === "function") syncMobileBottomNav("settings");
    if (typeof syncMobileHeaderControls === "function") syncMobileHeaderControls("settings");
    if (tabName === "messaging") loadMessagingTab();
    if (tabName === "caches") loadCaches();
    if (tabName === "model-pricing") loadModelPricing();
    const [cfg, sites, prefs] = await Promise.all([api("GET", "/config"), api("GET", "/sites"), api("GET", "/user/prefs")]);
    if (prefs && typeof prefs.chat_provider_per_slug === "boolean") chatProviderPerSlug = prefs.chat_provider_per_slug;
    if (prefs && typeof prefs.allow_custom_model === "boolean") chatCustomModelsEnabled = prefs.allow_custom_model;
    const select = document.getElementById("cfg-root-redirect");
    select.innerHTML = '<option value="">Default (by role)</option><option value="_admin">Admin Panel (/_admin/)</option><option value="_agent">Workspace Agent (/_agent/)</option>';
    sites.forEach(site => {
        const opt = document.createElement("option");
        opt.value = site.slug;
        opt.textContent = site.name + " (/" + site.slug + ")";
        select.appendChild(opt);
    });
    select.value = (prefs && prefs.root_redirect) || "";
    // Sync keyboard prefs to localStorage (source of truth is server).
    if (prefs && prefs.chat_send_key) localStorage.setItem("chat_send_key", prefs.chat_send_key);
    if (prefs && prefs.keybindings) {
        try { localStorage.setItem("luan_keybindings", JSON.stringify(prefs.keybindings)); } catch (e) {}
        if (_kbHandle && _kbHandle.reload) _kbHandle.reload();
    }
    document.getElementById("cfg-input-history-size").value = localStorage.getItem("input_history_size") || "1000";
    const tzSelect = document.getElementById("cfg-timezone");
    tzSelect.innerHTML = TIMEZONES.map(tz => `<option value="${tz}">${tz}</option>`).join("");
    tzSelect.value = (prefs && prefs.timezone) || "UTC";
    document.getElementById("cfg-agent-max-iter").value = (prefs && prefs.agent_max_iterations) || "100";
    document.getElementById("cfg-ai-timeout").value = (prefs && prefs.ai_timeout) || "300";
    document.getElementById("cfg-ai-retries").value = (prefs && prefs.ai_retries) ?? "10";
    document.getElementById("cfg-ai-retry-delay-ms").value = (prefs && prefs.ai_retry_delay_ms) ?? "0";
    document.getElementById("cfg-tool-timeout").value = (prefs && prefs.tool_timeout) || "290";
    document.getElementById("cfg-max-ephemeral-forks").value = prefs && Number.isInteger(Number(prefs.max_ephemeral_forks))
        ? Number(prefs.max_ephemeral_forks) : 3;
    document.getElementById("cfg-exec-js-mode").value = (prefs && prefs.exec_js_mode) || "auto_deny";
    const fileManagerConfig = (cfg && cfg.file_manager) || {};
    applyFileManagerOpenConfig(fileManagerConfig);
    const patternsEl = document.getElementById("cfg-file-manager-text-patterns");
    if (patternsEl) patternsEl.value = textFilenamePatterns.join("\n");
    const fileManagerDotfiles = document.getElementById("cfg-file-manager-show-dotfiles");
    const fileManagerConfirmUnsupported = document.getElementById("cfg-file-manager-confirm-unsupported");
    const fileManagerThemeSelect = document.getElementById("cfg-file-manager-theme");
    if (fileManagerDotfiles) fileManagerDotfiles.checked = fileManagerConfig.show_dotfiles === true;
    if (fileManagerConfirmUnsupported) fileManagerConfirmUnsupported.checked = fileManagerConfig.confirm_unsupported_files !== false;
    if (fileManagerThemeSelect) fileManagerThemeSelect.value = fileManagerConfig.theme || "github-light";
    applyFileManagerTheme(fileManagerConfig.theme || "github-light");
    applyFinishNotifyPrefsToForm();
    document.getElementById("cfg-ui-language").value = window.LuanI18n ? LuanI18n.getRawLanguage() : "system";
    document.getElementById("cfg-language").value = (prefs && prefs.language) || "";
    // Quick replies: dedicated tab + /user/quick-replies (load on open / tab switch).
    loadQuickRepliesEditor();
    const providerOpts = (cfg.ai_providers || []).map(p => {
        const prefix = p.global ? '[Global] ' : '';
        return `<option value="${esc(p.name)}">${prefix}${esc(p.name || 'default')}</option>`;
    }).join("");
    const defaultOpt = '<option value="">Auto</option>';
    const providerKeys = ["ws-agent", "slug-agent", "cron", "ai-client", "fork"];
    providerKeys.forEach(key => {
        document.getElementById("cfg-default-provider-" + key).innerHTML = defaultOpt + providerOpts;
    });
    const prefMap = {
        "ws-agent": "default_provider_ws_agent",
        "slug-agent": "default_provider_slug_agent",
        "cron": "default_provider_cron",
        "ai-client": "default_provider_ai_client",
        "fork": "default_provider_fork",
    };
    const modelPrefMap = {
        "ws-agent": "default_model_ws_agent",
        "slug-agent": "default_model_slug_agent",
        "cron": "default_model_cron",
        "ai-client": "default_model_ai_client",
    };
    providerKeys.forEach(key => {
        document.getElementById("cfg-default-provider-" + key).value = (prefs && prefs[prefMap[key]]) || "";
        updateProviderModelSelect(key, cfg.ai_providers || [], prefs);
    });
    if (currentUserRole === "root") {
        document.getElementById("global-providers-section").style.display = "";
        document.getElementById("cfg-registration-section").style.display = "";
        document.getElementById("cfg-registration-open").checked = cfg.registration_open === true;
        const anonSection = document.getElementById("cfg-anonymous-section");
        const anonSelect = document.getElementById("cfg-anonymous-user");
        if (anonSection && anonSelect) {
            anonSection.style.display = "";
            const users = await api("GET", "/users").catch(() => []);
            const aid = Number(cfg.anonymous_user_id) || 0;
            let html = '<option value="0">(none — require login)</option>';
            (Array.isArray(users) ? users : []).forEach((u) => {
                if (!u || u.disabled) return;
                const sel = Number(u.id) === aid ? " selected" : "";
                html += `<option value="${u.id}"${sel}>${esc(u.username || "")} (#${u.id})</option>`;
            });
            anonSelect.innerHTML = html;
            if (aid && !anonSelect.querySelector(`option[value="${aid}"]`)) {
                anonSelect.innerHTML += `<option value="${aid}" selected>#${aid} (missing)</option>`;
            }
            anonSelect.value = String(aid || 0);
        }
        const fullProviders = await api("GET", "/config/providers");
        renderProviderCards(fullProviders || []);
        const proxyInput = document.getElementById("cfg-global-http-proxy");
        if (proxyInput) proxyInput.value = typeof cfg.global_http_proxy === "string" ? cfg.global_http_proxy : "";
        const proxyEnabled = document.getElementById("cfg-global-http-proxy-enabled");
        if (proxyEnabled) proxyEnabled.checked = cfg.global_http_proxy_enabled !== false;
        setGlobalHttpProxyStatus(cfg.global_http_proxy_configured === true, cfg.global_http_proxy_enabled !== false);
        const httpBackendEl = document.getElementById("cfg-fan-http-backend");
        if (httpBackendEl) httpBackendEl.value = cfg.fan_http_backend === "lua" ? "lua" : "c";
        document.getElementById("cfg-max-instructions").value = cfg.max_instructions || 1000000000;
        const allowEl = document.getElementById("cfg-bash-command-allowlist");
        if (allowEl) {
            const list = Array.isArray(cfg.bash_command_allowlist) ? cfg.bash_command_allowlist : [];
            allowEl.value = list.join("\n");
        }
        const pathEl = document.getElementById("cfg-bash-path");
        if (pathEl) {
            const defPath = cfg.bash_path_default
                || "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
            pathEl.placeholder = defPath;
            pathEl.value = (cfg.bash_path != null && cfg.bash_path !== "")
                ? String(cfg.bash_path)
                : defPath;
        }
        document.querySelectorAll("[data-background-key]").forEach(input => {
            const value = cfg.background_process && cfg.background_process[input.dataset.backgroundKey];
            input.value = value == null ? "" : String(value);
        });
        loadSslCaConfig();
        loadSandboxUsage();
    }
    userProviders = (prefs && prefs.ai_providers) || [];
    renderUserProviderCards(userProviders);
    if (currentUserRole === "root" || currentUserRole === "admin") loadUsers();
    loadProviderSelect(cfg);
    if (window.LuanI18n) LuanI18n.apply(document.getElementById("config-view"));
    // After prefs: load active tab data. Skip Messaging if already kicked off above
    // (avoids abort+reload race that re-stuck the status on "Loading…").
    const activeTab = document.querySelector(".config-tab.active");
    const activeName = activeTab && activeTab.dataset.tab;
    if (activeName && activeName !== "messaging") {
        switchConfigTab(activeName);
    } else if (activeName === "messaging" && !imLoadInFlight) {
        // Early load failed to start or finished empty — ensure one load.
        loadMessagingTab();
    }
    if (!skipHash) {
        location.hash = "settings/" + (activeName || "general");
    }
}

// Auto-save General tab: debounced PUT on any field change.
var _generalSaveTimer = null;
let _fileManagerSaveTimer = null;
let _fileManagerSaveQueue = Promise.resolve();
function fileManagerPatternsFromForm() {
    const el = document.getElementById("cfg-file-manager-text-patterns");
    return el ? el.value.split(/\r?\n/).map(line => line.trim()).filter(Boolean) : textFilenamePatterns.slice();
}

function saveFileManagerConfig() {
    if (_fileManagerSaveTimer) clearTimeout(_fileManagerSaveTimer);
    _fileManagerSaveTimer = setTimeout(() => {
        _fileManagerSaveTimer = null;
        const settings = {
            show_dotfiles: !!document.getElementById("cfg-file-manager-show-dotfiles")?.checked,
            confirm_unsupported_files: !!document.getElementById("cfg-file-manager-confirm-unsupported")?.checked,
            text_filename_patterns: fileManagerPatternsFromForm(),
            theme: document.getElementById("cfg-file-manager-theme")?.value || "github-light",
        };
        // Serialize writes as well as responses: an older PUT must not overwrite a newer edit.
        _fileManagerSaveQueue = _fileManagerSaveQueue.then(async () => {
            const status = document.getElementById("cfg-file-manager-save-status");
            try {
                await api("PUT", "/config", {file_manager: settings});
                confirmUnsupportedFileOpen = settings.confirm_unsupported_files;
                textFilenamePatterns = settings.text_filename_patterns;
                applyFileManagerTheme(settings.theme);
                if (status) status.textContent = tr("File Manager settings saved");
                if (currentSite && typeof loadFiles === "function") loadFiles();
                updateEditorHighlight(document.getElementById("editor")?.value || "");
            } catch (err) {
                if (status) status.textContent = tr("Failed to save File Manager settings") + ": " + tr(err.message || String(err));
            }
        });
    }, 300);
}

document.getElementById("btn-file-manager-default-patterns").addEventListener("click", () => {
    document.getElementById("cfg-file-manager-text-patterns").value = defaultTextFilenamePatterns.join("\n");
    saveFileManagerConfig();
});

function saveGeneralConfig() {
    if (_generalSaveTimer) clearTimeout(_generalSaveTimer);
    _generalSaveTimer = setTimeout(async () => {
        _generalSaveTimer = null;
        if (window.LuanI18n) LuanI18n.setLanguage(document.getElementById("cfg-ui-language").value);
        const histSize = parseInt(document.getElementById("cfg-input-history-size").value) || 1000;
        localStorage.setItem("input_history_size", String(histSize));
        trimInputHistory();
        readFinishNotifyPrefsFromForm();
        const prefs = {
            root_redirect: document.getElementById("cfg-root-redirect").value.trim(),
            timezone: document.getElementById("cfg-timezone").value,
            agent_max_iterations: parseInt(document.getElementById("cfg-agent-max-iter").value) || 100,
            ai_timeout: parseInt(document.getElementById("cfg-ai-timeout").value) || 300,
            ai_retries: parseInt(document.getElementById("cfg-ai-retries").value) ?? 10,
            ai_retry_delay_ms: parseInt(document.getElementById("cfg-ai-retry-delay-ms").value, 10) || 0,
            tool_timeout: parseInt(document.getElementById("cfg-tool-timeout").value) || 290,
            max_ephemeral_forks: Math.max(0, Math.min(100, parseInt(document.getElementById("cfg-max-ephemeral-forks").value, 10) || 0)),
            exec_js_mode: document.getElementById("cfg-exec-js-mode").value,
            language: document.getElementById("cfg-language").value,
            default_provider_ws_agent: document.getElementById("cfg-default-provider-ws-agent").value,
            default_provider_slug_agent: document.getElementById("cfg-default-provider-slug-agent").value,
            default_provider_cron: document.getElementById("cfg-default-provider-cron").value,
            default_provider_ai_client: document.getElementById("cfg-default-provider-ai-client").value,
            default_provider_fork: document.getElementById("cfg-default-provider-fork").value,
            default_model_ws_agent: document.getElementById("cfg-default-model-ws-agent").value,
            default_model_slug_agent: document.getElementById("cfg-default-model-slug-agent").value,
            default_model_cron: document.getElementById("cfg-default-model-cron").value,
            default_model_ai_client: document.getElementById("cfg-default-model-ai-client").value,
        };
        await api("PUT", "/user/prefs", prefs).catch(() => {});
        currentUserTimezone = prefs.timezone || null;
        if (currentUserRole === "root") {
            const anonEl = document.getElementById("cfg-anonymous-user");
            await api("PUT", "/config", {
                registration_open: document.getElementById("cfg-registration-open").checked,
                anonymous_user_id: anonEl ? (parseInt(anonEl.value, 10) || 0) : 0,
            }).catch(() => {});
        }
    }, 500);
}

// Sandbox tab
document.getElementById("btn-calc-instructions").addEventListener("click", async () => {
    const seconds = parseFloat(document.getElementById("cfg-sandbox-timeout").value);
    if (!seconds || seconds <= 0) return;
    const btn = document.getElementById("btn-calc-instructions");
    btn.disabled = true;
    btn.textContent = "Benchmarking...";
    try {
        const result = await api("POST", "/config/benchmark");
        const rate = result.instructions_per_sec;
        const instructions = Math.round(seconds * rate / 1000000) * 1000000;
        document.getElementById("sandbox-calc-result").textContent = "≈ " + instructions.toLocaleString() + " instructions (" + Math.round(rate / 1000000) + "M/sec)";
        document.getElementById("cfg-max-instructions").value = instructions;
        autoSaveMaxInstructions();
    } catch (e) {
        document.getElementById("sandbox-calc-result").textContent = "Benchmark failed";
    }
    btn.disabled = false;
    btn.textContent = "Calculate";
});

let _maxInstructionsSaveTimer = null;
function autoSaveMaxInstructions() {
    if (_maxInstructionsSaveTimer) clearTimeout(_maxInstructionsSaveTimer);
    _maxInstructionsSaveTimer = setTimeout(async () => {
        _maxInstructionsSaveTimer = null;
        const input = document.getElementById("cfg-max-instructions");
        const anchor = input.closest("label") || input;
        const val = parseInt(input.value, 10);
        if (!val || val < 100000) {
            showInlineMessage(anchor, "Must be at least 100,000", "error");
            return;
        }
        showInlineMessage(anchor, "");
        await api("PUT", "/config", { max_instructions: val }).catch((err) => {
            console.warn("Failed to auto-save max instructions", err);
            showInlineMessage(anchor, tr("Save failed") + ": " + (err.message || err), "error");
        });
    }, 500);
}

document.getElementById("btn-save-sandbox").addEventListener("click", async () => {
    const val = parseInt(document.getElementById("cfg-max-instructions").value);
    if (!val || val < 100000) { showToast("Invalid value"); return; }
    const allowRaw = (document.getElementById("cfg-bash-command-allowlist") || {}).value || "";
    const bash_command_allowlist = allowRaw.split(/\r?\n/)
        .map((s) => s.trim())
        .filter((s) => s.length > 0);
    const pathEl = document.getElementById("cfg-bash-path");
    const bash_path = pathEl ? String(pathEl.value || "").trim() : "";
    const httpBackendEl = document.getElementById("cfg-fan-http-backend");
    const fan_http_backend = httpBackendEl && httpBackendEl.value === "lua" ? "lua" : "c";
    await api("PUT", "/config", { max_instructions: val, bash_command_allowlist, bash_path, fan_http_backend });
    showToast("Sandbox config saved");
});

document.getElementById("btn-test-global-http-proxy").addEventListener("click", async () => {
    const input = document.getElementById("cfg-global-http-proxy");
    const button = document.getElementById("btn-test-global-http-proxy");
    const result = document.getElementById("cfg-global-http-proxy-test-result");
    const proxy = input ? String(input.value || "").trim() : "";
    if (!proxy) {
        result.textContent = LuanI18n.t("Enter a proxy URL to test");
        result.hidden = false;
        return;
    }
    button.disabled = true;
    result.textContent = LuanI18n.t("Testing proxy…");
    result.hidden = false;
    try {
        const response = await api("POST", "/config/test-global-http-proxy", { global_http_proxy: proxy });
        result.textContent = response.ok
            ? LuanI18n.t("Proxy test succeeded (HTTP {status})").replace("{status}", String(response.status))
            : (response.status
                ? LuanI18n.t("Proxy test failed (HTTP {status})").replace("{status}", String(response.status))
                : LuanI18n.t("Proxy test failed"));
        result.dataset.state = response.ok ? "success" : "error";
    } catch (error) {
        result.textContent = LuanI18n.t("Proxy test failed") + ": " + error.message;
        result.dataset.state = "error";
    } finally {
        button.disabled = false;
    }
});

document.getElementById("btn-save-global-http-proxy").addEventListener("click", async () => {
    const input = document.getElementById("cfg-global-http-proxy");
    const proxy = input ? String(input.value || "").trim() : "";
    try {
        const enabled = document.getElementById("cfg-global-http-proxy-enabled").checked;
        await api("PUT", "/config", { global_http_proxy: proxy, global_http_proxy_enabled: enabled });
        const configured = proxy !== "";
        setGlobalHttpProxyStatus(configured, enabled);
        showToast(LuanI18n.t(configured ? "Global HTTP proxy saved" : "Global HTTP proxy cleared"));
    } catch (error) {
        showToast(LuanI18n.t("Unable to save global HTTP proxy") + ": " + error.message);
    }
});

function renderSslCaStatus(data) {
    const modeEl = document.getElementById("cfg-ssl-ca-mode");
    const pemEl = document.getElementById("cfg-ssl-ca-pem");
    const statusEl = document.getElementById("cfg-ssl-ca-status");
    const warningEl = document.getElementById("cfg-ssl-ca-warning");
    const replaceWarnEl = document.getElementById("cfg-ssl-ca-replace-warning");
    const certsEl = document.getElementById("cfg-ssl-ca-certs");
    const mode = (data && (data.mode === "append" || data.mode === "replace")) ? data.mode : "builtin";
    if (modeEl) modeEl.value = mode;
    if (replaceWarnEl) replaceWarnEl.hidden = mode !== "replace";
    if (pemEl && data && typeof data.pem === "string") pemEl.value = data.pem;
    if (statusEl) {
        const count = data && typeof data.custom_cert_count === "number" ? data.custom_cert_count : 0;
        if (mode === "append") {
            statusEl.textContent = LuanI18n.t("Appending {count} custom certificate(s) to built-in bundle").replace("{count}", String(count));
        } else if (mode === "replace") {
            statusEl.textContent = LuanI18n.t("Replacing built-in bundle with {count} custom certificate(s)").replace("{count}", String(count));
        } else if (count > 0) {
            statusEl.textContent = LuanI18n.t("Using built-in bundle ({count} custom certificate(s) saved)").replace("{count}", String(count));
        } else {
            statusEl.textContent = LuanI18n.t("Built-in CA bundle (default)");
        }
    }
    if (warningEl) {
        const warn = data && typeof data.fallback_warning === "string" ? data.fallback_warning : "";
        warningEl.textContent = warn;
        warningEl.hidden = !warn;
    }
    if (certsEl) {
        const list = data && Array.isArray(data.certificates) ? data.certificates : [];
        if (list.length === 0) {
            certsEl.innerHTML = "";
        } else {
            certsEl.innerHTML = list.map((c, idx) => {
                const subj = esc(c.subject || "(unknown subject)");
                const exp = c.not_after ? " — " + esc(c.not_after) : "";
                return `<div>${idx + 1}. <code>${subj}</code>${exp}</div>`;
            }).join("");
        }
    }
}

async function loadSslCaConfig() {
    try {
        const data = await api("GET", "/config/ssl-ca");
        renderSslCaStatus(data || {});
    } catch (_) {
        // Ignore if user lacks root permission or endpoint unavailable.
    }
}

const sslCaModeEl = document.getElementById("cfg-ssl-ca-mode");
if (sslCaModeEl) {
    sslCaModeEl.addEventListener("change", () => {
        const replaceWarnEl = document.getElementById("cfg-ssl-ca-replace-warning");
        if (replaceWarnEl) replaceWarnEl.hidden = sslCaModeEl.value !== "replace";
    });
}

const btnImportSslCa = document.getElementById("btn-import-ssl-ca");
const fileImportSslCa = document.getElementById("cfg-ssl-ca-file");
if (btnImportSslCa && fileImportSslCa) {
    btnImportSslCa.addEventListener("click", () => {
        fileImportSslCa.value = "";
        fileImportSslCa.click();
    });
    fileImportSslCa.addEventListener("change", () => {
        const file = fileImportSslCa.files && fileImportSslCa.files[0];
        if (!file) return;
        const reader = new FileReader();
        reader.onload = () => {
            const pemEl = document.getElementById("cfg-ssl-ca-pem");
            if (pemEl) {
                const existing = String(pemEl.value || "").trim();
                const incoming = String(reader.result || "").trim();
                pemEl.value = existing ? (existing + "\n" + incoming) : incoming;
            }
        };
        reader.readAsText(file);
    });
}

const btnSaveSslCa = document.getElementById("btn-save-ssl-ca");
if (btnSaveSslCa) {
    btnSaveSslCa.addEventListener("click", async () => {
        const modeEl = document.getElementById("cfg-ssl-ca-mode");
        const pemEl = document.getElementById("cfg-ssl-ca-pem");
        const mode = modeEl ? modeEl.value : "builtin";
        const pem = pemEl ? String(pemEl.value || "") : "";
        btnSaveSslCa.disabled = true;
        try {
            const data = await api("PUT", "/config/ssl-ca", { mode, pem });
            renderSslCaStatus(data || {});
            showToast(LuanI18n.t("SSL CA certificates saved"));
        } catch (error) {
            showToast(LuanI18n.t("Unable to save SSL CA certificates") + ": " + error.message);
        } finally {
            btnSaveSslCa.disabled = false;
        }
    });
}

const btnResetSslCa = document.getElementById("btn-reset-ssl-ca");
if (btnResetSslCa) {
    btnResetSslCa.addEventListener("click", async () => {
        if (!await confirmModal(LuanI18n.t("Reset SSL CA settings to built-in bundle and delete custom certificates?"))) {
            return;
        }
        btnResetSslCa.disabled = true;
        try {
            const data = await api("DELETE", "/config/ssl-ca");
            renderSslCaStatus(data || {});
            showToast(LuanI18n.t("SSL CA certificates reset to built-in"));
        } catch (error) {
            showToast(LuanI18n.t("Unable to reset SSL CA certificates") + ": " + error.message);
        } finally {
            btnResetSslCa.disabled = false;
        }
    });
}

document.getElementById("btn-save-background-process").addEventListener("click", async () => {
    const button = document.getElementById("btn-save-background-process");
    const background_process = {};
    for (const input of document.querySelectorAll("[data-background-key]")) {
        const value = Number(input.value);
        if (!input.checkValidity() || !Number.isSafeInteger(value)) {
            input.reportValidity();
            input.focus();
            showToast(LuanI18n.t("Background limits must be integers within the displayed ranges."));
            return;
        }
        background_process[input.dataset.backgroundKey] = value;
    }
    button.disabled = true;
    try {
        await api("PUT", "/config", { background_process });
        showToast(LuanI18n.t("Background limits saved"));
    } catch (error) {
        showToast(LuanI18n.t("Unable to save background limits."));
    } finally {
        button.disabled = false;
    }
});

function fmtCount(n) {
    n = Number(n) || 0;
    if (n >= 1e12) return (n / 1e12).toFixed(1) + "T";
    if (n >= 1e9) return (n / 1e9).toFixed(1) + "G";
    if (n >= 1e6) return (n / 1e6).toFixed(1) + "M";
    if (n >= 1e3) return (n / 1e3).toFixed(1) + "K";
    return String(n);
}

document.getElementById("btn-clear-instruction-usage").onclick = async () => {
    if (!confirm("Clear all user instruction usage data?")) return;
    try {
        await api("DELETE", "/instruction-usage");
        showToast("Instruction usage cleared");
        loadSandboxUsage();
    } catch (e) { showToast("Failed: " + (e.message || "unknown")); }
};

async function loadSandboxUsage() {
    const users = await api("GET", "/users");
    const container = document.getElementById("sandbox-usage-list");
    if (!users || users.length === 0) { container.innerHTML = "<p class='hint'>No users</p>"; return; }
    users.sort((a, b) => (b.instruction_count || 0) - (a.instruction_count || 0));
    const max = users[0].instruction_count || 1;
    const rows = users.map(u => {
        const count = u.instruction_count || 0;
        const pct = Math.max(count / max * 100, 0.5);
        return `<div class="usage-user-row" data-uid="${u.id}" style="cursor:pointer;padding:6px 0;border-bottom:1px solid #eee">
            <div style="display:flex;align-items:center;gap:10px">
                <span style="width:16px;font-size:10px;color:#888;transition:transform .15s" class="usage-chevron">&#9654;</span>
                <span style="width:100px;font-weight:500;font-size:13px">${esc(u.username)}</span>
                <div style="flex:1;height:20px;background:#f0f0f0;border-radius:3px;overflow:hidden">
                    <div style="width:${pct}%;height:100%;background:#89b4fa;border-radius:3px"></div>
                </div>
                <span style="min-width:60px;text-align:right;font-size:12px;color:#555;font-weight:600">${fmtCount(count)}</span>
            </div>
            <div class="usage-slug-detail" style="display:none;padding:4px 0 0 26px"></div>
        </div>`;
    }).join("");
    container.innerHTML = rows;
    container.querySelectorAll(".usage-user-row").forEach(row => {
        row.onclick = async () => {
            const detail = row.querySelector(".usage-slug-detail");
            const chevron = row.querySelector(".usage-chevron");
            if (detail.style.display !== "none") {
                detail.style.display = "none";
                chevron.style.transform = "";
                return;
            }
            chevron.style.transform = "rotate(90deg)";
            detail.style.display = "block";
            detail.innerHTML = "<span class='hint' style='font-size:12px'>Loading...</span>";
            const uid = row.dataset.uid;
            try {
                const slugs = await api("GET", "/slug-usage/" + uid);
                if (!slugs || slugs.length === 0) {
                    detail.innerHTML = "<span class='hint' style='font-size:12px'>No per-site data</span>";
                    return;
                }
                const smax = slugs[0].instruction_count || 1;
                detail.innerHTML = slugs.map(s => {
                    const spct = Math.max(s.instruction_count / smax * 100, 0.5);
                    return `<div style="display:flex;align-items:center;gap:8px;padding:2px 0">
                        <span style="width:120px;font-size:12px;color:#333;font-family:monospace">${esc(s.slug)}</span>
                        <div style="flex:1;height:14px;background:#f0f0f0;border-radius:3px;overflow:hidden">
                            <div style="width:${spct}%;height:100%;background:#a6e3a1;border-radius:3px"></div>
                        </div>
                        <span style="min-width:50px;text-align:right;font-size:11px;color:#555">${fmtCount(s.instruction_count)}</span>
                    </div>`;
                }).join("");
            } catch (e) {
                detail.innerHTML = "<span style='color:red;font-size:12px'>Failed to load</span>";
            }
        };
    });
}

function fmtBytes(b) {
    if (b < 1024) return b + " B";
    if (b < 1048576) return (b / 1024).toFixed(1) + " KB";
    return (b / 1048576).toFixed(1) + " MB";
}

let providerEditIndex = null;
let providerEditDraftId = "";

function genProviderId() {
    const b = new Uint8Array(16);
    (crypto || window.crypto).getRandomValues(b);
    return Array.from(b, x => x.toString(16).padStart(2, "0")).join("");
}
let providerEditTarget = "global";

function renderUserProviderCards(providers) {
    userProviders = providers || [];
    const container = document.getElementById("user-providers-list");
    if (userProviders.length === 0) {
        container.innerHTML = '<p class="hint">' + esc(tr("No personal providers configured.")) + '</p>';
        return;
    }
    const badgeClass = {openai: "badge-openai", "grok-console": "badge-openai", glm: "badge-openai", anthropic: "badge-anthropic", gemini: "badge-gemini", sap_ai_core: "badge-sap", provider_group: "badge-group"};
    const typeLabel = {openai: "OpenAI", "openai-responses": "OpenAI Responses", "grok-console": "Grok Console", glm: "GLM", "github-copilot": "GitHub Copilot", anthropic: "Anthropic", gemini: "Gemini", sap_ai_core: "SAP AI Core", provider_group: "Group"};
    container.innerHTML = userProviders.map((p, i) => {
        let host = "";
        try { host = new URL(p.base_url).hostname; } catch(e) {}
        const disabled = p.disabled ? " disabled" : "";
        const modsU = Array.isArray(p.modalities) ? p.modalities : null;
        const modBadgeU = modsU && modsU.length
            ? `<span class="provider-card-model">${esc(modsU.join("+"))}</span>` : "";
        const detail = p.type === "provider_group"
            ? `<span class="provider-card-model">${(p.providers||[]).length} ${tr("members")}</span>`
            : `${p.model ? `<span class="provider-card-model">${esc(p.model)}</span>` : ''}${modBadgeU}${host ? `<span class="provider-card-url">${esc(host)}</span>` : ''}`;
        return `<div class="ai-provider-card${disabled}" data-index="${i}" onclick="openUserProviderDialog(${i})">
            <div class="provider-card-header">
                <span class="provider-card-name">${esc(p.name || tr("Untitled"))}</span>
                <span class="provider-type-badge ${badgeClass[p.type] || ''}">${typeLabel[p.type] || p.type}</span>
            </div>
            <div class="provider-card-details">${detail}</div>
            <button class="provider-dup-btn" onclick="event.stopPropagation(); duplicateUserProvider(${i})" title="${tr("Duplicate")}">&#9851;</button>
            <button class="provider-toggle-btn" onclick="event.stopPropagation(); toggleUserProvider(${i})" title="${p.disabled ? tr("Enable") : tr("Disable")}">${p.disabled ? '&#9654;' : '&#9646;&#9646;'}</button>
            <button class="provider-remove-btn" onclick="event.stopPropagation(); removeUserProvider(${i})" title="${tr("Remove")}">&times;</button>
        </div>`;
    }).join("");
}

function openUserProviderDialog(index) {
    providerEditTarget = "user";
    openProviderDialog(index, userProviders);
}

async function toggleUserProvider(index) {
    userProviders[index].disabled = !userProviders[index].disabled;
    renderUserProviderCards(userProviders);
    await api("PUT", "/user/prefs", {ai_providers: userProviders});
    showToast(userProviders[index].disabled ? "Provider disabled" : "Provider enabled");
    loadProviderSelect(await api("GET", "/config"));
}

async function removeUserProvider(index) {
    if (!await confirmModal("Remove this provider?")) return;
    userProviders.splice(index, 1);
    renderUserProviderCards(userProviders);
    await api("PUT", "/user/prefs", {ai_providers: userProviders});
    showToast("Provider removed");
    loadProviderSelect(await api("GET", "/config"));
}

function renderProviderCards(providers) {
    aiProviders = providers || [];
    const container = document.getElementById("ai-providers-list");
    if (aiProviders.length === 0) {
        container.innerHTML = '<p class="hint">' + esc(tr("No providers configured.")) + '</p>';
        return;
    }
    const badgeClass = {openai: "badge-openai", "grok-console": "badge-openai", glm: "badge-openai", anthropic: "badge-anthropic", gemini: "badge-gemini", sap_ai_core: "badge-sap", provider_group: "badge-group"};
    const typeLabel = {openai: "OpenAI", "openai-responses": "OpenAI Responses", "grok-console": "Grok Console", glm: "GLM", "github-copilot": "GitHub Copilot", anthropic: "Anthropic", gemini: "Gemini", sap_ai_core: "SAP AI Core", provider_group: "Group"};
    container.innerHTML = aiProviders.map((p, i) => {
        let host = "";
        try { host = new URL(p.base_url).hostname; } catch(e) {}
        const disabled = p.disabled ? " disabled" : "";
        const mods = Array.isArray(p.modalities) ? p.modalities : null;
        const modBadge = mods && mods.length
            ? `<span class="provider-card-modality">${esc(mods.join("+"))}</span>`
            : "";
        const detail = p.type === "provider_group"
            ? `<span class="provider-card-model">${(p.providers||[]).length} ${tr("members")}</span>`
            : `${p.model ? `<span class="provider-card-model" title="${esc(p.model)}">${esc(p.model)}</span>` : ''}${modBadge}${host ? `<span class="provider-card-url" title="${esc(host)}">${esc(host)}</span>` : ''}`;
        return `<div class="ai-provider-card${disabled}" data-index="${i}" onclick="openProviderDialog(${i})">
            <div class="provider-card-header">
                <span class="provider-card-name">${esc(p.name || tr("Untitled"))}</span>
                <span class="provider-type-badge ${badgeClass[p.type] || ''}">${typeLabel[p.type] || p.type}</span>
            </div>
            <div class="provider-card-details">${detail}</div>
            <button class="provider-dup-btn" onclick="event.stopPropagation(); duplicateProvider(${i})" title="${tr("Duplicate")}">&#9851;</button>
            <button class="provider-toggle-btn" onclick="event.stopPropagation(); toggleProvider(${i})" title="${p.disabled ? tr("Enable") : tr("Disable")}">${p.disabled ? '&#9654;' : '&#9646;&#9646;'}</button>
            <button class="provider-remove-btn" onclick="event.stopPropagation(); removeProvider(${i})" title="${tr("Remove")}">&times;</button>
        </div>`;
    }).join("");
}

function toggleSensitiveInput(inputId, button) {
    const input = document.getElementById(inputId);
    if (!input || !button) return;
    const showing = input.type === "text";
    input.type = showing ? "password" : "text";
    button.setAttribute("aria-pressed", showing ? "false" : "true");
    const action = showing ? "Show" : "Hide";
    const label = inputId === "prov-gemini-header-value" ? tr(`${action} Gemini header value`)
        : `${action} ${inputId === "prov-api-key" ? "API key" : "client secret"}`;
    button.setAttribute("aria-label", label);
    button.title = label;
}

function resetSensitiveInput(inputId) {
    const input = document.getElementById(inputId);
    const button = document.querySelector(`[data-sensitive-target="${inputId}"]`);
    if (input) input.type = "password";
    if (button) {
        button.setAttribute("aria-pressed", "false");
        const label = inputId === "prov-gemini-header-value" ? tr("Show Gemini header value")
            : `Show ${inputId === "prov-api-key" ? "API key" : "client secret"}`;
        button.setAttribute("aria-label", label);
        button.title = label;
    }
}

function openProviderDialog(index, sourceList) {
    ++copilotEditorGeneration;
    stopCopilotPolling();
    const copilotLoginButton = document.getElementById("btn-copilot-login");
    if (copilotLoginButton) {
        copilotLoginButton.disabled = false;
        copilotLoginButton.classList.remove("is-loading");
    }
    document.querySelectorAll("#dialog-provider .inline-alert").forEach(el => el.remove());
    if (!sourceList) { providerEditTarget = "global"; sourceList = aiProviders; }
    providerEditIndex = (index !== undefined && index !== null) ? index : null;
    const isNew = providerEditIndex === null;
    const p = isNew ? {name:"", type:"openai", api_key:"", model:"", base_url:"", context_length:"", max_tokens:""} : sourceList[providerEditIndex];
    providerEditDraftId = isNew ? genProviderId() : (p.id || genProviderId());

    document.getElementById("provider-dialog-title").textContent = isNew ? tr("New Provider") : tr("Edit Provider");
    resetSensitiveInput("prov-api-key");
    resetSensitiveInput("prov-client-secret");
    resetSensitiveInput("prov-gemini-header-value");
    document.getElementById("prov-name").value = p.name || "";
    document.getElementById("prov-type").value = p.type || "openai";
    document.getElementById("prov-api-key").value = p.api_key || "";
    document.getElementById("prov-gemini-header-name").value = p.gemini_header_name || "";
    document.getElementById("prov-gemini-header-value").value = p.gemini_header_value || "";
    const slots = p.models || {};
    document.getElementById("prov-model").value = slots.text || p.model || "";
    document.getElementById("prov-model-image").value = slots.image || "";
    document.getElementById("prov-model-video").value = slots.video || "";
    document.getElementById("prov-base-url").value = p.base_url || "";
    const trCm = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
    document.getElementById("prov-custom-model-status").textContent = Array.isArray(p.custom_models)
        ? `${p.custom_models.length} ${trCm("cached model(s)")}` : "";
    const configuredMaxTokens = Number(p.max_tokens) || 0;
    const configuredContextLength = Number(p.context_length) || 0;
    document.getElementById("prov-context").value = configuredContextLength > 0 ? configuredContextLength : "";
    document.getElementById("prov-input-context").value = configuredContextLength > 0
        ? Math.max(1, configuredContextLength - configuredMaxTokens) : "";
    document.getElementById("prov-max-tokens").value = p.max_tokens || "";
    const legacyPromptCacheTtl = p.opts && p.opts.prompt_cache_ttl;
    const promptCacheTtl = p.prompt_cache_ttl != null ? p.prompt_cache_ttl : legacyPromptCacheTtl;
    document.getElementById("prov-prompt-cache-ttl").value = promptCacheTtl != null ? promptCacheTtl : "";
    document.getElementById("prov-max-items").value = p.max_items || "";
    const hdrs = p.headers || {};
    document.getElementById("prov-headers").value = Object.entries(hdrs).map(([k,v]) => k + ": " + v).join("\n");
    const opts = p.opts ? {...p.opts} : {};
    let mtKey = opts.max_tokens_key || "";
    if (!mtKey && p.type === "glm") mtKey = "max_tokens";
    const reasoningEffort = opts.reasoning_effort || "";
    const summarySelect = document.getElementById("prov-reasoning-summary");
    summarySelect.querySelectorAll("option[data-custom]").forEach(option => option.remove());
    const reasoningSummary = typeof opts.reasoning?.summary === "string" ? opts.reasoning.summary : "";
    if (reasoningSummary && !Array.from(summarySelect.options).some(option => option.value === reasoningSummary)) {
        const option = new Option(reasoningSummary, reasoningSummary);
        option.dataset.custom = "true";
        summarySelect.add(option);
    }
    summarySelect.value = reasoningSummary;
    // Copy before removing a dedicated field from the JSON editor.
    const summarySupported = p.type === "openai-responses" || p.type === "grok-console"
        || (p.type === "github-copilot" && (p.copilot_api_mode || "responses") === "responses");
    if (reasoningSummary && summarySupported) {
        opts.reasoning = {...opts.reasoning};
        delete opts.reasoning.summary;
        if (!Object.keys(opts.reasoning).length) delete opts.reasoning;
    }
    delete opts.max_tokens_key;
    delete opts.reasoning_effort;
    delete opts.prompt_cache_ttl;
    const displayOpts = Object.keys(opts).length > 0 ? JSON.stringify(opts, null, 2) : "";
    document.getElementById("prov-opts").value = displayOpts;
    document.getElementById("prov-max-tokens-key").value = mtKey;
    document.getElementById("prov-reasoning-effort").value = reasoningEffort;
    document.getElementById("prov-copilot-api").value = p.copilot_api_mode || "responses";
    document.getElementById("prov-auth-url").value = p.auth_url || "";
    document.getElementById("prov-client-id").value = p.client_id || "";
    document.getElementById("prov-client-secret").value = p.client_secret || "";
    document.getElementById("prov-resource-group").value = p.resource_group || "default";
    document.getElementById("prov-sap-api-mode").value = p.api_mode || "deployment";
    document.getElementById("prov-orchestration-url").value = p.orchestration_url || "";
    document.getElementById("prov-orchestration-config").value = p.orchestration_config
        ? JSON.stringify(p.orchestration_config, null, 2) : "";
    document.getElementById("prov-orchestration-placeholders").value = p.orchestration_placeholders
        ? JSON.stringify(p.orchestration_placeholders, null, 2) : "";


    // SAP deployments are now internal: seeded from the saved provider, and
    // refreshed via the standard "Fetch" button (fetchModels writes this too).
    window._provFetchedDeployments = p.deployments ? {...p.deployments} : null;
    window._groupMembers = p.providers ? [...p.providers] : [];
    // Fresh dialog: clear shared /v1/models cache so stale lists don't leak.
    window._provFetchedModels = Array.isArray(p.custom_models) ? [...p.custom_models] : null;
    window._provModelMap = null;
    updateProviderDialogFields();
    updateProviderHints();
    switchModalityTab("text");
    clearModalityResults();
    clearProviderValidation();

    const providerDialog = document.getElementById("dialog-provider");
    providerDialog.showModal();
    if (window.LuanI18n && typeof LuanI18n.t === "function") {
        const reasoningLabels = {
            "none": "No additional reasoning",
            "minimal": "Minimum reasoning",
            "low": "Low reasoning",
            "medium": "Medium reasoning",
            "high": "High reasoning",
            "xhigh": "Very high reasoning",
            "max": "Maximum reasoning",
        };
        const reasoningSelect = document.getElementById("prov-reasoning-effort");
        if (reasoningSelect) Array.from(reasoningSelect.options).forEach(option => {
            const key = reasoningLabels[option.value];
            if (key) option.textContent = LuanI18n.t(key);
        });
    }
}

// Which modality adapters the provider type actually implements.
// glm / grok-console / openai / openai-responses expose generate_image + generate_video.
function providerTypeMediaCaps(type) {
    if (type === "glm" || type === "grok-console" || type === "openai" || type === "openai-responses") {
        return { text: true, image: true, video: true };
    }
    // Chat-only (and groups/SAP use other UI paths)
    return { text: true, image: false, video: false };
}

function updateModalityTabsForType(type) {
    const caps = providerTypeMediaCaps(type);
    const multi = caps.image || caps.video;
    const tabsBar = document.getElementById("prov-modality-tabs");
    if (tabsBar) {
        // Hide the whole tab strip when only text is available
        tabsBar.classList.toggle("hidden", !multi);
    }
    document.querySelectorAll(".prov-mod-tab").forEach(t => {
        const m = t.dataset.modality;
        const allowed = caps[m] === true;
        t.classList.toggle("hidden", !allowed);
        if (!allowed) t.classList.remove("active");
    });
    document.querySelectorAll(".prov-mod-panel").forEach(p => {
        const m = p.dataset.modality;
        const allowed = caps[m] === true;
        if (!allowed) {
            p.classList.remove("active");
            p.classList.add("hidden");
        } else {
            p.classList.remove("hidden");
        }
    });
    // Drop image/video models when type cannot run them (avoid saving fake modalities)
    if (!caps.image) {
        const img = document.getElementById("prov-model-image");
        if (img) img.value = "";
        const r = document.getElementById("prov-result-image");
        if (r) r.innerHTML = "";
    }
    if (!caps.video) {
        const vid = document.getElementById("prov-model-video");
        if (vid) vid.value = "";
        const r = document.getElementById("prov-result-video");
        if (r) r.innerHTML = "";
    }
    // Ensure an allowed tab is active / panels match caps
    const active = document.querySelector(".prov-mod-tab.active:not(.hidden)");
    switchModalityTab(active ? active.dataset.modality : "text");
}

function switchModalityTab(modality) {
    modality = modality || "text";
    const type = document.getElementById("prov-type").value;
    const caps = providerTypeMediaCaps(type);
    if (!caps[modality]) modality = "text";

    document.querySelectorAll(".prov-mod-tab").forEach(t => {
        const allowed = caps[t.dataset.modality] === true;
        t.classList.toggle("hidden", !allowed);
        t.classList.toggle("active", allowed && t.dataset.modality === modality);
    });
    document.querySelectorAll(".prov-mod-panel").forEach(p => {
        const allowed = caps[p.dataset.modality] === true;
        p.classList.toggle("hidden", !allowed);
        p.classList.toggle("active", allowed && p.dataset.modality === modality);
    });
    // Fill type-specific defaults when opening image/video tab empty
    if (type === "glm") {
        if (modality === "image" && !document.getElementById("prov-model-image").value.trim()) {
            document.getElementById("prov-model-image").value = "cogview-3-plus";
        }
        if (modality === "video" && !document.getElementById("prov-model-video").value.trim()) {
            document.getElementById("prov-model-video").value = "cogvideox-2";
        }
    } else if (type === "grok-console") {
        if (modality === "image" && !document.getElementById("prov-model-image").value.trim()) {
            document.getElementById("prov-model-image").value = "grok-imagine-image";
        }
        if (modality === "video" && !document.getElementById("prov-model-video").value.trim()) {
            document.getElementById("prov-model-video").value = "grok-imagine-video";
        }
    } else if (type === "openai" || type === "openai-responses") {
        if (modality === "image" && !document.getElementById("prov-model-image").value.trim()) {
            document.getElementById("prov-model-image").value = "gpt-image-1";
        }
        if (modality === "video" && !document.getElementById("prov-model-video").value.trim()) {
            document.getElementById("prov-model-video").value = "sora-2";
        }
    }
}

function clearModalityResults() {
    ["prov-result-text", "prov-result-image", "prov-result-video"].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.innerHTML = "";
    });
}

function providerDefaults(type) {
    // [base_url, context_length, max_tokens]
    const d = {
        "openai":           {url: "https://api.openai.com/v1",                                ctx: 272000, max: 128000},
        "openai-responses": {url: "https://api.openai.com/v1",                                ctx: 272000, max: 128000},
        "grok-console":     {url: "https://console.x.ai/v1",                                 ctx: 272000, max: 128000},
        "glm":              {url: "https://open.bigmodel.cn/api/paas/v4",                      ctx: 272000, max: 128000},
        "github-copilot":   {url: "https://api.githubcopilot.com",                            ctx: 272000, max: 128000},
        "anthropic":        {url: "https://api.anthropic.com",                                ctx: 272000, max: 128000},
        "gemini":           {url: "https://generativelanguage.googleapis.com",                ctx: 272000, max: 128000},
        "sap_ai_core":      {url: "",                                                         ctx: 272000, max: 128000},
    };
    return d[type] || d["openai"];
}

function providerSupportsReasoningSummary() {
    const type = document.getElementById("prov-type").value;
    return type === "openai-responses" || type === "grok-console"
        || (type === "github-copilot"
            && document.getElementById("prov-copilot-api").value === "responses");
}

function applyProviderReasoningSummary(provider) {
    if (!providerSupportsReasoningSummary()) return;
    const summary = document.getElementById("prov-reasoning-summary").value;
    if (summary) {
        if (!provider.opts) provider.opts = {};
        const reasoning = provider.opts.reasoning;
        provider.opts.reasoning = reasoning && typeof reasoning === "object" && !Array.isArray(reasoning)
            ? {...reasoning, summary} : {summary};
    } else if (provider.opts?.reasoning && typeof provider.opts.reasoning === "object"
        && !Array.isArray(provider.opts.reasoning)) {
        delete provider.opts.reasoning.summary;
        if (!Object.keys(provider.opts.reasoning).length) delete provider.opts.reasoning;
    }
}

function providerReasoningOptions(type, isSapClaude) {
    if (type === "gemini") {
        return [
            {value: "minimal", label: "Minimum reasoning"},
            {value: "low", label: "Low reasoning"},
            {value: "medium", label: "Medium reasoning"},
            {value: "high", label: "High reasoning"},
            {value: "xhigh", label: "Very high reasoning"},
        ];
    }
    if (type === "openai" || type === "openai-responses" || type === "grok-console"
        || type === "github-copilot" || (type === "sap_ai_core" && !isSapClaude)) {
        return [
            {value: "none", label: "No additional reasoning"},
            {value: "minimal", label: "Minimum reasoning"},
            {value: "low", label: "Low reasoning"},
            {value: "medium", label: "Medium reasoning"},
            {value: "high", label: "High reasoning"},
            {value: "xhigh", label: "Very high reasoning"},
            {value: "max", label: "Maximum reasoning"},
        ];
    }
    return [];
}

function updateProviderReasoningOptions(type, isSapClaude) {
    const select = document.getElementById("prov-reasoning-effort");
    if (!select) return;
    const current = select.value;
    const options = [{value: "", label: "Auto"}, ...providerReasoningOptions(type, isSapClaude)];
    select.replaceChildren(...options.map(option => {
        const node = new Option(option.label, option.value);
        if (window.LuanI18n && typeof LuanI18n.t === "function") {
            node.textContent = LuanI18n.t(option.label);
        }
        return node;
    }));
    select.value = options.some(option => option.value === current) ? current : "";
    select.dataset.unsupportedForModel = options.some(option => option.value === current)
        ? "false" : "true";
}

function updateProviderDialogFields(typeChanged) {
    const type = document.getElementById("prov-type").value;
    const isSAP = type === "sap_ai_core";
    const isGroup = type === "provider_group";
    const isCopilot = type === "github-copilot";
    const geminiAuthLabel = document.getElementById("prov-gemini-auth-label");
    if (geminiAuthLabel) geminiAuthLabel.classList.toggle("hidden", type !== "gemini");
    document.getElementById("prov-auth-standard").classList.toggle("hidden", isSAP || isGroup || isCopilot);
    document.getElementById("prov-auth-sap").classList.toggle("hidden", !isSAP);
    document.getElementById("prov-auth-copilot").classList.toggle("hidden", !isCopilot);
    document.getElementById("prov-model-section").classList.toggle("hidden", isGroup);
    const modelLabel = document.getElementById("prov-model-label");
    if (modelLabel) modelLabel.classList.toggle("hidden", isGroup);
    // Hide dropdowns until Fetch; keep shared last list if already fetched this dialog.
    document.querySelectorAll(".prov-model-select").forEach(sel => {
        if (!window._provFetchedModels || !window._provFetchedModels.length) {
            sel.classList.add("hidden");
            sel.innerHTML = "";
        }
    });
    // SAP Fetch lists deployments from the API base URL. In orchestration mode it
    // also detects and stores the concrete deploymentUrl without changing base_url.
    const sapApiMode = document.getElementById("prov-sap-api-mode")?.value || "deployment";
    document.querySelectorAll(".btn-fetch-models").forEach(btn => {
        btn.classList.toggle("hidden", isGroup);
    });
    const orchVisible = isSAP && sapApiMode === "orchestration";
    const orchUrlLabel = document.getElementById("prov-orchestration-url-label");
    if (orchUrlLabel) orchUrlLabel.classList.toggle("hidden", !orchVisible);
    const orchLabel = document.getElementById("prov-orchestration-config-label");
    const placeholderLabel = document.getElementById("prov-orchestration-placeholders-label");
    if (orchLabel) orchLabel.classList.toggle("hidden", !orchVisible);
    if (placeholderLabel) placeholderLabel.classList.toggle("hidden", !orchVisible);
    const modalityTabs = document.getElementById("prov-modality-tabs");
    if (modalityTabs) modalityTabs.classList.toggle("hidden", isSAP || isGroup);
    const reasoningRow = document.getElementById("prov-reasoning-effort").closest(".provider-row");
    const sapModel = document.getElementById("prov-model").value.trim().toLowerCase();
    const isSapClaude = isSAP && (sapModel.startsWith("anthropic--") || sapModel.startsWith("claude-"));
    const reasoningOptions = providerReasoningOptions(type, isSapClaude);
    updateProviderReasoningOptions(type, isSapClaude);
    reasoningRow.classList.toggle("hidden", isGroup || reasoningOptions.length === 0);
    const reasoningSelect = document.getElementById("prov-reasoning-effort");
    if (reasoningSelect && reasoningOptions.length === 0) reasoningSelect.value = "";
    const summarySelect = document.getElementById("prov-reasoning-summary");
    const summarySupported = providerSupportsReasoningSummary();
    summarySelect.disabled = !summarySupported;
    document.getElementById("prov-reasoning-summary-label").classList.toggle("hidden", !summarySupported);
    document.getElementById("prov-group-section").classList.toggle("hidden", !isGroup);
    if (!isGroup) {
        const def = providerDefaults(type);
        const urlInput = document.getElementById("prov-base-url");
        const cur = urlInput.value.trim();
        // Auto-fill defaults only when: field is empty, OR user just switched type
        // and the current value is still another type's stock default.
        const isAnotherDefault = typeChanged && cur !== "" && cur !== def.url && Object.values({
            "openai":           "https://api.openai.com/v1",
            "openai-responses": "https://api.openai.com/v1",
            "grok-console":     "https://console.x.ai/v1",
            "glm":              "https://open.bigmodel.cn/api/paas/v4",
            "github-copilot":   "https://api.githubcopilot.com",
            "anthropic":        "https://api.anthropic.com",
            "gemini":           "https://generativelanguage.googleapis.com",
        }).includes(cur);
        if ((cur === "" || isAnotherDefault) && def.url) urlInput.value = def.url;
        const ctxInput = document.getElementById("prov-context");
        if (!ctxInput.value.trim()) ctxInput.value = def.ctx;
        const maxInput = document.getElementById("prov-max-tokens");
        if (!maxInput.value.trim()) maxInput.value = def.max;
        const inputCtx = document.getElementById("prov-input-context");
        if (inputCtx && !inputCtx.value.trim()) {
            inputCtx.value = Math.max(1, Number(ctxInput.value) - Number(maxInput.value));
        }
        if (typeChanged && type === "glm") {
            const mtKey = document.getElementById("prov-max-tokens-key");
            if (mtKey && !mtKey.value) mtKey.value = "max_tokens";
            const modelIn = document.getElementById("prov-model");
            if (modelIn && !modelIn.value.trim()) modelIn.value = "glm-4-flash";
        }
    }
    if (isGroup) renderGroupMemberPicker();
    if (isCopilot) refreshCopilotStatus();
    updateProviderHints();
    // Show image/video tabs only for types that implement media adapters.
    if (!isGroup && !isSAP) {
        updateModalityTabsForType(type);
    }
}

function updateProviderHints() {
    const type = document.getElementById("prov-type").value;
    const hints = {
        openai: {key: "sk-...", model: "gpt-4o", url: "https://api.openai.com/v1"},
        glm: {key: "hex.secret", model: "glm-4-flash", url: "https://open.bigmodel.cn/api/paas/v4"},
        anthropic: {key: "sk-ant-...", model: "claude-sonnet-4-20250514", url: "https://api.anthropic.com"},
        gemini: {key: "AIza...", model: "gemini-2.0-flash", url: "https://generativelanguage.googleapis.com"},
        sap_ai_core: {model: "gpt-4o or anthropic--claude-3.5-sonnet", url: "https://api.ai.prod.us-east-1.aws.ml.hana.ondemand.com"},
        "github-copilot": {model: "gpt-4o", url: "https://api.githubcopilot.com"},
    };
    const h = hints[type] || hints.openai;
    if (h.key) document.getElementById("prov-api-key").placeholder = h.key;
    document.getElementById("prov-model").placeholder = h.model;
    document.getElementById("prov-base-url").placeholder = h.url;
}

function renderGroupMemberPicker() {
    const container = document.getElementById("prov-group-list");
    const sourceList = providerEditTarget === "user" ? userProviders : aiProviders;
    const allProviders = sourceList.filter(p => p.type !== "provider_group");
    const currentName = document.getElementById("prov-name").value.trim();
    const selected = (window._groupMembers || []);
    const ordered = [...selected.filter(n => allProviders.some(p => p.name === n)),
                     ...allProviders.map(p => p.name).filter(n => !selected.includes(n) && n !== currentName)];
    container.innerHTML = ordered.map(name => {
        const checked = selected.includes(name) ? "checked" : "";
        const p = allProviders.find(x => x.name === name);
        const tl = {openai: "OpenAI", anthropic: "Anthropic", gemini: "Gemini", sap_ai_core: "SAP AI Core"};
        const meta = p ? (tl[p.type] || p.type) + (p.model ? ' · ' + p.model : '') : "";
        return `<label class="provider-check-item">
            <input type="checkbox" value="${esc(name)}" ${checked} onchange="updateGroupOrder()">
            <div class="provider-check-info">
                <span class="provider-check-name">${esc(name)}</span>
                <span class="provider-check-meta">${esc(meta)}</span>
                <span class="member-status" data-name="${esc(name)}"></span>
            </div>
            <span class="group-member-arrows">
                <button type="button" class="btn-arrow" onclick="event.preventDefault();moveGroupMember(this,-1)">&#9650;</button>
                <button type="button" class="btn-arrow" onclick="event.preventDefault();moveGroupMember(this,1)">&#9660;</button>
            </span>
        </label>`;
    }).join("");
}

function updateGroupOrder() {
    const checks = document.querySelectorAll("#prov-group-list input[type=checkbox]:checked");
    window._groupMembers = [...checks].map(c => c.value);
}

function moveGroupMember(btn, dir) {
    const item = btn.closest(".provider-check-item");
    const container = item.parentElement;
    const items = [...container.children];
    const idx = items.indexOf(item);
    const target = idx + dir;
    if (target < 0 || target >= items.length) return;
    if (dir === -1) container.insertBefore(item, items[target]);
    else container.insertBefore(items[target], item);
    updateGroupOrder();
}

// ---------------------------------------------------------------------------
// GitHub Copilot device-flow auth
// ---------------------------------------------------------------------------
let copilotPollTimer = null;
let copilotEditorGeneration = 0;
let copilotCleanup = Promise.resolve();
const copilotRequests = new Set();

function copilotEditorCurrent(generation, args) {
    const current = copilotCurrentArgs();
    return generation === copilotEditorGeneration
        && document.getElementById("dialog-provider").open
        && document.getElementById("prov-type").value === "github-copilot"
        && current.id === args.id && current.scope === args.scope && current.name === args.name;
}

function copilotFetch(url, options) {
    if (options.headers) options.headers["Content-Type"] = "application/json; charset=utf-8";
    const request = fetch(url, options);
    copilotRequests.add(request);
    request.then(() => copilotRequests.delete(request), () => copilotRequests.delete(request));
    return request;
}

function stopCopilotPolling() {
    if (copilotPollTimer) { clearTimeout(copilotPollTimer); copilotPollTimer = null; }
}

function renderCopilotStatus(s) {
    const statusEl = document.getElementById("copilot-auth-status");
    const pendingEl = document.getElementById("prov-auth-copilot") ? document.getElementById("copilot-auth-pending") : null;
    const loginBtn = document.getElementById("btn-copilot-login");
    const logoutBtn = document.getElementById("btn-copilot-logout");
    if (!statusEl) return;
    if (s.no_name) {
        statusEl.innerHTML = `<span class="copilot-off">Enter a provider Name above, then sign in</span>`;
        if (pendingEl) pendingEl.classList.add("hidden");
        if (loginBtn) { loginBtn.textContent = "Sign in to GitHub"; loginBtn.disabled = true; }
        if (logoutBtn) logoutBtn.classList.add("hidden");
        stopCopilotPolling();
        return;
    }
    if (loginBtn) loginBtn.disabled = false;
    if (s.device_authorized) {
        statusEl.innerHTML = `<span class="copilot-ok">● ${esc(LuanI18n.t("Authorized on GitHub"))}</span> · <span class="copilot-pending-save">${esc(LuanI18n.t("Click Save below to persist tokens"))}</span>`;
        if (pendingEl) pendingEl.classList.add("hidden");
        if (loginBtn) loginBtn.textContent = "Re-authorize";
        if (logoutBtn) logoutBtn.classList.add("hidden");
        stopCopilotPolling();
    } else if (s.authorized && !s.device_pending) {
        const tzOpts = currentUserTimezone ? {timeZone: currentUserTimezone} : undefined;
        const exp = s.token_expires_at ? new Date(s.token_expires_at * 1000).toLocaleTimeString(undefined, tzOpts) : "?";
        statusEl.innerHTML = `<span class="copilot-ok">● Signed in</span> · Copilot token ${s.has_token ? "ready (expires " + esc(exp) + ")" : "will refresh on first request"}`;
        if (pendingEl) pendingEl.classList.add("hidden");
        if (loginBtn) loginBtn.textContent = "Re-authorize";
        if (logoutBtn) logoutBtn.classList.remove("hidden");
        stopCopilotPolling();
    } else if (s.device_pending && s.user_code) {
        statusEl.innerHTML = `<span class="copilot-pending">● Awaiting authorization on GitHub…</span>`;
        if (pendingEl) {
            pendingEl.classList.remove("hidden");
            const link = document.getElementById("copilot-verify-link");
            link.textContent = s.verification_uri;
            link.href = s.verification_uri;
            document.getElementById("copilot-user-code").textContent = s.user_code;
        }
        if (loginBtn) loginBtn.textContent = "Restart login";
        if (logoutBtn) logoutBtn.classList.add("hidden");
    } else {
        statusEl.innerHTML = `<span class="copilot-off">○ Not signed in</span>`;
        if (pendingEl) pendingEl.classList.add("hidden");
        if (loginBtn) loginBtn.textContent = "Sign in to GitHub";
        if (logoutBtn) logoutBtn.classList.add("hidden");
        stopCopilotPolling();
    }
}

function copilotCurrentArgs() {
    const name = (document.getElementById("prov-name").value || "").trim();
    const scope = providerEditTarget === "user" ? "user" : "global";
    return { id: providerEditDraftId || "", name, scope };
}

async function refreshCopilotStatus() {
    const args = copilotCurrentArgs();
    const { id, name, scope } = args;
    const generation = copilotEditorGeneration;
    if (!id && !name) {
        renderCopilotStatus({ authorized: false, no_name: true });
        return;
    }
    try {
        const params = new URLSearchParams({ scope });
        if (id) params.set("provider_id", id);
        if (name) params.set("provider_name", name);
        await copilotCleanup;
        if (!copilotEditorCurrent(generation, args)) return;
        const res = await copilotFetch("/_api/copilot/status?" + params.toString(), {credentials: "same-origin"});
        if (!res.ok) return;
        const s = await res.json();
        if (!copilotEditorCurrent(generation, args)) return;
        renderCopilotStatus(s);
        if (s.device_pending && !s.device_authorized) schedulePoll((s.interval || 5) * 1000);
    } catch (e) { /* ignore */ }
}

function schedulePoll(ms) {
    stopCopilotPolling();
    copilotPollTimer = setTimeout(pollCopilotOnce, ms);
}

function renderCopilotQuota(data) {
    const el = document.getElementById("copilot-quota-status");
    if (!el) return;
    if (!data) { el.textContent = ""; return; }
    const snapshots = data.quota_snapshots && typeof data.quota_snapshots === "object"
        ? data.quota_snapshots : {};
    const parts = [];
    Object.entries(snapshots).forEach(([name, value]) => {
        if (!value || typeof value !== "object") return;
        const label = name.replace(/_/g, " ");
        const remaining = Number(value.remaining);
        const entitlement = Number(value.entitlement);
        const used = Number(value.used);
        if (value.unlimited === true) {
            parts.push(label + ": " + tr("unlimited"));
        } else if (Number.isFinite(remaining) && Number.isFinite(entitlement) && entitlement > 0) {
            parts.push(label + ": " + remaining.toLocaleString() + " / " + entitlement.toLocaleString() + " " + tr("remaining"));
        } else if (Number.isFinite(remaining)) {
            parts.push(label + ": " + remaining.toLocaleString() + " " + tr("remaining"));
        } else if (Number.isFinite(used)) {
            parts.push(label + ": " + used.toLocaleString() + " " + tr("used"));
        }
    });
    if (data.copilot_plan) parts.unshift(tr("Plan") + ": " + String(data.copilot_plan));
    el.textContent = parts.length ? parts.join(" · ") : tr("Quota response received; no displayable balance fields");
}

async function refreshCopilotQuota() {
    const args = copilotCurrentArgs();
    const { id, name, scope } = args;
    const btn = document.getElementById("btn-copilot-quota");
    const el = document.getElementById("copilot-quota-status");
    if (!id && !name) {
        if (el) el.textContent = tr("Enter a provider Name first");
        return;
    }
    if (btn) { btn.disabled = true; btn.classList.add("is-loading"); }
    if (el) el.textContent = tr("Refreshing Copilot quota…");
    try {
        const params = new URLSearchParams({ scope });
        if (id) params.set("provider_id", id);
        if (name) params.set("provider_name", name);
        const res = await copilotFetch("/_api/copilot/quota?" + params.toString(), {credentials: "same-origin"});
        const data = await res.json().catch(() => ({}));
        if (!res.ok) throw new Error(data.error || res.statusText);
        renderCopilotQuota(data);
    } catch (e) {
        if (el) el.textContent = tr("Quota refresh failed: ") + e.message;
    } finally {
        if (btn) { btn.disabled = false; btn.classList.remove("is-loading"); }
    }
}

async function pollCopilotOnce() {
    copilotPollTimer = null;
    const args = copilotCurrentArgs();
    const { id, name, scope } = args;
    const generation = copilotEditorGeneration;
    if (!copilotEditorCurrent(generation, args)) return;
    if (!id && !name) return;
    try {
        const res = await copilotFetch("/_api/copilot/poll", {
            method: "POST",
            credentials: "same-origin",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({ provider_id: id, provider_name: name, scope }),
        });
        const d = await res.json();
        if (!copilotEditorCurrent(generation, args)) return;
        if (d.status === "authorized") {
            await refreshCopilotStatus();
            if (copilotEditorCurrent(generation, args)) showToast("GitHub authorized; click Save to keep this account");
            return;
        }
        if (d.status === "pending") {
            schedulePoll(5000);
            return;
        }
        // denied / expired
        document.getElementById("copilot-poll-hint").textContent = "Login " + d.status;
        await refreshCopilotStatus();
    } catch (e) {
        if (copilotEditorCurrent(generation, args)) schedulePoll(5000);
    }
}

async function copilotLogin() {
    const args = copilotCurrentArgs();
    const { id, name, scope } = args;
    const generation = ++copilotEditorGeneration;
    stopCopilotPolling();
    await copilotCleanup;
    if (!copilotEditorCurrent(generation, args)) return;
    if (!name) { alert("Enter a provider Name first"); return; }
    const hintEl = document.getElementById("copilot-poll-hint");
    const btn = document.getElementById("btn-copilot-login");
    const origLabel = btn ? btn.textContent : "";
    if (btn) {
        btn.disabled = true;
        btn.classList.add("is-loading");
        btn.textContent = "Signing in…";
    }
    if (hintEl) hintEl.textContent = "Requesting device code…";
    try {
        const res = await copilotFetch("/_api/copilot/device_code", {
            method: "POST",
            credentials: "same-origin",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({ provider_id: id, provider_name: name, scope }),
        });
        if (!copilotEditorCurrent(generation, args)) return;
        if (!res.ok) {
            const e = await res.json().catch(() => ({}));
            alert("Device code failed: " + (e.error || res.statusText));
            return;
        }
        const d = await res.json();
        if (!copilotEditorCurrent(generation, args)) return;
        renderCopilotStatus({
            authorized: false,
            device_pending: true,
            user_code: d.user_code,
            verification_uri: d.verification_uri,
            interval: d.interval,
        });
        if (hintEl) hintEl.textContent = "Waiting for authorization…";
        schedulePoll((d.interval || 5) * 1000);
    } catch (e) {
        if (copilotEditorCurrent(generation, args)) alert("Request failed: " + e.message);
    } finally {
        if (btn && copilotEditorCurrent(generation, args)) {
            btn.disabled = false;
            btn.classList.remove("is-loading");
            btn.textContent = origLabel;
        }
    }
}

async function copilotLogout() {
    const { id, name, scope } = copilotCurrentArgs();
    if (!id && !name) return;
    if (!confirm("Sign out of GitHub Copilot? Existing tokens will be cleared.")) return;
    await fetch("/_api/copilot/logout", {
        method: "POST",
        credentials: "same-origin",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({ provider_id: id, provider_name: name, scope }),
    });
    stopCopilotPolling();
    await refreshCopilotStatus();
}

document.addEventListener("DOMContentLoaded", () => {
    installPanelLayoutObserver();
    const lb = document.getElementById("btn-copilot-login");
    const out = document.getElementById("btn-copilot-logout");
    const rf = document.getElementById("btn-copilot-refresh");
    const rq = document.getElementById("btn-copilot-quota");
    if (lb) lb.addEventListener("click", copilotLogin);
    if (out) out.addEventListener("click", copilotLogout);
    if (rf) rf.addEventListener("click", refreshCopilotStatus);
    if (rq) rq.addEventListener("click", refreshCopilotQuota);
    const copy = document.getElementById("btn-copilot-copy-code");
    if (copy) copy.addEventListener("click", async () => {
        const code = document.getElementById("copilot-user-code")?.textContent || "";
        if (!code || code === "----") return;
        try {
            await copyToClipboard(code);
            const orig = copy.textContent;
            copy.textContent = "Copied";
            setTimeout(() => { copy.textContent = orig; }, 1200);
        } catch (e) { /* ignore */ }
    });
    const dlg = document.getElementById("dialog-provider");
    if (dlg) dlg.addEventListener("close", stopCopilotPolling);
    const nameEl = document.getElementById("prov-name");
    if (nameEl) nameEl.addEventListener("change", () => {
        const type = document.getElementById("prov-type").value;
        if (type === "github-copilot") refreshCopilotStatus();
    });
});

function validateProvider(provider) {
    const errors = [];
    if (!provider.name) errors.push("Name is required");
    if (provider.type === "provider_group") {
        if (!provider.providers || provider.providers.length === 0) errors.push("At least one member is required");
    } else if (provider.type === "github-copilot") {
        if (!provider.model) errors.push("Model is required");
        if (!provider.max_tokens) errors.push("Max Tokens is required");
    } else {
        if (!provider.base_url) errors.push("Base URL is required");
        if (!provider.max_tokens) errors.push("Max Tokens is required");
        if (provider.type === "sap_ai_core") {
            if (!provider.auth_url) errors.push("Auth URL is required for SAP");
            if (!provider.client_id) errors.push("Client ID is required for SAP");
            if (!provider.client_secret) errors.push("Client Secret is required for SAP");
            if (!provider.model) {
                errors.push(window.LuanI18n ? LuanI18n.t("Model is required") : "Model is required");
            } else if (provider.api_mode !== "orchestration"
                && (!provider.deployments || !provider.deployments[provider.model])) {
                errors.push(window.LuanI18n
                    ? LuanI18n.t("Selected model has no deployment id — click Fetch to refresh deployments")
                    : "Selected model has no deployment id — click Fetch to refresh deployments");
            }
        }
    }
    return errors;
}

function showProviderValidation(errors) {
    const el = document.getElementById("prov-validation");
    el.innerHTML = errors.map(e => `<div class="validation-error">${esc(e)}</div>`).join("");
    el.classList.remove("hidden");
}

function clearProviderValidation() {
    const el = document.getElementById("prov-validation");
    el.innerHTML = "";
    el.classList.add("hidden");
}

function parseProviderHeadersStrict(headersText) {
    const out = {};
    const errors = [];
    const lines = String(headersText || "").split("\n");
    lines.forEach((rawLine, idx) => {
        const line = rawLine.trim();
        if (!line) return;
        if (line.includes("：")) {
            errors.push(`Custom Headers line ${idx + 1}: use ':' instead of '：'`);
            return;
        }
        const colon = line.indexOf(":");
        if (colon <= 0) {
            errors.push(`Custom Headers line ${idx + 1}: expected 'Header-Name: value'`);
            return;
        }
        const key = line.substring(0, colon).trim();
        const value = line.substring(colon + 1).trim();
        if (!key) {
            errors.push(`Custom Headers line ${idx + 1}: header name is empty`);
            return;
        }
        out[key] = value;
    });
    return { headers: out, errors };
}

async function saveProviderFromDialog() {
    const type = document.getElementById("prov-type").value;
    const provider = {
        name: document.getElementById("prov-name").value.trim(),
        type: type,
    };
    // Frontend-generated draft id; reused for edit, fresh for new.
    if (providerEditDraftId) provider.id = providerEditDraftId;

    if (type === "provider_group") {
        provider.providers = window._groupMembers || [];
    } else {
        provider.api_key = document.getElementById("prov-api-key").value.trim();
        if (type === "gemini") {
            const geminiHeaderName = document.getElementById("prov-gemini-header-name").value.trim();
            const geminiHeaderValue = document.getElementById("prov-gemini-header-value").value.trim();
            if (!!geminiHeaderName !== !!geminiHeaderValue) {
                showToast(tr("Gemini header name and value must both be provided"), "error");
                return;
            }
            if (geminiHeaderName && geminiHeaderValue) {
                provider.gemini_header_name = geminiHeaderName;
                provider.gemini_header_value = geminiHeaderValue;
            }
        }
        const caps = providerTypeMediaCaps(type);
        const textModel = document.getElementById("prov-model").value.trim();
        const imageModel = caps.image ? document.getElementById("prov-model-image").value.trim() : "";
        const videoModel = caps.video ? document.getElementById("prov-model-video").value.trim() : "";
        // Modalities: only slots the adapter type supports + non-empty model id.
        provider.model = textModel;
        const models = {};
        if (textModel) models.text = textModel;
        if (imageModel) models.image = imageModel;
        if (videoModel) models.video = videoModel;
        if (models.text || models.image || models.video) provider.models = models;
        const modalities = [];
        if (models.text) modalities.push("text");
        if (models.image) modalities.push("image");
        if (models.video) modalities.push("video");
        if (!modalities.length) modalities.push("text");
        provider.modalities = modalities;
        if (Array.isArray(window._provFetchedModels) && window._provFetchedModels.length > 0) {
            provider.custom_models = window._provFetchedModels;
        } else {
            delete provider.custom_models;
        }
        provider.base_url = document.getElementById("prov-base-url").value.trim();
        const contextLength = parseInt(document.getElementById("prov-context").value) || null;
        const maxOutputTokens = parseInt(document.getElementById("prov-max-tokens").value) || null;
        provider.context_length = contextLength;
        provider.max_tokens = maxOutputTokens;
        const promptCacheTtlText = document.getElementById("prov-prompt-cache-ttl").value.trim();
        if (promptCacheTtlText) {
            const promptCacheTtl = Number(promptCacheTtlText);
            if (!Number.isInteger(promptCacheTtl) || promptCacheTtl < 0) {
                showProviderValidation(["Prompt Cache TTL must be a non-negative integer"]);
                return;
            }
            provider.prompt_cache_ttl = promptCacheTtl;
        }
        provider.max_items = parseInt(document.getElementById("prov-max-items").value) || null;
    }
    const headersText = document.getElementById("prov-headers").value.trim();
    if (headersText) {
        const parsedHeaders = parseProviderHeadersStrict(headersText);
        if (parsedHeaders.errors.length > 0) {
            showProviderValidation(parsedHeaders.errors);
            return;
        }
        if (Object.keys(parsedHeaders.headers).length > 0) {
            provider.headers = parsedHeaders.headers;
        }
    }
    const optsText = document.getElementById("prov-opts").value.trim();
    if (optsText) {
        try {
            provider.opts = JSON.parse(optsText);
        } catch (e) {
            showProviderValidation(["Options: invalid JSON"]);
            return;
        }
    }
    const maxTokensKey = document.getElementById("prov-max-tokens-key").value;
    const reasoningSelect = document.getElementById("prov-reasoning-effort");
    const reasoningEffort = reasoningSelect && reasoningSelect.dataset.unsupportedForModel !== "true"
        ? reasoningSelect.value : "";
    if (maxTokensKey || reasoningEffort) {
        if (!provider.opts) provider.opts = {};
        if (maxTokensKey) provider.opts.max_tokens_key = maxTokensKey;
        else delete provider.opts.max_tokens_key;
        if (reasoningEffort) provider.opts.reasoning_effort = reasoningEffort;
        else delete provider.opts.reasoning_effort;
    } else if (provider.opts) {
        delete provider.opts.max_tokens_key;
        delete provider.opts.reasoning_effort;
    }
    applyProviderReasoningSummary(provider);

    if (type === "sap_ai_core") {
        provider.api_mode = document.getElementById("prov-sap-api-mode").value || "deployment";
        provider.auth_url = document.getElementById("prov-auth-url").value.trim();
        provider.client_id = document.getElementById("prov-client-id").value.trim();
        provider.client_secret = document.getElementById("prov-client-secret").value.trim();
        provider.resource_group = document.getElementById("prov-resource-group").value.trim() || "default";
        provider.deployments = window._provFetchedDeployments || {};
        const orchestrationUrl = document.getElementById("prov-orchestration-url").value.trim();
        if (orchestrationUrl) provider.orchestration_url = orchestrationUrl;
        else delete provider.orchestration_url;
        const orchestrationText = document.getElementById("prov-orchestration-config").value.trim();
        if (orchestrationText) {
            try {
                provider.orchestration_config = JSON.parse(orchestrationText);
            } catch (e) {
                showProviderValidation([window.LuanI18n ? LuanI18n.t("Orchestration Modules JSON: invalid JSON") : "Orchestration Modules JSON: invalid JSON"]);
                return;
            }
        } else {
            delete provider.orchestration_config;
        }
        const placeholderText = document.getElementById("prov-orchestration-placeholders").value.trim();
        if (placeholderText) {
            try {
                provider.orchestration_placeholders = JSON.parse(placeholderText);
            } catch (e) {
                showProviderValidation([window.LuanI18n ? LuanI18n.t("Orchestration Placeholder Values JSON: invalid JSON") : "Orchestration Placeholder Values JSON: invalid JSON"]);
                return;
            }
        } else {
            delete provider.orchestration_placeholders;
        }
    }

    if (type === "github-copilot") {
        provider.copilot_api_mode = document.getElementById("prov-copilot-api").value || "responses";
    }

    const errors = validateProvider(provider);
    if (errors.length > 0) {
        showProviderValidation(errors);
        return;
    }

    const editTarget = providerEditTarget;
    const editIndex = providerEditIndex;
    const draftId = providerEditDraftId;
    const generation = ++copilotEditorGeneration;
    const editorCurrent = () => generation === copilotEditorGeneration
        && document.getElementById("dialog-provider").open
        && providerEditTarget === editTarget && providerEditDraftId === draftId;
    const rows = [...(editTarget === "user" ? userProviders : aiProviders)];
    if (editIndex !== null) rows[editIndex] = provider;
    else rows.push(provider);
    try {
        if (type === "github-copilot") {
            stopCopilotPolling();
            await Promise.allSettled([...copilotRequests]);
            if (!editorCurrent()) return;
        }
        await api("PUT", editTarget === "user" ? "/user/prefs" : "/config", {ai_providers: rows});
        // A completed old Save must not touch a newly opened editor or draft.
        if (!editorCurrent()) return;
        if (editTarget === "user") {
            userProviders = rows;
            renderUserProviderCards(userProviders);
        } else {
            aiProviders = rows;
            renderProviderCards(aiProviders);
        }
        document.getElementById("dialog-provider").close();
        showToast("Provider saved");
        loadProviderSelect(await api("GET", "/config"));
    } catch (e) {
        if (editorCurrent()) showProviderValidation([e.message || "Save failed"]);
    }
}

async function toggleProvider(index) {
    aiProviders[index].disabled = !aiProviders[index].disabled;
    renderProviderCards(aiProviders);
    await api("PUT", "/config", { ai_providers: aiProviders });
    showToast(aiProviders[index].disabled ? "Provider disabled" : "Provider enabled");
    loadProviderSelect(await api("GET", "/config"));
}

async function removeProvider(index) {
    if (!await confirmModal("Remove this provider?")) return;
    aiProviders.splice(index, 1);
    renderProviderCards(aiProviders);
    await api("PUT", "/config", { ai_providers: aiProviders });
    showToast("Provider removed");
    loadProviderSelect(await api("GET", "/config"));
}

// A copy is a new provider: it needs its own id (Copilot auth/token lookups
// are id-keyed) and must not inherit the source account's tokens.
function cloneProviderForDuplicate(source) {
    const copy = JSON.parse(JSON.stringify(source));
    copy.id = genProviderId();
    delete copy.oauth_token;
    delete copy.copilot_token;
    delete copy.copilot_expires_at;
    copy.name = (copy.name || "Untitled") + " (copy)";
    return copy;
}

async function duplicateProvider(index) {
    const copy = cloneProviderForDuplicate(aiProviders[index]);
    aiProviders.push(copy);
    renderProviderCards(aiProviders);
    await api("PUT", "/config", { ai_providers: aiProviders });
    showToast("Provider duplicated");
    loadProviderSelect(await api("GET", "/config"));
}

async function duplicateUserProvider(index) {
    const copy = cloneProviderForDuplicate(userProviders[index]);
    userProviders.push(copy);
    renderUserProviderCards(userProviders);
    await api("PUT", "/user/prefs", { ai_providers: userProviders });
    showToast("Provider duplicated");
    loadProviderSelect(await api("GET", "/config"));
}

// ─── Service Connections ───────────────────────────────────────────────────

async function loadServiceConnections() {
    try { serviceConnections = await api("GET", "/service-connections"); }
    catch (_) { serviceConnections = []; }
    renderServiceConnections();
}

function renderServiceConnections() {
    const container = document.getElementById("service-connections-list");
    if (!container) return;
    if (!serviceConnections.length) {
        container.innerHTML = '<p class="hint">' + esc(tr("No service connections configured.")) + '</p>';
        return;
    }
    container.innerHTML = serviceConnections.map((c, i) => {
        const target = (c.username ? c.username + "@" : "") + (c.host || "") + ":" + (c.port || 22);
        const enabled = c.enabled !== false;
        const badge = enabled
            ? '<span class="provider-type-badge" style="background:#4caf50">' + esc(tr("enabled")) + '</span>'
            : '<span class="provider-type-badge" style="background:#aaa">' + esc(tr("disabled")) + '</span>';
        return `<div class="ai-provider-card service-connection-card${enabled ? "" : " provider-disabled"}" onclick="openServiceConnectionDialog(${i})">
            <div class="provider-card-header service-connection-main"><span class="provider-card-name">${esc(c.name || "")}</span>${badge}</div>
            <div class="service-connection-type">${esc(c.type || "ssh")}</div>
            <div class="service-connection-target"><code>${esc(target)}</code></div>
            <button class="provider-dup-btn" title="${esc(tr("Duplicate"))}" onclick="event.stopPropagation(); duplicateServiceConnection(${i})">&#9851;</button>
            <button class="provider-toggle-btn" title="${enabled ? esc(tr("Disable")) : esc(tr("Enable"))}" onclick="event.stopPropagation(); toggleServiceConnection(${i})">${enabled ? "&#9646;&#9646;" : "&#9654;"}</button>
            <button class="provider-remove-btn" title="${esc(tr("Remove"))}" onclick="event.stopPropagation(); removeServiceConnection(${i})">&times;</button>
        </div>`;
    }).join("");
}

function updateServiceConnectionAuthFields() {
    const type = document.getElementById("sc-type").value;
    const ssh = type === "ssh";
    document.getElementById("sc-ssh-section").classList.toggle("hidden", !ssh);
    if (!ssh) return;
    const auth = document.getElementById("sc-auth-type").value;
    const password = auth === "password" || auth === "password_key";
    const key = auth === "key" || auth === "password_key";
    document.getElementById("sc-password-fields").classList.toggle("hidden", !password);
    document.getElementById("sc-key-fields").classList.toggle("hidden", !key);
}

async function openServiceConnectionDialog(index) {
    const c = index === null || index === undefined ? null : serviceConnections[index];
    serviceConnectionEditId = c ? c.id : null;
    document.getElementById("sc-type").value = c ? (c.type || "ssh") : "ssh";
    document.getElementById("sc-name").value = c ? (c.name || "") : "";
    document.getElementById("sc-host").value = c ? (c.host || "") : "";
    document.getElementById("sc-port").value = c ? (c.port || 22) : 22;
    document.getElementById("sc-username").value = c ? (c.username || "") : "";
    document.getElementById("sc-auth-type").value = c ? (c.auth_type || "password") : "password";
    document.getElementById("sc-legacy-algorithms").value = c ? (c.legacy_ssh_algorithms || "default") : "default";
    document.getElementById("sc-password").value = c && c.password_configured ? "******" : "";
    document.getElementById("sc-identity-file").value = c ? (c.identity_file || "") : "";
    document.getElementById("sc-passphrase").value = c && c.passphrase_configured ? "******" : "";
    document.getElementById("sc-known-hosts").value = c ? (c.known_hosts || "") : "";
    document.getElementById("sc-strict").value = c ? (c.strict_host_key_checking || "accept-new") : "accept-new";
    document.getElementById("sc-enabled").checked = !c || c.enabled !== false;
    document.getElementById("sc-validation").classList.add("hidden");

    const allowed = c && Array.isArray(c.allowed_slugs) ? c.allowed_slugs : [];
    const allSites = allowed.includes("*");
    const allCb = document.getElementById("sc-all-sites");
    const sitesList = document.getElementById("sc-sites-list");
    allCb.checked = allSites;
    try {
        const sites = await api("GET", "/sites");
        sitesList.innerHTML = (sites || []).map(s => {
            const checked = !allSites && allowed.includes(s.slug) ? "checked" : "";
            const disabled = allSites ? "disabled" : "";
            return `<label class="api-token-site-item"><input type="checkbox" value="${esc(s.slug)}" ${checked} ${disabled}> ${esc(s.name || s.slug)}</label>`;
        }).join("") || `<span class="hint">${esc(tr("No sites yet"))}</span>`;
    } catch (_) {
        sitesList.innerHTML = `<span class="hint">${esc(tr("Failed to load sites"))}</span>`;
    }
    allCb.onchange = function() {
        sitesList.querySelectorAll("input[type=checkbox]").forEach(cb => {
            cb.disabled = this.checked;
            if (this.checked) cb.checked = false;
        });
    };
    updateServiceConnectionAuthFields();
    document.getElementById("dialog-service-connection").showModal();
}

function serviceConnectionPayload(includePassword) {
    const allSites = document.getElementById("sc-all-sites").checked;
    const slugs = allSites
        ? ["*"]
        : Array.from(document.querySelectorAll("#sc-sites-list input[type=checkbox]:checked"), cb => cb.value);
    const data = {
        name: document.getElementById("sc-name").value.trim(),
        type: document.getElementById("sc-type").value,
        auth_type: document.getElementById("sc-auth-type").value,
        legacy_ssh_algorithms: document.getElementById("sc-legacy-algorithms").value,
        host: document.getElementById("sc-host").value.trim(),
        port: Number(document.getElementById("sc-port").value || 22),
        username: document.getElementById("sc-username").value.trim(),
        identity_file: document.getElementById("sc-identity-file").value.trim(),
        known_hosts: document.getElementById("sc-known-hosts").value.trim(),
        strict_host_key_checking: document.getElementById("sc-strict").value,
        allowed_slugs: slugs,
        enabled: document.getElementById("sc-enabled").checked
    };
    const authType = document.getElementById("sc-auth-type").value;
    const usesPassword = authType === "password" || authType === "password_key";
    const usesKey = authType === "key" || authType === "password_key";
    const password = document.getElementById("sc-password").value;
    const passphrase = document.getElementById("sc-passphrase").value;
    if (includePassword && usesPassword && password && password !== "******") data.password = password;
    if (includePassword && usesKey && passphrase && passphrase !== "******") data.passphrase = passphrase;
    if (includePassword && usesPassword && password === "" && serviceConnectionEditId) data.clear_password = true;
    if (includePassword && usesKey && passphrase === "" && serviceConnectionEditId) data.clear_passphrase = true;
    return data;
}

async function saveServiceConnection() {
    const validation = document.getElementById("sc-validation");
    const data = serviceConnectionPayload(true);
    if (!data.name || !data.host) { validation.textContent = tr("Name and host are required."); validation.classList.remove("hidden"); return; }
    try {
        if (serviceConnectionEditId) await api("PUT", "/service-connections/" + serviceConnectionEditId, data);
        else await api("POST", "/service-connections", data);
        document.getElementById("dialog-service-connection").close();
        await loadServiceConnections();
        showToast(tr("Service connection saved"), "success");
    } catch (e) { validation.textContent = e.message || tr("Save failed"); validation.classList.remove("hidden"); }
}

async function testServiceConnection() {
    const validation = document.getElementById("sc-validation");
    validation.classList.add("hidden");
    if (!serviceConnectionEditId) {
        validation.innerHTML = `<div class="validation-error">${esc(tr("Save the connection before testing."))}</div>`;
        validation.classList.remove("hidden");
        return;
    }
    const btn = document.getElementById("btn-sc-test");
    btn.disabled = true; btn.textContent = tr("Testing...");
    try {
        const result = await api("POST", "/service-connections/" + serviceConnectionEditId + "/test", {});
        validation.innerHTML = result.ok
            ? `<div class="validation-success">${esc(tr("Connection successful"))}</div>`
            : `<div class="validation-error">${esc(tr("Connection failed"))}</div>`;
        validation.classList.remove("hidden");
        await loadServiceConnections();
    } catch (e) {
        validation.innerHTML = `<div class="validation-error">${esc(e.message || tr("Connection failed"))}</div>`;
        validation.classList.remove("hidden");
    } finally { btn.disabled = false; btn.textContent = tr("Test Connection"); }
}

async function duplicateServiceConnection(index) {
    const source = serviceConnections[index];
    if (!source) return;
    const copy = {
        name: (source.name || "Untitled") + " (copy)",
        type: source.type || "ssh",
        auth_type: source.auth_type || "password",
        host: source.host || "",
        port: source.port || 22,
        username: source.username || "",
        identity_file: source.identity_file || "",
        known_hosts: source.known_hosts || "",
        strict_host_key_checking: source.strict_host_key_checking || "accept-new",
        allowed_slugs: Array.isArray(source.allowed_slugs) ? source.allowed_slugs.slice() : [],
        enabled: source.enabled !== false
    };
    serviceConnections.push(copy);
    renderServiceConnections();
    openServiceConnectionDialog(serviceConnections.length - 1);
    showToast(tr("Duplicate created; enter credentials and save"));
}

// Card actions report errors under the service connection list.
function showServiceConnectionListError(msg) {
    showInlineMessage(document.getElementById("service-connections-list"), msg, "error");
}

async function toggleServiceConnection(index) {
    const c = serviceConnections[index];
    showServiceConnectionListError("");
    try { await api("PUT", "/service-connections/" + c.id, {enabled: c.enabled === false}); await loadServiceConnections(); }
    catch (e) { showServiceConnectionListError(c.name + ": " + (e.message || tr("Save failed"))); }
}

async function removeServiceConnection(index) {
    const c = serviceConnections[index];
    if (!await confirmModal(tr("Remove this service connection?") + "\n" + c.name)) return;
    showServiceConnectionListError("");
    try { await api("DELETE", "/service-connections/" + c.id); await loadServiceConnections(); showToast(tr("Service connection removed"), "success"); }
    catch (e) { showServiceConnectionListError(c.name + ": " + (e.message || tr("Remove failed"))); }
}


async function loadMcpServers() {
    try {
        mcpServers = await api("GET", "/config/mcp-servers");
    } catch (e) {
        mcpServers = [];
    }
    renderMcpServerCards(mcpServers);
}

async function loadMcpRootTokens(selectedId) {
    const select = document.getElementById("mcp-root-token");
    if (!select) return;
    try {
        const tokens = await api("GET", "/tokens");
        const usable = (tokens || []).filter(t => t && t.permissions && t.permissions.api === true);
        select.innerHTML = usable.map(t => {
            const label = `${t.name || tr("Unnamed token")} (#${t.id})`;
            return `<option value="${esc(String(t.id))}">${esc(label)}</option>`;
        }).join("");
        if (selectedId !== undefined && selectedId !== null) select.value = String(selectedId);
    } catch (_) {
        select.innerHTML = `<option value="">${esc(tr("No usable API tokens"))}</option>`;
    }
}

function renderMcpServerCards(servers) {
    mcpServers = servers || [];
    const container = document.getElementById("mcp-servers-list");
    if (!container) return;
    if (mcpServers.length === 0) {
        container.innerHTML = '<p class="hint">' + esc(tr("No MCP servers configured.")) + '</p>';
        return;
    }
    container.innerHTML = mcpServers.map((s, i) => {
        const disabled = s.disabled ? " provider-disabled" : "";
        const badge = s.disabled
            ? `<span class="provider-type-badge" style="background:#aaa">${esc(tr("disabled"))}</span>`
            : `<span class="provider-type-badge" style="background:#4caf50">${esc(tr("enabled"))}</span>`;
        const transport = s.transport || "stdio";
        let detail;
        if (transport === "http" || transport === "streamable-http") {
            detail = `<code>${esc(s.url || "")}</code>`;
        } else if (transport === "site-streamable") {
            detail = `<em style="color:#aaa">${esc(tr("Streamable Site"))}</em> <code>${esc(s.site_slug || "")}/${esc(s.path || "mcp")}</code>`;
        } else if (transport === "root") {
            detail = `<em style="color:#aaa">${esc(tr("Root API (token scopes)"))}</em> <code>#${esc(String(s.token_id || ""))}</code>`;
        } else if (transport === "git" || transport === "gh" || transport === "ssh") {
            if (transport === "gh") {
                detail = `<em style="color:#aaa">${esc(tr("builtin GitHub CLI (gh)"))}</em>`;
            } else if (transport === "ssh") {
                detail = `<em style="color:#aaa">${esc(tr("builtin SSH service (host/key from agent tool args)"))}</em>`;
            } else {
                detail = `<em style="color:#aaa">${esc(tr("builtin Git"))}</em>`;
            }
        } else if (transport === "chrome-devtools") {
            const ep = s.default_endpoint || "http://127.0.0.1:9222";
            detail = `<em style="color:#aaa">${esc(tr("builtin Chrome DevTools"))}</em> <code>${esc(ep)}</code>`;
        } else {
            const argsPreview = Array.isArray(s.args) && s.args.length
                ? esc(s.args.join(" ").substring(0, 60)) + (s.args.join(" ").length > 60 ? "…" : "")
                : `<em style="color:#aaa">${esc(tr("no args"))}</em>`;
            detail = `<code>${esc(s.command || "")}</code> ${argsPreview}`;
        }
        const transportBadge = transport !== "stdio" ? ` <span class="provider-type-badge" style="background:#2196f3">${esc(transport)}</span>` : "";
        return `<div class="ai-provider-card${disabled}" onclick="openMcpServerDialog(${i})">
            <div class="provider-card-header">
                <span class="provider-card-name">${esc(s.name || tr("Untitled"))}</span>
                ${badge}${transportBadge}
            </div>
            <div class="provider-card-details">${detail}</div>
            <button class="provider-restart-btn" title="${tr("Restart")}" onclick="event.stopPropagation(); restartMcpServer(${i})">&#8635;</button>
            <button class="provider-toggle-btn" title="${s.disabled ? tr("Enable") : tr("Disable")}" onclick="event.stopPropagation(); toggleMcpServer(${i})">${s.disabled ? "&#9654;" : "&#9646;&#9646;"}</button>
            <button class="provider-remove-btn" title="${tr("Remove")}" onclick="event.stopPropagation(); removeMcpServer(${i})">&times;</button>
        </div>`;
    }).join("");
}

function populateMcpSiteSelect(selectedSlug) {
    const sel = document.getElementById("mcp-site-slug");
    if (!sel) return;
    const sites = Array.isArray(allSitesCache)
        ? allSitesCache.filter(s => s && s.kind !== "proxy" && s.kind !== "remote_hands")
        : [];
    sel.innerHTML = sites.map(s => `<option value="${esc(s.slug)}">${esc(s.name || s.slug)} (${esc(s.slug)})</option>`).join("");
    if (selectedSlug) sel.value = selectedSlug;
}

async function refreshMcpSiteSelect(selectedSlug) {
    populateMcpSiteSelect(selectedSlug);
    const sel = document.getElementById("mcp-site-slug");
    if (sel && sel.options.length > 0 && (!selectedSlug || sel.value === selectedSlug)) return;
    try {
        allSitesCache = await api("GET", "/sites");
        populateMcpSiteSelect(selectedSlug);
    } catch (_) {}
}

function updateMcpTransportFields() {
    const transport = document.getElementById("mcp-transport").value;
    const isStdio = transport === "stdio";
    const isCdt = transport === "chrome-devtools";
    const isHttp = transport === "http" || transport === "streamable-http";
    const isSite = transport === "site-streamable";
    const isRoot = transport === "root";
    document.getElementById("mcp-stdio-section").classList.toggle("hidden", !isStdio);
    document.getElementById("mcp-http-section").classList.toggle("hidden", !isHttp);
    document.getElementById("mcp-site-section").classList.toggle("hidden", !isSite);
    document.getElementById("mcp-root-section").classList.toggle("hidden", !isRoot);
    document.getElementById("mcp-cdt-section").classList.toggle("hidden", !isCdt);
    document.getElementById("mcp-ssh-section").classList.toggle("hidden", transport !== "ssh");
    if (isSite) refreshMcpSiteSelect(document.getElementById("mcp-site-slug").value);
    const sshHint = document.getElementById("mcp-ssh-hint");
    if (sshHint) sshHint.style.display = transport === "ssh" ? "block" : "none";
    const cdtHint = document.getElementById("mcp-cdt-hint");
    if (cdtHint) cdtHint.style.display = isCdt ? "block" : "none";
}

function openMcpServerDialog(index) {
    mcpEditIndex = (index !== undefined && index !== null) ? index : null;
    const isNew = mcpEditIndex === null;
    const s = isNew ? { name: "", command: "", args: [], env: {}, disabled: false, transport: "stdio" } : mcpServers[mcpEditIndex];
    document.getElementById("mcp-server-dialog-title").textContent = isNew ? tr("Add MCP Server") : tr("Edit MCP Server");
    document.getElementById("mcp-name").value = s.name || "";
    document.getElementById("mcp-transport").value = s.transport || "stdio";
    document.getElementById("mcp-command").value = s.command || "";
    document.getElementById("mcp-args").value = Array.isArray(s.args) ? s.args.join("\n") : "";
    const env = s.env && typeof s.env === "object" ? s.env : {};
    document.getElementById("mcp-env").value = Object.entries(env).map(([k, v]) => `${k}=${v}`).join("\n");
    document.getElementById("mcp-url").value = s.url || "";
    const hdrs = s.headers && typeof s.headers === "object" ? s.headers : {};
    document.getElementById("mcp-headers").value = Object.entries(hdrs).map(([k, v]) => `${k}: ${v}`).join("\n");
    document.getElementById("mcp-site-path").value = s.path || "mcp";
    populateMcpSiteSelect(s.site_slug || "");
    document.getElementById("mcp-root-token").value = s.token_id || "";
    loadMcpRootTokens(s.token_id || "");
    document.getElementById("mcp-cdt-endpoint").value = s.default_endpoint || "";
    document.getElementById("mcp-ssh-max-sessions").value = String(s.max_sessions ?? 3);
    document.getElementById("mcp-enabled").checked = !s.disabled;
    document.getElementById("mcp-validation").classList.add("hidden");
    document.getElementById("mcp-validation").textContent = "";
    updateMcpTransportFields();
    document.getElementById("dialog-mcp-server").showModal();
}


async function saveMcpServerFromDialog() {
    const name = document.getElementById("mcp-name").value.trim();
    const transport = document.getElementById("mcp-transport").value;
    const enabled = document.getElementById("mcp-enabled").checked;
    const validEl = document.getElementById("mcp-validation");

    if (!name) { validEl.textContent = tr("Name is required."); validEl.classList.remove("hidden"); return; }

    // Check for duplicate name (exclude current entry)
    const duplicate = mcpServers.some((s, i) =>
        i !== mcpEditIndex && String(s.name || "").toLowerCase() === name.toLowerCase());
    if (duplicate) { validEl.textContent = tr("A server with this name already exists."); validEl.classList.remove("hidden"); return; }

    let server;
    if (transport === "git" || transport === "gh" || transport === "ssh") {
        server = { name, transport, disabled: !enabled };
        if (transport === "ssh") {
            const limit = Number(document.getElementById("mcp-ssh-max-sessions").value);
            if (!Number.isSafeInteger(limit) || limit < 1) {
                validEl.textContent = tr("Enter a positive safe integer.");
                validEl.classList.remove("hidden");
                return;
            }
            server.max_sessions = limit;
        }
    } else if (transport === "root") {
        const tokenId = document.getElementById("mcp-root-token").value.trim();
        if (!tokenId) { validEl.textContent = tr("API token is required."); validEl.classList.remove("hidden"); return; }
        server = { name, transport, token_id: Number(tokenId), disabled: !enabled };
    } else if (transport === "chrome-devtools") {
        const defaultEndpoint = document.getElementById("mcp-cdt-endpoint").value.trim();
        server = { name, transport, disabled: !enabled };
        if (defaultEndpoint) server.default_endpoint = defaultEndpoint;
    } else if (transport === "http" || transport === "streamable-http") {
        const url = document.getElementById("mcp-url").value.trim();
        if (!url) { validEl.textContent = tr("URL is required."); validEl.classList.remove("hidden"); return; }
        const headers = {};
        for (const line of document.getElementById("mcp-headers").value.split("\n")) {
            const trimmed = line.trim();
            if (!trimmed) continue;
            const colon = trimmed.indexOf(":");
            if (colon > 0) headers[trimmed.substring(0, colon).trim()] = trimmed.substring(colon + 1).trim();
        }
        server = { name, transport, url, headers, disabled: !enabled };
    } else if (transport === "site-streamable") {
        const siteSlug = document.getElementById("mcp-site-slug").value.trim();
        const path = (document.getElementById("mcp-site-path").value.trim() || "mcp").replace(/^\/+|\/+$/g, "");
        if (!siteSlug) { validEl.textContent = tr("Site is required."); validEl.classList.remove("hidden"); return; }
        if (!path || path.includes("..") || path.includes("//") || !/^[A-Za-z0-9_\-/\.]+$/.test(path)) { validEl.textContent = tr("Endpoint path is invalid."); validEl.classList.remove("hidden"); return; }
        server = { name, transport, site_slug: siteSlug, path, disabled: !enabled };
    } else {
        const command = document.getElementById("mcp-command").value.trim();
        if (!command) { validEl.textContent = tr("Command is required."); validEl.classList.remove("hidden"); return; }
        const argsRaw = document.getElementById("mcp-args").value;
        const envRaw = document.getElementById("mcp-env").value;
        const args = argsRaw.split("\n").map(l => l.trim()).filter(l => l.length > 0);
        const env = {};
        for (const line of envRaw.split("\n")) {
            const trimmed = line.trim();
            if (!trimmed) continue;
            const eq = trimmed.indexOf("=");
            if (eq > 0) env[trimmed.substring(0, eq).trim()] = trimmed.substring(eq + 1);
        }
        server = { name, transport: "stdio", command, args, env, disabled: !enabled };
    }
    const oldServer = mcpEditIndex !== null ? mcpServers[mcpEditIndex] : null;

    if (mcpEditIndex !== null) {
        mcpServers[mcpEditIndex] = server;
    } else {
        mcpServers.push(server);
    }

    try {
        await api("PUT", "/config", { mcp_servers: mcpServers });
        renderMcpServerCards(mcpServers);
        document.getElementById("dialog-mcp-server").close();
        showToast("MCP server saved");
    } catch (e) {
        if (mcpEditIndex !== null) {
            mcpServers[mcpEditIndex] = oldServer;
        } else {
            mcpServers.pop();
        }
        validEl.textContent = e.message || tr("Save failed");
        validEl.classList.remove("hidden");
    }
}

async function testMcpServerConnection() {
    const name = document.getElementById("mcp-name").value.trim();
    const transport = document.getElementById("mcp-transport").value;
    const validEl = document.getElementById("mcp-validation");

    let payload;
    if (transport === "git" || transport === "gh" || transport === "ssh") {
        payload = { name, transport };
    } else if (transport === "root") {
        const tokenId = document.getElementById("mcp-root-token").value.trim();
        if (!tokenId) {
            validEl.innerHTML = '<div class="validation-error">' + esc(tr("API token is required.")) + '</div>';
            validEl.classList.remove("hidden");
            return;
        }
        payload = { name, transport, token_id: Number(tokenId) };
    } else if (transport === "chrome-devtools") {
        const defaultEndpoint = document.getElementById("mcp-cdt-endpoint").value.trim();
        payload = { name, transport };
        if (defaultEndpoint) payload.default_endpoint = defaultEndpoint;
    } else if (transport === "http" || transport === "streamable-http") {
        const url = document.getElementById("mcp-url").value.trim();
        if (!url) {
            validEl.innerHTML = '<div class="validation-error">' + esc(tr("URL is required.")) + '</div>';
            validEl.classList.remove("hidden");
            return;
        }
        const headers = {};
        for (const line of document.getElementById("mcp-headers").value.split("\n")) {
            const trimmed = line.trim();
            if (!trimmed) continue;
            const colon = trimmed.indexOf(":");
            if (colon > 0) headers[trimmed.substring(0, colon).trim()] = trimmed.substring(colon + 1).trim();
        }
        payload = { name, transport, url, headers };
    } else if (transport === "site-streamable") {
        const siteSlug = document.getElementById("mcp-site-slug").value.trim();
        const path = (document.getElementById("mcp-site-path").value.trim() || "mcp").replace(/^\/+|\/+$/g, "");
        if (!siteSlug) {
            validEl.innerHTML = '<div class="validation-error">' + esc(tr("Site is required.")) + '</div>';
            validEl.classList.remove("hidden");
            return;
        }
        if (!path || path.includes("..") || path.includes("//") || !/^[A-Za-z0-9_\-/\.]+$/.test(path)) {
            validEl.innerHTML = '<div class="validation-error">' + esc(tr("Endpoint path is invalid.")) + '</div>';
            validEl.classList.remove("hidden");
            return;
        }
        payload = { name, transport, site_slug: siteSlug, path };
    } else {
        const command = document.getElementById("mcp-command").value.trim();
        if (!command) {
            validEl.innerHTML = '<div class="validation-error">Command is required.</div>';
            validEl.classList.remove("hidden");
            return;
        }
        const argsRaw = document.getElementById("mcp-args").value;
        const envRaw = document.getElementById("mcp-env").value;
        const args = argsRaw.split("\n").map(l => l.trim()).filter(l => l.length > 0);
        const env = {};
        for (const line of envRaw.split("\n")) {
            const trimmed = line.trim();
            if (!trimmed) continue;
            const eq = trimmed.indexOf("=");
            if (eq > 0) env[trimmed.substring(0, eq).trim()] = trimmed.substring(eq + 1);
        }
        payload = { name, transport: "stdio", command, args, env };
    }

    const btn = document.getElementById("btn-mcp-test");
    btn.disabled = true;
    btn.textContent = "Testing...";
    validEl.classList.add("hidden");
    validEl.innerHTML = "";

    try {
        const result = await api("POST", "/config/test-mcp-server", payload);
        if (result.ok) {
            const srv = result.server_name ? ` (${esc(result.server_name)}${result.server_version ? " v" + esc(result.server_version) : ""})` : "";
            const reuseTag = result.reused ? " · reused connection" : "";
            const toolList = (result.tools || []).map(esc).join(", ");
            const toolsHtml = result.tool_count > 0
                ? `<pre class="test-response">${toolList}</pre>`
                : "";
            validEl.innerHTML = `<div class="validation-success">Connected${srv} · ${result.tool_count} tools${reuseTag}</div>${toolsHtml}`;
        } else {
            const errMsg = result.error || "Unknown error";
            validEl.innerHTML = `<div class="validation-error">Connection failed</div><pre class="test-response">${esc(errMsg)}</pre>`;
        }
        validEl.classList.remove("hidden");
    } catch (e) {
        validEl.innerHTML = `<div class="validation-error">Test failed: ${esc(e.message || "unknown error")}</div>`;
        validEl.classList.remove("hidden");
    } finally {
        btn.disabled = false;
        btn.textContent = "Test Connection";
    }
}

async function removeMcpServer(index) {
    if (!await confirmModal(`Remove MCP server "${mcpServers[index].name}"?`)) return;
    mcpServers.splice(index, 1);
    renderMcpServerCards(mcpServers);
    await api("PUT", "/config", { mcp_servers: mcpServers });
    showToast("MCP server removed");
}

async function toggleMcpServer(index) {
    mcpServers[index].disabled = !mcpServers[index].disabled;
    renderMcpServerCards(mcpServers);
    await api("PUT", "/config", { mcp_servers: mcpServers });
    showToast(mcpServers[index].disabled ? "MCP server disabled" : "MCP server enabled");
}

async function restartMcpServer(index) {
    const name = mcpServers[index].name;
    const list = document.getElementById("mcp-servers-list");
    showInlineMessage(list, "");
    try {
        await api("POST", "/config/restart-mcp-server", { name });
        showToast(`MCP server "${name}" restarted`, "success");
    } catch (e) {
        showInlineMessage(list, tr("Restart failed: ") + name + " — " + (e.message || e), "error");
    }
}

let providerExportTarget = "global";

function openExportDialog(providers, target) {
    providerExportTarget = target;
    const list = document.getElementById("export-provider-list");
    const selectAll = document.getElementById("export-select-all");
    selectAll.checked = true;
    const typeLabel = {openai: "OpenAI", "openai-responses": "OpenAI Responses", "grok-console": "Grok Console", "github-copilot": "GitHub Copilot", anthropic: "Anthropic", gemini: "Gemini", sap_ai_core: "SAP AI Core", provider_group: "Group"};
    list.innerHTML = providers.map((p, i) => `
        <label class="provider-check-item">
            <input type="checkbox" data-index="${i}" checked>
            <div class="provider-check-info">
                <span class="provider-check-name">${esc(p.name || 'Untitled')}</span>
                <span class="provider-check-meta">${typeLabel[p.type] || p.type}${p.model ? ' · ' + esc(p.model) : ''}</span>
            </div>
        </label>
    `).join("");
    selectAll.onchange = () => {
        list.querySelectorAll('input[type="checkbox"]').forEach(cb => cb.checked = selectAll.checked);
    };
    document.getElementById("dialog-provider-export").showModal();
}

function providerExportFilename(selected) {
    if (selected.length !== 1) return "providers.json";
    // Keep Unicode names; remove path separators, controls and portable filename hazards.
    let name = String(selected[0]?.name || "").normalize("NFC")
        .replace(/[<>:"/\\|?*\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/g, "_")
        .trim().replace(/^[. ]+|[. ]+$/g, "");
    name = Array.from(name).slice(0, 60).join("").replace(/[. ]+$/g, "");
    if (!name) name = "provider";
    if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) name = "_" + name;
    return name + ".json";
}

function doExport() {
    const list = document.getElementById("export-provider-list");
    const providers = providerExportTarget === "global" ? aiProviders : userProviders;
    const selected = [];
    list.querySelectorAll('input[type="checkbox"]:checked').forEach(cb => {
        selected.push(providers[parseInt(cb.dataset.index)]);
    });
    if (selected.length === 0) { showInlineMessage(list, "No providers selected", "error"); return; }
    showInlineMessage(list, "");
    const json = JSON.stringify(selected, null, 2);
    const blob = new Blob([json], {type: "application/json"});
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = providerExportFilename(selected);
    a.click();
    URL.revokeObjectURL(url);
    document.getElementById("dialog-provider-export").close();
    showToast(`Exported ${selected.length} provider(s)`, "success");
}

let providerImportTarget = "global";
let providerImportData = [];

function openImportDialog(target) {
    providerImportTarget = target;
    // Errors are shown under the section header that owns the Import button.
    const btn = document.getElementById(target === "global" ? "btn-import-providers" : "btn-import-user-providers");
    const anchor = (btn && btn.closest(".ai-providers-header")) || btn;
    showInlineMessage(anchor, "");
    const input = document.createElement("input");
    input.type = "file";
    input.accept = ".json";
    input.onchange = (e) => {
        const file = e.target.files[0];
        if (!file) return;
        const reader = new FileReader();
        reader.onload = (ev) => {
            try {
                const data = JSON.parse(ev.target.result);
                const arr = Array.isArray(data) ? data : [data];
                if (arr.length === 0 || !arr[0].type) { showInlineMessage(anchor, "Invalid provider file", "error"); return; }
                providerImportData = arr;
                renderImportList(arr);
                showInlineMessage(document.getElementById("import-provider-list"), "");
                document.getElementById("dialog-provider-import").showModal();
            } catch (err) {
                showInlineMessage(anchor, tr("Failed to parse file: ") + err.message, "error");
            }
        };
        reader.readAsText(file);
    };
    input.click();
}

function renderImportList(providers) {
    const list = document.getElementById("import-provider-list");
    const selectAll = document.getElementById("import-select-all");
    selectAll.checked = true;
    const typeLabel = {openai: "OpenAI", "openai-responses": "OpenAI Responses", "grok-console": "Grok Console", "github-copilot": "GitHub Copilot", anthropic: "Anthropic", gemini: "Gemini", sap_ai_core: "SAP AI Core", provider_group: "Group"};
    list.innerHTML = providers.map((p, i) => `
        <label class="provider-check-item">
            <input type="checkbox" data-index="${i}" checked>
            <div class="provider-check-info">
                <span class="provider-check-name">${esc(p.name || 'Untitled')}</span>
                <span class="provider-check-meta">${typeLabel[p.type] || p.type}${p.model ? ' · ' + esc(p.model) : ''}</span>
            </div>
        </label>
    `).join("");
    selectAll.onchange = () => {
        list.querySelectorAll('input[type="checkbox"]').forEach(cb => cb.checked = selectAll.checked);
    };
}

async function doImport() {
    const list = document.getElementById("import-provider-list");
    const selected = [];
    list.querySelectorAll('input[type="checkbox"]:checked').forEach(cb => {
        selected.push(providerImportData[parseInt(cb.dataset.index)]);
    });
    // Errors render inline above the dialog actions, next to the Import button.
    const importList = document.getElementById("import-provider-list");
    showInlineMessage(importList, "");
    if (selected.length === 0) { showInlineMessage(importList, "No providers selected", "error"); return; }
    const isGlobal = providerImportTarget === "global";
    const current = isGlobal ? aiProviders : userProviders;
    // Imported rows may reuse ids already present (re-import / export from
    // here); id-keyed lookups (Copilot auth) need them unique.
    const usedIds = new Set(current.map(p => p && p.id).filter(Boolean));
    const incoming = selected.map(p => {
        const copy = JSON.parse(JSON.stringify(p));
        if (!copy.id || usedIds.has(copy.id)) copy.id = genProviderId();
        usedIds.add(copy.id);
        return copy;
    });
    const next = current.concat(incoming);
    const btn = document.getElementById("btn-import-confirm");
    if (btn) btn.disabled = true;
    try {
        // Persist first: only show the providers once the server accepted them.
        if (isGlobal) {
            await api("PUT", "/config", { ai_providers: next });
            aiProviders = next;
            renderProviderCards(aiProviders);
        } else {
            await api("PUT", "/user/prefs", { ai_providers: next });
            userProviders = next;
            renderUserProviderCards(userProviders);
        }
    } catch (e) {
        showInlineMessage(importList, tr("Import failed: ") + (e.message || tr("unknown error")), "error");
        return;
    } finally {
        if (btn) btn.disabled = false;
    }
    document.getElementById("dialog-provider-import").close();
    showToast(`Imported ${selected.length} provider(s)`);
    try { loadProviderSelect(await api("GET", "/config")); } catch (_) { /* list refresh is best-effort */ }
}

// Localized "Verify All" summary toast text.
function verifySummary(passed, failed) {
    const key = failed ? "Verified: {passed} passed, {failed} failed (disabled)" : "Verified: {passed} passed, {failed} failed";
    return tr(key).replace("{passed}", String(passed)).replace("{failed}", String(failed));
}

async function verifyAllProviders() {
    const btn = document.getElementById("btn-verify-providers");
    btn.disabled = true;
    btn.textContent = "Verifying...";
    const container = document.getElementById("ai-providers-list");
    let passed = 0, failed = 0;
    let changed = false;
    for (let i = 0; i < aiProviders.length; i++) {
        const p = aiProviders[i];
        if (p.disabled) continue;
        const card = container.querySelector(`[data-index="${i}"]`);
        if (card) card.classList.add("verifying");
        try {
            await api("POST", "/config/test-provider", p);
            if (card) { card.classList.remove("verifying"); card.classList.add("verify-pass"); }
            passed++;
        } catch (e) {
            if (card) { card.classList.remove("verifying"); card.classList.add("verify-fail"); }
            aiProviders[i].disabled = true;
            changed = true;
            failed++;
        }
    }
    if (changed) {
        await api("PUT", "/config", { ai_providers: aiProviders });
        loadProviderSelect(await api("GET", "/config"));
    }
    showToast(verifySummary(passed, failed), failed ? "error" : "success");
    btn.disabled = false;
    btn.textContent = "Verify All";
    setTimeout(() => renderProviderCards(aiProviders), 2000);
}

async function verifyAllUserProviders() {
    const btn = document.getElementById("btn-verify-user-providers");
    btn.disabled = true;
    btn.textContent = "Verifying...";
    const container = document.getElementById("user-providers-list");
    let passed = 0, failed = 0;
    let changed = false;
    for (let i = 0; i < userProviders.length; i++) {
        const p = userProviders[i];
        if (p.disabled) continue;
        const card = container.querySelector(`[data-index="${i}"]`);
        if (card) card.classList.add("verifying");
        try {
            await api("POST", "/config/test-provider", p);
            if (card) { card.classList.remove("verifying"); card.classList.add("verify-pass"); }
            passed++;
        } catch (e) {
            if (card) { card.classList.remove("verifying"); card.classList.add("verify-fail"); }
            userProviders[i].disabled = true;
            changed = true;
            failed++;
        }
    }
    if (changed) {
        await api("PUT", "/user/prefs", { ai_providers: userProviders });
        loadProviderSelect(await api("GET", "/config"));
    }
    showToast(verifySummary(passed, failed), failed ? "error" : "success");
    btn.disabled = false;
    btn.textContent = "Verify All";
    setTimeout(() => renderUserProviderCards(userProviders), 2000);
}

function getTestPrompt(modality) {
    const defaults = {
        text: "What model are you?",
        image: "A simple test image of a red apple on a white table",
        video: "A short test clip of waves on a beach",
    };
    const el = document.getElementById("prov-test-prompt-" + modality);
    const v = el ? el.value.trim() : "";
    return v || defaults[modality] || "test";
}

function buildProviderTestPayload(modality) {
    const type = document.getElementById("prov-type").value;
    const textModel = document.getElementById("prov-model").value.trim();
    const imageModel = document.getElementById("prov-model-image").value.trim();
    const videoModel = document.getElementById("prov-model-video").value.trim();
    const provider = {
        type: type,
        modality: modality,
        api_key: document.getElementById("prov-api-key").value.trim(),
        gemini_header_name: type === "gemini" ? document.getElementById("prov-gemini-header-name").value.trim() : undefined,
        gemini_header_value: type === "gemini" ? document.getElementById("prov-gemini-header-value").value.trim() : undefined,
        model: modality === "image" ? imageModel : (modality === "video" ? videoModel : textModel),
        base_url: document.getElementById("prov-base-url").value.trim(),
        max_tokens: parseInt(document.getElementById("prov-max-tokens").value, 10) || null,
        prompt_cache_ttl: (() => {
            const value = Number(document.getElementById("prov-prompt-cache-ttl").value.trim());
            return Number.isInteger(value) && value > 0 ? value : null;
        })(),
        headers: (() => {
            const t = document.getElementById("prov-headers").value.trim();
            if (!t) return undefined;
            const parsed = parseProviderHeadersStrict(t);
            return Object.keys(parsed.headers).length ? parsed.headers : undefined;
        })(),
        models: { text: textModel, image: imageModel, video: videoModel },
        prompt: getTestPrompt(modality),
    };
    const maxTokensKey = document.getElementById("prov-max-tokens-key").value;
    const reasoningSelect = document.getElementById("prov-reasoning-effort");
    const reasoningEffort = reasoningSelect && reasoningSelect.dataset.unsupportedForModel !== "true"
        ? reasoningSelect.value : "";
    if (maxTokensKey || reasoningEffort) {
        provider.opts = {};
        if (maxTokensKey) provider.opts.max_tokens_key = maxTokensKey;
        if (reasoningEffort) provider.opts.reasoning_effort = reasoningEffort;
    }
    applyProviderReasoningSummary(provider);
    if (type === "sap_ai_core") {
        provider.api_mode = document.getElementById("prov-sap-api-mode").value || "deployment";
        provider.auth_url = document.getElementById("prov-auth-url").value.trim();
        provider.client_id = document.getElementById("prov-client-id").value.trim();
        provider.client_secret = document.getElementById("prov-client-secret").value.trim();
        provider.resource_group = document.getElementById("prov-resource-group").value.trim() || "default";
        provider.orchestration_url = document.getElementById("prov-orchestration-url").value.trim();
        provider.deployments = window._provFetchedDeployments || {};
        const orchestrationText = document.getElementById("prov-orchestration-config").value.trim();
        if (orchestrationText) {
            try { provider.orchestration_config = JSON.parse(orchestrationText); }
            catch (e) { provider.orchestration_config = undefined; }
        }
        const placeholderText = document.getElementById("prov-orchestration-placeholders").value.trim();
        if (placeholderText) {
            try { provider.orchestration_placeholders = JSON.parse(placeholderText); }
            catch (e) { provider.orchestration_placeholders = undefined; }
        }
    }
    if (type === "github-copilot") {
        const { id, name, scope } = copilotCurrentArgs();
        provider.provider_id = id;
        provider.provider_name = name;
        provider.scope = scope;
        provider.copilot_api_mode = document.getElementById("prov-copilot-api").value || "responses";
    }
    return provider;
}

function mediaActionButtons(url) {
    if (!url) return "";
    return `<div class="media-actions">
        <button type="button" class="btn-small" data-copy-url="${esc(url)}">Copy link</button>
        <a class="btn-small" href="${esc(url)}" target="_blank" rel="noopener" download>Save / open</a>
    </div>
    <div class="media-url">${esc(url)}</div>`;
}

function bindMediaActions(container) {
    if (!container) return;
    container.querySelectorAll("[data-copy-url]").forEach(btn => {
        btn.onclick = async () => {
            const url = btn.getAttribute("data-copy-url");
            try {
                await navigator.clipboard.writeText(url);
                showToast("Link copied");
            } catch (e) {
                showToast("Copy failed: " + (e.message || e), "error");
            }
        };
    });
}

function renderImageTestResult(el, result) {
    const urls = result.urls || [];
    let html = `<div class="validation-success">Image generation successful (${esc(result.model || "")})</div>`;
    urls.forEach(u => {
        html += `<div class="media-preview"><img src="${esc(u)}" alt="generated" />${mediaActionButtons(u)}</div>`;
    });
    if (!urls.length) html += `<div class="validation-error">No image URL returned</div>`;
    el.innerHTML = html;
    bindMediaActions(el);
}

function renderVideoProgress(el, opts) {
    const pct = Math.max(0, Math.min(100, Number(opts.progress) || 0));
    const status = opts.task_status || "processing";
    const id = opts.id || "";
    el.innerHTML = `<div class="validation-success">Video task ${esc(status)}${id ? " · " + esc(id) : ""}</div>
        <div class="progress-wrap">
            <div class="progress-bar"><span style="width:${pct}%"></span></div>
            <div class="progress-label">${pct}% · ${esc(status)}</div>
        </div>`;
}

function renderVideoDone(el, result) {
    const urls = result.urls || [];
    const covers = result.cover_urls || [];
    const contentAuth = result.content_auth === true;
    let html = `<div class="validation-success">Video ready (${esc(result.model || "")}${result.task_status ? " · " + esc(result.task_status) : ""})</div>`;
    if (typeof result.progress === "number") {
        html += `<div class="progress-wrap"><div class="progress-bar"><span style="width:100%"></span></div>
            <div class="progress-label">100%</div></div>`;
    }
    if (contentAuth) {
        // OpenAI Sora: GET /videos/{id}/content needs Authorization — browser <video> will 401.
        html += `<div class="validation-success">Content URL requires API Bearer. Agent <code>luan_generate_video</code> downloads with the key into <code>static/gen/</code>.</div>`;
    }
    urls.forEach(u => {
        if (contentAuth) {
            html += `<div class="media-preview"><div class="media-url">${esc(u)}</div>${mediaActionButtons(u)}</div>`;
        } else {
            html += `<div class="media-preview"><video src="${esc(u)}" controls playsinline></video>${mediaActionButtons(u)}</div>`;
        }
    });
    covers.forEach(u => {
        html += `<div class="media-preview"><img src="${esc(u)}" alt="cover" />${mediaActionButtons(u)}</div>`;
    });
    if (!urls.length) html += `<div class="validation-error">No video URL returned</div>`;
    el.innerHTML = html;
    bindMediaActions(el);
}

async function pollVideoTest(providerBase, taskId, el, btn) {
    const maxAttempts = 36; // ~3 min at 5s
    for (let i = 0; i < maxAttempts; i++) {
        await new Promise(r => setTimeout(r, 5000));
        if (btn && btn.dataset.cancelled === "1") return;
        const pollBody = Object.assign({}, providerBase, {
            modality: "video",
            task_id: taskId,
            model: providerBase.models && providerBase.models.video ? providerBase.models.video : providerBase.model,
        });
        let polled;
        try {
            polled = await api("POST", "/config/test-provider", pollBody);
        } catch (e) {
            // Transient poll errors: keep waiting; final timeout still applies.
            renderVideoProgress(el, {
                id: taskId,
                task_status: "poll error (retrying)",
                progress: Math.min(95, (i + 1) * 3),
            });
            continue;
        }
        if (polled.done) {
            if (polled.success === false) {
                el.innerHTML = `<div class="validation-error">Video failed: ${esc(polled.task_status || "failed")}</div>`;
            } else {
                renderVideoDone(el, polled);
            }
            return;
        }
        renderVideoProgress(el, {
            id: polled.id || taskId,
            task_status: polled.task_status || "processing",
            progress: polled.progress != null ? polled.progress : Math.min(95, (i + 1) * 3),
        });
    }
    el.innerHTML = `<div class="validation-error">Timed out waiting for video (task ${esc(taskId)})</div>`;
}

async function testProviderConnection(modality) {
    const type = document.getElementById("prov-type").value;
    if (type === "provider_group") {
        return testProviderGroupConnection();
    }
    modality = modality || "text";
    const provider = buildProviderTestPayload(modality);
    if (!provider.model) {
        const el = document.getElementById("prov-result-" + modality);
        if (el) el.innerHTML = `<div class="validation-error">${modality} model is required</div>`;
        return;
    }

    const btn = document.querySelector(`.btn-test[data-test-modality="${modality}"]`);
    const resultEl = document.getElementById("prov-result-" + modality);
    if (btn) {
        btn.disabled = true;
        btn.dataset.cancelled = "0";
        btn.textContent = "Testing...";
    }
    clearProviderValidation();
    if (resultEl) resultEl.innerHTML = `<div class="validation-success">Testing ${esc(modality)}…</div>`;

    try {
        if (modality === "video") {
            // Create task first, then poll for progress + final video
            const created = await api("POST", "/config/test-provider", provider);
            if (resultEl) {
                renderVideoProgress(resultEl, {
                    id: created.id,
                    task_status: created.task_status || "PROCESSING",
                    progress: created.progress != null ? created.progress : 5,
                });
            }
            if (created.id && resultEl) {
                await pollVideoTest(provider, created.id, resultEl, btn);
            } else if (created.urls && created.urls.length) {
                renderVideoDone(resultEl, created);
            } else if (resultEl) {
                resultEl.innerHTML = `<div class="validation-error">No video task id returned</div>`;
            }
        } else {
            const result = await api("POST", "/config/test-provider", provider);
            if (!resultEl) return;
            if (modality === "text") {
                const tokens = result.tokens ? ` (${result.tokens} tokens)` : "";
                const content = result.content ? `<pre class="test-response">${esc(result.content)}</pre>` : "";
                resultEl.innerHTML = `<div class="validation-success">Connection successful${tokens}</div>${content}`;
            } else {
                renderImageTestResult(resultEl, result);
            }
        }
    } catch (e) {
        if (resultEl) {
            resultEl.innerHTML = `<div class="validation-error">Connection failed: ${esc(e.message || "unknown error")}</div>`;
        } else {
            showProviderValidation(["Connection failed: " + (e.message || "unknown error")]);
        }
    } finally {
        if (btn) {
            btn.disabled = false;
            btn.textContent = "Test Connection";
        }
    }
}

async function testProviderGroupConnection() {
    const members = window._groupMembers || [];
    if (members.length === 0) {
        showProviderValidation(["No members selected"]);
        return;
    }
    // Group test uses footer validation area; the Save button doubles as the
    // busy indicator, and the group's own Test button is disabled meanwhile.
    const btn = document.getElementById("btn-provider-save");
    const testBtn = document.getElementById("btn-test-group");
    const prevLabel = btn ? btn.textContent : "";
    if (btn) {
        btn.disabled = true;
        btn.textContent = "Testing members...";
    }
    if (testBtn) {
        testBtn.disabled = true;
        testBtn.textContent = "Testing...";
    }
    clearProviderValidation();

    // 同名优先取 user 覆盖, 与后端 read_config+get_user_config 合并顺序一致.
    const allProviders = [...aiProviders, ...userProviders];
    const findProvider = (name) => {
        for (let i = allProviders.length - 1; i >= 0; i--) {
            if (allProviders[i].name === name) return allProviders[i];
        }
        return null;
    };
    const getProviderScope = (name) => {
        for (let i = userProviders.length - 1; i >= 0; i--) {
            if (userProviders[i].name === name) return "user";
        }
        return "global";
    };

    const setStatus = (name, cls, html) => {
        document.querySelectorAll(`#prov-group-list .member-status[data-name="${CSS.escape(name)}"]`)
            .forEach(el => { el.className = "member-status " + cls; el.innerHTML = html; });
    };

    members.forEach(n => setStatus(n, "pending", "· waiting"));

    let okCount = 0, failCount = 0, skipCount = 0;

    // 单个 member 测试. 不抛出, 只更新 status 槽 + 累加计数.
    const testOne = async (name) => {
        const provider = findProvider(name);
        if (!provider) {
            setStatus(name, "fail", "✗ not found");
            failCount++;
            return;
        }
        if (provider.type === "provider_group") {
            setStatus(name, "pending", "— skipped (nested group)");
            skipCount++;
            return;
        }
        setStatus(name, "testing", "… testing");
        const scope = getProviderScope(name);
        const payload = {
            name: name,
            scope: scope,
            type: provider.type,
            api_key: provider.api_key || "",
            model: provider.model || "",
            base_url: provider.base_url || "",
            max_tokens: provider.max_tokens || null,
            headers: provider.headers || undefined,
        };
        if (provider.opts) {
            payload.opts = Object.assign({}, provider.opts);
        }
        if (provider.type === "sap_ai_core") {
            payload.api_mode = provider.api_mode || "deployment";
            payload.auth_url = provider.auth_url || "";
            payload.client_id = provider.client_id || "";
            payload.client_secret = provider.client_secret || "";
            payload.resource_group = provider.resource_group || "default";
            payload.deployments = provider.deployments;
            payload.orchestration_url = provider.orchestration_url || "";
            payload.orchestration_config = provider.orchestration_config;
            payload.orchestration_placeholders = provider.orchestration_placeholders;
        }
        try {
            const r = await api("POST", "/config/test-provider", payload);
            const tokens = r.tokens ? `<span class="ms-tokens">${r.tokens} tokens</span>` : "";
            const content = r.content ? `<span class="ms-content">${esc(r.content)}</span>` : "";
            setStatus(name, "ok", `✓ OK${tokens}${content}`);
            okCount++;
            // Update local fail_count
            provider.fail_count = 0;
        } catch (e) {
            setStatus(name, "fail", `✗ ${esc(e.message || "unknown error")}`);
            failCount++;
            provider.fail_count = (provider.fail_count || 0) + 1;
        }
    };

    // 并发上限 4: 同一 key/host 并发太高容易撞 rate limit, 4 是 free tier 常见下限的安全值.
    const CONCURRENCY = 4;
    try {
        const queue = members.slice();
        const runners = Array.from({length: Math.min(CONCURRENCY, queue.length)}, async () => {
            while (queue.length > 0) {
                const name = queue.shift();
                await testOne(name);
            }
        });
        await Promise.all(runners);

        const summary = [
            `${okCount} ok`,
            failCount ? `${failCount} failed` : null,
            skipCount ? `${skipCount} skipped` : null,
        ].filter(Boolean).join(" · ");
        const el = document.getElementById("prov-validation");
        const cls = failCount ? "validation-error" : "validation-success";
        el.innerHTML = `<div class="${cls}">${esc(summary)}</div>`;
        el.classList.remove("hidden");
    } finally {
        if (btn) {
            btn.disabled = false;
            btn.textContent = prevLabel || "Save";
        }
        if (testBtn) {
            testBtn.disabled = false;
            testBtn.textContent = "Test Connection";
        }
    }
}

function applyFetchedModelsToAllTabs(models) {
    window._provFetchedModels = models || [];
    window._provModelMap = {};
    if (!models || !models.length) {
        document.querySelectorAll(".prov-model-select").forEach(sel => {
            sel.innerHTML = "";
            sel.classList.add("hidden");
        });
        return;
    }
    const built = buildModelSelectOptions(models);
    window._provModelMap = built.modelMap;
    document.querySelectorAll(".prov-model-select").forEach(select => {
        const inputId = select.dataset.modelInput;
        const current = inputId && document.getElementById(inputId)
            ? document.getElementById(inputId).value.trim()
            : "";
        select.innerHTML = built.html;
        if (current) {
            // Keep selection if current model id is in the list
            const match = Array.from(select.options).some(o => o.value === current);
            if (match) select.value = current;
        }
        select.classList.remove("hidden");
        select.onchange = () => {
            if (!select.value || !inputId) return;
            const input = document.getElementById(inputId);
            if (input) input.value = select.value;
            if (inputId === "prov-model") updateProviderDialogFields();
            // Context / max tokens only from text tab selection (shared limits)
            if (inputId === "prov-model") {
                const info = window._provModelMap && window._provModelMap[select.value];
                if (info && info.context_length) {
                    document.getElementById("prov-context").value = info.context_length;
                }
                if (info && info.max_output) {
                    document.getElementById("prov-max-tokens").value = info.max_output;
                }
                if (info && (info.context_length || info.max_output)) {
                    const inputContextInput = document.getElementById("prov-input-context");
                    const contextLength = Number(document.getElementById("prov-context").value || 0);
                    const maxOutput = Number(document.getElementById("prov-max-tokens").value || 0);
                    if (inputContextInput) inputContextInput.value = Math.max(1, contextLength - maxOutput);
                }
            }
        };
    });
}

async function fetchModels(ev) {
    const type = document.getElementById("prov-type").value;
    const baseUrl = document.getElementById("prov-base-url").value.trim();
    const apiKey = document.getElementById("prov-api-key").value.trim();
    // Errors show inline under the clicked Fetch row (falls back to the text row).
    const clicked = ev && ev.currentTarget && ev.currentTarget.closest ? ev.currentTarget : null;
    const anchor = (clicked && clicked.closest(".model-input-row"))
        || document.querySelector("#prov-panel-text .model-input-row");
    document.querySelectorAll("#prov-model-section .model-input-row").forEach(row => showInlineMessage(row, ""));
    const fail = (msg) => showInlineMessage(anchor, msg, "error");
    // Copilot / Anthropic can omit base URL (server defaults). OpenAI-compatible still needs it.
    if (type !== "github-copilot" && type !== "anthropic" && !baseUrl) {
        fail("Base URL is required");
        return;
    }
    if (type === "anthropic" && !apiKey) {
        fail("API key is required");
        return;
    }
    if (type === "sap_ai_core") {
        const authUrl = document.getElementById("prov-auth-url").value.trim();
        const clientId = document.getElementById("prov-client-id").value.trim();
        if (!authUrl || !clientId) {
            fail("Auth URL and Client ID are required");
            return;
        }
    }

    const btns = document.querySelectorAll(".btn-fetch-models");
    btns.forEach(b => { b.disabled = true; b.textContent = "..."; });
    try {
        const payload = {type: type, base_url: baseUrl, api_key: apiKey};
        if (type === "gemini") {
            payload.gemini_header_name = document.getElementById("prov-gemini-header-name").value.trim();
            payload.gemini_header_value = document.getElementById("prov-gemini-header-value").value.trim();
        }
        if (type === "github-copilot") {
            const { id, name, scope } = copilotCurrentArgs();
            payload.provider_id = id;
            payload.provider_name = name;
            payload.scope = scope;
        }
        if (type === "sap_ai_core") {
            payload.auth_url = document.getElementById("prov-auth-url").value.trim();
            payload.client_id = document.getElementById("prov-client-id").value.trim();
            payload.client_secret = document.getElementById("prov-client-secret").value.trim();
            payload.resource_group = document.getElementById("prov-resource-group").value.trim() || "default";
        }
        const result = await api("POST", "/config/fetch-models", payload);
        const models = result.models || [];
        // SAP: keep the model->deployment_id map internally for URL building.
        if (type === "sap_ai_core" && result.deployments) {
            window._provFetchedDeployments = result.deployments;
        }
        if (type === "sap_ai_core" && Array.isArray(result.orchestration_deployments)) {
            const orch = result.orchestration_deployments;
            const selected = orch.find(d => d.configuration_name === "defaultOrchestrationConfig") || orch[0];
            const urlInput = document.getElementById("prov-orchestration-url");
            if (urlInput) urlInput.value = selected?.deployment_url || "";
        }
        if (models.length === 0 && type !== "sap_ai_core") { fail("No models found"); return; }
        applyFetchedModelsToAllTabs(models);
        const status = document.getElementById("prov-custom-model-status");
        if (status) {
            const trSt = (window.LuanI18n && LuanI18n.t) ? LuanI18n.t.bind(LuanI18n) : (s) => s;
            status.textContent = `${models.length} ${trSt("model(s) fetched; save to cache")}`;
        }
        showToast(tr("Found {count} model(s)").replace("{count}", String(models.length)), "success");
    } catch (e) {
        fail(tr("Fetch failed: ") + (e.message || tr("unknown error")));
    } finally {
        document.querySelectorAll(".btn-fetch-models").forEach(b => {
            b.disabled = false;
            b.textContent = "Fetch";
        });
    }
}

function collectProviders() {
    return aiProviders;
}

// Per-chat provider preference. Stored server-side in user.config and pushed
// via the providers_snapshot SSE event (works for remote-hands too). The client
// only mirrors the last snapshot flags and POSTs changes to the server.
let chatProviderPerSlug = false; // updated from providers_snapshot
let chatCustomModelsEnabled = false; // updated from providers_snapshot
let _chatSelectedModel = "";      // server-remembered model for the current chat
let _lastSnapshotSlug = "";       // "slug#thread" of the last applied providers_snapshot

function isChatProviderPerSlug() {
    return chatProviderPerSlug === true;
}

// Persist the chat provider/model choice for the current slug + thread
// (server-side). The server keys it by scope (slug or shared "*") then
// thread_id, and broadcasts a fresh providers_snapshot so other tabs converge.
function saveChatProviderChoice() {
    if (!currentSite || !currentSite.slug) return;
    const provider = document.getElementById("chat-provider-select").value || "";
    const model = getSelectedModel() || "";
    api("PUT", "/user/chat-provider", {
        slug: currentSite.slug, thread_id: getChatThreadId(), provider: provider, model: model,
    }).catch(() => {});
}

function saveChatProviderPref() {
    _chatSelectedModel = "";
    const modelSelect = document.getElementById("chat-model-select");
    if (modelSelect) { modelSelect.value = ""; modelSelect.style.display = "none"; }
    saveChatProviderChoice();
}
function saveChatModelPref(value) { _chatSelectedModel = value || ""; saveChatProviderChoice(); }

// Toggle handler from Settings. Persists the flag to user prefs; the server
// re-keys future saves and re-broadcasts the snapshot.
function setChatProviderPerSlug(on) {
    chatProviderPerSlug = !!on;
    api("PUT", "/user/prefs", { chat_provider_per_slug: !!on }).catch(() => {});
}
function setChatCustomModelsEnabled(on) {
    chatCustomModelsEnabled = !!on;
    api("PUT", "/user/prefs", { allow_custom_model: !!on }).catch(() => {});
    updateModelSelect();
}

// Legacy: this used to fill #chat-provider-select from /config. Now the chat
// select is populated ONLY by the SSE providers_snapshot event (chatProviders).
// Keep this as a no-op: it used to seed aiProviders (Settings global provider
// list) from cfg.ai_providers, but GET /config returns a SANITIZED view
// (api_key/base_url stripped). Seeding with it made the Settings list show
// providers without base_url/api_key and the next save would PUT stripped
// objects → "base_url is required" from the backend. aiProviders must be
// driven ONLY by GET /config/providers (raw global config).
function loadProviderSelect() {
    // no-op — kept for call-site compatibility
}

// Ephemeral chat providers list pushed by SSE (providers_snapshot event).
// Source-of-truth for the chat select: the machine actually running the turn
// (remote-hands bind => proxied client). We do NOT call GET /config here.
function applyChatProvidersSnapshot(event) {
    if (!event || !Array.isArray(event.providers)) return;
    chatProviders = event.providers;
    const select = document.getElementById("chat-provider-select");
    if (!select) return;
    // Chat select: text-capable providers only.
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
    // Sync per-slug flag from server snapshot.
    if (typeof event.per_slug_enabled === "boolean") {
        chatProviderPerSlug = event.per_slug_enabled;
        const perSlugCb = document.getElementById("cfg-provider-per-slug");
        if (perSlugCb) perSlugCb.checked = chatProviderPerSlug;
    }
    if (typeof event.allow_custom_model === "boolean") {
        chatCustomModelsEnabled = event.allow_custom_model;
        const customModelsCb = document.getElementById("cfg-custom-models");
        if (customModelsCb) customModelsCb.checked = chatCustomModelsEnabled;
    }
    // Detect a chat switch (slug OR thread): on switch, the sticky select value
    // belongs to the previous chat and must NOT leak in as a fallback (that
    // caused the select to keep the old provider until a manual refresh).
    // Same-chat re-pushes keep the sticky value so a provider-list change does
    // not flicker the selection.
    const snapKey = ((currentSite && currentSite.slug) || "") + "#" + getChatThreadId();
    const sameChat = (snapKey.charAt(0) !== "#" && snapKey === _lastSnapshotSlug);
    _lastSnapshotSlug = snapKey;
    const currentValue = sameChat ? (select.value || "") : "";
    select.innerHTML = providers.map(p => {
        const prefix = p.global ? '[Global] ' : '';
        return `<option value="${esc(p.name)}">${prefix}${esc(p.name || 'default')}</option>`;
    }).join("");
    // Server-remembered selection for this chat wins; then the sticky value
    // (same-slug snapshot re-push only); then the account default provider.
    const selected = event.selected_provider || "";
    // Connect pushes carry thread_id and precise selected_* for this chat;
    // broadcasts pass thread_id=nil (selected_* empty) — never let one of
    // those clobber a model the user just picked before its PUT round-trips.
    if (event.thread_id) {
        _chatSelectedModel = event.selected_model || "";
    }
    const preferred = selected || currentValue || (event.default_provider || "");
    if (preferred && [...select.options].some(o => o.value === preferred)) {
        select.value = preferred;
    }
    updateModelSelect();
    // Re-render usage with correct provider context_length now that aiProviders is populated.
    if (_lastChatUsage) updateChatUsage(_lastChatUsage);
}

function updateModelSelect() {
    const modelSelect = document.getElementById("chat-model-select");
    const providerName = document.getElementById("chat-provider-select").value || "";
    const provider = (chatProviders || []).find(p => p.name === providerName);
    const models = chatCustomModelsEnabled && provider && Array.isArray(provider.custom_models)
        ? provider.custom_models : [];
    if (!models.length) {
        modelSelect.style.display = "none";
        modelSelect.innerHTML = "";
    } else {
        const built = buildModelSelectOptions(models);
        modelSelect.innerHTML = built.html;
        const preferred = _chatSelectedModel || (provider && provider.model) || "";
        modelSelect.value = models.some(m => (typeof m === "string" ? m : m && m.id) === preferred) ? preferred : "";
        modelSelect.style.display = "";
    }
    if (typeof updateChatItemCount === "function") updateChatItemCount();
}


function getSelectedModel() {
    const modelSelect = document.getElementById("chat-model-select");
    if (modelSelect.style.display !== "none" && modelSelect.value) return modelSelect.value;
    return undefined;
}

function updateProviderModelSelect(key, providers, prefs) {
    // Fork only selects a provider; its model comes from that provider's config.
    if (key === "fork") return;
    // Every provider (including SAP AI Core) now uses a single configured model.
    // No per-provider model dropdown here.
    const modelSelect = document.getElementById("cfg-default-model-" + key);
    modelSelect.innerHTML = "";
    modelSelect.classList.add("hidden");
}

["ws-agent", "slug-agent", "cron", "ai-client", "fork"].forEach(key => {
    document.getElementById("cfg-default-provider-" + key).addEventListener("change", () => {
        updateProviderModelSelect(key);
    });
});

function closeConfig() {
    document.getElementById("config-view").classList.add("hidden");
    document.getElementById("config-view-backdrop").classList.add("hidden");
    // Token dialogs live outside #config-view. Close them before hiding Settings;
    // otherwise a native modal dialog keeps its top-layer backdrop and blocks all
    // pointer/keyboard events after the Settings panel disappears.
    ["dialog-token-edit", "dialog-token-create"].forEach((id) => {
        const dialog = document.getElementById(id);
        if (dialog && dialog.open) dialog.close();
    });
    _editingTokenId = null;
    if (_hashBeforeSettings) {
        history.replaceState(null, "", location.pathname + _hashBeforeSettings);
    } else {
        history.replaceState(null, "", location.pathname);
    }
    _hashBeforeSettings = null;
    if (typeof syncMobileBottomNav === "function") syncMobileBottomNav();
    if (typeof syncMobileHeaderControls === "function") syncMobileHeaderControls("files");
}

// Backup / Restore
let lastBackupTime = 0;

async function showTrashDialog() {
    const dialog = document.getElementById("dialog-trash");
    const list = document.getElementById("trash-list");
    list.innerHTML = "<p style='color:#888'>Loading...</p>";
    dialog.showModal();
    try {
        const data = await api("GET", "/trash");
        const items = data.items || [];
        if (items.length === 0) {
            list.innerHTML = "<p style='color:#888'>Recycle bin is empty</p>";
            return;
        }
        list.innerHTML = "";
        items.forEach(item => {
            const row = document.createElement("div");
            row.className = "trash-item";
            const date = new Date(item.deleted_at * 1000).toLocaleString();
            row.innerHTML = `
                <div class="trash-item-info">
                    <span class="trash-item-name">${esc(item.name || item.slug)}</span>
                    <span class="trash-item-slug">/${esc(item.slug)}</span>
                    <span class="trash-item-date">${date}</span>
                </div>
                <div class="trash-item-actions">
                    <button class="btn-restore-trash" data-name="${esc(item.trash_name)}">Restore</button>
                    <button class="btn-purge-trash" data-name="${esc(item.trash_name)}">Delete</button>
                </div>
            `;
            list.appendChild(row);
        });
        list.querySelectorAll(".btn-restore-trash").forEach(btn => {
            btn.onclick = async () => {
                const name = btn.dataset.name;
                try {
                    await api("POST", "/trash/" + name + "/restore", {});
                } catch (e) {
                    if (e.status === 409) {
                        if (!await confirmModal("Slug already exists. Overwrite?")) return;
                        await api("POST", "/trash/" + name + "/restore", {force: true});
                    } else { alert(e.message || "Restore failed"); return; }
                }
                loadSites();
                showTrashDialog();
            };
        });
        list.querySelectorAll(".btn-purge-trash").forEach(btn => {
            btn.onclick = async () => {
                if (!await confirmModal("Permanently delete? This cannot be undone.")) return;
                await api("DELETE", "/trash/" + btn.dataset.name);
                showTrashDialog();
            };
        });
    } catch (e) {
        list.innerHTML = "<p style='color:#c00'>Failed to load trash</p>";
    }
}

async function doBackup() {
    const overlay = document.createElement("div");
    overlay.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.5);z-index:99999;display:flex;align-items:center;justify-content:center;flex-direction:column;gap:12px";
    overlay.innerHTML = `
        <div style="color:#fff;font-size:1.2em" id="backup-label">Backing up...</div>
        <div style="width:300px;height:6px;background:rgba(255,255,255,.2);border-radius:3px;overflow:hidden">
            <div id="backup-progress" style="width:0%;height:100%;background:#4fc3f7;transition:width .2s"></div>
        </div>
        <div style="color:rgba(255,255,255,.7);font-size:.85em" id="backup-size"></div>
    `;
    document.body.appendChild(overlay);
    const bar = document.getElementById("backup-progress");
    const label = document.getElementById("backup-label");
    const sizeEl = document.getElementById("backup-size");

    try {
        const resp = await fetch(API + "/backup", {method: "POST"});
        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            throw new Error(err.error || resp.statusText);
        }
        const total = parseInt(resp.headers.get("Content-Length") || "0", 10);
        const reader = resp.body.getReader();
        const chunks = [];
        let received = 0;

        while (true) {
            const {done, value} = await reader.read();
            if (done) break;
            chunks.push(value);
            received += value.length;
            if (total) {
                const pct = Math.min(100, Math.round(received / total * 100));
                bar.style.width = pct + "%";
                sizeEl.textContent = (received / 1024 / 1024).toFixed(1) + " / " + (total / 1024 / 1024).toFixed(1) + " MB";
            } else {
                sizeEl.textContent = (received / 1024 / 1024).toFixed(1) + " MB";
            }
        }

        bar.style.width = "100%";
        label.textContent = "Download complete";

        const blob = new Blob(chunks);
        const url = URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = url;
        a.download = resp.headers.get("Content-Disposition")?.match(/filename=(.+)/)?.[1] || "luan-backup.tar.gz";
        a.click();
        URL.revokeObjectURL(url);
        lastBackupTime = Date.now();
        showToast("Backup downloaded", "success");
    } catch (e) {
        // Global top-bar action: no form to anchor an inline message to.
        showToast(tr("Backup failed: ") + e.message, "error");
    } finally {
        overlay.remove();
    }
}

let restoreFile = null;

function showRestoreDialog() {
    const hasSites = document.getElementById("site-list").children.length > 0;
    if (hasSites && Date.now() - lastBackupTime > 10 * 60 * 1000) {
        showToast("Run a backup before restoring", "error");
        return;
    }
    restoreFile = null;
    document.getElementById("restore-file-input").value = "";
    document.getElementById("restore-file-name").textContent = "";
    document.getElementById("restore-status").classList.add("hidden");
    document.getElementById("btn-restore-confirm").classList.add("hidden");
    document.getElementById("dialog-restore").showModal();
}

function setupRestoreDropZone() {
    const zone = document.getElementById("restore-step-upload");
    zone.addEventListener("dragover", (e) => { e.preventDefault(); zone.classList.add("drag-over"); });
    zone.addEventListener("dragleave", () => { zone.classList.remove("drag-over"); });
    zone.addEventListener("drop", (e) => {
        e.preventDefault();
        zone.classList.remove("drag-over");
        const file = e.dataTransfer.files[0];
        if (file) setRestoreFile(file);
    });
}

function setRestoreFile(file) {
    if (!file) return;
    restoreFile = file;
    document.getElementById("restore-file-name").textContent = file.name;
    document.getElementById("btn-restore-confirm").classList.remove("hidden");
}

function onRestoreFileChange() {
    setRestoreFile(document.getElementById("restore-file-input").files[0]);
}

async function doRestore() {
    const file = restoreFile;
    if (!file) return;

    const statusEl = document.getElementById("restore-status");
    statusEl.classList.remove("hidden");
    statusEl.textContent = "Restoring...";
    statusEl.className = "restore-status running";

    try {
        const buffer = await file.arrayBuffer();
        const resp = await fetch(API + "/restore", {
            method: "POST",
            headers: {"Content-Type": "application/octet-stream"},
            body: buffer,
        });
        const ct = resp.headers.get("content-type") || "";
        if (!ct.includes("application/json")) throw new Error(resp.status + " " + resp.statusText);
        const data = await resp.json();
        if (!resp.ok) throw new Error(data.error || "restore failed");
        statusEl.className = "restore-status success";
        statusEl.textContent = "Restored: " + data.restored.join(", ");
        document.getElementById("btn-restore-confirm").classList.add("hidden");
        loadSites();
        setTimeout(() => document.getElementById("dialog-restore").close(), 2000);
    } catch (e) {
        statusEl.className = "restore-status failed";
        statusEl.textContent = "Error: " + e.message;
    }
}

// Cron Jobs
let cronJobs = [];
let cronEditId = null;

function toggleCron() {
    const panel = document.getElementById("cron-panel");
    const widgetsPanel = document.getElementById("widgets-panel");
    if (panel.classList.contains("hidden")) {
        if (widgetsPanel) widgetsPanel.classList.add("hidden");
        if (panelSlug.cron !== currentSite.slug) {
            cronJobs = [];
            renderCronJobs();
            renderCronLogs([]);
            panelSlug.cron = currentSite.slug;
        }
        panel.classList.remove("hidden");
        loadCronJobs();
    } else {
        panel.classList.add("hidden");
    }
    syncHeaderPanelButtons();
}

function closeCron() {
    document.getElementById("cron-panel").classList.add("hidden");
    syncHeaderPanelButtons();
}

async function loadCronJobs() {
    if (!currentSite) return;
    try {
        cronJobs = await api("GET", "/sites/" + currentSite.slug + "/cron");
        if (!Array.isArray(cronJobs)) cronJobs = [];
    } catch (e) { cronJobs = []; }
    renderCronJobs();
    loadCronLogs();
}

async function loadCronLogs() {
    if (!currentSite) return;
    try {
        const logs = await api("GET", "/sites/" + currentSite.slug + "/cron/logs");
        renderCronLogs(Array.isArray(logs) ? logs : []);
    } catch (e) { renderCronLogs([]); }
}

function renderCronJobs() {
    const container = document.getElementById("cron-jobs");
    if (cronJobs.length === 0) {
        container.innerHTML = '<p class="hint">No cron jobs configured</p>';
        return;
    }
    container.innerHTML = cronJobs.map(job => `
        <div class="cron-job-item" id="cron-item-${job.id}">
            <div class="cron-job-info">
                <strong>${esc(job.name)}</strong>
                <span class="cron-schedule">${esc(job.schedule)}</span>
                <span class="cron-type">${esc(job.type || "agent")}</span>
                <span class="cron-type">${esc(tr("Runs"))}: ${Number(job.run_count || 0)} / ${Number(job.max_runs || 0) > 0 ? Number(job.max_runs) : "∞"}</span>
            </div>
            <div class="cron-job-actions">
                <label class="toggle-label"><input type="checkbox" ${job.enabled ? "checked" : ""} onchange="toggleCronJob('${job.id}', this.checked)"><span class="toggle-text">${job.enabled ? "On" : "Off"}</span></label>
                <button id="btn-run-${job.id}" onclick="runCronJob('${job.id}')" title="${tr("Run Now")}">${tr("Run")}</button>
                <button onclick="editCronJob('${job.id}')" title="${tr("Edit")}">${tr("Edit")}</button>
                <button onclick="deleteCronJob('${job.id}')" title="${tr("Delete")}">${tr("Del")}</button>
            </div>
            <div class="cron-job-status hidden" id="cron-status-${job.id}"></div>
        </div>
    `).join("");
}

function renderCronLogs(logs) {
    const container = document.getElementById("cron-logs");
    if (logs.length === 0) {
        container.innerHTML = '<p class="hint">No execution logs</p>';
        return;
    }
    const recent = logs.slice(-10).reverse();
    const tzOpts = currentUserTimezone ? {timeZone: currentUserTimezone} : undefined;
    container.innerHTML = recent.map(log => {
        const time = new Date(log.started_at * 1000).toLocaleString(undefined, tzOpts);
        let status = log.status;
        let displaySummary = log.summary || "";
        if (status === "error" && displaySummary === "GitHub Copilot not configured: sign in in Settings") {
            displaySummary = tr("GitHub Copilot not configured: sign in in Settings");
        }
        let statusLabel = status;
        // lua job 返回含 error 字段的 table → 视为失败, status 显示 error 内容
        if (status === "ok" && displaySummary.startsWith("{")) {
            try {
                const parsed = JSON.parse(displaySummary);
                if (parsed && typeof parsed.error === "string") {
                    status = "error";
                    statusLabel = parsed.error.length > 30 ? parsed.error.substring(0, 30) + "…" : parsed.error;
                }
            } catch {}
        }
        const statusClass = status === "ok" ? "log-ok" : "log-error";
        return `<details class="cron-log-item ${statusClass}"><summary><span class="log-time">${time}</span> <strong>${esc(log.job_name || log.job_id)}</strong> <span class="log-status">${esc(statusLabel)}</span></summary><div class="log-summary markdown-body">${renderMarkdown(displaySummary)}</div></details>`;
    }).join("");
}

function showCronDialog(job) {
    clearCronValidation();
    cronEditId = job ? job.id : null;
    document.getElementById("cron-dialog-title").textContent = job ? tr("Edit Cron Job") : tr("New Cron Job");
    document.getElementById("cron-input-name").value = job ? job.name : "";
    document.getElementById("cron-input-type").value = job ? (job.type || "agent") : "agent";
    document.getElementById("cron-input-schedule").value = job ? job.schedule : "";
    document.getElementById("cron-input-prompt").value = job ? (job.prompt || "") : "";
    document.getElementById("cron-input-max-iter").value = job ? (job.max_iterations || "") : "";
    document.getElementById("cron-input-max-runs").value = job && Number(job.max_runs || 0) > 0 ? job.max_runs : "";
    const provSelect = document.getElementById("cron-input-provider");
    const chatSelect = document.getElementById("chat-provider-select");
    provSelect.innerHTML = chatSelect.innerHTML;
    provSelect.value = job ? (job.provider || "") : "";
    document.getElementById("cron-input-method").value = job ? (job.method || "GET") : "GET";
    document.getElementById("cron-input-path").value = job ? (job.path || "") : "";
    document.getElementById("cron-input-body").value = job ? (job.body || "") : "";
    document.getElementById("cron-input-script").value = job ? (job.script || "") : "";
    updateCronTypeFields();
    document.getElementById("dialog-cron-job").showModal();
}

function updateCronTypeFields() {
    const type = document.getElementById("cron-input-type").value;
    document.getElementById("cron-agent-fields").classList.toggle("hidden", type !== "agent");
    document.getElementById("cron-http-fields").classList.toggle("hidden", type !== "http");
    document.getElementById("cron-lua-fields").classList.toggle("hidden", type !== "lua");
}

function clearCronValidation() {
    const errors = document.getElementById("cron-validation-errors");
    errors.replaceChildren();
    errors.classList.add("hidden");
    document.querySelectorAll('#cron-job-form [aria-invalid]').forEach(field => field.removeAttribute("aria-invalid"));
}

// Match the scheduler's numeric list/range and wildcard/range step syntax.
function validCronSchedule(schedule) {
    const fields = schedule.trim().split(/\s+/);
    const bounds = [[0, 59], [0, 23], [1, 31], [1, 12], [0, 6]];
    if (fields.length !== bounds.length) return false;
    return fields.every((field, index) => {
        if (field === "*") return true;
        const [minimum, maximum] = bounds[index];
        return field.split(",").every(part => {
            const match = /^(\*|\d+(?:-\d+)?)(?:\/(\d+))?$/.exec(part);
            if (!match) return false;
            const base = match[1];
            if (match[2] !== undefined && (!Number.isSafeInteger(Number(match[2])) || Number(match[2]) < 1
                || (base !== "*" && !base.includes("-")))) return false;
            if (base === "*") return match[2] !== undefined;
            const range = base.split("-").map(Number);
            return range.every(n => Number.isSafeInteger(n) && n >= minimum && n <= maximum)
                && (range.length === 1 || range[0] <= range[1]);
        });
    });
}

function validateCronForm() {
    clearCronValidation();
    const errors = [];
    const value = id => document.getElementById(id).value.trim();
    const required = (id, message) => {
        if (!value(id)) errors.push({id, message});
    };
    required("cron-input-name", "Name is required.");
    required("cron-input-schedule", "Schedule is required.");
    const schedule = value("cron-input-schedule");
    if (schedule && schedule.split(/\s+/).length !== 5) {
        errors.push({id: "cron-input-schedule", message: "Schedule must contain five Cron fields."});
    } else if (schedule && !validCronSchedule(schedule)) {
        errors.push({id: "cron-input-schedule", message: "Schedule contains an invalid Cron field."});
    }
    const type = value("cron-input-type");
    if (type === "agent") required("cron-input-prompt", "Prompt is required.");
    if (type === "http") required("cron-input-path", "Path is required.");
    if (type === "lua") required("cron-input-script", "Script is required.");
    const integer = (id, minimum, maximum, message) => {
        const field = document.getElementById(id);
        const text = value(id);
        if (field.validity.badInput || (text && (!/^\d+$/.test(text) || !Number.isSafeInteger(Number(text))
            || Number(text) < minimum || Number(text) > maximum))) errors.push({id, message});
    };
    if (type === "agent") integer("cron-input-max-iter", 1, 500, "Max Iterations must be an integer from 1 to 500.");
    integer("cron-input-max-runs", 0, Number.MAX_SAFE_INTEGER, "Max Scheduled Runs must be a non-negative integer.");
    if (!errors.length) return true;
    const list = document.getElementById("cron-validation-errors");
    for (const error of errors) {
        const item = document.createElement("li");
        item.dataset.i18nText0 = error.message;
        item.textContent = tr(error.message);
        list.appendChild(item);
        document.getElementById(error.id).setAttribute("aria-invalid", "true");
    }
    list.classList.remove("hidden");
    document.getElementById(errors[0].id).focus();
    return false;
}

async function saveCronJob() {
    if (!validateCronForm()) return;
    if (!currentSite) {
        showToast(tr("Site is required."), "error");
        return;
    }
    const type = document.getElementById("cron-input-type").value;
    const data = {
        name: document.getElementById("cron-input-name").value.trim(),
        type: type,
        schedule: document.getElementById("cron-input-schedule").value.trim(),
    };
    if (type === "agent") {
        data.prompt = document.getElementById("cron-input-prompt").value;
        data.provider = document.getElementById("cron-input-provider").value || "";
        const maxIter = document.getElementById("cron-input-max-iter").value.trim();
        if (maxIter) data.max_iterations = parseInt(maxIter);
    }
    const maxRuns = document.getElementById("cron-input-max-runs").value.trim();
    if (maxRuns) data.max_runs = parseInt(maxRuns);
    else data.max_runs = 0;
    if (type === "lua") {
        data.script = document.getElementById("cron-input-script").value;
    } else if (type === "http") {
        data.method = document.getElementById("cron-input-method").value;
        data.path = document.getElementById("cron-input-path").value.trim();
        data.body = document.getElementById("cron-input-body").value;
    }

    try {
        if (cronEditId) {
            await api("PUT", "/sites/" + currentSite.slug + "/cron/" + cronEditId, data);
        } else {
            await api("POST", "/sites/" + currentSite.slug + "/cron", data);
        }
        document.getElementById("dialog-cron-job").close();
        loadCronJobs();
    } catch (e) {
        alert(e.message);
    }
}

function editCronJob(id) {
    const job = cronJobs.find(j => j.id === id);
    if (job) showCronDialog(job);
}

async function toggleCronJob(id, enabled) {
    if (!currentSite) return;
    try {
        await api("PUT", "/sites/" + currentSite.slug + "/cron/" + id, {enabled});
        loadCronJobs();
    } catch (e) { showToast("Error: " + e.message); }
}

async function runCronJob(id) {
    if (!currentSite) return;
    const btn = document.getElementById("btn-run-" + id);
    const statusEl = document.getElementById("cron-status-" + id);
    if (btn) { btn.disabled = true; btn.textContent = "Run..."; }
    if (statusEl) { statusEl.classList.remove("hidden"); statusEl.className = "cron-job-status running"; statusEl.textContent = "Dispatched, running in background..."; }
    try {
        await api("POST", "/sites/" + currentSite.slug + "/cron/" + id + "/run");
        if (statusEl) setTimeout(() => statusEl.classList.add("hidden"), 3000);
    } catch (e) {
        if (statusEl) { statusEl.className = "cron-job-status failed"; statusEl.textContent = "Error: " + e.message; setTimeout(() => statusEl.classList.add("hidden"), 5000); }
    }
    if (btn) { btn.disabled = false; btn.textContent = "Run"; }
}

async function deleteCronJob(id) {
    if (!await confirmModal("Delete this cron job?")) return;
    if (!currentSite) return;
    try {
        await api("DELETE", "/sites/" + currentSite.slug + "/cron/" + id);
        loadCronJobs();
    } catch (e) { showToast("Error: " + e.message); }
}

// Site agent moved to /_agent/


// Event bindings
document.getElementById("btn-add-site").onclick = showNewSiteDialog;
document.getElementById("btn-add-folder").onclick = createSiteFolder;
document.querySelectorAll("[data-new-site-mode]").forEach((button) => {
    button.onclick = () => setNewSiteMode(button.dataset.newSiteMode);
});
const cloneUrlInput = document.getElementById("input-clone-url");
if (cloneUrlInput) {
    cloneUrlInput.addEventListener("input", updateCloneIdentityFromUrl);
    cloneUrlInput.addEventListener("change", updateCloneIdentityFromUrl);
}
document.getElementById("btn-cancel-site").onclick = () => {
    if (siteImportInFlight) return;
    if (cloneOperationId) { cancelCloneSite(); return; }
    document.getElementById("dialog-new-site").close();
};
document.getElementById("btn-confirm-site").onclick = (e) => {
    e.preventDefault();
    if (siteImportInFlight || cloneOperationId) return;
    createSite();
};
const newSiteDialog = document.getElementById("dialog-new-site");
if (newSiteDialog) {
    newSiteDialog.addEventListener("cancel", (e) => {
        if (siteImportInFlight) e.preventDefault();
    });
    newSiteDialog.addEventListener("close", () => {
        if (!siteImportInFlight) setSiteImportUiIdle();
    });
}
async function emptyCurrentSiteTrash() {
    if (!currentSite || !currentSite.slug) return;
    const confirmed = await confirmModal(
        tr("Empty this site's recycle bin? All items in .trash will be permanently deleted and cannot be restored."),
        {title: tr("Empty Recycle Bin"), okLabel: tr("Empty Recycle Bin"), danger: true}
    );
    if (!confirmed) return;
    try {
        const result = await api("POST", "/sites/" + currentSite.slug + "/trash/clear", {});
        showToast(tr("Recycle bin emptied") + " (" + String(result.cleared || 0) + " " + tr("items") + ")");
        loadFiles();
    } catch (e) {
        showToast(tr("Failed to empty recycle bin") + ": " + (e.message || "error"));
    }
}

document.getElementById("btn-delete-site").onclick = deleteSite;
document.getElementById("btn-rename-site").onclick = showRenameSiteDialog;
document.getElementById("btn-download-site").onclick = downloadCurrentSite;
document.getElementById("btn-empty-trash").onclick = emptyCurrentSiteTrash;
document.getElementById("btn-clear-file-history").onclick = async () => {
    if (!currentSite || !currentSite.slug) return;
    const slug = currentSite.slug;
    const confirmed = await confirmModal(
        tr("Clear this site's file operation history? Recorded contents cannot be recovered afterwards. Files, recycle bin and chat are not affected."),
        {title: tr("Clear File Operation History"), okLabel: tr("Clear File Operation History"), danger: true}
    );
    if (!confirmed) return;
    try {
        const result = await api("POST", "/sites/" + encodeURIComponent(slug) + "/file-history/clear", {});
        showToast(tr("File operation history cleared") + " (" + String(result.cleared || 0) + ")");
    } catch (e) {
        showToast(tr("Failed to clear file operation history") + ": " + (e.message || "error"));
    }
};
document.getElementById("btn-compact-database").onclick = async () => {
    if (!currentSite || !currentSite.slug) return;
    const slug = currentSite.slug;
    const confirmed = await confirmModal(
        tr("Compact this site's .chat.db to reclaim unused disk space? No records are deleted. Large databases may take time and require extra temporary disk space."),
        {title: tr("Compact Database"), okLabel: tr("Compact Database")}
    );
    if (!confirmed) return;
    const button = document.getElementById("btn-compact-database");
    button.disabled = true;
    showToast(tr("Compacting database…"));
    try {
        await api("POST", "/sites/" + encodeURIComponent(slug) + "/database/compact", {});
        showToast(tr("Database compacted"));
        if (currentSite && currentSite.slug === slug) loadFiles();
    } catch (e) {
        showToast(tr("Failed to compact database") + ": " + (e.message || "error"));
    } finally { button.disabled = false; }
};
document.getElementById("btn-slug-access").onclick = () => openSlugAccess(currentSite);
document.getElementById("btn-cancel-rename").onclick = () => document.getElementById("dialog-rename-site").close();

// New-site dialog drag-drop / file picker for importing a site archive.
// Selecting a file just stages it; the actual upload happens when the user
// clicks Create/Import so they can fill in Name/Slug overrides first.
(function() {
    const zone = document.getElementById("site-upload-zone");
    const input = document.getElementById("site-upload-input");
    const pick = document.getElementById("btn-pick-site-archive");
    if (!zone || !input || !pick) return;
    pick.onclick = () => input.click();
    input.onchange = () => {
        const f = input.files && input.files[0];
        input.value = "";
        if (f) setPendingSiteArchive(f);
    };
    ["dragenter", "dragover"].forEach(evt => {
        zone.addEventListener(evt, e => { e.preventDefault(); e.stopPropagation(); zone.classList.add("drag-over"); });
    });
    ["dragleave", "drop"].forEach(evt => {
        zone.addEventListener(evt, e => { e.preventDefault(); e.stopPropagation(); zone.classList.remove("drag-over"); });
    });
    zone.addEventListener("drop", e => {
        const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
        if (f) setPendingSiteArchive(f);
    });
})();
document.getElementById("btn-confirm-rename").onclick = (e) => { e.preventDefault(); renameSite(); };
document.getElementById("btn-new-file").onclick = newFile;
document.getElementById("btn-new-dir").onclick = newDir;
document.getElementById("btn-link-dir").onclick = linkDir;
document.getElementById("btn-save").onclick = () => {
    saveFile().catch((e) => showToast(String(e.message || e)));
};
document.getElementById("btn-close-editor").onclick = () => {
    closeEditor().catch((e) => showToast(String(e.message || e)));
};
(function bindEditorDirty() {
    const el = document.getElementById("editor");
    if (!el) return;
    el.addEventListener("input", () => {
        updateEditorHighlight(el.value);
        updateEditorDirtyUI();
    });
    el.addEventListener("scroll", syncEditorHighlightScroll);
})();

document.getElementById("btn-conflict-cancel").onclick = () => document.getElementById("dialog-conflict").close();
document.getElementById("btn-conflict-reuse").onclick = () => resolveConflict("reuse");
document.getElementById("btn-conflict-reset").onclick = () => resolveConflict("reset");
// View segment control (None / Files / Preview) — direct selection instead of
// cycling through a single toggle button.
(function bindViewSegment() {
    const seg = document.getElementById("view-segment");
    if (!seg) return;
    seg.querySelectorAll("button").forEach(b => {
        b.onclick = async () => {
            const target = b.dataset.view;
            if (getContentView() === target) return;
            if (!(await confirmLeaveEditorIfDirty())) return;
            setContentView(target);
        };
    });
    updateViewSegment();
})();
document.getElementById("btn-agent").onclick = toggleChat;
document.getElementById("btn-cron").onclick = toggleCron;

// ---- Agent Memory panel (site scope) ----
function getChatProviderContextLength() {
    try {
        const name = document.getElementById("chat-provider-select")?.value;
        const list = chatProviders || [];
        const p = list.find(x => x && x.name === name) || list[0];
        return (p && p.context_length) ? Number(p.context_length) : null;
    } catch { return null; }
}
function getChatProviderMaxItems() {
    try {
        const name = document.getElementById("chat-provider-select")?.value;
        const list = chatProviders || [];
        const p = list.find(x => x && x.name === name) || list[0];
        return (p && p.max_items) ? Number(p.max_items) : null;
    } catch { return null; }
}
// Live message-count indicator next to the "Agent" title. Counts the messages
// currently in the conversation (chatMessages) — computed locally, updated as
// SSE frames (user echo / assistant / tool_calls / tool) grow the array. The
// user's own message is NOT optimistically added on send; it is counted when
// the server echoes it back. When the provider sets a max_items cap, shows
// "n / cap" and highlights as it nears the compact threshold (0.9).
function updateChatItemCount() {
    const el = document.getElementById("chat-item-count");
    if (!el) return;
    const n = Array.isArray(chatMessages) ? chatMessages.length : 0;
    if (n === 0) { el.textContent = ""; el.className = "chat-item-count"; return; }
    const cap = getChatProviderMaxItems();
    if (cap && cap > 0) {
        el.textContent = n + " / " + cap;
        el.classList.toggle("near-cap", n >= Math.floor(cap * 0.9));
    } else {
        el.textContent = String(n);
        el.classList.remove("near-cap");
    }
}
let siteMemoryPanel = null;
function getSiteMemoryPanel() {
    if (!siteMemoryPanel && window.LuanMemoryPanel) {
        siteMemoryPanel = window.LuanMemoryPanel.createMemoryPanel({
            scope: "site",
            api,
            getSlug: () => currentSite && currentSite.slug,
            getContextLength: getChatProviderContextLength,
            tr: (s) => (window.LuanI18n ? window.LuanI18n.t(s) : s),
            toast: showToast,
        });
    }
    return siteMemoryPanel;
}
const btnMemoryChat = document.getElementById("btn-memory-chat");
if (btnMemoryChat) {
    btnMemoryChat.onclick = async () => {
        if (!currentSite) { showToast("Select a site first"); return; }
        const panel = getSiteMemoryPanel();
        if (!panel) { showToast("Memory panel unavailable"); return; }
        try { await panel.open(); } catch (e) { showToast(String(e.message || e)); }
    };
}

document.getElementById("btn-add-cron").onclick = () => showCronDialog(null);
document.getElementById("btn-refresh-cron-logs").onclick = async () => {
    const btn = document.getElementById("btn-refresh-cron-logs");
    btn.disabled = true;
    try { await loadCronLogs(); } finally { btn.disabled = false; }
};
document.getElementById("btn-cron-cancel").onclick = () => document.getElementById("dialog-cron-job").close();
document.getElementById("cron-job-form").onsubmit = (e) => { e.preventDefault(); saveCronJob(); };
document.getElementById("cron-job-form").oninput = clearCronValidation;
document.getElementById("cron-input-type").onchange = () => { clearCronValidation(); updateCronTypeFields(); };

// Site Logs popup
let siteLogsPopup = null;
document.getElementById("btn-site-logs").onclick = toggleSiteLogs;

function toggleSiteLogs() {
    if (siteLogsPopup) { siteLogsPopup.close(); siteLogsPopup = null; return; }
    if (!currentSite) return;
    const popup = document.createElement("div");
    popup.className = "conv-popup site-logs-popup";
    popup.style.width = "500px";
    popup.style.height = "400px";
    popup.style.left = Math.max(12, (window.innerWidth - 500) / 2) + "px";
    popup.style.top = Math.max(12, (window.innerHeight - 400) / 2) + "px";
    popup.innerHTML = `<div class="conv-popup-header">
        <span class="conv-popup-title">Logs: ${esc(currentSite.slug)}</span>
        <label class="site-logs-auto-refresh"><input type="checkbox"> Auto refresh</label>
        <button class="site-logs-refresh" title="Refresh">↻</button>
        <button class="conv-popup-close">&times;</button>
    </div><div class="site-logs-body"></div>`;
    document.body.appendChild(popup);

    const header = popup.querySelector(".conv-popup-header");
    const body = popup.querySelector(".site-logs-body");
    const closeBtn = popup.querySelector(".conv-popup-close");
    const refreshBtn = popup.querySelector(".site-logs-refresh");
    const autoRefresh = popup.querySelector(".site-logs-auto-refresh input");
    let autoRefreshTimer = null;

    const stopAutoRefresh = () => {
        if (autoRefreshTimer !== null) {
            clearInterval(autoRefreshTimer);
            autoRefreshTimer = null;
        }
    };
    const syncAutoRefresh = () => {
        stopAutoRefresh();
        if (autoRefresh.checked) autoRefreshTimer = setInterval(() => loadSiteLogsInto(body), 2000);
    };

    // Drag
    let dragX, dragY, startLeft, startTop;
    header.addEventListener("mousedown", e => {
        if (e.target.closest("button, label")) return;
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

    autoRefresh.onchange = syncAutoRefresh;
    closeBtn.onclick = () => { stopAutoRefresh(); popup.remove(); siteLogsPopup = null; };
    refreshBtn.onclick = () => loadSiteLogsInto(body);

    loadSiteLogsInto(body);
    siteLogsPopup = { el: popup, close() { stopAutoRefresh(); popup.remove(); siteLogsPopup = null; } };
}

async function loadSiteLogsInto(container) {
    if (!currentSite) return;
    try {
        const logs = await api("GET", "/sites/" + currentSite.slug + "/logs?count=50");
        if (!Array.isArray(logs) || logs.length === 0) {
            container.innerHTML = '<p class="hint">No logs</p>';
            return;
        }
        container.innerHTML = logs.map(entry => {
            const time = entry.time || "";
            const levelClass = entry.level === "error" ? "log-error" : entry.level === "warn" ? "log-warn" : "";
            const msg = esc(entry.msg || entry.message || "");
            return `<div class="site-log-entry ${levelClass}"><span class="log-time">${esc(time)}</span> ${msg}</div>`;
        }).join("");
        container.scrollTop = container.scrollHeight;
    } catch {
        container.innerHTML = '<p class="hint">Failed to load logs</p>';
    }
}

// --- Widgets panel (current site only; preview mounts ui_runtime) ---
let widgetsData = null;
let widgetsLiveData = null;
let widgetViewCtx = null; // {slug, id, live?}
let widgetsSearchTimer = null;
let widgetsLoadSeq = 0; // drop stale list responses after site switch
let widgetPreviewRegistry = (typeof createCardRegistry === "function") ? createCardRegistry() : null;
let widgetPreviewBus = null;

function widgetsSlugQuery(extra) {
    if (!currentSite || !currentSite.slug) return "";
    let q = "slug=" + encodeURIComponent(currentSite.slug);
    if (extra && extra.q) q += "&q=" + encodeURIComponent(extra.q);
    return "?" + q;
}

function ensureWidgetPreviewBus() {
    if (widgetPreviewBus || typeof createUiEventBus !== "function") return widgetPreviewBus;
    widgetPreviewBus = createUiEventBus({ registry: widgetPreviewRegistry });
    widgetPreviewBus.setSend(function (payload) {
        if (!widgetViewCtx || !widgetViewCtx.slug || !widgetViewCtx.id) return false;
        if (!payload || payload.type !== "ui_event_batch") return false;
        const slug = widgetViewCtx.slug;
        const id = widgetViewCtx.id;
        const url = API + "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id) + "/event";
        fetch(url, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ events: payload.events || [] }),
            credentials: "same-origin",
        }).then(async (r) => {
            let data = null;
            try { data = JSON.parse(await r.text()); } catch (_) { data = null; }
            if (!data) return;
            if (data.ok === false) {
                const errS = String(data.error || "ui_event failed");
                const el = widgetPreviewRegistry && widgetPreviewRegistry.get(id);
                if (data.broken || errS.indexOf("broken") === 0) {
                    if (el && widgetPreviewRegistry && typeof widgetPreviewRegistry.markBroken === "function") {
                        widgetPreviewRegistry.markBroken(el, data.broken_error || errS.replace(/^broken:\s*/, ""));
                    }
                    if (widgetPreviewBus && typeof widgetPreviewBus.dropCard === "function") {
                        widgetPreviewBus.dropCard(id);
                    }
                } else if (typeof showToast === "function") {
                    showToast(errS);
                }
                return;
            }
            applyWidgetPreviewPatch(data.patch);
        }).catch((e) => {
            if (typeof showToast === "function") showToast("Widget event failed: " + (e.message || e));
        });
        return true;
    });
    const bodyEl = document.getElementById("widget-view-body");
    if (bodyEl) widgetPreviewBus.bind(bodyEl);
    return widgetPreviewBus;
}

function applyWidgetPreviewPatch(patch) {
    if (!patch || !patch.card_id || typeof applyUiPatch !== "function") return;
    if (patch.set && typeof rememberUiPatchSet === "function") {
        rememberUiPatchSet(patch.card_id, patch.set);
    }
    const el = widgetPreviewRegistry && widgetPreviewRegistry.get(patch.card_id);
    if (el) applyUiPatch(el, patch, { bus: widgetPreviewBus, force: !!patch.force });
    if (patch.client_actions && typeof runClientActions === "function") {
        runClientActions(patch.client_actions, {
            registry: widgetPreviewRegistry,
            toast: typeof showToast === "function" ? showToast : null,
            sendChat: function (text) {
                if (typeof sendChatImmediate === "function") sendChatImmediate(text, {});
            },
            reloadUi: function () {
                if (typeof reloadPreview === "function") reloadPreview();
            },
            reloadChat: function () {
                if (typeof loadChatHistory === "function") loadChatHistory();
            },
        });
    }
}

function mountWidgetPreviewCard(bodyEl, ui, patch, brokenErr) {
    ensureWidgetPreviewBus();
    if (widgetPreviewRegistry && typeof widgetPreviewRegistry.reset === "function") {
        widgetPreviewRegistry.reset();
    }
    let html = "";
    try {
        if (typeof renderChatUiCard === "function") html = renderChatUiCard(ui);
    } catch (e) { html = ""; }
    if (!html) {
        bodyEl.innerHTML = '<pre class="widgets-json">' + esc(JSON.stringify(ui, null, 2)) + '</pre>';
        return;
    }
    bodyEl.innerHTML = html;
    const card = bodyEl.querySelector(".chat-ui-card");
    if (card && widgetPreviewRegistry) {
        widgetPreviewRegistry.register(card, (ui && ui.id) || card.getAttribute("data-ui-id"));
    }
    if (typeof chatUiHydrateLists === "function") chatUiHydrateLists(bodyEl);
    if (typeof chatUiHydrateTables === "function") chatUiHydrateTables(bodyEl);
    if (typeof chatUiHydrateCharts === "function") chatUiHydrateCharts(bodyEl);
    if (patch) applyWidgetPreviewPatch(patch);
    if (brokenErr && card && widgetPreviewRegistry && typeof widgetPreviewRegistry.markBroken === "function") {
        widgetPreviewRegistry.markBroken(card, brokenErr);
    }
}

function toggleWidgets() {
    const panel = document.getElementById("widgets-panel");
    if (!panel) return;
    if (!currentSite) {
        if (typeof showToast === "function") showToast("Select a site first");
        return;
    }
    if (panel.classList.contains("hidden")) {
        const cronPanel = document.getElementById("cron-panel");
        if (cronPanel) cronPanel.classList.add("hidden");
        if (panelSlug.widgets !== currentSite.slug) {
            panelSlug.widgets = currentSite.slug;
            widgetsData = null;
            widgetsLiveData = null;
        }
        panel.classList.remove("hidden");
        loadWidgets();
    } else {
        panel.classList.add("hidden");
    }
    syncHeaderPanelButtons();
}

function closeWidgets() {
    const panel = document.getElementById("widgets-panel");
    if (panel) panel.classList.add("hidden");
    syncHeaderPanelButtons();
}

function updateWidgetsPanelSlug() {
    const el = document.getElementById("widgets-panel-slug");
    if (!el) return;
    const slug = currentSite && currentSite.slug ? currentSite.slug : "";
    el.textContent = slug ? ("/" + slug) : "";
    el.title = slug || "";
}

async function loadWidgets() {
    const durableEl = document.getElementById("widgets-durable");
    if (!durableEl) return;
    updateWidgetsPanelSlug();
    if (!currentSite) {
        durableEl.innerHTML = '<p class="hint">Select a site first.</p>';
        return;
    }
    const seq = ++widgetsLoadSeq;
    const slugAtStart = currentSite.slug;
    const q = (document.getElementById("widgets-search-input")?.value || "").trim();
    try {
        const res = await api("GET", "/widgets" + widgetsSlugQuery(q ? { q } : null));
        if (seq !== widgetsLoadSeq || !currentSite || currentSite.slug !== slugAtStart) return;
        widgetsData = res;
        renderWidgets();
    } catch (e) {
        if (seq !== widgetsLoadSeq || !currentSite || currentSite.slug !== slugAtStart) return;
        durableEl.innerHTML = '<p class="hint">Failed to load widgets: ' + esc(e.message || e) + '</p>';
    }
    if (seq === widgetsLoadSeq) loadLiveWidgets(seq, slugAtStart);
}

function renderWidgets() {
    const durableEl = document.getElementById("widgets-durable");
    if (!durableEl) return;
    const data = widgetsData;
    const widgets = data && Array.isArray(data.widgets) ? data.widgets : [];
    const slug = (data && data.slug) || (currentSite && currentSite.slug) || "";
    if (!widgets.length) {
        durableEl.innerHTML = '<p class="hint">No persistent widgets for this site yet. Ask the agent to save a widget with persistent:true.</p>';
        return;
    }
    durableEl.innerHTML = widgets.map(w => widgetRowHtml(slug, w)).join("");
    bindWidgetMenuHandlers(durableEl);
    bindWidgetOutsideClick(durableEl);
}

function widgetRowHtml(slug, w) {
    const label = (w.strip && (w.strip.label || w.strip.title)) || w.id;
    const icon = w.strip && w.strip.icon ? w.strip.icon + " " : "";
    const placedBadge = w.placed ? '<span class="widgets-badge placed" title="Pinned to workspace canvas">Pinned</span>' : "";
    const pinLabel = w.placed ? "Unpin" : "Pin";
    return `<div class="widgets-item">
        <span class="widgets-item-icon">${icon}</span>
        <div class="widgets-item-info">
            <span class="widgets-item-label">${esc(label)}</span>
            <code class="widgets-item-id">${esc(w.id)}</code>
        </div>
        <span class="widgets-item-meta">${placedBadge}</span>
        <div class="widgets-overflow">
            <button type="button" class="widgets-overflow-button" aria-label="${esc(tr("Widget actions"))}" title="${esc(tr("Widget actions"))}">⋯</button>
            <div class="widgets-overflow-menu hidden">
                <button type="button" data-w-action="open" data-wslug="${esc(slug)}" data-wid="${esc(w.id)}" data-wlabel="${esc(String(label))}">${tr("Open")}</button>
                <button type="button" data-w-action="pin" data-wslug="${esc(slug)}" data-wid="${esc(w.id)}" data-wplaced="${w.placed ? "1" : "0"}">${tr(pinLabel)}</button>
                <button type="button" data-w-action="copy" data-wslug="${esc(slug)}" data-wid="${esc(w.id)}">${tr("JSON")}</button>
                <button type="button" class="danger" data-w-action="delete" data-wslug="${esc(slug)}" data-wid="${esc(w.id)}">${tr("Delete")}</button>
            </div>
        </div>
    </div>`;
}

function bindWidgetMenuHandlers(root) {
    root.querySelectorAll(".widgets-overflow-button").forEach(btn => {
        btn.onclick = (e) => {
            e.stopPropagation();
            const menu = btn.nextElementSibling;
            root.querySelectorAll(".widgets-overflow-menu").forEach(other => {
                if (other !== menu) other.classList.add("hidden");
            });
            if (menu) menu.classList.toggle("hidden");
        };
    });
    root.querySelectorAll("[data-w-action]").forEach(btn => {
        btn.onclick = () => {
            const action = btn.dataset.wAction;
            const slug = btn.dataset.wslug;
            const id = btn.dataset.wid;
            const live = btn.dataset.wLive === "1";
            const menu = btn.closest(".widgets-overflow-menu");
            if (menu) menu.classList.add("hidden");
            if (action === "open") openWidgetView(slug, id, btn.dataset.wlabel, live);
            else if (action === "pin") togglePinWidget(slug, id, btn.dataset.wplaced === "1");
            else if (action === "copy") copyWidgetJson(slug, id, live);
            else if (action === "delete") deleteWidget(slug, id);
        };
    });
}

function bindWidgetOutsideClick(root) {
    if (root.dataset.widgetOutsideBound === "1") return;
    root.dataset.widgetOutsideBound = "1";
    root.addEventListener("click", (e) => {
        if (!e.target.closest(".widgets-overflow")) {
            root.querySelectorAll(".widgets-overflow-menu").forEach(menu => menu.classList.add("hidden"));
        }
    });
}

async function loadLiveWidgets(seq, slugAtStart) {
    const liveEl = document.getElementById("widgets-live");
    if (!liveEl) return;
    if (!currentSite) {
        liveEl.innerHTML = '<p class="hint">Select a site first.</p>';
        return;
    }
    if (seq == null) {
        seq = widgetsLoadSeq;
        slugAtStart = currentSite.slug;
    }
    try {
        const res = await api("GET", "/widgets/live" + widgetsSlugQuery());
        if (seq !== widgetsLoadSeq || !currentSite || currentSite.slug !== slugAtStart) return;
        widgetsLiveData = res;
        renderLiveWidgets();
    } catch (e) {
        if (seq !== widgetsLoadSeq || !currentSite || currentSite.slug !== slugAtStart) return;
        liveEl.innerHTML = '<p class="hint">Failed to load live widgets.</p>';
    }
}

function renderLiveWidgets() {
    const liveEl = document.getElementById("widgets-live");
    if (!liveEl) return;
    const data = widgetsLiveData;
    const cards = data && Array.isArray(data.cards) ? data.cards : [];
    const slug = (data && data.slug) || (currentSite && currentSite.slug) || "";
    if (!cards.length) {
        liveEl.innerHTML = '<p class="hint">No live widgets mounted for this site right now.</p>';
        return;
    }
    liveEl.innerHTML = cards.map(c => {
        const label = (c.strip && (c.strip.label || c.strip.title)) || c.card_id;
        const icon = c.strip && c.strip.icon ? c.strip.icon + " " : "";
        return `<div class="widgets-item">
            <span class="widgets-item-icon">${icon}</span>
            <div class="widgets-item-info"><span class="widgets-item-label">${esc(label)}</span><code class="widgets-item-id">${esc(c.card_id)}</code></div>
            <div class="widgets-overflow">
                <button type="button" class="widgets-overflow-button" aria-label="${esc(tr("Widget actions"))}" title="${esc(tr("Widget actions"))}">⋯</button>
                <div class="widgets-overflow-menu hidden">
                    <button type="button" data-w-action="open" data-w-live="1" data-wslug="${esc(slug)}" data-wid="${esc(c.card_id)}" data-wlabel="${esc(String(label))}">${tr("Open")}</button>
                    <button type="button" data-w-action="copy" data-w-live="1" data-wslug="${esc(slug)}" data-wid="${esc(c.card_id)}">${tr("JSON")}</button>
                </div>
            </div>
        </div>`;
    }).join("");
    bindWidgetMenuHandlers(liveEl);
    bindWidgetOutsideClick(liveEl);
}

async function openWidgetView(slug, id, label, liveOnly) {
    const dlg = document.getElementById("dialog-widget-view");
    if (!dlg) return;
    document.getElementById("widget-view-title").textContent = "Widget: " + (label || id);
    const bodyEl = document.getElementById("widget-view-body");
    bodyEl.innerHTML = '<p class="hint">Loading…</p>';
    widgetViewCtx = { slug, id, live: !!liveOnly };
    const delBtn = document.getElementById("btn-widget-delete");
    if (delBtn) delBtn.classList.toggle("hidden", !!liveOnly);
    ensureWidgetPreviewBus();
    if (widgetPreviewRegistry && typeof widgetPreviewRegistry.reset === "function") {
        widgetPreviewRegistry.reset();
    }
    dlg.showModal();
    try {
        const res = await api(
            "POST",
            "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id) + "/open",
            liveOnly ? { live: true } : {}
        );
        const ui = res && res.ui;
        if (ui) {
            mountWidgetPreviewCard(bodyEl, ui, res.patch, res.broken_error || (res.broken ? "runtime error" : null));
        } else {
            bodyEl.innerHTML = '<pre class="widgets-json">' + esc(JSON.stringify(res, null, 2)) + '</pre>';
        }
    } catch (e) {
        bodyEl.innerHTML = '<p class="hint">Failed to open widget: ' + esc(e.message || e) + '</p>';
    }
}

// Copy full UI seed (strip/body/runtime/…). Persistent GET first; live-only uses open.
async function copyWidgetJson(slug, id, liveOnly) {
    try {
        let ui = null;
        if (liveOnly) {
            const res = await api(
                "POST",
                "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id) + "/open",
                { live: true }
            );
            ui = res && res.ui;
        } else {
            try {
                const res = await api("GET", "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id));
                ui = res && res.ui ? res.ui : res;
            } catch (_) {
                // Ephemeral / not-yet-persisted: fall back to mounted handle seed.
                const res = await api(
                    "POST",
                    "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id) + "/open",
                    { live: true }
                );
                ui = res && res.ui;
            }
        }
        if (!ui) throw new Error("no ui payload");
        copyToClipboard(JSON.stringify(ui, null, 2));
        showToast("Widget JSON copied");
    } catch (e) { showToast("Copy failed: " + (e.message || e)); }
}

async function deleteWidget(slug, id) {
    if (!await confirmModal("Delete widget " + id + "? Canvas placements pinning it will also be removed.", { title: "Delete widget", okLabel: "Delete", danger: true })) return;
    try {
        await api("DELETE", "/widgets/" + encodeURIComponent(slug) + "/" + encodeURIComponent(id));
        showToast("Widget deleted");
        const dlg = document.getElementById("dialog-widget-view");
        if (dlg && dlg.open && widgetViewCtx && widgetViewCtx.slug === slug && widgetViewCtx.id === id) dlg.close();
        loadWidgets();
    } catch (e) { showToast("Delete failed: " + (e.message || e)); }
}

async function togglePinWidget(slug, id, currentlyPlaced) {
    try {
        // Load workspace state, mutate placements, POST back.
        const ws = await api("GET", "/workspace-agent/workspace");
        const placements = (ws && ws.placements && typeof ws.placements === "object") ? { ...ws.placements } : {};
        if (currentlyPlaced) {
            Object.keys(placements).forEach(pid => {
                const p = placements[pid];
                if (!p) return;
                const wid = p.widget_id || p.id;
                const src = p.source_slug || p.slug || "";
                if (wid === id && (src === slug || (!src && slug))) delete placements[pid];
            });
            await api("POST", "/workspace-agent/workspace", { placements });
            showToast("Unpinned from workspace");
        } else {
            const safeS = String(slug).replace(/[^\w._-]/g, "_");
            const safeW = String(id).replace(/[^\w._-]/g, "_");
            const placeId = "p:" + safeS + ":" + safeW;
            placements[placeId] = {
                id: placeId,
                kind: "widget",
                source_slug: slug,
                widget_id: id,
                title: id,
                layout: { x: 5, y: 5, width: 40, height: 50, z: 1, unit: "%" },
                pinned: true,
            };
            await api("POST", "/workspace-agent/workspace", { placements });
            showToast("Pinned to workspace canvas");
        }
        loadWidgets();
    } catch (e) {
        showToast("Pin failed: " + (e.message || e));
    }
}

document.getElementById("btn-widgets").onclick = toggleWidgets;
document.getElementById("btn-widgets-refresh").onclick = loadWidgets;
document.getElementById("btn-widget-view-close").onclick = () => document.getElementById("dialog-widget-view").close();
document.getElementById("btn-widget-copy-json").onclick = () => {
    if (widgetViewCtx) copyWidgetJson(widgetViewCtx.slug, widgetViewCtx.id, widgetViewCtx.live);
};
document.getElementById("btn-widget-delete").onclick = () => {
    if (widgetViewCtx) deleteWidget(widgetViewCtx.slug, widgetViewCtx.id);
};
document.querySelectorAll(".widgets-tab").forEach(tab => {
    tab.onclick = () => {
        document.querySelectorAll(".widgets-tab").forEach(t => t.classList.toggle("active", t === tab));
        const wtab = tab.dataset.wtab;
        const durableEl = document.getElementById("widgets-durable");
        const liveEl = document.getElementById("widgets-live");
        if (durableEl) durableEl.classList.toggle("hidden", wtab !== "durable");
        if (liveEl) liveEl.classList.toggle("hidden", wtab !== "live");
        if (wtab === "live" && !widgetsLiveData) loadLiveWidgets();
    };
});
const widgetsSearchInput = document.getElementById("widgets-search-input");
if (widgetsSearchInput) {
    widgetsSearchInput.oninput = () => {
        clearTimeout(widgetsSearchTimer);
        widgetsSearchTimer = setTimeout(loadWidgets, 300);
    };
}

// Header "⋯" overflow menu (Rename / Download / Delete site)
(function () {
    const moreBtn = document.getElementById("btn-site-more");
    const dropdown = document.getElementById("site-more-dropdown");
    if (!moreBtn || !dropdown) return;
    moreBtn.onclick = (e) => {
        e.stopPropagation();
        dropdown.classList.toggle("hidden");
    };
    document.addEventListener("click", (e) => {
        if (!dropdown.classList.contains("hidden") && !dropdown.contains(e.target)) dropdown.classList.add("hidden");
    });
    dropdown.querySelectorAll("button").forEach(b => b.addEventListener("click", () => dropdown.classList.add("hidden")));
})();

// Close removed: header "Agent" toggles the panel (same as former Close).
document.getElementById("btn-clear-chat").onclick = clearChat;
document.getElementById("btn-rollback-chat").onclick = rollbackChat;
document.getElementById("btn-compact-chat").onclick = compactChat;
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
// Stop button while loading; otherwise send. Queuing uses keyboard / quick-reply chips.
document.getElementById("btn-send-chat").onclick = () => {
    if (chatLoading) sendChat({ forceStop: true });
    else sendChat();
};
(function setupChatResume() {
    const btn = document.getElementById("btn-chat-resume");
    if (btn) btn.onclick = () => { resumeChat(); };
})();
document.getElementById("btn-add-quick-reply").onclick = addQuickReplyFromEditor;
document.getElementById("cfg-quick-reply-input").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.isComposing) {
        e.preventDefault();
        addQuickReplyFromEditor();
    }
});
updateSendButton();
renderPendingList();
renderQuickReplies();
// Keep draft fresh across refresh / accidental navigation (current site only)
(function setupInputDraftPersistence() {
    const input = document.getElementById("chat-input");
    if (!input) return;
    let t = null;
    const flush = () => {
        if (currentSite && currentSite.slug) saveInputDraft(currentSite.slug);
    };
    input.addEventListener("input", () => {
        clearTimeout(t);
        t = setTimeout(flush, 300);
    });
    window.addEventListener("pagehide", flush);
})();
// Image / document attach for multimodal chat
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

// Drag-drop onto the chat input area: images/docs → attach chips, other files → .shared upload
(function setupChatDragDrop() {
    const inputArea = document.getElementById("chat-input-area");
    const input = document.getElementById("chat-input");
    if (!inputArea) return;
    const progress = document.getElementById("upload-progress");
    inputArea.addEventListener("dragover", (e) => {
        e.preventDefault();
        inputArea.classList.add("drop-active");
    });
    inputArea.addEventListener("dragleave", (e) => {
        if (!inputArea.contains(e.relatedTarget)) inputArea.classList.remove("drop-active");
    });
    inputArea.addEventListener("drop", async (e) => {
        e.preventDefault();
        inputArea.classList.remove("drop-active");
        // Keep the upload tied to the conversation selected when the drop began.
        // Site-scoped shared uploads follow proxy slugs to their client host.
        const uploadSlug = currentSite && currentSite.slug;
        const uploadUrl = uploadSlug && uploadSlug !== "__workspace_agent__"
            ? API + "/sites/" + encodeURIComponent(uploadSlug) + "/shared/files"
            : API + "/shared/files";
        const files = e.dataTransfer && e.dataTransfer.files ? Array.from(e.dataTransfer.files) : [];
        if (!files.length) return;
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
        if (progress) {
            progress.textContent = "Uploading 0/" + total + "...";
            progress.classList.remove("hidden");
        }
        const uploaded = [];
        for (const file of otherFiles) {
            const form = new FormData();
            form.append("file", file);
            form.append("no_overwrite", "1");
            try {
                const r = await fetch(uploadUrl, { method: "POST", body: form });
                if (r.ok) {
                    const result = await r.json();
                    if (result && result.path) uploaded.push(result.path);
                }
            } catch (_) {}
            done++;
            if (progress) progress.textContent = "Uploading " + done + "/" + total + "...";
        }
        if (progress) progress.classList.add("hidden");
        if (uploaded.length) {
            const ref = uploaded.map(p => "[shared:" + p + "]").join(" ");
            if (input) input.value = input.value ? input.value + "\n" + ref : ref;
            if (input) input.focus();
        } else if ((imageFiles.length || docFiles.length) && input) {
            input.focus();
        }
    });
})();

(function setupChatSkillMention() {
    const input = document.getElementById("chat-input");
    const popup = document.getElementById("chat-skill-mention");
    if (!input || !popup) return;
    let skills = [];
    let selected = 0;
    let tokenStart = -1;
    let matches = [];
    let loading = null;

    window.chatSkillAnnotateContent = (text) => {
        if (typeof text !== "string") return text;
        const match = text.match(/^\/([A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)*)/);
        if (!match || !match[1]) return text;
        const item = skills.find(skill => skill.path.toLowerCase() === match[1].toLowerCase());
        return item ? "[AI skill references: " + item.path + "]\n" + text : text;
    };


    const hide = () => {
        popup.classList.add("hidden");
        popup.replaceChildren();
        selected = 0;
        tokenStart = -1;
        matches = [];
    };
    const position = () => {
        const rect = input.getBoundingClientRect();
        popup.style.left = Math.max(8, rect.left) + "px";
        popup.style.bottom = Math.max(8, window.innerHeight - rect.top + 6) + "px";
    };
    const load = async () => {
        if (loading) return loading;
        const slug = (currentSite && currentSite.slug) || "__workspace_agent__";
        loading = fetch(API + "/skills?slug=" + encodeURIComponent(slug)).then(r => r.ok ? r.json() : [])
            .then(v => {
                skills = Array.isArray(v) ? v.map(item => {
                    if (typeof item === "string") return { path: item, name: item, description: "" };
                    return item && typeof item.path === "string" ? item : null;
                }).filter(Boolean) : [];
            })
            .catch(() => { skills = []; })
            .finally(() => { loading = null; });
        return loading;
    };
    const choose = (value) => {
        const path = typeof value === "string" ? value : (value && typeof value.path === "string" ? value.path : "");
        if (tokenStart < 0 || !path) return;
        const pos = input.selectionStart == null ? input.value.length : input.selectionStart;
        input.value = input.value.slice(0, tokenStart) + "/" + path + " " + input.value.slice(pos);
        const next = tokenStart + path.length + 2;
        input.setSelectionRange(next, next);
        hide();
        input.dispatchEvent(new Event("input", { bubbles: true }));
        input.focus();
    };
    const render = () => {
        popup.replaceChildren();
        matches.forEach((skill, i) => {
            const item = document.createElement("div");
            item.className = "chat-skill-item" + (i === selected ? " selected" : "");
            item.setAttribute("role", "option");
            const path = document.createElement("span");
            path.className = "chat-skill-path";
            path.textContent = "/" + skill.path;
            const name = document.createElement("span");
            name.className = "chat-skill-name";
            name.textContent = skill.name;
            item.append(path, name);
            if (skill.description) {
                const separator = document.createElement("span");
                separator.className = "chat-skill-separator";
                separator.textContent = " - ";
                const description = document.createElement("span");
                description.className = "chat-skill-description";
                description.textContent = skill.description;
                description.title = skill.description;
                item.append(separator, description);
            }
            item.addEventListener("mousedown", e => { e.preventDefault(); choose(skill.path); });
            popup.appendChild(item);
        });
        if (!matches.length) { hide(); return; }
        popup.classList.remove("hidden");
        position();
    };
    const update = async () => {
        const pos = input.selectionStart == null ? input.value.length : input.selectionStart;
        const before = input.value.slice(0, pos);
        const match = before.match(/^\/([A-Za-z0-9_.-]*(?:\/[A-Za-z0-9_.-]*)*)$/);
        if (!match) { hide(); return; }
        tokenStart = pos - match[1].length - 1;
        await load();
        const query = match[1].toLowerCase();
        matches = skills.filter(skill => skill.path.toLowerCase().startsWith(query)).slice(0, 20);
        selected = Math.min(selected, Math.max(0, matches.length - 1));
        render();
    };
    input.addEventListener("input", update);
    input.addEventListener("click", update);
    input.addEventListener("keyup", e => { if (["ArrowUp", "ArrowDown", "Enter", "Tab", "Escape"].indexOf(e.key) < 0) update(); });
    input.addEventListener("keydown", e => {
        if (popup.classList.contains("hidden") || !matches.length) return;
        if (e.key === "ArrowDown") { e.preventDefault(); e.stopImmediatePropagation(); selected = (selected + 1) % matches.length; render(); }
        else if (e.key === "ArrowUp") { e.preventDefault(); e.stopImmediatePropagation(); selected = (selected + matches.length - 1) % matches.length; render(); }
        else if (e.key === "Enter" || e.key === "Tab") {
            e.preventDefault();
            e.stopImmediatePropagation();
            e.__chatSkillSelection = true;
            choose(matches[selected] && matches[selected].path);
        }
        else if (e.key === "Escape") { e.preventDefault(); e.stopImmediatePropagation(); hide(); }
    }, true);
    window.addEventListener("resize", () => { if (!popup.classList.contains("hidden")) position(); });
    document.addEventListener("click", e => { if (e.target !== input && !popup.contains(e.target)) hide(); });
})();

let lastEscTime = 0;
var _escBlurTimer = null;
document.getElementById("chat-input").addEventListener("keydown", (e) => {
    if (e.__chatSkillSelection) return;
    // Chat file @ mention takes precedence over history navigation / send / Esc.
    if (cfmKeydown(e)) return;
    if (e.key === "Escape") {
        // 1) Withdraw pending into the input if any (busy or idle).
        // 2) Else if the agent is running, stop it.
        // 3) Else double-Esc within 500ms rolls back the last turn.
        // 4) Else single-Esc after 500ms timeout: blur input.
        e.preventDefault();
        const slug = currentSite && currentSite.slug;
        if (slug && getPendingText(slug)) {
            if (_escBlurTimer) { clearTimeout(_escBlurTimer); _escBlurTimer = null; }
            withdrawPending();
            return;
        }
        if (chatLoading) {
            if (_escBlurTimer) { clearTimeout(_escBlurTimer); _escBlurTimer = null; }
            stopChat();
            return;
        }
        const now = Date.now();
        if (now - lastEscTime < 500) {
            if (_escBlurTimer) { clearTimeout(_escBlurTimer); _escBlurTimer = null; }
            rollbackChat();
            lastEscTime = 0;
            return;
        }
        lastEscTime = now;
        // Blur after timeout if no second Esc arrives.
        if (_escBlurTimer) clearTimeout(_escBlurTimer);
        _escBlurTimer = setTimeout(() => {
            _escBlurTimer = null;
            if (document.activeElement === e.target) e.target.blur();
        }, 500);
        return;
    }
    const input = e.target;
    // Input history (shell-like, append-only list):
    // - ArrowUp/Down at edges walk entries; never mutate inputHistory[i].
    // - Typing / moving caret does NOT clear the browse index (so C stays reachable
    //   after up to B then edit). Exit browse: Down past newest → draft, or send/load.
    if (e.key === "ArrowUp" && !e.shiftKey && !e.ctrlKey && !e.metaKey) {
        const cursorAtStart = input.selectionStart === 0 && input.selectionEnd === 0;
        const isEmpty = input.value === "";
        if (cursorAtStart || isEmpty) {
            e.preventDefault();
            if (inputHistoryIndex === -1) inputHistoryDraft = input.value;
            const newIdx = inputHistoryIndex === -1 ? inputHistory.length - 1 : inputHistoryIndex - 1;
            if (newIdx >= 0) {
                inputHistoryIndex = newIdx;
                input.value = inputHistory[newIdx];
                input.setSelectionRange(input.value.length, input.value.length);
            }
            return;
        }
    }
    if (e.key === "ArrowDown" && !e.shiftKey && !e.ctrlKey && !e.metaKey) {
        const cursorAtEnd = input.selectionStart === input.value.length && input.selectionEnd === input.value.length;
        if (cursorAtEnd && inputHistoryIndex !== -1) {
            e.preventDefault();
            const newIdx = inputHistoryIndex + 1;
            if (newIdx >= inputHistory.length) {
                inputHistoryIndex = -1;
                input.value = inputHistoryDraft;
            } else {
                inputHistoryIndex = newIdx;
                input.value = inputHistory[newIdx];
            }
            input.setSelectionRange(input.value.length, input.value.length);
            return;
        }
    }
    // Allow send while loading too — sendChat() will queue as pending when busy.
    if (e.key === "Enter" && !e.isComposing) {
        const key = localStorage.getItem("chat_send_key") || "enter";
        const match = (key === "enter" && !e.shiftKey && !e.ctrlKey && !e.metaKey)
            || (key === "shift+enter" && e.shiftKey && !e.ctrlKey && !e.metaKey)
            || (key === "ctrl+enter" && (e.ctrlKey || e.metaKey));
        if (match) { e.preventDefault(); sendChat(); }
    }
});
document.getElementById("btn-backup").onclick = doBackup;
document.getElementById("btn-restore").onclick = showRestoreDialog;
document.getElementById("btn-trash").onclick = showTrashDialog;
document.getElementById("btn-trash-close").onclick = () => document.getElementById("dialog-trash").close();
document.getElementById("btn-restore-cancel").onclick = () => document.getElementById("dialog-restore").close();
document.getElementById("restore-file-input").onchange = onRestoreFileChange;
document.getElementById("btn-restore-confirm").onclick = (e) => { e.preventDefault(); doRestore(); };
setupRestoreDropZone();
setupFileDropZone();
document.getElementById("btn-settings").onclick = showConfig;
document.getElementById("btn-close-config").onclick = closeConfig;
document.getElementById("config-view-backdrop").onclick = closeConfig;
// Auto-save General tab on any input/select change within it.
document.querySelector('.config-tab-content[data-tab="general"]').addEventListener("change", saveGeneralConfig);
document.querySelector('.config-tab-content[data-tab="file-manager"]').addEventListener("change", saveFileManagerConfig);
document.getElementById("cfg-max-instructions").addEventListener("change", autoSaveMaxInstructions);
document.getElementById("btn-add-user").onclick = addUser;
document.getElementById("btn-add-provider").onclick = () => openProviderDialog(null);
document.getElementById("btn-add-user-provider").onclick = () => { providerEditTarget = "user"; openProviderDialog(null, userProviders); };
document.getElementById("btn-verify-providers").onclick = verifyAllProviders;
document.getElementById("btn-verify-user-providers").onclick = verifyAllUserProviders;
document.getElementById("btn-export-providers").onclick = () => openExportDialog(aiProviders, "global");
document.getElementById("btn-export-user-providers").onclick = () => openExportDialog(userProviders, "user");
document.getElementById("btn-import-providers").onclick = () => openImportDialog("global");
document.getElementById("btn-import-user-providers").onclick = () => openImportDialog("user");
document.getElementById("btn-export-confirm").onclick = doExport;
document.getElementById("btn-export-cancel").onclick = () => document.getElementById("dialog-provider-export").close();
document.getElementById("btn-import-confirm").onclick = doImport;
document.getElementById("btn-import-cancel").onclick = () => document.getElementById("dialog-provider-import").close();
document.getElementById("prov-type").onchange = function () { updateProviderDialogFields(true); };
document.getElementById("prov-sap-api-mode").onchange = function () { updateProviderDialogFields(); };
document.getElementById("prov-copilot-api").onchange = function () { updateProviderDialogFields(); };
function syncProviderContextFields(source) {
    const contextInput = document.getElementById("prov-context");
    const inputContextInput = document.getElementById("prov-input-context");
    const maxOutputInput = document.getElementById("prov-max-tokens");
    if (!contextInput || !inputContextInput || !maxOutputInput) return;
    const context = Number(contextInput.value) || 0;
    const inputContext = Number(inputContextInput.value) || 0;
    const maxOutput = Number(maxOutputInput.value) || 0;
    if (source === "context") {
        inputContextInput.value = Math.max(1, context - maxOutput);
    } else if (source === "input") {
        contextInput.value = Math.max(1, inputContext + maxOutput);
    } else if (source === "output") {
        contextInput.value = Math.max(1, inputContext + maxOutput);
    }
}
document.getElementById("prov-context").addEventListener("input", () => syncProviderContextFields("context"));
document.getElementById("prov-input-context").addEventListener("input", () => syncProviderContextFields("input"));
document.getElementById("prov-max-tokens").addEventListener("input", () => syncProviderContextFields("output"));
document.getElementById("prov-model").addEventListener("input", () => updateProviderDialogFields());
document.getElementById("prov-model").addEventListener("change", () => updateProviderDialogFields());
document.querySelectorAll(".sensitive-toggle-btn").forEach(function (btn) {
    btn.onclick = function () {
        toggleSensitiveInput(btn.dataset.sensitiveTarget, btn);
    };
});
document.querySelectorAll(".prov-mod-tab").forEach(function (tab) {
    tab.onclick = function () {
        switchModalityTab(tab.dataset.modality);
    };
});
document.querySelectorAll(".btn-test[data-test-modality]").forEach(function (btn) {
    btn.onclick = function () {
        testProviderConnection(btn.dataset.testModality);
    };
});
document.getElementById("btn-test-group").onclick = testProviderGroupConnection;
document.getElementById("btn-provider-cancel").onclick = () => document.getElementById("dialog-provider").close();
// Invalidate callbacks first; discard only after all old sign-in requests settle.
// A new login waits for this barrier so cleanup cannot delete its session.
document.getElementById("dialog-provider").addEventListener("close", () => {
    const args = copilotCurrentArgs();
    ++copilotEditorGeneration;
    stopCopilotPolling();
    if (document.getElementById("prov-type").value !== "github-copilot") return;
    const requests = [...copilotRequests];
    copilotCleanup = copilotCleanup.catch(() => {}).then(async () => {
        await Promise.allSettled(requests);
        if (!args.id && !args.name) return;
        await fetch("/_api/copilot/discard", {
            method: "POST",
            credentials: "same-origin",
            headers: {"Content-Type": "application/json; charset=utf-8"},
            body: JSON.stringify({ provider_id: args.id, provider_name: args.name, scope: args.scope }),
        });
    }).catch(() => {});
});
document.querySelectorAll(".btn-fetch-models").forEach(btn => {
    btn.onclick = fetchModels;
});
document.getElementById("provider-form").onsubmit = (e) => { e.preventDefault(); saveProviderFromDialog(); };
document.getElementById("btn-add-mcp-server").onclick = () => openMcpServerDialog(null);
document.getElementById("btn-add-service-connection").onclick = () => openServiceConnectionDialog(null);
document.getElementById("btn-sc-cancel").onclick = () => document.getElementById("dialog-service-connection").close();
document.getElementById("btn-sc-test").onclick = testServiceConnection;
    document.getElementById("sc-type").onchange = updateServiceConnectionAuthFields;
    document.getElementById("sc-auth-type").onchange = updateServiceConnectionAuthFields;
document.getElementById("service-connection-form").onsubmit = (e) => { e.preventDefault(); saveServiceConnection(); };
document.getElementById("btn-mcp-server-cancel").onclick = () => document.getElementById("dialog-mcp-server").close();
document.getElementById("mcp-transport").onchange = updateMcpTransportFields;
document.getElementById("btn-token-edit-cancel").onclick = () => document.getElementById("dialog-token-edit").close();
document.getElementById("btn-token-edit-save").onclick = async () => {
    const allSites = document.getElementById("token-edit-all-sites").checked;
    const allowAllApi = document.getElementById("token-edit-allow-api").checked;
    let sites;
    if (allSites) { sites = ["*"]; }
    else {
        sites = [];
        document.querySelectorAll("#token-edit-sites-list input[type=checkbox]:checked").forEach(cb => sites.push(cb.value));
    }
    const scopes = Array.from(tokenScopeInputs("#token-edit-api-scopes").filter(cb => cb.checked)).map(cb => cb.dataset.tokenScope);
    const permissions = {sites, api: allowAllApi || scopes.length > 0};
    if (!allowAllApi && scopes.length > 0) permissions.scopes = scopes;
    try {
        await api("PUT", "/tokens/" + _editingTokenId, {permissions});
        document.getElementById("dialog-token-edit").close();
        showToast(tr("Permissions updated"));
        loadApiTokens();
    } catch (e) { showToast(tr("Failed") + ": " + (e.message || tr("Unknown error"))); }
};
document.getElementById("btn-mcp-test").onclick = testMcpServerConnection;
document.getElementById("mcp-server-form").onsubmit = (e) => { e.preventDefault(); saveMcpServerFromDialog(); };
document.getElementById("user-filter-input").oninput = filterAndRenderUsers;
document.getElementById("btn-batch-enable").onclick = batchEnable;
document.getElementById("btn-batch-disable").onclick = batchDisable;
document.getElementById("btn-batch-delete").onclick = batchDelete;
document.getElementById("btn-select-all").onclick = selectAllUsers;
document.getElementById("btn-deselect-all").onclick = deselectAllUsers;
// ─── Settings → Messaging (IM bridge) ───────────────────────────────────────

let imMessagingInited = false;
let imWeixinPollTimer = null;
// Monotonic load generation: ignore stale responses when tab re-entered / Refresh.
let imLoadGen = 0;
let imLoadAbort = null;
// True while a Messaging load is in flight (deep-link avoids double-fetch).
let imLoadInFlight = false;

function imSetInline(el, text, isErr) {
    if (!el) return;
    el.textContent = text || "";
    el.classList.toggle("is-error", !!isErr);
    el.style.color = "";
}

function imEsc(s) {
    return esc(String(s == null ? "" : s));
}

/** Messaging UI strings via shared i18n (fallback = English key). */
function imT(text) {
    if (text == null || text === "") return "";
    try {
        if (window.LuanI18n && typeof LuanI18n.t === "function") return LuanI18n.t(String(text));
    } catch (_) {}
    return String(text);
}

function imApplyI18n(root) {
    try {
        if (window.LuanI18n && typeof LuanI18n.apply === "function") LuanI18n.apply(root || document);
    } catch (_) {}
}

async function loadMessagingTab() {
    const statusEl = document.getElementById("im-status-line");
    const acctEl = document.getElementById("im-accounts-list");
    const bindEl = document.getElementById("im-bindings-list");
    const gen = ++imLoadGen;
    // Cancel any previous in-flight /im/* fetches (Refresh / re-enter).
    if (imLoadAbort) {
        try { imLoadAbort.abort(); } catch (_) {}
    }
    const ac = (typeof AbortController !== "undefined") ? new AbortController() : null;
    imLoadAbort = ac;
    const signal = ac ? ac.signal : undefined;
    imLoadInFlight = true;
    if (statusEl) statusEl.textContent = imT("Loading…");

    const timeoutMs = 15000;
    let timeoutId = null;
    const timeoutPromise = new Promise((_, reject) => {
        timeoutId = setTimeout(() => {
            try { if (ac) ac.abort(); } catch (_) {}
            reject(new Error("Messaging request timed out"));
        }, timeoutMs);
    });

    try {
        const fetchAll = Promise.all([
            api("GET", "/im/status", undefined, { signal }),
            api("GET", "/im/accounts", undefined, { signal }),
            api("GET", "/im/bindings", undefined, { signal }),
        ]);
        const [st, accts, binds] = await Promise.race([fetchAll, timeoutPromise]);
        if (timeoutId) clearTimeout(timeoutId);
        if (gen !== imLoadGen) return; // superseded by a newer load/Refresh
        const adapters = (st && st.adapters) || (accts && accts.adapters) || [];
        const visibleAdapters = Array.isArray(adapters)
            ? adapters.filter(a => {
                const id = typeof a === "string" ? a : (a && (a.id || a.channel || ""));
                return id === "telegram" || id === "weixin";
            })
            : [];
        const adapterNames = visibleAdapters.map(a => {
            const id = typeof a === "string" ? a : (a && (a.id || a.channel || ""));
            return id === "weixin" ? imT("WeChat") : imT("Telegram");
        });
        if (statusEl) {
            statusEl.textContent = imT("Available channels:") + " " + (adapterNames.length ? adapterNames.join(", ") : imT("(none)"));
        }
        const accountList = (accts && accts.accounts) || [];
        renderImAccounts(accountList);
        fillImLinkAccountSelect(accountList);
        fillImLinkTargetSelect();
        renderImBindings((binds && binds.bindings) || []);
        const tab = document.querySelector('.config-tab-content[data-tab="messaging"]');
        if (tab) imApplyI18n(tab);
    } catch (e) {
        if (timeoutId) clearTimeout(timeoutId);
        if (gen !== imLoadGen) return;
        // Aborted by a newer load — leave UI to the newer call.
        if (e && (e.name === "AbortError" || signal && signal.aborted)) return;
        const errMsg = e && e.message === "Messaging request timed out"
            ? imT("Messaging request timed out")
            : (e.message || String(e));
        if (statusEl) statusEl.textContent = imT("Failed:") + " " + errMsg;
        if (acctEl) {
            acctEl.innerHTML = '<p class="hint">' + imEsc(imT("Could not load accounts.")) + "</p>";
            imApplyI18n(acctEl);
        }
        if (bindEl) {
            bindEl.innerHTML = '<p class="hint">' + imEsc(imT("Could not load bindings.")) + "</p>";
            imApplyI18n(bindEl);
        }
    } finally {
        if (gen === imLoadGen) imLoadInFlight = false;
    }
}

function imChannelBadgeClass(channel) {
    if (channel === "telegram") return "im-channel-tg";
    if (channel === "weixin") return "im-channel-wx";
    return "im-channel-fake";
}

function imChannelLabel(channel) {
    if (channel === "telegram") return imT("Telegram");
    if (channel === "weixin") return imT("WeChat");
    if (channel === "fake") return imT("Fake");
    return channel || imT("Channel");
}

function fillImLinkAccountSelect(accounts) {
    const sel = document.getElementById("im-link-account");
    if (!sel) return;
    const chEl = document.getElementById("im-bind-channel");
    const channel = (chEl && chEl.value) || "telegram";
    const prev = sel.value;
    const list = (accounts || []).filter(a => a && a.channel === channel && (a.status || "active") === "active");
    if (list.length === 0) {
        sel.innerHTML = '<option value="">' + imEsc(imT("(save a bot first)")) + "</option>";
        return;
    }
    sel.innerHTML = list.map(a => {
        const id = a.account_id || "";
        const label = (a.display_name ? a.display_name + " · " : "") + id;
        return `<option value="${imEsc(id)}">${imEsc(label)}</option>`;
    }).join("");
    if (prev && list.some(a => a.account_id === prev)) sel.value = prev;
}

/** Populate Link peer Agent target (Workspace / site slug). Preserves current selection. */
function fillImLinkTargetSelect() {
    const sel = document.getElementById("im-link-target");
    if (!sel) return;
    const prev = sel.value || "__workspace_agent__";
    const opts = imTargetSlugOptions(prev);
    sel.innerHTML = opts.map(o => {
        const selected = o.slug === prev ? " selected" : "";
        return `<option value="${imEsc(o.slug)}"${selected}>${imEsc(o.label)}</option>`;
    }).join("");
    if (prev && opts.some(o => o.slug === prev)) sel.value = prev;
    else sel.value = "__workspace_agent__";
}

function renderImAccounts(accounts) {
    const container = document.getElementById("im-accounts-list");
    if (!container) return;
    if (!accounts || accounts.length === 0) {
        container.innerHTML = '<p class="im-empty">' + imEsc(imT("No connected accounts yet. Use"))
            + " <strong>" + imEsc(imT("Connect a channel")) + "</strong> " + imEsc(imT("below.")) + "</p>";
        imApplyI18n(container);
        return;
    }
    container.innerHTML = accounts.map(a => {
        const ch = a.channel || "";
        const st = a.status || "active";
        const stClass = "im-status-pill is-" + String(st).replace(/[^a-z0-9_]/gi, "");
        const metaParts = [];
        if (a.display_name) metaParts.push(imEsc(a.display_name));
        if (a.credential_masked) metaParts.push(imEsc(imT("token")) + " " + imEsc(a.credential_masked));
        metaParts.push(imEsc(imT("id")) + " <code>" + imEsc(a.account_id) + "</code>");
        if (ch === "telegram") {
            if (a.polling) metaParts.push('<span class="im-poll-on">' + imEsc(imT("polling")) + "</span>");
            else metaParts.push('<span class="im-poll-off">' + imEsc(imT("not polling")) + "</span>");
        }
        let extra = "";
        if (ch === "telegram") {
            extra = `<div class="im-card-hook">${imEsc(imT("Inbound default:"))} <strong>getUpdates</strong> ${imEsc(imT("(LAN)"))}`
                + (a.webhook_path ? ` · ${imEsc(imT("webhook path"))} <code>${imEsc(a.webhook_path)}</code>` : "")
                + `</div>`;
        } else if (a.webhook_path) {
            extra = `<div class="im-card-hook">${imEsc(imT("Webhook"))} <code>${imEsc(a.webhook_path)}</code></div>`;
        }
        const pollBtn = (ch === "telegram")
            ? `<button type="button" class="im-btn-primary btn-im-tg-poll"
                    data-account-id="${imEsc(a.account_id)}">${imEsc(a.polling ? imT("Restart poll") : imT("Start poll"))}</button>`
            : "";
        return `<div class="im-card">
            <div class="im-card-main">
                <div class="im-card-title">
                    <span class="im-channel-badge ${imChannelBadgeClass(ch)}">${imEsc(imChannelLabel(ch))}</span>
                    <span>${imEsc(a.account_id)}</span>
                    <span class="${stClass}">${imEsc(st)}</span>
                </div>
                <div class="im-card-meta">${metaParts.join(" · ")}</div>
                ${extra}
            </div>
            <div class="im-card-actions">
                ${pollBtn}
                <button type="button" class="im-btn-danger btn-im-del-account"
                    data-channel="${imEsc(ch)}" data-account-id="${imEsc(a.account_id)}">${imEsc(imT("Remove"))}</button>
            </div>
        </div>`;
    }).join("");
    container.querySelectorAll(".btn-im-tg-poll").forEach(btn => {
        btn.onclick = async (ev) => {
            ev.stopPropagation();
            const accountId = btn.getAttribute("data-account-id");
            if (!accountId) return;
            btn.disabled = true;
            showInlineMessage(container, "");
            try {
                await api("POST", "/im/telegram/start-poll", { account_id: accountId });
                showToast(imT("Telegram poll started"), "success");
                loadMessagingTab();
            } catch (e) {
                showInlineMessage(container, accountId + ": " + (e.message || String(e)), "error");
            } finally {
                btn.disabled = false;
            }
        };
    });
    container.querySelectorAll(".btn-im-del-account").forEach(btn => {
        btn.onclick = async (ev) => {
            ev.stopPropagation();
            const channel = btn.getAttribute("data-channel");
            const accountId = btn.getAttribute("data-account-id");
            if (!channel || !accountId) return;
            if (!confirm(imT("Remove IM account") + ` ${channel}/${accountId}? ` + imT("Bindings for this account will be revoked."))) return;
            showInlineMessage(container, "");
            try {
                const key = encodeURIComponent(channel) + "/" + encodeURIComponent(accountId);
                await api("DELETE", "/im/accounts/" + key);
                showToast(imT("Account removed"), "success");
                loadMessagingTab();
            } catch (e) {
                showInlineMessage(container, accountId + ": " + (e.message || String(e)), "error");
            }
        };
    });
    imApplyI18n(container);
}

function imTargetSlugOptions(current) {
    const opts = [];
    const seen = {};
    const add = (slug, label) => {
        if (!slug || seen[slug]) return;
        seen[slug] = true;
        opts.push({ slug, label: label || slug });
    };
    add("__workspace_agent__", imT("Workspace Agent"));
    // allSitesCache from admin shell (may be empty if not loaded yet).
    const list = (typeof allSitesCache !== "undefined" && Array.isArray(allSitesCache)) ? allSitesCache : [];
    list.forEach(s => {
        if (!s || !s.slug) return;
        if (s.slug === "__workspace_agent__") return;
        add(s.slug, (s.name ? s.name + " (" + s.slug + ")" : s.slug));
    });
    if (current && !seen[current]) add(current, current + " " + imT("(saved)"));
    return opts;
}

function renderImBindings(bindings) {
    const container = document.getElementById("im-bindings-list");
    if (!container) return;
    if (!bindings || bindings.length === 0) {
        container.innerHTML = '<p class="im-empty">' + imEsc(imT("No linked contacts. Use"))
            + " <strong>" + imEsc(imT("Link a contact")) + "</strong> "
            + imEsc(imT("(bot + contact ID + Agent target), or WeChat QR auto-bind.")) + "</p>";
        imApplyI18n(container);
        return;
    }
    container.innerHTML = bindings.map(b => {
        const ch = b.channel || "";
        const metaParts = [];
        if (b.account_id) metaParts.push(imEsc(imT("account")) + " <code>" + imEsc(b.account_id) + "</code>");
        if (b.display_name) metaParts.push(imEsc(b.display_name));
        if (b.status) metaParts.push(imEsc(b.status));
        const target = b.target_slug || "__workspace_agent__";
        const slugOpts = imTargetSlugOptions(target).map(o => {
            const sel = o.slug === target ? " selected" : "";
            return `<option value="${imEsc(o.slug)}"${sel}>${imEsc(o.label)}</option>`;
        }).join("");
        const contactTitle = b.title || (imT("contact") + " " + b.peer_id);
        return `<div class="im-card im-card-binding">
            <div class="im-card-main">
                <div class="im-card-title">
                    <span class="im-channel-badge ${imChannelBadgeClass(ch)}">${imEsc(imChannelLabel(ch))}</span>
                    <span>${imEsc(contactTitle)}</span>
                </div>
                <div class="im-card-meta">${metaParts.join(" · ") || "—"}</div>
                <div class="im-binding-target">
                    <span class="im-binding-target-label">${imEsc(imT("Agent target"))}</span>
                    <div class="im-binding-target-row">
                        <select class="im-target-input" data-channel="${imEsc(ch)}"
                            data-peer-id="${imEsc(b.peer_id)}"
                            data-account-id="${imEsc(b.account_id || "")}">${slugOpts}</select>
                        <input type="text" class="im-target-custom" placeholder="${imEsc(imT("or type site identifier"))}"
                            aria-label="${imEsc(imT("Custom site identifier"))}">
                        <button type="button" class="im-btn-primary btn-im-set-target"
                            data-channel="${imEsc(ch)}"
                            data-peer-id="${imEsc(b.peer_id)}"
                            data-account-id="${imEsc(b.account_id || "")}">${imEsc(imT("Save"))}</button>
                    </div>
                </div>
            </div>
            <div class="im-card-actions">
                <button type="button" class="im-btn-danger btn-im-revoke"
                    data-channel="${imEsc(ch)}"
                    data-peer-id="${imEsc(b.peer_id)}"
                    data-account-id="${imEsc(b.account_id || "")}">${imEsc(imT("Unbind"))}</button>
            </div>
        </div>`;
    }).join("");
    container.querySelectorAll(".btn-im-set-target").forEach(btn => {
        btn.onclick = async () => {
            const channel = btn.getAttribute("data-channel");
            const peerId = btn.getAttribute("data-peer-id");
            const accountId = btn.getAttribute("data-account-id") || undefined;
            const card = btn.closest(".im-card");
            const select = card && card.querySelector(".im-target-input");
            const custom = card && card.querySelector(".im-target-custom");
            const customVal = (custom && custom.value || "").trim();
            const targetSlug = customVal || (select && select.value || "").trim() || "__workspace_agent__";
            if (!channel || !peerId) return;
            showInlineMessage(container, "");
            try {
                const body = { channel, peer_id: peerId, target_slug: targetSlug };
                if (accountId) body.account_id = accountId;
                await api("POST", "/im/bindings/target", body);
                showToast(imT("Target site saved:") + " " + targetSlug, "success");
                loadMessagingTab();
            } catch (e) {
                showInlineMessage(container, peerId + ": " + (e.message || String(e)), "error");
            }
        };
    });
    container.querySelectorAll(".btn-im-revoke").forEach(btn => {
        btn.onclick = async () => {
            const channel = btn.getAttribute("data-channel");
            const peerId = btn.getAttribute("data-peer-id");
            const accountId = btn.getAttribute("data-account-id") || undefined;
            if (!channel || !peerId) return;
            if (!confirm(imT("Unbind") + " " + channel + " " + imT("contact") + " " + peerId + "?")) return;
            showInlineMessage(container, "");
            try {
                const body = { channel, peer_id: peerId };
                if (accountId) body.account_id = accountId;
                await api("POST", "/im/bindings/revoke", body);
                showToast(imT("Binding revoked"), "success");
                loadMessagingTab();
            } catch (e) {
                showInlineMessage(container, peerId + ": " + (e.message || String(e)), "error");
            }
        };
    });
    imApplyI18n(container);
}

function initMessagingTab() {
    if (imMessagingInited) return;
    imMessagingInited = true;

    const btnRefresh = document.getElementById("btn-im-refresh");
    if (btnRefresh) btnRefresh.onclick = () => loadMessagingTab();

    const btnTg = document.getElementById("btn-im-add-telegram");
    if (btnTg) {
        btnTg.onclick = async () => {
            const tokenEl = document.getElementById("im-tg-token");
            const idEl = document.getElementById("im-tg-account-id");
            const msgEl = document.getElementById("im-tg-msg");
            const token = (tokenEl && tokenEl.value || "").trim();
            let accountId = (idEl && idEl.value || "").trim();
            if (!token) {
                imSetInline(msgEl, imT("Bot token required"), true);
                return;
            }
            if (!accountId) {
                // Prefer bot id prefix before ":" (Telegram token form 123456:AA...).
                const m = token.match(/^(\d+):/);
                accountId = m ? m[1] : ("tg-" + token.slice(0, 8));
            }
            imSetInline(msgEl, imT("Saving…"));
            btnTg.disabled = true;
            try {
                await api("POST", "/im/accounts", {
                    channel: "telegram",
                    account_id: accountId,
                    credential: token,
                    // Persist English label; UI translates via imT when rendering.
                    display_name: "Telegram bot",
                    status: "active",
                    start: true,
                });
                imSetInline(msgEl, imT("Saved account") + " " + accountId);
                if (tokenEl) tokenEl.value = "";
                showToast(imT("Telegram bot saved"), "success");
                loadMessagingTab();
            } catch (e) {
                imSetInline(msgEl, e.message || String(e), true);
            } finally {
                btnTg.disabled = false;
            }
        };
    }

    let imWeixinSessionId = null;
    let imWeixinLinked = false;

    const stopWeixinPoll = () => {
        if (imWeixinPollTimer) {
            clearInterval(imWeixinPollTimer);
            imWeixinPollTimer = null;
        }
    };

    const finishWeixinLoginUi = (msgEl, qrEl, verifyRow, message) => {
        stopWeixinPoll();
        imWeixinSessionId = null;
        imWeixinLinked = true;
        if (verifyRow) verifyRow.classList.add("hidden");
        if (qrEl) {
            qrEl.classList.add("hidden");
            qrEl.innerHTML = "";
        }
        imSetInline(msgEl, message || imT("WeChat linked"));
    };

    // Page-local QR image only. WeChat liteapp sets X-Frame-Options — iframe always fails ("refused to connect").
    const showWeixinQr = (url, qrEl) => {
        if (!qrEl || !url) return;
        qrEl.classList.remove("hidden");
        const raw = String(url);
        const scanHint = imEsc(imT("Scan with WeChat"));
        if (/^[A-Za-z0-9+/=]+$/.test(raw) && raw.length > 64 && !/^https?:/i.test(raw)) {
            qrEl.innerHTML =
                `<img class="im-wx-qr-img" src="data:image/png;base64,${raw}" alt="WeChat QR" width="220" height="220">` +
                `<div class="hint">${scanHint}</div>`;
            return;
        }
        if (/^https?:\/\//i.test(raw) && /\.(png|jpg|jpeg|gif|webp)(\?|$)/i.test(raw)) {
            qrEl.innerHTML =
                `<img class="im-wx-qr-img" src="${imEsc(raw)}" alt="WeChat QR" width="220" height="220">` +
                `<div class="hint">${scanHint}</div>`;
            return;
        }
        // Payload URL (e.g. liteapp.weixin.qq.com/…): encode as QR image in-page (no iframe).
        const qrImg = "https://api.qrserver.com/v1/create-qr-code/?size=220x220&margin=8&data="
            + encodeURIComponent(raw);
        let html = `<img class="im-wx-qr-img" src="${imEsc(qrImg)}" alt="WeChat QR" width="220" height="220" referrerpolicy="no-referrer">`;
        html += `<div class="hint">${scanHint}</div>`;
        if (/^https?:\/\//i.test(raw)) {
            html += `<div class="im-wx-qr-link"><a href="${imEsc(raw)}" target="_blank" rel="noopener">${imEsc(imT("Open link on phone browser"))}</a></div>`;
        }
        qrEl.innerHTML = html;
    };

    const handleWeixinStatus = (st, qrEl, msgEl, verifyRow) => {
        if (!st) return false;
        if (st.qrcode_url && !imWeixinLinked) showWeixinQr(st.qrcode_url, qrEl);
        if (st.status === "need_verifycode") {
            if (verifyRow) verifyRow.classList.remove("hidden");
            imSetInline(msgEl, st.message || imT("Enter the verify code shown in WeChat"));
            return false;
        }
        if (st.status === "confirmed" || st.status === "success" || (st.ok === true && st.account) || st.already_connected) {
            let okMsg = imT("WeChat linked — chat with the same WeChat account that scanned");
            if (st.already_connected) okMsg = imT("Already connected");
            else if (st.auto_bound) okMsg = imT("WeChat linked and contact auto-bound — you can chat now");
            else if (st.scanner_user_id) okMsg = imT("WeChat linked — contact will bind on first message from scanner");
            finishWeixinLoginUi(msgEl, qrEl, verifyRow, okMsg);
            showToast(st.auto_bound ? imT("WeChat linked + contact bound") : imT("WeChat account linked"), "success");
            loadMessagingTab();
            return true;
        }
        // After confirmed, server clears session; late polls must not paint red error.
        if (st.status === "expired" || st.ok === false) {
            const err = String(st.error || st.status || "");
            if (/no active login session/i.test(err) || /expired/i.test(err)) {
                if (imWeixinLinked) {
                    finishWeixinLoginUi(msgEl, qrEl, verifyRow, imT("WeChat linked"));
                    return true;
                }
                // Might race just after confirm before account list refresh — stop poll, soft message.
                stopWeixinPoll();
                imWeixinSessionId = null;
                if (qrEl) { qrEl.classList.add("hidden"); qrEl.innerHTML = ""; }
                imSetInline(msgEl, imT("Session ended — if account appears above, login succeeded"));
                loadMessagingTab();
                return true;
            }
            stopWeixinPoll();
            imSetInline(msgEl, err || "error", true);
            return true;
        }
        if (st.status === "scaned" || st.status === "scanned") {
            imSetInline(msgEl, imT("Scanned — confirm on phone…"));
        } else if (st.status === "wait") {
            imSetInline(msgEl, imT("Scan the QR with WeChat…"));
        }
        return false;
    };

    const btnWx = document.getElementById("btn-im-weixin-login");
    if (btnWx) {
        btnWx.onclick = async () => {
            const qrEl = document.getElementById("im-weixin-qr");
            const msgEl = document.getElementById("im-weixin-msg");
            const verifyRow = document.getElementById("im-weixin-verify-row");
            imWeixinLinked = false;
            imSetInline(msgEl, imT("Starting…"));
            if (verifyRow) verifyRow.classList.add("hidden");
            if (qrEl) {
                qrEl.classList.add("hidden");
                qrEl.innerHTML = "";
            }
            stopWeixinPoll();
            imWeixinSessionId = null;
            btnWx.disabled = true;
            try {
                const start = await api("POST", "/im/weixin/login/start", {});
                if (start && start.stub) {
                    imSetInline(msgEl, start.error || imT("WeChat login not implemented yet (M4)"), true);
                    return;
                }
                if (start && start.qrcode_url) showWeixinQr(start.qrcode_url, qrEl);
                else if (start && start.qrcode_base64) showWeixinQr(start.qrcode_base64, qrEl);
                imSetInline(msgEl, imT("Scan the QR with WeChat…"));
                const sessionId = start && (start.session_id || start.qrcode_id || start.id);
                imWeixinSessionId = sessionId || null;
                if (sessionId) {
                    let tries = 0;
                    imWeixinPollTimer = setInterval(async () => {
                        tries += 1;
                        if (tries > 90) {
                            stopWeixinPoll();
                            imSetInline(msgEl, imT("QR expired or timed out"), true);
                            return;
                        }
                        try {
                            const st = await api("GET", "/im/weixin/login/status?session_id=" + encodeURIComponent(sessionId));
                            handleWeixinStatus(st, qrEl, msgEl, verifyRow);
                        } catch (err) {
                            // keep polling; transient errors ok
                        }
                    }, 2000);
                }
            } catch (e) {
                imSetInline(msgEl, e.message || String(e), true);
            } finally {
                btnWx.disabled = false;
            }
        };
    }

    const btnWxVerify = document.getElementById("btn-im-weixin-verify");
    if (btnWxVerify) {
        btnWxVerify.onclick = async () => {
            const msgEl = document.getElementById("im-weixin-msg");
            const qrEl = document.getElementById("im-weixin-qr");
            const verifyRow = document.getElementById("im-weixin-verify-row");
            const codeEl = document.getElementById("im-weixin-verify");
            const code = (codeEl && codeEl.value || "").trim();
            if (!imWeixinSessionId) {
                imSetInline(msgEl, imWeixinLinked ? imT("Already linked") : imT("No active QR session — click Show QR code"), !imWeixinLinked);
                return;
            }
            if (!code) {
                imSetInline(msgEl, imT("Verify code required"), true);
                return;
            }
            try {
                const st = await api("GET",
                    "/im/weixin/login/status?session_id=" + encodeURIComponent(imWeixinSessionId) +
                    "&verify_code=" + encodeURIComponent(code));
                if (!handleWeixinStatus(st, qrEl, msgEl, verifyRow)) {
                    imSetInline(msgEl, (st && (st.message || st.status)) || imT("Waiting…"));
                }
            } catch (e) {
                imSetInline(msgEl, e.message || String(e), true);
            }
        };
    }

    const chElBind = document.getElementById("im-bind-channel");
    if (chElBind) {
        chElBind.onchange = () => {
            // Re-filter bot account dropdown for the selected channel.
            const acctEl = document.getElementById("im-accounts-list");
            // Reload accounts from last messaging load by re-fetching lightly.
            loadMessagingTab();
        };
    }

    const btnLink = document.getElementById("btn-im-link-peer");
    if (btnLink) {
        btnLink.onclick = async () => {
            const chEl = document.getElementById("im-bind-channel");
            const acctEl = document.getElementById("im-link-account");
            const peerEl = document.getElementById("im-link-peer");
            const nameEl = document.getElementById("im-link-display");
            const targetEl = document.getElementById("im-link-target");
            const targetCustomEl = document.getElementById("im-link-target-custom");
            const skipEl = document.getElementById("im-link-skip-resolve");
            const msgEl = document.getElementById("im-link-msg");
            const channel = (chEl && chEl.value) || "telegram";
            const accountId = (acctEl && acctEl.value || "").trim();
            const peerId = (peerEl && peerEl.value || "").trim();
            const displayName = (nameEl && nameEl.value || "").trim();
            const customTarget = (targetCustomEl && targetCustomEl.value || "").trim();
            const targetSlug = customTarget
                || (targetEl && targetEl.value || "").trim()
                || "__workspace_agent__";
            const skipResolve = !!(skipEl && skipEl.checked);
            if (!accountId) {
                imSetInline(msgEl, imT("Select a bot account (save Telegram bot first)"), true);
                return;
            }
            if (!peerId) {
                imSetInline(msgEl, imT("Contact ID required (Telegram numeric user ID)"), true);
                return;
            }
            imSetInline(msgEl, imT("Linking…"));
            btnLink.disabled = true;
            try {
                const body = {
                    channel,
                    account_id: accountId,
                    peer_id: peerId,
                    skip_resolve: skipResolve,
                    target_slug: targetSlug,
                };
                if (displayName) body.display_name = displayName;
                const res = await api("POST", "/im/bindings/link", body);
                let okMsg = imT("Contact linked");
                if (res && res.binding && res.binding.peer_id) {
                    okMsg += " · " + res.binding.peer_id;
                }
                const boundTarget = (res && res.binding && res.binding.target_slug) || targetSlug;
                if (boundTarget) okMsg += " · " + imT("target") + " " + boundTarget;
                if (res && res.binding && res.binding.target_error) {
                    okMsg += " · " + imT("target warning:") + " " + res.binding.target_error;
                }
                if (res && res.notice_sent) okMsg += " · " + imT("notified on Telegram");
                else if (res && res.notice_error) okMsg += " · " + imT("(bot could not DM yet — open bot chat once)");
                imSetInline(msgEl, okMsg);
                showToast(imT("Contact linked →") + " " + boundTarget, "success");
                if (peerEl) peerEl.value = "";
                if (targetCustomEl) targetCustomEl.value = "";
                loadMessagingTab();
            } catch (e) {
                // Shown inline in #im-link-msg; no duplicate toast.
                imSetInline(msgEl, e.message || String(e), true);
            } finally {
                btnLink.disabled = false;
            }
        };
    }

    const btnCode = document.getElementById("btn-im-bind-code");
    if (btnCode) {
        btnCode.onclick = async () => {
            const chEl = document.getElementById("im-bind-channel");
            const outEl = document.getElementById("im-bind-code-out");
            const channel = (chEl && chEl.value) || "telegram";
            if (outEl) { outEl.textContent = "…"; outEl.classList.remove("inline-alert-error"); }
            try {
                const res = await api("POST", "/im/bindings/code", { channel });
                const code = res && res.code;
                const exp = res && res.expires_at;
                if (outEl) {
                    let hint = "";
                    if (channel === "telegram") {
                        hint = "  " + imT("— send /start") + " " + code + " " + imT("to the bot (webhook required)");
                    }
                    outEl.textContent = code
                        ? (imT("Code:") + " " + code + (exp ? ("  " + imT("(expires") + " " + exp + ")") : "") + hint)
                        : imT("No code returned");
                }
                if (code) {
                    try { await copyToClipboard(String(code)); showToast(imT("Bind code copied"), "success"); } catch (_) {}
                }
            } catch (e) {
                // Error is already shown in the code output area.
                if (outEl) { outEl.textContent = e.message || String(e); outEl.classList.add("inline-alert-error"); }
                else showToast(e.message || String(e), "error");
            }
        };
    }

    const btnComplete = document.getElementById("btn-im-complete-bind");
    if (btnComplete) {
        btnComplete.onclick = async () => {
            const chEl = document.getElementById("im-bind-channel");
            const code = (document.getElementById("im-complete-code") && document.getElementById("im-complete-code").value || "").trim();
            const accountId = (document.getElementById("im-complete-account") && document.getElementById("im-complete-account").value || "").trim();
            const peerId = (document.getElementById("im-complete-peer") && document.getElementById("im-complete-peer").value || "").trim();
            const channel = (chEl && chEl.value) || "telegram";
            const completeAnchor = btnComplete.closest(".im-link-grid") || btnComplete;
            showInlineMessage(completeAnchor, "");
            if (!code || !accountId || !peerId) {
                showInlineMessage(completeAnchor, imT("Code, account ID and contact ID are required"), "error");
                return;
            }
            btnComplete.disabled = true;
            try {
                await api("POST", "/im/bindings/complete", {
                    channel,
                    code,
                    account_id: accountId,
                    peer_id: peerId,
                });
                showToast(imT("Binding completed"), "success");
                loadMessagingTab();
            } catch (e) {
                showInlineMessage(completeAnchor, e.message || String(e), "error");
            } finally {
                btnComplete.disabled = false;
            }
        };
    }

}

// opts.skipLoad — only flip visible tab (showConfig defers data load until prefs settle).
// Normalize every settings tab to the same structure: a single inner
// .config-tab-scroll wrapping the tab's content. General already ships with
// one in markup; the rest get wrapped here so all tabs share identical top
// spacing + scroll behavior (no first-row clipping under the header).
function normalizeConfigTabScroll() {
    document.querySelectorAll(".config-tab-content").forEach(tab => {
        if (tab.querySelector(":scope > .config-tab-scroll")) return;
        const scroll = document.createElement("div");
        scroll.className = "config-tab-scroll";
        while (tab.firstChild) scroll.appendChild(tab.firstChild);
        tab.appendChild(scroll);
    });
}
normalizeConfigTabScroll();

function showRootOnlyConfigTabs() {
    if (currentUserRole !== "root") return;
    ["tab-maintenance", "tab-sandbox", "tab-diagnostics", "tab-caches", "tab-mcp", "tab-service-connections"].forEach(id => {
        const tab = document.getElementById(id);
        if (tab) tab.classList.remove("hidden");
    });
}

function switchConfigTab(tabName, opts) {
    showRootOnlyConfigTabs();
    document.querySelectorAll(".config-tab").forEach(t => t.classList.remove("active"));
    document.querySelectorAll(".config-tab-content").forEach(c => c.classList.remove("active"));
    const tabBtn = document.querySelector(`.config-tab[data-tab="${tabName}"]`);
    if (tabBtn) tabBtn.classList.add("active");
    const tabContent = document.querySelector(`.config-tab-content[data-tab="${tabName}"]`);
    if (tabContent) tabContent.classList.add("active");
    if (opts && opts.skipLoad) return;
    if (tabName === "caches") loadCaches();
    if (tabName === "model-pricing") loadModelPricing();
    if (tabName === "maintenance") refreshMaintenanceStatus();
    if (tabName === "usage") { loadMyUsage(); if (currentUserRole === "root") loadTokenUsage(); }
    if (tabName === "ai") {
        const perSlugCb = document.getElementById("cfg-provider-per-slug");
        if (perSlugCb) perSlugCb.checked = isChatProviderPerSlug();
        const customModelsCb = document.getElementById("cfg-custom-models");
        if (customModelsCb) customModelsCb.checked = chatCustomModelsEnabled;
    }
    if (tabName === "diagnostics") runDiagnostics();
    if (tabName === "account") { loadApiTokens(); loadApiTokenSitesCheckboxes(); }
    if (tabName === "mcp") loadMcpServers();
    if (tabName === "service-connections") loadServiceConnections();
    if (tabName === "quick-replies") loadQuickRepliesEditor();
    if (tabName === "messaging") loadMessagingTab();
    if (tabName === "keyboard") {
        document.getElementById("cfg-chat-send-key").value = localStorage.getItem("chat_send_key") || "enter";
        if (typeof LuanKeybindings !== "undefined") {
            LuanKeybindings.renderSettings("cfg-keybindings", _kbHandle, saveKeyboardPrefs);
        }
    }
}

document.querySelectorAll(".config-tab").forEach(tab => {
    tab.onclick = () => {
        const name = tab.dataset.tab;
        rememberSettingsTab(name);
        // Commit navigation before tab loading, which may fail synchronously.
        // Avoid hashchange → full showConfig while settings already open.
        const nextHash = "settings/" + name;
        if (location.hash.replace(/^#/, "") !== nextHash) {
            _settingsTabHashOnly = true;
            location.hash = nextHash;
        }
        switchConfigTab(name);
    };
});

// Diagnostics tab

function setDiagStatus(id, status, detail, hint) {
    const row = document.getElementById(id);
    const ind = row.querySelector(".diag-indicator");
    ind.className = "diag-indicator " + status;
    const detailEl = row.querySelector(".diag-detail");
    detailEl.textContent = detail || "";
    let hintEl = row.querySelector(".diag-hint");
    if (hint) {
        if (!hintEl) { hintEl = document.createElement("div"); hintEl.className = "diag-hint"; row.appendChild(hintEl); }
        hintEl.innerHTML = hint;
    } else if (hintEl) {
        hintEl.remove();
    }
}

function runDiagnostics() {
    setDiagStatus("diag-ws", "running", "Connecting...");
    setDiagStatus("diag-sse", "running", "Connecting...");
    setDiagStatus("diag-api", "running", "Testing...");

    // WebSocket test (unified WA chat route)
    const wsStart = performance.now();
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const wsUrl = proto + "//" + location.host + "/_api/sites/__workspace_agent__/chat";
    try {
        const ws = new WebSocket(wsUrl);
        const wsTimeout = setTimeout(() => { ws.close(); setDiagStatus("diag-ws", "fail", "Timeout (5s)"); }, 5000);
        const wsHint = 'May be missing reverse proxy config. For Nginx:<pre>map $http_upgrade $connection_upgrade {\n    default upgrade;\n    \'\'      \'\';\n}\nserver {\n    proxy_http_version 1.1;\n    proxy_set_header Upgrade $http_upgrade;\n    proxy_set_header Connection $connection_upgrade;\n}</pre>';
        ws.onopen = () => {
            const latency = Math.round(performance.now() - wsStart);
            setDiagStatus("diag-ws", "pass", "Connected in " + latency + "ms");
            clearTimeout(wsTimeout);
            ws.close();
        };
        ws.onerror = () => {
            clearTimeout(wsTimeout);
            setDiagStatus("diag-ws", "fail", "Connection failed", wsHint);
        };
    } catch (e) {
        setDiagStatus("diag-ws", "fail", e.message);
    }

    // SSE test - verify stream stays alive (not killed by proxy timeout)
    const sseAbort = new AbortController();
    const sseHint = 'May be missing reverse proxy config. For Nginx:<pre>proxy_http_version 1.1;\nproxy_buffering off;\nproxy_cache off;\nproxy_read_timeout 86400s;</pre>';
    fetch("/_api/sites/__workspace_agent__/chat", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({connect: true}),
        signal: sseAbort.signal,
    }).then(async resp => {
        if (!resp.ok) { setDiagStatus("diag-sse", "fail", "HTTP " + resp.status, sseHint); return; }
        const reader = resp.body.getReader();
        const first = await reader.read();
        if (first.done || !first.value || first.value.length === 0) {
            setDiagStatus("diag-sse", "fail", "Empty response", sseHint); return;
        }
        setDiagStatus("diag-sse", "running", "Connected, checking stream stays alive...");
        const result = await Promise.race([
            reader.read().then(r => r.done ? "closed" : "data"),
            new Promise(resolve => setTimeout(() => resolve("alive"), 5000)),
        ]);
        sseAbort.abort();
        if (result === "closed") {
            setDiagStatus("diag-sse", "fail", "Stream closed by proxy", sseHint);
        } else {
            setDiagStatus("diag-sse", "pass", "Stream OK (held 5s)");
        }
    }).catch(e => {
        if (e.name !== "AbortError") setDiagStatus("diag-sse", "fail", e.message, sseHint);
    });

    // API test
    const apiStart = performance.now();
    fetch("/_api/auth/me", {credentials: "same-origin"}).then(resp => {
        const latency = Math.round(performance.now() - apiStart);
        if (resp.ok) setDiagStatus("diag-api", "pass", "200 OK in " + latency + "ms");
        else setDiagStatus("diag-api", "fail", "HTTP " + resp.status);
    }).catch(e => {
        setDiagStatus("diag-api", "fail", e.message);
    });
}

document.getElementById("btn-run-diagnostics").onclick = runDiagnostics;

async function runLuaConsole() {
    const editor = document.getElementById("lua-console-script");
    const output = document.getElementById("lua-console-output");
    const run = document.getElementById("btn-lua-console-run");
    if (!editor || !output || !run) return;
    run.disabled = true;
    output.textContent = window.LuanI18n ? LuanI18n.t("Running…") : "Running…";
    try {
        const result = await api("POST", "/lua_console", {script: editor.value});
        const lines = [];
        (result.output || []).forEach(item => {
            const level = item.level || "output";
            const label = window.LuanI18n ? LuanI18n.t(level) : level;
            lines.push(`[${label}] ${item.text || ""}`);
        });
        const status = result.ok ? "Completed" : "Failed";
        const statusTemplate = window.LuanI18n ? LuanI18n.t(`${status} in {elapsed} ms`) : `${status} in {elapsed} ms`;
        lines.push(`\n${statusTemplate.replace("{elapsed}", String(result.elapsed_ms || 0))}`);
        output.textContent = lines.join("\n");
        output.dataset.status = result.ok ? "success" : "error";
    } catch (error) {
        const errorLabel = window.LuanI18n ? LuanI18n.t("error") : "error";
        output.textContent = `[${errorLabel}] ${error.message || String(error)}`;
        output.dataset.status = "error";
    } finally {
        run.disabled = false;
    }
}

document.getElementById("btn-lua-console-run").onclick = runLuaConsole;
document.getElementById("btn-lua-console-clear").onclick = () => {
    const output = document.getElementById("lua-console-output");
    if (output) { output.textContent = ""; delete output.dataset.status; }
};
document.getElementById("lua-console-script").addEventListener("keydown", event => {
    if ((event.ctrlKey || event.metaKey) && event.key === "Enter") {
        event.preventDefault();
        runLuaConsole();
    }
});

async function loadFuncTracker(forceGc) {
    const endpoint = forceGc ? "/func-tracker/gc" : "/func-tracker";
    const method = forceGc ? "POST" : "GET";
    const data = await api(method, endpoint);
    if (!data) return;
    const summary = document.getElementById("func-tracker-summary");
    summary.textContent = `${data.total_alive} alive / ${data.total_tracked} total tracked`;
    const container = document.getElementById("func-tracker-results");
    const grouped = {};
    data.entries.forEach(e => {
        const key = `${e.user_id}/${e.slug}/${e.path}`;
        if (!grouped[key]) grouped[key] = {username: e.username, slug: e.slug, path: e.path, hashes: []};
        grouped[key].hashes.push(e.hash);
    });
    const warnings = [];
    const counts = {};
    Object.values(grouped).forEach(g => {
        if (g.hashes.length > 1) warnings.push(g);
        const ukey = g.username;
        counts[ukey] = (counts[ukey] || 0) + g.hashes.length;
    });
    let html = "";
    if (warnings.length > 0) {
        html += `<div style="margin:8px 0;padding:8px;background:#fff3e0;border:1px solid #ffe0b2;border-radius:4px">`;
        html += `<div style="font-weight:600;color:#e65100;margin-bottom:6px">⚠ ${warnings.length} potential leak(s)</div>`;
        warnings.forEach(w => {
            html += `<div style="font-size:12px;margin:4px 0"><b>${esc(w.username)}</b> / ${esc(w.slug)} / ${esc(w.path)}: ${w.hashes.map(h => `<code>${h}</code>`).join(", ")}</div>`;
        });
        html += `</div>`;
    }
    html += `<div style="margin-top:8px;font-size:12px;color:#666">`;
    Object.entries(counts).sort((a,b) => b[1]-a[1]).forEach(([user, count]) => {
        html += `<div>${esc(user)}: ${count} functions</div>`;
    });
    html += `</div>`;
    container.innerHTML = html;
}
document.getElementById("btn-func-refresh").onclick = () => loadFuncTracker(false);
document.getElementById("btn-func-gc").onclick = () => loadFuncTracker(true);

async function loadLuaMemory() {
    const summary = document.getElementById("lua-memory-summary");
    const details = document.getElementById("lua-memory-details");
    summary.textContent = "Loading...";
    details.innerHTML = "";
    const data = await api("GET", "/lua-memory");
    if (!data) { summary.textContent = "Failed to load"; return; }
    const reclaimPct = data.total_memory_kb > 0 ? (data.gc_reclaimable_kb / data.total_memory_kb * 100).toFixed(1) : "0.0";
    summary.innerHTML = [
        `<b>Total:</b> ${fmtBytes(data.total_memory_kb * 1024)}`,
        `<b>After GC:</b> ${fmtBytes(data.after_gc_kb * 1024)}`,
        `<b>GC Reclaimable:</b> ${fmtBytes(data.gc_reclaimable_kb * 1024)} (${reclaimPct}%)`,
        `<b>Modules:</b> ${data.loaded_module_count}`,
        `<b>Globals:</b> ${data.global_entries}`,
        `<b>Registry:</b> ${data.registry_entries}`,
    ].join(" &nbsp;|&nbsp; ");
    let html = "";
    // Cache stats
    if (data.cache_stats && Object.keys(data.cache_stats).length) {
        html += `<div style="margin:8px 0"><b>${window.LuanI18n ? window.LuanI18n.t("LRU Caches") : "LRU Caches"}</b></div>`;
        for (const [name, s] of Object.entries(data.cache_stats)) {
            const hitRate = (s.hits + s.misses) > 0 ? (s.hits / (s.hits + s.misses) * 100).toFixed(1) : "—";
            html += `<div style="font-size:12px;margin:2px 0;padding:2px 0;border-bottom:1px solid #eee">` +
                `<b>${esc(name)}</b>: ${s.size}/${s.max_size} entries` +
                (s.bytes_used > 0 ? `, ${fmtBytes(s.bytes_used)}` : "") +
                `, Hit: ${hitRate}%, Miss: ${s.misses}, Evict: ${s.evictions}</div>`;
        }
    }
    // Loaded modules
    html += `<details style="margin-top:8px"><summary style="cursor:pointer;font-weight:600">` +
        `Loaded Modules (${data.loaded_module_count}) — ` +
        `${data.loaded_module_types.table} tables, ${data.loaded_module_types.function} functions` +
        `</summary><div style="font-size:12px;max-height:300px;overflow-y:auto;column-count:3;margin-top:4px">`;
    data.loaded_modules.forEach(m => { html += `<div>${esc(m)}</div>`; });
    html += `</div></details>`;
    details.innerHTML = html;
}
document.getElementById("btn-lua-memory").onclick = loadLuaMemory;

// Active Processes (root-only process_manager registry)
async function loadProcessManager() {
    const summary = document.getElementById("proc-manager-summary");
    const container = document.getElementById("proc-manager-results");
    summary.textContent = "Loading...";
    container.innerHTML = "";
    let data;
    try {
        data = await api("GET", "/process-manager");
    } catch (e) {
        summary.textContent = "Failed to load: " + e.message;
        return;
    }
    const procs = (data && data.processes) || [];
    summary.textContent = procs.length + " active process(es)";
    if (procs.length === 0) {
        container.innerHTML = `<div style="font-size:12px;color:#999">No active processes.</div>`;
        return;
    }
    let html = `<table style="width:100%;border-collapse:collapse;font-size:12px">`;
    html += `<tr style="text-align:left;border-bottom:1px solid #ddd">` +
        `<th style="padding:4px">ID</th><th style="padding:4px">PID</th>` +
        `<th style="padding:4px">Kind</th><th style="padding:4px">Slug</th>` +
        `<th style="padding:4px">Age</th><th style="padding:4px"></th></tr>`;
    const now = Date.now() / 1000;
    procs.forEach(p => {
        const owner = p.owner || {};
        const kind = owner.kind || "?";
        const slug = owner.slug || "—";
        const age = p.started_at ? Math.max(0, Math.round(now - p.started_at)) + "s" : "—";
        html += `<tr style="border-bottom:1px solid #eee">` +
            `<td style="padding:4px">${esc(String(p.id))}</td>` +
            `<td style="padding:4px">${esc(String(p.pid == null ? "—" : p.pid))}</td>` +
            `<td style="padding:4px">${esc(kind)}</td>` +
            `<td style="padding:4px">${esc(slug)}</td>` +
            `<td style="padding:4px">${esc(age)}</td>` +
            `<td style="padding:4px"><button class="danger" data-proc-kill="${esc(String(p.id))}">Kill</button></td>` +
            `</tr>`;
    });
    html += `</table>`;
    container.innerHTML = html;
    container.querySelectorAll("[data-proc-kill]").forEach(btn => {
        btn.onclick = async () => {
            const id = Number(btn.getAttribute("data-proc-kill"));
            if (!confirm("Terminate process " + id + "?")) return;
            try {
                await api("POST", "/process-manager/kill", { id });
            } catch (e) {
                alert("Kill failed: " + e.message);
            }
            loadProcessManager();
        };
    });
}
document.getElementById("btn-proc-refresh").onclick = loadProcessManager;
document.getElementById("btn-proc-kill-all").onclick = async () => {
    if (!confirm("Terminate ALL active processes?")) return;
    try {
        const r = await api("POST", "/process-manager/kill", { all: true });
        alert("Terminated " + (r.closed || 0) + " process(es).");
    } catch (e) {
        alert("Kill all failed: " + e.message);
    }
    loadProcessManager();
};

// Model pricing settings and Usage cost helpers.
let modelPricingRows = [];
let modelPricingFilter = "";
function normalizeModelPrice(value) {
    const n = Number(value);
    if (!Number.isFinite(n)) return value;
    return Number(Math.round((n + Number.EPSILON) * 1000000000000) / 1000000000000);
}
function modelPriceValue(v) {
    if (v == null || v === "") return "";
    const normalized = normalizeModelPrice(v);
    return typeof normalized === "number" ? String(normalized) : String(v);
}
function renderModelPricing() {
    const el = document.getElementById("model-pricing-table");
    if (!el) return;
    if (!Array.isArray(modelPricingRows) || modelPricingRows.length === 0) { el.innerHTML = `<div class="model-pricing-empty">${esc(tr("No model pricing configured."))}</div>`; return; }
    const filter = modelPricingFilter.trim().toLocaleLowerCase();
    const rows = filter ? modelPricingRows.filter(r => String(r.model || "").toLocaleLowerCase().includes(filter)) : modelPricingRows;
    if (rows.length === 0) { el.innerHTML = `<div class="model-pricing-empty">${esc(tr("No matching models."))}</div>`; return; }
    let html = `<table class="model-pricing-table"><thead><tr><th>${esc(tr("Model"))}</th><th class="model-pricing-group">${esc(tr("Input"))}</th><th class="model-pricing-group">${esc(tr("Output"))}</th><th class="model-pricing-group">${esc(tr("Cache Read"))}</th><th class="model-pricing-group">${esc(tr("Cache Create"))}</th>${currentUserRole === "root" ? `<th>${esc(tr("Actions"))}</th>` : ""}</tr></thead><tbody>`;
    for (const r of rows) {
        const actions = currentUserRole === "root" ? `<td><span class="model-pricing-actions"><button type="button" class="btn-small model-price-edit" data-id="${r.id}">${esc(tr("Edit"))}</button><button type="button" class="btn-small btn-danger model-price-delete" data-id="${r.id}">${esc(tr("Delete"))}</button></span></td>` : "";
        html += `<tr><td class="model-pricing-model">${esc(r.model)}</td><td>${esc(modelPriceValue(r.input_price))}</td><td>${esc(modelPriceValue(r.output_price))}</td><td>${esc(modelPriceValue(r.cache_read_price))}</td><td>${esc(modelPriceValue(r.cache_create_price))}</td>${actions}</tr>`;
    }
    html += "</tbody></table>";
    el.innerHTML = html;
    if (currentUserRole === "root") {
        el.querySelectorAll(".model-price-edit").forEach(b => b.onclick = () => editModelPrice(Number(b.dataset.id)));
        el.querySelectorAll(".model-price-delete").forEach(b => b.onclick = async () => { if (await confirmModal(tr("Delete this model price?"))) { await api("DELETE", "/model-prices/" + b.dataset.id); loadModelPricing(); } });
    }
}
const modelPricingFilterInput = document.getElementById("model-pricing-filter");
if (modelPricingFilterInput) modelPricingFilterInput.addEventListener("input", () => { modelPricingFilter = modelPricingFilterInput.value; renderModelPricing(); });
if (!window.__modelPricingI18nBound) {
    window.__modelPricingI18nBound = true;
    document.addEventListener("luan:i18n-applied", () => {
        if (document.getElementById("model-pricing-table") && Array.isArray(modelPricingRows) && modelPricingRows.length) renderModelPricing();
    });
}
async function loadModelPricing() {
    const el = document.getElementById("model-pricing-table");
    if (!el) return;
    el.innerHTML = `<p>${esc(tr("Loading..."))}</p>`;
    try { modelPricingRows = await api("GET", "/model-prices") || []; renderModelPricing(); } catch (e) { el.innerHTML = `<p style="color:red">${esc(e.message || e)}</p>`; }
}
function editModelPrice(id) {
    const r = modelPricingRows.find(x => Number(x.id) === id);
    if (!r) return;
    document.getElementById("model-price-id").value = r.id;
    document.getElementById("model-price-model").value = r.model || "";
    document.getElementById("model-price-input").value = modelPriceValue(r.input_price);
    document.getElementById("model-price-output").value = modelPriceValue(r.output_price);
    document.getElementById("model-price-read").value = modelPriceValue(r.cache_read_price);
    document.getElementById("model-price-create").value = modelPriceValue(r.cache_create_price);
    document.getElementById("model-pricing-form").style.display = "";
}
function clearModelPriceForm() { document.getElementById("model-pricing-form").style.display = "none"; document.getElementById("model-price-id").value = ""; }
for (const [id, handler] of [["btn-add-model-price", () => { clearModelPriceForm(); document.getElementById("model-pricing-form").style.display = ""; }], ["btn-cancel-model-price", clearModelPriceForm]]) { const el = document.getElementById(id); if (el) el.onclick = handler; }
const saveModelPriceButton = document.getElementById("btn-save-model-price");
if (saveModelPriceButton) saveModelPriceButton.onclick = async () => {
    const id = document.getElementById("model-price-id").value;
    const data = { model: document.getElementById("model-price-model").value.trim(), input_price: document.getElementById("model-price-input").value, output_price: document.getElementById("model-price-output").value, cache_read_price: document.getElementById("model-price-read").value, cache_create_price: document.getElementById("model-price-create").value };
    try { await api(id ? "PUT" : "POST", id ? "/model-prices/" + id : "/model-prices", data); clearModelPriceForm(); loadModelPricing(); } catch (e) { alert("Failed: " + (e.message || e)); }
};
const exportModelPriceButton = document.getElementById("btn-export-model-prices");
if (exportModelPriceButton) exportModelPriceButton.onclick = async () => {
    try {
        const data = await api("GET", "/model-prices/export");
        const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json;charset=utf-8" });
        const url = URL.createObjectURL(blob);
        const link = document.createElement("a");
        link.href = url;
        link.download = "luan-model-prices.json";
        link.click();
        URL.revokeObjectURL(url);
    } catch (e) { alert("Export failed: " + (e.message || e)); }
};
const importModelPriceButton = document.getElementById("btn-import-model-prices");
const modelPriceFile = document.getElementById("model-prices-file");
const resetModelPriceButton = document.getElementById("btn-reset-model-prices");
const fetchModelPriceButton = document.getElementById("btn-fetch-model-prices");
const modelPriceUrlInput = document.getElementById("model-prices-url");
function liteLlmPricePerMillion(value) {
    const n = Number(value);
    if (!Number.isFinite(n) || n < 0) return null;
    return normalizeModelPrice(n * 1000000);
}
function liteLlmPricesToImport(data) {
    if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("Invalid LiteLLM price format");
    const prices = [];
    for (const [model, item] of Object.entries(data)) {
        if (!item || typeof item !== "object") continue;
        const input = liteLlmPricePerMillion(item.input_cost_per_token);
        const output = liteLlmPricePerMillion(item.output_cost_per_token);
        const cacheRead = liteLlmPricePerMillion(item.cache_read_input_token_cost);
        const cacheCreate = liteLlmPricePerMillion(item.cache_creation_input_token_cost);
        if (input == null && output == null && cacheRead == null && cacheCreate == null) continue;
        prices.push({model, input_price: input, output_price: output, cache_read_price: cacheRead, cache_create_price: cacheCreate});
    }
    return {version: 2, currency: "USD", prices};
}
function refreshModelPricingRootControls() {
    const isRoot = currentUserRole === "root";
    if (importModelPriceButton) importModelPriceButton.style.display = isRoot ? "" : "none";
    if (resetModelPriceButton) resetModelPriceButton.style.display = isRoot ? "" : "none";
    if (fetchModelPriceButton) fetchModelPriceButton.style.display = isRoot ? "" : "none";
    if (modelPriceUrlInput) modelPriceUrlInput.disabled = !isRoot;
}
refreshModelPricingRootControls();
if (importModelPriceButton && modelPriceFile) {
    importModelPriceButton.onclick = () => modelPriceFile.click();
    modelPriceFile.onchange = async () => {
        const file = modelPriceFile.files && modelPriceFile.files[0];
        modelPriceFile.value = "";
        if (!file) return;
        try {
            const data = JSON.parse(await file.text());
            if (!data || !Array.isArray(data.prices)) throw new Error("Invalid export format");
            if (!await confirmModal("Import " + data.prices.length + " model prices? Existing provider/model entries will be updated.")) return;
            const result = await api("POST", "/model-prices/import", data);
            await loadModelPricing();
            alert("Imported " + (result.imported || 0) + " price(s)." + (result.failed ? " Failed: " + result.failed : ""));
        } catch (e) { alert("Import failed: " + (e.message || e)); }
    };
}
if (fetchModelPriceButton) fetchModelPriceButton.onclick = async () => {
    if (currentUserRole !== "root") return;
    const source = (modelPriceUrlInput && modelPriceUrlInput.value || "").trim();
    if (!source) { alert(tr("Prices URL is required.")); return; }
    try {
        new URL(source);
        fetchModelPriceButton.disabled = true;
        fetchModelPriceButton.textContent = tr("Fetching...");
        const response = await fetch(source, {cache: "no-store"});
        if (!response.ok) throw new Error(tr("HTTP request failed: ") + response.status);
        const data = liteLlmPricesToImport(await response.json());
        if (!data.prices.length) throw new Error(tr("No priced models found"));
        if (!await confirmModal(tr("Import ") + data.prices.length + tr(" model prices from the URL? Existing provider/model entries will be updated."))) return;
        const result = await api("POST", "/model-prices/import", data);
        await loadModelPricing();
        alert(tr("Fetched and imported ") + (result.imported || 0) + tr(" price(s).") + (result.failed ? tr(" Failed: ") + result.failed : ""));
    } catch (e) { alert(tr("Fetch prices failed: ") + (e.message || e)); }
    finally { fetchModelPriceButton.disabled = false; fetchModelPriceButton.textContent = tr("Fetch Prices"); }
};
if (resetModelPriceButton) resetModelPriceButton.onclick = async () => { if (currentUserRole === "root" && await confirmModal(tr("Clear all model pricing?"))) { await api("POST", "/model-prices/reset", {}); loadModelPricing(); } };

// Token Usage tab (ccusage-like columns; lifetime totals)

function usageRowNums(r) {
    const input = Number(r && r.prompt_tokens) || 0;
    const output = Number(r && r.completion_tokens) || 0;
    const cacheCreate = Number(r && r.cache_creation_tokens) || 0;
    const cacheRead = Number(r && r.cached_tokens) || 0;
    const calls = Number(r && r.call_count) || 0;
    const cost = r && r.estimated_cost != null ? Number(r.estimated_cost) : null;
    return {
        calls,
        input,
        output,
        cacheCreate,
        cacheRead,
        cost,
        total: input + output,
    };
}

function usageCachePercent(input, cached) {
    const value = Number(input) || 0;
    return value > 0 ? `${(((Number(cached) || 0) / value) * 100).toFixed(2)}%` : "—";
}

function usageNumCell(n) {
    const v = Number(n) || 0;
    return `<td style="padding:5px 6px;text-align:right;font-variant-numeric:tabular-nums" title="${esc(v.toLocaleString())}">${fmtCount(v)}</td>`;
}

function usagePercentCell(input, cached) {
    const value = usageCachePercent(input, cached);
    return `<td style="padding:5px 6px;text-align:right;font-variant-numeric:tabular-nums" title="${esc(value)}">${esc(value)}</td>`;
}

function usageCostCell(n) {
    if (n == null || !Number.isFinite(Number(n))) return `<td style="padding:5px 6px;text-align:right;color:#888" title="No model price configured">—</td>`;
    const v = Number(n);
    return `<td style="padding:5px 6px;text-align:right;font-variant-numeric:tabular-nums" title="${esc(v.toFixed(5))}">$${v.toFixed(5)}</td>`;
}

/** ccusage-style table: Input / Cache Read / Input Cache % / Output / Cache Create / Total (+ optional User). */
function renderCcusageStyleUsageTable(rows, opts) {
    opts = opts || {};
    const includeUser = !!opts.includeUser;
    const allowDelete = !!opts.allowDelete;
    const list = Array.isArray(rows) ? rows.slice() : [];
    list.sort((a, b) => usageRowNums(b).total - usageRowNums(a).total);

    const sum = { calls: 0, input: 0, output: 0, cacheCreate: 0, cacheRead: 0, cost: 0, total: 0 };
    let html = `<table class="usage-cc-table" style="width:100%;border-collapse:collapse;font-size:13px">
        <thead><tr style="border-bottom:2px solid #ddd;text-align:left">
            ${includeUser ? '<th style="padding:6px">User</th>' : ""}
            <th style="padding:6px">Provider</th>
            <th style="padding:6px">Model</th>
            <th style="padding:6px;text-align:right">Calls</th>
            <th style="padding:6px;text-align:right">Input</th>
            <th style="padding:6px;text-align:right">Cache Read</th>
            <th style="padding:6px;text-align:right">${esc(tr("Input Cache %"))}</th>
            <th style="padding:6px;text-align:right">Output</th>
            <th style="padding:6px;text-align:right">Cache Create</th>
            <th style="padding:6px;text-align:right">Total Tokens</th>
            <th style="padding:6px;text-align:right">Cost</th>
            ${allowDelete ? '<th style="padding:6px"></th>' : ""}
        </tr></thead><tbody>`;

    for (const r of list) {
        const n = usageRowNums(r);
        sum.calls += n.calls;
        sum.input += n.input;
        sum.output += n.output;
        sum.cacheCreate += n.cacheCreate;
        sum.cacheRead += n.cacheRead;
        sum.cost += n.cost || 0;
        sum.total += n.total;
        html += `<tr style="border-bottom:1px solid #eee">
            ${includeUser ? `<td style="padding:5px 6px">${esc(r.username || "")}</td>` : ""}
            <td style="padding:5px 6px">${esc(r.provider || "")}</td>
            <td style="padding:5px 6px;font-family:monospace;font-size:12px">${esc(r.model || "")}</td>
            ${usageNumCell(n.calls)}
            ${usageNumCell(n.input)}
            ${usageNumCell(n.cacheRead)}
            ${usagePercentCell(n.input, n.cacheRead)}
            ${usageNumCell(n.output)}
            ${usageNumCell(n.cacheCreate)}
            ${usageNumCell(n.total)}
            ${usageCostCell(n.cost)}
            ${allowDelete ? `<td style="padding:5px 6px;text-align:right"><button type="button" class="btn-small btn-danger usage-cell-delete" data-provider="${esc(r.provider || "")}" data-model="${esc(r.model || "")}" title="${tr("Delete usage cell")}">${tr("Delete")}</button></td>` : ""}
        </tr>`;
    }

    const labelCols = includeUser ? 3 : 2;
    html += `<tr style="border-top:2px solid #ccc;font-weight:600;background:rgba(234,179,8,0.08)">
        <td style="padding:6px;color:#b45309" colspan="${labelCols}">Total</td>
        ${usageNumCell(sum.calls)}
        ${usageNumCell(sum.input)}
        ${usageNumCell(sum.cacheRead)}
        ${usagePercentCell(sum.input, sum.cacheRead)}
        ${usageNumCell(sum.output)}
        ${usageNumCell(sum.cacheCreate)}
        ${usageNumCell(sum.total)}
        ${usageCostCell(sum.cost)}
        ${allowDelete ? "<td></td>" : ""}
    </tr>`;
    html += "</tbody></table>";
    return html;
}

async function loadTokenUsage() {
    const container = document.getElementById("token-usage-table");
    container.innerHTML = "<p>Loading...</p>";
    try {
        const rows = await api("GET", "/token-usage");
        if (!rows || rows.length === 0) {
            container.innerHTML = "<p style='color:#888'>No token usage data yet.</p>";
            return;
        }
        container.innerHTML = renderCcusageStyleUsageTable(rows, { includeUser: true });
    } catch (e) {
        container.innerHTML = `<p style="color:red">Failed to load: ${esc(e.message || String(e))}</p>`;
    }
}

async function loadMyUsage() {
    const container = document.getElementById("my-usage-table");
    container.innerHTML = "<p>Loading...</p>";
    try {
        const rows = await api("GET", "/my-usage");
        if (!rows || rows.length === 0) {
            container.innerHTML = "<p style='color:#888'>No usage data yet.</p>";
            return;
        }
        container.innerHTML = renderCcusageStyleUsageTable(rows, { includeUser: false, allowDelete: currentUserRole === "root" });
        if (currentUserRole === "root") {
            container.querySelectorAll(".usage-cell-delete").forEach((btn) => {
                btn.onclick = async () => {
                    const provider = btn.dataset.provider || "";
                    const model = btn.dataset.model || "";
                    if (!await confirmModal(tr("Delete usage data for this model? This cannot be undone. If this model is currently in use, new usage data may appear after deletion; you can retry later."))) return;
                    btn.disabled = true;
                    try {
                        await api("DELETE", "/my-usage", { provider, model });
                        await loadMyUsage();
                    } catch (e) {
                        btn.disabled = false;
                        alert("Failed: " + (e.message || e));
                    }
                };
            });
        }
    } catch (e) {
        container.innerHTML = `<p style="color:red">Failed to load: ${esc(e.message || String(e))}</p>`;
    }
}

document.getElementById("btn-clear-my-usage").onclick = async () => {
    if (!await confirmModal("Clear your usage data?")) return;
    try {
        await api("DELETE", "/my-usage");
        loadMyUsage();
    } catch (e) { alert("Failed: " + (e.message || e)); }
};
document.getElementById("btn-clear-all-usage").onclick = async () => {
    if (!await confirmModal("Clear ALL users' usage data? This cannot be undone.")) return;
    try {
        await api("DELETE", "/token-usage");
        loadTokenUsage();
        loadMyUsage();
    } catch (e) { alert("Failed: " + (e.message || e)); }
};

// Maintenance mode

async function refreshMaintenanceStatus() {
    try {
        const res = await api("GET", "/maintenance/status");
        const btn = document.getElementById("btn-maint-toggle");
        const statusEl = document.getElementById("maint-status-text");
        const actionsEl = document.getElementById("maint-actions");
        if (res.active) {
            statusEl.textContent = tr("Maintenance mode is ACTIVE");
            statusEl.style.color = "#e74c3c";
            btn.textContent = tr("Leave Maintenance Mode");
            btn.className = "";
            actionsEl.classList.remove("hidden");
            document.getElementById("maint-db-type").textContent = res.db_type || "unknown";
            const dbSwitchEl = document.getElementById("maint-db-switch");
            if (res.has_mariadb) {
                dbSwitchEl.classList.remove("hidden");
                const target = res.db_type === "mariadb" ? "sqlite" : "mariadb";
                document.getElementById("maint-db-target").textContent = target;
            } else {
                dbSwitchEl.classList.add("hidden");
            }
        } else {
            statusEl.textContent = tr("System is running normally");
            statusEl.style.color = "#27ae60";
            btn.textContent = tr("Enter Maintenance Mode");
            btn.className = "danger";
            actionsEl.classList.add("hidden");
        }
    } catch (e) {
        document.getElementById("maint-status-text").textContent = "Error: " + e.message;
    }
}

async function toggleMaintenance() {
    const res = await api("GET", "/maintenance/status");
    if (res.active) {
        if (!await confirmModal(tr("Leave maintenance mode? System will resume normal operation."))) return;
        await api("POST", "/maintenance/leave");
        showToast(tr("Maintenance mode deactivated"));
    } else {
        if (!await confirmModal(tr("Enter maintenance mode? All requests will be blocked."))) return;
        await api("POST", "/maintenance/enter");
        showToast(tr("Maintenance mode activated"));
    }
    await refreshMaintenanceStatus();
}

async function maintBackup() {
    const anchor = document.getElementById("btn-maint-backup");
    showInlineMessage(anchor, "");
    try {
        const resp = await fetch(API + "/maintenance/backup", {method: "POST", credentials: "same-origin"});
        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            showInlineMessage(anchor, tr("Backup failed: ") + (err.error || resp.statusText), "error");
            return;
        }
        const blob = await resp.blob();
        const url = URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = url;
        a.download = resp.headers.get("Content-Disposition")?.match(/filename=(.+)/)?.[1] || "luan-backup.tar.gz";
        a.click();
        URL.revokeObjectURL(url);
        showToast("Backup downloaded", "success");
    } catch (e) {
        showInlineMessage(anchor, tr("Backup failed: ") + e.message, "error");
    }
}

async function maintRestore() {
    const fileInput = document.getElementById("maint-restore-file");
    const anchor = fileInput.closest(".maint-restore-row") || fileInput;
    showInlineMessage(anchor, "");
    if (!fileInput.files || !fileInput.files[0]) {
        showInlineMessage(anchor, "Please select a backup file", "error");
        return;
    }
    if (!await confirmModal("This will completely overwrite all data. Are you sure?")) return;
    if (!await confirmModal("This cannot be undone. Confirm restore?")) return;

    const btn = document.getElementById("btn-maint-restore");
    btn.disabled = true;
    btn.textContent = "Restoring...";

    try {
        const resp = await fetch(API + "/maintenance/restore", {
            method: "POST",
            headers: {"Content-Type": "application/gzip"},
            body: fileInput.files[0],
            credentials: "same-origin"
        });
        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            showInlineMessage(anchor, tr("Restore failed: ") + (err.error || resp.statusText), "error");
            return;
        }
        showToast("Restore completed successfully", "success");
        await refreshMaintenanceStatus();
    } catch (e) {
        showInlineMessage(anchor, tr("Restore failed: ") + e.message, "error");
    } finally {
        btn.disabled = false;
        btn.textContent = "Restore";
        fileInput.value = "";
    }
}

async function maintDbSwitch() {
    const anchor = document.getElementById("maint-db-switch");
    showInlineMessage(anchor, "");
    try {
        const res = await api("GET", "/maintenance/status");
        const target = res.db_type === "mariadb" ? "sqlite" : "mariadb";
        if (!await confirmModal(`Switch database from ${res.db_type} to ${target}? Data will be migrated if the target is empty.`)) return;
        const result = await api("POST", "/maintenance/db/switch", {target});
        showToast(`Switched to ${result.db_type}` + (result.migrated ? " (data migrated)" : ""), "success");
        await refreshMaintenanceStatus();
    } catch (e) {
        showInlineMessage(anchor, tr("DB switch failed: ") + e.message, "error");
    }
}

document.getElementById("btn-change-password").onclick = async () => {
    const msg = document.getElementById("account-pass-msg");
    const newPass = document.getElementById("account-new-pass").value;
    const confirmPass = document.getElementById("account-confirm-pass").value;
    if (!newPass || newPass.length < 4) { msg.textContent = tr("Min 4 characters"); msg.style.color = "#c62828"; return; }
    if (newPass !== confirmPass) { msg.textContent = tr("Passwords don't match"); msg.style.color = "#c62828"; return; }
    try {
        await api("POST", "/auth/change-password", {password: newPass});
        msg.textContent = tr("Password updated"); msg.style.color = "#2e7d32";
        document.getElementById("account-new-pass").value = "";
        document.getElementById("account-confirm-pass").value = "";
    } catch (e) {
        msg.textContent = e.message || tr("Failed"); msg.style.color = "#c62828";
    }
    setTimeout(() => { msg.textContent = ""; }, 3000);
};

document.getElementById("btn-logout").onclick = async () => {
    const all = document.getElementById("logout-all-check").checked;
    await fetch(API + "/auth/logout", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify(all ? {all: true} : {})
    });
    location.href = "/_login.html";
};

function formatTokenPerms(perms, legacyFullApi) {
    if (!perms) return `<span class="token-perm-badge no-access">${esc(tr("No access"))}</span>`;
    const parts = [];
    if (perms.sites) {
        if (perms.sites.includes("*")) parts.push(`<span class="token-perm-badge sites-all">${esc(tr("All sites"))}</span>`);
        else if (perms.sites.length > 0) parts.push(perms.sites.join(", "));
        else parts.push(`<span class="token-perm-badge no-access">${esc(tr("No sites"))}</span>`);
    } else {
        parts.push(`<span class="token-perm-badge no-access">${esc(tr("No sites"))}</span>`);
    }
    if (perms.api && Array.isArray(perms.scopes) && perms.scopes.length > 0) {
        parts.push(`<span class="token-perm-badge api-badge">${esc(perms.scopes.map(scope => tr(scope)).join(", "))}</span>`);
    } else if (perms.api) parts.push(`<span class="token-perm-badge api-badge">${esc(tr("All API"))}</span>`);
    else if (legacyFullApi) parts.push(`<span class="token-perm-badge sites-all">${esc(tr("Legacy full API"))}</span>`);
    return parts.join(" ");
}

let _allSiteSlugs = [];

async function loadApiTokens() {
    const container = document.getElementById("api-tokens-list");
    try {
        const [tokens, sites] = await Promise.all([api("GET", "/tokens"), api("GET", "/sites")]);
        _allSiteSlugs = (sites || []).map(s => ({slug: s.slug, name: s.name || s.slug}));
        if (!tokens || tokens.length === 0) {
            container.innerHTML = '<div class="api-tokens-empty">' + esc(tr("No API tokens created yet.")) + '</div>';
            return;
        }
        container.innerHTML = tokens.map(t => {
            const permsHtml = formatTokenPerms(t.permissions, t.legacy_full_api);
            const date = new Date(t.created_at * 1000).toLocaleDateString();
            return `<div class="api-token-card" data-token-id="${esc(t.id)}" data-token="${esc(t.token || "")}" data-perms='${esc(JSON.stringify(t.permissions || {}))}'>
                <div class="api-token-card-info">
                    <span class="api-token-name">${esc(t.name || "—")}</span>
                    <div class="api-token-card-meta">
                        <code>#${esc(t.id)} · ${esc(t.prefix)}${"•".repeat(8)}</code>
                        <span>${date}</span>
                    </div>
                    <div class="api-token-card-perms">${permsHtml}</div>
                </div>
                <div class="api-token-card-actions">
                    <button type="button" class="token-copy-btn">${tr("Copy")}</button>
                    <button type="button" class="token-edit-btn">${tr("Edit")}</button>
                    <button type="button" class="token-delete-btn">${tr("Revoke")}</button>
                </div>
            </div>`;
        }).join("");
        container.querySelectorAll(".token-copy-btn").forEach(btn => {
            const row = btn.closest(".api-token-card");
            btn.onclick = async () => {
                const token = row.dataset.token || "";
                if (!token) return;
                try {
                    await copyToClipboard(token);
                    const original = btn.textContent;
                    btn.textContent = tr("Copied!");
                    setTimeout(() => { btn.textContent = original; }, 1500);
                } catch (e) {
                    showToast(tr("Copy failed") + ": " + (e.message || e), "error");
                }
            };
        });
        container.querySelectorAll(".token-edit-btn").forEach(btn => {
            const row = btn.closest(".api-token-card");
            btn.onclick = () => openTokenEditDialog(row.dataset.tokenId, JSON.parse(row.dataset.perms || "{}"));
        });
        container.querySelectorAll(".token-delete-btn").forEach(btn => {
            btn.onclick = () => deleteApiToken(btn.closest(".api-token-card").dataset.tokenId);
        });
    } catch (e) {
        container.innerHTML = '<div class="api-tokens-empty">' + esc(tr("Failed to load tokens.")) + '</div>';
    }
}

let _editingTokenId = null;
const ROOT_ONLY_TOKEN_SCOPES = new Set([
    "process:read", "process:kill",
    "llm_traces:read", "llm_traces:delete",
    "usage:read", "usage:delete",
    "providers:read", "providers:write",
    "pricing:read", "pricing:write",
    "tokens:read", "tokens:write",
    "users:read", "users:write",
]);

function tokenScopeInputs(selector) {
    const inputs = Array.from(document.querySelectorAll(selector + " input[data-token-scope]"));
    inputs.forEach(cb => {
        const rootOnly = ROOT_ONLY_TOKEN_SCOPES.has(cb.dataset.tokenScope);
        const label = cb.closest("label");
        if (label) label.classList.toggle("hidden", rootOnly && currentUserRole !== "root");
        if (rootOnly && currentUserRole !== "root") cb.checked = false;
    });
    return inputs.filter(cb => !ROOT_ONLY_TOKEN_SCOPES.has(cb.dataset.tokenScope) || currentUserRole === "root");
}

function openTokenEditDialog(tokenId, perms) {
    _editingTokenId = tokenId;
    const dlg = document.getElementById("dialog-token-edit");
    const isAllSites = perms.sites && perms.sites.includes("*");
    const selectedSites = new Set((!isAllSites && perms.sites) || []);
    document.getElementById("token-edit-title").textContent = tr("Edit Token") + " #" + tokenId;
    const allCb = document.getElementById("token-edit-all-sites");
    allCb.checked = isAllSites;
    const list = document.getElementById("token-edit-sites-list");
    list.innerHTML = _allSiteSlugs.map(s => {
        const checked = selectedSites.has(s.slug) ? "checked" : "";
        const disabled = isAllSites ? "disabled" : "";
        return `<label class="api-token-site-item"><input type="checkbox" value="${esc(s.slug)}" ${checked} ${disabled}> ${esc(s.name)}</label>`;
    }).join("");
    const allowApiCb = document.getElementById("token-edit-allow-api");
    const hasScopes = Array.isArray(perms.scopes) && perms.scopes.length > 0;
    allowApiCb.checked = perms.api === true && !hasScopes;
    const scopeInputs = tokenScopeInputs("#token-edit-api-scopes");
    const selectedScopes = new Set(hasScopes ? perms.scopes : []);
    scopeInputs.forEach(cb => {
        cb.checked = selectedScopes.has(cb.dataset.tokenScope);
        cb.disabled = allowApiCb.checked;
    });
    allowApiCb.onchange = function() {
        scopeInputs.forEach(cb => {
            cb.disabled = this.checked;
            if (this.checked) cb.checked = false;
        });
    };
    allCb.onchange = function() {
        list.querySelectorAll("input[type=checkbox]").forEach(cb => {
            cb.disabled = this.checked;
            if (this.checked) cb.checked = false;
        });
    };
    // Keep this dialog out of the native top layer so Settings can still be
    // closed while token editing is open.
    dlg.show();
}

async function loadApiTokenSitesCheckboxes() {
    const container = document.getElementById("api-token-sites-list");
    if (!container) return;
    try {
        const sites = await api("GET", "/sites");
        if (!container.isConnected) return;
        if (!sites || sites.length === 0) {
            container.innerHTML = `<span class="hint">${esc(tr("No sites yet"))}</span>`;
            return;
        }
        container.innerHTML = sites.map(s =>
            `<label class="api-token-site-item"><input type="checkbox" value="${esc(s.slug)}"> ${esc(s.name || s.slug)}</label>`
        ).join("");
    } catch (e) {
        if (container.isConnected) container.innerHTML = `<span class="hint">${esc(tr("Failed to load sites"))}</span>`;
    }
}

document.getElementById("btn-create-api-token").onclick = async () => {
    const dlg = document.getElementById("dialog-token-create");
    document.getElementById("token-create-name").value = "";
    document.getElementById("token-create-token").value = "";
    document.getElementById("token-create-all-sites").checked = false;
    const allowApiCb = document.getElementById("token-create-allow-api");
    allowApiCb.checked = false;
    const scopeInputs = tokenScopeInputs("#token-create-api-scopes");
    scopeInputs.forEach(cb => { cb.checked = false; cb.disabled = false; });
    allowApiCb.onchange = function() {
        scopeInputs.forEach(cb => {
            cb.disabled = this.checked;
            if (this.checked) cb.checked = false;
        });
    };
    const list = document.getElementById("token-create-sites-list");
    const sites = await api("GET", "/sites");
    list.innerHTML = (sites || []).map(s =>
        `<label class="api-token-site-item"><input type="checkbox" value="${esc(s.slug)}"> ${esc(s.name || s.slug)}</label>`
    ).join("");
    document.getElementById("token-create-all-sites").onchange = function() {
        list.querySelectorAll("input[type=checkbox]").forEach(cb => {
            cb.disabled = this.checked;
            if (this.checked) cb.checked = false;
        });
    };
    // Keep this dialog out of the native top layer so Settings can still be
    // closed while token creation is open.
    dlg.show();
};

document.getElementById("btn-token-create-cancel").onclick = () => document.getElementById("dialog-token-create").close();
document.getElementById("btn-token-create-save").onclick = async () => {
    const name = document.getElementById("token-create-name").value.trim();
    if (!name) { alert(tr("Name is required")); return; }
    const allSites = document.getElementById("token-create-all-sites").checked;
    const allowApi = document.getElementById("token-create-allow-api").checked;
    let sites;
    if (allSites) {
        sites = ["*"];
    } else {
        sites = [];
        document.querySelectorAll("#token-create-sites-list input[type=checkbox]:checked").forEach(cb => {
            sites.push(cb.value);
        });
    }
    const scopes = Array.from(tokenScopeInputs("#token-create-api-scopes").filter(cb => cb.checked)).map(cb => cb.dataset.tokenScope);
    const permissions = {sites, api: allowApi || scopes.length > 0};
    if (!allowApi && scopes.length > 0) permissions.scopes = scopes;
    const customToken = document.getElementById("token-create-token").value.trim();
    const btn = document.getElementById("btn-token-create-save");
    btn.disabled = true;
    try {
        const payload = {name, permissions};
        if (customToken) payload.token = customToken;
        await api("POST", "/tokens", payload);
        document.getElementById("dialog-token-create").close();
        await loadApiTokens();
    } catch (e) {
        alert(tr("Failed to create token") + ": " + (e.message || e));
    } finally {
        btn.disabled = false;
    }
};

async function deleteApiToken(tokenId) {
    if (!await confirmModal(tr("Revoke this API token? Any applications using it will lose access."))) return;
    try {
        await api("DELETE", "/tokens/" + tokenId);
        loadApiTokens();
    } catch (e) {
        alert(tr("Failed to revoke token") + ": " + (e.message || e));
    }
}
document.getElementById("btn-maint-toggle").onclick = toggleMaintenance;
document.getElementById("btn-maint-backup").onclick = maintBackup;
document.getElementById("btn-maint-restore").onclick = maintRestore;
document.getElementById("btn-maint-db-switch").onclick = maintDbSwitch;

function startDrag(cursor) {
    document.body.style.userSelect = "none";
    document.body.style.cursor = cursor;
    document.querySelectorAll("iframe").forEach(f => f.style.pointerEvents = "none");
}
function endDrag() {
    document.body.style.userSelect = "";
    document.body.style.cursor = "";
    document.querySelectorAll("iframe").forEach(f => f.style.pointerEvents = "");
}
// A pointer can be released inside an iframe or while the tab loses focus. In
// either case the old mouseup-only cleanup may not run, leaving Preview inert.
window.addEventListener("pointerup", endDrag, true);
window.addEventListener("pointercancel", endDrag, true);
window.addEventListener("blur", endDrag);

// Chat resize handle (height)
(function() {
    const handle = document.getElementById("chat-resize-handle");
    const panel = document.getElementById("chat-panel");
    const inputArea = document.getElementById("chat-input-area");
    const messagesEl = document.getElementById("chat-messages");
    const MIN_INPUT_HEIGHT = 80;
    const MIN_MESSAGES_HEIGHT = 100;

    const saved = localStorage.getItem("chat_input_height");
    if (saved) inputArea.style.height = saved + "px";

    let startY, startH, dragging = false;
    handle.addEventListener("pointerdown", (e) => {
        if (e.button !== undefined && e.button !== 0) return;
        e.preventDefault();
        startY = e.clientY;
        startH = inputArea.offsetHeight;
        dragging = true;
        try { handle.setPointerCapture(e.pointerId); } catch (err) {}
        startDrag("row-resize");
        handle.addEventListener("pointermove", onMove);
        handle.addEventListener("pointerup", onUp);
        handle.addEventListener("pointercancel", onUp);
        handle.addEventListener("lostpointercapture", onUp);
    });
    function onMove(e) {
        const delta = startY - e.clientY;
        const panelH = panel.offsetHeight;
        const otherH = panel.offsetHeight - messagesEl.offsetHeight - inputArea.offsetHeight;
        const maxInput = panelH - otherH - MIN_MESSAGES_HEIGHT;
        const newH = Math.max(MIN_INPUT_HEIGHT, Math.min(maxInput, startH + delta));
        inputArea.style.height = newH + "px";
    }
    function onUp(e) {
        if (!dragging) return;
        dragging = false;
        try { handle.releasePointerCapture(e.pointerId); } catch (err) {}
        endDrag();
        handle.removeEventListener("pointermove", onMove);
        handle.removeEventListener("pointerup", onUp);
        handle.removeEventListener("pointercancel", onUp);
        handle.removeEventListener("lostpointercapture", onUp);
        localStorage.setItem("chat_input_height", inputArea.offsetHeight);
    }
})();

// Sidebar collapse / expand
(function() {
    const sidebar = document.getElementById("sidebar");
    const btn = document.getElementById("btn-sidebar-collapse");
    if (!sidebar || !btn) return;

    const SIDEBAR_DEFAULT_W = 240;
    const SIDEBAR_MIN_W = 160;
    const SIDEBAR_MAX_W = 420;

    function applySidebarCollapsed(collapsed, persist) {
        // Mobile drawer: collapse rail is unused (button hidden via CSS)
        if (typeof isMobileAdminLayout === "function" && isMobileAdminLayout()) {
            collapsed = false;
        }
        sidebar.classList.toggle("collapsed", !!collapsed);
        btn.textContent = collapsed ? "››" : "‹‹";
        btn.title = tr(collapsed ? "Expand Sidebar" : "Collapse Sidebar");
        btn.setAttribute("aria-label", btn.title);
        btn.setAttribute("aria-expanded", collapsed ? "false" : "true");
        if (persist !== false) localStorage.setItem("sidebar_collapsed", collapsed ? "1" : "0");
        if (!collapsed) {
            const savedW = parseInt(localStorage.getItem("sidebar_width"), 10);
            const w = (savedW >= SIDEBAR_MIN_W && savedW <= SIDEBAR_MAX_W) ? savedW : SIDEBAR_DEFAULT_W;
            sidebar.style.width = w + "px";
        } else {
            sidebar.style.width = "";
        }
    }

    // restore without transition flash
    sidebar.classList.add("no-transition");
    const wantCollapsed = localStorage.getItem("sidebar_collapsed") === "1"
        && !(typeof isMobileAdminLayout === "function" && isMobileAdminLayout());
    applySidebarCollapsed(wantCollapsed, false);
    requestAnimationFrame(() => sidebar.classList.remove("no-transition"));

    btn.onclick = () => {
        if (typeof isMobileAdminLayout === "function" && isMobileAdminLayout()) return;
        applySidebarCollapsed(!sidebar.classList.contains("collapsed"));
    };
})();

// Sidebar width drag
(function() {
    const handle = document.getElementById("sidebar-width-handle");
    const sidebar = document.getElementById("sidebar");
    if (!handle || !sidebar) return;
    const MIN_WIDTH = 160;
    const MAX_WIDTH = 420;

    const saved = parseInt(localStorage.getItem("sidebar_width"), 10);
    if (saved >= MIN_WIDTH && saved <= MAX_WIDTH && !sidebar.classList.contains("collapsed")) {
        sidebar.style.width = saved + "px";
    }

    let startX, startW, dragging = false;
    handle.addEventListener("pointerdown", (e) => {
        if (sidebar.classList.contains("collapsed")) return;
        if (e.button !== undefined && e.button !== 0) return;
        e.preventDefault();
        startX = e.clientX;
        startW = sidebar.offsetWidth;
        dragging = true;
        try { handle.setPointerCapture(e.pointerId); } catch (err) {}
        handle.classList.add("dragging");
        sidebar.classList.add("no-transition");
        startDrag("col-resize");
        handle.addEventListener("pointermove", onMove);
        handle.addEventListener("pointerup", onUp);
        handle.addEventListener("pointercancel", onUp);
        handle.addEventListener("lostpointercapture", onUp);
    });
    function onMove(e) {
        const delta = e.clientX - startX;
        const newW = Math.max(MIN_WIDTH, Math.min(MAX_WIDTH, startW + delta));
        sidebar.style.width = newW + "px";
    }
    function onUp(e) {
        if (!dragging) return;
        dragging = false;
        try { handle.releasePointerCapture(e.pointerId); } catch (err) {}
        endDrag();
        handle.classList.remove("dragging");
        sidebar.classList.remove("no-transition");
        handle.removeEventListener("pointermove", onMove);
        handle.removeEventListener("pointerup", onUp);
        handle.removeEventListener("pointercancel", onUp);
        handle.removeEventListener("lostpointercapture", onUp);
        if (!sidebar.classList.contains("collapsed")) {
            localStorage.setItem("sidebar_width", sidebar.offsetWidth);
        }
    }
})();

// Horizontal panel resizing is managed by reconcilePanelLayout() above. It creates
// one handle for every pair of adjacent visible panels and stores each width independently.

// Keyboard shortcut
document.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
        const openDialog = document.querySelector("dialog[open]");
        if (openDialog && (openDialog.id === "dialog-token-create" || openDialog.id === "dialog-token-edit")) {
            e.preventDefault();
            openDialog.close();
            return;
        }
        if (!document.getElementById("config-view").classList.contains("hidden") && !openDialog) {
            e.preventDefault();
            closeConfig();
            return;
        }
    }
    if ((e.ctrlKey || e.metaKey) && e.key === "s") {
        e.preventDefault();
        if (currentFile) saveFile();
    }
});

// ---- Keybindings (global single-key shortcuts) ----
/** Save chat_send_key + keybindings to server user prefs. */
function saveKeyboardPrefs() {
    const body = {
        chat_send_key: localStorage.getItem("chat_send_key") || "enter",
    };
    try {
        const raw = localStorage.getItem("luan_keybindings");
        if (raw) body.keybindings = JSON.parse(raw);
    } catch (e) {}
    api("PUT", "/user/prefs", body).catch(() => {});
}

var _kbHandle = (typeof LuanKeybindings !== "undefined") ? LuanKeybindings.setup({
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
        if (currentSite && typeof clearChat === "function") clearChat();
    },
    stop: function () {
        if (chatLoading && typeof stopChat === "function") stopChat();
    },
    resend: function () {
        if (typeof shouldShowChatResume === "function" && shouldShowChatResume()) {
            const btn = document.getElementById("btn-chat-resume");
            if (btn) btn.click();
        }
    },
    show_shortcuts: function () {
        LuanKeybindings.showHelp();
    },
}) : null;

// Hash-based navigation
async function restoreFromHash() {
    const hash = location.hash.replace(/^#/, "");
    if (!hash) return;
    const parts = hash.split("/");
    if (parts[0] === "settings") {
        // Tab bar already called switchConfigTab; hash was only for deep-link state.
        if (_settingsTabHashOnly) {
            _settingsTabHashOnly = false;
            return;
        }
        await showConfig(parts[1] || "general", true);
    } else if (parts[0] === "site" && parts[1]) {
        // selectSite already writes hash; hashchange must not re-fetch/reconnect the same site.
        if (currentSite && currentSite.slug === parts[1]) {
            if (!chatConn) connectChat(parts[1]);
            return;
        }
        let sites = Array.isArray(allSitesCache) && allSitesCache.length ? allSitesCache : null;
        if (!sites) {
            try { sites = await api("GET", "/sites"); } catch (_) { return; }
        }
        const site = (sites || []).find(s => s.slug === parts[1]);
        if (site) selectSite(site, true);
    }
}

window.addEventListener("hashchange", () => restoreFromHash());

// ---- Mobile admin layout (drawer + bottom nav + files/chat panes) ----
function isMobileAdminLayout() {
    return window.matchMedia && window.matchMedia("(max-width: 860px)").matches;
}

function openMobileSidebar() {
    const sidebar = document.getElementById("sidebar");
    const backdrop = document.getElementById("mobile-sidebar-backdrop");
    if (!sidebar) return;
    // Drawer mode: never use desktop collapsed rail
    sidebar.classList.remove("collapsed");
    sidebar.classList.add("mobile-open");
    if (backdrop) {
        backdrop.classList.remove("hidden");
        backdrop.setAttribute("aria-hidden", "false");
    }
}

function closeMobileSidebar() {
    const sidebar = document.getElementById("sidebar");
    const backdrop = document.getElementById("mobile-sidebar-backdrop");
    if (sidebar) sidebar.classList.remove("mobile-open");
    if (backdrop) {
        backdrop.classList.add("hidden");
        backdrop.setAttribute("aria-hidden", "true");
    }
}

// Mobile: show Agent chat as the main pane (avoids blank "none" content area).
function ensureMobileAgentPane() {
    if (typeof isMobileAdminLayout !== "function" || !isMobileAdminLayout()) return;
    if (!currentSite) return;
    const chat = document.getElementById("chat-panel");
    if (chat) {
        chat.classList.remove("hidden");
        if (!chatConn) connectChat(currentSite.slug);
    }
    if (typeof setMobilePane === "function") setMobilePane("chat");
    updateChatWidthHandle();
}

function syncMobileHeaderControls(pane) {
    const seg = document.getElementById("view-segment");
    if (!seg || typeof isMobileAdminLayout !== "function") return;
    seg.classList.toggle("mobile-hidden", isMobileAdminLayout() && pane !== "files");
}

function setMobilePane(pane) {
    const sc = document.getElementById("site-content");
    const chat = document.getElementById("chat-panel");
    if (!sc) return;
    if (pane === "chat") {
        sc.classList.add("mobile-pane-chat");
        if (chat) {
            chat.classList.remove("hidden");
            if (currentSite && !chatConn) connectChat(currentSite.slug);
        }
        syncMobileBottomNav("chat");
        syncMobileHeaderControls("chat");
        syncHeaderPanelButtons();
    } else {
        sc.classList.remove("mobile-pane-chat");
        // Keep chat panel mounted for desktop; CSS hides it on mobile files pane.
        if (chat && isMobileAdminLayout()) {
            // leave classList; absolute pane is toggled via mobile-pane-chat
        }
        syncMobileBottomNav("files");
        syncMobileHeaderControls("files");
        syncHeaderPanelButtons();
    }
}

function syncMobileBottomNav(active) {
    const nav = document.getElementById("mobile-bottom-nav");
    if (!nav) return;
    const configOpen = !document.getElementById("config-view").classList.contains("hidden");
    let tab = active;
    if (!tab) {
        if (configOpen) tab = "settings";
        else if (document.getElementById("site-content")
            && document.getElementById("site-content").classList.contains("mobile-pane-chat")) tab = "chat";
        else tab = "files";
    }
    nav.querySelectorAll("button[data-mobile-tab]").forEach((btn) => {
        btn.classList.toggle("active", btn.dataset.mobileTab === tab);
    });
}

(function setupMobileAdminNav() {
    const backdrop = document.getElementById("mobile-sidebar-backdrop");
    if (backdrop) backdrop.addEventListener("click", () => closeMobileSidebar());
    const sitesBtn = document.getElementById("btn-mobile-sites");
    if (sitesBtn) {
        sitesBtn.addEventListener("click", () => {
            const sidebar = document.getElementById("sidebar");
            if (sidebar && sidebar.classList.contains("mobile-open")) closeMobileSidebar();
            else openMobileSidebar();
        });
    }
    const nav = document.getElementById("mobile-bottom-nav");
    if (nav) {
        nav.addEventListener("click", (e) => {
            const btn = e.target.closest("button[data-mobile-tab]");
            if (!btn) return;
            const tab = btn.dataset.mobileTab;
            if (tab === "files") {
                closeMobileSidebar();
                if (!currentSite) {
                    showToast("Select a site first", true);
                    openMobileSidebar();
                    return;
                }
                document.getElementById("config-view").classList.add("hidden");
                document.getElementById("config-view-backdrop").classList.add("hidden");
                // Leaving a blank "none" files pane: restore file tree
                if (getContentView() === "none") setContentView("files");
                setMobilePane("files");
            } else if (tab === "chat") {
                closeMobileSidebar();
                if (!currentSite) {
                    showToast("Select a site first", true);
                    openMobileSidebar();
                    return;
                }
                document.getElementById("config-view").classList.add("hidden");
                document.getElementById("config-view-backdrop").classList.add("hidden");
                document.getElementById("chat-panel").classList.remove("hidden");
                setMobilePane("chat");
            } else if (tab === "settings") {
                closeMobileSidebar();
                showConfig();
            }
        });
    }
    const emptyBtn = document.getElementById("btn-empty-open-sites");
    if (emptyBtn) emptyBtn.addEventListener("click", () => openMobileSidebar());
    // Only react when the mobile breakpoint actually crosses — every resize
    // event used to thrash classes / ensureMobileAgentPane and felt like a full re-render.
    let lastMobileAdmin = isMobileAdminLayout();
    window.addEventListener("resize", () => {
        const mobile = isMobileAdminLayout();
        if (mobile === lastMobileAdmin) return;
        lastMobileAdmin = mobile;
        if (!mobile) {
            closeMobileSidebar();
            const sc = document.getElementById("site-content");
            if (sc) sc.classList.remove("mobile-pane-chat");
        } else {
            // Entering mobile: drop collapsed rail; avoid blank "none" main area
            const sidebar = document.getElementById("sidebar");
            if (sidebar) sidebar.classList.remove("collapsed");
            if (currentSite && getContentView() === "none") ensureMobileAgentPane();
            syncMobileBottomNav();
        }
    });
})();

// Init
(async function() {
    try {
        const me = await api("GET", "/auth/me");
        currentUserRole = me.role;
        currentUserId = me.id;
        currentUserTimezone = me.timezone || null;
        refreshModelPricingRootControls();
        showRootOnlyConfigTabs();
        document.getElementById("sidebar-title").textContent = "Hi " + me.username;
        if (currentUserRole === "root") {
            document.getElementById("tab-maintenance").classList.remove("hidden");
            document.getElementById("tab-sandbox").classList.remove("hidden");
            document.getElementById("section-all-usage").style.display = "";
            document.getElementById("tab-diagnostics").classList.remove("hidden");
            document.getElementById("tab-mcp").classList.remove("hidden");
            document.getElementById("tab-service-connections").classList.remove("hidden");
            const linkBtn = document.getElementById("btn-link-dir");
            if (linkBtn) linkBtn.classList.remove("hidden");
        }
        if (currentUserRole === "root" || currentUserRole === "admin") {
            document.querySelector('.config-tab[data-tab="users"]').classList.remove("hidden");
        } else {
            document.querySelector('.config-tab[data-tab="users"]').classList.add("hidden");
        }
        document.getElementById("btn-site-agent").classList.remove("hidden");
    } catch (e) {
        location.href = "/_login.html?redirect=/_admin/";
        return;
    }
    loadSiteUnreadFromStorage();
    syncRecentSiteRefresh();
    loadSiteUnreadExpiryFromStorage();
    if (siteUnreadExpiry.size > 0) ensureSiteUnreadTick();
    connectAdminStatusChannel();
    // Do NOT request Notification permission on bare load — browsers ignore it without
    // a user gesture and leave permission stuck at "default" (no system tray alerts).
    // First click/key primes the prompt; finishes before grant use in-app toast.
    primeBrowserNotifyOnUserGesture();
    loadSites();
    loadQuickReplies();
    initAutoHook();
    initMessagingTab();
    // Chat provider list is pushed by SSE (providers_snapshot event) on chat
    // connect — do not pre-fill from /config (would leak remote-side providers
    // into the chat select when a slug is bound via remote-hands).
    restoreFromHash();
})();

// ---- Onboarding Guide ----

function updateOnboardingEntry() {
    const entry = document.getElementById("onboarding-entry");
    const defaultEl = document.getElementById("empty-state-default");
    if (!entry || !defaultEl) return;
    const noSites = !allSitesCache || allSitesCache.length === 0;
    const noProviders = (!aiProviders || aiProviders.length === 0) && (!userProviders || userProviders.length === 0);
    if (noSites && noProviders) {
        entry.classList.remove("hidden");
        defaultEl.style.display = "none";
    } else {
        entry.classList.add("hidden");
        defaultEl.style.display = "";
    }
}

function openOnboardingGuide() {
    const overlay = document.getElementById("onboarding-overlay");
    if (!overlay) return;
    overlay.classList.remove("hidden");
    // Reset to first step
    document.getElementById("onboarding-step-provider").classList.remove("hidden");
    document.getElementById("onboarding-step-site").classList.add("hidden");
    document.getElementById("onboarding-step-done").classList.add("hidden");
    document.getElementById("ob-site-name").value = "";
    document.getElementById("ob-site-error").classList.add("hidden");
}

function closeOnboardingGuide() {
    const overlay = document.getElementById("onboarding-overlay");
    if (overlay) overlay.classList.add("hidden");
}

function obShowStep(step) {
    document.getElementById("onboarding-step-provider").classList.add("hidden");
    document.getElementById("onboarding-step-site").classList.add("hidden");
    document.getElementById("onboarding-step-done").classList.add("hidden");
    document.getElementById("onboarding-step-" + step).classList.remove("hidden");
}

// Wire buttons
document.getElementById("btn-start-guide").onclick = openOnboardingGuide;
document.getElementById("btn-onboarding-close").onclick = closeOnboardingGuide;
document.getElementById("btn-ob-skip-provider").onclick = function() { obShowStep("site"); };
document.getElementById("btn-ob-skip-site").onclick = function() {
    closeOnboardingGuide();
    updateOnboardingEntry();
};
document.getElementById("btn-ob-finish").onclick = function() {
    closeOnboardingGuide();
    updateOnboardingEntry();
};

document.getElementById("btn-ob-add-provider").onclick = function() {
    // Reuse the existing provider dialog in "user" mode
    providerEditTarget = "user";
    openProviderDialog(null, userProviders);

    // Listen for dialog close to detect if a provider was added
    const dlg = document.getElementById("dialog-provider");
    const handler = function() {
        dlg.removeEventListener("close", handler);
        // Check if user now has providers
        if (userProviders.length > 0 || aiProviders.length > 0) {
            obShowStep("site");
        }
    };
    dlg.addEventListener("close", handler);
};

document.getElementById("btn-ob-create-site").onclick = async function() {
    const name = document.getElementById("ob-site-name").value.trim();
    const errEl = document.getElementById("ob-site-error");

    if (!name) { errEl.textContent = "Site name is required."; errEl.classList.remove("hidden"); return; }

    try {
        const result = await api("POST", "/sites", { name });
        errEl.classList.add("hidden");
        await loadSites();
        updateOnboardingEntry();
        obShowStep("done");
        // Auto-select the new site so "Start Chatting" opens it
        if (result && result.slug) {
            const site = (allSitesCache || []).find(s => s.slug === result.slug);
            if (site && typeof selectSite === "function") {
                document.getElementById("btn-ob-finish").onclick = function() {
                    closeOnboardingGuide();
                    selectSite(site);
                };
            }
        }
    } catch (e) {
        errEl.textContent = e.message || "Failed to create site.";
        errEl.classList.remove("hidden");
    }
};

// Hook into loadSites to refresh onboarding entry visibility
const _origLoadSites = loadSites;
loadSites = async function() {
    await _origLoadSites.apply(this, arguments);
    updateOnboardingEntry();
};

// Settings cache controls operate on registered server caches, never browser storage.
let cacheRequestBusy = false;
let cacheDisplayItems = [];
document.addEventListener("luan:i18n-applied", () => {
    if (cacheDisplayItems.length) renderCaches(cacheDisplayItems);
});
function setCacheBusy(busy) {
    cacheRequestBusy = busy;
    document.querySelectorAll("#cache-list button, #cache-list input, #btn-cache-refresh, #btn-cache-save, #btn-cache-clear-all")
        .forEach(el => { el.disabled = busy; });
}
function cacheText(key) { return window.LuanI18n ? LuanI18n.t(key) : key; }
function cacheNode(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
}
function cacheBytes(bytes) {
    if (!Number.isFinite(bytes)) return cacheText("Not measurable");
    const units = ["B", "KiB", "MiB", "GiB"];
    let value = bytes, unit = 0;
    while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
    return value.toLocaleString(undefined, {maximumFractionDigits: unit ? 1 : 0}) + " " + units[unit];
}
function cacheMeter(label, used, maximum, display) {
    const group = cacheNode("div", "cache-meter-group");
    const ratio = maximum > 0 ? Math.min(100, Math.max(0, used / maximum * 100)) : 0;
    const header = cacheNode("div", "cache-meter-label");
    header.append(cacheNode("span", "", cacheText(label)), cacheNode("strong", "", display));
    const track = cacheNode("div", "cache-meter");
    track.classList.toggle("is-warm", ratio >= 75 && ratio < 90);
    track.classList.toggle("is-full", ratio >= 90);
    track.setAttribute("role", "progressbar");
    track.setAttribute("aria-label", cacheText(label));
    track.setAttribute("aria-valuemin", "0"); track.setAttribute("aria-valuemax", String(maximum > 0 ? maximum : 1));
    track.setAttribute("aria-valuenow", String(maximum > 0 ? Math.min(maximum, Math.max(0, used)) : 0)); track.setAttribute("aria-valuetext", display);
    const fill = cacheNode("span", "cache-meter-fill");
    fill.style.width = ratio + "%";
    track.appendChild(fill); group.append(header, track);
    return group;
}
function renderCacheOverview(items) {
    const root = document.getElementById("cache-overview");
    root.replaceChildren();
    const total = items.reduce((sum, item) => sum + item.count, 0);
    const measured = items.filter(item => Number.isFinite(item.bytes));
    const bytes = measured.reduce((sum, item) => sum + item.bytes, 0);
    const hits = items.reduce((sum, item) => sum + item.hits, 0);
    const requests = items.reduce((sum, item) => sum + item.hits + item.misses, 0);
    const tiles = [
        ["Managed caches", items.length.toLocaleString(), items.filter(item => item.limit > 0).length + " / " + items.length + " " + cacheText("Enabled")],
        ["Total entries", total.toLocaleString(), "/ " + items.reduce((sum, item) => sum + item.limit, 0).toLocaleString() + " " + cacheText("Combined entry limit")],
        ["Measured payload", cacheBytes(bytes), measured.length + " / " + items.length + " " + cacheText("Measurable caches")],
        ["Overall hit rate", requests ? (hits / requests * 100).toFixed(1) + "%" : "—", requests ? requests.toLocaleString() + " " + cacheText("Lookups") : cacheText("No requests yet")],
    ];
    for (const [label, value, detail] of tiles) {
        const tile = cacheNode("div", "cache-summary");
        tile.append(cacheNode("span", "cache-eyebrow", cacheText(label)), cacheNode("strong", "cache-summary-value", value), cacheNode("span", "cache-summary-detail", detail));
        root.appendChild(tile);
    }
}
let cacheChartMetric = "entries";
const cacheChartColors = ["#2563eb", "#0891b2", "#7c3aed", "#db2777", "#d97706", "#059669", "#4f46e5", "#dc2626", "#64748b", "#0d9488"];
function renderCacheDistribution(items) {
    const root = document.getElementById("cache-distribution");
    root.replaceChildren();
    const bytesMode = cacheChartMetric === "bytes";
    document.getElementById("cache-chart-entries").setAttribute("aria-pressed", String(!bytesMode));
    document.getElementById("cache-chart-bytes").setAttribute("aria-pressed", String(bytesMode));
    const data = items.map((item, index) => ({item, color: cacheChartColors[index % cacheChartColors.length], value: bytesMode ? item.bytes : item.count}));
    const measured = data.filter(entry => Number.isFinite(entry.value));
    const total = measured.reduce((sum, entry) => sum + entry.value, 0);
    const format = value => bytesMode ? cacheBytes(value) : value.toLocaleString();
    const chart = cacheNode("div", "cache-pie");
    chart.setAttribute("role", "img");
    chart.setAttribute("aria-label", cacheText("Cache distribution") + ": " + format(total) + " · " + cacheText(bytesMode ? "Measured payload" : "Entries"));
    const stops = [];
    let start = 0;
    for (const entry of measured) {
        if (entry.value <= 0 || total === 0) continue;
        const end = start + entry.value / total * 100;
        stops.push(`${entry.color} ${start}% ${end}%`); start = end;
    }
    if (stops.length) chart.style.background = "conic-gradient(" + stops.join(", ") + ")";
    const center = cacheNode("div", "cache-pie-center");
    center.append(cacheNode("strong", "", format(total)), cacheNode("span", "", cacheText(total ? (bytesMode ? "Measured payload" : "Total entries") : "No cached data")));
    chart.appendChild(center);
    const legend = cacheNode("ul", "cache-pie-legend");
    for (const entry of [...data].sort((a, b) => (b.value || 0) - (a.value || 0))) {
        const row = cacheNode("li", "");
        const dot = cacheNode("span", "cache-legend-dot"); dot.style.backgroundColor = entry.color; dot.setAttribute("aria-hidden", "true");
        const value = Number.isFinite(entry.value) ? format(entry.value) : cacheText("Not measurable");
        const share = Number.isFinite(entry.value) && total > 0 ? (entry.value / total * 100).toFixed(1) + "%" : "—";
        row.append(dot, cacheNode("span", "cache-legend-name", cacheText(entry.item.label)), cacheNode("strong", "cache-legend-value", value), cacheNode("span", "cache-legend-share", share));
        legend.appendChild(row);
    }
    root.append(chart, legend);
    document.getElementById("cache-chart-note").textContent = cacheText(bytesMode
        ? "Only measurable payloads are included. Unknown sizes are excluded; this is not total process memory."
        : "Share of current entry counts. Entries in different caches can have different sizes.");
}
document.getElementById("cache-chart-entries").onclick = () => { cacheChartMetric = "entries"; renderCacheDistribution(cacheDisplayItems); };
document.getElementById("cache-chart-bytes").onclick = () => { cacheChartMetric = "bytes"; renderCacheDistribution(cacheDisplayItems); };
function renderCaches(items, preserveDraft = true) {
    cacheDisplayItems = items || [];
    const root = document.getElementById("cache-list");
    const drafts = new Map();
    const expanded = new Set([...root.querySelectorAll("details[open]")].map(node => node.dataset.cacheId));
    if (preserveDraft) root.querySelectorAll("input[data-cache-id]").forEach(input => {
        if (input.value !== input.dataset.savedLimit) drafts.set(input.dataset.cacheId, input.value);
    });
    root.replaceChildren();
    renderCacheOverview(cacheDisplayItems);
    renderCacheDistribution(cacheDisplayItems);
    const groups = {webfile: "Static files", skills: "Skills", roles: "Authorization", responses: "Providers", sap: "Providers", http: "HTTP", cron: "Scheduler", cdp: "Browser diagnostics", im: "Messaging"};
    for (const item of cacheDisplayItems) {
        const card = cacheNode("section", "cache-card");
        card.dataset.cacheId = item.id;
        const ratio = item.limit > 0 ? item.count / item.limit * 100 : 0;
        const disabled = item.limit === 0;
        const state = disabled ? "Disabled" : ratio >= 90 ? "Near capacity" : item.count === 0 ? "Empty" : "Active";
        card.classList.toggle("is-disabled", disabled);
        const header = cacheNode("div", "cache-card-header");
        const heading = cacheNode("div", "cache-heading");
        heading.append(cacheNode("span", "cache-eyebrow", cacheText(groups[item.id.split(".")[0]] || "Caches")), cacheNode("h4", "", cacheText(item.label)));
        header.append(heading, cacheNode("span", "cache-state " + (disabled ? "is-muted" : ratio >= 90 ? "is-warning" : ""), cacheText(state)));
        const visual = cacheNode("div", "cache-visual");
        const capacity = cacheNode("div", "cache-capacity");
        const quantity = cacheNode("div", "cache-quantity");
        quantity.append(cacheNode("strong", "", item.count.toLocaleString()), cacheNode("span", "", "/ " + item.limit.toLocaleString() + " " + cacheText("Entries")));
        capacity.append(quantity, cacheMeter("Entry capacity", item.count, item.limit, disabled ? cacheText("Disabled") : ratio.toFixed(1) + "%"));
        const requests = item.hits + item.misses;
        const hitRate = requests ? item.hits / requests * 100 : 0;
        const ring = cacheNode("div", "cache-hit-ring");
        ring.style.setProperty("--cache-hit", hitRate + "%");
        ring.setAttribute("role", "img");
        ring.setAttribute("aria-label", cacheText("Hit rate") + ": " + (requests ? hitRate.toFixed(1) + "%" : cacheText("No requests yet")));
        const center = cacheNode("div", "cache-ring-center");
        center.append(cacheNode("strong", "", requests ? hitRate.toFixed(1) + "%" : "—"), cacheNode("span", "", cacheText(requests ? "Hit rate" : "No requests yet")));
        ring.appendChild(center); visual.append(capacity, ring);
        const memory = cacheNode("div", "cache-memory");
        if (Number.isFinite(item.byte_limit)) {
            memory.appendChild(cacheMeter("Payload budget", item.bytes || 0, item.byte_limit, cacheBytes(item.bytes) + " / " + cacheBytes(item.byte_limit)));
        } else {
            memory.append(cacheNode("span", "", cacheText("Payload bytes")), cacheNode("strong", "", cacheBytes(item.bytes)));
        }
        const details = cacheNode("details", "cache-details");
        details.dataset.cacheId = item.id; details.open = expanded.has(item.id);
        details.appendChild(cacheNode("summary", "", cacheText("Cache details")));
        details.appendChild(cacheNode("p", "hint", cacheText(item.description)));
        const stats = cacheNode("dl", "cache-stat-grid");
        const fields = [["Hits", item.hits.toLocaleString()], ["Misses", item.misses.toLocaleString()], ["Evictions", item.evictions.toLocaleString()], ["Default limit", item.default_limit.toLocaleString()]];
        if (item.ttl_seconds != null) fields.push(["TTL", item.ttl_seconds + " s"]);
        for (const [label, value] of fields) {
            const pair = cacheNode("div", ""); pair.append(cacheNode("dt", "", cacheText(label)), cacheNode("dd", "", value)); stats.appendChild(pair);
        }
        details.append(stats, cacheNode("code", "cache-id", item.id));
        const row = cacheNode("div", "cache-controls");
        const label = cacheNode("label", "", cacheText("Maximum entries"));
        const input = document.createElement("input");
        input.type = "number"; input.min = "0"; input.max = "1000000"; input.step = "1";
        input.dataset.savedLimit = String(item.limit);
        input.value = drafts.has(item.id) ? drafts.get(item.id) : String(item.limit);
        input.dataset.cacheId = item.id;
        const pending = cacheNode("span", "cache-draft", cacheText("Unsaved"));
        const updateDraft = () => { pending.hidden = input.value === input.dataset.savedLimit; };
        input.addEventListener("input", updateDraft); updateDraft();
        label.appendChild(input);
        const clear = cacheNode("button", "", cacheText("Clear cache"));
        clear.type = "button"; clear.onclick = () => clearCaches(item.id);
        row.append(label, pending, clear);
        card.append(header, visual, memory, details, row); root.appendChild(card);
    }
    setCacheBusy(cacheRequestBusy);
}
async function loadCaches() {
    if (currentUserRole !== "root" || cacheRequestBusy) return;
    setCacheBusy(true);
    const status = document.getElementById("cache-status");
    status.textContent = cacheText("Loading…");
    try {
        const result = await api("GET", "/caches");
        renderCaches(result.items);
        status.textContent = cacheText("Cache usage refreshed");
    } catch (error) { status.textContent = cacheText("Failed to load caches"); }
    finally { setCacheBusy(false); }
}
async function saveCacheLimits() {
    if (cacheRequestBusy) return;
    const limits = {};
    for (const input of document.querySelectorAll("#cache-list input[data-cache-id]")) {
        const value = Number(input.value);
        if (input.value.trim() === "" || !Number.isInteger(value) || value < 0 || value > 1000000) {
            document.getElementById("cache-status").textContent = cacheText("Cache limit must be an integer between 0 and 1000000");
            input.focus(); return;
        }
        limits[input.dataset.cacheId] = value;
    }
    setCacheBusy(true);
    try {
        const result = await api("PUT", "/caches", {limits});
        renderCaches(result.items, false);
        document.getElementById("cache-status").textContent = cacheText("Cache limits saved");
    } catch (error) { document.getElementById("cache-status").textContent = cacheText("Failed to save cache limits"); }
    finally { setCacheBusy(false); }
}
async function clearCaches(id) {
    if (cacheRequestBusy || !confirm(cacheText(id === "all" ? "Clear all registered caches? They may refill immediately. User data and active connections are preserved." : "Clear this cache? It will rebuild on demand."))) return;
    setCacheBusy(true);
    try {
        const result = await api("POST", "/caches/clear", {id});
        renderCaches(result.items);
        document.getElementById("cache-status").textContent = cacheText(result.ok ? "Caches cleared" : "Some caches could not be cleared")
            + (result.ok ? "" : ": " + (result.errors || []).map(item => item.id).join(", "));
    } catch (error) { document.getElementById("cache-status").textContent = cacheText("Failed to clear caches"); }
    finally { setCacheBusy(false); }
}
document.getElementById("btn-cache-refresh").onclick = loadCaches;
document.getElementById("btn-cache-save").onclick = saveCacheLimits;
document.getElementById("btn-cache-clear-all").onclick = () => clearCaches("all");
