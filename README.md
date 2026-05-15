# Luan

A lightweight multi-tenant site hosting platform with AI-powered code assistants. Build and deploy multiple websites from a single instance — each with its own sandboxed Lua runtime, database, cron jobs, and an AI agent that can write code for you.

## Why Luan?

Most hosting platforms are heavy. Luan is designed to be minimal: one Docker stack, one admin panel, and you can spin up isolated micro-sites in seconds. The built-in AI agents understand your site's code and can create handlers, manage files, set up cron jobs, and test endpoints — all through a chat interface.

## Runs on Linux, macOS, and OpenWrt

Luan is built around a portable Lua runtime and is designed to run across
servers, desktops, and edge devices.

- **Linux** — First-class deployment with Docker Compose.
- **macOS** — Native LuanMac runtime integration and local development support.
- **OpenWrt** — Supported through the [OpenLuan packages](https://github.com/OpenLuan/luan-packages) project.

The same site model works across environments:

- isolated sandbox paths;
- Lua HTTP and WebSocket handlers;
- SQLite databases;
- scheduled jobs;
- AI agents and tools;
- live web UI and preview.

Run the full stack on a Linux server, develop locally on macOS, or deploy a
lightweight Luan instance on an OpenWrt edge device.

## Key Features

- **Instant site creation** — Each user has their own workspace. Sites get a slug (e.g. `/market/`, `/news/`) with isolated handlers, static files, SQLite databases, env vars, and cron jobs
- **Sandboxed Lua runtime** — Site handlers run in isolated environments. No site can access another's data or files
- **Per-site AI agent** — Chat agent with tool access: create/edit files, run HTTP requests, manage cron, execute JS in preview, and more
- **Workspace agent** — Global AI assistant that manages multiple sites, dispatches tasks to per-site agents, and orchestrates cross-site operations
- **Real-time streaming** — WebSocket (preferred) with SSE fallback for server-to-client push. Auto-negotiation handled by the connection layer
- **Live preview** — Edit code and see results instantly in the admin panel's iframe preview
- **Cron scheduler** — Per-site scheduled tasks: HTTP requests to site endpoints or AI agent prompts that run automatically
- **SQLite per site** — Each site can open named SQLite databases with a built-in ORM (auto-migration, CRUD operations)
- **WebSocket handlers** — Sites can define `onWebSocket(req, resp)` handlers alongside HTTP handlers
- **Multi-provider AI** — Configure multiple AI providers (OpenAI-compatible APIs) at global and per-user level
- **User management** — Role-based access (root/admin/user), activation key for first registration, per-site private mode
- **Maintenance tools** — Backup/restore, database switching (MariaDB/SQLite), maintenance mode
- **Diagnostics** — Built-in connectivity tests for WebSocket, SSE, and API endpoints
- **Export/Import** — Backup and restore sites as zip archives

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│  Nginx (reverse proxy, WebSocket upgrade, SSE streaming) │
└────────────────────────┬────────────────────────────────┘
                         │
┌────────────────────────▼────────────────────────────────┐
│  App Container (luafan2 + embedded webase + Luan)        │
│                                                          │
│  ┌──────────┐  ┌───────────┐  ┌───────────────────────┐│
│  │ Admin UI │  │ Agent UI  │  │ Site Router (sandbox)  ││
│  │ (SPA)    │  │ (SPA)     │  │                        ││
│  └──────────┘  └───────────┘  └───────────────────────┘│
│                                                          │
│  ┌────────────────────────────────────────────────────┐ │
│  │  Channel Layer (WebSocket + SSE, keepalive, pub)   │ │
│  └────────────────────────────────────────────────────┘ │
│                                                          │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │ Cron Service │  │ Maintenance  │  │  Workspaces  │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
│                                                          │
│         workspaces/{user_id}/{slug}/                    │
│         ├─ handle/                                      │
│         ├─ static/                                      │
│         ├─ db/                                          │
│         ├─ .env                                         │
│         └─ .cron.json                                   │
│                                                          │
│  ┌────────────┐  ┌─────────────────────────────────┐   │
│  │   Redis    │  │       MariaDB (metadata)        │   │
│  └────────────┘  └─────────────────────────────────┘   │
└──────────────────────────────────────────────────────────┘
```

The Linux image is built directly from `luafan/luafan2-ubuntu` (or the
Alpine equivalent), which already carries the flattened webase runtime
(route, service, webfile, mapping, MIME table, config fragments) under
`/root/`; this build only adds Luan's application files and native
modules, plus the small curlimp headers vendored under `native/luafan2/`.
The image installs the LuaRocks modules required by Luan: `luafilesystem`,
`md5`, `lua-zlib`, `openssl` (from `zhaozg/lua-openssl`), `lbase64`,
`lua-iconv`, `lpeg`, and `lua-protobuf`; `cjson` is intentionally not
installed. These provide the runtime modules `lfs`, `zlib`, `openssl`,
`base64`, `iconv`, `lpeg`, and `pb`.

## Quick Start

```bash
docker compose up -d --build
```

Open `http://localhost:8080/_admin/` to access the admin panel. On first visit, register with the activation key configured in `docker-compose.yml`.

### Docker image variants

The Docker workflow publishes three tags in the configured Docker Hub repository:

- `:luan` — the standard Ubuntu server image.
- `:luan-alpine` — the smaller Alpine server image.
- `:luan-webtop` — an Ubuntu XFCE desktop image based on
  `lscr.io/linuxserver/webtop:ubuntu-xfce`.

The webtop variant preserves LinuxServer's `/init` entrypoint and starts Luan
as an s6-overlay service, so the desktop and the Luan HTTP service run together.
Expose port `8080` for Luan and the webtop image's usual `3000` (HTTP) or
`3001` (HTTPS) port for the browser desktop:

```bash
docker run -d --name luan-webtop \
  -p 8080:8080 -p 3000:3000 \
  -e ACTIVATION_KEY=change-me \
  -e JWT_SECRET=change-me-to-a-random-secret \
  -v luan-workspaces:/root/workspaces \
  openluan/luan:luan-webtop
```

Set the Docker Hub repository prefix to match your account or organization.
The webtop image is intended for browser-based desktop administration and
light interactive development; the standard images remain the preferred choice
for headless production deployments.

## How It Works

**Site handlers** are Lua files in `workspaces/{user_id}/{slug}/handle/`. A file named `api.lua` becomes the route `/{slug}/api`. Handlers export functions like `onGet(req, resp)`, `onPost(req, resp)`, and `onWebSocket(req, resp)`:

```lua
function onGet(req, resp)
    local db = sqlite3_open("app")
    local ctx = orm.new(db, {
        items = { name = "TEXT", price = "REAL" }
    })
    return ctx.items("select")
end

function onWebSocket(req, resp)
    req:websocket_accept()
    while req:websocket_state() == "open" do
        local data, opcode = req:websocket_receive()
        if data then req:websocket_send(data, opcode) end
    end
end
```

**Static files** in `workspaces/{user_id}/{slug}/static/` are served directly at `/{slug}/filename`.

**The per-site AI agent** can be instructed to build entire sites — it has tools to create files, edit code, make HTTP requests to test endpoints, manage cron jobs, and execute JavaScript in the live preview.

**The workspace agent** (`/_agent/`) operates at a higher level — it can create/delete sites, dispatch tasks to per-site agents, and manage cross-site operations.

## Nginx Configuration

Luan requires Nginx to proxy WebSocket upgrades and support SSE streaming:

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      '';
}

server {
    listen 80;

    location / {
        proxy_pass http://app:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
```

Use the built-in Diagnostics tab (Settings > Diagnostics, root only) to verify connectivity.

## Development

```bash
# Run the test suite
bash tests/run.sh

# View container logs
docker logs -f luan-app-1
```

## Environment Variables

| Variable | Description |
|----------|-------------|
| `MARIA_HOST` | MariaDB host |
| `MARIA_USER` | MariaDB user |
| `MARIA_PASSWORD` | MariaDB password |
| `MARIA_DATABASE_NAME` | MariaDB database name |
| `ACTIVATION_KEY` | Required for first user registration (min 6 chars) |
| `JWT_SECRET` | Secret for JWT tokens (min 16 chars, random on restart if unset) |
| `REDIS_HOST` | Redis host for session/cache |
| `SERVICE_PORT` | HTTP port (default 8080) |
AI request/response debugging is provided by the root-only LLM Trace page in **Settings → Diagnostics → Open LLM Trace**. It persists raw headers, bodies, and streaming chunks without requiring a debug environment switch.

AI provider configuration is managed through the admin panel and stored in `workspaces/.config.json`.

## License

MIT License. See [LICENSE](LICENSE).
