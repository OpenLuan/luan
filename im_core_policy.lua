-- im_core_policy.lua: turn source, tool isolation, im_send_* schemas/execute, policy get/set.
-- Installed onto im_core facade via install(M, S). Shared RAM lives on S.

local json = require "fan.json"

local P = {}

function P.install(M, S)
    local function now()
        return S.now()
    end

    local function note_turn_delivered(user_id)
        user_id = tonumber(user_id)
        if not user_id then return end
        S.turn_delivered_visible[user_id] = (S.turn_delivered_visible[user_id] or 0) + 1
    end

    --- Collapse whitespace / trim so near-identical model retries share one fingerprint.
    local function normalize_im_text(s)
        if type(s) ~= "string" then return "" end
        s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
        s = s:gsub("^%s+", ""):gsub("%s+$", "")
        s = s:gsub("[ \t]+", " ")
        s = s:gsub("\n[ \t]+", "\n"):gsub("[ \t]+\n", "\n")
        s = s:gsub("\n%s*\n%s*\n+", "\n\n")
        return s
    end

    --- Stable fingerprint for one im_send_* call (exact/near-duplicate detection within a turn).
    local function im_send_fingerprint(name, args)
        args = type(args) == "table" and args or {}
        local parts = { tostring(name or "") }
        if name == "im_send_text" then
            parts[#parts + 1] = normalize_im_text(args.text or args.message or "")
        elseif name == "im_send_typing" then
            local active = args.active
            if active == nil then active = true end
            parts[#parts + 1] = active and "1" or "0"
        else
            -- Full path after resolve_media_path so .shared vs absolute aliases match;
            -- do not use basename only (different dirs can share a filename).
            parts[#parts + 1] = tostring(args.path or "")
            parts[#parts + 1] = tostring(args.url or "")
            -- b64 can be huge; length + short prefix is enough for same-payload retries.
            local b64 = args.data_base64
            if type(b64) == "string" and b64 ~= "" then
                parts[#parts + 1] = "b64:" .. tostring(#b64) .. ":" .. b64:sub(1, 64)
            else
                parts[#parts + 1] = "b64:"
            end
            parts[#parts + 1] = normalize_im_text(args.caption or "")
            parts[#parts + 1] = tostring(args.file_name or "")
            parts[#parts + 1] = tostring(args.mime or "")
        end
        return table.concat(parts, "\0")
    end

    local function already_sent_this_turn(user_id, fp)
        user_id = tonumber(user_id)
        if not user_id or type(fp) ~= "string" or fp == "" then return false end
        local map = S.turn_send_fps[user_id]
        return type(map) == "table" and map[fp] == true
    end

    local function mark_sent_this_turn(user_id, fp)
        user_id = tonumber(user_id)
        if not user_id or type(fp) ~= "string" or fp == "" then return end
        local map = S.turn_send_fps[user_id]
        if type(map) ~= "table" then
            map = {}
            S.turn_send_fps[user_id] = map
        end
        map[fp] = true
    end

    local function visible_send_count(user_id)
        user_id = tonumber(user_id)
        if not user_id then return 0 end
        return S.turn_delivered_visible[user_id] or 0
    end

    local function at_visible_send_cap(user_id)
        return visible_send_count(user_id) >= S.MAX_VISIBLE_IM_SENDS_PER_TURN
    end

    local function tool_function_name(t)
        if type(t) ~= "table" then return nil end
        local fn = t["function"] or t
        if type(fn) == "table" and type(fn.name) == "string" then
            return fn.name
        end
        return nil
    end

    local function is_canvas_or_widget_tool(name)
        return type(name) == "string" and S.IM_EXCLUDED_WA_TOOLS[name] == true
    end

    local function props_object(map)
        local o = json.object()
        if type(map) == "table" then
            for k, v in pairs(map) do
                o[k] = v
            end
        end
        return o
    end

    --- Channel capability matrix for agent prompt + tool gating.
    function M.channel_capabilities(channel)
        channel = tostring(channel or "")
        if channel == "weixin" then
            return {
                channel = "weixin",
                label = "WeChat (iLink)",
                text = true,
                image = true,
                voice = true,
                file = true,
                video = true,
                typing = true,
                thinking_ui = false,
                recall = false,
                stream_edit = false,
                note = "Outbound media uses iLink CDN (AES-128-ECB). Voice is typically SILK. Prefer im_send_* tools for user-visible replies.",
            }
        elseif channel == "telegram" then
            return {
                channel = "telegram",
                label = "Telegram",
                text = true,
                image = true,
                voice = true,
                file = true,
                video = true,
                typing = true,
                thinking_ui = false,
                recall = false,
                stream_edit = false,
                note = "Outbound: sendMessage + sendPhoto/Document/Video/Voice (path, data_base64, or https url). Prefer im_send_* for user-visible replies.",
            }
        else
            return {
                channel = channel,
                label = channel,
                text = true,
                image = false,
                voice = false,
                file = false,
                video = false,
                typing = false,
                thinking_ui = false,
                recall = false,
                stream_edit = false,
                note = "Generic IM channel; text only unless adapter documents more.",
            }
        end
    end

    --- True when thread_id is an IM peer fork (stable id prefix "im_").
    function M.is_im_thread_id(thread_id)
        return type(thread_id) == "string" and thread_id:match("^im_") ~= nil
    end

    --- Record origin for status/debug only (does NOT select tools).
    -- source: "im" | "web"
    function M.set_turn_source(user_id, source)
        user_id = tonumber(user_id)
        if not user_id then return end
        if source ~= "im" and source ~= "web" then return end
        S.last_turn_source[user_id] = source
        local sticky = S.last_im_session[user_id]
        if type(sticky) == "table" then
            sticky.turn_source = source
            sticky.updated_at = now()
            sticky.user_id = user_id
            if type(S.persist_sticky_to_binding) == "function" then
                S.persist_sticky_to_binding(sticky)
            end
        end
    end

    function M.get_turn_source(user_id)
        user_id = tonumber(user_id)
        if not user_id then return nil end
        local s = S.last_turn_source[user_id]
        if s == "im" or s == "web" then return s end
        local sticky = S.last_im_session[user_id]
        if type(sticky) == "table" and (sticky.turn_source == "im" or sticky.turn_source == "web") then
            S.last_turn_source[user_id] = sticky.turn_source
            return sticky.turn_source
        end
        return nil
    end

    --- Resolve peer ctx for a thread (thread-scoped first, then sticky/active).
    local function resolve_thread_ctx(user_id, tid)
        if type(tid) == "string" and tid ~= "" and type(M.context_for_thread) == "function" then
            local ctx = M.context_for_thread(user_id, tid)
            if ctx then return ctx end
        end
        return M.get_active_context(user_id)
    end

    local function resolve_turn_thread_id(user_id, opts)
        opts = type(opts) == "table" and opts or {}
        local tid = opts.thread_id
        if type(tid) == "string" and tid ~= "" then return tid end
        local ctx0 = S.active_ctx[tonumber(user_id) or -1]
        if type(ctx0) == "table" and type(ctx0.thread_id) == "string" then
            return ctx0.thread_id
        end
        return nil
    end

    --- True if system text already has the IM capability section.
    function M.system_has_im_block(sys)
        return type(sys) == "string" and sys:find("Active IM session", 1, true) ~= nil
    end

    --- Append im_capability_prompt once for IM forks. Ensures turn context.
    -- Returns new_sys, block (block may be "" when non-IM / already present / empty).
    function M.append_im_capability(sys, user_id, thread_id)
        if type(sys) ~= "string" then sys = "" end
        if not M.is_im_thread_id(thread_id) then return sys, "" end
        if M.system_has_im_block(sys) then return sys, "" end
        if type(M.ensure_turn_context) == "function" then
            pcall(M.ensure_turn_context, user_id, thread_id)
        end
        local block = M.im_capability_prompt(user_id, { thread_id = thread_id })
        if type(block) ~= "string" or block == "" then return sys, "" end
        return sys .. block, block
    end

    --- Build tools for this turn from **thread kind** (not last_turn_source).
    -- IM fork: non-canvas base tools + im_send_*; non-IM: base only, never im_send_*.
    -- Returns tools_array, profile ("im"|"web").
    function M.build_turn_tools(user_id, wa_tools, opts)
        local tid = resolve_turn_thread_id(user_id, opts)
        local out = json.array()
        if not M.is_im_thread_id(tid) then
            if type(wa_tools) == "table" then
                for _, t in ipairs(wa_tools) do
                    table.insert(out, t)
                end
            end
            return out, "web"
        end
        if type(wa_tools) == "table" then
            for _, t in ipairs(wa_tools) do
                local name = tool_function_name(t)
                if name and not is_canvas_or_widget_tool(name) then
                    table.insert(out, t)
                end
            end
        end
        local ctx = resolve_thread_ctx(user_id, tid)
        for _, t in ipairs(M.im_tool_schemas(ctx and ctx.channel, ctx and ctx.capabilities) or {}) do
            table.insert(out, t)
        end
        return out, "im"
    end

    --- Prompt block on IM forks (thread_id or active_ctx), not last_turn_source.
    function M.im_capability_prompt(user_id, opts)
        local tid = resolve_turn_thread_id(user_id, opts)
        local ctx = resolve_thread_ctx(user_id, tid)
        if type(tid) ~= "string" or tid == "" then
            tid = ctx and ctx.thread_id or nil
        end
        if not M.is_im_thread_id(tid) then
            return ""
        end
        local function minimal_im_block(reason)
            return table.concat({
                "",
                "## Active IM session (IMPORTANT)",
                "This conversation is an IM peer fork (stable thread). Use im_send_* for user-visible replies.",
                "Canvas / widget / webview tools are **NOT** available on IM forks.",
                "- thread_id: " .. tostring(tid),
                "- peer context: " .. tostring(reason or "unresolved"),
                "im_send_* may return a tool error until peer context is available.",
            }, "\n")
        end
        if not ctx then
            return minimal_im_block("no binding / sticky for this fork")
        end
        -- Wrong sticky peer for this tab → still emit a minimal block so tools stay documented.
        if type(ctx.thread_id) == "string" and ctx.thread_id ~= "" and ctx.thread_id ~= tid then
            return minimal_im_block("binding missing or sticky mismatch")
        end
        local cap = ctx.capabilities or M.channel_capabilities(ctx.channel)
        local tool_names = {}
        for _, t in ipairs(M.im_tool_schemas(ctx.channel, cap) or {}) do
            local fn = t["function"] or t
            if type(fn) == "table" and type(fn.name) == "string" then
                table.insert(tool_names, fn.name)
            end
        end
        local sticky_note = ctx.sticky
            and "This turn continues a recent IM session (e.g. task_notification after dispatch). Deliver results to the peer with im_send_*."
            or "This conversation is an IM peer fork (stable thread). Messages may arrive from the channel or from the web UI on this tab — always use im_send_* for user-visible replies."
        local lines = {
            "",
            "## Active IM session (IMPORTANT)",
            sticky_note,
            "This IM fork keeps most agent tools (sites, dispatch, files, shared, memory) **plus** im_send_*.",
            "Canvas / widget / webview tools are **NOT** available on IM forks.",
            "You MUST deliver user-visible replies on IM with im_send_* — not only final assistant text.",
            "When a [task_notification] gives a path under `.shared/...`, call **im_send_image** (or file/video) with that path immediately.",
            "- channel: " .. tostring(cap.channel or ctx.channel),
            "- account_id: " .. tostring(ctx.account_id),
            "- peer_id: " .. tostring(ctx.peer_id),
            "- thread_id: " .. tostring(tid),
            "- target_slug: " .. tostring(ctx.target_slug or S.policy.default_target_slug or "__workspace_agent__"),
            "- sticky_session: " .. tostring(not not ctx.sticky),
            "",
            "### Channel capabilities",
            "- text: " .. tostring(not not cap.text),
            "- image: " .. tostring(not not cap.image),
            "- voice: " .. tostring(not not cap.voice),
            "- file: " .. tostring(not not cap.file),
            "- video: " .. tostring(not not cap.video),
            "- typing indicator: " .. tostring(not not cap.typing),
            "- thinking UI / stream edit / recall: not available on IM",
            "",
            "### IM deliver tools (also in the tools array)",
            table.concat(tool_names, ", "),
            "",
            "### How to reply on IM",
            "1. Text → **im_send_text** `{text=...}`",
            "2. Image → **im_send_image** with **path** (preferred), or data_base64, or url.",
            "   Example: im_send_image({path=\".im_media/telegram/….jpg\", caption=\"...\"})",
            "   Paths are **relative to this target_slug sandbox** (WA root or site dir). No host absolute paths.",
            "   Shared files: path=\".shared/beauty.jpg\" (user/WA shared tree).",
            "3. Voice/file/video → **im_send_voice** / **im_send_file** / **im_send_video** when capability is true.",
            "4. **im_send_typing** optional while working.",
            "Inbound media lines look like `[IM image path=.im_media/… mime=... size=... vision=inline?]`.",
            "Always prefer the given **path** when re-sending; vision inline is only for seeing the image.",
            "Call each distinct im_send_* **once** this turn. Do not re-send the same text/image across tool iterations;",
            "identical / near-identical payloads are dropped server-side (ok+duplicate).",
            "Hard cap: at most " .. tostring(S.MAX_VISIBLE_IM_SENDS_PER_TURN)
                .. " successful user-visible im_send_* this turn — plan bubbles, then stop.",
            "After a successful im_send_*: do **not** call the same tool again for confirmation;",
            "assistant final text is **not** re-delivered (fallback suppressed).",
            "Prefer tools for media / multi-bubble. Do not assume the user can see web widgets or canvas.",
            "Outbound always goes to the active peer (channel+peer from this session) — not broadcast to all IM bindings.",
        }
        if type(cap.note) == "string" and cap.note ~= "" then
            table.insert(lines, "- note: " .. cap.note)
        end
        return table.concat(lines, "\n")
    end

    --- OpenAI-style tool schemas for IM deliver (merged with non-canvas WA tools on IM turns).
    -- channel_or_cap: channel string, capabilities table, or nil (= all text/media tools).
    -- When channel is known, only tools allowed by channel_capabilities() are included.
    function M.im_tool_schemas(channel_or_cap, cap_override)
        local cap = cap_override
        if type(cap) ~= "table" then
            if type(channel_or_cap) == "table" and channel_or_cap.channel then
                cap = channel_or_cap
            else
                cap = M.channel_capabilities(channel_or_cap)
            end
        end
        -- Unknown/empty channel → expose full set (caller may filter later).
        if not channel_or_cap and not cap_override then
            cap = {
                text = true, image = true, voice = true, file = true, video = true, typing = true,
            }
        end

        local tools = json.array()
        local function add(name, desc, props, required)
            local req = json.array()
            if type(required) == "table" then
                for _, r in ipairs(required) do
                    table.insert(req, r)
                end
            end
            table.insert(tools, {
                type = "function",
                ["function"] = {
                    name = name,
                    description = desc,
                    parameters = {
                        type = "object",
                        properties = props_object(props),
                        required = req,
                    },
                },
            })
        end

        if cap.text ~= false then
            add("im_send_text",
                "IM: send plain text to the active peer ONCE per distinct message. Do NOT retry the same/near-same text this turn (server returns ok+duplicate and drops). Cap ~"
                    .. tostring(S.MAX_VISIBLE_IM_SENDS_PER_TURN)
                    .. " visible sends/turn. Prefer one clear bubble.",
                { text = { type = "string", description = "Message text" } },
                { "text" })
        end
        if cap.image then
            add("im_send_image",
                "IM: send an IMAGE once to the active peer (WeChat CDN / Telegram sendPhoto). REQUIRED: path, data_base64, or url. Prefer path from inbound `[IM image path=.im_media/…]` or `.shared/filename.jpg` (slug-relative). Do NOT re-send the same image this turn (duplicates dropped; visible-send cap applies).",
                {
                    path = {
                        type = "string",
                        description = "Path under target_slug sandbox (e.g. `.im_media/telegram/…`, `.shared/…`). Leading `/` = sandbox root unless root+SANDBOX_UNRESTRICTED (then host absolute)",
                    },
                    data_base64 = { type = "string", description = "Raw or data-URL base64 image bytes" },
                    url = { type = "string", description = "http(s) URL (Telegram may fetch directly; WeChat downloads first)" },
                    caption = { type = "string", description = "Optional caption (Telegram) or text bubble before image (WeChat)" },
                    mime = { type = "string", description = "Optional mime e.g. image/jpeg" },
                },
                nil)
        end
        if cap.voice then
            add("im_send_voice",
                "IM: send a voice clip (WeChat: SILK preferred; Telegram: sendVoice/OGG). Provide path, data_base64, or url.",
                {
                    data_base64 = { type = "string" },
                    path = { type = "string" },
                    url = { type = "string" },
                    caption = { type = "string" },
                    playtime_ms = { type = "number", description = "Duration in ms if known" },
                    encode_type = { type = "number", description = "WeChat encode_type (6=silk default)" },
                },
                nil)
        end
        if cap.file then
            add("im_send_file",
                "IM: send a file attachment. Provide path/data_base64/url plus file_name.",
                {
                    data_base64 = { type = "string" },
                    path = { type = "string" },
                    url = { type = "string" },
                    file_name = { type = "string", description = "Filename shown to the user" },
                    caption = { type = "string" },
                },
                nil)
        end
        if cap.video then
            add("im_send_video",
                "IM: send a video (WeChat CDN / Telegram sendVideo). Provide path, data_base64, or url.",
                {
                    data_base64 = { type = "string" },
                    path = { type = "string" },
                    url = { type = "string" },
                    caption = { type = "string" },
                    play_length = { type = "number", description = "Seconds if known" },
                },
                nil)
        end
        if cap.typing then
            add("im_send_typing",
                "IM: show or clear typing indicator on the active peer (best-effort).",
                {
                    active = { type = "boolean", description = "true=typing, false=cancel (default true)" },
                },
                nil)
        end
        return tools
    end

    --- workspace_base for IM target_slug (WA → workspaces/{uid}; site → …/{uid}/{slug}).
    function M.im_workspace_base(user_id, target_slug)
        user_id = tonumber(user_id)
        local slug = target_slug
        if type(slug) ~= "string" or slug == "" then
            slug = (type(M.default_target_slug) == "function" and M.default_target_slug())
                or (S.policy and S.policy.default_target_slug)
                or "__workspace_agent__"
        end
        local ok, agent_tools = pcall(require, "agent_tools")
        if ok and type(agent_tools) == "table" and type(agent_tools.workspace_base) == "function" then
            return agent_tools.workspace_base(user_id, slug), slug
        end
        local root = (documentRoot or "") .. "workspaces"
        if slug == "__workspace_agent__" then
            return root .. "/" .. tostring(user_id or 0), slug
        end
        return root .. "/" .. tostring(user_id or 0) .. "/" .. slug, slug
    end

    --- Absolute dir for inbound media: {workspace_base}/.im_media/{channel}/
    -- @return abs_dir, rel_dir (".im_media/channel"), base
    function M.im_media_dir(user_id, target_slug, channel)
        local base, slug = M.im_workspace_base(user_id, target_slug)
        channel = tostring(channel or "unknown"):gsub("[^%w_%-]", "_")
        if channel == "" then channel = "unknown" end
        local rel = ".im_media/" .. channel
        return base .. "/" .. rel, rel, base, slug
    end

    --- Resolve media path for im_send_* — same rules as agent_tools resolve_tool_path:
    --   root + SANDBOX_UNRESTRICTED: leading "/" = host absolute path
    --   otherwise: leading "/" is stripped; path is under target_slug sandbox root
    -- opts.target_slug optional; else active_ctx / default WA.
    -- .shared/* always under WA/user root (cross-site shared tree).
    -- @return abs_path or nil, err
    function M.resolve_media_path(user_id, path, opts)
        if type(path) ~= "string" or path == "" then
            return nil, "path required"
        end
        user_id = tonumber(user_id)
        opts = type(opts) == "table" and opts or {}
        local ctx = type(M.get_active_context) == "function" and M.get_active_context(user_id) or nil
        local target_slug = opts.target_slug
            or (ctx and ctx.target_slug)
            or (type(M.default_target_slug) == "function" and M.default_target_slug())
            or "__workspace_agent__"
        local base = select(1, M.im_workspace_base(user_id, target_slug))
        local wa_base = select(1, M.im_workspace_base(user_id, "__workspace_agent__"))
        local p = path:gsub("^%./", "")

        local unrestricted = false
        if opts.unrestricted ~= nil then
            unrestricted = not not opts.unrestricted
        else
            pcall(function()
                local at = require "agent_tools"
                if type(at.user_is_root_unrestricted) == "function" then
                    unrestricted = not not at.user_is_root_unrestricted(user_id, target_slug, "files")
                end
            end)
        end

        -- Match resolve_tool_path unrestricted: host absolute as-is.
        if unrestricted and p:sub(1, 1) == "/" then
            return p
        end

        -- Restricted (and unrestricted relative): "/" means sandbox root, not host FS.
        if p:sub(1, 1) == "/" then
            p = p:sub(2)
        end
        if p == "" then
            return base
        end

        -- User-level shared tree lives on WA base (workspaces/{uid}/.shared).
        if p:sub(1, 7) == "shared/" then
            p = "." .. p
        end
        if p:sub(1, 8) == ".shared/" or p == ".shared" then
            local fs = require "fs_utils"
            if p ~= ".shared" and not fs.safe_path(p) then
                return nil, "invalid path"
            end
            return wa_base .. "/" .. p
        end

        local fs = require "fs_utils"
        if not fs.safe_path(p) then
            return nil, "invalid path"
        end
        return base .. "/" .. p
    end

    local function deliver_for_user(user_id, patch)
        local ctx = M.get_active_context(user_id)
        if not ctx then return nil, "no active IM context for this turn" end
        local outbound = {
            channel = ctx.channel,
            account_id = ctx.account_id,
            peer_id = ctx.peer_id,
            raw_ref = ctx.raw_ref,
            kind = patch.kind or "final",
            text = patch.text or "",
            media_kind = patch.media_kind,
            media = patch.media,
            file_name = patch.file_name,
            playtime_ms = patch.playtime_ms,
            play_length = patch.play_length,
            encode_type = patch.encode_type,
            caption = patch.caption,
        }
        return M.deliver(outbound)
    end

    --- Execute im_send_* tool; returns JSON string for tool result.
    -- opts.thread_id optional: prefer peer for that IM fork (Web tab / multi-peer).
    function M.execute_im_tool(user_id, name, args, opts)
        args = type(args) == "table" and args or {}
        opts = type(opts) == "table" and opts or {}
        user_id = tonumber(user_id)
        if not user_id then
            return json.encode({ ok = false, error = "user_id required" })
        end
        local tid = opts.thread_id
        local ctx = (type(tid) == "string" and tid ~= "" and type(M.ensure_turn_context) == "function")
            and M.ensure_turn_context(user_id, tid)
            or resolve_thread_ctx(user_id, tid)
        if not ctx then
            return json.encode({
                ok = false,
                error = "no IM peer context for this thread (bind peer or open the matching IM fork)",
            })
        end
        local cap = ctx.capabilities or M.channel_capabilities(ctx.channel)

        local function need(flag, label)
            if not cap[flag] then
                return json.encode({ ok = false, error = label .. " not supported on channel " .. tostring(ctx.channel) })
            end
            return nil
        end

        -- Payload dedupe within this WA turn (model often retries im_send_* across iterations).
        local fp = im_send_fingerprint(name, args)
        if name ~= "im_send_typing" and already_sent_this_turn(user_id, fp) then
            print(string.format(
                "[im_core] skip duplicate %s peer=%s (same payload already sent this turn)",
                name, tostring(ctx.peer_id)))
            return json.encode({
                ok = true,
                skipped = true,
                duplicate = true,
                delivered_n = visible_send_count(user_id),
                note = "already delivered this turn; do not retry; stop calling im_send_* for this content",
                error = "identical " .. name .. " already delivered this turn; do not retry the same content",
            })
        end
        if name ~= "im_send_typing" and at_visible_send_cap(user_id) then
            print(string.format(
                "[im_core] skip cap %s peer=%s n=%d max=%d",
                name, tostring(ctx.peer_id), visible_send_count(user_id), S.MAX_VISIBLE_IM_SENDS_PER_TURN))
            return json.encode({
                ok = false,
                skipped = true,
                capped = true,
                delivered_n = visible_send_count(user_id),
                max = S.MAX_VISIBLE_IM_SENDS_PER_TURN,
                error = "visible im_send_* cap reached this turn ("
                    .. tostring(S.MAX_VISIBLE_IM_SENDS_PER_TURN)
                    .. "); stop sending and finish the turn",
            })
        end

        if name == "im_send_text" then
            local deny = need("text", "text")
            if deny then return deny end
            local text = args.text or args.message or ""
            if type(text) ~= "string" or text == "" then
                return json.encode({ ok = false, error = "text required" })
            end
            local res, err = deliver_for_user(user_id, { kind = "final", text = text, media_kind = "text" })
            if not res then return json.encode({ ok = false, error = tostring(err or "send failed") }) end
            if type(res) == "table" and res.ok ~= false and not res.skipped then
                note_turn_delivered(user_id)
                mark_sent_this_turn(user_id, fp)
                return json.encode({
                    ok = true,
                    result = res,
                    delivered_n = visible_send_count(user_id),
                    note = "delivered; do not re-send the same text this turn",
                })
            end
            return json.encode({ ok = not not (type(res) == "table" and res.ok), result = res })
        end

        if name == "im_send_typing" then
            local active = args.active
            if active == nil then active = true end
            local kind = active and "typing" or "typing_cancel"
            if not active then
                M.stop_typing_keepalive(user_id)
            end
            local res, err = deliver_for_user(user_id, { kind = kind, text = "" })
            if not res then return json.encode({ ok = false, error = tostring(err or "typing failed") }) end
            if active and type(res) == "table" and res.ok ~= false and not res.skipped then
                local ctx2 = M.get_active_context(user_id)
                if ctx2 then
                    M.start_typing_keepalive(user_id, {
                        channel = ctx2.channel,
                        account_id = ctx2.account_id,
                        peer_id = ctx2.peer_id,
                        raw_ref = ctx2.raw_ref,
                    })
                end
            end
            return json.encode({ ok = true, result = res })
        end

        local media_map = {
            im_send_image = { flag = "image", kind = "image", upload = "image" },
            im_send_voice = { flag = "voice", kind = "voice", upload = "voice" },
            im_send_file = { flag = "file", kind = "file", upload = "file" },
            im_send_video = { flag = "video", kind = "video", upload = "video" },
        }
        local spec = media_map[name]
        if not spec then
            return json.encode({ ok = false, error = "unknown im tool: " .. tostring(name) })
        end
        local deny = need(spec.flag, spec.kind)
        if deny then return deny end

        local path = args.path
        if type(path) == "string" and path ~= "" then
            local resolved, rerr = M.resolve_media_path(user_id, path, {
                target_slug = ctx.target_slug,
            })
            if not resolved then
                return json.encode({
                    ok = false,
                    error = tostring(rerr or "invalid media path (slug sandbox only)"),
                })
            end
            if resolved ~= path then
                print(string.format("[im_core] resolve path %q → %q", path, resolved))
            end
            path = resolved
            -- Fallback: if resolved file does not exist and original path doesn't start
            -- with "static/", try prepending "static/" and re-resolve.
            local lfs = require "lfs"
            if lfs.attributes(path, "mode") ~= "file" then
                local raw = (args.path or ""):gsub("^%./", "")
                if raw:sub(1, 1) == "/" then raw = raw:sub(2) end
                if raw:sub(1, 7) ~= "static/" then
                    -- Try 1: static/ prefix within current target_slug workspace
                    local static_path = "static/" .. raw
                    local alt, _ = M.resolve_media_path(user_id, static_path, {
                        target_slug = ctx.target_slug,
                    })
                    if alt and lfs.attributes(alt, "mode") == "file" then
                        print(string.format("[im_core] path fallback %q not found, using static/ → %q", path, alt))
                        path = alt
                    else
                        -- Try 2: path looks like /{slug}/rest... → resolve as static/rest in that slug
                        local seg, rest = raw:match("^([^/]+)/(.+)$")
                        if seg and rest then
                            local slug_static = "static/" .. rest
                            local alt2, _ = M.resolve_media_path(user_id, slug_static, {
                                target_slug = seg,
                            })
                            if alt2 and lfs.attributes(alt2, "mode") == "file" then
                                print(string.format("[im_core] path fallback %q → slug=%s static/%s → %q", args.path, seg, rest, alt2))
                                path = alt2
                            end
                        end
                    end
                end
            end
            -- Recompute fingerprint with resolved path so absolute/relative aliases still dedupe.
            local args2 = {}
            for k, v in pairs(args) do args2[k] = v end
            args2.path = path
            fp = im_send_fingerprint(name, args2)
            if already_sent_this_turn(user_id, fp) then
                print(string.format(
                    "[im_core] skip duplicate %s peer=%s path=%s (same payload this turn)",
                    name, tostring(ctx.peer_id), tostring(path)))
                return json.encode({
                    ok = true,
                    skipped = true,
                    duplicate = true,
                    delivered_n = visible_send_count(user_id),
                    note = "already delivered this turn; do not retry; stop calling im_send_* for this content",
                    error = "identical " .. name .. " already delivered this turn; do not retry the same content",
                })
            end
            -- Cap already checked at entry; count cannot rise between entry and here.
        end
        if (type(path) ~= "string" or path == "")
            and (type(args.data_base64) ~= "string" or args.data_base64 == "")
            and (type(args.url) ~= "string" or args.url == "") then
            return json.encode({
                ok = false,
                error = "provide path, data_base64, or url (e.g. path from [IM image path=...] or .shared/file.jpg)",
            })
        end

        print(string.format(
            "[im_core] execute %s channel=%s peer=%s path=%s has_b64=%s has_url=%s",
            name, tostring(ctx.channel), tostring(ctx.peer_id),
            tostring(path),
            tostring(type(args.data_base64) == "string" and args.data_base64 ~= ""),
            tostring(type(args.url) == "string" and args.url ~= "")))

        local res, err = deliver_for_user(user_id, {
            kind = "final",
            text = args.caption or "",
            media_kind = spec.kind,
            media = {
                data_base64 = args.data_base64,
                path = path,
                url = args.url,
                mime = args.mime,
            },
            file_name = args.file_name,
            playtime_ms = args.playtime_ms,
            play_length = args.play_length,
            encode_type = args.encode_type,
            caption = args.caption,
        })
        if not res then
            print("[im_core] " .. name .. " deliver failed: " .. tostring(err))
            return json.encode({ ok = false, error = tostring(err or "send failed") })
        end
        if type(res) == "table" and res.ok ~= false and not res.skipped then
            note_turn_delivered(user_id)
            mark_sent_this_turn(user_id, fp)
            print("[im_core] " .. name .. " deliver ok=" .. tostring(res.ok)
                .. " n=" .. tostring(visible_send_count(user_id)))
            return json.encode({
                ok = true,
                result = res,
                delivered_n = visible_send_count(user_id),
                note = "delivered; do not re-send the same media this turn",
            })
        end
        print("[im_core] " .. name .. " deliver ok=" .. tostring(res.ok) .. " err=" .. tostring(res.error))
        return json.encode({ ok = not not res.ok, result = res, error = res.error })
    end

    function M.is_im_tool(name)
        return type(name) == "string" and name:match("^im_send_") ~= nil
    end

    function M.get_policy()
        return {
            session = S.policy.session,
            -- Legacy field: always false under im_fork (IM has its own thread).
            share_wa_session = (S.policy.session == "shared_main"),
            im_fork = (S.policy.session == "im_fork" or S.policy.session ~= "shared_main"),
            busy = S.policy.busy,
            client_tools = S.policy.client_tools,
            bind_code_ttl_sec = S.policy.bind_code_ttl_sec,
            default_target_slug = S.policy.default_target_slug or "__workspace_agent__",
        }
    end

    function M.set_policy(p)
        if type(p) ~= "table" then return false, "policy table required" end
        if p.session ~= nil then S.policy.session = p.session end
        if p.busy == "queue" or p.busy == "reject" then S.policy.busy = p.busy end
        if p.client_tools ~= nil then S.policy.client_tools = p.client_tools end
        if tonumber(p.bind_code_ttl_sec) then
            S.policy.bind_code_ttl_sec = tonumber(p.bind_code_ttl_sec)
        end
        if type(p.default_target_slug) == "string" and p.default_target_slug ~= "" then
            S.policy.default_target_slug = p.default_target_slug
        end
        return true
    end
end

return P
