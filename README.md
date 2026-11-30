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

## 项目结构

```
Sources/KingAgent/
  KingAgentApp.swift
  AppModel.swift
  Models/          # HostProfile / Chat / FS 模型
  Services/        # SSH、AgentBridge、RemoteFS、Magpie、Terminal
  Views/           # SwiftUI 界面
  Support/         # Shell 引用、ANSI 处理
```
