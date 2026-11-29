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

    /// Returns a guide image of the same size as `canvas`.
    func makeGuide(canvas: RGBImage, hole: [Bool]) throws -> RGBImage {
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
