#Requires -Version 7.0
<#
  The cheap check. Per lane, reads the world (new matching postings, application statuses, the newest inbox classification, the config files), makes the
  tick decision and writes ONE line to logs/ticks.log. Nothing starts: no lane lock is kept, no session, no run.log line, no application, no email.
  A change a real trigger would act on shows as decision=launch until the next real run stores its fingerprint; an unchanged world shows skipped-nochange.

  -TickOnly is the only mode; the switch is accepted so a scheduled command line reads the same as the launcher's. The task is registered DISABLED.

  Run it by hand with:
    pwsh -NoProfile -File engine/tick.ps1 -TickOnly
    pwsh -NoProfile -File engine/tick.ps1 -TickOnly -Lanes discover,score

  The ledger is read through -FetchLedger (param([string[]]$LedgerArgs), returns JSON text or objects); the default calls engine/tools/ledger.py.
  A read that fails leaves the fingerprint unknown, and an unknown fingerprint decides launch (cannot prove nothing changed).
#>
[CmdletBinding()]
param(
  [switch]$TickOnly,
  [string[]]$Lanes = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep'),
  [int]$PaceMs = 200,                      # between lanes; never a burst
  [string]$HomeDir = '',
  [int]$RamFloorMb = 800,
  [scriptblock]$FetchLedger = $null
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/tick.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/census.lib.ps1')   # Invoke-CensusLedger, the default ledger fetcher
if (-not $FetchLedger) { $FetchLedger = { param([string[]]$LedgerArgs) Invoke-CensusLedger $LedgerArgs } }
if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }

# pwsh -File passes "discover,score" as ONE string: split here and validate each lane instead of a ValidateSet on the array.
$valid = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')
$Lanes = @($Lanes | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
foreach ($lane in $Lanes) { if ($lane -notin $valid) { throw "unknown lane '$lane' (allowed: $($valid -join ', '))" } }

$stateDir = Get-LaneStateDir $HomeDir
$logDir = Join-Path $HomeDir 'logs'
$null = New-Item -ItemType Directory -Force -Path $logDir

# The world, as an ordered hashtable of parts. $null when the ledger could not be read (the fingerprint is then unknown).
function Get-WorldParts {
  try {
    $postings = @(Invoke-CensusFetch $FetchLedger @('list-jobs', '--status', 'discovered,scored') | ForEach-Object { "$($_.id)" })
    $stats = (Invoke-CensusFetch $FetchLedger @('stats') | Select-Object -First 1)
    $statuses = @(foreach ($table in 'jobs', 'applications') { if ($stats.PSObject.Properties[$table]) { foreach ($p in $stats.$table.PSObject.Properties) { "${table}:$($p.Name):$($p.Value)" } } })
    $inbox = @(Invoke-CensusFetch $FetchLedger @('events', '--lane', 'followup') | Where-Object { "$($_.action)" -match '^(classify|inbox)' } | Select-Object -Last 1 | ForEach-Object { "$($_.id):$($_.action):$($_.result)" })
    $config = @(foreach ($f in 'preferences.yaml', 'answers.yaml', 'resume.md') { $p = Join-Path (Join-Path $HomeDir 'profile') $f; if (Test-Path -LiteralPath $p) { "${f}:$((Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks)" } })
    [ordered]@{ postings = $postings; statuses = $statuses; inbox = $inbox; config = $config }
  } catch { $null }
}

$bad = 0
for ($i = 0; $i -lt $Lanes.Count; $i++) {
  $lane = $Lanes[$i]
  try {
    $parts = Get-WorldParts
    $known = ($null -ne $parts) -and (Test-FingerprintKnown $parts)
    $fp = if ($known) { Get-WorkFingerprint $parts } else { '' }
    $last = Read-TickState $stateDir $lane
    $kill = ''
    foreach ($k in 'engine-off', "$lane-pause") { if (Test-Path -LiteralPath (Join-Path $stateDir "$k.txt")) { $kill = $k; break } }
    $running = Test-LaneLockHeld (Get-LaneLockPath $lane $stateDir)
    $d = Get-LaneTickDecision -Fingerprint $fp -LastFingerprint $last.Fingerprint -LastOutcome $last.Outcome -WorkableCount -1 -Running $running `
      -FreeMb (Get-FreeMb) -RamFloorMb $RamFloorMb -MinutesSinceLastRun $last.MinutesSinceLastRun -BackoffLevel $last.BackoffLevel -FingerprintKnown $known -KillSwitch $kill
    $line = Format-LaneTickLine -Lane $lane -Result $d -Fingerprint $fp -FingerprintKnown $known -WorkableCount -1
    try { [IO.File]::AppendAllText((Join-Path $logDir 'ticks.log'), "$line`n", [Text.UTF8Encoding]::new($false)) } catch { }   # a tick must never fail a lane
    $line
  } catch { Write-Warning "lane $lane tick failed: $($_.Exception.Message)"; $bad++ }
  if ($i -lt $Lanes.Count - 1 -and $PaceMs -gt 0) { Start-Sleep -Milliseconds $PaceMs }
}
if ($bad -gt 0) { exit 1 }
exit 0
