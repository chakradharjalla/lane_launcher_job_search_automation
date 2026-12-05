#Requires -Version 7.0
# gates.json loader, validator and queries; the hold rule.   pwsh -NoProfile -File tests/gates.test.ps1
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$lib = Join-Path $PSScriptRoot '../engine/lib/gates.lib.ps1'
. Import-UnderTest $lib

$tmp = New-TestScratch 'gates'
try {
  $good = Join-Path $tmp 'gates.json'
  @'
{
  "version": 1, "updated": "2026-12-01",
  "holdMechanism": { "label": "hold", "source": "note-0" },
  "autoSubmit": { "enabled": false, "minScore": 80, "sites": ["Greenhouse", "lever"], "requireVerifierPass": true, "source": "note-1" },
  "caps": { "perHour": 3, "perDay": 9, "perCompanyPerWeek": 2, "source": "note-2" },
  "excludedSites": [ { "site": "linkedin.com", "reason": "terms of service", "source": "note-3" } ],
  "excludedCompanies": [ { "company": "ExampleCo", "reason": "current employer", "source": "note-4" } ],
  "gatedQuestions": [ { "category": "work-authorization", "source": "note-5" }, { "category": "salary", "source": "note-5" } ],
  "frozenItems": [ { "id": "job-9", "reason": "being reworked", "source": "note-6" } ],
  "sequencing": [ { "before": "job-1", "after": "job-2", "reason": "same recruiter", "source": "note-7" } ]
}
'@ | Set-Content -LiteralPath $good -Encoding utf8
  $g = Read-LaneGates $good
  Check 'reads a valid file' { $g.Version } '1'
  Check 'updated date stays a plain date string' { $g.Updated } '2026-12-01'
  Check 'hold label read' { $g.HoldLabel } 'hold'
  Check 'auto-submit is off in the fixture' { $g.AutoSubmit.Enabled } 'False'
  Check 'auto-submit sites are lower-cased' { $g.AutoSubmit.Sites -join ',' } 'greenhouse,lever'
  Check 'excluded company source read' { $g.ExcludedCompanies[0].source } 'note-4'

  # caps
  $caps = Get-GateCaps $g
  Check 'Get-GateCaps per hour' { $caps.PerHour } '3'
  Check 'Get-GateCaps per day' { $caps.PerDay } '9'
  Check 'Get-GateCaps per company per week' { $caps.PerCompanyPerWeek } '2'
  Check 'Get-GateCaps of no gates is null' { $null -eq (Get-GateCaps $null) } 'True'

  # exclusion
  $j = { param($site, $company, $url = '') [pscustomobject]@{ id = 'j1'; site = $site; company = $company; url = $url } }
  Check 'excluded site by site name' { Test-JobExcluded $g (& $j 'linkedin' 'Acme') } 'True'
  Check 'excluded site by full domain' { Test-JobExcluded $g (& $j 'linkedin.com' 'Acme') } 'True'
  Check 'excluded site by url host (subdomain)' { Test-JobExcluded $g (& $j '' 'Acme' 'https://www.linkedin.com/jobs/view/1') } 'True'
  Check 'a posting that only mentions the domain in its query string is not on that site' { Test-JobExcluded $g (& $j 'greenhouse' 'Acme' 'https://boards.greenhouse.io/acme/jobs/1?ref=linkedin.com') } 'False'
  Check 'excluded company, case-insensitive' { Test-JobExcluded $g (& $j 'lever' 'exampleco') } 'True'
  Check 'a different company is not excluded' { Test-JobExcluded $g (& $j 'lever' 'ExampleCo Labs') } 'False'
  Check 'exclusion reason cites the file entry' { $r = Get-GatesExcludedReason $g (& $j 'linkedin' 'Acme'); ($r -match 'excluded site by gates file' -and $r -match 'note-3') } 'True'
  Check 'company exclusion reason cites the file entry' { $r = Get-GatesExcludedReason $g (& $j 'lever' 'ExampleCo'); ($r -match 'excluded company' -and $r -match 'note-4') } 'True'
  Check 'a hashtable job works too' { Test-JobExcluded $g @{ site = 'linkedin'; company = 'x' } } 'True'
  Check 'no gates means no exclusion text (callers fail closed on their own)' { Get-GatesExcludedReason $null (& $j 'linkedin' 'x') } ''

  # frozen, questions
  Check 'frozen item reason cites source' { $r = Get-GatesFrozenReason $g ([pscustomobject]@{ id = 'JOB-9' }); ($r -match 'frozen by gates file' -and $r -match 'note-6') } 'True'
  Check 'an unfrozen id has no reason' { Get-GatesFrozenReason $g ([pscustomobject]@{ id = 'job-10' }) } ''
  Check 'gated question by category' { Test-QuestionGated $g 'salary' } 'True'
  Check 'gated question by question text naming the category' { Test-QuestionGated $g 'Are you eligible for work authorization in the US?' } 'True'
  Check 'an ordinary question is not gated' { Test-QuestionGated $g 'first-name' } 'False'
  Check 'empty category is not gated' { Test-QuestionGated $g '' } 'False'

  # the hold rule
  Check 'hold flag is held-by-flag' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 1 })).Reason } 'held-by-flag'
  Check 'hold flag is not a process failure' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 1 })).ProcessFailure } 'False'
  Check 'flag is checked FIRST: flag plus hold prose reports held-by-flag' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 1; notes = 'on hold until Monday' })).Reason } 'held-by-flag'
  Check 'hold text without the flag is held, as a second line' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 0; notes = 'owner said: on hold' })).Held } 'True'
  Check 'a text-only hold is reported as a process failure' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 0; notes = 'owner said: on hold' })).ProcessFailure } 'True'
  Check 'a text-only hold does not say held-by-flag' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 0; score_reason = 'do not apply, held' })).Reason -match '^held-by-text' } 'True'
  Check 'a job with no hold is not held' { (Get-JobHoldVerdict ([pscustomobject]@{ hold = 0; notes = 'good fit' })).Held } 'False'
  Check 'hold as a hashtable string "1" counts' { (Get-JobHoldVerdict @{ hold = '1' }).Reason } 'held-by-flag'

  # the loader refuses
  function Write-Bad([string]$name, [string]$json) { $p = Join-Path $tmp $name; Set-Content -LiteralPath $p -Value $json -Encoding utf8; $p }
  $base = { param($extra) '{"version":1,"updated":"2026-12-01","holdMechanism":{"label":"hold","source":"s"},"autoSubmit":{"enabled":false,"minScore":75,"sites":["lever"],"requireVerifierPass":true,"source":"s"},"caps":{"perHour":1,"perDay":1,"perCompanyPerWeek":1,"source":"s"},"excludedSites":[],"excludedCompanies":[],"gatedQuestions":[{"category":"salary","source":"s"}],"frozenItems":[],"sequencing":[]' + $extra + '}' }
  $threw = { param($p) try { Read-LaneGates $p | Out-Null; 'no throw' } catch { $_.Exception.Message } }
  Check 'a minimal valid file loads' { (Read-LaneGates (Write-Bad 'min.json' (& $base ''))).Caps.PerDay } '1'
  $noSrc = (& $base '').Replace('"excludedSites":[]', '"excludedSites":[{"site":"x.com","reason":"r"}]')
  Check 'an excluded site without source is refused' { (& $threw (Write-Bad 'a.json' $noSrc)) -match 'missing source' } 'True'
  $emptySrc = (& $base '').Replace('"excludedCompanies":[]', '"excludedCompanies":[{"company":"X","reason":"r","source":""}]')
  Check 'an empty source is refused' { (& $threw (Write-Bad 'b.json' $emptySrc)) -match 'missing source' } 'True'
  $strQ = (& $base '').Replace('"gatedQuestions":[{"category":"salary","source":"s"}]', '"gatedQuestions":["salary"]')
  Check 'a gated question written as a bare string has no source and is refused' { (& $threw (Write-Bad 'c.json' $strQ)) -match 'not an object' } 'True'
  $noSrcFrozen = (& $base '').Replace('"frozenItems":[]', '"frozenItems":[{"id":"j","reason":"r"}]')
  Check 'a frozen item without source is refused' { (& $threw (Write-Bad 'd.json' $noSrcFrozen)) -match 'missing source' } 'True'
  $noSrcCaps = (& $base '').Replace('"perCompanyPerWeek":1,"source":"s"', '"perCompanyPerWeek":1')
  Check 'caps without source is refused' { (& $threw (Write-Bad 'e.json' $noSrcCaps)) -match 'caps missing source' } 'True'
  $noSrcAuto = (& $base '').Replace('"requireVerifierPass":true,"source":"s"', '"requireVerifierPass":true')
  Check 'autoSubmit without source is refused' { (& $threw (Write-Bad 'f.json' $noSrcAuto)) -match 'autoSubmit missing source' } 'True'
  Check 'a missing list field is refused' { (& $threw (Write-Bad 'g.json' ((& $base '').Replace(',"frozenItems":[]', '')))) -match 'missing field: frozenItems' } 'True'
  Check 'a non-boolean enabled is refused' { (& $threw (Write-Bad 'h.json' ((& $base '').Replace('"enabled":false', '"enabled":"no"')))) -match 'enabled must be true or false' } 'True'
  Check 'minScore out of range is refused' { (& $threw (Write-Bad 'i.json' ((& $base '').Replace('"minScore":75', '"minScore":175')))) -match 'minScore' } 'True'
  Check 'a negative cap is refused' { (& $threw (Write-Bad 'j.json' ((& $base '').Replace('"perDay":1', '"perDay":-1')))) -match 'caps.perDay' } 'True'
  Check 'a bad updated date is refused' { (& $threw (Write-Bad 'k.json' ((& $base '').Replace('2026-12-01', 'yesterday')))) -match 'updated must be' } 'True'
  Check 'a missing file throws "not found"' { (& $threw (Join-Path $tmp 'nope.json')) -match 'not found' } 'True'

  # the one rule set shared with validator.load_gates (the full table is tests/gates-parity.test.ps1)
  $rules = [ordered]@{
    'a missing holdMechanism is refused'               = @((& $base '').Replace('"holdMechanism":{"label":"hold","source":"s"},', ''), 'missing field: holdMechanism')
    'a holdMechanism without a label is refused'       = @((& $base '').Replace('"label":"hold",', ''), 'holdMechanism.label missing')
    'an empty gatedQuestions list is refused'          = @((& $base '').Replace('[{"category":"salary","source":"s"}]', '[]'), 'gatedQuestions is empty')
    'version 2 is refused'                             = @((& $base '').Replace('"version":1', '"version":2'), 'version must be the integer 1')
    'a float minScore is refused'                      = @((& $base '').Replace('"minScore":75', '"minScore":75.5'), 'minScore must be an integer')
    'a blank source is refused'                        = @((& $base '').Replace('"perCompanyPerWeek":1,"source":"s"', '"perCompanyPerWeek":1,"source":"  "'), 'caps missing source')
    'a numeric source is refused'                      = @((& $base '').Replace('"perCompanyPerWeek":1,"source":"s"', '"perCompanyPerWeek":1,"source":5'), 'caps missing source')
    'a list that is not a list is refused'             = @((& $base '').Replace('"excludedSites":[]', '"excludedSites":{}'), 'excludedSites must be a list')
    'a trailing comma is refused (strict JSON)'        = @((& $base '').Replace('"sequencing":[]', '"sequencing":[],'), 'not strict JSON')
    'an updated date-time string is refused'           = @((& $base '').Replace('2026-12-01', '2026-12-01T10:00:00Z'), 'updated must be YYYY-MM-DD')
    'a key in the wrong letter case is refused'        = @((& $base '').Replace('"version"', '"Version"'), 'missing field: version')
  }
  $n = 0
  foreach ($k in $rules.Keys) { $n++; Check $k { (& $threw (Write-Bad "rule$n.json" $rules[$k][0])) -match [regex]::Escape($rules[$k][1]) } 'True' }
  $bomFile = Join-Path $tmp 'bom.json'
  [IO.File]::WriteAllBytes($bomFile, [byte[]](0xEF, 0xBB, 0xBF) + [Text.UTF8Encoding]::new($false).GetBytes(((& $base '').Replace(',', ",`r`n"))))
  Check 'a file with a BOM and CRLF line ends loads' { (Read-LaneGates $bomFile).Caps.PerDay } '1'

  # validator command
  Check 'Test-LaneGatesFile ok for a valid file' { (Test-LaneGatesFile $good).ok } 'True'
  Check 'Test-LaneGatesFile not ok for an invalid file' { $r = Test-LaneGatesFile (Join-Path $tmp 'a.json'); (-not $r.ok) -and $r.errors.Count -gt 0 } 'True'
  Check 'Test-LaneGatesFile not ok for a missing file' { (Test-LaneGatesFile (Join-Path $tmp 'nope.json')).ok } 'False'

  # the prompt note
  $note = Get-LaneGatesNote $good
  Check 'note names the excluded site and its source' { $note -match 'linkedin\.com' -and $note -match 'note-3' } 'True'
  Check 'note names the excluded company' { $note -match 'ExampleCo' } 'True'
  Check 'note says auto-submit is off when it is' { $note -match 'Auto-submit: OFF' } 'True'
  Check 'note lists gated questions' { $note -match 'work-authorization' } 'True'
  Check 'an unreadable gates file gives a fail-closed note' { (Get-LaneGatesNote (Join-Path $tmp 'nope.json')) -match 'Submit nothing' } 'True'

  # shipped defaults: RELAXED (the owner chose minimal approvals; the door still runs every automatic check, and nothing submits until state/submitter.txt exists)
  $shipped = Read-LaneGates (Join-Path $PSScriptRoot '../queue/gates.json')
  $relaxedSource = 'relaxed default: owner chose minimal approvals; the door still runs every automatic check'
  Check 'shipped gates: auto-submit enabled (relaxed default)' { $shipped.AutoSubmit.Enabled } 'True'
  Check 'shipped gates: minScore 75' { $shipped.AutoSubmit.MinScore } '75'
  Check 'shipped gates: sites greenhouse/lever/ashby' { $shipped.AutoSubmit.Sites -join '/' } 'greenhouse/lever/ashby'
  Check 'shipped gates: caps 3/12/1' { "$($shipped.Caps.PerHour)/$($shipped.Caps.PerDay)/$($shipped.Caps.PerCompanyPerWeek)" } '3/12/1'
  Check 'shipped gates: the changed entries carry the relaxed source' { "$($shipped.AutoSubmit.Source)|$($shipped.Caps.Source)" } "$relaxedSource|$relaxedSource"
  # the strict values live on as an example file the owner can copy over queue/gates.json
  $careful = Read-LaneGates (Join-Path $PSScriptRoot '../queue/gates.careful.example.json')
  Check 'careful example gates: auto-submit off, minScore 75, caps 2/8/1' { "$($careful.AutoSubmit.Enabled)/$($careful.AutoSubmit.MinScore)/$($careful.Caps.PerHour)/$($careful.Caps.PerDay)/$($careful.Caps.PerCompanyPerWeek)" } 'False/75/2/8/1'
  Check 'careful example gates: same sites, linkedin.com excluded, all nine question categories gated, verifier pass required' { "$($careful.AutoSubmit.Sites -join '/')/$(Test-JobExcluded $careful @{ site = 'linkedin'; company = 'x' })/$(@('work-authorization', 'sponsorship', 'salary', 'demographics', 'disability', 'veteran', 'criminal-history', 'clearance', 'legal-attestation' | Where-Object { -not (Test-QuestionGated $careful $_) }).Count)/$($careful.AutoSubmit.RequireVerifierPass)" } 'greenhouse/lever/ashby/True/0/True'
  Check 'careful example gates: every entry carries a source and the file is one JSON document with no comments' { $raw = Get-Content -Raw (Join-Path $PSScriptRoot '../queue/gates.careful.example.json'); ($raw -notmatch '(?m)^\s*//') -and (($raw | ConvertFrom-Json).autoSubmit.source) -and (($raw | ConvertFrom-Json).caps.source) } 'True'
  Check 'shipped and careful gates differ only in autoSubmit.enabled and the caps' { $s = Get-Content -Raw (Join-Path $PSScriptRoot '../queue/gates.json') | ConvertFrom-Json; $c = Get-Content -Raw (Join-Path $PSScriptRoot '../queue/gates.careful.example.json') | ConvertFrom-Json; "$((($s.excludedSites.site) -join ',') -eq (($c.excludedSites.site) -join ','))/$((($s.gatedQuestions.category) -join ',') -eq (($c.gatedQuestions.category) -join ','))/$($s.autoSubmit.requireVerifierPass -eq $c.autoSubmit.requireVerifierPass)/$((($s.autoSubmit.sites) -join ',') -eq (($c.autoSubmit.sites) -join ','))/$($s.autoSubmit.minScore -eq $c.autoSubmit.minScore)" } 'True/True/True/True/True'
  Check 'shipped gates: linkedin.com excluded' { Test-JobExcluded $shipped @{ site = 'linkedin'; company = 'x' } } 'True'
  Check 'shipped gates: no company excluded' { @($shipped.ExcludedCompanies).Count } '0'
  Check 'shipped gates: all nine question categories gated' { @('work-authorization', 'sponsorship', 'salary', 'demographics', 'disability', 'veteran', 'criminal-history', 'clearance', 'legal-attestation' | Where-Object { -not (Test-QuestionGated $shipped $_) }).Count } '0'
  Check 'shipped gates: requires a verifier pass' { $shipped.AutoSubmit.RequireVerifierPass } 'True'
}
finally { Remove-TestScratch $tmp }
Complete-Test
