# smoke_launcher.ps1 - el lanzador de Windows, con la ventana de verdad.
#
# Ejecuta el bloque open-nexus de Start_NexusSR_win.ps1 (Windows PowerShell 5.1, el
# que tienen los alumnos) contra un Nexus de mentira y comprueba que:
#   1. instala la ventana del paquete y ensena Nexus en ella, sin navegador;
#   2. con el ajuste en "browser" abre el navegador y no la ventana;
#   3. si la ventana no puede ensenarlo, sale el navegador, y a la segunda ya no
#      se intenta;
#   4. tras actualizar cambia la ventana abierta por la nueva, y no abre pestanas.
# El navegador no se abre: Start-Process se cambia por uno que lo apunta.
# ASCII puro, como el lanzador.
param([Parameter(Mandatory = $true)][string]$Launcher, [Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"

$text = [IO.File]::ReadAllText((Resolve-Path $Launcher), [Text.Encoding]::Default)
$errors = $null; $tokens = $null
[Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors) | Out-Null
if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Host "$($_.Extent.StartLineNumber): $($_.Message)" }; throw "FAILED: the launcher does not parse" }
$a = $text.IndexOf("# >>> open-nexus"); $b = $text.IndexOf("# <<< open-nexus")
if ($a -lt 0 -or $b -lt $a) { throw "FAILED: no open-nexus block" }

$work = Join-Path $env:TEMP "nxlau_$(Get-Random)"
$DIR = Join-Path $work "Nexus SR app"          # con espacio, como la de verdad
$site = Join-Path $work "site"
New-Item -ItemType Directory -Force -Path (Join-Path $DIR "window"), $site, (Join-Path $work "data") | Out-Null
Set-Content "$site\index.html" "<html><body>Nexus</body></html>"
Set-Content "$site\nexus-alive.txt" "Nexus SR"
Copy-Item (Resolve-Path $Exe) "$DIR\window\nexus-sr-window.exe"
Set-Content "$DIR\window\VERSION" "1.0.0"
$env:NEXUS_WINDOW_HOME = Join-Path $work "home"
$env:NEXUS_DATA_DIR = Join-Path $work "data"
$SHINY_PORT = 7893
$script:Relaunching = $false; $script:FromWindow = $false; $script:AfterUpdate = $false
$script:Web = @()
function Log($m) { Write-Host "    $m" }
function Start-Process {
  if ($args.Count -eq 1 -and ([string]$args[0]) -like "http*") { $script:Web += $args[0]; return }
  Microsoft.PowerShell.Management\Start-Process @args
}
. ([scriptblock]::Create($text.Substring($a, $b - $a)))

function Expect($what, $windows, $web) {
  $n = @(Get-NexusWindow).Count
  if ($n -ne $windows -or $script:Web.Count -ne $web) { throw "FAILED: ${what}: windows $n (expected $windows), browser $($script:Web.Count) (expected $web)" }
  Write-Host "OK: $what"; $script:Web = @()
}
$py = (Get-Command python).Source
$srv = Microsoft.PowerShell.Management\Start-Process -FilePath $py -PassThru -WindowStyle Hidden `
  -ArgumentList "-m http.server $SHINY_PORT --bind 127.0.0.1 --directory `"$site`""
try {
  Start-Sleep -Seconds 2
  Open-Nexus; Expect "shows Nexus in its window" 1 0
  if ((Read-Word "$WIN_HOME\VERSION") -ne "1.0.0") { throw "FAILED: version not written" }
  $first = (Get-NexusWindow)[0].Id
  Open-Nexus; Expect "opening it again keeps the same window" 1 0
  if ((Get-NexusWindow)[0].Id -ne $first) { throw "FAILED: it opened another window" }

  Set-Content "$DIR\window\VERSION" "1.0.1"
  $script:AfterUpdate = $true
  Open-Nexus; Expect "after an update the new window takes over" 1 0
  if ((Read-Word "$WIN_HOME\VERSION") -ne "1.0.1" -or (Get-NexusWindow)[0].Id -eq $first) { throw "FAILED: not replaced after the update" }
  $script:AfterUpdate = $false

  $script:FromWindow = $true; Open-Nexus; Expect "called by the window, it opens nothing" 1 0; $script:FromWindow = $false

  Set-Content "$env:NEXUS_DATA_DIR\.open_in" "browser"
  Open-Nexus; Expect "the setting closes the window and opens the browser" 0 1
  $script:ClosedWindow = $false; $script:AfterUpdate = $true
  Open-Nexus; Expect "after an update asked from a browser tab, no second tab" 0 0
  $script:AfterUpdate = $false
  Remove-Item "$env:NEXUS_DATA_DIR\.open_in"

  # Nexus deja de responder: la ventana no puede ensenarlo. Con el "ventana que no
  # llega" y con el "exe que Windows no deja abrir".
  $srv.Kill(); $null = $srv.WaitForExit(5000); $WIN_WAIT_SEC = 6
  $script:ClosedWindow = $false; $script:AfterUpdate = $true
  Open-Nexus; Expect "the same when the new window does not show it" 0 0
  $script:AfterUpdate = $false; Remove-Item $WIN_FAILED
  Open-Nexus; Expect "a window that shows nothing gives way to the browser" 0 1
  Set-Content "$DIR\window\nexus-sr-window.exe" "not a program"
  Copy-Item "$DIR\window\nexus-sr-window.exe" $WIN_EXE -Force
  Open-Nexus; Expect "a window Windows refuses to open gives way to the browser" 0 1
  $t = Get-Date
  Open-Nexus; Expect "after two failures it goes straight to the browser" 0 1
  if (((Get-Date) - $t).TotalSeconds -gt 3) { throw "FAILED: it kept trying" }

  # Se pide actualizar desde la ventana y la nueva no abre: no puede quedar nada.
  Copy-Item (Resolve-Path $Exe) $WIN_EXE -Force
  Remove-Item $WIN_FAILED
  $null = Microsoft.PowerShell.Management\Start-Process $WIN_EXE -WorkingDirectory $WIN_HOME -PassThru -ArgumentList "--port $SHINY_PORT"
  Start-Sleep -Seconds 3
  Set-Content "$DIR\window\VERSION" "1.0.2"
  $script:ClosedWindow = $false; $script:AfterUpdate = $true
  Open-Nexus; Expect "an update from the window whose new window fails opens the browser" 0 1
} finally {
  if (-not $srv.HasExited) { $srv.Kill() }
  Close-NexusWindow (Get-NexusWindow)
  try { Get-Content "$WIN_HOME\window.log" | ForEach-Object { Write-Host "    log: $_" } } catch {}
}
