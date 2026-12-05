#Requires -Version 7.0
<#
.SYNOPSIS
  Standing loops for recurring work: outcome watcher + daily readiness sweep. No model, no browser of its own.
.DESCRIPTION
  Outcome watcher: records each saved confirmation (<home>/confirmations/*.json) once, deduped by id: submitted -> confirmed.
  Readiness sweep (once a day): re-verifies filled/validated items older than a day through -PostingChecker, a script YOU supply that
  prints one JSON object {"open":true,"form_hash":"..."} for -JobId and -Url. Without it the sweep is skipped and the log says so.
  Moves an item only to confirmed, closed or needs-human. Never submits, fills or sends anything. Honors state/engine-off.txt.
  429 is a hard stop: report partial and exit 1. State lives in <home>/state/standing-loops-state.json; one line per run in <home>/logs/run.log.
  Register it as a scheduled task DISABLED; enable it after you have watched one run.
#>
[CmdletBinding()]
param(
  [string]$JobHome = $(if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }),
  [string]$GatesPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'queue/gates.json'),
  [string]$LedgerScript = (Join-Path $PSScriptRoot 'tools/ledger.py'),
  [string]$PostingChecker = '',
  [switch]$ReadinessOnly,
  [switch]$OutcomeOnly
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($l in 'gates', 'queue', 'standing-loops', 'mcp-config', 'runlog') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }

$stateDir = Join-Path $JobHome 'state'
$logDir = Join-Path $JobHome 'logs'
$now = [datetime]::UtcNow
New-Item -ItemType Directory -Force -Path $stateDir, $logDir | Out-Null
$runLog = Join-Path $logDir 'run.log'
# F20: one line shape for every writer (runlog.lib.ps1: time with offset, lane, status, brief, sha, exit, dur, extras, cause) so the readers of run.log parse this lane like any other.
$clock = [Diagnostics.Stopwatch]::StartNew()
function Write-LoopLine([string]$Status, [string]$Extra = '', [string]$Cause = '', [int]$Exit = 0) {
  Write-RunLine $runLog 'standing-loops' $Status '-' '-' $Exit $clock.Elapsed.TotalSeconds $Cause $Extra
}

if (Test-Path -LiteralPath (Join-Path $stateDir 'engine-off.txt')) { Write-LoopLine 'skipped-killswitch' '' 'engine-off'; exit 0 }

$py = Get-Command (Get-EnginePython) -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1   # the one interpreter rule: a Store python3 stub is never picked on Windows
if (-not $py) { Write-LoopLine 'failed' ' errors=1' 'python-not-found' 1; exit 1 }
$ledger = { param([string[]]$LedgerArgs) $ErrorActionPreference = 'Continue'; $o = & $py.Source $LedgerScript --home $JobHome @LedgerArgs 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw "ledger failed (exit $LASTEXITCODE): $($LedgerArgs -join ' ') :: $o" }; $o }.GetNewClosure()

$state = Read-StandingLoopState $stateDir
$seen = @($state.SeenConfirmationIds)
$last = $state.LastReadinessUtc
$errors = [Collections.Generic.List[string]]::new()
$recorded = @(); $changed = @(); $rateLimited = $false; $readinessNote = ''

try {
  if (-not $ReadinessOnly) {
    $o = Invoke-OutcomeWatcher -Ledger $ledger -Confirmations { Read-ConfirmationFiles (Join-Path $JobHome 'confirmations') } -StateRoot $stateDir -NowUtc $now
    $recorded = @($o.Recorded); $seen = @($o.SeenConfirmationIds)
    foreach ($e in @($o.Errors)) { $errors.Add([string]$e) }
  }
} catch {
  if (Test-Standing429 $_.Exception.Message) { $rateLimited = $true; $errors.Add("outcome-watcher 429 hard-stop: $($_.Exception.Message)") } else { $errors.Add("outcome-watcher: $($_.Exception.Message)") }
}

try {
  if (-not $rateLimited -and -not $OutcomeOnly) {
    $due = (-not $last) -or (($now - $last).TotalHours -ge 24)
    if (-not $due) { $readinessNote = ' readiness=not-due' }
    elseif (-not $PostingChecker -or -not (Test-Path -LiteralPath $PostingChecker)) { $readinessNote = ' readiness=skipped-no-posting-checker' }
    else {
      $gates = try { Read-LaneGates $GatesPath } catch { $null }
      $check = {
        param($job)
        $r = & $PostingChecker -JobId $job.id -Url $job.url | Out-String | ConvertFrom-Json
        @{ Open = $r.open; FormHash = $(if ($r.PSObject.Properties['form_hash']) { [string]$r.form_hash } else { '' }) }
      }.GetNewClosure()
      $r = Invoke-ReadinessSweep -Ledger $ledger -CheckPosting $check -NowUtc $now -Gates $gates
      $changed = @($r.Changed); $last = $r.LastReadinessUtc
      foreach ($e in @($r.Errors)) { $errors.Add([string]$e) }
    }
  }
} catch {
  if (Test-Standing429 $_.Exception.Message) { $rateLimited = $true; $errors.Add("readiness-sweep 429 hard-stop: $($_.Exception.Message)") } else { $errors.Add("readiness-sweep: $($_.Exception.Message)") }
}

try { Write-StandingLoopState -Root $stateDir -SeenConfirmationIds $seen -LastReadinessUtc $last | Out-Null } catch { $errors.Add("state-write: $($_.Exception.Message)") }

$status = if ($rateLimited -or $errors.Count) { 'failed' } else { 'ran' }
$why = if ($rateLimited) { 'rate-limited' } elseif ($errors.Count) { 'standing-loop-errors' } else { '' }
Write-LoopLine $status " outcomes_recorded=$($recorded.Count) readiness_changed=$($changed.Count) errors=$($errors.Count) rate_limited=$([int]$rateLimited)$readinessNote" $why $(if ($status -eq 'failed') { 1 } else { 0 })
foreach ($x in $recorded) { "OUTCOME job=$($x.JobId) confirmation=$($x.ConfirmationId)" }
foreach ($x in $changed) { "READINESS job=$($x.JobId) $($x.From) -> $($x.To) ($($x.Why))" }
foreach ($x in $errors) { "ERROR $x" }
if ($status -eq 'failed') { exit 1 }
exit 0
