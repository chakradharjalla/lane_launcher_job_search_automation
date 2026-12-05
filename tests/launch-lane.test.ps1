#Requires -Version 7.0
# Tests for engine/launch-lane.ps1 run AS A SCRIPT, in -DryRun, -TickOnly and guard-exit modes only, with JOBPILOT_HOME pointed at a temp folder.
# A guard that is met before the RAM floor needs no injected RAM, so these runs never wait. The rest of the guard order is covered in-process by launcher.test.ps1.
# `claude` and `opencode` are never invoked: a shim of each sits first on PATH, and the last check fails if one ran. No ledger is created, no network is touched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$Engine = (Resolve-Path (Join-Path $PSScriptRoot '../engine')).Path
$Script = Join-Path $Engine 'launch-lane.ps1'
. Import-UnderTest (Join-Path $Engine 'lib/lock.lib.ps1')
. Import-UnderTest (Join-Path $Engine 'lib/backend.lib.ps1')
. Import-UnderTest (Join-Path $Engine 'lib/runlog.lib.ps1')
$pwsh = (Get-Process -Id $PID).Path

$apiVars = 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'JOBPILOT_CLAUDE_TOKEN', 'JOBPILOT_HOME'
$savedEnv = @{}; foreach ($v in $apiVars + 'PATH') { $savedEnv[$v] = [Environment]::GetEnvironmentVariable($v) }
foreach ($v in $apiVars) { [Environment]::SetEnvironmentVariable($v, $null) }
$Scratch = New-TestScratch 'll'
$Shim = Join-Path $Scratch 'shim'; $null = New-Item -ItemType Directory -Path $Shim
foreach ($n in 'claude', 'opencode') {
  [IO.File]::WriteAllText((Join-Path $Shim "$n.cmd"), "@echo called>>`"%~dp0marker.txt`"`r`n")
  [IO.File]::WriteAllText((Join-Path $Shim $n), "#!/bin/sh`necho called >> `"`$(dirname `"`$0`")/marker.txt`"`n")
  if (-not $IsWindows) { & chmod +x (Join-Path $Shim $n) }
}
$env:PATH = $Shim + [IO.Path]::PathSeparator + $env:PATH
$Homes = [Collections.Generic.List[string]]::new()
function New-LaneHome([string]$Lane = 'discover') {
  $h = New-TestScratch 'lh'; $Homes.Add($h)
  foreach ($d in 'briefs', 'state', 'logs') { $null = New-Item -ItemType Directory -Force -Path (Join-Path $h $d) }
  [IO.File]::WriteAllText((Join-Path $h "briefs/$Lane.md"), "LANE BRIEF $Lane current as of 2026-12-04`n`n## Does`n- work`n")
  $h
}
function Invoke-Script([string]$Home_, [string[]]$ScriptArgs) {
  $env:JOBPILOT_HOME = $Home_
  try { $o = & $pwsh -NoProfile -NonInteractive -File $Script @ScriptArgs 2>&1 | Out-String; [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $o } } finally { $env:JOBPILOT_HOME = $null }
}
function Get-RunLines([string]$Home_) { $p = Join-Path $Home_ 'logs/run.log'; if (Test-Path -LiteralPath $p) { , @(Get-Content -LiteralPath $p) } else { , @() } }
function Get-Tree([string]$Dir) { (@(Get-ChildItem -LiteralPath $Dir -Recurse -Force | ForEach-Object { "$($_.FullName)|$(if ($_ -is [IO.FileInfo]) { $_.Length } else { 0 })|$(if ($_ -is [IO.FileInfo]) { $_.LastWriteTimeUtc.Ticks } else { 0 })" } | Sort-Object)) -join "`n" }

# ---- the script's own surface
$common = [Management.Automation.PSCmdlet]::CommonParameters + [Management.Automation.PSCmdlet]::OptionalCommonParameters
Check 'the script takes only -Lane, -DryRun, -TickOnly and -ForceRun (nothing that could widen a limit)' { (@((Get-Command $Script).Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)) -join ',' } 'DryRun,ForceRun,Lane,TickOnly'
$vs = @((Get-Command $Script).Parameters['Lane'].Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] })[0].ValidValues
Check 'the lane names of the launcher, the backend lib and the fence agree' { (($vs | Sort-Object) -join ',') -eq (($LaneNames | Sort-Object) -join ',') } True
Check 'every launcher lane is known to the fence (an unknown lane would throw)' { $bad = 0; . (Join-Path $Engine 'lib/fence.lib.ps1'); foreach ($l in $vs) { try { $null = Get-LaneAllowedTools -Lane $l } catch { $bad++ } }; $bad } 0
Check 'the lane names of the scheduler registration are the launcher lanes without review' {
  $rv = @((Get-Command (Join-Path $Engine 'register/register-task.ps1')).Parameters['Lane'].Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] })[0].ValidValues
  (($rv | Sort-Object) -join ',') -eq ((@($vs | Where-Object { $_ -ne 'review' }) | Sort-Object) -join ',')
} True
Check 'the OpenCode adapter takes the same lane names' { $av = @((Get-Command (Join-Path $Engine 'opencode/opencode-session.ps1')).Parameters['Lane'].Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] })[0].ValidValues; (($av | Sort-Object) -join ',') -eq (($vs | Sort-Object) -join ',') } True
Check 'an unknown lane is refused with a non-zero exit' { $h = New-LaneHome; (Invoke-Script $h @('-Lane', 'nope')).Exit -ne 0 } True

# ---- guard exits: one line, exit 0, no model
foreach ($sw in @(@('engine-off', 'engine-off.txt'), @('discover-pause', 'discover-pause.txt'))) {
  $h = New-LaneHome; $null = New-Item -ItemType File -Path (Join-Path $h "state/$($sw[1])")
  $o = Invoke-Script $h @('-Lane', 'discover')
  Check "$($sw[1]): exit 0 and exactly one skipped-killswitch line with cause=$($sw[0])" { "$($o.Exit)/$((Get-RunLines $h).Count)/$((Get-RunLines $h)[0] -match "lane=discover status=skipped-killswitch .*cause=$($sw[0])$")" } '0/1/True'
}
$h = New-LaneHome
$env:ANTHROPIC_API_KEY = 'FAKEKEY-do-not-log'
try { $o = Invoke-Script $h @('-Lane', 'discover') } finally { $env:ANTHROPIC_API_KEY = $null }
Check 'a metered key in the environment: skipped-killswitch cause=apikey-env:ANTHROPIC_API_KEY, the value is never logged or printed' { "$($o.Exit)/$((Get-RunLines $h)[0] -match 'status=skipped-killswitch .*cause=apikey-env:ANTHROPIC_API_KEY$')/$(($o.Out + (Get-Content -Raw (Join-Path $h 'logs/run.log'))) -match 'FAKEKEY')" } '0/True/False'
$h = New-LaneHome
$lk = Open-LaneLock (Get-LaneLockPath 'discover' (Join-Path $h 'state'))
try { $o = Invoke-Script $h @('-Lane', 'discover') } finally { Close-LaneLock $lk (Get-LaneLockPath 'discover' (Join-Path $h 'state')) }
Check 'a held lane lock: exit 0, one skipped-lockheld line' { "$($o.Exit)/$((Get-RunLines $h).Count)/$((Get-RunLines $h)[0] -match 'status=skipped-lockheld')" } '0/1/True'

# ---- dry run
$h = New-LaneHome 'score'
[IO.File]::WriteAllText((Join-Path $h 'state/lane-backend.txt'), "backend=max`n")   # the shipped default is free; this dry run is about the printout on the plan
$before = Get-Tree $h
$o = Invoke-Script $h @('-Lane', 'score', '-DryRun')
Check 'dry run: exit 0' { $o.Exit } 0
Check 'dry run: says nothing was started, no lock, no log line' { $o.Out -match 'DRY RUN: no session started, no lock taken, no file written, no run.log line' } True
Check 'dry run: prints the lane, home, brief identity, prompt length and sha, first 200 characters, RAM, disk and backend' {
  $t = $o.Out; @('lane\s+: score', [regex]::Escape($h), 'brief\s+: 2026-12-04\.[0-9a-f]{6}', 'amendments\s+: none', 'prompt\s+: \d+ chars, sha256\[0\.\.12\]=[0-9a-f]{12}', 'first 200 chars\s+: ', 'free RAM\s+: \d+ MB', 'free disk\s+: [\d.]+ GB', 'backend\s+: max') |
    Where-Object { $t -notmatch $_ } | ForEach-Object { $_ }
} ''
$hf = New-LaneHome 'score'
$of = Invoke-Script $hf @('-Lane', 'score', '-DryRun')
Check 'dry run on a home with no lane-backend.txt: the default backend is the free pool (opencode), not the plan' { $of.Out -match 'backend\s+: opencode' } True
Check 'dry run: prints a verdict for every guard' { $t = $o.Out; @('engine-off', 'lane-pause', 'submit-guard', 'api-key-env', 'lane-lock', 'ram-floor', 'disk-floor', 'day-cap', 'standing-frame', 'brief', 'stand-down', 'world-fingerprint', 'census', 'pull', 'backend' | Where-Object { $t -notmatch "guard $_\s*:" }).Count } 0
Check 'dry run: reports that a home with no ledger would stop at the census, and starts nothing' { $o.Out -match 'guard census\s*: STOP failed \(cause census-error\)' } True
Check 'dry run: writes no run.log line and no file (the tree is unchanged, no ledger was created)' { "$((Get-RunLines $h).Count)/$((Get-Tree $h) -eq $before)/$(Test-Path (Join-Path $h 'ledger.db'))" } '0/True/False'
$h = New-LaneHome 'apply-run'
$o = Invoke-Script $h @('-Lane', 'apply-run', '-DryRun')
Check 'dry run: apply-run needs no submit-guard-ok.txt (no lane holds a click tool): the guard passes and no run would log submit-guard-missing' { ($o.Out -match 'guard submit-guard\s*: pass - lane has no click tool') -and ($o.Out -notmatch 'submit-guard-missing') } True
$h = New-LaneHome
$null = New-Item -ItemType File -Path (Join-Path $h 'state/engine-off.txt')
$o = Invoke-Script $h @('-Lane', 'discover', '-DryRun')
Check 'dry run with engine-off.txt present: exit 0, says it would log skipped-killswitch, writes no run.log line' { "$($o.Exit)/$($o.Out -match 'a real run would log skipped-killswitch cause=engine-off')/$((Get-RunLines $h).Count)" } '0/True/0'

# ---- tick only
$h = New-LaneHome
$o = Invoke-Script $h @('-Lane', 'discover', '-TickOnly')
Check 'tick only: exit 0 and one line on the screen' { "$($o.Exit)/$($o.Out -match 'lane=discover fp=\S+ changed=\S+ workable=unknown decision=')" } '0/True'
Check 'tick only: exactly one line in logs/ticks.log' { @(Get-Content (Join-Path $h 'logs/ticks.log')).Count } 1
Check 'tick only: no run.log line, no lock file, no tick state, no ledger' { "$((Get-RunLines $h).Count)/$(Test-Path (Get-LaneLockPath 'discover' (Join-Path $h 'state')))/$(Test-Path (Join-Path $h 'state/tick-discover.json'))/$(Test-Path (Join-Path $h 'ledger.db'))" } '0/False/False/False'

Check 'claude and opencode were never started (their PATH shims did not run)' { Test-Path (Join-Path $Shim 'marker.txt') } False
foreach ($v in $apiVars + 'PATH') { [Environment]::SetEnvironmentVariable($v, $savedEnv[$v]) }
Remove-TestScratch $Scratch; foreach ($hh in $Homes) { Remove-TestScratch $hh }
Complete-Test
