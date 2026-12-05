#Requires -Version 7.0
# Standing loops: the outcome watcher (record a confirmation once) and the daily readiness sweep.   pwsh -NoProfile -File tests/standing-loops.test.ps1
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$libs = @('gates', 'queue', 'standing-loops') | ForEach-Object { Join-Path $PSScriptRoot "../engine/lib/$_.lib.ps1" }
foreach ($l in $libs) { . Import-UnderTest $l }
$launcher = Join-Path $PSScriptRoot '../engine/launch-standing-loops.ps1'

$now = [datetime]::Parse('2026-12-04T12:00:00Z', [cultureinfo]::InvariantCulture, 'AdjustToUniversal')

# An in-memory ledger: list-jobs, get-job, set-status, record-outcome, add-event. Every call is recorded. -Throw makes every call fail with that text.
function New-FakeLedger([object[]]$Jobs, [string]$Throw = '') {
  $st = @{ jobs = [Collections.Generic.List[object]]::new(); calls = [Collections.Generic.List[string]]::new() }
  foreach ($j in $Jobs) { $st.jobs.Add($j) }
  $sb = {
    param($a)
    $st.calls.Add($a -join ' ')
    if ($Throw) { throw $Throw }
    switch ($a[0]) {
      'list-jobs' { $rows = @($st.jobs); $i = [array]::IndexOf($a, '--status'); if ($i -ge 0) { $want = $a[$i + 1] -split ','; $rows = @($rows | Where-Object { $_.status -in $want }) }; , $rows }
      'get-job' { $st.jobs | Where-Object { $_.id -eq $a[1] } | Select-Object -First 1 }
      'set-status' { ($st.jobs | Where-Object { $_.id -eq $a[1] } | Select-Object -First 1)['status'] = $a[2]; '{"ok":true}' }
      'record-outcome' { $j = $st.jobs | Where-Object { $_.id -eq $a[1] } | Select-Object -First 1; if ($j['status'] -ne 'submitted') { throw 'refused: not submitted' }; $j['status'] = $a[3]; '{"ok":true}' }
      'add-event' { '{"ok":true}' }
      default { throw "unexpected ledger command: $($a -join ' ')" }
    }
  }.GetNewClosure()
  [pscustomobject]@{ Ledger = $sb; State = $st }
}
function New-Job([string]$id, [string]$status, [hashtable]$More = @{}) {
  $j = @{ id = $id; status = $status; score = 90; company = "Co-$id"; title = "Engineer $id"; url = "https://jobs.example.com/$id"; site = 'greenhouse'; hold = 0; first_seen = '2026-11-20T00:00:00Z'; form_hash = 'h1' }
  foreach ($k in $More.Keys) { $j[$k] = $More[$k] }
  $j
}
function Rec([string]$id, [string]$job) { [pscustomobject]@{ id = $id; job_id = $job; received = '2026-12-04T08:00:00Z' } }
function Writes($led) { @($led.State.calls | Where-Object { $_ -match '^(set-status|record-outcome|add-event)' }) }

$tmp = New-TestScratch 'loops'
try {
  # outcome watcher
  $led = New-FakeLedger @((New-Job 'j1' 'submitted'), (New-Job 'j2' 'submitted'))
  $recs = { @((Rec 'c1' 'j1')) }
  $r1 = Invoke-OutcomeWatcher -Ledger $led.Ledger -Confirmations $recs -StateRoot $tmp -NowUtc $now
  Check 'a confirmation for a submitted job is recorded' { $r1.Recorded.Count } '1'
  Check 'the job is now confirmed in the ledger' { ($led.State.jobs | Where-Object { $_.id -eq 'j1' }).status } 'confirmed'
  Check 'the outcome goes through record-outcome with the confirmation id as its reference' { $led.State.calls -contains 'record-outcome j1 --outcome confirmed --ref c1' } 'True'
  Check 'the watcher never uses set-status for confirmed (the ledger refuses it)' { @($led.State.calls | Where-Object { $_ -like 'set-status*' }).Count } '0'
  Check 'an outcome event is written' { @($led.State.calls | Where-Object { $_ -eq 'add-event --lane verify --action outcome --result confirmed' }).Count } '1'
  Check 'the confirmation id is in the seen list' { $r1.SeenConfirmationIds -contains 'c1' } 'True'
  Check 'another job is untouched' { ($led.State.jobs | Where-Object { $_.id -eq 'j2' }).status } 'submitted'
  Write-StandingLoopState -Root $tmp -SeenConfirmationIds $r1.SeenConfirmationIds -LastReadinessUtc $null | Out-Null
  Check 'the state file round-trips the seen ids' { (Read-StandingLoopState $tmp).SeenConfirmationIds -contains 'c1' } 'True'
  Check 'a state with no sweep yet has no last-readiness time' { $null -eq (Read-StandingLoopState $tmp).LastReadinessUtc } 'True'

  $led2 = New-FakeLedger @((New-Job 'j1' 'submitted'))
  $r2 = Invoke-OutcomeWatcher -Ledger $led2.Ledger -Confirmations $recs -StateRoot $tmp -NowUtc $now
  Check 'dedupe by id: the same confirmation is not recorded twice' { "$($r2.Recorded.Count)|$(@(Writes $led2).Count)" } '0|0'
  Check 'dedupe by id costs no ledger read at all' { $led2.State.calls.Count } '0'

  $tmp2 = New-TestScratch 'loops'
  try {
    $led3 = New-FakeLedger @((New-Job 'j1' 'submitted'))
    $r3 = Invoke-OutcomeWatcher -Ledger $led3.Ledger -Confirmations { @((Rec 'c1' 'j1'), (Rec 'c1' 'j1')) } -StateRoot $tmp2 -NowUtc $now
    Check 'the same id twice in one pass is recorded once' { "$($r3.Recorded.Count)|$(@($led3.State.calls | Where-Object { $_ -like 'record-outcome*' }).Count)" } '1|1'
    $led4 = New-FakeLedger @((New-Job 'j1' 'confirmed'))
    $r4 = Invoke-OutcomeWatcher -Ledger $led4.Ledger -Confirmations { @((Rec 'c9' 'j1')) } -StateRoot $tmp2 -NowUtc $now
    Check 'a job already confirmed is not written again but the id is remembered' { "$(@(Writes $led4).Count)|$($r4.SeenConfirmationIds -contains 'c9')" } '0|True'
    $led5 = New-FakeLedger @((New-Job 'j5' 'filled'))
    $r5 = Invoke-OutcomeWatcher -Ledger $led5.Ledger -Confirmations { @((Rec 'c5' 'j5')) } -StateRoot $tmp2 -NowUtc $now
    Check 'a confirmation for a job that was never submitted is reported, not recorded' { "$($r5.Recorded.Count)|$($r5.Errors.Count)|$(@(Writes $led5).Count)" } '0|1|0'
    Check 'and it is not remembered, so it can be recorded when the job reaches submitted' { $r5.SeenConfirmationIds -contains 'c5' } 'False'
    $r6 = Invoke-OutcomeWatcher -Ledger (New-FakeLedger @()).Ledger -Confirmations { @((Rec 'c6' 'ghost')) } -StateRoot $tmp2 -NowUtc $now
    Check 'a confirmation for an unknown job is reported once and remembered' { "$($r6.Errors[0] -match 'unknown job ghost')|$($r6.SeenConfirmationIds -contains 'c6')" } 'True|True'
    $r7 = Invoke-OutcomeWatcher -Ledger (New-FakeLedger @()).Ledger -Confirmations { @([pscustomobject]@{ id = ''; job_id = 'x' }) } -StateRoot $tmp2 -NowUtc $now
    Check 'a record without an id is reported' { $r7.Errors[0] -match 'without id or job_id' } 'True'
    $r8 = Invoke-OutcomeWatcher -Ledger (New-FakeLedger @()).Ledger -Confirmations { @() } -StateRoot $tmp2 -NowUtc $now
    Check 'no confirmations is a quiet pass' { "$($r8.Recorded.Count)|$($r8.Errors.Count)|$($r8.Scanned)" } '0|0|0'
    Check 'a rate limit is a hard stop (STANDING_429)' {
      try { Invoke-OutcomeWatcher -Ledger (New-FakeLedger @() -Throw 'HTTP 429 Too Many Requests').Ledger -Confirmations { @((Rec 'cz' 'j')) } -StateRoot $tmp2 -NowUtc $now | Out-Null; 'no throw' } catch { $_.Exception.Message -match 'STANDING_429' }
    } 'True'
    Write-StandingLoopState -Root $tmp2 -SeenConfirmationIds @(1..600 | ForEach-Object { "id$_" }) -LastReadinessUtc $now | Out-Null
    $bounded = Read-StandingLoopState $tmp2
    Check 'the seen list is kept to the newest 500' { "$($bounded.SeenConfirmationIds.Count)|$($bounded.SeenConfirmationIds[-1])" } '500|id600'
    Check 'the last-readiness time round-trips' { $bounded.LastReadinessUtc.ToString('o') } $now.ToString('o')
  } finally { Remove-TestScratch $tmp2 }

  # confirmation files
  $cd = Join-Path $tmp 'confirmations'; New-Item -ItemType Directory -Path $cd | Out-Null
  '{"id":"f1","job_id":"j1","received":"2026-12-04T08:00:00Z"}' | Set-Content -LiteralPath (Join-Path $cd 'a.json')
  '[{"id":"f2","job_id":"j2"},{"id":"f3","job_id":"j3"}]' | Set-Content -LiteralPath (Join-Path $cd 'b.json')
  '{not json' | Set-Content -LiteralPath (Join-Path $cd 'c.json')
  $files = @(Read-ConfirmationFiles $cd)
  Check 'one object per file and arrays are both read' { ($files | Where-Object { $_.id } | ForEach-Object { $_.id }) -join ',' } 'f1,f2,f3'
  Check 'a broken file comes back as an error record and does not stop the others' { @($files | Where-Object { Get-GateField $_ 'error' }).Count } '1'
  Check 'a missing folder gives nothing' { @(Read-ConfirmationFiles (Join-Path $tmp 'nope')).Count } '0'

  # readiness: who is due
  $due = { param($job) Test-ReadinessDue (ConvertTo-QueueRow $job) $now 24 }
  Check 'a filled job older than a day is due' { & $due (New-Job 'a' 'filled') } 'True'
  Check 'a validated job older than a day is due' { & $due (New-Job 'a' 'validated') } 'True'
  Check 'a job younger than a day is not due' { & $due (New-Job 'a' 'filled' @{ first_seen = '2026-12-03T18:00:00Z' }) } 'False'
  Check 'the updated time wins over first_seen' { & $due (New-Job 'a' 'filled' @{ updated = '2026-12-04T09:00:00Z' }) } 'False'
  Check 'exactly 24 hours is due' { & $due (New-Job 'a' 'filled' @{ first_seen = '2026-12-03T12:00:00Z' }) } 'True'
  Check 'a submitted job is not swept' { & $due (New-Job 'a' 'submitted') } 'False'
  Check 'a held job is not swept' { & $due (New-Job 'a' 'filled' @{ hold = 1 }) } 'False'
  Check 'a date that cannot be read counts as due' { & $due (New-Job 'a' 'filled' @{ first_seen = 'sometime' }) } 'True'

  # readiness: the verdict
  $v = { param($check, $job = (New-Job 'a' 'validated'), $gates = $null) Get-ReadinessVerdict (ConvertTo-QueueRow $job) $check $gates }
  Check 'open with the same form is ok and changes nothing' { $x = & $v @{ Open = $true; FormHash = 'h1' }; "$($x.Status)|$($null -eq $x.NewStatus)" } 'ok|True'
  Check 'a closed posting is closed' { $x = & $v @{ Open = $false; FormHash = 'h1' }; "$($x.Status)|$($x.NewStatus)" } 'closed|closed'
  Check 'a changed form goes back to a person' { $x = & $v @{ Open = $true; FormHash = 'h2' }; "$($x.Status)|$($x.NewStatus)|$($x.Reason -match 'h1 -> h2')" } 'form-changed|needs-human|True'
  Check 'no form hash on either side is not a change' { $x = & $v @{ Open = $true; FormHash = '' }; $x.Status } 'ok'
  Check 'a check with no open/closed answer is unreadable and changes nothing' { $x = & $v @{ FormHash = 'h1' }; "$($x.Status)|$($null -eq $x.NewStatus)" } 'unreadable|True'
  Check 'an object check works like a hashtable' { (& $v ([pscustomobject]@{ Open = $false; FormHash = 'h1' })).NewStatus } 'closed'
  $gp = Join-Path $tmp 'gates.json'
  '{"version":1,"updated":"2026-12-01","holdMechanism":{"label":"hold","source":"s"},"autoSubmit":{"enabled":false,"minScore":75,"sites":["lever"],"requireVerifierPass":true,"source":"s"},"caps":{"perHour":1,"perDay":1,"perCompanyPerWeek":1,"source":"s"},"excludedSites":[],"excludedCompanies":[{"company":"Co-a","reason":"r","source":"s"}],"gatedQuestions":[{"category":"salary","source":"s"}],"frozenItems":[],"sequencing":[]}' | Set-Content -LiteralPath $gp
  Check 'a job whose company has since been excluded goes to a person' { $x = & $v @{ Open = $true; FormHash = 'h1' } (New-Job 'a' 'validated') (Read-LaneGates $gp); "$($x.Status)|$($x.NewStatus)" } 'excluded|needs-human'

  # readiness: the sweep
  $jobs = @(
    (New-Job 'open' 'validated'), (New-Job 'gone' 'validated'), (New-Job 'changed' 'filled'),
    (New-Job 'young' 'filled' @{ first_seen = '2026-12-04T06:00:00Z' }), (New-Job 'held' 'filled' @{ hold = 1 }), (New-Job 'sent' 'submitted'))
  $checker = { param($job) $script:checked += $job.id; switch ($job.id) { 'gone' { @{ Open = $false; FormHash = 'h1' } } 'changed' { @{ Open = $true; FormHash = 'h9' } } default { @{ Open = $true; FormHash = 'h1' } } } }
  $script:checked = @()
  $led = New-FakeLedger $jobs
  $s = Invoke-ReadinessSweep -Ledger $led.Ledger -CheckPosting $checker -NowUtc $now
  Check 'only the due items are checked (young, held and submitted are not)' { ($script:checked | Sort-Object) -join ',' } 'changed,gone,open'
  Check 'the checked count is reported' { $s.Checked } '3'
  Check 'a closed posting is closed in the ledger' { ($led.State.jobs | Where-Object { $_.id -eq 'gone' }).status } 'closed'
  Check 'a changed form is needs-human in the ledger' { ($led.State.jobs | Where-Object { $_.id -eq 'changed' }).status } 'needs-human'
  Check 'an open unchanged item stays as it was' { ($led.State.jobs | Where-Object { $_.id -eq 'open' }).status } 'validated'
  Check 'young, held and submitted items are untouched' { (($led.State.jobs | Where-Object { $_.id -in 'young', 'held', 'sent' } | ForEach-Object { $_.status }) -join ',') } 'filled,filled,submitted'
  Check 'the changes are reported with from and to' { ($s.Changed | ForEach-Object { "$($_.JobId):$($_.From)>$($_.To)" } | Sort-Object) -join ',' } 'changed:filled>needs-human,gone:validated>closed'
  Check 'the sweep only lists, sets a safer status, and logs events' { @($led.State.calls | Where-Object { $_ -notmatch '^(list-jobs|set-status|add-event) ' }).Count } '0'
  Check 'the sweep never sets submitted or confirmed' { @($led.State.calls | Where-Object { $_ -match '^set-status \S+ (submitted|confirmed)' }).Count } '0'
  $script:checked = @()
  $s2 = Invoke-ReadinessSweep -Ledger $led.Ledger -CheckPosting $checker -NowUtc $now
  Check 'a second sweep does not touch the items it already moved' { "$($s2.Changed.Count)|$($script:checked -join ',')" } '0|open'
  Check 'the sweep says when it ran' { $s.LastReadinessUtc.ToString('o') } $now.ToString('o')

  $led = New-FakeLedger @((New-Job 'flaky' 'validated'), (New-Job 'fine' 'validated' @{ form_hash = 'h1' }))
  $flaky = { param($job) if ($job.id -eq 'flaky') { throw 'browser timed out' } else { @{ Open = $false; FormHash = 'h1' } } }
  $s3 = Invoke-ReadinessSweep -Ledger $led.Ledger -CheckPosting $flaky -NowUtc $now
  Check 'a failed check changes nothing for that item and is reported (a failed read is not a closed posting)' { "$(($led.State.jobs | Where-Object { $_.id -eq 'flaky' }).status)|$($s3.Errors[0] -match 'flaky.*browser timed out')" } 'validated|True'
  Check 'the other items are still swept' { ($led.State.jobs | Where-Object { $_.id -eq 'fine' }).status } 'closed'
  Check 'a rate limit during a check is a hard stop (STANDING_429)' {
    $l = New-FakeLedger @((New-Job 'a' 'validated'), (New-Job 'b' 'validated'))
    try { Invoke-ReadinessSweep -Ledger $l.Ledger -CheckPosting { param($job) throw 'HTTP 429' } -NowUtc $now | Out-Null; 'no throw' } catch { $_.Exception.Message -match 'STANDING_429' }
  } 'True'
  Check 'an unreadable ledger is reported, not thrown' { (Invoke-ReadinessSweep -Ledger (New-FakeLedger @() -Throw 'disk error').Ledger -CheckPosting $checker -NowUtc $now).Errors[0] -match 'readiness sweep: disk error' } 'True'

  # the launcher
  $text = Get-Content -Raw -LiteralPath $launcher
  $errs = $null; $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errs)
  Check 'the launcher parses' { @($errs).Count } '0'
  Check 'the launcher never sets submitted or confirms by itself (the libraries do that)' { $text -match "'submitted'|set-status|Submit-" } 'False'
  Check 'the launcher loads the three libraries' { ($text -match 'gates') -and ($text -match 'queue') -and ($text -match 'standing-loops') } 'True'
  Check 'the launcher checks for a rate limit' { $text -match 'Test-Standing429' } 'True'
  Check 'the launcher honors the engine kill switch' { $text -match 'engine-off\.txt' } 'True'
  Check 'the launcher makes no network call of its own' { $text -match 'Invoke-WebRequest|Invoke-RestMethod|curl|https?://' } 'False'
  $home1 = Join-Path $tmp 'home'; New-Item -ItemType Directory -Path (Join-Path $home1 'state') | Out-Null
  Set-Content -LiteralPath (Join-Path $home1 'state/engine-off.txt') -Value 'off'
  $out = & pwsh -NoProfile -File $launcher -JobHome $home1 2>&1
  Check 'with engine-off.txt present the launcher exits 0' { $LASTEXITCODE } '0'
  Check 'and logs skipped-killswitch' { (Get-Content -Raw -LiteralPath (Join-Path $home1 'logs/run.log')) -match 'lane=standing-loops status=skipped-killswitch' } 'True'
  . (Join-Path $PSScriptRoot '../engine/lib/runlog.lib.ps1')
  $rl = ConvertFrom-RunLine ((Get-Content -LiteralPath (Join-Path $home1 'logs/run.log')) | Select-Object -Last 1)
  Check 'F20: the line has the launcher shape (time with offset, lane, status, brief, sha, exit, dur) and parses with ConvertFrom-RunLine' { "$($rl.When -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d$') $($rl.lane) $($rl.status) $($rl.brief) $($rl.sha) $($rl.exit) $($rl.dur -match '^\d+\.\ds$')" } 'True standing-loops skipped-killswitch - - 0 True'
  Check 'F20: the stand-down line carries a cause word like every other lane (cause=engine-off), and its status is in the shared vocabulary' { "$($rl.cause) $($script:RunLogStatuses -contains $rl.status)" } 'engine-off True'
  Check 'F20: the launcher writes through the shared Write-RunLine and keeps no line format of its own' { ($text -match "'runlog'") -and ($text -match 'Write-RunLine \$runLog') -and ($text -notmatch 'Add-Content') } 'True'
  Check 'and touches no state' { Test-Path -LiteralPath (Join-Path $home1 'state/standing-loops-state.json') } 'False'
}
finally { Remove-TestScratch $tmp }
Complete-Test
