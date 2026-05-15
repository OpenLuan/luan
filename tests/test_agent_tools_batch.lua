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
end
