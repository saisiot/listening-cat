#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

swift build --scratch-path .build-overlay --product overlay-probe
BIN_DIR=$(swift build --scratch-path .build-overlay --show-bin-path)
APP="$ROOT/.local/MyRecorderOverlayProbe.app"
CONTENTS="$APP/Contents"

mkdir -p "$CONTENTS/MacOS"
cp "$BIN_DIR/overlay-probe" "$CONTENTS/MacOS/overlay-probe"
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>overlay-probe</string>
	<key>CFBundleIdentifier</key>
	<string>local.my-recorder.overlay-probe</string>
	<key>CFBundleName</key>
	<string>MyRecorderOverlayProbe</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
	codesign --force --deep --sign - "$APP"
fi

printf 'Built app bundle: %s\n' "$APP"
printf 'The app was not opened.\n'
