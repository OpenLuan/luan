/* Shared draggable floating-panel positioning with edge-relative localStorage. */
(function (global) {
    "use strict";

    function createFloatingPanelPosition(root, host, key, handle) {
        if (!root || !host || !handle) return null;
        const storageKey = "luan_floating_panel_position:" + String(key || "panel");
        let dragging = null;

        function validAxis(value, edges) {
            return value && edges.indexOf(value.edge) >= 0 && Number.isFinite(Number(value.offset));
        }

        function readPosition() {
            try {
                const raw = global.localStorage.getItem(storageKey);
                const value = raw ? JSON.parse(raw) : null;
                if (value && validAxis(value.x, ["left", "right"]) && validAxis(value.y, ["top", "bottom"])) return value;
                // Legacy format saved only one nearest edge. Preserve that axis;
                // the other axis stays at its current CSS position until next drag.
                if (value && Number.isFinite(Number(value.offset))) {
                    if (value.edge === "left" || value.edge === "right") return { x: value };
                    if (value.edge === "top" || value.edge === "bottom") return { y: value };
                }
            } catch (_) {}
            return null;
        }

        function savePosition(x, y) {
            const value = {
                x: { edge: x.edge, offset: Math.round(x.offset) },
                y: { edge: y.edge, offset: Math.round(y.offset) },
            };
            try { global.localStorage.setItem(storageKey, JSON.stringify(value)); } catch (_) {}
        }

        function bounds() {
            const hostRect = host.getBoundingClientRect();
            const rootRect = root.getBoundingClientRect();
            const maxLeft = Math.max(0, hostRect.width - rootRect.width);
            const maxTop = Math.max(0, hostRect.height - rootRect.height);
            return { hostRect: hostRect, rootRect: rootRect, maxLeft: maxLeft, maxTop: maxTop };
        }

        function isMeasurable() {
            return root.offsetWidth > 0 && root.offsetHeight > 0 && host.offsetWidth > 0 && host.offsetHeight > 0;
        }

        function setLocalPosition(left, top) {
            const b = bounds();
            const x = Math.max(0, Math.min(b.maxLeft, Number(left) || 0));
            const y = Math.max(0, Math.min(b.maxTop, Number(top) || 0));
            root.style.left = Math.round(x) + "px";
            root.style.top = Math.round(y) + "px";
            root.style.right = "auto";
            root.style.bottom = "auto";
            return { left: x, top: y, bounds: b };
        }

        function applySavedPosition() {
            const saved = readPosition();
            if (!saved || !isMeasurable()) return;
            const b = bounds();
            let left = b.rootRect.left - b.hostRect.left;
            let top = b.rootRect.top - b.hostRect.top;
            if (saved.x && saved.x.edge === "left") left = saved.x.offset;
            if (saved.x && saved.x.edge === "right") left = b.maxLeft - saved.x.offset;
            if (saved.y && saved.y.edge === "top") top = saved.y.offset;
            if (saved.y && saved.y.edge === "bottom") top = b.maxTop - saved.y.offset;
            setLocalPosition(left, top);
        }

        function saveCurrentPosition() {
            const b = bounds();
            const left = b.rootRect.left - b.hostRect.left;
            const top = b.rootRect.top - b.hostRect.top;
            const x = left <= b.maxLeft - left
                ? { edge: "left", offset: Math.max(0, left) }
                : { edge: "right", offset: Math.max(0, b.maxLeft - left) };
            const y = top <= b.maxTop - top
                ? { edge: "top", offset: Math.max(0, top) }
                : { edge: "bottom", offset: Math.max(0, b.maxTop - top) };
            savePosition(x, y);
        }

        function onPointerDown(event) {
            if (event.button !== 0) return;
            const b = bounds();
            dragging = {
                pointerId: event.pointerId,
                startX: event.clientX,
                startY: event.clientY,
                left: b.rootRect.left - b.hostRect.left,
                top: b.rootRect.top - b.hostRect.top,
            };
            handle.setPointerCapture(event.pointerId);
            root.classList.add("is-dragging");
            event.preventDefault();
        }

        function onPointerMove(event) {
            if (!dragging || event.pointerId !== dragging.pointerId) return;
            setLocalPosition(
                dragging.left + event.clientX - dragging.startX,
                dragging.top + event.clientY - dragging.startY
            );
        }

        function endDrag(event) {
            if (!dragging || (event && event.pointerId !== dragging.pointerId)) return;
            if (event && handle.hasPointerCapture(event.pointerId)) handle.releasePointerCapture(event.pointerId);
            dragging = null;
            root.classList.remove("is-dragging");
            saveCurrentPosition();
        }

        handle.classList.add("floating-panel-drag-handle");
        handle.addEventListener("pointerdown", onPointerDown);
        handle.addEventListener("pointermove", onPointerMove);
        handle.addEventListener("pointerup", endDrag);
        handle.addEventListener("pointercancel", endDrag);
        global.addEventListener("resize", applySavedPosition);
        applySavedPosition();

        return {
            apply: applySavedPosition,
            destroy: function () {
                global.removeEventListener("resize", applySavedPosition);
                handle.removeEventListener("pointerdown", onPointerDown);
                handle.removeEventListener("pointermove", onPointerMove);
                handle.removeEventListener("pointerup", endDrag);
                handle.removeEventListener("pointercancel", endDrag);
                dragging = null;
                root.classList.remove("is-dragging");
            },
        };
    }

    global.createFloatingPanelPosition = createFloatingPanelPosition;
})(typeof window !== "undefined" ? window : globalThis);
