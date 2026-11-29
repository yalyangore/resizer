import Foundation

/// Helpers for building fill masks (true = area to synthesise).
public enum MaskOps {

    /// Pixels where `candidate` is true *and* that are connected (4-neighbourhood)
    /// to the image border through other candidates — e.g. black letterbox
    /// margins, without the dark areas inside the picture.
    public static func connectedToBorder(_ candidate: [Bool], w: Int, h: Int) -> [Bool] {
        precondition(candidate.count == w * h)
        var mask = [Bool](repeating: false, count: w * h)
        var stack: [Int] = []
        func seed(_ i: Int) {
            if candidate[i] && !mask[i] { mask[i] = true; stack.append(i) }
        }
        for x in 0..<w { seed(x); seed((h - 1) * w + x) }
        for y in 0..<h { seed(y * w); seed(y * w + w - 1) }
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            if x > 0 { seed(i - 1) }
            if x < w - 1 { seed(i + 1) }
            if y > 0 { seed(i - w) }
            if y < h - 1 { seed(i + w) }
        }
        return mask
    }

    /// Grows the mask by `radius` pixels (square structuring element, separable).
    public static func dilate(_ mask: [Bool], w: Int, h: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        var tmp = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            var last = -Int.max / 2
            for x in 0..<w { if mask[y * w + x] { last = x }; if x - last <= radius { tmp[y * w + x] = true } }
            last = Int.max / 2
            for x in stride(from: w - 1, through: 0, by: -1) { if mask[y * w + x] { last = x }; if last - x <= radius { tmp[y * w + x] = true } }
        }
        var out = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            var last = -Int.max / 2
            for y in 0..<h { if tmp[y * w + x] { last = y }; if y - last <= radius { out[y * w + x] = true } }
            last = Int.max / 2
            for y in stride(from: h - 1, through: 0, by: -1) { if tmp[y * w + x] { last = y }; if last - y <= radius { out[y * w + x] = true } }
        }
        return out
    }

    /// Black (max channel <= `threshold`) or transparent / semi-transparent (alpha < 250) border areas
    /// of straight RGBA8 pixels, grown by `grow` pixels to cover soft edges.
    public static func borderBackground(rgba: [UInt8], w: Int, h: Int,
                                        threshold: UInt8 = 16, grow: Int = 2) -> [Bool] {
        precondition(rgba.count >= w * h * 4)
        var cand = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let r = rgba[4 * i], g = rgba[4 * i + 1], b = rgba[4 * i + 2], a = rgba[4 * i + 3]
            cand[i] = a < 250 || max(r, g, b) <= threshold
        }
        return dilate(connectedToBorder(cand, w: w, h: h), w: w, h: h, radius: grow)
    }

    /// Resamples a mask to another size; a target pixel is in the hole if any
    /// source pixel it covers is (works for shrinking and enlarging).
    public static func resample(_ mask: [Bool], w: Int, h: Int, toW: Int, toH: Int) -> [Bool] {
        precondition(mask.count == w * h && toW > 0 && toH > 0)
        if w == toW && h == toH { return mask }
        var out = [Bool](repeating: false, count: toW * toH)
        let sx = Double(w) / Double(toW), sy = Double(h) / Double(toH)
        for ty in 0..<toH {
            let y0 = Int(Double(ty) * sy), y1 = max(y0 + 1, min(h, Int((Double(ty + 1) * sy).rounded(.up))))
            for tx in 0..<toW {
                let x0 = Int(Double(tx) * sx), x1 = max(x0 + 1, min(w, Int((Double(tx + 1) * sx).rounded(.up))))
                var any = false
                var y = y0
                while !any && y < min(y1, h) {
                    var x = x0
                    while x < min(x1, w) { if mask[y * w + x] { any = true; break }; x += 1 }
                    y += 1
                }
                out[ty * toW + tx] = any
            }
        }
        return out
    }

    /// Chamfer distance (in pixels, approx.) from every hole pixel to the nearest known pixel.
    public static func distanceIntoHole(_ hole: [Bool], w: Int, h: Int) -> [Float] {
        let big: Float = 1e9
        var d = hole.map { $0 ? big : 0 }
        let a: Float = 1, b: Float = 1.4142
        for y in 0..<h {
            for x in 0..<w where d[y * w + x] > 0 {
                var v = d[y * w + x]
                if x > 0 { v = min(v, d[y * w + x - 1] + a) }
                if y > 0 {
                    v = min(v, d[(y - 1) * w + x] + a)
                    if x > 0 { v = min(v, d[(y - 1) * w + x - 1] + b) }
                    if x < w - 1 { v = min(v, d[(y - 1) * w + x + 1] + b) }
                }
                d[y * w + x] = v
            }
        }
        for y in stride(from: h - 1, through: 0, by: -1) {
            for x in stride(from: w - 1, through: 0, by: -1) where d[y * w + x] > 0 {
                var v = d[y * w + x]
                if x < w - 1 { v = min(v, d[y * w + x + 1] + a) }
                if y < h - 1 {
                    v = min(v, d[(y + 1) * w + x] + a)
                    if x < w - 1 { v = min(v, d[(y + 1) * w + x + 1] + b) }
                    if x > 0 { v = min(v, d[(y + 1) * w + x - 1] + b) }
                }
                d[y * w + x] = v
            }
        }
        return d
    }

    /// Puts `fill` (a generated full canvas, any size; resized to `base`) into the
    /// hole of `base`:
    /// 1. colour transfer: per-channel histogram matching fitted on the pixels both
    ///    images share (the generator's rendition of the known area vs the
    ///    original), so a generator that washes out or tints the picture is undone;
    /// 2. a local offset that removes what is left of the tone step along the border
    ///    and fades out over `fade` pixels;
    /// 3. a cross-fade over `feather` pixels on the original's side of the border so
    ///    no seam line shows. Pixels deeper than `feather` stay exact.
    public static func composite(base: RGBImage, fill: RGBImage, hole: [Bool],
                                 feather: Int? = nil, fade: Int? = nil,
                                 band: Int = 3, grid: Int = 8) -> RGBImage {
        let w = base.width, h = base.height
        precondition(hole.count == w * h)
        guard hole.contains(true) else { return base }
        var f = (fill.width == w && fill.height == h) ? fill : fill.resized(width: w, height: h)
        let n = w * h
        let featherPx = Float(feather ?? max(6, min(w, h) / 90))
        let fadePx = Float(fade ?? max(24, min(w, h) / 12))

        // 1. Histogram matching on shared (known) pixels.
        if hole.contains(false) {
            let step = max(1, (n - hole.filter { $0 }.count) / 400_000)
            for c in 0..<3 {
                var hf = [Double](repeating: 0, count: 256), hb = [Double](repeating: 0, count: 256)
                var k = 0
                for i in 0..<n where !hole[i] {
                    k += 1
                    if k % step != 0 { continue }
                    hf[Int(max(0, min(255, f.pixels[3 * i + c].rounded())))] += 1
                    hb[Int(max(0, min(255, base.pixels[3 * i + c].rounded())))] += 1
                }
                let lut = matchLUT(source: hf, target: hb)
                for i in 0..<n {
                    let v = max(0, min(255, f.pixels[3 * i + c]))
                    let lo = Int(v), hi = min(255, lo + 1), t = v - Float(lo)
                    f.pixels[3 * i + c] = lut[lo] * (1 - t) + lut[hi] * t
                }
            }
        }

        // 2. Local tone offset measured in a thin band of known pixels.
        let toHole = distanceIntoHole(hole.map { !$0 }, w: w, h: h)   // known -> hole
        let intoHole = distanceIntoHole(hole, w: w, h: h)             // hole -> known
        let gw = (w + grid - 1) / grid, gh = (h + grid - 1) / grid
        var sum = [Float](repeating: 0, count: gw * gh * 3)
        var cnt = [Int](repeating: 0, count: gw * gh)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                if hole[i] || toHole[i] > Float(band) { continue }
                let g = (y / grid) * gw + x / grid
                for c in 0..<3 { sum[3 * g + c] += base.pixels[3 * i + c] - f.pixels[3 * i + c] }
                cnt[g] += 1
            }
        }
        var offsets = [Float](repeating: 0, count: gw * gh * 3)
        var unknown = [Bool](repeating: true, count: gw * gh)
        for g in 0..<(gw * gh) where cnt[g] > 0 {
            for c in 0..<3 { offsets[3 * g + c] = max(-40, min(40, sum[3 * g + c] / Float(cnt[g]))) }
            unknown[g] = false
        }
        if unknown.contains(false) {
            Outpainter.diffuseFill(&offsets, hole: unknown, w: gw, h: gh)
        }
        let field = RGBImage(width: gw, height: gh, pixels: offsets).resized(width: w, height: h)

        var out = base
        for i in 0..<n {
            if hole[i] {
                // Offset strongest at the border, gone after `fadePx`.
                let k = max(0, 1 - intoHole[i] / fadePx)
                for c in 0..<3 {
                    out.pixels[3 * i + c] = max(0, min(255, f.pixels[3 * i + c] + field.pixels[3 * i + c] * k))
                }
            } else if toHole[i] <= featherPx {
                // 3. Cross-fade on the original's side of the border.
                let t = toHole[i] / (featherPx + 1)            // 0 at the border ... 1 inside
                let s = t * t * (3 - 2 * t)                    // smoothstep
                for c in 0..<3 {
                    let g = max(0, min(255, f.pixels[3 * i + c] + field.pixels[3 * i + c]))
                    out.pixels[3 * i + c] = g * (1 - s) + base.pixels[3 * i + c] * s
                }
            }
        }
        return out
    }

    /// Lookup table mapping `source` values so their distribution matches `target`.
    static func matchLUT(source: [Double], target: [Double]) -> [Float] {
        let ts = source.reduce(0, +), tt = target.reduce(0, +)
        guard ts > 0, tt > 0 else { return (0..<256).map { Float($0) } }
        var cs = [Double](repeating: 0, count: 256), ct = [Double](repeating: 0, count: 256)
        var acc = 0.0
        for v in 0..<256 { acc += source[v]; cs[v] = acc / ts }
        acc = 0
        for v in 0..<256 { acc += target[v]; ct[v] = acc / tt }
        var lut = [Float](repeating: 0, count: 256)
        var j = 0
        for v in 0..<256 {
            // Middle of this source bin's quantile range.
            let q = (cs[v] + (v > 0 ? cs[v - 1] : 0)) / 2
            while j < 255 && ct[j] < q { j += 1 }
            // Interpolate inside the target bin.
            let lo = j > 0 ? ct[j - 1] : 0
            let span = ct[j] - lo
            let frac = span > 0 ? (q - lo) / span : 0.5
            lut[v] = Float(Double(j) - 0.5 + frac)
        }
        // Keep it monotonic and in range.
        for v in 1..<256 { lut[v] = max(lut[v], lut[v - 1]) }
        return lut.map { max(0, min(255, $0)) }
    }
}
