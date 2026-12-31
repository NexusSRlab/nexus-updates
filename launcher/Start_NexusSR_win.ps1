# Start_NexusSR_win.ps1
#
# KEEP THIS FILE PURE ASCII. Windows PowerShell 5.1 (the one every student has)
# reads a .ps1 without BOM as Windows-1252, so the UTF-8 bytes of an en dash or
# a curly quote turn into typographic quotes that PowerShell takes as string
# delimiters: the script stops parsing and NOTHING runs, not even the log.
# test-windows-launcher.R guards this.
param([switch]$InstallPackages)

$ErrorActionPreference = "Stop"

# --- Paths ---
$DIR = (Resolve-Path $PSScriptRoot).Path
$LOG_DIR = Join-Path $env:LOCALAPPDATA "NexusSR\Logs"
New-Item -ItemType Directory -Force -Path $LOG_DIR | Out-Null
$LOG_FILE = Join-Path $LOG_DIR "NexusSR_students.log"
$R_OUT = Join-Path $LOG_DIR "NexusSR_R_stdout.log"
$R_ERR = Join-Path $LOG_DIR "NexusSR_R_stderr.log"

$MARKER = Join-Path $env:USERPROFILE ".nexussr_students_pkgs_047"
# Written just before a launcher closes a running Nexus SR on purpose (update,
# stuck port), so the launcher waiting on that R does not call it a crash.
$RESTART_NOTE = Join-Path $LOG_DIR "nexus_restart_expected.txt"
# Written by app.R just before it closes itself after the grace period.
$CLEAN_EXIT_NOTE = Join-Path $LOG_DIR "nexus_clean_exit.txt"
$SHINY_PORT = 7878

# Logging must never be the thing that kills the launcher.
# Several launchers can write at once (someone clicking the icon three times):
# the file is busy for a moment, so try again instead of losing the line.
function Log($msg) {
  Add-LogLine "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] $msg"
}
# Not Add-Content: in PowerShell 5.1, when two launchers write at the same moment
# (several clicks), the one that fails can keep the file open and locked for as
# long as it lives - the whole session - and nothing else reaches the log.
function Add-LogLine($line) {
  for ($try = 0; $try -lt 10; $try++) {
    $f = $null
    try {
      $f = New-Object IO.FileStream($LOG_FILE, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
      $b = [Text.Encoding]::Default.GetBytes("$line`r`n")
      $f.Write($b, 0, $b.Length)
      return
    } catch { Start-Sleep -Milliseconds 30 } finally { if ($f) { $f.Dispose() } }
  }
}

# The launcher runs hidden (via the .vbs), so a failure is invisible unless we
# show a dialog.
# Started by Apply_update_win.ps1 after an in-app update: until the server is
# up, a failure is the applier's to handle (it rolls back to the previous
# version), so it is logged instead of shown. Cleared once the server answers,
# so a later crash in that session still gets its dialog.
$script:Relaunching = ($env:NEXUS_UPDATE_RELAUNCH -eq "1")
# Who is calling: Nexus's own window (F-0134), which shows itself, or the applier
# once the update is done. Read once and removed, or R, the applier and the next
# launcher would inherit them and take them as meant for them.
$script:FromWindow = ($env:NEXUS_FROM_WINDOW -eq "1")
$script:AfterUpdate = ($env:NEXUS_AFTER_UPDATE -eq "1")
foreach ($v in @("NEXUS_UPDATE_RELAUNCH", "NEXUS_FROM_WINDOW", "NEXUS_AFTER_UPDATE")) {
  Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue
}

# The phase the launcher is in, so a failure in the log says where it broke
# (B26: students who could only install by turning off their antivirus, and
# nobody knew which step it had blocked).
$script:Step = "start"
function Set-Step($name) {
  $script:Step = $name
  Log "[STEP] $name"
}

function Show-StartupError($msg) {
  Log "[BOOT] Failed at step: $($script:Step)"
  if ($script:Relaunching) { Log "[BOOT] (update relaunch, not shown) $msg"; return }
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    [System.Windows.Forms.MessageBox]::Show(
      "$msg`n`nTechnical details were saved to:`n$LOG_FILE",
      "Nexus SR - startup problem",
      [System.Windows.Forms.MessageBoxButtons]::OK,
      [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
  } catch {
    try { & msg.exe * "Nexus SR could not start. See log: $LOG_FILE" } catch {}
  }
}

# --- What protects this machine (B26) ---
# Windows version, the antivirus and firewall products Windows knows about
# (Security Center, absent on Server editions), Defender real-time protection
# and Smart App Control. Read-only; any part that fails is just left out.
# productState: bit 0x1000 = on, bit 0x10 = definitions out of date.
# Smart App Control: 0 off, 1 on, 2 evaluation, -1 not read.
$script:SacState = -1
function Log-SecuritySnapshot {
  try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    Log "[BOOT] Windows: $($os.Caption) $($os.Version) (build $($os.BuildNumber), $($os.OSArchitecture))"
  } catch { Log "[BOOT] Windows: unknown ($($_.Exception.Message))" }

  foreach ($cls in @("AntiVirusProduct", "FirewallProduct")) {
    try {
      $items = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName $cls -ErrorAction Stop)
      if ($items.Count -eq 0) { Log "[BOOT] ${cls}: none registered"; continue }
      $desc = @($items | ForEach-Object {
        $st = [int]$_.productState
        $on = "off"; if ($st -band 0x1000) { $on = "on" }
        $defs = ""; if ($st -band 0x10) { $defs = ", definitions out of date" }
        "$($_.displayName) [$on$defs, state 0x$('{0:X6}' -f $st)]"
      }) -join "; "
      Log "[BOOT] ${cls}: $desc"
    } catch { Log "[BOOT] ${cls}: not available ($($_.Exception.Message))" }
  }

  try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    Log "[BOOT] Defender: real-time $($mp.RealTimeProtectionEnabled), antivirus $($mp.AntivirusEnabled), mode $($mp.AMRunningMode)"
  } catch {}

  try {
    $sac = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" -Name VerifiedAndReputablePolicyState -ErrorAction Stop).VerifiedAndReputablePolicyState
    $script:SacState = [int]$sac
    $label = switch ([int]$sac) { 0 { "off" } 1 { "on" } 2 { "evaluation" } default { "unknown ($sac)" } }
    Log "[BOOT] Smart App Control: $label"
  } catch {}
}

# --- Find Rscript.exe ---
# Where the student pointed us to R by hand, when the automatic search failed.
$RPATH_FILE = Join-Path $env:LOCALAPPDATA "NexusSR\rscript_path.txt"
$script:R_SEARCHED = @()

function Test-Rscript($path) {
  if (-not $path) { return $null }
  $script:R_SEARCHED += $path
  if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
  return $null
}

# An R install folder (C:\...\R-4.6.1) -> its Rscript.exe, if any.
function Get-RscriptInHome($rhome) {
  if (-not $rhome) { return $null }
  foreach ($rel in @("bin\Rscript.exe", "bin\x64\Rscript.exe")) {
    $hit = Test-Rscript (Join-Path $rhome $rel)
    if ($hit) { return $hit }
  }
  return $null
}

# InstallPath values under SOFTWARE\R-core\R and \R64, and under each version
# subkey (R writes both), in HKLM and HKCU, in the 64- AND 32-bit registry
# views. The PowerShell provider only sees the view of its own process.
function Get-RHomesFromRegistry {
  $homes = @()
  $hives = @([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryHive]::CurrentUser)
  $views = @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)
  foreach ($hive in $hives) {
    foreach ($view in $views) {
      try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive, $view)
        foreach ($sub in @("SOFTWARE\R-core\R64", "SOFTWARE\R-core\R")) {
          $k = $base.OpenSubKey($sub)
          if ($k) {
            $v = $k.GetValue("InstallPath")
            if ($v) { $homes += $v }
            foreach ($ver in ($k.GetSubKeyNames() | Sort-Object -Descending)) {
              $vk = $k.OpenSubKey($ver)
              if ($vk) {
                $v = $vk.GetValue("InstallPath")
                if ($v) { $homes += $v }
              }
            }
          }
        }
      } catch {}
    }
  }
  return $homes
}

# Every Rscript.exe we can find, in search order, without duplicates.
function Get-RscriptCandidates {
  $found = @()

  # 0) The one the student picked by hand last time
  try {
    if (Test-Path $RPATH_FILE) {
      $found += Test-Rscript ((Get-Content -Path $RPATH_FILE -TotalCount 1).Trim())
    }
  } catch {}

  # 1) PATH
  $cmd = Get-Command Rscript.exe -ErrorAction SilentlyContinue
  if ($cmd) { $found += Test-Rscript $cmd.Source }

  # 2) Registry
  foreach ($rhome in (Get-RHomesFromRegistry)) {
    $found += Get-RscriptInHome $rhome
  }

  # 3) Usual install folders: machine-wide, per-user, and the old "C:\R"
  $roots = @(
    $env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}
  ) | Where-Object { $_ } | ForEach-Object { Join-Path $_ "R" }
  $roots += @(
    (Join-Path $env:LOCALAPPDATA "Programs\R"),
    (Join-Path $env:USERPROFILE "AppData\Local\Programs\R"),
    (Join-Path $env:USERPROFILE "R"),
    "C:\R"
  )
  foreach ($root in ($roots | Select-Object -Unique)) {
    $script:R_SEARCHED += "$root\R-*"
    if (Test-Path -LiteralPath $root) {
      foreach ($d in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        $found += Get-RscriptInHome $d.FullName
      }
    }
  }

  # Hashtable keys ignore case: "C:\Program Files" and "C:\PROGRAM FILES" are one.
  $seen = @{}
  $out = @()
  foreach ($f in $found) {
    if (-not $f) { continue }
    $key = [string]$f
    try { $key = [System.IO.Path]::GetFullPath($key) } catch {}
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    $out += $f
  }
  return $out
}

# Version of the R behind an Rscript.exe, or $null. A default install says it
# in the folder name (...\R-4.4.1\bin\Rscript.exe); otherwise we ask R, with
# the same care as the version check further down.
function Get-RscriptVersion($rscript) {
  if ("$rscript" -match '\\R-(\d+)\.(\d+)\.(\d+)') {
    return [version]("{0}.{1}.{2}" -f $Matches[1], $Matches[2], $Matches[3])
  }
  $eap = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    $ans = & $rscript --vanilla -e "cat(R.version`$major,R.version`$minor,sep='.')" 2>$null
    $ans = ([string]$ans).Trim()
    if ($ans -match '^\d+\.\d+\.\d+$') { return [version]$ans }
  } catch {
  } finally {
    $ErrorActionPreference = $eap
  }
  return $null
}

# Native ARM64 R (C:\Program Files\R-aarch64\R-4.6.1). CRAN builds no Windows
# binaries for it, so install.packages fails on the spot ("type 'binary' is not
# supported on this platform"). The x64 R runs fine on those laptops under
# emulation. Read from the folder name, which is what the CRAN installer uses.
function Test-RscriptIsArm($rscript) {
  return ("$rscript" -match '(?i)\\R-aarch64\\|\\aarch64\\|arm64')
}

# With several R installed, the NEWEST one. It used to be the first one found,
# and the registry's InstallPath is the LAST R installed: a student who added
# R 4.1 "to see if it helped" kept getting R 4.1 even with R 4.4 still there
# (Oct 2026). Same version or unknown version: the search order decides.
# An x64 R always goes before an ARM64 one, whatever their versions: a student
# on a Snapdragon laptop installed the ARM R 4.6.1 next to the x64 4.6.1 for
# RStudio, the ARM one won the tie and Nexus SR stopped starting (Nov 2026).
function Get-RscriptPath {
  $cands = @(Get-RscriptCandidates)
  if ($cands.Count -eq 0) { return $null }
  if ($cands.Count -eq 1) { return $cands[0] }

  $ranked = @()
  for ($i = 0; $i -lt $cands.Count; $i++) {
    $v = Get-RscriptVersion $cands[$i]
    if ($v) { Log "[BOOT] R found: $($cands[$i]) (R $v)" }
    else    { Log "[BOOT] R found: $($cands[$i]) (version unknown)" }
    if (-not $v) { $v = [version]"0.0" }
    $isArm = [bool](Test-RscriptIsArm $cands[$i])
    $ranked += [pscustomobject]@{ Path = $cands[$i]; Version = $v; Order = $i; IsArm = $isArm }
  }
  $best = $ranked |
    Sort-Object @{ Expression = "IsArm"; Descending = $false }, @{ Expression = "Version"; Descending = $true }, @{ Expression = "Order"; Descending = $false } |
    Select-Object -First 1
  return $best.Path
}

# Last resort: let the student show us where R is. Returns the path or $null.
function Select-RscriptByHand {
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = "Nexus SR - find Rscript.exe (inside the R folder, in bin)"
    $dlg.Filter = "Rscript.exe or R.exe|Rscript.exe;R.exe"
    foreach ($guess in @("$env:ProgramFiles\R", "$env:LOCALAPPDATA\Programs\R")) {
      if (Test-Path $guess) { $dlg.InitialDirectory = $guess; break }
    }
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    $pick = $dlg.FileName
    if ((Split-Path $pick -Leaf) -ieq "R.exe") {
      $pick = Join-Path (Split-Path $pick -Parent) "Rscript.exe"
    }
    if (-not (Test-Path -LiteralPath $pick)) { return $null }
    New-Item -ItemType Directory -Force -Path (Split-Path $RPATH_FILE -Parent) | Out-Null
    Set-Content -Path $RPATH_FILE -Value $pick
    return $pick
  } catch {
    return $null
  }
}

# ============================================================================
# Package installer mode: runs in its OWN visible window (started below).
#
# The first run downloads close to 1 GB and takes 10-25 minutes. It used to run
# inside the hidden launcher, so the student saw nothing at all and kept
# clicking the shortcut. Here the progress is on screen and in the log.
# ============================================================================
if ($InstallPackages) {
  $host.UI.RawUI.WindowTitle = "Nexus SR - installing R packages"
  # After an R update "first run" made no sense to the student: they had
  # installed once already and did not know why it was asking again (Nov 2026).
  $rChanged = [string]$env:NEXUS_R_CHANGED
  if ($rChanged) {
    Write-Host "===================================================="
    Write-Host " Nexus SR - Reinstalling R packages for R ${rChanged}"
    Write-Host "===================================================="
    Write-Host ""
    Write-Host "R on this computer has changed (now R ${rChanged}), and each version of R"
    Write-Host "keeps its own packages. Nexus SR needs to install them again for this one."
    Write-Host "Your projects and data are not affected."
    Write-Host ""
    Write-Host "This takes 10-25 minutes, downloads close to 1 GB and needs internet."
    Write-Host "It happens once per version of R. Please do not close this window."
  } else {
    Write-Host "===================================================="
    Write-Host " Nexus SR - Installing R packages (first run)"
    Write-Host "===================================================="
    Write-Host ""
    Write-Host "This takes 10-25 minutes the first time and downloads close to 1 GB."
    Write-Host "You can leave it running. Please do not close this window."
  }
  Write-Host ""

  $script:Step = "install-packages"
  $RSCRIPT = Get-RscriptPath
  if (-not $RSCRIPT) { Log "[INSTALL] Rscript not found."; exit 1 }

  # R writes its progress to stderr. In Windows PowerShell 5.1, redirecting a
  # native program's stderr while ErrorActionPreference is "Stop" turns the
  # FIRST stderr line into a terminating error: the installer died on
  # "Using library path: ..." before downloading anything.
  $ErrorActionPreference = "Continue"
  & $RSCRIPT --vanilla (Join-Path $DIR "install_core_packages.R") 2>&1 | ForEach-Object {
    $line = "$_"
    Write-Host $line
    Add-LogLine $line
  }
  $rc = $LASTEXITCODE
  Log "[INSTALL] install_core_packages.R finished with code $rc"

  if ($rc -ne 0) {
    Write-Host ""
    Write-Host "----------------------------------------------------"
    Write-Host " ERROR installing the required R packages."
    Write-Host " Please send this file to your instructor:"
    Write-Host " $LOG_FILE"
    Write-Host "----------------------------------------------------"
    Read-Host "Press Enter to close this window"
  }
  exit $rc
}

# ============================================================================
# Normal launcher
# ============================================================================
# Anything unexpected below must reach the student as a dialog and the log,
# never as a launcher that silently vanishes.
trap {
  Log "[BOOT] Failed at step: $($script:Step)"
  Log "[BOOT] Unexpected launcher error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
  Show-StartupError "Nexus SR could not start because of an unexpected error in the launcher."
  exit 1
}

Log "===================================================="
Log "[BOOT] Nexus SR (Windows students) - launcher"
Log "[BOOT] DIR: $DIR"
Log "[BOOT] PowerShell: $($PSVersionTable.PSVersion)"
try { Log "[BOOT] Nexus SR version: $(([string](Get-Content -Path (Join-Path $DIR 'VERSION') -TotalCount 1 -ErrorAction Stop)).Trim())" } catch {}
Log-SecuritySnapshot
Log "===================================================="

Write-Host "Nexus SR (Windows students) - launcher"
Write-Host "Project dir: $DIR"
Write-Host ""

Set-Step "find-r"
$RSCRIPT = Get-RscriptPath
if (-not $RSCRIPT) {
  Log "[BOOT] Rscript not found. 64-bit process: $([Environment]::Is64BitProcess)"
  Log "[BOOT] Looked in: $($script:R_SEARCHED -join ' | ')"

  $installer = Join-Path $DIR "installers\R-win.exe"

  if (Test-Path $installer) {
    Write-Host "R is not installed. Installing R now..."
    Write-Host "Installer: $installer"
    Set-Step "install-r"
    Log "[BOOT] Running R installer: $installer"

    # R for Windows uses Inno Setup; these flags usually work for silent install:
    # /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-
    # The exit code is logged: an antivirus that kills the installer shows up
    # here as a non-zero code instead of as "R not found" further down.
    $rinst = Start-Process -FilePath $installer `
      -ArgumentList "/VERYSILENT","/SUPPRESSMSGBOXES","/NORESTART","/SP-" `
      -Verb RunAs -Wait -PassThru
    try { Log "[BOOT] R installer finished with code $($rinst.ExitCode)" } catch {}
    Start-Sleep -Seconds 2
    $RSCRIPT = Get-RscriptPath
  }

  if (-not $RSCRIPT) {
    # Ask before sending them to CRAN: if R IS installed somewhere we did not
    # look, another download does not help. Let them point at it instead.
    # Compared as text: the WinForms type may not be loaded if Add-Type fails.
    $answer = "No"
    try {
      Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
      $answer = [System.Windows.Forms.MessageBox]::Show(
        "Nexus SR cannot find R on this computer.`n`nIs R already installed?`n`n  Yes: show me where it is (look for Rscript.exe inside the R folder, in 'bin').`n  No: open the R download page.",
        "Nexus SR - R not found",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)
    } catch {}

    if ("$answer" -eq "Yes") {
      $RSCRIPT = Select-RscriptByHand
      if ($RSCRIPT) {
        Log "[BOOT] Rscript chosen by hand: $RSCRIPT (saved to $RPATH_FILE)"
      } else {
        Log "[BOOT] Rscript not chosen by hand."
        Show-StartupError "Nexus SR still cannot find R. Please open Nexus SR again and select Rscript.exe, or reinstall R from https://cloud.r-project.org"
        exit 1
      }
    } else {
      Log "[BOOT] No R found. Opening CRAN."
      Start-Process "https://cloud.r-project.org/bin/windows/base/"
      exit 1
    }
  }
}

Write-Host "Using Rscript: $RSCRIPT"
Log "[BOOT] Using Rscript: $RSCRIPT"

# --- Only an ARM64 R on this computer ---
# Get-RscriptPath already prefers any x64 R, so getting here with an ARM one
# means it is the only R. Installing packages for it can only fail, and the
# old dialog blamed the network. Asked to R itself, so a folder named any
# other way is caught too; an R that does not answer is let through.
$rIsArm = [bool](Test-RscriptIsArm $RSCRIPT)
try {
  $eap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  $rArch = & $RSCRIPT --vanilla -e "cat(R.version`$arch)" 2>$null
  $rc = $LASTEXITCODE
  $ErrorActionPreference = $eap
  $rArch = ([string]$rArch).Trim()
  if ($rc -eq 0 -and $rArch) {
    Log "[BOOT] R architecture: $rArch"
    $rIsArm = ($rArch -match '(?i)aarch64|arm64')
  }
} catch {
  $ErrorActionPreference = "Stop"
}
if ($rIsArm) {
  Log "[BOOT] Only an ARM64 R was found ($RSCRIPT); CRAN has no Windows ARM64 packages."
  Show-StartupError "Nexus SR cannot use the ARM version of R installed on this computer:`n$RSCRIPT`n`nThere are no ready-made R packages for it. Please install the normal (x64) R for Windows from https://cloud.r-project.org/bin/windows/base/ ('Download R for Windows', not the 'aarch64' one). It runs fine on ARM laptops.`n`nYou do not need to uninstall the ARM R: RStudio can keep using it. Then open Nexus SR again."
  exit 1
}

# --- Check R version >= 4.3 ---
# 4.3 is what DESCRIPTION asks for. The check said 4.1 until Oct 2026: a
# student on R 4.1.0 passed it and then got the generic "closed while loading",
# because CRAN no longer builds Windows binaries for that R.
# Two traps made this check fail on every machine, silently (found Sep 2026):
#  - Windows PowerShell 5.1 does not escape double quotes inside an argument
#    for a native program, so sep="." reached R broken and R raised a parse error.
#  - Under $ErrorActionPreference = "Stop", any line R writes to stderr turns
#    into a terminating error even with 2>$null.
# So: no double quotes and no spaces in the expression, and Continue around the
# call. $LASTEXITCODE says whether R really answered.
try {
  $eap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  $R_VER = & $RSCRIPT --vanilla -e "cat(R.version`$major,R.version`$minor,sep='.')" 2>$null
  $rc = $LASTEXITCODE
  $ErrorActionPreference = $eap
  $R_VER = ([string]$R_VER).Trim()
  if ($rc -ne 0 -or -not ($R_VER -match '^\d+\.\d+')) { throw "Rscript answered '$R_VER' (exit $rc)" }
  Log "[BOOT] R version: $R_VER"
  $parts = $R_VER -split '\.'
  $rmaj = [int]$parts[0]; $rmin = [int]$parts[1]
  if ($rmaj -lt 4 -or ($rmaj -eq 4 -and $rmin -lt 3)) {
    Log "[BOOT] R version too old: $R_VER"
    Show-StartupError "Nexus SR needs R 4.3 or newer, and the newest R on this computer is $R_VER.`n`nPlease install R 4.4.1 or newer from https://cloud.r-project.org/bin/windows/base/ and open Nexus SR again. You do not need to uninstall the old R, and you do not need RStudio."
    exit 1
  }
  Write-Host "R version: $R_VER (OK)"
} catch {
  $ErrorActionPreference = "Stop"
  Log "[BOOT] Could not determine R version ($($_.Exception.Message)), continuing..."
}

# --- Marker found, but does THIS R have the packages? ---
# The marker is one per user; the packages live per R version (win-library\4.6,
# \4.4...). A student who got the packages on R 4.6 and then added R 4.1 and
# R 4.4 kept the marker and got "there is no package called 'shiny'"
# on every start, with nothing that would ever install them (Oct 2026).
# Same traps as the version check above: no double quotes, no spaces, Continue.
# Only a clear FALSE triggers the install; an R that does not answer does not.
# The install window is a separate powershell.exe and inherits the environment:
# that is how it learns the install is a REinstall after an R change.
Remove-Item Env:NEXUS_R_CHANGED -ErrorAction SilentlyContinue
if (Test-Path $MARKER) {
  try {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $hasPkgs = & $RSCRIPT --vanilla -e "cat(all(nzchar(c(system.file(package='shiny'),system.file(package='bslib'),system.file(package='DBI'),system.file(package='RSQLite')))))" 2>$null
    $rc = $LASTEXITCODE
    $ErrorActionPreference = $eap
    $hasPkgs = ([string]$hasPkgs).Trim()
    if ($rc -eq 0 -and $hasPkgs -eq "FALSE") {
      Log "[BOOT] Marker found, but this R has no Nexus SR packages (R changed?). Installing them for it."
      Remove-Item -Force -Path $MARKER -ErrorAction SilentlyContinue
      $env:NEXUS_R_CHANGED = "$R_VER"
    }
  } catch {
    $ErrorActionPreference = "Stop"
    Log "[BOOT] Could not check the packages of this R ($($_.Exception.Message)), continuing..."
  }
}

# --- First run: install core packages (in a visible window) ---
if (-not (Test-Path $MARKER)) {
  Set-Step "install-packages"
  Log "[BOOT] Marker not found. Running install_core_packages.R in a visible window"

  # A second click while the (long) install is running must not start a
  # second installer on top of the first one.
  $busy = $null
  try {
    $busy = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match '-InstallPackages' }
  } catch {}
  if ($busy) {
    Log "[BOOT] Package installation already running; not starting another."
    Show-StartupError "Nexus SR is still installing the R packages it needs (the first time takes 10-25 minutes).`n`nLeave the installation window open. Nexus SR will open by itself when it finishes."
    exit 0
  }

  $psArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -InstallPackages"
  $inst = Start-Process -FilePath "powershell.exe" -ArgumentList $psArgs -Wait -PassThru
  $rc = $inst.ExitCode

  if ($rc -ne 0) {
    Log "[BOOT] Package installation failed (code $rc)."
    Show-StartupError "Nexus SR could not install the R packages it needs.`nThis is usually a network problem: check the connection and open Nexus SR again (it will resume where it stopped)."
    exit 1
  }

  # Create marker (in case install_core_packages.R doesn't)
  New-Item -ItemType File -Force -Path $MARKER | Out-Null
  Log "[BOOT] Packages installed OK. Marker created: $MARKER"
} else {
  Log "[BOOT] Marker found, skipping package installation."
}

# >>> open-nexus: show Nexus in its own window, or in the browser (F-0134)
#
# The window travels in the package (window\nexus-sr-window.exe) but runs from a
# copy outside this folder: Windows cannot replace an .exe in use, and an update
# replaces this whole folder. If anything fails (an antivirus holds it back, the
# WebView2 component is missing, it never gets to show Nexus), the browser opens,
# as always. Nothing here may throw: a failure to show Nexus must never look like
# a failure to start it.
$WIN_HOME = Join-Path $env:LOCALAPPDATA "NexusSR\window"
if ($env:NEXUS_WINDOW_HOME) { $WIN_HOME = $env:NEXUS_WINDOW_HOME }
$WIN_EXE = Join-Path $WIN_HOME "nexus-sr-window.exe"
$WIN_FAILED = Join-Path $WIN_HOME "failed.txt"
$WIN_WAIT_SEC = 60

function Read-Word($path) {
  try { return ([string](Get-Content -Path $path -TotalCount 1 -ErrorAction Stop)).Trim() } catch { return "" }
}

# Only the window we installed, by its full path: never another program.
function Get-NexusWindow {
  @(Get-Process -Name "nexus-sr-window" -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $WIN_EXE })
}
# Remembered, so that whoever had it in front is not left with nothing.
$script:ClosedWindow = $false
function Close-NexusWindow($procs) {
  # With no window open PowerShell passes $null, and @($null) counts as one.
  $procs = @($procs | Where-Object { $_ })
  if ($procs.Count -gt 0) { $script:ClosedWindow = $true }
  foreach ($w in $procs) { try { $w.Kill(); $null = $w.WaitForExit(5000) } catch {} }
}

# Puts the packaged window in place when it is newer than the installed one. If the
# old one is open it is closed: with a new package Nexus restarts too, and with
# "open at login" it would always be open and never replaced.
function Install-NexusWindow {
  $src = Join-Path $DIR "window\nexus-sr-window.exe"
  $new = Read-Word (Join-Path $DIR "window\VERSION")
  if (-not $new -or -not (Test-Path $src)) { return }
  $old = Read-Word (Join-Path $WIN_HOME "VERSION")
  $newer = $true
  if ($old -and (Test-Path $WIN_EXE)) { try { $newer = ([version]$new -gt [version]$old) } catch { $newer = $false } }
  if (-not $newer) { return }
  New-Item -ItemType Directory -Force -Path $WIN_HOME | Out-Null
  $tmp = Join-Path $WIN_HOME "nexus-sr-window.new"
  $was = Join-Path $WIN_HOME "nexus-sr-window.old"
  Copy-Item -Path $src -Destination $tmp -Force
  # A downloaded file keeps a mark that makes Windows ask about it.
  try { Unblock-File -Path $tmp } catch {}
  # The open one is closed only now, with the new one ready to take its place.
  Close-NexusWindow (Get-NexusWindow)
  if (Test-Path $was) { Remove-Item -Force -Path $was }
  if (Test-Path $WIN_EXE) { Move-Item -Path $WIN_EXE -Destination $was }
  try { Move-Item -Path $tmp -Destination $WIN_EXE }
  catch { if (Test-Path $was) { Move-Item -Path $was -Destination $WIN_EXE }; throw }
  try { if (Test-Path $was) { Remove-Item -Force -Path $was } } catch {}
  try { if (Test-Path $WIN_FAILED) { Remove-Item -Force -Path $WIN_FAILED } } catch {}
  Set-Content -Path (Join-Path $WIN_HOME "VERSION") -Value $new -Encoding ASCII
  Log "[WINDOW] Installed window $new (was '$old')."
}

# Two failures in a row and it is not tried again until the next window version:
# otherwise every start would begin with a minute of waiting.
function Get-WindowFailures {
  $parts = (Read-Word $WIN_FAILED) -split " "
  if ($parts.Count -eq 2 -and $parts[0] -eq (Read-Word (Join-Path $WIN_HOME "VERSION"))) { return [int]$parts[1] }
  return 0
}
function Set-WindowFailed($why) {
  Log "[WINDOW] $why Using the browser."
  $n = (Get-WindowFailures) + 1
  Set-Content -Path $WIN_FAILED -Value "$(Read-Word (Join-Path $WIN_HOME 'VERSION')) $n" -Encoding ASCII
}

# $true only when the window is showing Nexus.
function Open-NexusWindow {
  $data = $env:NEXUS_DATA_DIR
  if (-not $data) { $data = Join-Path $env:LOCALAPPDATA "Nexus\NexusSR" }
  $pick = Join-Path $data ".open_in"
  if ((Read-Word $pick) -eq "browser") {
    # Hidden, it would stay connected: two Nexus on the same projects.
    Close-NexusWindow (Get-NexusWindow)
    return $false
  }
  # Choosing the window in Settings gives it another chance.
  try {
    if ((Test-Path $pick) -and (Test-Path $WIN_FAILED) -and
        ((Get-Item -Force $pick).LastWriteTime -gt (Get-Item $WIN_FAILED).LastWriteTime)) { Remove-Item -Force -Path $WIN_FAILED }
  } catch {}
  # One launcher at a time: several quick clicks would install it on top of each other.
  $turn = $null
  try {
    $turn = New-Object System.Threading.Mutex($false, "Local\NexusSR_InstallWindow")
    try { $null = $turn.WaitOne(20000) } catch [System.Threading.AbandonedMutexException] {}
  } catch {}
  try { Install-NexusWindow } catch { Log "[WINDOW] Could not install the packaged window: $($_.Exception.Message)" }
  finally { if ($turn) { try { $turn.ReleaseMutex() } catch {}; $turn.Dispose() } }
  if (-not (Test-Path $WIN_EXE)) { return $false }
  if ((Get-WindowFailures) -ge 2) { return $false }
  $ready = Join-Path $WIN_HOME "ready.txt"
  if (Test-Path $ready) { Remove-Item -Force -Path $ready }
  $w = $null
  try {
    # Started from its own folder: a program keeps its working folder in use, and
    # this one has to be free for the next update.
    $w = Start-Process -FilePath $WIN_EXE -WorkingDirectory $WIN_HOME -PassThru `
      -ArgumentList "--port $SHINY_PORT --app-dir `"$DIR`""
    $null = $w.Handle
  } catch {
    Set-WindowFailed "Windows did not open the window: $($_.Exception.Message)"
    return $false
  }
  $until = (Get-Date).AddSeconds($WIN_WAIT_SEC)
  while ((Get-Date) -lt $until) {
    if (Test-Path $ready) {
      try { if (Test-Path $WIN_FAILED) { Remove-Item -Force -Path $WIN_FAILED } } catch {}
      return $true
    }
    # Exit code 0 = it handed over to the window that was already open. With none
    # open, the student quit it before it finished: nothing else to show.
    if ($w.HasExited -and $w.ExitCode -eq 0 -and @(Get-NexusWindow).Count -eq 0) {
      Log "[WINDOW] The window was closed before it finished opening."
      return $true
    }
    if ($w.HasExited -and $w.ExitCode -ne 0) {
      Set-WindowFailed "The window closed with code $($w.ExitCode) (12 = no WebView2)."
      return $false
    }
    Start-Sleep -Milliseconds 300
  }
  # Not both, window and browser. This one was ours: it does not count as a window
  # the student had open.
  if (-not $w.HasExited) { try { $w.Kill(); $null = $w.WaitForExit(5000) } catch {} }
  Set-WindowFailed "The window did not show Nexus SR in $WIN_WAIT_SEC s."
  return $false
}

function Open-Nexus {
  # The window that called us shows it, unless it was closed while Nexus loaded.
  if ($script:FromWindow -and @(Get-NexusWindow).Count -gt 0) { return }
  $shown = $false
  try { $shown = (@(Open-NexusWindow)[-1] -eq $true) } catch { Log "[WINDOW] $($_.Exception.Message)" }
  if ($shown) { Log "[WINDOW] Nexus SR is open in its own window."; return }
  # After an update, the tab that asked for it reloads by itself. If it was asked
  # from the window that was just closed, there is no tab: the browser is needed.
  if ($script:AfterUpdate -and -not $script:ClosedWindow) { return }
  Log "[BOOT] Opening the browser."
  try { Start-Process "http://127.0.0.1:$SHINY_PORT" } catch { Log "[BOOT] Could not open the browser: $($_.Exception.Message)" }
}
# <<< open-nexus

# --- Already running? ---
Set-Step "check-port"
# After the last tab closes, Nexus SR stays up for a grace period (Settings >
# "Keep alive after closing"). If it answers on the port, just show it
# again - and do not let the port cleanup below kill it.
# Set when the marker proves the process on the port is Nexus SR: only then may
# the port cleanup below close it without looking any further.
$nexusOnPort = $false
try {
  # www/nexus-alive.txt is a static marker (milliseconds); probing "/" would
  # render the whole page and time out whenever R is busy.
  $probe = Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 "http://127.0.0.1:$SHINY_PORT/nexus-alive.txt" -ErrorAction Stop
  if ($probe.Content -match "Nexus SR") {
    $nexusOnPort = $true
    # Is it THIS version? The installer overwrites the folder in place and does
    # not stop R (R holds none of these files open), so after an update the old
    # process is still serving - and Shiny re-sources the new app.R inside it
    # on the next page load. Reopening the browser onto that is how an update
    # ended in a broken page. The heartbeat's second line is the version the
    # process booted with; a build older than this launcher has no such line,
    # and on Windows an older build still running can only mean an update.
    $running = ""
    try {
      $beat = Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 "http://127.0.0.1:$SHINY_PORT/nexus-live/heartbeat.txt" -ErrorAction Stop
      $lines = @(([string]$beat.Content) -split "`r?`n")
      if ($lines.Count -ge 2) { $running = $lines[1].Trim() }
    } catch {}
    $installed = ""
    try { $installed = ([string](Get-Content -Path (Join-Path $DIR "VERSION") -TotalCount 1 -ErrorAction Stop)).Trim() } catch {}

    if ($installed -and ($running -ne $installed)) {
      $was = "an older build"
      if ($running) { $was = $running }
      Log "[BOOT] Running Nexus SR is $was, installed is $installed; restarting it on the new version."
      Write-Host "Nexus SR was updated to $installed. Restarting it..."
      # Falls through to the port cleanup below.
    } else {
      Log "[BOOT] Nexus SR already running on port $SHINY_PORT; showing it again."
      Write-Host "Nexus SR is already running. Opening it..."
      Open-Nexus
      exit 0
    }
  }
} catch {}

# --- Another Nexus SR still loading? (B32) ---
# While R loads (a minute or more on a modest laptop) nobody listens on the
# port, so every extra click of the shortcut saw it free and started its own
# run_app.R: one R won the port, the others died with "Failed to create server",
# each with its own error dialog, and their output mixed in the log (19-oct-2026:
# ten starts in under two minutes). A named mutex makes "check, then start R"
# one step across launchers; then a launcher that finds an R loading leaves it
# alone. If the launcher that started it is still waiting, it will show it;
# if not (it was closed), this one waits for the port and shows it.
# Only an R younger than the launcher's own wait (6 min) counts as loading: an
# older one that never opened the port is stuck, and a click must still be able
# to start a fresh one, as before.
$START_MAX_SEC = 360
function Select-LoadingNexusR($procs, $now, $maxAgeSec) {
  @($procs | Where-Object {
    ([string]$_.CommandLine) -match 'run_app\.R' -and
    ([string]$_.Name) -notmatch '^(powershell|pwsh)' -and
    $_.CreationDate -and (($now - [datetime]$_.CreationDate).TotalSeconds -lt $maxAgeSec)
  })
}
function Select-OtherLauncher($procs, $selfPid) {
  @($procs | Where-Object {
    ([string]$_.Name) -match '^(powershell|pwsh)' -and
    ([string]$_.CommandLine) -match 'Start_NexusSR_win\.ps1' -and
    ([string]$_.CommandLine) -notmatch '-InstallPackages' -and
    $_.ProcessId -ne $selfPid
  })
}
function Wait-NexusUp($procId, $maxSec) {
  $until = (Get-Date).AddSeconds($maxSec)
  while ((Get-Date) -lt $until) {
    if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { return $false }
    try {
      $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$SHINY_PORT/nexus-alive.txt" -ErrorAction Stop
      if ($r.StatusCode -ge 200) { return $true }
    } catch {}
    Start-Sleep -Milliseconds 1000
  }
  return $false
}
function Release-StartLock {
  if ($script:StartLock) {
    try { $script:StartLock.ReleaseMutex() } catch {}
    try { $script:StartLock.Dispose() } catch {}
    $script:StartLock = $null
  }
}

Set-Step "check-starting"
$script:StartLock = $null
try {
  $script:StartLock = New-Object System.Threading.Mutex($false, "Local\NexusSR_StartR")
  try {
    if (-not $script:StartLock.WaitOne(60000)) {
      Log "[BOOT] Another launcher held the start lock for 60 s; going on without it."
      $script:StartLock.Dispose(); $script:StartLock = $null
    }
  } catch [System.Threading.AbandonedMutexException] {
    # Its owner exited without releasing it: the lock is ours now.
  }
} catch {
  Log "[BOOT] Start lock unavailable ($($_.Exception.Message)); going on without it."
  $script:StartLock = $null
}

# An in-app update relaunch comes after the applier closed the old R itself.
if (-not $nexusOnPort -and -not $script:Relaunching) {
  $all = @()
  try { $all = @(Get-CimInstance Win32_Process -ErrorAction Stop) } catch {
    Log "[BOOT] Could not list processes ($($_.Exception.Message)); not checking for a loading Nexus SR."
  }
  $loading = Select-LoadingNexusR $all (Get-Date) $START_MAX_SEC
  if ($loading.Count -gt 0) {
    $rpid = $loading[0].ProcessId
    # With the window open (perhaps hidden: it starts Nexus when the student logs
    # in, and then nobody shows it), bringing it forward is all a click needs.
    if (-not $script:FromWindow -and (Get-NexusWindow).Count -gt 0) {
      Log "[BOOT] Nexus SR is already starting (R PID $rpid); showing its window."
      Release-StartLock
      try { $null = Start-Process -FilePath $WIN_EXE -WorkingDirectory $WIN_HOME } catch {}
      exit 0
    }
    $launchers = Select-OtherLauncher $all $PID
    if ($launchers.Count -gt 0) {
      Log "[BOOT] Nexus SR is already starting (R PID $rpid, launcher PID $($launchers[0].ProcessId)); not starting another. It will show it."
      Release-StartLock
      exit 0
    }
    Log "[BOOT] Nexus SR is loading (R PID $rpid) but its launcher is gone; waiting for it."
    Release-StartLock
    $age = [int]((Get-Date) - [datetime]$loading[0].CreationDate).TotalSeconds
    if (Wait-NexusUp $rpid ($START_MAX_SEC - $age)) {
      Log "[BOOT] Shiny is up."
      Open-Nexus
      exit 0
    }
    if (Get-Process -Id $rpid -ErrorAction SilentlyContinue) {
      Show-StartupError "Nexus SR is taking longer than expected to start. It may still open on its own in a moment; if not, close this and try again. If it keeps happening, check the log."
      exit 1
    }
    Log "[BOOT] The loading R (PID $rpid) exited; starting a new one."
    # Take the lock again: from here on this is a normal start.
    try {
      $script:StartLock = New-Object System.Threading.Mutex($false, "Local\NexusSR_StartR")
      try { $null = $script:StartLock.WaitOne(60000) } catch [System.Threading.AbandonedMutexException] {}
    } catch { $script:StartLock = $null }
  }
}

# --- Clean port (only if what holds it is Nexus SR) ---
# Only a Nexus SR is ours to close: the marker above answered, or the process
# listening is an R running run_app.R. Anything else on the port belongs to
# another program, and closing it would kill someone else's work, so the
# student is told instead. (Moving to another port is not an option: the grace
# period, the update reconnect and the browser's saved state all live on this
# one.)
function Test-NexusProcess($op) {
  try {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$op" -ErrorAction Stop
    if ($proc -and ([string]$proc.CommandLine) -match 'run_app\.R') { return $true }
  } catch {}
  return $false
}
function Get-ProcessLabel($op) {
  $name = "unknown program"
  try { $name = (Get-Process -Id $op -ErrorAction Stop).ProcessName } catch {}
  return "$name (PID $op)"
}
try {
  $conns = Get-NetTCPConnection -LocalPort $SHINY_PORT -State Listen -ErrorAction SilentlyContinue
  if ($conns) {
    $pids = $conns.OwningProcess | Sort-Object -Unique
    $ours = @()
    $others = @()
    foreach ($op in $pids) {
      if ($nexusOnPort -or (Test-NexusProcess $op)) { $ours += $op } else { $others += $op }
    }
    if ($others.Count -gt 0) {
      $labels = @($others | ForEach-Object { Get-ProcessLabel $_ }) -join ', '
      Log "[BOOT] Port ${SHINY_PORT} is held by another program, not Nexus SR: ${labels}. Not closing it."
      Write-Host "Port $SHINY_PORT is in use by another program: $labels"
      Show-StartupError "Nexus SR needs port $SHINY_PORT, but another program is using it:`n$labels`n`nClose that program (or restart the computer) and open Nexus SR again."
      exit 1
    }
    if ($ours.Count -gt 0) {
      Write-Host "Closing a previous Nexus SR on port ${SHINY_PORT}: $($ours -join ', ')"
      Log "[BOOT] Closing Nexus SR process(es) on port ${SHINY_PORT}: $($ours -join ', ')"
      # The launcher that started that R is still waiting on it and would
      # report the kill as a crash. This note tells it the stop was ours.
      try { Set-Content -Path $RESTART_NOTE -Value (Get-Date).ToString("o") -ErrorAction Stop } catch {}
      foreach ($op in $ours) {
        try { Stop-Process -Id $op -Force -ErrorAction SilentlyContinue } catch {}
      }
      Start-Sleep -Seconds 1
    }
  } else {
    Log "[BOOT] No process found on port $SHINY_PORT."
  }
} catch {
  Log "[BOOT] Get-NetTCPConnection failed; skipping port cleanup."
}

# --- Launch app ---
$env:SHINY_PORT = "$SHINY_PORT"
# app.R writes this note right before it quits on its own at the end of the
# grace period. The exit code alone cannot tell a crash from that: under x64
# emulation on ARM laptops, that clean quit() comes back as -1073741569
# (0xC00000FF), and every close of the browser showed "stopped unexpectedly"
# (Nov 2026).
$env:NEXUS_EXIT_NOTE = $CLEAN_EXIT_NOTE
Write-Host ""
Write-Host "Launching Nexus SR (run_app.R) on port $SHINY_PORT..."
Set-Step "start-r"
Log "[BOOT] Launching run_app.R on port $SHINY_PORT"

# R's output goes straight to files. It used to go through .NET events with
# PowerShell script blocks as handlers; those fire on a thread with no
# PowerShell runspace, which can take the launcher down and leave R blocked on
# a full pipe.
# run_app.R does not open the browser: where Nexus is shown is decided here.
$env:NEXUS_NO_BROWSER = "1"
$RDIR = $DIR -replace '\\','/'
$rArgs = "--vanilla -e `"setwd('$RDIR'); source('run_app.R', echo=FALSE)`""
function Start-R($out, $err) {
  Start-Process -FilePath $RSCRIPT -ArgumentList $rArgs -WorkingDirectory $DIR `
    -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
}
try {
  $p = Start-R $R_OUT $R_ERR
} catch {
  # A previous R still holding those files open: use files of our own.
  Log "[BOOT] R output files busy ($($_.Exception.Message)); using per-launch files."
  $R_OUT = Join-Path $LOG_DIR "NexusSR_R_stdout_$PID.log"
  $R_ERR = Join-Path $LOG_DIR "NexusSR_R_stderr_$PID.log"
  $p = Start-R $R_OUT $R_ERR
}
$null = $p.Handle   # without this, ExitCode stays empty after the process ends
# Our R is in the process list now: the next launcher will see it and wait.
Release-StartLock
Remove-Item -Path "Env:NEXUS_NO_BROWSER" -ErrorAction SilentlyContinue

function Copy-RLogTail {
  foreach ($f in @($R_OUT, $R_ERR)) {
    try {
      if (Test-Path $f) {
        Log "---- last lines of $(Split-Path $f -Leaf) ----"
        Get-Content -Path $f -Tail 60 -ErrorAction Stop | ForEach-Object { Log $_ }
      }
    } catch {}
  }
}

# Smart App Control (or a university's Application Control policy) can let the
# installer and R through and still block the DLLs of the CRAN packages, which
# are not signed. R dies with "LoadLibrary failure:" plus the Windows message
# in the Windows language ("An Application Control policy has blocked this
# file" / "Una directiva de Control de aplicaciones..."), the app then reports
# the package as missing, and the generic dialog sent the student to reinstall,
# which changes nothing (log of 19-oct-2026: magrittr.dll, systemfonts.dll).
# Without the message in a language we know, Smart App Control being on is
# enough: with it on, an unsigned DLL that will not load is almost always it.
# Returns the blocked DLL names, or $null.
function Get-AppControlBlock {
  $txt = ""
  foreach ($f in @($R_ERR, $R_OUT)) {
    try { if (Test-Path $f) { $txt += [string](Get-Content -Path $f -Raw -ErrorAction Stop) } } catch {}
  }
  if ($txt -notmatch 'LoadLibrary failure') { return $null }
  $policy = $txt -match 'Application Control|Control de aplicaciones'
  if (-not $policy -and -not ($script:SacState -in @(1, 2))) { return $null }
  $dlls = @([regex]::Matches($txt, "[\\/]([A-Za-z0-9_.+-]+\.dll)'") |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
  if ($dlls.Count -eq 0) { $dlls = @("an R package library") }
  return ,$dlls
}

# Wait until the server responds, then show it.
# This app is heavy (sources ~130 files, loads ~40 packages, builds a large UI),
# so the FIRST cold start can take a few minutes on a modest machine. We wait up
# to ~6 minutes, and only give up EARLY if the R process actually exits.
Set-Step "wait-port"
Log "[BOOT] Waiting for Shiny to be ready..."
$serverUp = $false
$maxWaitSec = $START_MAX_SEC
$deadline = (Get-Date).AddSeconds($maxWaitSec)
while ((Get-Date) -lt $deadline) {
  # If R already died during startup, stop waiting immediately (real failure).
  if ($p.HasExited) { break }
  try {
    $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$SHINY_PORT/nexus-alive.txt" -ErrorAction Stop
    if ($r.StatusCode -ge 200) {
      $serverUp = $true
      Set-Step "running"
      break
    }
  } catch {}
  Start-Sleep -Milliseconds 1000
}

if ($serverUp) {
  if ($script:Relaunching) {
    # Apply_update_win.ps1 calls the launcher again to show it, once it has
    # written down that the update went well.
    Log "[BOOT] Shiny is up after an in-app update; not opening another tab."
    $script:Relaunching = $false
  } else {
    Log "[BOOT] Shiny is up."
    Open-Nexus
  }
}

if (-not $serverUp) {
  Copy-RLogTail
  if ($p.HasExited) {
    Log "[BOOT] R exited during startup (code $($p.ExitCode))."
    $blocked = Get-AppControlBlock
    if ($blocked) {
      $list = $blocked -join ', '
      Log "[BOOT] Blocked by Windows Application Control (Smart App Control state $($script:SacState)): $list"
      if ($script:SacState -in @(1, 2)) {
        Show-StartupError "Nexus SR could not start: Windows Smart App Control blocked part of R ($list).`n`nThe installation is fine and reinstalling will not help. To open Nexus SR, turn Smart App Control off:`n  Windows Security > App & browser control > Smart App Control settings > Off`n`nThen open Nexus SR again, once, and wait for it to load. Windows may not let you turn Smart App Control back on later; Microsoft Defender keeps protecting the computer."
      } else {
        Show-StartupError "Nexus SR could not start: an Application Control policy on this computer blocked part of R ($list).`n`nThe installation is fine and reinstalling will not help. On a university or work computer this policy is set by the IT department: ask them to allow R and its packages, or use another computer."
      }
    } else {
      Show-StartupError "Nexus SR could not start: the app closed while loading. This usually means a required R package failed to install or R is missing/outdated."
    }
  } else {
    Log "[BOOT] Server still not responding after $maxWaitSec s (R still running)."
    Show-StartupError "Nexus SR is taking longer than expected to start. It may still open on its own in a moment; if not, close this and try again. If it keeps happening, check the log."
  }
}

# Keep alive until R exits
$p.WaitForExit()
$code = $p.ExitCode
Log "[BOOT] R process finished with exit code $code."
$expected = $false
try {
  if (Test-Path $RESTART_NOTE) {
    # Only a note written AFTER our R started is about our R: the one a
    # launcher leaves before starting its own copy must not hide a real crash.
    if ((Get-Item $RESTART_NOTE).LastWriteTime -gt $p.StartTime) { $expected = $true }
  }
} catch {}
$cleanExit = $false
try {
  if (Test-Path $CLEAN_EXIT_NOTE) {
    # Same rule: only a note written after OUR R started speaks for it.
    if ((Get-Item $CLEAN_EXIT_NOTE).LastWriteTime -gt $p.StartTime) { $cleanExit = $true }
  }
} catch {}
if ($serverUp -and $code -ne 0 -and $expected) {
  Log "[BOOT] R was closed by another launcher (update or restart); not an error."
} elseif ($serverUp -and $code -ne 0 -and $cleanExit) {
  Log "[BOOT] R closed itself after the grace period (code $code from Windows, usual on ARM laptops); not an error."
} elseif ($serverUp -and $code -ne 0) {
  Copy-RLogTail
  Show-StartupError "Nexus SR stopped unexpectedly (exit code $code)."
}
exit $code
