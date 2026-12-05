#Requires -Version 7.0
<#
.SYNOPSIS
  Owner tool: turn a kill switch on or off, or show its state. A switch is a marker file in $JOBPILOT_HOME/state; presence = on.
.DESCRIPTION
  -Name engine    -> engine-off.txt      stops every lane start
  -Name apply     -> apply-off.txt       stops every submission (the door checks it)
  -Name opencode  -> opencode-off.txt    stops the free backend
  -Name <lane>    -> <lane>-pause.txt    pauses one lane
  Any other name is refused. This script writes or removes exactly those files and nothing else.
.EXAMPLE
  pwsh -NoProfile -File engine/kill-switch.ps1 -Name apply -On
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
  [Parameter(Mandatory)][ValidateSet('engine', 'apply', 'opencode', 'discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')][string]$Name,
  [Parameter(ParameterSetName = 'On', Mandatory)][switch]$On,
  [Parameter(ParameterSetName = 'Off', Mandatory)][switch]$Off,
  [Parameter(ParameterSetName = 'Status')][switch]$Status
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
$file = switch ($Name) { 'engine' { 'engine-off.txt' } 'apply' { 'apply-off.txt' } 'opencode' { 'opencode-off.txt' } default { "$Name-pause.txt" } }
$state = Get-LaneStateDir
$path = Join-Path $state $file
if ($On) {
  $null = New-Item -ItemType Directory -Force -Path $state
  [IO.File]::WriteAllText($path, "set $((Get-Date).ToString('o')) by the owner (kill-switch.ps1)`n", [Text.UTF8Encoding]::new($false))
}
elseif ($Off) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
"$Name : $(if (Test-Path -LiteralPath $path) { 'ON' } else { 'off' }) ($path)"
