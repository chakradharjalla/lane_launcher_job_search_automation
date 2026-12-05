#Requires -Version 7.0
# The tick: a deterministic world fingerprint (new postings, application statuses, newest inbox classification, config mtimes), the one launch-or-skip
# decision, gate-awareness (all gated is idle, a kill switch outranks), the one log line, and the -TickOnly script that writes that line and starts nothing.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/tick.lib.ps1')

. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')   # state paths and the lane lock, used by the script tests below

$tmp = New-TestScratch 'tick'

# ---------------------------------------------------------------- fingerprint
$parts = [ordered]@{
  postings = @('j-2', 'j-1')
  statuses = @('j-1:queued', 'j-3:submitted')
  inbox    = @('m-9:interview')
  config   = @('preferences.yaml:100')
}
$a = Get-WorkFingerprint $parts
Check 'shape is 12 lowercase hex' { $a -match '^[0-9a-f]{12}$' } 'True'
Check 'same call twice: same fingerprint' { $a -eq (Get-WorkFingerprint $parts) } 'True'
Check 'rows reordered and keys reordered: same fingerprint' { $a -eq (Get-WorkFingerprint ([ordered]@{ config = @('preferences.yaml:100'); inbox = @('m-9:interview'); statuses = @('j-3:submitted', 'j-1:queued'); postings = @('j-1', 'j-2') })) } 'True'
Check 'nothing passed: still a stable fingerprint' { (Get-WorkFingerprint) -eq (Get-WorkFingerprint) } 'True'
$changes = @{
  'a new matching posting'            = [ordered]@{ postings = @('j-2', 'j-1', 'j-4'); statuses = $parts.statuses; inbox = $parts.inbox; config = $parts.config }
  'an application status change'      = [ordered]@{ postings = $parts.postings; statuses = @('j-1:filled', 'j-3:submitted'); inbox = $parts.inbox; config = $parts.config }
  'a new inbox classification'        = [ordered]@{ postings = $parts.postings; statuses = $parts.statuses; inbox = @('m-10:rejection'); config = $parts.config }
  'a config file touched'             = [ordered]@{ postings = $parts.postings; statuses = $parts.statuses; inbox = $parts.inbox; config = @('preferences.yaml:101') }
  'a posting closed'                  = [ordered]@{ postings = @('j-1'); statuses = $parts.statuses; inbox = $parts.inbox; config = $parts.config }
}
foreach ($name in $changes.Keys) { Check "fingerprint changes on $name" { $a -ne (Get-WorkFingerprint $changes[$name]) } 'True' }
Check 'a part that moves from one key to another is a change (same rows, different key)' { (Get-WorkFingerprint ([ordered]@{ x = @('r') })) -ne (Get-WorkFingerprint ([ordered]@{ y = @('r') })) } 'True'
Check 'objects as rows: property order does not matter, a value change does' { $p1 = Get-WorkFingerprint ([ordered]@{ s = @([pscustomobject]@{ id = 1; st = 'a' }) }); $p2 = Get-WorkFingerprint ([ordered]@{ s = @([pscustomobject]@{ st = 'a'; id = 1 }) }); $p3 = Get-WorkFingerprint ([ordered]@{ s = @([pscustomobject]@{ id = 1; st = 'b' }) }); "$($p1 -eq $p2)/$($p1 -ne $p3)" } 'True/True'
Check 'a scalar part works like a one-row list' { (Get-WorkFingerprint ([ordered]@{ head = 'abc' })) -eq (Get-WorkFingerprint ([ordered]@{ head = @('abc') })) } 'True'

Check 'known: a part with rows' { Test-FingerprintKnown $parts } 'True'
Check 'known: a non-empty string part' { Test-FingerprintKnown ([ordered]@{ a = 'x' }) } 'True'
Check 'unknown: nothing read' { Test-FingerprintKnown } 'False'
Check 'unknown: only empty parts' { Test-FingerprintKnown ([ordered]@{ a = @(); b = $null; c = '  ' }) } 'False'

# ---------------------------------------------------------------- backoff
Check 'backoff: level 0 no wait, 1 is 10, 2 is 20, 3 is 40, 9 stays 40' { (0, 1, 2, 3, 9 | ForEach-Object { Get-TickBackoffMinutes $_ }) -join ',' } '0,10,20,40,40'
Check 'idle raises the level' { Get-NextBackoffLevel -Level 1 -Outcome 'idle' } '2'
Check 'failed raises the level' { Get-NextBackoffLevel -Level 2 -Outcome 'failed' } '3'
Check 'the level caps at 3' { Get-NextBackoffLevel -Level 3 -Outcome 'idle' } '3'
Check 'a changed fingerprint resets it' { Get-NextBackoffLevel -Level 3 -FingerprintChanged $true -Outcome 'idle' } '0'
Check 'a work run resets it' { Get-NextBackoffLevel -Level 2 -Outcome 'work' } '0'

# ---------------------------------------------------------------- decision
Check 'changed + workable: launch, reason, Changed flag' { $d = Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3; "$($d.Decision)/$($d.Reason)/$($d.Changed)" } 'launch/fingerprint changed/True'
Check 'unchanged: skipped-nochange, not Changed' { $d = Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount 2 -LastOutcome 'work'; "$($d.Decision)/$($d.Changed)" } 'skipped-nochange/False'
Check 'unknown workable count + changed: launch' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount -1).Decision } 'launch'
Check 'unknown workable count + unchanged: skipped-nochange' { (Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount -1).Decision } 'skipped-nochange'
Check 'unknown fingerprint: launch, and the reason says unknown (unsure is not idle)' { $d = Get-LaneTickDecision -Fingerprint '' -LastFingerprint 'f1' -FingerprintKnown $false -WorkableCount -1; "$($d.Decision)/$($d.Reason -match 'unknown')" } 'launch/True'
# gate-awareness
Check 'gates: changed but every candidate gated or done (workable 0): skipped-idle, Changed still true, reason names the gate' { $d = Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 0; "$($d.Decision)/$($d.Changed)/$($d.Reason -match 'gated')" } 'skipped-idle/True/True'
Check 'gates: all gated outranks backoff (idle is the stronger word)' { (Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount 0 -BackoffLevel 3 -MinutesSinceLastRun 1).Decision } 'skipped-idle'
Check 'gates: an unproven count (-1) is never idle, even when everything looks quiet' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount -1).Decision } 'launch'
Check 'gates: a kill switch is named in the reason' { $d = Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3 -KillSwitch 'engine-off'; "$($d.Decision)/$($d.Reason)" } 'skipped-killswitch/kill switch engine-off is on'
Check 'gates: a kill switch outranks a running session and low RAM' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -Running $true -FreeMb 10 -KillSwitch 'apply-pause').Decision } 'skipped-killswitch'
# rig and lane guards
Check 'already running: skipped-running' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3 -Running $true).Decision } 'skipped-running'
Check 'RAM under the 800 MB default floor: skipped-lowram' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3 -FreeMb 799).Decision } 'skipped-lowram'
Check 'RAM exactly at the floor: launch' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3 -FreeMb 800).Decision } 'launch'
Check 'running outranks low RAM' { (Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 3 -Running $true -FreeMb 100).Decision } 'skipped-running'
# backoff
Check 'idle 3 min ago, 10 min wait: skipped-backoff, minutes and outcome reported' { $d = Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount 2 -BackoffLevel 1 -MinutesSinceLastRun 3 -LastOutcome 'idle'; "$($d.Decision)/$($d.BackoffMinutes)/$($d.Reason -match 'idle')" } 'skipped-backoff/10/True'
Check 'idle 11 min ago: skipped-nochange, not backoff' { (Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount 2 -BackoffLevel 1 -MinutesSinceLastRun 11 -LastOutcome 'idle').Decision } 'skipped-nochange'
Check 'changed while backing off: launch now, level resets' { $d = Get-LaneTickDecision -Fingerprint 'f2' -LastFingerprint 'f1' -WorkableCount 2 -BackoffLevel 3 -MinutesSinceLastRun 1 -LastOutcome 'failed'; "$($d.Decision)/$($d.BackoffLevel)" } 'launch/0'

# ---------------------------------------------------------------- the log line
$d = Get-LaneTickDecision -Fingerprint 'abcd1234ef56' -LastFingerprint 'ffffffffffff' -WorkableCount 4
$line = Format-LaneTickLine -Lane 'discover' -Result $d -Fingerprint 'abcd1234ef56' -WorkableCount 4 -WhenUtc '2026-01-02T23:40:00Z'
Check 'line: stamp, lane, fp, changed, workable, decision in key=value form' { $line } '2026-01-02T23:40:00Z lane=discover fp=abcd1234ef56 changed=yes workable=4 decision=launch reason=fingerprint changed'
Check 'line: unknown fingerprint and unproven workable print unknown' { $u = Format-LaneTickLine -Lane 'score' -Result $d -Fingerprint '' -FingerprintKnown $false -WorkableCount -1 -WhenUtc 'x'; ($u -match ' fp=unknown ') -and ($u -match ' workable=unknown ') } 'True'
Check 'line: a skip is one line with a one-space reason' { $i = Get-LaneTickDecision -Fingerprint 'f1' -LastFingerprint 'f1' -WorkableCount 0; $l = Format-LaneTickLine -Lane 'verify' -Result $i -Fingerprint 'f1' -WorkableCount 0 -WhenUtc 'x'; ($l -notmatch "`n") -and ($l -match ' decision=skipped-idle reason=every candidate') } 'True'

# ---------------------------------------------------------------- tick state (written by the launcher after a real run)
$sd = Join-Path $tmp 'state'
Check 'no state file: no previous run' { $s = Read-TickState $sd 'discover'; "$($s.Exists)/$($s.Fingerprint)/$($s.BackoffLevel)" } 'False//0'
Write-TickState $sd 'discover' 'abc' 'idle' 2 ([datetime]::UtcNow.AddMinutes(-3))
Check 'state round-trips; minutes since the run are computed' { $s = Read-TickState $sd 'discover'; "$($s.Fingerprint)/$($s.Outcome)/$($s.BackoffLevel)/$([math]::Round($s.MinutesSinceLastRun))" } 'abc/idle/2/3'
Set-Content -LiteralPath (Get-TickStatePath $sd 'score') -Value 'not json'
Check 'an unreadable state reads as no previous run' { (Read-TickState $sd 'score').Exists } 'False'

# ---------------------------------------------------------------- tick.ps1 -TickOnly: one line per lane, nothing started
$tick = (Resolve-Path (Join-Path $PSScriptRoot '../engine/tick.ps1')).Path
$h = Join-Path $tmp 'home'; $null = New-Item -ItemType Directory -Path (Join-Path $h 'profile') -Force
Set-Content -LiteralPath (Join-Path (Join-Path $h 'profile') 'preferences.yaml') -Value 'x: 1'
$ledger = {
  param([string[]]$LedgerArgs)
  switch ($LedgerArgs[0]) {
    'list-jobs' { '[{"id":"j-1"},{"id":"j-2"}]' }
    'stats' { '{"jobs":{"discovered":2,"queued":1},"applications":{"submitted":1}}' }
    'events' { '[{"id":4,"time":"2026-01-01T00:00:00Z","lane":"followup","action":"classify:m-9","result":"interview"}]' }
  }
}
$out = @(& $tick -TickOnly -Lanes 'discover,score' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Check 'tick: exit code 0' { $LASTEXITCODE } '0'
Check 'tick: one line per lane, printed' { $out.Count } '2'
Check 'tick: no previous run and a known world is a launch decision with a real fingerprint' { $out[0] -match ' lane=discover fp=[0-9a-f]{12} changed=yes workable=unknown decision=launch ' } 'True'
Check 'tick: the lines are in logs/ticks.log' { @(Get-Content -LiteralPath (Join-Path (Join-Path $h 'logs') 'ticks.log')).Count } '2'
Check 'tick: no run.log line, no lock file left, no handover or application written' { $x = @(Get-ChildItem -LiteralPath $h -Recurse -File | ForEach-Object { $_.Name } | Where-Object { $_ -in 'run.log', 'applications.log' -or $_ -like '*.lock' -or $_ -like '*.md' -and $_ -ne 'resume.md' }); $x.Count } '0'
$fp = ($out[0] -split ' ' | Where-Object { $_ -like 'fp=*' }).Substring(3)
Write-TickState (Get-LaneStateDir $h) 'discover' $fp 'work' 0 ([datetime]::UtcNow)
$out2 = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Check 'tick: world unchanged since the last run is skipped-nochange' { $out2[0] -match ' changed=no .* decision=skipped-nochange ' } 'True'
Set-Content -LiteralPath (Join-Path (Join-Path $h 'profile') 'preferences.yaml') -Value 'x: 2'
(Get-Item -LiteralPath (Join-Path (Join-Path $h 'profile') 'preferences.yaml')).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(1)
$out3 = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Check 'tick: a touched config file is a change, so launch' { $out3[0] -match ' changed=yes .* decision=launch ' } 'True'
$out4 = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger { param($a) throw 'ledger down' })
Check 'tick: an unreadable ledger leaves the fingerprint unknown and decides launch' { $out4[0] -match ' fp=unknown .* decision=launch reason=fingerprint unknown' } 'True'
$null = New-Item -ItemType Directory -Force -Path (Get-LaneStateDir $h)
Set-Content -LiteralPath (Join-Path (Get-LaneStateDir $h) 'score-pause.txt') -Value 'paused'
$out5 = @(& $tick -TickOnly -Lanes 'discover,score' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Check 'tick: a lane pause stops that lane only' { "$($out5[0] -match 'decision=launch')/$($out5[1] -match 'decision=skipped-killswitch reason=kill switch score-pause')" } 'True/True'
Set-Content -LiteralPath (Join-Path (Get-LaneStateDir $h) 'engine-off.txt') -Value 'off'
$out6 = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Check 'tick: engine-off stops every lane' { $out6[0] -match 'decision=skipped-killswitch reason=kill switch engine-off' } 'True'
Remove-Item -LiteralPath (Join-Path (Get-LaneStateDir $h) 'engine-off.txt')
$held = Open-LaneLock (Get-LaneLockPath 'discover' (Get-LaneStateDir $h))
$out7 = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 0 -PaceMs 0 -FetchLedger $ledger)
Close-LaneLock $held (Get-LaneLockPath 'discover' (Get-LaneStateDir $h))
Check 'tick: a lane whose lock is held reads skipped-running, and the probe leaves that lock alone' { $out7[0] -match 'decision=skipped-running' } 'True'
Check 'tick: low RAM is skipped-lowram' { $o = @(& $tick -TickOnly -Lanes 'discover' -HomeDir $h -RamFloorMb 99999999 -PaceMs 0 -FetchLedger $ledger); $o[0] -match 'decision=skipped-lowram' } 'True'
Check 'tick: a lane name that does not exist is refused' { try { & $tick -TickOnly -Lanes 'nope' -HomeDir $h -FetchLedger $ledger; 'no throw' } catch { $_.Exception.Message -match 'unknown lane' } } 'True'

Remove-TestScratch $tmp
Complete-Test
