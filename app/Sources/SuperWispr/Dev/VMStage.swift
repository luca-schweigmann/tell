#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellClips
import TellCore
import TellMeetings

/// Nur im Wegwerf-Gast des Apple Lab (`scripts/vm/tell-vm.py`, `TELL_VM_STAGE=1` im Info.plist der Testhülle).
/// Eine schwebende Leiste zeigt lesbar, was man im Bild nicht sieht: vorderste App, Dock-Zustand, Zahl der Wechsel.
/// Ihre Knöpfe lösen aus, was ohne Mikrofon und Freigaben sonst nicht ginge. Bedient wird alles mit der Maus des Gastes.
@MainActor
final class VMStage: ObservableObject {
    static let shared = VMStage()
    static var asked: Bool { ProcessInfo.processInfo.environment["TELL_VM_STAGE"] == "1" }

    struct Hooks {
        var open: () -> Void
        var close: () -> Void
        var pill: (Bool) -> Void
    }
    @Published private(set) var front = "?"
    @Published private(set) var dock = false
    @Published private(set) var switches = 0
    @Published private(set) var activations = 0
    @Published private(set) var dictating = false
    /// Klick auf die Textzeile: nur noch ein kleines Feld am Bildrand, sonst verdeckt die Leiste Knöpfe von Tell
    @Published private(set) var folded = false
    private var hooks: Hooks?
    private var panel: NSPanel?

    /// Synthetischer Verlauf, vor dem ersten Lesen. Nur in einen leeren Ordner.
    static func seed() {
        guard asked, DictationStore.shared.last() == nil else { return }
        let now = Date().timeIntervalSince1970
        let texts = ["Darunter folgt der Nachbar.", ClickProbe.longText, "Oben steht eine kurze Nachricht."]
        for (i, t) in texts.enumerated() {
            DictationHistory.shared.record(app: "com.apple.TextEdit", mode: "default", raw: t, text: t, sttMs: 90, polishMs: 5, ts: now - Double(300 - i * 60))
            DictationStore.shared.append(.init(ts: now - Double(300 - i * 60), raw: t, text: t, app: "com.apple.TextEdit", mode: "default", status: "pasted"))
        }
        LocalGlossaryStore.shared.learnPairs([("graph ql", "GraphQL"), ("super base", "Supabase")])
        LocalGlossaryStore.shared.addTerm("Beispielwort")
        _ = SnippetStore.shared.upsert(trigger: "meine adresse", text: "Musterweg 1, 12345 Beispielstadt")
        var meeting = SyntheticMeeting.make(start: Date(timeIntervalSinceNow: -7_200))
        meeting.title = "Yoga-Kurs Planung mit Sam"
        MeetingArchive().save(meeting)
        Task { do { _ = try await ClipsRenderer.sampleClips(store: .standard) } catch { NSLog("VM-Bühne: Videos fehlen, \(error)") } }
    }

    func start(_ hooks: Hooks) {
        guard Self.asked else { return }
        self.hooks = hooks
        dock = NSApp.activationPolicy() == .regular
        let wasDictating = DockPresence.shared.dictating
        DockPresence.shared.dictating = { [weak self] in self?.dictating == true || wasDictating() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activations += 1 }
        }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        RunLoop.main.add(timer, forMode: .common)   // auch während ein Menü offen ist
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 64), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.canHide = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: Bar(stage: self))
        panel = p
        place()
        p.orderFrontRegardless()
    }

    private func place() {
        guard let panel, let s = NSScreen.main else { return }
        let size = folded ? NSSize(width: 16, height: 16) : NSSize(width: 400, height: 64)
        panel.setFrame(NSRect(x: s.frame.maxX - size.width - (folded ? 0 : 4), y: s.visibleFrame.maxY - 2 - size.height, width: size.width, height: size.height), display: true)
    }
    fileprivate func fold() { folded.toggle(); place() }

    private func look() {
        let f = NSWorkspace.shared.frontmostApplication
        let name = f?.processIdentifier == getpid() ? "Tell" : f?.localizedName ?? "niemand"
        if name != front { front = name }
        let d = NSApp.activationPolicy() == .regular
        if d != dock { dock = d; switches += 1 }
    }

    fileprivate func toggleDictation() {
        dictating.toggle()
        hooks?.pill(dictating)
    }
    /// verzögert, damit vorher noch in die andere App geklickt werden kann
    fileprivate func later(_ open: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in open ? self?.hooks?.open() : self?.hooks?.close() }
    }
    fileprivate func blink() {
        for i in 0..<6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.12) { [weak self] in i % 2 == 0 ? self?.hooks?.close() : self?.hooks?.open() }
        }
    }
    fileprivate func textEdit() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Notiz.txt")
        try? "start ".write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration())
    }

    private struct Bar: View {
        @ObservedObject var stage: VMStage
        var body: some View {
            if stage.folded { Button { stage.fold() } label: { Color.black.frame(width: 16, height: 16) }.buttonStyle(.plain) } else { full }
        }
        private var full: some View {
            VStack(alignment: .leading, spacing: DS.pillSpacing) {
                Button { stage.fold() } label: {
                    Text("Vorn \(stage.front) | Dock \(stage.dock ? "ja" : "nein") | Wechsel \(stage.switches) | Aktiv \(stage.activations) | Diktat \(stage.dictating ? "ja" : "nein")")
                        .font(DS.Typo.rowSubtitle.weight(.semibold))
                }
                .buttonStyle(.plain)
                HStack(spacing: DS.rowInset) {
                    Button("Notiz") { stage.textEdit() }
                    Button("Sprechen") { stage.toggleDictation() }
                    Button("Aufmachen") { stage.later(true) }
                    Button("Zumachen") { stage.later(false) }
                    Button("Flattern") { stage.blink() }
                }
                .buttonStyle(.plain).font(DS.Typo.rowSubtitle)
            }
            .foregroundStyle(.white).padding(DS.pillSpacing)
            .frame(width: 400, height: 64, alignment: .leading)
            .background(Color.black)
        }
    }
}
#endif
