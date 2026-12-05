#Requires -Version 7.0
# Tests for engine/submit-ready.ps1 (the submit runner), run AS A SCRIPT against a fake python: a stub .ps1 that records every argument list it gets and
# plays back a scripted list of door answers. The real door, python, a ledger and the network are never touched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$Engine = (Resolve-Path (Join-Path $PSScriptRoot '../engine')).Path
$Script = Join-Path $Engine 'submit-ready.ps1'
. Import-UnderTest (Join-Path $Engine 'lib/runlog.lib.ps1')
$pwsh = (Get-Process -Id $PID).Path
$Scratch = New-TestScratch 'sr'
$Homes = [Collections.Generic.List[string]]::new()
$savedPath = $env:PATH

$stub = Join-Path $Scratch 'fake-python.ps1'
[IO.File]::WriteAllText($stub, @'
$log = $env:STUB_CALLS
$a = @($args)
Add-Content -LiteralPath $log -Value ($a | ConvertTo-Json -Compress -AsArray)
if ($a -contains '--ready') {
  if ($env:STUB_ORDER) { Add-Content -LiteralPath $env:STUB_ORDER -Value ('ready: started lines in run.log = ' + @(Get-Content -LiteralPath $env:STUB_RUNLOG -ErrorAction SilentlyContinue | Where-Object { $_ -match ' status=started ' }).Count) }
  if ($env:STUB_READY_EXIT) { exit [int]$env:STUB_READY_EXIT }
  Get-Content -LiteralPath $env:STUB_READY
  exit 0
}
$i = [array]::IndexOf($a, '--snapshot')
if ($i -ge 0 -and $env:STUB_SNAPLOG) { Add-Content -LiteralPath $env:STUB_SNAPLOG -Value ("$($a[$i + 1])|$(Test-Path -LiteralPath $a[$i + 1])|" + ((Get-Content -Raw -LiteralPath $a[$i + 1]) -replace '\s+', ' ')) }
$n = @(Get-Content -LiteralPath $log | Where-Object { $_ -match '"--job"' }).Count - 1
$plan = @($env:STUB_EXITS -split ',')
$what = if ($n -lt $plan.Count -and $plan[$n]) { $plan[$n] } else { 'ok' }
if ($env:STUB_TOUCH) { $null = New-Item -ItemType File -Force -Path $env:STUB_TOUCH }
switch ($what) {
  'ok' { 'SUBMITTED x.'; exit 0 }
  'refused' { 'REFUSED x: cap-per-hour. Nothing was changed.'; exit 1 }
  'needs-human' { 'NEEDS-HUMAN x: submit-ambiguous. Not retried.'; exit 1 }
  default { 'ERROR: boom'; exit 3 }
}
'@)

# The snapshotter hook stub: records its argument list, then behaves as scripted per call (STUB_SNAP_MODES, comma list, the last one repeats)
$snapDir = Join-Path $Scratch 'snap dir'; $null = New-Item -ItemType Directory -Path $snapDir
$snapStub = Join-Path $snapDir 'fake-snap.ps1'   # a path with a space: the command line in snapshotter.txt has to quote it
[IO.File]::WriteAllText($snapStub, @'
$a = @($args)
Add-Content -LiteralPath $env:STUB_SNAP_CALLS -Value ($a | ConvertTo-Json -Compress -AsArray)
$n = @(Get-Content -LiteralPath $env:STUB_SNAP_CALLS).Count - 1
$plan = @($env:STUB_SNAP_MODES -split ',')
$what = if ($n -lt $plan.Count -and $plan[$n]) { $plan[$n] } else { $plan[-1] }
switch ($what) {
  'ok' { '{"fields":[{"label":"First name","name":"fn","type":"text","required":true,"value":"Jane","source":"answers"}]}'; exit 0 }
  'fail' { 'boom'; exit 2 }
  'badjson' { '{not json'; exit 0 }
  'array' { '[{"label":"a"}]'; exit 0 }
  'nofields' { '{"fields":"x"}'; exit 0 }
  'twoobjects' { '{"fields":[]}{"fields":[]}'; exit 0 }
  'big' { '{"fields":[],"pad":"' + ('x' * 1100000) + '"}'; exit 0 }
  'hang' { Start-Sleep -Seconds 60; '{"fields":[]}'; exit 0 }
  default { exit 0 }
}
'@)

# READY line exactly as the door prints it
function Ready([string]$Id, [string]$Hash = 'deadbeef12345678', [string]$Company = 'ExampleCo') { "READY $Id ($Company). Run exactly: python engine/door/apply_door.py --job $Id --form-hash $Hash" }
function Invoke-Runner([string[]]$ReadyLines, [string]$Exits = '', [string[]]$Extra = @(), [string]$ReadyExit = '', [string]$Touch = '', [string[]]$KillFiles = @(), [string]$SnapCmd = '<none>', [string]$SnapModes = 'ok', [switch]$NoSubmitter) {
  $h = New-TestScratch 'srh'; $Homes.Add($h)
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h 'state'), (Join-Path $h 'logs')
  foreach ($k in $KillFiles) { $null = New-Item -ItemType File -Path (Join-Path $h "state/$k") }
  if (-not $NoSubmitter) { [IO.File]::WriteAllText((Join-Path $h 'state/submitter.txt'), 'python engine/submitter/greenhouse_submitter.py') }
  if ($SnapCmd -ne '<none>') { [IO.File]::WriteAllText((Join-Path $h 'state/snapshotter.txt'), $SnapCmd) }
  $env:STUB_ORDER = Join-Path $h 'order.txt'; $env:STUB_RUNLOG = Join-Path $h 'logs/run.log'; $env:STUB_SNAPLOG = Join-Path $h 'snaps.txt'
  $env:STUB_SNAP_CALLS = Join-Path $h 'snapcalls.txt'; $env:STUB_SNAP_MODES = $SnapModes
  $ready = Join-Path $h 'ready.txt'; $calls = Join-Path $h 'calls.txt'
  [IO.File]::WriteAllText($ready, (($ReadyLines -join "`n") + "`n"))
  $env:STUB_READY = $ready; $env:STUB_CALLS = $calls; $env:STUB_EXITS = $Exits; $env:STUB_READY_EXIT = $ReadyExit
  $env:STUB_TOUCH = $(if ($Touch) { Join-Path $h "state/$Touch" } else { '' })
  $o = & $pwsh -NoProfile -NonInteractive -File $Script -HomeDir $h -Python $stub @Extra 2>&1 | Out-String
  $code = $LASTEXITCODE
  $c = @(if (Test-Path -LiteralPath $calls) { Get-Content -LiteralPath $calls | ForEach-Object { , @($_ | ConvertFrom-Json) } })
  $rl = Join-Path $h 'logs/run.log'
  $sc = Join-Path $h 'snapcalls.txt'; $sn = Join-Path $h 'snaps.txt'; $ord = Join-Path $h 'order.txt'
  $lines = @(if (Test-Path -LiteralPath $rl) { Get-Content -LiteralPath $rl })
  [pscustomobject]@{ Home = $h; Exit = $code; Out = $o; Calls = $c; Jobs = @($c | Where-Object { $_ -contains '--job' }); Lines = $lines; Last = $(if ($lines.Count) { $lines[-1] } else { '' })
    Starts = @($lines | Where-Object { $_ -match ' status=started ' }); SnapCalls = @(if (Test-Path -LiteralPath $sc) { Get-Content -LiteralPath $sc | ForEach-Object { , @($_ | ConvertFrom-Json) } })
    Snaps = @(if (Test-Path -LiteralPath $sn) { Get-Content -LiteralPath $sn }); Order = @(if (Test-Path -LiteralPath $ord) { Get-Content -LiteralPath $ord })
    Leftover = @(Get-ChildItem -LiteralPath (Join-Path $h 'state') -Filter 'snapshot-*' -ErrorAction SilentlyContinue) }
}
$SnapOk = '"' + $snapStub + '"'
$Warn = 'WARN snapshot-unverified: live form not re-read before submit'

try {
  # ---- the script's own surface
  $common = [Management.Automation.PSCmdlet]::CommonParameters + [Management.Automation.PSCmdlet]::OptionalCommonParameters
  Check 'the runner takes only -HomeDir, -Python, -Max, -DryRun, the time limits (-TimeoutSeconds, -BudgetSeconds, -SnapshotTimeoutSeconds) and a clock seam (no parameter names the door script, the snapshotter or the arguments)' { (@((Get-Command $Script).Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)) -join ',' } 'BudgetSeconds,DryRun,HomeDir,Max,Python,SimulatedCallSeconds,SnapshotTimeoutSeconds,TimeoutSeconds'
  $src = Get-Content -Raw $Script
  Check 'the default of -Max is 3' { $src -match '\[int\]\$Max = 3\b' } 'True'
  Check 'the source never builds a command line from text: no Invoke-Expression, no cmd, no sh, no Start-Process, no -Command' { $src -match '(?i)Invoke-Expression|\biex\b|Start-Process|cmd\.exe|/bin/sh|\s-Command\b' } 'False'
  Check 'the source uses an argument list, not a joined string' { $src -match 'ArgumentList\.Add' } 'True'

  # ---- kill switches
  foreach ($k in 'engine-off.txt', 'apply-off.txt') {
    $r = Invoke-Runner @(Ready 'j1') -KillFiles @($k)
    $cause = $k -replace '\.txt$', ''
    Check "$k stops the runner: one skipped-killswitch line cause=$cause, exit 0, the door is never started (not even for the list)" { "$($r.Exit)/$($r.Lines.Count)/$($r.Calls.Count)/$($r.Last -match "lane=submit-ready status=skipped-killswitch .*cause=$cause$")" } '0/1/0/True'
  }
  $r = Invoke-Runner @(Ready 'j1') -KillFiles @('engine-off.txt') -Extra @('-DryRun')
  Check 'a dry run with a kill switch on says it would skip, writes no run.log line, starts nothing' { "$($r.Exit)/$($r.Lines.Count)/$($r.Calls.Count)/$($r.Out -match 'would log skipped-killswitch')" } '0/0/0/True'
  Check 'another lane pause file is not a switch of this runner' { (Invoke-Runner @(Ready 'j1') -KillFiles @('apply-run-pause.txt')).Jobs.Count } '1'

  # ---- the plain-language submitter gate (issue #9)
  $r = Invoke-Runner @(Ready 'j1') -NoSubmitter
  Check 'no state/submitter.txt: the runner refuses loudly in plain words, exits 1, writes one failed line cause=no-submitter, and never asks the door for a list' {
    "$($r.Exit)/$($r.Out -match 'NO SUBMITTER CONFIGURED')/$($r.Out -match 'A PERSON MUST PRESS SUBMIT')/$($r.Last -match 'status=failed .*cause=no-submitter$')/$($r.Calls.Count)/$($r.Lines.Count)"
  } '1/True/True/True/0/1'
  $r = Invoke-Runner @(Ready 'j1') -NoSubmitter -Extra @('-DryRun')
  Check 'a dry run still works with no submitter: it says what it would run, asks for the list once, and writes nothing' {
    "$($r.Exit)/$($r.Out -match 'would run:')/$($r.Calls.Count)/$($r.Lines.Count)"
  } '0/True/1/0'
  $h2 = New-TestScratch 'sre'; $Homes.Add($h2); $null = New-Item -ItemType Directory -Force -Path (Join-Path $h2 'state'), (Join-Path $h2 'logs')
  [IO.File]::WriteAllText((Join-Path $h2 'state/submitter.txt'), "# only a comment`n`n")
  $o2 = & $pwsh -NoProfile -NonInteractive -File $Script -HomeDir $h2 2>&1 | Out-String
  Check 'a submitter.txt holding only comments or blank lines counts as missing and is refused' { "$LASTEXITCODE/$($o2 -match 'NO SUBMITTER CONFIGURED')" } '1/True'

  # ---- nothing ready
  $r = Invoke-Runner @('HELD j9 (ExampleCo): score-below-min')
  Check 'no READY line: a started line then one ran-idle line, exit 0, only the list was asked for' { "$($r.Exit)/$($r.Lines.Count)/$($r.Starts.Count)/$($r.Last -match 'status=ran-idle')/$($r.Calls.Count)/$($r.Jobs.Count)" } '0/2/1/True/1/0'
  Check 'the list is asked for with --ready and nothing else' { ($r.Calls[0] | Select-Object -Skip 1) -join ' ' } '--ready'
  $r = Invoke-Runner @()
  Check 'an empty list is ran-idle' { "$($r.Exit)/$($r.Last -match 'status=ran-idle')" } '0/True'

  # ---- valid lines: the id and the hash are two separate arguments
  $r = Invoke-Runner @((Ready 'j1' 'deadbeef12345678'), (Ready 'j2.x:y-z' 'abcdef01'), (Ready 'j3' ('a' * 64)))
  Check 'the start line is written before the door is even asked for the list (a kill mid-click leaves it behind)' { $r.Order[0] } 'ready: started lines in run.log = 1'
  Check 'the start line has the fixed fields and the limits; the end line follows it' { "$($r.Starts.Count)/$($r.Lines.Count)/$($r.Lines[0] -match '^\S+ lane=submit-ready status=started brief=- sha=- exit=- dur=- budget=1500 timeout=700 snapshot=none$')" } '1/2/True'
  Check 'three valid lines: three door calls, status ran, submitted=3' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=ran .*submitted=3 refused=0 bad-lines=0')" } '3/0/True'
  Check 'each call is exactly: the door script, --job, the id, --form-hash, the hash (five separate arguments)' {
    $j = $r.Jobs[1]; "$($j.Count)/$($j[0] -like '*apply_door.py')/$($j[1])/$($j[2])/$($j[3])/$($j[4])" } '5/True/--job/j2.x:y-z/--form-hash/abcdef01'
  Check 'the calls come in the order the door listed them' { (($r.Jobs | ForEach-Object { $_[2] }) -join ',') } 'j1,j2.x:y-z,j3'
  Check 'the run line has the fixed fields and no company, id or hash' { $l = $r.Last; ($l -match 'lane=submit-ready status=ran brief=- sha=- exit=0 dur=\S+ ready=3 tried=3') -and ($l -notmatch 'ExampleCo|j1|deadbeef') } 'True'
  $r = Invoke-Runner @(Ready 'j1' 'deadbeef' 'Foo (Bar) & Co; $(x) `y`')
  Check 'a company name with brackets and shell characters is only text: the line still runs, with the id and hash alone' { "$($r.Jobs.Count)/$($r.Jobs[0][2])/$($r.Jobs[0][4])" } '1/j1/deadbeef'

  # ---- hostile lines are skipped and never executed
  $canary = Join-Path $Scratch 'canary.txt'
  $evil = @(
    'READY a b (ExampleCo). Run exactly: python engine/door/apply_door.py --job a b --form-hash deadbeef',
    (Ready '-x' 'deadbeef'), (Ready '--job' 'deadbeef'), (Ready '.hidden' 'deadbeef'), (Ready '_u' 'deadbeef'), (Ready ':c' 'deadbeef'),
    (Ready 'a;b' 'deadbeef'), (Ready 'a&b' 'deadbeef'), (Ready 'a|b' 'deadbeef'), (Ready 'a>b' 'deadbeef'), (Ready 'a$b' 'deadbeef'), (Ready 'a`b' 'deadbeef'), (Ready 'a$(New-Item)' 'deadbeef'), (Ready "a'b" 'deadbeef'), (Ready 'a"b' 'deadbeef'),
    (Ready 'ok1' 'ZZZZZZZZ'), (Ready 'ok2' 'ABCDEF12'), (Ready 'ok3' 'abc'), (Ready 'ok4' ('a' * 65)), (Ready 'ok5' 'deadbeef;calc'), (Ready 'ok6' '-deadbeef'), (Ready 'ok7' ''),
    'READY ok8 (ExampleCo). Run exactly: python engine/door/apply_door.py --job other --form-hash deadbeef',
    "READY ok9 (ExampleCo). Run exactly: python engine/door/apply_door.py --job ok9 --form-hash deadbeef; New-Item $canary",
    "READY ok10 (ExampleCo). Run exactly: pwsh -c New-Item $canary --job ok10 --form-hash deadbeef",
    "READY ok11 (ExampleCo). Run exactly: python engine/door/apply_door.py --job ok11 --form-hash deadbeef extra"
  )
  $r = Invoke-Runner $evil
  Check 'every malformed or hostile READY line is skipped: the door is never started for any of them' { $r.Jobs.Count } '0'
  Check 'they are counted in the run line, which is ran-idle' { "$($r.Exit)/$($r.Last -match 'status=ran-idle')/$($r.Last -match "bad-lines=$($evil.Count)\b")" } '0/True/True'
  Check 'no canary file appeared (nothing in an id or a hash was interpreted)' { Test-Path -LiteralPath $canary } 'False'
  Check 'the hostile text is not echoed into the run line' { $r.Last -match 'New-Item|calc|canary' } 'False'
  $r = Invoke-Runner @((Ready 'a;b'), (Ready 'good1'), (Ready 'ok3' 'abc'), (Ready 'good2'))
  Check 'good lines around bad ones still run' { (($r.Jobs | ForEach-Object { $_[2] }) -join ',') + "/$($r.Last -match 'bad-lines=2')" } 'good1,good2/True'
  Check 'text that is not a READY line (HELD, a warning, a blank) is ignored without being counted as bad' { $r2 = Invoke-Runner @('HELD j1 (ExampleCo): cap-per-day', 'warning: something', '', (Ready 'j2')); "$($r2.Jobs.Count)/$($r2.Last -match 'bad-lines=0')" } '1/True'

  # ---- -Max
  $five = 1..5 | ForEach-Object { Ready "j$_" }
  Check 'the default is at most 3 door calls per run' { (Invoke-Runner $five).Jobs.Count } '3'
  Check '-Max 2 is honoured' { (Invoke-Runner $five -Extra @('-Max', '2')).Jobs.Count } '2'
  Check '-Max 1 is honoured' { (Invoke-Runner $five -Extra @('-Max', '1')).Jobs.Count } '1'
  Check '-Max 0 and -Max 11 are refused (range 1 to 10) and start nothing' { $a = Invoke-Runner $five -Extra @('-Max', '0'); $b = Invoke-Runner $five -Extra @('-Max', '11'); "$($a.Exit -ne 0)/$($b.Exit -ne 0)/$($a.Calls.Count)/$($b.Calls.Count)" } 'True/True/0/0'
  Check 'fewer lines than -Max: only those run' { (Invoke-Runner @((Ready 'j1')) -Extra @('-Max', '5')).Jobs.Count } '1'

  # ---- door answers: a refusal goes on, anything else stops, nothing is retried
  $r = Invoke-Runner $five -Exits 'refused,refused,ok'
  Check 'a plain refusal (exit 1, REFUSED) does not stop the loop: it counts as a try' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=ran .*tried=3 submitted=1 refused=2')" } '3/0/True'
  $r = Invoke-Runner $five -Exits 'ok,error,ok'
  Check 'a door exit 3 stops the loop at once: two calls, status failed cause=door-exit-3, runner exit 1' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=failed .*exit=1 .*cause=door-exit-3$')" } '2/1/True'
  $r = Invoke-Runner $five -Exits 'needs-human,ok,ok'
  Check 'NEEDS-HUMAN (exit 1 but not a refusal: a submit was started) stops the loop' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=failed .*cause=door-exit-1$')" } '1/1/True'
  $r = Invoke-Runner $five -Exits 'error'
  Check 'a failing job is called exactly once (no retry), and the next job is not tried either' { "$($r.Jobs.Count)/$((@($r.Jobs | Where-Object { $_[2] -eq 'j1' })).Count)" } '1/1'
  $r = Invoke-Runner $five -ReadyExit '3'
  Check 'a door that cannot list: status failed cause=ready-list-exit-3, exit 1, no job call' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=failed .*cause=ready-list-exit-3$')" } '0/1/True'
  $r = Invoke-Runner $five -Touch 'apply-off.txt'
  Check 'a kill switch turned on mid-run stops the loop after the call in flight (one call, status ran, stopped-by=apply-off)' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=ran .*stopped-by=apply-off')" } '1/0/True'

  # ---- dry run
  $r = Invoke-Runner $five -Extra @('-DryRun')
  Check 'dry run: exit 0, prints what it would run (3 lines, the default max), starts no door call but the list, writes no run.log line' { "$($r.Exit)/$((@($r.Out -split "`n" | Where-Object { $_ -match '^would run: ' })).Count)/$($r.Jobs.Count)/$($r.Calls.Count)/$($r.Lines.Count)" } '0/3/0/1/0'
  Check 'dry run: names the id and hash it would pass' { $r.Out -match '--job j1 --form-hash deadbeef12345678' } 'True'
  $r = Invoke-Runner @((Ready 'a;b'), (Ready 'j1')) -Extra @('-DryRun')
  Check 'dry run: a hostile line is not in the would-run list' { "$(@($r.Out -split "`n" | Where-Object { $_ -match '^would run: ' }).Count)/$($r.Out -match 'a;b')" } '1/False'

  # ---- the time budget: the run must end inside the task limit, and never starts a call it could not finish
  Check 'the defaults: 1500 s budget, 700 s per door call (above the door own 600 s submitter timeout), 120 s per snapshot' { ($src -match '\[int\]\$BudgetSeconds = 1500\b') -and ($src -match '\[int\]\$TimeoutSeconds = 700\b') -and ($src -match '\[int\]\$SnapshotTimeoutSeconds = 120\b') } 'True'
  # a call needs timeout + 60 s of budget left. Simulated: every door call (the list included) takes 50 s on the budget clock.
  $five = 1..5 | ForEach-Object { Ready "j$_" }
  $r = Invoke-Runner $five -Extra @('-BudgetSeconds', '160', '-TimeoutSeconds', '10', '-SimulatedCallSeconds', '50')
  Check 'budget 160, call limit 10 (needs 70), 50 s per call: the list and one job fit, the second job does not start: tried=1, stopped-by=budget, status ran, exit 0' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=ran .*tried=1 submitted=1 .*stopped-by=budget$')" } '1/0/True'
  $r = Invoke-Runner $five -Extra @('-BudgetSeconds', '200', '-TimeoutSeconds', '10', '-SimulatedCallSeconds', '50')
  Check 'budget 200: three calls would fit by count, the budget stops the third (tried=2) and says so' { "$($r.Jobs.Count)/$($r.Last -match 'tried=2 .*stopped-by=budget')" } '2/True'
  $r = Invoke-Runner $five -Extra @('-BudgetSeconds', '600', '-TimeoutSeconds', '10', '-SimulatedCallSeconds', '50')
  Check 'a budget that is large enough changes nothing: three calls (-Max), no stopped-by' { "$($r.Jobs.Count)/$($r.Last -match 'stopped-by')" } '3/False'
  $r = Invoke-Runner $five -Extra @('-BudgetSeconds', '100', '-TimeoutSeconds', '700')
  Check 'a budget below one call (budget < timeout + 60): failed cause=budget-below-one-call, exit 1, nothing started, one line' { "$($r.Calls.Count)/$($r.Exit)/$($r.Lines.Count)/$($r.Last -match 'status=failed .*cause=budget-below-one-call$')" } '0/1/1/True'
  Check '-BudgetSeconds below 60 is refused outright' { $a = Invoke-Runner $five -Extra @('-BudgetSeconds', '59'); "$($a.Exit -ne 0)/$($a.Calls.Count)" } 'True/0'
  $r = Invoke-Runner $five -Extra @('-BudgetSeconds', '160', '-TimeoutSeconds', '10', '-SimulatedCallSeconds', '50', '-DryRun')
  Check 'a dry run ignores the budget (it starts no call) and writes no start line' { "$($r.Exit)/$($r.Lines.Count)/$(@($r.Out -split "`n" | Where-Object { $_ -match '^would run: ' }).Count)" } '0/0/3'

  # ---- the snapshot hook: state/snapshotter.txt
  $r = Invoke-Runner @((Ready 'j1'))
  Check 'no snapshotter: exactly one WARN line per run, the start and end lines say snapshot=none, the door call is the old five arguments' { "$(@($r.Out -split '\r?\n' | Where-Object { $_ -eq $Warn }).Count)/$($r.Last -match ' snapshot=none')/$($r.Jobs[0].Count)" } '1/True/5'
  $r = Invoke-Runner @()
  Check 'no snapshotter and nothing ready: still the one WARN line' { @($r.Out -split '\r?\n' | Where-Object { $_ -eq $Warn }).Count } '1'
  $r = Invoke-Runner @((Ready 'j1'), (Ready 'j2')) -SnapCmd $SnapOk
  Check 'a snapshotter: no WARN, snapshot=hook on the start and end lines' { "$(@($r.Out -split "`n" | Where-Object { $_ -match 'snapshot-unverified' }).Count)/$($r.Starts[0] -match ' snapshot=hook$')/$($r.Last -match ' snapshot=hook')" } '0/True/True'
  Check 'the snapshotter is called once per job as <command> -- <job id>, quoted path with a space and all' { "$($r.SnapCalls.Count)/$($r.SnapCalls[0] -join ' ')/$($r.SnapCalls[1] -join ' ')" } '2/-- j1/-- j2'
  Check 'the door gets --snapshot <file> after the hash: seven arguments, the file inside the home' { $j = $r.Jobs[0]; "$($j.Count)/$($j[5])/$($j[6].StartsWith($r.Home))" } '7/--snapshot/True'
  Check 'the door saw the file, it held the snapshotter output, and the file is gone afterwards' { $l = $r.Snaps[0] -split '\|'; "$($l[1])/$($l[2] -match '^\{ ?"fields":\[\{ ?"label":"First name"')/$($r.Leftover.Count)" } 'True/True/0'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd ('"' + $snapStub + '" --label "two words"')
  Check 'arguments on the command line are kept apart (quotes honoured, no shell): <args> -- <job id>' { $r.SnapCalls[0] -join '|' } '--label|two words|--|j1'
  foreach ($case in @(@('fail', 'exit-2'), @('badjson', 'bad-json'), @('array', 'not-an-object'), @('nofields', 'no-fields'), @('twoobjects', 'bad-json'), @('big', 'too-big'))) {
    $r = Invoke-Runner @((Ready 'j1'), (Ready 'j2')) -SnapCmd $SnapOk -SnapModes $case[0]
    Check "snapshotter mode $($case[0]): both jobs are skipped, the door is never asked to submit (no --job call), failed cause=snapshot-$($case[1]), exit 1, no file left" { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match "status=failed .*snapshot-skipped=2 .*cause=snapshot-$($case[1])$")/$($r.Leftover.Count)" } '0/1/True/0'
  }
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $SnapOk -SnapModes 'hang' -Extra @('-SnapshotTimeoutSeconds', '3')
  Check 'a snapshotter that hangs is killed at its limit: the job is skipped, cause=snapshot-timeout' { "$($r.Jobs.Count)/$($r.Exit)/$($r.Last -match 'status=failed .*cause=snapshot-timeout$')" } '0/1/True'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd (Join-Path $Scratch 'no-such-hook.exe')
  Check 'a snapshotter that cannot start is a skip too (cause=snapshot-start-failed)' { "$($r.Jobs.Count)/$($r.Last -match 'cause=snapshot-start-failed$')" } '0/True'
  foreach ($empty in '', "  `n") {
    $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $empty
    Check "a snapshotter.txt that is present but empty is not 'not configured': the job is skipped (cause=snapshot-no-command), never submitted unverified [$($empty.Length)]" { "$($r.Jobs.Count)/$($r.Last -match 'cause=snapshot-no-command$')" } '0/True'
  }
  $r = Invoke-Runner @((Ready 'j1'), (Ready 'j2'), (Ready 'j3')) -SnapCmd $SnapOk -SnapModes 'fail,ok,ok'
  Check 'one failed snapshot skips that job only: the others go on (status ran, snapshot-skipped=1, two door calls with --snapshot)' { "$(($r.Jobs | ForEach-Object { $_[2] }) -join ',')/$($r.Last -match 'status=ran .*tried=2 .*snapshot-skipped=1')/$(@($r.Jobs | Where-Object { $_ -contains '--snapshot' }).Count)" } 'j2,j3/True/2'
  $r = Invoke-Runner @((Ready 'j1'), (Ready 'j2'), (Ready 'j3')) -SnapCmd $SnapOk -SnapModes 'fail' -Extra @('-Max', '2')
  Check 'skipped snapshots count toward -Max, so a broken hook cannot spin through the whole list' { $r.SnapCalls.Count } '2'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $SnapOk -Exits 'error'
  Check 'the temp snapshot file is removed even when the door fails (exit 3)' { "$($r.Exit)/$($r.Leftover.Count)/$(@($r.Snaps).Count)" } '1/0/1'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $SnapOk -Extra @('-DryRun')
  Check 'a dry run does not call the snapshotter and writes no file' { "$($r.SnapCalls.Count)/$($r.Leftover.Count)/$($r.Lines.Count)" } '0/0/0'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $SnapOk -Extra @('-BudgetSeconds', '160', '-TimeoutSeconds', '10', '-SnapshotTimeoutSeconds', '30')
  Check 'with a snapshotter a job needs timeout + snapshot limit + 60 s of budget (10 + 30 + 60 = 100): 160 is enough and the job runs' { $r.Jobs.Count } '1'
  $r = Invoke-Runner @((Ready 'j1')) -SnapCmd $SnapOk -Extra @('-BudgetSeconds', '99', '-TimeoutSeconds', '10', '-SnapshotTimeoutSeconds', '30')
  Check 'a budget of 99 is below one job: failed cause=budget-below-one-call, no snapshotter call' { "$($r.SnapCalls.Count)/$($r.Last -match 'cause=budget-below-one-call$')" } '0/True'
  Check 'the source starts the snapshotter with an argument list (no shell) and never joins a command string' { ($src -notmatch '(?i)Invoke-Expression|\biex\b|Start-Process|cmd\.exe') -and ($src -match 'snapshotter\.txt') } 'True'

  # ---- python missing, and the vocabulary
  $env:PATH = Split-Path -Parent $pwsh
  try {
    $h = New-TestScratch 'srh'; $Homes.Add($h)
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $h 'state')
    [IO.File]::WriteAllText((Join-Path $h 'state/submitter.txt'), 'python submitter.py')  # past the submitter gate, so python-not-found is what stops it
    $o = & $pwsh -NoProfile -NonInteractive -File $Script -HomeDir $h 2>&1 | Out-String; $code = $LASTEXITCODE
    $line = @(Get-Content -LiteralPath (Join-Path $h 'logs/run.log'))
  } finally { $env:PATH = $savedPath }
  Check 'no python on PATH: status failed cause=python-not-found, exit 1, one line' { "$code/$($line.Count)/$($line[0] -match 'status=failed .*cause=python-not-found$')" } '1/1/True'
  Check 'every status the runner wrote in every test is in the run.log vocabulary (plus its own start word, started)' {
    $bad = 0; foreach ($hh in $Homes) { $p = Join-Path $hh 'logs/run.log'; if (Test-Path -LiteralPath $p) { foreach ($l in Get-Content -LiteralPath $p) { $o2 = ConvertFrom-RunLine $l; if (-not $o2 -or $o2.status -notin ((Get-RunLogStatuses) + 'started') -or $o2.lane -ne 'submit-ready') { $bad++ } } } }; $bad } '0'
  Check 'the source writes only statuses of the fixed vocabulary' { $f = [regex]::Matches($src, "Stop-Run '([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique; @($f | Where-Object { $_ -notin (Get-RunLogStatuses) }).Count } '0'
}
finally {
  $env:PATH = $savedPath
  foreach ($v in 'STUB_READY', 'STUB_CALLS', 'STUB_EXITS', 'STUB_READY_EXIT', 'STUB_TOUCH', 'STUB_ORDER', 'STUB_RUNLOG', 'STUB_SNAPLOG', 'STUB_SNAP_CALLS', 'STUB_SNAP_MODES') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Remove-TestScratch $Scratch; foreach ($hh in $Homes) { Remove-TestScratch $hh }
}
Complete-Test
