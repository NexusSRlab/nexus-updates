# Apply_update_win.ps1
#
# Applies an update the app has already downloaded and VERIFIED
# (R/utils_updater.R). The app copies this script to <data>\updates\applier\
# and starts it, hidden, right before it closes itself.
#
# Why a separate process: Windows will not replace a folder that a running
# process uses as its working directory, and the old R must have released the
# port before the new one starts.
#
# Rollback: if the new version never reports itself running, the previous
# folder is restored and started. The outcome is written to
# <data>\updates\last_update.json and the app shows it on its next start.
#
# ASCII only and PowerShell 5.1 compatible, like Start_NexusSR_win.ps1.

param(
  [int]$ParentPid,
  [string]$AppDir,
  [string]$StagedDir,
  [string]$Version,
  [string]$DataDir,
  [int]$Port = 7878,
  # Set by an app that started this script outside any Windows job (1.9.8+).
  [switch]$Detached
)

$ErrorActionPreference = "Continue"

# --- Get out of R's job before R closes ---
# R starts a background program (system2(wait = FALSE)) inside a Windows job
# object created with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, and never closes its
# handle to that job (src/gnuwin32/run.c). When R exits, Windows closes the
# handle and kills everything in the job. So this script died the moment the
# app closed, before it had replaced a single file, and the app never came
# back (Nov 2026, the first update tried on real Windows laptops; macOS uses
# nohup and was fine). Every build up to 1.9.7 starts the applier that way.
# Unless the app says it already started us outside any job (-Detached), start
# a copy of this script through WMI - its processes belong to the WMI service,
# not to R's job - and leave. R closes about 1.5 s after starting us, so this
# goes first, before anything slower.
if (-not $Detached) {
  $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Detached" +
         " -ParentPid $ParentPid -AppDir `"$AppDir`" -StagedDir `"$StagedDir`" -Version `"$Version`"" +
         " -DataDir `"$DataDir`" -Port $Port"
  try {
    $si = ([wmiclass]"Win32_ProcessStartup").CreateInstance()
    $si.ShowWindow = 0
    $r = ([wmiclass]"Win32_Process").Create($cmd, $null, $si)
    if ($r.ReturnValue -eq 0) { exit 0 }
    $why = "code $($r.ReturnValue)"
  } catch { $why = $_.Exception.Message }
  # Still inside R's job: the moment the app closes, Windows kills us halfway.
  # So leave without the "alive" signal below: the app (1.11.0 on) stays open
  # and offers the download instead of closing for nothing.
  try {
    New-Item -ItemType Directory -Force -Path (Join-Path $DataDir "updates") | Out-Null
    Add-Content -Path (Join-Path $DataDir "updates\apply.log") -ErrorAction Stop -Value (
      "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] WMI could not start the applier outside R's job ($why). Nothing was changed.")
  } catch {}
  exit 1
}

# --- Tell the app we are alive ---
# From 1.10.1 the app does not close until it sees this file (before, it closed
# 1.5 s after starting us; on one laptop we died before our first log line and
# the app simply vanished). If the app gave up waiting it leaves a cancel file:
# then we stop here, before touching anything.
$StartedFile = Join-Path $DataDir "updates\applier_started.txt"
$CancelFile = Join-Path $DataDir "updates\applier_cancel.txt"
try {
  New-Item -ItemType Directory -Force -Path (Join-Path $DataDir "updates") | Out-Null
  Set-Content -Path $StartedFile -Value @($Version, "$PID") -Encoding ASCII -ErrorAction Stop
} catch {}
Start-Sleep -Seconds 1
if (Test-Path $CancelFile) {
  try { Remove-Item -Force -Path $StartedFile -ErrorAction SilentlyContinue } catch {}
  exit 0
}

# A process started by WMI gets the user's environment, but the launcher and R
# cannot run without these, so make sure they are there.
if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
if (-not $env:LOCALAPPDATA) { $env:LOCALAPPDATA = [Environment]::GetFolderPath("LocalApplicationData") }
if (-not $env:APPDATA) { $env:APPDATA = [Environment]::GetFolderPath("ApplicationData") }
if (-not $env:USERPROFILE) { $env:USERPROFILE = [Environment]::GetFolderPath("UserProfile") }

# Never stand inside the folder we are about to replace.
Set-Location $env:TEMP

$UpdDir = Join-Path $DataDir "updates"
New-Item -ItemType Directory -Force -Path $UpdDir | Out-Null
$Result = Join-Path $UpdDir "last_update.json"
$LogFile = Join-Path $UpdDir "apply.log"
$Beat = Join-Path $DataDir "runtime\heartbeat.txt"
$OldDir = "$AppDir.old"
$Launcher = Join-Path $AppDir "Start_NexusSR_win.ps1"
# Keep what the installer and the user put next to the app.
$Keep = @("/XD", "data", "installers", "/XF", "unins*.*")

function Log($msg) {
  try {
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Add-Content -Path $LogFile -Value "[$ts] $msg" -ErrorAction Stop
  } catch {}
}

$From = ""
try { $From = ([string](Get-Content -Path (Join-Path $AppDir "VERSION") -TotalCount 1 -ErrorAction Stop)).Trim() } catch {}

function Write-Result($ok, $msg) {
  $o = [ordered]@{
    ok = $ok; from = $From; to = $Version; message = $msg
    at = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
  }
  try { ($o | ConvertTo-Json) | Set-Content -Path $Result -Encoding ASCII -ErrorAction Stop } catch {}
}

function Free-Port {
  try {
    $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    foreach ($op in ($conns.OwningProcess | Sort-Object -Unique)) {
      try { Stop-Process -Id $op -Force -ErrorAction SilentlyContinue } catch {}
    }
  } catch {}
}

function Mirror($from, $to) {
  # Nexus's own window goes apart and its result does not count: an antivirus
  # holding back that .exe must not undo the update (the browser is still there).
  $fw = Join-Path $from "window"
  $tw = Join-Path $to "window"
  $a = @($from, $to, "/MIR", "/NFL", "/NDL", "/NJH", "/NJS", "/NP", "/R:2", "/W:1") + $Keep + @("/XD", $fw, $tw)
  & robocopy.exe @a | Out-Null
  $ok = ($LASTEXITCODE -lt 8)   # robocopy: 0-7 success, 8+ failure
  if (Test-Path $fw) {
    & robocopy.exe $fw $tw /MIR /NFL /NDL /NJH /NJS /NP /R:2 /W:1 | Out-Null
    if ($LASTEXITCODE -ge 8) {
      Log "Nexus's window could not be copied to $tw (code $LASTEXITCODE)."
      # The number without its .exe would pass the old window off as the new one.
      try { Remove-Item -Force -Path (Join-Path $tw "VERSION") -ErrorAction Stop } catch {}
    }
  }
  return $ok
}

function Start-Launcher {
  # NEXUS_UPDATE_RELAUNCH: no second browser tab (the open one reloads by
  # itself) and no error dialog; failures are this script's business.
  $env:NEXUS_UPDATE_RELAUNCH = "1"
  foreach ($v in @("NEXUS_FROM_WINDOW", "NEXUS_AFTER_UPDATE")) { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
  $psArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Launcher`""
  return (Start-Process -FilePath "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden -PassThru)
}

# Once updated: a second call, with Nexus running, so that it shows in its own
# window (the new one, if it changed). Whatever comes of it, the update is done.
function Show-Window {
  try {
    Remove-Item -Path "Env:NEXUS_UPDATE_RELAUNCH" -ErrorAction SilentlyContinue
    $env:NEXUS_AFTER_UPDATE = "1"
    $psArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Launcher`""
    $null = Start-Process -FilePath "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden
  } catch { Log "Could not show the window: $($_.Exception.Message)" }
}

function Running-Version {
  try {
    $lines = @(Get-Content -Path $Beat -TotalCount 2 -ErrorAction Stop)
    if ($lines.Count -ge 2) { return ([string]$lines[1]).Trim() }
  } catch {}
  return ""
}

function Rollback($why) {
  Log "ROLLBACK: $why"
  Free-Port
  if (Test-Path $OldDir) {
    if (-not (Mirror $OldDir $AppDir)) { Log "Restoring the previous folder failed." }
  }
  Write-Result $false $why
  Log "Starting the previous version ($From) again..."
  $null = Start-Launcher
  exit 1
}

Log "Updating Nexus SR $From -> $Version"
if ($Detached) { Log "Running outside R's job (PID $PID)." }

# 1) Wait for the old R to close (the app closes itself).
try {
  $pp = Get-Process -Id $ParentPid -ErrorAction Stop
  if (-not $pp.WaitForExit(60000)) {
    Log "The old R ($ParentPid) is still running after 60 s; closing it."
    Stop-Process -Id $ParentPid -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
  }
} catch {}
Free-Port
Start-Sleep -Seconds 1

# 2) Check what was prepared, keep a copy of the current folder, then mirror.
$stagedVer = ""
try { $stagedVer = ([string](Get-Content -Path (Join-Path $StagedDir "VERSION") -TotalCount 1 -ErrorAction Stop)).Trim() } catch {}
if ($stagedVer -ne $Version) {
  Write-Result $false "the prepared update is missing or incomplete"
  Log "Staged update not found in $StagedDir"
  $null = Start-Launcher
  exit 1
}
if (-not (Mirror $AppDir $OldDir)) {
  Write-Result $false "could not back up the current version (is the disk full?)"
  Log "Backup to $OldDir failed"
  $null = Start-Launcher
  exit 1
}
if (-not (Mirror $StagedDir $AppDir)) { Rollback "could not copy the update into the app folder" }
Log "Files replaced; starting $Version..."

# 3) Start the new version. The launcher installs new R packages first when
#    there are any, which can take many minutes; it stays alive while R runs.
$l = Start-Launcher
$deadline = (Get-Date).AddMinutes(45)
$ok = $false
while ((Get-Date) -lt $deadline) {
  if ((Running-Version) -eq $Version) { $ok = $true; break }
  if ($l.HasExited) { break }
  Start-Sleep -Seconds 2
}
if (-not $ok) { Rollback "the new version did not start" }

Write-Result $true "updated"
try { Remove-Item -Recurse -Force -Path (Join-Path $UpdDir $Version) -ErrorAction Stop } catch {}
Log "Nexus SR $Version is running."
Show-Window
exit 0
