import Foundation

/// The messages between the app and its face worker, one JSON object per line.
/// Boxes and landmarks are fractions of the analysed photo (0...1, top-left
/// origin), so they don't depend on the size it was analysed at.

public struct WorkerHello: Codable {
    public var ready: Bool
    /// True only when the worker has confirmed it can no longer use the network.
    public var networkBlocked: Bool
    public var error: String?
    public init(ready: Bool, networkBlocked: Bool, error: String?) {
        self.ready = ready; self.networkBlocked = networkBlocked; self.error = error
    }
}

public struct WorkerRequest: Codable {
    public var id: Int
    public var path: String
    /// Optional x, y, width, height (fractions of the photo): look closely in this area for one face.
    public var region: [Double]?
    public init(id: Int, path: String, region: [Double]? = nil) { self.id = id; self.path = path; self.region = region }
}

public struct WorkerFace: Codable, Equatable {
    /// x, y, width, height
    public var box: [Double]
    /// x, y for the five landmarks
    public var landmarks: [Double]
    public var score: Float
    public var embedding: [Float]
    public init(box: [Double], landmarks: [Double], score: Float, embedding: [Float]) {
        self.box = box; self.landmarks = landmarks; self.score = score; self.embedding = embedding
    }
}

public struct WorkerResponse: Codable {
    public var id: Int
    public var ok: Bool
    public var error: String?
    /// Size of the picture as analysed (after turning it upright).
    public var width: Int
    public var height: Int
    public var faces: [WorkerFace]
    public init(id: Int, ok: Bool, error: String?, width: Int, height: Int, faces: [WorkerFace]) {
        self.id = id; self.ok = ok; self.error = error; self.width = width; self.height = height; self.faces = faces
    }
}
