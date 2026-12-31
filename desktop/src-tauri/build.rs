fn main() {
    // Los únicos comandos propios de la carcasa; los llama la página de Nexus
    // (remota para Tauri): sin declararlos aquí, la ACL los rechaza.
    tauri_build::try_build(
        tauri_build::Attributes::new()
            .app_manifest(tauri_build::AppManifest::new().commands(&["nx_zoom", "nx_ready"])),
    )
    .expect("error al preparar la carcasa");
}
