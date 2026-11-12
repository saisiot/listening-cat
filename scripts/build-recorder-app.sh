#!/bin/sh
set -eu
RECORDER_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$RECORDER_ROOT"
RECORDER_VERSION=$(cat VERSION)
RECORDER_BUILD=$(cat BUILD_NUMBER)
python3 - "$RECORDER_VERSION" "$RECORDER_BUILD" <<'PYVERSION'
import re, sys
assert re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", sys.argv[1]), "Invalid VERSION"
assert re.fullmatch(r"[1-9][0-9]*", sys.argv[2]), "Invalid BUILD_NUMBER"
PYVERSION
[ "$(uname -m)" = arm64 ] || { echo 'Apple Silicon is required.' >&2; exit 1; }
scripts/build-handy-whisper.sh
swift build -c release --product my-recorder --jobs 2
RECORDER_BIN=$(swift build -c release --show-bin-path)
RECORDER_APP="${RECORDER_APP_OUTPUT:-$RECORDER_ROOT/.local/낮말은고양이가듣고.app}"
if [ -e "$RECORDER_APP" ] && pgrep -x my-recorder >/dev/null; then
    printf 'Quit the recorder before replacing the local app. Recording data has not been changed.\n' >&2
    exit 1
fi
if [ -z "${RECORDER_APP_OUTPUT:-}" ] && [ -d "$RECORDER_ROOT/.local/MyRecorder.app" ] && [ ! -e "$RECORDER_APP" ]; then
    mv "$RECORDER_ROOT/.local/MyRecorder.app" "$RECORDER_APP"
fi
mkdir -p "$RECORDER_APP/Contents/MacOS" "$RECORDER_APP/Contents/Resources"
RECORDER_ICONSET="$RECORDER_ROOT/.local/ListeningCat.iconset"
mkdir -p "$RECORDER_ICONSET"
for RECORDER_ICON_SIZE in 16 32 128 256 512; do
    sips -z "$RECORDER_ICON_SIZE" "$RECORDER_ICON_SIZE" Assets/AppIcon/neva-listening.png \
        --out "$RECORDER_ICONSET/icon_${RECORDER_ICON_SIZE}x${RECORDER_ICON_SIZE}.png" >/dev/null
    RECORDER_RETINA_SIZE=$((RECORDER_ICON_SIZE * 2))
    sips -z "$RECORDER_RETINA_SIZE" "$RECORDER_RETINA_SIZE" Assets/AppIcon/neva-listening.png \
        --out "$RECORDER_ICONSET/icon_${RECORDER_ICON_SIZE}x${RECORDER_ICON_SIZE}@2x.png" >/dev/null
done
iconutil -c icns "$RECORDER_ICONSET" -o "$RECORDER_APP/Contents/Resources/ListeningCat.icns"
cp "$RECORDER_BIN/my-recorder" "$RECORDER_APP/Contents/MacOS/my-recorder"
cat > "$RECORDER_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>my-recorder</string>
<key>CFBundleIdentifier</key><string>local.my-recorder.capture</string>
<key>CFBundleName</key><string>낮말은고양이가듣고</string>
<key>CFBundleDisplayName</key><string>낮말은고양이가듣고</string>
<key>CFBundleIconFile</key><string>ListeningCat</string>
<key>CFBundleDevelopmentRegion</key><string>ko</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$RECORDER_VERSION</string>
<key>CFBundleVersion</key><string>$RECORDER_BUILD</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>선택한 마이크로 강의·상담 음원을 이 Mac에 저장합니다. 녹음 시작 버튼이나 받아쓰기 단축키를 누르면 마이크를 사용합니다.</string>
<key>NSAudioCaptureUsageDescription</key><string>온라인 회의 모드에서 상대방 목소리를 포함한 Mac 소리를 마이크와 함께 이 Mac에 녹음·전사합니다.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>녹음 중 한국어 전사를 이 Mac에서 처리합니다. 외부 전사 서비스를 사용하지 않습니다.</string>
</dict></plist>
PLIST
mkdir -p "$RECORDER_APP/Contents/Helpers" "$RECORDER_APP/Contents/Resources/ThirdParty"
cp "$RECORDER_ROOT/.local/handy-whisper-build/release/recorder-handy-whisper" "$RECORDER_APP/Contents/Helpers/"
cp "$RECORDER_ROOT/LICENSE" "$RECORDER_APP/Contents/Resources/LICENSE.txt"
cp "$RECORDER_ROOT/ThirdParty/Whisper/LICENSE" "$RECORDER_APP/Contents/Resources/ThirdParty/Whisper-LICENSE"
cp "$RECORDER_ROOT/ThirdParty/Handy/LICENSE" "$RECORDER_APP/Contents/Resources/ThirdParty/Handy-LICENSE"
cp "$RECORDER_ROOT/ThirdParty/Handy/UPSTREAM.md" "$RECORDER_APP/Contents/Resources/ThirdParty/Handy-UPSTREAM.md"
cp "$RECORDER_ROOT/.local/handy-whisper-licenses/DEPENDENCY-LICENSES.md" "$RECORDER_APP/Contents/Resources/ThirdParty/"
codesign --force --sign - "$RECORDER_APP/Contents/Helpers/recorder-handy-whisper"
codesign --force --sign - "$RECORDER_APP"
codesign --verify --deep --strict "$RECORDER_APP"
printf 'Built local app: %s\n' "$RECORDER_APP"
