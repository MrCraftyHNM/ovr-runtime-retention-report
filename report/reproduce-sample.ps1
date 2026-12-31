param(
  [int]$Minutes = 60,
  [int]$IntervalSeconds = 2,
  [string]$OutDir = (Join-Path $PSScriptRoot 'logs')
)
$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$csv = Join-Path $OutDir ("ovr-samples-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".csv")

function Get-AdapterSplit {
  # req5: multi-PID, per-adapter split, AMD/Quill counts+parents,
  # failures emit named UNRESOLVED instead of silent 0/Absent.
  $patterns = @('OVRServer_x64','OVRRedir','Client','AMD*','Quill*')
  $out = [pscustomobject]@{
    OvrPids=''; ClientPids=''; AmdCount=0; AmdPids=''; AmdParents=''
    QuillCount=0; QuillPids=''; QuillParents=''; Errors=@()
  }
  $parentMap = @{}
  try {
    $allProc = @(Get-CimInstance Win32_Process -ErrorAction Stop | Select-Object ProcessId, ParentProcessId, Name)
    foreach ($cp in $allProc) { if ($cp.ProcessId -ne $null) { $parentMap[[int]$cp.ProcessId] = $(if ($cp.ParentProcessId -ne $null) { [int]$cp.ParentProcessId } else { -1 }) } }
  } catch {
    $out.Errors += 'UNRESOLVED:PARENT_ENUM'
  }
  foreach ($pat in $patterns) {
    try {
      $found = @(Get-Process -Name $pat -ErrorAction Stop)
    } catch {
      $out.Errors += ('UNRESOLVED:ENUM_' + $pat.TrimEnd('*'))
      continue
    }
    $pids = (@($found | ForEach-Object { [int]$_.Id }) | Sort-Object) -join ';'
    $parents = (@($found | ForEach-Object { '{0}:{1}' -f $_.Id, $(if ($parentMap.ContainsKey([int]$_.Id)) { $parentMap[[int]$_.Id] } else { -1 }) }) -join ';')
    switch ($pat) {
      'OVRServer_x64' { $out.OvrPids = $pids }
      'Client'        { $out.ClientPids = $pids }
      'AMD*'          { $out.AmdCount = $found.Count; $out.AmdPids = $pids; $out.AmdParents = $parents }
      'Quill*'        { $out.QuillCount = $found.Count; $out.QuillPids = $pids; $out.QuillParents = $parents }
    }
  }
  $out
}

function Get-GpuMB {
  # req5: never silently return 0 when the counter or OVR pid list cannot be read.
  $pids = @(Get-Process -Name 'OVRServer_x64','OVRRedir' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
  if ($pids.Count -eq 0) { return [pscustomobject]@{ MB = 0; Status = 'UNRESOLVED:NO_OVR_PID' } }
  try {
    $rx = 'pid_(' + ($pids -join '|') + ')_'
    $samples = @((Get-Counter '\GPU Process Memory(*)\Local Usage' -ErrorAction Stop).CounterSamples)
    $sum = ($samples | Where-Object { $_.InstanceName -match $rx } | Measure-Object -Property CookedValue -Sum)
    if (-not $sum.Sum) { return [pscustomobject]@{ MB = 0; Status = 'UNRESOLVED:GPU_COUNTER' } }
    return [pscustomobject]@{ MB = [math]::Round($sum.Sum / 1MB, 1); Status = 'ok' }
  } catch {
    return [pscustomobject]@{ MB = 0; Status = 'UNRESOLVED:GPU_COUNTER' }
  }
}

function Get-DriverState {
  # req4/req5: driver enumeration state at every sample; no silent co-presence.
  try {
    $vcs = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
    if ($vcs.Count -eq 0) { return 'UNRESOLVED:DRIVER_NONE' }
    return ('ok:' + (($vcs | ForEach-Object { '{0}={1}/{2}' -f $_.Name, $_.DriverVersion, $_.Status }) -join ';'))
  } catch {
    return 'UNRESOLVED:DRIVER_ENUM'
  }
}

"time,client_present,ovr_pids,client_pids,amd_count,amd_pids,amd_parents,quill_count,quill_pids,quill_parents,ws_mb,priv_mb,gpu_mb,gpu_status,service,driver_enum,errors,co_presence" | Set-Content $csv -Encoding UTF8
$deadline = (Get-Date).AddMinutes($Minutes)
while ((Get-Date) -lt $deadline) {
  $split = Get-AdapterSplit
  $clientEnum = @(Get-Process -Name 'Client' -ErrorAction SilentlyContinue)
  $clientPresent = $(if ($split.Errors -contains 'UNRESOLVED:ENUM_Client') { 'UNRESOLVED:CLIENT_ENUM' } else { [bool]($clientEnum.Count -gt 0) })
  $srv = Get-Process -Name 'OVRServer_x64' -ErrorAction SilentlyContinue | Select-Object -First 1
  $svc = Get-Service -Name 'OVRService' -ErrorAction SilentlyContinue
  $serviceState = $(if ($svc) { [string]$svc.Status } else { 'UNRESOLVED:SERVICE_ENUM' })
  $gpu = Get-GpuMB
  $drv = Get-DriverState
  $errs = @($split.Errors)
  if ($gpu.Status -like 'UNRESOLVED:*') { $errs += $gpu.Status }
  if ($drv -like 'UNRESOLVED:*') { $errs += $drv }
  if ($serviceState -like 'UNRESOLVED:*') { $errs += $serviceState }
  $coPresence = 'true'
  if (-not $clientPresent -or $clientPresent -eq 'False') { $coPresence = 'client-absent' }
  if ($errs.Count -gt 0) { $coPresence = 'UNRESOLVED' }
  $line = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12},{13},{14},{15},{16},{17}' -f `
    (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $clientPresent,
    $split.OvrPids, $split.ClientPids,
    $split.AmdCount, $split.AmdPids, $split.AmdParents,
    $split.QuillCount, $split.QuillPids, $split.QuillParents,
    $(if ($srv) { [math]::Round($srv.WorkingSet64 / 1MB) } else { 0 }),
    $(if ($srv) { [math]::Round($srv.PrivateMemorySize64 / 1MB) } else { 0 }),
    $gpu.MB, $gpu.Status, $serviceState, $drv,
    $(if ($errs.Count -gt 0) { $errs -join ';' } else { 'none' }),
    $coPresence
  Add-Content -Path $csv -Value $line -Encoding UTF8
  Write-Host $line
  Start-Sleep -Seconds $IntervalSeconds
}
Write-Host ''
Write-Host "samples written to $csv"
