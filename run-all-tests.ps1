# Run the whole suite: every tests/*.test.ps1 in its own pwsh process, then the Python tests (if python is installed).
# Exit 0 only when every file passes. The summary line names the set that ran, so an empty set cannot look green.
#
#   pwsh -NoProfile -File run-all-tests.ps1
#   pwsh -NoProfile -File run-all-tests.ps1 -Quiet          # summary only
#   pwsh -NoProfile -File run-all-tests.ps1 -SkipPython
#   pwsh -NoProfile -File run-all-tests.ps1 -TestsDir <dir> # used by the runner's own test
[CmdletBinding()]
param(
  [switch]$Quiet,
  [switch]$SkipPython,
  [string]$TestsDir = (Join-Path $PSScriptRoot 'tests')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $TestsDir)) { Write-Host "tests dir not found: $TestsDir"; exit 2 }
$files = @(Get-ChildItem -LiteralPath $TestsDir -Filter '*.test.ps1' -File | Sort-Object Name)
$pyDir = Join-Path $TestsDir 'py'
$py = if (-not $SkipPython -and (Test-Path -LiteralPath $pyDir)) { Get-Command python3, python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 } else { $null }
if ($files.Count -eq 0 -and -not $py) { Write-Host "no test files in $TestsDir"; exit 2 }
$passed = 0
$failed = New-Object System.Collections.Generic.List[string]
foreach ($f in $files) {
  if (-not $Quiet) { Write-Host "Running: $($f.Name)" }
  $out = & pwsh -NoProfile -File $f.FullName 2>&1
  if ($LASTEXITCODE -eq 0) {
    $passed++
    if (-not $Quiet) { Write-Host ("  PASS: {0} ({1} checks)" -f $f.Name, @($out | Where-Object { "$_" -match '^\s*PASS' }).Count) }
  } else {
    $failed.Add($f.Name)
    Write-Host "  FAIL: $($f.Name) (exit=$LASTEXITCODE)"
    @($out | Where-Object { "$_" -match '^\s*(FAIL|THREW|DIAG)' } | Select-Object -First 40) | ForEach-Object { Write-Host "    $_" }
  }
}
$total = $files.Count
if ($py) {
  $total++
  if (-not $Quiet) { Write-Host 'Running: python unittest (tests/py)' }
  $out = & $py.Source -I -m unittest discover -s $pyDir -t $pyDir -p 'test_*.py' 2>&1
  if ($LASTEXITCODE -eq 0) { $passed++; if (-not $Quiet) { Write-Host "  PASS: python unittest ($(@($out | Where-Object { "$_" -match '^Ran ' }) -join ''))" } }
  else { $failed.Add('python unittest'); Write-Host '  FAIL: python unittest'; @($out | Select-Object -Last 8) | ForEach-Object { Write-Host "    $_" } }
}
Write-Host ''
Write-Host ("=== Test Suite Summary: {0} files, {1} passed, {2} failed ===" -f $total, $passed, $failed.Count)
if ($failed.Count -gt 0) { $failed | ForEach-Object { Write-Host "  failed: $_" }; exit 1 }
exit 0
