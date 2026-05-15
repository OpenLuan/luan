# Luan Lua coverage

Luan 的 Lua line coverage 使用 LuaCov 收集，入口为 `tests/run_coverage.sh`。

## macOS CLI coverage

在 macOS 上可用包装脚本自动定位 Xcode Debug/Release CLI 和本地 runtime：

```sh
bash tests/run_coverage_macos.sh "test_yaml.lua,test_manifest.lua,test_ai_skills.lua"
```

也可以显式指定实际路径：

```sh
LUAN_BIN="$HOME/SAPDevelop/Xcode/DerivedData/LuanMac-<id>/Build/Products/Debug/luan" \
TEST_RUNTIME="$PWD/../runtime" \
LUAN_LUACOV_PATH="$HOME/.luarocks/share/lua/5.3" \
bash tests/run_coverage_macos.sh "test_yaml.lua"
```

`LUAN_LUACOV_PATH` 必须包含 `luacov/runner.lua`。如果 macOS 的 Lua 5.3 toolchain 尚未安装 LuaCov，请先用对应的 LuaRocks 安装；脚本会在测试启动前报告缺失配置。

该模式在测试进程内加载 LuaCov，因此会生成真实的 `build-coverage/` 报告。`TEST_UNIT_MODE=http` 则只适用于对已启动的 temporary 服务执行 HTTP 测试；服务进程未加载 LuaCov，不能把 HTTP 测试结果当作该服务的进程内 coverage。


脚本会清理 `build-coverage/`，运行 CLI 单元测试和集成测试，生成：

- `build-coverage/luacov.stats.out`
- `build-coverage/luacov.report.out`
- `build-coverage/summary.txt`

默认门槛是 Lua line coverage **80%**。设置 `LUAN_COVERAGE_ENFORCE=0` 可以只生成报告而不因门槛失败。

统计范围是 Luan 应用 Lua 源码；测试、LuaCov、webase、LuaFan 源码和构建产物不计入分母。`LUAN_LUACOV_CONFIG` 用于让异步测试和改变工作目录的子进程共享同一份 `.luacov` 配置。
