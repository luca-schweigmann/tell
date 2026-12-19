#if DEBUG || TELL_DEV
import AppKit
import SwiftUI

/// `Tell --render-variants <ordner>`: Vorschau-Medien, alles offscreen (kein Fenster wird gezeigt).
/// - `pill-variants-compare.png`: 3 Pillen-Varianten (A eingebaut, B, C) auf hellem und dunklem Hintergrund
/// - `pill-popin-motion.mp4`: 180 Bilder @ 60 fps (3,0 s) mit denselben Springs wie die App, per ffmpeg (H.264)
/// - `hud-sheet.png` (+ `-recording`, `-anchors`): alle Pillen-Zustände
/// - `settings-light.png`, `settings-dark.png` (Allgemein), `settings-advanced-dark.png` (Datenschutz)
@MainActor
enum VariantsRenderer {
    static func run(dir path: String) -> Int32 {
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        let compare = dir.appendingPathComponent("pill-variants-compare.png")
        let c = png(compareSheet(), to: compare)
        print("\(c ? "OK" : "FEHLER") \(compare.path)")
        ok = ok && c
        ok = motion(to: dir.appendingPathComponent("pill-popin-motion.mp4")) && ok
        ok = HUDRenderer.run(outPath: dir.appendingPathComponent("hud-sheet.png").path) == 0 && ok
        let w = SettingsWindowController.size
        ok = SettingsRenderer.render([
            .init(name: "settings-light", section: .history, size: w, dark: false, settingsTab: .general),
            .init(name: "settings-dark", section: .history, size: w, dark: true, settingsTab: .general),
            .init(name: "settings-advanced-dark", section: .history, size: w, dark: true, settingsTab: .advanced),
        ], into: dir) && ok
        return ok ? 0 : 1
    }

    static func png(_ view: some View, to url: URL, scale: CGFloat = 2) -> Bool {
        let r = ImageRenderer(content: view)
        r.scale = scale
        r.isOpaque = true
        guard let cg = r.cgImage else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    // MARK: Varianten-Vergleich

    struct Variant: Identifiable {
        var style: PillStyle
        var title: String
        var detail: String
        var id: String { style.rawValue }
    }

    static let variants: [Variant] = [
        .init(style: .sculpted, title: "A — Sculpted Obsidian",
              detail: "38 pt, tiefes Obsidian-Glas + Top-Specular-Rim, 18 Platin-Balken mit Vermilion-Peak-Glow."),
        .init(style: .compact, title: "B — Ultra-Compact (Standard, eingebaut)",
              detail: "32 pt schlanke Kapsel, 12 enge Balken, ultra-minimalistisch."),
        .init(style: .ambient, title: "C — Ambient Glow",
              detail: "40 pt mit dezentem dynamischem Vermilion-Unterlicht beim Sprechen."),
    ]

    static let lightBG = LinearGradient(colors: [Color(white: 0.99), Color(red: 0.86, green: 0.88, blue: 0.92)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing)
    static let darkBG = LinearGradient(colors: [Color(red: 0.13, green: 0.14, blue: 0.18), Color(red: 0.02, green: 0.02, blue: 0.03)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Kräftige Stimme: Mitte hoch (Kernglühen, Vermilion-Spitzen sichtbar)
    static func voiceLevels() -> [Float] {
        HUDModel.mirror((0..<(HUDModel.barCount / 2)).map { d in
            let x = Float(d)
            return max(0.08, min(1, 0.92 - 0.085 * x + 0.10 * sin(x * 1.9)))
        })
    }

    private static func cell(_ v: Variant, bg: LinearGradient) -> some View {
        HStack(spacing: 18) {
            HUDPill(phase: .recording(mode: .default, locked: false), levels: voiceLevels(), style: v.style, vibrancy: false)
            HUDPill(phase: .processing(mode: .default), levels: [], style: v.style, vibrancy: false)
            HUDPill(phase: .done(ms: 74), levels: [], style: v.style, vibrancy: false)
        }
        .frame(width: 600, height: 132)
        .background(bg)
    }

    static func compareSheet() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SuperWispr 3.3 — Floating Pill").font(.system(size: 17, weight: .semibold))
                    Text("3 Varianten · Aufnahme · Wandle um … · Eingefügt").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(width: 352, alignment: .leading)
                .padding(.leading, 28)
                Text("Heller Hintergrund").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 600)
                Text("Dunkler Hintergrund").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 600)
            }
            .frame(height: 74)
            ForEach(variants) { v in
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(v.title).font(.system(size: 13.5, weight: .semibold))
                        Text(v.detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: 336, alignment: .leading)
                    .padding(.leading, 28).padding(.trailing, 16)
                    cell(v, bg: lightBG)
                    cell(v, bg: darkBG)
                }
                .overlay(alignment: .top) { Rectangle().fill(Color.black.opacity(0.08)).frame(height: 1) }
            }
        }
        .frame(width: 1_580)
        .padding(.bottom, 20)
        .background(Color(white: 0.965))
        .environment(\.colorScheme, .light)
    }

    // MARK: Motion

    /// Sprungantwort der SwiftUI-Feder `.spring(response:dampingFraction:)` (0 → 1), analytisch.
    static func spring(_ t: Double, response: Double, damping: Double) -> Double {
        guard t > 0 else { return 0 }
        let w0 = 2 * Double.pi / response
        if damping >= 1 { return 1 - exp(-w0 * t) * (1 + w0 * t) }
        let wd = w0 * (1 - damping * damping).squareRoot()
        return 1 - exp(-damping * w0 * t) * (cos(wd * t) + damping * w0 / wd * sin(wd * t))
    }

    static func clamp(_ x: Double) -> Double { max(0, min(1, x)) }

    /// Wie `Animation.easeOut` (kubisch angenähert), 0 → 1 über den Fortschritt `p`
    static func easeOut(_ p: Double) -> Double { 1 - pow(1 - clamp(p), 3) }

    /// Sprachähnlicher Pegel (Silben ~3 Hz, langsame Phrasenhüllkurve), ruhig am Anfang
    static func speech(_ t: Double) -> Float {
        guard t > 0 else { return 0 }
        let ramp = clamp(t / 0.18)
        let syll = abs(sin(2 * Double.pi * 3.1 * t)) * (0.62 + 0.38 * sin(2 * Double.pi * 0.7 * t + 0.6))
        return Float(ramp * (0.16 + 0.70 * syll))
    }

    /// Levels wie im Modell: neuester Pegel in der Mitte, ältere wandern mit 30 Bildern/s nach außen
    static func levels(at t: Double) -> [Float] {
        HUDModel.mirror((0..<(HUDModel.barCount / 2)).map { d in speech(t - Double(d) / 30) })
    }

    static func idealWidth(_ phase: HUDPhase) -> CGFloat {
        let host = NSHostingView(rootView: PillContent(phase: phase, levels: levels(at: 0.5)).fixedSize())
        return host.fittingSize.width
    }

    struct Frame: View {
        var t: Double
        var widths: (rec: CGFloat, proc: CGFloat, done: CGFloat)

        // Zeitplan (s): auftauchen → sprechen → Wandle um … → Eingefügt → verschwinden
        static let tIn = 0.22, tProc = 1.50, tDone = 2.06, tOut = 2.62
        static let canvas = CGSize(width: 720, height: 190)
        static let menuBar: CGFloat = 26

        var body: some View {
            let m = DS.Motion.self
            let pin = VariantsRenderer.spring(t - Self.tIn, response: m.pillInSpring.response, damping: m.pillInSpring.damping)
            let pout = VariantsRenderer.easeOut((t - Self.tOut) / m.pillOutDuration)
            let hidden = t < Self.tOut ? 1 - pin : pout   // 0 = ganz da, 1 = verborgen (darf beim Nachschwingen < 0 werden)
            let mProc = VariantsRenderer.spring(t - Self.tProc, response: m.pillMorphSpring.response, damping: m.pillMorphSpring.damping)
            let mDone = VariantsRenderer.spring(t - Self.tDone, response: m.pillMorphSpring.response, damping: m.pillMorphSpring.damping)
            let (a, b, mix): (HUDPhase, HUDPhase, Double) = t < Self.tDone
                ? (.recording(mode: .default, locked: false), .processing(mode: .default), t < Self.tProc ? 0 : mProc)
                : (.processing(mode: .default), .done(ms: 74), mDone)
            let wa = t < Self.tDone ? widths.rec : widths.proc, wb = t < Self.tDone ? widths.proc : widths.done
            let w = wa + (wb - wa) * CGFloat(mix)
            let lv = VariantsRenderer.levels(at: min(t, Self.tProc + 0.1) - Self.tIn)
            let glow = HUDPill.glow(.recording(mode: .default, locked: false), lv) * CGFloat(1 - VariantsRenderer.clamp(mix * 1.4))
                * (t < Self.tDone ? 1 : 0)
            let oa = VariantsRenderer.clamp(1 - mix * 2.2), ob = VariantsRenderer.clamp((mix - 0.18) * 1.9)
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.36, green: 0.45, blue: 0.66), Color(red: 0.75, green: 0.62, blue: 0.70),
                                        Color(red: 0.93, green: 0.80, blue: 0.70)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(Color.white.opacity(0.30)).frame(height: Self.menuBar)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 14) {
                            Image(systemName: "apple.logo").font(.system(size: 12, weight: .semibold))
                            Text("Mail").font(.system(size: 12, weight: .semibold))
                            Text("Ablage").font(.system(size: 12))
                            Text("Bearbeiten").font(.system(size: 12))
                        }
                        .foregroundStyle(.black.opacity(0.75))
                        .padding(.leading, 14)
                    }
                ZStack {
                    PillContent(phase: a, levels: lv).fixedSize().opacity(oa).blur(radius: 2.5 * (1 - oa))
                    PillContent(phase: b, levels: lv).fixedSize().opacity(ob).blur(radius: 2.5 * (1 - ob))
                }
                .frame(width: w, height: DS.pillHeight)
                .clipShape(Capsule())
                .background { PillChrome(vibrancy: false, glow: glow) }
                .modifier(PillDepth(style: .sculpted, glow: glow))
                .environment(\.pillClock, t)
                .scaleEffect(x: 1 - (1 - m.pillHiddenScale.width) * hidden, y: 1 - (1 - m.pillHiddenScale.height) * hidden, anchor: .top)
                .offset(y: -m.pillHiddenOffset * hidden)
                .blur(radius: m.pillHiddenBlur * VariantsRenderer.clamp(hidden))
                .opacity(VariantsRenderer.clamp(1 - hidden))
                .padding(.top, Self.menuBar + 14)
            }
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .clipped()
        }
    }

    static func motion(to out: URL) -> Bool {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("sw-motion-\(UUID().uuidString)")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }   // Einzelbilder nie liegen lassen
        let widths = (rec: idealWidth(.recording(mode: .default, locked: false)), proc: idealWidth(.processing(mode: .default)),
                      done: idealWidth(.done(ms: 74)))
        for i in 0..<180 {
            let url = tmp.appendingPathComponent(String(format: "f%04d.png", i))
            guard png(Frame(t: Double(i) / 60, widths: widths), to: url) else { print("FEHLER Bild \(i)"); return false }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { fm.isExecutableFile(atPath: $0) }
                              ?? "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-y", "-loglevel", "error", "-framerate", "60", "-i", tmp.appendingPathComponent("f%04d.png").path,
                       "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18", "-movflags", "+faststart", out.path]
        do { try p.run(); p.waitUntilExit() } catch { print("FEHLER ffmpeg: \(error.localizedDescription)"); return false }
        let ok = p.terminationStatus == 0 && fm.fileExists(atPath: out.path)
        print("\(ok ? "OK" : "FEHLER") \(out.path) (180 Bilder, 60 fps, Breiten \(Int(widths.rec))/\(Int(widths.proc))/\(Int(widths.done)) pt)")
        return ok
    }
}
#endif
