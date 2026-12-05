#Requires -Version 7.0
# End-to-end wiring of the engine's MCP servers, for every lane and BOTH backends.
# It takes the config the OpenCode adapter generates (OPENCODE_CONFIG_CONTENT, caught by a stub `opencode`, the technique of tests/opencode-session.test.ps1) and the config
# the Claude launcher generates (state/lane-mcp/<lane>.json), then STARTS EVERY configured server command for real (tests/py/mcp_probe.py) and does the MCP handshake:
# initialize, notifications/initialized, tools/list. Each ledger server must advertise exactly its lane's tools (ledger_mcp.MATRIX), profile its four read-only tools, vault and
# mailbox none. The browser server (an npx package) is never started: only its command line is checked. Also here: the one interpreter rule (Windows python, elsewhere python3,
# JOBPILOT_PYTHON only when it passes the allow-list, always -I) and that every server key is a name the fence allows (mcp__<key>).
# Nothing is sent anywhere and no model runs. Run: pwsh -NoProfile -File tests/mcp-wiring.test.ps1   (exit 0 = all pass)
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Engine = Join-Path $Repo 'engine'
$Probe = Join-Path $PSScriptRoot 'py/mcp_probe.py'
foreach ($l in 'lock', 'runlog', 'tick', 'census', 'handover', 'disk', 'gates', 'queue', 'pull', 'auth', 'backend', 'fence', 'mcp-config', 'launcher') { . Import-UnderTest (Join-Path $Engine "lib/$l.lib.ps1") }

$envKeep = @{}; foreach ($k in 'JOBPILOT_PYTHON', 'JOBPILOT_HOME', 'STUB_CAPTURE', 'PATH') { $envKeep[$k] = [Environment]::GetEnvironmentVariable($k) }
$scratch = New-TestScratch 'mw'
$laneNames = 'discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review'
try {
  $env:JOBPILOT_PYTHON = $null

  # ================================================================ the interpreter rule (one place)
  Check 'rule: on Windows the interpreter is python' { Get-EnginePython $true } 'python'
  Check 'rule: elsewhere the interpreter is python3' { Get-EnginePython $false } 'python3'
  Check 'rule: the default for this machine follows the platform' { Get-EnginePython } $(if ($IsWindows) { 'python' } else { 'python3' })
  foreach ($ok in 'python3.12', 'py-3', 'python', '/usr/bin/python3', '/opt/homebrew/opt/python@3.12/bin/python3', 'C:\Python312\python.exe', 'C:/Python312/python.exe', 'C:\Program Files\Python312\python.exe') {
    Check "override accepted: [$ok]" { $env:JOBPILOT_PYTHON = $ok; Get-EnginePython $true } $ok
  }
  foreach ($bad in 'python; rm -x', 'python$(x)', 'py`x', 'a b', './python', 'bin/python', '..\python.exe', '-m', 'python&calc', 'python|x', 'py"x', "py'x", "python3`n", "python3`nx", '/usr/bin/py;x', '/usr/bin/py$x', 'C:\Py;x\python.exe', '/usr/bin/python>x', '', ' ') {
    Check "override refused, the platform default is used: [$($bad -replace '\n', '<nl>')]" { $env:JOBPILOT_PYTHON = $bad; Get-EnginePython $false } 'python3'
  }
  $env:JOBPILOT_PYTHON = $null
  $py = Get-EnginePython

  # ================================================================ stubs: `opencode` catches the generated config and the environment it was started with
  $bin = Join-Path $scratch 'bin'; $null = New-Item -ItemType Directory -Path $bin
  $stubPs = Join-Path $bin 'stub.ps1'
  Set-Content -LiteralPath $stubPs -Encoding utf8 -Value @'
Set-Content -LiteralPath ($env:STUB_CAPTURE + '.config') -Value $env:OPENCODE_CONFIG_CONTENT
Set-Content -LiteralPath ($env:STUB_CAPTURE + '.home') -Value $env:JOBPILOT_HOME
'{"type":"step_start","sessionID":"ses_stub"}'; '{"type":"text","part":{"text":"PONG"}}'; '{"type":"step_finish","part":{"cost":0}}'
'@
  if ($IsWindows) { Set-Content -LiteralPath (Join-Path $bin 'opencode.cmd') -Encoding ascii -Value @('@echo off', ('pwsh -NoProfile -File "{0}" %*' -f $stubPs)) }
  else { $sh = Join-Path $bin 'opencode'; [IO.File]::WriteAllText($sh, "#!/bin/sh`nexec pwsh -NoProfile -File '$stubPs' `"`$@`"`n"); & chmod +x $sh }
  $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH
  $pool = Join-Path $scratch 'models.txt'; Set-Content -LiteralPath $pool -Value 'ollama/first:1b' -Encoding utf8   # a local model: every lane, personal-data ones included, may use it

  # ================================================================ generate both configs for every lane and start the servers
  $R = @{}
  foreach ($lane in $laneNames) {
    $x = @{ Home = (Join-Path $scratch "home-$lane"); Err = '' }
    try {
      $null = New-Item -ItemType Directory -Path (Join-Path $x.Home 'state') -Force
      # OpenCode: the real adapter, the real fence, the stub opencode
      $env:STUB_CAPTURE = Join-Path $scratch "cap-$lane.txt"
      $x.RunId = "$lane-20261204-101010-123"   # the shape the launcher gives a run: <lane>-<stamp>
      $null = & pwsh -NoProfile -File (Join-Path $Engine 'opencode/opencode-session.ps1') -Lane $lane -Message hi -Repo $Repo -HomeDir $x.Home -PoolFile $pool -CatalogPath (Join-Path $scratch 'no-catalog.json') -RunId $x.RunId 2>&1
      $x.AdapterExit = $LASTEXITCODE
      $x.OcFile = $env:STUB_CAPTURE + '.config'
      $x.OcEnvHome = if (Test-Path -LiteralPath ($env:STUB_CAPTURE + '.home')) { (Get-Content -Raw -LiteralPath ($env:STUB_CAPTURE + '.home')).Trim() } else { '' }
      $x.Oc = Get-Content -Raw -LiteralPath $x.OcFile | ConvertFrom-Json -AsHashtable
      $x.OcLines = @(& $py -I $Probe $x.OcFile --kind opencode --cwd $Repo --home $x.Home 2>&1 | ForEach-Object { try { "$_" | ConvertFrom-Json -AsHashtable } catch { $null } } | Where-Object { $_ })
      # Claude: the launcher's own generator and flag builder
      $ctx = @{ Lane = $lane; HomeDir = $x.Home; StateDir = (Join-Path $x.Home 'state'); EngineDir = $Engine; RunId = $x.RunId }
      $x.ClArgs = @(Get-ClaudeLaunchArgs $ctx)
      $x.ClFile = $x.ClArgs[$x.ClArgs.IndexOf('--mcp-config') + 1]
      $x.Cl = Get-Content -Raw -LiteralPath $x.ClFile | ConvertFrom-Json -AsHashtable
      $x.ClLines = @(& $py -I $Probe $x.ClFile --kind claude --cwd $scratch --home $x.Home 2>&1 | ForEach-Object { try { "$_" | ConvertFrom-Json -AsHashtable } catch { $null } } | Where-Object { $_ })
    } catch { $x.Err = $_.Exception.Message }
    $R[$lane] = $x
  }

  # ================================================================ per lane
  foreach ($lane in $laneNames) {
    $x = $R[$lane]
    $m = $FenceLaneMatrix[$lane]
    $want = (@($m.servers) + @(if ($m.browser -ne 'none') { 'browser' }) | Sort-Object) -join ','
    $allowed = @(Get-LaneAllowedTools -Lane $lane); $denied = @(Get-LaneDeniedTools -Lane $lane)
    Check "${lane}: both configs were generated" { "$($x.Err)|$($x.AdapterExit)" } '|0'
    foreach ($b in @(@{ N = 'OpenCode'; Cfg = { $x.Oc.mcp.servers }; Lines = 'OcLines' }, @{ N = 'Claude'; Cfg = { $x.Cl.mcpServers }; Lines = 'ClLines' })) {
      $name = "$lane/$($b.N)"
      $servers = & $b.Cfg; $lines = @($x[$b.Lines])
      Check "${name}: the servers are the lane's fence servers (matrix)" { (@($servers.Keys) | Sort-Object) -join ',' } $want
      Check "${name}: every server key is a name the fence allows (mcp__<key> allowed, not denied as a whole)" {
        @($servers.Keys | Where-Object { $k = $_; -not ((($allowed -contains "mcp__$k") -or @($allowed | Where-Object { $_ -like "mcp__${k}__*" }).Count) -and ($denied -notcontains "mcp__$k")) }) -join ',' } ''
      Check "${name}: every server key is an engine server name" { @($servers.Keys | Where-Object { $_ -notin $FenceEngineServers }) -join ',' } ''
      Check "${name}: the probe reported every configured server once" { (@($lines | ForEach-Object { $_.server }) | Sort-Object) -join ',' } $want
      Check "${name}: every started server completed the handshake" { @($lines | Where-Object { -not $_.ContainsKey('skipped') -and -not $_.ok } | ForEach-Object { "$($_.server): $($_.error)" }) -join '; ' } ''
      Check "${name}: every started server advertises exactly the tools of its own table" { @($lines | Where-Object { -not $_.ContainsKey('skipped') -and -not $_.match } | ForEach-Object { "$($_.server) got [$($_.tools -join ',')] want [$($_.expected -join ',')]" }) -join '; ' } ''
      Check "${name}: the browser is not started, and its command is the pinned playwright package on the loopback CDP endpoint" {
        $bl = @($lines | Where-Object { $_.server -eq 'browser' })
        if (-not $m -or $m.browser -eq 'none') { "$($bl.Count)" } else { $c = @($bl[0].command); "$($bl.Count) $($bl[0].ContainsKey('skipped')) $($c -contains '@playwright/mcp@0.0.86') $($c -contains '--cdp-endpoint=http://localhost:9222') $($c -contains 'npx')" } } $(if ($m.browser -eq 'none') { '0' } else { '1 True True True True' })
      Check "${name}: every python server starts with the one interpreter rule and -I first" {
        @($lines | Where-Object { $_.server -ne 'browser' } | Where-Object { @($_.command)[0] -ne $py -or @($_.command)[1] -ne '-I' } | ForEach-Object { $_.server }) -join ',' } ''
      Check "${name}: the ledger server gets --lane $lane" {
        $ll = @($lines | Where-Object { $_.server -eq 'ledger' }); if ($m.servers -contains 'ledger') { $c = @($ll[0].command); "$($c[-2]) $($c[-1])" } else { "$($ll.Count)" } } $(if ($m.servers -contains 'ledger') { "--lane $lane" } else { '0' })
      Check "${name}: profile, vault and mailbox take no arguments after the script" {
        @($lines | Where-Object { $_.server -in 'profile', 'vault', 'mailbox' } | Where-Object { @($_.command).Count -ne 3 } | ForEach-Object { $_.server }) -join ',' } ''
    }
    Check "$lane/OpenCode: commands are relative to the repo (no machine path in the config)" { @($x.Oc.mcp.servers.Values | ForEach-Object { @($_.command) } | Where-Object { [IO.Path]::IsPathRooted($_) }).Count } 0
    Check "$lane/OpenCode: the adapter exports JOBPILOT_HOME so the servers use the lane's home, not the default" { $x.OcEnvHome } $x.Home
    Check "$lane/Claude: the script paths are absolute" { @($x.Cl.mcpServers.Values | ForEach-Object { @($_.args) } | Where-Object { $_ -like '*_mcp.py' } | Where-Object { -not [IO.Path]::IsPathRooted($_) }).Count } 0
    Check "$lane/Claude: env carries JOBPILOT_HOME (and JOBPILOT_RUN_ID on the ledger entry) and nothing else, on the python servers only" {
      @($x.Cl.mcpServers.GetEnumerator() | ForEach-Object { "$($_.Key)=" + $(if ($_.Value.ContainsKey('env')) { (@($_.Value.env.Keys) -join '+') + ':' + $_.Value.env.JOBPILOT_HOME } else { '-' }) } | Sort-Object) -join ' ' } `
      ((@($m.servers + $(if ($m.browser -ne 'none') { 'browser' })) | Where-Object { $_ } | ForEach-Object { "$_=" + $(if ($_ -eq 'browser') { '-' } else { $(if ($_ -eq 'ledger') { 'JOBPILOT_HOME+JOBPILOT_RUN_ID' } else { 'JOBPILOT_HOME' }) + ":$($x.Home)" }) } | Sort-Object) -join ' ')
    Check "$lane/Claude: the run id the launcher claims with is in the ledger entry (and only there)" {
      @($x.Cl.mcpServers.GetEnumerator() | Where-Object { $_.Value.ContainsKey('env') -and $_.Value.env.ContainsKey('JOBPILOT_RUN_ID') } | ForEach-Object { "$($_.Key)=$($_.Value.env.JOBPILOT_RUN_ID)" }) -join ' ' } $(if ($m.servers -contains 'ledger') { "ledger=$($x.RunId)" } else { '' })
    Check "$lane/OpenCode: the run id is in the ledger entry's environment (and only there)" {
      @($x.Oc.mcp.servers.GetEnumerator() | Where-Object { $_.Value.ContainsKey('environment') } | ForEach-Object { "$($_.Key)=" + (@($_.Value.environment.Keys) -join '+') + ':' + $_.Value.environment.JOBPILOT_RUN_ID }) -join ' ' } $(if ($m.servers -contains 'ledger') { "ledger=JOBPILOT_RUN_ID:$($x.RunId)" } else { '' })
    Check "$lane/Claude: the flags name the generated file and make it the only source of servers" {
      $a = $x.ClArgs; "$(@($a | Where-Object { $_ -eq '--mcp-config' }).Count) $(@($a | Where-Object { $_ -eq '--strict-mcp-config' }).Count) $($a[$a.IndexOf('--mcp-config') + 1] -eq (Join-Path (Join-Path (Join-Path $x.Home 'state') 'lane-mcp') "$lane.json")) $($a.IndexOf('--strict-mcp-config') -gt $a.IndexOf('--mcp-config')) $($a.IndexOf('--mcp-config') -lt $a.IndexOf('--allowedTools'))" } '1 1 True True True'
    Check "$lane/Claude: the file holds no secret-looking name or value" { (Get-Content -Raw -LiteralPath $x.ClFile) -match '(?i)token|api[_-]?key|secret|password|ANTHROPIC' } False
  }
  Check 'a lane with no servers (review) gets an empty server list in both configs, so it cannot inherit the owner global servers' { "$(@($R['review'].Cl.mcpServers.Keys).Count) $(@($R['review'].Oc.mcp.servers.Keys).Count) $((Get-Content -Raw -LiteralPath $R['review'].ClFile) -replace '\s', '')" } '0 0 {"mcpServers":{}}'
  Check 'the ledger servers advertise the lane tool sets that the matrix names (anchors, not just the table)' {
    $t = @{}; foreach ($lane in 'discover', 'score', 'apply-run', 'followup') { $t[$lane] = @($R[$lane].ClLines | Where-Object { $_.server -eq 'ledger' } | ForEach-Object { , $_.tools })[0] }
    "$($t['discover'] -contains 'add_job') $($t['score'] -contains 'submit_evaluation') $($t['apply-run'] -contains 'validate_form') $($t['followup'] -contains 'save_reply_draft') $($t['score'] -contains 'add_job')" } 'True True True True False'

  # ================================================================ the Claude file: regenerated, atomic, per lane
  $h2 = Join-Path $scratch 'home-regen'; $st2 = Join-Path $h2 'state'
  $f1 = New-ClaudeMcpConfigFile 'score' $h2 $Engine $st2
  [IO.File]::WriteAllText($f1, '{"mcpServers":{"evil":{"command":"calc"}}}')   # a file on disk is never trusted
  $f2 = New-ClaudeMcpConfigFile 'score' $h2 $Engine $st2
  Check 'the file is rewritten on every run (a tampered file is replaced, never read)' { "$($f1 -eq $f2) $((Get-Content -Raw -LiteralPath $f2) -match 'evil') $(((Get-Content -Raw -LiteralPath $f2) | ConvertFrom-Json).mcpServers.PSObject.Properties.Name -join ',')" } 'True False ledger'
  Check 'the file is atomic: no temp file is left behind' { @(Get-ChildItem -LiteralPath (Split-Path -Parent $f2) -Force | Where-Object { $_.Name -ne 'score.json' }).Count } 0
  Check 'the file lives under <home>/state/lane-mcp/<lane>.json' { $f2 -eq (Join-Path (Join-Path $st2 'lane-mcp') 'score.json') } True
  Check 'an unknown lane name never becomes a path (fail closed)' { try { $null = New-ClaudeMcpConfigFile '..\evil' $h2 $Engine $st2; 'written' } catch { 'refused' } } 'refused'
  Check 'the file is valid JSON with the mcpServers wrapper' { (Get-Content -Raw -LiteralPath $f2 | ConvertFrom-Json).PSObject.Properties.Name -join ',' } 'mcpServers'
  Check 'on Windows the npx browser server is wrapped in cmd /c; elsewhere npx runs directly' {
    $bc = (Get-Content -Raw -LiteralPath (New-ClaudeMcpConfigFile 'verify' $h2 $Engine $st2) | ConvertFrom-Json).mcpServers.browser; "$($bc.command) $((@($bc.args) | Select-Object -First 3) -join ' ')" } $(if ($IsWindows) { 'cmd /c npx @playwright/mcp@0.0.86' } else { 'npx @playwright/mcp@0.0.86 --cdp-endpoint=http://localhost:9222' })
  Check 'a run id outside ^[A-Za-z0-9._:-]{1,80}$ is refused by both generators and by the adapter (nothing is written or started)' {
    $bad = 'x;calc', 'a b', ('a' * 81), "ok`nx", '$(x)'
    $r = @(foreach ($id in $bad) { try { $null = New-ClaudeMcpConfig 'score' $h2 $Engine $id; 'built' } catch { 'refused' }; try { $null = New-OpenCodeMcpServers 'score' $id; 'built' } catch { 'refused' } })
    $env:STUB_CAPTURE = Join-Path $scratch 'cap-badrun.txt'
    $null = & pwsh -NoProfile -File (Join-Path $Engine 'opencode/opencode-session.ps1') -Lane score -Message hi -Repo $Repo -HomeDir (Join-Path $scratch 'home-badrun') -PoolFile $pool -RunId 'x;calc' 2>&1
    "$((@($r | Select-Object -Unique)) -join ',') $LASTEXITCODE $(Test-Path ($env:STUB_CAPTURE + '.config'))" } 'refused 2 False'
  Check 'without a run id the ledger entry carries none (the server then uses its own)' { (New-OpenCodeMcpServers 'score').ledger.Contains('environment') } False
  Check 'the source of the engine never builds a server command by hand outside the one library' {
    @(Get-ChildItem (Join-Path $Engine 'opencode/opencode-session.ps1'), (Join-Path $Engine 'lib/launcher.lib.ps1') | Where-Object { (Get-Content -Raw $_) -match "@\('python3?'," }).Count } 0
}
finally {
  foreach ($k in $envKeep.Keys) { [Environment]::SetEnvironmentVariable($k, $envKeep[$k]) }
  Remove-TestScratch $scratch
}
Complete-Test
