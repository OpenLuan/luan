-- agent_api_docs_data_misc.lua: zlib/iconv/mcp static docs (split from agent_tools get_lua_api_docs).
return {
    ["zlib"] = [=[zlib — Compression/decompression (lzlib)
zlib.compress(data [, level [, method [, windowBits]]])
  Compress string. Returns compressed data.
  level: 0-9 (0=none, 1=fastest, 9=best), nil for default
  windowBits: 15 (zlib), 31 (15+16, gzip format), -15 (raw deflate)
zlib.decompress(data [, windowBits])
  Decompress data. windowBits must match what was used to compress.
zlib.deflate(sink [, level [, method [, windowBits]]])
  Create streaming deflate stream.
  sink: function(data) or table with :write(data) method
  Returns stream with :write(data), :flush(), :close(), :adler()
zlib.inflate(source [, windowBits])
  Create streaming inflate stream.
  source: function() or table with :read() method
  Returns stream with :read("*a"), :lines(), :close(), :adler()
zlib.adler32([checksum,] string)    — compute Adler-32 checksum
zlib.crc32([checksum,] string)      — compute CRC-32 checksum
zlib.version()                      — returns zlib version string

Constants:
  zlib.BEST_SPEED, zlib.BEST_COMPRESSION, zlib.DEFAULT_COMPRESSION, zlib.NO_COMPRESSION

Examples:
  -- Simple compress/decompress (zlib format)
  local compressed = zlib.compress("hello world")
  local original = zlib.decompress(compressed)

  -- Gzip format (windowBits = 15+16 = 31)
  local gzipped = zlib.compress(data, nil, nil, 31)
  local original = zlib.decompress(gzipped, 31)

  -- Streaming deflate with gzip
  local chunks = {}
  local stream = zlib.deflate(
    function(chunk) table.insert(chunks, chunk) end,
    9, nil, 31)
  stream:write("hello world")
  stream:close()
  local compressed = table.concat(chunks)

  -- Streaming inflate
  local stream = zlib.inflate(function() return compressed end, 31)
  local original = stream:read("*a")
  stream:close()

  -- CRC32 / Adler32 checksum
  local crc = zlib.crc32("hello world")
  local adler = zlib.adler32("hello world")]=],
    ["iconv"] = [[iconv — Character set conversion (libiconv binding)

iconv.new(to, from)
  Create a converter. Returns converter object, or nil on unsupported encoding.
  to/from: encoding names like "UTF-8", "GBK", "ISO-8859-1", "UTF-16LE", "UTF-32LE"
  Suffixes: "//IGNORE" (skip invalid chars), "//TRANSLIT" (approximate replacements)

cd:iconv(str)
  Convert string. Returns: converted_string, error_code
  error_code: nil on success, or iconv.ERROR_INVALID, iconv.ERROR_INCOMPLETE, iconv.ERROR_NO_MEMORY
  On error, returns partial conversion up to the first invalid byte.

Constants:
  iconv.ERROR_INVALID     — invalid byte sequence in input
  iconv.ERROR_INCOMPLETE  — incomplete byte sequence at end of input
  iconv.ERROR_NO_MEMORY   — output buffer overflow
  iconv.ERROR_FINALIZED   — converter already finalized
  iconv.ERROR_UNKNOWN     — unknown error

Common encodings: UTF-8, UTF-16LE, UTF-16BE, UTF-32LE, UTF-32BE, GBK, GB2312, GB18030,
  BIG5, SHIFT_JIS, EUC-JP, ISO-8859-1, WINDOWS-1252, ASCII

Examples:
  -- Convert GBK to UTF-8
  local cd = iconv.new("UTF-8", "GBK")
  local utf8_str = cd:iconv(gbk_data)

  -- Convert with error handling
  local cd = iconv.new("UTF-8//IGNORE", "SHIFT_JIS")
  local result, err = cd:iconv(input)
  if err then print("conversion had errors, partial result returned") end

  -- Validate and sanitize UTF-8 (roundtrip through UTF-32)
  local cd1 = iconv.new("UTF-32LE", "UTF-8")
  local _, err = cd1:iconv(s)
  if err then
    -- has invalid bytes, clean them
    local cd2 = iconv.new("UTF-32LE//IGNORE", "UTF-8")
    local utf32 = cd2:iconv(s)
    local cd3 = iconv.new("UTF-8", "UTF-32LE")
    s = cd3:iconv(utf32)
  end]],
    ["mcp"] = [[mcp — Model Context Protocol client (ROOT users only)

Calls into configured MCP servers from inside the site sandbox. Same lazy-connected,
cached clients as the agent's list_mcp_tools / call_mcp_tool tools — so the first call
spawns the subprocess (may prompt for permission on Xcode etc.) and subsequent calls
reuse it.

mcp.servers()
  Returns array of {name, description, disabled} for every configured MCP server.

mcp.list_tools(server_name)
  Returns array of tool descriptors (name, description, inputSchema) or nil, err.

mcp.call(server_name, tool_name, arguments)
  Calls a tool. `arguments` is a Lua table; pass {} for no args.
  Returns the MCP result table (usually {content = {{type="text", text="..."}, ...}})
  or nil, err.

Examples:
  -- Discover servers
  for _, s in ipairs(mcp.servers()) do
    if not s.disabled then print(s.name) end
  end

  -- Find available tools on a server
  local tools, err = mcp.list_tools("xcode")
  for _, t in ipairs(tools or {}) do
    print(t.name, t.description)
  end

  -- Call a tool
  local result, err = mcp.call("xcode", "XcodeRead", {path = "Main.swift"})
  if result and result.content then
    for _, block in ipairs(result.content) do
      if block.type == "text" then print(block.text) end
    end
  end]],
}
