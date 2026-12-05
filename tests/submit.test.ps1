#Requires -Version 7.0
# Tests for engine/submit.ps1 (the person-run submit command): the plain-language submitter gate, the packet,
# and the hand-off to the real door. The submitter named here is a fake that records its arguments and exits
# with a scripted code, so no browser, no portal and no network is touched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$Engine = (Resolve-Path (Join-Path $PSScriptRoot '../engine')).Path
$Script = Join-Path $Engine 'submit.ps1'
$Ledger = Join-Path $Engine 'tools/ledger.py'
$py = (Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
if (-not $py) { 'FAIL  python is needed for the submit test'; exit 1 }
$Python = $py.Source
$Scratch = New-TestScratch 'sub'
$Homes = [Collections.Generic.List[string]]::new()
$Url = 'https://job-boards.greenhouse.io/acme/jobs/123'
$Fields = @(
  [ordered]@{ label = 'First name'; name = 'first_name'; type = 'text'; required = $true; value = 'Jane'; source = 'answers'; answer_key = 'contact.first' },
  [ordered]@{ label = 'Email'; name = 'email'; type = 'email'; required = $true; value = 'jane@example.com'; source = 'answers'; answer_key = 'contact.email' }
)
$n = 0

function New-Home {
  $script:n++
  $h = Join-Path $Scratch "h$($script:n)"
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h 'state'), (Join-Path $h 'logs')
  $Homes.Add($h)
  return $h
}
function Write-Snapshot([string]$Path) {
  [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject @{ fields = $Fields } -Depth 8), [Text.UTF8Encoding]::new($false))
}
function Invoke-Py([string[]]$PyArgs) { & $Python @PyArgs 2>&1 | Out-String }
function Invoke-Submit([string]$HomeDir, [string[]]$Extra) {
  $a = @('-NoProfile', '-NonInteractive', '-File', $Script, '-HomeDir', $HomeDir) + $Extra
  $out = & pwsh @a 2>&1 | Out-String
  [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
# Build the packet, put the job in the ledger with the packet's hash, record both passes, and name a fake submitter.
function Initialize-SubmitHome([string]$Name, [int]$Verdict = 0, [switch]$NoSubmitter) {
  $h = New-Home
  $snap = Join-Path $Scratch "$Name.json"; Write-Snapshot $snap
  $null = Invoke-Submit $h @('-Job', 'j1', '-Snapshot', $snap, '-Url', $Url, '-DryRun')
  $packet = Get-Content -LiteralPath (Join-Path $h 'staging/j1/submit-packet.json') -Raw | ConvertFrom-Json
  $hash = $packet.form_hash
  $job = Join-Path $Scratch "$Name-job.json"
  [IO.File]::WriteAllText($job, (@{ id = 'j1'; company = 'Acme'; title = 'Engineer'; url = $Url; site = 'greenhouse'; score = 90; status = 'queued'; form_hash = $hash } | ConvertTo-Json))
  $null = Invoke-Py @('-I', $Ledger, '--home', $h, 'init')
  $null = Invoke-Py @('-I', $Ledger, '--home', $h, 'add-job', '--json', $job)
  $null = Invoke-Py @('-I', $Ledger, '--home', $h, 'add-application', 'j1', '--form-hash', $hash)
  $null = Invoke-Py @('-I', $Ledger, '--home', $h, 'record-check', 'j1', '--kind', 'validator', '--form-hash', $hash, '--result', 'PASS')
  $null = Invoke-Py @('-I', $Ledger, '--home', $h, 'record-check', 'j1', '--kind', 'verifier', '--form-hash', $hash, '--result', 'PASS')
  $calls = Join-Path $h 'calls.txt'
  $fake = Join-Path $h 'fake.py'
  [IO.File]::WriteAllText($fake, "import sys, pathlib`npathlib.Path(r'$calls').open('a').write(' '.join(sys.argv[1:]) + '\n')`nsys.exit($Verdict)`n")
  if (-not $NoSubmitter) { [IO.File]::WriteAllText((Join-Path $h 'state/submitter.txt'), ('{0} {1}' -f $Python, $fake)) }
  [pscustomobject]@{ Home = $h; Calls = $calls; Hash = $hash }
}

try {
  # ---- a missing submitter refuses in plain words, after building the packet, and never runs the door
  $h = New-Home
  $snap = Join-Path $Scratch 'nosub.json'; Write-Snapshot $snap
  $r = Invoke-Submit $h @('-Job', 'j1', '-Snapshot', $snap, '-Url', $Url)
  Check 'no state/submitter.txt: exit 2, says plainly NO SUBMITTER CONFIGURED and that nothing can press Submit' {
    "$($r.Code)/$($r.Out -match 'NO SUBMITTER CONFIGURED')/$($r.Out -match 'NOTHING CAN PRESS SUBMIT')"
  } '2/True/True'
  Check 'the packet was still built so the prepared application is not lost' {
    Test-Path -LiteralPath (Join-Path $h 'staging/j1/submit-packet.json') -PathType Leaf
  } $true
  Check 'the door never ran: no applications.log line' { Test-Path -LiteralPath (Join-Path $h 'logs/applications.log') } $false

  # ---- a dry run works without a submitter and only reports the refusal
  $s = Initialize-SubmitHome 'dry' 0 -NoSubmitter
  $r = Invoke-Submit $s.Home @('-Job', 'j1', '-DryRun')
  Check 'a dry run without a submitter reaches the door and prints no-submitter-configured' {
    "$($r.Code)/$($r.Out -match 'no-submitter-configured')"
  } '1/True'

  # ---- the full offline path: packet -> real door -> fake submitter named in submitter.txt
  $s = Initialize-SubmitHome 'submit' 0
  $r = Invoke-Submit $s.Home @('-Job', 'j1')
  Check 'with a submitter named, the packet is reused and the door reports SUBMITTED' {
    "$($r.Code)/$($r.Out -match 'SUBMITTED j1')"
  } '0/True'
  Check 'the named submitter was called exactly once and got the door arguments (-- job hash)' {
    $lines = @(Get-Content -LiteralPath $s.Calls)
    "$($lines.Count)/$($lines[0] -match ('^-- j1 ' + $s.Hash + '$'))"
  } '1/True'

  # ---- an ambiguous exit is never retried by a second run
  $s = Initialize-SubmitHome 'amb' 1
  $r1 = Invoke-Submit $s.Home @('-Job', 'j1')
  $r2 = Invoke-Submit $s.Home @('-Job', 'j1')
  Check 'a non-zero submitter is submit-ambiguous, and a second run is refused without a second click' {
    $lines = @(Get-Content -LiteralPath $s.Calls)
    "$($r1.Code)/$($r1.Out -match 'NEEDS-HUMAN')/$($lines.Count)/$($r2.Code)/$($r2.Out -match 'needs-human|already-submitted')"
  } '1/True/1/1/True'

  # ---- usage refusals
  $h = New-Home
  $r = Invoke-Submit $h @('-Job', 'j1')
  Check 'no snapshot and no existing packet: exit 2 and a plain sentence, not a submit' { "$($r.Code)/$($r.Out -match 'no submit packet')" } '2/True'
  $r = Invoke-Submit $h @('-Job', '../escape', '-DryRun')
  Check 'a job id outside the allowed form is refused before anything runs' { "$($r.Code)/$($r.Out -match 'bad job id')" } '2/True'
} finally {
  foreach ($p in $Homes) { Remove-TestScratch $p }
  Remove-TestScratch $Scratch
}
Complete-Test
