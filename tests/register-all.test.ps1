#Requires -Version 7.0
# register-all: one command registers every lane and job. It must never drift from register-task.ps1, must never enable without being asked,
# and must say plainly when something fails. A stub register script stands in for the real scheduler (nothing is registered here).
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$reg = Join-Path $PSScriptRoot '../engine/register'
$all = Join-Path $reg 'register-all.ps1'
$task = Join-Path $reg 'register-task.ps1'
$pwsh = (Get-Process -Id $PID).Path
$lanes = 'discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep'
$jobs = 'blockers', 'gates-check', 'standing-loops', 'disk-sentinel', 'submit-ready', 'ats-discover', 'weekly-analytics', 'ghost-sweep', 'mail-scan', 'browser-up', 'watchdog'

Check 'register-all.ps1 exists' { Test-Path -LiteralPath $all } True
Check 'register-all.sh exists and has no CRLF' { $b = [IO.File]::ReadAllBytes((Join-Path $reg 'register-all.sh')); -not ($b -contains 13) } True

# 1. Plan only, against the REAL register-task.ps1: touches nothing, lists every lane and job, says DISABLED nowhere is enabled.
$plan = & $pwsh -NoProfile -File $all -PlanOnly 2>&1 | Out-String
Check 'plan-only exits 0' { $LASTEXITCODE } 0
foreach ($l in $lanes) { Check "plan lists lane $l" { $plan -match "(?m)^lane\s+$([regex]::Escape($l))\s+planned" } True }
foreach ($j in $jobs) { Check "plan lists job $j" { $plan -match "(?m)^job\s+$([regex]::Escape($j))\s+planned" } True }
Check 'plan says nothing was registered' { $plan -match 'Plan only: nothing was registered' } True

# 2. The names are read from register-task.ps1 itself: the sh twin and this test must agree with them.
$ast = [Management.Automation.Language.Parser]::ParseFile($task, [ref]$null, [ref]$null)
function Get-Set([string]$n) { $p = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $n }; @(($p.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' }).PositionalArguments | ForEach-Object { $_.Value }) }
Check 'the lane list in this test matches register-task.ps1' { (Get-Set 'Lane') -join ',' } ($lanes -join ',')
Check 'the job list in this test matches register-task.ps1' { (Get-Set 'Job') -join ',' } ($jobs -join ',')
$sh = Get-Content -Raw -LiteralPath (Join-Path $reg 'register-all.sh')
Check 'register-all.sh names the same lanes' { $sh -match [regex]::Escape('LANES="' + ($lanes -join ' ') + '"') } True
Check 'register-all.sh names the same jobs' { $sh -match [regex]::Escape('JOBS="' + ($jobs -join ' ') + '"') } True
Check 'register-all.sh passes --enable only when given' { ($sh -notmatch '(?m)^\s*FLAGS=\(.*--enable') } True

# 3. With a stub: -Enable is passed through only when asked, a failure is reported and exits 1, an existing task is skipped and exits 0.
$d = New-TestScratch 'regall'
try {
  $log = Join-Path $d 'calls.txt'
  $stub = Join-Path $d 'register-task.ps1'
  @'
param(
  [Parameter(Mandatory, ParameterSetName = 'Lane')][ValidateSet('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep')][string]$Lane,
  [Parameter(Mandatory, ParameterSetName = 'Job')][ValidateSet('blockers', 'gates-check', 'standing-loops', 'disk-sentinel', 'submit-ready', 'ats-discover', 'weekly-analytics', 'ghost-sweep', 'mail-scan', 'browser-up', 'watchdog')][string]$Job,
  [switch]$PlanOnly,
  [switch]$Enable
)
$n = if ($Lane) { "lane:$Lane" } else { "job:$Job" }
Add-Content -LiteralPath $env:STUB_LOG -Value "$n enable=$($Enable.IsPresent) plan=$($PlanOnly.IsPresent)"
if ($env:STUB_FAIL -eq $n) { Write-Host 'boom: scheduler said no'; exit 1 }
if ($env:STUB_EXISTS -eq $n) { Write-Host 'task JobPilot-x already exists: refusing to replace it'; exit 1 }
exit 0
'@ | Set-Content -LiteralPath $stub -Encoding utf8
  $env:STUB_LOG = $log
  try {
    $o = & $pwsh -NoProfile -File $all -RegisterScript $stub 2>&1 | Out-String
    Check 'stub run exits 0' { $LASTEXITCODE } 0
    Check 'without -Enable no call carries enable=True' { (Get-Content -LiteralPath $log) -match 'enable=True' | Measure-Object | ForEach-Object Count } 0
    Check 'every lane and job was called once' { @(Get-Content -LiteralPath $log).Count } ($lanes.Count + $jobs.Count)
    Check 'the summary says disabled' { $o -match 'registered DISABLED' } True

    Remove-Item -LiteralPath $log
    $o = & $pwsh -NoProfile -File $all -RegisterScript $stub -Enable 2>&1 | Out-String
    Check '-Enable reaches every call' { @(Get-Content -LiteralPath $log | Where-Object { $_ -match 'enable=True' }).Count } ($lanes.Count + $jobs.Count)

    $env:STUB_EXISTS = 'lane:score'
    $o = & $pwsh -NoProfile -File $all -RegisterScript $stub 2>&1 | Out-String
    Check 'an existing task is skipped, not a failure' { $LASTEXITCODE } 0
    Check 'an existing task is named in the output' { $o -match '(?m)^lane\s+score\s+already registered \(left as it is\)' } True
    # -Enable on an existing task switches it on (the scheduler call is replaced by a recorder, nothing real is touched)
    $en = Join-Path $d 'enabled.txt'
    $o = & $pwsh -NoProfile -Command "& '$all' -RegisterScript '$stub' -Enable -Enabler { param(`$n) Add-Content -LiteralPath '$en' -Value `$n }" 2>&1 | Out-String
    Check '-Enable switches an existing task on' { $o -match '(?m)^lane\s+score\s+already registered, now enabled' } True
    Check 'only the existing task went through the enabler' { (Get-Content -LiteralPath $en) -join ',' } 'JobPilot-score'
    Remove-Item Env:STUB_EXISTS

    $env:STUB_FAIL = 'job:blockers'
    $o = & $pwsh -NoProfile -File $all -RegisterScript $stub 2>&1 | Out-String
    Check 'a real failure exits 1' { $LASTEXITCODE } 1
    Check 'a real failure is named with its last line' { $o -match 'FAIL\s+job blockers: boom: scheduler said no' } True
    Check 'the rest still ran after a failure' { $o -match '(?m)^job\s+ats-discover\s' } True
  } finally { Remove-Item Env:STUB_LOG, Env:STUB_FAIL, Env:STUB_EXISTS -ErrorAction SilentlyContinue }
} finally { Remove-TestScratch $d }

Complete-Test
