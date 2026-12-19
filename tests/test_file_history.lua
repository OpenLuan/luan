-- Isolated QA regression for durable write-tool auditing.
local json=require "fan.json"
local fan=require "fan"
local http=require "fan.http"
local tools=require "agent_tools"
local audit=require "file_operation_history"
local chat=require "chat_history"
return function()
    local checks=0
    local function check(v,name) assert(v,name); checks=checks+1; print("PASS " .. name) end
    local base_url=os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local token
    local function api(method,path,body)
        local headers={["Content-Type"]="application/json; charset=utf-8"}
        if token then headers.Authorization="Bearer " .. token end
        local r=http[method]({url=base_url .. path,headers=headers,body=body and json.encode(body),timeout=10})
        assert(r and not r.error,"HTTP failed")
        return r.responseCode,json.decode(r.body)
    end
    local code,login=api("post","/_api/auth/login",{username=os.getenv("TEST_ADMIN_USER") or "test",
        password=os.getenv("TEST_ADMIN_PASSWORD") or "test"})
    check(code==200 and login.user,"test login")
    token=login.token
    local uid=login.user.id
    local slug="filehist_" .. tostring(math.floor(fan.gettime()*1000000))
    code=api("post","/_api/sites",{name="File history test",slug=slug})
    check(code==200 or code==201,"isolated site created")
    local base=tools.workspace_base(uid,slug)
    local opts={user_id=uid,thread_id="main",tool_call_id="write-test"}
    local function call(name,args) return tools.execute_tool(slug,name,args,opts) end
    local original_begin,original_finish=audit.begin,audit.finish
    local success,failure=pcall(function()
        check(not audit.tools.read_file and not audit.tools.grep and not audit.tools.list_files,
            "only writes are eligible")
        check(#json.decode(call("file_history",json.object())).entries==0,"empty typed history")
        call("create_dir",{path="notes"})
        local content="Important UTF-8 内容\n"
        local result=call("create_file",{path="notes/item.md",content=content})
        check(json.decode(result).ok,"real create succeeds")
        local listed=json.decode(call("file_history",{limit=1}))
        check(#listed.entries==1 and listed.has_more and listed.next_before_id,"cursor pagination")
        local id=listed.entries[1].id
        check(listed.entries[1].arguments==nil and listed.entries[1].result==nil,"summary omits full payloads")
        local detail=json.decode(call("file_history",{include_details=true,path="notes/item.md",limit=1})).entries[1]
        check(json.decode(detail.arguments).content==content and detail.result==result,
            "exact content and returned value retained")
        check(detail.tool_call_id=="write-test" and detail.thread_id=="main","caller metadata retained")
        check(detail.status=="completed" and detail.finished_at>=detail.started_at,"completed status")
        local count=#audit.query(base,uid,slug,json.object()).entries
        call("read_file",{path="notes/item.md"}); call("list_files",{path="notes"})
        check(#audit.query(base,uid,slug,json.object()).entries==count,"reads never add records")
        local edited=call("edit_file",{path="notes/item.md",from_line=1,to_line=1,
            old_content="Important UTF-8 内容",new_content="Replacement"})
        check(json.decode(edited).ok,"real edit succeeds")
        local edit_detail=audit.query(base,uid,slug,{limit=1,include_details=true}).entries[1]
        check(json.decode(edit_detail.arguments).old_content=="Important UTF-8 内容",
            "old anchor survives replacement")
        local deleted=call("delete_file",{path="notes/item.md"})
        check(json.decode(deleted).recycle_path,"delete retains recovery path")
        local count_before_failure=#audit.query(base,uid,slug,json.object()).entries
        local invalid=call("delete_file",{path="."})
        check(json.decode(invalid).error and #audit.query(base,uid,slug,json.object()).entries==count_before_failure,
            "failed write not retained")
        check(#audit.query(base,uid+1,slug,json.object()).entries==0,"user isolation")
        check(#audit.query(base,uid,slug .. "other",json.object()).entries==0,"site isolation")
        check(#audit.query(base,uid+1,slug,{path="notes/item.md",include_details=true}).entries==0,
            "foreign detailed records unavailable")
        local complete_file=audit.query(base,uid,slug,{path="notes/item.md",include_details=true}).entries
        check(#complete_file==3 and complete_file[1].arguments and complete_file[1].result
            and complete_file[2].arguments and complete_file[3].arguments,
            "detailed list includes complete data for all file operations")
        check(#json.decode(call("file_history",{path="notes/item.md"})).entries==3,
            "optional path alone returns all writes for that file")
        check(#audit.query(base,uid,slug,{path="notes/item"}).entries==0,"path filter is exact, not prefix")
        local older=audit.query(base,uid,slug,{before_id=id})
        check(#older.entries==1 and older.entries[1].tool_name=="create_dir","exclusive cursor")
        call("create_file",{path="cross-thread.md",content="main content"})
        opts.thread_id="fork-history"
        call("create_file",{path="cross-thread.md",content="fork content"})
        local cross_thread=json.decode(call("file_history",{path="cross-thread.md"})).entries
        check(#cross_thread==2 and cross_thread[1].thread_id=="fork-history"
            and cross_thread[2].thread_id=="main","file history includes all source threads")
        opts.thread_id="main"
        check(#json.decode(call("file_history",{path="cross-thread.md"})).entries==2,
            "query caller thread never limits file history")
        for _,args in ipairs({{limit=0},{limit=101},{include_details="true"},{path=123}}) do
            check(not pcall(audit.query,base,uid,slug,args),"invalid query rejected")
        end
        local cursor_ok, cursor_err = pcall(audit.query,base,uid,slug,{before_id=-1})
        check(not cursor_ok and tostring(cursor_err):find("omit before_id for the first page",1,true)
            and tostring(cursor_err):find("positive next_before_id",1,true),
            "invalid cursor gives pagination guidance")
        local ch=chat.open_slug(base); ch:clear(); ch:close()
        check(audit.query(base,uid,slug,{include_details=true,before_id=id+1,limit=1}).entries[1].result==result,
            "history survives message clear and connection reopen")
        local pending=audit.begin(base,uid,slug,"create_file",{path="pending",content="saved"},opts)
        check(audit.query(base,uid,slug,{path="pending",include_details=true}).entries[1].status=="pending",
            "pending arguments survive interruption")
        local large=string.rep("内容",12000)
        local large_result=call("create_file",{path="large.md",content=large})
        local large_id=audit.query(base,uid,slug,{path="large.md"}).entries[1].id
        local large_entry=audit.query(base,uid,slug,{path="large.md",include_details=true}).entries[1]
        check(json.decode(large_entry.arguments).content==large and large_entry.result==large_result,
            "real large write arguments and result stored without spill")
        check(not pcall(audit.finish,base,uid+1,slug,large_id,"foreign",false),
            "foreign result update rejected")
        local index_ch=chat.open_slug(base)
        local index_count=0
        for _ in index_ch.db:nrows("PRAGMA index_list(file_operation_history)") do index_count=index_count+1 end
        index_ch:close()
        check(index_count==0,"history table has no secondary indexes")
        audit.begin=function() error("storage unavailable") end
        check(json.decode(call("create_file",{path="blocked.md",content="must not write"})).error,
            "audit failure blocks operation")
        check(call("read_file",{path="blocked.md"}):find("file not found",1,true),"blocked file absent")
        audit.begin=original_begin
        check(not pcall(call,"create_file",{path="throws.md",content=json.object()}),"handler exception preserved")
        check(#audit.query(base,uid,slug,{path="throws.md"}).entries==0,"exception operation not retained")
        audit.finish=function() error("result storage unavailable") end
        check(json.decode(call("create_file",{path="finished.md",content="written"})).error,
            "post-write storage failure explicit")
        audit.finish=original_finish
        check(audit.query(base,uid,slug,{limit=1}).entries[1].status=="pending","failed finish leaves pending args")
        check(call("read_file",{path="finished.md"}):find("written",1,true),"write occurred before finish failure")
        local preserved_chat=chat.open_slug(base)
        preserved_chat:append({role="user",content="preserve chat"},"main")
        preserved_chat:close()
        local clear_code,clear_result=api("post","/_api/sites/" .. slug .. "/file-history/clear",json.object())
        check(clear_code==200 and clear_result.ok and clear_result.cleared>0,"clear history API succeeds")
        check(#audit.query(base,uid,slug,json.object()).entries==0,"clear removes all history records")
        check(call("read_file",{path="finished.md"}):find("written",1,true),"clear preserves files")
        check(call("read_file",{path=json.decode(deleted).recycle_path}):find("Replacement",1,true),
            "clear preserves recycle bin")
        local after_clear_chat=chat.open_slug(base)
        check(#after_clear_chat:load_messages("main")==1,"clear preserves chat messages")
        after_clear_chat:close()
        call("create_file",{path="after-clear.md",content="new record"})
        check(#audit.query(base,uid,slug,json.object()).entries==1,"new writes recorded after clear")
        local size_ch=chat.open_slug(base)
        local function page_count()
            for row in size_ch.db:nrows("PRAGMA page_count") do return row.page_count end
        end
        local before_pages=page_count()
        local compact_code,compact_result=api("post","/_api/sites/" .. slug .. "/database/compact",json.object())
        check(compact_code==200 and compact_result.ok,"database compaction API succeeds")
        check(page_count()<before_pages,"compaction reclaims unused database pages")
        check(#size_ch:load_messages("main")==1,"compaction preserves chat")
        size_ch:close()
        check(#audit.query(base,uid,slug,{include_details=true}).entries==1,"compaction preserves history")
        check(call("read_file",{path="after-clear.md"}):find("new record",1,true),"compaction preserves files")
        local missing_code=api("post","/_api/sites/" .. slug .. "_missing/database/compact",json.object())
        check(missing_code==404,"compaction rejects unowned or missing site")
    end)
    audit.begin,audit.finish=original_begin,original_finish
    api("delete","/_api/sites/" .. slug)
    assert(success,failure)
    print("PASS file_history: " .. checks .. " checks")
    return true
end
