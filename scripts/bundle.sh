#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
BUNDLE_ID="${BUNDLE_ID:-dev.himalaya.macos}"
MARKETING_VERSION="${MARKETING_VERSION:-0.6.1}"
BUILD_NUMBER="${BUILD_NUMBER:-61}"
MACOS_MIN_VERSION="${MACOS_MIN_VERSION:-14.0}"

SEMVER_CORE_REGEX='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "${MARKETING_VERSION}" =~ ${SEMVER_CORE_REGEX} ]]; then
    echo "[bundle] ERROR: MARKETING_VERSION '${MARKETING_VERSION}' must be a strict 3-part SemVer (X.Y.Z)." >&2
    exit 1
fi

RELEASE_VERSION="${RELEASE_VERSION:-${MARKETING_VERSION}}"
if [[ "${RELEASE_VERSION}" != "${MARKETING_VERSION}" && "${RELEASE_VERSION}" != "${MARKETING_VERSION}-"* ]]; then
    echo "[bundle] ERROR: RELEASE_VERSION '${RELEASE_VERSION}' must equal MARKETING_VERSION '${MARKETING_VERSION}' or start with '${MARKETING_VERSION}-'." >&2
    exit 1
fi

INFERRED_CHANNEL=""
if [[ "${RELEASE_VERSION}" == "${MARKETING_VERSION}" ]]; then
    INFERRED_CHANNEL="stable"
else
    RELEASE_SUFFIX="${RELEASE_VERSION#"${MARKETING_VERSION}-"}"
    if [[ "${RELEASE_SUFFIX}" =~ ^(rc|beta|alpha)\.([1-9][0-9]*)$ ]]; then
        INFERRED_CHANNEL="${BASH_REMATCH[1]}"
    elif [[ "${RELEASE_SUFFIX}" =~ ^nightly\.([0-9]{8})\.([1-9][0-9]*)$ ]]; then
        NIGHTLY_YMD="${BASH_REMATCH[1]}"
        if ! python3 -c 'import datetime, sys; dt = datetime.datetime.strptime(sys.argv[1], "%Y%m%d"); sys.exit(0 if dt.year >= 2000 else 1)' "${NIGHTLY_YMD}" >/dev/null 2>&1; then
            echo "[bundle] ERROR: Invalid nightly calendar date '${NIGHTLY_YMD}' in RELEASE_VERSION '${RELEASE_VERSION}'." >&2
            exit 1
        fi
        INFERRED_CHANNEL="nightly"
    else
        echo "[bundle] ERROR: RELEASE_VERSION '${RELEASE_VERSION}' does not match supported 5-stage formats (${MARKETING_VERSION}, ${MARKETING_VERSION}-rc.N, ${MARKETING_VERSION}-beta.N, ${MARKETING_VERSION}-alpha.N, ${MARKETING_VERSION}-nightly.YYYYMMDD.N)." >&2
        exit 1
    fi
fi

if [[ -z "${RELEASE_CHANNEL:-}" ]]; then
    RELEASE_CHANNEL="${INFERRED_CHANNEL}"
else
    case "${RELEASE_CHANNEL}" in
        stable|rc|beta|alpha|nightly) ;;
        *)
            echo "[bundle] ERROR: Invalid RELEASE_CHANNEL '${RELEASE_CHANNEL}'. Expected stable, rc, beta, alpha, or nightly." >&2
            exit 1
            ;;
    esac
    if [[ "${RELEASE_CHANNEL}" != "${INFERRED_CHANNEL}" ]]; then
        echo "[bundle] ERROR: RELEASE_CHANNEL '${RELEASE_CHANNEL}' conflicts with RELEASE_VERSION '${RELEASE_VERSION}' (inferred '${INFERRED_CHANNEL}')." >&2
        exit 1
    fi
fi

BUILD_DIR="${ROOT_DIR}/build"
APP_DIR="${BUILD_DIR}/${APP_NAME}.app"
MAKE_DMG=0
BUILD_CONFIG="release"
UNIVERSAL=0

for arg in "$@"; do
    case "$arg" in
        --dmg)
            MAKE_DMG=1
            ;;
        --debug)
            BUILD_CONFIG="debug"
            ;;
        --release)
            BUILD_CONFIG="release"
            ;;
        --universal)
            UNIVERSAL=1
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

HOST_ARCH="$(uname -m)"
ARCH_LIST=()
if [[ -n "${ARCHES:-}" ]]; then
    # shellcheck disable=SC2206
    ARCH_LIST=( ${ARCHES} )
elif [[ "${UNIVERSAL}" -eq 1 ]]; then
    ARCH_LIST=(arm64 x86_64)
else
    ARCH_LIST=("${HOST_ARCH}")
fi

echo "[bundle] 1/4 Ensuring icon assets..."
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${BUILD_DIR}/icons"

echo "[bundle] 2/4 Building ${APP_NAME} (${BUILD_CONFIG}, arches: ${ARCH_LIST[*]})..."
BUILT_BINARIES=()
if [[ "${#ARCH_LIST[@]}" -eq 1 && -z "${ARCHES:-}" && "${UNIVERSAL}" -eq 0 ]]; then
    swift build -c "${BUILD_CONFIG}" -Xswiftc -warnings-as-errors
    BIN_PATH="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/${APP_NAME}"
    if [[ ! -x "${BIN_PATH}" ]]; then
        echo "Missing built executable: ${BIN_PATH}" >&2
        exit 1
    fi
    BUILT_BINARIES+=("${BIN_PATH}")
else
    for ARCH in "${ARCH_LIST[@]}"; do
        swift build -c "${BUILD_CONFIG}" --arch "${ARCH}" -Xswiftc -warnings-as-errors
        ARCH_BIN="${ROOT_DIR}/.build/${ARCH}-apple-macosx/${BUILD_CONFIG}/${APP_NAME}"
        if [[ ! -x "${ARCH_BIN}" ]]; then
            echo "Missing built executable for ${ARCH}: ${ARCH_BIN}" >&2
            exit 1
        fi
        BUILT_BINARIES+=("${ARCH_BIN}")
    done
fi

echo "[bundle] 3/4 Assembling ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources" "${APP_DIR}/Contents/Frameworks"

TARGET_EXEC="${APP_DIR}/Contents/MacOS/${APP_NAME}"
if [[ "${#BUILT_BINARIES[@]}" -gt 1 ]]; then
    lipo -create "${BUILT_BINARIES[@]}" -output "${TARGET_EXEC}"
else
    cp "${BUILT_BINARIES[0]}" "${TARGET_EXEC}"
fi
chmod 755 "${TARGET_EXEC}"

ACTUAL_ARCHES="$(lipo -archs "${TARGET_EXEC}")"
for ARCH in "${ARCH_LIST[@]}"; do
    if [[ " ${ACTUAL_ARCHES} " != *" ${ARCH} "* ]]; then
        echo "ERROR: ${TARGET_EXEC} missing expected arch ${ARCH} (have: ${ACTUAL_ARCHES})" >&2
        exit 1
    fi
done

# Embed icons
cp "${BUILD_DIR}/icons/Himalaya.icns" "${APP_DIR}/Contents/Resources/Himalaya.icns"
cp "${BUILD_DIR}/icons/menubar-18.png" "${APP_DIR}/Contents/Resources/menubar-18.png"
cp "${BUILD_DIR}/icons/menubar-36.png" "${APP_DIR}/Contents/Resources/menubar-36.png"
cp "${BUILD_DIR}/icons/menubar-54.png" "${APP_DIR}/Contents/Resources/menubar-54.png"

BUILD_TIMESTAMP="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
GIT_COMMIT="$(git -C "${ROOT_DIR}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"

cat > "${APP_DIR}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>Himalaya</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>HimalayaReleaseVersion</key>
    <string>${RELEASE_VERSION}</string>
    <key>HimalayaReleaseChannel</key>
    <string>${RELEASE_CHANNEL}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MACOS_MIN_VERSION}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>BuildTimestamp</key>
    <string>${BUILD_TIMESTAMP}</string>
    <key>GitCommit</key>
    <string>${GIT_COMMIT}</string>
</dict>
</plist>
EOF

echo "[bundle] 4/4 Stripping xattrs & inside-out ad-hoc signing (TN2206) ${APP_DIR}..."
chmod -R u+w "${APP_DIR}"
xattr -cr "${APP_DIR}"
find "${APP_DIR}" -name '._*' -delete

# Apple TN2206 inside-out signing (never use --deep when signing; reserve --deep for --verify only)
if compgen -G "${APP_DIR}/Contents/Frameworks/*.framework" >/dev/null; then
    for fw in "${APP_DIR}/Contents/Frameworks/"*.framework; do
        while IFS= read -r -d '' bin; do
            codesign --force --sign - --options runtime "${bin}"
        done < <(find "${fw}" -type f -perm -111 -print0)
        codesign --force --sign - --options runtime "${fw}"
    done
fi

codesign --force --sign - --options runtime "${APP_DIR}"

codesign --verify --deep --strict "${APP_DIR}"

echo "[bundle] Verified signed app: ${APP_DIR} (${RELEASE_VERSION} [channel=${RELEASE_CHANNEL}, short=${MARKETING_VERSION}] build ${BUILD_NUMBER}, arches: ${ACTUAL_ARCHES})"

if [[ "${MAKE_DMG}" -eq 1 ]]; then
    DMG_PATH="${BUILD_DIR}/${APP_NAME}.dmg"
    STAGE_DIR="${BUILD_DIR}/dmg_stage"
    rm -rf "${STAGE_DIR}" "${DMG_PATH}" "${DMG_PATH}.sha256"
    mkdir -p "${STAGE_DIR}"
    cp -R "${APP_DIR}" "${STAGE_DIR}/${APP_NAME}.app"
    ln -s /Applications "${STAGE_DIR}/Applications"

    STAGE_KB="$(du -sk "${STAGE_DIR}" | awk '{print $1}')"
    DMG_SIZE_MB="$(( STAGE_KB / 1024 + 64 ))"
    echo "[bundle] Creating DMG -> ${DMG_PATH} (staged ${STAGE_KB} KB, container ${DMG_SIZE_MB} MB)..."
    CREATE_OK=0
    for attempt in 1 2 3; do
        if hdiutil create -volname "${APP_NAME}" \
            -size "${DMG_SIZE_MB}m" \
            -srcfolder "${STAGE_DIR}" \
            -ov -format UDZO \
            "${DMG_PATH}"; then
            CREATE_OK=1
            break
        fi
        if [[ "${attempt}" -lt 3 ]]; then
            echo "[bundle] hdiutil create transient failure (attempt ${attempt}/3); retrying in 3s..." >&2
            sleep 3
        fi
    done
    if [[ "${CREATE_OK}" -ne 1 ]]; then
        echo "[bundle] ERROR: hdiutil create failed after 3 attempts: ${DMG_PATH}" >&2
        exit 1
    fi
    rm -rf "${STAGE_DIR}"

    echo "[bundle] Verifying DMG..."
    VERIFY_OK=0
    for attempt in 1 2 3; do
        if hdiutil verify "${DMG_PATH}"; then
            VERIFY_OK=1
            break
        fi
        if [[ "${attempt}" -lt 3 ]]; then
            echo "[bundle] hdiutil verify transient failure (attempt ${attempt}/3); retrying in 2s..." >&2
            sleep 2
        fi
    done
    if [[ "${VERIFY_OK}" -ne 1 ]]; then
        echo "[bundle] ERROR: hdiutil verify failed after 3 attempts: ${DMG_PATH}" >&2
        exit 1
    fi
    shasum -a 256 "${DMG_PATH}" | tee "${DMG_PATH}.sha256"
fi
