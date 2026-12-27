-- Isolated headed Chrome regression for continuous direct CDP event consumption.
local fan = require "fan"
return function()
  local cdp = require "cdp"
  local json = require "fan.json"
  local endpoint = os.getenv("TEST_CDP_ENDPOINT") or "http://127.0.0.1:9222"
  local version, err = cdp.version(endpoint)
  assert(version, err or "headed QA Chrome endpoint is required")
  local page = assert(cdp.new_page(endpoint, "about:blank"))
  local session
  local ok, failure = pcall(function()
    session = assert(cdp.events_session(endpoint, page.id))
    local result, eval_err = cdp.evaluate(endpoint, page.id,
      "new Promise(resolve => { let n=0; const timer=setInterval(() => { console.log('receive-regression-' + n); if (++n===150) { clearInterval(timer); resolve(n); } }, 2); })")
    assert(result and result.value == 150, eval_err or "event producer failed")
    -- The evaluate socket's reply can arrive before the listener's last event.
    -- Wait for arrival without invoking a console/status tool that pumps the socket.
    local deadline = fan.gettime() + 5
    while #session.ev.console < 150 and not session.st.closed and fan.gettime() < deadline do fan.sleep(0.02) end
    assert(#session.ev.console >= 150, "events must be retained before any console polling call")
    assert((session.st.rx_bytes or 0) == 0 and session.st.buf == "", "listener retains completed wire frames")
    print("PASS headed continuous listener consumes 150 events without polling")
    local dialog, dialog_err = cdp.handle_dialog(endpoint, page.id, "accept")
    assert(dialog or (dialog_err and dialog_err:find("No dialog", 1, true)),
      dialog_err or "listener command response lost")
    print("PASS headed listener command response remains available")
    assert(cdp.close_events_session(endpoint, page.id).closed)
    assert(session.st.closed and session.st.rx == nil and session.st.buf == ""
      and session.st.event_handler == nil and session.st.reply == nil, "explicit close retains receive state")
    print("PASS headed explicit close releases receive buffers")
  end)
  cdp.close_events_session(endpoint, page.id)
  assert(cdp.close_page(endpoint, page.id))
  if not ok then error(failure, 0) end
  return true
end
