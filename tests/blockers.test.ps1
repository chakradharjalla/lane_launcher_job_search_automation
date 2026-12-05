#Requires -Version 7.0
# needs-human digest: template, dedupe (a blocker is never queued or notified twice), short privacy-safe notifier messages, fail closed on a rate limit.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$script = Join-Path $PSScriptRoot '../engine/blockers.ps1'
. Import-UnderTest $script

# ---- pure helpers
Check 'Get-BlockerKey is sha256 of the lower-cased source|title (known answer)' { Get-BlockerKey 'job:j1' 'ExampleCo captcha' } '672eebf63c0320ebd624bbf230df02d3cba2046ed782f10c4fa8d0a95b3da543'
Check 'Get-BlockerKey ignores case' { (Get-BlockerKey 'JOB:J1' 'EXAMPLECO CAPTCHA') -eq (Get-BlockerKey 'job:j1' 'ExampleCo captcha') } True
Check 'Get-BlockerKey differs when the title differs' { (Get-BlockerKey 'job:j1' 'a') -ne (Get-BlockerKey 'job:j1' 'b') } True

Check 'Hide-Secret hides a GitLab token' { Hide-Secret ('x glpat' + '-abcdefghijklmnop y') } 'x [redacted] y'
Check 'Hide-Secret hides a GitHub token' { Hide-Secret ('x ghp' + '_abcdefghijklmnopqrstuvwxyz0123456789 y') } 'x [redacted] y'
Check 'Hide-Secret hides an sk- key' { Hide-Secret ('key sk' + '-abcdefghijklmnop') } 'key [redacted]'
Check 'Hide-Secret hides an email address' { Hide-Secret 'mail jane@example.com now' } 'mail [redacted] now'
Check 'Hide-Secret hides a link' { Hide-Secret 'see https://example.com/confirm/abc now' } 'see [redacted] now'
Check 'Hide-Secret cuts a long line to 200 characters plus ...' { (Hide-Secret ('word ' * 60)).Length } 203

Check 'category: captcha' { Get-BlockerCategory 'CAPTCHA at the form' } 'CAPTCHA'
Check 'category: 2fa' { Get-BlockerCategory 'needs SMS code (2FA)' } '2FA'
Check 'category: unanswered question' { Get-BlockerCategory 'blocked: needs-answer salary expectation' } 'unanswered question'
Check 'category: anything else' { Get-BlockerCategory 'form hash changed' } 'review'

$job = [pscustomobject]@{ id = 'j1'; company = 'ExampleCo'; title = 'Engineer'; url = 'https://example.com/jobs/1'; site = 'greenhouse'; score = 82; status = 'needs-human'; first_seen = '2026-01-01T00:00:00Z'; needs_human_reason = 'CAPTCHA at the form' }
$key = Get-BlockerKey "job:$($job.id)" "$($job.company) $($job.needs_human_reason)"
$note = New-BlockerNote $key $job
Check 'note carries the dedupe marker' { $note -match "<!-- blocker-key:$key -->" } True
Check 'note has BLOCKER, EVIDENCE, OPTIONS, RECOMMENDATION and FLIP lines' { @('BLOCKER:', 'EVIDENCE:', 'OPTIONS:', 'RECOMMENDATION:', 'FLIP CONDITION:' | Where-Object { $note -notmatch [regex]::Escape($_) }).Count } 0
Check 'note offers at least two options' { @([regex]::Matches($note, '(?m)^- \([A-Z]\) ')).Count -ge 2 } True
Check 'note names the ledger command for the job id' { $note -match 'set-status j1 ' } True
Check 'a CAPTCHA recommendation points at the jobpilot browser' { $note -match 'jobpilot browser' } True

# ---- fetching and failing closed
Check 'fetcher JSON array is parsed' { @(Get-NeedsHumanJobs { '[{"id":"a"},{"id":"b"}]' }).Count } 2
Check 'an empty array is an empty queue' { @(Get-NeedsHumanJobs { '[]' }).Count } 0
Check 'a single object output still yields one job' { @(Get-NeedsHumanJobs { '[{"id":"a"}]' }).Count } 1
Check 'garbage output is an error, not an empty queue' { try { Get-NeedsHumanJobs { 'not json' } | Out-Null; 'accepted' } catch { 'refused' } } 'refused'
Check 'a 429 style error is named rate-limited' { try { Get-NeedsHumanJobs { throw 'HTTP 429 Too Many Requests' } | Out-Null } catch { $_.Exception.Message -like 'rate-limited*' } } True
Check 'rate limit wording is caught too' { try { Get-NeedsHumanJobs { throw 'You hit the rate limit' } | Out-Null } catch { $_.Exception.Message -like 'rate-limited*' } } True
Check 'another error keeps its text' { try { Get-NeedsHumanJobs { throw 'ledger exploded' } | Out-Null } catch { $_.Exception.Message -match 'ledger exploded' } } True
$ledger = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/tools/ledger.py'))
Check 'the default fetcher asks the ledger for needs-human jobs' { (Get-LedgerListArgs '/h') -join ' ' } "$ledger --home /h list-jobs --status needs-human"

# ---- the whole script against a scratch home, in process
function New-Job([string]$Id, [string]$Company, [string]$Reason) { [pscustomobject]@{ id = $Id; company = $Company; title = 'Engineer'; url = "https://example.com/j/$Id"; site = 'greenhouse'; score = 80; status = 'needs-human'; first_seen = '2026-01-01T00:00:00Z'; needs_human_reason = $Reason } }
function Invoke-Run($Home1, [scriptblock]$Fetcher, [scriptblock]$Notifier) { $null = (& $script -HomeDir $Home1 -Fetcher $Fetcher -Notifier $Notifier 2>&1 | Out-String); $LASTEXITCODE }
$h = New-TestScratch 'bl'
try {
  $st = Join-Path $h 'state'; $null = New-Item -ItemType Directory -Force -Path $st
  $md = Join-Path $st 'needs-human.md'; $runlog = Join-Path $h 'logs/run.log'
  $calls = [Collections.Generic.List[string]]::new()
  $notifier = { param($Command, $Message) $calls.Add("$Command => $Message") }.GetNewClosure()
  $q1 = @((New-Job 'j1' 'ExampleCo' 'CAPTCHA at the form'), (New-Job 'j1' 'ExampleCo' 'CAPTCHA at the form'), (New-Job 'j2' 'BetaCorp' 'needs-answer: salary jane@example.com'))
  $f1 = { ConvertTo-Json -InputObject $q1 -Depth 4 }.GetNewClosure()

  Check 'no notifier.txt: the run succeeds' { Invoke-Run $h $f1 $notifier } 0
  Check 'no notifier.txt: nothing is sent' { $calls.Count } 0
  Check 'needs-human.md is written' { Test-Path -LiteralPath $md } True
  Check 'the duplicate row is listed once' { @([regex]::Matches((Get-Content -Raw -LiteralPath $md), 'blocker-key:')).Count } 2
  Check 'each item shows its company' { $t = Get-Content -Raw -LiteralPath $md; ($t -match 'ExampleCo') -and ($t -match 'BetaCorp') } True
  Check 'secrets in a reason are hidden in the file' { (Get-Content -Raw -LiteralPath $md) -match 'jane@example\.com' } False
  Check 'the run is logged as ran with counts' { (Get-Content -LiteralPath $runlog | Select-Object -Last 1) -match 'lane=blockers status=ran open=2 new=2' } True

  Set-Content -LiteralPath (Join-Path $st 'notifier.txt') -Value "# hook`nntfy-send --topic demo"
  $calls.Clear()
  Check 'with notifier.txt the run still succeeds' { Invoke-Run $h $f1 $notifier } 0
  Check 'earlier blockers were already marked seen: nothing new to send' { $calls.Count } 0
  $q1 += (New-Job 'j3' 'GammaInc' 'form hash changed')
  $f2 = { ConvertTo-Json -InputObject $q1 -Depth 4 }.GetNewClosure()
  Check 'a new blocker is sent once' { [void](Invoke-Run $h $f2 $notifier); $calls.Count } 1
  Check 'the hook command comes from notifier.txt' { $calls[0] -like 'ntfy-send --topic demo =>*' } True
  Check 'the message says how many are new and open' { $calls[0] -match '1 new, 3 open' } True
  Check 'the message carries no link, address or reason text' { $m = ($calls[0] -split ' => ', 2)[1]; ($m -notmatch 'http') -and ($m -notmatch '@') -and ($m -notmatch 'jane') -and ($m.Length -le 200) } True
  Check 'the same queue again sends nothing more' { [void](Invoke-Run $h $f2 $notifier); $calls.Count } 1
  Check 'a job that left the queue drops out of the file' { $q1 = @($q1[2]); $f3 = { ConvertTo-Json -InputObject $q1 -Depth 4 }.GetNewClosure(); [void](Invoke-Run $h $f3 $notifier); $t = Get-Content -Raw -LiteralPath $md; ($t -notmatch 'ExampleCo') -and ($t -match 'BetaCorp') } True

  # a notifier that fails: not marked seen, retried next run, logged
  $q4 = @((New-Job 'j9' 'DeltaLLC' 'CAPTCHA')); $f4 = { ConvertTo-Json -InputObject $q4 -Depth 4 }.GetNewClosure()
  $bad = { param($c, $m) throw 'down' }
  Check 'a failing notifier does not fail the run' { Invoke-Run $h $f4 $bad } 0
  Check 'a failing notifier is logged' { (Get-Content -LiteralPath $runlog | Select-Object -Last 1) -match 'notify=failed' } True
  $calls.Clear()
  Check 'the unsent blocker is retried on the next run' { [void](Invoke-Run $h $f4 $notifier); $calls.Count } 1

  # fail closed
  Set-Content -LiteralPath $md -Value 'PREVIOUS CONTENT'
  $calls.Clear()
  $rate = { throw 'glab: 429 Too Many Requests' }
  Check 'a rate limit exits 1' { Invoke-Run $h $rate $notifier } 1
  Check 'a rate limit leaves the file untouched' { (Get-Content -Raw -LiteralPath $md).Trim() } 'PREVIOUS CONTENT'
  Check 'a rate limit sends nothing' { $calls.Count } 0
  Check 'a rate limit is logged as failed with its cause' { (Get-Content -LiteralPath $runlog | Select-Object -Last 1) -match 'status=failed cause=rate-limited' } True

  # empty queue
  Check 'an empty queue exits 0' { Invoke-Run $h { '[]' } $notifier } 0
  Check 'an empty queue is logged ran-idle' { (Get-Content -LiteralPath $runlog | Select-Object -Last 1) -match 'status=ran-idle open=0' } True
  Check 'an empty queue says nothing is waiting' { (Get-Content -Raw -LiteralPath $md) -match 'Nothing is waiting' } True
} finally { Remove-TestScratch $h }

Check 'the script makes no network call of its own' { @(Select-String -LiteralPath $script -Pattern 'Invoke-WebRequest|Invoke-RestMethod|\bcurl\b|\bwget\b|Net\.Http|WebClient').Count } 0
Complete-Test
