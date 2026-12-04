# 更新日志 — [Releases](https://github.com/ninehills/ProxyWoman/releases) · [English](CHANGELOG.md)
## [0.1.5] - 2026-12-04
- **流式正文条件匹配**：支持最大 50 MiB 响应/请求正文的恒定内存流式多模式条件匹配。
- **稳定性修复**：启动时提升 `RLIMIT_NOFILE` 软限制以避免 `EMFILE` 崩溃；默认关闭端口自动回退，新增指数退避重试与更明确的端口冲突提示。
- **代码库精简重构**：将内部 SwiftPM 模块统一整合为 `ProxyWomanCore`，在零功能削减前提下将文本代码库缩减超过 80%，并完善 macOS 26 / Swift 6.4 测试兼容性。
## [0.1.4] - 2026-12-02
- **Stream 替换（JSON 路径）**：缓冲 SSE/NDJSON，按 JSON 路径（`.`、`[]`/`[*]`、`[0]`）拼接正则替换并原地写回帧字节。
## [0.1.3] - 2026-10-29
- **JWT 预览**、**打开 HAR 1.2（`⌘O`）**、**iOS 模拟器证书**；修复上传提前拒绝与分组关闭提示。
## [0.1.2] - 2026-10-29
- **修复**：建连前超 64 KB 请求体；高级代理设置可滚动；已信任证书提示；统一 MCP/HAR 版本与隐私链接。
## [0.1.1] - 2026-10-29
- **局域网抓包**（`http://proxywoman.cert` + 二维码）、**上游代理**、**绕过代理**、**重新生成证书**；修复模板本地化与重复菜单。
## [0.1.0] - 2026-10-26
- 首个版本：HTTP/1.1、HTTP/2、HTTPS 解密、WebSocket、规则/Map Local/Mock、断点、Compose/重放、cURL/HAR、代理恢复与串联、MCP、中英文。
[0.1.5]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.5
[0.1.4]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.4
[0.1.3]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.3
[0.1.2]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.2
[0.1.1]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.1
[0.1.0]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.0
