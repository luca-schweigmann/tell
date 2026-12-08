import AppKit
import SwiftUI
import TellClips
import TellCore

// MARK: - Foto | Video in der App-Shot-Pille (1 kompaktes Medien-Element, 0 Vermilion)

/// Kompakte Medien-Kapsel in der App-Shot-Pille (zusammen mit Apfel, Ziel-Chip und Waveform = max. 4 Elemente):
/// Links schaltet das Bildschirmfoto um (Taste S, zeigt Warnorange bei fehlender Freigabe), rechts wechselt in Tell Clips (Taste V).
struct ClipMediaSwitch: View {
    var armed = true
    var permissionMissing = false
    var video = false
    var onPhoto: () -> Void = {}
    var onVideo: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            photoSegment
            videoSegment
        }
        .padding(DS.Clip.tight / 2)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Aufnahmeart")
    }

    private var photoSegment: some View {
        Button(action: onPhoto) {
            HStack(spacing: DS.Clip.tight - 1) {
                Image(systemName: permissionMissing ? "exclamationmark.circle.fill" : (armed ? "camera.fill" : "camera"))
                    .font(DS.Clip.smallGlyph)
                    .foregroundStyle(permissionMissing ? DS.warning : (armed ? Color.white : Color.white.opacity(0.45)))
                Text("Foto")
                    .font(DS.Clip.switchLabel)
                    .foregroundStyle(!video && armed ? Color.white : Color.white.opacity(0.55))
            }
            .padding(.horizontal, DS.Clip.rowHorizontal - 1)
            .frame(height: 18)
            .background(Capsule().fill(!video ? Color.white.opacity(armed ? 0.20 : 0.08) : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(permissionMissing ? "Bildschirmaufnahme nicht erlaubt, Text geht ohne Bild" : "S oder Klick: Bildschirmfoto an/aus")
        .accessibilityLabel(armed ? "Foto an" : "Foto aus")
        .accessibilityAddTraits(!video ? .isSelected : [])
    }

    private var videoSegment: some View {
        Button(action: onVideo) {
            Text("Video")
                .font(DS.Clip.switchLabel)
                .foregroundStyle(video ? Color.white : Color.white.opacity(0.55))
                .padding(.horizontal, DS.Clip.rowHorizontal - 1)
                .frame(height: 18)
                .background(Capsule().fill(video ? Color.white.opacity(0.20) : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("V oder Klick: Clip mit Bildschirm, Kamera und Ton aufnehmen")
        .accessibilityAddTraits(video ? .isSelected : [])
    }
}

// MARK: - Obsidian-Fläche für schwebende Clip-Bedienung

/// Gleiche Materialsprache wie die Pille: Vibrancy, Obsidian-Verlauf, Specular-Rand, zweistufiger Schatten
struct ClipPanelChrome: ViewModifier {
    var vibrancy = true
    var radius: CGFloat = DS.Clip.setupBarRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    if vibrancy { HUDMaterial() }
                    Rectangle().fill(DS.pillGlass)
                }
                .clipShape(shape)
            }
            .overlay(shape.strokeBorder(DS.pillRim, lineWidth: DS.pillRimWidth))
            .overlay(shape.inset(by: -0.5).strokeBorder(DS.pillHairline, lineWidth: 0.5))
            .compositingGroup()
            .shadow(color: DS.pillContactShadow, radius: 1, y: 0.5)
            .shadow(color: DS.pillShadow, radius: 18, y: 8)
            .environment(\.colorScheme, .dark)
    }
}

/// Segmentierte Auswahl auf Obsidian (Größe, Form)
struct ClipSegmented<Value: Hashable>: View {
    var options: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(DS.Clip.tileLabel)
                        .foregroundStyle(selection == option.value ? Color.white : Color.white.opacity(0.6))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, DS.Clip.gap - 1)
                        .frame(minWidth: 44)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: DS.Clip.handleRadius + 2, style: .continuous)
                            .fill(selection == option.value ? DS.Clip.tileSelected : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option.value ? .isSelected : [])
            }
        }
        .padding(DS.Clip.tight / 2)
        .background(RoundedRectangle(cornerRadius: DS.Clip.handleRadius + 4, style: .continuous).fill(DS.Clip.tileFill))
    }
}

/// Zeile mit Schalter auf Obsidian: die ganze Zeile ist der Knopf
struct ClipToggleRow: View {
    let title: String
    var detail: String? = nil
    var systemImage: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: DS.Clip.gap + 2) {
                Image(systemName: systemImage)
                    .font(DS.Clip.glyph)
                    .foregroundStyle(isOn ? Color.white : Color.white.opacity(0.45))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: DS.Clip.hair) {
                    Text(title).font(DS.Clip.label).foregroundStyle(Color.white.opacity(0.92))
                    if let detail { Text(detail).font(DS.Clip.caption).foregroundStyle(Color.white.opacity(0.5)).lineLimit(1) }
                }
                Spacer(minLength: DS.Clip.gap)
                TellSwitch(isOn: isOn)
            }
            .padding(.vertical, DS.Clip.tight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "an" : "aus")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Kompakte 1-Zeilen-Clip-Leiste (U4, CleanShot-X-Speed)

struct ClipSetupActions {
    var start: () -> Void = {}
    var cancel: () -> Void = {}
    var pickRegion: () -> Void = {}
    var openScreenSettings: () -> Void = {}
    var layoutChanged: () -> Void = {}
}

/// Vor der Aufnahme: eine ruhige 1-Zeilen-Leiste (Quelle, Kamera, Ton, Schloss, Starten).
/// Gemerkte Optionen vom letzten Clip sind sofort startklar (⏎). Details klappen nur bei Bedarf auf.
/// Vermilion-Disziplin (DESIGN.md §2): Start-Knopf nutzt ruhiges Platin-Primär, nie Signal Vermilion.
struct ClipSetupView: View {
    @ObservedObject var options: ClipOptions
    var micName: String = "Mikrofon"
    var actions = ClipSetupActions()
    var vibrancy = true
    @State private var showDetails: Bool

    init(options: ClipOptions, micName: String = "Mikrofon", actions: ClipSetupActions = ClipSetupActions(),
         vibrancy: Bool = true, expandedDetails: Bool = false) {
        self.options = options
        self.micName = micName
        self.actions = actions
        self.vibrancy = vibrancy
        _showDetails = State(initialValue: expandedDetails)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            primaryBar
            if showDetails {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: DS.Clip.hair)
                detailsPanel
                    .transition(.opacity)
            }
        }
        .fixedSize(horizontal: !showDetails, vertical: true)
        .frame(width: showDetails ? DS.Clip.setupDetailsWidth : nil)
        .modifier(ClipPanelChrome(vibrancy: vibrancy, radius: showDetails ? DS.Clip.panelRadius : DS.Clip.setupBarHeight / 2))
        .onChange(of: showDetails) { _, _ in actions.layoutChanged() }
    }

    // MARK: Hauptzeile (1 Zeile, 44 pt)

    private var primaryBar: some View {
        HStack(spacing: DS.Clip.gap) {
            sourceControl
            divider
            quickToggles
            privacyControl
            detailsToggle
            if showDetails { Spacer(minLength: 0) }
            divider
            startButton
            closeButton
        }
        .padding(.horizontal, DS.Clip.section)
        .frame(height: DS.Clip.setupBarHeight)
    }

    @ViewBuilder private var sourceControl: some View {
        if !options.screenPermission && options.kind != .camera {
            Button(action: actions.openScreenSettings) {
                HStack(spacing: DS.Clip.tight) {
                    Image(systemName: "exclamationmark.circle.fill").font(DS.Clip.smallGlyph)
                    Text("Freigabe").font(DS.Clip.label)
                }
                .foregroundStyle(DS.warning)
                .padding(.horizontal, DS.Clip.rowHorizontal)
                .frame(height: DS.Clip.iconButtonSize)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous).fill(DS.warning.opacity(0.16)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Bildschirmaufnahme in den Systemeinstellungen erlauben")
        } else {
            Menu {
                Section("Quelle") {
                    ForEach(ClipSource.Kind.allCases) { kind in
                        Toggle(kind.title, isOn: Binding(get: { options.kind == kind }, set: { on in
                            guard on else { return }
                            withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { options.kind = kind }
                            if kind == .region, options.region == nil { actions.pickRegion() }
                        }))
                    }
                }
                if options.kind == .display, !options.displays.isEmpty {
                    Divider()
                    Section("Display") {
                        ForEach(options.displays) { d in
                            Toggle(displayLabel(d), isOn: Binding(get: { options.displayID == d.id }, set: { if $0 { options.displayID = d.id } }))
                        }
                    }
                } else if options.kind == .window, !options.windows.isEmpty {
                    Divider()
                    Section("Fenster") {
                        ForEach(options.windows.prefix(12)) { w in
                            Toggle(w.label, isOn: Binding(get: { options.windowID == w.id }, set: { if $0 { options.windowID = w.id } }))
                        }
                    }
                } else if options.kind == .region {
                    Divider()
                    Button(options.region == nil ? "Bereich aufziehen …" : "Bereich neu wählen …") { actions.pickRegion() }
                }
            } label: {
                HStack(spacing: DS.Clip.tight + 1) {
                    Image(systemName: options.kind.systemImage).font(DS.Clip.glyph)
                    Text(sourceShortLabel).font(DS.Clip.label).lineLimit(1)
                    Image(systemName: "chevron.down").font(DS.Clip.smallGlyph).foregroundStyle(Color.white.opacity(0.55))
                }
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, DS.Clip.rowHorizontal)
                .frame(height: DS.Clip.iconButtonSize)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous).fill(DS.Clip.tileFill))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(sourceTooltip)
            .accessibilityLabel("Quelle: \(sourceShortLabel)")
        }
    }

    private var sourceShortLabel: String {
        switch options.kind {
        case .display: options.selectedDisplay?.name ?? "Display"
        case .window: options.selectedWindow?.appName ?? "Fenster"
        case .region: options.region.map { "\(Int($0.width))×\(Int($0.height))" } ?? "Bereich"
        case .camera: "Kamera"
        }
    }

    private var sourceTooltip: String {
        switch options.kind {
        case .display: options.selectedDisplay.map(displayLabel) ?? "Display wählen"
        case .window: options.selectedWindow?.label ?? "Fenster wählen"
        case .region: options.region.map { "Bereich \(Int($0.width)) × \(Int($0.height)) pt" } ?? "Bereich aufziehen"
        case .camera: "Nur Kamera im ganzen Bild"
        }
    }

    private var quickToggles: some View {
        HStack(spacing: DS.Clip.tight) {
            iconToggle(symbol: (options.camera || options.kind == .camera) ? "video.fill" : "video.slash",
                       active: options.camera || options.kind == .camera,
                       label: "Kamera",
                       help: options.kind == .camera ? "Nur-Kamera-Aufnahme" : "Kamera-Bubble an oder aus") {
                if options.kind != .camera { options.camera.toggle() }
            }
            .disabled(options.kind == .camera)
            iconToggle(symbol: options.microphone ? "mic.fill" : "mic.slash",
                       active: options.microphone,
                       label: "Mikrofon",
                       help: "Mikrofon: \(micName)") {
                options.microphone.toggle()
            }
            iconToggle(symbol: options.systemAudio && options.kind != .camera ? "speaker.wave.2.fill" : "speaker.slash",
                       active: options.systemAudio && options.kind != .camera,
                       label: "Systemton",
                       help: "Ton der Apps, ohne Tell selbst") {
                options.systemAudio.toggle()
            }
            .disabled(options.kind == .camera)
            .opacity(options.kind == .camera ? 0.35 : 1)
        }
    }

    private var privacyControl: some View {
        let locked = options.profile.isLocalOnly
        return Menu {
            Section("Datenschutz") {
                ForEach(MeetingPrivacyProfile.publicCases(including: options.profile), id: \.self) { p in
                    Toggle(p.unifiedTitle, isOn: Binding(get: { options.profile.publicNormalized == p }, set: { if $0 { options.profile = p } }))
                }
            }
        } label: {
            HStack(spacing: DS.Clip.tight) {
                Image(systemName: locked ? "lock.fill" : "lock.open")
                    .font(DS.Clip.smallGlyph)
                    .foregroundStyle(locked ? DS.markIvory : Color.white.opacity(0.6))
                Text(options.profile.compactBadgeTitle)
                    .font(DS.Clip.tileLabel)
                    .foregroundStyle(locked ? Color.white : Color.white.opacity(0.8))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(DS.Clip.smallGlyph)
                    .foregroundStyle(Color.white.opacity(0.45))
            }
            .padding(.horizontal, DS.Clip.rowHorizontal)
            .frame(height: DS.Clip.iconButtonSize)
            .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous)
                .fill(locked ? DS.Clip.tileSelected : DS.Clip.tileFill))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(options.profile.lockSummary)
        .accessibilityLabel("Datenschutz \(options.profile.unifiedTitle)")
    }

    private var detailsToggle: some View {
        iconToggle(symbol: "slider.horizontal.3", active: showDetails, label: "Details",
                   help: showDetails ? "Details ausblenden" : "Kamera-Stil, Auto-Zoom und Ziel anpassen") {
            withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { showDetails.toggle() }
        }
    }

    /// Ruhiger Primär-Knopf (Platin auf Obsidian, 0 Signal Vermilion – DESIGN.md §2)
    private var startButton: some View {
        Button(action: actions.start) {
            HStack(spacing: DS.Clip.tight + 1) {
                Text("Starten").font(DS.Clip.label.weight(.semibold))
                Text("⏎").font(DS.Clip.caption.weight(.semibold)).opacity(0.65)
            }
            .foregroundStyle(DS.Clip.primaryInk)
            .padding(.horizontal, DS.Clip.section)
            .frame(height: DS.Clip.iconButtonSize)
            .background(Capsule().fill(DS.Clip.primaryFill))
            .overlay(Capsule().strokeBorder(DS.Clip.primaryRim, lineWidth: DS.pillRimWidth))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .keyboardShortcut(.defaultAction)
        .disabled(!options.canStart)
        .opacity(options.canStart ? 1 : 0.40)
        .help("Clip starten (⏎)")
        .accessibilityLabel("Aufnahme starten")
    }

    private var closeButton: some View {
        Button(action: actions.cancel) {
            Image(systemName: "xmark")
                .font(DS.Clip.smallGlyph)
                .foregroundStyle(Color.white.opacity(0.72))
                .frame(width: DS.Clip.iconButtonSize, height: DS.Clip.iconButtonSize)
                .background(Color.white.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Schließen (Esc)")
        .accessibilityLabel("Schließen")
    }

    // MARK: Aufklappbare Details (nur auf Klick)

    private var detailsPanel: some View {
        VStack(alignment: .leading, spacing: DS.Clip.gap) {
            sourceDetailRow
            if options.camera && options.kind != .camera {
                HStack(spacing: DS.Clip.gap) {
                    Text("Kamera-Bubble").font(DS.Clip.caption).foregroundStyle(Color.white.opacity(0.65))
                    Spacer(minLength: DS.Clip.gap)
                    ClipSegmented(options: CameraBoxLayout.Size.allCases.map { ($0, $0.title) }, selection: $options.cameraSize)
                    ClipSegmented(options: CameraBoxLayout.Shape.allCases.map { ($0, $0.title) }, selection: $options.cameraShape)
                }
            }
            if options.kind != .camera {
                ClipToggleRow(title: "Auto-Zoom auf Klicks", detail: "weiche Kamerafahrt beim Teilen",
                              systemImage: "plus.magnifyingglass", isOn: $options.autoZoom)
            }
            HStack(spacing: DS.Clip.tight) {
                Image(systemName: options.profile.isLocalOnly ? "lock.fill" : "lock.open")
                    .font(DS.Clip.smallGlyph)
                    .foregroundStyle(options.profile.isLocalOnly ? DS.markIvory : Color.white.opacity(0.45))
                Text(options.summary)
                    .font(DS.Clip.caption)
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, DS.Clip.panelPadding)
        .padding(.vertical, DS.Clip.section)
    }

    @ViewBuilder private var sourceDetailRow: some View {
        switch options.kind {
        case .display:
            detailMenu(title: options.selectedDisplay.map { displayLabel($0) } ?? "Kein Display") {
                ForEach(options.displays) { d in Button(displayLabel(d)) { options.displayID = d.id } }
            }
        case .window:
            detailMenu(title: options.selectedWindow?.label ?? "Kein Fenster offen") {
                ForEach(options.windows) { w in Button(w.label) { options.windowID = w.id } }
            }
        case .region:
            Button(action: actions.pickRegion) {
                detailLabel(options.region.map { "\(Int($0.width)) × \(Int($0.height)) pt, neu wählen" } ?? "Bereich aufziehen",
                            systemImage: "crop")
            }
            .buttonStyle(.plain)
        case .camera:
            detailLabel("Nur du, im ganzen Bild", systemImage: "person.fill")
        }
    }

    private func displayLabel(_ d: ClipOptions.DisplayOption) -> String {
        "\(d.name), \(Int(d.frame.width * d.scale)) × \(Int(d.frame.height * d.scale))"
    }

    private func detailLabel(_ text: String, systemImage: String) -> some View {
        HStack(spacing: DS.Clip.gap - 2) {
            Image(systemName: systemImage).font(DS.Clip.smallGlyph)
            Text(text).font(DS.Clip.caption).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.white.opacity(0.78))
        .padding(.horizontal, DS.Clip.rowHorizontal + 2)
        .frame(height: DS.Clip.iconButtonSize - 2)
        .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous).fill(DS.Clip.tileFill))
        .contentShape(Rectangle())
    }

    private func detailMenu<C: View>(title: String, @ViewBuilder content: () -> C) -> some View {
        Menu {
            content()
        } label: {
            detailLabel(title, systemImage: "chevron.up.chevron.down")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.14)).frame(width: DS.Clip.hair, height: DS.Clip.dividerHeight)
    }

    private func iconToggle(symbol: String, active: Bool, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(DS.Clip.glyph)
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.42))
                .frame(width: DS.Clip.iconButtonSize, height: DS.Clip.iconButtonSize)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous)
                    .fill(active ? DS.Clip.tileSelected : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(active ? "an" : "aus")
    }

    /// Einheitlicher Profiltitel (U5, kein Generation AI im öffentlichen UI)
    static func profileTitle(_ p: MeetingPrivacyProfile) -> String { p.unifiedTitle }
}

// MARK: - Aufnahme-Leiste (bleibt aus dem Video)

struct ClipControlActions {
    var stop: () -> Void = {}
    var discard: () -> Void = {}
    var toggleDraw: () -> Void = {}
    var toggleCameraFullscreen: () -> Void = {}
    var cycleCameraSize: () -> Void = {}
    var toggleCameraShape: () -> Void = {}
}

/// Während der Aufnahme: Apfel (einziges Vermilion = aktives Audio), Zeit, Stift, Kamera, Fertig (Platin), ×.
/// Nichts davon landet im Clip.
struct ClipControlBar: View {
    var elapsed: TimeInterval
    var drawing: Bool
    var hasCamera: Bool
    var cameraFullscreen: Bool
    var cameraSize: CameraBoxLayout.Size
    var cameraShape: CameraBoxLayout.Shape
    var cameraOnly = false
    var level: Float = 0.4
    var actions = ClipControlActions()
    var vibrancy = true

    var body: some View {
        HStack(spacing: DS.Clip.gap) {
            TellStateMark(state: .listening, level: level, size: 16)
            Text(HUDPill.timer(elapsed))
                .font(DS.Clip.timer)
                .foregroundStyle(Color.white.opacity(0.9))
                .contentTransition(.numericText())
                .frame(minWidth: 34, alignment: .leading)
            divider
            barButton(drawing ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle", active: drawing,
                      label: drawing ? "Stift aus" : "Stift an", help: "Stift: zeichnen und zeigen, landet im Video")
                { actions.toggleDraw() }
            if hasCamera && !cameraOnly {
                barButton(cameraFullscreen ? "pip.exit" : "pip.enter", active: cameraFullscreen,
                          label: cameraFullscreen ? "Zurück zur Bubble" : "Kamera im Vollbild",
                          help: "Kamera füllt das Bild und gleitet zurück") { actions.toggleCameraFullscreen() }
                barButton(sizeSymbol, active: false, label: "Kamera \(cameraSize.next.title.lowercased())",
                          help: "Größe: klein, mittel, groß") { actions.cycleCameraSize() }
                    .disabled(cameraFullscreen)
                    .opacity(cameraFullscreen ? 0.4 : 1)
                barButton(cameraShape == .circle ? "circle" : "rectangle", active: false,
                          label: cameraShape == .circle ? "Kamera eckig" : "Kamera rund", help: "Form: rund oder abgerundet") {
                    actions.toggleCameraShape()
                }
                .disabled(cameraFullscreen)
                .opacity(cameraFullscreen ? 0.4 : 1)
            }
            divider
            Button(action: actions.stop) {
                HStack(spacing: DS.Clip.tight + 1) {
                    Image(systemName: "stop.fill").font(DS.Clip.smallGlyph)
                    Text("Fertig").font(DS.Clip.label.weight(.semibold))
                }
                .foregroundStyle(DS.Clip.primaryInk)
                .padding(.horizontal, DS.Clip.gap + 2)
                .frame(height: 26)
                .background(Capsule().fill(DS.Clip.primaryFill))
                .overlay(Capsule().strokeBorder(DS.Clip.primaryRim, lineWidth: DS.pillRimWidth))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Aufnahme beenden und im Verlauf sichern")
            .accessibilityLabel("Aufnahme beenden")
            barButton("xmark", active: false, label: "Verwerfen", help: "Aufnahme verwerfen") { actions.discard() }
        }
        .padding(.horizontal, DS.Clip.section)
        .frame(height: DS.Clip.barHeight)
        .background { PillChrome(style: .compact, vibrancy: vibrancy, glow: 0) }
        .modifier(PillDepth(style: .compact, glow: 0))
        .fixedSize()
    }

    private var sizeSymbol: String {
        switch cameraSize {
        case .small: "circle.circle"
        case .medium: "smallcircle.filled.circle"
        case .large: "largecircle.fill.circle"
        }
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.14)).frame(width: DS.Clip.hair, height: DS.Clip.dividerHeight)
    }

    private func barButton(_ symbol: String, active: Bool, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(DS.Clip.glyph)
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.76))
                .frame(width: DS.Clip.iconButtonSize, height: DS.Clip.iconButtonSize)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous)
                    .fill(active ? DS.Clip.tileSelected : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }
}
