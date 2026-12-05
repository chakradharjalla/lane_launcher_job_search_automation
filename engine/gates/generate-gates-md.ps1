#Requires -Version 7.0
# Generates the human-readable gates view from the machine-readable queue/gates.json.
# Usage: pwsh -NoProfile -File engine/gates/generate-gates-md.ps1 [-GatesPath ...] [-OutPath ...]
param(
  [string]$GatesPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'queue/gates.json'),
  [string]$OutPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'queue/gates.md')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/gates.lib.ps1')
$out = Write-GatesMarkdown $GatesPath $OutPath
Write-Output "wrote $out"
