import XCTest
@testable import ResizerCore

/// Builds small Photoshop files per the published file-format specification.
private struct PSDWriter {
    var bytes: [UInt8] = []
    mutating func u8(_ v: Int) { bytes.append(UInt8(truncatingIfNeeded: v)) }
    mutating func u16(_ v: Int) { u8(v >> 8); u8(v) }
    mutating func u32(_ v: Int) { u16(v >> 16); u16(v) }
    mutating func u64(_ v: Int) { u32(v >> 32); u32(v) }
    mutating func raw(_ s: String) { bytes.append(contentsOf: Array(s.utf8)) }

    static func packBits(_ row: [UInt8]) -> [UInt8] {
        // Simple encoder: runs of equal bytes as repeats, the rest as literals.
        var out: [UInt8] = []
        var i = 0
        while i < row.count {
            var run = 1
            while i + run < row.count && run < 128 && row[i + run] == row[i] { run += 1 }
            if run >= 2 {
                out.append(UInt8(bitPattern: Int8(1 - run)))
                out.append(row[i])
                i += run
            } else {
                var lit = 1
                while i + lit < row.count && lit < 128 && !(i + lit + 1 < row.count && row[i + lit] == row[i + lit + 1]) { lit += 1 }
                out.append(UInt8(lit - 1))
                out.append(contentsOf: row[i..<(i + lit)])
                i += lit
            }
        }
        return out
    }

    /// `planes`: per channel, row-major samples already in the file's depth encoding.
    static func document(width: Int, height: Int, depth: Int, mode: Int, planes: [[UInt8]],
                         rle: Bool, psb: Bool = false, palette: [UInt8] = [], layerSection: [UInt8] = []) -> Data {
        var w = PSDWriter()
        w.raw("8BPS"); w.u16(psb ? 2 : 1); w.bytes += [UInt8](repeating: 0, count: 6)
        w.u16(planes.count); w.u32(height); w.u32(width); w.u16(depth); w.u16(mode)
        w.u32(palette.count); w.bytes += palette
        w.u32(0) // image resources
        if psb { w.u64(layerSection.count) } else { w.u32(layerSection.count) }
        w.bytes += layerSection
        let rowBytes = depth == 1 ? (width + 7) / 8 : width * depth / 8
        if rle {
            w.u16(1)
            var rows: [[UInt8]] = []
            for p in planes { for y in 0..<height { rows.append(packBits(Array(p[(y * rowBytes)..<((y + 1) * rowBytes)]))) } }
            for r in rows { if psb { w.u32(r.count) } else { w.u16(r.count) } }
            for r in rows { w.bytes += r }
        } else {
            w.u16(0)
            for p in planes { w.bytes += p }
        }
        return Data(w.bytes)
    }
}

final class PSDReaderTests: XCTestCase {
    let W = 5, H = 3

    private func rgbPlanes() -> [[UInt8]] {
        var r = [UInt8](), g = [UInt8](), b = [UInt8]()
        for y in 0..<H { for x in 0..<W { r.append(UInt8(x * 50)); g.append(UInt8(y * 100)); b.append(200) } }
        return [r, g, b]
    }

    private func check(_ img: PSDImage, x: Int, y: Int, _ rgb: (UInt8, UInt8, UInt8), file: StaticString = #filePath, line: UInt = #line) {
        let i = (y * img.width + x) * 4
        XCTAssertEqual(img.rgba[i], rgb.0, file: file, line: line)
        XCTAssertEqual(img.rgba[i + 1], rgb.1, file: file, line: line)
        XCTAssertEqual(img.rgba[i + 2], rgb.2, file: file, line: line)
    }

    func testRGB8RawAndRLE() throws {
        for rle in [false, true] {
            let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 8, mode: 3, planes: rgbPlanes(), rle: rle))
            XCTAssertEqual(img.width, W); XCTAssertEqual(img.height, H)
            check(img, x: 0, y: 0, (0, 0, 200))
            check(img, x: 4, y: 2, (200, 200, 200))
            check(img, x: 2, y: 1, (100, 100, 200))
        }
    }

    func testPSBWithRLE() throws {
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 8, mode: 3, planes: rgbPlanes(), rle: true, psb: true))
        check(img, x: 3, y: 2, (150, 200, 200))
    }

    func testRGB16Bit() throws {
        let planes: [[UInt8]] = rgbPlanes().map { p in p.flatMap { v -> [UInt8] in [v, 0x7F] } }
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 16, mode: 3, planes: planes, rle: false))
        check(img, x: 1, y: 1, (50, 100, 200))
    }

    func testGrayscaleWithExtraAlphaChannel() throws {
        let gray = (0..<(W * H)).map { UInt8($0 * 10) }
        let alpha = [UInt8](repeating: 255, count: W * H)
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 8, mode: 1, planes: [gray, alpha], rle: true))
        check(img, x: 2, y: 1, (70, 70, 70))
    }

    func testCMYK() throws {
        // Stored inverted: 255 = no ink. Pure cyan = C ink 100% -> stored 0.
        let n = W * H
        let planes: [[UInt8]] = [[UInt8](repeating: 0, count: n), [UInt8](repeating: 255, count: n),
                                 [UInt8](repeating: 255, count: n), [UInt8](repeating: 255, count: n)]
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 8, mode: 4, planes: planes, rle: false))
        check(img, x: 0, y: 0, (0, 255, 255))
    }

    func testIndexed() throws {
        var palette = [UInt8](repeating: 0, count: 768)
        palette[7] = 10; palette[256 + 7] = 20; palette[512 + 7] = 30
        let idx = [UInt8](repeating: 7, count: W * H)
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 8, mode: 2, planes: [idx], rle: false, palette: palette))
        check(img, x: 4, y: 0, (10, 20, 30))
    }

    func testBitmap1Bit() throws {
        // Row of 5 pixels -> 1 byte per row; 1 = black.
        let rows: [UInt8] = [0b1010_0000, 0, 0b1111_1000]
        let img = try PSDReader.read(PSDWriter.document(width: W, height: H, depth: 1, mode: 0, planes: [rows], rle: false))
        check(img, x: 0, y: 0, (0, 0, 0))
        check(img, x: 1, y: 0, (255, 255, 255))
        check(img, x: 3, y: 1, (255, 255, 255))
        check(img, x: 4, y: 2, (0, 0, 0))
    }

    /// Without "Maximize Compatibility" the composite is blank; layers are flattened.
    func testBlankCompositeFallsBackToLayers() throws {
        var s = PSDWriter()
        // Layer info
        var info = PSDWriter()
        info.u16(2) // two layers, bottom first
        // Layer 1: full canvas red, opaque, no alpha channel
        func record(_ w: inout PSDWriter, top: Int, left: Int, bottom: Int, right: Int, channels: [(Int, Int)], opacity: Int, hidden: Bool) {
            w.u32(top); w.u32(left); w.u32(bottom); w.u32(right)
            w.u16(channels.count)
            for (id, len) in channels { w.u16(id & 0xFFFF); w.u32(len) }
            w.raw("8BIM"); w.raw("norm"); w.u8(opacity); w.u8(0); w.u8(hidden ? 2 : 0); w.u8(0)
            w.u32(4); w.u32(0) // extra data: empty mask length
        }
        let n = W * H
        record(&info, top: 0, left: 0, bottom: H, right: W, channels: [(0, n + 2), (1, n + 2), (2, n + 2)], opacity: 255, hidden: false)
        // Layer 2: 2x1 blue patch at (1,1) with 50% opacity
        record(&info, top: 1, left: 1, bottom: 2, right: 3, channels: [(-1, 4), (0, 4), (1, 4), (2, 4)], opacity: 128, hidden: false)
        // Channel data, layer 1 (raw)
        for v in [200, 0, 0] { info.u16(0); info.bytes += [UInt8](repeating: UInt8(v), count: n) }
        // Channel data, layer 2 (raw): alpha, r, g, b
        for v in [255, 0, 0, 255] { info.u16(0); info.bytes += [UInt8](repeating: UInt8(v), count: 2) }
        s.u32(info.bytes.count); s.bytes += info.bytes
        s.u32(0) // global mask info
        let white = [UInt8](repeating: 255, count: n)
        let data = PSDWriter.document(width: W, height: H, depth: 8, mode: 3, planes: [white, white, white],
                                      rle: false, layerSection: s.bytes)
        let img = try PSDReader.read(data)
        check(img, x: 0, y: 0, (200, 0, 0))
        // 50% blue over red: (100, 0, 128)
        let i = (1 * W + 1) * 4
        XCTAssertEqual(Int(img.rgba[i]), 100, accuracy: 1)
        XCTAssertEqual(Int(img.rgba[i + 2]), 128, accuracy: 1)
        XCTAssertEqual(img.rgba[i + 3], 255)
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try PSDReader.read(Data("hello".utf8)))
        XCTAssertFalse(PSDReader.isPSD(Data("GIF89a".utf8)))
        var truncated = PSDWriter.document(width: W, height: H, depth: 8, mode: 3, planes: rgbPlanes(), rle: true)
        truncated.removeLast(5)
        XCTAssertThrowsError(try PSDReader.read(truncated))
    }

    func testUnpackBits() throws {
        // Literal 3 bytes, then a run of 4 x 0xAA, then a no-op (-128).
        let packed: [UInt8] = [2, 1, 2, 3, 0xFD, 0xAA, 0x80]
        XCTAssertEqual(try PSDReader.unpackBits(packed, expected: 7), [1, 2, 3, 0xAA, 0xAA, 0xAA, 0xAA])
        let row: [UInt8] = [5, 5, 5, 1, 2, 3, 9, 9]
        XCTAssertEqual(try PSDReader.unpackBits(PSDWriter.packBits(row), expected: row.count), row)
    }
}
