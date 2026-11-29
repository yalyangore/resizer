import CoreML
import Foundation
import ResizerCore

/// Runs the bundled LaMa inpainting network (Core ML) to get a rough, low-resolution
/// picture of what belongs in the missing area. The patch engine then adds real
/// full-resolution texture on top of it.
final class LaMaGuide: @unchecked Sendable {
    static let shared = LaMaGuide()

    /// Fixed input size the model was converted with.
    let size = 256

    private let lock = NSLock()
    private var model: MLModel?

    private var modelURL: URL? {
        Bundle.main.url(forResource: "LaMa", withExtension: "mlmodelc")
    }

    /// True when the compiled model ships with the app.
    var isAvailable: Bool { modelURL != nil }

    private func loadedModel() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let model { return model }
        guard let url = modelURL else {
            throw NSError(domain: "Resizer", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Модель LaMa не знайдена в застосунку."])
        }
        let config = MLModelConfiguration()
        // The Neural Engine compiler can take minutes (or stall) on this model's
        // FFT layers on first use; CPU+GPU starts in seconds.
        config.computeUnits = .cpuAndGPU
        let m = try MLModel(contentsOf: url, configuration: config)
        model = m
        return m
    }

    /// Loads the model in the background so the first run starts quickly.
    func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = try? self.loadedModel() }
    }

    /// Runs `makeGuide` but gives up after `timeout` seconds (returns nil, so the
    /// caller falls back to the classic mode) and stops waiting when cancelled.
    func makeGuide(canvas: RGBImage, hole: [Bool], timeout: TimeInterval,
                   isCancelled: @escaping () -> Bool) throws -> RGBImage? {
        final class Box: @unchecked Sendable { var value: RGBImage? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.value = try? self.makeGuide(canvas: canvas, hole: hole)
            done.signal()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            if isCancelled() { throw OutpaintCancelled() }
            if Date() > deadline { return nil }
        }
        return box.value
    }

    /// Region worth running the network on: the hole's bounding box grown by
    /// its own size (for context), made square-ish; nil if that is most of the image.
    static func cropRect(hole: [Bool], width W: Int, height H: Int) -> CGRect? {
        var x0 = W, y0 = H, x1 = -1, y1 = -1
        for y in 0..<H {
            for x in 0..<W where hole[y * W + x] {
                if x < x0 { x0 = x }; if x > x1 { x1 = x }
                if y < y0 { y0 = y }; if y > y1 { y1 = y }
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        let bw = x1 - x0 + 1, bh = y1 - y0 + 1
        let side = max(64, max(bw, bh) * 2)
        let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
        let cw = min(W, max(side, bw + 32)), ch = min(H, max(side, bh + 32))
        let left = min(max(0, cx - cw / 2), W - cw), top = min(max(0, cy - ch / 2), H - ch)
        guard Double(cw * ch) < 0.6 * Double(W * H) else { return nil }
        return CGRect(x: left, y: top, width: cw, height: ch)
    }

    /// Returns a guide image of the same size as `canvas`. Small holes are
    /// processed on a crop around them, so the network sees them in more detail.
    func makeGuide(canvas: RGBImage, hole: [Bool]) throws -> RGBImage {
        guard let crop = Self.cropRect(hole: hole, width: canvas.width, height: canvas.height) else {
            return try makeFullGuide(canvas: canvas, hole: hole)
        }
        let cx = Int(crop.minX), cy = Int(crop.minY), cw = Int(crop.width), ch = Int(crop.height)
        let sub = Outpainter.crop(canvas, x: cx, y: cy, width: cw, height: ch)
        var subHole = [Bool](repeating: false, count: cw * ch)
        for y in 0..<ch { for x in 0..<cw { subHole[y * cw + x] = hole[(cy + y) * canvas.width + cx + x] } }
        let g = try makeFullGuide(canvas: sub, hole: subHole)
        var out = canvas
        for y in 0..<ch {
            for x in 0..<cw {
                out.setPixel(x: cx + x, y: cy + y, g.pixel(x: x, y: y))
            }
        }
        return out
    }

    private func makeFullGuide(canvas: RGBImage, hole: [Bool]) throws -> RGBImage {
        let model = try loadedModel()
        let S = size
        let W = canvas.width, H = canvas.height

        // Downscale image and mask (a pixel is "missing" if any part of it is).
        let small = canvas.resized(width: S, height: S)
        var maskPixels = [Float](repeating: 0, count: W * H * 3)
        for i in 0..<(W * H) where hole[i] { maskPixels[3 * i] = 1 }
        let smallMask = RGBImage(width: W, height: H, pixels: maskPixels).resized(width: S, height: S)

        let image = try MLMultiArray(shape: [1, 3, NSNumber(value: S), NSNumber(value: S)], dataType: .float32)
        let mask = try MLMultiArray(shape: [1, 1, NSNumber(value: S), NSNumber(value: S)], dataType: .float32)
        let ip = image.dataPointer.bindMemory(to: Float.self, capacity: 3 * S * S)
        let mp = mask.dataPointer.bindMemory(to: Float.self, capacity: S * S)
        let istr = image.strides.map { $0.intValue }
        let mstr = mask.strides.map { $0.intValue }
        for y in 0..<S {
            for x in 0..<S {
                let i = y * S + x
                let missing = smallMask.pixels[3 * i] > 0.001
                mp[y * mstr[2] + x * mstr[3]] = missing ? 1 : 0
                for c in 0..<3 {
                    ip[c * istr[1] + y * istr[2] + x * istr[3]] = missing ? 0 : small.pixels[3 * i + c]
                }
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(multiArray: image),
            "mask": MLFeatureValue(multiArray: mask),
        ])
        let result = try model.prediction(from: input)
        guard let out = result.featureValue(for: "output")?.multiArrayValue, out.count >= 3 * S * S else {
            throw NSError(domain: "Resizer", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "Нейромережа повернула неочікуваний результат."])
        }

        var pixels = [Float](repeating: 0, count: S * S * 3)
        let ostr = out.strides.map { $0.intValue }
        func read(_ c: Int, _ y: Int, _ x: Int) -> Float {
            let off = c * ostr[1] + y * ostr[2] + x * ostr[3]
            switch out.dataType {
            case .float32:
                return out.dataPointer.bindMemory(to: Float.self, capacity: out.count)[off]
            case .double:
                return Float(out.dataPointer.bindMemory(to: Double.self, capacity: out.count)[off])
            default:
                return out[[0, NSNumber(value: c), NSNumber(value: y), NSNumber(value: x)]].floatValue
            }
        }
        for y in 0..<S {
            for x in 0..<S {
                for c in 0..<3 {
                    pixels[(y * S + x) * 3 + c] = min(255, max(0, read(c, y, x)))
                }
            }
        }
        return RGBImage(width: S, height: S, pixels: pixels).resized(width: W, height: H)
    }
}
