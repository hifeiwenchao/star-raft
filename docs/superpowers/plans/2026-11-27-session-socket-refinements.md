# 会话与长连接优化实施计划

> **For agentic workers:** 使用当前会话并行实施，完成后统一审阅验证。

**Goal:** 落实用户批准的七项优化，保持代理转发、内存上限及现有会话兼容性。

**Architecture:** CaptureCore 提供保留策略、匹配分析及消息快照；引擎通过带 SHA256 的事件确认实际规则；AppStore 协调文件操作生命周期；原生列表负责滚动。

**Tech Stack:** SwiftUI / AppKit / Swift 5.9 / mitmproxy / Conda star-raft。

## 实施与验证

- [x] 活跃连接优先保留：Models.swift；测试普通记录优先淘汰、全活跃时硬上限及持续诊断。
- [x] 映射遮蔽：ProxySettings.swift 和 ProxySettingsView.swift；测试协议/端口/域名/路径及查询边界，显示遮蔽来源、移到最前。
- [x] 规则实际加载：capture_addon.py 与 App.swift；测试失败重试、无请求轮询、SHA256 状态，UI 区分保存与生效。
- [x] 协议过滤：FlowActions.swift、App.swift、Views.swift；HTTP、全部 WS（含 MQTT）、MQTT 单独过滤并能重置。
- [x] 最新定位：URLTreeTable.swift；跨域名到达按真实最新 ID 定位，折叠时滚动到祖先，不改变选择。
- [x] 会话体验：App.swift、Views.swift、Info.plist；文件关联、最近文件、当前文件名及未保存状态，抓包中拒绝替换，失败保留当前会话。
- [x] 消息阅读：SocketMessagesView.swift、SocketMessagesReading.swift；暂停仅冻结有界UI快照，自动滚动不抢选择，导出JSON任务退出时等待。
- [x] 统一 swift test、Python unittest、严格构建、运行时/HTTP/HTTPS/WS/MQTT 集成验证及原生交互harness；生成 dist/星舟.app。

## 约束与审阅重点

不修改真实抓包会话、系统代理和证书信任。保留旧会话解码兼容性；所有缓存与消息快照有界；规则失败保持旧有效配置，旧状态不得确认新保存版本；文件选择与后台写入需协调退出。
