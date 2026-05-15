local M = {}
local cache = {}

local VALID_MODALITY = { text = true, image = true, video = true }

function M.get(provider_type)
    provider_type = provider_type or "openai"
    if not cache[provider_type] then
        cache[provider_type] = require("providers." .. provider_type)
    end
    return cache[provider_type]
end

-- ---------------------------------------------------------------------------
-- Modalities + models slots (text / image / video)
-- Truth: non-empty models.<slot> implies support; modalities[] can restrict.
-- Legacy: only `model` → text only.
-- ---------------------------------------------------------------------------

local function non_empty_str(s)
    return type(s) == "string" and s ~= "" and s or nil
end

--- Normalize models map from provider. Returns plain table (may be empty).
function M.models_map(provider)
    local out = {}
    if type(provider) ~= "table" then return out end
    local m = provider.models
    if type(m) == "table" then
        out.text = non_empty_str(m.text) or non_empty_str(m.chat)
        out.image = non_empty_str(m.image)
        out.video = non_empty_str(m.video)
    end
    if not out.text then
        out.text = non_empty_str(provider.model)
    end
    return out
end

--- Model id for a modality, or nil if unset.
function M.model_for(provider, modality)
    modality = modality or "text"
    if modality == "chat" then modality = "text" end
    if not VALID_MODALITY[modality] then return nil end
    local map = M.models_map(provider)
    return map[modality]
end

--- Effective modalities list (array). Always returns at least something sensible.
-- Priority: explicit modalities[] (filtered to valid + has model when required)
-- else derive from models.* / model.
function M.effective_modalities(provider)
    local map = M.models_map(provider)
    local declared = nil
    if type(provider) == "table" and type(provider.modalities) == "table" then
        declared = {}
        for _, x in ipairs(provider.modalities) do
            local m = tostring(x or "")
            if m == "chat" then m = "text" end
            if VALID_MODALITY[m] then
                declared[#declared + 1] = m
            end
        end
        if #declared == 0 then declared = nil end
    end

    local out = {}
    local seen = {}
    local function add(mod)
        if not mod or seen[mod] then return end
        -- text: allow if model exists OR nothing configured yet (legacy chat provider)
        if mod == "text" then
            seen[mod] = true
            out[#out + 1] = mod
            return
        end
        if map[mod] then
            seen[mod] = true
            out[#out + 1] = mod
        end
    end

    if declared then
        for _, mod in ipairs(declared) do
            add(mod)
        end
    else
        add("text")
        if map.image then add("image") end
        if map.video then add("video") end
    end

    if #out == 0 then
        out[1] = "text"
    end
    return out
end

function M.supports_modality(provider, modality)
    modality = modality or "text"
    if modality == "chat" then modality = "text" end
    if not VALID_MODALITY[modality] then return false end
    local mods = M.effective_modalities(provider)
    local allowed = false
    for _, m in ipairs(mods) do
        if m == modality then allowed = true; break end
    end
    if not allowed then return false end
    if modality == "text" then
        -- text allowed even if model filled later by UI default; prefer has model
        return true
    end
    return M.model_for(provider, modality) ~= nil
end

--- Pick a provider from list.
-- opts.name: exact name (optional)
-- opts.modality: text|image|video (default text)
-- opts.allow_disabled: include disabled (default false)
-- Returns provider table or nil, err
function M.pick_provider(providers, opts)
    opts = opts or {}
    local modality = opts.modality or "text"
    if modality == "chat" then modality = "text" end
    if type(providers) ~= "table" then
        return nil, "no providers"
    end

    local function ok_disabled(p)
        if opts.allow_disabled then return true end
        return not p.disabled
    end

    if type(opts.name) == "string" and opts.name ~= "" then
        for _, p in ipairs(providers) do
            if type(p) == "table" and p.name == opts.name then
                if not ok_disabled(p) then
                    return nil, "provider disabled: " .. opts.name
                end
                if not M.supports_modality(p, modality) then
                    return nil, "provider does not support modality " .. modality .. ": " .. opts.name
                end
                return p
            end
        end
        return nil, "provider not found: " .. opts.name
    end

    for _, p in ipairs(providers) do
        if type(p) == "table" and ok_disabled(p) and M.supports_modality(p, modality) then
            -- For image/video require a concrete model slot
            if modality == "text" or M.model_for(p, modality) then
                return p
            end
        end
    end
    return nil, "no provider supports modality: " .. modality
end

--- Apply a single provider's fields to a config table.
-- model_override: explicit model string (chat request model)
-- opts.modality: which models.* slot to use when override absent (default text)
function M.apply_to_config(provider, config, model_override, opts)
    opts = opts or {}
    local modality = opts.modality or "text"
    if modality == "chat" then modality = "text" end

    config.ai_api_key = provider.api_key
    config.ai_base_url = provider.base_url
    config.ai_provider_type = provider.type or "openai"
    config.ai_provider_name = provider.name or ""
    config.ai_gemini_header_name = provider.gemini_header_name
    config.ai_gemini_header_value = provider.gemini_header_value
    config.ai_max_tokens = tonumber(provider.max_tokens) or nil
    config.ai_context_length = tonumber(provider.context_length) or nil
    config.ai_prompt_cache_ttl = tonumber(provider.prompt_cache_ttl) or nil
    -- Optional message-count cap (some providers reject > N messages, e.g.
    -- "messages exceeds 512 items"). Drives an item-count-based compact.
    config.ai_max_items = tonumber(provider.max_items) or nil
    config.ai_headers = provider.headers or nil
    config.ai_modality = modality

    local popts = type(provider.opts) == "table" and provider.opts or {}
    config.ai_request_options = popts
    config.ai_temperature = tonumber(popts.temperature) or nil
    config.ai_top_p = tonumber(popts.top_p) or nil
    config.ai_max_tokens_key = popts.max_tokens_key or nil

    -- GLM defaults
    if provider.type == "glm" then
        if not config.ai_base_url or config.ai_base_url == "" then
            config.ai_base_url = "https://open.bigmodel.cn/api/paas/v4"
        end
        if not config.ai_max_tokens_key or config.ai_max_tokens_key == "" then
            config.ai_max_tokens_key = "max_tokens"
        end
    end

    -- Grok Console defaults
    if provider.type == "grok-console" then
        if not config.ai_base_url or config.ai_base_url == "" then
            config.ai_base_url = "https://console.x.ai/v1"
        end
    end

    if provider.type == "sap_ai_core" then
        config.ai_auth_url = provider.auth_url
        config.ai_client_id = provider.client_id
        config.ai_client_secret = provider.client_secret
        config.ai_resource_group = provider.resource_group
        config.ai_deployments = provider.deployments
        config.ai_sap_api_mode = provider.api_mode or "deployment"
        config.ai_orchestration_url = provider.orchestration_url
        config.ai_orchestration_config = provider.orchestration_config
        config.ai_orchestration_placeholders = provider.orchestration_placeholders
    elseif provider.type == "github-copilot" then
        config.ai_copilot_token = provider.copilot_token
        config.ai_copilot_oauth_token = provider.oauth_token
        config.ai_copilot_expires_at = provider.copilot_expires_at
        config.ai_copilot_api_mode = provider.copilot_api_mode or "responses"
    end

    local slot_model = M.model_for(provider, modality)
    config.ai_model = non_empty_str(model_override)
        or slot_model
        or nil

    if provider.type == "glm" and (not config.ai_model or config.ai_model == "") then
        if modality == "image" then
            config.ai_model = "cogview-3-plus"
        elseif modality == "video" then
            config.ai_model = "cogvideox-2"
        else
            config.ai_model = "glm-4-flash"
        end
    end

    if provider.type == "grok-console" and (not config.ai_model or config.ai_model == "") then
        if modality == "image" then
            config.ai_model = "grok-imagine-image"
        elseif modality == "video" then
            config.ai_model = "grok-imagine-video"
        else
            config.ai_model = "grok-4.5"
        end
    end

    if (provider.type == "openai" or provider.type == "openai-responses")
        and (not config.ai_model or config.ai_model == "") then
        if modality == "image" then
            config.ai_model = "gpt-image-1"
        elseif modality == "video" then
            config.ai_model = "sora-2"
        end
        -- text: leave unset so apply still errors unless user configured model
    end

    if not config.ai_model or config.ai_model == "" then
        return nil, "model not configured"
    end
    return true
end

return M
