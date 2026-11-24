import CoreGraphics
import Foundation

/// Hue-preserving lightness re-toning for dark-mode PDF pages.
///
/// Colours are converted to OKLab; lightness is mirrored into the theme's
/// range (paper white -> theme background, black ink -> soft theme text) and
/// the chroma (a, b) is kept, so blue links stay blue and red notes stay red.
/// The background and text tints are blended in by lightness, so white maps to
/// exactly the theme background and black to exactly the theme text colour.
public struct ToneMap: Sendable, Equatable {
    public struct RGB: Sendable, Equatable {
        public var r, g, b: Double
        public init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    }

    public let background: RGB
    public let text: RGB
    private let bgLab: (Double, Double, Double)
    private let fgLab: (Double, Double, Double)

    public static func == (l: ToneMap, r: ToneMap) -> Bool { l.background == r.background && l.text == r.text }

    public init(background: RGB, text: RGB) {
        self.background = background
        self.text = text
        bgLab = Self.oklab(background)
        fgLab = Self.oklab(text)
    }

    /// Maps one sRGB colour (components 0...1).
    public func map(_ c: RGB) -> RGB {
        let (l, a, b) = Self.oklab(c)
        let t = min(max(l, 0), 1)                 // 1 = paper, 0 = ink
        let nl = fgLab.0 + (bgLab.0 - fgLab.0) * t
        // Keep the source chroma, add the theme tint for this lightness.
        let na = a + fgLab.1 + (bgLab.1 - fgLab.1) * t
        let nb = b + fgLab.2 + (bgLab.2 - fgLab.2) * t
        return Self.srgb(nl, na, nb)
    }

    /// RGBA float data for `CIFilter.colorCube` with the given dimension.
    public func cubeData(dimension n: Int = 32) -> Data {
        var values = [Float]()
        values.reserveCapacity(n * n * n * 4)
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    let c = map(RGB(Double(ri) / Double(n - 1), Double(gi) / Double(n - 1), Double(bi) / Double(n - 1)))
                    values += [Float(c.r), Float(c.g), Float(c.b), 1]
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: OKLab (Björn Ottosson, 2020)

    static func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    static func gam(_ c: Double) -> Double { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }

    public static func oklab(_ c: RGB) -> (Double, Double, Double) {
        let r = lin(c.r), g = lin(c.g), b = lin(c.b)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    public static func srgb(_ L: Double, _ a: Double, _ b: Double) -> RGB {
        let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
        func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
        return RGB(clamp(gam(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s)),
                   clamp(gam(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s)),
                   clamp(gam(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)))
    }

    /// Hue angle in degrees (OKLCh), for tests.
    public static func hue(_ c: RGB) -> Double {
        let (_, a, b) = oklab(c)
        let h = atan2(b, a) * 180 / .pi
        return h < 0 ? h + 360 : h
    }
}
