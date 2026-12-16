import Foundation
import Testing
@testable import ClimberCore

/// The parallel analysis must never report a failure as a finished, empty result.
@Suite struct ParallelTests {
    @Test func everyJobGetsItsOwnResult() async throws {
        let box = try await ClimberTracker.inParallel(50, workers: 4) { _ in { i in [person(x: Double(i) / 50, feet: 0.1, clothes: 1)] } }
        for i in 0..<50 {
            let x = try #require(box.results[i]?.first?.box.midX)
            #expect(abs(x - Double(i) / 50) < 1e-9)
        }
    }

    @Test func failsWhenNoDecoderStarts() async {
        await #expect(throws: TestError.self) {
            try await ClimberTracker.inParallel(10, workers: 4) { _ in throw TestError() }
        }
    }

    @Test func theOtherWorkersTakeOverFromOneThatDoesNotStart() async throws {
        let box = try await ClimberTracker.inParallel(20, workers: 4) { w in
            if w == 0 { throw TestError() }
            return { _ in [] }
        }
        #expect(box.results.allSatisfy { $0 != nil })
    }

    @Test func failsWhenAFrameCannotBeAnalysed() async {
        await #expect(throws: TestError.self) {
            try await ClimberTracker.inParallel(20, workers: 4) { _ in { i in if i == 7 { throw TestError() }; return [] } }
        }
    }

    @Test func stoppingKeepsWhatIsDone() async throws {
        let (started, go) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await ClimberTracker.inParallel(10_000, workers: 2) { _ in { _ in go.yield(); usleep(1000); return [] } }
        }
        for await _ in started { break }
        task.cancel()
        let box = try await task.value
        #expect(box.isCancelled)
        #expect(box.results.contains { $0 != nil })
        #expect(box.results.contains { $0 == nil })
    }
}
