#Requires -Version 7.0
# Free-disk floor (refuse under 10 GB, warn under 20 GB) and output cap (a session that makes a text file under a watched root grow past 10 MB is
# Dot-sourced on purpose: Import-UnderTest dot-sources the library inside its own scope, so only `. Import-UnderTest` leaves the functions visible here.
# stopped and the file cut to the cap), plus the sentinel's history rule.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/disk.lib.ps1')

$scratch = New-TestScratch 'disk'
function NewDir([string]$Name) { $d = Join-Path $scratch $Name; $null = New-Item -ItemType Directory -Path $d; $d }
function NewFile([string]$Path, [long]$Bytes) { $fs = [IO.File]::Create($Path); try { $fs.SetLength($Bytes) } finally { $fs.Dispose() } }
function StartPwsh([string]$Command) {
  $psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
  foreach ($a in '-NoProfile', '-Command', $Command) { $psi.ArgumentList.Add($a) }
  $psi.CreateNoWindow = $true; $psi.UseShellExecute = $false
  [Diagnostics.Process]::Start($psi)
}

# ---------------------------------------------------------------- A. the floor verdict
Check 'constants: floor 10, warn 20, cap 10 MB' { "$DiskFloorGb/$DiskWarnGb/$OutputCapMb" } '10/20/10'
Check '0.39 GB free (a runaway-writer incident) refuses' { Get-DiskVerdict 0.39 } 'refuse'
Check '9.9 GB refuses' { Get-DiskVerdict 9.9 } 'refuse'
Check 'exactly 10 GB is a warning, not a refusal' { Get-DiskVerdict 10 } 'warn'
Check '19.9 GB warns' { Get-DiskVerdict 19.9 } 'warn'
Check 'exactly 20 GB is fine' { Get-DiskVerdict 20 } 'ok'
Check '118 GB is fine' { Get-DiskVerdict 118 } 'ok'
Check 'the live reading is a positive number' { [bool]((Get-FreeDiskGb) -gt 0) } 'True'
Check 'the live reading takes a path on the volume and agrees with the default within 1 GB' { [bool]([math]::Abs((Get-FreeDiskGb $scratch) - (Get-FreeDiskGb)) -lt 1) } 'True'

# ---------------------------------------------------------------- B. which files count as session output
$dirB = NewDir 'b'
$null = New-Item -ItemType Directory -Path (Join-Path $dirB 'sub'), (Join-Path $dirB 'node_modules'), (Join-Path $dirB '.git')
foreach ($n in 'a.md', 'sub/d.log', 'e.JSON', 'f.jsonl') { Set-Content -LiteralPath (Join-Path $dirB $n) -Value 'x' }
foreach ($n in 'b.exe', 'c.pack', 'node_modules/g.txt', '.git/h.md') { Set-Content -LiteralPath (Join-Path $dirB $n) -Value 'x' }
Check 'text output files are listed, binaries and node_modules and .git are not' { (@(Get-OutputFiles @($dirB)) | ForEach-Object { $_.Substring($dirB.Length + 1).Replace('\', '/') } | Sort-Object) -join '|' } 'a.md|e.JSON|f.jsonl|sub/d.log'
Check 'a root that does not exist is skipped without an error' { @(Get-OutputFiles @((Join-Path $scratch 'nope'))).Count } '0'
Check 'the default watched roots are the OpenCode scratch folder and the staging folder' {
  $env:JOBPILOT_HOME = Join-Path $scratch 'home'
  (Get-OutputCapRoots) -join '|' } ((Join-Path ([IO.Path]::GetTempPath()) 'opencode') + '|' + (Join-Path (Join-Path $scratch 'home') 'staging'))
Remove-Item Env:JOBPILOT_HOME

# ---------------------------------------------------------------- C. the guard: over the cap and growing is a breach, over the cap and static is not
$dirC = NewDir 'c'; $capBytes = 65536
NewFile (Join-Path $dirC 'small.md') 1000
Check 'nothing over the cap: no breach' { $g = New-OutputCapGuard @($dirC) $capBytes; $null -eq (Test-OutputCapGuard $g) } 'True'
NewFile (Join-Path $dirC 'old.md') 200000
$gOld = New-OutputCapGuard @($dirC) $capBytes
Check 'a file already over the cap at the start, not growing: no breach' { $null -eq (Test-OutputCapGuard $gOld) } 'True'
Check 'the pre-existing oversize file is recorded in the baseline' { $gOld.Baseline.Count } '1'
$fsOld = [IO.File]::Open((Join-Path $dirC 'old.md'), 'Open', 'Write', 'ReadWrite'); $fsOld.SetLength(200000 + 2MB); $fsOld.Dispose()
Check 'the same file grown by 2 MB: breach, naming the file' { (Test-OutputCapGuard $gOld).Path } (Join-Path $dirC 'old.md')
$dirC2 = NewDir 'c2'; $gNew = New-OutputCapGuard @($dirC2) $capBytes
Check 'a new file past the cap, in a folder that was clean at the start: breach naming it' { NewFile (Join-Path $dirC2 'new.md') 300000; (Test-OutputCapGuard $gNew).Path } (Join-Path $dirC2 'new.md')
Check 'the error text says so when the file could not be cut' { $b = [pscustomobject]@{ Path = '/x/a.md'; Length = 11534336 }; Format-OutputCapError $b 10485760 $false } 'OUTPUT CAP: /x/a.md reached 11 MB (cap 10 MB); the session was stopped; the file could NOT be cut (a writer outside the session still holds it)'
Check 'the error text names the file, the size and the cap' { $b = [pscustomobject]@{ Path = '/x/job0-handover.md'; Length = 11534336 }; Format-OutputCapError $b 10485760 } 'OUTPUT CAP: /x/job0-handover.md reached 11 MB (cap 10 MB); the session was stopped and the file cut to the cap'

# ---------------------------------------------------------------- D. truncation keeps the head and cuts to the cap
$dirD = NewDir 'd'; $fD = Join-Path $dirD 'big.md'
[IO.File]::WriteAllText($fD, ('HEAD-LINE' + ("`n" + ('z' * 99)) * 3000))
Check 'Limit-OutputFile cuts a file over the cap and says so' { Limit-OutputFile $fD $capBytes } 'True'
Check 'the file is exactly the cap long afterwards' { (Get-Item -LiteralPath $fD).Length } $capBytes
Check 'the head is kept for diagnosis' { ([IO.File]::ReadAllText($fD)).StartsWith('HEAD-LINE') } 'True'
Check 'a file under the cap is left alone and reports false' { NewFile (Join-Path $dirD 'tiny.md') 500; Limit-OutputFile (Join-Path $dirD 'tiny.md') $capBytes } 'False'
Check 'a file that is not there reports false, no throw' { Limit-OutputFile (Join-Path $dirD 'gone.md') $capBytes } 'False'
$dirE = NewDir 'e'; NewFile (Join-Path $dirE 'x.md') 500000; NewFile (Join-Path $dirE 'y.md') 100
Check 'the sweep with no history cuts the oversize file and only that one' { (@((Invoke-OutputCapSweep @($dirE) $capBytes).Cut) | ForEach-Object { Split-Path $_.Path -Leaf }) -join ',' } 'x.md'
Check 'after the sweep the oversize file is at the cap' { (Get-Item -LiteralPath (Join-Path $dirE 'x.md')).Length } $capBytes
# the sentinel's history rule: a file it did not see grow is left alone
$dirH = NewDir 'h'; $artifact = Join-Path $dirH 'artifact.md'; NewFile $artifact 300000
$s1 = Invoke-OutputCapSweep @($dirH) $capBytes @{}
Check 'sentinel pass 1: a 300 KB file over the cap that it never saw grow is not cut on sight' { "$(@($s1.Cut).Count)/$((Get-Item -LiteralPath $artifact).Length)" } '0/300000'
Check 'sentinel pass 1 records the file in the state' { $s1.State[$artifact] } 300000
$s2 = Invoke-OutputCapSweep @($dirH) $capBytes $s1.State
Check 'sentinel pass 2, unchanged: still not cut' { @($s2.Cut).Count } '0'
$fsH = [IO.File]::Open($artifact, 'Open', 'Write', 'ReadWrite'); $fsH.SetLength(300000 + 2MB); $fsH.Dispose()
$s3 = Invoke-OutputCapSweep @($dirH) $capBytes $s2.State
Check 'sentinel pass 3: grown by 2 MB since the last pass, so cut to the cap' { "$(@($s3.Cut).Count)/$((Get-Item -LiteralPath $artifact).Length)" } "1/$capBytes"
Check 'after the cut the state holds the cap length, so the next pass starts from there' { $s3.State[$artifact] } $capBytes
NewFile (Join-Path $dirH 'huge.md') 300000
$OutputCapEmergencyMb = 0.1   # about 105 KB for this test; the real value is restored right after
$s4 = Invoke-OutputCapSweep @($dirH) $capBytes @{}
$OutputCapEmergencyMb = 1024
Check 'a file past the emergency size is cut on first sight, even with no growth seen' { (@($s4.Cut) | ForEach-Object { Split-Path $_.Path -Leaf }) -join ',' } 'huge.md'

# ---------------------------------------------------------------- E. the watchdog stops a real runaway writer (a process appends to a file without end)
$dirF = NewDir 'f'; $runaway = Join-Path $dirF 'job0-handover-test.md'
$loop = "`$f = '$($runaway.Replace("'", "''"))'; while (`$true) { [IO.File]::AppendAllText(`$f, ('x' * 262144)); Start-Sleep -Milliseconds 50 }"
$guardF = New-OutputCapGuard @($dirF) $capBytes
$pF = StartPwsh $loop
$sw = [Diagnostics.Stopwatch]::StartNew()
$wF = $null; try { $wF = Wait-ProcessWithOutputCap $pF 60000 $guardF 300 } catch { "FAIL  watchdog threw: $($_.Exception.Message)" }
$sw.Stop()
Check 'runaway writer: the watchdog reports a breach, not a timeout' { "$($wF.TimedOut)/$($null -ne $wF.Breach)" } 'False/True'
Check 'runaway writer: the breach names the file' { $wF.Breach.Path } $runaway
Check 'runaway writer: the process is gone' { $pF.HasExited } 'True'
Check 'runaway writer: the file was cut to the cap' { (Get-Item -LiteralPath $runaway).Length } $capBytes
Check 'runaway writer: stopped within 20 seconds' { $sw.Elapsed.TotalSeconds -lt 20 } 'True'
Check 'runaway writer: the cut is reported' { $wF.Truncated } 'True'
if (-not $pF.HasExited) { Stop-Process -Id $pF.Id -Force -ErrorAction SilentlyContinue }

# a quiet process that ends by itself, and one that outlives its timeout
$dirG = NewDir 'g'; $guardG = New-OutputCapGuard @($dirG) $capBytes
$pQ = StartPwsh 'Start-Sleep -Milliseconds 600'
$wQ = Wait-ProcessWithOutputCap $pQ 30000 $guardG 200
Check 'quiet process: no timeout, no breach' { "$($wQ.TimedOut)/$($null -eq $wQ.Breach)" } 'False/True'
Check 'quiet process: its exit code is still readable' { $pQ.ExitCode } '0'
$pS = StartPwsh 'Start-Sleep -Seconds 30'
$wS = Wait-ProcessWithOutputCap $pS 1500 $guardG 200
Check 'a process that outlives the wall clock: TimedOut is true and nothing is killed by the helper' { "$($wS.TimedOut)/$($pS.HasExited)" } 'True/False'
if (-not $pS.HasExited) { Stop-Process -Id $pS.Id -Force -ErrorAction SilentlyContinue }
Check 'a null guard still honours the timeout' { $p0 = StartPwsh 'Start-Sleep -Seconds 30'; try { (Wait-ProcessWithOutputCap $p0 800 $null 200).TimedOut } finally { Stop-Process -Id $p0.Id -Force -ErrorAction SilentlyContinue } } 'True'

# ---------------------------------------------------------------- F. the sentinel script
$sentinel = Join-Path $PSScriptRoot '../engine/disk-sentinel.ps1'
Check 'the sentinel exists, loads the lib and sweeps (source text)' { $t = Get-Content -Raw -LiteralPath $sentinel; [bool]((Test-Path -LiteralPath $sentinel) -and ($t -match 'disk\.lib\.ps1') -and ($t -match 'Invoke-OutputCapSweep')) } 'True'
Check 'one sentinel pass writes the heartbeat and keeps the sizes file' {
  $home1 = NewDir 'home1'; $sd = Join-Path $home1 'sd'
  $env:JOBPILOT_HOME = $home1
  try { $null = & pwsh -NoProfile -File $sentinel -StateDir $sd } finally { Remove-Item Env:JOBPILOT_HOME }
  "$(Test-Path -LiteralPath (Join-Path $sd 'last-run.txt'))/$(Test-Path -LiteralPath (Join-Path $sd 'sizes.json'))/$LASTEXITCODE" } 'True/True/0'

Remove-TestScratch $scratch
Complete-Test
