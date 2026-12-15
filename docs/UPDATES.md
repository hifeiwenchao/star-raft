# 发布与更新

星舟首次启动约 5 秒后在后台检查更新。之后按上次检查时间间隔 24 小时再查，自动检查失败不弹窗。手动检查可以查看错误。选择「稍后提醒」后，下次自动检查会再次提示。选择「跳过此版本」只影响该版本的自动提醒。

默认清单地址为 `https://github.com/hifeiwenchao/star-raft/releases/latest/download/latest.json`。在首次发布前，手动检查可能提示尚未发布清单。旧版星舟没有检查更新功能，需要先手动安装带此功能的版本。

## 发布正式版

1. 把仓库根目录的 `VERSION` 改为更高的三段数字版本，例如 `0.1.1`。更新 `RELEASE_NOTES.md`，每行写一项用户能感知的变化。
2. 提交并推送代码。可以先在 GitHub Actions 的 `Desktop packages and releases` 中手动运行工作流，验证四个安装包。手动运行不会创建 Release。
3. 在准备发布的提交上创建与 `VERSION` 完全匹配的标签并推送。例如 `git tag v0.1.1` 和 `git push origin v0.1.1`。
4. 检查该标签的 Actions 结果。四个构建通过后，发布任务生成带版本号的安装包、`latest.json` 和 `checksums.txt`，并在当前仓库创建正式 Release。发布后用较低版本手动检查，确认更新说明和下载结果。

常规分支推送不会发布。发布任务需要仓库允许 Actions 使用 `contents: write`。macOS 工作流沿用临时签名，未配置 Developer ID 公证。自动更新只负责下载、校验并打开磁盘映像或文件夹，安装由用户完成。

## 切换到自托管更新源

将同一次 Release 的四个安装包原样上传到同一 HTTPS 目录，最后上传 `latest.json`，客户端更新源填写该清单的完整地址。客户端按系统和架构选择 `macos-arm64`、`macos-x64`、`windows-x64` 或 `linux-x64`。安装包文件名必须与清单一致。客户端校验清单内的大小和 SHA-256，清单本身依赖 HTTPS 和发布源的可信度。

更新检查与下载使用独立连接，跳过系统代理。macOS 下载到「下载」目录，Windows 和 Linux 下载到用户目录下的 `Downloads/StarRaft`。
