# Changelog

Downloads: [GitHub Releases](https://github.com/ninehills/ProxyWoman/releases). 中文版：[CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md).

## [0.1.4] - 2026-12-02
- **Stream replacement (JSON field reassembly)**: Block until SSE/NDJSON streams finish, extract and join text by JSON path (`.`, `[]`/`[*]`, `[0]`), apply regex replacement, and patch original frame byte ranges in place.

## [0.1.3] - 2026-10-29
- **JWT preview**: Local read-only decoding of JWTs in headers, cookies, and URL parameters with timestamps/expiry.
- **Open HAR / Session (`⌘O`)**: Import HAR 1.2 files from ProxyWoman, Chrome/Safari DevTools, Charles, and Proxyman.
- **iOS Simulator CA install**: One-click root CA install into all booted simulators (`xcrun simctl keychain`).
- **Fixed**: Return upstream early-rejection responses during uploads instead of 502; show inactive warning when a rule's parent group is disabled.

## [0.1.2] - 2026-10-29
- **Fixed**: Request bodies >64 KB before upstream connect no longer fail with buffer-limit error; scrollable Advanced Proxy Settings sheet; clearer disabled reason when root CA is trusted; aligned MCP/HAR app version and open-source link in Privacy.

## [0.1.1] - 2026-10-29
- **LAN / mobile capture** (`http://proxywoman.cert` + QR), **Upstream proxy** (auto/manual/direct), **Bypass Proxy Settings** with restore, and **Regenerate root CA**.
- **Fixed**: Built-in template localization and duplicate Settings menu item.

## [0.1.0] - 2026-10-26
- Initial public release: HTTP/1.1, HTTP/2, HTTPS MITM, WebSocket, Rules/Map Local/Mock, Breakpoints, Compose/Repeat, cURL/HAR export, safe system proxy with upstream chaining, built-in MCP server, and English/Chinese UI.

[0.1.4]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.4
[0.1.3]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.3
[0.1.2]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.2
[0.1.1]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.1
[0.1.0]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.0
