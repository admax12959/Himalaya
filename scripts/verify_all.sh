#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

EXTRA_BUNDLE_ARGS=()
for arg in "$@"; do
    case "$arg" in
        --dmg)
            EXTRA_BUNDLE_ARGS+=(--dmg)
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

echo "=== Stage 1/6: Build C11 zero-TUN engine (-Wall -Wextra -Werror) ==="
bash "${ROOT_DIR}/scripts/build_c.sh"

echo "=== Stage 2/6: Generate Dark & Light app icons + menu bar templates ==="
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${ROOT_DIR}/build/icons"

echo "=== Stage 3/6: Swift 6 strict build (-warnings-as-errors) ==="
swift build -Xswiftc -warnings-as-errors

echo "=== Stage 4/6: Run Formal, Property, Contract & E2E tests ==="
TEST_FLAGS=(-Xswiftc -warnings-as-errors)
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
if [[ -d "${CLT_FRAMEWORKS}" ]]; then
    TEST_FLAGS+=(-Xswiftc "-F${CLT_FRAMEWORKS}" -Xlinker "-F${CLT_FRAMEWORKS}")
fi
swift test "${TEST_FLAGS[@]}"

echo "=== Stage 5/6: Assemble and ad-hoc sign build/Himalaya.app ==="
bash "${ROOT_DIR}/scripts/bundle.sh" "${EXTRA_BUNDLE_ARGS[@]}"

echo "=== Stage 6/6: Verify signature & --cli-status JSON contract ==="
codesign --verify --deep --strict "${ROOT_DIR}/build/Himalaya.app"
CLI_JSON="$("${ROOT_DIR}/build/Himalaya.app/Contents/MacOS/Himalaya" --cli-status)"
echo "${CLI_JSON}" | python3 -m json.tool > /dev/null
echo "${CLI_JSON}"

echo "=== ALL 6 STAGES PASSED ==="
