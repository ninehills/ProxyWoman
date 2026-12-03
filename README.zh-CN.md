<p align="center"><a href="README.md">English</a> · <b>简体中文</b><br><img src="docs/brand/appicon-light-1024.png" width="128" alt="ProxyWoman 应用图标"></p>
<h1 align="center">ProxyWoman</h1>
<p align="center"><b>免费开源的 macOS 原生 HTTP/HTTPS 抓包调试代理（Apache-2.0）。</b><br>在本地抓取、解密、查看、Mock 和改写 HTTP/1.1、HTTP/2、HTTPS 与 WebSocket 流量，无账号、无付费版、无数据上报。<br><a href="https://github.com/gzldc/ProxyWoman/releases/latest"><img src="https://img.shields.io/github/v/release/gzldc/ProxyWoman?label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC" alt="最新版本"></a> <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue" alt="Apache-2.0"></a> <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+"> <img src="https://img.shields.io/badge/Swift-6.2-orange?logo=swift" alt="Swift 6.2"></p>

![流量列表与请求响应详情](docs/screenshots/zh-traffic.png)

## 安装与快速上手
需要 **macOS 14 Sonoma 及以上**（Apple 芯片下载 `-arm.dmg`，Intel 下载 `-intel.dmg`）。
1. 从 [Releases](https://github.com/gzldc/ProxyWoman/releases/latest) 下载 DMG 与 `.sha256` 并校验：`shasum -a 256 -c ProxyWoman-<版本>-<arm|intel>.dmg.sha256`。
2. 将 **ProxyWoman** 拖入 **应用程序**。安装包为临时签名（未经 Apple 公证），首次打开请在 **系统设置 ▸ 隐私与安全性** 点击 **仍要打开**，或执行 `xattr -dr com.apple.quarantine /Applications/ProxyWoman.app`。
3. 启动 ProxyWoman（监听 `127.0.0.1:9090`–`9099`），开启 **系统代理**，并在 **证书 ▸ 在这台 Mac 上安装证书…** 中信任本地根证书以解密 HTTPS。

## 核心功能
- **抓包与上游串联**：支持 HTTP/1.1、HTTP/2、HTTPS 解密、WebSocket；按进程归类；支持局域网手机抓包（`http://proxywoman.cert` 与二维码）和一键安装根证书至运行中的 iOS 模拟器；系统代理自动备份恢复（含崩溃恢复），可串联 Clash 等已有 HTTP 代理并配置忽略域名。
- **流量查看与导入导出**：左侧按应用/域名/已固定/已标记/已隐藏/未解密筛选；支持请求与响应头、Query、Cookie、原文、JSON 树/文本、图片、十六进制，自动解码 gzip/deflate/Brotli，显示 TLS/证书与 WebSocket 消息（支持 JSONL 导出），本地只读 **JWT** 解码，复制 cURL 以及 **HAR 1.2** 导出/导入（`⌘O`）。
- **规则与模板**：支持分组排序、多字段条件（全部/任一/全不满足，实时显示命中数）与链式动作：Header/Cookie/Query/URL/状态码/正文改写（含 SSE/NDJSON 按 JSON 路径流式重组替换）、Map Local（文件/目录）、Map Remote、预设或手动响应、延迟、断开连接、标记/备注/隐藏、跳过 HTTPS 解密、最终动作短路及内置默认模板。
- **断点、Compose 与流量工具**：实时拦截编辑请求/响应；构造、保存草稿、重放与并发重复请求；禁用缓存、允许/屏蔽列表、网络条件模拟、SSL 代理排除与证书锁定自动直通；支持中英文界面切换（**设置 ▸ 通用 ▸ 界面语言**）。

| 规则 | 规则编辑器 | JWT 解析 |
|---|---|---|
| ![规则面板](docs/screenshots/zh-rules.png) | ![规则编辑器](docs/screenshots/zh-editor.png) | ![JWT 标签页](docs/screenshots/zh-jwt.png) |

## AI 助手（MCP）与命令行
- 在 **设置 ▸ MCP（AI 接入）** 中开启本地 MCP 服务（默认关闭），复制配置至 Claude Desktop、Claude Code 或 Cursor。客户端运行 `ProxyWoman.app/Contents/MacOS/proxywoman-mcp`，经当前用户独占的本地 Unix socket（`0600`，不监听端口）与 App 通信。
- **只读工具**：`get_status`、`list_flows`、`search_flows`、`get_flow`、`list_rules`、`export_flow_curl`、`export_har`。**写入工具**（默认关闭，逐项授权，AI 新建规则默认停用）：`create_rule`、`update_rule`、`set_rule_enabled`、`set_recording`。敏感头、URL 与正文凭据默认脱敏。
- **curl**：`curl -x http://127.0.0.1:9090 --cacert "$HOME/Library/Application Support/ProxyWoman/CA/root-ca.pem" https://example.com/`（可在 **设置 ▸ 高级** 复制终端代理命令）。

## 从源码构建
需要 macOS 14+ 和 Swift 6.2（Xcode 26+）：
```sh
swift build                # 构建
swift test                 # 运行测试
scripts/test-all.sh        # 逐个模块独立运行测试
scripts/build-app.sh debug # 打包当前架构 build/ProxyWoman.app（不加 debug 为通用 release）
scripts/make-dmg.sh        # 生成 arm64 与 x86_64 release DMG 到 dist/
```
模块：`App`、`Packages/{ProxyCore,RulesEngine,FlowStore,AppCore,Viewers,MCPKit,MCPWire,MCPHelper,CertKit,SystemProxy,Localization}`。

## 安全、限制与卸载
- **根证书私钥**：仅保存在 `~/Library/Application Support/ProxyWoman/CA/root-ca-key.pem`（`0600`），不会上传。可通过 **证书 ▸ 移除信任…** 取消信任或在设置中重新生成。
- **已知限制**：会话存内存（10 万条会话、2 GB 磁盘缓存、单正文 50 MB）；上游仅支持 HTTP CONNECT 代理（暂不支持 SOCKS/认证上游及 Network Extension 透明代理）。
- **卸载**：关闭 **系统代理** 并退出，在登录钥匙串删除 `ProxyWoman CA (…)`，删除 `/Applications/ProxyWoman.app` 与 `~/Library/Application Support/ProxyWoman`。

Apache-2.0（[LICENSE](LICENSE)、[NOTICE](NOTICE)） · [更新日志](CHANGELOG.zh-CN.md)
