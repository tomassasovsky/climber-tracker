import CoreGraphics
import Foundation
import Testing
@testable import ClimberCore

@Suite struct FramingTests {
    static let info = VideoInfo(naturalSize: CGSize(width: 2160, height: 3840), displaySize: CGSize(width: 2160, height: 3840),
                                orientation: .up, fps: 30, duration: 60)
    /// A climb from the bottom edge to the top edge, with a gap.
    static let samples = (0...60).map { t in
        TrackSample(time: Double(t), box: (20..<24).contains(t) ? nil : CGRect(x: 0.45, y: 0.9 * Double(t) / 60, width: 0.1, height: 0.1))
    }

    @Test(arguments: OutputAspect.allCases, [false, true])
    func theCropStaysInsideThePictureAndKeepsItsShape(aspect: OutputAspect, autoZoom: Bool) {
        var settings = FramingSettings()
        settings.aspect = aspect; settings.autoZoom = autoZoom
        let path = CropPath(samples: Self.samples, info: Self.info, settings: settings)
        let frame = CGRect(origin: .zero, size: Self.info.displaySize).insetBy(dx: -0.5, dy: -0.5)
        for t in stride(from: 0.0, through: 60, by: 0.5) {
            let crop = path.crop(at: t)
            #expect(frame.contains(crop), "at \(t) s: \(crop)")
            #expect(abs(crop.width / crop.height - aspect.ratio) < 0.01, "at \(t) s: \(crop)")
        }
    }

    @Test func theClimberIsInTheCropWhereverTheyWereSeen() {
        let path = CropPath(samples: Self.samples, info: Self.info, settings: FramingSettings())
        for s in Self.samples {
            guard let b = s.box else { continue }
            let centre = CGPoint(x: b.midX * 2160, y: b.midY * 3840)
            #expect(path.crop(at: s.time).contains(centre), "at \(s.time) s")
        }
    }

    @Test func slowPartsMapBackToTheSource() {
        let map = TimeMap(start: 10, end: 20, slow: [SlowSegment(start: 12, end: 14)], slowdown: 2.5)
        #expect(abs(map.duration - 13) < 1e-9) // 8 s as filmed and 2 s stretched to 5
        for (out, source) in [(0.0, 10.0), (2, 12), (4.5, 13), (7, 14), (13, 20)] { #expect(abs(map.source(at: out) - source) < 1e-9) }
    }

    @Test func framingSavedByAnOlderVersionKeepsDefaultsForNewSettings() throws {
        let old = try JSONDecoder().decode(FramingSettings.self, from: Data(#"{"aspect":"1:1","zoom":2}"#.utf8))
        #expect(old.aspect == .square)
        #expect(old.zoom == 2)
        #expect(old.climberSize == FramingSettings().climberSize)
    }
}
