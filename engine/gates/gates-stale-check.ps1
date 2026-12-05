#Requires -Version 7.0
<#
.SYNOPSIS
  READ-ONLY check: which entries of queue/gates.json have gone stale.
.DESCRIPTION
  Reads queue/gates.json (never edits it) and prints one finding per stale entry:
    - its `source` names a file in the repo (docs/x.md, a .json, a .ps1 ...) that no longer exists, or
    - its `updated` date (the entry's own, else the file's) is older than -MaxAgeDays.
  A source that is plain words ("owner note", "shipped default") cannot be checked and is never stale on that count.
  The file-level `updated` is judged once (key gates-stale:file), not once per entry.
  Exit 0 = nothing stale. Exit 1 = a finding, or the gates file could not be read or is invalid (a scheduled task's last result shows it).
  A person edits the file; this script only reports. Dot-sourcing defines the functions and runs nothing.
#>
param(
  [string]$GatesPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'queue/gates.json'),
  [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
  [int]$MaxAgeDays = 90,
  [datetime]$Now = ([datetime]::UtcNow)
)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../lib/gates.lib.ps1')

# Every entry that carries a source, as @{ Key; Source; Updated }. Key is stable: gates-stale:<list>:<id>.
function Get-GatesStaleEntries($Gates) {
  $out = [Collections.Generic.List[object]]::new()
  foreach ($blk in 'holdMechanism', 'autoSubmit', 'caps') {
    if ($Gates.PSObject.Properties[$blk] -and $Gates.$blk) { $out.Add([pscustomobject]@{ Key = "gates-stale:${blk}:-"; Source = Get-GateField $Gates.$blk 'source'; Updated = Get-GateField $Gates.$blk 'updated' }) }
  }
  $ids = [ordered]@{ excludedSites = 'site'; excludedCompanies = 'company'; gatedQuestions = 'category'; frozenItems = 'id'; sequencing = 'before' }
  foreach ($list in $ids.Keys) {
    foreach ($e in @(Get-GateList $Gates $list)) { $out.Add([pscustomobject]@{ Key = "gates-stale:${list}:$(Get-GateField $e $ids[$list])"; Source = Get-GateField $e 'source'; Updated = Get-GateField $e 'updated' }) }
  }
  , @($out)
}

# '' unless the source reads as a path to a file in the repo (letters, digits, / . _ - and a known extension; an optional #anchor).
function Get-GateSourcePath([string]$Source) {
  if ($Source -match '^(?<p>\w[\w./-]*\.(md|json|ps1|py|yaml|yml|txt))(#.*)?$' -and $Matches['p'] -notmatch '\.\.') { $Matches['p'] } else { '' }
}

function Get-DateAgeReason([string]$Updated, [datetime]$Now, [int]$MaxAgeDays) {
  $d = [datetime]::MinValue
  if (-not [datetime]::TryParseExact($Updated, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$d)) { return "updated '$Updated' is not a YYYY-MM-DD date" }
  $age = [int][math]::Floor(($Now.ToUniversalTime().Date - $d.Date).TotalDays)
  if ($age -gt $MaxAgeDays) { "updated $Updated is $age days old (limit $MaxAgeDays)" } else { '' }
}

# Findings (Key, Reason) in file order. The entry's own `updated` is judged when it has one; the file's date is judged once, separately.
function Find-StaleEntries($Entries, [string]$FileUpdated, [string]$RepoRoot, [datetime]$Now, [int]$MaxAgeDays) {
  $found = [Collections.Generic.List[object]]::new()
  $fr = Get-DateAgeReason $FileUpdated $Now $MaxAgeDays
  if ($fr) { $found.Add([pscustomobject]@{ Key = 'gates-stale:file'; Reason = $fr }) }
  foreach ($e in @($Entries)) {
    $p = Get-GateSourcePath $e.Source
    if ($p -and -not (Test-Path -LiteralPath (Join-Path $RepoRoot $p))) { $found.Add([pscustomobject]@{ Key = $e.Key; Reason = "source file no longer exists: $p" }) }
    if ($e.Updated) { $r = Get-DateAgeReason $e.Updated $Now $MaxAgeDays; if ($r) { $found.Add([pscustomobject]@{ Key = $e.Key; Reason = $r }) } }
  }
  , @($found)
}

function Invoke-GatesStaleCheck([string]$GatesPath, [string]$RepoRoot, [int]$MaxAgeDays, [datetime]$Now) {
  $out = [Collections.Generic.List[string]]::new()
  try {
    if (-not (Test-Path -LiteralPath $GatesPath)) { throw "gates file not found: $GatesPath" }
    $g = Get-Content -Raw -LiteralPath $GatesPath -Encoding utf8 | ConvertFrom-Json
    $errs = @(Test-LaneGates $g)
    if ($errs.Count) { throw "invalid gates file: $($errs -join '; ')" }
  } catch { return [pscustomobject]@{ Lines = @("could not check: $($_.Exception.Message -replace '\s+', ' ')"); Rc = 1 } }
  $entries = Get-GatesStaleEntries $g
  $found = Find-StaleEntries $entries (ConvertTo-GateDate $g.updated) $RepoRoot $Now $MaxAgeDays
  foreach ($f in $found) { $out.Add("FINDING $($f.Key): $($f.Reason)") }
  $out.Add("checked $(@($entries).Count) entries: $(@($found).Count) stale")
  [pscustomobject]@{ Lines = @($out); Rc = $(if (@($found).Count) { 1 } else { 0 }) }
}

if ($MyInvocation.InvocationName -ne '.') {
  $res = Invoke-GatesStaleCheck $GatesPath $RepoRoot $MaxAgeDays $Now
  $res.Lines
  exit $res.Rc
}
