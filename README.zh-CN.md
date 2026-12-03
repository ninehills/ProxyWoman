<p align="center"><a href="README.md">English</a> · <b>简体中文</b><br><img src="docs/brand/appicon-light-1024.png" width="128" alt="ProxyWoman"></p>
<h1 align="center">ProxyWoman</h1>
<p align="center"><b>原生 macOS HTTP/HTTPS 调试代理（Apache-2.0，macOS 14+，Swift 6.2）。</b>本地抓包、解密、Mock 与改写 HTTP/1.1、HTTP/2、HTTPS 与 WS，无上报。<a href="https://github.com/gzldc/ProxyWoman/releases/latest">Releases</a></p>

![流量](docs/screenshots/zh-traffic.png)

## 快速上手
1. 从 [Releases](https://github.com/gzldc/ProxyWoman/releases/latest) 下载 `-arm.dmg`/`-intel.dmg` 与 `.sha256`（`shasum -a 256 -c *.sha256`），拖入 **应用程序**，在 **隐私与安全性 ▸ 仍要打开** 放行（`xattr -dr com.apple.quarantine /Applications/ProxyWoman.app`）。
2. 启动（`127.0.0.1:9090`–`9099`），开启 **系统代理**，通过 **证书 ▸ 在这台 Mac 上安装证书…** 信任根证书。

## 功能
- **抓包**：HTTP/1.1、HTTP/2、HTTPS 解密、WebSocket、进程归类、局域网证书（`http://proxywoman.cert` + 二维码）、iOS 模拟器证书、崩溃恢复、上游 HTTP、忽略域名。
- **查看与导入导出**：筛选、Header/Query/Cookie/原文/JSON/图片/十六进制、gzip/deflate/Brotli、TLS/证书、WS + JSONL、只读 **JWT**、cURL、**HAR 1.2** 导出/导入（`⌘O`）。
- **规则与工具**：分组条件（全部/任一/全不满足）、链式动作（Header/Cookie/Query/URL/状态码/正文、SSE/NDJSON JSON 路径流式替换、Map Local/Remote、Mock、延迟、断开、标记/备注/隐藏、跳过解密、模板）、断点、Compose/重放、允许/屏蔽/网络条件、中英文。

| 规则 | 编辑器 | JWT |
|---|---|---|
| ![规则](docs/screenshots/zh-rules.png) | ![编辑器](docs/screenshots/zh-editor.png) | ![JWT](docs/screenshots/zh-jwt.png) |

## MCP、命令行与构建
- **MCP**（**设置 ▸ MCP**，默认关闭）：`ProxyWoman.app/Contents/MacOS/proxywoman-mcp`（`0600` socket，默认脱敏）。只读：`get_status`、`list_flows`、`search_flows`、`get_flow`、`list_rules`、`export_flow_curl`、`export_har`；写入（逐项授权）：`create_rule`、`update_rule`、`set_rule_enabled`、`set_recording`。
- **CLI**：`curl -x http://127.0.0.1:9090 --cacert "$HOME/Library/Application Support/ProxyWoman/CA/root-ca.pem" https://example.com/`
- **构建**：`swift build && swift test`（`scripts/test-all.sh`） · `scripts/build-app.sh [debug]` · `scripts/make-dmg.sh`

## 安全、限制与卸载
- **根证书**：私钥存本地 `~/Library/Application Support/ProxyWoman/CA/root-ca-key.pem`（`0600`），可在 **证书** 菜单取消信任或重新生成。
- **限制**：内存存储（10 万会话、2 GB 缓存、单正文 50 MB）；上游仅支持 HTTP CONNECT（不支持 SOCKS/认证/透明代理）。
- **卸载**：关闭 **系统代理** 并退出，在登录钥匙串删 `ProxyWoman CA (…)`，删 `/Applications/ProxyWoman.app` 与 `~/Library/Application Support/ProxyWoman`。

Apache-2.0（[LICENSE](LICENSE)、[NOTICE](NOTICE)） · [更新日志](CHANGELOG.zh-CN.md)
