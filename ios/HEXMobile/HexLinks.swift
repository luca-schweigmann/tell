import SafariServices
import UIKit

/// Tell's web pages for the iPhone app.
enum HexLinks {
    static let site = URL(string: "https://usetell.app")!
    static let privacyPolicy = site.appending(path: "datenschutz")
}

/// Opens a web page in Safari inside Tell (`SFSafariViewController`), over whatever is showing.
@MainActor
enum SafariSheet {
    static func present(_ url: URL) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        let controller = SFSafariViewController(url: url)
        top.present(controller, animated: true)
    }
}
