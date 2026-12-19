import AppKit
import SwiftUI

@MainActor
final class AboutTell: NSObject, NSWindowDelegate {
    static let shared = AboutTell()
    nonisolated static let credits = [
        "Spracherkennung",
        "Parakeet TDT v3 und Parakeet CTC 110M, NVIDIA (CC-BY-4.0), für Core ML umgewandelt von FluidInference",
        "Cohere Transcribe 2.0 Nano, Cohere Labs (Apache-2.0)",
        "cohere-metal, Bradley Farquharson (MIT)",
        "FluidAudio, FluidInference (Apache-2.0), mit Teilen unter Apache-2.0, MIT und BSD",
        "",
        "Updates",
        "Sparkle (MIT), mit Teilen unter BSD, MIT und zlib",
    ]

    /// Freiwillige Unterstützung; öffnet nur auf Klick den Browser, kein Netz im Hintergrund.
    nonisolated static let supportURL = URL(string: "https://usetell.app/support#unterstuetzen")!

    nonisolated static func versionLine(info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "Tell (Entwicklungs-Build)" }
        return "Tell \(version)" + ((info?["CFBundleVersion"] as? String).map { " (Build \($0))" } ?? "")
    }

    private lazy var window: NSWindow = {
        let w = NSWindow(contentViewController: NSHostingController(rootView: AboutTellView()))
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.title = "Über Tell"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        return w
    }()

    @objc func show(_ sender: Any?) { DockPresence.shared.show(window) }
    func windowWillClose(_ notification: Notification) { DockPresence.shared.closed(window) }
}

/// The only place that responds to a deliberate touch on the mark or the line.
/// The clock exists only during a gesture's short echo. No sound or haptic effect.
struct AboutTellView: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var gesture: Gesture?
    @State private var showsCredits = false
    #if DEBUG
    var playPreview = false
    #endif
    private enum Gesture: Equatable {
        case wave(Date), hit(Date)
        var start: Date {
            switch self { case .wave(let t), .hit(let t): t }
        }
    }

    var body: some View {
        VStack(spacing: DS.aboutGap) {
            Button { play(.hit(.now)) } label: {
                ZStack {
                    if case .hit(let start) = gesture, !still {
                        TimelineView(.animation(minimumInterval: 1 / 60)) { clock in
                            TellHitCanvas(t: clock.date.timeIntervalSince(start), size: 62, ink: .primary)
                        }
                    } else {
                        TellLogo(size: 62, accent: false)
                    }
                }
                .frame(width: 76, height: 76)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tell")
            Text("Tell").font(.largeTitle.bold())
            let info = Bundle.main.infoDictionary ?? [:]
            let version = info["CFBundleShortVersionString"] as? String ?? ""
            let build = info["CFBundleVersion"] as? String ?? ""
            Text(verbatim: build.isEmpty ? version : "\(version) (\(build))")
                .foregroundStyle(.secondary).textSelection(.enabled)
            Group {
                if case .wave(let start) = gesture, !still {
                    TimelineView(.animation(minimumInterval: 1 / 60)) { clock in
                        line(progress: clock.date.timeIntervalSince(start) / 0.6)
                    }
                } else {
                    line(progress: 1)
                }
            }
            .frame(width: 156, height: 30)
            .contentShape(Rectangle())
            .onHover { if $0 && gesture == nil { play(.wave(.now)) } }
            .accessibilityHidden(true)
            HStack(spacing: DS.aboutGap) {
                if let notice = info["NSHumanReadableCopyright"] as? String {
                    Text(verbatim: notice).foregroundStyle(.secondary)
                }
                Button("Lizenzen") { showsCredits = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsCredits) {
                        VStack(alignment: .leading, spacing: DS.aboutGap) {
                            Text(verbatim: AboutTell.credits.joined(separator: "\n"))
                                .font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            if let folder = Bundle.main.url(forResource: "Licenses", withExtension: nil) {
                                Button("Lizenztexte zeigen") { NSWorkspace.shared.open(folder) }
                            }
                        }
                        .padding().frame(width: 340)
                    }
                Button("Tell unterstützen") { NSWorkspace.shared.open(AboutTell.supportURL) }
                    .buttonStyle(.link)
            }
            .font(.caption)
        }
        .padding(.top, DS.aboutTop).padding(.bottom, DS.aboutBottom).frame(width: 340)
        .task(id: gesture) {
            guard let gesture else { return }
            let duration = if case .wave = gesture { 0.6 } else { TellHitCanvas.duration }
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            if self.gesture == gesture { self.gesture = nil }
        }
        #if DEBUG
        .task {
            guard playPreview else { return }
            play(.wave(.now))
            do { try await Task.sleep(for: .seconds(1.7)) } catch { return }
            play(.hit(.now))
        }
        #endif
        .onDisappear { gesture = nil }
    }

    private func play(_ value: Gesture) {
        guard !still else { return }
        gesture = value
    }

    private func line(progress: Double) -> some View {
        Canvas { context, size in
            for index in 0..<39 {
                let x = Double(index) / 38
                let d = (x - (1.6 * progress - 0.3)) * 11
                let h = 2 + 19 * exp(-d * d) * abs(cos(4 * d))
                let bar = CGRect(x: 1 + CGFloat(index) * 4, y: (size.height - h) / 2, width: 2, height: h)
                context.fill(Path(roundedRect: bar, cornerRadius: bar.width / 2), with: .foreground)
            }
        }.foregroundStyle(.secondary)
    }
}
