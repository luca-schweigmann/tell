import Foundation
import TellCore

// tell-text: die native Nachbearbeitung (TellCore) über eine JSONL-Datei, für Paritäts- und Tempo-Messungen.
//   tell-text <ein.jsonl> <aus.jsonl> [--glossary <glossary.json>] [--vocabulary <vocabulary.json>] [--stage full|aliases|fillers|loops|disambiguate|snap] [--repeat N]
// Eingabe je Zeile: {"id": "...", "text"|"hyp": "...", "screen": [...]}. Ausgabe: {"id", "hyp", "snapped", "us"} (us = Median je Zeile).
let args = CommandLine.arguments
func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
guard args.count >= 3 else {
    print("Nutzung: tell-text <ein.jsonl> <aus.jsonl> [--glossary <datei>] [--vocabulary <datei>] [--stage full|aliases|fillers|loops|disambiguate|snap] [--repeat N]")
    exit(2)
}
let stage = arg("--stage") ?? "full"
let repeats = max(1, Int(arg("--repeat") ?? "1") ?? 1)
let glossary = arg("--glossary").map { LocalPostprocess.loadGlossary(from: URL(fileURLWithPath: $0)) } ?? (terms: [], aliases: [:])
let vocabulary: CustomVocabulary? = arg("--vocabulary").flatMap { path -> CustomVocabulary? in
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return CustomVocabulary.parse(data)
}
guard let input = try? String(contentsOfFile: args[1], encoding: .utf8) else { print("Nicht lesbar: \(args[1])"); exit(2) }

var out = Data()
var all: [Double] = []
for line in input.split(whereSeparator: \.isNewline) {
    guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
    let text = (o["text"] as? String) ?? (o["hyp"] as? String) ?? ""
    let screen = (o["screen"] as? [String]) ?? []
    var result = text, snapped: [String] = []
    var times: [Double] = []
    for _ in 0..<repeats {
        let t0 = DispatchTime.now().uptimeNanoseconds
        switch stage {
        case "aliases": result = LocalPostprocess.applyAliases(text, aliases: glossary.aliases)
        case "fillers": result = LocalPostprocess.stripFillers(text)
        case "loops": result = LocalPostprocess.collapseLoops(text).text
        case "disambiguate":
            let d = ContextDisambiguator.apply(text, screenTerms: screen); result = d.text; snapped = d.changed
        case "snap":
            let k = LocalPostprocess.knownTerms(glossary: glossary.terms, screen: screen)
            let s = TermSnapper.snap(text, terms: k.known, screen: k.screen); result = s.text; snapped = s.snapped
        default:
            let r = LocalPostprocess.run(text, terms: glossary.terms, aliases: glossary.aliases, screenTerms: screen, vocabulary: vocabulary)
            result = r.text; snapped = r.snapped
        }
        times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000)
    }
    times.sort()
    let us = times[times.count / 2]
    all.append(us)
    var row: [String: Any] = ["hyp": result, "snapped": snapped, "us": us]
    if let id = o["id"] { row["id"] = id }
    if let d = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) { out.append(d); out.append(0x0A) }
}
try? out.write(to: URL(fileURLWithPath: args[2]))
let sorted = all.sorted()
let pct = { (p: Double) -> Double in sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
print(String(format: "tell-text %@: %d Zeilen · p50 %.1f µs · p90 %.1f µs · p99 %.1f µs · max %.1f µs", stage, sorted.count, pct(0.5), pct(0.9), pct(0.99), sorted.last ?? 0))
