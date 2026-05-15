local json = require "fan.json"

local function unauthorized(resp)
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(401, "Unauthorized", json.encode({error = "status token required"}))
end

local function onGet(req, resp)
    local expected = os.getenv("STATUS_TOKEN") or ""
    local auth = req.headers and (req.headers["Authorization"] or req.headers["authorization"]) or ""
    local supplied = auth:match("^Bearer%s+(.+)$")
    if expected == "" or supplied ~= expected then
        unauthorized(resp)
        return
    end

    local metrics = luan_process_metrics()
    metrics.ok = true
    resp:addheader("Cache-Control", "no-store")
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(200, "OK", json.encode(metrics))
end

return {route = "/_status", onGet = onGet}
