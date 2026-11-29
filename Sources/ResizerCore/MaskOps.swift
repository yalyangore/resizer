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

        // 2. Poisson (membrane) correction: a smooth field that is exactly
        //    (original - generated) along the border and harmonic inside the
        //    generated area, so tones meet without a step but the generated
        //    detail is kept. Solved on a coarse grid and upsampled.
        let toHole = distanceIntoHole(hole.map { !$0 }, w: w, h: h)   // known -> hole
        let intoHole = distanceIntoHole(hole, w: w, h: h)             // hole -> known
        let field = membraneField(base: base, fill: f, hole: hole, intoHole: intoHole, grid: grid)

        // 3. Cross-fade on the original's side of the border; wide where the
        //    generator's rendition agrees with the original, short where it does not.
        let wideFeather = max(featherPx, Float(min(w, h)) / 35)
        var out = base
        for i in 0..<n {
            if hole[i] {
                // Full correction at the border, fading out deeper in the new area.
                let k = max(0, 1 - intoHole[i] / fadePx)
                let kk = k * k * (3 - 2 * k)
                for c in 0..<3 {
                    out.pixels[3 * i + c] = max(0, min(255, f.pixels[3 * i + c] + field[3 * i + c] * kk))
                }
            } else if toHole[i] <= wideFeather {
                var g = (Float(0), Float(0), Float(0))
                var diff: Float = 0
                for c in 0..<3 {
                    // The generator's own rendition of the original (colour-matched);
                    // the membrane field only applies inside the generated area.
                    let v = max(0, min(255, f.pixels[3 * i + c]))
                    if c == 0 { g.0 = v } else if c == 1 { g.1 = v } else { g.2 = v }
                    diff += abs(v - base.pixels[3 * i + c])
                }
                diff /= 3
                let agree = max(0, min(1, 1 - (diff - 6) / 30))          // 1 = same picture
                let reach = featherPx + (wideFeather - featherPx) * agree
                if toHole[i] > reach { continue }
                let t = toHole[i] / (reach + 1)
                let sm = t * t * (3 - 2 * t)
                let a = 1 - sm                                             // share of generated
                out.pixels[3 * i] = g.0 * a + base.pixels[3 * i] * (1 - a)
                out.pixels[3 * i + 1] = g.1 * a + base.pixels[3 * i + 1] * (1 - a)
                out.pixels[3 * i + 2] = g.2 * a + base.pixels[3 * i + 2] * (1 - a)
            }
        }
        return out
    }

    /// Harmonic correction field (3 floats per pixel) for the hole: equal to
    /// (base just outside - fill just inside) along the border, smooth inside.
    static func membraneField(base: RGBImage, fill: RGBImage, hole: [Bool], intoHole: [Float], grid: Int) -> [Float] {
        let w = base.width, h = base.height
        let gw = (w + grid - 1) / grid, gh = (h + grid - 1) / grid
        // Border samples: hole pixels next to known ones, compared with the mean
        // of their known neighbours.
        var sum = [Float](repeating: 0, count: gw * gh * 3)
        var cnt = [Int](repeating: 0, count: gw * gh)
        var hasHole = [Bool](repeating: false, count: gw * gh)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                guard hole[i] else { continue }
                let g = (y / grid) * gw + x / grid
                hasHole[g] = true
                if intoHole[i] > 1.5 { continue }
                var k = 0
                var m: (Float, Float, Float) = (0, 0, 0)
                for dy in -2...2 {
                    let yy = y + dy
                    if yy < 0 || yy >= h { continue }
                    for dx in -2...2 {
                        let xx = x + dx
                        if xx < 0 || xx >= w { continue }
                        let j = yy * w + xx
                        if hole[j] { continue }
                        m.0 += base.pixels[3 * j]; m.1 += base.pixels[3 * j + 1]; m.2 += base.pixels[3 * j + 2]
                        k += 1
                    }
                }
                guard k > 0 else { continue }
                let fk = Float(k)
                let d0 = m.0 / fk - fill.pixels[3 * i]
                let d1 = m.1 / fk - fill.pixels[3 * i + 1]
                let d2 = m.2 / fk - fill.pixels[3 * i + 2]
                // A big difference means different objects meet here, not a tone
                // shift: correcting it would just smear the original's colour.
                if (abs(d0) + abs(d1) + abs(d2)) / 3 > 45 { continue }
                sum[3 * g] += max(-30, min(30, d0))
                sum[3 * g + 1] += max(-30, min(30, d1))
                sum[3 * g + 2] += max(-30, min(30, d2))
                cnt[g] += 1
            }
        }
        // Cells: fixed (border samples), free (hole only), or outside (ignored).
        var value = [Float](repeating: 0, count: gw * gh * 3)
        var fixed = [Bool](repeating: false, count: gw * gh)
        var free = [Bool](repeating: false, count: gw * gh)
        for g in 0..<(gw * gh) {
            if cnt[g] >= 2 {
                fixed[g] = true
                for c in 0..<3 { value[3 * g + c] = max(-80, min(80, sum[3 * g + c] / Float(cnt[g]))) }
            } else if hasHole[g] {
                free[g] = true
            }
        }
        guard fixed.contains(true) else { return [Float](repeating: 0, count: w * h * 3) }
        // Start from nearest-border values, then relax (SOR) to a harmonic field.
        var unknown = free.map { $0 }
        for g in 0..<(gw * gh) where !fixed[g] && !free[g] { unknown[g] = true }
        Outpainter.diffuseFill(&value, hole: unknown, w: gw, h: gh)
        let omega: Float = 1.9
        let iterations = min(2000, max(200, 4 * max(gw, gh)))
        for _ in 0..<iterations {
            var maxChange: Float = 0
            for y in 0..<gh {
                for x in 0..<gw {
                    let g = y * gw + x
                    guard free[g] else { continue }
                    var s0: Float = 0, s1: Float = 0, s2: Float = 0
                    var k: Float = 0
                    // Neighbours that take part (fixed or free); others act as Neumann.
                    if x > 0, fixed[g - 1] || free[g - 1] {
                        s0 += value[3 * (g - 1)]; s1 += value[3 * (g - 1) + 1]; s2 += value[3 * (g - 1) + 2]; k += 1
                    }
                    if x < gw - 1, fixed[g + 1] || free[g + 1] {
                        s0 += value[3 * (g + 1)]; s1 += value[3 * (g + 1) + 1]; s2 += value[3 * (g + 1) + 2]; k += 1
                    }
                    if y > 0, fixed[g - gw] || free[g - gw] {
                        s0 += value[3 * (g - gw)]; s1 += value[3 * (g - gw) + 1]; s2 += value[3 * (g - gw) + 2]; k += 1
                    }
                    if y < gh - 1, fixed[g + gw] || free[g + gw] {
                        s0 += value[3 * (g + gw)]; s1 += value[3 * (g + gw) + 1]; s2 += value[3 * (g + gw) + 2]; k += 1
                    }
                    guard k > 0 else { continue }
                    let inv = 1 / k
                    let o0 = value[3 * g], o1 = value[3 * g + 1], o2 = value[3 * g + 2]
                    let n0 = o0 + omega * (s0 * inv - o0)
                    let n1 = o1 + omega * (s1 * inv - o1)
                    let n2 = o2 + omega * (s2 * inv - o2)
                    value[3 * g] = n0; value[3 * g + 1] = n1; value[3 * g + 2] = n2
                    maxChange = max(maxChange, abs(n0 - o0), abs(n1 - o1), abs(n2 - o2))
                }
            }
            if maxChange < 0.05 { break }
        }
        return RGBImage(width: gw, height: gh, pixels: value).resized(width: w, height: h).pixels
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
        // Keep it monotonic and in range; limit how far any value moves so colours
        // the original does not contain are not squashed.
        for v in 1..<256 { lut[v] = max(lut[v], lut[v - 1]) }
        return lut.enumerated().map { v, out in
            max(0, min(255, Float(v) + max(-40, min(40, out - Float(v)))))
        }
    }
}
