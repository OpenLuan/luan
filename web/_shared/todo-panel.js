/**
 * Site-agent session todo overlay (read-only).
 * Mount inside #chat-panel; drive via setItems() from SSE todo_update.
 * Done items drop after doneKeepMs from when the client first sees them as done
 * (not absolute server completed_at — avoids server/browser clock skew).
 */
(function (global) {
    "use strict";

    const DEFAULT_DONE_KEEP_MS = 10000;

    function esc(s) {
        return String(s == null ? "" : s)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;");
    }

    function createTodoPanel(opts) {
        opts = opts || {};
        const host = typeof opts.host === "string"
            ? document.querySelector(opts.host)
            : opts.host;
        if (!host) return null;

        let root = host.querySelector(".chat-todo-overlay");
        if (!root) {
            root = document.createElement("div");
            root.className = "chat-todo-overlay";
            root.setAttribute("aria-live", "polite");
            root.innerHTML = '<div class="chat-todo-title">Todo</div><div class="chat-todo-list"></div>';
            const style = window.getComputedStyle(host);
            if (style.position === "static") host.style.position = "relative";
            host.appendChild(root);
        }

        let listEl = root.querySelector(".chat-todo-list");
        if (!listEl) {
            listEl = document.createElement("div");
            listEl.className = "chat-todo-list";
            root.appendChild(listEl);
        }

        const titleEl = root.querySelector(".chat-todo-title");
        const panelPosition = typeof global.createFloatingPanelPosition === "function"
            ? global.createFloatingPanelPosition(root, host, "todo", titleEl) : null;
        let items = [];
        let purgeTimer = null;
        const doneKeepMs = opts.doneKeepMs != null ? opts.doneKeepMs : DEFAULT_DONE_KEEP_MS;

        function isDoneVisible(it, nowMs) {
            if (!it || it.status !== "done") return true;
            const exp = Number(it._expireAt) || 0;
            return exp > nowMs;
        }

        function visibleItems() {
            const now = Date.now();
            return items.filter((it) => isDoneVisible(it, now));
        }

        function schedulePurge() {
            if (purgeTimer) {
                clearTimeout(purgeTimer);
                purgeTimer = null;
            }
            const now = Date.now();
            let soonest = null;
            for (const it of items) {
                if (!it || it.status !== "done") continue;
                const exp = Number(it._expireAt) || 0;
                if (!exp) continue;
                const left = exp - now;
                if (left <= 0) {
                    soonest = 0;
                    break;
                }
                if (soonest == null || left < soonest) soonest = left;
            }
            if (soonest != null) {
                purgeTimer = setTimeout(() => {
                    const t = Date.now();
                    items = items.filter((it) => isDoneVisible(it, t));
                    render();
                    schedulePurge();
                }, Math.max(0, Math.ceil(soonest)));
            }
        }

        function statusLabel(st) {
            if (st === "in_progress") return "Doing";
            if (st === "done") return "Done";
            return "Queued";
        }

        function render() {
            const vis = visibleItems();
            if (!vis.length) {
                root.classList.remove("has-items");
                listEl.innerHTML = "";
                return;
            }
            root.classList.add("has-items");
            listEl.innerHTML = vis.map((it) => {
                const st = it.status || "pending";
                const details = it.details
                    ? `<div class="chat-todo-details">${esc(it.details)}</div>`
                    : "";
                return `<div class="chat-todo-item status-${esc(st)}" data-id="${esc(it.id || "")}">`
                    + `<div class="chat-todo-row">`
                    + `<span class="chat-todo-badge">${esc(statusLabel(st))}</span>`
                    + `<span class="chat-todo-item-title">${esc(it.title || "")}</span>`
                    + `</div>${details}</div>`;
            }).join("");
            if (panelPosition) panelPosition.apply();
        }

        function setItems(next) {
            if (!Array.isArray(next)) next = [];
            const prevById = {};
            for (const it of items) {
                if (it && it.id) prevById[it.id] = it;
            }
            const now = Date.now();
            const mapped = [];
            for (let i = 0; i < next.length; i++) {
                const it = next[i];
                const id = it && it.id;
                const status = (it && it.status) || "pending";
                const prev = id ? prevById[id] : null;
                let expireAt = null;
                if (status === "done") {
                    if (prev && prev.status === "done" && prev._expireAt) {
                        expireAt = prev._expireAt;
                    } else {
                        expireAt = now + doneKeepMs;
                    }
                    // Skip already-expired done rows (e.g. reconnect after linger).
                    if (expireAt <= now) continue;
                }
                mapped.push({
                    id: id,
                    title: (it && it.title) || "",
                    details: (it && it.details) || "",
                    status: status,
                    completed_at: it && it.completed_at,
                    sort_order: it && it.sort_order,
                    _expireAt: expireAt,
                });
            }
            items = mapped;
            render();
            schedulePurge();
        }

        function clear() {
            setItems([]);
        }

        function destroy() {
            if (purgeTimer) clearTimeout(purgeTimer);
            if (panelPosition) panelPosition.destroy();
            if (root && root.parentNode) root.parentNode.removeChild(root);
        }

        return {
            setItems: setItems,
            clear: clear,
            destroy: destroy,
            render: render,
            getItems: function () { return items.slice(); },
        };
    }

    global.createTodoPanel = createTodoPanel;
})(typeof window !== "undefined" ? window : globalThis);
