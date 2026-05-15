return {
    ["model_price"] = {
        ["provider"] = "varchar(128) default ''",
        ["model"] = "varchar(255) not null",
        ["input_price"] = "double default null",
        ["output_price"] = "double default null",
        ["cache_read_price"] = "double default null",
        ["cache_create_price"] = "double default null",
        ["currency"] = "varchar(8) default 'USD'",
        ["is_default"] = "tinyint default 0",
        ["updated_at"] = "bigint default 0",
        "UNIQUE INDEX `model_only` (`model`)",
    },
    ["token_usage"] = {
        ["user_id"] = "bigint not null",
        ["provider"] = "varchar(128) not null",
        ["model"] = "varchar(128) not null",
        ["prompt_tokens"] = "bigint default 0",
        ["completion_tokens"] = "bigint default 0",
        ["cached_tokens"] = "bigint default 0",
        ["cache_creation_tokens"] = "bigint default 0",
        ["call_count"] = "bigint default 0",
        ["cost"] = "double default 0",
        "UNIQUE INDEX `user_provider_model` (`user_id`, `provider`, `model`)",
    },
    -- Per upstream LLM API call (and turn markers) for agent lifetime stats.
    -- Detail log only — tip/API reads agent_usage_summary (O(1)), not SUM(detail).
    -- Workspace agent uses reserved slug "__workspace_agent__" (not a real site).
    ["agent_token_usage"] = {
        ["user_id"] = "bigint not null",
        ["slug"] = "varchar(128) not null",
        ["provider"] = "varchar(128) default ''",
        ["model"] = "varchar(128) default ''",
        ["prompt_tokens"] = "bigint default 0",
        ["completion_tokens"] = "bigint default 0",
        ["cached_tokens"] = "bigint default 0",
        ["cache_creation_tokens"] = "bigint default 0",
        ["function_calls"] = "bigint default 0",
        ["turns"] = "bigint default 0",
        ["created_at"] = "bigint default 0",
        "INDEX `user_slug` (`user_id`, `slug`)",
        "INDEX `user_slug_created` (`user_id`, `slug`, `created_at`)",
    },
    -- Lifetime totals per (user_id, slug). Updated on each detail flush (O(1) tip read).
    ["agent_usage_summary"] = {
        ["user_id"] = "bigint not null",
        ["slug"] = "varchar(128) not null",
        ["prompt_tokens"] = "bigint default 0",
        ["completion_tokens"] = "bigint default 0",
        ["cached_tokens"] = "bigint default 0",
        ["cache_creation_tokens"] = "bigint default 0",
        ["function_calls"] = "bigint default 0",
        ["turns"] = "bigint default 0",
        ["call_count"] = "bigint default 0",
        ["updated_at"] = "bigint default 0",
        "UNIQUE INDEX `user_slug` (`user_id`, `slug`)",
    },
    ["site"] = {
        ["name"] = "varchar(255) not null",
        ["slug"] = "varchar(128) not null",
        ["user_id"] = "bigint not null default 0",
        ["sort_order"] = "bigint default 0",
        -- ordinary site: "" / "local"; remote proxy entry: "proxy" (no real DOCROOT)
        ["kind"] = "varchar(32) default ''",
        ["config"] = "text default '{}'",
        ["created_at"] = "bigint default 0",
        ["updated_at"] = "bigint default 0",
        "UNIQUE INDEX `user_slug` (`user_id`, `slug`)",
    },
    -- Durable remote-hands binding (after successful bind/poll). Pending codes are in-memory only.
    ["remote_binding"] = {
        ["user_id"] = "bigint not null",                 -- remote owner
        ["remote_slug"] = "varchar(128) not null",
        ["local_slug"] = "varchar(128) not null",        -- client-declared ordinary site
        ["token_hash"] = "varchar(128) not null",
        ["status"] = "varchar(32) default 'active'",     -- active | deactivated
        ["online"] = "tinyint default 0",
        ["last_seen_at"] = "bigint default 0",
        ["proxy_request_count"] = "bigint default 0",
        ["client_info"] = "text default ''",
        ["created_at"] = "bigint default 0",
        ["unbound_at"] = "bigint default 0",
        "UNIQUE INDEX `remote_slug` (`remote_slug`)",
        "INDEX `user_id` (`user_id`)",
        "INDEX `token_hash` (`token_hash`)",
    },
    ["api_token"] = {
        ["user_id"] = "bigint not null",
        ["token"] = "varchar(64) not null",
        ["name"] = "varchar(128) default ''",
        ["permissions"] = "text default ''",
        ["created_at"] = "bigint default 0",
        "UNIQUE INDEX `token` (`token`)",
        "INDEX `user_id` (`user_id`)",
    },
    ["user"] = {
        ["username"] = "varchar(128) not null",
        ["password_hash"] = "varchar(255) not null",
        ["display_name"] = "varchar(255) default ''",
        ["role"] = "varchar(32) default 'user'",
        ["disabled"] = "tinyint default 0",
        ["identity_uuid"] = "varchar(64) default ''",
        ["config"] = "text default '{}'",
        ["instruction_count"] = "bigint default 0",
        ["created_at"] = "bigint default 0",
        "UNIQUE INDEX `username` (`username`)",
    },
    ["slug_instruction_usage"] = {
        ["user_id"] = "bigint not null",
        ["slug"] = "varchar(128) not null",
        ["instruction_count"] = "bigint default 0",
        "UNIQUE INDEX `user_slug` (`user_id`, `slug`)",
    },
    -- IM channel accounts (per-user). credential holds bot token / ilink token (never list full to client).
    -- credential_ref reserved for future external secret store; M0 stores inline in credential.
    ["im_account"] = {
        ["user_id"] = "bigint not null",
        ["channel"] = "varchar(32) not null",           -- telegram | weixin | fake | ...
        -- Keep indexed varchars short: MariaDB MyISAM index max is 1000 bytes
        -- (utf8 3B/char). channel+account_id+peer_id composites must fit.
        ["account_id"] = "varchar(128) not null",       -- stable id within channel
        ["display_name"] = "varchar(255) default ''",
        ["credential"] = "text default ''",             -- secret; redact in APIs/logs
        ["credential_ref"] = "varchar(255) default ''",
        ["config_json"] = "text default '{}'",          -- non-secret JSON (base_url, webhook secret id, …)
        ["status"] = "varchar(32) default 'active'",    -- active | disabled | need_reauth
        ["created_at"] = "bigint default 0",
        ["updated_at"] = "bigint default 0",
        "UNIQUE INDEX `user_channel_account` (`user_id`, `channel`, `account_id`)",
        "INDEX `user_id` (`user_id`)",
        "INDEX `channel_account` (`channel`, `account_id`)",
    },
    -- Admin-managed external service connections. P0 supports SSH password auth.
    ["service_connection"] = {
        ["name"] = "varchar(128) not null",
        ["type"] = "varchar(32) not null",
        ["enabled"] = "tinyint default 1",
        ["host"] = "varchar(255) not null",
        ["port"] = "bigint default 22",
        ["username"] = "varchar(128) default ''",
        ["auth_type"] = "varchar(32) default 'password'",
        ["password"] = "text default ''",
        ["identity_file"] = "varchar(4096) default ''",
        ["passphrase"] = "text default ''",
        ["legacy_ssh_algorithms"] = "varchar(16) default 'default'",
        ["known_hosts"] = "text default ''",
        ["strict_host_key_checking"] = "varchar(16) default 'accept-new'",
        ["allowed_slugs_json"] = "text default '[]'",
        ["created_by"] = "bigint default 0",
        ["created_at"] = "bigint default 0",
        ["updated_at"] = "bigint default 0",
        ["last_tested_at"] = "bigint default 0",
        ["last_test_status"] = "varchar(32) default ''",
        "UNIQUE INDEX `service_connection_name` (`name`)",
        "INDEX `service_connection_type` (`type`)",
    },
    -- IM peer binding: which LUAN user owns (channel, account_id, peer_id).
    -- App enforces at most one active row per (channel, account_id, peer_id).
    ["im_binding"] = {
        ["user_id"] = "bigint not null",
        ["channel"] = "varchar(32) not null",
        ["account_id"] = "varchar(128) not null",
        ["peer_id"] = "varchar(128) not null",          -- telegram chat_id | *@im.wechat | …
        ["status"] = "varchar(32) default 'active'",    -- pending | active | revoked
        ["display_name"] = "varchar(255) default ''",
        -- meta_json may include last_im_session = { channel, account_id, peer_id, raw_ref, updated_at }
        -- for sticky WA tools after restart (context_token etc.). Account token stays on im_account.
        ["meta_json"] = "text default '{}'",
        ["created_at"] = "bigint default 0",
        ["updated_at"] = "bigint default 0",
        "INDEX `user_id` (`user_id`)",
        "INDEX `channel_account_peer` (`channel`, `account_id`, `peer_id`)",
        "INDEX `lookup_active` (`channel`, `account_id`, `peer_id`, `status`)",
    },
    -- Inbound dedupe. TTL cleanup in M5 (created_at).
    ["im_idempotency"] = {
        ["channel"] = "varchar(32) not null",
        ["account_id"] = "varchar(128) not null",
        ["message_id"] = "varchar(128) not null",
        ["user_id"] = "bigint default 0",
        ["created_at"] = "bigint default 0",
        "UNIQUE INDEX `chan_acct_msg` (`channel`, `account_id`, `message_id`)",
        "INDEX `created_at` (`created_at`)",
    },
}
