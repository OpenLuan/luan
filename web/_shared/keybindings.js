// keybindings.js — Global keyboard shortcut system.
// Shared by admin and agent pages. Each page registers action handlers.
//
// Storage: localStorage "luan_keybindings" (JSON {action: key}).
// Trigger condition: no modifier keys, activeElement is not input/textarea/select/contenteditable,
// no open <dialog>. Keys are case-sensitive (G = Shift+g).

var LuanKeybindings = (function () {
    "use strict";

    // Inject styles (once).
    (function injectCSS() {
        if (document.getElementById("kb-styles")) return;
        var style = document.createElement("style");
        style.id = "kb-styles";
        style.textContent = [
            // Help overlay
            ".kb-help-overlay{position:fixed;inset:0;background:rgba(0,0,0,.45);z-index:100000;display:flex;align-items:center;justify-content:center}",
            ".kb-help-card{background:#fff;border-radius:10px;padding:20px 28px;min-width:280px;max-width:400px;box-shadow:0 8px 32px rgba(0,0,0,.2);font-size:13px}",
            ".kb-help-title{font-size:15px;font-weight:700;margin-bottom:12px;color:#1a1a1a}",
            ".kb-help-table{width:100%;border-collapse:collapse}",
            ".kb-help-table td{padding:5px 0;vertical-align:middle}",
            ".kb-help-key{width:50px;text-align:center}",
            ".kb-help-key kbd{display:inline-block;min-width:22px;padding:2px 7px;background:#f3f4f6;border:1px solid #ddd;border-radius:4px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;text-align:center;color:#333}",
            ".kb-help-desc{color:#444}",
            ".kb-help-hint{margin-top:14px;text-align:center;font-size:11px;color:#888}",
            ".kb-help-hint kbd{padding:1px 4px;background:#f3f4f6;border:1px solid #ddd;border-radius:3px;font-size:10px}",
            // Settings UI
            ".kb-list{display:flex;flex-direction:column;gap:4px}",
            ".kb-row{display:flex;align-items:center;justify-content:space-between;padding:6px 0;border-bottom:1px solid #f0f0f0}",
            ".kb-row:last-child{border-bottom:none}",
            ".kb-label{font-size:13px;color:#333}",
            ".kb-key{display:inline-block;min-width:32px;padding:3px 10px;background:#f7f8fa;border:1px solid #d0d4da;border-radius:4px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;text-align:center;cursor:pointer;color:#333}",
            ".kb-key:hover{border-color:#999;background:#eef0f3}",
            ".kb-key.kb-recording{border-color:#2563eb;background:#eff6ff;color:#2563eb;animation:kb-pulse .8s infinite alternate}",
            "@keyframes kb-pulse{from{opacity:1}to{opacity:.5}}",
            ".kb-footer{margin-top:12px;display:flex;justify-content:flex-end}",
        ].join("\n");
        document.head.appendChild(style);
    })();

    var STORAGE_KEY = "luan_keybindings";

    var DEFAULTS = {
        focus_input: "i",
        scroll_down: "j",
        scroll_up: "k",
        scroll_bottom: "G",
        scroll_top: "g",
        new_chat: "n",
        stop: "s",
        resend: ".",
        show_shortcuts: "?",
    };

    // Human-readable labels (English keys; translated at render time via LuanI18n.t).
    var ACTION_LABELS = {
        focus_input: "Focus chat input",
        scroll_down: "Scroll messages down",
        scroll_up: "Scroll messages up",
        scroll_bottom: "Jump to bottom",
        scroll_top: "Jump to top",
        new_chat: "New chat (Clear)",
        stop: "Stop agent",
        resend: "Resend / Resume",
        show_shortcuts: "Show shortcuts help",
    };

    function tr(s) {
        return (typeof LuanI18n !== "undefined" && LuanI18n.t) ? LuanI18n.t(s) : s;
    }

    function load() {
        try {
            var raw = localStorage.getItem(STORAGE_KEY);
            if (raw) {
                var parsed = JSON.parse(raw);
                if (parsed && typeof parsed === "object") return parsed;
            }
        } catch (e) { /* ignore */ }
        return null;
    }

    function save(map) {
        try {
            localStorage.setItem(STORAGE_KEY, JSON.stringify(map || {}));
        } catch (e) { /* ignore */ }
    }

    /** Get effective bindings (user overrides merged onto defaults). */
    function getBindings() {
        var user = load();
        if (!user) return Object.assign({}, DEFAULTS);
        // User map: only keep known actions; fill missing from defaults.
        var result = {};
        for (var action in DEFAULTS) {
            if (Object.prototype.hasOwnProperty.call(DEFAULTS, action)) {
                result[action] = (user[action] !== undefined && user[action] !== null)
                    ? user[action]
                    : DEFAULTS[action];
            }
        }
        return result;
    }

    function isInputFocused() {
        var el = document.activeElement;
        if (!el) return false;
        var tag = el.tagName;
        if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true;
        if (el.isContentEditable) return true;
        return false;
    }

    function hasOpenDialog() {
        return !!document.querySelector("dialog[open]");
    }

    /** Build reverse map: key → action. */
    function buildKeyMap(bindings) {
        var map = {};
        for (var action in bindings) {
            if (Object.prototype.hasOwnProperty.call(bindings, action)) {
                var key = bindings[action];
                if (key) map[key] = action;
            }
        }
        return map;
    }

    /**
     * Setup the global keydown dispatcher.
     * @param {Object} actions - {action_name: function}
     */
    function setup(actions) {
        var bindings = getBindings();
        var keyMap = buildKeyMap(bindings);

        document.addEventListener("keydown", function (e) {
            // Never intercept when modifier keys are held (except Shift for G/?).
            if (e.ctrlKey || e.metaKey || e.altKey) return;
            // Only fire shortcuts when not in an input context.
            if (isInputFocused()) return;
            if (hasOpenDialog()) return;

            var action = keyMap[e.key];
            if (!action) return;

            if (actions[action]) {
                e.preventDefault();
                actions[action]();
            }
        });

        // Reload bindings if user changes them (from settings UI).
        return {
            reload: function () {
                bindings = getBindings();
                keyMap = buildKeyMap(bindings);
            }
        };
    }

    // ---- Settings UI rendering ----

    /**
     * Render the Keyboard shortcuts configuration into a container element.
     * @param {string} containerId - DOM element id
     * @param {Object} keybindingsHandle - return value of setup() (has .reload)
     * @param {Function} onSave - optional callback after bindings change (server sync)
     */
    function renderSettings(containerId, keybindingsHandle, onSave) {
        var container = document.getElementById(containerId);
        if (!container) return;

        var bindings = getBindings();
        var recording = null; // action currently being re-bound

        function render() {
            bindings = getBindings();
            var html = '<div class="kb-list">';
            for (var action in DEFAULTS) {
                if (!Object.prototype.hasOwnProperty.call(DEFAULTS, action)) continue;
                var label = tr(ACTION_LABELS[action] || action);
                var key = bindings[action] || "";
                var displayKey = key === " " ? "Space" : (key || "—");
                var isRecording = recording === action;
                html += '<div class="kb-row" data-action="' + action + '">'
                    + '<span class="kb-label">' + escHtml(label) + '</span>'
                    + '<button type="button" class="kb-key' + (isRecording ? ' kb-recording' : '') + '" data-action="' + action + '">'
                    + (isRecording ? '…' : escHtml(displayKey))
                    + '</button>'
                    + '</div>';
            }
            html += '</div>';
            html += '<div class="kb-footer"><button type="button" id="kb-reset-defaults" class="btn-small">' + escHtml(tr("Reset to defaults")) + '</button></div>';
            container.innerHTML = html;

            // Bind events
            container.querySelectorAll(".kb-key").forEach(function (btn) {
                btn.onclick = function () {
                    recording = btn.getAttribute("data-action");
                    render();
                    // Focus the button so keydown fires on it.
                    var active = container.querySelector(".kb-key.kb-recording");
                    if (active) active.focus();
                };
            });

            var resetBtn = document.getElementById("kb-reset-defaults");
            if (resetBtn) {
                resetBtn.onclick = function () {
                    try { localStorage.removeItem(STORAGE_KEY); } catch (e) {}
                    recording = null;
                    if (keybindingsHandle && keybindingsHandle.reload) keybindingsHandle.reload();
                    if (typeof onSave === "function") onSave();
                    render();
                };
            }

            // If recording, listen for next key
            if (recording) {
                var handler = function (e) {
                    e.preventDefault();
                    e.stopPropagation();
                    container.removeEventListener("keydown", handler, true);
                    var newKey = e.key;
                    if (newKey === "Escape") {
                        // Cancel recording
                        recording = null;
                        render();
                        return;
                    }
                    // Save new binding
                    var userMap = load() || {};
                    userMap[recording] = newKey;
                    save(userMap);
                    recording = null;
                    if (keybindingsHandle && keybindingsHandle.reload) keybindingsHandle.reload();
                    if (typeof onSave === "function") onSave();
                    render();
                };
                container.addEventListener("keydown", handler, true);
            }
        }

        render();
    }

    // ---- Help overlay ----

    function showHelp() {
        // Remove existing overlay if any.
        var existing = document.getElementById("kb-help-overlay");
        if (existing) { existing.remove(); return; }

        var bindings = getBindings();
        var rows = "";
        for (var action in DEFAULTS) {
            if (!Object.prototype.hasOwnProperty.call(DEFAULTS, action)) continue;
            var label = tr(ACTION_LABELS[action] || action);
            var key = bindings[action] || "";
            var displayKey = key === " " ? "Space" : (key || "—");
            rows += '<tr><td class="kb-help-key"><kbd>' + escHtml(displayKey) + '</kbd></td>'
                + '<td class="kb-help-desc">' + escHtml(label) + '</td></tr>';
        }
        // Always show Escape for blur.
        rows += '<tr><td class="kb-help-key"><kbd>Esc</kbd></td>'
            + '<td class="kb-help-desc">' + escHtml(tr("Blur input / Close")) + '</td></tr>';

        var overlay = document.createElement("div");
        overlay.id = "kb-help-overlay";
        overlay.className = "kb-help-overlay";
        overlay.innerHTML = '<div class="kb-help-card">'
            + '<div class="kb-help-title">' + escHtml(tr("Keyboard Shortcuts")) + '</div>'
            + '<table class="kb-help-table"><tbody>' + rows + '</tbody></table>'
            + '<div class="kb-help-hint">' + tr("Press") + ' <kbd>?</kbd> / <kbd>Esc</kbd> ' + tr("to close") + '</div>'
            + '</div>';
        document.body.appendChild(overlay);

        var dismiss = function (e) {
            if (e.type === "keydown") {
                if (e.key === "Escape" || e.key === "?") {
                    e.preventDefault();
                    e.stopPropagation();
                    cleanup();
                }
                return;
            }
            // Click outside card.
            if (!e.target.closest(".kb-help-card")) cleanup();
        };
        function cleanup() {
            overlay.remove();
            document.removeEventListener("keydown", dismiss, true);
            document.removeEventListener("click", dismiss);
        }
        // Delay event binding to avoid the triggering keypress/click.
        setTimeout(function () {
            document.addEventListener("keydown", dismiss, true);
            document.addEventListener("click", dismiss);
        }, 50);
    }

    function escHtml(s) {
        if (!s) return "";
        return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
    }

    return {
        DEFAULTS: DEFAULTS,
        ACTION_LABELS: ACTION_LABELS,
        getBindings: getBindings,
        setup: setup,
        renderSettings: renderSettings,
        showHelp: showHelp,
    };
})();
