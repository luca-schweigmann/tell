import AppKit
import AVKit
import SwiftUI
import TellClips
import TellCore
import TellMCP

// MARK: Zeile

/// Video-Zeile: Vorschaubild, Titel, Länge und Quelle, rechts die Uhrzeit. POINT und Kunde tragen ein Schloss.
struct ClipRow: View {
    let clip: ClipPackage
    var expanded: Bool
    var store: ClipStore = .standard
    var onToggle: () -> Void = {}
    var onChanged: () -> Void = {}
    /// Eine Meldung ist neu erschienen: Liste so weit rollen, dass man sie sieht
    var onNotice: () -> Void = {}
    static let noticeID = "clip-meldung"
    @State private var hover = false
    /// Löschen abgebrochen, weil der öffentliche Link nicht widerrufen werden konnte
    @State private var deleteError: String?
    @State private var asksDelete = false

    private var m: ClipManifest { clip.manifest }

    /// Aufnahme endete ohne Stopp-Klick (Fenster zu, Display weg): Grund als Tooltip
    private var partialReason: String? {
        if case .partial(let reason) = m.state { return reason }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.gap) {
            Button(action: onToggle) {
                HStack(alignment: .center, spacing: DS.Clip.rowGap) {
                    ClipPoster(clip: clip)
                        .frame(width: DS.Clip.thumbSize.width, height: DS.Clip.thumbSize.height)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Clip.thumbRadius, style: .continuous))
                    VStack(alignment: .leading, spacing: DS.Clip.hair) {
                        Text(m.displayTitle)
                            .font(DS.Typo.historyText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: DS.Clip.tight) {
                            Image(systemName: m.source.kind.systemImage).imageScale(.small)
                            Text("\(ClipManifest.durationText(m.trim.length)), \(m.source.kind.title)\(partialReason == nil ? "" : ", Teilaufnahme")")
                                .help(partialReason ?? "")
                            if m.policy.isOfflineOnly {
                                Image(systemName: "lock.fill").imageScale(.small)
                                Text(m.profile.unifiedTitle)
                            }
                        }
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(Self.time(m.createdAt))
                        .font(DS.Typo.rowSubtitle)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken)
            .accessibilityValue(expanded ? "Ausgeklappt" : "Eingeklappt")
            .accessibilityHint(expanded ? "Zuklappen" : "Vorschau und Schnitt öffnen")
            if expanded {
                ClipDetail(clip: clip, store: store, onChanged: onChanged, onNotice: onNotice)
                    .padding(.leading, DS.Clip.detailIndent)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, DS.Clip.rowHorizontal)
        .padding(.vertical, DS.Clip.rowPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous)
            .fill(expanded ? DS.sidebarSelection : (hover ? DS.rowHover : Color.clear)))
        .onHover { hover = $0 }
        .contextMenu {
            Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting([clip.videoURL]) }
            Button("Löschen …", role: .destructive) { asksDelete = true }
        }
        .confirmationDialog("„\(m.displayTitle)“ löschen?", isPresented: $asksDelete) {
            Button("Löschen", role: .destructive) { deleteClip() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Das Video ist danach weg, auch ein geteilter Link.")
        }
        .alert("Video nicht gelöscht", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    /// Titel, Dauer, Quelle, Schutz und Zeit wie in der Zeile (Schloss und Teilaufnahme sonst nur als Symbol und Tooltip)
    private var spoken: String {
        [m.displayTitle, "Video", ClipManifest.durationText(m.trim.length), m.source.kind.title,
         partialReason == nil ? nil : "Teilaufnahme", m.policy.isOfflineOnly ? m.profile.unifiedTitle : nil, Self.time(m.createdAt)]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// Geteilter Clip: erst den Link widerrufen, dann lokal löschen. Geht der Widerruf nicht, bleibt alles stehen.
    private func deleteClip() {
        let uploader = ClipUploader(config: ClipWorkerAccess.credentials.load(), transport: ClipWorkerAccess.transport)
        let clip = clip, store = store
        Task { @MainActor in
            do {
                try await uploader.delete(clip, store: store)
                onChanged()
            } catch {
                deleteError = Self.deleteFailure(error)
            }
        }
    }

    static func deleteFailure(_ error: Error) -> String {
        "Der öffentliche Link ließ sich nicht widerrufen, deshalb bleibt das Video samt Link erhalten. \(error) "
            + "Später erneut löschen."
    }

    static func time(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) || Calendar.current.isDateInYesterday(d) { return time }
        return "\(d.formatted(.dateTime.day().month(.abbreviated))), \(time)"
    }
}

/// Vorschaubild aus dem Paket (thumbnail.jpg), sonst ruhige Fläche mit Quellen-Glyphe
struct ClipPoster: View {
    let clip: ClipPackage

    var body: some View {
        if let image = ClipFrameCache.shared.poster(for: clip) {
            GeometryReader { g in
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: g.size.width, height: g.size.height)
                    .clipped()
            }
        } else {
            ZStack {
                DS.Clip.stripFill
                Image(systemName: clip.manifest.source.kind.systemImage).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Detail

/// Ausgeklappter Clip: Video (Poster bis zum Abspielen), Trim-Leiste mit zwei Griffen, Marker und Klicks, Aktionen
struct ClipDetail: View {
    let clip: ClipPackage
    var store: ClipStore = .standard
    var onChanged: () -> Void = {}
    var onNotice: () -> Void = {}
    @State private var trim: ClipTrim
    @State private var autoZoom: Bool
    @State private var studioStyle: ClipStudioStyle
    @State private var player: AVPlayer?
    @State private var handingOff = false
    @State private var granted = false
    @State private var agentsOn = false
    @State private var transcript = Disclosure()
    /// Ergebnis von „An Coding-Agent“ (ruhige Zeile unter den Aktionen)
    @State private var agentStatus: String?
    @State private var sharing = false
    @State private var shareError: String?
    @State private var anchor = ClipShareAnchor()
    @State private var frames: [NSImage] = []
    @StateObject private var link: ClipLinkModel

    init(clip: ClipPackage, store: ClipStore = .standard, onChanged: @escaping () -> Void = {}, onNotice: @escaping () -> Void = {}, link: ClipLinkModel? = nil,
         agentStatus: String? = nil) {
        self.clip = clip
        self.store = store
        self.onChanged = onChanged
        self.onNotice = onNotice
        _trim = State(initialValue: clip.manifest.trim)
        _autoZoom = State(initialValue: clip.manifest.autoZoomOnClick)
        _studioStyle = State(initialValue: clip.manifest.studioStyle)
        _agentStatus = State(initialValue: agentStatus)
        _frames = State(initialValue: ClipFrameCache.shared.frames(for: clip) ?? [])
        _link = StateObject(wrappedValue: link ?? ClipLinkModel(clip: clip))
    }

    private var m: ClipManifest { clip.manifest }
    private var aspect: CGFloat { CGFloat(max(1, m.pixelWidth)) / CGFloat(max(1, m.pixelHeight)) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.section) {
            stage
            VStack(alignment: .leading, spacing: DS.Clip.tight) {
                ClipTrimBar(trim: $trim, frames: frames,
                            markers: m.markers.map(\.time), clicks: m.clicks.filter(\.isInsideCanvas).map(\.time),
                            onCommit: commitTrim)
                    .frame(height: DS.Clip.trimHeight)
                HStack {
                    Text(ClipTrimBar.clock(trim.start))
                    Spacer()
                    Text(trim.isFull ? ClipManifest.durationText(trim.length) : "Ausschnitt \(ClipManifest.durationText(trim.length))")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(ClipTrimBar.clock(trim.end))
                }
                .font(DS.Typo.rowSubtitle)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)   // steht als Wert an der Leiste
            }
            actions
            notices
            exportOptions
            if let text = transcriptLine {
                VStack(alignment: .leading, spacing: DS.Clip.tight) {
                    let line = ExpandableText(text: text, lines: 3, expanded: transcript.isOpen)
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(.secondary)
                    if !transcript.isOpen {
                        Button { transcript.tap() } label: { line.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Aufklappen")
                    } else {
                        line
                        Button("Weniger") { transcript.close() }
                            .buttonStyle(.link)
                            .font(DS.Typo.rowSubtitle)
                    }
                }
            }
        }
        .task(id: clip.id) {
            if frames.isEmpty { frames = await ClipFrameCache.shared.loadFrames(for: clip) }
        }
        .onDisappear { player?.pause() }
        .onChange(of: [shareError != nil, agentStatus != nil, link.hasRow]) { old, new in
            // sonst steht die Antwort auf „An Coding-Agent“ unter dem Fensterrand und der Knopf wirkt tot
            if zip(old, new).contains(where: { !$0 && $1 }) { onNotice() }
        }
    }

    /// Antworten auf die Knöpfe, direkt darunter
    @ViewBuilder private var notices: some View {
        if shareError != nil || agentStatus != nil || (clip.allows(.cloudLink) && link.hasRow) {
            VStack(alignment: .leading, spacing: DS.Clip.gap) {
                if let shareError {
                    Text(shareError).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                }
                if let agentStatus {
                    Text(agentStatus)
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if clip.allows(.cloudLink), link.hasRow {
                    ClipLinkRow(model: link, retry: createLink, revoke: { link.revoke(clip, store: store) })
                }
            }
            .id(ClipRow.noticeID)
        }
    }

    @ViewBuilder private var stage: some View {
        ZStack {
            if let player {
                ClipPlayerView(player: player)
            } else {
                ClipPoster(clip: clip).accessibilityHidden(true)
                Button(action: play) {
                    Image(systemName: "play.fill")
                        .font(DS.Clip.playGlyph)
                        .foregroundStyle(.white)
                        .padding(DS.Clip.section)
                        .background(DS.Clip.dim, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Abspielen")
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .frame(maxHeight: DS.Clip.playerMaxHeight)
        .clipShape(RoundedRectangle(cornerRadius: DS.Clip.playerRadius, style: .continuous))
    }

    private var actions: some View {
        HStack(spacing: DS.Clip.gap) {
            if clip.allows(.shareSheet) {
                Button(action: share) {
                    Label(sharing ? "Bereite vor …" : "Teilen", systemImage: "square.and.arrow.up")
                }
                .disabled(sharing)
                .background(ClipShareAnchorView(anchor: anchor))
            }
            if clip.allows(.cloudLink) {
                ClipLinkButton(model: link, create: createLink)
                    .disabled(sharing)
                    .popover(isPresented: $link.showSetup, arrowEdge: .bottom) {
                        ClipWorkerSetupView(onSaved: {
                            link.showSetup = false
                            createLink()
                        }, onCancel: { link.showSetup = false })
                    }
            }
            if clip.allows(.agentComposer) {
                Button(action: handOff) {
                    Label(handingOff ? "Bereite vor …" : "An Coding-Agent", systemImage: "arrow.up.forward.app")
                }
                .disabled(handingOff)
                .help("Schlüsselbild mit Markierung, wörtliches Zitat und Adresse des Videos in die Zwischenablage und in den zuletzt aktiven Coding-Agent")
            }
            moreMenu
            if !clip.allows(.shareSheet) {
                Label("\(m.profile.unifiedTitle), bleibt auf diesem Mac", systemImage: "lock.fill")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .help("Lokale Profile: kein Teilen, kein Upload, keine Übergabe an Agents")
            }
            Spacer(minLength: DS.Clip.gap)
        }
        .controlSize(.small)
        .lineLimit(1)
    }

    /// Selteneres hinter „Mehr“, damit die Aktionszeile auch im schmalen Fenster ganz lesbar bleibt
    private var moreMenu: some View {
        Menu {
            Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting([clip.videoURL]) }
            if clip.allows(.mcp), agentsOn {
                Button(granted ? "Agent-Zugriff widerrufen" : "Für Agents freigeben") {
                    do {
                        try AgentSettings.setClip(clip.id, shared: !granted)
                        granted.toggle()
                    } catch { shareError = "Agent-Zugriff konnte nicht geändert werden." }
                }
            }
        } label: {
            Label("Mehr", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Mehr Aktionen")
        .accessibilityLabel("Mehr Aktionen")
        .onAppear {
            let gate = AgentGate.load()
            agentsOn = gate.agents.enabled
            granted = clip.allows(.mcp) && gate.clip(clip.id)
        }
    }

    /// Wie geteilt wird: Look (Original oder Studio-Fläche) und Auto-Zoom. Das Original bleibt immer unverändert.
    @ViewBuilder private var exportOptions: some View {
        let shareable = clip.allows(.shareSheet)
        if shareable || m.source.includesScreen {
            HStack(spacing: DS.Clip.gap) {
                if shareable {
                    Text("Beim Teilen")
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Picker("Look beim Teilen", selection: $studioStyle) {
                        ForEach(ClipStudioStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Studio: runde Ecken, weicher Schatten, ruhige Fläche, Zeiger-Halo und Klick-Ringe")
                    .onChange(of: studioStyle) { _, style in save { $0.manifest.studioStyle = style } }
                }
                Spacer(minLength: DS.Clip.gap)
                if m.source.includesScreen {
                    // Der Schalter kommt sonst ohne Namen bei VoiceOver an
                    Text("Auto-Zoom").font(DS.Typo.rowSubtitle).accessibilityHidden(true)
                    Toggle("Auto-Zoom", isOn: $autoZoom)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .accessibilityLabel("Auto-Zoom beim Teilen")
                        .disabled(m.clicks.isEmpty)
                        .help(m.clicks.isEmpty ? "Keine Klicks im Video" : "Beim Teilen sanft auf jeden Klick zoomen")
                        .onChange(of: autoZoom) { _, on in save { $0.manifest.autoZoomOnClick = on } }
                }
            }
            .controlSize(.small)
        }
    }

    /// D-011: Schlüsselbild (laufende Stelle oder erste Markierung) + Zitat + Clip-Adresse in die Zwischenablage und,
    /// wenn eingeschaltet, per ⌘V in den zuletzt aktiven Coding-Agent. POINT/Kunde erreichen das nie (Knopf fehlt,
    /// `ClipAgentHandoff` prüft Speicher und Platte).
    private func handOff() {
        guard !AgentPrivacyStore().load().deviceOnly else { shareError = "Nur auf diesem Gerät ist aktiv."; return }
        guard clip.allows(.agentComposer), !handingOff else { return }
        handingOff = true
        agentStatus = nil
        var pkg = clip
        pkg.manifest.trim = trim
        let at: Double? = player.flatMap { p in
            let t = p.currentTime().seconds - trim.start
            return t.isFinite && t > 0.05 && t <= trim.length ? t : nil
        }
        Task {
            defer { handingOff = false }
            do {
                let h = try await ClipAgentHandoff.make(pkg, at: at)
                let clipboardCount = Paster.writeAppShot(text: h.text, pngData: h.png, to: NSPasteboard.general)
                let outcome = await ClipAgentBridge.deliver(policy: pkg.manifest.policy, text: h.text, pngData: h.png, clipboardCount: clipboardCount)
                agentStatus = ClipAgentBridge.status(outcome, moment: h.moment)
            } catch {
                agentStatus = "Übergabe hat nicht geklappt: \(error)"
            }
        }
    }

    /// Link aus dem aktuellen Ausschnitt (Trim, Auto-Zoom) erstellen; gesperrte Profile erreichen das nie
    private func createLink() {
        guard !AgentPrivacyStore().load().deviceOnly else { shareError = "Nur auf diesem Gerät ist aktiv."; return }
        var pkg = clip
        pkg.manifest.trim = trim
        pkg.manifest.autoZoomOnClick = autoZoom
        pkg.manifest.studioStyle = studioStyle
        link.create(pkg, store: store)
    }

    private var transcriptLine: String? {
        switch m.transcript {
        case .ready:
            let text = clip.transcript().map(\.text).joined(separator: " ")
            return text.isEmpty ? nil : text
        case .pending: return "Transkript entsteht lokal …"
        case .unavailable: return "Noch kein Transkript. Tell holt es nach, sobald die Spracherkennung bereit ist."
        default: return nil
        }
    }

    private func play() {
        let item = AVPlayerItem(url: clip.videoURL)
        item.forwardPlaybackEndTime = CMTime(seconds: trim.end, preferredTimescale: 600)
        let p = AVPlayer(playerItem: item)
        p.seek(to: CMTime(seconds: trim.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player = p
        p.play()
    }

    private func commitTrim() {
        if let player {
            player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: trim.end, preferredTimescale: 600)
            player.seek(to: CMTime(seconds: trim.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        let t = trim
        save { $0.manifest.trim = t }
        // Vorschaubild zeigt den neuen Anfang
        let pkg = clip
        Task {
            if let img = await ClipExporter.thumbnail(of: pkg.videoURL, at: min(t.end, t.start + 0.8)),
               ClipThumbnail.writeJPEG(img, to: pkg.thumbnailURL) {
                ClipFrameCache.shared.invalidatePoster(pkg)
                onChanged()
            }
        }
    }

    private func save(_ change: (inout ClipPackage) -> Void) {
        var p = clip
        change(&p)
        guard p != clip else { return }
        // nur die geänderten Felder auf das aktuelle Manifest der Platte (Transkription kann inzwischen fertig sein)
        let edited = p.manifest
        try? store.modify(clip) { m in
            m.trim = edited.trim
            m.title = edited.title
            m.autoZoomOnClick = edited.autoZoomOnClick
            m.studioStyle = edited.studioStyle
        }
        onChanged()
    }

    /// Dieselbe Exportdatei unter lesbarem Namen: Empfänger sehen „Landingpage Review.mp4“ statt `share-<uuid>.mp4`.
    /// Harter Link im Paket, kein zweites Mal Platz; `pruneStaleShares` räumt den Ordner mit auf.
    static func named(_ export: URL, title: String) -> URL {
        let safe = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.whitespaces)).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        let dir = export.deletingPathExtension()
        let url = dir.appendingPathComponent("\(safe.isEmpty ? "Video" : String(safe.prefix(80))).mp4")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.linkItem(at: export, to: url)
            return url
        } catch { return export }
    }

    /// Teilen: share.mp4 aus Trim (und Auto-Zoom) erzeugen, dann das System-Teilen-Menü. Gesperrte Profile erreichen das nie.
    private func share() {
        guard !AgentPrivacyStore().load().deviceOnly else { shareError = "Nur auf diesem Gerät ist aktiv."; return }
        guard clip.allows(.shareSheet) else { return }
        sharing = true
        shareError = nil
        var pkg = clip
        pkg.manifest.trim = trim
        pkg.manifest.autoZoomOnClick = autoZoom
        pkg.manifest.studioStyle = studioStyle
        Task {
            defer { sharing = false }
            do {
                // eigene Exportdatei (`share-<uuid>.mp4`): ein Link-Upload nebenher bekommt nie diesen Schnitt
                let r = try await ClipExporter.export(pkg)
                if let view = anchor.view {
                    NSSharingServicePicker(items: [Self.named(r.url, title: clip.manifest.displayTitle)]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([r.url])
                }
            } catch {
                shareError = "Export fehlgeschlagen: \(error)"
            }
        }
    }
}

// MARK: Trim-Leiste

/// Filmstreifen mit zwei Griffen. Außerhalb des Ausschnitts abgedunkelt; Zeichnungen (Vermilion) und Klicks als Striche.
struct ClipTrimBar: View {
    @Binding var trim: ClipTrim
    var frames: [NSImage] = []
    var markers: [Double] = []
    var clicks: [Double] = []
    var onCommit: () -> Void = {}

    static func clock(_ t: Double) -> String {
        let tenths = Int((max(0, t) * 10).rounded())
        return "\(tenths / 600):" + String(format: "%02d", (tenths / 10) % 60) + ",\(tenths % 10)"
    }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let x0 = CGFloat(trim.fraction(of: trim.start)) * w
            let x1 = CGFloat(trim.fraction(of: trim.end)) * w
            ZStack(alignment: .topLeading) {
                strip(size: g.size)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Clip.handleRadius, style: .continuous))
                ForEach(Array(clicks.enumerated()), id: \.offset) { _, t in
                    tick(DS.Clip.clickTick).offset(x: CGFloat(trim.fraction(of: t)) * w - DS.Clip.tickWidth / 2, y: g.size.height - DS.Clip.tickHeight)
                }
                ForEach(Array(markers.enumerated()), id: \.offset) { _, t in
                    tick(DS.Clip.markerTick).offset(x: CGFloat(trim.fraction(of: t)) * w - DS.Clip.tickWidth / 2)
                }
                DS.Clip.trimOutside.frame(width: max(0, x0))
                DS.Clip.trimOutside.frame(width: max(0, w - x1)).offset(x: x1)
                // Zwei deckende Kanten bleiben auch beim Wechsel von hellen zu dunklen Videobildern sichtbar.
                let outline = RoundedRectangle(cornerRadius: DS.Clip.handleRadius, style: .continuous)
                outline.strokeBorder(DS.Clip.trimContour, lineWidth: DS.Clip.hair * 3)
                    .overlay(outline.strokeBorder(DS.Clip.trimRim, lineWidth: DS.Clip.hair * 2))
                    .frame(width: max(DS.Clip.handleWidth * 2, x1 - x0))
                    .offset(x: x0)
                    .allowsHitTesting(false)
                handle(.start, x: x0, width: w)
                handle(.end, x: x1 - DS.Clip.handleWidth, width: w)
            }
            .contentShape(Rectangle())
            .coordinateSpace(name: "trim")
        }
        .accessibilityElement()
        .accessibilityLabel("Ausschnitt")
        .accessibilityValue("\(Self.clock(trim.start)) bis \(Self.clock(trim.end)), Länge \(ClipManifest.durationText(trim.length))")
        .accessibilityHint("Anpassen verschiebt das Ende")
        .accessibilityAdjustableAction { dir in adjust { $0.setEnd($0.end + (dir == .increment ? 0.5 : -0.5)) } }
        .accessibilityAction(named: "Anfang früher") { adjust { $0.setStart($0.start - 0.5) } }
        .accessibilityAction(named: "Anfang später") { adjust { $0.setStart($0.start + 0.5) } }
    }

    private func adjust(_ change: (inout ClipTrim) -> Void) {
        var t = trim
        change(&t)
        trim = t
        onCommit()
    }

    private func strip(size: CGSize) -> some View {
        HStack(spacing: 0) {
            if frames.isEmpty {
                DS.Clip.stripFill
            } else {
                ForEach(Array(frames.enumerated()), id: \.offset) { _, img in
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: size.width / CGFloat(frames.count), height: size.height)
                        .clipped()
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .leading)
        .clipped()
    }

    private func tick(_ color: Color) -> some View {
        Rectangle().fill(color).frame(width: DS.Clip.tickWidth, height: DS.Clip.tickHeight)
    }

    private func handle(_ which: ClipTrim.Handle, x: CGFloat, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: DS.Clip.handleRadius, style: .continuous)
            .fill(DS.Clip.trimRim)
            .overlay(RoundedRectangle(cornerRadius: DS.Clip.handleRadius, style: .continuous)
                .strokeBorder(DS.Clip.trimContour, lineWidth: DS.Clip.hair))
            .overlay(Capsule().fill(DS.Clip.trimContour).frame(width: DS.Clip.hair * 2).padding(.vertical, DS.Clip.gap))
            .frame(width: DS.Clip.handleWidth)
            .offset(x: x)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim"))
                .onChanged { v in
                    let f = Double(min(max(0, v.location.x), width) / max(1, width))
                    var t = trim
                    if which == .start { t.setStart(t.time(atFraction: f)) } else { t.setEnd(t.time(atFraction: f)) }
                    trim = t
                }
                .onEnded { _ in onCommit() })
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .accessibilityHidden(true)
    }
}

// MARK: Player, Teilen-Anker, Bild-Cache

struct ClipPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.player = player
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}

@MainActor
final class ClipShareAnchor {
    weak var view: NSView?
}

struct ClipShareAnchorView: NSViewRepresentable {
    let anchor: ClipShareAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { anchor.view = v }
}

/// Poster und Filmstreifen je Clip (Speicher, nicht Platte). Renders laden vorab mit `loadFrames`.
/// Speicher begrenzt (D-022): `NSCache` mit Byte-Budget nach RAM (8-GB-Mac 48 MiB, `DeviceBudget`) und echten Kosten
/// je Bild (Breite × Höhe × 4). Bei Speicherdruck oder über dem Budget fliegen alte Bilder raus und werden neu geladen.
@MainActor
final class ClipFrameCache {
    static let shared = ClipFrameCache()

    /// Klassen-Hülle für den Filmstreifen (NSCache speichert nur Objekte)
    final class Strip { let images: [NSImage]; init(_ images: [NSImage]) { self.images = images } }

    private let posters = NSCache<NSUUID, NSImage>()
    private let strips = NSCache<NSString, Strip>()
    let costLimit: Int
    let countLimit: Int

    init(budget: DeviceBudget = .current) {
        // ein Budget für beide: Poster bekommen ein Viertel, Filmstreifen den Rest
        costLimit = budget.frameCacheCostLimit
        countLimit = budget.frameCacheCountLimit
        posters.totalCostLimit = costLimit / 4
        posters.countLimit = countLimit
        strips.totalCostLimit = costLimit - costLimit / 4
        strips.countLimit = countLimit
        posters.name = "tell.clips.posters"
        strips.name = "tell.clips.strips"
    }

    var posterCostLimit: Int { posters.totalCostLimit }
    var stripCostLimit: Int { strips.totalCostLimit }

    private func key(_ clip: ClipPackage) -> NSString { "\(clip.id.uuidString)-\(clip.manifest.duration)" as NSString }

    /// Bytes eines entpackten Bildes: größte Bitmap-Darstellung, sonst Punktgröße
    static func cost(_ image: NSImage) -> Int {
        let px = image.representations.map { ($0.pixelsWide, $0.pixelsHigh) }.max { $0.0 * $0.1 < $1.0 * $1.1 }
        let w = px.map(\.0).flatMap { $0 > 0 ? $0 : nil } ?? Int(image.size.width)
        let h = px.map(\.1).flatMap { $0 > 0 ? $0 : nil } ?? Int(image.size.height)
        return DeviceBudget.imageCost(width: w, height: h)
    }

    func poster(for clip: ClipPackage) -> NSImage? {
        if let p = posters.object(forKey: clip.id as NSUUID) { return p }
        guard let img = NSImage(contentsOf: clip.thumbnailURL) else { return nil }
        store(poster: img, for: clip.id)
        return img
    }

    func store(poster img: NSImage, for id: UUID) { posters.setObject(img, forKey: id as NSUUID, cost: Self.cost(img)) }

    func invalidatePoster(_ clip: ClipPackage) { posters.removeObject(forKey: clip.id as NSUUID) }

    func frames(for clip: ClipPackage) -> [NSImage]? { strips.object(forKey: key(clip))?.images }

    func store(frames: [NSImage], key: String) {
        guard !frames.isEmpty else { return }
        strips.setObject(Strip(frames), forKey: key as NSString, cost: frames.reduce(0) { $0 + Self.cost($1) })
    }

    func cachedFrames(key: String) -> [NSImage]? { strips.object(forKey: key as NSString)?.images }

    func loadFrames(for clip: ClipPackage) async -> [NSImage] {
        if let s = strips.object(forKey: key(clip)) { return s.images }
        let n = DS.Clip.stripFrames
        let d = clip.manifest.duration
        var out: [NSImage] = []
        for i in 0..<n {
            let t = d * (Double(i) + 0.5) / Double(n)
            if let cg = await ClipExporter.thumbnail(of: clip.videoURL, at: t, maxWidth: 160) {
                out.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            }
        }
        store(frames: out, key: key(clip) as String)
        return out
    }

    func removeAll() { posters.removeAllObjects(); strips.removeAllObjects() }
}

// MARK: An Coding-Agent (D-011)

/// Brücke zum zuletzt aktiven Coding-Agent (AppController setzt die Lieferanten). Zustellung genau wie beim App-Shot:
/// App nach vorn, ein ⌘V; die Zwischenablage ist vorher schon mit Bild und Text gefüllt und bleibt so.
@MainActor
enum ClipAgentBridge {
    /// Ziel: laufender Coding-Agent mit sichtbarem Fenster, sonst nil
    static var lastAgent: () -> String? = { nil }
    /// Einstellung „App-Shot auch in den zuletzt aktiven Coding-Agent“
    static var enabled: () -> Bool = { false }
    static var deliverImpl: (String?, String, Data?, Int) async -> CodingAgentDelivery.Outcome = {
        await CodingAgentDelivery.deliver(to: $0, text: $1, pngData: $2, clipboardCount: $3)
    }

    /// nil = nicht zugestellt (aus, gesperrtes Profil); Zwischenablage bleibt in jedem Fall gefüllt
    static func deliver(policy: ClipSharePolicy, text: String, pngData: Data?, clipboardCount: Int) async -> CodingAgentDelivery.Outcome? {
        guard policy.allows(.agentComposer), enabled() else { return nil }
        return await deliverImpl(lastAgent(), text, pngData, clipboardCount)
    }

    static func status(_ outcome: CodingAgentDelivery.Outcome?, moment: ClipMoment) -> String {
        let what = "Bild bei \(ClipManifest.durationText(moment.time))\(moment.quote == nil ? "" : " und Zitat")"
        switch outcome {
        case .pasted(let name): return "\(what) in \(name) eingefügt, auch in der Zwischenablage."
        case .notFrontmost(let name): return "\(name) kam nicht nach vorn. \(what) liegen in der Zwischenablage, ⌘V fügt ein."
        case .clipboardOnly(let name): return "\(what) in der Zwischenablage. ⌘V in \(name) fügt beides ein."
        case .clipboardChanged: return "Zwischenablage geändert. \(what) nicht eingefügt."
        case .textOnly(let name): return "Nur Text in \(name) eingefügt. Das Bild liegt in der Zwischenablage, ⌘V fügt ein."
        case .noAgent, nil: return "\(what) in der Zwischenablage. ⌘V im Coding-Agent fügt beides ein."
        }
    }
}
