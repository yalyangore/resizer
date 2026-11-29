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

                    Picker("", selection: $model.mode) {
                        ForEach(EditMode.allCases) { Text($0.shortName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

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
                            TextField("Що має з'явитися (необов'язково)", text: $model.prompt, axis: .vertical)
                                .lineLimit(1...3)
                                .textFieldStyle(.roundedBorder)
                                .help("Опис англійською працює найкраще, напр. «golden coins and red lanterns». Порожнє поле: FLUX сам продовжить сцену.")
                            let cost = Double(model.variantCount) * FluxClient.approxPricePerImage
                            Text("≈ $\(String(format: "%.2f", cost)) за \(model.variantCount) зобр. Запити йдуть на api.bfl.ai, оплата з вашого рахунку BFL.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            FluxAccountMenu()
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
                        if model.selectedImage != nil {
                            Button {
                                model.savePanel()
                            } label: {
                                Label("Зберегти вибраний…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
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
            UpdatePanel()
                .padding(12)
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

    var body: some View {
        GeometryReader { geo in
            let shown = model.selectedImage
            let W = CGFloat(max(shown?.width ?? model.targetWidth, 1))
            let H = CGFloat(max(shown?.height ?? model.targetHeight, 1))
            let scale = min((geo.size.width - 48) / W, (geo.size.height - 48) / H)
            let size = CGSize(width: max(W * scale, 1), height: max(H * scale, 1))

            ZStack {
                if let source = model.source {
                    if let result = shown {
                        Image(decorative: result, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: size.width, height: size.height)
                            .shadow(radius: 6)
                    } else if model.mode == .fill {
                        let fitScale = min((geo.size.width - 48) / CGFloat(source.width),
                                           (geo.size.height - 48) / CGFloat(source.height))
                        MaskCanvas(mask: model.mask, source: source, scale: max(fitScale, 0.01))
                            .shadow(radius: 6)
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
                        .shadow(radius: 6)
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
    }
}

// MARK: - Fill tools

private struct FillTools: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var mask: MaskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Область для заповнення").font(.headline)
            Text("Позначте червоним, що домалювати: пензлем, прямокутником або автоматично.")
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
            Text(generation.info.isFlux ? "FLUX" : generation.info.style.name + (generation.info.smart ? "" : " · клас."))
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

// MARK: - Updates

struct UpdatePanel: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch updater.state {
            case .idle, .upToDate, .failed:
                Button {
                    updater.check()
                } label: {
                    Label("Перевірити оновлення", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                if updater.state == .upToDate {
                    Text("У вас остання версія (\(updater.currentVersion)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message = updater.failureMessage {
                    Text(message).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .checking:
                ProgressView { Text("Перевіряю оновлення…").font(.caption) }
                    .progressViewStyle(.linear)
            case .available(let version, _):
                Text("Доступна версія \(version) (у вас \(updater.currentVersion))")
                    .font(.callout)
                Button {
                    updater.downloadAndInstall()
                } label: {
                    Label("Оновити й перезапустити", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            case .downloading(let p):
                ProgressView(value: p) { Text("Завантажую оновлення… \(Int(p * 100))%").font(.caption).monospacedDigit() }
                Button("Скасувати") { updater.cancelDownload() }
                    .controlSize(.small)
            case .installing:
                ProgressView { Text("Встановлюю й перезапускаю…").font(.caption) }
                    .progressViewStyle(.linear)
            }
            Text("Версія \(updater.currentVersion)")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .controlSize(.regular)
    }
}

// MARK: - FLUX accounts

func openSettingsWindow() {
    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    NSApp.activate(ignoringOtherApps: true)
}

/// Compact account switcher shown under the engine picker.
struct FluxAccountMenu: View {
    @EnvironmentObject var accounts: FluxAccounts
    @State private var showSignIn = false

    var body: some View {
        HStack {
            if let active = accounts.active {
                Menu {
                    ForEach(accounts.accounts) { acc in
                        Button {
                            accounts.activeID = acc.id
                        } label: {
                            if acc.id == accounts.activeID {
                                Label(acc.name, systemImage: "checkmark")
                            } else {
                                Text(acc.name)
                            }
                        }
                    }
                    Divider()
                    Button("Увійти в інший акаунт…") { showSignIn = true }
                    Button("Керувати акаунтами…") { openSettingsWindow() }
                } label: {
                    Label(active.name, systemImage: "person.crop.circle")
                }
                .fixedSize()
                if let c = accounts.creditsText(active.id) {
                    Text(c).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            } else {
                Button {
                    showSignIn = true
                } label: {
                    Label("Увійти в акаунт FLUX…", systemImage: "person.crop.circle.badge.plus")
                }
            }
        }
        .sheet(isPresented: $showSignIn) {
            FluxSignInSheet()
                .environmentObject(accounts)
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
                    Text("Немає акаунтів. Увійдіть, щоб генерувати через FLUX Fill.")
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
                Text("Акаунти FLUX Fill (Black Forest Labs)")
            } footer: {
                Text("Платна генерація: ≈ $\(String(format: "%.2f", FluxClient.approxPricePerImage)) за зображення з балансу вибраного акаунта. Ключі зберігаються в Keychain цього Mac; «Вийти» видаляє ключ. Зображення й маска надсилаються на api.bfl.ai лише коли обрано «FLUX Fill» і натиснуто «Домалювати».")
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
            Text("Ключ буде видалено з Keychain. Сам акаунт на bfl.ai не зміниться.")
        }
    }
}
