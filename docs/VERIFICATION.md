# 验证记录 · 2026-11-25

环境：Apple Silicon / macOS 26.5，Swift 6.3.3，Conda star-raft / Python 3.12.16 / mitmproxy 12.3.1。

已完成：

- `swift test`：15 项，通过。事件合并、update/clear/evict、2000条限制、64MiB预算、HAR1.2字段/重复参数/二进制/截断/失败/未完成/编码后大小均有断言。
- `conda run --name star-raft python -m unittest discover -s engine -p 'test_*.py' -v`：8项，通过。压缩、正文截断、UTF8边界、二进制、早期request与update等。
- `./engine/tests/run-runtime-tests.sh`：通过。管道分块、诊断排空、有界诊断、停止重启、迟到回调、退出owned PID清理、真实端口冲突。
- `conda run --name star-raft python scripts/integration_proxy.py`：通过。实际HTTP与HTTPS、2860000字节gzip响应完整转发与1MiB捕获截断、慢上传在完成前显示request、完成后update、端口被占用时无ready。
- `./scripts/build-app.sh`：release构建、.app组装、ad-hoc签名与codesign verify通过。
- 实机桌面：启动星舟.app，点击开始，通过curl向其8080代理发送本机HTTP JSON请求；原生列表显示200、URL/耗时/大小，响应tab正确显示中文JSON及格式化。连接sheet显示实际局域网IPv4且运行时锁定端口。停止与退出有效。
- 实机HAR导出：保存对话框完成保存；解析文件确认status=200、wire bodySize=99及实际JSON正文。
- 独立代码审查：发现压缩正文的HAR bodySize错误，已通过新增wireByteCount修复并以红→绿测试验证；无其他重要发现。

限制：未连接用户实体iOS/Android设备，未验证其具体App的代理/证书信任行为。当前.app依赖本机star-raft环境，未做Developer ID公证/分发签名。

源码迁移和品牌更新：项目位于`/Users/feiwenchao/workspace/code/project/star-raft`，中文“星舟”、英文“Star-Raft”、可执行产品“StarRaft”。内部Swift target仍为BangCapture，不影响用户显示和打包产物。

## 本轮优化验证（2026-11-25）

- 已实施压缩连续帧与EOF完整性检查、SSE头部和限频正文更新、后台事件解码、筛选/正文格式化缓存、后台HAR导出及网络接口地址刷新。
- 新增复制cURL、方法/状态/域名组合筛选、正文保存、可选HAR脱敏；`⌘E`默认脱敏，完整导出仍可选择。文本正文保存为UTF-8，二进制按捕获字节保存；不完整正文拒绝生成回放命令。
- `swift test`：27项通过（原15项、3项事件流解码、9项FlowActions）。实际shell执行覆盖二进制字节、重复头、特殊字符引用及无命令替换副作用。
- Python单元测试：16项通过；新增多member gzip/多frame zstd同块及逐字节边界、4种压缩EOF、未结束SSE、200ms限频和尾随更新、进行中及中断正文标记。
- 运行时验证通过：分块、stderr排空、诊断上限、停止/重启、退出PID清理、迟到回调及真实端口冲突。
- HTTP/HTTPS集成通过，包含2,860,000字节压缩响应完整转发、慢上传及SSE连接未结束前观察到200和正文。
- 原生应用实际启动和停止代理，通过本机HTTP请求观察200及中文JSON格式化；方法/状态/域名筛选与新操作入口、接口名和刷新按钮可见。通过保存面板导出脱敏HAR，再解析文件确认header、query和JSON中的测试secret不出现，HTTP 200和正文内容仍可解析。
- 独立审查发现并修复cURL压缩头/未知编码/大正文argv限制及进行中正文误标；最终无阻断项。Swift严格并发构建无警告，release应用重新打包及临时签名验证通过。

本轮未连接实体手机；未对高并发吞吐量做量化基准。脱敏按常见字段规则，URL路径和自定义业务敏感字段仍需分享前核对。应用继续依赖本机Conda mitmdump，不是自包含发行包。

## 真机抓包卡死修复与域名树（2026-11-25）

现场：StarRaft PID 29404 持续占用约100%单核；`sample` 3秒的2184次主线程采样全部处于SwiftUI尺寸计算和CoreText排版，后台事件交付等待主线程。采样保存在 `/tmp/star-raft-hang.sample.txt`，没有导出用户抓包正文。

修复：网络正文预览最多8KiB、单行512字节、80行；URL与头值预览最多2KiB，列表路径和方法等也先限制再进入Text排版。显示预览截取提示，复制、保存、HAR仍使用完整捕获数据。避免只用lineLimit而仍让超长原字符串进入排版器。

左侧改为域名折叠树，域名按最近请求首次出现顺序展示，域名下保留所有URL记录与请求选择；大小写统一，同URL多次请求不合并，筛选结果驱动分组缓存。

`swift test`：32项通过，新增3项有界文本预览回归（1MiB单行、多行Unicode、短文本不变）、2项域名分组回归（大小写、重复请求、顺序、子域名）。修复前测试因缺对应实现失败，完成后全绿。

实际AppKit/SwiftUI排版验证：对1MiB单行、约2.4MiB混合Unicode和50万行输入，先经同一TextPreview再交给NSHostingView.fittingSize，耗时分别约8ms、3ms、1ms，无卡死。独立审查补齐Content-Type、方法Picker和scheme显示限制。旧用户进程未经确认未强制关闭；新版已替换磁盘应用包，需重启进程生效。

## Charles式URL路径树（2026-11-25）

按参考图增加原生OutlineGroup：协议/主机/端口为根，路径各段为可折叠目录，最后文件名或端点加query为请求叶节点。相同URL的多次请求保留独立flow.id选择；不同协议或非默认端口分组，%2F保持在同一段，根/尾斜线保留。原生树默认折叠，点击展开；筛选结果变化时以稳定目录ID维护层级身份。

新增3项URL树测试，先缺实现失败再实现通过，覆盖路径、query、重复记录、协议/端口、编码斜线、根/尾斜线、稳定ID及2000段极深路径（最多32层目录，不丢请求）。全量Swift测试35项通过，release应用重新打包签名通过。未关闭用户旧卡死进程，新界面需重启生效。

## Charles式详情、映射、抓包范围与cURL修复（2026-11-25）

- Inspector 拆为独立原生组件：Overview 紧凑名称/值表；Contents 请求/响应上下可拖动分栏，Headers、Query String、Text、Hex、JSON树、JSON Text、Raw 独立切换。JSON树区分类型且限2000节点/32层，复杂JSON在pretty前检查预算，40KB深嵌套回归不再放大到8MB。
- 原生隔离预览实际确认：概览表、请求参数表、响应JSON高亮、JSON对象展开和类型值。文本视口有界，可复制完整内容，未退出用户应用或清空其会话。
- Proxy Settings：本机配置文件`~/Library/Application Support/StarRaft/proxy-settings.json`，Swift验证后原子保存；Engine通过环境变量传给插件。Map Remote首条匹配、path后缀/query重写、可保留Host；Recording include/exclude基于原URL固定录制决定。未录制流显式透明stream，避免SSE延迟和大正文缓冲。
- 配置mtime/size热重载，非法配置保留前版并缓存失败签名，1MiB文件上限，拒绝非法端口/模式和未编码非ASCII。规则只作用新请求。原URL保留、mappedURL独立字段、HAR可脱敏两者。
- 原生隔离设置预览实际完成MapRemote新增与来源/目标编辑、Include通配位置新增及保存，再读取隔离目录配置JSON确认内容；未修改用户实际代理规则文件。
- cURL：新增`--compressed`并由curl协商Accept-Encoding；空GET不再生成base64管道和data-binary。实际生成的命令访问临时本机gzip服务，返回正常JSON文本，无上传正文。真实二进制响应仍应使用`--output response.bin`。
- Swift 48项测试通过；Python 23项通过。运行时验证通过，包含带空格配置文件路径环境传递；严格并发构建无警告。
- 真实HTTP/HTTPS/SSE集成通过，新增映射source.invalid至本机fixture、suffix/query/body/headers/Host、原URL与mappedURL、排除流透明转发、include/exclude、热更新。排除的SSE在EOF前收到首块、2.86MiB响应完整且无抓包事件。
- 本地release构建、应用组装与临时签名验证通过。代码审查发现的JSON放大、未录制SSE缓冲、Unicode映射运行错误均补失败回归再修复。

## 目录样式与双击展开（2026-11-25）

左侧URL树改为受控DisclosureGroup，按稳定路径ID保存展开状态，目录行双击切换，原箭头保留。父目录蓝色文件夹、URL请求文档图标，行距收紧；单行省略与完整URL悬停保留。

右侧JSON树采用独立原生NSOutlineView，父对象/数组文件夹、普通字段文档图标，20px紧凑斑马纹三列；原生doubleAction仅切换父节点，普通字段不折叠。更新数据时按稳定ID恢复展开与选择，节点不变不重载。没有更改SwiftUI内部target或安装全局鼠标监听。

原生隔离预览实际操作验证：左URL根节点双击展开、再双击收起、子目录双击展开；右JSON data对象双击展开、再双击收起、箭头单击展开均成功，并确认文件夹/文档图标及层级缩进。Swift 48项测试、严格并发构建和release打包签名通过。未关闭用户正在运行的星舟会话；重启加载新界面。

## URL选择回归修复（2026-11-25）

旧版实际复现：无预选请求的隔离原生预览，展开URL路径后点击末级请求，右侧仍停留欢迎页。原因是受控DisclosureGroup整体的selectionDisabled向子树继承，禁止了请求行选择。

修复：selectionDisabled仅作用目录label，末级请求显式selectionDisabled(false)，继续使用原生List selection/tag而非额外点击事件。相同无预选fixture重新验证：目录双击展开正常，单击末级URL出现原生选中高亮及对应Overview，切换Contents实际显示响应JSON。Swift48项测试、release构建与签名通过；未关闭用户原会话。

## Charles密度原生URL树（2026-11-25）

SwiftUI sidebar对行距调整仍保留系统留白，已将左侧换为独立NSOutlineView：无表头、fullWidth整行高亮、自定义18点行高+1点间距、14点层级缩进。目录蓝色文件夹、叶文档，单行省略，完整URL tooltip；移除旧SwiftUI List/DisclosureGroup实现。独立Coordinator维护选择绑定、双击父目录、展开/滚动恢复，数据签名只比较树结构/id/title/URL，不比较正文。

原生几何harness实际测量四层各行rect，相邻行pitch均19点；验证目录不可选、叶选择更新正确flow绑定。隔离应用以5条多级请求实测：文字单击切换两个不同URL对应Overview，common目录双击收起/展开正常；截图确认19点密度与窄缩进。Swift48项测试、严格并发构建、release打包及签名通过。

## 持续抓包与调试操作完整优化（2026-11-25）

引擎：identity共享正文采样，所有collector共享64MiB预算，先释放旧样本并标记engine-body-budget；终态snapshot构建后释放collector正文。JSON序列化及stdout写入独立线程，有界队列合并中间update，严重过载明确captureWarning并显示持续会话不完整提示，不阻塞网络loop。规则改按request.url实际目标匹配，Host单独保留。

资源验证：阻塞sink下1000终态submit约0.001367秒；队列计费7152/8192 bytes，warning计999丢弃。200个identity/gzip混合collector在64KiB测试预算下峰值49254 bytes，197次释放，全部释放归零。这些是受控压力测试，不能替代用户网络长时间压测。

UI：URL列表顶部节点ID+行内偏移恢复，全集ID清理展开状态，临时筛选不丢展开；独立native harness验证100叶+3px偏移，上方插入后锚点仍在原节点，19px行距保持，筛空再恢复目录仍展开。右键请求预填映射/排除草稿，须保存生效。

Inspector：仅按所选页签准备JSON/Hex/Raw，同一flow旧结果保留到新结果就绪，query独立缓存，JSON树保持可见；新flow不会混入旧缓存。TextSearch按完整来源后台查找，UI只显示UTF16安全有界窗口并高亮；JSON右键完整值按RFC6901 pointer按需解析而不复制到每个树节点。

会话：版本1 JSON .starraft，编码文件128MiB/2000记录上限；重复/空ID、时间端口、正文size/base64等校验，后台原子保存、限量读取打开；停止抓包才能打开，替换有确认、打开期间禁止start，成功后FlowStore预算重算。

实机隔离预览：12KB正文末尾FULL_SOURCE_NEEDLE（初始预览以外）搜索显示1/1并跳到命中；保存fixture会话，通过打开面板和替换确认恢复1条记录；请求右键进入含原URL的映射编辑器，取消不改配置；JSON右键名称/值/pointer菜单可见。预览数据全为自建fixture，未操作用户真实会话。

验证：Swift55项、Python29项全绿；严格并发构建无警告；运行时验证通过。实际32请求/8并发、每侧64KiB、双向4194304 bytes，32 request+32 response完整且无warning，初轮0.077秒。HTTP/HTTPS、长gzip、慢上传、SSE、MapRemote、Recording透传/热更新及端口冲突继续通过。独立审查发现open/start竞态和Raw二进制占位回归，均修正后复核无剩余重要项。

## Charles配置实际导入（2026-11-25）

用户明确指定`~/Downloads/Map Remote.xml`导入当前本机星舟。读取Charles toolEnabled、sourceLocation/destLocation、preserveHostHeader、enabled，转换并通过StarRaft ProxySettings.validate。通过当前运行星舟原生「导入配置」和「保存」完成：11条映射、10启用/1禁用、总映射启用，原2条Include和0条Exclude保持。随后重读本机proxy-settings.json确认数量/状态/范围一致；原配置备份proxy-settings.before-charles-import.json(0600)。没有重启或清空用户会话，规则对后续新请求热生效。

## 本机抓包开关与实际映射核验（2026-11-25）

本机抓包通过SystemConfiguration为启用网络服务设置HTTP/HTTPS代理。写入前原子保存0600恢复日志，停止/退出先恢复，失败保留引擎和恢复入口；仅恢复仍属于本应用的配置。外部修改冲突不覆盖，可在确认不再指向本机代理后显式保留外部配置。启动恢复、异常引擎退出和退出期间异步开启竞态已处理。HTTPS证书仅提供手动安装入口，不自动信任。

Swift58项测试通过，严格并发构建无警告，release打包和临时签名完成。原生安全harness验证无日志恢复/关闭、非法端口和损坏日志保护；隔离UI预览确认开关入口。未实际修改用户系统代理或证书信任，因此真实授权和系统写入后的恢复生命周期尚未实机验证。

当前用户运行中的8888代理收到无凭证HEAD测试`https://dev-app-gateway.leisu.com/v1/app/group/__star_raft_mapping_check__`，实际UI Overview显示Mapped To为`http://172.16.249.196:8000/v1/app/group/__star_raft_mapping_check__`，Complete、无错误、404；目标8000端口TCP可达，直接访问同一不存在路径也返回404。列表有意保留原始URL，映射结果在Mapped To显示。测试后恢复空搜索，未停止或清空用户会话。此测试不验证用户业务接口的路由或认证。

## URL树显示最终转发地址（2026-11-25）

按用户后续要求，左侧树改用mappedURL，未映射时回落原URL；目标协议、域名/IP、端口、路径、query及悬停内容一致。搜索和域名筛选同时接受目标地址与原地址。原CaptureFlow及flow:id不改，右侧Overview仍可对照原URL和Mapped To，映射/Recording配置继续按原请求创建规则。

新增回归覆盖HTTPS原地址映射到HTTP目标后与直连目标请求合并分组、目标路径/query、独立选择ID、原地址保留、目标IP/路径与原域名搜索。Swift60项测试通过。

## 本机抓包工具栏可读性（2026-11-25）

工具栏原生Toggle标签被系统隐藏且开关过大，改为独立可见「抓取本机请求」文字与small原生switch；保留开关无障碍名称，装饰文字不重复朗读，悬停说明本机HTTP/HTTPS范围、证书前置要求与关闭恢复行为。隔离原生预览截图确认文字可见、开关缩小，未启用或改动真实系统代理。release构建及临时签名通过。

## 系统证书指引与网络抓包图标（2026-11-25）

连接面板识别并显示当前macOS版本，证书安装入口打开独立说明sheet，列出添加登录钥匙串、始终信任、系统验证、开启本机抓包并重启待调试程序四步，以及真实CA路径和复制按钮。未生成CA时直接在说明页显示先开始抓包，并禁用打开按钮。手机平台继续由用户选择，不以Mac系统推断手机系统。

严格并发构建通过。隔离原生预览实测系统显示macOS26.5.0（与sw_vers一致），嵌套说明sheet、四步内容、缺少CA提示及禁用状态显示正常；未安装或修改证书信任。

AppKit图标生成脚本更新为深蓝底、青色网络节点与数据包、白色放大镜图案，生成16到1024像素iconset与icns，并目视检查大小尺寸。release打包后确认包内icns与源资产一致，签名验证通过。

## 工具栏紧凑布局（2026-11-25）

本机请求采用显示器图标、可见文字与small原生开关；规则和手机按钮使用明确图文及完整点击区，导出/清空保留tooltip和无障碍名称。开始/停止移至状态旁，避免窄窗口被右侧操作挤入折叠菜单。隔离原生预览实测1000与900宽，开始按钮和本机请求开关始终可见，其他操作由系统在窄窗口收进更多菜单。严格并发构建通过，未停止用户真实会话。当前用户进程启动时间早于前几轮界面更新，需保存会话后重启加载。

## 新请求向下追加与短暂提示（2026-11-25）

去除界面筛选后的倒序，使同目录请求按接收到的顺序向下追加。URL树通过全集flow ID判断新增，原生行背景保持约1秒浅色提示、随后渐隐，总计3秒；首次加载、响应更新及筛选恢复不重新触发。选中行保留原生选中色，减少动态效果开启时保持静态提示至到期。所有高亮共用一个弱引用计时器，无高亮时停止，销毁时清理。

Swift61项测试通过，新增响应更新和筛选不改变到达顺序的回归。严格并发构建通过；原生harness覆盖首次/新增/更新/筛选/到期/cleanup、19px行距及滚动锚点。隔离界面实际新增请求位于旧请求下方，截图确认浅色提示随后消失且原选择保持。未改动用户真实会话。

## 底部提示不遮挡页签（2026-11-26）

移除NavigationSplitView的底部safeAreaInset，改为外层VStack同级提示条，分栏使用剩余空间，提示按实际文本高度独立占位并用分隔线隔开。隔离Contents界面显示停止提示时，响应底部页签及详情状态栏均完整位于提示上方；关闭提示后内容恢复高度。构建、release打包及签名验证通过，未操作用户真实会话。

## 七项稳定性与交互优化（2026-11-26）

AppStore比较ID/最终地址结构签名，响应或正文更新复用全集/筛选树；筛选结果变化才重建。树叶剥离正文和头，避免缓存强引用使预算释放失效。退出先等待已开始的会话/正文/HAR写入，尚在文件选择时拒绝退出并提示；有未保存修订时提供保存快照退出、不保存退出、取消。修订递增以避免清空期间并发保存产生编号碰撞，正常保存从FlowStore取完整当前快照。

URLTree原生滚动跟随默认关闭，开启跟随最后可见请求，手动上滚暂停，折叠目录保持。映射复制菜单区分原始/最终URL及cURL，最终命令保留捕获的Host；排除菜单标明原始域名。SystemProxyManager只读status检查启用服务、双协议及PAC/SOCKS，开启期间每5秒监测异常并提示用户检查重新接管。连接面板自检CA存在/系统SSL信任/本机TCP端口/系统代理，不自动信任证书或更改代理。

打包使用干净同卷staging，签名后原子交换发布，上一版保留dist/.star-raft-previous.app，更早脚本管理备份移至废纸篓。子进程禁用Python字节码输出，防止包资源变化破坏签名。连续打包、失败保护及运行中的临时fixture进程交换后存活验证通过；不停止真实用户进程。

63项Swift测试通过，严格并发构建无警告，运行时验证通过。新增覆盖目标cURL/Host、树缓存不保留正文；native harness覆盖跟随启停、上滚暂停、程序滚动、折叠目录、原高亮/锚点/19px回归，以及代理配置/缺损证书/DER与PEM/本机临时TCP。隔离原生界面实测未保存退出提示并取消、跟随入口和自检四类结果。没有更改真实系统代理或钥匙串信任；真实网络切换后的监测及退出期间文件写入故障仍需长期实机使用补充验证。最终release包签名验证通过。

## 八项UI优化（2026-11-26）

工具栏开始/停止及连接与证书作为主要入口，本机请求保留小开关；规则、导出、清空合并更多菜单。连接面板本机/手机页分开，端口共享，高级引擎折叠，内容左对齐。空状态区分未启动/等待请求/无筛选结果并提供开始、连接、清除筛选入口。成功通知白名单4秒消失，错误、丢记录、代理提醒持续；不同源优先级显式判断，避免误关重要提示。

请求状态独立轻量字典驱动红色失败/橙色进行中/普通完成图标，只patch可见cell不reload树，保留选中与高亮。详情方法/状态/耗时/大小摘要，概览按地址/连接/时间/大小分组；中文标签保留英文tooltip。内容布局上下/仅请求/仅响应，AppStorage记忆0.2..0.8分割比例，可拖动及辅助功能调整，切换隐藏保留原视图状态。

68项Swift测试通过，严格并发构建通过。新增请求状态及通知策略测试，原生harness确认状态更新不更换Item、保留19px及选择。隔离界面实际验证本机/手机切换、摘要、仅响应/恢复分栏和中文页签；1000宽主要工具栏入口完整，900宽macOS将部分右侧操作收进溢出菜单，开始及连接入口仍可见。修正预览发现的重复阅读标签和面板居中问题。未操作真实会话或系统代理。

## JSON文本展开全部（2026-11-26）

JSON文本保留初始有界预览，底部增加展示全部内容/收起预览；展开使用完整已捕获的JSON文本，搜索在全文定位，换请求重置预览。同请求正文更新保留展开状态；复制/保存不依赖展开。语法着色改为仅按索引扫描紧邻空白，避免复制每个token后整个后缀；大于256KiB显示全文但跳过着色。

严格构建通过，隔离原生预览以300项JSON验证初始预览按钮、展开后包含末尾FULL_JSON_END_MARKER及完整标签、收起恢复提示。仅使用自建fixture，未操作用户会话。release打包验证通过。

## 高频操作与列表帮助（2026-11-27）

隐藏顶部产品标题；清空请求从更多菜单移为独立工具栏垃圾桶，空列表或打开会话期间禁用，⌘K保留。列表「跟随最新」改为「自动滚到最新」，信息图标改为可点击popover，解释自动滚动/上滚暂停/不展开折叠目录及记录正文保留上限。

严格构建通过。隔离原生预览确认顶部无产品名称、独立垃圾桶可清空fixture且随后禁用、点击i出现说明并可关闭；没有修改用户真实抓包会话。release重新打包。

## 星舟更名与WebSocket/MQTT消息（2026-11-27）

中文名改星舟，Info.plist显示名/权限说明、窗口/提示、源码及文档同步；Star-Raft、bundle ID、Conda环境、配置/CA目录保持兼容。打包发布星舟.app，成功后将旧星筏.app移至带UUID隐藏备份，不停止旧进程。

引擎新增ws/wss start/message/end hooks，消息增量输出；清空mitmproxy消息历史但不修改forward对象。每条64KiB捕获前缀，独立有界事件队列；MQTT协商子协议后按方向流式解析3.1/3.1.1/5，支持拆包/合包、PUBLISH Topic/QoS、订阅及控制包。16活跃解析连接、每方向256KiB未完成流、每条最多64包、payload4KiB/Topic512bytes/topics128，超限明确LIMIT/error且不影响转发。CONNECT解析字段不提取用户名密码；原始捕获仍可能含凭证。

Swift消息模型optional兼容旧会话，按flowID增量合并，普通snapshot不覆盖历史，clear/eviction后迟到消息不复活；每连接500条/4MiB、全局8MiB预算及丢弃计数，树不保留payload。停止/引擎失败/打开离线会话将open标关闭；HAR完整扩展含消息，脱敏剥除所有消息和关闭原因。

消息页提供方向/时间/type/size/摘要、文本与Topic搜索，选择查看JSON/文本/Hex、MQTT字段、原始消息以及复制保存，显示关闭和淘汰信息。隔离自建3条fixture实测PUBLISH的Topic/QoS1/packetID7/JSON payload、原始消息Hex与Topic过滤，未操作真实会话。

最终75项Swift、37项Python测试通过；strict concurrency无警告；runtime停止/重启/分块/子进程清理验证通过。原HTTP/HTTPS/SSE/MapRemote/recording热更新/32请求8并发4194304bytes回归通过。真实临时ws/wss/MQTT-over-ws/MQTT-over-wss四场景验证24双向增量消息、100KiB二进制原样转发但捕获限64KiB、MQTT拆包合包、close1000且无丢失warning。WSS使用临时CA双向信任验证，不关闭TLS验证，不改系统信任/代理。测试后清理临时进程与证书。

## 目录节点映射（2026-11-27）

目录和域名节点允许选择，独立保存目录选择，叶请求选择仍按flow ID，双击展开/收起不变。右键目录「映射此目录…」自动生成来源目录/*和目标目录/草稿，百分号编码及重复斜线保留；已映射目录可从保留子请求路径推导一致的原始来源，目标仍为显示目录。编辑确认后仍需保存代理规则才生效。76项Swift测试及strict构建通过；隔离原生UI选中域名、右键进入映射编辑器，实测来源https://socket.example.test/*和目标https://socket.example.test/自动填入，未保存到用户规则。release重新打包。

## 祖先目录提示与筛空布局（2026-11-27）

新增请求高亮沿当前树向上聚合至目录和域名，使用叶原始到达时间，不因响应/筛选延长；收起节点仍可显示。选中行保留原生选中色并在右侧加渐隐细条。原生harness确认收起域名高亮、首载不闪、响应/筛选不重启、3秒到期、清理/锚点/19px通过。

左侧列表/空状态统一包在撑满剩余高度的Group内，sidebar全高顶对齐，避免筛选无结果时整列内容垂直居中下沉。隔离原生UI输入域名wss导致无结果，搜索区固定顶部、状态栏底部，清除筛选后恢复目录。清空按钮在顶部左侧。release构建打包通过。

## 节点快捷录制规则（2026-11-27）

域名/目录/请求右键新增Recording包含和排除入口，进入相应类别编辑草稿；叶请求按原始域名，目录按可推导的原始目录/*预填，多来源或推导不完整回退显示路径并提醒核对。编辑器说明Include启用会收窄录制，Exclude优先，均需保存后生效。修正包含列表文案为“为空或全部禁用时录制全部”。strict构建通过；隔离UI实测域名右键两个入口、Include草稿位置https://socket.example.test/*，未保存用户规则。release打包通过。


## 2026-11-27 会话与长连接七项优化

- `swift test`：87项全部通过。覆盖活跃连接优先保留、全活跃硬上限诊断、新请求无法保留计数、映射完全遮蔽边界、HTTP/WS/MQTT组合过滤、暂停快照/消息导出。
- Conda `star-raft` Python unittest：41项全部通过。新增配置失败重试、SHA256成功/失败确认、无请求轮询、短暂读取失败恢复后重新确认。
- `swift build -Xswiftc -warnings-as-errors`、运行时验证、HTTP/HTTPS/SSE/MapRemote集成、ws/wss与MQTT over WS/WSS集成均通过。
- 隔离原生URL树harness验证跨域名实际最新请求定位、折叠祖先定位、手动上滚暂停、不抢选择；消息表格harness验证滚动跟随、选择保持及淘汰前缀后锚点/像素偏移保持（10项）。
- 隔离AppStore harness验证会话文件打开/最近记录/文件名/干净状态、ready不误标修改、打开过程中退出仍替换而非追加、抓包中拒绝文件替换、连接停止标记未保存、未知digest配置失败反馈。
- `packaging/Info.plist`及打包文档类型校验通过；`scripts/build-app.sh`生成`dist/星舟.app`，签名严格校验及包内addon一致性校验通过。
- 测试使用临时CA/端口/配置目录及隔离进程；未停止真实应用、清除真实会话或更改系统代理/证书信任。Finder双击的系统文件关联路由未做端到端交互测试，已验证声明与实际打开处理路径。

## 2026-11-27 筛选区布局整理

- 将筛选区独立为 `RequestFiltersView`：搜索、三个等分菜单、域名，固定三行；重置按钮内置域名行，状态变化不增加行高。
- 长筛选值单行截断，完整内容保留在菜单及悬停提示；菜单保留当前选中勾选状态与可访问名称。
- 严格debug构建通过；隔离NSHostingView在280、350、500pt宽度分别渲染默认及已筛选状态（6张），人工核对对齐、截断及重置按钮占位。仅布局修改，不新增重复逻辑测试。

## 2026-11-27 图片正文直接预览

- 请求/响应依据 Content-Type 添加「图片」页，图片内容默认选中；响应头稍后到达及切换请求均处理，用户主动切换其他页后正文更新不抢回。
- ImageIO从捕获字节解码，不访问资源URL。最长边2048px预览、源尺寸及像素总量限制；串行actor解码避免快速切换请求同时启动多个原生解压。透明棋盘、原始像素尺寸、实际格式及原始数据保存入口。
- 原生支持PNG/JPEG/GIF首帧、AVIF等；SVG及其他系统不支持的格式明确提示。正文截断/释放/损坏明确提示；额外校验PNG完整chunk边界，防止ImageIO将缺IEND的图片当完整内容。
- `swift test`：96项通过（新增9项，含AVIF实际执行、4096→2048缩略、PNG透明及64m像素预算拒绝）。严格debug构建、release打包及签名严格校验通过。
- 隔离NSHostingView渲染验证：URL为PNG后缀但响应为AVIF，默认选中图片页并正确显示240×144图片和透明棋盘。预览截图：`/tmp/star-raft-native-image-preview.png`。未重启真实应用或更改真实会话。

## 2026-11-27 启动自动抓包

- 正常应用启动由AppKit didFinishLaunching触发一次自动抓包；先等待初始化系统代理恢复，失败/退出/会话打开/引擎非stopped时不启动。
- 文件URL统一由AppKit delegate处理，移除SwiftUI重复入口；会话打开意图保持，即使文件解码完成或失败，文件启动也保持离线查看。视图重现与手动停止不会重复自动启动。
- 隔离真实AppStore与CaptureEngine、假引擎子进程验证：自动启动一次、手动停止不复启、不接管系统代理、正常及损坏会话文件启动均离线、恢复日志损坏阻止自动启动。测试使用临时目录和独立偏好键，不修改真实代理、证书或会话。
- `swift test`：96项通过；隔离harness严格编译通过；release打包及签名严格校验通过。未重启用户当前运行的星舟。

## 2026-11-30 底部会话提示节省空间

- 移除NavigationSplitView全宽底部safeAreaInset会话提示，避免同时占用左右两栏高度；现有请求状态栏垂直留白从10降为4。
- 未保存状态压缩为请求数量旁的圆点，提供无障碍说明；会话文件名/路径/保存状态移至状态栏悬停及原有ⓘ弹窗，保留文本选择和保存快捷键说明。
- 严格Swift构建及release打包通过；隔离原生980×620布局构建成功。未更改用户当前会话或重启真实应用。

## 2026-11-30 Map Local、编辑重发、断点与弱网

- Map Local：原始URL首条启用单文件规则优先于Map Remote；最大16MiB，推断/指定MIME和200–599状态；只读取普通文件，缺失/不支持返回明确502而非意外转发。HEAD与204/205/304空正文语义有测试。
- 编辑重发：详情「重发」菜单；重复头与二进制Base64保留、正文1MiB/头256与128KiB/URL16KiB等输入边界；禁用CONNECT/升级、截断或释放正文。系统curl禁用个人配置、使用当前代理/CA、无自动重定向、300秒超时，取消后终止自有子进程；响应写/dev/null不形成额外内存正文缓存。
- 请求/响应断点：新规则匹配原始位置，最多32挂起/缓冲阶段，1MiB以上自动流式放行、120秒自动继续；实例隔离0700控制目录、原子JSON命令、不接受其他UUID和非普通文件；待引擎确认后移除UI，拒绝时重新启用操作，重复提交不覆盖前命令。正文编辑后重算编码/传输框架，保留显式虚拟Host，合法字面*的具体URL可编辑。
- 弱网：延迟新请求、每连接上下行异步传输读限速，支持WebSocket/TLS；mitmproxy12.3.1适配，其他版本提示不可用但仍启用断点缓冲上限。Map Local合成响应不受下载限速，UI及README明确说明。32KiB/s时32KiB下载1.120秒，上行并回显2.043秒，WS回显2.041秒；同时小请求0.112秒，17MiB普通流式下载完整。
- Swift114项、Python53项全部通过；严格Swift构建与子进程运行时检查通过；现有HTTP/HTTPS/SSE/映射/排除/32并发与ws/wss/MQTT集成通过。
- 新增scripts/integration_debug.py验证实际MapLocal/双阶段编辑/带宽/延迟/并发/WS；integration_replay.py验证Swift重发精确二进制和重复/空头、HTTPS当前CA、HEAD、禁止重定向、屏蔽个人curlrc及取消；integration_debug_app.py验证真实AppStore/ReplayClient/CaptureEngine事件与原子命令往返，改目标服务/路径/Host/请求正文，改响应状态与正文、确认后清队列、重复动作保护、终止请求不达上游及控制目录清理。测试AppStore仅配置目录和偏好域替换为隔离目录，未修改业务逻辑。
- 原生渲染检查840×550规则面板、Map Local/断点/弱网页与本地映射编辑器；840×680请求编辑和请求/响应断点编辑界面均无裁切。未操作真实用户代理/CA/正在运行的应用或真实业务服务。
- release应用已生成dist/星舟.app，codesign严格验证和包内引擎与源码一致性检查通过。

## 2026-11-30 左侧节点统一调试右键菜单

- 域名/目录/请求节点统一提供Map Local、Map Remote、Recording包含/排除子菜单及Throttle全局弱网；明确弱网作用范围，右键配置不立即修改已生效规则。
- Map Local带入叶请求原始URL或反推目录来源并打开文件编辑器；Map Remote强制打开正确页签；Recording保留原始域名/目录语义。映射后域名节点只涉及单个原始来源时，即使路径前缀不同也可还原来源域名。
- 隔离NSOutlineView+NSMenu原生验证：域名/目录/叶子，所有菜单及子菜单performAction路由正确；旧选中项与右击目标不同时仍使用右击目标；缺失回调禁用、空白区域无菜单。
- 隔离AppStore验证Map Local原始URL/映射目录/映射域名、Map Remote页签与来源、Recording包含排除、Throttle全局设置、所有快捷操作保持规则未保存不生效。

## 2026-11-30 性能复查与实测修复

- 性能样本、负载说明、优化前后和取舍见docs/PERFORMANCE.md。修复批量事件逐行搬移、WS历史字节数重算、逐事件发布界面修订号、Map Local同步文件读取、断点finalizer残留、旧正文详情缓存及重复编辑验证。
- Swift117项、Python57项全部通过；严格Swift构建、引擎生命周期、HTTP/HTTPS/SSE、WS/WSS/MQTT、断点/映射/弱网与真实AppStore重发控制链路通过。隔离AppStore受控10,000事件样本确认额外发布10,000→0，随后批量仍发布数据；保存/修改/清空的未保存标记切换正确。
- 普通会话/正文/消息预算保持；消息字节缓存随淘汰和清空移除，不按历史流量无限增长。未修改用户系统代理、CA信任或真实抓包会话。

## 2026-12-01 界面反馈与调试交互整理

- 断点面板按ID保存请求/响应草稿和状态码，切换挂起项、关闭重开面板不丢编辑；新增未应用标记、120秒本地估计倒计时、提交中禁用编辑、结束清理。
- 规则面板区分未保存草稿与已保存配置的引擎状态；无修改禁用保存，加载失败允许重新保存。主界面规则入口持续显示待启动/等待加载/已生效/失败，并列出各类规则启用数量与快捷入口。
- 筛选条件使用强调色边框，底部显示匹配数/保留总数；详情保留cURL高频按钮，地址复制及映射cURL归入更多菜单，底部仅保留最终URL和原始/最终悬停对照，不再重复状态。
- WebSocket二进制默认Hex，JSON失败明确提示且原文保留；复制菜单区分原文/Base64和当前显示。新增4项纯格式化测试；Swift共121项通过，严格构建通过。
- 新增engine/tests/run-breakpoint-view-tests.sh隔离原生测试，验证草稿重建/切换/结束清理及倒计时；真实AppStore+引擎断点重发集成通过并新增已加载状态确认。未改变真实代理/CA或重启用户正在运行的应用。
- 原生布局QA：840×550规则面板草稿/未修改状态均完整；980宽工具栏容器中的真实规则菜单三状态完整可见。发现并修正系统Menu多Text标签会丢状态的问题，改为单个Label；完整ContentView窗口chrome缓存不可靠，未将其作为完整工具栏交互验证。release打包及codesign严格验证通过。

## 2026-12-09 按站点预览解密响应

- Swift 136 项、Python 64 项单元测试通过，覆盖解密规则的匹配顺序和本地保存。
- 进程集成测试覆盖两种语言的调用、二进制正文与请求上下文传递、拒绝截断正文、超时、输出上限和取消。
- JavaScript 使用 AES 已知向量校验明文。具体业务站点需在规则编辑器中用该站点的密文试运行。

## 2026-12-11 macOS 双架构及跨平台桌面入口

- 在 Apple Silicon 构建并校验 arm64 与 x86_64 两份独立 DMG。Intel 版的 Swift 主程序、JavaScript 解密器、Python 解密器和 mitmdump 均含 x86_64 架构。
- 在 Rosetta 中执行 Intel 包内组件，验证 AES、DES、临时 CA、HTTP/HTTPS、SSE、双向 WS/WSS 和 MQTT over WebSocket。此项验证运行在 Apple Silicon 上。
- Swift 138 项、Python 引擎 64 项测试全部通过。可移植界面验证包含 HTTP 响应检查、MQTT 消息选择和按连接清空。目标平台的构建任务另外执行已打包桌面及代理的启动测试。

## 2026-12-15 MQTT 消息对比

- Swift 142 项和 Python 69 项测试通过。覆盖同一帧内多条 PUBLISH、交错的业务 ID、同 Topic 无历史消息、忽略时间戳，以及截断预览。
- Apple Silicon 版完成应用打包及内置代理 HTTP 转发检查，Intel 版完成 x86_64 Release 编译。
- 在本机用合成消息验证 macOS 右键菜单可选择同一帧中的第二个 PUBLISH 并显示其字段变化，控制报文无对比入口。Windows/Linux 共用 Tk 界面的消息对比冒烟测试在本机通过。

## 2026-12-15 桌面更新检查与发布

- Swift 147 项、Python 73 项、发布清单 2 项通过。模拟更新源验证稳定版排序、按系统和架构选择下载、错误清单、文件大小与 SHA-256 不一致、取消下载。发布清单测试覆盖缺包和标签不匹配。
- 本地使用隔离偏好设置验证 macOS 更新窗口、跳过后手动检查、更换地址和关闭自动更新。Windows/Linux 共用 Tk 界面通过本机模拟检查和下载验证。
- Apple Silicon 与 Intel 两份 macOS DMG 已通过镜像及内置引擎验证，应用短版本号均为 0.1.0。Intel 包在 Rosetta 下验证。尚未通过正式标签发布或在原生 Windows/Linux 上验证线上更新。

## 2026-12-15 容量、检索与 MQTT 工作台

- 本机 Swift 验证覆盖组合查询、嵌套 JSON、Topic 通配符、收藏淘汰、601 条消息会话往返和跨 Topic 指定基准对比。
- 可移植模型测试分别触发行数和字节预算，再验证全活跃连接硬上限。合成 10 万请求与 10 万消息，检查保留计数、连接和收藏。该测试不含网络和绘制开销。
- 本机 Tk 冒烟测试通过。原生系统安装、长时间运行及签名公证另行验证。

本机 Swift 156 项、引擎及可移植模型 77 项、发布清单 2 项通过。五组隔离集成脚本验证转发、长连接、重放、弱网、映射、断点与原生界面调用。补充会话密码与完整性校验、cURL 文本解析、JSONPath 及批量删除保留新记录和活跃连接的回归测试。

## 1.0.0 本地候选构建 · 2026-12-15

- 本机 Swift 161 项、Python 82 项及发布清单 2 项全部通过。Python → Swift → Python 密码会话互读通过，共享样本包含收藏、原生 MQTT 连接和发布报文。
- 本地隔离服务分别验证原生 TCP 和 TLS 连接的双向转发、分包解码与关闭事件。通过 WS/WSS、重放、断点 UI、运行时和 Python/JavaScript 解密进程检查。
- 已生成 arm64 和 x86_64 临时签名测试 DMG，校验镜像、内置 HTTP 转发、应用签名完整性、引擎源码一致性及短版本号 1.0.0。Intel 组件在 Rosetta 环境验证。此轮未执行 Developer ID 签名、Apple 公证及线上更新。
- Swift 模型连续写入 10 万条消息，保留最近 500 条。保存、清空再读取后核对消息顺序、淘汰计数与保留字节数。测试另覆盖排除录制的原生 MQTT 连接释放历史、未展开的请求模板与断点编辑隔离。

## 1.0.0 发布与后续使用统计接入 · 2026-12-15

- 标签 `v1.0.0` 指向 `0c2b0a7`，四个平台构建和发布任务均通过。已核对 GitHub Release 文件元数据、`latest.json` 与 `checksums.txt` 的大小及 SHA-256，使用下载的清单验证 Windows、Linux 旧版更新解析。默认下载地址在本地网络超时，清单通过 GitHub 资产 API 获取。
- 使用统计在该标签之后接入。Swift 164 项和 Python 86 项通过，另通过 Tk 界面冒烟测试。模拟响应覆盖默认关闭、并发安装 ID 创建、重试请求一致性、限流等待、不可重试错误和撤销同意。线上路径空 JSON 探测返回 HTTP 404，尚未验证实际入库。

## 2026-12-17 实时分析和录制

- macOS 本地 `swift test` 通过 172 项。新增分卷、配额、过期清理、分页、损坏尾行、速率、请求固定与折叠、表格筛选和 CSV 测试。
- `python -m unittest discover -s engine -p 'test_*.py'` 通过 93 项。`python -m portable.app --ui-smoke-test` 验证暂停、恢复、重复请求折叠、标记、工作台和独立详情窗口。Tk 使用本机环境运行。
- `python scripts/integration_debug_app.py` 用本地 HTTP 服务核对暂停时请求仍转发，恢复后两次相同请求保留在原列表中，开启折叠后只显示一次。`scripts/integration_socket.py`、`scripts/integration_mqtt.py`、`engine/tests/run-session-interop.sh`、`engine/tests/run-runtime-tests.sh` 均通过。
- 本地 AppKit 布局检查采用 42 条 UNSUBACK，消息视图高度 420、480、820 点，详情工具栏均保留 34 点。尚未在 Windows/Linux 实机验证，也未执行长时间满配额录制压测。

## 2026-12-17 崩溃上报

- 177 项 Swift、98 项 Python 测试通过，Tk 界面自检和引擎运行时测试通过。使用模拟 IPS、Python 隔离子进程未捕获异常和模拟 HTTP 响应验证授权、补报、去重、字段过滤及重试。
- Swift 与 Python 各两份样本通过本地 SudoThink `crash_validator`。线上只用空对象验证路由，返回 HTTP 422 `invalid app_id`，未提交有效测试事件，未验证生产入库和后台展示。

## 2026-12-20 macOS Developer ID 签名与 Apple 公证

- 在 Apple Silicon、macOS 27.2、Xcode 27.3 上通过 Xcode 自动签署并公证 1.0.0 的 arm64 和 x86_64 应用，Intel 版在 Rosetta 下验证。两个应用均通过 `codesign --verify --deep --strict`、`xcrun stapler validate` 和 Gatekeeper 检查，来源均为 `Notarized Developer ID`。公证票据装订在应用内，外层 DMG 未单独签名或公证。
- 挂载并校验两份 DMG，检查应用标识、版本、源码资源、安装快捷方式和镜像校验和。复制到隔离目录并添加下载隔离标记，两个应用均通过 `syspolicy_check distribution`。逐一核对 arm64 的 107 个和 x86_64 的 111 个 Mach-O 文件的 Developer ID、团队、时间戳和架构。
- 两个版本的 JavaScript 和 Python 解密器、临时 CA 生成、本地 HTTP 转发和响应捕获通过。Intel 版内置引擎首次公证后在加载 `ctypes` 时未能启动。仅为 x86_64 的 `mitmdump` 恢复上游的 `allow-unsigned-executable-memory` 权限后重新签名公证，运行验证通过。主应用无需此权限。
- 177 项 Swift、98 项 Python、2 项发布清单测试通过。隔离构建验证默认临时签名。正式签名检查拒绝临时签名、错误团队和资源被修改的副本。五项 GitHub 凭据逐一留空时均在操作钥匙串前停止。
- 模拟 Xcode 处理中的重复查询、导出失败和内容损坏，确认不重复上传且已提交的归档在失败时保留。模拟钥匙串公证拒绝、票据和 Gatekeeper 校验失败，旧镜像保持不变。未使用真实的可导入私钥运行 GitHub 标签发布，未创建新版 Release。

## 2026-12-20 星舟 1.0.1 发布前校验

- 两个 Mac 安装包内的 1.0.1 应用已由 Xcode 签名、公证并装订票据。只读挂载后核对团队、架构、版本、标识、内置资源和签名，Gatekeeper 对两者均返回 `Notarized Developer ID`。Intel 版在 Rosetta 下验证。外层 DMG 仅作容器。
- 从分支构建 `50595815405` 获取 Windows 和 Linux 安装包，核对 GitHub 构建附件摘要、包内版本、启动程序、代理引擎和抓包脚本。四个平台的安装包均通过 1.0.0 更新器的本地清单解析和文件校验。
- 177 项 Swift、98 项引擎测试及 6 项发布清单和草稿校验测试通过。错误的开发团队、架构、镜像版本、清单摘要、包内版本和被修改的附件均无法通过发布前检查。
