-- Run the downloaded LuaCov reporter inside the Luan Lua process.
local root = os.getenv("LUAN_LUACOV_PATH")
assert(root and root ~= "", "LUAN_LUACOV_PATH is required")
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
dofile(root .. "/bin/luacov")
