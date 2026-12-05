#Requires -Version 7.0
# pipeline-medic.ps1: deterministic log diagnosis, counts only. Secret/destructive fixture text is built at runtime
# in a scratch folder so no pattern-shaped string lives in the repo.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$script = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../engine/pipeline-medic.ps1'))

function Invoke-Medic([string]$Log, [string]$Home1 = '') {
  $a = @('-NoProfile', '-File', $script, '-LogFile', $Log)
  if ($Home1) { $a += @('-HomeDir', $Home1) }
  $o = & pwsh @a 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($o | ForEach-Object { "$_" }) -join "`n") }
}

$scratch = New-TestScratch 'pm'
try {
  $clean = Join-Path $scratch 'clean.log'
  [IO.File]::WriteAllText($clean, "starting`nall 12 checks`nPASS done`n")
  $r = Invoke-Medic $clean
  $o = $r.Text | ConvertFrom-Json
  Check 'clean log: exit 0, verdict clean, counts only' { "$($r.Code)/$($o.verdict)/$($o.secret_pattern_lines)/$($o.destructive_pattern_lines)/$($o.lines_scanned -ge 3)" } '0/clean/0/0/True'

  $sig = Join-Path $scratch 'sig.log'
  [IO.File]::WriteAllText($sig, "FAIL test_one`nAssertionError: expected 1 got 2`nrequest timed out after 30s`nHTTP 429 too many`n")
  $r = Invoke-Medic $sig
  $o = $r.Text | ConvertFrom-Json
  $names = (@($o.signatures) | ForEach-Object { $_.signature }) -join ','
  Check 'failure log: signatures named (test-failure, timeout, rate-limit), exit 0' { "$($r.Code)/$($o.verdict)/$names" } '0/failure-signatures/test-failure,timeout,rate-limit'

  $secretWord = 'sk' + '-'
  $secret = $secretWord + ('x' * 24)
  $sec = Join-Path $scratch 'secret.log'
  [IO.File]::WriteAllText($sec, "leaked $($secret) in output`n")
  $r = Invoke-Medic $sec (Join-Path $scratch 'home1')
  $o = $r.Text | ConvertFrom-Json
  Check 'secret pattern: exit 2, verdict blocked-secret-pattern, the secret text appears nowhere in stdout or the state file' {
    $stateText = Get-Content -Raw -LiteralPath (Join-Path $scratch 'home1/state/pipeline-medic-last.txt')
    "$($r.Code)/$($o.verdict)/$($o.secret_pattern_lines)/$($r.Text.Contains($secret))/$($stateText.Contains($secret))"
  } '2/blocked-secret-pattern/1/False/False'

  $dest = Join-Path $scratch 'dest.log'
  [IO.File]::WriteAllText($dest, "running: git push --force origin main`n")
  $r = Invoke-Medic $dest
  $o = $r.Text | ConvertFrom-Json
  Check 'destructive pattern: exit 2, verdict blocked-destructive-pattern' { "$($r.Code)/$($o.verdict)/$($o.destructive_pattern_lines)" } '2/blocked-destructive-pattern/1'

  $r = Invoke-Medic (Join-Path $scratch 'missing.log')
  Check 'missing log: exit 3 with error code, no diagnosis invented' { "$($r.Code)/$($r.Text -match 'log-not-found')" } '3/True'

  $src = Get-Content -Raw -LiteralPath $script
  Check 'the medic never retries, merges, posts or downloads: no retry/merge/agent/HTTP verbs in code' {
    $codeOnly = ($src -split "`n" | Where-Object { $_ -notmatch '^\s*#' -and $_ -notmatch '^\s*<#' }) -join "`n"
    $codeOnly -notmatch 'Invoke-RestMethod|Invoke-WebRequest|gh\s|glab|Start-Process|& gradual|retry'
  } True
  Check 'the medic reads the shared qa rules, not a private copy' { ($src -match 'Get-QaChecks') -and ($src -notmatch 'secretPatterns\s*=') } True
} finally { Remove-TestScratch $scratch }
Complete-Test
