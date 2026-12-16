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
        /// Why the second look could not be taken, if it failed. The track is complete apart from that.
        public var secondLookProblem: String?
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
        guard cancelled || !frames.isEmpty else { throw CoreError.readerFailed("there are no frames to analyse in this part") }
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
        guard !keys.isEmpty else { throw CoreError.readerFailed("there are no frames to analyse in this part") }
        let box = try await inParallel(keys.count, workers: detectors.count, progress: progress) { w in
            let decoder = try reader.makeDecoder()
            return { i in try detectors[w].detect(pixelBuffer: try decoder.decode(keys[i]), orientation: info.orientation) }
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
        var frames = input, recovered = 0, problem: String?
        if let first = frames.first, let last = frames.last, ProcessInfo.processInfo.environment["CT_NOZOOM"] == nil,
           let reader = try? await KeyframeReader(asset: asset, start: first.time, end: last.time, spacing: 0, outputSize: decodeSize(info)) {
            // Each round shortens the gaps, which makes the next round's guess of where to look better.
            for _ in 0..<3 {
                let samples = IdentityTracker.solve(frames: frames, pins: pins, aspect: aspect, settings: settings).samples
                do {
                    let gained = try await redetect(&frames, samples: samples, reader: reader, info: info, detectors: detectors)
                    recovered += gained
                    if gained == 0 || Task.isCancelled { break }
                } catch {
                    problem = error.localizedDescription
                    break
                }
            }
        }
        dump(frames)
        let (samples, diag) = IdentityTracker.solve(frames: frames, pins: pins, aspect: aspect, settings: settings)
        return Result(samples: samples, lostFrames: samples.filter { $0.box == nil }.count, cancelled: Task.isCancelled,
                      diagnostics: diag, recovered: recovered, secondLookProblem: problem, frames: frames)
    }

    // MARK: - Second look at the frames where the followed person was missed

    /// One zoomed look at part of a frame, possibly tilted (degrees) or mirrored.
    struct Look {
        var zoom: Double
        var tilt = 0.0
        var mirrored = false

        /// The people in a square of `zoom` body heights around `expected`, in coordinates of the whole frame.
        func people(in image: CIImage, around expected: CGRect, detector: PoseDetector) throws -> [PersonDetection] {
            let w = image.extent.width, h = image.extent.height
            let side = min(h, max(expected.height * h, expected.width * w) * CGFloat(zoom))
            var centre = CGPoint(x: expected.midX * w, y: expected.midY * h)
            if tilt == 0 { // keep an upright look inside the frame
                centre.x = side >= w ? w / 2 : min(max(centre.x, side / 2), w - side / 2)
                centre.y = min(max(centre.y, side / 2), h - side / 2)
            }
            let toLook = CGAffineTransform(translationX: -centre.x, y: -centre.y)
                .concatenating(CGAffineTransform(scaleX: mirrored ? -1 : 1, y: 1))
                .concatenating(CGAffineTransform(rotationAngle: tilt * .pi / 180))
                .concatenating(CGAffineTransform(translationX: side / 2, y: side / 2))
            let toFrame = toLook.inverted()
            let square = CGRect(x: 0, y: 0, width: side, height: side)
            let gray = CIImage(color: CIColor(red: 114 / 255, green: 114 / 255, blue: 114 / 255)).cropped(to: square)
            let view = image.transformed(by: toLook).cropped(to: square).composited(over: gray)
            func back(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let p = CGPoint(x: x * side, y: y * side).applying(toFrame)
                return CGPoint(x: p.x / w, y: p.y / h)
            }
            return try detector.detect(image: view).compactMap { p in
                let b = p.box
                // People cut off by the edge of the look give partial boxes: leave them out, unless it is the frame's edge.
                let e: CGFloat = 0.01
                for (cut, x, y) in [(b.minX < e, 0, 0.5), (b.maxX > 1 - e, 1, 0.5), (b.minY < e, 0.5, 0), (b.maxY > 1 - e, 0.5, 1)] as [(Bool, CGFloat, CGFloat)] where cut {
                    let q = back(x, y)
                    if q.x > e, q.x < 1 - e, q.y > e, q.y < 1 - e { return nil }
                }
                var q = p
                q.secondLook = true
                q.keypoints = p.keypoints.map { let k = back(CGFloat($0.x), CGFloat($0.y)); return SIMD3(Float(k.x), Float(k.y), $0.z) }
                if mirrored { // left and right change places
                    for i in stride(from: 1, to: 16, by: 2) where q.keypoints.count > i + 1 { q.keypoints.swapAt(i, i + 1) }
                }
                let corners = [back(b.minX, b.minY), back(b.maxX, b.minY), back(b.minX, b.maxY), back(b.maxX, b.maxY)]
                func bounds(_ v: [CGPoint]) -> CGRect {
                    let xs = v.map(\.x), ys = v.map(\.y)
                    return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                }
                q.box = bounds(corners)
                // The upright box around a tilted box is too big; the joints show how far the body really reaches.
                let joints = q.keypoints.filter { $0.z > 0.4 }.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
                if tilt != 0, joints.count >= 6 {
                    let margin = 0.08 * max(b.width, b.height) * side
                    q.box = bounds(joints).insetBy(dx: -margin / w, dy: -margin / h).intersection(q.box)
                }
                return q
            }
        }
    }


    /// The first pass sees the whole frame shrunk to the model size, so a climber high on the wall is small
    /// and is sometimes missed. For each such keyframe this decodes the frame at full size, crops around the
    /// place the climber should be (between the sightings before and after), and runs the model on the crop.
    /// What it finds is added to the frame's people, marked as a second look: it can fill gaps in the followed
    /// person's track, but it never changes who is who.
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
        let out = try await inParallel(jobs.count, workers: min(detectors.count, jobs.count)) { [jobs] w in
            let decoder = try reader.makeDecoder(outputSize: full)
            return { j in
                let job = jobs[j]
                let pixels = try decoder.decode(job.key)
                let image = CIImage(cvPixelBuffer: pixels).oriented(info.orientation)
                let upright = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                var found: [PersonDetection] = []
                // People who lean far into an overhang are often not recognised upright but clearly
                // seen when the picture is tilted, so the looks differ in zoom, tilt and mirroring.
                // They stop as soon as somebody is found where the climber should be.
                let wide = 3.5 + 0.02 * min(job.gap, 10) / Double(max(job.expected.height, 0.01))
                for look in [Look(zoom: wide), Look(zoom: 3.5, tilt: -30), Look(zoom: 3.5, tilt: 30), Look(zoom: 2.2),
                             Look(zoom: 2.0, tilt: -30), Look(zoom: 2.6, tilt: -60), Look(zoom: 2.0, tilt: 30),
                             Look(zoom: 2.6, tilt: 60), Look(zoom: 2.6, mirrored: true)] {
                    let people = try look.people(in: upright, around: job.expected, detector: detectors[w])
                        // Leave out who is already known from the first pass or an earlier look. A faint
                        // first-pass box does not count: the tracker ignores those.
                        .filter { q in q.score >= 0.3 && !(existing[job.index].people + found).contains { $0.score >= 0.3 && iou($0.box, q.box) > 0.45 } }
                    found += people
                    let near = people.contains { q in
                        let d = hypot((q.box.midX - job.expected.midX) * aspect, q.box.midY - job.expected.midY) / job.expected.height
                        let r = max(q.box.height, q.box.width * aspect) / max(job.expected.height, job.expected.width * aspect)
                        return d < 0.6 && r > 0.55 && r < 1.7
                    }
                    if near { break }
                }
                return found
            }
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

    /// Runs `count` jobs on several threads. `makeWorker` is called once per thread, for what cannot be shared
    /// (such as a decoder), and returns the function that does one job.
    ///
    /// A thread whose worker cannot be made leaves its jobs to the others. If that leaves jobs undone, the error is
    /// thrown: missing results always mean that the work was cancelled, never that it failed unnoticed.
    static func inParallel(_ count: Int, workers: Int, progress: @escaping @Sendable (Double) -> Void = { _ in },
                           makeWorker: @escaping @Sendable (Int) throws -> (Int) throws -> [PersonDetection]) async throws -> ResultBox {
        let box = ResultBox(count: count)
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let work: (Int) throws -> [PersonDetection]
                    do { work = try makeWorker(w) } catch { box.workerFailed(error); return }
                    while let i = box.next() {
                        autoreleasepool {
                            do {
                                let done = box.store(i, try work(i))
                                if done % 5 == 0 { progress(min(0.99, Double(done) / Double(count))) }
                            } catch { box.fail(error) }
                        }
                    }
                }
                try box.check()
            }.value
        } onCancel: {
            box.cancel()
        }
        return box
    }

    /// Shared work queue and results for the parallel workers.
    final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var nextIndex = 0
        private var done = 0
        private(set) var results: [[PersonDetection]?]
        private var error: Error?
        private var workerError: Error?
        private(set) var isCancelled = false

        init(count: Int) { results = Array(repeating: nil, count: count) }

        func next() -> Int? {
            lock.withLock {
                guard !isCancelled, error == nil, nextIndex < results.count else { return nil }
                defer { nextIndex += 1 }
                return nextIndex
            }
        }
        func store(_ i: Int, _ people: [PersonDetection]) -> Int {
            lock.withLock { results[i] = people; done += 1; return done }
        }
        func fail(_ e: Error) { lock.withLock { if error == nil { error = e } } }
        func workerFailed(_ e: Error) { lock.withLock { if workerError == nil { workerError = e } } }
        /// Call when all workers have stopped.
        func check() throws {
            try lock.withLock {
                if let error { throw error }
                if !isCancelled, done < results.count { throw workerError ?? CoreError.readerFailed("some frames were not analysed") }
            }
        }
        func cancel() { lock.withLock { isCancelled = true } }
    }

    /// People in a single still image (for click-to-select).
    public static func detectPeople(in image: CGImage, detector: PoseDetector) -> [CGRect] {
        ((try? detector.detect(cgImage: image)) ?? []).map(\.box)
    }
}
