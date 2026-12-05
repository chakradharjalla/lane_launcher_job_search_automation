#Requires -Version 7.0
# Per-lane single-instance lock (an OS file handle, so a crash frees it) and the RAM floor with a bounded wait.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')

$tmp = New-TestScratch 'lock'
$lib = (Resolve-Path (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')).Path

# ---------------------------------------------------------------- lock
$p = Get-LaneLockPath 'discover' $tmp
Check 'lock path is <state>/<lane>.lock' { $p } (Join-Path $tmp 'discover.lock')
$h1 = Open-LaneLock $p
Check 'a free lock is taken' { $null -ne $h1 } 'True'
Check 'a second open in the same process is refused (returns null)' { $null -eq (Open-LaneLock $p) } 'True'
Check 'Test-LaneLockHeld sees the held lock' { Test-LaneLockHeld $p } 'True'
Close-LaneLock $h1 $p
Check 'after release the file is gone and the lock is free' { "$(Test-Path -LiteralPath $p)/$(Test-LaneLockHeld $p)" } 'False/False'
Check 'the probe leaves no lock file behind' { Test-Path -LiteralPath $p } 'False'
Check 'a lock in a state folder that does not exist yet is created there' { $q = Join-Path (Join-Path $tmp 'new') 'x.lock'; $h = Open-LaneLock $q; $ok = [bool]$h; Close-LaneLock $h $q; $ok } 'True'
Check 'two lanes do not block each other' { $a = Open-LaneLock (Get-LaneLockPath 'score' $tmp); $b = Open-LaneLock (Get-LaneLockPath 'tailor' $tmp); $r = [bool]($a -and $b); Close-LaneLock $a; Close-LaneLock $b; $r } 'True'

# another process holds it; killing that process (a crash) frees it
$psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
foreach ($a in '-NoProfile', '-Command', ". '$($lib.Replace("'", "''"))'; `$h = Open-LaneLock '$($p.Replace("'", "''"))'; if (`$h) { 'HELD' } else { 'REFUSED' }; Start-Sleep -Seconds 60") { $psi.ArgumentList.Add($a) }
$psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true; $psi.UseShellExecute = $false
$child = [Diagnostics.Process]::Start($psi)
$said = $child.StandardOutput.ReadLine()
Check 'a child process took the lock' { $said } 'HELD'
Check 'the parent is refused while the child holds it' { $null -eq (Open-LaneLock $p) } 'True'
Check 'the probe reports held' { Test-LaneLockHeld $p } 'True'
$child.Kill($true); $null = $child.WaitForExit(10000)
Check 'after the holder is killed (a crash) the lock is free again' { $h = Open-LaneLock $p; $ok = [bool]$h; Close-LaneLock $h $p; $ok } 'True'

# ---------------------------------------------------------------- RAM floor
Check 'constants: floor 800 MB, wait up to 5 min, 8 runs a day' { "$script:LaneRamFloorMb/$script:LaneRamWaitMaxMin/$script:LaneMaxRunsPerDay" } '800/5/8'
Check 'the live reading is a positive number of MB' { [bool]((Get-FreeMb) -gt 0) } 'True'
function Sim([double[]]$Seq, [int]$Min, [int]$Wait) {   # a free-RAM reading per call (the last one repeats) and a sleep that only counts
  $st = @{ i = 0; sleeps = 0 }
  $get = { $v = $Seq[[math]::Min($st.i, $Seq.Count - 1)]; $st.i++; $v }.GetNewClosure()
  $sl = { param($s) $st.sleeps++ }.GetNewClosure()
  [pscustomobject]@{ Free = (Wait-FreeRam $Min $Wait $get $sl); Sleeps = $st.sleeps }
}
Check 'enough RAM at once: returns the reading, no sleep' { $r = Sim @(2000) 800 5; "$($r.Free)/$($r.Sleeps)" } '2000/0'
Check 'low, then enough: returns the first reading at or above the floor after 2 sleeps' { $r = Sim @(500, 600, 900) 800 5; "$($r.Free)/$($r.Sleeps)" } '900/2'
Check 'never enough: gives up after the bounded wait with the last reading' { $r = Sim @(500) 800 5; "$($r.Free)/$($r.Sleeps)" } '500/5'
Check 'exactly the floor is enough' { (Sim @(800) 800 5).Sleeps } '0'
Check 'a wait of 0 never sleeps, even when RAM is low' { $r = Sim @(100) 800 0; "$($r.Free)/$($r.Sleeps)" } '100/0'
Check 'the sleep step is 60 seconds' { $script:got = 0; $null = Wait-FreeRam 800 1 { 100 } { param($s) $script:got = $s }; $script:got } '60'

Remove-TestScratch $tmp
Complete-Test
