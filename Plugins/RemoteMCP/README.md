# RemoteMCP plugin

AI 远程调试 MCP 的插件形态（id `mcp`，apiVersion 1）。宿主 1.3.42 起 MCP 本体
拆为动态插件：本插件实现 `GnoixMCPProviding` 并注册进 `GnoixMCPRegistry`，
宿主容器能力经 `GnoixMCPHostBridging.executeContainerTool` 调用，
客态控制经 LiveProcess sidecar（`GnoixGuestSidecar.m`，随宿主 LiveProcess 编译，
或作为 tweak dylib 注入客态）。

## 结构

- `manifest.json` — 插件清单（entryClass `RemoteMCPPluginEntry`）
- `Sources/RemoteMCPEntry.swift` — @objc 入口 + `GnoixMCPProviding` 适配
- `Sources/GnoixMCPServer.swift` — HTTP/SSE/JSON-RPC 服务端（POSIX socket 全接口监听）
- `Sources/GnoixGuestClient.swift` — 客态 sidecar 客户端
- `Sources/GnoixMCPHostKit.swift` — 插件本地工具（agent/input/record/script/host UI/logs）
- `Sources/GnoixMCPControlView.swift` — 控制面板 UI
- `Sources/NetworkInterface.swift` — 网卡枚举（宿主内部工具的本地副本）
- `GnoixGuestSidecar.m` — 客态 sidecar（注入客态进程，非本插件二进制的一部分）

## 构建（需 macOS + Xcode）

插件链接宿主构建产物 `GnoixPluginKit.framework`（契约模块，勿静态并入）：

```sh
# 1. 先构建宿主，取 GnoixPluginKit.framework 与其 swiftmodule
# 2. 编译插件 framework（arm64, iOS 16+）
mkdir -p build/RemoteMCP.framework
xcrun --sdk iphoneos swiftc \
  -target arm64-apple-ios16.0 \
  -emit-library -o build/RemoteMCP.framework/RemoteMCP \
  -module-name RemoteMCP \
  -F <host-build-dir> -framework GnoixPluginKit \
  -Xlinker -install_name -Xlinker @rpath/RemoteMCP.framework/RemoteMCP \
  Sources/*.swift
# 3. 打包 .gnoixplugin（zip）：manifest.json + RemoteMCP.framework/
cp manifest.json build/
(cd build && zip -r ../RemoteMCP.gnoixplugin manifest.json RemoteMCP.framework)
```

宿主加载器会重签并 dlopen，入口类 `register()` 后设置页 MCP 控制台即为本插件 UI。
Swift 无稳定 ABI：插件须与宿主同 Swift 工具链大版本构建，apiVersion 不符会被拒绝。

## 桥接依赖

宿主工具走 `executeContainerTool`。除上游已有 9 项外，本插件还用到
`list_sessions`（含 frame/scale）/ `focus_session` / `host_screenshot` /
`container_isolation` / `signing_status` / `install_ipa` / `install_from_url` /
`job_status` / `uninstall_app` / `keepalive` / `window_action` 全动作集，
及 `launch_app`/`terminate_app` 的 `data_uuid`、`update_app_config` 的 `jit`
（见分支 `pr/mcp-bridge-extend`）。桥接缺失时对应工具返回 404，其余不受影响。

## 工具（新增）

- 桥接转发（宿主 `executeContainerTool`）：`prefs_list/get/set/delete`、
  `plist_read/write`、`sqlite_query`、`container_export/import`、`open_url`、
  `clipboard_get/set`、`notifications_list`、`notification_post`、
  `process_info`、`keychain_list`（宿主未实现时返回 404，其余不受影响）
- 客态 sidecar：`net_capture_start/stop/list`（NSURLSession completion-handler
  型请求抓包，环形 500 条）、`webview_eval`（WKWebView 执行 JS）、
  `guest_open_url`、`loaded_dylibs`、`guest_process_info`
- 插件本地：`screenshot_diff`（两图逐像素比较，返回 diffRatio/meanDelta/identical）

## 已知限制

- `window_action` 的 `nativeAttach` / `statusBar` 宿主无对应 API，返回 501
- `install_from_url` 任务注册表为内存态，宿主重启后 job_id 失效
- `net_capture_*` 只抓 completion-handler 型 dataTask；delegate 型
  URLSession 与无 handler 的 task 抓不到
