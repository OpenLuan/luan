-- providers/glm.lua — Zhipu BigModel (open.bigmodel.cn)
--
-- Chat: OpenAI-compatible /chat/completions (delegate providers.openai).
-- Images: sync POST /images/generations
-- Videos: async POST /videos/generations + GET /async-result/{id}
-- No /responses, no OAuth, no /async-tasks.

local json = require "fan.json"
local error_utils = require "providers.error_utils"
local http = require "fan.http"
local openai = require "providers.openai"

local M = {}

M.DEFAULT_BASE_URL = "https://open.bigmodel.cn/api/paas/v4"
M.DEFAULT_TEXT_MODEL = "glm-4-flash"
M.DEFAULT_IMAGE_MODEL = "cogview-3-plus"
M.DEFAULT_VIDEO_MODEL = "cogvideox-2"

local function base_url(config)
    local b = config and config.ai_base_url
    if type(b) == "string" and b ~= "" then
        return (b:gsub("/+$", ""))
    end
    return M.DEFAULT_BASE_URL
end

local function auth_headers(config)
    local key = config and config.ai_api_key or ""
    return {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Authorization"] = "Bearer " .. tostring(key),
        ["Accept"] = "application/json",
    }
end

local function merge_headers(config, headers)
    if config and type(config.ai_headers) == "table" then
        for k, v in pairs(config.ai_headers) do
            headers[k] = v
        end
    end
    return headers
end

local function decode_body(r)
    if not r then return nil, "no response" end
    if r.error then return nil, tostring(r.error) end
    local code = r.responseCode or r.status or 0
    local body = r.body or ""
    local data = nil
    if type(body) == "string" and body ~= "" then
        local ok, decoded = pcall(json.decode, body)
        if ok then data = decoded end
    end
    if code < 200 or code >= 300 then
        local msg = body
        if type(data) == "table" then
            msg = error_utils.message(data, msg, code)
        end
        return nil, "HTTP " .. tostring(code) .. ": " .. tostring(msg):sub(1, 500), code, data
    end
    return data, nil, code
end

-- ---------------------------------------------------------------------------
-- Chat Completions (delegate openai; force max_tokens key default)
-- ---------------------------------------------------------------------------

function M.build_request(config, messages, tools, stream, opts)
    if not config.ai_max_tokens_key or config.ai_max_tokens_key == "" then
        config.ai_max_tokens_key = "max_tokens"
    end
    if not config.ai_base_url or config.ai_base_url == "" then
        config.ai_base_url = M.DEFAULT_BASE_URL
    end
    if not config.ai_model or config.ai_model == "" then
        config.ai_model = M.DEFAULT_TEXT_MODEL
    end
    return openai.build_request(config, messages, tools, stream, opts)
end

M.new_state = openai.new_state
M.process_chunk = openai.process_chunk
M.build_response = openai.build_response
M.parse_response = openai.parse_response

-- ---------------------------------------------------------------------------
-- Images (sync)
-- ---------------------------------------------------------------------------

--- Generate image(s).
-- req: { prompt, model?, n?, size?, ...extra fields passed through }
-- Returns: { ok=true, model=, urls=array, data=raw data[], id?, raw= } or nil, err
function M.generate_image(config, req)
    req = type(req) == "table" and req or {}
    local prompt = req.prompt
    if type(prompt) ~= "string" or prompt:match("^%s*$") then
        return nil, "prompt is required"
    end
    local model = req.model
    if type(model) ~= "string" or model == "" then
        model = config and config.ai_model or M.DEFAULT_IMAGE_MODEL
    end
    if type(model) ~= "string" or model == "" then
        model = M.DEFAULT_IMAGE_MODEL
    end

    local body = {
        model = model,
        prompt = prompt,
        n = tonumber(req.n) or 1,
        size = (type(req.size) == "string" and req.size ~= "") and req.size or "1024x1024",
    }
    -- Pass through optional extras (quality, etc.) without inventing defaults.
    for k, v in pairs(req) do
        if k ~= "prompt" and k ~= "model" and k ~= "n" and k ~= "size"
            and k ~= "provider" and k ~= "wait" then
            if body[k] == nil then body[k] = v end
        end
    end

    local url = base_url(config) .. "/images/generations"
    local headers = merge_headers(config, auth_headers(config))
    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body),
        timeout = tonumber(req.timeout) or 120,
    })
    local data, err, code = decode_body(r)
    if not data then return nil, err end

    local urls = json.array()
    local list = data.data
    if type(list) == "table" then
        for _, item in ipairs(list) do
            if type(item) == "table" and type(item.url) == "string" and item.url ~= "" then
                table.insert(urls, item.url)
            end
        end
    end
    if #urls == 0 then
        return nil, "image response missing data[].url"
    end
    return {
        ok = true,
        model = model,
        urls = urls,
        data = list,
        id = data.id or data.request_id,
        created = data.created,
        raw = data,
        http_status = code,
    }
end

-- ---------------------------------------------------------------------------
-- Videos (async)
-- ---------------------------------------------------------------------------

--- Create video generation task.
-- req: { prompt, model?, image_url?, ... }
-- Returns: { ok=true, id=, task_status=, model=, raw= } or nil, err
function M.create_video(config, req)
    req = type(req) == "table" and req or {}
    local prompt = req.prompt
    if type(prompt) ~= "string" or prompt:match("^%s*$") then
        return nil, "prompt is required"
    end
    local model = req.model
    if type(model) ~= "string" or model == "" then
        model = config and config.ai_model or M.DEFAULT_VIDEO_MODEL
    end
    if type(model) ~= "string" or model == "" then
        model = M.DEFAULT_VIDEO_MODEL
    end

    local body = {
        model = model,
        prompt = prompt,
    }
    for k, v in pairs(req) do
        if k ~= "prompt" and k ~= "model" and k ~= "provider" and k ~= "wait"
            and k ~= "poll_interval" and k ~= "timeout" and k ~= "max_wait" then
            if body[k] == nil then body[k] = v end
        end
    end

    local url = base_url(config) .. "/videos/generations"
    local headers = merge_headers(config, auth_headers(config))
    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body),
        timeout = tonumber(req.timeout) or 60,
    })
    local data, err = decode_body(r)
    if not data then return nil, err end
    local id = data.id or data.request_id
    if type(id) ~= "string" or id == "" then
        return nil, "video create response missing id"
    end
    return {
        ok = true,
        id = id,
        request_id = data.request_id or id,
        model = data.model or model,
        task_status = data.task_status or "PROCESSING",
        raw = data,
    }
end

--- Poll async video result. Path is /async-result/{id} (NOT /async-tasks/).
function M.poll_video(config, id)
    if type(id) ~= "string" or id == "" then
        return nil, "video task id is required"
    end
    local url = base_url(config) .. "/async-result/" .. id
    local headers = merge_headers(config, auth_headers(config))
    local r = http.get({
        url = url,
        headers = headers,
        timeout = 30,
    })
    local data, err, code = decode_body(r)
    if not data then return nil, err end

    local status = data.task_status or "UNKNOWN"
    local videos = json.array()
    local covers = json.array()
    local vr = data.video_result
    if type(vr) == "table" then
        for _, item in ipairs(vr) do
            if type(item) == "table" then
                if type(item.url) == "string" and item.url ~= "" then
                    table.insert(videos, item.url)
                end
                if type(item.cover_image_url) == "string" and item.cover_image_url ~= "" then
                    table.insert(covers, item.cover_image_url)
                end
            end
        end
    end

    return {
        ok = true,
        id = data.id or id,
        model = data.model,
        task_status = status,
        video_urls = videos,
        cover_urls = covers,
        video_result = vr,
        raw = data,
        http_status = code,
        done = (status == "SUCCESS" or status == "FAIL"),
        success = (status == "SUCCESS"),
    }
end

--- Create + optional poll until SUCCESS/FAIL/timeout.
-- req.wait=true enables polling; max_wait seconds (default 180), poll_interval (default 5).
function M.generate_video(config, req)
    req = type(req) == "table" and req or {}
    local created, cerr = M.create_video(config, req)
    if not created then return nil, cerr end
    if req.wait ~= true then
        return created
    end

    local max_wait = tonumber(req.max_wait) or 180
    if max_wait < 5 then max_wait = 5 end
    if max_wait > 600 then max_wait = 600 end
    local interval = tonumber(req.poll_interval) or 5
    if interval < 2 then interval = 2 end
    if interval > 30 then interval = 30 end

    local fan = require "fan"
    local waited = 0
    local last = created
    while waited < max_wait do
        fan.sleep(interval)
        waited = waited + interval
        local polled, perr = M.poll_video(config, created.id)
        if not polled then
            return nil, perr, created
        end
        last = polled
        last.create = created
        last.waited = waited
        if polled.done then
            return last
        end
    end
    last.timed_out = true
    last.waited = waited
    return last
end

return M
