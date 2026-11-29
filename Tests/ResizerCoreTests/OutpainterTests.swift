import XCTest
@testable import ResizerCore

final class OutpainterTests: XCTestCase {

    private func noiseImage(_ w: Int, _ h: Int, seed: UInt64 = 42) -> RGBImage {
        var rng = SplitMix64(seed: seed)
        var img = RGBImage(width: w, height: h)
        for i in 0..<img.pixels.count { img.pixels[i] = Float(rng.next() % 256) }
        return img
    }

    func testKnownPixelsArePreservedAndSizeIsCorrect() throws {
        let src = noiseImage(60, 40)
        let out = try Outpainter.outpaint(source: src, canvasWidth: 100, canvasHeight: 50,
                                          originX: 20, originY: 5)
        XCTAssertEqual(out.width, 100)
        XCTAssertEqual(out.height, 50)
        for y in 0..<40 {
            for x in 0..<60 {
                let a = src.pixel(x: x, y: y), b = out.pixel(x: x + 20, y: y + 5)
                XCTAssertEqual(a.0, b.0); XCTAssertEqual(a.1, b.1); XCTAssertEqual(a.2, b.2)
            }
        }
        // Filled pixels stay within the source colour range.
        for v in out.pixels { XCTAssert(v.isFinite && v >= -0.01 && v <= 255.01, "out of range: \(v)") }
    }

    func testSolidColourExtendsAsSolidColour() throws {
        let src = RGBImage(width: 50, height: 50, fill: (200, 100, 50))
        let out = try Outpainter.outpaint(source: src, canvasWidth: 120, canvasHeight: 70,
                                          originX: 35, originY: 10)
        for y in 0..<out.height {
            for x in 0..<out.width {
                let p = out.pixel(x: x, y: y)
                XCTAssertEqual(p.0, 200, accuracy: 0.5)
                XCTAssertEqual(p.1, 100, accuracy: 0.5)
                XCTAssertEqual(p.2, 50, accuracy: 0.5)
            }
        }
    }

    /// Horizontal bands should continue into side extensions row by row.
    func testHorizontalBandsContinueSideways() throws {
        let w = 80, h = 96
        var src = RGBImage(width: w, height: h)
        let colours: [(Float, Float, Float)] = [(230, 40, 40), (40, 200, 60), (30, 60, 220), (240, 220, 30)]
        for y in 0..<h {
            for x in 0..<w { src.setPixel(x: x, y: y, colours[(y / 12) % colours.count]) }
        }
        let out = try Outpainter.outpaint(source: src, canvasWidth: 160, canvasHeight: h,
                                          originX: 40, originY: 0)
        var err: Float = 0
        var n: Float = 0
        for y in 0..<h {
            let c = colours[(y / 12) % colours.count]
            for x in Array(0..<40) + Array(120..<160) {
                let p = out.pixel(x: x, y: y)
                err += abs(p.0 - c.0) + abs(p.1 - c.1) + abs(p.2 - c.2)
                n += 3
            }
        }
        XCTAssertLessThan(err / n, 12, "bands did not continue (mean abs error \(err / n))")
    }

    /// Vertical stripes should continue into top/bottom extensions column by column.
    func testVerticalStripesContinueUpAndDown() throws {
        let w = 96, h = 60
        var src = RGBImage(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float = (x / 8) % 2 == 0 ? 20 : 235
                src.setPixel(x: x, y: y, (v, v, v))
            }
        }
        let out = try Outpainter.outpaint(source: src, canvasWidth: w, canvasHeight: 140,
                                          originX: 0, originY: 40)
        var err: Float = 0
        var n: Float = 0
        for y in Array(0..<40) + Array(100..<140) {
            for x in 0..<w {
                let v: Float = (x / 8) % 2 == 0 ? 20 : 235
                err += abs(out.pixel(x: x, y: y).0 - v)
                n += 1
            }
        }
        XCTAssertLessThan(err / n, 15, "stripes did not continue (mean abs error \(err / n))")
    }

    func testLargeCanvasUsesWorkingResolution() throws {
        let src = RGBImage(width: 300, height: 200, fill: (10, 20, 30))
        var opts = Outpainter.Options()
        opts.maxWorkingSize = 128
        let out = try Outpainter.outpaint(source: src, canvasWidth: 500, canvasHeight: 220,
                                          originX: 100, originY: 10, options: opts)
        XCTAssertEqual(out.width, 500)
        XCTAssertEqual(out.height, 220)
        XCTAssertEqual(out.pixel(x: 0, y: 0).2, 30, accuracy: 0.5)
        XCTAssertEqual(out.pixel(x: 499, y: 219).0, 10, accuracy: 0.5)
    }

    func testNothingToFillReturnsSource() throws {
        let src = noiseImage(30, 20)
        let out = try Outpainter.outpaint(source: src, canvasWidth: 30, canvasHeight: 20,
                                          originX: 0, originY: 0)
        XCTAssertEqual(out, src)
    }

    func testTinySourceStillWorks() throws {
        let src = RGBImage(width: 3, height: 2, fill: (1, 2, 3))
        let out = try Outpainter.outpaint(source: src, canvasWidth: 40, canvasHeight: 30,
                                          originX: 10, originY: 10)
        XCTAssertEqual(out.pixel(x: 0, y: 0).2, 3, accuracy: 0.5)
    }

    func testCancellation() {
        let src = noiseImage(120, 80)
        XCTAssertThrowsError(try Outpainter.outpaint(source: src, canvasWidth: 240, canvasHeight: 80,
                                                     originX: 60, originY: 0,
                                                     isCancelled: { true })) { error in
            XCTAssertTrue(error is OutpaintCancelled)
        }
    }

    func testProgressIsMonotonicAndFinishes() throws {
        let src = noiseImage(80, 60)
        var values: [Double] = []
        _ = try Outpainter.outpaint(source: src, canvasWidth: 160, canvasHeight: 60,
                                    originX: 40, originY: 0, progress: { values.append($0) })
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values.last ?? 0, 1, accuracy: 1e-9)
        for (a, b) in zip(values, values.dropFirst()) { XCTAssertLessThanOrEqual(a, b + 1e-9) }
    }

    func testDeterministic() throws {
        let src = noiseImage(64, 48)
        let a = try Outpainter.outpaint(source: src, canvasWidth: 100, canvasHeight: 48, originX: 18, originY: 0)
        let b = try Outpainter.outpaint(source: src, canvasWidth: 100, canvasHeight: 48, originX: 18, originY: 0)
        XCTAssertEqual(a, b)
    }

    func testResizeKeepsFlatColourAndSize() {
        let img = RGBImage(width: 37, height: 23, fill: (90, 120, 150))
        for (w, h) in [(10, 7), (80, 50), (37, 60), (5, 23)] {
            let r = img.resized(width: w, height: h)
            XCTAssertEqual(r.width, w)
            XCTAssertEqual(r.height, h)
            for i in stride(from: 0, to: r.pixels.count, by: 3) {
                XCTAssertEqual(r.pixels[i], 90, accuracy: 1e-3)
                XCTAssertEqual(r.pixels[i + 2], 150, accuracy: 1e-3)
            }
        }
    }

    func testRGBARoundTrip() {
        let src = noiseImage(7, 5)
        let back = RGBImage(width: 7, height: 5, rgba: src.rgbaBytes())
        XCTAssertEqual(back, src)
    }
}
