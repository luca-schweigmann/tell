import AppKit
import SwiftUI

/// Design-Tokens aus `DESIGN.md` (Quiet Precision). Einzige Stelle für Markenfarben und Bewegung.
enum DS {
    /// Signal Vermilion (#D63A24): ausschließlich Stimme, Aufnahme und Treffer.
    /// Hell #D63A24, dunkel #FF5232 wie auf iOS; weiße Schrift liegt immer auf `vermilionFill` (#D63A24, ≥ 4,6:1).
    static let vermilionLightHex: UInt32 = 0xD63A24
    static let vermilionDarkHex: UInt32 = 0xFF5232
    static let signalVermilionFillHex: UInt32 = 0xD63A24
    static let vermilionNS = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0x52 / 255, blue: 0x32 / 255, alpha: 1)
            : NSColor(srgbRed: 0xD6 / 255, green: 0x3A / 255, blue: 0x24 / 255, alpha: 1)
    }
    static let vermilion = Color(nsColor: vermilionNS)
    static let signalVermilion = vermilion
    static let vermilionFillNS = NSColor(srgbRed: 0xD6 / 255, green: 0x3A / 255, blue: 0x24 / 255, alpha: 1)
    static let vermilionFill = Color(nsColor: vermilionFillNS)
    static let signalVermilionFill = vermilionFill
    /// Helle Akzentspitze auf dunklem Glas (Wellenform, Kamera-Schalter)
    static let vermilionBright = Color(red: 1.0, green: 0x74 / 255, blue: 0x48 / 255)
    /// Elfenbein des Apfel-Zeichens (App-Icon `#F4EFE6`): bereit, Pfeil und Stiel auf Obsidian
    static let markIvory = Color(red: 0xF4 / 255, green: 0xEF / 255, blue: 0xE6 / 255)
    /// App-Kachel Variante A „Vermilion & Obsidian“ (gleich wie das App-Icon): Signal-Vermilion-Lack von links oben
    /// (`#FF5E3A` → `#EA3B1C` → `#A81B0D`), matter Obsidian-Apfel (`#17181E` → `#07080B`), Elfenbein-Pfeil (`#F6F2EA`)
    static let tileLacquer = [Color(red: 1.0, green: 0x5E / 255, blue: 0x3A / 255),
                              Color(red: 0xEA / 255, green: 0x3B / 255, blue: 0x1C / 255),
                              Color(red: 0xA8 / 255, green: 0x1B / 255, blue: 0x0D / 255)]
    static let tileObsidian = [Color(red: 0x17 / 255, green: 0x18 / 255, blue: 0x1E / 255),
                               Color(red: 0x07 / 255, green: 0x08 / 255, blue: 0x0B / 255)]
    static let tileIvory = Color(red: 0xF6 / 255, green: 0xF2 / 255, blue: 0xEA / 255)
    /// Apples Squircle-Radius (Anteil der Kantenlänge) und Tahoe-Specular-Rand der Kachel
    static let tileCornerRatio: CGFloat = 0.2237
    static let tileRim = LinearGradient(colors: [Color.white.opacity(0.42), Color.white.opacity(0.08), Color.white.opacity(0.02)],
                                        startPoint: .top, endPoint: .bottom)
    /// Rewrite Indigo: ausschließlich aktiver Umschreib-Modus
    static let rewriteIndigo = Color(red: 0xB6 / 255, green: 0xAB / 255, blue: 1.0)
    /// Rewrite-Indigo für Text auf Glas: hell dunkles Indigo (#4B3BD9), dunkel weiches Indigo (#B6ABFF)
    static let rewriteIndigoTextNS = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0xB6 / 255, green: 0xAB / 255, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0x4B / 255, green: 0x3B / 255, blue: 0xD9 / 255, alpha: 1)
    }
    static let rewriteIndigoText = Color(nsColor: rewriteIndigoTextNS)
    /// T3-Ziel-Chip („Direkt an T3“): gleiches Indigo, 20 % Fläche, nur in der T3-Pille
    static let t3Indigo = Color(red: 0x84 / 255, green: 0x74 / 255, blue: 1.0)
    static let t3ChipOpacity: Double = 0.20
    /// T3-Bestätigung bleibt kurz stehen
    static let t3SentHold: TimeInterval = 0.9
    static let success = Color(nsColor: .systemGreen)
    static let failure = Color(nsColor: .systemRed)
    static let warning = adaptive(light: NSColor(srgbRed: 0.60, green: 0.26, blue: 0, alpha: 1),
                                  dark: NSColor(srgbRed: 1, green: 0.66, blue: 0.25, alpha: 1))
    /// Sekundärtext auch auf der ausgewählten Zeile, Zeitmarken auch im nativen Notizfeld.
    static let detailNS = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.74, green: 0.74, blue: 0.77, alpha: 1)
            : NSColor(srgbRed: 0.35, green: 0.35, blue: 0.38, alpha: 1)
    }
    static let detail = Color(nsColor: detailNS)
    /// Grüner Text auf grün getönter Fläche: hell dunkler (Kontrast ≥ 4,5:1), dunkel das Systemgrün
    static let successText = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .systemGreen : NSColor(srgbRed: 0.07, green: 0.45, blue: 0.20, alpha: 1)
    })

    /// Floating Pill 3.3 „Sculpted Obsidian“: vertikales Obsidian-Glas #1B1D24 → #0B0C10 @ 90 % über `.hudWindow`,
    /// Top-lit Specular-Rand (white 24 % → 7 %, 0,75 pt) + äußere Haarlinie (black 50 %) + zweistufiger Schatten.
    static let pillTop = Color(red: 0x1B / 255, green: 0x1D / 255, blue: 0x24 / 255)
    static let pillBottom = Color(red: 0x0B / 255, green: 0x0C / 255, blue: 0x10 / 255)
    static let pillOpacity: Double = 0.90
    static let pillGlass = LinearGradient(colors: [pillTop.opacity(pillOpacity), pillBottom.opacity(pillOpacity)],
                                          startPoint: .top, endPoint: .bottom)
    static let pillRim = LinearGradient(colors: [Color.white.opacity(0.24), Color.white.opacity(0.07)],
                                        startPoint: .top, endPoint: .bottom)
    static let pillRimWidth: CGFloat = 0.75
    static let pillHairline = Color.black.opacity(0.50)
    /// Kontaktschatten (scharf, nah) + Umgebungsschatten (weich): Kontrast auf Weiß und auf Schwarz
    static let pillContactShadow = Color.black.opacity(0.30)
    static let pillShadow = Color.black.opacity(0.30)
    /// Platin-Balken der Waveform (#FFFFFF → #D4D8E1)
    static let platinum = LinearGradient(colors: [.white, Color(red: 0xD4 / 255, green: 0xD8 / 255, blue: 0xE1 / 255)],
                                         startPoint: .top, endPoint: .bottom)
    static let pillHeight: CGFloat = 32
    static let pillPadding: CGFloat = 11
    static let pillPromptInset: CGFloat = 12
    static let pillSpacing: CGFloat = 8
    static let pillFont = Typo.pillLabel

    static let pillInk = Color(white: 0.09)
    static let meterGap: CGFloat = 7
    static let aboutTop: CGFloat = 32
    static let aboutBottom: CGFloat = 24
    static let aboutGap: CGFloat = 8

    enum History {
        static let inset: CGFloat = 8
        static let rowGap: CGFloat = 10
        static let bannerBottom: CGFloat = 12
        static let dayBottom: CGFloat = 5
        static let listTop: CGFloat = 2
        static let listBottom: CGFloat = 24
        static let iconTop: CGFloat = 1
        static let waveformCornerRadius: CGFloat = 1
        static let editorInset: CGFloat = 26
        static func initial(_ size: CGFloat) -> Font { .system(size: size * 0.58, weight: .semibold) }
        static func waveform(_ size: CGFloat) -> Font { .system(size: size * 0.54, weight: .medium) }
    }

    #if DEBUG
    enum GlassSample {
        static let neutral = Color(white: 0.5)
        static let dark = Color(white: 0.10)
        static let light = Color(white: 0.96)
        static let columnGap: CGFloat = 32
        static let rowGap: CGFloat = 17
    }
    #endif

    enum Motion {
        static let confirmationReturn = Animation.easeOut(duration: 0.1)
        /// Kurzer Treffer-Abschluss: Text erscheint sofort (0 ms), der Treffer bestätigt in 150 ms.
        static let hitDuration: TimeInterval = 0.15
        static let hit = Animation.easeOut(duration: hitDuration)
        /// Snap-Andocken, Klicks in den Einstellungen
        static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.92)
        /// Federwerte als Zahlen: Animationen, Varianten-Render und Selftest lesen dieselbe Quelle.
        /// UI-Zustandswechsel bleiben unter 300 ms.
        static let gentleSpring = (response: 0.25, damping: 0.95)
        static let pillInSpring = (response: 0.24, damping: 0.86)
        static let pillMorphSpring = (response: 0.24, damping: 0.90)
        /// Dauer des Ausblendens (s)
        static let pillOutDuration: Double = 0.16
        /// ruhige Übergänge im Fenster
        static let gentle = Animation.spring(response: gentleSpring.response, dampingFraction: gentleSpring.damping)
        /// Pille erscheint (Dynamic-Island-artig aus der Ankerkante): knackig, setzt sich sauber
        static let pillIn = Animation.spring(response: pillInSpring.response, dampingFraction: pillInSpring.damping)
        /// Pille verschwindet: entschieden und sauber, kein Nachschwingen
        static let pillOut = Animation.easeOut(duration: pillOutDuration)
        /// Zustandswechsel der Pille (Aufnahme → Text → Eingefügt): Breite und Inhalt morphen
        static let pillMorph = Animation.spring(response: pillMorphSpring.response, dampingFraction: pillMorphSpring.damping)
        /// Weicher, langsamer Schalterweg (Vorführ-Schalter im Onboarding)
        static let settle = Animation.spring(response: 0.45, dampingFraction: 0.9)
        /// Reduced Motion: nur kurzes Überblenden
        static let fade = Animation.easeOut(duration: 0.12)
        /// Ausblenden aus der Ankerkante: Versatz, Skalierung (x, y) und Unschärfe im verborgenen Zustand.
        /// Eng ab 0,95 (nie gestaucht, nie von 0), damit die Pille greifbar wirkt.
        static let pillHiddenOffset: CGFloat = 8
        static let pillHiddenScale = CGSize(width: 0.95, height: 0.95)
        static let pillHiddenBlur: CGFloat = 2.5
        /// Obergrenze fürs Andocken nach Ziehen / Bildschirmwechsel (s)
        static let dockMaxDuration: Double = 0.28
        /// Wurf beim Loslassen: so weit (s) wird die Ziehgeschwindigkeit nach vorn projiziert
        static let flickLookahead: Double = 0.08
        /// SwiftUI-Animation, die Reduced Motion respektiert (nil = sofort)
        static func respecting(_ a: Animation) -> Animation? { DS.reducedMotion ? nil : a }
    }

    /// Systemeinstellung „Bewegung reduzieren“
    static var reducedMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// Menüleisten-Symbol „Tell“: Apfel mit Pfeil durch (Wilhelm Tell), 18×18 pt, Geometrie in `TellMark`.
/// T1: Ruhe = Umriss als Template (kalt, passt sich hell/dunkel an). Aufnahme: Apfel in Signal Vermilion, Pfeil in Label-Farbe.
enum MenuBarIcon {
    static func image(recording: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            if recording {
                TellMark.draw(in: ctx, unit: 1, ink: NSColor.labelColor.cgColor, apple: DS.vermilionNS.cgColor)
            } else {
                TellMark.drawOutline(in: ctx, unit: 1, ink: NSColor.black.cgColor)
            }
            return true
        }
        img.isTemplate = !recording
        img.accessibilityDescription = recording ? "Tell: Aufnahme läuft" : "Tell"
        return img
    }
}

// MARK: - Fenster-Handwerk (Hauptfenster, Onboarding): Flächen, Karten, Zeilen, Knöpfe

extension DS {
    /// Farbe, die hell und dunkel getrennt festlegt (folgt der Fenster-Darstellung, auch offscreen)
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    /// Fenstergrund: kühles helles Neutral / tiefes Anthrazit
    static let canvas = adaptive(light: NSColor(srgbRed: 0.953, green: 0.953, blue: 0.961, alpha: 1),
                                 dark: NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1))
    /// Karte: klares Weiß / leicht angehobene dunkle Fläche
    static let card = adaptive(light: .white, dark: NSColor(white: 1, alpha: 0.045))
    /// 1-px-Haarlinie um Karten (dunkel: oben heller, wie von oben beleuchtet, s. `TellCard`)
    static let hairline = adaptive(light: NSColor(white: 0, alpha: 0.075), dark: NSColor(white: 1, alpha: 0.08))
    /// Trennlinie zwischen Zeilen einer Karte
    static let rowSeparator = adaptive(light: NSColor(white: 0, alpha: 0.065), dark: NSColor(white: 1, alpha: 0.065))
    /// Hover über einer klickbaren Zeile
    static let rowHover = adaptive(light: NSColor(white: 0, alpha: 0.035), dark: NSColor(white: 1, alpha: 0.04))
    /// Sidebar: aktive Auswahl und Hover
    static let sidebarSelection = adaptive(light: NSColor(white: 0, alpha: 0.08), dark: NSColor(white: 1, alpha: 0.10))
    static let sidebarHover = adaptive(light: NSColor(white: 0, alpha: 0.04), dark: NSColor(white: 1, alpha: 0.05))
    /// Schalter aus
    static let switchOff = adaptive(light: NSColor(white: 0.54, alpha: 1), dark: NSColor(white: 0.49, alpha: 1))
    /// eingelassene Fläche (Testfeld, Suchfeld, Icon-Kachel)
    static let inset = adaptive(light: NSColor(white: 0, alpha: 0.035), dark: NSColor(white: 1, alpha: 0.05))

    /// Schwebende Fläche (⌘K-Suche): hell Weiß, dunkel angehobenes Anthrazit, über dem Fenster deckend
    static let popover = adaptive(light: .white, dark: NSColor(srgbRed: 0.165, green: 0.165, blue: 0.176, alpha: 1))
    static let popoverRim = adaptive(light: NSColor(white: 0, alpha: 0.10), dark: NSColor(white: 1, alpha: 0.12))
    /// Schleier unter der Schwebefläche: hell leicht, dunkel kräftiger (sonst verschwindet er im Anthrazit)
    static let scrim = adaptive(light: NSColor(white: 0, alpha: 0.14), dark: NSColor(white: 0, alpha: 0.42))

    static let cardRadius: CGFloat = 12
    static let rowMinHeight: CGFloat = 36
    static let rowInset: CGFloat = 14
    static let sidebarWidth: CGFloat = 200
    static let contentMaxWidth: CGFloat = 640
    static let pageHorizontal: CGFloat = 28
    /// Abstand zwischen Text und Knöpfen in einer Karte, zwischen zwei Knöpfen nebeneinander
    static let cardGap: CGFloat = 16
    static let buttonGap: CGFloat = 14
    /// Zusätzlicher Zeilenabstand für mehrzeiligen Fließtext (13 pt) in Karten und im Verlauf
    static let bodyLineSpacing: CGFloat = 1.5
    /// Abstand zwischen zwei Sätzen, die als eigene Zeilen untereinander stehen
    static let textLineGap: CGFloat = 3
    /// Schriftgröße der ruhigen Zweit-Knöpfe (`TellSecondaryButtonStyle`, leise Text-Aktion daneben)
    static let secondaryButtonFontSize: CGFloat = 12.5

    static let inlineGap: CGFloat = 6
    static let searchInset: CGFloat = 10
    static let searchHeadingGap: CGFloat = 8
    static let searchRowRadius: CGFloat = 7
    /// Mehrzeiliges Textfeld im Verlauf (Korrigieren)
    static let editorInset = EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8)
    static let editorRadius: CGFloat = 6

    enum Typo {
        static let pillLabel = rowSubtitle.weight(.medium)
        static let pillLabelLarge = Font.system(size: 12, weight: .medium)
        static let pillCaption = Font.system(size: 11)
        static let pillMicro = Font.system(size: 10, weight: .medium)
        static let pillCancel = Font.system(size: 8.5, weight: .bold)
        static let pillBadge = Font.system(size: 6.5, weight: .bold)

        static let sidebarBrand = Font.system(size: 14, weight: .semibold)
        static let searchField = Font.system(size: 16)
        static let searchGlyph = Font.system(size: 15, weight: .medium)
        static let smallGlyph = Font.system(size: 12)
        static let footnote = Font.system(size: 10.5)
        static let removeGlyph = Font.system(size: 8, weight: .bold)
        static let pageTitle = Font.system(size: 20, weight: .semibold)
        static let pageSubtitle = Font.system(size: 12.5)
        static let sectionLabel = Font.system(size: 12, weight: .semibold)
        static let rowTitle = Font.system(size: 13)
        static let rowSubtitle = Font.system(size: 11.5)
        /// Tageskopf in Listen (`Heute`, `Gestern`, Datum)
        static let dayHeader = Font.system(size: 12, weight: .semibold)
        /// Diktat-Text in der dichten Verlaufsliste
        static let historyText = Font.system(size: 15)
    }
}

// MARK: - Onboarding (4 Schritte, `OnboardingView`)

extension DS {
    /// Maße, Schrift und Abstände des Onboardings: eine Quelle für Fenster, Renderer und Selftest
    enum Onboard {
        static let size = CGSize(width: 560, height: 560)
        /// Höhe der transparenten Titelleiste: Inhalt beginnt darunter, die Fläche läuft durch
        static let titlebar: CGFloat = 28
        static let column: CGFloat = 440
        static let footerHeight: CGFloat = 62
        /// Echtes App-Icon (`AppIcon.icns`) im Kopf: 94 pt Leinwand, davon ~76 pt Kachel (Apple-Raster 824/1024)
        static let heroIcon: CGFloat = 94

        static let title = Font.system(size: 24, weight: .bold)
        static let titleTracking: CGFloat = -0.4
        static let subtitle = Font.system(size: 13.5)
        static let rowTitle = Font.system(size: 13, weight: .semibold)
        static let rowDetail = Font.system(size: 11.5)
        static let footer = Font.system(size: 12)
        static let field = Font.system(size: 14)
        static let keyGlyph = Font.system(size: 26, weight: .medium)
        static let keyLabel = Font.system(size: 11, weight: .medium)
        static let capText = Font.system(size: 11.5, weight: .medium)
        static let check = Font.system(size: 12, weight: .semibold)
        static let iconGlyph = Font.system(size: 14, weight: .medium)

        static let gapHair: CGFloat = 2
        static let gapXS: CGFloat = 4
        static let gapS: CGFloat = 8
        static let gapM: CGFloat = 12
        static let gapL: CGFloat = 20
        static let gapXL: CGFloat = 28
        static let cardPadding: CGFloat = 16

        static let iconTile: CGFloat = 32
        static let iconRadius: CGFloat = 8
        static let fieldRadius: CGFloat = 9
        static let keyRadius: CGFloat = 11
        static let keySize = CGSize(width: 112, height: 78)
        static let capRadius: CGFloat = 5
        /// Schritt 2: Miniatur der Bedienungshilfen-Liste (echtes Icon 24 pt, Zeile wie in den Systemeinstellungen)
        static let previewIcon: CGFloat = 24
        /// Tell-Symbol in der Mini-Menüleiste (Schritt 4)
        static let menuBarGlyph: CGFloat = 16
        static let previewRow: CGFloat = 46
        /// Schritt 3: „Mauritz-Moment“ (Eingabezeile, schmales Feld „gehört als“)
        static let wordField: CGFloat = 28
        static let wordHeardWidth: CGFloat = 112
        /// Schritt 4: kleineres App-Icon, Zusammenfassung in einer Zeile, vier Fähigkeiten
        static let doneIcon: CGFloat = 52
        static let summaryRow: CGFloat = 52
        static let featureRow: CGFloat = 44
        static let previewHeader: CGFloat = 36
        /// leiser Notfall-Link unter der Miniatur
        static let footnote = Font.system(size: 11)
        static let footnoteRow: CGFloat = 28
        /// Vorführ-Schalter: so lange aus, so lange an (s), dann von vorn
        static let demoOff: Double = 1.4
        static let demoOn: Double = 1.8

        /// Schrittwechsel: ruhiger Versatz + Überblenden (Reduced Motion: nur Überblenden)
        static let stepOffset: CGFloat = 22
        /// Pegelbalken in Schritt 1
        static let meterBars = 52
        static let meterHeight: CGFloat = 30
        static let meterBarWidth: CGFloat = 3
        static let meterBarMin: CGFloat = 4
        /// gewählte Taste: hell Obsidian-Tinte wie der Primär-Knopf, dunkel Platin
        static let keyObsidian = LinearGradient(colors: [DS.pillTop, DS.pillBottom], startPoint: .top, endPoint: .bottom)
        static let keyPlatinum = LinearGradient(colors: [Color(white: 0.98), Color(white: 0.84)], startPoint: .top, endPoint: .bottom)
    }
}

/// Karte: klare Fläche, 12 pt Radius, 1-px-Haarlinie; hell mit Mikroschatten, dunkel mit Specular-Kante oben.
struct TellCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(shape)   // Hover-Flächen der ersten/letzten Zeile folgen den Ecken
            .background {
                shape.fill(DS.card)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.035), radius: 2.5, y: 1)
            }
            .overlay {
                if scheme == .dark {
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.11), .white.opacity(0.05)],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 1)
                } else {
                    shape.strokeBorder(DS.hairline, lineWidth: 1)
                }
            }
    }
}

/// Trennlinie zwischen zwei Zeilen einer Karte (links eingerückt wie in nativen Listen)
struct TellDivider: View {
    var inset: CGFloat = DS.rowInset
    @Environment(\.displayScale) private var scale
    var body: some View {
        // genau 1 Gerätepixel: auf Retina 0,5 pt, auf 1×-Bildschirmen 1 pt (verschwindet nie durchs Runden)
        Rectangle().fill(DS.rowSeparator).frame(height: 1 / max(1, scale)).padding(.leading, inset)
    }
}

/// Abschnitt: ruhige Überschrift über einer Karte (kein Versal-Eyebrow), optional eine Fußzeile.
struct TellSection<Content: View>: View {
    var title: String?
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title).font(DS.Typo.sectionLabel).foregroundStyle(DS.detail).padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            TellCard { content }
            if let footer {
                Text(footer).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
    }
}

struct TellRowLayout: ViewModifier {
    @Environment(\.inSettingsWindow) private var inSettingsWindow

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, inSettingsWindow ? 10 : 7)
            .frame(maxWidth: .infinity, minHeight: inSettingsWindow ? 44 : DS.rowMinHeight, alignment: .leading)
    }
}

/// Zeile in einer Karte: Titel + höchstens eine kurze Unterzeile links, Bedienelement rechts.
struct TellRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = DS.detail
    /// Das Bedienelement trägt den Namen der Zeile schon selbst (Picker, Auslöser): VoiceOver hört dann nur das Element
    /// mit der Unterzeile als Hinweis, nicht erst die Zeile und dann noch einmal denselben Namen.
    var namedControl = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            // Titel und Unterzeile zusammen: getrennt liest VoiceOver sie nach Höhe, also Titel, Knopf, Unterzeile
            TellRowLabel(title: title, subtitle: subtitle, subtitleColor: subtitleColor)
                .accessibilityElement(children: .combine)
                .accessibilityHidden(namedControl)
            Spacer(minLength: 8)
            // Knöpfe behalten ihre volle Breite, der Text links bricht um (nie „Verber…“)
            Group {
                if namedControl, let subtitle { trailing.accessibilityHint(subtitle) } else { trailing }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .modifier(TellRowLayout())
    }
}

extension TellRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, subtitleColor: Color = DS.detail) {
        self.init(title: title, subtitle: subtitle, subtitleColor: subtitleColor) { EmptyView() }
    }
}

struct TellRowLabel: View {
    let title: String
    var subtitle: String?
    var subtitleColor: Color = DS.detail

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.tight) {
            Text(title).font(DS.Typo.rowTitle)
            if let subtitle {
                Text(subtitle).font(DS.Typo.rowSubtitle).foregroundStyle(subtitleColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

/// Schalter im Mac-Stil, selbst gezeichnet: sieht auch offscreen und im inaktiven Fenster eindeutig an/aus aus.
/// Bedient wird über die ganze Zeile (`ToggleRow`), nicht über den Schalter allein.
struct TellSwitch: View {
    var isOn: Bool
    /// Farbe im An-Zustand (Standard Akzent; die Bedienungshilfen-Miniatur nutzt Systemgrün)
    var onColor: Color = .accentColor
    /// Weg des Knopfes (Standard knackig; die Miniatur gleitet ruhig)
    var motion: Animation = DS.Motion.snappy

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(isOn ? onColor : DS.switchOff)
            Capsule()
                .fill(Color.white)
                .frame(width: 16, height: 16)
                .shadow(color: .black.opacity(0.22), radius: 0.6, y: 0.4)
                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                .padding(2)
        }
        .frame(width: 34, height: 20)
        .overlay(Capsule().strokeBorder(Color.black.opacity(isOn ? 0.05 : 0.04), lineWidth: 0.5))
        .animation(DS.Motion.respecting(motion), value: isOn)
        .accessibilityHidden(true)
    }
}

/// Der eine Primär-Knopf je Ansicht: hell Obsidian-Tinte mit weißer Schrift, dunkel Platin mit Obsidian-Schrift,
/// beide mit feiner Specular-Kante, echte Farbe auch offscreen (kein grauer Inaktiv-Zustand).
struct TellPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill = dark
            ? LinearGradient(colors: [Color(white: 0.98), Color(red: 0.84, green: 0.85, blue: 0.88)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color(red: 0.17, green: 0.18, blue: 0.21), DS.pillBottom], startPoint: .top, endPoint: .bottom)
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(dark ? DS.pillBottom : Color.white)
            .padding(.horizontal, 18)
            .frame(minWidth: 96, minHeight: 30)
            .background {
                shape.fill(fill)
                    .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.9 : 0.22), .white.opacity(dark ? 0.2 : 0.05)],
                                                               startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                    .shadow(color: .black.opacity(dark ? 0.45 : 0.20), radius: 0.8, y: 0.5)
                    .shadow(color: .black.opacity(dark ? 0.30 : 0.10), radius: 5, y: 2)
            }
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.86 : 1) : 0.35)
            .scaleEffect(configuration.isPressed && !DS.reducedMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Ruhiger Zweit-Knopf (Erlauben, Später …): helle Fläche mit Haarlinie, dunkel leicht angehoben.
struct TellSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 26
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 12)
            .frame(minHeight: height)
            .background {
                shape.fill(dark ? Color.white.opacity(configuration.isPressed ? 0.16 : 0.10)
                                : Color.white.opacity(configuration.isPressed ? 0.7 : 1))
                    .overlay(shape.strokeBorder(dark ? Color.white.opacity(0.10) : Color.black.opacity(0.12), lineWidth: 0.75))
                    .shadow(color: .black.opacity(dark ? 0.25 : 0.06), radius: 0.6, y: 0.5)
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
    }
}

extension View {
    /// Eingabefeld im Tell-Stil: eingelassene Fläche, 6 pt Radius, Haarlinie, Fokus in Akzentfarbe
    func tellField() -> some View { modifier(TellFieldStyle()) }
}

struct TellFieldStyle: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($focused)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.inset))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(focused ? Color.accentColor.opacity(0.6) : DS.hairline, lineWidth: 1))
    }
}

// MARK: - Clips (D-012): Foto/Video-Schalter, Clip-Aufnahme, Clip im Verlauf

extension DS {
    /// Miniaturen der gemachten Bilder über der App-Shot-Pille
    enum Shots {
        static let minimumWidth: CGFloat = 52
        static let maxChipWidth: CGFloat = 210
        static let stripRadius: CGFloat = 14
        static let tileRadius: CGFloat = 8
        static let gap: CGFloat = 8
        static let badgeSide: CGFloat = 5
        static let badgeTop: CGFloat = 1
        static let badgeMargin: CGFloat = 4
        static let closeFont = Font.system(size: 8, weight: .bold)
    }

    enum Clip {
        /// Abstände: eng in Steuerleisten, ruhig in Karten
        static let hair: CGFloat = 1
        static let tight: CGFloat = 4
        static let gap: CGFloat = 8
        static let section: CGFloat = 12
        static let panelPadding: CGFloat = 14
        static let rowPadding: CGFloat = 6
        static let rowHorizontal: CGFloat = 8
        /// Radien: Kachel, Vorschaubild, Panel, Trim-Griff
        static let tileRadius: CGFloat = 9
        static let thumbRadius: CGFloat = 5
        static let panelRadius: CGFloat = 16
        static let playerRadius: CGFloat = 10
        static let rowRadius: CGFloat = 7
        static let handleRadius: CGFloat = 3
        /// Vorschaubild in der Verlaufszeile (16:9)
        static let thumbSize = CGSize(width: 64, height: 36)
        static let setupWidth: CGFloat = 340
        /// Kompakte 1-Zeilen-Setup-Leiste (U4)
        static let setupBarHeight: CGFloat = 44
        static let setupBarRadius: CGFloat = 14
        static let setupDetailsWidth: CGFloat = 532
        static let tileHeight: CGFloat = 58
        static let trimHeight: CGFloat = 38
        static let handleWidth: CGFloat = 9
        static let barHeight: CGFloat = 40
        static let iconButtonSize: CGFloat = 28
        static let dividerHeight: CGFloat = 18
        /// Ruhiger Primär-Knopf auf Obsidian (Platin statt Signal Vermilion, DESIGN.md §2)
        static let primaryFill = LinearGradient(colors: [Color(white: 0.98), Color(red: 0.84, green: 0.85, blue: 0.88)],
                                                startPoint: .top, endPoint: .bottom)
        static let primaryInk = DS.pillBottom
        static let primaryRim = LinearGradient(colors: [.white.opacity(0.90), .white.opacity(0.20)],
                                               startPoint: .top, endPoint: .bottom)
        /// Neutrale Fläche für den Zeichenmodus auf hellem und dunklem Grund
        static let neutralChipFill = Color.primary.opacity(0.10)
        /// Kompakte Einstellungs-Sheets (Ausgeschlossene Apps, Lokale Etiketten, App-Shot-Optionen)
        static let sheetWidth: CGFloat = 460
        /// Schrift
        static let title = Font.system(size: 13, weight: .semibold)
        static let label = Font.system(size: 12, weight: .medium)
        static let tileLabel = Font.system(size: 11, weight: .medium)
        static let caption = Font.system(size: 11)
        static let timer = Font.system(size: 12.5, weight: .semibold).monospacedDigit()
        static let switchLabel = Font.system(size: 10.5, weight: .semibold)
        static let glyph = Font.system(size: 12, weight: .semibold)
        static let smallGlyph = Font.system(size: 9.5, weight: .semibold)
        static let tileGlyph = Font.system(size: 17, weight: .regular)
        /// Flächen auf Obsidian
        static let tileFill = Color.white.opacity(0.06)
        static let tileSelected = Color.white.opacity(0.16)
        static let tileRim = Color.white.opacity(0.10)
        static let dim = Color.black.opacity(0.42)
        /// Trim-Leiste: ausgewählter Bereich mit Rahmen in Labelfarbe, außerhalb abgedunkelt
        static let trimOutside = Color.black.opacity(0.45)
        static let markerTick = DS.vermilion
        /// Übergang der Kamera-Bubble (Vorschau): dieselbe Feder wie die Pille
        static let bubbleMotion = DS.Motion.pillMorph
        /// Verlauf: Zeile, Detail, Filmstreifen (hell und dunkel)
        static let rowGap: CGFloat = 10
        /// Videoliste: Luft unter dem Tageskopf, über der ersten und unter der letzten Zeile
        static let dayHeaderBottom: CGFloat = 5
        static let listTop: CGFloat = 2
        static let listBottom: CGFloat = 24
        static let detailIndent: CGFloat = 74
        static let playerMaxHeight: CGFloat = 240
        static let stripFrames = 10
        static let tickWidth: CGFloat = 2
        static let tickHeight: CGFloat = 6
        static let playGlyph = Font.system(size: 18, weight: .semibold)
        static let trimRim = Color.primary
        static let trimContour = DS.adaptive(light: .white, dark: .black)
        static let stripFill = Color.primary.opacity(0.06)
        static let clickTick = Color.primary.opacity(0.55)
        /// Share-Link-Zeile: Adresse in Monospace, ruhige Fläche; Fehler in leichtem Orange
        static let linkText = Font.system(size: 11.5, design: .monospaced)
        static let linkFill = Color.primary.opacity(0.05)
        static let warningFill = DS.warning.opacity(0.10)
    }
}

// MARK: - Aufklappzeile und Feedback-Sheet (Einstellungen)

extension DS.Typo {
    /// Pfeil einer Aufklappzeile (dreht sich beim Öffnen)
    static let disclosureChevron = Font.system(size: 10, weight: .semibold)
}

extension DS {
    /// Feedback-Sheet „Problem oder Idee melden“: eine Quelle für Sheet, Renderer und Selftest
    enum Feedback {
        static let width: CGFloat = 480
        static let padding: CGFloat = 20
        /// Abstand zwischen den Blöcken (Kopf, Felder, Diagnose, Knöpfe)
        static let gap: CGFloat = 14
        /// Abstand zwischen zwei Feldern
        static let fieldGap: CGFloat = 8
        /// Beschreibungsfeld: ruhige Höhe für 4 bis 5 Zeilen
        static let detailsHeight: CGFloat = 96
        static let fieldRadius: CGFloat = 6
        /// Innenabstand des Textfelds (TextEditor bringt selbst ~5 pt mit)
        static let editorInset: CGFloat = 4
        static let editorPlaceholderInset: CGFloat = 9
        /// Diagnose-Vorschau: kleine Monospace-Schrift auf eingelassener Fläche
        static let diagnosticsFont = Font.system(size: 11, design: .monospaced)
        static let diagnosticsLineSpacing: CGFloat = 2
        static let diagnosticsPadding: CGFloat = 10
        static let diagnosticsRadius: CGFloat = 8
        /// Höchste Höhe der Diagnose-Vorschau (darüber scrollt sie im Kasten)
        static let diagnosticsMaxHeight: CGFloat = 180
        /// Bestätigung: Ticket-Nummer in Monospace, auswählbar
        static let ticketFont = Font.system(size: 12, design: .monospaced)
        static let confirmGlyph = Font.system(size: 22, weight: .regular)
    }
}

extension View {
    /// Mehrzeiliges Eingabefeld im Tell-Stil (gleiche Fläche und Haarlinie wie `tellField`)
    func tellTextArea(height: CGFloat = DS.Feedback.detailsHeight) -> some View { modifier(TellTextAreaStyle(height: height)) }
}

struct TellTextAreaStyle: ViewModifier {
    var height: CGFloat
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .scrollContentBackground(.hidden)
            .focused($focused)
            .padding(.horizontal, DS.Feedback.editorInset)
            .padding(.vertical, DS.Feedback.editorInset)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: DS.Feedback.fieldRadius, style: .continuous).fill(DS.inset))
            .overlay(RoundedRectangle(cornerRadius: DS.Feedback.fieldRadius, style: .continuous)
                .strokeBorder(focused ? Color.accentColor.opacity(0.6) : DS.hairline, lineWidth: 1))
    }
}

// MARK: - Einstellungs-Sheets (gemeinsamer Rahmen) und Geräte-Sync

extension DS {
    /// Kompaktes Popover „Wie schreibt man das Wort?“ im Verlauf.
    enum WordFix {
        static let width: CGFloat = 320
        static let padding: CGFloat = 16
        static let gap: CGFloat = 12
        static let fieldGap: CGFloat = 8
        static let fieldHeight: CGFloat = 28
        static let fieldRadius: CGFloat = 6
    }

    /// Abstände für Agent-Notizen und Ordner/Tags-Popover im Meeting-Dokument.
    enum MeetingDetail {
        static let noteGap: CGFloat = 14
        static let fieldGap: CGFloat = 10
        static let popoverPadding: CGFloat = 16
    }

    /// Gemeinsamer Rahmen aller Einstellungs-Sheets: Kopf mit „Fertig“, Inhalt wächst bis zur Obergrenze, dann scrollt er
    enum Sheet {
        static let padding: CGFloat = 20
        /// Abstand Kopf zu Inhalt und zwischen Blöcken
        static let gap: CGFloat = 14
        /// Höchste Inhaltshöhe (ohne Kopf): passt unter die Reiterleiste des 620 pt hohen Einstellungsfensters
        static let maxBodyHeight: CGFloat = 500
        static let title = Font.system(size: 15, weight: .semibold)
    }

    /// Geräte-Sync-Sheet: QR-Code zum Koppeln, Wiederherstellungs-Wörter, Relay
    enum Sync {
        static let sheetWidth: CGFloat = 480
        /// Abstand innerhalb einer Karte (Text zu Knopf, Feld zu Knopf)
        static let innerGap: CGFloat = 10
        /// QR-Code: Kantenlänge, weißer Ruherand, Rundung des weißen Quadrats
        static let qrSize: CGFloat = 132
        static let qrQuietZone: CGFloat = 8
        static let qrRadius: CGFloat = 10
        /// QR-Module als ganze Pixel erzeugen, Anzeige ohne Glättung (scharf auf jedem Bildschirm)
        static let qrModuleScale: CGFloat = 12
        static let qrBackground = Color.white
        static let qrRim = Color.black.opacity(0.08)
        /// Einführung im Aus-Zustand
        static let heroGlyph = Font.system(size: 30, weight: .light)
        static let heroText = Font.system(size: 13)
        /// Wiederherstellungs-Wörter im 3×4-Gitter
        static let wordColumns = 3
        static let wordFont = Font.system(size: 12.5, design: .monospaced)
        static let wordIndexFont = Font.system(size: 10.5).monospacedDigit()
        static let wordIndexWidth: CGFloat = 18
        static let wordRowGap: CGFloat = 6
        static let wordColumnGap: CGFloat = 12
        static let wordsPadding: CGFloat = 12
        static let wordsRadius: CGFloat = 8
        /// Wie lange „Kopiert“ statt „Link kopieren“ steht
        static let copiedHold: TimeInterval = 2
    }
}

/// Höhe eines Inhalts (für die Obergrenze mit Scrollen)
private struct CappedContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Vertikale Scrollfläche, die genau so hoch ist wie ihr Inhalt, höchstens `maxHeight`; erst darüber scrollt sie.
/// (Ein nacktes `ScrollView` hat keine eigene Höhe: im Sheet kollabiert es oder zeichnet Zeilen übereinander.)
struct CappedScrollView<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView(.vertical) {
            content.background(GeometryReader { g in Color.clear.preference(key: CappedContentHeight.self, value: g.size.height) })
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(max(height, 1), maxHeight))
        .onPreferenceChange(CappedContentHeight.self) { height = $0 }
    }
}

private struct SheetMaxBodyHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = DS.Sheet.maxBodyHeight
}

extension EnvironmentValues {
    /// Obergrenze der Inhaltshöhe eines `TellSheet` (Render: `.infinity` zeigt den ganzen Inhalt ohne Scrollen)
    var sheetMaxBodyHeight: CGFloat {
        get { self[SheetMaxBodyHeightKey.self] }
        set { self[SheetMaxBodyHeightKey.self] = newValue }
    }
}

/// Einstellungs-Sheet: Titel (+ eine Unterzeile) und „Fertig“ oben, darunter der Inhalt in voller Breite. Der Inhalt
/// misst sich selbst: bis `DS.Sheet.maxBodyHeight` wächst das Sheet mit, darüber scrollt er. So zeichnet nie eine Zeile
/// über die andere und kein Knopf wird abgeschnitten, egal wie viel aufgeklappt ist.
struct TellSheet<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var width: CGFloat = DS.Clip.sheetWidth
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: Content
    @Environment(\.sheetMaxBodyHeight) private var maxBodyHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: DS.cardGap) {
                VStack(alignment: .leading, spacing: DS.textLineGap) {
                    Text(title).font(DS.Sheet.title)
                    if let subtitle {
                        Text(subtitle).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let onClose {
                    Button("Fertig", action: onClose)
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding([.horizontal, .top], DS.Sheet.padding)
            .padding(.bottom, DS.Sheet.gap)
            CappedScrollView(maxHeight: maxBodyHeight) {
                VStack(alignment: .leading, spacing: DS.Sheet.gap) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DS.Sheet.padding)
                    .padding(.bottom, DS.Sheet.padding)
            }
        }
        .frame(width: width)
        .background(DS.canvas)
    }
}

#if DEBUG || TELL_DEV
/// Bühne der Tempo-Videos (`--tempo-video`), Maße in Entwurfspunkten. `k` hält 1x- und 2x-Schirme gleich groß.
struct TempoStageTokens {
    let k: CGFloat
    var gap: CGFloat { 22 * k }
    var keyGap: CGFloat { 14 * k }
    var keyRadius: CGFloat { DS.cardRadius * k }
    var keyFont: Font { .system(size: 24 * k, weight: .medium) }
    var statusFont: Font { .system(size: 20 * k) }
    var clockFont: Font { .system(size: 54 * k, weight: .semibold).monospacedDigit() }
    var noteFont: Font { .system(size: 13 * k).monospacedDigit() }
}
#endif
