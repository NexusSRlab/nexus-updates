# defender.ps1 - que dice Microsoft Defender de la ventana y de los lanzadores.
#
# GitHub trae Defender a medio gas (sin proteccion en tiempo real y con carpetas
# excluidas). Se enciende lo que deje encender, se actualizan sus firmas y se
# analiza cada fichero. Antes, el control: tiene que detectar el fichero de prueba
# EICAR; si no, un "limpio" no querria decir nada. ASCII puro.
param([Parameter(Mandatory = $true)][string[]]$Files, [switch]$After)
$ErrorActionPreference = "Continue"
if (-not $After) {
  $p = Get-MpPreference
  foreach ($e in @($p.ExclusionPath)) { if ($e) { Remove-MpPreference -ExclusionPath $e } }
  foreach ($e in @($p.ExclusionProcess)) { if ($e) { Remove-MpPreference -ExclusionProcess $e } }
  foreach ($e in @($p.ExclusionExtension)) { if ($e) { Remove-MpPreference -ExclusionExtension $e } }
  Set-MpPreference -DisableRealtimeMonitoring $false -DisableBehaviorMonitoring $false -DisableIOAVProtection $false -DisableScriptScanning $false -DisableArchiveScanning $false
  Set-MpPreference -MAPSReporting Advanced -CloudBlockLevel High -PUAProtection Enabled
  try { Update-MpSignature -ErrorAction Stop } catch { Write-Host "signatures: $($_.Exception.Message)" }
  Start-Sleep -Seconds 5
  # Al cambiar de motor el servicio se reinicia, y mientras no analiza nada.
  for ($i = 0; $i -lt 60; $i++) {
    $s = Get-MpComputerStatus -ErrorAction SilentlyContinue
    if ($s.RealTimeProtectionEnabled -and $s.AntivirusSignatureVersion) { break }
    Start-Sleep -Seconds 2
  }
}
$s = Get-MpComputerStatus
Write-Host "Defender: real time $($s.RealTimeProtectionEnabled), behaviour $($s.BehaviorMonitorEnabled), signatures $($s.AntivirusSignatureVersion) ($($s.AntivirusSignatureLastUpdated))"
$mp = Get-ChildItem "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1 -ExpandProperty FullName
if (-not $mp) { $mp = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe" }
function Scan($f) {
  # El codigo 2 es "hay amenazas" y tambien "no he podido": solo vale lo que dice.
  for ($i = 0; $i -lt 6; $i++) {
    $o = & $mp -Scan -ScanType 3 -File $f -DisableRemediation 2>&1 | Out-String
    $c = $LASTEXITCODE
    if ($o -notmatch 'Failed with hr|\[Failed\]') { break }
    Start-Sleep -Seconds 10
  }
  $v = "could not scan"
  if ($o -match 'found \d+ threat|Threat\s+information') { $v = "threat" } elseif ($c -eq 0 -and $o -match 'found no threats') { $v = "clean" }
  return @{ code = $c; out = $o; verdict = $v }
}
if (-not $After) {
  $t = Join-Path $env:TEMP "control_$(Get-Random).txt"
  $e = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$' + 'EICAR-STANDARD-ANTIVIRUS' + '-TEST-FILE!$H+H*'
  $held = $false
  try { [IO.File]::WriteAllText($t, $e); Start-Sleep -Seconds 3; $null = [IO.File]::ReadAllText($t) } catch { $held = $true }
  if ($held) { Write-Host "OK: control, stopped in real time" }
  else {
    $r = Scan $t
    if ($r.verdict -ne "threat") { Write-Host $r.out; throw "FAILED: control: Defender does not detect the test file (code $($r.code)); its verdict means nothing here" }
    Write-Host "OK: control, detected by the scan (not in real time)"
  }
  Remove-Item $t -Force -ErrorAction SilentlyContinue
}
$bad = $false
foreach ($f in $Files) {
  $full = (Resolve-Path $f).Path
  $r = Scan $full
  if ($r.verdict -eq "clean") { Write-Host "OK: clean, $(Split-Path $full -Leaf)" } else { $bad = $true; Write-Host "FAILED: $($r.verdict), $full (code $($r.code))"; Write-Host $r.out }
}
# Lo que haya parado por su cuenta, sin contar el control.
foreach ($d in @(Get-MpThreatDetection -ErrorAction SilentlyContinue)) {
  $res = "$($d.Resources)"
  if ($res -notlike "*control_*") { $bad = $true; Write-Host "FAILED: Defender acted on $res" }
}
if ($bad) { exit 1 }
exit 0
