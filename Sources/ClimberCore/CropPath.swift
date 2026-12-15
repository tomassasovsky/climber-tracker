import CoreGraphics
import Foundation

/// One tracked frame. `box` is normalized to the display frame with a bottom-left origin
/// (the Vision and Core Image convention); nil means the climber was lost on that frame.
public struct TrackSample: Sendable, Codable {
    public var time: Double
    public var box: CGRect?
    /// The point the camera should follow (the torso), when known; otherwise the box centre is used.
    public var anchor: CGPoint?
    /// 17 COCO keypoints (x, y, confidence), normalized like `box`.
    public var keypoints: [SIMD3<Float>]?
    public init(time: Double, box: CGRect?, anchor: CGPoint? = nil, keypoints: [SIMD3<Float>]? = nil) {
        self.keypoints = keypoints
        self.time = time
        self.box = box
        self.anchor = anchor
    }
}

public enum OutputAspect: String, Codable, CaseIterable, Identifiable, Sendable {
    case landscape16x9 = "16:9"
    case portrait9x16 = "9:16"
    case square = "1:1"
    case portrait4x5 = "4:5"

    public var id: String { rawValue }

    /// Width divided by height.
    public var ratio: Double {
        switch self {
        case .landscape16x9: return 16.0 / 9.0
        case .portrait9x16: return 9.0 / 16.0
        case .square: return 1
        case .portrait4x5: return 4.0 / 5.0
        }
    }
}

public enum OutputQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case hd = "1080p"
    case uhd = "4K"
    case native = "Native crop"
    public var id: String { rawValue }
}

public struct FramingSettings: Sendable, Equatable, Codable {
    public var aspect: OutputAspect = .landscape16x9
    /// 1 = the largest crop that fits the frame; 2 = half that width and height.
    public var zoom: Double = 1
    /// Standard deviation of the Gaussian applied to the camera path, in seconds.
    public var smoothing: Double = 0.5
    /// How far above the climber the crop centre sits, as a fraction of crop height.
    /// Positive values leave more room above the climber, where they are heading.
    public var headroom: Double = 0.1
    /// Zoom by itself so the climber keeps the same size in the picture. Replaces `zoom`.
    public var autoZoom = false
    /// With auto zoom: the climber's height as a fraction of the picture height.
    public var climberSize: Double = 0.4
    /// Lens correction, see `LensCorrection`. 0 = as filmed.
    public var lens: Double = 0
    public init() {}

    /// Settings saved by an older version lack the newer ones; those keep their defaults.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aspect = try c.decodeIfPresent(OutputAspect.self, forKey: .aspect) ?? aspect
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? zoom
        smoothing = try c.decodeIfPresent(Double.self, forKey: .smoothing) ?? smoothing
        headroom = try c.decodeIfPresent(Double.self, forKey: .headroom) ?? headroom
        autoZoom = try c.decodeIfPresent(Bool.self, forKey: .autoZoom) ?? autoZoom
        climberSize = try c.decodeIfPresent(Double.self, forKey: .climberSize) ?? climberSize
        lens = try c.decodeIfPresent(Double.self, forKey: .lens) ?? lens
    }
}

/// The per-frame crop rectangle, in display pixels with a bottom-left origin.
public struct CropPath: Sendable {
    public let fps: Double
    public let rects: [CGRect]
    public let displaySize: CGSize
    /// The crop rectangles are in the corrected picture when this is set.
    public let lens: LensCorrection?

    public static func cropSize(display: CGSize, aspect: OutputAspect, zoom: Double) -> CGSize {
        let a = aspect.ratio
        var w: Double, h: Double
        if display.width / display.height > a {
            h = display.height
            w = h * a
        } else {
            w = display.width
            h = w / a
        }
        let z = max(1, zoom)
        return CGSize(width: w / z, height: h / z)
    }

    public static func outputSize(display: CGSize, aspect: OutputAspect, quality: OutputQuality) -> CGSize {
        func even(_ v: Double) -> Double { (v / 2).rounded() * 2 }
        let base: Double
        switch quality {
        case .hd: base = 1080
        case .uhd: base = 2160
        case .native:
            let c = cropSize(display: display, aspect: aspect, zoom: 1)
            return CGSize(width: even(c.width), height: even(c.height))
        }
        let a = aspect.ratio
        return a >= 1
            ? CGSize(width: even(base * a), height: base)
            : CGSize(width: base, height: even(base / a))
    }

    public init(samples: [TrackSample], info: VideoInfo, settings: FramingSettings) {
        let fps = info.fps
        let n = max(1, Int((info.duration * fps).rounded(.up)) + 1)
        let display = info.displaySize
        let lens = LensCorrection(amount: settings.lens, size: display)
        self.lens = lens
        /// Tracked positions are as filmed; the crop works in the corrected picture.
        func place(_ p: CGPoint) -> CGPoint {
            guard let lens else { return p }
            let q = lens.corrected(CGPoint(x: p.x * display.width, y: p.y * display.height))
            return CGPoint(x: q.x / display.width, y: q.y / display.height)
        }

        // 1. Resample the tracked box centres onto a uniform grid, filling gaps linearly.
        let raw = samples
            .compactMap { s in s.box.map { (t: s.time, c: place(s.anchor ?? CGPoint(x: $0.midX, y: $0.midY))) } }
            .sorted { $0.t < $1.t }
        // Median over ±1.5 s first: a single sample on the wrong person is dropped instead of smeared.
        let valid = Self.medianFiltered(raw, window: 1.5)
        var xs = [Double](repeating: 0.5, count: n)
        var ys = [Double](repeating: 0.5, count: n)
        if !valid.isEmpty {
            var j = 0
            for i in 0..<n {
                let t = Double(i) / fps
                while j + 1 < valid.count && valid[j + 1].t <= t { j += 1 }
                let p: CGPoint
                if t <= valid[0].t || j == valid.count - 1 {
                    p = t <= valid[0].t ? valid[0].c : valid[valid.count - 1].c
                } else {
                    let a = valid[j], b = valid[j + 1]
                    // Short gaps: glide. Long gaps (climber not detected for a while): hold still where they were
                    // last seen, then move to where they reappear over the last 1.5 s.
                    let gap = b.t - a.t
                    let f = gap > 3 ? max(0, (t - (b.t - 1.5)) / 1.5) : (t - a.t) / max(gap, 1e-6)
                    p = CGPoint(x: a.c.x + (b.c.x - a.c.x) * f, y: a.c.y + (b.c.y - a.c.y) * f)
                }
                xs[i] = p.x
                ys[i] = p.y
            }
        }

        // 2. Zero-phase smoothing: the whole clip is known, so the camera never lags the climber.
        let sigma = settings.smoothing * fps
        xs = Self.gaussian(xs, sigma: sigma)
        ys = Self.gaussian(ys, sigma: sigma)

        // 3. Turn centres into crop rectangles that stay inside the frame.
        let full = Self.cropSize(display: display, aspect: settings.aspect, zoom: 1)
        var scale = [Double](repeating: 1 / max(1, settings.zoom), count: n)
        if settings.autoZoom {
            let heights = samples.compactMap { s in s.box.map { (t: s.time, h: Double(place(CGPoint(x: $0.midX, y: $0.maxY)).y - place(CGPoint(x: $0.midX, y: $0.minY)).y)) } }.sorted { $0.t < $1.t }
            if !heights.isEmpty {
                // A crouching climber's box is short, so take a high value over ±4 s, not the momentary height.
                var lo = 0, hi = 0
                let steady = heights.map { p -> (t: Double, h: Double) in
                    while heights[lo].t < p.t - 4 { lo += 1 }
                    while hi + 1 < heights.count && heights[hi + 1].t <= p.t + 4 { hi += 1 }
                    let v = heights[lo...hi].map(\.h).sorted()
                    return (p.t, v[min(v.count - 1, v.count * 3 / 4)])
                }
                // Never crop below 1080 lines (short side), so the result is not visibly enlarged at 1080p.
                let smallest = min(1, 1080 / min(full.width, full.height))
                var j = 0
                for i in 0..<n {
                    let t = Double(i) / fps
                    while j + 1 < steady.count && steady[j + 1].t <= t { j += 1 }
                    let a = steady[j], b = steady[min(j + 1, steady.count - 1)]
                    let f = b.t > a.t ? min(max((t - a.t) / (b.t - a.t), 0), 1) : 0
                    let h = (a.h + (b.h - a.h) * f) * display.height
                    scale[i] = min(1, max(smallest, h / max(settings.climberSize, 0.05) / full.height))
                }
                scale = Self.gaussian(scale, sigma: max(settings.smoothing, 0.25) * 3 * fps)
            }
        }
        var rects = [CGRect]()
        rects.reserveCapacity(n)
        for i in 0..<n {
            let size = CGSize(width: full.width * scale[i], height: full.height * scale[i])
            var cx = xs[i] * display.width
            var cy = ys[i] * display.height + settings.headroom * size.height
            cx = min(max(cx, size.width / 2), display.width - size.width / 2)
            cy = min(max(cy, size.height / 2), display.height - size.height / 2)
            rects.append(CGRect(x: cx - size.width / 2, y: cy - size.height / 2, width: size.width, height: size.height))
        }
        self.fps = fps
        self.rects = rects
        self.displaySize = display
    }

    public func crop(at time: Double) -> CGRect {
        let f = max(0, time * fps)
        let i0 = min(Int(f), rects.count - 1)
        let i1 = min(i0 + 1, rects.count - 1)
        let k = f - Double(i0)
        let a = rects[i0], b = rects[i1]
        return CGRect(
            x: a.minX + (b.minX - a.minX) * k,
            y: a.minY + (b.minY - a.minY) * k,
            width: a.width + (b.width - a.width) * k,
            height: a.height + (b.height - a.height) * k
        )
    }

    static func medianFiltered(_ pts: [(t: Double, c: CGPoint)], window: Double) -> [(t: Double, c: CGPoint)] {
        guard pts.count > 2 else { return pts }
        var lo = 0, hi = 0
        return pts.map { p in
            while pts[lo].t < p.t - window { lo += 1 }
            while hi + 1 < pts.count && pts[hi + 1].t <= p.t + window { hi += 1 }
            let xs = pts[lo...hi].map(\.c.x).sorted(), ys = pts[lo...hi].map(\.c.y).sorted()
            return (p.t, CGPoint(x: xs[xs.count / 2], y: ys[ys.count / 2]))
        }
    }

    static func gaussian(_ x: [Double], sigma: Double) -> [Double] {
        guard sigma >= 0.5, x.count > 1 else { return x }
        let r = Int((3 * sigma).rounded(.up))
        let kernel = (-r...r).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        let last = x.count - 1
        return (0..<x.count).map { i in
            var s = 0.0
            for k in -r...r {
                s += x[min(max(i + k, 0), last)] * kernel[k + r]
            }
            return s / total
        }
    }
}
