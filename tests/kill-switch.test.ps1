#Requires -Version 7.0
# kill-switch.ps1 writes and removes exactly the marker files, refuses any other name, and never deletes anything else.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$tmp = New-TestScratch 'ksw'
$state = Join-Path $tmp 'state'; $null = New-Item -ItemType Directory -Path $state
$tool = Join-Path $PSScriptRoot '../engine/kill-switch.ps1'
$saved = $env:JOBPILOT_HOME; $env:JOBPILOT_HOME = $tmp
function KS { & pwsh -NoProfile -File $tool @args 2>&1 | Out-String }
try {
  $cases = @{ engine = 'engine-off.txt'; apply = 'apply-off.txt'; opencode = 'opencode-off.txt'; discover = 'discover-pause.txt'; 'apply-run' = 'apply-run-pause.txt'; review = 'review-pause.txt' }
  foreach ($k in $cases.Keys) {
    $null = KS -Name $k -On
    Check "-On $k writes $($cases[$k])" { Test-Path -LiteralPath (Join-Path $state $cases[$k]) } 'True'
    Check "-Status $k reports ON" { (KS -Name $k -Status) -match "^$k : ON" } 'True'
    $null = KS -Name $k -Off
    Check "-Off $k removes it" { Test-Path -LiteralPath (Join-Path $state $cases[$k]) } 'False'
    Check "-Status $k reports off" { (KS -Name $k -Status) -match "^$k : off" } 'True'
  }
  Set-Content -LiteralPath (Join-Path $state 'precious.txt') 'keep'
  Set-Content -LiteralPath (Join-Path $state 'score-pause.txt') 'x'
  $null = KS -Name apply -On; $null = KS -Name apply -Off
  Check '-Off leaves unrelated files and other switches alone' { (Test-Path (Join-Path $state 'precious.txt')) -and (Test-Path (Join-Path $state 'score-pause.txt')) } 'True'
  Check '-Off on a switch that is not set is quiet and fine' { $null = KS -Name engine -Off; $LASTEXITCODE } '0'
  $null = KS -Name '../ledger' -On
  Check 'a name outside the list is refused' { $LASTEXITCODE -ne 0 } 'True'
  $null = KS -Name 'engine-off' -Off
  Check 'a file name given as the name is refused' { $LASTEXITCODE -ne 0 } 'True'
  Check 'a refused name creates nothing' { @(Get-ChildItem $state -Filter '*.txt' | Where-Object Name -notin 'precious.txt', 'score-pause.txt').Count } '0'
  $null = KS -Name apply -On
  Check 'the marker text carries no personal data, only who and when' { (Get-Content -Raw (Join-Path $state 'apply-off.txt')) -match '^set \d{4}-' } 'True'
} finally { $env:JOBPILOT_HOME = $saved; Remove-TestScratch $tmp }
Complete-Test
