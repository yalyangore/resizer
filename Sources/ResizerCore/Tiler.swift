import Foundation

/// Runs a fixed-size tile model (e.g. a 4x super-resolution network) over an
/// image of any size: overlapping tiles, edge padding by replication, and
/// feathered blending in the overlaps so no tile borders show.
public enum Tiler {

    public static func upscale(_ image: RGBImage, scale: Int, tile: Int, overlap: Int,
                               progress: ((Double) -> Void)? = nil,
                               isCancelled: (() -> Bool)? = nil,
                               model: (RGBImage) throws -> RGBImage) throws -> RGBImage {
        precondition(scale >= 1 && tile > 2 * overlap && overlap >= 0)
        let W = image.width, H = image.height
        let step = tile - 2 * overlap
        let nx = max(1, Int((Double(W) / Double(step)).rounded(.up)))
        let ny = max(1, Int((Double(H) / Double(step)).rounded(.up)))
        let OW = W * scale, OH = H * scale
        var acc = [Float](repeating: 0, count: OW * OH * 3)
        var wsum = [Float](repeating: 0, count: OW * OH)

        // Feather weight along one axis of the output tile.
        let T = tile * scale, ov = overlap * scale
        var ramp = [Float](repeating: 1, count: T)
        if ov > 0 {
            for i in 0..<T {
                let d = Float(min(i, T - 1 - i))
                ramp[i] = min(1, (d + 0.5) / Float(ov))
            }
        }

        var done = 0
        for ty in 0..<ny {
            for tx in 0..<nx {
                if isCancelled?() == true { throw OutpaintCancelled() }
                // Tile origin in the input (may hang over the edges).
                let x0 = tx * step - overlap, y0 = ty * step - overlap
                var t = RGBImage(width: tile, height: tile)
                for y in 0..<tile {
                    let sy = min(max(y0 + y, 0), H - 1)
                    for x in 0..<tile {
                        let sx = min(max(x0 + x, 0), W - 1)
                        t.setPixel(x: x, y: y, image.pixel(x: sx, y: sy))
                    }
                }
                let out = try model(t)
                precondition(out.width == T && out.height == T, "model returned \(out.width)x\(out.height), expected \(T)x\(T)")
                for y in 0..<T {
                    let oy = y0 * scale + y
                    if oy < 0 || oy >= OH { continue }
                    // Edges of the whole image get full weight (no neighbour to blend with).
                    let wy: Float = (oy < ov || oy >= OH - ov) ? 1 : ramp[y]
                    for x in 0..<T {
                        let ox = x0 * scale + x
                        if ox < 0 || ox >= OW { continue }
                        let wx: Float = (ox < ov || ox >= OW - ov) ? 1 : ramp[x]
                        let wgt = wx * wy
                        let o = oy * OW + ox
                        let p = out.pixel(x: x, y: y)
                        acc[3 * o] += p.0 * wgt
                        acc[3 * o + 1] += p.1 * wgt
                        acc[3 * o + 2] += p.2 * wgt
                        wsum[o] += wgt
                    }
                }
                done += 1
                progress?(Double(done) / Double(nx * ny))
            }
        }
        for o in 0..<(OW * OH) where wsum[o] > 0 {
            let inv = 1 / wsum[o]
            acc[3 * o] *= inv; acc[3 * o + 1] *= inv; acc[3 * o + 2] *= inv
        }
        return RGBImage(width: OW, height: OH, pixels: acc)
    }
}
