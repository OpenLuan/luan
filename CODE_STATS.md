# Code Statistics

Generated: 2026-07-29（手工刷新；仅 `luan/` 后端 Lua 大文件，不含 minify 前端与第三方）

更细的拆分计划见 [docs/lua-code-breakdown.md](docs/lua-code-breakdown.md)。  
Agent loop 统一见 [docs/agent-unification.md](docs/agent-unification.md)。

## Largest Lua files (`luan/`)

| File | Lines (approx) |
|------|----------------:|
| handle/api.lua | ~2030（usage_flush / api_ws_bus / agent_ws_turn / WA workspace 外置） |
| remote_hands_client.lua | 1948 |
| api_sites.lua | 1707 |
| im_adapters_weixin.lua | 1607 |
| mcp_client_git.lua | 1374 |
| service/site_routes.lua | ~1266（路由 / serve / exec；sandbox 外置） |
| chat_history.lua | 1250 |
| api_agent_chat.lua | ~1205 |
| ui_runtime.lua | ~1090（facade：store / mount / events / prepare） |
| agent_tools_files.lua | ~987（list/find/read/edit/create/delete/logs/grep） |
| api_ws_agent.lua | ~930（chat + workspace/widgets/fallback） |
| edit_file_plan.lua | 918 |
| service/cron.lua | 915 |
| api_config.lua | 887 |
| remote_hands_session.lua | ~865（WSS hands + symbol + pending maps） |
| api_providers.lua | 796 |
| remote_hands_bind.lua | ~785（pending codes / binding / bind HTTP） |
| im_weixin_media.lua | 778 |
| agent_todo.lua | 776 |
| agent_memory.lua | 751 |
| workspace_agent.lua | 740 |
| site_routes_sandbox.lua | ~742（build_ai_client / build_sandbox；普通 module） |
| im_core_binding.lua | 725（adapters / bind / accounts / sticky） |
| api_helpers.lua | 697 |
| im_core_policy.lua | 664（turn source / tools / execute_im_tool） |
| providers/sap_ai_core.lua | 659 |
| archive.lua | 590 |
| mcp_client_gh.lua | 589 |
| remote_hands_proxy.lua | ~585（slug_proxy HTTP/WS tunnel） |
| ui_runtime_env.lua | ~584（runtime env / actions / lifecycle） |
| ui_runtime_sources.lua | ~567（bind / http / ws sources） |
| im_adapters_telegram.lua | 537 |
| agent_slug_turn.lua | ~480 |
| im_core_deliver.lua | 458（deliver / typing / ingest） |
| agent_fork_tools.lua | ~450 |
| agent_runtime.lua | 385 |
| agent_compact.lua | ~344 |
| agent_tools.lua | ~335（facade only：spill + TOOL_HANDLERS + re-export） |
| agent_tools_providers.lua | ~339 |
| usage_flush.lua | ~300 |
| agent_tools_batch.lua | ~280（order/annotate/flush） |
| agent_tools_mcp.lua | ~280 |
| ui_runtime_model.lua | ~271（walk / model / snapshot-diff） |
| agent_ws_turn.lua | ~270 |
| slug_system_prompt.lua | ~262 |
| agent_tool_schemas.lua | ~239（TOOLS + tools_for） |
| api_cron.lua | ~225 |
| api_ws_bus.lua | ~210 |
| api_maint.lua | ~199 |
| im_core.lua | 146（facade：S 共享态 + install 三子模块） |
| ui_runtime_util.lua | ~84 |
| remote_hands.lua | ~63（facade：re-export bind / session / proxy） |
| agent_api_docs*.lua | facade ~47 + 6 parts（36 topics） |

## Notes

- 2026-06 旧统计：`api.lua` ~4367、`agent_tools` ~816、`ui_runtime` 2619 — 已过时。
- usage：`usage.lua`（extract）+ `usage_flush.lua`（buffers + 5s flush）。
- WA bus：`api_ws_bus.lua`（CLIENT_TOOLS / cron / proxy / notify / ws_channel）。
- WA turn：`agent_ws_turn.lua`（make_execute_tool + core_turn）。
- WA HTTP：`api_ws_agent.lua`（tool_result/stop/chat + workspace/widgets/fallback）。
- tool domains：**done** docs/exec/http/providers/widgets/fork/mcp_ops/bash + mcp pool/fs_util + files + schemas + batch。
- Chat UI P3：**done** `ui_runtime` facade + model / env / sources / util（`require "ui_runtime"` API 不变）。
- Remote hands P3：**done** facade + bind / session / proxy。
- IM core P3：**done** facade + policy / binding / deliver。
- site_routes P3：**done** `site_routes_sandbox.lua`（build_ai_client / build_sandbox）；`service/site_routes` 在 `exec_module` 后 `install`（amalgamate 不可 `service.*` 互 require）。
