#Requires -Version 7.0
# Runs the node test for the skill gate, so run-all-tests.ps1 (which globs *.test.ps1 only) still covers it.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) { Check 'SKIP node not installed, skill-gate.test.cjs not run' { 'skipped' } 'skipped'; Complete-Test }
$out = & node --test (Join-Path $PSScriptRoot 'skill-gate.test.cjs') 2>&1 | Out-String
$code = $LASTEXITCODE
if ($code) { $out }
Check 'node --test skill-gate.test.cjs exits 0' { $code } '0'
Complete-Test
