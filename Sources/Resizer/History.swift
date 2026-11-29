import AppKit
import CryptoKit
import Foundation
import ImageIO
import ResizerCore
import UniformTypeIdentifiers

/// Engine presets used to make the variants differ from each other.
enum VariantStyle: Int, Codable, CaseIterable {
    case balanced, free, precise

    var name: String {
        switch self {
        case .balanced: return "Збалансований"
        case .free: return "Вільніший"
        case .precise: return "Точніший"
        }
    }

    var help: String {
        switch self {
        case .balanced: return "Стандартні налаштування."
        case .free: return "Сміливіше бере фрагменти з будь-якого місця фото, менше тримається підказки нейромережі."
        case .precise: return "Більші фрагменти, суворіше продовжує рядки/стовпці та структуру від нейромережі."
        }
    }

    func apply(to o: inout Outpainter.Options) {
        switch self {
        case .balanced:
            break
        case .free:
            o.positionPrior = 25
            o.guideWeight = 0.25
            o.votePercentile = 0.3
        case .precise:
            o.positionPrior = 300
            o.patchRadius = 4
            o.guideWeight = 0.8
        }
    }
}

/// What is remembered about one generation (stored as JSON next to its PNG).
struct GenerationInfo: Codable, Identifiable, Equatable {
    let id: UUID
    let date: Date
    let width: Int
    let height: Int
    let smart: Bool
    let style: VariantStyle
    let seed: UInt64
    var favorite: Bool
    /// "fill" for area fills; nil/"expand" for canvas expansion (older entries).
    var kind: String? = nil
    /// "flux…" for the paid cloud engine, "esrgan" for upscales; nil = offline engine.
    var engine: String? = nil
    /// Where the original sits on this generation's canvas (for before/after and PSD).
    var originX: Int? = nil
    var originY: Int? = nil
    var originW: Int? = nil
    var originH: Int? = nil

    var originRect: CGRect? {
        guard let x = originX, let y = originY, let w = originW, let h = originH else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    var isFill: Bool { kind == "fill" || kind == "erase" }
    var title: String { "\(width) × \(height)" }
    var isFlux: Bool { engine?.hasPrefix("flux") == true }
    var isUpscale: Bool { kind == "upscale" }
    var engineName: String {
        switch engine {
        case "flux-erase": return "FLUX Erase"
        case "esrgan": return "Real-ESRGAN"
        case "flux-outpainting": return "FLUX Outpainting"
        case "flux2": return "FLUX.2"
        case "flux": return "FLUX.1 Fill"
        default: return smart ? "Розумний" : "Класичний"
        }
    }
    var kindName: String {
        switch kind {
        case "fill": return "Заповнення"
        case "erase": return "Прибирання"
        case "upscale": return "Збільшення"
        default: return "Розширення"
        }
    }
    var subtitle: String {
        "\(kindName) · \(engineName)\(isFlux || isUpscale ? "" : " · " + style.name)"
    }
}

/// A generation shown in the strip.
struct Generation: Identifiable {
    var info: GenerationInfo
    let thumbnail: CGImage?
    var id: UUID { info.id }
}

/// Keeps generations on disk, grouped by the source image's content hash:
/// ~/Library/Application Support/Resizer/History/<hash>/{index.json, <id>.png}
enum HistoryStore {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Resizer/History", isDirectory: true)
    }

    static func key(for url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func folder(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }

    static func imageURL(key: String, id: UUID) -> URL {
        folder(key).appendingPathComponent("\(id.uuidString).png")
    }

    static func loadIndex(key: String) -> [GenerationInfo] {
        let url = folder(key).appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let items = (try? decoder.decode([GenerationInfo].self, from: data)) ?? []
        // Drop entries whose image is gone.
        return items.filter { FileManager.default.fileExists(atPath: imageURL(key: key, id: $0.id).path) }
    }

    static func saveIndex(_ items: [GenerationInfo], key: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(items) else { return }
        try? FileManager.default.createDirectory(at: folder(key), withIntermediateDirectories: true)
        try? data.write(to: folder(key).appendingPathComponent("index.json"), options: .atomic)
    }

    static func saveImage(_ image: CGImage, key: String, id: UUID) throws {
        try FileManager.default.createDirectory(at: folder(key), withIntermediateDirectories: true)
        try ImageFiles.save(image, to: imageURL(key: key, id: id))
    }

    static func maskURL(key: String, id: UUID) -> URL {
        folder(key).appendingPathComponent("\(id.uuidString)-mask.png")
    }

    /// The generated area (white) of a generation, for the PSD export.
    static func saveMask(_ hole: [Bool], width: Int, height: Int, key: String, id: UUID) {
        guard let data = FluxClient.maskPNG(hole, w: width, h: height) else { return }
        try? FileManager.default.createDirectory(at: folder(key), withIntermediateDirectories: true)
        try? data.write(to: maskURL(key: key, id: id))
    }

    static func loadMask(key: String, id: UUID, width: Int, height: Int) -> [Bool]? {
        guard let src = CGImageSourceCreateWithURL(maskURL(key: key, id: id) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              cg.width == width, cg.height == height else { return nil }
        var px = [UInt8](repeating: 0, count: width * height)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? px.map { $0 > 127 } : nil
    }

    static func loadImage(key: String, id: UUID) -> CGImage? {
        let url = imageURL(key: key, id: id)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func loadThumbnail(key: String, id: UUID, maxSize: Int = 240) -> CGImage? {
        let url = imageURL(key: key, id: id)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func delete(key: String, id: UUID) {
        try? FileManager.default.removeItem(at: imageURL(key: key, id: id))
        try? FileManager.default.removeItem(at: maskURL(key: key, id: id))
    }

    static func clear(key: String) {
        try? FileManager.default.removeItem(at: folder(key))
    }
}

extension ImageFiles {
    /// Downscaled copy for the strip.
    static func thumbnail(of image: CGImage, maxSize: Int = 240) -> CGImage? {
        let s = min(1, Double(maxSize) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * s)), h = max(1, Int(Double(image.height) * s))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
