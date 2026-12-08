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

echo "=== Stage 1/5: Generate Dark & Light app icons + menu bar templates ==="
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${ROOT_DIR}/build/icons"

echo "=== Stage 2/5: Swift 6 strict build (-warnings-as-errors) ==="
swift build -Xswiftc -warnings-as-errors

echo "=== Stage 3/5: Run Formal, Property, Contract & E2E tests ==="
TEST_FLAGS=(-Xswiftc -warnings-as-errors)
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
if [[ -d "${CLT_FRAMEWORKS}" ]]; then
    TEST_FLAGS+=(-Xswiftc "-F${CLT_FRAMEWORKS}" -Xlinker "-F${CLT_FRAMEWORKS}")
fi
# Partition Stage 3 into four disjoint, exhaustive passes (A ∪ B ∪ C ∪ ¬(A∪B∪C) = 100% of tests)
# so CPU-bound BFS/Core benchmarks and subprocess-heavy Compute suites never starve FSEvents/timer
# tests on 3-vCPU CI runners.
FORMAL_FILTER='^HimalayaFormalTests\.'
CORE_CPU_FILTER='^HimalayaPropertyTests\.(CorePropertyTests|UsageCoreTests|UsageAdversarialTests|UsageExporterTests|DesignSystemContractTests|ArchitectureAndSafetyContractTests)/'
COMPUTE_SUBPROCESS_FILTER='^(HimalayaPropertyTests\.(ColabCorePropertyTests|ComputeInfraFoundationTests|ColabInfraContractTests|ComputeViewModelTests|CodingAgentBindingTests)|HimalayaE2ETests\.ColabPipelineE2ETests)/'
COMBINED_CPU_FILTER='^(HimalayaFormalTests\.|HimalayaPropertyTests\.(CorePropertyTests|UsageCoreTests|UsageAdversarialTests|UsageExporterTests|DesignSystemContractTests|ArchitectureAndSafetyContractTests|ColabCorePropertyTests|ComputeInfraFoundationTests|ColabInfraContractTests|ComputeViewModelTests|CodingAgentBindingTests)/|HimalayaE2ETests\.ColabPipelineE2ETests/)'
swift test "${TEST_FLAGS[@]}" --filter "${FORMAL_FILTER}"
swift test "${TEST_FLAGS[@]}" --skip-build --filter "${CORE_CPU_FILTER}"
swift test "${TEST_FLAGS[@]}" --skip-build --filter "${COMPUTE_SUBPROCESS_FILTER}"
swift test "${TEST_FLAGS[@]}" --skip-build --skip "${COMBINED_CPU_FILTER}"

echo "=== Stage 4/5: Assemble and inside-out ad-hoc sign build/${APP_NAME}.app ==="
bash "${ROOT_DIR}/scripts/bundle.sh" ${EXTRA_BUNDLE_ARGS[@]+"${EXTRA_BUNDLE_ARGS[@]}"}

echo "=== Stage 5/5: Verify signature, DisplayLink formal safety gate & isolated --cli-status JSON contract ==="
codesign --verify --deep --strict "${APP_DIR}"
bash "${ROOT_DIR}/scripts/check_displaylink_safety.sh" "${APP_EXEC}"

TMP_CLI_DIR=""
cleanup_verify_tmp() {
    if [[ -n "${TMP_CLI_DIR}" && -d "${TMP_CLI_DIR}" ]]; then
        rm -rf "${TMP_CLI_DIR}"
    fi
}
trap cleanup_verify_tmp EXIT

TMP_CLI_DIR="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/himalaya-cli-status.XXXXXX")" && pwd -P)"
chmod 700 "${TMP_CLI_DIR}"

# Allocate an ephemeral loopback port from 127.0.0.1:0 so --cli-status never touches host daemons or LAN IPs.
CLI_TEST_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

cat > "${TMP_CLI_DIR}/preferences.json" <<EOF
{
  "appearance": "dark",
  "autoCheckForUpdates": false,
  "autoDownloadUpdates": false,
  "launchAtLogin": false
}
EOF
chmod 600 "${TMP_CLI_DIR}/preferences.json"

cat > "${TMP_CLI_DIR}/config.json" <<EOF
{
  "routingMode": "externalProxy",
  "preset": "custom",
  "portMode": "mixed",
  "host": "127.0.0.1",
  "mixedPort": ${CLI_TEST_PORT},
  "socksPort": ${CLI_TEST_PORT},
  "httpPort": ${CLI_TEST_PORT},
  "httpsPort": ${CLI_TEST_PORT},
  "selectedSourceAppPath": null,
  "preLaunchGateEnabled": true,
  "blockUDP": true
}
EOF
chmod 600 "${TMP_CLI_DIR}/config.json"

CLI_JSON="$("${APP_EXEC}" --cli-status --app-support-dir "${TMP_CLI_DIR}" --skip-app-discovery)"
CLI_JSON_RAW="${CLI_JSON}" python3 - "${CLI_TEST_PORT}" <<'PY'
import json
import os
import re
import sys

expected_port = int(sys.argv[1])
raw = os.environ["CLI_JSON_RAW"]
payload = json.loads(raw)

assert payload.get("app") == "Himalaya", f"Unexpected app: {payload.get('app')}"
assert payload.get("appearance") == "dark", f"Isolated preferences.json not loaded: {payload.get('appearance')}"
assert payload.get("discoveredApps") == [], f"Expected empty discoveredApps with --skip-app-discovery: {payload.get('discoveredApps')}"

proxy = payload.get("proxy") or {}
assert proxy.get("host") == "127.0.0.1", f"Non-loopback proxy host in --cli-status: {proxy.get('host')}"
assert proxy.get("mixedPort") == expected_port, f"Isolated config.json port {expected_port} not loaded: {proxy.get('mixedPort')}"
assert proxy.get("selectedSourceAppPath") is None, f"Unexpected selectedSourceAppPath: {proxy.get('selectedSourceAppPath')}"

host_users_prefix = "/" + "Users" + "/"
assert host_users_prefix not in raw, "Host user directory leaked in --cli-status output"
assert "/Applications/" not in raw, "Host /Applications path leaked in --cli-status output"

# Every IPv4 outside the static noProxy CIDR list must strictly be 127.0.0.1.
scrubbed = dict(payload)
scrubbed_proxy = dict(proxy)
scrubbed_proxy.pop("noProxy", None)
scrubbed["proxy"] = scrubbed_proxy
scrubbed_text = json.dumps(scrubbed)
for ip in re.findall(r"(?<![0-9.])(?:\d{1,3}\.){3}\d{1,3}(?![0-9.])", scrubbed_text):
    assert ip == "127.0.0.1", f"Non-loopback IPv4 leaked in --cli-status output: {ip}"
PY
echo "${CLI_JSON}"

if [[ "${RUN_GUI_SMOKE}" -eq 1 ]]; then
    echo "=== Optional GUI Smoke (--gui-smoke sandboxed JSON contract) ==="
    GUI_SMOKE_JSON="$("${APP_EXEC}" --gui-smoke)"
    echo "${GUI_SMOKE_JSON}"
    echo "${GUI_SMOKE_JSON}" | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report.get("guiSmoke") == "ok", f"guiSmoke != ok: {report}"
failures = report.get("failures")
assert not failures, f"guiSmoke failures: {failures}"
assert report.get("allOverlayScrollersOK") is True, f"allOverlayScrollersOK != True: {report}"
assert report.get("narrow640OverflowOK") is True, f"narrow640OverflowOK != True: {report}"
assert report.get("narrow640Audits", 0) >= 12, f"narrow640Audits < 12: {report}"
'
fi

echo "=== ALL 5 STAGES PASSED ==="
