local Auth = require "api_auth"
local lfs = require "lfs"
local mimetypes = require "mimetypes"

local function redirect_login(req, resp)
    local path = req.path or "/_admin/"
    resp:addheader("Location", "/_login.html?redirect=" .. path)
    resp:reply(302, "Found", "")
end

local function serve_admin_file(rel, resp)
    if not rel or rel:find("%.%./") or rel:find("/%.%.") or rel == ".." then
        resp:reply(400, "Bad Request", "")
        return
    end
    local fpath = (WORKDIR or "") .. "web/_admin/" .. rel
    local attr = lfs.attributes(fpath)
    if not attr or attr.mode ~= "file" then
        resp:reply(404, "Not Found", "")
        return
    end
    local f = io.open(fpath, "rb")
    if not f then
        resp:reply(404, "Not Found", "")
        return
    end
    local content = f:read("*a")
    f:close()
    local ext = rel:match("%.([^%.]+)$")
    local mime = (ext and mimetypes[ext]) or "application/octet-stream"
    if ext == "html" or ext == "htm" then
        mime = "text/html; charset=UTF-8"
    end
    resp:addheader("Content-Type", mime)
    resp:reply(200, "OK", content)
end

local function admin_rel(path)
    if not path then return nil end
    path = path:match("^([^%?]+)") or path
    if path == "/_admin" or path == "/_admin/" then
        return ""
    end
    return path:match("^/_admin/(.+)$")
end

local function onGet(req, resp)
    local rel = admin_rel(req.path)
    if rel == nil then
        resp:reply(404, "Not Found", "")
        return
    end
    if not Auth.get_current_user(req, resp) then
        redirect_login(req, resp)
        return
    end
    if rel == "" then
        resp:addheader("Location", "/_admin/index.html")
        resp:reply(302, "Found", "")
        return
    end
    serve_admin_file(rel, resp)
end

return {
    route = "/_admin",
    pattern = "^/_admin/",
    onGet = onGet,
}
