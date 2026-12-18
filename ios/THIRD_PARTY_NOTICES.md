# Third-party notices

## Hex (`anomalyco/hex/ios`)

The Tell iOS app, keyboard extension, shared engine, Live Activity, and widgets (`ios/HEXMobile/`,
`ios/HEXKeyboard/`, `ios/HEXShared/`, `ios/HEXActivity/`, `ios/HEXWidgets/`, `ios/HEXMobileTests/`)
are built directly on the open-source iOS codebase of **Hex** by Anomaly
(https://github.com/anomalyco/hex), including the full iOS Liquid Glass keyboard, Metal `DotScope`
shader, `StripRevealMask`, `SlotButton` & `Glide`, swipe decoder, spacebar trackpad and two-thumb
selection, live dictation preview, retroactive word repair, emoji search, OKLCH themes, and German/English
HXTM typing-model assets (`de.hextm`, `de.capitals`, `en.hextm`, `en.spellings`).

```
MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## Hex cleanup tagger (Core ML)

The bundled `HEXMobile/CleanupTagger/HexCleanupTagger.mlpackage` is the unmodified
Hex v1 cleanup tagger distribution, used with the existing WordPiece vocabulary and
reference parity fixtures. It is embedded once in the main app bundle and loaded there; the
keyboard extension does not carry it. Source: [Hex ios-model-cleanup-tagger-1 release](https://github.com/anomalyco/hex/releases/tag/ios-model-cleanup-tagger-1),
asset `HexCleanupTagger-1.mlpackage.zip`, SHA-256
`dd681dfddaa3902a5f359056a60f94917651cc10134e465cc3063847002d52fc`.
The pinned package is included so a fresh Tell checkout can build and run the
cleanup model without a network-dependent build step.

---

## Language Data & Typing Models

- **Google Books Ngram data** (v3, 2020, Google) — Creative Commons Attribution 3.0 (CC BY 3.0).
- **SCOWL & VarCon** (Copyright 2000–2018 Kevin Atkinson) and **WordNet 1.6** (Copyright 1997 Princeton University).
- **Leipzig Corpora Collection** (2023–2025, Leipzig University / SAW Leipzig) — Creative Commons Attribution 4.0 (CC BY 4.0).
- **List of Dirty, Naughty, Obscene, and Otherwise Bad Words (LDNOOBW)** (© 2012–2020 Shutterstock, Inc. & contributors) — Creative Commons Attribution 4.0 (CC BY 4.0).
- **Unicode Emoji & CLDR Data** — Unicode License v3 (https://www.unicode.org/license.txt).

---

## FluidAudio

- **FluidAudio** (https://github.com/FluidInference/FluidAudio, pinned at `0.18.6`) provides the
  Core ML runtime and model downloader used for optional on-device Parakeet and Cohere transcription.
- Licensed under the **Apache License, Version 2.0** (https://www.apache.org/licenses/LICENSE-2.0).

---

## Cohere Transcribe 2.0 Nano

- **Cohere Transcribe 2.0 Nano** by Cohere Labs
  (https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano), Core ML conversion by
  FluidInference (revision `98f452a`), is optionally downloaded on demand and run on device under
  the **Apache License, Version 2.0** (https://www.apache.org/licenses/LICENSE-2.0).

---

## NVIDIA Parakeet & Moondream Parakeet Ultra

- **Parakeet TDT 0.6B v2 / v3** (NVIDIA) and **Parakeet Ultra** (Moondream, Core ML conversion by
  FluidInference) are optionally downloaded on demand on device under **Creative Commons Attribution
  4.0 International (CC BY 4.0)** (https://creativecommons.org/licenses/by/4.0/).
