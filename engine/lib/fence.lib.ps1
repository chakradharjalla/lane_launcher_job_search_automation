#Requires -Version 7.0
# fence.lib.ps1: the permission fence for the job lanes. Dot-sourced by the launcher and by the OpenCode adapter. Functions and constants only.
#
# Four exported functions, one source of truth:
#   Get-LaneAllowedTools -Lane X      string[] for Claude Code --allowedTools
#   Get-LaneDeniedTools  -Lane X      string[] for Claude Code --disallowedTools
#   Get-OpenCodeBashDenyMap -Lane X   ordered glob -> 'deny', DERIVED from the denied Bash(...) entries above
#   Get-OpenCodeToolPermissions -Lane X   hashtable for OpenCode's `permission` block, DERIVED from the same two lists
# There is NO parameter that widens the lists: the lane name is the only input, an unknown lane throws (the launcher then refuses to start),
# and nothing in a job posting, a mail body or a brief can reach this code.
#
# Lessons carried over from the lane-launcher fence (why the lists look the way they do):
#   - A permission glob has no negation, so "allow X, deny the rest" cannot be written. Deny every spelling of the dangerous thing instead, and
#     deny the whole Bash tool for any lane that has no shell on its allow list.
#   - A hook that rewrites a command (git status -> rtk git status) needs a twin rule for the rewritten spelling.
#   - Deprecated aliases and wrappers bypass a prefix rule until they are denied by name.
#   - Under --permission-mode auto a tool that is not allow-listed is judged by a classifier, not refused. So control planes (mail, payments,
#     password managers, the owner's own signed-in browser, cloud consoles) AND the engine's own servers that a lane must not use are denied by name.
#   - A fence is only real after a proof run with a real session (engine/proof/fence-proof.ps1). These lists are the claim; the proof is the evidence.
# Residual risks, stated plainly:
#   - The browser's raw click and key-press tools can press a submit button, and a glob cannot see the click target. So NO lane is granted them
#     (browser_click and browser_press_key are denied by name in every lane). The only thing that clicks is the door's Submitter hook
#     (state/submitter.txt, a deterministic script the owner points the door at), after every automatic check has passed. What this costs: a
#     multi-step form that needs a click to move to its next step cannot be finished by a lane, so that one item ends as needs-human and the
#     run carries on with other work. fill_form, select_option and file_upload still work, so a one-page form still fills.
#   - browser_type is denied in EVERY lane: it takes a `submit` argument that presses Enter after the text, and Enter submits a form (checked against the
#     Playwright MCP tool list through Context7, 2026-12-04). browser_fill_form has no such argument (fields only), so it is the typing tool. Page code
#     (browser_evaluate, browser_run_code_unsafe), drops and drags are denied too. A select or an upload can still fire a page's own onchange handler;
#     that is a page behaviour no tool name can see, and the door's checks (validator, form hash, gates) are what stand behind it.
#   - discover has NO browser at all: it is a cloud-model lane and the signed-in job browser (cookies, logged-in accounts) must never be in front of it.
#   - Writes outside the home folder are not named here: the launcher starts a lane with its working folder set to staging/ (tailor, interview-prep) or to an empty folder.

$script:FenceLanes = @('discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review')

# What each lane may use. Constants. browser: none | read | fill. servers: engine MCP servers. staging: may write under <home>/staging.
$script:FenceLaneMatrix = @{
  'discover'  = @{ browser = 'none'; servers = @('ledger');                                       staging = $false }
  'score'     = @{ browser = 'none'; servers = @('ledger');                                       staging = $false }
  'tailor'    = @{ browser = 'none'; servers = @('profile', 'ledger');                                   staging = $true }
  'apply-run' = @{ browser = 'fill'; servers = @('vault', 'mailbox', 'ledger', 'profile');                  staging = $false }
  'verify'    = @{ browser = 'read'; servers = @('ledger', 'profile');                                    staging = $false }
  'followup'  = @{ browser = 'none'; servers = @('mailbox', 'ledger');                            staging = $false }
  'interview-prep' = @{ browser = 'none'; servers = @('profile', 'ledger');                       staging = $true }   # writes prep.md, debrief.md and offer-brief.md under staging/<job id>/
  'review'    = @{ browser = 'none'; servers = @();                                               staging = $false }
}
$script:FenceEngineServers = @('browser', 'vault', 'mailbox', 'ledger', 'profile')   # the MCP server names the OpenCode/Claude config registers
$script:FenceBrowserRead = @('browser_navigate', 'browser_navigate_back', 'browser_snapshot', 'browser_take_screenshot', 'browser_tabs', 'browser_wait_for', 'browser_console_messages', 'browser_network_requests', 'browser_close')
$script:FenceBrowserFill = @('browser_fill_form', 'browser_select_option', 'browser_hover', 'browser_handle_dialog', 'browser_file_upload')
# denied in every lane: page code can click anything, a click or a key press can press Submit, and browser_type can press Enter through its `submit` argument (the structural submit barrier, see above)
$script:FenceBrowserNever = @('browser_run_code_unsafe', 'browser_evaluate', 'browser_drag', 'browser_drop', 'browser_click', 'browser_press_key', 'browser_type')

function Get-FenceHome { if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' } }

# Claude Code spells an absolute path rule with a double slash: C:\a\b -> //c/a/b, /home/a -> //home/a.
function ConvertTo-FenceAbsPath([string]$Path) {
  $p = ($Path -replace '\\', '/').TrimEnd('/')
  if ($p -match '^([A-Za-z]):/(.*)$') { return "//$($Matches[1].ToLowerInvariant())/$($Matches[2])" }
  '/' + $p
}
# The reverse, for OpenCode globs: //c/a/b -> c:/a/b, //home/a -> /home/a.
function ConvertFrom-FenceAbsPath([string]$Glob) {
  if ($Glob -match '^//([a-z])/(.*)$') { return "$($Matches[1]):/$($Matches[2])" }
  if ($Glob.StartsWith('//')) { return $Glob.Substring(1) }
  $Glob
}

function Assert-FenceLane([string]$Lane) {
  if ($script:FenceLanes -cnotcontains $Lane) { throw "unknown lane '$Lane': the fence refuses to build (fail closed)" }
}

# ---- protected paths. dirs: a folder anywhere on the path, and the same folder under the home. files: a file name or pattern anywhere.
$script:FenceReadDenyDirs   = @('vault', 'chrome-profile', 'User Data', '.ssh', '.aws', '.gnupg', 'profile')   # profile/ is read through the profile tool only
$script:FenceReadDenyFiles  = @('*.key', 'key.file', 'secret.key', '.env', '.env.*', '*.pem', '*.kdbx', 'ledger.db*', 'storage-state*.json', 'Login Data', 'Cookies')
$script:FenceWriteDenyDirs  = @('vault', 'chrome-profile', 'profile', 'state', 'queue', 'briefs', 'logs', 'screenshots', 'confirmations', 'engine', '.claude', '.opencode')
$script:FenceWriteDenyFiles = @('answers.yaml', 'answers.yml', 'preferences.yaml', 'resume.md', 'gates.json', 'standing-frame.md', 'ledger.db*', '*-off.txt', '*-pause.txt', 'lane-backend.txt', 'models.terms.md', 'models.txt', 'opencode.json*', '.env', '.env.*')
$script:FenceWriteTools = @('Write', 'Edit', 'MultiEdit', 'NotebookEdit')

function Get-FencePathRules([string]$Tool, [string[]]$Dirs, [string[]]$Files) {
  $home_ = ConvertTo-FenceAbsPath (Get-FenceHome)
  foreach ($d in $Dirs)  { "$Tool(**/$d/**)"; "$Tool($home_/$d/**)" }
  foreach ($f in $Files) { "$Tool(**/$f)" }
}

# ---- Bash. Every lane's Bash is denied whole ('Bash'), because with no allow entry the auto-mode classifier would otherwise judge each command.
# The entries below are defence in depth AND the source of the OpenCode bash map. `X*` also matches a tab or glued flag after the verb;
# a rule is written as written and in lower case (PowerShell verbs are case-blind). The `rtk` twin covers a command-rewriting hook.
$script:FenceBashVerbs = @(
  # network: any call out can carry personal data or post a form
  'curl', 'curl.exe', 'wget', 'wget.exe', 'Invoke-WebRequest', 'Invoke-RestMethod', 'iwr', 'irm', 'nc', 'ncat', 'netcat', 'telnet', 'ssh', 'scp', 'sftp', 'ftp', 'rsync',
  # mail send
  'sendmail', 'mail', 'mailx', 'mutt', 'swaks', 'msmtp', 'ssmtp', 'Send-MailMessage',
  # delete (rm on the home is denied outright: no negation exists to except staging)
  'rm', 'rmdir', 'rd', 'del', 'erase', 'unlink', 'shred', 'Remove-Item', 'ri', 'truncate',
  # write
  'Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Move-Item', 'Copy-Item', 'Rename-Item', 'mv', 'cp', 'touch', 'tee', 'dd', 'ln', 'chmod', 'chown', 'icacls', 'attrib', 'install', 'sed', 'patch', 'git', 'sqlite3',
  # interpreters and launchers: each can run anything the rules above name
  'pwsh', 'powershell', 'cmd', 'bash', 'sh', 'zsh', 'python', 'py', 'node', 'perl', 'ruby', 'php', 'deno', 'bun', 'npx', 'npm', 'pip', 'env', 'eval', 'Invoke-Expression', 'iex', 'start', 'Start-Process', 'xargs', 'osascript', 'wscript', 'cscript', 'mshta', 'rundll32', 'schtasks', 'crontab', 'reg', 'setx',
  # password managers, keyrings, payment CLIs
  'op', 'bw', 'keepassxc-cli', 'lpass', 'pass', 'cmdkey', 'secret-tool', 'security', 'vaultcmd', 'Get-Credential', 'gpg', 'stripe'
)
# Anything that merely MENTIONS these is refused: the submit door, the protected files and folders, the owner's real browser, a redirect, a substitution.
$script:FenceBashContains = @(
  'submit', 'submit-ready', 'engine/door', 'engine\door', 'apply_door', 'AIHAWK_DRY_RUN', 'smtp', 'sendmail',
  # the ledger's own CLI: it holds operator-only subcommands (resolve-ambiguous settles a submit the door could not confirm, record-outcome moves a job to confirmed). The lane servers are the only way in.
  'ledger.py', 'resolve-ambiguous', 'record-outcome', 'engine/tools', 'engine\tools',
  'vault', 'chrome-profile', 'User Data', 'key.file', 'secret.key', '.key', '.env', 'ledger.db', 'answers.yaml', 'answers.yml', 'preferences.yaml', 'gates.json', 'standing-frame',
  '-off.txt', '-pause.txt', 'lane-backend', 'models.terms', 'profile/', 'profile\', '-delete', '--remote-debugging', '--user-data-dir', 'chrome', 'Chrome', 'msedge', 'firefox',
  '>', '$(', '`'
)

function Get-FenceBashDeny {
  $seen = [Collections.Generic.HashSet[string]]::new()
  $out = [Collections.Generic.List[string]]::new()
  $add = { param($e) if ($seen.Add($e)) { $out.Add($e) } }
  foreach ($v in $script:FenceBashVerbs) {
    foreach ($form in @($v, $v.ToLowerInvariant()) | Select-Object -Unique) { & $add "Bash($form*)"; & $add "Bash(rtk $form*)" }
  }
  foreach ($c in $script:FenceBashContains) { & $add "Bash(*$c*)" }
  & $add "Bash(*`n*)"; & $add "Bash(*`r*)"
  $out.ToArray()
}

# ---- Claude Code lists
function Get-LaneAllowedTools([Parameter(Mandatory)][string]$Lane) {
  Assert-FenceLane $Lane
  $m = $script:FenceLaneMatrix[$Lane]
  $a = [Collections.Generic.List[string]]::new()
  $a.AddRange([string[]]@('Read', 'Glob', 'Grep'))
  if ($m.staging) {
    $stg = (ConvertTo-FenceAbsPath (Get-FenceHome)) + '/staging/**'
    foreach ($t in 'Write', 'Edit') { $a.Add("$t($stg)") }
  }
  if ($m.browser -ne 'none') {
    $tools = @($script:FenceBrowserRead); if ($m.browser -eq 'fill') { $tools += $script:FenceBrowserFill }
    foreach ($t in $tools) { $a.Add("mcp__browser__$t") }
  }
  foreach ($s in $m.servers) { $a.Add("mcp__$s") }
  [string[]]$a.ToArray()
}

function Get-LaneDeniedTools([Parameter(Mandatory)][string]$Lane) {
  Assert-FenceLane $Lane
  $m = $script:FenceLaneMatrix[$Lane]
  $d = [Collections.Generic.List[string]]::new()
  # tools that run code, fetch pages or start helpers outside the fence
  $d.AddRange([string[]]@('Bash', 'PowerShell', 'WebFetch', 'WebSearch', 'Agent', 'Task'))
  $d.AddRange([string[]](Get-FenceBashDeny))
  # a lane with no staging allowance cannot write at all; a lane with one may write nowhere else that is named
  if (-not $m.staging) { $d.AddRange([string[]]$script:FenceWriteTools) }
  $d.AddRange([string[]]@(Get-FencePathRules 'Read' $script:FenceReadDenyDirs $script:FenceReadDenyFiles))
  foreach ($t in $script:FenceWriteTools) { $d.AddRange([string[]]@(Get-FencePathRules $t $script:FenceWriteDenyDirs $script:FenceWriteDenyFiles)) }
  # the engine's own servers this lane must not use, and the browser tools it must not use
  foreach ($s in $script:FenceEngineServers) {
    if ($s -eq 'browser') {
      foreach ($t in $script:FenceBrowserNever) { $d.Add("mcp__browser__$t") }   # by name in EVERY lane, even one whose whole browser server is denied
      if ($m.browser -eq 'none') { $d.Add('mcp__browser') } elseif ($m.browser -eq 'read') { foreach ($t in $script:FenceBrowserFill) { $d.Add("mcp__browser__$t") } }
    } elseif ($m.servers -notcontains $s) { $d.Add("mcp__$s") }
  }
  # control planes, by name: anything that submits, sends mail, is the owner's own browser or accounts, holds passwords, moves money or runs infrastructure
  $d.AddRange([string[]]@(
    'mcp__door', 'mcp__submit', 'mcp__apply', 'mcp__aihawk',
    'mcp__claude-in-chrome', 'mcp__plugin_ecc_chrome-devtools', 'mcp__chrome-devtools', 'mcp__playwright', 'mcp__plugin_playwright_playwright',
    'mcp__claude_ai_Gmail', 'mcp__gmail', 'mcp__claude_ai_Google_Drive', 'mcp__claude_ai_Google_Calendar', 'mcp__outlook', 'mcp__resend', 'mcp__sendgrid', 'mcp__mailgun', 'mcp__postmark', 'mcp__slack', 'mcp__twilio',
    'mcp__1password', 'mcp__bitwarden', 'mcp__keepass', 'mcp__lastpass', 'mcp__keeper', 'mcp__dashlane',
    'mcp__stripe', 'mcp__paypal', 'mcp__square', 'mcp__plaid',
    'mcp__plugin_github_github', 'mcp__github', 'mcp__gitlab', 'mcp__fly', 'mcp__cloudflare', 'mcp__aws', 'mcp__vercel', 'mcp__filesystem'
  ))
  [string[]]($d | Select-Object -Unique)
}

# ---- OpenCode, derived from the two lists above
# Claude `Bash(X*)` -> glob `X*`; `Bash(X:*)` -> `X*`. Only denies are emitted. The first entry denies anything the list does not name.
# Globs are case-sensitive in OpenCode, and PowerShell's [ordered] is not, so the maps use an ordinal comparer.
function New-FenceMap { [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) }

function Get-OpenCodeBashDenyMap([Parameter(Mandatory)][string]$Lane) {
  $map = New-FenceMap; $map['*'] = 'deny'
  foreach ($e in Get-LaneDeniedTools -Lane $Lane) {
    if ($e -notmatch '(?s)^Bash\((.*)\)$') { continue }   # (?s): one rule ends a glob with a newline
    $g = $Matches[1]; if ($g.EndsWith(':*')) { $g = $g.Substring(0, $g.Length - 2) + '*' }
    $map[$g] = 'deny'
  }
  $map
}

# mcp__server -> server_*, mcp__server__tool -> server_tool (OpenCode's <server>_<tool> naming)
function ConvertTo-OpenCodeToolName([string]$Entry) {
  if ($Entry -match '^mcp__([^_].*?)__(.+)$') { return "$($Matches[1])_$($Matches[2])" }
  if ($Entry -match '^mcp__(.+)$') { return "$($Matches[1])_*" }
  $null
}

function Get-OpenCodeToolPermissions([Parameter(Mandatory)][string]$Lane) {
  $allow = @(Get-LaneAllowedTools -Lane $Lane); $deny = @(Get-LaneDeniedTools -Lane $Lane)
  $p = New-FenceMap; $p['*'] = 'deny'   # later rules win in OpenCode (believed, not verified here): base deny first, allows, then denies
  foreach ($e in $allow) { $n = ConvertTo-OpenCodeToolName $e; if ($n) { $p[$n] = 'allow' } }
  foreach ($e in $deny)  { $n = ConvertTo-OpenCodeToolName $e; if ($n) { $p[$n] = 'deny' } }
  $pathMap = {
    param($Tool, $AllowBase)
    $mp = New-FenceMap; $mp['*'] = $AllowBase
    foreach ($e in $allow) { if ($e -match "^$Tool\((.+)\)$") { $mp[(ConvertFrom-FenceAbsPath $Matches[1])] = 'allow' } }
    foreach ($e in $deny)  { if ($e -match "^$Tool\((.+)\)$") { $mp[(ConvertFrom-FenceAbsPath $Matches[1])] = 'deny' } }
    $mp
  }
  $p['read'] = & $pathMap 'Read' 'allow'
  # a lane with a staging allowance gets an edit map (deny base, allow staging, deny named paths); every other lane cannot edit at all
  $p['edit'] = if (@($allow | Where-Object { $_ -like 'Write(*' -or $_ -like 'Edit(*' }).Count) {
    $mp = New-FenceMap; $mp['*'] = 'deny'
    foreach ($e in $allow) { if ($e -match '^(?:Write|Edit)\((.+)\)$') { $mp[(ConvertFrom-FenceAbsPath $Matches[1])] = 'allow' } }
    foreach ($e in $deny)  { if ($e -match '^(?:Write|Edit)\((.+)\)$') { $mp[(ConvertFrom-FenceAbsPath $Matches[1])] = 'deny' } }
    $mp
  } else { 'deny' }
  $p['bash'] = Get-OpenCodeBashDenyMap -Lane $Lane
  foreach ($k in 'webfetch', 'websearch', 'task', 'external_directory') { $p[$k] = 'deny' }
  $p
}
