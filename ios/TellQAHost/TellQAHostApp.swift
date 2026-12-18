import SwiftUI

/// Minimal host app for the Tell QA Lab: real text fields for the Tell keyboard, a background-music
/// simulator that reports `AVAudioSession` interruptions, and a live tail of the Tell keyboard probe log.
@main
struct TellQAHostApp: App {
    init() { QASetup.apply() }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--qa-note") {
                QANoteView()
            } else {
                QAHostView()
            }
        }
    }
}

struct QAHostView: View {
    private enum Field: Hashable { case plain, sentence, multiline }

    @State private var plain = ""
    @State private var sentence = ""
    @State private var multiline = ""
    @FocusState private var focus: Field?
    @State private var audio = QAAudioSimulator()
    @State private var probe = QAProbeTail()
    @State private var digitalAudio = QADigitalAudio()

    var body: some View {
        NavigationStack {
            Form {
                Section("Textfelder") {
                    TextField("Einzeilig", text: $plain)
                        .focused($focus, equals: .plain)
                        .accessibilityIdentifier("qa-field-plain")
                    TextField("Satz", text: $sentence)
                        .focused($focus, equals: .sentence)
                        .accessibilityIdentifier("qa-field-sentence")
                    TextEditor(text: $multiline)
                        .frame(minHeight: 96)
                        .focused($focus, equals: .multiline)
                        .accessibilityIdentifier("qa-field-multiline")
                    HStack {
                        preset(".", id: "qa-preset-sentence-dot")
                        preset("!", id: "qa-preset-sentence-bang")
                        preset("?", id: "qa-preset-sentence-qmark")
                        Spacer()
                        PasteButton(payloadType: String.self) { strings in
                            multiline = strings.first ?? ""
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("qa-paste")
                        Button("Leeren") {
                            plain = ""
                            sentence = ""
                            multiline = ""
                            focus = nil
                        }
                        .accessibilityIdentifier("qa-clear-fields")
                    }
                    .buttonStyle(.bordered)
                }

                Section("Musik im Hintergrund") {
                    Button(audio.isRunning ? "Musik stoppen" : "Musik starten") {
                        audio.toggle()
                    }
                    .accessibilityIdentifier("qa-audio-toggle")
                    valueRow("Status", audio.state.rawValue, id: "qa-audio-status")
                    valueRow("Unterbrechungen", "\(audio.interruptionCount)", id: "qa-audio-interruption-count")
                    valueRow("Fortgesetzt", "\(audio.resumeCount)", id: "qa-audio-resume-count")
                    valueRow("Letztes Ereignis", audio.lastEvent, id: "qa-audio-last-event")
                    Button("Unterbrechung simulieren") {
                        audio.injectInterruption()
                    }
                    .disabled(!audio.isRunning)
                    .accessibilityIdentifier("qa-audio-inject-interruption")
                }

                Section("Tell-Probe (App Group)") {
                    valueRow("Digitaler Ton", digitalAudio.state, id: "qa-digital-audio")
                    valueRow("Speicher", probe.memory, id: "qa-memory")
                    Text(probe.tail)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("qa-probe-log")
                }
            }
            .navigationTitle("Tell QA")
            .task { await digitalAudio.run() }
            .task {
                let args = ProcessInfo.processInfo.arguments
                if args.contains("--qa-music") { audio.start() }
                await probe.run()
            }
        }
    }

    /// One read-only row whose accessibility label is exactly its value (Form rows merge children).
    private func valueRow(_ title: String, _ value: String, id: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).font(.callout.monospaced()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(id)
    }

    private func preset(_ mark: String, id: String) -> some View {
        Button("Satz \(mark)") {
            sentence = "Das ist ein Test\(mark)"
            focus = .sentence
        }
        .accessibilityIdentifier(id)
    }
}
