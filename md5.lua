local openssl = require("openssl")
local md5 = openssl.digest.get("md5")

local M = {}

function M.new(seed)
    local native = md5:new()
    if seed then
        native:update(seed)
    end
    local out = {}
    function out:update(data)
        native:update(data)
        return self
    end
    function out:digest(format)
        local hex = native:final()
        if format == true or format == "binary" then
            return openssl.hex(hex, false)
        end
        return hex
    end
    function out:reset()
        native = md5:new()
        return self
    end
    return out
end

return M
