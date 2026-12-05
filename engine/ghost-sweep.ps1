#Requires -Version 7.0
<#
.SYNOPSIS
  The scheduled job `ghost-sweep`: closes as ghosted every job still at submitted or acknowledged with no event for 21 days. Code only: no model, no browser, no network.
.DESCRIPTION
  Runs engine/tools/followup_state.py once (its ghost_sweep function, the same code the follow-up lane's table points at: "closed by the scheduled sweep").
  It reads and writes the ledger and nothing else; a job waiting on a person (needs-human) is left alone. With no ledger yet it says so and creates nothing.
  Stops quietly (skipped-killswitch, exit 0) while state/engine-off.txt exists. Exit 0 whenever the sweep ran or had nothing to do; exit 1 only when python is missing or fails.
  One line goes to stdout and to logs/run.log (lane=ghost-sweep). Interpreter: Get-EnginePython (lib/mcp-config.lib.ps1), the one rule for every job.
#>
[CmdletBinding()]
param([string]$HomeDir = '')
Set-StrictMode -Version Latest
foreach ($l in 'runlog', 'lock', 'mcp-config') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }   # Write-RunLine, Get-JobPilotHome, Get-EnginePython

if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
$runLog = Join-Path (Join-Path $HomeDir 'logs') 'run.log'
$started = [datetime]::UtcNow
function Stop-Run([string]$Status, [string]$Cause = '', [string]$Extra = '', [int]$Code = 0) {
  $line = Write-RunLine $runLog 'ghost-sweep' $Status '-' '-' $Code (([datetime]::UtcNow - $started).TotalSeconds) $Cause $Extra
  if ($Code) { [Console]::Error.WriteLine($line) } else { $line }
  exit $Code
}

if (Test-Path -LiteralPath (Join-Path (Join-Path $HomeDir 'state') 'engine-off.txt')) { Stop-Run 'skipped-killswitch' 'engine-off' }
if (-not (Test-Path -LiteralPath (Join-Path $HomeDir 'ledger.db') -PathType Leaf)) { Stop-Run 'ran-idle' '' ' ghosted=0 note=no-ledger-yet' }

$tool = Join-Path $PSScriptRoot 'tools/followup_state.py'   # fixed: no parameter can point the job at another script
try {
  $out = @(& (Get-EnginePython) -I $tool --home $HomeDir 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
} catch { $out = @($_.Exception.Message); $code = 127 }
$n = $null
$deferred = ''
if ($code -eq 0) {
  try {
    $o = ConvertFrom-Json -InputObject ($out -join "`n")
    $n = [int]$o.ghosted
    if ($o.PSObject.Properties['deferred'] -and $o.deferred) { $deferred = "$($o.reason)" }
  } catch { $n = $null }
}
if ($code -ne 0 -or $null -eq $n) { Stop-Run 'failed' $(if ($code) { "python-exit-$code" } else { 'bad-output' }) '' 1 }   # the cause is a code, never a quote of the output
if ($deferred -in @('mailbox-not-checked', 'mailbox-index-stale')) { Stop-Run 'ran-idle' $deferred ' ghosted=0 note=reply-check-not-recent' }
Stop-Run $(if ($n) { 'ran' } else { 'ran-idle' }) '' " ghosted=$n"
