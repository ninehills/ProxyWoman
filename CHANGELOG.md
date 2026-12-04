# Changelog — [Releases](https://github.com/ninehills/ProxyWoman/releases) · [中文](CHANGELOG.zh-CN.md)
## [0.1.5] - 2026-12-04
- **Streaming body condition matching**: Multi-pattern rule body matching up to 50 MiB with constant-memory scanning.
- **Reliability**: Raise `RLIMIT_NOFILE` at startup to prevent `EMFILE` crashes; disable auto port fallback by default with exponential bind retry and clearer port errors.
- **Codebase consolidation**: Unified internal SwiftPM targets into `ProxyWomanCore` and reduced tracked text by >80% with zero feature loss and full macOS 26 / Swift 6.4 test compatibility.
## [0.1.4] - 2026-12-02
- **Stream replacement (JSON path)**: Buffer SSE/NDJSON, join text by JSON path (`.`, `[]`/`[*]`, `[0]`), regex-replace, and patch frames in place.
## [0.1.3] - 2026-10-29
- **JWT preview**, **Open HAR 1.2 (`⌘O`)**, **iOS Simulator CA**; fixed early upload rejection & disabled-group warning.
## [0.1.2] - 2026-10-29
- **Fixed**: >64 KB pre-connect bodies; scrollable Advanced Proxy sheet; trusted-CA hint; unified MCP/HAR version & Privacy link.
## [0.1.1] - 2026-10-29
- **LAN capture** (`http://proxywoman.cert` + QR), **Upstream proxy**, **Bypass hosts**, **Regenerate CA**; fixed template l10n & duplicate menu.
## [0.1.0] - 2026-10-26
- Initial release: HTTP/1.1, HTTP/2, HTTPS MITM, WebSocket, Rules/Map Local/Mock, Breakpoints, Compose/Repeat, cURL/HAR, proxy recovery/chaining, MCP, EN/ZH.
[0.1.5]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.5
[0.1.4]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.4
[0.1.3]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.3
[0.1.2]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.2
[0.1.1]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.1
[0.1.0]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.0
