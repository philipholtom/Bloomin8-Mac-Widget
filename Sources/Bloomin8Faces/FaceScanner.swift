import Bloomin8Core
import Foundation

/// Scans a folder of photos for faces and groups them. Only photos that are new
/// or changed since the last scan are looked at.
public final class FaceScanner: @unchecked Sendable {
    public struct Progress: Sendable {
        public var scanned: Int
        public var total: Int
        public var faces: Int
        public var current: String
        public var finished: Bool

        public init(scanned: Int, total: Int, faces: Int, current: String, finished: Bool) {
            self.scanned = scanned; self.total = total; self.faces = faces; self.current = current; self.finished = finished
        }
    }

    public static let localSource = "local"
    public static let droppedSource = "dropped"
    public static func frameSource(profile: UUID) -> String { "frame:\(profile.uuidString)" }

    private let store: PeopleStore
    private let workerURL: URL
    private let resources: URL
    private let workers: Int

    public init(store: PeopleStore, workerURL: URL = FaceWorkerClient.bundledWorkerURL, resources: URL, workers: Int = 2) {
        self.store = store
        self.workerURL = workerURL
        self.resources = resources
        self.workers = max(1, workers)
    }

    /// Scans `folder`. `progress` is called as it goes. Throws if the face
    /// worker can't start; stops quietly when the task is cancelled.
    /// With `forgetMissing`, photos of the local library no longer in `folder` are forgotten:
    /// only right when `folder` is the whole library, not one folder inside it.
    public func scan(folder: URL, forgetMissing: Bool = true, progress: @escaping @Sendable (Progress) -> Void) async throws {
        let all = await Task.detached(priority: .utility) { ImageFolder.enumerateImages(in: folder) }.value
        if forgetMissing { store.prune(source: Self.localSource, keeping: Set(all.map(\.path))) }
        try await scan(files: all, source: Self.localSource, progress: progress)
    }

    /// Scans exactly these photos under `source`, skipping any already scanned and unchanged.
    public func scan(files all: [URL], source: String, progress: @escaping @Sendable (Progress) -> Void) async throws {
        // What's new or changed.
        var pending: [(url: URL, mtime: Double, size: Int)] = []
        for url in all {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let size = values?.fileSize ?? 0
            if !store.isScanned(source: source, path: url.path, mtime: mtime, size: size) { pending.append((url, mtime, size)) }
        }
        let total = pending.count
        var done = 0, faceCount = 0
        progress(Progress(scanned: 0, total: total, faces: 0, current: "", finished: total == 0))
        if total == 0 { _ = try FaceGrouper.group(store); return }

        let clients = (0..<workers).map { _ in FaceWorkerClient(workerURL: workerURL, resources: resources) }
        for client in clients { try client.start() }
        defer { clients.forEach { $0.stop() } }

        try await withThrowingTaskGroup(of: (Int, Int)?.self) { group in
            var next = 0
            func launch(_ client: FaceWorkerClient) {
                guard next < pending.count, !Task.isCancelled else { return }
                let item = pending[next]; next += 1
                group.addTask { [store] in
                    guard !Task.isCancelled else { return nil }
                    let response = try await client.analyze(path: item.url.path)
                    if response.ok {
                        try store.record(source: source, path: item.url.path, mtime: item.mtime, size: item.size,
                                         width: response.width, height: response.height, faces: response.faces)
                        return (1, response.faces.count)
                    }
                    // A photo that can't be read is noted as having no faces, so it isn't retried every time.
                    try store.record(source: source, path: item.url.path, mtime: item.mtime, size: item.size, width: 1, height: 1, faces: [])
                    return (1, 0)
                }
            }
            for client in clients { launch(client) }
            var index = 0
            while let result = try await group.next() {
                if let (photos, faces) = result {
                    done += photos; faceCount += faces
                    progress(Progress(scanned: done, total: total, faces: faceCount,
                                      current: pending[min(done, total) - 1].url.lastPathComponent, finished: false))
                    if done % 400 == 0 { _ = try FaceGrouper.group(store) }
                }
                launch(clients[index % clients.count]); index += 1
            }
        }
        _ = try FaceGrouper.group(store)
        progress(Progress(scanned: done, total: total, faces: faceCount, current: "", finished: true))
    }
}
