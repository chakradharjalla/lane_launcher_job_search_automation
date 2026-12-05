#Requires -Version 7.0
<#
.SYNOPSIS
  The scheduled job `mail-scan`: reads the job mailbox once, read-only, and records each matched reply for the
  follow-up lane and the 21-day ghost sweep. Code only: no model, no browser, no send.
.DESCRIPTION
  Runs engine/tools/mailbox_reader.py scan. The reader opens the dedicated job-search mailbox over TLS, selects the
  folder read-only, fetches with BODY.PEEK[] and writes only two local files plus one ledger event per matched reply:
  state/mailbox-replies.json (read by ghost-sweep) and state/mailbox-pending.json (for a person). It never sends,
  replies, forwards, moves, flags or deletes anything, and it stores no message body.
  With no state/mailbox.json the job says so and does nothing (ran-idle, cause no-mailbox, exit 0): the mailbox is optional.
  Stops quietly (skipped-killswitch, exit 0) while state/engine-off.txt exists. Exit 0 whenever the scan ran or had
  nothing to do; exit 1 only when python is missing or fails.
  One line goes to stdout and to logs/run.log (lane=mail-scan), with counts only: never an address, subject or body.
  Interpreter: Get-EnginePython (lib/mcp-config.lib.ps1), the one rule for every job.
#>
[CmdletBinding()]
param([string]$HomeDir = '')
Set-StrictMode -Version Latest
foreach ($l in 'runlog', 'lock', 'mcp-config') { . (Join-Path $PSScriptRoot "lib/$l.lib.ps1") }   # Write-RunLine, Get-JobPilotHome, Get-EnginePython

if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
$runLog = Join-Path (Join-Path $HomeDir 'logs') 'run.log'
$started = [datetime]::UtcNow
function Stop-Run([string]$Status, [string]$Cause = '', [string]$Extra = '', [int]$Code = 0) {
  $line = Write-RunLine $runLog 'mail-scan' $Status '-' '-' $Code (([datetime]::UtcNow - $started).TotalSeconds) $Cause $Extra
  if ($Code) { [Console]::Error.WriteLine($line) } else { $line }
  exit $Code
}

if (Test-Path -LiteralPath (Join-Path (Join-Path $HomeDir 'state') 'engine-off.txt')) { Stop-Run 'skipped-killswitch' 'engine-off' }
$config = Join-Path (Join-Path $HomeDir 'state') 'mailbox.json'
if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { Stop-Run 'ran-idle' 'no-mailbox' ' scanned=0 matched=0 pending=0 note=not-configured' }
if (-not (Test-Path -LiteralPath (Join-Path $HomeDir 'ledger.db') -PathType Leaf)) { Stop-Run 'ran-idle' 'no-ledger-yet' ' scanned=0 matched=0 pending=0' }

$tool = Join-Path $PSScriptRoot 'tools/mailbox_reader.py'   # fixed: no parameter can point the job at another script
try {
  $out = @(& (Get-EnginePython) -I $tool --home $HomeDir scan 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
} catch { $out = @($_.Exception.Message); $code = 127 }
$scanned = $null
$matched = 0
$pending = 0
if ($code -eq 0) {
  try {
    $o = ConvertFrom-Json -InputObject ($out -join "`n")
    $scanned = [int]$o.scanned
    $matched = [int]$o.matched
    $pending = [int]$o.pending
  } catch { $scanned = $null }
}
# The cause is a code only: an IMAP error can echo a server address, so its text is never copied into the run log.
if ($code -ne 0 -or $null -eq $scanned) { Stop-Run 'failed' $(if ($code) { "python-exit-$code" } else { 'bad-output' }) '' 1 }
Stop-Run $(if ($scanned) { 'ran' } else { 'ran-idle' }) '' " scanned=$scanned matched=$matched pending=$pending"
