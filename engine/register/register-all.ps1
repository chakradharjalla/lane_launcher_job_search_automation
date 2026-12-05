#Requires -Version 7.0
<#
.SYNOPSIS
  Registers EVERY lane and job in Windows Task Scheduler in one go (the one paste a new user needs). DISABLED unless you pass -Enable.

.DESCRIPTION
  Reads the lane and job names from register-task.ps1 itself (its two ValidateSet lists), so this file can never drift from it, and runs
  register-task.ps1 once per name. A task that already exists is never replaced (register-task.ps1 refuses to), so the script is safe to run again;
  with -Enable such a task is switched on, so "register first, enable later" works. Nothing here submits anything: scheduling a lane only lets it start at its time, and nothing submits until
  state/submitter.txt names a command (see README.md).

  -PlanOnly  print what would be registered; touches nothing (works on any OS).
  -Enable    also enable each task (new ones, and ones registered earlier), so it starts at its next scheduled time. Without it every task is registered DISABLED.

  Register everything, disabled : pwsh -NoProfile -File engine/register/register-all.ps1
  Register and enable           : pwsh -NoProfile -File engine/register/register-all.ps1 -Enable
  macOS / Linux                 : bash engine/register/register-all.sh [--enable]
#>
[CmdletBinding()]
param(
  [switch]$PlanOnly,
  [switch]$Enable,
  [string]$RegisterScript = '',   # tests point this at a stub
  [scriptblock]$Enabler = $null   # tests replace the one real scheduler call (Enable-ScheduledTask)
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $RegisterScript) { $RegisterScript = Join-Path $PSScriptRoot 'register-task.ps1' }
if (-not (Test-Path -LiteralPath $RegisterScript)) { Write-Host "FAIL  cannot find $RegisterScript"; exit 1 }

function Get-ValidateSet([string]$Path, [string]$ParamName) {
  $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
  $p = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $ParamName } | Select-Object -First 1
  if (-not $p) { return @() }
  $attr = $p.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' } | Select-Object -First 1
  if (-not $attr) { return @() }
  @($attr.PositionalArguments | ForEach-Object { $_.Value })
}

$lanes = Get-ValidateSet $RegisterScript 'Lane'
$jobs = Get-ValidateSet $RegisterScript 'Job'
if ($lanes.Count -eq 0 -or $jobs.Count -eq 0) { Write-Host 'FAIL  could not read the lane and job names from register-task.ps1'; exit 1 }

$pwsh = (Get-Process -Id $PID).Path
$rows = [Collections.Generic.List[object]]::new()
$todo = @($lanes | ForEach-Object { , @('Lane', $_) }) + @($jobs | ForEach-Object { , @('Job', $_) })
foreach ($t in $todo) {
  $kind = $t[0]; $name = $t[1]
  $a = @('-NoProfile', '-File', $RegisterScript, "-$kind", $name)
  if ($PlanOnly) { $a += '-PlanOnly' }
  if ($Enable) { $a += '-Enable' }
  $out = & $pwsh @a 2>&1 | Out-String
  $code = $LASTEXITCODE
  $state = if ($code -eq 0) { if ($PlanOnly) { 'planned' } elseif ($Enable) { 'registered and enabled' } else { 'registered (disabled)' } }
  elseif ($out -match 'already (exists|registered)|refus\w+ to replace') {
    if ($Enable -and -not $PlanOnly) {
      try { if ($Enabler) { & $Enabler "JobPilot-$name" } else { Enable-ScheduledTask -TaskName "JobPilot-$name" -ErrorAction Stop | Out-Null }; 'already registered, now enabled' } catch { "FAILED" }
    } else { 'already registered (left as it is)' }
  }
  else { 'FAILED' }
  $rows.Add([pscustomobject]@{ Kind = $kind.ToLowerInvariant(); Name = $name; State = $state; Detail = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) })
}

foreach ($r in $rows) { Write-Host ('{0,-5} {1,-16} {2}' -f $r.Kind, $r.Name, $r.State) }
$failed = @($rows | Where-Object { $_.State -eq 'FAILED' })
if ($failed.Count) {
  Write-Host ''
  foreach ($f in $failed) { Write-Host "FAIL  $($f.Kind) $($f.Name): $($f.Detail)" }
  exit 1
}
Write-Host ''
if ($PlanOnly) { Write-Host 'Plan only: nothing was registered.' }
elseif ($Enable) { Write-Host 'Done. Every task is enabled and starts at its next scheduled time. Nothing submits until state/submitter.txt names a command.' }
else { Write-Host 'Done. Every task is registered DISABLED. Run again with -Enable to switch them on.' }
exit 0
