#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_ENV_PATH="${ROOT_DIR}/version.env"

usage() {
    cat <<'EOF'
Usage:
  bash scripts/cut_release.sh --channel <stable|rc|beta|alpha|nightly> [--version X.Y.Z] [--build N] [--dry-run] [--apply] [--dispatch]

Options:
  --channel <name>   Required release channel: stable, rc, beta, alpha, or nightly.
  --version <X.Y.Z>  Optional target MARKETING_VERSION (strict 3-part SemVer). Defaults to version.env.
  --build <N>        Optional target BUILD_NUMBER (positive integer >= current BUILD_NUMBER).
  --dry-run          Safe preview mode (default): prints next tag, version.env preview, and release commands without modifying files or remotes.
  --apply            Atomically updates local version.env and prints next-step git/gh commands (never pushes or mutates remotes).
  --dispatch         Highlights GitHub Actions workflow_dispatch (`gh workflow run release.yml`) as the primary release command.
  -h, --help         Show this help message.
EOF
}

CHANNEL=""
OPT_VERSION=""
OPT_BUILD=""
EXPLICIT_DRY_RUN=0
APPLY=0
PREFER_DISPATCH=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --channel)
            if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
                echo "[cut_release] ERROR: --channel requires a value (stable|rc|beta|alpha|nightly)." >&2
                exit 1
            fi
            CHANNEL="$2"
            shift 2
            ;;
        --channel=*)
            CHANNEL="${1#*=}"
            shift
            ;;
        --version)
            if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
                echo "[cut_release] ERROR: --version requires a 3-part SemVer value (X.Y.Z)." >&2
                exit 1
            fi
            OPT_VERSION="$2"
            shift 2
            ;;
        --version=*)
            OPT_VERSION="${1#*=}"
            shift
            ;;
        --build)
            if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
                echo "[cut_release] ERROR: --build requires a positive integer value." >&2
                exit 1
            fi
            OPT_BUILD="$2"
            shift 2
            ;;
        --build=*)
            OPT_BUILD="${1#*=}"
            shift
            ;;
        --dry-run)
            EXPLICIT_DRY_RUN=1
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --dispatch)
            PREFER_DISPATCH=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[cut_release] ERROR: Unknown option '$1'." >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ "${EXPLICIT_DRY_RUN}" -eq 1 && "${APPLY}" -eq 1 ]]; then
    echo "[cut_release] ERROR: Cannot combine --dry-run and --apply." >&2
    exit 1
fi

if [[ -z "${CHANNEL}" ]]; then
    echo "[cut_release] ERROR: Missing required --channel <stable|rc|beta|alpha|nightly>." >&2
    usage >&2
    exit 1
fi

channel_rank() {
    case "$1" in
        nightly) echo 0 ;;
        alpha)   echo 1 ;;
        beta)    echo 2 ;;
        rc)      echo 3 ;;
        stable)  echo 4 ;;
        *)       return 1 ;;
    esac
}

if ! TARGET_RANK="$(channel_rank "${CHANNEL}")"; then
    echo "[cut_release] ERROR: Invalid --channel '${CHANNEL}'. Expected stable, rc, beta, alpha, or nightly." >&2
    exit 1
fi

if [[ ! -f "${VERSION_ENV_PATH}" ]]; then
    echo "[cut_release] ERROR: Missing ${VERSION_ENV_PATH}." >&2
    exit 1
fi

if ! git -C "${ROOT_DIR}" rev-parse --git-dir >/dev/null 2>&1; then
    echo "[cut_release] ERROR: ${ROOT_DIR} is not a git repository." >&2
    exit 1
fi

# shellcheck disable=SC1090
source "${VERSION_ENV_PATH}"

APP_NAME="${APP_NAME:-Himalaya}"
BUNDLE_ID="${BUNDLE_ID:-dev.himalaya.macos}"
CURRENT_VERSION="${MARKETING_VERSION:?MARKETING_VERSION is required in version.env}"
CURRENT_BUILD="${BUILD_NUMBER:?BUILD_NUMBER is required in version.env}"
MACOS_MIN_VERSION="${MACOS_MIN_VERSION:-14.0}"

SEMVER_CORE_REGEX='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
POS_INT_REGEX='^[1-9][0-9]*$'

if [[ ! "${CURRENT_VERSION}" =~ ${SEMVER_CORE_REGEX} ]]; then
    echo "[cut_release] ERROR: Current MARKETING_VERSION '${CURRENT_VERSION}' in version.env is not a valid 3-part SemVer." >&2
    exit 1
fi
if [[ ! "${CURRENT_BUILD}" =~ ${POS_INT_REGEX} ]]; then
    echo "[cut_release] ERROR: Current BUILD_NUMBER '${CURRENT_BUILD}' in version.env is not a positive integer." >&2
    exit 1
fi

compare_core_semver() {
    local lhs="$1"
    local rhs="$2"
    local l_major l_minor l_patch r_major r_minor r_patch
    IFS='.' read -r l_major l_minor l_patch <<< "${lhs}"
    IFS='.' read -r r_major r_minor r_patch <<< "${rhs}"
    if (( l_major != r_major )); then
        (( l_major < r_major )) && echo -1 || echo 1
        return
    fi
    if (( l_minor != r_minor )); then
        (( l_minor < r_minor )) && echo -1 || echo 1
        return
    fi
    if (( l_patch != r_patch )); then
        (( l_patch < r_patch )) && echo -1 || echo 1
        return
    fi
    echo 0
}

if [[ -n "${OPT_VERSION}" ]]; then
    if [[ ! "${OPT_VERSION}" =~ ${SEMVER_CORE_REGEX} ]]; then
        echo "[cut_release] ERROR: Invalid --version '${OPT_VERSION}'. Expected strict 3-part SemVer X.Y.Z without leading 'v' or prerelease suffix." >&2
        exit 1
    fi
    VER_CMP="$(compare_core_semver "${OPT_VERSION}" "${CURRENT_VERSION}")"
    if (( VER_CMP < 0 )); then
        echo "[cut_release] ERROR: Target --version '${OPT_VERSION}' is lower than current version.env MARKETING_VERSION '${CURRENT_VERSION}' (fail-closed against version regression)." >&2
        exit 1
    fi
    TARGET_VERSION="${OPT_VERSION}"
else
    TARGET_VERSION="${CURRENT_VERSION}"
fi

if [[ -n "${OPT_BUILD}" ]]; then
    if [[ ! "${OPT_BUILD}" =~ ${POS_INT_REGEX} ]]; then
        echo "[cut_release] ERROR: Invalid --build '${OPT_BUILD}'. Expected a positive integer without leading zeros." >&2
        exit 1
    fi
    if (( OPT_BUILD < CURRENT_BUILD )); then
        echo "[cut_release] ERROR: Target --build '${OPT_BUILD}' is lower than current BUILD_NUMBER '${CURRENT_BUILD}' (fail-closed against CFBundleVersion regression)." >&2
        exit 1
    fi
    TARGET_BUILD="${OPT_BUILD}"
else
    if [[ "${TARGET_VERSION}" != "${CURRENT_VERSION}" ]]; then
        TARGET_BUILD="$(( CURRENT_BUILD + 1 ))"
    else
        TARGET_BUILD="${CURRENT_BUILD}"
    fi
fi

# Fail-closed check 1: Stable tag v<TARGET_VERSION> must not already exist for ANY channel cut on TARGET_VERSION.
if git -C "${ROOT_DIR}" rev-parse -q --verify "refs/tags/v${TARGET_VERSION}" >/dev/null 2>&1; then
    if [[ "${CHANNEL}" == "stable" ]]; then
        echo "[cut_release] ERROR: Stable tag 'v${TARGET_VERSION}' already exists. Pass a bumped --version X.Y.Z for the next release." >&2
    else
        echo "[cut_release] ERROR: Stable tag 'v${TARGET_VERSION}' already exists; refusing to cut '${CHANNEL}' prerelease for an already-finalized version. Pass --version with the next target SemVer." >&2
    fi
    exit 1
fi

# Fail-closed check 2: Scan existing prerelease tags for v<TARGET_VERSION>-* to enforce stage monotonicity and sequence calculation.
ESCAPED_TV="${TARGET_VERSION//./\\.}"
PRERELEASE_SEQ_REGEX="^v${ESCAPED_TV}-(rc|beta|alpha)\\.([1-9][0-9]*)$"
NIGHTLY_SEQ_REGEX="^v${ESCAPED_TV}-nightly\\.([0-9]{8})\\.([1-9][0-9]*)$"

MAX_STAGE_SEQ=0
MAX_NIGHTLY_YMD=""
MAX_NIGHTLY_TODAY_SEQ=0

if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    if [[ ! "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]]; then
        echo "[cut_release] ERROR: SOURCE_DATE_EPOCH '${SOURCE_DATE_EPOCH}' must be a non-negative integer timestamp." >&2
        exit 1
    fi
    UTC_YYYYMMDD="$(python3 -c 'import datetime, sys; dt = datetime.datetime.fromtimestamp(int(sys.argv[1]), tz=datetime.timezone.utc); sys.exit(1) if dt.year < 2000 else print(dt.strftime("%Y%m%d"))' "${SOURCE_DATE_EPOCH}")"
else
    UTC_YYYYMMDD="$(date -u +"%Y%m%d")"
fi

while IFS= read -r existing_tag; do
    [[ -z "${existing_tag}" ]] && continue
    existing_stage=""
    if [[ "${existing_tag}" =~ ${PRERELEASE_SEQ_REGEX} ]]; then
        existing_stage="${BASH_REMATCH[1]}"
        existing_seq="${BASH_REMATCH[2]}"
        if [[ "${existing_stage}" == "${CHANNEL}" ]] && (( existing_seq > MAX_STAGE_SEQ )); then
            MAX_STAGE_SEQ="${existing_seq}"
        fi
    elif [[ "${existing_tag}" =~ ${NIGHTLY_SEQ_REGEX} ]]; then
        existing_stage="nightly"
        existing_ymd="${BASH_REMATCH[1]}"
        existing_seq="${BASH_REMATCH[2]}"
        if [[ -z "${MAX_NIGHTLY_YMD}" || "${existing_ymd}" > "${MAX_NIGHTLY_YMD}" ]]; then
            MAX_NIGHTLY_YMD="${existing_ymd}"
        fi
        if [[ "${existing_ymd}" == "${UTC_YYYYMMDD}" ]] && (( existing_seq > MAX_NIGHTLY_TODAY_SEQ )); then
            MAX_NIGHTLY_TODAY_SEQ="${existing_seq}"
        fi
    else
        continue
    fi

    EXISTING_RANK="$(channel_rank "${existing_stage}")"
    if (( EXISTING_RANK > TARGET_RANK )); then
        echo "[cut_release] ERROR: Higher-maturity tag '${existing_tag}' (stage '${existing_stage}') already exists for ${TARGET_VERSION}; cutting '${CHANNEL}' would regress SemVer precedence." >&2
        exit 1
    fi
done < <(git -C "${ROOT_DIR}" tag -l "v${TARGET_VERSION}-*")

case "${CHANNEL}" in
    stable)
        NEXT_TAG="v${TARGET_VERSION}"
        IS_PRERELEASE="false"
        IS_LATEST="true"
        ;;
    rc|beta|alpha)
        NEXT_SEQ="$(( MAX_STAGE_SEQ + 1 ))"
        NEXT_TAG="v${TARGET_VERSION}-${CHANNEL}.${NEXT_SEQ}"
        IS_PRERELEASE="true"
        IS_LATEST="false"
        ;;
    nightly)
        if [[ -n "${MAX_NIGHTLY_YMD}" && "${UTC_YYYYMMDD}" < "${MAX_NIGHTLY_YMD}" ]]; then
            echo "[cut_release] ERROR: Existing nightly tag date '${MAX_NIGHTLY_YMD}' for ${TARGET_VERSION} is newer than UTC date '${UTC_YYYYMMDD}' (fail-closed against SemVer regression)." >&2
            exit 1
        fi
        NEXT_SEQ="$(( MAX_NIGHTLY_TODAY_SEQ + 1 ))"
        NEXT_TAG="v${TARGET_VERSION}-nightly.${UTC_YYYYMMDD}.${NEXT_SEQ}"
        IS_PRERELEASE="true"
        IS_LATEST="false"
        ;;
esac

if git -C "${ROOT_DIR}" rev-parse -q --verify "refs/tags/${NEXT_TAG}" >/dev/null 2>&1; then
    echo "[cut_release] ERROR: Computed tag '${NEXT_TAG}' already exists in git." >&2
    exit 1
fi

RELEASE_VERSION="${NEXT_TAG#v}"
VERSION_ENV_CHANGED=0
if [[ "${TARGET_VERSION}" != "${CURRENT_VERSION}" || "${TARGET_BUILD}" != "${CURRENT_BUILD}" ]]; then
    VERSION_ENV_CHANGED=1
fi

RENDERED_VERSION_ENV="$(cat <<EOF
APP_NAME="${APP_NAME}"
BUNDLE_ID="${BUNDLE_ID}"
MARKETING_VERSION="${TARGET_VERSION}"
BUILD_NUMBER="${TARGET_BUILD}"
MACOS_MIN_VERSION="${MACOS_MIN_VERSION}"
EOF
)"

MODE_LABEL="DRY-RUN (no files or remotes modified)"
if [[ "${APPLY}" -eq 1 ]]; then
    TMP_VERSION_ENV="$(mktemp "${ROOT_DIR}/version.env.tmp.XXXXXX")"
    printf '%s\n' "${RENDERED_VERSION_ENV}" > "${TMP_VERSION_ENV}"
    chmod 644 "${TMP_VERSION_ENV}"
    mv "${TMP_VERSION_ENV}" "${VERSION_ENV_PATH}"
    MODE_LABEL="APPLIED (updated local version.env; remote untouched)"
fi

CURRENT_BRANCH="$(git -C "${ROOT_DIR}" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "main")"

echo "=== Himalaya Release Cut Plan ==="
echo "Mode:                       ${MODE_LABEL}"
echo "Channel:                    ${CHANNEL}"
echo "Next Tag:                   ${NEXT_TAG}"
echo "HimalayaReleaseVersion:     ${RELEASE_VERSION}"
echo "HimalayaReleaseChannel:     ${CHANNEL}"
echo "CFBundleShortVersionString: ${TARGET_VERSION} (was ${CURRENT_VERSION})"
echo "CFBundleVersion:            ${TARGET_BUILD} (was ${CURRENT_BUILD})"
echo "GitHub prerelease:          ${IS_PRERELEASE}"
echo "GitHub latest:              ${IS_LATEST}"
echo ""
echo "--- version.env preview ---"
printf '%s\n' "${RENDERED_VERSION_ENV}"
echo "---------------------------"
echo ""

if [[ "${APPLY}" -eq 0 && "${VERSION_ENV_CHANGED}" -eq 1 ]]; then
    echo "Step 0 (apply version.env locally first):"
    echo "  bash scripts/cut_release.sh --channel ${CHANNEL} --version ${TARGET_VERSION} --build ${TARGET_BUILD} --apply"
    echo ""
fi

if [[ "${VERSION_ENV_CHANGED}" -eq 1 ]]; then
    echo "Commit & push version.env before triggering release:"
    echo "  git add version.env && git commit -m \"chore(release): prepare ${NEXT_TAG}\" && git push origin ${CURRENT_BRANCH}"
    echo ""
fi

DISPATCH_CMD="gh workflow run release.yml --ref ${CURRENT_BRANCH} -f channel=${CHANNEL} -f tag=${NEXT_TAG} -f draft=false"
TAG_PUSH_CMD="git tag -a ${NEXT_TAG} -m \"${APP_NAME} ${NEXT_TAG}\" && git push origin ${NEXT_TAG}"

if [[ "${PREFER_DISPATCH}" -eq 1 ]]; then
    echo "Option A (Recommended — GitHub Actions workflow_dispatch):"
    echo "  ${DISPATCH_CMD}"
    echo ""
    echo "Option B (Annotated Git Tag push):"
    echo "  ${TAG_PUSH_CMD}"
else
    echo "Option A (Annotated Git Tag push):"
    echo "  ${TAG_PUSH_CMD}"
    echo ""
    echo "Option B (GitHub Actions workflow_dispatch):"
    echo "  ${DISPATCH_CMD}"
fi
