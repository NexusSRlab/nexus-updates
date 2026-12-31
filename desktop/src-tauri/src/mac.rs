// Lo que solo existe en macOS: menús, semáforo, LaunchAgent y arrancar R.

use crate::*;
use std::{fs::File, io, os::unix::process::CommandExt};

pub const PAGE_SCRIPT: &str = include_str!("page_mac.js");

pub fn log_path() -> PathBuf {
    env_path("HOME").join("Library/Logs/NexusSR_window.log")
}

/// Fuera de la carpeta de Nexus y de la de datos: actualizar cambia la primera
/// entera, y la segunda es del alumno.
pub fn window_home() -> PathBuf {
    env_path("HOME").join("Library/Application Support/NexusSR-window")
}

pub fn default_app_dir() -> PathBuf {
    env_path("HOME").join("Library/Application Support/NexusSR-runtime")
}

pub const LAUNCHER: &str = "Start_NexusSR.command";

/// El lanzador de siempre, en su propio grupo: cerrar la ventana no lo mata.
pub fn start_launcher(script: &Path, dir: &Path) -> io::Result<Child> {
    Command::new("/bin/bash")
        .arg(script)
        .current_dir(dir)
        .env("NEXUS_FROM_WINDOW", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
}

pub fn open_url(url: &str) {
    let _ = Command::new("/usr/bin/open").arg(url).spawn();
}

/// Barra de título integrada: sin franja blanca, el semáforo flota sobre la
/// barra oscura de Nexus.
pub fn title_bar(b: Builder) -> Builder {
    b.title_bar_style(tauri::TitleBarStyle::Overlay).hidden_title(true)
}

pub fn tray_icon(b: tauri::tray::TrayIconBuilder<tauri::Wry>) -> tauri::Result<tauri::tray::TrayIconBuilder<tauri::Wry>> {
    let img = tauri::image::Image::from_bytes(include_bytes!("../icons/tray.png"))?;
    Ok(b.icon_templated(img).show_menu_on_left_click(true))
}

// ---- Zoom con el trackpad -------------------------------------------------------
// Pellizcar con dos dedos acerca una zona (como en Safari), sin recolocar la
// página; doble toque con dos dedos acerca y vuelve. WKWebView lo trae apagado
// (allowsMagnification). Cmd+0 lo devuelve a 1 junto con el zoom de la página.
pub fn allow_pinch(w: &tauri::WebviewWindow) {
    let _ = w.with_webview(|wv| unsafe {
        let view = wv.inner() as *mut objc2::runtime::AnyObject;
        if !view.is_null() {
            let _: () = objc2::msg_send![&*view, setAllowsMagnification: true];
        }
    });
}

pub fn reset_pinch(w: &tauri::WebviewWindow) {
    let _ = w.with_webview(|wv| unsafe {
        let view = wv.inner() as *mut objc2::runtime::AnyObject;
        if !view.is_null() {
            let _: () = objc2::msg_send![&*view, setMagnification: 1.0f64];
        }
    });
}

// ---- Semáforo de macOS sobre la barra de Nexus --------------------------------
// Tauri lo coloca al crear la ventana, pero macOS lo devuelve a su sitio al
// mostrarla o redimensionarla y la recolocación de Tauri no vuelve a correr
// (la vista que la haría queda tapada por la página). Se coloca aquí, en cada
// uno de esos momentos. Mismo cálculo que wry (inset_traffic_lights).
const LIGHTS_X: f64 = 18.0;
const LIGHTS_Y: f64 = 25.0;

pub fn place_lights(w: &tauri::WebviewWindow) {
    let w2 = w.clone();
    let _ = w.run_on_main_thread(move || {
        use objc2_app_kit::{NSWindow, NSWindowButton};
        let Ok(ptr) = w2.ns_window() else { return };
        if ptr.is_null() {
            return;
        }
        unsafe {
            let window: &NSWindow = &*(ptr as *const NSWindow);
            let (Some(close), Some(mini)) = (
                window.standardWindowButton(NSWindowButton::CloseButton),
                window.standardWindowButton(NSWindowButton::MiniaturizeButton),
            ) else {
                return;
            };
            let zoom = window.standardWindowButton(NSWindowButton::ZoomButton);
            let Some(container) = close.superview().and_then(|v| v.superview()) else { return };
            let close_rect = close.frame();
            let h = close_rect.size.height + LIGHTS_Y;
            let mut bar = container.frame();
            bar.size.height = h;
            bar.origin.y = window.frame().size.height - h;
            container.setFrame(bar);
            let space = mini.frame().origin.x - close_rect.origin.x;
            let mut buttons = vec![close, mini];
            if let Some(z) = zoom {
                buttons.push(z);
            }
            for (i, b) in buttons.into_iter().enumerate() {
                let mut r = b.frame();
                r.origin.x = LIGHTS_X + i as f64 * space;
                b.setFrameOrigin(r.origin);
            }
        }
    });
}

pub fn build_menu(app: &tauri::AppHandle) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    use tauri::menu::{CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder, PredefinedMenuItem, SubmenuBuilder};
    let login = CheckMenuItemBuilder::with_id("login", "Open at Login")
        .checked(login_enabled())
        .build(app)?;
    app.manage(LoginItem(login.clone()));
    let app_menu = SubmenuBuilder::new(app, "Nexus SR")
        .item(&PredefinedMenuItem::about(app, Some("About Nexus SR"), None)?)
        .separator()
        .item(&login)
        .separator()
        .item(&PredefinedMenuItem::hide(app, None)?)
        .item(&PredefinedMenuItem::hide_others(app, None)?)
        .item(&PredefinedMenuItem::show_all(app, None)?)
        .separator()
        .item(&PredefinedMenuItem::quit(app, Some("Quit Nexus SR"))?)
        .build()?;
    // Sin el menú Edición, Cmd+C / Cmd+V no funcionan dentro de la ventana.
    let edit = SubmenuBuilder::new(app, "Edit")
        .undo()
        .redo()
        .separator()
        .cut()
        .copy()
        .paste()
        .select_all()
        .build()?;
    let view = SubmenuBuilder::new(app, "View")
        .item(&MenuItemBuilder::with_id("zoom_in", "Zoom In").accelerator("CmdOrCtrl+=").build(app)?)
        .item(&MenuItemBuilder::with_id("zoom_out", "Zoom Out").accelerator("CmdOrCtrl+-").build(app)?)
        .item(&MenuItemBuilder::with_id("zoom_reset", "Actual Size").accelerator("CmdOrCtrl+0").build(app)?)
        .separator()
        .item(&MenuItemBuilder::with_id("reload", "Reload").accelerator("CmdOrCtrl+R").build(app)?)
        .separator()
        .item(&PredefinedMenuItem::fullscreen(app, None)?)
        .build()?;
    let window = SubmenuBuilder::new(app, "Window")
        .minimize()
        .maximize()
        .separator()
        .close_window()
        .build()?;
    MenuBuilder::new(app).items(&[&app_menu, &edit, &view, &window]).build()
}


// ---- La carcasa de desarrollo: R propio ----------------------------------------
// Con --own-r (o NEXUS_DESKTOP_OWN_R=1) no usa el lanzador: arranca el run_app.R
// de esta copia del repo y lo apaga al salir. Los alumnos no pasan por aquí.

/// Una app de macOS no hereda el PATH de la terminal: se buscan las rutas
/// habituales de R, como hace Start_NexusSR.command.
pub fn find_rscript() -> Option<PathBuf> {
    if let Ok(p) = env::var("NEXUS_RSCRIPT") {
        if !p.is_empty() {
            return Some(PathBuf::from(p));
        }
    }
    [
        "/Library/Frameworks/R.framework/Resources/bin/Rscript",
        "/opt/homebrew/bin/Rscript",
        "/usr/local/bin/Rscript",
        "/usr/bin/Rscript",
    ]
    .iter()
    .map(PathBuf::from)
    .find(|p| p.is_file())
}

pub fn start_r(dir: &Path, rscript: &Path) -> std::io::Result<Child> {
    let out = File::options().create(true).append(true).open(log_path())?;
    let err = out.try_clone()?;
    Command::new(rscript)
        .arg("run_app.R")
        .current_dir(dir)
        .env("SHINY_PORT", port().to_string())
        .env("NEXUS_UPDATE_RELAUNCH", "1") // que run_app.R no abra Safari
        // La barra por fases (F-0135) en la carcasa, salvo que se pida otra cosa.
        .env("NEXUS_PHASE_NAV", env::var("NEXUS_PHASE_NAV").unwrap_or_else(|_| "1".into()))
        .env("LANG", "en_US.UTF-8")
        .env("LC_ALL", "en_US.UTF-8")
        .env("RENV_CONFIG_AUTOLOADER_ENABLED", "FALSE")
        .stdin(Stdio::null())
        .stdout(Stdio::from(out))
        .stderr(Stdio::from(err))
        .process_group(0) // su propio grupo: al salir se apaga R y lo que lance
        .spawn()
}

/// Apaga el R que arrancó la carcasa: primero con cortesía a todo su grupo,
/// y si no se va, a la fuerza.
pub fn stop_r(app: &tauri::AppHandle) {
    let Some(mut child) = app.state::<RServer>().0.lock().unwrap().take() else {
        return;
    };
    let pid = child.id();
    log(&format!("apagando R (pid {pid})"));
    let _ = Command::new("kill").args(["-TERM", &format!("-{pid}")]).status();
    for _ in 0..30 {
        if matches!(child.try_wait(), Ok(Some(_))) {
            return;
        }
        thread::sleep(Duration::from_millis(100));
    }
    let _ = Command::new("kill").args(["-KILL", &format!("-{pid}")]).status();
    let _ = child.kill();
}

// ---- Abrir al iniciar sesión (oculta) -----------------------------------------
// Un LaunchAgent propio en ~/Library/LaunchAgents: al entrar en el Mac lanza la
// carcasa con --hidden, R arranca por detrás y abrir Nexus después es instantáneo.
// Se activa y desactiva desde el menú «Nexus SR → Open at Login».

const LOGIN_LABEL: &str = "org.nexussr.window.login";

pub fn login_plist() -> PathBuf {
    env_path("HOME").join("Library/LaunchAgents").join(format!("{LOGIN_LABEL}.plist"))
}

pub fn login_enabled() -> bool {
    login_plist().is_file()
}

pub fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

pub fn set_login(enabled: bool) -> std::io::Result<()> {
    let f = login_plist();
    if !enabled {
        if f.exists() {
            fs::remove_file(&f)?;
        }
        log("abrir al iniciar sesión: desactivado");
        return Ok(());
    }
    let exe = env::current_exe()?;
    if let Some(d) = f.parent() {
        fs::create_dir_all(d)?;
    }
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{LOGIN_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{}</string>
    <string>--hidden</string>{own}
  </array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
"#,
        xml_escape(&exe.display().to_string()),
        own = if own_r() { "<string>--own-r</string>" } else { "" }
    );
    fs::write(&f, plist)?;
    log(&format!("abrir al iniciar sesión: activado ({})", f.display()));
    Ok(())
}

