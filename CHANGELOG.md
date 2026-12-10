# Changelog

遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号用 SemVer。

## [1.1.0] - 2026-12-10

### 新增

- `relay.ps1 send` 支持 `-PayloadFile <path>`：payload 直接从 JSON 文件读，命令行不再手写转义 JSON
- `relay.ps1 send` 支持 `-BriefFile <path>`：正文（背景/步骤/验收/回传要求）以 `payload.brief` 挂到消息上
- `-PayloadJson` 与 `-PayloadFile` 互斥，同时传直接报错；文件不存在也明确报错
- `docs/PROTOCOL.md` 新增「投递规范」章节，说明命令行折行、引号转义、bracketed paste 残留三类故障

### 修复

- `init.ps1` 在项目根不存在时自动创建，而不是直接抛错
- `init.ps1` relay 子目录改用链式 `Join-Path`，不再依赖反斜杠字面量

### 变更

- README 补充长内容投递的推荐写法与对应故障说明

## [1.0.0] - 2026-12-10

首个公开版本。从实际项目里抽出来的通用协作底座，去掉了所有项目特有逻辑。

### 新增

- `init.ps1`：一条命令为任意项目生成协作骨架（relay 目录树、权限矩阵、任务台账、配置、启动器模板），`-Force` 才覆盖已有文件
- `service.mjs`：常驻状态服务。轮询 relay 消息并归并成任务事件，扫描下属进程存活，原子写 `state.json`，开只读 HTTP（`/health` `/state` `/pending` `/agents` `/task/:id`）。零第三方依赖
- `ctl.ps1`：`start|stop|restart|status|pending|task|state|agents|log`
- `relay.ps1`：`send|inbox|check|mark`，强制权限矩阵、`action_type` 枚举、`question` 三必填字段
- `docs/PROTOCOL.md`：信封字段、落盘规则、权限判定顺序、动作语义、选择框回传约定、状态机、审计项
- `examples/minimal`：两角色最小骨架，含示例 `dispatch` 消息

### 设计要点

- **白名单默认拒绝**：`policy.json` 只放行中枢 ↔ 下属，下属之间显式隔离
- **伪造不了历史**：每条消息同时在收件方 `inbox` 与发件方 `outbox` 落一份，`check` 比对一致性
- **状态不靠人报**：任务状态由事件流推导，`waiting` / `delivered` / `blocked` 自动切换
- **服务不写 relay**：只读消息、只写 `state.json`，避免双写打架
- **实现与项目分离**：项目侧只留配置和几行薄壳，升级只改工具目录

### 兼容性

- Node.js ≥ 18；PowerShell 7+ 推荐
- Windows 优先；macOS / Linux 可跑（进程扫描已做 `ps -eo pid=,args=` 分支，`ctl.ps1 start` 在非 Windows 用重定向日志代替隐藏窗口）
