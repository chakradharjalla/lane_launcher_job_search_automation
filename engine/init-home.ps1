#Requires -Version 7.0
<#
.SYNOPSIS
  Creates your private job-search home folder and puts a starter copy of each profile file in it. Safe to run any number of times.
.DESCRIPTION
  Home = -Home, else $env:JOBPILOT_HOME, else ~/.jobpilot. It must be OUTSIDE this repo checkout: the ledger, your answers and the browser
  sign-ins must never be committable.

  Creates (only what is missing): profile/ briefs/ staging/ screenshots/ confirmations/ state/ logs/ drafts/ postings/ and copies, only when the
  destination does not exist:
    templates/profile/answers.example.yaml      -> <home>/profile/answers.yaml
    templates/profile/preferences.example.yaml  -> <home>/profile/preferences.yaml
    templates/profile/resume.example.md         -> <home>/profile/resume.md
    engine/discover.example.json                -> <home>/discover.json
    engine/lane-backend.example.txt             -> <home>/state/lane-backend.txt
    engine/opencode/models.example.txt          -> engine/opencode/models.txt        (in the repo, git-ignored; every model id in the copy is
                                                                                       commented out, because the template's ids are placeholders
                                                                                       that look real. Nothing runs until you switch a line on.)
    engine/opencode/models.terms.example.md     -> engine/opencode/models.terms.md   (in the repo, git-ignored)
  It never overwrites a file that exists (even an empty one) and never deletes anything.
  Permissions: on macOS and Linux the home folder is set to mode 700. On Windows the default ACL is left as it is (it is inherited from the
  parent folder; under your user profile folder that is you, SYSTEM and Administrators only).

  -PlanOnly prints what it would do and changes nothing. Exit 0 when everything is in place, 1 when something could not be done.
.EXAMPLE
  pwsh -NoProfile -File engine/init-home.ps1 -PlanOnly
.EXAMPLE
  pwsh -NoProfile -File engine/init-home.ps1 -Home ~/.jobpilot
#>
[CmdletBinding()]
param(
  [Alias('Home')][string]$HomeDir = '',
  [switch]$PlanOnly,
  [string]$RepoRoot = ''   # the checkout to read templates from and write models.txt into; tests point it at a temp copy
)
Set-StrictMode -Version Latest

$script:InitHomeDirs = @('profile', 'briefs', 'staging', 'screenshots', 'confirmations', 'state', 'logs', 'drafts', 'postings')
# Rel is what is shown; Where is home or repo; Src is relative to the repo root.
$script:InitHomeCopies = @(
  @{ Rel = 'profile/answers.yaml'; Where = 'home'; Src = 'templates/profile/answers.example.yaml' }
  @{ Rel = 'profile/preferences.yaml'; Where = 'home'; Src = 'templates/profile/preferences.example.yaml' }
  @{ Rel = 'profile/resume.md'; Where = 'home'; Src = 'templates/profile/resume.example.md' }
  @{ Rel = 'discover.json'; Where = 'home'; Src = 'engine/discover.example.json' }
  @{ Rel = 'state/lane-backend.txt'; Where = 'home'; Src = 'engine/lane-backend.example.txt' }
  @{ Rel = 'engine/opencode/models.txt'; Where = 'repo'; Src = 'engine/opencode/models.example.txt'; Commented = $true }
  @{ Rel = 'engine/opencode/models.terms.md'; Where = 'repo'; Src = 'engine/opencode/models.terms.example.md' }
)

# The text of the models template with every model id commented out and one explanation line on top (LF line ends). Comment and blank lines are kept as they are.
# An all-commented pool file is an EMPTY pool for the backend (Get-OpencodePool, opencode-session): no model is usable, the lane reports opencode-no-model and falls back as configured.
function ConvertTo-CommentedModels([string]$Text) {
  $head = '# Every model line below is commented out on purpose (the ids are placeholders): nothing runs until you replace one with a real id and remove its #.'
  $body = foreach ($l in ($Text -split '\r?\n')) { if ($l.Trim() -and -not $l.TrimStart().StartsWith('#')) { "# $l" } else { $l } }
  $head + "`n" + ($body -join "`n")
}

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

function Invoke-InitHome([string]$HomeDir = '', [string]$RepoRoot = '', [switch]$PlanOnly) {
  if (-not $RepoRoot) { $RepoRoot = Join-Path $PSScriptRoot '..' }
  $RepoRoot = [IO.Path]::GetFullPath($RepoRoot)
  $HomeDir = Resolve-JobPilotHome $HomeDir
  $res = [pscustomobject]@{ Ok = $true; HomeDir = $HomeDir; Rows = [Collections.Generic.List[object]]::new(); Permissions = ''; Error = ''; PlanOnly = [bool]$PlanOnly }
  if (Test-PathInside $HomeDir $RepoRoot) {
    $res.Ok = $false
    $res.Error = "The home folder must be OUTSIDE this repo checkout (your ledger, answers and browser sign-ins must never be committable): $HomeDir. Pick another folder with -Home, or change JOBPILOT_HOME."
    return $res
  }
  $row = { param($state, $rel) $res.Rows.Add([pscustomobject]@{ State = $state; Rel = $rel }) }

  foreach ($d in (@('') + $script:InitHomeDirs)) {
    $p = if ($d) { Join-Path $HomeDir $d } else { $HomeDir }
    $rel = if ($d) { "$d/" } else { '(the home folder itself)' }
    if (Test-Path -LiteralPath $p -PathType Container) { & $row 'already existed' $rel; continue }
    if ($PlanOnly) { & $row 'would create' $rel; continue }
    try { $null = New-Item -ItemType Directory -Force -Path $p -ErrorAction Stop; & $row 'created' $rel }
    catch { $res.Ok = $false; & $row 'FAILED' "$rel ($($_.Exception.Message))" }
  }

  foreach ($c in $script:InitHomeCopies) {
    $dest = if ($c.Where -eq 'home') { Join-Path $HomeDir $c.Rel } else { Join-Path $RepoRoot $c.Rel }
    $shown = if ($c.Where -eq 'home') { $c.Rel } else { "$($c.Rel) (in the repo, git-ignored)" }
    $src = Join-Path $RepoRoot $c.Src
    if (Test-Path -LiteralPath $dest -PathType Leaf) {
      $empty = (Get-Item -LiteralPath $dest).Length -eq 0
      & $row 'already existed' ($shown + $(if ($empty) { ' (empty file: left alone, fill it in or delete it and run this again)' } else { '' }))
    }
    elseif (-not (Test-Path -LiteralPath $src -PathType Leaf)) { $res.Ok = $false; & $row 'MISSING TEMPLATE' "$shown : the template $($c.Src) is not in this checkout" }
    elseif ($PlanOnly) { & $row 'would create' "$shown (from $($c.Src))" }
    else {
      try {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest)
        if ($c.ContainsKey('Commented')) {
          # CreateNew = never overwrite: it throws IOException if the file appeared meanwhile, like File.Copy below
          $fs = [IO.File]::Open($dest, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
          try { $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-CommentedModels ([IO.File]::ReadAllText($src)))); $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
        }
        else { [IO.File]::Copy($src, $dest, $false) }   # $false = never overwrite: it throws if the file appeared meanwhile
        & $row 'created' "$shown (from $($c.Src))"
      }
      catch [IO.IOException] { & $row 'already existed' $shown }
      catch { $res.Ok = $false; & $row 'FAILED' "$shown ($($_.Exception.Message))" }
    }
  }

  if ($IsWindows) {
    $res.Permissions = 'Windows: left at the default ACL, inherited from the parent folder. Under your user profile folder that means only you, SYSTEM and Administrators. If you chose a folder elsewhere, check who can read it.'
  }
  elseif ($PlanOnly) { $res.Permissions = 'would set the home folder to mode 700 (only you can open it)' }
  elseif (Test-Path -LiteralPath $HomeDir -PathType Container) {
    try { [IO.File]::SetUnixFileMode($HomeDir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'); $res.Permissions = 'home folder set to mode 700 (only you can open it)' }
    catch { $res.Ok = $false; $res.Permissions = "could not set mode 700: $($_.Exception.Message). Run: chmod 700 `"$HomeDir`"" }
  }
  $res
}

function Write-InitHomeTable($Result) {
  if ($Result.Error) { Write-Host "ERROR  $($Result.Error)" -ForegroundColor Red; return }
  Write-Host "Home folder: $($Result.HomeDir)"
  foreach ($r in $Result.Rows) {
    $color = switch -Wildcard ($r.State) { 'created' { 'Green' } 'FAILED' { 'Red' } 'MISSING*' { 'Red' } 'would*' { 'Yellow' } default { 'Gray' } }
    Write-Host ('  {0,-16} {1}' -f $r.State, $r.Rel) -ForegroundColor $color
  }
  Write-Host "  Permissions: $($Result.Permissions)"
  $made = @($Result.Rows | Where-Object State -in 'created', 'would create').Count
  $had = @($Result.Rows | Where-Object State -eq 'already existed').Count
  if ($Result.PlanOnly) { Write-Host "  PLAN ONLY: nothing was created ($made would be created, $had already existed)." }
  else { Write-Host "  $made created, $had already existed. Nothing was overwritten and nothing was deleted." }
}

if ($MyInvocation.InvocationName -eq '.') { return }

$result = Invoke-InitHome -HomeDir $HomeDir -RepoRoot $RepoRoot -PlanOnly:$PlanOnly
Write-InitHomeTable $result
exit ([int](-not $result.Ok))
