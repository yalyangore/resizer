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

/// Progress of several parallel jobs (0...1 each) → overall fraction.
final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double]
    init(count: Int) { values = [Double](repeating: 0, count: max(1, count)) }
    /// Stores job `i`'s progress (never going back) and returns the average.
    func set(_ i: Int, _ p: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        if i < values.count { values[i] = max(values[i], min(1, p)) }
        return values.reduce(0, +) / Double(values.count)
    }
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

enum FillIntent: String, CaseIterable, Identifiable {
    case generate, remove
    var id: String { rawValue }
    var name: String { self == .generate ? "Домалювати" : "Прибрати об'єкт" }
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
    /// Share of the source that is (semi-)transparent, 0...1.
    @Published private(set) var transparencyShare: Double = 0
    /// Optional description of what should appear (FLUX only).
    @Published var prompt: String = ""
    var fluxReady: Bool { FluxAccounts.shared.isSignedIn }

    /// Fill mode: generate new content, or remove an object and rebuild the background.
    @Published var fillIntent: FillIntent = .generate
    /// FLUX: invent new scenery around the original instead of continuing its background.
    @Published var fluxNewScene: Bool = UserDefaults.standard.bool(forKey: "fluxNewScene") {
        didSet { UserDefaults.standard.set(fluxNewScene, forKey: "fluxNewScene") }
    }
    /// FLUX Outpainting "fast" mode.
    @Published var fluxFast: Bool = UserDefaults.standard.bool(forKey: "fluxFast") {
        didSet { UserDefaults.standard.set(fluxFast, forKey: "fluxFast") }
    }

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
        // Transparency is read from the full-resolution file (thumbnails can lose alpha).
        transparentMask = ImageFiles.transparency(url: url, width: img.width, height: img.height)
            ?? ImageFiles.transparency(of: img)
        hasTransparency = transparentMask != nil
        transparencyShare = transparentMask.map { m in Double(m.reduce(0) { $0 + ($1 ? 1 : 0) }) / Double(max(1, m.count)) } ?? 0
        mask.reset(width: img.width, height: img.height)
        mode = .expand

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

    /// What a run produces, computed on the main actor and handed to the worker.
    private struct Job: @unchecked Sendable {
        let style: VariantStyle
        let seed: UInt64
    }

    /// Creates `count` variants (default: `variantCount`). Offline variants differ
    /// by engine preset and seed and run one after another; FLUX variants are
    /// submitted to the service at the same time.
    func run(count: Int? = nil) {
        guard canRun, let source else { return }
        if engine == .flux && !fluxReady {
            errorMessage = "Щоб генерувати через FLUX, увійдіть в акаунт — іконка 👤 внизу панелі."
            return
        }
        let useFlux = engine == .flux
        let fill = mode == .fill
        let erase = fill && fillIntent == .remove
        let fluxModelToUse = effectiveFluxModel
        let fluxKey = FluxAccounts.shared.activeKey
        let fluxAccountID = FluxAccounts.shared.activeID
        let fast = fluxFast
        let newScene = fluxNewScene
        let promptText = prompt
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
        let jobs: [Job] = (0..<n).map { i in
            Job(style: styles[(offset + i) % styles.count], seed: UInt64.random(in: 1...UInt64.max))
        }
        let smart = !useFlux && useSmartMode && smartModeAvailable
        let key = historyKey
        let kind = erase ? "erase" : (fill ? "fill" : "expand")
        let engineTag: String? = useFlux ? (erase ? "flux-erase" : fluxModelToUse.historyTag) : nil

        // With a small fill area the neural guide is computed on a crop around it,
        // which makes it sharper; tell the engine it may start at a finer level.
        var guideResolution = 256
        if let fh = fillHole, let crop = LaMaGuide.cropRect(hole: fh, width: W, height: H) {
            let ratio = Double(max(W, H)) / Double(max(crop.width, crop.height))
            guideResolution = Int(256 * min(8, max(1, ratio)))
        }

        let flag = CancelFlag()
        cancelFlag = flag
        isProcessing = true
        progress = 0
        stage = n > 1 ? "Варіант 1 з \(n)…" : "Домальовую…"
        errorMessage = nil
        notice = nil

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
                // Canvas + mask of everything to synthesise.
                let canvas: RGBImage
                var hole: [Bool]
                if let fh = fillHole {
                    canvas = rgb
                    hole = fh
                } else {
                    let c = Outpainter.canvas(source: rgb, width: W, height: H,
                                              originX: Int(rect.minX), originY: Int(rect.minY))
                    canvas = c.image
                    hole = c.hole
                    if let ea = expandAlpha {
                        let rw = Int(rect.width), ox = Int(rect.minX), oy = Int(rect.minY)
                        for y in 0..<Int(rect.height) {
                            for x in 0..<rw where ea[y * rw + x] {
                                let cx = ox + x, cy = oy + y
                                if cx >= 0 && cx < W && cy >= 0 && cy < H { hole[cy * W + cx] = true }
                            }
                        }
                    }
                }
                let plainExpand = fillHole == nil && expandAlpha == nil
                let finalHole = hole

                func store(_ filled: RGBImage, job: Job, index: Int) async {
                    guard let image = filled.makeCGImage() else { return }
                    var info = GenerationInfo(id: UUID(), date: Date(), width: W, height: H, smart: smart,
                                              style: job.style, seed: job.seed, favorite: false,
                                              kind: kind, engine: engineTag)
                    info.originX = Int(rect.minX); info.originY = Int(rect.minY)
                    info.originW = Int(rect.width); info.originH = Int(rect.height)
                    if let key {
                        try? HistoryStore.saveImage(image, key: key, id: info.id)
                        HistoryStore.saveMask(finalHole, width: W, height: H, key: key, id: info.id)
                    }
                    let thumb = ImageFiles.thumbnail(of: image)
                    await model.add(Generation(info: info, thumbnail: thumb), image: image,
                                    selectIt: index == 0, flag: flag)
                }

                if useFlux {
                    // All variants at once: the service works on them in parallel.
                    let label = n > 1 ? "FLUX: генерую \(n) варіанти паралельно…" : "FLUX: генерація…"
                    await model.setStage(label, flag: flag)
                    await model.updateProgress(0.02, flag: flag)
                    let tracker = ProgressTracker(count: n)
                    var failures: [Error] = []
                    var succeeded = 0
                    await withTaskGroup(of: (Int, Result<RGBImage, Error>).self) { group in
                        for (i, job) in jobs.enumerated() {
                            group.addTask {
                                do {
                                let filled = try await FluxClient.generate(
                                    model: fluxModelToUse, canvas: canvas, hole: finalHole,
                                    original: plainExpand ? rect : nil,
                                    prompt: promptText, seed: job.seed, apiKey: fluxKey,
                                    erase: erase, fast: fast, newScene: newScene,
                                    isCancelled: { flag.isCancelled },
                                    status: { text in
                                        let t = n > 1 ? "\(text) (\(n) варіанти паралельно)" : text
                                        if i == 0 { Task { @MainActor in model.setStage(t, flag: flag) } }
                                    },
                                    progress: { p in
                                        let overall = tracker.set(i, p)
                                        Task { @MainActor in model.updateProgress(overall, flag: flag) }
                                    })
                                return (i, .success(filled))
                                } catch {
                                    return (i, .failure(error))
                                }
                            }
                        }
                        var done = 0
                        var first = true
                        for await (i, outcome) in group {
                            done += 1
                            switch outcome {
                            case .success(let filled):
                                await store(filled, job: jobs[i], index: first ? 0 : i + 1)
                                first = false
                                succeeded += 1
                            case .failure(let error):
                                failures.append(error)
                            }
                            let overall = tracker.set(i, 1)
                            await model.updateProgress(overall, flag: flag)
                            if n > 1 && done < n { await model.setStage("FLUX: готово \(done) з \(n)…", flag: flag) }
                        }
                    }
                    if flag.isCancelled { throw OutpaintCancelled() }
                    if succeeded == 0, let first = failures.first { throw first }
                    if !failures.isEmpty {
                        let moderated = failures.filter { ($0 as? FluxClient.Failure)?.moderated == true }.count
                        let note = moderated == failures.count
                            ? "\(failures.count) з \(n) варіантів FLUX відхилив модерацією (навіть після повторів). Решту збережено."
                            : "\(failures.count) з \(n) варіантів не вдалося: \(failures[0].localizedDescription) Решту збережено."
                        await model.setNotice(note, flag: flag)
                    }
                } else {
                    for (i, job) in jobs.enumerated() {
                        if flag.isCancelled { throw OutpaintCancelled() }
                        let label = n > 1 ? "Варіант \(i + 1) з \(n)…" : "Домальовую…"
                        await model.setStage(label, flag: flag)
                        var options = Outpainter.Options()
                        job.style.apply(to: &options)
                        options.seed = job.seed
                        options.guideResolution = guideResolution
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
                        let filled: RGBImage
                        if plainExpand {
                            filled = try Outpainter.outpaint(
                                source: rgb, canvasWidth: W, canvasHeight: H,
                                originX: Int(rect.minX), originY: Int(rect.minY),
                                options: options, guide: guideProvider,
                                progress: report, isCancelled: { flag.isCancelled })
                        } else {
                            filled = try Outpainter.inpaint(
                                image: canvas, hole: finalHole, options: options, guide: guideProvider,
                                progress: report, isCancelled: { flag.isCancelled })
                        }
                        // Same seam treatment as the FLUX results: tone steps along the
                        // border are blended away (Poisson) inside the generated area.
                        let blended = MaskOps.composite(base: canvas, fill: filled, hole: finalHole)
                        await store(blended, job: job, index: i)
                    }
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

    // MARK: Upscaling

    var canUpscale: Bool { Upscaler.shared.isAvailable && !isProcessing && (selectedImage ?? source) != nil }

    /// Upscales the selected generation (or the original when none is selected)
    /// by 2 or 4 with Real-ESRGAN; the result is added as a new generation.
    func upscale(factor: Int) {
        guard canUpscale, let image = selectedImage ?? source else { return }
        guard Upscaler.canUpscale(width: image.width, height: image.height, factor: factor) else {
            errorMessage = "Завеликий результат: \(image.width * factor) × \(image.height * factor). Спробуйте ×2 або менше зображення."
            return
        }
        let base = selectedInfo
        let key = historyKey
        let flag = CancelFlag()
        cancelFlag = flag
        isProcessing = true
        progress = 0
        stage = "Збільшую ×\(factor)…"
        errorMessage = nil
        let model = self
        Task.detached(priority: .userInitiated) {
            var failure: Error?
            do {
                guard let rgb = RGBImage(cgImage: image, width: image.width, height: image.height) else {
                    throw NSError(domain: "Resizer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Не вдалося прочитати пікселі зображення."])
                }
                var lastSent = -1.0
                let up = try Upscaler.shared.upscale(rgb, factor: factor, progress: { p in
                    guard p - lastSent >= 0.01 || p >= 1 else { return }
                    lastSent = p
                    Task { @MainActor in model.updateProgress(p, flag: flag) }
                }, isCancelled: { flag.isCancelled })
                guard let cg = up.makeCGImage() else { throw NSError(domain: "Resizer", code: 4) }
                var info = GenerationInfo(id: UUID(), date: Date(), width: up.width, height: up.height,
                                          smart: false, style: .balanced, seed: 0, favorite: false,
                                          kind: "upscale", engine: "esrgan")
                if let r = base?.originRect {
                    info.originX = Int(r.minX) * factor; info.originY = Int(r.minY) * factor
                    info.originW = Int(r.width) * factor; info.originH = Int(r.height) * factor
                } else {
                    info.originX = 0; info.originY = 0; info.originW = up.width; info.originH = up.height
                }
                if let key { try? HistoryStore.saveImage(cg, key: key, id: info.id) }
                await model.add(Generation(info: info, thumbnail: ImageFiles.thumbnail(of: cg)), image: cg,
                                selectIt: true, flag: flag)
            } catch {
                failure = error
            }
            await model.finish(failure, flag: flag)
        }
    }

    // MARK: PSD export

    /// Saves the selected generation as a layered Photoshop document:
    /// "Згенеровано" (the full result), "Оригінал" (on top, at its position) and a
    /// hidden "Маска" layer showing the generated area.
    func exportPSDPanel() {
        guard let image = selectedImage, let info = selectedInfo, let source else { return }
        let panel = NSSavePanel()
        if let psd = UTType(filenameExtension: "psd") { panel.allowedContentTypes = [psd] }
        panel.nameFieldStringValue = "\(sourceName.isEmpty ? "image" : sourceName)-\(info.width)x\(info.height).psd"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let key = historyKey
        let alpha = transparentMask
        isProcessing = true
        stage = "Зберігаю PSD…"
        progress = 0
        let flag = CancelFlag()
        cancelFlag = flag
        let model = self
        Task.detached(priority: .userInitiated) {
            var failure: Error?
            do {
                let data = try AppModel.buildPSD(result: image, info: info, source: source, key: key, sourceAlpha: alpha)
                try data.write(to: url, options: .atomic)
            } catch {
                failure = error
            }
            await model.finish(failure, flag: flag)
        }
    }

    nonisolated static func buildPSD(result: CGImage, info: GenerationInfo, source: CGImage,
                                     key: String?, sourceAlpha: [Bool]?) throws -> Data {
        let W = result.width, H = result.height
        guard let res = RGBImage(cgImage: result, width: W, height: H) else {
            throw NSError(domain: "Resizer", code: 5, userInfo: [NSLocalizedDescriptionKey: "Не вдалося підготувати PSD."])
        }
        var composite = [UInt8](repeating: 0, count: W * H * 3)
        var genRGBA = [UInt8](repeating: 255, count: W * H * 4)
        for i in 0..<(W * H) {
            for c in 0..<3 {
                let v = UInt8(max(0, min(255, res.pixels[3 * i + c].rounded())))
                composite[3 * i + c] = v
                genRGBA[4 * i + c] = v
            }
        }
        var layers = [PSDLayer(name: "Згенеровано", width: W, height: H, rgba: genRGBA)]

        // Original on top, transparent where something was generated.
        let rect = info.originRect ?? CGRect(x: 0, y: 0, width: W, height: H)
        let rw = Int(rect.width), rh = Int(rect.height)
        let mask = key.flatMap { HistoryStore.loadMask(key: $0, id: info.id, width: W, height: H) }
        if rw > 0, rh > 0, let orig = RGBImage(cgImage: source, width: rw, height: rh) {
            var rgba = [UInt8](repeating: 0, count: rw * rh * 4)
            let alphaScaled = sourceAlpha.map { MaskOps.resample($0, w: source.width, h: source.height, toW: rw, toH: rh) }
            for y in 0..<rh {
                for x in 0..<rw {
                    let i = y * rw + x
                    let cx = Int(rect.minX) + x, cy = Int(rect.minY) + y
                    var visible = true
                    if let m = mask, cx >= 0, cx < W, cy >= 0, cy < H, m[cy * W + cx] { visible = false }
                    if let a = alphaScaled, a[i] { visible = false }
                    for c in 0..<3 { rgba[4 * i + c] = UInt8(max(0, min(255, orig.pixels[3 * i + c].rounded()))) }
                    rgba[4 * i + 3] = visible ? 255 : 0
                }
            }
            layers.append(PSDLayer(name: "Оригінал", left: Int(rect.minX), top: Int(rect.minY),
                                   width: rw, height: rh, rgba: rgba))
        }
        if let m = mask {
            var rgba = [UInt8](repeating: 0, count: W * H * 4)
            for i in 0..<(W * H) where m[i] {
                rgba[4 * i] = 255; rgba[4 * i + 1] = 0; rgba[4 * i + 2] = 255; rgba[4 * i + 3] = 255
            }
            layers.append(PSDLayer(name: "Маска (згенерована область)", width: W, height: H, rgba: rgba,
                                   hidden: true, opacity: 128))
        }
        return PSDWriter.write(width: W, height: H, composite: composite, layers: layers)
    }

    private func add(_ g: Generation, image: CGImage, selectIt: Bool, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        generations.append(g)
        imageCache[g.id] = image
        if showFavoritesOnly { showFavoritesOnly = false }
        if selectIt { selectedID = g.id }
        persistIndex()
    }

    /// Non-blocking message shown after a run (some variants failed).
    @Published var notice: String?

    private func setNotice(_ text: String, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        notice = text
    }

    private func setStage(_ text: String, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        stage = text
    }

    private func updateProgress(_ p: Double, flag: CancelFlag) {
        guard cancelFlag === flag else { return }
        progress = max(progress, p)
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
