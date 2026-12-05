#Requires -Version 7.0
# Tests for engine/ats-discover.ps1 (the scheduled job wrapper), run AS A SCRIPT against a stub interpreter: a .ps1 that records the argument list it gets,
# prints scripted JSON lines and exits with a scripted code. The real Python script, a ledger and the network are never touched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$Engine = (Resolve-Path (Join-Path $PSScriptRoot '../engine')).Path
$Script = Join-Path $Engine 'ats-discover.ps1'
. Import-UnderTest (Join-Path $Engine 'lib/runlog.lib.ps1')
. Import-UnderTest (Join-Path $Engine 'lib/lock.lib.ps1')
$pwsh = (Get-Process -Id $PID).Path
$Scratch = New-TestScratch 'ad'
$Homes = [Collections.Generic.List[string]]::new()
$savedPath = $env:PATH

$stub = Join-Path $Scratch 'fake-python.ps1'
[IO.File]::WriteAllText($stub, @'
$a = @($args)
Add-Content -LiteralPath $env:STUB_CALLS -Value ($a | ConvertTo-Json -Compress -AsArray)
if ($env:STUB_SLEEP) { Start-Sleep -Seconds ([int]$env:STUB_SLEEP) }
if ($env:STUB_OUT) { Get-Content -LiteralPath $env:STUB_OUT }
exit ([int]$env:STUB_EXIT)
'@)

$ok = '{"event":"new","id":"greenhouse:acme:1","company":"acme","title":"SECRET-TITLE","url":"https://jobs.example.com/1","site":"greenhouse","location":"","dry_run":false}', '{"event":"summary","added":2,"closed":1,"boards_ok":3,"boards_failed":0,"frozen":false,"dry_run":false}'
function Invoke-Job([string[]]$Out = $ok, [int]$Exit = 0, [string[]]$Extra = @(), [string[]]$KillFiles = @(), [switch]$NoConfig, [string]$Sleep = '', [switch]$HoldLock) {
  $h = New-TestScratch 'adh'; $Homes.Add($h)
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h 'state'), (Join-Path $h 'logs')
  if (-not $NoConfig) { [IO.File]::WriteAllText((Join-Path $h 'discover.json'), '{}') }
  foreach ($k in $KillFiles) { $null = New-Item -ItemType File -Path (Join-Path $h "state/$k") }
  $outFile = Join-Path $h 'out.txt'; $calls = Join-Path $h 'calls.txt'
  [IO.File]::WriteAllText($outFile, (($Out -join "`n") + "`n"))
  $env:STUB_OUT = $outFile; $env:STUB_CALLS = $calls; $env:STUB_EXIT = "$Exit"; $env:STUB_SLEEP = $Sleep
  $held = if ($HoldLock) { Open-LaneLock (Get-LaneLockPath 'ats-discover' (Join-Path $h 'state')) } else { $null }
  # Pin the RAM and disk gauges unless the case sets them: the real free RAM of the host (the floor is 800 MB) must not decide a test.
  $seams = @(); if ($Extra -notcontains '-FreeMb') { $seams += '-FreeMb', '4000' }; if ($Extra -notcontains '-FreeDiskGb') { $seams += '-FreeDiskGb', '50' }
  try { $o = & $pwsh -NoProfile -NonInteractive -File $Script -HomeDir $h -Python $stub @seams @Extra 2>&1 | Out-String; $code = $LASTEXITCODE }
  finally { if ($held) { $held.Dispose() } }
  $c = @(if (Test-Path -LiteralPath $calls) { Get-Content -LiteralPath $calls | ForEach-Object { , @($_ | ConvertFrom-Json) } })
  $rl = Join-Path $h 'logs/run.log'
  [pscustomobject]@{ Home = $h; Exit = $code; Out = $o; Calls = $c; Lines = @(if (Test-Path -LiteralPath $rl) { Get-Content -LiteralPath $rl }) }
}

try {
  # ---- the script's own surface
  $common = [Management.Automation.PSCmdlet]::CommonParameters + [Management.Automation.PSCmdlet]::OptionalCommonParameters
  Check 'the job takes only -HomeDir, -Python, -DryRun, -TimeoutSeconds and two test seams (no parameter names the script or its arguments)' { (@((Get-Command $Script).Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)) -join ',' } 'DryRun,FreeDiskGb,FreeMb,HomeDir,Python,TimeoutSeconds'
  $src = Get-Content -Raw $Script
  Check 'the source never builds a command line from text: no Invoke-Expression, no cmd, no sh, no Start-Process, no -Command' { $src -match '(?i)Invoke-Expression|\biex\b|Start-Process|cmd\.exe|/bin/sh|\s-Command\b' } 'False'
  Check 'the source uses an argument list, and starts a real interpreter in isolated mode (-I)' { ($src -match 'ArgumentList\.Add') -and ($src -match "ArgumentList\.Add\('-I'\)") } 'True'
  Check 'the source has no retry loop' { $src -match '(?i)\bretry\b.*\bfor\b|while\s*\(|\bfor\s*\(' } 'False'

  # ---- kill switches and the missing config: one skip line, Python never started
  foreach ($k in @(@('engine-off.txt', 'engine-off'), @('discover-pause.txt', 'discover-pause'))) {
    $r = Invoke-Job -KillFiles @($k[0])
    Check "$($k[0]) stops the job: one skipped-killswitch line cause=$($k[1]), exit 0, nothing started" { "$($r.Exit)/$($r.Lines.Count)/$($r.Calls.Count)/$($r.Lines[0] -match "lane=ats-discover status=skipped-killswitch .*cause=$($k[1])$")" } '0/1/0/True'
  }
  $r = Invoke-Job -KillFiles @('apply-off.txt', 'tailor-pause.txt')
  Check 'another switch (apply-off, another lane pause) does not stop discovery' { "$($r.Calls.Count)/$($r.Lines[0] -match 'status=ran ')" } '1/True'
  $r = Invoke-Job -NoConfig
  Check 'no discover.json: skipped-nobrief cause=no-discover-config, exit 0, nothing started' { "$($r.Exit)/$($r.Lines.Count)/$($r.Calls.Count)/$($r.Lines[0] -match 'status=skipped-nobrief .*cause=no-discover-config$')" } '0/1/0/True'

  # ---- resource floors and the lock
  $r = Invoke-Job -Extra @('-FreeMb', '100')
  Check 'RAM under the floor: skipped-lowram, exit 0, nothing started' { "$($r.Exit)/$($r.Calls.Count)/$($r.Lines[0] -match 'status=skipped-lowram')" } '0/0/True'
  $r = Invoke-Job -Extra @('-FreeMb', '4000', '-FreeDiskGb', '1')
  Check 'disk under the floor: skipped-lowdisk, exit 0, nothing started' { "$($r.Exit)/$($r.Calls.Count)/$($r.Lines[0] -match 'status=skipped-lowdisk')" } '0/0/True'
  $r = Invoke-Job -Extra @('-FreeMb', '4000', '-FreeDiskGb', '50')
  Check 'enough RAM and disk: it runs' { $r.Calls.Count } '1'
  $r = Invoke-Job -HoldLock
  Check 'another run holds the lock: skipped-lockheld, exit 0, nothing started' { "$($r.Exit)/$($r.Calls.Count)/$($r.Lines[0] -match 'status=skipped-lockheld .*cause=lock-held$')" } '0/0/True'
  $r = Invoke-Job
  Check 'the lock file is gone after a normal run' { Test-Path -LiteralPath (Join-Path $r.Home 'state/ats-discover.lock') } 'False'

  # ---- a normal run
  $r = Invoke-Job
  Check 'exit 0 with added=2: status ran, one line, exit 0, counts in the line' { "$($r.Exit)/$($r.Lines.Count)/$($r.Lines[0] -match 'lane=ats-discover status=ran brief=- sha=- exit=0 dur=\S+ added=2 closed=1 boards_ok=3 boards_failed=0$')" } '0/1/True'
  Check 'the script is started with its fixed path, --config <home>/discover.json and --home <home>: separate arguments, no -I for a .ps1 stub' {
    $c = $r.Calls[0]; "$($c.Count)/$($c[0] -like '*tools*ats_discover.py')/$($c[1])/$($c[2] -eq (Join-Path $r.Home 'discover.json'))/$($c[3])/$($c[4] -eq $r.Home)" } '5/True/--config/True/--home/True'
  Check 'nothing of the script output (a title, a link) is copied into run.log' { "$($r.Lines -join '')" -notmatch 'SECRET-TITLE|example\.com|greenhouse' } 'True'
  $r = Invoke-Job -Out @('{"event":"summary","added":0,"closed":0,"boards_ok":2,"boards_failed":1,"frozen":true,"dry_run":false}')
  Check 'exit 0 with added=0: status ran-idle, frozen is noted' { "$($r.Exit)/$($r.Lines[0] -match 'status=ran-idle .*added=0 closed=0 boards_ok=2 boards_failed=1 frozen=1$')" } '0/True'
  $r = Invoke-Job -Extra @('-DryRun')
  Check '-DryRun passes --dry-run as the last argument and logs status dryrun' { "$($r.Calls[0][-1])/$($r.Calls[0].Count)/$($r.Exit)/$($r.Lines[0] -match 'status=dryrun ')" } '--dry-run/6/0/True'
  $r = Invoke-Job -Out @('not json', '{"event":"new"}')
  Check 'exit 0 without a summary line is a failure (cause=no-summary), exit 1' { "$($r.Exit)/$($r.Lines[0] -match 'status=failed .*cause=no-summary$')" } '1/True'

  # ---- failures: never retried
  $r = Invoke-Job -Exit 3 -Out @('{"event":"hard-stop","cause":"rate-limit","board":"greenhouse:acme"}')
  Check 'exit 3 rate-limit: failed cause=rate-limit, exit 1, the script ran exactly once' { "$($r.Exit)/$($r.Calls.Count)/$($r.Lines.Count)/$($r.Lines[0] -match 'status=failed .*exit=1 .*cause=rate-limit$')" } '1/1/1/True'
  $r = Invoke-Job -Exit 3 -Out @('{"event":"hard-stop","cause":"gates-invalid"}')
  Check 'exit 3 gates-invalid: the cause the script named' { $r.Lines[0] -match 'cause=gates-invalid$' } 'True'
  $r = Invoke-Job -Exit 3 -Out @('{"event":"hard-stop","cause":"x; rm -rf /"}')
  Check 'exit 3 with a cause that is not a plain word becomes rate-limit (nothing odd reaches run.log)' { $r.Lines[0] -match 'cause=rate-limit$' -and $r.Lines[0] -notmatch 'rm' } 'True'
  $r = Invoke-Job -Exit 3 -Out @()
  Check 'exit 3 with no stop line: rate-limit' { $r.Lines[0] -match 'cause=rate-limit$' } 'True'
  $r = Invoke-Job -Exit 2 -Out @('{"event":"error","error":"usage: bad"}')
  Check 'exit 2 (bad config): failed cause=bad-config' { "$($r.Exit)/$($r.Lines[0] -match 'status=failed .*cause=bad-config$')" } '1/True'
  $r = Invoke-Job -Exit 7 -Out @()
  Check 'any other exit: failed cause=exit-7' { "$($r.Exit)/$($r.Lines[0] -match 'status=failed .*cause=exit-7$')" } '1/True'
  $r = Invoke-Job -Sleep '30' -Extra @('-TimeoutSeconds', '2')
  Check 'a run past the timeout is killed: failed cause=timeout, exit 1' { "$($r.Exit)/$($r.Lines.Count)/$($r.Lines[0] -match 'status=failed .*cause=timeout$')" } '1/1/True'

  # ---- python missing, and the vocabulary
  $env:PATH = Split-Path -Parent $pwsh
  try {
    $h = New-TestScratch 'adh'; $Homes.Add($h)
    [IO.File]::WriteAllText((Join-Path $h 'discover.json'), '{}')
    $o = & $pwsh -NoProfile -NonInteractive -File $Script -HomeDir $h -FreeMb 4000 -FreeDiskGb 50 2>&1 | Out-String; $code = $LASTEXITCODE
    $line = @(Get-Content -LiteralPath (Join-Path $h 'logs/run.log'))
  } finally { $env:PATH = $savedPath }
  Check 'no python on PATH: status failed cause=python-not-found, exit 1, one line' { "$code/$($line.Count)/$($line[0] -match 'status=failed .*cause=python-not-found$')" } '1/1/True'
  Check 'every status written in every test is in the run.log vocabulary, for lane ats-discover' {
    $bad = 0; foreach ($hh in $Homes) { $p = Join-Path $hh 'logs/run.log'; if (Test-Path -LiteralPath $p) { foreach ($l in Get-Content -LiteralPath $p) { $o2 = ConvertFrom-RunLine $l; if (-not $o2 -or $o2.status -notin (Get-RunLogStatuses) -or $o2.lane -ne 'ats-discover') { $bad++ } } } }; $bad } '0'
  Check 'the source writes only statuses of the fixed vocabulary' { $f = [regex]::Matches($src, "Stop-Run '([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique; @($f | Where-Object { $_ -notin (Get-RunLogStatuses) }).Count } '0'
}
finally {
  $env:PATH = $savedPath
  foreach ($v in 'STUB_OUT', 'STUB_CALLS', 'STUB_EXIT', 'STUB_SLEEP') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Remove-TestScratch $Scratch; foreach ($hh in $Homes) { Remove-TestScratch $hh }
}
Complete-Test
