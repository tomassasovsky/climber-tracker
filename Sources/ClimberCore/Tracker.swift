import AVFoundation
import CoreImage

/// Follows climbers through a video in two steps:
/// 1. Detect: the YOLO pose model finds every person (box, keypoints, torso colours) in the analysed frames.
/// 2. Solve: `IdentityTracker` follows the selected person's identity through the clip.
public enum ClimberTracker {
    public struct Result: Sendable {
        public var samples: [TrackSample]
        public var lostFrames: Int
        public var cancelled: Bool
        public var diagnostics: IdentityTracker.Diagnostics?
        /// Frames where a second, zoomed-in look found people the first pass missed.
        public var recovered = 0
        /// Everything the detector found, for corrections and attempts without analysing the video again.
        public var frames: [IdentityTracker.Frame] = []
    }

    public enum Speed: String, CaseIterable, Identifiable, Sendable {
        case fast = "Fast (keyframes)"
        case precise = "Precise (20 per s)"
        public var id: String { rawValue }
    }

    // MARK: - Precise: every few frames, sequential decode

    public static func run(
        asset: AVAsset,
        info: VideoInfo,
        start: Double,
        end: Double? = nil,
        initialBox: CGRect,
        detector: PoseDetector,
        analysisRate: Double = 20,
        followNextClimber: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Result {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CoreError.noVideoTrack
        }
        let reader = try AVAssetReader(asset: asset)
        let startTime = CMTime(seconds: max(0, start - 0.5 / info.fps), preferredTimescale: 6000)
        let endTime = end.map { CMTime(seconds: $0, preferredTimescale: 6000) } ?? .positiveInfinity
        reader.timeRange = CMTimeRange(start: startTime, end: endTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: decodeSettings(info))
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw CoreError.readerFailed(reader.error?.localizedDescription ?? "unknown error")
        }

        let step = max(1, Int((info.fps / analysisRate).rounded()))
        let span = max((end ?? info.duration) - start, 0.001)
        var frames: [IdentityTracker.Frame] = []
        var cancelled = false
        var index = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                cancelled = true
                reader.cancelReading()
                break
            }
            index += 1
            guard (index - 1) % step == 0, let pixels = CMSampleBufferGetImageBuffer(buffer) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let people = try autoreleasepool { try detector.detect(pixelBuffer: pixels, orientation: info.orientation) }
            frames.append(IdentityTracker.Frame(time: time, people: people))
            if frames.count % 10 == 0 { progress(min(0.99, (time - start) / span)) }
        }
        if reader.status == .failed {
            throw CoreError.readerFailed(reader.error?.localizedDescription ?? "unknown error")
        }
        return finish(frames, info: info, initialBox: initialBox, followNext: followNextClimber, cancelled: cancelled, progress: progress)
    }

    // MARK: - Fast: keyframes only, decoded and detected in parallel

    public static func runFast(
        asset: AVURLAsset,
        info: VideoInfo,
        start: Double,
        end: Double? = nil,
        initialBox: CGRect?,
        detectors: [PoseDetector],
        followNextClimber: Bool = false,
        spacing: Double = 0.5,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Result {
        let reader = try await KeyframeReader(asset: asset, start: start, end: end ?? info.duration, spacing: spacing,
                                              outputSize: decodeSize(info))
        let keys = reader.keyframes
        let box = ResultBox(count: keys.count)

        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                DispatchQueue.concurrentPerform(iterations: detectors.count) { w in
                    guard let decoder = try? reader.makeDecoder() else { return }
                    while let i = box.next() {
                        autoreleasepool {
                            do {
                                let pixels = try decoder.decode(keys[i])
                                let people = try detectors[w].detect(pixelBuffer: pixels, orientation: info.orientation)
                                if let done = box.store(i, people), done % 5 == 0 { progress(min(0.99, Double(done) / Double(keys.count))) }
                            } catch {
                                box.fail(error)
                            }
                        }
                    }
                }
                if let error = box.error { throw error }
            }.value
        } onCancel: {
            box.cancel()
        }

        var frames: [IdentityTracker.Frame] = []
        for (i, key) in keys.enumerated() {
            guard let people = box.results[i] else { break } // cancelled: keep what is complete so far
            frames.append(IdentityTracker.Frame(time: key.time, people: people))
        }
        if box.isCancelled {
            return finish(frames, info: info, initialBox: initialBox ?? .zero, followNext: followNextClimber, cancelled: true, progress: progress)
        }
        // Without a selection this only finds the people.
        let pins = initialBox.map { [IdentityTracker.Pin(time: frames.first?.time ?? start, box: $0)] } ?? []
        let result = try await resolve(asset: asset, info: info, frames: frames, pins: pins, followNextClimber: followNextClimber, detectors: detectors)
        progress(1)
        return result
    }

    /// Follows the pinned person through frames that were analysed before, taking a second look where they were missed.
    public static func resolve(asset: AVURLAsset, info: VideoInfo, frames input: [IdentityTracker.Frame], pins: [IdentityTracker.Pin],
                               followNextClimber: Bool = false, detectors: [PoseDetector]) async throws -> Result {
        var settings = IdentityTracker.Settings()
        settings.followNextClimber = followNextClimber
        let aspect = info.displaySize.width / info.displaySize.height
        var frames = input, recovered = 0
        if let first = frames.first, let last = frames.last, ProcessInfo.processInfo.environment["CT_NOZOOM"] == nil,
           let reader = try? await KeyframeReader(asset: asset, start: first.time, end: last.time, spacing: 0, outputSize: decodeSize(info)) {
            // Each round shortens the gaps, which makes the next round's guess of where to look better.
            for _ in 0..<3 {
                let samples = IdentityTracker.solve(frames: frames, pins: pins, aspect: aspect, settings: settings).samples
                let gained = try await redetect(&frames, samples: samples, reader: reader, info: info, detectors: detectors)
                recovered += gained
                if gained == 0 || Task.isCancelled { break }
            }
        }
        dump(frames)
        let (samples, diag) = IdentityTracker.solve(frames: frames, pins: pins, aspect: aspect, settings: settings)
        return Result(samples: samples, lostFrames: samples.filter { $0.box == nil }.count, cancelled: Task.isCancelled,
                      diagnostics: diag, recovered: recovered, frames: frames)
    }

    // MARK: - Second look at the frames where the followed person was missed

    /// The first pass sees the whole frame shrunk to the model size, so a climber high on the wall is small
    /// and is sometimes missed. For each such keyframe this decodes the frame at full size, crops around the
    /// place the climber should be (between the sightings before and after), and runs the model on the crop.
    /// What it finds is added to the frame's people; the identity solve then runs again on everything.
    /// Returns the number of frames that gained detections.
    static func redetect(_ frames: inout [IdentityTracker.Frame], samples: [TrackSample], reader: KeyframeReader,
                         info: VideoInfo, detectors: [PoseDetector]) async throws -> Int {
        let aspect = info.displaySize.width / info.displaySize.height
        // Only keyframes can be decoded on their own.
        func stamp(_ t: Double) -> Int { Int((t * 1000).rounded()) }
        let keys = Dictionary(reader.keyframes.map { (stamp($0.time), $0) }, uniquingKeysWith: { a, _ in a })

        struct Job { let index: Int; let key: KeyframeReader.Keyframe; let expected: CGRect; let gap: Double }
        var jobs: [Job] = []
        let known = samples.indices.filter { samples[$0].box != nil }
        for (a, b) in zip(known, known.dropFirst()) where b - a > 1 {
            let gap = samples[b].time - samples[a].time
            guard gap <= 30, let ba = samples[a].box, let bb = samples[b].box else { continue }
            for i in (a + 1)..<b {
                guard let key = keys[stamp(samples[i].time)] else { continue }
                let f = CGFloat((samples[i].time - samples[a].time) / gap)
                let h = max(ba.height, bb.height)
                let cx = ba.midX + (bb.midX - ba.midX) * f, cy = ba.midY + (bb.midY - ba.midY) * f
                let w = ba.width + (bb.width - ba.width) * f
                jobs.append(Job(index: i, key: key, expected: CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h), gap: gap))
            }
        }
        guard !jobs.isEmpty else { return 0 }

        let full = info.naturalSize
        let existing = frames
        let out = ResultBox(count: jobs.count)
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                DispatchQueue.concurrentPerform(iterations: min(detectors.count, jobs.count)) { w in
                    guard let decoder = try? reader.makeDecoder(outputSize: full) else { return }
                    while let j = out.next() {
                        autoreleasepool {
                            let job = jobs[j]
                            do {
                                let pixels = try decoder.decode(job.key)
                                let image = CIImage(cvPixelBuffer: pixels).oriented(info.orientation)
                                let upright = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                                var found: [PersonDetection] = []
                                // A wide crop first; if the climber is still not there, a tighter one.
                                for zoom in [3.5 + 0.02 * min(job.gap, 10) / Double(max(job.expected.height, 0.01)), 2.2] {
                                    let side = min(1, job.expected.height * CGFloat(zoom))
                                    let x0 = min(max(job.expected.midX - side / 2, 0), 1 - side)
                                    let y0 = min(max(job.expected.midY - side / 2, 0), 1 - side)
                                    let crop = CGRect(x: x0, y: y0, width: side, height: side)
                                    let people = try detectors[w].detect(image: upright.cropped(to: CGRect(
                                        x: crop.minX * upright.extent.width, y: crop.minY * upright.extent.height,
                                        width: crop.width * upright.extent.width, height: crop.height * upright.extent.height)))
                                    found = people.compactMap { p -> PersonDetection? in
                                        // People cut off by the edge of the crop give partial boxes: leave them out.
                                        let e: CGFloat = 0.01
                                        if (p.box.minX < e && crop.minX > e) || (p.box.maxX > 1 - e && crop.maxX < 1 - e)
                                            || (p.box.minY < e && crop.minY > e) || (p.box.maxY > 1 - e && crop.maxY < 1 - e) { return nil }
                                        var q = p
                                        q.box = CGRect(x: crop.minX + p.box.minX * side, y: crop.minY + p.box.minY * side,
                                                       width: p.box.width * side, height: p.box.height * side)
                                        q.keypoints = p.keypoints.map {
                                            SIMD3(Float(crop.minX) + $0.x * Float(side), Float(crop.minY) + $0.y * Float(side), $0.z)
                                        }
                                        // Already known from the first pass.
                                        if existing[job.index].people.contains(where: { iou($0.box, q.box) > 0.45 }) { return nil }
                                        return q
                                    }
                                    let near = found.contains { q in
                                        let d = hypot((q.box.midX - job.expected.midX) * aspect, q.box.midY - job.expected.midY) / job.expected.height
                                        let r = q.box.height / job.expected.height
                                        return d < 0.6 && r > 0.55 && r < 1.7
                                    }
                                    if near { break }
                                }
                                _ = out.store(j, found)
                            } catch {
                                out.fail(error)
                            }
                        }
                    }
                }
                if let error = out.error { throw error }
            }.value
        } onCancel: {
            out.cancel()
        }

        var gained = 0
        for (j, job) in jobs.enumerated() {
            guard let found = out.results[j], !found.isEmpty else { continue }
            frames[job.index].people.append(contentsOf: found)
            gained += 1
        }
        return gained
    }

    // MARK: - Shared

    static func finish(_ frames: [IdentityTracker.Frame], info: VideoInfo, initialBox: CGRect, followNext: Bool,
                       cancelled: Bool, progress: @Sendable (Double) -> Void) -> Result {
        var settings = IdentityTracker.Settings()
        settings.followNextClimber = followNext
        dump(frames)
        let (samples, diag) = IdentityTracker.solve(frames: frames, initialBox: initialBox,
                                               aspect: info.displaySize.width / info.displaySize.height, settings: settings)
        progress(1)
        return Result(samples: samples, lostFrames: samples.filter { $0.box == nil }.count, cancelled: cancelled, diagnostics: diag, frames: frames)
    }

    /// With CT_DUMP set, writes the detections to that file, one JSON line per frame.
    static func dump(_ frames: [IdentityTracker.Frame]) {
        if let dump = ProcessInfo.processInfo.environment["CT_DUMP"] {
            var lines: [String] = []
            for f in frames {
                let people = f.people.map { d -> String in
                    let kp = d.keypoints.map { String(format: "[%.4f,%.4f,%.2f]", $0.x, $0.y, $0.z) }.joined(separator: ",")
                    let sig = d.signature.map { String(format: "%.4f", $0) }.joined(separator: ",")
                    return String(format: "{\"b\":[%.4f,%.4f,%.4f,%.4f],\"s\":%.3f,", d.box.minX, d.box.minY, d.box.width, d.box.height, d.score)
                        + "\"k\":[\(kp)],\"c\":[\(sig)]}"
                }.joined(separator: ",")
                lines.append(String(format: "{\"t\":%.3f,", f.time) + "\"p\":[\(people)]}")
            }
            try? lines.joined(separator: "\n").write(toFile: dump, atomically: true, encoding: .utf8)
        }
    }

    /// Decode at reduced size; the model input is 1280 px on its long side.
    static func decodeSize(_ info: VideoInfo) -> CGSize {
        let longest = max(info.naturalSize.width, info.naturalSize.height)
        let scale = min(1, 1280 / longest)
        func even(_ v: CGFloat) -> CGFloat { (v * scale / 2).rounded() * 2 }
        return CGSize(width: even(info.naturalSize.width), height: even(info.naturalSize.height))
    }

    static func decodeSettings(_ info: VideoInfo) -> [String: Any] {
        let size = decodeSize(info)
        return [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ]
    }

    /// Shared work queue and results for the parallel workers.
    final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var nextIndex = 0
        private var done = 0
        private(set) var results: [[PersonDetection]?]
        private(set) var error: Error?
        private(set) var isCancelled = false

        init(count: Int) { results = Array(repeating: nil, count: count) }

        func next() -> Int? {
            lock.withLock {
                guard !isCancelled, error == nil, nextIndex < results.count else { return nil }
                defer { nextIndex += 1 }
                return nextIndex
            }
        }
        func store(_ i: Int, _ people: [PersonDetection]) -> Int? {
            lock.withLock { results[i] = people; done += 1; return done }
        }
        func fail(_ e: Error) { lock.withLock { if error == nil { error = e } } }
        func cancel() { lock.withLock { isCancelled = true } }
    }

    /// People in a single still image (for click-to-select).
    public static func detectPeople(in image: CGImage, detector: PoseDetector) -> [CGRect] {
        ((try? detector.detect(cgImage: image)) ?? []).map(\.box)
    }
}
