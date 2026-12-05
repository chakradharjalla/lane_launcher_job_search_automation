#Requires -Version 7.0
# Handover loop: a lane's starting context is composed from its latest handover note (a local file, or an injected source), the machine-readable
# tail is parsed with a lenient fall-back to the full text, the composed context is saved for audit, and a missing note does not stop the run.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
# Dot-sourced on purpose: only `. Import-UnderTest` leaves the functions visible in this scope.
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/handover.lib.ps1')

$tmp = New-TestScratch 'handover'

$body = @"
HANDOVER apply-run run-1 2026-01-01T10:00:00Z
done:      - applied ExampleCo/senior-eng (confirmed)
decisions: - skipped OtherCo: requires clearance
dead-ends: - tenant X: CAPTCHA, queued needs-human
next:      - apply-run: items q-118, q-121
ids:       ledger rows 312-318
--- LANE-HANDOVER-TAIL v1 ---
{"applied":2,"blocked":1,"needs_answer":["q-121:salary"],"next":["q-118"]}
--- END LANE-HANDOVER-TAIL ---
NEXT PROMPT: lane=apply-run; item=q-118
"@
Check 'markers are the v1 strings' { $m = Get-HandoverTailMarkers; "$($m.Start)|$($m.End)" } '--- LANE-HANDOVER-TAIL v1 ---|--- END LANE-HANDOVER-TAIL ---'

# ---- tail parser
$tail = ConvertFrom-HandoverTail $body
Check 'tail present' { $tail.Present } 'True'
Check 'tail parsed' { $tail.Parsed } 'True'
Check 'tail format json' { $tail.Format } 'json'
Check 'tail applied' { $tail.Data.applied } '2'
Check 'tail needs_answer count' { @($tail.Data.needs_answer).Count } '1'
Check 'tail next' { $tail.Data.next[0] } 'q-118'
Check 'CRLF line endings parse too' { (ConvertFrom-HandoverTail ($body -replace "`n", "`r`n")).Parsed } 'True'
$noTail = ConvertFrom-HandoverTail "HANDOVER`nNo tail here"
Check 'no tail: not present' { $noTail.Present } 'False'
Check 'no tail: format none' { $noTail.Format } 'none'
Check 'empty body: not present, no throw' { (ConvertFrom-HandoverTail '').Present } 'False'
$bad = ConvertFrom-HandoverTail "HANDOVER`n--- LANE-HANDOVER-TAIL v1 ---`n{bad json`n--- END LANE-HANDOVER-TAIL ---"
Check 'bad tail: present, not parsed, no throw' { "$($bad.Present)/$($bad.Parsed)/$($bad.Format)" } 'True/False/unparsed-tail'
Check 'bad tail: error text kept' { [bool]$bad.Error } 'True'
$open = ConvertFrom-HandoverTail "HANDOVER`n--- LANE-HANDOVER-TAIL v1 ---`n{`"applied`":3}"
Check 'lenient: a tail with no end marker still parses' { "$($open.Parsed)/$($open.Data.applied)" } 'True/3'
Check 'excerpt drops the tail block and keeps the fields' { $e = Get-HandoverNoteExcerpt $body; "$($e -notmatch 'LANE-HANDOVER-TAIL')/$($e -match 'dead-ends')" } 'True/True'
Check 'excerpt is truncated with a marker' { (Get-HandoverNoteExcerpt ('x' * 3000) 100) -match 'truncated for context' } 'True'

# ---- note detection
Check 'detects a handover note' { Test-IsHandoverNote ([pscustomobject]@{ system = $false; body = "HANDOVER discover`nstuff" }) } 'True'
Check 'detects the bold form' { Test-IsHandoverNote ([pscustomobject]@{ system = $false; body = "**HANDOVER discover`nstuff" }) } 'True'
Check 'a launcher notice is not a handover' { Test-IsHandoverNote ([pscustomobject]@{ system = $false; body = 'LAUNCHER FAILURE - lane discover' }) } 'False'
Check 'a system note is not a handover' { Test-IsHandoverNote ([pscustomobject]@{ system = $true; body = '**HANDOVER system' }) } 'False'

# ---- composed context from an injected source (newest first; a notice in front is skipped)
$fetch = { param([string]$Lane) @(
  [pscustomobject]@{ id = 'n3'; system = $false; created_at = '2026-01-01T11:00:00Z'; body = 'LAUNCHER FAILURE - lane x' },
  [pscustomobject]@{ id = 'n2'; system = $false; created_at = '2026-01-01T10:00:00Z'; body = $body },
  [pscustomobject]@{ id = 'n1'; system = $false; created_at = '2025-12-31T10:00:00Z'; body = "HANDOVER old`nold" }) }
$ctx = Get-HandoverComposedContext -Lane 'apply-run' -FetchNotes $fetch -QueueNote "--- WORK QUEUE ---`nq-118 queued"
Check 'context uses the latest handover note, not the notice' { $ctx.Sources[0].note_id } 'n2'
Check 'context says the tail parsed' { $ctx.Sources[0].tail_parsed } 'True'
Check 'context lists blocked from the tail' { $ctx.Text -match 'blocked: 1' } 'True'
Check '#12: the applied count is labelled as the model''s own report, never as a fact' { "$($ctx.Text -match 'applied \(model-reported, not checked against the ledger\): 2')/$($ctx.Text -match 'the ledger is the record')" } 'True/True'
Check 'context lists needs_answer from the tail' { $ctx.Text -match 'q-121:salary' } 'True'
Check 'context carries the human note text as an excerpt' { $ctx.Text -match 'skipped OtherCo' } 'True'
Check 'context includes the queue snapshot' { $ctx.Text -match 'WORK QUEUE' } 'True'
Check 'context says the pasted prompt is an optional override' { $ctx.Text -match 'optional override' } 'True'
$ctxBad = Get-HandoverComposedContext -Lane 'x' -FetchNotes { param($L) @([pscustomobject]@{ id = 'a'; system = $false; created_at = ''; body = "HANDOVER`n--- LANE-HANDOVER-TAIL v1 ---`n{nope`nfull text stays" }) }
Check 'unparsed tail falls back to the full text' { "$($ctxBad.Text -match 'present but unparsed')/$($ctxBad.Text -match 'full text stays')" } 'True/True'

# ---- missing and failing sources do not throw
Check 'no notes: context says not found' { $c = Get-HandoverComposedContext -Lane 'verify' -FetchNotes { param($L) @() }; "$($c.Sources[0].found)/$($c.Text -match 'not found')" } 'False/True'
Check 'a failing source is a warning, not a throw' { $c = Get-HandoverComposedContext -Lane 'verify' -FetchNotes { param($L) throw 'store down' }; "$($c.Sources[0].found)/$(@($c.Errors).Count)/$($c.Text -match 'store down')" } 'False/1/True'

# ---- the default source reads $JOBPILOT_HOME/logs/handovers/<lane>/*.md
$homeDir = Join-Path $tmp 'home'
$laneDir = Join-Path (Join-Path (Join-Path $homeDir 'logs') 'handovers') 'discover'
$null = New-Item -ItemType Directory -Path $laneDir
[IO.File]::WriteAllText((Join-Path $laneDir 'a-old.md'), "HANDOVER discover r1`nold note")
[IO.File]::WriteAllText((Join-Path $laneDir 'b-new.md'), "HANDOVER discover r2`nnew note`n--- LANE-HANDOVER-TAIL v1 ---`n{`"next`":[`"j-9`"]}`n--- END LANE-HANDOVER-TAIL ---")
(Get-Item -LiteralPath (Join-Path $laneDir 'a-old.md')).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-2)
[IO.File]::WriteAllText((Join-Path $laneDir 'notes.txt'), 'HANDOVER ignored')
$env:JOBPILOT_HOME = $homeDir
try {
  Check 'default source: newest file wins, non-md ignored' { (Get-HandoverComposedContext -Lane 'discover').Sources[0].note_id } 'b-new.md'
  Check 'default source: the tail of the file is parsed' { (Get-HandoverComposedContext -Lane 'discover').Text -match 'next: \["j-9"\]' } 'True'
  Check 'default source: a lane with no folder is simply not found' { (Get-HandoverComposedContext -Lane 'followup').Sources[0].found } 'False'
} finally { Remove-Item Env:JOBPILOT_HOME }

# ---- save audit artifact
$saved = Save-HandoverContext -RunDir (Join-Path $tmp 'runs') -Stamp '20260101-120000' -Context $ctx
Check 'saved json and md exist' { "$(Test-Path -LiteralPath $saved.JsonPath)/$(Test-Path -LiteralPath $saved.MdPath)" } 'True/True'
Check 'saved json keeps the lane and the source' { $j = Get-Content -Raw -LiteralPath $saved.JsonPath | ConvertFrom-Json; "$($j.Lane)/$(@($j.Sources).Count)" } 'apply-run/1'
Check 'saved md has the context' { (Get-Content -Raw -LiteralPath $saved.MdPath) -match 'HANDOVER CONTEXT' } 'True'
Check 'context note wraps the text, and a null context says so' { "$((Get-HandoverContextNote $ctx) -match 'END HANDOVER CONTEXT')/$((Get-HandoverContextNote $null) -match 'no handover context composed')" } 'True/True'

Remove-TestScratch $tmp
Complete-Test
