// chat-list.js — Message-keyed DOM registry for incremental chat UI (no virtual list).
//
// Pipeline (all client-side; server events unchanged):
//   1) messages[] is source of truth (+ optional msg._listKey)
//   2) part keys map to live DOM: register / get / retarget
//   3) hot path: patch/get by key; cold path: full render then re-register
//
// Key model:
//   msg:  id:{serverId} | tool:{tool_call_id} | stream:asst:{n} | tmp:user:{n}
//   part: {msgKey}/reasoning | {msgKey}/prose:{i} | {msgKey}/card:{uiId}
//         tool:{tool_call_id} | ui:loading
//   prose:{i} is 0-based; single-bubble path uses prose:0.
// Stream assistant later gains durable id → retarget(streamKey, idKey) keeps DOM.

(function (global) {
    "use strict";

    /**
     * @param {object} [opts]
     * @param {string} [opts.containerId="chat-messages"]
     * @param {string} [opts.loadingSelector=".chat-loading"]
     */
    function createChatList(opts) {
        opts = opts || {};
        var containerId = opts.containerId || "chat-messages";
        var loadingSelector = opts.loadingSelector || ".chat-loading";

        /** @type {Object.<string, Element>} */
        var domByKey = Object.create(null);
        /** @type {Object.<string, string>} oldKey → newKey */
        var retargetMap = Object.create(null);

        var streamAsstSeq = 0;
        /** @type {string|null} */
        var activeStreamAsstKey = null;

        function container() {
            if (typeof document === "undefined") return null;
            return document.getElementById(containerId);
        }

        function resolveKey(key) {
            if (key == null || key === "") return key;
            var k = String(key);
            var guard = 0;
            while (retargetMap[k] && guard < 12) {
                k = retargetMap[k];
                guard++;
            }
            return k;
        }

        /**
         * Stable message-level key. Prefer server id; tool rows use tool_call_id;
         * stream assistants use _listKey / active stream key.
         */
        function msgKey(msg, index) {
            if (!msg) return "tmp:empty:" + String(index == null ? "" : index);
            if (msg.id != null && msg.id !== "") return "id:" + String(msg.id);
            if (msg.role === "tool" && msg.tool_call_id) {
                return "tool:" + String(msg.tool_call_id);
            }
            if (msg._listKey) return resolveKey(msg._listKey);
            if (msg.role === "assistant" && activeStreamAsstKey) {
                return activeStreamAsstKey;
            }
            if (msg.role === "user") {
                return "tmp:user:" + String(index == null ? "x" : index);
            }
            if (msg.role === "notification") {
                return "tmp:notif:" + String(index == null ? "x" : index);
            }
            return "tmp:" + String(msg.role || "row") + ":" + String(index == null ? "x" : index);
        }

        /**
         * Part key under a message (or standalone tool row).
         * kind: reasoning | prose | card | tc | tool | user | notif | loading
         * prose extra: 0-based index (default 0) → {base}/prose:{i}
         */
        function partKey(base, kind, extra) {
            if (kind === "loading") return "ui:loading";
            if (kind === "tc" || kind === "tool") {
                return "tool:" + String(extra != null ? extra : base || "");
            }
            var b = resolveKey(base || "");
            if (kind === "card") return b + "/card:" + String(extra || "");
            if (kind === "reasoning") return b + "/reasoning";
            if (kind === "prose") {
                var pi = (extra != null && extra !== "") ? extra : 0;
                return b + "/prose:" + String(pi);
            }
            if (kind === "user" || kind === "notif") return b;
            return b + "/" + String(kind || "part") + (extra != null && extra !== "" ? ":" + extra : "");
        }

        /** True if k is o itself or a known part child of o (not a longer sibling prefix). */
        function isMsgKeyOrPart(k, o) {
            if (k === o) return true;
            if (!o || k.indexOf(o + "/") !== 0) return false;
            var rest = k.slice(o.length + 1);
            return rest === "reasoning"
                || rest.indexOf("prose:") === 0
                || rest.indexOf("card:") === 0
                || rest.indexOf("part") === 0;
        }

        function register(key, el) {
            if (!key || !el) return null;
            var k = resolveKey(String(key));
            domByKey[k] = el;
            try {
                el.setAttribute("data-list-key", k);
            } catch (e) { /* ignore */ }
            return el;
        }

        function get(key) {
            if (!key) return null;
            var k = resolveKey(String(key));
            var el = domByKey[k];
            // Connected nodes are authoritative.
            if (el && el.isConnected) return el;
            var c = container();
            if (c && c.querySelector) {
                var found = null;
                try {
                    if (typeof CSS !== "undefined" && CSS.escape) {
                        found = c.querySelector('[data-list-key="' + CSS.escape(k) + '"]');
                    }
                } catch (eQ) {
                    found = null;
                }
                if (!found) {
                    var all = c.querySelectorAll("[data-list-key]");
                    for (var i = 0; i < all.length; i++) {
                        if (all[i].getAttribute("data-list-key") === k) {
                            found = all[i];
                            break;
                        }
                    }
                }
                if (found) {
                    domByKey[k] = found;
                    return found;
                }
            }
            // Pending mount (ensure() before commitDesired): keep map entry.
            // Do NOT delete merely because isConnected is false — that wiped history
            // after P4 full render created nodes then failed to insert them.
            if (el) return el;
            return null;
        }

        function forget(key) {
            if (!key) return;
            var k = resolveKey(String(key));
            delete domByKey[k];
        }

        function getTool(toolCallId) {
            if (toolCallId == null || toolCallId === "") return null;
            return get(partKey(null, "tc", toolCallId));
        }

        function getLoading() {
            return get(partKey(null, "loading"));
        }

        /**
         * Point old message key (and known /parts) at newKey. DOM nodes keep identity.
         * Only rewrites o itself and o/{reasoning|prose:|card:|part…} — not other keys
         * that merely share a string prefix.
         */
        function retarget(oldKey, newKey) {
            if (!oldKey || !newKey) return;
            var o = String(oldKey);
            var n = String(newKey);
            if (o === n) return;
            retargetMap[o] = n;

            var keys = Object.keys(domByKey);
            for (var i = 0; i < keys.length; i++) {
                var k = keys[i];
                if (!isMsgKeyOrPart(k, o)) continue;
                var nk = n + k.slice(o.length);
                var el = domByKey[k];
                delete domByKey[k];
                if (el) {
                    domByKey[nk] = el;
                    try {
                        el.setAttribute("data-list-key", nk);
                    } catch (e2) { /* ignore */ }
                }
            }
            if (activeStreamAsstKey === o) activeStreamAsstKey = n;
        }

        /** Start a new streaming assistant turn; returns msg key. */
        function beginStreamAssistant() {
            streamAsstSeq += 1;
            activeStreamAsstKey = "stream:asst:" + streamAsstSeq;
            return activeStreamAsstKey;
        }

        function currentStreamAssistantKey() {
            return activeStreamAsstKey;
        }

        /**
         * Ensure msg has _listKey for open stream assistant (creates stream key if needed).
         * @returns {string|null}
         */
        function ensureStreamKey(msg) {
            if (!msg) {
                return currentStreamAssistantKey() || beginStreamAssistant();
            }
            if (msg._listKey) return resolveKey(msg._listKey);
            if (msg.id != null && msg.id !== "") {
                msg._listKey = "id:" + String(msg.id);
                return msg._listKey;
            }
            msg._listKey = currentStreamAssistantKey() || beginStreamAssistant();
            return msg._listKey;
        }

        /** Clear active stream pointer (DOM keys remain until retarget/clear). */
        function endStreamAssistant() {
            activeStreamAsstKey = null;
        }

        /**
         * Reset key maps only (DOM stays until rebindFromDom + commitDesired).
         * Used by history_begin so reconnect/compact do not flash empty chat;
         * history_end rebinds keyed nodes and key-diffs orphans.
         */
        function clear() {
            domByKey = Object.create(null);
            retargetMap = Object.create(null);
            activeStreamAsstKey = null;
        }

        /** After full render: rebuild map from data-list-key attributes. */
        function rebindFromDom() {
            var c = container();
            domByKey = Object.create(null);
            if (!c || !c.querySelectorAll) return;
            var nodes = c.querySelectorAll("[data-list-key]");
            for (var i = 0; i < nodes.length; i++) {
                var k = nodes[i].getAttribute("data-list-key");
                if (k) domByKey[k] = nodes[i];
            }
        }

        /**
         * Ensure messages have _listKey for rows without server id.
         * Durable id always wins and retargets any previous temp/stream key (P4).
         */
        function bindMessageKeys(messages) {
            if (!Array.isArray(messages)) return;
            for (var i = 0; i < messages.length; i++) {
                var m = messages[i];
                if (!m) continue;
                if (m.id != null && m.id !== "") {
                    var idk = "id:" + String(m.id);
                    if (m._listKey && m._listKey !== idk) {
                        retarget(m._listKey, idk);
                    }
                    m._listKey = idk;
                } else if (m.role === "tool" && m.tool_call_id) {
                    if (!m._listKey) {
                        m._listKey = "tool:" + String(m.tool_call_id);
                    } else {
                        m._listKey = resolveKey(m._listKey);
                    }
                } else if (!m._listKey) {
                    if (m.role === "assistant" && activeStreamAsstKey) {
                        m._listKey = activeStreamAsstKey;
                    } else {
                        m._listKey = msgKey(m, i);
                    }
                } else {
                    m._listKey = resolveKey(m._listKey);
                }
            }
        }

        /**
         * If durable assistant message finalizes the open stream row, retarget DOM keys.
         * Only retarget when msg already owns a stream/tmp _listKey (Object.assign on the
         * live stream row). Never retarget activeStreamAsstKey for a brand-new durable
         * assistant (e.g. max-iterations warning after tools) — that stole prior prose
         * keys and made appendDurableAssistantBubble think the bubble already existed.
         */
        function retargetAssistantIfNeeded(msg) {
            if (!msg || msg.role !== "assistant" || msg.id == null) return;
            var idk = "id:" + String(msg.id);
            if (msg._listKey && msg._listKey !== idk) {
                retarget(msg._listKey, idk);
            }
            msg._listKey = idk;
            // Stream turn finalized under durable id — drop active stream pointer so a
            // later warning/error assistant does not inherit stream key ownership.
            if (activeStreamAsstKey === idk) {
                activeStreamAsstKey = null;
            }
        }

        /** Insert node before .chat-loading footer (or append). */
        function placeBeforeLoading(el) {
            var c = container();
            if (!c || !el) return;
            var loading = c.querySelector(loadingSelector);
            if (loading && loading.parentNode === c) {
                if (el.parentNode === c && el.nextSibling === loading) return;
                c.insertBefore(el, loading);
            } else if (el.parentNode !== c) {
                c.appendChild(el);
            } else {
                c.appendChild(el);
            }
        }

        /**
         * Ensure nodes appear in order before loading footer.
         * @param {Element[]} els
         */
        function orderBeforeLoading(els) {
            var c = container();
            if (!c || !els || !els.length) return;
            var loading = c.querySelector(loadingSelector);
            var i;
            for (i = 0; i < els.length; i++) {
                var el = els[i];
                if (!el) continue;
                if (i === 0) {
                    if (loading) c.insertBefore(el, loading);
                    else c.appendChild(el);
                } else {
                    var prev = els[i - 1];
                    if (prev && prev.parentNode === c) {
                        if (prev.nextSibling !== el) {
                            c.insertBefore(el, prev.nextSibling);
                        }
                    } else if (loading) {
                        c.insertBefore(el, loading);
                    } else {
                        c.appendChild(el);
                    }
                }
            }
        }

        /**
         * Show/hide loading footer. When creating, caller provides factory or HTML text builder.
         * @param {boolean} on
         * @param {function(): Element|null} [createEl] factory if missing
         */
        function setLoading(on, createEl) {
            var existing = getLoading();
            var c = container();
            if (!on) {
                // Only remove the registered loading node. Do not querySelector(.chat-loading):
                // retry/provider_failover footers may share that class without data-list-key.
                if (existing && existing.parentNode) existing.parentNode.removeChild(existing);
                forget(partKey(null, "loading"));
                return null;
            }
            if (existing && existing.isConnected) return existing;
            var el = null;
            if (typeof createEl === "function") el = createEl();
            if (!el) return null;
            if (c) c.appendChild(el);
            return register(partKey(null, "loading"), el);
        }

        /**
         * Register stream prose/card segments for active stream assistant.
         * segs: [{type:'html'|'card', html, id?}]
         * nodes: parallel Element[] (same length)
         * Multi-prose uses prose:0, prose:1, … (not a single /prose key).
         */
        function registerStreamSegs(msgKeyOrMsg, segs, nodes) {
            var mk = typeof msgKeyOrMsg === "string"
                ? resolveKey(msgKeyOrMsg)
                : ensureStreamKey(msgKeyOrMsg);
            if (!segs || !nodes) return mk;
            var proseN = 0;
            for (var i = 0; i < segs.length && i < nodes.length; i++) {
                var seg = segs[i];
                var node = nodes[i];
                if (!seg || !node) continue;
                if (seg.type === "card") {
                    register(partKey(mk, "card", seg.id || "x"), node);
                } else {
                    register(partKey(mk, "prose", proseN), node);
                    proseN += 1;
                }
            }
            return mk;
        }

        /**
         * Get existing keyed node or create+register. Does not insert into container;
         * call commitDesired to order/prune.
         * @returns {{el: Element|null, isNew: boolean}}
         */
        function ensure(key, createFn) {
            if (!key) return { el: null, isNew: false };
            var el = get(key);
            if (el) return { el: el, isNew: false };
            el = typeof createFn === "function" ? createFn() : null;
            if (!el) return { el: null, isNew: false };
            register(key, el);
            return { el: el, isNew: true };
        }

        /**
         * Key-diff commit for full render (P4): keep desired keyed nodes, drop others,
         * order non-loading rows before loading footer.
         * @param {string[]} orderedKeys
         * @param {{onRemove?: function(Element, string|null), pruneUnkeyed?: boolean}} [opts]
         */
        function commitDesired(orderedKeys, opts) {
            opts = opts || {};
            var want = Object.create(null);
            var list = orderedKeys || [];
            var i;
            for (i = 0; i < list.length; i++) {
                if (!list[i]) continue;
                var rk = String(list[i]);
                // Follow retargetMap so callers can keep passing the original key
                // (e.g. "tool:<tc_id>") after upsertChatMessage retargeted the
                // DOM to a new key (e.g. "id:<tool_msg_id>"). Without resolveKey
                // here, commitDesired drops the retargeted node from domByKey and
                // removeChild-s it from the container — the client-tool cell
                // vanish bug: pending_tool pushes a no-id tool row keyed
                // "tool:<tc>"; the durable role=tool message then retargets that
                // key to "id:<msg_id>", but renderChat still emits
                // "tool:<tc>" via partKey(null,"tc",id).
                want[resolveKey(rk)] = true;
            }

            var c = container();
            var keys = Object.keys(domByKey);
            for (i = 0; i < keys.length; i++) {
                var k = keys[i];
                if (want[k]) continue;
                var drop = domByKey[k];
                delete domByKey[k];
                if (!drop) continue;
                if (typeof opts.onRemove === "function") {
                    try { opts.onRemove(drop, k); } catch (eRm) { /* ignore */ }
                }
                // Only detach from chat container. onRemove may park the node elsewhere
                // (e.g. live webview host) — never remove from that host.
                if (c && drop.parentNode === c) {
                    try { c.removeChild(drop); } catch (eRm2) { /* ignore */ }
                } else if (!c && drop.parentNode
                    && !(drop.parentNode.id === "chat-ui-card-park"
                        || (drop.parentNode.classList
                            && drop.parentNode.classList.contains("chat-ui-card-park")))) {
                    try { drop.parentNode.removeChild(drop); } catch (eRm2b) { /* ignore */ }
                }
            }

            // Only prune unkeyed children (stream/legacy markers). Keyed nodes are
            // owned by the map + desired list path above — do not remove keyed DOM
            // here so incremental stream/tool paint stays intact.
            if (c && opts.pruneUnkeyed !== false) {
                var kids = [];
                for (i = 0; i < c.children.length; i++) kids.push(c.children[i]);
                for (i = 0; i < kids.length; i++) {
                    var kid = kids[i];
                    if (!kid || !kid.getAttribute) continue;
                    if (kid.getAttribute("data-list-key")) continue;
                    if (typeof opts.onRemove === "function") {
                        try { opts.onRemove(kid, null); } catch (eRm3) { /* ignore */ }
                    }
                    if (kid.parentNode === c) {
                        try { c.removeChild(kid); } catch (eRm4) { /* ignore */ }
                    }
                }
            }

            var loadingKey = partKey(null, "loading");
            var els = [];
            for (i = 0; i < list.length; i++) {
                var dk = list[i] ? String(list[i]) : "";
                if (!dk || dk === loadingKey) continue;
                var node = get(dk);
                if (node) els.push(node);
            }
            orderBeforeLoading(els);

            var loadEl = want[loadingKey] ? get(loadingKey) : null;
            if (loadEl && c) {
                try { c.appendChild(loadEl); } catch (eLd) { /* ignore */ }
            }
        }

        // Stream cleanup may touch only parts owned by this assistant message.
        function ownsMessageNode(base, el) {
            if (!base || !el || !el.getAttribute) return false;
            var key = el.getAttribute("data-list-key");
            return !!key && isMsgKeyOrPart(resolveKey(key), resolveKey(base));
        }

        return {
            ownsMessageNode: ownsMessageNode,
            containerId: containerId,
            msgKey: msgKey,
            partKey: partKey,
            register: register,
            get: get,
            getTool: getTool,
            getLoading: getLoading,
            forget: forget,
            ensure: ensure,
            commitDesired: commitDesired,
            retarget: retarget,
            resolveKey: resolveKey,
            beginStreamAssistant: beginStreamAssistant,
            currentStreamAssistantKey: currentStreamAssistantKey,
            ensureStreamKey: ensureStreamKey,
            endStreamAssistant: endStreamAssistant,
            clear: clear,
            rebindFromDom: rebindFromDom,
            bindMessageKeys: bindMessageKeys,
            retargetAssistantIfNeeded: retargetAssistantIfNeeded,
            placeBeforeLoading: placeBeforeLoading,
            orderBeforeLoading: orderBeforeLoading,
            setLoading: setLoading,
            registerStreamSegs: registerStreamSegs,
        };
    }

    global.createChatList = createChatList;
})(typeof window !== "undefined" ? window : globalThis);
