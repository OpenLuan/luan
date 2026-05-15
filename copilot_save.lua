-- Resolve pending sign-ins without consuming them until persistence succeeds.
local providers = require "providers"
local M = {}

function M.resolve(scope, old_providers, new_providers, user_id)
    local commits = {}
    local old_by_id = {}
    for _, p in ipairs(old_providers or {}) do
        if p.type == "github-copilot" and p.id and p.id ~= "" then old_by_id[p.id] = p end
    end
    for _, p in ipairs(type(new_providers) == "table" and new_providers or {}) do
        if p.type == "github-copilot" and p.id and p.id ~= "" then
            local old = old_by_id[p.id]
            if old then
                if not p.oauth_token or p.oauth_token == "" then p.oauth_token = old.oauth_token end
                if not p.copilot_token or p.copilot_token == "" then p.copilot_token = old.copilot_token end
                if not p.copilot_expires_at then p.copilot_expires_at = old.copilot_expires_at end
            end
            local cop = providers.get("github-copilot")
            local key = scope .. ":" .. p.id
            local snapshot = cop and cop.resolve_authorized_session
                and cop.resolve_authorized_session(user_id, key)
            if snapshot then
                -- Never mix the previous account's bearer with the new OAuth token.
                p.oauth_token = snapshot.oauth_token
                p.copilot_token = snapshot.copilot_token
                p.copilot_expires_at = snapshot.copilot_expires_at
                commits[#commits + 1] = {cop = cop, key = key, snapshot = snapshot}
            end
        end
    end
    return function()
        for _, item in ipairs(commits) do
            item.cop.consume_authorized_session(user_id, item.key, item.snapshot)
        end
    end
end

return M
