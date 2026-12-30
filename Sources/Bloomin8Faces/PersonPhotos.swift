import Foundation

/// The photos a person appears in, split by where they live.
public struct PersonPhotos {
    /// Files on this Mac (the local folder, or photos dropped into the app).
    public var local: [URL] = []
    /// Pictures that came from a frame: which frame, the picture's path on it, and the saved copy.
    public var frame: [(profile: UUID, devicePath: String, copy: URL)] = []

    public init() {}

    public var isEmpty: Bool { local.isEmpty && frame.isEmpty }
    public var count: Int { local.count + frame.count }
}

extension PeopleStore {
    /// Every photo this person is in, once each, leaving out any that have gone missing.
    public func photos(ofPerson id: Int64) -> PersonPhotos {
        var result = PersonPhotos()
        var seen = Set<String>()
        for face in faces(ofPerson: id) where seen.insert(face.path).inserted {
            guard FileManager.default.fileExists(atPath: face.path) else { continue }
            if let location = FramePhotoCache.frameLocation(ofCachePath: face.path) {
                result.frame.append((location.profile, location.devicePath, URL(fileURLWithPath: face.path)))
            } else {
                result.local.append(URL(fileURLWithPath: face.path))
            }
        }
        return result
    }
}

extension PeopleStore {
    /// The photos that have all of these people in them, split by where they live.
    public func photos(ofAll people: [Int64]) -> PersonPhotos {
        if people.count == 1 { return photos(ofPerson: people[0]) }
        var result = PersonPhotos()
        for path in photoPaths(withAll: people) where FileManager.default.fileExists(atPath: path) {
            if let location = FramePhotoCache.frameLocation(ofCachePath: path) {
                result.frame.append((location.profile, location.devicePath, URL(fileURLWithPath: path)))
            } else {
                result.local.append(URL(fileURLWithPath: path))
            }
        }
        return result
    }
}
