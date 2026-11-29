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
}
