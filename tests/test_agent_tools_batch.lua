local batch_mod = require "agent_tools_batch"

return function()
    local calls = {
        {id = "tc-string", ["function"] = {name = "bash"}},
        {id = "tc-number", ["function"] = {name = "mcp_call"}},
        {id = "tc-json", ["function"] = {name = "ssh"}},
    }
    local batch = batch_mod.new_tool_result_batch()
    batch_mod.store_tool_result(batch, "tc-string", "bash", "output", 1234)
    batch_mod.store_tool_result(batch, "tc-number", "mcp_call", 42, 7)
    batch_mod.store_tool_result(batch, "tc-json", "ssh", '{"result":{"content":[{"type":"text","text":"session_id=1\\n"}]}}', 1939)
    local messages = {}

    batch_mod.flush_tool_result_batch(calls, batch, {messages = messages})

    assert(#messages == 3, "flush should emit one message per tool result")
    assert(messages[1].content == "output", "string result should remain valid text")
    assert(messages[1].duration_ms == 1234, "string result should preserve duration_ms")
    assert(messages[2].content == "42", "non-string result should be stringified without a duration suffix")
    assert(messages[2].duration_ms == 7, "non-string result should preserve duration_ms")
    local ok_json, json_result = pcall(require("fan.json").decode, messages[3].content)
    assert(ok_json and json_result and json_result.duration_ms == 1939, "JSON result should embed duration_ms")

    local image_calls = {
        {id = "img-1", ["function"] = {name = "recognize_image"}},
        {id = "img-2", ["function"] = {name = "recognize_image"}},
        {id = "after-img", ["function"] = {name = "bash"}},
    }
    local image_batch = batch_mod.new_tool_result_batch()
    local image_payload_1 = '{"ok":true,"synthetic_user_message":{"role":"user","content":[{"type":"image","mime":"image/png","path":"one.png"}]}}'
    local image_payload_2 = '{"ok":true,"synthetic_user_message":{"role":"user","content":[{"type":"image","mime":"image/jpeg","path":"two.jpg"}]}}'
    batch_mod.store_tool_result(image_batch, "img-1", "recognize_image", image_payload_1)
    batch_mod.store_tool_result(image_batch, "img-2", "recognize_image", image_payload_2)
    batch_mod.store_tool_result(image_batch, "after-img", "bash", "after")
    local image_messages = {}

    batch_mod.flush_tool_result_batch(image_calls, image_batch, {messages = image_messages})

    assert(#image_messages == 4, "two image results and one later tool should emit three tools plus one user image message")
    assert(image_messages[1].role == "tool" and image_messages[1].tool_call_id == "img-1", "first image tool result should stay first")
    assert(image_messages[2].role == "tool" and image_messages[2].tool_call_id == "img-2", "second image tool result should stay adjacent")
    assert(image_messages[3].role == "tool" and image_messages[3].tool_call_id == "after-img", "later tool result should precede the image user message")
    assert(image_messages[4].role == "user" and #image_messages[4].content == 2, "image parts should be merged into one user message")
    assert(image_messages[4].content[1].path == "one.png" and image_messages[4].content[2].path == "two.jpg", "merged image parts should preserve order")

    -- Reordering same-path edit_file calls must keep Gemini's single leading thought_signature on slot 1.
    local edit_top = {
        id = "edit-top",
        thought_signature = "sig-parallel-1",
        ["function"] = {name = "edit_file", arguments = '{"path":"a.lua","from_line":10,"to_line":12,"old_content":"a","new_content":"b"}'},
    }
    local edit_bottom = {
        id = "edit-bottom",
        ["function"] = {name = "edit_file", arguments = '{"path":"a.lua","from_line":30,"to_line":32,"old_content":"c","new_content":"d"}'},
    }
    local ordered = batch_mod.order_tool_calls({edit_top, edit_bottom})
    assert(ordered[1].id == "edit-bottom" and ordered[2].id == "edit-top", "bottom edit should run first")
    assert(ordered[1].thought_signature == "sig-parallel-1", "leading slot must keep Gemini thought_signature after reorder")
    assert(ordered[2].thought_signature == nil, "moved call must not duplicate thought_signature")
    assert(edit_top.thought_signature == "sig-parallel-1" and edit_bottom.thought_signature == nil, "input tool_calls must not be mutated")

    -- When every call carries its own signature, preserve each call's own signature.
    local both_a = {
        id = "both-a",
        thought_signature = "sig-a",
        ["function"] = {name = "edit_file", arguments = '{"path":"b.lua","from_line":5,"to_line":6,"old_content":"x","new_content":"y"}'},
    }
    local both_b = {
        id = "both-b",
        thought_signature = "sig-b",
        ["function"] = {name = "edit_file", arguments = '{"path":"b.lua","from_line":20,"to_line":21,"old_content":"p","new_content":"q"}'},
    }
    local ordered_both = batch_mod.order_tool_calls({both_a, both_b})
    assert(ordered_both[1].id == "both-b" and ordered_both[1].thought_signature == "sig-b", "distinct signatures stay attached to their own calls")
    assert(ordered_both[2].id == "both-a" and ordered_both[2].thought_signature == "sig-a", "second distinct signature stays attached")
end
