#Requires -Version 7.0
# The owner's day-cap reset: the helper writes exactly the marker Get-RunsToday reads, the reset lasts one day, run.log is never touched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')

$tmp = New-TestScratch 'resetcap'
$state = Join-Path $tmp 'state'
$runLog = Join-Path $tmp 'run.log'
$today = Get-Date -Format 'yyyy-MM-dd'
$off = (Get-Date).ToString('zzz')
# The cap's day is the LOCAL calendar day (run.log lines carry local time plus offset, Get-RunsToday compares with Get-Date). The 8 runs are stamped in the first
# milliseconds of today, so they are always earlier than the reset marker, whatever time of day or time zone the test runs in (hours 01..08 fail before 08:10 local).
$lines = @(1..8 | ForEach-Object { '{0}T00:00:00.{1:000}{2} lane=apply-run status=ran brief=1 sha=abc exit=0 dur=60.0s turns=40 usd_equiv=0 cause=ok' -f $today, $_, $off })
$null = New-Item -ItemType Directory -Path $state
[IO.File]::WriteAllLines($runLog, $lines)
$before = Get-Content -Raw $runLog
$helper = Join-Path $PSScriptRoot '../engine/reset-daycap.ps1'
$saved = $env:JOBPILOT_HOME
$env:JOBPILOT_HOME = $tmp
try {
  Check 'cap reached before the reset' { Test-DayCapReached $runLog 'apply-run' $state } 'True'
  $null = & pwsh -NoProfile -File $helper -Lane apply-run
  $m = Join-Path $state 'daycap-reset-apply-run.txt'
  Check 'helper writes state/daycap-reset-<lane>.txt' { Test-Path -LiteralPath $m } 'True'
  $when = if (Test-Path -LiteralPath $m) { [datetimeoffset]::Parse((Get-Content -Raw $m).Trim()) } else { [datetimeoffset]::MinValue }
  Check 'marker is a time within the last minute' { ([datetimeoffset]::Now - $when).TotalSeconds -lt 60 } 'True'
  Check 'Get-RunsToday reads the helper marker: 0 runs count after the reset' { Get-RunsToday $runLog 'apply-run' $state } '0'
  Check 'cap no longer reached after the reset' { Test-DayCapReached $runLog 'apply-run' $state } 'False'
  Check 'other lanes get no marker' { Test-Path -LiteralPath (Join-Path $state 'daycap-reset-discover.txt') } 'False'
  Check 'run.log is never modified' { (Get-Content -Raw $runLog) -eq $before } 'True'
  $null = & pwsh -NoProfile -File $helper -Lane all
  Check '-Lane all writes eight markers (every lane, interview-prep included)' { @(Get-ChildItem $state -Filter 'daycap-reset-*.txt').Count } '8'
  $null = & pwsh -NoProfile -File $helper -Lane all -Clear
  Check '-Clear removes them' { @(Get-ChildItem $state -Filter 'daycap-reset-*.txt').Count } '0'
  Check 'cap back after -Clear' { Test-DayCapReached $runLog 'apply-run' $state } 'True'
  $null = & pwsh -NoProfile -Command "& '$helper' -Lane nonsense" 2>&1
  Check 'an unknown lane name is refused' { $LASTEXITCODE -ne 0 } 'True'
} finally { $env:JOBPILOT_HOME = $saved; Remove-TestScratch $tmp }
Complete-Test
