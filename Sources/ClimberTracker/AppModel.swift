import AppKit
import AVFoundation
import CoreML
import ClimberCore
import SwiftUI
import UniformTypeIdentifiers

enum ViewMode: String, CaseIterable, Identifiable {
    case source = "Source"
    case output = "Cropped"
    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    // Video
    @Published private(set) var url: URL?
    @Published private(set) var info: VideoInfo?
    let player = AVPlayer()
    @Published var currentTime: Double = 0
    @Published private(set) var isPlaying = false
    var isScrubbing = false

    // Trim range (seconds). nil means the start or end of the clip.
    @Published var inPoint: Double? { didSet { touch() } }
    @Published var outPoint: Double? { didSet { touch() } }

    // Selection and tracking
    /// The box the user drew or clicked, normalized, bottom-left origin.
    @Published var selection: CGRect?
    @Published private(set) var samples: [TrackSample] = [] { didSet { coverage = Self.coverage(of: samples); updateSkeleton(); touch() } }
    /// Everyone the detector found, kept so corrections need no new analysis.
    private var frames: [IdentityTracker.Frame] = []
    /// The first selection and every later correction.
    @Published private(set) var pins: [IdentityTracker.Pin] = []
    @Published private(set) var attempts: [IdentityTracker.Attempt] = []
    @Published private(set) var coverage: [Coverage] = []
    /// Working on a correction or on climbs (no meaningful percentage).
    @Published private(set) var working = false
    /// When the climber is back on the ground or gone, move on to whoever is climbing.
    @Published var followNextClimber = false { didSet { touch() } }
    @Published var speed: ClimberTracker.Speed = .fast
    @Published private(set) var trackingProgress: Double?
    @Published private(set) var status = "Open or drop a video to start."

    // Framing
    @Published var viewMode: ViewMode = .source { didSet { applyViewMode() } }
    @Published var framing = FramingSettings() {
        didSet {
            if framing.aspect != oldValue.aspect { rebuildComposition() }
            rebuildPath()
            touch()
        }
    }
    @Published var quality: OutputQuality = .native { didSet { rebuildComposition(); touch() } }

    // Output
    @Published var codec: OutputCodec = .hevc { didSet { touch() } }
    @Published var rate: OutputRate = .source { didSet { touch() } }
    @Published private(set) var slow: [SlowSegment] = [] { didSet { touch() } }
    @Published var slowdown: Double = 2.5 { didSet { touch() } }
    /// Start of a slow part whose end is not set yet.
    @Published private(set) var slowStart: Double?
    @Published var skeleton = false { didSet { updateSkeleton(); refreshPausedFrame(); touch() } }
    let queue = ExportQueue()

    // Look
    @Published private(set) var lut: CubeLUT?
    @Published var lutIntensity: Double = 1 {
        didSet {
            store.lutIntensity = lutIntensity
            refreshPausedFrame()
            touch()
        }
    }
    /// Straight lines over the cropped preview, to judge the lens correction. Never exported.
    @Published var showGrid = false
    @Published private(set) var path: CropPath?

    private var asset: AVURLAsset?
    private var detectors: [PoseDetector] = []

    /// Loads the YOLO pose model on first use: six instances, alternating Neural Engine and GPU,
    /// so fast mode can decode and detect several keyframes at once.
    private func loadDetectors() async throws -> [PoseDetector] {
        if !detectors.isEmpty { return detectors }
        let units: [MLComputeUnits] = [.cpuAndNeuralEngine, .cpuAndGPU]
        let loaded = try await withThrowingTaskGroup(of: PoseDetector.self) { group in
            for i in 0..<6 { group.addTask { try PoseDetector(computeUnits: units[i % 2]) } }
            return try await group.reduce(into: [PoseDetector]()) { $0.append($1) }
        }
        detectors = loaded
        return loaded
    }

    private func loadDetector() async throws -> PoseDetector {
        try await loadDetectors()[0]
    }
    private let store = CropStore()
    private var composition: AVVideoComposition?
    /// Full frame with the LUT, for the Source view. Only used while a LUT is loaded.
    private var sourceComposition: AVVideoComposition?
    private var trackTask: Task<ClimberTracker.Result, Error>?
    private var timeObserver: Any?
    private var rateObserver: NSKeyValueObservation?

    var isBusy: Bool { trackingProgress != nil || working }
    var duration: Double { info?.duration ?? 0 }

    init(projectFolder: URL = Project.folder) {
        self.projectFolder = projectFolder
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                self.currentTime = t.seconds
                self.matchPlaybackSpeed()
            }
        }
        if let last = UserDefaults.standard.string(forKey: "lastLUTPath"),
           FileManager.default.fileExists(atPath: last) {
            loadLUT(URL(fileURLWithPath: last))
        }
        rateObserver = player.observe(\.rate) { [weak self] p, _ in
            let playing = p.rate != 0
            Task { @MainActor in self?.isPlaying = playing }
        }
    }

    // MARK: Opening

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await open(url) }
        }
    }

    func open(_ url: URL) async {
        guard !isBusy else { status = "Wait for the current work to finish, or stop it, before opening another video."; return }
        saveNow()
        let asset = AVURLAsset(url: url)
        do {
            let info = try await VideoInfo.load(asset)
            var saved: Project?, problem: String?, mayReplace = true
            do { saved = try Project.load(for: url, in: projectFolder) } catch let e as Project.Unreadable {
                mayReplace = e.keptAs != nil
                problem = "Your earlier work on this clip could not be read. " + (e.keptAs.map { "It was kept as \($0.lastPathComponent)." }
                    ?? "It was left as it is, so new work on this clip will not be saved.")
            }
            mayReplaceSavedWork = mayReplace
            self.asset = asset
            self.info = info
            self.url = url
            restoring = true
            var project = saved ?? Project()
            if saved == nil { // a new clip starts with the current look
                project.framing = framing; project.quality = quality; project.codec = codec
                project.lutPath = lutURL?.path; project.lutIntensity = lutIntensity
            }
            apply(project)
            selection = nil
            slowStart = nil
            viewMode = .source
            currentTime = 0
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            rebuildPath()
            rebuildComposition()
            restoring = false
            if let problem { status = problem } else if saved != nil, !samples.isEmpty { status = "Opened with your earlier work on this clip. Changes are saved as you go." } else { status = String(format: "%.0f×%.0f, %.2f fps, %.1f s. Pause on a frame where the climber is visible, then click them (or drag a box around them).",
                            info.displaySize.width, info.displaySize.height, info.fps, info.duration) }
        } catch {
            status = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: Saved work

    private let projectFolder: URL
    private var restoring = false
    /// False while this clip has saved work that can be neither read nor put aside.
    private var mayReplaceSavedWork = true
    private var lutURL: URL?
    private var saveTask: Task<Void, Never>?

    private func apply(_ p: Project) {
        inPoint = p.inPoint; outPoint = p.outPoint
        frames = p.frames; pins = p.pins; samples = p.samples; attempts = p.attempts
        followNextClimber = p.followNextClimber
        framing = p.framing; quality = p.quality; codec = p.codec; rate = p.rate
        slow = p.slow; slowdown = p.slowdown; skeleton = p.skeleton
        lutIntensity = p.lutIntensity
        if let path = p.lutPath, FileManager.default.fileExists(atPath: path) {
            if lutURL?.path != path { loadLUT(URL(fileURLWithPath: path)) }
        } else {
            lut = nil; store.lut = nil; lutURL = nil
        }
    }

    /// Saves a second after the last change.
    private func touch() {
        guard !restoring, url != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.saveNow() }
        }
    }

    func saveNow() {
        guard let url, mayReplaceSavedWork else { return }
        saveTask?.cancel()
        // Nothing done with this clip yet: leave no file behind.
        guard !frames.isEmpty || inPoint != nil || outPoint != nil || !slow.isEmpty else { return }
        var p = Project()
        p.inPoint = inPoint; p.outPoint = outPoint
        p.frames = frames; p.pins = pins; p.samples = samples; p.attempts = attempts
        p.followNextClimber = followNextClimber
        p.framing = framing; p.quality = quality; p.codec = codec; p.rate = rate
        p.slow = slow; p.slowdown = slowdown; p.skeleton = skeleton
        p.lutPath = lutURL?.path; p.lutIntensity = lutIntensity
        p.save(for: url, in: projectFolder) { [weak self] error in
            Task { @MainActor in self?.status = "Could not save your work: \(error.localizedDescription)" }
        }
    }

    // MARK: Transport

    func togglePlay() {
        if isPlaying { player.pause() } else {
            if currentTime >= duration - 0.05 { seek(to: 0) }
            player.play()
        }
    }

    func seek(to t: Double) {
        currentTime = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 6000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(_ frames: Int) {
        player.pause()
        player.currentItem?.step(byCount: frames)
    }

    // MARK: Look

    func showLUTPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.message = "Choose a 3D LUT (.cube)"
        if panel.runModal() == .OK, let url = panel.url { loadLUT(url) }
    }

    func loadLUT(_ url: URL) {
        do {
            let lut = try CubeLUT(contentsOf: url)
            self.lut = lut
            lutURL = url
            touch()
            store.lut = lut
            UserDefaults.standard.set(url.path, forKey: "lastLUTPath")
            status = "Loaded LUT \(lut.name) (\(lut.dimension)³)."
            applyViewMode()
        } catch {
            status = "Could not load \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func removeLUT() {
        lut = nil
        lutURL = nil
        touch()
        store.lut = nil
        UserDefaults.standard.removeObject(forKey: "lastLUTPath")
        applyViewMode()
    }

    // MARK: Trim

    var rangeStart: Double { inPoint ?? 0 }
    var rangeEnd: Double { outPoint ?? duration }

    func setIn() {
        inPoint = currentTime
        if let o = outPoint, o <= currentTime { outPoint = nil }
    }

    func setOut() {
        outPoint = currentTime
        if let i = inPoint, i >= currentTime { inPoint = nil }
    }

    func clearRange() {
        inPoint = nil
        outPoint = nil
    }

    // MARK: Selection

    /// Select the detected person under a click (normalized, bottom-left origin).
    func pickPerson(at point: CGPoint) {
        guard let asset else { return }
        player.pause()
        let time = CMTime(seconds: currentTime, preferredTimescale: 6000)
        Task {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1920, height: 1920)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            guard let (image, _) = try? await generator.image(at: time) else { return }
            guard let detector = try? await loadDetector() else {
                status = "Could not load the YOLO pose model."
                return
            }
            let people = await Task.detached { ClimberTracker.detectPeople(in: image, detector: detector) }.value
            let hit = people.filter { $0.contains(point) }.min { $0.width * $0.height < $1.width * $1.height }
                ?? people.min { dist($0, point) < dist($1, point) }.flatMap { dist($0, point) < 0.08 ? $0 : nil }
            if let hit {
                selection = hit
                status = canCorrect
                    ? "Person selected. Press Follow this person from here to correct the track."
                    : "Climber selected. Press Track to follow them from here to the end."
            } else {
                status = "No person found there. Drag a box around the climber instead."
            }
        }
        func dist(_ r: CGRect, _ p: CGPoint) -> Double { hypot(r.midX - p.x, r.midY - p.y) }
    }

    // MARK: Tracking

    func startTracking() {
        guard let asset, let info, let box = selection else { return }
        player.pause()
        let start = currentTime
        let end = rangeEnd
        let followNext = followNextClimber
        let speed = self.speed
        guard start < end - 0.1 else {
            status = "The playhead is past the out point. Move it inside the range first."
            return
        }
        trackingProgress = 0
        status = "Tracking…"
        let work = Task.detached(priority: .userInitiated) { [weak self] in
            guard let detectors = try await self?.loadDetectors() else { throw CancellationError() }
            let report: @Sendable (Double) -> Void = { [weak self] p in
                Task { @MainActor in
                    if self?.trackingProgress != nil { self?.trackingProgress = p }
                }
            }
            if speed == .fast {
                return try await ClimberTracker.runFast(asset: asset, info: info, start: start, end: end, initialBox: box,
                                                        detectors: detectors, followNextClimber: followNext, progress: report)
            }
            return try await ClimberTracker.run(asset: asset, info: info, start: start, end: end, initialBox: box, detector: detectors[0],
                                         followNextClimber: followNext) { [weak self] p in
                Task { @MainActor in
                    if self?.trackingProgress != nil { self?.trackingProgress = p }
                }
            }
        }
        trackTask = work
        Task {
            defer { trackingProgress = nil }
            do {
                let result = try await work.value
                guard !result.frames.isEmpty else { status = "Stopped before anything was tracked."; return }
                // Keep what was analysed outside the span just tracked; replace what is inside it.
                let half = 0.5 / info.fps
                let spanEnd = result.frames.last?.time ?? start
                func outside(_ t: Double) -> Bool { t < start - half || t > spanEnd + half }
                let kept = frames.filter { outside($0.time) }
                frames = (kept + result.frames).sorted { $0.time < $1.time }
                pins = (pins.filter { outside($0.time) } + [IdentityTracker.Pin(time: result.frames.first?.time ?? start, box: box)])
                    .sorted { $0.time < $1.time }
                samples = kept.isEmpty ? result.samples : follow(pins).samples
                selection = nil
                rebuildPath()
                status = (result.cancelled ? "Stopped. Kept \(result.samples.count) tracked frames. " : "") + trackSummary + Self.note(on: result)
                if !result.cancelled { viewMode = .output }
            } catch {
                status = "Tracking failed: \(error.localizedDescription)"
            }
        }
    }

    func stopTracking() { trackTask?.cancel() }

    private func follow(_ pins: [IdentityTracker.Pin]) -> (samples: [TrackSample], diagnostics: IdentityTracker.Diagnostics) {
        var settings = IdentityTracker.Settings()
        settings.followNextClimber = followNextClimber
        let d = info?.displaySize ?? CGSize(width: 1, height: 1)
        return IdentityTracker.solve(frames: frames, pins: pins, aspect: d.width / d.height, settings: settings)
    }

    private var trackSummary: String { Self.summary(of: coverage) }

    static func summary(of coverage: [Coverage]) -> String {
        guard coverage.contains(where: { $0.kind != .absent }) else {
            return "The climber was not found. Go to a frame where they are clearly visible, select them and track again."
        }
        let lost = coverage.filter { $0.kind == .lost }.count
        return "Followed the climber" + (lost == 0 ? " without losing them." : "; lost them in \(lost) place\(lost == 1 ? "" : "s"), shown in red under the video.")
            + " If it follows the wrong person somewhere, go there in Source view, click the right one and correct it."
    }

    /// The closer second look only fills gaps, so the track is kept when it fails, but the user should know.
    private static func note(on result: ClimberTracker.Result) -> String {
        result.secondLookProblem.map { " The closer look at missed places failed, so there may be more gaps than usual: \($0)" } ?? ""
    }

    // MARK: Corrections

    /// The playhead is in a part that was analysed, so a selection there can correct the track at once.
    var canCorrect: Bool {
        guard let a = frames.first?.time, let b = frames.last?.time else { return false }
        return currentTime >= a - 1 && currentTime <= b + 1
    }

    func correctHere() {
        guard let box = selection, canCorrect else { return }
        player.pause()
        // A second correction at the same place replaces the first.
        let new = (pins.filter { abs($0.time - currentTime) > 1 } + [IdentityTracker.Pin(time: currentTime, box: box)]).sorted { $0.time < $1.time }
        refollow(new) { [weak self] in
            guard let self else { return }
            self.selection = nil
            self.status = "Corrected. " + self.trackSummary
        }
    }

    func removePin(_ pin: IdentityTracker.Pin) {
        refollow(pins.filter { $0 != pin }) { [weak self] in self?.status = "Correction removed." }
    }

    /// Follows the pinned person through the stored detections, looking again only where they were missed.
    private func refollow(_ new: [IdentityTracker.Pin], then done: @escaping @MainActor () -> Void) {
        guard let asset, let info, !isBusy else { return }
        working = true
        status = "Following…"
        let frames = self.frames, next = followNextClimber
        Task {
            defer { working = false }
            do {
                let detectors = try await loadDetectors()
                let result = try await Task.detached(priority: .userInitiated) {
                    try await ClimberTracker.resolve(asset: asset, info: info, frames: frames, pins: new, followNextClimber: next, detectors: detectors)
                }.value
                self.frames = result.frames
                pins = new
                samples = result.samples
                rebuildPath()
                done()
                status += Self.note(on: result)
            } catch { status = "Could not correct the track: \(error.localizedDescription)" }
        }
    }

    // MARK: Climbs

    /// Lists every climb in the range, by anyone. Analyses the parts of the range that were not analysed yet.
    func findAttempts() {
        guard let asset, let info, !isBusy else { return }
        player.pause()
        let start = rangeStart, end = rangeEnd
        let first = frames.first?.time ?? .infinity, last = frames.last?.time ?? -.infinity
        let covered = first <= start + 2 && last >= end - 2
        if covered { listAttempts(); return }
        trackingProgress = 0
        status = "Looking for climbs…"
        let work = Task.detached(priority: .userInitiated) { [weak self] in
            guard let detectors = try await self?.loadDetectors() else { throw CancellationError() }
            return try await ClimberTracker.runFast(asset: asset, info: info, start: start, end: end, initialBox: nil, detectors: detectors) { [weak self] p in
                Task { @MainActor in if self?.trackingProgress != nil { self?.trackingProgress = p } }
            }
        }
        trackTask = work
        Task {
            defer { trackingProgress = nil }
            do {
                let result = try await work.value
                guard !result.cancelled else { status = "Stopped."; return }
                frames = (frames + result.frames.filter { $0.time < first - 0.01 || $0.time > last + 0.01 }).sorted { $0.time < $1.time }
                if !pins.isEmpty { samples = follow(pins).samples; rebuildPath() }
                listAttempts()
            } catch { status = "Could not look for climbs: \(error.localizedDescription)" }
        }
    }

    private func listAttempts() {
        guard let d = info?.displaySize else { return }
        attempts = IdentityTracker.attempts(frames: frames, aspect: d.width / d.height)
            .filter { $0.end > rangeStart && $0.start < rangeEnd }
        status = attempts.isEmpty ? "No climbs found in this range." : "Found \(attempts.count) climb\(attempts.count == 1 ? "" : "s")."
        touch()
    }

    private func span(of a: IdentityTracker.Attempt) -> (start: Double, end: Double) { (max(0, a.start - 2), min(duration, a.end + 2)) }
    private func pin(for a: IdentityTracker.Attempt) -> IdentityTracker.Pin? {
        // A clear sighting in the middle of the climb identifies the person best.
        let seen = a.samples.filter { $0.time >= a.start && $0.time <= a.end }
        return seen.isEmpty ? nil : seen[seen.count / 2].box.map { .init(time: seen[seen.count / 2].time, box: $0) }
    }

    /// Trims to one climb and follows that climber.
    func show(_ a: IdentityTracker.Attempt) {
        guard let pin = pin(for: a), !isBusy else { return }
        let s = span(of: a)
        refollow([pin]) { [weak self] in
            guard let self else { return }
            self.inPoint = s.start; self.outPoint = s.end
            self.seek(to: s.start)
            self.viewMode = .output
            self.status = "Showing the climb at \(timeString(a.start)). " + self.trackSummary
        }
    }

    /// Queues each climb as its own file, following its own climber.
    func exportAttempts() {
        guard let asset, let info, let url, !attempts.isEmpty, !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose a folder for \(attempts.count) video files"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        working = true
        status = "Preparing \(attempts.count) climbs…"
        let list = attempts, frames = self.frames, name = url.deletingPathExtension().lastPathComponent
        Task {
            defer { working = false }
            do {
                let detectors = try await loadDetectors()
                var note = ""
                for (i, a) in list.enumerated() {
                    guard let pin = pin(for: a) else { continue }
                    let result = try await Task.detached(priority: .userInitiated) {
                        try await ClimberTracker.resolve(asset: asset, info: info, frames: frames, pins: [pin], detectors: detectors)
                    }.value
                    if note.isEmpty { note = Self.note(on: result) }
                    let s = span(of: a)
                    let out = queue.freeURL(folder.appendingPathComponent("\(name)-climb\(i + 1).\(codec.fileExtension)"))
                    if let r = request(to: out, start: s.start, end: s.end, samples: result.samples) { queue.add(r) }
                }
                status = "Queued \(list.count) climbs." + note
                queue.start()
            } catch { status = "Could not prepare the climbs: \(error.localizedDescription)" }
        }
    }

    // MARK: Timeline

    struct Coverage: Identifiable {
        enum Kind { case seen, guessed, lost, absent }
        var start: Double, end: Double, kind: Kind
        var id: Double { start }
    }

    /// Seen; guessed (a gap of up to 3 s, bridged); lost (longer: the camera waits); absent (before the first or after the last sighting).
    static func coverage(of samples: [TrackSample]) -> [Coverage] {
        guard let first = samples.first, let last = samples.last else { return [] }
        let seen = samples.filter { $0.box != nil }.map(\.time)
        guard let a = seen.first, let b = seen.last else { return [Coverage(start: first.time, end: last.time, kind: .absent)] }
        let times = samples.map(\.time)
        let step = zip(times, times.dropFirst()).map { $1 - $0 }.sorted().middle ?? 1
        var out: [Coverage] = []
        if a > first.time { out.append(Coverage(start: first.time, end: a, kind: .absent)) }
        var runStart = a
        for (x, y) in zip(seen, seen.dropFirst()) where y - x > step * 1.5 {
            if x > runStart { out.append(Coverage(start: runStart, end: x, kind: .seen)) }
            out.append(Coverage(start: x, end: y, kind: y - x > 3 ? .lost : .guessed))
            runStart = y
        }
        if b > runStart { out.append(Coverage(start: runStart, end: b, kind: .seen)) }
        if last.time > b { out.append(Coverage(start: b, end: last.time, kind: .absent)) }
        return out
    }

    var hasProblems: Bool { coverage.contains { $0.kind == .lost } }

    /// Goes to the next place where the climber was lost, starting over after the last one.
    func nextProblem() {
        let lost = coverage.filter { $0.kind == .lost }
        guard let next = lost.first(where: { $0.start > currentTime + 0.1 }) ?? lost.first else { return }
        player.pause()
        viewMode = .source
        seek(to: next.start + 0.05)
        status = "Lost from \(timeString(next.start)) to \(timeString(next.end)). Click the climber in this part, or drag a box around them, then correct it."
    }

    // MARK: Slow motion and skeleton

    func markSlow() {
        if let s = slowStart {
            slowStart = nil
            let a = min(s, currentTime), b = max(s, currentTime)
            guard b - a > 0.1 else { status = "Move the playhead to the end of the slow part first."; return }
            // Overlapping parts become one.
            let touching = slow.filter { $0.start <= b && $0.end >= a }
            let merged = SlowSegment(start: min(a, touching.map(\.start).min() ?? a), end: max(b, touching.map(\.end).max() ?? b))
            if slow.isEmpty, rate == .source { rate = .fps24 } // a 60 fps clip has enough frames for 2.5× at 24
            slow = (slow.filter { s in !touching.contains(s) } + [merged]).sorted { $0.start < $1.start }
        } else { slowStart = currentTime }
    }
    func cancelSlow() { slowStart = nil }
    func removeSlow(_ s: SlowSegment) { slow.removeAll { $0.id == s.id } }

    private func matchPlaybackSpeed() {
        guard player.rate != 0 else { return }
        let inSlow = slow.contains { currentTime >= $0.start && currentTime < $0.end }
        let wanted = Float(inSlow ? 1 / slowdown : 1)
        if abs(player.rate - wanted) > 0.01 { player.rate = wanted }
    }

    /// Limbs move too fast for one sample per second, so the skeleton needs Precise analysis.
    @Published private(set) var skeletonUsable = false
    private func updateSkeleton() {
        skeletonUsable = SkeletonTrack.isUsable(samples)
        store.skeleton = skeleton && skeletonUsable ? SkeletonTrack(samples) : nil
    }

    func clearTrack() {
        frames = []
        pins = []
        attempts = []
        samples = []
        rebuildPath()
        status = "Track cleared."
    }

    /// The tracked box nearest to the current time, if any.
    var currentBox: CGRect? {
        guard let info, !samples.isEmpty else { return nil }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].time < currentTime { lo = mid + 1 } else { hi = mid }
        }
        // Between two sightings up to 3 s apart, show the box on its way from one to the other.
        guard let a = samples[...lo].last(where: { $0.box != nil && $0.time <= currentTime + 0.5 / info.fps }),
              let boxA = a.box else { return nil }
        if currentTime - a.time < 1.5 / info.fps { return boxA }
        guard let b = samples[lo...].first(where: { $0.box != nil }), let boxB = b.box, b.time - a.time <= 3, b.time > a.time else { return nil }
        let f = (currentTime - a.time) / (b.time - a.time)
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * f }
        return CGRect(x: mix(boxA.minX, boxB.minX), y: mix(boxA.minY, boxB.minY), width: mix(boxA.width, boxB.width), height: mix(boxA.height, boxB.height))
    }

    // MARK: Crop path and preview

    private func rebuildPath() {
        guard let info else { return }
        let path = CropPath(samples: samples, info: info, settings: framing)
        self.path = path
        store.path = path
        refreshPausedFrame()
    }

    private func rebuildComposition() {
        guard let asset, let info else { return }
        let size = CropPath.outputSize(display: info.displaySize, aspect: framing.aspect, quality: quality)
        let store = self.store
        Task {
            do {
                composition = try await Renderer.makeComposition(asset: asset, info: info, renderSize: size, store: store)
                sourceComposition = try await Renderer.makeComposition(asset: asset, info: info, renderSize: info.displaySize,
                                                                       store: store, crop: false)
                applyViewMode()
            } catch {
                status = "Could not build preview: \(error.localizedDescription)"
            }
        }
    }

    private func applyViewMode() {
        let chosen: AVVideoComposition?
        switch viewMode {
        case .output: chosen = composition
        case .source: chosen = lut == nil ? nil : sourceComposition
        }
        player.currentItem?.videoComposition = chosen?.mutableCopy() as? AVVideoComposition
    }

    /// The player does not redraw a paused frame when the crop changes; reassigning the composition makes it.
    private func refreshPausedFrame() {
        guard !isPlaying, viewMode == .output || lut != nil else { return }
        applyViewMode()
    }

    // MARK: Export

    /// `startNow` false only lines it up, so more clips can be added before starting.
    func showExportPanel(startNow: Bool) {
        guard let url else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [codec == .hevc ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-tracked." + codec.fileExtension
        if !startNow { panel.prompt = "Add to Queue" }
        guard panel.runModal() == .OK, let out = panel.url else { return }
        guard out.standardizedFileURL != url.standardizedFileURL else {
            status = "Choose another name: that is the original video."
            return
        }
        guard !queue.items.contains(where: { $0.request.output == out && $0.state != .done }) else {
            status = "\(out.lastPathComponent) is already in the queue. Choose another name."
            return
        }
        guard let r = request(to: out, start: rangeStart, end: rangeEnd, samples: samples) else { return }
        player.pause()
        queue.add(r)
        status = startNow ? "Exporting \(out.lastPathComponent). You can keep working." : "Added \(out.lastPathComponent) to the queue."
        if startNow { queue.start() }
    }

    func request(to out: URL, start: Double, end: Double, samples: [TrackSample]) -> ExportRequest? {
        guard let url else { return nil }
        var r = ExportRequest(source: url, output: out, start: start, end: end, samples: samples, framing: framing, quality: quality)
        r.codec = codec; r.rate = rate; r.slow = slow; r.slowdown = slowdown
        r.skeleton = skeleton && SkeletonTrack.isUsable(samples)
        r.lut = lut; r.lutIntensity = lutIntensity
        return r
    }
}

private extension Array {
    var middle: Element? { isEmpty ? nil : self[count / 2] }
}
