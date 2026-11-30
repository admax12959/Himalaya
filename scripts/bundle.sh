#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/build"
APP_DIR="${BUILD_DIR}/Himalaya.app"
MAKE_DMG=0
BUILD_CONFIG="release"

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
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

echo "[bundle] 1/5 Ensuring C11 artifacts..."
bash "${ROOT_DIR}/scripts/build_c.sh"

echo "[bundle] 2/5 Ensuring icon assets..."
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${BUILD_DIR}/icons"

echo "[bundle] 3/5 Building Himalaya (${BUILD_CONFIG})..."
swift build -c "${BUILD_CONFIG}" -Xswiftc -warnings-as-errors

BIN_PATH="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/Himalaya"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Missing built executable: ${BIN_PATH}" >&2
    exit 1
fi

echo "[bundle] 4/5 Assembling ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources" "${APP_DIR}/Contents/Frameworks"

cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/Himalaya"
chmod 755 "${APP_DIR}/Contents/MacOS/Himalaya"

# Embed C11 engine payloads inside Resources for RuntimeBuilder & runtime launching
cp "${BUILD_DIR}/c/libhimalaya_proxy.dylib" "${APP_DIR}/Contents/Resources/libhimalaya_proxy.dylib"
cp "${BUILD_DIR}/c/HimalayaGateLauncher" "${APP_DIR}/Contents/Resources/HimalayaGateLauncher"
chmod 755 "${APP_DIR}/Contents/Resources/libhimalaya_proxy.dylib" "${APP_DIR}/Contents/Resources/HimalayaGateLauncher"

# Embed icons
cp "${BUILD_DIR}/icons/Himalaya.icns" "${APP_DIR}/Contents/Resources/Himalaya.icns"
cp "${BUILD_DIR}/icons/menubar-18.png" "${APP_DIR}/Contents/Resources/menubar-18.png"
cp "${BUILD_DIR}/icons/menubar-36.png" "${APP_DIR}/Contents/Resources/menubar-36.png"
cp "${BUILD_DIR}/icons/menubar-54.png" "${APP_DIR}/Contents/Resources/menubar-54.png"

cat > "${APP_DIR}/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Himalaya</string>
    <key>CFBundleExecutable</key>
    <string>Himalaya</string>
    <key>CFBundleIconFile</key>
    <string>Himalaya</string>
    <key>CFBundleIdentifier</key>
    <string>dev.himalaya.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Himalaya</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.5.1</string>
    <key>CFBundleVersion</key>
    <string>51</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "[bundle] 5/5 Ad-hoc signing & verifying ${APP_DIR}..."
codesign --force --sign - --options runtime "${APP_DIR}/Contents/Resources/libhimalaya_proxy.dylib"
codesign --force --sign - --options runtime "${APP_DIR}/Contents/Resources/HimalayaGateLauncher"
codesign --force --deep --sign - --options runtime "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"

echo "[bundle] Verified signed app: ${APP_DIR}"

if [[ "${MAKE_DMG}" -eq 1 ]]; then
    DMG_PATH="${BUILD_DIR}/Himalaya.dmg"
    STAGE_DIR="${BUILD_DIR}/dmg_stage"
    rm -rf "${STAGE_DIR}" "${DMG_PATH}" "${DMG_PATH}.sha256"
    mkdir -p "${STAGE_DIR}"
    cp -R "${APP_DIR}" "${STAGE_DIR}/Himalaya.app"
    ln -s /Applications "${STAGE_DIR}/Applications"

    echo "[bundle] Creating DMG -> ${DMG_PATH}..."
    hdiutil create -volname "Himalaya" \
        -srcfolder "${STAGE_DIR}" \
        -ov -format UDZO \
        "${DMG_PATH}"
    rm -rf "${STAGE_DIR}"

    echo "[bundle] Verifying DMG..."
    hdiutil verify "${DMG_PATH}"
    shasum -a 256 "${DMG_PATH}" | tee "${DMG_PATH}.sha256"
fi
