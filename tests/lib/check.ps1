# Shared test helper, dot-sourced by every tests/*.test.ps1:  . (Join-Path $PSScriptRoot 'lib/check.ps1')
# Rules carried over from the lane-launcher test suite:
#   - every check runs inside try/catch, so a missing function is a FAIL and never a crash that still prints "all passed"
#   - zero checks run is a failure (a test that checks nothing must exit non-zero)
#   - the summary line names how many checks ran
Set-StrictMode -Version Latest
$script:fail = 0
$script:ran = 0

function Check([string]$What, [scriptblock]$Actual, $Expected) {
  $script:ran++
  try { $got = & $Actual } catch { $got = "THREW: $($_.Exception.Message)" }
  if ("$got" -eq "$Expected") { "PASS  $What" } else { "FAIL  $What : expected [$Expected], got [$got]"; $script:fail++ }
}

# Load a library under test. A library that does not load is one FAIL, and every later Check then fails by itself.
# MUST be dot-sourced:  . Import-UnderTest <path>   (a plain call loads the library into this function's own scope, and it vanishes on return).
function Import-UnderTest([string]$Path) {
  $script:ran++
  if ($MyInvocation.InvocationName -ne '.') { "FAIL  Import-UnderTest must be dot-sourced (. Import-UnderTest <path>): $Path"; $script:fail++; return }
  try { . $Path; "PASS  loads: $(Split-Path -Leaf $Path)" } catch { "FAIL  does not load: $Path : $($_.Exception.Message)"; $script:fail++ }
}

# A throwaway directory under the system temp folder; the caller removes it with Remove-TestScratch.
function New-TestScratch([string]$Prefix = 'jp') {
  $d = Join-Path ([IO.Path]::GetTempPath()) ($Prefix + '-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $d
  $d
}
function Remove-TestScratch([string]$Path) {
  if ($Path -and (Split-Path -Leaf $Path) -match '^[a-z0-9]+-[0-9a-f]{32}$') { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue }
}

function Complete-Test {
  if ($script:ran -eq 0) { 'FAIL  no checks ran'; exit 1 }
  if ($script:fail -gt 0) { "FAIL  $($script:fail) of $($script:ran) checks failed"; exit 1 }
  "PASS  all $($script:ran) checks"
  exit 0
}
