import AppKit
import Combine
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

/// Computes the neural guide once and reuses it for every variant of a batch.
final class GuideCache: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var image: RGBImage?
    func value(_ make: () throws -> RGBImage?) rethrows -> RGBImage? {
        lock.lock()
        if done { defer { lock.unlock() }; return image }
        lock.unlock()
        let g = try make()
        lock.lock()
        image = g
        done = true
        lock.unlock()
        return g
    }
}

enum Engine: String, CaseIterable, Identifiable {
    case offline, flux
    var id: String { rawValue }
    var name: String { self == .offline ? "Офлайн (безкоштовно)" : "FLUX (платно)" }
}

enum EditMode: String, CaseIterable, Identifiable {
    case expand, fill
    var id: String { rawValue }
    var name: String { self == .expand ? "Розширити полотно" : "Заповнити область" }
    var shortName: String { self == .expand ? "Розширити" : "Заповнити" }
}

@MainActor
final class AppModel: ObservableObject {
    /// Expand the canvas, or fill a user-marked area of the original.
    @Published var mode: EditMode = .expand { didSet { if mode != oldValue { showLayout() } } }
    /// The fill mask (mode == .fill).
    let mask = MaskModel()

    @Published private(set) var source: CGImage?
    @Published private(set) var sourceName: String = ""
    @Published var targetWidth: Int = 0 { didSet { if targetWidth != oldValue { showLayout() } } }
    @Published var targetHeight: Int = 0 { didSet { if targetHeight != oldValue { showLayout() } } }
    @Published var anchor: Anchor = .center { didSet { if anchor != oldValue { showLayout() } } }
    /// When false the original is scaled to touch the canvas edges on one axis.
    @Published var keepOriginalScale: Bool = true { didSet { if keepOriginalScale != oldValue { showLayout() } } }
    /// Neural structure guide (LaMa) + patch texture; off = patches only.
    @Published var useSmartMode: Bool = LaMaGuide.shared.isAvailable
    var smartModeAvailable: Bool { LaMaGuide.shared.isAvailable }
    /// Offline engine, or the paid FLUX service.
    @Published var engine: Engine = Engine(rawValue: UserDefaults.standard.string(forKey: "engine") ?? "") ?? .offline {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "engine") }
    }
    /// Which FLUX model to use (Outpainting only works for canvas expansion).
    @Published var fluxModel: FluxModel = FluxModel(rawValue: UserDefaults.standard.string(forKey: "fluxModel") ?? "") ?? .outpainting {
        didSet { UserDefaults.standard.set(fluxModel.rawValue, forKey: "fluxModel") }
    }
    /// The model a run will actually use in the current mode.
    var effectiveFluxModel: FluxModel {
        fluxModel.supports(fill: mode == .fill || hasTransparency) ? fluxModel : .flux2
    }
    /// Transparent / semi-transparent pixels of the source (source size), filled too.
    private(set) var transparentMask: [Bool]?
    @Published private(set) var hasTransparency = false
    /// Optional description of what should appear (FLUX only).
    @Published var prompt: String = ""
    var fluxReady: Bool { FluxAccounts.shared.isSignedIn }

    /// How many variants one click produces.
    @Published var variantCount: Int = 3

    /// All generations for the current image (oldest first), remembered on disk.
    @Published private(set) var generations: [Generation] = []
    @Published var selectedID: UUID? { didSet { loadSelectedImage() } }
    @Published private(set) var selectedImage: CGImage?
    @Published var showFavoritesOnly = false

    @Published private(set) var isProcessing = false
    @Published private(set) var progress: Double = 0
    /// Human-readable step shown next to the progress bar.
    @Published private(set) var stage: String = ""
    @Published var errorMessage: String?

    private var cancelFlag: CancelFlag?
    private var maskObserver: AnyCancellable?

    init() {
        // Re-render views that depend on the mask (e.g. the run button).
        maskObserver = mask.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    private var historyKey: String?
    private var imageCache: [UUID: CGImage] = [:]

    var sourceSize: (w: Int, h: Int) { (source?.width ?? 0, source?.height ?? 0) }
    var canRun: Bool {
        guard source != nil, !isProcessing else { return false }
        return mode == .fill ? (!mask.isEmpty || hasTransparency) : (targetWidth > 0 && targetHeight > 0)
    }
    var selectedInfo: GenerationInfo? { generations.first { $0.id == selectedID }?.info }
    var visibleGenerations: [Generation] {
        showFavoritesOnly ? generations.filter { $0.info.favorite } : generations
    }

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
        let img: CGImage
        do {
            img = try ImageFiles.load(url: url)
        } catch {
            errorMessage = "Не вдалося відкрити «\(url.lastPathComponent)»: \(error.localizedDescription)"
            return
        }
        cancel()
        source = img
        sourceName = url.deletingPathExtension().lastPathComponent
        imageCache = [:]
        selectedID = nil
        showFavoritesOnly = false
        targetWidth = img.width
        targetHeight = img.height
        applyPreset(AspectPreset.all[3])
        transparentMask = ImageFiles.transparency(of: img)
        hasTransparency = transparentMask != nil
        mask.reset(width: img.width, height: img.height)
        // Images with black/transparent margins: start with those selected.
        mask.selectBorderBackground(of: img, threshold: 6)
        if mask.coverage > 0.01 && mask.coverage < 0.95 {
            mode = .fill
        } else {
            mask.reset(width: img.width, height: img.height)
            mode = .expand
        }

        // Earlier generations for this exact image.
        historyKey = HistoryStore.key(for: url)
        if let key = historyKey {
            generations = HistoryStore.loadIndex(key: key).map {
                Generation(info: $0, thumbnail: HistoryStore.loadThumbnail(key: key, id: $0.id))
            }
        } else {
            generations = []
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImageFiles.openableTypes
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url: url) }
    }

    func savePanel() {
        guard let image = selectedImage, let info = selectedInfo else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff]
        panel.nameFieldStringValue = "\(sourceName.isEmpty ? "image" : sourceName)-\(info.width)x\(info.height).png"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do { try ImageFiles.save(image, to: url) } catch { errorMessage = error.localizedDescription }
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

    /// Settings changed: show the layout preview instead of a generation.
    private func showLayout() {
        if selectedID != nil && !isProcessing { selectedID = nil }
    }

    // MARK: Generations

    private func loadSelectedImage() {
        guard let id = selectedID else { selectedImage = nil; return }
        if let img = imageCache[id] { selectedImage = img; return }
        if let key = historyKey, let img = HistoryStore.loadImage(key: key, id: id) {
            imageCache[id] = img
            selectedImage = img
        } else {
            selectedImage = nil
        }
    }

    func toggleFavorite(_ id: UUID) {
        guard let i = generations.firstIndex(where: { $0.id == id }) else { return }
        generations[i].info.favorite.toggle()
        persistIndex()
    }

    func delete(_ id: UUID) {
        guard let i = generations.firstIndex(where: { $0.id == id }) else { return }
        generations.remove(at: i)
        imageCache[id] = nil
        if let key = historyKey { HistoryStore.delete(key: key, id: id) }
        if selectedID == id { selectedID = generations.last?.id }
        persistIndex()
    }

    func clearHistory(keepFavorites: Bool) {
        let removed = generations.filter { !(keepFavorites && $0.info.favorite) }
        for g in removed {
            imageCache[g.id] = nil
            if let key = historyKey { HistoryStore.delete(key: key, id: g.id) }
        }
        generations.removeAll { g in removed.contains { $0.id == g.id } }
        if let id = selectedID, !generations.contains(where: { $0.id == id }) { selectedID = nil }
        persistIndex()
    }

    /// Selects the neighbour in the strip (⌘[ / ⌘]).
    func selectNeighbour(_ step: Int) {
        let list = visibleGenerations
        guard !list.isEmpty else { return }
        guard let id = selectedID, let i = list.firstIndex(where: { $0.id == id }) else {
            selectedID = (step > 0 ? list.first : list.last)?.id
            return
        }
        selectedID = list[max(0, min(list.count - 1, i + step))].id
    }

    private func persistIndex() {
        guard let key = historyKey else { return }
        HistoryStore.saveIndex(generations.map(\.info), key: key)
    }

    // MARK: Processing

    /// Creates `count` variants (default: `variantCount`) with different engine
    /// presets and random seeds; each is added to the strip as soon as it is ready.
    func run(count: Int? = nil) {
        guard canRun, let source else { return }
        if engine == .flux && !fluxReady {
            errorMessage = "Щоб генерувати через FLUX, увійдіть в акаунт: кнопка «Увійти в акаунт FLUX…» або Resizer → Налаштування (⌘,)."
            return
        }
        let useFlux = engine == .flux
        let fluxModelToUse = effectiveFluxModel
        let fluxKey = FluxAccounts.shared.activeKey
        let fluxAccountID = FluxAccounts.shared.activeID
        let promptText = prompt
        let fill = mode == .fill
        let alpha = transparentMask
        var fillHole: [Bool]? = nil
        if fill {
            var h = mask.hole
            if let alpha { for i in 0..<h.count where alpha[i] { h[i] = true } }
            fillHole = h
        }
        let rect = fill ? CGRect(x: 0, y: 0, width: source.width, height: source.height) : placement
        // Expand mode: transparent pixels of the placed original are filled as well.
        let expandAlpha: [Bool]? = (!fill && alpha != nil)
            ? MaskOps.resample(alpha!, w: source.width, h: source.height, toW: Int(rect.width), toH: Int(rect.height))
            : nil
        let W = fill ? source.width : targetWidth, H = fill ? source.height : targetHeight
        guard W <= 20000, H <= 20000 else {
            errorMessage = "Максимальний розмір — 20000 × 20000 пікселів."
            return
        }
        let n = max(1, min(12, count ?? variantCount))
        let styles = VariantStyle.allCases
        let offset = generations.count
        let jobs: [(style: VariantStyle, seed: UInt64)] = (0..<n).map { i in
            (styles[(offset + i) % styles.count], UInt64.random(in: 1...UInt64.max))
        }
        let smart = !useFlux && useSmartMode && smartModeAvailable
        let key = historyKey

        let flag = CancelFlag()
        cancelFlag = flag
        isProcessing = true
        progress = 0
        stage = n > 1 ? "Варіант 1 з \(n)…" : "Домальовую…"
        errorMessage = nil

        let model = self
        var guide: Outpainter.GuideProvider? = nil
        if smart {
            let cache = GuideCache()
            guide = { canvas, hole in
                try cache.value {
                    Task { @MainActor in model.setStage("Нейромережа аналізує зображення…", flag: flag) }
                    // On failure or timeout fall back to patches only.
                    return try LaMaGuide.shared.makeGuide(canvas: canvas, hole: hole, timeout: 90,
                                                          isCancelled: { flag.isCancelled })
                }
            }
        }
        let guideProvider = guide

        Task.detached(priority: .userInitiated) {
            var failure: Error?
            do {
                guard let rgb = RGBImage(cgImage: source, width: Int(rect.width), height: Int(rect.height)) else {
                    throw NSError(domain: "Resizer", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Не вдалося прочитати пікселі зображення."])
                }
                for (i, job) in jobs.enumerated() {
                    if flag.isCancelled { throw OutpaintCancelled() }
                    let label = n > 1 ? "Варіант \(i + 1) з \(n)…" : "Домальовую…"
                    await model.setStage(label, flag: flag)
                    var options = Outpainter.Options()
                    job.style.apply(to: &options)
                    options.seed = job.seed
                    var lastSent = -1.0
                    let report: (Double) -> Void = { p in
                        let overall = (Double(i) + p) / Double(n)
                        guard overall - lastSent >= 0.005 || p >= 1 else { return }
                        lastSent = overall
                        Task { @MainActor in
                            model.updateProgress(overall, flag: flag)
                            if p > 0 { model.setStage(label, flag: flag) }
                        }
                    }
                    // Canvas + mask for everything that is not a plain expansion.
                    var maskedCanvas: (image: RGBImage, hole: [Bool])? = fillHole.map { (image: rgb, hole: $0) }
                    if let ea = expandAlpha {
                        var c = Outpainter.canvas(source: rgb, width: W, height: H,
                                                  originX: Int(rect.minX), originY: Int(rect.minY))
                        let rw = Int(rect.width), ox = Int(rect.minX), oy = Int(rect.minY)
                        for y in 0..<Int(rect.height) {
                            for x in 0..<rw where ea[y * rw + x] {
                                let cx = ox + x, cy = oy + y
                                if cx >= 0 && cx < W && cy >= 0 && cy < H { c.hole[cy * W + cx] = true }
                            }
                        }
                        maskedCanvas = c
                    }
                    let filled: RGBImage
                    if useFlux {
                        let canvas: RGBImage
                        let hole: [Bool]
                        if let mc = maskedCanvas {
                            canvas = mc.image
                            hole = mc.hole
                        } else {
                            let c = Outpainter.canvas(source: rgb, width: W, height: H,
                                                      originX: Int(rect.minX), originY: Int(rect.minY))
                            canvas = c.image
                            hole = c.hole
                        }
                        await model.updateProgress(Double(i) / Double(n), flag: flag)
                        filled = try await FluxClient.generate(
                            model: fluxModelToUse, canvas: canvas, hole: hole,
                            original: maskedCanvas == nil ? rect : nil,
                            prompt: promptText, seed: job.seed, apiKey: fluxKey,
                            isCancelled: { flag.isCancelled },
                            status: { text in
                                let t = n > 1 ? "Варіант \(i + 1) з \(n) · \(text)" : text
                                Task { @MainActor in model.setStage(t, flag: flag) }
                            })
                        report(1)
                    } else if let mc = maskedCanvas {
                        filled = try Outpainter.inpaint(
                            image: mc.image, hole: mc.hole, options: options, guide: guideProvider,
                            progress: report, isCancelled: { flag.isCancelled })
                    } else {
                        filled = try Outpainter.outpaint(
                            source: rgb, canvasWidth: W, canvasHeight: H,
                            originX: Int(rect.minX), originY: Int(rect.minY),
                            options: options, guide: guideProvider,
                            progress: report, isCancelled: { flag.isCancelled })
                    }
                    guard let image = filled.makeCGImage() else { continue }
                    let info = GenerationInfo(id: UUID(), date: Date(), width: W, height: H, smart: smart,
                                              style: job.style, seed: job.seed, favorite: false,
                                              kind: fill ? "fill" : "expand", engine: useFlux ? fluxModelToUse.historyTag : nil)
                    if let key { try? HistoryStore.saveImage(image, key: key, id: info.id) }
                    let thumb = ImageFiles.thumbnail(of: image)
                    await model.add(Generation(info: info, thumbnail: thumb), image: image,
                                    selectIt: i == 0, flag: flag)
                }
            } catch {
                failure = error
            }
            if useFlux, fluxAccountID != nil {
                await MainActor.run { FluxAccounts.shared.refreshCredits() }
            }
            await model.finish(failure, flag: flag)
        }
    }

    private func add(_ g: Generation, image: CGImage, selectIt: Bool, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        generations.append(g)
        imageCache[g.id] = image
        if showFavoritesOnly { showFavoritesOnly = false }
        if selectIt { selectedID = g.id }
        persistIndex()
    }

    private func setStage(_ text: String, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        stage = text
    }

    private func updateProgress(_ p: Double, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        progress = p
    }

    private func finish(_ error: Error?, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        isProcessing = false
        cancelFlag = nil
        if let error, !(error is OutpaintCancelled) { errorMessage = error.localizedDescription }
    }

    func cancel() {
        cancelFlag?.cancel()
        cancelFlag = nil
        isProcessing = false
        progress = 0
    }
}
