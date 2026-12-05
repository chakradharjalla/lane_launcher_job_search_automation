#Requires -Version 7.0
<#
.SYNOPSIS
  Owner tool: let a lane run again today after it hit the per-day run cap.
.DESCRIPTION
  Writes the current time into $JOBPILOT_HOME/state/daycap-reset-<lane>.txt. Get-RunsToday (lib/lock.lib.ps1) then counts only today's runs after that
  time, and ignores the marker from tomorrow on, so the reset lasts one day. run.log is not touched.
  -Clear removes the marker. The state folder is fixed to JOBPILOT_HOME on purpose: no parameter points the marker anywhere else.
.EXAMPLE
  pwsh -NoProfile -File engine/reset-daycap.ps1 -Lane apply-run
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review', 'all')][string]$Lane,
  [switch]$Clear
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
$state = Get-LaneStateDir
$pick = if ($Lane -eq 'all') { @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review') } else { @($Lane) }
foreach ($k in $pick) {
  $mark = Join-Path $state "daycap-reset-$k.txt"
  if ($Clear) { Remove-Item -LiteralPath $mark -Force -ErrorAction SilentlyContinue; "$k : reset marker removed"; continue }
  $null = New-Item -ItemType Directory -Force -Path $state
  $now = (Get-Date).ToString('o')
  [IO.File]::WriteAllText($mark, $now, [Text.UTF8Encoding]::new($false))
  "$k : runs after $now count toward today's cap again (marker $mark; ignored from tomorrow)"
}
