# KingAgent

Swift 原生 macOS Agent Desktop：通过 SSH 连接远程项目，在图形界面里驱动远程编码 Agent（Claude Code / Grok Build / Codex）。远端 Magpie 提供模型目录、供应商和推理配置，聊天区可为每个对话选择模型和思考强度。

## 功能

- **SSH 连接管理**：主机列表、密钥认证、ControlMaster 多路复用
- **Agent 聊天**：托管远程 CLI Agent，展示回复与工具调用
- **Magpie 模型** 在聊天区按对话切换，网关也用于自动生成 Git 提交信息
- **远程文件**：目录浏览 + 简易编辑器（读/写）
- **内置终端**：`ssh -tt` PTY 会话

## 架构

```
KingAgent (SwiftUI)
    │
    ├─ SSHClient ──────────► 系统 ssh + ControlMaster
    │                           │
    ├─ AgentBridge ─────────────┼──► claude -p --stream-json
    │                           ├──► grok agent stdio
    │                           └──► codex exec
    ├─ Magpie ──────────────────► 提供聊天模型目录、推理路由和提交摘要
    ├─ RemoteFS ────────────────► 远程文件读写
    └─ TerminalSession ─────────► ssh -tt + openpty
```

## 环境要求

- macOS 15+
- Xcode / Swift 6+
- 本机 `~/.ssh` 可免密登录目标主机（`BatchMode=yes`，请配置好密钥或 ssh-agent）
- 远程主机已安装目标 Agent CLI（`claude` / `grok` / `codex`）及 `python3`

## 运行

**推荐**（自动使用完整 Xcode 工具链，避免 CommandLineTools 缺少 `SwiftUIMacros` 导致编译失败）：

```bash
cd KingAgent
./run
```

若坚持直接 `swift run`，请先指向 Xcode：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift run
```

或全局切换一次（需管理员权限）：

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

或用 Xcode 打开：

```bash
open Package.swift
```

## 使用步骤

1. 侧边栏「添加主机」，填写 SSH 目标与默认项目路径
2. 「新建对话」时选择 Agent 类型（Claude Code / Grok Build / Codex / Shell，同一主机可开多个不同 Agent 的对话）
3. 选中对话后自动连接主机
4. 在聊天输入区旁选择模型和思考强度，再发送任务
5. 顶栏「远程文件」打开目录浏览和编辑器，「终端」展开内置终端

## Magpie 接入

1. 在运行 Agent 的远端主机上，用同一 SSH 账号安装并启动 Magpie。无桌面的主机可以运行 `magpie serve`。确认 SSH 会话可以执行 `magpie status`。
2. 在 Magpie 添加供应商。有自定义渠道时，可在 Magpie 录入或从已有 CLI 配置导入。使用 Grok Build 时，先在 Magpie 的 Agent 页面连接 Grok Build，并选择一个网关模型以注册目录。[Magpie 快速上手](https://usemagpie.ai/docs/zh/start)
3. 多台主机可以通过各自的 Magpie 使用同一个共享网关。每台主机上的 Magpie 负责配置该主机的 Agent。[远程 Magpie](https://usemagpie.ai/docs/remote)

聊天区从 Magpie 读取对应 Agent 的可选模型和各模型的思考档位。选择按对话保存，从下一条消息生效，`/effort` 可打开思考强度菜单。切换模型会恢复默认强度。Claude Code 和 Grok Build 切换后恢复原会话，Codex 每次启动时传入所选模型和档位。

Git 提交信息留空时，KingAgent 用当前 Agent 在 Magpie 选择的网关模型生成一行中文摘要。自动生成需要远端 Magpie 网关和 `curl`（Windows 为 `curl.exe`）。也可以手动填写提交信息。

## 安全说明

- SSH 使用 `BatchMode=yes`，不会在界面内提示密码；请用密钥认证
- Claude 远程会话使用 `--dangerously-skip-permissions`，请只连可信主机

## 验证

停止行为的本地回归验证（使用模拟 Agent，无需 SSH 主机）：

```bash
python3 scripts/verify_agent_stop.py
```

覆盖进程和子进程终止、迟到输出隔离、停止后重发、启动中取消、停止失败重试、切换对话、状态目录权限，以及 Magpie 模型与思考强度切换和提交信息生成。测试使用独立的应用数据目录，不读写现有聊天记录。

Unix 端同时按进程树和继承的运行标识清理脱离进程组的工具；Windows 端使用 Job Object 管理工具子进程。Windows 原生回归可在目标主机的仓库目录执行 `python scripts/tests/verify_remote_agent_process.py`，macOS 上会跳过该项。

远端运行状态保存在 `~/.kingagent/runs/`，Unix 下该目录必须由当前用户拥有且只允许该用户访问。

## 持续集成

Pull Request，以及推送到 `main`，会跑 `.github/workflows/ci.yml`。运行环境是 GitHub 托管的 `macos-15`（镜像里已有完整 Xcode）。不要改到 Linux 或 Windows：Command Line Tools 没有 `SwiftUIMacros`，这个应用编不过。

`macos-15` 镜像里的默认 `Xcode.app` 是 16.4，它的 macOS 15 SDK 没有 `glassEffect`。工作流改用同一镜像里的 Xcode 26.3：`DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer`，然后执行 `swift build`、本地回归，以及 `scripts/package_app.sh`。打包会做 ad-hoc 签名，并启动安装包里的二进制，确认资源 bundle 能加载、输出里没有 `could not load resource bundle`。不需要任何 Secret。

## 打包

在装有完整 Xcode 的 macOS 上：

```bash
scripts/package_app.sh
```

脚本用 `swift build -c release` 编出可执行文件，再组装成应用包和磁盘映像：

- `dist/KingAgent.app`：`Contents/Info.plist`、`Contents/MacOS/KingAgent`、`Contents/Resources` 里的 SwiftPM 资源 bundle，以及由 `AppIcon.png` 生成的 `AppIcon.icns`
- `dist/KingAgent-<版本>-macos.dmg`：把应用拖到「应用程序」

版本号和 build 只读 `Sources/KingAgent/KingAgentApp.swift` 里的 `AppInfo.version` / `AppInfo.build`。产物架构跟编译机一致；GitHub 的 `macos-15` runner 是 Apple Silicon，所以 Release 里的 DMG 是 arm64。

资源 bundle 只放在 `Contents/Resources`，不放在 `.app` 根目录。`swift build` 给可执行文件生成的 `Bundle.module` 只查根目录和编译机的 `.build` 路径，找不到就直接崩溃；根目录多放一个 bundle 又会让 `codesign --verify --strict` 报 `unsealed contents present in the bundle root`。应用自己的图片走 `AppResources`，先查 `Contents/Resources`。SwiftTerm 1.20 加载 `Shaders.metal` 时同样先查这里，不会调用 `Bundle.module`。

应用不开 App Sandbox，因为它要拉起系统 `ssh` 和伪终端。Bundle ID 是 `com.thirking.KingAgent`，改 `scripts/package_app.sh` 顶部的 `BUNDLE_ID` 即可。`scripts/package_app.sh --plan` 只打印版本、签名方式和更新地址，不编译。

## 发布

安装包由 `.github/workflows/release.yml` 上传到 GitHub Release。`GITHUB_TOKEN` 由 Actions 提供，不用另外建。两种触发方式：

1. **版本标签。** 先改 `AppInfo.version`（例如 `1.2.0`）并合进 `main`，再打同名标签推送。工作流文件必须已经在被打标签的那次提交里，所以第一次要先合并这条流水线，再打标签。

   ```bash
   git tag v1.2.0
   git push origin v1.2.0
   ```

   标签必须是 `v` 加上 `AppInfo.version`。对不上时工作流失败，避免发出编号不一致的安装包。

2. **手动运行。** 工作流合进默认分支 `main` 之后，在 Actions 里打开 Release，用 `workflow_dispatch` 跑当前提交。它会按这份源码里的 `AppInfo.version` 创建或更新 `vX.Y.Z`。如果这个标签已经指向别的提交，工作流会停下来，不会把新包装到旧标签上。

重新跑同一个标签会覆盖同名附件。发布说明里会写明这次是临时签名、仅 Developer ID，还是已经公证。

仓库还没配置签名 Secret 时，工作流仍会打出 **ad-hoc 签名** 的 DMG 并完成 Release，不会因为「证书还没配」而失败。同一次发布还会附上 `appcast.json`，给应用内更新用。私有 Release 上的这个文件不能给未登录的应用直接读，见下一节。

## 应用内更新

应用菜单（「KingAgent」）里，「关于 KingAgent」下面有 **检查更新…**。启动大约 30 秒后会在后台查一次，之后每 24 小时最多一次。有新版本时，若应用不在前台，先记下，等回到前台再打开面板。没有配置更新地址时，后台**不会**联网。手动检查不受这个间隔限制。只要请求发出去了（包括失败和取消），后台 24 小时内不再自动请求。

检查只下载一份 JSON（15 秒超时，超过 512 KB 就停），不下载 DMG，也不在应用内替换安装包。查到新版本时，面板用中文写明当前版本、新版本、发布说明和 SHA-256，并给出下载链接。下载后打开磁盘映像，把 KingAgent 拖到「应用程序」覆盖原应用。「稍后」会记住这个版本号，后台不再为同一版本弹窗；菜单里仍可以手动打开。

不使用 Sparkle 自动安装。Sparkle 替换应用需要 Developer ID 签名，以及单独的 EdDSA 私钥（放在 Actions Secret 里，给 appcast 签名）。没有 Apple 证书时，这条流水线只做 ad-hoc 签名，这种包做不了应用内替换。所以这里只打开下载链接。**不配置任何 Apple Secret，检查更新也能用**；缺的是下面的公开地址，不是签名。

### 为什么不能直接问 GitHub

仓库 `thirking/KingAgent` 是私有的。未登录请求 `https://api.github.com/repos/thirking/KingAgent/releases/latest`，以及私有 Release 的附件，都会得到 **404**。应用里不放 token。更新源必须是公网 HTTPS 上的 `appcast.json`。

地址按这个顺序读取，用第一个合法的：

1. 环境变量 `KA_UPDATE_FEED_URL`（`swift run` / `./run` 时临时指定）
2. 本机 `defaults write com.thirking.KingAgent KAUpdateFeedURL -string 'https://…/appcast.json'`（只对打好包的应用生效，Bundle ID 是 `com.thirking.KingAgent`）
3. 安装包 `Info.plist` 的 `KAUpdateFeedURL`，由 `scripts/package_app.sh` 在打包时写入

### 维护者要配置的

选一条。都放在仓库 **Settings → Secrets and variables → Actions**。地址是公开的，用 **Variables**。Token 才用 **Secrets**。一项都不填时，发布照常完成，应用里点「检查更新…」会说明尚未配置。

**公开的 GitHub 仓库（配一次即可，之后随 Release 自动更新）**

1. 新建一个**公开**仓库，并至少提交一次（空仓库没有默认分支，创建不了 Release）。
2. Variable `PUBLIC_RELEASE_REPO` = `owner/name`。
3. Secret `PUBLIC_RELEASE_TOKEN`：fine-grained token，只勾这个公开仓库的 Contents 读写。不要用本仓库的 `GITHUB_TOKEN`，它写不了别的仓库。也不要把这个 token 放进 Variables。

打包时应用会写入：

`https://github.com/owner/name/releases/latest/download/appcast.json`

DMG 链接指向同一次公开 Release 的 `KingAgent-<版本>-macos.dmg`。工作流在本仓库的 Release 创建成功之后，若 `PUBLIC_RELEASE_REPO` 指向另一个仓库，再把 DMG、`.sha256` 和 `appcast.json` 上传过去。变量为空，或就是当前仓库时，这一步跳过：附件已经在这次 Release 上。指向别的仓库但没配 `PUBLIC_RELEASE_TOKEN`，或仓库名不合法时，本仓库的 Release 已经发出，公开这一步会失败，日志里写明原因。

**自己的静态地址**

1. Variable `UPDATE_FEED_URL`：`appcast.json` 的公网 HTTPS 地址（可以是另一座公开仓库的 GitHub Pages，流水线**不会**自动推 Pages）。
2. Variable `UPDATE_DOWNLOAD_BASE_URL`：DMG 所在目录的公网 HTTPS 地址，不要以文件名结尾。appcast 里的链接是 `<目录>/KingAgent-<版本>-macos.dmg`。
3. 每次发布后，从私有 Release 下载 `appcast.json` 和 DMG，放到这两个地址。覆盖同名的 `appcast.json` 即可。

`UPDATE_DMG_URL` 可选，是这一次 DMG 的完整 HTTPS 地址，用来盖过上面的目录。`UPDATE_FEED_URL` 优先于 `PUBLIC_RELEASE_REPO` 推导出的地址；两个都填时，应用读 `UPDATE_FEED_URL`，公开仓库仍会上传。

本机可以先看解析结果，不编译：

```bash
UPDATE_FEED_URL=https://example.com/appcast.json \
UPDATE_DOWNLOAD_BASE_URL=https://example.com/kingagent \
scripts/package_app.sh --plan
```

### appcast.json

`scripts/package_app.sh` 写到 `dist/appcast.json`，并随私有 Release 上传。`version` 是这份格式的版本，目前只认 `1`。`items` 里只放本次发布；应用在其中选比当前 `AppInfo.version` / `AppInfo.build` 更新的一条。版本号必须是 `MAJOR.MINOR.PATCH`，`build` 是整数字符串（写成数字也可以）。

```json
{
  "version": 1,
  "items": [
    {
      "version": "1.2.0",
      "build": "1",
      "title": "KingAgent 1.2.0",
      "notes": "发布说明",
      "downloadURL": "https://example.com/kingagent/KingAgent-1.2.0-macos.dmg",
      "sha256": "…",
      "pubDate": "2026-12-01T00:00:00Z"
    }
  ]
}
```

## 签名与公证

签名和公证都可选。Secret 放在仓库的 **Settings → Secrets and variables → Actions → Secrets**。不要写进仓库，也不要放进 Actions Variables，变量会出现在日志里。

证书类型必须是 **Developer ID Application**（给 Mac App Store 以外的用户）。不要用 Apple Development，也不要用 Apple Distribution / Mac App Distribution。

### 准备证书

1. 加入 [Apple Developer Program](https://developer.apple.com/programs/)。
2. 用「钥匙串访问」生成证书签名请求（Certificate Signing Request）。
3. 在 [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/certificates/list) 新建 **Developer ID Application**，提交上一步的 CSR。也可以在 Xcode → Settings → Accounts → Manage Certificates 里创建同一种证书。
4. 在钥匙串里展开该证书，确认下面有私钥。把证书和私钥一起导出为 `.p12`，并设置导出密码。
5. 在本机执行 `base64 -i YourCert.p12 | pbcopy`，把剪贴板内容存为 Secret。

### 准备公证

两套凭据任选其一。

**App Store Connect API（推荐，适合 CI）**

1. 打开 [App Store Connect](https://appstoreconnect.apple.com/) → 用户和访问 → 集成 → App Store Connect API。
2. 生成 Team 密钥，权限至少为 Developer。下载 `.p8`（只能下载一次），记下 Key ID，以及页面上的 Issuer ID。

**Apple ID**

1. 用能管理这个 Team 的 Apple ID 登录 [account.apple.com](https://account.apple.com)。
2. 在「登录与安全」里生成 App 专用密码。
3. Team ID 是开发者账号里的 10 位字符。

### Secret 一览

CI 不读这些值。Release 里一项都不必填。

| Secret | 何时需要 | 内容 |
| --- | --- | --- |
| `APPLE_CERTIFICATE` | Developer ID 签名时，和密码成对 | `.p12` 的 base64 |
| `APPLE_CERTIFICATE_PASSWORD` | 同上 | 导出 `.p12` 时设的密码 |
| `APPLE_SIGNING_IDENTITY` | 可选 | 例如 `Developer ID Application: Name (TEAMID)`。不设就用 `.p12` 里的 Developer ID Application |
| `APPLE_API_KEY` | API 公证时这三项一起设 | `.p8` 全文（含 BEGIN/END 行），或该文件的 base64 |
| `APPLE_API_KEY_ID` | 同上 | Key ID |
| `APPLE_API_ISSUER` | 同上 | Issuer ID |
| `APPLE_ID` | Apple ID 公证时这三项一起设 | Apple ID 邮箱 |
| `APPLE_APP_SPECIFIC_PASSWORD` | 同上 | App 专用密码 |
| `APPLE_TEAM_ID` | 同上 | 10 位 Team ID |

行为：

- 证书和密码都没设：ad-hoc 签名，跳过公证，Release 照常创建。
- 两项都有：用 Developer ID 和 Hardened Runtime 签名（授权文件是空的 `scripts/KingAgent.entitlements`），并给 DMG 加时间戳。
- 只填了证书或密码其中一项，或某一套公证凭据不齐：跳过对应步骤，在日志里警告，不因此让整个发布失败。
- 证书齐、并且 API 或 Apple ID 其中一套也齐：`xcrun notarytool submit --wait`，成功后 `stapler staple`。Apple 拒绝公证，或密码是错的，发布会失败，避免把没公证的包当成已公证。
- 两套公证凭据都配齐时用 API 密钥。

本机打包认同一组环境变量。没有配过时，`scripts/package_app.sh` 打出来的就是 ad-hoc 签名的 DMG。

## Gatekeeper

没有 Developer ID 签名、也没有公证的 DMG，从浏览器或 GitHub Release 下载后会被 Gatekeeper 拦截。常见提示是「无法验证开发者」或「已损坏」。安装包已经生成；拦截的是系统给下载文件加上的隔离标记。

确认来源后，可以在访达里按住 Control 点按 `KingAgent.app`，选择「打开」。或者拷进「应用程序」之后执行：

```bash
xattr -dr com.apple.quarantine /Applications/KingAgent.app
```

配齐上面的 Secret 并重新发布之后，装订过票据的 DMG 可以直接打开，不需要这条命令。

## 项目结构

```
Sources/KingAgent/
  KingAgentApp.swift
  AppModel.swift
  Models/          # HostProfile / Chat / FS 模型
  Services/        # SSH、AgentBridge、RemoteFS、Magpie、Terminal、UpdateChecker
  Views/           # SwiftUI 界面
  Support/         # Shell 引用、ANSI 处理
```
