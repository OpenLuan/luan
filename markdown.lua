local M = {}

local function esc(value)
    return tostring(value or "")
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&#39;")
end

local function trim(value)
    return tostring(value or ""):match("^%s*(.-)%s*$") or ""
end

local function safe_url(url)
    local value = trim(url):gsub("^[<]", ""):gsub("[>]$", "")
    local lower = value:lower():gsub("%s", "")
    if lower:match("^javascript:") or lower:match("^data:") or lower:match("^vbscript:") then
        return "#"
    end
    return value
end

local function token_store()
    return {}, function(tokens, html)
        local key = string.char(1) .. tostring(#tokens + 1) .. string.char(2)
        tokens[#tokens + 1] = html
        return key
    end
end

local function inline(text)
    local source = tostring(text or "")
    local tokens, put = token_store()
    local function autolink(url)
        local clean = url:gsub("[.,!?;:]+$", "")
        return put(tokens, '<a href="' .. esc(safe_url(clean)) .. '" target="_blank" rel="noopener noreferrer">' .. esc(clean) .. '</a>')
    end
    source = source:gsub("<((https?://)[^ >]+)>", autolink)
    source = source:gsub("^(https?://[^%s<]+)", autolink)
    source = source:gsub("([^%w])(https?://[^%s<]+)", function(prefix, url)
        return prefix .. autolink(url)
    end)
    source = source:gsub("\\([\\`*{}%[%]()#+.!_>~-])", "%1")
    local value = esc(source)

    value = value:gsub("`([^`\n]+)`", function(code)
        return put(tokens, "<code>" .. code .. "</code>")
    end)
    value = value:gsub("!%[([^%]]*)%]%(([^%s]+)%)", function(alt, url)
        return put(tokens, '<img src="' .. esc(safe_url(url)) .. '" alt="' .. alt .. '">')
    end)
    value = value:gsub("%[([^%]]+)%]%(([^%s]+)%)", function(label, url)
        return put(tokens, '<a href="' .. esc(safe_url(url)) .. '" target="_blank" rel="noopener noreferrer">' .. inline(label) .. '</a>')
    end)
    value = value:gsub("%*%*%*([^*\n]+)%*%*%*", "<strong><em>%1</em></strong>")
    value = value:gsub("___([^_\n]+)___", "<strong><em>%1</em></strong>")
    value = value:gsub("%*%*([^%*\n]+)%*%*", "<strong>%1</strong>")
    value = value:gsub("__([^_\n]+)__", "<strong>%1</strong>")
    value = value:gsub("~~([^~\n]+)~~", "<del>%1</del>")
    value = value:gsub("%*([^%*\n]+)%*", "<em>%1</em>")

    for n, html in ipairs(tokens) do
        value = value:gsub(string.char(1) .. tostring(n) .. string.char(2), function() return html end)
    end
    return value
end

local function is_blank(line)
    return not line or line:match("^%s*$") ~= nil
end

local function heading(line)
    local marks, content = line:match("^%s*(#+)%s+(.+)%s*$")
    if not marks or #marks > 6 then return nil end
    content = content:gsub("%s+#+%s*$", "")
    return #marks, content
end

local function fence(line)
    local marks, info = line:match("^%s*(```+)%s*(.-)%s*$")
    if marks then return "`", #marks, info end
    marks, info = line:match("^%s*(~~~+)%s*(.-)%s*$")
    if marks then return "~", #marks, info end
    return nil
end

local function is_hr(line)
    local value = line:gsub("%s", "")
    return value:match("^%-%-%-+$") or value:match("^%*%*%*+$") or value:match("^___+$")
end

local function split_table(line)
    local value = trim(line)
    if value:sub(1, 1) == "|" then value = value:sub(2) end
    if value:sub(-1) == "|" and value:sub(-2, -2) ~= "\\" then value = value:sub(1, -2) end
    local cells, current, escaped = {}, {}, false
    for pos = 1, #value do
        local ch = value:sub(pos, pos)
        if ch == "|" and not escaped then
            cells[#cells + 1] = trim(table.concat(current))
            current = {}
        else
            current[#current + 1] = ch
        end
        escaped = ch == "\\" and not escaped
        if ch ~= "\\" then escaped = false end
    end
    cells[#cells + 1] = trim(table.concat(current))
    return cells
end

local function table_separator(line)
    local cells = split_table(line)
    if #cells == 0 then return false end
    for _, cell in ipairs(cells) do
        if not cell:match("^:?-+:?$") then return false end
    end
    return true
end

local function list_marker(line)
    local indent, bullet, content = line:match("^(%s*)([-+*])%s+(.+)$")
    if bullet then return #indent, "ul", content end
    indent, content = line:match("^(%s*)%d+[.)]%s+(.+)$")
    if content then return #indent, "ol", content end
    return nil
end

local function strip_item_paragraph(html)
    local body, tail = html:match("^<p>(.-)</p>\n?(.*)$")
    if body and (tail == "" or tail:match("^<[uo]l>")) then
        return body .. tail
    end
    return html
end

function M.to_html(source)
    local text = tostring(source or ""):gsub("\r\n?", "\n")
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
    local out, paragraph = {}, {}
    local function flush_paragraph()
        if #paragraph == 0 then return end
        local rendered = inline(table.concat(paragraph, "\n"))
        rendered = rendered:gsub("  \n", "<br>\n"):gsub("\n", " ")
        out[#out + 1] = "<p>" .. rendered .. "</p>"
        paragraph = {}
    end
    local i = 1
    while i <= #lines do
        local line = lines[i]
        if is_blank(line) then
            flush_paragraph()
            i = i + 1
        else
            local mark, count, info = fence(line)
            local hlevel, htext = heading(line)
            local indent, list_type, first_item = list_marker(line)
            if line:match("^    ") or line:match("^\t") then
                flush_paragraph()
                local body = {}
                while i <= #lines and (lines[i]:match("^    ") or lines[i]:match("^\t") or is_blank(lines[i])) do
                    local current = lines[i]
                    body[#body + 1] = current:sub(1, 1) == "\t" and current:sub(2) or current:sub(5)
                    i = i + 1
                end
                while #body > 0 and body[#body] == "" do body[#body] = nil end
                out[#out + 1] = "<pre><code>" .. esc(table.concat(body, "\n")) .. "</code></pre>"
            elseif mark then
                flush_paragraph()
                local body = {}
                i = i + 1
                while i <= #lines do
                    local close_mark, close_count = fence(lines[i])
                    if close_mark == mark and close_count >= count then break end
                    body[#body + 1] = lines[i]
                    i = i + 1
                end
                if i <= #lines then i = i + 1 end
                local class = info ~= "" and ' class="language-' .. esc(info:match("^%S+") or "") .. '"' or ""
                out[#out + 1] = "<pre><code" .. class .. ">" .. esc(table.concat(body, "\n")) .. "</code></pre>"
            elseif hlevel then
                flush_paragraph()
                out[#out + 1] = "<h" .. hlevel .. ">" .. inline(htext) .. "</h" .. hlevel .. ">"
                i = i + 1
            elseif i < #lines and not is_blank(line) and (lines[i + 1]:match("^%s*=+%s*$") or lines[i + 1]:match("^%s*-+%s*$")) then
                flush_paragraph()
                local level = lines[i + 1]:match("=") and 1 or 2
                out[#out + 1] = "<h" .. level .. ">" .. inline(trim(line)) .. "</h" .. level .. ">"
                i = i + 2
            elseif is_hr(line) then
                flush_paragraph()
                out[#out + 1] = "<hr>"
                i = i + 1
            elseif i < #lines and line:match("|.*|") and table_separator(lines[i + 1]) then
                flush_paragraph()
                local headers, aligns = split_table(line), split_table(lines[i + 1])
                local rendered = {"<table><thead><tr>"}
                for n, cell in ipairs(headers) do
                    local a = aligns[n] or ""
                    local style = a:match("^:") and a:match(":$") and ' style="text-align:center"' or a:match(":$") and ' style="text-align:right"' or a:match("^:") and ' style="text-align:left"' or ""
                    rendered[#rendered + 1] = "<th" .. style .. ">" .. inline(cell) .. "</th>"
                end
                rendered[#rendered + 1] = "</tr></thead><tbody>"
                i = i + 2
                while i <= #lines and not is_blank(lines[i]) and lines[i]:find("|", 1, true) do
                    local cells = split_table(lines[i])
                    rendered[#rendered + 1] = "<tr>"
                    for n = 1, #headers do rendered[#rendered + 1] = "<td>" .. inline(cells[n] or "") .. "</td>" end
                    rendered[#rendered + 1] = "</tr>"
                    i = i + 1
                end
                rendered[#rendered + 1] = "</tbody></table>"
                out[#out + 1] = table.concat(rendered)
            elseif line:match("^%s*>%s?") then
                flush_paragraph()
                local quote = {}
                while i <= #lines and (lines[i]:match("^%s*>%s?") or is_blank(lines[i])) do
                    quote[#quote + 1] = lines[i]:gsub("^%s*>%s?", "")
                    i = i + 1
                end
                out[#out + 1] = "<blockquote>" .. M.to_html(table.concat(quote, "\n")) .. "</blockquote>"
            elseif list_type then
                flush_paragraph()
                local tag, base_indent = list_type, indent
                local rendered = {"<" .. tag .. ">"}
                while i <= #lines do
                    local item_indent, item_type, item_content = list_marker(lines[i])
                    if item_indent ~= base_indent or item_type ~= tag then break end
                    local item_lines = {item_content}
                    i = i + 1
                    while i <= #lines do
                        local next_line = lines[i]
                        local next_indent, next_type = list_marker(next_line)
                        if next_indent == base_indent and next_type == tag then break end
                        if is_blank(next_line) then break end
                        if next_indent and next_indent > base_indent then
                            local remove = math.min(next_indent, base_indent + 2)
                            item_lines[#item_lines + 1] = next_line:sub(remove + 1)
                            i = i + 1
                        elseif next_line:match("^%s+") then
                            item_lines[#item_lines + 1] = next_line:gsub("^%s+", "")
                            i = i + 1
                        else
                            break
                        end
                    end
                    local item_html = M.to_html(table.concat(item_lines, "\n"))
                    item_html = strip_item_paragraph(item_html)
                    local checked = item_html:match("^%[([ xX])%]%s*")
                    if checked then
                        local done = checked:lower() == "x"
                        item_html = item_html:gsub("^%[[ xX]%]%s*", "", 1)
                        item_html = '<input type="checkbox" disabled' .. (done and " checked" or "") .. "> " .. item_html
                    end
                    rendered[#rendered + 1] = "<li>" .. item_html .. "</li>"
                end
                rendered[#rendered + 1] = "</" .. tag .. ">"
                out[#out + 1] = table.concat(rendered)
            else
                paragraph[#paragraph + 1] = line
                i = i + 1
            end
        end
    end
    flush_paragraph()
    return table.concat(out, "\n")
end

return M
