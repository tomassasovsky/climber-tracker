import CoreGraphics
import Foundation

/// Follows one person through the clip by identity, not by position.
///
/// 1. Tracklets: everyone is tracked from frame to frame with strict motion and size limits and short coasting,
///    so a tracklet is almost always one person.
/// 2. Identities: tracklets are joined across misses by solving one assignment problem for everyone at once
///    (each tracklet end goes to at most one later start). Two people seen at the same moment can never be
///    joined, and every person keeps their own identity, so a climber on the next route or a belayer cannot
///    inherit the selected climber just because the climber was missed for a while.
///    A join needs plausible motion for the gap (little sideways, slow up, fast down when lowered), a similar
///    size and similar clothing colours (median over several detections).
/// 3. The target is the identity of the selected person. Where they are not detected, there is no sample;
///    the crop path holds or glides between the moments they are seen.
public enum IdentityTracker {
    /// "The person to follow is in this box at this time": the first selection, or a later correction.
    public struct Pin: Sendable, Codable, Equatable {
        public var time: Double
        public var box: CGRect
        public init(time: Double, box: CGRect) { self.time = time; self.box = box }
    }

    /// One climb by one person: from leaving the ground to coming back (or leaving the picture).
    public struct Attempt: Sendable, Codable, Identifiable {
        public var id = UUID()
        public var start: Double
        public var end: Double
        public var samples: [TrackSample]
    }

    public struct Frame: Sendable, Codable {
        public var time: Double
        public var people: [PersonDetection]
        public init(time: Double, people: [PersonDetection]) {
            self.time = time
            self.people = people
        }
    }

    public struct Settings: Sendable {
        /// After the selected person's last appearance, move on to the next person on the wall.
        public var followNextClimber = false
        public var minScore: Float = 0.3
        /// How long a tracklet may go undetected and still continue.
        public var coast = 2.2
        /// Longest gap a join may bridge.
        public var maxGap = 40.0
        /// Cost of a tracklet ending or starting without a join (a join must cost less than both together).
        public var endCost = 1.5
        /// Median colour distance above which two tracklets are different people.
        public var maxColour: Float = 0.42
        public init() {}
    }

    public struct Diagnostics: Sendable {
        public var tracklets: Int
        public var people: Int
        /// Frames in which the followed person was detected.
        public var seen: Int
        /// Time spans of the followed tracklets, in order.
        public var segments: [(start: Double, end: Double)]
        public var ground: GroundModel
    }

    struct Det { var f: Int; var i: Int }

    /// Everyone in the clip, told apart.
    struct Solution {
        var frames: [Frame]
        var tracks: [[Det]]
        var identities: [[Int]]   // track indices in time order
        var ground: GroundModel
        func person(_ d: Det) -> PersonDetection { frames[d.f].people[d.i] }
        func time(_ d: Det) -> Double { frames[d.f].time }
        func detections(_ id: Int) -> [Det] { identities[id].flatMap { tracks[$0] } }
        func sample(_ d: Det) -> TrackSample {
            let p = person(d)
            return TrackSample(time: time(d), box: p.box, anchor: IdentityTracker.anchor(p), keypoints: p.keypoints)
        }
    }

    static func anchor(_ p: PersonDetection) -> CGPoint { p.torso ?? CGPoint(x: p.box.midX, y: p.box.midY + p.box.height * 0.1) }

    /// How far pins may be from the analysed frame they are matched to.
    static let pinReach = 1.5
    static func pinScore(_ box: CGRect, _ t: Double, _ pin: Pin) -> Double {
        PathSolver.matchScore(box, pin.box) - 0.1 * abs(t - pin.time)
    }

    public static func solve(frames: [Frame], initialBox: CGRect, aspect: CGFloat,
                             settings: Settings = Settings()) -> (samples: [TrackSample], diagnostics: Diagnostics) {
        solve(frames: frames, pins: frames.first.map { [Pin(time: $0.time, box: initialBox)] } ?? [], aspect: aspect, settings: settings)
    }

    /// Follows the pinned person. With several pins on different identities, the track changes from one to the
    /// other where the two come closest between the pins, because that is where a mix-up can have happened.
    public static func solve(frames rawFrames: [Frame], pins rawPins: [Pin], aspect: CGFloat,
                             settings: Settings = Settings()) -> (samples: [TrackSample], diagnostics: Diagnostics) {
        let pins = rawPins.sorted { $0.time < $1.time }
        var input = rawFrames
        // A pin where the detector saw nobody becomes a detection of its own.
        for pin in pins {
            let near = input.indices.filter { abs(input[$0].time - pin.time) <= pinReach }
            guard let closest = near.min(by: { abs(input[$0].time - pin.time) < abs(input[$1].time - pin.time) }) else { continue }
            let known = near.contains { f in
                input[f].people.contains { $0.score >= settings.minScore && $0.secondLook != true && pinScore($0.box, input[f].time, pin) > 0.2 }
            }
            if !known {
                input[closest].people.append(PersonDetection(box: pin.box, score: 1, keypoints: Array(repeating: .zero, count: 17)))
            }
        }
        let s = identify(frames: input, aspect: aspect, settings: settings)
        var ident = [Int](repeating: -1, count: s.tracks.count)
        for (id, chain) in s.identities.enumerated() { for t in chain { ident[t] = id } }

        var targets: [(time: Double, id: Int)] = []
        for pin in pins {
            var best: (score: Double, track: Int)?
            for (t, tr) in s.tracks.enumerated() {
                for d in tr where abs(s.time(d) - pin.time) <= pinReach {
                    let score = pinScore(s.person(d).box, s.time(d), pin)
                    if score > 0.05, best == nil || score > best!.score { best = (score, t) }
                }
            }
            if let best { targets.append((pin.time, ident[best.track])) }
        }

        // Which identity is followed from when to when.
        var parts: [(id: Int, from: Double, to: Double)] = []
        for target in targets {
            guard let last = parts.last else { parts.append((target.id, -.infinity, .infinity)); continue }
            if last.id == target.id { continue }
            let prevPin = targets.last { $0.time < target.time }?.time ?? -.infinity
            let cut = handover(s, from: last.id, to: target.id, after: max(prevPin, last.from), before: target.time, aspect: Double(aspect))
            parts[parts.count - 1].to = cut
            parts.append((target.id, cut, .infinity))
        }
        if settings.followNextClimber {
            var used = Set(parts.map(\.id))
            while let last = parts.last, let lastT = s.detections(last.id).last.map({ s.time($0) }) {
                // Next: the person on the wall who is there soonest after the current one is gone.
                var next: (t: Double, id: Int)?
                for id in s.identities.indices where !used.contains(id) {
                    if let d = s.detections(id).first(where: { s.time($0) > lastT && !s.ground.isStanding(s.person($0)) }),
                       next == nil || s.time(d) < next!.t { next = (s.time(d), id) }
                }
                guard let next else { break }
                used.insert(next.id)
                parts[parts.count - 1].to = lastT
                parts.append((next.id, lastT, .infinity))
            }
        }

        var pick = [Int: Det]()
        var segments: [(start: Double, end: Double)] = []
        for part in parts {
            for t in s.identities[part.id] {
                let ds = s.tracks[t].filter { s.time($0) > part.from && s.time($0) <= part.to }
                guard let a = ds.first, let b = ds.last else { continue }
                for d in ds { pick[d.f] = d }
                segments.append((s.time(a), s.time(b)))
            }
        }
        let filled = fillGaps(s, pick: pick, frames: input, aspect: Double(aspect))
        let samples = s.frames.enumerated().map { f, frame -> TrackSample in
            if let d = pick[f] { return s.sample(d) }
            if let p = filled[f] { return TrackSample(time: frame.time, box: p.box, anchor: anchor(p), keypoints: p.keypoints) }
            return TrackSample(time: frame.time, box: nil)
        }
        return (samples, Diagnostics(tracklets: s.tracks.count, people: s.identities.count, seen: pick.count + filled.count, segments: segments, ground: s.ground))
    }

    /// Where the followed person was missed between two sightings, uses what the zoomed second look found there,
    /// if its position, size and colours fit the sightings on both sides.
    static func fillGaps(_ s: Solution, pick: [Int: Det], frames: [Frame], aspect: Double) -> [Int: PersonDetection] {
        var filled = [Int: PersonDetection]()
        let known = pick.keys.sorted()
        for (n, (a, b)) in zip(known, known.dropFirst()).enumerated() where b - a > 1 && frames[b].time - frames[a].time <= 30 {
            let around = known[max(0, n - 4)...min(known.count - 1, n + 5)].map { s.person(pick[$0]!) }
            let size = around.map { Double($0.box.height) }.sorted()[around.count / 2]
            let end = s.person(pick[b]!), others = { (f: Int) in s.frames[f].people }
            var last = s.person(pick[a]!), lastTime = frames[a].time
            func fits(_ p: PersonDetection, _ q: PersonDetection, _ dt: Double) -> Double {
                let u = anchor(p), v = anchor(q), h = max(size, Double(p.box.height), 0.02)
                return hypot(Double(u.x - v.x) * aspect, Double(u.y - v.y)) / h / (0.7 + 0.5 * min(dt, 4))
            }
            for f in (a + 1)..<b {
                var best: (cost: Double, p: PersonDetection)?
                for p in frames[f].people where p.secondLook == true && p.score >= 0.3 {
                    let h = Double(p.box.height) / max(size, 1e-3)
                    guard h > 0.45, h < 1.8 else { continue }
                    let before = fits(p, last, frames[f].time - lastTime), after = fits(p, end, frames[b].time - frames[f].time)
                    let colours = around.map { p.colourDistance(to: $0.signature) }.sorted()
                    let colour = Double(colours[colours.count / 2])
                    // Bending over or hanging sideways shows other colours (shorts instead of shirt). Right where the
                    // climber should be, with nobody else close, the position is the better evidence.
                    let alone = !others(f).contains {
                        hypot(Double($0.box.midX - p.box.midX) * aspect, Double($0.box.midY - p.box.midY)) < 1.5 * max(size, Double($0.box.height))
                    }
                    let limit = alone && before + after < 0.6 ? 0.75 : 0.5
                    guard before < 1, after < 1, colour < limit else { continue }
                    // Mostly the same box as somebody the first pass saw: that is the other person.
                    guard !others(f).contains(where: { PathSolver.matchScore($0.box, p.box) > 0.55 }) else { continue }
                    let cost = before + after + 2 * colour
                    if best == nil || cost < best!.cost { best = (cost, p) }
                }
                if let best { filled[f] = best.p; last = best.p; lastTime = frames[f].time }
            }
        }
        return filled
    }

    /// The moment to change from one identity to another between two pins.
    static func handover(_ s: Solution, from a: Int, to b: Int, after t0: Double, before t1: Double, aspect: Double) -> Double {
        // The corrected frame itself already belongs to the second person.
        let corrected = s.detections(b).map { s.time($0) }.min { abs($0 - t1) < abs($1 - t1) } ?? t1
        let da = s.detections(a).filter { s.time($0) >= t0 && s.time($0) < corrected }
        let db = s.detections(b).filter { s.time($0) > t0 && s.time($0) <= corrected }
        var best: (cost: Double, cut: Double)?
        var j = 0
        for x in da {
            while j < db.count, s.time(db[j]) <= s.time(x) { j += 1 }
            guard j < db.count else { break }
            let p = s.person(x), q = s.person(db[j]), dt = s.time(db[j]) - s.time(x)
            let h = Double(max(p.box.height, q.box.height, 0.02))
            let pa = anchor(p), qa = anchor(q)
            let d = hypot(Double(qa.x - pa.x) * aspect, Double(qa.y - pa.y)) / h / (1 + 0.3 * min(dt, 3))
            // Prefer a meeting shortly before the correction: that is what the user was looking at.
            let cost = d + 0.02 * dt + 0.01 * (t1 - s.time(x))
            if d < 1.5, best == nil || cost < best!.cost { best = (cost, s.time(x)) }
        }
        if let best { return best.cut }
        // Never close: stay with the first person until just before the second pin.
        let lastA = da.last { s.time($0) < t1 - 0.001 }.map { s.time($0) } ?? t0
        let firstB = db.first { abs(s.time($0) - t1) <= pinReach }.map { s.time($0) } ?? t1
        return min(lastA, firstB - 0.001)
    }

    /// Every detection with the track and person it was given to, for checking the solver.
    public static func assignments(frames: [Frame], aspect: CGFloat, settings: Settings = Settings())
        -> [(time: Double, track: Int, person: Int, detection: PersonDetection)] {
        let s = identify(frames: frames, aspect: aspect, settings: settings)
        return s.identities.enumerated().flatMap { id, chain in
            chain.flatMap { t in s.tracks[t].map { (s.time($0), t, id, s.person($0)) } }
        }.sorted { $0.time < $1.time }
    }

    /// Every climb in the analysed frames, by anyone, in time order.
    public static func attempts(frames: [Frame], aspect: CGFloat, settings: Settings = Settings()) -> [Attempt] {
        let s = identify(frames: frames, aspect: aspect, settings: settings)
        var found: [Attempt] = []
        for id in s.identities.indices {
            let ds = s.detections(id)
            guard ds.count >= 5 else { continue }
            let up = ds.map { !s.ground.isStanding(s.person($0)) }
            // Majority over five detections, so one odd box does not split a climb.
            let smooth = up.indices.map { i -> Bool in
                let w = up[max(0, i - 2)...min(up.count - 1, i + 2)]
                return w.filter { $0 }.count * 2 > w.count
            }
            var runs: [(Int, Int)] = []
            for i in ds.indices where smooth[i] {
                if let r = runs.last, i == r.1 + 1 || s.time(ds[i]) - s.time(ds[r.1]) < 5 { runs[runs.count - 1].1 = i }
                else { runs.append((i, i)) }
            }
            for (first, last) in runs {
                // A few detections long after (or before) the rest are not part of the climb.
                var a = first, b = last
                while let k = (max(a + 1, b - 4)...max(a + 1, b)).last(where: { $0 <= b && s.time(ds[$0]) - s.time(ds[$0 - 1]) > 15 }) { b = k - 1 }
                while let k = (a + 1...max(a + 1, min(b, a + 5))).first(where: { $0 <= b && s.time(ds[$0]) - s.time(ds[$0 - 1]) > 15 }) { a = k }
                guard b > a else { continue }
                let start = s.time(ds[a]), end = s.time(ds[b])
                let boxes = ds[a...b].map { s.person($0).box }
                let h = Double(boxes.map(\.height).sorted()[boxes.count / 2])
                let feet = boxes.map { Double($0.minY) }.sorted()
                let top = feet[feet.count * 9 / 10], low = feet[0]
                // Someone standing far back can look "off the ground"; a climber also moves up or down the wall.
                // Feet above the horizon cannot be on the ground at all.
                let high = s.ground.fitted && feet[feet.count / 2] > s.ground.horizon + 0.5 * h
                guard end - start >= 10, high || top - low > 1.2 * h else { continue }
                // The person's own track, with a little of the ground on both sides.
                let own = ds.filter { s.time($0) >= start - 3 && s.time($0) <= end + 3 }
                found.append(Attempt(start: start, end: end, samples: own.map(s.sample)))
            }
        }
        return found.sorted { $0.start < $1.start }
    }

    /// Tells everyone in the clip apart (steps 1 and 2 above).
    static func identify(frames rawFrames: [Frame], aspect: CGFloat, settings: Settings) -> Solution {
        // The detector sometimes adds a second, partial box inside a person's box. Two boxes at once would read as
        // two people and split the climber's identity, so a box mostly inside a higher-scoring one is dropped.
        func containedShare(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let i = a.intersection(b)
            guard !i.isNull else { return 0 }
            return i.width * i.height / max(min(a.width * a.height, b.width * b.height), 1e-9)
        }
        // Two complete bodies (shoulders and hips all visible) in different places are two people, however much
        // their boxes overlap: one climber right below another, for example.
        func twoBodies(_ a: PersonDetection, _ b: PersonDetection) -> Bool {
            func whole(_ p: PersonDetection) -> Bool { [5, 6, 11, 12].allSatisfy { p.keypoints.count > $0 && p.keypoints[$0].z > 0.5 } }
            guard whole(a), whole(b), let ta = a.torso, let tb = b.torso else { return false }
            return hypot((ta.x - tb.x) * aspect, ta.y - tb.y) > 0.35 * min(a.box.height, b.box.height)
        }
        var frames = rawFrames.map { frame -> Frame in
            var keep: [PersonDetection] = []
            for p in frame.people.filter({ $0.score >= settings.minScore && $0.secondLook != true }).sorted(by: { $0.score > $1.score })
            where keep.allSatisfy({ containedShare(p.box, $0.box) < 0.7 || twoBodies(p, $0) }) {
                keep.append(p)
            }
            return Frame(time: frame.time, people: keep)
        }
        let asp = Double(aspect)
        func person(_ d: Det) -> PersonDetection { frames[d.f].people[d.i] }
        func time(_ d: Det) -> Double { frames[d.f].time }

        /// Body size in the picture: the longer side of the box, so someone hanging sideways keeps their size.
        func span(_ p: PersonDetection) -> Double { max(Double(p.box.height), Double(p.box.width) * asp) }
        struct Pose { var x: Double; var y: Double; var h: Double; var usual = 0.0 }
        func pose(_ p: PersonDetection) -> Pose { let a = anchor(p); return Pose(x: Double(a.x), y: Double(a.y), h: span(p)) }
        /// Normalised distance between two poses dt seconds apart; 1 is the edge of plausible.
        /// `fall` widens only the downward limit (a fall drops a climber several body heights in a second).
        func motion(_ a: Pose, _ b: Pose, _ dt: Double, fall: Double = 1) -> Double {
            let h = max(a.h, b.h, 0.02)
            let dx = (b.x - a.x) * asp / h, dy = (b.y - a.y) / h
            let lx = 0.4 + min(0.25 * dt, 0.8)                               // sideways: little, and it saturates
            let ly = 0.4 + (dy > 0 ? min(0.35 * dt, 2.0) : 1.2 * dt * fall)  // up: slow; down (lowering, falls): fast
            return hypot(dx / lx, dy / ly)
        }
        func sizeOK(_ a: Pose, _ b: Pose, _ dt: Double) -> Bool {
            // Largest and median box: one box around two people must not make the size look wrong.
            let lim = 1.45 + 0.05 * min(dt, 10)
            return [b.h / max(a.h, 1e-3), b.usual / max(a.usual, 1e-3)].contains { $0 > 1 / lim && $0 < lim }
        }

        // 1. Tracklets. A strict pass, then a relaxed one for what is left: there a track may drop much
        //    further (a fall) and its box may shrink a lot (a partial detection), but never grow or move
        //    further sideways, so a track cannot run from a climber down onto a bigger person on the ground.
        //    Everyone in a frame is matched together, so a track cannot take the detection that another track
        //    needs just because that pair happened to be the cheapest one.
        var tracks: [[Det]] = []
        var looks: [[Float]] = []   // running average of each track's clothing colours
        var active: [Int] = []
        var contested = Set<Int>()   // detections that two people's tracks both fit, right after both were seen
        func blend(_ a: [Float], _ b: [Float]) -> [Float] {
            guard a.count == b.count else { return b.isEmpty ? a : b }
            return zip(a, b).map { 0.85 * $0 + 0.15 * $1 }
        }
        for (f, frame) in frames.enumerated() {
            var usedT = Set<Int>(), usedD = Set<Int>()
            let people = frame.people.count, size = active.count + people
            if people > 0, !active.isEmpty {
                let unmatched = 1.0
                var cost = [[Double]](repeating: [Double](repeating: 1e6, count: size), count: size)
                for (row, t) in active.enumerated() {
                    cost[row][people + row] = unmatched
                    let last = person(tracks[t].last!), dt = frame.time - time(tracks[t].last!)
                    var pl = pose(last)
                    // Size: the largest recent box. Partial boxes (arms up, legs hidden) are only ever smaller.
                    pl.h = tracks[t].suffix(5).map { span(person($0)) }.max()!
                    for (j, p) in frame.people.enumerated() {
                        let pp = pose(p), r = pp.h / max(pl.h, 1e-3), lim = 1.45 + 0.05 * dt
                        for (fall, shrink, extra) in [(1.0, 1.0, 0.0), (2.5, 1.6, 0.3)] {
                            let m = motion(pl, pp, dt, fall: fall)
                            guard m < 1, r > 1 / (lim * shrink), r < lim else { continue }
                            let colour = Double(last.colourDistance(to: p.signature) + p.colourDistance(to: looks[t])) / 2
                            // A missed climber must not "fall" onto somebody standing below in other clothes.
                            let moved = hypot((pp.x - pl.x) * asp, pp.y - pl.y) / max(pl.h, pp.h, 0.02)
                            if moved > 0.8, colour > 0.5 { continue }
                            // A rope stops a fall after a few body heights. Further down is somebody else, or the
                            // climber after a long descent, which the join step decides with more evidence.
                            if (pl.y - pp.y) / max(pl.h, pp.h, 0.02) > 3.5 { continue }
                            cost[row][j] = min(cost[row][j], m + colour + extra)
                        }
                    }
                }
                for j in 0..<people {
                    cost[active.count + j][j] = unmatched
                    for row in active.indices { cost[active.count + j][people + row] = 0 }
                }
                let match = hungarian(cost)
                for (row, t) in active.enumerated() where match[row] < people && cost[row][match[row]] < 1e5 {
                    let j = match[row]
                    if tracks[t].count >= 5, active.enumerated().contains(where: { other, u in
                        // u fits this box too and got nothing, although it was seen next to t a moment ago.
                        u != t && match[other] >= people && cost[other][j] < unmatched && tracks[u].count >= 3
                            && f - tracks[u].last!.f <= 2 && f - tracks[t].last!.f <= 2
                    }) { contested.insert(f * 1000 + j) }
                    usedT.insert(t); usedD.insert(j); tracks[t].append(Det(f: f, i: j))
                    looks[t] = blend(looks[t], frame.people[j].signature)
                }
            }
            // The detector sometimes returns one person as two partial boxes (upper and lower body).
            // A leftover box that lines up with a tracked person and fits inside that person's usual
            // height is part of them: grow their box to cover both instead of starting a second person.
            for j in frame.people.indices where !usedD.contains(j) {
                let b = frame.people[j].box
                for t in usedT where tracks[t].count > 1 {
                    let qi = tracks[t].last!.i, q = frames[f].people[qi].box
                    let ref = tracks[t].dropLast().suffix(5).map { person($0).box.height }.max()!
                    let overlapX = min(b.maxX, q.maxX) - max(b.minX, q.minX)
                    let union = b.union(q)
                    if overlapX >= 0.5 * min(b.width, q.width), union.height <= 1.25 * ref, b.height < 0.8 * ref,
                       !twoBodies(frame.people[j], frames[f].people[qi]) {
                        frames[f].people[qi].box = union
                        usedD.insert(j)
                        break
                    }
                }
            }
            for j in frame.people.indices where !usedD.contains(j) {
                tracks.append([Det(f: f, i: j)]); looks.append(frame.people[j].signature); active.append(tracks.count - 1)
            }
            active.removeAll { frame.time - time(tracks[$0].last!) > settings.coast }
        }
        // Where two people pass close to each other a track can change from one to the other. If a track's colours
        // before and after such a moment differ, it is cut there, and the join step decides who is who.
        func colourStep(_ t: [Det], _ k: Int) -> (between: Float, within: Float) {
            let a = t[max(0, k - 8)..<k], b = t[k..<min(t.count, k + 8)]
            func med(_ v: [Float]) -> Float { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
            func spread(_ x: ArraySlice<Det>) -> Float {
                med(x.flatMap { p in x.filter { $0.f > p.f }.map { person(p).colourDistance(to: person($0).signature) } })
            }
            return (med(a.flatMap { p in b.map { person(p).colourDistance(to: person($0).signature) } }), max(spread(a), spread(b)))
        }
        func company(_ d: Det) -> Bool {
            let p = pose(person(d))
            return frames[d.f].people.indices.contains { j in
                guard j != d.i else { return false }
                let q = pose(frames[d.f].people[j]), h = max(p.h, q.h)
                return hypot((p.x - q.x) * asp, p.y - q.y) < 1.6 * h
            }
        }
        func key(_ d: Det) -> Int { d.f * 1000 + d.i }
        var cutAfter = [Int: Int]()   // last detection before a cut → first one after it
        for t in tracks.indices {
            var rest = tracks[t], pieces: [[Det]] = []
            // Two people became one box: whose it is shows only later, so the join step decides that too.
            while let k = rest.indices.last(where: { $0 >= 5 && rest.count - $0 >= 3 && contested.contains(key(rest[$0])) }) {
                cutAfter[key(rest[k - 1])] = key(rest[k])
                pieces.append(Array(rest[k...])); rest = Array(rest[..<k])
            }
            while true {
                var best: (gain: Float, k: Int)?
                if rest.count >= 10 {
                    for k in 5...(rest.count - 5) where rest[max(0, k - 4)..<min(rest.count, k + 4)].contains(where: company) {
                        let c = colourStep(rest, k)
                        if c.between > 0.36, c.between > c.within + 0.1, best == nil || c.between - c.within > best!.gain {
                            best = (c.between - c.within, k)
                        }
                    }
                }
                guard let best else { break }
                // Cut the later part first; the loop then looks at the earlier part again.
                cutAfter[key(rest[best.k - 1])] = key(rest[best.k])
                pieces.append(Array(rest[best.k...])); rest = Array(rest[..<best.k])
            }
            tracks[t] = rest
            tracks.append(contentsOf: pieces)
        }

        // Two tracks that take turns on one person (overlapping in time, never in the same frame, every step
        // between them plausible) are one person: merge them, or the join step would see two people at once.
        func interleaved(_ a: [Det], _ b: [Det]) -> Bool {
            let lo = max(a[0].f, b[0].f), hi = min(a.last!.f, b.last!.f)
            guard lo <= hi else { return false }
            let fa = Set(a.map(\.f))
            guard !b.contains(where: { fa.contains($0.f) }) else { return false }
            let seq = (a + b).sorted { $0.f < $1.f }
            for (x, y) in zip(seq, seq.dropFirst()) where x.f >= lo - 3 && x.f <= hi + 3 {
                let px = pose(person(x)), py = pose(person(y))
                if motion(px, py, time(y) - time(x), fall: 2.5) >= 1 { return false }
                let r = py.h / max(px.h, 1e-3)
                if r < 1 / 2.3 || r > 2.3 { return false }
            }
            return true
        }
        var merged = true
        while merged {
            merged = false
            for a in tracks.indices where !tracks[a].isEmpty {
                for b in (a + 1)..<tracks.count where !tracks[b].isEmpty && interleaved(tracks[a], tracks[b]) {
                    tracks[a] = (tracks[a] + tracks[b]).sorted { $0.f < $1.f }
                    tracks[b] = []
                    merged = true
                }
            }
        }
        tracks.removeAll { $0.isEmpty }
        let n = tracks.count
        guard n > 0 else { return Solution(frames: frames, tracks: [], identities: [], ground: GroundModel()) }

        // 2. Joins, solved for everyone at once.
        func endpoint(_ ds: ArraySlice<Det>) -> Pose {
            let ps = ds.map { pose(person($0)) }
            func med(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
            return Pose(x: med(ps.map(\.x)), y: med(ps.map(\.y)), h: ps.map(\.h).max()!, usual: med(ps.map(\.h)))
        }
        let ends = tracks.map { endpoint($0.suffix(5)) }, starts = tracks.map { endpoint($0.prefix(5)) }
        func joinCost(_ a: Int, _ b: Int) -> Double? {
            let dt = time(tracks[b][0]) - time(tracks[a].last!)
            guard dt > 0, dt <= settings.maxGap else { return nil }
            let m = motion(ends[a], starts[b], dt)
            let cut = cutAfter[key(tracks[a].last!)] == key(tracks[b][0])
            guard cut || (m < 1 && sizeOK(ends[a], starts[b], dt)) else { return nil }
            var ds: [Float] = []
            for x in tracks[a].suffix(6) { for y in tracks[b].prefix(6) { ds.append(person(x).colourDistance(to: person(y).signature)) } }
            ds.sort()
            let colour = ds[ds.count / 2]
            // The two sides of a cut go back together when nobody else fits better: light changes colours too.
            if cut { return min(m + 4 * Double(colour), 2 * settings.endCost - 0.2) }
            // A near-perfect match in position right after the gap allows a little more change of colour.
            let near: Float = dt < 8 && m < 0.5 ? 0.08 : 0
            guard colour <= settings.maxColour + near else { return nil }
            return m + 4 * Double(colour) + 0.02 * dt
        }
        let big = 1e9
        var cost = [[Double]](repeating: [Double](repeating: big, count: 2 * n), count: 2 * n)
        for a in 0..<n {
            cost[a][n + a] = settings.endCost
            cost[n + a][a] = settings.endCost
            for b in 0..<n { cost[n + a][n + b] = 0 }
        }
        for a in 0..<n {
            let ta = time(tracks[a].last!)
            for b in 0..<n where b != a {
                let tb = time(tracks[b][0])
                guard tb > ta, tb - ta <= settings.maxGap, let c = joinCost(a, b) else { continue }
                cost[a][b] = c
            }
        }
        let assignment = hungarian(cost)
        var succ = [Int: Int](), pred = [Int: Int]()
        for a in 0..<n where assignment[a] < n && cost[a][assignment[a]] < big {
            succ[a] = assignment[a]; pred[assignment[a]] = a
        }
        var identities: [[Int]] = []
        for t in 0..<n where pred[t] == nil {
            var chain: [Int] = [], k = t
            while true { chain.append(k); guard let s = succ[k] else { break }; k = s }
            identities.append(chain)
        }

        return Solution(frames: frames, tracks: tracks, identities: identities, ground: GroundModel.fit(frames.flatMap { $0.people }))
    }

    /// Minimum-cost assignment (Hungarian algorithm with potentials), O(n³). Returns column for each row.
    static func hungarian(_ c: [[Double]]) -> [Int] {
        let n = c.count
        guard n > 0 else { return [] }
        var u = [Double](repeating: 0, count: n + 1), v = u
        var p = [Int](repeating: 0, count: n + 1), way = p
        for i in 1...n {
            p[0] = i
            var j0 = 0
            var minv = [Double](repeating: .infinity, count: n + 1)
            var used = [Bool](repeating: false, count: n + 1)
            repeat {
                used[j0] = true
                let i0 = p[j0]
                var delta = Double.infinity, j1 = 0
                let row = c[i0 - 1]
                for j in 1...n where !used[j] {
                    let cur = row[j - 1] - u[i0] - v[j]
                    if cur < minv[j] { minv[j] = cur; way[j] = j0 }
                    if minv[j] < delta { delta = minv[j]; j1 = j }
                }
                for j in 0...n {
                    if used[j] { u[p[j]] += delta; v[j] -= delta } else { minv[j] -= delta }
                }
                j0 = j1
            } while p[j0] != 0
            repeat { let j1 = way[j0]; p[j0] = p[j1]; j0 = j1 } while j0 != 0
        }
        var result = [Int](repeating: 0, count: n)
        for j in 1...n where p[j] > 0 { result[p[j] - 1] = j - 1 }
        return result
    }
}

public enum PathSolver {
    /// Overlap of two boxes, with extra credit when one contains the other's centre.
    static func matchScore(_ a: CGRect, _ b: CGRect) -> Double {
        let centreInside = a.contains(CGPoint(x: b.midX, y: b.midY)) || b.contains(CGPoint(x: a.midX, y: a.midY))
        return Double(iou(a, b)) + (centreInside ? 0.15 : 0)
    }
}

/// Where people standing on the ground appear: feet height → expected body height in the picture.
public struct GroundModel: Sendable {
    /// Horizon (normalized y, bottom-left origin). Feet above it cannot be on the ground.
    public var horizon: Double = 0
    /// Picture height of a standing person per unit of distance below the horizon.
    public var k: Double = 0
    /// Fallback when no perspective fit is possible: feet below this are on the ground.
    public var flatGround: Double = 0
    public var fitted = false

    public init() {}

    public func isStanding(_ d: PersonDetection) -> Bool {
        let feet = Double(d.box.minY), h = Double(d.box.height)
        guard fitted else { return (feet - flatGround) / max(h, 0.02) < 0.5 }
        guard feet < horizon else { return false }
        let expected = k * (horizon - feet)
        return abs(h - expected) < 0.35 * expected || feet < flatGround + 0.02
    }

    /// Robust line fit of height against feet position over the lowest people in the clip.
    static func fit(_ people: [PersonDetection]) -> GroundModel {
        var model = GroundModel()
        // Feet below the picture's bottom edge are not visible, so those people say nothing about the ground.
        let pts = people.filter { $0.score > 0.6 && $0.box.height > 0.03 && $0.box.minY > 0.012 }
            .map { (y: Double($0.box.minY), h: Double($0.box.height)) }
        guard pts.count >= 20 else { return model }
        let sortedFeet = pts.map(\.y).sorted()
        model.flatGround = sortedFeet[pts.count / 20]
        // People standing on the ground are the lower part of the feet distribution.
        var sample = pts.filter { $0.y <= sortedFeet[pts.count * 2 / 5] }
        for _ in 0..<4 {
            guard sample.count >= 10 else { return model }
            // Least squares h = a + b·y.
            let n = Double(sample.count)
            let my = sample.map(\.y).reduce(0, +) / n, mh = sample.map(\.h).reduce(0, +) / n
            let sxy = sample.map { ($0.y - my) * ($0.h - mh) }.reduce(0, +)
            let sxx = sample.map { ($0.y - my) * ($0.y - my) }.reduce(0, +)
            guard sxx > 1e-6 else { return model }
            let b = sxy / sxx, a = mh - b * my
            guard b < 0 else { return model } // further away must look smaller
            model.k = -b
            model.horizon = a / -b
            model.fitted = true
            // Drop the worst outliers (climbers low on the wall, partial boxes) and refit.
            sample = sample.filter { abs($0.h - (a + b * $0.y)) < 0.3 * max(a + b * $0.y, 0.02) }
        }
        return model
    }
}
