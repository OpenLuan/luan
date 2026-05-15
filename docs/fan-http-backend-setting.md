# Sandbox fan.http Backend Setting

Settings → Sandbox（root 用户）提供 `fan.http` backend 选择：`fan.http_c`（默认）或 `fan.http_lua`（纯 Lua）。设置保存为全局配置字段 `fan_http_backend`，仅接受 `c`/`lua`，默认和清空值归一为 `c`。

站点沙箱每次 HTTP 调用都会读取当前设置，并显式选择对应 backend，因此保存后影响后续调用，不需要重启。该设置只控制沙箱暴露的 `fan.http`；AI provider 等 runtime 内部 HTTP 调用不受影响。纯 Lua backend 的能力限制遵循 `fan.http` 文档。
