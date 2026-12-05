#Requires -Version 7.0
<#
.SYNOPSIS
  OpenCode lane session adapter: runs one lane on the free OpenCode pool and local (Ollama) models.
.DESCRIPTION
  PowerShell twin of opencode-session.sh (keep the two in step). One lane = one long-lived OpenCode session
  (ses_lane_<lane>), resumed on every trigger. Zero cost only: every id in models.txt gets a source class from
  the id alone (opencode-free, openrouter-free, ollama-cloud, local; anything else is rejected: its free tier
  cannot be verified), the cloud classes also pass the price catalog, and the run's own cost events are summed:
  ANY non-zero cost stands the backend down (writes state/opencode-off.txt, the same file as the kill switch).
  The lane policy is in backend.lib.ps1: score and discover try the classes in that order; a personal-data lane
  (apply-run, tailor, verify, followup, interview-prep, review, plus the owner's pii_lanes additions) runs on a
  LOCAL model only, whatever any terms record says; verify never uses the model that last ran apply-run.
  The candidate list is the lane's classes in order, rotated inside each class. A model that hits a limit, an
  invalid-model error or a crash BEFORE any tool use is cooled (provider retryAfter, else 60 minutes for a cloud
  class and 5 for a local model) and the NEXT candidate is tried in the same trigger. After tool use, or on a
  timeout, the run stops instead: a retry on another model could redo work. There is no global cooldown.

  State lives in <home>/state/opencode (runs.log, cooldowns.json, sessions.json, rotation.json,
  last-result.json, <lane>.lock, lane-config.json). The kill switch is <home>/state/opencode-off.txt
  (home = $env:JOBPILOT_HOME, default ~/.jobpilot). Presence = backend off; absent = nothing changes.

  The lane config is GENERATED on every run and handed to OpenCode in OPENCODE_CONFIG_CONTENT, so it replaces
  (never merges with) the owner's global OpenCode config. Its bash fence is derived from the lane's own deny
  lists: Get-OpenCodeBashDenyMap and Get-OpenCodeToolPermissions, both from engine/lib/fence.lib.ps1.

  Exit codes: 0 ran, 2 usage/guard, 3 cannot start before any work (off / no model / personal-data lane without a
              local model / verify would reuse the apply-run model / all models cooling / low disk / fence unreadable /
              binary missing), 1 the session ran but failed or cost money, 124 timed out, 126 stopped by the output cap.
.EXAMPLE
  opencode-session.ps1 -Lane discover -PromptFile ./brief.md
  opencode-session.ps1 -Status
#>
param(
  [ValidateSet('discover','score','tailor','apply-run','verify','followup','interview-prep','review')][string]$Lane,
  [string]$Message, [string]$PromptFile,
  [string]$Model, [string]$Session, [string]$Repo, [switch]$NewSession,
  [switch]$DryRun, [switch]$Status, [int]$TimeoutSeconds = 14400,
  [string]$HomeDir, [string]$StateDir, [string]$LogFile, [string]$CatalogPath, [string]$PoolFile,
  [string]$OpencodeBin = 'opencode', [string]$OutFile, [string]$ErrFile,
  [string]$ConfigPath, [string]$RunId, [int]$MaxAttempts = 20   # RunId: the id the launcher claimed the pulled job with; the ledger server acts under it. Cover the whole pool: a limited model must not stop the lane before later free models are tried
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/disk.lib.ps1')    # Get-FreeDiskGb, Get-DiskVerdict, New-OutputCapGuard, Wait-ProcessWithOutputCap
. (Join-Path $PSScriptRoot '../lib/fence.lib.ps1')   # Get-OpenCodeBashDenyMap, Get-OpenCodeToolPermissions, $FenceLaneMatrix
. (Join-Path $PSScriptRoot '../lib/mcp-config.lib.ps1') # New-OpenCodeMcpServers, Get-LaneMcpServers, Test-McpRunId: the one place that builds MCP server commands (interpreter rule, --lane, -I)
. (Join-Path $PSScriptRoot '../lib/backend.lib.ps1') # classes and the lane policy: Get-OpencodePool, Get-ModelClass, Get-LaneModelPool, Get-RotatedCandidates, Get-CooldownSeconds, cooldown file readers

$JobHome = if ($HomeDir) { $HomeDir } elseif ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }
$StateRoot = Join-Path $JobHome 'state'
if (-not $StateDir) { $StateDir = Join-Path $StateRoot 'opencode' }
if (-not $LogFile)  { $LogFile  = Join-Path $StateDir 'runs.log' }
if (-not $PoolFile) { $PoolFile = Join-Path $PSScriptRoot 'models.txt' }
if (-not $CatalogPath) { $CatalogPath = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/opencode/models.json' }   # OpenCode's own copy of the price catalog
$CooldownFile = Join-Path $StateDir 'cooldowns.json'
$SessionsFile = Join-Path $StateDir 'sessions.json'
$RotationFile = Join-Path $StateDir 'rotation.json'
$ResultFile   = Join-Path $StateDir 'last-result.json'
$KillSwitch   = Join-Path $StateRoot 'opencode-off.txt'   # the kill switch AND the cost-tripwire stand-down
$inv = [Globalization.CultureInfo]::InvariantCulture

# Which MCP servers each lane may see (guide 02 section 5.2). A server not listed for a lane is left out of that lane's config.
# Derived from the fence's lane matrix (Get-LaneMcpServers), so the two can never disagree: the lane's servers, plus the browser when its mode is not 'none'.
$AllMcpServers = @($FenceEngineServers)

$script:SessionUsed = ''
$script:ModelUsed   = ''

function Say([string]$s) { Write-Host "opencode-session: $s" }
# F20: every early exit leaves a run line and a last-result WITH a cause, so the launcher never reads a stale result or the generic opencode-no-model for a usage error.
function Die([string]$s, [string]$cause = 'opencode-usage') { Say $s; Write-Run 'failed' 2 $cause; exit 2 }
function NowIso() { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $inv) }
function Write-Run([string]$status, [int]$exitCode, [string]$cause, [string]$extra = '') {
  $line = '{0} lane={1} status={2} exit={3} model={4} session={5} cause={6}{7}' -f `
    (NowIso), $Lane, $status, $exitCode, $(if ($script:ModelUsed) { $script:ModelUsed } else { '-' }), `
    $(if ($script:SessionUsed) { $script:SessionUsed } else { '-' }), $cause, $extra
  try { Add-Content -LiteralPath $LogFile -Value $line -Encoding utf8 } catch { }
  # Every early exit leaves a machine-readable result too: without it a caller reads the previous lane's stale last-result.json.
  # A caller that knows the final text, cost and turns overwrites this with Write-Result afterwards.
  Write-Result $status $exitCode $cause '' 0 0 0
}
function Write-Result([string]$status, [int]$exitCode, [string]$cause, [string]$final, [double]$cost, [int]$turns, [int]$dur) {
  $obj = [ordered]@{ lane=$Lane; status=$status; exit=$exitCode; cause=$cause; model=$script:ModelUsed
    session=$script:SessionUsed; final=$final; usd_equiv=$cost; turns=$turns; dur=$dur; at=(NowIso) }
  try {
    if (-not (Test-Path -LiteralPath $StateDir)) { $null = New-Item -ItemType Directory -Path $StateDir -Force }
    [IO.File]::WriteAllText($ResultFile, ($obj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
  } catch { }
}
function Write-TextFile([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false)) }

function Set-Cool([string]$key, [double]$until, [string]$why) {
  $cools = Read-CooldownFile $CooldownFile
  $cools[$key] = @{ until=$until; why=$why }
  try {
    $tmp = Join-Path $StateDir ('cooldowns.' + [guid]::NewGuid().ToString('N') + '.json')
    Write-TextFile $tmp ($cools | ConvertTo-Json -Depth 6)
    Move-Item -LiteralPath $tmp -Destination $CooldownFile -Force
  } catch { }
}

# The generated per-run config. The bash fence and the tool permissions come from fence.lib.ps1 (one source of truth: the lane's own deny lists);
# '*'=deny is listed FIRST so that every command not named below is refused; the order is pinned on purpose (verified on v2.4.4: the map is translated in order, see docs/FACTS.md B19b).
# Throws when the fence cannot be read: the caller fails closed and never starts with a short map.
function New-OpenCodeLaneConfig([string]$LaneName) {
  $deny = Get-OpenCodeBashDenyMap -Lane $LaneName
  if ($deny -isnot [System.Collections.IDictionary] -or $deny.Count -eq 0) { throw "the bash deny map for lane $LaneName is empty or not a map" }
  $bash = [ordered]@{ '*' = 'deny' }   # no lane has a shell: deny first, and the lane's derived denies follow as defence in depth (V2 translates this map in order; last match wins)
  foreach ($k in $deny.Keys) { if ($k -ne '*') { $bash[[string]$k] = $deny[$k] } }
  $perm = [ordered]@{ edit = 'deny'; webfetch = 'deny'; websearch = 'deny'; task = 'deny'; external_directory = 'deny' }   # closed unless the lane's own permissions open one
  $tools = Get-OpenCodeToolPermissions -Lane $LaneName
  if ($tools -is [System.Collections.IDictionary]) { foreach ($k in $tools.Keys) { $perm[[string]$k] = $tools[$k] } }
  $perm['bash'] = $bash
  $perm['execute'] = 'deny'
  # MCP servers (guide 02 section 5.2 step 4). [VERIFY] the field names against your installed OpenCode version: they have changed between releases
  # (some releases read `mcp.<name>` directly, the guide shows `mcp.servers.<name>`), and per-agent MCP scoping is not documented, so the lane is restricted
  # twice: a server the lane may not use is left out of its config AND its tools (`<server>_*`) are denied by a permission rule.
  # Commands are relative to the repo root the session runs in, so the config carries no machine path. The commands themselves (interpreter, -I, ledger --lane <lane>) come from
  # engine/lib/mcp-config.lib.ps1: one rule for both backends. JOBPILOT_HOME is exported below (OpenCode passes its environment on); the ledger entry carries the run id.
  $allowed = @(Get-LaneMcpServers $LaneName)
  $mcpServers = New-OpenCodeMcpServers $LaneName $RunId
  foreach ($s in $AllMcpServers) { if ($allowed -notcontains $s) { $perm["${s}_*"] = 'deny' } }
  [ordered]@{
    '$schema'  = 'https://opencode.ai/config.json'
    mcp        = [ordered]@{ servers = $mcpServers }
    tools      = [ordered]@{ execute = 'deny' }
    providers  = [ordered]@{ anthropic = @{ disabled = $true }; openai = @{ disabled = $true }; deepseek = @{ disabled = $true } }
    permission = $perm
    agent      = [ordered]@{}
  }
}

# ---------------------------------------------------------------- pool
$pool = Get-OpencodePool $PoolFile $CatalogPath

if ($Status) {
  $c = Read-CooldownFile $CooldownFile; $nowS = [double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
  $cursor = 0; if (Test-Path -LiteralPath $RotationFile) { try { $cursor = (Get-Content -Raw -LiteralPath $RotationFile | ConvertFrom-Json).cursor } catch { } }
  Write-Output "kill switch : $(if (Test-Path -LiteralPath $KillSwitch) { "ON ($KillSwitch)" } else { 'off' })"
  Write-Output "pool        : $(@($pool.Usable).Count) usable, $(@($pool.Rejected).Count) rejected (pool file: $PoolFile)"
  foreach ($m in $pool.Usable) { $u = Get-CoolUntil $c $m; Write-Output "  usable    : $m [$($pool.Classes[$m])]$(if ($u -gt $nowS) { "  (cooling for $([int]($u - $nowS))s)" })" }
  foreach ($r in $pool.Rejected) { Write-Output "  rejected  : $($r.Id)  ($($r.Why))" }
  Write-Output "cursor      : $cursor"
  exit 0
}
if (-not $Lane) { Die '-Lane is required (or -Status)' }   # no lane to name: Write-Run still leaves a result, which a launcher ignores because its lane is empty
if ($RunId -and -not (Test-McpRunId $RunId)) { Die '-RunId must be 1 to 80 characters: letters, digits and . _ : -' 'opencode-bad-run-id' }

# ---------------------------------------------------------------- guards (before anything heavy)
if (-not (Test-Path -LiteralPath $StateDir)) { $null = New-Item -ItemType Directory -Path $StateDir -Force }
if (Test-Path -LiteralPath $KillSwitch) { Write-Run 'skipped-killswitch' 3 'opencode-off'; Say "kill switch $KillSwitch exists; nothing started"; exit 3 }
$freeGb = $null; try { $freeGb = Get-FreeDiskGb $StateDir } catch { }   # an unreadable disk is not a refusal
if ($null -ne $freeGb -and (Get-DiskVerdict $freeGb) -eq 'refuse') { Write-Run 'skipped-lowdisk' 3 'opencode-lowdisk' " free_gb=$freeGb"; Say "only $freeGb GB free; nothing started"; exit 3 }

if (-not $Repo) { $Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }   # the engine repo root; the MCP commands are relative to it
if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Die "repo directory not found: $Repo" 'opencode-repo-missing' }

# ---------------------------------------------------------------- prompt
if ($PromptFile -and $Message) { Die 'use -PromptFile or -Message, not both' }
if ($PromptFile) {
  if (-not (Test-Path -LiteralPath $PromptFile)) { Die "prompt file not found: $PromptFile" 'opencode-nobrief' }
  $Message = [IO.File]::ReadAllText($PromptFile)
}
if (-not $Message) { Die '-PromptFile or -Message is required' 'opencode-nobrief' }

# ---------------------------------------------------------------- session
if (-not $Session) { $Session = "ses_lane_$Lane" }
if ($NewSession -and -not $PSBoundParameters.ContainsKey('Session')) { $Session = 'ses_lane_' + $Lane + '_' + (Get-Date -Format 'yyyyMMddHHmmss') }
if ($Session -notmatch '^ses') { Die "session id must start with 'ses': $Session" 'opencode-bad-session' }
$script:SessionUsed = $Session

# ---------------------------------------------------------------- candidates + cooldowns
# The lane policy is backend.lib.ps1's (one place): the lane's classes in order; a personal-data lane (the default list plus the owner's pii_lanes additions, which can
# only add) is LOCAL only. A terms record never opens a cloud model to it. With only cloud models configured such a lane refuses to start: nothing is called.
$setting = Get-BackendSetting (Join-Path $StateRoot 'lane-backend.txt')
$candidates = @(Get-LaneModelPool $Lane @($pool.Usable) $setting.PiiLanes)
if ($Model) {
  if ($candidates -notcontains $Model) { Die "-Model '$Model' is not a usable id for lane $Lane in $PoolFile" 'opencode-bad-model' }
  $candidates = @($Model)
}
if (-not $candidates.Count) {
  $why = Get-LaneRefusalCause $Lane @($pool.Usable) $setting.PiiLanes
  Write-Run 'skipped-nowork' 3 $why
  Say $(if ($why -eq 'opencode-pii-local') { "lane $Lane carries personal data and runs on a local model only; none is configured in the pool ($PoolFile); nothing started" } else { "no usable model in the pool ($PoolFile)" })
  exit 3
}

$rot = [double]0; $hist = @{}
if (Test-Path -LiteralPath $RotationFile) {
  try { $rj = Get-Content -Raw -LiteralPath $RotationFile | ConvertFrom-Json -AsHashtable; $rot = [double]$rj.cursor; if ($rj.history) { $hist = $rj.history } } catch { }
}
# verify must not use the model that last ran apply-run. Another local model if there is one; otherwise it refuses (it never falls back to the same model).
if ($Lane -eq 'verify' -and $hist.ContainsKey('apply-run') -and ($candidates -contains $hist['apply-run'])) {
  $others = @($candidates | Where-Object { $_ -cne $hist['apply-run'] })
  if (-not $others.Count) { Write-Run 'skipped-nowork' 3 'opencode-verify-same-model'; Say 'the only local model is the one apply-run used; verify needs a different one; nothing started'; exit 3 }
  $candidates = $others
}

$cools = Read-CooldownFile $CooldownFile
$now = [double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
# A limit on ONE model must NOT stop the session: a per-model cooldown only skips that model. This adapter never writes a global '*' cooldown;
# only an external '*' blocks, and when no model is left the lane waits for the next trigger.
if ((Get-CoolUntil $cools '*') -gt $now) { Write-Run 'skipped-nowork' 3 'opencode-free-limit'; Say 'free tier cooling (external * cooldown); nothing started'; exit 3 }
$candidates = @($candidates | Where-Object { (Get-CoolUntil $cools $_) -le $now })
if (-not $candidates.Count) { Write-Run 'skipped-nowork' 3 'opencode-pool-cooling'; Say 'every model this lane may use is cooling down; the lane waits'; exit 3 }

# ---------------------------------------------------------------- active model rotation
# Start every trigger at the NEXT position inside each class so lanes spread their load instead of all using the first id; the classes keep their order.
if (-not $PSBoundParameters.ContainsKey('Model')) { $candidates = @(Get-RotatedCandidates $candidates $rot) }
$rot = $rot + 1
$hist[$Lane] = $candidates[0]
try { Write-TextFile $RotationFile (@{ cursor=$rot; history=$hist } | ConvertTo-Json -Depth 6) } catch { }

# ---------------------------------------------------------------- lock
$lock = Join-Path $StateDir "$Lane.lock"
$held = $false
try {
  if (Test-Path -LiteralPath $lock) {
    $holder = (Get-Content -LiteralPath (Join-Path $lock 'pid') -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($holder -and (Get-Process -Id ([int]$holder) -ErrorAction SilentlyContinue)) { Write-Run 'skipped-lockheld' 3 'opencode-lockheld'; Say "lane $Lane is already running (pid $holder, $lock)"; exit 3 }
    Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue
  }
  $null = New-Item -ItemType Directory -Path $lock -Force
  Write-TextFile (Join-Path $lock 'pid') "$PID"
  $held = $true

  # ---------------------------------------------------------------- dry run
  if ($DryRun) {
    Write-Output "lane=$Lane"
    Write-Output "repo=$Repo"
    Write-Output "model=$($candidates[0])"
    Write-Output "session=$Session"
    Write-Output "prompt_chars=$($Message.Length)"
    Write-Output "timeout=${TimeoutSeconds}s"
    exit 0
  }

  # F7: the real executable, never a .cmd/.bat shim that would hand the arguments to cmd.exe (see Resolve-LaneCommand in backend.lib.ps1)
  $cmd = Resolve-LaneCommand $OpencodeBin
  if (-not $cmd.Found -and (Test-Path -LiteralPath $OpencodeBin -PathType Leaf)) { $cmd.Found = $true; $cmd.Path = $OpencodeBin; $cmd.Shim = (Test-CmdShimPath $OpencodeBin) }
  if (-not $cmd.Found) { Write-Run 'failed' 3 'opencode-missing'; Say "'$OpencodeBin' not found on PATH"; exit 3 }
  $exe = $cmd.Path

  # ---------------------------------------------------------------- isolated lane config (no paid provider, no global config)
  # Regenerated on every run so fence fixes take effect. OPENCODE_CONFIG_CONTENT replaces (not merges with) the owner's global config for lane runs.
  if (-not $ConfigPath) { $ConfigPath = Join-Path $StateDir 'lane-config.json' }
  try { $cfgJson = (New-OpenCodeLaneConfig $Lane) | ConvertTo-Json -Depth 10 }
  catch { Write-Run 'failed' 3 'opencode-fence-unreadable'; Say "lane fence unreadable: $($_.Exception.Message)"; exit 3 }   # fail closed: never start unfenced
  Write-TextFile $ConfigPath $cfgJson
  $env:OPENCODE_CONFIG = $ConfigPath
  $env:OPENCODE_CONFIG_CONTENT = $cfgJson
  $env:OPENCODE_DISABLE_CLAUDE_CODE = '1'
  $env:JOBPILOT_HOME = $JobHome   # the MCP servers read their home from here; without it a -HomeDir run would serve the default ~/.jobpilot

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $attempts = 0
  $downCount = 0   # attempts that failed because the model's server was unreachable (nothing ran): when ALL of them did, the run ends opencode-down
  $limitSeen = $false
  $lastFinal = ''
  $lastTurns = 0
  $stderr = ''
  $success = $false

  # The cost tripwire: a "free" model must never spend. Stands the backend down (the kill-switch file) and ends the run.
  function Stop-ForCost([string]$m, [double]$cost, [string]$why) {
    try {
      if (-not (Test-Path -LiteralPath $StateRoot)) { $null = New-Item -ItemType Directory -Path $StateRoot -Force }
      Write-TextFile $KillSwitch "$(NowIso) lane=$Lane model=$m cost=$cost $why`n"
    } catch { }
    Say "COST TRIPWIRE: model $m cost $cost; backend stood down by $KillSwitch (delete it to switch the free backend on again)"
  }
  function Get-EventCost([string]$text) {
    $cost = [double]0; $turns = 0
    foreach ($cl in ($text -split "`r?`n")) {
      if (-not $cl.Trim()) { continue }
      try { $ce = $cl | ConvertFrom-Json; if ($ce.type -eq 'step_finish' -and $ce.PSObject.Properties['part']) { $cost += [double]($ce.part.cost); $turns++ } } catch { }
    }
    if ($turns -eq 0 -and $text -match '"cost"\s*:\s*([0-9.]+)') { $cost = [double]$Matches[1]; $turns = 1 }
    [pscustomobject]@{ Cost = $cost; Turns = $turns }
  }

  foreach ($m in $candidates) {
    if ($attempts -ge $MaxAttempts) { break }
    $attempts++
    $script:ModelUsed = $m
    $class = Get-ModelClass $m
    $attemptSession = if ($attempts -eq 1) { $Session } else { $Session + '_m' + $attempts }
    $script:SessionUsed = $attemptSession

    $argv = [Collections.Generic.List[string]]::new()
    @('run','--format','json','--model',$m,'--session',$attemptSession,'--title',"lane $Lane",'--archived','--standalone','--auto') | ForEach-Object { $argv.Add($_) }
    if ($PromptFile -and ($Message.Length -gt 8000 -or $cmd.Shim)) {   # through a shim the prompt goes in a file: a prompt is full of the characters cmd.exe reads as commands
      $attach = Join-Path $StateDir ("prompt-$Lane-$attempts.txt")
      Write-TextFile $attach $Message
      $argv.Add('--file'); $argv.Add($attach)
      $send = "Execute the attached LANE BRIEF for the $Lane lane."
    } else { $send = $Message }
    $argv.Add($send)
    $shimWhy = Get-CmdShimRefusal $cmd @($argv)
    if ($shimWhy) { Write-Run 'failed' 3 'opencode-cmd-shim-metachar' " model=$m"; Say "refusing to start opencode: $shimWhy; nothing started"; exit 3 }

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    foreach ($a in @($cmd.Prefix) + @($argv)) { $psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = $null; $stdout = ''; $stderr = ''
    try {
      $proc = [Diagnostics.Process]::Start($psi)
      $ot = $proc.StandardOutput.ReadToEndAsync()
      $et = $proc.StandardError.ReadToEndAsync()
      $capWait = Wait-ProcessWithOutputCap $proc ($TimeoutSeconds * 1000) (New-OutputCapGuard)   # a text file past the cap stops the session
      if ($capWait.Breach) {
        # bounded: a grandchild outside the killed tree (an orphaned background shell) can hold the pipes open for ever
        $null = $ot.Wait(5000); $null = $et.Wait(5000)
        $stderr = if ($et.IsCompleted) { $et.Result } else { '' }
        $stdout = if ($ot.IsCompleted) { $ot.Result } else { '' }
        $cc = Get-EventCost $stdout   # the tripwire applies on this exit too: a session stopped for its output may also have been spending
        if ($cc.Cost -gt 0) { Stop-ForCost $m $cc.Cost '(stopped for output cap)' }
        $capMsg = Format-OutputCapError $capWait.Breach ($OutputCapMb * 1MB) $capWait.Truncated
        if ($ErrFile) { try { Write-TextFile $ErrFile ($capMsg + "`n" + $stderr) } catch { } }
        Write-Run 'failed' 126 'output-cap' " dur=$([int]$sw.Elapsed.TotalSeconds)s usd_equiv=$($cc.Cost) model=$m file=$(Split-Path -Leaf $capWait.Breach.Path)"
        Write-Result 'failed' 126 'output-cap' $capMsg $cc.Cost $cc.Turns ([int]$sw.Elapsed.TotalSeconds)
        Say $capMsg
        exit 126
      }
      if ($capWait.TimedOut) {
        # a timed-out session may have done work: cool the model and END the run (exit 124). It is never retried on another model, and the launcher never falls back after it.
        $proc.Kill($true)
        $null = $ot.Wait(5000); $null = $et.Wait(5000)
        $stderr = if ($et.IsCompleted) { $et.Result } else { '' }
        Set-Cool $m (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) + (Get-CooldownSeconds $class)) 'timeout'
        Write-Run 'failed' 124 'opencode-timeout' " dur=$([int]$sw.Elapsed.TotalSeconds)s model=$m class=$class"
        if ($ErrFile) { Write-TextFile $ErrFile $stderr }
        Say "model $m timed out; the run ends here (no retry on another model)"
        exit 124
      }
      $stdout = $ot.Result; $stderr = $et.Result
      $ec = $proc.ExitCode
    } catch {
      Write-Run 'failed' 1 'opencode-start-failed' " model=$m err=$($_.Exception.Message)"
      continue
    }

    $events = @()
    foreach ($line in ($stdout -split "`r?`n")) {
      if (-not $line.Trim()) { continue }
      try { $events += ($line | ConvertFrom-Json) } catch { }
    }
    $sid = ''; $errs = @(); $final = ''; $work = $false
    foreach ($ev in $events) {
      if ($ev.type -eq 'tool_use') { $work = $true }   # a tool ran: the session may have changed something
      if ($ev.PSObject.Properties['sessionID'] -and $ev.sessionID) { $sid = [string]$ev.sessionID }
      if ($ev.type -eq 'error' -and $ev.PSObject.Properties['error']) { $errs += $ev.error }
      if ($ev.type -eq 'text' -and $ev.PSObject.Properties['part'] -and $ev.part.PSObject.Properties['text']) { $final = [string]$ev.part.text }
    }
    $cc = Get-EventCost $stdout; $cost = $cc.Cost; $turns = $cc.Turns
    if ($sid) { $script:SessionUsed = $sid }
    $lastFinal = $final; $lastTurns = $turns

    if ($cost -gt 0) {
      Stop-ForCost $m $cost ''
      Write-Run 'failed' 1 'opencode-cost' " dur=$([int]$sw.Elapsed.TotalSeconds)s usd_equiv=$cost model=$m"
      Write-Result 'failed' 1 'opencode-cost' $final $cost $turns ([int]$sw.Elapsed.TotalSeconds)
      if ($ErrFile) { Write-TextFile $ErrFile $stderr }
      if ($OutFile) { Write-TextFile $OutFile $final }
      exit 1
    }

    $limit = $false; $badModel = $false
    foreach ($er in $errs) {
      $t = [string]$er.type; $msg = [string]$er.message
      if ($t -match 'free|limit|rate|429' -or $msg -match 'free usage|rate limit|quota|429|usage limit') { $limit = $true }
      if ($t -match 'model|not-found|invalid' -or $msg -match 'not found|unknown model|invalid model') { $badModel = $true }
    }
    # After tool use the run STOPS (exit 1, never exit 3): the session may have done work, so no other model and no other backend may redo it.
    function Stop-AfterWork([string]$cause) {
      $d = [int]$sw.Elapsed.TotalSeconds
      Write-Run 'failed' 1 $cause " dur=${d}s model=$m class=$class next=no tool-use=yes"
      Write-Result 'failed' 1 $cause $final 0 $turns $d
      if ($ErrFile) { Write-TextFile $ErrFile $stderr }
      if ($OutFile) { Write-TextFile $OutFile $final }
      Say "model $m failed after tool use; not retrying on another model (it could redo the work)"
      exit 1
    }
    if ($limit) {
      $limitSeen = $true
      $ra = [double]0
      foreach ($er in $errs) { if ($er.PSObject.Properties['retryAfterMs']) { $ra = [double]$er.retryAfterMs; break } }
      $secs = Get-CooldownSeconds $class $ra
      Set-Cool $m ([double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) + $secs) 'limit'
      if ($work) { Stop-AfterWork 'opencode-model-limit' }
      Write-Run 'skipped-nowork' 3 'opencode-model-limit' " dur=$([int]$sw.Elapsed.TotalSeconds)s model=$m class=$class retry=${secs}s next=yes"
      Say "model $m hit its limit; cooling it and switching to the next candidate"
      continue
    }
    # F20: the server (a local Ollama, a provider endpoint) could not be reached and no tool ran: that is opencode-down, not a model fault. Cool the model briefly, try the next.
    $errText = (@($errs | ForEach-Object { "$($_.type) $($_.message)" }) -join ' ') + ' ' + $stderr
    if (($errs.Count -or $ec -ne 0) -and -not $work -and $errText -match '(?i)ECONNREFUSED|connection refused|ENOTFOUND|getaddrinfo|fetch failed|unable to connect|unable to reach|socket hang up|ETIMEDOUT|EHOSTUNREACH|ENETUNREACH|could not connect') {
      $downCount++
      Set-Cool $m (([double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) + (Get-CooldownSeconds $class 0)) 'opencode-down'
      Write-Run 'skipped-nowork' 3 'opencode-down' " dur=$([int]$sw.Elapsed.TotalSeconds)s model=$m class=$class next=yes"
      Say "model $m server unreachable; cooling it and switching to the next candidate"
      continue
    }
    if ($errs.Count -or $ec -ne 0) {
      Set-Cool $m (([double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) + (Get-CooldownSeconds $class 0 -BadModel:$badModel)) 'opencode-error'
      if ($work) { Stop-AfterWork 'opencode-error' }
      Write-Run 'failed' 1 'opencode-error' " dur=$([int]$sw.Elapsed.TotalSeconds)s model=$m class=$class type=$(if ($errs.Count) { $errs[0].type } else { "exit$ec" })"
      Say "model $m failed (exit $ec); cooling it and switching to the next candidate"
      continue
    }

    $success = $true
    break
  }

  # session ledger
  try {
    $led = if (Test-Path -LiteralPath $SessionsFile) { Get-Content -Raw -LiteralPath $SessionsFile | ConvertFrom-Json -AsHashtable } else { @{} }
    $led[$Lane] = @{ session=$script:SessionUsed; model=$script:ModelUsed; at=(NowIso) }
    Write-TextFile $SessionsFile ($led | ConvertTo-Json -Depth 6)
  } catch { }

  $dur = [int]$sw.Elapsed.TotalSeconds
  if ($ErrFile) { Write-TextFile $ErrFile $stderr }
  if ($OutFile) { Write-TextFile $OutFile $lastFinal }

  if ($success) {
    $hist[$Lane] = $script:ModelUsed
    try { Write-TextFile $RotationFile (@{ cursor=$rot; history=$hist } | ConvertTo-Json -Depth 6) } catch { }
    Write-Run 'ran' 0 'ok' " dur=${dur}s turns=$lastTurns usd_equiv=0 class=$(Get-ModelClass $script:ModelUsed)"
    Write-Result 'ran' 0 'ok' $lastFinal 0 $lastTurns $dur
    Write-Output $lastFinal
    exit 0
  }
  # No global cooldown on purpose: every failed model is already cooled individually, and a later pool model may still work.
  $cause = if ($downCount -gt 0 -and $downCount -eq $attempts) { 'opencode-down' } elseif ($limitSeen) { 'opencode-free-limit' } else { 'opencode-no-model' }
  Write-Run 'skipped-nowork' 3 $cause " dur=${dur}s models_tried=$attempts"
  Write-Result 'skipped-nowork' 3 $cause '' 0 0 $dur
  Say "no model completed the run ($cause); the lane waits for the next trigger"
  exit 3
}
finally {
  if ($held -and (Test-Path -LiteralPath $lock)) { Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue }
}
