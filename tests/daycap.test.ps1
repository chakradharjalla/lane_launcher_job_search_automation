#Requires -Version 7.0
# Day cap: only real runs count; ran-idle, skips and no-work (0 or 1 turn, no cost) runs do not; the owner's reset marker lasts one day.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')

$tmp = New-TestScratch 'daycap'
$state = Join-Path $tmp 'state'; $null = New-Item -ItemType Directory -Path $state
$runLog = Join-Path $tmp 'run.log'
$today = Get-Date -Format 'yyyy-MM-dd'
$yesterday = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
$off = (Get-Date).ToString('zzz')
function Line([string]$Day, [int]$Hour, [string]$Lane, [string]$Status, [string]$Extra = ' turns=40 usd_equiv=0') {
  '{0}T{1:00}:10:00{2} lane={3} status={4} brief=1 sha=abc exit=0 dur=60.0s{5} cause=ok' -f $Day, $Hour, $off, $Lane, $Status, $Extra
}
function Write-Lines([string[]]$Lines) { [IO.File]::WriteAllLines($runLog, $Lines) }

Check 'no run.log reads as 0' { Get-RunsToday $runLog 'discover' $state } '0'

$lines = @(1..4 | ForEach-Object { Line $today $_ 'discover' 'ran' }) +
  @(Line $today 5 'discover' 'ran' ' turns=1 usd_equiv=0'), @(Line $today 6 'discover' 'ran' ' turns=0 usd_equiv=0.0') +
  @(Line $today 7 'discover' 'ran' ' turns=60 usd_equiv=0'), @(Line $today 8 'discover' 'ran' '') +
  @(Line $today 9 'discover' 'ran-idle'), @(Line $today 10 'discover' 'skipped-lowram' ''), @(Line $today 11 'discover' 'skipped-daycap' '') +
  @(Line $today 12 'discover' 'failed' ' turns=3 usd_equiv=0') +
  @(Line $yesterday 23 'discover' 'ran') +
  @(1..3 | ForEach-Object { Line $today $_ 'score' 'ran' })
$lines = @($lines | ForEach-Object { $_ })
Write-Lines $lines
# today, discover: 4 real + 1 max-turns run + 1 old-shape line = 6; the 1-turn and 0-turn runs, ran-idle, skips, failed, yesterday and the other lane do not count
Check 'discover: 4 real + a 60-turn run + an old-shape line count 6' { Get-RunsToday $runLog 'discover' $state } '6'
Check 'score: counted on its own' { Get-RunsToday $runLog 'score' $state } '3'
Check 'a lane with no lines reads 0' { Get-RunsToday $runLog 'verify' $state } '0'
Check 'a lane name that is a prefix of another does not match it' { Write-Lines @(Line $today 1 'apply-run' 'ran'); Get-RunsToday $runLog 'apply' $state } '0'
Check 'ran-idle is not matched by the ran pattern' { Write-Lines @(1..3 | ForEach-Object { Line $today $_ 'discover' 'ran-idle' }); Get-RunsToday $runLog 'discover' $state } '0'
Check 'only no-work runs today reads 0 (no skipped-daycap after a renewed login)' { Write-Lines @(1..4 | ForEach-Object { Line $today $_ 'discover' 'ran' ' turns=1 usd_equiv=0' }); Get-RunsToday $runLog 'discover' $state } '0'

# ---- the cap itself
Write-Lines @(1..8 | ForEach-Object { Line $today $_ 'discover' 'ran' })
$before = Get-Content -Raw $runLog
Check '8 real runs reach the cap of 8' { Test-DayCapReached $runLog 'discover' $state } 'True'
Check '7 real runs do not' { Write-Lines @(1..7 | ForEach-Object { Line $today $_ 'discover' 'ran' }); Test-DayCapReached $runLog 'discover' $state } 'False'
Check 'the cap is a parameter' { Test-DayCapReached $runLog 'discover' $state 7 } 'True'

# ---- the reset marker (state/daycap-reset-<lane>.txt)
Write-Lines @(1..8 | ForEach-Object { Line $today $_ 'discover' 'ran' })
$before = Get-Content -Raw $runLog
$mark = Join-Path $state 'daycap-reset-discover.txt'
Check 'no marker: 8' { Get-RunsToday $runLog 'discover' $state } '8'
Set-Content $mark ((Get-Date -Hour 23 -Minute 0 -Second 0).ToString('o'))
Check 'a marker after every run: 0' { Get-RunsToday $runLog 'discover' $state } '0'
Set-Content $mark ((Get-Date -Hour 5 -Minute 0 -Second 0).ToString('o'))
Check 'a marker at 05:00: only the runs at 05:10 to 08:10 count' { Get-RunsToday $runLog 'discover' $state } '4'
Check 'the marker of one lane does not reset another' { Get-RunsToday $runLog 'score' $state } '0'
Set-Content $mark ((Get-Date -Hour 0 -Minute 0 -Second 1).AddDays(-1).ToString('o'))
Check 'a marker dated yesterday is ignored (a reset lasts one day)' { Get-RunsToday $runLog 'discover' $state } '8'
Set-Content $mark 'not a time'
Check 'an unreadable marker leaves the cap in place' { Get-RunsToday $runLog 'discover' $state } '8'
Remove-Item $mark
Check 'marker removed: back to 8' { Get-RunsToday $runLog 'discover' $state } '8'
Check 'run.log is never modified' { (Get-Content -Raw $runLog) -eq $before } 'True'

Remove-TestScratch $tmp
Complete-Test
