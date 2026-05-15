// connection.js — Shared WS/SSE chat transport for /_admin and /_agent.
// Supports thread_id query, wsOnly (proxy tunnels), preferSse, onStreamEnd flush.
function createConnection(opts) {
    let ws = null;
    let abortController = null;
    let reconnectTimer = null;
    let stopped = false;
    let transport = null; // "ws" | "sse"

    function withThreadQuery(url) {
        if (!opts.threadId) return url;
        const sep = url.indexOf("?") >= 0 ? "&" : "?";
        return url + sep + "thread_id=" + encodeURIComponent(opts.threadId);
    }

    function wsUrl() {
        const proto = location.protocol === "https:" ? "wss:" : "ws:";
        return proto + "//" + location.host + withThreadQuery(opts.url);
    }

    function parseSSE(buffer, onEvent) {
        let boundary;
        while ((boundary = buffer.indexOf("\n\n")) !== -1) {
            const line = buffer.slice(0, boundary).trim();
            buffer = buffer.slice(boundary + 2);
            if (!line.startsWith("data: ")) continue;
            let event;
            try { event = JSON.parse(line.slice(6)); } catch { continue; }
            onEvent(event);
        }
        return buffer;
    }

    function connectWS() {
        if (stopped) return;
        try {
            ws = new WebSocket(wsUrl());
        } catch {
            // Proxy chat tunnels are WS-only (hands online is a precondition).
            if (opts.wsOnly) {
                if (!stopped) scheduleReconnect();
            } else {
                fallbackSSE();
            }
            return;
        }

        ws.onopen = function() {
            transport = "ws";
            if (opts.onOpen) opts.onOpen("ws");
        };
        ws.onmessage = function(e) {
            parseSSE(e.data + "\n\n", opts.onEvent);
        };
        ws.onerror = function() {
            // wsOnly: let onclose reconnect (avoid double schedule with onclose).
            // Local: fall back to SSE once; onclose will also run after failed upgrade.
            if (!opts.wsOnly) {
                ws = null;
                transport = null;
                fallbackSSE();
            }
        };
        ws.onclose = function() {
            ws = null;
            transport = null;
            // Flush partial history_begin.. if the tunnel dropped mid-replay.
            if (opts.onStreamEnd && !stopped) {
                try { opts.onStreamEnd(); } catch (_) {}
            }
            if (!stopped) scheduleReconnect();
        };
    }

    function fallbackSSE() {
        if (stopped) return;
        if (abortController) { abortController.abort(); abortController = null; }
        abortController = new AbortController();
        const controller = abortController;
        transport = "sse";

        const connectBody = { connect: true };
        if (opts.threadId) connectBody.thread_id = opts.threadId;
        fetch(opts.url, {
            method: "POST",
            credentials: "same-origin",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify(connectBody),
            signal: controller.signal,
        }).then(async response => {
            if (!response.ok) { scheduleReconnect(); return; }
            if (opts.onOpen) opts.onOpen("sse");
            const reader = response.body.getReader();
            const decoder = new TextDecoder();
            let buffer = "";

            while (true) {
                const {done, value} = await reader.read();
                if (done) break;
                buffer += decoder.decode(value, {stream: true});
                buffer = parseSSE(buffer, opts.onEvent);
            }
            // Flush decoder + trailing SSE event. Proxy/chunked streams may end
            // without a final "\n\n"; WS path already forces "\n\n" per message.
            buffer += decoder.decode();
            if (buffer.trim()) {
                parseSSE(buffer.endsWith("\n\n") ? buffer : (buffer + "\n\n"), opts.onEvent);
            }
            // Stream closed (proxy timeout, hands drop, network). Let UI flush
            // partial history_begin.. batches that never saw history_end.
            if (opts.onStreamEnd && !controller.signal.aborted) {
                try { opts.onStreamEnd(); } catch (_) {}
            }
            if (!stopped && !controller.signal.aborted) scheduleReconnect();
        }).catch(e => {
            if (e.name === "AbortError") return;
            if (opts.onStreamEnd) {
                try { opts.onStreamEnd(); } catch (_) {}
            }
            if (!stopped) scheduleReconnect();
        });
    }

    function scheduleReconnect() {
        if (stopped) return;
        if (reconnectTimer) return;
        const delay = opts.reconnectDelay || 2000;
        reconnectTimer = setTimeout(() => {
            reconnectTimer = null;
            connect();
        }, delay);
    }

    function cleanup() {
        if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
        if (ws) { try { ws.close(); } catch {} ws = null; }
        if (abortController) { abortController.abort(); abortController = null; }
        transport = null;
    }

    function connect() {
        if (stopped) return;
        cleanup();
        // preferSse: force SSE (legacy). wsOnly: never fall back to SSE (proxy chat tunnel).
        if (opts.preferSse && !opts.wsOnly) {
            fallbackSSE();
        } else {
            connectWS();
        }
    }

    function disconnect() {
        stopped = true;
        cleanup();
    }

    function start() {
        stopped = false;
        connect();
    }

    /**
     * Send a client→server JSON object.
     * Prefer live WebSocket; if SSE-only, POST opts.httpFallbackUrl or opts.url with body.
     * Returns true if a send was attempted.
     */
    function send(obj) {
        if (stopped || obj == null) return false;
        let payload;
        try { payload = typeof obj === "string" ? obj : JSON.stringify(obj); } catch (e) { return false; }
        if (ws && ws.readyState === 1) {
            try { ws.send(payload); return true; } catch (e) { /* fall through */ }
        }
        const url = opts.httpFallbackUrl || opts.url;
        if (!url) return false;
        try {
            fetch(url, {
                method: "POST",
                credentials: "same-origin",
                headers: {"Content-Type": "application/json"},
                body: payload,
            }).catch(function () {});
            return true;
        } catch (e) {
            return false;
        }
    }

    // Private stream subscriptions must never fall back to an HTTP chat POST.
    function sendWebSocket(obj) {
        if (stopped || transport !== "ws" || !ws || ws.readyState !== 1 || obj == null) return false;
        try {
            ws.send(typeof obj === "string" ? obj : JSON.stringify(obj));
            return true;
        } catch (_) {
            return false;
        }
    }

    function getTransport() { return transport; }

    return { start, disconnect, send, sendWebSocket, getTransport };
}
