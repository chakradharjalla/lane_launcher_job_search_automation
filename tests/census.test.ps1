#Requires -Version 7.0
# Startup census: a compact per-lane delta since the last successful run; the watermark survives failed runs and moves only when the caller says so;
# a rate-limit error from the ledger fetcher stops the launch and returns the partial result.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/census.lib.ps1')

$tmp = New-TestScratch 'census'
$state = Join-Path $tmp 'state'; $null = New-Item -ItemType Directory -Path $state
function Utc([string]$s) { [datetimeoffset]::Parse($s, [cultureinfo]::InvariantCulture).UtcDateTime }

# ---- watermark: missing means first window; it moves only when written
$wm0 = Read-CensusWatermark $state 'discover'
Check 'missing watermark: Exists false, WatermarkUtc null' { "$($wm0.Exists)/$($null -eq $wm0.WatermarkUtc)" } 'False/True'
Check 'the watermark file is per lane, in the state folder' { Get-CensusWatermarkPath $state 'score' } (Join-Path $state 'census-watermark-score.json')
$t1 = Utc '2026-01-20T10:00:00Z'
$p = Write-CensusWatermark $state 'discover' $t1 'run-1'
Check 'Write-CensusWatermark returns the path of a real file' { Test-Path -LiteralPath $p } 'True'
Check 'watermark round-trips' { (Read-CensusWatermark $state 'discover').WatermarkUtc.ToString('o') } $t1.ToString('o')
Check 'another lane has its own watermark' { (Read-CensusWatermark $state 'score').Exists } 'False'
Check 'a state folder that does not exist yet is created on write' { $q = Write-CensusWatermark (Join-Path $tmp 'fresh') 'x' $t1; Test-Path -LiteralPath $q } 'True'

# ---- event kinds
$events = @(
  [pscustomobject]@{ id = 1; time = '2026-01-20T10:00:00Z'; lane = 'discover'; action = 'add-job:j-0'; result = 'boundary event, already reported' },
  [pscustomobject]@{ id = 2; time = '2026-01-20T11:00:00Z'; lane = 'discover'; action = 'add-job:j-1'; result = 'ExampleCo Senior Engineer' },
  [pscustomobject]@{ id = 3; time = '2026-01-20T11:30:00Z'; lane = 'discover'; action = 'discovered:j-2'; result = 'OtherCo Engineer' },
  [pscustomobject]@{ id = 4; time = '2026-01-20T12:00:00Z'; lane = $null; action = 'set-status:j-1'; result = 'scored' },
  [pscustomobject]@{ id = 5; time = '2026-01-20T12:05:00Z'; lane = $null; action = 'set-status:j-2'; result = 'needs-human: CAPTCHA' },
  [pscustomobject]@{ id = 6; time = '2026-01-20T13:00:00Z'; lane = 'followup'; action = 'classify:m-9'; result = 'interview' },
  [pscustomobject]@{ id = 7; time = '2026-01-20T14:00:00Z'; lane = 'followup'; action = 'gate:autoSubmit'; result = 'enabled false' },
  [pscustomobject]@{ id = 8; time = '2026-01-20T14:30:00Z'; lane = 'apply-run'; action = 'fill'; result = 'ok' })
$rows = Get-CensusEventRows $events $t1
Check 'new postings: both spellings, the boundary event dropped' { ($rows.NewPostings | ForEach-Object { $_.JobId }) -join ',' } 'j-1,j-2'
Check 'status changes carry the status' { ($rows.StatusChanges | ForEach-Object { "$($_.JobId)=$($_.Status)" }) -join ',' } 'j-1=scored,j-2=needs-human'
Check 'a status reason is split from the status' { $rows.StatusChanges[1].Reason } 'CAPTCHA'
Check 'mailbox classification' { "$($rows.Mailbox[0].MessageId)/$($rows.Mailbox[0].Class)" } 'm-9/interview'
Check 'gate event' { $rows.GateEvents[0].Gate } 'autoSubmit'
Check 'an event of no census kind is ignored' { @($rows.NewPostings).Count + @($rows.StatusChanges).Count + @($rows.Mailbox).Count + @($rows.GateEvents).Count } '6'
Check 'no watermark: every event counts, including the oldest' { @((Get-CensusEventRows $events $null).NewPostings).Count } '3'
Check 'no events at all: empty rows, no throw' { @((Get-CensusEventRows @() $null).NewPostings).Count } '0'

# ---- gates summary
$gates = Join-Path $tmp 'gates.json'
Set-Content -LiteralPath $gates -Value '{"version":1,"updated":"2026-01-20","autoSubmit":{"enabled":false,"source":"s"},"excludedSites":[{"site":"a","source":"s"}],"excludedCompanies":[{"company":"ExampleCo","source":"s"},{"company":"B","source":"s"}],"gatedQuestions":[{"category":"work-authorization","source":"s"}],"frozenItems":[],"sequencing":[]}'
$gs = Get-CensusGatesSummary $gates $t1
Check 'gates: excluded counts sites and companies, one gated question, auto-submit off' { "$($gs.Excluded)/$($gs.GatedQuestions)/$($gs.Frozen)/$($gs.AutoSubmit)" } '3/1/0/off'
Check 'gates: updated on or after the watermark day is a change' { $gs.ChangedSinceWatermark } 'True'
Check 'gates: updated before the watermark day is no change' { (Get-CensusGatesSummary $gates (Utc '2026-02-01T00:00:00Z')).ChangedSinceWatermark } 'False'
Check 'gates: a missing file is reported, not thrown' { (Get-CensusGatesSummary (Join-Path $tmp 'nope.json')).Error } 'missing'
Set-Content -LiteralPath $gates -Value 'not json'
Check 'gates: unreadable file carries the error' { [bool](Get-CensusGatesSummary $gates).Error } 'True'
Set-Content -LiteralPath $gates -Value '{"version":1,"updated":"2026-01-20","autoSubmit":{"enabled":true,"source":"s"}}'
Check 'gates: auto-submit on is shown; missing lists count 0' { $g = Get-CensusGatesSummary $gates; "$($g.AutoSubmit)/$($g.Excluded)/$($g.Frozen)" } 'on/0/0'

# ---- a successful census, through an injected fetcher
$script:seen = $null
$fakeOk = { param([string[]]$LedgerArgs) $script:seen = $LedgerArgs -join ' '; $events }
$now = Utc '2026-01-21T00:00:00Z'
$c = Invoke-LaneCensus -Lane 'discover' -StateDir $state -FetchEvents $fakeOk -GatesPath $gates -NowUtc $now
Check 'the fetcher is asked for events since the watermark' { $script:seen } 'events --since 2026-01-20T10:00:00Z'
Check 'first-window: no watermark asks for all events' { $null = Invoke-LaneCensus -Lane 'score' -StateDir $state -FetchEvents $fakeOk -NowUtc $now; $script:seen } 'events'
Check 'census is not stopped and not partial' { "$($c.Stop)/$($c.Partial)" } 'False/False'
Check 'summary header names lane and watermark' { $c.Summary -match 'CENSUS lane=discover watermark=2026-01-20T10:00:00' } 'True'
Check 'summary counts the four kinds' { ($c.Summary -match 'new_postings_since_watermark: 2') -and ($c.Summary -match 'status_changes_since_watermark: 2') -and ($c.Summary -match 'new_mailbox_classifications: 1') } 'True'
Check 'summary lists a status change with its reason' { $c.Summary -match 'job=j-2 status=needs-human .* reason=CAPTCHA' } 'True'
Check 'summary lists the mailbox class' { $c.Summary -match 'message=m-9 class=interview' } 'True'
Check 'summary has the gates line and the gate event' { ($c.Summary -match 'gates: excluded=0 .* auto_submit=on changed_since_watermark=yes') -and ($c.Summary -match 'gate=autoSubmit') } 'True'
Check 'summary does not dump raw JSON' { $c.Summary -notmatch '\{"|"time"' } 'True'
Check 'a JSON string from the fetcher is parsed too' { $j = Invoke-LaneCensus -Lane 'score' -StateDir $state -FetchEvents { param($a) '[{"id":1,"time":"2026-01-20T11:00:00Z","action":"add-job:j-5","result":"x"}]' } -NowUtc $now; @($j.NewPostings).Count } '1'
Check 'an empty ledger window is a clean census' { $e = Invoke-LaneCensus -Lane 'score' -StateDir $state -FetchEvents { param($a) @() } -NowUtc $now; "$($e.Stop)/$(@($e.NewPostings).Count)" } 'False/0'
Check 'the library does not advance the watermark' { (Read-CensusWatermark $state 'discover').WatermarkUtc.ToString('o') } $t1.ToString('o')
$good = Utc '2026-01-21T00:00:00Z'
$null = Write-CensusWatermark $state 'discover' $good 'good-run'
Check 'the caller advances it after a successful run' { (Read-CensusWatermark $state 'discover').WatermarkUtc.ToString('o') } $good.ToString('o')
Check 'after a failed run (no write) the next census re-emits the same window' { $null = Write-CensusWatermark $state 'verify' $t1; $script:seen = ''; $null = Invoke-LaneCensus -Lane 'verify' -StateDir $state -FetchEvents $fakeOk -NowUtc $now; $a = $script:seen; $null = Invoke-LaneCensus -Lane 'verify' -StateDir $state -FetchEvents $fakeOk -NowUtc $now; $a -eq $script:seen } 'True'

# ---- a rate limit stops the launch and returns the partial result
$wmBefore = (Read-CensusWatermark $state 'discover').WatermarkUtc.ToString('o')
$limited = Invoke-LaneCensus -Lane 'discover' -StateDir $state -FetchEvents { param($a) throw 'ledger api failed, HTTP 429 Too Many Requests' } -GatesPath $gates -NowUtc $now
Check 'a 429 returns a stop, flagged as rate limited' { "$($limited.Stop)/$($limited.Partial)/$($limited.RateLimited)" } 'True/True/True'
Check 'the stop reason is CENSUS_STOP and names the 429' { $limited.PartialReason -match 'CENSUS_STOP' -and $limited.PartialReason -match '429' } 'True'
Check 'the partial result still carries the gates and the header' { ($limited.Summary -match 'CENSUS lane=discover') -and ($limited.Summary -match 'gates: ') -and ($limited.Summary -match 'partial: CENSUS_STOP') } 'True'
Check 'a 429 does not advance the watermark' { (Read-CensusWatermark $state 'discover').WatermarkUtc.ToString('o') } $wmBefore
Check 'a words-only rate limit is recognised' { Test-Census429 'Rate limit exceeded' } 'True'
Check 'an unrelated error is not a rate limit' { Test-Census429 'file not found' } 'False'
$broken = Invoke-LaneCensus -Lane 'discover' -StateDir $state -FetchEvents { param($a) throw 'ledger exploded' } -NowUtc $now
Check 'any other fetch error also stops, but is not flagged as rate limited' { "$($broken.Stop)/$($broken.RateLimited)" } 'True/False'
Check 'the census note wraps the summary; null says no data' { "$((Get-CensusNote $c) -match 'END CENSUS')/$((Get-CensusNote $null) -match 'no census data')" } 'True/True'

Remove-TestScratch $tmp
Complete-Test
