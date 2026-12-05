# Functions only; dot-source it. No side effects at load.
# What a lane start needs before it may run: a per-lane single-instance lock, the RAM floor with a bounded wait, and the day cap.
#
# The lock is an OS file handle opened with FileShare.None, not a pid file: when the process dies for any reason the OS closes the handle, so a
# crash can never leave a lane locked for good. The file content (pid, start time) is for a human on a system that lets a held file be read; Windows does not.
Set-StrictMode -Version Latest

$script:LaneRamFloorMb = 800      # below this a start waits, then logs skipped-lowram (an MCP-heavy session fails to start on less)
$script:LaneRamWaitMaxMin = 5     # the longest a start waits for RAM, in minutes
$script:LaneMaxRunsPerDay = 8     # real runs per lane per calendar day; beyond it a start logs skipped-daycap

function Get-JobPilotHome { if ($env:JOBPILOT_HOME) { $env:JOBPILOT_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.jobpilot' } }

function Get-LaneStateDir([string]$HomeDir = '') {
  if (-not $HomeDir) { $HomeDir = Get-JobPilotHome }
  Join-Path $HomeDir 'state'
}

# ---------------------------------------------------------------- single-instance lock
function Get-LaneLockPath([string]$Lane, [string]$StateDir = '') {
  if (-not $StateDir) { $StateDir = Get-LaneStateDir }
  Join-Path $StateDir "$Lane.lock"
}

# The held handle, or $null when another process holds the lock (the caller logs skipped-lockheld and exits 0). Keep the handle open for the whole run.
function Open-LaneLock([string]$LockPath) {
  $dir = Split-Path -Parent $LockPath
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Force -Path $dir }
  try { $fs = [IO.File]::Open($LockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) } catch [IO.IOException] { return $null }
  $fs.SetLength(0)
  $bytes = [Text.UTF8Encoding]::new($false).GetBytes("pid=$PID started=$([datetime]::UtcNow.ToString('o'))")
  $fs.Write($bytes, 0, $bytes.Length); $fs.Flush()
  $fs
}

function Close-LaneLock($Handle, [string]$LockPath = '') {
  if ($Handle) { $Handle.Dispose() }
  if ($LockPath) { Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue }
}

# Read-only probe for the tick: true when a run holds the lock. Takes and releases the lock itself, so it never starts anything.
function Test-LaneLockHeld([string]$LockPath) {
  $h = Open-LaneLock $LockPath
  if ($null -eq $h) { return $true }
  Close-LaneLock $h $LockPath
  $false
}

# ---------------------------------------------------------------- RAM floor
function Get-FreeMb {
  if ($IsWindows) { return [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024) }
  if ($IsLinux) {
    $l = Select-String -LiteralPath '/proc/meminfo' -Pattern '^MemAvailable:\s+(\d+) kB' | Select-Object -First 1
    return [int]([long]$l.Matches[0].Groups[1].Value / 1024)
  }
  # macOS: free + inactive + speculative pages
  $vm = & vm_stat
  $size = [long]([regex]::Match(($vm | Select-Object -First 1), 'page size of (\d+)').Groups[1].Value)
  $pages = 0L
  foreach ($k in 'Pages free', 'Pages inactive', 'Pages speculative') { $m = $vm | Select-String -Pattern "^${k}:\s+(\d+)" | Select-Object -First 1; if ($m) { $pages += [long]$m.Matches[0].Groups[1].Value } }
  [int]($pages * $size / 1MB)
}

# Waits up to $WaitMaxMin minutes (one reading per minute) for $MinFreeMb; returns the last reading. The caller logs skipped-lowram when it is
# still under the floor. $GetFree and $Sleep are injectable so a test needs neither real RAM nor real time. WaitMaxMin 0 never sleeps.
function Wait-FreeRam([int]$MinFreeMb = $script:LaneRamFloorMb, [int]$WaitMaxMin = $script:LaneRamWaitMaxMin, [scriptblock]$GetFree = { Get-FreeMb }, [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s }) {
  $waited = 0
  $free = & $GetFree
  while ($free -lt $MinFreeMb -and $waited -lt $WaitMaxMin) { & $Sleep 60; $waited++; $free = & $GetFree }
  $free
}

# ---------------------------------------------------------------- day cap
# Real runs today for one lane, counted from run.log. Not counted: ran-idle (it did no work), any skipped-* line, and a run of 0 or 1 turns that cost
# nothing (it died at login or start and did no work; counting it would lock the lane out after a renewed credential). A line without turns= (older shape)
# still counts. state/daycap-reset-<lane>.txt holds a time written by the owner: only today's runs after it count, a marker dated another day is ignored
# (a reset lasts one day), an unreadable marker resets nothing, and run.log is never touched.
# "Today" is the LOCAL calendar day everywhere (run.log lines are stamped with local time and offset; the marker is compared by instant, its day by local date).
function Get-RunsToday([string]$RunLog, [string]$Lane, [string]$StateDir = '') {
  if (-not (Test-Path -LiteralPath $RunLog)) { return 0 }
  if (-not $StateDir) { $StateDir = Get-LaneStateDir }
  $d = Get-Date -Format 'yyyy-MM-dd'
  $laneRe = [regex]::Escape($Lane)
  # `status=ran\b` would also match status=ran-idle (a word boundary sits before the hyphen), hence the lookahead.
  $rows = @(Select-String -LiteralPath $RunLog -Pattern "^$d.* lane=$laneRe .*status=ran(?![-\w])" | Where-Object { $_.Line -notmatch ' turns=[01] usd_equiv=0(\.0+)?(\s|$)' })
  $mark = Join-Path $StateDir "daycap-reset-$Lane.txt"
  if (Test-Path -LiteralPath $mark) {
    try {
      $t = [datetimeoffset]::Parse(([string](Get-Content -Raw -LiteralPath $mark)).Trim())
      if ($t.ToLocalTime().ToString('yyyy-MM-dd') -eq $d) { $rows = @($rows | Where-Object { [datetimeoffset]::Parse(($_.Line -split ' ', 2)[0]) -gt $t }) }
    } catch { }
  }
  $rows.Count
}

function Test-DayCapReached([string]$RunLog, [string]$Lane, [string]$StateDir = '', [int]$Max = $script:LaneMaxRunsPerDay) {
  (Get-RunsToday $RunLog $Lane $StateDir) -ge $Max
}
