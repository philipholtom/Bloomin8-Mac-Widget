import Foundation

/// Talks to one face worker process. The worker locks itself out of the network
/// before doing anything and says so in its first message; this refuses to use
/// a worker that doesn't.
public final class FaceWorkerClient: @unchecked Sendable {
    private let workerURL: URL
    private let resources: URL
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private var nextID = 0
    private let queue = DispatchQueue(label: "bloomin8.faces.worker", qos: .utility)

    /// The worker executable inside the app bundle.
    public static var bundledWorkerURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Bloomin8FaceWorker")
    }

    public init(workerURL: URL = FaceWorkerClient.bundledWorkerURL, resources: URL) {
        self.workerURL = workerURL
        self.resources = resources
    }

    deinit { stop() }

    /// Starts the worker and checks its greeting.
    public func start() throws {
        try queue.sync {
            if process?.isRunning == true { return }
            guard FileManager.default.isExecutableFile(atPath: workerURL.path) else {
                throw FaceError.unavailable("the face worker is missing from the app.")
            }
            let task = Process()
            task.executableURL = workerURL
            task.arguments = [resources.path]
            let toWorker = Pipe(), fromWorker = Pipe()
            task.standardInput = toWorker
            task.standardOutput = fromWorker
            task.standardError = FileHandle.nullDevice
            try task.run()
            process = task
            input = toWorker.fileHandleForWriting
            output = fromWorker.fileHandleForReading
            buffer = Data()
            guard let line = readLine(), let hello = try? JSONDecoder().decode(WorkerHello.self, from: line) else {
                stopLocked()
                throw FaceError.unavailable("the face worker didn't start.")
            }
            guard hello.ready else {
                stopLocked()
                throw FaceError.unavailable(hello.error ?? "the face worker couldn't start.")
            }
            guard hello.networkBlocked else {
                stopLocked()
                throw FaceError.unavailable("the face worker could not confirm it is cut off from the network, so it was not used.")
            }
        }
    }

    public func stop() { queue.sync { stopLocked() } }

    private func stopLocked() {
        try? input?.close()
        process?.terminate()
        process = nil; input = nil; output = nil
    }

    /// Finds the faces in the photo at `path`.
    public func analyze(path: String, region: [Double]? = nil) async throws -> WorkerResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.process?.isRunning == true, let input = self.input else { throw FaceError.failed("the face worker stopped") }
                    self.nextID += 1
                    let request = WorkerRequest(id: self.nextID, path: path, region: region)
                    try input.write(contentsOf: try JSONEncoder().encode(request) + Data([0x0A]))
                    guard let line = self.readLine() else { throw FaceError.failed("the face worker stopped") }
                    let response = try JSONDecoder().decode(WorkerResponse.self, from: line)
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The next line from the worker, or nil when it has gone.
    private func readLine() -> Data? {
        guard let output else { return nil }
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            let chunk = output.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
        }
    }
}
