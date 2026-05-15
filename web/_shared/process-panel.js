/* Shared active background-process panel. */
(function (global) {
    "use strict";

    function tr(text) {
        return global.LuanI18n && typeof global.LuanI18n.t === "function"
            ? global.LuanI18n.t(text) : text;
    }

    function esc(value) {
        return String(value == null ? "" : value)
            .replace(/&/g, "&amp;").replace(/</g, "&lt;")
            .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
    }

    function formatDuration(startedAt) {
        let stamp = Number(startedAt);
        if (!Number.isFinite(stamp) || stamp <= 0) return "—";
        if (stamp < 100000000000) stamp *= 1000;
        const seconds = Math.max(0, Math.floor((Date.now() - stamp) / 1000));
        const hours = Math.floor(seconds / 3600);
        const minutes = Math.floor((seconds % 3600) / 60);
        const rest = seconds % 60;
        if (hours) return hours + "h " + minutes + "m";
        if (minutes) return minutes + "m " + rest + "s";
        return rest + "s";
    }

    function createProcessPanel(opts) {
        opts = opts || {};
        const host = typeof opts.host === "string" ? document.querySelector(opts.host) : opts.host;
        if (!host) return null;
        const root = document.createElement("section");
        root.className = "chat-process-overlay";
        root.setAttribute("aria-live", "polite");
        root.hidden = true;
        root.innerHTML = '<div class="chat-process-title"></div><div class="chat-process-list"></div>';
        host.appendChild(root);
        const title = root.querySelector(".chat-process-title");
        const list = root.querySelector(".chat-process-list");
        const panelPosition = typeof global.createFloatingPanelPosition === "function"
            ? global.createFloatingPanelPosition(root, host, "background-processes", title) : null;
        let slug = "";
        let processes = [];
        let requestGeneration = 0;
        let timer = null;
        let transport = null;
        let selected = null;
        let returnFocus = null;
        let subscriptionId = "";
        let stdoutDecoder = null;
        let stderrDecoder = null;
        let stdoutOffset = 0;
        let stderrOffset = 0;
        let fullLogComplete = false;
        let fullLogFailed = false;
        const pending = new Set();
        const pendingRequests = new Map();
        let pendingToolCallId = "";

        const drawer = document.createElement("dialog");
        drawer.className = "chat-process-log-drawer";
        drawer.setAttribute("aria-labelledby", "chat-process-log-title");
        drawer.innerHTML = '<div class="chat-process-log-card">'
            + '<header class="chat-process-log-header"><div><strong id="chat-process-log-title"></strong>'
            + '<div class="chat-process-log-state"></div></div>'
            + '<button type="button" class="chat-process-log-close" aria-label="' + esc(tr("Close")) + '">×</button></header>'
            + '<div class="chat-process-log-command"><div class="chat-process-log-command-label"></div><code class="chat-process-log-command-value"></code></div>'
            + '<div class="chat-process-log-cwd"><div class="chat-process-log-cwd-label"></div><code class="chat-process-log-cwd-value"></code></div>'
            + '<div class="chat-process-log-notice" role="status"></div>'
            + '<div class="chat-process-log-toolbar">'
            + '<label class="chat-process-log-follow"><input type="checkbox" checked> <span></span></label>'
            + '<a class="chat-process-log-download" target="_blank" rel="noopener" download><span aria-hidden="true">⇩</span><span class="chat-process-log-download-label"></span></a>'
            + '</div>'
            + '<div class="chat-process-log-streams">'
            + '<section class="chat-process-log-stdout-section"><div class="chat-process-log-stream-head"><strong>stdout</strong><button type="button" data-copy="stdout"></button></div><pre class="chat-process-log-stdout"></pre></section>'
            + '<section class="chat-process-log-stderr-section" hidden><div class="chat-process-log-stream-head"><strong>stderr</strong><button type="button" data-copy="stderr"></button></div><pre class="chat-process-log-stderr"></pre></section>'
            + '</div><footer><button type="button" class="chat-process-log-copy-all"></button></footer></div>';
        document.body.appendChild(drawer);
        const logTitle = drawer.querySelector("#chat-process-log-title");
        const logState = drawer.querySelector(".chat-process-log-state");
        const logCommandLabel = drawer.querySelector(".chat-process-log-command-label");
        const logCommandValue = drawer.querySelector(".chat-process-log-command-value");
        const logCwdLabel = drawer.querySelector(".chat-process-log-cwd-label");
        const logCwdValue = drawer.querySelector(".chat-process-log-cwd-value");
        const logNotice = drawer.querySelector(".chat-process-log-notice");
        const downloadLink = drawer.querySelector(".chat-process-log-download");
        const downloadLabel = drawer.querySelector(".chat-process-log-download-label");
        const followInput = drawer.querySelector(".chat-process-log-follow input");
        const followLabel = drawer.querySelector(".chat-process-log-follow span");
        const stdoutNode = drawer.querySelector(".chat-process-log-stdout");
        const stderrNode = drawer.querySelector(".chat-process-log-stderr");
        const stderrSection = drawer.querySelector(".chat-process-log-stderr-section");

        function newSubscriptionId() {
            if (global.crypto && typeof global.crypto.randomUUID === "function") return global.crypto.randomUUID();
            return Date.now().toString(36) + "-" + Math.random().toString(36).slice(2);
        }

        function send(message) {
            if (transport !== "ws" || typeof opts.sendProcess !== "function") return false;
            return opts.sendProcess(message) === true;
        }

        function nextRequestId() {
            return newSubscriptionId();
        }

        function rejectPendingRequests(message, killUnknown) {
            pendingRequests.forEach((entry, requestId) => {
                global.clearTimeout(entry.timer);
                pendingRequests.delete(requestId);
                if (entry.action === "kill" && killUnknown) {
                    entry.reject(new Error("kill_result_unknown"));
                } else {
                    entry.reject(new Error(message || "connection_closed"));
                }
            });
        }

        function requestProcess(action, id, generation) {
            if (transport !== "ws") return Promise.reject(new Error("websocket_unavailable"));
            const requestId = nextRequestId();
            return new Promise((resolve, reject) => {
                const timer = global.setTimeout(() => {
                    pendingRequests.delete(requestId);
                    reject(new Error(action === "kill" ? "kill_result_unknown" : "request_timeout"));
                }, Number(opts.requestTimeout) > 0 ? Number(opts.requestTimeout) : 15000);
                pendingRequests.set(requestId, { action: action, id: id, generation: generation, resolve: resolve, reject: reject, timer: timer });
                const message = action === "list"
                    ? { type: "process_list", request_id: requestId }
                    : { type: "process_kill", request_id: requestId, id: id };
                if (!send(message)) {
                    global.clearTimeout(timer);
                    pendingRequests.delete(requestId);
                    reject(new Error("websocket_unavailable"));
                }
            });
        }

        function onProcessResult(event) {
            if (!event || event.type !== "process_result" || !event.request_id) return false;
            const requestId = String(event.request_id);
            if (event.slug !== slug) return false;
            const entry = pendingRequests.get(requestId);
            if (!entry || event.action !== entry.action) return false;
            pendingRequests.delete(requestId);
            global.clearTimeout(entry.timer);
            if (event.ok === true) {
                if (entry.action === "list") {
                    if (entry.generation === requestGeneration) {
                        processes = Array.isArray(event.processes)
                            ? event.processes.filter(item => item && item.status === "running") : [];
                        render();
                    }
                } else if (String(event.id) !== String(entry.id)) {
                    entry.reject(new Error("invalid_response"));
                    return true;
                }
                entry.resolve(event);
            } else {
                entry.reject(new Error(event.error || "request_failed"));
            }
            return true;
        }

        function unsubscribe() {
            if (subscriptionId) send({ type: "process_log_unsubscribe", subscription_id: subscriptionId });
            subscriptionId = "";
        }

        const outputState = new WeakMap();

        function resetOutput(node) {
            node.textContent = "";
            const line = document.createTextNode("");
            node.appendChild(line);
            outputState.set(node, { chunks: [], cells: [], cursor: 0, line });
        }

        function appendOutput(node, text) {
            if (!text) return;
            let state = outputState.get(node);
            if (!state) { resetOutput(node); state = outputState.get(node); }
            state.chunks.push(text);
            // Minimal terminal line semantics; keep raw chunks for Copy.
            for (const part of text.split(/([\r\n\b])/)) {
                if (part === "\r") state.cursor = 0;
                else if (part === "\b") state.cursor = Math.max(0, state.cursor - 1);
                else if (part === "\n") {
                    state.line.data = state.cells.join("") + "\n";
                    state.cells = [];
                    state.cursor = 0;
                    state.line = document.createTextNode("");
                    node.appendChild(state.line);
                } else {
                    for (const character of part) state.cells[state.cursor++] = character;
                }
            }
            state.line.data = state.cells.join("");
        }

        function flushDecoders() {
            if (stdoutDecoder) appendOutput(stdoutNode, stdoutDecoder.decode());
            if (stderrDecoder) appendOutput(stderrNode, stderrDecoder.decode());
            stdoutDecoder = null;
            stderrDecoder = null;
        }

        function scrollLogs() {
            if (!followInput.checked) return;
            drawer.querySelectorAll(".chat-process-log-streams pre").forEach(node => { node.scrollTop = node.scrollHeight; });
        }

        function setNotice(message, isError) {
            logNotice.textContent = message || "";
            logNotice.classList.toggle("is-error", !!isError);
            logNotice.hidden = !message;
        }

        function renderSelectedState() {
            if (!selected) return;
            const item = selected.process || {};
            const labels = [];
            if (item.status) labels.push(tr(String(item.status)));
            if (item.exit_code != null) labels.push(tr("Exit code") + ": " + item.exit_code);
            if (item.timed_out) labels.push(tr("Timed out"));
            if (item.killed) labels.push(tr("Killed"));
            logState.textContent = labels.join(" · ");
            logCommandValue.textContent = item.command == null ? "—" : String(item.command);
            logCwdValue.textContent = item.cwd == null ? "—" : String(item.cwd);
            if (fullLogFailed) return;
            if (fullLogComplete) setNotice(tr("Full process log loaded."), false);
        }

        function renderDrawerLabels() {
            logTitle.textContent = tr("Process log") + " #" + String(selected && selected.id != null ? selected.id : "");
            logCommandLabel.textContent = tr("Command");
            logCwdLabel.textContent = tr("Working directory");
            followLabel.textContent = tr("Follow output");
            downloadLabel.textContent = tr("Download complete log");
            downloadLink.setAttribute("aria-label", tr("Download complete log"));
            drawer.querySelector('[data-copy="stdout"]').textContent = tr("Copy stdout");
            drawer.querySelector('[data-copy="stderr"]').textContent = tr("Copy stderr");
            drawer.querySelector(".chat-process-log-copy-all").textContent = tr("Copy all logs");
        }

        function closeDrawer() {
            unsubscribe();
            flushDecoders();
            if (drawer.open) drawer.close();
            selected = null;
            fullLogFailed = false;
            setNotice("", false);
            if (returnFocus && returnFocus.isConnected) returnFocus.focus();
            returnFocus = null;
        }

        function openProcess(item) {
            if (!item || item.id == null) return;
            if (!drawer.open) returnFocus = document.activeElement;
            unsubscribe();
            flushDecoders();
            selected = { id: Number(item.id), process: item };
            resetOutput(stdoutNode);
            resetOutput(stderrNode);
            stderrSection.hidden = true;
            fullLogComplete = false;
            fullLogFailed = false;
            stdoutOffset = 0;
            stderrOffset = 0;
            stdoutDecoder = new TextDecoder("utf-8");
            stderrDecoder = new TextDecoder("utf-8");
            downloadLink.href = "/_api/sites/" + encodeURIComponent(slug) + "/process/" + encodeURIComponent(String(selected.id)) + "/log/download";
            renderDrawerLabels();
            renderSelectedState();
            if (!drawer.open) drawer.showModal();
            drawer.querySelector(".chat-process-log-close").focus();
            if (transport !== "ws") {
                setNotice(tr("Full process logs require a WebSocket connection. Waiting for WebSocket…"), false);
                return;
            }
            subscriptionId = newSubscriptionId();
            setNotice(tr("Loading recent process log…"), false);
            if (!send({ type: "process_log_subscribe", id: selected.id, subscription_id: subscriptionId, tail: 300 })) {
                subscriptionId = "";
                fullLogFailed = true;
                setNotice(tr("Unable to load full process log."), true);
            }
        }

        function decodeBase64(value) {
            const binary = global.atob(String(value || ""));
            const bytes = new Uint8Array(binary.length);
            for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
            return bytes;
        }

        function onLogEvent(event) {
            if (!event || !selected || !subscriptionId) return;
            if (String(event.subscription_id || "") !== String(subscriptionId)) return;
            if (event.type === "process_log" && (String(event.slug) !== String(slug) || String(event.id) !== String(selected.id))) return;
            if (event.type === "process_log_error") {
                unsubscribe();
                fullLogFailed = true;
                const errorText = event.error === "forbidden" ? tr("You are not allowed to view this process log.")
                    : event.error === "full_log_unavailable" ? tr("Full process log is unavailable; complete history cannot be shown.")
                        : tr("Background process not found.");
                setNotice(errorText, true);
                return;
            }
            if (event.type !== "process_log") return;
            try {
                if (event.full !== true) {
                    unsubscribe();
                    fullLogFailed = true;
                    setNotice(tr("Server did not confirm full-log delivery; complete history cannot be shown."), true);
                    return;
                }
                if (event.reset) {
                    resetOutput(stdoutNode);
                    resetOutput(stderrNode);
                    stderrSection.hidden = true;
                    fullLogComplete = false;
                    stdoutOffset = event.tail === true ? Number(event.stdout_offset) || 0 : 0;
                    stderrOffset = event.tail === true ? Number(event.stderr_offset) || 0 : 0;
                    stdoutDecoder = new TextDecoder("utf-8");
                    stderrDecoder = new TextDecoder("utf-8");
                    const tailNotice = event.tail_limited
                        ? tr("The output has very long lines, so the initial view is limited to the latest 8 MB. Download the complete log for all output.")
                        : tr("Showing the latest 300 lines. Download complete log for all output.");
                    setNotice(event.tail === true ? tailNotice : tr("Loading full process log…"), false);
                }
                const outOffset = Number(event.stdout_offset);
                const errOffset = Number(event.stderr_offset);
                if (outOffset !== stdoutOffset || errOffset !== stderrOffset) {
                    openProcess(selected.process);
                    return;
                }
                const outBytes = decodeBase64(event.stdout_b64);
                const errBytes = decodeBase64(event.stderr_b64);
                appendOutput(stdoutNode, stdoutDecoder.decode(outBytes, { stream: true }));
                appendOutput(stderrNode, stderrDecoder.decode(errBytes, { stream: true }));
                stdoutOffset += outBytes.byteLength;
                stderrOffset += errBytes.byteLength;
                if (errBytes.byteLength > 0) stderrSection.hidden = false;
                if (event.process && typeof event.process === "object") selected.process = event.process;
                if (event.complete === true) {
                    flushDecoders();
                    fullLogComplete = true;
                    unsubscribe();
                }
                renderSelectedState();
                scrollLogs();
            } catch (_) {
                unsubscribe();
                fullLogFailed = true;
                setNotice(tr("Unable to decode process log output; complete history cannot be shown."), true);
            }
        }


        function render() {
            title.textContent = tr("Background processes");
            const running = processes.filter(item => item && item.status === "running" && item.id != null);
            root.hidden = running.length === 0;
            list.innerHTML = running.map(item => {
                const id = String(item.id);
                const threadId = item.owner && item.owner.thread_id ? String(item.owner.thread_id) : "—";
                const busy = pending.has(id);
                const command = String(item.command || "").replace(/\s+/g, " ").trim();
                const cwd = String(item.cwd || "").trim();
                return '<article class="chat-process-item" tabindex="0" role="button" aria-label="' + esc(tr("View process log") + " #" + id) + '" data-open-process-id="' + esc(id) + '">'
                    + '<div class="chat-process-meta">'
                    + (command ? '<code class="chat-process-command" title="' + esc(command) + '">' + esc(command) + '</code>' : '')
                    + (cwd ? '<code class="chat-process-cwd" title="' + esc(tr("Working directory") + ': ' + cwd) + '">' + esc(cwd) + '</code>' : '')
                    + '<div class="chat-process-info">'
                    + '<code class="chat-process-id" title="' + esc(tr("Process ID")) + '">#' + esc(id) + '</code>'
                    + '<span class="chat-process-separator" aria-hidden="true">·</span>'
                    + '<code class="chat-process-thread" title="' + esc(tr("Thread") + ': ' + threadId) + '">' + esc(threadId) + '</code>'
                    + '<span class="chat-process-separator" aria-hidden="true">·</span>'
                    + '<span class="chat-process-duration" data-timer-process-id="' + esc(id) + '" title="' + esc(tr("Running for")) + '">' + esc(formatDuration(item.started_at)) + '</span>'
                    + '</div>'
                    + '</div><button type="button" class="chat-process-kill" data-process-id="' + esc(id) + '"'
                    + (busy ? ' disabled aria-busy="true"' : '') + '>'
                    + esc(busy ? tr("Stopping…") : tr("Kill")) + '</button></article>';
            }).join("");
            if (!root.hidden && panelPosition) panelPosition.apply();
        }

        async function refresh(nextSlug) {
            if (nextSlug !== undefined) setSlug(nextSlug);
            const requestedSlug = slug;
            const generation = ++requestGeneration;
            if (!requestedSlug) {
                processes = [];
                render();
                return;
            }
            if (transport !== "ws") return;
            try {
                const result = await requestProcess("list", null, generation);
                if (generation !== requestGeneration || requestedSlug !== slug || result.slug !== requestedSlug) return;
            } catch (_) {
                if (generation !== requestGeneration || requestedSlug !== slug) return;
                if (opts.onError) opts.onError(tr("Unable to load background processes."));
            }
        }

        function setSlug(nextSlug) {
            const normalized = nextSlug == null ? "" : String(nextSlug);
            if (normalized === slug) return;
            rejectPendingRequests("slug_changed", true);
            closeDrawer();
            slug = normalized;
            requestGeneration++;
            processes = [];
            pending.clear();
            pendingToolCallId = "";
            render();
        }

        function setProcesses(eventSlug, next) {
            if (!slug || eventSlug !== slug) return;
            requestGeneration++;
            processes = Array.isArray(next) ? next.filter(item => item && item.status === "running") : [];
            render();
            if (pendingToolCallId) {
                const item = findByToolCallId(pendingToolCallId);
                if (item) {
                    pendingToolCallId = "";
                    openProcess(item);
                }
            }
        }

        function findByToolCallId(toolCallId) {
            if (toolCallId == null) return null;
            const wanted = String(toolCallId);
            return processes.find(item => {
                if (!item) return false;
                const itemToolCallId = item.tool_call_id != null
                    ? item.tool_call_id
                    : item.owner && item.owner.tool_call_id;
                return itemToolCallId != null && String(itemToolCallId) === wanted;
            }) || null;
        }

        function openProcessByToolCallId(toolCallId) {
            const item = findByToolCallId(toolCallId);
            if (!item) {
                pendingToolCallId = String(toolCallId == null ? "" : toolCallId);
                refresh();
                return false;
            }
            pendingToolCallId = "";
            openProcess(item);
            return true;
        }

        async function kill(id) {
            const processId = String(id);
            const requestedSlug = slug;
            const item = processes.find(row => row && String(row.id) === processId && row.status === "running");
            if (!requestedSlug || !item || pending.has(processId)) return;
            pending.add(processId);
            render();
            try {
                const confirm = opts.confirm || global.confirmModal;
                const isSsh = item.owner && item.owner.kind === "ssh";
                const message = tr(isSsh
                    ? "Disconnect this SSH session? Detached remote tasks may continue running."
                    : "Kill this background process?");
                const accepted = confirm
                    ? await confirm(message, {
                        title: tr(isSsh ? "Disconnect SSH session?" : "Kill background process?"),
                        okLabel: tr(isSsh ? "Disconnect" : "Kill"), danger: true
                    })
                    : global.confirm(message);
                if (!accepted || slug !== requestedSlug || transport !== "ws") return;
                const stillRunning = processes.some(row => row && String(row.id) === processId && row.status === "running");
                if (!stillRunning) return;
                await requestProcess("kill", item.id);
                if (requestedSlug === slug) await refresh();
            } catch (error) {
                if (requestedSlug === slug && opts.onError) {
                    const unknown = error && error.message === "kill_result_unknown";
                    opts.onError(unknown
                        ? tr("Kill result is unknown because no WebSocket response was received. Check the process list before trying again.")
                        : tr("Unable to stop background process."));
                }
                if (requestedSlug === slug && transport === "ws") await refresh();
            } finally {
                pending.delete(processId);
                render();
            }
        }

        list.addEventListener("click", event => {
            const button = event.target.closest("[data-process-id]");
            if (button && !button.disabled) {
                event.stopPropagation();
                kill(button.dataset.processId);
                return;
            }
            const row = event.target.closest("[data-open-process-id]");
            if (row) openProcess(processes.find(item => String(item.id) === row.dataset.openProcessId));
        });
        list.addEventListener("keydown", event => {
            if (event.key !== "Enter" && event.key !== " ") return;
            const row = event.target.closest("[data-open-process-id]");
            if (!row || event.target.closest("button")) return;
            event.preventDefault();
            openProcess(processes.find(item => String(item.id) === row.dataset.openProcessId));
        });
        drawer.querySelector(".chat-process-log-close").addEventListener("click", closeDrawer);
        drawer.addEventListener("click", async event => {
            const copyButton = event.target.closest("[data-copy]");
            const copyAll = event.target.closest(".chat-process-log-copy-all");
            if (!copyButton && !copyAll) return;
            const stdout = outputState.get(stdoutNode)?.chunks.join("") || "";
            const stderr = outputState.get(stderrNode)?.chunks.join("") || "";
            const value = copyAll
                ? "stdout\n" + stdout + (stderrSection.hidden ? "" : "\nstderr\n" + stderr)
                : (copyButton.dataset.copy === "stdout" ? stdout : stderr);
            try {
                await navigator.clipboard.writeText(value);
                setNotice(tr("Copied to clipboard."), false);
            } catch (_) {
                setNotice(tr("Unable to copy logs."), true);
            }
        });
        drawer.addEventListener("click", event => {
            if (event.target === drawer) closeDrawer();
        });
        drawer.addEventListener("keydown", event => {
            if (event.key === "Escape") {
                event.preventDefault();
                closeDrawer();
            } else if (event.key === "Tab") {
                const controls = Array.from(drawer.querySelectorAll('button:not(:disabled), input:not(:disabled)'))
                    .filter(node => !node.closest('[hidden]') && node.getClientRects().length > 0);
                const first = controls[0];
                const last = controls[controls.length - 1];
                if (event.shiftKey && document.activeElement === first) {
                    event.preventDefault();
                    last.focus();
                } else if (!event.shiftKey && document.activeElement === last) {
                    event.preventDefault();
                    first.focus();
                }
            }
        });
        followInput.addEventListener("change", scrollLogs);
        timer = global.setInterval(() => {
            if (!root.hidden) {
                list.querySelectorAll(".chat-process-duration").forEach(node => {
                    const item = processes.find(row => String(row.id) === node.dataset.timerProcessId);
                    if (item) node.textContent = formatDuration(item.started_at);
                });
            }
        }, 1000);

        return {
            openProcess: openProcess,
            openProcessByToolCallId: openProcessByToolCallId,
            setSlug: setSlug,
            setProcesses: setProcesses,
            refresh: refresh,
            onLogEvent: onLogEvent,
            onProcessResult: onProcessResult,
            onTransportOpen: function (nextTransport) {
                transport = nextTransport || null;
                if (transport === "ws") refresh();
                if (!selected) return;
                if (transport === "ws") openProcess(selected.process);
                else {
                    subscriptionId = "";
                    setNotice(tr("Live process logs require a WebSocket connection. Waiting for WebSocket…"), false);
                }
            },
            onTransportClose: function () {
                rejectPendingRequests("connection_closed", true);
                unsubscribe();
                transport = null;
                if (selected) setNotice(tr("Connection closed. Waiting to reconnect…"), false);
            },
            clear: function () { setSlug(""); },
            destroy: function () {
                rejectPendingRequests("panel_destroyed", true);
                closeDrawer();
                transport = null;
                if (panelPosition) panelPosition.destroy();
                if (timer) global.clearInterval(timer);
                drawer.remove();
                root.remove();
            },
        };
    }

    global.createProcessPanel = createProcessPanel;
})(typeof window !== "undefined" ? window : globalThis);
