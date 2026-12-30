import Foundation

/// Sorts faces into unnamed groups of the same person. A face joins the group
/// whose average fingerprint it matches best, if that's close enough, and
/// starts a group of its own otherwise. Names come later, from the user.
public enum FaceGrouper {
    /// How alike (cosine) a face must be to a group's average to join it.
    public static var joinThreshold: Float = 0.50
    /// Faces smaller than this (shorter side, pixels of the analysed photo), or
    /// less certain than `minScore`, are kept but not grouped: too little to go on.
    public static var minFaceSize: Double = 45
    public static var minScore: Float = 0.80

    struct Centroid {
        var sum: [Float]
        var count: Int
        var photos: Set<Int64>
        var unit: [Float] {
            let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return norm > 0 ? sum.map { $0 / norm } : sum
        }
    }

    /// Groups every face not yet in a person. Returns how many were placed.
    @discardableResult
    public static func group(_ store: PeopleStore) throws -> Int {
        var centroids: [Int64: Centroid] = [:]
        for face in store.allAssignedFaces() {
            guard let person = face.personID else { continue }
            var c = centroids[person] ?? Centroid(sum: [Float](repeating: 0, count: face.embedding.count), count: 0, photos: [])
            for i in c.sum.indices { c.sum[i] += face.embedding[i] }
            c.count += 1
            c.photos.insert(face.photoID)
            centroids[person] = c
        }
        var units = centroids.mapValues { $0.unit }
        let rejections = store.rejections()

        var placed = 0
        for face in store.unassignedFaces() {
            guard face.score >= minScore, face.pixelSize >= minFaceSize, !face.embedding.isEmpty else { continue }
            var best: (id: Int64, similarity: Float)?
            for (id, unit) in units where unit.count == face.embedding.count {
                // Two faces in one photo are different people.
                if centroids[id]?.photos.contains(face.photoID) == true { continue }
                // The user said this face isn't that person.
                if rejections[face.id]?.contains(id) == true { continue }
                var dot: Float = 0
                for i in unit.indices { dot += unit[i] * face.embedding[i] }
                if dot > (best?.similarity ?? -1) { best = (id, dot) }
            }
            let person: Int64
            if let best, best.similarity >= joinThreshold {
                person = best.id
            } else {
                person = try store.createPerson()
                centroids[person] = Centroid(sum: [Float](repeating: 0, count: face.embedding.count), count: 0, photos: [])
            }
            try store.assign(faceIDs: [face.id], to: person)
            var c = centroids[person]!
            for i in c.sum.indices { c.sum[i] += face.embedding[i] }
            c.count += 1
            c.photos.insert(face.photoID)
            centroids[person] = c
            units[person] = c.unit
            placed += 1
        }
        return placed
    }
}
