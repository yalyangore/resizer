import AppKit
import ResizerCore
import SwiftUI
import UniformTypeIdentifiers

/// Where the original image sits on the new canvas.
enum Anchor: Int, CaseIterable, Identifiable {
    case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight
    var id: Int { rawValue }
    var fx: Double { [0, 0.5, 1][rawValue % 3] }
    var fy: Double { [0, 0.5, 1][rawValue / 3] }
}

struct AspectPreset: Identifiable {
    let name: String
    let ratio: Double
    var id: String { name }
    static let all: [AspectPreset] = [
        .init(name: "1:1", ratio: 1), .init(name: "4:3", ratio: 4.0 / 3), .init(name: "3:2", ratio: 1.5),
        .init(name: "16:9", ratio: 16.0 / 9), .init(name: "21:9", ratio: 21.0 / 9),
        .init(name: "3:4", ratio: 0.75), .init(name: "4:5", ratio: 0.8), .init(name: "9:16", ratio: 9.0 / 16),
    ]
}

/// Thread-safe cancel flag shared with the background job.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var source: CGImage?
    @Published private(set) var sourceName: String = ""
    @Published var targetWidth: Int = 0 { didSet { if targetWidth != oldValue { invalidate() } } }
    @Published var targetHeight: Int = 0 { didSet { if targetHeight != oldValue { invalidate() } } }
    @Published var anchor: Anchor = .center { didSet { if anchor != oldValue { invalidate() } } }
    /// When false the original is scaled to touch the canvas edges on one axis.
    @Published var keepOriginalScale: Bool = true { didSet { if keepOriginalScale != oldValue { invalidate() } } }
    /// Neural structure guide (LaMa) + patch texture; off = patches only.
    @Published var useSmartMode: Bool = LaMaGuide.shared.isAvailable { didSet { if useSmartMode != oldValue { invalidate() } } }
    var smartModeAvailable: Bool { LaMaGuide.shared.isAvailable }
    @Published private(set) var result: CGImage?
    @Published private(set) var isProcessing = false
    @Published private(set) var progress: Double = 0
    /// Human-readable step shown next to the progress bar.
    @Published private(set) var stage: String = ""
    @Published var errorMessage: String?

    private var cancelFlag: CancelFlag?

    var sourceSize: (w: Int, h: Int) { (source?.width ?? 0, source?.height ?? 0) }
    var canRun: Bool { source != nil && targetWidth > 0 && targetHeight > 0 && !isProcessing }

    /// Rectangle (in canvas pixels, top-left origin) the original occupies.
    var placement: CGRect {
        let (w, h) = sourceSize
        guard w > 0, h > 0, targetWidth > 0, targetHeight > 0 else { return .zero }
        let fit = min(Double(targetWidth) / Double(w), Double(targetHeight) / Double(h))
        let s = keepOriginalScale ? min(1, fit) : fit
        let sw = max(1, min(targetWidth, Int((Double(w) * s).rounded())))
        let sh = max(1, min(targetHeight, Int((Double(h) * s).rounded())))
        let x = Int((Double(targetWidth - sw) * anchor.fx).rounded())
        let y = Int((Double(targetHeight - sh) * anchor.fy).rounded())
        return CGRect(x: x, y: y, width: sw, height: sh)
    }

    // MARK: Files

    func open(url: URL) {
        guard let img = ImageFiles.load(url: url) else {
            errorMessage = "Не вдалося відкрити «\(url.lastPathComponent)»."
            return
        }
        cancel()
        source = img
        sourceName = url.deletingPathExtension().lastPathComponent
        result = nil
        targetWidth = img.width
        targetHeight = img.height
        applyPreset(AspectPreset.all[3])
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url: url) }
    }

    func savePanel() {
        guard let result else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff]
        panel.nameFieldStringValue = "\(sourceName.isEmpty ? "image" : sourceName)-\(result.width)x\(result.height).png"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do { try ImageFiles.save(result, to: url) } catch { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Size helpers

    /// Expands the canvas (never crops) so it has the given aspect ratio.
    func applyPreset(_ preset: AspectPreset) {
        let (w, h) = sourceSize
        guard w > 0, h > 0 else { return }
        if Double(w) / Double(h) < preset.ratio {
            targetHeight = h
            targetWidth = Int((Double(h) * preset.ratio).rounded())
        } else {
            targetWidth = w
            targetHeight = Int((Double(w) / preset.ratio).rounded())
        }
    }

    func scaleCanvas(width fw: Double, height fh: Double) {
        let (w, h) = sourceSize
        guard w > 0 else { return }
        targetWidth = Int((Double(w) * fw).rounded())
        targetHeight = Int((Double(h) * fh).rounded())
    }

    func resetCanvas() {
        targetWidth = sourceSize.w
        targetHeight = sourceSize.h
    }

    private func invalidate() {
        if result != nil { result = nil }
    }

    // MARK: Processing

    func run() {
        guard canRun, let source else { return }
        let rect = placement
        let W = targetWidth, H = targetHeight
        guard W <= 20000, H <= 20000 else {
            errorMessage = "Максимальний розмір — 20000 × 20000 пікселів."
            return
        }
        let flag = CancelFlag()
        cancelFlag = flag
        isProcessing = true
        progress = 0
        stage = "Домальовую…"
        errorMessage = nil

        let model = self
        var guide: Outpainter.GuideProvider? = nil
        if useSmartMode && smartModeAvailable {
            guide = { canvas, hole in
                Task { @MainActor in model.setStage("Нейромережа аналізує зображення…", flag: flag) }
                // On failure or timeout fall back to patches only.
                let g = try LaMaGuide.shared.makeGuide(canvas: canvas, hole: hole, timeout: 90,
                                                       isCancelled: { flag.isCancelled })
                Task { @MainActor in model.setStage("Домальовую…", flag: flag) }
                return g
            }
        }
        let guideProvider = guide
        Task.detached(priority: .userInitiated) {
            let outcome: Result<CGImage?, Error>
            do {
                guard let rgb = RGBImage(cgImage: source, width: Int(rect.width), height: Int(rect.height)) else {
                    throw NSError(domain: "Resizer", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Не вдалося прочитати пікселі зображення."])
                }
                var lastSent = -1.0
                let filled = try Outpainter.outpaint(
                    source: rgb, canvasWidth: W, canvasHeight: H,
                    originX: Int(rect.minX), originY: Int(rect.minY),
                    guide: guideProvider,
                    progress: { p in
                        guard p - lastSent >= 0.005 || p >= 1 else { return }
                        lastSent = p
                        Task { @MainActor in model.updateProgress(p, flag: flag) }
                    },
                    isCancelled: { flag.isCancelled })
                outcome = .success(filled.makeCGImage())
            } catch {
                outcome = .failure(error)
            }
            await model.finish(outcome, flag: flag)
        }
    }

    private func setStage(_ text: String, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        stage = text
    }

    private func updateProgress(_ p: Double, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        progress = p
    }

    private func finish(_ outcome: Result<CGImage?, Error>, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        isProcessing = false
        cancelFlag = nil
        switch outcome {
        case .success(let img):
            result = img
            if img == nil { errorMessage = "Не вдалося створити зображення." }
        case .failure(let error):
            if !(error is OutpaintCancelled) { errorMessage = error.localizedDescription }
        }
    }

    func cancel() {
        cancelFlag?.cancel()
        cancelFlag = nil
        isProcessing = false
        progress = 0
    }
}
