import Foundation

/// One layer of a Photoshop document: straight RGBA8 pixels placed at (left, top).
public struct PSDLayer {
    public var name: String
    public var left: Int
    public var top: Int
    public var width: Int
    public var height: Int
    public var rgba: [UInt8]
    public var hidden: Bool
    public var opacity: UInt8

    public init(name: String, left: Int = 0, top: Int = 0, width: Int, height: Int,
                rgba: [UInt8], hidden: Bool = false, opacity: UInt8 = 255) {
        precondition(rgba.count == width * height * 4, "layer pixel buffer size mismatch")
        self.name = name
        self.left = left
        self.top = top
        self.width = width
        self.height = height
        self.rgba = rgba
        self.hidden = hidden
        self.opacity = opacity
    }
}

/// Writes 8-bit RGB Photoshop documents with layers (PackBits-compressed).
public enum PSDWriter {

    /// - Parameters:
    ///   - composite: the flattened image, RGB8 (3 bytes per pixel).
    ///   - layers: bottom-most first.
    public static func write(width: Int, height: Int, composite: [UInt8], layers: [PSDLayer]) -> Data {
        precondition(composite.count == width * height * 3, "composite size mismatch")
        var w = Writer()

        // Header
        w.ascii("8BPS"); w.u16(1); w.zeros(6)
        w.u16(3); w.u32(height); w.u32(width); w.u16(8); w.u16(3)
        // Color mode data, image resources
        w.u32(0)
        w.u32(0)

        // Layer and mask information
        var info = Writer()
        info.u16(layers.count)
        var channelData: [[[UInt8]]] = []  // per layer, per channel: encoded bytes (compression + data)
        for layer in layers {
            let ids = [-1, 0, 1, 2]
            var encoded: [[UInt8]] = []
            for id in ids {
                let c = id == -1 ? 3 : id
                var plane = [UInt8](repeating: 0, count: layer.width * layer.height)
                for i in 0..<(layer.width * layer.height) { plane[i] = layer.rgba[4 * i + c] }
                encoded.append(encodeRLE(plane: plane, width: layer.width, height: layer.height))
            }
            channelData.append(encoded)

            info.u32(layer.top); info.u32(layer.left)
            info.u32(layer.top + layer.height); info.u32(layer.left + layer.width)
            info.u16(ids.count)
            for (k, id) in ids.enumerated() {
                info.u16(id & 0xFFFF)
                info.u32(encoded[k].count)
            }
            info.ascii("8BIM"); info.ascii("norm")
            info.u8(Int(layer.opacity)); info.u8(0)
            info.u8(layer.hidden ? 0x02 : 0x00); info.u8(0)

            var extra = Writer()
            extra.u32(0) // layer mask data
            extra.u32(0) // blending ranges
            // Pascal name (ASCII fallback), padded to a multiple of 4 incl. length byte.
            let ascii = Array(layer.name.unicodeScalars.map { $0.isASCII ? UInt8($0.value) : UInt8(ascii: "_") }.prefix(255))
            extra.u8(ascii.count); extra.bytes += ascii
            var nameLength = 1 + ascii.count
            while nameLength % 4 != 0 { extra.u8(0); nameLength += 1 }
            // Unicode name ('luni').
            let utf16 = Array(layer.name.utf16)
            var luni = Writer()
            luni.u32(utf16.count)
            for u in utf16 { luni.u16(Int(u)) }
            while luni.bytes.count % 4 != 0 { luni.u8(0) }
            extra.ascii("8BIM"); extra.ascii("luni"); extra.u32(luni.bytes.count); extra.bytes += luni.bytes

            info.u32(extra.bytes.count)
            info.bytes += extra.bytes
        }
        for layer in channelData { for ch in layer { info.bytes += ch } }
        if info.bytes.count % 2 != 0 { info.u8(0) }

        var section = Writer()
        section.u32(info.bytes.count)
        section.bytes += info.bytes
        section.u32(0) // global layer mask info
        w.u32(section.bytes.count)
        w.bytes += section.bytes

        // Composite image (RLE): all row byte counts first, then the rows.
        let n = width * height
        var planes: [[UInt8]] = [[UInt8](repeating: 0, count: n), [UInt8](repeating: 0, count: n), [UInt8](repeating: 0, count: n)]
        for i in 0..<n {
            planes[0][i] = composite[3 * i]; planes[1][i] = composite[3 * i + 1]; planes[2][i] = composite[3 * i + 2]
        }
        w.u16(1)
        var rows: [[UInt8]] = []
        rows.reserveCapacity(3 * height)
        for p in planes {
            for y in 0..<height { rows.append(packBits(Array(p[(y * width)..<((y + 1) * width)]))) }
        }
        for r in rows { w.u16(r.count) }
        for r in rows { w.bytes += r }
        return Data(w.bytes)
    }

    /// Channel data for a layer: compression (1 = RLE), row byte counts, rows.
    static func encodeRLE(plane: [UInt8], width: Int, height: Int) -> [UInt8] {
        var w = Writer()
        w.u16(1)
        var rows: [[UInt8]] = []
        rows.reserveCapacity(height)
        for y in 0..<height { rows.append(packBits(Array(plane[(y * width)..<((y + 1) * width)]))) }
        for r in rows { w.u16(r.count) }
        for r in rows { w.bytes += r }
        return w.bytes
    }

    /// PackBits: runs of 3+ equal bytes become repeats, the rest literals.
    static func packBits(_ row: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(row.count + row.count / 64 + 2)
        var i = 0
        let n = row.count
        while i < n {
            var run = 1
            while i + run < n && run < 128 && row[i + run] == row[i] { run += 1 }
            if run >= 3 {
                out.append(UInt8(bitPattern: Int8(1 - run)))
                out.append(row[i])
                i += run
                continue
            }
            // Literal until the next run of 3 (or 128 bytes).
            let start = i
            var len = 0
            while i < n && len < 128 {
                if i + 2 < n && row[i] == row[i + 1] && row[i] == row[i + 2] { break }
                i += 1
                len += 1
            }
            out.append(UInt8(len - 1))
            out.append(contentsOf: row[start..<(start + len)])
        }
        return out
    }

    struct Writer {
        var bytes: [UInt8] = []
        mutating func u8(_ v: Int) { bytes.append(UInt8(truncatingIfNeeded: v)) }
        mutating func u16(_ v: Int) { u8(v >> 8); u8(v) }
        mutating func u32(_ v: Int) { u16(v >> 16); u16(v) }
        mutating func ascii(_ s: String) { bytes.append(contentsOf: Array(s.utf8)) }
        mutating func zeros(_ n: Int) { bytes.append(contentsOf: [UInt8](repeating: 0, count: n)) }
    }
}
