# 发布与更新

星舟首次启动约 5 秒后在后台检查更新。之后按上次检查时间间隔 24 小时再查，自动检查失败不弹窗。手动检查可以查看错误。选择「稍后提醒」后，下次自动检查会再次提示。选择「跳过此版本」只影响该版本的自动提醒。

默认清单地址为 `https://github.com/hifeiwenchao/star-raft/releases/latest/download/latest.json`。在首次发布前，手动检查可能提示尚未发布清单。旧版星舟没有检查更新功能，需要先手动安装带此功能的版本。

## 发布正式版

1. 把仓库根目录的 `VERSION` 改为更高的三段数字版本，例如 `0.1.1`。更新 `RELEASE_NOTES.md`，每行写一项用户能感知的变化。
2. 提交并推送代码。可以先在 GitHub Actions 的 `Desktop packages and releases` 中手动运行工作流，验证四个安装包。手动运行不会创建 Release。
3. 在准备发布的提交上创建与 `VERSION` 完全匹配的标签并推送。例如 `git tag v0.1.1` 和 `git push origin v0.1.1`。
4. 检查该标签的 Actions 结果。四个构建通过后，发布任务生成带版本号的安装包、`latest.json` 和 `checksums.txt`，并在当前仓库创建正式 Release。发布后用较低版本手动检查，确认更新说明和下载结果。

常规分支推送不会发布。发布任务需要仓库允许 Actions 使用 `contents: write`。普通分支的手动构建采用临时签名。所有 `v*` 标签构建都要求两个 macOS 架构完成 Developer ID Application 签名和 Apple 公证。凭据缺失、签名失败或公证校验失败都会阻止整个 Release 发布。自动更新只负责下载、校验并打开磁盘映像或文件夹，安装由用户完成。

## 安装包校验

客户端固定使用内置更新地址，忽略旧版保存的自定义地址。客户端按系统和架构选择 `macos-arm64`、`macos-x64`、`windows-x64` 或 `linux-x64`。安装包文件名必须与清单一致。客户端校验清单内的大小和 SHA-256，清单本身依赖 HTTPS 和发布源的可信度。

更新检查与下载使用独立连接，跳过系统代理。macOS 下载到「下载」目录，Windows 和 Linux 下载到用户目录下的 `Downloads/StarRaft`。


## macOS 发布配置

### 本机通过 Xcode 自动签名

在 Xcode 设置中登录 Apple 开发者账户，确认团队允许使用 Developer ID Application 签名。可以使用 Xcode 管理的云证书。将下方的 `TEAMID1234` 换成实际团队 ID。构建期间保持登录钥匙串可用。

```sh
STAR_RAFT_XCODE_TEAM_ID=TEAMID1234 ./scripts/build-dmg.sh
```

脚本使用 Xcode 归档并提交应用到 Apple，等待公证，导出已装订票据的 `星舟.app`，最后制作 DMG。仅需要应用时可改用 `./scripts/build-app.sh`。Xcode 自动签名模式下，外层 DMG 没有单独签名或公证。成功提交后若公证仍在处理，脚本会查询原提交，最多轮询一小时。导出失败时根据提示保留的归档路径继续导出，无需再次提交。

```sh
xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE_PATH" -exportPath "$EXPORT_PATH"
```

在 Apple Silicon 上交叉构建 Intel 版时，需要 Rosetta 和含 PyInstaller、PyCryptodome 的 x86_64 Conda 环境。下例使用项目下已有的 Intel 环境。

```sh
STAR_RAFT_ARCH=x86_64 STAR_RAFT_PYTHON_PREFIX="$PWD/.build/star-raft-intel" \
  STAR_RAFT_XCODE_TEAM_ID=TEAMID1234 ./scripts/build-dmg.sh
```

对镜像中复制出的应用执行以下检查。Gatekeeper 应接受应用并显示 `source=Notarized Developer ID`。

```sh
codesign --verify --deep --strict --verbose=2 "/Applications/星舟.app"
xcrun stapler validate "/Applications/星舟.app"
spctl --assess --type execute --verbose=2 "/Applications/星舟.app"
```

### 本机通过钥匙串签署应用和镜像

在钥匙串中准备含私钥的 Developer ID Application 身份，并通过 `xcrun notarytool store-credentials` 保存公证配置。将下方示例替换为本机的签名身份和配置名。

```sh
STAR_RAFT_SIGN_IDENTITY="Developer ID Application: Example (TEAMID1234)" \
  STAR_RAFT_NOTARY_PROFILE=star-raft-release ./scripts/build-dmg.sh
```

脚本签署应用和 DMG，向 Apple 提交 DMG 并为镜像装订、验证票据。可用 `STAR_RAFT_NOTARY_KEYCHAIN` 指定保存公证配置的钥匙串。仅指定签名身份时只签名，省略所有配置时使用临时签名。这些变量不能与 `STAR_RAFT_XCODE_TEAM_ID` 混用。

### GitHub Actions 正式标签

Xcode 管理的云证书无法导出私钥供此工作流使用。托管运行器需要单独提供可导入的签名身份和公证凭据。

在 GitHub Actions 的仓库 Secrets 中配置以下值。请勿把证书内容或密码写进源码、日志、聊天或提交记录。

| 名称 | 内容 |
| --- | --- |
| `MAC_CERTIFICATE_BASE64` | 含私钥的 Developer ID Application `.p12` 文件的 Base64 内容 |
| `MAC_CERTIFICATE_PASSWORD` | 导出该文件时设置的密码 |
| `APPLE_ID` | 公证使用的 Apple 账户 |
| `APPLE_TEAM_ID` | 证书所属开发团队 ID |
| `APPLE_APP_PASSWORD` | 该账户用于公证的 App 专用密码 |

标签构建在托管的 macOS 运行器中创建临时钥匙串，按团队选择签名身份，公证完成后为 DMG 装订并校验票据。仅允许受信任的维护者推送 `v*` 标签。
