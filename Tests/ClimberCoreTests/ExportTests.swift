import AVFoundation
import Foundation
import Testing
@testable import ClimberCore

@Suite struct ExportTests {
    let folder: TemporaryFolder
    var out: URL { folder.url.appendingPathComponent("climb.mov") }
    var files: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted() } }
    init() throws { folder = try TemporaryFolder() }

    @Test func aFailedExportKeepsTheOldFile() async throws {
        try Data("old".utf8).write(to: out)
        await #expect(throws: TestError.self) {
            try await Renderer.replacing(out) { try Data("half".utf8).write(to: $0); throw TestError() }
        }
        #expect(try Data(contentsOf: out) == Data("old".utf8))
        #expect(try files == ["climb.mov"])
    }

    @Test func aFinishedExportReplacesTheOldFile() async throws {
        try Data("old".utf8).write(to: out)
        try await Renderer.replacing(out) { new in
            try Data("new".utf8).write(to: new)
            #expect(try Data(contentsOf: out) == Data("old".utf8)) // until the new one is complete
        }
        #expect(try Data(contentsOf: out) == Data("new".utf8))
        #expect(try files == ["climb.mov"])
    }

    @Test func aFailedExportLeavesNothingBehind() async throws {
        await #expect(throws: TestError.self) {
            try await Renderer.replacing(out) { try Data("half".utf8).write(to: $0); throw TestError() }
        }
        #expect(try files.isEmpty)
    }

    func request(seconds: Double) async throws -> ExportRequest {
        let source = folder.url.appendingPathComponent("source.mov")
        try await makeVideo(at: source, seconds: seconds)
        let samples = (0...Int(seconds)).map { TrackSample(time: Double($0), box: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)) }
        return ExportRequest(source: source, output: out, start: 0, end: seconds, samples: samples, framing: FramingSettings(), quality: .native)
    }

    @Test func exportsAPlayableCrop() async throws {
        try Data("old".utf8).write(to: out)
        try await Renderer.export(try await request(seconds: 1)) { _ in }
        let info = try await VideoInfo.load(AVURLAsset(url: out))
        #expect(abs(info.duration - 1) < 0.15)
        #expect(abs(info.displaySize.width / info.displaySize.height - 16.0 / 9) < 0.03)
    }

    @Test func cancellingARealExportKeepsTheOldFile() async throws {
        try Data("old".utf8).write(to: out)
        let r = try await request(seconds: 20)
        let task = Task { try await Renderer.export(r) { _ in } }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(try Data(contentsOf: out) == Data("old".utf8))
        #expect(try files == ["climb.mov", "source.mov"])
    }

    @Test func readsTheKeyframesOfAVideo() async throws {
        let source = folder.url.appendingPathComponent("source.mov")
        try await makeVideo(at: source, seconds: 3)
        let reader = try await KeyframeReader(asset: AVURLAsset(url: source), start: 0, end: 3, spacing: 1, outputSize: CGSize(width: 90, height: 160))
        #expect(reader.keyframes.count >= 3)
        let picture = try reader.makeDecoder().decode(reader.keyframes[0])
        #expect(CVPixelBufferGetWidth(picture) == 90)
    }
}
