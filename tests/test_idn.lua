local idn = require "idn"

return function()
    assert(idn.to_ascii("例子") == "xn--fsqu00a", "Chinese label must use RFC 3492 Punycode")
    assert(idn.to_ascii("中国") == "xn--fiqs8s", "Chinese country label must use Punycode")
    assert(idn.to_ascii("Example") == "example", "ASCII hostname labels should be lowercased")
    assert(idn.to_ascii("例子.") == "xn--fsqu00a.", "root label separator must be preserved")
    assert(idn.normalize_url("https://例子.中国/path?q=中文#片段")
        == "https://xn--fsqu00a.xn--fiqs8s/path?q=中文#片段",
        "only the authority hostname should be converted")
    assert(idn.normalize_url("https://[::1]:8443/path") == "https://[::1]:8443/path",
        "IPv6 literals must remain unchanged")
    local bad, bad_err = idn.to_ascii("例子..中国")
    assert(not bad and bad_err, "empty hostname labels must be rejected")
    print("PASS IDN Punycode hostname normalization")
    return true
end
