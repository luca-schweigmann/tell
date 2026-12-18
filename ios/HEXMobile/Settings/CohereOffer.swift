#if DEBUG
import SwiftUI

/// Debug builds only until it's measured on an iPhone with 8 GB (STATE.md).
/// Einstellungen › Sprachen offers Cohere Nano once, only on an iPhone whose keyboard can run it.
/// Nothing loads before the tap, and Apple's speech recognition stays what Tell starts with.
nonisolated enum CohereOffer {
    static let answeredKey = "speechModel.cohereNano.offerAnswered"

    /// Without the keyboard's own limit (`KeyboardParakeetSettings.keyboardLimit`, measured when
    /// it opens) nobody knows whether the download would help while dictating: no offer.
    static func isOffered(
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup),
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        guard MultilingualParakeetSettings.fits(physicalMemory: physicalMemory),
              let limit = KeyboardParakeetSettings(defaults: defaults).keyboardLimit,
              limit >= KeyboardParakeetBudget.requiredLimit else { return false }
        return !CohereNanoSettings(defaults: defaults).isEnabled
            && !KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: physicalMemory)
            && defaults?.bool(forKey: answeredKey) != true
    }

    /// Loaded or declined: it doesn't come back. Erweitert › Offline-Modell keeps the choice.
    static func answer(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        defaults?.set(true, forKey: answeredKey)
    }
}

/// The offer, then while Cohere Nano is on its download and the way back to Apple.
struct CohereOfferCard: View {
    let dictation: DictationController
    @Binding var isOn: Bool
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsRowLabel(
                title: "Genauere Spracherkennung",
                detail: isOn
                    ? "Ist eingeschaltet. Kann die Tastatur es gerade nicht nutzen, übernimmt Apple."
                    : "Versteht oft mehr als Apples Spracherkennung und läuft auf deinem iPhone. Einmal 530\u{00A0}MB laden."
            )
            if isOn {
                MultilingualModelStatus(
                    download: dictation.cohereDownload.transfer,
                    statusText: dictation.cohereDownload.status,
                    turnOffLabel: "Turn off",
                    identifier: "cohere-offer",
                    retry: { dictation.retryCohereNano() },
                    turnOff: turnOff,
                    useMobileData: { dictation.useMobileDataForCohereNano() }
                )
            }
            if isOn {
                Button("Zurück zu Apple", action: turnOff)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(HexTheme.textBase)
                    .buttonStyle(MultilingualStatusButtonStyle())
                    .accessibilityIdentifier("cohere-offer-back")
            } else {
                // One clear main action; declining stays a quiet word beside it.
                HStack(spacing: 16) {
                    Button {
                        CohereOffer.answer()
                        dictation.setCohereNano(enabled: true)
                        isOn = true
                    } label: {
                        Text("Laden")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .padding(.horizontal, 18)
                            .frame(minHeight: 36)
                            .background(HexTheme.bgContrast, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("cohere-offer-load")
                    Button {
                        CohereOffer.answer()
                        dismiss()
                    } label: {
                        Text("Nein danke")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("cohere-offer-decline")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The download goes too. Erweitert › Offline-Modell loads it again.
    private func turnOff() {
        dictation.setCohereNano(enabled: false, deletingModel: true)
        isOn = false
        dismiss()
    }
}
#endif
