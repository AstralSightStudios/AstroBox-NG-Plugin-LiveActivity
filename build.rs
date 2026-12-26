use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

const COMMANDS: &[&str] = &[];

fn main() {
    println!("cargo:rustc-check-cfg=cfg(has_macos_activitykit)");

    tauri_plugin::Builder::new(COMMANDS)
        .android_path("android")
        .ios_path("ios")
        .build();

    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        build_macos_activitykit_bridge();
    }
}

fn parse_sdk_version(raw: &str) -> Option<(u32, u32)> {
    let mut parts = raw.trim().split('.');
    let major = parts.next()?.parse::<u32>().ok()?;
    let minor = parts
        .next()
        .and_then(|p| p.parse::<u32>().ok())
        .unwrap_or(0);
    Some((major, minor))
}

fn build_macos_activitykit_bridge() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let props_swift = manifest_dir.join("ios/Sources/ActivityProps.swift");
    let manager_swift = manifest_dir.join("macos/Sources/MacActivityManager.swift");

    println!("cargo:rerun-if-changed={}", props_swift.display());
    println!("cargo:rerun-if-changed={}", manager_swift.display());
    println!("cargo:rerun-if-env-changed=MACOSX_DEPLOYMENT_TARGET");
    println!("cargo:rerun-if-env-changed=DEVELOPER_DIR");

    let sdk_version = Command::new("xcrun")
        .args(["--sdk", "macosx", "--show-sdk-version"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string());

    let Some(sdk_version_str) = sdk_version else {
        println!("cargo:warning=live-activity: failed to query macOS SDK version; native macOS Live Activities disabled.");
        return;
    };

    let Some((major, minor)) = parse_sdk_version(&sdk_version_str) else {
        println!("cargo:warning=live-activity: unparseable macOS SDK version '{sdk_version_str}'; native macOS Live Activities disabled.");
        return;
    };

    if (major, minor) < (27, 3) {
        println!("cargo:warning=live-activity: macOS SDK {sdk_version_str} < 27.3; native macOS Live Activities disabled.");
        return;
    }

    let sdk_path_out = Command::new("xcrun")
        .args(["--sdk", "macosx", "--show-sdk-path"])
        .output()
        .expect("xcrun --show-sdk-path");
    if !sdk_path_out.status.success() {
        panic!("xcrun --sdk macosx --show-sdk-path failed");
    }
    let sdk_path = String::from_utf8_lossy(&sdk_path_out.stdout)
        .trim()
        .to_string();

    let arch = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("aarch64") => "arm64",
        Ok("x86_64") => "x86_64",
        other => panic!("unsupported macOS target arch: {other:?}"),
    };

    let deployment_target = env::var("MACOSX_DEPLOYMENT_TARGET")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "12.0".to_string());

    let target_triple = format!("{arch}-apple-macos{deployment_target}");
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let lib_path = out_dir.join("liblive_activity_macos.a");

    let mut cmd = Command::new("xcrun");
    cmd.args([
        "swiftc",
        "-sdk",
        &sdk_path,
        "-target",
        &target_triple,
        "-module-name",
        "live_activity",
        "-parse-as-library",
        "-emit-library",
        "-static",
        "-O",
        "-Xfrontend",
        "-disable-autolink-framework",
        "-Xfrontend",
        "ActivityKit",
        "-o",
    ])
    .arg(&lib_path)
    .arg(&props_swift)
    .arg(&manager_swift);

    let status = cmd.status().expect("failed to invoke xcrun swiftc");
    if !status.success() {
        panic!("swiftc failed while building macOS live-activity bridge");
    }

    println!("cargo:rustc-cfg=has_macos_activitykit");
    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=live_activity_macos");
    println!("cargo:rustc-link-arg=-Wl,-weak_framework,ActivityKit");
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
    println!("cargo:rustc-link-search=native=/usr/lib/swift");

    // Also expose the Xcode toolchain Swift runtime library dir if present.
    if let Ok(swiftc_out) = Command::new("xcrun").args(["--find", "swiftc"]).output() {
        if swiftc_out.status.success() {
            let swiftc_path = PathBuf::from(String::from_utf8_lossy(&swiftc_out.stdout).trim());
            if let Some(toolchain_usr) = swiftc_path.parent().and_then(Path::parent) {
                let swift_lib = toolchain_usr.join("lib/swift/macosx");
                if swift_lib.is_dir() {
                    println!("cargo:rustc-link-search=native={}", swift_lib.display());
                }
            }
        }
    }
}
