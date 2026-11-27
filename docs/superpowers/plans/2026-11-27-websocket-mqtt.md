# 星舟与长连接消息支持

用户授权中文名星舟，英文名Star-Raft和bundle/config路径兼容。功能范围是ws/wss与MQTT-over-WebSocket，不包含原生MQTT TCP端口。

- 引擎：mitmproxy websocket hooks增量消息事件；生命周期与close metadata；每消息64KiB前缀；及时释放mitmproxy历史；MQTT协商子协议后双向有界流解析3.1.1/5发布订阅等。
- CaptureCore：optional模型兼容旧事件/会话；增量按flowID合并，更新不清历史，clear不复活；每连接500条/4MiB、全局8MiB，移除显式计数；会话校验/脱敏HAR保护。
- UI：连接消息页，双向时间/类型/大小，选择预览文本/JSON/二进制与MQTT Topic/QoS/payload；搜索/复制/保存；状态及保留限制。
- 验证：Swift/Python单测、临时本机ws/wss与MQTT真实收发、隔离原生界面、runtime与release签名。系统代理及信任不改，真实会话不停止。
