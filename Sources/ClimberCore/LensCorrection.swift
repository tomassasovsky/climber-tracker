import CoreImage

/// Straightens lines that a wide lens bends, with one number (the division model).
///
/// Distances are measured from the picture centre, with the corners at 1. A point filmed at distance d belongs
/// at d / (1 − amount·d²). Positive amounts fix barrel distortion (edges bulge outwards, as action cameras film);
/// negative ones fix pincushion. The result always fills the picture: there are no empty borders.
public struct LensCorrection: Sendable, Equatable {
    public static let range = -0.3...0.7
    public let amount: Double
    let centre: CGPoint
    let radius: Double
    /// Shrinks the result when fixing pincushion, so the corners still have picture to show.
    let scale: Double

    /// nil when there is nothing to correct.
    public init?(amount: Double, size: CGSize) {
        guard abs(amount) > 0.001 else { return nil }
        self.amount = min(max(amount, Self.range.lowerBound), Self.range.upperBound)
        centre = CGPoint(x: size.width / 2, y: size.height / 2)
        radius = hypot(size.width, size.height) / 2
        scale = self.amount < 0 ? 1 / (1 - self.amount) : 1
    }

    /// Where a filmed point ends up in the corrected picture (pixels).
    public func corrected(_ p: CGPoint) -> CGPoint {
        let x = (p.x - centre.x) / radius, y = (p.y - centre.y) / radius
        let k = radius / (1 - amount * (x * x + y * y)) / scale
        return CGPoint(x: centre.x + x * k, y: centre.y + y * k)
    }

    /// Where a point of the corrected picture was filmed (pixels).
    public func filmed(_ p: CGPoint) -> CGPoint {
        let x = (p.x - centre.x) / radius * scale, y = (p.y - centre.y) / radius * scale
        let k = 2 * radius / (1 + max(0, 1 + 4 * amount * (x * x + y * y)).squareRoot())
        return CGPoint(x: centre.x + x * k, y: centre.y + y * k)
    }

    /// Points along the edge of a rectangle in the corrected picture, as filmed.
    public func filmedOutline(_ r: CGRect, steps: Int = 16) -> [CGPoint] {
        let c = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        return (0..<4).flatMap { i in
            (0..<steps).map { s in
                let f = CGFloat(s) / CGFloat(steps), a = c[i], b = c[(i + 1) % 4]
                return filmed(CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f))
            }
        }
    }

    private static let kernel: CIWarpKernel? = {
        let source = """
        #include <CoreImage/CoreImage.h>
        [[ stitchable ]] float2 straighten(float cx, float cy, float radius, float amount, float scale, coreimage::destination dest) {
            float2 c = float2(cx, cy);
            float2 u = (dest.coord() - c) / radius * scale;
            return c + u * (2.0 * radius / (1.0 + sqrt(max(0.0, 1.0 + 4.0 * amount * dot(u, u)))));
        }
        """
        return (try? CIKernel.kernels(withMetalString: source))?.first as? CIWarpKernel
    }()
    /// False if this Mac could not build the correction (it is then left out rather than drawn wrongly).
    public static var isAvailable: Bool { kernel != nil }

    /// `image` must start at the origin and have the size this was made for.
    func apply(to image: CIImage) -> CIImage {
        guard let kernel = Self.kernel else { return image }
        return kernel.apply(extent: image.extent, roiCallback: { _, r in
            let pts = filmedOutline(r, steps: 8)
            let xs = pts.map(\.x), ys = pts.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -4, dy: -4)
        }, image: image.clampedToExtent(), arguments: [centre.x, centre.y, radius, amount, scale]) ?? image
    }
}
