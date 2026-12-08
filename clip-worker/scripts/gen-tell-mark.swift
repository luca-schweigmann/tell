// Regenerates clip-worker/src/tell-mark.ts (the 64×64 px TellMark data-URI in the viewer footer)
// from the Variante A master icon. macOS (CoreGraphics + CoreImage) plus cwebp (`brew install webp`).
//
//   swift clip-worker/scripts/gen-tell-mark.swift [debug.png]   (run from the repo root)
//
// Steps: master 1024 px → Apple continuous-corner squircle mask (cornerRadius = size · 0.2237)
// plus a subtle top specular rim, both drawn at 1024 px → Lanczos downscale to 64 px
// (CILanczosScaleTransform) → PNG → lossless WebP (cwebp -lossless -z 9 -exact, ~5 KB vs ~8 KB PNG,
// pixel-identical) → base64. Shown at 20 CSS px, i.e. 3.2× source pixels.
import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let masterPath = "app/Resources/AppIcon-master-1024.png"
let outTs = "clip-worker/src/tell-mark.ts"
let outPng = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil
let big = 1024
let small = 64

guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: masterPath) as CFURL, nil),
      let master = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fatalError("cannot read \(masterPath)") }

/// Apple continuous corner (iOS 7+ squircle) outline; each corner curve starts 1.52866 · r from the vertex.
func squirclePath(_ s: CGFloat, radius r: CGFloat) -> CGPath {
  let a: CGFloat = 1.52866483, b: CGFloat = 1.08849323, c: CGFloat = 0.86840689
  let d: CGFloat = 0.63149399, e: CGFloat = 0.07491100, f: CGFloat = 0.37282392, g: CGFloat = 0.16905696
  let p = CGMutablePath()
  // Corner local frame: u points from the vertex back along the incoming edge, v along the outgoing edge.
  // Incoming point (a,0) → corner → outgoing point (0,a), written as offsets from the corner vertex.
  let corners: [(CGPoint, CGVector, CGVector)] = [
    (CGPoint(x: s, y: 0), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1)), // bottom-right: arrive along bottom edge
    (CGPoint(x: s, y: s), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0)), // top-right
    (CGPoint(x: 0, y: s), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1)), // top-left
    (CGPoint(x: 0, y: 0), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0)), // bottom-left
  ]
  for (i, (v, inc, out)) in corners.enumerated() {
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: v.x + (inc.dx * x + out.dx * y) * r, y: v.y + (inc.dy * x + out.dy * y) * r)
    }
    if i == 0 { p.move(to: pt(a, 0)) } else { p.addLine(to: pt(a, 0)) }
    p.addCurve(to: pt(d, e), control1: pt(b, 0), control2: pt(c, 0))
    p.addCurve(to: pt(e, d), control1: pt(f, g), control2: pt(g, f))
    p.addCurve(to: pt(0, a), control1: pt(0, c), control2: pt(0, b))
  }
  p.closeSubpath()
  return p
}

let S = CGFloat(big)
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: big, height: big, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("ctx") }
ctx.interpolationQuality = .high
let shape = squirclePath(S, radius: S * 0.2237)

// 1) Icon art clipped to the squircle.
ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
ctx.draw(master, in: CGRect(x: 0, y: 0, width: S, height: S))

// 2) Subtle top specular rim: inner stroke, white fading out from the top edge to mid-height.
ctx.addPath(shape)
ctx.setLineWidth(S * 0.03) // half of it lies inside the clip ≈ 1 px at 64 px
ctx.replacePathWithStrokedPath()
ctx.clip()
let rim = CGGradient(colorsSpace: cs, colors: [
  CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.42),
  CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(rim, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: S * 0.55), options: [])
ctx.restoreGState()

guard let hi = ctx.makeImage() else { fatalError("makeImage") }

// 3) Lanczos downscale 1024 → 64.
let ci = CIImage(cgImage: hi)
let lz = CIFilter(name: "CILanczosScaleTransform")!
lz.setValue(ci, forKey: kCIInputImageKey)
lz.setValue(CGFloat(small) / S, forKey: kCIInputScaleKey)
lz.setValue(1.0, forKey: kCIInputAspectRatioKey)
let ciCtx = CIContext(options: [.workingColorSpace: cs, .outputColorSpace: cs])
let extent = CGRect(x: 0, y: 0, width: small, height: small)
guard let out = ciCtx.createCGImage(lz.outputImage!, from: extent, format: .RGBA8, colorSpace: cs) else { fatalError("lanczos") }

// 4) PNG (no metadata) → lossless WebP → base64 → TypeScript module.
let data = NSMutableData()
let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, out, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("png") }
if let outPng { try (data as Data).write(to: URL(fileURLWithPath: outPng)) }

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tell-mark-\(getpid())")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let pngURL = tmp.appendingPathComponent("mark.png"), webpURL = tmp.appendingPathComponent("mark.webp")
try (data as Data).write(to: pngURL)
let cwebp = Process()
cwebp.executableURL = URL(fileURLWithPath: "/usr/bin/env")
cwebp.arguments = ["cwebp", "-quiet", "-lossless", "-z", "9", "-exact", "-metadata", "none", pngURL.path, "-o", webpURL.path]
try cwebp.run()
cwebp.waitUntilExit()
guard cwebp.terminationStatus == 0 else { fatalError("cwebp failed (brew install webp)") }
let webp = try Data(contentsOf: webpURL)
let b64 = webp.base64EncodedString()
let ts = """
// GENERATED by clip-worker/scripts/gen-tell-mark.swift from app/Resources/AppIcon-master-1024.png. Do not edit.
// Variante A (Vermilion & Obsidian), \(small)×\(small) px continuous squircle, shown at 20 CSS px. \(webp.count) B lossless WebP.
export const TELL_MARK_SRC =
  "data:image/webp;base64,\(b64)";

"""
try ts.write(toFile: outTs, atomically: true, encoding: .utf8)
print("png \(data.length) B, webp \(webp.count) B, base64 \(b64.count) B → \(outTs)")
