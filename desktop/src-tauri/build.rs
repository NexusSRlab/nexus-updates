fn main() {
    // nx_zoom es el único comando propio de la carcasa y lo llama la página
    // de Nexus (remota para Tauri): sin declararlo aquí, la ACL lo rechaza.
    tauri_build::try_build(
        tauri_build::Attributes::new()
            .app_manifest(tauri_build::AppManifest::new().commands(&["nx_zoom"])),
    )
    .expect("error al preparar la carcasa");
}
