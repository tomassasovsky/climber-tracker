import AVFoundation
import ImageIO

public enum CoreError: LocalizedError {
    case noVideoTrack
    case readerFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "The file has no video track."
        case .readerFailed(let m): return "Could not read video frames: \(m)"
        case .exportFailed(let m): return "Export failed: \(m)"
        }
    }
}

/// Geometry and timing of the source video, in display (rotation-applied) space.
public struct VideoInfo: @unchecked Sendable {
    /// Size of the encoded frames before the track's rotation is applied.
    public let naturalSize: CGSize
    /// Size of the frames as they are shown (rotation applied). A vertical iPhone 4K clip is 2160×3840.
    public let displaySize: CGSize
    /// Orientation that turns encoded frames into display frames (for Vision).
    public let orientation: CGImagePropertyOrientation
    public let fps: Double
    public let duration: Double

    public static func load(_ asset: AVAsset) async throws -> VideoInfo {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CoreError.noVideoTrack
        }
        let (natural, transform, nominalFPS) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let rotated = CGRect(origin: .zero, size: natural).applying(transform)
        let display = CGSize(width: abs(rotated.width).rounded(), height: abs(rotated.height).rounded())
        return VideoInfo(
            naturalSize: natural,
            displaySize: display,
            orientation: orientation(for: transform),
            fps: nominalFPS > 0 ? Double(nominalFPS) : 30,
            duration: duration
        )
    }

    static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }
        if near(t.a, 0), near(t.b, 1), near(t.c, -1), near(t.d, 0) { return .right }
        if near(t.a, 0), near(t.b, -1), near(t.c, 1), near(t.d, 0) { return .left }
        if near(t.a, -1), near(t.d, -1) { return .down }
        return .up
    }
}
