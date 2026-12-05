#Requires -Version 7.0
# mcp-config.lib.ps1: how the engine's MCP servers are started, in ONE place. Functions and constants only; dot-source it AFTER fence.lib.ps1 (it reads the lane matrix there).
# Both backends build their server list from here: the OpenCode adapter (opencode-session.ps1, config in OPENCODE_CONFIG_CONTENT, commands relative to the repo root) and the
# Claude launcher (launcher.lib.ps1, a file in the owner's state folder, absolute paths). The .sh twin of the adapter mirrors the interpreter rule in a small `case`.
#
# The interpreter rule: Windows -> `python`; elsewhere -> `python3` (a stock Mac has no `python`, and `python3` on Windows is often the Microsoft Store stub).
# JOBPILOT_PYTHON overrides it only when it is a bare command name or an absolute path with no shell metacharacter (an unsafe value is ignored, never used).
# Every Python server is started with -I (isolated mode: no PYTHON* variables, no user site, no script folder on the path) as its FIRST argument.
# Server arguments: ledger gets `--lane <lane>` (ledger_mcp.py exits 3 without it); profile (read-only), vault and mailbox (stand-ins) take none.
# Environment: JOBPILOT_HOME reaches every Python server (the OpenCode adapter exports it to OpenCode, which passes its own environment on; the Claude file names it per server).
# The ledger entry also gets JOBPILOT_RUN_ID, the id the launcher claimed the pulled job with, so the lane can act on its own claim. No secret is ever put in a server environment.
Set-StrictMode -Version Latest

$script:McpBrowserArgv = @('npx', '@playwright/mcp@0.0.86', '--cdp-endpoint=http://localhost:9222')   # pinned package, loopback CDP endpoint only
$script:McpBareRe = '\A[A-Za-z0-9._][A-Za-z0-9._-]*\z'                                                # a bare command name (\z, not $: a trailing newline must not pass)
$script:McpRunIdRe = '\A[A-Za-z0-9._:-]{1,80}\z'                                                       # the ledger server's rule for a run id
$script:McpAbsRe  = '\A(?:[A-Za-z]:[\\/]|/)[A-Za-z0-9._/\\ @-]+\z'                                    # an absolute path; the list has no shell metacharacter, and no shell is used

function Get-EnginePython([bool]$Windows = $IsWindows) {
  $o = $env:JOBPILOT_PYTHON
  if ($o -cmatch $script:McpBareRe -or $o -cmatch $script:McpAbsRe) { return $o }
  if ($Windows) { 'python' } else { 'python3' }
}

function Test-McpRunId([string]$Id) { $Id -cmatch $script:McpRunIdRe }

# The servers a lane may use: its fence servers, plus the browser when its mode is not 'none' (the same rule as the fence's allow list).
function Get-LaneMcpServers([string]$Lane) {
  if ($script:FenceLanes -cnotcontains $Lane) { throw "unknown lane '$Lane': no MCP servers are built (fail closed)" }
  $m = $script:FenceLaneMatrix[$Lane]
  @($m.servers) + @(if ($m.browser -ne 'none') { 'browser' })
}

# name -> argv (command first). $ToolsDir: 'engine/tools' for a command relative to the repo root, or an absolute folder.
function Get-McpServerArgv([string]$Lane, [string]$ToolsDir, [string]$Python = (Get-EnginePython)) {
  $argv = [ordered]@{}
  foreach ($s in @(Get-LaneMcpServers $Lane)) {
    if ($s -eq 'browser') { $argv[$s] = [string[]]$script:McpBrowserArgv; continue }
    $script_ = if ([IO.Path]::IsPathRooted($ToolsDir)) { Join-Path $ToolsDir "${s}_mcp.py" } else { "$ToolsDir/${s}_mcp.py" }
    $argv[$s] = [string[]](@($Python, '-I', $script_) + @(if ($s -eq 'ledger') { '--lane'; $Lane }))
  }
  $argv
}

# OpenCode: mcp.servers.<name> = { type = local; command = [argv]; environment = {...} } (field names checked against the OpenCode MCP docs: `environment` is added to OpenCode's inherited environment).
# No machine path (commands are relative to the repo root the session runs in); the adapter exports JOBPILOT_HOME itself. $RunId '' = none.
function New-OpenCodeMcpServers([string]$Lane, [string]$RunId = '') {
  if ($RunId -and -not (Test-McpRunId $RunId)) { throw 'refusing an unsafe run id (letters, digits, . _ : - only, at most 80 characters)' }
  $out = [ordered]@{}
  foreach ($kv in (Get-McpServerArgv $Lane 'engine/tools').GetEnumerator()) {
    $out[$kv.Key] = [ordered]@{ type = 'local'; command = [string[]]$kv.Value }
    if ($kv.Key -eq 'ledger' -and $RunId) { $out[$kv.Key]['environment'] = [ordered]@{ JOBPILOT_RUN_ID = $RunId } }
  }
  $out
}

# Claude Code: { "mcpServers": { name: { type, command, args, env } } } for --mcp-config. Absolute script paths; env carries JOBPILOT_HOME (and the ledger's JOBPILOT_RUN_ID), never a secret.
# On native Windows the npx browser server runs through `cmd /c` (npx is a .cmd shim). A lane with no servers gets {"mcpServers":{}}: with --strict-mcp-config it inherits none.
function New-ClaudeMcpConfig([string]$Lane, [string]$HomeDir, [string]$EngineDir, [string]$RunId = '') {
  if ($RunId -and -not (Test-McpRunId $RunId)) { throw 'refusing an unsafe run id (letters, digits, . _ : - only, at most 80 characters)' }
  $tools = [IO.Path]::GetFullPath((Join-Path $EngineDir 'tools')); $home_ = [IO.Path]::GetFullPath($HomeDir)
  $servers = [ordered]@{}
  foreach ($kv in (Get-McpServerArgv $Lane $tools).GetEnumerator()) {
    $a = @($kv.Value); if ($kv.Key -eq 'browser' -and $IsWindows) { $a = @('cmd', '/c') + $a }
    $s = [ordered]@{ type = 'stdio'; command = $a[0]; args = [string[]]@($a | Select-Object -Skip 1) }
    if ($kv.Key -ne 'browser') { $s['env'] = [ordered]@{ JOBPILOT_HOME = $home_ } }
    if ($kv.Key -eq 'ledger' -and $RunId) { $s['env']['JOBPILOT_RUN_ID'] = $RunId }
    $servers[$kv.Key] = $s
  }
  [ordered]@{ mcpServers = $servers }
}
