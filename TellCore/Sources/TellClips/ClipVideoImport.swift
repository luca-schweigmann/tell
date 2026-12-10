import AVFoundation
import CoreGraphics
import Foundation
import TellCore

/// Eine fertige lokale Videodatei (etwa `video.mp4` eines Meetings) als Clip-Paket im `ClipStore` ablegen, damit sie in
/// Verlauf und Editor geschnitten werden kann. Die Quelle bleibt unverändert liegen (Kopie), Siegel und Profil kommen aus
/// dem Store wie bei jeder Aufnahme.
public enum ClipVideoImport {
    public enum ImportError: Error, Equatable, CustomStringConvertible {
        /// Das Profil sperrt den Weg (POINT/Kunde): nichts wird kopiert
        case blocked(MeetingPrivacyProfile)
        case missingVideo
        case unreadable(String)
        public var description: String {
            switch self {
            case .blocked(let p): "Das Profil \(p.rawValue) lässt kein Video in Clips zu."
            case .missingVideo: "Die Videodatei liegt nicht mehr auf diesem Mac."
            case .unreadable(let s): "Video nicht lesbar: \(s)"
            }
        }
    }

    /// `profile` ist das Profil des Meetings und wird das des Clips. Gesperrte Profile (`canExportVideoToClips == false`)
    /// werfen, bevor etwas gelesen oder kopiert wird.
    public static func importVideo(at source: URL, profile: MeetingPrivacyProfile, title: String?, createdAt: Date = Date(),
                                   store: ClipStore = .standard) async throws -> ClipPackage {
        guard profile.canExportVideoToClips else { throw ImportError.blocked(profile) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw ImportError.missingVideo }
        let asset = AVURLAsset(url: source)
        let duration: Double, size: CGSize, rate: Float, hasAudio: Bool
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ImportError.unreadable("keine Videospur") }
            duration = try await asset.load(.duration).seconds
            size = try await track.load(.naturalSize)
            rate = try await track.load(.nominalFrameRate)
            hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        } catch let e as ImportError {
            throw e
        } catch {
            throw ImportError.unreadable(error.localizedDescription)
        }
        guard duration.isFinite, duration > 0 else { throw ImportError.unreadable("Länge 0") }

        let id = UUID()
        let partial = try store.makePartial(id: id, profile: profile)
        do {
            try fm.copyItem(at: source, to: partial.appendingPathComponent(ClipPackage.videoName))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 960, height: 540)
            if let image = try? await gen.image(at: CMTime(seconds: min(ClipRecordingSession.thumbnailAt, duration / 2), preferredTimescale: 600)).image {
                ClipThumbnail.writeJPEG(image, to: partial.appendingPathComponent(ClipPackage.thumbnailName))
            }
            var manifest = ClipManifest(id: id, createdAt: createdAt, duration: duration, pixelWidth: Int(size.width), pixelHeight: Int(size.height),
                                        fps: Int(rate.rounded()) > 0 ? Int(rate.rounded()) : 24,
                                        source: .window(windowID: 0, title: title ?? "", bundleID: nil),
                                        audio: ClipAudio(microphone: hasAudio, systemAudio: false), profile: profile, state: .ready,
                                        transcript: .none, title: title)
            manifest.trim = ClipTrim(duration: duration)
            return try store.finalize(partial: partial, manifest: manifest)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }
}
