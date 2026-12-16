import CoreGraphics
import Testing
@testable import ClimberCore

/// Made-up climbs, one frame per second, in a vertical 9:16 picture.
@Suite struct IdentityTrackerTests {
    static let aspect: CGFloat = 9.0 / 16
    static let red = 0, blue = 7, green = 4

    func follow(_ frames: [IdentityTracker.Frame], _ pins: [IdentityTracker.Pin], next: Bool = false) -> [TrackSample] {
        var settings = IdentityTracker.Settings()
        settings.followNextClimber = next
        return IdentityTracker.solve(frames: frames, pins: pins, aspect: Self.aspect, settings: settings).samples
    }
    func climber(_ t: Int, x: Double = 0.5) -> PersonDetection { person(x: x, feet: 0.1 + 0.015 * Double(t), clothes: Self.red) }
    func belayer(x: Double = 0.6) -> PersonDetection { person(x: x, feet: 0.05, clothes: Self.blue) }
    func pin(_ t: Int, _ p: PersonDetection) -> IdentityTracker.Pin { .init(time: Double(t), box: p.box) }

    @Test func followsTheClimberAndNotTheBelayer() {
        let frames = (0..<40).map { IdentityTracker.Frame(time: Double($0), people: [belayer(), climber($0)]) }
        let samples = follow(frames, [pin(0, climber(0))])
        for (t, s) in samples.enumerated() { #expect(s.box == climber(t).box, "at \(t) s") }
    }

    @Test func doesNotTakeTheBelayerWhileTheClimberIsMissed() {
        let missed = 15..<22
        let frames = (0..<40).map { IdentityTracker.Frame(time: Double($0), people: missed.contains($0) ? [belayer()] : [belayer(), climber($0)]) }
        let samples = follow(frames, [pin(0, climber(0))])
        for (t, s) in samples.enumerated() { #expect(s.box == (missed.contains(t) ? nil : climber(t).box), "at \(t) s") }
    }

    @Test func staysWithTheClimberWhenTheBelayerComesToTheWall() {
        // The belayer walks under the climber and stands there.
        let frames = (0..<40).map { t in
            IdentityTracker.Frame(time: Double(t), people: [climber(t), belayer(x: max(0.5, 0.9 - 0.02 * Double(t)))])
        }
        let samples = follow(frames, [pin(0, climber(0))])
        for (t, s) in samples.enumerated() { #expect(s.box == climber(t).box, "at \(t) s") }
    }

    @Test func aClimberWhoDisappearsHighUpDoesNotBecomeSomebodyOnTheGround() {
        // Same clothes, five body heights further down, two seconds later: slow enough for a fall, but a rope stops that.
        let ground = person(x: 0.5, feet: 0.29, clothes: Self.red)
        let high = (0..<20).map { person(x: 0.5, feet: 0.6 + 0.01 * Double($0), clothes: Self.red) }
        let frames = (0..<24).map { IdentityTracker.Frame(time: Double($0), people: $0 < 20 ? [high[$0]] : $0 == 20 ? [] : [ground]) }
        let tracks = IdentityTracker.assignments(frames: frames, aspect: Self.aspect)
        #expect(tracks.first { $0.time == 19 }?.track != tracks.first { $0.time == 21 }?.track)
    }

    @Test func followsAShortFall() {
        let feet = (0..<20).map { $0 < 12 ? 0.3 + 0.02 * Double($0) : 0.32 } // falls two body heights at 12 s
        let frames = feet.enumerated().map { IdentityTracker.Frame(time: Double($0), people: [person(x: 0.5, feet: $1, clothes: Self.red), belayer()]) }
        let samples = follow(frames, [.init(time: 0, box: frames[0].people[0].box)])
        for (t, s) in samples.enumerated() { #expect(s.box == frames[t].people[0].box, "at \(t) s") }
    }

    @Test func aSecondLookFillsAGapButNeverBecomesAPersonOfItsOwn() {
        let frames = (0..<30).map { t -> IdentityTracker.Frame in
            var p = climber(t)
            if t == 10 || t == 11 { p.secondLook = true }
            return .init(time: Double(t), people: [p])
        }
        #expect(follow(frames, [pin(0, climber(0))]).allSatisfy { $0.box != nil })
        #expect(!IdentityTracker.assignments(frames: frames, aspect: Self.aspect).contains { $0.detection.secondLook == true })
    }

    @Test func aCorrectionChangesWhoIsFollowed() {
        let other = { (t: Int) in self.climber(t, x: 0.2) }
        let frames = (0..<40).map { t -> IdentityTracker.Frame in
            var p = other(t); p.signature = clothes(Self.green)
            return .init(time: Double(t), people: [climber(t), p])
        }
        let samples = follow(frames, [pin(0, climber(0)), pin(30, other(30))])
        #expect(samples[5].box == climber(5).box)
        #expect(samples[30].box == other(30).box)
        #expect(samples[39].box == other(39).box)
    }

    @Test func movesOnToTheNextClimberOnlyWhenAsked() {
        // A second climber starts after the first one is gone.
        let second = { (t: Int) in person(x: 0.3, feet: 0.25 + 0.015 * Double(t - 45), clothes: Self.green) }
        let frames = (0..<80).map { t in
            IdentityTracker.Frame(time: Double(t), people: [belayer()] + (t < 35 ? [climber(t)] : t >= 45 ? [second(t)] : []))
        }
        #expect(follow(frames, [pin(0, climber(0))])[70].box == nil)
        #expect(follow(frames, [pin(0, climber(0))], next: true)[70].box == second(70).box)
    }

    @Test func nothingToFollowGivesNoSamples() {
        #expect(follow([], []).isEmpty)
        #expect(follow([.init(time: 0, people: [])], []).map(\.box) == [nil])
    }
}
