import AppKit
import CoreGraphics
import ImageIO
import ResizerCore
import UniformTypeIdentifiers

enum ImageFiles {
    /// File types offered in the Open panel.
    static var openableTypes: [UTType] {
        var types: [UTType] = [.image]
        for ext in ["psd", "psb"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
    }

    /// Loads an image; Photoshop documents go through ImageIO first and fall
    /// back to the built-in PSD/PSB reader (large documents, 16/32-bit, files
    /// saved without "Maximize Compatibility").
    static func load(url: URL) throws -> CGImage {
        let ext = url.pathExtension.lowercased()
        if ext == "psd" || ext == "psb" {
            if ext == "psd", let img = loadWithImageIO(url: url), !looksBlank(img) { return img }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if PSDReader.isPSD(data) {
                let psd = try PSDReader.read(data)
                if let img = makeCGImage(psd) { return img }
            }
        }
        if let img = loadWithImageIO(url: url) { return img }
        throw NSError(domain: "Resizer", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "Формат файлу «\(url.lastPathComponent)» не підтримується."])
    }

    static func makeCGImage(_ psd: PSDImage) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(psd.rgba) as CFData) else { return nil }
        return CGImage(width: psd.width, height: psd.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: psd.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Transparency of the file's full image (no thumbnail involved), if its size
    /// matches the loaded image.
    static func transparency(url: URL, width: Int, height: Int) -> [Bool]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let full = CGImageSourceCreateImageAtIndex(src, 0, nil),
              full.width == width, full.height == height else { return nil }
        return transparency(of: full)
    }

    /// Pixels that are not fully opaque (alpha < 250), or nil if there are none.
    static func transparency(of image: CGImage) -> [Bool]? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return nil
        default: break
        }
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var mask = [Bool](repeating: false, count: w * h)
        var any = false
        for i in 0..<(w * h) where px[4 * i + 3] < 250 {
            mask[i] = true
            any = true
        }
        return any ? mask : nil
    }

    /// True if a small rendition of the image is a single flat colour.
    static func looksBlank(_ image: CGImage) -> Bool {
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return false }
        for i in stride(from: 4, to: px.count, by: 4) where px[i] != px[0] || px[i + 1] != px[1] || px[i + 2] != px[2] {
            return false
        }
        return true
    }

    /// Loads an image with ImageIO, honouring its EXIF orientation.
    static func loadWithImageIO(url: URL) -> CGImage? {
        // Without an EXIF rotation the full image is used as is (keeps alpha exactly).
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            if orientation == 1, let full = CGImageSourceCreateImageAtIndex(src, 0, nil) { return full }
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func save(_ image: CGImage, to url: URL) throws {
        let ext = url.pathExtension.lowercased()
        let type: UTType = (ext == "jpg" || ext == "jpeg") ? .jpeg : (ext == "tif" || ext == "tiff") ? .tiff : .png
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Resizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не вдалося створити файл."])
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "Resizer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Не вдалося записати зображення."])
        }
    }
}

extension RGBImage {
    /// Draws `cgImage` scaled to `width` x `height` (high quality) over white.
    init?(cgImage: CGImage, width: Int, height: Int) {
        let bpr = width * 4
        var bytes = [UInt8](repeating: 255, count: bpr * height)
        let ok: Bool = bytes.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bpr,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        self.init(width: width, height: height, rgba: bytes, bytesPerRow: bpr)
    }

    func makeCGImage() -> CGImage? {
        let bytes = rgbaBytes()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
