import Foundation
import ResizerCore

/// Exercises the bundled model and the engine without UI (used by CI).
enum SelfTest {
    static func run() -> Bool {
        func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        // A gradient "sky" over a striped "ground".
        let w = 160, h = 120
        var src = RGBImage(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                if y < 70 {
                    src.setPixel(x: x, y: y, (60 + Float(y), 110 + Float(y), 230))
                } else {
                    let v: Float = (x / 6) % 2 == 0 ? 90 : 140
                    src.setPixel(x: x, y: y, (v, v * 0.8, 40))
                }
            }
        }
        var ok = true
        if LaMaGuide.shared.isAvailable {
            do {
                let start = Date()
                var canvas = RGBImage(width: 260, height: h)
                var hole = [Bool](repeating: true, count: 260 * h)
                for y in 0..<h {
                    for x in 0..<w {
                        canvas.setPixel(x: x + 50, y: y, src.pixel(x: x, y: y))
                        hole[y * 260 + x + 50] = false
                    }
                }
                let g = try LaMaGuide.shared.makeGuide(canvas: canvas, hole: hole)
                // The guide should continue the sky (bluish) in the top-left corner.
                let p = g.pixel(x: 10, y: 20)
                log("LaMa guide ok in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, top-left = \(p)")
                if !(p.2 > p.0 && p.2 > 120) {
                    log("LaMa guide looks wrong")
                    ok = false
                }
            } catch {
                log("LaMa failed: \(error)")
                ok = false
            }
        } else {
            log("LaMa model is not bundled")
        }
        if Upscaler.shared.isAvailable {
            do {
                let start = Date()
                let small = RGBImage(width: 40, height: 30, fill: (30, 120, 220))
                let up = try Upscaler.shared.upscale(small, factor: 2)
                let p = up.pixel(x: 40, y: 30)
                log("upscale ok in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, \(up.width)x\(up.height), centre = \(p)")
                if up.width != 80 || up.height != 60 || abs(p.2 - 220) > 25 { log("upscale looks wrong"); ok = false }
            } catch {
                log("upscale failed: \(error)")
                ok = false
            }
        } else {
            log("Real-ESRGAN model is not bundled")
        }
        do {
            let start = Date()
            var provider: Outpainter.GuideProvider? = nil
            if LaMaGuide.shared.isAvailable {
                provider = { c, m in try LaMaGuide.shared.makeGuide(canvas: c, hole: m) }
            }
            let out = try Outpainter.outpaint(
                source: src, canvasWidth: 260, canvasHeight: h, originX: 50, originY: 0, guide: provider)
            let p = out.pixel(x: 10, y: 20)
            log("outpaint ok in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, top-left = \(p)")
            if !(p.2 > 150) { log("outpaint result looks wrong"); ok = false }
        } catch {
            log("outpaint failed: \(error)")
            ok = false
        }
        log(ok ? "SELF-TEST PASSED" : "SELF-TEST FAILED")
        return ok
    }
}
