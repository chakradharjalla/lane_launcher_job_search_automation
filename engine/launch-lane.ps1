#Requires -Version 7.0
<#
.SYNOPSIS
  Starts one lane, once, under fixed safety limits. A thin wrapper: every rule lives in engine/lib/launcher.lib.ps1 and the libraries it uses.
.DESCRIPTION
  Guards, in order (each stop writes one run.log line and starts no model): engine-off.txt, <lane>-pause.txt, the submit guard (a backstop: no lane holds a click
  tool, so it passes; a lane that ever did would need state/submit-guard-ok.txt), a metered API key in the environment, the lane lock, the RAM floor, the disk floor, the day cap, the standing frame, the brief,
  a NO WORK or STAND DOWN line, an unchanged world after an idle run, the census, the pull (an empty queue is ran-idle), the backend pre-check (the default backend is the free OpenCode pool plus
  local models; backend=max in state/lane-backend.txt puts a lane on the Claude plan; fallback=max|free lets the other backend take ONE refused-before-work trigger). Then ONE session, never retried
  (the one second start is that fallback, never after a timeout, an output-cap stop, a cost stop or any tool use).
  The model flags are constants in launcher.lib.ps1: no parameter here widens them.

  -DryRun    print every guard verdict, the brief, the amendments, the prompt length and sha, and the first 200 characters; start nothing, take no lock, write nothing.
  -TickOnly  write one line to logs/ticks.log and exit; no lock, no session, no run.log line.
  -ForceRun  ignore only the "world unchanged after an idle run" skip. Every other guard still applies.

  Home: $env:JOBPILOT_HOME, else ~/.jobpilot.
.EXAMPLE
  pwsh -NoProfile -File engine/launch-lane.ps1 -Lane discover -DryRun
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')][string]$Lane,
  [switch]$DryRun,
  [switch]$TickOnly,
  [switch]$ForceRun
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($l in 'lock', 'runlog', 'tick', 'census', 'handover', 'disk', 'gates', 'queue', 'pull', 'auth', 'backend', 'fence', 'launcher') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }

$homeDir = Get-JobPilotHome
if ($TickOnly) { Invoke-LaneTickOnly $Lane $homeDir $PSScriptRoot; exit 0 }
$r = Invoke-LaneLaunch -Lane $Lane -HomeDir $homeDir -EngineDir $PSScriptRoot -DryRun:$DryRun -ForceRun:$ForceRun
$r.Report
exit $r.ExitCode
