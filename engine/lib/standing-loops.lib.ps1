# Functions only; dot-source it (after queue.lib.ps1, and gates.lib.ps1 for the optional gates check). No side effects at load.
# Standing loops that ride the hourly cadence:
#   (1) OUTCOME WATCHER: a confirmation (email or page, saved as a file by the verify lane) is recorded once, deduped by confirmation id.
#   (2) DAILY READINESS SWEEP: every filled/validated item older than a day is re-verified: is the posting still open, did the form change?
# They read, and they move an item only to a SAFER status (confirmed, closed, needs-human). Never submit, never fill, never send mail.
# The ledger and the posting check are injected scriptblocks, so tests need no Python, browser or network.
# A rate limit (429) is a hard stop: the first one ends the pass, nothing retries into it.
Set-StrictMode -Version Latest

$script:StandingReadinessStatuses = @('filled', 'validated')

function Get-StandingLoopStatePath([string]$Root) { Join-Path $Root 'standing-loops-state.json' }

function Read-StandingLoopState([string]$Root) {
  $path = Get-StandingLoopStatePath $Root
  if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ Path = $path; Exists = $false; SeenConfirmationIds = @(); LastReadinessUtc = $null } }
  $raw = Get-Content -Raw -LiteralPath $path -Encoding utf8 | ConvertFrom-Json
  $seen = if ($raw.PSObject.Properties['seenConfirmationIds'] -and $raw.seenConfirmationIds) { @($raw.seenConfirmationIds | ForEach-Object { [string]$_ }) } else { @() }
  $lr = if ($raw.PSObject.Properties['lastReadinessUtc']) { ConvertTo-QueueUtc $raw.lastReadinessUtc } else { $null }
  [pscustomobject]@{ Path = $path; Exists = $true; SeenConfirmationIds = $seen; LastReadinessUtc = $lr }
}

function Write-StandingLoopState([string]$Root, [string[]]$SeenConfirmationIds, [Nullable[datetime]]$LastReadinessUtc) {   # $null = the sweep has not run yet
  $path = Get-StandingLoopStatePath $Root
  $dir = Split-Path -Parent $path
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $obj = [ordered]@{
    version = 1
    updatedUtc = ([datetime]::UtcNow).ToString('o')
    lastReadinessUtc = $(if ($LastReadinessUtc) { $LastReadinessUtc.ToUniversalTime().ToString('o') } else { $null })
    seenConfirmationIds = @($SeenConfirmationIds | Select-Object -Unique | Select-Object -Last 500)   # bounded
  }
  [IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
  $path
}

function Test-Standing429([object]$Err) { "$Err" -match '\b429\b|Too Many Requests|rate limit' }

# Confirmation files the verify lane saves under <home>/confirmations: one JSON object or an array of them, each { id, job_id, received }.
# A file that cannot be read is returned as an error record (the watcher reports it) and never stops the others.
function Read-ConfirmationFiles([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir)) { return }
  foreach ($f in Get-ChildItem -LiteralPath $Dir -Filter '*.json' -File | Sort-Object Name) {
    try { foreach ($r in @(Get-Content -Raw -LiteralPath $f.FullName -Encoding utf8 | ConvertFrom-Json)) { $r } }
    catch { [pscustomobject]@{ id = ''; job_id = ''; error = "unreadable confirmation file $($f.Name): $($_.Exception.Message -replace '\s+', ' ')" } }
  }
}


function Invoke-OutcomeWatcher {
  param(
    [Parameter(Mandatory)][scriptblock]$Ledger,
    [Parameter(Mandatory)][scriptblock]$Confirmations,   # { <records: id, job_id, received> }
    [Parameter(Mandatory)][string]$StateRoot,
    [datetime]$NowUtc = ([datetime]::UtcNow)
  )
  $state = Read-StandingLoopState $StateRoot
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($s in @($state.SeenConfirmationIds)) { [void]$seen.Add([string]$s) }
  $recorded = [Collections.Generic.List[object]]::new(); $errors = [Collections.Generic.List[string]]::new(); $scanned = 0
  try {
    foreach ($c in @(& $Confirmations | Where-Object { $null -ne $_ })) {
      $err = Get-GateField $c 'error'; $cid = Get-GateField $c 'id'; $jid = Get-GateField $c 'job_id'
      if ($err) { $errors.Add($err); continue }
      if (-not $cid -or -not $jid) { $errors.Add("confirmation record without id or job_id: id='$cid' job_id='$jid'"); continue }
      $scanned++
      if ($seen.Contains($cid)) { continue }   # recorded once, deduped by id
      $job = $null
      try { $job = Invoke-QueueLedger $Ledger @('get-job', $jid) } catch { if (Test-Standing429 $_.Exception.Message) { throw }; $job = $null }
      if ($null -eq $job) { $errors.Add("confirmation $cid names unknown job $jid"); [void]$seen.Add($cid); continue }
      $status = Get-GateField $job 'status'
      if ($status -eq 'confirmed') { [void]$seen.Add($cid); continue }
      if ($status -ne 'submitted') { $errors.Add("confirmation $cid for job $jid in status '$status': not recorded (only a submitted job is confirmed)"); continue }
      try {
        Invoke-QueueLedger $Ledger @('record-outcome', $jid, '--outcome', 'confirmed', '--ref', $cid) | Out-Null   # the ledger CLI refuses set-status for door-only statuses; this is the sanctioned path, and it only moves submitted -> confirmed
        Invoke-QueueLedger $Ledger @('add-event', '--lane', 'verify', '--action', 'outcome', '--result', 'confirmed') | Out-Null
        [void]$seen.Add($cid)
        $recorded.Add([pscustomobject]@{ JobId = $jid; ConfirmationId = $cid })
      } catch {
        if (Test-Standing429 $_.Exception.Message) { throw }
        $errors.Add("confirmation $cid job ${jid}: record failed: $($_.Exception.Message)")
      }
    }
  } catch {
    if (Test-Standing429 $_.Exception.Message) { throw [System.InvalidOperationException]::new("STANDING_429: $($_.Exception.Message)", $_.Exception) }
    $errors.Add("outcome watcher: $($_.Exception.Message)")
  }
  [pscustomobject]@{ Recorded = @($recorded.ToArray()); Errors = @($errors.ToArray()); SeenConfirmationIds = @($seen); Scanned = $scanned }
}

# Due = filled or validated, not held, and older than MinAgeHours (age from `updated`, else first_seen; a date that cannot be read counts as due).
function Test-ReadinessDue($Job, [datetime]$NowUtc, [int]$MinAgeHours = 24) {
  if ((Get-GateField $Job 'status') -notin $script:StandingReadinessStatuses) { return $false }
  if ((Get-JobHoldVerdict $Job).Held) { return $false }
  $stamp = Get-GateField $Job 'updated'; if (-not $stamp) { $stamp = Get-GateField $Job 'first_seen' }
  $at = ConvertTo-QueueUtc $stamp
  if ($null -eq $at) { return $true }
  (($NowUtc.ToUniversalTime() - $at).TotalHours -ge $MinAgeHours)
}

# $Check = what the posting check saw now: @{ Open = bool; FormHash = string }. NewStatus is $null when nothing changes.
# A validator PASS is bound to the form hash, so a changed form sends the item back to a person; a closed posting is closed.
function Get-ReadinessVerdict($Job, $Check, $Gates = $null) {
  if ($Gates -and (Get-Command Get-GatesExcludedReason -ErrorAction SilentlyContinue)) {
    $ex = Get-GatesExcludedReason $Gates $Job
    if ($ex) { return [pscustomobject]@{ Status = 'excluded'; NewStatus = 'needs-human'; Reason = $ex } }
  }
  $open = if ($Check -is [System.Collections.IDictionary]) { $Check['Open'] } elseif ($Check -and $Check.PSObject.Properties['Open']) { $Check.Open } else { $null }
  if ($open -isnot [bool]) { return [pscustomobject]@{ Status = 'unreadable'; NewStatus = $null; Reason = 'posting check gave no open/closed answer' } }
  if (-not $open) { return [pscustomobject]@{ Status = 'closed'; NewStatus = 'closed'; Reason = 'readiness sweep: posting is no longer open' } }
  $was = Get-GateField $Job 'form_hash'; $now = Get-GateField $Check 'FormHash'
  if ($was -and $now -and $was -ne $now) { return [pscustomobject]@{ Status = 'form-changed'; NewStatus = 'needs-human'; Reason = "readiness sweep: form changed since it was filled ($was -> $now)" } }
  [pscustomobject]@{ Status = 'ok'; NewStatus = $null; Reason = '' }
}

function Invoke-ReadinessSweep {
  param(
    [Parameter(Mandatory)][scriptblock]$Ledger,
    [Parameter(Mandatory)][scriptblock]$CheckPosting,   # { param($job) @{ Open = $true; FormHash = '...' } }  read-only; may throw
    [datetime]$NowUtc = ([datetime]::UtcNow),
    [int]$MinAgeHours = 24,
    [object]$Gates = $null
  )
  $changed = [Collections.Generic.List[object]]::new(); $errors = [Collections.Generic.List[string]]::new(); $checked = 0
  try {
    foreach ($job in @(Read-QueueJobs $Ledger $script:StandingReadinessStatuses | Where-Object { Test-ReadinessDue $_ $NowUtc $MinAgeHours })) {
      $check = $null
      try { $check = & $CheckPosting $job }
      catch {
        if (Test-Standing429 $_.Exception.Message) { throw }
        $errors.Add("job $($job.id): posting check failed, nothing changed: $($_.Exception.Message -replace '\s+', ' ')")   # a failed read is not a closed posting
        continue
      }
      $checked++
      $v = Get-ReadinessVerdict $job $check $Gates
      if ($v.Status -eq 'unreadable') { $errors.Add("job $($job.id): $($v.Reason)"); continue }
      if (-not $v.NewStatus) { continue }
      try {
        Invoke-QueueLedger $Ledger @('set-status', $job.id, $v.NewStatus, '--reason', $v.Reason) | Out-Null
        Invoke-QueueLedger $Ledger @('add-event', '--lane', 'verify', '--action', 'readiness', '--result', $v.Status) | Out-Null
        $changed.Add([pscustomobject]@{ JobId = $job.id; From = $job.status; To = $v.NewStatus; Why = $v.Status })
      } catch {
        if (Test-Standing429 $_.Exception.Message) { throw }
        $errors.Add("job $($job.id): status change failed: $($_.Exception.Message -replace '\s+', ' ')")
      }
    }
  } catch {
    if (Test-Standing429 $_.Exception.Message) { throw [System.InvalidOperationException]::new("STANDING_429: $($_.Exception.Message)", $_.Exception) }
    $errors.Add("readiness sweep: $($_.Exception.Message)")
  }
  [pscustomobject]@{ Changed = @($changed.ToArray()); Errors = @($errors.ToArray()); Checked = $checked; LastReadinessUtc = $NowUtc }
}
