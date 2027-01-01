param(
  [string]$ClientExe   = (Join-Path $env:ProgramFiles 'Meta Horizon\Support\oculus-client\Client.exe'),
  [string]$ServiceName = 'OVRService',
  [int]$ThresholdMB    = 1500,
  [int]$PollSeconds    = 2,
  [int]$ClientExitConfirmPolls = 2,
  [int]$PartialRetrySeconds = 30,
  [int]$PartialMaxAttempts = 2,
  [string]$LogPath     = (Join-Path $PSScriptRoot 'logs\ovr-autostop.log'),
  [switch]$Once,
  [switch]$DryRun,
  [int]$SpawnWindowSeconds = 30,
  [int]$SpawnCapPerWindow  = 10,
  [switch]$ResetSpawnHold
)
$ErrorActionPreference = 'Continue'
$clientName = [System.IO.Path]::GetFileNameWithoutExtension($ClientExe)

function Write-Log([string]$msg) {
  $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
  $dir = Split-Path -Parent $LogPath
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

# Single-instance guard for the long-running watcher.
# Task Scheduler MultipleInstances=IgnoreNew protects only scheduled launches;
# it cannot stop duplicate manual/elevated/script launches of this file.
# Keep the mutex object rooted for the process lifetime.
$script:OvrWatcherMutexName = 'Global\MrCraftyHNM.OVR-AutoStop.Watcher'
$script:OvrWatcherMutexCreatedNew = $false
$script:OvrWatcherMutexAcquired = $false
try {
  $script:OvrWatcherMutex = New-Object System.Threading.Mutex($false, $script:OvrWatcherMutexName, [ref]$script:OvrWatcherMutexCreatedNew)
  try {
    $script:OvrWatcherMutexAcquired = $script:OvrWatcherMutex.WaitOne(0)
  } catch [System.Threading.AbandonedMutexException] {
    $script:OvrWatcherMutexAcquired = $true
    Write-Log ("SINGLETON-RECOVERED abandoned mutex owned by a dead watcher; recovered name={0}" -f $script:OvrWatcherMutexName)
  }
} catch {
  Write-Log ("SINGLETON-FAIL mutex acquisition failed name={0} error={1}" -f $script:OvrWatcherMutexName, $_.Exception.Message)
  return
}
if (-not $script:OvrWatcherMutexAcquired) {
  Write-Log ("SINGLETON-SKIP another watcher instance already owns mutex name={0} createdNew={1}" -f $script:OvrWatcherMutexName, $script:OvrWatcherMutexCreatedNew)
  return
}
Write-Log ("SINGLETON-ACQUIRED mutex name={0} createdNew={1}" -f $script:OvrWatcherMutexName, $script:OvrWatcherMutexCreatedNew)

# --- SPAWN-GUARD-BEGIN (v224 req2-6) ---
# req6 respectively: alias->roots pointer, token->manifest config,
# condition->explicit, unresolved->named UNRESOLVED (v208 definitions).
# Spawn cap/window are UNRESOLVED calibration defaults (30s matches
# $PartialRetrySeconds and exceeds the 2-4s respawn period; cap 3 has no
# measured anchor on disk). Every emitted line states calibration=UNRESOLVED.
$script:SpawnWindowSeconds = $SpawnWindowSeconds
$script:SpawnCapPerWindow  = $SpawnCapPerWindow
$script:SpawnHeld = $false
$script:SpawnHoldLogged = $false
$script:SpawnEvents = @{}
$script:OpenRecords = @{}
if ($ResetSpawnHold) {
  Write-Log 'SPAWN-HOLD-RESET operator cleared budget hold via -ResetSpawnHold'
}

function Get-AdapterSnapshot {
  # Multi-PID per-adapter split with parents; failures emit named UNRESOLVED,
  # never a silent 0 or Absent (req5).
  $patterns = @('OVRServer_x64','OVRRedir','OVRServiceLauncher','Client','AMD*','Quill*')
  $rows = @(); $counts = @{}; $errors = @()
  foreach ($p in $patterns) { $counts[$p.TrimEnd('*')] = 0 }
  $parentMap = @{}
  try {
    $allProc = @(Get-CimInstance Win32_Process -ErrorAction Stop | Select-Object ProcessId, ParentProcessId, Name)
    foreach ($cp in $allProc) { if ($cp.ProcessId -ne $null) { $parentMap[[int]$cp.ProcessId] = $(if ($cp.ParentProcessId -ne $null) { [int]$cp.ParentProcessId } else { -1 }) } }
  } catch {
    $errors += 'UNRESOLVED:PARENT_ENUM'
    Write-Log ("ADAPTER-ENUM-FAIL reason={0} unresolved=UNRESOLVED:PARENT_ENUM" -f $_.Exception.Message)
  }
  try {
    foreach ($pat in $patterns) {
      $group = $pat.TrimEnd('*')
      $found = @(Get-Process -Name $pat -ErrorAction Stop)
      $counts[$group] = $found.Count
      foreach ($pr in $found) {
        $rows += [pscustomobject]@{
          Adapter = $group; ProcId = [int]$pr.Id
          ParentPid = $(if ($parentMap.ContainsKey([int]$pr.Id)) { $parentMap[[int]$pr.Id] } else { -1 })
          Name = $pr.ProcessName
        }
      }
    }
  } catch {
    $errors += 'UNRESOLVED:ADAPTER_ENUM'
    Write-Log ("ADAPTER-ENUM-FAIL reason={0} unresolved=UNRESOLVED:ADAPTER_ENUM" -f $_.Exception.Message)
  }
  [pscustomobject]@{ Rows = $rows; Counts = $counts; Errors = $errors }
}

function Write-CloseIntent([string]$adapter, [int]$procId, [string]$reason) {
  # req3: force-kill path writes close-intent before kill.
  Write-Log ("CLOSE-INTENT adapter={0} pid={1} reason={2} pending=true" -f $adapter, $procId, $reason)
}

function Write-CloseRecord([string]$adapter, [int]$procId, [bool]$gone, [string]$reason) {
  $key = '{0}:{1}' -f $adapter, $procId
  if ($script:OpenRecords.ContainsKey($key)) { $script:OpenRecords.Remove($key) }
  if ($gone) {
    Write-Log ("CLOSE-RECORD adapter={0} pid={1} reason={2} gone=true" -f $adapter, $procId, $reason)
  } else {
    Write-Log ("CLOSE-UNRESOLVED adapter={0} pid={1} reason={2} gone=false unresolved=UNRESOLVED:CLOSE_NOT_CONFIRMED" -f $adapter, $procId, $reason)
  }
}

function Test-SpawnBudget([string]$adapter, [string]$trigger, [int]$procId) {
  # req2: cap OVR/Client/AMD/Quill instance opens per window;
  # exceed = stop respawn, log literal event anchor, hold.
  $now = Get-Date
  $cutoff = $now.AddSeconds(-$script:SpawnWindowSeconds)
  if (-not $script:SpawnEvents.ContainsKey($adapter)) {
    $script:SpawnEvents[$adapter] = New-Object 'System.Collections.Generic.List[datetime]'
  }
  $q = $script:SpawnEvents[$adapter]
  while ($q.Count -gt 0 -and $q[0] -lt $cutoff) { $q.RemoveAt(0) }
  $q.Add($now)
  $script:OpenRecords['{0}:{1}' -f $adapter, $procId] = $now
  $cnt = $q.Count
  if ($cnt -gt $script:SpawnCapPerWindow) {
    $anchor = ('SPAWN-BUDGET-EXCEEDED trigger={0} adapter={1} pid={2} count={3} window={4}s cap={5} calibration=UNRESOLVED' -f $trigger, $adapter, $procId, $cnt, $script:SpawnWindowSeconds, $script:SpawnCapPerWindow)
    Write-Log $anchor
    Write-Log ("SPAWN-HOLD reason=budget-exceeded anchor={0}" -f $anchor)
    $script:SpawnHeld = $true
    return $false
  }
  Write-Log ("SPAWN-OPEN trigger={0} adapter={1} pid={2} countInWindow={3} window={4}s cap={5} calibration=UNRESOLVED" -f $trigger, $adapter, $procId, $cnt, $script:SpawnWindowSeconds, $script:SpawnCapPerWindow)
  return $true
}

function Write-CoPresence([string]$trigger) {
  # req4: log driver enumeration state + watcher state at each OVR/Quill start;
  # no silent co-presence (req5: failures never 0/Absent silently).
  $snap = Get-AdapterSnapshot
  $drv = 'UNRESOLVED:DRIVER_NONE'; $drvState = 'failed'
  try {
    $vcs = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
    if ($vcs.Count -gt 0) {
      $drv = (($vcs | ForEach-Object { '{0}={1}/{2}' -f $_.Name, $_.DriverVersion, $_.Status }) -join ';')
      $drvState = 'enumerated'
    }
  } catch {
    Write-Log ("CO-PRESENCE-DRIVER-FAIL reason={0} unresolved=UNRESOLVED:DRIVER_ENUM" -f $_.Exception.Message)
  }
  $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
  $svcState = if ($svc) { [string]$svc.Status } else { 'UNRESOLVED:SERVICE_ENUM' }
  $watcherState = if ($script:OvrWatcherMutexAcquired) { 'owner' } else { 'UNRESOLVED:MUTEX_NOT_OWNED' }
  $counts = (($snap.Counts.GetEnumerator() | Sort-Object Key | ForEach-Object { '{0}={1}' -f $_.Key, $_.Value }) -join ',')
  $errs = if ($snap.Errors.Count -gt 0) { $snap.Errors -join ',' } else { 'none' }
  Write-Log ("CO-PRESENCE trigger={0} driverEnum={1} driver={2} svc={3} watcher={4} adapterCounts={5} errors={6} hold={7} calibration=UNRESOLVED" -f $trigger, $drvState, $drv, $svcState, $watcherState, $counts, $errs, $script:SpawnHeld)
  foreach ($r in $snap.Rows) {
    if ($r.Adapter -in @('OVRServer_x64','Client','AMD','Quill')) {
      [void](Test-SpawnBudget $r.Adapter $trigger $r.ProcId)
    }
  }
}

function Write-OpenCloseAudit {
  # req3: every open gets a close record or a named UNRESOLVED.
  if ($script:OpenRecords.Count -eq 0) { return }
  foreach ($k in @($script:OpenRecords.Keys)) {
    $parts = $k -split ':', 2
    $adapter = $parts[0]; $procId = [int]$parts[1]
    if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
      Write-Log ("OPEN-UNRESOLVED adapter={0} pid={1} unresolved=UNRESOLVED:CLOSE_NOT_CONFIRMED" -f $adapter, $procId)
    } else {
      Write-CloseRecord $adapter $procId $true 'audit-exited'
    }
  }
}
# --- SPAWN-GUARD-END ---

# --- SIGNAL-RESET-BEGIN (v255: contained signal-file chunk, own unit) ---
# One-shot signal file polled once per watcher cycle. Clears $script:SpawnHeld
# only. Singleton mutex, SpawnEvents counter, Stop-Runtime, Start-Runtime and
# retry logic are untouched. Any failure logs SIGNAL-FAIL and leaves hold unchanged.
$script:OvrSignalPath = if ($env:OVR_SPAWN_HOLD_SIGNAL) { $env:OVR_SPAWN_HOLD_SIGNAL } else { Join-Path $PSScriptRoot 'logs\spawn-hold-clear.signal' }
$script:OvrSignalToken = 'CLEAR-SPAWN-HOLD'

function Invoke-SpawnHoldSignal {
  # Fail-alone isolated unit: catch everything, never rethrow.
  try {
    $p = $script:OvrSignalPath
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return }
    $raw = ''
    try {
      $raw = [System.IO.File]::ReadAllText($p)
    } finally {
      # Consume BEFORE clearing: anti-double-fire sequence.
      [System.IO.File]::Delete($p)
      Write-Log ("SIGNAL-CONSUMED path={0} hold=unchanged" -f $p)
    }
    $token = (($raw -split "\r?\n")[0]).Trim()
    if ($token -cne $script:OvrSignalToken) {
      Write-Log ("SIGNAL-IGNORED reason=token-mismatch path={0} hold=unchanged" -f $p)
      return
    }
    if (-not $script:SpawnHeld) {
      Write-Log 'SIGNAL-NOOP reason=hold-not-active hold=false'
      return
    }
    $script:SpawnHeld = $false
    $script:SpawnHoldLogged = $false
    Write-Log ("SIGNAL-HOLD-CLEARED path={0} hold=false calibration=UNRESOLVED" -f $p)
  } catch {
    Write-Log ("SIGNAL-FAIL reason={0} hold=unchanged unresolved=UNRESOLVED:SIGNAL" -f $_.Exception.Message)
  }
}
# --- SIGNAL-RESET-END ---

function Get-OculusLogDir {
  $cands = @()
  if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Oculus') }
  if ($env:SystemDrive) {
    $usersDir = Join-Path $env:SystemDrive 'Users'
    if (Test-Path $usersDir) {
      $cands += (Get-ChildItem $usersDir -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'AppData\Local\Oculus' })
    }
  }
  $best = $null; $bestTime = [datetime]::MinValue
  foreach ($c in $cands) {
    if (-not (Test-Path $c)) { continue }
    $lg = Get-ChildItem $c -Filter 'Service_*.txt' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($lg -and $lg.LastWriteTime -gt $bestTime) { $bestTime = $lg.LastWriteTime; $best = $c }
  }
  if ($best) { return $best }
  return (Join-Path $env:LOCALAPPDATA 'Oculus')
}
function Get-BuildStamp {
  $rt  = (Get-Item (Join-Path $env:ProgramFiles 'Meta Horizon\Support\oculus-runtime\OVRServer_x64.exe') -ErrorAction SilentlyContinue).VersionInfo
  $lch = (Get-Item (Join-Path $env:ProgramFiles 'Meta Horizon\Support\oculus-runtime\OVRServiceLauncher.exe') -ErrorAction SilentlyContinue).VersionInfo
  $drv = (Get-CimInstance Win32_VideoController -Filter "Name LIKE '%7600M%'" -ErrorAction SilentlyContinue).DriverVersion
  $ubr = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).UBR
  $ver = if ($rt -and $rt.FileVersion) { $rt.FileVersion } elseif ($lch -and $lch.FileVersion) { $lch.FileVersion } else { '?' }
  $rev = '?'
  $lg = Get-ChildItem (Join-Path (Get-OculusLogDir) 'Service_*.txt') | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($lg) {
    $head = Get-Content $lg.FullName -TotalCount 40 | Select-String -Pattern 'revision: ([0-9a-f]+)' | Select-Object -First 1
    if ($head) { $rev = [regex]::Match($head.Line, 'revision: ([0-9a-f]+)').Groups[1].Value }
  }
  "runtime={0} rev={1} os={2}.{3} driver7600M={4}" -f $ver, $rev, [Environment]::OSVersion.Version, $ubr, $drv
}

function Get-NewestLogName {
  $lg = Get-ChildItem (Join-Path (Get-OculusLogDir) 'Service_*.txt') -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($lg) { $lg.Name } else { 'none' }
}

function Kill-Lingering {
  $killed = @()
  foreach ($n in 'OVRServer_x64','OVRRedir','OVRServiceLauncher') {
    foreach ($pr in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
      Write-CloseIntent $n ([int]$pr.Id) 'partial-retry-kill'
      Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue
      Start-Sleep -Milliseconds 300
      $gone = -not (Get-Process -Id $pr.Id -ErrorAction SilentlyContinue)
      Write-Log ("LINGER-KILL name={0} pid={1} gone={2}" -f $n, $pr.Id, $gone)
      Write-CloseRecord $n ([int]$pr.Id) $gone 'partial-retry-kill'
      $killed += $n
    }
  }
  if ($killed.Count -eq 0) { Write-Log 'LINGER-KILL none-found' }
  $killed
}

function Test-Partial {
  $pids = @(Get-Process -Name 'OVRServer_x64','OVRRedir','OVRServiceLauncher' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
  $gpu = Get-OvrGpuMB
  $svc = (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue).Status
  [pscustomobject]@{
    Lingering = ($pids.Count -gt 0)
    GpuMB     = $gpu
    Service   = if ($svc) { [string]$svc } else { 'Absent' }
    Clean     = ($pids.Count -eq 0 -and $gpu -le 1 -and $svc -ne 'Running')
  }
}

function Get-RuntimeSnap {
  $srv = Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue
  $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
  $priv = if ($srv) { [math]::Round($srv.PrivateMemorySize64 / 1MB) } else { 0 }
  $ws   = if ($srv) { [math]::Round($srv.WorkingSet64 / 1MB) } else { 0 }
  [pscustomobject]@{
    Pid      = if ($srv) { $srv.Id } else { $null }
    PrivateMB = $priv
    WsMB      = $ws
    GpuMB     = Get-OvrGpuMB
    Service  = if ($svc) { [string]$svc.Status } else { 'Absent' }
    Over     = ($ws -ne $null -and $ws -gt $ThresholdMB)
  }
}

function Get-OvrGpuMB {
  $pids = @(Get-Process -Name 'OVRServer_x64','OVRRedir' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
  if ($pids.Count -eq 0) { return 0 }
  $rx = 'pid_(' + ($pids -join '|') + ')_'
  $sum = (Get-Counter '\GPU Process Memory(*)\Local Usage' -ErrorAction SilentlyContinue).CounterSamples |
    Where-Object { $_.InstanceName -match $rx } |
    Measure-Object -Property CookedValue -Sum
  if (-not $sum.Sum) { return 0 }
  [math]::Round($sum.Sum / 1MB, 1)
}


function Stop-Runtime([string]$reason) {
  $snap = Get-RuntimeSnap
  $clientStill = [bool](Get-Process -Name $clientName -ErrorAction SilentlyContinue)
  Write-Log ("TRIGGER reason={0} basis=no-client-processes clientPresentAtStop={1} confirmPolls={2}" -f $reason, $clientStill, $ClientExitConfirmPolls)
  if ($clientStill) { Write-Log 'STOP-SKIP client still present, tray process or relaunch. Not stopping.'; return }
  Write-Log ("STOP-REQUEST reason={0} pid={1} wsMB={2} privMB={3} gpuMB={4} svc={5} overThreshold={6}" -f $reason, $snap.Pid, $snap.WsMB, $snap.PrivateMB, $snap.GpuMB, $snap.Service, $snap.Over)
  if ($snap.Over) { Write-Log ("WARN retained working set {0}MB exceeds {1}MB threshold" -f $snap.WsMB, $ThresholdMB) }
  if ($snap.Service -ne 'Running') { Write-Log 'SKIP service not running'; return 'SKIP' }
  if ($script:SpawnHeld) { Write-Log 'SPAWN-HOLD stop suppressed while budget hold active'; return 'SKIP' }
  if ($DryRun) { Write-Log 'DRYRUN would Stop-Service '; return 'DRYRUN' }
  $mode = 'graceful'
  $respawn = 'no'
  Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
  $deadline = (Get-Date).AddSeconds(15)
  while ((Get-Date) -lt $deadline) {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    $srv = Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue
    if ((-not $svc -or $svc.Status -ne 'Running') -and -not $srv) { break }
    Start-Sleep -Milliseconds 500
  }
  $svcNow = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
  $srvNow = Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue
  if ($srvNow -or ($svcNow -and $svcNow.Status -eq 'Running')) {
    $mode = 'forced'
    Write-Log ("FORCE-STEP reason=stop-timeout pid={0} svc={1}" -f $(if ($srvNow) { $srvNow.Id } else { '-' }), $(if ($svcNow) { [string]$svcNow.Status } else { 'Absent' }))
    foreach ($n in 'OVRServer_x64','OVRRedir') {
      foreach ($pr in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
        Write-CloseIntent $n ([int]$pr.Id) 'stop-timeout-force-kill'
        Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 300
        $gone = -not (Get-Process -Id $pr.Id -ErrorAction SilentlyContinue)
        Write-Log ("FORCE-KILL name={0} pid={1} gone={2}" -f $n, $pr.Id, $gone)
        Write-CloseRecord $n ([int]$pr.Id) $gone 'stop-timeout-force-kill'
      }
    }
    $deadline2 = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline2) {
      if (-not (Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue)) { break }
      Start-Sleep -Milliseconds 500
    }
  }
  $respawnPid = '-'
  $stable = 0
  $settle = (Get-Date).AddSeconds(10)
  while ((Get-Date) -lt $settle) {
    $s = Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue
    $v = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($s -and $snap.Pid -and $s.Id -ne $snap.Pid) {
      $respawn = 'yes'; $respawnPid = $s.Id
      if (-not (Test-SpawnBudget 'OVRServer_x64' 'respawn-observed' ([int]$s.Id))) { break }
    }
    if (-not $s -and (-not $v -or $v.Status -ne 'Running')) { $stable++; if ($stable -ge 3) { break } } else { $stable = 0 }
    Start-Sleep -Milliseconds 500
  }
  $after = Get-RuntimeSnap
  if ($after.Service -eq 'Running' -or $after.Pid) { $verdict = 'FAIL' }
  elseif ($after.GpuMB -gt 1) { $verdict = 'PARTIAL' }
  else { $verdict = 'PASS' }
  $ver = [regex]::Match($script:BuildStamp, 'runtime=(\S+)').Groups[1].Value
  $rev = [regex]::Match($script:BuildStamp, 'rev=(\S+)').Groups[1].Value
  if (-not $ver) { $ver = 'unknown' }
  if (-not $rev) { $rev = 'unknown' }
  $shortBuild = "$ver/$rev"
  $afterPid = if ($after.Pid) { $after.Pid } else { '-' }
  Write-Log ("BUFFER-RELEASED verdict={0} build={1} trigger={2} mode={3} respawn={4} respawnPid={5} pid={6} afterPid={7} wsMB={8}->{9} privMB={10}->{11} gpuMB={12}->{13} svc={14} log={15}" -f `
    $verdict, $shortBuild, $reason, $mode, $respawn, $respawnPid, $snap.Pid, $afterPid, $snap.WsMB, $after.WsMB, $snap.PrivateMB, $after.PrivateMB, $snap.GpuMB, $after.GpuMB, $after.Service, (Get-NewestLogName))
  if ($verdict -eq 'FAIL') {
    Write-Log ("FAIL-NOTE svc={0} pid={1} respawn={2} means no elevation, or a runtime wedged in kernel" -f $after.Service, $after.Pid, $respawn)
  }
  if ($verdict -eq 'PARTIAL') {
    Write-Log ("PARTIAL-NOTE service stopped and no OVRServer, but gpuMB={0} remains, so another OVR process still holds the adapter. Scheduling kill-then-recheck." -f $after.GpuMB)
  }
  return $verdict
}

function Start-Runtime([string]$reason) {
  $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
  if (-not $svc) { Write-Log 'START-SKIP service absent'; return }
  if ($svc.Status -eq 'Running') { Write-Log 'START-SKIP already running'; return }
  if ($script:SpawnHeld) { Write-Log 'SPAWN-HOLD start suppressed while budget hold active'; return }
  Write-CoPresence 'OVR-Quill-start'
  Write-Log ("START-REQUEST reason={0} priorState={1}" -f $reason, $svc.Status)
  if ($DryRun) { Write-Log 'DRYRUN would Set-Service Manual + Start-Service'; return }
  Set-Service -Name $ServiceName -StartupType Manual -ErrorAction SilentlyContinue
  Start-Service -Name $ServiceName -ErrorAction SilentlyContinue
  $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
  Write-Log ("START-RESULT svc={0}" -f $(if ($svc) { $svc.Status } else { 'Absent' }))
}

$script:BuildStamp = Get-BuildStamp
$wasRunning = [bool](Get-Process -Name $clientName -ErrorAction SilentlyContinue)
Write-Log ("BUILD-STAMP " + $script:BuildStamp)
Write-Log ("WATCHER-START client={0} present={1} poll={2}s threshold={3}MB dryrun={4}" -f $clientName, $wasRunning, $PollSeconds, $ThresholdMB, [bool]$DryRun)

if ($Once) {
  Write-Log ("ONCE snapshot: " + ((Get-RuntimeSnap) | ConvertTo-Json -Compress))
  Write-CoPresence 'once-snapshot'
  Write-OpenCloseAudit
  if (-not $wasRunning -and (Get-RuntimeSnap).Service -eq 'Running') { Stop-Runtime 'once-client-absent' }
  Write-Log 'ONCE done'
  return
}

$backoff = @(5, 15, 45, 120)
$pending = $null
$absentPolls = 0
$seenClient = $false
while ($true) {
  Start-Sleep -Seconds $PollSeconds
  Invoke-SpawnHoldSignal # SIGNAL-RESET-CALL (v255)
  $now = [bool](Get-Process -Name $clientName -ErrorAction SilentlyContinue)
  if ($script:SpawnHeld) {
    if ($now -and -not $wasRunning) { Write-CoPresence 'OVR-Quill-start-hold' }
    if (-not $script:SpawnHoldLogged) {
      Write-Log 'SPAWN-HOLD-ACTIVE respawn suppressed; awaiting operator calibration or -ResetSpawnHold'
      $script:SpawnHoldLogged = $true
    }
    $wasRunning = $now
    continue
  }
  if ($now) {
    if (-not $wasRunning) { Write-CoPresence 'OVR-Quill-start'; Start-Runtime 'client-launched' }
    if ($pending) { Write-Log ("RETRY-CANCELLED reason=client-relaunched attempts={0}" -f $pending.Attempt); $pending = $null }
    $seenClient = $true
    $absentPolls = 0
  } else {
    if ($seenClient) { $absentPolls++ }
    if ($seenClient -and -not $pending -and $absentPolls -ge $ClientExitConfirmPolls) {
      $v = Stop-Runtime 'client-gone-confirmed'
      $absentPolls = 0
      if ($v -eq 'FAIL') {
        $pending = [pscustomobject]@{ Kind = 'fail'; Attempt = 1; Due = (Get-Date).AddSeconds($backoff[0]) }
        Write-Log ("RETRY-NEEDED basis=verdict-FAIL attempt=1 dueIn={0}s" -f $backoff[0])
      } elseif ($v -eq 'PARTIAL') {
        $pending = [pscustomobject]@{ Kind = 'partial'; Attempt = 1; Due = (Get-Date).AddSeconds($PartialRetrySeconds) }
        Write-Log ("RETRY-NEEDED basis=verdict-PARTIAL attempt=1 dueIn={0}s action=kill-then-recheck" -f $PartialRetrySeconds)
      } else {
        Write-Log ("RETRY-NOT-NEEDED basis=verdict-{0}" -f $v)
        $seenClient = $false
      }
    }
  }
  if ($pending -and (Get-Date) -ge $pending.Due) {
    if ($pending.Kind -eq 'partial') {
      $n = $pending.Attempt + 1
      if ($n -gt $PartialMaxAttempts) {
        $st = Test-Partial
        Write-Log ("RETRY-EXHAUSTED kind=partial attempts={0} lingering={1} gpuMB={2} svc={3}. Report-worthy residue." -f $pending.Attempt, $st.Lingering, $st.GpuMB, $st.Service)
        $pending = $null
        $seenClient = $false
      } else {
        Write-Log ("PARTIAL-RETRY attempt={0} action=kill-then-recheck wait={1}s" -f $n, $PartialRetrySeconds)
        [void](Kill-Lingering)
        $deadline = (Get-Date).AddSeconds($PartialRetrySeconds)
        $clientBack = $false
        while ((Get-Date) -lt $deadline) {
          if (Get-Process -Name $clientName -ErrorAction SilentlyContinue) { $clientBack = $true; break }
          Start-Sleep -Milliseconds 1000
        }
        if ($clientBack) {
          Write-Log 'RETRY-CANCELLED reason=client-relaunched during partial recheck'
          $pending = $null
          $seenClient = $true
        } else {
          $st = Test-Partial
          if ($st.Clean) {
            Write-Log ("RETRY-SUCCEEDED kind=partial attempt={0} verdict=PASS lingering={1} gpuMB={2} svc={3}" -f $n, $st.Lingering, $st.GpuMB, $st.Service)
            $pending = $null
            $seenClient = $false
          } else {
            $pending = [pscustomobject]@{ Kind = 'partial'; Attempt = $n; Due = (Get-Date).AddSeconds($PartialRetrySeconds) }
            Write-Log ("RETRY-NEEDED basis=verdict-PARTIAL attempt={0} dueIn={1}s lingering={2} gpuMB={3}" -f $n, $PartialRetrySeconds, $st.Lingering, $st.GpuMB)
          }
        }
      }
    } else {
      $n = $pending.Attempt + 1
      if ($n -gt $backoff.Count) {
        Write-Log ("RETRY-EXHAUSTED attempts={0} lastVerdict=FAIL" -f $pending.Attempt)
        $pending = $null
        $seenClient = $false
      } else {
        $v = Stop-Runtime ("client-gone-retry-{0}" -f $n)
        if ($v -eq 'FAIL') {
          $pending = [pscustomobject]@{ Kind = 'fail'; Attempt = $n; Due = (Get-Date).AddSeconds($backoff[$n - 1]) }
          Write-Log ("RETRY-NEEDED basis=verdict-FAIL attempt={0} dueIn={1}s" -f $n, $backoff[$n - 1])
        } elseif ($v -eq 'PARTIAL') {
          $pending = [pscustomobject]@{ Kind = 'partial'; Attempt = $n; Due = (Get-Date).AddSeconds($PartialRetrySeconds) }
          Write-Log ("RETRY-NEEDED basis=verdict-PARTIAL attempt={0} dueIn={1}s action=kill-then-recheck" -f $n, $PartialRetrySeconds)
        } else {
          Write-Log ("RETRY-SUCCEEDED attempt={0} verdict={1}" -f $n, $v)
          $pending = $null
          $seenClient = $false
        }
      }
    }
  }
  $wasRunning = $now
}




