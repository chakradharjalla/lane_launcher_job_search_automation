#Requires -Version 7.0
# weekly-analytics.ps1 against a scratch home: the log file, the one summary line, no ledger yet, a failing python, the weekday guard, the ledger left untouched.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. (Join-Path $PSScriptRoot '../engine/lib/mcp-config.lib.ps1')   # Get-EnginePython: the same interpreter rule the job uses
$script = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/weekly-analytics.ps1'))
$tools = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/tools'))
$py = Get-EnginePython
$when = '2030-01-15T12:00:00Z'   # a Tuesday

function Invoke-Job([string]$Home1, [string[]]$More = @()) {
  $o = & pwsh -NoProfile -File $script -HomeDir $Home1 -Date $when @More 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($o | ForEach-Object { "$_" }) }
}
function New-Ledger([string]$Home1) {
  & $py -I -c "import sys; sys.path.insert(0, sys.argv[1]); import ledger; c = ledger.connect(sys.argv[2]); ledger.add_job(c, {'id': 'j1', 'company': 'ExampleCo', 'title': 'Secret Title', 'url': 'https://example.com/jobs/1', 'site': 'greenhouse', 'source': 'greenhouse'}); ledger.set_status(c, 'j1', 'needs-human', 'mail jane@example.com'); c.close()" $tools $Home1
}

$scratch = New-TestScratch 'wa'
try {
  # no ledger yet
  $h1 = Join-Path $scratch 'nodb'
  $r = Invoke-Job $h1
  $log1 = Join-Path $h1 'logs/analytics-2030-01-15.txt'
  Check 'no ledger: exit 0' { $r.Code } 0
  Check 'no ledger: the log file is written under <home>/logs' { Test-Path -LiteralPath $log1 } True
  Check 'no ledger: the log says no data yet' { (Get-Content -Raw -LiteralPath $log1) -match 'no data yet' } True
  Check 'no ledger: exactly one line is printed, naming the date and the log' { "$($r.Lines.Count)/$($r.Lines[0] -match '^analytics 2030-01-15: no data yet \(log: .*analytics-2030-01-15\.txt\)$')" } '1/True'
  Check 'no ledger: no ledger.db was created' { Test-Path -LiteralPath (Join-Path $h1 'ledger.db') } False

  # a ledger with one job
  $h2 = Join-Path $scratch 'withdb'
  New-Ledger $h2
  $db = Join-Path $h2 'ledger.db'
  $before = (Get-FileHash -LiteralPath $db -Algorithm SHA256).Hash
  $r = Invoke-Job $h2
  $log2 = Join-Path $h2 'logs/analytics-2030-01-15.txt'
  Check 'ledger: exit 0' { $r.Code } 0
  Check 'ledger: one summary line with the job counts' { "$($r.Lines.Count)/$($r.Lines[0] -match '^analytics 2030-01-15: 1 new jobs in the last 7 days, 0 submitted, 0 with a reply .log: ')" } '1/True'
  Check 'ledger: the log holds every section' { $t = Get-Content -Raw -LiteralPath $log2; @('1. Funnel', '2. Advance rate', '3. Why jobs', '4. Reposts', '5. Time to first reply', '6. Score cut line' | Where-Object { $t -notmatch [regex]::Escape($_) }).Count } 0
  Check 'ledger: the log says there is no reply yet or no submission, and not enough scored jobs' { $t = Get-Content -Raw -LiteralPath $log2; ($t -match 'no submissions yet') -and ($t -match 'not enough data') } True
  Check 'ledger: the reason is scrubbed and no link, address or posting title is in the log or the output' { $t = (Get-Content -Raw -LiteralPath $log2) + ($r.Lines -join "`n"); ($t -notmatch '@') -and ($t -notmatch 'http') -and ($t -notmatch 'Secret Title') -and ($t -match 'needs-human: mail \[removed\]') } True
  Check 'ledger: the ledger file is byte for byte unchanged and no journal or wal file appeared' { "$((Get-FileHash -LiteralPath $db -Algorithm SHA256).Hash -eq $before)/$(@(Get-ChildItem -LiteralPath $h2 -File).Name -join ',')" } 'True/ledger.db'
  Check 'ledger: -Days 30 is accepted' { (Invoke-Job $h2 @('-Days', '30')).Code } 0
  Check 'ledger: -Days 5 is refused' { (Invoke-Job $h2 @('-Days', '5')).Code -ne 0 } True

  # the home from JOBPILOT_HOME
  $h3 = Join-Path $scratch 'envhome'
  New-Ledger $h3
  $old = $env:JOBPILOT_HOME
  try {
    $env:JOBPILOT_HOME = $h3
    $o = & pwsh -NoProfile -File $script -Date $when 2>&1
    $code = $LASTEXITCODE
  } finally { if ($null -eq $old) { Remove-Item Env:JOBPILOT_HOME -ErrorAction SilentlyContinue } else { $env:JOBPILOT_HOME = $old } }
  Check 'JOBPILOT_HOME: used when -HomeDir is not given' { "$code/$(Test-Path -LiteralPath (Join-Path $h3 'logs/analytics-2030-01-15.txt'))" } '0/True'

  # the weekday guard
  $h4 = Join-Path $scratch 'guard'
  New-Ledger $h4
  $r = Invoke-Job $h4 @('-OnlyOn', 'Monday')
  Check 'OnlyOn Monday on a Tuesday: says skipped, exit 0, no log' { "$($r.Code)/$($r.Lines[0] -match 'skipped')/$(Test-Path -LiteralPath (Join-Path $h4 'logs'))" } '0/True/False'
  Check 'OnlyOn Tuesday on a Tuesday: runs' { $r = Invoke-Job $h4 @('-OnlyOn', 'Tuesday'); "$($r.Code)/$(Test-Path -LiteralPath (Join-Path $h4 'logs/analytics-2030-01-15.txt'))" } '0/True'

  # python fails: exit 1 and no log
  $h5 = Join-Path $scratch 'broken'
  $null = New-Item -ItemType Directory -Path $h5
  [IO.File]::WriteAllText((Join-Path $h5 'ledger.db'), ('this is not a database ' * 50))
  $r = Invoke-Job $h5
  Check 'unreadable ledger: exit 1, the failure is named, no log is written' { "$($r.Code)/$(($r.Lines -join ' ') -match 'python failed \(exit 3\)')/$(Test-Path -LiteralPath (Join-Path $h5 'logs/analytics-2030-01-15.txt'))" } '1/True/False'
  Check 'unreadable ledger: nothing of the file is quoted' { ($r.Lines -join ' ') -notmatch 'this is not' } True

  # source guards
  $src = Get-Content -Raw -LiteralPath $script
  Check 'the job uses the shared interpreter rule and never registers a task or writes a gates file' { ($src -match 'Get-EnginePython') -and ($src -notmatch 'Register-ScheduledTask|Set-Content|Out-File|gates\.json[''"]') } True
} finally { Remove-TestScratch $scratch }
Complete-Test
