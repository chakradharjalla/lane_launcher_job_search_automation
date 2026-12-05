#Requires -Version 7.0
<#
.SYNOPSIS
  Offline readiness check. Prints PASS / WARN / FAIL / SKIP per line; exit 1 when any line is FAIL, else 0. No network, no model call, nothing is changed.
.DESCRIPTION
  Tools (pwsh, python, node, opencode, git), the number of local (Ollama) models in the pool (a WARN under two: every personal-data lane runs on a local model only, and verify must use a different model than apply-run), free RAM and disk against the floors, the job-search home (exists, outside any git work tree), queue/gates.json
  (loads, every entry has a source), engine/standing-frame.md, state/submitter.txt (a WARN when autoSubmit is on and none is set), the kill-switch files, API-key variables (a lane must run on the owner's plan, never on a
  metered key), and scheduled tasks named JobPilot-* that are not disabled (Windows only).
  Every probe is injectable through -Probe (name -> scriptblock) so a test needs no real machine state.
#>
[CmdletBinding()]
param([string]$HomeDir = '', [string]$GatesPath = '', [string]$FramePath = '', [string]$PoolPath = '', [hashtable]$Probe = @{})
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/disk.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/gates.lib.ps1')
. (Join-Path $PSScriptRoot 'lib/backend.lib.ps1')   # Get-OpencodePool, Get-ModelClass

$script:PreflightLanes = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')
$script:PreflightKeyVars = @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'OPENAI_API_KEY', 'OPENROUTER_API_KEY')

function New-PreflightFinding([string]$Level, [string]$Check, [string]$Detail) { [pscustomobject]@{ Level = $Level; Check = $Check; Detail = $Detail } }

# Default probes; a caller replaces any of them by name.
function Get-PreflightProbes([hashtable]$Override = @{}) {
  $p = @{
    PwshVersion   = { $PSVersionTable.PSVersion }
    PythonVersion = { foreach ($n in 'python', 'python3') { $o = try { (& $n --version 2>&1 | Out-String) } catch { '' }; if ($o -match 'Python (\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] } }; $null }
    Command       = { param($n) [bool](Get-Command $n -ErrorAction SilentlyContinue) }
    FreeMb        = { Get-FreeMb }
    FreeDiskGb    = { param($path) Get-FreeDiskGb $path }
    InGitTree     = { param($path) $d = [IO.DirectoryInfo]::new($path); while ($d) { if (Test-Path -LiteralPath (Join-Path $d.FullName '.git')) { return $true }; $d = $d.Parent }; $false }
    EnvVar        = { param($n) [Environment]::GetEnvironmentVariable($n) }
    IsWindows     = { [bool]$IsWindows }
    LocalModels   = { param($path) @((Get-OpencodePool $path).Usable | Where-Object { (Get-ModelClass $_) -eq 'local' }).Count }
    Tasks         = { @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'JobPilot-*' } | ForEach-Object { [pscustomobject]@{ Name = $_.TaskName; State = "$($_.State)" } }) }
  }
  foreach ($k in $Override.Keys) { $p[$k] = $Override[$k] }
  $p
}

function Get-PreflightFindings([string]$HomeDir = '', [string]$GatesPath = '', [string]$FramePath = '', [hashtable]$Probe = @{}, [string]$PoolPath = '') {
  $pr = Get-PreflightProbes $Probe
  if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
  if (-not $FramePath) { $FramePath = Join-Path $PSScriptRoot 'standing-frame.md' }
  if (-not $PoolPath) { $PoolPath = $OpencodePoolFile }
  $f = [Collections.Generic.List[object]]::new()
  $add = { param($l, $c, $d) $f.Add((New-PreflightFinding $l $c $d)) }

  # tools
  $v = & $pr.PwshVersion
  if ($v -and $v.Major -ge 7) { & $add 'PASS' 'pwsh' "version $v" } else { & $add 'FAIL' 'pwsh' "PowerShell 7 or newer is required, found [$v]" }
  $py = & $pr.PythonVersion
  if ($py -and ($py.Major -gt 3 -or ($py.Major -eq 3 -and $py.Minor -ge 11))) { & $add 'PASS' 'python' "version $py" }
  elseif ($py) { & $add 'FAIL' 'python' "Python 3.11 or newer is required, found $py" }
  else { & $add 'FAIL' 'python' 'Python 3.11 or newer is required and was not found on PATH' }
  if (& $pr.Command 'node') { & $add 'PASS' 'node' 'found' } else { & $add 'SKIP' 'node' 'not found (optional: only tools/skill-gate.cjs needs it)' }
  if (& $pr.Command 'opencode') { & $add 'PASS' 'opencode' 'found on PATH' } else { & $add 'WARN' 'opencode' 'not on PATH: the free backend cannot start' }
  if (& $pr.Command 'git') { & $add 'PASS' 'git' 'found' } else { & $add 'FAIL' 'git' 'not found on PATH' }

  # local models: the personal-data lanes (apply-run, tailor, verify, followup, interview-prep, review) run on a LOCAL model only, and verify must use another model than apply-run
  $nLocal = [int](& $pr.LocalModels $PoolPath)
  if ($nLocal -ge 2) { & $add 'PASS' 'local-models' "$nLocal local models in the pool: verify can use a different model than apply-run" }
  elseif ($nLocal -eq 1) { & $add 'WARN' 'local-models' '1 local model in the pool: verify must use a different model than apply-run, so it refuses (opencode-verify-same-model) once apply-run used it. Pull a second Ollama model and add its ollama/<name> id to engine/opencode/models.txt, or run verify on max.' }
  else { & $add 'WARN' 'local-models' 'no local model in the pool: the personal-data lanes cannot start on the free backend (nothing sends them to a cloud model). Install Ollama, pull two models that handle tool calls and add their ollama/<name> ids to engine/opencode/models.txt, or run those lanes on max.' }

  # resources
  $mb = [int](& $pr.FreeMb)
  if ($mb -ge $script:LaneRamFloorMb) { & $add 'PASS' 'ram' "$mb MB free (floor $($script:LaneRamFloorMb) MB)" } else { & $add 'WARN' 'ram' "$mb MB free is under the $($script:LaneRamFloorMb) MB floor right now: a start would log skipped-lowram" }
  $diskPath = if (Test-Path -LiteralPath $HomeDir) { $HomeDir } else { [IO.Path]::GetTempPath() }
  $gb = [double](& $pr.FreeDiskGb $diskPath)
  switch (Get-DiskVerdict $gb) {
    'refuse' { & $add 'FAIL' 'disk' "$gb GB free is under the $DiskFloorGb GB floor: a start would log skipped-lowdisk" }
    'warn' { & $add 'WARN' 'disk' "$gb GB free is under the $DiskWarnGb GB warning level" }
    default { & $add 'PASS' 'disk' "$gb GB free (floor $DiskFloorGb GB)" }
  }

  # the home
  if (-not (Test-Path -LiteralPath $HomeDir -PathType Container)) { & $add 'FAIL' 'home' "JOBPILOT_HOME does not exist: $HomeDir" }
  elseif (& $pr.InGitTree $HomeDir) { & $add 'FAIL' 'home' "JOBPILOT_HOME is inside a git work tree: $HomeDir (the ledger and profile must never be committable)" }
  else { & $add 'PASS' 'home' "$HomeDir exists, outside git" }

  # gates and frame
  $gp = if ($GatesPath) { $GatesPath } else { Get-DefaultGatesPath }
  $g = Test-LaneGatesFile $gp
  if ($g.ok) { & $add 'PASS' 'gates' "$gp loads, every entry has a source" } else { & $add 'FAIL' 'gates' "$($g.errors -join '; ')" }
  if ((Test-Path -LiteralPath $FramePath) -and ([IO.FileInfo]::new($FramePath).Length -gt 0) -and ((Get-Content -Raw -LiteralPath $FramePath).Trim())) { & $add 'PASS' 'standing-frame' 'present and non-empty' }
  else { & $add 'FAIL' 'standing-frame' "missing or empty: $FramePath (the launcher fails closed without it)" }

  # the submitter: with autoSubmit on, the door refuses (no-submitter-configured) until state/submitter.txt holds a command, so nothing would be submitted. A WARN, not a FAIL.
  if ($g.ok) {
    $subFile = Join-Path (Get-LaneStateDir $HomeDir) 'submitter.txt'
    if (-not (Read-LaneGates $gp).AutoSubmit.Enabled) { & $add 'SKIP' 'submitter' 'autoSubmit is off in the gates: the door will not submit, so no submitter is needed' }
    elseif ((Test-Path -LiteralPath $subFile -PathType Leaf) -and (Get-Content -Raw -LiteralPath $subFile).Trim()) { & $add 'PASS' 'submitter' 'state/submitter.txt names a submitter command' }
    else { & $add 'WARN' 'submitter' 'autoSubmit is on but no submitter is configured: nothing will be submitted' }
  }

  # kill switches
  $state = Get-LaneStateDir $HomeDir
  $names = @('engine-off', 'apply-off', 'opencode-off') + @($script:PreflightLanes | ForEach-Object { "$_-pause" })
  foreach ($n in $names) {
    if (Test-Path -LiteralPath (Join-Path $state "$n.txt")) { & $add 'WARN' "kill-switch $n" 'ON (marker file present)' } else { & $add 'PASS' "kill-switch $n" 'off' }
  }

  # a metered key (value never printed)
  $set = @($script:PreflightKeyVars | Where-Object { & $pr.EnvVar $_ })
  if ($set.Count) { & $add 'WARN' 'api-key' ("SET: " + ($set -join ', ') + ' - a lane must run on your plan, not on a metered key. Unset it before any lane runs.') }
  else { & $add 'PASS' 'api-key' 'no metered API key variable set' }

  # scheduled tasks
  if (-not (& $pr.IsWindows)) { & $add 'SKIP' 'scheduled-tasks' 'Windows only' }
  else {
    $live = @(& $pr.Tasks | Where-Object { $_.State -ne 'Disabled' })
    if ($live.Count) { & $add 'WARN' 'scheduled-tasks' ("not Disabled: " + (($live | ForEach-Object { "$($_.Name) ($($_.State))" }) -join ', ')) } else { & $add 'PASS' 'scheduled-tasks' 'no JobPilot-* task is enabled' }
  }
  $f.ToArray()
}

if ($MyInvocation.InvocationName -eq '.') { return }

$findings = Get-PreflightFindings -HomeDir $HomeDir -GatesPath $GatesPath -FramePath $FramePath -Probe $Probe -PoolPath $PoolPath
$findings | ForEach-Object { '{0,-5} {1,-24} {2}' -f $_.Level, $_.Check, $_.Detail }
$bad = @($findings | Where-Object Level -eq 'FAIL').Count
"result: $(if ($bad) { "FAIL ($bad)" } else { 'ok' })"
exit ([int]($bad -gt 0))
