# Third-Party Notices

Tell builds on open-source libraries, datasets, and open-weight speech models. Their licenses and copyright notices remain in full effect.

## iOS Upstream Codebase

### Hex (`anomalyco/hex`) — MIT License

Tell iOS builds on the open-source iOS codebase of [Hex](https://github.com/anomalyco/hex) under the MIT License:

```text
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

## Runtime Dependencies

| Component | Platform | License | Source |
|---|---|---|---|
| **FluidAudio** | macOS, iOS | Apache-2.0 | [FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio) |
| **Sparkle** | macOS | MIT | [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle) |
| **sherpa-onnx** | Windows, Linux | Apache-2.0 | [k2-fsa/sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) |
| **Velopack** | Windows | MIT | [velopack/velopack](https://github.com/velopack/velopack) |
| **webview2-com** | Windows | MIT | [wravery/webview2-rs](https://github.com/wravery/webview2-rs) |
| **wasapi** | Windows | MIT | [HEnquist/wasapi-rs](https://github.com/HEnquist/wasapi-rs) |
| **Rust ecosystem crates** | Windows, Linux | MIT / Apache-2.0 / BSD-3-Clause / ISC / Zlib | See `Cargo.lock` |

## Speech Models (Downloaded on First Launch, Not Bundled in Git)

- **NVIDIA Parakeet TDT 0.6B v2 & v3** — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) ([nvidia/parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)). Core ML conversions by [FluidInference](https://huggingface.co/FluidInference) (CC BY 4.0).
- **Moondream Parakeet Ultra** — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) ([moondream/parakeet-ultra](https://huggingface.co/moondream/parakeet-ultra)).

## iOS Keyboard Linguistic Datasets

Derived word-frequency and spelling models in `ios/HEXKeyboard/TypingModel/` incorporate data from:

- **Google Books Ngram Viewer v3 (2020)** — Google, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
- **SCOWL & VarCon** — Copyright 2000–2018 Kevin Atkinson (permissive license) and **WordNet 1.6** — Copyright 1997 Princeton University.
- **Leipzig Corpora Collection (2023–2025)** — Leipzig University / Saxon Academy of Sciences, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
- **List of Dirty, Naughty, Obscene, and Otherwise Bad Words (LDNOOBW)** — © 2012–2020 Shutterstock, Inc. and contributors, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
- **National Corpus of Polish n-grams (NKJP)** — CC BY; **ParlaMint 5.0** — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); **PoliMorf** — BSD-3-Clause (when Polish typing data is built).

Full verbatim notices are also shipped inside the iOS app under *Settings → Lizenzen & Hinweise* (`ios/HEXMobile/AcknowledgementsView.swift`).
