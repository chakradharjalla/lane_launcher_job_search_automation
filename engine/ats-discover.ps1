#Requires -Version 7.0
<#
.SYNOPSIS
  The scheduled job `ats-discover`: runs engine/tools/ats_discover.py once. Code only: no model, no browser, no login.
.DESCRIPTION
  The Python script reads the public Greenhouse, Lever and Ashby job-board APIs named in <home>/discover.json, adds new postings to the ledger as
  `discovered`, closes postings that vanished from a board fetched OK, and prints JSON lines. This wrapper only decides whether to start it and writes
  ONE line to logs/run.log. Guards, in order, each a skip line with its cause and no Python started (exit 0):
    state/engine-off.txt           skipped-killswitch  cause=engine-off
    state/discover-pause.txt       skipped-killswitch  cause=discover-pause
    <home>/discover.json missing   skipped-nobrief     cause=no-discover-config
    free RAM under the lane floor  skipped-lowram      (no waiting: the next trigger tries again)
    free disk under the floor      skipped-lowdisk
    another run holds the lock     skipped-lockheld
  Exit code of the script to run.log status: 0 = ran (added something) or ran-idle (added nothing), or dryrun with -DryRun; 3 = failed, cause is the
  stop reason the script printed (rate-limit, blocked, gates-invalid; a word it did not print becomes rate-limit); 2 = failed cause=bad-config;
  a timeout = failed cause=timeout; anything else = failed cause=exit-<n>. A failed run exits 1. Nothing is ever retried: the next trigger starts again.
  Python is started with an argument list (python -I <script> --config <home>/discover.json --home <home> [--dry-run]); no shell, no string joined into a
  command. The script path is fixed. -DryRun passes --dry-run: the boards are still fetched, nothing is written to the ledger.
  -Python is the interpreter (default: python/python3 from PATH). A path ending .ps1 is run with pwsh (tests use a stub that way).
  The Windows Task Scheduler entry for this job is registered DISABLED by the owner (engine/register); suggested: every 4 hours between 06:00 and 22:00
  at a minute that is not on the quarter hour, 15 minute limit.
.EXAMPLE
  pwsh -NoProfile -File engine/ats-discover.ps1 -DryRun
#>
[CmdletBinding()]
param(
  [string]$HomeDir = $(if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }),
  [string]$Python = '',
  [switch]$DryRun,
  [int]$TimeoutSeconds = 840,       # inside the 15 minute task limit, so the run.log line is written before the scheduler kills the task
  [double]$FreeMb = -1,             # test seams: a value of 0 or more replaces the measured free RAM / free disk
  [double]$FreeDiskGb = -1
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($l in 'runlog', 'lock', 'disk') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }

$stateDir = Join-Path $HomeDir 'state'
$runLog = Join-Path (Join-Path $HomeDir 'logs') 'run.log'
$tool = Join-Path $PSScriptRoot 'tools/ats_discover.py'   # fixed: no parameter can point the job at another script
$config = Join-Path $HomeDir 'discover.json'
$lane = 'ats-discover'
$started = [datetime]::UtcNow
$lock = $null
function Stop-Run([string]$Status, [string]$Cause = '', [string]$Extra = '', [int]$Code = 0) {
  $null = Write-RunLine $runLog $lane $Status '-' '-' $Code (([datetime]::UtcNow - $started).TotalSeconds) $Cause $Extra
  if ($script:lock) { Close-LaneLock $script:lock (Get-LaneLockPath $lane $stateDir) }
  exit $Code
}

foreach ($k in @(@('engine-off', 'engine-off'), @('discover-pause', 'discover-pause'))) {
  if (Test-Path -LiteralPath (Join-Path $stateDir "$($k[0]).txt")) { Stop-Run 'skipped-killswitch' $k[1] }
}
if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { Stop-Run 'skipped-nobrief' 'no-discover-config' }

$ram = $FreeMb; if ($ram -lt 0) { try { $ram = Get-FreeMb } catch { $ram = -1 } }   # an unreadable gauge is not a refusal
if ($ram -ge 0 -and $ram -lt $script:LaneRamFloorMb) { Stop-Run 'skipped-lowram' '' " free_mb=$([int]$ram)" }
$disk = $FreeDiskGb; if ($disk -lt 0) { try { $disk = Get-FreeDiskGb $HomeDir } catch { $disk = -1 } }
if ($disk -ge 0 -and (Get-DiskVerdict $disk) -eq 'refuse') { Stop-Run 'skipped-lowdisk' '' " free_gb=$disk" }

$lock = Open-LaneLock (Get-LaneLockPath $lane $stateDir)
if ($null -eq $lock) { Stop-Run 'skipped-lockheld' 'lock-held' }

if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { Stop-Run 'failed' 'script-missing' '' 1 }
if (-not $Python) {
  $names = if ($IsWindows) { 'python', 'python3' } else { 'python3', 'python' }
  $found = Get-Command $names -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $found) { Stop-Run 'failed' 'python-not-found' '' 1 }
  $Python = $found.Source
}

# One process: the argument list is handed to the OS as separate strings. Returns the exit code and the stdout text.
$psi = [Diagnostics.ProcessStartInfo]::new()
if ($Python -like '*.ps1') { $psi.FileName = (Get-Process -Id $PID).Path; foreach ($a in '-NoProfile', '-NonInteractive', '-File', $Python) { $psi.ArgumentList.Add($a) } }
else { $psi.FileName = $Python; $psi.ArgumentList.Add('-I') }
foreach ($a in $tool, '--config', $config, '--home', $HomeDir) { $psi.ArgumentList.Add($a) }
if ($DryRun) { $psi.ArgumentList.Add('--dry-run') }
$psi.Environment['JOBPILOT_HOME'] = $HomeDir
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$p = [Diagnostics.Process]::Start($psi)
$outTask = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { try { $p.Kill($true) } catch { }; Stop-Run 'failed' 'timeout' '' 1 }
$p.WaitForExit()
$code = $p.ExitCode
$out = [string]$outTask.Result

# Only two of the script's JSON lines matter here; nothing else from its output (titles, links) is copied anywhere.
$summary = $null; $stop = $null
foreach ($line in ($out -split "`r?`n")) {
  if (-not $line.StartsWith('{')) { continue }
  try { $o = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
  $ev = if ($o -is [pscustomobject] -and $o.PSObject.Properties['event']) { "$($o.event)" } else { '' }
  if ($ev -eq 'summary') { $summary = $o } elseif ($ev -eq 'hard-stop') { $stop = $o }
}
function Get-Count($o, [string]$Name) { if ($o -and $o.PSObject.Properties[$Name] -and "$($o.$Name)" -match '^\d{1,9}$') { [int]"$($o.$Name)" } else { 0 } }

if ($code -eq 0) {
  if (-not $summary) { Stop-Run 'failed' 'no-summary' '' 1 }
  $added = Get-Count $summary 'added'
  $extra = " added=$added closed=$(Get-Count $summary 'closed') boards_ok=$(Get-Count $summary 'boards_ok') boards_failed=$(Get-Count $summary 'boards_failed')"
  if ($summary.PSObject.Properties['frozen'] -and $summary.frozen -eq $true) { $extra += ' frozen=1' }
  Stop-Run $(if ($DryRun) { 'dryrun' } elseif ($added -gt 0) { 'ran' } else { 'ran-idle' }) '' $extra
}
$cause = switch ($code) {
  3 { if ($stop -and $stop.PSObject.Properties['cause'] -and "$($stop.cause)" -cmatch '^[a-z][a-z0-9-]{1,30}$') { "$($stop.cause)" } else { 'rate-limit' } }
  2 { 'bad-config' }
  default { "exit-$code" }
}
Stop-Run 'failed' $cause '' 1
