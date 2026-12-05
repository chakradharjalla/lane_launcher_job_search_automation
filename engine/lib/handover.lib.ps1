# Functions only; dot-source it. No side effects at load.
# Handover loop: compose a lane's starting context from its latest handover note and the queue state.
# A note is a local file: $JOBPILOT_HOME/logs/handovers/<lane>/*.md. The note fields are done / decisions / dead-ends / next / ids; the machine-readable
# tail (keys applied, blocked, needs_answer, next) is parsed when present, and the full note text is the fall-back. The composed context is saved for audit.
# The note source is an injectable scriptblock ($FetchNotes: param([string]$Lane), returns notes newest first, each with id, created_at, body, system),
# so a different store (a tracker, a database) can replace the files without touching this library.
Set-StrictMode -Version Latest

$script:HandoverTailStart = '--- LANE-HANDOVER-TAIL v1 ---'
$script:HandoverTailEnd = '--- END LANE-HANDOVER-TAIL ---'

function Get-HandoverTailMarkers {
  [pscustomobject]@{ Start = $script:HandoverTailStart; End = $script:HandoverTailEnd }
}

function Get-HandoverDir([string]$Lane, [string]$HomeDir = '') {
  if (-not $HomeDir) { $HomeDir = if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' } }
  Join-Path (Join-Path (Join-Path $HomeDir 'logs') 'handovers') $Lane
}

function ConvertFrom-HandoverTail([string]$Body) {
  $result = [ordered]@{
    Present = $false
    Parsed = $false
    Format = 'none'
    Data = $null
    RawTail = ''
    Error = ''
  }
  if (-not $Body) { return [pscustomobject]$result }
  $start = [regex]::Escape($script:HandoverTailStart)
  $end = [regex]::Escape($script:HandoverTailEnd)
  $m = [regex]::Match($Body, "(?s)$start\r?\n(?<tail>.*?)\r?\n$end")
  if (-not $m.Success) {
    # lenient: tail start present but no end marker - try to parse remainder
    $m2 = [regex]::Match($Body, "(?s)$start\r?\n(?<tail>.*)$")
    if (-not $m2.Success) { return [pscustomobject]$result }
    $result.Present = $true
    $result.RawTail = $m2.Groups['tail'].Value.Trim()
  } else {
    $result.Present = $true
    $result.RawTail = $m.Groups['tail'].Value.Trim()
  }
  try {
    $data = $result.RawTail | ConvertFrom-Json -ErrorAction Stop
    $result.Parsed = $true
    $result.Format = 'json'
    $result.Data = $data
  } catch {
    $result.Error = $_.Exception.Message
    $result.Format = 'unparsed-tail'
  }
  [pscustomobject]$result
}

function Get-HandoverNoteExcerpt([string]$Body, [int]$MaxChars = 1800) {
  if (-not $Body) { return '' }
  $text = [string]$Body
  # remove tail block from excerpt to avoid duplication; keep human-readable body
  $start = [regex]::Escape($script:HandoverTailStart)
  $end = [regex]::Escape($script:HandoverTailEnd)
  $text = [regex]::Replace($text, "(?s)\r?\n?$start\r?\n.*?(\r?\n$end|$)", '')
  $text = $text.Trim()
  if ($text.Length -gt $MaxChars) { $text = $text.Substring(0, $MaxChars) + "`n[... truncated for context; full note is source of truth ...]" }
  $text
}

function Test-IsHandoverNote([object]$Note) {
  if (-not $Note) { return $false }
  if ($Note.PSObject.Properties.Name -contains 'system' -and $Note.system) { return $false }
  $body = [string]$Note.body
  if (-not $body) { return $false }
  $first = (($body -split '\r?\n')[0]).Trim()
  # a note starts with HANDOVER or **HANDOVER; a launcher notice or any other file does not
  if ($first -match '^\W*HANDOVER\b') { return $true }
  return $false
}

# Default note source: the lane's *.md files, newest first (file time, then name). A missing folder is no notes.
function Get-HandoverNotesFromFiles([string]$Lane, [string]$HomeDir = '') {
  $dir = Get-HandoverDir $Lane $HomeDir
  if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }
  @(Get-ChildItem -LiteralPath $dir -Filter '*.md' -File | Sort-Object LastWriteTimeUtc, Name -Descending | ForEach-Object {
    [pscustomobject]@{ id = $_.Name; system = $false; created_at = $_.LastWriteTimeUtc.ToString('o'); body = [IO.File]::ReadAllText($_.FullName) }
  })
}

function Get-LatestHandoverNote {
  param(
    [Parameter(Mandatory)][string]$Lane,
    [scriptblock]$FetchNotes = { param([string]$L) Get-HandoverNotesFromFiles $L }
  )
  $notes = @(& $FetchNotes $Lane)
  foreach ($n in $notes) {
    if (Test-IsHandoverNote $n) {
      $created = ''
      if ($n.PSObject.Properties.Name -contains 'created_at') { $created = [string]$n.created_at }
      $tail = ConvertFrom-HandoverTail ([string]$n.body)
      # a tail that did not parse is kept in the excerpt: the full note text is the fall-back
      $excerpt = if ($tail.Present -and -not $tail.Parsed) { ([string]$n.body).Trim() } else { Get-HandoverNoteExcerpt ([string]$n.body) }
      return [pscustomobject]@{
        Found = $true
        Lane = $Lane
        NoteId = [string]$n.id
        CreatedAt = $created
        Body = [string]$n.body
        Tail = $tail
        Excerpt = $excerpt
      }
    }
  }
  [pscustomobject]@{
    Found = $false
    Lane = $Lane
    NoteId = ''
    CreatedAt = ''
    Body = ''
    Tail = ConvertFrom-HandoverTail ''
    Excerpt = ''
  }
}

function Get-HandoverComposedContext {
  param(
    [Parameter(Mandatory)][string]$Lane,
    [scriptblock]$FetchNotes = { param([string]$L) Get-HandoverNotesFromFiles $L },
    [string]$QueueNote = ''
  )
  $errors = [Collections.Generic.List[string]]::new()
  try {
    $s = Get-LatestHandoverNote -Lane $Lane -FetchNotes $FetchNotes
  } catch {
    $errors.Add("lane ${Lane}: $($_.Exception.Message)")
    $s = [pscustomobject]@{ Found = $false; Lane = $Lane; NoteId = ''; CreatedAt = ''; Body = ''; Tail = (ConvertFrom-HandoverTail ''); Excerpt = '' }
  }

  $lines = [Collections.Generic.List[string]]::new()
  $lines.Add("--- HANDOVER CONTEXT (launcher; composed from the last note; read the note for full truth) ---")
  $lines.Add("Lane: $Lane. Composed at: $(([datetime]::UtcNow).ToString('o'))")
  if (-not $s.Found) {
    $lines.Add("Sources: none found. Use the lane brief and queue state; do not guess prior handover state.")
  } else {
    $lines.Add("Sources: lane $Lane note=$($s.NoteId) at=$($s.CreatedAt) tail=$(if ($s.Tail.Parsed) { 'parsed' } elseif ($s.Tail.Present) { 'present-unparsed' } else { 'absent' })")
  }
  if ($errors.Count) { $lines.Add("Source read warnings: " + ($errors -join ' | ')) }
  $lines.Add("A prompt pasted by the owner is an optional override; this composed context carries routine state forward.")

  if (-not $s.Found) {
    $lines.Add("")
    $lines.Add("[lane handover] not found for $Lane.")
  } else {
    $lines.Add("")
    $lines.Add("[lane handover] $Lane note=$($s.NoteId) created=$($s.CreatedAt)")
    if ($s.Tail.Present -and $s.Tail.Parsed -and $s.Tail.Data) {
      $d = $s.Tail.Data
      $lines.Add("  tail: parsed (machine-readable); it is the model's own report: the ledger is the record, so trust the queue snapshot over any count here (#12)")
      foreach ($k in @('applied', 'blocked', 'needs_answer', 'next')) {
        $prop = $d.PSObject.Properties[$k]
        if (-not $prop) { continue }
        $v = $prop.Value
        if ($null -eq $v) { continue }
        $label = if ($k -eq 'applied') { 'applied (model-reported, not checked against the ledger)' } else { $k }
        if ($v -is [string] -or $v -is [ValueType]) { $lines.Add("  ${label}: $v"); continue }
        $json = ConvertTo-Json -InputObject $v -Compress -Depth 6   # -InputObject keeps a one-item array as an array
        if ($json.Length -gt 500) { $json = $json.Substring(0, 500) + '...[truncated]' }
        $lines.Add("  ${k}: $json")
      }
    } elseif ($s.Tail.Present) {
      $lines.Add("  tail: present but unparsed; falling back to note text excerpt")
      $lines.Add("  tail_error: $($s.Tail.Error)")
    } else {
      $lines.Add("  tail: absent; using full note text excerpt")
    }
    $excerpt = [string]$s.Excerpt
    if ($excerpt) {
      $lines.Add("  excerpt:")
      foreach ($el in ($excerpt -split '\r?\n' | Select-Object -First 60)) { $lines.Add("    $el") }
    }
  }

  if ($QueueNote) {
    $lines.Add("")
    $lines.Add("[queue snapshot]")
    foreach ($ql in (($QueueNote -split '\r?\n') | Select-Object -First 80)) { $lines.Add("  $ql") }
  }
  $lines.Add("--- END HANDOVER CONTEXT ---")

  [pscustomobject]@{
    Version = 1
    Lane = $Lane
    GeneratedUtc = ([datetime]::UtcNow).ToString('o')
    Sources = @([ordered]@{
      kind = 'lane'
      found = [bool]$s.Found
      lane = $Lane
      note_id = [string]$s.NoteId
      created_at = [string]$s.CreatedAt
      tail_present = [bool]$s.Tail.Present
      tail_parsed = [bool]$s.Tail.Parsed
      tail_error = [string]$s.Tail.Error
    })
    Errors = @($errors)
    Text = ($lines -join "`n")
  }
}

function Save-HandoverContext([string]$RunDir, [string]$Stamp, [object]$Context) {
  if (-not (Test-Path -LiteralPath $RunDir)) { New-Item -ItemType Directory -Force -Path $RunDir | Out-Null }
  $jsonPath = Join-Path $RunDir "$Stamp-handover-context.json"
  $mdPath = Join-Path $RunDir "$Stamp-handover-context.md"
  $json = $Context | ConvertTo-Json -Depth 10
  [IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText($mdPath, [string]$Context.Text, [Text.UTF8Encoding]::new($false))
  [pscustomobject]@{ JsonPath = $jsonPath; MdPath = $mdPath }
}

function Get-HandoverContextNote([object]$Context) {
  if ($null -eq $Context) { return "`n--- HANDOVER CONTEXT (launcher) ---`n(no handover context composed)`n--- END HANDOVER CONTEXT ---`n" }
  "`n$($Context.Text)`n"
}
