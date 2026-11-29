import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var isDropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 280)
                .background(.regularMaterial)
            Divider()
            PreviewArea()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

                    section("Новий розмір") {
                        HStack {
                            sizeField("Ширина", value: $model.targetWidth)
                            Text("×").foregroundStyle(.secondary)
                            sizeField("Висота", value: $model.targetHeight)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                            ForEach(AspectPreset.all) { preset in
                                Button(preset.name) { model.applyPreset(preset) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        HStack(spacing: 6) {
                            Button("Ширше ×1.5") { model.scaleCanvas(width: 1.5, height: 1) }
                            Button("Вище ×1.5") { model.scaleCanvas(width: 1, height: 1.5) }
                            Button("Скинути") { model.resetCanvas() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    section("Положення оригіналу") {
                        AnchorPicker(anchor: $model.anchor)
                        Toggle("Не збільшувати оригінал", isOn: $model.keepOriginalScale)
                            .help("Увімкнено: оригінал лишається свого розміру, а все довкола домальовується. Вимкнено: оригінал масштабується, щоб заповнити полотно по одній осі.")
                    }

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
                                Label("Домалювати", systemImage: "wand.and.stars")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!model.canRun)
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                        if model.result != nil {
                            Button {
                                model.savePanel()
                            } label: {
                                Label("Зберегти…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                        }
                    }
                } else {
                    Text("Перетягніть зображення у вікно або відкрийте файл. Задайте новий розмір — Resizer домалює відсутні частини, продовжуючи текстури та фон оригіналу.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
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
            let W = CGFloat(max(model.targetWidth, 1)), H = CGFloat(max(model.targetHeight, 1))
            let scale = min((geo.size.width - 48) / W, (geo.size.height - 48) / H)
            let size = CGSize(width: max(W * scale, 1), height: max(H * scale, 1))

            ZStack {
                if let source = model.source {
                    if let result = model.result {
                        Image(decorative: result, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: size.width, height: size.height)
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

/// Marks the area that will be synthesised.
private struct Checkerboard: View {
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
