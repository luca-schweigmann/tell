import SwiftUI

/// `--qa-note` (`--qa-dark`): a plain note for screenshots of the Tell keyboard, without any
/// personal text. Tell hears `QADigitalAudio`, never the room.
struct QANoteView: View {
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var audio = QADigitalAudio()
    @State private var music = QAAudioSimulator()
    @State private var progress = ""
    @State private var warmLength = "–"
    @State private var holdEvents = "–"
    @State private var keyboard = "–"

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .font(.title3)
                .padding(.horizontal, 16)
                .focused($focused)
                .accessibilityIdentifier("qa-note")
                .navigationTitle("Notiz")
                .onAppear { focused = true }
                .overlay(alignment: .topTrailing) {
                    // For the tests only, nothing to see in a picture.
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel(audio.state)
                        .accessibilityIdentifier("qa-digital-audio")
                }
                .overlay(alignment: .topLeading) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel("\(music.state.rawValue) \(music.interruptionCount) \(music.resumeCount)\(progress)\(music.resumeLatencySuffix)")
                        .accessibilityIdentifier("qa-music")
                }
                .overlay(alignment: .bottomLeading) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel(warmLength)
                        .accessibilityIdentifier("qa-warm-length")
                }
                .overlay(alignment: .bottomTrailing) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel(keyboard)
                        .accessibilityIdentifier("qa-keyboard")
                }
                .overlay(alignment: .bottomLeading) {
                    if ProcessInfo.processInfo.arguments.contains("--qa-hold") {
                        Color.clear.frame(width: 1, height: 1)
                            .accessibilityElement()
                            .accessibilityLabel(holdEvents)
                            .accessibilityIdentifier("qa-hold-events")
                    }
                }
                .task {
                    guard ProcessInfo.processInfo.arguments.contains("--qa-progress") else { return }
                    var origin: (wall: Double, player: Double)?
                    var worst = 0.0
                    while !Task.isCancelled {
                        let now = ProcessInfo.processInfo.systemUptime
                        if let seconds = music.playbackSeconds, seconds > 0 {
                            if let origin {
                                let elapsed = now - origin.wall
                                let rendered = seconds - origin.player
                                worst = max(worst, elapsed - rendered)
                                progress = " played \(Int(rendered * 1000)) lag \(Int(worst * 1000))"
                            } else { origin = (now, seconds) }
                        } else if origin != nil {
                            progress = " stalled"
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                .task {
                    let opened = Date().timeIntervalSince1970
                    while !Task.isCancelled {
                        warmLength = QAProbeTail.lastWarmLength() ?? "–"
                        if ProcessInfo.processInfo.arguments.contains("--qa-hold") {
                            holdEvents = QAProbeTail.holdEvents(since: opened)
                        }
                        keyboard = QASetup.keyboardState(since: opened)
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                .task {
                    guard !ProcessInfo.processInfo.arguments.contains("--qa-keys-only") else { return }
                    if ProcessInfo.processInfo.arguments.contains("--qa-music") { music.start(audible: false) }
                    await audio.run()
                }
        }
        .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("--qa-dark") ? .dark : .light)
    }
}
