# 星舟客户端上报与反馈

三端共用 `app_id=star-raft`。通过 HTTPS 向 `https://api.feiwenchao.com/api/telemetry/v1/` 发送 UTF-8 JSON，按编码后的实际字节数限制请求大小。客户端不跟随重定向，不附加 Cookie、登录凭证或应用密钥，不在 URL 中附加参数。主站成功响应必须同时满足 HTTP 200 和业务码 0。

| 路径 | 请求上限 | 启用条件 |
| --- | ---: | --- |
| `report` | 4 KiB | 用户开启使用统计后，从下次主进程启动生效 |
| `crash` | 256 KiB | 用户独立开启崩溃与异常报告后生效 |
| `oss_token` | 32 KiB | 当前关闭。开放后仅在提交有图反馈并确认截图可公开时申请 |
| `feedback/submit` | 32 KiB | 当前关闭。开放后仅在用户主动提交时调用 |

## 授权和旧版迁移

- `telemetry/startup.enabled` 和 `telemetry/crashes.enabled` 分别记录每次主动开启时生成的本地授权编号。不会将授权编号发给服务端。旧版的默认设置、`enabled` 文件和旧异常队列不能代替明确授权。
- 两项上报共用星舟数据目录内的随机安装 UUID。保留已有的 `telemetry/installation` 或 `telemetry/installation-v2`，都没有时在首次启用时原子创建。ID 无法正确保存或读取时跳过上报。每次启动和每次异常各用独立事件 UUID，重试保留原事件。
- 启动事件只在进程内等待重试。崩溃队列与授权编号绑定，最多 20 条，保留 7 天，每次启动最多补报 5 条。仅发送预定义描述、模块名和受限的诊断字段。撤销授权后清除待发事件，重新授权后不接续此前的请求。
- 用户可在[隐私与诊断](../README.md#隐私与诊断)随时变更设置。检查更新与意见反馈均独立于这两项授权。

## 意见反馈

当前版本仅在本机准备内容。窗口关闭时丢弃草稿和截图，不保存待发反馈，也不会在以后开放服务时自动发送。点击「复制正文」只会将正文写入系统剪贴板，不会复制邮箱或图片。

启用后的客户端流程如下。

1. 用户提交时固定内容和一个新的 `request_id`。不附加安装标识、环境字段、抓包会话、日志或原始文件名。纯文字直接提交。反馈和截图保留 90 天。附图时先提示公开链接的访问范围及下架后无法收回已保存副本的风险，并征得确认。
2. 按截图顺序申请 `feedback_screenshot` 表单，只发本机重新编码后的类型和准确字节数。核对所有表单后，分别向返回的 HTTPS 地址 POST。透传全部签名字段，最后追加名为 `file` 的图片，使用固定文件名 `screenshot`。只有 HTTP 201 表示单张上传成功。
3. 上传中断时沿用原请求编号，在有效期内只补传未成功的附件。首次提交时仅附带有序的 `upload_ids`。任何图片失败都不会静默转为纯文字提交。
4. 提交结果未确认时，保留完整请求并原样重试。网络故障、429、5xx 最多自动重试两次，遵守 `Retry-After`，取消后停止后续尝试。409 终止该次操作。仅收到有效的 `feedback_id` 才显示成功并提供可复制回执。关闭窗口后没有本地回执查询记录。

## 正式开放前

1. 确认服务端已部署，应用和截图场景已启用。在隔离环境验证纯文字、纯图片、图文提交和回执去重，验证暂存桶私有、上传成功、绑定过期、展示图发布与清理。核对最终字段、保留期和公开截图提示。
2. 修改 [Swift 的 `FeedbackSubmission.isAvailable`](../Sources/CaptureCore/FeedbackSubmission.swift) 和 [Python 的 `SUBMISSION_ENABLED`](../portable/feedback.py)，同步调整离线限制测试和界面自检。两个客户端目前都在界面和真实网络发送入口检查开关。
3. 复测四个平台构建、确认提示、失败恢复和取消，再发布新版客户端。仅部署服务端不会改变已安装版本的行为。

## 离线验证

在项目根目录运行以下命令。界面自检使用隔离的临时目录，Linux 无桌面时可用 `xvfb-run -a`。

```sh
swift test --filter 'StartupReportTests|CrashReportTests|Feedback|CaptureStateTests'
conda run --name star-raft python -m unittest engine.test_telemetry engine.test_crash engine.test_feedback
conda run --name star-raft python -m portable.app --ui-smoke-test
```
