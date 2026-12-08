import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Renders a crisp, scan-ready QR code for a `tell-sync://v1/…` pairing URI.
struct TellQRCodeView: View {
    let payload: String
    var size: CGFloat = 176

    var body: some View {
        Group {
            if let image = Self.generateQRCode(from: payload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode")
                    .font(.largeTitle)
                    .foregroundStyle(HexTheme.textMuted)
            }
        }
        .frame(width: size, height: size)
        .padding(12)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityLabel("Tell-Sync QR-Code")
    }

    private static func generateQRCode(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Camera sheet for scanning the Mac's `tell-sync://v1/…` QR code via `AVCaptureSession`.
struct TellQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (String) -> Void

    @State private var cameraUnavailableMessage: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let message = cameraUnavailableMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 44))
                            .foregroundStyle(.white.opacity(0.8))
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                } else {
                    TellQRScannerRepresentable(
                        onCode: { code in
                            onScan(code)
                            dismiss()
                        },
                        onUnavailable: { message in
                            cameraUnavailableMessage = message
                        }
                    )
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.white.opacity(0.85), lineWidth: 2)
                            .frame(width: 240, height: 240)
                        Spacer()
                        Text("QR-Code aus Tell auf dem Mac in den Rahmen halten.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.bottom, 32)
                    }
                }
            }
            .navigationTitle("QR-Code scannen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}

private struct TellQRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCode = onCode
        vc.onUnavailable = onUnavailable
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

@MainActor
private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onUnavailable: ((String) -> Void)?

    private final class SessionBox: @unchecked Sendable {
        let session: AVCaptureSession
        init(_ session: AVCaptureSession) { self.session = session }
    }

    private let sessionBox = SessionBox(AVCaptureSession())
    private var session: AVCaptureSession { sessionBox.session }
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didDeliver = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        checkPermissionAndStart()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    private func checkPermissionAndStart() {
        #if targetEnvironment(simulator)
        onUnavailable?("Im Simulator ist keine Kamera verfügbar. Füge stattdessen den tell-sync://-Link oder die 12 Wörter ein.")
        return
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onUnavailable?("Kamerazugriff in den iOS-Einstellungen erlauben oder 12 Wörter direkt einfügen.")
                    }
                }
            }
        default:
            onUnavailable?("Kamerazugriff ist deaktiviert. Erlaube die Kamera in den iOS-Einstellungen oder füge die 12 Wörter ein.")
        }
        #endif
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onUnavailable?("Kamera konnte nicht gestartet werden. Füge die 12 Wörter direkt ein.")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onUnavailable?("QR-Scanner konnte nicht gestartet werden.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        let box = sessionBox
        DispatchQueue.global(qos: .userInitiated).async {
            box.session.startRunning()
        }
    }

    private func stopSession() {
        guard session.isRunning else { return }
        let box = sessionBox
        DispatchQueue.global(qos: .userInitiated).async {
            box.session.stopRunning()
        }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue,
              !value.isEmpty else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !self.didDeliver else { return }
            self.didDeliver = true
            self.stopSession()
            self.onCode?(value)
        }
    }
}
