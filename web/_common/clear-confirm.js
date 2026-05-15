/**
 * confirmClearConversation() — shared two-step guard for "Clear" chat actions
 * (admin /_admin/ and workspace /_agent/ panels).
 *
 * Server semantics (handle/api.lua clear_slug_chat_history): the current
 * thread's messages are archived as JSON under conversations_history/, then
 * removed from the thread (DB rows + session state). This is NOT the same as
 * closing a thread — Closed threads can be reopened; cleared messages only
 * live on in the archive JSON file.
 *
 * Returns a Promise<boolean>: true when the user confirmed the clear.
 *
 * Usage:
 *   if (!(await confirmClearConversation())) return;
 *   ... proceed with the clear request ...
 */
function confirmClearConversation() {
    const tr = window.LuanI18n ? window.LuanI18n.t : (s) => s;
    return confirmModal(
        tr("Clear this conversation?\nThe current messages will be archived under conversations_history/ (JSON), then removed from the thread."),
        { title: tr("Clear conversation"), okLabel: tr("Clear"), danger: true }
    );
}
