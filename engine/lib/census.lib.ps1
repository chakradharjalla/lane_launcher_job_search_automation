# Functions only; dot-source it. No side effects at load.
# Startup census: a compact delta per lane since that lane's last SUCCESSFUL run (new postings, status changes, new mailbox classifications, gate
# changes). Summaries only, no raw JSON. The watermark advances only after a successful run, so a failed run re-emits the same window next time.
# A rate-limit error (429 and the like) from the fetcher stops the launch before any lane starts: Invoke-LaneCensus returns what it has with
# Stop = $true and the caller must exit before it starts a session.
#
# The ledger is read through an injectable scriptblock ($FetchEvents: param([string[]]$LedgerArgs), returns the events as objects or as a JSON string),
# so a test needs neither Python nor SQLite. The default, Invoke-CensusLedger, runs `python engine/tools/ledger.py --home <HOME> events --since ...`.
#
# Event kinds are told apart by the action word of the ledger's events table:
#   set-status:<job id>  result "<status>[: reason]"   -> a status change
#   add-job:<job id> or discovered:<job id>            -> a new posting
#   classify:<message id> / inbox:<message id>         -> a mailbox classification (result = the class: reply, rejection, interview, ...)
#   gate:<name>                                        -> a gate change
# Anything else is not part of the census.
Set-StrictMode -Version Latest

function Get-CensusWatermarkPath([string]$StateDir, [string]$Lane) {
  Join-Path $StateDir "census-watermark-$Lane.json"
}

function Read-CensusWatermark([string]$StateDir, [string]$Lane) {
  $path = Get-CensusWatermarkPath $StateDir $Lane
  if (-not (Test-Path -LiteralPath $path)) {
    return [pscustomobject]@{ Path = $path; Exists = $false; WatermarkUtc = $null; LastGoodRunUtc = $null; Raw = $null }
  }
  $raw = Get-Content -Raw -LiteralPath $path -Encoding utf8
  $obj = $raw | ConvertFrom-Json
  $wm = $null
  $dtoStyle = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
  if ($obj.PSObject.Properties.Name -contains 'watermarkUtc' -and $obj.watermarkUtc) {
    try { $wm = [datetimeoffset]::Parse([string]$obj.watermarkUtc, [cultureinfo]::InvariantCulture, $dtoStyle).UtcDateTime } catch { $wm = $null }
  }
  $lg = $null
  if ($obj.PSObject.Properties.Name -contains 'lastGoodRunUtc' -and $obj.lastGoodRunUtc) {
    try { $lg = [datetimeoffset]::Parse([string]$obj.lastGoodRunUtc, [cultureinfo]::InvariantCulture, $dtoStyle).UtcDateTime } catch { $lg = $null }
  }
  [pscustomobject]@{ Path = $path; Exists = $true; WatermarkUtc = $wm; LastGoodRunUtc = $lg; Raw = $obj }
}

# Call this only after a run that ended well; nothing in this library calls it.
function Write-CensusWatermark([string]$StateDir, [string]$Lane, [datetime]$WatermarkUtc, [string]$RunStamp = '') {
  $path = Get-CensusWatermarkPath $StateDir $Lane
  if (-not (Test-Path -LiteralPath $StateDir)) { $null = New-Item -ItemType Directory -Force -Path $StateDir }
  $obj = [ordered]@{
    version = 1
    watermarkUtc = $WatermarkUtc.ToUniversalTime().ToString('o')
    lastGoodRunUtc = $WatermarkUtc.ToUniversalTime().ToString('o')
    runStamp = $RunStamp
  }
  [IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
  $path
}

function Test-Census429([object]$ErrorRecordOrMessage) {
  $m = "$ErrorRecordOrMessage"
  return [bool]($m -match '\b429\b|Too Many Requests|(?i)rate.?limit')
}

. (Join-Path $PSScriptRoot 'mcp-config.lib.ps1')   # Get-EnginePython: the one interpreter rule (python on Windows, python3 elsewhere; a Store python3 stub must never be picked)

# Default fetcher: the ledger CLI. $LedgerArgs is the part after --home, e.g. @('events','--since','2026-01-01T00:00:00Z').
function Invoke-CensusLedger([string[]]$LedgerArgs) {
  $homeDir = if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }
  $py = Get-EnginePython
  $ledger = Join-Path (Join-Path $PSScriptRoot '../tools') 'ledger.py'
  $out = & $py -I $ledger --home $homeDir @LedgerArgs
  if ($LASTEXITCODE -ne 0) { throw "ledger $($LedgerArgs -join ' ') failed (exit $LASTEXITCODE)" }
  $out
}

function Invoke-CensusFetch([scriptblock]$FetchEvents, [string[]]$LedgerArgs) {
  try {
    $out = & $FetchEvents $LedgerArgs
    if ($out -is [string]) { return @($out | ConvertFrom-Json) }
    return @($out)
  } catch {
    if (Test-Census429 $_.Exception.Message) { throw "rate limit during census: $($_.Exception.Message)" }
    throw
  }
}

function Get-CensusIso([object]$Value) {
  if ($null -eq $Value -or "$Value" -eq '') { return '' }
  try { return [datetimeoffset]::Parse([string]$Value, [cultureinfo]::InvariantCulture).UtcDateTime.ToString('o') } catch { return [string]$Value }
}

function Get-CensusSince([object]$Watermark) {
  if ($null -eq $Watermark) { return $null }
  if ($Watermark -is [datetime]) { return ([datetime]$Watermark).ToUniversalTime() }
  try { return [datetimeoffset]::Parse([string]$Watermark, [cultureinfo]::InvariantCulture).UtcDateTime } catch { return $null }
}

# Splits the events newer than $SinceUtc (all of them when $SinceUtc is $null) into the four census kinds. The ledger's --since is inclusive, so the
# boundary event is dropped here: it was already reported by the window that ended at the watermark.
function Get-CensusEventRows([object[]]$Events, $SinceUtc) {
  $posts = @(); $status = @(); $mail = @(); $gate = @()
  foreach ($e in @($Events | Where-Object { $_ })) {
    $t = Get-CensusIso $e.time
    if ($SinceUtc -and $t -and ([datetimeoffset]::Parse($t, [cultureinfo]::InvariantCulture).UtcDateTime -le $SinceUtc)) { continue }
    $action = [string]$e.action; $result = [string]$e.result
    $kind, $ref = if ($action.Contains(':')) { $action.Split(':', 2) } else { $action, '' }
    switch -Regex ($kind) {
      '^(add-job|discovered)$' { $posts += [pscustomobject]@{ At = $t; JobId = $ref; Detail = $result } }
      '^set-status$' {
        $st, $why = if ($result.Contains(': ')) { $result -split ': ', 2 } else { $result, '' }
        $status += [pscustomobject]@{ At = $t; JobId = $ref; Status = $st; Reason = $why }
      }
      '^(classify|inbox)$' { $mail += [pscustomobject]@{ At = $t; MessageId = $ref; Class = $result } }
      '^gate$' { $gate += [pscustomobject]@{ At = $t; Gate = $ref; Detail = $result } }
    }
  }
  [pscustomobject]@{
    NewPostings = @($posts | Sort-Object At); StatusChanges = @($status | Sort-Object At)
    Mailbox = @($mail | Sort-Object At); GateEvents = @($gate | Sort-Object At)
  }
}

function Get-CensusGatesSummary([string]$GatesPath, $SinceUtc = $null) {
  $summary = [ordered]@{ Present = $false; Updated = ''; ChangedSinceWatermark = $false; Excluded = 0; Frozen = 0; GatedQuestions = 0; Sequencing = 0; AutoSubmit = 'off'; Error = '' }
  if (-not $GatesPath -or -not (Test-Path -LiteralPath $GatesPath)) { $summary.Error = 'missing'; return [pscustomobject]$summary }
  try {
    $raw = Get-Content -Raw -LiteralPath $GatesPath -Encoding utf8 | ConvertFrom-Json
    $summary.Present = $true
    $has = { param($n) $raw.PSObject.Properties.Name -contains $n }
    if (& $has 'updated') { $summary.Updated = [string]$raw.updated }
    $summary.Excluded = $(if (& $has 'excludedSites') { @($raw.excludedSites).Count } else { 0 }) + $(if (& $has 'excludedCompanies') { @($raw.excludedCompanies).Count } else { 0 })
    $summary.Frozen = if (& $has 'frozenItems') { @($raw.frozenItems).Count } else { 0 }
    $summary.GatedQuestions = if (& $has 'gatedQuestions') { @($raw.gatedQuestions).Count } else { 0 }
    $summary.Sequencing = if (& $has 'sequencing') { @($raw.sequencing).Count } else { 0 }
    if ((& $has 'autoSubmit') -and $raw.autoSubmit.enabled -eq $true) { $summary.AutoSubmit = 'on' }
    # "updated" is a date, so a change on the day of the watermark counts as changed (the safe direction: say it rather than miss it)
    if ($SinceUtc -and $summary.Updated) { $d = [datetime]::MinValue; if ([datetime]::TryParse($summary.Updated, [cultureinfo]::InvariantCulture, 'AssumeUniversal,AdjustToUniversal', [ref]$d)) { $summary.ChangedSinceWatermark = ($d.Date -ge $SinceUtc.Date) } }
  } catch {
    $summary.Error = $_.Exception.Message
  }
  [pscustomobject]$summary
}

function Format-CensusDelta($Delta) {
  $wm = [string]$Delta.WatermarkUtc
  $wmDisplay = if ($wm) { $wm } else { '(none - first census window)' }
  $lines = [Collections.Generic.List[string]]::new()
  $lines.Add("CENSUS lane=$($Delta.Lane) watermark=$wmDisplay generated=$($Delta.GeneratedUtc)")
  $lines.Add("new_postings_since_watermark: $(@($Delta.NewPostings).Count)")
  foreach ($p in @($Delta.NewPostings | Select-Object -First 10)) { $lines.Add("  - job=$($p.JobId) at=$($p.At) $($p.Detail)".TrimEnd()) }
  $lines.Add("status_changes_since_watermark: $(@($Delta.StatusChanges).Count)")
  foreach ($s in @($Delta.StatusChanges | Select-Object -First 10)) { $lines.Add("  - job=$($s.JobId) status=$($s.Status) at=$($s.At)$(if ($s.Reason) { " reason=$($s.Reason)" })") }
  $lines.Add("new_mailbox_classifications: $(@($Delta.Mailbox).Count)")
  foreach ($m in @($Delta.Mailbox | Select-Object -First 10)) { $lines.Add("  - message=$($m.MessageId) class=$($m.Class) at=$($m.At)") }
  $g = $Delta.Gates
  $lines.Add("gates: excluded=$($g.Excluded) frozen=$($g.Frozen) gated_questions=$($g.GatedQuestions) sequencing=$($g.Sequencing) auto_submit=$($g.AutoSubmit) changed_since_watermark=$(if ($g.ChangedSinceWatermark) { 'yes' } else { 'no' })")
  foreach ($e in @($Delta.GateEvents | Select-Object -First 10)) { $lines.Add("  - gate=$($e.Gate) at=$($e.At) $($e.Detail)".TrimEnd()) }
  if ($Delta.Partial) { $lines.Add("partial: $($Delta.PartialReason)") }
  ($lines -join "`n")
}

# Computes the delta. Never throws for a rate limit: it returns the partial delta with Stop = $true, and the caller must not start any lane.
# Any other fetch error also stops (Stop = $true): a census that could not read the ledger is not a census.
function Invoke-LaneCensus {
  param(
    [Parameter(Mandatory)][string]$Lane,
    [Parameter(Mandatory)][string]$StateDir,
    [scriptblock]$FetchEvents = { param([string[]]$LedgerArgs) Invoke-CensusLedger $LedgerArgs },
    [string]$GatesPath = '',
    [datetime]$NowUtc = ([datetime]::UtcNow)
  )
  $wm = Read-CensusWatermark $StateDir $Lane
  $since = Get-CensusSince $wm.WatermarkUtc
  $delta = [ordered]@{
    Version = 1
    Lane = $Lane
    WatermarkUtc = if ($since) { $since.ToString('o') } else { '' }
    GeneratedUtc = $NowUtc.ToUniversalTime().ToString('o')
    NewPostings = @(); StatusChanges = @(); Mailbox = @(); GateEvents = @()
    Gates = Get-CensusGatesSummary $GatesPath $since
    Partial = $false
    PartialReason = ''
    RateLimited = $false
    Stop = $false
  }
  try {
    $ledgerArgs = @('events') + $(if ($since) { @('--since', $since.ToString('yyyy-MM-ddTHH:mm:ssZ')) } else { @() })
    $rows = Get-CensusEventRows (Invoke-CensusFetch $FetchEvents $ledgerArgs) $since
    $delta.NewPostings = $rows.NewPostings; $delta.StatusChanges = $rows.StatusChanges; $delta.Mailbox = $rows.Mailbox; $delta.GateEvents = $rows.GateEvents
  } catch {
    $delta.Partial = $true; $delta.Stop = $true
    $delta.RateLimited = (Test-Census429 $_.Exception.Message)
    $delta.PartialReason = "CENSUS_STOP: $($_.Exception.Message)"
  }
  $delta.Summary = Format-CensusDelta ([pscustomobject]$delta)
  [pscustomobject]$delta
}

function Get-CensusNote([object]$Census) {
  if ($null -eq $Census) { return "`n--- CENSUS (launcher) ---`n(no census data)`n--- END CENSUS ---`n" }
  "`n--- CENSUS (launcher) ---`n$($Census.Summary)`n--- END CENSUS ---`n"
}
