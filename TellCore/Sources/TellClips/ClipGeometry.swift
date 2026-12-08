import CoreGraphics
import Foundation

/// Reine Geometrie für Bereichswahl, Ausgabegröße und Koordinaten. Global = CoreGraphics-Koordinaten
/// (Ursprung oben links am Hauptdisplay, Punkte). Display-lokal = relativ zur oberen linken Ecke des Displays.
public enum ClipGeometry {
    /// kleinster wählbarer Bereich (Punkte)
    public static let minRegionSide: CGFloat = 64
    /// Browserformat: höchstens 1080p, lange Seite 1920
    public static let maxLongSide = 1920
    public static let maxShortSide = 1080

    /// Zieh-Rechteck aus zwei Punkten (beliebige Richtung), auf das Display geklemmt und auf ganze Punkte gerundet.
    /// `nil`, wenn es kleiner als die Mindestgröße bleibt (ein Klick ist keine Auswahl).
    public static func region(from a: CGPoint, to b: CGPoint, within bounds: CGRect) -> CGRect? {
        let ca = clamp(a, to: bounds), cb = clamp(b, to: bounds)
        let r = CGRect(x: min(ca.x, cb.x), y: min(ca.y, cb.y), width: abs(cb.x - ca.x), height: abs(cb.y - ca.y)).integral
            .intersection(bounds)
        guard !r.isNull, r.width >= minRegionSide, r.height >= minRegionSide else { return nil }
        return r
    }

    public static func clamp(_ p: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    /// Griffe des Bereichsrahmens: acht Kanten/Ecken und Verschieben
    public enum Handle: String, Sendable, CaseIterable {
        case move, topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    /// Bereich mit einem Griff um `delta` ändern. Bleibt im Display, nie kleiner als die Mindestgröße,
    /// beim Verschieben bleibt die Größe exakt erhalten.
    public static func resize(_ rect: CGRect, handle: Handle, by delta: CGSize, within bounds: CGRect) -> CGRect {
        var minX = rect.minX, minY = rect.minY, maxX = rect.maxX, maxY = rect.maxY
        let m = minRegionSide
        switch handle {
        case .move:
            let w = rect.width, h = rect.height
            let x = min(max(rect.minX + delta.width, bounds.minX), bounds.maxX - w)
            let y = min(max(rect.minY + delta.height, bounds.minY), bounds.maxY - h)
            return CGRect(x: x, y: y, width: w, height: h)
        case .topLeft, .left, .bottomLeft:
            minX = min(max(minX + delta.width, bounds.minX), maxX - m)
        case .topRight, .right, .bottomRight:
            maxX = max(min(maxX + delta.width, bounds.maxX), minX + m)
        case .top, .bottom:
            break
        }
        switch handle {
        case .topLeft, .top, .topRight:
            minY = min(max(minY + delta.height, bounds.minY), maxY - m)
        case .bottomLeft, .bottom, .bottomRight:
            maxY = max(min(maxY + delta.height, bounds.maxY), minY + m)
        default:
            break
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Griff unter dem Mauszeiger (Toleranz in Punkten); innen = Verschieben, außerhalb = nil
    public static func handle(at p: CGPoint, of rect: CGRect, tolerance: CGFloat = 8) -> Handle? {
        let nearL = abs(p.x - rect.minX) <= tolerance, nearR = abs(p.x - rect.maxX) <= tolerance
        let nearT = abs(p.y - rect.minY) <= tolerance, nearB = abs(p.y - rect.maxY) <= tolerance
        let inX = p.x >= rect.minX - tolerance && p.x <= rect.maxX + tolerance
        let inY = p.y >= rect.minY - tolerance && p.y <= rect.maxY + tolerance
        guard inX, inY else { return nil }
        switch (nearL, nearR, nearT, nearB) {
        case (true, _, true, _): return .topLeft
        case (_, true, true, _): return .topRight
        case (true, _, _, true): return .bottomLeft
        case (_, true, _, true): return .bottomRight
        case (true, _, _, _): return .left
        case (_, true, _, _): return .right
        case (_, _, true, _): return .top
        case (_, _, _, true): return .bottom
        default: return rect.contains(p) ? .move : nil
        }
    }

    /// Pixelmaße der Aufnahme: Retina-Faktor, höchstens 1080p bei gleichem Seitenverhältnis, gerade Zahlen (H.264 4:2:0).
    public static func outputSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        guard points.width > 0, points.height > 0, scale > 0, points.width.isFinite, points.height.isFinite else { return (2, 2) }
        var w = points.width * scale, h = points.height * scale
        let long = max(w, h), short = min(w, h)
        let k = min(1, CGFloat(maxLongSide) / long, CGFloat(maxShortSide) / short)
        w *= k
        h *= k
        func even(_ x: CGFloat) -> Int { max(2, Int((x / 2).rounded(.down)) * 2) }
        return (even(w), even(h))
    }

    /// Globales Rechteck → display-lokal (für `SCStreamConfiguration.sourceRect`)
    public static func displayLocal(_ global: CGRect, displayFrame: CGRect) -> CGRect {
        global.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
    }

    /// Display-lokal → global
    public static func global(_ local: CGRect, displayFrame: CGRect) -> CGRect {
        local.offsetBy(dx: displayFrame.minX, dy: displayFrame.minY)
    }

    /// Punkt (global) → normiert auf die Aufnahmefläche (0…1, Ursprung oben links). Außerhalb liegt außerhalb von 0…1.
    public static func normalize(_ p: CGPoint, in capture: CGRect) -> CGPoint {
        guard capture.width > 0, capture.height > 0 else { return .zero }
        return CGPoint(x: (p.x - capture.minX) / capture.width, y: (p.y - capture.minY) / capture.height)
    }

    /// Normiert → Pixel der Ausgabe (Ursprung oben links)
    public static func denormalize(_ p: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: p.x * size.width, y: p.y * size.height)
    }

    /// Bild der Größe `source` passt vollständig in `box` (Letterbox), zentriert
    public static func aspectFit(_ source: CGSize, into box: CGRect) -> CGRect {
        guard source.width > 0, source.height > 0 else { return box }
        let k = min(box.width / source.width, box.height / source.height)
        let w = source.width * k, h = source.height * k
        return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
    }

    /// Bild der Größe `source` füllt `box` vollständig (überstehende Ränder werden abgeschnitten), zentriert
    public static func aspectFill(_ source: CGSize, into box: CGRect) -> CGRect {
        guard source.width > 0, source.height > 0 else { return box }
        let k = max(box.width / source.width, box.height / source.height)
        let w = source.width * k, h = source.height * k
        return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
    }
}
