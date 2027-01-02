import Foundation

extension AutocorrectEngine {
    /// An English model on German keys shares the read-only mapping with the English
    /// layout, even if iOS has no usable English checker. No second spatial search.
    var englishModel: TypingDecoderModel? {
        guard language == .german, (contextModel ?? decoder?.model)?.language == "de" else { return nil }
        return TypingDecoderModel.bundled("en")
    }

    private static let englishPenalty = 1.8

    private func prefersEnglish(_ word: String, after previous: String?, german: TypingDecoderModel) -> Bool {
        guard let cost = englishModel?.cost(of: word, after: previous) else { return false }
        return cost + Self.englishPenalty < (german.cost(of: word, after: previous) ?? 18)
    }

    func predictions(model: TypingDecoderModel, after previous: String?, preceding: String? = nil, prefix: String = "") -> [String] {
        let useEnglish = prefix.isEmpty
            ? previous.map { prefersEnglish($0, after: preceding, german: model) } == true
            : prefix.count >= 3
        let other = useEnglish ? englishModel : nil
        let englishFilter = other.map { _ in OffensiveWords.bundled("en") }
        let suffixCost = other != nil && !prefix.isEmpty ? 7 : 0
        let personal = previous.map { learnedWords.usage.followers(after: $0) } ?? [:]
        func candidates(_ source: TypingDecoderModel) -> [String] {
            let allowed = { (word: String) in
                self.mayOffer(word, after: previous) && (source.language != "en" ||
                    englishFilter?.blocks(word, allowSwearing: self.allowsSwearing, after: previous) != true)
            }
            if prefix.isEmpty, let previous { return source.nextWords(after: previous, allowing: allowed) }
            return source.completions(of: prefix, after: previous, suffixCost: suffixCost, allowing: allowed)
        }
        var pool = candidates(model)
        if other == nil, personal.isEmpty, dictated.isEmpty,
           !pool.contains(where: { learnedWords.usage.frequency($0) > 0 }) { return pool }
        if let other {
            pool += candidates(other)
        }
        for (word, count) in personal where count >= 2 && word != prefix && word.hasPrefix(prefix) {
            if mayOffer(word, after: previous) { pool.append(word) }
        }
        var seen = Set<String>()
        return pool.compactMap { word -> (String, Double)? in
            guard seen.insert(word).inserted else { return nil }
            let base = model.cost(of: word, after: previous) ?? 16
            let english = other?.cost(of: word, after: previous).map { $0 + Self.englishPenalty } ?? 18
            let count = personal[word] ?? 0
            // Mix a small amount of personal probability into the corpus distribution
            // only after a repeat. One incidental phrase must not take over the strip.
            let prior = count >= 2 ? Double(count) / (Double(count) + 12) : 0
            let suffix = Double(suffixCost * (word.count - prefix.count)) / 8
            let cost = -log(exp(-min(base, english)) + prior) - frequencyBoost(word) + suffix
            return (word, cost)
        }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.map(\.0)
    }

    func frequencyBoost(_ word: String) -> Double {
        let count = learnedWords.usage.frequency(word) + (dictated.contains(word) ? 4 : 0)
        return min(1.2, 0.36 * log1p(Double(count)))
    }

    /// A completed word may still need a capital, but it isn't a spelling guess.
    /// `countingUsage`: whether typing it three times is enough.
    func protectedGermanWord(_ token: String, countingUsage: Bool = true) -> Bool {
        guard language == .german, (2...Self.longestCorrectedWord).contains(token.count) else { return false }
        let lower = token.lowercased()
        let model = contextModel ?? decoder?.model
        let literal = model?.index(of: lower)
        if let model, let literal, model.unigramCost(literal) <= Self.commonWordCost { return true }
        if dictated.contains(lower) || (countingUsage && learnedWords.usage.frequency(lower) >= 3) || checker.isWordValid(lower) { return true }
        guard lower.count > 2 else { return false }
        if checker.isWordValid(lower.prefix(1).uppercased() + lower.dropFirst()) { return true }
        guard let model, model.language == "de" else { return false }
        let english = englishModel
        let englishWord = english?.index(of: lower) != nil
        if englishWord, lower.count >= 5, lower.hasSuffix("en"), let english {
            let stem = String(lower.dropLast())
            if let i = english.index(of: stem), english.unigramCost(i) <= Self.commonWordCost { return true }
        }
        let loan = lower.count >= 6 && lower.hasSuffix("en") && english?.index(of: String(lower.dropLast(2))) != nil
        guard loan || literal != nil || englishWord || model.isGermanCompound(lower)
        else { return false }
        // Rare entries and possible compounds are weaker evidence than a confident
        // one-edit reading of a common German word. Reuse the decoder's existing search.
        guard let beforeInput, beforeInput.hasSuffix(token),
              let fix = decoderDecision(for: token)?.replacement else { return true }
        let previous = Self.previousWord(beforeInput, token: token)
        if englishWord, let previous,
           english?.hasPair(previous, lower) == true || prefersEnglish(previous, after: nil, german: model) { return true }
        if fix.contains(" "), fix.filter({ $0 != " " }) == lower { return false }
        guard let index = model.index(of: fix), model.unigramCost(index) <= 11.5 else { return true }
        return Self.singleEditKeyboardCost(from: lower, to: fix, language: .german) == nil
    }
}

extension TypingDecoderModel {
    /// Both stems need positive noun evidence. A dictionary hit for the pieces
    /// alone would promote ordinary missing spaces to compounds.
    @MainActor func isGermanCompound(_ word: String) -> Bool {
        guard language == "de", word.utf8.count >= 8, let bytes = encode(word), bytes.count >= 8,
              let capitals = GermanCapitals.bundled() else { return false }
        func noun(_ stem: ArraySlice<UInt8>) -> Bool {
            guard stem.count >= 4, let index = index(ofCodes: stem) else { return false }
            return (capitals.percent(of: self.word(index)) ?? 0) >= 75
        }
        for split in 4...(bytes.count - 4) where noun(bytes[..<split]) {
            let right = bytes[split...]
            if noun(right) { return true }
            if right.first == codes["s"] || right.first == codes["n"], noun(right.dropFirst()) { return true }
            if right.first == codes["e"], right[split + 1] == codes["s"], noun(right.dropFirst(2)) { return true }
        }
        return false
    }
}
