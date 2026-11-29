import AppKit
import ResizerCore
import SwiftUI

enum MaskTool: String, CaseIterable, Identifiable {
    case brush, rectangle, eraser
    var id: String { rawValue }
    var name: String {
        switch self {
        case .brush: return "Пензель"
        case .rectangle: return "Прямокутник"
        case .eraser: return "Гумка"
        }
    }
    var icon: String {
        switch self {
        case .brush: return "paintbrush.pointed"
        case .rectangle: return "rectangle.dashed"
        case .eraser: return "eraser"
        }
    }
}

/// The user's fill mask at the source image's resolution (255 = fill).
@MainActor
final class MaskModel: ObservableObject {
    @Published var tool: MaskTool = .brush
    /// Brush radius in image pixels.
    @Published var brushRadius: Double = 30
    @Published private(set) var overlay: CGImage?
    @Published private(set) var coverage: Double = 0
    /// Rubber band of the rectangle tool while dragging (image coordinates).
    @Published var pendingRect: CGRect?

    private(set) var width = 0
    private(set) var height = 0
    private(set) var bytes: [UInt8] = []
    private var undoStack: [[UInt8]] = []
    private var strokeStart: [UInt8]?
    private var lastPoint: CGPoint?

    var isEmpty: Bool { coverage == 0 }
    var canUndo: Bool { !undoStack.isEmpty }
    var hole: [Bool] { bytes.map { $0 > 127 } }

    func reset(width: Int, height: Int) {
        self.width = width
        self.height = height
        bytes = [UInt8](repeating: 0, count: width * height)
        undoStack = []
        pendingRect = nil
        refresh()
    }

    // MARK: Editing

    private func pushUndo(_ snapshot: [UInt8]) {
        undoStack.append(snapshot)
        if undoStack.count > 20 { undoStack.removeFirst() }
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        bytes = last
        refresh()
    }

    func clear() {
        guard !isEmpty else { return }
        pushUndo(bytes)
        bytes = [UInt8](repeating: 0, count: width * height)
        refresh()
    }

    func invert() {
        pushUndo(bytes)
        for i in 0..<bytes.count { bytes[i] = bytes[i] > 127 ? 0 : 255 }
        refresh()
    }

    /// Selects black / transparent areas connected to the image border.
    func selectBorderBackground(of image: CGImage, threshold: UInt8 = 16) {
        guard width > 0, let rgba = straightRGBA(image, width: width, height: height) else { return }
        let found = MaskOps.borderBackground(rgba: rgba, w: width, h: height, threshold: threshold, grow: 2)
        pushUndo(bytes)
        for i in 0..<bytes.count where found[i] { bytes[i] = 255 }
        refresh()
    }

    // Drag handling (points in image coordinates).

    func dragChanged(to p: CGPoint, from start: CGPoint) {
        guard width > 0 else { return }
        switch tool {
        case .rectangle:
            pendingRect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                                 width: abs(p.x - start.x), height: abs(p.y - start.y))
        case .brush, .eraser:
            if strokeStart == nil {
                strokeStart = bytes
                lastPoint = start
            }
            stamp(from: lastPoint ?? p, to: p, value: tool == .brush ? 255 : 0)
            lastPoint = p
            refresh(fast: true)
        }
    }

    func dragEnded(at p: CGPoint, from start: CGPoint) {
        guard width > 0 else { return }
        switch tool {
        case .rectangle:
            pendingRect = nil
            let r = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                           width: abs(p.x - start.x), height: abs(p.y - start.y))
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !r.isNull, r.width >= 1, r.height >= 1 else { return }
            pushUndo(bytes)
            for y in Int(r.minY)..<min(height, Int(r.maxY.rounded(.up))) {
                for x in Int(r.minX)..<min(width, Int(r.maxX.rounded(.up))) { bytes[y * width + x] = 255 }
            }
            refresh()
        case .brush, .eraser:
            if strokeStart == nil { // a click without movement
                strokeStart = bytes
                stamp(from: p, to: p, value: tool == .brush ? 255 : 0)
            }
            if let s = strokeStart { pushUndo(s) }
            strokeStart = nil
            lastPoint = nil
            refresh()
        }
    }

    private func stamp(from a: CGPoint, to b: CGPoint, value: UInt8) {
        let r = max(1, brushRadius)
        let dist = hypot(b.x - a.x, b.y - a.y)
        let steps = max(1, Int(dist / max(1, r / 3)))
        let r2 = r * r
        for s in 0...steps {
            let t = Double(s) / Double(steps)
            let cx = a.x + (b.x - a.x) * t, cy = a.y + (b.y - a.y) * t
            let y0 = max(0, Int(cy - r)), y1 = min(height - 1, Int(cy + r))
            let x0 = max(0, Int(cx - r)), x1 = min(width - 1, Int(cx + r))
            if y0 > y1 || x0 > x1 { continue }
            for y in y0...y1 {
                let dy = Double(y) + 0.5 - cy
                for x in x0...x1 {
                    let dx = Double(x) + 0.5 - cx
                    if dx * dx + dy * dy <= r2 { bytes[y * width + x] = value }
                }
            }
        }
    }

    // MARK: Display

    private var lastFastRefresh = Date.distantPast

    private func refresh(fast: Bool = false) {
        if fast {
            // Keep dragging smooth on big images.
            let now = Date()
            if now.timeIntervalSince(lastFastRefresh) < 1.0 / 30 { return }
            lastFastRefresh = now
        }
        guard width > 0, height > 0 else { overlay = nil; coverage = 0; return }
        let data = Data(bytes)
        if let provider = CGDataProvider(data: data as CFData) {
            overlay = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        if !fast {
            var n = 0
            for v in bytes where v > 127 { n += 1 }
            coverage = Double(n) / Double(bytes.count)
        } else if coverage == 0 {
            coverage = 0.0001 // something was painted
        }
    }

    /// Straight-alpha RGBA8 pixels of `image` at the given size.
    private func straightRGBA(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        // Un-premultiply is unnecessary for the test (black / transparent), but keep
        // colour of semi-transparent pixels comparable.
        for i in 0..<(width * height) {
            let a = Int(px[4 * i + 3])
            if a > 0 && a < 255 {
                for c in 0..<3 { px[4 * i + c] = UInt8(min(255, Int(px[4 * i + c]) * 255 / a)) }
            }
        }
        return px
    }
}

/// Shows the source with the mask in red and handles painting.
struct MaskCanvas: View {
    @ObservedObject var mask: MaskModel
    let source: CGImage
    /// View points per image pixel.
    let scale: CGFloat

    @State private var hover: CGPoint?

    var body: some View {
        let size = CGSize(width: CGFloat(source.width) * scale, height: CGFloat(source.height) * scale)
        ZStack(alignment: .topLeading) {
            Checkerboard()
            Image(decorative: source, scale: 1).resizable().interpolation(.high)
            if let overlay = mask.overlay {
                Rectangle()
                    .fill(Color.red.opacity(0.45))
                    .mask(Image(decorative: overlay, scale: 1).resizable().interpolation(.none).luminanceToAlpha())
            }
            if let r = mask.pendingRect {
                Rectangle()
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Color.red.opacity(0.2))
                    .frame(width: r.width * scale, height: r.height * scale)
                    .offset(x: r.minX * scale, y: r.minY * scale)
            }
            if let h = hover, mask.tool != .rectangle {
                let d = mask.brushRadius * 2 * scale
                Circle()
                    .stroke(Color.white, lineWidth: 1.5)
                    .shadow(radius: 1)
                    .frame(width: d, height: d)
                    .offset(x: h.x - d / 2, y: h.y - d / 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    hover = g.location
                    mask.dragChanged(to: toImage(g.location), from: toImage(g.startLocation))
                }
                .onEnded { g in
                    mask.dragEnded(at: toImage(g.location), from: toImage(g.startLocation))
                }
        )
        .onContinuousHover { phase in
            if case .active(let p) = phase { hover = p } else { hover = nil }
        }
    }

    private func toImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x / scale, y: p.y / scale)
    }
}
