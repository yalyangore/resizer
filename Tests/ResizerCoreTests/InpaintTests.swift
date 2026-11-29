import XCTest
@testable import ResizerCore

final class InpaintTests: XCTestCase {

    /// The screenshot case: a picture in the lower middle of a black canvas.
    private func letterboxed() -> (img: RGBImage, rgba: [UInt8], picture: (x0: Int, y0: Int, x1: Int, y1: Int)) {
        let w = 120, h = 120
        let pic = (x0: 22, y0: 45, x1: 98, y1: 120)
        var img = RGBImage(width: w, height: h)
        for y in pic.y0..<pic.y1 {
            for x in pic.x0..<pic.x1 {
                // Horizontal colour bands, plus a dark (but not black-border) blob inside.
                let band: (Float, Float, Float) = (y / 10) % 2 == 0 ? (230, 120, 40) : (200, 60, 120)
                let inBlob = abs(x - 60) < 4 && abs(y - 80) < 4
                img.setPixel(x: x, y: y, inBlob ? (5, 5, 5) : band)
            }
        }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) { for c in 0..<3 { rgba[4 * i + c] = UInt8(img.pixels[3 * i + c]) } }
        return (img, rgba, pic)
    }

    func testBorderBackgroundFindsMarginsButNotInnerDarkAreas() {
        let (img, rgba, pic) = letterboxed()
        let mask = MaskOps.borderBackground(rgba: rgba, w: img.width, h: img.height, grow: 0)
        XCTAssertTrue(mask[0])                                   // top-left margin
        XCTAssertTrue(mask[10 * img.width + 60])                 // top margin
        XCTAssertTrue(mask[100 * img.width + 5])                 // left margin
        XCTAssertFalse(mask[80 * img.width + 60], "dark blob inside the picture must stay")
        XCTAssertFalse(mask[pic.y0 * img.width + pic.x0])
    }

    func testDilate() {
        var m = [Bool](repeating: false, count: 25)
        m[12] = true // centre of 5x5
        let d = MaskOps.dilate(m, w: 5, h: 5, radius: 1)
        XCTAssertEqual(d.filter { $0 }.count, 9)
        XCTAssertTrue(d[6]); XCTAssertTrue(d[18]); XCTAssertFalse(d[0])
    }

    func testAxisPriorPicksRowOrColumn() {
        // 6x4: known block at columns 2...3, rows 2...3; everything else missing.
        let w = 6, h = 4
        var hole = [Bool](repeating: true, count: w * h)
        for y in 2..<4 { for x in 2..<4 { hole[y * w + x] = false } }
        let ax = Outpainter.axisPrior(hole: hole, w: w, h: h)
        XCTAssertEqual(ax[2 * (3 * w + 0)], 1)      // left of the block: keep row
        XCTAssertEqual(ax[2 * (0 * w + 2) + 1], 1)  // above the block: keep column
        XCTAssertEqual(ax[2 * 0], 0); XCTAssertEqual(ax[2 * 0 + 1], 0) // corner: none
    }

    func testInpaintFillsMarginsAndKeepsPicture() throws {
        let (img, rgba, pic) = letterboxed()
        let mask = MaskOps.borderBackground(rgba: rgba, w: img.width, h: img.height)
        let out = try Outpainter.inpaint(image: img, hole: mask)
        XCTAssertEqual(out.width, img.width)
        // Known pixels untouched.
        for i in 0..<(img.width * img.height) where !mask[i] {
            XCTAssertEqual(out.pixels[3 * i], img.pixels[3 * i])
        }
        // The left margin continues the bands row by row (no black left).
        var err: Float = 0, n: Float = 0
        for y in (pic.y0 + 3)..<pic.y1 {
            let want = img.pixel(x: pic.x0 + 3, y: y)
            for x in 0..<(pic.x0 - 3) {
                let p = out.pixel(x: x, y: y)
                err += abs(p.0 - want.0) + abs(p.1 - want.1) + abs(p.2 - want.2)
                n += 3
            }
        }
        XCTAssertLessThan(err / n, 25, "left margin should continue the bands (err \(err / n))")
        // The top margin is no longer black.
        let top = out.pixel(x: 60, y: 5)
        XCTAssertGreaterThan(top.0 + top.1 + top.2, 150)
    }

    func testInpaintSmallInteriorHole() throws {
        var img = RGBImage(width: 64, height: 64, fill: (40, 160, 90))
        var hole = [Bool](repeating: false, count: 64 * 64)
        for y in 28..<36 { for x in 28..<36 { hole[y * 64 + x] = true; img.setPixel(x: x, y: y, (255, 0, 0)) } }
        let out = try Outpainter.inpaint(image: img, hole: hole)
        XCTAssertEqual(out.pixel(x: 31, y: 31).1, 160, accuracy: 1)
    }

    func testInpaintWorkingResolution() throws {
        var img = RGBImage(width: 300, height: 200, fill: (10, 20, 30))
        var hole = [Bool](repeating: false, count: 300 * 200)
        for y in 0..<40 { for x in 0..<300 { hole[y * 300 + x] = true; img.setPixel(x: x, y: y, (0, 0, 0)) } }
        var opts = Outpainter.Options()
        opts.maxWorkingSize = 100
        let out = try Outpainter.inpaint(image: img, hole: hole, options: opts)
        XCTAssertEqual(out.pixel(x: 150, y: 5).2, 30, accuracy: 1)
        XCTAssertEqual(out.pixel(x: 150, y: 150).2, 30, accuracy: 0.001)
    }

    func testFullMaskIsRejected() {
        let img = RGBImage(width: 10, height: 10)
        XCTAssertThrowsError(try Outpainter.inpaint(image: img, hole: [Bool](repeating: true, count: 100)))
    }
}

final class CompositeTests: XCTestCase {
    func testResampleMaskBothWays() {
        var m = [Bool](repeating: false, count: 100)
        m[55] = true // (5,5) in 10x10
        let small = MaskOps.resample(m, w: 10, h: 10, toW: 3, toH: 3)
        XCTAssertEqual(small.filter { $0 }.count, 1)
        XCTAssertTrue(small[1 * 3 + 1])
        let big = MaskOps.resample(m, w: 10, h: 10, toW: 20, toH: 20)
        XCTAssertEqual(big.filter { $0 }.count, 4)
        XCTAssertTrue(big[10 * 20 + 10])
    }

    func testCompositeKeepsKnownAndRemovesToneShift() {
        // Base: grey 100 everywhere it is known; the fill came back 30 brighter.
        let w = 64, h = 32
        var hole = [Bool](repeating: false, count: w * h)
        for y in 0..<h { for x in 40..<w { hole[y * w + x] = true } }
        var base = RGBImage(width: w, height: h, fill: (100, 100, 100))
        for y in 0..<h { for x in 40..<w { base.setPixel(x: x, y: y, (0, 0, 0)) } }
        let fill = RGBImage(width: 32, height: 16, fill: (130, 130, 130)) // smaller: gets resized
        let out = MaskOps.composite(base: base, fill: fill, hole: hole)
        XCTAssertEqual(out.pixel(x: 10, y: 10).0, 100)          // known: exact
        XCTAssertEqual(out.pixel(x: 41, y: 16).0, 100, accuracy: 2) // seam: matched
        XCTAssertEqual(out.pixel(x: 63, y: 16).0, 100, accuracy: 4) // offset spreads over the hole
    }

    /// A generator that brightens everything (including its copy of the original)
    /// must be brought back to the original's tones.
    func testCompositeUndoesGlobalBrightening() {
        let w = 80, h = 60
        var base = RGBImage(width: w, height: h)
        var fill = RGBImage(width: w, height: h)
        var hole = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let v = Float(40 + (x * 3) % 120)            // texture 40...157
                let inHole = y < 20
                hole[y * w + x] = inHole
                base.setPixel(x: x, y: y, inHole ? (0, 0, 0) : (v, v * 0.8, v * 0.5))
                // Washed out: lighter and lower contrast.
                fill.setPixel(x: x, y: y, (60 + v * 0.8, 60 + v * 0.8 * 0.8, 60 + v * 0.8 * 0.5))
            }
        }
        let out = MaskOps.composite(base: base, fill: fill, hole: hole)
        var err: Float = 0
        for y in 0..<15 {
            for x in 0..<w {
                let v = Float(40 + (x * 3) % 120)
                err += abs(out.pixel(x: x, y: y).0 - v)
            }
        }
        XCTAssertLessThan(err / Float(15 * w), 4, "generated area should get the original's tones back")
        // Deep inside the original nothing changes.
        XCTAssertEqual(out.pixel(x: 10, y: 50).0, base.pixel(x: 10, y: 50).0)
    }

    /// A tone step between the original and the generated content right at the
    /// border must disappear (Poisson blending), while known pixels deeper in stay exact.
    func testCompositeRemovesSeamStep() {
        let w = 80, h = 40
        var base = RGBImage(width: w, height: h)
        var fill = RGBImage(width: w, height: h)
        var hole = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let v = Float(60 + 2 * min(x, 39))
                if x >= 40 {
                    hole[y * w + x] = true
                    fill.setPixel(x: x, y: y, (120, 120, 120))    // generated: darker than the border
                } else {
                    base.setPixel(x: x, y: y, (v, v, v))
                    fill.setPixel(x: x, y: y, (v, v, v))
                }
            }
        }
        let out = MaskOps.composite(base: base, fill: fill, hole: hole)
        let border = out.pixel(x: 39, y: 20).0
        let inside = out.pixel(x: 40, y: 20).0
        XCTAssertLessThan(abs(inside - border), 6, "no visible step at the border (\(border) vs \(inside))")
        XCTAssertEqual(out.pixel(x: 5, y: 20).0, base.pixel(x: 5, y: 20).0)
    }

    func testCanvasPlacement() {
        let src = RGBImage(width: 2, height: 2, fill: (9, 9, 9))
        let (img, hole) = Outpainter.canvas(source: src, width: 4, height: 3, originX: 1, originY: 1)
        XCTAssertEqual(hole.filter { !$0 }.count, 4)
        XCTAssertEqual(img.pixel(x: 2, y: 2).0, 9)
        XCTAssertTrue(hole[0])
    }
}
