#!/bin/sh
set -eu
RECORDER_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$RECORDER_ROOT"
RECORDER_VERSION=$(cat VERSION)
RECORDER_ARCH=$(uname -m)
[ "$RECORDER_ARCH" = arm64 ] || { echo 'This release supports Apple Silicon only.' >&2; exit 1; }
RECORDER_APP="${RECORDER_DMG_APP:-$RECORDER_ROOT/.local/release-$RECORDER_VERSION/낮말은고양이가듣고.app}"
if [ -z "${RECORDER_DMG_APP:-}" ]; then
    RECORDER_APP_OUTPUT="$RECORDER_APP" scripts/build-recorder-app.sh
fi
python3 - "$RECORDER_APP" "$RECORDER_VERSION" "$(cat BUILD_NUMBER)" <<'PY'
import pathlib, plistlib, subprocess, sys
app = pathlib.Path(sys.argv[1])
with (app / 'Contents/Info.plist').open('rb') as f:
    info = plistlib.load(f)
assert info['CFBundleShortVersionString'] == sys.argv[2], 'App version mismatch'
assert info['CFBundleVersion'] == sys.argv[3], 'App build mismatch'
for binary in [app/'Contents/MacOS/my-recorder', app/'Contents/Helpers/recorder-handy-whisper']:
    assert subprocess.check_output(['lipo','-archs',str(binary)],text=True).strip() == 'arm64', 'Unexpected architecture'
PY
codesign --verify --deep --strict "$RECORDER_APP"
mkdir -p "$RECORDER_ROOT/dist" "$RECORDER_ROOT/.local"
RECORDER_STAGE=$(mktemp -d "$RECORDER_ROOT/.local/dmg-stage.XXXXXX")
trap 'rm -rf "$RECORDER_STAGE"' EXIT HUP INT TERM
ditto "$RECORDER_APP" "$RECORDER_STAGE/낮말은고양이가듣고.app"
ln -s /Applications "$RECORDER_STAGE/Applications"
cp LICENSE "$RECORDER_STAGE/LICENSE.txt"
cat > "$RECORDER_STAGE/설치 안내.txt" <<'TEXT'
낮말은고양이가듣고 — 설치 안내

지원: Apple Silicon Mac, macOS 26 이상.

1. 고양이 앱을 Applications 폴더로 드래그합니다.
2. 디스크 이미지를 꺼내고 응용 프로그램 폴더에서 앱을 실행합니다.
3. 마이크 권한을 허용하고 사용할 마이크를 선택합니다.
4. 받아쓰기 결과를 커서에 입력하려면 손쉬운 사용에서 이 앱을 허용합니다.

이 배포본은 임시 서명(ad-hoc)이며 Apple 공증을 받지 않았습니다.
macOS가 개발자를 확인할 수 없다고 실행을 막으면 다운로드 출처를 확인한 뒤
시스템 설정 → 개인정보 보호 및 보안 → 그래도 열기를 사용하세요.
Gatekeeper나 시스템 보안 기능을 끄지 마세요.
Apple 안내: https://support.apple.com/102445

다운로드: https://github.com/saisiot/listening-cat/releases
문서: https://github.com/saisiot/listening-cat

Whisper 모델은 앱에 포함하지 않습니다. 처음 사용할 때 모델을 준비하세요.
Apple SpeechAnalyzer 모델은 macOS에서 관리합니다.
음원과 전사는 이 Mac에 저장됩니다. 실제 녹음·모델 파일은 DMG에 포함하지 않습니다.
TEXT
RECORDER_DMG="$RECORDER_ROOT/dist/ListeningCat-$RECORDER_VERSION-arm64.dmg"
[ ! -e "$RECORDER_DMG" ] || { echo "Refusing to overwrite $RECORDER_DMG" >&2; exit 1; }
hdiutil create -volname "Listening Cat $RECORDER_VERSION" -srcfolder "$RECORDER_STAGE" -format UDZO -ov "$RECORDER_DMG"
hdiutil verify "$RECORDER_DMG"
(cd "$RECORDER_ROOT/dist" && shasum -a 256 "ListeningCat-$RECORDER_VERSION-arm64.dmg" > SHA256SUMS.txt)
printf 'Built DMG: %s\n' "$RECORDER_DMG"
