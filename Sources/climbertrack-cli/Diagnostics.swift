import ImageIO
import AVFoundation
import ClimberCore
import CoreImage
import CoreML
import Vision

/// `detect <video> <time>`: people found in one frame.
func runDetect(_ path: String, _ time: Double) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1920, height: 1920)
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    let (image, _) = try await gen.image(at: CMTime(seconds: time, preferredTimescale: 600))
    let detector = try PoseDetector()
    print("model \(detector.name), frame \(image.width)×\(image.height)")
    for d in try detector.detect(cgImage: image) {
        let t = d.torso.map { String(format: "torso %.3f,%.3f", $0.x, $0.y) } ?? "no torso"
        print(String(format: "  score %.2f  box x %.3f y %.3f w %.3f h %.3f  ", d.score, d.box.minX, d.box.minY, d.box.width, d.box.height) + t)
    }
}

/// `bench <video> <start> <seconds>`: decode + detect speed over a stretch of video.
func runBench(_ path: String, _ start: Double, _ seconds: Double) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let info = try await VideoInfo.load(asset)
    let detector = try PoseDetector()
    let track = try await asset.loadTracks(withMediaType: .video).first!
    let reader = try AVAssetReader(asset: asset)
    reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: seconds, preferredTimescale: 600))
    let scale = min(1, 1280 / max(info.naturalSize.width, info.naturalSize.height))
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelBufferWidthKey as String: Int(info.naturalSize.width * scale),
        kCVPixelBufferHeightKey as String: Int(info.naturalSize.height * scale),
    ])
    out.alwaysCopiesSampleData = false
    reader.add(out)
    reader.startReading()
    var frames = 0, people = 0
    var detectTime: Duration = .zero
    let clock = ContinuousClock()
    let t0 = clock.now
    while let sb = out.copyNextSampleBuffer() {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        let d0 = clock.now
        if ProcessInfo.processInfo.environment["CT_NODET"] == nil {
            people += try detector.detect(pixelBuffer: pb, orientation: info.orientation).count
        }
        detectTime += clock.now - d0
        frames += 1
    }
    let total = clock.now - t0
    func secs(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
    print(String(format: "model %@: %d frames, %.1f fps overall, detector %.1f ms/frame, %.1f people/frame",
                 detector.name, frames, Double(frames) / secs(total), secs(detectTime) / Double(frames) * 1000, Double(people) / Double(max(frames, 1))))
}

/// `fpbench <video> <time>`: cost of one Vision feature print on each person in a frame.
func runFeaturePrintBench(_ path: String, _ time: Double) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1280, height: 1280)
    let (cg, _) = try await gen.image(at: CMTime(seconds: time, preferredTimescale: 600))
    let image = CIImage(cgImage: cg)
    let people = try PoseDetector().detect(image: image)
    let clock = ContinuousClock()
    let t0 = clock.now
    var n = 0
    for _ in 0..<10 {
        for p in people {
            let r = VNGenerateImageFeaturePrintRequest()
            r.regionOfInterest = p.box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            try VNImageRequestHandler(ciImage: image).perform([r])
            n += 1
        }
    }
    let d = clock.now - t0
    print(String(format: "feature print: %.1f ms each (%d runs)", (Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) * 1000 / Double(n), n))
}

/// `fast <video> <x> <y> <w> <h> <start> <end> <workers> [spacing]`: keyframe-only tracking speed.
func runFastBench(_ a: [String]) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: a[2]))
    let info = try await VideoInfo.load(asset)
    let box = CGRect(x: Double(a[3])!, y: Double(a[4])!, width: Double(a[5])!, height: Double(a[6])!)
    let start = Double(a[7])!, end = Double(a[8])!
    let workers = Int(a[9]) ?? 2
    let spacing = a.count > 10 ? Double(a[10])! : 0.5
    let units: [MLComputeUnits] = [.cpuAndNeuralEngine, .cpuAndGPU, .cpuAndNeuralEngine, .cpuAndGPU]
    let detectors = try (0..<workers).map { try PoseDetector(computeUnits: units[$0 % units.count]) }
    let clock = ContinuousClock()
    let t0 = clock.now
    let r = try await ClimberTracker.runFast(asset: asset, info: info, start: start, end: end, initialBox: box,
                                             detectors: detectors,
                                             followNextClimber: ProcessInfo.processInfo.environment["CT_FOLLOW"] != nil,
                                             spacing: spacing, progress: { _ in })
    let d = clock.now - t0
    let secs = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    print(String(format: "fast: %d samples, %.2f s for %.0f s of video = %.0f× real time, lost %d", r.samples.count, secs, end - start, (end - start) / secs, r.lostFrames))
    if let d = r.diagnostics {
        print(String(format: "  tracklets %d, people %d, followed person seen in %d of %d frames, zoom added to %d", d.tracklets, d.people, d.seen, r.samples.count, r.recovered))
        print("  segments: " + d.segments.map { String(format: "%.0f-%.0f", $0.start, $0.end) }.joined(separator: " "))
    }
    let dumpAll = ProcessInfo.processInfo.environment["CT_ALL"] != nil
    for s in r.samples where dumpAll || Int(s.time) % 10 == 0 {
        let b = s.box.map { String(format: "x %.3f y %.3f h %.3f", $0.minX, $0.minY, $0.height) } ?? "lost"
        print(String(format: "  t=%6.1f  ", s.time) + b)
    }
}

/// `people <video> <time>...`: every detection at each time, one line per person (for drawing).
func runPeople(_ path: String, _ times: [Double]) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1920, height: 1920)
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    let detector = try PoseDetector()
    for t in times {
        let (image, _) = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600))
        for d in try detector.detect(cgImage: image) {
            print(String(format: "%.1f %.3f %.3f %.3f %.3f %.2f", t, d.box.minX, d.box.minY, d.box.width, d.box.height, d.score))
        }
    }
}

/// `detectimg <image>...`: detections in each image file (normalized, bottom-left origin).
func runDetectImages(_ paths: [String]) throws {
    let detector = try PoseDetector()
    for path in paths {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("\(path) unreadable"); continue }
        let people = try detector.detect(cgImage: image)
        let text = people.map { String(format: "[%.3f %.3f %.3f %.3f s%.2f]", $0.box.minX, $0.box.minY, $0.box.width, $0.box.height, $0.score) }.joined(separator: " ")
        print((path as NSString).lastPathComponent, people.count, text)
    }
}
