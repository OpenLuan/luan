-- Native digest raw-mode type validation; no HTTP or external services.
return function()
    local md5 = require "md5"
    assert(debug.getinfo(md5.new, "S").what == "C", "native md5 required")
    local expected = "900150983cd24fb0d6963f7d28e17f72"
    local checks = 0
    local function check(ok, name)
        assert(ok, name)
        checks = checks + 1
        print("  PASS: " .. name)
    end
    local function hex(value)
        return (value:gsub(".", function(c) return string.format("%02x", c:byte()) end))
    end
    local ctx = md5.new():update("abc")
    check(ctx:digest() == expected, "omitted raw returns hex")
    check(ctx:digest(nil) == expected, "nil raw returns hex")
    check(ctx:digest(false) == expected, "false raw returns hex")
    check(hex(ctx:digest(true)) == expected, "true raw returns binary")
    check(md5.digest("abc", false) == expected, "direct digest false returns hex")
    check(hex(md5.digest("abc", true)) == expected, "direct digest true returns binary")
    local invalid = {"hex", "binary", "", 0, 1, {}, function() end,
        coroutine.create(function() end), md5.new()}
    for _, value in ipairs(invalid) do
        for _, direct in ipairs({false, true}) do
            local ok, err = pcall(function()
                if direct then return md5.digest("abc", value) end
                return ctx:digest(value)
            end)
            check(not ok and tostring(err):find("boolean or nil expected", 1, true) ~= nil,
                (direct and "direct" or "context") .. " rejects " .. type(value))
        end
    end
    check(ctx:digest(false) == expected, "rejected calls preserve context")
    ctx:update("d")
    check(ctx:digest(false) == "e2fc714c4727ee9395f324cd2e7f331f", "context remains reusable")
    local helpers = require "providers_helper"
    local ref = helpers.make_ref({api_key = "abc", name = ""}, 1)
    check(ref == expected, "provider ref uses hexadecimal digest")
    check(helpers.make_ref({api_key = "abc", name = ""}, 1) == ref,
        "provider ref remains deterministic")
    print(string.format("Native digest: %d checks passed", checks))
    return true
end
