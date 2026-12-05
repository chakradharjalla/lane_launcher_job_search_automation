#Requires -Version 7.0
# The identifier scan used by CI and pre-commit. Fixtures are built here at run time from fragments, so this file never holds a
# real-looking secret, path or address (and so it passes its own scan).
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$scan = Join-Path $PSScriptRoot '../scripts/scan-identifiers.ps1'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

function Invoke-Scan([string[]]$Paths) { $o = (& $scan -Path $Paths 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
function New-Fixture([string]$Dir, [string]$Name, [string]$Content) { $f = Join-Path $Dir $Name; New-Item -ItemType Directory -Force -Path (Split-Path $f) | Out-Null; Set-Content -LiteralPath $f -Value $Content; $f }

$d = New-TestScratch 'scan'
try {
  $drive = 'C' + ':'
  $bad = [ordered]@{
    'windows user path'     = "path = $drive" + '\Users\' + 'someone\project'
    'code_base path (back)' = "path = $drive" + '\code' + '_base\thing'
    'code_base path (fwd)'  = "path = $drive" + '/code' + '_base/thing'
    'private key header'    = '-----BEGIN ' + 'RSA PRIVATE KEY-----'
    'ssh key header'        = '-----BEGIN ' + 'OPENSSH PRIVATE KEY-----'
    'email other domain'    = 'mail jane' + '@' + 'corp.test.org please'
    'email on a subdomain'  = 'mail jane' + '@' + 'mail.example.com please'
    'gitlab token'          = 'tok = glpat' + '-' + ('a' * 20)
    'github token'          = 'tok = ghp' + '_' + ('A' * 36)
    'sk key'                = 'key = sk' + '-' + ('b' * 32)
  }
  foreach ($k in $bad.Keys) {
    $sub = Join-Path $d ($k -replace '\W', '_')
    $f = New-Fixture $sub 'a.txt' "line one`n$($bad[$k])`nline three"
    $r = Invoke-Scan @($sub)
    Check "flags: $k" { $r.Code } 1
    Check "names file and line for: $k" { $r.Out -match [regex]::Escape("$f`:2") } True
    Check "does not echo the matched text for: $k" { $r.Out.Contains($bad[$k].Split('=')[-1].Trim()) } False
  }

  $ok = [ordered]@{
    'plain prose'            = 'nothing to see here'
    'example.com address'    = 'mail jane' + '@' + 'example.com please'
    'package pin'            = 'npm i left-pad' + '@' + '1.3.0'
    'action pin'             = 'uses: actions/checkout' + '@' + 'v4'
    'decorator'              = 'import ' + '@' + 'types/node'
    'word that contains sk-' = 'the disk-sentinel and task-runner'
    'relative path'          = 'cd engine/tools && python ledger.py'
    'public key header'      = '-----BEGIN ' + 'PUBLIC KEY-----'
  }
  foreach ($k in $ok.Keys) {
    $sub = Join-Path $d ('ok_' + ($k -replace '\W', '_'))
    [void](New-Fixture $sub 'a.txt' $ok[$k])
    Check "passes: $k" { (Invoke-Scan @($sub)).Code } 0
  }

  $mix = Join-Path $d 'mix'
  [void](New-Fixture $mix '.git/config' ("url = $drive" + '\Users\' + 'x'))
  [void](New-Fixture $mix 'node_modules/p/i.js' ("$drive" + '/code' + '_base'))
  [void](New-Fixture $mix 'clean.md' 'fine')
  Check 'a hit inside .git or node_modules is not scanned' { (Invoke-Scan @($mix)).Code } 0
  $single = New-Fixture $mix 'one.ps1' ("x = $drive" + '\Users\' + 'q')
  Check 'a single file path argument is scanned (pre-commit passes files)' { (Invoke-Scan @($single)).Code } 1
  Check 'two files, one clean one dirty: exit 1' { (Invoke-Scan @((Join-Path $mix 'clean.md'), $single)).Code } 1
  Check 'a missing path is an error, not a pass' { (Invoke-Scan @((Join-Path $d 'nope'))).Code -ne 0 } True
  Check 'a clean run says how many files it scanned' { (Invoke-Scan @((Join-Path $mix 'clean.md'))).Out -match 'scanned 1 file' } True
  $bin = Join-Path $d 'bin'; New-Item -ItemType Directory -Force -Path $bin | Out-Null
  [IO.File]::WriteAllBytes((Join-Path $bin 'x.png'), [Text.Encoding]::ASCII.GetBytes("$drive" + '\Users\' + 'x'))
  Check 'binary-looking extensions are skipped' { (Invoke-Scan @($bin)).Code } 0
} finally { Remove-TestScratch $d }

# The files this task shipped must pass their own scan.
$own = @('scripts', '.github', 'lanes', 'agents', '.opencode', '.zed', 'SECURITY.md', 'RESPONSIBLE-USE.md', 'CONTRIBUTING.md', '.gitleaks.toml', '.pre-commit-config.yaml', 'tests/register.test.ps1', 'tests/blockers.test.ps1', 'tests/assets.test.ps1', 'tests/scan-identifiers.test.ps1', 'engine/register', 'engine/blockers.ps1') | ForEach-Object { Join-Path $root $_ }
Check 'the scanner, CI and docs of this repo are clean under their own scan' { $r = Invoke-Scan $own; if ($r.Code) { $r.Out } else { 'clean' } } 'clean'
Complete-Test
