# smoke_update.ps1 - el actualizador de Windows de verdad (Apply_update_win.ps1).
#
# Parte de la version PUBLICADA (la carpeta que tienen los alumnos, con su propio
# lanzador) y la actualiza como lo hace la app: el R viejo lanza el actualizador con
# su nexus_update_launch_applier() y se cierra. Solo es de mentira run_app.R, que
# sirve una pagina en vez de Nexus.
#   1. desde la publicada, que no tiene ventana: acaba en la ventana nueva (si su forma
#      de lanzarlo no sirve en este Windows, que siga abierta; y luego con el arreglo);
#   2. con la ventana abierta y sin processx (el actualizador sale solo del job de R);
#   3. algo retiene el .exe de la ventana (un antivirus): la actualizacion sigue;
#   4. la version nueva no arranca: vuelve la anterior.
# Nunca queda un aviso de error en pantalla. ASCII puro, como el lanzador.
param(
  [Parameter(Mandatory = $true)][string]$Published,   # carpeta de la version publicada
  [Parameter(Mandatory = $true)][string]$Launcher,
  [Parameter(Mandatory = $true)][string]$Applier,
  [Parameter(Mandatory = $true)][string]$Exe,
  [Parameter(Mandatory = $true)][string]$Lib          # libreria de R con processx
)
$ErrorActionPreference = "Stop"

$work = Join-Path $env:TEMP "nxupd_$(Get-Random)"
$APP = Join-Path $work "Programs\Nexus SR"
$DATA = Join-Path $work "Nexus data"
$UPD = Join-Path $DATA "updates"
New-Item -ItemType Directory -Force -Path (Split-Path $APP), $UPD, "$DATA\runtime" | Out-Null
Copy-Item -Recurse $Published $APP
$fake = @'
data <- Sys.getenv("NEXUS_DATA_DIR"); ver <- readLines("VERSION")[1]
cat(ver, "\n", file = file.path(data, "r_starts.txt"), append = TRUE)
if (file.exists("broken.txt")) { Sys.sleep(2); stop("broken on purpose") }
site <- file.path(tempdir(), "site")
dir.create(file.path(site, "nexus-live"), recursive = TRUE)
writeLines("Nexus SR", file.path(site, "nexus-alive.txt"))
writeLines("<html><body><h1>Nexus</h1></body></html>", file.path(site, "index.html"))
beat <- function(f) try(writeLines(c(format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), ver), f), silent = TRUE)
beat(file.path(site, "nexus-live", "heartbeat.txt"))
Sys.sleep(4)
# En el job de R, como cualquier programa suyo: muere cuando R se cierra.
system2("python", c("-m", "http.server", Sys.getenv("SHINY_PORT", "7878"), "--bind", "127.0.0.1",
                    "--directory", shQuote(site)), stdout = FALSE, stderr = FALSE, wait = FALSE)
go <- file.path(data, "go.txt")
repeat {
  beat(file.path(data, "runtime", "heartbeat.txt")); beat(file.path(site, "nexus-live", "heartbeat.txt"))
  if (file.exists(go)) {
    # El codigo de verdad: el de la version instalada, que es quien lanza la nueva.
    Sys.sleep(0.3); g <- readLines(go); unlink(go)
    `%||%` <- function(a, b) if (is.null(a)) b else a
    if (g[1] == "system2") requireNamespace <- function(...) FALSE
    code <- readLines("R/utils_updater.R", warn = FALSE, encoding = "UTF-8")
    # Hasta la 1.13.0 PowerShell se lanzaba sin consola y no hacia nada (F-0271): con
    # "published" se prueba tal cual, y en lo demas se le pone el arreglo.
    if (g[1] != "published" && !any(grepl("windows_detached_process = FALSE,", code, fixed = TRUE)))
      code <- sub("cleanup = FALSE,$", "cleanup = FALSE, windows_detached_process = FALSE,", code)
    eval(parse(text = code), globalenv())
    ok <- nexus_update_launch_applier(file.path(data, "updates", g[2], "app"), getwd(), g[2], data, port = 7878L)
    writeLines(as.character(c(isTRUE(ok), attr(ok, "error"))), file.path(data, "launched.txt"))
    if (isTRUE(ok)) { Sys.sleep(1.5); quit(save = "no", status = 0, runLast = FALSE) }
  }
  Sys.sleep(0.5)
}
'@
Set-Content "$APP\run_app.R" $fake
$FROM = ([string](Get-Content "$APP\VERSION" -TotalCount 1)).Trim()
# Lo que el instalador y el alumno dejan junto a la app se queda; lo que la version
# nueva ya no trae se va.
New-Item -ItemType Directory -Force -Path "$APP\data", "$APP\installers" | Out-Null
Set-Content "$APP\data\mine.txt" "mine"; Set-Content "$APP\installers\r.txt" "r"; Set-Content "$APP\unins000.dat" "u"
Set-Content "$APP\R\gone_in_the_new_one.R" "x"

foreach ($pkg in "shiny", "bslib", "DBI", "RSQLite") {
  New-Item -ItemType Directory -Force -Path "$Lib\$pkg" | Out-Null
  Set-Content "$Lib\$pkg\DESCRIPTION" @("Package: $pkg", "Version: 1.0")
}
# Tambien como variables del usuario: lo que nace por WMI recibe esas, no las de aqui.
$vars = @{ R_LIBS_USER = $Lib; R_LIBS = $Lib; NEXUS_DATA_DIR = $DATA }
foreach ($k in $vars.Keys) {
  Set-Item "Env:$k" $vars[$k]; [Environment]::SetEnvironmentVariable($k, $vars[$k], "User")
}
$HOME_WIN = Join-Path $env:LOCALAPPDATA "NexusSR\window"
$LOG = Join-Path $env:LOCALAPPDATA "NexusSR\Logs\NexusSR_students.log"
# El instalador de paquetes, de mentira: aqui no se prueba.
Set-Content "$APP\install_core_packages.R" "cat('fake install\n')"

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
# Una lista de un elemento sale de una funcion como el elemento, y [0] seria su primera letra.
function First($f) { [string](Lines $f | Select-Object -First 1) }
function In-Log($t) { @(Lines $LOG | Where-Object { "$_".Contains($t) }).Count }
function Windows { @(Get-Process -Name "nexus-sr-window" -ErrorAction SilentlyContinue) }
function Starts { @(Lines "$DATA\r_starts.txt").Count }
function Serving {
  try { return ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:7878/nexus-live/heartbeat.txt").Content -split "`n")[1].Trim() } catch { return "" }
}
function Result { try { return (Get-Content "$UPD\last_update.json" -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null } }
function Dialogs { @(Get-Process -Name powershell, msg -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -like "*Nexus*" }) }
function Wait-For($what, $sec, [scriptblock]$ok) {
  $t = Get-Date
  while (((Get-Date) - $t).TotalSeconds -lt $sec) {
    if (& $ok) { Write-Host ("OK: {0} ({1:n0} s)" -f $what, ((Get-Date) - $t).TotalSeconds); return }
    Start-Sleep -Milliseconds 500
  }
  throw "FAILED: $what (after $sec s): windows $((Windows).Count), R starts $(Starts), serving '$(Serving)', result $(Result | ConvertTo-Json -Compress)"
}
# Un fallo aqui no para: que en una sola pasada se vean todos. Al final cuenta.
$script:Bad = 0
function Must($what, $cond) { if ($cond) { Write-Host "OK: $what" } else { $script:Bad++; Write-Host "FAILED: $what" } }
function Stage($ver, $winver) {
  $d = Join-Path $UPD "$ver\app"
  New-Item -ItemType Directory -Force -Path (Split-Path $d) | Out-Null
  Copy-Item -Recurse $Published $d
  Copy-Item (Resolve-Path $Launcher) "$d\Start_NexusSR_win.ps1" -Force
  Copy-Item (Resolve-Path $Applier) "$d\Apply_update_win.ps1" -Force
  New-Item -ItemType Directory -Force -Path "$d\window" | Out-Null
  Copy-Item (Resolve-Path $Exe) "$d\window\nexus-sr-window.exe" -Force
  Set-Content "$d\window\VERSION" $winver; Set-Content "$d\VERSION" $ver
  Set-Content "$d\run_app.R" $fake; Set-Content "$d\install_core_packages.R" "cat('fake install\n')"
  return $d
}
function Update($how, $ver) {
  if (Test-Path "$UPD\last_update.json") { Remove-Item "$UPD\last_update.json" }
  $script:shown = In-Log "Nexus SR is open in its own window"
  $script:web = In-Log "Opening the browser"
  $script:starts = Starts
  Set-Content "$DATA\go.txt" @($how, $ver)
}
function Shown { (In-Log "Nexus SR is open in its own window") -gt $script:shown }
function Settled($ver, $winver, $starts) {
  Start-Sleep -Seconds 3
  Must "$ver is what runs, once" ((Serving) -eq $ver -and (Starts) -eq ($script:starts + $starts))
  Write-Host "    windows $((Windows).Count) ($(Lines "$HOME_WIN\VERSION")), browser $((In-Log 'Opening the browser') - $script:web), dialogs $((Dialogs).Count) $((Dialogs).MainWindowTitle)"
  Must "one window ($winver), no browser, no error on screen" ((Windows).Count -eq 1 -and (First "$HOME_WIN\VERSION") -eq $winver -and
    (In-Log "Opening the browser") -eq $script:web -and (Dialogs).Count -eq 0)
}

try {
  Must "the published version has no window ($FROM)" (-not (Test-Path "$APP\window"))
  Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$APP\Start_NexusSR_win.ps1`""
  Wait-For "$FROM starts with its own launcher" 90 { (Serving) -eq $FROM }
  Start-Sleep -Seconds 4

  Write-Host "== 1. from $FROM"
  $null = Stage "9.1.0" "1.0.0"
  Update "published" "9.1.0"
  Wait-For "$FROM says whether it could start the updater" 60 { Test-Path "$DATA\launched.txt" }
  Start-Sleep -Seconds 1
  $said = @(Lines "$DATA\launched.txt")
  if ($said[0] -eq "FALSE") {
    # Lo que les pasa a los alumnos de la 1.13.0: no se actualiza, pero no pierden Nexus.
    Write-Host "NOTE: $FROM cannot start it here: $($said[1])"
    Start-Sleep -Seconds 5
    Must "it says so and stays open" ((Serving) -eq $FROM -and (Starts) -eq 1)
    Remove-Item "$DATA\launched.txt"
    Update "processx" "9.1.0"
  }
  Wait-For "updated and shown in the new window" 120 { (Result).ok -eq $true -and (Shown) }
  Settled "9.1.0" "1.0.0" 1
  Must "the result says from where to where" ((Result).from -eq $FROM -and (Result).to -eq "9.1.0")
  Must "what was next to the app is still there" ((Test-Path "$APP\data\mine.txt") -and (Test-Path "$APP\installers\r.txt") -and (Test-Path "$APP\unins000.dat"))
  Must "what the new version does not bring is gone" (-not (Test-Path "$APP\R\gone_in_the_new_one.R"))
  Must "the previous version is kept, the prepared one is not" ((First "$APP.old\VERSION") -eq $FROM -and -not (Test-Path "$UPD\9.1.0"))

  Write-Host "== 2. with the window open, without processx"
  $old = @(Windows)[0].Id
  $null = Stage "9.2.0" "1.0.1"
  Update "system2" "9.2.0"
  Wait-For "updated and shown in the new window" 120 { (Result).ok -eq $true -and (Shown) }
  Settled "9.2.0" "1.0.1" 1
  Must "it is not the old window" (@(Windows)[0].Id -ne $old)

  Write-Host "== 3. something holds back the window's .exe"
  $d = Stage "9.3.0" "1.0.2"
  $lock = [IO.File]::Open("$d\window\nexus-sr-window.exe", "Open", "ReadWrite", "None")
  # Que robocopy lo necesite: con otra fecha ya no es "el mismo fichero".
  (Get-Item "$APP\window\nexus-sr-window.exe").LastWriteTime = (Get-Date).AddDays(-9)
  Update "processx" "9.3.0"
  Wait-For "updated all the same, and shown" 120 { (Result).ok -eq $true -and (Shown) }
  $lock.Close()
  Must "the log says the window was not copied" (@(Lines "$UPD\apply.log" | Where-Object { $_ -like "*window could not be copied*" }).Count -gt 0)
  Settled "9.3.0" "1.0.1" 1      # la de antes, y sin pasar por la nueva
  Must "the app folder does not claim to bring the new window" (-not (Test-Path "$APP\window\VERSION"))

  Write-Host "== 4. the new version does not start"
  $d = Stage "9.4.0" "1.0.2"; Set-Content "$d\broken.txt" "x"
  Update "processx" "9.4.0"
  Wait-For "it says it failed, and 9.3.0 is back" 150 { (Result).ok -eq $false -and (Serving) -eq "9.3.0" }
  Settled "9.3.0" "1.0.1" 2
  Must "nothing of the failed one is left in the app" (-not (Test-Path "$APP\broken.txt") -and (First "$APP\VERSION") -eq "9.3.0")
  if ($script:Bad) { throw "$($script:Bad) checks failed" }
  Write-Host "ALL OK"
} finally {
  Write-Host "---- state"; Show-State @($LOG, "$UPD\apply.log", "$UPD\applier_out.log", "$UPD\applier_started.txt")
  Write-Host "---- launched"; Lines "$DATA\launched.txt" | ForEach-Object { Write-Host "    $_" }
  Write-Host "---- apply.log"; Lines "$UPD\apply.log" | ForEach-Object { Write-Host "    $_" }
  Write-Host "---- applier output"; Lines "$UPD\applier_out.log" | ForEach-Object { Write-Host "    $_" }
  Write-Host "---- R starts"; Lines "$DATA\r_starts.txt" | ForEach-Object { Write-Host "    $_" }
  Write-Host "---- launcher log"; Lines $LOG | ForEach-Object { Write-Host "    $_" }
  Windows | ForEach-Object { $_.Kill() }
  foreach ($k in $vars.Keys) { [Environment]::SetEnvironmentVariable($k, $null, "User") }
  Get-NetTCPConnection -LocalPort 7878 -State Listen -ErrorAction SilentlyContinue |
    ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
}
