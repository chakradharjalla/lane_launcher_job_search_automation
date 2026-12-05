#Requires -Version 7.0
<#
.SYNOPSIS
  The scheduled job `watchdog`: notices when a scheduled lane or job has stopped writing to logs/run.log, and alerts.
.DESCRIPTION
  Code only: no model, no browser, no network. Once an hour it (1) writes its own heartbeat file
  state/watchdog-last-run.txt (its mtime is what an external monitor watches; see below), (2) reads logs/run.log and
  finds the newest line per scheduled lane/job, and (3) compares it with a generous window for that lane's cadence
  (hours, see $script:Windows). A lane whose newest line is older than its window, or that has never appeared, is
  MISSED, which is exactly the silent failure this exists for: a task that was never registered, a machine that was
  asleep or signed out, a scheduler that died.

  The alert is local and durable: one entry per miss episode in state/watchdog-alerts.md (a person or the daily
  digest reads it), plus the run.log line for this job (lane=watchdog, cause=missed-runs, missed=<count>).
  state/watchdog-status.json remembers last-seen and alerted-at per name, so a lane that stays missed alerts once,
  and alerts again only after it has been seen running in between. A lane name in the alert is the only identifier
  written: never a company, title, link or address.

  Windows are generous on purpose (a business-hours lane missed overnight is not an alert): the windows are roughly
  2x the longest gap between scheduled starts. Every scheduled lane and job is checked, enabled or not, so on a
  fresh home the watchdog correctly reports that nothing has run yet. Register and enable only what you use.

  The watchdog cannot alert when the whole machine is off, asleep or signed out (its own task will not run either).
  That last gap needs an external dead-man's switch: point a free heartbeat monitor (or Uptime Kuma on other
  infrastructure) at the mtime of state/watchdog-last-run.txt, and a missing beat alerts your phone. Optionally the
  watchdog can ping for you: put ONE http(s) URL in state/heartbeat-url.txt (your monitor's ping endpoint, in the
  private home like submitter.txt) and every pass GETs it (10 s timeout; the result is recorded as ping=ok|fail in
  the heartbeat line and never fails the pass). No file, no ping: ping=off. See docs/WIRING-GUIDE.md section 10.
  Tasks run interactive-logon only, so the machine must be awake and signed in; the watchdog is how you find out it was not.

  Stops quietly (skipped-killswitch, exit 0) while state/engine-off.txt exists. Exit 0 whenever the pass ran.
  One line goes to stdout and to logs/run.log (lane=watchdog). No interpreter pass is needed: the shared home
  rule (lib/lock.lib.ps1) is used like every other job.
#>
[CmdletBinding()]
param([string]$HomeDir = '', [datetime]$Now = [datetime]::MinValue)
Set-StrictMode -Version Latest
foreach ($l in 'runlog', 'lock', 'mcp-config') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }   # Write-RunLine, Get-JobPilotHome

if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
if ($Now -eq [datetime]::MinValue) { $Now = [datetime]::UtcNow }
$runLog = Join-Path (Join-Path $HomeDir 'logs') 'run.log'
$stateDir = Join-Path $HomeDir 'state'
$started = [datetime]::UtcNow
function Stop-Run([string]$Status, [string]$Cause = '', [string]$Extra = '', [int]$Code = 0) {
  $line = Write-RunLine $runLog 'watchdog' $Status '-' '-' $Code (([datetime]::UtcNow - $started).TotalSeconds) $Cause $Extra
  if ($Code) { [Console]::Error.WriteLine($line) } else { $line }
  exit $Code
}

if (Test-Path -LiteralPath (Join-Path $stateDir 'engine-off.txt')) { Stop-Run 'skipped-killswitch' 'engine-off' }

# Cadence windows in hours: about twice the longest scheduled gap for that lane/job (see engine/register).
$script:Windows = [ordered]@{
  'discover' = 40; 'score' = 40
  'tailor' = 20; 'apply-run' = 20; 'verify' = 20; 'submit-ready' = 20
  'followup' = 28; 'interview-prep' = 28
  'blockers' = 4; 'standing-loops' = 4; 'watchdog' = 4
  'gates-check' = 40; 'ghost-sweep' = 40; 'mail-scan' = 40; 'browser-up' = 40
  'disk-sentinel' = 10; 'ats-discover' = 8; 'weekly-analytics' = 192
}
$names = @($script:Windows.Keys | Where-Object { $_ -ne 'watchdog' })

# Newest run.log line per lane/job. Any status counts: a failed or skipped line still proves the scheduler ran.
$last = @{}
if (Test-Path -LiteralPath $runLog) {
  foreach ($raw in @(Get-Content -LiteralPath $runLog)) {
    $r = ConvertFrom-RunLine $raw
    if ($null -eq $r -or -not $r.PSObject.Properties['lane'] -or -not $r.PSObject.Properties['When']) { continue }
    try { $when = [datetimeoffset]::Parse([string]$r.When) } catch { continue }
    $n = [string]$r.lane
    if (-not $last.ContainsKey($n) -or $when -gt $last[$n]) { $last[$n] = $when }
  }
}

# Previous episode state, so a still-missed lane alerts once per episode.
$statusFile = Join-Path $stateDir 'watchdog-status.json'
$prev = @{}
if (Test-Path -LiteralPath $statusFile) { try { $prev = Get-Content -Raw -LiteralPath $statusFile | ConvertFrom-Json -AsHashtable } catch { $prev = @{} } }
if ($null -eq $prev) { $prev = @{} }

$nowOff = [datetimeoffset]$Now
$missed = @()
$next = @{}
foreach ($n in $names) {
  $seen = if ($last.ContainsKey($n)) { $last[$n] } else { $null }
  $p = $prev[$n]
  $p2 = @{}
  if ($p -is [System.Collections.IDictionary]) { $p2 = $p } elseif ($p) { foreach ($pr in $p.PSObject.Properties) { $p2[$pr.Name] = $pr.Value } }
  $alertedAt = if ($p2.ContainsKey('alerted_at')) { [string]$p2['alerted_at'] } else { '' }
  $isMissed = ($null -eq $seen) -or (($nowOff - $seen).TotalHours -gt [double]$script:Windows[$n])
  $row = [ordered]@{ last_seen = if ($seen) { $seen.ToString('o') } else { '' }; alerted_at = $alertedAt }
  if ($isMissed) {
    $missed += $n
    if (-not $alertedAt -or ($seen -and ([datetimeoffset]::Parse($alertedAt) -lt $seen))) {
      $row.alerted_at = $nowOff.ToString('o')
      $null = New-Item -ItemType Directory -Force -Path $stateDir
      $note = '{0} missed={1} last_seen={2} window_hours={3} - check the scheduled task ({1}), that the machine is awake and signed in, and logs/run.log.' -f $nowOff.ToString('yyyy-MM-ddTHH:mm:sszzz'), $n, $(if ($seen) { $seen.ToString('yyyy-MM-ddTHH:mm:sszzz') } else { 'never' }), $script:Windows[$n]
      Add-Content -LiteralPath (Join-Path $stateDir 'watchdog-alerts.md') -Value "- $note`n" -Encoding utf8
    }
  } else {
    $row.alerted_at = ''   # seen running again: the episode is over, so a future miss alerts afresh
  }
  $next[$n] = $row
}
$null = New-Item -ItemType Directory -Force -Path $stateDir
[IO.File]::WriteAllText($statusFile, ($next | ConvertTo-Json -Depth 3) + "`n")
# Optional external heartbeat ping: only when the owner wrote state/heartbeat-url.txt (one URL, in the private home,
# same trust as submitter.txt). Off by default; a failed ping never fails the pass, it is recorded in the heartbeat line.
$ping = 'off'
$urlFile = Join-Path $stateDir 'heartbeat-url.txt'
if (Test-Path -LiteralPath $urlFile) {
  $u = (Get-Content -Raw -LiteralPath $urlFile).Trim()
  if ($u -match '^https?://\S+$') {
    try { $null = Invoke-WebRequest -Uri $u -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop; $ping = 'ok' } catch { $ping = 'fail' }
  } else { $ping = 'bad-url' }
}
[IO.File]::WriteAllText((Join-Path $stateDir 'watchdog-last-run.txt'), ('{0} checked={1} missed={2} ping={3}' -f $nowOff.ToString('yyyy-MM-ddTHH:mm:sszzz'), $names.Count, $missed.Count, $ping) + "`n")   # heartbeat: point an external monitor at this file's mtime, or set heartbeat-url.txt and let it ping for you

if ($missed.Count) { Stop-Run 'ran' 'missed-runs' " missed=$($missed.Count) checked=$($names.Count) names=$($missed -join ',')" }
Stop-Run 'ran-idle' '' " missed=0 checked=$($names.Count)"
