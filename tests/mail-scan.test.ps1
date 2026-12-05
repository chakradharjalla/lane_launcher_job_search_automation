#Requires -Version 7.0
# mail-scan.ps1 against a scratch home: not configured, no ledger, the kill switch, an unreadable config, one run.log line each time.
# The scan itself against a fake IMAP server is covered by tests/py/test_mailbox_reader.py; this test covers the scheduled job's contract.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. (Join-Path $PSScriptRoot '../engine/lib/runlog.lib.ps1')       # Get-RunLogStatuses, ConvertFrom-RunLine
$script = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/mail-scan.ps1'))

function Invoke-Job([string]$Home1) {
  $o = & pwsh -NoProfile -File $script -HomeDir $Home1 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($o | ForEach-Object { "$_" }) }
}
function Get-RunLines([string]$Home1) { $p = Join-Path $Home1 'logs/run.log'; if (Test-Path -LiteralPath $p) { @(Get-Content -LiteralPath $p) } else { @() } }

$scratch = New-TestScratch 'ms'
try {
  # no mailbox configured: the job says so and touches nothing
  $h1 = Join-Path $scratch 'noconfig'
  $r = Invoke-Job $h1
  $rl = ConvertFrom-RunLine ((Get-RunLines $h1) | Select-Object -First 1)
  Check 'no mailbox.json: exit 0, one line on stdout and one in run.log, status ran-idle, cause no-mailbox' { "$($r.Code)/$($r.Lines.Count)/$(@(Get-RunLines $h1).Count)/$($rl.lane)/$($rl.status)/$($rl.cause)" } '0/1/1/mail-scan/ran-idle/no-mailbox'
  Check 'no mailbox.json: no state file, no ledger, no pending file was created' { @(Get-ChildItem -LiteralPath $h1 -Recurse -File -ErrorAction SilentlyContinue).Count } 1   # only logs/run.log
  Check 'no mailbox.json: the run.log status is in the shared vocabulary' { $rl.status -in (Get-RunLogStatuses) } True

  # configured but no ledger yet: nothing to match, so nothing is scanned
  $h2 = Join-Path $scratch 'noledger'
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h2 'state')
  [IO.File]::WriteAllText((Join-Path $h2 'state/mailbox.json'), '{"host":"127.0.0.1","port":1,"user":"jobs@example.com","password":"x"}')
  $r = Invoke-Job $h2
  $rl = ConvertFrom-RunLine ((Get-RunLines $h2) | Select-Object -First 1)
  Check 'config but no ledger: exit 0, ran-idle with cause no-ledger-yet, and no mailbox connection is attempted' { "$($r.Code)/$($rl.status)/$($rl.cause)/$(($r.Lines -join ' ') -match 'Connection refused')" } '0/ran-idle/no-ledger-yet/False'

  # the kill switch wins over everything
  $h3 = Join-Path $scratch 'off'
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h3 'state')
  [IO.File]::WriteAllText((Join-Path $h3 'state/mailbox.json'), '{"host":"127.0.0.1","port":1,"user":"jobs@example.com","password":"x"}')
  [IO.File]::WriteAllText((Join-Path $h3 'ledger.db'), 'x')
  [IO.File]::WriteAllText((Join-Path $h3 'state/engine-off.txt'), "off`n")
  $r = Invoke-Job $h3
  $rl = ConvertFrom-RunLine ((Get-RunLines $h3) | Select-Object -First 1)
  Check 'engine-off: exit 0, skipped-killswitch with cause engine-off, no scan' { "$($r.Code)/$($rl.status)/$($rl.cause)/$($r.Lines.Count)" } '0/skipped-killswitch/engine-off/1'

  # a config that cannot be read: the reader refuses, the job fails with a code, and the output is never quoted into the log
  $h4 = Join-Path $scratch 'badconfig'
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $h4 'state')
  [IO.File]::WriteAllText((Join-Path $h4 'state/mailbox.json'), '{"host":"127.0.0.1","port":1,"user":"jobs@example.com","password":"do-not-quote-me"}')
  [IO.File]::WriteAllText((Join-Path $h4 'ledger.db'), '')
  $r = Invoke-Job $h4
  $rl = ConvertFrom-RunLine ((Get-RunLines $h4) | Select-Object -First 1)
  Check 'unreachable mailbox: exit 1, status failed with a python-exit cause, no password or server text in the log' { "$($r.Code)/$($rl.status)/$($rl.cause -match '^python-exit-\d+$')/$(($r.Lines -join ' ') -notmatch 'do-not-quote-me|127\.0\.0\.1')" } '1/failed/True/True'

  # the home from JOBPILOT_HOME
  $h5 = Join-Path $scratch 'envhome'
  $old = $env:JOBPILOT_HOME
  try { $env:JOBPILOT_HOME = $h5; $null = & pwsh -NoProfile -File $script 2>&1; $code = $LASTEXITCODE } finally { if ($null -eq $old) { Remove-Item Env:JOBPILOT_HOME -ErrorAction SilentlyContinue } else { $env:JOBPILOT_HOME = $old } }
  Check 'JOBPILOT_HOME: used when -HomeDir is not given' { "$code/$((ConvertFrom-RunLine ((Get-RunLines $h5) | Select-Object -First 1)).cause)" } '0/no-mailbox'

  # source guards: read-only tool, fixed path, no send, no scheduler, no HTTP
  $src = Get-Content -Raw -LiteralPath $script
  Check 'the job uses the shared interpreter rule and a fixed reader path' { ($src -match 'Get-EnginePython') -and ($src -match "tools/mailbox_reader\.py") } True
  Check 'the job never sends mail, registers a task, writes gates or makes an HTTP call' { $src -notmatch 'smtplib|sendmail|Register-ScheduledTask|gates\.json[''"]|Invoke-WebRequest|Invoke-RestMethod' } True
} finally { Remove-TestScratch $scratch }
Complete-Test
