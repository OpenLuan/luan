// Shared Agent Memory panel for admin (site) and workspace agent.
// Budget is an injection cap only. On edit, if total content would exceed
// the current provider budget, user must confirm compressed text before save.
(function (global) {
    "use strict";

    function esc(s) {
        return String(s == null ? "" : s)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;");
    }

    function defaultBudget(ctx) {
        const n = Number(ctx) || 0;
        if (n <= 0) return 512;
        return Math.max(256, Math.floor(n * 0.01));
    }

    function charCount(text) {
        return Array.from(String(text || "")).length;
    }

    function sliceChars(text, count) {
        return Array.from(String(text || "")).slice(0, count).join("");
    }

    /**
     * @param {object} opts
     * @param {function} opts.api - async (method, path, body?) => json
     * @param {function} opts.getContextLength - () => number|null
     * @param {function} [opts.tr] - i18n
     * @param {function} [opts.toast]
     * @param {"site"|"workspace"} [opts.scope] - "workspace" means slug __workspace_agent__
     * @param {function} [opts.getSlug] - site slug; default __workspace_agent__ when scope=workspace
     */
    function createMemoryPanel(opts) {
        const tr = opts.tr || ((s) => s);
        const toast = opts.toast || ((m) => console.log(m));
        const api = opts.api;
        const getContextLength = opts.getContextLength || (() => null);
        const scope = opts.scope || "site";

        let items = [];
        let budget = 512;
        let totalChars = 0;
        let dialog = null;
        let editDialog = null;
        let compressDialog = null;
        let editing = null;

        function basePath() {
            // Unified: always sites/:slug/memory (WA = __workspace_agent__).
            let slug = opts.getSlug && opts.getSlug();
            if (!slug && scope === "workspace") slug = "__workspace_agent__";
            if (!slug) throw new Error("no site selected");
            return "/sites/" + encodeURIComponent(slug) + "/memory";
        }

        function recomputeTotalChars() {
            totalChars = items.reduce(function (a, it) {
                return a + charCount(it.content);
            }, 0);
        }

        // Patch local list in place so edit/delete do not reshuffle by server sort.
        function applyLocalItem(item) {
            if (!item || !item.id) return;
            let idx = -1;
            for (let i = 0; i < items.length; i++) {
                if (items[i].id === item.id) {
                    idx = i;
                    break;
                }
            }
            if (idx >= 0) items[idx] = item;
            else items.push(item);
            recomputeTotalChars();
            renderBudget();
            renderList();
        }

        function removeLocalItem(id) {
            if (!id) return;
            items = items.filter(function (it) {
                return it.id !== id;
            });
            recomputeTotalChars();
            renderBudget();
            renderList();
        }

        function ensureDialogs() {
            if (dialog) return;
            dialog = document.createElement("dialog");
            dialog.id = "dialog-agent-memory";
            dialog.className = "dialog-agent-memory";
            dialog.innerHTML =
                '<form method="dialog" id="agent-memory-form">' +
                '<h3 id="agent-memory-title">' + esc(tr("Agent Memory")) + "</h3>" +
                '<p class="hint" id="agent-memory-budget-hint"></p>' +
                '<div class="agent-memory-toolbar">' +
                '<input type="search" id="agent-memory-filter" placeholder="' + esc(tr("Filter…")) + '">' +
                '<button type="button" id="btn-agent-memory-refresh">' + esc(tr("Refresh")) + "</button>" +
                '<button type="button" id="btn-agent-memory-add" class="btn-primary">' + esc(tr("+ Add")) + "</button>" +
                "</div>" +
                '<div id="agent-memory-list" class="agent-memory-list"></div>' +
                '<div class="dialog-actions dialog-actions-footer">' +
                '<button type="submit" id="btn-agent-memory-close">' + esc(tr("Close")) + "</button>" +
                "</div></form>";
            document.body.appendChild(dialog);

            // Separate popup for create/edit (keeps list visible underneath).
            editDialog = document.createElement("dialog");
            editDialog.id = "dialog-agent-memory-edit";
            editDialog.className = "dialog-agent-memory dialog-agent-memory-edit";
            editDialog.innerHTML =
                '<form method="dialog" id="agent-memory-edit-form">' +
                '<h3 id="agent-memory-editor-title">' + esc(tr("Edit entry")) + "</h3>" +
                '<div class="agent-memory-fields">' +
                "<label>" + esc(tr("Key")) +
                '<input type="text" id="mem-key" placeholder="e.g. deploy-policy" maxlength="128">' +
                '<span class="hint">' + esc(tr("Optional stable key for upsert")) + "</span></label>" +
                '<div class="agent-memory-field-row">' +
                "<label>" + esc(tr("Category")) +
                '<select id="mem-category">' +
                '<option value="constraint">constraint</option>' +
                '<option value="preference">preference</option>' +
                '<option value="fact">fact</option>' +
                '<option value="decision">decision</option>' +
                '<option value="todo">todo</option>' +
                '<option value="note" selected>note</option>' +
                "</select></label>" +
                "<label>" + esc(tr("Importance")) +
                '<input type="number" id="mem-importance" min="1" max="5" value="3"></label>' +
                "</div>" +
                "<label>" + esc(tr("Content")) +
                '<textarea id="mem-content" rows="5"></textarea>' +
                '<span class="hint">' + esc(tr("Maximum 128 Unicode characters")) + "</span></label>" +
                "</div>" +
                '<div class="dialog-actions">' +
                '<button type="button" id="btn-mem-cancel-edit">' + esc(tr("Cancel")) + "</button>" +
                '<button type="button" id="btn-mem-save" class="btn-primary">' + esc(tr("Save")) + "</button>" +
                "</div></form>";
            document.body.appendChild(editDialog);

            compressDialog = document.createElement("dialog");
            compressDialog.id = "dialog-memory-compress";
            compressDialog.className = "dialog-memory-compress";
            compressDialog.innerHTML =
                '<form method="dialog">' +
                "<h3>" + esc(tr("Confirm compressed memory")) + "</h3>" +
                '<p class="hint" id="mem-compress-hint"></p>' +
                '<div class="agent-memory-fields">' +
                "<label>" + esc(tr("Review / edit compressed content before save")) +
                '<textarea id="mem-compress-content" rows="10"></textarea></label>' +
                "</div>" +
                '<div class="dialog-actions">' +
                '<button type="button" id="btn-mem-compress-cancel">' + esc(tr("Cancel")) + "</button>" +
                '<button type="button" id="btn-mem-compress-confirm" class="btn-primary">' +
                esc(tr("Save compressed")) + "</button>" +
                "</div></form>";
            document.body.appendChild(compressDialog);

            dialog.querySelector("#btn-agent-memory-refresh").onclick = function () {
                load().catch(console.error);
            };
            dialog.querySelector("#btn-agent-memory-add").onclick = function () {
                openEditor(null);
            };
            editDialog.querySelector("#btn-mem-cancel-edit").onclick = function () {
                closeEditor();
            };
            editDialog.querySelector("#btn-mem-save").onclick = function () {
                saveEditor().catch(function (e) {
                    toast(String(e.message || e));
                });
            };
            // Esc / backdrop close on edit dialog clears editing state.
            editDialog.addEventListener("close", function () {
                editing = null;
            });
            dialog.querySelector("#agent-memory-filter").oninput = function () {
                renderList();
            };
            // Cancel is bound per open in confirmCompressedSave so the Promise can settle.
        }

        function renderBudget() {
            const el = dialog.querySelector("#agent-memory-budget-hint");
            if (!el) return;
            const over = totalChars > budget;
            el.textContent =
                tr("Write budget") +
                ": " +
                budget +
                " " +
                tr("chars") +
                " · " +
                tr("stored content") +
                ": " +
                totalChars +
                (over
                    ? " (" + tr("over budget — keep entries short; all still injected") + ")"
                    : "");
            el.classList.toggle("warn", over);
        }

        function renderList() {
            const list = dialog.querySelector("#agent-memory-list");
            const q = (dialog.querySelector("#agent-memory-filter").value || "").trim().toLowerCase();
            let shown = items;
            if (q) {
                shown = items.filter(function (it) {
                    const blob = [it.key, it.category, it.content]
                        .concat(it.tags || [])
                        .join(" ")
                        .toLowerCase();
                    return blob.indexOf(q) >= 0;
                });
            }
            if (!shown.length) {
                list.innerHTML = '<p class="hint">' + esc(tr("No memory entries yet.")) + "</p>";
                return;
            }
            list.innerHTML = shown
                .map(function (it) {
                    const badges = [];
                    badges.push(
                        '<span class="agent-memory-badge">' + esc(it.category || "note") + "</span>"
                    );
                    if (it.key) {
                        badges.push(
                            '<span class="agent-memory-badge key">' + esc(it.key) + "</span>"
                        );
                    }
                    badges.push(
                        '<span class="agent-memory-badge">' +
                            esc(tr("Importance")) +
                            " " +
                            esc(String(it.importance || 3)) +
                            "</span>"
                    );
                    const preview =
                        charCount(it.content) > 160
                            ? sliceChars(it.content, 160) + "…"
                            : it.content || "";
                    return (
                        '<div class="agent-memory-item" data-id="' +
                        esc(it.id) +
                        '">' +
                        '<div class="agent-memory-item-meta">' +
                        badges.join("") +
                        "</div>" +
                        '<div class="agent-memory-item-body">' +
                        esc(preview) +
                        "</div>" +
                        '<div class="agent-memory-item-actions">' +
                        '<button type="button" data-act="edit">' +
                        esc(tr("Edit")) +
                        "</button>" +
                        '<button type="button" data-act="del" class="btn-danger-text">' +
                        esc(tr("Delete")) +
                        "</button>" +
                        "</div></div>"
                    );
                })
                .join("");
            list.querySelectorAll(".agent-memory-item").forEach(function (row) {
                const id = row.getAttribute("data-id");
                const item = items.find(function (x) {
                    return x.id === id;
                });
                row.querySelector('[data-act="edit"]').onclick = function () {
                    openEditor(item);
                };
                row.querySelector('[data-act="del"]').onclick = function () {
                    deleteItem(item).catch(function (e) {
                        toast(String(e.message || e));
                    });
                };
            });
        }

        async function load() {
            ensureDialogs();
            const ctx = getContextLength();
            budget = defaultBudget(ctx);
            const q = "?context_length=" + encodeURIComponent(ctx || "");
            const res = await api("GET", basePath() + q);
            items = Array.isArray(res && res.items) ? res.items : [];
            if (typeof res.budget === "number") budget = res.budget;
            totalChars =
                typeof res.total_content_chars === "number"
                    ? res.total_content_chars
                    : items.reduce(function (a, it) {
                          return a + charCount(it.content);
                      }, 0);
            renderBudget();
            renderList();
            return res;
        }

        function openEditor(item) {
            ensureDialogs();
            editing = item;
            editDialog.querySelector("#agent-memory-editor-title").textContent = item
                ? tr("Edit entry")
                : tr("New entry");
            editDialog.querySelector("#mem-key").value = (item && item.key) || "";
            editDialog.querySelector("#mem-category").value = (item && item.category) || "note";
            editDialog.querySelector("#mem-importance").value = (item && item.importance) || 3;
            editDialog.querySelector("#mem-content").value = (item && item.content) || "";
            if (typeof editDialog.showModal === "function") editDialog.showModal();
            else editDialog.setAttribute("open", "");
            editDialog.querySelector("#mem-content").focus();
        }

        function closeEditor() {
            editing = null;
            if (!editDialog) return;
            if (typeof editDialog.close === "function" && editDialog.open) editDialog.close();
            else editDialog.removeAttribute("open");
        }

        function collectEditor() {
            return {
                key: editDialog.querySelector("#mem-key").value.trim() || null,
                category: editDialog.querySelector("#mem-category").value,
                importance: Number(editDialog.querySelector("#mem-importance").value) || 3,
                content: editDialog.querySelector("#mem-content").value,
            };
        }

        function proposeCompress(content, targetBudget, otherChars) {
            const room = Math.max(80, targetBudget - otherChars);
            const text = String(content || "").trim();
            if (charCount(text) <= room) return text;
            let cut = sliceChars(text, room);
            const nl = cut.lastIndexOf("\n");
            const sp = cut.lastIndexOf(" ");
            if (nl > room * 0.5) cut = cut.slice(0, nl);
            else if (sp > room * 0.5) cut = cut.slice(0, sp);
            return cut.replace(/\s+$/, "") + "…";
        }

        function otherContentChars(excludeId, excludeKey) {
            let total = 0;
            for (let i = 0; i < items.length; i++) {
                const it = items[i];
                if (excludeId && it.id === excludeId) continue;
                if (!excludeId && excludeKey && it.key && it.key === excludeKey) continue;
                total += charCount(it.content);
            }
            return total;
        }

        async function confirmCompressedSave(payload, method, path) {
            const ctx = getContextLength();
            const b = defaultBudget(ctx);
            const other = otherContentChars(payload.id, payload.key);
            const projected = other + charCount(payload.content);
            if (projected <= b) {
                return api(method, path, Object.assign({ context_length: ctx }, payload));
            }
            return new Promise(function (resolve, reject) {
                const proposed = proposeCompress(payload.content, b, other);
                compressDialog.querySelector("#mem-compress-hint").textContent =
                    tr("Projected stored content") +
                    " " +
                    projected +
                    " > " +
                    tr("budget") +
                    " " +
                    b +
                    ". " +
                    tr(
                        "Storage is never auto-shrunk on provider switch; only this edit can compress after you confirm."
                    );
                const ta = compressDialog.querySelector("#mem-compress-content");
                ta.value = proposed;

                let settled = false;
                function settle(fn, value) {
                    if (settled) return;
                    settled = true;
                    compressDialog.querySelector("#btn-mem-compress-confirm").onclick = null;
                    compressDialog.querySelector("#btn-mem-compress-cancel").onclick = null;
                    compressDialog.onclose = null;
                    fn(value);
                }
                function cancel() {
                    settle(reject, new Error("cancelled"));
                }

                compressDialog.querySelector("#btn-mem-compress-confirm").onclick = async function () {
                    try {
                        const finalContent = ta.value;
                        if (!finalContent.trim()) {
                            toast(tr("Compressed content cannot be empty"));
                            return;
                        }
                        if (charCount(finalContent) > 128) {
                            toast(tr("Maximum 128 Unicode characters"));
                            return;
                        }
                        const body = Object.assign({}, payload, {
                            content: finalContent,
                            context_length: ctx,
                            confirm_compress: true,
                        });
                        const res = await api(method, path, body);
                        // settle before close so onclose does not reject a successful save
                        settle(resolve, res);
                        compressDialog.close();
                    } catch (e) {
                        settle(reject, e);
                        try {
                            compressDialog.close();
                        } catch (_) {}
                    }
                };
                compressDialog.querySelector("#btn-mem-compress-cancel").onclick = function () {
                    cancel();
                    compressDialog.close();
                };
                // Esc / form method=dialog close without the cancel button.
                compressDialog.onclose = function () {
                    cancel();
                };

                if (typeof compressDialog.showModal === "function") compressDialog.showModal();
                else compressDialog.setAttribute("open", "");
            });
        }

        async function saveEditor() {
            const data = collectEditor();
            if (!data.content || !data.content.trim()) {
                toast(tr("Content is required"));
                return;
            }
            if (charCount(data.content) > 128) {
                toast(tr("Maximum 128 Unicode characters"));
                return;
            }
            const ctx = getContextLength();
            // Capture before awaits — Esc/close may clear `editing`.
            const editingSnapshot = editing ? Object.assign({}, editing) : null;
            let method, path, payload;
            if (editingSnapshot && editingSnapshot.id) {
                method = "PUT";
                path = basePath() + "/" + encodeURIComponent(editingSnapshot.id);
                payload = Object.assign({ id: editingSnapshot.id }, data);
            } else {
                method = "POST";
                path = basePath();
                payload = data;
            }
            payload.context_length = ctx;
            // Server returns needs_compress_confirm with HTTP 200 (not 409).
            let res = await api(method, path, payload);
            if (res && res.needs_compress_confirm) {
                try {
                    res = await confirmCompressedSave(payload, method, path);
                } catch (e) {
                    if (e && e.message === "cancelled") return;
                    throw e;
                }
            }
            // Prefer local patch to preserve list order (server sort would reshuffle).
            if (res && res.item) {
                applyLocalItem(res.item);
            } else if (res && res.ok && editingSnapshot && editingSnapshot.id) {
                applyLocalItem(Object.assign({}, editingSnapshot, data, { id: editingSnapshot.id }));
            } else {
                await load();
            }
            closeEditor();
            toast(tr("Memory saved"));
            return res;
        }

        async function deleteItem(item) {
            if (!item || !item.id) return;
            if (!confirm(tr("Delete this memory entry?"))) return;
            await api("DELETE", basePath() + "/" + encodeURIComponent(item.id));
            removeLocalItem(item.id);
            toast(tr("Memory deleted"));
        }

        async function open() {
            ensureDialogs();
            closeEditor();
            await load();
            if (typeof dialog.showModal === "function") dialog.showModal();
            else dialog.setAttribute("open", "");
        }

        return { open: open, load: load, ensureDialogs: ensureDialogs };
    }

    global.LuanMemoryPanel = { createMemoryPanel: createMemoryPanel, defaultBudget: defaultBudget };
})(typeof window !== "undefined" ? window : globalThis);
