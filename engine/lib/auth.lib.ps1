#Requires -Version 7.0
# auth.lib.ps1: where an unattended `claude -p` session gets its credential, and what to do when it stops working. Functions only: loading it does nothing.
#
# The principle, and nothing more:
#   - A long-lived token (from `claude setup-token`, only if the owner uses Claude Code) comes from the owner's own secret source. By default that is the
#     environment variable JOBPILOT_CLAUDE_TOKEN, set in the owner's OS user environment or the scheduler's task, never in this repo. A different source
#     (an OS keyring command) is a scriptblock passed as -Provider.
#   - It is put into the CHILD process's environment (ProcessStartInfo.Environment) and nowhere else: never a file, a prompt, a log line, a run record or this process's own environment.
#   - A run refuses to start when an API-key variable is present (a stray key would silently bill the API instead of the plan).
#   - An auth failure writes a stand-down marker so the next triggers of every lane skip instead of failing too. The marker holds a short hash of the credential, never the credential.
# Never run `claude setup-token` or paste a token through an agent session: the token would land in the transcript.

$script:AuthDownHours = 6   # after this many hours one run may try again (a 401 outage must not park every lane until the owner comes back)
$script:TokenEnvName = 'JOBPILOT_CLAUDE_TOKEN'
$script:ChildTokenName = 'CLAUDE_CODE_OAUTH_TOKEN'
# Variables that make claude bill an API account. ANTHROPIC_AUTH_TOKEN is the gateway key, so it is allowed ONLY for the gateway backend.
$script:ApiKeyVars = @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX')

function Get-AuthStateDir { if ($env:JOBPILOT_HOME) { Join-Path $env:JOBPILOT_HOME 'state' } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot/state' } }

# The plain token, or $null when none is configured. Callers hand it to Add-LaneTokenToStartInfo and nowhere else.
function Get-LaneToken([scriptblock]$Provider = { [Environment]::GetEnvironmentVariable($script:TokenEnvName) }) {
  try { $t = & $Provider } catch { return $null }
  if ($t -is [securestring]) { $t = [Net.NetworkCredential]::new('', $t).Password }
  $t = "$t".Trim()
  if ($t) { $t } else { $null }
}

# Child-only injection: sets the token on a ProcessStartInfo and strips every API-key variable from the child, whatever the parent holds.
function Add-LaneTokenToStartInfo([Diagnostics.ProcessStartInfo]$Psi, [string]$Token, [string]$Backend = 'max') {
  foreach ($v in $script:ApiKeyVars) { if ($Backend -ne 'gateway' -or $v -ne 'ANTHROPIC_AUTH_TOKEN') { $null = $Psi.Environment.Remove($v) } }
  if ($Backend -ne 'gateway' -and $Token) { $Psi.Environment[$script:ChildTokenName] = $Token }
}

# Names (never values) of the API-key variables that are set and not allowed for this backend. Non-empty = the launcher must refuse to start.
function Get-ApiKeyConflict([string]$Backend = 'max') {
  [string[]]@($script:ApiKeyVars | Where-Object { ($Backend -ne 'gateway' -or $_ -ne 'ANTHROPIC_AUTH_TOKEN') -and [Environment]::GetEnvironmentVariable($_) })
}

# A short, one-way mark of the credential in use. It changes when the owner stores a new token or logs in again, which lifts a stand-down.
function Get-AuthFingerprint([string]$Token) {
  if (-not $Token) { return 'login' }
  'token:' + ([BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Token))) -replace '-', '').Substring(0, 12).ToLowerInvariant()
}

# The credential the next run will use, judged without a model call. Level ok | fail. $Status is a scriptblock returning `claude auth status` JSON (a parameter so a test can feed it).
function Get-AuthState([scriptblock]$TokenProvider = { [Environment]::GetEnvironmentVariable($script:TokenEnvName) }, [scriptblock]$Status = { & claude auth status 2>$null }) {
  $tok = Get-LaneToken $TokenProvider
  if ($tok) { return [pscustomobject]@{ Mode = 'token'; Level = 'ok'; Detail = 'a long-lived token is configured (its age is not known here)'; Fingerprint = (Get-AuthFingerprint $tok) } }
  $j = try { ((& $Status) | Out-String) | ConvertFrom-Json } catch { $null }
  if (-not $j -or -not $j.PSObject.Properties['loggedIn'] -or -not $j.loggedIn) {
    return [pscustomobject]@{ Mode = 'login'; Level = 'fail'; Detail = 'not logged in; run claude auth login in your own terminal, or configure a long-lived token'; Fingerprint = 'login' }
  }
  [pscustomobject]@{ Mode = 'login'; Level = 'ok'; Detail = 'logged in'; Fingerprint = 'login' }
}

# What claude prints when the credential is refused.
function Test-AuthFailureText([string]$Text) {
  [bool]($Text -match '(?i)Failed to authenticate|Not logged in|Please run /login|Login expired|authentication_failed|OAuth (token|session)[^.]{0,60}(expired|revoked)|time limit and cannot be renewed')
}

# A run counts as auth-failed only when it failed fast AND printed such text: a long run whose handover merely quotes the phrase must not stand every lane down.
function Test-RunAuthFailed([int]$Exit, [bool]$TimedOut, [double]$Seconds, [string]$Text) {
  ($Exit -ne 0) -and (-not $TimedOut) -and ($Seconds -lt 180) -and (Test-AuthFailureText $Text)
}

# Stand-down marker: written after an auth-failed run. It stops applying when the credential changes (new fingerprint) or after $AuthDownHours.
# $Name lets the gateway stand-down (gateway-down.txt) reuse this code path; the default is the credential marker.
function Set-AuthDown([string]$Fingerprint, [string]$StateDir = (Get-AuthStateDir), [string]$Name = 'auth-down.txt') {
  $null = New-Item -ItemType Directory -Force -Path $StateDir
  [IO.File]::WriteAllText((Join-Path $StateDir $Name), "$Fingerprint`n$((Get-Date).ToString('o'))", [Text.UTF8Encoding]::new($false))
}
function Get-AuthDown([string]$StateDir = (Get-AuthStateDir), [string]$Name = 'auth-down.txt') {
  $f = Join-Path $StateDir $Name
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  $l = @(Get-Content -LiteralPath $f)
  if ($l.Count -lt 2) { return $null }
  try { [pscustomobject]@{ Fingerprint = $l[0]; At = [datetimeoffset]::Parse($l[1]) } } catch { $null }
}
function Test-AuthDown($State, [string]$StateDir = (Get-AuthStateDir), [string]$Name = 'auth-down.txt') {
  $d = Get-AuthDown $StateDir $Name
  [bool]($d -and $d.Fingerprint -eq $State.Fingerprint -and ([datetimeoffset]::Now - $d.At).TotalHours -lt $script:AuthDownHours)
}
function Clear-AuthDown([string]$StateDir = (Get-AuthStateDir), [string]$Name = 'auth-down.txt') { Remove-Item -LiteralPath (Join-Path $StateDir $Name) -Force -ErrorAction SilentlyContinue }

# Keeps a message free of anything token-shaped before it is printed, logged or posted.
function Protect-Text([string]$Text, [int]$Max = 300) {
  $t = $Text -replace '(?i)\bsk-[\w-]{10,}', '[redacted]' -replace '\b[A-Za-z0-9+/_-]{40,}\b', '[redacted]' -replace '@', '(at)'
  $t = ($t -replace '\s+', ' ').Trim()
  if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
  $t
}
