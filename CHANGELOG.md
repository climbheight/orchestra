# Changelog

遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号用 SemVer。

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
