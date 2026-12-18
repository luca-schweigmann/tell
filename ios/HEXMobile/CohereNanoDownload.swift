import Foundation
import Observation

/// Settings › Dictation › Model: Cohere Transcribe 2.0 Nano: gets it onto the iPhone beside the
/// engine Tell dictates with meanwhile. The transfer is `ParakeetUltraDownload`'s, given Cohere's
/// files: resumed from `.partial` files, each checked against its digest and only then moved into
/// place, retried after a drop or a stall, on Wi-Fi unless mobile data was allowed
/// (`SpeechModelDownloadNetwork`). This adds the `.downloading` marker, which keeps a part-way
/// folder from ever being loaded, and says what's going on in Cohere's words.
@MainActor
@Observable
final class CohereNanoDownload {
    let transfer: ParakeetUltraDownload
    /// Called once every file is on disk and the marker is gone.
    @ObservationIgnored var onDownloaded: (@MainActor () -> Void)?
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let files: [CohereNanoModel.File]

    init(
        directory: URL = CohereNanoModel.directory,
        files: [CohereNanoModel.File] = CohereNanoModel.files,
        base: String = CohereNanoModel.baseURL,
        session: URLSession = ParakeetUltraDownload.makeSession(),
        stallLimit: Duration = ParakeetUltraDownload.stallLimit,
        backoff: @escaping (Int) -> Int = ParakeetUltraDownload.backoff
    ) {
        self.directory = directory
        self.files = files
        transfer = ParakeetUltraDownload(
            directory: directory,
            files: files,
            base: base,
            session: session,
            stallLimit: stallLimit,
            backoff: backoff,
            failureMessage: { CohereNanoDownload.message(for: $0) }
        )
        transfer.onDownloaded = { [weak self] in
            guard let self else { return }
            CohereNanoModel.clearDownloading(self.directory)
            self.onDownloaded?()
        }
    }

    var mayDownload: @MainActor () -> Bool {
        get { transfer.mayDownload }
        set { transfer.mayDownload = newValue }
    }

    var state: ParakeetUltraDownload.State { transfer.state }
    var isRunning: Bool { transfer.isRunning }
    var isFailed: Bool { transfer.isFailed }

    var isDownloaded: Bool {
        CohereNanoModel.hasCachedModel(in: directory, files: files)
    }

    /// Starts, or resumes from what's on disk; off Wi-Fi without Use mobile data it waits.
    func start() {
        guard !isDownloaded else { return }
        CohereNanoModel.markDownloading(directory)
        transfer.start()
    }

    func restart() {
        CohereNanoModel.markDownloading(directory)
        transfer.restart()
    }

    func stop() async { await transfer.stop() }
    func loading() { transfer.loading() }
    func dropLoad() { transfer.dropLoad() }
    func settle() { transfer.settle() }
    func fail(_ message: String) { transfer.fail(message) }
    func connectionChanged() { transfer.connectionChanged() }
    func appMovedToBackground() { transfer.appMovedToBackground() }
    func appBecameActive() { transfer.appBecameActive() }

    /// "529.8 MB", kept on one line.
    nonisolated static var downloadSize: String {
        ParakeetUltraDownload.size(CohereNanoModel.totalBytes)
    }

    nonisolated static func message(for error: Error) -> String {
        if ParakeetUltraDownload.isOutOfSpace(error) {
            return String(localized: "The offline model needs \(downloadSize) of free space. Free some up, then try again.")
        }
        if error is StallWatch.Stalled || error is URLError {
            return String(localized: "The offline model's download stopped. Check your connection and try again.")
        }
        switch error as? ParakeetUltraModel.DownloadError {
        case .badStatus(429):
            return String(localized: "Hugging Face is limiting downloads right now. Try again in a few minutes.")
        case .badStatus(let status):
            return String(localized: "The offline model didn't download (error \(status)). Try again later.")
        case .corrupt:
            return String(localized: "Part of the offline model arrived damaged. Try again.")
        case nil:
            return String(localized: "The offline model didn't download. Try again.")
        }
    }

    /// What Tell says about it, or nil while there's nothing to say.
    var status: String? {
        switch state {
        case .idle:
            nil
        case .downloading(let bytes):
            String(localized: "Downloading the offline model: \(ParakeetUltraDownload.size(bytes)) of \(ParakeetUltraDownload.size(transfer.total))")
        case .waiting(_, let seconds?):
            String(localized: "The offline model's download stopped. Trying again in \(seconds) s.")
        case .waiting(_, nil):
            String(localized: "The offline model's download resumes when you open Tell.")
        case .loading:
            String(localized: "Getting the offline model ready")
        case .failed(let message):
            message
        case .waitingForWiFi:
            String(localized: "Downloads on Wi-Fi.")
        }
    }
}
