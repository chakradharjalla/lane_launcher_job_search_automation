#Requires -Version 7.0
# status.ps1: one read-only screen. The ledger is injected, so no python or database is needed.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/status.ps1')

$tmp = New-TestScratch 'stat'
$state = Join-Path $tmp 'state'; $logs = Join-Path $tmp 'logs'
$null = New-Item -ItemType Directory -Path $state, $logs
$gates = Join-Path $PSScriptRoot '../queue/gates.json'
# Pinned to noon UTC: the fixture stamps are 10 and 30 minutes before $now and must fall on the same UTC day as $now whatever the hour the test runs at (the day cap counts UTC days).
$now = [datetimeoffset]::new([datetime]::UtcNow.Date.AddHours(12), [TimeSpan]::Zero)
$today = Get-Date -Format 'yyyy-MM-dd'; $off = (Get-Date).ToString('zzz')
[IO.File]::WriteAllLines((Join-Path $logs 'run.log'), @(
  "${today}T01:10:00$off lane=discover status=ran brief=1 sha=abc exit=0 dur=60.0s turns=40 usd_equiv=0",
  "${today}T02:10:00$off lane=discover status=ran brief=1 sha=abc exit=0 dur=60.0s turns=40 usd_equiv=0",
  "${today}T03:10:00$off lane=score status=skipped-lowram brief=- sha=- exit=- dur=-"))
Set-Content (Join-Path $state 'lane-backend.txt') "# comment`nbackend=free`nopencode_lanes=discover"
Set-Content (Join-Path $state 'apply-off.txt') 'x'
$stamp = { param($mins) $now.AddMinutes(-$mins).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
$subs = @("$(& $stamp 10)|j1|ExampleCo|abcd1234|submitted|", "$(& $stamp 20)|j2|ExampleCo|abcd1234|refused|cap", "$(& $stamp 30)|j3|OtherCo|abcd1234|submitted|")
[IO.File]::WriteAllLines((Join-Path $logs 'applications.log'), $subs)
$jobs = @(@{ id = 'a'; status = 'queued' }, @{ id = 'b'; status = 'queued' }, @{ id = 'c'; status = 'needs-human' }, @{ id = 'd'; status = 'submitted' })
$ledger = { param([string[]]$a) $jobs | ConvertTo-Json -Compress -AsArray }

$lines = Get-StatusLines -HomeDir $tmp -GatesPath $gates -Ledger $ledger -Now $now
$text = $lines -join "`n"
Check 'prints the home' { $lines[0] } "home: $tmp"
Check 'shows the kill switch that is on' { $text -match 'apply ON' } 'True'
Check 'shows a kill switch that is off' { $text -match 'engine off' } 'True'
Check 'shows the backend line' { $text -match '(?m)^backend: backend=free' } 'True'
Check 'discover shows 2 runs today against the cap of 8' { $text -match 'discover\s+runs today 2/8' } 'True'
Check 'a lane with no runs says so' { $text -match 'tailor\s+runs today 0/8\s+last: no run yet' } 'True'
Check 'the last run.log line of a lane is shown' { $text -match 'score .*last: .*status=skipped-lowram' } 'True'
Check 'queue counts by status' { $text -match 'queue: needs-human=1 queued=2 submitted=1' } 'True'
Check 'needs-human count' { $text -match '(?m)^needs-human: 1$' } 'True'
Check 'caps: two submitted lines, one refused line not counted, against the gates caps' { $text -match 'caps used: 2/\d+ this hour, 2/\d+ today' } 'True'
Check 'company names never appear on the screen' { $text -match 'ExampleCo|OtherCo' } 'False'

$down = Get-StatusLines -HomeDir $tmp -GatesPath $gates -Ledger { throw 'no python' } -Now $now
Check 'ledger failure: queue is unavailable' { $down -contains 'queue: unavailable' } 'True'
Check 'ledger failure: needs-human is unavailable' { $down -contains 'needs-human: unavailable' } 'True'

$bare = New-TestScratch 'stat'
$b = Get-StatusLines -HomeDir $bare -GatesPath (Join-Path $bare 'none.json') -Ledger { throw 'x' } -Now $now
Check 'an empty home still renders (no backend file, no logs, no gates)' { ($b -join "`n") -match 'backend: not set.*gates.json unavailable' -or (($b -join "`n") -match 'backend: not set' -and ($b -join "`n") -match 'gates.json unavailable') } 'True'
Check 'the status screen names the free default when no backend file exists' { ($b -join "`n") -match 'backend: not set \(default free' } True

$before = (Get-ChildItem $tmp -Recurse -File | Get-FileHash | ForEach-Object Hash) -join ','
$null = Get-StatusLines -HomeDir $tmp -GatesPath $gates -Ledger $ledger -Now $now
Check 'read-only: no file under the home changed' { (Get-ChildItem $tmp -Recurse -File | Get-FileHash | ForEach-Object Hash) -join ',' } $before

Remove-TestScratch $tmp; Remove-TestScratch $bare
Complete-Test
