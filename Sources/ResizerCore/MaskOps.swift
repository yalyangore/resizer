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

    /// Black (max channel <= `threshold`) or transparent (alpha < 16) border areas
    /// of straight RGBA8 pixels, grown by `grow` pixels to cover soft edges.
    public static func borderBackground(rgba: [UInt8], w: Int, h: Int,
                                        threshold: UInt8 = 16, grow: Int = 2) -> [Bool] {
        precondition(rgba.count >= w * h * 4)
        var cand = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let r = rgba[4 * i], g = rgba[4 * i + 1], b = rgba[4 * i + 2], a = rgba[4 * i + 3]
            cand[i] = a < 16 || max(r, g, b) <= threshold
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

    /// Puts `fill` (any size; resized to `base`) into the hole of `base`.
    /// Known pixels stay exact. Tone differences between the fill and the original
    /// along the border are measured in a thin band of known pixels and spread
    /// smoothly over the hole, so no seam shows.
    public static func composite(base: RGBImage, fill: RGBImage, hole: [Bool], band: Int = 3, grid: Int = 8) -> RGBImage {
        let w = base.width, h = base.height
        precondition(hole.count == w * h)
        let f = (fill.width == w && fill.height == h) ? fill : fill.resized(width: w, height: h)
        guard hole.contains(true) else { return base }

        // Known pixels close to the hole.
        let toHole = distanceIntoHole(hole.map { !$0 }, w: w, h: h)
        // Per-cell average of (base - fill) over the band.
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
            for c in 0..<3 { offsets[3 * g + c] = sum[3 * g + c] / Float(cnt[g]) }
            unknown[g] = false
        }
        var out = base
        if unknown.contains(false) {
            Outpainter.diffuseFill(&offsets, hole: unknown, w: gw, h: gh)
        }
        let field = RGBImage(width: gw, height: gh, pixels: offsets).resized(width: w, height: h)
        for i in 0..<(w * h) where hole[i] {
            for c in 0..<3 {
                out.pixels[3 * i + c] = max(0, min(255, f.pixels[3 * i + c] + field.pixels[3 * i + c]))
            }
        }
        return out
    }
}
