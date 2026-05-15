local lfs = require "lfs"
local mimetypes = require "mimetypes"

local function onGet(req, resp)
    local filename = req.path:match("^/(.+)$")
    if not filename or filename:find("/") or filename:find("%.%.") then
        resp:reply(404, "Not Found", "")
        return
    end

    local path = (WORKDIR or "") .. "web/" .. filename
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then
        local service = require "service"
        local svc = service.get("site_routes")
        local target = svc and svc.get_config and svc.get_config("root_redirect")
        if target and target ~= "" then
            svc.serve_site(target, filename, req, resp)
            return
        end
        resp:reply(404, "Not Found", "")
        return
    end

    local f = io.open(path, "rb")
    if not f then
        resp:reply(404, "Not Found", "")
        return
    end
    local content = f:read("*a")
    f:close()

    local ext = filename:match("%.([^%.]+)$")
    local mime = (ext and mimetypes[ext]) or "application/octet-stream"
    if ext == "ico" then mime = "image/x-icon" end
    if ext == "webmanifest" then mime = "application/manifest+json" end

    resp:addheader("Content-Type", mime)
    resp:addheader("Cache-Control", "max-age=86400")
    resp:reply(200, "OK", content)
end

return {
    pattern = "^/[^/]+%.[^/]+$",
    onGet = onGet,
}
