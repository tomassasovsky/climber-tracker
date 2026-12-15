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

    private static let writer = DispatchQueue(label: "climbertracker.projects")

    private static func file(for video: URL) -> URL? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        var dir = support.appendingPathComponent("ClimberTracker/Projects", isDirectory: true)
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["CT_SELFTEST"] { dir = URL(fileURLWithPath: test).appendingPathComponent("Projects") }
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(video.lastPathComponent)-\(size).plist")
    }

    static func load(for video: URL) -> Project? {
        writer.sync {
            guard let f = file(for: video), let data = try? Data(contentsOf: f) else { return nil }
            return try? PropertyListDecoder().decode(Project.self, from: data)
        }
    }

    func save(for video: URL) {
        Self.writer.async {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let f = Self.file(for: video), let data = try? encoder.encode(self) else { return }
            try? data.write(to: f, options: .atomic)
        }
    }

    /// Waits for pending saves (before quitting).
    static func flush() { writer.sync {} }
}
