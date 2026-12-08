#!/usr/bin/env swift
// Renders Tell's iOS app icon (1024 × 1024, full bleed, no alpha: iOS draws its own corners).
// Same artwork as the Mac icon, variant B "Taktil" (see DESIGN.md; the master
// SVG lives with the brand assets, not in this repo): obsidian ink
// gradient, red apple with a gloss edge, ivory arrow, stem and leaf. Usage:
//   swift ios/scripts/make-ios-icon.swift ios/TellIOS/Assets.xcassets/AppIcon.appiconset/icon-1024.png
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png")
let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// The master's 100-unit grid, top-left origin.
ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: CGFloat(size) / 100, y: -CGFloat(size) / 100)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a])!
}
let ivory = rgb(0xF4EFE6)

// Ink background.
let bg = CGGradient(colorsSpace: space, colors: [rgb(0x2B2926), rgb(0x0F0E0D)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

func strokeLine(_ points: [CGPoint]) {
    ctx.setStrokeColor(ivory)
    ctx.setLineWidth(3.2)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addLines(between: points)
    ctx.strokePath()
}

// Arrow, back half with fletching.
strokeLine([CGPoint(x: 15.5, y: 85.5), CGPoint(x: 44, y: 57)])
strokeLine([CGPoint(x: 19.39, y: 90.10), CGPoint(x: 19.04, y: 81.96), CGPoint(x: 10.90, y: 81.61)])
strokeLine([CGPoint(x: 23.99, y: 85.50), CGPoint(x: 23.63, y: 77.37), CGPoint(x: 15.50, y: 77.01)])

// Apple.
let apple = CGMutablePath()
apple.move(to: CGPoint(x: 52, y: 37.5))
apple.addCurve(to: CGPoint(x: 33.5, y: 47.6), control1: CGPoint(x: 46.5, y: 32.6), control2: CGPoint(x: 33.5, y: 33.4))
apple.addCurve(to: CGPoint(x: 47.4, y: 69.6), control1: CGPoint(x: 33.5, y: 59.8), control2: CGPoint(x: 41.6, y: 69.6))
apple.addCurve(to: CGPoint(x: 52, y: 68.4), control1: CGPoint(x: 49.6, y: 69.6), control2: CGPoint(x: 50.6, y: 68.4))
apple.addCurve(to: CGPoint(x: 56.6, y: 69.6), control1: CGPoint(x: 53.4, y: 68.4), control2: CGPoint(x: 54.4, y: 69.6))
apple.addCurve(to: CGPoint(x: 70.5, y: 47.6), control1: CGPoint(x: 62.4, y: 69.6), control2: CGPoint(x: 70.5, y: 59.8))
apple.addCurve(to: CGPoint(x: 52, y: 37.5), control1: CGPoint(x: 70.5, y: 33.4), control2: CGPoint(x: 57.5, y: 32.6))
apple.closeSubpath()
let box = apple.boundingBox
ctx.saveGState()
ctx.addPath(apple)
ctx.clip()
let red = CGGradient(colorsSpace: space, colors: [rgb(0xFF7356), rgb(0xF04A2E), rgb(0xC92E1A)] as CFArray, locations: [0, 0.55, 1])!
let center = CGPoint(x: box.minX + 0.38 * box.width, y: box.minY + 0.3 * box.height)
ctx.drawRadialGradient(red, startCenter: center, startRadius: 0, endCenter: center, endRadius: 0.85 * max(box.width, box.height),
                       options: [.drawsAfterEndLocation])
ctx.restoreGState()
// Gloss edge.
ctx.setStrokeColor(rgb(0xFFFFFF, 0.38))
ctx.setLineWidth(1.5)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 39.2, y: 44.5))
ctx.addCurve(to: CGPoint(x: 46.2, y: 37.2), control1: CGPoint(x: 39.8, y: 40.2), control2: CGPoint(x: 42.6, y: 37.6))
ctx.strokePath()
// Stem and leaf.
ctx.setStrokeColor(ivory)
ctx.setLineWidth(2.2)
ctx.move(to: CGPoint(x: 52, y: 37.8))
ctx.addCurve(to: CGPoint(x: 55.4, y: 28.6), control1: CGPoint(x: 52.2, y: 34.4), control2: CGPoint(x: 53.2, y: 31.4))
ctx.strokePath()
ctx.setFillColor(ivory)
ctx.move(to: CGPoint(x: 55.2, y: 30.6))
ctx.addCurve(to: CGPoint(x: 66.4, y: 25.6), control1: CGPoint(x: 57.4, y: 25.8), control2: CGPoint(x: 62.6, y: 24.4))
ctx.addCurve(to: CGPoint(x: 55.2, y: 30.6), control1: CGPoint(x: 64.6, y: 29.8), control2: CGPoint(x: 60, y: 32))
ctx.closePath()
ctx.fillPath()

// Arrow, front half with its head.
strokeLine([CGPoint(x: 60, y: 41), CGPoint(x: 81.5, y: 19.5)])
ctx.setFillColor(ivory)
ctx.setStrokeColor(ivory)
ctx.setLineWidth(1.6)
ctx.setLineJoin(.round)
ctx.addLines(between: [CGPoint(x: 84.5, y: 16.5), CGPoint(x: 73.0, y: 18.7), CGPoint(x: 82.3, y: 28.0)])
ctx.closePath()
ctx.drawPath(using: .fillStroke)

// Soft top light.
let light = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 0.45])!
ctx.drawLinearGradient(light, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 100), options: [])

let image = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(out.path)") }
print("OK: \(out.path)")
