#!/usr/bin/env bash
set -euo pipefail

# Package a completed musl build (see build-musl.sh) into a redistributable
# tarball that downstream projects can link against to produce a fully static
# musl binary.
#
# The tarball contains:
#   include/nvat.h                     - public C header
#   lib/*.a                            - libnvat + all transitive static deps
#   lib/libnvat_bundled.a              - single merged archive (convenience)
#   lib/pkgconfig/nvat.pc              - pkg-config file (use --define-prefix)
#   BUILDINFO.txt                      - toolchain / version metadata
#
# Alongside the tarball a matching .sha256 checksum file is produced.
#
# Usage:
#   ./scripts/package-musl.sh
#   VERSION=1.2.2 DIST_DIR=/tmp/dist ./scripts/package-musl.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUST_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${RUST_DIR}/.." && pwd)"
CPP_DIR="${REPO_ROOT}/nv-attestation-sdk-cpp"

TARGET="${TARGET:-x86_64-unknown-linux-musl}"
CPP_BUILD_DIR="${CPP_BUILD_DIR:-${CPP_DIR}/build-musl}"
CACHE_DIR="${NVAT_MUSL_CACHE:-${REPO_ROOT}/.musl-cache}"
DEPS_PREFIX="${DEPS_PREFIX:-${CACHE_DIR}/deps}"
DIST_DIR="${DIST_DIR:-${REPO_ROOT}/dist}"
# C++ runtime libraries the consumer must also link (space separated names).
CXX_RUNTIME="${CXX_RUNTIME:-c++ c++abi unwind}"

HEADER="${CPP_BUILD_DIR}/include/nvat.h"
if [[ ! -f "${HEADER}" ]]; then
  echo "ERROR: ${HEADER} not found. Run scripts/build-musl.sh first." >&2
  exit 1
fi

# Derive the version from the generated header unless overridden.
if [[ -z "${VERSION:-}" ]]; then
  VERSION="$(sed -n 's/^#define NVAT_VERSION_STRING "\(.*\)"/\1/p' "${HEADER}")"
  VERSION="${VERSION:-unknown}"
fi

PKG_NAME="nvat-${VERSION}-${TARGET}-libcxx"
STAGE_DIR="${DIST_DIR}/stage/${PKG_NAME}"

echo "Packaging ${PKG_NAME}"
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/lib/pkgconfig" "${STAGE_DIR}/include"

# --- Collect the static libraries -------------------------------------------
declare -a LIBS=(
  "${CPP_BUILD_DIR}/libnvat.a"
  "${CPP_BUILD_DIR}/openssl-install/lib/libssl.a"
  "${CPP_BUILD_DIR}/openssl-install/lib/libcrypto.a"
  "${CPP_BUILD_DIR}/curl-install/lib/libcurl.a"
  "${CPP_BUILD_DIR}/xmlsec-install/lib/libxmlsec1-openssl.a"
  "${CPP_BUILD_DIR}/xmlsec-install/lib/libxmlsec1.a"
  "${CPP_BUILD_DIR}/_deps/spdlog-build/libspdlog.a"
  "${CPP_BUILD_DIR}/_deps/fmt-build/libfmt.a"
  "${DEPS_PREFIX}/lib/libxml2.a"
  "${DEPS_PREFIX}/lib/libz.a"
)

# regorus_ffi output location depends on the cargo target; discover it.
REGORUS_A="${CPP_BUILD_DIR}/libregorus_ffi.a"
if [[ ! -f "${REGORUS_A}" ]]; then
  REGORUS_A="$(find "${CPP_BUILD_DIR}" -name libregorus_ffi.a -print -quit || true)"
fi
if [[ -n "${REGORUS_A}" && -f "${REGORUS_A}" ]]; then
  LIBS+=("${REGORUS_A}")
else
  echo "ERROR: libregorus_ffi.a not found under ${CPP_BUILD_DIR}." >&2
  exit 1
fi

for lib in "${LIBS[@]}"; do
  if [[ ! -f "${lib}" ]]; then
    echo "ERROR: expected static library not found: ${lib}" >&2
    exit 1
  fi
  cp -f "${lib}" "${STAGE_DIR}/lib/"
done

cp -f "${HEADER}" "${STAGE_DIR}/include/nvat.h"

# --- Include the C++ runtime (libc++ / libc++abi) ---------------------------
# libnvat is C++; a consumer linking with the default (non-C++) linker driver
# needs these archives. They are produced by the zig toolchain used to build
# the SDK; grab them from the zig cache.
ZIG_CACHE="${ZIG_GLOBAL_CACHE_DIR:-${CACHE_DIR}/zig}"
for cxxlib in libc++.a libc++abi.a; do
  found="$(find "${ZIG_CACHE}" -name "${cxxlib}" -print -quit 2>/dev/null || true)"
  if [[ -z "${found}" ]]; then
    echo "ERROR: ${cxxlib} not found under ${ZIG_CACHE}." >&2
    echo "       Run scripts/build-musl.sh (which builds with zig) first." >&2
    exit 1
  fi
  cp -f "${found}" "${STAGE_DIR}/lib/${cxxlib}"
done

# --- Build a single merged archive for easy consumption ---------------------
AR_TOOL="${AR:-ar}"
BUNDLE="${STAGE_DIR}/lib/libnvat_bundled.a"
MRI="$(mktemp)"
{
  echo "create ${BUNDLE}"
  for lib in "${STAGE_DIR}"/lib/*.a; do
    echo "addlib ${lib}"
  done
  echo "save"
  echo "end"
} > "${MRI}"
"${AR_TOOL}" -M < "${MRI}"
rm -f "${MRI}"
( cd "${STAGE_DIR}/lib" && "${RANLIB:-ranlib}" libnvat_bundled.a )

# --- pkg-config file --------------------------------------------------------
# Libs.private lists every transitive dependency so that
# `pkg-config --static --libs nvat` yields a working link line.
PRIVATE_LIBS="-lregorus_ffi -lspdlog -lfmt -lxmlsec1-openssl -lxmlsec1 -lcurl -lssl -lcrypto -lxml2 -lz"
for rt in ${CXX_RUNTIME}; do
  PRIVATE_LIBS+=" -l${rt}"
done
PRIVATE_LIBS+=" -lm -lpthread -ldl"

cat > "${STAGE_DIR}/lib/pkgconfig/nvat.pc" <<EOF
# Use with: pkg-config --define-prefix --static --cflags --libs nvat
prefix=/usr/local
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: nvat
Description: NVIDIA Attestation SDK (static, ${TARGET}, libc++)
Version: ${VERSION}
Libs: -L\${libdir} -lnvat
Libs.private: ${PRIVATE_LIBS}
Cflags: -I\${includedir}
EOF

# --- Build metadata ---------------------------------------------------------
cat > "${STAGE_DIR}/BUILDINFO.txt" <<EOF
package: ${PKG_NAME}
version: ${VERSION}
target:  ${TARGET}
cxx_runtime: ${CXX_RUNTIME}
zig: $(python3 -m ziglang version 2>/dev/null || echo "unknown")
built_at: $(date -u +%Y-%m-%dT%H:%M:%SZ)

Downstream usage:
  1. Extract this archive to a prefix, e.g. /opt/nvat.
  2. Link libnvat_bundled.a (single archive) OR use pkg-config:
       PKG_CONFIG_PATH=<prefix>/lib/pkgconfig \\
       pkg-config --define-prefix --static --cflags --libs nvat
  3. For a Rust consumer, set NVAT_USE_SYSTEM_LIB=1 with the header/libs on
     the standard search paths, or point the sys crate at this prefix.
  4. Link with a musl C++ toolchain (e.g. zig cc) and, for Rust, build with
     --target ${TARGET} and rustflags "-C link-self-contained=no".
EOF

# --- Tarball + checksum -----------------------------------------------------
mkdir -p "${DIST_DIR}"
TARBALL="${DIST_DIR}/${PKG_NAME}.tar.gz"
tar -C "${DIST_DIR}/stage" -czf "${TARBALL}" "${PKG_NAME}"
( cd "${DIST_DIR}" && sha256sum "${PKG_NAME}.tar.gz" > "${PKG_NAME}.tar.gz.sha256" )

echo
echo "Package created:"
echo "  ${TARBALL}"
echo "  ${TARBALL}.sha256"
ls -la "${TARBALL}"
cat "${DIST_DIR}/${PKG_NAME}.tar.gz.sha256"
