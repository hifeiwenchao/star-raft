# 星舟 · Star-Raft

星舟是桌面网络抓包工具，可查看手机和本机的 HTTP/HTTPS、WebSocket、MQTT over WebSocket 及原生 MQTT 流量。

## 桌面版本

| 平台 | 安装与启动 |
| --- | --- |
| macOS 14+，Apple Silicon | 打开 Apple Silicon 版 DMG，将星舟拖入「应用程序」。 |
| macOS 14+，Intel | 打开 x86_64 版 DMG，安装步骤与 Apple Silicon 相同。 |
| Windows x64 | 解压 StarRaft-windows-x64.zip，运行 StarRaft.exe。 |
| Linux x86_64 | 解压 StarRaft-linux-x64.tar.gz，在图形桌面运行 StarRaft/StarRaft。构建基线为 Ubuntu 22.04。 |

Windows 和 Linux 版提供请求树、搜索、请求与响应查看、WebSocket/MQTT 消息查看与清空、MQTT 发布消息对比、CA 证书导出。启动后可将浏览器或系统 HTTP/HTTPS 代理手动设为界面显示的本机端口。手机接入时启用「允许局域网设备连接」。两个平台的构建包可在 GitHub Actions 的桌面构建任务中获取。

## 检查更新

macOS 正式版在「星舟 → 检查更新」中选择「立即更新」，星舟会下载并验证新版，在原位置安装后自动重新打开，无需拖动应用。若有未保存的抓包会话，退出前会询问是否保存。请从有权限更新的安装目录启动星舟。使用 1.0.2 或更早版本时，首次升级到支持「立即更新」的版本仍需手动安装一次。

Windows 和 Linux 在「帮助 → 检查更新」中操作。下载并校验后会打开压缩包所在目录，保存会话并退出旧版后再手动替换。

默认每天自动检查一次。可查看更新说明、跳过当前版本或稍后提醒。手动检查仍会显示跳过的版本。所有平台均从提示中对应的版本标签下载安装包。若期间又发布了新版，重新检查即可获取最新提示。

可在 macOS 检查窗口或 Windows 和 Linux 的「帮助 → 更新设置」里开启或关闭自动检查。详见[发布与更新](docs/UPDATES.md)。

## 意见反馈

在 macOS、Windows 和 Linux 选择「帮助 → 意见反馈」。填写文字或添加图片，邮箱选填。点击「提交反馈」后，星舟将反馈发送至服务器。提交成功后可复制回执编号。关闭窗口会清除本机草稿，后续不会自动补发。

最多添加 3 张静态 PNG、JPEG 或 WebP，每张不超过 5 MiB。选图时只在本机预览和去除元数据，确认图片可以公开展示后才上传。持有公开链接的人无需登录即可查看图片，请提前遮挡账号、凭据和个人信息。详见[使用指南](docs/GUIDE.md#意见反馈)。

## 隐私与诊断

在 macOS 打开「星舟 → 隐私与诊断」，在 Windows 和 Linux 打开「文件 → 隐私与诊断」。使用统计和崩溃报告**默认均关闭**，可分别开启或关闭。旧版的自动发送设置不会沿用，旧的待发报告会清除。首次启用任一项时复用已有的星舟安装 ID，没有时才在本机随机生成。

两项都通过 HTTPS 直连 `api.feiwenchao.com`。关闭任一项即停止该项的发送和重试，并清除对应的本机待发记录。不会删除系统保存的诊断文件。意见反馈独立于这两个开关。

### 使用统计

勾选「发送使用统计」后，从下次正常启动起，桌面主进程每次在后台发送一条 `startup` 事件。

- 启动事件仅含 `app_id`（`star-raft`）、`installation_id`、`event_id`、`event`、`version` 和 `os`。不发送抓包内容、设备序列号、账号或文件路径。
- 服务端按首次收到有效启动的安装 ID 统计安装量，按事件 ID 去重，按上海自然日计算活跃安装实例。统计仅覆盖成功上报的实例。跨天连续运行不会额外产生启动事件。按接口约定，事件明细保留 30 天，安装记录和每日活动长期保留。
- 超时设为 2 秒。仅网络错误、429 和 5xx 最多再试两次，按 5 秒、30 秒退避并加入随机延迟，遵守更长的 `Retry-After`。重试复用原请求，退出即丢弃。部署时需在服务端启用 `star-raft`。

### 崩溃与异常报告

勾选「自动发送崩溃与异常报告」后立即生效，用于定位故障。按接口约定，服务端保留 30 天异常明细，问题汇总长期保留。

- 异常报告与启动统计共用随机安装 ID，每次异常单独生成事件 ID。报告包含版本、系统类别、发生时间、预定义异常描述和模块，可能包含信号、退出码、程序内栈偏移或模块行号。不会附带原始日志、抓包数据、文件路径、局部变量或异常原文。
- macOS 下次启动时只检查本次开启后发生的星舟崩溃，不补报首次开启前或关闭期间的 `.ips` 报告。Windows/Linux 在 Python 异常钩子安装后暂存主线程未捕获异常，下次启动补报，线程和 Tk 回调异常按可恢复异常处理。各端会报告运行中抓包引擎的意外退出。强制结束、系统未生成报告以及 Python 无法接管的原生崩溃可能没有记录。
- 本机队列最多保存 20 条事件，每次启动最多补报 5 条。启动和处理事件时清理超过 7 天的记录。成功确认后删除事件，限流时遵循 `Retry-After`，断网和服务端故障时延迟重试，其他被拒事件暂停发送直至清理。

## macOS 原生版主要功能

- 域名 / URL 树形浏览，收藏与备注、跨请求正文搜索、请求对比及慢请求统计。
- WebSocket 连接诊断、双向消息查看、客户端消息编辑重发与 MQTT over WebSocket 解析与发布消息对比。
- 按环境切换映射、录制、Rewrite、断点与弱网规则，也可直接从响应创建 Mock。
- 按域名或接口配置 Python / JavaScript 解密脚本，在响应详情中切换原文与明文。
- 复制 cURL、保存正文、导出 HAR，以及保存 / 打开 `.starraft` 会话。

## macOS 快速开始

在「关于本机」查看芯片类型，选择对应的安装镜像。安装包内置抓包引擎及运行环境。打开 `星舟.dmg`，将「星舟」拖入「应用程序」即可。

从「应用程序」打开星舟后自动开始抓包，在 **连接与证书** 中选择设备：

- **手机 / 平板**：与 Mac 接入可互通的局域网，将 Wi-Fi HTTP 代理设为面板中的 Mac 地址与端口（默认 `8080`），再访问 `http://mitm.it` 安装并信任 CA 证书。停止或退出星舟后，关闭手机手动代理。
- **这台 Mac** 可直接开启「抓取本机请求」调试 HTTP。调试 HTTPS 时，先在「本机 HTTPS 证书与安装…」核对 CA 指纹。若尚未信任，确认安装并完成 macOS 授权。星舟仅为当前用户设置 SSL/TLS 信任。已信任时无需重复安装。

关闭抓包或正常退出会恢复原系统代理，证书信任仍会保留。若在 1.0.1 遇到 `-25294`，请升级至 1.0.2 或更高版本后重新检查信任状态。详见[本机 HTTPS 证书与故障排查](docs/GUIDE.md#本机-https-证书)。

抓包记录默认保存在内存中，退出前可用 `⌘S` 保存会话，之后用 `⌘O` 打开。也可在「抓包 → 自动恢复」开启本机恢复快照。会话、完整 HAR 和 cURL 可能包含凭证，分享前请核对；HAR 支持脱敏导出。

## 开发与构建

Windows 和 Linux 可用带 Tk 的 Python 3.12 环境安装 mitmproxy 12.3.1、pycryptodome 3.23.0 和 Pillow 13.0.0 后执行 `python -m portable.app`。在目标系统运行 `python scripts/build-portable.py` 可构建独立分发包，需要 PyInstaller 6.16.0，Linux 无图形环境时还需要 Xvfb 和 xauth。

上报接口、反馈提交流程和重试规则见[客户端接入说明](docs/TELEMETRY.md)。

macOS 原生版需要 Xcode / Swift 5.9+ 和 Conda。在项目根目录执行：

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

运行 `./scripts/build-dmg.sh` 生成 `dist/星舟.dmg`，Intel Mac 上输出到 `dist/x86_64/星舟.dmg`。构建会下载并校验固定版本的官方引擎。默认采用临时签名，供本机测试。

### macOS 公开分发

在 Xcode 登录有 Developer ID 签名权限的 Apple 开发者账户。将示例中的 `TEAMID1234` 替换为团队的 10 位 ID 后运行以下命令。

```sh
STAR_RAFT_XCODE_TEAM_ID=TEAMID1234 ./scripts/build-dmg.sh
```

Xcode 会自动签署应用并向 Apple 提交公证。脚本验证应用内的公证票据、Gatekeeper 评估结果和内置程序后再制作镜像。此方式的签名和票据位于 `星舟.app`，外层 DMG 仅用于打包。

如需同时签署 DMG，使用本地 Developer ID Application 身份和公证配置。GitHub 正式标签构建也要求完整的签名与公证凭据。两种签名方式、Intel 交叉构建和校验命令见[发布与更新](docs/UPDATES.md#macos-发布配置)。

## 使用边界与文档

仅捕获遵循 HTTP/HTTPS 代理的流量；不绕过证书锁定，原生 TCP/TLS MQTT 需单独开启反向代理，不支持绕过代理的 QUIC/UDP。正文和长连接消息有捕获与保留上限，详见使用指南。

- [详细使用指南](docs/GUIDE.md)：证书安装、连接排查、规则说明、快捷键与功能限制。
- [验证记录](docs/VERIFICATION.md)：测试与集成验证。
- [性能说明](docs/PERFORMANCE.md)：性能优化与测量结果。

源码主要位于 `Sources/`，抓包引擎位于 `engine/`，构建和集成脚本位于 `scripts/`。

## 容量与检索

默认保留 5,000 条请求，每个长连接最多保留 2,000 条消息或 8 MiB，先达到的限制生效。请求数可调至 20,000 条，单连接可调至 10,000 条或 16 MiB。macOS 默认消息总预算 32 MiB，Windows 和 Linux 默认共用 96 MiB 请求及消息预算。原有自定义配置继续生效。

在 macOS「抓包 → 性能与存储」或 Windows/Linux 请求列表上方的「容量」配置保留上限。清空全部或重启后生效。达到上限时优先保留活跃连接，其次是收藏。所有记录都受硬上限约束。收藏可随 macOS 会话保存，清空时可选「清空未收藏请求」。会话文件上限为 128 MiB。打开会话时可按需临时提高总容量，清空全部请求后恢复原设置。Windows/Linux 的新连接仍按配置保留消息。

搜索栏支持空格组合与减号排除。例如 `method:POST status:>=400 duration:>1s -host:example.org`、`size:>1mb type:json json:data.0.id`、`body:关键字`、`is:favorite`、`-is:static` 和 `topic:device/+/status`。时长默认毫秒，大小按响应正文的字节数。macOS 可保存常用查询，查询内容以明文存于偏好设置，请避免保存凭证。

macOS 的「筛选 → 状态 → 失败」与请求树红色状态、`is:error` 一致，包含 HTTP 状态码 ≥ 400 或发生网络错误的请求。只想查看连接、超时等错误时，选择「网络错误」。

`protocol:ws` 包含普通 WebSocket 和 MQTT over WebSocket。`protocol:mqtt` 同时包含原生 MQTT、MQTTS 和 MQTT over WebSocket。只看原生连接可用 `protocol:mqtt -protocol:ws`。`topic:device/#` 会逐项匹配发布、订阅和取消订阅中的 Topic。清空连接消息后，请求树和匹配数会同步更新。

macOS 的「MQTT 工作台」实时显示 Topic、订阅记录和字段变化，支持跨连接对比。Windows/Linux 在「录制与分析」查看分组统计。各端支持暂停录制、长连接速率统计、请求固定与合并、独立详情窗口、选中复制和 JSON 数组表格。可选的磁盘录制默认关闭，开启后明文保存捕获帧，详见[使用指南](docs/GUIDE.md#实时分析与磁盘录制)。

macOS「抓包」菜单可加密保存 `.starraft`，或单独保存收藏、保存不含正文与消息的副本。加密使用 PBKDF2-HMAC-SHA256 和 AES-GCM。密码无法找回。打开或保存加密会话后暂停生成自动恢复快照，原有明文文件不会随之加密。

## 接口和正文工具（macOS）

- `⌘N` 新建请求，`⌘⇧R` 编辑选中的请求，`⌘⇧C` 复制 cURL。可导入含 `-X`、`-H`、`-d` 的常用文本 cURL，文件和管道不支持。导入后核对内容，点击发送才会重放。
- 接口模板可引用 `{{baseUrl}}`。在「变量与环境」输入字符串值的 JSON 对象并展开变量，重新选择模板即可换环境。集合和环境可手动导出为明文 JSON，重发历史仅在内存保留最近 20 条。
- JSON 树右键可复制 JSONPath、展开或折叠、预览时间戳、Base64 和嵌套 JSON。响应解密支持并排查看、试运行计时、脚本模板和规则文件导入导出。导入规则默认停用，审查脚本后再启用。

在「请求分析 → 请求瀑布图」查看请求时序、状态和大小。可调整列，勾选「仅 ≥ 1 秒」定位慢请求，按住 ⌘ 或 Shift 多选后导出完整 HAR 或删除。删除会跳过活跃连接。

## 原生 MQTT（TCP 与 TLS）

三端均可额外开启一个仅绑定 `127.0.0.1` 的反向代理。先停止抓包，在 macOS「连接与证书 → 这台 Mac」或 Windows/Linux 顶部填入 `mqtt://broker.example.org:1883` 或 `mqtts://broker.example.org:8883` 与本机监听端口（默认 `11883`），再开始抓包。客户端连接本机监听端口。TLS 调试需要客户端信任测试 CA，并使用与上游证书匹配的服务器名称。上游证书仍会校验。地址留空关闭，仅本次运行有效。只用于获授权的测试客户端和服务器。

原生连接按 TCP 数据块展示，分片和合并报文由 MQTT 解码器重组。完整原始数据可能包含认证信息，连接不支持 WebSocket 重发。原生和 WebSocket 共用 32 个并发 MQTT 解码器，超限时仅展示原始数据。

「抓包 → 自动恢复」可以设定恢复有效期。可选每隔至少 5 分钟归档发生变化的明文恢复快照，保留最近五份。已有归档不受会话密码保护，敏感调试前可用「清理本机历史和归档」删除。状态栏显示最近一个完整自然秒接收和发出的 MQTT 报文总数。`is:mock`、`is:rewrite` 和 `is:breakpoint` 分别筛选本地映射、改写和断点记录。

Windows/Linux 可用「文件」菜单打开、保存或加密保存 `.starraft`。打开前需停止抓包。消息页右键可指定 PUBLISH 基准，跨 Topic 对比。文件菜单按当前筛选导出 JSON 或 CSV，导出单位为完整消息帧，可能包含同一帧的其他报文。请只打开可信会话文件。
