# 发布与更新

星舟首次启动约 5 秒后在后台检查更新。之后按上次检查时间间隔 24 小时再查，自动检查失败不弹窗。手动检查可以查看错误。选择「稍后提醒」后，下次自动检查会再次提示。选择「跳过此版本」只影响该版本的自动提醒。

默认清单地址为 `https://github.com/hifeiwenchao/star-raft/releases/latest/download/latest.json`。macOS、Windows 和 Linux 读取清单后都从对应的 `vX.Y.Z` 标签下载。检查与下载之间发布其他版本不会改变本次选择。

## macOS 一键更新

在已安装的正式版中选择「星舟 → 检查更新 → 立即更新」。星舟会在后台完成下载、验证和安装，随后自动重新打开。自动检查只提示新版本，安装需要用户点击。1.0.2 及更早版本使用旧更新器，需要先按原方式安装一次带「立即更新」的正式版。

- 下载和验证期间可取消。星舟只读挂载磁盘映像，将其中的 `星舟.app` 复制到与当前应用同卷的临时目录，随后卸载映像。除清单中的大小和 SHA-256 外，还会检查应用标识、版本、主程序架构、最低系统版本、嵌套代码、同一开发团队的 Developer ID Application 签名和 Apple 公证。
- 退出前，星舟会等待文件操作完成，并询问是否保存有改动的抓包会话。取消退出、保存失败或系统代理恢复失败都会阻止安装。取消后再次正常退出不会触发安装。
- 通过退出检查后，星舟再次验证新版，原子交换两个应用目录，并从原路径启动新版。收到新版的启动确认后才清理旧版。新版会等原进程退出后再检查代理、读取恢复快照和启动抓包。若启动失败或 30 秒内没有收到确认，星舟会尝试恢复原版。若其他程序在回滚前改动了安装位置，星舟会保留原版并提示其路径。
- 如果系统拒绝替换，请检查当前账户是否有权更新该位置的应用。不要直接从只读磁盘映像运行更新。临时签名的本机开发构建没有可用于核对正式版的开发团队身份。

开发时可在已登录桌面的 Mac 上运行 `./scripts/test-update-relaunch.sh`，用临时应用和磁盘映像验证原位更新、进程交接、启动失败及超时回滚。后续版本需保留新进程的启动确认逻辑，以兼容已经安装的更新器。

## 发布正式版

有可导入的签名证书和公证凭据时可使用标签构建。使用 Xcode 云证书时，请按下方「发布本机已公证的应用」操作，保留新标签给草稿发布流程创建。

1. 把仓库根目录的 `VERSION` 改为更高的三段数字版本，例如 `0.1.1`。更新 `RELEASE_NOTES.md`，每行写一项用户能感知的变化。
2. 提交并推送代码。可以先在 GitHub Actions 的 `Desktop packages and releases` 中手动运行工作流，验证四个安装包。手动运行不会创建 Release。
3. 在准备发布的提交上创建与 `VERSION` 完全匹配的标签并推送。例如 `git tag v0.1.1` 和 `git push origin v0.1.1`。
4. 检查该标签的 Actions 结果。四个构建通过后，发布任务生成带版本号的安装包、`latest.json` 和 `checksums.txt`，并在当前仓库创建正式 Release。发布后用较低版本手动检查，确认更新说明和下载结果。

常规分支推送不会发布。发布任务需要仓库允许 Actions 使用 `contents: write`。普通分支的手动构建采用临时签名。所有 `v*` 标签构建都要求两个 macOS 架构完成 Developer ID Application 签名和 Apple 公证。凭据缺失、签名失败或公证校验失败都会阻止整个 Release 发布。

### 发布本机已公证的应用

1. 在 `main` 提交版本和发布说明，等 `Desktop packages and releases` 四个平台检查通过。按下文的 Xcode 步骤分别构建两个架构，下载同一版 Windows 和 Linux 的 Actions 产物并解开外层归档。
2. 将四个文件放入空目录 `packages`，依次命名为 `StarRaft-macos-arm64.dmg`、`StarRaft-macos-x64.dmg`、`StarRaft-windows-x64.zip` 和 `StarRaft-linux-x64.tar.gz`。用项目 Python 环境在仓库根目录执行以下命令，将团队 ID 换成实际值。

```sh
export RELEASE_TAG="v$(cat VERSION)" STAR_RAFT_XCODE_TEAM_ID=TEAMID1234
python scripts/release_manifest.py "$RELEASE_TAG" packages publish
export MANIFEST_SHA256="$(shasum -a 256 < publish/latest.json | cut -d' ' -f1)"
python -m scripts.verify_release_draft publish
echo "$MANIFEST_SHA256"
```

3. 在 GitHub Releases 选择尚未创建的对应标签，目标设为 `main`，把 `publish` 里的六个文件上传并保存为草稿。手动运行 `Publish a verified Xcode release draft`，分支选 `main`，填写标签、团队 ID 和本机校验得到的清单 SHA-256。
4. 工作流会复核主分支构建结果、所有附件的摘要、包内版本和引擎资源、两个 Mac 应用的架构、Developer ID 团队、强化运行时、时间戳、公证票据和 Gatekeeper 结果。清单日期必须是发布当天的 UTC 日期。跨日时需重新生成清单并更新草稿和输入值。发布前会再次检查附件、主分支和标签，通过后自动发布并创建标签。

## 安装包校验

客户端固定使用内置更新地址，忽略旧版保存的自定义地址。客户端按系统和架构选择 `macos-arm64`、`macos-x64`、`windows-x64` 或 `linux-x64`。安装包文件名必须与清单一致。客户端校验清单内的大小和 SHA-256，清单本身依赖 HTTPS 和发布源的可信度。

更新检查与下载使用独立连接，跳过系统代理。macOS 在私有临时目录中准备并安装更新。Windows 和 Linux 将安装包下载到用户目录下的 `Downloads/StarRaft`，打开所在目录后由用户手动替换。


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
