-- mcp_client_root.lua: fine-grained Luan Management API MCP transport.
-- Root MCP stores only an API token id; the secret is resolved per connection.

local fan_http = require "fan.http"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local lua_eval = require "lua_eval"
local service_utils = require "service_utils"

local M = {}
local mt = {}
mt.__index = mt

local function token_for_id(user_id, token_id)
    local id = tonumber(token_id)
    if not user_id or not id or id < 1 or id ~= math.floor(id) then
        return nil, "api token id is required"
    end
    local row = ctxpool:safe(function(ctx)
        return ctx.api_token("one", "where user_id=? and id=?", user_id, id)
    end)
    if not row then return nil, "api token not found" end
    local ok, permissions = pcall(json.decode, row.permissions or "")
    if not ok or type(permissions) ~= "table" or permissions.api ~= true then
        return nil, "selected token does not allow the Management API"
    end
    return row.token
end

local function esc(value)
    return fan_http.escape(tostring(value or ""))
end

local function object_schema(required, properties)
    return json.object({
        type = "object",
        required = json.array(required or {}),
        properties = json.object(properties or {}),
    })
end

local string_prop = function(description)
    return json.object({type = "string", description = description})
end

local integer_prop = function(description)
    return json.object({type = "integer", description = description})
end

local body_prop = function(description)
    return json.object({type = "object", description = description})
end

local array_prop = function(description, items)
    return json.object({type = "array", description = description, items = items or json.object({type = "string"})})
end

local catalog = {
    {name = "eval", description = "Evaluate Lua in the top-level Luan runtime environment. Root-only diagnostic capability; print output and returned values are returned to the MCP caller.", method = "POST", path = function() return "/_api/lua_console" end, schema = object_schema({"script"}, {script = string_prop("Lua source to evaluate in the top-level Luan runtime.")})},
    {name = "eval_site", description = "Evaluate Lua inside one site's sandbox. The script receives chat_db, a managed proxy for that site's existing chat database connection; it cannot close the managed connection or open a replacement through that variable.", method = "LOCAL", path = function() return "" end, schema = object_schema({"slug", "script"}, {slug = string_prop("Target site slug."), script = string_prop("Lua source to evaluate in the target site's sandbox.")})},
    {name = "list_processes", description = "List processes across all users and sites in this runtime. Root and process:read required. Filters are optional; includes retained Bash jobs and other active managed processes.", method = "GET", path = function(a)
        local query = {}
        for _, k in ipairs({"user_id", "slug", "status", "offset", "limit"}) do
            if a[k] ~= nil then query[#query + 1] = k .. "=" .. esc(a[k]) end
        end
        return "/_api/processes" .. (#query > 0 and "?" .. table.concat(query, "&") or "")
    end, schema = object_schema({}, {user_id=integer_prop("Optional owner user id."), slug=string_prop("Optional owner slug filter."), status=string_prop("Optional running/completed/failed/killed/timed_out filter."), offset=integer_prop("Pagination offset; default 0."), limit=integer_prop("Page size 1-500; default 100.")})},
    {name = "get_process", description = "Get runtime-global process metadata by id, including owner and raw log byte counts when available. Root and process:read required; no slug needed.", method = "GET", path = function(a) return "/_api/processes/" .. esc(a.id) end, schema = object_schema({"id"}, {id=integer_prop("Runtime process id, not OS pid.")})},
    {name = "read_process_log", description = "Read a bounded raw stdout or stderr log chunk by runtime process id. Base64 preserves binary bytes. Continue with next_offset; eof is current snapshot end, log_complete indicates process completion. Root and process:read required.", method = "GET", path = function(a)
        local query = {}
        for _, k in ipairs({"stream", "offset", "limit"}) do
            if a[k] ~= nil then query[#query + 1] = k .. "=" .. esc(a[k]) end
        end
        return "/_api/processes/" .. esc(a.id) .. "/log" .. (#query > 0 and "?" .. table.concat(query, "&") or "")
    end, schema = object_schema({"id"}, {id=integer_prop("Runtime process id."), stream=string_prop("stdout (default) or stderr."), offset=integer_prop("Byte offset; default 0."), limit=integer_prop("Maximum bytes 1-65536; default 32768.")})},
    {name = "kill_process", description = "Stop one managed process by runtime-global id across any user/site. Root and process:kill required; records actor/owner audit. No slug or bulk kill option.", method = "POST", path = function(a) return "/_api/processes/" .. esc(a.id) .. "/kill" end, schema = object_schema({"id"}, {id=integer_prop("Runtime process id to terminate, not OS pid.")})},
    {name = "list_sites", description = "List the full site catalog for the authenticated user.", method = "GET", path = function() return "/_api/sites" end, schema = object_schema({}, {})},
    {name = "get_site", description = "Get one site by slug.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "create_site", description = "Create a local site.", method = "POST", path = function() return "/_api/sites" end, schema = object_schema({"name", "slug"}, {name = string_prop("Display name."), slug = string_prop("New site slug."), kind = string_prop("Optional site kind.")})},
    {name = "update_site", description = "Update a site's name or slug.", method = "PUT", path = function(a) return "/_api/sites/" .. esc(a.slug) end, schema = object_schema({"slug"}, {slug = string_prop("Existing site slug."), name = string_prop("New display name."), new_slug = string_prop("Optional replacement slug.")})},
    {name = "delete_site", description = "Delete a site.", method = "DELETE", path = function(a) return "/_api/sites/" .. esc(a.slug) end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "list_files", description = "List files in a site's workspace directory.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files" .. (a.path and a.path ~= "" and "?path=" .. esc(a.path) or "") end, schema = object_schema({"slug"}, {slug = string_prop("Site slug."), path = string_prop("Optional directory path.")})},
    {name = "read_file", description = "Read a UTF-8 text file from a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) end, schema = object_schema({"slug", "path"}, {slug = string_prop("Site slug."), path = string_prop("File path relative to the site." )})},
    {name = "create_file", description = "Create a text file in a site.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files" end, schema = object_schema({"slug", "path", "content"}, {slug = string_prop("Site slug."), path = string_prop("File path."), content = string_prop("UTF-8 file content.")})},
    {name = "update_file", description = "Replace a text file in a site.", method = "PUT", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) end, schema = object_schema({"slug", "path", "content"}, {slug = string_prop("Site slug."), path = string_prop("File path."), content = string_prop("UTF-8 file content.")})},
    {name = "rename_file", description = "Rename a file in a site.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) .. "/rename" end, schema = object_schema({"slug", "path", "new_path"}, {slug = string_prop("Site slug."), path = string_prop("Current file path."), new_path = string_prop("New file path.")})},
    {name = "delete_file", description = "Delete a file in a site.", method = "DELETE", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) end, schema = object_schema({"slug", "path"}, {slug = string_prop("Site slug."), path = string_prop("File path.")})},
    {name = "get_config", description = "Get the current user configuration.", method = "GET", path = function() return "/_api/config" end, schema = object_schema({}, {})},
    {name = "update_config", description = "Update user configuration fields.", method = "PUT", path = function() return "/_api/config" end, schema = object_schema({"config"}, {config = body_prop("Configuration fields to update.")})},
    {name = "list_api_tokens", description = "List API tokens without exposing token secrets.", method = "GET", path = function() return "/_api/tokens" end, schema = object_schema({}, {})},
    {name = "create_api_token", description = "Create an API token with explicit permissions.", method = "POST", path = function() return "/_api/tokens" end, schema = object_schema({"name", "permissions"}, {name = string_prop("Token display name."), permissions = body_prop("API, site, and scope permissions.")})},
    {name = "delete_api_token", description = "Revoke an API token by its database id.", method = "DELETE", path = function(a) return "/_api/tokens/" .. esc(a.token_id) end, schema = object_schema({"token_id"}, {token_id = string_prop("Database id of the API token.")})},
    {name = "list_users", description = "List users visible to the current account.", method = "GET", path = function() return "/_api/users" end, schema = object_schema({}, {})},
    {name = "create_user", description = "Create a user account.", method = "POST", path = function() return "/_api/users" end, schema = object_schema({"username", "password"}, {username = string_prop("Username."), password = string_prop("Password."), role = string_prop("Optional role.")})},
    {name = "delete_user", description = "Delete a user by database id. Root role is required; the protected root user cannot be deleted.", method = "DELETE", path = function(a) return "/_api/users/" .. esc(a.user_id) end, schema = object_schema({"user_id"}, {user_id = string_prop("Database id of the user to delete.")})},
    {name = "get_cron_jobs", description = "List scheduled jobs for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/cron" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "create_cron_job", description = "Create a scheduled job for a site. max_runs limits scheduled executions only; manual runs bypass the limit and do not count. Zero or omitted means unlimited and reaching the limit disables scheduling.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/cron" end, schema = object_schema({"slug", "name", "schedule", "type"}, {slug = string_prop("Site slug."), name = string_prop("Job name."), schedule = string_prop("Cron expression."), type = string_prop("Job type: http, lua, or agent."), url_path = string_prop("HTTP job path."), script = string_prop("Lua job script."), prompt = string_prop("Agent job prompt."), max_runs = integer_prop("Maximum scheduled executions; manual runs do not count; zero or omitted means unlimited.")})},
    {name = "run_cron_job", description = "Run one job immediately, even if scheduling is disabled or max_runs is exhausted. Does not consume scheduled run_count or re-enable scheduling.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/cron/" .. esc(a.job_id) .. "/run" end, schema = object_schema({"slug", "job_id"}, {slug = string_prop("Site slug."), job_id = string_prop("Job id.")})},
    {name = "list_site_memory", description = "List durable memory entries for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/memory" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "create_site_memory", description = "Create a durable memory entry for a site.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/memory" end, schema = object_schema({"slug", "key", "content"}, {slug = string_prop("Site slug."), key = string_prop("Stable memory key."), content = string_prop("Short memory content."), category = string_prop("Memory category."), importance = integer_prop("Importance from 1 to 5.")})},
    {name = "list_widgets", description = "List widgets available to the current user.", method = "GET", path = function() return "/_api/widgets" end, schema = object_schema({}, {})},
    {name = "get_model_prices", description = "List configured model prices.", method = "GET", path = function() return "/_api/model-prices" end, schema = object_schema({}, {})},
    {name = "get_usage", description = "Read token usage statistics.", method = "GET", path = function() return "/_api/token-usage" end, schema = object_schema({}, {})},
    {name = "list_llm_traces", description = "List raw upstream LLM traces. Requires LLM Trace read permission and root role.", method = "GET", path = function(a)
        local query = {}
        if a.limit ~= nil then table.insert(query, "limit=" .. esc(a.limit)) end
        if a.offset ~= nil then table.insert(query, "offset=" .. esc(a.offset)) end
        return "/_api/llm-traces" .. (#query > 0 and "?" .. table.concat(query, "&") or "")
    end, schema = object_schema({}, {limit = integer_prop("Optional maximum number of traces."), offset = integer_prop("Optional result offset.")})},
    {name = "get_llm_trace", description = "Get one raw upstream LLM trace with headers, bodies, and streaming chunks. Requires LLM Trace read permission and root role.", method = "GET", path = function(a) return "/_api/llm-traces/" .. esc(a.trace_id) end, schema = object_schema({"trace_id"}, {trace_id = string_prop("LLM Trace database id.")})},
    {name = "clear_llm_traces", description = "Delete all raw upstream LLM traces. Requires LLM Trace delete permission and root role.", method = "DELETE", path = function() return "/_api/llm-traces" end, schema = object_schema({}, {})},
    {name = "execute_site_tool", description = "Execute one explicitly named agent tool for a site.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/execute_tool" end, schema = object_schema({"slug", "name"}, {slug = string_prop("Site slug."), name = string_prop("Agent tool name."), args = body_prop("Tool arguments."), context_length = integer_prop("Optional context length.")})},
    {name = "reorder_sites", description = "Replace the user's site ordering and optional sidebar layout.", method = "POST", path = function() return "/_api/sites/reorder" end, schema = object_schema({"slugs"}, {slugs = array_prop("Complete ordered site slug array."), sidebar = body_prop("Optional sidebar folder layout.")})},
    {name = "clone_site", description = "Clone a Git repository into a new site workspace.", method = "POST", path = function() return "/_api/sites/clone" end, schema = object_schema({"url", "slug"}, {url = string_prop("Repository URL."), slug = string_prop("New site slug."), name = string_prop("Optional display name."), branch = string_prop("Optional branch."), depth = integer_prop("Optional clone depth from 1 to 1000.")})},
    {name = "get_clone_status", description = "Get the status and logs of a site clone operation.", method = "GET", path = function(a) return "/_api/sites/clone/" .. esc(a.operation_id) end, schema = object_schema({"operation_id"}, {operation_id = string_prop("Clone operation id.")})},
    {name = "cancel_clone", description = "Cancel an active site clone operation.", method = "DELETE", path = function(a) return "/_api/sites/clone/" .. esc(a.operation_id) .. "/cancel" end, schema = object_schema({"operation_id"}, {operation_id = string_prop("Clone operation id.")})},
    {name = "get_site_logs", description = "Read recent runtime logs for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/logs" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "get_cron_logs", description = "Read scheduled-job logs for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/cron/logs" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "get_file_realpath", description = "Resolve a site file path without reading its content.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) .. "/realpath" end, schema = object_schema({"slug", "path"}, {slug = string_prop("Site slug."), path = string_prop("File path relative to the site.")})},
    {name = "extract_file", description = "Extract a supported archive file in a site workspace; conflicts require explicit overwrite confirmation or a same-named new directory.", method = "POST", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/files/" .. esc(a.path) .. "/extract" end, schema = object_schema({"slug", "path"}, {slug = string_prop("Site slug."), path = string_prop("Archive path relative to the site."), target = string_prop("Optional extraction target: current or subdir; defaults to current."), overwrite = json.object({type = "boolean", description = "Explicitly allow overwriting conflicts in current-directory mode after preview."})})},
    {name = "list_trash", description = "List deleted site workspaces available for restoration.", method = "GET", path = function() return "/_api/trash" end, schema = object_schema({}, {})},
    {name = "restore_trash", description = "Restore a deleted site workspace.", method = "POST", path = function(a) return "/_api/trash/" .. esc(a.trash_name) .. "/restore" end, schema = object_schema({"trash_name"}, {trash_name = string_prop("Trash item name."), force = json.object({type = "boolean", description = "Overwrite an existing site with the same slug."})})},
    {name = "purge_trash", description = "Permanently delete a trashed site workspace.", method = "DELETE", path = function(a) return "/_api/trash/" .. esc(a.trash_name) end, schema = object_schema({"trash_name"}, {trash_name = string_prop("Trash item name.")})},
    {name = "get_my_usage", description = "Read the current user's token usage aggregates.", method = "GET", path = function() return "/_api/my-usage" end, schema = object_schema({}, {})},
    {name = "delete_my_usage", description = "Delete the current user's token usage aggregates, optionally for one provider and model.", method = "DELETE", path = function() return "/_api/my-usage" end, schema = object_schema({}, {provider = string_prop("Optional provider filter."), model = string_prop("Optional model filter.")})},
    {name = "delete_all_usage", description = "Delete all users' token usage aggregates. Root role is required.", method = "DELETE", path = function() return "/_api/token-usage" end, schema = object_schema({}, {})},
    {name = "get_slug_usage", description = "Read instruction usage aggregates for a user. Root role is required.", method = "GET", path = function(a) return "/_api/slug-usage/" .. esc(a.user_id) end, schema = object_schema({"user_id"}, {user_id = integer_prop("User database id.")})},
    {name = "clear_instruction_usage", description = "Clear all instruction usage aggregates. Root role is required.", method = "DELETE", path = function() return "/_api/instruction-usage" end, schema = object_schema({}, {})},
    {name = "get_site_agent_stats", description = "Read agent usage statistics for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/agent-stats" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "reset_site_agent_stats", description = "Reset all agent usage statistics for a site.", method = "DELETE", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/agent-stats" end, schema = object_schema({"slug"}, {slug = string_prop("Site slug.")})},
    {name = "delete_site_agent_stats_model", description = "Delete one model's agent usage statistics for a site.", method = "DELETE", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/agent-stats/model/" .. esc(a.model) end, schema = object_schema({"slug", "model"}, {slug = string_prop("Site slug."), model = string_prop("Provider/model identifier.")})},
    {name = "get_config_providers", description = "Read configured provider summaries.", method = "GET", path = function() return "/_api/config/providers" end, schema = object_schema({}, {})},
    {name = "get_config_mcp_servers", description = "Read configured MCP server summaries.", method = "GET", path = function() return "/_api/config/mcp-servers" end, schema = object_schema({}, {})},
    {name = "list_service_connections", description = "List root-managed service connections without secrets. Root role is required.", method = "GET", path = function() return "/_api/service-connections" end, schema = object_schema({}, {})},
    {name = "get_service_connection", description = "Get one root-managed service connection without secrets. Root role is required.", method = "GET", path = function(a) return "/_api/service-connections/" .. esc(a.connection_id) end, schema = object_schema({"connection_id"}, {connection_id = integer_prop("Service connection database id.")})},
    {name = "create_service_connection", description = "Create a root-managed service connection. Root role is required.", method = "POST", path = function() return "/_api/service-connections" end, schema = object_schema({"name", "host"}, {name = string_prop("Connection name."), type = string_prop("Connection type, currently ssh."), host = string_prop("SSH host."), port = integer_prop("SSH port."), username = string_prop("SSH username."), auth_type = string_prop("password, key, or password_key."), password = string_prop("Optional SSH password."), passphrase = string_prop("Optional key passphrase."), identity_file = string_prop("Absolute SSH identity file path."), known_hosts = string_prop("Absolute known_hosts path."), strict_host_key_checking = string_prop("yes, no, or accept-new."), allowed_slugs = body_prop("Allowed site slugs."), enabled = json.object({type = "boolean", description = "Whether the connection is enabled."})})},
    {name = "update_service_connection", description = "Update a root-managed service connection. Root role is required.", method = "PUT", path = function(a) return "/_api/service-connections/" .. esc(a.connection_id) end, schema = object_schema({"connection_id"}, {connection_id = integer_prop("Service connection database id."), name = string_prop("Connection name."), host = string_prop("SSH host."), port = integer_prop("SSH port."), username = string_prop("SSH username."), auth_type = string_prop("password, key, or password_key."), password = string_prop("Optional replacement SSH password."), clear_password = json.object({type = "boolean"}), passphrase = string_prop("Optional key passphrase."), identity_file = string_prop("Absolute SSH identity file path."), known_hosts = string_prop("Absolute known_hosts path."), allowed_slugs = body_prop("Allowed site slugs."), enabled = json.object({type = "boolean"})})},
    {name = "delete_service_connection", description = "Delete a root-managed service connection. Root role is required.", method = "DELETE", path = function(a) return "/_api/service-connections/" .. esc(a.connection_id) end, schema = object_schema({"connection_id"}, {connection_id = integer_prop("Service connection database id.")})},
    {name = "test_service_connection", description = "Test a root-managed SSH service connection. Root role is required.", method = "POST", path = function(a) return "/_api/service-connections/" .. esc(a.connection_id) .. "/test" end, schema = object_schema({"connection_id"}, {connection_id = integer_prop("Service connection database id.")})},
    {name = "export_model_prices", description = "Export configured model prices as JSON.", method = "GET", path = function() return "/_api/model-prices/export" end, schema = object_schema({}, {})},
    {name = "create_model_price", description = "Create or replace one root-managed model price. Root role is required.", method = "POST", path = function() return "/_api/model-prices" end, schema = object_schema({"model"}, {model = string_prop("Model identifier."), input_price = body_prop("Pricing fields accepted by the model pricing service.")})},
    {name = "update_model_price", description = "Update one root-managed model price. Root role is required.", method = "PUT", path = function(a) return "/_api/model-prices/" .. esc(a.price_id) end, schema = object_schema({"price_id"}, {price_id = integer_prop("Model price database id."), model = string_prop("Model identifier."), input_price = body_prop("Pricing fields accepted by the model pricing service.")})},
    {name = "delete_model_price", description = "Delete one root-managed model price. Root role is required.", method = "DELETE", path = function(a) return "/_api/model-prices/" .. esc(a.price_id) end, schema = object_schema({"price_id"}, {price_id = integer_prop("Model price database id.")})},
    {name = "import_model_prices", description = "Import a model pricing export. Root role is required.", method = "POST", path = function() return "/_api/model-prices/import" end, schema = object_schema({"prices"}, {prices = body_prop("Model pricing export object.")})},
    {name = "reset_model_prices", description = "Reset model prices to built-in defaults. Root role is required.", method = "POST", path = function() return "/_api/model-prices/reset" end, schema = object_schema({}, {})},
    {name = "get_site_memory_item", description = "Read one durable memory entry for a site.", method = "GET", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/memory/" .. esc(a.memory_id) end, schema = object_schema({"slug", "memory_id"}, {slug = string_prop("Site slug."), memory_id = string_prop("Memory database id or key." )})},
    {name = "update_site_memory_item", description = "Update one durable memory entry for a site.", method = "PUT", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/memory/" .. esc(a.memory_id) end, schema = object_schema({"slug", "memory_id"}, {slug = string_prop("Site slug."), memory_id = string_prop("Memory database id or key."), key = string_prop("Stable memory key."), content = string_prop("Memory content."), category = string_prop("Memory category."), tags = body_prop("Memory tags."), importance = integer_prop("Importance from 1 to 5."), confirm_compress = json.object({type = "boolean"})})},
    {name = "delete_site_memory_item", description = "Delete one durable memory entry for a site.", method = "DELETE", path = function(a) return "/_api/sites/" .. esc(a.slug) .. "/memory/" .. esc(a.memory_id) end, schema = object_schema({"slug", "memory_id"}, {slug = string_prop("Site slug."), memory_id = string_prop("Memory database id or key.")})},
    {name = "list_workspace_memory", description = "List durable memory entries for the workspace agent.", method = "GET", path = function() return "/_api/workspace-agent/memory" end, schema = object_schema({}, {})},
    {name = "get_workspace_memory_item", description = "Read one workspace-agent memory entry.", method = "GET", path = function(a) return "/_api/workspace-agent/memory/" .. esc(a.memory_id) end, schema = object_schema({"memory_id"}, {memory_id = string_prop("Memory database id or key.")})},
    {name = "update_workspace_memory_item", description = "Update one workspace-agent memory entry.", method = "PUT", path = function(a) return "/_api/workspace-agent/memory/" .. esc(a.memory_id) end, schema = object_schema({"memory_id"}, {memory_id = string_prop("Memory database id or key."), key = string_prop("Stable memory key."), content = string_prop("Memory content."), category = string_prop("Memory category."), importance = integer_prop("Importance from 1 to 5.")})},
    {name = "delete_workspace_memory_item", description = "Delete one workspace-agent memory entry.", method = "DELETE", path = function(a) return "/_api/workspace-agent/memory/" .. esc(a.memory_id) end, schema = object_schema({"memory_id"}, {memory_id = string_prop("Memory database id or key.")})},
}

local by_name = {}
for _, spec in ipairs(catalog) do by_name[spec.name] = spec end

local function request_url(path)
    local port = tonumber(os.getenv("SERVICE_PORT") or "") or 8080
    return "http://127.0.0.1:" .. tostring(port) .. path
end

local function call_spec(self, spec, arguments)
    if spec.name == "eval" then
        local result, err = lua_eval.eval(arguments.script, 30)
        if not result then return nil, err end
        return json.object({content = json.array({json.object({type = "text", text = json.encode(result)})}), isError = result.ok ~= true})
    elseif spec.name == "eval_site" then
        if type(arguments.slug) ~= "string" or arguments.slug == "" then return nil, "slug is required" end
        if type(arguments.script) ~= "string" or arguments.script == "" then return nil, "script is required" end
        local svc = service_utils.get_site_routes_service()
        if not svc or type(svc.run_site_eval) ~= "function" then return nil, "site routes service unavailable" end
        local result, err = svc.run_site_eval(self._user_id, arguments.slug, arguments.script, 30)
        if not result then return nil, err end
        local payload = json.object({ok = true, result = result})
        return json.object({content = json.array({json.object({type = "text", text = json.encode(payload)})}), isError = false})
    end
    local body = nil
    local path_args = arguments
    if spec.name == "create_site" then
        body = {name = arguments.name, slug = arguments.slug, kind = arguments.kind}
    elseif spec.name == "update_site" then
        body = {name = arguments.name, slug = arguments.new_slug}
    elseif spec.name == "create_file" or spec.name == "update_file" then
        body = {path = arguments.path, content = arguments.content}
    elseif spec.name == "rename_file" then
        body = {new_path = arguments.new_path}
    elseif spec.name == "update_config" then
        body = arguments.config
    elseif spec.name == "create_api_token" then
        body = {name = arguments.name, permissions = arguments.permissions}
    elseif spec.name == "create_user" then
        body = {username = arguments.username, password = arguments.password, role = arguments.role}
    elseif spec.name == "create_cron_job" then
        body = {name = arguments.name, schedule = arguments.schedule, type = arguments.type, url_path = arguments.url_path, script = arguments.script, prompt = arguments.prompt}
    elseif spec.name == "create_site_memory" then
        body = {key = arguments.key, content = arguments.content, category = arguments.category, importance = arguments.importance}
    elseif spec.name == "execute_site_tool" then
        body = {name = arguments.name, args = arguments.args, context_length = arguments.context_length}
    elseif spec.name == "reorder_sites" then
        body = {slugs = arguments.slugs, sidebar = arguments.sidebar}
    elseif spec.name == "clone_site" then
        body = {url = arguments.url, slug = arguments.slug, name = arguments.name, branch = arguments.branch, depth = arguments.depth}
    elseif spec.name == "restore_trash" then
        body = {force = arguments.force}
    elseif spec.name == "delete_my_usage" then
        if arguments.provider ~= nil or arguments.model ~= nil then
            body = {provider = arguments.provider, model = arguments.model}
        end
    elseif spec.name == "create_service_connection" then
        body = arguments
    elseif spec.name == "update_service_connection" then
        body = arguments
    elseif spec.name == "test_service_connection" then
        body = nil
    elseif spec.name == "create_model_price" then
        body = arguments
    elseif spec.name == "update_model_price" then
        body = arguments
    elseif spec.name == "import_model_prices" then
        body = arguments.prices
    elseif spec.name == "update_site_memory_item" or spec.name == "update_workspace_memory_item" then
        body = arguments
    end
    local token, token_err = token_for_id(self._user_id, self._token_id)
    if not token then return nil, token_err end
    local headers = {Authorization = "Bearer " .. token, ["Content-Type"] = "application/json; charset=utf-8"}
    local encoded = body and json.encode(body) or nil
    local fn = fan_http[spec.method:lower()]
    local response = fn({url = request_url(spec.path(path_args or json.object())), headers = headers, body = encoded, timeout = 120})
    if not response or response.error then return nil, "Luan API request failed: " .. tostring(response and response.error or "no response") end
    return json.object({content = json.array({json.object({type = "text", text = response.body or ""})}), isError = response.responseCode < 200 or response.responseCode >= 300})
end

function M.connect(opts)
    opts = opts or {}
    local token, err = token_for_id(opts.user_id, opts.token_id)
    if not token then return nil, err end
    return setmetatable({_user_id = opts.user_id, _token_id = tonumber(opts.token_id), _token = token, _initialized = true, _server_info = {name = "luan-root-api", version = "1.0"}}, mt)
end

function mt:list_tools()
    local out = json.array()
    for _, spec in ipairs(catalog) do
        table.insert(out, json.object({name = spec.name, description = spec.description, inputSchema = spec.schema}))
    end
    return out
end

function mt:call_tool(name, arguments)
    local spec = by_name[name]
    if not spec then return nil, "unknown root MCP tool: " .. tostring(name) end
    if type(arguments) ~= "table" then arguments = json.object() end
    return call_spec(self, spec, arguments)
end

function mt:close()
    self._initialized = false
end

return M