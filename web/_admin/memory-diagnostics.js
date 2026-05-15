/* Visibility-aware current process memory snapshot; no history, counters are not additive. */
(function () {
    "use strict";
    const definitions = [
        ["physical_footprint_bytes", "Physical Footprint", "macOS process memory charge, including compressed memory. Not RSS or live objects.", "#7c3aed", true],
        ["rss_bytes", "RSS", "Resident process pages; shared and file-backed pages may be included. Not Footprint.", "#2563eb", true],
        ["lua_allocated_bytes", "Lua allocator", "Blocks tracked by the Lua allocator, including allocator size rounding; not physical memory.", "#16a34a", true],
        ["lua_gc_bytes", "Lua GC heap", "Lua GC accounting; excludes native buffers allocated outside Lua. Sampling does not force GC.", "#65a30d", false],
        ["malloc_in_use_bytes", "malloc in use", "Allocator-reported in-use blocks, not resident memory. glibc reports uordblks plus live mmap allocations; thread caches prevent exact live-object accounting.", "#ea580c", true],
        ["malloc_reserved_bytes", "malloc reserved", "Address space managed by the allocator, including free blocks and metadata. Not physical memory or an exact fragmentation measure.", "#dc2626", false],
        ["sqlite_allocated_bytes", "SQLite allocations", "SQLite library allocation counter; included in allocator totals when using the same allocator.", "#0891b2", false],
        ["anonymous_rss_bytes", "Anonymous RSS", "Linux resident anonymous pages; a subset of RSS, not malloc live allocations.", "#9333ea", false],
        ["file_rss_bytes", "File-backed RSS", "Linux resident file-backed pages; a subset of RSS.", "#64748b", false],
        ["shared_rss_bytes", "Shared RSS", "Linux resident shared-memory pages; a subset of RSS.", "#a16207", false],
        ["swap_bytes", "Swap", "Linux swapped anonymous private pages reported by /proc; not macOS compressed memory.", "#be123c", false],
        ["peak_rss_bytes", "Peak RSS", "Linux lifetime peak resident set; not the current RSS.", "#475569", false],
    ];
    const root = document.getElementById("diag-memory-live");
    if (!root) return;
    const tr = value => window.LuanI18n ? LuanI18n.t(value) : value;
    const selected = new Set(definitions.filter(x => x[4]).map(x => x[0]));
    let timer = null, controller = null, epoch = 0, paused = false, latest = null, platform = "unknown";
    const linuxOnly = new Set(["anonymous_rss_bytes", "file_rss_bytes", "shared_rss_bytes", "swap_bytes", "peak_rss_bytes"]);
    const supported = key => key === "physical_footprint_bytes" ? platform === "macos"
        : !linuxOnly.has(key) || platform === "linux";
    const cards = document.getElementById("diag-memory-values");
    const chart = document.getElementById("diag-memory-chart");
    const status = document.getElementById("diag-memory-status");
    const pause = document.getElementById("btn-memory-pause");
    const svgNS = "http://www.w3.org/2000/svg";
    const reasons = new Map([
        ["counter_probe_failed", ["Sampling failed", "The native memory counter failed or returned an invalid value."]],
        ["lua_allocator_untracked", ["Not tracked", "This Lua runtime does not expose allocator tracking. Lua GC heap is a separate counter."]],
        ["allocator_unsupported", ["Unsupported", "This allocator has no supported statistics API. Linux malloc statistics require glibc 2.33 or newer; musl is not supported."]],
        ["allocator_counter_unavailable", ["Counter unavailable", "The runtime does not expose malloc statistics. Native runtime support is required."]],
        ["sqlite_counter_unavailable", ["Counter unavailable", "The loaded SQLite binding does not expose its allocation counter. Update the native SQLite binding."]],
    ]);
    const valid = v => typeof v === "number" && Number.isFinite(v) && v >= 0;
    const size = v => {
        if (!valid(v)) return tr("Unavailable");
        if (v < 1024) return v.toLocaleString() + " B";
        if (v < 1048576) return (v / 1024).toFixed(2) + " KiB";
        return (v / 1048576).toFixed(2) + " MiB";
    };
    function visible() {
        return !document.hidden && !document.getElementById("config-view").classList.contains("hidden")
            && !!root.closest('.config-tab-content.active') && !paused;
    }
    function node(tag, attrs, text) {
        const el = document.createElementNS(svgNS, tag);
        Object.entries(attrs || {}).forEach(([key, value]) => el.setAttribute(key, value));
        if (text != null) el.textContent = text;
        chart.appendChild(el); return el;
    }
    const metricNodes = new Map();
    function render() {
        for (const [key, label, help, color] of definitions) {
            let nodes = metricNodes.get(key);
            if (!nodes) {
                const card = document.createElement("label"); card.className = "memory-metric";
                const cb = document.createElement("input"); cb.type = "checkbox"; cb.dataset.metric = key;
                cb.addEventListener("change", () => { if (cb.checked) selected.add(key); else selected.delete(key); draw(); });
                const title = document.createElement("span"); title.style.color = color;
                const value = document.createElement("strong");
                card.append(cb, title, value); cards.appendChild(card);
                nodes = {card, cb, title, value}; metricNodes.set(key, nodes);
            }
            nodes.card.style.display = supported(key) ? "" : "none";
            const bytes = latest?.metrics?.[key];
            nodes.card.title = tr(help) + (latest?.sources?.[key] ? " [" + latest.sources[key] + "]" : "")
                + (valid(bytes) ? " · " + bytes.toLocaleString() + " B" : "");
            nodes.cb.checked = selected.has(key); nodes.cb.disabled = !valid(latest?.metrics?.[key]);
            const reason = !valid(bytes) && reasons.get(latest?.unavailable_reasons?.[key]);
            if (reason) nodes.card.title += " · " + tr(reason[1]);
            nodes.title.textContent = tr(label); nodes.value.textContent = reason ? tr(reason[0]) : size(bytes);
        }
        const events = latest?.events;
        for (const key of ["added", "active", "virtual"]) {
            const el = document.getElementById("diag-events-" + key);
            const value = events?.[key];
            el.textContent = Number.isSafeInteger(value) && value >= 0 ? value.toLocaleString() : tr("Unavailable");
        }
        document.getElementById("diag-events-base").textContent = typeof events?.base_initialized === "boolean"
            ? tr(events.base_initialized ? "Initialized" : "Not initialized") : tr("Unavailable");
        document.getElementById("diag-events-loop").textContent = typeof events?.loop_running === "boolean"
            ? tr(events.loop_running ? "Running" : "Stopped") : tr("Unavailable");
        pause.textContent = tr(paused ? "Resume sampling" : "Pause sampling");
        draw();
    }
    function draw() {
        chart.replaceChildren();
        const active = definitions.filter(x => supported(x[0]) && selected.has(x[0]) && valid(latest?.metrics?.[x[0]]));
        const height = Math.max(100, 30 + active.length * 38);
        chart.setAttribute("viewBox", "0 0 900 " + height);
        node("title", {}, tr("Current memory comparison"));
        if (!active.length) { node("text", {x: 20, y: 45, fill: "#64748b"}, tr("Unavailable")); return; }
        const max = Math.max(1, ...active.map(x => latest.metrics[x[0]]));
        active.forEach(([key, label, , color], index) => {
            const value = latest.metrics[key], y = 20 + index * 38;
            node("text", {x: 190, y: y + 17, "text-anchor": "end", fill: color, "font-size": 13}, tr(label));
            node("rect", {x: 205, y, width: 510, height: 25, fill: "#cbd5e1", "fill-opacity": ".25", rx: 4});
            const bar = node("rect", {x: 205, y, width: 510 * value / max, height: 25, fill: color, rx: 4, "data-bar-metric": key});
            const title = document.createElementNS(svgNS, "title");
            title.textContent = tr(label) + ": " + value.toLocaleString() + " B";
            bar.appendChild(title);
            node("text", {x: 730, y: y + 17, fill: "#64748b", "font-size": 13}, size(value));
        });
    }
    function stop() {
        epoch++;
        if (timer) clearTimeout(timer); timer = null;
        if (controller) controller.abort(); controller = null;
    }
    async function sample() {
        if (!visible() || controller) return;
        const token = epoch, request = new AbortController(); controller = request;
        const timeout = setTimeout(() => request.abort(), 5000);
        try {
            const response = await fetch("/_api/process_memory", {signal: request.signal, credentials: "same-origin", cache: "no-store"});
            if (!response.ok) throw new Error("HTTP " + response.status);
            const value = await response.json();
            if (token !== epoch || !visible()) return;
            if (!value.ok || !value.metrics) throw new Error("Invalid metrics");
            platform = value.platform || "unknown";
            latest = value;
            status.textContent = tr("Live") + " · " + value.platform + " · " + new Date().toLocaleTimeString();
            render();
        } catch (error) {
            if (token === epoch && visible()) {
                latest = null;
                const reason = error.name === "AbortError" ? tr("Memory sampling request timed out")
                    : error.name === "TypeError" ? tr("Memory sampling request failed") : tr(error.message);
                status.textContent = tr("Memory sampling failed") + ": " + reason;
                render();
            }
        } finally {
            clearTimeout(timeout);
            if (controller === request) controller = null;
            if (token === epoch && visible()) timer = setTimeout(() => { timer = null; sample(); }, 2000);
        }
    }
    function sync() {
        if (!visible()) { stop(); status.textContent = tr("Sampling paused"); }
        else if (!controller && !timer) sample();
    }
    pause.onclick = () => { paused = !paused; render(); sync(); };
    document.addEventListener("visibilitychange", sync);
    window.addEventListener("pagehide", stop);
    window.addEventListener("pageshow", sync);
    const observer = new MutationObserver(sync);
    observer.observe(document.getElementById("config-view"), {attributes: true, attributeFilter: ["class"]});
    observer.observe(root.closest(".config-tab-content"), {attributes: true, attributeFilter: ["class"]});
    document.addEventListener("luan:i18n-applied", render);
    render(); sync();
})();
