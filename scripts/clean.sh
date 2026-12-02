#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
BUILD_DIR="${ROOT_DIR}/build"
MODE="keep-app"
DRY_RUN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--keep-app | --all] [--dry-run] [--help]

Clean intermediate build artifacts to keep local disk usage lean (AGENTS.md §4).

Options:
  --keep-app   (default) Remove .build/, build/icons/, build/snapshots/, build/dmg_stage/
               while preserving build/${APP_NAME}.app and build/${APP_NAME}.dmg*.
  --all        Remove all build artifacts including build/${APP_NAME}.app and build/${APP_NAME}.dmg*.
  --dry-run    Show what would be removed and estimated reclaimable space without deleting.
  -h, --help   Show this help message.
EOF
}

for arg in "$@"; do
    case "$arg" in
        --keep-app)
            MODE="keep-app"
            ;;
        --all)
            MODE="all"
            ;;
        --dry-run)
            DRY_RUN=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[clean] ERROR: Unknown option: $arg" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -z "${ROOT_DIR}" || "${ROOT_DIR}" == "/" ]]; then
    echo "[clean] ERROR: Refusing unsafe ROOT_DIR='${ROOT_DIR}'" >&2
    exit 1
fi

total_size_kb() {
    local sum=0
    local p kb
    for p in "$@"; do
        if [[ -e "$p" ]]; then
            kb="$(du -sk "$p" 2>/dev/null | awk '{print $1}')"
            sum=$((sum + ${kb:-0}))
        fi
    done
    echo "${sum}"
}

format_kb() {
    local kb="$1"
    awk -v kb="${kb}" 'BEGIN {
        if (kb >= 1048576) {
            printf "%.2f GB", kb / 1048576.0
        } else if (kb >= 1024) {
            printf "%.1f MB", kb / 1024.0
        } else {
            printf "%d KB", kb
        }
    }'
}

TARGETS=()
if [[ "${MODE}" == "all" ]]; then
    TARGETS=(
        "${ROOT_DIR}/.build"
        "${BUILD_DIR}"
    )
else
    TARGETS=(
        "${ROOT_DIR}/.build"
        "${BUILD_DIR}/icons"
        "${BUILD_DIR}/snapshots"
        "${BUILD_DIR}/dmg_stage"
    )
fi

BEFORE_KB="$(total_size_kb "${ROOT_DIR}/.build" "${BUILD_DIR}")"
echo "[clean] Mode: ${MODE}$([[ "${DRY_RUN}" -eq 1 ]] && echo " (dry-run)")"
echo "[clean] Build footprint before: $(format_kb "${BEFORE_KB}")"

REMOVED_ANY=0
ESTIMATED_RECLAIM_KB=0
for target in "${TARGETS[@]}"; do
    if [[ -e "${target}" ]]; then
        size_kb="$(total_size_kb "${target}")"
        ESTIMATED_RECLAIM_KB=$((ESTIMATED_RECLAIM_KB + size_kb))
        rel_path="${target#"${ROOT_DIR}/"}"
        if [[ "${DRY_RUN}" -eq 1 ]]; then
            echo "[clean] [dry-run] Would remove ${rel_path} ($(format_kb "${size_kb}"))"
        else
            echo "[clean] Removing ${rel_path} ($(format_kb "${size_kb}"))"
            rm -rf "${target}"
        fi
        REMOVED_ANY=1
    fi
done

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[clean] [dry-run] Would free: $(format_kb "${ESTIMATED_RECLAIM_KB}")"
    exit 0
fi

# Remove empty build/ directory if nothing remains inside
if [[ -d "${BUILD_DIR}" ]] && [[ -z "$(ls -A "${BUILD_DIR}")" ]]; then
    rmdir "${BUILD_DIR}"
fi

AFTER_KB="$(total_size_kb "${ROOT_DIR}/.build" "${BUILD_DIR}")"
FREED_KB=$((BEFORE_KB - AFTER_KB))
if [[ "${FREED_KB}" -lt 0 ]]; then
    FREED_KB=0
fi

if [[ "${REMOVED_ANY}" -eq 0 ]]; then
    echo "[clean] Nothing to clean."
fi

echo "[clean] Build footprint after:  $(format_kb "${AFTER_KB}")"
echo "[clean] Disk space freed:       $(format_kb "${FREED_KB}")"
if [[ "${MODE}" == "keep-app" ]]; then
    if [[ -d "${BUILD_DIR}/${APP_NAME}.app" ]]; then
        echo "[clean] Preserved: build/${APP_NAME}.app"
    fi
    if [[ -f "${BUILD_DIR}/${APP_NAME}.dmg" ]]; then
        echo "[clean] Preserved: build/${APP_NAME}.dmg"
    fi
fi
