#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/build/c"
mkdir -p "${OUT_DIR}"

UNIVERSAL=0
for arg in "$@"; do
    case "$arg" in
        --universal)
            UNIVERSAL=1
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

COMMON_FLAGS=(-std=c11 -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.0)

if [[ "${UNIVERSAL}" -eq 1 ]]; then
    ARCH_FLAGS=(-arch arm64 -arch x86_64)
else
    HOST_ARCH="$(uname -m)"
    ARCH_FLAGS=(-arch "${HOST_ARCH}")
fi

echo "[build_c] Building libhimalaya_proxy.dylib (${ARCH_FLAGS[*]})..."
clang "${COMMON_FLAGS[@]}" "${ARCH_FLAGS[@]}" \
    -dynamiclib \
    -install_name "@loader_path/libhimalaya_proxy.dylib" \
    -o "${OUT_DIR}/libhimalaya_proxy.dylib" \
    "${ROOT_DIR}/C/proxy_interpose.c"

echo "[build_c] Building HimalayaGateLauncher (${ARCH_FLAGS[*]})..."
clang "${COMMON_FLAGS[@]}" "${ARCH_FLAGS[@]}" \
    -o "${OUT_DIR}/HimalayaGateLauncher" \
    "${ROOT_DIR}/C/gate_launcher.c"

echo "[build_c] Building himalaya_test_target (${ARCH_FLAGS[*]})..."
clang "${COMMON_FLAGS[@]}" "${ARCH_FLAGS[@]}" \
    -o "${OUT_DIR}/himalaya_test_target" \
    "${ROOT_DIR}/C/test_target.c"

echo "[build_c] Done -> ${OUT_DIR}"
