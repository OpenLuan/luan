local file_scan = require "file_scan"
local lfs = require "lfs"

local function check(name, condition, detail)
    if condition then
        print("PASS  " .. name)
        return true
    end
    print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    return false
end

local function scan(root_path, pattern)
    local ok, raw = file_scan.scan(root_path, "grep", pattern, 20, 50, 0, {
        pattern_mode = "literal",
        skip_dirs = {},
    })
    if not ok then return nil, raw end
    return raw
end

return function()
    local root = os.getenv("FILE_SCAN_TEST_ROOT")
    if not root or root == "" then
        print("FAIL  FILE_SCAN_TEST_ROOT is not configured")
        return false
    end
    local root_attr = lfs.attributes(root)
    if not root_attr or root_attr.mode ~= "directory" then
        print("FAIL  FILE_SCAN_TEST_ROOT fixture is not deployed: " .. root)
        return false
    end

    local passed = true
    local five_raw, five_err = scan(root .. "/five", "SYMLINK_DEPTH_FIVE_MARKER")
    passed = check("five symlink-directory levels are traversed", five_raw and five_raw:find("SYMLINK_DEPTH_FIVE_MARKER", 1, true) ~= nil, five_err or five_raw) and passed

    local six_raw, six_err = scan(root .. "/six", "SYMLINK_DEPTH_SIX_MARKER")
    passed = check("sixth symlink-directory level is not traversed", six_raw and six_raw:find("SYMLINK_DEPTH_SIX_MARKER", 1, true) == nil, six_err or six_raw) and passed

    local normal_raw, normal_err = scan(root .. "/normal", "NORMAL_DIRECTORY_MARKER")
    passed = check("normal directories remain recursively traversable", normal_raw and normal_raw:find("NORMAL_DIRECTORY_MARKER", 1, true) ~= nil, normal_err or normal_raw) and passed

    return passed
end
