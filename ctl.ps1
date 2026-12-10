<#
.SYNOPSIS
    orchestra 通用多角色协作状态服务的启停与查询。
.DESCRIPTION
    配置驱动，不绑定项目：默认读取当前目录下 orchestra.config.json。
.EXAMPLE
    .\ctl.ps1 start
    .\ctl.ps1 status -Config E:\code\zishiku\orchestra.config.json
    .\ctl.ps1 pending
    .\ctl.ps1 task -Id T-BUILD-01
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('start', 'stop', 'restart', 'status', 'pending', 'task', 'state', 'agents', 'log')]
  [string]$Command = 'status',
  [string]$Config = '',
  [string]$Id = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Resolve-Config {
  param([string]$given)
  $candidates = @()
  if ($given) { $candidates += $given }
  $candidates += (Join-Path (Get-Location) 'orchestra.config.json')
  $candidates += (Join-Path $PSScriptRoot 'orchestra.config.json')
  foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
  }
  throw 'orchestra.config.json not found; pass -Config <path>'
}

$cfgPath = Resolve-Config -given $Config
$cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$cfgDir = Split-Path -Parent $cfgPath

function Abs([string]$p, [string]$base) {
  if (-not $p) { return $base }
  if ([System.IO.Path]::IsPathRooted($p)) { return $p }
  return (Join-Path $base $p)
}

$stateDir = Abs $cfg.stateDir $cfgDir
$port = if ($cfg.port) { [int]$cfg.port } else { 7788 }
$bind = if ($cfg.bind) { $cfg.bind } else { '127.0.0.1' }
$name = if ($cfg.name) { $cfg.name } else { 'orchestra' }
$base = "http://${bind}:$port"
$logFile = Join-Path $stateDir 'service.log'
$stateFile = Join-Path $stateDir 'state.json'
$serviceFile = Join-Path $PSScriptRoot 'service.mjs'

function Get-NodeExe {
  $candidates = @(
    'C:\Program Files\nodejs\node.exe',
    (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe')
  )
  foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
  $cmd = Get-Command node -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  throw 'node not found'
}

function Test-Service {
  try { return Invoke-RestMethod -Uri "$base/health" -TimeoutSec 3 } catch { return $null }
}

function Start-Orchestra {
  $alive = Test-Service
  if ($alive) {
    Write-Host "[$name] already running pid=$($alive.pid)  $base" -ForegroundColor Yellow
    return
  }
  if (-not (Test-Path -LiteralPath $serviceFile)) { throw "service.mjs not found: $serviceFile" }
  $node = Get-NodeExe
  $isWindowsHost = $true
  if ($PSVersionTable.PSVersion.Major -ge 6) { $isWindowsHost = $IsWindows }
  if ($isWindowsHost) {
    $argLine = '"' + $serviceFile + '" --config "' + $cfgPath + '"'
    $p = Start-Process -FilePath $node -ArgumentList $argLine -WorkingDirectory $cfgDir -WindowStyle Hidden -PassThru
  } else {
    $bootLog = Join-Path $stateDir 'service.boot.log'
    $p = Start-Process -FilePath $node -ArgumentList @($serviceFile, '--config', $cfgPath) `
      -WorkingDirectory $cfgDir -RedirectStandardOutput $bootLog -RedirectStandardError $bootLog -PassThru
  }
  Start-Sleep -Seconds 2
  $h = Test-Service
  if ($h) {
    Write-Host "[$name] started pid=$($h.pid)  $base" -ForegroundColor Green
  } else {
    Write-Host "[$name] start failed; see $logFile" -ForegroundColor Red
    if (Test-Path -LiteralPath $logFile) { Get-Content -LiteralPath $logFile -Tail 20 }
  }
}

function Stop-Orchestra {
  $alive = Test-Service
  if (-not $alive) { Write-Host "[$name] not running" -ForegroundColor DarkGray; return }
  $target = $alive.pid
  Stop-Process -Id $target -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 600
  if (Test-Service) { Write-Host "[$name] stop failed pid=$target" -ForegroundColor Red }
  else { Write-Host "[$name] stopped pid=$target" -ForegroundColor Green }
}

function Show-Status {
  $h = Test-Service
  if (-not $h) { Write-Host "[$name] service: DOWN  ($base)" -ForegroundColor Red; return }
  Write-Host "[$name] service: UP  pid=$($h.pid)  uptime=$($h.uptime)s  state=$($h.updatedAt)" -ForegroundColor Green
  if (-not (Test-Path -LiteralPath $stateFile)) { return }
  $s = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
  Write-Host ''
  Write-Host 'agents:' -ForegroundColor Cyan
  $s.agents.PSObject.Properties | ForEach-Object {
    $a = $_.Value
    $flag = if ($a.alive) { 'ALIVE' } else { 'DOWN ' }
    $p = if ($a.pid) { $a.pid } else { '-' }
    Write-Host ("  {0,-10} {1}  pid={2,-7} task={3}" -f $a.role, $flag, $p, $a.activeTask)
  }
  Write-Host ''
  Write-Host 'tasks:' -ForegroundColor Cyan
  if (@($s.tasks.PSObject.Properties).Count -eq 0) { Write-Host '  (none)' -ForegroundColor DarkGray }
  $s.tasks.PSObject.Properties | ForEach-Object {
    $t = $_.Value
    $ph = if ($t.phase) { $t.phase } else { '-' }
    Write-Host ("  {0,-16} {1,-10} {2,-6} {3}" -f $t.id, $t.status, $ph, $t.title)
  }
  Write-Host ''
  $color = if ($s.counters.openQuestions -gt 0) { 'Yellow' } else { 'DarkGray' }
  Write-Host ("pending={0}  openQuestions={1}" -f $s.counters.pending, $s.counters.openQuestions) -ForegroundColor $color
}

function Show-Pending {
  try { $r = Invoke-RestMethod -Uri "$base/pending" -TimeoutSec 5 }
  catch { Write-Host "[$name] service DOWN" -ForegroundColor Red; return }
  if (-not $r.pending -and -not $r.questions) { Write-Host 'no pending messages' -ForegroundColor DarkGray; return }
  if ($r.questions) {
    Write-Host 'OPEN QUESTIONS:' -ForegroundColor Yellow
    $r.questions | ForEach-Object {
      Write-Host ("  [{0}] {1} -> {2}  {3}" -f $_.taskId, $_.from, $_.msgId, $_.prompt)
      foreach ($o in $_.options) { Write-Host ("      - {0}: {1}" -f $o.key, $o.label) }
    }
  }
  if ($r.pending) {
    Write-Host 'PENDING:' -ForegroundColor Cyan
    $r.pending | ForEach-Object { Write-Host ("  {0}  {1}->{2}  {3}  {4}" -f $_.id, $_.from, $_.to, $_.action_type, $_.subject) }
  }
}

switch ($Command) {
  'start' { Start-Orchestra }
  'stop' { Stop-Orchestra }
  'restart' { Stop-Orchestra; Start-Sleep -Seconds 1; Start-Orchestra }
  'status' { Show-Status }
  'pending' { Show-Pending }
  'agents' { Invoke-RestMethod -Uri "$base/agents" -TimeoutSec 5 | ConvertTo-Json -Depth 8 }
  'task' {
    if (-not $Id) { throw 'need -Id' }
    Invoke-RestMethod -Uri "$base/task/$Id" -TimeoutSec 5 | ConvertTo-Json -Depth 10
  }
  'state' { Invoke-RestMethod -Uri "$base/state" -TimeoutSec 5 | ConvertTo-Json -Depth 10 }
  'log' { if (Test-Path -LiteralPath $logFile) { Get-Content -LiteralPath $logFile -Tail 40 } else { 'no log yet' } }
}
