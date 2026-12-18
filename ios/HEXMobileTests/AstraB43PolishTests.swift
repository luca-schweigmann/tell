import SwiftUI
import UIKit
import XCTest
@testable import Tell

/// Build 43, from the Astra video QA of Build 42: the rescue row never cuts its count, the
/// pairing card keeps its link button clear of the edge, and the handoff wave keeps air at the
/// display edges.
@MainActor
final class AstraB43PolishTests: XCTestCase {
    /// The iPhone SE / 13 mini width: the narrowest Tell supports.
    private let narrowScreen: CGFloat = 375
    /// Verlauf's list margin on each side.
    private let listMargin: CGFloat = 16

    private var german: Bundle {
        let path = Bundle.main.path(forResource: "de", ofType: "lproj")
        return path.flatMap(Bundle.init(path:)) ?? .main
    }

    private func de(_ key: String) -> String {
        german.localizedString(forKey: key, value: "⚠︎ \(key)", table: nil)
    }

    private func width(_ text: String, weight: UIFont.Weight = .regular) -> CGFloat {
        let base = UIFont.preferredFont(forTextStyle: .subheadline,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFont.systemFont(ofSize: base.pointSize, weight: weight)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    func testRescueRowSpeaksShortGerman() {
        XCTAssertEqual(de("Restore"), "Wiederherstellen")
        XCTAssertEqual(String(format: de("%lld recordings saved"), Int64(43)), "43 Aufnahmen gesichert")
        XCTAssertEqual(String(format: de("%lld recordings will be recovered…"), Int64(43)),
                       "43 Aufnahmen werden nachgetragen…")
        XCTAssertEqual(TellRecoveryBannerCopy.status(count: 1, recovering: false),
                       String(localized: "1 recording saved"))
        XCTAssertEqual(TellRecoveryBannerCopy.status(count: 43, recovering: true),
                       String(format: String(localized: "%lld recordings will be recovered…"), Int64(43)))
    }

    /// At 375 pt „43 Aufnahmen gesichert“ is wider than its room beside the button, so the row
    /// must wrap (Build 42 cut it to „43 Aufnahmen g…“), and „43 Aufnahmen“ itself fits one line.
    func testRescueRowWrapsInsteadOfTruncatingAt375() throws {
        let status = String(format: de("%lld recordings saved"), Int64(43))
        let row = TellRecoveryRow(status: status, action: de("Restore"), recovering: false,
                                  showsSpinner: false, busy: false, restore: {}, discard: {})
            .environment(\.dynamicTypeSize, .large)
            .environment(\.locale, Locale(identifier: "de_DE"))
        let rowWidth = narrowScreen - 2 * listMargin
        let host = UIHostingController(rootView: row)
        let size = host.sizeThatFits(in: CGSize(width: rowWidth, height: .greatestFiniteMagnitude))

        let icon: CGFloat = 22, spacing: CGFloat = 10, padding: CGFloat = 16, buttonPadding: CGFloat = 10
        let buttonWidth = width(de("Restore"), weight: .semibold) + 2 * buttonPadding
        let room = rowWidth - 2 * padding - icon - 2 * spacing - buttonWidth
        XCTAssertGreaterThan(width(status), room, "the whole status does not fit one line at 375 pt")
        XCTAssertLessThanOrEqual(width("43 Aufnahmen"), room, "count and noun share the first line")
        XCTAssertLessThanOrEqual(width("gesichert"), room)
        // Two text lines plus the vertical padding: taller than the 44-pt button row alone.
        let line = UIFont.preferredFont(forTextStyle: .subheadline,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).lineHeight
        XCTAssertGreaterThanOrEqual(size.height, 2 * line + 12 - 1, "the row grows to show the second line")
        XCTAssertLessThanOrEqual(size.width, rowWidth + 0.5)

        // The rendered row, kept with the test result for the visual check.
        let renderer = ImageRenderer(content: TellRecoveryRow(status: status, action: de("Restore"), recovering: false,
                                                              showsSpinner: false, busy: false, restore: {}, discard: {})
            .environment(\.dynamicTypeSize, .large)
            .frame(width: rowWidth)
            .padding(listMargin)
            .background(HexTheme.bgDeep))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        let attachment = XCTAttachment(image: image)
        attachment.name = "rescue-row-375pt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPairingCardKeepsAirUnderTheLinkButton() {
        XCTAssertEqual(TellPairingCardLayout.qrSize, 176)
        XCTAssertGreaterThan(TellPairingCardLayout.bottomInset, TellPairingCardLayout.inset)
        XCTAssertGreaterThanOrEqual(TellPairingCardLayout.bottomInset, 20)
    }

    /// The outer lenses keep at least 28 pt from each display edge on every iPhone width;
    /// Build 42 left them about 10 pt.
    func testHandoffWaveBreathesAtTheDisplayEdges() {
        XCTAssertEqual(TellHandoffWaveLayout.padding(pageMargin: HexTheme.pageMargin),
                       TellHandoffWaveLayout.edgeInset - HexTheme.pageMargin)
        for screen: CGFloat in [375, 390, 402, 430, 440] {
            let gap = TellHandoffWaveLayout.outerLensGap(screenWidth: screen)
            XCTAssertGreaterThanOrEqual(gap, 28, "\(screen) pt")
            XCTAssertLessThan(gap, 56, "\(screen) pt: the wave still spans the stage")
            let build42 = TellHandoffWaveLayout.outerLensGap(screenWidth: screen, edgeInset: 0)
            XCTAssertLessThan(build42, 16, "\(screen) pt")
        }
    }
}
