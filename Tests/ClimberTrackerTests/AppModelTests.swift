import AVFoundation
import ClimberCore
import Foundation
import Testing
@testable import ClimberTracker

@MainActor
@Suite struct AppModelTests {
    func samples(_ seen: [Bool]) -> [TrackSample] {
        seen.enumerated().map { TrackSample(time: Double($0), box: $1 ? CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1) : nil) }
    }

    @Test func neverClaimsSuccessWithoutASighting() {
        for s in [samples([]), samples([false, false, false])] {
            #expect(AppModel.summary(of: AppModel.coverage(of: s)).hasPrefix("The climber was not found."))
        }
    }

    @Test func saysHowOftenTheClimberWasLost() {
        let seen = samples([true, true, true, true])
        #expect(AppModel.summary(of: AppModel.coverage(of: seen)).contains("without losing them"))
        let lost = samples([true, true, true, false, false, false, false, true, true])
        #expect(AppModel.summary(of: AppModel.coverage(of: lost)).contains("lost them in 1 place,"))
    }

    @Test func aFailedExportInTheQueueKeepsTheOldFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QueueTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appendingPathComponent("old.mov")
        try Data("old".utf8).write(to: out)
        let queue = ExportQueue()
        queue.add(ExportRequest(source: folder.appendingPathComponent("missing.mov"), output: out, start: 0, end: 1, samples: [],
                                framing: FramingSettings(), quality: .native))
        queue.start()
        while queue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        guard case .failed = queue.items.first?.state else { Issue.record("state: \(String(describing: queue.items.first?.state))"); return }
        #expect(try Data(contentsOf: out) == Data("old".utf8))
    }
}
