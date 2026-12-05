#Requires -Version 7.0
# One rule set for queue/gates.json: the PowerShell loader (engine/lib/gates.lib.ps1) and the Python loader (validator.load_gates, used by the door,
# ats_discover, ledger_mcp and evaluate) must give the same verdict on every document of one shared table, BOM and CRLF variants included.
#   pwsh -NoProfile -File tests/gates-parity.test.ps1
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/gates.lib.ps1')

$helper = Join-Path $PSScriptRoot 'py/gates_verdict.py'
$py = Get-Command python3, python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
Check 'python is available for the Python side of the table' { [bool]$py } True

$tmp = New-TestScratch 'gatespar'
try {
  $null = & $py.Source -I $helper --write $tmp
  Check 'the helper writes the table of gates documents' { $LASTEXITCODE } 0
  $table = [ordered]@{}
  foreach ($line in Get-Content -LiteralPath (Join-Path $tmp 'expected.txt')) { $n, $v = $line -split ' '; $table[$n] = $v }
  Check 'the table holds at least 30 documents, valid and invalid' { "$($table.Count -ge 30)/$(@($table.Values | Where-Object { $_ -eq 'ok' }).Count -gt 5)/$(@($table.Values | Where-Object { $_ -eq 'bad' }).Count -gt 20)" } 'True/True/True'
  $theirs = @{}
  foreach ($line in & $py.Source -I $helper $tmp) { $n, $v = "$line" -split ' '; $theirs[$n] = $v }
  Check 'the Python loader judged every document of the table' { $theirs.Count } $table.Count
  Check 'the table has BOM and CRLF variants' { $b = [IO.File]::ReadAllBytes((Join-Path $tmp 'valid-bom-crlf.json')); "$($b[0]).$($b[1]).$($b[2])/$([Text.Encoding]::UTF8.GetString($b).Contains("`r`n"))" } '239.187.191/True'

  foreach ($name in $table.Keys) {
    $want = $table[$name]
    $ps = if ((Test-LaneGatesFile (Join-Path $tmp $name)).ok) { 'ok' } else { 'bad' }
    Check "gates parity: $name (expected $want)" { "$ps/$($theirs[$name])" } "$want/$want"
  }
}
finally { Remove-TestScratch $tmp }
Complete-Test
