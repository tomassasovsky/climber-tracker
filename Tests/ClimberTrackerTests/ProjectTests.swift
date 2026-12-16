import ClimberCore
import Foundation
import Testing
@testable import ClimberTracker

/// Saved work must survive updates of the app, and must never be replaced when it cannot be read.
@Suite struct ProjectTests {
    let folder: URL, clip: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        clip = folder.appendingPathComponent("clip.mov")
        try Data("not really a video".utf8).write(to: clip)
    }
    var projects: URL { folder.appendingPathComponent("Projects") }
    func cleanUp() { try? FileManager.default.removeItem(at: folder) }
    func store(_ data: Data) throws {
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try data.write(to: Project.file(for: clip, in: projects))
    }

    @Test func savesAndLoadsEverything() throws {
        defer { cleanUp() }
        let old = try PropertyListDecoder().decode(Project.self, from: Data(contentsOf: fixture))
        old.save(for: clip, in: projects) { Issue.record($0) }
        Project.flush()
        let new = try #require(try Project.load(for: clip, in: projects))
        // Compared as plists, so a property missing from `init(from:)` shows up here.
        #expect(try plist(new).isEqual(to: try plist(old) as! [AnyHashable: Any]))
    }

    @Test func aClipWithoutSavedWorkGivesNothing() throws {
        defer { cleanUp() }
        #expect(try Project.load(for: clip, in: projects) == nil)
    }

    /// The fixture is a file as version 0.1 wrote it. Do not update it when the format changes: it stands for the files people have.
    var fixture: URL { Bundle.module.url(forResource: "Fixtures/project-0.1", withExtension: "plist")! }

    @Test func opensWorkSavedByVersion01() throws {
        defer { cleanUp() }
        try store(Data(contentsOf: fixture))
        let p = try #require(try Project.load(for: clip, in: projects))
        #expect(p.inPoint == 3)
        #expect(p.outPoint == 42)
        #expect(p.frames.count == 2)
        #expect(p.frames.first?.people.first?.keypoints.count == 17)
        #expect(p.pins.count == 1)
        #expect(p.samples.count == 2)
        #expect(p.attempts.count == 1)
        #expect(p.followNextClimber)
        #expect(p.framing.aspect == .square)
        #expect(p.quality == .hd)
        #expect(p.codec == .h264)
        #expect(p.rate == .fps24)
        #expect(p.slow.map(\.start) == [5])
        #expect(p.slowdown == 3)
        #expect(p.skeleton)
        #expect(p.lutPath == "/tmp/look.cube")
        #expect(p.lutIntensity == 0.5)
    }

    /// The other way round of adding a setting: every key the file lacks must fall back to its default.
    @Test func everySettingMayBeMissing() throws {
        defer { cleanUp() }
        let all = try plist(try PropertyListDecoder().decode(Project.self, from: Data(contentsOf: fixture)))
        for key in all.allKeys {
            let less = NSMutableDictionary(dictionary: all)
            less.removeObject(forKey: key)
            try store(PropertyListSerialization.data(fromPropertyList: less, format: .binary, options: 0))
            let p = try #require(try Project.load(for: clip, in: projects), "without \(key)")
            #expect(p.frames.count == (key as? String == "frames" ? 0 : 2))
        }
    }

    @Test func unreadableWorkIsPutAside() throws {
        defer { cleanUp() }
        let damaged = Data("damaged".utf8)
        try store(damaged)
        let error = #expect(throws: Project.Unreadable.self) { try Project.load(for: clip, in: projects) }
        let kept = try #require(error?.keptAs)
        var new = Project()
        new.inPoint = 1
        new.save(for: clip, in: projects) { Issue.record($0) }
        Project.flush()
        #expect(try Data(contentsOf: kept) == damaged)
        #expect(try Project.load(for: clip, in: projects)?.inPoint == 1)
    }

    @Test func aFailedSaveIsReported() async throws {
        defer { cleanUp() }
        try Data().write(to: projects) // a file where the folder should be
        await confirmation { failed in
            Project().save(for: clip, in: projects) { _ in failed() }
            Project.flush()
        }
    }

    private func plist(_ p: Project) throws -> NSDictionary {
        try #require(try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(p), format: nil) as? NSDictionary)
    }
}
