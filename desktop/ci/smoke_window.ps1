# Comprueba la ventana en un Windows de verdad, con un Nexus de mentira:
#   1. Con Nexus en marcha, lo muestra y escribe ready.txt.
#   2. Abrirla otra vez no crea una segunda.
#   3. Con Nexus apagado, llama ella al lanzador y acaba mostrandolo.
# No dice nada de Defender ni de Smart App Control: eso solo se ve en un equipo real.
# ASCII y PowerShell 5.1, como los lanzadores.
param([Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"
$Exe = (Resolve-Path $Exe).Path
$work = Join-Path $env:TEMP ("nxwin_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$site = Join-Path $work "site"; $app = Join-Path $work "app dir"; $winHome = Join-Path $work "home"
New-Item -ItemType Directory -Force -Path $site, $app, $winHome | Out-Null
$port = 7893
$env:NEXUS_WINDOW_HOME = $winHome
$ready = Join-Path $winHome "ready.txt"
$name = [IO.Path]::GetFileNameWithoutExtension($Exe)

Set-Content -Path (Join-Path $site "nexus-alive.txt") -Value "Nexus SR" -Encoding ASCII
Set-Content -Path (Join-Path $site "index.html") -Value "<html><title>t</title><body>Nexus</body></html>" -Encoding ASCII
$py = (Get-Command python).Source
# El lanzador de mentira: sirve la carpeta, como haria R.
Set-Content -Path (Join-Path $app "Start_NexusSR_win.ps1") -Encoding ASCII -Value @(
  "Set-Content -Path '$work\called.txt' -Value `$env:NEXUS_FROM_WINDOW",
  "& '$py' -m http.server $port --bind 127.0.0.1 --directory '$site'")

function Wait-Ready($what, $secs) {
  for ($i = 0; $i -lt $secs * 2; $i++) {
    if (Test-Path $ready) { Write-Host "OK: $what ($([int]($i / 2)) s)"; return }
    Start-Sleep -Milliseconds 500
  }
  throw "FAILED: $what"
}
function Windows-Open { @(Get-Process -Name $name -ErrorAction SilentlyContinue).Count }
function Stop-Server {
  Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
    ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
}

try {
  $srv = Start-Process $py -ArgumentList "-m http.server $port --bind 127.0.0.1 --directory `"$site`"" -PassThru -WindowStyle Hidden
  Start-Sleep -Seconds 2
  $a = "--port $port --app-dir `"$app`""
  Start-Process $Exe -ArgumentList $a
  Wait-Ready "shows a running Nexus" 60
  $w = Get-Process -Name $name | Select-Object -First 1
  if ($w.MainWindowHandle -eq 0) { throw "FAILED: there is no visible window" }

  Remove-Item $ready
  Start-Process $Exe -ArgumentList $a
  Wait-Ready "opening it again brings the same one back" 30
  Start-Sleep -Seconds 2
  if ((Windows-Open) -ne 1) { throw "FAILED: $(Windows-Open) windows open, expected 1" }
  if ((Get-Content (Join-Path $winHome "app_dir.txt")) -ne $app) { throw "FAILED: app folder not remembered" }

  Get-Process -Name $name | Stop-Process -Force
  Stop-Server; Start-Sleep -Seconds 2
  Remove-Item $ready
  Start-Process $Exe -ArgumentList "--port $port"      # sin --app-dir: usa la recordada
  Wait-Ready "starts Nexus by itself when it is off" 60
  if ((Get-Content "$work\called.txt") -ne "1") { throw "FAILED: the launcher was not told who called it" }
  Write-Host "All good."
} finally {
  Write-Host "---- window log"
  Get-Content (Join-Path $winHome "window.log") -ErrorAction SilentlyContinue
  Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force
  Stop-Server
}
