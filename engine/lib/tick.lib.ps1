# Functions only; dot-source it. No side effects at load.
#
# Sessions driven by detected work instead of by the clock. This file is the plain-script core: a deterministic world fingerprint, and the single
# decision every tick makes (launch or one named skip). No model call, no ledger call, no network: the caller supplies the parts of the world as an
# ordered hashtable, so the launcher, the tick script and the tests all feed it the same way.
#
# Deliberate limit (read before wiring): WorkableCount <= 0 means "the caller positively proved no work is workable". Passing 0 because a query came
# back empty is NOT proof for a lane: a lane's work also includes a reply to read, a status that moved, a changed brief. Pass -1 (unknown) there; the
# decision then launches on a changed fingerprint, which is the safe direction (a skipped session while work exists is the worse failure).
# Gate-awareness: an explicit 0 means every candidate is gated (hold flag, excluded site or company, frozen, cap reached, waiting on a date) or done, so
# the tick says skipped-idle, starts nothing and uses no slot of the day cap. A kill switch outranks everything.
Set-StrictMode -Version Latest

# Below this much free RAM the tick says skipped-lowram instead of launching another session.
$script:TickRamFloorMb = 800
# Back off after an idle or failed run, reset on a fingerprint change.
$script:TickBackoffMinutes = @(10, 20, 40)

# One printable row per item of a part value: a scalar as is, an object or hashtable as its sorted key=value pairs.
function ConvertTo-FingerprintRow($Item) {
  if ($null -eq $Item) { return '' }
  if ($Item -is [string] -or $Item -is [ValueType]) { return "$Item" }   # before the object case: a string also tests true for [pscustomobject]
  if ($Item -is [System.Collections.IDictionary]) { return (($Item.Keys | Sort-Object | ForEach-Object { "$_=$($Item[$_])" }) -join ',') }
  if ($Item -is [pscustomobject]) { return (($Item.PSObject.Properties | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',') }
  "$Item"
}

function Get-WorkFingerprint {
  <#
    Stable 12-hex fingerprint of the state a lane works from.

    -Parts is an ordered hashtable the caller fills, for the job lanes for example:
      postings = ids of new postings that match the preferences
      statuses = application statuses (id:status rows, or a status-count table)
      inbox    = the newest inbox classification
      config   = the modification times of the config files

    Neither the order of the keys nor the order of the rows inside a part matters (both are sorted), so a re-read of the same state yields the same
    fingerprint. Any single value changing yields a different one.
  #>
  param([System.Collections.IDictionary]$Parts = ([ordered]@{}))
  $lines = [Collections.Generic.List[string]]::new()
  foreach ($k in @($Parts.Keys | Sort-Object)) {
    $v = $Parts[$k]
    $items = if ($null -eq $v) { @() } elseif ($v -is [string] -or $v -is [ValueType]) { @($v) } else { @($v) }
    $rows = @($items | ForEach-Object { ConvertTo-FingerprintRow $_ } | Sort-Object)
    if ($rows.Count -eq 0) { $lines.Add("$k=") } else { foreach ($r in $rows) { $lines.Add("$k=$r") } }
  }
  $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))
  $hash = ([Security.Cryptography.SHA256]::HashData($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
  $hash.Substring(0, 12)
}

# $false when the snapshot carries nothing to hash: an unread ledger, an empty parts table or a failed read. The decision treats an unknown
# fingerprint as "cannot prove nothing changed" and launches.
function Test-FingerprintKnown([System.Collections.IDictionary]$Parts = ([ordered]@{})) {
  foreach ($k in $Parts.Keys) {
    $v = $Parts[$k]
    if ($null -eq $v) { continue }
    if ($v -is [string]) { if (-not [string]::IsNullOrWhiteSpace($v)) { return $true }; continue }
    if ($v -is [ValueType]) { return $true }
    if (@($v).Count -gt 0) { return $true }
  }
  $false
}

function Get-TickBackoffMinutes {
  # Minutes to wait after the given backoff level (1 = first idle/failed run). Level 0 = no backoff.
  param([int]$Level = 0)
  if ($Level -le 0) { return 0 }
  $idx = [Math]::Min($Level, $script:TickBackoffMinutes.Count) - 1
  [int]$script:TickBackoffMinutes[$idx]
}

function Get-NextBackoffLevel {
  # Next level after a run: 0 when the fingerprint changed or the run did real work (the backoff resets), otherwise one step up for an idle or failed
  # run, capped at the last level.
  param([int]$Level = 0, [bool]$FingerprintChanged = $false, [string]$Outcome = '')
  if ($FingerprintChanged) { return 0 }
  if ($Outcome -notin @('idle', 'parked-work', 'failed')) { return 0 }
  [Math]::Min($Level + 1, $script:TickBackoffMinutes.Count)
}

function Get-LaneTickDecision {
  <#
    The one decision a tick makes. Returns Decision, Reason, Changed, BackoffMinutes, BackoffLevel.

    Decision words: launch, skipped-killswitch, skipped-running, skipped-lowram, skipped-idle, skipped-nochange, skipped-backoff.

    Order matters: a kill switch stops everything; a running session is never double-started; a rig that is out of RAM does not start anything; then
    work evidence decides, and "cannot prove nothing changed" launches.

    -KillSwitch    : the name of a kill switch that is on (engine-off, apply-off, <lane>-pause), or '' for none.
    -WorkableCount : number of workable candidates, or -1 when the caller did not prove it (see the file header). Only an explicit 0 produces skipped-idle.
  #>
  param(
    [string]$Fingerprint = '',
    [string]$LastFingerprint = '',
    $LastOutcome = '',
    [int]$WorkableCount = -1,
    [bool]$Running = $false,
    [int]$FreeMb = [int]::MaxValue,
    [int]$RamFloorMb = $script:TickRamFloorMb,
    [double]$MinutesSinceLastRun = [double]::MaxValue,
    [int]$BackoffLevel = 0,
    [bool]$FingerprintKnown = $true,
    [string]$KillSwitch = ''
  )
  $changed = $FingerprintKnown -and ($Fingerprint -ne $LastFingerprint)

  $make = {
    param([string]$decision, [string]$reason, [int]$level)
    [pscustomobject]@{
      Decision       = $decision
      Reason         = $reason
      Changed        = $changed
      BackoffMinutes = (Get-TickBackoffMinutes $level)
      BackoffLevel   = $level
    }
  }

  if ($KillSwitch) { return (& $make 'skipped-killswitch' "kill switch $KillSwitch is on" $BackoffLevel) }
  if ($Running) { return (& $make 'skipped-running' 'a session for this lane is already running' $BackoffLevel) }
  if ($FreeMb -lt $RamFloorMb) { return (& $make 'skipped-lowram' "free RAM $FreeMb MB is under the $RamFloorMb MB floor" $BackoffLevel) }
  if (-not $FingerprintKnown) { return (& $make 'launch' 'fingerprint unknown: cannot prove nothing changed' $BackoffLevel) }
  if ($WorkableCount -eq 0) { return (& $make 'skipped-idle' 'every candidate is gated or done: no workable item' $BackoffLevel) }

  if ($changed) { return (& $make 'launch' 'fingerprint changed' 0) }

  $wait = Get-TickBackoffMinutes $BackoffLevel
  if ($wait -gt 0 -and $MinutesSinceLastRun -lt $wait) {
    return (& $make 'skipped-backoff' ("last outcome {0}: next try in {1} min" -f $(if ($LastOutcome) { $LastOutcome } else { 'unknown' }), $wait) $BackoffLevel)
  }
  (& $make 'skipped-nochange' 'fingerprint unchanged since the last run' $BackoffLevel)
}

function Format-LaneTickLine {
  <#
    The one log line per tick: fingerprint changed y/n, workable candidates, decision, reason.
    Grep-friendly: every field is key=value and the line has no quotes.
  #>
  param(
    [Parameter(Mandatory)][string]$Lane,
    [Parameter(Mandatory)]$Result,
    [string]$Fingerprint = '',
    [bool]$FingerprintKnown = $true,
    [int]$WorkableCount = -1,
    [string]$WhenUtc = ''
  )
  $fp = if ($FingerprintKnown -and $Fingerprint) { $Fingerprint } else { 'unknown' }
  $workable = if ($WorkableCount -ge 0) { "$WorkableCount" } else { 'unknown' }
  $when = if ($WhenUtc) { $WhenUtc } else { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
  $reason = ("$($Result.Reason)" -replace '\s+', ' ').Trim()
  "$when lane=$Lane fp=$fp changed=$(if ($Result.Changed) { 'yes' } else { 'no' }) workable=$workable decision=$($Result.Decision) reason=$reason"
}

# ---------------------------------------------------------------- what the last real run left behind (written by the launcher, read by the tick)
function Get-TickStatePath([string]$StateDir, [string]$Lane) { Join-Path $StateDir "tick-$Lane.json" }

# fingerprint taken AFTER the run (so the lane's own writes do not count as a change), outcome (work / idle / failed / parked-work), backoff level.
function Write-TickState([string]$StateDir, [string]$Lane, [string]$Fingerprint, [string]$Outcome, [int]$BackoffLevel = 0, [datetime]$FinishedUtc = ([datetime]::UtcNow)) {
  if (-not (Test-Path -LiteralPath $StateDir)) { $null = New-Item -ItemType Directory -Force -Path $StateDir }
  $o = [ordered]@{ version = 1; fingerprint = $Fingerprint; outcome = $Outcome; backoffLevel = $BackoffLevel; finishedUtc = $FinishedUtc.ToUniversalTime().ToString('o') }
  [IO.File]::WriteAllText((Get-TickStatePath $StateDir $Lane), ($o | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
}

function Read-TickState([string]$StateDir, [string]$Lane, [datetime]$NowUtc = ([datetime]::UtcNow)) {
  $none = [pscustomobject]@{ Exists = $false; Fingerprint = ''; Outcome = ''; BackoffLevel = 0; MinutesSinceLastRun = [double]::MaxValue }
  $path = Get-TickStatePath $StateDir $Lane
  if (-not (Test-Path -LiteralPath $path)) { return $none }
  try {
    $j = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $mins = [double]::MaxValue
    # ConvertFrom-Json hands back a DateTime: read it as UTC, not local
    if ($j.finishedUtc) { $mins = ($NowUtc.ToUniversalTime() - [datetimeoffset]::Parse([string]$j.finishedUtc, [cultureinfo]::InvariantCulture, 'AssumeUniversal,AdjustToUniversal').UtcDateTime).TotalMinutes }
    [pscustomobject]@{ Exists = $true; Fingerprint = [string]$j.fingerprint; Outcome = [string]$j.outcome; BackoffLevel = [int]$j.backoffLevel; MinutesSinceLastRun = $mins }
  } catch { $none }   # an unreadable state reads as "no previous run": the tick then launches, the safe direction
}
