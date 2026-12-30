import CFaceRuntime
import Foundation

public enum FaceError: LocalizedError {
    case unavailable(String)
    case failed(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable(let why): return "Face recognition isn't available: \(why)"
        case .failed(let why): return "Face recognition failed: \(why)"
        }
    }
}

/// One tensor out of a model run.
struct ModelOutput {
    let name: String
    let shape: [Int]
    let data: [Float]
}

/// A model file opened in the ONNX Runtime, with one float input.
final class OnnxModel {
    private let handle: OpaquePointer
    let inputName: String
    /// The input shape, with -1 where a dimension is free.
    let inputShape: [Int]
    let outputNames: [String]

    private static let loadLock = NSLock()
    private static var loadError: String?
    private static var loaded = false

    /// Loads the runtime library once.
    static func loadRuntime(at path: String) throws {
        loadLock.lock(); defer { loadLock.unlock() }
        if loaded { return }
        var error = [CChar](repeating: 0, count: 512)
        if fr_load(path, &error, error.count) != 0 {
            let message = String(cString: error)
            loadError = message
            throw FaceError.unavailable(message)
        }
        loaded = true
    }

    init(path: String, threads: Int = 2) throws {
        var error = [CChar](repeating: 0, count: 512)
        guard let handle = fr_open(path, Int32(threads), &error, error.count) else {
            throw FaceError.unavailable("couldn't open \((path as NSString).lastPathComponent): \(String(cString: error))")
        }
        self.handle = handle
        var name = [CChar](repeating: 0, count: 128)
        var shape = [Int64](repeating: 0, count: 8)
        var rank = 0
        fr_input_info(handle, 0, &name, name.count, &shape, shape.count, &rank)
        inputName = String(cString: name)
        inputShape = (0..<min(rank, 8)).map { Int(shape[$0]) }
        outputNames = (0..<fr_output_count(handle)).map { index in
            var n = [CChar](repeating: 0, count: 128)
            fr_output_name(handle, index, &n, n.count)
            return String(cString: n)
        }
    }

    deinit { fr_close(handle) }

    func run(_ input: [Float], shape: [Int]) throws -> [ModelOutput] {
        var error = [CChar](repeating: 0, count: 512)
        let dims = shape.map { Int64($0) }
        var outputs = [FROutput](repeating: FROutput(), count: max(outputNames.count, 1))
        var count = 0
        let status = input.withUnsafeBufferPointer { buffer in
            fr_run(handle, buffer.baseAddress, dims, dims.count, &outputs, outputs.count, &count, &error, error.count)
        }
        defer { fr_free_outputs(&outputs, count) }
        guard status == 0 else { throw FaceError.failed(String(cString: error)) }
        return (0..<count).map { index in
            let out = outputs[index]
            let name = withUnsafeBytes(of: out.name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let shape = withUnsafeBytes(of: out.shape) { raw in
                Array(raw.bindMemory(to: Int64.self).prefix(out.rank)).map { Int($0) }
            }
            return ModelOutput(name: name, shape: shape, data: Array(UnsafeBufferPointer(start: out.data, count: out.count)))
        }
    }
}
