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

/// `climbs <frames.plist> <out.json> [aspect]`: every climb with its boxes, for checking by eye.
func runClimbs(_ a: [String]) throws {
    let frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
    let list = IdentityTracker.attempts(frames: frames, aspect: 0.75).map { at -> [String: Any] in
        ["start": at.start, "end": at.end, "s": at.samples.compactMap { s in s.box.map { [s.time, $0.minX, $0.minY, $0.width, $0.height] } }]
    }
    let all = frames.map { f -> [String: Any] in
        ["t": f.time, "p": f.people.map { [Double($0.box.minX), Double($0.box.minY), Double($0.box.width), Double($0.box.height), Double($0.score)] }]
    }
    try JSONSerialization.data(withJSONObject: ["climbs": list, "frames": all]).write(to: URL(fileURLWithPath: a[1]))
    for at in list { print(String(format: "%.0f-%.0f n=%d", at["start"] as! Double, at["end"] as! Double, (at["s"] as! [Any]).count)) }
}

/// `who <frames.plist> <t0> <t1> <xmin> <xmax> [ref t x y]...`: who each detection was given to, with colour distances to the references.
func runWho(_ a: [String]) throws {
    let frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
    let v = a.dropFirst().compactMap(Double.init)
    var refs: [[Float]] = [], i = 4
    while i + 2 < v.count {
        let f = frames.min { abs($0.time - v[i]) < abs($1.time - v[i]) }!
        let p = f.people.min { hypot($0.box.midX - v[i+1], $0.box.midY - v[i+2]) < hypot($1.box.midX - v[i+1], $1.box.midY - v[i+2]) }!
        refs.append(p.signature); i += 3
    }
    var last = -1.0
    for r in IdentityTracker.assignments(frames: frames, aspect: 0.75) where r.time >= v[0] && r.time <= v[1] && r.detection.box.midX >= v[2] && r.detection.box.midX <= v[3] {
        if r.time != last { print(String(format: "\n%.0f ", r.time), terminator: ""); last = r.time }
        let b = r.detection.box
        print(String(format: " [P%d t%d x%.2f y%.2f h%.2f s%.2f c", r.person, r.track, b.midX, b.midY, b.height, r.detection.score) + refs.map { String(format: " %.2f", r.detection.colourDistance(to: $0)) }.joined() + "]", terminator: "")
    }
    print()
}

/// `colours <frames.plist>...`: how well the shirt colours tell people apart. Same person: one track, 1 to 20 s
/// apart, nobody near. Different people: two in the same frame.
func runColours(_ files: [String]) throws {
    for file in files {
        let frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        let all = IdentityTracker.assignments(frames: frames, aspect: 0.75).filter { $0.detection.score > 0.6 }
        var same: [Float] = [], other: [Float] = []
        for (_, t) in Dictionary(grouping: all, by: \.track) where t.count > 15 {
            for i in stride(from: 0, to: t.count - 8, by: 3) { same.append(t[i].detection.colourDistance(to: t[i + 1 + i % 7].detection.signature)) }
        }
        for (_, f) in Dictionary(grouping: all, by: \.time) { for i in f.indices { for j in f.indices where j > i { other.append(f[i].detection.colourDistance(to: f[j].detection.signature)) } } }
        same.sort(); other.sort()
        func q(_ v: [Float], _ p: Double) -> Float { v[Int(Double(v.count - 1) * p)] }
        var wins = 0.0, j = 0
        for s in same { while j < other.count, other[j] < s { j += 1 }; wins += Double(other.count - j) }
        print(String(format: "same 50%% %.2f 90%% %.2f | different 10%% %.2f 50%% %.2f | told apart %.1f%%", q(same, 0.5), q(same, 0.9), q(other, 0.1), q(other, 0.5), 100 * wins / Double(same.count * other.count)))
    }
}

/// `picks <frames.plist> <video> <out.json>`: for every climb found, selects the climber near its start, middle
/// and end, runs the full tracker (with the zoomed second look) and compares the result with the climb.
func runPicks(_ a: [String]) async throws {
    let frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
    let asset = AVURLAsset(url: URL(fileURLWithPath: a[1])), info = try await VideoInfo.load(asset)
    var detectors: [PoseDetector] = []
    for i in 0..<6 { detectors.append(try PoseDetector(computeUnits: i % 2 == 0 ? .cpuAndNeuralEngine : .cpuAndGPU)) }
    let climbs = IdentityTracker.attempts(frames: frames, aspect: info.displaySize.width / info.displaySize.height)
    var out: [[String: Any]] = []
    for c in climbs {
        let seen = c.samples.filter { $0.box != nil && $0.time >= c.start && $0.time <= c.end }
        for share in [0.1, 0.5, 0.9] {
            let pick = seen[Int(Double(seen.count - 1) * share)]
            let r = try await ClimberTracker.resolve(asset: asset, info: info, frames: frames, pins: [.init(time: pick.time, box: pick.box!)], detectors: detectors)
            var same = 0, other = 0, lost = 0, bad: [Int] = []
            for s in seen {
                guard let t = r.samples.min(by: { abs($0.time - s.time) < abs($1.time - s.time) }) else { continue }
                guard let b = t.box else { lost += 1; continue }
                let i = b.intersection(s.box!), small = min(b.width * b.height, s.box!.width * s.box!.height)
                if !i.isNull, i.width * i.height > 0.4 * small { same += 1 } else { other += 1; bad.append(Int(s.time)) }
            }
            let inside = r.samples.filter { $0.time >= c.start && $0.time <= c.end }
            let covered = inside.filter { $0.box != nil }.count
            print(String(format: "%4.0f-%-4.0f picked at %4.0f: same %d, other %d, lost %d, climber seen in %.0f%% of the climb", c.start, c.end, pick.time, same, other, lost, 100 * Double(covered) / Double(max(inside.count, 1))), bad.prefix(8))
            out.append(["start": c.start, "end": c.end, "s": inside.compactMap { s in s.box.map { [s.time, $0.minX, $0.minY, $0.width, $0.height] } }])
        }
    }
    try JSONSerialization.data(withJSONObject: ["climbs": out, "frames": frames.map { ["t": $0.time] }]).write(to: URL(fileURLWithPath: a[2]))
}
