# Comprueba la ventana en un Windows de verdad, con un Nexus de mentira:
#   1. Con Nexus en marcha, lo muestra y escribe ready.txt.
#   2. Abrirla otra vez no crea una segunda.
#   3. Con Nexus apagado, llama ella al lanzador y acaba mostrandolo.
#   4. Cerrada (= oculta) y con Nexus apagado, reabrirla lo arranca otra vez.
#   5. Si el lanzador falla, no se queda esperando para siempre.
#   6. Con Nexus en marcha pero sin que su pagina llegue, no dice que se ve.
#   7. Si desinstalan Nexus, se cierra sola.
# Deja capturas de pantalla en -Shots para poder verla.
# No dice nada de Defender ni de Smart App Control: eso solo se ve en un equipo real.
# ASCII y PowerShell 5.1, como los lanzadores.
param([Parameter(Mandatory = $true)][string]$Exe, [string]$Shots = "")
$ErrorActionPreference = "Stop"
$Exe = (Resolve-Path $Exe).Path
$work = Join-Path $env:TEMP ("nxwin_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$site = Join-Path $work "site"; $app = Join-Path $work "app dir"; $winHome = Join-Path $work "home"
New-Item -ItemType Directory -Force -Path $site, $app, $winHome | Out-Null
$port = 7893
$env:NEXUS_WINDOW_HOME = $winHome
$ready = Join-Path $winHome "ready.txt"
$name = [IO.Path]::GetFileNameWithoutExtension($Exe)
$hits = Join-Path $work "hits.txt"

# La ventana de verdad, por su titulo: MainWindowHandle tambien da las auxiliares.
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Win {
  [StructLayout(LayoutKind.Sequential)] public struct R { public int L, T, Rt, B; }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(IntPtr cls, string title);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
}
"@
function Nexus-Window { [Win]::FindWindow([IntPtr]::Zero, "Nexus SR") }
function Assert-Visible($what) {
  $h = Nexus-Window
  if ($h -eq [IntPtr]::Zero -or -not [Win]::IsWindowVisible($h)) { throw "FAILED: ${what}: no visible window" }
  $q = New-Object Win+R; [void][Win]::GetWindowRect($h, [ref]$q)
  $a = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  if ($q.L -lt $a.Left - 12 -or $q.T -lt $a.Top - 12 -or $q.Rt -gt $a.Right + 12 -or $q.B -gt $a.Bottom + 12) {
    throw "FAILED: ${what}: the window ($($q.L),$($q.T) - $($q.Rt),$($q.B)) does not fit in $a"
  }
  Write-Host "OK: ${what}: visible, $($q.Rt - $q.L)x$($q.B - $q.T) in $($a.Width)x$($a.Height)"
}
function Shot($n) {
  if (-not $Shots) { return }
  try {
    New-Item -ItemType Directory -Force -Path $Shots | Out-Null
    $b = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object Drawing.Bitmap $b.Width, $b.Height
    [Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size)
    $bmp.Save((Join-Path $Shots "$n.png"))
  } catch { Write-Host "no screenshot: $($_.Exception.Message)" }
}
function Assert-Loaded($what) {      # ready.txt no basta: que haya pedido la pagina
  if (-not (Test-Path $hits)) { throw "FAILED: ${what}: the page was never requested" }
  Remove-Item $hits
}

Set-Content -Path (Join-Path $site "nexus-alive.txt") -Value "Nexus SR" -Encoding ASCII
Set-Content -Path (Join-Path $site "index.html") -Value "<html><title>t</title><body>Nexus</body></html>" -Encoding ASCII
$py = (Get-Command python).Source
$serve = Join-Path $work "serve.py"
Set-Content -Path $serve -Encoding ASCII -Value @(
  "import http.server, sys, os",
  "os.chdir(sys.argv[2])",
  "class H(http.server.SimpleHTTPRequestHandler):",
  "    def do_GET(self):",
  "        if self.path == '/': open(sys.argv[3], 'a').write('/\n')",
  "        if self.path == '/' and os.path.exists('../blank'): self.close_connection = True; return",
  "        super().do_GET()",
  "    def end_headers(self): self.send_header('Cache-Control', 'no-store'); super().end_headers()",
  "    def log_message(self, *a): pass",
  "http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()")
# El lanzador de mentira: sirve la carpeta, como haria R.
Set-Content -Path (Join-Path $app "Start_NexusSR_win.ps1") -Encoding ASCII -Value @(
  "Set-Content -Path '$work\called.txt' -Value `$env:NEXUS_FROM_WINDOW",
  "if (Test-Path '$work\broken') { exit 1 }",
  "& '$py' '$serve' $port '$site' '$hits'")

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
  $srv = Start-Process $py -ArgumentList "`"$serve`" $port `"$site`" `"$hits`"" -PassThru -WindowStyle Hidden
  Start-Sleep -Seconds 2
  $a = "--port $port --app-dir `"$app`""
  Start-Process $Exe -ArgumentList $a
  Wait-Ready "shows a running Nexus" 60
  Assert-Loaded "first open"; Assert-Visible "first open"
  Start-Sleep -Seconds 1; Shot "1-nexus"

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
  Assert-Loaded "start by itself"; Assert-Visible "start by itself"

  # Cerrar = ocultar; con Nexus apagado, reabrir pasa por la pantalla de arranque.
  [void][Win]::PostMessage((Nexus-Window), 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
  Start-Sleep -Seconds 2
  if ([Win]::IsWindowVisible((Nexus-Window))) { throw "FAILED: closing did not hide it" }
  if ((Windows-Open) -ne 1) { throw "FAILED: closing ended the program" }
  Stop-Server; Start-Sleep -Seconds 2
  Remove-Item $ready, "$work\called.txt"
  Start-Process $Exe
  Start-Sleep -Seconds 4; Shot "2-splash"
  Wait-Ready "reopening it starts Nexus again" 60
  if (-not (Test-Path "$work\called.txt")) { throw "FAILED: the launcher was not called again" }
  Assert-Loaded "reopen"; Assert-Visible "reopen"

  # Un lanzador que falla: el error se ve, y al arreglarlo vuelve a intentarlo.
  Set-Content "$work\broken" "1"
  Stop-Server; Start-Sleep -Seconds 2
  Remove-Item $ready, "$work\called.txt"
  Start-Process $Exe
  for ($i = 0; $i -lt 40 -and -not (Select-String -Quiet "closed before" (Join-Path $winHome "window.log")); $i++) { Start-Sleep 1 }
  if ($i -ge 40) { throw "FAILED: a failing launcher is not reported" }
  Write-Host "OK: a failing launcher is reported ($i s)"; Start-Sleep 1; Shot "3-failed"
  Remove-Item "$work\broken"
  Start-Process $Exe
  Wait-Ready "opening it again retries" 60

  # Nexus contesta, pero a la ventana no le llega la pagina (un filtro, por ejemplo):
  # si dijera que se ve, el lanzador no abriria el navegador.
  Get-Process -Name $name | Stop-Process -Force
  Start-Sleep -Seconds 1
  Set-Content "$work\blank" "1"; Remove-Item $ready; Remove-Item $hits -ErrorAction SilentlyContinue
  Start-Process $Exe -ArgumentList $a
  Start-Sleep -Seconds 15
  Assert-Loaded "blank page"
  if (Test-Path $ready) { throw "FAILED: it says Nexus is showing and it is not" }
  Write-Host "OK: a page that never arrives does not count as shown"
  Remove-Item "$work\blank"
  Start-Process $Exe -ArgumentList $a
  Wait-Ready "opening it again loads it" 30

  Remove-Item "$app\Start_NexusSR_win.ps1"
  for ($i = 0; $i -lt 120 -and (Windows-Open) -gt 0; $i++) { Start-Sleep 1 }
  if ($i -ge 120) { throw "FAILED: Nexus was uninstalled and the window is still there" }
  Write-Host "OK: with Nexus uninstalled it closes by itself ($i s)"
  Write-Host "All good."
} finally {
  Write-Host "---- window log"
  Get-Content (Join-Path $winHome "window.log") -ErrorAction SilentlyContinue
  Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force
  Stop-Server
}
