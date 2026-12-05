#Requires -Version 7.0
# Scheduler registration: every plan says DISABLED, plan-only touches nothing, the shell variants never load/enable/start anything.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/lock.lib.ps1')   # $script:LaneMaxRunsPerDay: the day cap a schedule must fit under
$reg = Join-Path $PSScriptRoot '../engine/register'
$ps = Join-Path $reg 'register-task.ps1'
$sh = @('register-launchd.sh', 'register-systemd.sh')
$lanes = 'discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep'
$jobs = 'blockers', 'gates-check', 'standing-loops', 'disk-sentinel', 'submit-ready', 'ats-discover', 'weekly-analytics', 'ghost-sweep', 'mail-scan', 'browser-up', 'watchdog'

function Get-Plan([string]$Kind, [string]$Name, [switch]$Enable) { $a = @{ $Kind = $Name }; (& $ps @a -PlanOnly -Enable:$Enable | Out-String) }
function Get-Times([string]$Plan) { if ($Plan -match '(?m)^\s*times:\s*(\S+)') { $Matches[1] -split ',' } else { @() } }

foreach ($l in $lanes) {
  $p = Get-Plan Lane $l
  Check "plan for lane $l says DISABLED" { $p -match 'state=DISABLED' } True
  Check "plan for lane $l names the enable and remove commands" { $p.Contains("Enable-ScheduledTask  -TaskName JobPilot-$l") -and $p.Contains("Unregister-ScheduledTask -TaskName JobPilot-$l") -and ($p -match 'Disable-ScheduledTask') } True
  Check "plan for lane $l registers nothing" { $p -match 'PLAN ONLY' } True
}
foreach ($j in $jobs) {
  $p = Get-Plan Job $j
  Check "plan for job $j says DISABLED" { $p -match 'state=DISABLED' } True
  Check "plan for job $j registers nothing" { $p -match 'PLAN ONLY' } True
}

# Cadence from the guide: discover/score 2x, tailor/apply-run hourly in business hours, verify after apply-run, followup 3x; never on the hour.
$t = @{}; foreach ($l in $lanes) { $t[$l] = @(Get-Times (Get-Plan Lane $l)) }
Check 'discover runs 2x daily' { $t['discover'].Count } 2
Check 'score runs 2x daily' { $t['score'].Count } 2
Check 'followup runs 3x daily' { $t['followup'].Count } 3
Check 'interview-prep runs 3x daily, at non-round minutes, and not at the same minute as followup' { "$($t['interview-prep'].Count)/$(@($t['interview-prep'] | Where-Object { $t['followup'] -contains $_ }).Count)" } '3/0'
Check 'interview-prep is a lane: launch-lane.ps1 -Lane interview-prep, with the 8 hour limit' { $p = Get-Plan Lane 'interview-prep'; "$($p -match 'launch-lane\.ps1\" -Lane interview-prep')/$($p -match 'limit: 8h')" } 'True/True'
Check 'tailor runs hourly 09 to 16 (8 slots: the day cap)' { ($t['tailor'] | ForEach-Object { $_.Substring(0, 2) }) -join ',' } '09,10,11,12,13,14,15,16'
Check 'apply-run runs hourly 09 to 16 (8 slots: the day cap)' { ($t['apply-run'] | ForEach-Object { $_.Substring(0, 2) }) -join ',' } '09,10,11,12,13,14,15,16'
Check 'verify runs hourly 09 to 16 (8 slots: the day cap)' { ($t['verify'] | ForEach-Object { $_.Substring(0, 2) }) -join ',' } '09,10,11,12,13,14,15,16'
foreach ($l in $lanes) {
  Check "lane $l has at most as many slots a day as the day cap in lock.lib.ps1 (a slot over the cap only logs skipped-daycap)" { $t[$l].Count -le $script:LaneMaxRunsPerDay } True
}
Check 'the day cap is the value this test was written for' { $script:LaneMaxRunsPerDay } 8
Check 'verify starts after apply-run in every hour' { $ok = $true; for ($i = 0; $i -lt 8; $i++) { if ($t['verify'][$i].Substring(0, 2) -ne $t['apply-run'][$i].Substring(0, 2) -or $t['verify'][$i] -le $t['apply-run'][$i]) { $ok = $false } }; $ok } True
Check 'score starts after discover' { $t['score'][0] -gt $t['discover'][0] -and $t['score'][1] -gt $t['discover'][1] } True
Check 'no lane or job starts on a round time' {
  $all = @($lanes | ForEach-Object { $t[$_] }) + @($jobs | ForEach-Object { Get-Times (Get-Plan Job $_) })
  @($all | Where-Object { $_ -match ':(00|15|30|45)$' }).Count
} 0
Check 'submit-ready runs hourly at minute 55, 09 to 17, with a 30 minute limit' { $p = Get-Plan Job 'submit-ready'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 30m')/$($p -match 'submit-ready\.ps1')" } '09:55,10:55,11:55,12:55,13:55,14:55,15:55,16:55,17:55/True/True'
Check 'ats-discover runs at 06:07, 10:07, 14:07, 18:07 and 22:07 with a 15 minute limit, script ats-discover.ps1 and no arguments, registered DISABLED' {
  $p = Get-Plan Job 'ats-discover'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*ats-discover\.ps1"\s*$')/$($p -match 'state=DISABLED')" } '06:07,10:07,14:07,18:07,22:07/True/True/True'
Check 'weekly-analytics runs daily at 06:43 with -OnlyOn Monday (the script skips every other day), a 15 minute limit, registered DISABLED' {
  $p = Get-Plan Job 'weekly-analytics'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*weekly-analytics\.ps1" -OnlyOn Monday\s*$')/$($p -match 'state=DISABLED')" } '06:43/True/True/True'
Check 'ghost-sweep runs daily at 07:21 with a 15 minute limit, script ghost-sweep.ps1 and no arguments, registered DISABLED' {
  $p = Get-Plan Job 'ghost-sweep'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*ghost-sweep\.ps1"\s*$')/$($p -match 'state=DISABLED')" } '07:21/True/True/True'
Check 'mail-scan runs daily at 07:07 (14 minutes before ghost-sweep) with a 15 minute limit, script mail-scan.ps1 and no arguments, registered DISABLED' {
  $p = Get-Plan Job 'mail-scan'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*mail-scan\.ps1"\s*$')/$($p -match 'state=DISABLED')" } '07:07/True/True/True'
Check 'mail-scan starts before ghost-sweep so the sweep reads a fresh reply index' { $m = @(Get-Times (Get-Plan Job 'mail-scan')); $g = @(Get-Times (Get-Plan Job 'ghost-sweep')); "$($m.Count)/$($g.Count)/$($m[0] -lt $g[0])" } '1/1/True'
Check 'browser-up runs daily at 07:02 (before the first lane at 07:12) with a 15 minute limit, script start-browser.ps1 and no arguments, registered DISABLED' {
  $p = Get-Plan Job 'browser-up'; "$((Get-Times $p) -join ',')/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*start-browser\.ps1"\s*$')/$($p -match 'state=DISABLED')/$($p -match '07:02' -and ((Get-Times (Get-Plan Lane 'discover'))[0] -gt '07:02'))" } '07:02/True/True/True/True'
Check 'watchdog runs hourly at minute 03 with a 15 minute limit, script watchdog.ps1 and no arguments, registered DISABLED' {
  $p = Get-Plan Job 'watchdog'; "$((Get-Times $p).Count)/$(@((Get-Times $p) | Where-Object { $_ -notmatch ':03$' }).Count)/$($p -match 'limit: 15m')/$($p -match '(?m)-File "[^"]*watchdog\.ps1"\s*$')/$($p -match 'state=DISABLED')" } '24/0/True/True/True'
Check 'the 8 hour limit is stated for lanes' { (Get-Plan Lane tailor) -match 'limit: 8h' } True

# -Enable: the default still registers DISABLED; -Enable adds one explicit step, and a plan only says it would
Check 'a default plan does not say it will enable anything' { (Get-Plan Lane tailor) -notmatch '(?i)would run Enable-ScheduledTask|enable now' } True
foreach ($k in @(@('Lane', 'apply-run'), @('Job', 'submit-ready'), @('Job', 'ats-discover'), @('Lane', 'interview-prep'))) {
  $pe = Get-Plan $k[0] $k[1] -Enable
  Check "plan for $($k[1]) with -Enable says it would enable the task after registering, and registers nothing" { ($pe -match 'PLAN ONLY \(nothing is registered\)') -and ($pe -match "(?m)^\s*enable now \(-Enable\): would run Enable-ScheduledTask -TaskName JobPilot-$($k[1]) after registering") } True
  Check "plan for $($k[1]) with -Enable keeps the same times and the disable and remove instructions" { ((Get-Times $pe) -join ',') -eq ((Get-Times (Get-Plan $k[0] $k[1])) -join ',') -and $pe.Contains("Disable-ScheduledTask -TaskName JobPilot-$($k[1])") } True
}
Check 'overlap policy is IgnoreNew' { (Get-Plan Lane tailor) -match 'IgnoreNew' } True
Check 'interactive logon, limited run level' { (Get-Plan Lane tailor) -match 'interactive logon only.*limited' } True
Check 'a bad lane name is refused' { try { & $ps -Lane nope -PlanOnly *>&1 | Out-Null; 'accepted' } catch { 'refused' } } 'refused'
Check 'giving both -Lane and -Job is refused' { try { & $ps -Lane discover -Job blockers -PlanOnly *>&1 | Out-Null; 'accepted' } catch { 'refused' } } 'refused'

# Every registered job must point at a script that exists (a task that runs a missing file fails silently every hour).
foreach ($k in @($lanes | ForEach-Object { , @('Lane', $_) }) + @($jobs | ForEach-Object { , @('Job', $_) })) {
  $pl = Get-Plan $k[0] $k[1]
  Check "registered script for $($k[1]) exists on disk" { if ($pl -match '(?m)-File "([^"]+)"') { Test-Path -LiteralPath $Matches[1] -PathType Leaf } else { 'no -File in plan' } } True
}

# Code-level guarantees of the PowerShell script (comments and help removed): disabled at creation, no Enable call.
$code = ((Get-Content -Raw -LiteralPath $ps) -replace '(?s)<#.*?#>', '' -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check 'settings are created with -Disable' { $code -match 'New-ScheduledTaskSettingsSet[^\n]*-Disable\b' } True
Check 'Disable-ScheduledTask follows registration' { $code -match 'Disable-ScheduledTask -TaskName' } True
Check 'Enable-ScheduledTask is called only behind -Enable (every other mention is printed text)' { @($code -split "`n" | Where-Object { $_ -match 'Enable-ScheduledTask' -and $_ -notmatch '^\s*(Write-Host|\$enable|"|\x27)' -and $_ -notmatch '^\s*if \(\$Enable -and -not \$PlanOnly\) \{' }).Count } 0
Check 'there is exactly one real Enable-ScheduledTask call and it is guarded by -Enable' { @($code -split "`n" | Where-Object { $_ -match '^\s*if \(\$Enable -and -not \$PlanOnly\) \{.*Enable-ScheduledTask -TaskName' }).Count } 1
Check 'the Enable call comes after the Disabled-state check (a task is verified Disabled first)' { $code.IndexOf('Enable-ScheduledTask -TaskName $name |') -gt $code.IndexOf("task is not Disabled") } True
Check 'an existing task is refused, not replaced' { $code -match 'already exists' } True

# Shell variants
$bash = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $bash) { Check 'bash is available for the .sh checks (install bash to run them)' { 'missing' } 'present' }
else {
  Push-Location $reg
  # F10: the unit scripts write an ABSOLUTE pwsh into every unit and refuse to run without one. A bash that has no pwsh (WSL here) gets a stub through
  # JOBPILOT_PWSH, passed as a path with the /p flag of WSLENV. The stub sits in a folder with an apostrophe and a space on purpose. Nothing real is loaded.
  $u = New-TestScratch 'unit'; $savedU = @{}; foreach ($k in 'JOBPILOT_PWSH', 'JOBPILOT_HOME', 'JOBPILOT_UNIT_DIR', 'JOBPILOT_LAUNCHCTL', 'JOBPILOT_SYSTEMCTL', 'WSLENV') { $savedU[$k] = [Environment]::GetEnvironmentVariable($k) }
  $binU = Join-Path $u "it's my bin"; $null = New-Item -ItemType Directory -Force -Path $binU
  [IO.File]::WriteAllText((Join-Path $binU 'pwsh'), "#!/bin/sh`nexit 0`n"); if (-not $IsWindows) { & chmod +x (Join-Path $binU 'pwsh') }   # the unit scripts refuse a pwsh that is not executable
  $env:JOBPILOT_PWSH = Join-Path $binU 'pwsh'; $env:JOBPILOT_HOME = $null
  $env:WSLENV = 'JOBPILOT_PWSH/p:JOBPILOT_HOME' + $(if ($savedU['WSLENV']) { ":$($savedU['WSLENV'])" } else { '' })
  $pwshSeen = (& bash -c 'printf "%s" "$JOBPILOT_PWSH"' 2>&1 | Out-String).Trim()
  $stubPwsh = $pwshSeen.StartsWith('/') -and $pwshSeen.EndsWith("it's my bin/pwsh")
  if (-not $stubPwsh -and $IsWindows) {   # an MSYS bash (Git for Windows) takes /c/... and does not translate WSLENV paths
    $env:JOBPILOT_PWSH = '/' + $env:JOBPILOT_PWSH.Substring(0, 1).ToLowerInvariant() + ($env:JOBPILOT_PWSH.Substring(2) -replace '\\', '/')
    $pwshSeen = (& bash -c 'printf "%s" "$JOBPILOT_PWSH"' 2>&1 | Out-String).Trim(); $stubPwsh = $pwshSeen.StartsWith('/') -and $pwshSeen.EndsWith("it's my bin/pwsh") -and ((& bash -c '[ -x "$JOBPILOT_PWSH" ] && printf ok' 2>&1 | Out-String).Trim() -eq 'ok')
  }
  if (-not $stubPwsh) { $env:JOBPILOT_PWSH = $null }   # this bash finds a real pwsh on its own PATH (or the plan checks below fail and say so)
  try {
    foreach ($f in 'register-all.sh', 'schedule.lib.sh') { Check "$f passes bash -n" { & bash -n $f 2>&1 | Out-Null; $LASTEXITCODE } 0 }
    foreach ($f in $sh) {
      Check "$f passes bash -n" { & bash -n $f 2>&1 | Out-Null; $LASTEXITCODE } 0
      $lines = Get-Content -LiteralPath $f
      $verbs = @($lines | Where-Object { $_ -notmatch '^\s*#' -and $_ -match '\b(launchctl|systemctl|crontab)\b' })
      # a real scheduler verb is allowed on a non-printed line ONLY inside the enable_unit() function, which runs only for --enable
      $inFn = $false; $outside = 0
      foreach ($ln in $lines) { if ($ln -match '^enable_unit\(\) \{') { $inFn = $true; continue }; if ($inFn -and $ln -match '^\}') { $inFn = $false; continue }; if (-not $inFn -and $ln -notmatch '^\s*#' -and $ln -match '\b(launchctl|systemctl|crontab)\b' -and $ln -notmatch '^\s*say\s') { $outside++ } }
      Check "$f mentions load/enable/start verbs only in printed text, except inside enable_unit()" { $outside } 0
      Check "$f has at least one printed instruction" { $verbs.Count -gt 0 } True
      Check "$f calls enable_unit only when --enable was given and never in plan-only mode" { $txt = (Get-Content -Raw -LiteralPath $f); (@([regex]::Matches($txt, '(?m)^\s*if \[ "\$ENABLE" = 1 \]; then enable_unit; fi\s*$')).Count -eq 1) -and ($txt.IndexOf('enable_unit', $txt.IndexOf('PLAN_ONLY" = 1')) -gt $txt.IndexOf("exit 0")) } True
    }
    $lt = @{}; $st = @{}
    foreach ($l in $lanes) {
      $a = (& bash register-launchd.sh --lane $l --plan-only 2>&1 | Out-String); $b = (& bash register-systemd.sh --lane $l --plan-only 2>&1 | Out-String)
      Check "launchd plan for $l says DISABLED and not loaded" { $a -match 'DISABLED' -and $a -match 'NOT loaded' } True
      Check "systemd plan for $l says DISABLED and prints a cron fallback" { $b -match 'DISABLED' -and $b -match 'cron' } True
      Check "launchd times for $l equal the PowerShell plan" { (Get-Times $a) -join ',' } ($t[$l] -join ',')
      Check "systemd times for $l equal the PowerShell plan" { (Get-Times $b) -join ',' } ($t[$l] -join ',')
    }
    foreach ($j in $jobs) {
      $a = (& bash register-launchd.sh --job $j --plan-only 2>&1 | Out-String); $b = (& bash register-systemd.sh --job $j --plan-only 2>&1 | Out-String)
      Check "launchd plan for job $j equals the PowerShell times" { (Get-Times $a) -join ',' } ((Get-Times (Get-Plan Job $j)) -join ',')
      Check "systemd plan for job $j equals the PowerShell times (the three expansions agree)" { (Get-Times $b) -join ',' } ((Get-Times (Get-Plan Job $j)) -join ',')
      Check "both shell plans for job $j run the same script file as the PowerShell plan" { $w = if ((Get-Plan Job $j) -match '-File "([^"]+)"') { [IO.Path]::GetFileName($Matches[1]) } else { '?' }; "$($a.Contains($w))/$($b.Contains($w))" } 'True/True'
    }
    Check 'ats-discover is a job, not a lane, in the shell variants; interview-prep is a lane, not a job' { & bash register-launchd.sh --lane ats-discover --plan-only 2>&1 | Out-Null; $a = $LASTEXITCODE -ne 0; & bash register-systemd.sh --job interview-prep --plan-only 2>&1 | Out-Null; "$a/$($LASTEXITCODE -ne 0)" } 'True/True'
    Check 'the shell usage line names interview-prep and ats-discover' { $u = (& bash register-launchd.sh 2>&1 | Out-String); ($u -match 'interview-prep') -and ($u -match 'ats-discover') } True
    Check 'weekly-analytics and ghost-sweep are jobs, not lanes, in the shell variants, and the usage line names them' { & bash register-launchd.sh --lane weekly-analytics --plan-only 2>&1 | Out-Null; $a = $LASTEXITCODE -ne 0; & bash register-systemd.sh --lane ghost-sweep --plan-only 2>&1 | Out-Null; $u = (& bash register-launchd.sh 2>&1 | Out-String); "$a/$($LASTEXITCODE -ne 0)/$(($u -match 'weekly-analytics') -and ($u -match 'ghost-sweep'))" } 'True/True/True'
    Check 'a bad lane is refused by launchd script' { & bash register-launchd.sh --lane nope --plan-only 2>&1 | Out-Null; $LASTEXITCODE -ne 0 } True
    Check 'the submit-ready times equal the PowerShell plan in both shell variants' { $a = (& bash register-launchd.sh --job submit-ready --plan-only 2>&1 | Out-String); $b = (& bash register-systemd.sh --job submit-ready --plan-only 2>&1 | Out-String); $w = (Get-Times (Get-Plan Job 'submit-ready')) -join ','; "$(((Get-Times $a) -join ',') -eq $w)/$(((Get-Times $b) -join ',') -eq $w)/$($a -match 'submit-ready\.ps1')" } 'True/True/True'
    Check 'submit-ready is a job, not a lane, in the shell variants' { & bash register-launchd.sh --lane submit-ready --plan-only 2>&1 | Out-Null; $LASTEXITCODE -ne 0 } True
    # --enable: a plan only says it would enable; a real write with --enable calls the scheduler verb once (a stub on PATH records it); without --enable the stub is never called
    foreach ($e in @(@('register-launchd.sh', 'launchd', 'launchctl'), @('register-systemd.sh', 'systemd', 'systemctl'))) {
      $pe = (& bash $e[0] --job blockers --plan-only --enable 2>&1 | Out-String)
      Check "$($e[1]) plan with --enable says it would enable, and still says DISABLED for the file written" { ($pe -match 'enable now \(--enable\): would run') -and ($pe -match 'PLAN ONLY') -and ($pe -match 'DISABLED') } True
      Check "$($e[1]) plan without --enable does not say it would enable" { (& bash $e[0] --job blockers --plan-only 2>&1 | Out-String) -notmatch 'enable now' } True
    }
    # Everything below WRITES unit files and, with --enable, calls a scheduler. bash on Windows may be WSL: it does not inherit the Windows environment unless WSLENV
    # lists it, and WSL has a REAL systemctl. So the three test overrides are probed first, and the whole block is skipped (never run against the real home or a real
    # scheduler) unless they arrive. The scheduler calls are replaced by `echo FAKE ...` through JOBPILOT_LAUNCHCTL and JOBPILOT_SYSTEMCTL, and read from the output.
    $d = New-TestScratch 'reg'; $savedWslenv = $env:WSLENV
    try {
      $env:JOBPILOT_UNIT_DIR = $d; $env:JOBPILOT_LAUNCHCTL = 'echo FAKE launchctl'; $env:JOBPILOT_SYSTEMCTL = 'echo FAKE systemctl'
      $env:WSLENV = 'JOBPILOT_UNIT_DIR/p:JOBPILOT_LAUNCHCTL:JOBPILOT_SYSTEMCTL' + $(if ($savedWslenv) { ":$savedWslenv" } else { '' })
      $probe = (& bash -c 'printf "%s|%s|%s" "${JOBPILOT_UNIT_DIR:+dir}" "$JOBPILOT_LAUNCHCTL" "$JOBPILOT_SYSTEMCTL"' 2>&1 | Out-String).Trim()
      if ($probe -ne 'dir|echo FAKE launchctl|echo FAKE systemctl') { "SKIP  the write and --enable checks: this bash does not receive the test overrides ($probe)" }
      else {
        $o1 = (& bash register-launchd.sh --lane followup 2>&1 | Out-String); $o2 = (& bash register-systemd.sh --job blockers 2>&1 | Out-String)
        Check 'launchd writes a plist and does not load it' { (Test-Path (Join-Path $d 'com.jobpilot.followup.plist')) -and ((Get-Content -Raw (Join-Path $d 'com.jobpilot.followup.plist')) -match '<key>StartCalendarInterval</key>') } True
        Check 'systemd writes a service and a timer' { (Test-Path (Join-Path $d 'jobpilot-blockers.service')) -and (Test-Path (Join-Path $d 'jobpilot-blockers.timer')) } True
        Check 'the plist never asks to run at load' { (Get-Content -Raw (Join-Path $d 'com.jobpilot.followup.plist')) -match 'RunAtLoad</key>\s*<false/>' } True
        Check 'the timer unit has no [Install] enablement side effect beyond the file' { (Get-Content -Raw (Join-Path $d 'jobpilot-blockers.timer')) -match 'OnCalendar=' } True
        Check 'without --enable neither scheduler tool is ever called' { "$($o1 -match 'FAKE')/$($o2 -match 'FAKE')" } 'False/False'
        $a = (& bash register-launchd.sh --job disk-sentinel --enable 2>&1 | Out-String)
        Check 'launchd --enable writes the plist, then calls launchctl bootstrap exactly once' { "$(@($a -split "`n" | Where-Object { $_ -match '^FAKE ' }).Count)/$($a -match '(?m)^FAKE launchctl bootstrap gui/\d+ \S*com\.jobpilot\.disk-sentinel\.plist\s*$')/$(Test-Path (Join-Path $d 'com.jobpilot.disk-sentinel.plist'))" } '1/True/True'
        $b = (& bash register-systemd.sh --job standing-loops --enable 2>&1 | Out-String)
        Check 'systemd --enable writes the units, then calls daemon-reload and enable --now for the timer only' { "$(@($b -split "`n" | Where-Object { $_ -match '^FAKE ' }).Count)/$($b -match '(?m)^FAKE systemctl --user daemon-reload\s*$')/$($b -match '(?m)^FAKE systemctl --user enable --now jobpilot-standing-loops\.timer\s*$')/$(Test-Path (Join-Path $d 'jobpilot-standing-loops.timer'))" } '2/True/True/True'
        Check 'a refused registration (the files exist) does not enable anything' { $c = (& bash register-launchd.sh --job disk-sentinel --enable 2>&1 | Out-String); "$($LASTEXITCODE -ne 0)/$($c -match 'FAKE')" } 'True/False'
      }
    } finally { $env:WSLENV = $savedWslenv; Remove-Item Env:JOBPILOT_UNIT_DIR, Env:JOBPILOT_LAUNCHCTL, Env:JOBPILOT_SYSTEMCTL -ErrorAction SilentlyContinue; Remove-TestScratch $d }
    # F10: the generated unit text. launchd and systemd user units start with a minimal PATH and no shell profile, so each unit must carry an ABSOLUTE pwsh, an explicit PATH,
    # JOBPILOT_HOME when the owner set one, and one argv entry per argument. The scripts are copied under a path with a space, an apostrophe, a percent and an ampersand.
    if (-not $stubPwsh) { "SKIP  the unit-text checks: this bash does not receive the stub pwsh through JOBPILOT_PWSH ($pwshSeen)" }
    else { try {
      $repoU = Join-Path $u "it's a 5% & b repo"; $regU = Join-Path $repoU 'engine/register'; $unitU = Join-Path $u "it's units"
      $null = New-Item -ItemType Directory -Force -Path $regU
      foreach ($f in 'register-launchd.sh', 'register-systemd.sh', 'schedule.lib.sh', 'register-all.sh') { Copy-Item -LiteralPath (Join-Path $reg $f) -Destination $regU }
      $weirdHome = '/home/it''s "q" 100% <me> & co\jp'
      $env:WSLENV = 'JOBPILOT_UNIT_DIR/p:JOBPILOT_LAUNCHCTL:JOBPILOT_SYSTEMCTL:' + $env:WSLENV
      $env:JOBPILOT_UNIT_DIR = $unitU; $env:JOBPILOT_LAUNCHCTL = 'echo FAKE launchctl'; $env:JOBPILOT_SYSTEMCTL = 'echo FAKE systemctl'
      function Invoke-Reg([string]$Script, [string[]]$A) {
        Push-Location -LiteralPath $regU
        try { $o = (& bash $Script @A 2>&1 | Out-String) -replace "`r", ''; [pscustomobject]@{ Out = $o; Code = $LASTEXITCODE } } finally { Pop-Location }
      }
      function Get-PlistDict($Node) { $h = @{}; $k = $null; foreach ($c in $Node.ChildNodes) { if ($c.Name -eq 'key') { $k = $c.InnerText } else { $h[$k] = $c } }; $h }
      function Read-Plist([string]$Path) { $x = [xml](Get-Content -Raw -LiteralPath $Path); Get-PlistDict $x.DocumentElement.dict }
      function Reset-Units { Remove-Item -LiteralPath $unitU -Recurse -Force -ErrorAction SilentlyContinue }
      $pf = Join-Path $unitU 'com.jobpilot.discover.plist'
      # ---- launchd
      $pl = Invoke-Reg 'register-launchd.sh' @('--lane', 'discover', '--plan-only')
      Check 'launchd plan-only exits 0 and writes nothing' { "$($pl.Code)/$(Test-Path -LiteralPath $unitU)" } '0/False'
      $wr = Invoke-Reg 'register-launchd.sh' @('--lane', 'discover')
      Check 'launchd writes the plist' { "$($wr.Code)/$(Test-Path -LiteralPath $pf)" } '0/True'
      Check 'launchd plan-only prints exactly the plist text that is written' { $pl.Out.Contains(((Get-Content -Raw -LiteralPath $pf) -replace "`r", '')) } True
      $top = Read-Plist $pf
      $pa = @($top['ProgramArguments'].ChildNodes | ForEach-Object InnerText); $ev = Get-PlistDict $top['EnvironmentVariables']
      Check 'launchd: the plist is well-formed XML with an apostrophe, a percent and an ampersand in the repo path' { $top['WorkingDirectory'].InnerText -like "*it's a 5% & b repo" } True
      Check 'launchd: one <string> per argument (7), the first is the absolute pwsh' { "$($pa.Count)/$($pa[0].StartsWith('/'))/$($pa[0] -like "*it's my bin/pwsh")" } '7/True/True'
      Check 'launchd: the arguments are -NoProfile -NonInteractive -File <script> -Lane discover, each its own string' { "$($pa[1..3] -join ' ')|$($pa[5])|$($pa[6])|$($pa[4] -like "/*it's a 5% & b repo/engine/launch-lane.ps1")" } '-NoProfile -NonInteractive -File|-Lane|discover|True'
      Check 'launchd: an explicit PATH holds homebrew, /usr/local, ~/.local, /usr and /bin, and the folder of pwsh' { $p = $ev['PATH'].InnerText -split ':'; ($p -contains '/opt/homebrew/bin') -and ($p -contains '/usr/local/bin') -and ($p -contains '/usr/bin') -and ($p -contains '/bin') -and (@($p | Where-Object { $_ -match '^/.+/\.local/bin$' }).Count -eq 1) -and ($p[-1] -like "*it's my bin") } True
      Check 'launchd: the resolved pwsh is recorded as JOBPILOT_PWSH and is the first argument' { $ev['JOBPILOT_PWSH'].InnerText -ceq $pa[0] } True
      Check 'launchd: JOBPILOT_HOME is left out when the owner did not set one' { $ev.ContainsKey('JOBPILOT_HOME') } False
      Check 'launchd: registering again with the same pwsh says it exists and does not say the pwsh differs' { $r = Invoke-Reg 'register-launchd.sh' @('--lane', 'discover'); "$($r.Code -ne 0)/$($r.Out -match 'already exists')/$($r.Out -match 'different pwsh')" } 'True/True/False'
      Reset-Units
      $env:JOBPILOT_HOME = $weirdHome
      $null = Invoke-Reg 'register-launchd.sh' @('--lane', 'discover')
      Check 'launchd: JOBPILOT_HOME is passed through XML-escaped and reads back unchanged' { $e = (Read-Plist $pf)['EnvironmentVariables']; (Get-PlistDict $e)['JOBPILOT_HOME'].InnerText -ceq $weirdHome } True
      Check 'launchd: the raw plist escapes & and < in the value' { (Get-Content -Raw -LiteralPath $pf) -match [regex]::Escape('100% &lt;me&gt; &amp; co\jp') } True
      $env:JOBPILOT_HOME = $null; Reset-Units
      # ---- systemd
      $pls = Invoke-Reg 'register-systemd.sh' @('--lane', 'discover', '--plan-only')
      Check 'systemd plan-only exits 0 and writes nothing' { "$($pls.Code)/$(Test-Path -LiteralPath $unitU)" } '0/False'
      $null = Invoke-Reg 'register-systemd.sh' @('--lane', 'discover')
      $sf = Join-Path $unitU 'jobpilot-discover.service'; $tf = Join-Path $unitU 'jobpilot-discover.timer'; $sv = (Get-Content -Raw -LiteralPath $sf) -replace "`r", ''
      Check 'systemd plan-only prints exactly the service and timer text that are written' { $pls.Out.Contains($sv) -and $pls.Out.Contains(((Get-Content -Raw -LiteralPath $tf) -replace "`r", '')) } True
      Check 'systemd: ExecStart is the absolute pwsh then one argument each, the ones with a space or odd character quoted, % doubled, no shell' { $sv -match '(?m)^ExecStart="/[^"]*it''s my bin/pwsh" -NoProfile -NonInteractive -File "/[^"]*it''s a 5%% & b repo/engine/launch-lane\.ps1" -Lane discover$' } True
      Check 'systemd: ExecStart does not go through a shell' { $sv -notmatch '(?m)^ExecStart=.*(/bin/(ba|z)?sh\b|\bsh -c|&&|\|\|)' } True
      Check 'systemd: WorkingDirectory carries the repo path with % doubled' { $sv -match '(?m)^WorkingDirectory=/.*it''s a 5%% & b repo$' } True
      Check 'systemd: an explicit PATH holds homebrew, /usr/local, ~/.local, /usr and /bin, and the folder of pwsh' { $sv -match '(?m)^Environment="PATH=/opt/homebrew/bin:/usr/local/bin:/[^":]*/\.local/bin:/usr/bin:/bin:/[^"]*it''s my bin"$' } True
      Check 'systemd: the resolved pwsh is recorded as JOBPILOT_PWSH' { $sv -match '(?m)^Environment="JOBPILOT_PWSH=/[^"]*it''s my bin/pwsh"$' } True
      Check 'systemd: JOBPILOT_HOME is left out when the owner did not set one' { $sv -match 'JOBPILOT_HOME' } False
      Reset-Units
      $env:JOBPILOT_HOME = $weirdHome
      $null = Invoke-Reg 'register-systemd.sh' @('--lane', 'discover')
      Check 'systemd: JOBPILOT_HOME is passed through quoted, with " and \ escaped and % doubled' { @((Get-Content -LiteralPath $sf) | Where-Object { $_ -ceq 'Environment="JOBPILOT_HOME=/home/it''s \"q\" 100%% <me> & co\\jp"' }).Count } 1
      $plsh = Invoke-Reg 'register-systemd.sh' @('--lane', 'discover', '--plan-only')
      $env:JOBPILOT_HOME = $null; Reset-Units
      Check 'systemd: the cron fallback sets PATH, quotes the command, and escapes % (cron reads a bare % as a newline)' { $c = @($pls.Out -split "`n" | Where-Object { $_ -match '^\s+\d+ \d+ \* \* \* ' }); ($c.Count -eq 2) -and (@($c | Where-Object { $_ -match 'PATH=/opt/homebrew/bin:\S+ .*it\\''s\\ my\\ bin/pwsh ' -and $_ -match '5\\%\\ ' -and $_ -notmatch '[^\\]%' }).Count -eq 2) } True
      Check 'systemd: the cron fallback carries JOBPILOT_HOME when the owner set one' { $plsh.Out -match '(?m)^\s+\d+ \d+ \* \* \* PATH=.* JOBPILOT_HOME=.*co\\\\jp ' } True
      # ---- pwsh missing, and found by PATH when JOBPILOT_PWSH is not set
      # (the stub path is kept in the form this bash was given above: a WSL /p path or, under an MSYS bash, /c/...; a plain Windows path would turn the missing-pwsh case into a trivially refused relative path and break the PATH probe below)
      $goodPwsh = if ($env:JOBPILOT_PWSH) { $env:JOBPILOT_PWSH } else { Join-Path $binU 'pwsh' }
      foreach ($s in 'register-launchd.sh', 'register-systemd.sh') {
        $env:JOBPILOT_PWSH = $goodPwsh -replace 'pwsh$', 'no-such-pwsh'
        $m = Invoke-Reg $s @('--lane', 'discover', '--plan-only')
        Check "$s fails clearly when the pwsh it is given is missing (exit non-zero, names pwsh, writes nothing)" { "$($m.Code -ne 0)/$($m.Out -match 'pwsh')/$(Test-Path -LiteralPath $unitU)" } 'True/True/False'
        $env:JOBPILOT_PWSH = $goodPwsh
      }
      # (a script file, not bash -c: WSL expands $ in a -c string a second time)
      [IO.File]::WriteAllText((Join-Path $regU 'path-probe.sh'), "d=`$(dirname `"`$JOBPILOT_PWSH`"); unset JOBPILOT_PWSH; PATH=`"`$d:`$PATH`"`nexec bash register-launchd.sh --job blockers --plan-only`n")
      Check 'without JOBPILOT_PWSH the pwsh on PATH is used (command -v)' { $o = Invoke-Reg 'path-probe.sh' @(); "$($o.Code)/$($o.Out.Contains("<string>$pwshSeen</string>"))" } '0/True'
      # ---- register-all: an existing unit written for a different pwsh is named, and is not enabled
      $uname = (& bash -c 'uname -s' 2>&1 | Out-String).Trim()
      if ($uname -notin 'Linux', 'Darwin') { "SKIP  the register-all.sh checks: it runs only on macOS and Linux (this bash says $uname)" }
      else {
      $all = Join-Path $u 'all-units'; $env:JOBPILOT_UNIT_DIR = $all; $nAll = $lanes.Count + $jobs.Count   # every lane and job register-all.sh covers
      $r1 = Invoke-Reg 'register-all.sh' @()
      Check 'register-all.sh registers every lane and job and calls no scheduler' { "$($r1.Code)/$($r1.Out -match 'FAKE')/$(@(Get-ChildItem -LiteralPath $all -File | Where-Object { $_.Extension -in '.service', '.plist' }).Count)" } "0/False/$nAll"
      $r3 = Invoke-Reg 'register-all.sh' @()
      Check 'register-all.sh run again with the same pwsh leaves every item as it is and does not say the pwsh differs' { "$($r3.Code)/$(@([regex]::Matches($r3.Out, 'already registered \(left as it is\)')).Count)/$($r3.Out -match 'different pwsh')" } "0/$nAll/False"
      $r4 = Invoke-Reg 'register-all.sh' @('--enable')
      Check 'register-all.sh --enable with the same pwsh enables every existing item (control for the check below)' { "$($r4.Code)/$(@([regex]::Matches($r4.Out, 'now enabled')).Count)/$($r4.Out -match 'FAKE')" } "0/$nAll/True"
      $bin2 = Join-Path $u "it's other bin"; $null = New-Item -ItemType Directory -Force -Path $bin2; [IO.File]::WriteAllText((Join-Path $bin2 'pwsh'), "#!/bin/sh`nexit 0`n"); if (-not $IsWindows) { & chmod +x (Join-Path $bin2 'pwsh') }
      $env:JOBPILOT_PWSH = Join-Path $bin2 'pwsh'
      $r2 = Invoke-Reg 'register-all.sh' @('--enable')
      Check 'register-all.sh --enable names every unit written for a different pwsh and enables none of them' { "$($r2.Code)/$(@([regex]::Matches($r2.Out, 'different pwsh')).Count)/$($r2.Out -match 'FAKE')" } "0/$nAll/False"
      }
    } catch { $script:ran++; $script:fail++; "FAIL  the unit-text block stopped on an error: $($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber)" } }
    foreach ($f in 'register-launchd.sh', 'register-systemd.sh', 'schedule.lib.sh', 'register-all.sh') { Check "$f has no CRLF" { -not ([IO.File]::ReadAllBytes((Join-Path $reg $f)) -contains 13) } True }
  } finally {
    foreach ($k in $savedU.Keys) { [Environment]::SetEnvironmentVariable($k, $savedU[$k]) }; Remove-TestScratch $u; Pop-Location
  }
}
Complete-Test
