<#
.SYNOPSIS
    为一个新项目初始化 orchestra 协作骨架（relay 目录 + 权限矩阵 + 任务台账 + 配置 + 启动器模板）。
.DESCRIPTION
    只生成骨架，不复制业务代码。生成后即可 `ctl.ps1 start`。
.EXAMPLE
    .\init.ps1 -ProjectRoot E:\code\myproj -Roles decision,builder,reviewer -Port 7801
    .\init.ps1 -ProjectRoot E:\code\myproj -RelayDir scripts\relay -StateDir .orchestra -Force
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ProjectRoot,
  [string[]]$Roles = @('decision', 'builder', 'reviewer'),
  [string]$Hub = 'decision',
  [string]$RelayDir = 'relay',
  [string]$StateDir = '.orchestra',
  [int]$Port = 7788,
  [string]$Name = '',
  [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ProjectRoot)) {
  New-Item -ItemType Directory -Force -Path $ProjectRoot | Out-Null
  Write-Host "created project root: $ProjectRoot" -ForegroundColor DarkGray
}
$ProjectRoot = (Resolve-Path -LiteralPath $ProjectRoot).Path
if ($Roles -notcontains $Hub) { throw "hub '$Hub' must be one of -Roles: $($Roles -join ',')" }
if ($Roles.Count -lt 2) { throw 'need at least 2 roles' }

$projectName = if ($Name) { $Name } else { Split-Path -Leaf $ProjectRoot }
$relayAbs = if ([System.IO.Path]::IsPathRooted($RelayDir)) { $RelayDir } else { Join-Path $ProjectRoot $RelayDir }
$stateAbs = if ([System.IO.Path]::IsPathRooted($StateDir)) { $StateDir } else { Join-Path $ProjectRoot $StateDir }

function Write-JsonFile {
  param([string]$Path, [object]$Obj, [switch]$NoClobber)
  if ($NoClobber -and (Test-Path -LiteralPath $Path) -and -not $Force) {
    Write-Host "skip existing: $Path" -ForegroundColor DarkGray
    return
  }
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $Obj | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding UTF8
  Write-Host "wrote: $Path" -ForegroundColor Green
}

# 1. relay 目录
foreach ($r in $Roles) {
  foreach ($sub in 'inbox', 'outbox') {
    $d = Join-Path (Join-Path $relayAbs $r) $sub
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  }
}
$ledger = Join-Path $relayAbs 'ledger.jsonl'
if (-not (Test-Path -LiteralPath $ledger)) { New-Item -ItemType File -Path $ledger | Out-Null }
Write-Host "relay ready: $relayAbs" -ForegroundColor Green

# 2. 权限矩阵
$allowed = @()
$denied = @()
foreach ($r in $Roles) {
  if ($r -eq $Hub) { continue }
  $allowed += [ordered]@{ from = $Hub; to = $r; note = "中枢下发 $r" }
  $allowed += [ordered]@{ from = $r; to = $Hub; note = "$r 回传中枢" }
}
$others = @($Roles | Where-Object { $_ -ne $Hub })
for ($i = 0; $i -lt $others.Count; $i++) {
  for ($j = 0; $j -lt $others.Count; $j++) {
    if ($i -eq $j) { continue }
    $denied += [ordered]@{ from = $others[$i]; to = $others[$j]; reason = '平级隔离：下属之间禁止直连，消息必须经中枢中转' }
  }
}
$policy = [ordered]@{
  version       = 1
  description   = "$projectName 多角色 JSON 互传权限矩阵（orchestra 生成）"
  roles         = $Roles
  hub           = $Hub
  allowed       = $allowed
  denied        = $denied
  hardRules     = @(
    '禁止自发自收：from 与 to 不得相同',
    '白名单外的任意方向一律拒绝，由 relay.ps1 send 强制、check 审计',
    '每条消息必须带合法信封：id/task_id/from/to/action_type/channel/payload/created_at/status',
    'action_type 必须取自 actionTypes；question 必须带 payload.prompt 与 payload.options[{key,label}] 与 payload.blocking',
    'task_id 必须是登记过的任务号，不得用消息 id 充当'
  )
  actionTypes   = @('dispatch', 'progress', 'question', 'choice', 'done', 'blocked', 'verdict', 'notice')
  questionRequiredFields = @('prompt', 'options', 'blocking')
  channels      = @('local', 'desktop')
  messageStatus = @('pending', 'read', 'closed')
}
Write-JsonFile -Path (Join-Path $relayAbs 'policy.json') -Obj $policy -NoClobber

# 3. 任务台账
$metaPath = Join-Path $stateAbs 'meta.json'
$meta = [ordered]@{
  version = 1
  active  = [ordered]@{}
  tasks   = [ordered]@{}
}
foreach ($a in $Roles) {
  if ($a -ne $Hub) { $meta.active[$a] = '' }
}
Write-JsonFile -Path $metaPath -Obj $meta -NoClobber
if (-not (Test-Path -LiteralPath (Join-Path $stateAbs '.gitignore')) -and $stateAbs.StartsWith($ProjectRoot)) {
  Set-Content -LiteralPath (Join-Path $stateAbs '.gitignore') -Value @('state.json', 'service.log', 'service.pid', '*.tmp') -Encoding UTF8
}

# 4. 配置
$cfg = [ordered]@{
  name        = $projectName
  projectRoot = $ProjectRoot
  relayDir    = $RelayDir
  stateDir    = $StateDir
  port        = $Port
  bind        = '127.0.0.1'
  pollMs      = 2000
  procPollMs  = 10000
  procMatch   = 'doubao-cli'
  roles       = $Roles
  agents      = [ordered]@{}
}
foreach ($a in $Roles) {
  if ($a -eq $Hub) { continue }
  $cfg.agents[$a] = [ordered]@{
    sessionId    = ''
    shell        = 'cmd'
    title        = "$projectName-$a"
    startCommand = "scripts\start-$a.cmd"
  }
}
$cfgPath = Join-Path $ProjectRoot 'orchestra.config.json'
Write-JsonFile -Path $cfgPath -Obj $cfg

# 5. 启动器模板（每个下属角色一个 .cmd，需按实际 CLI 改写）
$scriptDir = Join-Path $ProjectRoot 'scripts'
if (-not (Test-Path -LiteralPath $scriptDir)) { New-Item -ItemType Directory -Force -Path $scriptDir | Out-Null }
foreach ($a in $Roles) {
  if ($a -eq $Hub) { continue }
  $cmdPath = Join-Path $scriptDir "start-$a.cmd"
  if ((Test-Path -LiteralPath $cmdPath) -and -not $Force) {
    Write-Host "skip existing: $cmdPath" -ForegroundColor DarkGray
    continue
  }
  $lines = @(
    '@echo off',
    'chcp 65001 >nul',
    "title $projectName-$a",
    "cd /d $ProjectRoot",
    'rem TODO: 下面换成该角色实际使用的 CLI 启动命令（保持 cmd 宿主，不要用 PowerShell 起会话）',
    'rem 示例：',
    'rem   "C:\Program Files\nodejs\node.exe" "<cli>\scripts\run.cjs" --resume <会话ID> --dangerously-bypass-approvals-and-sandbox -C "' + $ProjectRoot + '"',
    "echo [$projectName-$a] relay: $PSScriptRoot\relay.ps1   状态: http://127.0.0.1:$Port/pending",
    'pause'
  )
  Set-Content -LiteralPath $cmdPath -Value $lines -Encoding UTF8
  Write-Host "wrote: $cmdPath (需填 CLI 命令)" -ForegroundColor Green
}
Write-Host ''
Write-Host 'next steps:' -ForegroundColor Cyan
Write-Host "  1) 在各 agents.* 填 sessionId / startCommand"
Write-Host "  2) 在 $metaPath 登记 tasks 与 active"
Write-Host "  3) $PSScriptRoot\ctl.ps1 start -Config `"$cfgPath`""
Write-Host "  4) $PSScriptRoot\ctl.ps1 status -Config `"$cfgPath`""
