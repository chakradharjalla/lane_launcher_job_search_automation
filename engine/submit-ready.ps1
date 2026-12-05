#Requires -Version 7.0
<#
.SYNOPSIS
  Submit runner: asks the door which jobs are ready and runs the door once for each, up to -Max per run. It never clicks, fills or decides anything itself.
.DESCRIPTION
  The door (engine/door/apply_door.py) is the only path to a submission and it re-runs EVERY automatic check on each call: kill switch, already-submitted,
  gates, site and company exclusions, score floor, validator and verifier PASS, the same-form-hash pin, the live-form snapshot when there is one, the caps.
  This runner only turns its READY lines into door calls:
    1. state/engine-off.txt or state/apply-off.txt present: write one skipped-killswitch line and stop (exit 0).
    2. A `started` line goes to logs/run.log (budget, per-call limit, snapshot=hook or none) BEFORE anything can run long, so a run the scheduler kills
       mid-click still leaves a trace. Then python engine/door/apply_door.py --ready, keeping ONLY lines of the exact form
         READY <id> (<company>). Run exactly: python engine/door/apply_door.py --job <id> --form-hash <hash>
       whose two ids agree, whose id matches ^[A-Za-z0-9][A-Za-z0-9._:-]*$ and whose hash matches ^[0-9a-f]{8,64}$. Any other line is skipped, counted, never run.
    3. For each kept line, at most -Max (default 3): the door is started ONCE with the id and the hash as two separate arguments (a process argument list:
       no shell, no string joined into a command line). A refusal (exit 1, REFUSED ...) is normal and the loop goes on. Anything else that is not a
       submit (exit 3, NEEDS-HUMAN, a timeout, an unreadable result) stops the loop. Nothing is ever retried.
  TIME. The whole run has a budget (-BudgetSeconds, default 1500) inside the 30 minute task limit; one door call is allowed -TimeoutSeconds (default 700,
  above the door's own 600 s submitter timeout). A door call is never STARTED unless the budget left is at least the call limit plus 60 s (plus the snapshot
  limit when a snapshotter is configured). The end line says stopped-by=budget when that is why the loop stopped. A budget below one call fails at once.
  SNAPSHOT. When state/snapshotter.txt exists it holds ONE command line (parsed here without a shell: spaces separate, "double" or 'single' quotes keep
  spaces, backslashes are plain). It is run as <command> -- <job id> with -SnapshotTimeoutSeconds (default 120) and must print ONE JSON object of at most
  1 MB to stdout: {"fields": [{label, name, type, required, value, source, answer_key?}, ...]}, the live form with the values now typed in it. The object
  goes to a temp file in the state folder, the door gets --snapshot <file> and re-hashes it, compares the values and re-validates, and the file is deleted
  afterwards. A snapshotter that fails, times out, prints invalid JSON or no empty command SKIPS that job (it is never submitted without a snapshot once
  the hook is configured); a skip counts toward -Max and is named in the end line (snapshot-skipped, cause=snapshot-<word>). With no snapshotter the run
  prints "WARN snapshot-unverified: live form not re-read before submit" once and the door logs `snapshot: none`.
  The door writes logs/applications.log itself. This script writes only its own lines to logs/run.log: started, then ran, ran-idle, skipped-killswitch or failed.
  Nothing can submit until the owner points state/submitter.txt at a submitter command. Without that file this runner refuses at once in plain words
  (status failed, cause=no-submitter, exit 1) instead of looping all night: a person must press Submit, or name a submitter.
  -DryRun asks for the list and prints what it would run; it starts no door call, no snapshotter, and writes nothing.
  -Python is the interpreter (default: python/python3 from PATH). A path ending .ps1 is run with pwsh (tests use a stub that way); so is a snapshotter .ps1.
  -SimulatedCallSeconds is a test seam: every door call counts that many extra seconds on the budget clock.
.EXAMPLE
  pwsh -NoProfile -File engine/submit-ready.ps1 -DryRun
#>
[CmdletBinding()]
param(
  [string]$HomeDir = $(if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }),
  [string]$Python = '',
  [ValidateRange(1, 10)][int]$Max = 3,
  [switch]$DryRun,
  [int]$TimeoutSeconds = 700,                            # one door call: above the door's own 600 s submitter timeout
  [ValidateRange(60, 86400)][int]$BudgetSeconds = 1500,  # the whole run: inside the 30 minute task limit (register-task.ps1, RuntimeMaxSec=1800)
  [int]$SnapshotTimeoutSeconds = 120,
  [double]$SimulatedCallSeconds = 0                      # test seam
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/runlog.lib.ps1')
# shortcut: `started` is this runner's own status word; the shared list in runlog.lib.ps1 is the owner's to extend, so it is widened for this process only
$script:RunLogStatuses = @($script:RunLogStatuses) + 'started'

$stateDir = Join-Path $HomeDir 'state'
$runLog = Join-Path (Join-Path $HomeDir 'logs') 'run.log'
$door = Join-Path $PSScriptRoot 'door/apply_door.py'   # fixed: no parameter can point the runner at another script
$snapshotterFile = Join-Path $stateDir 'snapshotter.txt'   # fixed, like the submitter file the door reads
$submitterFile = Join-Path $stateDir 'submitter.txt'       # fixed: the one file that names a program allowed to click Submit
$SnapshotMaxBytes = 1000000
$started = [datetime]::UtcNow
$script:skew = 0.0
$lane = 'submit-ready'
function Get-KillSwitch { foreach ($k in 'engine-off', 'apply-off') { if (Test-Path -LiteralPath (Join-Path $stateDir "$k.txt")) { return $k } }; '' }
function Get-Elapsed { ([datetime]::UtcNow - $started).TotalSeconds + $script:skew }
function Stop-Run([string]$Status, [string]$Cause = '', [string]$Extra = '', [int]$Code = 0) {
  if ($DryRun) { "dry run: would log $Status$(if ($Cause) { " cause=$Cause" })"; exit $Code }
  $null = Write-RunLine $runLog $lane $Status '-' '-' $Code (([datetime]::UtcNow - $started).TotalSeconds) $Cause $Extra
  exit $Code
}

$kill = Get-KillSwitch
if ($kill) { Stop-Run 'skipped-killswitch' $kill }

# The plain-language gate (issue #9): a person must have named a submitter. Without one the door refuses
# every job, so this runner has nothing it can do. Say so loudly instead of looping silently all night.
function Get-SubmitterCommand {
  if (-not (Test-Path -LiteralPath $submitterFile -PathType Leaf)) { return '' }
  foreach ($line in [IO.File]::ReadAllLines($submitterFile)) {
    $t = $line.Trim()
    if ($t -and -not $t.StartsWith('#')) { return $t }
  }
  ''
}
if (-not $DryRun -and -not (Get-SubmitterCommand)) {
  Write-Output ''
  Write-Output 'NO SUBMITTER CONFIGURED - NOTHING CAN PRESS SUBMIT.'
  Write-Output 'This runner only asks the submit door which jobs are ready. With no state/submitter.txt the'
  Write-Output 'door refuses every job, so nothing is submitted. A PERSON MUST PRESS SUBMIT: either apply by'
  Write-Output 'hand to the jobs it prepared, or create state/submitter.txt naming a submitter you trust.'
  Write-Output 'The one-line contract is in docs/WIRING-GUIDE.md section 8. Nothing was submitted.'
  Write-Output ''
  Stop-Run 'failed' 'no-submitter' ' submitter=missing' 1
}

if (-not $Python) {
  $names = if ($IsWindows) { 'python', 'python3' } else { 'python3', 'python' }
  $found = Get-Command $names -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $found) { Stop-Run 'failed' 'python-not-found' '' 1 }
  $Python = $found.Source
}

# One command line to arguments, as the door does for submitter.txt: spaces separate, a "double" or 'single' quoted part keeps its spaces and loses its
# quote marks, a backslash is an ordinary character (Windows paths). No variable, no glob, no shell. $null for an unclosed quote.
function Split-CommandLine([string]$Line) {
  $out = [Collections.Generic.List[string]]::new(); $cur = [Text.StringBuilder]::new(); $q = ''; $has = $false
  foreach ($ch in $Line.ToCharArray()) {
    $c = [string]$ch
    if ($q) { if ($c -eq $q) { $q = '' } else { [void]$cur.Append($c) } }
    elseif ($c -eq '"' -or $c -eq "'") { $q = $c; $has = $true }
    elseif ([char]::IsWhiteSpace($ch)) { if ($has -or $cur.Length) { $out.Add($cur.ToString()); [void]$cur.Clear(); $has = $false } }
    else { [void]$cur.Append($c) }
  }
  if ($q) { return $null }
  if ($has -or $cur.Length) { $out.Add($cur.ToString()) }
  , $out.ToArray()
}

$hook = Test-Path -LiteralPath $snapshotterFile -PathType Leaf
$hookArgv = $null
if ($hook) { $hookArgv = Split-CommandLine ([IO.File]::ReadAllText($snapshotterFile)) }
$need = $TimeoutSeconds + 60 + $(if ($hook) { $SnapshotTimeoutSeconds } else { 0 })   # budget one job may use: its snapshot, its door call, a margin
if ($BudgetSeconds -lt $need) { Stop-Run 'failed' 'budget-below-one-call' '' 1 }
$snapMode = if ($hook) { 'hook' } else { 'none' }

if (-not $DryRun) {
  $null = Write-RunLine $runLog $lane 'started' '-' '-' '-' $null '' " budget=$BudgetSeconds timeout=$TimeoutSeconds snapshot=$snapMode"
  if (-not $hook) { 'WARN snapshot-unverified: live form not re-read before submit' }
}

# One door process: the argument list is handed to the OS as separate strings. Returns the exit code and the stdout text.
function Invoke-Door([string[]]$DoorArgs) {
  $psi = [Diagnostics.ProcessStartInfo]::new()
  if ($Python -like '*.ps1') { $psi.FileName = (Get-Process -Id $PID).Path; foreach ($a in '-NoProfile', '-NonInteractive', '-File', $Python) { $psi.ArgumentList.Add($a) } }
  else { $psi.FileName = $Python }
  $psi.ArgumentList.Add($door)
  foreach ($a in $DoorArgs) { $psi.ArgumentList.Add($a) }
  $psi.Environment['JOBPILOT_HOME'] = $HomeDir   # the door reads its state folder from here and from nowhere else
  $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $p = [Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
  $script:skew += $SimulatedCallSeconds
  if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { try { $p.Kill($true) } catch { }; return [pscustomobject]@{ Exit = 124; Out = '' } }
  $p.WaitForExit()
  [pscustomobject]@{ Exit = $p.ExitCode; Out = [string]$out.Result }
}

# The snapshotter hook for one job: <command> -- <job id>, an argument list, no shell, stdout read in pieces so a runaway cannot fill memory.
# Returns Cause '' and the JSON text, or a one-word cause: no-command, start-failed, timeout, too-big, exit-N, bad-json, not-an-object, no-fields.
function Get-Snapshot([string]$JobId) {
  $res = { param([string]$Cause, [string]$Text = '') [pscustomobject]@{ Cause = $Cause; Text = $Text } }
  if (-not $hookArgv -or $hookArgv.Count -eq 0) { return & $res 'no-command' }
  $psi = [Diagnostics.ProcessStartInfo]::new()
  if ($hookArgv[0] -like '*.ps1') { $psi.FileName = (Get-Process -Id $PID).Path; foreach ($a in '-NoProfile', '-NonInteractive', '-File') { $psi.ArgumentList.Add($a) }; $rest = $hookArgv }
  else { $psi.FileName = $hookArgv[0]; $rest = @($hookArgv | Select-Object -Skip 1) }
  foreach ($a in $rest) { $psi.ArgumentList.Add($a) }
  $psi.ArgumentList.Add('--'); $psi.ArgumentList.Add($JobId)   # "--": the id is never read as an option
  $psi.Environment['JOBPILOT_HOME'] = $HomeDir
  $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
  try { $p = [Diagnostics.Process]::Start($psi) } catch { return & $res 'start-failed' }
  $deadline = [datetime]::UtcNow.AddSeconds($SnapshotTimeoutSeconds)
  $sb = [Text.StringBuilder]::new(); $buf = [char[]]::new(8192); $cause = ''
  while ($true) {
    $t = $p.StandardOutput.ReadAsync($buf, 0, $buf.Length)
    $left = ($deadline - [datetime]::UtcNow).TotalMilliseconds
    if ($left -le 0 -or -not $t.Wait([int][Math]::Min($left, 2000000000))) { $cause = 'timeout'; break }
    if ($t.Result -le 0) { break }
    [void]$sb.Append($buf, 0, $t.Result)
    if ($sb.Length -gt $SnapshotMaxBytes) { $cause = 'too-big'; break }
  }
  if (-not $cause) { $left = ($deadline - [datetime]::UtcNow).TotalMilliseconds; if ($left -le 0 -or -not $p.WaitForExit([int][Math]::Min($left, 2000000000))) { $cause = 'timeout' } }
  if ($cause) { try { $p.Kill($true) } catch { }; return & $res $cause }
  $p.WaitForExit()
  if ($p.ExitCode -ne 0) { return & $res "exit-$($p.ExitCode)" }
  $text = $sb.ToString()
  if ([Text.Encoding]::UTF8.GetByteCount($text) -gt $SnapshotMaxBytes) { return & $res 'too-big' }
  try { $o = $text | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop } catch { return & $res 'bad-json' }
  if ($o -isnot [Collections.IDictionary]) { return & $res 'not-an-object' }
  if (-not $o.Contains('fields') -or $o['fields'] -isnot [Collections.IList]) { return & $res 'no-fields' }
  & $res '' $text
}

$list = Invoke-Door @('--ready')
if ($list.Exit -ne 0) { Stop-Run 'failed' "ready-list-exit-$($list.Exit)" '' 1 }

# The strict parse. A line that is not exactly the READY shape, or whose id or hash is not in the allowed form, is counted and never run.
$jobs = [Collections.Generic.List[object]]::new(); $bad = 0
foreach ($line in ($list.Out -split "`r?`n")) {
  if (-not $line.Trim()) { continue }
  $m = [regex]::Match($line, '^READY (?<id>\S+) \(.*\)\. Run exactly: python engine/door/apply_door\.py --job (?<id2>\S+) --form-hash (?<hash>\S+)\z')
  if (-not $m.Success) { if ($line.StartsWith('READY')) { $bad++ }; continue }
  $id = $m.Groups['id'].Value; $hash = $m.Groups['hash'].Value
  if ($id -cne $m.Groups['id2'].Value -or $id -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]*\z' -or $hash -cnotmatch '^[0-9a-f]{8,64}\z') { $bad++; continue }
  $jobs.Add([pscustomobject]@{ Id = $id; Hash = $hash })
}

$tried = 0; $submitted = 0; $refused = 0; $failedCause = ''; $stoppedBy = ''; $snapSkipped = 0; $snapCause = ''
foreach ($j in $jobs) {
  if (($tried + $snapSkipped) -ge $Max) { break }
  $kill = Get-KillSwitch
  if ($kill) { $stoppedBy = $kill; break }
  if ($DryRun) { "would run: $Python $door --job $($j.Id) --form-hash $($j.Hash)"; $tried++; continue }
  if ((Get-Elapsed) + $need -gt $BudgetSeconds) { $stoppedBy = 'budget'; break }   # never start what the task limit could cut off mid-click
  $doorArgs = @('--job', $j.Id, '--form-hash', $j.Hash); $tmp = ''
  if ($hook) {
    $snap = Get-Snapshot $j.Id
    if ($snap.Cause) {   # a hook that cannot say what the form looks like now: this job is not submitted
      $snapSkipped++; if (-not $snapCause) { $snapCause = $snap.Cause }
      "SKIP $($j.Id): snapshot-$($snap.Cause), not submitted"
      continue
    }
    $tmp = Join-Path $stateDir ('snapshot-' + [guid]::NewGuid().ToString('N') + '.json')
    [IO.File]::WriteAllText($tmp, $snap.Text, [Text.UTF8Encoding]::new($false))
    $doorArgs += '--snapshot', $tmp
  }
  $tried++
  try { $r = Invoke-Door $doorArgs } finally { if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }   # the file holds the typed answers
  if ($r.Exit -eq 0) { $submitted++; continue }
  if ($r.Exit -eq 1 -and $r.Out.TrimStart().StartsWith('REFUSED ')) { $refused++; continue }   # a plain refusal: the door changed nothing
  $failedCause = "door-exit-$($r.Exit)"; break   # exit 3, NEEDS-HUMAN, a timeout: stop, never retry
}

$extra = " ready=$($jobs.Count) tried=$tried submitted=$submitted refused=$refused bad-lines=$bad snapshot=$snapMode$(if ($snapSkipped) { " snapshot-skipped=$snapSkipped" })$(if ($stoppedBy) { " stopped-by=$stoppedBy" })"
if ($DryRun) { "dry run: $($jobs.Count) ready, $tried would run (max $Max), $bad malformed line(s) skipped"; exit 0 }
if ($failedCause) { Stop-Run 'failed' $failedCause $extra 1 }
if ($snapSkipped -and -not $tried) { Stop-Run 'failed' "snapshot-$snapCause" $extra 1 }   # every ready job was skipped: the hook is broken, say so loudly
if ($tried -eq 0 -and $stoppedBy -and $stoppedBy -ne 'budget') { Stop-Run 'skipped-killswitch' $stoppedBy $extra }
Stop-Run $(if ($tried) { 'ran' } else { 'ran-idle' }) '' $extra
