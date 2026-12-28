import Foundation

/// Two groups that might be the same person.
public struct MergeSuggestion: Identifiable, Equatable {
    public var a: PersonSummary
    public var b: PersonSummary
    /// How alike the two groups' average faces are (cosine, 0...1).
    public var similarity: Float
    public var id: String { "\(a.id)-\(b.id)" }

    /// The group to keep: the named one, else the bigger one.
    public var keep: PersonSummary {
        if (a.name != nil) != (b.name != nil) { return a.name != nil ? a : b }
        return a.faceCount >= b.faceCount ? a : b
    }
    public var other: PersonSummary { keep.id == a.id ? b : a }
    /// When one group is named and the other isn't: the name the unnamed one may belong to.
    public var suggestedName: (for: PersonSummary, name: String)? {
        guard (a.name != nil) != (b.name != nil) else { return nil }
        let named = keep
        return (other, named.name ?? "")
    }
}

extension PeopleStore {
    /// Pairs of groups that look alike enough to ask about, most alike first. Pairs the user
    /// said are different people, and pairs that appear together in a photo, are left out.
    public func mergeSuggestions(minSimilarity: Float = 0.38, limit: Int = 40) -> [MergeSuggestion] {
        let summaries = people(minFaces: 2)
        let wanted = Set(summaries.map(\.id))
        var sums: [Int64: [Float]] = [:]
        var photos: [Int64: Set<Int64>] = [:]
        for face in allAssignedFaces() {
            guard let person = face.personID, wanted.contains(person), !face.ignored, !face.embedding.isEmpty else { continue }
            var sum = sums[person] ?? [Float](repeating: 0, count: face.embedding.count)
            guard sum.count == face.embedding.count else { continue }
            for i in sum.indices { sum[i] += face.embedding[i] }
            sums[person] = sum
            photos[person, default: []].insert(face.photoID)
        }
        let units: [Int64: [Float]] = sums.mapValues { sum in
            let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return norm > 0 ? sum.map { $0 / norm } : sum
        }
        let apart = keptApart()
        var found: [MergeSuggestion] = []
        for (i, first) in summaries.enumerated() {
            guard let u1 = units[first.id] else { continue }
            for second in summaries[(i + 1)...] {
                guard let u2 = units[second.id], u1.count == u2.count else { continue }
                if apart.contains(Self.pairKey(first.id, second.id)) { continue }
                if !(photos[first.id] ?? []).isDisjoint(with: photos[second.id] ?? []) { continue }
                var dot: Float = 0
                for k in u1.indices { dot += u1[k] * u2[k] }
                if dot >= minSimilarity { found.append(MergeSuggestion(a: first, b: second, similarity: dot)) }
            }
        }
        return Array(found.sorted { $0.similarity > $1.similarity }.prefix(limit))
    }

    static func pairKey(_ a: Int64, _ b: Int64) -> String { a < b ? "\(a)-\(b)" : "\(b)-\(a)" }

    /// Says these two groups are different people, so they're never suggested for merging.
    public func keepApart(_ a: Int64, _ b: Int64) throws {
        try locked {
            try run("INSERT OR IGNORE INTO apart(a, b) VALUES(?, ?)", [.int(min(a, b)), .int(max(a, b))])
        }
    }

    func keptApart() -> Set<String> {
        locked {
            Set(((try? query("SELECT a, b FROM apart", []) { Self.pairKey($0.int(0), $0.int(1)) }) ?? []))
        }
    }

    /// Photos that contain faces of every one of these people (ones that still exist are the caller's check).
    public func photoPaths(withAll people: [Int64]) -> [String] {
        let ids = Array(Set(people))
        guard !ids.isEmpty else { return [] }
        return locked {
            let marks = ids.map { _ in "?" }.joined(separator: ",")
            let sql = """
                SELECT p.path FROM photos p JOIN faces f ON f.photo_id=p.id
                WHERE f.person_id IN (\(marks)) AND f.ignored=0\(visibleClause)
                GROUP BY p.id HAVING COUNT(DISTINCT f.person_id)=\(ids.count)
                """
            return (try? query(sql, ids.map { .int($0) }) { $0.text(0) }) ?? []
        }
    }
}

extension PeopleStore {
    /// Marks a person private: their name never goes in a caption, and photos they're in
    /// are left out of random picks.
    public func setPrivate(person id: Int64, _ on: Bool) throws {
        try locked { try run("UPDATE people SET private=? WHERE id=?", [.int(on ? 1 : 0), .int(id)]) }
    }

    /// Every photo that has a private person in it, except people in `allowing` (the ones
    /// someone asked for by name). Not affected by locks: a private photo stays private.
    public func privatePhotoPaths(allowing: [Int64] = []) -> Set<String> {
        locked {
            let skip = allowing.isEmpty ? "" : " AND pe.id NOT IN (\(allowing.map(String.init).joined(separator: ",")))"
            let rows = (try? query("""
                SELECT DISTINCT p.path FROM photos p JOIN faces f ON f.photo_id=p.id JOIN people pe ON pe.id=f.person_id
                WHERE pe.private=1 AND f.ignored=0\(skip)
                """, []) { $0.text(0) }) ?? []
            return Set(rows)
        }
    }
}
