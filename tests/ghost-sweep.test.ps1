#Requires -Version 7.0
# ghost-sweep.ps1 against a scratch home: no ledger, an empty ledger, a stale submitted job, the kill switch, a failing python, one run.log line each time.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. (Join-Path $PSScriptRoot '../engine/lib/mcp-config.lib.ps1')   # Get-EnginePython: the same interpreter rule the job uses
. (Join-Path $PSScriptRoot '../engine/lib/runlog.lib.ps1')       # Get-RunLogStatuses, ConvertFrom-RunLine
$script = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/ghost-sweep.ps1'))
$tools = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/tools'))
$py = Get-EnginePython

function Invoke-Job([string]$Home1) {
  $o = & pwsh -NoProfile -File $script -HomeDir $Home1 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($o | ForEach-Object { "$_" }) }
}
function Get-RunLines([string]$Home1) { $p = Join-Path $Home1 'logs/run.log'; if (Test-Path -LiteralPath $p) { @(Get-Content -LiteralPath $p) } else { @() } }
# One helper script for the ledger side of the test: seed <home> (a submitted job last active in 2020 when stale) or print the stage and status of j1.
$helper = Join-Path ([IO.Path]::GetTempPath()) "gs-helper-$PID.py"
Set-Content -LiteralPath $helper -Encoding utf8 -Value @'
import sys
sys.path.insert(0, sys.argv[1])
import ledger
c = ledger.connect(sys.argv[3])
if sys.argv[2] == "stale":
    ledger.add_job(c, {"id": "j1", "company": "ExampleCo", "title": "Engineer", "url": "https://example.com/jobs/1", "status": "submitted"}, internal=True)
    old = "2020-01-01T00:00:00Z"
    c.execute("UPDATE jobs SET first_seen=?, stage_since=?", (old, old)); c.execute("UPDATE events SET time=?", (old,)); c.commit()
elif sys.argv[2] == "show":
    r = ledger._job(c, "j1"); print(r["stage"], r["status"])
c.close()
'@
function New-Ledger([string]$Home1, [bool]$Stale) { & $py -I $helper $tools $(if ($Stale) { 'stale' } else { 'empty' }) $Home1 }
function Get-JobRow([string]$Home1) { (& $py -I $helper $tools show $Home1) -join '' }

$scratch = New-TestScratch 'gs'
try {
  # no ledger yet: nothing is created
  $h1 = Join-Path $scratch 'nodb'
  $r = Invoke-Job $h1
  $rl = ConvertFrom-RunLine ((Get-RunLines $h1) | Select-Object -First 1)
  Check 'no ledger: exit 0, one line on stdout and one in run.log, status ran-idle, ghosted=0' { "$($r.Code)/$($r.Lines.Count)/$(@(Get-RunLines $h1).Count)/$($rl.lane)/$($rl.status)/$($rl.ghosted)" } '0/1/1/ghost-sweep/ran-idle/0'
  Check 'no ledger: no ledger.db was created' { Test-Path -LiteralPath (Join-Path $h1 'ledger.db') } False

  # an empty ledger
  $h2 = Join-Path $scratch 'empty'
  New-Ledger $h2 $false
  $r = Invoke-Job $h2
  $rl = ConvertFrom-RunLine ((Get-RunLines $h2) | Select-Object -First 1)
  Check 'empty ledger: exit 0, one line, status ran-idle, ghosted=0, no cause' { "$($r.Code)/$($r.Lines.Count)/$($rl.status)/$($rl.ghosted)/$($r.Lines[0] -notmatch 'cause=')" } '0/1/ran-idle/0/True'
  Check 'empty ledger: the run.log status is in the shared vocabulary' { $rl.status -in (Get-RunLogStatuses) } True

  # a stale submitted job is closed as ghosted, once
  $h3 = Join-Path $scratch 'stale'
  New-Ledger $h3 $true
  Check 'stale: the job starts as submitted with no stage' { Get-JobRow $h3 } 'None submitted'
  $r = Invoke-Job $h3
  $rl = ConvertFrom-RunLine ((Get-RunLines $h3) | Select-Object -First 1)
  Check 'stale: exit 0, status ran, ghosted=1' { "$($r.Code)/$($rl.status)/$($rl.ghosted)" } '0/ran/1'
  Check 'stale: the job is ghosted and closed' { Get-JobRow $h3 } 'ghosted closed'
  $r = Invoke-Job $h3
  Check 'stale: a second run finds nothing (ran-idle, ghosted=0), exit 0' { "$($r.Code)/$((ConvertFrom-RunLine ((Get-RunLines $h3) | Select-Object -Last 1)).status)" } '0/ran-idle'
  Check 'stale: the output holds no company, title or link' { (@($r.Lines) + (Get-RunLines $h3)) -join ' ' -notmatch 'ExampleCo|Engineer|http' } True

  # the kill switch: nothing is swept
  $h4 = Join-Path $scratch 'off'
  New-Ledger $h4 $true
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h4 'state')
  [IO.File]::WriteAllText((Join-Path $h4 'state/engine-off.txt'), "off`n")
  $r = Invoke-Job $h4
  $rl = ConvertFrom-RunLine ((Get-RunLines $h4) | Select-Object -First 1)
  Check 'engine-off: exit 0, skipped-killswitch with cause engine-off, the job is untouched' { "$($r.Code)/$($rl.status)/$($rl.cause)/$(Get-JobRow $h4)" } '0/skipped-killswitch/engine-off/None submitted'

  # the home from JOBPILOT_HOME
  $h5 = Join-Path $scratch 'envhome'
  New-Ledger $h5 $true
  $old = $env:JOBPILOT_HOME
  try { $env:JOBPILOT_HOME = $h5; $null = & pwsh -NoProfile -File $script 2>&1; $code = $LASTEXITCODE } finally { if ($null -eq $old) { Remove-Item Env:JOBPILOT_HOME -ErrorAction SilentlyContinue } else { $env:JOBPILOT_HOME = $old } }
  Check 'JOBPILOT_HOME: used when -HomeDir is not given' { "$code/$(Get-JobRow $h5)" } '0/ghosted closed'

  # python fails: exit 1, status failed, nothing of the file is quoted
  $h6 = Join-Path $scratch 'broken'
  $null = New-Item -ItemType Directory -Path $h6
  [IO.File]::WriteAllText((Join-Path $h6 'ledger.db'), ('this is not a database ' * 50))
  $r = Invoke-Job $h6
  $rl = ConvertFrom-RunLine ((Get-RunLines $h6) | Select-Object -First 1)
  Check 'unreadable ledger: exit 1, status failed with a python-exit cause, nothing of the file quoted' { "$($r.Code)/$($rl.status)/$($rl.cause -match '^python-exit-\d+$')/$(($r.Lines -join ' ') -notmatch 'this is not')" } '1/failed/True/True'

  # source guards
  $src = Get-Content -Raw -LiteralPath $script
  Check 'the job uses the shared interpreter rule, a fixed tool path, and never registers a task or writes a gates file' { ($src -match 'Get-EnginePython') -and ($src -match "tools/followup_state\.py") -and ($src -notmatch 'Register-ScheduledTask|gates\.json[''"]|Invoke-WebRequest|Invoke-RestMethod') } True
} finally { Remove-TestScratch $scratch; Remove-Item -LiteralPath $helper -ErrorAction SilentlyContinue }
Complete-Test
