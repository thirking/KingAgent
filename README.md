# KingAgent

Swift 原生 macOS Agent Desktop：通过 SSH 连接远程项目，在图形界面里驱动远程编码 Agent（Claude Code / Grok Build / Codex），并直接切换远程主机上的模型配置。

## 功能

- **SSH 连接管理**：主机列表、密钥认证、ControlMaster 多路复用
- **Agent 聊天**：托管远程 CLI Agent，展示回复与工具调用
- **模型切换**：读写远程 `~/.claude/settings.json`、`~/.grok/config.toml`、`~/.codex/config.toml`
- **远程文件**：目录浏览 + 简易编辑器（读/写）
- **内置终端**：`ssh -tt` PTY 会话

## 架构

```
KingAgent (SwiftUI)
    │
    ├─ SSHClient ──────────► 系统 ssh + ControlMaster
    │                           │
    ├─ AgentBridge ─────────────┼──► claude -p --stream-json
    │                           ├──► grok --single --output-format streaming-json
    │                           └──► codex exec
    ├─ RemoteFS / ModelConfig ──► 远程 python3 读写配置与文件
    └─ TerminalSession ─────────► ssh -tt + openpty
```

Agent 运行时参考 [grok-build](https://github.com/xai-org/grok-build) 的 headless / streaming 输出约定，本仓库不内嵌完整 Agent 运行时，而是托管远程已安装的 CLI。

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
4. **Agent** 页发送任务；Claude 自动进入多轮流式会话
5. **模型** 页选择模型并「应用到远程」
6. 顶栏「远程文件」打开目录浏览与编辑器；「终端」展开内置终端

## 安全说明

- SSH 使用 `BatchMode=yes`，不会在界面内提示密码；请用密钥认证
- Claude 远程会话使用 `--dangerously-skip-permissions`，请只连可信主机
- 模型配置写入会覆盖远程对应字段，保存前可在界面预览当前配置

## 验证

停止行为的本地回归验证（使用模拟 Agent，无需 SSH 主机）：

```bash
python3 scripts/verify_agent_stop.py
```

覆盖远端进程与工具子进程终止、迟到输出隔离、停止后重发、启动中取消、停止失败重试、启动/停止期间切换对话，以及状态目录权限校验。测试使用独立的应用数据目录，不读写现有聊天记录。

Unix 端同时按进程树和继承的运行标识清理脱离进程组的工具；Windows 端使用 Job Object 管理工具子进程。Windows 原生回归可在目标主机的仓库目录执行 `python scripts/tests/verify_remote_agent_process.py`，macOS 上会跳过该项。

远端运行状态保存在 `~/.kingagent/runs/`，Unix 下该目录必须由当前用户拥有且只允许该用户访问。

## 项目结构

```
Sources/KingAgent/
  KingAgentApp.swift
  AppModel.swift
  Models/          # HostProfile / Chat / FS 模型
  Services/        # SSH、AgentBridge、RemoteFS、ModelConfig、Terminal
  Views/           # SwiftUI 界面
  Support/         # Shell 引用、ANSI 处理
```
