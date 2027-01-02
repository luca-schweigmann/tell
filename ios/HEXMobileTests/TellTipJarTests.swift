import StoreKit
import StoreKitTest
import SwiftUI
import XCTest
@testable import Tell

// MARK: - Fakes

/// A transaction that only counts how often the jar finished it.
private actor CountingTransaction: TellTipTransaction {
    nonisolated let productID: String
    private(set) var finished = 0

    init(_ tier: TellTipTier) { productID = tier.rawValue }
    init(productID: String) { self.productID = productID }

    func finish() async { finished += 1 }
}

/// StoreKit as the jar sees it, scripted per test.
@MainActor
private final class ScriptedTipClient: TellTipJarClient {
    var products: Result<[TellTipProduct], any Error> = .success(ScriptedTipClient.storeProducts)
    var outcome: Result<TellTipPurchaseOutcome, any Error> = .success(.userCancelled)
    /// Holds `purchase` open until `release()`, like the App Store sheet still showing.
    var holdsPurchase = false
    private(set) var productCalls = 0
    private(set) var purchases: [String] = []
    private(set) var updateStreams = 0
    /// What `Transaction.unfinished` holds when the jar opens.
    var leftovers: [TellTipVerification] = []
    private(set) var leftoverReads = 0
    private var held: CheckedContinuation<Void, Never>?
    /// StoreKit that never answers, not even when cancelled, until `answerLate()`.
    var productsHang = false
    var leftoversHang = false
    private var unanswered: [CheckedContinuation<Void, Never>] = []
    private var updates: AsyncStream<TellTipVerification>.Continuation?

    static let storeProducts = [
        TellTipProduct(id: TellTipTier.large.rawValue, displayPrice: "14,99 €"),
        TellTipProduct(id: "app.usetell.Tell.somethingElse", displayPrice: "99,99 €"),
        TellTipProduct(id: TellTipTier.small.rawValue, displayPrice: "2,99 €"),
        TellTipProduct(id: TellTipTier.medium.rawValue, displayPrice: "5,99 €"),
    ]

    func products(for ids: [String]) async throws -> [TellTipProduct] {
        productCalls += 1
        XCTAssertEqual(ids, TellTipTier.productIDs, "the jar asks for exactly its three tips")
        if productsHang { await withCheckedContinuation { unanswered.append($0) } }
        return try products.get()
    }

    func purchase(_ productID: String) async throws -> TellTipPurchaseOutcome {
        purchases.append(productID)
        if holdsPurchase {
            await withCheckedContinuation { held = $0 }
        }
        return try outcome.get()
    }

    func unfinishedTransactions() async -> [TellTipVerification] {
        leftoverReads += 1
        if leftoversHang { await withCheckedContinuation { unanswered.append($0) } }
        return leftovers
    }

    func transactionUpdates() -> AsyncStream<TellTipVerification> {
        updateStreams += 1
        let (stream, continuation) = AsyncStream.makeStream(of: TellTipVerification.self)
        updates = continuation
        return stream
    }

    func release() {
        held?.resume()
        held = nil
    }

    func answerLate() {
        let waiting = unanswered
        unanswered = []
        for continuation in waiting { continuation.resume() }
    }

    func deliver(_ update: TellTipVerification) {
        updates?.yield(update)
    }
}

private struct StoreDown: Error {}

@MainActor
private func settle(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

// MARK: - Jar

/// „Tell unterstützen“: three consumable tips, loaded only once the sheet opens, finished only
/// when verified, and nothing that links to a payment outside the App Store.
@MainActor
final class TellTipJarTests: XCTestCase {
    // MARK: Products and copy

    func testThreeConsumableIDsSmallestFirst() {
        XCTAssertEqual(TellTipTier.productIDs, [
            "app.usetell.Tell.tip.small",
            "app.usetell.Tell.tip.medium",
            "app.usetell.Tell.tip.large",
        ])
        XCTAssertEqual(TellTipTier.allCases, [.small, .medium, .large])
    }

    func testCopyInGermanAndEnglish() throws {
        let app = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(app.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(app.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let german = TellTipJarCopy(bundle: de)
        let english = TellTipJarCopy(bundle: en)

        XCTAssertEqual(german.title, "Tell unterstützen")
        XCTAssertEqual(german.rowDetail, "Freiwilliges Trinkgeld für die Entwicklung")
        XCTAssertEqual(german.intro, "Kostenlos, lokal und Open Source.")
        XCTAssertEqual(german.give("5,99 €"), "5,99 € geben")
        XCTAssertEqual(TellTipTier.allCases.map(german.title), ["Kleiner Kaffee", "Großer Kaffee", "Rückenwind"])
        XCTAssertEqual(german.unavailable, "Trinkgelder sind gerade nicht verfügbar. Versuche es später noch einmal.")
        XCTAssertEqual(german.retry, "Erneut versuchen")
        XCTAssertEqual(german.thanks, "Danke dir.")
        XCTAssertEqual(german.pending, "Freigabe ausstehend.")
        XCTAssertEqual(german.done, "Fertig")

        XCTAssertEqual(english.title, "Support Tell")
        XCTAssertEqual(english.rowDetail, "A voluntary tip for development")
        XCTAssertEqual(english.intro, "Free, local and open source.")
        XCTAssertEqual(english.give("5,99 €"), "Give 5,99 €")
        XCTAssertEqual(TellTipTier.allCases.map(english.title), ["Small coffee", "Large coffee", "Tailwind"])
        XCTAssertEqual(english.unavailable, "Tips are unavailable right now. Please try again later.")
        XCTAssertEqual(english.retry, "Try again")
        XCTAssertEqual(english.thanks, "Thank you.")
        XCTAssertEqual(english.pending, "Approval pending.")

        // Every line of the jar exists in both languages, none falls back to its key.
        for (language, copy) in [("de", german), ("en", english)] {
            let lines = [
                copy.title, copy.rowDetail, copy.intro, copy.give("5,99 €"), copy.loading, copy.unavailable,
                copy.retry, copy.done, copy.thanks, copy.thanksDetail, copy.pending, copy.pendingDetail,
                copy.unverified, copy.failed,
            ] + TellTipTier.allCases.map(copy.title)
            XCTAssertEqual(Set(lines).count, lines.count, "\(language): every line is its own")
            XCTAssertFalse(lines.contains("Retry loading tips"), "\(language): retry key is translated")
        }
    }

    // MARK: No StoreKit before the sheet

    func testCreatingTheStoreAsksStoreKitNothing() {
        let client = ScriptedTipClient()
        let store = TellTipJarStore(client: client)
        XCTAssertEqual(client.productCalls, 0)
        XCTAssertEqual(client.updateStreams, 0)
        XCTAssertEqual(client.leftoverReads, 0)
        XCTAssertFalse(store.isListening)
        XCTAssertEqual(store.catalog, .idle)

        // The real StoreKit client is just as quiet until asked.
        let live = TellTipJarStore()
        XCTAssertFalse(live.isListening)
        XCTAssertEqual(live.catalog, .idle)
        XCTAssertEqual(live.purchase, .idle)
    }

    func testLoadingShowsTheThreeTipsInOrderWithTheStorePrices() async {
        let client = ScriptedTipClient()
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()

        XCTAssertEqual(store.catalog, .ready([
            .init(tier: .small, displayPrice: "2,99 €"),
            .init(tier: .medium, displayPrice: "5,99 €"),
            .init(tier: .large, displayPrice: "14,99 €"),
        ]))
        XCTAssertTrue(store.isListening, "transactions are heard once the sheet opened")
        XCTAssertEqual(client.updateStreams, 1)

        await store.loadIfNeeded()
        await store.retry()
        XCTAssertEqual(client.productCalls, 1, "a loaded jar does not ask again")
        XCTAssertEqual(client.updateStreams, 1, "one listener")
        XCTAssertEqual(client.leftoverReads, 1, "leftovers are read once")
    }

    func testAnEmptyStoreSaysSoAndRetryLoads() async {
        let client = ScriptedTipClient()
        client.products = .success([])
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        XCTAssertEqual(store.catalog, .unavailable)

        client.products = .success(ScriptedTipClient.storeProducts)
        await store.retry()
        guard case .ready(let offers) = store.catalog else { return XCTFail("retry loads: \(store.catalog)") }
        XCTAssertEqual(offers.map(\.tier), [.small, .medium, .large])
        XCTAssertEqual(client.productCalls, 2)
        XCTAssertEqual(client.updateStreams, 1)
    }

    func testAFailedLoadSaysSoAndRetryLoads() async {
        let client = ScriptedTipClient()
        client.products = .failure(StoreDown())
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        XCTAssertEqual(store.catalog, .unavailable)

        // Reopening the sheet tries again as well.
        await store.loadIfNeeded()
        XCTAssertEqual(client.productCalls, 2)

        client.products = .success(ScriptedTipClient.storeProducts)
        await store.retry()
        guard case .ready = store.catalog else { return XCTFail("retry loads: \(store.catalog)") }
    }

    func testASilentAppStoreEndsTheSpinnerAndRetryLoads() async {
        let client = ScriptedTipClient()
        client.productsHang = true
        let store = TellTipJarStore(client: client, loadTimeout: .seconds(1))
        let opening = Task { await store.loadIfNeeded() }
        await settle(5) { store.catalog == .unavailable }
        XCTAssertEqual(store.catalog, .unavailable, "no endless spinner")

        client.productsHang = false
        await store.retry()
        guard case .ready(let offers) = store.catalog else {
            client.answerLate()
            return XCTFail("retry loads: \(store.catalog)")
        }
        XCTAssertEqual(offers.map(\.tier), [.small, .medium, .large])

        // The first request's late answer changes nothing.
        client.products = .success([])
        client.answerLate()
        await opening.value
        XCTAssertEqual(store.catalog, .ready(offers))
    }

    func testAHangingSweepEndsTheSpinnerAndStillComesBeforeAnyTip() async {
        let client = ScriptedTipClient()
        let mine = CountingTransaction(.small)
        client.leftovers = [.verified(mine)]
        client.leftoversHang = true
        let store = TellTipJarStore(client: client, loadTimeout: .seconds(1))
        let opening = Task { await store.loadIfNeeded() }
        await settle(5) { store.catalog == .unavailable }
        XCTAssertEqual(store.catalog, .unavailable, "no endless spinner")
        XCTAssertEqual(client.productCalls, 0, "no tip shows before the sweep is done")

        client.answerLate()
        await opening.value
        await store.retry()
        guard case .ready = store.catalog else { return XCTFail("retry loads: \(store.catalog)") }
        let finished = await mine.finished
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(client.leftoverReads, 1, "one sweep")
    }

    func testNothingIsBoughtBeforeTheTipsLoaded() async {
        let client = ScriptedTipClient()
        let store = TellTipJarStore(client: client)
        await store.buy(.small)
        XCTAssertEqual(client.purchases, [])
        XCTAssertEqual(store.purchase, .idle)
    }

    // MARK: Purchase

    func testAVerifiedTipIsFinishedAndThanked() async {
        let client = ScriptedTipClient()
        let transaction = CountingTransaction(.medium)
        client.outcome = .success(.success(.verified(transaction)))
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        await store.buy(.medium)

        XCTAssertEqual(client.purchases, [TellTipTier.medium.rawValue])
        let finished = await transaction.finished
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(store.purchase, .thanked)
        XCTAssertEqual(store.thanks, 1, "one success haptic")

        // The next opening starts fresh.
        store.sheetAppeared()
        XCTAssertEqual(store.purchase, .idle)
    }

    func testAnUnverifiedTipIsNeverFinished() async {
        let client = ScriptedTipClient()
        let transaction = CountingTransaction(.small)
        client.outcome = .success(.success(.unverified(transaction)))
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        await store.buy(.small)

        let finished = await transaction.finished
        XCTAssertEqual(finished, 0)
        XCTAssertEqual(store.purchase, .failed(.unverified))
        XCTAssertEqual(store.thanks, 0)
    }

    func testCancellingIsSilent() async {
        let client = ScriptedTipClient()
        client.outcome = .success(.userCancelled)
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        await store.buy(.large)

        XCTAssertEqual(store.purchase, .idle, "no error, no hint")
        XCTAssertEqual(store.thanks, 0)
    }

    func testAPendingTipWaitsAndThanksOnceApproved() async {
        let client = ScriptedTipClient()
        client.outcome = .success(.pending)
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        await store.buy(.small)
        XCTAssertEqual(store.purchase, .pending)

        // Ask to Buy approved: the transaction arrives on its own.
        let approved = CountingTransaction(.small)
        client.deliver(.verified(approved))
        await settle { store.purchase == .thanked }
        let finished = await approved.finished
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(store.purchase, .thanked)
        XCTAssertEqual(store.thanks, 1)
    }

    func testAFailedPurchaseSaysSoQuietly() async {
        let client = ScriptedTipClient()
        client.outcome = .failure(StoreDown())
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()
        await store.buy(.small)
        XCTAssertEqual(store.purchase, .failed(.failed))

        store.sheetAppeared()
        XCTAssertEqual(store.purchase, .idle)
    }

    func testADoubleTapBuysOnce() async {
        let client = ScriptedTipClient()
        let transaction = CountingTransaction(.small)
        client.outcome = .success(.success(.verified(transaction)))
        client.holdsPurchase = true
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()

        let first = Task { await store.buy(.small) }
        await settle { store.purchase == .purchasing(.small) }
        XCTAssertEqual(store.purchase, .purchasing(.small))

        await store.buy(.small)
        await store.buy(.large)
        store.sheetAppeared()
        XCTAssertEqual(client.purchases, [TellTipTier.small.rawValue], "taps during a purchase start nothing")
        XCTAssertEqual(store.purchase, .purchasing(.small))

        client.release()
        await first.value
        let finished = await transaction.finished
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(store.purchase, .thanked)
    }

    // MARK: Transaction updates

    func testUpdatesFinishOnlyTheJarsVerifiedTips() async {
        let client = ScriptedTipClient()
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()

        let foreign = CountingTransaction(productID: "app.usetell.Tell.somethingElse")
        let forged = CountingTransaction(.large)
        let interrupted = CountingTransaction(.medium)
        await store.handle(.verified(foreign))
        await store.handle(.unverified(forged))
        await store.handle(.verified(interrupted))

        let finished = await [foreign.finished, forged.finished, interrupted.finished]
        XCTAssertEqual(finished, [0, 0, 1])
        XCTAssertEqual(store.purchase, .idle, "a finished leftover thanks nobody who did not wait")
        XCTAssertEqual(store.thanks, 0)
    }

    func testLeftoversAreFinishedBeforeAnyTipShows() async {
        let client = ScriptedTipClient()
        let mine = CountingTransaction(.small)
        let forged = CountingTransaction(.medium)
        let foreign = CountingTransaction(productID: "app.usetell.Tell.somethingElse")
        client.leftovers = [.verified(mine), .unverified(forged), .verified(foreign)]
        client.products = .failure(StoreDown())
        let store = TellTipJarStore(client: client)
        await store.loadIfNeeded()

        let finished = await [mine.finished, forged.finished, foreign.finished]
        XCTAssertEqual(finished, [1, 0, 0], "only the jar's verified leftover, even when the store is down")
        XCTAssertEqual(store.thanks, 0, "a leftover thanks nobody")

        client.products = .success(ScriptedTipClient.storeProducts)
        await store.retry()
        XCTAssertEqual(client.leftoverReads, 1, "a retry does not sweep again")
        let again = await mine.finished
        XCTAssertEqual(again, 1)
    }

    // MARK: Guards

    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
    }

    private static func sources(in folders: [String]) throws -> [(path: String, text: String)] {
        let checked: Set = ["swift", "plist", "xcstrings", "strings", "json", "entitlements", "xcprivacy"]
        var found: [(String, String)] = []
        for folder in folders {
            let root = iosRoot.appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let url as URL in files where checked.contains(url.pathExtension) {
                let text = try String(contentsOf: url, encoding: .utf8)
                found.append((String(url.resolvingSymlinksInPath().path.dropFirst(iosRoot.path.count + 1)), text))
            }
        }
        XCTAssertGreaterThan(found.count, 100, "the guard reads the real sources")
        return found
    }

    func testNoPaymentLinkOutsideTheAppStore() throws {
        let banned = ["buy.stripe.com", "#unterstuetzen", "stripe.com", "paypal.me", "ko-fi.com", "buymeacoffee"]
        for (path, text) in try Self.sources(in: ["HEXMobile", "HEXShared"]) {
            let lowered = text.lowercased()
            for link in banned {
                XCTAssertFalse(lowered.contains(link), "\(path) links to \(link)")
            }
        }
    }

    func testOnlyTheTipJarTalksToStoreKitAndOnlySettingsOpensIt() throws {
        let sources = try Self.sources(in: ["HEXMobile", "HEXShared", "HEXKeyboard", "HEXWidgets", "HEXActivity"])
        let storeKit = sources.filter { file in
            ["Product.products(", "Transaction.updates", "Transaction.unfinished", ".purchase(", "import StoreKit"]
                .contains { file.text.contains($0) }
        }
        XCTAssertEqual(storeKit.map(\.path), ["HEXMobile/Tell/TellTipJarStore.swift"])

        let opensJar = sources.filter { $0.text.contains("TellTipJarView(") && !$0.path.hasSuffix("TellTipJarView.swift") }
        XCTAssertEqual(opensJar.map(\.path), ["HEXMobile/Tell/TellSettingsSheet.swift"], "not in onboarding, keyboard or a popup")

        let touchesShared = sources.filter {
            $0.text.contains("TellTipJarStore.shared") || $0.text.contains("TellTipJarView(store: .shared")
        }
        XCTAssertEqual(touchesShared.map(\.path), ["HEXMobile/Tell/TellSettingsSheet.swift"], "the jar's store exists only once its sheet opens")
        let launch = try XCTUnwrap(sources.first { $0.path == "HEXMobile/HEXMobileApp.swift" })
        XCTAssertFalse(launch.text.contains("TellTipJar"), "nothing of the jar at launch")
    }
}

// MARK: - Real StoreKit 2 (local configuration)

/// Start local StoreKit when XCTest loads the bundle. Late setup can load Xcode prices
/// but still send the first purchase to an interactive sandbox sign-in.
final class TellTestBundle: NSObject {
    private static let storeKit = Result {
        let url = Bundle(for: TellTestBundle.self).url(forResource: "TellTipJar", withExtension: "storekit")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("TellTipJar.storekit")
        return try SKTestSession(contentsOf: url)
    }

    override init() {
        super.init()
        _ = Self.storeKit
    }

    static func resetStoreKit() throws -> SKTestSession {
        let session = try storeKit.get()
        session.resetToDefaultState()
        session.disableDialogs = true
        session.askToBuyEnabled = false
        session.locale = Locale(identifier: "de_DE")
        session.storefront = "DEU"
        session.clearTransactions()
        return session
    }
}

/// The real StoreKit client against `TellTipJar.storekit` in a local `SKTestSession`: no App
/// Store, no network, the same `Product`, `purchase()` and `VerificationResult` as shipping.
@MainActor
final class TellTipJarStoreKitTests: XCTestCase {
    private var session: SKTestSession!
    /// Someone taps StoreKit's own sheets and alerts on the simulator.
    static var interactive: Bool { ProcessInfo.processInfo.environment["TELL_STOREKIT_INTERACTIVE"] == "1" }

    override func setUp() async throws {
        session = try TellTestBundle.resetStoreKit()
    }

    override func tearDown() async throws {
        try await session.setSimulatedError(nil, forAPI: StoreKitLoadProductsAPI())
        try await session.setSimulatedError(nil, forAPI: StoreKitPurchaseAPI())
        try await session.setSimulatedError(nil, forAPI: StoreKitVerificationAPI())
        session.askToBuyEnabled = false
        session.clearTransactions()
        session = nil
    }

    private func loadedStore() async throws -> TellTipJarStore {
        let store = TellTipJarStore(client: TellStoreKitTipClient())
        await store.loadIfNeeded()
        guard case .ready(let offers) = store.catalog else {
            throw StoreDown()
        }
        XCTAssertEqual(offers.map(\.tier), [.small, .medium, .large])
        return store
    }

    private func unfinishedIDs() async -> [String] {
        var ids: [String] = []
        for await result in Transaction.unfinished {
            switch result {
            case .verified(let transaction), .unverified(let transaction, _): ids.append(transaction.productID)
            }
        }
        return ids
    }

    func testLoadsTheThreeTipsWithTheirStorePrices() async throws {
        let store = try await loadedStore()
        guard case .ready(let offers) = store.catalog else { return XCTFail() }
        let prices = offers.map(\.displayPrice)
        XCTAssertEqual(prices.count, 3)
        for (price, amount) in zip(prices, ["2,99", "5,99", "14,99"]) {
            XCTAssertTrue(price.contains(amount) && price.contains("€"), "German store price: \(price)")
        }
    }

    func testAVerifiedPurchaseIsFinishedAndThanked() async throws {
        let store = try await loadedStore()
        await store.buy(.small)
        XCTAssertEqual(store.purchase, .thanked)
        XCTAssertEqual(store.thanks, 1)
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [TellTipTier.small.rawValue])
        let unfinished = await unfinishedIDs()
        XCTAssertEqual(unfinished, [], "the consumable is finished")

        // A consumable can be given again.
        store.sheetAppeared()
        await store.buy(.small)
        XCTAssertEqual(store.purchase, .thanked)
        XCTAssertEqual(session.allTransactions().count, 2)
        XCTAssertEqual(Set(session.allTransactions().map(\.identifier)).count, 2)
        XCTAssertEqual(store.thanks, 2)
        let afterSecond = await unfinishedIDs()
        XCTAssertEqual(afterSecond, [], "both consumables are finished")
    }

    func testAnUnverifiedPurchaseStaysUnfinished() async throws {
        let store = try await loadedStore()
        try await session.setSimulatedError(.verification(.invalidSignature), forAPI: StoreKitVerificationAPI())
        await store.buy(.medium)
        XCTAssertEqual(store.purchase, .failed(.unverified))
        XCTAssertEqual(store.thanks, 0)
        try await session.setSimulatedError(nil, forAPI: StoreKitVerificationAPI())
        let unfinished = await unfinishedIDs()
        XCTAssertEqual(unfinished, [TellTipTier.medium.rawValue], "never finished")
    }

    /// Cancelling needs StoreKit's own purchase sheet and a tap on its cancel button (a simulated
    /// `userCancelled` arrives as `StoreKitError.unknown`), so it runs with `TELL_STOREKIT_INTERACTIVE=1`.
    func testCancellingIsSilent() async throws {
        try XCTSkipUnless(Self.interactive, "needs a tap on StoreKit's purchase sheet")
        session.disableDialogs = false
        let store = try await loadedStore()
        await store.buy(.large)
        XCTAssertEqual(store.purchase, .idle, "no error, no hint")
        XCTAssertEqual(store.thanks, 0)
        XCTAssertEqual(session.allTransactions().count, 0)
    }

    /// StoreKit answers a failed purchase with its own „Unable to Complete Purchase“ alert, even
    /// with dialogs disabled, and `purchase()` returns only once someone taps OK. So this runs
    /// with `TELL_STOREKIT_INTERACTIVE=1`; the scripted client covers the path headless.
    func testAFailedPurchaseSaysSo() async throws {
        try XCTSkipUnless(Self.interactive, "needs a tap on StoreKit's alert")
        let store = try await loadedStore()
        try await session.setSimulatedError(.purchase(.productUnavailable), forAPI: StoreKitPurchaseAPI())
        await store.buy(.small)
        XCTAssertEqual(store.purchase, .failed(.failed))
        XCTAssertEqual(session.allTransactions().count, 0)
    }

    func testAFailedLoadSaysSoAndRetryLoads() async throws {
        try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: StoreKitLoadProductsAPI())
        let store = TellTipJarStore(client: TellStoreKitTipClient())
        await store.loadIfNeeded()
        XCTAssertEqual(store.catalog, .unavailable)

        try await session.setSimulatedError(nil, forAPI: StoreKitLoadProductsAPI())
        await store.retry()
        guard case .ready(let offers) = store.catalog else { return XCTFail("retry loads: \(store.catalog)") }
        XCTAssertEqual(offers.count, 3)
    }

    func testAskToBuyIsPendingThenFinishedOnApproval() async throws {
        let store = try await loadedStore()
        session.askToBuyEnabled = true
        await store.buy(.medium)
        XCTAssertEqual(store.purchase, .pending)

        let asked = try XCTUnwrap(session.allTransactions().first { $0.productIdentifier == TellTipTier.medium.rawValue })
        try session.approveAskToBuyTransaction(identifier: asked.identifier)
        await settle { store.purchase == .thanked }
        XCTAssertEqual(store.purchase, .thanked, "the approved tip arrives through Transaction.updates")
        let unfinished = await unfinishedIDs()
        XCTAssertEqual(unfinished, [])
    }
}

// MARK: - Proof

/// Light and dark render of the open jar with real StoreKit prices from the local configuration,
/// in German. Kept as attachments and, when `TELL_PROOF_DIR` is set, written there as PNG.
@MainActor
final class TellTipJarProofRenderTests: XCTestCase {
    func testOpenJarRendersAllThreeTipsLightAndDark() async throws {
        let session = try TellTestBundle.resetStoreKit()
        defer { session.clearTransactions() }

        let store = TellTipJarStore(client: TellStoreKitTipClient())
        await store.loadIfNeeded()
        guard case .ready(let offers) = store.catalog else {
            throw StoreDown()
        }
        XCTAssertEqual(offers.count, 3)

        let app = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(app.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        for (width, height, dark) in [(375, 812, false), (375, 812, true), (402, 874, false), (402, 874, true)] {
            let host = UIHostingController(rootView: TellTipJarView(store: store, copy: TellTipJarCopy(bundle: de)))
            let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
            let container = UIViewController()
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = container
            container.addChild(host)
            container.view.addSubview(host.view)
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            host.didMove(toParent: container)
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(600))

            let bounds = host.view.bounds
            XCTAssertEqual(bounds.width, CGFloat(width))
            XCTAssertEqual(bounds.height, CGFloat(height))
            let mode = dark ? "dark" : "light"
            try capture(host.view, name: "tipjar-sheet-\(mode)-\(width)")
            XCTAssertEqual(store.purchase, .idle, "rendering buys nothing")
            XCTAssertEqual(session.allTransactions().count, 0)

            if width == 402 && dark {
                await store.buy(.medium)
                XCTAssertEqual(store.purchase, .thanked)
                try await Task.sleep(for: .milliseconds(700))
                try capture(host.view, name: "tipjar-thanks-dark")
                window.overrideUserInterfaceStyle = .light
                try await Task.sleep(for: .milliseconds(400))
                try capture(host.view, name: "tipjar-thanks-light")
                XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [TellTipTier.medium.rawValue])
            }
        }
    }

    private func capture(_ view: UIView, name: String) throws {
        let bounds = view.bounds
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["TELL_PROOF_DIR"], let data = image.pngData() {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }
}
