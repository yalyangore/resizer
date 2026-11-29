import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var isDropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: Sidebar.width)
                .background(.regularMaterial)
            Divider()
            VStack(spacing: 0) {
                PreviewArea()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.source != nil && !model.generations.isEmpty {
                    Divider()
                    GenerationStrip()
                }
            }
            .background(Color(nsColor: .underPageBackgroundColor))
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .padding(12)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let provider = providers.first else { return false }
            let target = model
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in target.open(url: url) } }
            }
            return true
        }
        .alert("Помилка", isPresented: Binding(get: { model.errorMessage != nil },
                                               set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    static let width: CGFloat = 300
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button {
                    model.openPanel()
                } label: {
                    Label("Відкрити зображення…", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)

                if model.source != nil {
                    section("Оригінал") {
                        Text(model.sourceName).lineLimit(1).truncationMode(.middle)
                        Text("\(model.sourceSize.w) × \(model.sourceSize.h) px")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }

                    if model.hasTransparency {
                        Label("Прозорих ділянок: \(String(format: "%.0f", max(1, model.transparencyShare * 100)))% — їх теж буде домальовано",
                              systemImage: "checkerboard.rectangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if model.mode == .fill {
                        FillTools(mask: model.mask)
                    } else {
                    section("Новий розмір") {
                        HStack {
                            sizeField("Ширина", value: $model.targetWidth)
                            Text("×").foregroundStyle(.secondary)
                            sizeField("Висота", value: $model.targetHeight)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                            ForEach(AspectPreset.all) { preset in
                                Button { model.applyPreset(preset) } label: {
                                    Text(preset.name).frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                            Button { model.scaleCanvas(width: 1.5, height: 1) } label: {
                                Text("Ширше ×1.5").lineLimit(1).frame(maxWidth: .infinity)
                            }
                            Button { model.scaleCanvas(width: 1, height: 1.5) } label: {
                                Text("Вище ×1.5").lineLimit(1).frame(maxWidth: .infinity)
                            }
                            Button { model.resetCanvas() } label: {
                                Text("Скинути").lineLimit(1).frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    section("Положення оригіналу") {
                        AnchorPicker(anchor: $model.anchor)
                        Toggle("Не збільшувати оригінал", isOn: $model.keepOriginalScale)
                            .help("Увімкнено: оригінал лишається свого розміру, а все довкола домальовується. Вимкнено: оригінал масштабується, щоб заповнити полотно по одній осі.")
                    }
                    }

                    section("Генерація") {
                        Picker("", selection: $model.engine) {
                            ForEach(Engine.allCases) { Text($0.name).tag($0) }
                        }
                        .labelsHidden()
                        if model.engine == .flux {
                            Picker("Модель", selection: $model.fluxModel) {
                                ForEach(FluxModel.allCases) { m in
                                    Text(m.shortName).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .help(FluxModel.allCases.map { "\($0.name): \($0.help)" }.joined(separator: "\n"))
                            if model.effectiveFluxModel != model.fluxModel {
                                Text(model.mode == .fill
                                     ? "Outpainting лише розширює полотно — для заповнення області буде використано FLUX.2."
                                     : "У зображенні є прозорі ділянки — Outpainting їх не заповнює, тому буде використано FLUX.2.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text(model.fluxModel.help)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            TextField("Що має з'явитися — англійською (необов'язково)", text: $model.prompt, axis: .vertical)
                                .lineLimit(1...3)
                                .textFieldStyle(.roundedBorder)
                                .help("Лише англійською, напр. «tiger ears and pots of gold coins». Порожнє поле: FLUX сам продовжить сцену.")
                            if FluxClient.containsNonLatinLetters(model.prompt) {
                                Label("FLUX розуміє лише англійську, а незрозумілий опис малює як «напис». Цей опис не буде надіслано — напишіть англійською, напр. «tiger ears and pots of gold coins».",
                                      systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if model.mode == .fill && model.fillIntent == .remove {
                                Text("Для прибирання об'єктів використовується FLUX Erase.")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if model.effectiveFluxModel == .outpainting {
                                Toggle("Швидкий режим", isOn: $model.fluxFast)
                                    .help("FLUX Outpainting у режимі «fast»: швидше, але може бути трохи менше деталей.")
                            }
                            Picker("Фон", selection: $model.fluxNewScene) {
                                Text("Як в оригіналі").tag(false)
                                Text("Нова сцена").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .help("«Як в оригіналі»: фон продовжується таким, як біля країв (біле лишається білим), домальовуються лише обрізані об'єкти. «Нова сцена»: FLUX вигадує довкола нові деталі й тло.")
                            let cost = Double(model.variantCount) * FluxClient.approxPricePerImage
                            Text("≈ $\(String(format: "%.2f", cost)) за \(model.variantCount) зобр. Запити йдуть на api.bfl.ai, оплата з вашого рахунку BFL.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            FluxAccountHint()
                        }
                    }

                    if model.engine == .offline {
                    section("Якість") {
                        Toggle("Розумний режим (нейромережа)", isOn: $model.useSmartMode)
                            .disabled(!model.smartModeAvailable)
                            .help("Нейромережа LaMa визначає, що має бути в новій області, а алгоритм патчів домальовує справжню текстуру у повній роздільності. Працює офлайн.")
                        if !model.smartModeAvailable {
                            Text("Модель LaMa не входить у цю збірку — доступний лише класичний режим.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    }

                    section("Варіанти") {
                        Stepper(value: $model.variantCount, in: 1...6) {
                            Text("За раз: \(model.variantCount)").monospacedDigit()
                        }
                        .help("Кожен варіант використовує інший стиль (\(VariantStyle.allCases.map(\.name).joined(separator: ", "))) і випадкове зерно. Усі результати зберігаються в стрічці під переглядом.")
                    }

                    section("") {
                        if model.isProcessing {
                            if model.progress <= 0 {
                                ProgressView { Text(model.stage) }
                                    .progressViewStyle(.linear)
                            } else {
                                ProgressView(value: model.progress) {
                                    Text("\(model.stage) \(Int(model.progress * 100))%").monospacedDigit()
                                }
                            }
                            Button("Скасувати", role: .cancel) { model.cancel() }
                        } else {
                            Button {
                                model.run()
                            } label: {
                                Label(model.variantCount == 1 ? "Домалювати" : "Створити \(model.variantCount) варіанти",
                                      systemImage: "wand.and.stars")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!model.canRun)
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                        if let notice = model.notice, !model.isProcessing {
                            Label(notice, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if model.selectedImage != nil {
                            Button {
                                model.savePanel()
                            } label: {
                                Label("Зберегти вибраний…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                            Button {
                                model.exportPSDPanel()
                            } label: {
                                Label("Зберегти PSD з шарами…", systemImage: "square.3.layers.3d")
                                    .frame(maxWidth: .infinity)
                            }
                            .disabled(model.isProcessing)
                            .help("Photoshop: шари «Згенеровано», «Оригінал» і прихована «Маска»")
                        }
                        if Upscaler.shared.isAvailable && model.source != nil {
                            HStack(spacing: 6) {
                                Text(model.selectedImage == nil ? "Збільшити оригінал:" : "Збільшити вибраний:")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("×2") { model.upscale(factor: 2) }
                                Button("×4") { model.upscale(factor: 4) }
                            }
                            .controlSize(.small)
                            .disabled(!model.canUpscale)
                            .help("Real-ESRGAN (офлайн): збільшує роздільність з відновленням деталей. Результат з'явиться в стрічці генерацій.")
                        }
                    }
                } else {
                    Text("Перетягніть зображення (JPEG, PNG, HEIC, TIFF, PSD, PSB…) у вікно або відкрийте файл. Задайте новий розмір — Resizer домалює відсутні частини, продовжуючи текстури та фон оригіналу.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(width: Sidebar.width, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom) {
            BottomBar()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty {
                Text(title).font(.headline)
            }
            content()
        }
    }

    private func sizeField(_ title: String, value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
        }
    }
}

private struct AnchorPicker: View {
    @Binding var anchor: Anchor

    var body: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(0..<3) { row in
                GridRow {
                    ForEach(0..<3) { col in
                        let a = Anchor(rawValue: row * 3 + col)!
                        Button {
                            anchor = a
                        } label: {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(a == anchor ? Color.accentColor : Color.secondary.opacity(0.25))
                                .frame(width: 26, height: 20)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - Preview

private struct PreviewArea: View {
    @EnvironmentObject var model: AppModel
    /// Zoom relative to "fit to window".
    @State private var zoom: CGFloat = 1
    @State private var pinchBase: CGFloat = 1
    @State private var compare = false
    @State private var split: CGFloat = 0.5

    /// Pixel size of what is shown.
    private var contentSize: CGSize {
        if let img = model.selectedImage { return CGSize(width: img.width, height: img.height) }
        if model.mode == .fill, let s = model.source { return CGSize(width: s.width, height: s.height) }
        return CGSize(width: max(model.targetWidth, 1), height: max(model.targetHeight, 1))
    }

    var body: some View {
        GeometryReader { geo in
            let cs = contentSize
            let fit = max(0.01, min((geo.size.width - 48) / cs.width, (geo.size.height - 48) / cs.height))
            let scale = fit * zoom
            let size = CGSize(width: max(cs.width * scale, 1), height: max(cs.height * scale, 1))

            ZStack {
                if let source = model.source {
                    ScrollView([.horizontal, .vertical]) {
                        content(source: source, scale: scale, size: size)
                            .frame(width: size.width, height: size.height)
                            .shadow(radius: 6)
                            .padding(24)
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { v in zoom = min(16, max(0.25, pinchBase * v)) }
                            .onEnded { _ in pinchBase = zoom }
                    )
                    .overlay(alignment: .bottomTrailing) {
                        zoomControls(fit: fit).padding(12)
                    }
                    .overlay(alignment: .topLeading) {
                        if model.selectedImage != nil {
                            Toggle(isOn: $compare) { Label("До / після", systemImage: "rectangle.split.2x1") }
                                .toggleStyle(.button)
                                .controlSize(.small)
                                .padding(12)
                                .help("Порівняти з оригіналом: тягніть розділювач")
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 48, weight: .light))
                        Text("Перетягніть зображення сюди")
                            .font(.title3)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onChange(of: model.selectedID) { _ in if model.selectedID == nil { compare = false } }
        .onChange(of: model.sourceName) { _ in zoom = 1; pinchBase = 1; compare = false }
    }

    @ViewBuilder
    private func content(source: CGImage, scale: CGFloat, size: CGSize) -> some View {
        if let result = model.selectedImage {
            ZStack(alignment: .topLeading) {
                Image(decorative: result, scale: 1)
                    .resizable()
                    .interpolation(scale > 2 ? .none : .high)
                    .frame(width: size.width, height: size.height)
                if compare {
                    beforeView(source: source, scale: scale, size: size)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, size.width * split))
                        }
                    divider(size: size)
                    // Corner labels.
                    HStack {
                        compareLabel("До")
                        Spacer()
                        compareLabel("Після")
                    }
                    .padding(10)
                    .frame(width: size.width)
                    .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "compare")
            .contentShape(Rectangle())
            // While comparing, dragging anywhere on the image moves the divider.
            .gesture(compare ? DragGesture(minimumDistance: 0, coordinateSpace: .named("compare"))
                .onChanged { g in split = min(1, max(0, g.location.x / size.width)) } : nil)
        } else if model.mode == .fill {
            MaskCanvas(mask: model.mask, source: source, scale: scale)
        } else {
            let r = model.placement
            ZStack(alignment: .topLeading) {
                Checkerboard()
                Image(decorative: source, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: r.width * scale, height: r.height * scale)
                    .offset(x: r.minX * scale, y: r.minY * scale)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
        }
    }

    /// The original as it sat on this generation's canvas.
    private func beforeView(source: CGImage, scale: CGFloat, size: CGSize) -> some View {
        let r = model.selectedInfo?.originRect ?? CGRect(origin: .zero, size: contentSize)
        return ZStack(alignment: .topLeading) {
            Checkerboard()
            Image(decorative: source, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: r.width * scale, height: r.height * scale)
                .offset(x: r.minX * scale, y: r.minY * scale)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
    }

    private func divider(size: CGSize) -> some View {
        ZStack {
            Rectangle().fill(Color.white).frame(width: 2).shadow(color: .black.opacity(0.4), radius: 2)
            Circle().fill(Color.white).frame(width: 30, height: 30).shadow(color: .black.opacity(0.35), radius: 3)
                .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 12, weight: .bold)).foregroundStyle(.black))
        }
        .frame(width: 30, height: size.height)
        .position(x: size.width * split, y: size.height / 2)
        .allowsHitTesting(false)   // the whole image handles the drag
    }

    private func compareLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.bold())
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.white)
    }

    private func zoomControls(fit: CGFloat) -> some View {
        HStack(spacing: 2) {
            Button { setZoom(zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Зменшити")
            Button { setZoom(1) } label: { Text("Вмістити").font(.caption) }
                .help("Вмістити у вікно")
            Button { setZoom(1 / fit) } label: { Text("\(Int((fit * zoom * 100).rounded()))%").font(.caption).monospacedDigit() }
                .help("Реальний розмір (100%)")
            Button { setZoom(zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Збільшити")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
    }

    private func setZoom(_ z: CGFloat) {
        zoom = min(16, max(0.25, z))
        pinchBase = zoom
    }
}

// MARK: - Fill tools

private struct FillTools: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var mask: MaskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Область для заповнення").font(.headline)
            Picker("", selection: $model.fillIntent) {
                ForEach(FillIntent.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("«Прибрати об'єкт»: зафарбуйте зайве — його буде прибрано разом із фоном під ним відновлено.")
            Text(model.fillIntent == .remove
                 ? "Зафарбуйте червоним те, що треба прибрати (людину, напис, логотип…)."
                 : "Позначте червоним, що домалювати: пензлем, прямокутником або автоматично.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Інструмент", selection: $mask.tool) {
                ForEach(MaskTool.allCases) { t in
                    Image(systemName: t.icon).help(t.name).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(mask.tool.name).font(.caption).foregroundStyle(.secondary)
            if mask.tool != .rectangle {
                HStack {
                    Text("Розмір").font(.caption)
                    Slider(value: $mask.brushRadius, in: 2...400)
                    Text("\(Int(mask.brushRadius * 2)) px").font(.caption).monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            }
            Button {
                if let source = model.source { mask.selectBorderBackground(of: source) }
            } label: {
                Label("Виділити чорні/прозорі поля", systemImage: "wand.and.rays")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            }
            .help("Чорні або прозорі ділянки, що торкаються краю кадру (як поля навколо картинки). Темні місця всередині зображення не чіпаються.")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                Button { mask.undo() } label: {
                    Label("Назад", systemImage: "arrow.uturn.backward").lineLimit(1).frame(maxWidth: .infinity)
                }
                .disabled(!mask.canUndo)
                .keyboardShortcut("z", modifiers: .command)
                .help("Скасувати останню дію (⌘Z)")
                Button { mask.invert() } label: {
                    Label("Інверсія", systemImage: "circle.lefthalf.filled").lineLimit(1).frame(maxWidth: .infinity)
                }
                .help("Інвертувати маску")
                Button(role: .destructive) { mask.clear() } label: {
                    Label("Очистити", systemImage: "xmark").lineLimit(1).frame(maxWidth: .infinity)
                }
                .disabled(mask.isEmpty)
            }
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
            if !mask.isEmpty {
                Text("Виділено \(String(format: "%.1f", mask.coverage * 100))% зображення")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Generations

private struct GenerationStrip: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Генерації").font(.headline)
                Text("\(model.generations.count)").foregroundStyle(.secondary).monospacedDigit()
                if let info = model.selectedInfo {
                    Text("· \(info.title) · \(info.subtitle)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Toggle(isOn: $model.showFavoritesOnly) { Label("Лише найкращі", systemImage: "star.fill") }
                    .toggleStyle(.button)
                    .controlSize(.small)
                Button {
                    model.selectedID = nil
                } label: {
                    Label(model.mode == .fill ? "Маска" : "Макет", systemImage: "rectangle.dashed")
                }
                .controlSize(.small)
                .help("Повернутися до редагування (розміщення або маски) з поточними налаштуваннями")
                Button {
                    model.run()
                } label: {
                    Label("Ще варіанти", systemImage: "plus.square.on.square")
                }
                .controlSize(.small)
                .disabled(!model.canRun)
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Очистити", systemImage: "trash")
                }
                .controlSize(.small)
                .disabled(model.isProcessing)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(model.visibleGenerations) { g in
                            GenerationTile(generation: g, selected: g.id == model.selectedID)
                                .id(g.id)
                                .onTapGesture { model.selectedID = g.id }
                                .contextMenu {
                                    Button(g.info.favorite ? "Зняти позначку «найкращий»" : "Позначити як найкращий") {
                                        model.toggleFavorite(g.id)
                                    }
                                    Button("Зберегти…") {
                                        model.selectedID = g.id
                                        model.savePanel()
                                    }
                                    Divider()
                                    Button("Видалити", role: .destructive) { model.delete(g.id) }
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: model.selectedID) { id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
            }
            .frame(height: 118)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .confirmationDialog("Видалити генерації цього зображення?", isPresented: $confirmClear) {
            Button("Видалити все, крім найкращих", role: .destructive) { model.clearHistory(keepFavorites: true) }
            Button("Видалити все", role: .destructive) { model.clearHistory(keepFavorites: false) }
        }
        .background {
            // ⌘[ / ⌘] switch between generations.
            Group {
                Button("") { model.selectNeighbour(-1) }.keyboardShortcut("[", modifiers: .command)
                Button("") { model.selectNeighbour(1) }.keyboardShortcut("]", modifiers: .command)
            }
            .opacity(0)
        }
    }
}

private struct GenerationTile: View {
    @EnvironmentObject var model: AppModel
    let generation: Generation
    let selected: Bool

    var body: some View {
        VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumb = generation.thumbnail {
                        Image(decorative: thumb, scale: 1).resizable().scaledToFit()
                    } else {
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 130, height: 80)
                .background(Color.black.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 3))

                Button {
                    model.toggleFavorite(generation.id)
                } label: {
                    Image(systemName: generation.info.favorite ? "star.fill" : "star")
                        .foregroundStyle(generation.info.favorite ? Color.yellow : Color.white)
                        .shadow(radius: 2)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help("Найкращий")
            }
            Text(generation.info.isFlux || generation.info.isUpscale ? generation.info.engineName : generation.info.style.name + (generation.info.smart ? "" : " · клас."))
                .font(.caption2)
                .foregroundStyle(selected ? .primary : .secondary)
                .lineLimit(1)
        }
        .frame(width: 130)
        .contentShape(Rectangle())
    }
}

/// Marks the area that will be synthesised.
struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 10
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.85)))
            var y: CGFloat = 0
            var row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : cell
                while x < size.width {
                    ctx.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(Color(white: 0.72)))
                    x += cell * 2
                }
                y += cell
                row += 1
            }
        }
    }
}

// MARK: - Bottom bar (update + account icons)

struct BottomBar: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        HStack(spacing: 10) {
            UpdateIconButton()
            AccountIconButton()
            Spacer()
            Text("v\(updater.currentVersion)")
                .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
        }
    }
}

/// Round icon button used in the bottom bar.
private struct RoundIcon<Content: View>: View {
    var highlighted = false
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Circle().fill(highlighted ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.15))
            content
        }
        .frame(width: 30, height: 30)
        .contentShape(Circle())
    }
}

private struct Badge: View {
    var body: some View {
        Circle().fill(Color.red).frame(width: 9, height: 9)
            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
    }
}

struct UpdateIconButton: View {
    @EnvironmentObject var updater: Updater
    @State private var showPopover = false

    private var hasUpdate: Bool {
        if case .available = updater.state { return true }
        return false
    }

    var body: some View {
        Button {
            showPopover = true
            switch updater.state {
            case .idle, .upToDate, .failed: updater.check()
            default: break
            }
        } label: {
            RoundIcon(highlighted: hasUpdate) {
                switch updater.state {
                case .checking, .installing:
                    ProgressView().controlSize(.small)
                case .downloading(let p):
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
                        Circle().trim(from: 0, to: p)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .padding(6)
                default:
                    Image(systemName: hasUpdate ? "arrow.down" : "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .overlay(alignment: .topTrailing) { if hasUpdate { Badge() } }
        }
        .buttonStyle(.plain)
        .help(hasUpdate ? "Доступне оновлення" : "Перевірити оновлення")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            UpdatePopover().environmentObject(updater).padding(14).frame(width: 260)
        }
    }
}

private struct UpdatePopover: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Оновлення").font(.headline)
            switch updater.state {
            case .idle, .checking:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Перевіряю…") }
            case .upToDate:
                Label("У вас остання версія (\(updater.currentVersion)).", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .failed(let message):
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("Спробувати ще раз") { updater.check() }
            case .available(let version, _):
                Text("Доступна версія \(version) (у вас \(updater.currentVersion)).")
                Button {
                    updater.downloadAndInstall()
                } label: {
                    Label("Оновити й перезапустити", systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            case .downloading(let p):
                ProgressView(value: p) { Text("Завантажую… \(Int(p * 100))%").monospacedDigit() }
                Button("Скасувати") { updater.cancelDownload() }
            case .installing:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Встановлюю й перезапускаю…") }
            }
        }
    }
}

// MARK: - FLUX accounts

func openSettingsWindow() {
    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    NSApp.activate(ignoringOtherApps: true)
}

/// Shown under the engine picker: who pays, or a hint to sign in.
struct FluxAccountHint: View {
    @EnvironmentObject var accounts: FluxAccounts

    var body: some View {
        if let active = accounts.active {
            Label {
                Text(active.name) + Text(accounts.creditsText(active.id).map { " · " + $0 } ?? "").foregroundColor(.secondary)
            } icon: {
                Image(systemName: "person.crop.circle.fill")
            }
            .font(.caption)
            .lineLimit(1)
        } else {
            Label("Увійдіть в акаунт FLUX — іконка 👤 внизу панелі", systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct AccountIconButton: View {
    @EnvironmentObject var accounts: FluxAccounts
    @State private var showPopover = false
    @State private var showSignIn = false

    var body: some View {
        Button {
            showPopover = true
            accounts.refreshCredits()
        } label: {
            RoundIcon(highlighted: accounts.active != nil) {
                Image(systemName: accounts.active != nil ? "person.crop.circle.fill" : "person.crop.circle.badge.plus")
                    .font(.system(size: 15))
            }
        }
        .buttonStyle(.plain)
        .help(accounts.active.map { "Акаунт FLUX: \($0.name)" } ?? "Увійти в акаунт FLUX")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            AccountPopover(signIn: {
                showPopover = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { showSignIn = true }
            }, close: { showPopover = false })
            .environmentObject(accounts)
            .padding(14)
            .frame(width: 280)
        }
        .sheet(isPresented: $showSignIn) {
            FluxSignInSheet().environmentObject(accounts)
        }
    }
}

private struct AccountPopover: View {
    @EnvironmentObject var accounts: FluxAccounts
    let signIn: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Акаунт FLUX").font(.headline)
            if accounts.accounts.isEmpty {
                Text("Увійдіть своїм ключем API, щоб генерувати через FLUX (платно, з вашого балансу BFL).")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(accounts.accounts) { acc in
                Button {
                    accounts.activeID = acc.id
                } label: {
                    HStack {
                        Image(systemName: acc.id == accounts.activeID ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(acc.id == accounts.activeID ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(acc.name)
                            if let c = accounts.creditsText(acc.id) {
                                Text(c).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Divider()
            Button(action: signIn) {
                Label(accounts.accounts.isEmpty ? "Увійти…" : "Увійти в інший акаунт…", systemImage: "person.crop.circle.badge.plus")
            }
            .buttonStyle(.link)
            if !accounts.accounts.isEmpty {
                Button {
                    close()
                    openSettingsWindow()
                } label: {
                    Label("Керувати акаунтами…", systemImage: "gearshape")
                }
                .buttonStyle(.link)
                if let active = accounts.active {
                    Button(role: .destructive) {
                        accounts.signOut(active.id)
                    } label: {
                        Label("Вийти з «\(active.name)»", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.red)
                }
            }
        }
    }
}

/// "Sign in": name + personal API key, verified against the service.
struct FluxSignInSheet: View {
    @EnvironmentObject var accounts: FluxAccounts
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Вхід в акаунт FLUX").font(.title2.bold())
            Text("Кожен користувач входить своїм ключем API з кабінету Black Forest Labs. Генерації оплачуються з балансу того акаунта, який зараз вибраний.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Ім'я (як показувати в Resizer)").font(.caption).foregroundStyle(.secondary)
                TextField("Напр. Оля", text: $name).textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Ключ API").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Link("Де взяти ключ?", destination: FluxClient.keysPage).font(.caption)
                }
                SecureField("bfl_…", text: $key).textFieldStyle(.roundedBorder)
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Скасувати") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    signIn()
                } label: {
                    if busy { ProgressView().controlSize(.small) } else { Text("Увійти") }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(busy || key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func signIn() {
        busy = true
        error = nil
        Task {
            do {
                let warning = try await accounts.signIn(name: name, key: key)
                busy = false
                if let warning {
                    error = warning
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                }
                dismiss()
            } catch {
                busy = false
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var accounts: FluxAccounts
    @State private var showSignIn = false
    @State private var confirmSignOut: FluxAccount?

    var body: some View {
        Form {
            Section {
                if accounts.accounts.isEmpty {
                    Text("Немає акаунтів. Увійдіть, щоб генерувати через FLUX.")
                        .foregroundStyle(.secondary)
                }
                ForEach(accounts.accounts) { acc in
                    HStack(spacing: 10) {
                        Image(systemName: acc.id == accounts.activeID ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(acc.id == accounts.activeID ? Color.accentColor : Color.secondary)
                            .onTapGesture { accounts.activeID = acc.id }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(acc.name)
                            if let c = accounts.creditsText(acc.id) {
                                Text("Баланс: \(c)").font(.caption).foregroundStyle(.secondary)
                            } else if let e = accounts.creditsError[acc.id] {
                                Text("Баланс недоступний: \(e)").font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        if acc.id != accounts.activeID {
                            Button("Вибрати") { accounts.activeID = acc.id }
                                .controlSize(.small)
                        } else {
                            Button {
                                accounts.refreshCredits()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .help("Оновити баланс")
                        }
                        Button("Вийти", role: .destructive) { confirmSignOut = acc }
                            .controlSize(.small)
                    }
                }
                HStack {
                    Button {
                        showSignIn = true
                    } label: {
                        Label("Увійти в акаунт…", systemImage: "person.crop.circle.badge.plus")
                    }
                    Spacer()
                    Link("Кабінет BFL", destination: FluxClient.keysPage)
                }
            } header: {
                Text("Акаунти FLUX (Black Forest Labs)")
            } footer: {
                Text("Платна генерація: ≈ $\(String(format: "%.2f", FluxClient.approxPricePerImage)) за зображення з балансу вибраного акаунта. Ключі зберігаються у файлі, доступному лише вашому користувачу macOS (~/Library/Application Support/Resizer); «Вийти» видаляє ключ. Зображення надсилаються на api.bfl.ai лише коли обрано «FLUX (платно)» і натиснуто «Домалювати».")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(.vertical, 8)
        .sheet(isPresented: $showSignIn) {
            FluxSignInSheet().environmentObject(accounts)
        }
        .confirmationDialog("Вийти з акаунта «\(confirmSignOut?.name ?? "")»?",
                            isPresented: Binding(get: { confirmSignOut != nil }, set: { if !$0 { confirmSignOut = nil } })) {
            Button("Вийти й видалити ключ", role: .destructive) {
                if let acc = confirmSignOut { accounts.signOut(acc.id) }
                confirmSignOut = nil
            }
        } message: {
            Text("Ключ буде видалено з цього Mac. Сам акаунт на bfl.ai не зміниться.")
        }
    }
}
