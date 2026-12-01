#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
APP_DIR="${ROOT_DIR}/build/${APP_NAME}.app"
APP_EXEC="${APP_DIR}/Contents/MacOS/${APP_NAME}"

EXTRA_BUNDLE_ARGS=()
RUN_GUI_SMOKE=0

for arg in "$@"; do
    case "$arg" in
        --dmg)
            EXTRA_BUNDLE_ARGS+=(--dmg)
            ;;
        --universal)
            EXTRA_BUNDLE_ARGS+=(--universal)
            ;;
        --gui-smoke)
            RUN_GUI_SMOKE=1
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

echo "=== Stage 5/6: Assemble and inside-out ad-hoc sign build/${APP_NAME}.app ==="
bash "${ROOT_DIR}/scripts/bundle.sh" ${EXTRA_BUNDLE_ARGS[@]+"${EXTRA_BUNDLE_ARGS[@]}"}

echo "=== Stage 6/6: Verify signature, DisplayLink formal safety gate & --cli-status JSON contract ==="
codesign --verify --deep --strict "${APP_DIR}"
bash "${ROOT_DIR}/scripts/check_displaylink_safety.sh" "${APP_EXEC}"

CLI_JSON="$("${APP_EXEC}" --cli-status)"
echo "${CLI_JSON}" | python3 -m json.tool > /dev/null
echo "${CLI_JSON}"

if [[ "${RUN_GUI_SMOKE}" -eq 1 ]]; then
    echo "=== Optional GUI Smoke (--gui-smoke JSON contract & compile_and_run.sh --auto-stop) ==="
    GUI_SMOKE_JSON="$("${APP_EXEC}" --gui-smoke)"
    echo "${GUI_SMOKE_JSON}"
    echo "${GUI_SMOKE_JSON}" | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report.get("guiSmoke") == "ok", f"guiSmoke != ok: {report}"
failures = report.get("failures")
assert not failures, f"guiSmoke failures: {failures}"
assert report.get("allOverlayScrollersOK") is True, f"allOverlayScrollersOK != True: {report}"
'
    bash "${ROOT_DIR}/scripts/compile_and_run.sh" --auto-stop
fi

echo "=== ALL 6 STAGES PASSED ==="
