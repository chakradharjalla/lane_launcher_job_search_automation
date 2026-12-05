#Requires -Version 7.0
# Offline readiness check: every probe is injected, so no real machine state, network or model is needed.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/preflight.ps1')

$tmp = New-TestScratch 'preflt'
$home1 = Join-Path $tmp 'home'; $null = New-Item -ItemType Directory -Path (Join-Path $home1 'state')
$frame = Join-Path $tmp 'frame.md'; Set-Content -LiteralPath $frame 'standing frame text'
$submitter = Join-Path $home1 'state/submitter.txt'; Set-Content -LiteralPath $submitter 'pwsh -NoProfile -File submitter-example.ps1'   # the shipped gates have autoSubmit ON, so a good machine has a submitter
$gates = Join-Path $PSScriptRoot '../queue/gates.json'
$noTasks = @{ Tasks = { @() } }
$good = @{
  PwshVersion = { [version]'7.4.1' }; PythonVersion = { [version]'3.12.0' }; Command = { param($n) $true }
  FreeMb = { 4000 }; FreeDiskGb = { param($p) 120.0 }; InGitTree = { param($p) $false }
  EnvVar = { param($n) $null }; IsWindows = { $true }; Tasks = { @() }; LocalModels = { param($p) 2 }
}
function Run([hashtable]$Over = @{}, [string]$H = $home1, [string]$G = $gates, [string]$F = $frame) {
  $p = $good.Clone(); foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
  Get-PreflightFindings -HomeDir $H -GatesPath $G -FramePath $F -Probe $p
}
function Level($Findings, [string]$Check) { (@($Findings | Where-Object Check -eq $Check) | Select-Object -First 1).Level }

$r = Run
Check 'all-good machine: no FAIL' { @($r | Where-Object Level -eq 'FAIL').Count } '0'
Check 'all-good machine: no WARN' { @($r | Where-Object Level -eq 'WARN').Count } '0'
Check 'the real queue/gates.json loads with a source on every entry' { Level $r 'gates' } 'PASS'
Check 'eight lane pause switches plus three global ones are listed' { @($r | Where-Object Check -like 'kill-switch *').Count } '11'
Check 'the interview-prep pause switch is one of them' { Level $r 'kill-switch interview-prep-pause' } 'PASS'

Check 'python 3.10 is a FAIL' { Level (Run @{ PythonVersion = { [version]'3.10.9' } }) 'python' } 'FAIL'
Check 'python missing is a FAIL' { Level (Run @{ PythonVersion = { $null } }) 'python' } 'FAIL'
Check 'python 3.11 passes' { Level (Run @{ PythonVersion = { [version]'3.11.0' } }) 'python' } 'PASS'
Check 'pwsh 5 is a FAIL' { Level (Run @{ PwshVersion = { [version]'5.1.0' } }) 'pwsh' } 'FAIL'
Check 'node absent is SKIP (optional)' { Level (Run @{ Command = { param($n) $n -ne 'node' } }) 'node' } 'SKIP'
# local models: verify must run on a different model than apply-run, and every personal-data lane is local only, so fewer than two local models is a WARN
Check 'two local models: PASS' { Level $r 'local-models' } 'PASS'
Check 'one local model is WARN (verify would refuse after apply-run used it)' { $x = Run @{ LocalModels = { param($p) 1 } }; "$(Level $x 'local-models')/$(((@($x | Where-Object Check -eq 'local-models')).Detail) -match 'different')" } 'WARN/True'
Check 'no local model is WARN and says the personal-data lanes cannot run on the free backend' { $x = Run @{ LocalModels = { param($p) 0 } }; "$(Level $x 'local-models')/$(((@($x | Where-Object Check -eq 'local-models')).Detail) -match 'Ollama')" } 'WARN/True'
Check 'the default probe counts only local-class ids in the pool file (cloud ids and rejected ids do not count)' {
  $pf = Join-Path $tmp 'pool.txt'; Set-Content -LiteralPath $pf "# pool`nopencode/example-free`nollama/example:cloud`nollama/a:3b`nollama/b:7b`nfoo/bar`n"
  & (Get-PreflightProbes).LocalModels $pf } 2
Check 'a missing pool file counts zero local models (never an error)' { & (Get-PreflightProbes).LocalModels (Join-Path $tmp 'no-pool.txt') } 0
Check 'a pool of one local model is WARN through the real probe too' { $pf = Join-Path $tmp 'pool1.txt'; Set-Content -LiteralPath $pf "ollama/only:3b`n"; $x = Get-PreflightFindings -HomeDir $home1 -GatesPath $gates -FramePath $frame -PoolPath $pf -Probe @{ PwshVersion = $good.PwshVersion; PythonVersion = $good.PythonVersion; Command = $good.Command; FreeMb = $good.FreeMb; FreeDiskGb = $good.FreeDiskGb; InGitTree = $good.InGitTree; EnvVar = $good.EnvVar; IsWindows = $good.IsWindows; Tasks = $good.Tasks }; Level $x 'local-models' } 'WARN'
Check 'opencode absent is WARN' { Level (Run @{ Command = { param($n) $n -ne 'opencode' } }) 'opencode' } 'WARN'
Check 'git absent is FAIL' { Level (Run @{ Command = { param($n) $n -ne 'git' } }) 'git' } 'FAIL'

Check 'RAM under the 800 MB floor is WARN' { Level (Run @{ FreeMb = { 600 } }) 'ram' } 'WARN'
Check 'RAM at the floor passes' { Level (Run @{ FreeMb = { 800 } }) 'ram' } 'PASS'
Check 'disk under the 10 GB floor is FAIL' { Level (Run @{ FreeDiskGb = { param($p) 9.5 } }) 'disk' } 'FAIL'
Check 'disk between the floor and the warning level is WARN' { Level (Run @{ FreeDiskGb = { param($p) 15 } }) 'disk' } 'WARN'

Check 'missing home is FAIL' { Level (Run @{} (Join-Path $tmp 'nope')) 'home' } 'FAIL'
Check 'home inside a git work tree is FAIL' { Level (Run @{ InGitTree = { param($p) $true } }) 'home' } 'FAIL'
$gitHome = Join-Path $tmp 'repo/home'; $null = New-Item -ItemType Directory -Path $gitHome, (Join-Path $tmp 'repo/.git')
$real = @{}; $real.InGitTree = (Get-PreflightProbes).InGitTree
Check 'default probe finds a .git folder above the home' { Level (Run $real $gitHome) 'home' } 'FAIL'

$badGates = Join-Path $tmp 'gates.json'
$j = Get-Content -Raw $gates | ConvertFrom-Json; $j.caps.source = ''; $j | ConvertTo-Json -Depth 9 | Set-Content $badGates
Check 'a gates entry without a source is FAIL' { Level (Run @{} $home1 $badGates) 'gates' } 'FAIL'
Check 'a missing gates file is FAIL' { Level (Run @{} $home1 (Join-Path $tmp 'none.json')) 'gates' } 'FAIL'
Check 'the shipped gates have autoSubmit on, and a configured submitter passes' { Level $r 'submitter' } 'PASS'
Remove-Item -LiteralPath $submitter
$ns = Run
Check 'autoSubmit on and no state/submitter.txt is a WARN (not a FAIL): nothing will be submitted' { Level $ns 'submitter' } 'WARN'
Check 'the submitter warning says what it means' { (@($ns | Where-Object Check -eq 'submitter')).Detail } 'autoSubmit is on but no submitter is configured: nothing will be submitted'
Check 'the submitter warning is not a FAIL: the run result stays ok' { @($ns | Where-Object Level -eq 'FAIL').Count } '0'
Set-Content -LiteralPath $submitter '   '
Check 'an empty submitter.txt counts as no submitter' { Level (Run) 'submitter' } 'WARN'
Set-Content -LiteralPath $submitter 'pwsh -NoProfile -File submitter-example.ps1'
$offGates = Join-Path $tmp 'gates-off.json'
$jo = Get-Content -Raw $gates | ConvertFrom-Json; $jo.autoSubmit.enabled = $false; $jo | ConvertTo-Json -Depth 9 | Set-Content $offGates
Remove-Item -LiteralPath $submitter
Check 'autoSubmit off and no submitter: no warning (the door will not submit anyway)' { Level (Run @{} $home1 $offGates) 'submitter' } 'SKIP'
Check 'the careful example gates (autoSubmit off) load and raise no submitter warning' { Level (Run @{} $home1 (Join-Path $PSScriptRoot '../queue/gates.careful.example.json')) 'submitter' } 'SKIP'
Check 'a gates file that does not load gives a gates FAIL and no submitter line' { @((Run @{} $home1 (Join-Path $tmp 'none.json')) | Where-Object Check -eq 'submitter').Count } '0'
Set-Content -LiteralPath $submitter 'pwsh -NoProfile -File submitter-example.ps1'
Check 'a missing standing frame is FAIL' { Level (Run @{} $home1 $gates (Join-Path $tmp 'none.md')) 'standing-frame' } 'FAIL'
$empty = Join-Path $tmp 'empty.md'; Set-Content -LiteralPath $empty '  '
Check 'a blank standing frame is FAIL' { Level (Run @{} $home1 $gates $empty) 'standing-frame' } 'FAIL'

Set-Content -LiteralPath (Join-Path $home1 'state/apply-off.txt') 'stop'
$ks = Run
Check 'a kill-switch file present is listed ON' { (@($ks | Where-Object Check -eq 'kill-switch apply-off')).Detail } 'ON (marker file present)'
Check 'a kill-switch file absent is listed off' { (@($ks | Where-Object Check -eq 'kill-switch engine-off')).Detail } 'off'
Remove-Item (Join-Path $home1 'state/apply-off.txt')

$key = Run @{ EnvVar = { param($n) if ($n -eq 'OPENAI_API_KEY') { 'sk-test-0000000000' } } }
Check 'an API key variable is WARN' { Level $key 'api-key' } 'WARN'
Check 'the warning names the variable' { (@($key | Where-Object Check -eq 'api-key')).Detail -match 'OPENAI_API_KEY' } 'True'
Check 'the warning never prints the key value' { (@($key | Where-Object Check -eq 'api-key')).Detail -match 'sk-test' } 'False'

Check 'an enabled JobPilot task is WARN' { Level (Run @{ Tasks = { @([pscustomobject]@{ Name = 'JobPilot-tick'; State = 'Ready' }) } }) 'scheduled-tasks' } 'WARN'
Check 'a disabled JobPilot task passes' { Level (Run @{ Tasks = { @([pscustomobject]@{ Name = 'JobPilot-tick'; State = 'Disabled' }) } }) 'scheduled-tasks' } 'PASS'
Check 'off Windows the task check is SKIP' { Level (Run @{ IsWindows = { $false } }) 'scheduled-tasks' } 'SKIP'

# end to end: the script itself exits 1 on a FAIL and 0 otherwise (real probes, bad home -> FAIL)
$out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../engine/preflight.ps1') -HomeDir (Join-Path $tmp 'nope') 2>&1 | Out-String
Check 'script exits 1 when any line is FAIL' { $LASTEXITCODE } '1'
Check 'script prints a FAIL line for the home' { $out -match '(?m)^FAIL\s+home' } 'True'

Remove-TestScratch $tmp
Complete-Test
