import Foundation

/// One bucket per stable hash of the lookup word. A commit rewrites at most two small
/// buckets, never the whole vocabulary. The hot path reads only the in-memory index.
@MainActor
final class PersonalLanguage {
    static let bucketCount = 32
    static let bytesPerBucket = 8 * 1024
    nonisolated static let pairsPerBucket = 48
    static let prefix = LearnedWordsStore.scopedPrefix + "usage."

    private struct Bucket: Codable {
        var epoch: TimeInterval
        var words: [String: UInt16] = [:]
        var pairs: [String: [String: UInt16]] = [:]
        var keeps: [String] = []
        // Keep recent entries out of frequency eviction long enough for a second use.
        var recent: [String]?

        mutating func count(_ word: String, after previous: String?) {
            if let previous {
                if pairs[previous]?[word] == nil,
                   pairs.values.reduce(0, { $0 + $1.count }) >= pairsPerBucket {
                    var least: (UInt16, String, String)?
                    for (left, row) in pairs {
                        for (right, n) in row where recent?.contains(left + " " + right) != true {
                            if let least, least <= (n, left, right) { continue }
                            least = (n, left, right)
                        }
                    }
                    if let (_, left, right) = least {
                        pairs[left]?[right] = nil
                        if pairs[left]?.isEmpty == true { pairs[left] = nil }
                    }
                }
                let old = pairs[previous]?[word] ?? 0
                if old < .max { pairs[previous, default: [:]][word] = old + 1 }
            } else {
                if words[word] == nil, words.count >= 32 {
                    let eligible = words.filter { recent?.contains($0.key) != true }
                    if let victim = eligible.min(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
                        words[victim.key] = nil
                    }
                }
                let old = words[word] ?? 0
                if old < .max { words[word] = old + 1 }
            }
            let key = previous.map { $0 + " " + word } ?? word
            var latest = recent ?? []
            latest.removeAll { $0 == key }
            if latest.count == 8 { latest.removeFirst() }
            latest.append(key)
            recent = latest
        }
    }

    private let defaults: UserDefaults?
    private var buckets: [Int: Bucket] = [:]
    private var epoch: TimeInterval

    init(defaults: UserDefaults?, epoch: TimeInterval) {
        self.defaults = defaults
        self.epoch = epoch
        guard let defaults else { return }
        for i in 0..<Self.bucketCount {
            guard let data = defaults.data(forKey: Self.prefix + String(i)),
                  data.count <= Self.bytesPerBucket,
                  let bucket = try? JSONDecoder().decode(Bucket.self, from: data),
                  bucket.epoch == epoch, bucket.words.count <= 32, bucket.keeps.count <= 16, (bucket.recent?.count ?? 0) <= 8,
                  bucket.pairs.values.reduce(0, { $0 + $1.count }) <= Self.pairsPerBucket else { continue }
            buckets[i] = bucket
        }
    }

    func reset(at epoch: TimeInterval) {
        buckets.removeAll()
        self.epoch = epoch
    }

    private func index(_ word: String) -> Int {
        word.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) % Self.bucketCount }
    }

    func frequency(_ word: String) -> Int {
        Int(buckets[index(word)]?.words[word] ?? 0)
    }

    func followers(after previous: String) -> [String: UInt16] {
        buckets[index(previous)]?.pairs[previous] ?? [:]
    }

    private func update(_ key: String, change: (inout Bucket) -> Void) {
        let i = index(key)
        var bucket = buckets[i] ?? Bucket(epoch: epoch)
        change(&bucket)
        guard let data = try? JSONEncoder().encode(bucket), data.count <= Self.bytesPerBucket else { return }
        buckets[i] = bucket
        defaults?.set(data, forKey: Self.prefix + String(i))
    }

    private func accepts(_ word: String) -> Bool {
        (2...40).contains(word.utf8.count) && word.allSatisfy(\.isLetter)
    }

    func record(_ word: String, after previous: String?) {
        guard accepts(word) else { return }
        update(word) { $0.count(word, after: nil) }
        if let previous, accepts(previous), previous != word {
            update(previous) { $0.count(word, after: previous) }
        }
    }

    /// Takes back the one keep `repeatedKeep` still waits to see repeated.
    func forgetKeep(_ word: String) {
        guard buckets[index(word)]?.keeps.contains(word) == true else { return }
        update(word) { $0.keeps.removeAll { $0 == word } }
    }

    func repeatedKeep(_ word: String) -> Bool {
        var repeated = false
        update(word) { bucket in
            if let at = bucket.keeps.firstIndex(of: word) {
                bucket.keeps.remove(at: at)
                repeated = true
            } else {
                if bucket.keeps.count == 16 { bucket.keeps.removeFirst() }
                bucket.keeps.append(word)
            }
        }
        return repeated
    }
}
