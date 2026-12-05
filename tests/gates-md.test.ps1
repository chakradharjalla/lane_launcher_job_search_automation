#Requires -Version 7.0
# The human view of queue/gates.json: generated, deterministic, never drifts from the data.   pwsh -NoProfile -File tests/gates-md.test.ps1
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$lib = Join-Path $PSScriptRoot '../engine/lib/gates.lib.ps1'
. Import-UnderTest $lib
$gen = Join-Path $PSScriptRoot '../engine/gates/generate-gates-md.ps1'

$tmp = New-TestScratch 'gatesmd'
try {
  $src = Join-Path $tmp 'gates.json'
  @'
{
  "version": 1, "updated": "2026-12-01",
  "holdMechanism": { "label": "hold", "source": "note-0" },
  "autoSubmit": { "enabled": true, "minScore": 80, "sites": ["lever"], "requireVerifierPass": true, "source": "note-1" },
  "caps": { "perHour": 3, "perDay": 9, "perCompanyPerWeek": 2, "source": "note-2" },
  "excludedSites": [ { "site": "linkedin.com", "reason": "tos | automation", "source": "note-3" } ],
  "excludedCompanies": [ { "company": "ExampleCo", "reason": "current employer", "source": "note-4" } ],
  "gatedQuestions": [ { "category": "salary", "source": "note-5" } ],
  "frozenItems": [ { "id": "job-9", "reason": "being reworked", "source": "note-6" } ],
  "sequencing": [ { "before": "job-1", "after": "job-2", "reason": "same recruiter", "source": "note-7" } ]
}
'@ | Set-Content -LiteralPath $src -Encoding utf8
  $out = Join-Path $tmp 'sub/gates.md'
  $said = & $gen -GatesPath $src -OutPath $out
  $md = [IO.File]::ReadAllText($out)

  Check 'the generator says what it wrote' { "$said" -eq "wrote $out" } 'True'
  Check 'it creates the output folder' { Test-Path -LiteralPath $out } 'True'
  Check 'header marks it generated' { $md -match '# Gates \(generated view\)' } 'True'
  Check 'it warns that the file is not authority' { $md -match 'Do not hand-edit this file as authority' } 'True'
  Check 'hold mechanism and its source shown' { $md -match 'Hold mechanism: `hold` flag on the job row \[source: note-0\]' } 'True'
  Check 'auto-submit state shown' { $md -match '- Enabled: true' -and $md -match '- Minimum score: 80' } 'True'
  Check 'caps shown' { $md -match '- Per day: 9' } 'True'
  Check 'excluded site row with its source' { $md -match '\| linkedin\.com \|' -and $md -match 'note-3' } 'True'
  Check 'a pipe in a reason cannot break the table' { $md -match 'tos / automation' } 'True'
  Check 'excluded company row' { $md -match '\| ExampleCo \| current employer \| note-4 \|' } 'True'
  Check 'gated question row' { $md -match '\| salary \| note-5 \|' } 'True'
  Check 'frozen item row' { $md -match '\| job-9 \|' } 'True'
  Check 'sequencing row' { $md -match '\| job-1 \| job-2 \|' } 'True'
  Check 'LF line endings only' { $md.Contains("`r") } 'False'
  Check 'UTF-8 without a byte-order mark' { [IO.File]::ReadAllBytes($out)[0] -ne 0xEF } 'True'
  Check 'ends with one newline' { $md.EndsWith("`n") -and -not $md.EndsWith("`n`n") } 'True'
  Check 'running it twice gives identical bytes (no clock in the output)' { & $gen -GatesPath $src -OutPath $out | Out-Null; [IO.File]::ReadAllText($out) -eq $md } 'True'
  Check 'an empty company list is documented with an example entry' {
    $e = Join-Path $tmp 'empty.json'; (Get-Content -Raw -LiteralPath $src).Replace('[ { "company": "ExampleCo", "reason": "current employer", "source": "note-4" } ]', '[]') | Set-Content -LiteralPath $e -Encoding utf8
    (ConvertTo-GatesMarkdown (Read-LaneGates $e)) -match 'None\. To exclude a company .*\n\n```json\n\{ "company": "ExampleCo"'
  } 'True'
  Check 'an invalid gates file writes nothing' {
    $bad = Join-Path $tmp 'bad.json'; '{"version":1}' | Set-Content -LiteralPath $bad -Encoding utf8
    $o2 = Join-Path $tmp 'bad.md'
    try { & $gen -GatesPath $bad -OutPath $o2 | Out-Null } catch { }
    Test-Path -LiteralPath $o2
  } 'False'

  # drift: the committed view must equal what the generator makes from the committed data
  $repo = Join-Path $PSScriptRoot '..'
  $committed = Join-Path $repo 'queue/gates.md'
  Check 'queue/gates.md is committed' { Test-Path -LiteralPath $committed } 'True'
  Check 'queue/gates.md equals the generator output (regenerate it when gates.json changes)' {
    $fresh = ConvertTo-GatesMarkdown (Read-LaneGates (Join-Path $repo 'queue/gates.json'))
    ([IO.File]::ReadAllText($committed) -replace "`r`n", "`n") -eq $fresh
  } 'True'
  Check 'queue/gates.md documents the empty excluded-companies list' { ([IO.File]::ReadAllText($committed)) -match '"company": "ExampleCo"' } 'True'
}
finally { Remove-TestScratch $tmp }
Complete-Test
