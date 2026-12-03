<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a><br><img src="docs/brand/appicon-light-1024.png" width="128" alt="ProxyWoman app icon"></p>
<h1 align="center">ProxyWoman</h1>
<p align="center"><b>Free, open-source, native macOS HTTP/HTTPS debugging proxy (Apache-2.0).</b><br>Capture, decrypt, inspect, mock, and rewrite HTTP/1.1, HTTP/2, HTTPS, and WebSocket traffic locally—no account, no paid tier, no telemetry.<br><a href="https://github.com/gzldc/ProxyWoman/releases/latest"><img src="https://img.shields.io/github/v/release/gzldc/ProxyWoman?label=release" alt="Release"></a> <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue" alt="Apache-2.0"></a> <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+"> <img src="https://img.shields.io/badge/Swift-6.2-orange?logo=swift" alt="Swift 6.2"></p>

![Traffic list with request and response details](docs/screenshots/en-traffic.png)

## Install & Quick Start
Requires **macOS 14 Sonoma+** (`-arm.dmg` for Apple silicon, `-intel.dmg` for Intel).
1. Download the DMG and `.sha256` from [Releases](https://github.com/gzldc/ProxyWoman/releases/latest) and verify: `shasum -a 256 -c ProxyWoman-<version>-<arm|intel>.dmg.sha256`.
2. Drag **ProxyWoman** into **Applications**. Builds are ad-hoc signed (not notarized); allow first launch via **System Settings ▸ Privacy & Security ▸ Open Anyway** or `xattr -dr com.apple.quarantine /Applications/ProxyWoman.app`.
3. Launch ProxyWoman (`127.0.0.1:9090`–`9099`), toggle **System Proxy**, and trust the local root CA via **Certificate ▸ Install Certificate on This Mac…** for HTTPS decryption.

## Features
- **Capture & Upstream Chaining**: HTTP/1.1, HTTP/2, HTTPS MITM, WebSocket; per-app attribution; LAN mobile capture (`http://proxywoman.cert` + QR); one-click iOS Simulator CA install; automatic system-proxy backup/restore (with crash recovery), chaining to existing HTTP proxies (e.g. Clash), and bypass hosts.
- **Inspector & Session I/O**: Sidebar (App/Host/Pinned/Marked/Hidden/Undecrypted); headers, query, cookies, raw, JSON tree/text, image, hex dump, automatic gzip/deflate/Brotli decoding, TLS/cert details, WebSocket messages + JSONL export, local read-only **JWT** decoder, Copy as cURL, and **HAR 1.2** export/import (`⌘O`).
- **Rules & Templates**: Grouped rules with multi-field conditions (`all`/`any`/`none`, live match counts) and chained actions: header/cookie/query/URL/status/body rewrites (incl. streaming SSE/NDJSON JSON-path rewrite), Map Local (file/directory), Map Remote, preset/custom responses, delay, connection close, mark/comment/hide, SSL skip, final short-circuit, and default templates.
- **Breakpoints, Compose & Tools**: Pause/edit live requests & responses; compose, draft, replay, and repeat with concurrency/interval; No Caching, Allow/Block lists, Network Conditions, SSL exclusion & auto-passthrough for pinned hosts; English / 简体中文 UI (**Settings ▸ General ▸ Language**).

| Rules | Rule Editor | JWT Decoder |
|---|---|---|
| ![Rules](docs/screenshots/en-rules.png) | ![Rule editor](docs/screenshots/en-editor.png) | ![JWT tab](docs/screenshots/en-jwt.png) |

## AI Assistants (MCP) & CLI
- Enable MCP in **Settings ▸ MCP (AI Integration)** (off by default) and copy the config for Claude Desktop, Claude Code, or Cursor. Clients run `ProxyWoman.app/Contents/MacOS/proxywoman-mcp` over a user-only local Unix socket (`0600`, no TCP port).
- **Read tools**: `get_status`, `list_flows`, `search_flows`, `get_flow`, `list_rules`, `export_flow_curl`, `export_har`. **Write tools** (opt-in; created rules saved disabled): `create_rule`, `update_rule`, `set_rule_enabled`, `set_recording`. Credentials in headers, URLs, and bodies are redacted by default.
- **curl**: `curl -x http://127.0.0.1:9090 --cacert "$HOME/Library/Application Support/ProxyWoman/CA/root-ca.pem" https://example.com/` (copy shell exports in **Settings ▸ Advanced**).

## Build from Source
Requires macOS 14+ and Swift 6.2 (Xcode 26+):
```sh
swift build                # build
swift test                 # run tests
scripts/test-all.sh        # run each test target in isolation
scripts/build-app.sh debug # host-arch build/ProxyWoman.app (omit debug for universal release)
scripts/make-dmg.sh        # arm64 + x86_64 release DMGs in dist/
```
Modules: `App`, `Packages/{ProxyCore,RulesEngine,FlowStore,AppCore,Viewers,MCPKit,MCPWire,MCPHelper,CertKit,SystemProxy,Localization}`.

## Security, Limitations & Uninstall
- **Root CA key**: `~/Library/Application Support/ProxyWoman/CA/root-ca-key.pem` (`0600`), local only. Remove trust via **Certificate ▸ Remove Trust…** or regenerate in Settings.
- **Limits**: In-memory store (100k sessions, 2 GB spooled bodies, 50 MB/body); HTTP CONNECT upstream only (no SOCKS/auth upstream or Network Extension transparent proxy).
- **Uninstall**: Disable **System Proxy**, quit, remove `ProxyWoman CA (…)` from Login Keychain, and delete `/Applications/ProxyWoman.app` and `~/Library/Application Support/ProxyWoman`.

Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)) · [Changelog](CHANGELOG.md)
