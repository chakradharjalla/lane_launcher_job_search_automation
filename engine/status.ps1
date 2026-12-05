#Requires -Version 7.0
<#
.SYNOPSIS
  One screen: home, kill switches, backend, per-lane last run and runs today, queue counts, caps used, needs-human count. Read-only, offline.
.DESCRIPTION
  The ledger is read through an injectable scriptblock ( { param([string[]]$LedgerArgs) <JSON> } ); when python or the ledger is missing the queue lines say `unavailable`.
#>
[CmdletBinding()]
param([string]$HomeDir = '', [string]$GatesPath = '', [scriptblock]$Ledger = $null, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/gates.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/queue.lib.ps1')

$script:StatusLanes = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')

function Get-DefaultStatusLedger([string]$HomeDir) {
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

# Submitted lines of applications.log (ts|id|company|hash|result|reason) with their time; never reads or prints the company or reason.
function Get-SubmittedTimes([string]$Log) {
  if (-not (Test-Path -LiteralPath $Log)) { return @() }
  foreach ($l in Get-Content -LiteralPath $Log) {
    $p = $l -split '\|'
    if ($p.Count -ge 5 -and $p[4] -eq 'submitted') { try { [datetimeoffset]::Parse($p[0], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal) } catch { } }
  }
}

function Get-StatusLines([string]$HomeDir = '', [string]$GatesPath = '', [scriptblock]$Ledger = $null, [datetimeoffset]$Now = [datetimeoffset]::UtcNow) {
  if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
  $state = Get-LaneStateDir $HomeDir
  $runLog = Join-Path $HomeDir 'logs/run.log'
  $o = [Collections.Generic.List[string]]::new()
  $o.Add("home: $HomeDir")
  $sw = @('engine-off', 'apply-off', 'opencode-off') + @($script:StatusLanes | ForEach-Object { "$_-pause" })
  $o.Add('kill switches: ' + (($sw | ForEach-Object { "$($_ -replace '-(off|pause)$','') $(if (Test-Path -LiteralPath (Join-Path $state "$_.txt")) { 'ON' } else { 'off' })" }) -join ', '))
  $bf = Join-Path $state 'lane-backend.txt'
  $bl = if (Test-Path -LiteralPath $bf) { Get-Content -LiteralPath $bf | Where-Object { $_ -match '^\s*backend\s*=' } | Select-Object -First 1 } else { $null }
  $o.Add("backend: $(if ($bl) { $bl.Trim() } else { 'not set (default free: the pool and local models)' })")
  $o.Add('lanes:')
  foreach ($l in $script:StatusLanes) {
    $last = if (Test-Path -LiteralPath $runLog) { Select-String -LiteralPath $runLog -Pattern " lane=$([regex]::Escape($l)) " | Select-Object -Last 1 } else { $null }
    $o.Add(('  {0,-9} runs today {1}/{2}  last: {3}' -f $l, (Get-RunsToday $runLog $l $state), $script:LaneMaxRunsPerDay, $(if ($last) { $last.Line } else { 'no run yet' })))
  }
  if (-not $Ledger) { $Ledger = Get-DefaultStatusLedger $HomeDir }
  try {
    $jobs = @(Invoke-QueueLedger $Ledger @('list-jobs'))
    $by = @($jobs | Group-Object status | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" })
    $o.Add("queue: $(if ($by) { $by -join ' ' } else { 'empty' })")
    $o.Add("needs-human: $(@($jobs | Where-Object status -eq 'needs-human').Count)")
  } catch { $o.Add('queue: unavailable'); $o.Add('needs-human: unavailable') }
  $times = @(Get-SubmittedTimes (Join-Path $HomeDir 'logs/applications.log'))
  $hour = @($times | Where-Object { $_ -gt $Now.AddHours(-1) }).Count
  $day = @($times | Where-Object { $_.UtcDateTime.Date -eq $Now.UtcDateTime.Date }).Count
  try {
    $c = (Read-LaneGates $GatesPath).Caps
    $o.Add("caps used: $hour/$($c.PerHour) this hour, $day/$($c.PerDay) today (per-company weekly cap $($c.PerCompanyPerWeek) is checked by the door)")
  } catch { $o.Add("caps used: $hour this hour, $day today (gates.json unavailable)") }
  $o.ToArray()
}

if ($MyInvocation.InvocationName -eq '.') { return }
Get-StatusLines -HomeDir $HomeDir -GatesPath $GatesPath -Ledger $Ledger -Now $Now
