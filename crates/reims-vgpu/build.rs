//! Build the optional Windows encoder against the oneVPL headers.
fn main() {
    #[cfg(feature = "windows-qsv")]
    if std::env::var_os("CARGO_CFG_WINDOWS").is_some() {
        let source = "src/graphics/vaapi/rq.c";
        println!("cargo:rerun-if-changed={source}");
        println!("cargo:rerun-if-env-changed=VPL_INCLUDE_DIR");
        let mut cc = cc::Build::new();
        if let Some(path) = std::env::var_os("VPL_INCLUDE_DIR") {
            cc.include(path);
        }
        cc.file(source).std("c11").compile("rq");
    }
}
