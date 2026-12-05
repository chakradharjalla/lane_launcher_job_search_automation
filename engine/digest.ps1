#Requires -Version 7.0
<#
.SYNOPSIS
  The daily digest: applications submitted / confirmed, needs-human with reasons, failures, replies, free-pool health. Short text, written to
  state/digest-YYYY-MM-DD.md and printed. Hands ONE summary line to the notifier command in state/notifier.txt only with -Send.
.DESCRIPTION
  Counts come from the ledger (events and stats, read through an injectable scriptblock) and logs/run.log. The text holds counts and short reason words only:
  every line passes through a scrub that removes anything URL-like or email-like, so personal data and confirmation links never reach the file or the phone.
  state/notifier.txt: first non-empty line is a program and its arguments (no shell); the summary line is appended as the last argument.
#>
[CmdletBinding()]
param([string]$HomeDir = '', [scriptblock]$Ledger = $null, [datetime]$Date = [datetime]::UtcNow, [switch]$Send, [scriptblock]$Notify = $null)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/queue.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/runlog.lib.ps1')

# Anything URL-like or email-like becomes [removed]; control characters go; a reason is cut to $Max characters.
function Protect-DigestText([string]$Text, [int]$Max = 60) {
  $t = $Text -replace '(?i)\b(https?|ftp)://\S*', '[removed]' -replace '(?i)\bwww\.\S*', '[removed]' -replace '[^\s@<>]+@[^\s@<>]+', '[removed]' -replace '[\x00-\x1f]', ' '
  $t = $t.Trim()
  if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
  $t
}

function Get-DigestLedger([string]$HomeDir) {
  $engineDir = $PSScriptRoot
  { param([string[]]$a)
    $py = Get-Command python -ErrorAction SilentlyContinue; if (-not $py) { $py = Get-Command python3 -ErrorAction SilentlyContinue }
    $ledger = Join-Path $engineDir 'tools/ledger.py'
    if (-not $py -or -not (Test-Path -LiteralPath $ledger) -or -not (Test-Path -LiteralPath (Join-Path $HomeDir 'ledger.db'))) { throw 'unavailable' }
    $o = & $py.Source $ledger --home $HomeDir @a
    if ($LASTEXITCODE -ne 0) { throw 'unavailable' }
    $o -join "`n"
  }.GetNewClosure()
}

# Returns @{ Lines; Summary }. Lines are already scrubbed.
function New-Digest([string]$HomeDir = '', [scriptblock]$Ledger = $null, [datetime]$Date = [datetime]::UtcNow) {
  if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
  if (-not $Ledger) { $Ledger = Get-DigestLedger $HomeDir }
  $day = $Date.ToUniversalTime().ToString('yyyy-MM-dd')
  $start = [datetime]::SpecifyKind([datetime]::ParseExact($day, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture), 'Utc')
  $out = [Collections.Generic.List[string]]::new()
  $out.Add("# JobPilot digest $day")
  $n = @{ submitted = 0; confirmed = 0; replied = 0; failed = 0 }; $reasons = @{}; $backends = @{}; $backendFail = @{}
  $humanNow = 'unavailable'
  try {
    foreach ($e in @(Invoke-QueueLedger $Ledger @('events', '--since', $start.ToString('o')))) {
      $t = ConvertTo-QueueUtc $e.time
      if (-not $t -or $t -lt $start -or $t -ge $start.AddDays(1)) { continue }
      $res = "$($e.result)"
      if ("$($e.action)" -like 'set-status:*' -and $res -match '^(?<s>[a-z-]+)(: (?<why>.*))?$') {
        $s = $Matches['s']
        if ($n.ContainsKey($s)) { $n[$s]++ }
        if ($s -eq 'needs-human') { $w = Protect-DigestText ($(if ($Matches['why']) { $Matches['why'] } else { 'no reason recorded' })); $reasons[$w] = 1 + $(if ($reasons.ContainsKey($w)) { $reasons[$w] } else { 0 }) }
      }
      $b = "$($e.backend)"
      if ($b) { $backends[$b] = 1 + $(if ($backends.ContainsKey($b)) { $backends[$b] } else { 0 }); if ($res -match '(?i)^(fail|error|429)') { $backendFail[$b] = 1 + $(if ($backendFail.ContainsKey($b)) { $backendFail[$b] } else { 0 }) } }
    }
    $st = Invoke-QueueLedger $Ledger @('stats')
    $nh = $st.jobs.PSObject.Properties['needs-human']; $humanNow = if ($nh) { [string]$nh.Value } else { '0' }
    $ok = $true
  } catch { $ok = $false }
  if (-not $ok) { $out.Add('ledger: unavailable (python or the ledger could not be read)') }
  else {
    $out.Add("submitted: $($n.submitted)   confirmed: $($n.confirmed)   replies: $($n.replied)   failed: $($n.failed)")
    $out.Add("needs-human now: $humanNow")
    foreach ($k in ($reasons.Keys | Sort-Object)) { $out.Add("  - $k x$($reasons[$k])") }
    $out.Add('free-pool health (ledger events today): ' + $(if ($backends.Count) { (($backends.Keys | Sort-Object | ForEach-Object { "$_=$($backends[$_]) ($(if ($backendFail.ContainsKey($_)) { $backendFail[$_] } else { 0 }) failed)" }) -join ', ') } else { 'no backend events' }))
  }
  $runLog = Join-Path $HomeDir 'logs/run.log'
  $c = @{}
  if (Test-Path -LiteralPath $runLog) {
    foreach ($l in Get-Content -LiteralPath $runLog) { $r = ConvertFrom-RunLine $l; if ($r -and $r.When.StartsWith($day) -and ($r.PSObject.Properties['status'])) { $c[$r.status] = 1 + $(if ($c.ContainsKey($r.status)) { $c[$r.status] } else { 0 }) } }
  }
  $out.Add('runs today: ' + $(if ($c.Count) { (($c.Keys | Sort-Object | ForEach-Object { "$_=$($c[$_])" }) -join ' ') } else { 'none logged' }))
  $lines = @($out | ForEach-Object { Protect-DigestText $_ 400 })   # the whole text is scrubbed again, not only the reasons
  $sum = if ($ok) { "digest ${day}: submitted $($n.submitted), confirmed $($n.confirmed), needs-human $humanNow, failed $($n.failed), replies $($n.replied)" } else { "digest ${day}: ledger unavailable" }
  @{ Lines = $lines; Summary = $sum; Day = $day }
}

function Send-DigestSummary([string]$HomeDir, [string]$Summary, [scriptblock]$Notify = $null) {
  $f = Join-Path (Get-LaneStateDir $HomeDir) 'notifier.txt'
  if (-not (Test-Path -LiteralPath $f)) { return 'no notifier configured (state/notifier.txt)' }
  $cmd = @(Get-Content -LiteralPath $f | Where-Object { $_.Trim() -and $_.Trim() -notlike '#*' }) | Select-Object -First 1
  if (-not $cmd) { return 'no notifier configured (state/notifier.txt is empty)' }
  if ($Notify) { & $Notify $cmd $Summary; return 'sent' }
  $tok = @([regex]::Matches($cmd, '"[^"]*"|\S+') | ForEach-Object { $_.Value.Trim('"') })
  try { & $tok[0] @($tok | Select-Object -Skip 1) $Summary *> $null; 'sent' } catch { "notifier failed: $($_.Exception.Message)" }
}

if ($MyInvocation.InvocationName -eq '.') { return }

if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
$d = New-Digest -HomeDir $HomeDir -Ledger $Ledger -Date $Date
$state = Get-LaneStateDir $HomeDir
$null = New-Item -ItemType Directory -Force -Path $state
$path = Join-Path $state "digest-$($d.Day).md"
[IO.File]::WriteAllText($path, (($d.Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
$d.Lines
"written: $path"
if ($Send) { "notifier: $(Send-DigestSummary $HomeDir $d.Summary $Notify)" } else { "summary (not sent, use -Send): $($d.Summary)" }
