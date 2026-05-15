-- Workspace agent UI. Unauthenticated access always redirects to login for:
--   /_agent, /_agent/, /_agent/index.html
-- Other /_agent/* shell assets (js/css/fonts) stay public; APIs remain authed separately.
--
-- Own these paths so webase webroot static cannot serve index.html without login
-- (onService: route.web first, then webfile.web).

local Auth = require "api_auth"
local lfs = require "lfs"
local mimetypes = require "mimetypes"

local function redirect_login(req, resp)
    local path = req.path or "/_agent/"
    resp:addheader("Location", "/_login.html?redirect=" .. path)
    resp:reply(302, "Found", "")
end

local function serve_web_agent_file(rel, resp)
    if not rel or rel:find("%.%./") or rel:find("/%.%.") or rel == ".." then
        resp:reply(400, "Bad Request", "")
        return
    end
    local fpath = (WORKDIR or "") .. "web/_agent/" .. rel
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

-- "" for /_agent or /_agent/; relative file for /_agent/...; nil if not under /_agent
local function agent_rel(path)
    if not path then return nil end
    path = path:match("^([^%?]+)") or path
    if path == "/_agent" or path == "/_agent/" then
        return ""
    end
    return path:match("^/_agent/(.+)$")
end

local function onGet(req, resp)
    local rel = agent_rel(req.path)
    if rel == nil then
        resp:reply(404, "Not Found", "")
        return
    end

    -- Entry documents require login (no anonymous agent UI shell).
    if rel == "" or rel == "index.html" then
        if not Auth.get_current_user(req, resp) then
            redirect_login(req, resp)
            return
        end
        if rel == "" then
            resp:addheader("Location", "/_agent/index.html")
            resp:reply(302, "Found", "")
            return
        end
        serve_web_agent_file("index.html", resp)
        return
    end

    serve_web_agent_file(rel, resp)
end

return {
    -- exact /_agent; pattern covers /_agent/ and children
    route = "/_agent",
    pattern = "^/_agent/",
    onGet = onGet,
}
