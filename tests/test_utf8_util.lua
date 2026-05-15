-- Isolated UTF-8 validator/sanitizer regression; no network or filesystem writes.
return function()
    local root = WORKDIR or ""
    local path = root .. "utf8_util.lua"
    local checks = 0
    local function check(name, value)
        assert(value, name)
        checks = checks + 1
    end
    local function load_util(fan)
        local env = setmetatable({
            require = function(name)
                assert(name == "fan", "unexpected require: " .. tostring(name))
                return fan
            end,
        }, {__index = _G})
        return assert(loadfile(path, "t", env))()
    end
    local function char(...)
        return string.char(...)
    end

    -- Native implementations must be used when present.
    local native_valid_calls, native_sanitize_calls = 0, 0
    local native_util = load_util({
        is_valid_utf8 = function(value)
            native_valid_calls = native_valid_calls + 1
            return value == "native-valid"
        end,
        sanitize_utf8 = function(value)
            native_sanitize_calls = native_sanitize_calls + 1
            return "native-sanitized"
        end,
    })
    check("native validator takes priority", native_util.is_valid_utf8("native-valid")
        and native_valid_calls == 1)
    check("native sanitizer takes priority", native_util.sanitize_utf8("input") == "native-sanitized"
        and native_sanitize_calls == 1)

    -- Either native helper may be absent independently.
    local validator_calls = 0
    local no_sanitizer = load_util({is_valid_utf8 = function(value)
        validator_calls = validator_calls + 1
        return value == "native-only"
    end})
    check("missing native sanitizer falls back", no_sanitizer.sanitize_utf8(char(0xFF)) == "\xEF\xBF\xBD")
    check("present native validator works without sanitizer", no_sanitizer.is_valid_utf8("native-only")
        and validator_calls == 1)

    local sanitizer_calls = 0
    local no_validator = load_util({sanitize_utf8 = function(value)
        sanitizer_calls = sanitizer_calls + 1
        return "native-clean"
    end})
    check("missing native validator falls back", no_validator.is_valid_utf8("plain ASCII"))
    check("present native sanitizer works without validator", no_validator.sanitize_utf8("input") == "native-clean"
        and sanitizer_calls == 1)

    local pure = load_util({})
    local valid_samples = {
        {"nil", nil},
        {"empty", ""},
        {"ASCII", "plain ASCII"},
        {"CJK", "中文测试"},
        {"emoji", "🌍🧪"},
    }
    for _, sample in ipairs(valid_samples) do
        check(sample[1] .. " valid", pure.is_valid_utf8(sample[2]))
        check(sample[1] .. " sanitization unchanged", pure.sanitize_utf8(sample[2]) == (sample[2] or ""))
    end

    local invalid_samples = {
        {"isolated continuation", char(0x80)},
        {"overlong two-byte", char(0xC0, 0xAF)},
        {"overlong three-byte", char(0xE0, 0x80, 0x80)},
        {"overlong four-byte", char(0xF0, 0x80, 0x80, 0x80)},
        {"surrogate", char(0xED, 0xA0, 0x80)},
        {"above U+10FFFF", char(0xF4, 0x90, 0x80, 0x80)},
        {"invalid lead", char(0xF5, 0x80, 0x80, 0x80)},
        {"truncated two-byte", char(0xC2)},
        {"truncated three-byte", char(0xE2, 0x82)},
        {"truncated four-byte", char(0xF0, 0x9F, 0x8C)},
    }
    for _, sample in ipairs(invalid_samples) do
        local name, input = sample[1], sample[2]
        check(name .. " rejected", not pure.is_valid_utf8(input))
        local cleaned = pure.sanitize_utf8(input)
        check(name .. " replaced", cleaned == string.rep("\xEF\xBF\xBD", #input))
        check(name .. " sanitized output is valid", pure.is_valid_utf8(cleaned))
    end

    local mixed = "A" .. char(0x80) .. "中" .. char(0xF4, 0x90, 0x80, 0x80) .. "🌍"
    local cleaned_mixed = pure.sanitize_utf8(mixed)
    check("mixed sanitized output remains valid", pure.is_valid_utf8(cleaned_mixed))
    check("mixed valid text is retained", cleaned_mixed == "A\xEF\xBF\xBD中"
        .. string.rep("\xEF\xBF\xBD", 4) .. "🌍")

    check("binary field placeholder", pure.sanitize_binary_field(char(0xFF), "payload")
        == "[binary data, 1 bytes]")
    check("valid binary field unchanged", pure.sanitize_binary_field("你好") == "你好")
    check("non-string binary field unchanged", pure.sanitize_binary_field(42) == 42)
    check("truncate preserves complete UTF-8", pure.truncate("A🌍B", 5) == "A🌍")
    check("truncate omits partial UTF-8 after ASCII", pure.truncate("A🌍B", 2) == "A")
    check("truncate omits partial UTF-8", pure.truncate("A🌍B", 4) == "A")
    check("truncate zero bytes", pure.truncate("A🌍B", 0) == "")

    print("UTF-8 utility checks=" .. checks)
    return true
end
