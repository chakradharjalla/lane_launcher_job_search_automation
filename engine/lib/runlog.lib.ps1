# Functions only; dot-source it. No side effects at load.
# One line per run in logs/run.log, plus the text of a failure note. The launcher never retries a run: a failed run is logged once and the next trigger
# starts the lane again from its own state.
#
# Line shape (key=value, one space between fields, no quotes; cause is appended last so a grep on `status=ran .* sha=` keeps matching):
#   <ISO time> lane=<lane> status=<status> brief=<id> sha=<sha> exit=<code or -> dur=<n.ns or -> [extra] [cause=<cause>]
# Every skip writes its own line with its real cause, so a night of skips reads as causes and not as silence.
Set-StrictMode -Version Latest

# The only status words. A new word is a decision for the owner, not a convenience: the day cap, the tick and the blocker scan all read this list.
# `started` is the autopilot runner's (engine/submit-ready.ps1) opening line of a pass; the launcher itself never writes it.
$script:RunLogStatuses = @('ran', 'ran-idle', 'failed', 'skipped-nobrief', 'skipped-standdown', 'skipped-unchanged', 'skipped-daycap', 'skipped-lowram', 'skipped-lowdisk', 'skipped-lockheld', 'skipped-killswitch', 'skipped-nowork', 'dryrun', 'started')

function Get-RunLogStatuses { $script:RunLogStatuses }

# Appends one line and returns it. A status outside the list throws before anything is written. A failed write warns and still returns the line
# (a log that cannot be written must not turn a good run into a failed one); it is never retried.
function Write-RunLine([string]$RunLog, [string]$Lane, [string]$Status, [string]$BriefId = '-', [string]$Sha = '-', $Exit = '-', $Seconds = $null, [string]$Cause = '', [string]$Extra = '') {
  if ($Status -notin $script:RunLogStatuses) { throw "unknown run.log status '$Status'" }
  $dur = if ($null -eq $Seconds) { '-' } else { ('{0:0.0}s' -f [double]$Seconds).Replace(',', '.') }
  $line = '{0} lane={1} status={2} brief={3} sha={4} exit={5} dur={6}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'), $Lane, $Status, $BriefId, $Sha, $Exit, $dur
  if ($Extra) { $line += $Extra }                 # e.g. ' turns=5 usd_equiv=0'
  if ($Cause) { $line += " cause=$Cause" }
  try {
    $dir = Split-Path -Parent $RunLog
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Force -Path $dir }
    [IO.File]::AppendAllText($RunLog, "$line`n", [Text.UTF8Encoding]::new($false))
  } catch { Write-Warning "run.log not written: $($_.Exception.Message)" }
  $line
}

# A run.log line as an object: When plus every key=value as a property. $null for a line that does not start with a timestamp.
function ConvertFrom-RunLine([string]$Line) {
  if ($Line -notmatch '^(?<when>\d{4}-\d\d-\d\dT\S+) (?<rest>.*)$') { return $null }
  $o = [ordered]@{ When = $Matches['when'] }
  foreach ($m in [regex]::Matches($Matches['rest'], '(?<k>[A-Za-z_]+)=(?<v>\S*)')) { $o[$m.Groups['k'].Value] = $m.Groups['v'].Value }
  [pscustomobject]$o
}

# A note body is plain text a person reads later: strip secret-shaped text and @ mentions, one line, bounded.
function ConvertTo-SafeQuote([string]$Text, [int]$Max = 300) {
  $t = $Text -replace '(?i)\bsk-[\w-]{10,}', '[redacted]' `
             -replace '(?i)\b(token|secret|password|api[_-]?key)\b\s*[:=]\s*\S+', '$1=[redacted]' `
             -replace '\b[A-Za-z0-9+/_-]{40,}\b', '[redacted]' `
             -replace '@', '(at)'
  if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
  '> ' + ($t -replace '\r?\n', ' ')
}

# The text of the failure note for a run that exited non-zero. $Why is the caller's one-line reason (timeout, cause word); $Tail the last output lines.
function Format-FailureNote([string]$Lane, $Exit, [string]$Why, [string]$BriefId = '-', [string]$Sha = '-', [double]$Seconds = 0, [string[]]$Tail = @()) {
  (@(
    "LAUNCHER FAILURE - lane $Lane, exit code $Exit ($Why). The next trigger runs the lane again from its own state; it is not retried now.",
    "Brief $BriefId, prompt sha $Sha, ran $('{0:N0}' -f $Seconds) s. Run files: logs/runs/ under the job-search home.",
    'Last output lines (redacted):'
  ) + @($Tail | ForEach-Object { ConvertTo-SafeQuote $_ })) -join "`n`n"
}
