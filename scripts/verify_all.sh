#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

TMP_CLI_DIR=""
CLEAN_TEST_HOME=""
cleanup_verify_tmp() {
    if [[ -n "${TMP_CLI_DIR}" && -d "${TMP_CLI_DIR}" ]]; then
        rm -rf "${TMP_CLI_DIR}"
    fi
    if [[ -n "${CLEAN_TEST_HOME}" && -d "${CLEAN_TEST_HOME}" ]]; then
        rm -rf "${CLEAN_TEST_HOME}"
    fi
}
trap cleanup_verify_tmp EXIT

if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
MARKETING_VERSION="${MARKETING_VERSION:?MARKETING_VERSION is required in version.env}"
APP_DIR="${ROOT_DIR}/build/${APP_NAME}.app"
APP_EXEC="${APP_DIR}/Contents/MacOS/${APP_NAME}"
INFO_PLIST="${APP_DIR}/Contents/Info.plist"

SEMVER_CORE_REGEX='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "${MARKETING_VERSION}" =~ ${SEMVER_CORE_REGEX} ]]; then
    echo "ERROR: MARKETING_VERSION '${MARKETING_VERSION}' must be a strict 3-part SemVer (X.Y.Z)." >&2
    exit 1
fi

EXPECTED_RELEASE_VERSION="${RELEASE_VERSION:-${MARKETING_VERSION}}"
if [[ "${EXPECTED_RELEASE_VERSION}" != "${MARKETING_VERSION}" && "${EXPECTED_RELEASE_VERSION}" != "${MARKETING_VERSION}-"* ]]; then
    echo "ERROR: RELEASE_VERSION '${EXPECTED_RELEASE_VERSION}' must equal MARKETING_VERSION '${MARKETING_VERSION}' or start with '${MARKETING_VERSION}-'." >&2
    exit 1
fi

INFERRED_RELEASE_CHANNEL=""
if [[ "${EXPECTED_RELEASE_VERSION}" == "${MARKETING_VERSION}" ]]; then
    INFERRED_RELEASE_CHANNEL="stable"
else
    RELEASE_SUFFIX="${EXPECTED_RELEASE_VERSION#"${MARKETING_VERSION}-"}"
    if [[ "${RELEASE_SUFFIX}" =~ ^(rc|beta|alpha)\.([1-9][0-9]*)$ ]]; then
        INFERRED_RELEASE_CHANNEL="${BASH_REMATCH[1]}"
    elif [[ "${RELEASE_SUFFIX}" =~ ^nightly\.([0-9]{8})\.([1-9][0-9]*)$ ]]; then
        NIGHTLY_YMD="${BASH_REMATCH[1]}"
        if ! python3 -c 'import datetime, sys; dt = datetime.datetime.strptime(sys.argv[1], "%Y%m%d"); sys.exit(0 if dt.year >= 2000 else 1)' "${NIGHTLY_YMD}" >/dev/null 2>&1; then
            echo "ERROR: Invalid nightly calendar date '${NIGHTLY_YMD}' in RELEASE_VERSION '${EXPECTED_RELEASE_VERSION}'." >&2
            exit 1
        fi
        INFERRED_RELEASE_CHANNEL="nightly"
    else
        echo "ERROR: RELEASE_VERSION '${EXPECTED_RELEASE_VERSION}' does not match supported 5-stage release formats." >&2
        exit 1
    fi
fi

if [[ -z "${RELEASE_CHANNEL:-}" ]]; then
    EXPECTED_RELEASE_CHANNEL="${INFERRED_RELEASE_CHANNEL}"
else
    case "${RELEASE_CHANNEL}" in
        stable|rc|beta|alpha|nightly) ;;
        *)
            echo "ERROR: Invalid RELEASE_CHANNEL '${RELEASE_CHANNEL}'. Expected stable, rc, beta, alpha, or nightly." >&2
            exit 1
            ;;
    esac
    if [[ "${RELEASE_CHANNEL}" != "${INFERRED_RELEASE_CHANNEL}" ]]; then
        echo "ERROR: RELEASE_CHANNEL '${RELEASE_CHANNEL}' conflicts with RELEASE_VERSION '${EXPECTED_RELEASE_VERSION}' (inferred '${INFERRED_RELEASE_CHANNEL}')." >&2
        exit 1
    fi
    EXPECTED_RELEASE_CHANNEL="${RELEASE_CHANNEL}"
fi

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
TEST_FLAGS=(-Xswiftc -warnings-as-errors)
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
if [[ -d "${CLT_FRAMEWORKS}" ]]; then
    TEST_FLAGS+=(-Xswiftc "-F${CLT_FRAMEWORKS}" -Xlinker "-F${CLT_FRAMEWORKS}")
fi
swift build -Xswiftc -warnings-as-errors
swift build --build-tests "${TEST_FLAGS[@]}"

echo "=== Stage 3/5: Run Formal, Property, Contract & E2E tests (isolated clean HOME) ==="
CLEAN_TEST_HOME="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/himalaya-clean-home.XXXXXX")" && pwd -P)"
chmod 700 "${CLEAN_TEST_HOME}"
# Partition Stage 3 into five strictly disjoint, exhaustive passes (A ∪ B ∪ C ∪ D ∪ ¬(A∪B∪C∪D) = 100% of tests):
# 1) Formal BFS/TLA+ proofs
# 2) ComputeInfraFoundationTests isolated with --no-parallel so process-wide /dev/fd leak checks have zero sibling FD noise
# 3) CPU-bound Core/Usage/Contract benchmarks
# 4) Subprocess-heavy Compute, E2E, Release/Updater packaging suites (hdiutil/clang/codesign/python3)
# 5) Remaining lightweight ViewModel, FSEvents, and timer suites unstarved on 3-vCPU CI runners.
FORMAL_FILTER='^HimalayaFormalTests\.'
FD_ISOLATED_FILTER='^HimalayaPropertyTests\.ComputeInfraFoundationTests/'
CORE_CPU_FILTER='^HimalayaPropertyTests\.(CorePropertyTests|UsageCoreTests|UsageAdversarialTests|UsageExporterTests|DesignSystemContractTests|ArchitectureAndSafetyContractTests)/'
COMPUTE_SUBPROCESS_FILTER='^(HimalayaPropertyTests\.(ColabCorePropertyTests|ColabBugRegressionPropertyTests|ColabInfraContractTests|ColabSSHReapAndGuardsTests|ComputeViewModelTests|CodingAgentBindingTests|ReleasePipelineContractTests|UpdaterContractTests)/|HimalayaE2ETests\.)'
COMBINED_CPU_FILTER='^(HimalayaFormalTests\.|HimalayaPropertyTests\.(ComputeInfraFoundationTests|CorePropertyTests|UsageCoreTests|UsageAdversarialTests|UsageExporterTests|DesignSystemContractTests|ArchitectureAndSafetyContractTests|ColabCorePropertyTests|ColabBugRegressionPropertyTests|ColabInfraContractTests|ColabSSHReapAndGuardsTests|ComputeViewModelTests|CodingAgentBindingTests|ReleasePipelineContractTests|UpdaterContractTests)/|HimalayaE2ETests\.)'
HOME="${CLEAN_TEST_HOME}" CFFIXED_USER_HOME="${CLEAN_TEST_HOME}" HIMALAYA_TEST_SANDBOX=1 swift test "${TEST_FLAGS[@]}" --skip-build --filter "${FORMAL_FILTER}"
HOME="${CLEAN_TEST_HOME}" CFFIXED_USER_HOME="${CLEAN_TEST_HOME}" HIMALAYA_TEST_SANDBOX=1 swift test "${TEST_FLAGS[@]}" --skip-build --no-parallel --filter "${FD_ISOLATED_FILTER}"
HOME="${CLEAN_TEST_HOME}" CFFIXED_USER_HOME="${CLEAN_TEST_HOME}" HIMALAYA_TEST_SANDBOX=1 swift test "${TEST_FLAGS[@]}" --skip-build --filter "${CORE_CPU_FILTER}"
HOME="${CLEAN_TEST_HOME}" CFFIXED_USER_HOME="${CLEAN_TEST_HOME}" HIMALAYA_TEST_SANDBOX=1 swift test "${TEST_FLAGS[@]}" --skip-build --filter "${COMPUTE_SUBPROCESS_FILTER}"
HOME="${CLEAN_TEST_HOME}" CFFIXED_USER_HOME="${CLEAN_TEST_HOME}" HIMALAYA_TEST_SANDBOX=1 swift test "${TEST_FLAGS[@]}" --skip-build --skip "${COMBINED_CPU_FILTER}"

echo "=== Stage 4/5: Assemble and inside-out ad-hoc sign build/${APP_NAME}.app ==="
RELEASE_VERSION="${EXPECTED_RELEASE_VERSION}" \
RELEASE_CHANNEL="${EXPECTED_RELEASE_CHANNEL}" \
bash "${ROOT_DIR}/scripts/bundle.sh" ${EXTRA_BUNDLE_ARGS[@]+"${EXTRA_BUNDLE_ARGS[@]}"}

codesign --verify --deep --strict "${APP_DIR}"
PLIST_SHORT_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INFO_PLIST}" 2>/dev/null || true)"
PLIST_RELEASE_VERSION="$(/usr/libexec/PlistBuddy -c "Print :HimalayaReleaseVersion" "${INFO_PLIST}" 2>/dev/null || true)"
PLIST_RELEASE_CHANNEL="$(/usr/libexec/PlistBuddy -c "Print :HimalayaReleaseChannel" "${INFO_PLIST}" 2>/dev/null || true)"
if [[ -z "${PLIST_SHORT_VERSION}" || "${PLIST_SHORT_VERSION}" != "${MARKETING_VERSION}" ]]; then
    echo "ERROR: Info.plist CFBundleShortVersionString mismatch (expected '${MARKETING_VERSION}', got '${PLIST_SHORT_VERSION}')." >&2
    exit 1
fi
if [[ -z "${PLIST_RELEASE_VERSION}" || "${PLIST_RELEASE_VERSION}" != "${EXPECTED_RELEASE_VERSION}" ]]; then
    echo "ERROR: Info.plist HimalayaReleaseVersion mismatch (expected '${EXPECTED_RELEASE_VERSION}', got '${PLIST_RELEASE_VERSION}')." >&2
    exit 1
fi
if [[ -z "${PLIST_RELEASE_CHANNEL}" || "${PLIST_RELEASE_CHANNEL}" != "${EXPECTED_RELEASE_CHANNEL}" ]]; then
    echo "ERROR: Info.plist HimalayaReleaseChannel mismatch (expected '${EXPECTED_RELEASE_CHANNEL}', got '${PLIST_RELEASE_CHANNEL}')." >&2
    exit 1
fi
echo "Verified signed Info.plist: CFBundleShortVersionString=${PLIST_SHORT_VERSION}, HimalayaReleaseVersion=${PLIST_RELEASE_VERSION}, HimalayaReleaseChannel=${PLIST_RELEASE_CHANNEL}"

echo "=== Stage 5/5: Verify signature, DisplayLink formal safety gate & isolated --cli-status JSON contract ==="
codesign --verify --deep --strict "${APP_DIR}"
bash "${ROOT_DIR}/scripts/check_displaylink_safety.sh" "${APP_EXEC}"

TMP_CLI_DIR="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/himalaya-cli-status.XXXXXX")" && pwd -P)"
chmod 700 "${TMP_CLI_DIR}"

# Allocate a free loopback port outside macOS kernel outbound ephemeral pool (49152..65535) to avoid TOCTOU collisions.
CLI_TEST_PORT="$(python3 -c '
import random, socket
start = random.randint(20000, 44000)
for offset in range(1000):
    port = 20000 + ((start - 20000 + offset) % 25000)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", port))
        print(port)
        s.close()
        raise SystemExit(0)
    except OSError:
        s.close()
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
')"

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
