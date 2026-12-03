<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a><br><img src="docs/brand/appicon-light-1024.png" width="128" alt="ProxyWoman"></p>
<h1 align="center">ProxyWoman</h1>
<p align="center"><b>Native macOS HTTP/HTTPS debugging proxy (Apache-2.0, macOS 14+, Swift 6.2).</b> Local HTTP/1.1, HTTP/2, HTTPS & WS capture, MITM, mocking, rewriting—no telemetry. <a href="https://github.com/gzldc/ProxyWoman/releases/latest">Releases</a></p>

![Traffic](docs/screenshots/en-traffic.png)

## Quick Start
1. Download `-arm.dmg`/`-intel.dmg` + `.sha256` from [Releases](https://github.com/gzldc/ProxyWoman/releases/latest) (`shasum -a 256 -c *.sha256`), drag to **Applications**, open via **Privacy & Security ▸ Open Anyway** (`xattr -dr com.apple.quarantine /Applications/ProxyWoman.app`).
2. Launch (`127.0.0.1:9090`–`9099`), enable **System Proxy**, trust CA via **Certificate ▸ Install Certificate on This Mac…**.

## Features
- **Capture**: HTTP/1.1, HTTP/2, HTTPS MITM, WebSocket, process info, LAN CA (`http://proxywoman.cert` + QR), iOS Simulator CA, crash recovery, HTTP upstream, bypass hosts.
- **Inspect & I/O**: Filters, headers/query/cookies/raw/JSON/image/hex, gzip/deflate/Brotli, TLS/cert, WS + JSONL, read-only **JWT**, cURL, **HAR 1.2** export/import (`⌘O`).
- **Rules & Tools**: Grouped conditions (`all`/`any`/`none`), chained actions (header/cookie/query/URL/status/body, SSE/NDJSON JSON-path stream rewrite, Map Local/Remote, mock, delay, close, mark/comment/hide, SSL skip, templates), breakpoints, compose/repeat, Allow/Block/Network Conditions, EN/简体中文.

| Rules | Editor | JWT |
|---|---|---|
| ![Rules](docs/screenshots/en-rules.png) | ![Editor](docs/screenshots/en-editor.png) | ![JWT](docs/screenshots/en-jwt.png) |

## MCP, CLI & Build
- **MCP** (**Settings ▸ MCP**, off by default): `ProxyWoman.app/Contents/MacOS/proxywoman-mcp` (`0600` socket, redacted). Read: `get_status`, `list_flows`, `search_flows`, `get_flow`, `list_rules`, `export_flow_curl`, `export_har`. Write (opt-in): `create_rule`, `update_rule`, `set_rule_enabled`, `set_recording`.
- **CLI**: `curl -x http://127.0.0.1:9090 --cacert "$HOME/Library/Application Support/ProxyWoman/CA/root-ca.pem" https://example.com/`
- **Build**: `swift build && swift test` (`scripts/test-all.sh`) · `scripts/build-app.sh [debug]` · `scripts/make-dmg.sh`

## Security, Limits & Uninstall
- **CA**: `~/Library/Application Support/ProxyWoman/CA/root-ca-key.pem` (`0600`, local); untrust/regenerate in **Certificate**.
- **Limits**: In-memory (100k flows, 2 GB spool, 50 MB/body); HTTP CONNECT upstream only (no SOCKS/auth/transparent).
- **Uninstall**: Disable **System Proxy**, quit, delete `ProxyWoman CA (…)` from Login Keychain, remove `/Applications/ProxyWoman.app` and `~/Library/Application Support/ProxyWoman`.

Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)) · [Changelog](CHANGELOG.md)
