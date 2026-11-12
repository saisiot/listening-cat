# 메뉴 막대 고양이 아이콘

1.00 · 2026-11-12. 현재 메뉴바와 받아쓰기 고양이는 Swift 벡터 코드로 렌더링한다. 아래 0.x PNG와 회전 동작 설명은 당시 시안·개발 이력이며 현재 패키징 동작이 아니다. 받아쓰기에는 `DictationCatMark.swift`의 B안 벡터를 32pt로 사용한다.

## 현재 메뉴바 아이콘 (1.00)

빌드 35부터는 메뉴바에 단일 합성 이미지를 전달한다. 기존 ZStack은 실제 메뉴바에서 헤드폰이 빠지는 문제가 있었다. 빨강 단계의 고양이는 현재 외형에 맞는 동적 색상을 사용한다. 1.00에도 같은 단일 이미지 경로를 사용한다.

`MenuBarCatArtwork.swift`의 벡터 고양이·헤드폰을 `MenuBarIcon.swift`에서 20pt/2배 해상도로 한 번 렌더링한다. 녹음·받아쓰기 중에 헤드폰만 빨강과 기본색을 0.8초마다 전환한다. 일시정지는 기본색 고정, 종료·중단·전사 처리 때는 헤드폰을 없앤다. 고양이는 macOS template 색을 유지하고 빨강 레이어만 원색으로 표시한다. ‘동작 줄이기’에서는 녹음 중 빨강 고정이다. 이전 PNG는 시안·이력용으로 보존하며 현재 앱에는 패키징하지 않는다. 현재 사용 안내는 [받아쓰기](../../docs/quick-dictation.md)를 따른다.

## 보존된 이전 시안: 받아쓰기 내부 반전 아이콘 (0.5.4)

- 파일: `ListeningCatFilledTemplate.png`. 기존 윤곽형 아이콘을 내장 `image_gen` 편집 도구로 편집했다.
- 받아쓰기 패널의 얼굴·앞발 안쪽을 채우고 눈·코·안쪽 선을 투명하게 비웠다. 어두운 패널에서는 밝은 얼굴과 어두운 표정으로 보인다. 기존 외곽 실루엣을 따르며 메뉴 막대와 Dock 아이콘은 기존 자산을 쓴다.
- 연결: `MenuBarIcon.dictationImage`, `DictationOverlayView`. 패키징 시 Resources에 함께 복사한다.
- 실제 SwiftUI 패널을 176×48pt로 렌더링해 표시를 확인했다. 생성 이미지의 외곽이 원본과 픽셀 단위로 같다는 검증은 아니다.
- 편집 프롬프트:

```text
Use case: precise-object-edit. Edit target: attached monochrome black transparent PNG cat glyph used as a macOS template icon. Change ONLY the interior polarity inside the existing cat's outer contour. Keep the existing outer black contour, silhouette, canvas, positioning, fluffy cheek contour, pointed ears, raised listening paw, and outer antialiasing unchanged. Fill the formerly transparent interior of the head and paw with opaque BLACK, and change the formerly black interior facial marks (eyes, nose, mouth and inner ear/paw dividing lines) into TRANSPARENT cutouts. Keep the entire exterior background truly transparent. This produces a filled black cat glyph with transparent facial details, retaining exactly the same external contour; the app will tint the black pixels white on a dark background. Do not add white pixels or grayscale shading, no redesign, no new facial expression, no extra marks, no text. Preserve outline geometry as closely as possible. Save the edited PNG as a local output file for copying into the app workspace.
```

## 보존된 이전 시안: 윤곽형 아이콘

- 파일: `ListeningCatTemplate.png`
- 원본 참조: `../AppIcon/neva-listening.png`
- 제작: 기본 내장 `image_gen` 편집 도구, 투명 배경. CLI/API 호출은 사용하지 않음.
- 용도: macOS 메뉴 막대의 20×20pt template image. 실제 색은 macOS가 밝은/어두운 메뉴 막대와 선택 상태에 맞춰 지정한다.
- 연결: `Sources/RecorderApp/MenuBarIcon.swift`, `RecorderApp.swift`의 `MenuBarExtra`.
- 패키징: `scripts/build-recorder-app.sh`가 앱 Resources에 복사한다. Dock의 원래 컬러 고양이 아이콘은 별도 자산이다.
- 확인: AppKit NSImageView로 20/40/96pt 크기를 밝은/어두운 배경에 렌더링했다. 앱 빌드와 서명 검사를 수행한다. 현재 녹음 중인 앱의 재시작·교체는 하지 않는다.

## 이전 동작 기록: 녹음 중 듣는 동작 (0.4.1)

- 회의 녹음 중이거나 빠른 받아쓰기가 실제로 듣는 중일 때만 좌우로 약 10도씩 고개를 기울인다. 약 2.67초 주기, 초당 12프레임이다.
- 일시정지·종료·중단·받아쓰기 변환 중에는 원래 아이콘으로 돌아가며 애니메이션 타이머도 멈춘다. 마이크 확인과 파일 전사는 동작 조건에 포함하지 않는다.
- 20×20pt template 크기를 유지하고 32개의 2배 해상도 프레임을 한 번 만들어 재사용한다. 프레임 갱신은 메뉴 막대 라벨 안에서만 관찰한다.
- macOS의 ‘동작 줄이기’가 켜져 있으면 움직이지 않는다. 설정 변경도 즉시 반영한다. [Apple 접근성 지침](https://developer.apple.com/documentation/appkit/nsworkspace/accessibilitydisplayshouldreducemotion).
- 구현: `RecordingMenuBarLabel.swift`. 합성 상태의 시작·정지, 프레임 변경, 접근성 설정 전환을 `ListeningCatAnimationTests`에서 검사한다. 실제 음원·사용자 저장소를 사용하지 않는다.

## 이전 윤곽형 시안 생성 프롬프트

```text
Use case: style-transfer. Edit target: the attached existing cat application icon. Create a SINGLE monochrome macOS menu bar template glyph from this exact cat. Preserve the recognizable outer silhouette: two pointed ears, fluffy broad cheek outline, slightly tilted cat head, and ONE raised front paw next to the ear on the viewer's left in a listening gesture. Remove the square tile completely. Simplify aggressively for an 18 point status bar icon: bold smooth black outline with rounded joins, transparent interior and truly transparent background, about 8% of icon height stroke thickness. No fur texture, no shading, no colors, no white fills. At most a tiny black nose and two small simple eye marks; avoid whiskers or extra decorative details. Cat head and raised listening paw should form one compact wide shape; no torso below the head. Center with a small even transparent margin, use almost the full square canvas, all black strokes fully opaque with clean antialiasing. This is the actual flat icon artwork, not a mockup or screenshot. No text, no border, no shadow. Save the generated PNG as a local output file so it can be copied into this app's Assets directory.
```
