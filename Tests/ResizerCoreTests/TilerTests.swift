import XCTest
@testable import ResizerCore

final class TilerTests: XCTestCase {
    /// With a nearest-neighbour "model" the tiled result must equal a plain
    /// nearest-neighbour upscale exactly (tiles, padding and blending are seamless).
    func testTiledNearestUpscaleMatchesDirect() throws {
        var img = RGBImage(width: 50, height: 23)
        for i in 0..<img.pixels.count { img.pixels[i] = Float((i * 37) % 251) }
        let scale = 3
        let nearest: (RGBImage) -> RGBImage = { t in
            var o = RGBImage(width: t.width * scale, height: t.height * scale)
            for y in 0..<o.height { for x in 0..<o.width { o.setPixel(x: x, y: y, t.pixel(x: x / scale, y: y / scale)) } }
            return o
        }
        var calls = 0
        let out = try Tiler.upscale(img, scale: scale, tile: 16, overlap: 3) { t in calls += 1; return nearest(t) }
        XCTAssertGreaterThan(calls, 1)
        let want = nearest(img)
        XCTAssertEqual(out.width, want.width)
        for i in 0..<out.pixels.count { XCTAssertEqual(out.pixels[i], want.pixels[i], accuracy: 1e-3) }
    }

    func testSingleTileForSmallImage() throws {
        let img = RGBImage(width: 5, height: 4, fill: (1, 2, 3))
        var calls = 0
        let out = try Tiler.upscale(img, scale: 2, tile: 16, overlap: 2) { t in
            calls += 1
            return t.resized(width: t.width * 2, height: t.height * 2)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(out.width, 10)
        XCTAssertEqual(out.pixel(x: 9, y: 7).2, 3, accuracy: 1e-3)
    }
}
