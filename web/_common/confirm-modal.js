/**
 * confirmModal(message, opts?) — Promise-based replacement for window.confirm().
 *
 * window.confirm() is suppressed by the browser when the page is not the active
 * tab of the front window (Chromium logs: "A window.confirm() dialog ... was
 * suppressed because this page is not the active tab"). This helper uses a
 * native <dialog> element which works regardless of tab focus.
 *
 * Returns a Promise<boolean>: true on OK, false on Cancel or backdrop click.
 *
 * Usage:
 *   if (!await confirmModal("Delete this user?")) return;
 *   if (!await confirmModal("Permanent delete?", {title: "Warning", okLabel: "Delete", danger: true})) return;
 */
function confirmModal(message, opts) {
    opts = opts || {};
    return new Promise(resolve => {
        const dlg = document.createElement("dialog");
        dlg.className = "confirm-modal";
        dlg.style.cssText = "padding:0;border:1px solid #ccc;border-radius:6px;min-width:320px;max-width:480px;box-shadow:0 4px 20px rgba(0,0,0,0.15);";

        const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
        const okLabel = opts.okLabel || tr("OK");
        const cancelLabel = opts.cancelLabel || tr("Cancel");
        const title = opts.title || tr("Confirm");
        const danger = !!opts.danger;
        const okBg = danger ? "#d9534f" : "#0066cc";

        const esc = s => String(s == null ? "" : s)
            .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;").replace(/\n/g, "<br>");

        dlg.innerHTML = `
            <div style="padding:14px 18px;border-bottom:1px solid #eee;font-weight:600;font-size:14px;">
                ${esc(title)}
            </div>
            <div style="padding:18px;font-size:13px;line-height:1.5;color:#333;white-space:pre-wrap;">${esc(message)}</div>
            <div style="padding:10px 14px;border-top:1px solid #eee;display:flex;justify-content:flex-end;gap:8px;background:#fafafa;">
                <button type="button" class="confirm-modal-cancel" style="padding:6px 14px;border:1px solid #ccc;background:#fff;border-radius:4px;cursor:pointer;font-size:13px;">${esc(cancelLabel)}</button>
                <button type="button" class="confirm-modal-ok" style="padding:6px 14px;border:0;background:${okBg};color:#fff;border-radius:4px;cursor:pointer;font-size:13px;">${esc(okLabel)}</button>
            </div>`;

        document.body.appendChild(dlg);

        let done = false;
        const finish = result => {
            if (done) return;
            done = true;
            try { dlg.close(); } catch {}
            dlg.remove();
            resolve(result);
        };

        dlg.querySelector(".confirm-modal-ok").addEventListener("click", () => finish(true));
        dlg.querySelector(".confirm-modal-cancel").addEventListener("click", () => finish(false));
        dlg.addEventListener("cancel", e => { e.preventDefault(); finish(false); });
        dlg.addEventListener("click", e => { if (e.target === dlg) finish(false); });

        dlg.showModal();
        setTimeout(() => dlg.querySelector(".confirm-modal-ok").focus(), 0);
    });
}
