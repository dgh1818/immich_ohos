fn main() {
    napi_build::setup();
    println!("cargo:rerun-if-env-changed=IMMICH_HEIF_HDR_LIB_DIR");
    if let Ok(directory) = std::env::var("IMMICH_HEIF_HDR_LIB_DIR") {
        let directory = std::fs::canonicalize(directory).expect("HEIF HDR library directory");
        println!(
            "cargo:rustc-link-arg-cdylib=-Wl,-rpath,{}",
            directory.display()
        );
    }
}
