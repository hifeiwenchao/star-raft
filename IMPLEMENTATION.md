# 星舟 · Star-Raft 实施记录

用户要求：macOS原生抓包工具，移动App的HTTP/HTTPS请求，简洁明了、使用便捷。用户批准开发并指定项目目录及产品名称。

技术：SwiftUI + AppKit / Swift Package / mitmproxy / Conda star-raft。
设计：[docs/design.md](docs/design.md)。

- [x] Core数据模型、合并/过滤/容量与64MiB正文预算。
- [x] HAR1.2导出、压缩wire/decoded大小、截断/丢弃标记。
- [x] Python流式捕获与TLS、1MiB前缀预览。
- [x] Swift引擎生命周期、stdout背压/NDJSON、诊断和退出清理。
- [x] SwiftUI原生界面、手机连接面板和常用操作。
- [x] 专属Conda环境、依赖声明/锁定、图标和.app构建脚本。
- [x] Swift/Python/子进程/真实HTTP与HTTPS测试和独立审查。
- [x] 实机桌面点击验证与HAR文件验证。
- [x] Map Local 单文件响应、HTTP 编辑重发、请求/响应断点及弱网模拟；含原生布局与真实代理完整控制链路验证。

交付：`dist/星舟.app`、源码、README与docs/VERIFICATION.md。实体手机实测需要用户设备参与；应用依赖本机引擎，未公证签名。
