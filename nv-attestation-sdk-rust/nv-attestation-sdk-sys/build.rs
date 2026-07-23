/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    let target = env::var("TARGET").unwrap_or_default();

    // Check if we should use system-installed library
    // Only enable if explicitly set to "1" (allows NVAT_USE_SYSTEM_LIB=0 to disable)
    let use_system_lib = env::var("NVAT_USE_SYSTEM_LIB")
        .map(|v| v == "1")
        .unwrap_or(false);

    // Static linking is required for fully-static (e.g. musl) builds. It is enabled
    // automatically for musl targets or explicitly via NVAT_STATIC_LINK=1.
    let static_link = env::var("NVAT_STATIC_LINK")
        .map(|v| v == "1")
        .unwrap_or(false)
        || target.contains("musl");
    let link_kind = if static_link { "static" } else { "dylib" };

    // Download mode: fetch a prebuilt release artifact (built by the release
    // workflow) and link it. This lets a third-party project consume the SDK by
    // just enabling the `download` feature — no local C++ build, no toolchain,
    // and (for musl) no custom linker required. NVAT_PREFIX points at an already
    // extracted artifact and takes precedence (useful offline / for testing).
    let download_enabled = env::var("CARGO_FEATURE_DOWNLOAD").is_ok();
    let manual_prefix = env::var("NVAT_PREFIX").ok().filter(|p| !p.is_empty());

    if !use_system_lib && (download_enabled || manual_prefix.is_some()) {
        let prefix = match manual_prefix {
            Some(p) => PathBuf::from(p),
            None => fetch_artifact_prefix(&target),
        };
        link_prefix(&prefix, static_link, link_kind, &target);
        print_rerun_directives();
        return;
    }

    if use_system_lib {
        // Use system-installed library (e.g., from nvattest package)
        // The library should be in standard system paths (/usr/lib, /usr/local/lib, etc.)
        println!("cargo:rustc-link-lib={}=nvat", link_kind);
        eprintln!("Using system-installed libnvat (NVAT_USE_SYSTEM_LIB is set)");

        // For system library, we still need to generate bindings
        // Assume header is in standard location
        let header_path = PathBuf::from("/usr/include/nvat.h");
        if header_path.exists() {
            generate_bindings(&header_path, &PathBuf::from("/usr/include"));
        } else {
            panic!(
                "Header file not found at {:?}.\n\
                 Please ensure the nvattest development package is installed.",
                header_path
            );
        }
    } else {
        // Development mode: use local C++ build.
        // The build directory can be overridden (e.g. an out-of-tree musl build)
        // via NVAT_CPP_BUILD_DIR; otherwise the default in-tree build/ is used.
        let manifest_dir = env::var("CARGO_MANIFEST_DIR").unwrap();
        let manifest_path = PathBuf::from(&manifest_dir);
        let build_dir = match env::var("NVAT_CPP_BUILD_DIR") {
            Ok(dir) if !dir.is_empty() => PathBuf::from(dir),
            _ => manifest_path
                .parent()
                .unwrap()
                .join("../nv-attestation-sdk-cpp/build"),
        };
        let include_dir = build_dir.join("include");
        let header_path = include_dir.join("nvat.h");

        // Verify the header exists
        if !header_path.exists() {
            panic!(
                "Header file not found at {:?}.\n\
                 \n\
                 If you're building from source, please build the C++ SDK first.\n\
                 If you have the library installed (e.g., nvattest package), set:\n\
                 export NVAT_USE_SYSTEM_LIB=1",
                header_path
            );
        }

        // Tell cargo where to find the library
        println!("cargo:rustc-link-search=native={}", build_dir.display());
        println!("cargo:rustc-link-lib={}=nvat", link_kind);

        if static_link {
            emit_static_dependencies(&build_dir);
        }

        // Tell cargo to invalidate the built crate whenever the header changes
        println!("cargo:rerun-if-changed={}", header_path.display());

        // Always generate bindings at build time
        generate_bindings(&header_path, &include_dir);
    }

    print_rerun_directives();
}

fn print_rerun_directives() {
    for var in [
        "NVAT_USE_SYSTEM_LIB",
        "NVAT_STATIC_LINK",
        "NVAT_CPP_BUILD_DIR",
        "NVAT_MUSL_DEPS_PREFIX",
        "NVAT_PREFIX",
        "NVAT_CXX_RUNTIME",
        "NVAT_ARTIFACT_URL",
        "NVAT_ARTIFACT_BASE",
        "NVAT_ARTIFACT_SHA256",
    ] {
        println!("cargo:rerun-if-env-changed={}", var);
    }
}

/// Link against an extracted prebuilt artifact prefix laid out as
/// `<prefix>/include/nvat.h` and `<prefix>/lib/*.a`. Prefers the single merged
/// `libnvat_bundled.a` (which already contains every dependency, including the
/// C++ runtime) so a consumer can link with the default linker driver.
fn link_prefix(prefix: &Path, static_link: bool, link_kind: &str, target: &str) {
    let lib_dir = prefix.join("lib");
    let include_dir = prefix.join("include");
    let header_path = include_dir.join("nvat.h");

    if !header_path.exists() {
        panic!(
            "Prebuilt artifact at {:?} is missing include/nvat.h. \
             It does not look like an extracted nvat release tarball.",
            prefix
        );
    }

    println!("cargo:rustc-link-search=native={}", lib_dir.display());

    let bundled = lib_dir.join("libnvat_bundled.a");
    if static_link && bundled.exists() {
        // Everything (libnvat + deps + libc++) is inside the merged archive.
        println!("cargo:rustc-link-lib=static=nvat_bundled");
        emit_non_musl_system_libs(target);
    } else {
        println!("cargo:rustc-link-lib={}=nvat", link_kind);
        if static_link {
            emit_static_libs();
            for rt in ["c++", "c++abi"] {
                println!("cargo:rustc-link-lib={}", rt);
            }
            emit_non_musl_system_libs(target);
        }
    }

    println!("cargo:rerun-if-changed={}", header_path.display());
    generate_bindings(&header_path, &include_dir);
}

/// Download and extract the release artifact for this crate version + target,
/// returning the extracted prefix. Cached under OUT_DIR across rebuilds.
fn fetch_artifact_prefix(target: &str) -> PathBuf {
    let version = env!("CARGO_PKG_VERSION");
    let asset = format!("nvat-{}-{}-libcxx.tar.gz", version, target);

    // Built-in default: the official GitHub Releases download base. Each crate
    // version maps to its `v<version>` release tag, so a consumer that just
    // enables the `download` feature needs no configuration. Overridable via env
    // for forks / private mirrors / offline testing.
    const DEFAULT_ARTIFACT_BASE: &str =
        "https://github.com/NVIDIA/attestation-sdk/releases/download";

    let url = if let Ok(u) = env::var("NVAT_ARTIFACT_URL") {
        u
    } else {
        let base = env::var("NVAT_ARTIFACT_BASE").unwrap_or_else(|_| {
            format!("{}/v{}", DEFAULT_ARTIFACT_BASE, version)
        });
        format!("{}/{}", base.trim_end_matches('/'), asset)
    };

    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let dl_dir = out_dir.join("nvat-artifact");
    std::fs::create_dir_all(&dl_dir).expect("create artifact dir");
    let prefix = dl_dir.join(format!("nvat-{}-{}-libcxx", version, target));

    // Cache: reuse a previously extracted artifact.
    if prefix.join("include/nvat.h").exists() {
        return prefix;
    }

    let tarball = dl_dir.join(&asset);
    eprintln!("Downloading nvat artifact: {}", url);
    run_checked(
        Command::new("curl")
            .args(["-fSL", "--retry", "3", "-o"])
            .arg(&tarball)
            .arg(&url),
        &format!("failed to download {}", url),
    );

    verify_checksum(&tarball, &url);

    run_checked(
        Command::new("tar")
            .arg("xzf")
            .arg(&tarball)
            .arg("-C")
            .arg(&dl_dir),
        "failed to extract nvat artifact",
    );

    if !prefix.join("include/nvat.h").exists() {
        panic!(
            "Extracted artifact does not contain the expected layout at {:?}.",
            prefix
        );
    }
    prefix
}

/// Best-effort SHA256 verification. Uses NVAT_ARTIFACT_SHA256 if provided,
/// otherwise tries to fetch `<url>.sha256`. Skips silently if no checksum tool
/// is available.
fn verify_checksum(tarball: &Path, url: &str) {
    let expected = if let Ok(sum) = env::var("NVAT_ARTIFACT_SHA256") {
        Some(sum.split_whitespace().next().unwrap_or("").to_string())
    } else {
        let sha_url = format!("{}.sha256", url);
        let output = Command::new("curl")
            .args(["-fSL", &sha_url])
            .output()
            .ok()
            .filter(|o| o.status.success());
        output.and_then(|o| {
            String::from_utf8(o.stdout)
                .ok()
                .and_then(|s| s.split_whitespace().next().map(|s| s.to_string()))
        })
    };

    let Some(expected) = expected.filter(|s| !s.is_empty()) else {
        return;
    };

    let actual = match Command::new("sha256sum").arg(tarball).output() {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout)
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_string(),
        _ => return, // no sha256sum tool; skip verification
    };

    if actual != expected {
        panic!(
            "Artifact checksum mismatch for {}\n  expected: {}\n  actual:   {}",
            url, expected, actual
        );
    }
    eprintln!("Artifact checksum verified: {}", actual);
}

fn run_checked(cmd: &mut Command, msg: &str) {
    let status = cmd
        .status()
        .unwrap_or_else(|e| panic!("{}: {}", msg, e));
    if !status.success() {
        panic!("{} (exit status: {})", msg, status);
    }
}

/// Emit libm/libpthread/libdl only for non-musl targets. On musl these are part
/// of libc (Rust's self-contained runtime), and emitting them makes the default
/// gcc linker resolve against the host glibc static archives.
fn emit_non_musl_system_libs(target: &str) {
    if !target.contains("musl") {
        for lib in ["m", "pthread", "dl"] {
            println!("cargo:rustc-link-lib={}", lib);
        }
    }
}

/// Emit link directives for all of libnvat's transitive native dependencies when
/// linking it statically. The C++ SDK builds most of these from source into the
/// CMake build tree; libxml2/zlib come from NVAT_MUSL_DEPS_PREFIX for musl builds.
fn emit_static_dependencies(build_dir: &Path) {
    // Search paths for the statically built third-party dependencies.
    let search_dirs = [
        build_dir.join("openssl-install/lib"),
        build_dir.join("curl-install/lib"),
        build_dir.join("xmlsec-install/lib"),
        build_dir.join("_deps/spdlog-build"),
        build_dir.join("_deps/fmt-build"),
    ];
    for dir in &search_dirs {
        println!("cargo:rustc-link-search=native={}", dir.display());
    }

    // regorus_ffi is produced by Corrosion; its output path depends on the cargo
    // target triple, so discover it dynamically.
    if let Some(regorus_dir) = find_regorus_dir(build_dir) {
        println!("cargo:rustc-link-search=native={}", regorus_dir.display());
    }

    // Prebuilt static libxml2/zlib prefix (required for musl).
    if let Ok(prefix) = env::var("NVAT_MUSL_DEPS_PREFIX") {
        if !prefix.is_empty() {
            println!("cargo:rustc-link-search=native={}/lib", prefix);
        }
    }

    emit_static_libs();

    // C++ runtime and system libraries. When linking with the zig/clang driver the
    // C++ runtime is libc++; fall back handled by the linker driver otherwise.
    if let Ok(cxx) = env::var("NVAT_CXX_RUNTIME") {
        if !cxx.is_empty() {
            for lib in cxx.split(',').filter(|s| !s.is_empty()) {
                println!("cargo:rustc-link-lib={}", lib);
            }
        }
    }
    // On musl, libm/libpthread/libdl are part of libc (provided by Rust's
    // self-contained musl runtime). Emitting them makes the default gcc linker
    // resolve against the host glibc static archives instead, breaking the link.
    let target = env::var("TARGET").unwrap_or_default();
    if !target.contains("musl") {
        for lib in ["m", "pthread", "dl"] {
            println!("cargo:rustc-link-lib={}", lib);
        }
    }
}

/// Emit the individual transitive static libraries of libnvat. Link order
/// matters: dependents must come before their dependencies.
fn emit_static_libs() {
    let static_libs = [
        "regorus_ffi",
        "spdlog",
        "fmt",
        "xmlsec1-openssl",
        "xmlsec1",
        "curl",
        "ssl",
        "crypto",
        "xml2",
        "z",
    ];
    for lib in &static_libs {
        println!("cargo:rustc-link-lib=static={}", lib);
    }
}

fn find_regorus_dir(build_dir: &Path) -> Option<PathBuf> {
    // Common Corrosion output locations under the CMake build tree.
    let candidates = [
        build_dir.join("cargo/build"),
        build_dir.join("_deps/regorus-build"),
        build_dir.to_path_buf(),
    ];
    for base in &candidates {
        if let Some(found) = find_file_dir(base, "libregorus_ffi.a") {
            return Some(found);
        }
    }
    None
}

fn find_file_dir(dir: &Path, filename: &str) -> Option<PathBuf> {
    let entries = std::fs::read_dir(dir).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = find_file_dir(&path, filename) {
                return Some(found);
            }
        } else if path.file_name().map(|n| n == filename).unwrap_or(false) {
            return path.parent().map(|p| p.to_path_buf());
        }
    }
    None
}

fn generate_bindings(header_path: &Path, include_dir: &Path) {
    // Generate Rust bindings from the header file
    let bindings = bindgen::Builder::default()
        // Point to the generated header
        .header(header_path.to_str().unwrap())
        // Tell bindgen where to find included headers
        .clang_arg(format!("-I{}", include_dir.display()))
        // Generate bindings for C code (not C++)
        .parse_callbacks(Box::new(bindgen::CargoCallbacks::new()))
        // Opaque types for opaque pointers (struct forward declarations)
        .opaque_type("nvat_str_st")
        .opaque_type("nvat_sdk_opts_st")
        .opaque_type("nvat_logger_st")
        .opaque_type("nvat_http_options_st")
        .opaque_type("nvat_ocsp_client_st")
        .opaque_type("nvat_rim_store_st")
        .opaque_type("nvat_nonce_st")
        .opaque_type("nvat_gpu_evidence_st")
        .opaque_type("nvat_gpu_evidence_source_st")
        .opaque_type("nvat_switch_evidence_st")
        .opaque_type("nvat_switch_evidence_source_st")
        .opaque_type("nvat_claims_st")
        .opaque_type("nvat_detached_eat_options_st")
        .opaque_type("nvat_claims_collection_st")
        .opaque_type("nvat_evidence_policy_st")
        .opaque_type("nvat_gpu_verifier_st")
        .opaque_type("nvat_gpu_nras_verifier_st")
        .opaque_type("nvat_gpu_local_verifier_st")
        .opaque_type("nvat_switch_verifier_st")
        .opaque_type("nvat_switch_nras_verifier_st")
        .opaque_type("nvat_switch_local_verifier_st")
        .opaque_type("nvat_relying_party_policy_st")
        .opaque_type("nvat_attestation_ctx_st")
        // Allowlist only the nvat API
        .allowlist_function("nvat_.*")
        .allowlist_type("nvat_.*")
        .allowlist_var("NVAT_.*")
        // Generate the bindings
        .generate()
        .expect("Unable to generate bindings");

    // Write bindings to OUT_DIR (build-time generation)
    let out_path = PathBuf::from(env::var("OUT_DIR").unwrap());
    bindings
        .write_to_file(out_path.join("bindings.rs"))
        .expect("Couldn't write bindings!");
}
