import AVFoundation
import ClimberCore

/// `attempts <dump-cache.plist> <video> <start> <end> <x y w h>`: analyses once (cached), then exercises
/// corrections, attempts and auto zoom on the stored detections.
func runFeatures(_ a: [String]) async throws {
    let cache = URL(fileURLWithPath: a[0]), url = URL(fileURLWithPath: a[1])
    let start = Double(a[2])!, end = Double(a[3])!
    let box = CGRect(x: Double(a[4])!, y: Double(a[5])!, width: Double(a[6])!, height: Double(a[7])!)
    let asset = AVURLAsset(url: url), info = try await VideoInfo.load(asset)
    let aspect = info.displaySize.width / info.displaySize.height
    var frames: [IdentityTracker.Frame]
    if let d = try? Data(contentsOf: cache) { frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: d) } else {
        var detectors: [PoseDetector] = []
        for i in 0..<6 { detectors.append(try PoseDetector(computeUnits: i % 2 == 0 ? .cpuAndNeuralEngine : .cpuAndGPU)) }
        frames = try await ClimberTracker.runFast(asset: asset, info: info, start: start, end: end, initialBox: box, detectors: detectors, progress: { _ in }).frames
        let e = PropertyListEncoder(); e.outputFormat = .binary
        let d = try e.encode(frames); try d.write(to: cache); print("analysed \(frames.count) frames, stored \(d.count / 1024) KB")
    }
    func show(_ name: String, _ pins: [IdentityTracker.Pin]) -> [TrackSample] {
        let t = ContinuousClock.now
        let (s, d) = IdentityTracker.solve(frames: frames, pins: pins, aspect: aspect)
        print("\(name) [\(ContinuousClock.now - t)]:", d.segments.map { String(format: "%.0f-%.0f", $0.start, $0.end) }.joined(separator: " "))
        for t in stride(from: start, to: end, by: 60) {
            if let x = s.min(by: { abs($0.time - t) < abs($1.time - t) }) { print(String(format: "   %.0f ", x.time) + (x.box.map { String(format: "x%.2f y%.2f h%.2f", $0.midX, $0.midY, $0.height) } ?? "-"), terminator: "") }
        }
        print(); return s
    }
    let first = IdentityTracker.Pin(time: frames[0].time, box: box)
    let base = show("one pin", [first])
    // Pins given as extra groups of five: t x y w h
    var pins = [first], i = 8
    while i + 4 < a.count {
        pins.append(.init(time: Double(a[i])!, box: CGRect(x: Double(a[i+1])!, y: Double(a[i+2])!, width: Double(a[i+3])!, height: Double(a[i+4])!)))
        _ = show("\(pins.count) pins", pins); i += 5
    }
    for at in IdentityTracker.attempts(frames: frames, aspect: aspect) {
        let xs = at.samples.compactMap { $0.box?.midX }, ys = at.samples.compactMap { $0.box?.minY }
        print(String(format: "attempt %.0f-%.0f  x %.2f..%.2f  feet %.2f..%.2f  n=%d", at.start, at.end, xs.min()!, xs.max()!, ys.min()!, ys.max()!, at.samples.count))
    }
    var f = FramingSettings(); f.autoZoom = true
    let p = CropPath(samples: base, info: info, settings: f)
    for t in stride(from: start, to: end, by: 60) { let c = p.crop(at: t); print(String(format: "auto zoom %.0f: %.0f×%.0f at %.0f,%.0f", t, c.width, c.height, c.minX, c.minY)) }
}

/// `render <video> <start> <end> <x y w h> <out> [key=value...]`: precise track, then one export request.
func runRender(_ a: [String]) async throws {
    let url = URL(fileURLWithPath: a[0]), start = Double(a[1])!, end = Double(a[2])!
    let box = CGRect(x: Double(a[3])!, y: Double(a[4])!, width: Double(a[5])!, height: Double(a[6])!)
    let opt = Dictionary(uniqueKeysWithValues: a.dropFirst(8).map { let p = $0.split(separator: "=", maxSplits: 1); return (String(p[0]), String(p[1])) })
    let asset = AVURLAsset(url: url), info = try await VideoInfo.load(asset)
    let r = opt["fast"] != nil
        ? try await ClimberTracker.runFast(asset: asset, info: info, start: start, end: end, initialBox: box, detectors: [try PoseDetector(), try PoseDetector()], progress: { _ in })
        : try await ClimberTracker.run(asset: asset, info: info, start: start, end: end, initialBox: box, detector: try PoseDetector(), progress: { _ in })
    var f = FramingSettings(); f.autoZoom = opt["auto"] != nil
    f.lens = Double(opt["lens"] ?? "0")!
    if let s = opt["aspect"], let v = OutputAspect(rawValue: s) { f.aspect = v }
    var q = ExportRequest(source: url, output: URL(fileURLWithPath: a[7]), start: start, end: end, samples: r.samples, framing: f, quality: opt["uhd"] != nil ? .uhd : .hd)
    if opt["h264"] != nil { q.codec = .h264 }
    if opt["fps"] == "24" { q.rate = .fps24 }
    if let s = opt["slow"]?.split(separator: "-"), s.count == 2 { q.slow = [SlowSegment(start: Double(s[0])!, end: Double(s[1])!)] }
    q.skeleton = opt["skeleton"] != nil
    print("skeleton usable: \(SkeletonTrack.isUsable(r.samples))")
    if opt["native"] != nil { q.quality = .native }
    let t = ContinuousClock.now
    try await Renderer.export(q, progress: { _ in })
    print("exported in \(ContinuousClock.now - t)")
}

/// `lenstest`: the two directions undo each other, and nothing points outside the picture.
func runLensTest() {
    print("kernel available:", LensCorrection.isAvailable)
    let size = CGSize(width: 2880, height: 3840)
    for a in [-0.3, -0.1, 0.1, 0.4, 0.7] {
        let l = LensCorrection(amount: a, size: size)!
        var worst = 0.0, outside = 0.0
        for x in stride(from: 0.0, through: 2880, by: 96) { for y in stride(from: 0.0, through: 3840, by: 96) {
            let s = l.filmed(CGPoint(x: x, y: y)), b = l.corrected(s)
            worst = max(worst, hypot(b.x - x, b.y - y))
            outside = max(outside, -s.x, -s.y, s.x - 2880, s.y - 3840)
        } }
        print(String(format: "amount %+.1f: round trip error %.6f px, furthest outside %.6f px, corner filmed at %.0f,%.0f", a, worst, outside, l.filmed(.zero).x, l.filmed(.zero).y))
    }
}
