#if DEBUG || TELL_DEV
import AppKit
import SwiftUI

/// `SuperWispr --render-hud <out.png>`: alle Pillen-Zustände offscreen auf hellem und dunklem Hintergrund.
/// Schreibt <out> (Übersicht), <stem>-recording.png und <stem>-anchors.png (6 Snap-Punkte auf einem Bildschirm).
@MainActor
enum HUDRenderer {
    private static func png(_ view: some View, to url: URL) -> Bool {
        let r = ImageRenderer(content: view)
        r.scale = 2
        r.isOpaque = true
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else { return false }
        do { try data.write(to: url); return true } catch { return false }
    }

    private static let light = LinearGradient(colors: [Color(red: 0.90, green: 0.91, blue: 0.94), Color(red: 0.70, green: 0.75, blue: 0.84)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)
    private static let dark = LinearGradient(colors: [Color(red: 0.16, green: 0.17, blue: 0.21), Color(red: 0.05, green: 0.06, blue: 0.08)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Sample the actual drawing code on a fixed 60 Hz clock, independently of VM screenshot cadence.
    static func markMotion(in directory: URL) -> Int32 {
        for frame in 0..<120 {
            let time = Double(frame) / 60
            let row = HStack(spacing: 0) {
                ForEach([false, true], id: \.self) { dark in
                    HStack(spacing: 56) {
                        TellMarkCanvas(fill: min(1, max(0, (time - 0.3) / 0.12)), cold: false,
                                       ink: .primary, size: 20)
                            .scaleEffect(TellStateMark.breath(Float(abs(sin(time * 10))) * (time > 0.3 ? 1 : 0)))
                        TellHitCanvas(t: max(0, time - 0.5), size: 62, ink: .primary)
                    }
                    .frame(width: 262, height: 134)
                    .background(.background)
                    .environment(\.colorScheme, dark ? .dark : .light)
                }
            }
            if !png(row, to: directory.appendingPathComponent(String(format: "%03d.png", frame))) { return 1 }
        }
        return 0
    }

    static func sampleLevels() -> [Float] {
        let half = (0..<(HUDModel.barCount / 2)).map { d -> Float in
            let x = Float(d)
            return max(0.06, min(1, 0.85 - 0.08 * x + 0.12 * sin(x * 1.7)))
        }
        return HUDModel.mirror(half)
    }

    struct Row: Identifiable {
        let id = UUID()
        var caption: String
        var phase: HUDPhase
        var badge: ContextBadge = .none
        var elapsed: TimeInterval = 2
        var hovering = false
        var hint: String? = nil
        var audio: AudioWatchdog.State = .live
        var clock: Double = 2
    }

    static let rows: [Row] = [
        Row(caption: "Aufnahme (< 5 s, kein Timer)", phase: .recording(mode: .chat, locked: false)),
        Row(caption: "Aufnahme ab 5 s mit Timer", phase: .recording(mode: .email, locked: false), elapsed: 12),
        Row(caption: "Daueraufnahme (Schloss)", phase: .recording(mode: .default, locked: true), elapsed: 74),
        Row(caption: "Text markiert: Umschreiben", phase: .recording(mode: .default, locked: false), badge: .selection, elapsed: 6),
        Row(caption: "Hover: × bricht ab", phase: .recording(mode: .default, locked: false), elapsed: 8, hovering: true),
        Row(caption: "Verarbeitung", phase: .processing(mode: .chat)),
        Row(caption: "Verarbeitung Umschreiben", phase: .processing(mode: .default), badge: .selection),
        Row(caption: "Lange Aufnahme", phase: .processing(mode: .default, duration: "2:14")),
        Row(caption: "Fertig", phase: .done(ms: 74)),
        Row(caption: "Gesendet", phase: .sent(ms: 142)),
        Row(caption: "Vorschau aus Einstellungen", phase: .preview),
        Row(caption: "Gelernt (Hover)", phase: .learned("Gelernt: super base → Supabase"), hovering: true),
        Row(caption: "Zwischenablage", phase: .clipboard),
        Row(caption: "Hinweis / Schutz", phase: .message("Passwortfeld: nichts eingefügt")),
        Row(caption: "Ruhige Bestätigung", phase: .info("Rückgängig gemacht")),
    ]

    private static func pill(_ r: Row) -> some View {
        HUDPill(phase: r.phase, levels: r.phase == .preview ? HUDModel.previewLevels(1.3) : sampleLevels(),
                badge: r.badge, elapsed: r.elapsed, hovering: r.hovering, vibrancy: false, t3Hint: r.hint, audio: r.audio)
            .environment(\.pillClock, r.clock)
    }

    /// „Direkt an T3“ (3.4): alle Zustände der T3-Pille, oben zum Vergleich das unveränderte normale Diktat.
    static let t3Rows: [Row] = [
        Row(caption: "Normales Diktat (unverändert)", phase: .recording(mode: .default, locked: false)),
        Row(caption: "T3: Aufnahme → ORCHESTRATOR", phase: .recordingT3(target: "ORCHESTRATOR", withScreenshot: false, screenPermMissing: false)),
        Row(caption: "T3: Tab → anderer Chat, ab 5 s Timer", phase: .recordingT3(target: T3Bridge.shortTitle("[P1b · ACME] Roadmap 2027, Launch & Strategietage"),
                                                                          withScreenshot: false, screenPermMissing: false), elapsed: 9),
        Row(caption: "T3: S → Screenshot angehängt", phase: .recordingT3(target: T3Bridge.shortTitle("[Ben] Always-On Agent & Alltags-Blocker"),
                                                                       withScreenshot: true, screenPermMissing: false), elapsed: 14),
        Row(caption: "T3: Hover – × bricht ab", phase: .recordingT3(target: "ORCHESTRATOR", withScreenshot: true, screenPermMissing: false),
            elapsed: 3, hovering: true),
        Row(caption: "T3: Freigabe fehlt (kurz)", phase: .recordingT3(target: "ORCHESTRATOR", withScreenshot: false, screenPermMissing: true),
            hint: "Ohne Bild, Freigabe fehlt"),
        Row(caption: "T3: Freigabe fehlt (danach)", phase: .recordingT3(target: "ORCHESTRATOR", withScreenshot: false, screenPermMissing: true), elapsed: 6),
        Row(caption: "T3: Sendet", phase: .sendingT3(target: "ORCHESTRATOR")),
        Row(caption: "T3: Gesendet", phase: .sentT3(target: "ORCHESTRATOR", withScreenshot: false)),
        Row(caption: "T3: Gesendet mit Screenshot", phase: .sentT3(target: T3Bridge.shortTitle("[Ben] Always-On Agent & Alltags-Blocker"), withScreenshot: true)),
        Row(caption: "T3: nicht erreichbar", phase: .message("T3 nicht erreichbar, Text in Zwischenablage")),
    ]

    /// Bedienungshilfen je Pillen-Zustand, einzeln wie im echten Panel (`SurfaceProbe`)
    static func surfaces() -> [(String, [SurfaceProbe.Node])] {
        let more = [
            Row(caption: "Entschieden", phase: .decided(label: "Snippet: Signatur", action: "Wörtlich")),
            Row(caption: "Bestätigung", phase: .confirm(text: "Snippet gespeichert: Signatur", action: "Rückgängig")),
            Row(caption: "Gerettet", phase: .rescued(.appSwitched, id: UUID())),
            Row(caption: "Gerettet, Hover", phase: .rescued(.appSwitched, id: UUID()), hovering: true),
            Row(caption: "Feld prüfen", phase: .rescued(.notDelivered, id: UUID())),
            Row(caption: "Warten", phase: .working("Sprachmodell lädt")),
            Row(caption: "Kein Signal", phase: .recording(mode: .default, locked: false), audio: .noSignal),
        ]
        return (rows + t3Rows + more).map { r in
            (r.caption, SurfaceProbe.surface(pill(r), size: CGSize(width: 640, height: 80), ocr: false))
        }
    }

    static func runT3(outPath: String) -> Int32 {
        let out = URL(fileURLWithPath: outPath)
        try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sheet = HStack(spacing: 0) {
            column(light, captionColor: .black.opacity(0.6), rows: t3Rows, width: 720)
            column(dark, captionColor: .white.opacity(0.6), rows: t3Rows, width: 720)
        }
        let done = png(sheet, to: out)
        print("\(done ? "OK" : "FEHLER") \(out.path)")
        return done ? 0 : 1
    }

    /// Tell 4.0: App-Shot-Pille mit der Tasten-Legende (erste drei App-Shots) und ohne (danach), hell und dunkel.
    static func runAppShot(to url: URL) -> Bool {
        let draw = HUDPhase.recordingT3(target: AppShotChipMode.label(.draw, "Bild 1"), withScreenshot: true, screenPermMissing: false)
        let free = HUDPhase.recordingT3(target: AppShotChipMode.label(.free, "Frei bedienen, 1 Bild"), withScreenshot: true, screenPermMissing: false)
        let cases: [(String, HUDPhase, Bool, Alignment)] = [
            ("App-Shot 1–3 · Zeichnen", draw, true, .bottom),
            ("App-Shot 1–3 · App bedienen", free, true, .bottom),
            ("Pille unten angedockt", draw, true, .top),
            ("Ab dem 4. App-Shot", draw, false, .bottom),
        ]
        func side(_ bg: LinearGradient, _ caption: Color) -> some View {
            VStack(alignment: .leading, spacing: 62) {
                ForEach(Array(cases.enumerated()), id: \.offset) { _, c in
                    HStack(spacing: 18) {
                        Text(c.0).font(.system(size: 11, weight: .medium)).foregroundStyle(caption)
                            .frame(width: 170, alignment: .trailing)
                        HUDPill(phase: c.1, levels: sampleLevels(), elapsed: 7, vibrancy: false, appShotLegend: c.2, legendEdge: c.3)
                            .environment(\.pillClock, 0.95)
                    }
                }
            }
            .padding(.horizontal, 30).padding(.vertical, 48)
            .frame(width: 720, alignment: .leading)
            .background(bg)
        }
        let sheet = HStack(spacing: 0) {
            side(light, .black.opacity(0.6))
            side(dark, .white.opacity(0.6))
        }
        let done = png(sheet, to: url)
        print("\(done ? "OK" : "FEHLER") \(url.path)")
        return done
    }

    // MARK: Killer-Features (Audio-Wahrheit, Snippets, Chamäleon, Rettung)

    static let audioRows: [Row] = [
        Row(caption: "Taste gedrückt, noch kein Audio", phase: .recording(mode: .default, locked: false), audio: .waiting),
        Row(caption: "Erster Audio-Block: Treffer", phase: .recording(mode: .default, locked: false), clock: 0.26),
        Row(caption: "Aufnahme läuft", phase: .recording(mode: .default, locked: false), clock: 0.95),
        Row(caption: "Keine Frames vom Gerät", phase: .recording(mode: .default, locked: false), elapsed: 3, audio: .noSignal),
        Row(caption: "Nur digitale Stille", phase: .recording(mode: .default, locked: false), elapsed: 3, audio: .silent),
        Row(caption: "Stumm, ab 5 s mit Timer", phase: .recording(mode: .default, locked: false), elapsed: 9, audio: .silent),
        Row(caption: "Daueraufnahme, noch kein Audio", phase: .recording(mode: .default, locked: true), elapsed: 2, audio: .waiting),
    ]

    static let decisionRows: [Row] = [
        Row(caption: "Snippet ersetzt", phase: .decided(label: "Snippet: Kalender-Link", action: "Wörtlich")),
        Row(caption: "Snippet ersetzt (Hover)", phase: .decided(label: "Snippet: Kalender-Link", action: "Wörtlich"), hovering: true),
        Row(caption: "Slack, ein Satz", phase: .decided(label: StyleProfile.chat.pillLabel, action: "Original")),
        Row(caption: "Suchfeld, URL-Leiste", phase: .decided(label: StyleProfile.singleLine.pillLabel, action: "Original")),
        Row(caption: "Mail mit Anrede und Gruß", phase: .decided(label: StyleProfile.mail.pillLabel, action: "Original")),
        Row(caption: "Notiz mit Aufzählung", phase: .decided(label: StyleProfile.notes.pillLabel, action: "Original")),
        Row(caption: "Passwortfeld oder App gewechselt", phase: .rescued(.secureField)),
        Row(caption: "Einfügen nicht bestätigt", phase: .rescued(.sendUnconfirmed)),
        Row(caption: "Gesichert (Hover)", phase: .rescued(.appSwitched), hovering: true),
        Row(caption: "Per Stimme angelegt", phase: .confirm(text: "Snippet gespeichert: Signatur", action: "Rückgängig")),
        Row(caption: "Nach Wörtlich", phase: .info("Wörtlich eingefügt")),
    ]

    /// `--render-killer <ordner>`: je Thema eine Tafel auf hellem und eine auf dunklem Grund (2×).
    static func runKiller(dir: URL) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        for (name, rows) in [("pill-audio-truth", audioRows), ("pill-decisions", decisionRows)] {
            for dark in [false, true] {
                let url = dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let view = column(dark ? Self.dark : Self.light, captionColor: dark ? .white.opacity(0.6) : .black.opacity(0.6), rows: rows, width: 600)
                let done = png(view, to: url)
                print("\(done ? "OK" : "FEHLER") \(url.path)")
                ok = ok && done
            }
        }
        return ok
    }

    private static func column(_ bg: LinearGradient, captionColor: Color, rows: [Row] = rows, width: CGFloat = 640) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(rows) { r in
                HStack(spacing: 16) {
                    Text(r.caption).font(.system(size: 11, weight: .medium)).foregroundStyle(captionColor)
                        .frame(width: 210, alignment: .trailing)
                    pill(r)
                }
            }
        }
        .padding(28)
        .frame(minWidth: width, alignment: .leading)
        .background(bg)
    }

    /// T1 + T13 (`<stem>-apfel-system.png`): Der Apfel ist der Zustand. Oben die fünf Stufen des Zeichens und die
    /// Menüleiste, darunter jede Pille in ihrem Zustand. Kein roter Punkt, kein Spinner, kein grünes Häkchen, kein Emoji.
    static let appleRows: [Row] = [
        Row(caption: "Gespannt, noch kein Audio", phase: .recording(mode: .chat, locked: false), audio: .waiting),
        Row(caption: "Zuhören, atmet mit der Stimme", phase: .recording(mode: .chat, locked: false), elapsed: 2),
        Row(caption: "Zuhören ab 5 s mit Timer", phase: .recording(mode: .email, locked: false), elapsed: 12),
        Row(caption: "Stille: Umriss, ein Wort orange", phase: .recording(mode: .chat, locked: false), audio: .silent),
        Row(caption: "Verarbeiten (nur ab 250 ms)", phase: .processing(mode: .chat), clock: 0.35),
        Row(caption: "Eingefügt", phase: .done(ms: 61)),
        Row(caption: "Snippet gespeichert", phase: .confirm(text: "Snippet gespeichert: Signatur", action: "Rückgängig")),
        Row(caption: "Gesendet", phase: .sent(ms: 70)),
        Row(caption: "App-Shot: Zeichnen", phase: .recordingT3(target: AppShotChipMode.label(.draw, "Bild 1"), withScreenshot: true, screenPermMissing: false), elapsed: 3),
        Row(caption: "App-Shot: Frei bedienen", phase: .recordingT3(target: AppShotChipMode.label(.free, "Frei bedienen, 1 Bild"), withScreenshot: true, screenPermMissing: false), elapsed: 7),
        Row(caption: "App-Shot kopiert", phase: .copiedAppShot(withScreenshot: true)),
        Row(caption: "Direkt an T3: gesendet", phase: .sentT3(target: "ORCHESTRATOR", withScreenshot: false)),
        Row(caption: "App-Shot im Coding-Agent (D-011)", phase: .sentT3(target: "T3 Code", withScreenshot: true, inComposer: true)),
    ]

    private static func appleSystem() -> some View {
        let caption = Color.white.opacity(0.58)
        let stages: [(TellMarkState, String, Float, Double?)] = [
            (.cold, "Kalt", 0, nil), (.ready, "Bereit", 0, nil), (.listening, "Hört", 0.9, nil),
            (.processing, "Wandelt um", 0, 0.35), (.hit, "Eingefügt", 0, 2),
        ]
        return VStack(alignment: .leading, spacing: 26) {
            Text("Tell 5.0: Der Apfel ist der Zustand").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
            HStack(alignment: .bottom, spacing: 38) {
                ForEach(Array(stages.enumerated()), id: \.offset) { _, st in
                    VStack(spacing: 12) {
                        TellStateMark(state: st.0, level: st.2, size: 44).environment(\.pillClock, st.3)
                            .frame(width: 64, height: 64)
                        Text(st.1).font(.system(size: 11, weight: .medium)).foregroundStyle(caption)
                    }
                }
                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1, height: 70)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        menuBar(recording: false, dark: false)
                        menuBar(recording: false, dark: true)
                        menuBar(recording: true, dark: true)
                    }
                    Text("Menüleiste: Umriss in Ruhe, Vermilion beim Sprechen").font(.system(size: 11, weight: .medium)).foregroundStyle(caption)
                }
            }
            // Treffer-Schuss als Filmstreifen: Pfeil (Finne, Schaft, Spitze) im 45°-Schuss durch den Apfel
            HStack(alignment: .bottom, spacing: 30) {
                ForEach([0.0, 0.06, 0.12, 0.18, 0.24, 0.30, 0.40, 0.55, 2.0], id: \.self) { t in
                    VStack(spacing: 12) {
                        TellHitCanvas(t: t, size: 44).frame(width: 64, height: 64)
                        Text(t >= 2 ? "Ende" : String(format: "%.2f s", t)).font(.system(size: 11, weight: .medium)).foregroundStyle(caption)
                    }
                }
            }
            .padding(.leading, 60)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(appleRows) { r in
                    HStack(spacing: 16) {
                        Text(r.caption).font(.system(size: 11, weight: .medium)).foregroundStyle(caption)
                            .frame(width: 220, alignment: .trailing)
                        pill(r).overlay(alignment: .bottom) {
                            if case .recordingT3 = r.phase, r.caption.contains("Frei") {
                                AppShotLegend(vibrancy: false).offset(y: AppShotLegend.height + AppShotLegend.gap)
                            }
                        }
                    }
                    .padding(.bottom, r.caption.contains("Frei") ? AppShotLegend.height + AppShotLegend.gap : 0)
                }
            }
        }
        .padding(36)
        .frame(width: 1060, alignment: .leading)
        .background(dark)
    }

    private static func menuBar(recording: Bool, dark: Bool) -> some View {
        let img = MenuBarIcon.image(recording: recording)
        return Image(nsImage: img)
            .renderingMode(img.isTemplate ? .template : .original)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: img.size.width, height: img.size.height)
            .clipped()
            .foregroundStyle(dark ? Color.white : Color.black)
            .frame(width: 44, height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(dark ? Color(white: 0.12) : Color(white: 0.93)))
    }

    /// Miniatur-Bildschirm mit der Pille an allen 6 Ankern (Geometrie aus HUDAnchor.origin).
    private static func anchors() -> some View {
        let vf = NSRect(x: 0, y: 0, width: 1200, height: 720)
        let pillSize = NSSize(width: 150, height: DS.pillHeight)
        return ZStack(alignment: .topLeading) {
            light
            ForEach(HUDAnchor.allCases) { a in
                let o = a.origin(for: pillSize, in: vf)
                HUDPill(phase: .recording(mode: .default, locked: false), levels: sampleLevels(), elapsed: 2, vibrancy: false)
                    .overlay(alignment: .bottom) {
                        Text(a.title + (a == .default ? " (Standard)" : ""))
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.black.opacity(0.6))
                            .offset(y: a.isTop ? 22 : -44)
                    }
                    .position(x: o.x + pillSize.width / 2, y: vf.height - (o.y + pillSize.height / 2))
            }
        }
        .frame(width: vf.width, height: vf.height)
    }

    /// Echte Layoutbreite jeder Aufnahmephase, unabhängig von Schatten und Hintergrund.
    private static func sequence(in dir: URL) -> Bool {
        let rec = HUDPhase.recording(mode: .default, locked: false)
        let frames: [(String, Double, HUDPhase, Double)] = [
            ("Start", 0, rec, 0), ("Hören", 0.3, rec, 0.3), ("Hören", 2, rec, 2),
            ("Hören", 4.99, rec, 2), ("Timer", 5, rec, 2), ("Timer", 5.25, rec, 2),
            ("Timer", 6, rec, 2), ("Verarbeitung", 6.25, .processing(mode: .default), 0),
            ("Verarbeitung", 6.55, .processing(mode: .default), 0.3),
            ("Treffer", 6.94, .done(ms: 700), 0.24), ("Eingefügt", 7.5, .done(ms: 700), 0.8),
        ]
        var measurements = "seconds,phase,width_pt\n"
        for (index, frame) in frames.enumerated() {
            let (label, time, phase, clock) = frame
            let pill = HUDPill(phase: phase, levels: sampleLevels(), elapsed: time, vibrancy: false,
                               audio: time == 0 ? .waiting : .live)
                .environment(\.pillClock, clock).fixedSize()
            let renderer = ImageRenderer(content: pill)
            renderer.scale = 2
            guard let size = renderer.nsImage?.size else { return false }
            measurements += "\(time),\(label),\(size.width)\n"
            let pair = HStack(spacing: 0) {
                pill.frame(width: 230, height: 80).background(light)
                pill.frame(width: 230, height: 80).background(dark)
            }
            guard png(pair, to: dir.appendingPathComponent(String(format: "%02d.png", index))) else { return false }
        }
        do {
            try measurements.write(to: dir.appendingPathComponent("widths.csv"), atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }

    static func run(outPath: String) -> Int32 {
        let out = URL(fileURLWithPath: outPath)
        let dir = out.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = out.deletingPathExtension().lastPathComponent
        let sheet = HStack(spacing: 0) {
            column(light, captionColor: .black.opacity(0.6))
            column(dark, captionColor: .white.opacity(0.6))
        }
        let rec = VStack(alignment: .leading, spacing: 18) {
            Text("Aufnahme und Zeit")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
            HStack(spacing: 18) {
                ForEach([(0.0, "Start"), (1.0, "1 Sekunde"), (5.0, "5 Sekunden"), (600.0, "10 Minuten")], id: \.0) { t, cap in
                    VStack(spacing: 8) {
                        HUDPill(phase: .recording(mode: .chat, locked: false), levels: sampleLevels(), elapsed: t, vibrancy: false, audio: t == 0 ? .waiting : .live)
                            .environment(\.pillClock, t)
                        Text(cap).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 18) {
                    VStack(spacing: 8) {
                        HUDPill(phase: .recordingT3(target: AppShotChipMode.label(.draw, "Bild 1"), withScreenshot: true, screenPermMissing: false), levels: sampleLevels(), elapsed: 7, vibrancy: false)
                            .environment(\.pillClock, 0.95)
                        Text("Zeichen-Modus (roter Rahmen am Fenster)").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    }
                }
                HStack(spacing: 18) {
                    VStack(spacing: 8) {
                        HUDPill(phase: .recordingT3(target: AppShotChipMode.label(.free, "Frei bedienen, 1 Bild"), withScreenshot: true, screenPermMissing: false), levels: sampleLevels(), elapsed: 12, vibrancy: false)
                            .environment(\.pillClock, 0.95)
                        Text("App-Bedien-Modus nach 1× ⌘ (Scrollen & Klicken)").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    }
                    VStack(spacing: 8) {
                        HUDPill(phase: .copiedAppShot(withScreenshot: true), levels: sampleLevels(), vibrancy: false)
                            .environment(\.pillClock, 0.32)
                        Text("App-Shot kopiert · ⌘V").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
        }.padding(28).background(dark)
        let files: [(AnyView, URL)] = [
            (AnyView(sheet), out),
            (AnyView(rec), dir.appendingPathComponent("\(stem)-recording.png")),
            (AnyView(anchors()), dir.appendingPathComponent("\(stem)-anchors.png")),
            (AnyView(appleSystem()), dir.appendingPathComponent("\(stem)-apfel-system.png")),
        ]
        var ok = true
        for (view, url) in files {
            let done = png(view, to: url)
            print("\(done ? "OK" : "FEHLER") \(url.path)")
            ok = ok && done
        }
        let frames = dir.appendingPathComponent("\(stem)-sequence", isDirectory: true)
        try? FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        ok = sequence(in: frames) && ok
        return ok ? 0 : 1
    }
}
#endif
