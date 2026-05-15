local fan = require "fan"
local json = require "fan.json"

return function()
local passed = 0
local failed = 0

local function pass(name)
    passed = passed + 1
    print("  PASS: " .. name)
end

local function fail(name, detail)
    failed = failed + 1
    print("  FAIL: " .. name)
    if detail then print("        " .. detail) end
end

local function assert_eq(name, got, expected)
    if got == expected then
        pass(name)
    else
        fail(name, "expected " .. tostring(expected) .. ", got " .. tostring(got))
    end
end

local function assert_match(name, got, pattern)
    if type(got) == "string" and got:find(pattern) then
        pass(name)
    else
        fail(name, "expected match '" .. pattern .. "', got " .. tostring(got))
    end
end

local function assert_error(name, fn)
    local ok, value = pcall(fn)
    if not ok or value == nil then
        pass(name)
    else
        fail(name, "expected error result, got success")
    end
end

print("=== JSON Tests ===")

-- Encode: primitives
print("")
print("-- Encode Primitives --")

assert_eq("encode nil", json.encode(nil), "null")
assert_eq("encode true", json.encode(true), "true")
assert_eq("encode false", json.encode(false), "false")
assert_eq("encode integer", json.encode(42), "42")
assert_eq("encode negative", json.encode(-7), "-7")
assert_eq("encode float roundtrip", json.decode(json.encode(3.14)), 3.14)
assert_eq("encode zero", json.encode(0), "0")
assert_eq("encode empty string", json.encode(""), '""')
assert_eq("encode simple string", json.encode("hello"), '"hello"')

-- Encode: string escaping
print("")
print("-- Encode String Escaping --")

assert_eq("encode backslash", json.encode("a\\b"), '"a\\\\b"')
assert_eq("encode quote", json.encode('a"b'), '"a\\"b"')
assert_eq("encode newline", json.encode("a\nb"), '"a\\nb"')
assert_eq("encode tab", json.encode("a\tb"), '"a\\tb"')
assert_eq("encode carriage return", json.encode("a\rb"), '"a\\rb"')
assert_eq("encode backspace", json.encode("a\bb"), '"a\\bb"')
assert_eq("encode formfeed", json.encode("a\fb"), '"a\\fb"')
assert_eq("encode null byte", json.encode("a\0b"), '"a\\u0000b"')

-- Encode: arrays
print("")
print("-- Encode Arrays --")

assert_eq("encode empty array", json.encode(json.array()), "[]")
assert_eq("encode array", json.encode({1, 2, 3}), "[1,2,3]")
assert_eq("encode string array", json.encode({"a", "b"}), '["a","b"]')
assert_eq("encode nested array", json.encode({{1, 2}, {3, 4}}), "[[1,2],[3,4]]")
assert_eq("encode mixed array", json.encode({1, "two", true, false}), '[1,"two",true,false]')

-- Encode: objects
print("")
print("-- Encode Objects --")

assert_eq("encode empty object", json.encode(json.object()), "{}")
local obj_str = json.encode({a = 1})
assert_match("encode simple object", obj_str, '"a":1')
local obj2_str = json.encode({name = "test", value = true})
assert_match("encode multi-key object", obj2_str, '"name":"test"')
assert_match("encode multi-key object (2)", obj2_str, '"value":true')

-- Encode: nested structures
print("")
print("-- Encode Nested --")

local nested = {items = {1, 2, 3}, meta = {count = 3}}
local nested_str = json.encode(nested)
assert_match("encode nested obj+arr", nested_str, '"items":%[1,2,3%]')
assert_match("encode nested obj+obj", nested_str, '"count":3')

-- Encode: special constants
print("")
print("-- Encode Constants --")

assert_eq("encode json.null sentinel", json.encode(json.null), "null")

-- Encode: json.array / json.object metatables
print("")
print("-- Encode Array/Object Metatables --")

assert_eq("encode json.array({})", json.encode(json.array({})), "[]")
assert_eq("encode json.object({})", json.encode(json.object({})), "{}")
assert_eq("encode json.array with items", json.encode(json.array({1, 2})), "[1,2]")

-- Encode: error cases
print("")
print("-- Encode Errors --")

assert_error("encode NaN", function() json.encode(0/0) end)
assert_error("encode inf", function() json.encode(math.huge) end)
assert_error("encode -inf", function() json.encode(-math.huge) end)
assert_error("encode function", function() json.encode(function() end) end)
assert_error("encode circular ref", function()
    local t = {}
    t.self = t
    json.encode(t)
end)
assert_error("encode sparse array", function() json.encode({[1] = "a", [3] = "b"}) end)
assert_error("encode mixed keys", function() json.encode({[1] = "a", b = "c"}) end)

-- Decode: primitives
print("")
print("-- Decode Primitives --")

assert_eq("decode null returns sentinel", json.decode("null"), json.null)
assert_eq("decode null == json.null", json.decode("null") == json.null, true)
assert_eq("json.null is permanent sentinel", json.null ~= nil, true)
assert_eq("decode null remains sentinel", json.decode("null"), json.null)
assert_eq("decode true", json.decode("true"), true)
assert_eq("decode false", json.decode("false"), false)
assert_eq("decode integer", json.decode("42"), 42)
assert_eq("decode negative", json.decode("-7"), -7)
assert_eq("decode float", json.decode("3.14"), 3.14)
assert_eq("decode exponent", json.decode("1e3"), 1000)
assert_eq("decode neg exponent", json.decode("1.5e-2"), 0.015)
assert_eq("decode zero", json.decode("0"), 0)
assert_eq("decode empty string", json.decode('""'), "")
assert_eq("decode simple string", json.decode('"hello"'), "hello")

-- Decode: string escaping
print("")
print("-- Decode String Escaping --")

assert_eq("decode backslash", json.decode('"a\\\\b"'), "a\\b")
assert_eq("decode quote", json.decode('"a\\"b"'), 'a"b')
assert_eq("decode newline", json.decode('"a\\nb"'), "a\nb")
assert_eq("decode tab", json.decode('"a\\tb"'), "a\tb")
assert_eq("decode carriage return", json.decode('"a\\rb"'), "a\rb")
assert_eq("decode backspace", json.decode('"a\\bb"'), "a\bb")
assert_eq("decode formfeed", json.decode('"a\\fb"'), "a\fb")
assert_eq("decode slash", json.decode('"a\\/b"'), "a/b")
assert_eq("decode unicode escape", json.decode('"\\u0041"'), "A")
assert_eq("decode unicode CJK", json.decode('"\\u4e2d"'), "\228\184\173")
assert_eq("decode surrogate pair", json.decode('"\\uD83D\\uDE00"'), "\240\159\152\128")

-- Decode: arrays
print("")
print("-- Decode Arrays --")

local arr = json.decode("[]")
assert_eq("decode empty array type", type(arr), "table")
assert_eq("decode empty array length", #arr, 0)

arr = json.decode("[1,2,3]")
assert_eq("decode array[1]", arr[1], 1)
assert_eq("decode array[2]", arr[2], 2)
assert_eq("decode array[3]", arr[3], 3)

arr = json.decode('["a","b","c"]')
assert_eq("decode string array[1]", arr[1], "a")
assert_eq("decode string array[3]", arr[3], "c")

arr = json.decode("[[1,2],[3,4]]")
assert_eq("decode nested array[1][2]", arr[1][2], 2)
assert_eq("decode nested array[2][1]", arr[2][1], 3)

-- Decode: objects
print("")
print("-- Decode Objects --")

local obj = json.decode("{}")
assert_eq("decode empty object type", type(obj), "table")
assert_eq("decode empty object next", next(obj), nil)

obj = json.decode('{"a":1,"b":2}')
assert_eq("decode object.a", obj.a, 1)
assert_eq("decode object.b", obj.b, 2)

obj = json.decode('{"name":"test","active":true,"count":null}')
assert_eq("decode object.name", obj.name, "test")
assert_eq("decode object.active", obj.active, true)
assert_eq("decode object.count == json.null", obj.count == json.null, true)

-- Decode: nested structures
print("")
print("-- Decode Nested --")

local data = json.decode('{"items":[1,2,3],"meta":{"count":3}}')
assert_eq("decode nested items[2]", data.items[2], 2)
assert_eq("decode nested meta.count", data.meta.count, 3)

-- Decode: whitespace handling
print("")
print("-- Decode Whitespace --")

assert_eq("decode leading spaces", json.decode("  42"), 42)
assert_eq("decode trailing spaces", json.decode("42  "), 42)
assert_eq("decode spaced array", json.decode("[ 1 , 2 , 3 ]")[2], 2)
assert_eq("decode spaced object", json.decode('{ "a" : 1 }').a, 1)
assert_eq("decode multiline", json.decode('{\n  "x": true\n}').x, true)

-- Decode: error cases
print("")
print("-- Decode Errors --")

assert_error("decode non-string arg", function() json.decode(123) end)
assert_error("decode empty string", function() json.decode("") end)
assert_error("decode trailing garbage", function() json.decode("42 abc") end)
assert_error("decode unclosed string", function() json.decode('"hello') end)
assert_error("decode unclosed array", function() json.decode("[1,2") end)
assert_error("decode unclosed object", function() json.decode('{"a":1') end)
assert_error("decode invalid literal", function() json.decode("tru") end)
assert_error("decode invalid number", function() json.decode("1.2.3") end)
assert_error("decode control char in string", function() json.decode('"a\1b"') end)
assert_error("decode invalid escape", function() json.decode('"\\x"') end)
assert_error("decode object missing colon", function() json.decode('{"a" 1}') end)
assert_error("decode object non-string key", function() json.decode('{1:"a"}') end)

-- Roundtrip tests
print("")
print("-- Roundtrip --")

local function values_equal(left, right)
    if type(left) ~= type(right) then return false end
    if type(left) ~= "table" then return left == right end
    for key, value in pairs(left) do
        if not values_equal(value, right[key]) then return false end
    end
    for key, value in pairs(right) do
        if not values_equal(value, left[key]) then return false end
    end
    return true
end

local function roundtrip(name, value)
    local encoded = json.encode(value)
    local decoded = json.decode(encoded)
    assert_eq("roundtrip " .. name, values_equal(decoded, value), true)
end

roundtrip("integer", 42)
roundtrip("string", "hello world")
roundtrip("boolean true", true)
roundtrip("array", {1, 2, 3})
roundtrip("nested", {items = json.array({1, 2}), name = "test"})

-- Summary
print("")
print(string.format("=== Results: %d passed, %d failed ===", passed, failed))

if failed > 0 then
        return false
    end
    return true
end
