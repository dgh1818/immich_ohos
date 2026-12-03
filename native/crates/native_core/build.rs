use std::env;
use std::process::Command;

// rs-vips names the libraries to link but not where they are.
fn main() {
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");
    println!("cargo:rerun-if-env-changed=IMMICH_HEIF_HDR_LIB_DIR");
    println!("cargo:rustc-check-cfg=cfg(immich_heif_hdr)");
    if env::var_os("CARGO_FEATURE_SERVER").is_none() {
        return;
    }
    if let Ok(directory) = env::var("IMMICH_HEIF_HDR_LIB_DIR") {
        assert_eq!(env::var("CARGO_CFG_TARGET_OS").as_deref(), Ok("linux"));
        let directory = std::fs::canonicalize(directory).expect("HEIF HDR library directory");
        let library = directory.join("libimmich_heif_hdr.so");
        assert!(library.is_file(), "missing {}", library.display());
        println!("cargo:rerun-if-changed={}", library.display());
        println!("cargo:rustc-cfg=immich_heif_hdr");
        println!("cargo:rustc-link-search=native={}", directory.display());
        println!("cargo:rustc-link-lib=dylib=immich_heif_hdr");
        println!("cargo:rustc-link-arg=-Wl,-rpath,{}", directory.display());
    }
    let output = Command::new("pkg-config")
        .args(["--libs-only-L", "vips >= 8.19"])
        .output()
        .expect("pkg-config is needed to find libvips");
    assert!(output.status.success(), "libvips 8.19 or later is needed");
    for path in String::from_utf8_lossy(&output.stdout).split_whitespace() {
        if let Some(path) = path.strip_prefix("-L") {
            println!("cargo:rustc-link-search=native={path}");
        }
    }
}
