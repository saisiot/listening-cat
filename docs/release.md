# 2.00 배포 안내

- 기능 버전: **2.00** (`VERSION`)
- 내부 빌드: **41** (`BUILD_NUMBER`)
- 대상: **Apple Silicon / macOS 26 이상**
- 라이선스: [MIT](../LICENSE). 포함한 타사 코드에는 각 원저작자의 라이선스가 적용됩니다.
- 배포 저장소: [saisiot/listening-cat](https://github.com/saisiot/listening-cat)
- 배포 파일: `ListeningCat-2.00-arm64.dmg`, `SHA256SUMS.txt`

## 설치

[GitHub Releases](https://github.com/saisiot/listening-cat/releases/tag/v2.00)에서 DMG와 체크섬을 내려받습니다. DMG를 열고 앱을 Applications 폴더로 드래그한 뒤, DMG를 꺼내고 응용 프로그램 폴더의 앱을 실행합니다.

**2.00은 임시 서명(ad-hoc)이며 Apple 공증을 받지 않았습니다.** macOS가 개발자를 확인할 수 없다며 실행을 막으면 출처를 확인한 뒤 **시스템 설정 → 개인정보 보호 및 보안 → 그래도 열기**로 승인할 수 있습니다. 보안 기능을 전체 해제하는 명령은 사용하지 않습니다. [Apple의 앱 실행 안내](https://support.apple.com/102445)를 따르세요. Developer ID 서명과 Apple 공증은 후속 배포 과제입니다.

마이크 권한을 허용하고 사용할 마이크를 선택합니다. Ctrl+Space 받아쓰기의 커서 자동 입력에는 손쉬운 사용 권한도 필요합니다. 임시 서명 앱을 교체한 경우 마이크, 화면 및 시스템 오디오 녹음, 손쉬운 사용 권한을 새 빌드에 다시 허용해야 할 수 있습니다. 온라인 회의에 권한 오류가 나면 해당 스위치를 껐다 켠 뒤 앱을 다시 여세요. 설치만으로 녹음·모델·설정을 지우지 않습니다. 앱의 기본 데이터 위치는 `~/Library/Application Support/MyRecorder/data`이며 모델은 같은 상위 폴더의 `models`에 보관됩니다.

체크섬은 다운로드 폴더에서 다음과 같이 확인합니다.

```sh
shasum -a 256 -c SHA256SUMS.txt
```

## 포함 범위와 제한

음성 수집·전사는 로컬에서 처리합니다. Whisper 모델은 DMG에 포함하지 않으며 처음 사용할 때 별도 다운로드합니다. Apple 모델은 macOS에서 관리합니다. 사용자 녹음, 전사, 개인 설정, 모델 가중치는 배포물에 넣지 않습니다.

공개용에는 업무허브 클라이언트·인증·동기화가 없습니다. 로컬 API·MCP는 계획 단계입니다. Apple 음성 서비스의 지속적 장애는 인식 객체를 다시 만드는 것으로 해결되지 않을 수 있습니다. 자동 재시도는 받아쓰기 준비 단계에서 한 번만 수행하며, 녹음 중인 앱을 강제로 재실행하지 않습니다.

## 소스 빌드와 DMG 생성

Swift 6.2 이상과 macOS 26 SDK를 포함한 Xcode 도구, Rust 1.87 이상, CMake 3.16 이상, Python 3이 필요합니다. 빌드는 Apple Silicon Mac에서 실행합니다.

```sh
scripts/build-recorder-app.sh
scripts/build-dmg.sh
```

첫 명령은 `.local/낮말은고양이가듣고.app`을 만듭니다. 두 번째는 `.local/release-2.00/낮말은고양이가듣고.app`과 `dist/ListeningCat-2.00-arm64.dmg`, `dist/SHA256SUMS.txt`를 만듭니다. 기존 DMG를 자동으로 덮어쓰지 않습니다. 실행 중인 앱이나 기존 설치본도 자동 종료·교체하지 않습니다.

검증한 별도 앱을 패키징할 때는 다음 환경변수를 사용합니다.

```sh
RECORDER_DMG_APP="$PWD/.local/release-2.00/낮말은고양이가듣고.app" scripts/build-dmg.sh
```

`VERSION`은 사용자에게 보이는 기능 버전, `BUILD_NUMBER`는 빌드마다 증가하는 정수입니다. 릴리스 태그는 `v2.00`입니다. 다음 배포에서는 두 파일, 변경 기록, 문서, DMG를 함께 갱신합니다. 공개된 태그나 DMG를 다른 내용으로 조용히 교체하지 않습니다.

## 배포 전 검증

```sh
swift test --jobs 2 -Xswiftc -DRECORDER_UI_TESTING
python3 scripts/verify-recorder-ui.py
python3 scripts/verify-capture-callbacks.py
codesign --verify --deep --strict .local/release-2.00/낮말은고양이가듣고.app
hdiutil verify dist/ListeningCat-2.00-arm64.dmg
```

기본 시험은 실제 마이크나 사용자 음성을 수집하지 않습니다. 설치 모델·합성 음원·지구력 시험 등 명시적으로 허용해야 하는 시험은 조건이 없으면 건너뜁니다. 테스트 통과와 실제 macOS 권한 승인·사용자 환경의 음질 검증은 구분합니다. 기본 `swift test`만 실행하면 합성 UI 전용 검사는 건너뛸 수 있으므로 위 플래그를 사용합니다.

DMG를 읽기 전용으로 마운트해 포함된 앱의 버전, 두 실행 파일의 arm64 아키텍처, 시스템 라이브러리만 참조하는지, 라이선스 고지와 Applications 바로가기를 확인합니다. 앱의 코드 서명 검증은 임시 서명의 무결성 확인이며 Apple 공증 성공을 뜻하지 않습니다.

## 공개 소스와 개발 이력

공개 배포는 검토한 공통 소스·테스트·사용 문서만 선별한 새 Git 이력에서 시작합니다. 개인 운영 이력, 과거 실험 증거, 제3자 제품 화면을 담은 벤치마크 자료는 공개 스냅샷에 포함하지 않습니다.

```sh
# 새 파일을 Git에 추가하고 검증한 후, 비어 있는 별도 폴더로 내보냅니다.
python3 scripts/export-public-source.py .local/public-source-2.00
```

`PUBLIC_SOURCE.json`은 내보낸 파일의 SHA-256 목록입니다. 모델, 실제 녹음, `.local`, `.build`, `dist`, 원본 `.git`은 내보내지 않습니다. 공개 원격에는 이 스냅샷을 독립된 저장소로 커밋해 전달합니다. 다음 버전도 검토한 파일을 기존 공개 저장소의 후속 커밋으로 반영하고, 내부 개발 저장소의 이력을 강제로 푸시하지 않습니다.

## 1.00 검증 기록 — 2026-11-12

macOS 26.6.2 / Apple Swift 6.3.3에서 공개 대상 소스만 내보낸 별도 폴더로 Rust 보조 프로그램과 Swift 앱을 새로 빌드했습니다.

- 기본 전체 시험: 288개 중 **280개 통과, 8개 조건부 건너뜀**, 실패 없음. 건너뛴 항목은 지정 음성·설치 모델을 요구하는 통합 검사입니다.
- 별도 합성 음성 검사: Apple 받아쓰기 1개 통과. 배포 앱에 포함된 Whisper 보조 프로그램도 승인된 합성 한국어 음성의 전사와 기대 단어 포함을 확인했습니다. 실제 마이크나 클립보드는 사용하지 않았습니다.
- 최적화된 UI·마이크 콜백 코드 검사 통과. Rust 및 C/C++의 빌드 PC 경로를 중립 경로로 치환했습니다.
- DMG 자체 체크섬, 읽기 전용 마운트, 앱 버전·arm64 구성·서명 무결성, 라이선스·Applications 링크 확인. 외부 Homebrew 라이브러리를 요구하지 않습니다.

이는 자동 검사와 합성 음성 시험 결과입니다. 모든 입력 장치·실제 회의 환경의 품질, Apple 공증, 깨끗한 다른 Mac에서의 최초 권한 승인까지 검증했다는 뜻은 아닙니다.
