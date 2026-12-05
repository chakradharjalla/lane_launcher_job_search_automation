<#
.SYNOPSIS
  The one entry point for a first run on Windows, macOS or Linux: checks what is installed, makes your private home folder, and tells you what is left to do.
.DESCRIPTION
  Run it from the repo folder:
    Windows : pwsh -NoProfile -File .\setup.ps1
    macOS / Linux : bash setup.sh        (it finds or explains PowerShell 7, then runs this file)
  If Windows says scripts are blocked (a zip download carries a block mark), run once:  pwsh -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1

  Steps (numbered in the output):
    1 platform and PowerShell version   2 prerequisites, each REQUIRED / NEEDED FOR BROWSER LANES / NEEDED FOR MODELS / OPTIONAL,
    3 -InstallMissing (optional)        4 the private home folder (engine/init-home.ps1)   5 local-model advice for this computer's RAM
    6 the engine preflight (engine/preflight.ps1; only WARN and FAIL lines are shown)       7 what you still need to do

  Every problem says WHAT is wrong, WHY it matters and the EXACT command to fix it for this operating system.

  -Check           read-only: changes nothing (no folder, no file, no install, no question asked).
  -Home <folder>   the private home (default: $env:JOBPILOT_HOME, else ~/.jobpilot). Must be outside this repo.
  -InstallMissing  for each missing program that has a verified package-manager command (winget on Windows, Homebrew on macOS), print the
                   command and ask [y/N] before running it. On Linux the commands are printed, never run. Nothing is ever downloaded and piped
                   into a shell. Without this flag nothing is installed.
  -Yes             with -InstallMissing, answer yes to every question (the commands are still printed first).
  -SkipPreflight   skip step 6.
  Exit code: 0 when every REQUIRED program is present (and the home folder could be made), 1 otherwise.
  It never runs git, never schedules a task, never writes outside the home folder and the repo's own git-ignored files (engine/opencode/models.txt
  and models.terms.md).
#>
[CmdletBinding()]
param(
  [switch]$Check,
  [Alias('Home')][string]$HomeDir = '',
  [switch]$InstallMissing,
  [switch]$Yes,
  [switch]$SkipPreflight,
  [string]$RepoRoot = '',        # the checkout to read; tests point it at a temp copy
  [hashtable]$Probe = @{}        # name -> scriptblock, so a test needs no real machine state, package manager or install
)

# Keep everything above this guard parseable by Windows PowerShell 5.1 (no ternary, no ??, no &&), so that its user sees this message and not a parse error.
if ($PSVersionTable.PSVersion.Major -lt 7) {
  Write-Host 'PowerShell 7 or newer is required to run this setup. This window is running PowerShell 5.1 (the one built into Windows).'
  Write-Host 'Why: every script in this repo is written for PowerShell 7 (the program is called pwsh). It installs next to the old one and does not replace it.'
  Write-Host 'Fix: winget install --id Microsoft.PowerShell --source winget'
  Write-Host '     (no winget? download the installer from https://aka.ms/powershell-release?tag=stable)'
  Write-Host 'Then close this window, open a NEW window called "PowerShell 7" (or type pwsh) and run:  pwsh -NoProfile -File .\setup.ps1'
  exit 1
}
Set-StrictMode -Version Latest

# The two helper scripts below have param blocks of their own: dot-sourcing them would reset same-named variables here, so keep what we need first.
$script:SetupDotSourced = ($MyInvocation.InvocationName -eq '.')
$script:SetupBound = @{}
foreach ($k in $PSBoundParameters.Keys) { $script:SetupBound[$k] = $PSBoundParameters[$k] }
. (Join-Path $PSScriptRoot 'engine/init-home.ps1')
. (Join-Path $PSScriptRoot 'engine/start-browser.ps1')

$script:MinPython = [version]'3.11'
$script:MinNode = [version]'22.0'

function Say([string]$Text = '', [string]$Color = '') {
  if ($Color -and -not $env:NO_COLOR) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

# ---------------------------------------------------------------- probes (every machine fact comes through one of these)
function Invoke-Probe([string]$Exe, [string[]]$Arguments = @(), [int]$TimeoutSec = 20) {
  $cmd = Get-Command $Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $cmd) { return $null }
  $psi = [Diagnostics.ProcessStartInfo]::new($cmd.Source)
  foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  try { $p = [Diagnostics.Process]::Start($psi) } catch { return $null }
  $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($TimeoutSec * 1000)) {
    try { $p.Kill($true) } catch { $null = $_ }
    return [pscustomobject]@{ ExitCode = -1; Output = "timed out after $TimeoutSec seconds" }
  }
  # a grandchild that keeps the pipe open (a background daemon) must not hang us: take what has arrived within a few seconds
  $text = ''
  foreach ($t in @($out, $err)) { if ($t.Wait(3000)) { $text += $t.Result } }
  [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

function Get-SetupProbes([hashtable]$Override = @{}) {
  $p = @{
    Os          = { if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' } }
    PwshVersion = { $PSVersionTable.PSVersion }
    Run         = { param([string]$Exe, [string[]]$Arguments) Invoke-Probe $Exe $Arguments }
    ChromePath  = { Find-ChromePath (Get-BrowserProbes) }
    RamGb       = {
      if ($IsWindows) { return [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1) }
      if ($IsMacOS) { $r = Invoke-Probe 'sysctl' @('-n', 'hw.memsize'); if ($r -and $r.Output -match '(\d+)') { return [math]::Round([double]$Matches[1] / 1GB, 1) }; return $null }
      if (Test-Path -LiteralPath /proc/meminfo) { $m = Select-String -LiteralPath /proc/meminfo -Pattern '^MemTotal:\s+(\d+) kB' | Select-Object -First 1; if ($m) { return [math]::Round([double]$m.Matches[0].Groups[1].Value / 1MB, 1) } }
      $null
    }
    # $true / $false / $null (unknown). A guess: Apple Silicon counts (unified memory), a discrete NVIDIA or Radeon card counts.
    HasGpu      = {
      if ($IsWindows) { $n = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }); return [bool]($n -match 'NVIDIA|Radeon (RX|Pro)|Arc ') }
      if ($IsMacOS) { $r = Invoke-Probe 'uname' @('-m'); return [bool]($r -and $r.Output -match 'arm64') }
      [bool](Get-Command nvidia-smi -CommandType Application -ErrorAction SilentlyContinue)
    }
    LinuxFamily = {
      $f = '/etc/os-release'
      if (-not (Test-Path -LiteralPath $f)) { return 'other' }
      $t = (Get-Content -Raw -LiteralPath $f).ToLowerInvariant()
      if ($t -match '(?m)^id(_like)?=.*(debian|ubuntu)') { 'debian' } elseif ($t -match '(?m)^id(_like)?=.*(fedora|rhel|centos)') { 'fedora' } elseif ($t -match '(?m)^id(_like)?=.*arch') { 'arch' } else { 'other' }
    }
    Ask         = { param($q) try { $a = Read-Host $q } catch { $a = '' }; "$a" -match '^\s*y(es)?\s*$' }
    Install     = { param($spec) & $spec.Exe @($spec.Args) | Out-Host; $LASTEXITCODE }
    RefreshPath = { if ($IsWindows) { $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') } }
    Preflight   = {
      param($homeDir, $repo)
      $r = Invoke-Probe ((Get-Process -Id $PID).Path) @('-NoProfile', '-File', (Join-Path $repo 'engine/preflight.ps1'), '-HomeDir', $homeDir) 120
      if ($r) { @(($r.Output -split "`r?`n") | Where-Object { $_.Trim() }) } else { @('FAIL  preflight  could not be started') }
    }
  }
  foreach ($k in $Override.Keys) { $p[$k] = $Override[$k] }
  $p
}

function Get-ToolVersion([string]$Text) {
  $m = [regex]::Match("$Text", '\d+\.\d+(?:\.\d+)*')
  if ($m.Success) { [version]$m.Value } else { $null }
}

# ---------------------------------------------------------------- the commands per OS ([VERIFY] notes say what was and was not checked against official pages on 2026-12-04)
# winget ids: each folder exists in microsoft/winget-pkgs (Microsoft.PowerShell also in Microsoft Learn's install page).
$script:WingetIds = @{ pwsh = 'Microsoft.PowerShell'; python = 'Python.Python.3.13'; node = 'OpenJS.NodeJS.LTS'; git = 'Git.Git'; chrome = 'Google.Chrome'; ollama = 'Ollama.Ollama'; jq = 'jqlang.jq' }
# Homebrew: formulae.brew.sh lists powershell (a formula: the old `brew install --cask powershell` is gone), python@3.13, node (current release, newer than 22), git, jq,
# and the casks google-chrome and ollama-app. [VERIFY] a bottle exists for your Mac's macOS version; a missing bottle makes brew build from source (slow).
$script:BrewArgs = @{ pwsh = @('powershell'); python = @('python@3.13'); node = @('node'); git = @('git'); chrome = @('--cask', 'google-chrome'); ollama = @('--cask', 'ollama-app'); jq = @('jq') }
# Linux: printed, never run. [VERIFY] package names per distribution; Node 22 and Python 3.11 may be newer than a distro ships.
$script:LinuxPkg = @{ python = 'python3'; git = 'git'; jq = 'jq' }
# OpenCode has no package-manager command we could verify (its docs page lists curl-pipe, npm and brew taps that change between releases): by hand only. [VERIFY]
$script:OpenCodeDocs = 'https://opencode.ai/docs/'

function Get-InstallSpec([string]$Tool, [string]$Os, [string]$Family = 'other') {
  if ($Os -eq 'windows' -and $script:WingetIds.ContainsKey($Tool)) {
    $a = @('install', '--id', $script:WingetIds[$Tool], '--source', 'winget')
    return [pscustomobject]@{ Tool = $Tool; Exe = 'winget'; Args = $a; Display = 'winget ' + ($a -join ' '); Auto = $true; Manager = 'winget' }
  }
  if ($Os -eq 'macos' -and $script:BrewArgs.ContainsKey($Tool)) {
    $a = @('install') + $script:BrewArgs[$Tool]
    return [pscustomobject]@{ Tool = $Tool; Exe = 'brew'; Args = $a; Display = 'brew ' + ($a -join ' '); Auto = $true; Manager = 'brew' }
  }
  if ($Os -eq 'linux') {
    $d = $null
    if ($script:LinuxPkg.ContainsKey($Tool)) {
      $pkg = $script:LinuxPkg[$Tool]
      if ($Family -eq 'debian') { $d = "sudo apt-get install -y $pkg" } elseif ($Family -eq 'fedora') { $d = "sudo dnf install -y $pkg" } elseif ($Family -eq 'arch') { $d = "sudo pacman -S $pkg" }
      else { $d = "install '$pkg' with your distribution's package manager" }
    }
    elseif ($Tool -eq 'pwsh') { $d = 'sudo snap install powershell --classic   (or follow https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux)' }
    elseif ($Tool -eq 'node') { $d = 'download Node.js 22 or newer from https://nodejs.org/en/download (a distribution package is often older)' }
    elseif ($Tool -eq 'chrome') { $d = 'download Google Chrome from https://www.google.com/chrome/ (or install Chromium from your distribution)' }
    elseif ($Tool -eq 'ollama') { $d = 'follow the Linux instructions on https://ollama.com/download' }
    if ($d) { return [pscustomobject]@{ Tool = $Tool; Exe = $null; Args = @(); Display = $d; Auto = $false; Manager = $null } }
  }
  $null
}

# ---------------------------------------------------------------- prerequisite checks
function New-Finding([string]$Tool, [string]$Label, [string]$Group, [string]$Status, [string]$Detail, [string]$What = '', [string]$Why = '', [string[]]$Fix = @(), $Spec = $null) {
  [pscustomobject]@{ Tool = $Tool; Label = $Label; Group = $Group; Status = $Status; Detail = $Detail; What = $What; Why = $Why; Fix = $Fix; Spec = $Spec }
}

function Get-FixLines($Spec, [string[]]$Extra = @()) {
  $l = [Collections.Generic.List[string]]::new()
  if ($Spec) { $l.Add($Spec.Display) }
  foreach ($e in $Extra) { $l.Add($e) }
  $l.ToArray()
}

# a program that exists but fails (the macOS git and python3 stubs before the developer tools are installed) is not installed
function Test-Ok($R) { [bool]($R -and $R.ExitCode -eq 0) }

function Find-Python($pr, [string]$Os) {
  $cands = if ($Os -eq 'windows') { @(, @('python')) + @(, @('python3')) + @(, @('py', '-3')) } else { @(, @('python3')) + @(, @('python')) }
  $found = [Collections.Generic.List[object]]::new(); $stub = $false
  foreach ($c in $cands) {
    $r = & $pr.Run $c[0] (@($c | Select-Object -Skip 1) + '--version')
    if (-not $r) { continue }
    if ((Test-Ok $r) -and "$($r.Output)" -match 'Python\s+\d') { $found.Add([pscustomobject]@{ Cmd = ($c -join ' '); Name = $c[0]; Version = (Get-ToolVersion $r.Output) }) }
    elseif ("$($r.Output)" -match 'Microsoft Store') { $stub = $true }
  }
  [pscustomobject]@{ Found = $found.ToArray(); Stub = $stub }
}

function Get-Prereqs($pr, [string]$Os) {
  $family = if ($Os -eq 'linux') { & $pr.LinuxFamily } else { 'other' }
  $spec = { param($t) Get-InstallSpec $t $Os $family }
  $newWin = 'Then close this window and open a NEW PowerShell 7 window: a program that was just installed only shows up in a new window.'
  $fresh = if ($Os -eq 'windows') { @($newWin) } else { @('Then open a new terminal window so it is found.') }
  $out = [Collections.Generic.List[object]]::new()
  $R = 'REQUIRED'; $B = 'NEEDED FOR BROWSER LANES'; $M = 'NEEDED FOR MODELS'; $O = 'OPTIONAL'

  # pwsh
  $v = & $pr.PwshVersion
  if ($v -and $v.Major -ge 7) { $out.Add((New-Finding 'pwsh' 'pwsh' $R 'OK' "$v")) }
  else { $out.Add((New-Finding 'pwsh' 'pwsh' $R 'MISSING' '' "PowerShell 7 or newer is required; this is $v." 'every script in the engine is written for PowerShell 7 (pwsh).' (Get-FixLines (& $spec 'pwsh') $fresh) (& $spec 'pwsh'))) }

  # python
  $py = Find-Python $pr $Os
  $good = @($py.Found | Where-Object { $_.Name -in 'python', 'python3' -and $_.Version -ge $script:MinPython } | Select-Object -First 1)
  $viaPy = @($py.Found | Where-Object { $_.Name -eq 'py' -and $_.Version -ge $script:MinPython } | Select-Object -First 1)
  $old = @($py.Found | Sort-Object Version -Descending | Select-Object -First 1)
  $pyWhy = 'the ledger, the field validator and the submit door are Python programs.'
  if ($good.Count) { $out.Add((New-Finding 'python' 'python' $R 'OK' "$($good[0].Version) ($($good[0].Name))")) }
  elseif ($viaPy.Count) {
    $out.Add((New-Finding 'python' 'python' $R 'MISSING' '' "Python $($viaPy[0].Version) is installed (found through the Windows 'py launcher') but 'python' is not on PATH, and the engine calls python." $pyWhy `
          @('Re-run the Python installer from Settings > Apps > Installed apps > Python > Modify, and turn on "Add python.exe to PATH"; or install a fresh one:', (& $spec 'python').Display) $null))
  }
  elseif ($old.Count) { $out.Add((New-Finding 'python' 'python' $R 'OLD' "$($old[0].Version)" "Python $($old[0].Version) was found; Python 3.11 or newer is required." $pyWhy (Get-FixLines (& $spec 'python') $fresh) (& $spec 'python'))) }
  else {
    $what = 'Python 3.11 or newer was not found on PATH.'
    $extra = $fresh
    if ($py.Stub) { $what = "'python' is only the Microsoft Store shortcut, not a real Python."; $extra = @('If a window still opens the Microsoft Store: Settings > Apps > Advanced app settings > App execution aliases, turn off python.exe and python3.exe.') + $fresh }
    $out.Add((New-Finding 'python' 'python' $R 'MISSING' '' $what $pyWhy (Get-FixLines (& $spec 'python') $extra) (& $spec 'python')))
  }

  # git (the engine preflight FAILs without it, so it is REQUIRED here too)
  $g = & $pr.Run 'git' @('--version')
  if ((Test-Ok $g) -and (Get-ToolVersion $g.Output)) { $out.Add((New-Finding 'git' 'git' $R 'OK' "$(Get-ToolVersion $g.Output)")) }
  else { $out.Add((New-Finding 'git' 'git' $R 'MISSING' '' 'git was not found on PATH.' 'the engine preflight fails without git.' (Get-FixLines (& $spec 'git') $fresh) (& $spec 'git'))) }

  # node and npx
  $n = & $pr.Run 'node' @('--version'); $nv = if (Test-Ok $n) { Get-ToolVersion $n.Output } else { $null }
  $nodeWhy = 'the browser lanes start their browser tool with npx, which comes with Node.js.'
  if (-not $n -or -not $nv) { $out.Add((New-Finding 'node' 'node' $B 'MISSING' '' 'Node.js was not found on PATH.' $nodeWhy (Get-FixLines (& $spec 'node') $fresh) (& $spec 'node'))) }
  elseif ($nv -lt $script:MinNode) { $out.Add((New-Finding 'node' 'node' $B 'OLD' "$nv" "Node $nv was found; Node 22 or newer is needed." $nodeWhy (Get-FixLines (& $spec 'node') $fresh) (& $spec 'node'))) }
  else {
    $x = & $pr.Run 'npx' @('--version')
    if (Test-Ok $x) { $out.Add((New-Finding 'node' 'node' $B 'OK' "$nv (npx $(Get-ToolVersion $x.Output))")) }
    else { $out.Add((New-Finding 'node' 'node' $B 'WARN' "$nv" 'Node is installed but npx was not found.' $nodeWhy @('Reinstall Node.js from https://nodejs.org/en/download (npx comes with it).'))) }
  }

  # chrome
  $c = & $pr.ChromePath
  if ($c) { $out.Add((New-Finding 'chrome' 'chrome' $B 'OK' 'found')) }
  else { $out.Add((New-Finding 'chrome' 'chrome' $B 'MISSING' '' 'Google Chrome was not found.' 'the browser lanes drive a dedicated Chrome window (engine/start-browser.ps1).' (Get-FixLines (& $spec 'chrome') @('Chrome in a non-standard folder? Pass its path: engine/start-browser.ps1 -ChromePath <path>')) (& $spec 'chrome'))) }

  # opencode (by hand: no verified package-manager command)
  $oc = & $pr.Run 'opencode' @('--version')
  if (Test-Ok $oc) { $out.Add((New-Finding 'opencode' 'opencode' $M 'OK' "$(Get-ToolVersion $oc.Output)")) }
  else { $out.Add((New-Finding 'opencode' 'opencode' $M 'MISSING' '' 'OpenCode was not found on PATH.' 'the free model pool runs through OpenCode; without it no lane can use a free model.' @("Install it by hand: open $script:OpenCodeDocs and use the install method shown there for your system.", 'Then open a new terminal and check:  opencode --version'))) }

  # ollama
  $ol = & $pr.Run 'ollama' @('--version')
  $olWhy = 'lanes that carry your personal data (resume, phone, address) should only ever run on a local model, and Ollama runs one on this computer.'
  if (-not (Test-Ok $ol)) { $out.Add((New-Finding 'ollama' 'ollama' $M 'MISSING' '' 'Ollama was not found.' $olWhy (Get-FixLines (& $spec 'ollama') $fresh) (& $spec 'ollama'))) }
  else {
    $ls = & $pr.Run 'ollama' @('list')
    if (-not (Test-Ok $ls)) { $out.Add((New-Finding 'ollama' 'ollama' $M 'WARN' "$(Get-ToolVersion $ol.Output)" 'Ollama is installed but did not answer.' $olWhy @('Start the Ollama app (or run:  ollama serve ), then check:  ollama list'))) }
    else {
      $rows = @(($ls.Output -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Skip 1).Count
      $f = New-Finding 'ollama' 'ollama' $M 'OK' "$(Get-ToolVersion $ol.Output), $rows model(s) pulled"
      $f | Add-Member -NotePropertyName Models -NotePropertyValue $rows
      $out.Add($f)
    }
  }

  # optional
  $jq = & $pr.Run 'jq' @('--version')
  if (Test-Ok $jq) { $out.Add((New-Finding 'jq' 'jq' $O 'OK' "$(Get-ToolVersion $jq.Output)")) }
  else { $out.Add((New-Finding 'jq' 'jq' $O 'MISSING' '' 'jq was not found.' 'only a few helper one-liners in the notes use it; nothing in the engine needs it.' (Get-FixLines (& $spec 'jq')) (& $spec 'jq'))) }
  $bs = & $pr.Run 'bash' @('--version')
  if (Test-Ok $bs) { $out.Add((New-Finding 'bash' 'bash' $O 'OK' 'found')) }
  else { $out.Add((New-Finding 'bash' 'bash' $O 'MISSING' '' 'bash was not found.' 'only the macOS / Linux scheduler and OpenCode helper scripts are bash; Git for Windows includes bash.' @('Not needed on Windows unless you want those .sh scripts.'))) }
  $out.ToArray()
}

function Write-Finding($F) {
  $tag = switch ($F.Status) { 'OK' { 'OK     ' } 'WARN' { 'WARN   ' } 'OLD' { 'TOO OLD' } default { 'MISSING' } }
  $color = switch ($F.Status) { 'OK' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
  Say ('    {0}  {1,-9} {2}' -f $tag, $F.Label, $F.Detail).TrimEnd() $color
  if ($F.Status -eq 'OK') { return }
  Say "      What: $($F.What)"
  Say "      Why:  $($F.Why)"
  $first = $true
  foreach ($line in $F.Fix) { Say ($(if ($first) { '      Fix:  ' } else { '            ' }) + $line); $first = $false }
}

# ---------------------------------------------------------------- model advice (guide Part L3); it never names a model
function Get-ModelAdvice([double]$RamGb, $HasGpu) {
  $gb = [math]::Round($RamGb)
  if ($RamGb -lt 12) {
    return "About $gb GB of RAM: no local form filling. A model that small is unreliable at multi-step forms, so keep discovery and scoring on the free pool and keep the human-submits path for filling forms (you check and press Submit yourself). A tiny local model for sorting only is optional."
  }
  if (-not $HasGpu) {
    return "About $gb GB of RAM and no graphics card found: a small model is realistic for classifying and short tailoring. Form filling is possible but slow, so keep the step limits tight and watch the first results."
  }
  "About $gb GB of RAM and a graphics card: comfortable for a local tool-calling model."
}

function Get-ModelHowTo {
  'To add one: open https://ollama.com/library, pick a tool-calling model that fits in your RAM, run `ollama pull <model>`, then add `ollama/<name>` (the same name) as a line in engine/opencode/models.txt. Check it on a dry run before you trust it.'
}

# ---------------------------------------------------------------- the checklist
function Test-FileHas([string]$Path, [string]$Pattern) {
  (Test-Path -LiteralPath $Path -PathType Leaf) -and ((Get-Content -Raw -LiteralPath $Path) -match $Pattern)
}

function Get-TodoItems([string]$HomeDir, [string]$RepoRoot, [string]$Os, $Findings) {
  $t = [Collections.Generic.List[string]]::new()
  $prof = Join-Path $HomeDir 'profile'
  foreach ($f in @($Findings | Where-Object { $_.Group -ne 'OPTIONAL' -and $_.Status -ne 'OK' })) {
    $fix = if ($f.Fix.Count) { $f.Fix[0] } else { '' }
    $t.Add("Fix $($f.Label): $($f.What) $fix".Trim())
  }
  $ans = Join-Path $prof 'answers.yaml'
  if (-not (Test-Path -LiteralPath $ans)) { $t.Add("Edit $ans (setup creates it): your contact details, and the sensitive answers you are sure of. A null answer means the engine asks you.") }
  elseif (Test-FileHas $ans 'ann@example\.com') { $t.Add("Edit $ans : answers.yaml still has the example values (Ann Example). Put in your own contact details and the sensitive answers you are sure of; leave the rest null.") }
  $res = Join-Path $prof 'resume.md'
  if (-not (Test-Path -LiteralPath $res)) { $t.Add("Replace the example resume in $res with your own (setup creates it), one fact per line.") }
  elseif (Test-FileHas $res 'Example Corp|ann@example\.com') { $t.Add("Replace the example resume in $res with your own master resume, one fact per line.") }
  $pref = Join-Path $prof 'preferences.yaml'
  $prefT = Join-Path $RepoRoot 'templates/profile/preferences.example.yaml'
  if (-not (Test-Path -LiteralPath $pref)) { $t.Add("Review $pref (setup creates it): titles, locations, remote, minimum fit score.") }
  elseif ((Test-Path -LiteralPath $prefT) -and ((Get-Content -Raw -LiteralPath $pref) -ceq (Get-Content -Raw -LiteralPath $prefT))) { $t.Add("Review $pref : titles, locations, remote, minimum fit score (it is still the example).") }
  $dj = Join-Path $HomeDir 'discover.json'
  if (-not (Test-Path -LiteralPath $dj)) { $t.Add("Replace the contact in $dj (setup creates it): the user_agent must carry your own address or link, a live run refuses the example one.") }
  elseif (Test-FileHas $dj 'contact@example\.com') { $t.Add("Replace the contact in $dj (user_agent) with your own address or link: a live run refuses the example one. Also list the job boards you want.") }
  $mt = Join-Path $RepoRoot 'engine/opencode/models.txt'
  if ((-not (Test-Path -LiteralPath $mt)) -or (-not (Test-FileHas $mt '(?m)^[ \t]*[^#\s]'))) { $t.Add('Switch on a model in engine/opencode/models.txt: every model line in it is commented out (setup ships them that way, so nothing runs on a placeholder name). Run `opencode models` or `ollama list`, put a real id on a line and remove its leading #.') }
  $ol = @($Findings | Where-Object { $_.Tool -eq 'ollama' -and $_.Status -eq 'OK' -and ($_.PSObject.Properties['Models']) -and $_.Models -gt 0 })
  if (-not $ol.Count) { $t.Add('Add a local model for the lanes that carry personal data (see step 5): install Ollama, pull a tool-calling model and add ollama/<name> to engine/opencode/models.txt. Those lanes run on a local model only, whatever engine/opencode/models.terms.md says (it is only your record of each provider''s data terms). Until then they will not run on the free setup.') }
  if (-not (Test-Path -LiteralPath (Join-Path $HomeDir 'chrome-profile/Default'))) { $t.Add('Start the dedicated browser and log in to your job sites once, by hand:  pwsh -NoProfile -File engine/start-browser.ps1') }
  $default = [IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot'))
  $envHome = $env:JOBPILOT_HOME
  if (($HomeDir -ne $default) -and ((-not $envHome) -or ([IO.Path]::GetFullPath($envHome) -ne $HomeDir))) {
    $cmd = if ($Os -eq 'windows') { "[Environment]::SetEnvironmentVariable('JOBPILOT_HOME', '$HomeDir', 'User')" }
    elseif ($Os -eq 'macos') { "echo 'export JOBPILOT_HOME=`"$HomeDir`"' >> ~/.zshrc" } else { "echo 'export JOBPILOT_HOME=`"$HomeDir`"' >> ~/.bashrc" }
    $t.Add("Make your home folder permanent (you chose a folder other than the default; every script reads JOBPILOT_HOME). Run this once, then open a new window:  $cmd")
  }
  $t.Add('Learn the stop button:  pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On  stops every lane;  -Off resumes;  pwsh -NoProfile -File engine/status.ps1 shows the state.')
  if (Test-FileHas (Join-Path $RepoRoot 'README.md') 'register-task\.ps1') { $t.Add('When the dry run looks right, schedule the lanes with the register-and-enable block in README.md (engine/register/register-task.ps1; macOS and Linux use the .sh twins). Setup never schedules anything for you.') }
  $t.ToArray()
}

# ---------------------------------------------------------------- the whole run
function Invoke-Setup([switch]$Check, [string]$HomeDir = '', [switch]$InstallMissing, [switch]$Yes, [switch]$SkipPreflight, [string]$RepoRoot = '', [hashtable]$Probe = @{}) {
  $pr = Get-SetupProbes $Probe
  if (-not $RepoRoot) { $RepoRoot = $PSScriptRoot }
  $RepoRoot = [IO.Path]::GetFullPath($RepoRoot)
  $os = & $pr.Os
  $osName = switch ($os) { 'windows' { 'Windows' } 'macos' { 'macOS' } default { 'Linux' } }
  $homePath = Resolve-JobPilotHome $HomeDir
  $pvNow = & $pr.PwshVersion

  Say 'JobPilot setup'
  if ($Check) { Say 'Read-only check (-Check): nothing will be changed, installed or asked.' 'Yellow' }
  Say "Home folder: $homePath"
  Say ''
  Say "[1/7] Platform"
  Say "      $osName, PowerShell $pvNow"

  Say ''
  Say '[2/7] Prerequisites'
  $findings = Get-Prereqs $pr $os
  $groups = [ordered]@{ 'REQUIRED' = 'the engine cannot run without these'; 'NEEDED FOR BROWSER LANES' = 'apply, verify and discovery pages'; 'NEEDED FOR MODELS' = 'the free pool and the local model'; 'OPTIONAL' = 'nice to have' }
  $printGroups = {
    foreach ($gname in $groups.Keys) {
      Say "  $gname ($($groups[$gname]))"
      foreach ($f in @($findings | Where-Object Group -eq $gname)) { Write-Finding $f }
    }
  }
  & $printGroups

  Say ''
  Say '[3/7] Install missing programs'
  if ($Check) { Say '      Skipped: -Check changes nothing.' }
  elseif (-not $InstallMissing) { Say '      Not requested. To install what is missing, run:  pwsh -NoProfile -File setup.ps1 -InstallMissing   (it prints each command and asks first)' }
  else {
    $want = @($findings | Where-Object { $_.Status -in 'MISSING', 'OLD' -and $_.Spec })
    $manual = @($findings | Where-Object { $_.Status -in 'MISSING', 'OLD' -and -not $_.Spec -and $_.Group -ne 'OPTIONAL' })
    foreach ($m in $manual) { Say "      By hand: $($m.Label) has no command this script can run. See its Fix lines above." }
    if (-not $want.Count) { Say '      Nothing this script can install is missing.' }
    else {
      $mgr = $want[0].Spec.Manager
      $hasMgr = $true
      if ($mgr -eq 'winget') { $hasMgr = [bool](& $pr.Run 'winget' @('--version')); if (-not $hasMgr) { Say '      winget was not found, so nothing can be installed from here. winget comes with Windows 11 and 10 as "App Installer": get it from https://aka.ms/getwinget, or install each program by hand with the links above.' 'Yellow' } }
      elseif ($mgr -eq 'brew') { $hasMgr = [bool](& $pr.Run 'brew' @('--version')); if (-not $hasMgr) { Say '      Homebrew is not installed. Install it from https://brew.sh (that page shows its one install command; this script never runs it for you), then run setup again.' 'Yellow' } }
      elseif ($os -eq 'linux') { Say '      Linux: these commands need sudo, so they are printed and never run. Run the ones you want, then run setup again:'; foreach ($w in $want) { Say "        $($w.Spec.Display)" } }
      if ($hasMgr -and $mgr) {
        $ran = [Collections.Generic.List[object]]::new()
        foreach ($w in $want) {
          Say "      $($w.Label): $($w.Spec.Display)"
          $go = $Yes.IsPresent
          if (-not $go) { $go = [bool](& $pr.Ask "      Run this command now? [y/N]") }
          if (-not $go) { Say '      Not run.'; continue }
          $code = & $pr.Install $w.Spec
          $ran.Add($w)
          & $pr.RefreshPath
          if ($code -eq 0) { Say "      Done: $($w.Label) installed." 'Green' } else { Say "      The installer exited with code $code. Fix that, then run setup again." 'Red' }
        }
        Say '      Checking again...'
        $findings = Get-Prereqs $pr $os
        foreach ($w in $ran) {
          $now = @($findings | Where-Object { $_.Tool -eq $w.Tool })[0]
          if ($now.Status -eq 'OK') { Say "      $($w.Label) is installed and found ($($now.Detail))." 'Green' }
          else { Say "      $($w.Label) is not visible yet. Close this window, open a NEW PowerShell 7 window and run setup again." 'Yellow' }
        }
      }
    }
  }

  Say ''
  Say '[4/7] Private home folder'
  $init = Invoke-InitHome -HomeDir $homePath -RepoRoot $RepoRoot -PlanOnly:$Check
  Write-InitHomeTable $init

  Say ''
  Say '[5/7] Local model advice'
  $ram = & $pr.RamGb
  if ($null -eq $ram) { Say '      Could not read how much RAM this computer has. Rule of thumb: under 12 GB, no local form filling; 16 GB, a small model; 16 GB plus a graphics card, comfortable.' }
  else {
    $gpu = & $pr.HasGpu
    Say "      Memory: about $([math]::Round($ram)) GB. Graphics card: $(if ($gpu) { 'probably yes' } else { 'none found' }) (a guess)."
    Say "      $(Get-ModelAdvice $ram $gpu)"
  }
  Say "      $(Get-ModelHowTo)"

  Say ''
  Say '[6/7] Engine preflight'
  if ($SkipPreflight) { Say '      Skipped (-SkipPreflight).' }
  else {
    $lines = @(& $pr.Preflight $homePath $RepoRoot)
    $bad = @($lines | Where-Object { "$_" -match '^(WARN|FAIL|result:)' })
    if (-not $bad.Count) { Say '      No WARN or FAIL lines.' }
    foreach ($l in $bad) { Say "      $l" $(if ("$l" -match '^FAIL') { 'Red' } elseif ("$l" -match '^WARN') { 'Yellow' } else { '' }) }
    if ($Check -and -not (Test-Path -LiteralPath $homePath)) { Say '      (-Check did not create the home folder, so a FAIL about the home is expected here.)' }
  }

  Say ''
  Say '[7/7] What is left'
  $missing = @($findings | Where-Object { $_.Group -eq 'REQUIRED' -and $_.Status -in 'MISSING', 'OLD' })
  $todo = @(Get-TodoItems $homePath $RepoRoot $os $findings)
  $s = if ($todo.Count -eq 1) { '' } else { 's' }
  Say "      You still need to do $($todo.Count) thing${s}:"
  $i = 1
  foreach ($item in $todo) { Say "        $i. $item"; $i++ }
  Say ''
  Say '      Try a dry run from the repo folder (it starts no model and submits nothing):'
  Say '        pwsh -NoProfile -File engine/launch-lane.ps1 -Lane discover -DryRun'
  Say '        pwsh -NoProfile -File engine/status.ps1'
  Say '        pwsh -NoProfile -File engine/preflight.ps1'
  Say ''
  $ok = (-not $missing.Count) -and $init.Ok
  if ($Check) { Say 'Nothing was changed (-Check).' }
  if ($missing.Count) { Say "Result: $($missing.Count) REQUIRED program(s) missing: $((@($missing | ForEach-Object { $_.Label })) -join ', '). Use the Fix lines above, then run setup again." 'Red' }
  elseif (-not $init.Ok) { Say 'Result: the home folder could not be set up. See step 4.' 'Red' }
  else { Say 'Result: every REQUIRED program is present.' 'Green' }
  [pscustomobject]@{ ExitCode = [int](-not $ok); Missing = @($missing | ForEach-Object { $_.Label }); Todo = $todo; Findings = $findings }
}

if ($script:SetupDotSourced) { return }

$bound = $script:SetupBound
$result = Invoke-Setup @bound
exit $result.ExitCode
