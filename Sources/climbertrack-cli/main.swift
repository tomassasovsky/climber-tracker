import AVFoundation
import ClimberCore

// Headless test harness:
//   climbertrack-cli <video> <x> <y> <w> <h> [start] [end] [out.mov]
// The box is normalized to the displayed frame with a bottom-left origin.

let args = CommandLine.arguments
if args.count >= 4, args[1] == "detect" {
    do { try await runDetect(args[2], Double(args[3]) ?? 0) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
if args.count >= 10, args[1] == "fast" {
    do { try await runFastBench(args) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
if args.count >= 10, args[1] == "features" || args[1] == "render" {
    do { try await args[1] == "features" ? runFeatures(Array(args.dropFirst(2))) : runRender(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 5, args[1] == "picks" {
    do { try await runPicks(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 3, args[1] == "colours" {
    do { try runColours(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 7, args[1] == "who" {
    do { try runWho(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 4, args[1] == "climbs" {
    do { try runClimbs(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 4, args[1] == "probe" {
    do { try await runProbe(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 11, args[1] == "inside" {
    do { try await runInside(Array(args.dropFirst(2))) } catch { print("error: \(error)") }
    exit(0)
}
if args.count >= 2, args[1] == "lenstest" { runLensTest(); exit(0) }
if args.count >= 3, args[1] == "detectimg" {
    do { try runDetectImages(Array(args.dropFirst(2))) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
if args.count >= 4, args[1] == "people" {
    do { try await runPeople(args[2], args.dropFirst(3).compactMap(Double.init)) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
if args.count >= 4, args[1] == "fpbench" {
    do { try await runFeaturePrintBench(args[2], Double(args[3]) ?? 0) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
if args.count >= 5, args[1] == "bench" {
    do { try await runBench(args[2], Double(args[3]) ?? 0, Double(args[4]) ?? 5) } catch { print("error: \(error.localizedDescription)") }
    exit(0)
}
guard args.count >= 6, let x = Double(args[2]), let y = Double(args[3]),
      let w = Double(args[4]), let h = Double(args[5]) else {
    print("usage: climbertrack-cli <video> <x> <y> <w> <h> [start] [end] [out.mov]")
    exit(2)
}
let start = args.count > 6 ? Double(args[6]) ?? 0 : 0
let end = args.count > 7 ? Double(args[7]) : nil
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))

do {
    let info = try await VideoInfo.load(asset)
    print("display \(info.displaySize) natural \(info.naturalSize) orientation \(info.orientation.rawValue) fps \(info.fps) duration \(info.duration)")

    let clock = ContinuousClock.now
    let result = try await ClimberTracker.run(
        asset: asset, info: info, start: start, end: end,
        initialBox: CGRect(x: x, y: y, width: w, height: h),
        detector: try PoseDetector(),
        followNextClimber: ProcessInfo.processInfo.environment["CT_FOLLOW"] != nil,
        progress: { _ in }
    )
    let elapsed = ContinuousClock.now - clock
    print("tracked \(result.samples.count) frames in \(elapsed), lost \(result.lostFrames)")
    for s in result.samples where Int(s.time * info.fps) % Int(info.fps) == 0 {
        let b = s.box.map { String(format: "x %.3f y %.3f w %.3f h %.3f", $0.minX, $0.minY, $0.width, $0.height) + (s.anchor.map { String(format: "  torso %.3f,%.3f", $0.x, $0.y) } ?? "") } ?? "lost"
        print(String(format: "  t=%5.2f  ", s.time) + b)
    }

    let path = CropPath(samples: result.samples, info: info, settings: FramingSettings())
    for t in stride(from: start, to: end ?? info.duration, by: 1.0) where ProcessInfo.processInfo.environment["CT_CROPS"] != nil {
        let c = path.crop(at: t)
        print(String(format: "  crop t=%4.1f  x %.0f y %.0f  %.0f×%.0f", t, c.minX, c.minY, c.width, c.height))
    }

    if args.count > 8 {
        let store = CropStore()
        store.path = path
        if let lutPath = ProcessInfo.processInfo.environment["CT_LUT"] {
            store.lut = try CubeLUT(contentsOf: URL(fileURLWithPath: lutPath))
            print("LUT \(store.lut!.name) \(store.lut!.dimension)³")
        }
        let size = CropPath.outputSize(display: info.displaySize, aspect: .landscape16x9, quality: ProcessInfo.processInfo.environment["CT_QUALITY"] == "uhd" ? .uhd : .hd)
        let comp = try await Renderer.makeComposition(asset: asset, info: info, renderSize: size, store: store)
        let exportStart = ContinuousClock.now
        try await Renderer.export(asset: asset, composition: comp, to: URL(fileURLWithPath: args[8]),
            timeRange: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 6000), end: CMTime(seconds: end ?? info.duration, preferredTimescale: 6000)),
            progress: { _ in })
        let e = ContinuousClock.now - exportStart
        let es = Double(e.components.seconds) + Double(e.components.attoseconds) / 1e18
        print(String(format: "exported %@ at %.0fx%.0f in %.1f s (%.2f× real time)", args[8], size.width, size.height, es, ((end ?? info.duration) - start) / es))
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
