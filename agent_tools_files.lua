-- agent_tools_files.lua: list_files / find / read_file / edit_file / create_* /
-- delete_file / get_logs / grep (split from agent_tools.execute_tool).

local json = require "fan.json"
local lfs = require "lfs"
local fan = require "fan"
local file_scan = require "file_scan"
local edit_file_plan = require "edit_file_plan"
local config_utils = require "config_utils"
local utf8u = require "utf8_util"
local is_valid_utf8 = utf8u.is_valid_utf8

local fs = require "fs_utils"
local ensure_dir = fs.ensure_dir
local ensure_parent_dirs = fs.ensure_parent_dirs

local svc_utils = require "service_utils"
local get_site_routes_service = svc_utils.get_site_routes_service

local fs_util = require "agent_tools_fs_util"
local resolve_tool_path = fs_util.resolve_tool_path
local is_trash_path = fs_util.is_trash_path
local notify_file_change = fs_util.notify_file_change
local edit_stale_key = fs_util.edit_stale_key
local ai_skills = require "ai_skills"

local M = {}

local function normalize_delete_path(path)
    if type(path) ~= "string" then return path end
    local absolute = path:sub(1, 1) == "/"
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 then parts[#parts] = nil end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    local normalized = table.concat(parts, "/")
    if absolute then return "/" .. normalized end
    return normalized
end

local function recycle_name(path, recycle_dir)
    local name = path:match("([^/]+)$") or "item"
    local base, ext = name:match("^(.+)(%.[^.]+)$")
    if not base then base, ext = name, "" end
    local candidate = recycle_dir .. "/" .. base .. ext
    local index = 1
    while lfs.attributes(candidate) or lfs.symlinkattributes(candidate) do
        candidate = recycle_dir .. "/" .. base .. "_" .. index .. ext
        index = index + 1
    end
    return candidate
end

local MAX_LOG_COUNT = 100
local MAX_LIST_FILES_ENTRIES = 500

-- Native scanner mechanism is generic; policy lives here so directory defaults
-- and per-site additions do not require rebuilding C code.
local DEFAULT_SCAN_SKIP_DIRS = {
    ".git", ".svn", ".hg", "node_modules", "vendor", "dist", "build",
    "coverage", "target", "__pycache__", ".venv", "venv", ".tox",
    ".next", ".nuxt", ".cache", ".turbo", ".parcel-cache",
    "conversations_history", "tmp",
}

local function scan_skip_dirs(base)
    local out, seen = {}, {}
    local function add(name)
        if type(name) ~= "string" then return end
        name = name:match("^%s*(.-)%s*$")
        if name == "" or name == "." or name == ".." or name:find("/", 1, true) or seen[name] then return end
        seen[name] = true
        out[#out + 1] = name
    end
    for _, name in ipairs(DEFAULT_SCAN_SKIP_DIRS) do add(name) end
    local extra = fs.read_env_map(base .. "/.env").FILE_SCAN_SKIP_DIRS or ""
    for name in extra:gmatch("[^,%s]+") do add(name) end
    return out
end

local function parse_scan(raw)
    local items = {}
    local total = 0
    local shown = 0
    local scanned_files = 0
    local scanned_bytes = 0
    local skipped_dirs = {}
    local skipped_large = {}
    local skipped_dir_more = 0
    local skipped_large_more = 0
    for line in (tostring(raw) .. "\n"):gmatch("([^\n]*)\n") do
        local kind = line:sub(1, 1)
        if (kind == "D" or kind == "F" or kind == "L") and line:sub(2, 2) == "\t" then
            local marker = line:find("\t0\t", 3, true)
            if marker then
                items[#items + 1] = {kind = kind, path = line:sub(3, marker - 1)}
            end
        else
            local total_no, footer_shown, footer_files, footer_bytes = line:match("^#\tTOTAL\t(%d+)\tSHOWN\t(%d+)\tFILES\t(%d+)\tBYTES\t(%d+)")
            if total_no then
                total = tonumber(total_no) or total
                shown = tonumber(footer_shown) or shown
                scanned_files = tonumber(footer_files) or scanned_files
                scanned_bytes = tonumber(footer_bytes) or scanned_bytes
            else
                local skip_dir = line:match("^#\tSKIPDIR\t(.+)$")
                local skip_file = line:match("^#\tSKIPFILE\t(.+)$")
                if skip_dir then
                    skipped_dirs[#skipped_dirs + 1] = skip_dir
                elseif skip_file then
                    skipped_large[#skipped_large + 1] = skip_file
                elseif line:match("^#\tSKIPDIR_MORE\t%d+$") then
                    skipped_dir_more = tonumber(line:match("^#\tSKIPDIR_MORE\t(%d+)$")) or 0
                elseif line:match("^#\tSKIPFILE_MORE\t%d+$") then
                    skipped_large_more = tonumber(line:match("^#\tSKIPFILE_MORE\t(%d+)$")) or 0
                else
                    local match_path, line_no, payload = line:match("^M\t(.-)\t(%d+)\t(.*)$")
                    if match_path then
                        items[#items + 1] = {kind = "M", path = match_path, line = tonumber(line_no), text = payload}
                    end
                end
            end
        end
    end
    return items, total, shown, scanned_files, scanned_bytes, skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more
end

local function scan_async(ctx, ...)
    local opts = ctx.opts or {}
    return require("file_scan_wait").run(file_scan, fan.sleep, table.pack(...), {
        user_id = opts.user_id, session_id = opts.session_id, is_stopped = opts.is_stopped,
    })
end

local function format_skip_notes(skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more)
    local parts = {}
    if #skipped_dirs > 0 then
        local note = "skipped dirs: " .. table.concat(skipped_dirs, ", ")
        if skipped_dir_more > 0 then note = note .. string.format(" (+%d more)", skipped_dir_more) end
        parts[#parts + 1] = note
    end
    if #skipped_large > 0 then
        local note = "skipped large files: " .. table.concat(skipped_large, ", ")
        if skipped_large_more > 0 then note = note .. string.format(" (+%d more)", skipped_large_more) end
        parts[#parts + 1] = note
    end
    return #parts > 0 and table.concat(parts, "; ") or nil
end

-- Stale marks are per user+slug+path: same-named slugs of different users
-- must not cross-pollute "line numbers stale" hints. Module-local (not facade).
local edit_stale_marks = {}

--- Shared ctx fields:
--   err, ok, encode_and_maybe_spill, truncate_log_entries
--   slug, opts, base, inline_limit, unrestricted
--   get_site_routes_service (optional; module also requires service_utils)

function M.list_files(ctx, args)
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local inline_limit = ctx.inline_limit
    local encode_and_maybe_spill = ctx.encode_and_maybe_spill

    local dir_list = args.paths
    if not dir_list or #dir_list == 0 then
        dir_list = {args.path or ""}
    end
    local global_config = config_utils.read_global_config()
    local file_manager = global_config.file_manager or {}
    local show_dotfiles = file_manager.show_dotfiles == true
    local results = {}
    for _, sub_path in ipairs(dir_list) do
        local dir_path, perr = resolve_tool_path(sub_path, base, unrestricted)
        if not dir_path then
            results[sub_path] = {error = perr}
        else
            local attr = lfs.attributes(dir_path)
            if not attr or attr.mode ~= "directory" then
                results[sub_path == "" and "." or sub_path] = {error = "directory not found"}
            else
                local under_link = unrestricted or fs.path_under_symlink(base, dir_path)
                local entries = json.array()
                local total = 0
                local capped = false
                for item in lfs.dir(dir_path) do
                    if item ~= "." and item ~= ".." then
                        local full = dir_path .. "/" .. item
                        local sattr = lfs.symlinkattributes and lfs.symlinkattributes(full)
                        local is_link = sattr and sattr.mode == "link"
                        if fs.list_entry_visible(item, {
                            show_dotfiles = show_dotfiles,
                            under_link = under_link,
                            is_link = is_link,
                        }) then
                            total = total + 1
                            if #entries < MAX_LIST_FILES_ENTRIES then
                                local fattr = lfs.attributes(full)
                                if fattr then
                                    table.insert(entries, {name = item, is_dir = fattr.mode == "directory", size = fattr.size or 0})
                                elseif is_link then
                                    table.insert(entries, {name = item, is_dir = false, size = 0})
                                end
                            else
                                capped = true
                            end
                        end
                    end
                end
                if capped then
                    results[sub_path == "" and "." or sub_path] = {
                        entries = entries,
                        truncated = true,
                        shown = #entries,
                        total = total,
                        hint = "directory listing capped; narrow path= or list a subdirectory",
                    }
                else
                    results[sub_path == "" and "." or sub_path] = entries
                end
            end
        end
    end
    if #dir_list == 1 then
        local key = dir_list[1] == "" and "." or dir_list[1]
        local val = results[key]
        if type(val) == "table" and val.error then
            return json.encode(val)
        end
        return encode_and_maybe_spill(val, base, "list_files", nil, inline_limit)
    end
    return encode_and_maybe_spill(results, base, "list_files", nil, inline_limit)
end

local function find_impl(ctx, args)
    local err = ctx.err
    local base = ctx.base
    local unrestricted = ctx.unrestricted

    local start_rel = args.path or ""
    if type(start_rel) ~= "string" then start_rel = "" end
    local name_filter = args.name
    if name_filter ~= nil and type(name_filter) ~= "string" then
        return err("name must be a string")
    end
    if name_filter == "" then name_filter = nil end
    local type_filter = args.type
    if type_filter ~= nil and type_filter ~= "" then
        type_filter = tostring(type_filter)
        if type_filter ~= "f" and type_filter ~= "d" and type_filter ~= "l" then
            return err("type must be f, d, or l")
        end
    else
        type_filter = nil
    end
    local max_depth = math.floor(tonumber(args.max_depth) or 20)
    if max_depth < 0 then max_depth = 0 end
    if max_depth > 50 then max_depth = 50 end
    local limit = math.floor(tonumber(args.limit) or 200)
    if limit < 1 then limit = 1 end
    if limit > 500 then limit = 500 end
    local offset = math.floor(tonumber(args.offset) or 0)
    if offset < 0 then offset = 0 end

    local start_path, perr = resolve_tool_path(start_rel, base, unrestricted)
    if not start_path then return err(perr) end
    local start_attr = lfs.attributes(start_path)
    if not start_attr or start_attr.mode ~= "directory" then
        return err("path is not a directory")
    end

    local display_root = start_rel == "" and "." or start_rel
    local name_mode = name_filter and name_filter:find("[%*%?%[]") and "glob" or "literal"
    print(string.format("[agent-files] find native path=%s name=%s mode=%s type=%s depth=%d limit=%d offset=%d", display_root, name_filter or "", name_mode, type_filter or "", max_depth, limit, offset))
    local scan_ok, raw, cancelled = scan_async(ctx, start_path, "find", name_filter or "", max_depth, limit, offset, {
        name_mode = name_mode,
        type = type_filter or "",
        skip_dirs = scan_skip_dirs(base),
    })
    if cancelled then return json.encode({ok = false, cancelled = true, error = "file_scan_cancelled"}) end
    if not scan_ok then return err(raw or "file scan failed") end
    local items, total, _, _, _, skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more = parse_scan(raw)
    local prefix = start_rel:gsub("/$", "")
    local lines = {}
    for _, item in ipairs(items) do
        local item_path = item.path
        if prefix ~= "" then item_path = prefix .. "/" .. item_path end
        local kind = item.kind == "D" and "d" or (item.kind == "L" and "l" or "f")
        lines[#lines + 1] = kind .. "\t" .. item_path
    end
    if total == 0 then return "No matches (path=" .. display_root .. ")" end
    local from = offset + 1
    local to = offset + #lines
    if to < total or offset > 0 then
        lines[#lines + 1] = string.format("... (showing %d-%d of %d; next: offset=%d limit=%d)", from, to, total, offset + #lines, limit)
    end
    local skipped_note = format_skip_notes(skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more)
    if skipped_note then lines[#lines + 1] = skipped_note end
    return table.concat(lines, "\n")
end

function M.read_file(ctx, args)
    local err = ctx.err
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local opts = ctx.opts
    local slug = ctx.slug

    local full, perr = resolve_tool_path(args.path, base, unrestricted)
    if not full then return err(perr) end
    edit_stale_marks[edit_stale_key(opts.user_id, slug, args.path)] = nil
    local attr = lfs.attributes(full)
    if not attr or attr.mode == "directory" then return err("file not found") end
    local f = io.open(full, "rb")
    if not f then return err("cannot read file") end
    local content = f:read("*a")
    f:close()
    if not is_valid_utf8(content) then
        return json.encode({
            error = "cannot read file: content is not valid UTF-8 text (binary or wrong encoding)",
            path = args.path,
            size = #content,
        })
    end
    local trailing_newline = content:sub(-1) == "\n"
    local body = trailing_newline and content:sub(1, -2) or content
    local lines = {}
    if body ~= "" then
        for line in (body .. "\n"):gmatch("([^\n]*)\n") do table.insert(lines, line) end
    elseif trailing_newline then
        lines[1] = ""
    end

    -- No fixed per-line cap. Overall reply capped; if budget is hit mid-line,
    -- keep a prefix of the current line (sub) so a single huge line still yields
    -- usable leading content. Truncated text must not be used as edit_file old_content.
    local MAX_TOTAL_BYTES = 40000
    local function fmt_line(i, line)
        return string.format("%d\t%s", i, line)
    end
    local function append_capped(result_lines, total, i, line, nlines)
        local ln = fmt_line(i, line)
        local add = #ln + 1
        if total + add <= MAX_TOTAL_BYTES then
            result_lines[#result_lines + 1] = ln
            return total + add, false
        end
        local room = MAX_TOTAL_BYTES - total
        local prefix = string.format("%d\t", i)
        local note = string.format(
            "[!] output truncated at line %d of %d (line prefix only; %d chars total). Use from_line/to_line for a smaller range. Do NOT use truncated text as edit_file old_content.",
            i, nlines, #line)
        local body_room = room - #prefix - (#note + 1)
        if body_room < 16 then
            result_lines[#result_lines + 1] = string.format(
                "[!] output truncated at line %d of %d, use from_line/to_line to read remaining lines. Do NOT use truncated text as edit_file old_content.",
                i - 1, nlines)
            return total, true
        end
        result_lines[#result_lines + 1] = prefix .. line:sub(1, body_room)
        result_lines[#result_lines + 1] = note
        return MAX_TOTAL_BYTES, true
    end

    if args.from_line or args.to_line then
        local from = tonumber(args.from_line) or 1
        local to = tonumber(args.to_line) or #lines
        if from < 1 then return err("invalid from_line: must be >= 1") end
        if to < 1 then return err("invalid to_line: must be >= 1") end
        if from > to then return err("invalid line range: from_line must be <= to_line") end
        if from > #lines then return err("from_line " .. from .. " out of range (file has " .. #lines .. " lines)") end
        if to > #lines then to = #lines end
        local result_lines = {}
        local total = 0
        local stopped = false
        for i = from, to do
            local new_total, stop = append_capped(result_lines, total, i, lines[i], #lines)
            total = new_total
            if stop then stopped = true; break end
        end
        local result = string.format("--- %s | lines %d-%d of %d ---\n", args.path, from, to, #lines)
            .. table.concat(result_lines, "\n")
        if trailing_newline and to == #lines and #result_lines > 0 and not stopped then result = result .. "\n" end
        return result
    end
    local result_lines = {}
    local total = 0
    local stopped = false
    for i, line in ipairs(lines) do
        local new_total, stop = append_capped(result_lines, total, i, line, #lines)
        total = new_total
        if stop then stopped = true; break end
    end
    local result = string.format("--- %s | %d lines ---\n", args.path, #lines) .. table.concat(result_lines, "\n")
    if trailing_newline and #result_lines > 0 and not stopped then result = result .. "\n" end
    return result
end

function M.edit_file(ctx, args)
    -- Request → EditPlan → apply (see edit_file_plan.lua).
    local err = ctx.err
    local ok = ctx.ok
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local opts = ctx.opts
    local slug = ctx.slug

    if is_trash_path(args.path, base) then
        return err("Files inside .trash are read-only.")
    end
    local full, perr = resolve_tool_path(args.path, base, unrestricted)
    if not full then return err(perr) end
    local attr = lfs.attributes(full)
    if not attr or attr.mode == "directory" then
        return err(attr and "path is a directory" or "file not found")
    end
    local from = tonumber(args.from_line)
    local to = tonumber(args.to_line)
    if not from or not to then return err("from_line and to_line are required") end
    local stale_key = edit_stale_key(opts.user_id, slug, args.path)
    local stale_after = edit_stale_marks[stale_key]
    if stale_after and from >= stale_after and not args.old_content then
        return json.encode({error = "line numbers after line " .. stale_after .. " are stale due to a previous edit that changed line count. Use read_file to get current line numbers, then retry. TIP: edit from highest line numbers to lowest to avoid this.", stale_after = stale_after})
    end
    if from < 1 then return err("invalid from_line: must be >= 1") end
    if from > to then return err("invalid range: from_line must be <= to_line") end

    local f = io.open(full, "rb")
    if not f then return err("cannot read file") end
    local content = f:read("*a")
    f:close()
    if type(content) ~= "string" then return err("cannot read file") end
    local file_crlf = edit_file_plan.content_uses_crlf(content)
    local trailing_newline = content:sub(-1) == "\n"
    local body = trailing_newline and content:sub(1, -2) or content
    local lines = {}
    if body ~= "" then
        for line in (body .. "\n"):gmatch("([^\n]*)\n") do table.insert(lines, line) end
    end

    local plan = edit_file_plan.resolve_against_file(args, lines)
    if plan and plan.error then
        return json.encode(plan.error_payload or {error = "edit_file failed"})
    end
    if plan and plan.noop then
        -- No write happened — do not notify a file change.
        local payload = edit_file_plan.success_payload(plan, { total_lines = #lines })
        return ok(payload)
    end

    local new_content, apply_meta = edit_file_plan.apply_plan(lines, plan, file_crlf, trailing_newline)
    if not new_content then
        return err(tostring(apply_meta or "apply failed"))
    end

    f = io.open(full, "wb")
    if not f then return err("cannot write file") end
    f:write(new_content)
    f:close()

    if apply_meta.new_lines and #apply_meta.new_lines ~= apply_meta.replaced_count then
        edit_stale_marks[stale_key] = apply_meta.written_from
    end
    ai_skills.invalidate(base, full)
    notify_file_change(opts.user_id, slug, args.path)

    -- Do not attach rewritten_call or mutate history tool_calls: plan result
    -- already carries applied from/to + diff. Rewriting model args (line numbers
    -- after relocate/trim) confuses later turns and can loop.
    local ok_payload = edit_file_plan.success_payload(plan, apply_meta)
    return ok(ok_payload)
end

function M.create_file(ctx, args)
    local err = ctx.err
    local ok = ctx.ok
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local opts = ctx.opts
    local slug = ctx.slug

    if is_trash_path(args.path, base) then
        return err("Files inside .trash are read-only.")
    end
    local full, perr = resolve_tool_path(args.path, base, unrestricted)
    if not full then return err(perr) end
    local ext = args.path:match("%.([^%.]+)$")
    if ext then ext = ext:lower() end
    local static_exts = {html=true, htm=true, js=true, css=true, svg=true, png=true, jpg=true, jpeg=true, gif=true, webp=true, ico=true, woff=true, woff2=true, ttf=true, eot=true, mp3=true, mp4=true, webm=true, pdf=true}
    local force = args.force == true
    -- Linked (symlink) path segments exempt static placement — host/project trees, not slug web assets.
    local under_link = false
    if not force and not unrestricted and ext and static_exts[ext] and not args.path:match("^static/") then
        local cur = base
        for part in (args.path or ""):gmatch("[^/]+") do
            cur = cur .. "/" .. part
            local sattr = lfs.symlinkattributes and lfs.symlinkattributes(cur)
            if sattr and sattr.mode == "link" then
                under_link = true
                break
            end
        end
    end
    if ext and static_exts[ext] and not args.path:match("^static/") and not unrestricted and not force and not under_link then
        return err("Static assets (." .. ext .. ") must be placed in the static/ directory. Use static/" .. args.path .. " instead. If the resource is not for slug web access, pass force=true to skip this check. Paths under a linked directory are also exempt.")
    end
    edit_stale_marks[edit_stale_key(opts.user_id, slug, args.path)] = nil
    ensure_parent_dirs(full)
    local f = io.open(full, "wb")
    if not f then return err("cannot write file") end
    f:write(args.content or "")
    f:close()
    ai_skills.invalidate(base, full)
    notify_file_change(opts.user_id, slug, args.path, true)
    return ok({path = args.path})
end

function M.create_dir(ctx, args)
    local err = ctx.err
    local ok = ctx.ok
    local base = ctx.base
    local unrestricted = ctx.unrestricted

    if is_trash_path(args.path, base) then
        return err("Files inside .trash are read-only.")
    end
    local full, perr = resolve_tool_path(args.path, base, unrestricted)
    if not full then return err(perr) end
    ensure_parent_dirs(full)
    ensure_dir(full)
    ai_skills.invalidate(base, full)
    return ok({path = args.path})
end

function M.delete_file(ctx, args)
    local err = ctx.err
    local ok = ctx.ok
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local opts = ctx.opts
    local slug = ctx.slug
    args = type(args) == "table" and args or {}

    local path = args.path
    if type(path) ~= "string" or path == "" or path == "/"
        or path == "." or path == "./" then
        return err("path required; refusing to delete sandbox root")
    end
    local normalized_path = normalize_delete_path(path)
    if is_trash_path(path, base) then
        return err("cannot delete files inside .trash; use Empty Recycle Bin")
    end

    local full, perr = resolve_tool_path(path, base, unrestricted)
    if not full then return err(perr) end
    if normalize_delete_path(full) == normalize_delete_path(base) then
        return err("refusing to delete sandbox root")
    end
    local attr = lfs.attributes(full)
    local sattr = lfs.symlinkattributes(full)
    if not attr and not sattr then return err("not found") end

    local recycle_dir = base .. "/.trash"
    ensure_dir(recycle_dir)
    local destination = recycle_name(normalized_path, recycle_dir)
    local ok_move, move_err = os.rename(full, destination)
    if not ok_move then
        return err("cannot move to recycle bin: " .. tostring(move_err or "unknown error"))
    end
    ai_skills.invalidate(base, full)
    notify_file_change(opts.user_id, slug, path, true)
    local recycle_path = ".trash/" .. destination:match("([^/]+)$")
    return ok({recycled = true, path = path, recycle_path = recycle_path,
        message = "moved to recycle bin: " .. recycle_path})
end

function M.get_logs(ctx, args)
    local err = ctx.err
    local base = ctx.base
    local inline_limit = ctx.inline_limit
    local encode_and_maybe_spill = ctx.encode_and_maybe_spill
    local truncate_log_entries = ctx.truncate_log_entries
    local opts = ctx.opts
    local slug = ctx.slug

    local get_svc = ctx.get_site_routes_service or get_site_routes_service
    local svc = get_svc()
    if not svc or not svc.get_site_logs then return err("service unavailable") end
    local count = math.floor(tonumber(args.count) or 20)
    if count < 1 then count = 1 end
    if count > MAX_LOG_COUNT then count = MAX_LOG_COUNT end
    local logs = svc.get_site_logs(opts.user_id, slug, count)
    truncate_log_entries(logs)
    return encode_and_maybe_spill(json.array(logs), base, "logs", nil, inline_limit)
end

local function grep_impl(ctx, args)
    local err = ctx.err
    local base = ctx.base
    local unrestricted = ctx.unrestricted
    local inline_limit = ctx.inline_limit
    local spill_text_or_return = ctx.spill_text_or_return

    local pattern = args.pattern
    if not pattern or pattern == "" then return err("pattern required") end
    local search_path = base
    if args.path and args.path ~= "" then
        local resolved, perr = resolve_tool_path(args.path, base, unrestricted)
        if not resolved then return err(perr) end
        search_path = resolved
    end
    local plain = args.plain ~= false
    local offset = math.floor(tonumber(args.offset) or 0)
    if offset < 0 then offset = 0 end
    local limit = math.floor(tonumber(args.limit) or 50)
    if limit < 1 then limit = 1 end
    if limit > 200 then limit = 200 end

    local search_attr = lfs.attributes(search_path)
    if not search_attr or (search_attr.mode ~= "directory" and search_attr.mode ~= "file") then
        return err("path is not a directory or regular file")
    end
    local display_root = (args.path and args.path ~= "") and args.path or "."
    local pattern_mode = plain and "literal" or "regex"
    print(string.format("[agent-files] grep native path=%s pattern=%s mode=%s limit=%d offset=%d", display_root, pattern, pattern_mode, limit, offset))
    local scan_ok, raw, cancelled = scan_async(ctx, search_path, "grep", pattern, 20, limit, offset, {
        pattern_mode = pattern_mode,
        skip_dirs = scan_skip_dirs(base),
    })
    if cancelled then return json.encode({ok = false, cancelled = true, error = "file_scan_cancelled"}) end
    if not scan_ok then return err(raw or "file scan failed") end
    local items, total, _, scanned_files, scanned_bytes, skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more = parse_scan(raw)
    local skipped_note = format_skip_notes(skipped_dirs, skipped_large, skipped_dir_more, skipped_large_more)
    local scan_note = string.format("scanned %d files, approximately %d bytes", scanned_files, scanned_bytes)
    if #items == 0 then
        local msg = "No matches found. " .. scan_note .. "."
        if skipped_note then msg = msg .. " (" .. skipped_note .. "; set path= to a skipped dir or large file to search it)" end
        return msg
    end
    local prefix = (args.path and args.path ~= "") and args.path:gsub("/$", "") or ""
    local out = {}
    for _, item in ipairs(items) do
        local item_path = item.path
        if search_attr.mode == "file" and args.path and args.path ~= "" then
            item_path = args.path
        elseif prefix ~= "" then
            item_path = prefix .. "/" .. item_path
        end
        out[#out + 1] = string.format("%s:%d\t%s", item_path, item.line or 0, item.text or "")
    end
    local from = offset + 1
    local to = offset + #items
    if to < total or offset > 0 then
        out[#out + 1] = string.format("... (showing matches %d-%d of %d; next: offset=%d limit=%d)", from, to, total, offset + #items, limit)
    end
    if skipped_note then out[#out + 1] = skipped_note end
    out[#out + 1] = scan_note
    return spill_text_or_return(table.concat(out, "\n"), base, "grep", nil, inline_limit)
end

function M.find(ctx, args)
    return find_impl(ctx, args)
end


function M.grep(ctx, args)
    return grep_impl(ctx, args)
end


return M
