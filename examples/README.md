# 示例

## minimal —— 两角色最小可跑

一个中枢（`decision`）+ 一个下属（`builder`）的完整骨架，由 `init.ps1` 真实生成，含一条示例 `dispatch` 消息。

```powershell
# 1. 起服务（端口 7901，不与其他项目冲突）
..\..\ctl.ps1 start -Config .\orchestra.config.json

# 2. 看状态：应看到 T-DEMO-01 在 running，builder 待处理 1 条
..\..\ctl.ps1 status -Config .\orchestra.config.json
..\..\ctl.ps1 pending -Config .\orchestra.config.json

# 3. 模拟下属回传进度
..\..\relay.ps1 send -Config .\orchestra.config.json `
  -From builder -To decision -TaskId T-DEMO-01 `
  -ActionType progress -Subject "按钮组件完成" `
  -PayloadJson '{"files":["src/components/Button.tsx"],"verify":"12/12 pass"}'

# 4. 模拟下属提问
..\..\relay.ps1 send -Config .\orchestra.config.json `
  -From builder -To decision -TaskId T-DEMO-01 `
  -ActionType question -Subject "要不要导出 default" `
  -PayloadJson '{"prompt":"同时导出 named 和 default？","blocking":true,"impact":"影响调用方写法","options":[{"key":"a","label":"都要","desc":"灵活"},{"key":"b","label":"只 named","desc":"统一"}]}'

# 5. 提问应出现在 /pending 的 questions 里
..\..\ctl.ps1 pending -Config .\orchestra.config.json

# 6. 收工
..\..\ctl.ps1 stop -Config .\orchestra.config.json
```

## 想看完整三角色？

```powershell
..\..\init.ps1 -ProjectRoot E:\code\demo3 -Roles decision,builder,reviewer -Port 7902
```

生成后 `relay\policy.json` 里会自动出现两条"平级隔离"规则：`builder->reviewer` 与 `reviewer->builder` 均被拒。
