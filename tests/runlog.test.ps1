#Requires -Version 7.0
# run.log: one line per run, a closed status vocabulary, never retried, and the failure-note text.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/runlog.lib.ps1')

$tmp = New-TestScratch 'runlog'
$log = Join-Path (Join-Path $tmp 'logs') 'run.log'   # the logs folder does not exist yet

Check 'the vocabulary is exactly the 14 agreed words (started is the autopilot runner word)' { (Get-RunLogStatuses) -join ',' } 'ran,ran-idle,failed,skipped-nobrief,skipped-standdown,skipped-unchanged,skipped-daycap,skipped-lowram,skipped-lowdisk,skipped-lockheld,skipped-killswitch,skipped-nowork,dryrun,started'
$l1 = Write-RunLine $log 'discover' 'ran' 'b1' 'abc123' 0 61.25 'ok' ' turns=5 usd_equiv=0'
Check 'a ran line has every field in order, cause last' { $l1 -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d lane=discover status=ran brief=b1 sha=abc123 exit=0 dur=61\.3s turns=5 usd_equiv=0 cause=ok$' } 'True'
Check 'the log folder is created and the line is in the file' { (Get-Content -LiteralPath $log) -contains $l1 } 'True'
$l2 = Write-RunLine $log 'score' 'skipped-lowram' -Cause 'ram-612-mb'
Check 'a skip carries its real cause and dashes for the rest' { $l2 -match ' lane=score status=skipped-lowram brief=- sha=- exit=- dur=- cause=ram-612-mb$' } 'True'
Check 'two writes make two lines, appended' { @(Get-Content -LiteralPath $log).Count } '2'
Check 'a status outside the vocabulary throws and writes nothing' { try { Write-RunLine $log 'score' 'skipped-census' } catch { }; @(Get-Content -LiteralPath $log).Count } '2'
Check 'every word in the vocabulary is accepted' { $n = 0; foreach ($s in Get-RunLogStatuses) { $null = Write-RunLine (Join-Path $tmp 'all.log') 'x' $s; $n++ }; "$n/$(@(Get-Content -LiteralPath (Join-Path $tmp 'all.log')).Count)" } '14/14'
Check 'the file is UTF-8 without BOM and ends in LF' { $b = [IO.File]::ReadAllBytes($log); "$($b[0] -ne 0xEF)/$($b[-1] -eq 10)" } 'True/True'
Check 'a log that cannot be written warns once, returns the line and does not retry' {
  $bad = Join-Path $tmp 'a-file'; Set-Content -LiteralPath $bad -Value 'x'
  $w = $null; $r = Write-RunLine (Join-Path $bad 'run.log') 'x' 'failed' -WarningVariable w -WarningAction SilentlyContinue
  "$([bool]$r)/$(@($w).Count)" } 'True/1'

$o = ConvertFrom-RunLine $l1
Check 'ConvertFrom-RunLine reads the keys' { "$($o.lane)/$($o.status)/$($o.exit)/$($o.cause)/$($o.turns)" } 'discover/ran/0/ok/5'
Check 'ConvertFrom-RunLine gives null for a line with no timestamp' { $null -eq (ConvertFrom-RunLine 'garbage') } 'True'

# ---- failure note
Check 'redaction: a key-shaped token is removed' { (ConvertTo-SafeQuote 'failed with api_key=abc123secret here') -notmatch 'abc123secret' } 'True'
Check 'redaction: an sk- key is removed' { (ConvertTo-SafeQuote ('sk' + '-abcdefghijklmnop0123')) -match 'redacted' } 'True'
Check 'redaction: an @ mention becomes (at)' { ConvertTo-SafeQuote 'mail jane@example.com' } '> mail jane(at)example.com'
Check 'redaction: newlines become one line and long text is cut' { $q = ConvertTo-SafeQuote ("a`nb" + ('z ' * 400)); "$($q -notmatch "`n")/$($q.EndsWith('...'))" } 'True/True'
$note = Format-FailureNote 'apply-run' 1 'timeout' 'b1' 'abc123' 1200 @('last line one', 'token=SECRETVALUE')
Check 'the note names lane, exit code, cause, brief, sha and seconds' { ($note -match 'lane apply-run, exit code 1 \(timeout\)') -and ($note -match 'Brief b1, prompt sha abc123, ran 1,?200 s') } 'True'
Check 'the note says it is not retried' { $note -match 'not retried' } 'True'
Check 'the tail is quoted and redacted' { ($note -match '> last line one') -and ($note -notmatch 'SECRETVALUE') } 'True'

Remove-TestScratch $tmp
Complete-Test
