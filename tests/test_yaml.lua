local yaml = require "yaml"

return function()
    local function check(name, condition)
        if not condition then error("FAIL " .. name) end
        print("PASS " .. name)
    end

    local value, err = yaml.decode([[name: sf-mobile
description: >
  Measure API response times
  and call real APIs.
allowed-tools:
  - Read
  - Grep
metadata:
  enabled: true
  retries: 3
tags: [performance, android]
]])
    check("decode mapping", not err and value.name == "sf-mobile")
    check("decode folded scalar", value.description == "Measure API response times and call real APIs.\n")
    check("decode sequence", value["allowed-tools"][1] == "Read" and value["allowed-tools"][2] == "Grep")
    check("decode nested mapping", value.metadata.enabled == true and value.metadata.retries == 3)
    check("decode flow sequence", value.tags[1] == "performance" and value.tags[2] == "android")

    local literal = yaml.decode("description: |-\n  first line\n  # keep this text\n  second line\n")
    check("decode literal scalar", literal.description == "first line\n# keep this text\nsecond line")

    local quoted = yaml.decode("name: \"quoted # name\"\nvalue: 'it''s fine'\nobject: {a: 1, b: false}\n")
    check("decode quoted scalars", quoted.name == "quoted # name" and quoted.value == "it's fine")
    check("decode flow mapping", quoted.object.a == 1 and quoted.object.b == false)

    local _, invalid = yaml.decode("name: test\n  invalid: true\n")
    check("reject invalid indentation", invalid ~= nil)
    local _, tabs = yaml.decode("name:\n\tbad\n")
    check("reject tab indentation", tabs ~= nil)
    return true
end
