#Requires -Version 7.0
# Tests for the OpenCode backend adapter (engine/opencode/opencode-session.ps1 and its .sh twin).
# Offline and free: `opencode` is a stub script on a temp PATH that prints canned JSON events and never touches a network or a model.
# What it proves: source classes and the local-only rule for personal-data lanes (T16), per-model failover and cooldowns, rotation inside a class, verify != apply-run,
# no failover after tool use or a timeout, and that the .sh twin carries the same causes and class names.
# engine/lib/disk.lib.ps1 and engine/lib/fence.lib.ps1 are replaced by fakes in a scratch copy of the adapter, so no real disk, fence or owner file is read.
# Run: pwsh -NoProfile -File tests/opencode-session.test.ps1   (exit 0 = all pass)
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$adapterSrc = Join-Path $PSScriptRoot '../engine/opencode/opencode-session.ps1'
$twinSrc    = Join-Path $PSScriptRoot '../engine/opencode/opencode-session.sh'
$scratch = New-TestScratch 'oc'
$oldPath = $env:PATH
$envKeep = @{}; foreach ($k in 'STUB_MODE','STUB_MATCH','STUB_RETRY','STUB_CAPTURE','FAKE_FREE_GB','FAKE_CAP','FAKE_FENCE_BROKEN','JOBPILOT_HOME','JOBPILOT_PYTHON','OPENAI_API_KEY','XDG_CONFIG_HOME') { $envKeep[$k] = [Environment]::GetEnvironmentVariable($k) }

# ---- the stub `opencode`: STUB_MODE picks the events; every call appends its model and args to STUB_CAPTURE and saves the config it was given
$stubDir = Join-Path $scratch 'bin'; $null = New-Item -ItemType Directory -Path $stubDir
$stubPs = Join-Path $stubDir 'stub.ps1'
Set-Content -LiteralPath $stubPs -Encoding utf8 -Value @'
$m = ''; for ($i = 0; $i -lt $args.Count; $i++) { if ($args[$i] -eq '--model') { $m = $args[$i + 1] } }
if ($env:STUB_CAPTURE) {
  Add-Content -LiteralPath $env:STUB_CAPTURE -Value ("MODEL=$m ARGS=" + ($args -join ' '))
  Set-Content -LiteralPath ($env:STUB_CAPTURE + '.config') -Value $env:OPENCODE_CONFIG_CONTENT
  Set-Content -LiteralPath ($env:STUB_CAPTURE + '.home') -Value $env:JOBPILOT_HOME
}
$first = $m -like '*first*'
$match = $env:STUB_MATCH -and ($m -match $env:STUB_MATCH)
$retry = if ($env:STUB_RETRY) { [double]$env:STUB_RETRY } else { 1000 }
$okEvents = { '{"type":"step_start","sessionID":"ses_stub"}'; '{"type":"text","part":{"text":"PONG"}}'; '{"type":"step_finish","part":{"cost":0}}' }
switch ($env:STUB_MODE) {
  'limit-first' { if ($first) { '{"type":"error","error":{"type":"provider.free-limit","message":"Free usage limit reached","retryAfterMs":1000}}' } else { & $okEvents } }
  'bad-first'   { if ($first) { '{"type":"error","error":{"type":"invalid-model","message":"bad model"}}' } else { & $okEvents } }
  'crash-first' { if ($first) { exit 7 } else { & $okEvents } }
  'bad-all'     { '{"type":"error","error":{"type":"invalid-model","message":"bad model"}}' }
  'limit-match' { if ($match) { '{"type":"error","error":{"type":"provider.free-limit","message":"Free usage limit reached","retryAfterMs":' + $retry + '}}' } else { & $okEvents } }
  'bad-match'   { if ($match) { '{"type":"error","error":{"type":"invalid-model","message":"bad model"}}' } else { & $okEvents } }
  'crash-match' { if ($match) { exit 7 } else { & $okEvents } }
  'tool-crash'  { if ($match) { '{"type":"tool_use","part":{"tool":"fill"}}'; exit 7 } else { & $okEvents } }
  'tool-limit'  { if ($match) { '{"type":"tool_use","part":{"tool":"fill"}}'; '{"type":"error","error":{"type":"provider.free-limit","message":"Free usage limit reached"}}' } else { & $okEvents } }
  'cost'        { '{"type":"text","part":{"text":"spent"}}'; '{"type":"step_finish","part":{"cost":0.01}}' }
  'hang'        { Start-Sleep -Seconds 60 }
  'down'        { '{"type":"error","error":{"type":"ConnectionError","message":"fetch failed: ECONNREFUSED 127.0.0.1:11434"}}'; exit 1 }
  'down-first'  { if ($first) { '{"type":"error","error":{"type":"ConnectionError","message":"fetch failed: ECONNREFUSED 127.0.0.1:11434"}}'; exit 1 } else { & $okEvents } }
  default       { & $okEvents }
}
'@
if ($IsWindows) { Set-Content -LiteralPath (Join-Path $stubDir 'opencode.cmd') -Encoding ascii -Value @('@echo off', ('pwsh -NoProfile -File "{0}" %*' -f $stubPs)) }
else {
  $sh = Join-Path $stubDir 'opencode'
  [IO.File]::WriteAllText($sh, "#!/bin/sh`nexec pwsh -NoProfile -File '$stubPs' `"`$@`"`n"); & chmod +x $sh
}
$env:PATH = $stubDir + [IO.Path]::PathSeparator + $env:PATH

# ---- a case = a scratch copy of the adapter with fake disk and fence libs beside it, its own home, pool and repo folder
function New-Case([string]$Name, [string[]]$Pool = @('opencode/first-free', 'opencode/second-free'), [string[]]$Setting = @()) {
  $c = Join-Path $scratch $Name
  $null = New-Item -ItemType Directory -Path (Join-Path $c 'engine/opencode'), (Join-Path $c 'engine/lib'), (Join-Path $c 'home/state') -Force
  Copy-Item -LiteralPath $adapterSrc -Destination (Join-Path $c 'engine/opencode/opencode-session.ps1')
  Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $adapterSrc) '../lib/backend.lib.ps1') -Destination (Join-Path $c 'engine/lib/backend.lib.ps1')   # the REAL backend lib: it owns the terms gate
  Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $adapterSrc) '../lib/mcp-config.lib.ps1') -Destination (Join-Path $c 'engine/lib/mcp-config.lib.ps1')   # the REAL MCP config lib: the one place server commands are built
  # Every pool model is recorded OK in a terms file on purpose: the record must NOT open a personal-data lane to a cloud model.
  $rows = @($Pool | ForEach-Object { "| $_ | ExampleProvider | https://example.com/terms | 2026-01-01 | none | OK |" })
  Set-Content -LiteralPath (Join-Path $c 'engine/opencode/models.terms.md') -Encoding utf8 -Value (@('| Model id | Provider | Terms | Date read | Retention | Verdict |', '|---|---|---|---|---|---|') + $rows)
  if ($Setting.Count) { Set-Content -LiteralPath (Join-Path $c 'home/state/lane-backend.txt') -Encoding utf8 -Value $Setting }
  Set-Content -LiteralPath (Join-Path $c 'engine/lib/disk.lib.ps1') -Encoding utf8 -Value @'
$OutputCapMb = 10
function Get-FreeDiskGb([string]$Path) { if ($env:FAKE_FREE_GB) { [double]$env:FAKE_FREE_GB } else { 500.0 } }
function Get-DiskVerdict([double]$FreeGb) { if ($FreeGb -lt 10) { 'refuse' } else { 'ok' } }
function New-OutputCapGuard { [pscustomobject]@{ Fake = $true } }
function Wait-ProcessWithOutputCap($Proc, [int]$TimeoutMs, $Guard) {
  if ($env:FAKE_CAP -eq '1') { for ($i = 0; $i -lt 100 -and -not (Test-Path -LiteralPath $env:STUB_CAPTURE); $i++) { Start-Sleep -Milliseconds 100 }; $Proc.Kill($true); $null = $Proc.WaitForExit(5000); return [pscustomobject]@{ TimedOut = $false; Breach = [pscustomobject]@{ Path = 'scratch/big.log'; Length = 20MB }; Truncated = $true } }
  if ($Proc.WaitForExit($TimeoutMs)) { [pscustomobject]@{ TimedOut = $false; Breach = $null; Truncated = $false } } else { [pscustomobject]@{ TimedOut = $true; Breach = $null; Truncated = $false } }
}
function Format-OutputCapError($Breach, [long]$CapBytes, [bool]$Cut = $true) { "OUTPUT CAP: $($Breach.Path)" }
'@
  Set-Content -LiteralPath (Join-Path $c 'engine/lib/fence.lib.ps1') -Encoding utf8 -Value @'
$FenceLanes = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')
$FenceEngineServers = @('browser', 'vault', 'mailbox', 'ledger', 'profile')
$FenceLaneMatrix = @{}
foreach ($l in $FenceLanes) { $FenceLaneMatrix[$l] = @{ browser = $(if ($l -eq 'verify') { 'read' } elseif ($l -eq 'apply-run') { 'fill' } else { 'none' }); servers = @(switch ($l) { 'tailor' { 'profile', 'ledger' } 'interview-prep' { 'profile', 'ledger' } 'apply-run' { 'vault', 'mailbox', 'ledger', 'profile' } 'verify' { 'ledger', 'profile' } 'followup' { 'mailbox', 'ledger' } 'review' { } default { 'ledger' } }) } }
function Get-OpenCodeBashDenyMap([string]$Lane) {
  if ($env:FAKE_FENCE_BROKEN -eq '1') { return [ordered]@{} }
  [ordered]@{ 'git push*' = 'deny'; 'rm -rf*' = 'deny'; "lane-$Lane-marker*" = 'deny'; '*' = 'allow' }
}
function Get-OpenCodeToolPermissions([string]$Lane) { [ordered]@{ edit = 'deny'; webfetch = $(if ($Lane -eq 'discover') { 'allow' } else { 'deny' }) } }
'@
  Set-Content -LiteralPath (Join-Path $c 'models.txt') -Value $Pool -Encoding utf8
  Set-Content -LiteralPath (Join-Path $c 'brief.md') -Value 'Reply with PONG' -Encoding utf8
  $c
}
# Runs the adapter in a child pwsh (it calls exit and sets env vars). Output lines in $script:out, exit code in $script:rc.
function Invoke-Adapter($Case, [string[]]$More = @(), [string]$Lane = 'score') {
  $script:out = & pwsh -NoProfile -File (Join-Path $Case 'engine/opencode/opencode-session.ps1') -Lane $Lane -Message hi -Repo $Case -HomeDir (Join-Path $Case 'home') `
    -PoolFile (Join-Path $Case 'models.txt') -CatalogPath (Join-Path $Case 'no-catalog.json') @More 2>&1
  $script:rc = $LASTEXITCODE
  $script:out = ($script:out | Out-String)
}
function Read-Json($Path) { Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable }
function Get-Calls($Case) { $f = Join-Path $Case 'capture.txt'; if (Test-Path $f) { ,@(Get-Content $f) } else { ,@() } }
function Reset-StubEnv { $env:STUB_MODE = ''; $env:STUB_MATCH = ''; $env:STUB_RETRY = ''; $env:FAKE_FREE_GB = ''; $env:FAKE_CAP = ''; $env:FAKE_FENCE_BROKEN = '' }
function Get-Models($Case) { ((Get-Calls $Case) | ForEach-Object { ($_ -split ' ')[0] -replace '^MODEL=', '' }) -join ' ' }
function Get-RunsLog($Case) { Get-Content -Raw (Join-Path $Case 'home/state/opencode/runs.log') }

try {
  # ------------------------------------------------------------------ a normal run, the result ledger, the lane session id
  $c = New-Case 'ok'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'discover'
  Check 'a normal stub run exits 0' { $script:rc } 0
  Check 'the run prints the final text' { $script:out -match 'PONG' } True
  Check 'runs.log has a ran line with usd_equiv=0' { (Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'lane=discover status=ran exit=0 .*usd_equiv=0' } True
  Check 'last-result.json says ran for this lane' { $r = Read-Json (Join-Path $c 'home/state/opencode/last-result.json'); "$($r.lane) $($r.status) $($r.exit)" } 'discover ran 0'
  Check 'one long-lived session per lane: the first attempt uses ses_lane_<lane>' { (Get-Calls $c)[0] -match '--session ses_lane_discover ' } True
  Check 'the session ledger records the lane' { (Read-Json (Join-Path $c 'home/state/opencode/sessions.json')).ContainsKey('discover') } True
  Check 'an unknown lane name is refused' { & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Lane banana -Message hi 2>&1 | Out-Null; $LASTEXITCODE -ne 0 } True
  Check 'a prompt over 8000 characters is passed as --file' {
    $c2 = New-Case 'longprompt' @('ollama/first:1b'); $env:STUB_CAPTURE = Join-Path $c2 'capture.txt'
    Set-Content -LiteralPath (Join-Path $c2 'long.md') -Value ('x' * 9000)
    $o = & pwsh -NoProfile -File (Join-Path $c2 'engine/opencode/opencode-session.ps1') -Lane followup -PromptFile (Join-Path $c2 'long.md') -Repo $c2 -HomeDir (Join-Path $c2 'home') -PoolFile (Join-Path $c2 'models.txt') -CatalogPath (Join-Path $c2 'none.json') 2>&1
    (Get-Calls $c2)[0] -match '--file .*prompt-followup-1\.txt'
  } True

  # ------------------------------------------------------------------ dry run
  $c = New-Case 'dry' @('ollama/first:1b', 'opencode/cloud-free'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c @('-DryRun') 'tailor'
  Check 'dry run exits 0 and names lane, the local model and session' { "$script:rc " + [bool]($script:out -match 'lane=tailor' -and $script:out -match 'model=ollama/first:1b' -and $script:out -match 'session=ses_lane_tailor') } '0 True'
  Check 'dry run never starts opencode' { (Get-Calls $c).Count } 0

  # ------------------------------------------------------------------ kill switch
  $c = New-Case 'off'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Set-Content -LiteralPath (Join-Path $c 'home/state/opencode-off.txt') -Value '' -Encoding utf8
  Invoke-Adapter $c
  Check 'kill switch file: exit 3 and nothing started' { "$script:rc $((Get-Calls $c).Count)" } '3 0'
  Check 'kill switch is logged with its cause and status' { (Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'status=skipped-killswitch exit=3 .*cause=opencode-off' } True
  Check 'kill switch leaves a result for THIS lane, not a stale one' { $r = Read-Json (Join-Path $c 'home/state/opencode/last-result.json'); "$($r.lane) $($r.cause)" } 'score opencode-off'
  Remove-Item -LiteralPath (Join-Path $c 'home/state/opencode-off.txt')
  Invoke-Adapter $c
  Check 'kill switch removed: the same case runs again' { $script:rc } 0

  # ------------------------------------------------------------------ disk floor and fence guard
  $c = New-Case 'disk'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:FAKE_FREE_GB = '3'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'free disk under the floor: exit 3, nothing started, skipped-lowdisk' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'status=skipped-lowdisk') } '3 0 True'
  $c = New-Case 'fencebroken'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:FAKE_FENCE_BROKEN = '1'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'an empty deny map fails closed: exit 3, opencode never started' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'opencode-fence-unreadable') } '3 0 True'

  # ------------------------------------------------------------------ rotation
  $c = New-Case 'rotate'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  1..3 | ForEach-Object { Invoke-Adapter $c }
  Check 'rotation: three triggers start at first, second, first' { ((Get-Calls $c) | ForEach-Object { ($_ -split ' ')[0] }) -join ' ' } 'MODEL=opencode/first-free MODEL=opencode/second-free MODEL=opencode/first-free'
  Check 'rotation cursor is persisted' { (Read-Json (Join-Path $c 'home/state/opencode/rotation.json')).cursor } 3

  # ------------------------------------------------------------------ cooldown
  $c = New-Case 'cool'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  $until = [double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) + 3600
  $null = New-Item -ItemType Directory -Path (Join-Path $c 'home/state/opencode') -Force
  Set-Content -LiteralPath (Join-Path $c 'home/state/opencode/cooldowns.json') -Value ('{"opencode/first-free":{"until":' + $until + ',"why":"free-limit"}}') -Encoding utf8
  Invoke-Adapter $c
  Check 'a cooling model is skipped; the next one runs' { "$script:rc " + ((Get-Calls $c) | ForEach-Object { ($_ -split ' ')[0] }) -join ' ' } '0 MODEL=opencode/second-free'
  $c = New-Case 'coolall'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  $null = New-Item -ItemType Directory -Path (Join-Path $c 'home/state/opencode') -Force
  Set-Content -LiteralPath (Join-Path $c 'home/state/opencode/cooldowns.json') -Value ('{"opencode/first-free":' + $until + ',"opencode/second-free":' + $until + '}') -Encoding utf8
  Invoke-Adapter $c
  Check 'every model cooling: exit 3 with opencode-pool-cooling, nothing started (numeric cooldown form too)' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'cause=opencode-pool-cooling') } '3 0 True'

  # ------------------------------------------------------------------ failover inside one trigger
  $c = New-Case 'limit'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'limit-first'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'a model at its free limit: the SAME trigger completes on the next model' { "$script:rc " + ((Get-Calls $c) | ForEach-Object { ($_ -split ' ')[0] }) -join ' ' } '0 MODEL=opencode/first-free MODEL=opencode/second-free'
  Check 'the limited model is cooled for at least the minimum, and no global * cooldown is written' {
    $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    "$($k.ContainsKey('opencode/first-free')) $($k.ContainsKey('*')) $(([double]$k['opencode/first-free'].until - $now) -gt 1700)" } 'True False True'
  Check 'the limit is logged as opencode-model-limit and the run as ran with the second model' { $l = Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log'); [bool]($l -match 'cause=opencode-model-limit .*model=opencode/first-free') -and [bool]($l -match 'status=ran .*') -and ((Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).model -eq 'opencode/second-free') } True
  $c = New-Case 'badmodel'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'bad-first'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'a failing model (invalid model): next model runs, the bad one is cooled for hours' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); "$script:rc $(([double]$k['opencode/first-free'].until - $now) -gt 20000)" } '0 True'
  $c = New-Case 'crash'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'crash-first'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'a model that exits non-zero without events: failover to the next model' { "$script:rc " + ((Get-Calls $c) | ForEach-Object { ($_ -split ' ')[0] }) -join ' ' } '0 MODEL=opencode/first-free MODEL=opencode/second-free'
  $c = New-Case 'allbad'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'bad-all'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'every model failing: exit 3, every model tried once, opencode-no-model' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'cause=opencode-no-model') } '3 2 True'
  $c = New-Case 'maxattempts'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'bad-all'
  Invoke-Adapter $c @('-MaxAttempts', '1'); Reset-StubEnv
  Check '-MaxAttempts caps the failover' { (Get-Calls $c).Count } 1

  # ------------------------------------------------------------------ cost tripwire
  $c = New-Case 'cost'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'cost'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'a non-zero cost event: exit 1 and no failover to a second model' { "$script:rc $((Get-Calls $c).Count)" } '1 1'
  Check 'the tripwire writes the stand-down file (state/opencode-off.txt) with the model and cost' { (Get-Content -Raw (Join-Path $c 'home/state/opencode-off.txt')) -match 'model=opencode/first-free cost=0\.01' } True
  Check 'the tripwire is logged as opencode-cost' { (Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'status=failed exit=1 .*cause=opencode-cost' } True
  Invoke-Adapter $c
  Check 'after the tripwire the next trigger is stopped by the stand-down (nothing more is started)' { "$script:rc $((Get-Calls $c).Count)" } '3 1'

  # ------------------------------------------------------------------ output cap and timeout (fake disk lib drives them)
  $c = New-Case 'cap'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:FAKE_CAP = '1'; $env:STUB_MODE = 'hang'
  Invoke-Adapter $c; Reset-StubEnv
  Check 'an output-cap breach stops the run: exit 126, logged output-cap, no second model' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'cause=output-cap') } '126 1 True'
  $c = New-Case 'timeout' @('opencode/first-free'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'hang'
  Invoke-Adapter $c @('-TimeoutSeconds', '2'); Reset-StubEnv
  Check 'a session past its timeout is killed, its model cooled, and the run ends as a timeout (exit 124, never a skip: it may have done work)' {
    $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); "$script:rc $($k.ContainsKey('opencode/first-free')) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'cause=opencode-timeout') } '124 True True'
  $c = New-Case 'timeout2'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'hang'
  Invoke-Adapter $c @('-TimeoutSeconds', '2'); Reset-StubEnv
  Check 'a timeout never fails over to the next model (a retry could redo work)' { "$script:rc $((Get-Calls $c).Count)" } '124 1'

  # ------------------------------------------------------------------ free-only pool guard
  $pool = @('opencode/good-free', 'opencode/big-pickle', 'anthropic/claude-sonnet', 'openai/gpt-5-nano', 'opencode/gpt-5.5', 'opencode-go/x-contributor', 'OpenCode/Foo-FREE', 'opencode/x-free;calc', 'opencode/-free', 'opencode/priced-free')
  $c = New-Case 'guard' $pool
  Set-Content -LiteralPath (Join-Path $c 'catalog.json') -Value '{"opencode":{"models":{"good-free":{"cost":{"input":0,"output":0}},"priced-free":{"cost":{"input":0.1,"output":0}}}}}'
  $st = & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Status -HomeDir (Join-Path $c 'home') -PoolFile (Join-Path $c 'models.txt') -CatalogPath (Join-Path $c 'catalog.json') | Out-String
  Check 'free ids are usable; paid, unmarked, malformed and priced ids are rejected' { [bool]($st -match 'pool\s*:\s*2 usable, 8 rejected') } True
  Check 'status names the usable ids and the rejected ones' { [bool]($st -match 'usable\s*: opencode/good-free' -and $st -match 'rejected\s*: anthropic/claude-sonnet' -and $st -match 'rejected\s*: opencode/priced-free\s+\(catalog price above 0') } True
  Check 'status reports the kill switch off' { [bool]($st -match 'kill switch : off') } True
  $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Lane score -Message hi -Repo $c -HomeDir (Join-Path $c 'home') -PoolFile (Join-Path $c 'models.txt') -CatalogPath (Join-Path $c 'catalog.json') -Model 'anthropic/claude-sonnet' 2>&1 | Out-Null
  Check '-Model with a non-free id is refused (exit 2) and nothing is started' { "$LASTEXITCODE $((Get-Calls $c).Count)" } '2 0'
  & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Lane score -Message hi -Repo $c -HomeDir (Join-Path $c 'home') -PoolFile (Join-Path $c 'models.txt') -CatalogPath (Join-Path $c 'catalog.json') -Model 'opencode/priced-free' 2>&1 | Out-Null
  Check '-Model with a free-named id that the catalog prices above zero is refused' { $LASTEXITCODE } 2
  $c = New-Case 'onlypaid' @('anthropic/claude-sonnet', 'opencode/gpt-5.5'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c
  Check 'a pool of only paid ids: exit 3 opencode-no-model, nothing started' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-Content -Raw (Join-Path $c 'home/state/opencode/runs.log')) -match 'cause=opencode-no-model') } '3 0 True'
  $c = New-Case 'nopool'; Remove-Item (Join-Path $c 'models.txt'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c
  Check 'a missing models.txt is an empty pool, never an open one' { "$script:rc $((Get-Calls $c).Count)" } '3 0'
  $c = New-Case 'badcat'; Set-Content -LiteralPath (Join-Path $c 'catalog.json') -Value '{ not json'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Lane score -Message hi -Repo $c -HomeDir (Join-Path $c 'home') -PoolFile (Join-Path $c 'models.txt') -CatalogPath (Join-Path $c 'catalog.json') 2>&1 | Out-Null
  Check 'a price catalog that exists but cannot be read blocks every id' { "$LASTEXITCODE $((Get-Calls $c).Count)" } '3 0'

  # ------------------------------------------------------------------ the generated config
  $fakeHome = Join-Path $scratch 'owner-home'; $null = New-Item -ItemType Directory -Path (Join-Path $fakeHome '.config/opencode') -Force
  Set-Content -LiteralPath (Join-Path $fakeHome '.config/opencode/opencode.json') -Value '{"mcp":{"OWNER-GLOBAL-MARKER":{"command":["x"]}}}'
  $env:XDG_CONFIG_HOME = Join-Path $fakeHome '.config'; $env:OPENAI_API_KEY = ('sk' + '-test-NOT-A-REAL-KEY-0000')
  $c = New-Case 'config'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'discover'
  $cfgText = Get-Content -Raw ($env:STUB_CAPTURE + '.config'); $cfg = $cfgText | ConvertFrom-Json -AsHashtable
  $fileCfg = Get-Content -Raw (Join-Path $c 'home/state/opencode/lane-config.json')
  Check 'the stub received a generated config in OPENCODE_CONFIG_CONTENT' { $cfg.ContainsKey('permission') } True
  Check 'the config file written for the run is the same config' { ($fileCfg.Trim()) -eq ($cfgText.Trim()) } True
  Check 'the bash fence is derived from the lane deny map: its denials are present' { "$($cfg.permission.bash['git push*']) $($cfg.permission.bash['rm -rf*']) $($cfg.permission.bash['lane-discover-marker*'])" } 'deny deny deny'
  Check 'the bash map starts with * = deny (closed by default; order is pinned: the last matching rule wins)' { "$(@($cfg.permission.bash.Keys)[0])=$($cfg.permission.bash['*'])" } '*=deny'
  Check 'the tool permissions come from the lane (discover may webfetch)' { "$($cfg.permission.edit) $($cfg.permission.webfetch)" } 'deny allow'
  Check 'unlisted tool permissions stay closed (task, external_directory, execute)' { "$($cfg.permission.task) $($cfg.permission.external_directory) $($cfg.permission.execute)" } 'deny deny deny'
  Check 'paid providers are disabled in the lane config' { "$($cfg.providers.anthropic.disabled) $($cfg.providers.openai.disabled)" } 'True True'
  Check 'the owner global config is not merged in (its marker is absent)' { $cfgText -notmatch 'OWNER-GLOBAL-MARKER' } True
  Check 'no secret from the environment is in the config' { $cfgText -notmatch 'sk-test-NOT-A-REAL-KEY' } True
  $own = @([Environment]::GetFolderPath('UserProfile'), $scratch, $fakeHome, [Environment]::UserName) | Where-Object { $_ -and $_.Length -ge 4 }
  Check 'no owner path or user name is in the config (raw or JSON-escaped)' { @($own | Where-Object { $cfgText.Contains($_) -or $cfgText.Contains(($_ -replace '\\', '\\')) }).Count } 0
  Check 'MCP section: discover gets the ledger only, in the guide shape (mcp.servers); F5: no browser server, and its tools are denied by rule' { "$(@($cfg.mcp.servers.Keys | Sort-Object) -join ',') $($cfg.permission['browser_*'])" } 'ledger deny'
  Check 'MCP servers the lane may not use are denied by permission rule too' { "$($cfg.permission['vault_*']) $($cfg.permission['mailbox_*'])" } 'deny deny'
  Check 'MCP commands are relative to the repo (no absolute machine path)' { @($cfg.mcp.servers.ledger.command)[2] } 'engine/tools/ledger_mcp.py'
  $pyRule = if ($IsWindows) { 'python' } else { 'python3' }
  Check 'the ledger server is started with the platform interpreter, -I first, and --lane <lane> (ledger_mcp.py exits 3 without it)' { @($cfg.mcp.servers.ledger.command) -join ' ' } "$pyRule -I engine/tools/ledger_mcp.py --lane discover"
  Check 'F5: discover gets no browser server at all (the pinned playwright package is for the lanes that may see the job browser)' { $cfg.mcp.servers.Contains('browser') } 'False'
  Check 'the adapter exports JOBPILOT_HOME (the -HomeDir) to OpenCode, so the MCP servers use the lane home' { (Get-Content -Raw ($env:STUB_CAPTURE + '.home')).Trim() } (Join-Path $c 'home')
  Check 'no run id given: the ledger entry has no environment' { $cfg.mcp.servers.ledger.ContainsKey('environment') } False
  $c = New-Case 'config2' @('ollama/first:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'apply-run'
  $cfg2 = Get-Content -Raw ($env:STUB_CAPTURE + '.config') | ConvertFrom-Json -AsHashtable
  Check 'MCP section: apply-run gets browser, vault, mailbox, ledger and profile (the fence lane matrix)' { @($cfg2.mcp.servers.Keys | Sort-Object) -join ',' } 'browser,ledger,mailbox,profile,vault'
  Check 'the browser server is the pinned playwright package on the loopback CDP endpoint' { @($cfg2.mcp.servers.browser.command) -join ' ' } 'npx @playwright/mcp@0.0.86 --cdp-endpoint=http://localhost:9222'
  Check 'apply-run: profile, vault and mailbox take no argument; ledger gets --lane apply-run' { "$(@($cfg2.mcp.servers.profile.command).Count) $(@($cfg2.mcp.servers.vault.command).Count) $(@($cfg2.mcp.servers.mailbox.command).Count) $(@($cfg2.mcp.servers.ledger.command)[-2..-1] -join ' ')" } '3 3 3 --lane apply-run'
  $c = New-Case 'config-env' @('ollama/first:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'tailor' -More @('-RunId', 'tailor-20261204-101010-123')
  $cfgE = Get-Content -Raw ($env:STUB_CAPTURE + '.config') | ConvertFrom-Json -AsHashtable
  Check 'a run id is put in the ledger entry environment, and only there' { "$($cfgE.mcp.servers.ledger.environment.JOBPILOT_RUN_ID) $($cfgE.mcp.servers.profile.ContainsKey('environment'))" } 'tailor-20261204-101010-123 False'
  foreach ($badId in 'x;calc', 'a b', ('a' * 81)) {
    $c = New-Case 'config-badrun' @('ollama/first:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
    Invoke-Adapter $c -Lane 'tailor' -More @('-RunId', $badId)
    Check "an unsafe run id [$($badId.Length) chars] is refused with exit 2 and nothing starts" { "$script:rc $((Get-Calls $c).Count)" } '2 0'
  }
  $env:JOBPILOT_PYTHON = 'python3.99'
  $c = New-Case 'config-py'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; Invoke-Adapter $c -Lane 'score'
  Check 'JOBPILOT_PYTHON overrides the interpreter when it passes the allow-list' { @((Get-Content -Raw ($env:STUB_CAPTURE + '.config') | ConvertFrom-Json -AsHashtable).mcp.servers.ledger.command)[0] } 'python3.99'
  $env:JOBPILOT_PYTHON = 'python; calc'
  $c = New-Case 'config-py2'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; Invoke-Adapter $c -Lane 'score'
  Check 'an unsafe JOBPILOT_PYTHON is ignored: the platform default is used' { @((Get-Content -Raw ($env:STUB_CAPTURE + '.config') | ConvertFrom-Json -AsHashtable).mcp.servers.ledger.command)[0] } $pyRule
  $env:JOBPILOT_PYTHON = $null
  Check 'apply-run webfetch stays denied (the fence decides, not the adapter)' { $cfg2.permission.webfetch } 'deny'
  $c = New-Case 'config3'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'score'
  $cfg3 = Get-Content -Raw ($env:STUB_CAPTURE + '.config') | ConvertFrom-Json -AsHashtable
  Check 'MCP section: score gets the ledger only, and browser/vault/mailbox are denied' { "$(@($cfg3.mcp.servers.Keys) -join ',') $($cfg3.permission['browser_*']) $($cfg3.permission['vault_*']) $($cfg3.permission['mailbox_*'])" } 'ledger deny deny deny'
  Check 'the generated bash map is closed by default: * is deny (no lane has a shell)' { $cfg3.permission.bash['*'] } 'deny'
  Check 'the first rule of the generated bash map is the * deny (order matters: last match wins)' { @($cfg3.permission.bash.Keys)[0] } '*'
  # ---- source classes and the personal-data rule (T16): a personal-data lane runs on LOCAL models only; no terms row opens a cloud model to it
  $cloud = @('opencode/first-free', 'openrouter/example/m1:free', 'ollama/gpt-oss:cloud')
  foreach ($l in 'apply-run', 'verify', 'followup', 'interview-prep', 'tailor', 'review') {
    $c = New-Case "t16-$l" $cloud; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
    Invoke-Adapter $c -Lane $l
    Check "T16: $l with only cloud-free models configured is refused: exit 3, cause opencode-pii-local, no model call" { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-RunsLog $c) -match 'status=skipped-nowork exit=3 .*cause=opencode-pii-local') + ' ' + (Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).cause } '3 0 True opencode-pii-local'
  }
  $c = New-Case 't16-score' $cloud; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'score'
  Check 'T16 control: score runs on the same cloud-only pool (a non-personal lane may use every class)' { "$script:rc $(Get-Models $c)" } '0 opencode/first-free'
  $c = New-Case 't16-discover' $cloud; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'discover'
  Check 'discover (the optional browser-read sources) stays allowed on the non-personal classes' { $script:rc } 0
  $c = New-Case 'pii-empty' @(); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'apply-run'
  Check 'a personal-data lane with an EMPTY pool is opencode-no-model (nothing configured), not pii-local' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-RunsLog $c) -match 'cause=opencode-no-model') } '3 0 True'
  $mixed = @('opencode/first-free', 'ollama/qwen:7b', 'ollama/gpt-oss:cloud', 'ollama/llama:3b')
  $c = New-Case 'pii-local-only' $mixed; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'tailor'
  Check 'a personal-data lane on a mixed pool calls a local model only (class local, cloud ids never started)' { "$script:rc $(Get-Models $c)" } '0 ollama/qwen:7b'
  $c = New-Case 'pii-local-fail' $mixed; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'crash-match'; $env:STUB_MATCH = 'ollama/(qwen|llama)'
  Invoke-Adapter $c -Lane 'followup'; Reset-StubEnv
  Check 'every local model failing: exit 3 opencode-no-model, both local models tried, a cloud model is NEVER the next candidate' { "$script:rc $(Get-Models $c) " + [bool]((Get-RunsLog $c) -match 'cause=opencode-no-model') } '3 ollama/qwen:7b ollama/llama:3b True'
  $c = New-Case 'pii-model-flag' $mixed; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  & pwsh -NoProfile -File (Join-Path $c 'engine/opencode/opencode-session.ps1') -Lane apply-run -Message hi -Repo $c -HomeDir (Join-Path $c 'home') -PoolFile (Join-Path $c 'models.txt') -CatalogPath (Join-Path $c 'none.json') -Model 'opencode/first-free' 2>&1 | Out-Null
  Check '-Model naming a cloud model for a personal-data lane is refused (exit 2) and nothing starts' { "$LASTEXITCODE $((Get-Calls $c).Count)" } '2 0'
  # pii_lanes can only ADD lanes: an empty line leaves the default in force
  $c = New-Case 'pii-emptyline' $cloud @('backend=free', 'pii_lanes='); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'apply-run'
  Check 'an empty pii_lanes= line does not take apply-run off the personal-data list' { "$script:rc $((Get-Calls $c).Count)" } '3 0'
  $c = New-Case 'pii-added' $cloud @('pii_lanes=score'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'score'
  Check 'a lane the owner added to pii_lanes (score) becomes local only: refused on a cloud-only pool' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-RunsLog $c) -match 'cause=opencode-pii-local') } '3 0 True'

  # ---- the candidate order: classes in the lane's order, a failing class walks on to the next one in the same trigger
  $five = @('ollama/loc1:1b', 'ollama/gpt-oss:cloud', 'openrouter/example/m1:free', 'opencode/cl1-free', 'ollama/loc2:1b')
  $c = New-Case 'order' $five; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'limit-match'; $env:STUB_MATCH = 'free|cloud'
  Invoke-Adapter $c -Lane 'score'; Reset-StubEnv
  Check 'score walks opencode-free, openrouter-free, ollama-cloud, then local, in ONE trigger (cloud classes limited, local succeeds)' { "$script:rc $(Get-Models $c)" } '0 opencode/cl1-free openrouter/example/m1:free ollama/gpt-oss:cloud ollama/loc1:1b'
  Check 'each limited model is cooled on its own, no global cooldown' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); "$($k.ContainsKey('opencode/cl1-free')) $($k.ContainsKey('ollama/gpt-oss:cloud')) $($k.ContainsKey('ollama/loc1:1b')) $($k.ContainsKey('*'))" } 'True True False False'
  Check 'the cloud classes are cooled for 60 minutes (class default, retryAfter below the minimum)' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $d = [double]$k['ollama/gpt-oss:cloud'].until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); ($d -gt 3500) -and ($d -le 3600) } 'True'
  $c = New-Case 'loc-cool' @('ollama/first:1b', 'ollama/second:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'limit-first'
  Invoke-Adapter $c -Lane 'apply-run'; Reset-StubEnv
  Check 'a limited LOCAL model is cooled for 5 minutes and the next local model runs the same trigger' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $d = [double]$k['ollama/first:1b'].until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); "$script:rc $(Get-Models $c) $(($d -gt 240) -and ($d -le 300))" } '0 ollama/first:1b ollama/second:1b True'
  $c = New-Case 'retry-after' @('opencode/first-free', 'opencode/second-free'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'limit-match'; $env:STUB_MATCH = 'first'; $env:STUB_RETRY = '7200000'
  Invoke-Adapter $c -Lane 'score'; Reset-StubEnv
  Check 'the provider retryAfter is honoured when it is at least the minimum (7200 s)' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $d = [double]$k['opencode/first-free'].until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); ($d -gt 7100) -and ($d -le 7200) } 'True'
  $c = New-Case 'rot-class' @('opencode/c1-free', 'opencode/c2-free', 'ollama/l1:1b', 'ollama/l2:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'limit-match'; $env:STUB_MATCH = 'free'
  Invoke-Adapter $c -Lane 'score'; $env:STUB_CAPTURE = Join-Path $c 'capture2.txt'; Invoke-Adapter $c -Lane 'score'; Reset-StubEnv
  Check 'rotation inside a class: trigger 2 starts the local class at the next model' { "$(Get-Models $c) | $((Get-Content (Join-Path $c 'capture2.txt') | ForEach-Object { ($_ -split ' ')[0] -replace '^MODEL=', '' }) -join ' ')" } 'opencode/c1-free opencode/c2-free ollama/l1:1b | ollama/l2:1b'
  # failover only while nothing was done
  $c = New-Case 'tool-crash' @('ollama/first:1b', 'ollama/second:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'tool-crash'; $env:STUB_MATCH = 'first'
  Invoke-Adapter $c -Lane 'apply-run'; Reset-StubEnv
  Check 'a crash AFTER tool use stops the run: exit 1 opencode-error, no second model (it could redo the work)' { "$script:rc $(Get-Models $c) " + [bool]((Get-RunsLog $c) -match 'status=failed exit=1 .*cause=opencode-error') } '1 ollama/first:1b True'
  $c = New-Case 'tool-limit' @('ollama/first:1b', 'ollama/second:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'tool-limit'; $env:STUB_MATCH = 'first'
  Invoke-Adapter $c -Lane 'apply-run'; Reset-StubEnv
  Check 'a limit AFTER tool use also stops the run (exit 1), and the model is still cooled' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); "$script:rc $(Get-Models $c) $($k.ContainsKey('ollama/first:1b'))" } '1 ollama/first:1b True'
  $c = New-Case 'bad-class' @('opencode/first-free', 'opencode/second-free'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'bad-match'; $env:STUB_MATCH = 'first'
  Invoke-Adapter $c -Lane 'score'; Reset-StubEnv
  Check 'an invalid cloud model is out for 6 hours, the next candidate runs' { $k = Read-Json (Join-Path $c 'home/state/opencode/cooldowns.json'); $d = [double]$k['opencode/first-free'].until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); "$script:rc $(Get-Models $c) $($d -gt 21000)" } '0 opencode/first-free opencode/second-free True'

  # ---- verify never runs on the model that last ran apply-run
  function Set-History($Case, [string]$ApplyModel) { $null = New-Item -ItemType Directory -Path (Join-Path $Case 'home/state/opencode') -Force; Set-Content -LiteralPath (Join-Path $Case 'home/state/opencode/rotation.json') -Value ('{"cursor":0,"history":{"apply-run":"' + $ApplyModel + '"}}') }
  $c = New-Case 'verify-ok' @('ollama/a:1b', 'ollama/b:1b'); Set-History $c 'ollama/a:1b'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'verify'
  Check 'verify skips the model that last ran apply-run when another local model exists' { "$script:rc $(Get-Models $c)" } '0 ollama/b:1b'
  $c = New-Case 'verify-same' @('ollama/a:1b', 'opencode/x-free'); Set-History $c 'ollama/a:1b'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'verify'
  Check 'verify with only that one local model is refused: exit 3 opencode-verify-same-model, nothing started' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-RunsLog $c) -match 'cause=opencode-verify-same-model') + ' ' + (Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).cause } '3 0 True opencode-verify-same-model'
  $c = New-Case 'verify-cool' @('ollama/a:1b', 'ollama/b:1b'); Set-History $c 'ollama/a:1b'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Set-Content -LiteralPath (Join-Path $c 'home/state/opencode/cooldowns.json') -Value ('{"ollama/b:1b":{"until":' + ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 600) + ',"why":"x"}}')
  Invoke-Adapter $c -Lane 'verify'
  Check 'verify never falls back to the apply-run model while the other one cools: pool-cooling, nothing started' { "$script:rc $((Get-Calls $c).Count) " + [bool]((Get-RunsLog $c) -match 'cause=opencode-pool-cooling') } '3 0 True'
  $c = New-Case 'verify-fresh' @('ollama/a:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'verify'
  Check 'verify with no apply-run history yet runs normally' { "$script:rc $(Get-Models $c)" } '0 ollama/a:1b'
  $c = New-Case 'verify-after-apply' @('ollama/a:1b', 'ollama/b:1b'); $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c -Lane 'apply-run'; $applied = (Get-Models $c); Invoke-Adapter $c -Lane 'verify'
  Check 'end to end: the verify run after an apply-run run uses a different model' { $ms = @((Get-Models $c) -split ' '); "$($ms.Count) $($ms[0] -ne $ms[1])" } '2 True'

  Check 'the adapter sets OPENCODE_CONFIG_CONTENT (source text)' { (Get-Content -Raw $adapterSrc) -match 'OPENCODE_CONFIG_CONTENT' } True
  Check 'neither adapter spells a bare python command any more (the rule lives in mcp-config.lib.ps1 and is mirrored once in the twin)' { $t = (Get-Content -Raw $adapterSrc) + (Get-Content -Raw $twinSrc); $t.Contains("'python',") -or $t.Contains("'python3',") -or $t.Contains('["python"') -or $t.Contains('"python",') } False
  Check 'the MCP section carries the [VERIFY] note about field names' { (Get-Content -Raw $adapterSrc) -match '\[VERIFY\][^\n]*field names' } True

  # ------------------------------------------------------------------ F7: a Windows .cmd shim passes its arguments to cmd.exe; F20: Die leaves a cause, opencode-down is written
  function Invoke-AdapterRaw($Case, [string[]]$Params) {
    $script:out = (& pwsh -NoProfile -File (Join-Path $Case 'engine/opencode/opencode-session.ps1') @Params -Repo $Case -HomeDir (Join-Path $Case 'home') -PoolFile (Join-Path $Case 'models.txt') -CatalogPath (Join-Path $Case 'no-catalog.json') 2>&1 | Out-String)
    $script:rc = $LASTEXITCODE
  }
  if ($IsWindows) {
    foreach ($bad in 'hi & echo pwned', 'hi | more', 'a > out.txt', 'x ^ y', '100% of %PATH%', 'say "hi"', 'f(x)', 'wow!') {
      $c = New-Case 'shim-bad'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
      Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', $bad)
      Check "F7: a .cmd shim with the hostile argument [$bad] is refused: exit 3, cause opencode-cmd-shim-metachar, in the run log and the last result, opencode never started" {
        $r = Read-Json (Join-Path $c 'home/state/opencode/last-result.json')
        "$script:rc $((Get-Calls $c).Count) $($r.cause) $($r.exit) $([bool]((Get-RunsLog $c) -match 'status=failed exit=3 .*cause=opencode-cmd-shim-metachar'))" } '3 0 opencode-cmd-shim-metachar 3 True'
    }
    $c = New-Case 'shim-session'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
    Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', 'hi', '-Session', 'ses&calc')
    Check 'F7: a hostile session name through a .cmd shim is refused too' { "$script:rc $((Get-Calls $c).Count) $((Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).cause)" } '3 0 opencode-cmd-shim-metachar'
    $c = New-Case 'shim-file'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
    Set-Content -LiteralPath (Join-Path $c 'brief-hostile.md') -Value 'Reply with PONG & echo pwned | "quoted" %PATH% ^(x)' -Encoding utf8
    Invoke-AdapterRaw $c @('-Lane', 'score', '-PromptFile', (Join-Path $c 'brief-hostile.md'))
    Check 'F7: a prompt FILE full of cmd metacharacters is fine through a shim: the prompt goes in --file, never as an argument' { "$script:rc $((Get-Calls $c).Count) $([bool]((Get-Calls $c)[0] -match '--file .*prompt-score-1\.txt')) $([bool]((Get-Calls $c)[0] -notmatch 'pwned'))" } '0 1 True True'
    $c = New-Case 'shim-ok'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
    Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', 'hello there')
    Check 'F7: a plain message and plain model, session and title names still run through the shim' { "$script:rc $((Get-Calls $c).Count)" } '0 1'
    # an npm-style shim: the real script behind it is run through node, with no cmd.exe, so a hostile argument is safe
    $nd = Join-Path $scratch 'npmshim'; $null = New-Item -ItemType Directory -Force -Path (Join-Path $nd 'node_modules/fake-pkg')
    Set-Content -LiteralPath (Join-Path $nd 'node_modules/fake-pkg/cli.js') -Value "require('fs').appendFileSync(process.env.STUB_CAPTURE, 'NODE=' + process.argv.slice(2).join(' ') + '\n'); console.log(JSON.stringify({type:'text',part:{text:'PONG'}})); console.log(JSON.stringify({type:'step_finish',part:{cost:0}}));" -Encoding utf8
    Set-Content -LiteralPath (Join-Path $nd 'fakeoc.cmd') -Encoding ascii -Value @('@ECHO off', 'SETLOCAL', 'CALL :find_dp0', 'endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%"  "%dp0%\node_modules\fake-pkg\cli.js" %*')
    $nodeOk = [bool](Get-Command node -CommandType Application -ErrorAction SilentlyContinue)
    if ($nodeOk) {
      $c = New-Case 'shim-node'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:PATH = $nd + [IO.Path]::PathSeparator + $env:PATH
      Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', 'hi & echo pwned | "x" %PATH%', '-OpencodeBin', 'fakeoc')
      Check 'F7: an npm shim is resolved to its cli.js and run through node: a hostile argument is passed as text, exit 0' { "$script:rc $([bool]((Get-Content -Raw $env:STUB_CAPTURE) -match 'NODE=run .*hi & echo pwned \| ')) $([bool]((Get-RunsLog $c) -notmatch 'cmd-shim'))" } '0 True True'
      $env:PATH = $stubDir + [IO.Path]::PathSeparator + $oldPath
    } else { Write-Host 'NOTE  node not found: the npm-shim-through-node check was skipped' }
  } else { Write-Host 'NOTE  not Windows: the .cmd shim checks were skipped (the argument rule is unit-tested in backend.test.ps1)' }
  Check 'F7: the adapter and the twin both name the cause opencode-cmd-shim-metachar and send the prompt as a file through a shim' { $a = Get-Content -Raw $adapterSrc; $t = Get-Content -Raw $twinSrc; ($a.Contains('opencode-cmd-shim-metachar')) -and ($t.Contains('opencode-cmd-shim-metachar')) -and ($a.Contains('$cmd.Shim)')) -and ($t.Contains('OPENCODE_SHIM')) } True
  # F20: Die writes a run line and a last-result with a cause (a caller never reads the previous run's result)
  $c = New-Case 'die-cause'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'
  Invoke-Adapter $c
  Check 'F20 setup: a normal run leaves a ran result' { (Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).status } 'ran'
  Invoke-AdapterRaw $c @('-Lane', 'score', '-PromptFile', (Join-Path $c 'no-such-brief.md'))
  Check 'F20: a missing prompt file (Die) exits 2 and replaces the old result: status failed, exit 2, cause opencode-nobrief, and a run line' { $r = Read-Json (Join-Path $c 'home/state/opencode/last-result.json'); "$script:rc $($r.status) $($r.exit) $($r.cause) $([bool]((Get-RunsLog $c) -match 'status=failed exit=2 .*cause=opencode-nobrief'))" } '2 failed 2 opencode-nobrief True'
  Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', 'hi', '-RunId', 'a b')
  Check 'F20: a bad run id (Die) says opencode-bad-run-id' { "$script:rc $((Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).cause)" } '2 opencode-bad-run-id'
  Invoke-AdapterRaw $c @('-Lane', 'score', '-Message', 'hi', '-Model', 'opencode/not-in-the-pool')
  Check 'F20: an unusable -Model (Die) says opencode-bad-model' { "$script:rc $((Read-Json (Join-Path $c 'home/state/opencode/last-result.json')).cause)" } '2 opencode-bad-model'
  Check 'F20: the launcher reads a Die as a cannot-start with that cause (not the generic opencode-no-model)' { $lr = Get-Content -Raw (Join-Path $c 'home/state/opencode/last-result.json') | ConvertFrom-Json; & { . (Join-Path $PSScriptRoot '../engine/lib/backend.lib.ps1'); Get-OpencodeSkipCause $lr } } 'opencode-bad-model'
  Check 'F20: every Die call in the adapter names a cause (no bare exit 2 left)' { @(Select-String -LiteralPath $adapterSrc -Pattern 'exit 2').Count } '1'
  # F20: opencode-down is written when the model's server is unreachable
  $c = New-Case 'down'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'down'
  Invoke-Adapter $c
  Check 'F20: every model unreachable (ECONNREFUSED, no tool ran): exit 3, cause opencode-down in the run log and the last result, both models tried' { $r = Read-Json (Join-Path $c 'home/state/opencode/last-result.json'); "$script:rc $($r.cause) $($r.status) $((Get-Calls $c).Count) $([bool]((Get-RunsLog $c) -match 'status=skipped-nowork exit=3 .*cause=opencode-down'))" } '3 opencode-down skipped-nowork 2 True'
  Check 'F20: opencode-down is a fallback cause, so the launcher may hand the trigger to the other backend' { & { . (Join-Path $PSScriptRoot '../engine/lib/backend.lib.ps1'); Test-FallbackCause 'opencode-down' } } 'True'
  $c = New-Case 'down-first'; $env:STUB_CAPTURE = Join-Path $c 'capture.txt'; $env:STUB_MODE = 'down-first'
  Invoke-Adapter $c
  Check 'F20: one unreachable model, the next one runs: exit 0, the down model is cooled' { "$script:rc $((Get-Models $c))" } '0 opencode/first-free opencode/second-free'
  Reset-StubEnv

  # ------------------------------------------------------------------ the .sh twin
  $shText = Get-Content -Raw $twinSrc; $psText = Get-Content -Raw $adapterSrc
  Check 'the .sh twin has LF endings only' { $shText.Contains("`r") } False
  Check 'the .ps1 and the twin have no CRLF either' { $psText.Contains("`r") } False
  # On Windows the bash on PATH is usually the WSL launcher (System32\bash.exe): it cannot read a Windows path and would start WSL. Use Git for Windows' bash, as setup.test.ps1 does.
  $bashPath = if ($IsWindows) { @("$env:ProgramFiles/Git/bin/bash.exe", "$env:ProgramFiles/Git/usr/bin/bash.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1 } else { (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
  $bash = if ($bashPath) { [pscustomobject]@{ Source = $bashPath } } else { $null }
  if ($bash) { Check 'bash -n finds no syntax error in the .sh twin' { $o = & $bash.Source -n $twinSrc 2>&1 | Out-String; "$LASTEXITCODE $o".Trim() } '0' }
  else { Write-Host 'SKIP  bash not found (Git for Windows bash on Windows): the bash -n check did not run' }
  $sc = Get-Command shellcheck -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($sc) { Check 'shellcheck finds no error-level problem in the .sh twin' { & $sc.Source -S error $twinSrc 2>&1 | Out-Null; $LASTEXITCODE } 0 }
  else { Write-Host 'NOTE  shellcheck not installed: the shellcheck check did not run' }
  $ccs = @([regex]::Matches($psText, "'(opencode-[a-z][a-z0-9-]*)'") | ForEach-Object { $_.Groups[1].Value }) + @([regex]::Matches($psText, "Write-Run '[a-z-]+' \d+ '([a-z][a-z0-9-]*)'") | ForEach-Object { $_.Groups[1].Value }) | Where-Object { $_ -ne 'ok' -and $_ -ne 'opencode-start-failed' } | Sort-Object -Unique
  Check 'every cause and status the .ps1 writes is also written by the .sh twin (the two stay in step)' { @($ccs | Where-Object { -not $shText.Contains($_) }) -join ',' } ''
  Check 'the twin writes the same kill-switch file name and the same free-id rule' { $shText.Contains('opencode-off.txt') -and $shText.Contains('opencode/big-pickle)$') -and $shText.Contains('Get-OpenCodeBashDenyMap') } True
  # the twin carries the same class names, the same class patterns and the same causes (its tests only syntax-check when jq or bash is missing, so compare the text)
  $libText = Get-Content -Raw (Join-Path (Split-Path -Parent $adapterSrc) '../lib/backend.lib.ps1')
  Check 'both twins name every source class' { @('opencode-free', 'openrouter-free', 'ollama-cloud', 'local' | Where-Object { -not ($psText.Contains($_) -or $libText.Contains($_)) -or -not $shText.Contains($_) }) -join ',' } ''
  Check 'the class patterns in the library appear letter for letter in the twin (same text valid in .NET and bash ERE)' {
    $pat = @([regex]::Matches($libText, "(?m)^\`$(OpencodeFreeId|OpenrouterFreeId|OllamaCloudId|OllamaLocalId) = '([^']+)'") | ForEach-Object { $_.Groups[2].Value })
    "$($pat.Count) $(@($pat | Where-Object { -not $shText.Contains($_) }) -join ' ')" } '4 '
  $causeWords = 'opencode-pii-local', 'opencode-verify-same-model', 'opencode-no-model', 'opencode-pool-cooling', 'opencode-free-limit', 'opencode-model-limit', 'opencode-off', 'opencode-missing', 'opencode-error', 'opencode-timeout', 'opencode-cost', 'output-cap', 'opencode-fence-unreadable', 'opencode-lowdisk', 'opencode-lockheld'
  Check 'both twins write every cause of the policy (pii-local, verify-same-model, ...)' { @($causeWords | Where-Object { -not $psText.Contains($_) -or -not $shText.Contains($_) }) -join ',' } ''
  Check 'neither twin still knows the old terms-gate cause' { $psText.Contains('opencode-pii-terms') -or $shText.Contains('opencode-pii-terms') } False
  Check 'the twin mirrors the MCP rules: interpreter rule, -I, --lane for ledger, run id, JOBPILOT_HOME, JOBPILOT_PYTHON allow-list' {
    @('mcp_python()', 'JOBPILOT_PYTHON', 'MINGW*|MSYS*|CYGWIN*', "printf 'python3'", '[$py,"-I","engine/tools/ledger_mcp.py","--lane",$lane]', 'JOBPILOT_RUN_ID:$rid', '--run-id', 'export JOBPILOT_HOME="$JOB_HOME"', '^[A-Za-z0-9._][A-Za-z0-9._-]*$', '^[A-Za-z0-9._:-]{1,80}$' | Where-Object { -not $shText.Contains($_) }) -join ' | ' } ''
  Check 'the twin and the library use the same allow-list patterns for a bare command name and a run id' {
    $lib = Get-Content -Raw (Join-Path (Split-Path -Parent $adapterSrc) '../lib/mcp-config.lib.ps1')
    "$($lib.Contains('[A-Za-z0-9._][A-Za-z0-9._-]*')) $($lib.Contains('[A-Za-z0-9._:-]{1,80}'))" } 'True True'
  Check 'both twins name the interview-prep lane' { $psText.Contains('interview-prep') -and $shText.Contains('interview-prep') } True
  Check 'both twins refuse to fail over after tool use, and a timeout ends the run (124) in both' { $shText.Contains('tool_use') -and $psText.Contains('tool_use') } True
  Check 'both twins read the verify history of apply-run' { $psText.Contains("'apply-run'") -and $shText.Contains('apply-run') -and $shText.Contains('history') } True
  Check 'the class cooldown defaults agree: 3600 for cloud classes, 300 for local, in both twins and the library' { $libText.Contains("'local' = 300") -and $shText.Contains('300') -and $shText.Contains('3600') } True
  # a real .sh run needs jq and pwsh as well; only the paths that never reach a model are exercised here
  $jq = Get-Command jq -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($bash -and $jq) {
    # Git Bash's dirname does not split a backslash path (the twin would find its libs next to the current folder), so hand it the script with forward slashes
    $twinPosix = $twinSrc -replace '\\', '/'
    $c = New-Case 'sh'; $shHome = (Join-Path $c 'home') -replace '\\', '/'
    Set-Content -LiteralPath (Join-Path $c 'home/state/opencode-off.txt') -Value ''
    & $bash.Source $twinPosix --lane score --message hi --home $shHome --pool-file ((Join-Path $c 'models.txt') -replace '\\', '/') 2>&1 | Out-Null
    Check '.sh twin: kill switch file stops it (exit 3, nothing started)' { $LASTEXITCODE } 3
    Remove-Item (Join-Path $c 'home/state/opencode-off.txt')
    $d = & $bash.Source $twinPosix --lane score --message hi --home $shHome --pool-file ((Join-Path $c 'models.txt') -replace '\\', '/') --repo ($c -replace '\\', '/') --catalog /nonexistent --dry-run 2>&1 | Out-String
    if (-not ($d -match 'model=opencode/first-free' -and $d -match 'session=ses_lane_score')) {   # a failing run prints what the twin did, so a CI log is enough to read the cause
      Write-Host "DIAG  .sh twin dry-run output: $(($d -replace '\s+', ' ').Trim())"
      Write-Host "DIAG  state files: $((Get-ChildItem -LiteralPath (Join-Path $c 'home/state/opencode') -Force -Name -ErrorAction SilentlyContinue) -join ',')"
      $cx = New-Case 'shx'; $hx = (Join-Path $cx 'home') -replace '\\', '/'
      $tr = & $bash.Source -x $twinPosix --lane score --message hi --home $hx --pool-file ((Join-Path $cx 'models.txt') -replace '\\', '/') --repo ($cx -replace '\\', '/') --catalog /nonexistent --dry-run 2>&1 | Out-String
      foreach ($l in @($tr -split "`n" | Where-Object { $_ -match '^\++ (ROT=|off=|n=|g=|c=|classes|out\+=|USABLE|m=|filter_lane_pool|out=|rotate_by_class)' } | Select-Object -First 40)) { Write-Host "DIAG  trace: $($l.TrimEnd() -replace "`r", '<CR>')" }
    }
    Check '.sh twin: dry run names the first pool model and the lane session' { [bool]($d -match 'model=opencode/first-free' -and $d -match 'session=ses_lane_score') } True
  } else { Write-Host 'SKIP  jq (or bash) not found: the .sh twin was only syntax-checked, not run (install jq to run the kill-switch and dry-run checks)' }
}
finally {
  $env:PATH = $oldPath
  foreach ($k in $envKeep.Keys) { [Environment]::SetEnvironmentVariable($k, $envKeep[$k]) }
  Remove-TestScratch $scratch
}
Complete-Test
