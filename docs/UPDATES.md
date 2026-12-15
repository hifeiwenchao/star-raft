# 发布与更新

星舟首次启动约 5 秒后在后台检查更新。之后按上次检查时间间隔 24 小时再查，自动检查失败不弹窗。手动检查可以查看错误。选择「稍后提醒」后，下次自动检查会再次提示。选择「跳过此版本」只影响该版本的自动提醒。

默认清单地址为 `https://github.com/hifeiwenchao/star-raft/releases/latest/download/latest.json`。在首次发布前，手动检查可能提示尚未发布清单。旧版星舟没有检查更新功能，需要先手动安装带此功能的版本。

## 发布正式版

1. 把仓库根目录的 `VERSION` 改为更高的三段数字版本，例如 `0.1.1`。更新 `RELEASE_NOTES.md`，每行写一项用户能感知的变化。
2. 提交并推送代码。可以先在 GitHub Actions 的 `Desktop packages and releases` 中手动运行工作流，验证四个安装包。手动运行不会创建 Release。
3. 在准备发布的提交上创建与 `VERSION` 完全匹配的标签并推送。例如 `git tag v0.1.1` 和 `git push origin v0.1.1`。
4. 检查该标签的 Actions 结果。四个构建通过后，发布任务生成带版本号的安装包、`latest.json` 和 `checksums.txt`，并在当前仓库创建正式 Release。发布后用较低版本手动检查，确认更新说明和下载结果。

常规分支推送不会发布。发布任务需要仓库允许 Actions 使用 `contents: write`。macOS 普通分支手动构建采用临时签名，正式标签可使用 Developer ID Application 签名并提交 Apple 公证。未配置任何签名参数时沿用临时签名。部分配置或签名失败时会停止发布。自动更新只负责下载、校验并打开磁盘映像或文件夹，安装由用户完成。

## 切换到自托管更新源

将同一次 Release 的四个安装包原样上传到同一 HTTPS 目录，最后上传 `latest.json`，客户端更新源填写该清单的完整地址。客户端按系统和架构选择 `macos-arm64`、`macos-x64`、`windows-x64` 或 `linux-x64`。安装包文件名必须与清单一致。客户端校验清单内的大小和 SHA-256，清单本身依赖 HTTPS 和发布源的可信度。

更新检查与下载使用独立连接，跳过系统代理。macOS 下载到「下载」目录，Windows 和 Linux 下载到用户目录下的 `Downloads/StarRaft`。


## macOS 发布配置

在 GitHub Actions 的仓库 Secrets 中配置以下值。请勿把证书内容或密码写进源码、日志、聊天或提交记录。

| 名称 | 内容 |
| --- | --- |
| `MAC_CERTIFICATE_BASE64` | 含私钥的 Developer ID Application `.p12` 文件的 Base64 内容 |
| `MAC_CERTIFICATE_PASSWORD` | 导出该文件时设置的密码 |
| `APPLE_ID` | 公证使用的 Apple 账户 |
| `APPLE_TEAM_ID` | 证书所属开发团队 ID |
| `APPLE_APP_PASSWORD` | 该账户用于公证的 App 专用密码 |

标签构建在托管的 macOS 运行器中创建临时钥匙串，按团队选择签名身份，公证完成后装订并校验票据。仅允许受信任的维护者推送 `v*` 标签。使用本机钥匙串时直接设置 `STAR_RAFT_SIGN_IDENTITY` 和 `STAR_RAFT_NOTARY_PROFILE` 执行 `./scripts/build-dmg.sh`，无需将本地凭证写入项目。
