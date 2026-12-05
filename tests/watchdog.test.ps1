#Requires -Version 7.0
# watchdog.ps1 against a scratch home: a fresh home alerts for every scheduled lane/job, a home with recent lines for
# all but one alerts only for that one (once per episode), the kill switch stops it, and its heartbeat file is written.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. (Join-Path $PSScriptRoot '../engine/lib/runlog.lib.ps1')       # ConvertFrom-RunLine
$script = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/watchdog.ps1'))
$nowText = '2026-12-04T12:00:00+00:00'
$now = [datetimeoffset]::Parse($nowText)
$names = 'discover','score','tailor','apply-run','verify','submit-ready','followup','interview-prep','blockers','standing-loops','gates-check','disk-sentinel','ats-discover','weekly-analytics','ghost-sweep','mail-scan','browser-up'

function Invoke-Watchdog([string]$Home1) {
  $o = & pwsh -NoProfile -File $script -HomeDir $Home1 -Now $now 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($o | ForEach-Object { "$_" }) }
}
function Get-RunLines([string]$Home1) { $p = Join-Path $Home1 'logs/run.log'; if (Test-Path -LiteralPath $p) { @(Get-Content -LiteralPath $p) } else { @() } }
function Seed-Fresh([string]$Home1, [string[]]$Except) {
  $dir = Join-Path $Home1 'logs'; $null = New-Item -ItemType Directory -Force $dir
  $lines = foreach ($n in $names) { if ($n -notin $Except) { "$nowText lane=$n status=ran brief=- sha=- exit=0 dur=1.0s" } }
  [IO.File]::WriteAllLines((Join-Path $dir 'run.log'), @($lines))
}

$scratch = New-TestScratch 'wd'
try {
  # fresh home: nothing has ever run
  $h1 = Join-Path $scratch 'fresh'
  $r = Invoke-Watchdog $h1
  $rl = ConvertFrom-RunLine ((Get-RunLines $h1) | Select-Object -Last 1)
  Check 'fresh home: exit 0, ran with cause missed-runs, every scheduled name missed' { "$($r.Code)/$($rl.lane)/$($rl.status)/$($rl.cause)/$([int]$rl.missed)/$([int]$rl.checked)" } "0/watchdog/ran/missed-runs/$($names.Count)/$($names.Count)"
  $alerts = Get-Content -Raw -LiteralPath (Join-Path $h1 'state/watchdog-alerts.md')
  Check 'fresh home: one alert entry per missed name, and no company, title or link anywhere' { "$(@(Select-String -Path (Join-Path $h1 'state/watchdog-alerts.md') -Pattern 'missed=').Count)/$($alerts -match 'ExampleCo|http')" } "$($names.Count)/False"
  Check 'fresh home: the heartbeat file was written with the counts' { (Get-Content -Raw -LiteralPath (Join-Path $h1 'state/watchdog-last-run.txt')) -match 'checked=' } True

  # a second pass with no new lines does not re-alert (one alert per episode)
  $null = Invoke-Watchdog $h1
  Check 'second pass, still missed: no duplicate alert entries' { @(Select-String -Path (Join-Path $h1 'state/watchdog-alerts.md') -Pattern 'missed=').Count } $names.Count

  # everything fresh except ghost-sweep: only ghost-sweep alerts
  $h2 = Join-Path $scratch 'one-stale'
  Seed-Fresh $h2 @('ghost-sweep')
  $r = Invoke-Watchdog $h2
  $rl = ConvertFrom-RunLine ((Get-RunLines $h2) | Select-Object -Last 1)
  Check 'one stale lane: missed=1 and the alert names only ghost-sweep' { "$($rl.missed)/$($rl.names)/$([int](Select-String -Path (Join-Path $h2 'state/watchdog-alerts.md') -Pattern 'missed=' | Measure-Object | ForEach-Object Count))" } '1/ghost-sweep/1'

  # all fresh: no alert file, ran-idle
  $h3 = Join-Path $scratch 'allfresh'
  Seed-Fresh $h3 @()
  $r = Invoke-Watchdog $h3
  $rl = ConvertFrom-RunLine ((Get-RunLines $h3) | Select-Object -Last 1)
  Check 'all fresh: exit 0, ran-idle, missed=0, no alerts file' { "$($r.Code)/$($rl.status)/$($rl.missed)/$(Test-Path -LiteralPath (Join-Path $h3 'state/watchdog-alerts.md'))" } '0/ran-idle/0/False'

  # a lane that was stale but has now run again alerts again on the next miss episode
  $h4 = Join-Path $scratch 'episode'
  Seed-Fresh $h4 @('browser-up')
  $null = Invoke-Watchdog $h4
  $first = @(Select-String -Path (Join-Path $h4 'state/watchdog-alerts.md') -Pattern 'missed=browser-up').Count
  Add-Content -LiteralPath (Join-Path $h4 'logs/run.log') -Value "$nowText lane=browser-up status=ran brief=- sha=- exit=0 dur=1.0s"
  $null = Invoke-Watchdog $h4                                          # seen again: episode cleared
  # age its line out by rewriting run.log with an old browser-up line, then pass again
  $body = @(Get-Content -LiteralPath (Join-Path $h4 'logs/run.log') | ForEach-Object { if ($_ -match 'lane=browser-up') { '2026-11-01T12:00:00+00:00 lane=browser-up status=ran brief=- sha=- exit=0 dur=1.0s' } else { $_ } })
  [IO.File]::WriteAllLines((Join-Path $h4 'logs/run.log'), $body)
  $null = Invoke-Watchdog $h4
  Check 'a lane seen again then missed again alerts a second time' { "$first/$(@(Select-String -Path (Join-Path $h4 'state/watchdog-alerts.md') -Pattern 'missed=browser-up').Count)" } '1/2'

  # the kill switch wins
  $h5 = Join-Path $scratch 'off'
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h5 'state')
  [IO.File]::WriteAllText((Join-Path $h5 'state/engine-off.txt'), "off`n")
  $r = Invoke-Watchdog $h5
  $rl = ConvertFrom-RunLine ((Get-RunLines $h5) | Select-Object -Last 1)
  Check 'engine-off: exit 0, skipped-killswitch with cause engine-off, no status or heartbeat written' { "$($r.Code)/$($rl.status)/$($rl.cause)/$(Test-Path -LiteralPath (Join-Path $h5 'state/watchdog-last-run.txt'))" } '0/skipped-killswitch/engine-off/False'

  # source guards: no model, browser, python, HTTP or gates writes; fixed state paths under the home
  $src = Get-Content -Raw -LiteralPath $script
  Check 'the watchdog never starts a browser, calls a model or makes an HTTP call' { $src -notmatch 'start-browser|Invoke-WebRequest|Invoke-RestMethod|opencode|ollama|python' } True
  Check 'the watchdog writes only inside the job home state' { ($src -match 'state/watchdog') -and ($src -notmatch 'Set-Content.*run\.log|Out-File') } True
} finally { Remove-TestScratch $scratch }
Complete-Test
