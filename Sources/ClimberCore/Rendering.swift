import AVFoundation
import CoreImage

/// Thread-safe holder for the current crop path and look. The video composition reads it on
/// AVFoundation's render thread, so slider changes apply without rebuilding the composition.
public final class CropStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _path: CropPath?
    private var _lut: CubeLUT?
    private var _lutIntensity: Double = 1
    private var _timeMap: TimeMap?
    private var _skeleton: SkeletonTrack?
    public init() {}
    public var path: CropPath? {
        get { lock.withLock { _path } }
        set { lock.withLock { _path = newValue } }
    }
    /// Set when the rendered asset is retimed; nil means its times are source times.
    public var timeMap: TimeMap? {
        get { lock.withLock { _timeMap } }
        set { lock.withLock { _timeMap = newValue } }
    }
    public var skeleton: SkeletonTrack? {
        get { lock.withLock { _skeleton } }
        set { lock.withLock { _skeleton = newValue } }
    }
    public var lut: CubeLUT? {
        get { lock.withLock { _lut } }
        set { lock.withLock { _lut = newValue } }
    }
    public var lutIntensity: Double {
        get { lock.withLock { _lutIntensity } }
        set { lock.withLock { _lutIntensity = newValue } }
    }
}

/// Part of the clip to play slowly, in source seconds.
public struct SlowSegment: Sendable, Codable, Equatable, Identifiable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }
}

/// Output time → source time for a clip with slowed parts.
public struct TimeMap: Sendable {
    struct Piece { var out: Double; var source: Double; var length: Double; var slowdown: Double }
    let pieces: [Piece]
    public let duration: Double

    public init(start: Double, end: Double, slow: [SlowSegment], slowdown: Double) {
        var pieces: [Piece] = [], t = start, out = 0.0
        func add(to e: Double, _ k: Double) {
            guard e - t > 0.001 else { return }
            pieces.append(Piece(out: out, source: t, length: e - t, slowdown: k))
            out += (e - t) * k
            t = e
        }
        for s in slow.sorted(by: { $0.start < $1.start }) where s.end > t && s.start < end {
            add(to: max(s.start, t), 1)
            add(to: min(s.end, end), slowdown)
        }
        add(to: end, 1)
        self.pieces = pieces
        duration = out
    }

    public func source(at t: Double) -> Double {
        guard let p = pieces.last(where: { $0.out <= t }) ?? pieces.first else { return t }
        return p.source + (t - p.out) / p.slowdown
    }
}

public enum OutputCodec: String, CaseIterable, Identifiable, Sendable, Codable {
    case hevc = "HEVC"
    case h264 = "H.264"
    public var id: String { rawValue }
    public var fileExtension: String { self == .hevc ? "mov" : "mp4" }
    public var fileType: AVFileType { self == .hevc ? .mov : .mp4 }
    var preset: String { self == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality }
}

public enum OutputRate: String, CaseIterable, Identifiable, Sendable, Codable {
    case source = "Same as source"
    case fps30 = "30"
    case fps24 = "24"
    public var id: String { rawValue }
    /// Frame duration. A 59.94 source gives 29.97 and 23.976, so slow motion lands on whole source frames.
    func duration(sourceFPS: Double) -> CMTime? {
        let ntsc = abs(sourceFPS * 1.001 - (sourceFPS * 1.001).rounded()) < 0.005 && abs(sourceFPS - sourceFPS.rounded()) > 0.005
        switch self {
        case .source: return nil
        case .fps30: return ntsc ? CMTime(value: 1001, timescale: 30000) : CMTime(value: 1, timescale: 30)
        case .fps24: return ntsc ? CMTime(value: 1001, timescale: 24000) : CMTime(value: 1, timescale: 24)
        }
    }
}

/// Everything one export needs, fixed at the moment it was queued.
public struct ExportRequest: Sendable {
    public var source: URL
    public var output: URL
    public var start: Double
    public var end: Double
    public var samples: [TrackSample]
    public var framing: FramingSettings
    public var quality: OutputQuality
    public var codec: OutputCodec = .hevc
    public var rate: OutputRate = .source
    public var slow: [SlowSegment] = []
    public var slowdown: Double = 2.5
    public var skeleton = false
    public var lut: CubeLUT?
    public var lutIntensity: Double = 1
    public init(source: URL, output: URL, start: Double, end: Double, samples: [TrackSample], framing: FramingSettings, quality: OutputQuality) {
        self.source = source; self.output = output; self.start = start; self.end = end
        self.samples = samples; self.framing = framing; self.quality = quality
    }
}

/// The climber's joints over time, drawn over the picture.
public struct SkeletonTrack: Sendable {
    let samples: [TrackSample]
    static let bones = [(5, 7), (7, 9), (6, 8), (8, 10), (5, 6), (5, 11), (6, 12), (11, 12), (11, 13), (13, 15), (12, 14), (14, 16)]

    /// Joints are only drawn between analysed frames this close together. One per second is too few to follow limbs.
    static let maxGap = 0.2
    public static func isUsable(_ samples: [TrackSample]) -> Bool {
        let t = samples.filter { $0.keypoints != nil }.map(\.time)
        guard t.count > 1 else { return false }
        return zip(t, t.dropFirst()).map { $1 - $0 }.sorted()[(t.count - 1) / 2] < maxGap
    }

    public init(_ samples: [TrackSample]) {
        self.samples = samples.filter { $0.keypoints?.count == 17 }.sorted { $0.time < $1.time }
    }

    func joints(at t: Double) -> [SIMD3<Float>]? {
        var lo = 0, hi = samples.count
        while lo < hi { let m = (lo + hi) / 2; if samples[m].time <= t { lo = m + 1 } else { hi = m } }
        guard lo > 0, lo < samples.count else { return nil }
        let a = samples[lo - 1], b = samples[lo]
        guard b.time - a.time < Self.maxGap, let ka = a.keypoints, let kb = b.keypoints else { return nil }
        let f = Float((t - a.time) / (b.time - a.time))
        return zip(ka, kb).map { SIMD3($0.x + ($1.x - $0.x) * f, $0.y + ($1.y - $0.y) * f, min($0.z, $1.z)) }
    }

    /// A transparent picture with the skeleton. `crop` is in display pixels.
    func image(at t: Double, crop: CGRect, display: CGSize, size: CGSize, lens: LensCorrection? = nil) -> CIImage? {
        guard let joints = joints(at: t) else { return nil }
        let k = min(1, 1280 / max(size.width, size.height)) // drawn small and enlarged: thin lines do not need 4K
        let w = Int(size.width * k), h = Int(size.height * k)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        func pt(_ j: SIMD3<Float>) -> CGPoint {
            let filmed = CGPoint(x: CGFloat(j.x) * display.width, y: CGFloat(j.y) * display.height)
            let p = lens?.corrected(filmed) ?? filmed
            return CGPoint(x: (p.x - crop.minX) / crop.width * CGFloat(w), y: (p.y - crop.minY) / crop.height * CGFloat(h))
        }
        ctx.setLineCap(.round)
        ctx.setLineWidth(CGFloat(h) / 240)
        ctx.setStrokeColor(CGColor(srgbRed: 0.2, green: 1, blue: 0.5, alpha: 0.9))
        for (a, b) in Self.bones where joints[a].z > 0.4 && joints[b].z > 0.4 {
            ctx.move(to: pt(joints[a])); ctx.addLine(to: pt(joints[b]))
        }
        ctx.strokePath()
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
        let r = CGFloat(h) / 180
        for j in joints[5...] where j.z > 0.4 { let p = pt(j); ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        return ctx.makeImage().map { CIImage(cgImage: $0).transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(w), y: size.height / CGFloat(h))) }
    }
}

public enum Renderer {
    /// Runs one queued export from start to finish.
    public static func export(_ r: ExportRequest, progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: r.source)
        let info = try await VideoInfo.load(asset)
        let store = CropStore()
        store.path = CropPath(samples: r.samples, info: info, settings: r.framing)
        store.lut = r.lut
        store.lutIntensity = r.lutIntensity
        if r.skeleton { store.skeleton = SkeletonTrack(r.samples) }
        let size = CropPath.outputSize(display: info.displaySize, aspect: r.framing.aspect, quality: r.quality)
        let end = min(r.end, info.duration)
        var range = CMTimeRange(start: CMTime(seconds: r.start, preferredTimescale: 60000), end: CMTime(seconds: end, preferredTimescale: 60000))
        var source: AVAsset = asset
        if r.slow.contains(where: { $0.end > r.start && $0.start < end }) {
            let map = TimeMap(start: r.start, end: end, slow: r.slow, slowdown: r.slowdown)
            let slowed = try await retimed(asset, map: map)
            store.timeMap = map
            source = slowed
            range = CMTimeRange(start: .zero, duration: try await slowed.load(.duration))
        }
        let composition = try await makeComposition(asset: source, info: info, renderSize: size, store: store,
                                                    frameDuration: r.rate.duration(sourceFPS: info.fps) ?? CMTime(value: 1001, timescale: CMTimeScale((info.fps * 1001).rounded())))
        try await export(asset: source, composition: composition, to: r.output, timeRange: range, codec: r.codec, progress: progress)
    }

    /// The asset with the slowed parts stretched, picture and sound.
    static func retimed(_ asset: AVAsset, map: TimeMap) async throws -> AVMutableComposition {
        let out = AVMutableComposition()
        for type in [AVMediaType.video, .audio] {
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let copy = out.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            if type == .video { copy.preferredTransform = try await track.load(.preferredTransform) }
            func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60000) }
            for p in map.pieces {
                let at = time(p.out)
                let span = CMTimeRange(start: time(p.source), end: time(p.source + p.length))
                try copy.insertTimeRange(span, of: track, at: at)
                if p.slowdown != 1 { copy.scaleTimeRange(CMTimeRange(start: at, duration: span.duration), toDuration: time(p.length * p.slowdown)) }
            }
        }
        return out
    }

    /// A composition that crops each frame to the path in `store`, scales it to `renderSize`
    /// and applies the store's LUT. Used for the live preview and for export.
    /// With `crop` false it shows the whole frame (the graded source view).
    public static func makeComposition(
        asset: AVAsset,
        info: VideoInfo,
        renderSize: CGSize,
        store: CropStore,
        crop applyCrop: Bool = true,
        frameDuration: CMTime? = nil
    ) async throws -> AVVideoComposition {
        let display = info.displaySize
        let orientation = info.orientation
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            var image = request.sourceImage
            // Normally AVFoundation has already rotated the frame; rotate it here if not.
            let isPortraitImage = image.extent.height > image.extent.width
            let isPortraitDisplay = display.height > display.width
            if isPortraitImage != isPortraitDisplay {
                image = image.oriented(orientation)
            }
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))

            // The whole-frame view stays as filmed, because people are selected on it.
            if applyCrop, let lens = store.path?.lens { image = lens.apply(to: image) }
            let now = request.compositionTime.seconds
            let time = store.timeMap?.source(at: now) ?? now
            let crop = applyCrop
                ? store.path?.crop(at: time) ?? CGRect(origin: .zero, size: display)
                : CGRect(origin: .zero, size: display)
            let sx = renderSize.width / crop.width
            let sy = renderSize.height / crop.height
            var output = image
                .clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                    .concatenating(CGAffineTransform(scaleX: sx, y: sy)))
                .cropped(to: CGRect(origin: .zero, size: renderSize))
            if let lut = store.lut {
                output = lut.apply(to: output, intensity: store.lutIntensity)
            }
            if let overlay = store.skeleton?.image(at: time, crop: crop, display: display, size: renderSize, lens: applyCrop ? store.path?.lens : nil) {
                output = overlay.composited(over: output)
            }
            request.finish(with: output, context: nil)
        }
        composition.renderSize = renderSize
        if let frameDuration {
            composition.frameDuration = frameDuration
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }
        return composition
    }

    /// Exports one range. Splitting it into parts encoded at the same time was measured and gains nothing:
    /// the hardware encoder is the limit.
    public static func export(
        asset: AVAsset,
        composition: AVVideoComposition,
        to url: URL,
        timeRange: CMTimeRange,
        codec: OutputCodec = .hevc,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: codec.preset) else {
            throw CoreError.exportFailed("\(codec.rawValue) export is not available for this file.")
        }
        session.videoComposition = composition
        session.timeRange = timeRange
        session.audioTimePitchAlgorithm = .spectral
        let watcher = Task {
            for await state in session.states(updateInterval: 0.25) {
                if case .exporting(let p) = state { progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await replacing(url) { try await session.export(to: $0, as: codec.fileType) }
        progress(1)
    }

    /// Lets `write` make the file in a temporary place on the same disk and moves it to `url` once it is complete,
    /// so a file that is already there survives a failed or cancelled export.
    static func replacing(_ url: URL, write: (URL) async throws -> Void) async throws {
        let files = FileManager.default
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? files.removeItem(at: folder) }
        let new = folder.appendingPathComponent(url.lastPathComponent)
        try await write(new)
        try Task.checkCancellation()
        if files.fileExists(atPath: url.path) {
            _ = try files.replaceItemAt(url, withItemAt: new, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: new, to: url)
        }
    }
}
