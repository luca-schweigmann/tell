#if DEBUG
import Foundation

/// Debug builds only, never in a Release build (`scripts/check-release-audio.sh`): while the QA
/// host keeps `qa-audio-input.wav` in the App Group, Tell hears that file instead of the
/// microphone, in the keyboard and in the app. Without it an automated test records the room.
///
/// The microphone stays closed as long as the file is there, even if the file can't be read: the
/// capture then fails rather than falling back to it.
nonisolated enum DebugAudioInput {
    enum Listener: String { case keyboard, app }
    struct Unreadable: Error {}

    private static let group = "group.app.usetell.tell"
    /// A file left by a test that ended long ago doesn't count.
    private static let lifetime: TimeInterval = 30 * 60

    /// Unit tests put their own file here.
    nonisolated(unsafe) static var url = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: group)?
        .appendingPathComponent("qa-audio-input.wav")

    static var isOn: Bool { writtenAt.map { abs($0.timeIntervalSinceNow) < lifetime } ?? false }

    private static var writtenAt: Date? {
        guard let url else { return nil }
        return try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    /// Tell says that it will use the file. A Release build never does, so a test that waits for
    /// `isReady` before it dictates can't record the room with one.
    static func noteReady(_ listener: Listener) {
        guard isOn, !isReady(listener) else { return }
        UserDefaults(suiteName: group)?.set(Date().timeIntervalSince1970, forKey: key(listener))
    }

    static func isReady(_ listener: Listener) -> Bool {
        guard isOn, let writtenAt else { return false }
        return UserDefaults(suiteName: group)?.double(forKey: key(listener)) ?? 0 >= writtenAt.timeIntervalSince1970
    }

    private static func key(_ listener: Listener) -> String { "qa.audioInputReady.\(listener.rawValue)" }

    /// Makes the keyboard's capture page take the file for the microphone. Everything after
    /// `getUserMedia` (the audio graph, the stop, the hand-over) runs as it does for real.
    static func pageScript() -> String {
        let audio = url.flatMap { try? Data(contentsOf: $0) }?.base64EncodedString() ?? ""
        return """
        {
          const bytes = Uint8Array.from(atob("\(audio)"), c => c.charCodeAt(0));
          navigator.mediaDevices.getUserMedia = async () => {
            if (!bytes.length) throw new DOMException("No test audio", "NotReadableError");
            const c = new AudioContext(), out = c.createMediaStreamDestination();
            // Keep the wrapper: WebKit may collect `out.stream`'s wrapper across an await and hand
            // back a fresh one without `replayTestSentence` (seen on the iPhone 13, test46).
            const stream = out.stream;
            const sentence = await c.decodeAudioData(bytes.buffer.slice(0));
            let source;
            stream.replayTestSentence = () => {
              if (source) { source.stop(); source.disconnect(); }
              source = c.createBufferSource();
              source.buffer = sentence;
              source.connect(out);
              source.start();
            };
            await c.resume();
            stream.replayTestSentence();
            const track = stream.getAudioTracks()[0], stop = track.stop.bind(track);
            track.stop = () => { stop(); c.close().catch(() => {}); };
            return stream;
          };
          // Injected once per tap. A warm start skips getUserMedia entirely.
          if (typeof held !== "undefined" && bytes.length) held?.replayTestSentence?.();
          0;
        }
        """
    }
}
#endif
