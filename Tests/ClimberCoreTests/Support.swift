import AVFoundation
import Foundation
@testable import ClimberCore

struct TestError: Error, Equatable {}

/// A new empty folder, deleted when the test is over.
final class TemporaryFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("ClimberTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Clothing colours for made-up people: everything in one of the 16 histogram bins.
func clothes(_ bin: Int) -> [Float] { (0..<16).map { $0 == bin ? 1 : 0 } }

/// A made-up detection with a plausible body: `x` is the centre, `feet` the bottom of the box.
func person(x: Double, feet: Double, height: Double = 0.1, clothes bin: Int, score: Float = 0.9) -> PersonDetection {
    let box = CGRect(x: x - 0.04, y: feet, width: 0.08, height: height)
    func joint(_ dx: Double, _ up: Double) -> SIMD3<Float> { SIMD3(Float(x + dx), Float(feet + up * height), 0.9) }
    var joints = Array(repeating: joint(0, 0.95), count: 5)                   // head
    for up in [0.8, 0.65, 0.55, 0.5, 0.25, 0.02] { joints += [joint(0.02, up), joint(-0.02, up)] }  // shoulders to ankles
    return PersonDetection(box: box, score: score, keypoints: joints, signature: clothes(bin))
}

/// Writes a small video with a moving square. Every frame is a keyframe.
func makeVideo(at url: URL, width: Int = 180, height: Int = 320, seconds: Double = 1, fps: Int32 = 10) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 1],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    guard writer.startWriting(), let pool = adaptor.pixelBufferPool else { throw writer.error ?? TestError() }
    writer.startSession(atSourceTime: .zero)
    for i in 0..<Int(seconds * Double(fps)) {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw TestError() }
        CVPixelBufferLockBaseAddress(buffer, [])
        let row = CVPixelBufferGetBytesPerRow(buffer), base = CVPixelBufferGetBaseAddress(buffer)!
        memset(base, 90, row * height)
        for y in 100..<140 { memset(base + y * row + (20 + i * 4) * 4, 255, 40 * 4) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)) else { throw writer.error ?? TestError() }
    }
    input.markAsFinished()
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? TestError() }
}
