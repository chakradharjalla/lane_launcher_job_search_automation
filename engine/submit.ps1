#Requires -Version 7.0
<#
.SYNOPSIS
  The submit command: turn one validated, dry-run-filled application into a submit packet and hand it to the
  submit door. Nothing is clicked here; the door is the only path to a submit and it re-runs every check.
.DESCRIPTION
  A person runs this, not a lane:
    pwsh -NoProfile -File engine/submit.ps1 -Job <id> -Snapshot <filled form.json> -Url <page url>
  It builds <home>/staging/<job>/submit-packet.json with engine/tools/build_packet.py (or reuses an existing
  packet when no snapshot is given), then runs engine/door/apply_door.py --job <id> --form-hash <hash>.
  The door refuses unless every check passes, and only it can start the submitter named in
  <home>/state/submitter.txt. Without that file this command says so plainly and starts nothing: a person
  must press Submit, or name a submitter you trust.

  -DryRun asks the door what it would do and submits nothing. A dry run works without a submitter so you can
  see the refusal.
  -Url is the page you filled; it must be the ledger's URL for the job. -Company and -Title are recorded in
  the packet for the receipt. -Resume is the file to upload when the snapshot's one file field has no value.
  Exit: the door's own exit code (0 that door call did not refuse, 1 refused, 3 usage or error); 2 for a
  missing submitter or unreadable packet, so it is never mistaken for a submit.
.EXAMPLE
  pwsh -NoProfile -File engine/submit.ps1 -Job gh-123 -Snapshot staging/gh-123/form.json -Url https://job-boards.greenhouse.io/acme/jobs/123
.EXAMPLE
  pwsh -NoProfile -File engine/submit.ps1 -Job gh-123 -DryRun
#>
[CmdletBinding()]
param(
  [string]$HomeDir = $(if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }),
  [Parameter(Mandatory)][string]$Job,
  [string]$Snapshot = '',
  [string]$Url = '',
  [string]$Company = '',
  [string]$Title = '',
  [string]$Resume = '',
  [string]$Python = '',
  [switch]$DryRun
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($Job -notmatch '^[A-Za-z0-9][A-Za-z0-9._:-]*$') { Write-Host "bad job id: $Job"; exit 2 }
if (-not $Python) {
  $names = if ($IsWindows) { 'python', 'python3' } else { 'python3', 'python' }
  $found = Get-Command $names -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $found) { Write-Host 'python not found on PATH'; exit 2 }
  $Python = $found.Source
}

$submitter = Join-Path $HomeDir 'state/submitter.txt'
$packetPath = Join-Path $HomeDir ('staging/{0}/submit-packet.json' -f ($Job -replace ':', '_'))
$formHash = ''

if ($Snapshot) {
  if (-not (Test-Path -LiteralPath $Snapshot -PathType Leaf)) { Write-Host "snapshot not found: $Snapshot"; exit 2 }
  if (-not $Url) { Write-Host '-Url is required when you pass a snapshot (the page the form was filled on)'; exit 2 }
  $buildArgs = @('-I', (Join-Path $PSScriptRoot 'tools/build_packet.py'), '--home', $HomeDir, '--job', $Job,
            '--snapshot', $Snapshot, '--url', $Url)
  if ($Company) { $buildArgs += @('--company', $Company) }
  if ($Title) { $buildArgs += @('--title', $Title) }
  if ($Resume) { $buildArgs += @('--resume', $Resume) }
  $out = & $Python @buildArgs 2>&1 | Out-String
  $code = $LASTEXITCODE
  if ($code -ne 0) {
    Write-Host $out.Trim()
    Write-Host 'The submit packet was not built. Nothing was submitted.'
    exit 2
  }
  try { $formHash = ($out | ConvertFrom-Json -ErrorAction Stop).form_hash } catch { Write-Host 'The packet builder printed no form hash. Nothing was submitted.'; exit 2 }
  Write-Host "packet written: $packetPath (form hash $($formHash.Substring(0, [Math]::Min(12, $formHash.Length)))...)"
} else {
  if (-not (Test-Path -LiteralPath $packetPath -PathType Leaf)) {
    Write-Host "no submit packet at $packetPath"
    Write-Host 'Pass -Snapshot and -Url to build one from the filled form, or run the apply-run lane first. Nothing was submitted.'
    exit 2
  }
  try { $formHash = (Get-Content -LiteralPath $packetPath -Raw | ConvertFrom-Json -ErrorAction Stop).form_hash } catch { Write-Host 'The submit packet is unreadable. Nothing was submitted.'; exit 2 }
}

# The plain-language gate (issue #9): no submitter named, nothing can press Submit.
if (-not $DryRun) {
  $named = ''
  if (Test-Path -LiteralPath $submitter -PathType Leaf) {
    foreach ($line in [IO.File]::ReadAllLines($submitter)) { $t = $line.Trim(); if ($t -and -not $t.StartsWith('#')) { $named = $t; break } }
  }
  if (-not $named) {
    Write-Host ''
    Write-Host 'NO SUBMITTER CONFIGURED - NOTHING CAN PRESS SUBMIT.'
    Write-Host 'The submit door refuses every job until a person creates state/submitter.txt naming a submitter'
    Write-Host 'you trust. Apply by hand to the job it prepared, or write that one line (docs/WIRING-GUIDE.md'
    Write-Host 'section 8) and run this command again. Nothing was submitted.'
    exit 2
  }
}

$psi = [Diagnostics.ProcessStartInfo]::new()
if ($Python -like '*.ps1') { $psi.FileName = (Get-Process -Id $PID).Path; foreach ($a in '-NoProfile', '-NonInteractive', '-File', $Python) { $psi.ArgumentList.Add($a) } }
else { $psi.FileName = $Python; $psi.ArgumentList.Add('-I') }
foreach ($a in (Join-Path $PSScriptRoot 'door/apply_door.py'), '--job', $Job, '--form-hash', $formHash) { $psi.ArgumentList.Add($a) }
if ($DryRun) { $psi.ArgumentList.Add('--dry-run') }
$psi.Environment['JOBPILOT_HOME'] = $HomeDir
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$p = [Diagnostics.Process]::Start($psi)
$outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
$p.WaitForExit()
Write-Host $outTask.Result.TrimEnd()
$err = $errTask.Result.TrimEnd()
if ($err) { Write-Host $err }
exit $p.ExitCode
