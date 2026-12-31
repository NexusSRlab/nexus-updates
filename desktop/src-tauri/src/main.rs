// La ventana propia de Nexus SR (F-0134).
//
// Sustituye al navegador, no al lanzador. Buscar e instalar R, los paquetes y los
// errores siguen siendo cosa de Start_NexusSR.command / Start_NexusSR_win.ps1:
//   1. El lanzador arranca Nexus y abre esta ventana con --port y --app-dir.
//   2. La ventana espera a que /nexus-alive.txt responda y muestra Nexus. Cuando la
//      página dice que se ve (page.js) escribe ready.txt: si el lanzador no lo ve, abre el navegador.
//   3. Si se abre sola (Dock, barra de tareas, inicio de sesión) y Nexus está
//      apagado, llama ella al lanzador.
//   4. Cerrarla la oculta; salir no mata R: sin nadie conectado, Nexus se apaga
//      solo al acabar su período de gracia.
// Con --own-r (la carcasa de desarrollo) arranca y apaga su propio R.
// La página de Nexus solo puede mover la ventana, cambiar el zoom y decir que se ve
// (capabilities).

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::{
    env,
    fs::{self, OpenOptions},
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{atomic::{AtomicBool, Ordering}, Mutex},
    thread,
    time::{Duration, Instant},
};
use tauri::{Manager, RunEvent, Url};

#[cfg(target_os = "macos")]
#[path = "mac.rs"]
mod sys;
#[cfg(windows)]
#[path = "win.rs"]
mod sys;

pub type Builder<'a> = tauri::WebviewWindowBuilder<'a, tauri::Wry, tauri::AppHandle>;

pub fn env_path(name: &str) -> PathBuf {
    env::var_os(name).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or_else(env::temp_dir)
}

/// Lo que sigue a `--nombre` en la línea de órdenes.
fn arg(name: &str) -> Option<String> {
    let mut it = env::args().skip(1);
    while let Some(a) = it.next() {
        if a == name {
            return it.next();
        }
    }
    None
}

fn flag(name: &str) -> bool {
    env::args().skip(1).any(|a| a == name)
}

/// La carcasa de desarrollo: R propio en el 7870, para convivir con el de siempre.
pub fn own_r() -> bool {
    cfg!(target_os = "macos") && (flag("--own-r") || env::var("NEXUS_DESKTOP_OWN_R").is_ok_and(|v| v == "1"))
}

pub fn port() -> u16 {
    arg("--port").or_else(|| env::var("NEXUS_DESKTOP_PORT").ok()).and_then(|p| p.parse().ok())
        .unwrap_or(if own_r() { 7870 } else { 7878 })
}

/// Lo que la ventana puede pasar oculta antes de que la app salga sola (y con ella
/// Nexus): los minutos que el alumno haya puesto en ⚙️ «Seguir en marcha tras
/// cerrar», y 3 horas si no lo ha tocado. NEXUS_IDLE_MINUTES solo para probarlo.
fn idle_limit() -> Duration {
    let chosen = env::var("NEXUS_IDLE_MINUTES").ok()
        .or_else(|| fs::read_to_string(sys::data_dir().join(".shutdown_grace_min")).ok())
        .and_then(|m| m.trim().parse::<u64>().ok());
    Duration::from_secs(chosen.map_or(3 * 3600, |m| m * 60))
}

/// Desde cuándo está oculta la ventana (None = visible).
struct HiddenSince(Mutex<Option<Instant>>);

/// La primera vez el lanzador instala los paquetes de R: 10-25 min, y a veces más.
const LAUNCHER_TIMEOUT: Duration = Duration::from_secs(60 * 60);
const BOOT_TIMEOUT: Duration = Duration::from_secs(240);

/// El R de la carcasa de desarrollo (None en todos los demás casos).
pub struct RServer(pub Mutex<Option<Child>>);

/// La dirección de la pantalla de arranque, para poder volver a ella.
struct Splash(Mutex<Option<Url>>);

/// Un arranque cada vez.
static BOOTING: AtomicBool = AtomicBool::new(false);

/// La carpeta de la ventana: ella misma, su zoom y tamaño, app_dir.txt y ready.txt.
fn window_home() -> PathBuf {
    let d = match env::var_os("NEXUS_WINDOW_HOME") {
        Some(d) if !d.is_empty() => PathBuf::from(d),
        _ => sys::window_home(),
    };
    let _ = fs::create_dir_all(&d);
    d
}

pub fn log_path() -> PathBuf {
    let p = match env::var_os("NEXUS_WINDOW_HOME") {
        Some(_) => window_home().join("window.log"),
        _ => sys::log_path(),
    };
    if let Some(d) = p.parent() {
        let _ = fs::create_dir_all(d);
    }
    p
}

pub fn log(msg: &str) {
    let p = log_path();
    if fs::metadata(&p).is_ok_and(|m| m.len() > 1_000_000) {
        let _ = fs::rename(&p, p.with_extension("old.log"));
    }
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(p) {
        let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
        let _ = writeln!(f, "[{t}] {msg}");
    }
}

/// Recuerda la carpeta de Nexus que dice el lanzador (en Windows cada alumno la
/// tiene donde la puso). Manda siempre la última: con dos copias, la que se abrió.
pub fn remember_app_dir(args: &[String]) {
    let Some(i) = args.iter().position(|a| a == "--app-dir") else { return };
    let Some(d) = args.get(i + 1).map(PathBuf::from) else { return };
    if d.join(sys::LAUNCHER).is_file() {
        let _ = fs::write(window_home().join("app_dir.txt"), d.to_string_lossy().as_bytes());
    }
}

fn app_dir() -> Option<PathBuf> {
    if own_r() {
        // NEXUS_SHELL_REPO se da al compilar la carcasa de desarrollo; el binario
        // que se reparte no lleva dentro la ruta de nadie.
        let cand = env::var_os("NEXUS_APP_DIR").map(PathBuf::from)
            .or_else(|| option_env!("NEXUS_SHELL_REPO").map(PathBuf::from))?;
        return cand.canonicalize().ok().filter(|d| d.join("run_app.R").is_file());
    }
    let ok = |d: &PathBuf| d.join(sys::LAUNCHER).is_file();
    fs::read_to_string(window_home().join("app_dir.txt")).ok().map(|t| PathBuf::from(t.trim())).filter(ok)
        .or_else(|| Some(sys::default_app_dir()).filter(ok))
}

/// ¿Hay un Nexus SR respondiendo en el puerto? (el mismo marcador que usan
/// los lanzadores: www/nexus-alive.txt).
pub fn nexus_alive() -> bool {
    let addr: SocketAddr = ([127, 0, 0, 1], port()).into();
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_millis(400)) else {
        return false;
    };
    let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
    let req = "GET /nexus-alive.txt HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n";
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut body = String::new();
    let _ = s.read_to_string(&mut body);
    body.contains("Nexus SR")
}

fn prefs_dir() -> PathBuf {
    match env::var_os("NEXUS_DATA_DIR") {
        Some(d) if !d.is_empty() => PathBuf::from(d),
        _ => sys::data_dir(),
    }
}

/// El idioma elegido en Nexus (.lang_pref, en la carpeta de datos).
fn spanish() -> bool {
    fs::read_to_string(prefs_dir().join(".lang_pref")).is_ok_and(|l| l.trim().starts_with("es"))
}

pub fn tr(en: &'static str, es: &'static str) -> &'static str {
    if spanish() { es } else { en }
}

fn js_string(s: &str) -> String {
    let esc = s
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\r', "");
    format!("\"{esc}\"")
}

fn fail(app: &tauri::AppHandle, text: &str) {
    log(text);
    if let Some(w) = app.get_webview_window("main") {
        let full = format!("{text}\n\nLog: {}", log_path().display());
        let _ = w.eval(&format!("window.nexusFailed({})", js_string(&full)));
    }
}

// ---- Arranque ------------------------------------------------------------------

fn nexus_url() -> Url {
    Url::parse(&format!("http://127.0.0.1:{}/", port())).expect("dirección local")
}

fn show_nexus(app: &tauri::AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        // Reemplaza la pantalla de arranque en el historial en vez de apilarse
        // encima (F-0163): si quedaba debajo, un «atrás» volvía a ella y cortaba
        // la sesión.
        let _ = w.eval(&format!("location.replace({})", js_string(nexus_url().as_str())));
    }
}

/// La página de Nexus dice que se ve (page.js), y se le cuenta al lanzador.
#[tauri::command]
fn nx_ready() {
    PAGE_HERE.store(true, Ordering::SeqCst);
    let _ = fs::write(window_home().join("ready.txt"), env!("CARGO_PKG_VERSION"));
}

/// La última carga de Nexus acabó bien. WebView2 da por «terminada» también su
/// página de error, y al volver a la ventana hay que saber si es esa.
static PAGE_OK: AtomicBool = AtomicBool::new(true);

/// La página que se está cargando ya ha dicho que se ve.
static PAGE_HERE: AtomicBool = AtomicBool::new(false);

fn is_splash(url: &Url) -> bool {
    url.scheme() == "tauri" || url.host_str() == Some("tauri.localhost")
}

/// Todo arranque empieza al terminar de cargar la pantalla de arranque: antes, en
/// Windows, el salto a Nexus se podía perder. Así también «Try again», Cmd+R y F5
/// reintentan solos.
fn page_loaded(app: &tauri::AppHandle, url: &Url) {
    let app = app.clone();
    if is_splash(url) {
        app.state::<Splash>().0.lock().unwrap().replace(url.clone());
        thread::spawn(move || boot(app));
    } else if url.host_str() == Some("127.0.0.1") {
        thread::spawn(|| {
            let ok = (0..3).any(|i| {
                thread::sleep(Duration::from_secs(i));
                PAGE_HERE.load(Ordering::SeqCst)
            });
            PAGE_OK.store(ok, Ordering::SeqCst);
            if !ok {
                log("la página de Nexus no se ha llegado a ver");
            }
        });
    }
}

fn boot(app: tauri::AppHandle) {
    if BOOTING.swap(true, Ordering::SeqCst) {
        return;
    }
    let r = boot_once(&app);
    BOOTING.store(false, Ordering::SeqCst);
    match r {
        Ok(()) => show_nexus(&app),
        Err(text) => fail(&app, &text),
    }
}

fn boot_once(app: &tauri::AppHandle) -> Result<(), String> {
    if nexus_alive() {
        log(&format!("Nexus SR responde en el puerto {}", port()));
        return Ok(());
    }
    // El lanzador la abre cuando Nexus ya escucha; un respiro por si va justo.
    if arg("--app-dir").is_some() {
        for _ in 0..25 {
            thread::sleep(Duration::from_millis(400));
            if nexus_alive() {
                return Ok(());
            }
        }
    }
    // Otro lanzador (o una actualización) ya está en ello: dos a la vez serían dos R
    // sobre la misma base de datos, o dos instalaciones de paquetes pisándose.
    if !own_r() && sys::launcher_running() {
        log("ya hay un lanzador o una actualización en marcha: se espera");
        if wait_launcher(app) {
            return Ok(());
        }
    }
    let dir = app_dir().ok_or(tr("Could not find the Nexus SR folder. Open Nexus SR once from its usual icon.",
                                 "No se encuentra la carpeta de Nexus SR. Ábrelo una vez desde su icono de siempre."))?;
    let (mut child, limit) = start_server(app, &dir)?;
    let t0 = Instant::now();
    let mut ended: Option<(Instant, String)> = None;
    loop {
        thread::sleep(Duration::from_millis(400));
        if nexus_alive() {
            log(&format!("Nexus SR listo en {:.1} s", t0.elapsed().as_secs_f32()));
            return Ok(());
        }
        // ¿Se ha ido el proceso por el camino? El lanzador puede acabar justo
        // antes de que la página responda: se le dan 10 s.
        if ended.is_none() {
            let status = match child.as_mut() {
                Some(c) => c.try_wait().ok().flatten(),
                None => app.state::<RServer>().0.lock().unwrap().as_mut().and_then(|c| c.try_wait().ok().flatten()),
            };
            // Acabar bien sin Nexus en marcha = otro lanzador lo está cargando.
            if child.is_some() && status.is_some_and(|st| st.success()) && wait_launcher(app) {
                return Ok(());
            }
            ended = status.map(|st| (Instant::now(), st.to_string()));
        }
        if let Some((when, st)) = &ended {
            if when.elapsed() > Duration::from_secs(10) {
                return Err(format!("{} ({st}).", tr("Nexus SR closed before it was ready",
                                                    "Nexus SR se cerró antes de estar listo")));
            }
        }
        if t0.elapsed() > limit {
            return Err(tr("Nexus SR took too long to start.", "Nexus SR ha tardado demasiado en arrancar.").into());
        }
        if child.is_some() {
            say_slow(app, t0);
        }
    }
}

/// Espera mientras haya un lanzador o una actualización en marcha, y 10 s más.
/// Dice si Nexus ha acabado respondiendo.
fn wait_launcher(app: &tauri::AppHandle) -> bool {
    let t0 = Instant::now();
    let (mut seen, mut asked) = (t0, t0);
    while seen.elapsed() < Duration::from_secs(10) && t0.elapsed() < LAUNCHER_TIMEOUT {
        thread::sleep(Duration::from_millis(400));
        if nexus_alive() {
            return true;
        }
        if asked.elapsed() > Duration::from_secs(4) {
            if sys::launcher_running() {
                seen = Instant::now();
            }
            asked = Instant::now();
        }
        say_slow(app, t0);
    }
    false
}

fn say_slow(app: &tauri::AppHandle, since: Instant) {
    if since.elapsed() > Duration::from_secs(90) {
        if let Some(w) = app.get_webview_window("main") {
            let _ = w.eval("window.nexusSlow && window.nexusSlow()");
        }
    }
}

/// Pone Nexus en marcha: con el lanzador, o con el R de la carcasa de desarrollo.
fn start_server(app: &tauri::AppHandle, dir: &Path) -> Result<(Option<Child>, Duration), String> {
    #[cfg(target_os = "macos")]
    if own_r() {
        let rscript = sys::find_rscript().ok_or("Could not find R (Rscript).")?;
        log(&format!("arrancando {} run_app.R en {}", rscript.display(), dir.display()));
        let c = sys::start_r(dir, &rscript).map_err(|e| format!("Could not start R: {e}"))?;
        app.state::<RServer>().0.lock().unwrap().replace(c);
        return Ok((None, BOOT_TIMEOUT));
    }
    let _ = (app, BOOT_TIMEOUT);
    log(&format!("Nexus apagado: se llama al lanzador de {}", dir.display()));
    sys::start_launcher(&dir.join(sys::LAUNCHER), dir)
        .map(|c| (Some(c), LAUNCHER_TIMEOUT))
        .map_err(|e| format!("{}: {e}", tr("Could not start Nexus SR", "No se pudo arrancar Nexus SR")))
}

/// Al volver a la ventana: si Nexus se apagó mientras estaba oculta, se arranca de
/// nuevo; si la página perdió la conexión, se recarga.
const RECONNECT: &str = r#"(function(){
  if (location.hostname !== '127.0.0.1' || document.readyState !== 'complete') return;
  if (!window.Shiny || !Shiny.shinyapp || Shiny.shinyapp.isConnected()) return;
  location.reload();
})();"#;

fn wake(app: tauri::AppHandle) {
    if BOOTING.load(Ordering::SeqCst) {
        return;
    }
    let Some(w) = app.get_webview_window("main") else { return };
    let url = w.url().ok();
    let on_nexus = url.as_ref().is_some_and(|u| u.host_str() == Some("127.0.0.1"));
    if nexus_alive() {
        if !on_nexus {
            boot(app);
        } else if !PAGE_OK.load(Ordering::SeqCst) || url.is_some_and(|u| u.path() != "/") {
            let _ = w.navigate(nexus_url());
        } else {
            let _ = w.eval(RECONNECT);
            let _ = w.eval("window.__nexusHere && window.__nexusHere()");
        }
        return;
    }
    // R ocupado en algo largo no contesta, y no por eso está apagado.
    thread::sleep(Duration::from_secs(3));
    if port_open() {
        return;
    }
    // A mitad de una actualización la página dice «Updating…» y se recarga sola:
    // ni se quita ni se llama a otro lanzador, que arrancaría la versión vieja.
    if on_nexus && !own_r() && sys::launcher_running() {
        if BOOTING.swap(true, Ordering::SeqCst) {
            return;
        }
        let ok = wait_launcher(&app);
        BOOTING.store(false, Ordering::SeqCst);
        if ok {
            thread::sleep(Duration::from_secs(5));
            let _ = w.eval(RECONNECT);
            return;
        }
    }
    let splash = app.state::<Splash>().0.lock().unwrap().clone();
    match splash {
        Some(u) => { let _ = w.navigate(u); }       // y al cargar, arranca (page_loaded)
        None => boot(app),
    }
}

fn port_open() -> bool {
    TcpStream::connect_timeout(&([127, 0, 0, 1], port()).into(), Duration::from_millis(400)).is_ok()
}

// ---- Ventana: descargas, enlaces externos, zoom y menús ----------------------

fn is_local(url: &Url) -> bool {
    is_splash(url) || matches!(url.host_str(), Some("127.0.0.1") | Some("localhost"))
}

/// Lo que puede cargarse dentro de la ventana. Lo de fuera va al navegador, y un
/// fichero soltado fuera de su recuadro no sustituye a Nexus.
fn may_navigate(url: &Url) -> bool {
    match url.scheme() {
        "http" | "https" if !is_local(url) => {
            sys::open_url(url.as_str());
            false
        }
        "mailto" => {
            sys::open_url(url.as_str());
            false
        }
        "file" => false,
        _ => true,        // blob:, data: y about: son de los visores de Nexus
    }
}

/// `informe.csv` → `informe (1).csv` si ya existe: una descarga no pisa otra.
fn free_name(p: &Path) -> PathBuf {
    let stem = p.file_stem().unwrap_or_default().to_string_lossy().to_string();
    let ext = p.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    let mut out = p.to_path_buf();
    let mut n = 1;
    while out.exists() {
        out = p.with_file_name(format!("{stem} ({n}){ext}"));
        n += 1;
    }
    out
}

pub fn toast(app: &tauri::AppHandle, text: &str) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.eval(&format!("window.__nexusToast && window.__nexusToast({})", js_string(text)));
    }
}

// Zoom: lo elige el usuario con Cmd +/−/0 y se recuerda entre sesiones.
const ZOOM_STEPS: [f64; 11] = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0];

struct Zoom(Mutex<f64>);

fn load_zoom() -> f64 {
    fs::read_to_string(window_home().join("zoom.txt"))
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok())
        .filter(|z| (0.3..=3.0).contains(z))
        .unwrap_or(1.0)
}

fn zoom_css_js(z: f64) -> String {
    format!("document.documentElement.style.setProperty('--nx-shell-zoom','{z}')")
}

fn apply_zoom(app: &tauri::AppHandle, z: f64) {
    *app.state::<Zoom>().0.lock().unwrap() = z;
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.set_zoom(z);
        let _ = w.eval(&zoom_css_js(z));
    }
    let _ = fs::write(window_home().join("zoom.txt"), format!("{z}"));
}

/// Zoom con el teclado desde la página (page.js).
#[tauri::command]
fn nx_zoom(app: tauri::AppHandle, dir: i32) {
    step_zoom(&app, dir.signum());
}

fn step_zoom(app: &tauri::AppHandle, dir: i32) {
    let cur = *app.state::<Zoom>().0.lock().unwrap();
    if dir == 0 {
        if let Some(w) = app.get_webview_window("main") {
            sys::reset_pinch(&w);
        }
    }
    let next = match dir {
        0 => 1.0,
        d if d > 0 => *ZOOM_STEPS.iter().find(|s| **s > cur + 0.001).unwrap_or(&2.0),
        _ => *ZOOM_STEPS.iter().rev().find(|s| **s < cur - 0.001).unwrap_or(&0.5),
    };
    apply_zoom(app, next);
    toast(app, &format!("Zoom {}%", (next * 100.0).round()));
}

pub struct LoginItem(pub tauri::menu::CheckMenuItem<tauri::Wry>);

fn toggle_login(app: &tauri::AppHandle) {
    let want = !sys::login_enabled();
    if let Err(e) = sys::set_login(want) {
        log(&format!("no se pudo cambiar «abrir al iniciar sesión»: {e}"));
    }
    let _ = app.state::<LoginItem>().0.set_checked(sys::login_enabled());
    toast(app, if sys::login_enabled() {
        tr("Nexus SR will start hidden when you log in", "Nexus SR se abrirá oculto al iniciar sesión")
    } else {
        tr("Nexus SR will no longer start at login", "Nexus SR ya no se abrirá al iniciar sesión")
    });
}

/// Descargas en curso: la URL y dónde se está guardando (en macOS el aviso de
/// «terminada» no trae la ruta).
struct Downloads(Mutex<Vec<(String, PathBuf)>>);

// ---- Tamaño y posición de la ventana ------------------------------------------
// Se recuerdan entre sesiones (window.txt: x y ancho alto, en puntos). Se guardan
// al ocultar la ventana y al salir; al abrir se ajustan a la pantalla en la que
// caen (la del portátil puede ser menor que el monitor de ayer), y si no caen en
// ninguna se usa el tamaño de fábrica.

type Rect = (f64, f64, f64, f64);
struct WinRect(Mutex<Option<Rect>>);

/// Alto de la barra de título, que en Windows va aparte del contenido.
const TITLE_BAR: f64 = if cfg!(windows) { 40.0 } else { 0.0 };

fn fit((x, y, w, h): Rect, screens: &[Rect]) -> Option<Rect> {
    // ¿Se ve al menos un trozo de la barra (100×40)? Mejor la que tiene su centro.
    let seen = |s: &&Rect| x + w - 100.0 > s.0 && x + 100.0 < s.0 + s.2 && y + 40.0 > s.1 && y < s.1 + s.3 - 40.0;
    let mid = |s: &&Rect| x + w / 2.0 >= s.0 && x + w / 2.0 < s.0 + s.2;
    let s = screens.iter().filter(seen).find(mid).or_else(|| screens.iter().find(seen))?;
    let (w, h) = (w.min(s.2), h.min(s.3 - TITLE_BAR));
    // 8 px de margen: los bordes invisibles de las ventanas de Windows.
    let x = x.min(s.0 + s.2 - w + 8.0).max(s.0 - 8.0);
    let y = y.min(s.1 + s.3 - TITLE_BAR - h).max(s.1);
    Some((x, y, w, h))
}

fn win_file() -> PathBuf {
    window_home().join("window.txt")
}

fn load_win(app: &tauri::AppHandle) -> Option<Rect> {
    let txt = fs::read_to_string(win_file()).ok()?;
    let v: Vec<f64> = txt.split_whitespace().filter_map(|t| t.parse().ok()).collect();
    if v.len() != 4 || v[2] < 600.0 || v[3] < 400.0 {
        return None;
    }
    let screens: Vec<Rect> = app.available_monitors().ok()?.iter().map(|m| {
        let (sf, a) = (m.scale_factor(), m.work_area());
        let (p, sz) = (a.position.to_logical::<f64>(sf), a.size.to_logical::<f64>(sf));
        (p.x, p.y, sz.width, sz.height)
    }).collect();
    fit((v[0], v[1], v[2], v[3]), &screens)
}

/// Toma nota del rectángulo actual (no si está maximizada, minimizada o a pantalla completa).
fn track_win(w: &tauri::Window) {
    if w.is_maximized().unwrap_or(false) || w.is_fullscreen().unwrap_or(false)
        || w.is_minimized().unwrap_or(false) || !w.is_visible().unwrap_or(false) {
        return;
    }
    let (Ok(sf), Ok(pos), Ok(size)) = (w.scale_factor(), w.outer_position(), w.inner_size()) else { return };
    let p = pos.to_logical::<f64>(sf);
    let s = size.to_logical::<f64>(sf);
    w.app_handle().state::<WinRect>().0.lock().unwrap().replace((p.x, p.y, s.width, s.height));
}

fn save_win(app: &tauri::AppHandle) {
    let r = *app.state::<WinRect>().0.lock().unwrap();
    if let Some((x, y, w, h)) = r {
        let _ = fs::write(win_file(), format!("{x:.0} {y:.0} {w:.0} {h:.0}"));
    }
}

fn build_window(app: &tauri::AppHandle) -> tauri::Result<()> {
    use tauri::webview::{DownloadEvent, NewWindowResponse};
    use tauri::{WebviewUrl, WebviewWindowBuilder};

    let h_dl = app.clone();
    let saved = load_win(app);
    let mut b = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
        .title("Nexus SR")
        .min_inner_size(900.0, 560.0)
        // Soltar ficheros es cosa de la página: Nexus tiene sus recuadros para PDF.
        .disable_drag_drop_handler()
        .on_navigation(may_navigate);
    b = match saved {
        Some((x, y, w, h)) => {
            app.state::<WinRect>().0.lock().unwrap().replace((x, y, w, h));
            b.inner_size(w, h).position(x, y)
        }
        None => b.inner_size(1440.0, 900.0).center().prevent_overflow(),
    };
    let w = sys::title_bar(b)
        .on_page_load(|w, payload| {
            if matches!(payload.event(), tauri::webview::PageLoadEvent::Started) {
                PAGE_HERE.store(false, Ordering::SeqCst);
            } else {
                let z = *w.app_handle().state::<Zoom>().0.lock().unwrap();
                let _ = w.eval(&zoom_css_js(z));
                sys::place_lights(&w);
                page_loaded(w.app_handle(), payload.url());
            }
        })
        // Lanzada al iniciar sesión: nace oculta; R arranca igual por detrás.
        // No cuenta para el apagado de 3 h: ese reloj solo corre cuando el
        // usuario cierra la ventana.
        .visible(!flag("--hidden"))
        .initialization_script(format!("window.__nexusLang='{}';", tr("en", "es")))
        .initialization_script(include_str!("page.js"))
        .initialization_script(sys::PAGE_SCRIPT)
        .on_download(move |_wv, event| {
            match event {
                DownloadEvent::Requested { url, destination } => {
                    *destination = free_name(destination);
                    // Nunca la URL: en una figura (data:) es la imagen entera.
                    log(&format!("descarga ({}): {}", url.scheme(),
                                 destination.file_name().unwrap_or_default().to_string_lossy()));
                    h_dl.state::<Downloads>().0.lock().unwrap()
                        .push((url.to_string(), destination.clone()));
                }
                DownloadEvent::Finished { url, success, .. } => {
                    let path = {
                        let st = h_dl.state::<Downloads>();
                        let mut v = st.0.lock().unwrap();
                        v.iter().position(|(u, _)| *u == url.to_string()).map(|i| v.remove(i).1)
                    };
                    let name = path.as_ref()
                        .and_then(|p| p.file_name()).map(|n| n.to_string_lossy().to_string())
                        .unwrap_or_else(|| "file".into());
                    log(&format!("descarga terminada ({success}): {name}"));
                    let msg = if success {
                        format!("{}: {name}", tr("Saved to Downloads", "Guardado en Descargas"))
                    } else {
                        format!("{}: {name}", tr("Download failed", "No se pudo descargar"))
                    };
                    toast(&h_dl, &msg);
                }
                _ => {}
            }
            true
        })
        .on_new_window(move |url, _features| {
            // Nunca sobre Nexus: un PDF «en otra pestaña» lo sustituía sin vuelta atrás.
            if matches!(url.scheme(), "http" | "https" | "mailto") {
                log(&format!("al navegador del sistema: {}", url.host_str().unwrap_or(url.scheme())));
                sys::open_url(url.as_str());
            }
            NewWindowResponse::Deny
        })
        .build()?;
    let z = *app.state::<Zoom>().0.lock().unwrap();
    let _ = w.set_zoom(z);
    sys::place_lights(&w);
    sys::allow_pinch(&w);
    sys::page_dialogs(&w);
    // La abre un lanzador oculto: Windows la dejaría detrás de lo que haya delante.
    if cfg!(windows) && !flag("--hidden") {
        let _ = w.set_focus();
    }
    Ok(())
}

// ---- Cerrar sin apagar ------------------------------------------------------
// Cerrar la ventana solo la oculta: la sesión de Nexus sigue viva y reabrir es
// instantáneo (Dock, barra de tareas o el icono junto al reloj). Salir de verdad
// = Cmd+Q o «Quit Nexus SR»; Nexus se apaga solo al acabar su período de gracia.

/// Tras el arranque oculto, la pantalla de carga de Nexus se quedaba ~1 s al
/// mostrar la ventana: macOS congela los relojes de las páginas ocultas y su
/// sondeo no había corrido. Si Shiny ya está conectado y sin trabajo, se quita.
const DROP_SPLASH: &str = r#"(function(){
  var sp = document.getElementById('nexus-splash');
  if (!sp || !window.Shiny || !Shiny.shinyapp || !Shiny.shinyapp.isConnected()) return;
  if (document.documentElement.classList.contains('shiny-busy')) return;
  if (document.querySelectorAll('nav.navbar').length === 0) return;
  sp.classList.add('nx-fade-out'); setTimeout(function(){ sp.remove(); }, 400);
})();"#;

pub fn show_main(app: &tauri::AppHandle) {
    app.state::<HiddenSince>().0.lock().unwrap().take();
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.eval(DROP_SPLASH);
        let _ = w.show();
        let _ = w.unminimize();
        let _ = w.set_focus();
        sys::place_lights(&w);
    }
    let app = app.clone();
    thread::spawn(move || wake(app));
}

/// «Abrir en el navegador», en el icono junto al reloj: la salida si la ventana se
/// queda en blanco, porque ⚙️ «Abrir Nexus en» está dentro de la página que no se ve.
fn use_browser(app: tauri::AppHandle) {
    log("se pasa al navegador");
    if own_r() {
        sys::open_url(nexus_url().as_str());
        return;
    }
    if let Err(e) = fs::write(prefs_dir().join(".open_in"), "browser\n") {
        log(&format!("no se pudo guardar el ajuste: {e}"));
    }
    // Con Nexus apagado lo arranca el lanzador, que al leer el ajuste abre el navegador.
    let started = !nexus_alive()
        && app_dir().is_some_and(|d| sys::start_launcher(&d.join(sys::LAUNCHER), &d).is_ok());
    if !started {
        sys::open_url(nexus_url().as_str());
    }
    app.exit(0);
}

/// Si la ventana lleva oculta más del límite, la app sale sola (y Exit apaga R).
/// También si desinstalan Nexus: el desinstalador de antes de la 1.14 no la conoce.
fn idle_watch(app: tauri::AppHandle) {
    let (mut had, mut gone) = (app_dir().is_some(), 0);
    loop {
        thread::sleep(Duration::from_secs(15));
        if !own_r() {
            let here = app_dir().is_some();
            had |= here;
            // Un minuto seguido: al actualizar los ficheros faltan unos segundos.
            gone = if had && !here { gone + 1 } else { 0 };
            if gone >= 4 && !sys::launcher_running() {
                log("la carpeta de Nexus ya no está: se cierra");
                let _ = sys::set_login(false);
                app.exit(0);
                return;
            }
        }
        let since = *app.state::<HiddenSince>().0.lock().unwrap();
        if let Some(t) = since {
            let limit = idle_limit();
            if t.elapsed() >= limit {
                log(&format!("{} min oculta sin usarse: se cierra", limit.as_secs() / 60));
                app.exit(0);
                return;
            }
        }
    }
}

fn build_tray(app: &tauri::AppHandle) -> tauri::Result<()> {
    use tauri::menu::{CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder};
    let mut m = MenuBuilder::new(app)
        .item(&MenuItemBuilder::with_id("tray_open", tr("Open Nexus SR", "Abrir Nexus SR")).build(app)?)
        .item(&MenuItemBuilder::with_id("tray_browser", tr("Open in the browser", "Abrir en el navegador")).build(app)?);
    if cfg!(windows) {        // en macOS está en el menú de la aplicación
        let login = CheckMenuItemBuilder::with_id("login", tr("Open at Login", "Abrir al iniciar sesión"))
            .checked(sys::login_enabled()).build(app)?;
        app.manage(LoginItem(login.clone()));
        m = m.separator().item(&login);
    }
    let menu = m.separator().item(&MenuItemBuilder::with_id("tray_quit", tr("Quit Nexus SR", "Salir de Nexus SR")).build(app)?).build()?;
    sys::tray_icon(tauri::tray::TrayIconBuilder::with_id("nexus"))?
        .tooltip("Nexus SR")
        .menu(&menu)
        .build(app)?;
    Ok(())
}

fn main() {
    log(&format!("---- inicio de la ventana {}{} ----", env!("CARGO_PKG_VERSION"),
                 if flag("--hidden") { " (oculta, inicio de sesión)" } else { "" }));
    remember_app_dir(&env::args().collect::<Vec<_>>());
    if flag("--hidden") && !own_r() && app_dir().is_none() {
        // Nexus se desinstaló y quedó el arranque al iniciar sesión.
        let _ = sys::set_login(false);
        return;
    }
    // Sin WebView2 (Windows 10 antiguos) Tauri saca un aviso y se cae: se sale antes,
    // con un código propio, y el lanzador abre el navegador.
    #[cfg(windows)]
    if let Err(e) = tauri::webview_version() {
        log(&format!("sin WebView2: {e}"));
        std::process::exit(12);
    }
    let builder = tauri::Builder::default();
    #[cfg(windows)]
    let builder = sys::single_instance(builder);
    #[cfg(target_os = "macos")]
    let builder = builder.menu(sys::build_menu);
    let app = builder
        .manage(RServer(Mutex::new(None)))
        .manage(Downloads(Mutex::new(Vec::new())))
        .manage(Zoom(Mutex::new(1.0)))
        .invoke_handler(tauri::generate_handler![nx_zoom, nx_ready])
        .manage(HiddenSince(Mutex::new(None)))
        .manage(WinRect(Mutex::new(None)))
        .manage(Splash(Mutex::new(None)))
        .on_menu_event(|app, ev| match ev.id().as_ref() {
            "zoom_in" => step_zoom(app, 1),
            "zoom_out" => step_zoom(app, -1),
            "zoom_reset" => step_zoom(app, 0),
            "tray_open" => show_main(app),
            "tray_browser" => {
                let app = app.clone();
                thread::spawn(move || use_browser(app));
            }
            "tray_quit" => app.exit(0),
            "login" => toggle_login(app),
            "reload" => {
                if let Some(w) = app.get_webview_window("main") {
                    let _ = w.eval("location.reload()");
                }
            }
            _ => {}
        })
        .on_window_event(|window, event| {
            if matches!(event, tauri::WindowEvent::Resized(_) | tauri::WindowEvent::Focused(_)
                               | tauri::WindowEvent::ScaleFactorChanged { .. }) {
                if let Some(w) = window.app_handle().get_webview_window(window.label()) {
                    sys::place_lights(&w);
                }
            }
            if matches!(event, tauri::WindowEvent::Moved(_) | tauri::WindowEvent::Resized(_)) {
                track_win(window);
            }
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                if window.label() == "main" {
                    api.prevent_close();
                    track_win(window);
                    save_win(window.app_handle());
                    window.app_handle().state::<HiddenSince>().0.lock().unwrap()
                        .replace(Instant::now());
                    if cfg!(target_os = "macos") && window.is_fullscreen().unwrap_or(false) {
                        // Ocultarla a pantalla completa deja un escritorio en negro:
                        // primero sale (la animación dura ~1 s) y luego se oculta.
                        let _ = window.set_fullscreen(false);
                        let w = window.clone();
                        thread::spawn(move || {
                            thread::sleep(Duration::from_millis(1300));
                            if w.app_handle().state::<HiddenSince>().0.lock().unwrap().is_some() {
                                let _ = w.hide();
                            }
                        });
                    } else {
                        let _ = window.hide();
                    }
                    log(&format!("ventana oculta; saldrá sola en {} min",
                                 idle_limit().as_secs() / 60));
                }
            }
        })
        .setup(|app| {
            let handle = app.handle().clone();
            build_tray(&handle)?;
            let z = load_zoom();
            *handle.state::<Zoom>().0.lock().unwrap() = z;
            build_window(&handle)?;
            let watcher = handle.clone();
            thread::spawn(move || idle_watch(watcher));
            // El arranque lo lanza la carga de la primera página (page_loaded); esto
            // es por si no llegase a avisar.
            thread::spawn(move || {
                thread::sleep(Duration::from_secs(15));
                if handle.state::<Splash>().0.lock().unwrap().is_none() {
                    log("la pantalla de arranque no ha avisado: se arranca igual");
                    boot(handle);
                }
            });
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("no se pudo crear la app");

    app.run(|handle, event| match event {
        #[cfg(target_os = "macos")]
        RunEvent::Reopen { .. } => show_main(handle),
        RunEvent::Exit => {
            save_win(handle);
            #[cfg(target_os = "macos")]
            sys::stop_r(handle);
        }
        _ => {}
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const LAPTOP: Rect = (0.0, 0.0, 1280.0, 680.0);
    const EXTERNAL: Rect = (1280.0, 0.0, 2560.0, 1400.0);

    #[test]
    fn a_window_that_fits_stays_where_it_was() {
        assert_eq!(fit((100.0, 50.0, 1000.0, 500.0), &[LAPTOP]), Some((100.0, 50.0, 1000.0, 500.0)));
        assert_eq!(fit((1400.0, 60.0, 1440.0, 900.0), &[LAPTOP, EXTERNAL]), Some((1400.0, 60.0, 1440.0, 900.0)));
    }

    #[test]
    fn a_window_from_a_bigger_screen_is_shrunk_into_view() {
        let (x, y, w, h) = fit((60.0, 40.0, 2200.0, 1300.0), &[LAPTOP]).unwrap();
        assert!(w <= 1280.0 && h + TITLE_BAR <= 680.0 && x + w <= 1288.0 && y >= 0.0);
    }

    #[test]
    fn a_window_on_an_unplugged_screen_is_forgotten() {
        assert_eq!(fit((1400.0, 60.0, 1440.0, 900.0), &[LAPTOP]), None);
    }

    #[test]
    fn only_local_pages_load_inside() {
        let u = |s: &str| Url::parse(s).unwrap();
        assert!(is_local(&u("http://127.0.0.1:7878/")) && is_local(&u("http://tauri.localhost/")));
        assert!(!is_local(&u("https://doi.org/10.1/x")) && !is_local(&u("mailto:a@b.c")));
        assert!(!may_navigate(&u("file:///tmp/x.pdf")) && may_navigate(&u("blob:http://127.0.0.1/1")));
    }

    #[test]
    fn a_download_never_replaces_another() {
        let d = env::temp_dir().join(format!("nxw{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        let f = d.join("a.csv");
        assert_eq!(free_name(&f), f);
        fs::write(&f, "1").unwrap();
        assert_eq!(free_name(&f), d.join("a (1).csv"));
        fs::remove_dir_all(&d).unwrap();
    }
}
