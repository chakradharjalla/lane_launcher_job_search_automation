# Free-disk floor and output cap. Pure functions, no top-level side effects: dot-sourced by the lane launcher,
# the OpenCode session adapter and disk-sentinel.ps1, and by tests/disk.test.ps1.
#
# Why: an unattended model session once ran `type X >> X` as a background shell. The file doubled until the system drive had 0.39 GB free
# and the container runtime could not start. The launcher had a RAM floor and nothing for the disk, and no cap on what a session writes.
#
# What a launcher can and cannot do: a session it starts is watched (Wait-ProcessWithOutputCap) and stopped when a text file under a watched root
# passes the cap. A session the owner starts by hand is outside the launcher; disk-sentinel.ps1 sweeps the same roots from a scheduled task and
# cuts an oversize file to the cap (it does not kill a process it did not start).

$DiskFloorGb = 10      # a lane start is refused under this (skipped-lowdisk)
$DiskWarnGb  = 20      # a warning under this, nothing refused
$OutputCapMb = 10      # a text file a session writes under a watched root may not pass this
# shortcut: extension list, not content sniffing; a runaway writing .bin or no extension is not caught, add the extension when one shows up.
$OutputCapExt      = @('.md', '.txt', '.log', '.out', '.err', '.json', '.jsonl', '.ndjson', '.csv')
$OutputCapSkipDirs = @('node_modules', '.git')   # git packs and installed binaries are not session output
$OutputCapGrowMb   = 1  # a file already over the cap when the watch starts is only a breach once it has grown by more than this
$OutputCapEmergencyMb = 1024   # the sentinel cuts a file this big on sight: nothing legitimate in the scratch folder is that large, and a runaway reaches it in one pass

function Get-DiskHome { if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' } }

# Free space in GB on the volume that holds $Path (default: the system temp folder, where the scratch files land).
function Get-FreeDiskGb([string]$Path = [IO.Path]::GetTempPath()) {
  $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
  [math]::Round(([IO.DriveInfo]::new($root)).AvailableFreeSpace / 1GB, 1)
}

# 'refuse' under the floor, 'warn' under the warning level, else 'ok'. The numbers are explicit so a test needs no real disk.
function Get-DiskVerdict([double]$FreeGb, [double]$FloorGb = $DiskFloorGb, [double]$WarnGb = $DiskWarnGb) {
  if ($FreeGb -lt $FloorGb) { return 'refuse' }
  if ($FreeGb -lt $WarnGb) { return 'warn' }
  'ok'
}

# The OpenCode scratch folder under the system temp dir, and the staging folder of the job-search home.
function Get-OutputCapRoots { @((Join-Path ([IO.Path]::GetTempPath()) 'opencode'), (Join-Path (Get-DiskHome) 'staging')) }

# Text output files under the roots, pruning node_modules and .git. A missing root is skipped.
function Get-OutputFiles([string[]]$Roots) {
  foreach ($r in $Roots) {
    if (-not $r -or -not (Test-Path -LiteralPath $r -PathType Container)) { continue }
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($r)
    while ($stack.Count) {
      $d = $stack.Pop()
      try { foreach ($sub in [IO.Directory]::EnumerateDirectories($d)) { if ((Split-Path -Leaf $sub) -notin $OutputCapSkipDirs) { $stack.Push($sub) } } } catch { }
      try { foreach ($f in [IO.Directory]::EnumerateFiles($d)) { if ([IO.Path]::GetExtension($f).ToLowerInvariant() -in $OutputCapExt) { $f } } } catch { }
    }
  }
}

function Get-OverCapFiles([string[]]$Roots, [long]$CapBytes) {
  foreach ($f in Get-OutputFiles $Roots) {
    try { $len = ([IO.FileInfo]::new($f)).Length } catch { continue }
    if ($len -gt $CapBytes) { [pscustomobject]@{ Path = $f; Length = $len } }
  }
}

# The state of the roots when a watch starts: files already over the cap are remembered, so one old oversize file does not stop every run.
function New-OutputCapGuard([string[]]$Roots = (Get-OutputCapRoots), [long]$CapBytes = ($OutputCapMb * 1MB)) {
  $base = @{}
  foreach ($o in Get-OverCapFiles $Roots $CapBytes) { $base[$o.Path] = $o.Length }
  [pscustomobject]@{ Roots = $Roots; CapBytes = $CapBytes; Baseline = $base }
}

# The first file that is over the cap and is new, or has grown past its baseline by more than $OutputCapGrowMb; $null when there is none.
function Test-OutputCapGuard($Guard) {
  foreach ($o in Get-OverCapFiles $Guard.Roots $Guard.CapBytes) {
    $b = $Guard.Baseline[$o.Path]
    if ($null -eq $b -or $o.Length -gt ($b + $OutputCapGrowMb * 1MB)) { return $o }
  }
  $null
}

# Cut a file to the cap in place (the head stays, for diagnosis). True when it was cut. Call it after the writer is stopped: a live appender
# would carry on from the new end.
function Limit-OutputFile([string]$Path, [long]$CapBytes) {
  try {
    $fs = [IO.File]::Open($Path, 'Open', 'Write', 'ReadWrite,Delete')
    try { if ($fs.Length -gt $CapBytes) { $fs.SetLength($CapBytes); return $true } } finally { $fs.Dispose() }
  } catch { }
  $false
}

# Waits for a process like WaitForExit($TimeoutMs) but looks at the guard every $PollMs. On a breach it kills the process tree, then cuts the file.
# Returns TimedOut (the wall clock ran out; the caller kills, as it always did), Breach (the file object or $null) and Truncated.
function Wait-ProcessWithOutputCap([Diagnostics.Process]$Proc, [int]$TimeoutMs, $Guard, [int]$PollMs = 15000) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $left = $TimeoutMs - [int]$sw.ElapsedMilliseconds
    if ($left -le 0) { return [pscustomobject]@{ TimedOut = $true; Breach = $null; Truncated = $false } }
    if ($Proc.WaitForExit([math]::Min($PollMs, $left))) { return [pscustomobject]@{ TimedOut = $false; Breach = $null; Truncated = $false } }
    $b = if ($Guard) { Test-OutputCapGuard $Guard } else { $null }
    if ($b) {
      try { $Proc.Kill($true) } catch { }   # $true = the whole process tree, on every OS
      $null = $Proc.WaitForExit(10000)
      return [pscustomobject]@{ TimedOut = $false; Breach = $b; Truncated = (Limit-OutputFile $b.Path $Guard.CapBytes) }
    }
  }
}

function Format-OutputCapError($Breach, [long]$CapBytes, [bool]$Cut = $true) {
  $tail = if ($Cut) { 'the session was stopped and the file cut to the cap' } else { 'the session was stopped; the file could NOT be cut (a writer outside the session still holds it)' }
  "OUTPUT CAP: $($Breach.Path) reached $([math]::Round($Breach.Length / 1MB)) MB (cap $([math]::Round($CapBytes / 1MB)) MB); $tail"
}

# One pass for a scheduled task (disk-sentinel.ps1). Returns Cut (the files it cut, with the size before) and State (path -> length of every over-cap file after
# this pass; hand it back as $Previous on the next pass). The folder is shared scratch space, so with history a file over the cap is cut only when it grew by more than
# $OutputCapGrowMb since the last pass, or is past $OutputCapEmergencyMb: a 12 MB artifact someone downloaded must not lose its tail on sight. $Previous = $null means
# no history, and every over-cap file is cut (a direct caller that wants that); the sentinel starts from an empty table instead.
function Invoke-OutputCapSweep([string[]]$Roots = (Get-OutputCapRoots), [long]$CapBytes = ($OutputCapMb * 1MB), $Previous = $null) {
  $cut = @(); $state = @{}
  foreach ($o in @(Get-OverCapFiles $Roots $CapBytes)) {
    $prev = if ($null -ne $Previous) { $Previous[$o.Path] } else { $null }
    $runaway = ($null -eq $Previous) -or ($o.Length -gt ($OutputCapEmergencyMb * 1MB)) -or ($null -ne $prev -and $o.Length -gt ($prev + $OutputCapGrowMb * 1MB))
    if ($runaway -and (Limit-OutputFile $o.Path $CapBytes)) { $cut += $o; $state[$o.Path] = $CapBytes } else { $state[$o.Path] = $o.Length }
  }
  [pscustomobject]@{ Cut = $cut; State = $state }
}
