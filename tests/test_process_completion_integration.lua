-- QA integration: actual process snapshots, history pairs, idle wake and Stop.
local json = require "fan.json"
local fan = require "fan"
local http = require "fan.http"
local background = require "background_process"
local completion = require "process_completion"
local sessions = require "chat_session"
local turns = require "agent_slug_turn"

return function()
    local base = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local checks = 0
    local function check(value, name) assert(value,name); checks=checks+1; print("PASS " .. name) end
    local function api(method,path,token,body)
        local headers = {["Content-Type"]="application/json; charset=utf-8"}
        if token then headers.Authorization="Bearer " .. token end
        local response = http[method]({url=base .. path,headers=headers,
            body=body and json.encode(body) or nil,timeout=10})
        assert(response and not response.error,"HTTP failed")
        local ok,data=pcall(json.decode,response.body or "")
        return response.responseCode,ok and data or nil
    end
    local code,login=api("post","/_api/auth/login",nil,
        {username=os.getenv("TEST_ADMIN_USER") or "test",password=os.getenv("TEST_ADMIN_PASSWORD") or "test"})
    check(code==200 and login.user and login.token,"root test login")
    local uid,token=login.user.id,login.token
    local slug="completion_" .. tostring(math.floor(fan.gettime()*1000000))
    local created=api("post","/_api/sites",token,{name="Completion test",slug=slug})
    check(created==201 or created==200,"create isolated test site")
    local ch=sessions.get_slug_chat_db(uid,slug)
    assert(ch:ensure_thread("main"))
    local old_call_ai=turns._call_ai_api_streaming
    local launch_config={agent_max_iterations=3,ai_retries=0}
    assert(require("providers").apply_to_config({name="completion-chosen",type="openai",
        base_url="https://completion.invalid/v1",api_key="completion-test-only",model="provider-default"},
        launch_config,"completion-model-override",{modality="text"}))
    local old_wake=completion.set_wake(nil)
    local jobs=json.array()
    local resumes,validated=0,0
    local function start(command,timeout,tid)
        local call="launch_" .. slug .. "_" .. tostring(#jobs+1)
        local job=assert(background.start({command={"/bin/sh","-c",command},timeout_ms=timeout or 0,
            owner={user_id=uid,slug=slug,thread_id=tid or "main",background=true,tool_call_id=call}}))
        jobs[#jobs+1]=job
        ch:append({role="assistant",tool_calls=json.array({{id=call,type="function",
            ["function"]={name="bash",arguments='{"background":true}'}}})},tid or "main")
        ch:append({role="tool",tool_call_id=call,content='{"ok":true,"background":true}'},tid or "main")
        completion.arm_batch(uid,slug,tid or "main",{{id=call,
            ["function"]={name="bash",arguments='{"background":true}'}}},launch_config)
        return job
    end
    local function wait_for(fn)
        local deadline=fan.gettime()+3
        while not fn() and fan.gettime()<deadline do fan.sleep(0.02) end
        assert(fn(),"condition timed out")
    end
    local function drain(tid)
        local messages=json.array()
        check(sessions.drain_slug_pending_into(uid,slug,messages,ch,function() end,tid or "main"),
            "real process completion drained")
        check(#messages==2 and messages[2].tool_call_id==messages[1].tool_calls[1].id,
            "real completion is full tool pair")
        local result=json.decode(messages[2].content)
        check(result.id and result.stdout_path and result.log_complete and result.stdout==nil,
            "actual process get shape and raw snapshot paths")
        local history=ch:load_for_ai(tid or "main")
        check(history[#history].tool_call_id==messages[2].tool_call_id
            and history[#history-1].tool_calls[1].id==messages[2].tool_call_id,
            "both completion rows persisted on original thread")
        return result
    end
    local ok,err=xpcall(function()
        local foreground = assert(background.start({command={"/bin/sh","-c","printf foreground-output"},
            foreground=true, owner={user_id=uid,slug=slug,thread_id="main",background=false,tool_call_id="foreground-call"}}))
        jobs[#jobs+1]=foreground
        assert(background.wait(foreground))
        completion.arm_batch(uid,slug,"main",{{id="foreground-call",
            ["function"]={name="bash",arguments='{"command":"printf foreground-output"}'}}},launch_config)
        check(not completion.has(uid,slug,"main"), "actual foreground process never enqueues completion")
        local before_foreground = ch:count("main")
        local foreground_messages = json.array()
        check(not sessions.drain_slug_pending_into(uid,slug,foreground_messages,ch,function() end,"main")
            and #foreground_messages == 0 and ch:count("main") == before_foreground,
            "foreground completion inserts no View process history")
        local quick=start("printf completion-output")
        background.wait(quick)
        wait_for(function() return completion.has(uid,slug,"main") end)
        local result=drain()
        check(result.id==quick.id and result.status=="completed" and result.stderr_note=="no stderr",
            "natural completion snapshot")
        local timeout=start("sleep 2",80)
        background.wait(timeout)
        wait_for(function() return completion.has(uid,slug,"main") end)
        local timed = drain()
        check(timed.status=="timed_out" and timed.termination_source=="timeout"
            and not timed.terminated_by_user_id,"timeout completion has no user kill attribution")
        local killed=start("sleep 2")
        local kill_code,kill_data=api("post","/_api/process-manager/kill",token,
            {background=true,slug=slug,id=killed.id,reason="spoofed-timeout"})
        check(kill_code==200 and kill_data.process.termination_source=="user_ui"
            and kill_data.process.terminated_by_user_id==uid,"UI kill records server-assigned user provenance")
        wait_for(function() return completion.has(uid,slug,"main") end)
        local killed_result=drain()
        check(killed_result.status=="killed" and killed_result.termination_source=="user_ui"
            and killed_result.terminated_by_user_id==uid and killed_result.close_reason=="background_kill",
            "automatic View process preserves UI kill source without trusting client reason")
        local agent_killed=start("sleep 2")
        local agent_result=require("agent_tools_bash").process({opts={user_id=uid},slug=slug,base="/tmp",
            user_role_is_root=function() return true end,err=function(message) error(message) end,
            encode_and_maybe_spill=function(value) return value end}, {action="kill",id=agent_killed.id})
        check(agent_result.termination_source=="agent_tool" and agent_result.terminated_by_user_id==uid,
            "Agent process kill is distinct from UI kill")
        wait_for(function() return completion.has(uid,slug,"main") end)
        check(drain().termination_source=="agent_tool","automatic View process preserves Agent kill source")

        local retry=start("printf retry")
        background.wait(retry)
        wait_for(function() return completion.has(uid,slug,"main") end)
        local before=ch:count("main")
        assert(ch.db:exec("CREATE TEMP TRIGGER completion_fail BEFORE INSERT ON chat_message "
            .. "WHEN NEW.role='tool' AND NEW.tool_call_id LIKE 'process_%' "
            .. "BEGIN SELECT RAISE(ABORT, 'completion test insert failure'); END") == 0)
        local retry_messages=json.array()
        local failed=pcall(sessions.drain_slug_pending_into,uid,slug,retry_messages,ch,function() end,"main")
        ch.db:exec("DROP TRIGGER completion_fail")
        check(not failed and #retry_messages==0 and ch:count("main")==before,
            "failed tool-row insert rolls back assistant row")
        check(completion.has(uid,slug,"main"),"failed database batch stays queued")
        check(drain().id==retry.id,"database failure retries one complete pair")

        -- Keep real core_turn/runtime; intercept only before network transport and
        -- use the actual provider request builder, including strict tool conversion.
        turns._call_ai_api_streaming=function(config,messages,tools,...)
            if config._context~=slug .. "/dispatch_main" then return old_call_ai(config,messages,tools,...) end
            resumes=resumes+1
            check(config.ai_provider_type==launch_config.ai_provider_type and config.ai_model=="completion-model-override",
                "idle wake retains selected provider type and model override")
            check(config.ai_base_url=="https://completion.invalid/v1" and config.ai_api_key=="completion-test-only",
                "idle wake receives resolved endpoint and credentials")
            local url,headers,body,build_err=require("providers").get(config.ai_provider_type).build_request(
                config,messages,tools,true)
            assert(not build_err,build_err)
            check(type(url)=="string" and url:find("https://completion.invalid/v1",1,true)
                and headers and body.model=="completion-model-override",
                "real provider request builder succeeds on completion resume")
            local pairs=0
            for i,msg in ipairs(messages) do
                local tc=msg.tool_calls and msg.tool_calls[1]
                if tc and tc["function"].name=="process" then
                    check(messages[i+1] and messages[i+1].tool_call_id==tc.id,
                        "real model boundary receives paired completion tools")
                    pairs=pairs+1
                end
            end
            check(pairs>0,"completion tools reach real core turn before model request")
            validated=validated+1
            return {role="assistant",content="mock completion",model=config.ai_model},nil,"stop",
                {prompt_tokens=0,completion_tokens=0,total_tokens=0}
        end
        completion.set_wake(old_wake)
        local busy={id="busy_" .. slug,thread_id="main",event_buffer={}}
        sessions.set_chat_session(uid,slug,busy,"main")
        local one=start("printf one")
        local two=start("printf two")
        background.wait(one); background.wait(two)
        wait_for(function() return completion.has(uid,slug,"main") end)
        fan.sleep(0.1)
        check(resumes==0,"busy thread not resumed during current request")
        sessions.clear_chat_session(uid,slug,"main")
        wait_for(function() return validated==1 and not completion.has(uid,slug,"main")
            and not sessions.get_chat_session(uid,slug,"main") end)
        fan.sleep(0.1)
        check(resumes==1,"multiple completions coalesce into one idle turn")
        local history=ch:load_for_ai("main")
        local user_rows=0
        for _,msg in ipairs(history) do if msg.role=="user" then user_rows=user_rows+1 end end
        check(user_rows==0,"idle wake adds no user prompt")

        for index,provider_type in ipairs({"openai-responses","anthropic"}) do
            launch_config={agent_max_iterations=3,ai_retries=0}
            assert(require("providers").apply_to_config({name="completion-chosen",type=provider_type,
                base_url="https://completion.invalid/v1",api_key="completion-test-only",model="provider-default"},
                launch_config,"completion-model-override",{modality="text"}))
            local next_job=start("printf next-provider")
            background.wait(next_job)
            wait_for(function() return validated==index+1 and not sessions.get_chat_session(uid,slug,"main") end)
            check(resumes==index+1,"idle resume succeeds with " .. provider_type .. " request builder")
        end

        local stopped={id="stop_" .. slug,thread_id="main",event_buffer={}}
        sessions.set_chat_session(uid,slug,stopped,"main")
        local late=start("sleep 0.15; printf late")
        local stop_code=api("post","/_api/sites/" .. slug .. "/chat/stop",token,
            {session_id=stopped.id,thread_id="main"})
        check(stop_code==200,"stop original thread")
        background.wait(late); fan.sleep(0.15)
        check(resumes==3 and validated==3 and not completion.has(uid,slug,"main"),"Stop cancels late auto resume without killing task")
    end,debug.traceback)
    completion.clear(uid,slug)
    turns._call_ai_api_streaming=old_call_ai
    completion.set_wake(old_wake)
    sessions.clear_chat_session(uid,slug,"main")
    for _,job in ipairs(jobs) do
        pcall(background.kill,uid,slug,job.id)
        completion.forget(job.id)
    end
    api("delete","/_api/sites/" .. slug,token)
    assert(ok,err)
    print(string.format("PASS process_completion_integration: %d checks",checks))
    return true
end
