-- yaml.lua: dependency-free YAML 1.2 subset for trusted front matter.
-- Supports mappings, sequences, quoted/plain scalars, flow collections,
-- comments, and literal/folded block scalars. It never executes input.

local M = {}

local function fail(line, message)
    return nil, string.format("YAML line %d: %s", line or 0, message)
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_comment(s)
    local quote
    local escaped = false
    local skip = false
    for i = 1, #s do
        local c = s:sub(i, i)
        if skip then
            skip = false
        elseif quote == '"' then
            if escaped then escaped = false
            elseif c == "\\" then escaped = true
            elseif c == '"' then quote = nil end
        elseif quote == "'" then
            if c == "'" then
                if s:sub(i + 1, i + 1) == "'" then skip = true
                else quote = nil end
            end
        elseif c == '"' or c == "'" then quote = c
        elseif c == "#" and (i == 1 or s:sub(i - 1, i - 1):match("%s")) then
            return trim(s:sub(1, i - 1))
        end
    end
    return trim(s)
end

local function split_flow(s)
    local parts, start, depth, quote, escaped = {}, 1, 0, nil, false
    for i = 1, #s do
        local c = s:sub(i, i)
        if quote == '"' then
            if escaped then escaped = false elseif c == "\\" then escaped = true elseif c == '"' then quote = nil end
        elseif quote == "'" then
            if c == "'" then quote = nil end
        elseif c == '"' or c == "'" then quote = c
        elseif c == "[" or c == "{" then depth = depth + 1
        elseif c == "]" or c == "}" then depth = depth - 1
        elseif c == "," and depth == 0 then
            parts[#parts + 1] = trim(s:sub(start, i - 1))
            start = i + 1
        end
    end
    parts[#parts + 1] = trim(s:sub(start))
    return parts
end

local function find_flow_colon(s)
    local quote, depth, escaped = nil, 0, false
    for i = 1, #s do
        local c = s:sub(i, i)
        if quote == '"' then
            if escaped then escaped = false elseif c == "\\" then escaped = true elseif c == '"' then quote = nil end
        elseif quote == "'" then
            if c == "'" then quote = nil end
        elseif c == '"' or c == "'" then quote = c
        elseif c == "[" or c == "{" then depth = (depth or 0) + 1
        elseif c == "]" or c == "}" then depth = (depth or 0) - 1
        elseif c == ":" and depth == 0 then return i end
    end
end

local function unquote(s, line)
    local first, last = s:sub(1, 1), s:sub(-1)
    if first == "'" then
        if last ~= "'" or #s < 2 then return nil, "unterminated single-quoted scalar" end
        return (s:sub(2, -2):gsub("''", "'"))
    end
    if first == '"' then
        if last ~= '"' or #s < 2 then return nil, "unterminated double-quoted scalar" end
        local body = s:sub(2, -2)
        local out = body:gsub("\\([\\\"/bfnrt])", function(c)
            return ({["\\"]="\\", ['"']='"', ["/"]="/", b="\b", f="\f", n="\n", r="\r", t="\t"})[c]
        end)
        if out:find("\\u[%x][%x][%x][%x]") then
            out = out:gsub("\\u(%x%x%x%x)", function(hex)
                local n = tonumber(hex, 16)
                if n < 128 then return string.char(n) end
                if n < 2048 then return string.char(192 + math.floor(n / 64), 128 + n % 64) end
                return string.char(224 + math.floor(n / 4096), 128 + math.floor(n / 64) % 64, 128 + n % 64)
            end)
        end
        return out
    end
    return s
end

local function scalar(s, line)
    s = strip_comment(s)
    if s == "" or s == "~" or s == "null" or s == "Null" or s == "NULL" then return nil end
    if s == "true" or s == "True" or s == "TRUE" then return true end
    if s == "false" or s == "False" or s == "FALSE" then return false end
    if s:sub(1, 1) == "'" or s:sub(1, 1) == '"' then return unquote(s, line) end
    if s:sub(1, 1) == "[" and s:sub(-1) == "]" then
        local out = {}
        local body = trim(s:sub(2, -2))
        if body == "" then return out end
        for _, part in ipairs(split_flow(body)) do
            local value, err = scalar(part, line)
            if err then return nil, err end
            out[#out + 1] = value
        end
        return out
    end
    if s:sub(1, 1) == "{" and s:sub(-1) == "}" then
        local out = {}
        local body = trim(s:sub(2, -2))
        if body == "" then return out end
        for _, part in ipairs(split_flow(body)) do
            local colon = find_flow_colon(part)
            if not colon then return fail(line, "flow mapping entry requires ':'") end
            local key = trim(part:sub(1, colon - 1))
            local value, err = scalar(part:sub(colon + 1), line)
            if err then return nil, err end
            key, err = unquote(key, line)
            if err then return nil, err end
            out[key] = value
        end
        return out
    end
    local number = tonumber(s)
    if number ~= nil and s:match("^[+-]?%d+%.?%d*[eE]?[+-]?%d*$") then return number end
    return s
end

function M.decode(text)
    if type(text) ~= "string" then return nil, "YAML input must be a string" end
    local lines = {}
    for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
        if raw:find("\t", 1, true) then return nil, "YAML tabs are not supported for indentation" end
        local spaces = #(raw:match("^ *") or "")
        local raw_content = raw:sub(spaces + 1)
        local content = strip_comment(raw_content)
        lines[#lines + 1] = {
            raw = raw,
            indent = spaces,
            text = content,
            blank = raw_content == "",
            comment = raw_content:sub(1, 1) == "#" and content == "",
        }
    end

    local function next_content(i)
        while i <= #lines and lines[i].text == "" do i = i + 1 end
        return i
    end

    local parse_block
    local function parse_block_scalar(i, parent_indent, style)
        local collected, min_indent = {}, nil
        while i <= #lines do
            local item = lines[i]
            if (item.text ~= "" or item.comment) and item.indent <= parent_indent then break end
            if item.text ~= "" then min_indent = min_indent and math.min(min_indent, item.indent) or item.indent end
            collected[#collected + 1] = item
            i = i + 1
        end
        min_indent = min_indent or parent_indent + 1
        local values = {}
        for _, item in ipairs(collected) do
            if item.blank then
                values[#values + 1] = ""
            else
                values[#values + 1] = item.raw:sub(min_indent + 1)
            end
        end
        local folded = style:sub(1, 1) == ">"
        local value = folded and table.concat(values, " "):gsub(" +", " ")
            or table.concat(values, "\n")
        local chomping = style:sub(2, 2)
        if chomping == "-" then
            value = value:gsub("\n+$", "")
        elseif chomping ~= "+" then
            value = value:gsub("\n*$", "") .. "\n"
        end
        return value, i
    end

    local function parse_map(i, indent)
        local out = {}
        while true do
            i = next_content(i)
            if i > #lines or lines[i].indent < indent then return out, i end
            if lines[i].indent > indent then return nil, i, "unexpected indentation" end
            local text, line = lines[i].text, i
            if text:sub(1, 1) == "-" and (text == "-" or text:sub(2, 2):match("%s")) then return out, i end
            local colon = text:find(":", 1, true)
            if not colon then return nil, i, "mapping entry requires ':'" end
            local key = trim(text:sub(1, colon - 1))
            local err
            key, err = unquote(key, line)
            if err then return nil, i, err end
            local rest = trim(text:sub(colon + 1))
            i = i + 1
            if rest:match("^[>|][+-]?%s*$") then
                out[key], i = parse_block_scalar(i, indent, rest)
            elseif rest == "" then
                local child = next_content(i)
                if child <= #lines and lines[child].indent > indent then
                    local value, next_i, child_err = parse_block(child, lines[child].indent)
                    if child_err then return nil, child, child_err end
                    out[key], i = value, next_i
                else out[key] = nil end
            else
                local value, value_err = scalar(rest, line)
                if value_err then return nil, i, value_err end
                out[key], i = value, i
            end
        end
    end

    local function parse_list(i, indent)
        local out = {}
        while true do
            i = next_content(i)
            if i > #lines or lines[i].indent < indent then return out, i end
            if lines[i].indent > indent then return nil, i, "unexpected indentation" end
            local text, line = lines[i].text, i
            if not (text == "-" or text:sub(1, 2) == "- ") then return out, i end
            local rest = trim(text:sub(2))
            i = i + 1
            if rest == "" then
                local child = next_content(i)
                if child <= #lines and lines[child].indent > indent then
                    local value, next_i, child_err = parse_block(child, lines[child].indent)
                    if child_err then return nil, child, child_err end
                    out[#out + 1], i = value, next_i
                else out[#out + 1] = nil end
            else
                local colon = rest:find(":", 1, true)
                if colon and not rest:sub(1, 1):match("['\"]") then
                    local key = trim(rest:sub(1, colon - 1))
                    local value, value_err = scalar(trim(rest:sub(colon + 1)), line)
                    if value_err then return nil, i, value_err end
                    local item = {[key] = value}
                    local child = next_content(i)
                    if child <= #lines and lines[child].indent > indent then
                        local more, next_i, child_err = parse_map(child, lines[child].indent)
                        if child_err then return nil, child, child_err end
                        for k, v in pairs(more) do item[k] = v end
                        i = next_i
                    end
                    out[#out + 1] = item
                else
                    local value, value_err = scalar(rest, line)
                    if value_err then return nil, i, value_err end
                    out[#out + 1] = value
                end
            end
        end
    end

    parse_block = function(i, indent)
        i = next_content(i)
        if i > #lines then return nil, i end
        if lines[i].indent ~= indent then return nil, i, "invalid indentation" end
        local text = lines[i].text
        if text == "-" or text:sub(1, 2) == "- " then return parse_list(i, indent) end
        return parse_map(i, indent)
    end

    local first = next_content(1)
    if first > #lines then return {} end
    local result, next_i, err = parse_block(first, lines[first].indent)
    if err then return fail(next_i, err) end
    next_i = next_content(next_i)
    if next_i <= #lines then return fail(next_i, "unexpected content") end
    return result
end

return M
