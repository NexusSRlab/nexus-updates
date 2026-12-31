# probe_launch.ps1 - como hay que lanzar el actualizador para que corra y sobreviva.
#
# La 1.13.0 lanza PowerShell con processx y sin consola (DETACHED_PROCESS): en el
# Windows de GitHub acaba al instante con codigo 0 y sin ejecutar nada. Aqui se
# comparan varias formas, cada una desde un R lanzado como lo lanza Nexus (un
# PowerShell oculto que espera a R y se va con el). Una forma vale si el script
# arranca y sigue vivo cuando R y su lanzador ya no estan. ASCII puro.
param([Parameter(Mandatory = $true)][string]$Lib, [string]$Need = "")
$ErrorActionPreference = "Stop"
$work = Join-Path $env:TEMP "nx probe $(Get-Random)"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$env:R_LIBS = $Lib; $env:NX_PROBE = $work
Set-Content "$work\child.ps1" @'
param([string]$Out, [string]$Dir, [switch]$Detached)
if (-not $Detached) {
  $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Out `"$Out`" -Dir `"$Dir`" -Detached"
  $si = ([wmiclass]"Win32_ProcessStartup").CreateInstance(); $si.ShowWindow = 0
  $r = ([wmiclass]"Win32_Process").Create($cmd, $null, $si)
  if ($r.ReturnValue -eq 0) { exit 0 }
}
Set-Content $Out "started"
Start-Sleep -Seconds 9
Add-Content $Out "survived"
'@
Set-Content "$work\parent.R" @'
how <- commandArgs(TRUE)[1]; d <- Sys.getenv("NX_PROBE"); w <- function(x) gsub("/", "\\\\", x)
ps1 <- w(file.path(d, "child.ps1")); out <- w(file.path(d, paste0(how, ".txt")))
base <- c("-NoProfile", "-ExecutionPolicy", "Bypass"); hid <- c("-WindowStyle", "Hidden")
tail <- c("-File", ps1, "-Out", out, "-Dir", w(d))
px <- function(args, file = TRUE, detached = TRUE) {
  f <- if (file) file.path(d, paste0(how, ".out"))
  p <- processx::process$new("powershell.exe", args, cleanup = FALSE, windows_hide_window = TRUE,
                             windows_detached_process = detached, stdout = f, stderr = if (file) "2>&1")
  Sys.sleep(5)
  cat("alive after 5 s:", p$is_alive(), " exit:", format(p$get_exit_status()), "\n")
}
switch(how,
  "A-as-1.13.0"             = px(c(base, hid, tail, "-Detached")),
  "B-as-1.9.8"              = px(c(base, hid, tail, "-Detached"), file = FALSE),
  "C-no-windowstyle"        = px(c(base, tail, "-Detached")),
  "D-with-console"          = px(c(base, hid, tail, "-Detached"), detached = FALSE),
  "E-with-console-no-file"  = px(c(base, hid, tail, "-Detached"), file = FALSE, detached = FALSE),
  "F-system2-wmi"           = { system2("powershell.exe", c(base, hid, "-File", shQuote(ps1, "cmd"), "-Out", shQuote(out, "cmd"),
                                        "-Dir", shQuote(w(d), "cmd")), wait = FALSE, invisible = TRUE); Sys.sleep(5) },
  "G-console-then-wmi"      = px(c(base, hid, tail), detached = FALSE))
'@
Set-Content "$work\launcher.ps1" @'
param([string]$How)
$d = $env:NX_PROBE
$p = Start-Process Rscript.exe -ArgumentList "--vanilla `"$d\parent.R`" $How" -NoNewWindow -PassThru -RedirectStandardOutput "$d\$How.r" -RedirectStandardError "$d\$How.err"
$p.WaitForExit()
'@
$hows = "A-as-1.13.0", "B-as-1.9.8", "C-no-windowstyle", "D-with-console", "E-with-console-no-file", "F-system2-wmi", "G-console-then-wmi"
$os = Get-CimInstance Win32_OperatingSystem
Write-Host "$($os.Caption) $($os.Version), $env:PROCESSOR_ARCHITECTURE, PowerShell $($PSVersionTable.PSVersion)"
foreach ($h in $hows) {
  $l = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$work\launcher.ps1`" $h"
  $null = $l.WaitForExit(60000)
  Start-Sleep -Seconds 14
  $got = ""; if (Test-Path "$work\$h.txt") { $got = (Get-Content "$work\$h.txt") -join ", " }
  $r = @(Get-Content "$work\$h.r", "$work\$h.err", "$work\$h.out" -ErrorAction SilentlyContinue) -join " / "
  $v = "NO"; if ($got -like "*survived*") { $v = "YES" } elseif ($got) { $v = "DIED WITH R" }
  Write-Host ("RESULT {0,-24} {1,-12} | {2}" -f $h, $v, $r)
  if ($Need -and $h -eq $Need -and $v -ne "YES") { $bad = $true }
}
if ($bad) { throw "FAILED: $Need does not work here" }
