/**
 * Shared chat markdown: configure marked once + safe renderMarkdown().
 *
 * - GFM-style breaks, no bare-URL autolink
 * - Escape raw HTML tokens (no free HTML injection)
 * - Links: http(s)/mailto, same-site absolute paths (/...), in-page #fragments,
 *   and schemeless relative paths; still blocks javascript:/data:/protocol-relative //
 *   All links: target=_blank + rel=noopener noreferrer
 * - Tables wrapped for horizontal scroll
 * - Optional KaTeX via $$ / $ when global katex is present
 * - Custom chat UI cards (same schema as tool result ui/cell):
 *     - Explicit fenced blocks: ```ui / ```cell / ```json-ui with JSON body
 *     - Whole-message bare JSON only when it has widget markers (version/body/ui/cell/…)
 *     - No unlabeled-fence / generic-JSON fuzzy match
 *     - Light JSON repair on widget JSON only (trailing commas, missing braces)
 * - opts.plain: true → no UI cards (reasoning/thinking); fences stay as code
 * - Fail closed: parse errors → escaped plain text with <br>
 *
 * Exposes: window.renderMarkdown, window.escMarkdown, window.configureMarkedChat
 */
(function (global) {
    "use strict";

    // When > 0, fenced ```ui stay as code (reasoning path).
    let plainMarkdownDepth = 0;

    function escMarkdown(s) {
        return String(s == null ? "" : s)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;");
    }

    function isSafeHref(url) {
        if (url == null) return false;
        const u = String(url).trim();
        if (!u) return false;
        // Control chars / backslash path tricks
        if (/[\0-\x1F\x7F\\]/.test(u)) return false;
        if (/^https?:\/\//i.test(u)) return true;
        if (/^mailto:/i.test(u)) return true;
        // Protocol-relative (//evil.com) and any other URI scheme (javascript:, data:, ...)
        if (u.startsWith("//")) return false;
        if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(u)) return false;
        // Schemeless: /same-site, #fragment, relative path, ?query
        return true;
    }

    function makeMathExtensions() {
        const hasKatex = typeof global.katex === "object" && global.katex
            && typeof global.katex.renderToString === "function";
        const renderMath = (text, displayMode, raw) => {
            if (!hasKatex) return escMarkdown(raw);
            // KaTeX cannot render CJK text; "$中文…$" spans are almost always
            // false positives from stray $ in prose — render them literally.
            if (/[\u3000-\u30ff\u3100-\u312f\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]/.test(text)) {
                return escMarkdown(raw);
            }
            try {
                return global.katex.renderToString(text, { displayMode, throwOnError: false, strict: false });
            } catch {
                return escMarkdown(raw);
            }
        };
        return [
            {
                name: "mathBlock",
                level: "block",
                start(src) { return src.indexOf("$$"); },
                tokenizer(src) {
                    const match = src.match(/^\$\$([\s\S]+?)\$\$/);
                    if (match) return { type: "mathBlock", raw: match[0], text: match[1].trim() };
                },
                renderer(token) {
                    return renderMath(token.text, true, token.raw);
                },
            },
            {
                name: "mathDisplay",
                level: "inline",
                start(src) { return src.indexOf("$$"); },
                tokenizer(src) {
                    const match = src.match(/^\$\$([\s\S]+?)\$\$/);
                    if (match) return { type: "mathDisplay", raw: match[0], text: match[1].trim() };
                },
                renderer(token) {
                    return renderMath(token.text, true, token.raw);
                },
            },
            {
                name: "mathInline",
                level: "inline",
                start(src) { return src.indexOf("$"); },
                tokenizer(src) {
                    const match = src.match(/^\$([^\$\n]+?)\$/);
                    if (match) return { type: "mathInline", raw: match[0], text: match[1].trim() };
                },
                renderer(token) {
                    return renderMath(token.text, false, token.raw);
                },
            },
        ];
    }

    let configured = false;

    function configureMarkedChat(markedLib) {
        const marked = markedLib || global.marked;
        if (!marked || typeof marked.use !== "function") return false;
        if (configured) return true;

        try {
            marked.use({
                gfm: true,
                breaks: true,
                // Disable GFM bare-URL autolink; only explicit [text](url) become links.
                tokenizer: {
                    url() { return undefined; },
                },
                renderer: {
                    html(token) {
                        const text = token.raw || token.text || "";
                        return escMarkdown(text);
                    },
                    // marked v9+/v15 passes a token object; older builds used (code, infostring, escaped).
                    // marked.use wraps as (...args) => custom.apply(renderer, args).
                    code(token) {
                        let text = "";
                        let lang = "";
                        if (typeof token === "string") {
                            text = token;
                            lang = arguments[1] != null ? String(arguments[1]) : "";
                        } else if (token && typeof token === "object") {
                            text = token.text != null ? token.text
                                : (token.raw != null ? token.raw : "");
                            lang = token.lang != null ? token.lang
                                : (token.langName != null ? token.langName : "");
                        }
                        const langName = String(lang || "").trim().toLowerCase().split(/\s+/)[0] || "";
                        const bodyStr = text == null ? "" : String(text);
                        // Only explicit ```ui / ```cell / ```json-ui (no unlabeled / bare-JSON match).
                        // Skip in plain mode (reasoning must not mount interactive UI cards).
                        if (plainMarkdownDepth === 0
                            && (langName === "ui" || langName === "cell" || langName === "json-ui")) {
                            const card = tryRenderUiCard(bodyStr);
                            if (card) return card + "\n";
                        }
                        // Default fenced code (escape body; language class optional)
                        const body = escMarkdown(bodyStr);
                        const cls = langName ? ` class="language-${escMarkdown(langName)}"` : "";
                        return `<pre><code${cls}>${body}</code></pre>\n`;
                    },
                    link(token) {
                        // Support token object (v9+) and legacy (href, title, text)
                        let href, title, tokens, legacyText;
                        if (token && typeof token === "object" && (token.type === "link" || token.href != null || token.tokens)) {
                            href = token.href;
                            title = token.title;
                            tokens = token.tokens;
                        } else {
                            href = token;
                            title = arguments[1];
                            legacyText = arguments[2];
                        }
                        const text = tokens
                            ? this.parser.parseInline(tokens)
                            : (legacyText != null ? legacyText : "");
                        const url = href == null ? "" : String(href);
                        if (!isSafeHref(url)) {
                            return text || escMarkdown(url);
                        }
                        const titleAttr = title
                            ? ` title="${escMarkdown(title)}"`
                            : "";
                        return `<a href="${escMarkdown(url)}"${titleAttr} target="_blank" rel="noopener noreferrer">${text}</a>`;
                    },
                    table(token) {
                        const header = token.header || [];
                        const rows = token.rows || [];
                        const align = token.align || [];
                        const th = header.map((cell, i) => {
                            const a = align[i];
                            const style = a ? ` style="text-align:${a}"` : "";
                            const cellText = this.parser.parseInline(cell.tokens || []);
                            return `<th${style}>${cellText}</th>`;
                        }).join("");
                        const trs = rows.map((row) => {
                            const tds = row.map((cell, i) => {
                                const a = align[i];
                                const style = a ? ` style="text-align:${a}"` : "";
                                const cellText = this.parser.parseInline(cell.tokens || []);
                                return `<td${style}>${cellText}</td>`;
                            }).join("");
                            return `<tr>${tds}</tr>`;
                        }).join("");
                        const inner = `<table><thead><tr>${th}</tr></thead><tbody>${trs}</tbody></table>`;
                        return `<div class="md-table-wrap">${inner}</div>\n`;
                    },
                },
                extensions: makeMathExtensions(),
            });
            configured = true;
            return true;
        } catch (e) {
            // Leave configured=false so a later call can retry after marked is ready.
            return false;
        }
    }

    /** Remove extra root-level closing braces / escaped whitespace after a complete UI JSON root. */
    function trimUiFenceRootTail(src) {
        var t = String(src == null ? "" : src).trim();
        var depth = 0, inStr = false, esc = false;
        for (var i = 0; i < t.length; i++) {
            var c = t.charAt(i);
            if (inStr) {
                if (esc) { esc = false; continue; }
                if (c === "\\") { esc = true; continue; }
                if (c === "\"") inStr = false;
                continue;
            }
            if (c === "\"") { inStr = true; continue; }
            if (c === "{" || c === "[") { depth++; continue; }
            if (c === "}" || c === "]") {
                depth--;
                if (depth === 0) {
                    var tail = t.slice(i + 1);
                    if (/^(?:\s|\\[nrt]|})*$/.test(tail)) return t.slice(0, i + 1);
                    return t;
                }
            }
        }
        return t;
    }

    /**
     * Light repair for explicit ```ui fences only (model often drops a root `}`
     * or leaves trailing commas). Does not invent structure — only balances braces
     * outside strings and strips trailing commas before }/].
     */
    function repairUiFenceJsonText(src) {
        if (src == null) return "";
        var t = String(src).replace(/^\uFEFF/, "").trim();
        if (!t) return t;
        t = trimUiFenceRootTail(t);
        // Trailing commas: ,} / ,]
        t = t.replace(/,(\s*[}\]])/g, "$1");
        // Balance { } outside strings and escape raw control chars inside strings.
        // Models often write runtime as a JSON string with literal newlines.
        var out = "";
        var depth = 0;
        var inStr = false;
        var esc = false;
        var changed = false;
        for (var i = 0; i < t.length; i++) {
            var c = t.charAt(i);
            if (inStr) {
                if (esc) { out += c; esc = false; continue; }
                if (c === "\\") { out += c; esc = true; continue; }
                if (c === "\"") { out += c; inStr = false; continue; }
                if (c === "\n") { out += "\\n"; changed = true; continue; }
                if (c === "\r") { out += "\\r"; changed = true; continue; }
                if (c === "\t") { out += "\\t"; changed = true; continue; }
                out += c;
                continue;
            }
            out += c;
            if (c === "\"") { inStr = true; continue; }
            if (c === "{") depth++;
            else if (c === "}") depth = Math.max(0, depth - 1);
        }
        if (!inStr && depth > 0 && depth <= 8) {
            out += new Array(depth + 1).join("}");
            changed = true;
        }
        return changed ? out : t;
    }

    function parseUiFenceJson(src) {
        var t = src == null ? "" : String(src).trim();
        if (!t) return null;
        try { return JSON.parse(t); } catch (e0) { /* repair */ }
        // Tolerate escaped whitespace appended after a complete UI JSON root.
        var escapedTail = t.replace(/(?:\\[nrt])+$/, "");
        if (escapedTail !== t) {
            try { return JSON.parse(escapedTail); } catch (eTail) { /* continue repair */ }
            t = escapedTail;
        }
        var fixed = repairUiFenceJsonText(t);
        if (fixed === t) return null;
        try { return JSON.parse(fixed); } catch (e1) { return null; }
    }

    /**
     * If the entire message is a single ui/cell/json-ui fence (no surrounding prose),
     * return the JSON body. This is the common "assistant streamed widget only" case and
     * must not depend on marked's code renderer.
     */
    function extractPureUiFenceBody(src) {
        if (src == null) return null;
        const t = String(src).trim();
        // ```ui / ```cell / ```json-ui + body + closing fence; optional trailing whitespace.
        const m = t.match(/^```(ui|cell|json-ui)[ \t]*\r?\n([\s\S]*?)\r?\n```[ \t]*$/i);
        if (!m) return null;
        return m[2];
    }

    /**
     * Bare whole-message JSON is a widget only with explicit markers (not arbitrary {}).
     * Markers: ui/cell envelope, body.type tree, root component type, version:1,
     * persistent, strip envelope. Plain {ok:true} / tool dumps stay plain.
     */
    function hasUiWidgetMarker(obj) {
        if (!obj || typeof obj !== "object" || Array.isArray(obj)) return false;
        if (obj.ui && typeof obj.ui === "object" && !Array.isArray(obj.ui)) return true;
        if (obj.cell && typeof obj.cell === "object" && !Array.isArray(obj.cell)) return true;
        if (obj.body && typeof obj.body === "object" && !Array.isArray(obj.body)
            && typeof obj.body.type === "string" && obj.body.type) return true;
        if (typeof obj.type === "string" && obj.type
            && (obj.children != null || obj.text != null || obj.items != null
                || obj.rows != null || obj.tabs != null)) return true;
        if (obj.version === 1 || obj.version === "1") return true;
        if (obj.persistent === true) return true;
        if (obj.strip && typeof obj.strip === "object" && !Array.isArray(obj.strip)) return true;
        return false;
    }

    /** Whole message is one JSON object (optional repair) with widget markers. */
    function extractBareUiJsonMessage(src) {
        if (src == null) return null;
        const t = String(src).trim();
        if (!t || t.charAt(0) !== "{") return null;
        var obj = parseUiFenceJson(t);
        if (!obj || !hasUiWidgetMarker(obj)) return null;
        return t; // original or reparable text; tryRenderUiCard re-parses/repairs
    }

    function tryRenderUiCard(src) {
        // Prefer tool-format path (tree + repair + envelope normalize).
        if (typeof global.renderChatUiCard === "function") {
            try {
                // Pass string through; renderChatUiCard/extractUiSchema apply fence repair.
                const html = global.renderChatUiCard(src);
                if (html) return html;
            } catch (e) { /* fall through */ }
        }
        // Fallback without tool-format.js: parse (+ light repair) then legacy flat strip.
        try {
            var obj = typeof src === "string" ? parseUiFenceJson(src) : src;
            if (!obj || typeof obj !== "object" || Array.isArray(obj)) return null;
            // Hoist runtime if model nested it under body (envelope field).
            if (obj.body && typeof obj.body === "object" && !Array.isArray(obj.body)
                && obj.runtime == null && obj.body.runtime != null) {
                obj.runtime = obj.body.runtime;
                try { delete obj.body.runtime; } catch (eDel) { obj.body.runtime = undefined; }
            }
            const ui = (obj.ui && typeof obj.ui === "object") ? obj.ui
                : (obj.cell && typeof obj.cell === "object") ? obj.cell
                : (obj.strip && typeof obj.strip === "object") ? obj.strip
                : (obj.label != null || obj.icon != null) ? obj
                : null;
            if (!ui) return null;
            const esc = escMarkdown;
            const icon = ui.icon != null ? String(ui.icon) : "🔧";
            const label = ui.label != null ? String(ui.label) : "Info";
            const path = ui.path != null ? String(ui.path) : (ui.subtitle != null ? String(ui.subtitle) : "");
            const meta = ui.meta != null ? String(ui.meta) : (ui.badge != null ? String(ui.badge) : "");
            let html = `<div class="chat-ui-card"><div class="chat-ui-card-strip">`;
            html += `<span class="tool-icon">${esc(icon)}</span><span class="tool-label">${esc(label)}</span>`;
            if (path) html += `<span class="tool-path">${esc(path)}</span>`;
            if (meta) html += `<span class="tool-meta">${esc(meta)}</span>`;
            html += `</div>`;
            if (ui.text != null && String(ui.text) !== "") {
                html += `<div class="chat-ui-card-body"><div class="tool-ui-text">${esc(String(ui.text)).replace(/\n/g, "<br>")}</div></div>`;
            }
            html += `</div>`;
            return html;
        } catch (e) {
            return null;
        }
    }

    /**
     * Parse markdown to safe HTML for chat UI.
     * @param {string} src
     * @param {object} [opts] — { plain: boolean } skip UI card detection (for reasoning).
     * @returns {string} HTML
     */
    function renderMarkdown(src, opts) {
        const text = src == null ? "" : String(src);
        const trimmed = text.trim();
        const plain = !!(opts && opts.plain);

        if (!plain) {
            // 1) Explicit ```ui / ```cell / ```json-ui (whole message, no prose).
            const fenceBody = extractPureUiFenceBody(trimmed);
            if (fenceBody != null) {
                const card = tryRenderUiCard(fenceBody);
                if (card) return card;
            }
            // 2) Whole-message bare JSON with widget markers only (not arbitrary {}).
            const bare = extractBareUiJsonMessage(trimmed);
            if (bare != null) {
                const card2 = tryRenderUiCard(bare);
                if (card2) return card2;
            }
        }

        // Mixed markdown (prose + explicit ui fences, tables, …) via marked.
        const marked = global.marked;
        if (!marked || typeof marked.parse !== "function") {
            return escMarkdown(text).replace(/\n/g, "<br>");
        }
        if (!configured) configureMarkedChat(marked);
        if (plain) plainMarkdownDepth++;
        try {
            return marked.parse(text);
        } catch (e) {
            return escMarkdown(text).replace(/\n/g, "<br>");
        } finally {
            if (plain) plainMarkdownDepth--;
        }
    }

    /**
     * Split rendered assistant HTML into segments for bubble-less card rendering.
     * Returns [{type:"html"|"card", html}] or null if no splitting needed.
     * "card" segments contain exactly one .chat-ui-card root; "html" the rest.
     */
    function splitAssistantHtml(html) {
        if (!html || html.indexOf("chat-ui-card") === -1) return null;
        const tmp = document.createElement("div");
        tmp.innerHTML = html;
        const children = Array.from(tmp.childNodes);
        // Check if there are both card and non-card nodes (ignoring whitespace-only text).
        let hasCard = false, hasOther = false;
        for (const node of children) {
            if (node.nodeType === 1 && node.classList && node.classList.contains("chat-ui-card")) {
                hasCard = true;
            } else if (node.nodeType === 1) {
                hasOther = true;
            } else if (node.nodeType === 3 && node.textContent.trim()) {
                hasOther = true;
            }
        }
        if (!hasCard) return null; // pure prose
        if (!hasOther) {
            // Keep pure cards on the same bubble-less path as mixed card messages.
            // Otherwise the stream renderer creates a card wrap, while the final
            // renderer puts the same card inside a markdown assistant bubble.
            return children
                .filter(node => node.nodeType === 1 && node.classList && node.classList.contains("chat-ui-card"))
                .map(node => ({ type: "card", html: node.outerHTML }));
        }

        // Build segments: merge consecutive non-card nodes into one "html" segment.
        const segs = [];
        let buf = [];
        const flushBuf = () => {
            if (!buf.length) return;
            const wrap = document.createElement("div");
            buf.forEach(n => wrap.appendChild(n.cloneNode(true)));
            const h = wrap.innerHTML.trim();
            if (h) segs.push({ type: "html", html: h });
            buf = [];
        };
        for (const node of children) {
            if (node.nodeType === 1 && node.classList && node.classList.contains("chat-ui-card")) {
                flushBuf();
                segs.push({ type: "card", html: node.outerHTML });
            } else {
                buf.push(node);
            }
        }
        flushBuf();
        return segs.length > 1 ? segs : null;
    }

    // Auto-configure when marked is already on the page (script order: marked → this).
    if (global.marked) configureMarkedChat(global.marked);

    global.escMarkdown = escMarkdown;
    global.renderMarkdown = renderMarkdown;
    global.configureMarkedChat = configureMarkedChat;
    global.splitAssistantHtml = splitAssistantHtml;
})(typeof window !== "undefined" ? window : globalThis);
