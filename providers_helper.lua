local json = require "fan.json"
local md5 = require "md5"

local M = {}

-- Validate optional authentication headers without allowing protocol overrides.
function M.validate_gemini_header(name, value)
    if (name == nil or name == "") and (value == nil or value == "") then return nil end
    if type(name) ~= "string" or type(value) ~= "string" or name == "" or value == "" then
        return "Gemini header name and value must both be provided"
    end
    local blocked = { ["content-type"] = true, ["content-length"] = true, host = true,
        connection = true, ["transfer-encoding"] = true, upgrade = true, trailer = true,
        te = true, ["keep-alive"] = true, ["proxy-connection"] = true }
    if not name:match("^[!#$%%&'*+%.%^_`|~%w%-]+$") or blocked[name:lower()]
        or value:find("[%z\1-\31\127]") then
        return "Invalid Gemini authentication header"
    end
    return nil
end

-- Generate a UUID v4-ish hex string (no dashes needed; just stable opaque id).
local function gen_id()
    local b = {}
    for i = 1, 16 do b[i] = string.format("%02x", math.random(0, 255)) end
    return table.concat(b)
end

-- Backfill a missing `id` and re-key later duplicates (e.g. legacy copies),
-- since id-keyed lookups (Copilot auth/tokens) would otherwise resolve to the
-- first match. A re-keyed Copilot duplicate drops tokens copied from the
-- source account and must sign in again.
-- Returns true if any provider was modified (caller should persist).
function M.ensure_ids(providers)
    if type(providers) ~= "table" then return false end
    local changed = false
    local seen = {}
    for _, p in ipairs(providers) do
        if type(p) == "table" then
            if not p.id or p.id == "" then
                p.id = gen_id()
                changed = true
            elseif seen[p.id] then
                p.id = gen_id()
                if p.type == "github-copilot" then
                    p.oauth_token = nil
                    p.copilot_token = nil
                    p.copilot_expires_at = nil
                end
                changed = true
            end
            seen[p.id] = true
        end
    end
    return changed
end

-- Validate AI providers array. Returns nil on success, error string on failure.
function M.validate_providers(providers)
    if type(providers) ~= "table" then return "providers must be an array" end
    local seen = {}
    for _, p in ipairs(providers) do
        if not p.name or p.name == "" then return "provider name is required" end
        if seen[p.name] then return "duplicate provider name: " .. p.name end
        seen[p.name] = true
        if p.type == "gemini" then
            local header_error = M.validate_gemini_header(p.gemini_header_name, p.gemini_header_value)
            if header_error then return header_error end
        end
        if p.type ~= "provider_group" then
            if not p.base_url or p.base_url == "" then return "base_url is required for: " .. p.name end
            if not p.max_tokens or tonumber(p.max_tokens) == nil then return "max_tokens is required for: " .. p.name end
            if p.type ~= "sap_ai_core" and (not p.api_key or p.api_key == "") then return "api_key is required for: " .. p.name end
            if p.type == "sap_ai_core" and (not p.client_id or p.client_id == "") then return "client_id is required for SAP AI Core: " .. p.name end
        else
            if not p.providers or type(p.providers) ~= "table" or #p.providers == 0 then
                return "provider_group requires at least one member: " .. p.name
            end
        end
    end
    return nil
end

-- Extract model names from a provider's models slots.
-- Returns a sorted array of model name strings.
function M.extract_models(provider)
    local models = {}
    local seen = {}
    local function add(id)
        if type(id) == "string" and id ~= "" and not seen[id] then
            seen[id] = true
            table.insert(models, id)
        end
    end
    if type(provider.models) == "table" then
        add(provider.models.text or provider.models.chat)
        add(provider.models.image)
        add(provider.models.video)
    end
    add(provider.model)
    table.sort(models)
    return models
end

function M.normalize_custom_models(p)
    if type(p) ~= "table" then return p end
    local models = json.array()
    if type(p.custom_models) == "table" then
        for _, model in ipairs(p.custom_models) do
            if type(model) == "string" and model ~= "" then
                table.insert(models, model)
            elseif type(model) == "table" and type(model.id) == "string" and model.id ~= "" then
                local safe = json.object()
                safe.id = model.id
                for _, key in ipairs({"name", "display_name", "context_length", "supports_tools", "preview", "max_output", "deployment_id"}) do
                    if model[key] ~= nil then safe[key] = model[key] end
                end
                table.insert(models, safe)
            end
        end
    end
    if #models > 0 or type(p.custom_models) == "table" then
        p.custom_models = models
    else
        p.custom_models = nil
    end
    p.allow_custom_model = nil
    return p
end

-- Normalize modalities + models on save (in-place). Safe for legacy providers.
function M.normalize_modality_fields(p)
    if type(p) ~= "table" or p.type == "provider_group" then return p end
    M.normalize_custom_models(p)
    local models = {}
    if type(p.models) == "table" then
        if type(p.models.text) == "string" and p.models.text ~= "" then
            models.text = p.models.text
        elseif type(p.models.chat) == "string" and p.models.chat ~= "" then
            models.text = p.models.chat
        end
        if type(p.models.image) == "string" and p.models.image ~= "" then
            models.image = p.models.image
        end
        if type(p.models.video) == "string" and p.models.video ~= "" then
            models.video = p.models.video
        end
    end
    if not models.text and type(p.model) == "string" and p.model ~= "" then
        models.text = p.model
    end
    if models.text then
        p.model = models.text
    end
    if models.text or models.image or models.video then
        p.models = models
    else
        p.models = nil
    end

    local mods = {}
    local seen = {}
    local function add_mod(m)
        if m == "chat" then m = "text" end
        if (m == "text" or m == "image" or m == "video") and not seen[m] then
            -- image/video only if model slot present
            if m ~= "text" and not models[m] then return end
            seen[m] = true
            mods[#mods + 1] = m
        end
    end
    if type(p.modalities) == "table" then
        for _, x in ipairs(p.modalities) do
            add_mod(tostring(x or ""))
        end
    end
    if #mods == 0 then
        add_mod("text")
        if models.image then add_mod("image") end
        if models.video then add_mod("video") end
    end
    p.modalities = mods
    return p
end

-- Preserve fail_count from old providers when replacing provider lists.
-- Modifies new_providers in-place, copying fail_count for matching names.
function M.preserve_fail_count(old_providers, new_providers)
    if not old_providers or not new_providers then return end
    local prev_fails = {}
    for _, p in ipairs(old_providers) do
        if p.name and p.fail_count then prev_fails[p.name] = p.fail_count end
    end
    for _, p in ipairs(new_providers) do
        if p.fail_count == nil and prev_fails[p.name] then
            p.fail_count = prev_fails[p.name]
        end
    end
end

-- Generate a deterministic ref ID for a provider (based on secret material).
-- Used by get/set provider APIs to allow updates without re-sending secrets.
function M.make_ref(p, idx, scope)
    local secret = p.api_key or p.client_secret or ""
    if #secret > 0 then
        return md5.new():update((scope or "") .. secret .. (p.name or "")):digest(false)
    end
    return string.format("nosecret_%s_%d", scope or "x", idx or 1)
end

-- Sanitize a single provider: return only safe fields + ref (no secrets).
function M.sanitize_one(p, idx)
    local safe = {
        id = p.id,
        ref = M.make_ref(p, idx),
        name = p.name, type = p.type, model = p.model,
        max_tokens = p.max_tokens, context_length = p.context_length,
        max_items = p.max_items,
        disabled = p.disabled, base_url = p.base_url,
    }
    if type(p.modalities) == "table" then safe.modalities = p.modalities end
    if type(p.models) == "table" then safe.models = p.models end
    if type(p.custom_models) == "table" then safe.custom_models = p.custom_models end
    return safe
end

-- Sanitize an array of providers.
function M.sanitize_list(providers)
    local safe = json.array()
    for i, p in ipairs(providers or {}) do
        table.insert(safe, M.sanitize_one(p, i))
    end
    return safe
end

-- Build ref→provider index from an old provider list.
function M.build_ref_index(old)
    local by_ref = {}
    for idx, p in ipairs(old or {}) do
        by_ref[M.make_ref(p, idx)] = p
    end
    return by_ref
end

-- Validate and merge new providers against old providers using ref system.
-- Returns merged array, or nil + error string.
-- - providers with ref: keep original as-is (ignore other fields)
-- - providers without ref: must have complete credentials; same-name overwrites existing
-- - old providers whose ref is omitted: removed (deletion)
function M.merge_providers(old, new_providers)
    local old_by_ref = M.build_ref_index(old)
    local merged = json.array()
    local merged_names = {}
    for _, p in ipairs(new_providers or {}) do
        if p.ref then
            local orig = old_by_ref[p.ref]
            if not orig then return nil, "invalid ref: " .. p.ref end
            merged_names[orig.name] = #merged
            table.insert(merged, orig)
        else
            if not p.name or p.name == "" then return nil, "name required for new providers" end
            if p.type == "gemini" then
                local header_error = M.validate_gemini_header(p.gemini_header_name, p.gemini_header_value)
                if header_error then return nil, header_error end
            end
            if p.type ~= "provider_group" then
                if not p.api_key or p.api_key == "" then
                    return nil, "api_key required for new provider: " .. p.name
                end
                if not p.base_url or p.base_url == "" then
                    return nil, "base_url required for new provider: " .. p.name
                end
            else
                if not p.providers or type(p.providers) ~= "table" or #p.providers == 0 then
                    return nil, "provider_group requires at least one member: " .. p.name
                end
            end
            if merged_names[p.name] then
                merged[merged_names[p.name] + 1] = p
            else
                merged_names[p.name] = #merged
                table.insert(merged, p)
            end
        end
    end
    return merged
end

return M
