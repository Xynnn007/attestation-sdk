# NVIDIA Attestation SDK - Rust Bindings

Rust bindings for the NVIDIA Attestation SDK C library.

## Overview

This workspace provides idiomatic Rust bindings to the NVIDIA Attestation SDK, which enables attestation of NVIDIA GPUs and NVSwitches. The bindings provide type-safe wrappers, automatic memory management, and Result-based error handling.

**[Full Documentation](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/introduction.html)**

## Workspace Structure

This is a Cargo workspace containing two crates:

- **`nv-attestation-sdk-sys`** - Raw FFI bindings to the C library
- **`nv-attestation-sdk`** - Safe, idiomatic Rust wrapper

For optional features like logging integration, see the [User Guide](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/user_guide.html).

## Quick Start

**Prerequisites:**
- Rust 1.80 or later
- NVIDIA Attestation SDK C library (`libnvat.so.1`)
- Clang/LLVM (for bindgen)

**Using system-installed library:**
```bash
export NVAT_USE_SYSTEM_LIB=1
cargo build
cargo run --example basic_remote_attestation
```

For detailed installation instructions, local development setup, and bindings generation, see the [Introduction](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/introduction.html).

## Building from Source

For SDK developers:

1. **Build the C++ SDK:**
```bash
cd ../nv-attestation-sdk-cpp
make build-sdk
```

2. **Build the Rust workspace:**
```bash
cd ../nv-attestation-sdk-rust
cargo build --workspace
```

3. **Run examples:**
```bash
export LD_LIBRARY_PATH=$(pwd)/../nv-attestation-sdk-cpp/build:$LD_LIBRARY_PATH
cargo run --example basic_remote_attestation
```

For more details, see the [Development Guide](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/development.html).

## Fully Static Builds (musl)

The SDK can be built as a fully static `x86_64-unknown-linux-musl` binary with no
runtime shared-library dependencies. Because the underlying C++ SDK and its
dependencies (OpenSSL, curl, xmlsec, libxml2, zlib, libc++) must all be built for
musl, a complete musl C/C++ toolchain is required. The provided script uses
[Zig](https://ziglang.org/) (`python3 -m ziglang`) as that toolchain, so no system
musl cross-compiler needs to be installed.

**One-command build (recommended):**
```bash
./scripts/build-musl.sh
```

This will:
1. Install the Zig toolchain via `pip` if it is not already available.
2. Build static musl `zlib` and `libxml2` into `../.musl-cache/deps` (cached).
3. Build the C++ SDK (`libnvat.a` plus OpenSSL/curl/xmlsec/regorus) for musl into
   `../nv-attestation-sdk-cpp/build-musl`.
4. Build the Rust workspace and examples for `x86_64-unknown-linux-musl`.

The resulting example binaries under
`target/x86_64-unknown-linux-musl/debug/examples/` are statically linked
(`ldd` reports "not a dynamic executable").

**Relevant build knobs (used by the script, also usable directly):**
- `NVAT_STATIC_LINK=1` — force static linking of `libnvat` and its native
  dependencies (implied automatically for `*-musl` targets).
- `NVAT_CPP_BUILD_DIR=<dir>` — point `nv-attestation-sdk-sys` at an out-of-tree
  C++ build directory (e.g. `build-musl`).
- `NVAT_MUSL_DEPS_PREFIX=<dir>` — prefix containing the prebuilt static
  `libxml2`/`zlib` used at link time.
- `NVAT_CXX_RUNTIME=c++,c++abi,unwind` — C++ runtime libraries to link (libc++
  when using the Zig toolchain).

On the CMake side, pass `-DNVAT_MUSL_DEPS_PREFIX=<dir>` to make the C++ build use
the prebuilt static `libxml2`/`zlib` instead of the system (glibc) copies.

### Redistributable artifact

To produce a tarball that downstream projects can link against, run the build
with packaging enabled (or call the packaging step directly):

```bash
NVAT_PACKAGE=1 ./scripts/build-musl.sh
# or, after a build:
./scripts/package-musl.sh
```

This writes `dist/nvat-<version>-<target>-libcxx.tar.gz` (plus a `.sha256`)
containing:

- `include/nvat.h` — public C header
- `lib/*.a` — `libnvat`, every transitive static dependency, and the C++ runtime
  (`libc++.a`/`libc++abi.a`)
- `lib/libnvat_bundled.a` — a single merged archive (link just this one)
- `lib/pkgconfig/nvat.pc` — use with `pkg-config --define-prefix --static`

A downstream consumer can then link the single bundled archive with a musl C++
toolchain, e.g.:

```bash
zig cc -static consumer.c -Iinclude lib/libnvat_bundled.a -lpthread -ldl -lm -o consumer
```

The [`Release static musl artifact`](../.github/workflows/release-musl.yaml)
GitHub Actions workflow builds and attaches this tarball to GitHub Releases (and
can be run manually via *Run workflow*).

### Consuming from a third-party Rust crate (`download` feature)

A downstream Rust project can link the SDK statically **without** building the
C++ SDK, installing a C/C++ toolchain, or configuring a custom linker. Enable the
`download` feature and the build script fetches the prebuilt release tarball for
the crate version + target, extracts it, and emits every link directive itself.
Because the merged archive already carries the C++ runtime and `libm`/`libpthread`/
`libdl` come from Rust's self-contained musl libc, the **default linker** links a
fully static binary.

```toml
# Cargo.toml of the downstream project
[dependencies]
nv-attestation-sdk = { version = "1.2.2", features = ["download"] }
```

```bash
rustup target add x86_64-unknown-linux-musl
cargo build --target x86_64-unknown-linux-musl
```

That's it — no environment variable, no `.cargo/config.toml`, no
`NVAT_STATIC_LINK`/`NVAT_CPP_BUILD_DIR`, and no `RUSTFLAGS`. By default the build
script downloads the artifact for the crate version from the official GitHub
Releases (`v<version>` tag).

Artifact source resolution (first match wins):

- `NVAT_ARTIFACT_URL` — full URL to the `nvat-<version>-<target>-libcxx.tar.gz`
  tarball.
- `NVAT_ARTIFACT_BASE` — release download base URL (e.g. a fork or private
  mirror); the asset name is appended.
- otherwise the built-in default base is used:
  `https://github.com/NVIDIA/attestation-sdk/releases/download/v<version>`.

For a fork/testing, override the base once (env or `.cargo/config.toml [env]`):

```toml
# .cargo/config.toml in the downstream project
[env]
NVAT_ARTIFACT_BASE = "https://github.com/<you>/attestation-sdk/releases/download/v1.2.2"
```

The checksum is verified automatically: `NVAT_ARTIFACT_SHA256` if set, otherwise
the sibling `<asset>.sha256` published alongside the tarball. `NVAT_PREFIX=<dir>`
links an already-extracted artifact (offline / air-gapped builds).

## Usage & Examples

See the [User Guide](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/user_guide.html) for comprehensive usage examples, API documentation, and detailed guides.

## Documentation

- [Introduction & Installation](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/introduction.html)
- [User Guide](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/user_guide.html)
- [Configuration](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/configuration.html)
- [Development Guide](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-rust/development.html)
- [Claims Schema](https://docs.nvidia.com/attestation/nv-attestation-sdk-cpp/latest/sdk-c/claims_schema.html)

## Support

- GitHub Issues: https://github.com/NVIDIA/attestation-sdk/issues
- Email: attestation-support@nvidia.com

## License

This project follows the same license as the NVIDIA Attestation SDK.
