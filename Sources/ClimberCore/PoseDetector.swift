import CoreImage
import CoreML
import CoreVideo
import Foundation

/// One person found by the pose model. All coordinates are normalized to the display frame
/// with a bottom-left origin (the Vision / Core Image convention).
public struct PersonDetection: Sendable, Codable {
    public var box: CGRect
    public var score: Float
    /// 17 COCO keypoints: x, y, confidence.
    public var keypoints: [SIMD3<Float>]
    /// Normalized colour histogram of the torso (mostly clothing), for telling people apart.
    public var signature: [Float] = []
    /// Found by the zoomed second look, not by the first pass over the whole frame (nil in older saved work).
    public var secondLook: Bool?

    /// 0 = identical colours, 1 = nothing in common (Hellinger distance).
    public func colourDistance(to other: [Float]) -> Float {
        guard signature.count == other.count, !other.isEmpty else { return 0 }
        var bc: Float = 0
        for i in 0..<other.count { bc += (signature[i] * other[i]).squareRoot() }
        return max(0, 1 - bc).squareRoot()
    }

    /// Midpoint of the shoulders and hips that are visible: a steadier target than the box centre,
    /// which moves every time an arm or leg reaches out.
    public var torso: CGPoint? {
        let ids = [5, 6, 11, 12] // shoulders, hips
        let seen = ids.map { keypoints[$0] }.filter { $0.z > 0.5 }
        guard seen.count >= 2 else { return nil }
        let x = seen.map { Double($0.x) }.reduce(0, +) / Double(seen.count)
        let y = seen.map { Double($0.y) }.reduce(0, +) / Double(seen.count)
        return CGPoint(x: x, y: y)
    }
}

/// YOLO pose model (Ultralytics export, raw 1×56×N output) run through Core ML.
public final class PoseDetector: @unchecked Sendable {
    public let name: String
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let width: Int
    private let height: Int
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    public var minScore: Float = 0.25

    public enum DetectorError: LocalizedError {
        case modelNotFound
        case badModel(String)
        public var errorDescription: String? {
            switch self {
            case .modelNotFound: return "No YOLO pose model found (yolo26m-pose / yolo26s-pose)."
            case .badModel(let m): return "Unexpected model: \(m)"
            }
        }
    }

    /// Looks in $CT_MODEL, the app bundle's Resources, and ./Models.
    public static func defaultModelURL() -> URL? {
        if let env = ProcessInfo.processInfo.environment["CT_MODEL"] { return URL(fileURLWithPath: env) }
        let names = ["yolo26s-pose", "yolo26m-pose"]
        for name in names {
            for ext in ["mlmodelc", "mlpackage"] {
                if let url = Bundle.main.url(forResource: name, withExtension: ext) { return url }
                let local = URL(fileURLWithPath: "Models/\(name).\(ext)")
                if FileManager.default.fileExists(atPath: local.path) { return local }
            }
        }
        return nil
    }

    public init(modelURL: URL? = nil, computeUnits: MLComputeUnits? = nil) throws {
        guard let url = modelURL ?? Self.defaultModelURL() else { throw DetectorError.modelNotFound }
        let compiled = url.pathExtension == "mlmodelc" ? url : try MLModel.compileModel(at: url)
        let config = MLModelConfiguration()
        switch ProcessInfo.processInfo.environment["CT_UNITS"] {
        case "ane": config.computeUnits = .cpuAndNeuralEngine
        case "gpu": config.computeUnits = .cpuAndGPU
        case "cpu": config.computeUnits = .cpuOnly
        default: config.computeUnits = .all
        }
        if let computeUnits { config.computeUnits = computeUnits }
        model = try MLModel(contentsOf: compiled, configuration: config)
        name = url.deletingPathExtension().lastPathComponent

        let desc = model.modelDescription
        guard let input = desc.inputDescriptionsByName.first,
              let constraint = input.value.imageConstraint,
              let output = desc.outputDescriptionsByName.first else {
            throw DetectorError.badModel("expected one image input and one output")
        }
        inputName = input.key
        outputName = output.key
        width = constraint.pixelsWide
        height = constraint.pixelsHigh
    }

    /// Detect people in a decoded video frame. `orientation` turns the buffer upright.
    public func detect(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [PersonDetection] {
        try detect(image: CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation))
    }

    public func detect(cgImage: CGImage) throws -> [PersonDetection] {
        try detect(image: CIImage(cgImage: cgImage))
    }

    /// `image` must be upright. Letterboxes it into the model input the way Ultralytics does.
    public func detect(image source: CIImage) throws -> [PersonDetection] {
        let image = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
        let iw = image.extent.width, ih = image.extent.height
        let s = min(CGFloat(width) / iw, CGFloat(height) / ih)
        let padX = (CGFloat(width) - iw * s) / 2
        let padY = (CGFloat(height) - ih * s) / 2

        let buffer = try makeBuffer()
        let gray = CIImage(color: CIColor(red: 114 / 255, green: 114 / 255, blue: 114 / 255))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let placed = image
            .transformed(by: CGAffineTransform(scaleX: s, y: s).concatenating(CGAffineTransform(translationX: padX, y: padY)))
            .composited(over: gray)
        context.render(placed, to: buffer)

        let input = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)])
        let result = try model.prediction(from: input)
        guard let array = result.featureValue(for: outputName)?.multiArrayValue else {
            throw DetectorError.badModel("output is not a multi-array")
        }
        var people = decode(array, scale: s, padX: padX, padY: padY, imageSize: CGSize(width: iw, height: ih))
        addSignatures(&people, buffer: buffer, scale: s, padX: padX, padY: padY, imageSize: CGSize(width: iw, height: ih))
        return people
    }

    /// Hue histogram (12 bins) plus 4 brightness bins for grey/black/white/skin-less pixels,
    /// sampled over the torso in the model input buffer that was already rendered.
    private func addSignatures(_ people: inout [PersonDetection], buffer: CVPixelBuffer,
                               scale s: CGFloat, padX: CGFloat, padY: CGFloat, imageSize: CGSize) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let px = base.assumingMemoryBound(to: UInt8.self)

        // Normalized (bottom-left) → model pixel (top-left).
        func mx(_ x: CGFloat) -> CGFloat { x * imageSize.width * s + padX }
        func my(_ y: CGFloat) -> CGFloat { (1 - y) * imageSize.height * s + padY }

        for i in people.indices {
            let p = people[i]
            let torsoIDs = [5, 6, 11, 12].map { p.keypoints[$0] }.filter { $0.z > 0.5 }
            var region: CGRect
            if torsoIDs.count >= 3 {
                let xs = torsoIDs.map { CGFloat($0.x) }, ys = torsoIDs.map { CGFloat($0.y) }
                region = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                region = region.insetBy(dx: -region.width * 0.1, dy: 0)
            } else {
                let b = p.box
                region = CGRect(x: b.minX + b.width * 0.25, y: b.minY + b.height * 0.4, width: b.width * 0.5, height: b.height * 0.4)
            }
            let x0 = mx(region.minX), x1 = mx(region.maxX)
            let y0 = my(region.maxY), y1 = my(region.minY)
            var hist = [Float](repeating: 0, count: 16)
            var count: Float = 0
            let n = 12
            for gy in 0..<n {
                for gx in 0..<n {
                    let x = Int(x0 + (x1 - x0) * (CGFloat(gx) + 0.5) / CGFloat(n))
                    let y = Int(y0 + (y1 - y0) * (CGFloat(gy) + 0.5) / CGFloat(n))
                    guard x >= 0, y >= 0, x < width, y < height else { continue }
                    let o = y * rowBytes + x * 4 // BGRA
                    let b = Float(px[o]) / 255, g = Float(px[o + 1]) / 255, r = Float(px[o + 2]) / 255
                    let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
                    let sat = mx > 0 ? d / mx : 0
                    if sat < 0.2 || mx < 0.15 {
                        hist[12 + min(3, Int(mx * 4))] += 1
                    } else {
                        var h: Float
                        if mx == r { h = (g - b) / d } else if mx == g { h = 2 + (b - r) / d } else { h = 4 + (r - g) / d }
                        h = (h < 0 ? h + 6 : h) / 6
                        hist[min(11, Int(h * 12))] += 1
                    }
                    count += 1
                }
            }
            if count > 0 { people[i].signature = hist.map { $0 / count } }
        }
    }

    private func makeBuffer() throws -> CVPixelBuffer {
        if pool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw DetectorError.badModel("could not allocate input buffer")
        }
        return buffer
    }

    private func decode(_ array: MLMultiArray, scale s: CGFloat, padX: CGFloat, padY: CGFloat, imageSize: CGSize) -> [PersonDetection] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard shape.count == 3, shape[1] == 56 else { return [] }
        let n = shape[2]
        let cs = strides[1], ns = strides[2]

        func read<T: BinaryFloatingPoint>(_ p: UnsafeBufferPointer<T>) -> [PersonDetection] {
            func v(_ c: Int, _ i: Int) -> CGFloat { CGFloat(p[c * cs + i * ns]) }
            // Model space is top-left origin, letterboxed. Map back to normalized, bottom-left.
            func nx(_ x: CGFloat) -> CGFloat { (x - padX) / s / imageSize.width }
            func ny(_ y: CGFloat) -> CGFloat { 1 - (y - padY) / s / imageSize.height }

            var found: [PersonDetection] = []
            for i in 0..<n {
                let score = Float(v(4, i))
                guard score >= minScore else { continue }
                let cx = v(0, i), cy = v(1, i), w = v(2, i), h = v(3, i)
                let box = CGRect(x: nx(cx - w / 2), y: ny(cy + h / 2), width: w / s / imageSize.width, height: h / s / imageSize.height)
                var kps: [SIMD3<Float>] = []
                kps.reserveCapacity(17)
                for k in 0..<17 {
                    kps.append(SIMD3(Float(nx(v(5 + k * 3, i))), Float(ny(v(6 + k * 3, i))), Float(v(7 + k * 3, i))))
                }
                found.append(PersonDetection(box: box, score: score, keypoints: kps))
            }
            return nms(found)
        }

        switch array.dataType {
        case .float16:
            return array.withUnsafeBufferPointer(ofType: Float16.self) { read($0) }
        case .double:
            return array.withUnsafeBufferPointer(ofType: Double.self) { read($0) }
        default:
            return array.withUnsafeBufferPointer(ofType: Float.self) { read($0) }
        }
    }

    private func nms(_ dets: [PersonDetection], iou threshold: CGFloat = 0.5) -> [PersonDetection] {
        var kept: [PersonDetection] = []
        for d in dets.sorted(by: { $0.score > $1.score }) {
            if kept.allSatisfy({ iou($0.box, d.box) < threshold }) { kept.append(d) }
            if kept.count >= 30 { break }
        }
        return kept
    }
}

func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isNull else { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
}
