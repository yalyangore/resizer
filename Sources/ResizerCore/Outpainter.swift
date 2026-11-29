import Dispatch
import Foundation

public struct OutpaintCancelled: Error {
    public init() {}
}

public struct OutpaintError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Extends ("outpaints") an image onto a larger canvas by synthesising the
/// missing regions from patches of the image itself.
///
/// The engine is a multi-scale, PatchMatch-based image completion
/// (Wexler et al. "Space-Time Completion" + Barnes et al. "PatchMatch"):
/// * a positional prior makes side strips borrow content from the same rows
///   (and top/bottom strips from the same columns);
/// * an optional low-resolution *structure guide* (e.g. from the LaMa neural
///   network) decides what goes where; patches then add real full-resolution
///   texture while staying anchored to the guide;
/// * PatchMatch and voting run on all CPU cores.
public enum Outpainter {

    /// Produces a structure guide for `canvas` (hole pixels are black) at the
    /// same size, or nil to fall back to the purely patch-based mode.
    public typealias GuideProvider = (_ canvas: RGBImage, _ hole: [Bool]) throws -> RGBImage?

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
        /// With a guide, synthesis starts at the pyramid level whose larger side
        /// is at most this size (the guide's effective resolution).
        public var guideResolution: Int = 256
        /// Weight of "stay close to the guide" in the patch distance.
        public var guideWeight: Float = 0.5
        /// Number of pyramid levels (from the start level up) anchored to the guide.
        public var guideLevels: Int = 2
        /// Worker threads; 0 = all active processors.
        public var threads: Int = 0
        public var seed: UInt64 = 1

        public init() {}
    }

    // MARK: - Outpainting

    /// Places `source` at (`originX`, `originY`) on a `canvasWidth` x `canvasHeight`
    /// canvas and fills everything around it.
    public static func outpaint(source: RGBImage,
                                canvasWidth W: Int, canvasHeight H: Int,
                                originX: Int, originY: Int,
                                options: Options = Options(),
                                guide guideProvider: GuideProvider? = nil,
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

        // Optional neural structure guide (counts as the first 10% of progress).
        var guide: RGBImage? = nil
        var guideShare = 0.0
        if let provider = guideProvider {
            if isCancelled?() == true { throw OutpaintCancelled() }
            if let g = try provider(work, hole), g.width == ww, g.height == wh {
                guide = g
                guideShare = 0.1
                progress?(guideShare)
            }
        }
        let share = guideShare
        var scaledProgress: ((Double) -> Void)? = nil
        if let progress {
            scaledProgress = { v in progress(share + (1 - share) * v) }
        }
        let filled = try complete(image: work, hole: hole, axis: axis, guide: guide, options: options,
                                  progress: scaledProgress, isCancelled: isCancelled)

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

    public static func crop(_ img: RGBImage, x: Int, y: Int, width: Int, height: Int) -> RGBImage {
        var out = [Float](repeating: 0, count: width * height * 3)
        for r in 0..<height {
            let s = ((y + r) * img.width + x) * 3
            let d = r * width * 3
            for k in 0..<(width * 3) { out[d + k] = img.pixels[s + k] }
        }
        return RGBImage(width: width, height: height, pixels: out)
    }

    /// The canvas `outpaint` works on: `source` placed at the origin on a black
    /// `W` x `H` canvas, and the mask of everything that has to be synthesised.
    public static func canvas(source: RGBImage, width W: Int, height H: Int,
                              originX: Int, originY: Int) -> (image: RGBImage, hole: [Bool]) {
        var img = RGBImage(width: W, height: H)
        var hole = [Bool](repeating: true, count: W * H)
        for y in max(0, originY)..<min(H, originY + source.height) {
            for x in max(0, originX)..<min(W, originX + source.width) {
                img.setPixel(x: x, y: y, source.pixel(x: x - originX, y: y - originY))
                hole[y * W + x] = false
            }
        }
        return (img, hole)
    }

    // MARK: - Filling an arbitrary area

    /// Fills the pixels where `hole` is true (any shape: black borders, objects
    /// to remove, ...). Large images are synthesised at `maxWorkingSize` and the
    /// known pixels are returned unchanged.
    public static func inpaint(image: RGBImage, hole: [Bool],
                               options: Options = Options(),
                               guide guideProvider: GuideProvider? = nil,
                               progress: ((Double) -> Void)? = nil,
                               isCancelled: (() -> Bool)? = nil) throws -> RGBImage {
        let W = image.width, H = image.height
        precondition(hole.count == W * H, "mask size mismatch")
        guard hole.contains(true) else { progress?(1); return image }
        guard hole.contains(false) else { throw OutpaintError("Маска закриває все зображення — нема з чого домальовувати.") }

        // Working resolution: a working pixel is missing if any part of it is.
        let f = min(1.0, Double(options.maxWorkingSize) / Double(max(W, H)))
        let ww = max(1, Int((Double(W) * f).rounded()))
        let wh = max(1, Int((Double(H) * f).rounded()))
        let work: RGBImage
        let workHole: [Bool]
        if ww == W && wh == H {
            work = image
            workHole = hole
        } else {
            work = image.resized(width: ww, height: wh)
            workHole = resizeMask(hole, w: W, h: H, toW: ww, toH: wh)
        }
        guard workHole.contains(false) else { throw OutpaintError("Маска закриває все зображення — нема з чого домальовувати.") }

        let axis = axisPrior(hole: workHole, w: ww, h: wh)

        var guide: RGBImage? = nil
        var guideShare = 0.0
        if let provider = guideProvider {
            if isCancelled?() == true { throw OutpaintCancelled() }
            if let g = try provider(work, workHole), g.width == ww, g.height == wh {
                guide = g
                guideShare = 0.1
                progress?(guideShare)
            }
        }
        let share = guideShare
        var scaledProgress: ((Double) -> Void)? = nil
        if let progress {
            scaledProgress = { v in progress(share + (1 - share) * v) }
        }
        let filled = try complete(image: work, hole: workHole, axis: axis, guide: guide, options: options,
                                  progress: scaledProgress, isCancelled: isCancelled)

        var result = (ww == W && wh == H) ? filled : filled.resized(width: W, height: H)
        for i in 0..<(W * H) where !hole[i] {
            result.pixels[3 * i] = image.pixels[3 * i]
            result.pixels[3 * i + 1] = image.pixels[3 * i + 1]
            result.pixels[3 * i + 2] = image.pixels[3 * i + 2]
        }
        progress?(1)
        return result
    }

    /// Downscales a mask; a target pixel is in the hole if any source pixel it covers is.
    static func resizeMask(_ hole: [Bool], w: Int, h: Int, toW: Int, toH: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: toW * toH)
        let sx = Double(w) / Double(toW), sy = Double(h) / Double(toH)
        for y in 0..<h {
            let ty = min(toH - 1, Int(Double(y) / sy))
            for x in 0..<w where hole[y * w + x] {
                out[ty * toW + min(toW - 1, Int(Double(x) / sx))] = true
            }
        }
        return out
    }

    /// Positional prior for an arbitrary hole: a missing pixel whose nearest known
    /// pixel along its row is closer than along its column keeps to its row
    /// (weight on |dy|), otherwise to its column (weight on |dx|). Pixels with no
    /// known pixel in either their row or column get no prior.
    public static func axisPrior(hole: [Bool], w: Int, h: Int) -> [Float] {
        let inf = Int.max / 4
        var rowDist = [Int](repeating: inf, count: w * h)
        var colDist = [Int](repeating: inf, count: w * h)
        for y in 0..<h {
            var last = -inf
            for x in 0..<w {
                let i = y * w + x
                if !hole[i] { last = x } else if last > -inf { rowDist[i] = x - last }
            }
            last = inf
            for x in stride(from: w - 1, through: 0, by: -1) {
                let i = y * w + x
                if !hole[i] { last = x } else if last < inf { rowDist[i] = min(rowDist[i], last - x) }
            }
        }
        for x in 0..<w {
            var last = -inf
            for y in 0..<h {
                let i = y * w + x
                if !hole[i] { last = y } else if last > -inf { colDist[i] = y - last }
            }
            last = inf
            for y in stride(from: h - 1, through: 0, by: -1) {
                let i = y * w + x
                if !hole[i] { last = y } else if last < inf { colDist[i] = min(colDist[i], last - y) }
            }
        }
        var axis = [Float](repeating: 0, count: w * h * 2)
        for i in 0..<(w * h) where hole[i] {
            let r = rowDist[i], c = colDist[i]
            if r == inf && c == inf { continue }
            if r <= c { axis[2 * i] = 1 } else { axis[2 * i + 1] = 1 }
        }
        return axis
    }

    // MARK: - Image completion

    /// Fills the pixels where `hole` is true. `axis` holds two weights per pixel
    /// (for |dy| and |dx| between a target and its source patch); pass nil for none.
    /// `guide` (same size) is an optional rough estimate of the whole image.
    public static func complete(image: RGBImage, hole: [Bool], axis: [Float]? = nil,
                                guide: RGBImage? = nil,
                                options: Options = Options(),
                                progress: ((Double) -> Void)? = nil,
                                isCancelled: (() -> Bool)? = nil) throws -> RGBImage {
        let w0 = image.width, h0 = image.height
        precondition(hole.count == w0 * h0, "mask size mismatch")
        precondition(axis == nil || axis!.count == w0 * h0 * 2, "axis size mismatch")
        precondition(guide == nil || (guide!.width == w0 && guide!.height == h0), "guide size mismatch")
        guard hole.contains(true) else { return image }
        guard hole.contains(false) else {
            return guide ?? image
        }

        let R = options.patchRadius
        let P = 2 * R + 1
        let threads = options.threads > 0 ? options.threads : max(1, ProcessInfo.processInfo.activeProcessorCount)

        // Too small for patches: use the guide or smear the known colours outward.
        if w0 < P || h0 < P {
            var img = image.pixels
            if let guide {
                for i in 0..<(w0 * h0) where hole[i] {
                    for c in 0..<3 { img[3 * i + c] = guide.pixels[3 * i + c] }
                }
            } else {
                diffuseFill(&img, hole: hole, w: w0, h: h0)
            }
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

        // With a guide we start at the level matching the guide's resolution.
        var start = L - 1
        if guide != nil {
            start = 0
            while start < L - 1 && max(levels[start].w, levels[start].h) > options.guideResolution { start += 1 }
        }

        func iterations(_ li: Int) -> Int {
            if li == L - 1 && guide == nil { return options.coarseIterations }
            return li == 0 ? options.fineIterations : options.middleIterations
        }
        // Progress bookkeeping: cost ~ hole pixels x iterations.
        var totalCost = 0.0
        for li in 0...start {
            let holes = levels[li].hole.reduce(0) { $0 + ($1 ? 1 : 0) }
            totalCost += Double(holes) * Double(iterations(li) + 1)
        }
        var doneCost = 0.0

        var rng = SplitMix64(seed: options.seed)
        var prevNNF: [Int32]? = nil
        var prevW = 0, prevH = 0

        for li in stride(from: start, through: 0, by: -1) {
            var lv = levels[li]
            let w = lv.w, h = lv.h
            let holes = Double(lv.hole.reduce(0) { $0 + ($1 ? 1 : 0) })

            // Guide at this level's size.
            let levelGuide: [Float]? = guide.map { g in
                (g.width == w && g.height == h) ? g.pixels : g.resized(width: w, height: h).pixels
            }

            // Source candidates (patch entirely known) and targets (patch touches the hole).
            let sets = patchSets(hole: lv.hole, w: w, h: h, R: R)
            if sets.validList.isEmpty || sets.targets.isEmpty || w < P || h < P {
                if let lg = levelGuide {
                    for i in 0..<(w * h) where lv.hole[i] {
                        for c in 0..<3 { lv.img[3 * i + c] = lg[3 * i + c] }
                    }
                } else {
                    diffuseFill(&lv.img, hole: lv.hole, w: w, h: h)
                }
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
                vote(img: &lv.img, hole: lv.hole, isTarget: sets.isTarget, w: w, h: h, R: R,
                     targets: sets.targets, nnf: nnf, dist: dist, percentile: nil, threads: threads)
            } else {
                // First level: start every target from the nearest fully known
                // patch (clamped into the known area), a coherent "continue the
                // edge" guess that keeps structures in phase; EM refines it.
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
                if let lg = levelGuide {
                    // The guide is the initial estimate of the missing area.
                    for i in 0..<(w * h) where lv.hole[i] {
                        for c in 0..<3 { lv.img[3 * i + c] = lg[3 * i + c] }
                    }
                } else {
                    diffuseFill(&lv.img, hole: lv.hole, w: w, h: h)
                    vote(img: &lv.img, hole: lv.hole, isTarget: sets.isTarget, w: w, h: h, R: R,
                         targets: sets.targets, nnf: nnf, dist: dist, percentile: nil, threads: threads)
                }
            }
            doneCost += holes
            progress?(min(1, doneCost / totalCost))

            // Anchor the coarse levels to the guide.
            let anchored = levelGuide != nil && li >= start - (options.guideLevels - 1)
            let beta: Float = anchored ? options.guideWeight : 0
            let chunks = makeChunks(targets: sets.targets, w: w, threads: threads)

            let em = iterations(li)
            for e in 0..<em {
                if isCancelled?() == true { throw OutpaintCancelled() }
                patchMatch(img: lv.img, guide: anchored ? levelGuide : nil, beta: beta,
                           w: w, h: h, R: R, valid: sets.valid, isTarget: sets.isTarget,
                           targets: sets.targets, chunks: chunks, nnf: &nnf, dist: &dist,
                           iterations: li > 0 ? 4 : 2, ax: ax, lam: lam,
                           seed: rng.next(), firstForward: e % 2 == 0)
                vote(img: &lv.img, hole: lv.hole, isTarget: sets.isTarget, w: w, h: h, R: R,
                     targets: sets.targets, nnf: nnf, dist: dist,
                     percentile: options.votePercentile, threads: threads)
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
    static func patchDistance(_ img: UnsafePointer<Float>, guide: UnsafePointer<Float>?, beta: Float,
                              w: Int, R: Int, t: Int, s: Int, limit: Float) -> Float {
        var d: Float = 0
        let rowLen = (2 * R + 1) * 3
        var tRow = (t - R * w - R) * 3
        var sRow = (s - R * w - R) * 3
        let rowStep = w * 3
        if let g = guide {
            for _ in 0...(2 * R) {
                for k in 0..<rowLen {
                    let sv = img[sRow + k]
                    let e = img[tRow + k] - sv
                    let q = g[tRow + k] - sv
                    d += e * e + beta * q * q
                }
                if d >= limit { return d }
                tRow += rowStep
                sRow += rowStep
            }
        } else {
            for _ in 0...(2 * R) {
                for k in 0..<rowLen {
                    let e = img[tRow + k] - img[sRow + k]
                    d += e * e
                }
                if d >= limit { return d }
                tRow += rowStep
                sRow += rowStep
            }
        }
        return d
    }

    /// Splits the (row-major) target list into chunks of whole rows. Chunks are
    /// processed in two phases (even, then odd) so that neighbouring chunks never
    /// run concurrently; this keeps propagation across chunk borders race-free.
    static func makeChunks(targets: [Int32], w: Int, threads: Int) -> [Range<Int>] {
        let n = targets.count
        guard n > 0 else { return [] }
        let wanted = threads <= 1 ? 1 : min(4 * threads, max(1, n / 512))
        guard wanted > 1 else { return [0..<n] }
        let approx = max(1, n / wanted)
        var chunks: [Range<Int>] = []
        var start = 0
        while start < n {
            var end = min(n, start + approx)
            // Extend to the end of the current row.
            if end < n {
                let row = Int(targets[end - 1]) / w
                while end < n && Int(targets[end]) / w == row { end += 1 }
            }
            chunks.append(start..<end)
            start = end
        }
        return chunks
    }

    static func patchMatch(img: [Float], guide: [Float]?, beta: Float,
                           w: Int, h: Int, R: Int,
                           valid: [Bool], isTarget: [Bool], targets: [Int32], chunks: [Range<Int>],
                           nnf: inout [Int32], dist: inout [Float],
                           iterations: Int, ax: [Float], lam: Float,
                           seed: UInt64, firstForward: Bool) {
        let maxRadius = max(w, h)
        let guideArray = guide ?? []
        img.withUnsafeBufferPointer { imgBuf in
            guideArray.withUnsafeBufferPointer { gBuf in
                valid.withUnsafeBufferPointer { valid in
                    isTarget.withUnsafeBufferPointer { isTarget in
                        targets.withUnsafeBufferPointer { targets in
                            ax.withUnsafeBufferPointer { ax in
                                nnf.withUnsafeMutableBufferPointer { nnf in
                                    dist.withUnsafeMutableBufferPointer { dist in
                                        let ip = imgBuf.baseAddress!
                                        let gp: UnsafePointer<Float>? = guide == nil ? nil : gBuf.baseAddress

                                        func penalty(_ t: Int, _ ty: Int, _ tx: Int, _ s: Int) -> Float {
                                            let sy = s / w, sx = s % w
                                            return lam * (ax[2 * t] * Float(abs(ty - sy)) + ax[2 * t + 1] * Float(abs(tx - sx)))
                                        }

                                        // Distances for the current field (the image changed).
                                        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
                                            for k in chunks[c] {
                                                let t = Int(targets[k])
                                                let s = Int(nnf[t])
                                                dist[t] = patchDistance(ip, guide: gp, beta: beta, w: w, R: R,
                                                                        t: t, s: s, limit: .infinity)
                                                    + penalty(t, t / w, t % w, s)
                                            }
                                        }

                                        func runChunk(_ c: Int, iteration it: Int) {
                                            var rng = SplitMix64(seed: seed &+ UInt64(c) &* 0x9E37_79B9 &+ UInt64(it) &* 0x85EB_CA6B)
                                            let range = chunks[c]
                                            let forward = (it % 2 == 0) == firstForward
                                            let step = forward ? 1 : -1
                                            var k = forward ? range.lowerBound : range.upperBound - 1
                                            while k >= range.lowerBound && k < range.upperBound {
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
                                                    let d = patchDistance(ip, guide: gp, beta: beta, w: w, R: R,
                                                                          t: t, s: c, limit: bestD - p) + p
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

                                        let even = stride(from: 0, to: chunks.count, by: 2).map { $0 }
                                        let odd = stride(from: 1, to: chunks.count, by: 2).map { $0 }
                                        for it in 0..<iterations {
                                            for phase in [even, odd] where !phase.isEmpty {
                                                DispatchQueue.concurrentPerform(iterations: phase.count) { j in
                                                    runChunk(phase[j], iteration: it)
                                                }
                                            }
                                        }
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
    /// patches. `percentile == nil` means uniform weights. Parallel over rows.
    static func vote(img: inout [Float], hole: [Bool], isTarget: [Bool], w: Int, h: Int, R: Int,
                     targets: [Int32], nnf: [Int32], dist: [Float], percentile: Double?, threads: Int) {
        // Per-target weights.
        var weight = [Float](repeating: 0, count: w * h)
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
            let sigma2 = sample[idx] + 1e-6
            for t32 in targets {
                let t = Int(t32)
                // Floor keeps every pixel covered and avoids denormal sums.
                weight[t] = max(expf(-dist[t] / (2 * sigma2)), 1e-6)
            }
        } else {
            for t32 in targets { weight[Int(t32)] = 1 }
        }

        let src = img
        let blocks = max(1, min(h, threads * 4))
        let rowsPerBlock = (h + blocks - 1) / blocks
        src.withUnsafeBufferPointer { src in
            img.withUnsafeMutableBufferPointer { out in
                hole.withUnsafeBufferPointer { hole in
                    isTarget.withUnsafeBufferPointer { isTarget in
                        nnf.withUnsafeBufferPointer { nnf in
                            weight.withUnsafeBufferPointer { weight in
                                DispatchQueue.concurrentPerform(iterations: blocks) { b in
                                    let yStart = b * rowsPerBlock
                                    let yEnd = min(h, yStart + rowsPerBlock)
                                    if yStart >= yEnd { return }
                                    for y in yStart..<yEnd {
                                        for x in 0..<w {
                                            let p = y * w + x
                                            if !hole[p] { continue }
                                            var r: Float = 0, g: Float = 0, bl: Float = 0, ws: Float = 0
                                            for dy in -R...R {
                                                let cy = y - dy
                                                if cy < R || cy >= h - R { continue }
                                                for dx in -R...R {
                                                    let cx = x - dx
                                                    if cx < R || cx >= w - R { continue }
                                                    let t = cy * w + cx
                                                    if !isTarget[t] { continue }
                                                    let wt = weight[t]
                                                    let q = (Int(nnf[t]) + dy * w + dx) * 3
                                                    r += wt * src[q]
                                                    g += wt * src[q + 1]
                                                    bl += wt * src[q + 2]
                                                    ws += wt
                                                }
                                            }
                                            if ws > 0 {
                                                out[3 * p] = r / ws
                                                out[3 * p + 1] = g / ws
                                                out[3 * p + 2] = bl / ws
                                            }
                                        }
                                    }
                                }
                            }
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
