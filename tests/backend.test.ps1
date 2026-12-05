#Requires -Version 7.0
# Tests for engine/lib/backend.lib.ps1 and engine/backend.ps1: the backend switch (free | max | gateway; the default is free), the model source classes and the lane policy
# (a personal-data lane is local only), rotation and cooldowns, the cross-backend fallback, the Claude model chain, the kill switch, the skip causes.
# Nothing here starts a model, a lane or a network call.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/auth.lib.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/backend.lib.ps1')
$tmp = New-TestScratch 'backend'
$savedHome = $env:JOBPILOT_HOME
$env:JOBPILOT_HOME = Join-Path $tmp 'home'
$w = { param($lines) $p = Join-Path $tmp ([guid]::NewGuid().ToString('N') + '.txt'); Set-Content -LiteralPath $p -Value $lines; $p }
$ok = @('opencode/deepseek-flash-free', 'opencode/glm-flash-free', 'opencode/big-pickle', 'opencode-go/iceman-free', 'opencode-go/beam-free')
# a bare -contributor suffix is NOT free: some of those are priced in the catalog
$bad = @('anthropic/claude-sonnet', 'openai/gpt-nano', 'deepseek/deepseek-flash', 'opencode/claude-sonnet', 'opencode/big-pickle-pro', 'opencode/gpt-5', 'opencode-go/kimi',
         'opencode-go/muse-spark-contributor', 'opencode-go/x-contributor', 'OpenCode/Foo-FREE', 'opencode/x-free --model anthropic/claude-opus', 'opencode/x-free;calc', 'opencode/../x-free', 'free', 'opencode/-free')
$cli = Join-Path $PSScriptRoot '../engine/backend.ps1'
try {
  # ---- Get-BackendSetting
  $s = Get-BackendSetting (Join-Path $tmp 'nope.txt')
  Check 'no switch file: free (the OpenCode pool and local models; no Claude plan is assumed)' { $s.Mode } 'free'
  Check 'no switch file: the gateway ceiling is 0 (gateway OFF)' { $s.GatewayDailyUsd } '0'
  Check 'no switch file: default full percentage' { $s.FullPct } $MaxFullPct
  Check 'no switch file: no opencode lanes' { @($s.OpencodeLanes).Count } '0'
  Check 'no switch file: personal-data lanes default to every lane that reads personal data, not to none' { @($s.PiiLanes) -join ',' } 'apply-run,tailor,verify,followup,interview-prep,review'
  Check 'no switch file: fallback none, no Claude model aliases, no rotation' { "$($s.Fallback) $(@($s.MaxModels).Count) $($s.MaxRotate)" } 'none 0 False'
  Check 'the default settings path is under the job home state folder' { Get-BackendFile } (Join-Path (Join-Path $env:JOBPILOT_HOME 'state') 'lane-backend.txt')
  Check 'backend=free' { (Get-BackendSetting (& $w 'backend=free')).Mode } 'free'
  Check 'backend=gateway' { (Get-BackendSetting (& $w 'backend=gateway')).Mode } 'gateway'
  Check 'backend=GATEWAY (case)' { (Get-BackendSetting (& $w 'backend=GATEWAY')).Mode } 'gateway'
  Check 'backend=max is the Claude plan (supported, no longer the default)' { (Get-BackendSetting (& $w 'backend=max')).Mode } 'max'
  Check 'the old gateway names are not modes any more (omni, auto): they fall to the default, never to a paid backend' { "$((Get-BackendSetting (& $w 'backend=omni')).Mode) $((Get-BackendSetting (& $w 'backend=auto')).Mode)" } 'free free'
  Check 'backend=banana is the default (free), never a paid backend' { (Get-BackendSetting (& $w 'backend=banana')).Mode } 'free'
  Check 'commented line is ignored' { (Get-BackendSetting (& $w '# backend=gateway')).Mode } 'free'
  Check 'empty file is free' { (Get-BackendSetting (& $w @(''))).Mode } 'free'
  Check 'last backend line wins, unknown value is free' { (Get-BackendSetting (& $w @('backend=gateway', 'backend=banana'))).Mode } 'free'
  $s = Get-BackendSetting (& $w @('backend=gateway', 'gateway_daily_usd=7.5', 'max_full_pct=90'))
  Check 'gateway_daily_usd read' { $s.GatewayDailyUsd } '7.5'
  Check 'max_full_pct read' { $s.FullPct } '90'
  Check 'bad gateway_daily_usd keeps the default (0)' { (Get-BackendSetting (& $w @('backend=gateway', 'gateway_daily_usd=abc'))).GatewayDailyUsd } '0'
  Check 'opencode_lanes=discover is read' { (Get-BackendSetting (& $w @('backend=max', 'opencode_lanes=discover'))).OpencodeLanes -join ',' } 'discover'
  Check 'opencode_lanes does not change the mode' { (Get-BackendSetting (& $w @('backend=max', 'opencode_lanes=discover'))).Mode } 'max'
  Check 'a list with spaces: discover, score' { (Get-BackendSetting (& $w 'opencode_lanes=discover, score')).OpencodeLanes -join ',' } 'discover,score'
  Check 'unknown lane names are ignored' { (Get-BackendSetting (& $w 'opencode_lanes=discover,banana,triage')).OpencodeLanes -join ',' } 'discover'
  Check 'opencode_lanes empty value: none' { @((Get-BackendSetting (& $w 'opencode_lanes=')).OpencodeLanes).Count } '0'
  Check 'commented opencode_lanes line is ignored' { @((Get-BackendSetting (& $w '# opencode_lanes=discover')).OpencodeLanes).Count } '0'
  Check 'last opencode_lanes line wins' { (Get-BackendSetting (& $w @('opencode_lanes=discover', 'opencode_lanes=score'))).OpencodeLanes -join ',' } 'score'
  $defPii = 'apply-run,tailor,verify,followup,interview-prep,review'
  Check 'pii_lanes can only ADD a lane: score joins the default list' { (Get-BackendSetting (& $w 'pii_lanes=score')).PiiLanes -join ',' } "$defPii,score"
  Check 'pii_lanes naming only default lanes leaves the default (nothing is removed)' { (Get-BackendSetting (& $w 'pii_lanes=apply-run,followup')).PiiLanes -join ',' } $defPii
  Check 'pii_lanes explicitly empty means the default, not none (an owner cannot remove a lane)' { (Get-BackendSetting (& $w 'pii_lanes=')).PiiLanes -join ',' } $defPii
  Check 'pii_lanes ignores unknown names' { (Get-BackendSetting (& $w 'pii_lanes=score,banana')).PiiLanes -join ',' } "$defPii,score"
  Check 'the last pii_lanes line wins, still on top of the default' { (Get-BackendSetting (& $w @('pii_lanes=score', 'pii_lanes=discover'))).PiiLanes -join ',' } "$defPii,discover"
  Check 'fallback=max, free and none are read; anything else is none' { (@('max', 'free', 'none', 'banana', 'gateway') | ForEach-Object { (Get-BackendSetting (& $w "fallback=$_")).Fallback }) -join ',' } 'max,free,none,none,none'
  Check 'max_models keeps valid aliases in order and drops anything else (never reaches a command line)' {
    $x = Get-BackendSetting (& $w 'max_models=opus, sonnet,claude-sonnet-4-5,sonnet[1m],Bad,--evil,a;b,$(x),x y,'); "$(@($x.MaxModels) -join '|') / $(@($x.MaxModelsRejected).Count)" } 'opus|sonnet|claude-sonnet-4-5|sonnet[1m] / 5'
  Check 'an alias longer than 41 characters is rejected, one of 41 passes' { $x = Get-BackendSetting (& $w ('max_models=' + ('a' * 41) + ',' + ('a' * 42))); "$(@($x.MaxModels).Count) $(@($x.MaxModelsRejected).Count)" } '1 1'
  Check 'max_rotate is true or false, default false' { (@('true', 'false', 'yes', '') | ForEach-Object { (Get-BackendSetting (& $w "max_rotate=$_")).MaxRotate }) -join ',' } 'True,False,False,False'

  # ---- ConvertTo-MaxWindow: unknown (null) when stale, partial or unreadable
  $win = { param($agoMin, $five, $seven)
    $t = [datetime]::UtcNow.AddMinutes(-$agoMin).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    '{"latest":{"five_hour":{"used":0,"utilization_pct":' + $five + ',"resets_at":"2026-11-04T01:09:59Z","seconds_to_reset":1.5},"seven_day":{"used":0,"utilization_pct":' + $seven + ',"resets_at":"2026-11-06T02:59:59Z"},"extra_usage":{"is_enabled":false},"polled_at":"' + $t + '"},"window_tokens":{"input":1}}' }
  $m = ConvertTo-MaxWindow (& $win 1 '8.0' '99.0')
  Check 'fresh poll: five-hour' { $m.FiveHour } '8'
  Check 'fresh poll: seven-day' { $m.SevenDay } '99'
  Check 'five-hour reset keeps its Z (UTC), not a locale date' { $m.FiveHourResets } '2026-11-04T01:09:59Z'
  Check 'seven-day reset keeps its Z (UTC)' { $m.SevenDayResets } '2026-11-06T02:59:59Z'
  Check 'poll 19 minutes old is still fresh' { $null -ne (ConvertTo-MaxWindow (& $win 19 '8' '99')) } 'True'
  Check 'poll 30 minutes old is unknown' { $null -eq (ConvertTo-MaxWindow (& $win 30 '8' '99')) } 'True'
  Check 'missing seven_day is unknown' { $null -eq (ConvertTo-MaxWindow '{"latest":{"five_hour":{"utilization_pct":1},"polled_at":"2099-01-01T00:00:00Z"}}') } 'True'
  Check 'no latest is unknown' { $null -eq (ConvertTo-MaxWindow '{"window_tokens":{}}') } 'True'
  Check 'not JSON is unknown' { $null -eq (ConvertTo-MaxWindow 'oops') } 'True'
  Check 'empty string is unknown' { $null -eq (ConvertTo-MaxWindow '') } 'True'

  # ---- the optional window poll sits behind an injectable provider; the default says unknown
  Check 'default provider: unknown (no proxy needed, no network)' { $null -eq (Get-MaxWindow) } 'True'
  Check 'an injected provider is used' { (Get-MaxWindow -Provider { [pscustomobject]@{ FiveHour = 1; SevenDay = 2 } }).SevenDay } '2'
  Check 'a provider that throws is unknown' { $null -eq (Get-MaxWindow -Provider { throw 'proxy down' }) } 'True'
  Check 'the default provider is the unknown one (the proxy poll is opt-in)' { (Get-Content -Raw (Join-Path $PSScriptRoot '../engine/lib/backend.lib.ps1')) -match '(?m)^\$script:MaxWindowProvider = \{ \$null \}' } 'True'

  # ---- Select-LaneBackend: the decision
  $hi = [pscustomobject]@{ FiveHour = 8; SevenDay = 99 }; $lo = [pscustomobject]@{ FiveHour = 8; SevenDay = 96.9 }
  $five = [pscustomobject]@{ FiveHour = 97; SevenDay = 10 }; $full = [pscustomobject]@{ FiveHour = 100; SevenDay = 100 }
  Check 'max ignores a full plan (no paid or free fallback by design)' { Select-LaneBackend max $hi 97 } 'max'
  Check 'gateway, seven-day at 99: gateway' { Select-LaneBackend gateway $hi 97 } 'gateway'
  Check 'gateway, seven-day at 96.9: max' { Select-LaneBackend gateway $lo 97 } 'max'
  Check 'gateway, five-hour at exactly 97: gateway' { Select-LaneBackend gateway $five 97 } 'gateway'
  Check 'gateway, usage unknown: max (never spend money on a guess)' { Select-LaneBackend gateway $null 97 } 'max'
  Check 'gateway with a lower threshold' { Select-LaneBackend gateway $lo 95 } 'gateway'
  Check 'free + full window => opencode (the switchover)' { Select-LaneBackend free $full 97 } 'opencode'
  Check 'free + five-hour full => opencode' { Select-LaneBackend free $five 97 } 'opencode'
  Check 'free + window not full => opencode (free IS the pool now; the plan is not consulted)' { Select-LaneBackend free $lo 97 } 'opencode'
  Check 'free + unknown window => opencode (unknown data never moves a lane to a paid backend)' { Select-LaneBackend free $null 97 } 'opencode'
  Check 'max + unknown window => max, gateway + unknown window => max (never the paid gateway on a guess)' { "$(Select-LaneBackend max $null 97) $(Select-LaneBackend gateway $null 97)" } 'max max'
  Check 'free + full window never picks the paid gateway' { Select-LaneBackend free $full 97 } 'opencode'
  Check 'the shipped example file is a free switchover that leaves the gateway off' {
    $e = Get-BackendSetting (Join-Path $PSScriptRoot '../engine/lane-backend.example.txt'); "$($e.Mode) $($e.GatewayDailyUsd) $(Select-LaneBackend $e.Mode $full $e.FullPct)" } 'free 0 opencode'
  Check 'listed lane in max mode: opencode' { Select-LaneBackend max $null 97 discover @('discover') } 'opencode'
  Check 'listed lane in gateway mode with a full plan: opencode (the lane scope wins)' { Select-LaneBackend gateway $hi 97 discover @('discover') } 'opencode'
  Check 'a lane that is not listed keeps max' { Select-LaneBackend max $null 97 score @('discover') } 'max'
  Check 'a lane that is not listed keeps the gateway rule' { Select-LaneBackend gateway $hi 97 score @('discover') } 'gateway'
  Check 'no lane name: never opencode' { Select-LaneBackend max $null 97 '' @('discover') } 'max'
  Check 'empty list: never opencode' { Select-LaneBackend max $null 97 discover @() } 'max'

  # ---- the gateway is off until a positive ceiling is set, and stops at the ceiling
  Check 'ceiling 0: the gateway may not spend' { Test-GatewayAllowed ([pscustomobject]@{ GatewayDailyUsd = 0 }) 0 } 'False'
  Check 'under the ceiling: allowed' { Test-GatewayAllowed ([pscustomobject]@{ GatewayDailyUsd = 5 }) 4.99 } 'True'
  Check 'at the ceiling: refused' { Test-GatewayAllowed ([pscustomobject]@{ GatewayDailyUsd = 5 }) 5 } 'False'

  # ---- Get-OpencodePool: the free-only guard (a paid id must never be usable)
  $p = Get-OpencodePool (& $w (@('# the owner pool', '', '  ' + $ok[0] + '  ') + $ok[1..($ok.Count - 1)] + $bad + @($ok[0])))
  Check 'free ids are usable, in file order' { $p.Usable -join ' ' } ($ok -join ' ')
  Check 'a duplicate line is listed once' { @($p.Usable).Count } $ok.Count
  Check 'every paid, unmarked or malformed id is rejected' { @($p.Rejected).Count } $bad.Count
  Check 'a rejected id carries a reason' { @($p.Rejected | Where-Object { -not $_.Why }).Count } '0'
  Check 'no rejected id is usable' { @($p.Usable | Where-Object { $bad -contains $_ }).Count } '0'
  Check 'missing pool file: empty pool, not an open one' { $n = Get-OpencodePool (Join-Path $tmp 'missing-pool.txt'); "$(@($n.Usable).Count) $(@($n.Rejected).Count)" } '0 0'
  Check 'comment-only pool file: empty' { @((Get-OpencodePool (& $w @('# nothing'))).Usable).Count } '0'
  $cat = @{
    opencode = @{ models = @{ 'x-free' = @{ cost = @{ input = 0; output = 0 } }; 'y-free' = @{ cost = @{ input = 0.1; output = 0 } }; 'big-pickle' = @{ cost = @{ input = 0; output = 0 } }; 'nocost-free' = @{ name = 'n' } } }
    'opencode-go' = @{ models = @{ 'z-free' = @{ cost = @{ input = 0; output = 0.2 } } } }
  } | ConvertTo-Json -Depth 8
  $cp = & $w $cat
  $pf2 = & $w @('opencode/x-free', 'opencode/y-free', 'opencode/big-pickle', 'opencode/nocost-free', 'opencode/unlisted-free', 'opencode-go/z-free')
  $pc = Get-OpencodePool $pf2 $cp
  Check 'priced above zero (input) is rejected despite the -free name' { $pc.Rejected.Id -contains 'opencode/y-free' } 'True'
  Check 'priced above zero (output, other provider) is rejected' { $pc.Rejected.Id -contains 'opencode-go/z-free' } 'True'
  Check 'the rejection says the price' { (@($pc.Rejected | Where-Object { $_.Id -eq 'opencode/y-free' })[0].Why) -match 'price' } 'True'
  Check 'zero-priced ids stay usable' { $pc.Usable -join ' ' } 'opencode/x-free opencode/big-pickle opencode/nocost-free opencode/unlisted-free'
  Check 'an id the catalog does not list is usable but reported unpriced' { $pc.Unpriced -join ' ' } 'opencode/nocost-free opencode/unlisted-free'
  Check 'a catalog that is present but unreadable blocks every id' { $b = Get-OpencodePool $pf2 (& $w '{ not json'); "$(@($b.Usable).Count) $(@($b.Rejected).Count)" } '0 6'
  Check 'no catalog file: the name rule alone decides' { @((Get-OpencodePool $pf2 (Join-Path $tmp 'no-catalog.json')).Usable).Count } '6'

  # ---- source classes: what a model id is, decided from the id alone (anything unverifiable is rejected)
  $cls = @{
    'opencode/deepseek-flash-free' = 'opencode-free'; 'opencode-go/iceman-free' = 'opencode-free'; 'opencode/big-pickle' = 'opencode-free'
    'openrouter/meta-llama/llama-3.3-70b-instruct:free' = 'openrouter-free'; 'openrouter/example/model-x:free' = 'openrouter-free'
    'ollama/qwen2.5-coder:7b' = 'local'; 'ollama/llama3.2' = 'local'; 'ollama/example-model:latest' = 'local'
    'ollama/gpt-oss:cloud' = 'ollama-cloud'; 'ollama/example-model:120b-cloud' = 'ollama-cloud'
  }
  foreach ($k in $cls.Keys) { Check "class of $k" { Get-ModelClass $k } $cls[$k] }
  foreach ($k in 'google/gemini-2.0-flash', 'google/gemini-2.5-flash-free', 'openrouter/example/model-x', 'openrouter/example/model-x:paid', 'openrouter/model:free', 'ollama/', 'ollama/Bad', 'ollama/x y', 'ollama/x;calc', 'ollama/a/b:cloud', 'ollama/x:cloud --model y', 'openai/gpt-5', 'opencode/gpt-5', '') {
    Check "no class (unverifiable or malformed): '$k'" { Get-ModelClass $k } ''
  }
  Check 'a cloud-suffixed ollama id is never classed local (the safe direction: it only restricts)' { (Get-ModelClass 'ollama/x:cloud') -ne 'local' } 'True'
  $mix = @('opencode/a-free', 'openrouter/example/m1:free', 'ollama/gpt-oss:cloud', 'ollama/qwen2.5:7b', 'google/gemini-2.0-flash', 'openai/gpt-5', 'ollama/second:3b')
  $pm = Get-OpencodePool (& $w $mix) (Join-Path $tmp 'no-catalog.json')
  Check 'every class is usable, in file order; an unverifiable id is rejected' { "$($pm.Usable -join ' ') | $(@($pm.Rejected).Count)" } 'opencode/a-free openrouter/example/m1:free ollama/gpt-oss:cloud ollama/qwen2.5:7b ollama/second:3b | 2'
  Check 'the rejection reason says the free tier cannot be verified from the id' { (@($pm.Rejected | Where-Object { $_.Id -eq 'google/gemini-2.0-flash' })[0].Why) } 'free tier cannot be verified from the id'
  Check 'the pool object carries each id class' { "$($pm.Classes['ollama/qwen2.5:7b']) $($pm.Classes['ollama/gpt-oss:cloud']) $($pm.Classes['openrouter/example/m1:free'])" } 'local ollama-cloud openrouter-free'
  $pcat = & $w (@{ opencode = @{ models = @{ 'a-free' = @{ cost = @{ input = 0; output = 0 } } } }; openrouter = @{ models = @{ 'example/m1:free' = @{ cost = @{ input = 0.5; output = 0 } } } } } | ConvertTo-Json -Depth 8)
  $pk = Get-OpencodePool (& $w $mix) $pcat
  Check 'the price catalog still checks the cloud classes (an openrouter id priced above zero is rejected)' { $pk.Rejected.Id -contains 'openrouter/example/m1:free' } 'True'
  Check 'local ids have no catalog entry and that is fine: usable and not listed as unpriced' { ($pk.Usable -contains 'ollama/qwen2.5:7b') -and ($pk.Unpriced -notcontains 'ollama/qwen2.5:7b') } 'True'
  Check 'a catalog that exists but cannot be read blocks the cloud classes and leaves local models usable' { $b = Get-OpencodePool (& $w $mix) (& $w '{ not json'); $b.Usable -join ' ' } 'ollama/qwen2.5:7b ollama/second:3b'

  # ---- the lane policy (v4 L2): one table, in this file
  Check 'score tries opencode-free, openrouter-free, ollama-cloud, local, in that order' { (Get-LaneClassOrder 'score') -join ',' } 'opencode-free,openrouter-free,ollama-cloud,local'
  Check 'discover may use the same non-personal classes (it is only the optional browser-read sources)' { (Get-LaneClassOrder 'discover') -join ',' } 'opencode-free,openrouter-free,ollama-cloud,local'
  foreach ($l in 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review') { Check "$l is local only" { (Get-LaneClassOrder $l) -join ',' } 'local' }
  Check 'a lane the owner ADDED to pii_lanes is local only too' { (Get-LaneClassOrder 'score' @('score')) -join ',' } 'local'
  Check 'no lane name or an unknown lane name is local only (fail closed)' { "$((Get-LaneClassOrder '') -join ',') $((Get-LaneClassOrder 'banana') -join ',')" } 'local local'
  Check 'the candidate list of score: classes in policy order, file order inside a class' { (Get-LaneModelPool 'score' ([string[]]$pm.Usable)) -join ' ' } 'opencode/a-free openrouter/example/m1:free ollama/gpt-oss:cloud ollama/qwen2.5:7b ollama/second:3b'
  Check 'the candidate list of a personal-data lane holds the local models only, even where a terms row says OK' { (Get-LaneModelPool 'apply-run' ([string[]]$pm.Usable)) -join ' ' } 'ollama/qwen2.5:7b ollama/second:3b'
  Check 'with only cloud-free models a personal-data lane has no candidate (T16)' { @(foreach ($l in 'apply-run', 'verify', 'followup', 'interview-prep', 'tailor', 'review') { @(Get-LaneModelPool $l ([string[]]@('opencode/a-free', 'openrouter/example/m1:free', 'ollama/gpt-oss:cloud'))).Count }) -join ',' } '0,0,0,0,0,0'
  Check 'the refusal cause: models exist but none is local => opencode-pii-local' { Get-LaneRefusalCause 'apply-run' ([string[]]@('opencode/a-free')) } 'opencode-pii-local'
  Check 'the refusal cause: an empty pool => opencode-no-model' { Get-LaneRefusalCause 'apply-run' ([string[]]@()) } 'opencode-no-model'
  Check 'the refusal cause: a candidate exists => none' { Get-LaneRefusalCause 'apply-run' ([string[]]@('ollama/x:1b')) } ''
  Check 'score with only cloud models has candidates (no refusal)' { Get-LaneRefusalCause 'score' ([string[]]@('opencode/a-free')) } ''

  # ---- rotation inside a class, and cooldown lengths
  $two = [string[]]@('opencode/a-free', 'opencode/b-free', 'opencode/c-free', 'ollama/x:1b', 'ollama/y:1b')
  Check 'rotation: cursor 0 keeps the order' { (Get-RotatedCandidates $two 0) -join ' ' } 'opencode/a-free opencode/b-free opencode/c-free ollama/x:1b ollama/y:1b'
  Check 'rotation: each class rotates on its own, the classes keep their order' { (Get-RotatedCandidates $two 1) -join ' ' } 'opencode/b-free opencode/c-free opencode/a-free ollama/y:1b ollama/x:1b'
  Check 'rotation wraps around per class' { (Get-RotatedCandidates $two 5) -join ' ' } 'opencode/c-free opencode/a-free opencode/b-free ollama/y:1b ollama/x:1b'
  Check 'rotation of an empty list is empty' { @(Get-RotatedCandidates ([string[]]@()) 3).Count } '0'
  Check 'cooldown: a cloud class defaults to 60 minutes, a local model to 5' { "$(Get-CooldownSeconds 'opencode-free') $(Get-CooldownSeconds 'ollama-cloud') $(Get-CooldownSeconds 'openrouter-free') $(Get-CooldownSeconds 'local')" } '3600 3600 3600 300'
  Check 'cooldown: the provider retryAfter wins when it is at least the minimum (60 s)' { "$(Get-CooldownSeconds 'local' 120000) $(Get-CooldownSeconds 'opencode-free' 7200000)" } '120 7200'
  Check 'cooldown: a retryAfter under the minimum is not trusted, the class default applies' { "$(Get-CooldownSeconds 'local' 1000) $(Get-CooldownSeconds 'opencode-free' 1000)" } '300 3600'
  Check 'cooldown: never longer than 24 hours' { Get-CooldownSeconds 'opencode-free' 999999999 } '86400'
  Check 'cooldown: an invalid cloud model is out for 6 hours, a missing local model for the local default' { "$(Get-CooldownSeconds 'opencode-free' 0 -BadModel) $(Get-CooldownSeconds 'local' 0 -BadModel)" } '21600 300'
  $cf = & $w '{"opencode/a-free":{"until":2000000000,"why":"x"},"ollama/x:1b":2100000000}'
  $cm = Read-CooldownFile $cf
  Check 'cooldown file: the object form and the plain number form both read' { "$(Get-CoolUntil $cm 'opencode/a-free') $(Get-CoolUntil $cm 'ollama/x:1b') $(Get-CoolUntil $cm 'missing')" } '2000000000 2100000000 0'
  Check 'cooldown file: a missing or broken file is no cooldown, never a crash' { "$(@((Read-CooldownFile (Join-Path $tmp 'none.json')).Keys).Count) $(@((Read-CooldownFile (& $w 'oops')).Keys).Count)" } '0 0'

  # ---- fallback between backends (the launcher's rule, as pure functions)
  Check 'fallback target: none stays none' { "[$(Get-FallbackBackend 'opencode' 'none')][$(Get-FallbackBackend 'max' 'none')]" } '[][]'
  Check 'fallback target: free primary with fallback=max goes to max, max primary with fallback=free goes to opencode' { "$(Get-FallbackBackend 'opencode' 'max') $(Get-FallbackBackend 'max' 'free')" } 'max opencode'
  Check 'fallback target: the same backend is no fallback, and the gateway never takes part' { "[$(Get-FallbackBackend 'opencode' 'free')][$(Get-FallbackBackend 'max' 'max')][$(Get-FallbackBackend 'gateway' 'free')][$(Get-FallbackBackend 'opencode' 'gateway')]" } '[][][][]'
  foreach ($c in 'opencode-free-limit', 'opencode-pool-cooling', 'opencode-no-model', 'opencode-off', 'opencode-missing', 'opencode-down', 'max-limit', 'auth-failed', 'auth-down', 'claude-missing') {
    Check "a refusal with cause $c may fall back" { Test-FallbackCause $c } 'True'
  }
  foreach ($c in 'opencode-timeout', 'opencode-output-cap', 'output-cap', 'timeout', 'opencode-cost', 'opencode-error', 'opencode-model-limit', 'opencode-pii-local', 'opencode-verify-same-model', 'ok', 'exit-1', 'max-turns', 'budget', 'opencode-lowdisk', '') {
    Check "cause '$c' never falls back (work may have happened, or the personal-data rule says stop)" { Test-FallbackCause $c } 'False'
  }

  # ---- the Claude model chain (max_models, max_rotate, state/claude-cooldowns.json)
  $nowC = [datetime]::new(2026, 12, 4, 11, 0, 0)
  $li = Get-ClaudeLimitInfo 'Claude AI usage limit reached. Your limit resets 12:10pm' $nowC
  Check 'limit text: "usage limit ... resets 12:10pm" is a hit with the seconds until the next 12:10' { "$($li.Hit) $($li.Seconds)" } 'True 4200'
  Check 'limit text: a reset time already past today means tomorrow' { (Get-ClaudeLimitInfo '5-hour limit reached - resets 10:30am' $nowC).Seconds } '84600'
  Check 'limit text: 12am and 12pm are midnight and noon' { "$((Get-ClaudeLimitInfo 'rate limit, resets 12am' $nowC).Seconds) $((Get-ClaudeLimitInfo 'rate limit, resets 12pm' $nowC).Seconds)" } '46800 3600'
  Check 'limit text: a bare hour reads (resets 3pm)' { (Get-ClaudeLimitInfo 'usage limit reached, resets 3pm' $nowC).Seconds } '14400'
  foreach ($t in 'You have hit the rate limit', 'API Error: 429 too many requests', 'Overloaded, try again', 'usage limit reached') {
    Check "limit text without a reset time is a hit with 30 minutes: $t" { $x = Get-ClaudeLimitInfo $t $nowC; "$($x.Hit) $($x.Seconds)" } 'True 1800'
  }
  Check 'ordinary text is not a limit' { (Get-ClaudeLimitInfo 'done: applied to 3 jobs' $nowC).Hit } 'False'
  Check 'an empty text is not a limit' { (Get-ClaudeLimitInfo '' $nowC).Hit } 'False'
  $cs = Join-Path $tmp 'claude-cooldowns.json'
  Check 'no state file: cursor 0 and nothing cooling' { $st = Read-ClaudeState $cs; "$($st.cursor) $(@($st.until.Keys).Count)" } '0 0'
  $st = Read-ClaudeState $cs; $st.until['opus'] = 2000000000; $st.cursor = 3; Save-ClaudeState $cs $st
  Check 'the state round-trips' { $b = Read-ClaudeState $cs; "$($b.cursor) $($b.until['opus'])" } '3 2000000000'
  Check 'order: aliases in the owner order, a cooling alias is left out' { (Get-ClaudeModelOrder @('opus', 'sonnet', 'haiku') $false (Read-ClaudeState $cs) 1700000000) -join ' ' } 'sonnet haiku'
  Check 'order: a cooldown that has ended is free again' { (Get-ClaudeModelOrder @('opus', 'sonnet') $false (Read-ClaudeState $cs) 2000000001) -join ' ' } 'opus sonnet'
  Check 'order with max_rotate starts at the cursor' { (Get-ClaudeModelOrder @('opus', 'sonnet', 'haiku') $true @{ cursor = 1; until = @{} } 1700000000) -join ' ' } 'sonnet haiku opus'
  Check 'order: everything cooling is an empty list (the lane then falls back or waits)' { @(Get-ClaudeModelOrder @('opus') $false (Read-ClaudeState $cs) 1700000000).Count } '0'
  Check 'order: no aliases at all is an empty list (the CLI chooses, no --model)' { @(Get-ClaudeModelOrder @() $false (Read-ClaudeState $cs) 1700000000).Count } '0'
  Check 'a broken state file reads as empty' { $x = Read-ClaudeState (& $w 'oops'); "$($x.cursor) $(@($x.until.Keys).Count)" } '0 0'

  # ---- Select-OpencodeModel: the first model that is not cooling down
  $pool = [string[]]@('a-free', 'b-free', 'c-free')
  $now = [datetimeoffset]::Parse('2026-11-15T12:00:00-06:00', [Globalization.CultureInfo]::InvariantCulture)
  Check 'no cooldowns: the first' { Select-OpencodeModel $pool @{} $now } 'a-free'
  Check 'first cooling: the second' { Select-OpencodeModel $pool @{ 'a-free' = $now.AddMinutes(30) } $now } 'b-free'
  Check 'two cooling: the third' { Select-OpencodeModel $pool @{ 'a-free' = $now.AddMinutes(30); 'b-free' = $now.AddHours(6) } $now } 'c-free'
  Check 'a cooldown that ended is free again' { Select-OpencodeModel $pool @{ 'a-free' = $now.AddMinutes(-1) } $now } 'a-free'
  Check 'a cooldown that ends exactly now is free' { Select-OpencodeModel $pool @{ 'a-free' = $now } $now } 'a-free'
  Check 'all cooling: nothing (the lane waits)' { $null -eq (Select-OpencodeModel $pool @{ 'a-free' = $now.AddHours(1); 'b-free' = $now.AddHours(1); 'c-free' = $now.AddHours(1) } $now) } 'True'
  Check 'empty pool: nothing' { $null -eq (Select-OpencodeModel ([string[]]@()) @{} $now) } 'True'
  Check 'a cooldown for a model not in the pool changes nothing' { Select-OpencodeModel $pool @{ 'z-free' = $now.AddHours(1) } $now } 'a-free'

  # ---- the terms record: documentation of the owner's reading for the cloud classes. It is NOT an escape hatch for a personal-data lane.
  $terms = & $w @(
    '# Data terms of the pool models (fake rows for the test)',
    '| model | provider | terms link | date read | retention / training | verdict |',
    '|---|---|---|---|---|---|',
    '| `opencode/deepseek-flash-free` | ExampleCo | https://example.com/terms | 2026-01-01 | no retention, no training | OK |',
    '| opencode/glm-flash-free | ExampleCo | https://example.com/terms | 2026-01-01 | trains on prompts | NOT OK |',
    '| opencode/big-pickle | ExampleCo | https://example.com/terms | 2026-01-01 | unclear | OK |',
    '| opencode/big-pickle | ExampleCo | https://example.com/terms2 | 2026-02-01 | changed: trains | NOT OK |',
    '| opencode-go/iceman-free | ExampleCo | https://example.com/terms | 2026-01-01 | no retention | ok |',
    '| opencode-go/beam-free | ExampleCo | https://example.com/terms | | | |')
  Check 'terms record: a row with verdict OK (backticks around the id are fine)' { Test-ModelTermsOk 'opencode/deepseek-flash-free' $terms } 'True'
  Check 'terms record: NOT OK is not OK' { Test-ModelTermsOk 'opencode/glm-flash-free' $terms } 'False'
  Check 'terms record: a model with no row is not OK' { Test-ModelTermsOk 'opencode/unlisted-free' $terms } 'False'
  Check 'terms record: a later NOT OK row for the same id wins over an earlier OK' { Test-ModelTermsOk 'opencode/big-pickle' $terms } 'False'
  Check 'terms record: lower-case ok is not OK (the verdict is exact)' { Test-ModelTermsOk 'opencode-go/iceman-free' $terms } 'False'
  Check 'terms record: a blank verdict is not OK' { Test-ModelTermsOk 'opencode-go/beam-free' $terms } 'False'
  Check 'terms record: a missing terms file means no model is OK' { Test-ModelTermsOk 'opencode/deepseek-flash-free' (Join-Path $tmp 'no-terms.md') } 'False'
  Check 'terms record: an empty model id is not OK' { Test-ModelTermsOk '' $terms } 'False'
  Check 'terms record: the id must match exactly (a prefix is not a match)' { Test-ModelTermsOk 'opencode/deepseek-flash' $terms } 'False'
  $usable = [string[]]$ok
  Check 'a personal-data lane never gets a cloud model, whatever the terms record says' { @(Get-LaneModelPool 'apply-run' $usable @('apply-run', 'followup')).Count } '0'
  Check 'a lane that is not personal-data keeps the whole pool, in class order' { (Get-LaneModelPool 'score' $usable @('apply-run', 'followup')) -join ' ' } ($ok -join ' ')
  Check 'no lane name is treated as personal-data: local only, so the cloud pool gives nothing' { @(Get-LaneModelPool '' $usable @('tailor')).Count } '0'
  Check 'the lane function takes no terms file at all (the terms record cannot open a lane)' { (Get-Command Get-LaneModelPool).Parameters.Keys -contains 'TermsPath' } 'False'
  Check 'the model picker still skips a cooling model' { Select-OpencodeModel $usable @{ 'opencode/deepseek-flash-free' = $now.AddHours(1) } $now } 'opencode/glm-flash-free'
  Check 'a shipped template terms file, if present, marks nothing OK (a fresh clone has read no terms)' {
    $tf = Join-Path $PSScriptRoot '../engine/opencode/models.terms.md'
    if (-not (Test-Path -LiteralPath $tf)) { 0 } else { @(Get-Content -LiteralPath $tf | Where-Object { $_ -match '^\|' -and ($_.Trim().Trim('|') -split '\|')[-1].Trim() -ceq 'OK' }).Count } } '0'

  # ---- kill switch
  $sd = Join-Path $tmp 'state'; $null = New-Item -ItemType Directory -Path $sd
  Check 'no kill switch file: the free backend runs' { Test-OpencodeOff $sd } 'False'
  Set-Content -LiteralPath (Join-Path $sd 'opencode-off.txt') -Value 'off'
  Check 'opencode-off.txt present: the free backend is stopped' { Test-OpencodeOff $sd } 'True'
  Remove-Item -LiteralPath (Join-Path $sd 'opencode-off.txt')
  Check 'removing the file restores it' { Test-OpencodeOff $sd } 'False'

  # ---- gateway flags, settings and spend
  $flags = @('-p', '--permission-mode', 'auto', '--settings', 'C:/x/lane-settings.safe.json', '--allowedTools', 'Read', 'Edit', '--disallowedTools', 'Foo', '--max-turns', '200', '--max-budget-usd', '25', '--output-format', 'text')
  $o = ConvertTo-GatewayFlags $flags 'C:/x/lane-settings.gateway.json' 'gw-standard'
  Check 'exactly one --settings' { @($o | Where-Object { $_ -eq '--settings' }).Count } '1'
  Check '--settings points at the gateway file' { $o[([array]::IndexOf($o, '--settings') + 1)] } 'C:/x/lane-settings.gateway.json'
  Check '--model once, with the alias given' { "$(@($o | Where-Object { $_ -eq '--model' }).Count) $($o[([array]::IndexOf($o, '--model') + 1)])" } '1 gw-standard'
  Check 'every other argument is kept, in order' { (@($o | Where-Object { $_ -notin 'C:/x/lane-settings.gateway.json', '--model', 'gw-standard' }) -join ' ') -eq (($flags | Where-Object { $_ -ne 'C:/x/lane-settings.safe.json' }) -join ' ') } 'True'
  Check 'no model alias given: no --model flag' { @(ConvertTo-GatewayFlags $flags 'g.json' | Where-Object { $_ -eq '--model' }).Count } '0'
  Check 'no --settings in the input is an error' { try { $null = ConvertTo-GatewayFlags @('-p') 'x'; 'no error' } catch { 'threw' } } 'threw'
  $baseJson = Join-Path $tmp 'base.json'; Set-Content -LiteralPath $baseJson -Value '{"enabledPlugins":{"a@b":true,"c@d":false}}'
  $out = Join-Path $tmp 'gateway.json'; New-GatewaySettings $baseJson $out 'http://127.0.0.1:9999'
  $j = Get-Content -Raw -LiteralPath $out | ConvertFrom-Json
  Check 'gateway settings keep the plugins' { ($j.enabledPlugins.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',' } 'a@b=True,c@d=False'
  Check 'gateway settings swap the base URL' { $j.env.ANTHROPIC_BASE_URL } 'http://127.0.0.1:9999'
  Check 'no token or key name in the gateway file' { (Get-Content -Raw -LiteralPath $out) -match '(?i)token|api_key|secret|password' } 'False'
  $d = Get-Date -Format 'yyyy-MM-dd'; $y = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
  $log = Join-Path $tmp 'run.log'
  Set-Content -LiteralPath $log -Value @(
    "${d}T10:00:00+00:00 lane=apply-run status=ran exit=0 dur=9.0s usd_equiv=1.5 backend=gateway cause=ok",
    "${d}T11:00:00+00:00 lane=score status=ran exit=0 dur=9.0s usd_equiv=2.25 backend=max cause=ok",
    "${d}T12:00:00+00:00 lane=score status=skipped-lockheld backend=gateway",
    "${d}T13:00:00+00:00 lane=verify status=ran exit=0 dur=9.0s usd_equiv=0.5 backend=gateway cause=ok",
    "${y}T10:00:00+00:00 lane=score status=ran exit=0 dur=9.0s usd_equiv=4 backend=gateway cause=ok")
  Check 'gateway spend counts only today, only ran lines, only the gateway tag' { Get-GatewaySpendTodayUsd $log } '2'
  Check 'no log: zero' { Get-GatewaySpendTodayUsd (Join-Path $tmp 'none.log') } '0'

  # ---- skip causes and hints
  foreach ($c in 'opencode-free-limit', 'opencode-model-limit', 'opencode-no-model', 'opencode-pool-cooling', 'opencode-pii-local', 'opencode-verify-same-model') {
    Check "adapter cause $c is kept as-is" { Get-OpencodeSkipCause ([pscustomobject]@{ cause = $c }) } $c
  }
  Check 'a bare cause is prefixed once' { Get-OpencodeSkipCause ([pscustomobject]@{ cause = 'free-limit' }) } 'opencode-free-limit'
  Check 'whitespace is trimmed' { Get-OpencodeSkipCause ([pscustomobject]@{ cause = '  timeout  ' }) } 'opencode-timeout'
  Check 'null result: no-model' { Get-OpencodeSkipCause $null } 'opencode-no-model'
  Check 'object without cause: no-model' { Get-OpencodeSkipCause ([pscustomobject]@{ lane = 'score' }) } 'opencode-no-model'
  Check 'blank cause: no-model' { Get-OpencodeSkipCause ([pscustomobject]@{ cause = '   ' }) } 'opencode-no-model'
  $generic = Get-OpencodeSkipHint 'opencode-not-a-real-cause'
  $causes = 'opencode-free-limit', 'opencode-no-model', 'opencode-pool-cooling', 'opencode-model-limit', 'opencode-off', 'opencode-down', 'opencode-pii-local', 'opencode-verify-same-model', 'opencode-nobrief', 'opencode-missing',
    'opencode-fence-unreadable', 'opencode-output-cap', 'opencode-timeout', 'opencode-cost', 'opencode-start-failed', 'opencode-error'
  Check 'every adapter cause has its own hint (none falls through to the generic line)' { (@($causes | Where-Object { (Get-OpencodeSkipHint $_) -eq $generic }) -join ',') } ''
  Check 'free-limit hint names the quota and the reset' { $h = Get-OpencodeSkipHint 'opencode-free-limit'; ($h -match 'out of quota') -and ($h -match 'resumes after the reset') } 'True'
  Check 'no-model hint names the pool file and the status command' { $h = Get-OpencodeSkipHint 'opencode-no-model'; ($h -match 'models\.txt') -and ($h -match 'backend\.ps1 status') } 'True'
  Check 'cooling hint is a wait, not a pool-file edit' { $h = Get-OpencodeSkipHint 'opencode-pool-cooling'; ($h -match 'cooling') -and ($h -match 'reset') -and ($h -notmatch 'models\.txt') } 'True'
  Check 'pii-local hint says to install Ollama, add a local model to models.txt, or run the lane on max' { $h = Get-OpencodeSkipHint 'opencode-pii-local'; ($h -match 'Ollama') -and ($h -match 'models\.txt') -and ($h -match 'max') } 'True'
  Check 'the old cause name opencode-pii-terms is gone from the library' { (Get-Content -Raw (Join-Path $PSScriptRoot '../engine/lib/backend.lib.ps1')) -match 'opencode-pii-terms' } 'False'
  Check 'verify-same-model hint says verify needs a second local model' { (Get-OpencodeSkipHint 'opencode-verify-same-model') -match 'different' } 'True'
  Check 'no hint carries a private path or an issue number' { @($causes | Where-Object { (Get-OpencodeSkipHint $_) -match '_launchers|#\d|C:\\' }).Count } '0'

  # ---- the CLI that flips the switch (a child pwsh each; nothing is started but the script)
  $sw = Join-Path $tmp 'sw.txt'; $cstate = Join-Path $tmp 'cstate'; $pf = Join-Path $tmp 'pool.txt'; Set-Content -LiteralPath $pf -Value $ok
  Check 'the CLI exists' { Test-Path -LiteralPath $cli } 'True'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus
  Check 'backend.ps1 free writes backend=free and an explicit pii_lanes line' { $t = Get-Content -Raw -LiteralPath $sw; ($t -match 'backend=free') -and ($t -match 'pii_lanes=apply-run,tailor,verify,followup,interview-prep,review') } 'True'
  $null = pwsh -NoProfile -File $cli gateway -Path $sw -StateDir $cstate -NoStatus -GatewayDailyUsd 12 -FullPct 95
  Check 'gateway with -GatewayDailyUsd -FullPct writes the numbers' { $x = Get-BackendSetting $sw; "$($x.Mode) $($x.GatewayDailyUsd) $($x.FullPct)" } 'gateway 12 95'
  $null = pwsh -NoProfile -File $cli max -Path $sw -StateDir $cstate -NoStatus -OpencodeLanes discover
  Check 'max keeps the numbers and the pii list and adds the opencode lane' { $x = Get-BackendSetting $sw; "$($x.Mode) $($x.GatewayDailyUsd) $($x.FullPct) $($x.OpencodeLanes -join ',') $($x.PiiLanes -join ',')" } 'max 12 95 discover apply-run,tailor,verify,followup,interview-prep,review'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus
  Check 'switching mode keeps opencode_lanes' { $x = Get-BackendSetting $sw; "$($x.Mode) $($x.OpencodeLanes -join ',')" } 'free discover'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -PiiLanes score
  Check '-PiiLanes adds a lane on top of the default list' { (Get-BackendSetting $sw).PiiLanes -join ',' } "$defPii,score"
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -PiiLanes none
  Check '-PiiLanes none cannot shorten the list: the default is written back, never an empty line' { $x = Get-BackendSetting $sw; "$(@($x.PiiLanes).Count) $((Get-Content -Raw -LiteralPath $sw) -match 'pii_lanes=\r?\n')" } '6 False'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -Fallback max -MaxModels 'opus,sonnet' -MaxRotate true
  Check '-Fallback, -MaxModels and -MaxRotate are written and read back' { $x = Get-BackendSetting $sw; "$($x.Fallback) $(@($x.MaxModels) -join '|') $($x.MaxRotate)" } 'max opus|sonnet True'
  $keep = Get-Content -Raw -LiteralPath $sw
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -MaxModels 'opus,a;b' 2>&1
  Check 'an unsafe model alias is refused by the CLI and nothing is written' { "$($LASTEXITCODE -ne 0) $((Get-Content -Raw -LiteralPath $sw) -eq $keep)" } 'True True'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -Fallback banana 2>&1
  Check 'an unknown -Fallback value is refused by the CLI' { $LASTEXITCODE -ne 0 } 'True'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -Fallback none -MaxModels none -MaxRotate false
  Check '-MaxModels none and -Fallback none clear the settings' { $x = Get-BackendSetting $sw; "$($x.Fallback) $(@($x.MaxModels).Count) $($x.MaxRotate)" } 'none 0 False'
  $before = Get-Content -Raw -LiteralPath $sw
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -OpencodeLanes discover,banana 2>&1
  Check 'an unknown lane name is refused (non-zero exit)' { $LASTEXITCODE -ne 0 } 'True'
  Check 'a refused call writes nothing' { (Get-Content -Raw -LiteralPath $sw) -eq $before } 'True'
  Set-AuthDown 'x' $cstate 'gateway-down.txt'
  $null = pwsh -NoProfile -File $cli max -Path $sw -StateDir $cstate -NoStatus
  Check 'choosing a mode lifts the gateway stand-down' { Test-Path -LiteralPath (Join-Path $cstate 'gateway-down.txt') } 'False'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus
  $beforeStatus = Get-Content -Raw -LiteralPath $sw
  $pf3 = & $w @('opencode/a-free', 'ollama/x:1b', 'ollama/y:1b', 'ollama/gpt-oss:cloud', 'google/gemini-2.0-flash')
  $ocs = Join-Path $cstate 'opencode'; $null = New-Item -ItemType Directory -Path $ocs -Force
  Set-Content -LiteralPath (Join-Path $ocs 'cooldowns.json') -Value ('{"ollama/y:1b":{"until":' + ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 240) + ',"why":"x"}}')
  $stArgs = @('-Path', $sw, '-StateDir', $cstate, '-PoolPath', $pf3, '-CatalogPath', (Join-Path $tmp 'no-catalog.json'))
  $st = (& pwsh -NoProfile -File $cli status @stArgs | Out-String)
  Check 'status names the opencode lanes' { $st -match 'opencode lanes\s*:\s*discover' } 'True'
  Check 'status is read-only' { (Get-Content -Raw -LiteralPath $sw) -eq $beforeStatus } 'True'
  Check 'status shows the pool counts and the unverifiable id' { ($st -match 'opencode pool\s*:\s*4 usable, 1 rejected') -and ($st -match 'rejected\s*:\s*google/gemini-2\.0-flash - free tier cannot be verified from the id') } 'True'
  Check 'status says the plan window is unknown when no poll is configured' { $st -match 'max plan\s*:\s*unknown' } 'True'
  Check 'status names the setting, the fallback and the Claude model chain' { ($st -match 'setting\s*:\s*free') -and ($st -match 'fallback\s*:\s*none') -and ($st -match 'max models\s*:') } 'True'
  Check 'status prints a section for every lane' { @([regex]::Matches($st, '(?m)^lane \S+')).Count } '8'
  $sa = (& pwsh -NoProfile -File $cli status @stArgs -Lane apply-run | Out-String)
  Check '-Lane filters to one lane' { (@([regex]::Matches($sa, '(?m)^lane \S+')).Count -eq 1) -and ($sa -match '(?m)^lane apply-run') } 'True'
  Check 'a personal-data lane: the verdict says local only, and no cloud model is a candidate' { ($sa -match 'personal data\s*:\s*YES') -and ($sa -match '1\. ollama/x:1b \[local\] ready') -and ($sa -notmatch '\d\. opencode/a-free') -and ($sa -notmatch '\d\. ollama/gpt-oss:cloud') } 'True'
  Check 'a cooling model shows its remaining time' { $sa -match '2\. ollama/y:1b \[local\] cooling \d+s' } 'True'
  $ss = (& pwsh -NoProfile -File $cli status @stArgs -Lane score | Out-String)
  Check 'a non-personal lane lists the classes in policy order with each class' { $ss -match '(?s)1\. opencode/a-free \[opencode-free\].*2\. ollama/gpt-oss:cloud \[ollama-cloud\].*3\. ollama/x:1b \[local\]' } 'True'
  Check 'a non-personal lane says personal data: no' { $ss -match 'personal data\s*:\s*no' } 'True'
  Check 'the primary backend is named per lane (free = the pool)' { $ss -match 'primary\s*:\s*opencode' } 'True'
  $pf4 = & $w @('opencode/a-free', 'ollama/gpt-oss:cloud')
  $sc = (& pwsh -NoProfile -File $cli status -Path $sw -StateDir $cstate -PoolPath $pf4 -CatalogPath (Join-Path $tmp 'no-catalog.json') -Lane followup | Out-String)
  Check 'with only cloud models a personal-data lane shows no candidate and the refusal cause' { ($sc -match 'candidates\s*:\s*0') -and ($sc -match 'opencode-pii-local') } 'True'
  $null = pwsh -NoProfile -File $cli max -Path $sw -StateDir $cstate -NoStatus -Fallback free -MaxModels 'opus,sonnet'
  $sm = (& pwsh -NoProfile -File $cli status @stArgs -Lane apply-run | Out-String)
  Check 'a max primary names its fallback and the chain; a personal-data lane may fall back to the local pool only' { ($sm -match 'primary\s*:\s*max') -and ($sm -match 'fallback\s*:\s*free') -and ($sm -match 'max models\s*:\s*opus, sonnet') } 'True'
  $null = pwsh -NoProfile -File $cli free -Path $sw -StateDir $cstate -NoStatus -OpencodeLanes none
  Check '-OpencodeLanes none clears the list and leaves no line' { "$(@((Get-BackendSetting $sw).OpencodeLanes).Count) $((Get-Content -Raw -LiteralPath $sw) -match 'opencode_lanes')" } '0 False'

  # ---- F13: fallback to max never carries a personal-data lane unless the owner wrote fallback_pii=allow
  $fp = Join-Path $tmp 'fp.txt'
  Set-Content -LiteralPath $fp -Value @('backend=free', 'fallback=max')
  $bsMax = Get-BackendSetting $fp
  Check 'F13: fallback_pii is off by default' { $bsMax.FallbackPii } 'False'
  Check 'F13: a refused free primary with fallback=max is refused for every personal-data lane' { (@('apply-run', 'tailor', 'verify', 'followup', 'interview-prep', 'review') | ForEach-Object { Test-FallbackPiiRefused 'opencode' 'opencode-no-model' $_ $bsMax }) -join ' ' } 'True True True True True True'
  Check 'F13: the lanes that carry no personal data still fall back to max (discover, score)' { (@('discover', 'score') | ForEach-Object { Test-FallbackPiiRefused 'opencode' 'opencode-no-model' $_ $bsMax }) -join ' ' } 'False False'
  Check 'F13: a cause that never falls back is not a PII refusal (the normal skip text stays)' { Test-FallbackPiiRefused 'opencode' 'opencode-killswitch' 'apply-run' $bsMax } 'False'
  Check 'F13: max as primary is not refused (this guards the fallback away from the free pool only)' { Test-FallbackPiiRefused 'max' 'max-limit' 'apply-run' $bsMax } 'False'
  Set-Content -LiteralPath $fp -Value @('backend=free', 'fallback=max', 'fallback_pii=allow')
  $bsAllow = Get-BackendSetting $fp
  Check 'F13: fallback_pii=allow is read, and it lifts the refusal' { "$($bsAllow.FallbackPii) $(Test-FallbackPiiRefused 'opencode' 'opencode-no-model' 'apply-run' $bsAllow)" } 'True False'
  Set-Content -LiteralPath $fp -Value @('backend=free', 'fallback=max', 'fallback_pii=yes please')
  Check 'F13: anything but the exact word allow does not lift it' { (Get-BackendSetting $fp).FallbackPii } 'False'
  Set-Content -LiteralPath $fp -Value @('backend=free', 'fallback=free', 'fallback_pii=allow')
  Check 'F13: with fallback=free nothing falls back to Claude, so no PII refusal' { Test-FallbackPiiRefused 'opencode' 'opencode-no-model' 'apply-run' (Get-BackendSetting $fp) } 'False'
  Set-Content -LiteralPath $fp -Value @('backend=free', 'fallback=max', 'pii_lanes=discover')
  Check 'F13: a lane the owner added with pii_lanes= is refused too' { Test-FallbackPiiRefused 'opencode' 'opencode-no-model' 'discover' (Get-BackendSetting $fp) } 'True'

  # ---- F7: a Windows .cmd/.bat shim hands its arguments to cmd.exe
  Check 'F7: Test-CmdMetaArg names every cmd metacharacter and a line break' { (@('a&b', 'a|b', 'a<b', 'a>b', 'a^b', '100%', 'a!b', '(x)', 'say "hi"', "a`nb", "a`rb") | ForEach-Object { Test-CmdMetaArg $_ }) -join ' ' } 'True True True True True True True True True True True'
  Check 'F7: plain arguments (ids, paths, words, flags) are not metacharacters' { (@('run', '--format', 'json', 'opencode/first-free', 'ses_lane_score', 'lane score', 'C:/Users/x/.jobpilot', 'a.b_c-d:e', '') | ForEach-Object { Test-CmdMetaArg $_ }) -join ' ' } 'False False False False False False False False False'
  Check 'F7: only .cmd and .bat paths are shims' { (@('C:\x\a.cmd', 'C:\x\A.BAT', 'C:\x\a.exe', '/usr/bin/a', '') | ForEach-Object { Test-CmdShimPath $_ }) -join ' ' } 'True True False False False'
  $shimCmd = [pscustomobject]@{ Found = $true; Path = 'C:\x\tool.cmd'; Prefix = [string[]]@(); Shim = $true; Via = '' }
  $realCmd = [pscustomobject]@{ Found = $true; Path = 'C:\x\tool.exe'; Prefix = [string[]]@(); Shim = $false; Via = '' }
  Check 'F7: a shim with a hostile argument is refused, naming the position and not the text' { $m = Get-CmdShimRefusal $shimCmd @('run', 'hi & calc'); "$([bool]$m) $($m -match 'argument 2 ') $(-not $m.Contains('calc'))" } 'True True True'
  Check 'F7: a shim with plain arguments is allowed (empty refusal)' { Get-CmdShimRefusal $shimCmd @('run', 'lane score', '--auto') } ''
  Check 'F7: a real executable is never refused, whatever the arguments hold' { Get-CmdShimRefusal $realCmd @('run', 'hi & calc | more > x %PATH% "q" ^ ! (') } ''
  Check 'F7: a command that is not found resolves to Found=false' { (Resolve-LaneCommand 'no-such-command-for-jobpilot-test').Found } 'False'
  if ($IsWindows) {
    $rd = Join-Path $tmp 'resolve'; $null = New-Item -ItemType Directory -Force -Path (Join-Path $rd 'node_modules/pkg')
    Set-Content -LiteralPath (Join-Path $rd 'node_modules/pkg/cli.js') -Value 'console.log(1)'
    $nodeExe = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    Set-Content -LiteralPath (Join-Path $rd 'npmtool.cmd') -Encoding ascii -Value @('@ECHO off', '"%_prog%"  "%dp0%\node_modules\pkg\cli.js" %*')
    Set-Content -LiteralPath (Join-Path $rd 'bare.cmd') -Encoding ascii -Value @('@ECHO off', 'echo no node script here')
    $oldPath = $env:PATH; $env:PATH = $rd + [IO.Path]::PathSeparator + $env:PATH
    try {
      $bare = Resolve-LaneCommand 'bare'
      Check 'F7: a shim with no script behind it stays a shim (Shim=true, Path is the .cmd), so the argument rule applies' { "$($bare.Found) $($bare.Shim) $([IO.Path]::GetFileName($bare.Path))" } 'True True bare.cmd'
      if ($nodeExe) {
        $npm = Resolve-LaneCommand 'npmtool'
        Check 'F7: an npm shim resolves to node + the script behind it (no cmd.exe), so nothing needs refusing' { "$($npm.Shim) $([IO.Path]::GetFileNameWithoutExtension($npm.Path)) $(@($npm.Prefix).Count) $(@($npm.Prefix)[0] -like '*cli.js') $(Get-CmdShimRefusal $npm @('hi & calc'))" } 'False node 1 True '
      } else { Write-Host 'NOTE  node not found: the npm-shim resolve check was skipped' }
    } finally { $env:PATH = $oldPath }
  } else { Write-Host 'NOTE  not Windows: the shim resolve checks were skipped' }
}
finally {
  if ($null -eq $savedHome) { Remove-Item Env:JOBPILOT_HOME -ErrorAction SilentlyContinue } else { $env:JOBPILOT_HOME = $savedHome }
  Remove-TestScratch $tmp
}
Complete-Test
