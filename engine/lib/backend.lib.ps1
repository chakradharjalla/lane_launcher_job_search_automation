#Requires -Version 7.0
# backend.lib.ps1: which model backend a scheduled lane trigger uses. Dot-sourced by the launcher and by engine/backend.ps1.
# Only functions and constants: loading it has no side effects, so the tests can load it.
#
# $JOBPILOT_HOME/state/lane-backend.txt (absent = free; read at every trigger, so a flip needs no scheduled-task change):
#   backend=free | max | gateway      anything else, or a missing file, means free (a typo never moves a lane to a paid backend)
#   fallback=max | free | none        the OTHER backend the launcher tries once, in the same trigger, when the primary refuses to start or fails before doing any work (default none)
#   fallback_pii=allow                OFF unless this line is present. Without it fallback=max NEVER takes a personal-data lane (cause fallback-refused-pii): the Claude backend would carry the owner's
#                                     résumé and answers to a cloud model. Only this explicit line lifts that; backend=max for a lane is a different, deliberate choice and is not touched.
#   opencode_lanes=a,b                lanes that run on the OpenCode pool whatever the mode or the plan's state
#   pii_lanes=a,b                     lanes ADDED to the default personal-data list (apply-run, tailor, verify, followup, interview-prep, review). The default cannot be shortened:
#                                     an empty line, or a line that omits a default lane, leaves the default as it is. A personal-data lane runs on LOCAL models only.
#   max_models=opus,sonnet            the Claude model chain for backend max, in order (aliases only; empty = let the CLI choose, no --model)
#   max_rotate=true|false             max: start each trigger at the next alias of max_models (default false)
#   max_full_pct=97                   gateway: the plan counts as full when its 5-hour or 7-day window is at or above this percent
#   gateway_daily_usd=0               ceiling for today's gateway runs (usd_equiv). 0 = no spend allowed, so the gateway is OFF until the owner sets a number
# free    = the OpenCode pool and local (Ollama) models. For people without a Claude subscription. Nothing is billed: the zero-cost tripwire stands the backend down on any cost.
# max     = Claude Code on the owner's plan (`claude -p`). Supported and documented, no longer the default.
# gateway = max until a window reaches max_full_pct, then an optional paid, Claude-only gateway with a spend-limited key. Off by default.
# Unknown window data (no poll, a stale poll, a missing field) never moves a lane to another backend, and never to a paid one. The fallback is driven by a concrete
# refusal and by the owner's own fallback= line, never by that data; a KNOWN full plan only stops a pointless fallback to max.
# Kill switch: state/opencode-off.txt stops the free backend (Test-OpencodeOff).
# claude --help on this install lists --model <model> and --fallback-model <model> (checked 2026-12-04). This engine passes --model only, from max_models, and keeps its own
# per-model cooldown (state/claude-cooldowns.json) as the source of truth; --fallback-model may complement it in the owner's own settings but is never passed here.

function Get-BackendHome { if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' } }
function Get-BackendStateDir { Join-Path (Get-BackendHome) 'state' }
function Get-BackendFile { Join-Path (Get-BackendStateDir) 'lane-backend.txt' }   # read from the environment at call time, not at load time

$BackendLibDir     = $PSScriptRoot
$GatewayUrl        = 'http://127.0.0.1:20128'   # example loopback gateway; the real URL lives in the gateway settings file
$DefaultGatewayDailyUsd = 0                          # 0 = the gateway may not spend anything
$MaxFullPct        = 97                         # leaves room for the run that is already in flight when the poll was taken
$LaneNames         = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')
$DefaultPiiLanes   = @('apply-run', 'tailor', 'verify', 'followup', 'interview-prep', 'review')   # the lanes that read the owner's personal data; the owner can only ADD to this list, never shorten it
$OpencodePoolFile  = Join-Path $BackendLibDir '../opencode/models.txt'
$OpencodeTermsFile = Join-Path $BackendLibDir '../opencode/models.terms.md'
$OpencodeCatalogFile = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/opencode/models.json'   # OpenCode's own copy of the models.dev catalog (prices per model)
# ---- model source classes (v4 Part L1). The class comes from the id alone; an id that fits no class is rejected: its free tier cannot be verified.
# The patterns are written so that the same text is valid in .NET and in bash ERE (opencode-session.sh carries them too; a test compares the two files).
#   opencode-free   the OpenCode free pool: <name>-free on either provider, plus the one unmarked free model. A bare -contributor suffix is NOT enough: some of those are priced.
#   openrouter-free openrouter/<id>:free
#   ollama-cloud    ollama/<name>:cloud or <name>:<size>-cloud. Prompts leave the machine.
#   local           any other ollama/<name>[:<tag>]. Zero cost, nothing leaves the machine.
# shortcut: the name rule plus the catalog price for the cloud classes; the zero-cost tripwire in the adapter is the backstop.
$OpencodeFreeId = '^(opencode/[a-z0-9][a-z0-9.-]*-free|opencode-go/[a-z0-9][a-z0-9.-]*-free|opencode/big-pickle)$'
$OpenrouterFreeId = '^openrouter/[a-z0-9][a-z0-9._-]*(/[a-z0-9][a-z0-9._-]*)+:free$'
$OllamaCloudId = '^ollama/[a-z0-9][a-z0-9._-]*:([a-z0-9._-]*-)?cloud$'
$OllamaLocalId = '^ollama/[a-z0-9][a-z0-9._-]*(:[a-z0-9._-]+)?$'
$ModelClassOrder = [ordered]@{ 'opencode-free' = $OpencodeFreeId; 'openrouter-free' = $OpenrouterFreeId; 'ollama-cloud' = $OllamaCloudId; 'local' = $OllamaLocalId }   # first match wins; cloud is tested before local
# Lane policy (v4 L2), ONE place. Classes in the order a lane tries them. A lane in pii_lanes (the default list above plus the owner's additions), an unknown lane and no lane at all are local only.
# discover keeps the non-personal classes: the discover LANE is only the optional browser-read sources (the ATS API search is code, no model).
$CloudOkClasses = @('opencode-free', 'openrouter-free', 'ollama-cloud', 'local')
$LaneClassPolicy = @{
  'discover' = $CloudOkClasses; 'score' = $CloudOkClasses
  'tailor' = @('local'); 'apply-run' = @('local'); 'verify' = @('local'); 'followup' = @('local'); 'interview-prep' = @('local'); 'review' = @('local')
}
# Cooldown after a failed model, per class (seconds). A provider retryAfter below the minimum is not trusted; the longest cooldown is 24 hours.
$ClassCooldownSeconds = @{ 'opencode-free' = 3600; 'openrouter-free' = 3600; 'ollama-cloud' = 3600; 'local' = 300 }
$CooldownMinSeconds = 60; $CooldownMaxSeconds = 86400
# A refusal or pre-work failure with one of these causes may fall back to the other backend (once, same trigger). Nothing that happened after tool use, a timeout,
# an output-cap stop or the cost tripwire is here, and neither is opencode-pii-local (the personal-data rule stops the lane) or opencode-verify-same-model.
$FallbackCauses = @('opencode-free-limit', 'opencode-pool-cooling', 'opencode-no-model', 'opencode-off', 'opencode-missing', 'opencode-down', 'max-limit', 'auth-failed', 'auth-down', 'claude-missing')
$ClaudeAliasRe = '^[a-z0-9][a-z0-9.\-\[\]]{0,40}$'   # a model alias for claude --model; anything else is rejected and never reaches a command line

function Test-OpencodeOff([string]$StateDir = (Get-BackendStateDir)) { Test-Path -LiteralPath (Join-Path $StateDir 'opencode-off.txt') }

# ---- F7: a Windows .cmd/.bat shim runs its arguments through cmd.exe, so & | < > ^ % ! ( ) a quote or a line break in an argument (a prompt, a model name, a session id) would be
# read as a command, not as text. Resolve-LaneCommand picks the real executable: the first startable hit on PATH; for an npm shim, the .exe or .js it points at (run through node, no cmd.exe);
# only when neither exists is the shim kept (Shim = $true) and Get-CmdShimRefusal then refuses any argument list that holds a metacharacter. Quoting cannot fix this: `%` expands inside quotes.
function Test-CmdMetaArg([string]$Arg) { $Arg -match '[&|<>^%!()"\r\n]' }
function Test-CmdShimPath([string]$Path) { [bool]$Path -and ($Path -match '(?i)\.(cmd|bat)$') }
function Resolve-LaneCommand([string]$Name) {
  $r = [pscustomobject]@{ Found = $false; Path = ''; Prefix = [string[]]@(); Shim = $false; Via = '' }
  # PATH order decides (the first hit wins, as before); on Windows only a file CreateProcess can start counts: an npm install also leaves an extensionless sh script beside the .cmd shim
  $apps = @(Get-Command $Name -CommandType Application -All -ErrorAction SilentlyContinue | Where-Object { -not $IsWindows -or $_.Source -match '(?i)\.(exe|com|cmd|bat)$' })
  if (-not $apps.Count) { return $r }
  $r.Found = $true; $r.Path = $apps[0].Source
  if (-not (Test-CmdShimPath $r.Path)) { return $r }
  $shim = $r.Path; $r.Shim = $true
  try { $txt = [IO.File]::ReadAllText($shim) } catch { $txt = '' }
  $m = [regex]::Match($txt, '%dp0%\\(?<rel>node_modules\\[^"\r\n%]+\.(?:js|mjs|cjs|exe))"')   # npm's cmd-shim: "%_prog%" "%dp0%\node_modules\<pkg>\<file>" %*
  if ($m.Success) {
    $target = Join-Path (Split-Path -Parent $shim) $m.Groups['rel'].Value
    if (Test-Path -LiteralPath $target -PathType Leaf) {
      if ($target -match '(?i)\.exe$') { $r.Path = $target; $r.Shim = $false; $r.Via = 'exe' }
      else {
        $node = Get-Command node -CommandType Application -All -ErrorAction SilentlyContinue | Where-Object { -not (Test-CmdShimPath $_.Source) } | Select-Object -First 1
        if ($node) { $r.Path = $node.Source; $r.Prefix = [string[]]@($target); $r.Shim = $false; $r.Via = 'node' }
      }
    }
  }
  $r
}
# '' = fine. Else one sentence naming the first bad argument by position only (an argument may be a prompt: its text is never echoed).
function Get-CmdShimRefusal($Cmd, [string[]]$ArgList) {
  if (-not $Cmd.Shim) { return '' }
  for ($i = 0; $i -lt @($ArgList).Count; $i++) { if (Test-CmdMetaArg $ArgList[$i]) { return "only the Windows shim $($Cmd.Path) can start it, and argument $($i + 1) holds a cmd.exe metacharacter (& | < > ^ % ! ( ) or a quote): cmd would run it as a command" } }
  ''
}

# The owner may only ADD personal-data lanes: the result is the default list followed by the extras, in order, without duplicates.
function Get-PiiLaneSet([string[]]$Extra = @()) { [string[]]@(@($DefaultPiiLanes) + @($Extra | Where-Object { $_ -in $LaneNames }) | Select-Object -Unique) }

function Get-BackendSetting([string]$Path = (Get-BackendFile)) {
  $s = [pscustomobject]@{ Mode = 'free'; GatewayDailyUsd = [double]$DefaultGatewayDailyUsd; FullPct = [double]$MaxFullPct; OpencodeLanes = [string[]]@(); PiiLanes = (Get-PiiLaneSet)
    Fallback = 'none'; FallbackPii = $false; MaxModels = [string[]]@(); MaxModelsRejected = [string[]]@(); MaxRotate = $false }
  if (Test-Path -LiteralPath $Path) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $names = { param($v) [string[]]@($v.ToLowerInvariant() -split '[\s,]+' | Where-Object { $_ -in $LaneNames } | Select-Object -Unique) }
    foreach ($l in @(Get-Content -LiteralPath $Path)) {
      if ($l -match '^\s*backend\s*=\s*(\w+)\s*$') { $s.Mode = if ($Matches[1] -in 'gateway', 'max') { $Matches[1].ToLowerInvariant() } else { 'free' } }
      elseif ($l -match '^\s*fallback\s*=\s*(\w+)\s*$') { $s.Fallback = if ($Matches[1] -in 'max', 'free') { $Matches[1].ToLowerInvariant() } else { 'none' } }
      elseif ($l -match '^\s*fallback_pii\s*=\s*(\w+)\s*$') { $s.FallbackPii = ($Matches[1].ToLowerInvariant() -eq 'allow') }
      elseif ($l -match '^\s*opencode_lanes\s*=(.*)$') { $s.OpencodeLanes = @(& $names $Matches[1]) }
      elseif ($l -match '^\s*pii_lanes\s*=(.*)$') { $s.PiiLanes = (Get-PiiLaneSet @(& $names $Matches[1])) }
      elseif ($l -match '^\s*max_models\s*=(.*)$') {
        $all = @($Matches[1] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $s.MaxModels = [string[]]@($all | Where-Object { $_ -cmatch $ClaudeAliasRe } | Select-Object -Unique); $s.MaxModelsRejected = [string[]]@($all | Where-Object { $_ -cnotmatch $ClaudeAliasRe })
      }
      elseif ($l -match '^\s*max_rotate\s*=\s*(\w*)\s*$') { $s.MaxRotate = ($Matches[1] -eq 'true') }
      elseif ($l -match '^\s*gateway_daily_usd\s*=\s*(\d+(\.\d+)?)\s*$') { $s.GatewayDailyUsd = [double]::Parse($Matches[1], $inv) }
      elseif ($l -match '^\s*max_full_pct\s*=\s*(\d+(\.\d+)?)\s*$') { $s.FullPct = [double]::Parse($Matches[1], $inv) }
    }
  }
  $s
}

# The plan's usage windows, as Headroom's /subscription-window serves them. $null = unknown: no poll, a field missing, or a poll older than 20 minutes.
function ConvertTo-MaxWindow([string]$Json) {
  try {
    $l = ($Json | ConvertFrom-Json).latest
    $at = [regex]::Match($Json, '"latest"\s*:\s*\{.*?"polled_at"\s*:\s*"([^"]+)"', 'Singleline').Groups[1].Value
    if (([datetimeoffset]::UtcNow - [datetimeoffset]::Parse($at, [Globalization.CultureInfo]::InvariantCulture)) -gt [timespan]::FromMinutes(20)) { return $null }
    # resets_at is read from the raw text: ConvertFrom-Json turns the ISO string into a DateTime and drops the Z
    $resets = { param($k) [regex]::Match($Json, '"' + $k + '"\s*:\s*\{[^}]*?"resets_at"\s*:\s*"([^"]+)"').Groups[1].Value }
    [pscustomobject]@{
      FiveHour = [double]$l.five_hour.utilization_pct; SevenDay = [double]$l.seven_day.utilization_pct
      FiveHourResets = (& $resets 'five_hour'); SevenDayResets = (& $resets 'seven_day')
    }
  } catch { $null }
}
# OPTIONAL. The window poll needs the Headroom proxy, which most owners do not run, so the default provider answers "unknown" and nothing leaves the machine.
# To opt in:  $script:MaxWindowProvider = { Get-HeadroomMaxWindow }   (loopback only; a failure is "unknown").
$script:MaxWindowProvider = { $null }
function Get-HeadroomMaxWindow([int]$Port = 8787) {
  try { ConvertTo-MaxWindow ((Invoke-WebRequest "http://127.0.0.1:$Port/subscription-window" -TimeoutSec 5 -UseBasicParsing).Content) } catch { $null }
}
function Get-MaxWindow([scriptblock]$Provider = $script:MaxWindowProvider) { try { & $Provider } catch { $null } }

# free = the pool and local models, whatever the plan's window says. max = the plan. gateway = the plan until a KNOWN full window (unknown never moves it).
function Select-LaneBackend([string]$Mode, $Window, [double]$FullPct, [string]$Lane = '', [string[]]$OpencodeLanes = @()) {
  if ($Mode -eq 'free') { return 'opencode' }
  if ($Lane -and ($OpencodeLanes -contains $Lane)) { return 'opencode' }   # a lane the owner listed, whatever the plan's state or the mode
  if ($Mode -eq 'gateway' -and $Window -and ($Window.FiveHour -ge $FullPct -or $Window.SevenDay -ge $FullPct)) { return 'gateway' }
  'max'
}

# The other backend a refused or pre-work-failed lane may try once: 'opencode' | 'max' | '' (none). The gateway never takes part, and a backend never falls back to itself.
function Get-FallbackBackend([string]$Primary, [string]$Fallback) {
  $target = switch ($Fallback) { 'max' { 'max' } 'free' { 'opencode' } default { '' } }
  if ($target -and $target -ne $Primary -and $Primary -in 'opencode', 'max') { $target } else { '' }
}
function Test-FallbackCause([string]$Cause) { [bool]$Cause -and ($FallbackCauses -contains $Cause) }
# F13: would this fallback carry a personal-data lane to the Claude backend without the owner's explicit fallback_pii=allow? True = refuse it and log fallback-refused-pii.
# Only a fallback that would otherwise happen counts: a cause that is no fallback cause, or no fallback target, is not a refusal of anything.
function Test-FallbackPiiRefused([string]$Primary, [string]$Cause, [string]$Lane, $Setting) {
  (Test-FallbackCause $Cause) -and ((Get-FallbackBackend $Primary $Setting.Fallback) -eq 'max') -and (@($Setting.PiiLanes) -contains $Lane) -and -not $Setting.FallbackPii
}

# The gateway may spend only under an explicit, positive daily ceiling.
function Test-GatewayAllowed($Setting, [double]$SpentTodayUsd) { ($Setting.GatewayDailyUsd -gt 0) -and ($SpentTodayUsd -lt $Setting.GatewayDailyUsd) }

# ---- model pool
# The owner's model pool, one provider/model per line, `#` comments, in order of preference. The class of an id comes from the id alone (Get-ModelClass); an id that fits no class
# is returned in Rejected with the reason. A missing pool file is an EMPTY pool, never an open one. With a catalog path, a cloud id the catalog prices above zero is rejected even when its name
# says free; a cloud id the catalog does not list stays usable and is named in Unpriced; a catalog that exists but cannot be read rejects every cloud id (a could-not-check blocks).
# Local ids have no catalog entry and need none: they cost nothing and nothing leaves the machine.
function Get-ModelClass([string]$Id) {
  foreach ($c in $ModelClassOrder.Keys) { if ($Id -cmatch $ModelClassOrder[$c]) { return $c } }
  ''
}

function Get-OpencodePool([string]$Path = $OpencodePoolFile, [string]$CatalogPath = '') {
  $usable = [Collections.Generic.List[string]]::new(); $rejected = [Collections.Generic.List[object]]::new(); $unpriced = [Collections.Generic.List[string]]::new(); $classes = @{}
  $cat = $null; $catBroken = $false
  if ($CatalogPath -and (Test-Path -LiteralPath $CatalogPath)) { try { $cat = Get-Content -Raw -LiteralPath $CatalogPath | ConvertFrom-Json -ErrorAction Stop } catch { $catBroken = $true } }
  $num = { param($o, $k) if ($o -and $o.PSObject.Properties[$k]) { [double]$o.$k } else { 0.0 } }
  if (Test-Path -LiteralPath $Path) {
    foreach ($raw in @(Get-Content -LiteralPath $Path)) {
      $l = $raw.Trim()
      if (-not $l -or $l.StartsWith('#')) { continue }
      $class = Get-ModelClass $l
      if (-not $class) { $rejected.Add([pscustomobject]@{ Id = $l; Why = 'free tier cannot be verified from the id' }); continue }
      if ($class -ne 'local') {
        if ($catBroken) { $rejected.Add([pscustomobject]@{ Id = $l; Why = 'the price catalog exists but cannot be read, so no price is checked' }); continue }
        $mod = $null
        if ($cat) {
          $prov, $name = $l -split '/', 2
          if ($cat.PSObject.Properties[$prov] -and $cat.$prov.PSObject.Properties['models'] -and $cat.$prov.models.PSObject.Properties[$name]) { $mod = $cat.$prov.models.$name }
          if ($mod -and $mod.PSObject.Properties['cost'] -and $mod.cost) {
            $in = & $num $mod.cost 'input'; $out = & $num $mod.cost 'output'
            if ($in -gt 0 -or $out -gt 0) { $rejected.Add([pscustomobject]@{ Id = $l; Why = "catalog price above 0 (input $in, output $out): not free" }); continue }
          }
        }
      }
      if (-not $usable.Contains($l)) {
        $usable.Add($l); $classes[$l] = $class
        if ($class -ne 'local' -and $cat -and (-not $mod -or -not $mod.PSObject.Properties['cost'])) { $unpriced.Add($l) }   # the catalog says nothing about its price
      }
    }
  }
  [pscustomobject]@{ Usable = [string[]]$usable.ToArray(); Rejected = $rejected.ToArray(); Unpriced = [string[]]$unpriced.ToArray(); Classes = $classes }
}

# The owner's RECORD of what a cloud provider's data terms say (models.terms.md). It is documentation for the cloud classes and nothing more: no verdict here opens a
# personal-data lane to a cloud model (Part L: free cloud models see only de-identified text). True only for a table row for this exact id whose verdict cell is exactly OK.
# Expected row: | model id | provider | terms link | date read | retention/training | verdict |
function Test-ModelTermsOk([string]$ModelId, [string]$TermsPath = $OpencodeTermsFile) {
  if (-not $ModelId -or -not (Test-Path -LiteralPath $TermsPath)) { return $false }
  $rows = @()
  try {
    foreach ($line in @(Get-Content -LiteralPath $TermsPath -ErrorAction Stop)) {
      if ($line -notmatch '^\s*\|') { continue }
      $c = @($line.Trim().Trim('|') -split '\|' | ForEach-Object { $_.Trim().Trim('`').Trim() })
      if ($c.Count -ge 2 -and $c[0] -ceq $ModelId) { $rows += , $c }
    }
  } catch { return $false }
  ($rows.Count -gt 0) -and (@($rows | Where-Object { $_[-1] -cne 'OK' }).Count -eq 0)
}

# The classes a lane may use, in the order it tries them. See $LaneClassPolicy: a personal-data lane, an unknown lane and no lane at all are local only.
function Get-LaneClassOrder([string]$Lane, [string[]]$PiiLanes = $DefaultPiiLanes) {
  if (-not $Lane -or ($PiiLanes -contains $Lane) -or -not $LaneClassPolicy.ContainsKey($Lane)) { return [string[]]@('local') }
  [string[]]@($LaneClassPolicy[$Lane])
}

# The models a lane may use, ordered: classes in the lane's policy order, file order inside a class. No terms file can widen it.
function Get-LaneModelPool([string]$Lane, [string[]]$Usable, [string[]]$PiiLanes = $DefaultPiiLanes) {
  $out = [Collections.Generic.List[string]]::new()
  foreach ($c in (Get-LaneClassOrder $Lane $PiiLanes)) { foreach ($m in @($Usable)) { if ((Get-ModelClass $m) -eq $c) { $out.Add($m) } } }
  [string[]]$out.ToArray()
}

# Why a lane has no candidate: '' when it has one, opencode-pii-local when models exist but none is of a class the lane may use (a personal-data lane with only cloud models), else opencode-no-model.
function Get-LaneRefusalCause([string]$Lane, [string[]]$Usable, [string[]]$PiiLanes = $DefaultPiiLanes) {
  if (@(Get-LaneModelPool $Lane $Usable $PiiLanes).Count) { return '' }
  if (@(@($Usable) | Where-Object { $_ }).Count) { 'opencode-pii-local' } else { 'opencode-no-model' }
}

# Spreads load: inside each class (in the order they appear) the list starts at the cursor. The classes keep their order.
function Get-RotatedCandidates([string[]]$Ordered, [double]$Cursor) {
  $out = [Collections.Generic.List[string]]::new()
  $ordered = @(@($Ordered) | Where-Object { $_ })   # a null from an empty function result is no model
  foreach ($c in @($ordered | ForEach-Object { Get-ModelClass $_ } | Select-Object -Unique)) {
    $g = @($ordered | Where-Object { (Get-ModelClass $_) -eq $c })
    $o = [int]($Cursor % $g.Count)
    foreach ($m in @(if ($o) { $g[$o..($g.Count - 1)] + $g[0..($o - 1)] } else { $g })) { $out.Add($m) }
  }
  [string[]]$out.ToArray()
}

# How long a failed model stays out. The provider's retryAfter when it is at least the minimum, else the class default; an invalid cloud model is out for 6 hours.
function Get-CooldownSeconds([string]$Class, [double]$RetryAfterMs = 0, [switch]$BadModel) {
  $def = if ($ClassCooldownSeconds.ContainsKey($Class)) { $ClassCooldownSeconds[$Class] } else { 3600 }
  if ($BadModel -and $Class -ne 'local') { return 21600 }
  $secs = $RetryAfterMs / 1000
  if ($secs -ge $CooldownMinSeconds) { return [int][math]::Min($secs, $CooldownMaxSeconds) }
  $def
}

# state/opencode/cooldowns.json: model id -> {until (epoch s), why}, or a bare number. Per model; the adapter never writes a global one.
function Read-CooldownFile([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return @{} }
  try { $h = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable; if ($h -is [hashtable]) { $h } else { @{} } } catch { @{} }
}
function Get-CoolUntil($Cools, [string]$Key) {
  if (-not $Cools.ContainsKey($Key)) { return [double]0 }
  $v = $Cools[$Key]
  if ($v -is [double] -or $v -is [int] -or $v -is [long]) { return [double]$v }
  if ($v -is [hashtable] -and $v.ContainsKey('until')) { return [double]$v['until'] }
  [double]0
}

# The first pool model that is not cooling down; $null when every one is (the lane then waits). $Cooldowns maps a model id to the time its cooldown ends.
function Select-OpencodeModel([string[]]$Pool, [hashtable]$Cooldowns = @{}, [datetimeoffset]$Now = [datetimeoffset]::Now) {
  foreach ($m in @($Pool)) { if (-not $Cooldowns.ContainsKey($m) -or $Cooldowns[$m] -le $Now) { return $m } }
  $null
}

# ---- the Claude model chain (backend max)
# A `claude -p` result that says the model hit a limit: 'usage limit', 'rate limit', 'overloaded', '429' or 'resets'. A reset time like "resets 12:10pm" gives the cooldown
# (the next such clock time, local); without one it is 30 minutes. The caller must also know the run was an error with no tool use before it acts on Hit.
function Get-ClaudeLimitInfo([string]$Text, [datetime]$Now = [datetime]::Now) {
  $hit = [bool]$Text -and ($Text -match '(?i)usage limit|rate limit|overloaded|\b429\b|\bresets\b')
  $secs = 1800
  if ($hit -and $Text -match '(?i)\bresets\s+(?:at\s+)?(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*([ap])\.?m\b') {
    $h = [int]$Matches[1] % 12 + $(if ($Matches[3] -ieq 'p') { 12 } else { 0 }); $m = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
    $at = $Now.Date.AddHours($h).AddMinutes($m); if ($at -le $Now) { $at = $at.AddDays(1) }
    $secs = [int][math]::Max($CooldownMinSeconds, [math]::Round(($at - $Now).TotalSeconds))
  }
  [pscustomobject]@{ Hit = $hit; Seconds = $secs }
}
# state/claude-cooldowns.json: { cursor, until: { alias: epoch seconds } }. A missing or broken file reads as empty.
function Read-ClaudeState([string]$Path) {
  $st = @{ cursor = [double]0; until = @{} }
  if (Test-Path -LiteralPath $Path) {
    try { $j = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable; if ($j.cursor) { $st.cursor = [double]$j.cursor }; if ($j.until -is [hashtable]) { $st.until = $j.until } } catch { }
  }
  $st
}
function Save-ClaudeState([string]$Path, $State) {
  try {
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
    [IO.File]::WriteAllText($Path, ($State | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
  } catch { }
}
# The aliases to try, in order: the owner's order (rotated to the cursor with max_rotate), without the ones that are cooling. Empty list = no alias configured or all cooling.
function Get-ClaudeModelOrder([string[]]$Aliases, [bool]$Rotate, $State, [double]$NowEpoch) {
  $a = @($Aliases | Where-Object { $_ })
  if (-not $a.Count) { return [string[]]@() }
  if ($Rotate) { $o = [int]($State.cursor % $a.Count); if ($o) { $a = @($a[$o..($a.Count - 1)]) + @($a[0..($o - 1)]) } }
  [string[]]@($a | Where-Object { -not $State.until.ContainsKey($_) -or [double]$State.until[$_] -le $NowEpoch })
}

# ---- optional paid gateway
# The lane's flags carry one --settings. A gateway run swaps it for the gateway copy and, when the gateway needs a model alias, names it.
function ConvertTo-GatewayFlags([string[]]$Flags, [string]$GatewaySettings, [string]$Model = '') {
  $i = [array]::IndexOf($Flags, '--settings')
  if ($i -lt 0 -or $i + 1 -ge $Flags.Count) { throw 'no --settings flag to replace in the lane flags' }
  $tail = if ($i + 2 -lt $Flags.Count) { @($Flags[($i + 2)..($Flags.Count - 1)]) } else { @() }
  [string[]](@($Flags[0..$i]) + @($GatewaySettings) + $(if ($Model) { @('--model', $Model) } else { @() }) + $tail)
}

# No secret goes in this file: the key reaches claude through ANTHROPIC_AUTH_TOKEN, set in the child's environment by the launcher.
# A --settings env beats the user and project settings, so a proxy URL in the owner's own settings loses.
function New-GatewaySettings([string]$BaseFile, [string]$OutFile, [string]$Url = $GatewayUrl) {
  $s = Get-Content -Raw -LiteralPath $BaseFile | ConvertFrom-Json
  $s | Add-Member -Force -NotePropertyName env -NotePropertyValue ([pscustomobject][ordered]@{ ANTHROPIC_BASE_URL = $Url })
  [IO.File]::WriteAllText($OutFile, ($s | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
}

# Today's usd_equiv from `ran` lines tagged backend=gateway in run.log.
function Get-GatewaySpendTodayUsd([string]$LogPath = (Join-Path (Get-BackendHome) 'logs/run.log')) {
  if (-not (Test-Path -LiteralPath $LogPath)) { return 0.0 }
  $d = Get-Date -Format 'yyyy-MM-dd'; $sum = 0.0
  foreach ($m in @(Select-String -LiteralPath $LogPath -Pattern "^$d.* status=ran\b.* usd_equiv=([0-9.]+).* backend=gateway\b")) { $sum += [double]::Parse($m.Matches[0].Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) }
  $sum
}

# ---- skip causes
# The adapter writes a cause that already starts with 'opencode-' (opencode-free-limit, opencode-model-limit, ...). The launcher must not prefix it again
# (cause=opencode-opencode-free-limit breaks a grep by cause). Normalise both shapes here.
function Get-OpencodeSkipCause($LastResult) {
  $raw = ''
  if ($null -ne $LastResult) {
    $p = $LastResult.PSObject.Properties['cause']
    if ($p -and $p.Value) { $raw = "$($p.Value)".Trim() }
  }
  if (-not $raw) { $raw = 'no-model' }
  if ($raw -like 'opencode-*') { return $raw }
  "opencode-$raw"
}

# One sentence per cause, naming who acts (owner, rig or nobody) and the next step. A cause that falls to the generic line tells the owner nothing.
function Get-OpencodeSkipHint([string]$Cause) {
  switch ($Cause) {
    'opencode-free-limit'   { return 'Every model this lane may use is out of quota: the adapter tried each one and logged the reset. Nothing is broken; it resumes after the reset, or set fallback=max in lane-backend.txt to let the Claude plan take the trigger.' }
    'opencode-no-model'     { return 'No model in the OpenCode pool is usable: check engine/opencode/models.txt and the price catalog with backend.ps1 status.' }
    'opencode-pool-cooling' { return 'Every model this lane may use is cooling down after its own limit; the lane waits for the next provider reset. Nothing to fix or edit: it resumes by itself.' }
    'opencode-model-limit'  { return 'The current model hit its own limit; the adapter cools it and tries the next candidate in the same trigger. If every candidate is cooling, the next line says pool-cooling: then just wait for the reset.' }
    'opencode-off'          { return 'The kill switch state/opencode-off.txt exists, so the adapter started nothing. Owner action: delete that file to resume; nothing else is broken.' }
    'opencode-down'         { return 'Every model this run tried was unreachable (connection refused, DNS or network error before any tool ran), so nothing was done. Rig action: start what the model id names (for a local model, `ollama serve`) or check the network; the lane waits for the next trigger.' }
    'fallback-refused-pii'  { return 'The primary backend refused this run before work and fallback=max would have moved it, but this lane carries personal data and fallback_pii=allow is not set in state/lane-backend.txt, so nothing started on Claude. The line''s primary= says why the primary refused. Owner action: fix that (a local model for a personal-data lane), or add fallback_pii=allow to accept the Claude plan for these lanes.' }
    'opencode-cmd-shim-metachar' { return 'opencode is only reachable as a Windows .cmd/.bat shim, and an argument holds a cmd.exe metacharacter (& | < > ^ % ! ( ) or a quote), which cmd would run as a command. Nothing started. Rig action: install the native opencode.exe, or use a model/session name without those characters.' }
    'cmd-shim-metachar'     { return 'claude is only reachable as a Windows .cmd/.bat shim, and its argument list holds a cmd.exe metacharacter, which cmd would run as a command. Nothing started. Rig action: install the native claude.exe (or keep the npm package so the launcher can run its cli.js through node).' }
    'opencode-usage'        { return 'The adapter was started with a wrong or missing argument (the run line and last-result say which). Rig action: fix the call; no model started.' }
    'opencode-pii-local'    { return 'This lane carries personal data, so it runs on a LOCAL model only, and none is configured, so nothing started. Owner action: install Ollama (ollama.com), pull a model that handles tool calls and add its ollama/<name> id to engine/opencode/models.txt, or run the lane on max. A terms record never opens a cloud model to this lane.' }
    'opencode-verify-same-model' { return 'verify must use a different local model than apply-run, and the only local model is the one apply-run last used, so nothing started. Owner action: pull a second local model and add it to engine/opencode/models.txt, or run verify on max.' }
    'opencode-nobrief'      { return 'The adapter could not read the lane''s brief (or none exists). Check briefs/<lane>.md; the lane cannot act without one.' }
    'opencode-missing'      { return 'The ''opencode'' binary was not found on PATH for this run. Rig action: check the OpenCode install and PATH; the lane did not start.' }
    'opencode-fence-unreadable' { return 'The lane fence could not be built (fence.lib.ps1 did not load or the lane name is unknown), so the adapter refused to start with a short permission map (fail closed). Rig action: run tests/fence.test.ps1.' }
    'opencode-output-cap'   { return 'The run was stopped by the output cap and its partial output was kept. The lane did some work: read the run directory before re-running.' }
    'opencode-timeout'      { return 'The session hit its time limit and was stopped; partial output is in the run directory. The next trigger resumes the same session, so no action unless this repeats.' }
    'opencode-cost'         { return 'The run recorded a non-zero cost on a supposedly free model, so the tripwire stood the backend down. Owner action: read the run line''s usd_equiv and backend.ps1 status before resuming; this is a free-pool invariant breach.' }
    'opencode-start-failed' { return 'The opencode process could not be started (the run line carries err=). Rig action: read that error; the lane did not run.' }
    'opencode-error'        { return 'The session ran but ended in an adapter error (the run line carries type=/exit=). Read the run directory''s stream file; the next trigger resumes the session.' }
  }
  'The lane runs on the OpenCode pool and local models (state/lane-backend.txt); the cause names why the adapter refused this trigger.'
}
