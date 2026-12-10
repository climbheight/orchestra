# orchestra

> 多智能体协作的编排底座：一个常驻状态服务 + 一套文件系统消息总线，让"决策 / 构建 / 审查"三类 AI 会话各干各的、各报各的，状态随时可查。

orchestra 不绑项目、不绑模型、不绑 CLI。项目侧只留一个配置文件加几个薄壳，实现全在工具目录里。

---

## 它解决什么问题

当你同时开三个 AI 会话协作时，通常会出现这些毛病：

- **状态散落**：谁在做哪个任务、做到第几步，只在聊天记录里，翻不到。
- **互相打架**：构建方直接指挥审查方，或者两个下属互相改对方的活，责任边界糊了。
- **离线即失联**：下属跑完一轮就静默，你得手动去会话里问"好了没"。
- **交互卡死**：下属遇到选择题（要不要这样做？）时，消息里只有一句"请确认"，看不出选项、影响、是否阻塞。

orchestra 的做法：

| 问题 | 解法 |
|---|---|
| 状态散落 | 常驻服务轮询消息、归并成任务，落 `state.json` + 只读 HTTP |
| 互相打架 | `policy.json` 权限矩阵，中枢可下发可回收，下属之间**平级隔离**，越权直接拒发 |
| 离线即失联 | 异步 JSON 回传：下属阶段性 `progress`、完成 `done`、卡住 `blocked`，服务实时并入状态库 |
| 交互卡死 | `question` 必须带 `prompt/options/blocking`，选项结构化，抛到 `/pending` 等中枢裁决 |
| 会话必须常开 | 不必。派单 → 下属跑完回传 → 会话可关；服务只认文件和进程，不依赖窗口 |

---

## 架构

```
                    ┌──────────────────────────────┐
                    │  decision（中枢 / 决策层）      │
                    │  派单 · 裁决 · 台账 · 验收      │
                    └───────────┬──────────────────┘
                       dispatch │ ▲ progress/done/question/blocked
                ┌───────────────┴───────────────┐
                ▼                               ▼
      ┌──────────────────┐            ┌──────────────────┐
      │  builder（构建层） │  ✗ 直连 ✗  │  reviewer（审查层）│
      └──────────────────┘            └──────────────────┘

      relay/            文件系统消息总线（每角色 inbox/outbox + ledger）
      state.json        常驻服务归并出的实时状态快照
      policy.json       权限矩阵、动作枚举、必填字段
      meta.json         任务台账（谁负责哪个任务、当前阶段）
```

三个角色是默认值，不是限制：`roles` 可以是 2 个、5 个，`hub` 可以是任意一个。

---

## 环境要求

| 项 | 要求 | 说明 |
|---|---|---|
| Node.js | **≥ 18**（推荐 20/22） | `service.mjs` 只用内置模块，无 npm 依赖 |
| PowerShell | **7+**（Windows 用 `pwsh` 或 `powershell.exe`） | 工具层脚本；5.1 也能跑大部分命令 |
| 操作系统 | Windows 10/11；macOS / Linux 可用 | 进程扫描已做跨平台分支 |
| 下游 CLI | 任意能"按会话恢复 + 非交互执行"的 CLI | 默认按 `doubao-cli` 匹配命令行，可改 `procMatch` |
| 端口 | 一个空闲本地端口（默认 7788） | 多项目并行必须各用各的端口 |

**不需要** 数据库、消息队列、Redis、Docker。消息就是文件，状态就是一个 JSON。

安装：把整个目录放到任意位置即可，无构建步骤。

```powershell
git clone https://github.com/climbheight/orchestra.git E:\code\tools\orchestra
```

---

## 三分钟跑通

### 1. 给项目生成骨架

```powershell
E:\code\tools\orchestra\init.ps1 -ProjectRoot E:\code\myproj -Port 7801
```

生成：

```
myproj/
├─ orchestra.config.json          # 唯一需要你改的文件
├─ .orchestra/
│  ├─ meta.json                   # 任务台账
│  └─ .gitignore                  # state/pid/log 不入库
├─ relay/
│  ├─ policy.json                 # 权限矩阵（自动生成，三角色全隔离）
│  ├─ ledger.jsonl                # 追加式流水
│  ├─ decision/{inbox,outbox}/
│  ├─ builder/{inbox,outbox}/
│  └─ reviewer/{inbox,outbox}/
└─ scripts/
   ├─ start-builder.cmd           # 模板，需填真实 CLI 命令
   └─ start-reviewer.cmd
```

### 2. 填会话信息

编辑 `orchestra.config.json` 的 `agents`，把下游会话 id 填进去：

```json
"agents": {
  "builder":  { "sessionId": "38459xxxxxxxxxxx", "shell": "cmd", "title": "myproj-build",  "startCommand": "scripts/start-builder.cmd" },
  "reviewer": { "sessionId": "38459yyyyyyyyyyy", "shell": "cmd", "title": "myproj-review", "startCommand": "scripts/start-reviewer.cmd" }
}
```

### 3. 起服务

```powershell
E:\code\tools\orchestra\ctl.ps1 start -Config E:\code\myproj\orchestra.config.json
E:\code\tools\orchestra\ctl.ps1 status -Config E:\code\myproj\orchestra.config.json
```

```
[myproj] service: UP  pid=35272  uptime=12s  state=2026-12-10T11:13:27
agents:
  builder    ALIVE  pid=28000   task=T-BUILD-01
  reviewer   DOWN   pid=-       task=-
```

### 4. 派单、回传、裁决

```powershell
# 中枢派单
.\relay.ps1 send -From decision -To builder -TaskId T-BUILD-01 `
  -ActionType dispatch -Subject "实现登录页" -PayloadJson '{"spec":"docs/LOGIN.md"}'

# 下属阶段回传
.\relay.ps1 send -From builder -To decision -TaskId T-BUILD-01 `
  -ActionType progress -Subject "表单校验完成" -PayloadJson '{"files":["src/Login.tsx"],"verify":"8/8 pass"}'

# 下属提问（必须带选项与是否阻塞）
.\relay.ps1 send -From builder -To decision -TaskId T-BUILD-01 `
  -ActionType question -Subject "要不要保留旧表单" `
  -PayloadJson '{"prompt":"旧表单是否删除？","blocking":true,"impact":"影响回滚成本","options":[{"key":"a","label":"删除","desc":"干净"},{"key":"b","label":"保留","desc":"可回滚"}]}'

# 中枢裁决
.\relay.ps1 send -From decision -To builder -TaskId T-BUILD-01 `
  -ActionType choice -Subject "裁决 a" -PayloadJson '{"choice":"a","msgId":"msg_1730xx_ab12cd"}'

# 审计
.\relay.ps1 check -Config E:\code\myproj\orchestra.config.json
```

服务会自动把提问归到 `/pending` 的 `questions`，任务状态变 `waiting`；裁决后回到 `running`。

---

## 配置参考

`orchestra.config.json`，所有相对路径以**配置文件所在目录**为基准。

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `name` | string | 目录名 | 项目标识，出现在状态输出里 |
| `projectRoot` | string | `.` | 项目根；`relayDir` 相对它解析 |
| `relayDir` | string | `relay` | 消息总线目录；绝对路径亦可 |
| `stateDir` | string | `.orchestra` | 运行时状态目录（state/pid/log/meta） |
| `port` | number | `7788` | 只读 HTTP 端口；多项目要错开 |
| `bind` | string | `127.0.0.1` | 监听地址，建议保持本地 |
| `pollMs` | number | `2000` | 消息轮询间隔 |
| `procPollMs` | number | `10000` | 进程存活扫描间隔 |
| `procMatch` | string | `doubao-cli` | 命令行子串，用于识别下游进程 |
| `roles` | string[] | 三角色 | ≥2，且必须包含 `hub` |
| `hub` | string | `decision` | 中枢角色名（写在 `policy.json` 里） |
| `agents.<role>.sessionId` | string | `''` | 下游 CLI 会话 id，用于进程匹配与 `--resume` |
| `agents.<role>.shell` | string | `cmd` | 宿主类型，仅记录 |
| `agents.<role>.title` | string | role | 窗口标题建议值 |
| `agents.<role>.startCommand` | string | 模板路径 | 启动器，供人手动拉起 |
| `agents.<role>.match` | string | — | 命令行子串。`-p` 一次性会话没有 `--resume`，靠它认领进程 |
| `metaFile` | string | `meta.json` | 台账文件名（在 `stateDir` 下） |

`service.mjs` 也认环境变量 `ORCH_CONFIG`，便于守护脚本使用。

---

## 消息协议

一条消息 = 一个 JSON 文件，同时写进收件方 `inbox/` 和发件方 `outbox/`，并追加到 `ledger.jsonl`。

```json
{
  "id": "msg_1796894804_645985",
  "task_id": "T-BUILD-01",
  "from": "decision",
  "to": "builder",
  "action_type": "dispatch",
  "channel": "local",
  "subject": "实现登录页",
  "payload": { "spec": "docs/LOGIN.md" },
  "created_at": "2026-12-10T17:26:44",
  "status": "pending"
}
```

`action_type` 枚举（`policy.json` 可增删）：

| 值 | 用途 |
|---|---|
| `dispatch` | 中枢下发任务 |
| `progress` | 下属阶段进展 |
| `question` | 下属提问，必须带结构化选项 |
| `choice` | 中枢裁决回填 |
| `done` | 任务完成 |
| `blocked` | 被阻塞，需外部条件 |
| `verdict` | 审查结论（pass / reject + findings） |
| `notice` | 通知，无需动作 |

`status`：`pending` → `read` → `closed`，只能用 `relay.ps1 mark` 改。

`channel=desktop` 时额外要求 `-DesktopTaskJson`，用于把"需要人点一下"的桌面操作附在消息上。

协议细节（校验规则、状态机、选择框回传约定）见 [docs/PROTOCOL.md](docs/PROTOCOL.md)。

---

## 命令参考

### `init.ps1` 初始化项目骨架

```powershell
.\init.ps1 -ProjectRoot <path> [-Roles decision,builder,reviewer] [-Hub decision]
           [-RelayDir relay] [-StateDir .orchestra] [-Port 7788] [-Name myproj] [-Force]
```

`-Force` 才会覆盖已存在的 `policy.json` / `meta.json` / 启动器。

### `ctl.ps1` 服务管理

```powershell
.\ctl.ps1 <command> [-Config <path>] [-Id <taskId>]
```

| 命令 | 作用 |
|---|---|
| `start` / `stop` / `restart` | 启停常驻服务 |
| `status` | 人读的汇总：服务、各角色存活、任务表 |
| `pending` | 待处理消息 + 开放提问（带选项） |
| `agents` | 各角色存活与当前任务（JSON） |
| `task -Id T-1` | 单任务详情 |
| `state` | 完整状态快照 |
| `log` | 尾部日志 |

### `relay.ps1` 收发与审计

```powershell
.\relay.ps1 send -From <role> -To <role> -ActionType <type> [-TaskId T-1]
            [-Subject "…"] [-PayloadJson '{"k":"v"}' | -PayloadFile .\payload.json]
            [-BriefFile .\brief.md] [-Channel local|desktop]
.\relay.ps1 inbox -Role <role> [-All]
.\relay.ps1 check [-RelayDir <dir> | -Config <cfg>]
.\relay.ps1 mark -Role <role> -Id <msgId> -Status read|closed
```

`send` 会强制校验：方向白名单、`action_type` 枚举、`question` 必填三字段、选项非空。`check` 是事后审计：信封完整性、越权、id 唯一、inbox/outbox 内容一致、文件名与 id 一致。

### 长内容别塞命令行

命令行只放标识，内容一律走文件。原因见下面三条：

| 问题 | 表现 |
|---|---|
| 引号转义 | `-PayloadJson '{"a":"b\"c"}'` 里嵌套引号要手工转义，中文与换行更糟 |
| 长度与折行 | 一段几百字的指令被终端折行后，参数可能被截断成 `-ActionT` + `ype` |
| 终端粘贴残留 | 用程序粘贴中文时，bracketed paste 的 `\e[200~` / `\e[201~` 会漏成 `[` 和 `[~` 混进正文 |

推荐写法：payload 写一个 `.json`，正文写一个 `.md`。

```powershell
.\relay.ps1 send -From decision -To reviewer -TaskId T-REVIEW-02 `
  -ActionType dispatch -Subject "复验 T8" `
  -PayloadFile .\tmp\payload-review.json -BriefFile .\tmp\brief-review.md
```

`-BriefFile` 的内容以 `payload.brief` 字段挂在消息里，下游只读消息就能拿到完整背景、步骤、回传要求，不必再靠 prompt 口述。`-PayloadJson` 与 `-PayloadFile` 互斥，同时传会直接报错。

---

## HTTP 接口

只读，仅本机。适合接面板、脚本、监控。

| 路径 | 返回 |
|---|---|
| `/health` | `{ ok, project, pid, uptime, updatedAt }` |
| `/state` | 完整状态快照 |
| `/pending` | `{ pending[], questions[] }` |
| `/agents` | 各角色会话 id、pid、存活、当前任务 |
| `/task/:id` | 单任务（含 events 流与 questions） |

```powershell
curl.exe http://127.0.0.1:7788/pending
```

---

## 任务台账

`.orchestra/meta.json` 是"人写的意图"，`state.json` 是"服务算出来的事实"。前者别让服务改，后者别手改。

```json
{
  "version": 1,
  "active": { "builder": "T-BUILD-02", "reviewer": "T-REVIEW-01" },
  "tasks": {
    "T-BUILD-02": {
      "owner": "builder",
      "title": "分层整改",
      "spec": "docs/REMEDIATION.md#T8",
      "status": "dispatched",
      "phase": "T8",
      "dispatchedAt": "2026-12-10T18:12:00+08:00"
    }
  }
}
```

- `active` 决定一条没写 `task_id` 的消息算到哪个任务上。
- 任务状态由事件推导：有 open question → `waiting`；有 `done` → `delivered`；有 `blocked` → `blocked`。
- 消息里写了未登记的 `task_id`，服务会创建 `(未登记任务)` 占位，提示你补台账。

---

## 接进业务项目的正确姿势

**实现放工具目录，项目只留薄壳。** 这样一套工具服务所有项目，升级只改一处。

```powershell
# <project>/scripts/relay.ps1  —— 3 行
param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
$cfg = Join-Path $PSScriptRoot '..\orchestra.config.json'
& 'E:\code\tools\orchestra\relay.ps1' @Rest -Config $cfg
```

再给每个下属角色一个启动器（本项目约定用 `.cmd`，理由见 FAQ）：

```bat
@echo off
chcp 65001 >nul
title myproj-build
cd /d E:\code\myproj
node "<cli>\scripts\run.cjs" --resume <sessionId> --dangerously-bypass-approvals-and-sandbox -C .
```

---

## 常见问题

**为什么下属会话建议用 cmd 而不是 PowerShell？**
下游 CLI 往往要带"跳过审批/沙箱"参数运行。在 Windows 上，PowerShell 宿主容易叠加执行策略、`$PROFILE`、参数转义等问题，cmd 宿主的行为更可预测。orchestra 不强制，`shell` 字段只是记录。

**下属用 `-p` 一次性跑，状态里一直显示 DOWN？**
`-p` 启动的进程命令行里没有 `--resume <sessionId>`，服务认不出会话。给该角色加 `agents.<role>.match`，填一个只出现在它命令行里的串（任务号、或 prompt 里固定写的 `[agent:build]` 标记）。

**派单时发现指令传过去被截断/串字？**
九成是把长内容写进了命令行。改 `-PayloadFile` / `-BriefFile`，命令行只留 `task_id`、`action_type`、一句话 `subject`。另外别用 `SendKeys` 之类的程序粘贴往终端交互界面灌中文，bracketed paste 的转义序列会漏进正文。

**服务挂了会丢状态吗？**
不会丢消息（消息是文件）。`state.json` 在下次 `start` 时由 relay 内容重建。服务是无状态的推导器。

**两个项目能共用一个服务吗？**
不能，一个服务绑一个 config。多项目就多开，换端口即可，互不干扰。

**必须一直开着下游会话窗口吗？**
不必。派单可以是"非交互一次性执行"（跑完退出），服务靠文件和进程名判断，不依赖窗口。窗口只在需要人肉点选择框时才要。

**`check` 报"越权"但我确实想让他们直连？**
改 `policy.json` 的 `allowed` 加一条即可，`denied` 里对应的平级隔离要同时删掉。这是显式决策，不要靠绕过脚本实现。

**端口被占？**
`ctl.ps1 start` 会先探 `/health`；换 `port` 后 `restart`。

---

## 目录结构

```
orchestra/
├─ init.ps1                    初始化项目骨架
├─ service.mjs                 常驻状态服务（Node，零依赖）
├─ ctl.ps1                     服务启停与查询
├─ relay.ps1                   消息收发与审计
├─ orchestra.config.example.json
├─ docs/PROTOCOL.md            协议与状态机
└─ examples/                   两角色最小示例
```

---

## License

MIT © 2026 climbheight
