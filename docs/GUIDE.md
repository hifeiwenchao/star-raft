# 星舟使用指南

[返回项目首页](../README.md)

简洁的 macOS 原生 HTTP/HTTPS 接口抓包工具。SwiftUI 提供桌面界面，mitmproxy 负责代理和 TLS；手机通过 Wi-Fi HTTP 代理接入。

## 快速开始

打开安装镜像，将星舟拖入「应用程序」，然后打开星舟，完成启动检查后自动开始抓包，再点 **连接与证书 → 手机 / 平板**。

1. 手机和 Mac 接入可互通的局域网，关闭手机上与本工具冲突的 VPN/代理。
2. 在连接面板复制 Mac 的局域网 IPv4 地址。手机 Wi-Fi 的 HTTP 代理选择“手动”，填写该地址及端口（默认 8080）。不要填写 `127.0.0.1`。
3. 在手机浏览器打开 **http://mitm.it**。按设备平台安装证书，然后打开要调试的 App。
4. 在左侧选择请求，右侧查看概览、请求头/参数/正文、响应头/正文。搜索支持 URL、域名、HTTP 方法、状态码，并可组合限定方法、状态类别和域名。导出 HAR 仅导出点击时的筛选结果快照。
5. **停止或退出星舟后，关闭手机的手动代理**，否则手机会无法联网。

### iPhone / iPad

用 Safari 通过已设置的代理打开 `http://mitm.it`，下载 iOS 证书。前往“设置 → 通用 → VPN 与设备管理”安装描述文件，然后在“设置 → 通用 → 关于本机 → 证书信任设置”开启对应 CA 的完全信任。重启被调试的 App 后重试。

### Android

通过已设置的代理打开 `http://mitm.it` 下载证书，在“设置 → 安全/隐私 → 加密与凭据 → 安装证书 → CA 证书”中安装（不同品牌路径不同）。Android 7+ 的 App 往往不信任用户 CA；自有 App 请在调试版本的 Network Security Configuration 中允许 user CA。证书锁定的 App 也需要自有调试版本配合。

### 连不上时

- 确认地址与端口一致，Mac 没有休眠；有多个地址时优先选与手机同网段的地址。
- 访客 Wi-Fi/AP 隔离可能阻止设备互联；换到可互通的网络。
- 若 macOS 请求允许本地网络或防火墙入站连接，允许星舟/抓包引擎接收手机连接。
- 安装版自动使用内置引擎；如报告内置引擎缺失，请从安装镜像重新复制完整的星舟应用。
- 端口已被占用时先停止代理，再改为其他大于 1023 的端口。
- HTTPS 握手失败时，先用手机 Safari/Chrome 访问普通 HTTPS 网页区分证书问题与 App 的证书锁定。

## 请求分析与规则

- 在「更多操作 → 请求分析」打开当前会话快照。可比较两条请求的参数、重复请求头、响应和 JSON 字段，按名称忽略时间戳等字段；也可搜索请求与响应正文，或查看按域名、路径汇总的耗时、流量及错误，并跳回请求详情。
- 在左侧右键请求，选择「标记…」添加收藏、颜色和备注。左侧「筛选」可按收藏、颜色或备注过滤请求，标记随会话保存。
- 右键请求选择「从响应创建 Mock」，选择保存位置后检查 Map Local 草稿并保存规则。
- 代理规则面板支持新建、复制和切换环境。Rewrite 可按原始请求位置设置或删除 Header、查询参数或 JSON 字段，JSON 字段使用 JSON Pointer（例如 `/data/status`）。配置保存在对应环境中。

## 功能与边界


- 原生分栏窗口，自适应浅色/深色外观。正常启动自动开始抓包，先等待异常退出后的代理恢复检查；恢复失败时保留提示。手动停止后不会自行重新启动，双击会话文件保持离线查看。
- 工具栏主要入口为开始/停止、本机请求及「连接与证书」，清空请求独立位于顶部左侧，「更多操作」集中代理规则和 HAR 导出。「连接与证书」区分这台 Mac 与手机/平板，自检及本机 CA 安装位于本机页，高级引擎设置折叠显示。
- 主界面「规则」入口显示待启动、等待加载、已生效或加载失败，并可跳转各类规则及查看启用数量；规则面板明确区分未保存草稿和已保存配置的引擎状态，加载失败时可重新保存重试。左侧搜索框旁的「筛选」显示已启用的组合条件数，列表底部显示匹配数和保留总数。
- 请求树以红色标识失败、橙色标识接收中，选中与新请求高亮分别处理。详情顶部显示方法、状态、耗时和响应大小；「内容」支持上下分栏、仅请求、仅响应，阅读布局和分割比例自动记忆，中文页签悬停显示英文术语。普通成功提示 4 秒后消失，错误及需要处理的代理提醒持续保留。
- HTTP/HTTPS 请求实时查看，组合筛选、后台 JSON 格式化/原文、复制为 cURL、正文保存和 HAR 1.2 导出。SSE 等长响应在结束前也会显示响应头及限频更新的正文。
- HAR 菜单提供脱敏与完整两种导出，`⌘E` 默认脱敏。脱敏处理常见凭证头、敏感 URL 参数、JSON/表单字段；无法可靠解析的正文会省略内容并保留大小。自定义字段及 URL 路径中的业务敏感信息仍需在分享前核对。完整 HAR 与 cURL 包含原始凭证，请妥善保存。
- 图片类型正文在「内容」中默认打开「图片」预览，按 Content-Type 识别而非 URL 后缀；使用系统原生解码（PNG/JPEG/AVIF 等，动图只显示首帧），透明区域显示棋盘背景。大图后台缩小至最长边 2048 像素，保存仍使用原始捕获数据。过大、截断、已释放及系统不支持的格式（含 SVG）明确提示并保留原始数据入口。
- 正文保存仅包含已捕获的部分；达到 1 MiB 上限或释放正文后，无法恢复未保留的数据。压缩数据损坏或不完整时明确标记，并可保存收到的原始压缩数据。
- 右侧采用 Charles 式 Inspector：概览在 URL 下方按需显示转发地址和错误信息，连接、计时及传输大小可展开查看；内容页可同时或单独查看请求和响应；支持 Headers、Query String、Text、Hex、JSON 树、JSON Text 和 Raw。复杂 JSON 保留原文而不强行格式化，避免内存膨胀。
- 顶部「代理规则」（`⌘,`）可配置 Map Remote、Recording、Map Local、断点和弱网。配置支持导入/导出 JSON，保存后由引擎确认实际加载，面板区分等待、成功与失败；失败保留上次有效规则并自动重试。取消不会生效。
- Map Remote 按顺序使用首条启用规则；完全被前序规则覆盖时提示遮蔽来源，可移到最前。例如 `https://api.example.com/v1/*` → `http://127.0.0.1:8000/mock/`，`/v1/items?x=1` 会转到 `/mock/items?x=1`。目标含查询参数时覆盖原参数，否则继承；可选择保留原 Host 头。左侧树与悬停提示按最终转发 URL 显示，未映射时显示原地址；搜索支持原地址及目标地址。Overview 保留原 URL 和 Mapped To 供对照。来源 URL 不写路径仅匹配 `/`，匹配整站请写 `/*`。
- Map Local 使用本机文件替换响应，按列表首条启用规则匹配原始 URL，优先于 Map Remote。支持单文件（最多 16 MiB）、自定义响应状态码和 Content-Type（留空按文件推断）；通配 URL 始终返回同一个文件，不提供目录映射。缺失或不可读文件返回明确 502，HEAD/204/205/304 按 HTTP 语义处理。
- 左侧请求右键菜单中的「重发」可原样重发或编辑方法、URL、重复头和 UTF-8/Base64 正文后发送。重发经当前代理，仍应用映射、断点与弱网，并生成新记录；不自动跟随重定向，最长等待 300 秒。仅支持完整 HTTP 请求，正文上限 1 MiB，不重放 WebSocket 升级、CONNECT 或已截断/释放正文。发送可能改变服务器数据。
- 断点按原始位置匹配，在请求发送前或响应返回前暂停，面板可原样继续、编辑后继续或终止。顶部「断点」按钮可重新打开挂起面板；最多挂起/缓冲 32 个阶段，120 秒自动原样继续；正文超过 1 MiB 会跳过断点并正常转发。断点面板按 ID 保留未应用草稿，切换挂起项或关闭再打开均不丢失；显示从本地首次观察开始估计的剩余等待时间，实际以引擎结束事件为准，结束后清理草稿。控制文件按引擎实例隔离，目录权限 0700，正常结束清理；命令被拒绝仍保留挂起项以便修正。WebSocket 只可暂停握手，消息帧不支持编辑断点。
- 弱网支持 3G/4G/高延迟预设与自定义延迟、上传和下载 KB/s（1 KB = 1024 字节，0 表示不限速）。延迟应用于新请求；限速按连接计算，包含 TLS 和 WebSocket 流量，保存后作用于已有连接，不是全局总带宽。Map Local 合成响应不受下载限速影响。使用 mitmproxy 12.3.1 传输适配，其他版本明确提示限速不可用；顶部显示启用状态。
- Recording 的 Include 为空或均禁用时记录全部，Exclude 优先；支持 `example.com`、`*.example.com`（根域及子域）和 `https://*.example.com:*` 等协议/端口/路径匹配。裸域名不限端口，指定协议未写端口时使用默认 80/443，`:*` 表示任意端口。不记录的请求仍透明转发，映射独立生效；`mitm.it` 始终绕过规则以便安装证书。中文域名使用 Punycode，中文路径/参数先进行 URL 百分号编码。
- 右键左侧请求可复制 URL 或 cURL。应用 Map Remote 后，可分别复制原始请求和最终转发请求的 URL 或 cURL。命令默认使用 `--compressed` 自动协商和解压响应，空正文不生成上传参数。响应本身为图片/文件等二进制时，请追加 `--output response.bin` 保存，避免 cURL 的终端二进制保护提示。
- Text、JSON Text、Hex 和 Raw 视图提供搜索栏及前后匹配；文本搜索覆盖全部已捕获内容，并只渲染命中附近的安全窗口。`⌘F` 聚焦搜索，最多列出 10,000 个命中，超限有 `+` 提示。JSON 树右键可复制完整值、名称或 JSON Pointer。
- 左侧域名、目录和请求节点右键均提供 Map Local、Map Remote、Recording（包含/排除）及 Throttle（全局弱网）入口；映射自动带入原始 URL 或目录范围，操作先进入规则草稿，保存后才生效。Throttle 打开全局设置，不限定当前节点。临时搜索保留目录展开状态，新请求到达时按节点恢复阅读位置。
- 左侧请求按到达顺序向下追加，新请求短暂高亮。底部「自动滚到最新」开启后按实际到达顺序定位最新请求；目录折叠时定位到可见祖先，手动向上滚动即暂停，不会自动展开折叠目录。右键排除作用于原始域名。
- URL 树按请求 ID 和最终地址复用结构，响应更新不再重建目录；树仅保存导航信息，不额外保留旧正文。退出等待已开始的保存/导出完成，有未保存记录时可保存快照、放弃或取消；尚未完成的文件选择需先处理。抓包继续期间退出保存的是选择路径后取得的快照。
- 「抓包」菜单的 `⌘S` 保存完整会话、`⌘O` 在停止抓包后打开 `.starraft` 会话，包含全部保留记录及正文，打开会替换当前记录并确认。支持双击 `.starraft`、最近会话菜单；请求数量旁显示未保存圆点，悬停或点击 ⓘ 查看文件名及保存状态。文件最多 128 MiB、20,000 条记录，恢复时仍执行正文预算。会话含原始凭证，需自行妥善保存。可在「抓包 → 自动恢复」开启恢复快照，每 15 秒保存有变化的会话。只保留最新一份（最多 128 MiB），7 天后过期。下次正常启动时可恢复异常退出前的快照并离线查看。
- 引擎正文前缀共享 64 MiB 预算，达到预算时释放较早正文并标记；界面另有 64 MiB 保留预算。事件输出使用独立线程及有界队列，严重过载可能丢弃抓包事件，界面会持续提示会话可能不完整，网络转发继续。可通过 `STAR_RAFT_BODY_BUDGET_BYTES` 调整引擎预算。
- 手机连接配置和证书安装指引，端口可配置，错误直接显示。
- 默认最多保留 5,000 条记录，可调至 20,000 条，优先保留活跃 WebSocket；全部为活跃连接时仍执行硬上限并持续提示移除连接或未保留的新请求。每侧正文最多 1 MiB；正文总预算 64 MiB，必要时释放较早正文并标记，原始大小仍保留。默认只在内存中保留会话，HAR 需要主动导出。
- 左侧协议筛选支持 HTTP、WebSocket（包含 MQTT over WebSocket）和 MQTT / WS，可与方法、状态和域名组合。
- WebSocket（ws/wss）升级连接可在「消息」页查看双向应用消息、时间、文本/二进制及关闭状态。wss 需客户端信任当前 CA；客户端必须遵循代理设置。显示的是组装后的应用消息，不包含 ping/pong 等控制帧详情。活动连接中可选中完整的客户端消息，点击「编辑并重发」发送文本或 Base64 表示的二进制消息，每条最多 128 KiB。连接诊断显示已观察到的 TCP/TLS、升级响应、最后消息及关闭信息。
- 支持协商 `mqtt` / `mqttv3.1` / `mqttv3.1.1` 子协议的 MQTT over WebSocket（MQTT 3.1/3.1.1/5）发布/订阅等报文解析，展示 Topic、QoS 和负载；可选的原生 TCP/TLS MQTT 反向代理与 WebSocket 共用 32 个活跃解析名额，每方向最多缓冲 512 KiB 未完成报文；每条WebSocket消息最多解析64包，超出暂停该方向解析并提示。解析负载预览 16 KiB、Topic512字节、订阅列表128项；查看更完整捕获字节请选择「原始消息」。这些限制仅影响解析和留存，不截断网络转发。
- 在「消息」列表右键点击 MQTT `PUBLISH`，可与当前连接内同一 Topic 的上一条发布消息对比。一个 WebSocket 消息含多条发布时可选具体报文。JSON 对比显示新增、删除和修改的字段，可忽略时间戳。如果同一 Topic 推送多场比赛，填入 `data.matchId` 等业务 ID 路径，即可与上一条相同 ID 的消息对比。查找范围为该连接仍保留的消息。
- WebSocket 消息二进制默认 Hex，无效 JSON 明示“非 JSON，展示原文”；复制菜单区分原文/Base64 与当前显示的格式化 JSON/Hex。
- 「消息」页可清空当前连接的全部消息（包含筛选隐藏的消息），清空后继续接收新消息。消息页支持自动跟随、暂停显示（抓包继续）和筛选结果单独导出 JSON；跟随不改变选中消息，手动上滚暂停跟随。暂停快照按单连接限制保留，默认最多 2,000 条 / 8 MiB。
- 长连接消息每条捕获前 128 KiB，每连接默认最多保留 2,000 条和 8 MiB，可调至 10,000 条和 16 MiB。macOS 默认全局消息预算 32 MiB，Windows 和 Linux 的请求和消息默认共用 96 MiB；超出后释放较早消息并提示。完整会话保存长连接消息；脱敏 HAR 不包含消息负载，HAR 标准本身不定义 WebSocket 消息，完整导出使用应用扩展字段。
- 只捕获遵循 HTTP 代理的流量；不绕过证书锁定，不捕获绕过代理的 QUIC/UDP，不提供 VPN 抓包。
- 默认不修改 Mac 系统代理；用户开启顶部「本机抓包」后，将启用网络服务的 HTTP/HTTPS 代理设为本机星舟端口，关闭、停止或正常退出时恢复原配置。PAC/WPAD/SOCKS 在接管期间暂时禁用，例外域名保留。仅支持遵循系统 HTTP/HTTPS 代理的程序；命令行工具、QUIC、VPN或自行代理的程序可能绕过。
- 首次本机抓包可能要求 macOS 管理员授权；本机 HTTPS 需在连接面板点「安装本机 HTTPS 证书」，自行在钥匙串中添加并信任 mitmproxy CA。星舟不自动安装或信任 CA。
- 连接面板提供本机抓包自检：CA 生成、系统 HTTPS 信任、本机端口连接及系统代理状态。开启本机抓包期间每 5 秒检查网络服务代理，发现外部更改或新服务未接入时提示，用户检查后关闭并重新开启；不自动覆盖其他程序的代理设置。
- 原代理配置以0600权限保存在`~/Library/Application Support/StarRaft/system-proxy-backup.plist`。异常强制退出时代理可能暂时残留，下次启动会尝试恢复。其他程序更改过的代理不会被覆盖；恢复冲突可在连接面板重试，或确认代理已不指向星舟后选择保留当前代理、停止接管。
- CA 与私钥位于 `~/Library/Application Support/StarRaft`，不会打包进应用；重新生成 CA 后手机需重新安装证书。

## 开发与构建

macOS 原生版要求：Apple Silicon 或 Intel Mac、macOS 14+、Xcode/Swift 5.9+、Conda。构建默认使用本机架构，跨架构构建见 README。

```sh
# 在项目根目录执行
conda env create --name star-raft -f environment.yml
conda run --name star-raft python -c 'import sys; print(sys.executable)'
swift test
conda run --name star-raft python -m unittest discover -s engine -p 'test_*.py' -v
swift run StarRaft
./scripts/build-app.sh
open dist/星舟.app
```

已有 `star-raft` 环境时，可使用 `conda env update --name star-raft -f environment.yml`。不要安装到系统 Python 或 Conda base。

安装版随附完整的 mitmproxy 运行环境，首次启动会在当前用户的数据目录生成专属 CA。源码运行可用环境变量、Conda 或 PATH 指定开发引擎。运行 `./scripts/build-dmg.sh` 生成安装镜像。正式分发的签名与公证参数见项目首页。

快捷键：`⌘R` 开始/停止，`⌘⇧M` 连接手机，`⌘K` 清空，`⌘E` 脱敏 HAR，`⌘S` 保存会话，`⌘O` 打开会话，`⌘F` 正文搜索，`⌘,` 代理规则。

## 目录

- `Sources/BangCapture/`：SwiftUI、应用状态与引擎进程管理。
- `Sources/CaptureCore/`：事件合并、过滤、HAR 导出。
- `engine/`：mitmproxy 插件及测试。
- `Tests/`：Swift 数据逻辑测试。
- `scripts/`：打包和集成验证工具。
- `docs/`：设计与验证说明。

名称已由用户确定为“星舟 / Star-Raft”；尚未进行商标、域名或 App Store 名称可用性审查。

中文名由“星筏”更换为“星舟”，英文名、bundle identifier、`StarRaft` 配置目录及证书不变。重新打包会将旧中文名应用移入隐藏备份，启动请使用 `dist/星舟.app`。

### 更多验证

```sh
./engine/tests/run-runtime-tests.sh
conda run --name star-raft python scripts/integration_proxy.py
conda run --name star-raft python scripts/integration_socket.py
conda run --name star-raft python scripts/integration_debug.py
conda run --name star-raft python scripts/integration_replay.py
conda run --name star-raft python scripts/integration_debug_app.py
```

集成脚本启动临时本机 HTTP/HTTPS 服务与代理，使用专用临时 CA 验证 HTTPS，不改系统信任或代理设置；结束后清理进程与证书。Swift 运行时验证覆盖子进程退出、停止后重启、stdout 分块和 stderr 排空。

### 按站点解密响应

右键请求、目录或域名，选择「配置响应解密」。填写原始请求地址或目录规则（如 `https://api.example.com/v1/*`），选择 Python 或 JavaScript，在规则里定义 `decrypt(body, context)`。用当前捕获的完整响应试运行后保存。同一地址命中多条规则时，使用列表中第一条启用的规则。「更多操作 → 响应解密规则」可调整顺序和启用状态。

Python 的 `body` 是字节串，可直接使用 `from Crypto.Cipher import AES, DES`。JavaScript 的 `body` 是 Uint8Array，内置 CryptoJS 4.2.0；也可以用 `context.bodyText` 读取 UTF-8 文本。两种语言的 `context` 都提供 `url`、`method`、`requestHeaders` 和 `responseHeaders`。Header 以含 `name` 和 `value` 的数组传入，保留重复字段。

例如密文位于响应 JSON 的 `data` 字段时，将已有的 `decrypt_site_data` 函数与以下入口放在同一条 Python 规则里：

```python
import json

def decrypt(body, context):
    envelope = json.loads(body)
    return decrypt_site_data(envelope["data"])
```

函数返回文本或 JSON 即可，Python 也可返回 UTF-8 字节串。选中匹配请求，在「内容」的响应区可切换「明文 / 原文」。明文只用于预览。脚本仅保存在本机，写入脚本的密钥也会随规则保存在本机文件中。脚本在独立进程内运行，支持完整的 HTTP 响应，明文上限 1 MiB。

同一接口也可以选择 JavaScript，粘贴已有的 `decryptSiteData` 方法，再用下面的入口取出密文。返回对象或数组时，星舟会提供 JSON 树预览。

```javascript
function decrypt(body, context) {
  const { data } = JSON.parse(context.bodyText);
  return decryptSiteData(data);
}
```
