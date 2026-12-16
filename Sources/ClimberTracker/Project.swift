import ClimberCore
import Foundation

/// Everything worth keeping about a clip. Saved by itself, and found again by the video's name and size,
/// so a copy of the same clip in another folder opens with its work intact.
struct Project: Codable {
    var inPoint: Double?
    var outPoint: Double?
    var frames: [IdentityTracker.Frame] = []
    var pins: [IdentityTracker.Pin] = []
    var samples: [TrackSample] = []
    var attempts: [IdentityTracker.Attempt] = []
    var followNextClimber = false
    var framing = FramingSettings()
    var quality = OutputQuality.native
    var codec = OutputCodec.hevc
    var rate = OutputRate.source
    var slow: [SlowSegment] = []
    var slowdown = 2.5
    var skeleton = false
    var lutPath: String?
    var lutIntensity = 1.0

    init() {}

    /// Work saved by an older version lacks the newer settings; those keep their defaults.
    /// A new property needs a line here, or it is not restored.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T { try c.decodeIfPresent(T.self, forKey: key) ?? fallback }
        inPoint = try c.decodeIfPresent(Double.self, forKey: .inPoint)
        outPoint = try c.decodeIfPresent(Double.self, forKey: .outPoint)
        frames = try read(.frames, frames)
        pins = try read(.pins, pins)
        samples = try read(.samples, samples)
        attempts = try read(.attempts, attempts)
        followNextClimber = try read(.followNextClimber, followNextClimber)
        framing = try read(.framing, framing)
        quality = try read(.quality, quality)
        codec = try read(.codec, codec)
        rate = try read(.rate, rate)
        slow = try read(.slow, slow)
        slowdown = try read(.slowdown, slowdown)
        skeleton = try read(.skeleton, skeleton)
        lutPath = try c.decodeIfPresent(String.self, forKey: .lutPath)
        lutIntensity = try read(.lutIntensity, lutIntensity)
    }

    /// Saved work exists but cannot be read. `keptAs` is where it was put aside, so that new work does not
    /// replace it; nil means it could not be moved.
    struct Unreadable: Error {
        let keptAs: URL?
        let reason: Error
    }

    private static let writer = DispatchQueue(label: "climbertracker.projects")

    /// Where the saved work of all clips is kept.
    static var folder: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["CT_SELFTEST"] { return URL(fileURLWithPath: test).appendingPathComponent("Projects") }
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent("ClimberTracker/Projects", isDirectory: true)
    }

    static func file(for video: URL, in folder: URL) throws -> URL {
        let size = try FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int ?? 0
        return folder.appendingPathComponent("\(video.lastPathComponent)-\(size).plist")
    }

    /// The saved work for a clip, or nil if there is none. Throws `Unreadable` if there is some but it cannot be read.
    static func load(for video: URL, in folder: URL = folder) throws -> Project? {
        try writer.sync {
            let file = try file(for: video, in: folder)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            do {
                return try PropertyListDecoder().decode(Project.self, from: Data(contentsOf: file))
            } catch {
                let aside = file.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString.prefix(8)).plist")
                let moved = (try? FileManager.default.moveItem(at: file, to: aside)) != nil
                throw Unreadable(keptAs: moved ? aside : nil, reason: error)
            }
        }
    }

    /// Saves in the background. `failed` is called, on that background queue, if the file cannot be written.
    func save(for video: URL, in folder: URL = folder, failed: @escaping @Sendable (Error) -> Void) {
        Self.writer.async {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try encoder.encode(self).write(to: Self.file(for: video, in: folder), options: .atomic)
            } catch { failed(error) }
        }
    }

    /// Waits for pending saves (before quitting).
    static func flush() { writer.sync {} }
}
