#Requires -Version 7.0
<#
.SYNOPSIS
  Fails (exit 1) when a file carries an identifier that must never be public: a Windows user path, a personal checkout path,
  a private-key header, an email address outside example.com, or a GitLab / GitHub / sk- style token.

.DESCRIPTION
  Used by CI (whole repo) and by pre-commit (the changed files, passed as arguments).
    pwsh -NoProfile -File scripts/scan-identifiers.ps1              # whole repo
    pwsh -NoProfile -File scripts/scan-identifiers.ps1 a.md b.ps1   # these files or folders
  A hit prints "file:line: rule" and never the matched text (a secret must not be copied into a CI log).
  Exit 0 = clean, 1 = at least one hit, 2 = a path that does not exist.
  shortcut: line-by-line regex scan, no entropy check; gitleaks does the entropy and history work, this catches the estate-specific strings.
#>
[CmdletBinding()]
param([Parameter(Position = 0, ValueFromRemainingArguments)][string[]]$Path)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $Path) { $Path = @([IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))) }

# Patterns are assembled from fragments so this file never contains a string it would flag.
$rules = [ordered]@{
  'windows user path'  = '(?i)\b[A-Z]:\x5CUsers\x5C'   # \x5C is a backslash
  'personal checkout path' = '(?i)\b[A-Z]:[\x5C/]code' + '_base\b'
  'private key header' = '-----BEGIN ' + '(?:[A-Z0-9]+ )*PRIVATE KEY'
  'email address outside example.com' = '(?i)[A-Za-z0-9._%+-]+@(?!example\.com\b)[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b'
  'GitLab token'       = '\bglpat' + '-[A-Za-z0-9_-]{10,}'
  'GitHub token'       = '\bgh[pousr]' + '_[A-Za-z0-9]{20,}'
  'sk- style key'      = '\bsk' + '-[A-Za-z0-9_-]{20,}'
}
$skipDirs = '.git', 'node_modules', '__pycache__', '.venv', 'venv', '.pytest_cache'
$skipExt = '.png', '.jpg', '.jpeg', '.gif', '.ico', '.pdf', '.zip', '.gz', '.db', '.sqlite', '.pyc', '.woff', '.woff2', '.exe', '.dll'

$files = [Collections.Generic.List[string]]::new()
foreach ($p in $Path) {
  if (-not (Test-Path -LiteralPath $p)) { Write-Error "path not found: $p" -ErrorAction Continue; exit 2 }
  if (Test-Path -LiteralPath $p -PathType Container) {
    Get-ChildItem -LiteralPath $p -Recurse -File -Force | ForEach-Object { $files.Add($_.FullName) }
  } else { $files.Add((Resolve-Path -LiteralPath $p).Path) }
}
$hits = 0; $scanned = 0
foreach ($f in $files) {
  $parts = $f -split '[\x5C/]'
  if (@($parts | Where-Object { $_ -in $skipDirs }).Count) { continue }
  if ([IO.Path]::GetExtension($f).ToLowerInvariant() -in $skipExt) { continue }
  if ((Get-Item -LiteralPath $f -Force).Length -gt 2MB) { continue }
  $scanned++
  $n = 0
  foreach ($line in [IO.File]::ReadLines($f)) {
    $n++
    foreach ($r in $rules.Keys) { if ($line -match $rules[$r]) { "${f}:${n}: $r"; $hits++ } }
  }
}
if ($hits) { "FAIL  $hits hit(s) in $scanned file(s) scanned"; exit 1 }
"OK  scanned $scanned file(s), no identifiers found"
exit 0
