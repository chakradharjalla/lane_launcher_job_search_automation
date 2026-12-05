#Requires -Version 7.0
# gates-stale-check.ps1: read-only report of gate entries whose source file is gone or whose date is old.   pwsh -NoProfile -File tests/gates-stale.test.ps1
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$checkPath = Join-Path $PSScriptRoot '../engine/gates/gates-stale-check.ps1'
$script:ran++; $o = @(. $checkPath)   # top level, so the functions stay defined for the checks below
Check 'dot-sourcing runs nothing and prints nothing' { $o.Count } '0'
Check 'dot-sourcing defines the check function' { [bool](Get-Command Invoke-GatesStaleCheck -ErrorAction SilentlyContinue) } 'True'

$tmp = New-TestScratch 'gstale'
try {
  $root = Join-Path $tmp 'repo'; New-Item -ItemType Directory -Path (Join-Path $root 'docs') -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $root 'docs/RESPONSIBLE-USE.md') -Value 'x'
  $now = [datetime]::Parse('2026-12-04T12:00:00Z', [cultureinfo]::InvariantCulture, 'AdjustToUniversal')
  $gates = Join-Path $tmp 'gates.json'
  function Write-Gates([string]$updated, [string]$siteSource, [string]$extra = '') {
    @"
{"version":1,"updated":"$updated",
 "holdMechanism":{"label":"hold","source":"shipped default"},
 "autoSubmit":{"enabled":false,"minScore":75,"sites":["lever"],"requireVerifierPass":true,"source":"shipped default"},
 "caps":{"perHour":1,"perDay":1,"perCompanyPerWeek":1,"source":"shipped default"},
 "excludedSites":[{"site":"linkedin.com","reason":"r","source":"$siteSource"}],
 "excludedCompanies":[{"company":"ExampleCo","reason":"r","source":"owner note"$extra}],
 "gatedQuestions":[{"category":"salary","source":"docs/RESPONSIBLE-USE.md#salary"}],
 "frozenItems":[],"sequencing":[]}
"@ | Set-Content -LiteralPath $gates -Encoding utf8
  }
  $run = { Invoke-GatesStaleCheck $gates $root 90 $now }

  Write-Gates '2026-12-01' 'docs/RESPONSIBLE-USE.md'
  $hash = (Get-FileHash -LiteralPath $gates).Hash
  $r = & $run
  Check 'a fresh file with existing sources has no findings' { @($r.Lines | Where-Object { $_ -like 'FINDING*' }).Count } '0'
  Check 'a clean run exits 0' { $r.Rc } '0'
  Check 'the summary counts entries' { $r.Lines[-1] } 'checked 6 entries: 0 stale'
  Check 'a source with an #anchor is checked against the file part' { ($r.Lines -join "`n") -match 'RESPONSIBLE-USE' } 'False'
  Check 'plain-words sources ("owner note") are never stale' { ($r.Lines -join "`n") -match 'excludedCompanies' } 'False'

  Write-Gates '2026-12-01' 'docs/GONE.md'
  $r = & $run
  Check 'a source file that no longer exists is a finding keyed on the entry' { $r.Lines -contains 'FINDING gates-stale:excludedSites:linkedin.com: source file no longer exists: docs/GONE.md' } 'True'
  Check 'a finding exits 1' { $r.Rc } '1'

  Write-Gates '2026-06-01' 'docs/RESPONSIBLE-USE.md'
  $r = & $run
  Check 'an old file date is one finding for the file, not one per entry' { @($r.Lines | Where-Object { $_ -like 'FINDING gates-stale:file:*' }).Count } '1'
  Check 'the age is named' { ($r.Lines -join "`n") -match 'updated 2026-06-01 is 186 days old \(limit 90\)' } 'True'
  Check 'only the one file-level finding appears' { @($r.Lines | Where-Object { $_ -like 'FINDING*' }).Count } '1'
  Check 'exactly at the limit is not stale' { (Invoke-GatesStaleCheck $gates $root 186 $now).Rc } '0'

  Write-Gates '2026-12-01' 'docs/RESPONSIBLE-USE.md' ',"updated":"2026-01-15"'
  $r = & $run
  Check 'an entry with its own old date is a finding keyed on the entry' { @($r.Lines | Where-Object { $_ -like 'FINDING gates-stale:excludedCompanies:ExampleCo: updated 2026-01-15*' }).Count } '1'

  Write-Gates '2026-12-01' 'docs/RESPONSIBLE-USE.md' ',"updated":"last week"'
  Check 'an entry date that is not a date is a finding' { @((& $run).Lines -match 'not a YYYY-MM-DD date').Count -gt 0 } 'True'

  Check 'the gates file is byte-identical after the runs (the check only reads)' { Write-Gates '2026-12-01' 'docs/RESPONSIBLE-USE.md'; $h = (Get-FileHash -LiteralPath $gates).Hash; & $run | Out-Null; (Get-FileHash -LiteralPath $gates).Hash -eq $h } 'True'
  Check 'a missing file reports "could not check" and exits 1' { $x = Invoke-GatesStaleCheck (Join-Path $tmp 'nope.json') $root 90 $now; ($x.Lines[0] -match '^could not check: gates file not found') -and $x.Rc -eq 1 } 'True'
  Check 'an invalid file (entry without source) reports "could not check" and exits 1' {
    (Get-Content -Raw -LiteralPath $gates).Replace('"source":"owner note"', '"x":1') | Set-Content -LiteralPath $gates -Encoding utf8
    $x = & $run; ($x.Lines[0] -match '^could not check: invalid gates file') -and $x.Rc -eq 1
  } 'True'
  Check 'a source that climbs out of the repo with .. is not probed' { Get-GateSourcePath '../../etc/passwd.txt' } ''
  Check 'a source that is a plain sentence is not a path' { Get-GateSourcePath 'owner note 2026' } ''

  $text = Get-Content -Raw -LiteralPath $checkPath
  Check 'the script never writes the gates file' { $text -match '(Set-Content|Out-File|WriteAllText|Add-Content)[^\r\n]*\$GatesPath' } 'False'
  Check 'the script makes no network call' { $text -match 'Invoke-WebRequest|Invoke-RestMethod|curl|glab|https?://' } 'False'
}
finally { Remove-TestScratch $tmp }
Complete-Test
