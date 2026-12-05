#Requires -Version 7.0
# backend.ps1: choose which model backend the scheduled lanes use, or show the choice. It only rewrites state/lane-backend.txt; the launcher
# reads that file at every trigger, so nothing restarts and no scheduled task changes.
#   backend.ps1 free      the OpenCode pool and local (Ollama) models. The default; no Claude subscription needed.
#   backend.ps1 max       the owner's Claude plan (claude -p)
#   backend.ps1 gateway   the plan first; the optional paid gateway while a window is full AND gateway_daily_usd is above 0
#   backend.ps1 status    per lane: primary backend, fallback, the ordered candidate models with class and cooldown, the personal-data verdict. -Lane <name> filters. Offline: no network, no claude or opencode needed.
# -GatewayDailyUsd N, -FullPct N, -OpencodeLanes a,b (or none), -PiiLanes a,b (ADDS lanes to the default list; none changes nothing), -Fallback max|free|none,
# -MaxModels opus,sonnet (or none), -MaxRotate true|false are kept until changed. An unknown lane name or an unsafe model alias is refused and nothing is written.
param(
  [Parameter(Position = 0)][ValidateSet('free', 'max', 'gateway', 'status')][string]$Mode = 'status',
  [double]$GatewayDailyUsd, [double]$FullPct, [string]$Path, [string]$StateDir, [switch]$NoStatus,
  [string]$OpencodeLanes, [string]$PiiLanes, [string]$PoolPath, [string]$CatalogPath, [string]$TermsPath,
  [ValidateSet('max', 'free', 'none')][string]$Fallback, [string]$MaxModels, [ValidateSet('true', 'false')][string]$MaxRotate,
  [ValidateScript({ $_ -in @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review') })][string]$Lane
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/auth.lib.ps1')      # the gateway stand-down marker (Get-AuthDown, Clear-AuthDown)
. (Join-Path $PSScriptRoot 'lib/backend.lib.ps1')
if (-not $Path) { $Path = Get-BackendFile }
if (-not $StateDir) { $StateDir = Get-BackendStateDir }
if (-not $PoolPath) { $PoolPath = $OpencodePoolFile }
if (-not $TermsPath) { $TermsPath = $OpencodeTermsFile }
if (-not $PSBoundParameters.ContainsKey('CatalogPath')) { $CatalogPath = $OpencodeCatalogFile }

function Read-LaneList([string]$Text, [string]$What) {
  $req = @($Text.ToLowerInvariant() -split '[\s,]+' | Where-Object { $_ })
  if ($req.Count -eq 1 -and $req[0] -eq 'none') { return @() }
  $unknown = @($req | Where-Object { $_ -notin $LaneNames })
  if ($unknown.Count) { throw "unknown lane name(s) for ${What}: $($unknown -join ', '). Use $($LaneNames -join ', ') or none. Nothing was written." }
  @($req | Select-Object -Unique)
}
function Read-AliasList([string]$Text) {
  $req = @($Text -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($req.Count -eq 1 -and $req[0] -eq 'none') { return @() }
  $bad = @($req | Where-Object { $_ -cnotmatch $ClaudeAliasRe })
  if ($bad.Count) { throw "unsafe or malformed model alias(es) for -MaxModels: $($bad -join ', '). An alias is lower-case letters, digits, dot, hyphen or [ ] (at most 41 characters). Nothing was written." }
  @($req | Select-Object -Unique)
}

$cur = Get-BackendSetting $Path
if ($Mode -ne 'status') {
  $usd = if ($PSBoundParameters.ContainsKey('GatewayDailyUsd')) { $GatewayDailyUsd } else { $cur.GatewayDailyUsd }
  $pct = if ($PSBoundParameters.ContainsKey('FullPct')) { $FullPct } else { $cur.FullPct }
  $oc = @(if ($PSBoundParameters.ContainsKey('OpencodeLanes')) { Read-LaneList $OpencodeLanes '-OpencodeLanes' } else { $cur.OpencodeLanes })
  $pii = @(Get-PiiLaneSet @(if ($PSBoundParameters.ContainsKey('PiiLanes')) { Read-LaneList $PiiLanes '-PiiLanes' } else { $cur.PiiLanes }))   # only ever adds to the default list
  $fb = if ($PSBoundParameters.ContainsKey('Fallback')) { $Fallback } else { $cur.Fallback }
  $mm = @(if ($PSBoundParameters.ContainsKey('MaxModels')) { Read-AliasList $MaxModels } else { $cur.MaxModels })
  $rot = if ($PSBoundParameters.ContainsKey('MaxRotate')) { $MaxRotate -eq 'true' } else { $cur.MaxRotate }
  $lines = @("backend=$Mode", "fallback=$fb", "gateway_daily_usd=$usd", "max_full_pct=$pct", "pii_lanes=$($pii -join ',')")   # always written: an explicit line, never a silent default
  if ($oc.Count) { $lines += "opencode_lanes=$($oc -join ',')" }
  if ($mm.Count) { $lines += "max_models=$($mm -join ',')" }
  if ($rot) { $lines += 'max_rotate=true' }
  $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
  [IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
  Clear-AuthDown $StateDir 'gateway-down.txt'   # choosing a mode lifts the gateway stand-down every time (a topped-up balance or a new key changes no file)
  $cur = Get-BackendSetting $Path
  "wrote $Path : backend=$($cur.Mode), fallback=$($cur.Fallback), gateway_daily_usd=$($cur.GatewayDailyUsd), max_full_pct=$($cur.FullPct), pii_lanes=$(@($cur.PiiLanes) -join ',')$(if (@($cur.OpencodeLanes).Count) { ', opencode_lanes=' + (@($cur.OpencodeLanes) -join ',') })$(if (@($cur.MaxModels).Count) { ', max_models=' + (@($cur.MaxModels) -join ',') }). The next trigger uses it."
}
if ($NoStatus) { return }

$local = { param($s) try { [datetimeoffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime().ToString('MM-dd HH:mm') } catch { '?' } }
$win = Get-MaxWindow
"setting         : $($cur.Mode)$(if (-not (Test-Path -LiteralPath $Path)) { ' (no file, so free)' }) | fallback $($cur.Fallback) | gateway ceiling $($cur.GatewayDailyUsd) usd_equiv a day$(if ($cur.GatewayDailyUsd -le 0) { ' (gateway OFF)' })"
if ($win) {
  "max plan        : 5-hour $($win.FiveHour)% (resets $(& $local $win.FiveHourResets)), 7-day $($win.SevenDay)% (resets $(& $local $win.SevenDayResets)), local time; counts as full at $($cur.FullPct)% (gateway mode only)"
} else {
  'max plan        : unknown (no window poll is configured, or the last poll is stale); unknown never moves a lane off its backend and never to a paid one'
}
"max models      : $(if (@($cur.MaxModels).Count) { @($cur.MaxModels) -join ', ' } else { '(none: the CLI chooses, no --model)' })$(if ($cur.MaxRotate) { ' (rotating)' })$(if (@($cur.MaxModelsRejected).Count) { ' | REJECTED aliases: ' + (@($cur.MaxModelsRejected) -join ', ') })"
"opencode lanes  : $(if (@($cur.OpencodeLanes).Count) { @($cur.OpencodeLanes) -join ', ' } else { 'none' })"
"personal-data lanes (local models only, never a cloud class): $(@($cur.PiiLanes) -join ', ')"
"kill switch     : $(if (Test-OpencodeOff $StateDir) { 'opencode-off.txt PRESENT: the OpenCode backend is stopped' } else { 'opencode-off.txt absent' })"
$pool = Get-OpencodePool $PoolPath $CatalogPath
"opencode pool   : $(@($pool.Usable).Count) usable, $(@($pool.Rejected).Count) rejected$(if (@($pool.Usable).Count) { ' (first: ' + $pool.Usable[0] + ')' })$(if (@($pool.Unpriced).Count) { ', ' + @($pool.Unpriced).Count + ' not in the price catalog' })"
foreach ($r in $pool.Rejected) { "  rejected      : $($r.Id) - $($r.Why)" }
foreach ($m in $pool.Usable) { "  model         : $m [$($pool.Classes[$m])]$(if ($pool.Classes[$m] -ne 'local') { ' terms record (documentation only): ' + $(if (Test-ModelTermsOk $m $TermsPath) { 'OK' } else { 'not recorded as OK' }) })" }
$dn = Get-AuthDown $StateDir 'gateway-down.txt'
if ($dn) { "gateway stand-down: since $($dn.At.ToLocalTime().ToString('MM-dd HH:mm')). Any mode choice above clears it, or delete state/gateway-down.txt" }
"gateway spend today: $([math]::Round((Get-GatewaySpendTodayUsd), 2)) of $($cur.GatewayDailyUsd) usd_equiv"

# per lane: what the next trigger would try. The cursor and the cooldowns are read from state/opencode, so the order is the one the adapter would use now.
$ocDir = Join-Path $StateDir 'opencode'
$cools = Read-CooldownFile (Join-Path $ocDir 'cooldowns.json')
$cursor = [double]0; try { $cursor = [double](Get-Content -Raw -LiteralPath (Join-Path $ocDir 'rotation.json') | ConvertFrom-Json).cursor } catch { }
$nowS = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
foreach ($l in @($LaneNames | Where-Object { -not $Lane -or $_ -eq $Lane })) {
  $primary = Select-LaneBackend $cur.Mode $win $cur.FullPct $l $cur.OpencodeLanes
  $fbTo = Get-FallbackBackend $primary $cur.Fallback
  $isPii = $cur.PiiLanes -contains $l
  $cand = @(Get-RotatedCandidates (Get-LaneModelPool $l @($pool.Usable) $cur.PiiLanes) $cursor)
  ""
  "lane $l"
  "  primary       : $primary$(if ($primary -eq 'opencode') { ' (free pool and local models)' } elseif ($primary -eq 'max') { ' (Claude plan)' })"
  "  fallback      : $(if ($fbTo) { "$($cur.Fallback) ($fbTo, once, only before any work)" } else { 'none' })"
  "  personal data : $(if ($isPii) { 'YES: local models only, no cloud class' } else { 'no: ' + ((Get-LaneClassOrder $l $cur.PiiLanes) -join ', ') })"
  if ($primary -eq 'opencode' -or $fbTo -eq 'opencode') {
    "  candidates    : $($cand.Count)$(if (-not $cand.Count) { ' (refused: ' + (Get-LaneRefusalCause $l @($pool.Usable) $cur.PiiLanes) + ')' })"
    $i = 0
    foreach ($m in $cand) {
      $i++; $left = (Get-CoolUntil $cools $m) - $nowS
      "    $i. $m [$(Get-ModelClass $m)] $(if ($left -gt 0) { "cooling $([int]$left)s" } else { 'ready' })"
    }
  }
  if ($primary -eq 'max' -or $fbTo -eq 'max') { "  claude models : $(if (@($cur.MaxModels).Count) { @($cur.MaxModels) -join ' > ' } else { '(the CLI chooses)' })" }
}
