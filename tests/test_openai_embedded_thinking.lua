local json = require "json"
local openai = require "providers.openai"

return function()
    local _, request_headers = openai.build_request({
        ai_base_url = "https://openai.invalid/v1",
        ai_api_key = "test",
        ai_model = "test-model",
    }, {}, nil, true)
    assert(request_headers and request_headers["Accept"] == "text/event-stream",
        "streaming requests should negotiate SSE")

    local state = openai.new_state()
    local embedded = json.encode({{type = "thinking", thinking = {{type = "text", text = "The old process"}}, closed = true}})
    local chunk = json.encode({choices = {{delta = {content = embedded}, finish_reason = nil}}})
    local events = openai.process_chunk("data: " .. chunk .. "\n", state)
    assert(events[1] and events[1].type == "thinking", "embedded thinking should emit thinking event")
    assert(events[1].text == "The old process", "embedded thinking text should be preserved")
    local msg = openai.build_response(state)
    assert(msg.reasoning == "The old process", "embedded thinking should be stored as reasoning")
    assert(msg.content == nil, "embedded thinking should not become assistant content")

    local direct_chunk = json.encode({choices = {{delta = {
        content = {thinking_content = "direct reasoning", content = "answer"}
    }, finish_reason = nil}}})
    local direct_events = openai.process_chunk("data: " .. direct_chunk .. "\n", openai.new_state())
    assert(direct_events[1] and direct_events[1].type == "thinking", "direct thinking_content should emit thinking event")
    assert(direct_events[1].text == "direct reasoning", "direct thinking text should be preserved")
    assert(direct_events[2] and direct_events[2].type == "content" and direct_events[2].text == "answer",
        "direct content should remain content")

    local string_event = json.encode({choices = {{delta = {
        content = {{type = "thinking", thinking = "string reasoning"}}
    }, finish_reason = nil}}})
    local string_events = openai.process_chunk("data: " .. string_event .. "\n", openai.new_state())
    assert(string_events[1] and string_events[1].type == "thinking" and string_events[1].text == "string reasoning",
        "string thinking event should emit thinking content")

    local message_chunk = json.encode({choices = {{message = {
        reasoning_content = "message reasoning"
    }, finish_reason = nil}}})
    local message_events = openai.process_chunk("data: " .. message_chunk .. "\n", openai.new_state())
    assert(message_events[1] and message_events[1].type == "thinking" and message_events[1].text == "message reasoning",
        "message reasoning_content should emit thinking content")

    local tagged_chunk = json.encode({choices = {{delta = {
        content = "<think>stream reasoning</think>answer"
    }, finish_reason = nil}}})
    local tagged_events = openai.process_chunk("data:" .. tagged_chunk .. "\n", openai.new_state())
    assert(tagged_events[1] and tagged_events[1].type == "thinking" and tagged_events[1].text == "stream reasoning",
        "tagged stream reasoning should emit thinking content")
    assert(tagged_events[2] and tagged_events[2].type == "content" and tagged_events[2].text == "answer",
        "tagged stream answer should remain content")

    local split_state = openai.new_state()
    local split_first = json.encode({choices = {{delta = {content = "<think>part1"}, finish_reason = nil}}})
    local split_second = json.encode({choices = {{delta = {content = "part2</think>answer"}, finish_reason = nil}}})
    local split_events_1 = openai.process_chunk("data: " .. split_first .. "\n", split_state)
    local split_events_2 = openai.process_chunk("data: " .. split_second .. "\n", split_state)
    assert(split_events_1[1] and split_events_1[1].type == "thinking", "split thinking should stream first part")
    assert(split_events_2[1] and split_events_2[1].type == "thinking" and split_events_2[1].text == "part2",
        "split thinking should stream closing part")
    assert(split_events_2[2] and split_events_2[2].type == "content" and split_events_2[2].text == "answer",
        "split thinking should preserve answer")

    local ordinary = json.encode({{type = "text", text = "plain"}})
    local ordinary_chunk = json.encode({choices = {{delta = {content = ordinary}, finish_reason = nil}}})
    local ordinary_events = openai.process_chunk("data: " .. ordinary_chunk .. "\n", openai.new_state())
    assert(ordinary_events[1] and ordinary_events[1].type == "content", "ordinary JSON content should remain content")
    assert(ordinary_events[1].text == ordinary, "ordinary JSON content should remain unchanged")

    local parsed, usage, err = openai.parse_response(json.encode({
        choices = {{message = {role = "assistant", content = embedded}, finish_reason = "stop"}},
    }))
    assert(not err and parsed and parsed.reasoning == "The old process", "non-stream embedded thinking should become reasoning")
    assert(parsed.content == nil and usage == nil, "non-stream thinking-only response should have no content")
end
