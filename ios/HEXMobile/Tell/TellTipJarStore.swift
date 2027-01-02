import Foundation
import Observation
import StoreKit
import UIKit

/// The three voluntary tips under Einstellungen › „Tell unterstützen“. Consumables that unlock
/// nothing: Tell stays free and complete without them, and nothing links to a payment outside
/// the App Store (Guideline 3.1.1).
enum TellTipTier: String, CaseIterable, Identifiable, Sendable {
    case small = "app.usetell.Tell.tip.small"
    case medium = "app.usetell.Tell.tip.medium"
    case large = "app.usetell.Tell.tip.large"

    /// In the order the sheet shows them: smallest first.
    static let productIDs = allCases.map(\.rawValue)

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .small: "cup.and.saucer"
        case .medium: "mug"
        case .large: "wind"
        }
    }
}

/// The tip jar's copy, from `bundle` so a test or proof can read it in either language.
struct TellTipJarCopy {
    var bundle: Bundle = .main

    var title: String { String(localized: "Support Tell", bundle: bundle) }
    var rowDetail: String { String(localized: "A voluntary tip for development", bundle: bundle) }
    var intro: String { String(localized: "Free, local and open source.", bundle: bundle) }

    func give(_ price: String) -> String {
        String(localized: "Give \(price)", bundle: bundle)
    }

    var loading: String { String(localized: "Loading tips…", bundle: bundle) }
    var unavailable: String { String(localized: "Tips are unavailable right now. Please try again later.", bundle: bundle) }
    var retry: String { String(localized: "Retry loading tips", bundle: bundle) }
    var done: String { String(localized: "Done", bundle: bundle) }
    var thanks: String { String(localized: "Thank you.", bundle: bundle) }
    var thanksDetail: String { String(localized: "Your tip helps Tell keep growing.", bundle: bundle) }
    var pending: String { String(localized: "Approval pending.", bundle: bundle) }
    var pendingDetail: String { String(localized: "The tip goes through once it is approved.", bundle: bundle) }
    var unverified: String { String(localized: "The purchase couldn't be verified.", bundle: bundle) }
    var failed: String { String(localized: "The purchase didn't go through. Please try again later.", bundle: bundle) }

    func title(_ tier: TellTipTier) -> String {
        switch tier {
        case .small: String(localized: "Small coffee", bundle: bundle)
        case .medium: String(localized: "Large coffee", bundle: bundle)
        case .large: String(localized: "Tailwind", bundle: bundle)
        }
    }
}

// MARK: - StoreKit seam

/// What the jar needs from a product: its id and the App Store's localized price.
struct TellTipProduct: Equatable, Sendable {
    let id: String
    let displayPrice: String
}

/// A transaction the jar may finish, and only when StoreKit verified it.
protocol TellTipTransaction: Sendable {
    var productID: String { get }
    func finish() async
}

/// StoreKit's verdict. An unverified transaction is never finished.
enum TellTipVerification: Sendable {
    case verified(any TellTipTransaction)
    case unverified(any TellTipTransaction)
}

enum TellTipPurchaseOutcome: Sendable {
    case success(TellTipVerification)
    case userCancelled
    case pending
}

/// StoreKit behind a seam, so every path of the jar runs in tests. Nothing here may touch
/// StoreKit before one of its methods is called.
@MainActor
protocol TellTipJarClient: AnyObject {
    func products(for ids: [String]) async throws -> [TellTipProduct]
    func purchase(_ productID: String) async throws -> TellTipPurchaseOutcome
    /// Transactions left unfinished from before, read once.
    func unfinishedTransactions() async -> [TellTipVerification]
    /// Transactions that arrive later outside `purchase`, such as an approved Ask to Buy.
    func transactionUpdates() -> AsyncStream<TellTipVerification>
}

enum TellTipJarError: Error {
    case unknownProduct
    case unknownResult
    /// The App Store gave no answer in time.
    case timedOut
}

/// StoreKit 2 itself. Creating it asks nothing of the App Store.
@MainActor
final class TellStoreKitTipClient: TellTipJarClient {
    private var loaded: [String: Product] = [:]

    func products(for ids: [String]) async throws -> [TellTipProduct] {
        let products = try await Product.products(for: ids)
        for product in products { loaded[product.id] = product }
        return products.map { TellTipProduct(id: $0.id, displayPrice: $0.displayPrice) }
    }

    func purchase(_ productID: String) async throws -> TellTipPurchaseOutcome {
        guard let product = loaded[productID] else { throw TellTipJarError.unknownProduct }
        let result: Product.PurchaseResult
        do {
            if let scene = Self.activeScene {
                result = try await product.purchase(confirmIn: scene)
            } else {
                result = try await product.purchase()
            }
        } catch StoreKitError.userCancelled {
            return .userCancelled
        }
        switch result {
        case .success(let verification): return .success(Self.map(verification))
        case .userCancelled: return .userCancelled
        case .pending: return .pending
        @unknown default: throw TellTipJarError.unknownResult
        }
    }

    func unfinishedTransactions() async -> [TellTipVerification] {
        var found: [TellTipVerification] = []
        for await result in Transaction.unfinished { found.append(Self.map(result)) }
        return found
    }

    func transactionUpdates() -> AsyncStream<TellTipVerification> {
        AsyncStream { continuation in
            let updates = Task.detached {
                for await result in Transaction.updates { continuation.yield(Self.map(result)) }
            }
            continuation.onTermination = { _ in updates.cancel() }
        }
    }

    private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    nonisolated private static func map(_ result: VerificationResult<Transaction>) -> TellTipVerification {
        switch result {
        case .verified(let transaction): .verified(StoreKitTipTransaction(transaction: transaction))
        case .unverified(let transaction, _): .unverified(StoreKitTipTransaction(transaction: transaction))
        }
    }
}

private struct StoreKitTipTransaction: TellTipTransaction {
    let transaction: Transaction
    var productID: String { transaction.productID }
    func finish() async {
        // In StoreKit Testing a direct purchase can return before the local queue has
        // published it. Finish the verified entry with this ID, never another tip.
        if transaction.environment == .xcode {
            for await case .verified(let queued) in Transaction.unfinished where queued.id == transaction.id {
                await queued.finish()
                return
            }
        }
        await transaction.finish()
    }
}

// MARK: - Store

/// The jar's state. Loads products only once the sheet asks (`loadIfNeeded`), never at launch,
/// and only then starts listening for transactions.
@MainActor
@Observable
final class TellTipJarStore {
    struct Offer: Equatable, Identifiable {
        let tier: TellTipTier
        let displayPrice: String
        var id: String { tier.rawValue }
    }

    enum Catalog: Equatable {
        case idle
        case loading
        case ready([Offer])
        /// No products from the App Store (not set up yet, offline, no answer): say so honestly.
        case unavailable
    }

    enum Failure: Equatable {
        case unverified
        case failed
    }

    enum Purchase: Equatable {
        case idle
        case purchasing(TellTipTier)
        case thanked
        case pending
        case failed(Failure)
    }

    /// Created on the first opening of the sheet, never at launch.
    static let shared = TellTipJarStore()

    private(set) var catalog: Catalog = .idle
    private(set) var purchase: Purchase = .idle
    /// Counts thank-yous: the sheet's success haptic follows it.
    private(set) var thanks = 0

    private let client: any TellTipJarClient
    /// Written only on the main actor; `deinit` reads it once nothing else can.
    @ObservationIgnored nonisolated(unsafe) private var updates: Task<Void, Never>?
    /// The one sweep of `finishLeftovers`. A load that gave up on it leaves it running; the next waits for the same one.
    @ObservationIgnored private var leftovers: Task<Void, Never>?
    /// How long the App Store may take to answer before the sheet offers a retry.
    private let loadTimeout: Duration

    init(client: (any TellTipJarClient)? = nil, loadTimeout: Duration = .seconds(15)) {
        self.client = client ?? TellStoreKitTipClient()
        self.loadTimeout = loadTimeout
    }

    deinit {
        updates?.cancel()
    }

    var isListening: Bool { updates != nil }

    /// The sheet appears: a finished thank-you or error from last time does not linger.
    func sheetAppeared() {
        switch purchase {
        case .thanked, .failed: purchase = .idle
        case .idle, .purchasing, .pending: break
        }
    }

    func loadIfNeeded() async {
        switch catalog {
        case .loading, .ready: return
        case .idle, .unavailable: await load()
        }
    }

    func retry() async {
        guard catalog == .unavailable else { return }
        await load()
    }

    func buy(_ tier: TellTipTier) async {
        if case .purchasing = purchase { return }
        guard case .ready(let offers) = catalog, offers.contains(where: { $0.tier == tier }) else { return }
        purchase = .purchasing(tier)
        do {
            switch try await client.purchase(tier.rawValue) {
            case .success(.verified(let transaction)):
                await transaction.finish()
                thank()
            case .success(.unverified):
                purchase = .failed(.unverified)
            case .userCancelled:
                purchase = .idle
            case .pending:
                purchase = .pending
            }
        } catch {
            purchase = .failed(.failed)
        }
    }

    /// An unfinished or later transaction of one of the three tips: finish it when verified,
    /// and thank if this sheet was waiting for it. Anything else is not the jar's.
    func handle(_ update: TellTipVerification) async {
        guard case .verified(let transaction) = update, TellTipTier(rawValue: transaction.productID) != nil else { return }
        await transaction.finish()
        if purchase == .pending { thank() }
    }

    private func load() async {
        catalog = .loading
        listen()
        do {
            let products = try await answeredProducts()
            let offers = TellTipTier.allCases.compactMap { tier in
                products.first { $0.id == tier.rawValue }.map { Offer(tier: tier, displayPrice: $0.displayPrice) }
            }
            catalog = offers.isEmpty ? .unavailable : .ready(offers)
        } catch {
            catalog = .unavailable
        }
    }

    /// The products once leftovers are finished, or `timedOut` after `loadTimeout`. StoreKit need not honor
    /// cancellation, so the wait ends without it and a late answer goes nowhere.
    private func answeredProducts() async throws -> [TellTipProduct] {
        let (answers, answer) = AsyncThrowingStream.makeStream(of: [TellTipProduct].self)
        let sweep = finishLeftovers()
        let request = Task { [client] in
            await sweep.value
            do {
                answer.yield(try await client.products(for: TellTipTier.productIDs))
            } catch {
                answer.finish(throwing: error)
            }
        }
        let timer = Task { [loadTimeout] in
            try await Task.sleep(for: loadTimeout)
            answer.finish(throwing: TellTipJarError.timedOut)
        }
        defer {
            request.cancel()
            timer.cancel()
        }
        for try await products in answers { return products }
        throw CancellationError()
    }

    /// Leftovers are finished before any tip can be tapped, so a sweep never overlaps a purchase.
    /// On the simulator's StoreKit an overlapping sweep sometimes undid the purchase's `finish()`.
    private func finishLeftovers() -> Task<Void, Never> {
        if let leftovers { return leftovers }
        let sweep = Task { [weak self, client] in
            for leftover in await client.unfinishedTransactions() {
                await self?.handle(leftover)
            }
        }
        leftovers = sweep
        return sweep
    }

    private func listen() {
        guard updates == nil else { return }
        let stream = client.transactionUpdates()
        updates = Task { [weak self] in
            for await update in stream {
                guard let self else { return }
                await self.handle(update)
            }
        }
    }

    private func thank() {
        purchase = .thanked
        thanks += 1
    }
}
