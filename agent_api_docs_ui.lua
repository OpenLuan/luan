-- agent_api_docs_ui.lua: Chat UI card/widget schema docs for get_lua_api_docs.
return {
    ["chat_ui"] = [===[Chat UI Schema
Use Chat UI for interactive results and assistant summaries. JSON cards only — no HTML/JS eval, no frontend DSL.

Envelope:
  { version = 1, id?, persistent?, flush?, width?|maxWidth?, strip?, sources?, body, runtime? }
- persistent:true + stable id stores/restores dashboards; after saving a persistent widget you may emit
  [widget:WIDGET_ID WIDTHxHEIGHT] so the workspace agent can place it.
- flush:true removes card-body padding; omit strip for no title bar.
- width/maxWidth are card chrome sizes (not just body-node style).
- strip: {icon,label,path|subtitle,meta|badge}
- body is a component node: {type="vbox", ...}, {type="webview", ...}, etc.

widget action=save:
- Do NOT pass the whole envelope as the body argument.
- Pass id, strip, runtime/runtime_ref, model, and body separately.
- body must be the actual component node, for example:
    {type="webview", src="/site/page.html", height=320}
    {type="vbox", children={...}}
- Nesting {version,id,strip,body,...} inside body is invalid.

Layout and nodes:
- Layout: vbox | hbox | grid | scroll | popup
- Nodes: label, text, markdown, image, icon, badge, code, kv, list, table, tabs,
  divider, spacer, button, button_group, link, webview, chart, textfield, textarea,
  select, checkbox, date, progress.
- popup is a declarative body layout node. Fields: open, modal, placement (center|top|bottom|left|right),
  title, width/maxWidth/height/maxHeight, closeOnBackdrop, closeOnEscape, children.
  Its close button, backdrop, and Escape key send a close event to runtime; define popup.onclose(reason)
  or update popup.open in the handler so Admin Chat and Workspace receive the same ui_patch.
- Node style supports width/maxWidth/height/minHeight/maxHeight as numbers or strings.
  width/height may use "50%", "full", or "fill".

List/table:
- list items: {text|title, meta|subtitle?, key|id?}; cap 2000.
  The UI uses a fixed ~12-row virtual viewport. id/selectable enables row click payload:
  {index,key,text}; index is absolute in data.
- table columns: columns[{key,label}] + rows/items[{key?, ...cells by key}]; cap 2000 rows / 12 cols.
  id/selectable enables row click payload: {index,key,cells,text}.
- Keep row item keys stable business identifiers.

Common controls:
- tabs: tabs/items[{key,label,body|children|text}], value is active key.
- date: date|time|datetime-local; textfield also allows those input types.
- select: multiple/multi returns string[]. Options patch rebuilds options.
- button: loading=true shows spinner and disables until cleared.
- button_group may use buttons[]; each button should have id for click/action.
- progress value 0..1 or 0..100; patch label locks custom label text.

webview:
- Embeds a sandboxed iframe. src/url must be https://... or site-relative path.
  No javascript:, data:, or file: URLs.
- height 80..800 (default 320); title optional.
- Runtime may patch src/url (e.g. preview.src = "/luan/docs/page.html").
- Not for large HTML dumps. Edge-to-edge card: omit strip and use flush:true.

chart:
- Pure SVG; chart/kind/chartType = bar|line|area|pie|donut|candlestick|ohlc|volume.
- Cartesian: labels[] + series[{name,data|values,color?}], up to 8 series / 120 points;
  or labels + values[]; or items[{label|x,value|y}].
- Financial: candles/ohlc/items as {o|open,h|high,l|low,c|close,v|volume?,label|t?}
  or [o,h,l,c,v?].
- Optional title, height 80..480 or "auto"/"fill", fill:true, legend, stacked, upColor/downColor.
- id enables chart.onclick payload with index,label,value,o/h/l/c/v.

Widget architecture:
- UI is display + events only. Put real work in module/*.lua (MCP, HTTP, DB, files).
- From runtime call the sandbox with exec_module("mod", "method", ...) or call_module.
  Prefer exec_module for internal module methods.
- Do NOT put large datasets in assistant/tool JSON. Keep seeds small; load data in onmount or
  button handlers via module return values, then assign node fields (list.items, table.rows, chart.series).
- Give every interactive control a stable id; runtime uses ids as proxies.
- Prefer one card per feature with a stable id. For dashboards use persistent:true so it can be restored.

Runtime Lua:
- Handlers: btn.onclick=function()...end; field.onchange=function(v)...end;
  list.onclick/table.onclick=function(v)...end.
- Lifecycle: onmount=function()...end (alias onload), once after script load on every mount.
  Top-level writes plus onmount writes are included in the post-mount ui_patch.
- Helpers: send_chat(text), toast(text, level?), copy(text), dismiss(), flush(),
  call_module/exec_module, load(chunk[, chunkname[, mode]]) in text mode only.
- Node values: age.value / age.checked for static ids; _G[id].value for dynamic ids.
  strip.meta / strip.label update the card header.
- Pattern: set status/loading, flush(), exec_module(...), clear loading, toast on errors,
  then update list/table/chart fields and strip.meta.
- Empty module args that must be JSON objects: create them module-side with json.object(), never bare {}.

Actions vs runtime:
- Simple one-shot button.action types: send_chat, call_module, http, open_url, copy, dismiss,
  reload_ui, refetch, noop. Optional confirm string.
- If a button defines both onclick and action, onclick runs first and action runs afterward;
  a failed onclick stops the action. Queued client actions from onclick are preserved.
- send_chat posts a normal user message; fields with ai=true are injected via widget action=states
  (uiobs_*). Do not put field values into the message text.
- call_module actions are fine for simple calls; use runtime onclick + exec_module + flush for
  multi-step loading/list/toast flows.
- Interactive fields (ai=true): textfield, textarea, select, checkbox, date. Display-only data stays ai=false.

Delivery:
1) Tool result may return {ok=true, ui={version=1,id?,persistent?,strip?,body,runtime?}, ...}
   (alias cell). Prefer this over raw JSON dumps when the user should operate a card.
2) Assistant may send fenced ```ui / ```cell / ```json-ui, or a whole-message JSON UI envelope.
3) Multiple UI fences in one message are mounted independently.
- Keep trees small (depth <= 8, nodes <= 80). No large base64.
- persistent:true stores widgets in .chat.db; use widget action=list|get|save|restore|delete.
  Use widget action=states for on-demand AI-visible field snapshots.

Minimal examples:
Status-only:
  {"version":1,"strip":{"icon":"📊","label":"Report","meta":"ok"},
   "body":{"type":"vbox","gap":8,"children":[
     {"type":"label","text":"Title"},
     {"type":"kv","items":[{"label":"A","value":"1"}]},
     {"type":"text","text":"Notes"}]}}

Large list in onmount (not in assistant JSON):
  runtime:
    onmount = function()
      local items = json.array()
      for i = 1, 2000 do items[i] = {text="Row "..i, meta=tostring(i), key=tostring(i)} end
      demo_list.items = items
      strip.meta = "2000"
    end

Module-backed search pattern:
  runtime:
    local function run(q)
      status.text = "searching..."; btn_go.loading = true; flush()
      local res, err = exec_module("my_mod", "search", q, 50)
      btn_go.loading = false
      if not res or not res.ok then
        toast(tostring(err or res and res.error or "failed"), "error")
        status.text = "error"; return
      end
      results.items = res.items or {}
      status.text = string.format("%d / %d", res.returned or 0, res.total or 0)
      strip.meta = status.text
    end
    onmount = function() run(tostring(q.value or "")) end
    btn_go.onclick = function() run(tostring(q.value or "")) end
    results.onclick = function(v) if v and v.key then toast(v.key) end end

Note + continue chat:
  {"version":1,"id":"ask-note","strip":{"label":"确认"},
   "body":{"type":"vbox","gap":8,"children":[
     {"type":"textfield","id":"note","ai":true,"placeholder":"备注"},
     {"type":"button_group","buttons":[
       {"type":"button","id":"ok","text":"提交","variant":"primary",
        "action":{"type":"send_chat","text":"提交"}},
       {"type":"button","id":"cancel","text":"取消","action":{"type":"dismiss"}}]}]}}

Webview:
  {"version":1,"strip":{"icon":"🌐","label":"Preview"},
   "body":{"type":"webview","id":"preview","src":"https://example.com","height":360}}

Chart:
  {"version":1,"strip":{"icon":"📊","label":"Sales"},
   "body":{"type":"chart","id":"sales","chart":"bar","height":220,
     "labels":["Mon","Tue","Wed","Thu","Fri"],
     "series":[{"name":"A","data":[3,5,2,8,6]},{"name":"B","data":[2,3,4,3,5]}]}}
]===],
}
