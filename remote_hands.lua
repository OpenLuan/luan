-- remote_hands.lua: thin facade — re-exports bind / session / proxy public API.
-- Implementation lives in remote_hands_bind, remote_hands_session, remote_hands_proxy.
-- Callers keep require "remote_hands"; export names are unchanged.

local Bind = require "remote_hands_bind"
local Sess = require "remote_hands_session"
local Proxy = require "remote_hands_proxy"

local M = {}

-- Site kind / binding lookups
M.is_proxy_kind = Bind.is_proxy_kind
M.get_site_kind = Bind.get_site_kind
M.get_active_binding_for_remote = Bind.get_active_binding_for_remote
M.get_binding_for_remote = Bind.get_binding_for_remote
M.hard_delete_proxy_site = Bind.hard_delete_proxy_site
M.compute_token_hash = Bind.compute_token_hash
M.find_binding_by_device_token = Bind.find_binding_by_device_token
M._pending_count = Bind._pending_count
M._max_pending = Bind._max_pending

-- Protocol symbol helpers (shared with remote_hands_client)
M.protocol_symbol_samples = Sess.protocol_symbol_samples
M.build_symbol_from_samples = Sess.build_symbol_from_samples
M.symbol_hash_for_samples = Sess.symbol_hash_for_samples

-- Session open / online
M.get_session_for_binding = Sess.get_session_for_binding
M.get_ready_session_for_remote = Sess.get_ready_session_for_remote
M.is_online_for_remote = Sess.is_online_for_remote
M.send_to_session = Sess.send_to_session
M.handle_ws = Sess.handle_ws
M._session_count = Sess._session_count
M._is_online = Sess._is_online

-- HTTP/WS proxy over hands
M.site_api_rel_path = Proxy.site_api_rel_path
M.is_site_sub_api_path = Proxy.is_site_sub_api_path
M.is_chat_proxy_path = Proxy.is_chat_proxy_path
M.is_static_proxy_path = Proxy.is_static_proxy_path
M.maybe_handle_site_api_proxy = Proxy.maybe_handle_site_api_proxy
M.proxy_api_stream = Proxy.proxy_api_stream
M.proxy_api_request = Proxy.proxy_api_request
M.reply_proxy_error = Proxy.reply_proxy_error
M.reply_proxy_result = Proxy.reply_proxy_result
M.reply_proxy_stream = Proxy.reply_proxy_stream
M.handle_proxy_files = Proxy.handle_proxy_files
M.handle_proxy_api = Proxy.handle_proxy_api
M.handle_proxy_chat_ws = Proxy.handle_proxy_chat_ws
M.handle_proxy_static = Proxy.handle_proxy_static

-- Device-code bind HTTP
M.apply_bind_cors = Bind.apply_bind_cors
M.bind_cors_preflight = Bind.bind_cors_preflight
M.bind_request = Bind.bind_request
M.bind_peek = Bind.bind_peek
M.bind_approve = Bind.bind_approve
M.bind_poll = Bind.bind_poll
M.unbind = Bind.unbind
M.unbind_device = Bind.unbind_device
M.rotate_token = Bind.rotate_token
M.status = Bind.status

return M
