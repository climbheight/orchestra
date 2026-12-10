<#
.SYNOPSIS
    通用多角色文件系统 relay：发送 / 收件 / 全量审计 / 标记状态。
.DESCRIPTION
    权限矩阵由 <RelayDir>\policy.json 强制，与项目无关。
      send   发送消息：校验权限、原子写、落 inbox+outbox、追加 ledger
      inbox  列出某角色收件箱
      check  全量审计：信封合法性、权限合规、id 唯一、JSON 合法
      mark   标记 read/closed，同步 inbox 与 outbox
.EXAMPLE
    .\relay.ps1 send -From builder -To decision -ActionType progress -TaskId T-1 -Subject "T1 done" -PayloadJson '{"a":1}'
    .\relay.ps1 send -From builder -To decision -ActionType question -TaskId T-1 -Subject "确认方案" -PayloadFile .\payload-q.json
    .\relay.ps1 send -From decision -To review -ActionType dispatch -TaskId T-2 -Subject "复验" -PayloadFile .\payload.json -BriefFile .\brief.md
    .\relay.ps1 inbox -Role decision
    .\relay.ps1 check -RelayDir E:\code\myproj\scripts\relay
    .\relay.ps1 check -Config E:\code\myproj\orchestra.config.json
.NOTES
    长内容不要塞命令行：payload 用 -PayloadFile 指向 .json，正文用 -BriefFile 指向 .md。
    命令行只留 task_id / action_type / 一句话 subject，避开引号转义、换行折行与长度上限。
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('send', 'inbox', 'check', 'mark')]
  [string]$Command = 'check',

  [string]$From,
  [string]$To,
  [string]$ActionType = 'notice',
  [ValidateSet('local', 'desktop')]
  [string]$Channel = 'local',
  [string]$Subject = '',
  [string]$PayloadJson = '{}',
  [string]$PayloadFile = '',
  [string]$BriefFile = '',
  [string]$TaskId = '',
  [string]$DesktopTaskJson = '',

  [string]$Role,
  [switch]$All,
  [string]$Id,
  [string]$Status,

  [string]$RelayDir = '',
  [string]$Config = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# 用户是否显式传了 -PayloadJson（与 -PayloadFile 互斥判断用；函数内看不到脚本级 PSBoundParameters）
$payloadJsonExplicit = $PSBoundParameters.ContainsKey('PayloadJson')
$briefFileExplicit = $PSBoundParameters.ContainsKey('BriefFile')

function Resolve-RelayDir {
  if ($RelayDir) {
    if (-not (Test-Path -LiteralPath $RelayDir)) { throw "relay dir not found: $RelayDir" }
    return (Resolve-Path -LiteralPath $RelayDir).Path
  }
  if ($Config) {
    if (-not (Test-Path -LiteralPath $Config)) { throw "config not found: $Config" }
    $c = Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
    $base = Split-Path -Parent (Resolve-Path -LiteralPath $Config).Path
    $root = if ([System.IO.Path]::IsPathRooted($c.projectRoot)) { $c.projectRoot } else { Join-Path $base $c.projectRoot }
    $rd = if ([System.IO.Path]::IsPathRooted($c.relayDir)) { $c.relayDir } else { Join-Path $root $c.relayDir }
    if (-not (Test-Path -LiteralPath $rd)) { throw "relay dir not found: $rd" }
    return $rd
  }
  $local = Join-Path $PSScriptRoot 'relay'
  if (Test-Path -LiteralPath $local) { return $local }
  $cwdCfg = Join-Path (Get-Location) 'orchestra.config.json'
  if (Test-Path -LiteralPath $cwdCfg) { return (Resolve-RelayDir -Config $cwdCfg) }
  throw 'cannot resolve relay dir; pass -RelayDir or -Config'
}

$RelayDir = Resolve-RelayDir
$PolicyPath = Join-Path $RelayDir 'policy.json'
$LedgerPath = Join-Path $RelayDir 'ledger.jsonl'
if (-not (Test-Path -LiteralPath $PolicyPath)) { throw "policy.json not found in $RelayDir" }
$policy = Get-Content -LiteralPath $PolicyPath -Raw -Encoding UTF8 | ConvertFrom-Json

function Write-JsonAtomic {
  param([string]$Path, [object]$Object)
  $tmp = "$Path.tmp"
  $Object | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $tmp -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Test-Edge {
  param([string]$F, [string]$T)
  if ($F -eq $T) { return '禁止自发自收（from 与 to 相同）' }
  if ($F -notin $policy.roles -or $T -notin $policy.roles) { return "角色非法：$F -> $T" }
  $hit = @($policy.allowed | Where-Object { $_.from -eq $F -and $_.to -eq $T })
  if ($hit.Count -gt 0) { return $null }
  $den = @($policy.denied | Where-Object { $_.from -eq $F -and $_.to -eq $T })
  if ($den.Count -gt 0) { return $den[0].reason }
  return "方向 $F -> $T 不在允许白名单，拒绝发送"
}

function New-MessageId {
  $unix = [int64]((Get-Date).ToUniversalTime() - (Get-Date '1970-01-01')).TotalSeconds
  $r = -join ((1..6) | ForEach-Object { '{0:x}' -f (Get-Random -Max 16) })
  return "msg_${unix}_$r"
}

function Invoke-Send {
  $err = Test-Edge -F $From -T $To
  if ($err) { throw $err }

  $payload = $null
  if ($PayloadFile -and $payloadJsonExplicit) {
    throw 'PayloadJson 与 PayloadFile 只能二选一'
  }
  if ($PayloadFile) {
    if (-not (Test-Path -LiteralPath $PayloadFile)) { throw "PayloadFile not found: $PayloadFile" }
    $PayloadJson = Get-Content -LiteralPath $PayloadFile -Raw -Encoding UTF8
  }
  try { $payload = $PayloadJson | ConvertFrom-Json } catch { throw "PayloadJson 不是合法 JSON：$($_.Exception.Message)" }
  if ($BriefFile) {
    if (-not (Test-Path -LiteralPath $BriefFile)) { throw "BriefFile not found: $BriefFile" }
    if ($null -eq $payload) { $payload = [pscustomobject]@{} }
    $briefText = Get-Content -LiteralPath $BriefFile -Raw -Encoding UTF8
    $payload | Add-Member -NotePropertyName brief -NotePropertyValue $briefText -Force
  }
  if ($Channel -eq 'desktop' -and -not $DesktopTaskJson) { throw 'channel=desktop 时必须提供 -DesktopTaskJson' }

  if ($policy.actionTypes -and $ActionType -notin $policy.actionTypes) {
    throw "action_type 非法：$ActionType（允许：$($policy.actionTypes -join '/')）"
  }
  if ($ActionType -eq 'question') {
    $present = @($payload.PSObject.Properties.Name)
    foreach ($k in @($policy.questionRequiredFields)) {
      if ($present -notcontains $k) { throw "question 缺 payload.$k（必填：$($policy.questionRequiredFields -join '/')）" }
    }
    $opts = @($payload.options)
    if ($opts.Count -eq 0 -or $null -eq $opts[0]) { throw 'question 的 payload.options 必须是非空数组，形如 [{"key":"a","label":"Allow"}]' }
  }

  $msgId = New-MessageId
  $envelope = [ordered]@{
    id          = $msgId
    task_id     = if ($TaskId) { $TaskId } else { $msgId }
    from        = $From
    to          = $To
    action_type = $ActionType
    channel     = $Channel
    subject     = $Subject
    payload     = $payload
    created_at  = (Get-Date).ToString('s')
    status      = 'pending'
  }
  if ($Channel -eq 'desktop') {
    $envelope['desktop_task'] = $DesktopTaskJson | ConvertFrom-Json
  }

  $inFile = Join-Path $RelayDir "$To\inbox\$msgId.json"
  $outFile = Join-Path $RelayDir "$From\outbox\$msgId.json"
  Write-JsonAtomic -Path $inFile -Object $envelope
  Write-JsonAtomic -Path $outFile -Object $envelope
  Add-Content -LiteralPath $LedgerPath -Value (($envelope | ConvertTo-Json -Depth 20 -Compress)) -Encoding UTF8

  Write-Host "已发送 $From -> $To  [$ActionType]  $msgId" -ForegroundColor Green
  Write-Host "  收件: $inFile"
}

function Get-Inbox {
  if (-not $Role -or $Role -notin $policy.roles) { throw "必须指定合法 -Role：$($policy.roles -join '/')" }
  $dir = Join-Path $RelayDir "$Role\inbox"
  $rows = @(Get-ChildItem -LiteralPath $dir -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object {
    $m = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($All -or $m.status -eq 'pending') {
      [pscustomobject]@{ id = $m.id; from = $m.from; action = $m.action_type; status = $m.status; task = $m.task_id; subject = $m.subject; at = $m.created_at }
    }
  })
  if (-not $rows.Count) { Write-Host "[$Role inbox] 无消息" -ForegroundColor DarkGray; return }
  $rows | Sort-Object at | Format-Table -AutoSize
}

function Invoke-Check {
  $errors = @()
  $seen = @{}
  $files = @(Get-ChildItem -LiteralPath $RelayDir -Recurse -Filter *.json |
    Where-Object { $_.FullName -ne $PolicyPath })
  foreach ($f in $files) {
    $m = $null
    try { $m = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { $errors += "非法 JSON：$($f.FullName)"; continue }
    foreach ($k in 'id', 'task_id', 'from', 'to', 'action_type', 'channel', 'created_at', 'status') {
      if ($null -eq $m.$k) { $errors += "$($f.Name) 缺字段 $k" }
    }
    if ($m.id) {
      if (-not $seen.ContainsKey($m.id)) { $seen[$m.id] = New-Object System.Collections.ArrayList }
      [void]$seen[$m.id].Add($f.FullName)
      if ($f.Name -ne "$($m.id).json") { $errors += "$($f.Name) 文件名与 id 不一致" }
    }
    if ($m.from -and $m.to) {
      $edge = Test-Edge -F $m.from -T $m.to
      if ($edge) { $errors += "$($m.id) 越权：$edge" }
    }
    if ($m.status -and $m.status -notin $policy.messageStatus) { $errors += "$($m.id) 非法 status：$($m.status)" }
    if ($policy.actionTypes -and $m.action_type -and $m.action_type -notin $policy.actionTypes) {
      $errors += "$($m.id) 非法 action_type：$($m.action_type)"
    }
  }

  foreach ($mid in $seen.Keys) {
    $paths = @($seen[$mid])
    if ($paths.Count -gt 2) {
      $errors += "重复 id：$mid 出现 $($paths.Count) 份（最多 inbox+outbox 2 份）"
    } elseif ($paths.Count -eq 2) {
      $inboxHit = @($paths | Where-Object { $_ -match '[\\/]inbox[\\/]' })
      $outboxHit = @($paths | Where-Object { $_ -match '[\\/]outbox[\\/]' })
      if ($inboxHit.Count -ne 1 -or $outboxHit.Count -ne 1) {
        $errors += "$mid 两份副本位置异常（应分别在 inbox/outbox）"
      } elseif ((Get-Content -LiteralPath $inboxHit[0] -Raw) -ne (Get-Content -LiteralPath $outboxHit[0] -Raw)) {
        $errors += "$mid 的 inbox 与 outbox 内容不一致"
      }
    }
  }

  $summary = [ordered]@{
    checkedAt       = (Get-Date).ToString('s')
    relayDir        = $RelayDir
    files           = $files.Count
    uniqueMessages  = $seen.Count
    pendingByRole   = [ordered]@{}
    errors          = $errors
  }
  foreach ($r in $policy.roles) {
    $dir = Join-Path $RelayDir "$r\inbox"
    $summary.pendingByRole[$r] = @(Get-ChildItem -LiteralPath $dir -Filter *.json -ErrorAction SilentlyContinue |
      Where-Object { (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).status -eq 'pending' }).Count
  }

  $summary | ConvertTo-Json -Depth 10
  if ($errors.Count) {
    Write-Host "✗ relay check 未通过：$($errors.Count) 项违规" -ForegroundColor Red
    exit 1
  }
  Write-Host "✓ relay check 通过：$($seen.Count) 条消息，权限全部合规" -ForegroundColor Green
}

function Invoke-Mark {
  if (-not $Role -or $Role -notin $policy.roles) { throw '必须指定合法 -Role' }
  if (-not $Id) { throw '必须指定 -Id' }
  if ($Status -notin $policy.messageStatus) { throw "Status 必须为：$($policy.messageStatus -join '/')" }
  $in = Join-Path $RelayDir "$Role\inbox\$Id.json"
  if (-not (Test-Path -LiteralPath $in)) { throw "收件箱找不到：$in" }
  $m = Get-Content -LiteralPath $in -Raw -Encoding UTF8 | ConvertFrom-Json
  $m.status = $Status
  Write-JsonAtomic -Path $in -Object $m
  $out = Join-Path $RelayDir "$($m.from)\outbox\$Id.json"
  if (Test-Path -LiteralPath $out) { Write-JsonAtomic -Path $out -Object $m }
  Write-Host "已标记 $Id -> $Status" -ForegroundColor Green
}

switch ($Command) {
  'send' { Invoke-Send }
  'inbox' { Get-Inbox }
  'check' { Invoke-Check }
  'mark' { Invoke-Mark }
}
