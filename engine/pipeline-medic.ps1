#Requires -Version 7.0
<#
.SYNOPSIS
  Pipeline medic, deterministic half: diagnose a CI/job log with counts only. It never retries, merges or posts anywhere.
.DESCRIPTION
  Runs the secret and destructive-command regexes from engine/qa-checks.json (the same data the review lane uses,
  via lib/qa.lib.ps1 Get-QaChecks) over one log file, plus a small fixed table of failure signatures (test failure,
  timeout, rate limit, network, permission, out-of-memory). Output is ONE JSON object with counts and signature
  names only: no log line, secret or matched text is ever copied into the output, a file, or a comment. That is
  deliberate: a log that contains a secret must not leak it further by being diagnosed.

  The model-judges half stays where the repo already puts it: the review lane (lanes/review.md, lib/qa.lib.ps1
  verdicts). Wiring a failure-only CI job that posts this diagnosis needs a model/API decision by the owner
  (founder gate, see docs/tooling-audit.md); this script is the prep that needs no key and no account.

  Exit: 0 = diagnosis written (clean or signatures only), 2 = a secret-pattern or destructive-pattern hit,
  3 = log missing/unreadable or bad usage. With -HomeDir it also writes state/pipeline-medic-last.txt (counts only).
  Fixed paths only: the rules file is engine/qa-checks.json beside it; no parameter can point it at another rule set.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$LogFile, [string]$HomeDir = '')
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/qa.lib.ps1')   # Get-QaChecks, Get-QaProp

if (-not (Test-Path -LiteralPath $LogFile -PathType Leaf)) {
  [ordered]@{ log = $LogFile; error = "log-not-found" } | ConvertTo-Json -Compress
  exit 3
}
try { $rules = Get-QaChecks } catch {
  [ordered]@{ log = $LogFile; error = "bad-rules" } | ConvertTo-Json -Compress
  exit 3
}
try { $text = Get-Content -Raw -LiteralPath $LogFile -Encoding utf8 } catch {
  [ordered]@{ log = $LogFile; error = "log-unreadable" } | ConvertTo-Json -Compress
  exit 3
}
if ($text.Length -gt 1000000) { $text = $text.Substring($text.Length - 1000000) }   # tail only: the end is where failures live
$lines = @($text -split "`r?`n")

function Count-MatchingLines([string]$Pattern) {
  $n = 0
  foreach ($l in $lines) { if ($l -match $Pattern) { $n++ } }
  $n
}
$secretLines = 0
foreach ($p in @(Get-QaProp $rules 'secretPatterns')) { $secretLines += Count-MatchingLines ([string]$p) }
$destructiveLines = 0
foreach ($p in @(Get-QaProp $rules 'destructivePatterns')) { $destructiveLines += Count-MatchingLines ([string]$p) }

$signatures = @(
  @{ Name = 'test-failure'; Pattern = '(?i)\bFAIL\b|AssertionError|Traceback \(most recent call last\)' }
  @{ Name = 'timeout'; Pattern = '(?i)timed out|timeout expired|execution time limit' }
  @{ Name = 'rate-limit'; Pattern = '(?i)\b429\b|rate limit|quota exceeded' }
  @{ Name = 'network'; Pattern = '(?i)connection refused|could not resolve|name or service not known|unreachable' }
  @{ Name = 'permission'; Pattern = '(?i)permission denied|access is denied|\b403\b' }
  @{ Name = 'out-of-memory'; Pattern = '(?i)out of memory|cannot allocate|lowram|low memory' }
)
$found = @()
foreach ($s in $signatures) { $c = Count-MatchingLines $s.Pattern; if ($c) { $found += [pscustomobject]@{ signature = $s.Name; lines = $c } } }

$blocked = ($secretLines -gt 0) -or ($destructiveLines -gt 0)
$diagnosis = [ordered]@{
  log = [IO.Path]::GetFileName($LogFile)
  lines_scanned = $lines.Count
  secret_pattern_lines = $secretLines
  destructive_pattern_lines = $destructiveLines
  signatures = @($found)
  verdict = $(if ($secretLines -gt 0) { 'blocked-secret-pattern' } elseif ($destructiveLines -gt 0) { 'blocked-destructive-pattern' } elseif ($found.Count) { 'failure-signatures' } else { 'clean' })
  note = 'counts only: no log text is copied into this diagnosis; the medic never retries, merges or posts'
}
$json = $diagnosis | ConvertTo-Json -Compress -Depth 4
if ($HomeDir) {
  $stateDir = Join-Path $HomeDir 'state'
  $null = New-Item -ItemType Directory -Force -Path $stateDir
  [IO.File]::WriteAllText((Join-Path $stateDir 'pipeline-medic-last.txt'), $json + "`n")
}
$json
if ($blocked) { exit 2 }
exit 0
