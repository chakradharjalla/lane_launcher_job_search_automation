#Requires -Version 7.0
<#
.SYNOPSIS
  Registers one lane or one job in Windows Task Scheduler, DISABLED unless you pass -Enable.

.DESCRIPTION
  One script for every scheduled task (lanes: discover score tailor apply-run verify followup interview-prep; jobs: blockers gates-check
  standing-loops disk-sentinel submit-ready ats-discover weekly-analytics ghost-sweep mail-scan browser-up watchdog). Start times are staggered and never on a round time, so lanes do not start together:
  discover and score 2x daily (score after discover), tailor and apply-run hourly in business hours (09 to 16: 8 slots, the day cap
  LaneMaxRunsPerDay in lib/lock.lib.ps1; a ninth would only log skipped-daycap), verify right after apply-run, submit-ready (the submit runner that asks the door to submit what is ready) at minute 55 of each
  business hour, followup 3x daily, interview-prep 3x daily (prep.md for jobs at stage interview, debrief filing, offer briefs),
  ats-discover (the public ATS board reader, no model) five times a day, weekly-analytics (the Monday report, no model; the entry is daily and the script
  skips every other day), mail-scan (the read-only job mailbox, no model, no send), browser-up (starts the dedicated
  browser window before the lanes, no model) and ghost-sweep (closes jobs with no reply for 21 days, no model) once a day, and the watchdog (alerts on any lane or job that stopped writing to run.log, no model) hourly.
  mail-scan runs 14 minutes before ghost-sweep so the sweep reads a fresh reply index. The door's caps, not the cadence, are the real limiter.

  Runs as the current user, interactive logon only (no stored password; a headed browser needs the user session),
  limited run level, IgnoreNew on overlap, 8 hour task limit for a lane (30 minutes for a job: a hung hourly job must
  not block the next 8 hours). This script refuses to replace an existing task.

  The default is "register DISABLED", so nothing starts by accident. -Enable adds the one explicit step: after the task is
  registered and checked to be Disabled, it runs Enable-ScheduledTask for that task. With -PlanOnly it only prints that it would.

  -PlanOnly prints what would be registered and touches nothing (what the tests use; works on any OS).
  macOS and Linux: use register-launchd.sh and register-systemd.sh (same schedule; --enable there).

  Register : pwsh -NoProfile -File engine/register/register-task.ps1 -Lane discover
  Register and enable : pwsh -NoProfile -File engine/register/register-task.ps1 -Lane discover -Enable
  Enable   : Enable-ScheduledTask  -TaskName JobPilot-discover      (when it was registered without -Enable)
  Disable  : Disable-ScheduledTask -TaskName JobPilot-discover
  Remove   : Unregister-ScheduledTask -TaskName JobPilot-discover -Confirm:$false
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory, ParameterSetName = 'Lane')][ValidateSet('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep')][string]$Lane,
  [Parameter(Mandatory, ParameterSetName = 'Job')][ValidateSet('blockers', 'gates-check', 'standing-loops', 'disk-sentinel', 'submit-ready', 'ats-discover', 'weekly-analytics', 'ghost-sweep', 'mail-scan', 'browser-up', 'watchdog')][string]$Job,
  [switch]$PlanOnly,
  [switch]$Enable
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Spec: 'at:HH:MM,HH:MM' = those daily times; 'hourly:MM:H1-H2' = minute MM of every hour H1..H2.
# Keep in step with register-launchd.sh and register-systemd.sh (a test compares the expanded times). A lane never gets more slots a day
# than LaneMaxRunsPerDay (lib/lock.lib.ps1): a test holds every lane to it.
$table = @{
  'discover'       = @{ Spec = 'at:07:12,18:47';       Script = 'launch-lane.ps1';    Args = '-Lane discover'; Limit = 8 * 60 }
  'score'          = @{ Spec = 'at:07:38,19:13';       Script = 'launch-lane.ps1';    Args = '-Lane score';    Limit = 8 * 60 }
  'tailor'         = @{ Spec = 'hourly:17:9-16';       Script = 'launch-lane.ps1';    Args = '-Lane tailor';   Limit = 8 * 60 }
  'apply-run'      = @{ Spec = 'hourly:33:9-16';       Script = 'launch-lane.ps1';    Args = '-Lane apply-run'; Limit = 8 * 60 }
  'verify'         = @{ Spec = 'hourly:49:9-16';       Script = 'launch-lane.ps1';    Args = '-Lane verify';   Limit = 8 * 60 }
  'followup'       = @{ Spec = 'at:08:26,13:41,18:08'; Script = 'launch-lane.ps1';    Args = '-Lane followup'; Limit = 8 * 60 }
  'interview-prep' = @{ Spec = 'at:08:52,12:19,17:34'; Script = 'launch-lane.ps1';    Args = '-Lane interview-prep'; Limit = 8 * 60 }
  'blockers'       = @{ Spec = 'hourly:41:0-23';       Script = 'blockers.ps1';       Args = '';               Limit = 30 }
  'gates-check'    = @{ Spec = 'at:03:23';             Script = 'gates/gates-stale-check.ps1'; Args = '';               Limit = 15 }
  'standing-loops' = @{ Spec = 'hourly:07:0-23';       Script = 'launch-standing-loops.ps1'; Args = '';               Limit = 30 }
  'disk-sentinel'  = @{ Spec = 'at:02:57,08:57,14:57,20:57'; Script = 'disk-sentinel.ps1'; Args = '';       Limit = 15 }
  'submit-ready'   = @{ Spec = 'hourly:55:9-17';       Script = 'submit-ready.ps1';   Args = '';               Limit = 30 }
  'ats-discover'   = @{ Spec = 'at:06:07,10:07,14:07,18:07,22:07'; Script = 'ats-discover.ps1'; Args = '';       Limit = 15 }
  'weekly-analytics' = @{ Spec = 'at:06:43'; Script = 'weekly-analytics.ps1'; Args = '-OnlyOn Monday'; Limit = 15 }
  'ghost-sweep'    = @{ Spec = 'at:07:21'; Script = 'ghost-sweep.ps1'; Args = '';       Limit = 15 }
  'mail-scan'      = @{ Spec = 'at:07:07'; Script = 'mail-scan.ps1';   Args = '';       Limit = 15 }
  'browser-up'     = @{ Spec = 'at:07:02'; Script = 'start-browser.ps1'; Args = '';     Limit = 15 }
  'watchdog'       = @{ Spec = 'hourly:03:0-23'; Script = 'watchdog.ps1'; Args = '';    Limit = 15 }
}
function Expand-Spec([string]$Spec) {
  if ($Spec -like 'at:*') { return @($Spec.Substring(3) -split ',') }
  $p = $Spec -split ':'   # hourly, MM, H1-H2
  $h = $p[2] -split '-'
  @([int]$h[0]..[int]$h[1] | ForEach-Object { '{0:00}:{1}' -f $_, $p[1] })
}

$key = if ($PSCmdlet.ParameterSetName -eq 'Lane') { $Lane } else { $Job }
$t = $table[$key]
$name = "JobPilot-$key"
$times = Expand-Spec $t.Spec
$engineDir = Join-Path $PSScriptRoot '..'
$script = [IO.Path]::GetFullPath((Join-Path $engineDir $t.Script))
$limit = if ($t.Limit -ge 60) { "$($t.Limit / 60)h" } else { "$($t.Limit)m" }
$argLine = "-NoProfile -NonInteractive -File `"$script`"" + $(if ($t.Args) { " $($t.Args)" } else { '' })

$instructions = @(
  "  enable:  Enable-ScheduledTask  -TaskName $name"
  "  disable: Disable-ScheduledTask -TaskName $name"
  "  remove:  Unregister-ScheduledTask -TaskName $name -Confirm:`$false"
)

$enableNote = if ($Enable) { "  enable now (-Enable): would run Enable-ScheduledTask -TaskName $name after registering" }
if ($PlanOnly) {
  "PLAN ONLY (nothing is registered): task=$name state=DISABLED"
  "  times: $($times -join ',')"
  "  command: pwsh $argLine"
  "  settings: current user, interactive logon only, limited run level, IgnoreNew on overlap, limit: $limit"
  $enableNote
  $instructions
  return
}

if (-not $IsWindows) { throw 'Task Scheduler is Windows only: use register-launchd.sh (macOS) or register-systemd.sh (Linux).' }
$pwsh = (Get-Command pwsh -CommandType Application).Source
if (-not (Test-Path -LiteralPath $script)) { throw "script not found: $script" }
if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { throw "$name already exists; unregister it first." }

$today = Get-Date -Format 'yyyy-MM-dd'
# StartBoundary is written as a plain LOCAL clock time. PowerShell 7's own value is a UTC instant, which shifted every trigger by the UTC offset.
$triggers = @($times | ForEach-Object { $tr = New-ScheduledTaskTrigger -Daily -At '00:00'; $tr.StartBoundary = "${today}T${_}:00"; $tr })
$action = New-ScheduledTaskAction -Execute $pwsh -Argument $argLine -WorkingDirectory ([IO.Path]::GetFullPath($engineDir))
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes $t.Limit) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Disable
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$null = Register-ScheduledTask -TaskName $name -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Description "JobPilot $key. Registered DISABLED."
Disable-ScheduledTask -TaskName $name | Out-Null

$ns = New-Object Xml.XmlNamespaceManager((New-Object Xml.XmlDocument).NameTable)
$ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
$stored = @(([xml](Export-ScheduledTask -TaskName $name)).SelectNodes('//t:CalendarTrigger/t:StartBoundary', $ns) | ForEach-Object { $_.InnerText } | Sort-Object)
$want = @($times | ForEach-Object { "${today}T${_}:00" } | Sort-Object)
$reg = Get-ScheduledTask -TaskName $name
"{0}: state={1} triggers={2} first={3}" -f $reg.TaskName, $reg.State, $stored.Count, ($stored | Select-Object -First 1)
$instructions
if (($stored -join '|') -ne ($want -join '|')) { throw 'stored trigger times do not match the local clock times' }
if ($reg.State -ne 'Disabled') { throw "task is not Disabled (state $($reg.State))" }
# the one explicit step that lets it run: only with -Enable, and only after the task was verified Disabled above
if ($Enable -and -not $PlanOnly) { Enable-ScheduledTask -TaskName $name | Out-Null; "${name}: ENABLED (-Enable). Disable-ScheduledTask -TaskName $name stops it." }
