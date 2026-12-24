-- edit_file_plan.lua — pure EditRequest → EditPlan → apply helpers (no file I/O).
-- Used by agent_tools edit_file: match may be loose; write-back follows file EOL.
--
-- EditPlan fields (success):
--   path, strategy, from_line, to_line, before_lines, after_lines,
--   trimmed, trim_prefix, trim_suffix, noop, sparse_delta, delta_lines,
--   range_replacement (bool), diff, request (original args snapshot)
-- EditPlan error:
--   error = true, error_payload = table (json-ready)

local M = {}

----------------------------------------------------------------
-- Line split / compare / EOL
----------------------------------------------------------------

function M.split_edit_lines(s, preserve_empty_lines)
    s = s == nil and "" or tostring(s)
    local had_content = s ~= ""
    if s:sub(-1) == "\n" then s = s:sub(1, -2) end
    if preserve_empty_lines and s == "\r" then s = "" end
    local out = {}
    if s ~= "" then
        for line in (s .. "\n"):gmatch("([^\n]*)\n") do
            out[#out + 1] = line
        end
    elseif preserve_empty_lines and had_content then
        -- Explicit "\n"/"\r\n" represents one empty line when requested.
        out[1] = ""
    end
    return out
end

function M.join_edit_lines(arr)
    if type(arr) ~= "table" or #arr == 0 then return "" end
    return table.concat(arr, "\n")
end

function M.content_uses_crlf(content)
    return type(content) == "string" and content:find("\r\n", 1, true) ~= nil
end

-- Replacement lines only: strip trailing CR then re-apply file style.
function M.normalize_edit_write_lines(arr, crlf)
    if type(arr) ~= "table" then return arr end
    local out = {}
    for i = 1, #arr do
        local s = arr[i] == nil and "" or tostring(arr[i])
        if s:sub(-1) == "\r" then s = s:sub(1, -2) end
        if crlf then s = s .. "\r" end
        out[i] = s
    end
    return out
end

function M.trim_edit_line_ws(s)
    s = s == nil and "" or tostring(s)
    if s:sub(-1) == "\r" then s = s:sub(1, -2) end
    return (s:match("^%s*(.-)%s*$")) or ""
end

-- File↔old anchors: ignore leading/trailing whitespace (and trailing CR).
function M.edit_lines_ws_equal(a, b)
    return M.trim_edit_line_ws(a) == M.trim_edit_line_ws(b)
end

function M.edit_blocks_ws_equal(a_lines, b_lines)
    if type(a_lines) ~= "table" or type(b_lines) ~= "table" then return false end
    if #a_lines ~= #b_lines then return false end
    for i = 1, #a_lines do
        if not M.edit_lines_ws_equal(a_lines[i], b_lines[i]) then
            return false
        end
    end
    return true
end

-- old_content↔new_content (edge-trim / sparse deltas / noop): keep indentation.
-- Strip trailing CR only so LF args match CRLF-normalized lines when needed.
function M.edit_lines_exact_equal(a, b)
    a = a == nil and "" or tostring(a)
    b = b == nil and "" or tostring(b)
    if a:sub(-1) == "\r" then a = a:sub(1, -2) end
    if b:sub(-1) == "\r" then b = b:sub(1, -2) end
    return a == b
end

-- Leading indent only (spaces/tabs). Trailing CR stripped; trailing spaces stay on body.
function M.edit_line_leading_ws(s)
    s = s == nil and "" or tostring(s)
    if s:sub(-1) == "\r" then s = s:sub(1, -2) end
    return (s:match("^([ \t]*)")) or ""
end

function M.edit_line_without_leading_ws(s)
    s = s == nil and "" or tostring(s)
    if s:sub(-1) == "\r" then s = s:sub(1, -2) end
    return (s:match("^[ \t]*(.*)$")) or ""
end

-- Map new_line onto file indent using old_line as the agent anchor.
-- Match is ws-loose, but write must not silently drop file leading indent when the
-- model omits it in both old_content and new_content (common agent failure mode).
-- Rules (per line, CR-stripped):
--   * same lead(old)==lead(new) → keep file lead + new body (no indent intent change)
--   * lead differs → relative delta vs old, applied to file lead when possible;
--     if file lead == old lead, absolute new lead (indent-only edits keep working)
--   * tab↔space (or other incompatible leads): do NOT char-count shallow/deepen on
--     file lead — that silently no-ops (e.g. file TAB, old 4 spaces, new empty).
--     Honor absolute new lead instead.
function M.lead_ws_pure_kind(s)
    s = s == nil and "" or tostring(s)
    if s == "" then return "empty" end
    if s:match("^ +$") then return "space" end
    if s:match("^\t+$") then return "tab" end
    return "mixed"
end

-- Relative char-prefix adjust is safe only when file lead and old lead share a
-- pure space or pure tab kind (empty never participates in relative strip).
function M.leads_relative_compatible(fl, ol)
    if fl == ol then return true end
    local fk, ok = M.lead_ws_pure_kind(fl), M.lead_ws_pure_kind(ol)
    if fk == "space" and ok == "space" then return true end
    if fk == "tab" and ok == "tab" then return true end
    return false
end

function M.rebase_line_indent(file_line, old_line, new_line)
    local fl = M.edit_line_leading_ws(file_line)
    local ol = M.edit_line_leading_ws(old_line)
    local nl = M.edit_line_leading_ws(new_line)
    local nbody = M.edit_line_without_leading_ws(new_line)

    if ol == nl then
        return fl .. nbody
    end

    -- Intentional indent change relative to old_content.
    if fl == ol then
        return nl .. nbody
    end

    local rel_ok = M.leads_relative_compatible(fl, ol)

    if rel_ok and #nl >= #ol and nl:sub(1, #ol) == ol then
        -- new deeper than old by a pure prefix (same ws kind as file)
        return fl .. nl:sub(#ol + 1) .. nbody
    end

    if rel_ok and #ol >= #nl and ol:sub(1, #nl) == nl then
        -- new shallower: strip the extra old-prefix length from file lead
        local remove = #ol - #nl
        if remove > 0 and #fl >= remove then
            return fl:sub(1, #fl - remove) .. nbody
        end
        -- Cannot strip (remove > #fl): fall through to absolute new lead
    end

    -- Mixed / incompatible leads / failed relative shallow: honor new lead.
    -- Prefer this over keeping file lead — otherwise tab↔space de-indents become
    -- silent no-ops while edit_file still returns ok with equal hunks.
    return nl .. nbody
end

-- Rebase new_lines onto the matched file window (must be 1:1 with old_lines).
-- When #new == #old: per-line rebase.
-- When #new differs (insert/delete inside the block): shared prefix/suffix of
-- old↔new (ws-equal) rebased; 1:1 middle while both sides remain; pure inserts
-- keep agent text (usually already relatively indented). Never requires #new==#old.
function M.rebase_block_indent(file_lines, old_lines, new_lines)
    if type(file_lines) ~= "table" or type(old_lines) ~= "table" or type(new_lines) ~= "table" then
        return new_lines
    end
    -- Match window is always file↔old; without that pairing we cannot recover indent.
    if #file_lines ~= #old_lines then
        return new_lines
    end
    local n_old, n_new = #old_lines, #new_lines
    if n_old == 0 or n_new == 0 then
        return new_lines
    end

    if n_new == n_old then
        local out = {}
        for i = 1, n_new do
            out[i] = M.rebase_line_indent(file_lines[i], old_lines[i], new_lines[i])
        end
        return out
    end

    -- Unequal #new vs #old (exact/relocate still matched file to old 1:1).
    local pre = 0
    local max_pre = math.min(n_old, n_new)
    while pre < max_pre and M.edit_lines_ws_equal(old_lines[pre + 1], new_lines[pre + 1]) do
        pre = pre + 1
    end
    local suf = 0
    local max_suf = math.min(n_old - pre, n_new - pre)
    while suf < max_suf
        and M.edit_lines_ws_equal(old_lines[n_old - suf], new_lines[n_new - suf]) do
        suf = suf + 1
    end

    local out = {}
    for i = 1, pre do
        out[i] = M.rebase_line_indent(file_lines[i], old_lines[i], new_lines[i])
    end

    local mid_old = n_old - pre - suf
    local mid_new = n_new - pre - suf
    for j = 1, mid_new do
        if j <= mid_old then
            out[pre + j] = M.rebase_line_indent(
                file_lines[pre + j], old_lines[pre + j], new_lines[pre + j])
        else
            -- Inserted lines have no old/file pair; keep agent indent as written.
            out[pre + j] = new_lines[pre + j]
        end
    end

    for s = 1, suf do
        local ni = n_new - suf + s
        local oi = n_old - suf + s
        out[ni] = M.rebase_line_indent(file_lines[oi], old_lines[oi], new_lines[ni])
    end
    return out
end

----------------------------------------------------------------
-- Diff (display)
----------------------------------------------------------------

-- Cap for LCS DP cells. edit_file windows are usually small; beyond this fall
-- back to index-aligned greedy (same as pre-LCS) so huge pastes stay O(n).
local LINE_DIFF_LCS_MAX_CELLS = 250000

-- Greedy index walk (legacy). Mis-aligns on mid-block insert/indent; kept as
-- fallback when LCS would be too expensive.
local function build_line_diff_greedy(before, after)
    local hunks = {}
    local i, j = 1, 1
    local nb, na = #before, #after
    while i <= nb or j <= na do
        if i <= nb and j <= na and before[i] == after[j] then
            local run_old, run_new = {}, {}
            while i <= nb and j <= na and before[i] == after[j] do
                run_old[#run_old + 1] = before[i]
                run_new[#run_new + 1] = after[j]
                i = i + 1
                j = j + 1
            end
            hunks[#hunks + 1] = {
                op = "equal",
                old_lines = run_old,
                new_lines = run_new,
            }
        elseif i <= nb and j <= na then
            local o0, n0 = i, j
            i = i + 1
            j = j + 1
            while i <= nb and j <= na and before[i] ~= after[j] do
                i = i + 1
                j = j + 1
            end
            local old_l, new_l = {}, {}
            for k = o0, i - 1 do old_l[#old_l + 1] = before[k] end
            for k = n0, j - 1 do new_l[#new_l + 1] = after[k] end
            local op = "replace"
            if #old_l == 0 then op = "insert"
            elseif #new_l == 0 then op = "delete"
            end
            hunks[#hunks + 1] = { op = op, old_lines = old_l, new_lines = new_l }
        elseif i <= nb then
            local old_l = {}
            while i <= nb do
                old_l[#old_l + 1] = before[i]
                i = i + 1
            end
            hunks[#hunks + 1] = { op = "delete", old_lines = old_l, new_lines = {} }
        else
            local new_l = {}
            while j <= na do
                new_l[#new_l + 1] = after[j]
                j = j + 1
            end
            hunks[#hunks + 1] = { op = "insert", old_lines = {}, new_lines = new_l }
        end
    end
    return hunks
end

-- LCS line ops → merged hunks (equal | delete | insert | replace).
-- Aligns shared lines so mid-block inserts are not one giant replace.
local function build_line_diff_lcs(before, after)
    local nb, na = #before, #after
    -- dp[i][j] = LCS length of before[1..i], after[1..j]; 0-based row/col 0.
    local dp = {}
    for i = 0, nb do
        dp[i] = {}
        for j = 0, na do
            dp[i][j] = 0
        end
    end
    for i = 1, nb do
        local bi = before[i]
        local dpi, dpim = dp[i], dp[i - 1]
        for j = 1, na do
            if bi == after[j] then
                dpi[j] = dpim[j - 1] + 1
            else
                local a, b = dpim[j], dpi[j - 1]
                dpi[j] = (a >= b) and a or b
            end
        end
    end

    -- Backtrack → reverse per-line ops, then reverse to forward order.
    local rev = {}
    local i, j = nb, na
    while i > 0 or j > 0 do
        if i > 0 and j > 0 and before[i] == after[j] then
            rev[#rev + 1] = { op = "equal", old = before[i], neu = after[j] }
            i = i - 1
            j = j - 1
        elseif j > 0 and (i == 0 or dp[i][j - 1] >= dp[i - 1][j]) then
            rev[#rev + 1] = { op = "insert", neu = after[j] }
            j = j - 1
        else
            rev[#rev + 1] = { op = "delete", old = before[i] }
            i = i - 1
        end
    end

    local hunks = {}
    for k = #rev, 1, -1 do
        local o = rev[k]
        local last = hunks[#hunks]
        if o.op == "equal" then
            if last and last.op == "equal" then
                last.old_lines[#last.old_lines + 1] = o.old
                last.new_lines[#last.new_lines + 1] = o.neu
            else
                hunks[#hunks + 1] = {
                    op = "equal",
                    old_lines = { o.old },
                    new_lines = { o.neu },
                }
            end
        elseif o.op == "insert" then
            if last and (last.op == "insert" or last.op == "replace") then
                last.new_lines[#last.new_lines + 1] = o.neu
            elseif last and last.op == "delete" then
                -- Adjacent delete+insert → single replace (LCS substitution).
                last.op = "replace"
                last.new_lines = { o.neu }
            else
                hunks[#hunks + 1] = {
                    op = "insert",
                    old_lines = {},
                    new_lines = { o.neu },
                }
            end
        else -- delete
            if last and (last.op == "delete" or last.op == "replace") then
                last.old_lines[#last.old_lines + 1] = o.old
            else
                hunks[#hunks + 1] = {
                    op = "delete",
                    old_lines = { o.old },
                    new_lines = {},
                }
            end
        end
    end
    return hunks
end

-- Line-oriented hunks between two line arrays (exact string compare on raw lines).
-- op: equal | delete | insert | replace
-- Prefer LCS so UI can highlight real line edits (not whole-window replace).
function M.build_line_diff(before, after)
    before = type(before) == "table" and before or {}
    after = type(after) == "table" and after or {}
    local nb, na = #before, #after
    local hunks
    if nb == 0 and na == 0 then
        hunks = {}
    elseif nb == 0 or na == 0 or (nb * na > LINE_DIFF_LCS_MAX_CELLS) then
        hunks = build_line_diff_greedy(before, after)
    else
        hunks = build_line_diff_lcs(before, after)
    end
    return { hunks = hunks, before_count = nb, after_count = na }
end

----------------------------------------------------------------
-- Edge-trim: old↔new exact after CR strip (indent-only edits apply).
----------------------------------------------------------------

function M.trim_edit_unchanged_edges(from, to, exp_lines, new_lines)
    local meta = { trimmed = false, noop = false, prefix = 0, suffix = 0 }
    if type(exp_lines) ~= "table" then exp_lines = {} end
    if type(new_lines) ~= "table" then new_lines = {} end
    local n_old, n_new = #exp_lines, #new_lines
    if n_old == 0 and n_new == 0 then
        meta.noop = true
        return from, to, exp_lines, new_lines, meta
    end

    local prefix = 0
    local max_pre = math.min(n_old, n_new)
    while prefix < max_pre and M.edit_lines_exact_equal(exp_lines[prefix + 1], new_lines[prefix + 1]) do
        prefix = prefix + 1
    end

    if prefix == n_old and prefix == n_new then
        meta.trimmed = true
        meta.noop = true
        meta.prefix = prefix
        return from, to, {}, {}, meta
    end

    local suffix = 0
    local max_suf = math.min(n_old - prefix, n_new - prefix)
    while suffix < max_suf
        and M.edit_lines_exact_equal(exp_lines[n_old - suffix], new_lines[n_new - suffix]) do
        suffix = suffix + 1
    end

    if prefix == 0 and suffix == 0 then
        return from, to, exp_lines, new_lines, meta
    end

    local rem_old = n_old - prefix - suffix
    local rem_new = n_new - prefix - suffix
    if rem_old <= 0 then
        -- Pure insert (rem_new > 0): inclusive from..to cannot express a
        -- zero-width edit. rem_new <= 0 here is unreachable (full equality
        -- is caught by the early-noop branch above).
        return from, to, exp_lines, new_lines, meta
    end

    -- Trim only when the caller's span matches #old. Otherwise the trimmed
    -- text cannot be re-anchored to from..to: strict-after-trim would always
    -- fail while partial/relocate can still succeed on the full block.
    if not (type(from) == "number" and type(to) == "number"
        and to - from + 1 == n_old) then
        return from, to, exp_lines, new_lines, meta
    end

    local exp2, new2 = {}, {}
    for i = prefix + 1, n_old - suffix do
        exp2[#exp2 + 1] = exp_lines[i]
    end
    for i = prefix + 1, n_new - suffix do
        new2[#new2 + 1] = new_lines[i]
    end

    meta.trimmed = true
    meta.prefix = prefix
    meta.suffix = suffix
    return from + prefix, to - suffix, exp2, new2, meta
end

----------------------------------------------------------------
-- Content-search radius (relocate / sparse)
----------------------------------------------------------------

-- How far outside the caller's from..to may content search look, by #old lines.
-- Shorter old → tighter band (less jump risk). nil radius = whole file.
--   1 line  → ±50
--   2 lines → ±100
--   3–4     → ±200
--   5+      → full file (enough context to trust uniqueness)
function M.relocate_search_radius(old_count)
    local n = tonumber(old_count) or 0
    if n <= 0 then return 0 end
    if n == 1 then return 50 end
    if n == 2 then return 100 end
    if n <= 4 then return 200 end
    return nil
end

-- Inclusive start indices si for a block of n_old lines that may intersect
-- the expanded window [from - R, to + R]. nil R → full file.
-- Returns si_lo, si_hi, radius (radius nil means full), or nil if empty.
-- When from/to lie past EOF (stale line numbers), clamp the anchor into the
-- file so ±R still searches near the end rather than an empty band.
function M.content_search_si_bounds(n_lines, from, to, n_old)
    n_old = tonumber(n_old) or 0
    if n_old < 1 or type(n_lines) ~= "number" or n_lines < 1 then return nil end
    local max_si = n_lines - n_old + 1
    if max_si < 1 then return nil end
    local R = M.relocate_search_radius(n_old)
    if R == nil then
        return 1, max_si, nil
    end
    from = tonumber(from) or 1
    to = tonumber(to) or from
    if to < from then to = from end
    if from > n_lines then from = n_lines end
    if to > n_lines then to = n_lines end
    if from < 1 then from = 1 end
    if to < from then to = from end
    -- Block [si, si+n_old-1] intersects [from-R, to+R]
    local win_lo = from - R
    local win_hi = to + R
    local si_lo = math.max(1, win_lo - n_old + 1)
    local si_hi = math.min(max_si, win_hi)
    if si_lo > si_hi then return nil end
    return si_lo, si_hi, R
end

----------------------------------------------------------------
-- Sparse delta
----------------------------------------------------------------

function M.try_sparse_delta_edit(lines, from, to, exp_lines, new_lines_arr)
    if #exp_lines == 0 or #exp_lines ~= #new_lines_arr then
        return nil
    end
    local deltas = {}
    for i = 1, #exp_lines do
        -- Exact: indent-only changes are real deltas (file match still uses ws-equal).
        if not M.edit_lines_exact_equal(exp_lines[i], new_lines_arr[i]) then
            deltas[#deltas + 1] = { i = i, old = exp_lines[i], new = new_lines_arr[i] }
        end
    end
    if #deltas == 0 or #exp_lines > #lines then
        return nil
    end
    local n = #exp_lines

    local function window_ok(si)
        for _, d in ipairs(deltas) do
            if not M.edit_lines_ws_equal(lines[si + d.i - 1], d.old) then
                return false
            end
        end
        return true
    end

    local function build_replacement(si)
        local out = {}
        local new_at = {}
        for _, d in ipairs(deltas) do
            new_at[d.i] = d.new
        end
        for i = 1, n do
            if new_at[i] ~= nil then
                -- Rebase agent new onto file indent (same rules as exact/relocate).
                out[i] = M.rebase_line_indent(lines[si + i - 1], exp_lines[i], new_at[i])
            else
                out[i] = lines[si + i - 1]
            end
        end
        return out
    end

    local function pick(si)
        return si, si + n - 1, build_replacement(si), #deltas
    end

    if from >= 1 and to - from + 1 == n and to <= #lines and window_ok(from) then
        return pick(from)
    end

    local si_lo, si_hi = M.content_search_si_bounds(#lines, from, to, n)
    if not si_lo then
        return nil
    end

    local matches = {}
    for si = si_lo, si_hi do
        if window_ok(si) then
            matches[#matches + 1] = si
        end
    end
    if #matches == 0 then
        return nil
    end
    if #matches == 1 then
        return pick(matches[1])
    end

    local in_range = {}
    for _, si in ipairs(matches) do
        local ei = si + n - 1
        if not (ei < from or si > to) then
            in_range[#in_range + 1] = si
        end
    end
    if #in_range == 1 then
        return pick(in_range[1])
    end
    return nil, "ambiguous", #in_range > 1 and in_range or matches
end

----------------------------------------------------------------
-- Errors
----------------------------------------------------------------

-- Keep diagnostics linear in line length and never split UTF-8 code points.
local function continuation_byte(value)
    return value and value >= 128 and value < 192
end

local function clipped_fragment(value, limit)
    if #value <= limit then return value, 0 end
    local last = limit
    while last > 0 and continuation_byte(value:byte(last + 1)) do last = last - 1 end
    return value:sub(1, last), #value - last
end

local function inline_mismatch(expected, actual, line)
    if type(expected) ~= "string" or type(actual) ~= "string" or expected == actual then return nil end
    local prefix, shortest = 0, math.min(#expected, #actual)
    while prefix < shortest and expected:byte(prefix + 1) == actual:byte(prefix + 1) do
        prefix = prefix + 1
    end
    while prefix > 0 and (continuation_byte(expected:byte(prefix + 1))
        or continuation_byte(actual:byte(prefix + 1))) do prefix = prefix - 1 end
    local suffix = 0
    while suffix < shortest - prefix
        and expected:byte(#expected - suffix) == actual:byte(#actual - suffix) do
        suffix = suffix + 1
    end
    while suffix > 0 and (continuation_byte(expected:byte(#expected - suffix + 1))
        or continuation_byte(actual:byte(#actual - suffix + 1))) do suffix = suffix - 1 end
    local context_start = math.max(1, prefix - 48 + 1)
    while context_start <= prefix and continuation_byte(expected:byte(context_start)) do
        context_start = context_start + 1
    end
    local left = expected:sub(context_start, prefix)
    local right, omitted_right = clipped_fragment(expected:sub(#expected - suffix + 1), 48)
    local removed = expected:sub(prefix + 1, #expected - suffix)
    local added = actual:sub(prefix + 1, #actual - suffix)
    local removed_text, omitted_removed = clipped_fragment(removed, 256)
    local added_text, omitted_added = clipped_fragment(added, 256)
    return {
        line = line, byte_column = prefix + 1,
        expected_bytes = #expected, actual_bytes = #actual,
        removed_bytes = #removed, added_bytes = #added,
        omitted_prefix_bytes = context_start - 1,
        omitted_suffix_bytes = omitted_right,
        segments = {
            {op = "equal", text = left, omitted_before_bytes = context_start - 1, omitted_bytes = 0},
            {op = "delete", text = removed_text, omitted_bytes = omitted_removed},
            {op = "insert", text = added_text, omitted_bytes = omitted_added},
            {op = "equal", text = right, omitted_bytes = omitted_right},
        },
    }
end

local function mismatch_diff(expected_lines, actual_lines, diff_line, from)
    local context = 2
    local expected = type(expected_lines) == "table" and expected_lines or {}
    local actual = type(actual_lines) == "table" and actual_lines or {}
    local index = diff_line and math.max(1, diff_line - from + 1) or 1
    local first = math.max(1, index - context)
    local last = math.max(index + context, first)
    local expected_window = {}
    local actual_window = {}
    for i = first, math.min(last, #expected) do expected_window[#expected_window + 1] = expected[i] end
    for i = first, math.min(last, #actual) do actual_window[#actual_window + 1] = actual[i] end
    return {
        inline_diff = inline_mismatch(expected[index], actual[index], diff_line or from),
        expected_old_content = table.concat(expected_window, "\n"),
        current_file_content = table.concat(actual_window, "\n"),
        diff = M.build_line_diff(expected_window, actual_window),
    }
end

function M.mismatch_error(from, to, diff_line, exp_count, actual_count, expected_values, actual_values)
    local hint = string.format(
        "old_content does not match the file at lines %d-%d",
        from, to
    )
    if diff_line then
        hint = hint .. string.format(" (first mismatch at line %d)", diff_line)
    end
    hint = hint .. ". Re-read the file (read_file) and retry with the current contents."
    return {
        error = hint,
        expected_lines = exp_count,
        actual_lines = actual_count,
        diff_at = diff_line,
        old_content_mismatch = mismatch_diff(expected_values, actual_values, diff_line, from),
    }
end

local function err_plan(payload)
    return { error = true, error_payload = payload }
end

----------------------------------------------------------------
-- Resolve against file lines (no IO)
----------------------------------------------------------------

-- args: edit_file arguments (path, from_line, to_line, old_content?, new_content?)
-- lines: file line array (may contain trailing \r on CRLF files)
-- Returns success plan, or error plan {error=true, error_payload=...}
function M.resolve_against_file(args, lines)
    if type(args) ~= "table" or type(lines) ~= "table" then
        return err_plan({ error = "invalid resolve args" })
    end
    local from = tonumber(args.from_line)
    local to = tonumber(args.to_line)
    if not from or not to then
        return err_plan({ error = "from_line and to_line are required" })
    end
    if from < 1 then
        return err_plan({ error = "invalid from_line: must be >= 1" })
    end
    if from > to then
        return err_plan({ error = "invalid range: from_line must be <= to_line" })
    end

    local path = args.path
    local req_from, req_to = from, to

    if from > #lines then
        if not args.old_content then
            return err_plan({
                error = "from_line " .. from .. " out of range (file has " .. #lines .. " lines)",
            })
        end
    elseif to > #lines then
        to = #lines
    end

    -- No old_content: line-only replace (from > #lines already rejected above)
    if not args.old_content then
        local before = {}
        for i = from, to do before[#before + 1] = lines[i] end
        local after = M.split_edit_lines(args.new_content or "")
        local plan = {
            stage = "resolved",
            path = path,
            strategy = "line_only",
            from_line = from,
            to_line = to,
            before_lines = before,
            after_lines = after,
            range_replacement = false,
            request = { from_line = req_from, to_line = req_to },
        }
        plan.diff = M.build_line_diff(before, after)
        return plan
    end

    -- Scheme A: explicit empty-line syntax is preserved by default. Callers can
    -- pass false temporarily to retain the legacy empty-content interpretation.
    local preserve_empty_lines = args.preserve_empty_lines ~= false
    local exp_lines = M.split_edit_lines(args.old_content, preserve_empty_lines)
    local nc_lines = M.split_edit_lines(args.new_content or "", preserve_empty_lines)
    local requested_span = req_to - req_from + 1
    if args.allow_range_anchor ~= true and #exp_lines ~= requested_span then
        return err_plan({
            error = string.format(
                "old_content has %d lines but requested range is %d lines (%d-%d). " ..
                "Provide matching context or set allow_range_anchor=true explicitly.",
                #exp_lines, requested_span, req_from, req_to),
            expected_lines = #exp_lines,
            requested_lines = requested_span,
            requested_from = req_from,
            requested_to = req_to,
        })
    end
    -- A short anchor must never be used as a partial delete. This is especially
    -- dangerous when truncated read_file output supplies only the first line
    -- of a large requested range and new_content is empty: deleting just the
    -- anchor line would silently accept an incomplete edit request.
    if args.allow_range_anchor == true and #exp_lines < requested_span and #nc_lines == 0 then
        return err_plan({
            error = string.format(
                "short old_content cannot delete a wider range (%d lines for %d-%d). " ..
                "Provide the complete old_content or omit old_content for an explicit line-range delete.",
                #exp_lines, req_from, req_to),
            expected_lines = #exp_lines,
            requested_lines = requested_span,
            requested_from = req_from,
            requested_to = req_to,
        })
    end
    local trim_meta
    from, to, exp_lines, nc_lines, trim_meta =
        M.trim_edit_unchanged_edges(from, to, exp_lines, nc_lines)

    if trim_meta and trim_meta.noop then
        local plan = {
            stage = "resolved",
            path = path,
            strategy = "noop",
            from_line = from,
            to_line = to,
            before_lines = {},
            after_lines = {},
            noop = true,
            trimmed = true,
            trim_prefix = trim_meta.prefix,
            trim_suffix = trim_meta.suffix,
            range_replacement = false,
            request = { from_line = req_from, to_line = req_to },
        }
        plan.diff = M.build_line_diff({}, {})
        return plan
    end

    local actual_lines = {}
    if from <= #lines then
        local to_clamped = math.min(to, #lines)
        for i = from, to_clamped do actual_lines[#actual_lines + 1] = lines[i] end
    end
    local actual = table.concat(actual_lines, "\n")
    local exp_count = #exp_lines

    local function first_ws_diff_line()
        local diff_line = nil
        for i = 1, math.max(#exp_lines, #actual_lines) do
            if not M.edit_lines_ws_equal(exp_lines[i] or "", actual_lines[i] or "") then
                diff_line = from + i - 1
                break
            end
        end
        if not diff_line and #exp_lines ~= #actual_lines then
            diff_line = from + math.min(#exp_lines, #actual_lines)
        end
        return diff_line
    end

    local function ok_plan(strategy, from_r, to_r, after, extra)
        local before = {}
        for i = from_r, to_r do
            if lines[i] ~= nil then before[#before + 1] = lines[i] end
        end
        -- When after replaces a different span length, before is still the window being replaced
        local plan = {
            stage = "resolved",
            path = path,
            strategy = strategy,
            from_line = from_r,
            to_line = to_r,
            before_lines = before,
            after_lines = after,
            trimmed = trim_meta and trim_meta.trimmed or false,
            trim_prefix = trim_meta and trim_meta.prefix or 0,
            trim_suffix = trim_meta and trim_meta.suffix or 0,
            range_replacement = extra and extra.range_replacement or false,
            sparse_delta = extra and extra.sparse_delta or false,
            delta_lines = extra and extra.delta_lines or nil,
            search_radius = extra and extra.search_radius or nil,
            anchor_mode = extra and extra.anchor_mode or nil,
            anchor_lines = extra and extra.anchor_lines or nil,
            request = { from_line = req_from, to_line = req_to },
        }
        plan.diff = M.build_line_diff(before, after)
        return plan
    end

    -- Exact block match at from..to
    if M.edit_blocks_ws_equal(actual_lines, exp_lines) then
        local after = M.rebase_block_indent(actual_lines, exp_lines, nc_lines)
        return ok_plan("exact", from, to, after, { range_replacement = false })
    end

    -- Strict only when the trimmed window still exists in the file. A range
    -- fully past EOF (stale line numbers) has an empty window — strict would
    -- always fail there; let the EOF-clamped relocate band handle it.
    local strict_line_match = trim_meta and trim_meta.trimmed and from <= #lines
    if strict_line_match then
        local payload = M.mismatch_error(
            from, to, first_ws_diff_line(), exp_count, #actual_lines, exp_lines, actual_lines)
        payload.strict_after_trim = true
        return err_plan(payload)
    end

    -- 1) Partial window: unique whole-line block inside from..to
    local sub_count = 0
    local sub_start = nil
    local sub_chunk = nil
    if exp_count > 0 and exp_count <= #actual_lines then
        for si = 1, #actual_lines - exp_count + 1 do
            local chunk = {}
            for i = si, si + exp_count - 1 do
                chunk[#chunk + 1] = actual_lines[i]
            end
            if M.edit_blocks_ws_equal(chunk, exp_lines) then
                sub_count = sub_count + 1
                if sub_count == 1 then
                    sub_start = si
                    sub_chunk = chunk
                else
                    break
                end
            end
        end
    end
    if sub_count == 1 and sub_start then
        -- When old_content is a small anchor (covers less than 1/3 of the span)
        -- AND new_content is roughly span-sized (intent is full replacement),
        -- AND the anchor matches at the very start or end of the span:
        -- treat old_content as a validation anchor for a full-span replacement —
        -- do NOT preserve the unmatched lines. This handles the common pattern:
        -- "replace lines 1-200, here's line 1 as proof, new_content is the full file."
        local span_len = #actual_lines
        local anchor_mode = (exp_count * 3 < span_len)
            and (#nc_lines * 2 >= span_len)
            and (sub_start == 1 or sub_start + exp_count - 1 == span_len)
        if anchor_mode then
            local after = M.rebase_block_indent(sub_chunk, exp_lines, nc_lines)
            return ok_plan("exact", from, to, after, {
                range_replacement = false,
                anchor_mode = true,
                anchor_lines = exp_count,
            })
        end
        local rebased = M.rebase_block_indent(sub_chunk, exp_lines, nc_lines)
        local out_lines = {}
        for i = 1, sub_start - 1 do
            out_lines[#out_lines + 1] = actual_lines[i]
        end
        for _, line in ipairs(rebased) do
            out_lines[#out_lines + 1] = line
        end
        for i = sub_start + exp_count, #actual_lines do
            out_lines[#out_lines + 1] = actual_lines[i]
        end
        -- Window stays from..to; replacement is full window buffer
        return ok_plan("partial", from, to, out_lines, { range_replacement = true })
    elseif sub_count > 1 then
        return err_plan({
            error = "old_content is not unique within lines " .. from .. "-" .. to
                .. ": found " .. sub_count .. " whole-line matches. Provide more context to disambiguate.",
            match_count = sub_count,
        })
    end

    -- 2) Relocate within radius band (by #old); full file only when radius is nil
    local match_starts = {}
    local search_radius = nil
    local si_lo, si_hi, R = M.content_search_si_bounds(#lines, from, to, exp_count)
    search_radius = R
    if si_lo and exp_count > 0 then
        for si = si_lo, si_hi do
            local chunk = {}
            for i = si, si + exp_count - 1 do chunk[#chunk + 1] = lines[i] end
            if M.edit_blocks_ws_equal(chunk, exp_lines) then
                match_starts[#match_starts + 1] = si
            end
        end
    end
    if #match_starts == 1 then
        from = match_starts[1]
        to = match_starts[1] + exp_count - 1
        local chunk = {}
        for i = from, to do chunk[#chunk + 1] = lines[i] end
        local after = M.rebase_block_indent(chunk, exp_lines, nc_lines)
        return ok_plan("relocate", from, to, after, {
            range_replacement = false,
            search_radius = search_radius,
        })
    elseif #match_starts > 1 then
        local in_range = {}
        for _, si in ipairs(match_starts) do
            local ei = si + exp_count - 1
            if not (ei < from or si > to) then
                in_range[#in_range + 1] = si
            end
        end
        if #in_range == 1 then
            from = in_range[1]
            to = in_range[1] + exp_count - 1
            local chunk = {}
            for i = from, to do chunk[#chunk + 1] = lines[i] end
            local after = M.rebase_block_indent(chunk, exp_lines, nc_lines)
            return ok_plan("relocate", from, to, after, {
                range_replacement = false,
                search_radius = search_radius,
            })
        elseif #in_range > 1 then
            return err_plan({
                error = "old_content is not unique within lines " .. from .. "-" .. to
                    .. ": found " .. #in_range .. " exact matches in that range. Provide more context to disambiguate.",
                match_count = #in_range,
                match_starts = in_range,
            })
        else
            local band = search_radius
                and ("within ±" .. search_radius .. " lines of the requested range")
                or "in the file"
            return err_plan({
                error = "old_content is not unique " .. band .. ": found " .. #match_starts
                    .. " matches (none overlapping lines " .. from .. "-" .. to
                    .. "). Narrow the range or provide more context.",
                match_count = #match_starts,
                match_starts = match_starts,
                search_radius = search_radius,
            })
        end
    end

    -- 3) Sparse delta (same search band as relocate)
    local sfrom, a2, a3, a4 = M.try_sparse_delta_edit(lines, from, to, exp_lines, nc_lines)
    if sfrom then
        return ok_plan("sparse", sfrom, a2, a3, {
            range_replacement = true,
            sparse_delta = true,
            delta_lines = a4,
            search_radius = search_radius,
        })
    elseif a2 == "ambiguous" then
        local starts = a3
        return err_plan({
            error = "sparse delta match is not unique: found " .. #starts
                .. " windows where changed lines match. Narrow from_line/to_line or provide more unique context.",
            match_count = #starts,
            match_starts = starts,
            search_radius = search_radius,
        })
    end

    local payload = M.mismatch_error(
        from, to, first_ws_diff_line(), exp_count, #actual_lines, exp_lines, actual_lines)
    if search_radius ~= nil then
        payload.search_radius = search_radius
        payload.search_note = "content search was limited to ±" .. search_radius
            .. " lines of from_line/to_line (based on old_content line count); re-read or add more context lines"
    end
    return err_plan(payload)
end

----------------------------------------------------------------
-- Apply plan to line array → full file content string
----------------------------------------------------------------

function M.apply_plan(lines, plan, file_crlf, trailing_newline)
    if type(plan) ~= "table" or plan.error or plan.noop then
        return nil, "noop_or_error"
    end
    local from = plan.from_line
    local to = plan.to_line
    if type(from) ~= "number" or from > #lines then
        return nil, "from_line " .. tostring(from) .. " out of range (file has "
            .. #lines .. " lines); content search could not relocate the edit"
    end
    local new_lines = M.normalize_edit_write_lines(plan.after_lines or {}, file_crlf)
    local result = {}
    for i = 1, from - 1 do result[#result + 1] = lines[i] end
    for _, line in ipairs(new_lines) do result[#result + 1] = line end
    for i = to + 1, #lines do result[#result + 1] = lines[i] end
    local content = table.concat(result, "\n")
    if trailing_newline and content ~= "" then
        content = content .. "\n"
    end
    local written_to = from + #new_lines - 1
    if #new_lines == 0 then written_to = to end
    return content, {
        new_lines = new_lines,
        result_lines = result,
        written_from = from,
        written_to = written_to,
        replaced_count = to - from + 1,
        total_lines = #result,
    }
end

----------------------------------------------------------------
-- Success payload (JSON tool result)
----------------------------------------------------------------

-- Compact diff for JSON tool results (no nested empty tables).
function M.diff_for_json(diff)
    if type(diff) ~= "table" then return nil end
    local out = {
        before_count = tonumber(diff.before_count) or 0,
        after_count = tonumber(diff.after_count) or 0,
    }
    local hunks_in = diff.hunks
    if type(hunks_in) == "table" and #hunks_in > 0 then
        local hunks = {}
        for i = 1, #hunks_in do
            local h = hunks_in[i]
            if type(h) == "table" then
                hunks[#hunks + 1] = {
                    op = h.op or "replace",
                    old_text = M.join_edit_lines(h.old_lines or {}),
                    new_text = M.join_edit_lines(h.new_lines or {}),
                    old_count = type(h.old_lines) == "table" and #h.old_lines or 0,
                    new_count = type(h.new_lines) == "table" and #h.new_lines or 0,
                }
            end
        end
        if #hunks > 0 then out.hunks = hunks end
    end
    return out
end

function M.success_payload(plan, apply_meta)
    if type(plan) ~= "table" then return nil end
    local jdiff = M.diff_for_json(plan.diff)
    if plan.noop then
        local payload = {
            path = plan.path,
            from_line = plan.from_line,
            to_line = plan.to_line,
            noop = true,
            trimmed = true,
            strategy = "noop",
        }
        if apply_meta and apply_meta.total_lines then
            payload.total_lines = apply_meta.total_lines
        end
        if plan.trim_prefix then payload.trim_prefix = plan.trim_prefix end
        if plan.trim_suffix then payload.trim_suffix = plan.trim_suffix end
        if jdiff then payload.diff = jdiff end
        return payload
    end
    local meta = apply_meta or {}
    local payload = {
        path = plan.path,
        from_line = meta.written_from or plan.from_line,
        to_line = meta.written_to or plan.to_line,
        strategy = plan.strategy,
    }
    if meta.total_lines then payload.total_lines = meta.total_lines end
    if jdiff then payload.diff = jdiff end
    if meta.new_lines and #meta.new_lines == 0 then
        payload.deleted = true
    end
    if plan.sparse_delta then
        payload.sparse_delta = true
        payload.delta_lines = plan.delta_lines
    end
    if plan.trimmed then
        payload.trimmed = true
        payload.trim_prefix = plan.trim_prefix
        payload.trim_suffix = plan.trim_suffix
    end
    if plan.search_radius ~= nil then
        payload.search_radius = plan.search_radius
    end
    -- Warning for non-strict match strategies (helps user spot risky edits).
    local req = plan.request
    local req_from = req and tonumber(req.from_line) or nil
    local req_to = req and tonumber(req.to_line) or nil
    local applied_from = payload.from_line
    local applied_to = payload.to_line
    if plan.strategy == "relocate" then
        if req_from then
            payload.request_from_line = req_from
            payload.request_to_line = req_to or req_from
        end
        payload.warning = string.format(
            "Relocated edit: requested lines %s-%s, applied at %s-%s (unique old_content match in search band).",
            tostring(req_from or "?"),
            tostring(req_to or req_from or "?"),
            tostring(applied_from),
            tostring(applied_to)
        )
    elseif plan.strategy == "sparse" then
        if req_from and (req_from ~= applied_from or (req_to ~= nil and req_to ~= applied_to)) then
            payload.request_from_line = req_from
            payload.request_to_line = req_to or req_from
        end
        payload.warning = string.format(
            "Sparse delta applied at lines %s-%s; only matching context lines verified.",
            tostring(applied_from),
            tostring(applied_to)
        )
    elseif plan.strategy == "line_only" then
        payload.warning = "No old_content verification; replaced by line range only."
    elseif plan.strategy == "partial" then
        payload.warning = "old_content matched a subset of the span; surrounding lines preserved."
    elseif plan.anchor_mode then
        payload.warning = string.format(
            "Anchor-only verification (%d/%d lines matched); full span replaced.",
            plan.anchor_lines or 0,
            (plan.to_line or 0) - (plan.from_line or 0) + 1
        )
    end
    return payload
end

return M
