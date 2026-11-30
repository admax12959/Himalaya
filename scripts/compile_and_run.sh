#!/usr/bin/env bash
# Terminate only this repo's build/Himalaya.app instance, package, launch, and verify liveness.
# Host Safety Red Line (AGENTS.md §3): NEVER touches Antigravity.app or any user proxy process.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
APP_BUNDLE="${ROOT_DIR}/build/${APP_NAME}.app"
APP_EXEC="${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

BUILD_CONFIG="release"
RUN_TESTS=0
BUNDLE_ARGS=()
AUTO_STOP=0

log()  { printf '[compile_and_run] %s\n' "$*"; }
fail() { printf '[compile_and_run] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [--debug | --release] [--universal] [--test] [--auto-stop] [--help]

Safely stops any running instance of ${APP_EXEC}, rebuilds via scripts/bundle.sh,
launches ${APP_BUNDLE}, waits 2.5 seconds, and verifies the process stays alive without crashing.
EOF
}

for arg in "$@"; do
    case "$arg" in
        --debug)
            BUILD_CONFIG="debug"
            ;;
        --release)
            BUILD_CONFIG="release"
            ;;
        --universal)
            BUNDLE_ARGS+=(--universal)
            ;;
        --test|-t)
            RUN_TESTS=1
            ;;
        --auto-stop)
            AUTO_STOP=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $arg"
            ;;
    esac
done

# Strict literal path match: ONLY matches THIS repository's build/Himalaya.app binary.
find_repo_app_pids() {
    ps -axo pid=,command= | awk -v target="${APP_EXEC}" '
        {
            pid = $1
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
            if ($0 == target || index($0, target " ") == 1) {
                print pid
            }
        }
    '
}

stop_repo_app_instances() {
    local pids=()
    while IFS= read -r pid; do
        [[ -n "${pid}" ]] && pids+=("${pid}")
    done < <(find_repo_app_pids)

    if [[ "${#pids[@]}" -eq 0 ]]; then
        return 0
    fi

    log "Stopping existing repo ${APP_NAME} instance(s): ${pids[*]}"
    for pid in "${pids[@]}"; do
        kill -TERM "${pid}" 2>/dev/null || true
    done

    for _ in {1..20}; do
        local remaining=()
        while IFS= read -r pid; do
            [[ -n "${pid}" ]] && remaining+=("${pid}")
        done < <(find_repo_app_pids)
        if [[ "${#remaining[@]}" -eq 0 ]]; then
            return 0
        fi
        sleep 0.1
    done

    while IFS= read -r pid; do
        if [[ -n "${pid}" ]]; then
            log "Force-terminating unresponsive repo ${APP_NAME} PID ${pid}"
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    done < <(find_repo_app_pids)
}

stop_repo_app_instances

if [[ "${RUN_TESTS}" -eq 1 ]]; then
    log "Running swift test..."
    TEST_FLAGS=(-Xswiftc -warnings-as-errors)
    CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
    if [[ -d "${CLT_FRAMEWORKS}" ]]; then
        TEST_FLAGS+=(-Xswiftc "-F${CLT_FRAMEWORKS}" -Xlinker "-F${CLT_FRAMEWORKS}")
    fi
    (cd "${ROOT_DIR}" && swift test "${TEST_FLAGS[@]}")
fi

log "Packaging ${APP_NAME} (${BUILD_CONFIG})..."
bash "${ROOT_DIR}/scripts/bundle.sh" "--${BUILD_CONFIG}" ${BUNDLE_ARGS[@]+"${BUNDLE_ARGS[@]}"}

if [[ ! -x "${APP_EXEC}" ]]; then
    fail "Packaged executable missing: ${APP_EXEC}"
fi

LAUNCH_EPOCH="$(date +%s)"
log "Launching ${APP_BUNDLE}..."
if ! open "${APP_BUNDLE}" 2>/dev/null; then
    log "WARN: 'open' failed; launching binary directly."
    "${APP_EXEC}" >/dev/null 2>&1 &
    disown || true
fi

log "Waiting 2.5s to verify GUI liveness and zero startup crash..."
sleep 2.5

ALIVE_PIDS=()
while IFS= read -r pid; do
    [[ -n "${pid}" ]] && ALIVE_PIDS+=("${pid}")
done < <(find_repo_app_pids)

if [[ "${#ALIVE_PIDS[@]}" -eq 0 ]]; then
    CRASH_DIR="${HOME}/Library/Logs/DiagnosticReports"
    if [[ -d "${CRASH_DIR}" ]]; then
        RECENT_CRASH="$(find "${CRASH_DIR}" -maxdepth 1 -name "${APP_NAME}-*.ips" -type f -print0 2>/dev/null \
            | xargs -0 stat -f '%m %N' 2>/dev/null \
            | awk -v t="${LAUNCH_EPOCH}" '$1 >= (t - 2) { $1=""; sub(/^ /, ""); print }' \
            | tail -n 1 || true)"
        if [[ -n "${RECENT_CRASH}" ]]; then
            log "Recent crash report detected: ${RECENT_CRASH}"
        fi
    fi
    fail "${APP_NAME} exited or crashed within 2.5s of launch."
fi

PRIMARY_PID="${ALIVE_PIDS[0]}"
METRICS="$(ps -p "${PRIMARY_PID}" -o pid=,%cpu=,rss=,etime= | awk '{printf "PID=%s CPU=%s%% RSS=%.1fMB (%s KB) Elapsed=%s", $1, $2, $3/1024.0, $3, $4}')"
log "OK: ${APP_NAME} is alive -> ${METRICS}"

if [[ "${AUTO_STOP}" -eq 1 ]]; then
    log "Auto-stopping ${APP_NAME} after liveness verification..."
    stop_repo_app_instances
fi
