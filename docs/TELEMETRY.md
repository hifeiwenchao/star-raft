# 星舟客户端上报与反馈

三端共用 `app_id=star-raft`。通过 HTTPS 向 `https://api.feiwenchao.com/api/telemetry/v1/` 发送 UTF-8 JSON，按编码后的实际字节数限制请求大小。客户端不跟随重定向，不附加 Cookie、登录凭证或应用密钥，不在 URL 中附加参数。主站成功响应必须同时满足 HTTP 200 和业务码 0。

| 路径 | 请求上限 | 启用条件 |
| --- | ---: | --- |
| `report` | 4 KiB | 用户开启使用统计后，从下次主进程启动生效 |
| `crash` | 256 KiB | 用户独立开启崩溃与异常报告后生效 |
| `oss_token` | 32 KiB | 仅在用户主动提交附图反馈时申请 |
| `feedback/submit` | 32 KiB | 仅在用户主动提交后调用，纯文字无需上传凭证 |

## 授权和旧版迁移

- `telemetry/startup.enabled` 和 `telemetry/crashes.enabled` 分别记录每次主动开启时生成的本地授权编号。不会将授权编号发给服务端。旧版的默认设置、`enabled` 文件和旧异常队列不能代替明确授权。
- 两项上报共用星舟数据目录内的随机安装 UUID。保留已有的 `telemetry/installation` 或 `telemetry/installation-v2`，都没有时在首次启用时原子创建。ID 无法正确保存或读取时跳过上报。每次启动和每次异常各用独立事件 UUID，重试保留原事件。
- 启动事件只在进程内等待重试。崩溃队列与授权编号绑定，最多 20 条，保留 7 天，每次启动最多补报 5 条。仅发送预定义描述、模块名和受限的诊断字段。撤销授权后清除待发事件，重新授权后不接续此前的请求。
- 用户可在[隐私与诊断](../README.md#隐私与诊断)随时变更设置。检查更新与意见反馈均独立于这两项授权。

## 意见反馈

选择图片、编辑和预览不发起网络请求。窗口关闭时丢弃本机草稿、图片和回执，不保存待发反馈，不在下次启动补发。点击「复制正文」只会将正文写入系统剪贴板，不会复制邮箱或图片。

1. 用户点击「提交反馈」时固定内容和一个新的 `request_id`。不附加安装标识、环境字段、抓包会话、日志或原始文件名。纯文字直接提交，附图时直接进入上传流程。反馈和图片保留 90 天。持有公开链接的人无需登录即可查看展示图，下架后无法收回他人已保存的副本。
2. 按图片顺序申请 `feedback_screenshot` 表单，只发本机重新编码后的类型和准确字节数。核对所有表单后，仅向返回的 `star-raft.oss-<region>.aliyuncs.com` 地域 HTTPS 地址 POST。透传全部签名字段，最后追加名为 `file` 的图片，使用固定文件名 `screenshot`。只有 HTTP 201 表示单张上传成功。
3. 上传中断时沿用原请求编号，在有效期内只补传未成功的附件。首次提交时仅附带有序的 `upload_ids`。任何图片失败都不会静默转为纯文字提交。
4. 凭证请求超时为 10 秒，单张上传为 30 秒，最终提交为 60 秒，预留服务端验证图片的时间。提交结果未确认时，保留完整请求并原样重试。提交遇到网络故障、429、5xx 最多自动重试两次，遵守 `Retry-After`，取消后停止后续尝试。409 终止该次操作。客户端在内部校验 `feedback_id`，通过后仅显示「提交成功」，约 1.5 秒后自动关闭窗口。

## 离线验证

在项目根目录运行以下命令。界面自检使用隔离的临时目录，Linux 无桌面时可用 `xvfb-run -a`。

```sh
swift test --filter 'StartupReportTests|CrashReportTests|Feedback|CaptureStateTests'
conda run --name star-raft python -m unittest engine.test_telemetry engine.test_crash engine.test_feedback
conda run --name star-raft python -m portable.app --ui-smoke-test
```
