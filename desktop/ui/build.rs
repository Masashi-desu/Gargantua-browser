fn main() {
    // A cdylib otherwise records Cargo's absolute output directory as its
    // Mach-O ID, including the build user's home in some checkouts.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo::rustc-cdylib-link-arg=-Wl,-install_name,@rpath/libgargantua_ui.dylib");
    }
    #[cfg(feature = "host")]
    tauri_build::try_build(tauri_build::Attributes::new().app_manifest(
        tauri_build::AppManifest::new().commands(&[
            "present",
            "measure",
            "review_action",
            "shell_action",
            "window_action",
            "agent_action",
            "directory_action",
            "settings_action",
        ]),
    ))
    .expect("generate desktop permissions");
}
