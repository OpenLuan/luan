-- Fake IM adapter for M0/M1 tests (no external network).
-- Module name: require("im_adapters_fake")

local json = require "fan.json"

local M = {
    id = "fake",
    label = "Fake (test)",
}

M.sent = json.array()
M.on_send = nil

function M.reset()
    M.sent = json.array()
    M.on_send = nil
end

function M.start(_account_cfg)
    return true
end

function M.stop(_account_id)
    return true
end

function M.send(outbound)
    if type(outbound) ~= "table" then
        return { ok = false, error = "outbound required" }
    end
    local copy = {
        channel = outbound.channel or "fake",
        account_id = outbound.account_id,
        peer_id = outbound.peer_id,
        text = outbound.text or "",
        kind = outbound.kind or "final",
        raw_ref = outbound.raw_ref,
        at = os.time(),
    }
    table.insert(M.sent, copy)
    if type(M.on_send) == "function" then
        pcall(M.on_send, copy)
    end
    return { ok = true, message_id = "fake-" .. tostring(#M.sent) }
end

return M
