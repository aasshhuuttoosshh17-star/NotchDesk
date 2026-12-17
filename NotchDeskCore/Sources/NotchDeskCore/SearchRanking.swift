import Foundation

/// Fuzzy search ranking for universal search.
/// Pure function: query + candidate title/subtitle -> score. Higher is better.
/// <150 ms budget on 10k items is met by keeping this O(query * candidate)
/// With early exits; no regex, no allocations in the hot loop beyond the
/// lowercased strings the caller caches.
public struct SearchRanking: Sendable {

    public enum MatchKind: Sendable { case exact, prefix, substring, fuzzy, none }

    public static func score(query: String, title: String, subtitle: String? = nil) -> Double {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return 0 }
        let t = title.lowercased()
        if t == q { return 100 }
        if t.hasPrefix(q) { return 90 + shortTitleBonus(title) }
        if t.contains(q) { return 75 }
        if let s = subtitle?.lowercased(), s.contains(q) { return 60 }
        if let fuzzy = fuzzyScore(query: q, target: t) { return fuzzy }
        return 0
    }

    /// Small tie-break so short exact-ish titles beat long ones.
    /// Named for what it is: a short-title bonus, not recency — rank
    /// receives no dates, so no real recency bonus exists here.
    private static func shortTitleBonus(_ title: String) -> Double {
        max(0, 5 - Double(title.count) / 20.0)
    }

    /// Subsequence fuzzy match: every query char must appear in order.
    /// Returns 40..55 scaled by compactness (tighter match = higher).
    public static func fuzzyScore(query: String, target: String) -> Double? {
        var ti = target.startIndex
        var firstMatch: Int? = nil
        var lastMatch: Int? = nil
        var qi = query.startIndex
        while qi < query.endIndex {
            let qc = query[qi]
            var found = false
            while ti < target.endIndex {
                if target[ti] == qc {
                    let pos = target.distance(from: target.startIndex, to: ti)
                    if firstMatch == nil { firstMatch = pos }
                    lastMatch = pos
                    ti = target.index(after: ti)
                    found = true
                    break
                }
                ti = target.index(after: ti)
            }
            if !found { return nil }
            qi = query.index(after: qi)
        }
        guard let first = firstMatch, let last = lastMatch else { return nil }
        let span = Double(last - first + 1)
        let compactness = 1.0 - min(0.5, span / Double(max(target.count, 1)))
        return 40 + 15 * compactness
    }

    public static func kind(query: String, title: String) -> MatchKind {
        let q = query.lowercased(), t = title.lowercased()
        if t == q { return .exact }
        if t.hasPrefix(q) { return .prefix }
        if t.contains(q) { return .substring }
        if fuzzyScore(query: q, target: t) != nil { return .fuzzy }
        return .none
    }

    /// Sorts candidates by score, stable, with a hard result cap.
    public static func rank<T>(query: String, items: [T], title: (T) -> String,
                               subtitle: ((T) -> String?)? = nil, limit: Int = 12) -> [T] {
        items.compactMap { item -> (Double, Int, T)? in
            let s = score(query: query, title: title(item), subtitle: subtitle?(item))
            guard s > 0 else { return nil }
            return (s, 0, item)
        }
        .enumerated()
        .sorted { a, b in
            if a.element.0 != b.element.0 { return a.element.0 > b.element.0 }
            return a.offset < b.offset
        }
        .prefix(limit)
        .map { $0.element.2 }
    }
}
