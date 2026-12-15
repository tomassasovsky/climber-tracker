import AVFoundation
import ClimberCore
import CoreImage

/// `probe <video> <list>`: list lines are "name time cx cy h": which zooms and rotations find the person there.
func runProbe(_ a: [String]) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: a[0]))
    let gen = AVAssetImageGenerator(asset: asset); gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
    let det = try PoseDetector(); det.minScore = 0.05
    var vars: [(String, Double, Double, Bool)] = []
    for z in [5.0, 3.5, 2.6, 2.0] { for r in [0.0, 30, -30, 60, -60, 90, -90, 180] { vars.append(("z\(z) r\(Int(r))", z, r, false)) }; vars.append(("z\(z) flip", z, 0, true)) }
    print("time", vars.map(\.0).joined(separator: ","), separator: "|")
    for line in try String(contentsOfFile: a[1], encoding: .utf8).split(separator: "\n") {
        let v = line.split(separator: " ").dropFirst().compactMap { Double($0) }
        let cg = try await gen.image(at: CMTime(seconds: v[0], preferredTimescale: 60000)).image
        let im = CIImage(cgImage: cg), W = im.extent.width, H = im.extent.height
        let cx = v[1] * W, cy = v[2] * H, h = v[3] * H
        var scores: [String] = []
        for (_, z, r, flip) in vars {
            let side = h * z
            let t = CGAffineTransform(translationX: -cx, y: -cy).concatenating(CGAffineTransform(scaleX: flip ? -1 : 1, y: 1))
                .concatenating(CGAffineTransform(rotationAngle: r * .pi / 180))
            let people = try det.detect(image: im.transformed(by: t).cropped(to: CGRect(x: -side / 2, y: -side / 2, width: side, height: side)))
            // near the middle, plausible size
            let s = people.filter { abs($0.box.midX - 0.5) * z < 0.7 && abs($0.box.midY - 0.5) * z < 0.7 && max($0.box.height, $0.box.width) * z > 0.5 && max($0.box.height, $0.box.width) * z < 1.8 }.map(\.score).max() ?? 0
            scores.append(String(format: "%.2f", s))
        }
        print(Int(v[0]), scores.joined(separator: ","), separator: "|")
    }
}

/// `inside <frames.plist> <video> <pick time> <x y w h> <from> <to>`: how often the finished 16:9 crop holds the whole climber.
func runInside(_ a: [String]) async throws {
    let frames = try PropertyListDecoder().decode([IdentityTracker.Frame].self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
    let asset = AVURLAsset(url: URL(fileURLWithPath: a[1])), info = try await VideoInfo.load(asset), v = a.dropFirst(2).compactMap(Double.init)
    var detectors: [PoseDetector] = []
    for i in 0..<6 { detectors.append(try PoseDetector(computeUnits: i % 2 == 0 ? .cpuAndNeuralEngine : .cpuAndGPU)) }
    let t0 = ContinuousClock.now
    let r = try await ClimberTracker.resolve(asset: asset, info: info, frames: frames, pins: [.init(time: v[0], box: CGRect(x: v[1], y: v[2], width: v[3], height: v[4]))], detectors: detectors)
    print("solved in \(ContinuousClock.now - t0)")
    for auto in [false, true] {
        var f = FramingSettings(); f.autoZoom = auto
        let path = CropPath(samples: r.samples, info: info, settings: f)
        let W = info.displaySize.width, H = info.displaySize.height
        var n = 0, whole = 0, out: [String] = []
        for s in r.samples where s.time >= v[5] && s.time <= v[6] {
            guard let b = s.box else { continue }
            let c = path.crop(at: s.time), px = CGRect(x: b.minX * W, y: b.minY * H, width: b.width * W, height: b.height * H)
            let i = px.intersection(c), share = i.isNull ? 0 : i.width * i.height / (px.width * px.height)
            n += 1
            if share > 0.97 { whole += 1 } else { out.append(String(format: "%.0f:%.0f%%", s.time, 100 * share)) }
        }
        print("auto zoom \(auto): whole climber in the picture \(whole)/\(n)", out.joined(separator: " "))
    }
}
