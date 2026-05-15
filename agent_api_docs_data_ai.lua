-- agent_api_docs_data_ai.lua: ai_client / providers / prefs static docs (split from agent_tools).
return {
    ["ai_client"] = [[ai_client — AI API client
Call AI providers directly from handler/module code.
  local client = ai_client()  -- uses this site's default provider
  local client = ai_client("provider_name")  -- use a specific provider by name

Methods:
  client:chat(messages, opts) — synchronous call, returns full result
  client:chat_stream(messages, opts) — streaming call with callbacks, returns full result
  client:chat_passthrough(raw_body, opts) — forward raw request body to upstream provider without conversion

No system prompt is injected — you have full control over the message list.
Add {role="system", content="..."} as the first message to set custom instructions.

Parameters:
- messages (table) — array of message objects:
  - {role="system", content="..."}  — optional, custom system instructions
  - {role="user", content="..."}
  - {role="assistant", content="...", tool_calls={...}}
  - {role="tool", tool_call_id="...", content="..."}

OpenAI-compatible Vision messages:
- A user message may use canonical multimodal content parts instead of a string:
    {
      role="user",
      content={
        {type="text", text="Describe this image."},
        {type="image", mime="image/jpeg", data="<raw base64>"}
      }
    }
- `data` must be base64 without the `data:<mime>;base64,` prefix. The image MIME
  may be `image/png`, `image/jpeg`, `image/webp`, or `image/gif`.
- The selected OpenAI-compatible model must support vision. The adapter converts
  the canonical image part to Chat Completions `{type="image_url", image_url={url="data:..."}}`.
- Multiple image parts are allowed; their order relative to text parts is preserved.
- `ai_client:chat` and `chat_stream` use this conversion automatically. Use
  `chat_passthrough` only when sending an already-provider-formatted raw body.

Example (OpenAI-compatible image recognition):
  local client = ai_client("my_openai_provider")
  local reply, err = client:chat({
    {role="user", content={
      {type="text", text="Read and summarize the text in this image."},
      {type="image", mime="image/png", data=image_base64}
    }}
  }, {model="your-vision-model", max_tokens=1000})
  if not reply then error(err) end
  return reply.content

- opts (table, optional):
  - model (string) — override provider default model
  - max_tokens (number) — override max tokens
  - temperature (number) — sampling temperature (0.0-2.0, lower = more deterministic)
  - top_p (number) — nucleus sampling threshold (0.0-1.0)
  - timeout (number) — request timeout in seconds (defaults to user's AI Timeout setting)
  - retries (number) — max retry attempts (defaults to user's AI Retries setting)
  - retry_delay_ms (number) — fixed delay between retries in integer milliseconds; positive values are clamped to a 100ms minimum; 0 keeps quadratic backoff
  - tools (table) — array of tool definitions in OpenAI format
  - on_start (function) — [chat_stream only] called once when the first AI response event arrives (confirms successful connection)
  - on_chunk (function) — [chat_stream only] called with each content chunk as it arrives
  - on_thinking (function) — [chat_stream only] called with each reasoning/thinking chunk
Auto-retries on any error (timeout or non-200 response) with increasing delay, as long as no content has been received.

Returns on success: {content, tool_calls, finish_reason, usage, model}
  - content (string|nil) — text response
  - tool_calls (table|nil) — array of {id, type="function", ["function"]={name, arguments}}
  - finish_reason (string) — "stop" or "tool_calls"
  - usage (table) — {prompt_tokens, completion_tokens, total_tokens, cached_tokens, cache_creation_tokens}
  - model (string|nil) — actual model used by the upstream provider (may differ from requested model if provider routes/aliases)
Returns on failure: nil, error_string

client:chat_passthrough(raw_body, opts) — Passthrough mode
  Forwards a raw JSON request body directly to the upstream provider without any message
  format conversion. Useful when the caller already has a properly formatted request for
  the target provider (e.g. Anthropic Messages API body to an anthropic-type provider).
  No adapter build_request/process_chunk/build_response is involved — raw HTTP pipe.
  Parameters:
  - raw_body (string) — the full JSON request body to forward as-is
  - opts (table, optional):
    - path (string) — URL path appended to base_url (default "/v1/messages")
    - timeout (number) — request timeout in seconds
    - on_raw_chunk (function) — called with each raw response chunk (for streaming)
    - is_stopped (function) — return true to abort the request
  Returns on success: true
  Returns on failure: nil, error_string [, http_status_code]
  Example (streaming Anthropic passthrough):
    local client = ai_client("my_anthropic_provider")
    resp:reply_start(200, {["content-type"]="text/event-stream"})
    local ok, err = client:chat_passthrough(req.body, {
      path = "/v1/messages",
      on_raw_chunk = function(chunk) resp:reply_chunk(chunk) end,
      is_stopped = function() return resp.disconnected end,
    })
    resp:reply_end()

list_providers() — List available AI providers
  local providers = list_providers()
  Returns array of provider info (safe, no secrets exposed):
  - name (string) — provider name, use with ai_client("name")
  - type (string) — "openai", "anthropic", "gemini", "sap_ai_core", etc.
  - model (string|nil) — default model for this provider
  - models (table|nil) — array of available model names (per-modality slots)
  - max_tokens (number|nil) — max output tokens
  - context_length (number|nil) — max context window
  Example:
    local providers = list_providers()
    for _, p in ipairs(providers) do
      print(p.name, p.type, p.model)
    end
    -- Use with ai_client:
    local client = ai_client(providers[1].name)
    local reply = client:chat({{role="user", content="hello"}})

get_user_prefs() — Get current user's preferences
  local prefs = get_user_prefs()
  Returns: {ai_timeout, ai_retries, ai_retry_delay_ms, timezone, language}

To see available providers and models from the agent, use the `provider` tool with `action="list_models"`.
Examples:
  -- Simple chat (no tools)
  local client = ai_client()
  local reply, err = client:chat({
    {role="system", content="You are a helpful assistant."},
    {role="user", content="Summarize this: " .. text}
  }, {max_tokens=500})
  if not reply then error(err) end
  return reply.content

  -- Streaming with callback
  local client = ai_client()
  local chunks = {}
  local reply, err = client:chat_stream({
    {role="user", content="Write a poem"}
  }, {
    on_chunk = function(text) table.insert(chunks, text) end,
    on_thinking = function(text) print("thinking: " .. text) end,
  })
  if not reply then error(err) end
  -- reply.content contains the full response (same as chat)
  -- chunks contains each piece as it streamed in

  -- Tool calling loop
  local client = ai_client()
  local tools = {
    {type="function", ["function"]={
      name="get_weather",
      description="Get current weather for a city",
      parameters={type="object", properties={city={type="string"}}, required={"city"}}
    }}
  }
  local messages = {
    {role="user", content="What's the weather in Tokyo?"}
  }
  local reply, err = client:chat(messages, {tools=tools})
  if not reply then error(err) end
  while reply.finish_reason == "tool_calls" do
    table.insert(messages, {role="assistant", content=reply.content, tool_calls=reply.tool_calls})
    for _, tc in ipairs(reply.tool_calls) do
      local args = json.decode(tc["function"].arguments)
      local result = get_weather(args.city)  -- your function
      table.insert(messages, {role="tool", tool_call_id=tc.id, content=result})
    end
    reply, err = client:chat(messages, {tools=tools})
    if not reply then error(err) end
  end
  return reply.content

Provider configuration reference:
  get_lua_api_docs("provider_configuration") — all supported provider types and fields]],
    ["list_providers"] = [[list_providers — List available AI providers
  local providers = list_providers()

Returns an array of provider info tables (safe, no secrets exposed).
Each entry contains:
  - name (string) — provider name, use with ai_client("name")
  - type (string) — "openai", "anthropic", "gemini", "sap_ai_core", etc.
  - model (string|nil) — default model for this provider
  - models (table|nil) — array of available model names (per-modality slots)
  - max_tokens (number|nil) — max output tokens
  - context_length (number|nil) — max context window

Example:
  local providers = list_providers()
  for _, p in ipairs(providers) do
    print(p.name, p.type, p.model)
  end

  -- Use first provider with ai_client:
  local client = ai_client(providers[1].name)
  local reply = client:chat({{role="user", content="hello"}})

  -- Find a specific provider type:
  for _, p in ipairs(providers) do
    if p.type == "anthropic" then
      local client = ai_client(p.name)
      local reply = client:chat({{role="user", content="hello"}}, {model=p.models and p.models[1]})
    end
  end]],
    ["get_user_providers"] = [[get_user_providers — Get current user's AI providers (safe, no secrets)
  local providers = get_user_providers()

Returns array of provider objects with safe fields only:
  - id (string) — stable provider id; prefer it for provider tool get/update/delete/reorder
  - ref (string) — legacy identifier for set_user_providers compatibility
  - name, type, model, models, modalities, max_tokens, context_length, max_items, disabled, base_url
  Note: api_key, client_secret, headers are NOT returned (security)

For agent-side edits, prefer the provider tool incremental actions documented in provider_configuration. set_user_providers still exists for Lua sandbox code that intentionally replaces the whole list; callers must read first, preserve refs/secrets, and write the complete array.
Root-only: get_global_providers / set_global_providers work similarly.

For complete provider type/field configuration, use:
  get_lua_api_docs("provider_configuration")]],
    ["provider_configuration"] = [[provider_configuration — AI provider configuration reference

This reference is for AI/agent code that needs to inspect or update provider config via:
- provider tool: action=list_models|list|get|add|update|delete|reorder with scope=user|global (default user; global requires root)
- Lua sandbox helpers: get_user_providers()/set_user_providers(), root get_global_providers()/set_global_providers()

Prefer the provider tool for edits. It is a safe incremental action tool: list first, then add/update/delete/reorder individual providers. Full set_user/set_global replacement is disabled for agents to avoid accidental data loss. Use the stable provider id returned by list/get whenever possible; name/ref are fallback selectors. update only changes supplied fields, and empty/placeholder secret fields (api_key/client_secret/copilot_token/oauth_token) do not erase existing secrets.

Common fields:
- name: unique provider name; used by ai_client("name"), chat selectors, cron, dispatch_agent_task, media tools.
- type: one of openai, openai-responses, grok-console, glm, github-copilot, anthropic, gemini, sap_ai_core, provider_group.
- model: legacy/default text model. UI mirrors this into models.text.
- models: map of modality model slots: {text=..., image=..., video=...}. Non-empty image/video slots enable those modalities when the adapter supports media.
- modalities: optional array such as {"text","image"}; UI derives it from non-empty model slots.
- base_url: endpoint root, without final method path.
- api_key: bearer/key credential for normal providers.
- context_length: provider context window for compact budget.
- max_tokens: output token cap; Settings UI requires it for non-group/non-Copilot providers.
- max_items: optional message-count cap for providers that reject long message arrays.
- headers: optional map of extra request headers.
- opts: optional request options. Common keys: temperature, top_p, max_tokens_key. Default token field is max_completion_tokens; use max_tokens for legacy/GLM-style APIs.
- disabled: when true, provider is skipped by automatic picking.

Supported provider types:

1) openai
   Required in UI: api_key, base_url, text model, max_tokens.
   Endpoint: {base_url}/chat/completions.
   Use for OpenAI-compatible gateways.
   Media: image/video supported when models.image/models.video are set; adapter defaults are gpt-image-1 and sora-2 for media paths.

2) openai-responses
   Required in UI: api_key, base_url, text model, max_tokens.
   Endpoint: {base_url}/responses.
   Media: reuses OpenAI image/video adapter.

3) grok-console
   Required in UI: api_key, max_tokens; base_url optional.
   Default base_url: https://console.x.ai/v1.
   Chat delegates to a Responses-style adapter.
   Media: image/video supported; defaults grok-imagine-image / grok-imagine-video.

4) glm
   Required in UI: api_key, max_tokens; base_url optional.
   Default base_url: https://open.bigmodel.cn/api/paas/v4.
   Defaults opts.max_tokens_key to max_tokens.
   Media: image/video supported; defaults cogview-3-plus / cogvideox-2.

5) github-copilot
   Configure via GitHub device-flow sign-in in Settings.
   Required in UI: text model, max_tokens.
   Does not require api_key/base_url in UI; uses stored copilot token fields.
   Default base_url: https://api.githubcopilot.com.
   copilot_api_mode: responses (default), completions, or messages (Anthropic /v1/messages for Claude; native thinking + signature replay; opts.thinking_budget: "adaptive" (default), 0=off, N tokens for older models that accept type=enabled; opts.reasoning_effort -> output_config.effort with adaptive thinking, e.g. low/medium/high, unset = server default).
   Media: chat only.

6) anthropic
   Required in UI: api_key, base_url, text model, max_tokens.
   Uses Anthropic Messages API under base_url; sends x-api-key and anthropic-version.
   Media: chat only.

7) gemini
   Required in UI: api_key, base_url, text model, max_tokens.
   Endpoint shape: {base_url}/v1beta/models/{model}:streamGenerateContent?key=...
   Media: chat only.

8) sap_ai_core
   Required in UI: base_url, auth_url, client_id, client_secret, text model, max_tokens.
   resource_group defaults to "default".
   api_mode is "deployment" (default) or "orchestration".
   Deployment mode fetches /v2/lm/deployments and calls /v2/inference/deployments/{id}/... .
   Orchestration mode calls {base_url}/v2/completion and accepts orchestration_config,
   whose keys are v2 module configs such as filtering, grounding, masking, and translation;
   orchestration_placeholders supplies the v2 placeholder_values object.
   The adapter injects prompt_templating.prompt.template from chat messages and model.name
   from the configured text model. Anthropic deployments are detected by model prefix anthropic--.
   Media: chat only.

9) provider_group
   Required: providers array of member provider names in priority order.
   No credentials/model of its own. First available member is used; failed members are skipped temporarily. Nested groups are skipped in verification.
   Effective context/message caps and modalities derive from members.

Example provider tool payloads:
{
  "action": "add",
  "scope": "user",
  "provider": {
    "name": "Local OpenAI Compatible",
    "type": "openai",
    "api_key": "sk-...",
    "base_url": "https://api.example.com/v1",
    "model": "gpt-4.1-mini",
    "models": {"text": "gpt-4.1-mini"},
    "modalities": ["text"],
    "max_tokens": 4096,
    "context_length": 128000
  }
}

{
  "action": "update",
  "id": "provider-id-from-list",
  "provider": {"models": {"text": "gpt-4.1"}, "max_tokens": 8192}
}

{
  "action": "reorder",
  "order": ["provider-id-a", "provider-id-b"]
}

Related docs:
- get_lua_api_docs("ai_client")
- get_lua_api_docs("list_providers")
- manifest/provider-media.md for image/video behavior details]],
    ["get_user_prefs"] = [[get_user_prefs — Get current user's preferences
  local prefs = get_user_prefs()

Returns a table with the current user's configuration:
  - ai_timeout (number) — AI request timeout in seconds (default 60)
  - ai_retries (number) — max retry attempts for AI requests (default 3)
  - ai_retry_delay_ms (number) — fixed delay between retries in integer milliseconds; positive values use a 100ms minimum; 0 keeps quadratic backoff
  - timezone (string) — user's timezone (default "UTC")
  - language (string|nil) — user's preferred language

Example:
  local prefs = get_user_prefs()
  print("timeout:", prefs.ai_timeout, "retries:", prefs.ai_retries)
]],
}
