#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellCore
import TellMeetings
import Vision
/// Offscreen-Abzug der Tell-5-Oberflächen als Bedienungshilfen-Bäume. Läuft im eigenen Prozess auf dem echten
/// Main-Thread (`--render-settings <datei>.json`), weil der Selftest über `dispatchMain()` keine Fenster bauen darf.
/// Fenster werden nie gezeigt (weit außerhalb jedes Bildschirms, `.prohibited`).
@MainActor
enum SurfaceProbe {

    struct Node: Codable {
        var role: String
        var text: String
        var help = ""
        /// Weitere Aktionen (VoiceOver: Ctrl-Opt-Cmd-Leertaste)
        var actions: [String] = []
    }

    /// Ansicht offscreen zeichnen und alle Bedienungshilfen-Knoten (Rolle, Titel/Label/Wert) einsammeln
    static func surface<V: View>(_ view: V, size: CGSize = SettingsRenderer.windowSize, dark: Bool = false,
                                 ocr readsImage: Bool = true) -> [Node] {
        // wie `SettingsRenderer.snapshot`: Layout auf 2× (Retina), sonst rundet ein 1×-Monitor am Render-Mac Zeilen anders
        // und die Texterkennung liest einzelne Zeilen nur halb („enden & Tastenkürz“)
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.displayScale, 2))
        let win = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                                 styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = host
        defer { win.close() }
        return nodes(in: win) {
            readsImage ? SettingsRenderer.png(of: host.superview ?? host) : nil
        }
    }

    private static func nodes(in win: NSWindow, image: () -> Data?) -> [Node] {
        guard let host = win.contentView else { return [] }
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }
        // SwiftUI legt die Knoten erst auf Anfrage an: einmal fragen, Lauf drehen lassen, dann lesen
        _ = host.accessibilityChildren()
        for _ in 0..<2 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)); _ = host.accessibilityChildren() }
        var out = accessibilityNodes(in: host)
        // sichtbarer Text: Bild in 2× wie auf Retina, lokal erkannt (Vision, ohne Netz)
        if let png = image() {
            out += ocr(png).map { Node(role: "OCR", text: $0) }
        }
        return out
    }

    private static func accessibilityNodes(in host: NSView) -> [Node] {
        var out: [Node] = []
        var seen = Set<ObjectIdentifier>()
        /// Getter der Bedienungshilfen (NSView, NSAccessibilityElement und SwiftUIs eigene Knoten) per Selektor
        func get(_ o: NSObject, _ key: String) -> Any? {
            o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil
        }
        func walk(_ any: Any, depth: Int) {
            guard depth < 40, let o = any as? NSObject, seen.insert(ObjectIdentifier(o)).inserted else { return }
            let role = (get(o, "accessibilityRole") as? String) ?? ""
            guard role != "AXScrollBar" else { return }
            var parts = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue", "accessibilityValueDescription"]
                .compactMap { get(o, $0) as? String }.filter { !$0.isEmpty }
            // ältere Attribut-API (so liest VoiceOver Symbol-Knöpfe und Menüs)
            if parts.isEmpty, o.responds(to: NSSelectorFromString("accessibilityAttributeValue:")) {
                parts = [NSAccessibility.Attribute.description, .title].compactMap {
                    o.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: $0.rawValue)?.takeUnretainedValue() as? String
                }.filter { !$0.isEmpty }
            }
            if parts.isEmpty, get(o, "accessibilitySubrole") as? String == "AXSearchField",
               let prompt = get(o, "accessibilityPlaceholderValue") as? String {
                parts = [prompt]
            }
            out.append(Node(role: role, text: parts.joined(separator: " | "), help: get(o, "accessibilityHelp") as? String ?? "",
                            actions: (get(o, "accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []).map(\.name)))
            var kids = (get(o, "accessibilityChildren") as? [Any]) ?? []
            if kids.isEmpty, o.responds(to: NSSelectorFromString("accessibilityAttributeValue:")) {
                kids = (o.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: NSAccessibility.Attribute.children.rawValue)?
                    .takeUnretainedValue() as? [Any]) ?? []
            }
            for c in kids { walk(c, depth: depth + 1) }
        }
        walk(host, depth: 0)
        return out
    }

    /// Zeilen, die im Bild stehen (Vision, genau, ohne Sprachkorrektur)
    static func ocr(_ png: Data) -> [String] {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["de-DE", "en-US"]
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: img).perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    /// Im Render-Prozess: alle Oberflächen einsammeln und als JSON schreiben
    static func dump(to url: URL) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Das setzt auch VoiceOver. Ohne das Merkmal baut SwiftUI den Baum nur in Teilen auf.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        var out: [String: [Node]] = [:]
        out["sidebar"] = surface(MainSidebar(state: SettingsRenderer.sampleState()), size: CGSize(width: DS.sidebarWidth, height: 600))
        for tab in SettingsTab.allCases {
            let state = SettingsRenderer.sampleState()
            state.settingsTab = tab
            let window = SettingsRenderer.settingsWindow(state: state, size: SettingsWindowController.size, dark: false)
            defer { window.close() }
            out["settings-\(tab.rawValue)"] = nodes(in: window) { SettingsRenderer.settingsImage(window) }
            let items = window.toolbar?.items.compactMap(\.view) ?? []
            out["settings-toolbar-\(tab.rawValue)"] = items.flatMap { accessibilityNodes(in: $0) }
        }
        for topic in AdvancedTopic.allCases {
            let st = SettingsRenderer.sampleState()
            out["settings-advanced-\(topic.rawValue)"] = surface(AdvancedSheet(topic: topic, state: st, settings: st.settings) {},
                                                                 size: CGSize(width: DS.Clip.sheetWidth, height: 1_000))
        }
        let settingsSearch = SettingsSearch()
        settingsSearch.query = "clipboard"
        let window = SettingsRenderer.settingsWindow(state: SettingsRenderer.sampleState(), size: SettingsWindowController.minSize,
                                                     dark: true, search: settingsSearch)
        out["settings-search"] = nodes(in: window) { SettingsRenderer.settingsImage(window) }
        settingsSearch.query = "xxxzzz"
        out["settings-empty"] = nodes(in: window) { SettingsRenderer.settingsImage(window) }
        window.close()
        let search = SettingsRenderer.sampleState()
        SettingsRenderer.searchSetup(query: "budget")(search)
        out["cmdk"] = surface(CommandSearchPanel(model: search.search), size: CGSize(width: 600, height: 520), dark: true)
        for job in SettingsRenderer.tell5Jobs() where job.name.hasPrefix("06b-cmd-k-leer-") {
            let state = SettingsRenderer.sampleState()
            job.setup?(state)
            out[job.name] = surface(MainRootView(state: state, settings: state.settings), size: job.size, dark: job.dark)
        }
        let history = SettingsRenderer.sampleState()
        out["history"] = surface(HistoryPane(state: history, settings: history.settings), size: CGSize(width: 620, height: 600))
        // Videos mit synthetischen Clips, Liste und ausgeklappter Eintrag
        if let clips = MeetingsRenderer.wait({ await ClipsRenderer.prepare() }) {
            defer { try? FileManager.default.removeItem(at: clips.tmp) }
            for (name, expanded) in [("videos", false), ("videos-detail", true)] {
                let st = SettingsRenderer.sampleState()
                st.section = .videos
                st.previewClips = clips.clips
                if expanded { st.previewExpandedClip = clips.clips.first?.id }
                out[name] = surface(MainRootView(state: st, settings: st.settings))
            }
        }
        for (name, nodes) in HUDRenderer.surfaces() { out["pill-\(name)"] = nodes }
        for segment in WordsSegment.allCases {
            for dark in [false, true] {
                let st = SettingsRenderer.sampleState()
                st.wordsSegment = segment
                st.ctcModelAvailable = false
                st.ctcDownloadProgress = 0.4
                out["words-\(segment.rawValue)-\(dark ? "dark" : "light")"] =
                    surface(WordsPane(state: st, settings: st.settings), size: CGSize(width: 620, height: 900), dark: dark)
            }
        }
        guard let data = try? JSONEncoder().encode(out), (try? data.write(to: url)) != nil else { return 1 }
        print("OK \(url.path) (\(out.count) Oberflächen)")
        return 0
    }
}
#endif
