-- Model pricing storage and estimated-cost helpers.
local ctxpool = require "ctxpool"
local json = require "fan.json"

local M = {}
local function n(v)
    if v == nil or v == "" then return nil end
    return tonumber(v)
end

local function normalize(row)
    return {
        id = row.id,
        provider = row.provider or "",
        model = row.model or "",
        input_price = n(row.input_price),
        output_price = n(row.output_price),
        cache_read_price = n(row.cache_read_price),
        cache_create_price = n(row.cache_create_price),
        currency = row.currency or "USD",
        is_default = tonumber(row.is_default) == 1,
        updated_at = tonumber(row.updated_at) or 0,
    }
end

function M.ensure_seed()
    -- Pricing is explicitly configured by import or manual entry; no defaults are seeded.
end

function M.list()
    M.ensure_seed()
    local rows = ctxpool:safe(function(ctx)
        return ctx.model_price("select", "order by model, id")
    end) or json.array()
    local out = json.array()
    local seen = {}
    for _, row in ipairs(rows) do
        local item = normalize(row)
        if not seen[item.model] then
            item.provider = ""
            table.insert(out, item)
            seen[item.model] = true
        end
    end
    return out
end

function M.export_data()
    return {
        version = 2,
        currency = "USD",
        prices = M.list(),
    }
end

function M.import_data(data)
    M.ensure_seed()
    local prices = data and data.prices
    if type(prices) ~= "table" then return nil, "prices array required" end
    local imported, failed = 0, 0
    local errors = json.array()
    for _, item in ipairs(prices) do
        if type(item) ~= "table"
            or type(item.model) ~= "string" or item.model == "" then
            failed = failed + 1
            table.insert(errors, "model is required")
        else
            local row = M.upsert(item)
            if row then imported = imported + 1
            else
                failed = failed + 1
                table.insert(errors, (item.model or "") .. ": save failed")
            end
        end
    end
    return {imported = imported, failed = failed, errors = errors}, nil
end

local function model_leaf(model)
    local value = tostring(model or ""):lower()
    return value:match("([^/]+)$") or value
end

local function shorter_model_price(candidate, current)
    if not current then return true end
    local candidate_model = tostring(candidate.model or "")
    local current_model = tostring(current.model or "")
    if #candidate_model ~= #current_model then return #candidate_model < #current_model end
    local candidate_key = candidate_model:lower()
    local current_key = current_model:lower()
    if candidate_key ~= current_key then return candidate_key < current_key end
    if candidate_model ~= current_model then return candidate_model < current_model end
    return (tonumber(candidate.id) or 0) < (tonumber(current.id) or 0)
end

function M.find(provider, model)
    M.ensure_seed()
    if type(model) ~= "string" or model == "" then return nil end
    local exact = ctxpool:safe(function(ctx)
        return ctx.model_price("one", "where model=? order by id", model)
    end)
    if exact then return normalize(exact) end

    local leaf = model_leaf(model)
    local rows = ctxpool:safe(function(ctx)
        return ctx.model_price("select", "order by model, id")
    end) or json.array()
    local best
    for _, row in ipairs(rows) do
        if model_leaf(row.model) == leaf and shorter_model_price(row, best) then
            best = row
        end
    end
    return best and normalize(best) or nil
end

function M.cost(provider, model, usage)
    local price = M.find(provider, model)
    if not price then return nil, nil end
    local prompt = n(usage.prompt_tokens) or 0
    local output = n(usage.completion_tokens) or 0
    local read = n(usage.cached_tokens) or 0
    local create = n(usage.cache_creation_tokens) or 0
    -- prompt_tokens is the total input window for OpenAI-style usage and is
    -- normalized to include cache tokens for Anthropic-style usage. Cache
    -- tokens must therefore be removed from ordinary input before billing.
    local input = prompt - read - create
    if input < 0 then input = 0 end
    local input_price = price.input_price
    local output_price = price.output_price
    local read_price = price.cache_read_price or 0
    local create_price = price.cache_create_price or 0
    if input_price == nil or output_price == nil then
        return nil, nil
    end
    local value = input * input_price / 1000000
        + output * output_price / 1000000
        + read * read_price / 1000000
        + create * create_price / 1000000
    return value, price.currency
end

function M.upsert(data)
    M.ensure_seed()
    local provider, model = "", data.model
    local saved = ctxpool:safe(function(ctx)
        local row = ctx.model_price("one", "where model=? order by id", model or "")
        local values = {
            provider=provider, model=model,
            input_price=n(data.input_price), output_price=n(data.output_price),
            cache_read_price=n(data.cache_read_price), cache_create_price=n(data.cache_create_price),
            currency=data.currency or (row and row.currency) or "USD", is_default=0, updated_at=os.time(),
        }
        if row then
            row.provider=values.provider; row.model=values.model
            row.input_price=values.input_price; row.output_price=values.output_price
            row.cache_read_price=values.cache_read_price; row.cache_create_price=values.cache_create_price
            row.currency=values.currency; row.is_default=values.is_default; row.updated_at=values.updated_at
            row:update()
            return row
        end
        return ctx.model_price("new", values)
    end)
    return saved and normalize(saved) or nil
end

function M.delete(id)
    return ctxpool:safe(function(ctx)
        return ctx.model_price("delete", "where id=?", tonumber(id))
    end)
end

function M.reset()
    ctxpool:safe(function(ctx) ctx.model_price("delete", "where 1=1") end)
    return M.list()
end

return M
