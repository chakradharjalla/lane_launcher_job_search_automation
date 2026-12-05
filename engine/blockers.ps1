#Requires -Version 7.0
<#
.SYNOPSIS
  Hourly needs-human digest: the owner's single queue of jobs the engine could not finish on its own.

.DESCRIPTION
  Reads the ledger's jobs with status needs-human, renders each blocker from one template (options, a recommendation, a flip
  condition), writes the whole open queue to $JOBPILOT_HOME/state/needs-human.md, and hands NEW blockers to an optional
  notifier hook named in state/notifier.txt (first non-comment line: a command; the message is appended as its last argument,
  no shell involved). No notifier.txt means nothing is sent.

  Dedupe: a blocker's key is sha256(job id | company + reason). Keys already queued are kept in state/needs-human-seen.txt, so
  the same blocker is never notified twice, and a duplicate row in the ledger output is listed once.
  Fails closed: any fetch error, and a rate-limit style error above all, ends the run with exit 1 and leaves the previous
  needs-human.md untouched and sends nothing. No model call, no network call of its own, never writes to the ledger.

  Notifier messages are short and carry counts and a category only: never a link, an address, a reason text or any personal data.
#>
[CmdletBinding()]
param(
  [string]$HomeDir = $(if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }),
  [scriptblock]$Fetcher,    # returns the JSON array text of needs-human jobs; default asks the ledger CLI
  [scriptblock]$Notifier    # param($Command, $Message); default runs the hook command
)
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/mcp-config.lib.ps1')   # Get-EnginePython: the one interpreter rule

function Get-BlockerKey([string]$Source, [string]$Title) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($Source + '|' + $Title).ToLowerInvariant())
  $sha = [Security.Cryptography.SHA256]::Create()
  try { ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '' } finally { $sha.Dispose() }
}

function Hide-Secret([string]$Text, [int]$Max = 200) {
  $t = $Text -replace '(?i)glpat-[\w-]+', '[redacted]' -replace '\bghp_[A-Za-z0-9]{20,}', '[redacted]' -replace '(?i)\bsk-[\w-]{10,}', '[redacted]'
  $t = $t -replace 'https?://\S+', '[redacted]' -replace '[\w.+-]+@[\w-]+(\.[\w-]+)+', '[redacted]' -replace '\b[A-Za-z0-9+/_-]{40,}\b', '[redacted]'
  $t = ($t -replace '\s+', ' ').Trim()
  if ($t.Length -gt $Max) { $t.Substring(0, $Max) + '...' } else { $t }
}

# Only a category ever leaves the machine in a notification, never the free-text reason.
function Get-BlockerCategory([string]$Reason) {
  if ($Reason -match '(?i)captcha|puzzle|not a robot') { 'CAPTCHA' }
  elseif ($Reason -match '(?i)2fa|two.factor|sms|passkey|verification code') { '2FA' }
  elseif ($Reason -match '(?i)needs-answer|unanswered|question|required answer') { 'unanswered question' }
  else { 'review' }
}

function Get-JobField($Job, [string]$Name, $Default = '') {
  $p = $Job.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { $p.Value } else { $Default }
}

function Get-JobReason($Job) {
  $r = Get-JobField $Job 'needs_human_reason' ''
  if (-not $r) { $r = Get-JobField $Job 'score_reason' 'no reason recorded' }
  Hide-Secret "$r"
}

function New-BlockerNote([string]$Key, $Job) {
  $id = Get-JobField $Job 'id' '?'
  $reason = Get-JobReason $Job
  $cat = Get-BlockerCategory $reason
  $rec = switch ($cat) {
    'CAPTCHA' { 'Open the form in the jobpilot browser, solve the puzzle yourself, then re-queue. The engine never solves CAPTCHAs.' }
    '2FA' { 'Complete the sign-in or code step yourself in the jobpilot browser, then re-queue.' }
    'unanswered question' { 'Add the answer to answers.yaml under custom (only if it is true), then re-queue. The engine never guesses.' }
    default { 'Read the screenshot and the reason, decide, then re-queue or skip.' }
  }
  @"
<!-- blocker-key:$Key -->
BLOCKER: [$(Get-JobField $Job 'company' 'unknown company')] $(Hide-Secret (Get-JobField $Job 'title' 'untitled') 120) - $reason
EVIDENCE: job $id, site $(Get-JobField $Job 'site' '?'), score $(Get-JobField $Job 'score' '?'), first seen $(Get-JobField $Job 'first_seen' '?'), $(Get-JobField $Job 'url' 'no url')
OPTIONS:
- (A) Do the human step, then flip it back: python engine/tools/ledger.py --home <HOME> set-status $id queued
- (B) Not worth it: python engine/tools/ledger.py --home <HOME> set-status $id skipped
- (C) Leave it here; it stays in this queue and is not announced again.
RECOMMENDATION: $rec
FLIP CONDITION: re-queue (A) once the step is done; skip (B) if the posting closed or the role no longer fits.
"@
}

function Get-LedgerListArgs([string]$HomeDir) {
  @([IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'tools/ledger.py')), '--home', $HomeDir, 'list-jobs', '--status', 'needs-human')
}

function Get-NeedsHumanJobs([scriptblock]$Fetcher) {
  try {
    $text = & $Fetcher
    if ($text -is [array]) { $text = $text -join "`n" }
    $jobs = @(ConvertFrom-Json -InputObject ([string]$text) -NoEnumerate)
  } catch {
    $m = $_.Exception.Message
    if ($m -match '(?i)\b429\b|rate.?limit|too many requests|quota') { throw "rate-limited: $(Hide-Secret $m)" }
    throw "fetch failed: $(Hide-Secret $m)"
  }
  if ($jobs.Count -eq 1 -and $jobs[0] -is [array]) { $jobs = @($jobs[0]) }
  $jobs
}

function Invoke-NotifierHook([string]$Command, [string]$Message) {
  $parts = @($Command -split '\s+' | Where-Object { $_ })
  & $parts[0] @($parts | Select-Object -Skip 1) $Message
  if ($LASTEXITCODE) { throw "notifier exited $LASTEXITCODE" }
}

if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------- main
$utf8 = [Text.UTF8Encoding]::new($false)
$stateDir = Join-Path $HomeDir 'state'
$logDir = Join-Path $HomeDir 'logs'
$null = New-Item -ItemType Directory -Force -Path $stateDir, $logDir
$mdFile = Join-Path $stateDir 'needs-human.md'
$seenFile = Join-Path $stateDir 'needs-human-seen.txt'
$runLog = Join-Path $logDir 'run.log'
function Write-RunLog([string]$Rest) { Add-Content -LiteralPath $runLog -Value ("{0} lane=blockers {1}" -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'), $Rest) -Encoding utf8 }

if (-not $Fetcher) { $Fetcher = { $a = Get-LedgerListArgs $HomeDir; $py = Get-EnginePython; $out = & $py @a 2>&1; if ($LASTEXITCODE) { throw ($out -join ' ') }; $out } }
if (-not $Notifier) { $Notifier = { param($Command, $Message) Invoke-NotifierHook $Command $Message } }

try { $jobs = @(Get-NeedsHumanJobs $Fetcher) } catch {
  $cause = if ($_.Exception.Message -like 'rate-limited*') { 'rate-limited' } else { (Hide-Secret $_.Exception.Message 120) }
  Write-RunLog "status=failed cause=$cause"
  Write-Error $_.Exception.Message -ErrorAction Continue
  exit 1
}

# One entry per blocker key, in ledger order.
$items = [Collections.Generic.List[object]]::new(); $keys = [Collections.Generic.HashSet[string]]::new()
foreach ($j in $jobs) {
  $key = Get-BlockerKey "job:$(Get-JobField $j 'id' '?')" "$(Get-JobField $j 'company' '') $(Get-JobReason $j)"
  if ($keys.Add($key)) { $items.Add([pscustomobject]@{ Key = $key; Job = $j }) }
}
$seen = [Collections.Generic.HashSet[string]]::new()
if (Test-Path -LiteralPath $seenFile) { foreach ($l in Get-Content -LiteralPath $seenFile -Encoding utf8) { if ($l.Trim()) { [void]$seen.Add($l.Trim()) } } }
$new = @($items | Where-Object { -not $seen.Contains($_.Key) })

$sb = [Text.StringBuilder]::new()
[void]$sb.AppendLine("# needs-human queue (rewritten every run)")
[void]$sb.AppendLine()
[void]$sb.AppendLine("Updated: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC. Open: $($items.Count).")
[void]$sb.AppendLine()
if ($items.Count) { foreach ($i in $items) { [void]$sb.AppendLine((New-BlockerNote $i.Key $i.Job)); [void]$sb.AppendLine() } } else { [void]$sb.AppendLine('Nothing is waiting on you.') }
[IO.File]::WriteAllText($mdFile, $sb.ToString(), $utf8)

# Notify only about new blockers; mark them seen only once the hook succeeded (or when there is no hook).
$notified = '-'
$hook = @(if (Test-Path -LiteralPath (Join-Path $stateDir 'notifier.txt')) { @(Get-Content -LiteralPath (Join-Path $stateDir 'notifier.txt') -Encoding utf8 | Where-Object { $_.Trim() -and $_.Trim() -notlike '#*' } | Select-Object -First 1) })
$sent = $true
if ($new.Count -and $hook.Count) {
  $cats = @($new | ForEach-Object { Get-BlockerCategory (Get-JobReason $_.Job) } | Group-Object | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
  $msg = "needs-human: $($new.Count) new, $($items.Count) open ($cats)"
  try { & $Notifier $hook[0].Trim() $msg; $notified = 'ok' } catch { $sent = $false; $notified = 'failed' }
}
if ($sent -and $new.Count) { Add-Content -LiteralPath $seenFile -Value @($new | ForEach-Object { $_.Key }) -Encoding utf8 }

$status = if ($items.Count) { 'ran' } else { 'ran-idle' }
Write-RunLog ("status=$status open=$($items.Count) new=$($new.Count)" + $(if ($notified -eq 'failed') { ' notify=failed' } else { '' }))
exit 0
