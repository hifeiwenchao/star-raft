# 抓包准确性与响应速度优化实施计划

目标：落实评审中的六项优化，保留 macOS 14 / SwiftUI / 本机 Conda mitmproxy 架构。
授权：用户在评审及建议方案后要求“实施优化”。直接实施该范围，功能扩展另行处理。
方案：保留流式透明转发；解压收集器支持连续帧并检查结束完整性；响应头立即发布，正文限频更新。Swift 在串行后台队列解析事件，主线程保留有界交付和生命周期状态；导出后台执行。视图缓存格式化和筛选结果，网络地址显示接口及支持刷新。
替代：引入数据库或改为独立网络服务会扩大范围，本轮不采用。

- [x] 1. Python 正文收集与流式事件：先验证多 member/frame、截断压缩流及未结束 SSE 测试失败，再实现并运行全部 Python 测试。
- [x] 2. Swift 管道解码：新增独立的有界分行解码器，覆盖分块、多行、非法行和超限回归；后台解析、保持会话令牌及终止顺序。
- [x] 3. Swift 界面与导出：统一发布快照上的过滤缓存；异步正文格式化和 HAR 文件生成；接口标签及地址刷新。构建并核对线程与取消行为。
- [x] 4. 完整验证与审查：Swift、Python、运行时与 HTTP/HTTPS 集成，补充 SSE 集成验证；release 打包签名，更新说明。

约束：2000 条、每侧 1 MiB、总保留正文预算 64 MiB；不修改系统代理/证书信任；不增加依赖。
审查重点：停止重启迟到事件、有界缓存、空正文/不完整流、连续压缩帧边界、切换请求后的异步结果错配。
快照：/tmp/star-raft-before-optimization（项目无 .git，直接修改当前目录，不创建仓库/提交）。

范围追加（用户批注明确授权）：
- [x] 5. 复制为 cURL：正确引用shell字符串、二进制正文按base64管道还原，截断/释放正文明确标识。
- [x] 6. 组合筛选：方法、状态类别/错误/进行中、域名与搜索词按AND组合。
- [x] 7. 二进制正文保存：保存已捕获原始sample，截断文案明确。
- [x] 8. 可选HAR脱敏：覆盖凭证头、敏感query、JSON/form递归字段；无法可靠识别正文省略payload并标记，完整导出仍保留。

进展：后台分行解码器3项回归已通过（先观察到缺失类型失败），Swift合计18项通过；运行时测试通过。正文/界面及新增功能并行实现中。

完成记录：27项Swift、16项Python、运行时、HTTP/HTTPS/SSE集成通过；独立审查的问题均补回归并修正；原生UI抓包/格式化/脱敏导出已实测，导出文件解析验证通过。完整记录见 docs/VERIFICATION.md。

追加：按用户Charles截图，将域名两层分组细化为origin→路径目录→请求叶子的原生OutlineGroup树。不同协议/端口分开，查询参数仅末级，重复请求保留。编码斜线不作为目录分隔，目录深度最多32层防止远端超深URL造成递归阻塞；目录不参与请求选择，叶节点保留flow.id。

追加（Charles式Inspector / Map Remote / Recording Settings）：
- Inspector：Overview名称/值表，Contents请求响应上下分栏，各有Headers/Query/Text/Hex/JSON/JSON Text/Raw；JSON树有界，复杂JSON不pretty避免内存放大；原生预览已验证表格与语法高亮。
- Map Remote：按顺序首条启用规则命中；source绝对HTTP(S) URL支持末尾路径*，target绝对URL保留后缀与原query，target query非空时覆盖；可保留Host，规则本机保存，动态仅对新请求生效；列表记录原URL，详情标注映射目标。
- Recording Settings：Include / Exclude规则单条开关，支持域名或协议://域名:端口（端口*表示任意），主机支持*.example.com（同时匹配根域及子域）；include空全部记录，exclude优先。按映射前原URL判断，新请求固定决定是否记录；不记录仍代理转发，路由规则独立。
- 配置文件proxy-settings.json一次原子写入，Swift和Python验证无效规则，文件变化按mtime重新加载；无效外部配置不破坏已加载规则。

追加：URL与JSON树双击父节点切换展开，箭头保留；左侧采用受控DisclosureGroup稳定ID，右侧JSON使用原生NSOutlineView（独立dataSource/target，避免接管SwiftUI内部事件）。父节点蓝色文件夹、叶文档图标，紧凑行距；原生预览分别验证双击展开与收起。
