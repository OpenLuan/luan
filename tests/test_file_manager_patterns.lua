-- Isolated unit tests for filename-only File Manager text-pattern policy.
local json = require "fan.json"
local patterns = assert(loadfile((WORKDIR or "") .. "file_manager_patterns.lua"))()

return function()
    local passed, failed, total = 0, 0, 0

    local function check(name, condition, detail)
        total = total + 1
        if condition then
            passed = passed + 1
            print("PASS  " .. name)
        else
            failed = failed + 1
            print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
        end
    end

    local function rejected(name, value)
        local result, err = patterns.validate(value)
        check(name, result == nil and type(err) == "string" and err ~= "")
    end

    local defaults = patterns.defaults()
    check("defaults are a non-empty JSON array", type(defaults) == "table" and #defaults > 0
        and json.encode(defaults):sub(1, 1) == "[")
    check("defaults include common filename patterns", defaults[1] == ".bash_history"
        and defaults[2] == ".zsh_history" and defaults[3] == "Dockerfile"
        and defaults[#defaults] == "README")

    local empty = json.array()
    local empty_result, empty_err = patterns.validate(empty)
    check("explicit empty array is accepted", empty_result ~= nil and #empty_result == 0 and empty_err == nil
        and json.encode(empty_result) == "[]")
    local empty_config = patterns.get({text_filename_patterns = json.array()})
    check("explicit empty array remains empty in config lookup", #empty_config == 0)

    local valid_input = json.array({"README.md", "Dockerfile.*", "my-file_01.txt"})
    local valid_result, valid_err = patterns.validate(valid_input)
    check("valid filename patterns are accepted", valid_result ~= nil and valid_err == nil
        and #valid_result == 3 and valid_result[1] == "README.md" and valid_result[2] == "Dockerfile.*")
    check("validation returns a copy", valid_result ~= valid_input)
    valid_result[1] = "changed"
    check("validated copy does not mutate input", valid_input[1] == "README.md")

    local first_defaults = patterns.defaults()
    first_defaults[1] = "changed"
    local second_defaults = patterns.defaults()
    check("default calls return independent copies", second_defaults[1] == ".bash_history")

    local fallback = patterns.get({text_filename_patterns = "not-an-array"})
    check("invalid config falls back to defaults", #fallback == #patterns.defaults()
        and fallback[1] == ".bash_history")
    local absent_config = patterns.get(nil)
    check("missing config uses defaults", #absent_config == #patterns.defaults()
        and absent_config[1] == ".bash_history")

    rejected("non-table input is rejected", "README")
    rejected("boolean input is rejected", false)
    rejected("number input is rejected", 42)
    rejected("function input is rejected", function() end)
    rejected("JSON object input is rejected", json.object({filename = "README"}))
    rejected("non-string array member is rejected", json.array({true}))
    rejected("empty pattern is rejected", json.array({""}))
    rejected("slash path is rejected", json.array({"dir/README"}))
    rejected("backslash path is rejected", json.array({"dir\\README"}))
    rejected("newline control character is rejected", json.array({"README\n.md"}))
    rejected("NUL control character is rejected", json.array({"README\0.md"}))
    rejected("leading whitespace is rejected", json.array({" README"}))
    rejected("trailing whitespace is rejected", json.array({"README "}))

    local max_length = string.rep("a", 256)
    local length_result = patterns.validate(json.array({max_length}))
    check("256-byte pattern is accepted", length_result ~= nil and #length_result[1] == 256)
    rejected("257-byte pattern is rejected", json.array({string.rep("a", 257)}))

    local hundred = json.array()
    for i = 1, 100 do hundred[i] = "file" .. tostring(i) end
    local hundred_result = patterns.validate(hundred)
    check("100 patterns are accepted", hundred_result ~= nil and #hundred_result == 100)
    hundred[101] = "file101"
    rejected("101 patterns are rejected", hundred)

    print(string.format("summary total=%d passed=%d failed=%d", total, passed, failed))
    return failed == 0
end
