# Functions only; dot-source it. No side effects at load.
# The review lane's checks for ONE application. Order: deterministic checks (data in engine/qa-checks.json), then a place for the model's own findings,
# then one verdict SHIP / FIX-FIRST / RETHINK. Only findings at confidence >= the threshold are reported, plus anything gated (the noise rule).
# The review is a note: nothing here submits, changes a status or marks another lane's work ready; the result carries no action to run.
Set-StrictMode -Version Latest

$script:QaVerdicts = @('SHIP', 'FIX-FIRST', 'RETHINK')
$script:QaFenceLine = 'Review only: it never submits, never changes a job status, never marks another lane''s work ready.'

function Get-QaProp($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  if ($Obj -is [hashtable]) { if ($Obj.ContainsKey($Name)) { return $Obj[$Name] } else { return $null } }
  $p = $Obj.PSObject.Properties[$Name]
  if ($p) { $p.Value } else { $null }
}

# Load and validate the rules. Throws on a malformed file: a review on a broken rule set would verify nothing and say nothing.
function Get-QaChecks([string]$Path = (Join-Path (Split-Path -Parent $PSScriptRoot) 'qa-checks.json')) {
  if (-not (Test-Path -LiteralPath $Path)) { throw "qa rules not found: $Path" }
  $c = Get-Content -Raw -LiteralPath $Path -Encoding utf8 | ConvertFrom-Json
  if ("$(Get-QaProp $c 'version')" -ne '1') { throw 'qa rules version must be 1' }
  $ids = @(@(Get-QaProp $c 'checks') | ForEach-Object { Get-QaProp $_ 'id' })
  if (-not $ids.Count) { throw 'qa rules have no checks' }
  foreach ($x in @(Get-QaProp $c 'checks')) { if ((Get-QaProp $x 'severity') -notin 'fix', 'rethink') { throw "qa check $(Get-QaProp $x 'id') severity must be fix or rethink" } }
  foreach ($need in 'submit-without-validator-pass', 'secret-in-output', 'destructive-command', 'deleted-answer', 'gated') { if ($need -notin $ids) { throw "qa rules lack the check $need" } }
  foreach ($p in @(Get-QaProp $c 'secretPatterns') + @(Get-QaProp $c 'destructivePatterns')) { try { $null = [regex]::new($p) } catch { throw "qa pattern does not compile: $p" } }
  $c
}

function New-QaFinding([string]$Id, [string]$Severity, [int]$Confidence, [string]$Detail, [bool]$Gated = $false, [string]$Source = 'deterministic') {
  [pscustomobject]@{ Id = $Id; Severity = $Severity; Confidence = $Confidence; Detail = $Detail; Gated = $Gated; Source = $Source }
}

# Input: Row (ledger row: id, status, hold, form_hash), Validator (result PASS/FAIL, form_hash), FormHash, ScreenshotPath, FieldSources (label, source, deleted, gated),
# ConfirmationText, OutputText. Any may be missing; a missing input is itself reported, never assumed fine. Returns findings, all at confidence 100.
function Test-QaDeterministic($Review, $Rules = (Get-QaChecks)) {
  $sev = @{}; foreach ($x in @($Rules.checks)) { $sev[$x.id] = $x.severity }
  $out = [Collections.Generic.List[object]]::new()
  $add = { param($id, $detail, $gated) $out.Add((New-QaFinding $id $sev[$id] 100 $detail ([bool]$gated))) }
  $row = Get-QaProp $Review 'Row'; $val = Get-QaProp $Review 'Validator'
  $status = "$(Get-QaProp $row 'status')"
  $submitted = $status -in @($Rules.submittedStatuses)
  $vres = "$(Get-QaProp $val 'result')"

  if ($vres -ne 'PASS') {
    if ($submitted) { & $add 'submit-without-validator-pass' "job is $status but the validator result is [$vres]" $false }
    else { & $add 'validator-not-pass' "validator result is [$vres]" $false }
  }
  $fh = "$(Get-QaProp $Review 'FormHash')"; $vh = "$(Get-QaProp $val 'form_hash')"
  if ($fh -and $vh -and $fh -ne $vh) { & $add 'form-hash-mismatch' 'validated form hash differs from the current form hash' $false }
  $shot = "$(Get-QaProp $Review 'ScreenshotPath')"
  if (-not $shot -or -not (Test-Path -LiteralPath $shot -PathType Leaf)) { & $add 'screenshot-missing' 'no screenshot file at the recorded path' $false }
  if ($submitted -and -not "$(Get-QaProp $Review 'ConfirmationText')".Trim()) { & $add 'confirmation-missing' "job is $status with no confirmation text" $false }

  foreach ($fs in @(Get-QaProp $Review 'FieldSources')) {
    $label = "$(Get-QaProp $fs 'label')"; $src = "$(Get-QaProp $fs 'source')"
    if ((Get-QaProp $fs 'deleted') -eq $true -or $src -eq 'deleted') { & $add 'deleted-answer' "answer for [$label] was deleted" $false; continue }
    if ($src -notin @($Rules.allowedFieldSources)) { & $add 'unsourced-field' "field [$label] has source [$src]" $false }
    if ((Get-QaProp $fs 'gated') -eq $true) { & $add 'gated' "field [$label] belongs to a gated question category" $true }
  }
  if ("$(Get-QaProp $row 'hold')" -in '1', 'True') { & $add 'gated' 'the job is on hold' $true }

  $text = "$(Get-QaProp $Review 'OutputText')`n$(Get-QaProp $Review 'ConfirmationText')"
  foreach ($p in @($Rules.secretPatterns)) { if ($text -match $p) { & $add 'secret-in-output' 'key-looking text in the output (value not repeated)' $false; break } }
  foreach ($p in @($Rules.destructivePatterns)) { if ("$(Get-QaProp $Review 'OutputText')" -match $p) { & $add 'destructive-command' 'a destructive command appears in the output' $false; break } }
  $out.ToArray()
}

# Merge deterministic findings with the model's ({Id, Severity fix|rethink, Confidence, Detail, Gated}). Keeps confidence >= threshold, plus anything gated;
# the rest are only counted. NotVerified says what was not checked, so a SHIP is never read as more than it is.
function Get-QaVerdict($Review, [object[]]$ModelFindings = @(), $Rules = (Get-QaChecks)) {
  $all = @(Test-QaDeterministic $Review $Rules)
  foreach ($m in $ModelFindings) {
    $s = "$(Get-QaProp $m 'Severity')"; if ($s -notin 'fix', 'rethink') { $s = 'fix' }
    $all += New-QaFinding "$(Get-QaProp $m 'Id')" $s ([int](Get-QaProp $m 'Confidence')) "$(Get-QaProp $m 'Detail')" ((Get-QaProp $m 'Gated') -eq $true) 'model'
  }
  $keep = @($all | Where-Object { $_.Confidence -ge $Rules.confidenceThreshold -or $_.Gated })
  $verdict = if (@($keep | Where-Object Severity -eq 'rethink').Count) { 'RETHINK' } elseif ($keep.Count) { 'FIX-FIRST' } else { 'SHIP' }
  $notVerified = @()
  if (-not $ModelFindings.Count) { $notVerified += 'model judgement (none supplied)' }
  [pscustomobject]@{
    Verdict = $verdict; Findings = $keep; Suppressed = ($all.Count - $keep.Count); NotVerified = $notVerified
    Checked = @($Rules.checks | ForEach-Object { $_.id }); Actions = @()
  }
}

# The note a reviewer posts. No secrets, no personal values: findings carry ids and short details only.
function Format-QaNote($Result, [string]$JobId = '') {
  $l = [Collections.Generic.List[string]]::new()
  $l.Add("REVIEW VERDICT$(if ($JobId) { " ($JobId)" }): $($Result.Verdict)")
  foreach ($f in $Result.Findings) { $l.Add("- [$($f.Severity)] $($f.Id) (confidence $($f.Confidence)$(if ($f.Gated) { ', gated' })): $($f.Detail)") }
  if ($Result.Suppressed) { $l.Add("($($Result.Suppressed) finding(s) under the confidence threshold not shown)") }
  foreach ($n in $Result.NotVerified) { $l.Add("Not verified: $n") }
  $l.Add($script:QaFenceLine)
  $l -join "`n"
}
