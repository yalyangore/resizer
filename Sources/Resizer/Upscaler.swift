import CoreML
import Foundation
import ResizerCore

/// Real-ESRGAN x4plus (Core ML), run tile by tile.
final class Upscaler: @unchecked Sendable {
    static let shared = Upscaler()

    /// Largest output we allow (pixels) to keep memory in check.
    static let maxOutputPixels = 48_000_000

    private let lock = NSLock()
    private var model: MLModel?
    private var tile = 256

    private var modelURL: URL? { Bundle.main.url(forResource: "RealESRGAN", withExtension: "mlmodelc") }
    var isAvailable: Bool { modelURL != nil }

    static func canUpscale(width: Int, height: Int, factor: Int) -> Bool {
        width * height * factor * factor <= maxOutputPixels
    }

    private func loadedModel() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let model { return model }
        guard let url = modelURL else {
            throw NSError(domain: "Resizer", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: "Модель збільшення не входить у цю збірку."])
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        let m = try MLModel(contentsOf: url, configuration: config)
        if let meta = m.modelDescription.metadata[.creatorDefinedKey] as? [String: String],
           let t = meta["tile"].flatMap(Int.init) {
            tile = t
        }
        model = m
        return m
    }

    /// Upscales by 2 or 4.
    func upscale(_ image: RGBImage, factor: Int,
                 progress: ((Double) -> Void)? = nil,
                 isCancelled: (() -> Bool)? = nil) throws -> RGBImage {
        precondition(factor == 2 || factor == 4)
        let model = try loadedModel()
        let T = tile
        return try Tiler.upscale(image, scale: factor, tile: T, overlap: 16,
                                 progress: progress, isCancelled: isCancelled) { t in
            let x4 = try self.run(model, t)
            // x2: the network always does 4x; shrink each tile (area filter = sharp, clean).
            return factor == 4 ? x4 : x4.resized(width: T * 2, height: T * 2)
        }
    }

    private func run(_ model: MLModel, _ t: RGBImage) throws -> RGBImage {
        let S = t.width
        let input = try MLMultiArray(shape: [1, 3, NSNumber(value: S), NSNumber(value: S)], dataType: .float32)
        let ip = input.dataPointer.bindMemory(to: Float.self, capacity: 3 * S * S)
        let st = input.strides.map { $0.intValue }
        for y in 0..<S {
            for x in 0..<S {
                let p = t.pixel(x: x, y: y)
                ip[0 * st[1] + y * st[2] + x * st[3]] = p.0
                ip[1 * st[1] + y * st[2] + x * st[3]] = p.1
                ip[2 * st[1] + y * st[2] + x * st[3]] = p.2
            }
        }
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: input)]))
        guard let out = result.featureValue(for: "output")?.multiArrayValue else {
            throw NSError(domain: "Resizer", code: 21, userInfo: [NSLocalizedDescriptionKey: "Модель збільшення повернула неочікуваний результат."])
        }
        let O = S * 4
        let os = out.strides.map { $0.intValue }
        var pixels = [Float](repeating: 0, count: O * O * 3)
        switch out.dataType {
        case .float32:
            let p = out.dataPointer.bindMemory(to: Float.self, capacity: out.count)
            for y in 0..<O { for x in 0..<O { for c in 0..<3 {
                pixels[(y * O + x) * 3 + c] = p[c * os[1] + y * os[2] + x * os[3]]
            } } }
        default:
            for y in 0..<O { for x in 0..<O { for c in 0..<3 {
                pixels[(y * O + x) * 3 + c] = out[[0, NSNumber(value: c), NSNumber(value: y), NSNumber(value: x)]].floatValue
            } } }
        }
        return RGBImage(width: O, height: O, pixels: pixels)
    }
}
