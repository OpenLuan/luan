-- Durable file-tool audit, independent of conversation messages and compaction.
local json = require "fan.json"
local sqlite = require "sqlite_compat"
local history = require "chat_history"
local fan = require "fan"
local M = {}
M.tools = {edit_file=true,create_file=true,create_dir=true,delete_file=true}

-- Deliberately keep only the integer primary key, with no secondary indexes,
-- to minimize index-maintenance overhead on the frequent write-audit path.
-- History queries are for exceptional data-loss/mistake recovery, not routine
-- or frequent browsing; read latency is not a core optimization target.
local schema = [[
CREATE TABLE IF NOT EXISTS file_operation_history (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 user_id INTEGER NOT NULL, slug TEXT NOT NULL, thread_id TEXT NOT NULL,
 tool_name TEXT NOT NULL, tool_call_id TEXT, path TEXT,
 started_at REAL NOT NULL, finished_at REAL, status TEXT NOT NULL,
 arguments TEXT NOT NULL, result TEXT
);
]]

local function statement(db, sql, values, rows)
    local stmt = assert(db:prepare(sql), "file history prepare failed")
    local ok, result = pcall(function()
        stmt:bind_values(table.unpack(values,1,values.n or #values))
        if rows then
            local out = json.array()
            for row in stmt:nrows() do out[#out+1] = row end
            return out
        end
        assert(stmt:step() == sqlite.DONE, "file history write failed")
        return true
    end)
    stmt:finalize()
    if not ok then error(result,0) end
    return result
end

local function with_db(base, fn)
    local ch = history.open_slug(base)
    local ok, value = pcall(function()
        assert(ch.db:exec(schema) == sqlite.OK, "file history schema failed")
        return fn(ch.db)
    end)
    ch:close()
    if not ok then error(value,0) end
    return value
end

function M.begin(base, user_id, slug, name, args, opts)
    assert(type(user_id)=="number" and user_id>0 and type(slug)=="string" and slug~="",
        "file history requires user and site")
    local encoded = json.encode(args or json.object())
    local path = type(args.path)=="string" and args.path or nil
    return with_db(base,function(db)
        statement(db,[[INSERT INTO file_operation_history
            (user_id,slug,thread_id,tool_name,tool_call_id,path,started_at,status,arguments)
            VALUES (?,?,?,?,?,?,?,?,?)]],table.pack(user_id,slug,opts.thread_id or "main",name,
            opts.tool_call_id,path,fan.gettime(),"pending",encoded))
        return db:last_insert_rowid()
    end)
end

function M.finish(base, user_id, slug, id, result, failed)
    return with_db(base,function(db)
        local decoded, value = pcall(json.decode,result or "")
        if failed or (decoded and type(value)=="table" and (value.error or value.ok==false)) then
            statement(db,[[DELETE FROM file_operation_history WHERE id=? AND user_id=? AND slug=?]],
                table.pack(id,user_id,slug))
            return true
        end
        statement(db,[[UPDATE file_operation_history SET finished_at=?,status=?,result=?
            WHERE id=? AND user_id=? AND slug=?]],table.pack(fan.gettime(),"completed",result,id,user_id,slug))
        assert(db:changes()==1,"file history record was not updated")
        return true
    end)
end

local function integer(value, default, maximum, field)
    if value==nil then return default end
    local valid = type(value)=="number" and value==value and value%1==0 and value>=1
        and value<=maximum
    if not valid and field=="before_id" then
        error("invalid file_history before_id: omit before_id for the first page; for the next page, pass the positive next_before_id returned by the previous page", 0)
    end
    assert(valid, "invalid file_history " .. field)
    return value
end

function M.query(base, user_id, slug, args)
    assert(args.include_details==nil or type(args.include_details)=="boolean", "invalid file_history include_details")
    return with_db(base,function(db)
        local limit=integer(args.limit,20,100,"limit")
        local before=integer(args.before_id,9007199254740991,9007199254740991,"before_id")
        assert(args.path==nil or type(args.path)=="string","invalid file_history path")
        local projection = args.include_details and "*" or [[id,thread_id,tool_name,tool_call_id,path,started_at,finished_at,status,
            length(CAST(arguments AS BLOB)) AS arguments_bytes,length(CAST(result AS BLOB)) AS result_bytes]]
        local sql="SELECT " .. projection .. " FROM file_operation_history WHERE user_id=? AND slug=? AND id<?"
        local values=table.pack(user_id,slug,before)
        if args.path~=nil then
            sql=sql .. " AND path=?"
            values.n=values.n+1; values[values.n]=args.path
        end
        sql=sql .. " ORDER BY id DESC LIMIT ?"
        values.n=values.n+1; values[values.n]=limit+1
        local rows=statement(db,sql,values,true)
        local more=#rows>limit
        if more then table.remove(rows) end
        return {ok=true,entries=rows,has_more=more,
            next_before_id=more and rows[#rows].id or nil}
    end)
end

function M.clear(base)
    return with_db(base,function(db)
        statement(db,"DELETE FROM file_operation_history",table.pack())
        return db:changes()
    end)
end

function M.tool(ctx,args)
    local ok,result=pcall(M.query,ctx.base,ctx.opts.user_id,ctx.slug,args)
    if not ok then return ctx.err(tostring(result)) end
    return ctx.encode_and_maybe_spill(result,ctx.base,"file_history",nil,ctx.inline_limit)
end
return M
