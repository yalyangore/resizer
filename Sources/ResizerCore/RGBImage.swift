import Foundation

/// A simple floating-point RGB image (values 0...255, interleaved, row-major).
public struct RGBImage: Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(width >= 0 && height >= 0, "negative size")
        precondition(pixels.count == width * height * 3, "pixel buffer size mismatch")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: (Float, Float, Float) = (0, 0, 0)) {
        self.width = width
        self.height = height
        var p = [Float](repeating: 0, count: width * height * 3)
        if fill != (0, 0, 0) {
            for i in 0..<(width * height) {
                p[3 * i] = fill.0
                p[3 * i + 1] = fill.1
                p[3 * i + 2] = fill.2
            }
        }
        self.pixels = p
    }

    /// Builds an image from 8-bit RGBA (or RGBX) bytes; alpha is ignored.
    public init(width: Int, height: Int, rgba: [UInt8], bytesPerRow: Int? = nil) {
        let bpr = bytesPerRow ?? width * 4
        precondition(rgba.count >= bpr * max(height - 1, 0) + width * 4, "RGBA buffer too small")
        var p = [Float](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let s = y * bpr + x * 4
                let d = (y * width + x) * 3
                p[d] = Float(rgba[s])
                p[d + 1] = Float(rgba[s + 1])
                p[d + 2] = Float(rgba[s + 2])
            }
        }
        self.init(width: width, height: height, pixels: p)
    }

    /// 8-bit RGBA bytes (alpha = 255), tightly packed.
    public func rgbaBytes() -> [UInt8] {
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            for c in 0..<3 {
                let v = pixels[3 * i + c].rounded()
                out[4 * i + c] = UInt8(max(0, min(255, v)))
            }
        }
        return out
    }

    public func pixel(x: Int, y: Int) -> (Float, Float, Float) {
        let i = (y * width + x) * 3
        return (pixels[i], pixels[i + 1], pixels[i + 2])
    }

    public mutating func setPixel(x: Int, y: Int, _ v: (Float, Float, Float)) {
        let i = (y * width + x) * 3
        pixels[i] = v.0
        pixels[i + 1] = v.1
        pixels[i + 2] = v.2
    }

    /// Resamples to a new size: area averaging when shrinking an axis,
    /// linear interpolation when enlarging it (separable).
    public func resized(width newW: Int, height newH: Int) -> RGBImage {
        precondition(newW > 0 && newH > 0, "invalid target size")
        if newW == width && newH == height { return self }
        // Horizontal pass: width x height -> newW x height
        let horiz = RGBImage.resample1D(pixels, count: width, lines: height,
                                        lineStride: width * 3, step: 3,
                                        newCount: newW, outLineStride: newW * 3, outStep: 3)
        // Vertical pass: newW x height -> newW x newH
        let vert = RGBImage.resample1D(horiz, count: height, lines: newW,
                                       lineStride: 3, step: newW * 3,
                                       newCount: newH, outLineStride: 3, outStep: newW * 3)
        return RGBImage(width: newW, height: newH, pixels: vert)
    }

    /// Resamples `lines` independent 1-D signals of 3-channel pixels.
    private static func resample1D(_ src: [Float], count n: Int, lines: Int,
                                   lineStride: Int, step: Int,
                                   newCount m: Int, outLineStride: Int, outStep: Int) -> [Float] {
        // Lines and samples are interleaved according to the strides.
        let total = (lines - 1) * outLineStride + (m - 1) * outStep + 3
        var out = [Float](repeating: 0, count: total)
        // Precompute weights per output sample.
        var taps: [[(Int, Float)]] = []
        taps.reserveCapacity(m)
        let scale = Double(n) / Double(m)
        if m < n {
            // Box filter with fractional coverage.
            for j in 0..<m {
                let a = Double(j) * scale
                let b = Double(j + 1) * scale
                var list: [(Int, Float)] = []
                var i = Int(a.rounded(.down))
                while Double(i) < b && i < n {
                    let lo = max(a, Double(i))
                    let hi = min(b, Double(i + 1))
                    if hi > lo { list.append((i, Float((hi - lo) / scale))) }
                    i += 1
                }
                taps.append(list)
            }
        } else {
            for j in 0..<m {
                let c = (Double(j) + 0.5) * scale - 0.5
                let i0 = Int(c.rounded(.down))
                let t = Float(c - Double(i0))
                let a = min(max(i0, 0), n - 1)
                let b = min(max(i0 + 1, 0), n - 1)
                taps.append([(a, 1 - t), (b, t)])
            }
        }
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                for l in 0..<lines {
                    let sBase = l * lineStride
                    let oBase = l * outLineStride
                    for j in 0..<m {
                        var r: Float = 0, g: Float = 0, b: Float = 0
                        for (i, w) in taps[j] {
                            let k = sBase + i * step
                            r += s[k] * w
                            g += s[k + 1] * w
                            b += s[k + 2] * w
                        }
                        let q = oBase + j * outStep
                        o[q] = r
                        o[q + 1] = g
                        o[q + 2] = b
                    }
                }
            }
        }
        return out
    }
}
