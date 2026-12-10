# 协议与状态机

本文是 `relay.ps1` / `service.mjs` 的行为说明。凡有冲突，以脚本实际校验为准。

## 1. 信封（Envelope）

一条消息就是一个 JSON 文件，字段固定：

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | 是 | `msg_<unix秒>_<6位hex>`，全局唯一，也是文件名 |
| `task_id` | 是 | 归属任务；未传时退化为消息 id（不推荐，会变成零散事件） |
| `from` | 是 | 发件角色，必须在 `policy.roles` 内 |
| `to` | 是 | 收件角色，必须在 `policy.roles` 内，且方向过白名单 |
| `action_type` | 是 | 必须取自 `policy.actionTypes` |
| `channel` | 是 | `local` 或 `desktop` |
| `subject` | 否 | 一行摘要，给人和面板看 |
| `payload` | 是 | 任意对象，语义由 `action_type` 决定 |
| `desktop_task` | 条件 | 仅 `channel=desktop` 时必带 |
| `created_at` | 是 | 本地时间 `yyyy-MM-ddTHH:mm:ss` |
| `status` | 是 | `pending` / `read` / `closed` |

## 2. 落盘规则

发送时同时写两份副本并追加流水：

```
relay/<to>/inbox/<id>.json      收件方
relay/<from>/outbox/<id>.json   发件方存档
relay/ledger.jsonl              追加一行压缩 JSON
```

两份内容必须逐字节一致；`mark` 改状态时两份同步改。`check` 会比对，不一致即报违规。这样"我发过没发过"永远可回溯。

## 3. 权限模型

`policy.json` 由 `init.ps1` 按 `hub` 自动生成：

- 中枢 ↔ 每个下属：双向允许
- 下属 ↔ 下属：显式 `denied`，理由"平级隔离：消息必须经中枢中转"

判定顺序（`Test-Edge`）：

1. `from == to` → 拒（禁止自发自收）
2. 任一角色不在 `roles` → 拒
3. 命中 `allowed` → 放行
4. 命中 `denied` → 拒，返回该条 `reason`
5. 都不命中 → 拒（白名单外一律拒绝）

这是一条白名单默认拒绝的策略：新增角色必须显式授权。

## 4. 动作类型语义

| action_type | 谁发 | payload 建议 | 对状态的影响 |
|---|---|---|---|
| `dispatch` | 中枢 | `{ spec, deadline?, constraints? }` | 任务从 `dispatched` 开始 |
| `progress` | 下属 | `{ files[], verify, notes }` | 任务变 `running` |
| `question` | 下属 | `{ prompt, options[], blocking, impact? }` | 任务变 `waiting`（blocking 时进 `/pending.questions`） |
| `choice` | 中枢 | `{ msgId, choice, reason? }` | 对应 question 转 `answered`，任务回 `running` |
| `done` | 下属 | `{ deliverable, verify }` | 任务变 `delivered` |
| `blocked` | 下属 | `{ reason, need }` | 任务变 `blocked` |
| `verdict` | 审查 | `{ result: pass\|reject, findings[] }` | 由中枢读，不自动改状态 |
| `notice` | 任意 | `{ text }` | 仅记录 |

## 5. 选择框回传协议

下属遇到需要人/中枢拍板的分叉时，不能只发一句"请确认"，必须发 `question` 且满足：

- `payload.prompt`：问句本身
- `payload.options`：非空数组，每项 `{ key, label, desc? }`，`key` 是短标识（`a`/`b`/`c`），`label` 是按钮文案
- `payload.blocking`：布尔。`true` 表示"不答就没法继续"，服务会把它挂到 `/pending.questions`

可选补充：`payload.suggested`（你倾向哪个 key 及理由）、`payload.impact`（选错会怎样）。

中枢裁决用 `choice` 回填，`payload.msgId` 指向原问句，服务据此把该问句标成 `answered`，任务从 `waiting` 回到 `running`。

`relay.ps1 send` 对这三点做强校验，缺一个直接抛错，不生成文件。

## 6. 状态机

任务状态（由服务推导，不手写）：

```
dispatched ──有事件──> running ──有 open question──> waiting
                          │                            │
                          │<────── choice ─────────────┘
                          │
                          ├── done ──> delivered
                          └── blocked ──> blocked
```

优先级：`waiting` > `delivered` > `blocked` > `running`。即一条任务同时有未答提问和 `done`，先算 `waiting`——因为提问意味着下结论前还有缺口。

角色状态：`alive` 由进程扫描得出（命令行含 `procMatch` 且能抓到 `--resume <sessionId>`），`activeTask` 来自 `meta.active`。

## 7. 审计项

`relay.ps1 check` 逐项检查，任何一条不过即退出码 1：

1. 所有 `*.json`（除 `policy.json`）必须是合法 JSON
2. 信封八个必填字段齐全
3. 文件名必须等于 `<id>.json`
4. 每个 id 最多出现 2 份，且必须一 in 一 out
5. 同 id 的 inbox/outbox 内容完全一致
6. `from → to` 方向必须过白名单
7. `status` 必须在 `messageStatus` 内
8. `action_type` 必须在 `actionTypes` 内

## 8. 并发与原子性

- 写文件走 `临时文件 → rename`，避免读到半截 JSON
- `state.json` 同样原子替换
- 消息 id 含秒级时间戳 + 6 位随机十六进制，同秒并发冲突概率极低；`check` 会兜底查出重复
- 服务只读 relay，不写 relay；任何状态变更都由 `relay.ps1` 完成。职责单一，避免双写打架

## 9. 迁移与兼容

- `version` 字段保留，破坏性变更时递增
- 旧消息若用了已删除的 `action_type`，`check` 会报错。做法：批量改 `action_type` 到新枚举，或临时把旧值加回 `policy.actionTypes`，迁移完再删
- `policy.json` 是行为契约，改它等于改规则，应提交进版本库并在 PR 里说明

## 10. 投递规范（重要）

派单时最容易出错的不是协议，是**传输**。规则只有一条：**命令行只放标识，内容放文件。**

命令行允许出现的东西：`-From` `-To` `-TaskId` `-ActionType`，以及一行 `-Subject`。

不该出现在命令行的东西：多段说明、步骤清单、文件路径清单、含引号的 JSON、带换行的文本。

三种典型故障：

| 故障 | 机制 | 症状 |
|---|---|---|
| 引号转义 | `-PayloadJson` 里嵌套双引号需手写 `\"`，PowerShell 单引号内又不能用 `''` 表达 | JSON 解析失败，或字段被吞 |
| 折行截断 | 终端把长行软换行为多行，复制/回放时按行处理 | 参数被劈成 `-ActionT` + `ype` 这类碎片 |
| 粘贴残留 | bracketed paste 的 `\e[200~` / `\e[201~` 未被 TUI 吃掉 | 正文首尾混入 `[` 和 `[~` |

正确姿势：

```powershell
# payload.json 放结构化字段
# brief.md     放背景、步骤、验收标准、回传要求
.\relay.ps1 send -From decision -To builder -TaskId T-8 `
  -ActionType dispatch -Subject "T8 分层整改" `
  -PayloadFile .\tmp\payload-t8.json -BriefFile .\tmp\brief-t8.md
```

`-BriefFile` 落到 `payload.brief`，下游读消息即可获得完整上下文。

与之配套的一条纪律：**消息是唯一信息源**。派单时不要再在下游会话的 prompt 里复述一遍"去读哪个文件、做什么、怎么回传"——那会造出第二个信息源，两份内容迟早漂移，而且漂移时没人知道哪份是对的。

如果确实要在下游会话里投递任务，走非交互调用（一次性 `-p`）而不是往交互式终端里粘贴多行中文。
