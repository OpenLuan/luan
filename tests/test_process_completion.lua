-- Completion protocol regression; no live provider calls.
local json = require "fan.json"
local Runtime = require "agent_runtime"

return function()
    local path = (WORKDIR or "") .. "process_completion.lua"
    local C = assert(loadfile(path))()
    local checks = 0
    local function check(value, name)
        assert(value, name)
        checks = checks + 1
        print("PASS " .. name)
    end
    local function fixture(id, tid, background)
        local process = {id=id,owner={user_id=99127,slug="completion-test",thread_id=tid or "main",
            background=background ~= false,tool_call_id="launch_" .. id}}
        C.register(process)
        return process
    end
    local function has(tid) return C.has(99127,"completion-test",tid or "main") end
    local messages = json.array()
    local saved, events = json.array(), json.array()
    local executed = 0
    local function drain(tid, persist)
        return C.drain(99127,"completion-test",tid or "main",messages,
            persist or function(a,t) saved[#saved+1]=a; saved[#saved+1]=t end,
            function(event) events[#events+1]=event end,
            function(args)
                executed = executed + 1
                check(args.action == "get" and type(args.id) == "number" and args.wait_seconds == 0,
                    "completed jobs use immediate process get arguments")
                return '{"ok":true,"process":{"id":' .. args.id .. '},"stdout_path":"tmp/snapshot"}'
            end)
    end
    local first = fixture(1001)
    C.completed(first)
    check(not has(), "finish before launch history does not enqueue")
    C.arm(first.id)
    check(has() and drain(), "finish before arm delivered after flush")
    local call_id = messages[1].tool_calls[1].id
    check(#messages == 2 and messages[2].role == "tool" and messages[2].tool_call_id == call_id,
        "complete standard assistant/tool pair")
    check(messages[1].tool_calls[1]["function"].name == "process" and messages[1].content == nil,
        "no synthetic user text or extra role")
    check(#saved == 2 and #events == 2 and events[2].content == messages[2].content,
        "history and UI share actual result")
    local waited = fixture(1009,"waited")
    C.arm(waited.id)
    check(C.begin_get(waited.id) == true, "running process get claims completion")
    C.completed(waited)
    check(not C.has(99127,"completion-test","waited"), "completion skips claimed process get")
    C.end_get(waited.id, true)
    check(not C.has(99127,"completion-test","waited"), "completed process get satisfies notification")
    local late_wait = fixture(1012,"late_wait")
    C.arm(late_wait.id)
    check(C.begin_get(late_wait.id) == true, "second running process get claims completion")
    C.end_get(late_wait.id, false)
    C.completed(late_wait)
    check(C.has(99127,"completion-test","late_wait"), "unfinished process get releases notification")
    drain("late_wait")
    local queued_get = fixture(1013,"queued_get")
    C.arm(queued_get.id)
    C.completed(queued_get)
    check(C.has(99127,"completion-test","queued_get"), "completed process queues notification")
    check(C.begin_get(queued_get.id) == true, "completed process get claims queued notification")
    local queued_before = #messages
    check(not drain("queued_get") and #messages == queued_before,
        "drain defers queued completion while explicit get is active")
    C.end_get(queued_get.id, true)
    local queued_count = #messages
    check(not drain("queued_get") and #messages == queued_count,
        "completed process get suppresses queued duplicate")
    C.completed(first); C.arm(first.id)
    check(not has() and not drain() and executed == 2, "duplicate completion and arm ignored")
    local second = fixture(1002,"fork")
    C.arm(second.id); C.completed(second)
    check(not has() and has("fork"), "original thread isolation")
    drain("fork")
    check(messages[3].tool_calls[1].id ~= call_id, "unique call ids")
    -- Isolate concurrent-reader coverage from the standard pair counters above.
    local reader_messages = json.array()
    local reader_deliveries = 0
    local function drain_readers()
        return C.drain(99127,"completion-test","readers",reader_messages,nil,nil,function()
            reader_deliveries = reader_deliveries + 1
            return '{"log_complete":true}'
        end)
    end
    local readers = fixture(1040,"readers")
    C.arm(readers.id); C.completed(readers)
    check(C.begin_get(readers.id) and C.begin_get(readers.id), "multiple readers claim queued completion")
    check(not drain_readers() and #reader_messages == 0, "claimed queued completion is deferred")
    C.end_get(readers.id,false)
    check(not has("readers") and not drain_readers(), "first failed reader cannot bypass remaining claim")
    C.end_get(readers.id,false)
    check(has("readers") and drain_readers(), "last failed reader requeues deferred completion")
    check(reader_deliveries == 1 and #reader_messages == 2 and not drain_readers(),
        "released completion delivers exactly one pair")
    local satisfied_readers = fixture(1041,"readers")
    C.arm(satisfied_readers.id); C.completed(satisfied_readers)
    check(C.begin_get(satisfied_readers.id) and C.begin_get(satisfied_readers.id),
        "multiple readers claim second completion")
    check(not drain_readers(), "second claimed completion is deferred")
    C.end_get(satisfied_readers.id,true); C.end_get(satisfied_readers.id,false)
    check(not has("readers") and not drain_readers() and reader_deliveries == 1,
        "successful reader satisfies notification despite later failed reader")
    local foreground = fixture(1003,nil,false)
    C.arm(foreground.id); C.completed(foreground)
    check(not has(), "foreground never notifies")
    local no_origin = {id=1004,owner={user_id=99127,slug="completion-test",background=true}}
    C.register(no_origin); C.arm(no_origin.id); C.completed(no_origin)
    check(not has(), "non-agent background launch never notifies")
    local contradictory = fixture(1009,"contradictory")
    contradictory.foreground = true
    C.forget(contradictory.id); C.register(contradictory)
    C.arm(contradictory.id); C.completed(contradictory)
    check(not has("contradictory"), "foreground flag overrides background owner")
    local immutable = fixture(1012,"immutable")
    immutable.owner.slug = "mutated"
    C.arm(immutable.id); C.completed(immutable)
    check(has("immutable") and not C.has(99127,"mutated","immutable"), "registration snapshots original owner")
    C.clear(99127,"completion-test","immutable")
    for index, arguments in ipairs({'{}', '{"background":false}', '{"background":"true"}', 'invalid'}) do
        local p = fixture(1020+index,"guard" .. index)
        C.completed(p)
        C.arm_batch(99127,"completion-test","guard" .. index,{{id=p.owner.tool_call_id,
            ["function"]={name="bash",arguments=arguments}}},json.object())
        check(not has("guard" .. index), "non-background launch arguments never activate " .. index)
        C.clear(99127,"completion-test","guard" .. index)
    end
    local wrong_tool = fixture(1030,"wrong-tool")
    C.completed(wrong_tool)
    C.arm_batch(99127,"completion-test","wrong-tool",{{id=wrong_tool.owner.tool_call_id,
        ["function"]={name="exec_lua",arguments='{"background":true}'}}},json.object())
    check(not has("wrong-tool"), "non-Bash tool cannot activate notification")
    C.clear(99127,"completion-test","wrong-tool")
    local cancelled = fixture(1005)
    C.clear(99127,"completion-test","main")
    C.arm(cancelled.id); C.completed(cancelled)
    check(not has(), "clear cancels late completions")
    local fresh = fixture(1006)
    C.arm(fresh.id); C.completed(fresh)
    check(has(), "new jobs after clear still notify")
    local count = #messages
    local ok = pcall(drain,"main",function() error("database unavailable") end)
    check(not ok and has() and #messages == count, "persistence failure retains queue without partial in-memory pair")
    drain()
    local expired = fixture(1007)
    C.forget(expired.id); C.arm(expired.id); C.completed(expired)
    check(not has(), "expired job state removed")
    local bad_wake = fixture(1008)
    C.set_wake(function() error("wake failed") end)
    C.arm(bad_wake.id); C.completed(bad_wake)
    check(has(), "wake failure cannot lose completion")
    C.set_wake(nil); drain()
    local repaired = require("agent_compact").filter_and_repair_history_messages(messages)
    check(#repaired == #messages and repaired[2].tool_call_id == call_id,
        "history repair preserves process tool pairs")

    local configured = fixture(1010,"configured")
    local launch_config = {ai_provider_type="openai",ai_provider_name="chosen-provider",
        ai_model="chosen-model",ai_base_url="https://provider.example/v1",ai_api_key="test-only-key"}
    C.arm_batch(99127,"completion-test","configured",{{id=configured.owner.tool_call_id,
        ["function"]={name="bash",arguments='{"background":true}'}}},launch_config)
    launch_config.ai_model = "changed-after-launch"
    C.completed(configured)
    local resume = assert(C.resume_config(99127,"completion-test","configured"))
    check(resume.ai_model=="chosen-model" and resume.ai_base_url=="https://provider.example/v1",
        "resume preserves resolved launch provider and model override")
    resume.ai_model="changed-by-resume"
    check(C.resume_config(99127,"completion-test","configured").ai_model=="chosen-model",
        "resume config is an independent top-level copy")
    check(C.resume_config(99127,"completion-test","main")==nil,"resume config isolated by thread")
    check(configured.owner.ai_api_key==nil and not json.encode(configured):find("test-only-key",1,true),
        "provider credentials remain private, outside process metadata")
    C.clear(99127,"completion-test","configured")
    check(C.resume_config(99127,"completion-test","configured")==nil,"clear drops resumable config")
    local group = fixture(1011,"group")
    local group_config={ai_provider_type="provider_group",ai_provider_name="chosen-group",_group_name="chosen-group",
        _group_members=json.array({"first","second"}),_all_providers=json.array({{name="first",type="openai"}}),
        _user_id=99127,_read_config_for_user=function() return {ai_providers=json.array()} end}
    C.arm_batch(99127,"completion-test","group",{{id=group.owner.tool_call_id,
        ["function"]={name="bash",arguments='{"background":true}'}}},group_config)
    C.completed(group)
    local group_resume=assert(C.resume_config(99127,"completion-test","group"))
    check(group_resume.ai_provider_type=="provider_group" and group_resume._group_name=="chosen-group"
        and #group_resume._group_members==2 and type(group_resume._read_config_for_user)=="function",
        "provider group routing and refresh callback preserved")
    C.clear(99127,"completion-test","group")

    -- Exercise runtime batch persistence before completion activation.
    local actual = require "process_completion"
    local previous_wake = actual.set_wake(nil)
    local uid = math.floor(require("fan").gettime()*1000000)
    local ids = json.array()
    local function runtime_case(mode)
        local id = uid + #ids + 1
        ids[#ids+1] = id
        local process = {id=id,owner={user_id=uid,slug="completion-runtime",thread_id="main",
            background=true,tool_call_id="launch_" .. id}}
        actual.register(process)
        local calls, compacts = 0, 0
        local row_id = 0
        local function append() row_id=row_id+1; return row_id end
        local opts = {
            user_id=uid,slug="completion-runtime",thread_id="main",
            messages={{role="system",content="test"},{role="user",content="start"}},
            config={agent_max_iterations=3,ai_model="runtime-selected-model",ai_base_url="https://runtime.example/v1"},send_event=function() end,is_stopped=function() return false end,
            ch={append=function() return append() end},
            persist_message=function(msg) msg.id=append() end,
            get_tools=function() return {{type="function",["function"]={name="bash",
                parameters={type="object",properties=json.object()}}}} end,
            call_ai=function()
                calls=calls+1
                if calls == 1 then return {role="assistant",tool_calls={{id=process.owner.tool_call_id,
                    type="function",["function"]={name="bash",arguments='{"background":true}'}}}},nil,"tool_calls" end
                return {role="assistant",content="done"},nil,"stop"
            end,
            execute_tool=function()
                actual.completed(process)
                check(not actual.has(uid,"completion-runtime","main"), "runtime completion waits for launch batch")
                return '{"ok":true,"background":true}'
            end,
            on_before_iteration=function(_,state)
                if mode=="normal" then
                    local config=assert(actual.resume_config(uid,"completion-runtime","main"))
                    check(config.ai_model=="runtime-selected-model" and config.ai_base_url=="https://runtime.example/v1",
                        "runtime flush passes resolved config before waking")
                end
                return actual.drain(uid,"completion-runtime","main",state.messages,nil,nil,
                    function() return '{"ok":true,"log_complete":true}' end)
            end,
            should_compact=function() return true end,
            run_compact=function(msgs) compacts=compacts+1; return msgs end,
        }
        if mode == "failed" then opts.flush_tool_batch=function() error("flush failed") end end
        if mode == "withheld" then opts.should_flush_server_tool_batch=function() return false end end
        if mode == "ephemeral" then opts.skip_persist_tool_assistant=true end
        local result = Runtime.run_turn(opts)
        if mode == "normal" then
            check(result.messages[3].tool_calls[1].id == process.owner.tool_call_id
                and result.messages[4].tool_call_id == process.owner.tool_call_id
                and result.messages[5].tool_calls[1]["function"].name == "process"
                and result.messages[6].tool_call_id == result.messages[5].tool_calls[1].id,
                "launch tool pair precedes completion tool pair")
            check(compacts == 0, "fresh completion skips same-iteration compact")
        else
            check(#result.messages < 7 and not actual.has(uid,"completion-runtime","main"),
                mode .. " batch does not activate notification")
        end
        actual.clear(uid,"completion-runtime","main"); actual.forget(id)
    end
    local success, err = pcall(function()
        runtime_case("normal"); runtime_case("failed"); runtime_case("withheld"); runtime_case("ephemeral")
        local id=uid+10
        ids[#ids+1]=id
        local process={id=id,owner={user_id=uid,slug="completion-runtime",thread_id="main",
            background=true,tool_call_id="final_launch"}}
        actual.register(process); actual.arm(id)
        local ai_calls,compacts=0,0
        local final=Runtime.run_turn({user_id=uid,slug="completion-runtime",thread_id="main",
            messages={{role="system",content="test"},{role="user",content="test"}},config={agent_max_iterations=3},
            send_event=function() end,is_stopped=function() return false end,
            execute_tool=function() return "{}" end,
            call_ai=function()
                ai_calls=ai_calls+1
                if ai_calls==1 then actual.completed(process) end
                return {role="assistant",content="done"},nil,"stop"
            end,
            on_final_text=function(state)
                return actual.drain(uid,"completion-runtime","main",state.messages,nil,nil,
                    function() return '{"log_complete":true}' end)
            end,
            should_compact=function() return true end,
            run_compact=function(msgs) compacts=compacts+1; return msgs end,
        })
        check(final.iterations==2 and compacts==0,"final completion skips compact before next model call")
    end)
    actual.clear(uid,"completion-runtime","main")
    for _, id in ipairs(ids) do actual.forget(id) end
    actual.set_wake(previous_wake)
    assert(success,err)
    print(string.format("PASS process_completion: %d checks",checks))
    return true
end
