-- api_providers.lua: Provider-related handlers (fetch models, test connection,
-- MCP server test, exec_module, GitHub Copilot auth flow).
-- Extracted from handle.api to reduce local variable count.

local H = require "api_helpers"
local Auth = require "api_auth"
local Config = require "api_config"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local http = require "http_compat"
local providers_mod = require "providers"
local provider_persistence = require "provider_persistence"
local agent_tools = require "agent_tools"
local ai_stream = require "ai_streaming"

local SSL_SKIP_VERIFY = os.getenv("SSL_SKIP_VERIFY") == "1" and 0 or nil
local call_ai_api_streaming_impl = ai_stream.call_impl
local require_login = Auth.require_login
local read_config = Config.read_config
local write_config = Config.write_config
local get_user_config = Config.get_user_config
local execute_tool = agent_tools.execute_tool

local M = {}

-- ---------------------------------------------------------------------------
-- exec_module_handler
-- ---------------------------------------------------------------------------

function M.exec_module_handler(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    if not body or body == "" then
        H.error_resp(resp, 400, "body required")
        return
    end
    local ok, data = pcall(json.decode, body)
    if not ok or type(data) ~= "table" then
        H.error_resp(resp, 400, "invalid JSON")
        return
    end
    local result = execute_tool(slug, "exec_module", {
        module_name = data.module_name,
        method_name = data.method_name,
        args = data.args or {},
        timeout = data.timeout,
    }, {user_id = user.id})
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(200, "OK", result)
end

-- ---------------------------------------------------------------------------
-- execute_tool_handler — one agent tool under the live HTTP event loop
-- (CI / diagnostics; same loop as production chat tool calls)
-- ---------------------------------------------------------------------------

function M.execute_tool_handler(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    if not body or body == "" then
        return H.error_resp(resp, 400, "body required")
    end
    local ok, data = pcall(json.decode, body)
    if not ok or type(data) ~= "table" then
        return H.error_resp(resp, 400, "invalid JSON")
    end
    local name = data.name or data.tool
    if type(name) ~= "string" or name == "" then
        return H.error_resp(resp, 400, "name required")
    end
    local args = data.args
    if args == nil then args = data.arguments end
    if type(args) ~= "table" then args = json.object() end
    -- Same opts shape as chat tool path: user_id + thread_id + optional spill budget / provider.
    -- thread_id scopes session todos (main vs forks); omit → main (CI default).
    local tok, result = pcall(execute_tool, slug, name, args, {
        user_id = user.id,
        user_token = H.get_token_from_request(req),
        context_length = tonumber(data.context_length),
        provider_name = data.provider_name,
        thread_id = data.thread_id,
    })
    if not tok then
        return H.error_resp(resp, 500, tostring(result))
    end
    -- execute_tool already returns a JSON string (or error JSON); keep body as-is.
    if type(result) ~= "string" then
        result = json.encode(result)
    end
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(200, "OK", result)
end

-- ---------------------------------------------------------------------------
-- GitHub Copilot device-flow auth (per-provider, multi-account, global+user)
-- ---------------------------------------------------------------------------

local Cop = {}

function Cop.update_in_scope(user_id, scope, sel, updater)
    if scope == "global" then
        local cfg = read_config()
        local providers = cfg.ai_providers
        if type(providers) ~= "table" then return nil, "no global providers configured" end
        local target
        for _, p in ipairs(providers) do
            if H.match_provider(p, sel) then target = p; break end
        end
        if not target then return nil, "global provider not found" end
        if target.type ~= "github-copilot" then
            return nil, "provider is not github-copilot: " .. tostring(target.name)
        end
        local abort = updater(target)
        if abort then return nil, abort end
        if not write_config(cfg) then return nil, "failed to save global config" end
        return target
    end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if not db_user then return nil, "user not found" end
    local cok, prefs = pcall(json.decode, db_user.config or "{}")
    if not cok or type(prefs) ~= "table" then prefs = {} end
    local providers = prefs.ai_providers
    if type(providers) ~= "table" then return nil, "no user providers configured" end
    local target
    for _, p in ipairs(providers) do
        if H.match_provider(p, sel) then target = p; break end
    end
    if not target then return nil, "user provider not found" end
    if target.type ~= "github-copilot" then
        return nil, "provider is not github-copilot: " .. tostring(target.name)
    end
    local abort = updater(target)
    if abort then return nil, abort end
    ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user_id)
        if u then u.config = json.encode(prefs); u:update() end
    end)
    return target
end

function Cop.find_provider(user_id, scope, sel)
    if scope == "global" then
        local cfg = read_config()
        for _, p in ipairs(cfg.ai_providers or {}) do
            if p.type == "github-copilot" and H.match_provider(p, sel) then return p end
        end
        return nil, "global provider not found"
    end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if not db_user then return nil, "user not found" end
    local cok, prefs = pcall(json.decode, db_user.config or "{}")
    if not cok or type(prefs) ~= "table" then prefs = {} end
    for _, p in ipairs(prefs.ai_providers or {}) do
        if p.type == "github-copilot" and H.match_provider(p, sel) then return p end
    end
    return nil, "user provider not found"
end

-- Returns: sel (table with id/name), scope, key (string used for pending sessions)
function Cop.get_args(req, resp, data)
    data = data or H.parse_json_body(req, resp)
    if not data then return nil end
    local id = data.provider_id
    local name = data.provider_name
    if (not id or id == "") and (not name or name == "") then
        H.error_resp(resp, 400, "provider_id or provider_name is required")
        return nil
    end
    local scope = data.scope == "global" and "global" or "user"
    local sel = {id = id, name = name}
    local key = scope .. ":" .. ((id and id ~= "") and id or ("name:" .. name))
    return sel, scope, key
end

function Cop.device_code(req, resp)
    local user = require_login(req, resp); if not user then return end
    local sel, scope, key = Cop.get_args(req, resp); if not sel then return end
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    local copilot = providers_mod.get("github-copilot")
    local result, err = copilot.request_device_code(user.id, key)
    if not result then return H.error_resp(resp, 502, err or "device code failed") end
    H.json_resp(resp, result)
end

function Cop.poll(req, resp)
    local user = require_login(req, resp); if not user then return end
    local sel, scope, key = Cop.get_args(req, resp); if not sel then return end
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    local copilot = providers_mod.get("github-copilot")
    local result = copilot.poll_authorization(user.id, key)
    -- Authorization remains pending until a successful provider Save.
    -- Poll must never replace the saved account or clear the pending session.
    result.oauth_token = nil
    result.copilot_token = nil
    H.json_resp(resp, result)
end

function Cop.status(req, resp)
    local user = require_login(req, resp); if not user then return end
    local id = req.params and req.params.provider_id
    local name = req.params and req.params.provider_name
    local scope_p = req.params and req.params.scope
    if (not id or id == "") and (not name or name == "") then
        return H.error_resp(resp, 400, "provider_id or provider_name query parameter is required")
    end
    local scope = scope_p == "global" and "global" or "user"
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    local sel = {id = id, name = name}
    local key = scope .. ":" .. ((id and id ~= "") and id or ("name:" .. name))
    local copilot = providers_mod.get("github-copilot")
    local provider = Cop.find_provider(user.id, scope, sel)
    local pending = copilot.get_pending_session(user.id, key)
    local out = {
        authorized = provider ~= nil and provider.oauth_token ~= nil and provider.oauth_token ~= "",
        has_token = provider ~= nil and provider.copilot_token ~= nil and provider.copilot_token ~= "",
        token_expires_at = provider and provider.copilot_expires_at or nil,
        device_pending = pending ~= nil,
    }
    if pending then
        out.user_code = pending.user_code
        out.verification_uri = pending.verification_uri
        out.expires_at = pending.expires_at
        out.interval = pending.interval
        out.device_authorized = pending.status == "authorized"
    end
    H.json_resp(resp, out)
end

function Cop.quota(req, resp)
    local user = require_login(req, resp); if not user then return end
    local id = req.params and req.params.provider_id
    local name = req.params and req.params.provider_name
    if (not id or id == "") and (not name or name == "") then
        return H.error_resp(resp, 400, "provider_id or provider_name query parameter is required")
    end
    local scope = req.params and req.params.scope == "global" and "global" or "user"
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    local provider, err = Cop.find_provider(user.id, scope, {id = id, name = name})
    if not provider then return H.error_resp(resp, 404, err or "provider not found") end
    local copilot = providers_mod.get("github-copilot")
    local data, quota_err = copilot.fetch_quota(provider.oauth_token)
    if not data then return H.error_resp(resp, 502, quota_err or "failed to fetch Copilot quota") end
    H.json_resp(resp, data)
end

function Cop.logout(req, resp)
    local user = require_login(req, resp); if not user then return end
    local sel, scope, key = Cop.get_args(req, resp); if not sel then return end
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    local copilot = providers_mod.get("github-copilot")
    copilot.clear_pending(user.id, key)
    Cop.update_in_scope(user.id, scope, sel, function(p)
        p.oauth_token = nil
        p.copilot_token = nil
        p.copilot_expires_at = nil
    end)
    H.json_resp(resp, {ok = true})
end

-- Drop an unsaved sign-in when the editor is cancelled, so later Fetch/Test
-- calls fall back to the saved account. Saved tokens are left untouched.
function Cop.discard(req, resp)
    local user = require_login(req, resp); if not user then return end
    local sel, scope, key = Cop.get_args(req, resp); if not sel then return end
    if scope == "global" and user.role ~= "root" then
        return H.error_resp(resp, 403, "root required for global providers")
    end
    providers_mod.get("github-copilot").clear_pending(user.id, key)
    H.json_resp(resp, {ok = true})
end

-- Refreshes copilot_token for a provider table just before an AI call.
-- Persists the refreshed token back to its origin scope (global or user).
function Cop.refresh_token_if_needed(user_id, provider, force)
    if not provider or provider.type ~= "github-copilot" then return end
    local copilot = providers_mod.get("github-copilot")
    local token, expires_at, err = copilot.ensure_copilot_token(provider, force)
    if err or not token then return err or "failed to ensure copilot token" end
    if token == provider.copilot_token then return end
    provider.copilot_token = token
    provider.copilot_expires_at = expires_at
    local sel = {id = provider.id, name = provider.name}
    local found = Cop.find_provider(user_id, "global", sel)
    local scope = found and "global" or "user"
    Cop.update_in_scope(user_id, scope, sel, function(p)
        p.copilot_token = token
        p.copilot_expires_at = expires_at
    end)
end

-- ---------------------------------------------------------------------------
-- fetch_models
-- ---------------------------------------------------------------------------

function M.fetch_models(req, resp)
    local user = require_login(req, resp)
    if not user then return end

    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local provider_type = data.type or "openai"
    local base_url = (data.base_url or ""):gsub("/+$", "")
    local headers

    if provider_type == "gemini" then
        if base_url == "" then base_url = "https://generativelanguage.googleapis.com" end
        local header_error = require("providers_helper").validate_gemini_header(
            data.gemini_header_name, data.gemini_header_value)
        if header_error then return H.error_resp(resp, 400, header_error) end
        headers = providers_mod.get("gemini").build_headers({
            ai_gemini_header_name = data.gemini_header_name,
            ai_gemini_header_value = data.gemini_header_value,
        })
        local models, seen = json.array(), {}
        local page_token
        for page = 1, 20 do
            local url = base_url .. "/v1beta/models?pageSize=1000&key=" .. http.escape(data.api_key or "")
            if page_token then url = url .. "&pageToken=" .. http.escape(page_token) end
            local r = http.get({url = url, headers = headers, timeout = 15, ssl_verifypeer = SSL_SKIP_VERIFY})
            if r.error then return H.error_resp(resp, 400, "Request failed: " .. r.error) end
            if r.responseCode ~= 200 then return H.error_resp(resp, 400, "HTTP " .. tostring(r.responseCode)) end
            local decoded, result = pcall(json.decode, r.body)
            if not decoded or type(result) ~= "table" or type(result.models) ~= "table" then
                return H.error_resp(resp, 400, "Invalid response")
            end
            for _, m in ipairs(result.models) do
                if type(m) == "table" and type(m.name) == "string" then
                    local id = m.name:gsub("^models/", "")
                    if id ~= "" and not seen[id] then
                        seen[id] = true
                        table.insert(models, {id = id, name = m.displayName or id,
                            context_length = tonumber(m.inputTokenLimit), max_output = tonumber(m.outputTokenLimit)})
                    end
                end
            end
            local next_token = result.nextPageToken
            if type(next_token) ~= "string" or next_token == "" then break end
            if next_token == page_token or page == 20 then
                return H.error_resp(resp, 400, "Gemini model pagination limit exceeded")
            end
            page_token = next_token
        end
        table.sort(models, function(a, b) return a.id < b.id end)
        return H.json_resp(resp, {models = models})
    end

    -- SAP AI Core: deployments are the /v1/models equivalent. Reuse the OAuth
    -- deployment listing and expose it as a standard model list. The
    -- model->deployment_id map is returned as `deployments` so the client can
    -- store it internally (needed to build inference URLs); the user never
    -- edits deployment ids by hand.
    if provider_type == "sap_ai_core" then
        if not data.client_id or data.client_id == "" then
            return H.error_resp(resp, 400, "Client ID is required")
        end
        if not data.auth_url or data.auth_url == "" then
            return H.error_resp(resp, 400, "Auth URL is required")
        end
        if base_url == "" then
            return H.error_resp(resp, 400, "Base URL is required")
        end
        local sap = providers_mod.get("sap_ai_core")
        local deployments, derr, orchestration_deployments = sap.fetch_deployments({
            ai_auth_url = data.auth_url,
            ai_client_id = data.client_id,
            ai_client_secret = data.client_secret or "",
            ai_base_url = base_url,
            ai_resource_group = data.resource_group or "default",
        })
        if not deployments then
            return H.error_resp(resp, 400, derr or "failed to fetch deployments")
        end
        local models = json.array()
        for model_name, deployment_id in pairs(deployments) do
            table.insert(models, {id = model_name, name = model_name, deployment_id = deployment_id})
        end
        table.sort(models, function(a, b) return (a.id or "") < (b.id or "") end)
        return H.json_resp(resp, {
            models = models,
            deployments = deployments,
            orchestration_deployments = orchestration_deployments,
        })
    end

    if provider_type == "github-copilot" then
        if base_url == "" then base_url = "https://api.githubcopilot.com" end
        local copilot = providers_mod.get("github-copilot")
        local token, terr
        local sel_id = data.provider_id
        local sel_name = data.provider_name
        local scope = data.scope == "global" and "global" or "user"
        if sel_id and sel_id ~= "" then
            -- Signed in but not saved yet: use (and if needed re-exchange)
            -- the authorized session token instead of requiring a save.
            local key = scope .. ":" .. sel_id
            copilot.poll_authorization(user.id, key)
            token, terr = copilot.authorized_session_token(user.id, key)
        end
        if not token and not terr then
            local sel = {id = sel_id, name = sel_name}
            local provider = Cop.find_provider(user.id, scope, sel)
            if provider then
                local refresh_err = Cop.refresh_token_if_needed(user.id, provider)
                token, terr = provider.copilot_token, refresh_err
            else
                terr = "GitHub Copilot provider not found — save the provider after sign-in"
            end
        end
        if not token then
            return H.error_resp(resp, 400, terr or "GitHub Copilot not authorized")
        end
        headers = {
            ["Authorization"] = "Bearer " .. token,
            ["Content-Type"] = "application/json; charset=utf-8",
            ["Accept"] = "*/*",
            ["User-Agent"] = "GitHubCopilotChat/0.31.0",
            ["Copilot-Integration-Id"] = "vscode-chat",
            ["Editor-Version"] = "vscode/1.104.0",
            ["Editor-Plugin-Version"] = "copilot-chat/0.31.0",
            ["X-GitHub-Api-Version"] = "2025-05-01",
            ["Openai-Organization"] = "github-copilot",
        }
    elseif provider_type == "anthropic" then
        if base_url == "" then base_url = "https://api.anthropic.com" end
        -- Messages API is base/v1/messages; Models API is base/v1/models.
        headers = {
            ["x-api-key"] = data.api_key or "",
            ["anthropic-version"] = "2023-06-01",
            ["Content-Type"] = "application/json",
        }
    else
        if base_url == "" then return H.error_resp(resp, 400, "Base URL is required") end
        headers = {
            ["Authorization"] = "Bearer " .. (data.api_key or ""),
            ["Content-Type"] = "application/json",
        }
    end

    -- OpenAI-compatible: /models. Anthropic: /v1/models (same root as /v1/messages).
    local models_path = "/models"
    if provider_type == "anthropic" then
        models_path = "/v1/models"
    end

    local models = json.array()

    if provider_type == "anthropic" then
        -- Anthropic list is paginated (has_more / last_id). Follow after_id until done.
        -- Items: { type, id, display_name, created_at } — not OpenAI's owned_by/created.
        local after_id = nil
        local seen = {}
        local max_pages = 20
        for _ = 1, max_pages do
            local url = base_url .. models_path .. "?limit=100"
            if after_id and after_id ~= "" then
                -- Model ids are [A-Za-z0-9._-]; encode reserved query chars just in case.
                local enc = tostring(after_id):gsub("([^%w%-%._~])", function(ch)
                    return string.format("%%%02X", string.byte(ch))
                end)
                url = url .. "&after_id=" .. enc
            end
            local r = http.get({
                url = url,
                headers = headers,
                timeout = 15,
                ssl_verifypeer = SSL_SKIP_VERIFY,
            })
            if r.error then return H.error_resp(resp, 400, "Request failed: " .. r.error) end
            if r.responseCode ~= 200 then
                return H.error_resp(resp, 400, "HTTP " .. tostring(r.responseCode))
            end
            local ok2, result = pcall(json.decode, r.body)
            if not ok2 or type(result) ~= "table" then
                return H.error_resp(resp, 400, "Invalid response")
            end
            local list = result.data
            if type(list) == "table" then
                for _, m in ipairs(list) do
                    if type(m) == "table" and m.id and not seen[m.id] then
                        seen[m.id] = true
                        table.insert(models, {
                            id = m.id,
                            name = m.display_name or m.name or m.id,
                            display_name = m.display_name,
                            created_at = m.created_at,
                        })
                    end
                end
            end
            if not result.has_more then break end
            local next_after = result.last_id
            if not next_after or next_after == "" or next_after == after_id then break end
            after_id = next_after
        end
        table.sort(models, function(a, b) return (a.id or "") < (b.id or "") end)
        return H.json_resp(resp, {models = models})
    end

    local r = http.get({
        url = base_url .. models_path,
        headers = headers,
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })

    if r.error then return H.error_resp(resp, 400, "Request failed: " .. r.error) end
    if r.responseCode ~= 200 then return H.error_resp(resp, 400, "HTTP " .. tostring(r.responseCode)) end

    local ok2, result = pcall(json.decode, r.body)
    if not ok2 or type(result) ~= "table" then return H.error_resp(resp, 400, "Invalid response") end

    local list = result.data or result
    if type(list) == "table" then
        for _, m in ipairs(list) do
            if type(m) == "table" and m.id then
                if provider_type == "github-copilot" then
                    local caps = m.capabilities or {}
                    local limits = caps.limits or {}
                    local supports = caps.supports or {}
                    table.insert(models, {
                        id = m.id,
                        name = m.name,
                        vendor = m.vendor,
                        context_length = limits.max_prompt_tokens or limits.max_context_window_tokens,
                        max_output = limits.max_output_tokens,
                        supports_tools = supports.tool_calls,
                        supports_vision = supports.vision,
                        min_thinking_budget = supports.min_thinking_budget,
                        max_thinking_budget = supports.max_thinking_budget,
                        adaptive_thinking = supports.adaptive_thinking,
                        reasoning_effort = supports.reasoning_effort,
                        supported_endpoints = m.supported_endpoints,
                        preview = m.preview,
                    })
                else
                    -- OpenAI-compatible: keep model metadata so the admin UI can
                    -- auto-fill context length / max output on selection. Some
                    -- servers report context_length, others max_context_length or
                    -- max_model_len (e.g. MTPLX local server).
                    local ctx = tonumber(m.context_length or m.max_context_length or m.max_model_len)
                    local max_out = tonumber(m.max_output_tokens or m.max_completion_tokens)
                    table.insert(models, {
                        id = m.id,
                        name = m.name or m.id,
                        context_length = ctx,
                        max_output = max_out,
                    })
                end
            end
        end
    end
    table.sort(models, function(a, b) return (a.id or "") < (b.id or "") end)
    H.json_resp(resp, {models = models})
end

-- ---------------------------------------------------------------------------
-- test_provider_connection
-- ---------------------------------------------------------------------------

function M.test_provider_connection(req, resp)
    local user = require_login(req, resp)
    if not user then return end

    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local provider_type = data.type or "openai"
    if provider_type == "gemini" then
        local header_error = require("providers_helper").validate_gemini_header(
            data.gemini_header_name, data.gemini_header_value)
        if header_error then return H.error_resp(resp, 400, header_error) end
    end
    local modality = data.modality or "text"
    if modality == "chat" then modality = "text" end
    local opts = data.opts or {}
    local max_tokens_key = opts.max_tokens_key
    -- Auto-detect: o1/o3/o4 models require max_completion_tokens
    if not max_tokens_key and data.model and data.model:match("^o[%d]") then
        max_tokens_key = "max_completion_tokens"
    end
    local test_config = {
        ai_api_key = data.api_key or "",
        ai_model = data.model or "",
        ai_base_url = data.base_url or "",
        ai_provider_type = provider_type,
        ai_headers = data.headers or nil,
        ai_gemini_header_name = data.gemini_header_name,
        ai_gemini_header_value = data.gemini_header_value,
        ai_request_options = opts,
        ai_max_tokens = tonumber(data.max_tokens) or nil,
        ai_max_tokens_key = max_tokens_key,
    }

    if provider_type == "sap_ai_core" then
        test_config.ai_auth_url = data.auth_url or ""
        test_config.ai_client_id = data.client_id or ""
        test_config.ai_client_secret = data.client_secret or ""
        test_config.ai_resource_group = data.resource_group or "default"
        test_config.ai_deployments = data.deployments
        test_config.ai_sap_api_mode = data.api_mode or "deployment"
        test_config.ai_orchestration_url = data.orchestration_url
        test_config.ai_orchestration_config = data.orchestration_config
        test_config.ai_orchestration_placeholders = data.orchestration_placeholders
    elseif provider_type == "github-copilot" then
        -- Resolve copilot_token from pending authorized session or saved provider.
        local copilot = providers_mod.get("github-copilot")
        local sel_id = data.provider_id
        local sel_name = data.provider_name
        local scope = data.scope == "global" and "global" or "user"
        local token, terr
        if sel_id and sel_id ~= "" then
            local key = scope .. ":" .. sel_id
            copilot.poll_authorization(user.id, key)
            token, terr = copilot.authorized_session_token(user.id, key)
        end
        if not token and not terr then
            local provider = Cop.find_provider(user.id, scope, {id = sel_id, name = sel_name})
            if provider then
                local refresh_err = Cop.refresh_token_if_needed(user.id, provider)
                token, terr = provider.copilot_token, refresh_err
            else
                terr = "GitHub Copilot provider not found — save the provider after sign-in"
            end
        end
        if not token then
            return H.error_resp(resp, 400, terr or "GitHub Copilot not authorized")
        end
        test_config.ai_copilot_token = token
        test_config.ai_copilot_api_mode = data.copilot_api_mode or "responses"
    end

    -- For image/video modality, pick the model from the matching slot when
    -- the caller sends models map instead of a single model field.
    if modality == "image" or modality == "video" then
        if type(data.models) == "table" and data.models[modality] and data.models[modality] ~= "" then
            test_config.ai_model = data.models[modality]
        end
    end

    if test_config.ai_model == "" then
        return H.error_resp(resp, 400, "Model is required")
    end

    if provider_type == "sap_ai_core" then
        if not test_config.ai_client_id or test_config.ai_client_id == "" then
            return H.error_resp(resp, 400, "Client ID is required")
        end
        if not test_config.ai_auth_url or test_config.ai_auth_url == "" then
            return H.error_resp(resp, 400, "Auth URL is required")
        end
    end

    if provider_type ~= "github-copilot" then
        if not test_config.ai_base_url or test_config.ai_base_url == "" then
            return H.error_resp(resp, 400, "Base URL is required")
        end
    end

    -- Dispatch by modality
    if modality == "image" or modality == "video" then
        local adapter = providers_mod.get(provider_type)
        if not adapter then
            return H.error_resp(resp, 400, "Unknown provider type: " .. tostring(provider_type))
        end

        -- Video poll-only: client already has a task id and wants progress/result.
        if modality == "video" and type(data.task_id) == "string" and data.task_id ~= "" then
            if type(adapter.poll_video) ~= "function" then
                return H.error_resp(resp, 400, "Provider type '" .. provider_type .. "' does not support video poll")
            end
            local res, merr = adapter.poll_video(test_config, data.task_id)
            if merr then
                return H.error_resp(resp, 400, tostring(merr))
            end
            H.json_resp(resp, {
                ok = true,
                modality = "video",
                model = res.model or test_config.ai_model,
                id = res.id or data.task_id,
                urls = res.video_urls or json.array(),
                cover_urls = res.cover_urls or json.array(),
                task_status = res.task_status,
                progress = res.progress,
                done = res.done == true,
                success = res.success == true,
                -- OpenAI Sora content endpoint needs Bearer; browser <video> cannot.
                content_auth = res.content_auth == true or nil,
            })
            return
        end

        local method_name = (modality == "image") and "generate_image" or "generate_video"
        if type(adapter[method_name]) ~= "function" then
            return H.error_resp(resp, 400, "Provider type '" .. provider_type .. "' does not support " .. modality .. " generation")
        end
        local req_args = {
            prompt = (type(data.prompt) == "string" and data.prompt ~= "") and data.prompt or "test",
            model = test_config.ai_model,
        }
        -- Image/video test: create only by default; frontend polls video for progress.
        if modality == "video" then
            if data.wait == true then
                req_args.wait = true
                req_args.max_wait = tonumber(data.max_wait) or 180
                req_args.poll_interval = tonumber(data.poll_interval) or 5
            else
                req_args.wait = false
            end
        end
        local res, merr = adapter[method_name](test_config, req_args)
        if merr then
            return H.error_resp(resp, 400, tostring(merr))
        end
        H.json_resp(resp, {
            ok = true,
            modality = modality,
            model = res.model or test_config.ai_model,
            id = res.id,
            urls = res.urls or res.video_urls or json.array(),
            cover_urls = res.cover_urls or json.array(),
            task_status = res.task_status,
            progress = res.progress,
            done = res.done == true,
            success = res.success == true,
            waited = res.waited,
            timed_out = res.timed_out,
            content_auth = res.content_auth == true or nil,
        })
        return
    end

    -- Default: text modality test (custom prompt optional)
    test_config.ai_retries = 0
    local text_prompt = (type(data.prompt) == "string" and data.prompt ~= "")
        and data.prompt or "What model are you?"
    local messages = {{role = "user", content = text_prompt}}
    local test_tools = json.array({
        {type = "function", ["function"] = {name = "test_tool", description = "A test tool", parameters = {type = "object", properties = json.object(), required = json.array()}}}
    })
    local noop = function() end
    local result, err, _, usage = call_ai_api_streaming_impl(test_config, messages, test_tools, noop, nil)

    -- Update fail_count on persisted provider (only for group member tests)
    local prov_name = data.name
    local prov_scope = data.scope  -- "global" or "user"
    if prov_name and prov_scope then
        if err then
            -- Read current fail_count and increment
            local current_count = 0
            if prov_scope == "global" then
                local cfg = read_config()
                for _, p in ipairs(cfg.ai_providers or {}) do
                    if p.name == prov_name then current_count = p.fail_count or 0; break end
                end
            else
                local ucfg = get_user_config(user.id)
                for _, p in ipairs(ucfg.ai_providers or {}) do
                    if p.name == prov_name then current_count = p.fail_count or 0; break end
                end
            end
            local dirty = { [prov_name] = { scope = prov_scope, fail_count = current_count + 1 } }
            provider_persistence.persist(user.id, dirty)
        else
            -- Success: clear fail_count
            local dirty = { [prov_name] = { scope = prov_scope, fail_count = 0 } }
            provider_persistence.persist(user.id, dirty)
        end
    end

    if err then
        return H.error_resp(resp, 400, err)
    end

    local content = ""
    if result then
        content = result.content or result.text or ""
    end
    local tokens = usage and usage.total_tokens or (result and result.usage and result.usage.total_tokens) or 0

    H.json_resp(resp, {ok = true, modality = "text", content = content, tokens = tokens})
end

-- ---------------------------------------------------------------------------
-- test_mcp_server
-- ---------------------------------------------------------------------------

function M.test_mcp_server(req, resp)
    local user = require_login(req, resp)
    if not user then return end

    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local server_name = type(data.name) == "string" and data.name or nil
    local transport = data.transport or "stdio"

    local reused = false
    local client, cerr

    if transport == "root" then
        local token_id = tonumber(data.token_id)
        if not token_id or token_id < 1 or token_id ~= math.floor(token_id) then
            return H.error_resp(resp, 400, "token_id required")
        end
        local mcp_root = require "mcp_client_root"
        client, cerr = mcp_root.connect({user_id = user.id, token_id = token_id})
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "git" then
        -- Git transport is builtin, list tools from the static definition
        local mcp_git = require "mcp_client_git"
        client, cerr = mcp_git.connect({cwd = "/tmp", skip_check = true, clientInfo = {name = "luan-mcp-test", version = "1.0"}})
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "gh" then
        -- GitHub CLI transport is builtin (requires `gh` on PATH at call time)
        local mcp_gh = require "mcp_client_gh"
        client, cerr = mcp_gh.connect({cwd = "/tmp", clientInfo = {name = "luan-mcp-test", version = "1.0"}})
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "ssh" then
        -- SSH service: list tools only (host/key supplied per tool call by agent).
        -- Use a throwaway cwd; connect checks ssh on PATH + sandbox root presence.
        local mcp_ssh = require "mcp_client_ssh"
        local test_cwd = "/tmp"
        client, cerr = mcp_ssh.connect({
            cwd = test_cwd,
            config = type(data) == "table" and data or nil,
            clientInfo = {name = "luan-mcp-test", version = "1.0"},
        })
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "chrome-devtools" then
        -- Built-in chrome-devtools client. Does not require Chrome running for
        -- list_tools() (schema is static). default_endpoint is validated here.
        local default_endpoint = data.default_endpoint
        if default_endpoint ~= nil and default_endpoint ~= "" then
            if type(default_endpoint) ~= "string" or not default_endpoint:match("^https?://") then
                return H.error_resp(resp, 400, "default_endpoint must start with http:// or https://")
            end
        end
        local mcp_cdt = require "mcp_client_chrome_devtools"
        client, cerr = mcp_cdt.connect({
            default_endpoint = default_endpoint,
            clientInfo = {name = "luan-mcp-test", version = "1.0"},
        })
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "http" or transport == "streamable-http" then
        local url = data.url
        if type(url) ~= "string" or url == "" then return H.error_resp(resp, 400, "url required") end
        local headers = data.headers
        if type(headers) ~= "table" then headers = nil end

        local mcp_http = require "mcp_client_http"
        client, cerr = mcp_http.connect({
            url = url,
            headers = headers,
            transport = transport,
            clientInfo = {name = "luan-mcp-test", version = "1.0"},
        })
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    elseif transport == "site-streamable" then
        local site_slug = data.site_slug
        if type(site_slug) ~= "string" or site_slug == "" then return H.error_resp(resp, 400, "site_slug required") end
        local mcp_site = require "mcp_client_site"
        client, cerr = mcp_site.connect({
            user_id = user.id,
            site_slug = site_slug,
            path = data.path or "mcp",
            init_timeout = 10,
            clientInfo = {name = "luan-mcp-test", version = "1.0"},
        })
        if not client then
            return H.json_resp(resp, {ok = false, error = tostring(cerr)})
        end
    else
        local command = data.command
        if type(command) ~= "string" or command == "" then return H.error_resp(resp, 400, "command required") end
        if command:find("%s") then
            return H.json_resp(resp, {ok = false, error = "Command must be a single executable (no spaces). Put arguments in the Arguments field, one per line.\n\nExample:\n  Command:   xcrun\n  Arguments: mcpbridge"})
        end
        local args = data.args or {}
        if type(args) ~= "table" then args = {} end
        local env = data.env
        if type(env) ~= "table" then env = nil end

        if server_name and agent_tools.get_existing_mcp_client then
            client = agent_tools.get_existing_mcp_client(server_name, command, args, env)
            if client then reused = true end
        end

        if not client then
            local resolved = H.resolve_command(command)
            if not resolved then
                return H.json_resp(resp, {ok = false, error = "command not found in PATH: " .. command})
            end

            local cmd = {resolved}
            for _, a in ipairs(args) do table.insert(cmd, tostring(a)) end

            local mcp_client = require "mcp_client"
            client, cerr = mcp_client.connect({
                command = cmd,
                env = env,
                clientInfo = {name = "luan-mcp-test", version = "1.0"},
            })
            if not client then
                local msg = tostring(cerr)
                if msg:find("No such file or directory", 1, true) then
                    msg = msg .. "\n\nNote: the file '" .. resolved .. "' exists, so this likely means a shebang interpreter (#!...) is missing, or a dynamic library can't be found. Try running the command in Terminal to see the real error."
                end
                return H.json_resp(resp, {ok = false, error = msg})
            end
        end
    end

    local log_user_id = user.id
    local log_slug = type(data.site_slug) == "string" and data.site_slug or nil
    if agent_tools.log_mcp_call then
        agent_tools.log_mcp_call("test_list_tools", server_name or transport, nil, nil, log_user_id, log_slug)
    end
    local tools, terr = client:list_tools()
    local server_info = client._server_info or {}
    if not tools then
        if agent_tools.log_mcp_call then
            agent_tools.log_mcp_call("test_list_tools", server_name or transport, nil, "error=" .. tostring(terr), log_user_id, log_slug)
        end
        if not reused then pcall(function() client:close() end) end
        return H.json_resp(resp, {ok = false, error = "tools/list failed: " .. tostring(terr)})
    end
    if agent_tools.log_mcp_call then
        agent_tools.log_mcp_call("test_list_tools", server_name or transport, nil, "ok", log_user_id, log_slug)
    end

    -- Only stdio/http clients are pooled under bare server_name for Test Connection reuse.
    -- cwd/user-scoped transports are built by get_mcp_client from saved config.
    local skip_register = (transport == "root" or transport == "git" or transport == "gh" or transport == "ssh"
        or transport == "chrome-devtools" or transport == "curl-impersonate"
        or transport == "site-streamable")
    if not reused and server_name and not skip_register and agent_tools.register_mcp_client then
        agent_tools.register_mcp_client(server_name, command, args, env, client)
    elseif not reused then
        pcall(function() client:close() end)
    end

    local tool_names = {}
    for _, t in ipairs(tools) do table.insert(tool_names, t.name) end
    H.json_resp(resp, {
        ok = true,
        reused = reused,
        server_name = server_info.name,
        server_version = server_info.version,
        tool_count = #tools,
        tools = tool_names,
    })
end

-- ---------------------------------------------------------------------------
-- restart_mcp_server
-- ---------------------------------------------------------------------------

function M.restart_mcp_server(req, resp)
    local user = require_login(req, resp)
    if not user then return end

    local data = H.parse_json_body(req, resp)
    if not data then return end

    local server_name = data.name
    if type(server_name) ~= "string" or server_name == "" then
        return H.error_resp(resp, 400, "name required")
    end

    -- Close existing connection (kills the process for stdio)
    if agent_tools.get_existing_mcp_client then
        local existing = agent_tools.get_existing_mcp_client(server_name)
        if existing then
            pcall(function() existing:close() end)
        end
    end
    -- Remove from cache so next call triggers fresh connect
    if agent_tools.drop_mcp_client then
        agent_tools.drop_mcp_client(server_name)
    end

    H.json_resp(resp, {ok = true})
end

-- ---------------------------------------------------------------------------
-- Route handler wrappers for Copilot endpoints
-- ---------------------------------------------------------------------------

function M.copilot_device_code(req, resp)
    return Cop.device_code(req, resp)
end

function M.copilot_poll(req, resp)
    return Cop.poll(req, resp)
end

function M.copilot_status(req, resp)
    return Cop.status(req, resp)
end

function M.copilot_quota(req, resp)
    return Cop.quota(req, resp)
end

function M.copilot_logout(req, resp)
    return Cop.logout(req, resp)
end

function M.copilot_discard(req, resp)
    return Cop.discard(req, resp)
end

-- Exported for use in call_ai_api_streaming and other chat code
function M.refresh_copilot_token_if_needed(user_id, provider)
    return Cop.refresh_token_if_needed(user_id, provider)
end

return M
