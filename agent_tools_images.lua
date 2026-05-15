-- agent_tools_images.lua: server-side image recognition tool.
-- The tool returns a synthetic user message descriptor; the shared tool-result
-- flusher merges image parts across the batch and appends one user message after all tool results.

local json = require "fan.json"
local lfs = require "lfs"
local base64 = require "base64"
local multimodal = require "multimodal"
local media_store = require "media_store"
local fs_util = require "agent_tools_fs_util"

local M = {}

local MIME_BY_EXT = {
    png = "image/png",
    jpg = "image/jpeg",
    jpeg = "image/jpeg",
    webp = "image/webp",
    gif = "image/gif",
}

local function mime_for_path(path)
    local ext = path:match("%.([^%.]+)$")
    return ext and MIME_BY_EXT[ext:lower()] or nil
end

function M.recognize_image(ctx, args)
    args = args or {}
    local path = args.path
    if type(path) ~= "string" or path == "" then
        return ctx.err("path required")
    end
    local full, path_err = fs_util.resolve_tool_path(path, ctx.base, ctx.unrestricted)
    if not full then return ctx.err(path_err or "invalid path") end
    local attr = lfs.attributes(full)
    if not attr or attr.mode ~= "file" then
        return ctx.err("image file not found")
    end
    if (tonumber(attr.size) or 0) > 5 * 1024 * 1024 then
        return ctx.err("image too large (maximum 5 MB)")
    end
    local mime = mime_for_path(path)
    if not mime then return ctx.err("unsupported image extension") end
    local fh = io.open(full, "rb")
    if not fh then return ctx.err("cannot read image") end
    local binary = fh:read("*a")
    fh:close()
    if type(binary) ~= "string" or binary == "" then
        return ctx.err("image is empty")
    end
    local ok_b64, data = pcall(base64.encode, binary)
    if not ok_b64 or type(data) ~= "string" then
        return ctx.err("image encoding failed")
    end
    local ok_norm, norm_mime, norm_data = pcall(function()
        return multimodal.normalize_image({mime = mime, data = data})
    end)
    if not ok_norm or not norm_mime then
        return ctx.err(norm_data or "invalid image")
    end
    local user_id = ctx.opts and ctx.opts.user_id
    local saved, save_err = media_store.save_images(user_id, ctx.slug, {
        {mime = norm_mime, data = norm_data},
    })
    if not saved or not saved.items or not saved.items[1] then
        return ctx.err(save_err or "cannot persist image")
    end
    local item = saved.items[1]
    local content = json.array({json.object({
        type = "image",
        mime = item.mime,
        path = item.path,
    })})
    return json.encode(json.object({
        ok = true,
        recognized_image = true,
        path = path,
        synthetic_user_message = json.object({
            role = "user",
            content = content,
        }),
    }))
end

return M
