import AVFoundation
import VideoToolbox

/// Reads and decodes only the keyframes of a video track.
///
/// Keyframes decode on their own, so nothing else in the file has to be read: for a 120 Mbit/s
/// camera file with one keyframe per second this reads about 4% of the bytes and decodes 1 frame in 60.
public final class KeyframeReader {
    public struct Keyframe: Sendable {
        public let time: Double
        let offset: Int64
        let length: Int
    }

    public enum ReaderError: LocalizedError {
        case unsupported(String)
        public var errorDescription: String? {
            switch self { case .unsupported(let m): return "Fast mode cannot read this file: \(m)" }
        }
    }

    public let keyframes: [Keyframe]
    private let fileURL: URL
    private let format: CMFormatDescription
    private let outputSize: CGSize

    /// Lists the keyframes between `start` and `end`, at most one per `spacing` seconds.
    /// `outputSize` is the decoded size in the track's natural (unrotated) orientation.
    public init(asset: AVURLAsset, start: Double, end: Double, spacing: Double, outputSize: CGSize) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CoreError.noVideoTrack }
        guard track.canProvideSampleCursors,
              let format = try await track.load(.formatDescriptions).first,
              let cursor = track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 600)) else {
            throw ReaderError.unsupported("no sample table access")
        }
        self.format = format
        self.outputSize = outputSize

        var list: [Keyframe] = []
        var url: URL?
        var last = -Double.infinity
        repeat {
            let t = cursor.presentationTimeStamp.seconds
            if t > end { break }
            if t >= start - 0.001, cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue, t - last >= spacing * 0.9 {
                let range = cursor.currentSampleStorageRange
                if url == nil { url = cursor.currentChunkStorageURL }
                if range.length > 0 {
                    list.append(Keyframe(time: t, offset: range.offset, length: Int(range.length)))
                    last = t
                }
            }
        } while cursor.stepInPresentationOrder(byCount: 1) == 1
        guard let url else { throw ReaderError.unsupported("could not locate sample data") }
        fileURL = url
        keyframes = list
    }

    /// A decoder for one worker thread (each worker needs its own file handle and session).
    public func makeDecoder(outputSize size: CGSize? = nil) throws -> Decoder {
        try Decoder(fileURL: fileURL, format: format, outputSize: size ?? outputSize)
    }

    public final class Decoder {
        private let file: FileHandle
        private let format: CMFormatDescription
        private var session: VTDecompressionSession?

        init(fileURL: URL, format: CMFormatDescription, outputSize: CGSize) throws {
            file = try FileHandle(forReadingFrom: fileURL)
            self.format = format
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: Int(outputSize.width),
                kCVPixelBufferHeightKey as String: Int(outputSize.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                      imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                      decompressionSessionOut: &session)
            guard status == noErr, session != nil else { throw ReaderError.unsupported("decoder error \(status)") }
        }

        deinit {
            if let session { VTDecompressionSessionInvalidate(session) }
            try? file.close()
        }

        public func decode(_ key: Keyframe) throws -> CVPixelBuffer {
            try file.seek(toOffset: UInt64(key.offset))
            guard let bytes = try file.read(upToCount: key.length), bytes.count == key.length else {
                throw ReaderError.unsupported("short read")
            }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: key.length,
                                               blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                               dataLength: key.length, flags: kCMBlockBufferAssureMemoryNowFlag,
                                               blockBufferOut: &block)
            guard let block else { throw ReaderError.unsupported("block buffer") }
            bytes.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: key.length)
            }
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: key.time, preferredTimescale: 60000),
                                            decodeTimeStamp: .invalid)
            var size = key.length
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                      sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                      sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
            guard let sample, let session else { throw ReaderError.unsupported("sample buffer") }

            var result: CVPixelBuffer?
            var decodeStatus: OSStatus = noErr
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { s, _, image, _, _ in
                decodeStatus = s
                result = image
            }
            guard status == noErr, decodeStatus == noErr, let result else {
                throw ReaderError.unsupported("decode failed (\(status), \(decodeStatus))")
            }
            return result
        }
    }
}
