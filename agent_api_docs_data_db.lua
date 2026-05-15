-- luan/agent_api_docs_data_db.lua | Auto-split static docs part (from agent_tools get_lua_api_docs).
return {
    ["lfs"] = [[lfs — LuaFileSystem (sandboxed to workspace)
lfs.dir(path)              — iterator over directory entries
lfs.mkdir(path)            — create directory
lfs.rmdir(path)            — remove empty directory
lfs.attributes(path)       — file attributes table {mode, size, modification, ...}
lfs.attributes(path, key)  — single attribute value
  mode: "file", "directory", "link"
All paths are relative to workspace root. Path traversal ("..") is blocked.]],
    ["orm"] = [[orm — Database ORM (via sqlite3.open + orm.new)
Setup:
  local db = sqlite3.open("mydata.db")
  local ctx = orm.new(db, {
    users = { name = "TEXT", age = "INTEGER", email = "TEXT" }
  })
  -- Auto-creates table with id INTEGER PRIMARY KEY AUTOINCREMENT + defined columns
  -- Auto-adds new columns if model changes (ALTER TABLE)
IMPORTANT: reuse db and ctx — do NOT call sqlite3.open/orm.new repeatedly.
Store them in module-level locals and reuse across requests.

Table operations (via ctx.tablename) — IMPORTANT: use parentheses CALL syntax, NOT colon/dot method syntax.
WRONG: ctx.items:select() or ctx.items.select()
CORRECT: ctx.items("select") or ctx.items("one", "WHERE id=?", id)
  ctx.users("new", {name="alice", age=30})     — insert, returns row with .id
  ctx.users("insert", {name="bob", age=25})    — alias for "new"
  ctx.users("select")                          — select all rows
  ctx.users("select", "WHERE age > ?", 25)     — select with SQL WHERE clause
  ctx.users("list")                            — alias for "select"
  ctx.users("one", "WHERE name = ?", "alice")  — single row or nil (LIMIT 1)
  ctx.users("delete", "WHERE age < ?", 18)     — delete matching rows

Field queries (shorthand):
  ctx.users.name("=?", "alice")               — WHERE name = value
  ctx.users.name(" LIKE ?", "%%pattern%%")    — WHERE name LIKE pattern

Row object methods:
  row.field = newvalue; row:update()          — modify then save
  row:delete() / row:remove()                 — delete row

Iterator:
  ctx.users(function(row) ... end)            — iterate all rows, return true to break
  ctx.users(function(row) ... end, "WHERE age > ?", 25)  — filtered

IMPORTANT: ORM row objects contain metatables and CANNOT be directly returned as JSON.
You MUST convert to a plain table first:
  local function plain_row(row, fields)
    local t = {id = row.id}
    for _, f in ipairs(fields) do t[f] = row[f] end
    return t
  end

Raw SQL on ctx (with bind parameters):
  ctx:select("SELECT * FROM users WHERE age > ?", 25)  — returns array of row tables
  ctx:insert("INSERT INTO users (name) VALUES (?)", "x")
  ctx:update("UPDATE users SET age = ? WHERE id = ?", 31, 1)
  ctx:delete("DELETE FROM users WHERE id = ?", 1)]],
    ["sqlite3"] = [[sqlite3 — SQLite3 database library

IMPORTANT — store db on _S:
  Module-level locals are cleared on reload_lua. If you open a db handle at
  module top-level (`local db = sqlite3.open(...)`), every reload creates a new
  connection while the old one may still be in-flight, causing "database is
  locked" errors and leaked file descriptors.
  _S persists across requests AND across reload_lua (cleared only on server
  restart or site deletion). Always use:
    _S.db = _S.db or sqlite3.open("data.db")
    local db = _S.db
  This reuses the connection across hot-reloads; _S itself is NOT durable storage.
  Server restart loses all _S references and all in-memory database contents;
  file-backed database contents persist independently of the connection handle.
  Keep reusable handles and small bounded state in _S, not large query results,
  complete responses, histories, or test/probe datasets. Strong references in _S
  prevent GC from reclaiming retained data across requests and reload_lua.
  Persist important/large data to files or databases and keep only IDs, paths,
  or summaries in _S. Close unused handles and remove their references.

Opening databases:
  _S.db = _S.db or sqlite3.open("data.db")  — file in sandboxed db/ directory
  _S.mem = _S.mem or sqlite3.open_memory()   — in-memory (lost on restart)

Database methods:
  db:execute(sql)                     — execute DDL/DML (no bind params, use prepare for params)
  db:exec(sql)                        — alias for execute
  db:nrows(sql)                       — iterator: for row in db:nrows(sql) do ... end
                                each row is {col=val, ...} table
  db:urows(sql)                       — iterator: unnamed values (for a, b in db:urows(...))
  db:rows(sql)                        — iterator: rows as arrays [1]=col1, [2]=col2, ...
  db:prepare(sql)                     — create prepared statement for parameterized queries
  db:last_insert_rowid()              — last auto-increment id
  db:changes()                        — rows affected by last statement
  db:total_changes()                  — total rows changed since connection opened
  db:isopen()                         — check if db is open
  db:errmsg()                         — last error message
  db:close()                          — close connection (rarely needed with _S)
  db:busy_timeout(ms)                 — set busy timeout in milliseconds
  db:interrupt()                      — interrupt long-running query

Prepared statements:
  local stmt = db:prepare("SELECT * FROM items WHERE name = ?")
  stmt:bind_values("hello")           — bind positional parameters
  stmt:bind_names({name="hello"})     — bind named parameters (:name)
  stmt:step()                         — execute one step (SQLITE_ROW or SQLITE_DONE)
  stmt:reset()                        — reset to re-execute with new bindings
  stmt:finalize()                     — release statement
  stmt:nrows() / stmt:urows() / stmt:rows()  — iterators over results
  stmt:columns()                      — number of result columns
  stmt:get_names()                    — array of column names
  stmt:get_types()                    — array of column types

Constants:
  sqlite3.OK, sqlite3.ERROR, sqlite3.ROW, sqlite3.DONE, sqlite3.BUSY
  sqlite3.INTEGER, sqlite3.FLOAT, sqlite3.TEXT, sqlite3.BLOB

Note: db:execute does NOT support bind parameters.
For parameterized queries, use prepare+bind_values or use orm.new() which handles this.

Example:
  _S.db = _S.db or sqlite3.open("data.db")
  local db = _S.db
  db:execute("CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, name TEXT)")
  local stmt = db:prepare("INSERT INTO items (name) VALUES (?)")
  stmt:bind_values("hello")
  stmt:step()
  stmt:finalize()
  for row in db:nrows("SELECT * FROM items") do print(row.name) end]],
    ["websocket"] = [[WebSocket handlers
Define onWebSocket(req, resp) to handle WebSocket connections.
When a client sends a WebSocket upgrade request, the framework automatically detects it and routes to onWebSocket.
A handler can define BOTH onGet/onPost AND onWebSocket — regular HTTP and WebSocket coexist on the same route.

WebSocket methods on req:
- req:websocket_accept() — complete the upgrade handshake (sends 101 Switching Protocols)
- req:websocket_receive() — wait for a frame, returns data, opcode (text=1, binary=2, close=8)
- req:websocket_send(data, opcode) — send a frame (opcode: 1=text, 2=binary)
- req:websocket_state() — returns "open", "closed", or "not_websocket"
- req:websocket_close(code, reason) — send close frame
- req:websocket_ping(payload) — send ping
- req:websocket_pong(payload) — send pong

Example — echo server:
  function onWebSocket(req, resp)
    req:websocket_accept()
    while req:websocket_state() == "open" do
      local data, opcode = req:websocket_receive()
      if data then
req:websocket_send(data, opcode)
      else
break
      end
    end
  end

Example — chat broadcast (using a shared module):
  -- handle/ws_chat.lua
  local chat = require("chat")
  function onWebSocket(req, resp)
    req:websocket_accept()
    local user = req.user.username
    chat.add_client(user, req)
    while req:websocket_state() == "open" do
      local data, opcode = req:websocket_receive()
      if data and opcode == 1 then
chat.broadcast(user .. ": " .. data)
      else
break
      end
    end
    chat.remove_client(user)
  end

Client-side JavaScript:
  const ws = new WebSocket(`ws://${location.host}/SLUG/ws_echo`);
  ws.onmessage = (e) => console.log("Received:", e.data);
  ws.onopen = () => ws.send("hello");]],
}
