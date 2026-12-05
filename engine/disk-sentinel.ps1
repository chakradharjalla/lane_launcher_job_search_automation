#Requires -Version 7.0
# One pass of the disk sentinel. Meant for a scheduled task every 5 minutes; registering it is the owner's step (tasks are registered disabled).
# It covers what the launcher cannot: a model session the owner starts by hand.
#   - reads free space and logs a warning or refusal level;
#   - cuts a text file under a watched root (the OpenCode scratch folder, $JOBPILOT_HOME/staging) to the output cap when it has GROWN past the cap
#     since the last pass (or is over 1 GB).
# The scratch folder is shared space (CI artifacts, backups), so a big file it never saw grow is left alone. The sizes of over-cap files are kept in sizes.json
# between passes. It starts and stops no session and kills no process: a writer it did not start is the owner's to stop. Cutting a file does end `type X >> X`
# style loops (the reader runs past the new end) and bounds any other writer to one pass of growth. The log is written only when something needs a person.
[CmdletBinding()]
param([string]$StateDir)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/disk.lib.ps1')
if (-not $StateDir) { $StateDir = Join-Path (Join-Path (Get-DiskHome) 'state') 'disk-sentinel' }

$null = New-Item -ItemType Directory -Force -Path $StateDir
$sizesFile = Join-Path $StateDir 'sizes.json'
$prev = @{}
if (Test-Path -LiteralPath $sizesFile) { try { $prev = Get-Content -Raw -LiteralPath $sizesFile | ConvertFrom-Json -AsHashtable } catch { $prev = @{} } }
if ($null -eq $prev) { $prev = @{} }   # an empty file reads as $null; $null would mean "no history" and cut everything over the cap

$free = Get-FreeDiskGb
$verdict = Get-DiskVerdict $free
$sweep = Invoke-OutputCapSweep -Previous $prev
$cut = @($sweep.Cut)
[IO.File]::WriteAllText($sizesFile, ($sweep.State | ConvertTo-Json -Depth 3))
$line = '{0} disk_gb={1} verdict={2} capped={3}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'), $free, $verdict, $cut.Count
foreach ($c in $cut) { $line += " cut=$($c.Path)($([math]::Round($c.Length / 1MB)) MB before)" }
[IO.File]::WriteAllText((Join-Path $StateDir 'last-run.txt'), $line + "`n")   # a heartbeat: a dead sentinel is told apart from a quiet one by this file's time
if ($verdict -ne 'ok' -or $cut.Count) { Add-Content -LiteralPath (Join-Path $StateDir 'run.log') -Value $line -Encoding utf8 }
$line
exit 0
