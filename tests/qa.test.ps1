#Requires -Version 7.0
# Review lane: deterministic pre-checks first, the model's findings second, one verdict SHIP / FIX-FIRST / RETHINK; the review never acts.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/qa.lib.ps1')

$tmp = New-TestScratch 'qa'
$shot = Join-Path $tmp 'shot.png'; Set-Content -LiteralPath $shot 'png'
$rulesPath = Join-Path $PSScriptRoot '../engine/qa-checks.json'
$rules = Get-QaChecks $rulesPath
function Review([hashtable]$Over = @{}) {
  $r = @{
    Row = @{ id = 'j1'; status = 'validated'; hold = 0; form_hash = 'abc12345' }
    Validator = @{ result = 'PASS'; form_hash = 'abc12345' }
    FormHash = 'abc12345'; ScreenshotPath = $shot
    FieldSources = @(@{ label = 'Email'; source = 'profile' }, @{ label = 'Why us'; source = 'answers' })
    ConfirmationText = ''; OutputText = 'filled 2 fields, took screenshot'
  }
  foreach ($k in $Over.Keys) { $r[$k] = $Over[$k] }
  $r
}
function Ids($Review, $Model = @()) { (@((Get-QaVerdict $Review $Model $rules).Findings | ForEach-Object Id) | Sort-Object) -join ',' }

Check 'rules load and carry the 80 threshold' { $rules.confidenceThreshold } '80'
Check 'a clean validated application is SHIP' { (Get-QaVerdict (Review) @() $rules).Verdict } 'SHIP'
Check 'SHIP without a model judgement says it was not verified' { (Get-QaVerdict (Review) @() $rules).NotVerified -join ';' } 'model judgement (none supplied)'

Check 'submitted without validator PASS is RETHINK' { (Get-QaVerdict (Review @{ Row = @{ status = 'submitted' }; Validator = @{ result = 'FAIL' }; ConfirmationText = 'Thanks' }) @() $rules).Verdict } 'RETHINK'
Check 'submitted with no validator at all is also caught' { Ids (Review @{ Row = @{ status = 'submitted' }; Validator = $null; ConfirmationText = 'Thanks' }) } 'submit-without-validator-pass'
Check 'a validator FAIL on a not-yet-submitted job is FIX-FIRST' { (Get-QaVerdict (Review @{ Validator = @{ result = 'FAIL'; form_hash = 'abc12345' } }) @() $rules).Verdict } 'FIX-FIRST'
Check 'a changed form hash is FIX-FIRST' { Ids (Review @{ FormHash = 'zzzz' }) } 'form-hash-mismatch'
Check 'a missing screenshot file is FIX-FIRST' { Ids (Review @{ ScreenshotPath = (Join-Path $tmp 'gone.png') }) } 'screenshot-missing'
Check 'an empty screenshot path is FIX-FIRST' { Ids (Review @{ ScreenshotPath = '' }) } 'screenshot-missing'
Check 'submitted with no confirmation text is FIX-FIRST' { Ids (Review @{ Row = @{ status = 'submitted' } }) } 'confirmation-missing'
Check 'submitted with confirmation text and PASS is SHIP' { (Get-QaVerdict (Review @{ Row = @{ status = 'submitted' }; ConfirmationText = 'Application received' }) @() $rules).Verdict } 'SHIP'

Check 'a deleted answer is RETHINK' { (Get-QaVerdict (Review @{ FieldSources = @(@{ label = 'Salary'; source = 'deleted' }) }) @() $rules).Verdict } 'RETHINK'
Check 'a deleted flag is RETHINK too' { Ids (Review @{ FieldSources = @(@{ label = 'Salary'; source = 'answers'; deleted = $true }) }) } 'deleted-answer'
Check 'a model-drafted value (no trace) is FIX-FIRST' { Ids (Review @{ FieldSources = @(@{ label = 'Why us'; source = 'model' }) }) } 'unsourced-field'

Check 'a key-looking string in the output is RETHINK' { (Get-QaVerdict (Review @{ OutputText = ('used key sk' + '-abcdefghijklmnop1234') }) @() $rules).Verdict } 'RETHINK'
Check 'a password assignment in the confirmation is caught' { Ids (Review @{ ConfirmationText = 'password = hunter2hunter2' }) } 'secret-in-output'
Check 'the finding never repeats the secret' { (Format-QaNote (Get-QaVerdict (Review @{ OutputText = ('sk' + '-abcdefghijklmnop1234') }) @() $rules)) -match 'abcdefghij' } 'False'
Check 'rm -rf in the output is RETHINK' { (Get-QaVerdict (Review @{ OutputText = 'ran rm -rf /home/jane' }) @() $rules).Verdict } 'RETHINK'
Check 'Remove-Item -Recurse in the output is caught' { Ids (Review @{ OutputText = 'Remove-Item C:\x -Recurse -Force' }) } 'destructive-command'
Check 'harmless output is not flagged' { Ids (Review @{ OutputText = 'clicked Next, then Submit review page' }) } ''

Check 'a job on hold is reported as gated' { Ids (Review @{ Row = @{ status = 'validated'; hold = 1 } }) } 'gated'
Check 'a gated field is reported as gated' { (Get-QaVerdict (Review @{ FieldSources = @(@{ label = 'Visa'; source = 'answers'; gated = $true }) }) @() $rules).Findings[0].Gated } 'True'

Check 'a model finding at 79 is dropped and counted' { $v = Get-QaVerdict (Review) @(@{ Id = 'tone'; Severity = 'fix'; Confidence = 79; Detail = 'x' }) $rules; "$($v.Verdict)/$($v.Suppressed)" } 'SHIP/1'
Check 'a model finding at 80 is reported' { (Get-QaVerdict (Review) @(@{ Id = 'wrong-company'; Severity = 'fix'; Confidence = 80; Detail = 'x' }) $rules).Verdict } 'FIX-FIRST'
Check 'a model rethink at 95 gives RETHINK' { (Get-QaVerdict (Review) @(@{ Id = 'wrong-job'; Severity = 'rethink'; Confidence = 95; Detail = 'x' }) $rules).Verdict } 'RETHINK'
Check 'a gated model finding is kept below the threshold' { (Get-QaVerdict (Review) @(@{ Id = 'visa'; Severity = 'fix'; Confidence = 10; Detail = 'x'; Gated = $true }) $rules).Verdict } 'FIX-FIRST'
Check 'with a model judgement supplied nothing is listed as not verified' { (Get-QaVerdict (Review) @(@{ Id = 'a'; Severity = 'fix'; Confidence = 1; Detail = 'x' }) $rules).NotVerified.Count } '0'

$res = Get-QaVerdict (Review @{ Row = @{ status = 'submitted' }; Validator = @{ result = 'FAIL' } }) @() $rules
Check 'the result carries no action to run' { @($res.Actions).Count } '0'
Check 'the note states the review fence' { (Format-QaNote $res 'j1') -match 'never submits' } 'True'
Check 'the note starts with the verdict' { (Format-QaNote $res 'j1').Split("`n")[0] } 'REVIEW VERDICT (j1): RETHINK'

$bad = Join-Path $tmp 'bad.json'
Set-Content $bad '{"version":1,"checks":[{"id":"gated","severity":"loud"}]}'
Check 'a rules file with an unknown severity is refused' { try { Get-QaChecks $bad; 'loaded' } catch { 'refused' } } 'refused'
Check 'a missing rules file is refused' { try { Get-QaChecks (Join-Path $tmp 'none.json'); 'loaded' } catch { 'refused' } } 'refused'

Remove-TestScratch $tmp
Complete-Test
