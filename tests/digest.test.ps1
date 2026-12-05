#Requires -Version 7.0
# The daily digest: short, counts and reason words only, never an email or a URL, sent only with -Send.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/digest.ps1')

$tmp = New-TestScratch 'dig'
$state = Join-Path $tmp 'state'; $logs = Join-Path $tmp 'logs'; $null = New-Item -ItemType Directory -Path $state, $logs
$day = [datetime]::new(2026, 12, 4, 12, 0, 0, [DateTimeKind]::Utc)
$ev = { param($t, $a, $r, $b = $null) @{ time = $t; lane = 'x'; action = $a; result = $r; backend = $b } }
$events = @(
  (& $ev '2026-12-04T08:00:00Z' 'set-status:j1' 'submitted'), (& $ev '2026-12-04T08:05:00Z' 'set-status:j2' 'submitted'),
  (& $ev '2026-12-04T09:00:00Z' 'set-status:j1' 'confirmed'), (& $ev '2026-12-04T09:30:00Z' 'set-status:j3' 'replied'),
  (& $ev '2026-12-04T10:00:00Z' 'set-status:j4' 'failed: timeout'),
  (& $ev '2026-12-04T10:10:00Z' 'set-status:j5' 'needs-human: CAPTCHA at https://boards.example.com/jane?token=abc'),
  (& $ev '2026-12-04T10:20:00Z' 'set-status:j6' 'needs-human: unanswered question, contact jane@example.com'),
  (& $ev '2026-12-04T10:30:00Z' 'set-status:j7' 'needs-human: CAPTCHA at https://boards.example.com/jane?token=abc'),
  (& $ev '2026-12-03T23:59:00Z' 'set-status:j8' 'submitted'),
  (& $ev '2026-12-04T11:00:00Z' 'lane-run' 'ok' 'opencode'), (& $ev '2026-12-04T11:05:00Z' 'lane-run' 'failed: 429' 'opencode'))
$stats = @{ jobs = @{ 'needs-human' = 3; queued = 5 }; applications = @{}; events = 11 }
$ledger = { param([string[]]$a) if ($a[0] -eq 'events') { $events | ConvertTo-Json -AsArray -Depth 5 } else { $stats | ConvertTo-Json -Depth 5 } }
[IO.File]::WriteAllLines((Join-Path $logs 'run.log'), @(
  '2026-12-04T01:10:00+00:00 lane=discover status=ran brief=1 sha=a exit=0 dur=1.0s', '2026-12-04T02:10:00+00:00 lane=discover status=ran-idle brief=1 sha=a exit=0 dur=1.0s',
  '2026-12-04T03:10:00+00:00 lane=score status=failed brief=1 sha=a exit=1 dur=1.0s', '2026-12-03T03:10:00+00:00 lane=score status=ran brief=1 sha=a exit=0 dur=1.0s'))

$d = New-Digest -HomeDir $tmp -Ledger $ledger -Date $day
$text = $d.Lines -join "`n"
Check 'two submitted today (the 12-03 one is not counted)' { $text -match 'submitted: 2 ' } 'True'
Check 'one confirmed, one reply, one failure' { $text -match 'confirmed: 1\s+replies: 1\s+failed: 1' } 'True'
Check 'needs-human count comes from the ledger stats' { $text -match 'needs-human now: 3' } 'True'
Check 'needs-human reasons are grouped with a count' { $text -match 'x2' } 'True'
Check 'free-pool health counts backend events and failures' { $text -match 'opencode=2 \(1 failed\)' } 'True'
Check 'run.log status counts for today only' { $text -match 'runs today: failed=1 ran=1 ran-idle=1' } 'True'
Check 'NO email-looking string even though a fixture row has one' { $text -match '[A-Za-z0-9._-]+@[A-Za-z0-9.-]+' } 'False'
Check 'NO URL even though a fixture row has one' { $text -match '(?i)https?://|www\.' } 'False'
Check 'the digest is short' { $d.Lines.Count -le 12 } 'True'
Check 'the summary line is one line of counts' { $d.Summary } 'digest 2026-12-04: submitted 2, confirmed 1, needs-human 3, failed 1, replies 1'

Check 'Protect-DigestText removes a URL' { Protect-DigestText 'see https://x.example.com/a?b=1 now' } 'see [removed] now'
Check 'Protect-DigestText removes an email' { Protect-DigestText 'mail jane@example.com now' } 'mail [removed] now'
Check 'Protect-DigestText cuts a long reason' { (Protect-DigestText ('a' * 100)).Length } '63'

$down = New-Digest -HomeDir $tmp -Ledger { throw 'no python' } -Date $day
Check 'ledger failure: the digest says so and still reports run.log' { ($down.Lines -join "`n") -match 'ledger: unavailable' -and ($down.Lines -join "`n") -match 'runs today: failed=1' } 'True'

# script behaviour: writes the file, prints by default, sends only with -Send
$script = Join-Path $PSScriptRoot '../engine/digest.ps1'
$null = & pwsh -NoProfile -File $script -HomeDir $tmp -Date '2026-12-04T12:00:00Z' 2>&1
$file = Join-Path $state 'digest-2026-12-04.md'
Check 'the script writes state/digest-YYYY-MM-DD.md' { Test-Path -LiteralPath $file } 'True'
Check 'the file has no BOM and LF endings' { $b = [IO.File]::ReadAllBytes($file); -not ($b[0] -eq 0xEF) -and ((Get-Content -Raw $file) -notmatch "`r") } 'True'

$sent = [Collections.Generic.List[string]]::new()
$notify = { param($cmd, $sum) $sent.Add("$cmd => $sum") }
Set-Content (Join-Path $state 'notifier.txt') "# my phone`nntfy-send --topic jobs"
$r1 = Send-DigestSummary $tmp $d.Summary $notify
Check 'Send-DigestSummary hands the one line to the notifier command' { $sent.Count; } '1'
Check 'the notifier gets the command line and the summary' { $sent[0] } "ntfy-send --topic jobs => $($d.Summary)"
$sent.Clear()
$null = & pwsh -NoProfile -File $script -HomeDir $tmp -Date '2026-12-04T12:00:00Z' 2>&1
Check 'without -Send nothing is handed to any notifier (printed only)' { (& pwsh -NoProfile -File $script -HomeDir $tmp -Date '2026-12-04T12:00:00Z' 2>&1 | Out-String) -match 'not sent, use -Send' } 'True'
Remove-Item (Join-Path $state 'notifier.txt')
Check 'no notifier.txt: -Send says so and sends nothing' { Send-DigestSummary $tmp $d.Summary $notify } 'no notifier configured (state/notifier.txt)'
Check 'the notifier received nothing in that case' { $sent.Count } '0'

Remove-TestScratch $tmp
Complete-Test
