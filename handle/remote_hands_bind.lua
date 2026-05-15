-- Confirm page for remote-hands device-code binding.
-- GET /_/remote-hands/bind?code=ABCD-EFGH
-- Unauthenticated users may load the page; approve API requires login (page redirects).

local lfs = require "lfs"

local PAGE_PATH = (WORKDIR or "") .. "web/_remote-hands/bind.html"

local function onGet(req, resp)
    local attr = lfs.attributes(PAGE_PATH)
    if not attr or attr.mode ~= "file" then
        resp:reply(404, "Not Found", "bind page missing")
        return
    end
    local f = io.open(PAGE_PATH, "rb")
    if not f then
        resp:reply(404, "Not Found", "")
        return
    end
    local content = f:read("*a")
    f:close()
    resp:addheader("Content-Type", "text/html; charset=UTF-8")
    resp:reply(200, "OK", content)
end

return {
    route = "/_/remote-hands/bind",
    pattern = "^/_/remote%-hands/bind",
    onGet = onGet,
}
