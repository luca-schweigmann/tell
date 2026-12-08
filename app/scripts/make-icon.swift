#!/usr/bin/env swift
// ALT (Variante B „Taktil“). Das aktuelle App-Icon baut scripts/build-icon.sh aus Resources/AppIcon-master-1024.png.
import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// Renders a 1024x1024 Apple-native macOS App Icon (true SwiftUI continuous rounded rect matching macOS HIG grid,
// obsidian gradient, top specular rim, 5 precision acoustic capsule bars with Signal Vermilion center bar)
// and creates AppIcon.icns via iconutil.

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconsetURL = outDir.appendingPathComponent("AppIcon.iconset")
let previewURL = outDir.appendingPathComponent("AppIcon-preview-1024.png")
let icnsURL = outDir.appendingPathComponent("AppIcon.icns")

func makeContinuousSquircle(rect: CGRect, radius: CGFloat) -> CGPath {
    // True Apple continuous corner curve (exact macOS HIG icon shape: flat sides + G2 continuous corners)
    return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
}

func renderIcon(size: Int) -> NSBitmapImageRep {
    let s = CGFloat(size)
    let scale = s / 1024.0
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Apple macOS icon grid: 824x824 centered inside 1024x1024 (100px inset)
    let inset = 100.0 * scale
    let box = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let squircle = makeContinuousSquircle(rect: box, radius: 186 * scale)

    // Soft macOS drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18 * scale), blur: 34 * scale,
                  color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for rich obsidian surface
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep obsidian-graphite vertical gradient
    let cs = CGColorSpaceCreateDeviceRGB()
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.145, green: 0.158, blue: 0.192, alpha: 1),
            CGColor(red: 0.082, green: 0.090, blue: 0.112, alpha: 1),
            CGColor(red: 0.048, green: 0.052, blue: 0.066, alpha: 1)
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad,
                           start: CGPoint(x: s / 2, y: box.maxY),
                           end: CGPoint(x: s / 2, y: box.minY),
                           options: [])

    // Subtle warm acoustic glow behind center bar (vermilion bloom, very restrained)
    let glow = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1.0, green: 0.34, blue: 0.20, alpha: 0.20),
            CGColor(red: 1.0, green: 0.34, blue: 0.20, alpha: 0.05),
            CGColor(red: 1.0, green: 0.34, blue: 0.20, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: s / 2, y: s / 2), startRadius: 0,
                           endCenter: CGPoint(x: s / 2, y: s / 2), endRadius: 310 * scale,
                           options: [])

    // Subtle top specular wash
    let sheen = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.09),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(sheen,
                           start: CGPoint(x: s / 2, y: box.maxY),
                           end: CGPoint(x: s / 2, y: box.maxY - 240 * scale),
                           options: [])

    // 5 precision acoustic capsule bars (optically balanced, readable down to 16px)
    // Heights in 1024-unit space: outer -> inner -> center -> inner -> outer
    let barWidth = 64.0 * scale
    let barGap = 48.0 * scale
    let heights: [CGFloat] = [170, 326, 468, 326, 170].map { $0 * scale }
    let totalW = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * barGap
    let startX = (s - totalW) / 2.0

    for (idx, h) in heights.enumerated() {
        let x = startX + CGFloat(idx) * (barWidth + barGap)
        let y = (s - h) / 2.0
        let rect = CGRect(x: x, y: y, width: barWidth, height: h)
        let pill = CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
        let isCenter = idx == 2

        // Crisp drop shadow beneath each bar for tactile depth
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: (isCenter ? 26 : 16) * scale,
                      color: isCenter
                        ? CGColor(red: 1.0, green: 0.30, blue: 0.16, alpha: 0.42)
                        : CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
        ctx.addPath(pill)
        ctx.setFillColor(isCenter
                         ? CGColor(red: 1.0, green: 0.35, blue: 0.21, alpha: 1)
                         : CGColor(red: 0.94, green: 0.95, blue: 0.98, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        // Fill bar with subtle vertical gradient
        ctx.saveGState()
        ctx.addPath(pill)
        ctx.clip()
        let barGrad: CGGradient
        if isCenter {
            barGrad = CGGradient(
                colorsSpace: cs,
                colors: [
                    CGColor(red: 1.0, green: 0.50, blue: 0.30, alpha: 1),
                    CGColor(red: 1.0, green: 0.32, blue: 0.19, alpha: 1),
                    CGColor(red: 0.88, green: 0.21, blue: 0.13, alpha: 1)
                ] as CFArray,
                locations: [0.0, 0.55, 1.0]
            )!
        } else {
            let alpha: CGFloat = (idx == 1 || idx == 3) ? 0.96 : 0.78
            barGrad = CGGradient(
                colorsSpace: cs,
                colors: [
                    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: alpha),
                    CGColor(red: 0.82, green: 0.85, blue: 0.90, alpha: alpha)
                ] as CFArray,
                locations: [0.0, 1.0]
            )!
        }
        ctx.drawLinearGradient(barGrad,
                               start: CGPoint(x: rect.midX, y: rect.maxY),
                               end: CGPoint(x: rect.midX, y: rect.minY),
                               options: [])
        ctx.restoreGState()
    }

    // Inner specular rim stroke inside squircle
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(4.0 * scale)
    ctx.strokePath()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
try? fm.removeItem(at: iconsetURL)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let rep = renderIcon(size: px)
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: iconsetURL.appendingPathComponent(name))
    if px == 1024 {
        try data.write(to: previewURL)
    }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
try? fm.removeItem(at: iconsetURL)
if proc.terminationStatus == 0 {
    print("OK: \(icnsURL.path)")
} else {
    fputs("iconutil failed with \(proc.terminationStatus)\n", stderr)
    exit(1)
}
