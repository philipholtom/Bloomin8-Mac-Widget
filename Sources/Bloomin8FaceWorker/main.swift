import Bloomin8Core
import Bloomin8Faces
import CFaceRuntime
import Foundation

// The face worker: reads one photo path per line on stdin, answers with the
// faces found on stdout. Its first act is to forbid itself the network, and it
// refuses to work unless that is confirmed, so nothing it runs, the machine
// learning library included, can send anything anywhere.

func send<T: Encodable>(_ value: T) {
    guard let data = try? JSONEncoder().encode(value) else { return }
    FileHandle.standardOutput.write(data + Data([0x0A]))
}

var error = [CChar](repeating: 0, count: 512)
guard fr_block_network(&error, error.count) == 0, fr_network_is_blocked() == 1 else {
    send(WorkerHello(ready: false, networkBlocked: false, error: "Couldn't lock out the network: \(String(cString: error))"))
    exit(2)
}

guard CommandLine.arguments.count > 1 else {
    send(WorkerHello(ready: false, networkBlocked: true, error: "No resources folder given."))
    exit(2)
}
let engine: FaceEngine
do {
    engine = try FaceEngine(resources: URL(fileURLWithPath: CommandLine.arguments[1]))
} catch {
    send(WorkerHello(ready: false, networkBlocked: true, error: error.localizedDescription))
    exit(3)
}
send(WorkerHello(ready: true, networkBlocked: true, error: nil))

while let line = readLine(strippingNewline: true) {
    guard let request = try? JSONDecoder().decode(WorkerRequest.self, from: Data(line.utf8)) else { continue }
    autoreleasepool {
        do {
            let analysis = try engine.analyze(path: request.path, region: request.region)
            send(WorkerResponse(id: request.id, ok: true, error: nil, width: analysis.width, height: analysis.height, faces: analysis.faces))
        } catch {
            send(WorkerResponse(id: request.id, ok: false, error: error.localizedDescription, width: 0, height: 0, faces: []))
        }
    }
}
