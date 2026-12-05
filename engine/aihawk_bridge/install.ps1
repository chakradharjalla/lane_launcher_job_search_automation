<#
.SYNOPSIS
  Installs AIHawk (the required apply engine) pinned to one commit into its own virtual environment, and prints the line for state/submitter.txt.

.DESCRIPTION
  Why a virtual environment and not `uv run` at submit time: the door gives a submitter exactly one attempt. A launcher that sometimes fails
  to start (seen on Windows: "Failed to update Windows PE resources ... Access is denied") would burn that attempt before AIHawk ran.
  The submitter line printed here calls this environment's python directly: no uv, no network, no download at submit time.

  This script does NOT create state/submitter.txt (that file is the owner's go) and sets no key (ORCAROUTER_API_KEY is the owner's).
  Needs uv (https://docs.astral.sh/uv/) and Python 3.14, as in AIHawk's own run.ps1. The first install downloads a few hundred MB.

.PARAMETER Venv
  Where to create the environment. Default: <JOBPILOT_HOME>/tools/aihawk-venv (JOBPILOT_HOME defaults to ~/.jobpilot).
#>
[CmdletBinding()]
param([string]$Venv)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Sha = '2e7599c35bde81936ceb70ee4c2a1a18675d2006'   # the commit read and tested on 2026-12-05; raise it only after reading what changed
$Source = "aihawk @ https://github.com/feder-cr/Jobs_Applier_AI_Agent/archive/$Sha.tar.gz"
if (-not $Venv) {
  $jp = if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path $HOME '.jobpilot' }
  $Venv = Join-Path $jp 'tools/aihawk-venv'
}
if (-not (Get-Command uv -ErrorAction SilentlyContinue)) { throw 'uv is not installed. Get it from https://docs.astral.sh/uv/ and run this again.' }

uv venv $Venv --python 3.14
if ($LASTEXITCODE -ne 0) { throw "uv venv failed (exit $LASTEXITCODE)" }
$py = if ($IsWindows) { Join-Path $Venv 'Scripts/python.exe' } else { Join-Path $Venv 'bin/python' }
uv pip install --python $py $Source
if ($LASTEXITCODE -ne 0) { throw "uv pip install failed (exit $LASTEXITCODE)" }
$version = & $py -c 'import aihawk; print(aihawk.__version__)'
if ($LASTEXITCODE -ne 0) { throw 'the installed environment cannot import aihawk' }

$bridge = (Resolve-Path (Join-Path $PSScriptRoot 'aihawk_submitter.py')).Path
$py = (Resolve-Path $py).Path
Write-Host "AIHawk $version installed from commit $Sha into $Venv"
Write-Host ''
Write-Host 'The line for ~/.jobpilot/state/submitter.txt (create that file yourself, only when you are ready to be asked to send):'
Write-Host "  `"$py`" `"$bridge`""
Write-Host ''
Write-Host 'Dry run on one ledger job (fills the form and sends nothing; needs your ORCAROUTER_API_KEY and a CV set up by running aihawk once):'
Write-Host "  `"$py`" `"$bridge`" --dry-run -- <job id>"
