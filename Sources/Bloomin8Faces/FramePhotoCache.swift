import Foundation

/// Upright copies of photos taken from the frame, kept so they can be scanned
/// and shown without asking the frame again. Layout: <root>/<frame id>/<gallery>/<file>.
public enum FramePhotoCache {
    public static var root: URL {
        PeopleStore.defaultURL.deletingLastPathComponent().appendingPathComponent("FrameFaces", isDirectory: true)
    }

    public static func directory(profile: UUID) -> URL {
        root.appendingPathComponent(profile.uuidString, isDirectory: true)
    }

    public static func fileURL(profile: UUID, gallery: String, filename: String) -> URL {
        directory(profile: profile).appendingPathComponent(gallery, isDirectory: true).appendingPathComponent(filename)
    }

    /// For a file inside the cache: which frame, and the picture's path on that frame.
    public static func frameLocation(ofCachePath path: String) -> (profile: UUID, devicePath: String)? {
        let rootPath = root.path + "/"
        guard path.hasPrefix(rootPath) else { return nil }
        let parts = path.dropFirst(rootPath.count).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, let profile = UUID(uuidString: parts[0]) else { return nil }
        let gallery = parts[1], filename = parts[2...].joined(separator: "/")
        return (profile, "/gallerys/\(gallery)/\(filename)")
    }

    /// Every cached file for a frame.
    public static func files(profile: UUID) -> [URL] {
        let directory = directory(profile: profile)
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    public static func removeAll() { try? FileManager.default.removeItem(at: root) }
}
