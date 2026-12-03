# 更新日志

下载：[GitHub Releases](https://github.com/ninehills/ProxyWoman/releases)。English: [CHANGELOG.md](CHANGELOG.md).

## [0.1.4] - 2026-12-02
- **Stream 替换（按 JSON 字段重组）**：阻塞等待 SSE / NDJSON 流式响应完成，按 JSON 路径（`.`、`[]`/`[*]`、`[0]`）拼接跨帧文本执行正则替换，再按原字节区间局部写回对应帧。

## [0.1.3] - 2026-10-29
- **JWT 预览**：自动解码请求头、Cookie 与 URL 参数中的 JWT 并显示签发与过期时间（不校验签名）。
- **打开 HAR / 会话（`⌘O`）**：支持导入 ProxyWoman、Chrome/Safari 开发者工具、Charles、Proxyman 导出的 HAR 1.2 文件。
- **一键安装到 iOS 模拟器**：将根证书安装到所有运行中的模拟器（`xcrun simctl keychain`）。
- **修复**：上传中途服务器提前拒绝时返回真实响应而非 502；分组关闭时提示规则未生效。

## [0.1.2] - 2026-10-29
- **修复**：上游连接建立前超过 64 KB 的请求体不再报缓冲上限错误；高级代理设置可滚动；已信任根证书时明确提示重新生成原因；统一 MCP/HAR 版本号并在隐私页提供开源链接。

## [0.1.1] - 2026-10-29
- 新增**局域网/手机抓包**（`http://proxywoman.cert` 与二维码）、**上游代理**（自动/手动/直连）、**绕过代理设置**及恢复、**重新生成根证书**。
- **修复**：内置模板名称跟随语言；移除重复“设置…”菜单项。

## [0.1.0] - 2026-10-26
- 首个公开版本：HTTP/1.1、HTTP/2、HTTPS 解密、WebSocket、规则/Map Local/Mock、断点、Compose 与重放、cURL/HAR 导出、系统代理恢复与上游串联、内置 MCP 服务、中英文界面。

[0.1.4]: https://github.com/ninehills/ProxyWoman/releases/tag/v0.1.4
[0.1.3]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.3
[0.1.2]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.2
[0.1.1]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.1
[0.1.0]: https://github.com/gzldc/ProxyWoman/releases/tag/v0.1.0
