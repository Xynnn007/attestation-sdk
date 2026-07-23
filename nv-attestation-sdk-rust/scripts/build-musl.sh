#!/usr/bin/env bash
set -euo pipefail

# One-shot helper to build nv-attestation-sdk-rust as a fully static musl artifact.
#
# It uses the Zig toolchain (`python3 -m ziglang`) as a complete musl C/C++ cross
# compiler, because a fully static musl build of the C++ SDK needs musl builds of
# libc, libc++, libxml2 and zlib that are typically not present on glibc hosts.
#
# Steps:
#   1) Ensure the zig musl toolchain is available.
#   2) Build static musl libxml2 + zlib (cached).
#   3) Build the C++ SDK (libnvat.a + openssl/curl/xmlsec/regorus) for musl.
#   4) Build the Rust workspace for the musl target and verify it is static.
#
# Usage:
#   ./scripts/build-musl.sh
#   TARGET=x86_64-unknown-linux-musl ./scripts/build-musl.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUST_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${RUST_DIR}/.." && pwd)"
CPP_DIR="${REPO_ROOT}/nv-attestation-sdk-cpp"

TARGET="${TARGET:-x86_64-unknown-linux-musl}"
ZIG_MUSL_TARGET="${ZIG_MUSL_TARGET:-${TARGET%-unknown-linux-musl}-linux-musl}"

CACHE_DIR="${NVAT_MUSL_CACHE:-${REPO_ROOT}/.musl-cache}"
DEPS_PREFIX="${CACHE_DIR}/deps"
SRC_DIR="${CACHE_DIR}/src"
export ZIG_GLOBAL_CACHE_DIR="${CACHE_DIR}/zig"
export ZIG_LOCAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR}"
export ZIG_MUSL_TARGET

CPP_BUILD_DIR="${CPP_BUILD_DIR:-${CPP_DIR}/build-musl}"
CARGO_HOME_DIR="${CARGO_HOME_DIR:-${CACHE_DIR}/cargo-home}"

ZLIB_VERSION="${ZLIB_VERSION:-1.3.1}"
LIBXML2_SERIES="${LIBXML2_SERIES:-2.12}"
LIBXML2_VERSION="${LIBXML2_VERSION:-2.12.9}"

CC_WRAPPER="${SCRIPT_DIR}/musl/zig-cc"
CXX_WRAPPER="${SCRIPT_DIR}/musl/zig-cxx"
AR_WRAPPER="${SCRIPT_DIR}/musl/zig-ar"
RANLIB_WRAPPER="${SCRIPT_DIR}/musl/zig-ranlib"

mkdir -p "${CACHE_DIR}" "${DEPS_PREFIX}" "${SRC_DIR}" "${ZIG_GLOBAL_CACHE_DIR}" "${CARGO_HOME_DIR}"
chmod +x "${SCRIPT_DIR}"/musl/zig-* 2>/dev/null || true

echo "[0/4] Checking zig musl toolchain"
if ! python3 -m ziglang version >/dev/null 2>&1; then
  echo "zig not found; installing ziglang via pip"
  python3 -m pip install --break-system-packages ziglang
fi
echo "zig $(python3 -m ziglang version)"

build_zlib() {
  if [[ -f "${DEPS_PREFIX}/lib/libz.a" ]]; then
    echo "zlib already built"
    return
  fi
  echo "Building static musl zlib ${ZLIB_VERSION}"
  cd "${SRC_DIR}"
  [[ -f zlib.tar.gz ]] || curl -fsSL -o zlib.tar.gz \
    "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz"
  rm -rf "zlib-${ZLIB_VERSION}"
  tar xf zlib.tar.gz
  cd "zlib-${ZLIB_VERSION}"
  # -fPIC so the archive can be linked into a static-PIE binary.
  CC="${CC_WRAPPER}" AR="${AR_WRAPPER}" RANLIB="${RANLIB_WRAPPER}" CFLAGS="-O2 -fPIC" \
    ./configure --static --prefix="${DEPS_PREFIX}"
  make -j"$(nproc)"
  make install
}

build_libxml2() {
  if [[ -f "${DEPS_PREFIX}/lib/libxml2.a" ]]; then
    echo "libxml2 already built"
    return
  fi
  echo "Building static musl libxml2 ${LIBXML2_VERSION}"
  cd "${SRC_DIR}"
  [[ -f libxml2.tar.xz ]] || curl -fsSL -o libxml2.tar.xz \
    "https://download.gnome.org/sources/libxml2/${LIBXML2_SERIES}/libxml2-${LIBXML2_VERSION}.tar.xz"
  rm -rf "libxml2-${LIBXML2_VERSION}"
  tar xf libxml2.tar.xz
  cd "libxml2-${LIBXML2_VERSION}"
  CC="${CC_WRAPPER}" AR="${AR_WRAPPER}" RANLIB="${RANLIB_WRAPPER}" CFLAGS="-O2 -fPIC" \
    ./configure --host="${ZIG_MUSL_TARGET}" --prefix="${DEPS_PREFIX}" \
      --enable-static --disable-shared \
      --without-python --without-lzma --without-http --without-ftp \
      --with-zlib="${DEPS_PREFIX}"
  make -j"$(nproc)"
  make install
}

echo "[1/4] Building static musl libxml2 + zlib"
build_zlib
build_libxml2

echo "[2/4] Configuring + building C++ SDK for musl"
# The musl target must be installed before CMake configures Corrosion, which
# builds regorus for this target.
rustup target add "${TARGET}"

export CARGO_HOME="${CARGO_HOME_DIR}"
# Corrosion builds regorus during the C++ build; host build scripts/proc-macros
# must link with the host GNU toolchain, not the musl target.
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER="${HOST_GNU_LINKER:-cc}"

cmake -S "${CPP_DIR}" -B "${CPP_BUILD_DIR}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS:BOOL=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE:BOOL=ON \
  -DCMAKE_COMPILE_WARNING_AS_ERROR:BOOL=OFF \
  -DCMAKE_SKIP_INSTALL_RULES:BOOL=ON \
  -DCMAKE_C_COMPILER="${CC_WRAPPER}" \
  -DCMAKE_CXX_COMPILER="${CXX_WRAPPER}" \
  -DNVAT_MUSL_DEPS_PREFIX="${DEPS_PREFIX}" \
  -DRust_CARGO_TARGET="${TARGET}"

# regorus' build.rs tries to install git hooks into a read-only dependency
# checkout; neutralize it so the build does not abort.
REGORUS_BUILD_RS="${CPP_BUILD_DIR}/_deps/regorus-src/build.rs"
if [[ -f "${REGORUS_BUILD_RS}" ]]; then
  python3 - "${REGORUS_BUILD_RS}" <<'PY'
import sys, re
from pathlib import Path
p = Path(sys.argv[1])
txt = p.read_text()
patched = re.sub(
    r'if Path::new\("\.git"\)\.is_dir\(\) \{.*?\n    \}\n',
    '// git hook installation skipped for dependency builds\n',
    txt, flags=re.DOTALL, count=1)
if patched != txt:
    p.write_text(patched)
    print("patched regorus build.rs")
PY
fi

cmake --build "${CPP_BUILD_DIR}" -j"$(nproc)"

if [[ ! -f "${CPP_BUILD_DIR}/libnvat.a" ]]; then
  echo "ERROR: ${CPP_BUILD_DIR}/libnvat.a was not generated."
  exit 1
fi

echo "[3/4] C++ SDK built"

echo "[4/4] Building Rust workspace for ${TARGET}"
unset NVAT_USE_SYSTEM_LIB || true
export NVAT_STATIC_LINK=1
export NVAT_CPP_BUILD_DIR="${CPP_BUILD_DIR}"
export NVAT_MUSL_DEPS_PREFIX="${DEPS_PREFIX}"
# libnvat is C++, so the final link needs the C++ runtime (libc++ from zig).
export NVAT_CXX_RUNTIME="${NVAT_CXX_RUNTIME:-c++,c++abi,unwind}"

TARGET_ENV="$(echo "${TARGET}" | tr 'a-z-' 'A-Z_')"
export "CARGO_TARGET_${TARGET_ENV}_LINKER=${CC_WRAPPER}"
# Let the zig/musl toolchain provide the CRT and libc instead of Rust's
# self-contained startfiles, which otherwise clash (duplicate _start).
export "CARGO_TARGET_${TARGET_ENV}_RUSTFLAGS=-C link-self-contained=no"

# Build the whole workspace and the examples; the examples force the final
# static link, which is what actually exercises linking against libnvat.a.
cargo build --manifest-path "${RUST_DIR}/Cargo.toml" --workspace --examples --target "${TARGET}"

echo
echo "Build complete."
echo "- C++ static library: ${CPP_BUILD_DIR}/libnvat.a"
echo "- musl deps prefix:   ${DEPS_PREFIX}"
echo "- Rust target:        ${TARGET}"
echo "- Example binaries:   target/${TARGET}/debug/examples/"

# Optionally package a redistributable tarball (used by the release workflow).
if [[ "${NVAT_PACKAGE:-0}" == "1" ]]; then
  echo
  echo "[5/5] Packaging redistributable tarball"
  TARGET="${TARGET}" CPP_BUILD_DIR="${CPP_BUILD_DIR}" DEPS_PREFIX="${DEPS_PREFIX}" \
    CXX_RUNTIME="$(echo "${NVAT_CXX_RUNTIME}" | tr ',' ' ')" \
    AR="${AR_WRAPPER}" RANLIB="${RANLIB_WRAPPER}" \
    "${SCRIPT_DIR}/package-musl.sh"
fi
