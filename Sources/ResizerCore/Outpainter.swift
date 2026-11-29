import Foundation

public struct OutpaintCancelled: Error {}

/// Extends ("outpaints") an image onto a larger canvas by synthesising the
/// missing regions from patches of the image itself.
///
/// The engine is a multi-scale, PatchMatch-based image completion
/// (Wexler et al. "Space-Time Completion" + Barnes et al. "PatchMatch"),
/// with a positional prior that makes side strips borrow content from the
/// same rows (and top/bottom strips from the same columns), so skies stay
/// skies and floors stay floors.
public enum Outpainter {

    public struct Options {
        /// Patch radius; patches are (2r+1)x(2r+1).
        public var patchRadius: Int = 3
        /// Larger canvases are synthesised at this size and upscaled.
        public var maxWorkingSize: Int = 2048
        /// The pyramid's coarsest level is about this size.
        public var coarsestSize: Int = 96
        /// EM iterations at the coarsest / intermediate / finest level.
        public var coarseIterations: Int = 20
        public var middleIterations: Int = 10
        public var fineIterations: Int = 6
        /// Strength of the "same row / same column" prior.
        public var positionPrior: Float = 100
        /// Percentile of patch distances used as the voting bandwidth.
        public var votePercentile: Double = 0.4
        public var seed: UInt64 = 1

        public init() {}
    }

    /// Places `source` at (`originX`, `originY`) on a `canvasWidth` x `canvasHeight`
    /// canvas and fills everything around it.
    public static func outpaint(source: RGBImage,
                                canvasWidth W: Int, canvasHeight H: Int,
                                originX: Int, originY: Int,
                                options: Options = Options(),
                                progress: ((Double) -> Void)? = nil,
                                isCancelled: (() -> Bool)? = nil) throws -> RGBImage {
        precondition(W > 0 && H > 0, "canvas must not be empty")
        precondition(source.width > 0 && source.height > 0, "source must not be empty")

        // Visible part of the source on the canvas.
        let x0 = max(0, originX), y0 = max(0, originY)
        let x1 = min(W, originX + source.width), y1 = min(H, originY + source.height)
        precondition(x1 > x0 && y1 > y0, "source does not overlap the canvas")

        let nothingToFill = x0 == 0 && y0 == 0 && x1 == W && y1 == H
        var full = RGBImage(width: W, height: H)
        for y in y0..<y1 {
            for x in x0..<x1 {
                full.setPixel(x: x, y: y, source.pixel(x: x - originX, y: y - originY))
            }
        }
        if nothingToFill {
            progress?(1)
            return full
        }

        // Working resolution.
        let f = min(1.0, Double(options.maxWorkingSize) / Double(max(W, H)))
        let ww = max(1, Int((Double(W) * f).rounded()))
        let wh = max(1, Int((Double(H) * f).rounded()))
        var wx0 = Int((Double(x0) * f).rounded()), wy0 = Int((Double(y0) * f).rounded())
        var wx1 = Int((Double(x1) * f).rounded()), wy1 = Int((Double(y1) * f).rounded())
        wx0 = min(max(wx0, 0), ww - 1); wy0 = min(max(wy0, 0), wh - 1)
        wx1 = min(max(wx1, wx0 + 1), ww); wy1 = min(max(wy1, wy0 + 1), wh)

        var work = RGBImage(width: ww, height: wh)
        var hole = [Bool](repeating: true, count: ww * wh)
        do {
            let visible = crop(full, x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            let scaled = visible.resized(width: wx1 - wx0, height: wy1 - wy0)
            for y in wy0..<wy1 {
                for x in wx0..<wx1 {
                    work.setPixel(x: x, y: y, scaled.pixel(x: x - wx0, y: y - wy0))
                    hole[y * ww + x] = false
                }
            }
        }

        // Positional prior: (weight on |dy|, weight on |dx|) for every pixel.
        var axis = [Float](repeating: 0, count: ww * wh * 2)
        for y in 0..<wh {
            let tb = y < wy0 || y >= wy1
            for x in 0..<ww {
                let side = x < wx0 || x >= wx1
                if side && !tb { axis[(y * ww + x) * 2] = 1 }
                if tb && !side { axis[(y * ww + x) * 2 + 1] = 1 }
            }
        }

        let filled = try complete(image: work, hole: hole, axis: axis, options: options,
                                  progress: progress, isCancelled: isCancelled)

        // Back to full resolution, keeping the original pixels untouched.
        var result = (ww == W && wh == H) ? filled : filled.resized(width: W, height: H)
        for y in y0..<y1 {
            for x in x0..<x1 {
                result.setPixel(x: x, y: y, full.pixel(x: x, y: y))
            }
        }
        progress?(1)
        return result
    }

    static func crop(_ img: RGBImage, x: Int, y: Int, width: Int, height: Int) -> RGBImage {
        var out = [Float](repeating: 0, count: width * height * 3)
        for r in 0..<height {
            let s = ((y + r) * img.width + x) * 3
            let d = r * width * 3
            for k in 0..<(width * 3) { out[d + k] = img.pixels[s + k] }
        }
        return RGBImage(width: width, height: height, pixels: out)
    }

    // MARK: - Image completion

    /// Fills the pixels where `hole` is true. `axis` holds two weights per pixel
    /// (for |dy| and |dx| between a target and its source patch); pass nil for none.
    public static func complete(image: RGBImage, hole: [Bool], axis: [Float]? = nil,
                                options: Options = Options(),
                                progress: ((Double) -> Void)? = nil,
                                isCancelled: (() -> Bool)? = nil) throws -> RGBImage {
        let w0 = image.width, h0 = image.height
        precondition(hole.count == w0 * h0, "mask size mismatch")
        precondition(axis == nil || axis!.count == w0 * h0 * 2, "axis size mismatch")
        guard hole.contains(true) else { return image }
        guard hole.contains(false) else { return image }

        let R = options.patchRadius
        let P = 2 * R + 1

        // Too small for patches: just smear the known colours outward.
        if w0 < P || h0 < P {
            var img = image.pixels
            diffuseFill(&img, hole: hole, w: w0, h: h0)
            return RGBImage(width: w0, height: h0, pixels: img)
        }

        // Build the pyramid.
        var levels: [Level] = [Level(w: w0, h: h0, img: image.pixels, hole: hole)]
        while true {
            let last = levels[levels.count - 1]
            if min(last.w, last.h) <= 4 * P || max(last.w, last.h) <= options.coarsestSize { break }
            levels.append(last.downsampled())
        }
        let L = levels.count

        // Progress bookkeeping: cost ~ hole pixels x iterations.
        func iterations(_ li: Int) -> Int {
            if li == L - 1 { return options.coarseIterations }
            return li == 0 ? options.fineIterations : options.middleIterations
        }
        var totalCost = 0.0
        for li in 0..<L {
            let holes = levels[li].hole.reduce(0) { $0 + ($1 ? 1 : 0) }
            totalCost += Double(holes) * Double(iterations(li) + 1)
        }
        var doneCost = 0.0

        var rng = SplitMix64(seed: options.seed)
        var prevNNF: [Int32]? = nil
        var prevW = 0, prevH = 0

        for li in stride(from: L - 1, through: 0, by: -1) {
            var lv = levels[li]
            let w = lv.w, h = lv.h
            let holes = Double(lv.hole.reduce(0) { $0 + ($1 ? 1 : 0) })

            // Source candidates (patch entirely known) and targets (patch touches the hole).
            let sets = patchSets(hole: lv.hole, w: w, h: h, R: R)
            if sets.validList.isEmpty || sets.targets.isEmpty || w < P || h < P {
                diffuseFill(&lv.img, hole: lv.hole, w: w, h: h)
                levels[li] = lv
                prevNNF = nil
                doneCost += holes * Double(iterations(li) + 1)
                progress?(min(1, doneCost / totalCost))
                continue
            }

            // Positional prior at this level.
            let scale = 1 << li
            var ax = [Float](repeating: 0, count: w * h * 2)
            if let axis = axis {
                for y in 0..<h {
                    let sy = min(y * scale, h0 - 1)
                    for x in 0..<w {
                        let sx = min(x * scale, w0 - 1)
                        ax[(y * w + x) * 2] = axis[(sy * w0 + sx) * 2]
                        ax[(y * w + x) * 2 + 1] = axis[(sy * w0 + sx) * 2 + 1]
                    }
                }
            }
            let lam = options.positionPrior * Float(scale)

            var nnf = [Int32](repeating: -1, count: w * h)
            var dist = [Float](repeating: 0, count: w * h)
            func randomSource() -> Int32 {
                sets.validList[Int(rng.next() % UInt64(sets.validList.count))]
            }

            if let prev = prevNNF {
                // Upsample the coarser nearest-neighbour field.
                for t in sets.targets {
                    let ti = Int(t)
                    let ty = ti / w, tx = ti % w
                    // Parents near the border are not patch centres; use the nearest
                    // one and keep the relative offset so the field stays coherent.
                    let py = min(max(ty / 2, R), prevH - 1 - R)
                    let px = min(max(tx / 2, R), prevW - 1 - R)
                    let p = (py >= 0 && px >= 0) ? Int(prev[py * prevW + px]) : -1
                    var chosen: Int32 = -1
                    if p >= 0 {
                        let sy = (p / prevW) * 2 + (ty - 2 * py)
                        let sx = (p % prevW) * 2 + (tx - 2 * px)
                        if sy >= R && sy < h - R && sx >= R && sx < w - R && sets.valid[sy * w + sx] {
                            chosen = Int32(sy * w + sx)
                        }
                    }
                    nnf[ti] = chosen >= 0 ? chosen : randomSource()
                }
            } else {
                // Coarsest level: start every target from the nearest fully known
                // patch (clamped into the known area), i.e. a coherent "continue the
                // edge" guess that keeps structures in phase; EM refines it.
                diffuseFill(&lv.img, hole: lv.hole, w: w, h: h)
                var vy0 = Int.max, vy1 = Int.min, vx0 = Int.max, vx1 = Int.min
                for v in sets.validList {
                    let vi = Int(v)
                    vy0 = min(vy0, vi / w); vy1 = max(vy1, vi / w)
                    vx0 = min(vx0, vi % w); vx1 = max(vx1, vi % w)
                }
                for t in sets.targets {
                    let ti = Int(t)
                    let sy = min(max(ti / w, vy0), vy1)
                    let sx = min(max(ti % w, vx0), vx1)
                    nnf[ti] = sets.valid[sy * w + sx] ? Int32(sy * w + sx) : randomSource()
                }
            }
            vote(img: &lv.img, hole: lv.hole, w: w, h: h, R: R, targets: sets.targets,
                 nnf: nnf, dist: dist, percentile: nil)
            doneCost += holes
            progress?(min(1, doneCost / totalCost))

            let em = iterations(li)
            for e in 0..<em {
                if isCancelled?() == true { throw OutpaintCancelled() }
                patchMatch(img: lv.img, w: w, h: h, R: R, valid: sets.valid, isTarget: sets.isTarget,
                           targets: sets.targets, nnf: &nnf, dist: &dist,
                           iterations: li > 0 ? 4 : 2, ax: ax, lam: lam,
                           rng: &rng, firstForward: e % 2 == 0)
                vote(img: &lv.img, hole: lv.hole, w: w, h: h, R: R, targets: sets.targets,
                     nnf: nnf, dist: dist, percentile: options.votePercentile)
                doneCost += holes
                progress?(min(1, doneCost / totalCost))
            }
            levels[li] = lv
            prevNNF = nnf
            prevW = w
            prevH = h
        }

        // Known pixels are returned bit-exact.
        var out = levels[0].img
        for i in 0..<(w0 * h0) where !hole[i] {
            out[3 * i] = image.pixels[3 * i]
            out[3 * i + 1] = image.pixels[3 * i + 1]
            out[3 * i + 2] = image.pixels[3 * i + 2]
        }
        return RGBImage(width: w0, height: h0, pixels: out)
    }

    // MARK: - Pyramid level

    struct Level {
        let w: Int
        let h: Int
        var img: [Float]
        var hole: [Bool]

        /// 2x2 box downsampling over known pixels; a coarse pixel is known
        /// only if all four children are known.
        func downsampled() -> Level {
            let w2 = (w + 1) / 2, h2 = (h + 1) / 2
            var img2 = [Float](repeating: 0, count: w2 * h2 * 3)
            var hole2 = [Bool](repeating: true, count: w2 * h2)
            for y in 0..<h2 {
                for x in 0..<w2 {
                    var s0: Float = 0, s1: Float = 0, s2: Float = 0
                    var k = 0
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let yy = min(2 * y + dy, h - 1), xx = min(2 * x + dx, w - 1)
                            let i = yy * w + xx
                            if !hole[i] {
                                s0 += img[3 * i]; s1 += img[3 * i + 1]; s2 += img[3 * i + 2]
                                k += 1
                            }
                        }
                    }
                    let o = y * w2 + x
                    if k > 0 {
                        img2[3 * o] = s0 / Float(k)
                        img2[3 * o + 1] = s1 / Float(k)
                        img2[3 * o + 2] = s2 / Float(k)
                    }
                    hole2[o] = k < 4
                }
            }
            return Level(w: w2, h: h2, img: img2, hole: hole2)
        }
    }

    struct PatchSets {
        var valid: [Bool]      // patch centred here is fully known (and inside)
        var isTarget: [Bool]   // patch centred here overlaps the hole (and inside)
        var validList: [Int32]
        var targets: [Int32]   // row-major order
    }

    static func patchSets(hole: [Bool], w: Int, h: Int, R: Int) -> PatchSets {
        // Integral image of hole counts.
        var integral = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row: Int32 = 0
            for x in 0..<w {
                row += hole[y * w + x] ? 1 : 0
                integral[(y + 1) * (w + 1) + x + 1] = integral[y * (w + 1) + x + 1] + row
            }
        }
        var valid = [Bool](repeating: false, count: w * h)
        var isTarget = [Bool](repeating: false, count: w * h)
        var validList: [Int32] = []
        var targets: [Int32] = []
        if w >= 2 * R + 1 && h >= 2 * R + 1 {
            for y in R..<(h - R) {
                for x in R..<(w - R) {
                    let a = integral[(y - R) * (w + 1) + (x - R)]
                    let b = integral[(y - R) * (w + 1) + (x + R + 1)]
                    let c = integral[(y + R + 1) * (w + 1) + (x - R)]
                    let d = integral[(y + R + 1) * (w + 1) + (x + R + 1)]
                    let n = d - b - c + a
                    let i = y * w + x
                    if n == 0 {
                        valid[i] = true
                        validList.append(Int32(i))
                    } else {
                        isTarget[i] = true
                        targets.append(Int32(i))
                    }
                }
            }
        }
        return PatchSets(valid: valid, isTarget: isTarget, validList: validList, targets: targets)
    }

    // MARK: - Initialisation

    /// "Onion peel" fill: repeatedly sets unknown pixels to the mean of their
    /// already-filled 8-neighbours.
    static func diffuseFill(_ img: inout [Float], hole: [Bool], w: Int, h: Int) {
        var filled = hole.map { !$0 }
        guard filled.contains(true) else { return }
        var frontier = true
        while frontier {
            frontier = false
            var next = filled
            for y in 0..<h {
                for x in 0..<w where !filled[y * w + x] {
                    var s0: Float = 0, s1: Float = 0, s2: Float = 0
                    var n = 0
                    for dy in -1...1 {
                        let yy = y + dy
                        if yy < 0 || yy >= h { continue }
                        for dx in -1...1 {
                            let xx = x + dx
                            if xx < 0 || xx >= w { continue }
                            let j = yy * w + xx
                            if filled[j] {
                                s0 += img[3 * j]; s1 += img[3 * j + 1]; s2 += img[3 * j + 2]
                                n += 1
                            }
                        }
                    }
                    if n > 0 {
                        let i = y * w + x
                        img[3 * i] = s0 / Float(n)
                        img[3 * i + 1] = s1 / Float(n)
                        img[3 * i + 2] = s2 / Float(n)
                        next[i] = true
                        frontier = true
                    }
                }
            }
            filled = next
        }
    }

    // MARK: - PatchMatch

    @inline(__always)
    static func patchDistance(_ img: UnsafePointer<Float>, w: Int, R: Int,
                              t: Int, s: Int, limit: Float) -> Float {
        var d: Float = 0
        let rowLen = (2 * R + 1) * 3
        var tRow = (t - R * w - R) * 3
        var sRow = (s - R * w - R) * 3
        let rowStep = w * 3
        for _ in 0...(2 * R) {
            for k in 0..<rowLen {
                let e = img[tRow + k] - img[sRow + k]
                d += e * e
            }
            if d >= limit { return d }
            tRow += rowStep
            sRow += rowStep
        }
        return d
    }

    static func patchMatch(img: [Float], w: Int, h: Int, R: Int,
                           valid: [Bool], isTarget: [Bool], targets: [Int32],
                           nnf: inout [Int32], dist: inout [Float],
                           iterations: Int, ax: [Float], lam: Float,
                           rng: inout SplitMix64, firstForward: Bool) {
        let n = targets.count
        img.withUnsafeBufferPointer { imgBuf in
            let ip = imgBuf.baseAddress!
            valid.withUnsafeBufferPointer { valid in
                isTarget.withUnsafeBufferPointer { isTarget in
                    ax.withUnsafeBufferPointer { ax in
                        nnf.withUnsafeMutableBufferPointer { nnf in
                            dist.withUnsafeMutableBufferPointer { dist in
                                func penalty(_ t: Int, _ ty: Int, _ tx: Int, _ s: Int) -> Float {
                                    let sy = s / w, sx = s % w
                                    return lam * (ax[2 * t] * Float(abs(ty - sy)) + ax[2 * t + 1] * Float(abs(tx - sx)))
                                }

                                // Distances for the current field (the image changed).
                                for k in 0..<n {
                                    let t = Int(targets[k])
                                    let s = Int(nnf[t])
                                    dist[t] = patchDistance(ip, w: w, R: R, t: t, s: s, limit: .infinity)
                                        + penalty(t, t / w, t % w, s)
                                }

                                let maxRadius = max(w, h)
                                for it in 0..<iterations {
                                    let forward = (it % 2 == 0) == firstForward
                                    let step = forward ? 1 : -1
                                    var k = forward ? 0 : n - 1
                                    while k >= 0 && k < n {
                                        defer { k += step }
                                        let t = Int(targets[k])
                                        let ty = t / w, tx = t % w
                                        var best = Int(nnf[t])
                                        var bestD = dist[t]

                                        func tryCandidate(_ cy: Int, _ cx: Int) {
                                            if cy < R || cy >= h - R || cx < R || cx >= w - R { return }
                                            let c = cy * w + cx
                                            if c == best || !valid[c] { return }
                                            let p = penalty(t, ty, tx, c)
                                            if p >= bestD { return }
                                            let d = patchDistance(ip, w: w, R: R, t: t, s: c, limit: bestD - p) + p
                                            if d < bestD {
                                                bestD = d
                                                best = c
                                            }
                                        }

                                        // Propagation from the already-visited neighbours.
                                        let ny = ty - step
                                        if ny >= 0 && ny < h {
                                            let nb = ny * w + tx
                                            if isTarget[nb] {
                                                let s = Int(nnf[nb])
                                                tryCandidate(s / w + step, s % w)
                                            }
                                        }
                                        let nx = tx - step
                                        if nx >= 0 && nx < w {
                                            let nb = ty * w + nx
                                            if isTarget[nb] {
                                                let s = Int(nnf[nb])
                                                tryCandidate(s / w, s % w + step)
                                            }
                                        }

                                        // Random search around the current best.
                                        var radius = maxRadius
                                        while radius >= 1 {
                                            let by = best / w, bx = best % w
                                            let span = UInt64(2 * radius + 1)
                                            let cy = by + Int(rng.next() % span) - radius
                                            let cx = bx + Int(rng.next() % span) - radius
                                            tryCandidate(cy, cx)
                                            radius /= 2
                                        }

                                        nnf[t] = Int32(best)
                                        dist[t] = bestD
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Voting

    /// Reconstructs hole pixels as the weighted mean of the overlapping source
    /// patches. `percentile == nil` means uniform weights.
    static func vote(img: inout [Float], hole: [Bool], w: Int, h: Int, R: Int,
                     targets: [Int32], nnf: [Int32], dist: [Float], percentile: Double?) {
        var sigma2: Float = 0
        if let pct = percentile {
            // Bandwidth from (a sample of) the distance distribution.
            let n = targets.count
            let stride = max(1, n / 20000)
            var sample: [Float] = []
            sample.reserveCapacity(n / stride + 1)
            var k = 0
            while k < n {
                sample.append(dist[Int(targets[k])])
                k += stride
            }
            sample.sort()
            let idx = min(sample.count - 1, max(0, Int(Double(sample.count - 1) * pct)))
            sigma2 = sample[idx] + 1e-6
        }

        var acc = [Float](repeating: 0, count: w * h * 3)
        var wsum = [Float](repeating: 0, count: w * h)
        img.withUnsafeMutableBufferPointer { im in
            hole.withUnsafeBufferPointer { hole in
                acc.withUnsafeMutableBufferPointer { acc in
                    wsum.withUnsafeMutableBufferPointer { wsum in
                        for t32 in targets {
                            let t = Int(t32)
                            let s = Int(nnf[t])
                            // Floor keeps every pixel covered and avoids denormal sums.
                            let wt: Float = percentile == nil ? 1 : max(expf(-dist[t] / (2 * sigma2)), 1e-6)
                            for dy in -R...R {
                                for dx in -R...R {
                                    let p = t + dy * w + dx
                                    if !hole[p] { continue }
                                    let q = s + dy * w + dx
                                    acc[3 * p] += wt * im[3 * q]
                                    acc[3 * p + 1] += wt * im[3 * q + 1]
                                    acc[3 * p + 2] += wt * im[3 * q + 2]
                                    wsum[p] += wt
                                }
                            }
                        }
                        for p in 0..<(w * h) where hole[p] && wsum[p] > 0 {
                            let ws = wsum[p]
                            im[3 * p] = acc[3 * p] / ws
                            im[3 * p + 1] = acc[3 * p + 1] / ws
                            im[3 * p + 2] = acc[3 * p + 2] / ws
                        }
                    }
                }
            }
        }
    }
}

/// Small, fast, deterministic PRNG.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE5_E4B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
