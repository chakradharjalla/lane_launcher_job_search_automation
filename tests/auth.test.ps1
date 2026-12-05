#Requires -Version 7.0
# Tests for engine/lib/auth.lib.ps1 with fake values only: child-only token injection, the API-key refusal, the stand-down marker, and that no token text is ever written
# to disk or output by the library.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/auth.lib.ps1')
$scratch = New-TestScratch 'auth'
$fake = ('sk-' + 'ant-' + 'oat01-') + ('FAKE' * 12)   # built at run time so no key-shaped literal sits in the repo
$saved = @{}; foreach ($n in 'JOBPILOT_HOME', 'JOBPILOT_CLAUDE_TOKEN', 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_OAUTH_TOKEN') { $saved[$n] = [Environment]::GetEnvironmentVariable($n); Remove-Item "Env:$n" -ErrorAction SilentlyContinue }
$env:JOBPILOT_HOME = Join-Path $scratch 'home'
try {
  # ---- the token source
  Check 'no token configured: null' { $null -eq (Get-LaneToken) } 'True'
  $env:JOBPILOT_CLAUDE_TOKEN = "  $fake  "
  Check 'token read from the owner environment and trimmed' { Get-LaneToken } $fake
  Check 'a provider scriptblock is honoured (keyring command)' { Get-LaneToken { 'from-keyring' } } 'from-keyring'
  Check 'a secure string provider is read' { Get-LaneToken { ConvertTo-SecureString 'sec' -AsPlainText -Force } } 'sec'
  Check 'a provider that throws means no token, not a crash' { $null -eq (Get-LaneToken { throw 'keyring locked' }) } 'True'
  Check 'a blank token is no token' { $null -eq (Get-LaneToken { '   ' }) } 'True'

  # ---- child-only injection
  $env:ANTHROPIC_API_KEY = 'fake-api-key'
  $psi = [Diagnostics.ProcessStartInfo]::new('pwsh')
  $psi.Environment['ANTHROPIC_API_KEY'] = 'fake-api-key'
  Add-LaneTokenToStartInfo $psi $fake 'max'
  Check 'the token reaches the child start info' { $psi.Environment['CLAUDE_CODE_OAUTH_TOKEN'] } $fake
  Check 'the child never keeps an API key variable' { $psi.Environment.ContainsKey('ANTHROPIC_API_KEY') } 'False'
  Check 'the launcher process environment is untouched by injection' { [string][Environment]::GetEnvironmentVariable('CLAUDE_CODE_OAUTH_TOKEN') } ''
  $psiG = [Diagnostics.ProcessStartInfo]::new('pwsh'); $psiG.Environment['ANTHROPIC_AUTH_TOKEN'] = 'fake-gateway-key'
  Add-LaneTokenToStartInfo $psiG $fake 'gateway'
  Check 'gateway child keeps the gateway key and gets no plan token' { "$($psiG.Environment['ANTHROPIC_AUTH_TOKEN']) $($psiG.Environment.ContainsKey('CLAUDE_CODE_OAUTH_TOKEN'))" } 'fake-gateway-key False'
  $psiG2 = [Diagnostics.ProcessStartInfo]::new('pwsh'); $psiG2.Environment['ANTHROPIC_API_KEY'] = 'k'
  Add-LaneTokenToStartInfo $psiG2 $fake 'gateway'
  Check 'gateway child still never keeps ANTHROPIC_API_KEY' { $psiG2.Environment.ContainsKey('ANTHROPIC_API_KEY') } 'False'

  # ---- refuse to start on an API key
  Check 'an API key variable is a conflict, named without its value' { (Get-ApiKeyConflict 'max') -join ',' } 'ANTHROPIC_API_KEY'
  Check 'the conflict list never holds the value' { (Get-ApiKeyConflict 'max') -join ',' -match 'fake-api-key' } 'False'
  Remove-Item Env:ANTHROPIC_API_KEY
  Check 'no key variable: no conflict' { @(Get-ApiKeyConflict 'max').Count } '0'
  $env:ANTHROPIC_AUTH_TOKEN = 'fake-gateway-key'
  Check 'ANTHROPIC_AUTH_TOKEN conflicts on max' { (Get-ApiKeyConflict 'max') -join ',' } 'ANTHROPIC_AUTH_TOKEN'
  Check 'ANTHROPIC_AUTH_TOKEN is the gateway key, so it is fine on the gateway backend' { @(Get-ApiKeyConflict 'gateway').Count } '0'
  $env:ANTHROPIC_API_KEY = 'x'
  Check 'ANTHROPIC_API_KEY conflicts even on the gateway backend' { (Get-ApiKeyConflict 'gateway') -join ',' } 'ANTHROPIC_API_KEY'
  Remove-Item Env:ANTHROPIC_API_KEY, Env:ANTHROPIC_AUTH_TOKEN
  $env:CLAUDE_CODE_USE_BEDROCK = '1'
  Check 'a cloud-provider switch is a conflict' { (Get-ApiKeyConflict 'max') -join ',' } 'CLAUDE_CODE_USE_BEDROCK'
  Remove-Item Env:CLAUDE_CODE_USE_BEDROCK

  # ---- state and fingerprint
  $st = Get-AuthState -Status { '{"loggedIn": false}' }
  Check 'token mode when a token is configured' { "$($st.Mode) $($st.Level)" } 'token ok'
  Check 'the fingerprint is a short hash, not the token' { $st.Fingerprint -match '^token:[0-9a-f]{12}$' -and -not $st.Fingerprint.Contains($fake) } 'True'
  Remove-Item Env:JOBPILOT_CLAUDE_TOKEN
  Check 'no token and logged out: fail' { $s = Get-AuthState -Status { '{"loggedIn": false}' }; "$($s.Mode) $($s.Level)" } 'login fail'
  Check 'no token and logged in: ok' { $s = Get-AuthState -Status { '{"loggedIn": true}' }; "$($s.Mode) $($s.Level)" } 'login ok'
  Check 'a status command that throws is logged out' { (Get-AuthState -Status { throw 'no claude' }).Level } 'fail'

  # ---- failure text and the fast-failure rule
  Check 'failure text: Failed to authenticate' { Test-AuthFailureText 'API Error: Failed to authenticate. 401' } 'True'
  Check 'failure text: ordinary output' { Test-AuthFailureText 'All done, 3 jobs scored' } 'False'
  Check 'a fast non-zero run with the text is an auth failure' { Test-RunAuthFailed 1 $false 12 'Not logged in' } 'True'
  Check 'a long run that merely quotes the phrase is not' { Test-RunAuthFailed 1 $false 900 'Not logged in' } 'False'
  Check 'a timed-out run is not' { Test-RunAuthFailed 1 $true 12 'Not logged in' } 'False'
  Check 'an exit-0 run is not' { Test-RunAuthFailed 0 $false 12 'Not logged in' } 'False'

  # ---- stand-down marker
  $sd = Join-Path $scratch 'state'
  $fp = Get-AuthFingerprint $fake
  Set-AuthDown $fp $sd
  Check 'marker applies to the same credential' { Test-AuthDown ([pscustomobject]@{ Fingerprint = $fp }) $sd } 'True'
  Check 'marker lifts when the credential changes' { Test-AuthDown ([pscustomobject]@{ Fingerprint = (Get-AuthFingerprint 'another-fake') }) $sd } 'False'
  Set-AuthDown $fp $sd 'gateway-down.txt'
  Check 'a named marker is a separate file' { "$((Get-AuthDown $sd 'gateway-down.txt').Fingerprint) $(Test-Path (Join-Path $sd 'gateway-down.txt'))" } "$fp True"
  Clear-AuthDown $sd 'gateway-down.txt'
  Check 'clearing one marker leaves the other' { "$(Test-Path (Join-Path $sd 'gateway-down.txt')) $(Test-Path (Join-Path $sd 'auth-down.txt'))" } 'False True'
  Set-Content -LiteralPath (Join-Path $sd 'auth-down.txt') -Value ($fp, (Get-Date).AddHours(-7).ToString('o'))
  Check 'a marker older than the window no longer applies' { Test-AuthDown ([pscustomobject]@{ Fingerprint = $fp }) $sd } 'False'
  Check 'a one-line marker file reads as no marker' { Set-Content -LiteralPath (Join-Path $sd 'auth-down.txt') -Value 'x'; $null -eq (Get-AuthDown $sd) } 'True'

  # ---- no token text on disk or in output, whatever the library does
  $env:JOBPILOT_CLAUDE_TOKEN = $fake
  $out = @(
    (Get-AuthState -Status { '{"loggedIn": true}' } | Out-String), (Get-LaneToken | ForEach-Object { Get-AuthFingerprint $_ }), (Get-ApiKeyConflict 'max' | Out-String),
    (Protect-Text "request failed with token $fake in header"), (Protect-Text "Authorization: Bearer $fake")
  ) -join "`n"
  Set-AuthDown (Get-AuthFingerprint (Get-LaneToken)) $sd 'auth-down.txt'
  Check 'no output of the library holds the token' { $out.Contains($fake) } 'False'
  Check 'Protect-Text redacts a token-shaped value' { (Protect-Text "x $fake y") -match 'redacted' } 'True'
  Check 'no file under the scratch home holds the token' { @(Get-ChildItem -LiteralPath $scratch -Recurse -File | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -like "*$fake*" }).Count } '0'
  Check 'the library source never writes the token (no file write takes a token variable)' { (Get-Content -Raw (Join-Path $PSScriptRoot '../engine/lib/auth.lib.ps1')) -match '(?i)WriteAllText\([^)]*\$tok|Set-Content[^\r\n]*\$tok|Out-File[^\r\n]*\$tok|Add-Content[^\r\n]*\$tok' } 'False'
  Check 'no engine file holds the fake token' { @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../engine') -Recurse -File -Exclude '*.test.ps1' -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' -and (Get-Content -Raw -LiteralPath $_.FullName -ErrorAction SilentlyContinue) -like "*$fake*" }).Count } '0'

  # ---- settings files never hold a key
  $settingsDir = Join-Path $PSScriptRoot '../engine/settings'
  $files = @(Get-ChildItem -LiteralPath $settingsDir -Filter '*.json' -File)
  Check 'the safe settings file and the gateway example are shipped' { (($files.Name | Sort-Object) -join ',') } 'lane-settings.gateway.example.json,lane-settings.safe.json'
  foreach ($f in $files) {
    $t = Get-Content -Raw -LiteralPath $f.FullName
    Check "$($f.Name) is valid JSON" { $null -ne ($t | ConvertFrom-Json) } 'True'
    Check "$($f.Name) holds no key-looking string" { $t -match '(?i)sk-[a-z0-9_-]{8,}|glpat-|ghp_|xox[bap]-|AKIA[0-9A-Z]{12}|[A-Za-z0-9+/_-]{32,}' } 'False'
    Check "$($f.Name) holds no key-bearing variable name" { $t -match '(?i)API_KEY|AUTH_TOKEN|OAUTH_TOKEN|SECRET|PASSWORD' } 'False'
  }
  Check 'the safe file disables plugins and sets no env at all' { $j = Get-Content -Raw (Join-Path $settingsDir 'lane-settings.safe.json') | ConvertFrom-Json; "$(@($j.enabledPlugins.PSObject.Properties | Where-Object { $_.Value -ne $false }).Count) $($j.PSObject.Properties.Name -contains 'env')" } '0 False'
  Check 'the gateway example swaps only the base URL' { $j = Get-Content -Raw (Join-Path $settingsDir 'lane-settings.gateway.example.json') | ConvertFrom-Json; ($j.env.PSObject.Properties.Name -join ',') } 'ANTHROPIC_BASE_URL'
  Check 'the gateway example keeps every plugin the safe file disables' { $a = Get-Content -Raw (Join-Path $settingsDir 'lane-settings.safe.json') | ConvertFrom-Json; $b = Get-Content -Raw (Join-Path $settingsDir 'lane-settings.gateway.example.json') | ConvertFrom-Json; (($a.enabledPlugins | ConvertTo-Json -Compress) -eq ($b.enabledPlugins | ConvertTo-Json -Compress)) } 'True'
  Check 'the gateway example URL is a loopback address' { (Get-Content -Raw (Join-Path $settingsDir 'lane-settings.gateway.example.json') | ConvertFrom-Json).env.ANTHROPIC_BASE_URL -match '^http://127\.0\.0\.1[:/]' } 'True'
}
finally {
  foreach ($n in $saved.Keys) { if ($null -eq $saved[$n]) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } else { [Environment]::SetEnvironmentVariable($n, $saved[$n]) } }
  Remove-TestScratch $scratch
}
Complete-Test
