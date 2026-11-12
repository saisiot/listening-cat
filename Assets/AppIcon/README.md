# 낮말은고양이가듣고 아이콘

1.00 · 2026-11-12. 배포 앱의 Dock/Finder 아이콘 자산이다. 아래 생성·편집 프롬프트는 제작 이력을 설명하는 자료다.

사용자가 요청한 네바마스커레이드 고양이 얼굴과 귀에 앞발을 대고 엿듣는 자세를 반영했다. 기본 내장 이미지 생성 도구로 생성한 뒤 가장자리를 정돈하는 편집을 했다. 선택한 원본은 `neva-listening.png`다. 빌드 시 `sips`로 표준 iconset 크기를 만들고 `iconutil`로 macOS `.icns`를 패키징한다. 이미지 생성 CLI/API는 사용하지 않았다.

## 최초 생성 프롬프트

```text
Use case: logo-brand. Asset type: a finished square macOS application icon, 1024 by 1024. Primary request: a very cute Neva Masquerade cat's FACE secretly listening, with ONE small furry front paw cupped just behind its ear in an unmistakable 'I'm listening!' gesture. Cat breed features: fluffy cream-white Siberian fur, silver gray colorpoint mask and ears, vivid clear blue eyes, tiny pink-gray nose, full cheek fluff. Expression: curious, cheeky, affectionate, slightly tilted head and alert ears, looking sideways as if overhearing a funny secret. Style: beautifully crafted soft 3D clay/plush illustration with simplified clean forms, restrained fur detail, polished approachable app mascot. Composition: one close-up cat face and one raised paw, centered and filling most of one rounded-square ivory icon tile, strong readable silhouette at small Dock sizes; all ears and paw inside the tile with generous safe margins. Background: simple softly shaded rounded-square tile, genuinely transparent outside the rounded corners. Soft studio lighting. No typography, no letters, no watermark, no microphone, no headphones, no cable, no extra paws or characters. This is the actual icon artwork only, not a screenshot, mockup, icon grid or device render.
```

## 선택본 편집 프롬프트

```text
Edit this existing macOS cat app icon. Preserve the cat exactly: same face, blue eyes, fluffy cream fur and silver mask, raised paw listening gesture, composition, expression, lighting and ivory tile. Change ONLY the outside silhouette/alpha: make the tile's perimeter a perfectly clean, smooth continuous rounded square with precisely antialiased edges and an even transparent margin on all four sides. Remove ALL scattered white fur flecks, ragged alpha fragments, colored speckles and stray pixels outside the tile. No outer glow, no fringe, no texture or whiskers extending outside the tile boundary. Every pixel outside the clean rounded-square icon must be fully transparent. Keep all subject features within the tile. Deliver one square app icon, no text.
```
