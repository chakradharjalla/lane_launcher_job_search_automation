#Requires -Version 7.0
<#
.SYNOPSIS
  The weekly analytics job: runs engine/tools/analytics.py for the home, writes the report to <home>/logs/analytics-YYYY-MM-DD.txt and prints one summary line.
.DESCRIPTION
  Read-only over the ledger (the Python tool opens it with sqlite mode=ro), no model, no network, never edits gates.json. The report holds counts, class names,
  company names and short scrubbed reason words: no link, address, phone number or posting text. Exit 0 whenever the report was written or there was nothing
  to report (no ledger yet is "no data yet"); exit 1 only when python is missing or fails.
  The scheduler has daily times only, so -OnlyOn Monday lets a daily entry act as a weekly job: any other day it says "skipped" and exits 0.
  Interpreter: Get-EnginePython (lib/mcp-config.lib.ps1), the one rule for every job.
#>
[CmdletBinding()]
param(
  [string]$HomeDir = '',
  [ValidateSet(7, 30)][int]$Days = 7,
  [datetime]$Date = [datetime]::UtcNow,
  [string]$OnlyOn = ''
)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/lock.lib.ps1')          # Get-JobPilotHome
. (Join-Path $PSScriptRoot 'lib/mcp-config.lib.ps1')    # Get-EnginePython

if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
$utc = $Date.ToUniversalTime()
$day = $utc.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
if ($OnlyOn -and "$($utc.DayOfWeek)" -ne $OnlyOn) { "analytics ${day}: skipped (runs on $OnlyOn only)"; exit 0 }

$tool = Join-Path $PSScriptRoot 'tools/analytics.py'
try {
  $out = @(& (Get-EnginePython) -I $tool --home $HomeDir --days $Days 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
} catch { $out = @($_.Exception.Message); $code = 127 }
if ($code -ne 0) { [Console]::Error.WriteLine("analytics ${day}: python failed (exit $code): $((@($out | Select-Object -First 2) -join ' '))"); exit 1 }

$logDir = Join-Path $HomeDir 'logs'
$null = New-Item -ItemType Directory -Force -Path $logDir
$path = Join-Path $logDir "analytics-$day.txt"
[IO.File]::WriteAllText($path, (($out -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
$sum = @($out | Where-Object { $_ -like 'Summary:*' }) | Select-Object -First 1
"analytics ${day}: $(if ($sum) { $sum.Substring('Summary:'.Length).Trim() } else { 'no data yet' }) (log: $path)"
exit 0
