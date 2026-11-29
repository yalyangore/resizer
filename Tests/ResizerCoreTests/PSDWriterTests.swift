import XCTest
@testable import ResizerCore

final class PSDWriterTests: XCTestCase {
    private func rgba(_ w: Int, _ h: Int, _ f: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w { let p = f(x, y); let i = 4 * (y * w + x); out[i] = p.0; out[i + 1] = p.1; out[i + 2] = p.2; out[i + 3] = p.3 } }
        return out
    }

    func testCompositeRoundTrip() throws {
        let w = 37, h = 11
        var comp = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { comp[3 * i] = UInt8(i % 256); comp[3 * i + 1] = 7; comp[3 * i + 2] = UInt8((i * 13) % 256) }
        let layer = PSDLayer(name: "Згенеровано", width: w, height: h, rgba: rgba(w, h) { x, y in (UInt8(x), UInt8(y), 0, 255) })
        let data = PSDWriter.write(width: w, height: h, composite: comp, layers: [layer])
        let img = try PSDReader.read(data)
        XCTAssertEqual(img.width, w); XCTAssertEqual(img.height, h)
        for i in 0..<(w * h) {
            XCTAssertEqual(img.rgba[4 * i], comp[3 * i])
            XCTAssertEqual(img.rgba[4 * i + 2], comp[3 * i + 2])
        }
    }

    /// The reader flattens layers when the composite is blank, which checks the layer records.
    func testLayersAreReadable() throws {
        let w = 20, h = 10
        let bottom = PSDLayer(name: "Generated", width: w, height: h, rgba: rgba(w, h) { _, _ in (10, 200, 30, 255) })
        let top = PSDLayer(name: "Оригінал", left: 5, top: 2, width: 6, height: 4,
                           rgba: rgba(6, 4) { _, _ in (250, 0, 0, 255) })
        let hidden = PSDLayer(name: "Mask", width: w, height: h, rgba: rgba(w, h) { _, _ in (255, 255, 255, 255) }, hidden: true)
        let white = [UInt8](repeating: 255, count: w * h * 3)
        let img = try PSDReader.read(PSDWriter.write(width: w, height: h, composite: white, layers: [bottom, top, hidden]))
        func px(_ x: Int, _ y: Int) -> [UInt8] { let i = 4 * (y * w + x); return Array(img.rgba[i..<(i + 3)]) }
        XCTAssertEqual(px(0, 0), [10, 200, 30])
        XCTAssertEqual(px(6, 3), [250, 0, 0])
        XCTAssertEqual(px(19, 9), [10, 200, 30], "hidden layer must not show")
    }

    func testPackBitsRoundTrip() throws {
        let rows: [[UInt8]] = [[], [1], [1, 1], [1, 1, 1], Array(repeating: 9, count: 300),
                               (0..<300).map { UInt8($0 % 7) }, [1, 2, 2, 2, 3, 3, 4, 4, 4, 4, 5]]
        for r in rows {
            XCTAssertEqual(try PSDReader.unpackBits(PSDWriter.packBits(r), expected: r.count), r)
        }
    }
}
