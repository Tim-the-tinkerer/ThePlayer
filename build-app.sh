#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

LAUNCH=true
for arg in "$@"; do
    case "${arg}" in
        --no-launch) LAUNCH=false ;;
    esac
done

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
echo "Checking the decode-only FFmpeg..."
bash scripts/build-ffmpeg.sh
if [[ ! -f ThirdParty/ffmpeg/lib/libavcodec.dylib || ! -f ThirdParty/ffmpeg/include/libavcodec/avcodec.h ]]; then
    echo "error: the decode-only FFmpeg build did not finish" >&2
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' AppInfo.plist 2>/dev/null || echo "unknown")"

if [[ ! -f Assets/AppIcon.icns ]]; then
    echo "Generating app icon..."
    swift scripts/GenerateAppIcon.swift
fi

echo "Building The Player ${VERSION} (release)..."
swift build -c release

BIN=".build/release/ThePlayer"
if [[ ! -x "${BIN}" ]]; then
    echo "error: expected binary at ${BIN}" >&2
    exit 1
fi

echo "Self-test..."
"${BIN}" --self-test

APP="ThePlayer.app"
echo "Assembling ${APP}..."
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${BIN}" "${APP}/Contents/MacOS/ThePlayer"
chmod +x "${APP}/Contents/MacOS/ThePlayer"
cp AppInfo.plist "${APP}/Contents/Info.plist"
if [[ -f Assets/AppIcon.icns ]]; then
    cp Assets/AppIcon.icns "${APP}/Contents/Resources/"
fi
cp LICENSE "${APP}/Contents/Resources/LICENSE"

echo "Embedding FFmpeg libraries..."
bash scripts/embed-libs.sh "${APP}"

echo "Checking the bundle does not point at Homebrew..."
if otool -L "${APP}/Contents/MacOS/ThePlayer" "${APP}/Contents/Frameworks/"*.dylib | grep -E '/opt/homebrew|/usr/local/'; then
    echo "error: bundled binaries still reference libraries outside the app" >&2
    exit 1
fi

echo "Self-test (bundled)..."
"${APP}/Contents/MacOS/ThePlayer" --self-test

echo "Signing ${APP}..."
xattr -cr "${APP}" 2>/dev/null || true
codesign --force --sign - --timestamp=none "${APP}"

echo "Done: ${APP} (v${VERSION})"
if [[ "${LAUNCH}" == "true" ]]; then
    open "${APP}"
fi
