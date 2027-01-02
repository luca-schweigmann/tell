import AVFAudio
import Foundation
import UIKit
import WebKit
#if TELL_KEYBOARD_TESTS
@testable import Tell
#endif

/// Page wall times for the cached input choice, microphone request and audio graph.
struct CaptureSteps {
    var listedAt: TimeInterval?
    var openedAt: TimeInterval?
    var microphoneAt: TimeInterval?
    var audioAt: TimeInterval?
    /// The page reused the microphone it held after the last dictation (`KeyboardMicHold`)
    /// instead of asking getUserMedia again.
    var fromHeldMicrophone = false
}

/// Apple's Lockdown Mode disables WebKit's microphone capture and Web Audio / AudioWorklet.
/// The capture page reports that as a `LockdownModeError`, and the keyboard shows the reason
/// and what helps instead of a raw WebKit type error.
nonisolated enum KeyboardLockdownMode {
    static let errorPrefix = "LockdownModeError"
    static let message = String(
        localized: "Lockdown Mode keeps the keyboard from using the microphone. Turn it off for Tell in Settings › Privacy & Security › Lockdown Mode, or dictate in the Tell app."
    )

    static func isBlocked(_ detail: String) -> Bool {
        if detail.hasPrefix(errorPrefix) || detail.contains(errorPrefix) { return true }
        let lowered = detail.lowercased()
        return lowered.contains("lockdown mode")
    }

    static func userMessage(for detail: String) -> String? {
        isBlocked(detail) ? message : nil
    }

    /// Lockdown Mode turned off since, for the iPhone or for Tell alone: the keyboard dictates by
    /// itself again. While it can't, no capture page loads that would find out.
    @MainActor
    static func forgetIfTurnedOff() {
        let known = KeyboardCaptureAvailability()
        guard known.isUnavailable,
              !WKWebViewConfiguration().defaultWebpagePreferences.isLockdownModeEnabled else { return }
        known.forget()
    }
}

/// One in-keyboard start, from the Hex key's touch-down (or the start call without one) to
/// the first audio, as one probe log line. Times are wall clock, so a web view or page made
/// before the touch reads negative.
@MainActor
struct CaptureTimeline {
    let pressedAt: TimeInterval
    let requestedAt: TimeInterval
    private var stages: [(String, TimeInterval?)] = []
    private var sampleRate = 48_000.0

    init(pressedAt: TimeInterval, requestedAt: TimeInterval) {
        self.pressedAt = pressedAt
        self.requestedAt = requestedAt
    }

    mutating func noteStarted(capture: KeyboardWebCapture, steps: CaptureSteps, sampleRate: Double) {
        self.sampleRate = max(8_000, sampleRate)
        stages = [
            ("start", requestedAt),
            ("web view", capture.createdAt),
            ("page", capture.loadedAt),
            ("script", capture.scriptAt),
            ("devices", steps.listedAt),
            (steps.fromHeldMicrophone ? "held microphone" : "getUserMedia", steps.openedAt),
            ("microphone", steps.microphoneAt),
            ("audio", steps.audioAt),
            ("started", Date().timeIntervalSince1970),
        ]
    }

    /// Worklet quantum and fallback buffer have different durations. Use the actual mono PCM.
    func firstBuffer(at time: TimeInterval, frames: Int) -> String {
        let bufferSeconds = Double(frames) / sampleRate
        func ms(_ t: TimeInterval?) -> String {
            guard let t else { return "-" }
            let value = Int(((t - pressedAt) * 1000).rounded())
            return value >= 0 ? "+\(value)" : "\(value)"
        }
        let steps = (stages + [("first buffer", time)]).map { "\($0.0) \(ms($0.1))" }.joined(separator: ", ")
        return "first audio \(ms(time - bufferSeconds)) ms after touch-down (\(steps))"
    }
}

/// A Hex-key start through a warm Hex session (Keep mic warm): from touch-down to Hex's
/// recorder running, logged once the keyboard sees it.
struct WarmStartTimeline {
    let jobID: String
    let pressedAt: TimeInterval
    let sentAt: TimeInterval

    /// Logs and returns true once the snapshot shows this job recording, or gives up after 10 s.
    func observe(_ snapshot: KeyboardSnapshot, now: TimeInterval) -> Bool {
        if snapshot.state == .recording, snapshot.jobID == jobID {
            func ms(_ t: TimeInterval?) -> String { t.map { "+\(Int((($0 - pressedAt) * 1000).rounded()))" } ?? "-" }
            KeyboardProbeLog.shared.write(
                "warm start: recorder running \(ms(snapshot.recordingStartedAt)) ms after touch-down (sent \(ms(sentAt)), seen \(ms(now)))"
            )
            return true
        }
        return now - sentAt > 10
    }
}

@MainActor
final class KeyboardWebCapture: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Event {
        case started(sampleRate: Double, device: String, steps: CaptureSteps)
        case samples(Data, peak: Float)
        /// The page's audio context or microphone track changed (`KeyboardCapturePageState`).
        case state(KeyboardCapturePageState)
        case stopped
        /// The page has stopped its tracks and suspended or closed its audio context.
        case audioClosed
        case loaded
        case failed(String)
        case processTerminated
    }

    /// Deliver the first worklet quantum immediately, then batch 256-sample PCM chunks for
    /// the bridge (16 ms at 16 kHz) so holds start and drain with minimal latency.
    static let processorFrames = 256

    var onEvent: ((Event) -> Void)?
    // Fence messages already queued by a previous capture before replacing its callback.
    private var captureNumber = 0

    func bindCapture(_ handler: @escaping (Event) -> Void) {
        captureNumber += 1
        onEvent = handler
    }

    private let webView: WKWebView
    private var isLoaded = false
    private var startWhenLoaded = false
    /// When the web view was made, its page loaded and the page last asked to start (wall clock).
    let createdAt = Date().timeIntervalSince1970
    private(set) var loadedAt: TimeInterval?
    private(set) var scriptAt: TimeInterval?

    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakMessageHandler(self), name: "hex")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
        host.addSubview(webView)
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard.hex.local/"))
    }

    private var microphone: String?
    private var builtInFallback = true
    private var voiceIsolation = false
    /// A media capture permission prompt may be granted only while this capture page is
    /// actually starting or recording a dictation (not for any arbitrary page or frame).
    private var captureRequested = false

    /// Records from the input labelled `microphone` (`KeyboardLocalDictation.microphone(for:)`),
    /// else, with `builtInFallback`, the iPhone's own microphone, else WebKit's default.
    /// With `voiceIsolation` (Labs › Voice isolation) the page asks WebKit for echo
    /// cancellation and noise suppression, as iOS's voice processing does; off it asks for
    /// neither, exactly as before.
    func start(microphone: String?, builtInFallback: Bool, voiceIsolation: Bool) {
        self.microphone = microphone
        self.builtInFallback = builtInFallback
        self.voiceIsolation = voiceIsolation
        if webView.configuration.defaultWebpagePreferences.isLockdownModeEnabled {
            KeyboardProbeLog.shared.write("capture: Lockdown Mode is on")
            KeyboardCaptureAvailability().record(available: false)
            onEvent?(.failed("\(KeyboardLockdownMode.errorPrefix): Lockdown Mode is enabled"))
            return
        }
        captureRequested = true
        guard isLoaded else {
            startWhenLoaded = true
            return
        }
        #if DEBUG
        if DebugAudioInput.isOn { webView.evaluateJavaScript(DebugAudioInput.pageScript()) }
        #endif
        scriptAt = Date().timeIntervalSince1970
        let label = microphone
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        webView.evaluateJavaScript("hexStart(\(label), \(builtInFallback), \(voiceIsolation), \(captureNumber))")
    }

    func attach(to host: UIView) {
        if webView.superview !== host {
            host.addSubview(webView)
        }
    }

    func detach() {
        startWhenLoaded = false
        captureRequested = false
        releaseHold("keyboard hidden")
        webView.removeFromSuperview()
    }

    /// With `holdingFor` above zero the page parks its live graph and 200 ms ring that long
    /// once the dictation is drained (`KeyboardMicHold`), so the next start skips getUserMedia.
    /// A stop with nothing running closes a held microphone.
    func stop(holdingFor seconds: TimeInterval = 0) {
        startWhenLoaded = false
        captureRequested = false
        let ms = max(0, Int((seconds * 1000).rounded()))
        holdRequested = ms > 0
        webView.evaluateJavaScript("hexStop(\(ms))")
    }

    // A close can arrive while the last worklet buffer is still draining.
    private var holdRequested = false

    /// Whether the page is holding the microphone open between dictations (or was just asked
    /// to). Used by the stop path to skip waiting for `.audioClosed` while the track stays live.
    var isHoldingMicrophone: Bool { holdRequested || holdsMicrophoneUntil != nil }

    /// Until when the page holds the microphone open between dictations, nil when it doesn't.
    private(set) var holdsMicrophoneUntil: TimeInterval?
    /// The hold began or ended (`holdsMicrophoneUntil`).
    var onHoldChange: (() -> Void)?

    /// Closes a held microphone at once; the page confirms with "released".
    func releaseHold(_ reason: String) {
        guard holdRequested || holdsMicrophoneUntil != nil else { return }
        holdRequested = false
        captureRequested = false
        holdsMicrophoneUntil = nil
        let why = (try? JSONEncoder().encode(reason)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        webView.evaluateJavaScript("hexRelease(\(why))")
        KeyboardProbeLog.shared.write("microphone hold ended: \(reason)")
        onHoldChange?()
    }

    private func noteHold(_ body: [String: Any]) {
        if body["type"] as? String == "held", let ms = body["ms"] as? Double, ms > 0 {
            holdRequested = false
            holdsMicrophoneUntil = Date().timeIntervalSince1970 + ms / 1000
            // The keyboard hid while the page was still deciding: nobody would see it.
            guard webView.superview != nil else { return releaseHold("keyboard already hidden") }
            KeyboardProbeLog.shared.write("microphone held \(Int(ms / 1000)) s after the dictation")
        } else {
            let wasHeld = holdsMicrophoneUntil != nil
            holdsMicrophoneUntil = nil
            if wasHeld { KeyboardProbeLog.shared.write("microphone hold ended in the page: \((body["reason"] as? String) ?? "unknown")") }
        }
        onHoldChange?()
    }

    #if targetEnvironment(simulator)
    func evaluate(_ script: String) {
        webView.evaluateJavaScript(script)
    }
    #endif

    /// Takes the web view out of the keyboard, after its content process ended, so it doesn't
    /// stay behind next to the new one the next dictation makes.
    func tearDown() {
        releaseHold("capture torn down")
        onHoldChange = nil
        onEvent = nil
        startWhenLoaded = false
        captureRequested = false
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "hex")
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        loadedAt = Date().timeIntervalSince1970
        onEvent?(.loaded)
        if startWhenLoaded {
            startWhenLoaded = false
            start(
                microphone: microphone,
                builtInFallback: builtInFallback,
                voiceIsolation: voiceIsolation
            )
        } else if captureNumber == 0 {
            webView.evaluateJavaScript("hexPrepare()")
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        let frameMatches = frame.request.url.map {
            KeyboardCaptureSecurity.isOwnOrigin(
                scheme: $0.scheme ?? "",
                host: $0.host ?? "",
                port: $0.port ?? 0
            )
        } ?? true
        let allowed = webView === self.webView
            && isLoaded
            && frameMatches
            && KeyboardCaptureSecurity.allowsMediaCapture(
                isMicrophone: type == .microphone,
                scheme: origin.`protocol`,
                host: origin.host,
                port: origin.port,
                frameIsMainFrame: frame.isMainFrame,
                captureRequested: captureRequested
            )
        decisionHandler(allowed ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        captureRequested = false
        holdRequested = false
        if holdsMicrophoneUntil != nil {
            holdsMicrophoneUntil = nil
            onHoldChange?()
        }
        onEvent?(.processTerminated)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        // The hold outlives its dictation: whichever capture number, it is this page's.
        if let type = body["type"] as? String, type == "held" || type == "released" {
            noteHold(body)
            return
        }
        // Posted once as the page loads, before any capture asks for the microphone.
        if body["type"] as? String == "capability" {
            let microphone = body["mic"] as? Bool == true, audio = body["audio"] as? Bool == true
            KeyboardCaptureAvailability().record(available: microphone && audio)
            if !microphone || !audio {
                KeyboardProbeLog.shared.write("web capture unavailable: mic=\(microphone) audio=\(audio)")
            }
            return
        }
        guard body["capture"] as? Int == captureNumber,
              let type = body["type"] as? String else { return }
        switch type {
        case "started":
            KeyboardProbeLog.shared.write("audio processor: \((body["worklet"] as? Bool) == true ? "worklet" : "script processor")")
            onEvent?(.started(
                sampleRate: (body["rate"] as? Double) ?? 48_000,
                device: (body["device"] as? String) ?? "unknown",
                steps: CaptureSteps(
                    listedAt: (body["listed"] as? Double).map { $0 / 1000 },
                    openedAt: (body["opened"] as? Double).map { $0 / 1000 },
                    microphoneAt: (body["mic"] as? Double).map { $0 / 1000 },
                    audioAt: (body["audio"] as? Double).map { $0 / 1000 },
                    fromHeldMicrophone: (body["held"] as? Bool) ?? false
                )
            ))
        case "pcm":
            guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else { return }
            onEvent?(.samples(data, peak: Float((body["peak"] as? Double) ?? 0)))
        case "state":
            onEvent?(.state(KeyboardCapturePageState(
                cause: (body["cause"] as? String) ?? "unknown",
                context: (body["context"] as? String) ?? "unknown",
                muted: (body["muted"] as? Bool) ?? false,
                ended: (body["ended"] as? Bool) ?? false,
                at: ((body["at"] as? Double) ?? 0) / 1000
            )))
        case "stopped":
            if body["holding"] as? Bool != true {
                holdRequested = false
                captureRequested = false
            }
            // Fixed labels only: why the page kept or closed the microphone.
            KeyboardProbeLog.shared.write("page stop: hold asked \(Int((body["asked"] as? Double) ?? 0)) ms, drained \((body["drained"] as? Bool) == true), context \((body["context"] as? String) ?? "-"), track \((body["track"] as? String) ?? "-"), holding \((body["holding"] as? Bool) == true)")
            onEvent?(.stopped)
        case "closed":
            captureRequested = false
            onEvent?(.audioClosed)
        case "error":
            captureRequested = false
            onEvent?(.failed((body["message"] as? String) ?? "unknown"))
        default:
            break
        }
    }

    static let page = """
    <!doctype html><meta charset="utf-8"><script>
    let ctx = null, prepared = null, idleContext = null, idleWorklet = false;
    let stream = null, source = null, node = null;
    let running = false, parked = false, parkedKey = "", parkedInfo = null;
    let generation = 0, capture = 0, activeCapture = 0, draining = 0;
    let revive = null, stopping = null, flushResolver = null;
    const waking = new WeakSet();
    // A stop request's hold answer (`hexStop(holdMs)`) and its timer.
    let cancelHold = false, holdTimer = null, holdEndsAt = 0;
    // Capture constraints and the input the live graph was opened with.
    let constraints = null, startKey = "", lastParkInfo = null;
    // For opening the microphone again (`heal`), the next try and its back-off, and the
    // state the keyboard last heard (`report`).
    let mutedAt = 0, reopening = false, nextReopen = 0, backoff = 1000, reported = "";
    // Fallback for a WebKit without AudioWorklet: its own small ring.
    let fallbackRing = null, fallbackWrite = 0, fallbackCount = 0;
    const post = (m, id = capture) => webkit.messageHandlers.hex.postMessage({ ...m, capture: id });
    // Request the recording-capable W3C Audio Session type where supported
    // ("ambient" is playback-only and can block getUserMedia or yield silence).
    // WebKit still owns the actual microphone route and can override the hint.
    let previousType = null;
    function preferMixing() {
      try {
        const session = navigator.audioSession;
        if (!session || !session.type) return;
        if (previousType === null) previousType = session.type;
        session.type = "play-and-record";
      } catch (_) { previousType = null; }
    }
    function restoreSession() {
      if (previousType === null) return;
      try { navigator.audioSession.type = previousType; } catch (_) {}
      previousType = null;
    }
    const release = (s) => {
      if (s) s.getTracks().forEach((t) => t.stop());
    };
    // Neither a stalled module load nor a stalled suspension should strand capture.
    async function completed(task, ms) {
      let timeout;
      try {
        return await Promise.race([
          task.then(() => true),
          new Promise(resolve => { timeout = setTimeout(() => resolve(false), ms); }),
        ]);
      } catch (_) { return false; }
      finally { clearTimeout(timeout); }
    }
    // A processor belongs to one dictation; the context and module survive a final close
    // suspended, and the whole graph survives a hold parked and running.
    const processorFrames = \(KeyboardWebCapture.processorFrames);
    // 48 kHz / 32 kHz (clean multiples of 16 kHz) are decimated in the worklet so only
    // 16 kHz PCM crosses the bridge; odd rates keep the pass-through and Swift resampler.
    const decimatedRate = 16000;
    function decimationFactor(rate) {
      if (!(rate >= decimatedRate * 2)) return 1;
      const factor = Math.round(rate / decimatedRate);
      if (factor < 2 || factor > 16) return 1;
      return Math.abs(rate / decimatedRate - factor) < 1e-6 ? factor : 1;
    }
    const processor = `
      const targetRate = 16000;
      const ringMs = 200;
      function decimationFactor(rate) {
        if (!(rate >= targetRate * 2)) return 1;
        const factor = Math.round(rate / targetRate);
        if (factor < 2 || factor > 16) return 1;
        return Math.abs(rate / targetRate - factor) < 1e-6 ? factor : 1;
      }
      // Symmetric Blackman-windowed sinc low-pass before taking every factor-th sample;
      // 8 * factor input samples half-width keeps the speech band flat and the aliases far down.
      function makeLowpass(factor) {
        const half = 8 * factor;
        const cutoff = 0.45 / factor;
        const taps = new Float32Array(2 * half + 1);
        let total = 0;
        for (let k = -half; k <= half; k++) {
          const x = Math.abs(k) / half;
          const window = 0.42 + 0.5 * Math.cos(Math.PI * x) + 0.08 * Math.cos(2 * Math.PI * x);
          let sinc = 1;
          if (k !== 0) {
            const angle = 2 * Math.PI * cutoff * k;
            sinc = Math.sin(angle) / angle;
          }
          const value = 2 * cutoff * sinc * window;
          taps[k + half] = value;
          total += value;
        }
        for (let i = 0; i < taps.length; i++) taps[i] /= total;
        return taps;
      }
      class TellInput extends AudioWorkletProcessor {
        constructor(options) {
          super();
          this.armed = false;
          this.capture = 0;
          this.first = true;
          this.waitingForSignal = true;
          this.used = 0;
          this.batch = new Float32Array(${processorFrames});
          this.factor = 1;
          this.taps = null;
          this.delay = null;
          this.delayPos = 0;
          this.phase = 0;
          this.out = new Float32Array(${processorFrames});
          const supplied = options && options.processorOptions ? options.processorOptions.sampleRate : 0;
          const rate = typeof supplied === "number" && supplied > 0
            ? supplied
            : (typeof sampleRate === "number" && sampleRate > 0 ? sampleRate : 0);
          if (rate > 0) {
            this.factor = decimationFactor(rate);
            if (this.factor > 1) {
              this.taps = makeLowpass(this.factor);
              this.delay = new Float32Array(this.taps.length);
            }
          }
          const outRate = this.factor > 1 ? targetRate : (rate > 0 ? rate : targetRate);
          this.ringSize = Math.max(1, Math.round(outRate * ringMs / 1000));
          this.ring = new Float32Array(this.ringSize);
          this.ringWrite = 0;
          this.ringCount = 0;
          this.port.onmessage = (event) => {
            const msg = event && event.data;
            const cmd = typeof msg === "string" ? msg : (msg && msg.cmd);
            if (cmd === "arm") this.arm(msg && msg.capture || 0);
            else if (cmd === "park") this.park();
            else if (cmd === "flush") this.flush();
          };
        }
        arm(captureId) {
          this.armed = true;
          this.capture = captureId;
          this.used = 0;
          this.waitingForSignal = true;
          if (this.ringCount > 0) {
            const pre = this.copyRing();
            this.ringWrite = 0;
            this.ringCount = 0;
            this.port.postMessage({ pcm: pre, capture: captureId, pre: true });
            this.first = false;
          } else {
            this.ringWrite = 0;
            this.ringCount = 0;
            this.first = true;
          }
        }
        park() {
          this.armed = false;
          this.used = 0;
          this.ringWrite = 0;
          this.ringCount = 0;
          this.first = true;
          this.waitingForSignal = true;
        }
        flush() {
          if (this.armed) this.sendBatch();
          this.port.postMessage({ flush: true, capture: this.capture });
        }
        postChunk(chunk) {
          if (chunk.length) this.port.postMessage({ pcm: chunk, capture: this.capture });
        }
        sendBatch() {
          if (this.used) this.postChunk(this.batch.subarray(0, this.used));
          this.used = 0;
        }
        writeRing(chunk) {
          const ring = this.ring;
          const size = this.ringSize;
          let write = this.ringWrite;
          let count = this.ringCount;
          for (let i = 0; i < chunk.length; i++) {
            ring[write] = chunk[i];
            write++;
            if (write === size) write = 0;
            if (count < size) count++;
          }
          this.ringWrite = write;
          this.ringCount = count;
        }
        copyRing() {
          const count = this.ringCount;
          const out = new Float32Array(count);
          const size = this.ringSize;
          let index = (this.ringWrite - count + size) % size;
          for (let i = 0; i < count; i++) {
            out[i] = this.ring[index];
            index++;
            if (index === size) index = 0;
          }
          return out;
        }
        decimate(input) {
          if (this.out.length < input.length) this.out = new Float32Array(input.length);
          const taps = this.taps;
          const count = taps.length;
          const delay = this.delay;
          const factor = this.factor;
          let pos = this.delayPos;
          let phase = this.phase;
          let used = 0;
          for (let i = 0; i < input.length; i++) {
            delay[pos] = input[i];
            pos++;
            if (pos === count) pos = 0;
            phase++;
            if (phase === factor) {
              phase = 0;
              let sum = 0;
              let index = pos - 1;
              for (let k = 0; k < count; k++) {
                if (index < 0) index += count;
                sum += taps[k] * delay[index];
                index--;
              }
              this.out[used++] = sum;
            }
          }
          this.delayPos = pos;
          this.phase = phase;
          return this.out.subarray(0, used);
        }
        process(inputs) {
          const input = inputs[0]?.[0];
          if (!input) return true;
          if (!this.armed) {
            const parkedChunk = this.factor > 1 ? this.decimate(input) : input;
            if (parkedChunk.length) this.writeRing(parkedChunk);
            return true;
          }
          // WebKit can start with zeroes. Pass the first non-silent quantum through
          // immediately as well, preserving the preceding silence in the recording.
          const signal = this.waitingForSignal && input.some(x => x <= -1 / 32768 || x >= 1 / 32767);
          if (signal) this.waitingForSignal = false;
          const chunk = this.factor > 1 ? this.decimate(input) : input;
          if (!chunk.length) return true;
          if (this.first || signal) {
            this.sendBatch();
            this.postChunk(chunk);
            this.first = false;
          } else {
            for (let offset = 0; offset < chunk.length;) {
              const count = Math.min(chunk.length - offset, this.batch.length - this.used);
              this.batch.set(chunk.subarray(offset, offset + count), this.used);
              this.used += count;
              offset += count;
              if (this.used === this.batch.length) this.sendBatch();
            }
          }
          return true;
        }
      }
      registerProcessor("tell-input", TellInput);
    `;
    function lockdownError(reason) {
      const error = new Error(reason || "audio capture is unavailable");
      error.name = "LockdownModeError";
      return error;
    }
    function isLockdownError(error) {
      if (!error) return false;
      const name = String(error.name || "");
      const message = String(error.message || error);
      if (name === "LockdownModeError") return true;
      if ((name + " " + message).toLowerCase().includes("lockdown")) return true;
      if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") return true;
      if (typeof AudioContext === "undefined") return true;
      if (name === "SecurityError" && /(audio|media|worklet|microphone|capture|lockdown)/i.test(message)) return true;
      return false;
    }
    function revoke(preparedState) {
      if (!preparedState || preparedState === true || preparedState.revoked) return;
      preparedState.revoked = true;
      try { URL.revokeObjectURL(preparedState.url); } catch (_) {}
    }
    // The module compiles while WebKit opens the microphone, which over music waits for the
    // player's fade. Its 200 ms budget starts only once the graph needs it (`moduleReady`).
    function installProcessor(c) {
      if (!c.audioWorklet || typeof AudioWorkletNode === "undefined") return null;
      let url;
      try {
        url = URL.createObjectURL(new Blob([processor], { type: "text/javascript" }));
        const state = { url, loading: null, error: null, ready: false, revoked: false };
        state.loading = c.audioWorklet.addModule(url).then(() => {
          state.ready = true;
          return true;
        }, (error) => {
          state.error = error;
          throw error;
        });
        state.loading.catch(() => {});
        return state;
      } catch (_) {
        if (url) URL.revokeObjectURL(url);
        return null;
      }
    }
    async function moduleReady(preparedState, ms = 200) {
      if (preparedState === true) return true;
      if (!preparedState) return false;
      if (preparedState.ready) { revoke(preparedState); return true; }
      try {
        const ready = await completed(preparedState.loading, ms);
        if (!ready && isLockdownError(preparedState.error)) {
          throw lockdownError(preparedState.error.message || preparedState.error.name);
        }
        if (ready) preparedState.ready = true;
        return ready;
      } finally { revoke(preparedState); }
    }
    function acquireContext() {
      if (ctx && (ctx.state === "running" || ctx.state === "suspended")) return ctx;
      if (ctx) {
        try { ctx.close(); } catch (_) {}
        ctx = null;
        prepared = null;
      }
      if (idleContext && idleContext.state === "suspended") {
        ctx = idleContext;
        idleContext = null;
        prepared = idleWorklet ? true : installProcessor(ctx);
        idleWorklet = false;
        return ctx;
      }
      if (idleContext) {
        const staleIdle = idleContext;
        idleContext = null;
        idleWorklet = false;
        try { staleIdle.close(); } catch (_) {}
      }
      if (typeof AudioContext === "undefined") return null;
      try {
        ctx = new AudioContext();
        prepared = installProcessor(ctx);
      } catch (_) {
        ctx = null;
        prepared = null;
      }
      return ctx;
    }
    // An autoplaying context makes WebKit itself look like another player to the keyboard.
    // Compile the worklet at page load, but leave rendering stopped until a real capture.
    function warmAudio() {
      if (capture || ctx || typeof AudioContext === "undefined") return;
      try {
        ctx = new AudioContext();
        void ctx.suspend().catch(() => {});
        prepared = installProcessor(ctx);
      } catch (_) {
        try { ctx?.close(); } catch (_) {}
        ctx = null;
        prepared = null;
      }
    }
    const base = { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false };
    // Labs › Voice isolation: WebKit's own voice processing, like iOS's voice modes.
    const isolated = { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: false };
    // Cache labels off the start path. Before permission they may all be blank.
    let inputs = [], revision = 0, learnedBuiltInId = null;
    const builtInPattern = /iphone|ipad|built-in/i;
    const isBuiltInLabel = (label) => builtInPattern.test(label || "");
    async function hexPrepare() {
      warmAudio();
      const request = ++revision;
      try {
        const devices = await navigator.mediaDevices?.enumerateDevices?.();
        if (request === revision && devices) {
          inputs = devices.filter(d => d.kind === "audioinput" && d.label);
          const builtIn = inputs.find(d => isBuiltInLabel(d.label) && d.deviceId);
          if (builtIn) learnedBuiltInId = builtIn.deviceId;
        }
      } catch (_) {}
    }
    if (navigator.mediaDevices?.addEventListener) {
      navigator.mediaDevices.addEventListener("devicechange", () => { inputs = []; hexPrepare(); });
    }
    function chosenMicrophone(label, builtIn) {
      if (label) {
        const exact = inputs.find(d => d.label === label && d.deviceId);
        if (exact) return exact.deviceId;
      }
      if (builtIn) {
        const found = inputs.find(d => isBuiltInLabel(d.label) && d.deviceId);
        if (found) {
          learnedBuiltInId = found.deviceId;
          return found.deviceId;
        }
        if (learnedBuiltInId) return learnedBuiltInId;
      }
      return null;
    }
    function matchesChoice(label, builtIn, trackLabel) {
      if (label) return trackLabel === label;
      if (builtIn) return isBuiltInLabel(trackLabel);
      return true;
    }
    const track = () => stream && stream.getAudioTracks()[0];
    // Tells the keyboard the context's state and the track's whenever either changes, so it
    // doesn't take an interrupted capture's silence for the end of the dictation.
    function report(cause) {
      if (!running || !ctx) return;
      const t = track();
      const state = { context: ctx.state, muted: !!(t && t.muted), ended: !t || t.readyState === "ended" };
      const key = state.context + state.muted + state.ended;
      if (key === reported && cause === "check") return;
      reported = key;
      post({ type: "state", cause, ...state, at: Date.now() });
    }
    function listen(t) {
      t.onmute = () => {
        if (t !== track()) return;
        if (parked && !running) { closeParked("muted"); return; }
        mutedAt = Date.now();
        report("mute");
      };
      t.onunmute = () => { if (t === track() && !parked) report("unmute"); };
      t.onended = () => {
        if (t !== track()) return;
        if (parked && !running) { closeParked("ended"); return; }
        report("ended");
      };
    }
    // iOS gives the audio session to other sounds (a notification, an alarm, a call): WebKit
    // interrupts or suspends the context and mutes the track, may end it, and may leave either
    // so once the sound is over; the page then sends nothing. Every 250 ms: resume a context
    // that isn't running, then open the microphone again for a track that ended or stayed muted
    // 3 s, trying again after 1, 2, 4, then every 8 s. The same dictation carries on.
    function heal() {
      if (!running || !ctx) return;
      report("check");
      if (ctx.state !== "running") {
        if (ctx.state !== "closed") ctx.resume().catch(() => {});
        return;
      }
      const t = track();
      const ended = !t || t.readyState === "ended";
      if (!ended && !(t.muted && Date.now() - mutedAt >= 3000)) return;
      if (reopening || Date.now() < nextReopen) return;
      reopen(ended ? "ended" : "muted");
    }
    async function reopen(why) {
      reopening = true;
      const start = generation;
      report("opening the microphone again, track " + why);
      try {
        const s = await navigator.mediaDevices.getUserMedia(constraints);
        if (start !== generation || !running) return release(s);
        let replacement;
        try {
          replacement = ctx.createMediaStreamSource(s);
          replacement.connect(node);
        } catch (error) {
          release(s);
          throw error;
        }
        const old = stream;
        try { source.disconnect(); } catch (e) {}
        stream = s;
        source = replacement;
        listen(track());
        mutedAt = Date.now();
        if (!track().muted) backoff = 1000;
        release(old);
        report("microphone opened again");
      } catch (error) {
        if (start === generation) report("opening the microphone again failed: " + ((error && error.name) || String(error)));
      } finally {
        if (start === generation) {
          reopening = false;
          nextReopen = Date.now() + backoff;
          backoff = Math.min(8000, backoff * 2);
        }
      }
    }
    function resetFallbackRing(rate) {
      const size = Math.max(1, Math.round(rate * 0.2));
      fallbackRing = new Float32Array(size);
      fallbackWrite = 0;
      fallbackCount = 0;
    }
    function fallbackPush(input) {
      if (!fallbackRing) resetFallbackRing(ctx ? ctx.sampleRate : 16000);
      const size = fallbackRing.length;
      for (let i = 0; i < input.length; i++) {
        fallbackRing[fallbackWrite] = input[i];
        fallbackWrite++;
        if (fallbackWrite === size) fallbackWrite = 0;
        if (fallbackCount < size) fallbackCount++;
      }
    }
    function fallbackTake() {
      if (!fallbackRing || !fallbackCount) return null;
      const out = new Float32Array(fallbackCount);
      const size = fallbackRing.length;
      let index = (fallbackWrite - fallbackCount + size) % size;
      for (let i = 0; i < fallbackCount; i++) {
        out[i] = fallbackRing[index];
        index++;
        if (index === size) index = 0;
      }
      fallbackWrite = 0;
      fallbackCount = 0;
      return out;
    }
    function deliver(input, id) {
      if (!input || !input.length) return;
      if (id !== activeCapture && id !== draining) return;
      if (!running && id !== draining) return;
      const pcm = new Int16Array(input.length);
      let peak = 0;
      for (let i = 0; i < input.length; i++) {
        const s = Math.max(-1, Math.min(1, input[i]));
        peak = Math.max(peak, Math.abs(s));
        pcm[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
      }
      const bytes = new Uint8Array(pcm.buffer);
      let binary = "";
      for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      post({ type: "pcm", data: btoa(binary), peak }, id);
    }
    async function hexStart(label, builtIn, voiceIsolation, number) {
      const requested = generation;
      while (stopping) await stopping;
      if (requested !== generation) return;
      if (running) return;
      capture = number;
      const start = ++generation;
      const stale = () => start !== generation;
      running = true;
      const key = JSON.stringify([label, !!builtIn, !!voiceIsolation]);
      const audio = voiceIsolation ? isolated : base;
      // A parked graph with the same input and voice setting is armed at once, with its
      // 200 ms ring as pre-roll. The microphone is still live and open, so no new getUserMedia.
      if (parked) {
        const kept = track();
        if (parkedKey === key && kept && kept.readyState === "live" && !kept.muted && node && ctx && ctx.state === "running") {
          clearTimeout(holdTimer);
          holdTimer = null;
          holdEndsAt = 0;
          parked = false;
          running = true;
          activeCapture = number;
          draining = 0;
          const info = parkedInfo || lastParkInfo || {};
          const now = Date.now();
          post({ type: "released", reason: "next dictation" }, number);
          const outRate = node.port && decimationFactor(ctx.sampleRate) > 1 ? decimatedRate : ctx.sampleRate;
          post({
            type: "started", rate: outRate, device: kept.label,
            listed: info.listed || now, opened: info.opened || now, mic: info.mic || now,
            audio: now, held: true, worklet: !!node.port,
          }, number);
          if (node.port) {
            node.port.postMessage({ cmd: "arm", capture: number });
          } else {
            const pre = fallbackTake();
            if (pre) deliver(pre, number);
          }
          if (revive) clearInterval(revive);
          revive = setInterval(heal, 250);
          return;
        }
        await closeParked("new start", false);
        if (stale()) return;
      }
      // A hexStop while this start waits (a slide off the Hex key right after touch-down)
      // makes it stale: it releases what it opened instead of going on.
      try {
        if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
          throw lockdownError("navigator.mediaDevices is unavailable");
        }
        if (typeof AudioContext === "undefined" && !ctx) {
          throw lockdownError("Web Audio is unavailable");
        }
        preferMixing();
        let c = acquireContext();
        if (!c) throw lockdownError("Web Audio is unavailable");
        let id = chosenMicrophone(label, builtIn);
        const listed = Date.now();
        const keyValue = key;
        startKey = keyValue;
        let s, wake;
        try {
          const opening = navigator.mediaDevices.getUserMedia({ audio: id ? { ...audio, deviceId: { exact: id } } : audio });
          // Only after requesting the microphone. A suspended context takes several
          // display frames to wake on iPhone, which can overlap the route change.
          if (c.state === "suspended") {
            const pending = c;
            waking.add(pending);
            wake = Promise.resolve().then(() => pending.resume())
              .catch(() => {}).finally(() => waking.delete(pending));
          }
          s = await opening;
        } catch (error) {
          // A route may have changed without a devicechange event. Never retry
          // a permission denial, or revive a cancelled job.
          if (stale() || !id || !["NotFoundError", "OverconstrainedError"].includes(error.name)) throw error;
          inputs = [];
          revision++;
          id = null;
          s = await navigator.mediaDevices.getUserMedia({ audio });
        }
        if (stale()) return release(s);
        stream = s;
        const opened = Date.now();
        const first = s.getAudioTracks()[0];
        // Permission can reveal a previously hidden headset or car microphone. Recheck
        // only if WebKit picked a different input, never on a matching default route.
        if (!id && (label || builtIn) && !matchesChoice(label, builtIn, first.label)) {
          await hexPrepare();
          if (stale()) return;
          id = chosenMicrophone(label, builtIn);
          if (id && first.getSettings().deviceId !== id) {
            stream = null;
            release(s);
            const replacement = await navigator.mediaDevices.getUserMedia({ audio: { ...audio, deviceId: { exact: id } } });
            if (stale()) return release(replacement);
            stream = replacement;
          }
        }
        const actual = track().getSettings().deviceId;
        if (builtIn && isBuiltInLabel(track().label) && actual) learnedBuiltInId = actual;
        constraints = { audio: actual ? { ...audio, deviceId: { ideal: actual } } : audio };
        const mic = Date.now();
        // A fresh context can also stall when WebKit takes audio focus from a
        // player. Recover once, keeping the track, capture number and mic choice.
        // On the ordinary path resume and worklet compilation still overlap.
        c = ctx || c;
        const awake = await completed(wake || c.resume(), 250);
        if (stale()) return;
        if (!awake || c.state !== "running") {
          const old = c;
          try { old.close(); } catch (_) {}
          if (ctx === old) { ctx = null; prepared = null; }
          if (typeof AudioContext === "undefined") throw lockdownError("Web Audio is unavailable");
          c = new AudioContext();
          ctx = c;
          prepared = installProcessor(c);
          if (!await completed(c.resume(), 750) || c.state !== "running") {
            throw new Error("Audio context did not start");
          }
        }
        const worklet = prepared === true || await moduleReady(prepared, 200);
        if (stale()) return;
        mutedAt = Date.now();
        listen(track());
        c.onstatechange = () => { if (!stale() && ctx === c) report("statechange"); };
        source = ctx.createMediaStreamSource(stream);
        if (worklet) {
          try {
            node = new AudioWorkletNode(c, "tell-input", {
              numberOfInputs: 1, numberOfOutputs: 0, channelCount: 1, channelCountMode: "explicit",
              processorOptions: { sampleRate: c.sampleRate },
            });
          } catch (_) { /* A WebKit without a usable worklet still records. */ }
        }
        if (!node) {
          if (typeof c.createScriptProcessor !== "function") throw lockdownError("Web Audio capture is unavailable");
          node = c.createScriptProcessor(processorFrames, 1, 1);
          resetFallbackRing(c.sampleRate);
        }
        const inputNode = node;
        const activeCtx = c;
        if (node.port) {
          node.port.onmessage = ({ data }) => {
            if (node !== inputNode) return;
            if (data && data.flush) {
              if (flushResolver) flushResolver(true);
            } else if (data && data.pcm) {
              deliver(data.pcm, data.capture);
            }
          };
          node.onprocessorerror = () => {
            if (!stale() && node === inputNode) post({ type: "error", message: "Audio processor stopped" });
          };
        } else {
          node.onaudioprocess = (event) => {
            if (node !== inputNode) return;
            const input = event.inputBuffer.getChannelData(0);
            if (!running && !(draining && draining === activeCapture)) {
              if (parked) fallbackPush(input);
              return;
            }
            deliver(input, activeCapture);
          };
        }
        source.connect(node);
        if (!node.port) node.connect(ctx.destination);
        if (revive) clearInterval(revive);
        revive = setInterval(heal, 250);
        const outputRate = node.port && decimationFactor(c.sampleRate) > 1 ? decimatedRate : c.sampleRate;
        const info = { listed, opened, mic, device: track().label };
        lastParkInfo = info;
        activeCapture = number;
        draining = 0;
        post({
          type: "started", rate: outputRate, device: stream.getAudioTracks()[0].label,
          listed, opened, mic, audio: Date.now(), held: false, worklet: !!node.port,
        }, number);
        if (node.port) {
          node.port.postMessage({ cmd: "arm", capture: number });
        }
      } catch (error) {
        if (stale()) return;
        running = false;
        activeCapture = 0;
        draining = 0;
        if (revive) { clearInterval(revive); revive = null; }
        release(stream);
        const closing = ctx;
        const closingPrepared = prepared;
        const closingIdle = idleContext;
        restoreSession();
        ctx = stream = source = node = constraints = null;
        prepared = null;
        idleContext = null;
        const message = isLockdownError(error)
          ? "LockdownModeError: " + ((error && error.message) || "audio capture is blocked")
          : ((error && (error.name + ": " + error.message)) || String(error));
        post({ type: "error", message }, number);
        void releaseContext(closing, closingPrepared, number);
        if (closingIdle && closingIdle !== closing) {
          try { closingIdle.close(); } catch (_) {}
        }
      }
    }
    // Drain queued audio, then either park the live graph for `holdMs` (no disconnect, no
    // suspend, no track.stop, no session restore, no PCM while parked) or close it finally.
    async function hexStop(holdMs = 0) {
      if (!running && !stopping) {
        if (parked) await closeParked("stop");
        return;
      }
      if (stopping) {
        if (holdMs <= 0) cancelHold = true;
        return stopping;
      }
      generation++;
      running = false;
      if (revive) { clearInterval(revive); revive = null; }
      cancelHold = holdMs <= 0;
      let done;
      stopping = new Promise((resolve) => (done = resolve));
      const stopCapture = activeCapture || capture;
      draining = stopCapture;
      let drained = false;
      if (node && ctx && ctx.state === "running") {
        drained = await new Promise((resolve) => {
          const timer = setTimeout(() => {
            if (flushResolver) { const finish = flushResolver; flushResolver = null; finish(false); }
          }, 250);
          flushResolver = (acknowledged = false) => {
            clearTimeout(timer);
            flushResolver = null;
            resolve(acknowledged);
          };
          if (node && node.port) {
            try { node.port.postMessage({ cmd: "flush" }); } catch (_) { flushResolver(false); }
          } else if (node) {
            flushResolver(true);
          }
        });
      }
      draining = 0;
      const kept = track();
      const reusable = drained && ctx && ctx.state === "running" && node;
      const holds = !cancelHold && holdMs > 0 && reusable && kept && kept.readyState === "live" && !kept.muted;
      if (holds) {
        parked = true;
        parkedKey = startKey;
        parkedInfo = { ...(lastParkInfo || {}) };
        activeCapture = 0;
        if (holdTimer) clearTimeout(holdTimer);
        holdTimer = setTimeout(() => { holdTimer = null; closeParked("time"); }, holdMs);
        holdEndsAt = Date.now() + holdMs;
        if (node && node.port) {
          try { node.port.postMessage({ cmd: "park" }); } catch (_) {}
        } else {
          resetFallbackRing(ctx ? ctx.sampleRate : 16000);
        }
        reopening = false;
        nextReopen = 0;
        backoff = 1000;
        reported = "";
        post({ type: "stopped", holding: true, asked: holdMs, drained, context: ctx ? ctx.state : "none",
               track: kept ? (kept.readyState + (kept.muted ? " muted" : "")) : "none" }, stopCapture);
        post({ type: "held", ms: holdMs }, stopCapture);
        stopping = null;
        done();
        return;
      }
      if (holdTimer) { clearTimeout(holdTimer); holdTimer = null; }
      holdEndsAt = 0;
      const closing = ctx;
      const closingPrepared = prepared;
      ctx = null;
      prepared = null;
      if (node) {
        try { if (node.port) { node.port.onmessage = null; node.port.close(); } } catch (_) {}
        try { node.disconnect(); } catch (_) {}
      }
      if (source) { try { source.disconnect(); } catch (_) {} }
      const closingStream = stream;
      node = null;
      source = null;
      stream = null;
      constraints = null;
      // The flush has completed. Request suspension while the track still has
      // its route, then release it in this same turn, even if suspension stalls.
      const suspension = suspendContext(closing);
      release(closingStream);
      restoreSession();
      reopening = false;
      nextReopen = 0;
      backoff = 1000;
      reported = "";
      const closingState = closing ? closing.state : "none";
      post({ type: "stopped", holding: false, asked: holdMs, drained, context: closingState,
             track: kept ? (kept.readyState + (kept.muted ? " muted" : "")) : "none" }, stopCapture);
      void releaseContext(closing, closingPrepared, stopCapture, true, suspension);
      stopping = null;
      done();
    }
    // Close a parked graph for good: release its track, restore the audio session and
    // suspend the context. The context stays reusable for the next start.
    async function closeParked(reason, postClosed = true) {
      if (!parked && !stream) return;
      if (holdTimer) { clearTimeout(holdTimer); holdTimer = null; }
      holdEndsAt = 0;
      parked = false;
      parkedKey = "";
      parkedInfo = null;
      activeCapture = 0;
      draining = 0;
      if (revive) { clearInterval(revive); revive = null; }
      const closing = ctx;
      const closingPrepared = prepared;
      ctx = null;
      prepared = null;
      if (node) {
        try { if (node.port) { node.port.onmessage = null; if (node.port.close) node.port.close(); } } catch (_) {}
        try { node.disconnect(); } catch (_) {}
      }
      if (source) { try { source.disconnect(); } catch (_) {} }
      node = null;
      source = null;
      const old = stream;
      stream = null;
      constraints = null;
      release(old);
      restoreSession();
      reopening = false;
      nextReopen = 0;
      backoff = 1000;
      reported = "";
      post({ type: "released", reason: reason || "asked" }, capture);
      await releaseContext(closing, closingPrepared, capture, postClosed);
    }
    function suspendContext(closing) {
      if (!closing || closing.state === "closed") return null;
      closing.onstatechange = null;
      try {
        if (waking.has(closing)) return completed(closing.close(), 250);
        if (closing.state !== "suspended") return completed(closing.suspend(), 250);
      } catch (_) {}
      return null;
    }
    async function releaseContext(closing, closingPrepared, captureId, postClosed = true, suspension = suspendContext(closing)) {
      const stopped = generation;
      if (closing) {
        if (suspension) await suspension;
        if (closing.state === "suspended" && generation === stopped && !waking.has(closing)) {
          idleContext = closing;
          idleWorklet = closingPrepared === true || !!(closingPrepared && closingPrepared.ready);
        } else if (closing.state !== "closed") {
          try { await completed(closing.close(), 250); } catch (_) {}
        }
      }
      if (postClosed && generation === stopped) post({ type: "closed" }, captureId);
    }
    function hexRelease(why) {
      cancelHold = true;
      if (parked && !running && !stopping) {
        closeParked(why || "asked");
      }
    }
    post({
      type: "capability",
      mic: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia),
      audio: typeof AudioContext !== "undefined"
    });
    </script>
    """
}

/// Media capture permission is granted only to our own loaded capture page origin and only
/// while the keyboard actually requested/started a dictation capture.
nonisolated enum KeyboardCaptureSecurity {
    static let scheme = "https"
    static let host = "keyboard.hex.local"

    static func isOwnOrigin(scheme: String, host: String, port: Int) -> Bool {
        guard scheme.lowercased() == Self.scheme,
              host.lowercased() == Self.host else { return false }
        return port == 0 || port == 443
    }

    static func allowsMediaCapture(
        isMicrophone: Bool,
        scheme: String,
        host: String,
        port: Int,
        frameIsMainFrame: Bool,
        captureRequested: Bool
    ) -> Bool {
        isMicrophone
            && captureRequested
            && frameIsMainFrame
            && isOwnOrigin(scheme: scheme, host: host, port: port)
    }
}

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
