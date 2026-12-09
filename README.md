# 星舟 · Star-Raft

macOS 原生网络抓包工具，基于 SwiftUI 和 mitmproxy，支持手机与本机的 HTTP/HTTPS、WebSocket 及 MQTT over WebSocket 调试。

## 主要功能

- 域名 / URL 树形浏览，收藏与备注、跨请求正文搜索、请求对比及慢请求统计。
- WebSocket 连接诊断、双向消息查看、客户端消息编辑重发与 MQTT over WebSocket 解析。
- 按环境切换映射、录制、Rewrite、断点与弱网规则，也可直接从响应创建 Mock。
- 按域名或接口配置 Python / JavaScript 解密脚本，在响应详情中切换原文与明文。
- 复制 cURL、保存正文、导出 HAR，以及保存 / 打开 `.starraft` 会话。

## 快速开始

当前支持 **Apple Silicon Mac、macOS 14+**。安装包内置抓包引擎及运行环境。打开 `星舟.dmg`，将「星舟」拖入「应用程序」即可。

从「应用程序」打开星舟后自动开始抓包，在 **连接与证书** 中选择设备：

- **手机 / 平板**：与 Mac 接入可互通的局域网，将 Wi-Fi HTTP 代理设为面板中的 Mac 地址与端口（默认 `8080`），再访问 `http://mitm.it` 安装并信任 CA 证书。停止或退出星舟后，关闭手机手动代理。
- **这台 Mac**：按面板指引安装并信任本机 CA 证书，再开启本机请求抓包；关闭或正常退出时恢复原系统代理。

抓包记录默认保存在内存中，退出前可用 `⌘S` 保存会话，之后用 `⌘O` 打开。也可在「抓包 → 自动恢复」开启本机恢复快照。会话、完整 HAR 和 cURL 可能包含凭证，分享前请核对；HAR 支持脱敏导出。

## 开发与构建

需要 Xcode / Swift 5.9+ 和 Conda。在项目根目录执行：

```sh
conda env create --name star-raft -f environment.yml
swift build --product StarRaftJS
swift run StarRaft
```

已有环境可执行 `conda env update --name star-raft -f environment.yml`。引擎会查找常用 Conda 路径及 `PATH`，也可在界面手动选择 `mitmdump`。

验证与打包：

```sh
swift test
conda run --name star-raft python -m unittest discover -s engine -p 'test_*.py' -v
./scripts/build-app.sh
open dist/星舟.app
```

运行 `./scripts/build-dmg.sh` 生成可分享的 `dist/星舟.dmg`。构建时会下载并校验固定版本的官方引擎。默认使用本机临时签名；公开分发时，用 `STAR_RAFT_SIGN_IDENTITY` 指定 Developer ID Application 身份，并用 `STAR_RAFT_NOTARY_PROFILE` 指定公证钥匙串配置。

## 使用边界与文档

仅捕获遵循 HTTP/HTTPS 代理的流量；不绕过证书锁定，不支持原生 TCP MQTT 或绕过代理的 QUIC/UDP。正文和长连接消息有捕获与保留上限，详见使用指南。

- [详细使用指南](docs/GUIDE.md)：证书安装、连接排查、规则说明、快捷键与功能限制。
- [验证记录](docs/VERIFICATION.md)：测试与集成验证。
- [性能说明](docs/PERFORMANCE.md)：性能优化与测量结果。

源码主要位于 `Sources/`，抓包引擎位于 `engine/`，构建和集成脚本位于 `scripts/`。
