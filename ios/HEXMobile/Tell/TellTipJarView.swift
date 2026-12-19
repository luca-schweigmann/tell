import SwiftUI

struct TellTipJarView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selection = TellTipTier.medium
    var store: TellTipJarStore
    var copy = TellTipJarCopy()

    private var thanked: Bool { store.purchase == .thanked }
    private var busy: Bool {
        if case .purchasing = store.purchase { return true }
        return false
    }

    private var selectedOffer: TellTipJarStore.Offer? {
        guard case .ready(let offers) = store.catalog else { return nil }
        return offers.first { $0.tier == selection } ?? offers.first
    }

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 44)
                    TipApple(tier: selectedOffer?.tier ?? selection, thanked: thanked)
                        .frame(height: min(316, max(206, bounds.size.height * 0.39)))
                    heading
                        .padding(.top, 18)
                    Spacer(minLength: 36)
                    actions
                        .frame(maxWidth: 480)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(scheme == .dark ? HexTheme.bgDeep : Color(red: 0.99, green: 0.978, blue: 0.962))
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.thinMaterial, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel(copy.done)
            .padding(12)
        }
        .foregroundStyle(HexTheme.textBase)
        .multilineTextAlignment(.center)
        .onAppear { store.sheetAppeared() }
        .task { await store.loadIfNeeded() }
        .sensoryFeedback(.selection, trigger: selection) { _, _ in TellMomentFeedback.haptics }
        .sensoryFeedback(.success, trigger: store.thanks) { _, _ in TellMomentFeedback.haptics }
    }

    private var heading: some View {
        VStack(spacing: 8) {
            Text(thanked ? copy.thanks : copy.title)
                .font(.largeTitle.bold())
                .tracking(-0.9)
                .accessibilityAddTraits(.isHeader)
            Text(thanked ? copy.thanksDetail : copy.intro)
                .font(.body)
                .foregroundStyle(HexTheme.textMuted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(thanked ? "tipjar-thanks" : "tipjar-heading")
    }

    @ViewBuilder private var actions: some View {
        switch store.purchase {
        case .thanked:
            primaryButton(copy.done) { dismiss() }
        case .pending:
            Label(copy.pending, systemImage: "hourglass")
                .font(.headline)
                .accessibilityIdentifier("tipjar-pending")
            Text(copy.pendingDetail)
                .foregroundStyle(HexTheme.textMuted)
                .padding(.vertical, 16)
            primaryButton(copy.done) { dismiss() }
        case .idle, .purchasing, .failed:
            if case .failed(let failure) = store.purchase {
                Text(failure == .unverified ? copy.unverified : copy.failed)
                    .font(.subheadline)
                    .padding(.bottom, 16)
                    .accessibilityIdentifier("tipjar-failed")
            }
            catalog
        }
    }

    @ViewBuilder private var catalog: some View {
        switch store.catalog {
        case .idle, .loading:
            ProgressView(copy.loading)
                .accessibilityIdentifier("tipjar-loading")
        case .unavailable:
            Text(copy.unavailable)
                .foregroundStyle(HexTheme.textMuted)
                .padding(.bottom, 20)
                .accessibilityIdentifier("tipjar-unavailable")
            primaryButton(copy.retry) { Task { await store.retry() } }
                .accessibilityIdentifier("tipjar-retry")
        case .ready(let offers):
            if let selected = selectedOffer {
                let layout = typeSize >= .xLarge
                    ? AnyLayout(VStackLayout(spacing: 10))
                    : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    ForEach(offers) { offer in
                        card(offer, selected: selected == offer)
                    }
                }
                .disabled(busy)
                .padding(.bottom, 24)
                primaryButton(copy.give(selected.displayPrice)) {
                    Task { await store.buy(selected.tier) }
                }
                .accessibilityIdentifier("tipjar-buy")
                .disabled(busy)
            }
        }
    }

    private func card(_ offer: TellTipJarStore.Offer, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let iconSize: CGFloat = switch offer.tier {
        case .small: 21
        case .medium: 26
        case .large: 31
        }
        return Button {
            selection = offer.tier
        } label: {
            VStack(spacing: 0) {
                Image(systemName: offer.tier.symbol)
                    .symbolVariant(.fill)
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(selected ? HexTheme.signalVermilion : HexTheme.textBase)
                    .frame(height: 38)
                    .padding(.bottom, 12)
                Text(offer.displayPrice)
                    .font(.title3.bold())
                    .minimumScaleFactor(0.75)
                Text(copy.title(offer.tier))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                    .minimumScaleFactor(0.85)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
            .background {
                shape.fill(HexTheme.bgBase)
                    .shadow(color: .black.opacity(0.04), radius: 8, y: 4)
                shape.fill(HexTheme.signalVermilion.opacity(selected ? 0.09 : 0))
                    .strokeBorder(selected ? HexTheme.signalVermilion : HexTheme.borderWeak, lineWidth: selected ? 2 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white, HexTheme.signalVermilionFill)
                        .padding(9)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(copy.title(offer.tier)), \(offer.displayPrice)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("tipjar-\(offer.tier)")
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().tint(.white) } }
                .foregroundStyle(.white)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(HexTheme.signalVermilionFill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private struct TipApple: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    let tier: TellTipTier
    let thanked: Bool

    private var strength: Double {
        if thanked { return 1.18 }
        switch tier {
        case .small: return 0.8
        case .medium: return 0.94
        case .large: return 1.06
        }
    }

    var body: some View {
        let glow = HexTheme.signalVermilion
        ZStack {
            GeometryReader { bounds in
                let radius = min(bounds.size.width, bounds.size.height) / 2
                Circle()
                    .fill(.radialGradient(colors: [glow.opacity(scheme == .dark ? 0.6 : 0.38), .clear],
                                          center: .center, startRadius: radius * 0.24, endRadius: radius))
                    .scaleEffect(1.65 * strength)
            }
            TellVoiceSilk(meter: nil)
                .scaleEffect(strength)
            if thanked {
                Image(systemName: "heart.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.18), radius: 6)
                    .offset(y: 16)
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.32), value: strength)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
