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
        // Si a la ventana la abrió el actualizador, esto no va con este arranque.
        .env_remove("NEXUS_UPDATE_RELAUNCH")
        .env_remove("NEXUS_AFTER_UPDATE")
        .env_remove("NEXUS_NO_BROWSER")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
}

/// La carpeta de datos del alumno (la de rappdirs en R).
pub fn data_dir() -> PathBuf {
    env_path("HOME").join("Library/Application Support/NexusSR")
}

/// bash ejecutando uno de los dos guiones; no un `bash -c` que solo los nombra.
const LAUNCHER_PROCESS: &str = r"^([^ ]*/)?(ba|z)?sh [^-].*(Start_NexusSR\.command|Apply_update\.sh)";

/// ¿Hay otro lanzador, o el que aplica una actualización, en marcha?
pub fn launcher_running() -> bool {
    let mut c = Command::new("/usr/bin/pgrep");
    if let Ok(u) = env::var("USER") {
        c.args(["-u", &u]);
    }
    c.args(["-f", LAUNCHER_PROCESS])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|st| st.success())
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

// ---- confirm(), alert(), prompt() e imprimir -----------------------------------
// WKWebView se los pide a su «UI delegate» y el de wry no los tiene: sin esto,
// «¿Seguro que quieres borrar?» no aparecía y el botón no hacía nada, e imprimir
// tampoco. Se le añaden los métodos a su clase y se vuelve a asignar, porque WebKit
// apunta qué métodos hay en ese momento.
mod dialogs {
    use block2::Block;
    use objc2::{class, ffi, msg_send, rc::Retained, runtime::{AnyClass, AnyObject, Bool, Imp, Sel}, sel};
    use objc2_foundation::{NSPoint, NSRect, NSSize, NSString};
    use std::mem::transmute;

    type Obj = *mut AnyObject;
    const OK: isize = 1000;          // NSAlertFirstButtonReturn

    unsafe fn ask(message: Obj, cancel: bool, field: Option<&AnyObject>) -> bool {
        let alert: Retained<AnyObject> = msg_send![class!(NSAlert), new];
        let _: () = msg_send![&*alert, setMessageText: &*NSString::from_str("Nexus SR")];
        if !message.is_null() {
            let _: () = msg_send![&*alert, setInformativeText: message];
        }
        let ok = NSString::from_str(crate::tr("OK", "Aceptar"));
        let _: *mut AnyObject = msg_send![&*alert, addButtonWithTitle: &*ok];
        if cancel {
            let no = NSString::from_str(crate::tr("Cancel", "Cancelar"));
            let _: *mut AnyObject = msg_send![&*alert, addButtonWithTitle: &*no];
        }
        if let Some(f) = field {
            let _: () = msg_send![&*alert, setAccessoryView: f];
            let win: Obj = msg_send![&*alert, window];
            let _: () = msg_send![win, setInitialFirstResponder: f];
        }
        let r: isize = msg_send![&*alert, runModal];
        r == OK
    }

    unsafe extern "C-unwind" fn alert(_: Obj, _: Sel, _v: Obj, msg: Obj, _f: Obj, done: *mut Block<dyn Fn()>) {
        ask(msg, false, None);
        (*done).call(());
    }

    unsafe extern "C-unwind" fn confirm(_: Obj, _: Sel, _v: Obj, msg: Obj, _f: Obj, done: *mut Block<dyn Fn(Bool)>) {
        let yes = ask(msg, true, None);
        (*done).call((Bool::new(yes),));
    }

    unsafe extern "C-unwind" fn prompt(_: Obj, _: Sel, _v: Obj, msg: Obj, text: Obj, _f: Obj,
                                       done: *mut Block<dyn Fn(Obj)>) {
        let r = NSRect::new(NSPoint::new(0.0, 0.0), NSSize::new(300.0, 24.0));
        let field: Obj = msg_send![class!(NSTextField), alloc];
        let field: Obj = msg_send![field, initWithFrame: r];
        let Some(field) = Retained::from_raw(field) else { return (*done).call((std::ptr::null_mut(),)) };
        if !text.is_null() {
            let _: () = msg_send![&*field, setStringValue: text];
        }
        let yes = ask(msg, true, Some(&field));
        let out: Obj = if yes { msg_send![&*field, stringValue] } else { std::ptr::null_mut() };
        (*done).call((out,));
    }

    /// `print()` de una página o de un visor (iframe): la hoja de impresión de macOS.
    unsafe extern "C-unwind" fn print(_: Obj, _: Sel, view: Obj, frame: Obj, _size: NSSize, done: *mut Block<dyn Fn()>) {
        let can: Bool = msg_send![view, respondsToSelector: sel!(_printOperationWithPrintInfo:forFrame:)];
        if can.as_bool() {
            let info: Obj = msg_send![class!(NSPrintInfo), sharedPrintInfo];
            let op: Obj = msg_send![view, _printOperationWithPrintInfo: info, forFrame: frame];
            let win: Obj = msg_send![view, window];
            if !op.is_null() && !win.is_null() {
                let _: () = msg_send![op, setShowsPrintPanel: true];
                let _: () = msg_send![op, setShowsProgressPanel: true];
                let nil: Obj = std::ptr::null_mut();
                let _: () = msg_send![op, runOperationModalForWindow: win, delegate: nil,
                                      didRunSelector: None::<Sel>, contextInfo: std::ptr::null_mut::<std::ffi::c_void>()];
            }
        } else {
            crate::log("esta versión de macOS no deja imprimir desde la ventana");
        }
        (*done).call(());
    }

    pub unsafe fn install(view: &AnyObject) {
        let ui: Option<Retained<AnyObject>> = msg_send![view, UIDelegate];
        let Some(ui) = ui else { return crate::log("sin UI delegate: no habrá avisos de la página") };
        let cls = ui.class() as *const AnyClass as *mut AnyClass;
        let add = |s: Sel, f: Imp, types: &std::ffi::CStr| {
            if !ffi::class_addMethod(cls, s, f, types.as_ptr()).as_bool() {
                crate::log(&format!("no se pudo añadir {s}"));
            }
        };
        add(sel!(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:),
            transmute::<unsafe extern "C-unwind" fn(Obj, Sel, Obj, Obj, Obj, *mut Block<dyn Fn()>), Imp>(alert), c"v@:@@@@?");
        add(sel!(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:),
            transmute::<unsafe extern "C-unwind" fn(Obj, Sel, Obj, Obj, Obj, *mut Block<dyn Fn(Bool)>), Imp>(confirm), c"v@:@@@@?");
        add(sel!(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:),
            transmute::<unsafe extern "C-unwind" fn(Obj, Sel, Obj, Obj, Obj, Obj, *mut Block<dyn Fn(Obj)>), Imp>(prompt), c"v@:@@@@@?");
        add(sel!(_webView:printFrame:pdfFirstPageSize:completionHandler:),
            transmute::<unsafe extern "C-unwind" fn(Obj, Sel, Obj, Obj, NSSize, *mut Block<dyn Fn()>), Imp>(print),
            c"v@:@@{CGSize=dd}@?");
        let _: () = msg_send![view, setUIDelegate: None::<&AnyObject>];
        let _: () = msg_send![view, setUIDelegate: &*ui];
    }
}

pub fn page_dialogs(w: &tauri::WebviewWindow) {
    let _ = w.with_webview(|wv| unsafe {
        let view = wv.inner() as *mut objc2::runtime::AnyObject;
        if !view.is_null() {
            dialogs::install(&*view);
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
    let login = CheckMenuItemBuilder::with_id("login", tr("Open at Login", "Abrir al iniciar sesión"))
        .checked(login_enabled())
        .build(app)?;
    app.manage(LoginItem(login.clone()));
    let app_menu = SubmenuBuilder::new(app, "Nexus SR")
        .item(&PredefinedMenuItem::about(app, Some(tr("About Nexus SR", "Acerca de Nexus SR")), None)?)
        .separator()
        .item(&login)
        .separator()
        .item(&PredefinedMenuItem::hide(app, None)?)
        .item(&PredefinedMenuItem::hide_others(app, None)?)
        .item(&PredefinedMenuItem::show_all(app, None)?)
        .separator()
        .item(&PredefinedMenuItem::quit(app, Some(tr("Quit Nexus SR", "Salir de Nexus SR")))?)
        .build()?;
    // Sin el menú Edición, Cmd+C / Cmd+V no funcionan dentro de la ventana.
    let edit = SubmenuBuilder::new(app, tr("Edit", "Edición"))
        .undo()
        .redo()
        .separator()
        .cut()
        .copy()
        .paste()
        .select_all()
        .build()?;
    let view = SubmenuBuilder::new(app, tr("View", "Visualización"))
        .item(&MenuItemBuilder::with_id("zoom_in", tr("Zoom In", "Acercar")).accelerator("CmdOrCtrl+=").build(app)?)
        .item(&MenuItemBuilder::with_id("zoom_out", tr("Zoom Out", "Alejar")).accelerator("CmdOrCtrl+-").build(app)?)
        .item(&MenuItemBuilder::with_id("zoom_reset", tr("Actual Size", "Tamaño real")).accelerator("CmdOrCtrl+0").build(app)?)
        .separator()
        .item(&MenuItemBuilder::with_id("reload", tr("Reload", "Recargar")).accelerator("CmdOrCtrl+R").build(app)?)
        .separator()
        .item(&PredefinedMenuItem::fullscreen(app, Some(tr("Enter Full Screen", "Pantalla completa")))?)
        .build()?;
    let window = SubmenuBuilder::new(app, tr("Window", "Ventana"))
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

