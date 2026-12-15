import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A 3D LUT loaded from an Adobe/Resolve `.cube` file (the format DJI, Apple and most camera makers ship).
public struct CubeLUT: Sendable {
    public let name: String
    public let dimension: Int
    /// RGBA Float32 values, red changing fastest, then green, then blue (the order Core Image expects).
    public let data: Data

    public enum ParseError: LocalizedError {
        case notA3DLUT
        case missingSize
        case wrongCount(expected: Int, found: Int)
        case unsupportedDomain
        case tooLarge(Int)

        public var errorDescription: String? {
            switch self {
            case .notA3DLUT: return "This is a 1D LUT. Only 3D .cube LUTs are supported."
            case .missingSize: return "The file has no LUT_3D_SIZE line."
            case .wrongCount(let e, let f): return "Expected \(e) colour entries but found \(f)."
            case .unsupportedDomain: return "LUTs with an input domain other than 0–1 are not supported."
            case .tooLarge(let n): return "A \(n)³ LUT is larger than the 128³ Core Image supports."
            }
        }
    }

    public init(contentsOf url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var name = url.deletingPathExtension().lastPathComponent
        var size = 0
        var values: [Float] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let key = parts.first else { continue }
            if let r = Float(key) {
                guard parts.count >= 3, let g = Float(parts[1]), let b = Float(parts[2]) else { continue }
                values.append(contentsOf: [r, g, b, 1])
                continue
            }
            switch key.uppercased() {
            case "TITLE":
                let t = line.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
                if !t.isEmpty { name = t }
            case "LUT_3D_SIZE":
                size = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            case "LUT_1D_SIZE":
                throw ParseError.notA3DLUT
            case "DOMAIN_MIN":
                if parts.dropFirst().compactMap({ Float($0) }).contains(where: { $0 != 0 }) { throw ParseError.unsupportedDomain }
            case "DOMAIN_MAX":
                if parts.dropFirst().compactMap({ Float($0) }).contains(where: { $0 != 1 }) { throw ParseError.unsupportedDomain }
            default:
                continue
            }
        }
        guard size > 1 else { throw ParseError.missingSize }
        guard size <= 128 else { throw ParseError.tooLarge(size) }
        let expected = size * size * size
        guard values.count == expected * 4 else { throw ParseError.wrongCount(expected: expected, found: values.count / 4) }
        self.name = name
        self.dimension = size
        self.data = values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Grades `image` with this LUT. `intensity` blends between the original (0) and the full grade (1).
    /// The lookup happens on Rec.709-encoded values, which is what camera LUTs are built for.
    public func apply(to image: CIImage, intensity: Double) -> CIImage {
        guard intensity > 0 else { return image }
        let cube = CIFilter.colorCubeWithColorSpace()
        cube.inputImage = image
        cube.cubeDimension = Float(dimension)
        cube.cubeData = data
        cube.colorSpace = CGColorSpace(name: CGColorSpace.itur_709)
        guard let graded = cube.outputImage else { return image }
        if intensity >= 1 { return graded }
        let mix = CIFilter.dissolveTransition()
        mix.inputImage = image
        mix.targetImage = graded
        mix.time = Float(intensity)
        return mix.outputImage ?? graded
    }
}
