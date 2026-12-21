-- github-copilot.lua — GitHub Copilot provider (multi-account)
--
-- Per-provider token storage: each provider config in user prefs holds its own
--   oauth_token, copilot_token, copilot_expires_at
-- so multiple GitHub accounts can coexist (work, personal, etc.).
--
-- Device-flow pending state is kept in module memory (keyed by user+provider)
-- because it's short-lived and not worth persisting.
--
-- The chat endpoint is the OpenAI Responses API (/v1/responses); we delegate
-- request/stream/parse to providers.openai-responses and only override URL
-- + Copilot bearer/signature headers.

local json = require "fan.json"
local http = require "http_compat"
local openai = require "providers.openai"
local openai_responses = require "providers.openai-responses"
local anthropic = require "providers.anthropic"
local md5 = require "md5"
local SSL_SKIP_VERIFY = os.getenv("SSL_SKIP_VERIFY") == "1" and 0 or nil

local M = {}

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------

local CLIENT_ID = "Iv1.b507a08c87ecfe98"
local SCOPE = "read:user"

local DEVICE_CODE_URL = "https://github.com/login/device/code"
local OAUTH_TOKEN_URL = "https://github.com/login/oauth/access_token"
local COPILOT_TOKEN_URL = "https://api.github.com/copilot_internal/v2/token"
local COPILOT_QUOTA_URL = "https://api.github.com/copilot_internal/user"
local DEFAULT_BASE_URL = "https://api.githubcopilot.com"

local TOKEN_REFRESH_MARGIN = 300   -- refresh 5 min before expiry
local DEVICE_TIMEOUT = 900
local DEVICE_MAX_INTERVAL = 30

-- ---------------------------------------------------------------------------
-- Pending device-flow sessions (in-memory, not persisted)
--   key = user_id .. ":" .. provider_name
--   value = {device_code, user_code, verification_uri, expires_at, interval}
-- ---------------------------------------------------------------------------
local pending_sessions = {}

local function pkey(user_id, provider_name)
    return tostring(user_id) .. ":" .. tostring(provider_name)
end

-- ---------------------------------------------------------------------------
-- Device flow (returns plain data; caller persists tokens to provider config)
-- ---------------------------------------------------------------------------

function M.request_device_code(user_id, provider_name)
    local key = pkey(user_id, provider_name)
    local request = {status = "requesting", expires_at = os.time() + DEVICE_TIMEOUT}
    pending_sessions[key] = request
    local r = http.post({
        url = DEVICE_CODE_URL,
        headers = {
            ["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8",
            ["Accept"] = "application/json",
        },
        body = "client_id=" .. CLIENT_ID .. "&scope=" .. SCOPE,
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })
    if pending_sessions[key] ~= request then return nil, "Sign-in request cancelled" end
    if r.error then
        pending_sessions[key] = nil
        return nil, "Failed to contact GitHub: " .. tostring(r.error)
    end
    if r.responseCode ~= 200 then
        pending_sessions[key] = nil
        return nil, "GitHub HTTP " .. tostring(r.responseCode)
    end
    local ok, data = pcall(json.decode, r.body)
    if not ok or type(data) ~= "table" or not data.device_code then
        pending_sessions[key] = nil
        return nil, "Invalid response from GitHub"
    end
    local interval = math.min((data.interval or 5), DEVICE_MAX_INTERVAL)
    local expires_at = os.time() + (data.expires_in or DEVICE_TIMEOUT)
    if pending_sessions[key] ~= request then return nil, "Sign-in request cancelled" end
    pending_sessions[key] = {
        device_code = data.device_code,
        user_code = data.user_code,
        verification_uri = data.verification_uri or "https://github.com/login/device",
        expires_at = expires_at,
        interval = interval,
    }
    return {
        user_code = data.user_code,
        verification_uri = data.verification_uri or "https://github.com/login/device",
        expires_in = data.expires_in or DEVICE_TIMEOUT,
        interval = interval,
    }
end

-- Returns:
--   {status="authorized", oauth_token=..., copilot_token=..., copilot_expires_at=...} on success
--   {status="pending"} | {status="denied"} | {status="expired"} | {status="error", error=...}
--
-- Tokens are cached on the session (not cleared immediately on success), so the
-- caller can defer persistence until the provider row is saved. Use
-- consume_authorized_session(user_id, key) to atomically read+clear when persisting.
local AUTHORIZED_GRACE = 3600   -- keep authorized session alive 1h for save

function M.poll_authorization(user_id, provider_name)
    local key = pkey(user_id, provider_name)
    local session = pending_sessions[key]
    if not session then return {status = "idle"} end
    if session.status == "requesting" then return {status = "pending"} end
    if os.time() > session.expires_at then
        pending_sessions[key] = nil
        return {status = "expired"}
    end
    -- Fast-path: already authorized, return cached result.
    if session.status == "authorized" then
        return {
            status = "authorized",
            oauth_token = session.oauth_token,
            copilot_token = session.copilot_token,
            copilot_expires_at = session.copilot_expires_at,
        }
    end
    local r = http.post({
        url = OAUTH_TOKEN_URL,
        headers = {
            ["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8",
            ["Accept"] = "application/json",
        },
        body = "client_id=" .. CLIENT_ID
            .. "&device_code=" .. session.device_code
            .. "&grant_type=urn:ietf:params:oauth:grant-type:device_code",
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })
    if pending_sessions[key] ~= session then return {status = "idle"} end
    if r.error then
        return {status = "pending", error = "Poll failed: " .. tostring(r.error)}
    end
    local ok, data = pcall(json.decode, r.body or "")
    if not ok then data = {} end
    if data.access_token then
        local copilot_token, copilot_expires_at, exch_err =
            M._exchange_copilot_token(data.access_token)
        if pending_sessions[key] ~= session then return {status = "idle"} end
        if exch_err then print("[github-copilot] token exchange after sign-in failed: " .. exch_err) end
        -- Cache tokens on the session; keep it alive until consumed by a save.
        session.status = "authorized"
        session.oauth_token = data.access_token
        session.copilot_token = copilot_token
        session.copilot_expires_at = copilot_expires_at
        session.expires_at = os.time() + AUTHORIZED_GRACE
        return {
            status = "authorized",
            oauth_token = data.access_token,
            copilot_token = copilot_token,
            copilot_expires_at = copilot_expires_at,
            warning = exch_err,
        }
    end
    if data.error == "authorization_pending" then
        return {status = "pending"}
    elseif data.error == "slow_down" then
        session.interval = data.interval or (session.interval + 5)
        return {status = "pending"}
    elseif data.error == "access_denied" then
        pending_sessions[key] = nil
        return {status = "denied"}
    elseif data.error == "expired_token" then
        pending_sessions[key] = nil
        return {status = "expired"}
    end
    return {status = "pending", error = data.error_description or data.error}
end

function M.get_pending_session(user_id, provider_name)
    local s = pending_sessions[pkey(user_id, provider_name)]
    if not s then return nil end
    if os.time() > s.expires_at then
        pending_sessions[pkey(user_id, provider_name)] = nil
        return nil
    end
    return {
        user_code = s.user_code,
        verification_uri = s.verification_uri,
        expires_at = s.expires_at,
        interval = s.interval,
        status = s.status,
    }
end

function M.clear_pending(user_id, provider_name)
    pending_sessions[pkey(user_id, provider_name)] = nil
end

-- Resolve credentials without consuming the login before persistence succeeds.
function M.resolve_authorized_session(user_id, provider_name)
    local key = pkey(user_id, provider_name)
    local s = pending_sessions[key]
    if not s then return nil end
    if os.time() > s.expires_at then
        pending_sessions[key] = nil
        return nil
    end
    if s.status ~= "authorized" then return nil end
    return {
        oauth_token = s.oauth_token,
        copilot_token = s.copilot_token,
        copilot_expires_at = s.copilot_expires_at,
        _session = s, -- Private identity; snapshots must never be serialized.
    }
end

function M.consume_authorized_session(user_id, provider_name, expected)
    local key = pkey(user_id, provider_name)
    local s = pending_sessions[key]
    if expected and expected._session ~= s then return nil end
    local snapshot = M.resolve_authorized_session(user_id, provider_name)
    if not snapshot then return nil end
    pending_sessions[key] = nil
    snapshot._session = nil
    return snapshot
end

-- Copilot token for an authorized but not yet saved provider. The exchange
-- right after device authorization may fail transiently; retry it from the
-- cached OAuth token instead of requiring a save first.
-- Returns: token, err (nil, nil when no authorized session exists).
function M.authorized_session_token(user_id, provider_name)
    local snapshot = M.resolve_authorized_session(user_id, provider_name)
    if not snapshot then return nil, nil end
    local s = snapshot._session
    local token, expires_at, err = M.ensure_copilot_token({
        oauth_token = s.oauth_token,
        copilot_token = s.copilot_token,
        copilot_expires_at = s.copilot_expires_at,
    })
    if pending_sessions[pkey(user_id, provider_name)] ~= s then return nil, nil end
    if not token then return nil, err end
    s.copilot_token = token
    s.copilot_expires_at = expires_at
    return token, nil
end

-- Exchange GitHub OAuth token for a short-lived Copilot token.
-- Returns: copilot_token, copilot_expires_at, err
function M._exchange_copilot_token(oauth_token)
    if not oauth_token or oauth_token == "" then return nil, nil, "No OAuth token" end
    local r = http.get({
        url = COPILOT_TOKEN_URL,
        headers = {
            ["Authorization"] = "Bearer " .. oauth_token,
            ["Accept"] = "application/json",
            ["User-Agent"] = "GitHubCopilotChat/0.31.0",
            ["Editor-Version"] = "vscode/1.104.0",
            ["Editor-Plugin-Version"] = "copilot-chat/0.31.0",
        },
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })
    if r.error then return nil, nil, "Token exchange failed: " .. tostring(r.error) end
    if r.responseCode ~= 200 then
        if r.responseCode == 401 then
            return nil, nil, "OAuth token expired; please re-authorize"
        end
        return nil, nil, "Copilot token API HTTP " .. tostring(r.responseCode)
    end
    local ok, data = pcall(json.decode, r.body)
    if not ok or type(data) ~= "table" or not data.token then
        return nil, nil, "Invalid Copilot token response"
    end
    return data.token, (data.expires_at or (os.time() + 1800)), nil
end

-- Returns a valid copilot_token, refreshing from oauth_token if needed.
-- Returns: copilot_token, copilot_expires_at (new if refreshed, same if cached), err
-- If copilot_expires_at is unchanged from input, the caller doesn't need to persist.
function M.ensure_copilot_token(provider, force)
    local now = os.time()
    if not force and provider.copilot_token and provider.copilot_expires_at
        and now < (provider.copilot_expires_at - TOKEN_REFRESH_MARGIN) then
        return provider.copilot_token, provider.copilot_expires_at, nil
    end
    if not provider.oauth_token or provider.oauth_token == "" then
        return nil, nil, "Not authorized — sign in to GitHub first"
    end
    return M._exchange_copilot_token(provider.oauth_token)
end

-- ---------------------------------------------------------------------------
-- Standard provider interface
-- ---------------------------------------------------------------------------

-- Mirror VS Code Copilot Chat identity headers (copilot-chat networking.ts).
local EDITOR_VERSION = "vscode/1.104.0"
local EDITOR_PLUGIN_VERSION = "copilot-chat/0.31.0"
local GITHUB_API_VERSION = "2025-05-01"

-- Fetch the current Copilot plan/quota snapshot using the GitHub OAuth token.
-- This is an internal GitHub API and may change independently of the chat API.
function M.fetch_quota(oauth_token)
    if not oauth_token or oauth_token == "" then return nil, "Not authorized — sign in to GitHub first" end
    local r = http.get({
        url = COPILOT_QUOTA_URL,
        headers = {
            ["Authorization"] = "Bearer " .. oauth_token,
            ["Accept"] = "application/json",
            ["User-Agent"] = "GitHubCopilotChat/0.31.0",
            ["Editor-Version"] = EDITOR_VERSION,
            ["Editor-Plugin-Version"] = EDITOR_PLUGIN_VERSION,
            ["X-GitHub-Api-Version"] = GITHUB_API_VERSION,
        },
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })
    if r.error then return nil, "Copilot quota request failed: " .. tostring(r.error) end
    if r.responseCode ~= 200 then
        if r.responseCode == 401 then
            return nil, "OAuth token expired; please re-authorize"
        end
        return nil, "Copilot quota API HTTP " .. tostring(r.responseCode)
    end
    local ok, data = pcall(json.decode, r.body or "")
    if not ok or type(data) ~= "table" then
        return nil, "Invalid Copilot quota response"
    end
    return data, nil
end

local function new_request_id()
    local t = {}
    for i = 1, 16 do t[i] = math.random(0, 255) end
    t[7] = (t[7] % 16) + 64
    t[9] = (t[9] % 64) + 128
    local h = {}
    for i = 1, 16 do h[i] = string.format("%02x", t[i]) end
    local s = table.concat(h)
    return s:sub(1, 8) .. "-" .. s:sub(9, 12) .. "-" .. s:sub(13, 16) .. "-"
        .. s:sub(17, 20) .. "-" .. s:sub(21, 32)
end
M._new_request_id = new_request_id

local function copilot_headers(token)
    local rid = new_request_id()
    return {
        ["Authorization"] = "Bearer " .. token,
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Accept"] = "*/*",
        ["User-Agent"] = "GitHubCopilotChat/0.31.0",
        ["Copilot-Integration-Id"] = "vscode-chat",
        ["Editor-Version"] = EDITOR_VERSION,
        ["Editor-Plugin-Version"] = EDITOR_PLUGIN_VERSION,
        ["X-GitHub-Api-Version"] = GITHUB_API_VERSION,
        ["OpenAI-Intent"] = "conversation-agent",
        ["X-Interaction-Type"] = "conversation-agent",
        ["Openai-Organization"] = "github-copilot",
        ["X-Request-Id"] = rid,
        ["X-Agent-Task-Id"] = rid,
    }
end

-- Stable per-conversation id: hash of the first non-system message, so every
-- request of the same thread carries the same X-Interaction-Id.
local function interaction_id(messages)
    if type(messages) ~= "table" then return new_request_id() end
    for _, m in ipairs(messages) do
        if type(m) == "table" and m.role ~= "system" then
            local c = m.content
            if type(c) ~= "string" then
                local ok, enc = pcall(json.encode, c)
                c = ok and enc or ""
            end
            local h = tostring(md5.new():update(tostring(m.role) .. "\0" .. c):digest())
            return h:sub(1, 8) .. "-" .. h:sub(9, 12) .. "-" .. h:sub(13, 16) .. "-"
                .. h:sub(17, 20) .. "-" .. h:sub(21, 32)
        end
    end
    return new_request_id()
end

-- "user" when the request answers a fresh user message (premium request),
-- "agent" for tool-loop follow-ups.
local function initiator(messages)
    if type(messages) ~= "table" then return "user" end
    for i = #messages, 1, -1 do
        local m = messages[i]
        if type(m) == "table" and m.role ~= "system" then
            return m.role == "user" and "user" or "agent"
        end
    end
    return "user"
end

local function has_vision(messages)
    if type(messages) ~= "table" then return false end
    for _, m in ipairs(messages) do
        if type(m) == "table" and type(m.content) == "table" then
            for _, p in ipairs(m.content) do
                if type(p) == "table" and (p.type == "image_url" or p.type == "input_image"
                    or p.type == "image") then
                    return true
                end
            end
        end
    end
    return false
end

-- VS Code (toolCalling.tsx) replays thinking only for tool-call rounds of the
-- current user turn, as sibling fields reasoning_text + reasoning_opaque.
-- Historical turns carry no thinking fields. `src` is the canonical history
-- (with .reasoning/.reasoning_opaque), `out` the backend-built chat messages.
function M._apply_reasoning_replay(src, out)
    if type(out) ~= "table" then return out end
    local last_user = 0
    for i, m in ipairs(out) do
        if type(m) == "table" and m.role == "user" then last_user = i end
    end
    -- Map assistant messages of src -> out by order (backend may drop some
    -- invalid assistants, so match on tool_calls/content identity).
    local src_asst = {}
    if type(src) == "table" then
        for _, m in ipairs(src) do
            if type(m) == "table" and m.role == "assistant" then table.insert(src_asst, m) end
        end
    end
    local si = 1
    for i, m in ipairs(out) do
        if type(m) == "table" and m.role == "assistant" then
            local orig
            while si <= #src_asst do
                local cand = src_asst[si]; si = si + 1
                if cand.tool_calls == m.tool_calls and (cand.content == m.content
                    or (m.content == nil and type(cand.content) ~= "string")) then
                    orig = cand; break
                end
            end
            m.reasoning_content = nil
            m.reasoning = nil
            m.reasoning_text = nil
            m.reasoning_opaque = nil
            if orig and i > last_user and type(orig.reasoning_opaque) == "string"
                and orig.reasoning_opaque ~= "" then
                m.reasoning_opaque = orig.reasoning_opaque
                m.reasoning_text = type(orig.reasoning) == "string" and orig.reasoning or ""
            end
        end
    end
    return out
end

-- ai_streaming sets config.ai_copilot_token before calling build_request
-- (via apply_to_config which copies provider.copilot_token).
-- config.ai_copilot_api_mode selects backend:
--   "responses" (default) → /responses, "completions" → /chat/completions,
--   "messages" → Anthropic Messages API (/v1/messages), as VS Code uses for
--   Claude models whose supported_endpoints include /v1/messages.
local function backend_for(mode)
    if mode == "completions" then return openai end
    if mode == "messages" then return anthropic end
    return openai_responses
end
M._backend_for = backend_for

local function path_for(mode)
    if mode == "completions" then return "/chat/completions" end
    if mode == "messages" then return "/v1/messages" end
    return "/responses"
end
M.path_for = path_for

-- Anthropic thinking config for messages mode. Provider opts:
--   thinking_budget = 0 disables; N sets budget_tokens (legacy "enabled" type,
--   older Claude models); nil/"adaptive" uses adaptive (default; newer Claude
--   models reject "enabled").
function M._thinking_config(config)
    local popts = type(config.ai_request_options) == "table" and config.ai_request_options or {}
    local tb = popts.thinking_budget
    -- display=summarized: newer models omit thinking text by default.
    if tb == nil or tb == "adaptive" then return {type = "adaptive", display = "summarized"} end
    local n = tonumber(tb)
    if not n or n == 0 then return nil end
    local b = n
    if b < 1024 then b = 1024 end
    local max_tokens = tonumber(config.ai_max_tokens) or 128000
    if b > max_tokens - 1 then b = max_tokens - 1 end
    if b < 1024 then return nil end
    return {type = "enabled", budget_tokens = math.floor(b)}
end

-- Effort for adaptive thinking (output_config.effort). Provider opts:
--   reasoning_effort = "low" | "medium" | "high" | ...; unset = server default.
function M._effort(config)
    local popts = type(config.ai_request_options) == "table" and config.ai_request_options or {}
    local e = popts.reasoning_effort
    if type(e) == "string" and e ~= "" and e ~= "none" then return e end
    return nil
end

-- Index of the last real user message (tool results are role=tool here).
local function last_user_index(messages)
    local idx = 0
    if type(messages) == "table" then
        for i, m in ipairs(messages) do
            if type(m) == "table" and m.role == "user" then idx = i end
        end
    end
    return idx
end

function M.build_request(config, messages, tools, stream, opts)
    local token = config.ai_copilot_token
    if not token or token == "" then
        print("[github-copilot] build_request: missing copilot_token in config")
        return nil, nil, nil
    end
    local mode = config.ai_copilot_api_mode or "responses"
    local backend = backend_for(mode)
    -- Pass token as api_key; we override Authorization header below.
    local sub_config = {}
    for k, v in pairs(config) do sub_config[k] = v end
    sub_config.ai_api_key = token
    sub_config.ai_base_url = (config.ai_base_url and config.ai_base_url ~= "")
        and config.ai_base_url:gsub("/+$", "") or DEFAULT_BASE_URL
    local thinking
    local sub_opts = opts
    if mode == "messages" then
        thinking = M._thinking_config(config)
        sub_opts = {}
        for k, v in pairs(opts or {}) do sub_opts[k] = v end
        if thinking then
            -- Replay signed thinking only for the current user turn's tool
            -- rounds (VS Code toolCalling.tsx isHistorical rule).
            local cur = last_user_index(messages)
            local pos = {}
            for i, m in ipairs(messages) do if type(m) == "table" then pos[m] = i end end
            sub_opts.thinking_blocks_for = function(m)
                if (pos[m] or 0) <= cur then return nil end
                return anthropic.decode_blocks(m.reasoning_opaque)
            end
            -- Anthropic rejects temperature/top_p with thinking enabled.
            sub_opts.temperature = nil
            sub_opts.top_p = nil
        end
    end
    local _, _, body_tbl = backend.build_request(sub_config, messages, tools, stream, sub_opts)
    if mode == "completions" and type(body_tbl) == "table" then
        M._apply_reasoning_replay(messages, body_tbl.messages)
    end
    if mode == "messages" and type(body_tbl) == "table" then
        if thinking then body_tbl.thinking = thinking end
        local effort = thinking and thinking.type == "adaptive" and M._effort(config)
        if effort then body_tbl.output_config = {effort = effort} end
        -- Messages API rejects a trailing assistant turn (prefill).
        local last = body_tbl.messages and body_tbl.messages[#body_tbl.messages]
        if last and last.role == "assistant" then
            table.insert(body_tbl.messages, {role = "user", content = {{type = "text", text = "Please continue."}}})
        end
    end
    local base = sub_config.ai_base_url
    local url = base .. path_for(mode)
    local headers = copilot_headers(token)
    headers["X-Interaction-Id"] = interaction_id(messages)
    headers["X-Initiator"] = initiator(messages)
    if has_vision(messages) then headers["Copilot-Vision-Request"] = "true" end
    if mode == "messages" then
        headers["anthropic-version"] = "2023-06-01"
        if thinking and thinking.type == "enabled" then
            headers["anthropic-beta"] = "interleaved-thinking-2025-05-14"
        end
    end
    if type(config.ai_headers) == "table" then
        for k, v in pairs(config.ai_headers) do headers[k] = v end
    end
    return url, headers, body_tbl
end

-- Copilot-specific SSE fields on chat/completions chunks (VS Code stream.ts):
-- reasoning_opaque (encrypted thinking signature), mid-stream `error` with
-- null choices, copilot_errors, and content_filter finishes.
local function copilot_on_chunk(chunk, state, events)
    if type(chunk.choices) == "table" and chunk.choices ~= json.null then
        for _, ch in ipairs(chunk.choices) do
            local d = type(ch) == "table" and (ch.delta or ch.message)
            if type(d) == "table" and type(d.reasoning_opaque) == "string"
                and d.reasoning_opaque ~= "" then
                state.reasoning_opaque = d.reasoning_opaque
            end
            if type(ch) == "table" and ch.finish_reason == "content_filter" then
                state.copilot_content_filtered = true
            end
        end
    elseif (type(chunk.error) == "table" and chunk.error ~= json.null) or type(chunk.error) == "string" then
        local e = chunk.error
        state.error = type(e) == "table" and tostring(e.message or e.code or json.encode(e)) or e
        state.stream_terminal = true
    end
    if type(chunk.copilot_errors) == "table" and chunk.copilot_errors ~= json.null
        and #chunk.copilot_errors > 0 then
        local parts = {}
        for _, e in ipairs(chunk.copilot_errors) do
            if type(e) == "table" then
                table.insert(parts, tostring(e.message or e.code or e.type or "copilot error"))
            end
        end
        if #parts > 0 then
            state.error = table.concat(parts, "; ")
            state.stream_terminal = true
        end
    end
end
M._copilot_on_chunk = copilot_on_chunk

function M.new_state(config)
    local mode = (config and config.ai_copilot_api_mode) or "responses"
    local backend = backend_for(mode)
    local inner = backend.new_state()
    inner._copilot_backend = backend
    if backend == openai then inner.on_chunk = copilot_on_chunk end
    return inner
end

function M.process_chunk(raw_chunk, state)
    return (state._copilot_backend or openai_responses).process_chunk(raw_chunk, state)
end

-- Copilot chat/completions reports cache writes only in the sibling
-- `copilot_usage.token_details` (token_type = input/cache_read/cache_write/
-- output); `usage.prompt_tokens_details` carries cached_tokens only.
-- Returns {cache_read=, cache_write=, input=, output=, total_nano_aiu=} or nil.
function M.parse_copilot_usage(cu)
    if type(cu) ~= "table" then return nil end
    local out = {}
    if type(cu.token_details) == "table" then
        for _, d in ipairs(cu.token_details) do
            if type(d) == "table" and type(d.token_type) == "string" and tonumber(d.token_count) then
                out[d.token_type] = (out[d.token_type] or 0) + tonumber(d.token_count)
            end
        end
    end
    if tonumber(cu.total_nano_aiu) then out.total_nano_aiu = tonumber(cu.total_nano_aiu) end
    if next(out) == nil then return nil end
    return out
end

local function apply_copilot_usage(usage, cu)
    local parsed = M.parse_copilot_usage(cu)
    if type(usage) ~= "table" or not parsed then return usage end
    if parsed.cache_write and parsed.cache_write > 0 then
        usage.cache_creation_tokens = parsed.cache_write
    end
    if parsed.cache_read and (not usage.cached_tokens or usage.cached_tokens == 0) then
        usage.cached_tokens = parsed.cache_read
    end
    -- AIU is Copilot's own billing unit (not USD): expose it as diagnostics.
    usage.raw_stats = usage.raw_stats or {}
    usage.raw_stats.copilot_usage = parsed
    return usage
end

function M.build_response(state)
    local backend = state._copilot_backend or openai_responses
    local msg, err, finish, usage = backend.build_response(state)
    local copilot_usage = state.copilot_usage
    if backend == openai then
        if type(state.usage_chunk) == "table" then
            copilot_usage = state.usage_chunk.copilot_usage or copilot_usage
        end
        if type(msg) == "table" and state.reasoning_opaque then
            msg.reasoning_opaque = state.reasoning_opaque
        end
        if not err and state.error then
            err = state.error
        elseif not err and state.copilot_content_filtered and type(msg) == "table"
            and not msg.content and not msg.tool_calls then
            err = "Copilot response was filtered (content_filter)"
        end
        -- Copilot may report finish_reason=stop after emitting tool calls.
        if finish == "stop" and type(msg) == "table" and type(msg.tool_calls) == "table"
            and #msg.tool_calls > 0 then
            finish = "tool_calls"
        end
    end
    usage = apply_copilot_usage(usage, copilot_usage)
    return msg, err, finish, usage
end

function M.parse_response(body)
    -- Non-streaming response: we don't have state context here. Anthropic
    -- Messages bodies have type=message; otherwise try Responses, then chat.
    local okb, decoded = pcall(json.decode, body)
    if okb and type(decoded) == "table" and decoded.type == "message" then
        return anthropic.parse_response(body)
    end
    local msg, usage, err = openai_responses.parse_response(body)
    if msg then return msg, usage, err end
    msg, usage, err = openai.parse_response(body)
    if msg and type(usage) == "table" then
        local ok, data = pcall(json.decode, body)
        if ok and type(data) == "table" then
            usage = apply_copilot_usage(usage, data.copilot_usage)
        end
    end
    return msg, usage, err
end

return M
