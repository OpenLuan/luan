-- Standalone unit checks for edit_file_plan indent-only / edge-trim semantics.
-- Run: lua tests/test_edit_file_plan_indent.lua  (from luan/ root)

return function()
local plan = assert(loadfile("edit_file_plan.lua"))()

local fails = 0
local function check(name, cond, detail)
    if cond then
        print("PASS  " .. name)
    else
        fails = fails + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

check("exact indent differs", plan.edit_lines_exact_equal("a", "  a") == false)
check("exact same indent", plan.edit_lines_exact_equal("  a", "  a") == true)
check("ws-equal still loose", plan.edit_lines_ws_equal("a", "  a") == true)

-- identical old/new → noop
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 2,
        old_content = "same\nlines",
        new_content = "same\nlines",
    }, { "same", "lines" })
    check("identical is noop", p and p.noop == true and not p.error)
end

-- Scheme A: explicit empty-line syntax is the default; false retains legacy parsing.
do
    local default_old = plan.split_edit_lines("\n", true)
    local legacy_old = plan.split_edit_lines("\n", false)
    local preserved_crlf = plan.split_edit_lines("\r\n", true)
    check("default parses LF empty line", #default_old == 1 and default_old[1] == "")
    check("false retains legacy empty-line parsing", #legacy_old == 0)
    check("default parses CRLF empty line", #preserved_crlf == 1 and preserved_crlf[1] == "")

    local p = plan.resolve_against_file({
        path = "t", from_line = 2, to_line = 2,
        old_content = "\n", new_content = "",
    }, { "head", "", "tail" })
    check("default deletes explicit empty line", p and not p.error and not p.noop
        and #p.after_lines == 0 and p.from_line == 2 and p.to_line == 2,
        p and p.strategy)
end

-- indent-only → write
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 1,
        old_content = "foo = 1",
        new_content = "    foo = 1",
    }, { "foo = 1" })
    check("indent-only not noop", p and not p.error and not p.noop, p and (p.error_payload and p.error_payload.error))
    check("indent-only after has spaces", p and p.after_lines and p.after_lines[1] == "    foo = 1", p and p.after_lines and p.after_lines[1])
end

-- edge-trim still shrinks exact equal edges
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 3,
        old_content = "head\nbody\ntail",
        new_content = "head\nbody2\ntail",
    }, { "head", "body", "tail" })
    check("edge-trim applies", p and not p.error and p.trimmed == true, p and p.strategy)
    check("edge-trim range is middle", p and p.from_line == 2 and p.to_line == 2,
        p and (tostring(p.from_line) .. "-" .. tostring(p.to_line)))
end

-- sparse sees indent-only as a delta
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 2,
        old_content = "ctx\nfoo",
        new_content = "ctx\n  foo",
    }, { "ctx", "foo" })
    check("indent delta applies", p and not p.error and not p.noop)
    check("indent delta new line", p and p.after_lines and (
        (#p.after_lines == 1 and p.after_lines[1] == "  foo")
            or (#p.after_lines == 2 and p.after_lines[2] == "  foo")
    ), p and table.concat(p.after_lines or {}, "|"))
end

-- file match still ws-equal; write rebases onto file leading indent
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 1,
        old_content = "x = 1",
        new_content = "x = 2",
    }, { "    x = 1" })
    check("file ws-match still works", p and not p.error and not p.noop, p and p.strategy)
    check("file ws-match keeps file indent", p and p.after_lines and p.after_lines[1] == "    x = 2",
        p and p.after_lines and p.after_lines[1])
end

-- Agent omits indent on single-line comment (839bca03 repro)
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 1,
        old_content = "/// old label",
        new_content = "/// new label",
    }, { "    /// old label" })
    check("omit indent exact keeps file lead",
        p and not p.error and p.after_lines and p.after_lines[1] == "    /// new label",
        p and (p.after_lines and p.after_lines[1] or (p.error_payload and p.error_payload.error)))
end

-- Relocate path: span ≠ #old, first line missing indent in old/new
do
    local file = {
        "    @objc func a() {",
        "        return x",
        "    }",
    }
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 2,
        old_content = "@objc func a() {\n        return x\n    }",
        new_content = "@objc func a() {\n        return Y\n    }",
        allow_range_anchor = true,
    }, file)
    check("omit indent relocate keeps first lead",
        p and not p.error and p.after_lines and p.after_lines[1] == "    @objc func a() {",
        p and (p.strategy .. "|" .. table.concat(p.after_lines or {}, "|")))
    check("omit indent relocate keeps body change",
        p and p.after_lines and p.after_lines[2] == "        return Y",
        p and table.concat(p.after_lines or {}, "|"))
end

-- Relative indent change when old already has some indent vs deeper file
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 1,
        old_content = "  foo",
        new_content = "    foo",
    }, { "      foo" })
    -- file lead "      ", old "  ", new "    " → deeper by 2 spaces → "        foo"
    check("relative deepen on file indent",
        p and p.after_lines and p.after_lines[1] == "        foo",
        p and p.after_lines and p.after_lines[1])
end

-- Helper: apply plan and return written line array (edge-trim may shrink after_lines).
local function written_lines(file, p)
    if not p or p.error or p.noop then return nil end
    local content = plan.apply_plan(file, p, false, true)
    if type(content) ~= "string" then return nil end
    local out = {}
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    -- apply_plan with trailing_newline may leave a final empty from the loop; drop trailing ""
    if #out > 0 and out[#out] == "" and content:sub(-1) == "\n" then
        -- keep structure: content ends with \n so last capture is ""; remove it
        out[#out] = nil
    end
    return out
end

-- 82a426c7: #new > #old, first comment omit indent (shared prefix; may edge-trim)
do
    local file = {
        "    /// VoiceOver: announce.",
        "    private func configure() {",
        "        isAccessibilityElement = true",
        "    }",
    }
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 4,
        old_content = "/// VoiceOver: announce.\n    private func configure() {\n        isAccessibilityElement = true\n    }",
        new_content = "/// VoiceOver: announce.\n    private func configure() {\n        let t = \"x\"\n        isAccessibilityElement = true\n        accessibilityLabel = t\n    }",
    }, file)
    local w = written_lines(file, p)
    check("expand keeps first comment lead",
        w and w[1] == "    /// VoiceOver: announce.",
        w and table.concat(w, "|"))
    check("expand keeps func lead",
        w and w[2] == "    private func configure() {",
        w and table.concat(w, "|"))
    check("expand keeps insert body",
        w and w[3] == "        let t = \"x\"",
        w and table.concat(w, "|"))
end

-- #new > #old, first line text changes (omit indent) — no edge-trim on line 1
do
    local file = {
        "    /// Keep the original About state machine",
        "    @ViewBuilder",
        "    private var about: some View { EmptyView() }",
    }
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 3,
        old_content = "/// Keep the original About state machine\n    @ViewBuilder\n    private var about: some View { EmptyView() }",
        new_content = "/// Loading/error keep the About chrome\n    /// extra note\n    @ViewBuilder\n    private var about: some View { EmptyView() }",
    }, file)
    local w = written_lines(file, p)
    check("expand rewrite first comment lead",
        w and w[1] == "    /// Loading/error keep the About chrome",
        w and table.concat(w, "|"))
    check("expand rewrite keeps @ViewBuilder",
        w and w[3] == "    @ViewBuilder",
        w and table.concat(w, "|"))
end

-- Unequal #new with span==#old so no edge-trim gate on span (full window rewrite)
-- Mirrors CTD: old/new first line omit indent, body expanded.
do
    local file = {
        "    /// VoiceOver: announce the full visible sentence.",
        "    private func configureAccessibility() {",
        "        isAccessibilityElement = true",
        "    }",
        "}",
    }
    -- span 1-4 == #old 4, but #new 6 → edge-trim may still shrink equal edges
    local old = "/// VoiceOver: announce the full visible sentence.\n"
        .. "    private func configureAccessibility() {\n"
        .. "        isAccessibilityElement = true\n"
        .. "    }"
    local newc = "/// VoiceOver: announce the full visible sentence.\n"
        .. "    private func configureAccessibility() {\n"
        .. "        let visibleText = \"x\"\n"
        .. "        isAccessibilityElement = true\n"
        .. "        accessibilityLabel = visibleText\n"
        .. "    }"
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 4,
        old_content = old,
        new_content = newc,
    }, file)
    local w = written_lines(file, p)
    check("ctd-like first comment keeps 4 spaces",
        w and w[1] == "    /// VoiceOver: announce the full visible sentence.",
        w and table.concat(w, "|"))
    check("ctd-like closing brace of type preserved",
        w and w[#w] == "}",
        w and table.concat(w, "|"))
end

-- span ≠ #old with shared edges: no trim, partial-window succeeds
-- (before the fix: text-only trim → strict_after_trim always failed)
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 4,
        old_content = "head\nbody\ntail",
        new_content = "head\nBODY\ntail",
        allow_range_anchor = true,
    }, { "head", "body", "tail", "x" })
    check("skewed span + shared edges applies", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
    check("skewed span keeps trailing context", p and p.after_lines
        and #p.after_lines == 4 and p.after_lines[2] == "BODY" and p.after_lines[4] == "x",
        p and table.concat(p.after_lines or {}, "|"))
    check("skewed span not trimmed", p and p.trimmed ~= true, p and tostring(p.trimmed))
end

-- span ≠ #old, pure indent delta on middle line: sparse path still works
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 4,
        old_content = "head\nfoo\ntail",
        new_content = "head\n  foo\ntail",
        allow_range_anchor = true,
    }, { "head", "foo", "tail", "x" })
    check("skewed span indent delta applies", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
end

-- stale range past EOF + shared edges: strict is skipped, EOF-clamped relocate works
do
    local p = plan.resolve_against_file({
        path = "t", from_line = 10, to_line = 12,
        old_content = "aaa\nbbb\nccc",
        new_content = "aaa\nBBB\nccc",
        allow_range_anchor = true,
    }, { "x", "aaa", "bbb", "ccc" })
    check("stale EOF range relocates", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
end

-- LCS line diff: mid-block insert must not become one whole-window replace
do
    local d = plan.build_line_diff(
        { "A", "B", "C", "D" },
        { "A", "X", "B", "C", "D" }
    )
    check("lcs insert has hunks", d and d.hunks and #d.hunks >= 3)
    local ops = {}
    for _, h in ipairs(d.hunks or {}) do ops[#ops + 1] = h.op end
    local joined = table.concat(ops, ",")
    check("lcs insert ops equal,insert,equal", joined == "equal,insert,equal", joined)
    check("lcs insert middle is one line",
        d.hunks[2] and d.hunks[2].op == "insert" and #(d.hunks[2].new_lines or {}) == 1,
        d.hunks[2] and tostring(#(d.hunks[2].new_lines or {})))
end

-- LCS: leading insert + shared body (OrgChart-style) stays fine-grained
do
    local before = {
        "ZStack {",
        "                chrome",
        "                .hidden",
        "            }",
    }
    local after = {
        "// note1",
        "// note2",
        "            ZStack {",
        "                chrome",
        "                .hidden",
        "            }",
    }
    local d = plan.build_line_diff(before, after)
    local has_big_replace = false
    local eq_lines = 0
    for _, h in ipairs(d.hunks or {}) do
        if h.op == "replace" and #(h.old_lines or {}) >= 3 then
            has_big_replace = true
        end
        if h.op == "equal" then
            eq_lines = eq_lines + #(h.old_lines or {})
        end
    end
    check("lcs leading-insert keeps shared equals", eq_lines >= 2, "eq=" .. tostring(eq_lines))
    check("lcs leading-insert no giant replace", not has_big_replace)
end

-- empty sides
do
    local d = plan.build_line_diff({}, { "only" })
    check("diff empty→one is insert", d and d.hunks and d.hunks[1] and d.hunks[1].op == "insert")
    d = plan.build_line_diff({ "only" }, {})
    check("diff one→empty is delete", d and d.hunks and d.hunks[1] and d.hunks[1].op == "delete")
end

-- Default safety gate: a short anchor must not replace a wider range implicitly.
do
    local file = {}
    for i = 1, 50 do file[i] = "line " .. i end
    local new_lines = {}
    for i = 1, 40 do new_lines[i] = "new line " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 50,
        old_content = "line 1",
        new_content = table.concat(new_lines, "\n"),
    }, file)
    check("short anchor rejects wide range by default", p and p.error == true,
        p and (p.error_payload and p.error_payload.error or p.strategy))
end

-- A short anchor must not become a partial delete of a wider range, even when
-- allow_range_anchor is explicitly enabled. This protects against truncated
-- read_file output being passed as old_content with an empty new_content.
do
    local file = {}
    for i = 1, 498 do file[i] = "line " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 78, to_line = 498,
        old_content = "line 78",
        new_content = "",
        allow_range_anchor = true,
    }, file)
    check("short anchor rejects wide delete", p and p.error == true,
        p and (p.error_payload and p.error_payload.error or p.strategy))
end

-- Anchor mode requires explicit opt-in: small old_content (1 line) + large span.
-- It replaces the entire span, NOT insert new_content leaving old lines intact.
do
    local file = {}
    for i = 1, 50 do file[i] = "line " .. i end
    local new_lines = {}
    for i = 1, 40 do new_lines[i] = "new line " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 50,
        old_content = "line 1",
        new_content = table.concat(new_lines, "\n"),
        allow_range_anchor = true,
    }, file)
    check("anchor mode full replace", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
    check("anchor mode result is new_content only",
        p and p.after_lines and #p.after_lines == 40,
        p and p.after_lines and ("#after=" .. #p.after_lines))
    check("anchor mode first line matches", p and p.after_lines and p.after_lines[1] == "new line 1",
        p and p.after_lines and p.after_lines[1])
    -- Verify the old lines are NOT preserved
    local has_old = false
    for _, l in ipairs(p and p.after_lines or {}) do
        if l:match("^line %d+$") then has_old = true; break end
    end
    check("anchor mode no old lines preserved", not has_old)
    check("anchor mode has anchor_mode flag", p and p.anchor_mode == true)
    check("anchor mode has anchor_lines", p and p.anchor_lines == 1)
end

-- Anchor mode with anchor at end of span, explicitly enabled.
do
    local file = {}
    for i = 1, 30 do file[i] = "orig " .. i end
    local new_lines = {}
    for i = 1, 25 do new_lines[i] = "replaced " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 30,
        old_content = "orig 30",  -- anchor at end
        new_content = table.concat(new_lines, "\n"),
        allow_range_anchor = true,
    }, file)
    check("anchor end full replace", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
    check("anchor end result count",
        p and p.after_lines and #p.after_lines == 25,
        p and p.after_lines and ("#after=" .. #p.after_lines))
end

-- Explicit range-anchor mode can also request a partial patch.
do
    local file = {}
    for i = 1, 30 do file[i] = "line " .. i end
    -- old_content 2 lines at start, new_content 3 lines (patch, NOT full replace)
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 30,
        old_content = "line 1\nline 2",
        new_content = "LINE 1\nLINE 2\nLINE 2b",
        allow_range_anchor = true,
    }, file)
    check("partial patch not anchor mode", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
    -- Should preserve remaining lines (partial strategy)
    check("partial patch preserves remaining",
        p and p.after_lines and #p.after_lines == 31,  -- 3 new + 28 remaining
        p and p.after_lines and ("#after=" .. #p.after_lines))
    check("partial patch strategy is partial", p and p.strategy == "partial",
        p and p.strategy)
end

-- Explicit range-anchor mode with a middle anchor remains a partial patch.
do
    local file = {}
    for i = 1, 30 do file[i] = "row " .. i end
    -- old_content matches row 15 (middle), not start/end → partial not anchor
    local new_lines = {}
    for i = 1, 28 do new_lines[i] = "new " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 30,
        old_content = "row 15",
        new_content = table.concat(new_lines, "\n"),
        allow_range_anchor = true,
    }, file)
    check("middle anchor stays partial", p and not p.error and not p.noop,
        p and (p.error_payload and p.error_payload.error or p.strategy))
    check("middle anchor strategy is partial", p and p.strategy == "partial",
        p and p.strategy)
    -- Should have: 14 lines before + 28 new + 15 lines after = 57
    check("middle anchor preserves context",
        p and p.after_lines and #p.after_lines == 57,
        p and p.after_lines and ("#after=" .. #p.after_lines))
end

-- success_payload warning field tests
do
    -- line_only strategy → warning
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 3,
        new_content = "A\nB\nC",
    }, { "x", "y", "z" })
    check("line_only has strategy", p and p.strategy == "line_only", p and p.strategy)
    local payload = plan.success_payload(p, { total_lines = 3 })
    check("line_only warning set", payload and type(payload.warning) == "string" and payload.warning:find("No old_content") ~= nil,
        payload and payload.warning)
end
do
    -- partial strategy → warning
    local file = {}
    for i = 1, 20 do file[i] = "line " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 20,
        old_content = "line 1\nline 2",
        new_content = "LINE 1\nLINE 2\nLINE 2b",
        allow_range_anchor = true,
    }, file)
    check("partial has strategy", p and p.strategy == "partial", p and p.strategy)
    local payload = plan.success_payload(p, { total_lines = 21 })
    check("partial warning set", payload and type(payload.warning) == "string" and payload.warning:find("subset") ~= nil,
        payload and payload.warning)
end
do
    -- anchor_mode → warning
    local file = {}
    for i = 1, 50 do file[i] = "line " .. i end
    local new_lines = {}
    for i = 1, 40 do new_lines[i] = "new " .. i end
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 50,
        old_content = "line 1",
        new_content = table.concat(new_lines, "\n"),
        allow_range_anchor = true,
    }, file)
    check("anchor has anchor_mode", p and p.anchor_mode == true)
    local payload = plan.success_payload(p, { total_lines = 40 })
    check("anchor warning set", payload and type(payload.warning) == "string" and payload.warning:find("Anchor") ~= nil,
        payload and payload.warning)
end
do
    -- exact (non-anchor) → NO warning
    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 3,
        old_content = "a\nb\nc",
        new_content = "A\nB\nC",
    }, { "a", "b", "c" })
    check("exact has strategy", p and p.strategy == "exact", p and p.strategy)
    local payload = plan.success_payload(p, { total_lines = 3 })
    check("exact no warning", payload and payload.warning == nil, payload and tostring(payload.warning))
end

-- tab↔space: must not silent-no-op de-indent (was: char-count shallow on TAB file)
do
    check("lead kind tab", plan.lead_ws_pure_kind("\t\t") == "tab")
    check("lead kind space", plan.lead_ws_pure_kind("    ") == "space")
    check("lead kind mixed", plan.lead_ws_pure_kind("\t    ") == "mixed")
    check("lead kind empty", plan.lead_ws_pure_kind("") == "empty")
    check("rel compat same spaces", plan.leads_relative_compatible("    ", "  ") == true)
    check("rel compat tab vs spaces", plan.leads_relative_compatible("\t", "    ") == false)
    check("rel compat mixed vs spaces", plan.leads_relative_compatible("\t    ", "    ") == false)

    -- file TAB, old 4 spaces (visual), new empty → honor new (top-level)
    local r = plan.rebase_line_indent(
        "\t} else if x {",
        "    } else if x {",
        "} else if x {")
    check("tab file space-old deindent uses new lead", r == "} else if x {", r)

    local p = plan.resolve_against_file({
        path = "t", from_line = 1, to_line = 1,
        old_content = "    } else if x {",
        new_content = "} else if x {",
    }, { "\t} else if x {" })
    check("tab/space deindent not noop",
        p and not p.error and not p.noop and p.after_lines and p.after_lines[1] == "} else if x {",
        p and (p.after_lines and p.after_lines[1] or (p.error_payload and p.error_payload.error)))

    -- file TAB+spaces, old/new both 4 spaces → ol==nl keeps file lead
    local r2 = plan.rebase_line_indent(
        "\t    fputs(err)",
        "    fputs(err)",
        "    fputs(err)")
    check("mixed file same ol/nl keeps file lead", r2 == "\t    fputs(err)", r2)

    local r3 = plan.rebase_line_indent(
        "\t    fputs(err)",
        "    fputs(err)",
        "fputs(err)")
    check("mixed file space-old empty-new uses new", r3 == "fputs(err)", r3)

    -- pure space relative deepen still works (regression)
    local r4 = plan.rebase_line_indent("      foo", "  foo", "    foo")
    check("space relative deepen still", r4 == "        foo", r4)

    -- pure tab old matches file → absolute new
    local r5 = plan.rebase_line_indent("\t} else", "\t} else", "} else")
    check("tab old matches file deindent", r5 == "} else", r5)

    -- omit indent both sides still keeps file lead on body-only change
    local r6 = plan.rebase_line_indent("\t} else if x {", "} else if x {", "} else if Y {")
    check("omit both leads body-only keeps tab", r6 == "\t} else if Y {", r6)
end

-- Inline diagnostics for long single-line anchors (expected -> actual).
do
    local prefix, suffix = string.rep("prefix ", 200), string.rep(" suffix", 200)
    local expected = prefix .. "needs to be processed" .. suffix
    local actual = prefix .. "needs binary-aware processing" .. suffix
    local error_result = plan.mismatch_error(7, 7, 7, 1, 1, {expected}, {actual})
    local detail = error_result.old_content_mismatch
    local inline = detail and detail.inline_diff
    check("long anchor has inline mismatch", inline and inline.line == 7 and inline.byte_column > #prefix)
    check("inline separates expected versus actual", inline and inline.segments[2].op == "delete"
        and inline.segments[3].op == "insert" and inline.segments[3].text:find("binary-aware", 1, true))
    check("inline collapses common context", inline and #inline.segments[1].text <= 48
        and #inline.segments[4].text <= 48
        and inline.omitted_prefix_bytes > 0 and inline.omitted_suffix_bytes > 0)
    check("inline retains legacy details", detail.expected_old_content == expected
        and detail.current_file_content == actual and detail.diff ~= nil)

    local function mismatch(a, b)
        return plan.mismatch_error(1, 1, 1, 1, 1, {a}, {b}).old_content_mismatch.inline_diff
    end
    local chinese = mismatch(string.rep("中文", 100) .. "甲" .. string.rep("尾", 100),
        string.rep("中文", 100) .. "乙" .. string.rep("尾", 100))
    check("UTF-8 inline preserves full characters", chinese
        and chinese.segments[2].text == "甲" and chinese.segments[3].text == "乙"
        and utf8.len(chinese.segments[1].text) ~= nil and utf8.len(chinese.segments[4].text) ~= nil)
    local inserted = mismatch("abc tail", "abc NEW tail")
    check("inline handles insertion", inserted and inserted.removed_bytes == 0
        and inserted.segments[2].text == "" and inserted.segments[3].text == "NEW ")
    local deleted = mismatch("abc OLD tail", "abc tail")
    check("inline handles deletion", deleted and deleted.added_bytes == 0
        and deleted.segments[2].text == "OLD " and deleted.segments[3].text == "")
    local huge = mismatch(string.rep("甲", 10000), string.rep("乙", 10000))
    check("huge inline bounded and UTF-8 safe", huge and #huge.segments[2].text <= 256
        and huge.segments[2].omitted_bytes > 0 and utf8.len(huge.segments[2].text) ~= nil
        and #huge.segments[2].text + huge.segments[2].omitted_bytes == huge.removed_bytes)
    local symbols = '[-literal-]{+literal+}…<script>"\\value'
    local collision = mismatch("A" .. symbols .. "tail", "B" .. symbols .. "tail")
    check("special markers remain literal common text", collision
        and collision.segments[4].text == symbols .. "tail"
        and collision.segments[4].omitted_bytes == 0 and collision.preview == nil)
    local changed_symbols = mismatch("X[-old-]", "Y{+new+}")
    check("special markers remain literal changed text", changed_symbols
        and changed_symbols.segments[2].text == "X[-old-]"
        and changed_symbols.segments[3].text == "Y{+new+}")
    local p = plan.resolve_against_file({path = "t", from_line = 1, to_line = 1,
        old_content = expected, new_content = "replacement"}, {actual})
    check("mismatch remains a rejected edit", p and p.error and p.error_payload.old_content_mismatch.inline_diff)
end

if fails > 0 then
    print("FAILED: " .. fails)
    return false
end
print("ALL PASS")
return true
end
