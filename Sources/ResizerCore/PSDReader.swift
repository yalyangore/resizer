import Foundation

/// A decoded Photoshop document: straight (non-premultiplied) 8-bit RGBA.
public struct PSDImage: Equatable {
    public let width: Int
    public let height: Int
    public var rgba: [UInt8]
    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }
}

public struct PSDError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Reads Photoshop documents (.psd and the large-document .psb format).
///
/// Uses the flattened composite image that Photoshop stores in the file.
/// When the composite is empty (documents saved without "Maximize Compatibility")
/// the visible 8-bit layers are flattened instead (normal blending, layer opacity).
///
/// Supported: Bitmap, Grayscale, Indexed, RGB, CMYK, Duotone (as grayscale) and
/// Multichannel (first channel); 1/8/16/32 bits; raw and RLE (PackBits) data.
public enum PSDReader {

    public static func isPSD(_ data: Data) -> Bool {
        data.count >= 6 && data.prefix(4) == Data("8BPS".utf8)
    }

    public static func read(_ data: Data) throws -> PSDImage {
        var r = ByteReader(data)
        guard try r.bytes(4) == Array("8BPS".utf8) else { throw PSDError("Це не файл Photoshop.") }
        let version = Int(try r.u16())
        guard version == 1 || version == 2 else { throw PSDError("Невідома версія PSD (\(version)).") }
        let psb = version == 2
        try r.skip(6)
        let channels = Int(try r.u16())
        let height = Int(try r.u32())
        let width = Int(try r.u32())
        let depth = Int(try r.u16())
        let mode = Int(try r.u16())
        guard width > 0, height > 0, channels > 0 else { throw PSDError("Порожній документ.") }
        guard width <= 300_000, height <= 300_000, width * height <= 1_000_000_000 else {
            throw PSDError("Документ завеликий (\(width) × \(height)).")
        }
        guard [1, 8, 16, 32].contains(depth) else { throw PSDError("Непідтримувана глибина кольору: \(depth) біт.") }

        // Color mode data (palette for indexed images).
        let colorDataLength = Int(try r.u32())
        let colorData = try r.bytes(colorDataLength)

        // Image resources: not needed.
        try r.skip(Int(try r.u32()))

        // Layer and mask information (kept for the fallback).
        let layerSectionLength = psb ? Int(try r.u64()) : Int(try r.u32())
        let layerSectionStart = r.offset
        try r.skip(layerSectionLength)

        // Composite image.
        let planes = try readPlanes(&r, channels: channels, width: width, height: height,
                                    depth: depth, psb: psb)
        var image = try composite(planes: planes, channels: channels, width: width, height: height,
                                  depth: depth, mode: mode, colorData: colorData)

        // Documents saved without "Maximize Compatibility" carry an empty composite.
        if isBlank(image), layerSectionLength > 0, depth == 8, mode == 3 || mode == 1 {
            var lr = ByteReader(data)
            lr.offset = layerSectionStart
            if let flattened = try? flattenLayers(&lr, end: layerSectionStart + layerSectionLength,
                                                   width: width, height: height, mode: mode, psb: psb) {
                image = flattened
            }
        }
        return image
    }

    // MARK: - Composite

    /// Returns `channels` planes of `width*height` samples, normalised to 0...255.
    static func readPlanes(_ r: inout ByteReader, channels: Int, width: Int, height: Int,
                           depth: Int, psb: Bool) throws -> [[UInt8]] {
        let compression = Int(try r.u16())
        let rowBytes = depth == 1 ? (width + 7) / 8 : width * depth / 8
        var raw: [[UInt8]] = []
        switch compression {
        case 0:
            for _ in 0..<channels { raw.append(try r.bytes(rowBytes * height)) }
        case 1:
            var counts: [Int] = []
            counts.reserveCapacity(channels * height)
            for _ in 0..<(channels * height) { counts.append(psb ? Int(try r.u32()) : Int(try r.u16())) }
            var k = 0
            for _ in 0..<channels {
                var plane = [UInt8]()
                plane.reserveCapacity(rowBytes * height)
                for _ in 0..<height {
                    let packed = try r.bytes(counts[k])
                    k += 1
                    plane.append(contentsOf: try unpackBits(packed, expected: rowBytes))
                }
                raw.append(plane)
            }
        default:
            throw PSDError("Непідтримуване стиснення PSD (\(compression)).")
        }
        return raw.map { to8Bit($0, width: width, height: height, depth: depth) }
    }

    static func to8Bit(_ p: [UInt8], width: Int, height: Int, depth: Int) -> [UInt8] {
        switch depth {
        case 8:
            return p
        case 16:
            var out = [UInt8](repeating: 0, count: width * height)
            for i in 0..<(width * height) { out[i] = p[2 * i] }  // high byte
            return out
        case 32:
            var out = [UInt8](repeating: 0, count: width * height)
            for i in 0..<(width * height) {
                let bits = UInt32(p[4 * i]) << 24 | UInt32(p[4 * i + 1]) << 16 | UInt32(p[4 * i + 2]) << 8 | UInt32(p[4 * i + 3])
                let linear = max(0, min(1, Float(bitPattern: bits)))
                // 32-bit documents are linear; convert to sRGB-ish gamma.
                let v = linear <= 0.0031308 ? 12.92 * linear : 1.055 * powf(linear, 1 / 2.4) - 0.055
                out[i] = UInt8(max(0, min(255, (v * 255).rounded())))
            }
            return out
        default: // 1-bit: 1 = black
            let rowBytes = (width + 7) / 8
            var out = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let bit = (p[y * rowBytes + x / 8] >> (7 - UInt8(x % 8))) & 1
                    out[y * width + x] = bit == 1 ? 0 : 255
                }
            }
            return out
        }
    }

    static func composite(planes: [[UInt8]], channels: Int, width: Int, height: Int,
                          depth: Int, mode: Int, colorData: [UInt8]) throws -> PSDImage {
        let n = width * height
        var rgba = [UInt8](repeating: 255, count: n * 4)
        func put(_ i: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            rgba[4 * i] = r; rgba[4 * i + 1] = g; rgba[4 * i + 2] = b
        }
        switch mode {
        case 3: // RGB
            guard planes.count >= 3 else { throw PSDError("Пошкоджений RGB-документ.") }
            for i in 0..<n { put(i, planes[0][i], planes[1][i], planes[2][i]) }
        case 4: // CMYK (stored inverted: 255 = no ink)
            guard planes.count >= 4 else { throw PSDError("Пошкоджений CMYK-документ.") }
            for i in 0..<n {
                let k = UInt32(planes[3][i])
                put(i, UInt8(UInt32(planes[0][i]) * k / 255), UInt8(UInt32(planes[1][i]) * k / 255),
                    UInt8(UInt32(planes[2][i]) * k / 255))
            }
        case 2: // Indexed
            guard colorData.count >= 768 else { throw PSDError("У документі немає палітри.") }
            for i in 0..<n {
                let c = Int(planes[0][i])
                put(i, colorData[c], colorData[256 + c], colorData[512 + c])
            }
        case 0, 1, 7, 8: // Bitmap, Grayscale, Multichannel, Duotone
            for i in 0..<n { let v = planes[0][i]; put(i, v, v, v) }
        case 9:
            throw PSDError("Документи в режимі Lab не підтримуються — переведіть у RGB.")
        default:
            throw PSDError("Непідтримуваний колірний режим PSD (\(mode)).")
        }
        return PSDImage(width: width, height: height, rgba: rgba)
    }

    static func isBlank(_ img: PSDImage) -> Bool {
        let p = img.rgba
        guard p.count >= 4 else { return true }
        let r = p[0], g = p[1], b = p[2]
        var i = 0
        while i < p.count {
            if p[i] != r || p[i + 1] != g || p[i + 2] != b { return false }
            i += 4
        }
        return true
    }

    // MARK: - Layers

    struct LayerRecord {
        var top = 0, left = 0, bottom = 0, right = 0
        var channels: [(id: Int, length: Int)] = []
        var opacity = 255
        var hidden = false
    }

    static func flattenLayers(_ r: inout ByteReader, end: Int, width: Int, height: Int,
                              mode: Int, psb: Bool) throws -> PSDImage? {
        let layerInfoLength = psb ? Int(try r.u64()) : Int(try r.u32())
        guard layerInfoLength > 0, r.offset + layerInfoLength <= end else { return nil }
        let count = abs(Int(Int16(bitPattern: try r.u16())))
        guard count > 0 else { return nil }

        var layers: [LayerRecord] = []
        for _ in 0..<count {
            var L = LayerRecord()
            L.top = Int(Int32(bitPattern: try r.u32()))
            L.left = Int(Int32(bitPattern: try r.u32()))
            L.bottom = Int(Int32(bitPattern: try r.u32()))
            L.right = Int(Int32(bitPattern: try r.u32()))
            let nch = Int(try r.u16())
            for _ in 0..<nch {
                let id = Int(Int16(bitPattern: try r.u16()))
                let len = psb ? Int(try r.u64()) : Int(try r.u32())
                L.channels.append((id, len))
            }
            try r.skip(4) // '8BIM'
            try r.skip(4) // blend mode key
            L.opacity = Int(try r.u8())
            try r.skip(1) // clipping
            let flags = try r.u8()
            L.hidden = flags & 0x02 != 0
            try r.skip(1) // filler
            try r.skip(Int(try r.u32())) // extra data
            layers.append(L)
        }

        // Canvas starts transparent; layers are stored bottom-most first.
        let n = width * height
        var acc = [Float](repeating: 0, count: n * 4) // premultiplied RGBA 0...1
        let baseChannels = mode == 3 ? 3 : 1
        for L in layers {
            let lw = L.right - L.left, lh = L.bottom - L.top
            var planes: [Int: [UInt8]] = [:]
            for ch in L.channels {
                let start = r.offset
                if lw > 0 && lh > 0 && ch.id >= -1 && ch.id < baseChannels {
                    let compression = Int(try r.u16())
                    var data: [UInt8]
                    if compression == 0 {
                        data = try r.bytes(lw * lh)
                    } else if compression == 1 {
                        var counts: [Int] = []
                        for _ in 0..<lh { counts.append(psb ? Int(try r.u32()) : Int(try r.u16())) }
                        data = []
                        data.reserveCapacity(lw * lh)
                        for c in counts { data.append(contentsOf: try unpackBits(try r.bytes(c), expected: lw)) }
                    } else {
                        data = [] // ZIP: unsupported, layer skipped
                    }
                    if data.count == lw * lh { planes[ch.id] = data }
                }
                r.offset = start + ch.length
            }
            if L.hidden || lw <= 0 || lh <= 0 { continue }
            guard (0..<baseChannels).allSatisfy({ planes[$0] != nil }) else { continue }
            let alpha = planes[-1]
            let p0 = planes[0]!
            let p1 = baseChannels == 3 ? planes[1]! : p0
            let p2 = baseChannels == 3 ? planes[2]! : p0
            let opacity = Float(L.opacity) / 255
            for ly in 0..<lh {
                let y = L.top + ly
                if y < 0 || y >= height { continue }
                for lx in 0..<lw {
                    let x = L.left + lx
                    if x < 0 || x >= width { continue }
                    let li = ly * lw + lx
                    let a = (alpha.map { Float($0[li]) / 255 } ?? 1) * opacity
                    if a <= 0 { continue }
                    let i = (y * width + x) * 4
                    let rr = Float(p0[li]) / 255
                    let gg = Float(p1[li]) / 255
                    let bb = Float(p2[li]) / 255
                    acc[i] = rr * a + acc[i] * (1 - a)
                    acc[i + 1] = gg * a + acc[i + 1] * (1 - a)
                    acc[i + 2] = bb * a + acc[i + 2] * (1 - a)
                    acc[i + 3] = a + acc[i + 3] * (1 - a)
                }
            }
        }

        var rgba = [UInt8](repeating: 0, count: n * 4)
        var anything = false
        for i in 0..<n {
            let a = acc[4 * i + 3]
            if a > 0 {
                anything = true
                for c in 0..<3 { rgba[4 * i + c] = UInt8(max(0, min(255, (acc[4 * i + c] / a * 255).rounded()))) }
            }
            rgba[4 * i + 3] = UInt8(max(0, min(255, (a * 255).rounded())))
        }
        return anything ? PSDImage(width: width, height: height, rgba: rgba) : nil
    }

    // MARK: - PackBits

    static func unpackBits(_ src: [UInt8], expected: Int) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(expected)
        var i = 0
        while i < src.count && out.count < expected {
            let n = Int(Int8(bitPattern: src[i]))
            i += 1
            if n >= 0 {
                let len = n + 1
                guard i + len <= src.count else { throw PSDError("Пошкоджені дані RLE.") }
                out.append(contentsOf: src[i..<(i + len)])
                i += len
            } else if n != -128 {
                guard i < src.count else { throw PSDError("Пошкоджені дані RLE.") }
                out.append(contentsOf: repeatElement(src[i], count: 1 - n))
                i += 1
            }
        }
        guard out.count >= expected else { throw PSDError("Пошкоджені дані RLE.") }
        if out.count > expected { out.removeLast(out.count - expected) }
        return out
    }
}

/// Big-endian reader with bounds checks.
struct ByteReader {
    let data: [UInt8]
    var offset = 0

    init(_ data: Data) { self.data = [UInt8](data) }

    mutating func bytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, offset + n <= data.count else { throw PSDError("Файл PSD обрізаний або пошкоджений.") }
        defer { offset += n }
        return Array(data[offset..<(offset + n)])
    }
    mutating func skip(_ n: Int) throws {
        guard n >= 0, offset + n <= data.count else { throw PSDError("Файл PSD обрізаний або пошкоджений.") }
        offset += n
    }
    mutating func u8() throws -> UInt8 { try bytes(1)[0] }
    mutating func u16() throws -> UInt16 { let b = try bytes(2); return UInt16(b[0]) << 8 | UInt16(b[1]) }
    mutating func u32() throws -> UInt32 {
        let b = try bytes(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }
    mutating func u64() throws -> UInt64 { UInt64(try u32()) << 32 | UInt64(try u32()) }
}
