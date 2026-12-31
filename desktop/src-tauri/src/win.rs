// Lo que solo existe en Windows: una sola ventana, inicio de sesión y lanzador.

use crate::*;
use std::{io, os::windows::process::CommandExt};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// En Windows la barra de título es la normal: no hay nada que añadir a la página.
pub const PAGE_SCRIPT: &str = "";

pub const LAUNCHER: &str = "Start_NexusSR_win.ps1";

pub fn log_path() -> PathBuf {
    env_path("LOCALAPPDATA").join("NexusSR").join("Logs").join("NexusSR_window.log")
}

/// Fuera de la carpeta de Nexus: Windows no deja cambiar un .exe en uso, y al
/// actualizar se sustituye esa carpeta entera.
pub fn window_home() -> PathBuf {
    env_path("LOCALAPPDATA").join("NexusSR").join("window")
}

pub fn default_app_dir() -> PathBuf {
    env_path("LOCALAPPDATA").join("Programs").join("Nexus SR")
}

/// El lanzador de siempre, sin consola, igual que lo abre «Nexus SR.vbs».
pub fn start_launcher(script: &Path, dir: &Path) -> io::Result<Child> {
    Command::new("powershell.exe")
        .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File"])
        .arg(script)
        .current_dir(dir)
        .env("NEXUS_FROM_WINDOW", "1")
        // Si a la ventana la abrió el actualizador, esto no va con este arranque.
        .env_remove("NEXUS_UPDATE_RELAUNCH")
        .env_remove("NEXUS_AFTER_UPDATE")
        .env_remove("NEXUS_NO_BROWSER")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
}

/// La carpeta de datos del alumno (la de rappdirs en R).
pub fn data_dir() -> PathBuf {
    env_path("LOCALAPPDATA").join("Nexus").join("NexusSR")
}

/// ¿Hay otro lanzador arrancando Nexus, instalando paquetes, o una actualización en
/// marcha? Un lanzador sigue vivo mientras lo esté R (y detrás de su aviso de error),
/// así que verlo no basta: cuenta si acaba de empezar o si su R es reciente.
pub fn launcher_running() -> bool {
    let q = "$p = @(Get-CimInstance Win32_Process); $now = Get-Date; \
             $l = @($p | Where-Object { $_.Name -match '^(powershell|pwsh)' -and $_.ProcessId -ne $PID -and \
               $_.CommandLine -match 'Start_NexusSR_win\\.ps1|Apply_update_win\\.ps1' }); \
             if ($l.Count -eq 0) { exit 1 } \
             if ($l | Where-Object { $_.CommandLine -match 'Apply_update_win|-InstallPackages' -or \
               ($now - $_.CreationDate).TotalSeconds -lt 120 }) { exit 0 } \
             if ($p | Where-Object { $_.Name -notmatch '^(powershell|pwsh)' -and $_.CommandLine -match 'run_app\\.R' -and \
               ($now - $_.CreationDate).TotalSeconds -lt 360 }) { exit 0 } \
             exit 1";
    Command::new("powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", q])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .status()
        .is_ok_and(|st| st.success())
}

pub fn open_url(url: &str) {
    let _ = Command::new("rundll32.exe").args(["url.dll,FileProtocolHandler", url]).spawn();
}

pub fn title_bar(b: Builder) -> Builder {
    b
}

/// Clic izquierdo abre la ventana; el menú sale con el derecho, como en cualquier
/// icono junto al reloj.
pub fn tray_icon(b: tauri::tray::TrayIconBuilder<tauri::Wry>) -> tauri::Result<tauri::tray::TrayIconBuilder<tauri::Wry>> {
    use tauri::tray::{MouseButton, MouseButtonState, TrayIconEvent};
    let img = tauri::image::Image::from_bytes(include_bytes!("../icons/32x32.png"))?;
    Ok(b.icon(img).show_menu_on_left_click(false).on_tray_icon_event(|tray, ev| {
        if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = ev {
            show_main(tray.app_handle());
        }
    }))
}

/// Abrir Nexus con la ventana ya abierta la trae al frente en vez de duplicarla.
pub fn single_instance(b: tauri::Builder<tauri::Wry>) -> tauri::Builder<tauri::Wry> {
    b.plugin(tauri_plugin_single_instance::init(|app, args, _cwd| {
        remember_app_dir(&args);
        if !args.iter().any(|a| a == "--hidden") {
            show_main(app);
        }
    }))
}

pub fn place_lights(_w: &tauri::WebviewWindow) {}
pub fn allow_pinch(_w: &tauri::WebviewWindow) {}
pub fn reset_pinch(_w: &tauri::WebviewWindow) {}
pub fn page_dialogs(_w: &tauri::WebviewWindow) {}      // WebView2 ya los trae

// ---- Abrir al iniciar sesión (oculta): la clave Run del usuario ----------------

const RUN_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_NAME: &str = "Nexus SR";

fn reg(args: &[&str]) -> io::Result<bool> {
    let st = Command::new("reg.exe")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .status()?;
    Ok(st.success())
}

pub fn login_enabled() -> bool {
    reg(&["query", RUN_KEY, "/v", RUN_NAME]).unwrap_or(false)
}

pub fn set_login(enabled: bool) -> io::Result<()> {
    let ok = if enabled {
        let cmd = format!("\"{}\" --hidden", env::current_exe()?.display());
        reg(&["add", RUN_KEY, "/v", RUN_NAME, "/t", "REG_SZ", "/d", &cmd, "/f"])?
    } else {
        !login_enabled() || reg(&["delete", RUN_KEY, "/v", RUN_NAME, "/f"])?
    };
    log(&format!("abrir al iniciar sesión: {}", if enabled { "activado" } else { "desactivado" }));
    if ok { Ok(()) } else { Err(io::Error::other("reg.exe")) }
}
