import AppKit
import Bloomin8Core
import CoreGraphics
import Foundation

/// One face found in a photo.
public struct DetectedFace: Equatable {
    /// The face's box in pixels of the analysed image (top-left origin).
    public var box: CGRect
    /// Right eye, left eye, nose, right and left mouth corner (as the viewer sees
    /// them: the first is on the image's left), in the same pixels.
    public var landmarks: [CGPoint]
    public var score: Float
    /// A 128-number fingerprint, scaled to length 1, so the dot product of two is
    /// their cosine similarity. Nil when the face couldn't be aligned.
    public var embedding: [Float]?
}

/// Finds faces (YuNet) and fingerprints them (SFace), all on this Mac.
public final class FaceEngine: @unchecked Sendable {
    public static let embeddingSize = 128

    private let detector: OnnxModel
    private let recognizer: OnnxModel
    private let detectorSide = 640

    /// Where the runtime and models are bundled: the app's Resources folder.
    public static func resourcesURL() -> URL? { Bundle.main.resourceURL }

    /// Whether this Mac can run the runtime at all (Apple Silicon, macOS 14+).
    public static var isSupportedPlatform: Bool {
        #if arch(arm64)
        if #available(macOS 14.0, *) { return true }
        #endif
        return false
    }

    public init(resources: URL) throws {
        guard Self.isSupportedPlatform else { throw FaceError.unavailable("it needs an Apple Silicon Mac running macOS 14 or later.") }
        try OnnxModel.loadRuntime(at: resources.appendingPathComponent("Runtime/libonnxruntime.dylib").path)
        detector = try OnnxModel(path: resources.appendingPathComponent("Models/yunet.onnx").path, threads: 2)
        recognizer = try OnnxModel(path: resources.appendingPathComponent("Models/sface.onnx").path, threads: 2)
    }

    // MARK: - Public

    /// Every face in `image`, with fingerprints. `minScore` is the detector's confidence floor.
    public func faces(in image: CGImage, minScore: Float = 0.75) throws -> [DetectedFace] {
        var found = try detect(image, minScore: minScore)
        for index in found.indices {
            found[index].embedding = try embedding(for: image, landmarks: found[index].landmarks)
        }
        return found
    }

    // MARK: - Detection

    func detect(_ image: CGImage, minScore: Float) throws -> [DetectedFace] {
        let side = detectorSide
        let scale = CGFloat(side) / CGFloat(max(image.width, image.height))
        let drawn = CGSize(width: (CGFloat(image.width) * scale).rounded(), height: (CGFloat(image.height) * scale).rounded())
        guard let pixels = Self.bgrPlanes(of: image, drawnAt: drawn, canvas: side) else { throw FaceError.failed("couldn't read the photo") }
        let outputs = try detector.run(pixels, shape: [1, 3, side, side])
        func output(_ name: String) -> [Float] { outputs.first { $0.name == name }?.data ?? [] }

        var candidates: [DetectedFace] = []
        for stride in [8, 16, 32] {
            let cls = output("cls_\(stride)"), obj = output("obj_\(stride)")
            let bbox = output("bbox_\(stride)"), kps = output("kps_\(stride)")
            let cols = side / stride
            let count = cols * cols
            guard cls.count >= count, obj.count >= count, bbox.count >= count * 4, kps.count >= count * 10 else { continue }
            for index in 0..<count {
                let c = min(max(cls[index], 0), 1), o = min(max(obj[index], 0), 1)
                let score = (c * o).squareRoot()
                guard score >= minScore else { continue }
                let row = index / cols, col = index % cols
                let s = Float(stride)
                let cx = (Float(col) + bbox[index * 4]) * s
                let cy = (Float(row) + bbox[index * 4 + 1]) * s
                let w = exp(bbox[index * 4 + 2]) * s
                let h = exp(bbox[index * 4 + 3]) * s
                var points: [CGPoint] = []
                for n in 0..<5 {
                    let x = (kps[index * 10 + 2 * n] + Float(col)) * s
                    let y = (kps[index * 10 + 2 * n + 1] + Float(row)) * s
                    points.append(CGPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale))
                }
                let box = CGRect(x: CGFloat(cx - w / 2) / scale, y: CGFloat(cy - h / 2) / scale,
                                 width: CGFloat(w) / scale, height: CGFloat(h) / scale)
                candidates.append(DetectedFace(box: box, landmarks: points, score: score, embedding: nil))
            }
        }
        return Self.suppress(candidates, overlap: 0.3).filter { face in
            // Drop anything mostly outside the photo.
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            return face.box.intersection(bounds).width * face.box.intersection(bounds).height > face.box.width * face.box.height * 0.6
        }
    }

    /// Keeps the best box from each cluster of overlapping ones.
    static func suppress(_ faces: [DetectedFace], overlap: CGFloat) -> [DetectedFace] {
        var kept: [DetectedFace] = []
        for face in faces.sorted(by: { $0.score > $1.score }) {
            if kept.contains(where: { iou($0.box, face.box) > overlap }) { continue }
            kept.append(face)
        }
        return kept
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    // MARK: - Fingerprint

    /// The standard five-point layout of an aligned 112x112 face that SFace was trained on.
    static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014), CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041)
    ]

    func embedding(for image: CGImage, landmarks: [CGPoint]) throws -> [Float]? {
        guard landmarks.count == 5, let transform = Self.similarity(from: landmarks, to: Self.template),
              let aligned = Self.alignedCrop(of: image, transform: transform, side: 112),
              let pixels = Self.bgrPlanes(of: aligned, drawnAt: CGSize(width: 112, height: 112), canvas: 112)
        else { return nil }
        let outputs = try recognizer.run(pixels, shape: [1, 3, 112, 112])
        guard var vector = outputs.first?.data, vector.count == Self.embeddingSize else { return nil }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return nil }
        for i in vector.indices { vector[i] /= norm }
        return vector
    }

    /// The scale + rotation + shift that best moves `source` onto `target` (least squares).
    static func similarity(from source: [CGPoint], to target: [CGPoint]) -> CGAffineTransform? {
        guard source.count == target.count, source.count >= 2 else { return nil }
        let n = CGFloat(source.count)
        let sm = CGPoint(x: source.reduce(0) { $0 + $1.x } / n, y: source.reduce(0) { $0 + $1.y } / n)
        let tm = CGPoint(x: target.reduce(0) { $0 + $1.x } / n, y: target.reduce(0) { $0 + $1.y } / n)
        var dot: CGFloat = 0, cross: CGFloat = 0, norm: CGFloat = 0
        for (s, t) in zip(source, target) {
            let sx = s.x - sm.x, sy = s.y - sm.y, tx = t.x - tm.x, ty = t.y - tm.y
            dot += sx * tx + sy * ty
            cross += sx * ty - sy * tx
            norm += sx * sx + sy * sy
        }
        guard norm > 1e-6 else { return nil }
        let a = dot / norm, b = cross / norm
        // [x'] = [a -b][x] + t
        // [y']   [b  a][y]
        let tx = tm.x - (a * sm.x - b * sm.y)
        let ty = tm.y - (b * sm.x + a * sm.y)
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    /// The photo warped by `transform` (top-left pixel coordinates) into a `side` x `side` square.
    static func alignedCrop(of image: CGImage, transform: CGAffineTransform, side: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.translateBy(x: 0, y: CGFloat(side))
        context.scaleBy(x: 1, y: -1)
        context.concatenate(transform)
        context.translateBy(x: 0, y: CGFloat(image.height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    // MARK: - Pixels

    /// The image drawn at `size` in the top-left of a black `canvas` square, as
    /// float planes in B, G, R order, values 0...255 (what both models expect).
    static func bgrPlanes(of image: CGImage, drawnAt size: CGSize, canvas: Int) -> [Float]? {
        guard let context = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: canvas * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
        // Bitmap rows run top-down in memory, so draw with the picture's top at the canvas top.
        context.draw(image, in: CGRect(x: 0, y: CGFloat(canvas) - size.height, width: size.width, height: size.height))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: canvas * canvas * 4)
        let plane = canvas * canvas
        var planes = [Float](repeating: 0, count: plane * 3)
        for i in 0..<plane {
            planes[i] = Float(bytes[i * 4 + 2])            // B
            planes[plane + i] = Float(bytes[i * 4 + 1])    // G
            planes[2 * plane + i] = Float(bytes[i * 4])    // R
        }
        return planes
    }
}

// MARK: - Whole photos

extension FaceEngine {
    /// Decodes the photo at `path` (upright) and finds its faces.
    public func analyze(path: String, maxPixelSize: Int = 1600, region: [Double]? = nil) throws -> (width: Int, height: Int, faces: [WorkerFace]) {
        if let region, region.count == 4 { return try analyzeRegion(path: path, region: region) }
        guard let image = loadUprightCGImage(at: URL(fileURLWithPath: path), maxPixelSize: maxPixelSize) else {
            throw FaceError.failed("couldn't read the photo")
        }
        let w = Double(image.width), h = Double(image.height)
        let faces: [WorkerFace] = try self.faces(in: image).compactMap { face in
            guard let embedding = face.embedding else { return nil }
            return WorkerFace(
                box: [face.box.minX / w, face.box.minY / h, face.box.width / w, face.box.height / h],
                landmarks: face.landmarks.flatMap { [Double($0.x) / w, Double($0.y) / h] },
                score: face.score, embedding: embedding)
        }
        return (image.width, image.height, faces)
    }
}

extension FaceEngine {
    /// A close look at one area of a photo, for a face the full-photo pass missed. The area is
    /// cut out at high resolution with some room around it, so small faces are seen large.
    /// Returns the face nearest the middle of the area, in whole-photo fractions.
    func analyzeRegion(path: String, region: [Double]) throws -> (width: Int, height: Int, faces: [WorkerFace]) {
        guard let image = loadUprightCGImage(at: URL(fileURLWithPath: path), maxPixelSize: 4000) else {
            throw FaceError.failed("couldn't read the photo")
        }
        let w = Double(image.width), h = Double(image.height)
        let drawn = CGRect(x: region[0] * w, y: region[1] * h, width: region[2] * w, height: region[3] * h)
        let padded = drawn.insetBy(dx: -drawn.width * 0.3, dy: -drawn.height * 0.3)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        guard padded.width >= 16, padded.height >= 16, let crop = image.cropping(to: padded) else {
            throw FaceError.failed("that area is too small")
        }
        let centre = CGPoint(x: drawn.midX - padded.minX, y: drawn.midY - padded.minY)
        let found = try faces(in: crop, minScore: 0.4).filter { $0.embedding != nil }
        guard let best = found.min(by: { hypot($0.box.midX - centre.x, $0.box.midY - centre.y) < hypot($1.box.midX - centre.x, $1.box.midY - centre.y) }),
              let embedding = best.embedding else {
            return (image.width, image.height, [])
        }
        let face = WorkerFace(
            box: [(padded.minX + best.box.minX) / w, (padded.minY + best.box.minY) / h, best.box.width / w, best.box.height / h],
            landmarks: best.landmarks.flatMap { [(padded.minX + Double($0.x)) / w, (padded.minY + Double($0.y)) / h] },
            score: best.score, embedding: embedding)
        return (image.width, image.height, [face])
    }
}

// MARK: - Face pictures for the People screen

/// Little cropped pictures of faces, drawn from the photos on demand.
public enum FaceThumbnail {
    private static let cache: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 800
        return cache
    }()

    /// The face with some room around it, `size` points square. Decodes the photo,
    /// so call it off the main thread.
    public static func image(for face: StoredFace, size: CGFloat = 160) -> NSImage? {
        if let cached = cache.object(forKey: NSNumber(value: face.id)) { return cached }
        guard let photo = loadUprightCGImage(at: URL(fileURLWithPath: face.path), maxPixelSize: 1600) else { return nil }
        let w = Double(photo.width), h = Double(photo.height)
        let cx = (face.box[0] + face.box[2] / 2) * w, cy = (face.box[1] + face.box[3] / 2) * h
        let side = max(face.box[2] * w, face.box[3] * h) * 1.7
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard let crop = photo.cropping(to: rect.integral) else { return nil }
        let image = NSImage(cgImage: crop, size: NSSize(width: size, height: size))
        cache.setObject(image, forKey: NSNumber(value: face.id))
        return image
    }
}
