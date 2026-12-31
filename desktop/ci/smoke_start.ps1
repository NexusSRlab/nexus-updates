# smoke_start.ps1 - el lanzador de Windows ENTERO, con R y la ventana de verdad.
#
# Monta una carpeta como la de un alumno (con un run_app.R de mentira que tarda en
# cargar y sirve una pagina) y ejecuta Start_NexusSR_win.ps1 como lo hace el icono:
#   1. primer arranque: instala los paquetes (de mentira), arranca R e instala y
#      abre la ventana;
#   2. tres clics a la vez con Nexus apagado: un R y una ventana;
#   3. actualizar con la ventana abierta: R nuevo y ventana nueva;
#   4. abrir la ventana con Nexus apagado: llama ella al lanzador.
# En ningun caso se abre el navegador ni sale un aviso de error.
# ASCII puro, como el lanzador.
param([Parameter(Mandatory = $true)][string]$Launcher, [Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"

$work = Join-Path $env:TEMP "nxstart_$(Get-Random)"
$DIR = Join-Path $work "Nexus SR app"
New-Item -ItemType Directory -Force -Path "$DIR\window", "$work\data" | Out-Null
Copy-Item (Resolve-Path $Launcher) "$DIR\Start_NexusSR_win.ps1"
Copy-Item (Resolve-Path $Exe) "$DIR\window\nexus-sr-window.exe"
Set-Content "$DIR\VERSION" "9.0.0"
Set-Content "$DIR\window\VERSION" "1.0.0"
Set-Content "$DIR\install_core_packages.R" "cat('fake install\n')"
Set-Content "$DIR\run_app.R" @'
cat("start\n", file = "r_starts.txt", append = TRUE)
site <- file.path(tempdir(), "site")
dir.create(file.path(site, "nexus-live"), recursive = TRUE)
writeLines("Nexus SR", file.path(site, "nexus-alive.txt"))
writeLines(c("0", readLines("VERSION")[1]), file.path(site, "nexus-live", "heartbeat.txt"))
writeLines("<html><body><h1>Nexus</h1></body></html>", file.path(site, "index.html"))
Sys.sleep(8)
system2("python", c("-m", "http.server", Sys.getenv("SHINY_PORT"), "--bind", "127.0.0.1",
                    "--directory", shQuote(site)), stdout = FALSE, stderr = FALSE)
'@
# Paquetes de mentira: el lanzador solo mira si R los encuentra. Sin ellos, cada
# arranque volveria a "instalar" y no se probaria el normal.
foreach ($pkg in "shiny", "bslib", "DBI", "RSQLite") {
  New-Item -ItemType Directory -Force -Path "$work\lib\$pkg" | Out-Null
  Set-Content "$work\lib\$pkg\DESCRIPTION" @("Package: $pkg", "Version: 1.0")
}
$env:R_LIBS_USER = "$work\lib"; $env:R_LIBS = "$work\lib"
$env:NEXUS_DATA_DIR = "$work\data"
$HOME_WIN = Join-Path $env:LOCALAPPDATA "NexusSR\window"
$LOG = Join-Path $env:LOCALAPPDATA "NexusSR\Logs\NexusSR_students.log"
if (Test-Path $LOG) { Remove-Item $LOG }

function Click {
  Start-Process powershell.exe -PassThru -WindowStyle Hidden `
    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$DIR\Start_NexusSR_win.ps1`""
}
function Windows { @(Get-Process -Name "nexus-sr-window" -ErrorAction SilentlyContinue) }
function Starts { if (Test-Path "$DIR\r_starts.txt") { @(Get-Content "$DIR\r_starts.txt").Count } else { 0 } }
# Un lanzador puede estar escribiendo en el registro justo ahora: se reintenta.
function Lines($f) {
  for ($i = 0; $i -lt 40 -and (Test-Path $f); $i++) {
    try { return @(Get-Content $f -ErrorAction Stop) } catch { $script:LastRead = $_.Exception.Message; Start-Sleep -Milliseconds 50 }
  }
  return @()
}
# Si un registro no se deja leer: que se vea por que, y quien sigue en marcha.
function Show-State($files) {
  foreach ($f in $files) {
    $i = Get-Item $f -ErrorAction SilentlyContinue
    if ($i) { Write-Host "    $($i.Name): $($i.Length) bytes, $($i.LastWriteTime.ToString('HH:mm:ss'))" } else { Write-Host "    ${f}: does not exist" }
  }
  Write-Host "    last read error: $($script:LastRead)"
  Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^(powershell|Rscript|Rterm|R|python|nexus-sr-window)\.exe$' } |
    ForEach-Object { Write-Host "    $($_.ProcessId) (from $($_.ParentProcessId)) $($_.CreationDate.ToString('HH:mm:ss')) $($_.CommandLine)" }
}
function In-Log($t) { @(Lines $LOG | Where-Object { "$_".Contains($t) }).Count }
function Up {
  try { return (Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:7878/nexus-alive.txt").StatusCode -eq 200 } catch { return $false }
}
function Wait-For($what, $sec, [scriptblock]$ok) {
  $t = Get-Date
  while (((Get-Date) - $t).TotalSeconds -lt $sec) {
    if (& $ok) { Write-Host ("OK: {0} ({1:n0} s)" -f $what, ((Get-Date) - $t).TotalSeconds); return }
    Start-Sleep -Milliseconds 500
  }
  throw "FAILED: $what (after $sec s): windows $((Windows).Count), R starts $(Starts), up $(Up)"
}
function Check($what, $starts) {
  Start-Sleep -Seconds 3                      # por si alguien abre algo de mas
  if ((Windows).Count -ne 1 -or (Starts) -ne $starts) { throw "FAILED: ${what}: windows $((Windows).Count) (expected 1), R starts $(Starts) (expected $starts)" }
  if ((In-Log "Opening the browser") -gt 0) { throw "FAILED: ${what}: the browser was opened" }
  Write-Host "OK: $what"
}
function Stop-All {
  Windows | ForEach-Object { $_.Kill(); $null = $_.WaitForExit(5000) }
  Get-NetTCPConnection -LocalPort 7878 -State Listen -ErrorAction SilentlyContinue |
    ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 3
}
$READY = Join-Path $HOME_WIN "ready.txt"
$shown = "Nexus SR is open in its own window"

try {
  $null = Click
  Wait-For "first start: installs, starts R and shows the window" 120 { (In-Log $shown) -eq 1 }
  Check "first start: one R, one window, no browser" 1
  if ((In-Log "Packages installed OK") -ne 1) { throw "FAILED: the first run did not install the packages" }

  $null = Click
  Wait-For "a click with Nexus open shows the same window" 30 { (In-Log $shown) -eq 2 }
  Check "a second click starts nothing" 1

  # Varias veces: lo que depende de quien llega antes no falla siempre.
  $rounds = 5
  foreach ($round in 1..$rounds) {
    Stop-All
    Remove-Item -Recurse -Force $HOME_WIN
    $n = In-Log $shown
    1..3 | ForEach-Object { $null = Click }
    Wait-For "three clicks at once with Nexus off, round $round" 90 { (Up) -and (In-Log $shown) -gt $n }
    Check "three clicks at once: one R, one window" (1 + $round)
  }

  # Lo que hace Apply_update_win.ps1: cerrar R, arrancar el nuevo y ensenarlo.
  $old = (Windows)[0].Id
  Set-Content "$DIR\VERSION" "9.0.1"
  Set-Content "$DIR\window\VERSION" "1.0.1"
  Get-NetTCPConnection -LocalPort 7878 -State Listen | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force }
  $env:NEXUS_UPDATE_RELAUNCH = "1"; $null = Click; Remove-Item Env:NEXUS_UPDATE_RELAUNCH
  Wait-For "update: the new R answers" 60 { Up }
  $n = In-Log $shown
  $env:NEXUS_AFTER_UPDATE = "1"; $null = Click; Remove-Item Env:NEXUS_AFTER_UPDATE
  Wait-For "update: the new window shows it" 60 { (In-Log $shown) -gt $n }
  Check "update: one R, one window" (2 + $rounds)
  if ((Windows)[0].Id -eq $old -or (Get-Content "$HOME_WIN\VERSION") -ne "1.0.1") { throw "FAILED: update: the old window is still there" }

  Stop-All
  if (Test-Path $READY) { Remove-Item $READY }
  # Sin argumentos, como desde un icono anclado: la carpeta ya la conoce.
  Start-Process "$HOME_WIN\nexus-sr-window.exe" -WorkingDirectory $HOME_WIN
  Wait-For "the window, opened with Nexus off, starts it" 90 { (Test-Path $READY) -and (Up) }
  Check "opened from the window: one R, one window" (3 + $rounds)
  if ((In-Log "Packages installed OK") -ne 1) { throw "FAILED: the packages were installed again" }
} finally {
  Write-Host "---- state"; Show-State @($LOG)
  Write-Host "---- launcher log"; Lines $LOG | ForEach-Object { Write-Host "    $_" }
  Write-Host "---- window log"; $wl = Join-Path (Split-Path $LOG) "NexusSR_window.log"; Lines $wl | ForEach-Object { Write-Host "    $_" }
  Get-ChildItem (Join-Path $env:LOCALAPPDATA "NexusSR\Logs\NexusSR_R_std*.log") -ErrorAction SilentlyContinue |
    ForEach-Object { Write-Host "---- $($_.Name)"; Lines $_.FullName | Select-Object -Last 15 | ForEach-Object { Write-Host "    $_" } }
  Stop-All
}
