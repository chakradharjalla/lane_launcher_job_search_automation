#Requires -Version 7.0
<#
.SYNOPSIS
  Starts a DEDICATED Chrome window for the browser lanes, with a debug port on this computer only. Never touches your normal Chrome profile.
.DESCRIPTION
  Runs:  <chrome> --remote-debugging-port=9222 --user-data-dir=<home>/chrome-profile --no-first-run --no-default-browser-check
  Home = -Home, else $env:JOBPILOT_HOME, else ~/.jobpilot. The profile folder <home>/chrome-profile is created on first use and holds the sign-ins you
  make in that window, so you log in to the job sites ONCE, by hand, and the lanes reuse the session. It is a separate profile: none of your
  normal Chrome bookmarks, passwords or sign-ins are in it, and none of its sign-ins reach your normal Chrome. Sign in only to the job sites and the
  job-search email there, never to your personal accounts.

  The debug port: Chrome opens it on this computer's loopback address (127.0.0.1) by default. The flag --remote-debugging-address is NOT used,
  because recent Chrome ignores it. After starting, this script checks which address the port is bound to and says so. Anything running on this
  computer as you can use that port to control that Chrome, so do not forward the port and keep the window for job sites only.
  (Chrome 136 and newer only honour --remote-debugging-port together with a non-default --user-data-dir, which is what this script always passes.)

  Finds Chrome: Windows registry App Paths, then Program Files and LocalAppData; macOS /Applications/Google Chrome.app; Linux google-chrome,
  google-chrome-stable, chromium, chromium-browser. Use -ChromePath for anything else.

  Refuses to start when the port is already open and it is not this profile's Chrome. If this profile's Chrome already runs on the port it starts
  nothing and says so. -PlanOnly prints the exact command and any problem, and starts nothing.

  Simplify Copilot is MANUAL-ONLY in this project: do not install it in this profile. Its terms on automated use were never read and no agent API exists, so no lane drives it.
.EXAMPLE
  pwsh -NoProfile -File engine/start-browser.ps1 -PlanOnly
.EXAMPLE
  pwsh -NoProfile -File engine/start-browser.ps1
#>
[CmdletBinding()]
param(
  [Alias('Home')][string]$HomeDir = '',
  [int]$Port = 9222,
  [string]$ChromePath = '',
  [switch]$PlanOnly,
  [hashtable]$Probe = @{}   # name -> scriptblock, so a test needs no real Chrome, port or registry
)
Set-StrictMode -Version Latest

# Same two helpers as engine/init-home.ps1 (not dot-sourced from there: that script's own param block would reset this one's variables).
function Resolve-JobPilotHome([string]$HomeDir = '') {
  if (-not $HomeDir) { $HomeDir = $env:JOBPILOT_HOME }
  if (-not $HomeDir) { $HomeDir = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' }
  if ($HomeDir -match '^~([/\\]|$)') { $HomeDir = Join-Path ([Environment]::GetFolderPath('UserProfile')) $HomeDir.Substring(1).TrimStart('/', '\') }
  [IO.Path]::GetFullPath($HomeDir)
}
function Test-PathInside([string]$Path, [string]$Folder) {
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $p = [IO.Path]::GetFullPath($Path).TrimEnd('/', '\') + $sep
  $f = [IO.Path]::GetFullPath($Folder).TrimEnd('/', '\') + $sep
  $p.StartsWith($f, [StringComparison]::OrdinalIgnoreCase)
}

function Test-LoopbackConnect([int]$Port, [string]$Address, [string]$Family) {
  $c = [Net.Sockets.TcpClient]::new([Net.Sockets.AddressFamily]$Family)
  try { $t = $c.ConnectAsync($Address, $Port); [bool]($t.Wait(700) -and $c.Connected) } catch { $false } finally { $c.Dispose() }
}

function Get-BrowserProbes([hashtable]$Override = @{}) {
  $p = @{
    Os                 = { if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' } }
    Env                = { param($n) [Environment]::GetEnvironmentVariable($n) }
    RegistryValue      = { param($key) try { (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).'(default)' } catch { $null } }
    FileExists         = { param($f) Test-Path -LiteralPath $f -PathType Leaf }
    Command            = { param($n) (Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    DefaultProfileDirs = {
      $h = [Environment]::GetFolderPath('UserProfile')
      if ($IsWindows) { $l = [Environment]::GetFolderPath('LocalApplicationData'); @("$l\Google\Chrome\User Data", "$l\Chromium\User Data", "$l\Microsoft\Edge\User Data") }
      elseif ($IsMacOS) { @("$h/Library/Application Support/Google/Chrome", "$h/Library/Application Support/Chromium") }
      else { @("$h/.config/google-chrome", "$h/.config/chromium") }
    }
    PortOpen           = { param($n) (Test-LoopbackConnect $n '127.0.0.1' 'InterNetwork') -or (Test-LoopbackConnect $n '::1' 'InterNetworkV6') }
    ChromeCommandLines = {
      if ($IsWindows) { @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction SilentlyContinue | ForEach-Object { $_.CommandLine } | Where-Object { $_ }) }
      else { @(& ps -A -o command= 2>$null | Where-Object { $_ -match 'remote-debugging-port' }) }
    }
    # addresses the port listens on, or $null when this system has no tool to ask
    ListenAddresses    = {
      param($n)
      if ($IsWindows) { return @(Get-NetTCPConnection -LocalPort $n -State Listen -ErrorAction SilentlyContinue | ForEach-Object { $_.LocalAddress }) }
      if (-not (Get-Command lsof -CommandType Application -ErrorAction SilentlyContinue)) { return $null }
      @(& lsof -nP "-iTCP:$n" -sTCP:LISTEN -Fn 2>$null | Where-Object { $_ -like 'n*' } | ForEach-Object { ($_.Substring(1) -replace ':\d+$', '').Trim('[', ']') })
    }
    HttpVersion        = {
      param($n)
      $c = [Net.Http.HttpClient]::new(); $c.Timeout = [TimeSpan]::FromSeconds(2)
      try { $c.GetStringAsync("http://127.0.0.1:$n/json/version").GetAwaiter().GetResult() } catch { $null } finally { $c.Dispose() }
    }
    Sleep              = { param($ms) Start-Sleep -Milliseconds $ms }
    Start              = { param($exe, $argLine) $null = Start-Process -FilePath $exe -ArgumentList $argLine }
  }
  foreach ($k in $Override.Keys) { $p[$k] = $Override[$k] }
  $p
}

function Find-ChromePath([hashtable]$pr) {
  switch (& $pr.Os) {
    'windows' {
      foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe') {
        $v = & $pr.RegistryValue $k
        if ($v -and (& $pr.FileExists $v)) { return $v }
      }
      foreach ($var in 'ProgramFiles', 'ProgramFiles(x86)', 'LOCALAPPDATA') {
        $base = & $pr.Env $var
        if ($base) { $c = $base.TrimEnd('\') + '\Google\Chrome\Application\chrome.exe'; if (& $pr.FileExists $c) { return $c } }
      }
      # Edge fallback: many Windows machines ship Edge without Chrome. Same Chromium engine, same flags,
      # same loopback debug port; the dedicated profile folder is ours either way (see DefaultProfileDirs).
      foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe') {
        $v = & $pr.RegistryValue $k
        if ($v -and (& $pr.FileExists $v)) { return $v }
      }
      foreach ($var in 'ProgramFiles', 'ProgramFiles(x86)') {
        $base = & $pr.Env $var
        if ($base) { $c = $base.TrimEnd('\') + '\Microsoft\Edge\Application\msedge.exe'; if (& $pr.FileExists $c) { return $c } }
      }
    }
    'macos' {
      $h = & $pr.Env 'HOME'
      foreach ($app in 'Applications/Google Chrome.app/Contents/MacOS/Google Chrome', 'Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge') {
        foreach ($c in @("/$app") + $(if ($h) { @("$h/$app") } else { @() })) { if (& $pr.FileExists $c) { return $c } }
      }
    }
    default {
      foreach ($n in 'google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser', 'microsoft-edge', 'microsoft-edge-stable') { $c = & $pr.Command $n; if ($c) { return $c } }
    }
  }
  $null
}

function Get-ChromeInstallHint([string]$Os) {
  switch ($Os) {
    'windows' { 'winget install --id Google.Chrome --source winget   (or download it from https://www.google.com/chrome/)' }
    'macos' { 'brew install --cask google-chrome   (or download it from https://www.google.com/chrome/)' }
    default { 'install Google Chrome from https://www.google.com/chrome/ or Chromium from your distribution, then run this again (or pass -ChromePath <path>)' }
  }
}

function Get-BrowserPlan([string]$HomeDir = '', [int]$Port = 9222, [string]$ChromePath = '', [hashtable]$Probe = @{}) {
  $pr = Get-BrowserProbes $Probe
  $os = & $pr.Os
  $profile = Join-Path (Resolve-JobPilotHome $HomeDir) 'chrome-profile'
  $exe = if ($ChromePath) { $ChromePath } else { Find-ChromePath $pr }
  $problem = $null
  if (-not $exe) { $problem = "Google Chrome was not found on this computer (Microsoft Edge is also accepted). Install Chrome with: $(Get-ChromeInstallHint $os) - or pass -ChromePath <path to chrome.exe, msedge.exe or chromium>" }
  else {
    foreach ($d in @(& $pr.DefaultProfileDirs)) {
      if ($d -and (Test-PathInside $profile $d)) { $problem = "Refusing to start: $profile is (or sits inside) a folder your normal Chrome profile uses ($d). Pick another home with -Home."; break }
    }
  }
  $argList = @("--remote-debugging-port=$Port", "--user-data-dir=`"$profile`"", '--no-first-run', '--no-default-browser-check')
  $shownExe = if ($exe -and $exe -match '\s') { "`"$exe`"" } else { "$exe" }
  [pscustomobject]@{ Os = $os; Exe = $exe; Args = $argList; ArgLine = ($argList -join ' '); CommandLine = "$shownExe $($argList -join ' ')"; ProfileDir = $profile; Port = $Port; Problem = $problem }
}

function ConvertTo-NormalPath([string]$s) { ($s -replace '"', '' -replace '\\', '/').ToLowerInvariant() }

function Get-PortState($pr, [int]$Port, [string]$ProfileDir) {
  if (-not (& $pr.PortOpen $Port)) { return 'free' }
  $mine = [regex]::Escape((ConvertTo-NormalPath $ProfileDir))
  foreach ($l in @(& $pr.ChromeCommandLines)) {
    $n = ConvertTo-NormalPath "$l"
    if (($n -match "--remote-debugging-port=$Port(\s|$)") -and ($n -match "--user-data-dir=$mine(/|\s|$)")) { return 'ours' }
  }
  'foreign'
}

function Write-BrowserNextSteps($Plan) {
  Write-Host ''
  Write-Host 'Do these once, by hand, in the Chrome window that opens:'
  Write-Host '  - Log in to the job sites you want the lanes to use (and the job-search email). Stay logged in; the lanes reuse the session.'
  Write-Host '  - This is NOT your normal Chrome profile: none of your normal sign-ins are in it. Do not sign in to personal accounts here.'
  Write-Host '  - Do not add the Simplify Copilot extension: it is manual-only here and no lane uses it.'
  Write-Host "  - Your sign-ins are kept in $($Plan.ProfileDir). Run this script again any time to reopen the window."
  Write-Host "The debug port ($($Plan.Port)) listens on this computer only (127.0.0.1). Anything on this computer running as you can control that window through it: keep it for job sites only, and never forward the port."
}

function Invoke-StartBrowser([string]$HomeDir = '', [int]$Port = 9222, [string]$ChromePath = '', [switch]$PlanOnly, [hashtable]$Probe = @{}) {
  $pr = Get-BrowserProbes $Probe
  $plan = Get-BrowserPlan -HomeDir $HomeDir -Port $Port -ChromePath $ChromePath -Probe $Probe
  Write-Host "JobPilot browser: a dedicated Chrome profile at $($plan.ProfileDir)"
  if ($plan.Problem) { Write-Host "PROBLEM  $($plan.Problem)" -ForegroundColor Red; return [pscustomobject]@{ ExitCode = 1 } }
  Write-Host 'Command:'
  Write-Host "  $($plan.CommandLine)"
  $state = Get-PortState $pr $Port $plan.ProfileDir
  if ($PlanOnly) {
    Write-Host 'PLAN ONLY: nothing was started and nothing was created.'
    switch ($state) {
      'free' { Write-Host "Port $Port is free." }
      'ours' { Write-Host "Port $Port is already served by this profile's Chrome: a real run would start nothing." }
      default { Write-Host "Port $Port is in use by something else: a real run would refuse. Close it, or pick another port with -Port." -ForegroundColor Yellow }
    }
    Write-BrowserNextSteps $plan
    return [pscustomobject]@{ ExitCode = 0 }
  }
  if ($state -eq 'ours') {
    Write-Host "Already running: this profile's Chrome is serving port $Port. Nothing started." -ForegroundColor Green
    return [pscustomobject]@{ ExitCode = 0 }
  }
  if ($state -eq 'foreign') {
    Write-Host "REFUSED  Port $Port is already in use by something that is not this profile's Chrome." -ForegroundColor Red
    Write-Host "  Why: two programs cannot share one debug port, and the lanes must talk to the dedicated window only."
    Write-Host "  Fix: close the other program (if it is a Chrome with remote debugging, close that window), or pick a free port with -Port 9223 and use the same port in the browser tool setting."
    return [pscustomobject]@{ ExitCode = 1 }
  }
  $null = New-Item -ItemType Directory -Force -Path $plan.ProfileDir
  try { & $pr.Start $plan.Exe $plan.ArgLine }
  catch { Write-Host "PROBLEM  Chrome could not be started: $($_.Exception.Message)" -ForegroundColor Red; return [pscustomobject]@{ ExitCode = 1 } }
  $version = $null
  for ($i = 0; $i -lt 40 -and -not $version; $i++) {
    $j = & $pr.HttpVersion $Port
    if ($j) { $version = try { (ConvertFrom-Json $j).Browser } catch { 'Chrome' } }
    if (-not $version) { & $pr.Sleep 500 }
  }
  if (-not $version) {
    Write-Host "PROBLEM  Chrome did not open the debug port $Port within 20 seconds." -ForegroundColor Red
    Write-Host "  Why: usually another Chrome window already uses the folder $($plan.ProfileDir), or the port was taken a moment ago."
    Write-Host '  Fix: close every window of that profile and run this again.'
    return [pscustomobject]@{ ExitCode = 1 }
  }
  Write-Host "Ready: $version is listening for the lanes on port $Port." -ForegroundColor Green
  $addr = & $pr.ListenAddresses $Port
  if ($null -eq $addr) { Write-Host "Could not check which address port $Port is bound to on this system (no lsof). Chrome binds it to loopback by default." }
  else {
    $wide = @($addr | Where-Object { $_ -and $_ -notin '127.0.0.1', '::1', 'localhost' })
    if ($wide.Count) { Write-Host "WARNING  Port $Port is listening on $($wide -join ', '), which is NOT loopback (it is open to all network interfaces). Close this Chrome now and do not use it." -ForegroundColor Red }
    else { Write-Host "Checked: port $Port listens on $(@($addr | Select-Object -Unique) -join ' and ') only, this computer only." -ForegroundColor Green }
  }
  Write-BrowserNextSteps $plan
  [pscustomobject]@{ ExitCode = 0 }
}

if ($MyInvocation.InvocationName -eq '.') { return }

$r = Invoke-StartBrowser -HomeDir $HomeDir -Port $Port -ChromePath $ChromePath -PlanOnly:$PlanOnly -Probe $Probe
exit $r.ExitCode
