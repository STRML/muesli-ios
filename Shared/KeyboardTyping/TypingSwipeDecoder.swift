import Foundation

/// A point in normalized QWERTY key-grid space: `x in [0, 10]` across columns, `y in [0, 3]` across the 3 letter rows.
struct TypingSwipePoint: Sendable, Equatable {
    var x: Float
    var y: Float

    init(x: Float, y: Float) {
        self.x = x
        self.y = y
    }

    @inline(__always)
    func distance(to other: TypingSwipePoint) -> Float {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}

/// Fast, purely geometric SHARK2-style swipe decoder running synchronously in < 1 ms on the main thread with zero
/// disk I/O, zero CoreML, and lazy one-time indexing on the user's first swipe.
final class TypingSwipeDecoder: @unchecked Sendable {
    static let shared = TypingSwipeDecoder()

    static let sampleCount = 28

    private struct Entry: Sendable {
        let word: String
        let letters: [UInt8]
        let idealPoints: [TypingSwipePoint]
        let idealLength: Float
        let rank: Int
    }

    /// Exact centers of `a`..`z` in `[0..10] x [0..3]` matching `TypingLayout.letterRows`.
    static let keyCenters: [TypingSwipePoint] = {
        var centers = [TypingSwipePoint](repeating: TypingSwipePoint(x: 0, y: 0), count: 26)
        let rowOffsets: [Float] = [0.5, 1.0, 2.0]
        for (rowIndex, row) in TypingLayout.letterRows.enumerated() {
            let y = Float(rowIndex) + 0.5
            let baseX = rowOffsets[rowIndex]
            for (colIndex, char) in row.enumerated() {
                if let ascii = char.asciiValue, ascii >= 97, ascii <= 122 {
                    centers[Int(ascii - 97)] = TypingSwipePoint(x: baseX + Float(colIndex), y: y)
                }
            }
        }
        return centers
    }()

    private let lock = NSLock()
    private var buckets: [[Entry]]?
    private var totalWordCount: Int = 1
    private var customBuckets: [Int: [Entry]] = [:]

    init(words: [String]? = nil) {
        if let words {
            let built = Self.buildIndex(from: words)
            buckets = built.buckets
            totalWordCount = max(built.count, 1)
        }
    }

    /// Adds user contacts / custom lexicon words so names can be swiped too.
    func setCustomWords(_ words: [String]) {
        var next: [Int: [Entry]] = [:]
        var seen = Set<String>()
        for word in words where word.count >= 2 && word.count <= 24 {
            let lowered = word.lowercased()
            guard seen.insert(lowered).inserted else { continue }
            guard let entry = Self.makeEntry(word: word, rank: 250) else { continue }
            guard let first = entry.letters.first, let last = entry.letters.last else { continue }
            let key = Int(first) * 26 + Int(last)
            next[key, default: []].append(entry)
        }
        lock.lock()
        customBuckets = next
        lock.unlock()
    }

    /// Returns the top `limit` candidate words matching the normalized swipe path, best first.
    func decode(points rawPoints: [TypingSwipePoint], limit: Int = 3) -> [String] {
        guard rawPoints.count >= 2, limit > 0 else { return [] }
        let (index, vocabSize, extras) = resolvedIndex()

        let userLength = Self.pathLength(rawPoints)
        guard userLength >= 0.45 else { return [] }
        let userResampled = Self.resample(rawPoints, count: Self.sampleCount)
        let userCorners = Self.extractCorners(from: rawPoints)

        let startPoint = rawPoints[0]
        let endPoint = rawPoints[rawPoints.count - 1]
        let nearFirst = Self.nearestKeys(to: startPoint, maxRadius: 1.35, limit: 3)
        let nearLast = Self.nearestKeys(to: endPoint, maxRadius: 1.35, limit: 3)

        let logVocab = logf(1 + Float(max(vocabSize, 1)))
        let minIdealLen = userLength * 0.45
        let maxIdealLen = max(userLength * 2.10, 2.2)

        var best: [(word: String, score: Float)] = []
        best.reserveCapacity(limit + 1)
        var dpPrev = [Float](repeating: 0, count: Self.sampleCount)
        var dpCurr = [Float](repeating: 0, count: Self.sampleCount)

        func evaluate(_ entry: Entry, startDist: Float, endDist: Float) {
            guard entry.idealLength >= minIdealLen, entry.idealLength <= maxIdealLen else { return }

            // 1. Start + end key accuracy
            let endpointCost = 1.65 * (startDist + endDist)

            // 2. Resampled polyline shape distance (SHARK2 location channel)
            var shapeSum: Float = 0
            for i in 0..<Self.sampleCount {
                shapeSum += userResampled[i].distance(to: entry.idealPoints[i])
            }
            let shapeCost = 1.60 * (shapeSum / Float(Self.sampleCount))

            // 3. Optimal monotonic DP key-to-path alignment (handles repeated letters like "people", "awesome",
            // "please", "everything" without greedy cursor jumps; reuses scratch buffers for zero allocations).
            let letterCount = entry.letters.count
            let sampleCount = Self.sampleCount
            let firstTarget = Self.keyCenters[Int(entry.letters[0])]
            for j in 0..<sampleCount {
                dpPrev[j] = firstTarget.distance(to: userResampled[j])
            }
            for k in 1..<letterCount {
                let target = Self.keyCenters[Int(entry.letters[k])]
                var runningMin = Float.greatestFiniteMagnitude
                for j in 0..<sampleCount {
                    if dpPrev[j] < runningMin { runningMin = dpPrev[j] }
                    dpCurr[j] = runningMin + target.distance(to: userResampled[j])
                }
                swap(&dpPrev, &dpCurr)
            }
            var minAlignmentTotal = Float.greatestFiniteMagnitude
            for j in 0..<sampleCount {
                if dpPrev[j] < minAlignmentTotal { minAlignmentTotal = dpPrev[j] }
            }
            let meanKeyMiss = minAlignmentTotal / Float(letterCount)
            let alignmentCost = 1.25 * meanKeyMiss

            // 4. Time-windowed corner coverage (every deliberate turn at arc fraction `t` must be near the
            // candidate's ideal trajectory around `t`, preventing short words from matching reversals with end letters)
            var cornerCost: Float = 0
            if !userCorners.isEmpty {
                var cornerSum: Float = 0
                let lastIdx = Self.sampleCount - 1
                let radius = max(3, Self.sampleCount / 5)
                for corner in userCorners {
                    let centerIdx = min(max(Int((corner.fraction * Float(lastIdx)).rounded()), 0), lastIdx)
                    let lo = max(0, centerIdx - radius)
                    let hi = min(lastIdx, centerIdx + radius)
                    var bestD = Float.greatestFiniteMagnitude
                    for idx in lo...hi {
                        let d = corner.point.distance(to: entry.idealPoints[idx])
                        if d < bestD { bestD = d }
                    }
                    cornerSum += bestD
                }
                cornerCost = 1.15 * (cornerSum / Float(userCorners.count))
            }

            // 5. Path length consistency (a 10-letter zigzag should not match a 4-letter straight line)
            let lengthCost = 1.25 * abs(logf(max(entry.idealLength, 0.25) / max(userLength, 0.25)))

            // 6. Frequency prior (gentle tie-breaker favoring common English words)
            let freqCost = 0.24 * (logf(1 + Float(entry.rank)) / logVocab)

            let total = endpointCost + shapeCost + alignmentCost + cornerCost + lengthCost + freqCost
            guard total < 7.0 else { return }

            if best.count < limit || total < best[best.count - 1].score {
                best.append((entry.word, total))
                best.sort { $0.score < $1.score }
                if best.count > limit * 2 { best.removeLast(best.count - limit * 2) }
            }
        }

        for (firstKey, startDist) in nearFirst {
            for (lastKey, endDist) in nearLast {
                let bucketKey = firstKey * 26 + lastKey
                for entry in index[bucketKey] {
                    evaluate(entry, startDist: startDist, endDist: endDist)
                }
                if let custom = extras[bucketKey] {
                    for entry in custom {
                        evaluate(entry, startDist: startDist, endDist: endDist)
                    }
                }
            }
        }

        var result: [String] = []
        var seen = Set<String>()
        for candidate in best {
            let key = candidate.word.lowercased()
            if seen.insert(key).inserted {
                result.append(candidate.word)
                if result.count == limit { break }
            }
        }
        return result
    }

    // MARK: Indexing & Geometry Helpers

    private func resolvedIndex() -> ([[Entry]], Int, [Int: [Entry]]) {
        lock.lock()
        if let existing = buckets {
            let count = totalWordCount
            let extras = customBuckets
            lock.unlock()
            return (existing, count, extras)
        }
        lock.unlock()

        var combined = TypingSwipeLexicon.words
        var seen = Set(combined.map { $0.lowercased() })
        for extra in TypingUncensoredLexicon.uncensoredExtras where seen.insert(extra.lowercased()).inserted {
            combined.append(extra)
        }
        let built = Self.buildIndex(from: combined)
        lock.lock()
        if buckets == nil {
            buckets = built.buckets
            totalWordCount = max(built.count, 1)
        }
        let resolved = buckets ?? built.buckets
        let count = totalWordCount
        let extras = customBuckets
        lock.unlock()
        return (resolved, count, extras)
    }

    private static func buildIndex(from words: [String]) -> (buckets: [[Entry]], count: Int) {
        var buckets = [[Entry]](repeating: [], count: 26 * 26)
        var count = 0
        for (rank, word) in words.enumerated() {
            guard let entry = makeEntry(word: word, rank: rank),
                  let first = entry.letters.first,
                  let last = entry.letters.last else { continue }
            buckets[Int(first) * 26 + Int(last)].append(entry)
            count += 1
        }
        return (buckets, count)
    }

    private static func makeEntry(word: String, rank: Int) -> Entry? {
        var collapsed: [UInt8] = []
        collapsed.reserveCapacity(word.count)
        for scalar in word.lowercased().unicodeScalars {
            let v = scalar.value
            if v >= 97, v <= 122 {
                let idx = UInt8(v - 97)
                if collapsed.last != idx {
                    collapsed.append(idx)
                }
            }
        }
        guard collapsed.count >= 2 else { return nil }
        let rawIdeal = collapsed.map { keyCenters[Int($0)] }
        let length = pathLength(rawIdeal)
        guard length > 0 else { return nil }
        let resampled = resample(rawIdeal, count: sampleCount)
        return Entry(word: word, letters: collapsed, idealPoints: resampled, idealLength: length, rank: rank)
    }

    static func nearestKeys(to point: TypingSwipePoint, maxRadius: Float, limit: Int) -> [(Int, Float)] {
        var pairs: [(Int, Float)] = []
        pairs.reserveCapacity(26)
        for i in 0..<26 {
            pairs.append((i, point.distance(to: keyCenters[i])))
        }
        pairs.sort { $0.1 < $1.1 }
        var kept: [(Int, Float)] = []
        for pair in pairs {
            if kept.isEmpty || (pair.1 <= maxRadius && kept.count < limit) {
                kept.append(pair)
            } else {
                break
            }
        }
        return kept
    }

    static func pathLength(_ points: [TypingSwipePoint]) -> Float {
        guard points.count >= 2 else { return 0 }
        var total: Float = 0
        for i in 1..<points.count {
            total += points[i - 1].distance(to: points[i])
        }
        return total
    }

    static func resample(_ points: [TypingSwipePoint], count: Int) -> [TypingSwipePoint] {
        guard count > 0 else { return [] }
        guard points.count >= 2 else {
            let fallback = points.first ?? TypingSwipePoint(x: 0, y: 0)
            return [TypingSwipePoint](repeating: fallback, count: count)
        }
        let total = pathLength(points)
        guard total > 0.0001 else {
            return [TypingSwipePoint](repeating: points[0], count: count)
        }
        let step = total / Float(max(count - 1, 1))
        var result: [TypingSwipePoint] = []
        result.reserveCapacity(count)
        result.append(points[0])

        var accumulated: Float = 0
        var prev = points[0]
        var i = 1
        while i < points.count && result.count < count {
            let curr = points[i]
            let seg = prev.distance(to: curr)
            if accumulated + seg >= step, seg > 0.0001 {
                let t = (step - accumulated) / seg
                let interpolated = TypingSwipePoint(
                    x: prev.x + t * (curr.x - prev.x),
                    y: prev.y + t * (curr.y - prev.y)
                )
                result.append(interpolated)
                prev = interpolated
                accumulated = 0
            } else {
                accumulated += seg
                prev = curr
                i += 1
            }
        }
        while result.count < count {
            result.append(points[points.count - 1])
        }
        return result
    }

    struct SalientCorner: Sendable {
        let point: TypingSwipePoint
        let fraction: Float
    }

    static func extractCorners(from rawPoints: [TypingSwipePoint]) -> [SalientCorner] {
        guard rawPoints.count >= 3 else { return [] }
        // Simplify to ~0.45 key-width segments so finger tremor never produces spurious corners.
        var simplified: [TypingSwipePoint] = [rawPoints[0]]
        for p in rawPoints.dropFirst() {
            if let last = simplified.last, last.distance(to: p) >= 0.45 {
                simplified.append(p)
            }
        }
        if let last = rawPoints.last, let prev = simplified.last, prev.distance(to: last) > 0.05 {
            simplified.append(last)
        }
        guard simplified.count >= 3 else { return [] }

        var cumulative: [Float] = [0]
        cumulative.reserveCapacity(simplified.count)
        for i in 1..<simplified.count {
            cumulative.append(cumulative[i - 1] + simplified[i - 1].distance(to: simplified[i]))
        }
        let total = max(cumulative.last ?? 1, 0.001)

        var corners: [SalientCorner] = []
        for i in 1..<(simplified.count - 1) {
            let a = simplified[i - 1]
            let b = simplified[i]
            let c = simplified[i + 1]
            let v1x = b.x - a.x, v1y = b.y - a.y
            let v2x = c.x - b.x, v2y = c.y - b.y
            let len1 = (v1x * v1x + v1y * v1y).squareRoot()
            let len2 = (v2x * v2x + v2y * v2y).squareRoot()
            guard len1 > 0.01, len2 > 0.01 else { continue }
            let dot = (v1x * v2x + v1y * v2y) / (len1 * len2)
            // Turn angle > ~41 degrees (cos < 0.75) marks a deliberate corner/inflection.
            if dot < 0.75 {
                corners.append(SalientCorner(point: b, fraction: cumulative[i] / total))
            }
        }
        return corners
    }
}
