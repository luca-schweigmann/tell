#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates Retina (@1x 640x400 + @2x 1280x800) dark Tell DMG installer backgrounds.
// Usage: swift make-dmg-bg.swift <out-1x.png> <out-2x.png>

let args = CommandLine.arguments
guard args.count == 3 else {
    fputs("Usage: make-dmg-bg.swift <out-1x.png> <out-2x.png>\n", stderr)
    exit(2)
}

let W: CGFloat = 640
let H: CGFloat = 400

// Icon centers in Finder top-down coordinates:
// Tell.app: (176, 190), Applications: (464, 190), icon size 104 -> centered inside 136x136 slot;
// Finder renders black text labels on background-image DMGs right below the icon (~y 252..274).
let leftX: CGFloat = 176
let rightX: CGFloat = 464
let iconTopY: CGFloat = 194 // from top
let iconY: CGFloat = H - iconTopY // CoreGraphics bottom-up y = 206

func render(scale: CGFloat, to path: String) throws {
    let pw = Int(W * scale)
    let ph = Int(H * scale)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pw,
        pixelsHigh: ph,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "make-dmg-bg", code: 1)
    }
    rep.size = NSSize(width: W, height: H)

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "make-dmg-bg", code: 2)
    }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    // 1. Base obsidian vertical gradient (#14151B -> #0B0C10)
    let baseGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.082, green: 0.086, blue: 0.110, alpha: 1.0),
            CGColor(srgbRed: 0.047, green: 0.050, blue: 0.065, alpha: 1.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(baseGrad, start: CGPoint(x: W / 2, y: H), end: CGPoint(x: W / 2, y: 0), options: [])

    // 2. Subtle top-center ambient lift
    let topGlow = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.045),
            CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawRadialGradient(
        topGlow,
        startCenter: CGPoint(x: W / 2, y: H - 30),
        startRadius: 0,
        endCenter: CGPoint(x: W / 2, y: H - 30),
        endRadius: 340,
        options: []
    )

    // 3. Subtle warm Tell vermilion studio glow behind Tell.app slot
    let vermilionGlow = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 1.0, green: 0.322, blue: 0.196, alpha: 0.11),
            CGColor(srgbRed: 1.0, green: 0.322, blue: 0.196, alpha: 0.03),
            CGColor(srgbRed: 1.0, green: 0.322, blue: 0.196, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    cg.drawRadialGradient(
        vermilionGlow,
        startCenter: CGPoint(x: leftX, y: iconY),
        startRadius: 0,
        endCenter: CGPoint(x: leftX, y: iconY),
        endRadius: 155,
        options: []
    )

    // 4. Subtle cool platinum glow behind Applications slot
    let coolGlow = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.72, green: 0.78, blue: 0.92, alpha: 0.055),
            CGColor(srgbRed: 0.72, green: 0.78, blue: 0.92, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawRadialGradient(
        coolGlow,
        startCenter: CGPoint(x: rightX, y: iconY),
        startRadius: 0,
        endCenter: CGPoint(x: rightX, y: iconY),
        endRadius: 145,
        options: []
    )

    // 5. Recessed slot cards (centered on Tell.app & Applications icon positions)
    let slotSize: CGFloat = 136
    let slotRadius: CGFloat = 28
    let leftRect = CGRect(x: leftX - slotSize / 2, y: iconY - slotSize / 2, width: slotSize, height: slotSize)
    let rightRect = CGRect(x: rightX - slotSize / 2, y: iconY - slotSize / 2, width: slotSize, height: slotSize)

    // Left slot (Tell.app): quiet dark plinth
    let leftPath = CGPath(roundedRect: leftRect, cornerWidth: slotRadius, cornerHeight: slotRadius, transform: nil)
    cg.saveGState()
    cg.addPath(leftPath)
    cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.028))
    cg.fillPath()
    cg.addPath(leftPath)
    cg.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.085))
    cg.setLineWidth(1.0)
    cg.strokePath()
    cg.restoreGState()

    // Right slot (Applications): clean dashed drop target
    let rightPath = CGPath(roundedRect: rightRect, cornerWidth: slotRadius, cornerHeight: slotRadius, transform: nil)
    cg.saveGState()
    cg.addPath(rightPath)
    cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.02))
    cg.fillPath()
    cg.addPath(rightPath)
    cg.setStrokeColor(CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.18))
    cg.setLineWidth(1.25)
    cg.setLineDash(phase: 0, lengths: [6, 5])
    cg.strokePath()
    cg.restoreGState()

    // 5b. Crisp light pills directly under the slots so Finder's black icon labels ("Tell" / "Applications")
    // have >12:1 contrast on the dark obsidian background in both Dark and Light Mode.
    let labelPillH: CGFloat = 24
    let labelTopY: CGFloat = 247 // top-down y matching Finder's label baseline for icon center y=190, size=104
    let labelBottomY: CGFloat = H - labelTopY - labelPillH
    for (cx, w) in [(leftX, CGFloat(64)), (rightX, CGFloat(106))] {
        let pillRect = CGRect(x: cx - w / 2, y: labelBottomY, width: w, height: labelPillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: labelPillH / 2, cornerHeight: labelPillH / 2, transform: nil)
        cg.saveGState()
        cg.addPath(pillPath)
        cg.setFillColor(CGColor(srgbRed: 0.92, green: 0.905, blue: 0.878, alpha: 0.92))
        cg.fillPath()
        cg.restoreGState()
    }

    // 6. Center directional arrow (Tell.app -> Applications)
    let arrowStartX: CGFloat = leftX + slotSize / 2 + 26 // 276
    let arrowEndX: CGFloat = rightX - slotSize / 2 - 26  // 364
    let arrowMidY: CGFloat = iconY

    // Gradient shaft
    cg.saveGState()
    let shaftPath = CGMutablePath()
    shaftPath.move(to: CGPoint(x: arrowStartX, y: arrowMidY))
    shaftPath.addLine(to: CGPoint(x: arrowEndX - 3, y: arrowMidY))
    let strokedShaft = shaftPath.copy(strokingWithWidth: 2.2, lineCap: .round, lineJoin: .round, miterLimit: 10)
    cg.addPath(strokedShaft)
    cg.clip()
    let shaftGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.14),
            CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.72)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(
        shaftGrad,
        start: CGPoint(x: arrowStartX, y: arrowMidY),
        end: CGPoint(x: arrowEndX, y: arrowMidY),
        options: []
    )
    cg.restoreGState()

    // Arrow chevron head
    cg.saveGState()
    cg.setStrokeColor(CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 0.78))
    cg.setLineWidth(2.2)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.move(to: CGPoint(x: arrowEndX - 11, y: arrowMidY + 9))
    cg.addLine(to: CGPoint(x: arrowEndX, y: arrowMidY))
    cg.addLine(to: CGPoint(x: arrowEndX - 11, y: arrowMidY - 9))
    cg.strokePath()
    cg.restoreGState()

    // 7. Brand header: "tell." (ivory + vermilion dot) & subtitle "In Programme ziehen"
    let ivory = NSColor(cgColor: CGColor(srgbRed: 0.957, green: 0.937, blue: 0.902, alpha: 1.0))!
    let vermilion = NSColor(cgColor: CGColor(srgbRed: 1.0, green: 0.322, blue: 0.196, alpha: 1.0))!
    let muted = NSColor(cgColor: CGColor(srgbRed: 0.957, green: 0.937, blue: 0.902, alpha: 0.56))!
    let subtle = NSColor(cgColor: CGColor(srgbRed: 0.957, green: 0.937, blue: 0.902, alpha: 0.28))!

    let wordmarkFont = NSFont.systemFont(ofSize: 30, weight: .bold)
    let wordmark = NSMutableAttributedString(
        string: "tell",
        attributes: [
            .font: wordmarkFont,
            .foregroundColor: ivory,
            .kern: -0.9
        ]
    )
    wordmark.append(NSAttributedString(
        string: ".",
        attributes: [
            .font: wordmarkFont,
            .foregroundColor: vermilion,
            .kern: 0
        ]
    ))
    let wmSize = wordmark.size()
    // Top-down y ≈ 34..68 -> bottom-up y = H - 34 - wmSize.height
    wordmark.draw(at: NSPoint(x: (W - wmSize.width) / 2, y: H - 34 - wmSize.height))

    let subtitle = NSAttributedString(
        string: "In Programme ziehen",
        attributes: [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
            .foregroundColor: muted,
            .kern: 0.1
        ]
    )
    let subSize = subtitle.size()
    subtitle.draw(at: NSPoint(x: (W - subSize.width) / 2, y: H - 76 - subSize.height))

    // 8. Quiet bottom hint line
    let footer = NSAttributedString(
        string: "macOS, lokal & verschlüsselt",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: subtle,
            .kern: 0.3
        ]
    )
    let footerSize = footer.size()
    footer.draw(at: NSPoint(x: (W - footerSize.width) / 2, y: 20))

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make-dmg-bg", code: 3)
    }
    try png.write(to: URL(fileURLWithPath: path))
}

try render(scale: 1.0, to: args[1])
try render(scale: 2.0, to: args[2])
