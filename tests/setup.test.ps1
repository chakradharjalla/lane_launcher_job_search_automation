#Requires -Version 7.0
# First-run machinery: setup.ps1, setup.sh, engine/init-home.ps1, engine/start-browser.ps1 and the templates.
# Nothing here installs anything, starts Chrome, touches the real home or the real repo: every probe is injected, the home is a temp folder
# and the repo is a temp copy of just the files setup reads.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$env:NO_COLOR = '1'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$setupPs1 = Join-Path $root 'setup.ps1'; $setupSh = Join-Path $root 'setup.sh'
$initHome = Join-Path $root 'engine/init-home.ps1'; $startBrowser = Join-Path $root 'engine/start-browser.ps1'
$tmp = New-TestScratch 'setup'
$savedHome = $env:JOBPILOT_HOME; $env:JOBPILOT_HOME = $null

# the files the machinery reads from a checkout
$repoFiles = 'templates/profile/answers.example.yaml', 'templates/profile/preferences.example.yaml', 'templates/profile/resume.example.md',
  'engine/discover.example.json', 'engine/lane-backend.example.txt', 'engine/opencode/models.example.txt', 'engine/opencode/models.terms.example.md'
function New-FakeRepo([string[]]$Skip = @()) {
  $r = Join-Path $tmp ('repo' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  foreach ($rel in $repoFiles) {
    if ($rel -in $Skip) { continue }
    $dst = Join-Path $r $rel; $null = New-Item -ItemType Directory -Force -Path (Split-Path $dst)
    Copy-Item -LiteralPath (Join-Path $root $rel) -Destination $dst
  }
  Set-Content -LiteralPath (Join-Path $r 'README.md') "Register and enable: pwsh -NoProfile -File engine/register/register-task.ps1 -Lane discover -Enable`n"
  $r
}
function Get-Snapshot([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir)) { return 'absent' }
  # a directory's own mtime is updated lazily by NTFS, so only its existence counts; files count by size and mtime
  (Get-ChildItem -LiteralPath $Dir -Recurse -Force | Sort-Object FullName | ForEach-Object { if ($_.PSIsContainer) { "$($_.FullName)/" } else { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" } }) -join "`n"
}
function Invoke-Captured([scriptblock]$Block) {
  $all = @(& $Block *>&1)
  $lines = @($all | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { "$($_.MessageData)" } elseif ($_ -is [string]) { $_ } })
  $res = @($all | Where-Object { $_ -isnot [Management.Automation.InformationRecord] -and $_ -isnot [string] })
  [pscustomobject]@{ Text = ($lines -join "`n"); Result = $(if ($res.Count) { $res[-1] } else { $null }) }
}
function Invoke-Child([string]$Script, [string[]]$ScriptArgs) {
  $o = & pwsh -NoProfile -File $Script @ScriptArgs 2>&1 | Out-String
  [pscustomobject]@{ Text = $o; ExitCode = $LASTEXITCODE }
}

# ================================================================== engine/init-home.ps1
$repo1 = New-FakeRepo; $home1 = Join-Path $tmp 'home1'
$r1 = Invoke-Child $initHome @('-Home', $home1, '-RepoRoot', $repo1)
Check 'init-home: first run exits 0' { $r1.ExitCode } '0'
foreach ($d in 'profile', 'briefs', 'staging', 'screenshots', 'confirmations', 'state', 'logs', 'drafts', 'postings') {
  Check "init-home: creates $d/" { Test-Path -LiteralPath (Join-Path $home1 $d) -PathType Container } 'True'
}
$copies = [ordered]@{
  'profile/answers.yaml'     = 'templates/profile/answers.example.yaml'
  'profile/preferences.yaml' = 'templates/profile/preferences.example.yaml'
  'profile/resume.md'        = 'templates/profile/resume.example.md'
  'discover.json'            = 'engine/discover.example.json'
  'state/lane-backend.txt'   = 'engine/lane-backend.example.txt'
}
foreach ($k in $copies.Keys) {
  Check "init-home: $k is a copy of $($copies[$k])" { (Get-Content -Raw -LiteralPath (Join-Path $home1 $k)) -ceq (Get-Content -Raw -LiteralPath (Join-Path $root $copies[$k])) } 'True'
}
# F14: the template's placeholder ids look like real models, so a first run could try one that does not exist. The copy ships them commented out.
$mtTemplate = @(Get-Content -LiteralPath (Join-Path $root 'engine/opencode/models.example.txt'))
$mtCopy = @(Get-Content -LiteralPath (Join-Path $repo1 'engine/opencode/models.txt'))
$mtIds = @($mtTemplate | Where-Object { $_ -match '^# (opencode|opencode-go|openrouter|ollama)/\S+$' })
Check 'init-home: the template really lists model ids, every one of them commented out as "# id" (so the next checks are not vacuous)' { "$($mtIds.Count -gt 0)/$(@($mtTemplate | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') }).Count)" } 'True/0'
Check 'init-home: a live model line in the template is still commented out in the copy' { $repoL = New-FakeRepo; Add-Content -LiteralPath (Join-Path $repoL 'engine/opencode/models.example.txt') -Value 'ollama/live-one:7b'; $null = Invoke-Child $initHome @('-Home', (Join-Path $tmp 'homeL'), '-RepoRoot', $repoL); $c = @(Get-Content -LiteralPath (Join-Path $repoL 'engine/opencode/models.txt')); "$($c -ccontains '# ollama/live-one:7b')/$(@($c | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') }).Count)" } 'True/0'
Check 'init-home: models.txt has no model line that is not commented out' { @($mtCopy | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') }).Count } '0'
Check 'init-home: models.txt keeps every template line, the model ids as "# id"' { @($mtTemplate | Where-Object { $mtCopy -cnotcontains $_ }).Count } '0'
Check 'init-home: models.txt starts with a one-line explanation that nothing runs until a line is un-commented' { ($mtCopy[0] -match '^# ') -and ($mtCopy[0] -match '(?i)commented out') -and ($mtCopy[0] -match '(?i)nothing runs') -and ($mtCopy[1] -ceq $mtTemplate[0]) } 'True'
Check 'init-home: models.txt is written with LF line ends' { -not ([IO.File]::ReadAllBytes((Join-Path $repo1 'engine/opencode/models.txt')) -contains 13) } 'True'
Check 'init-home: an existing models.txt is never changed' { $repoK = New-FakeRepo; $mk = Join-Path $repoK 'engine/opencode/models.txt'; Set-Content -LiteralPath $mk -Value "ollama/mine:7b`n" -NoNewline; $null = Invoke-Child $initHome @('-Home', (Join-Path $tmp 'homeK'), '-RepoRoot', $repoK); (Get-Content -Raw -LiteralPath $mk) } "ollama/mine:7b`n"
$bk = Join-Path $root 'engine/lib/backend.lib.ps1'
$probe = Join-Path $tmp 'pool-probe.ps1'
Set-Content -LiteralPath $probe -Value @'
param($Lib, $Pool)
. $Lib
$p = Get-OpencodePool $Pool
"$(@($p.Usable).Count)/$(@($p.Rejected).Count)/$(Get-LaneRefusalCause 'score' @($p.Usable))/$(Get-LaneRefusalCause 'apply-run' @($p.Usable))"
'@
$pool = & pwsh -NoProfile -File $probe $bk (Join-Path $repo1 'engine/opencode/models.txt') 2>&1 | Out-String
Check 'init-home: the all-commented models.txt is an empty pool, not a rejected or an open one: no usable model, nothing rejected, the refusal cause is the existing opencode-no-model' { $pool.Trim() } '0/0/opencode-no-model/opencode-no-model'
Check 'init-home: engine/opencode/models.terms.md is created in the repo from the terms template' { (Get-Content -Raw -LiteralPath (Join-Path $repo1 'engine/opencode/models.terms.md')) -ceq (Get-Content -Raw -LiteralPath (Join-Path $root 'engine/opencode/models.terms.example.md')) } 'True'
Check 'init-home: the first run prints "created" for the files' { @($r1.Text -split "`n" | Where-Object { $_ -match '^\s*created\s+.*answers\.yaml' }).Count } '1'
Check 'init-home: says what it did to permissions' { $r1.Text -match '(?i)permissions' } 'True'
if ($IsWindows) { Check 'init-home: on Windows it says the default ACL was left alone' { $r1.Text -match '(?i)default ACL' } 'True' }
else { Check 'init-home: on Mac/Linux the home folder is mode 700' { ([IO.File]::GetUnixFileMode($home1) -band 0x1FF) -eq 448 } 'True' }

# idempotent, never overwrites, never deletes
[IO.File]::WriteAllText((Join-Path $home1 'profile/answers.yaml'), "contact:`n  first: Mine`n")
[IO.File]::WriteAllText((Join-Path $home1 'keep-me.txt'), "precious`n")
[IO.File]::WriteAllText((Join-Path $home1 'profile/preferences.yaml'), '')
$before = Get-Snapshot $home1; $beforeRepo = Get-Snapshot $repo1
Start-Sleep -Milliseconds 1100
$r2 = Invoke-Child $initHome @('-Home', $home1, '-RepoRoot', $repo1)
Check 'init-home: second run exits 0' { $r2.ExitCode } '0'
Check 'init-home: second run changes nothing (no file or mtime touched)' { (Get-Snapshot $home1) -ceq $before -and (Get-Snapshot $repo1) -ceq $beforeRepo } 'True'
Check 'init-home: a file with content is never overwritten' { Get-Content -Raw -LiteralPath (Join-Path $home1 'profile/answers.yaml') } "contact:`n  first: Mine`n"
Check 'init-home: an existing empty file is left alone and called out' { ((Get-Item -LiteralPath (Join-Path $home1 'profile/preferences.yaml')).Length -eq 0) -and ($r2.Text -match '(?i)empty') } 'True'
Check 'init-home: nothing is deleted' { Get-Content -Raw -LiteralPath (Join-Path $home1 'keep-me.txt') } "precious`n"
Check 'init-home: second run prints "already existed" and no "created"' { (($r2.Text -match 'already existed') -and -not ($r2.Text -match '(?m)^\s*created\s')) } 'True'

# -PlanOnly
$home2 = Join-Path $tmp 'home2'; $repo2 = New-FakeRepo
$p = Invoke-Child $initHome @('-Home', $home2, '-RepoRoot', $repo2, '-PlanOnly')
Check 'init-home -PlanOnly: exits 0 and creates nothing' { ($p.ExitCode -eq 0) -and -not (Test-Path -LiteralPath $home2) -and -not (Test-Path -LiteralPath (Join-Path $repo2 'engine/opencode/models.txt')) } 'True'
Check 'init-home -PlanOnly: prints "would create" for the files' { $p.Text -match '(?m)^\s*would create\s+.*answers\.yaml' } 'True'

# home resolution
$home3 = Join-Path $tmp 'home3'; $env:JOBPILOT_HOME = $home3
$e = Invoke-Child $initHome @('-RepoRoot', (New-FakeRepo))
Check 'init-home: honours JOBPILOT_HOME when -Home is not given' { (Test-Path -LiteralPath (Join-Path $home3 'profile/answers.yaml')) } 'True'
$home4 = Join-Path $tmp 'home4'; $snap3 = Get-Snapshot $home3
$null = Invoke-Child $initHome @('-Home', $home4, '-RepoRoot', (New-FakeRepo))
Check 'init-home: -Home wins over JOBPILOT_HOME' { (Test-Path -LiteralPath (Join-Path $home4 'profile')) -and ((Get-Snapshot $home3) -ceq $snap3) } 'True'
$env:JOBPILOT_HOME = $null

# refusals
$repo5 = New-FakeRepo
$r5 = Invoke-Child $initHome @('-Home', (Join-Path $repo5 'inside'), '-RepoRoot', $repo5)
Check 'init-home: refuses a home inside the repo checkout (exit 1, creates nothing)' { ($r5.ExitCode -eq 1) -and -not (Test-Path -LiteralPath (Join-Path $repo5 'inside')) -and ($r5.Text -match '(?i)outside') } 'True'
$repo6 = New-FakeRepo -Skip @('templates/profile/resume.example.md'); $home6 = Join-Path $tmp 'home6'
$r6 = Invoke-Child $initHome @('-Home', $home6, '-RepoRoot', $repo6)
Check 'init-home: a missing template is exit 1 and names the file' { ($r6.ExitCode -eq 1) -and ($r6.Text -match 'resume\.example\.md') } 'True'
Check 'init-home: the other files are still created when one template is missing' { Test-Path -LiteralPath (Join-Path $home6 'profile/answers.yaml') } 'True'

# ================================================================== the templates
$ans = Get-Content -Raw -LiteralPath (Join-Path $root 'templates/profile/answers.example.yaml')
Check 'templates: answers uses only example identities' { ($ans -match 'ann@example\.com') -and ($ans -match 'Ann') -and ($ans -match '\+1 555 0100') } 'True'
Check 'templates: answers has no real-looking email outside example.com' { [regex]::Matches($ans, '[\w.+-]+@[\w.-]+') | Where-Object { $_.Value -notmatch '@example\.com$' } | Measure-Object | ForEach-Object Count } '0'
Check 'templates: every gated namespace is present' { @('work_authorization', 'sponsorship', 'salary', 'demographics', 'disability', 'veteran', 'criminal_history', 'clearance', 'legal', 'relocation' | Where-Object { $ans -notmatch "(?m)^$_`:\s*(#.*)?$" }).Count } '0'
Check 'templates: answers says a null means the engine will ask' { $ans -match '(?i)null means.*ASK' } 'True'
Check 'templates: preferences carries the 4.0 minimum fit score' { (Get-Content -Raw -LiteralPath (Join-Path $root 'templates/profile/preferences.example.yaml')) -match '(?m)^minimum_fit_score: 4\.0\b' } 'True'
Check 'templates: resume template tells the tailor rule (one fact per line)' { (Get-Content -Raw -LiteralPath (Join-Path $root 'templates/profile/resume.example.md')) -match '(?i)one fact per line' } 'True'
Check 'templates/README.md explains each template and the YAML rules' { $t = Get-Content -Raw -LiteralPath (Join-Path $root 'templates/README.md'); @('answers.example.yaml', 'preferences.example.yaml', 'resume.example.md', 'discover.example.json', 'tabs', 'null' | Where-Object { $t -notmatch [regex]::Escape($_) }).Count } '0'
Check 'templates/.gitignore re-includes the profile folder and the resume template' { $g = Get-Content -Raw -LiteralPath (Join-Path $root 'templates/.gitignore'); ($g -match '(?m)^!profile/\r?$') -and ($g -match '(?m)^!resume\.example\.md\r?$') } 'True'

# ================================================================== engine/start-browser.ps1
. Import-UnderTest $startBrowser
$bh = Join-Path $tmp 'bhome'
$noDefaults = @{ DefaultProfileDirs = { @('/nonexistent/default-chrome') } }
function BP([hashtable]$Over = @{}, [string]$HomeDir = $bh, [int]$Port = 9222, [string]$Chrome = 'chrome-fake') {
  $p = @{ Os = { 'linux' }; PortOpen = { param($n) $false }; ChromeCommandLines = { @() }; ListenAddresses = { param($n) @('127.0.0.1') }; DefaultProfileDirs = { @('/nonexistent/default-chrome') } }
  foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
  Get-BrowserPlan -HomeDir $HomeDir -Port $Port -ChromePath $Chrome -Probe $p
}
$plan = BP
Check 'start-browser: the command carries the debug port' { $plan.CommandLine -match '--remote-debugging-port=9222' } 'True'
Check 'start-browser: the command carries the dedicated user-data-dir under the home' { $plan.CommandLine.Contains('--user-data-dir=') -and $plan.CommandLine.Contains((Join-Path $bh 'chrome-profile')) } 'True'
Check 'start-browser: no-first-run and no-default-browser-check' { ($plan.CommandLine -match '--no-first-run') -and ($plan.CommandLine -match '--no-default-browser-check') } 'True'
Check 'start-browser: never passes --remote-debugging-address (recent Chrome ignores it) or --profile-directory' { $plan.CommandLine -match 'remote-debugging-address|profile-directory' } 'False'
Check 'start-browser: the command names none of the default Chrome profile locations' { $plan.CommandLine -match '(?i)User Data|Application Support|\.config[/\\](google-chrome|chromium)' } 'False'
Check 'start-browser: a custom port is used' { (BP -Port 9333).CommandLine -match '--remote-debugging-port=9333' } 'True'
Check 'start-browser: the exe is the one given' { $plan.Exe } 'chrome-fake'
Check 'start-browser: refuses a home whose chrome-profile IS a default Chrome profile folder' { (BP @{ DefaultProfileDirs = { @((Join-Path $bh 'chrome-profile')) } }).Problem -match '(?i)normal Chrome profile' } 'True'
Check 'start-browser: refuses a chrome-profile inside a default Chrome profile folder' { (BP @{ DefaultProfileDirs = { @($bh) } }).Problem -match '(?i)normal Chrome profile' } 'True'
Check 'start-browser: Chrome not found is a Problem with how to install it' { (BP -Chrome '' @{ Os = { 'linux' }; Command = { param($n) $null }; FileExists = { param($f) $false } }).Problem -match '(?i)Chrome was not found' } 'True'

# finding Chrome per OS
$none = { param($x) $false }
Check 'find-chrome: Windows reads the registry App Paths value first' { Find-ChromePath @{ Os = { 'windows' }; RegistryValue = { param($k) 'C:\reg\chrome.exe' }; FileExists = { param($f) $f -eq 'C:\reg\chrome.exe' }; Env = { param($n) $null }; Command = { param($n) $null } } } 'C:\reg\chrome.exe'
Check 'find-chrome: Windows falls back to Program Files' { Find-ChromePath @{ Os = { 'windows' }; RegistryValue = { param($k) $null }; FileExists = { param($f) $f -eq 'C:\pf\Google\Chrome\Application\chrome.exe' }; Env = { param($n) if ($n -eq 'ProgramFiles') { 'C:\pf' } }; Command = { param($n) $null } } } 'C:\pf\Google\Chrome\Application\chrome.exe'
Check 'find-chrome: Windows falls back to LocalAppData' { Find-ChromePath @{ Os = { 'windows' }; RegistryValue = { param($k) $null }; FileExists = { param($f) $f -eq 'C:\la\Google\Chrome\Application\chrome.exe' }; Env = { param($n) if ($n -eq 'LOCALAPPDATA') { 'C:\la' } }; Command = { param($n) $null } } } 'C:\la\Google\Chrome\Application\chrome.exe'
Check 'find-chrome: macOS looks in /Applications' { Find-ChromePath @{ Os = { 'macos' }; FileExists = { param($f) $f -eq '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' }; Env = { param($n) $null }; Command = { param($n) $null } } } '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
Check 'find-chrome: Linux tries google-chrome before chromium' { Find-ChromePath @{ Os = { 'linux' }; FileExists = $none; Env = { param($n) $null }; Command = { param($n) if ($n -in 'google-chrome', 'chromium') { "/usr/bin/$n" } } } } '/usr/bin/google-chrome'
Check 'find-chrome: Linux falls back to chromium' { Find-ChromePath @{ Os = { 'linux' }; FileExists = $none; Env = { param($n) $null }; Command = { param($n) if ($n -eq 'chromium') { '/usr/bin/chromium' } } } } '/usr/bin/chromium'
Check 'find-chrome: nothing found is $null' { $null -eq (Find-ChromePath @{ Os = { 'linux' }; FileExists = $none; Env = { param($n) $null }; Command = { param($n) $null } }) } 'True'

# port state and the run itself
$ourLine = "chrome --remote-debugging-port=9222 --user-data-dir=`"$(Join-Path $bh 'chrome-profile')`" --no-first-run"
function Run-Browser([hashtable]$Over = @{}, [int]$Port = 9222, [switch]$PlanOnly) {
  $script:Started = @()
  $p = @{ Os = { 'linux' }; PortOpen = { param($n) $false }; ChromeCommandLines = { @() }; ListenAddresses = { param($n) @('127.0.0.1') }
    DefaultProfileDirs = { @('/nonexistent/default-chrome') }; HttpVersion = { param($n) '{"Browser":"Chrome/1.2.3"}' }; Sleep = { param($ms) }
    Start = { param($exe, $argLine) $script:Started += "$exe $argLine" } }
  foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
  Invoke-Captured { Invoke-StartBrowser -HomeDir $bh -Port $Port -ChromePath 'chrome-fake' -PlanOnly:$PlanOnly -Probe $p }
}
$ok = Run-Browser
Check 'start-browser: a free port starts Chrome once with the planned command' { ($ok.Result.ExitCode -eq 0) -and ($script:Started.Count -eq 1) -and ($script:Started[0] -match '--remote-debugging-port=9222') -and ($script:Started[0] -match 'chrome-profile') } 'True'
Check 'start-browser: creates the dedicated profile folder inside the home' { Test-Path -LiteralPath (Join-Path $bh 'chrome-profile') -PathType Container } 'True'
Check 'start-browser: says the port is loopback only and verified it' { ($ok.Text -match '127\.0\.0\.1') -and ($ok.Text -match '(?i)this computer only|loopback') } 'True'
Check 'start-browser: tells you to log in once by hand and about Simplify (manual-only, not installed for you)' { ($ok.Text -match '(?i)log in|sign in') -and ($ok.Text -match 'Simplify') -and ($ok.Text -match '(?i)manual-only') } 'True'
Check 'start-browser: says this is not your normal Chrome profile' { $ok.Text -match '(?i)not your normal Chrome' } 'True'
$busy = Run-Browser @{ PortOpen = { param($n) $true }; ChromeCommandLines = { @('chrome --remote-debugging-port=9222 --user-data-dir=/somewhere/else') } }
Check 'start-browser: refuses when the port is used by something that is not this profile (exit 1, nothing started)' { ($busy.Result.ExitCode -eq 1) -and ($script:Started.Count -eq 0) -and ($busy.Text -match '9222') -and ($busy.Text -match '-Port') } 'True'
$busy2 = Run-Browser @{ PortOpen = { param($n) $true } }
Check 'start-browser: refuses when the port is open and no Chrome owns it' { ($busy2.Result.ExitCode -eq 1) -and ($script:Started.Count -eq 0) } 'True'
$ours = Run-Browser @{ PortOpen = { param($n) $true }; ChromeCommandLines = { @($ourLine) } }
Check 'start-browser: when this profile already runs on the port it starts nothing and says it is ready' { ($ours.Result.ExitCode -eq 0) -and ($script:Started.Count -eq 0) -and ($ours.Text -match '(?i)already running') } 'True'
$wide = Run-Browser @{ ListenAddresses = { param($n) @('0.0.0.0') } }
Check 'start-browser: a non-loopback listener is called out loudly' { $wide.Text -match '(?i)NOT loopback|all network' } 'True'
$late = Run-Browser @{ HttpVersion = { param($n) $null } }
Check 'start-browser: Chrome that never opens the port is exit 1 with a reason' { ($late.Result.ExitCode -eq 1) -and ($late.Text -match '(?i)did not open') } 'True'
$po = Run-Browser -PlanOnly
Check 'start-browser -PlanOnly: starts nothing and prints the command' { ($po.Result.ExitCode -eq 0) -and ($script:Started.Count -eq 0) -and ($po.Text -match 'chrome-fake .*--remote-debugging-port=9222 .*--user-data-dir=') } 'True'
$poBusy = Run-Browser -PlanOnly @{ PortOpen = { param($n) $true } }
Check 'start-browser -PlanOnly: says a real run would refuse a busy port, still exit 0' { ($poBusy.Result.ExitCode -eq 0) -and ($poBusy.Text -match '(?i)would refuse') } 'True'

# the real script, -PlanOnly, through a child process, on an unused port
$bhome2 = Join-Path $tmp 'bhome2'
$c = Invoke-Child $startBrowser @('-Home', $bhome2, '-Port', '59222', '-ChromePath', 'chrome-fake', '-PlanOnly')
Check 'start-browser child -PlanOnly: exit 0, prints a command with the dedicated user-data-dir, creates nothing' { ($c.ExitCode -eq 0) -and ($c.Text -match '--remote-debugging-port=59222') -and $c.Text.Contains((Join-Path $bhome2 'chrome-profile')) -and -not (Test-Path -LiteralPath $bhome2) } 'True'
Check 'start-browser child -PlanOnly: never the default profile path' { $c.Text -match '(?i)\\User Data|Application Support|\.config[/\\]google-chrome' } 'False'

# ================================================================== setup.ps1
. Import-UnderTest $setupPs1
$goodWin = @{
  'python --version' = 'Python 3.12.1'; 'node --version' = 'v22.3.0'; 'npx --version' = '10.8.1'; 'git --version' = 'git version 2.45.0'
  'opencode --version' = '1.2.3'; 'ollama --version' = 'ollama version is 0.5.0'; 'ollama list' = "NAME ID SIZE MODIFIED`nlocal-tiny:1b abc123 1.0 GB now"
  'jq --version' = 'jq-1.7'; 'bash --version' = 'GNU bash, version 5.2'; 'winget --version' = 'v1.9.0'
}
$goodMac = @{
  'python3 --version' = 'Python 3.12.1'; 'node --version' = 'v22.3.0'; 'npx --version' = '10.8.1'; 'git --version' = 'git version 2.45.0'
  'opencode --version' = '1.2.3'; 'ollama --version' = 'ollama version is 0.5.0'; 'ollama list' = "NAME ID SIZE MODIFIED`nlocal-tiny:1b abc123 1.0 GB now"
  'jq --version' = 'jq-1.7'; 'bash --version' = 'GNU bash, version 3.2'; 'brew --version' = 'Homebrew 4.4'
}
function With([hashtable]$Base, [hashtable]$Over) { $m = $Base.Clone(); foreach ($k in $Over.Keys) { $m[$k] = $Over[$k] }; $m }
function New-RunProbe([hashtable]$Table) {
  $t = $Table
  { param([string]$Exe, [string[]]$Arguments) $k = (@($Exe) + @($Arguments)) -join ' '
    if ($t.ContainsKey($k)) { $v = $t[$k]; if ($v -is [hashtable]) { [pscustomobject]@{ ExitCode = $v.Code; Output = $v.Out } } else { [pscustomobject]@{ ExitCode = 0; Output = $v } } } else { $null } }.GetNewClosure()
}
function New-Probe([string]$Os = 'windows', [hashtable]$Table = $null, [string[]]$Without = @(), [hashtable]$Over = @{}) {
  $tbl = if ($Table) { $Table.Clone() } else { if ($Os -eq 'windows') { $goodWin.Clone() } else { $goodMac.Clone() } }
  foreach ($k in $Without) { $tbl.Remove($k) }
  $p = @{ Os = { $Os }.GetNewClosure(); PwshVersion = { [version]'7.4.1' }; Run = (New-RunProbe $tbl); ChromePath = { 'chrome-fake' }; RamGb = { 16.0 }; HasGpu = { $false }
    LinuxFamily = { 'debian' }; Ask = { param($q) $script:Asked += $q; $false }; Install = { param($spec) $script:Installed += ($spec.Display); 0 }
    Preflight = { param($h) @('PASS pwsh version 7.4.1', 'WARN api-key SET: EXAMPLE_KEY') }; RefreshPath = { } }
  foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
  $p
}
function Run-Setup([hashtable]$Probe, [hashtable]$Params = @{}, [string]$Repo = '', [string]$HomeDir = '') {
  $script:Asked = @(); $script:Installed = @()
  if (-not $Repo) { $Repo = New-FakeRepo }
  if (-not $HomeDir) { $HomeDir = Join-Path $tmp ('h' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
  $splat = @{ HomeDir = $HomeDir; RepoRoot = $Repo; Probe = $Probe } + $Params
  $r = Invoke-Captured { Invoke-Setup @splat }
  $r | Add-Member -NotePropertyName Home -NotePropertyValue $HomeDir -PassThru | Add-Member -NotePropertyName Repo -NotePropertyValue $Repo -PassThru
}

$g = Run-Setup (New-Probe) @{ SkipPreflight = $true }
Check 'setup: a complete Windows machine exits 0' { $g.Result.ExitCode } '0'
Check 'setup: output has numbered steps' { @(1..7 | Where-Object { $g.Text -notmatch "(?m)^\[$_/7\]" }).Count } '0'
Check 'setup: names the four groups' { @('REQUIRED', 'NEEDED FOR BROWSER LANES', 'NEEDED FOR MODELS', 'OPTIONAL' | Where-Object { $g.Text -notmatch [regex]::Escape($_) }).Count } '0'
Check 'setup: creates the home when not -Check' { Test-Path -LiteralPath (Join-Path $g.Home 'profile/answers.yaml') } 'True'
Check 'setup: writes nothing into the repo except the two git-ignored model files' { $rel = @(Get-ChildItem -LiteralPath $g.Repo -Recurse -File | ForEach-Object { $_.FullName.Substring($g.Repo.Length + 1) -replace '\\', '/' } | Where-Object { $_ -notin $repoFiles -and $_ -ne 'README.md' } | Sort-Object); $rel -join ',' } 'engine/opencode/models.terms.md,engine/opencode/models.txt'

# -Check changes nothing
$repoC = New-FakeRepo; $homeC = Join-Path $tmp 'homeC'
$snapRepo = Get-Snapshot $repoC
$c1 = Run-Setup (New-Probe) @{ Check = $true; SkipPreflight = $true } $repoC $homeC
Check 'setup -Check: exit 0, home not created, repo untouched' { ($c1.Result.ExitCode -eq 0) -and -not (Test-Path -LiteralPath $homeC) -and ((Get-Snapshot $repoC) -ceq $snapRepo) } 'True'
Check 'setup -Check: says nothing was changed and lists what would be created' { ($c1.Text -match '(?i)nothing (was|will be) changed') -and ($c1.Text -match 'would create') } 'True'
$null = Invoke-Child $initHome @('-Home', $homeC, '-RepoRoot', $repoC)
$snapHome = Get-Snapshot $homeC; $snapRepo2 = Get-Snapshot $repoC
Start-Sleep -Milliseconds 1100
$c2 = Run-Setup (New-Probe) @{ Check = $true } $repoC $homeC
Check 'setup -Check on an existing home: no file or mtime changes anywhere' { ((Get-Snapshot $homeC) -ceq $snapHome) -and ((Get-Snapshot $repoC) -ceq $snapRepo2) } 'True'
Check 'setup -Check still runs the preflight (read-only) and shows WARN lines' { $c2.Text -match 'WARN api-key' } 'True'
Check 'setup -Check never installs or asks, even with -InstallMissing -Yes' { $c3 = Run-Setup (New-Probe 'windows' -Without 'jq --version') @{ Check = $true; InstallMissing = $true; Yes = $true; SkipPreflight = $true }; ($script:Installed.Count -eq 0) -and ($script:Asked.Count -eq 0) } 'True'

# missing prerequisites: WHAT, WHY and the exact fix for THIS OS
$mp = Run-Setup (New-Probe 'windows' -Without 'python --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing python (Windows): exit 1' { $mp.Result.ExitCode } '1'
Check 'missing python (Windows): the exact winget command' { $mp.Text.Contains('winget install --id Python.Python.3.13 --source winget') } 'True'
Check 'missing python: says what, why and the fix' { ($mp.Text -match '(?m)^\s+What:.*Python') -and ($mp.Text -match '(?m)^\s+Why:') -and ($mp.Text -match '(?m)^\s+Fix:') } 'True'
Check 'missing python (Windows): says to open a NEW window afterwards' { $mp.Text -match '(?i)new (PowerShell 7 )?window' } 'True'
$mm = Run-Setup (New-Probe 'macos' -Without 'python3 --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing python (macOS): the exact brew command' { ($mm.Result.ExitCode -eq 1) -and $mm.Text.Contains('brew install python@3.13') } 'True'
$ml = Run-Setup (New-Probe 'linux' -Table $goodMac -Without 'python3 --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing python (Linux, Debian family): the apt command, never run' { $ml.Text.Contains('sudo apt-get install -y python3') } 'True'
$mo = Run-Setup (New-Probe 'windows' -Table (With $goodWin @{ 'python --version' = 'Python 3.10.9' })) @{ SkipPreflight = $true; Check = $true }
Check 'python 3.10 is too old: exit 1, says found 3.10.9 and needs 3.11' { ($mo.Result.ExitCode -eq 1) -and ($mo.Text -match '3\.10\.9') -and ($mo.Text -match '3\.11') } 'True'
$mpy = Run-Setup (New-Probe 'windows' -Table (With $goodWin @{ 'py -3 --version' = 'Python 3.12.4' }) -Without 'python --version') @{ SkipPreflight = $true; Check = $true }
Check 'python only through the py launcher: exit 1 and explains it is not on PATH' { ($mpy.Result.ExitCode -eq 1) -and ($mpy.Text -match '(?i)py launcher') -and ($mpy.Text -match '(?i)not on PATH') } 'True'
$mst = Run-Setup (New-Probe 'windows' -Table (With $goodWin @{ 'python --version' = 'Python was not found; run without arguments to install from the Microsoft Store, or disable this shortcut from Settings > Apps > Advanced app settings > App execution aliases.' })) @{ SkipPreflight = $true; Check = $true }
Check 'the Microsoft Store python shortcut counts as missing and is explained' { ($mst.Result.ExitCode -eq 1) -and ($mst.Text -match '(?i)Microsoft Store') } 'True'
$mg = Run-Setup (New-Probe 'windows' -Without 'git --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing git is REQUIRED (the engine preflight fails without it): exit 1 and the winget command' { ($mg.Result.ExitCode -eq 1) -and $mg.Text.Contains('winget install --id Git.Git --source winget') } 'True'
$mn = Run-Setup (New-Probe 'windows' -Without 'node --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing node is only for browser lanes: exit stays 0, the command is shown' { ($mn.Result.ExitCode -eq 0) -and $mn.Text.Contains('winget install --id OpenJS.NodeJS.LTS --source winget') } 'True'
$mno = Run-Setup (New-Probe 'windows' -Table (With $goodWin @{ 'node --version' = 'v20.11.0' })) @{ SkipPreflight = $true; Check = $true }
Check 'node 20 is too old (22 or newer needed)' { ($mno.Text -match '20\.11\.0') -and ($mno.Text -match '22') } 'True'
$mnx = Run-Setup (New-Probe 'windows' -Without 'npx --version') @{ SkipPreflight = $true; Check = $true }
Check 'node without npx is called out' { $mnx.Text -match '(?i)npx' } 'True'
$mc = Run-Setup (New-Probe 'windows' -Over @{ ChromePath = { $null } }) @{ SkipPreflight = $true; Check = $true }
Check 'missing Chrome (Windows): winget command, exit 0' { ($mc.Result.ExitCode -eq 0) -and $mc.Text.Contains('winget install --id Google.Chrome --source winget') } 'True'
$mcm = Run-Setup (New-Probe 'macos' -Over @{ ChromePath = { $null } }) @{ SkipPreflight = $true; Check = $true }
Check 'missing Chrome (macOS): brew cask command' { $mcm.Text.Contains('brew install --cask google-chrome') } 'True'
$mop = Run-Setup (New-Probe 'windows' -Without 'opencode --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing OpenCode: points at opencode.ai, exit 0' { ($mop.Result.ExitCode -eq 0) -and ($mop.Text -match 'https://opencode\.ai') } 'True'
$mol = Run-Setup (New-Probe 'windows' -Without 'ollama --version', 'ollama list') @{ SkipPreflight = $true; Check = $true }
Check 'missing Ollama (Windows): winget command, exit 0' { ($mol.Result.ExitCode -eq 0) -and $mol.Text.Contains('winget install --id Ollama.Ollama --source winget') } 'True'
$mom = Run-Setup (New-Probe 'macos' -Without 'ollama --version', 'ollama list') @{ SkipPreflight = $true; Check = $true }
Check 'missing Ollama (macOS): brew cask command' { $mom.Text.Contains('brew install --cask ollama-app') } 'True'
$mod = Run-Setup (New-Probe 'windows' -Without 'ollama list') @{ SkipPreflight = $true; Check = $true }
Check 'Ollama installed but not running: asks you to start it' { $mod.Text -match '(?i)start the Ollama app' } 'True'
$mj = Run-Setup (New-Probe 'windows' -Without 'jq --version') @{ SkipPreflight = $true; Check = $true }
Check 'missing jq is OPTIONAL: exit 0' { ($mj.Result.ExitCode -eq 0) -and ($mj.Text -match 'jq') } 'True'
$mp5 = Run-Setup (New-Probe 'windows' -Over @{ PwshVersion = { [version]'5.1.19041' } }) @{ SkipPreflight = $true; Check = $true }
Check 'PowerShell older than 7: exit 1 and the install command' { ($mp5.Result.ExitCode -eq 1) -and $mp5.Text.Contains('winget install --id Microsoft.PowerShell --source winget') } 'True'

$stub = @{ Code = 1; Out = 'xcode-select: note: No developer tools were found, requesting install.' }
$mgs = Run-Setup (New-Probe 'macos' -Table (With $goodMac @{ 'git --version' = $stub; 'python3 --version' = $stub })) @{ SkipPreflight = $true; Check = $true }
Check 'the macOS git and python3 stubs (they exit 1 before the developer tools exist) count as missing' { ($mgs.Result.ExitCode -eq 1) -and $mgs.Text.Contains('brew install git') -and $mgs.Text.Contains('brew install python@3.13') } 'True'

# RAM advice
$adv8 = Get-ModelAdvice 7.8 $false; $adv16 = Get-ModelAdvice 15.7 $false; $adv16g = Get-ModelAdvice 15.7 $true; $adv32g = Get-ModelAdvice 32 $true; $adv4 = Get-ModelAdvice 4 $false
Check 'model advice: 8 GB means no local form filling and the human-submits path' { ($adv8 -match '(?i)no local form filling') -and ($adv8 -match '(?i)human-submits|submit by hand') } 'True'
Check 'model advice: 4 GB is the same tier as 8' { $adv4 -match '(?i)no local form filling' } 'True'
Check 'model advice: 16 GB without a GPU means a small model' { ($adv16 -match '(?i)small model') -and ($adv16 -notmatch '(?i)comfortable') } 'True'
Check 'model advice: 16+ GB with a GPU is comfortable' { ($adv16g -match '(?i)comfortable') -and ($adv32g -match '(?i)comfortable') } 'True'
Check 'model advice: tells how to pick one and where to add it, without naming a model' { $all = "$adv8 $adv16 $adv16g " + (Get-ModelHowTo); ($all -match 'ollama pull <model>') -and ($all -match 'ollama/<name>') -and ($all -match 'models\.txt') -and ($all -notmatch '(?i)llama\d|qwen|mistral|gemma|phi-?\d|deepseek|gpt|granite|smollm') } 'True'
Check 'setup prints the advice for this machine in step 5' { (Run-Setup (New-Probe 'windows' -Over @{ RamGb = { 8.0 } }) @{ SkipPreflight = $true; Check = $true }).Text -match '(?i)no local form filling' } 'True'

# -InstallMissing: print first, ask, run only on yes
$im = Run-Setup (New-Probe 'windows' -Without 'python --version') @{ InstallMissing = $true; SkipPreflight = $true }
Check '-InstallMissing, answer no: prints the command, never runs it, exit stays 1' { ($im.Text.Contains('winget install --id Python.Python.3.13 --source winget')) -and ($script:Installed.Count -eq 0) -and ($script:Asked.Count -ge 1) -and ($im.Result.ExitCode -eq 1) } 'True'
Check '-InstallMissing: the question is y/N' { $script:Asked[0] -match '\[y/N\]' } 'True'
$state = @{ Installed = $false; Log = @() }
$tblLive = $goodWin.Clone(); $tblLive.Remove('python --version')
$liveRun = { param([string]$Exe, [string[]]$Arguments) $k = (@($Exe) + @($Arguments)) -join ' '
  if ($k -eq 'python --version' -and $state.Installed) { return [pscustomobject]@{ ExitCode = 0; Output = 'Python 3.13.1' } }
  if ($tblLive.ContainsKey($k)) { [pscustomobject]@{ ExitCode = 0; Output = $tblLive[$k] } } else { $null } }.GetNewClosure()
$iy = Run-Setup (New-Probe 'windows' -Over @{ Run = $liveRun; Install = { param($spec) $state.Log += $spec.Display; $state.Installed = $true; 0 }.GetNewClosure() }) @{ InstallMissing = $true; Yes = $true; SkipPreflight = $true }
Check '-InstallMissing -Yes: runs the printed command without asking, then re-checks and exits 0' { ($state.Log.Count -eq 1) -and ($state.Log[0] -eq 'winget install --id Python.Python.3.13 --source winget') -and ($script:Asked.Count -eq 0) -and ($iy.Result.ExitCode -eq 0) } 'True'
Check '-InstallMissing -Yes: the command is printed before it runs' { $iy.Text.Contains('winget install --id Python.Python.3.13 --source winget') } 'True'
$ia = Run-Setup (New-Probe 'windows' -Without 'python --version' -Over @{ Ask = { param($q) $script:Asked += $q; $true } }) @{ InstallMissing = $true; SkipPreflight = $true }
Check '-InstallMissing, answer yes at the prompt: runs it' { $script:Installed.Count } '1'
$ni = Run-Setup (New-Probe 'windows' -Without 'python --version') @{ Yes = $true; SkipPreflight = $true }
Check '-Yes alone never installs anything' { $script:Installed.Count } '0'
Check 'without -InstallMissing the install step says how to ask for it' { $ni.Text -match 'setup\.ps1 -InstallMissing' } 'True'
$nw = Run-Setup (New-Probe 'windows' -Without 'python --version', 'winget --version') @{ InstallMissing = $true; Yes = $true; SkipPreflight = $true }
Check '-InstallMissing with no winget: runs nothing and says how to get winget' { ($script:Installed.Count -eq 0) -and ($nw.Text -match '(?i)winget') -and ($nw.Text -match 'aka\.ms/getwinget') } 'True'
$nb = Run-Setup (New-Probe 'macos' -Without 'python3 --version', 'brew --version') @{ InstallMissing = $true; Yes = $true; SkipPreflight = $true }
Check '-InstallMissing with no Homebrew: runs nothing and points at brew.sh without running its installer' { ($script:Installed.Count -eq 0) -and ($nb.Text -match 'https://brew\.sh') } 'True'
$nl = Run-Setup (New-Probe 'linux' -Table $goodMac -Without 'python3 --version') @{ InstallMissing = $true; Yes = $true; SkipPreflight = $true }
Check '-InstallMissing on Linux prints the commands and never runs them' { ($script:Installed.Count -eq 0) -and ($nl.Text -match 'sudo') } 'True'
$no = Run-Setup (New-Probe 'windows' -Without 'opencode --version') @{ InstallMissing = $true; Yes = $true; SkipPreflight = $true }
Check '-InstallMissing never runs an installer it cannot name (OpenCode is by hand)' { ($script:Installed.Count -eq 0) -and ($no.Text -match 'https://opencode\.ai') } 'True'

# preflight and the checklist
$pf = Run-Setup (New-Probe) @{ }
Check 'setup shows only the WARN and FAIL lines of the preflight' { ($pf.Text -match 'WARN api-key') -and ($pf.Text -notmatch 'PASS pwsh version') } 'True'
$sp = Run-Setup (New-Probe) @{ SkipPreflight = $true }
Check '-SkipPreflight skips it' { $sp.Text -notmatch 'WARN api-key' } 'True'
$cl = Run-Setup (New-Probe 'windows' -Over @{ ChromePath = { $null } }) @{ SkipPreflight = $true }
Check 'checklist: "You still need to do N things" and N matches the numbered items' { $m = [regex]::Match($cl.Text, 'You still need to do (\d+) things?'); $n = [regex]::Matches($cl.Text, '(?m)^\s+(\d+)\. ').Count; ($m.Success) -and ([int]$m.Groups[1].Value -eq $n) } 'True'
Check 'checklist: names the files to edit, the browser, the kill switch and the model' { @('answers.yaml', 'resume.md', 'discover.json', 'models.txt', 'start-browser.ps1', 'kill-switch.ps1', 'local model' | Where-Object { $cl.Text -notmatch [regex]::Escape($_) }).Count } '0'
# F14: the models.txt setup creates has every model line commented out, so the checklist asks for a model; one real line switches that item off
Check 'checklist: an all-commented models.txt asks for a model line and no longer talks about replacing placeholder ids' { ($cl.Text -match 'every model line in it is commented out') -and ($cl.Text -notmatch 'Replace the placeholder ids') } 'True'
$mtc = Run-Setup (New-Probe) @{ SkipPreflight = $true }
Set-Content -LiteralPath (Join-Path $mtc.Repo 'engine/opencode/models.txt') "ollama/llama3.2:3b`n"
$mtd = Run-Setup (New-Probe) @{ SkipPreflight = $true; Check = $true } $mtc.Repo $mtc.Home
Check 'checklist: a models.txt with one real model line is no longer listed as needing one' { $mtd.Text -notmatch 'every model line in it is commented out' } 'True'
$nol = Run-Setup (New-Probe 'windows' -Without 'ollama --version', 'ollama list') @{ SkipPreflight = $true; Check = $true }
Check 'checklist: the local-model item says the personal-data lanes run on a local model only, and does not tell you to mark a terms row OK' { ($nol.Text -match '(?i)run on a local model only') -and ($nol.Text -match 'models\.terms\.md says') -and ($nol.Text -notmatch '(?i)mark it OK') } 'True'
Check 'checklist: gives the dry-run commands' { ($cl.Text -match 'engine/launch-lane\.ps1 -Lane discover -DryRun') -and ($cl.Text -match 'engine/status\.ps1') } 'True'
Check 'checklist: points at the register-and-enable block in the README when the README has one, and never runs it' { ($cl.Text -match 'register-task\.ps1') -and ($cl.Text -match 'README\.md') } 'True'
$cl2 = Run-Setup (New-Probe) @{ SkipPreflight = $true; Check = $true } (New-FakeRepo) (Join-Path $tmp 'h-edit')
$null = Invoke-Child $initHome @('-Home', (Join-Path $tmp 'h-edit'), '-RepoRoot', $cl2.Repo)
Set-Content -LiteralPath (Join-Path $tmp 'h-edit/profile/answers.yaml') "contact:`n  first: Real`n  email: real@example.com`n"
$cl3 = Run-Setup (New-Probe) @{ SkipPreflight = $true; Check = $true } $cl2.Repo (Join-Path $tmp 'h-edit')
Check 'checklist: an edited answers.yaml is no longer listed as still the example' { ($cl2.Text -match 'answers\.yaml') -and ($cl3.Text -notmatch '(?i)answers\.yaml still') } 'True'
Check 'checklist: answers.yaml with the example identity is flagged' { (Run-Setup (New-Probe) @{ SkipPreflight = $true } ).Text -match '(?i)answers\.yaml still' } 'True'
$custom = Run-Setup (New-Probe) @{ SkipPreflight = $true; Check = $true }
Check 'a home other than the default asks you to set JOBPILOT_HOME, with the exact command' { ($custom.Text -match 'JOBPILOT_HOME') -and ($custom.Text -match "SetEnvironmentVariable\('JOBPILOT_HOME'") } 'True'

# the shape of the files
$sText = Get-Content -Raw -LiteralPath $setupPs1
$all3 = @($setupPs1, $initHome, $startBrowser) | ForEach-Object { Get-Content -Raw -LiteralPath $_ }
Check 'setup.ps1 parses and has no PowerShell-7-only syntax before the version guard' { $e = $null; $null = [Management.Automation.Language.Parser]::ParseFile($setupPs1, [ref]$null, [ref]$e); $e.Count } '0'
Check 'no script downloads and runs anything (no curl|sh, no iex, no irm|iwr)' { @($all3 | Where-Object { $_ -match '(?i)\b(curl|wget)\b[^\r\n]*\|\s*(ba|z)?sh|Invoke-Expression|\biex\b|\birm\b|\biwr\b|Invoke-WebRequest' }).Count } '0'
Check 'no script runs git' { @($all3 | Where-Object { $_ -match '(?m)^\s*(&\s*)?git\s+(add|commit|push|pull|clone|config|init|checkout|reset|clean)\b' }).Count } '0'
Check 'no script registers or enables a scheduled task' { @($all3 | Where-Object { $_ -match 'Enable-ScheduledTask|Register-ScheduledTask|schtasks|launchctl|systemctl' }).Count } '0'
Check 'setup.ps1 is LF only and ends with a newline' { $b = [IO.File]::ReadAllBytes($setupPs1); (@($b | Where-Object { $_ -eq 13 }).Count -eq 0) -and ($b[-1] -eq 10) } 'True'
Check 'setup.ps1 opens with a guard that says what to install when PowerShell is 5.1' { $sText -match '(?s)PSVersion\.Major -lt 7.*winget install --id Microsoft\.PowerShell' } 'True'
if ($IsWindows -and (Get-Command powershell.exe -ErrorAction SilentlyContinue)) {
  $w = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupPs1 2>&1 | Out-String; $wc = $LASTEXITCODE
  Check 'setup.ps1 under Windows PowerShell 5.1: exit 1 with the PowerShell 7 install command, no parse error' { ($wc -eq 1) -and ($w -match 'PowerShell 7') -and $w.Contains('winget install --id Microsoft.PowerShell --source winget') -and ($w -notmatch '(?i)ParserError|unexpected token') } 'True'
}

# default probe plumbing
$ip = Invoke-Probe 'pwsh' @('-NoProfile', '-Command', '1+1')
Check 'Invoke-Probe runs a real program and returns its exit code and output' { ($ip.ExitCode -eq 0) -and ($ip.Output -match '2') } 'True'
$t0 = Get-Date
$slow = Invoke-Probe 'pwsh' @('-NoProfile', '-Command', 'Start-Sleep 6') 1
Check 'Invoke-Probe gives up on a program that hangs, after the timeout' { ($slow.ExitCode -eq -1) -and ($slow.Output -match 'timed out') -and (((Get-Date) - $t0).TotalSeconds -lt 5) } 'True'
$t1 = Get-Date
$kid = Invoke-Probe 'pwsh' @('-NoProfile', '-Command', "Start-Process pwsh -ArgumentList '-NoProfile','-Command','Start-Sleep 9' -NoNewWindow; 'parent-done'") 20
Check 'Invoke-Probe is not held up by a child that keeps the output pipe open after the program ended' { ((Get-Date) - $t1).TotalSeconds -lt 8 } 'True'
Check 'Invoke-Probe returns $null for a program that is not installed' { $null -eq (Invoke-Probe 'no-such-program-xyz' @('--version')) } 'True'
Check 'Get-ToolVersion reads the version out of a real-looking line' { (Get-ToolVersion 'Python 3.12.1') -eq [version]'3.12.1' } 'True'

# ================================================================== setup.sh
$bash = if ($IsWindows) { @("$env:ProgramFiles/Git/bin/bash.exe", "$env:ProgramFiles/Git/usr/bin/bash.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1 } else { (Get-Command bash -ErrorAction SilentlyContinue).Source }
$sh = [IO.File]::ReadAllText($setupSh)
Check 'setup.sh: starts with a bash shebang' { $sh.StartsWith('#!/usr/bin/env bash') } 'True'
Check 'setup.sh: LF endings only' { $sh.Contains("`r") } 'False'
Check 'setup.sh: contains no curl|sh style installer' { $sh -match '(?i)\b(curl|wget)\b[^\r\n]*\|\s*(ba|z)?sh' } 'False'
Check 'setup.sh: runs pwsh -NoProfile -File setup.ps1 and passes the arguments on' { ($sh -match 'pwsh -NoProfile -File') -and ($sh -match '"\$@"') } 'True'
Check 'setup.sh: prints the exact pwsh install commands per platform' { ($sh.Contains('brew install powershell')) -and ($sh.Contains('winget install --id Microsoft.PowerShell --source winget')) -and ($sh.Contains('sudo snap install powershell --classic')) } 'True'
if ($bash) {
  $o = & $bash -n $setupSh 2>&1 | Out-String
  Check 'setup.sh: bash -n is clean' { "$LASTEXITCODE|$($o.Trim())" } '0|'
  $fake = Join-Path $tmp 'fakebin'; $null = New-Item -ItemType Directory -Path $fake
  [IO.File]::WriteAllText((Join-Path $fake 'pwsh'), "#!/usr/bin/env bash`necho PWSH-CALLED `"`$@`"`n"); if (-not $IsWindows) { & chmod +x (Join-Path $fake 'pwsh') }   # command -v only finds an executable file
  $oldPath = $env:PATH
  try {
    $env:PATH = $fake + [IO.Path]::PathSeparator + $oldPath
    $a = & $bash $setupSh --check --home /some/home --install-missing --yes --skip-preflight 2>&1 | Out-String
    Check 'setup.sh: with pwsh present, hands over to setup.ps1 and turns --flags into -Flags' { ($a -match 'PWSH-CALLED -NoProfile -File .*setup\.ps1 -Check -Home /some/home -InstallMissing -Yes -SkipPreflight') } 'True'
  } finally { $env:PATH = $oldPath }
  $usr = Split-Path -Parent $bash
  try {
    # off Windows a runner may have pwsh in /usr/bin, so the "missing" PATH is a folder holding only the two tools setup.sh calls (uname, dirname)
    $bare = Join-Path $tmp 'barebin'; $null = New-Item -ItemType Directory -Force -Path $bare
    if (-not $IsWindows) { foreach ($t in 'uname', 'dirname') { $src = (Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source; if ($src) { $null = New-Item -ItemType SymbolicLink -Path (Join-Path $bare $t) -Target $src } } }
    $env:PATH = if ($IsWindows) { (Join-Path (Split-Path -Parent $usr) 'usr/bin') } else { $bare }
    $m = & $bash $setupSh 2>&1 | Out-String; $mc2 = $LASTEXITCODE
    Check 'setup.sh: with pwsh missing, exits 1 and prints an install command for the platform' { ($mc2 -eq 1) -and ($m -match '(?i)PowerShell 7 .*is not installed') -and ($m -match 'winget install --id Microsoft\.PowerShell|brew install powershell|sudo snap install powershell') } 'True'
  } finally { $env:PATH = $oldPath }
} else { Check 'setup.sh: bash is available to test it (SKIPPED here: no bash found)' { 'skipped' } 'skipped' }

$env:JOBPILOT_HOME = $savedHome
Remove-TestScratch $tmp
Complete-Test
