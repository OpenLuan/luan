local fan_orm = require("fan.orm")

local M = {}

local function build_model(model, driver)
    local legacy = {}
    setmetatable(legacy, {
        __call = function(_, op, ...)
            if op == "new" or op == "insert" then
                return model.insert(...)
            elseif op == "list" or op == "select" then
                local where = select(1, ...)
                if type(where) == "string" then
                    local args = {select(2, ...)}
                    local rows = model.raw_query("SELECT * FROM " .. driver:quote_ident(model._name) .. " " .. where, table.unpack(args))
                    return rows
                end
                return model.list()
            elseif op == "one" then
                local where = select(1, ...)
                if type(where) == "string" then
                    local args = {select(2, ...)}
                    local rows = model.raw_query("SELECT * FROM " .. driver:quote_ident(model._name) .. " " .. where .. " LIMIT 1", table.unpack(args))
                    local row = rows and rows[1] or nil
                    if row then setmetatable(row, model._row_mt) end
                    return row
                end
                return model.find_by(where)
            elseif op == "delete" then
                local where = select(1, ...)
                if type(where) == "string" then
                    local args = {select(2, ...)}
                    local rows = model.raw_query("SELECT id FROM " .. driver:quote_ident(model._name) .. " " .. where, table.unpack(args))
                    for _, row in ipairs(rows or {}) do model.delete(row.id) end
                    return true
                end
                return model.delete(where)
            elseif op == "update" then
                return model.update(...)
            end
            error("unsupported legacy ORM operation: " .. tostring(op))
        end,
    })
    return legacy
end

function M.new(db, schema)
    local driver = fan_orm.sqlite_driver(db)
    local ctx = fan_orm.new_context(driver)
    local legacy = {}
    function legacy:select(sql, ...)
        return driver:query(sql, ...)
    end
    for name, definition in pairs(schema or {}) do
        local model, err = ctx:define(name, definition)
        if not model then error(err or ("failed to define model " .. name)) end
        legacy[name] = build_model(model, driver)
    end
    return legacy
end

return M
