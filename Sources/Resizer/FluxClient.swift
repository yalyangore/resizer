import CoreGraphics
import Foundation
import ImageIO
import ResizerCore
import Security
import UniformTypeIdentifiers

/// API keys kept in the user's login keychain.
enum Keychain {
    private static let service = "app.resizer.Resizer"

    static func get(_ account: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func set(_ value: String?, account: String) -> Bool {
        let base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var add = base
        add[kSecValueData] = Data(value.utf8)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// Which Black Forest Labs model generates the new pixels.
enum FluxModel: String, CaseIterable, Identifiable {
    case outpainting, flux2

    var id: String { rawValue }
    var name: String { self == .outpainting ? "FLUX Outpainting" : "FLUX.2 [pro]" }
    var shortName: String { self == .outpainting ? "Outpainting" : "FLUX.2" }
    var help: String {
        self == .outpainting
            ? "Спеціальна модель BFL для продовження картинки за її межі. Лише для «Розширити полотно»."
            : "Найновіша модель BFL для редагування. Вміє і розширювати, і заповнювати довільну область."
    }
    /// Stored in the generation history.
    var historyTag: String { self == .outpainting ? "flux-outpainting" : "flux2" }

    func supports(fill: Bool) -> Bool { self == .flux2 || !fill }
}

/// Paid generation through api.bfl.ai (per image).
enum FluxClient {
    static let keysPage = URL(string: "https://dashboard.bfl.ai/")!
    /// Approximate price per image, shown in the UI.
    static let approxPricePerImage = 0.05
    /// Largest canvas sent to the service (pixels).
    static let maxPixels = 4_000_000
    static var maxSide: Int { 2048 }

    struct Failure: LocalizedError {
        let message: String
        var moderated = false
        var errorDescription: String? { message }
    }

    /// BFL moderation strictness: 0 = strictest, 6 = most permissive (the
    /// service default is 2). Moderation cannot be switched off from a client;
    /// endpoints that only accept up to 5 are retried with 5.
    static let safetyTolerance = 6
    static let safetyToleranceFallback = 5
    /// Extra attempts with a new seed when the result is moderated.
    static let moderationRetries = 2

    /// Generates the missing area of `canvas` (`hole`) and returns the full-resolution
    /// canvas with the original pixels untouched.
    /// - `original`: where the source sits on the canvas (expand mode); nil for an
    ///   arbitrary mask (fill mode).
    /// `generateOnce` with automatic retries (new seed) when the result is moderated.
    static func generate(model: FluxModel, canvas: RGBImage, hole: [Bool], original: CGRect?,
                         prompt: String, seed: UInt64, apiKey: String?, erase: Bool = false, fast: Bool = false,
                         newScene: Bool = false,
                         isCancelled: @escaping () -> Bool,
                         status: @escaping (String) -> Void,
                         progress: @escaping (Double) -> Void = { _ in }) async throws -> RGBImage {
        var attempt = 0
        var currentSeed = seed
        while true {
            do {
                return try await generateOnce(model: model, canvas: canvas, hole: hole, original: original,
                                              prompt: prompt, seed: currentSeed, apiKey: apiKey, erase: erase,
                                              fast: fast, newScene: newScene, isCancelled: isCancelled,
                                              status: status, progress: progress)
            } catch let f as Failure where f.moderated && attempt < moderationRetries {
                attempt += 1
                currentSeed = UInt64.random(in: 1...UInt64.max)
                status("FLUX: результат відхилено модерацією, пробую ще раз (\(attempt)/\(moderationRetries))…")
            }
        }
    }

    static func generateOnce(model: FluxModel, canvas: RGBImage, hole: [Bool], original: CGRect?,
                         prompt: String, seed: UInt64, apiKey: String?, erase: Bool = false, fast: Bool = false,
                         newScene: Bool = false,
                         isCancelled: @escaping () -> Bool,
                         status: @escaping (String) -> Void,
                         progress: @escaping (Double) -> Void = { _ in }) async throws -> RGBImage {
        guard let key = apiKey, !key.isEmpty else {
            throw Failure(message: "Увійдіть в акаунт FLUX — іконка 👤 внизу панелі.")
        }
        let W = canvas.width, H = canvas.height

        // Working size: <= 4 MP, multiples of 16, at least 256 px a side.
        let s = min(1, sqrt(Double(maxPixels) / Double(W * H)))
        func round16(_ v: Double) -> Int { max(256, Int((v / 16).rounded()) * 16) }
        let tw = round16(Double(W) * s), th = round16(Double(H) * s)
        let sx = Double(tw) / Double(W), sy = Double(th) / Double(H)

        let endpoint: URL
        var body: [String: Any]
        if erase {
            // FLUX Erase: remove what is under the mask and rebuild the background.
            let small = canvas.resized(width: tw, height: th)
            let smallHole = MaskOps.resample(hole, w: W, h: H, toW: tw, toH: th)
            guard let img = small.makeCGImage().flatMap(encodeJPEG), let mask = maskPNG(smallHole, w: tw, h: th) else {
                throw Failure(message: "Не вдалося підготувати зображення для FLUX.")
            }
            endpoint = URL(string: "https://api.bfl.ai/v1/flux-tools/erase-v1")!
            body = [
                "input_image": img.base64EncodedString(),
                "mask": mask.base64EncodedString(),
                "seed": Int(seed % 2_147_483_647),
                "output_format": "png",
                "safety_tolerance": safetyTolerance,
            ]
            let result = try await run(endpoint: endpoint, body: body, key: key, isCancelled: isCancelled, status: status, progress: progress)
            return MaskOps.composite(base: canvas, fill: result, hole: hole)
        }
        switch model {
        case .outpainting:
            guard let rect = original else {
                throw Failure(message: "FLUX Outpainting працює лише в режимі «Розширити полотно». Для заповнення області оберіть FLUX.2.")
            }
            let ow = max(1, Int((rect.width * sx).rounded())), oh = max(1, Int((rect.height * sy).rounded()))
            let src = Outpainter.crop(canvas, x: Int(rect.minX), y: Int(rect.minY),
                                      width: Int(rect.width), height: Int(rect.height))
                .resized(width: ow, height: oh)
            guard let jpg = src.makeCGImage().flatMap(encodeJPEG) else {
                throw Failure(message: "Не вдалося підготувати зображення для FLUX.")
            }
            endpoint = URL(string: "https://api.bfl.ai/v1/flux-tools/outpainting-v1")!
            body = [
                "input_image": jpg.base64EncodedString(),
                "width": tw,
                "height": th,
                "reference_offset_x": min(tw - ow, max(0, Int((rect.minX * sx).rounded()))),
                "reference_offset_y": min(th - oh, max(0, Int((rect.minY * sy).rounded()))),
                "prompt": fullPrompt(prompt, newScene: newScene),
                "output_format": "png",
                "safety_tolerance": safetyTolerance,
            ]
            if fast { body["mode"] = "fast" }
        case .flux2:
            // FLUX.2 edits by instruction: paint the area to generate in a marker colour.
            var marked = canvas.resized(width: tw, height: th)
            let smallHole = MaskOps.resample(hole, w: W, h: H, toW: tw, toH: th)
            for i in 0..<(tw * th) where smallHole[i] {
                marked.pixels[3 * i] = 255; marked.pixels[3 * i + 1] = 0; marked.pixels[3 * i + 2] = 255
            }
            // PNG keeps the magenta marker exact.
            guard let png = marked.makeCGImage().flatMap(encodePNG) else {
                throw Failure(message: "Не вдалося підготувати зображення для FLUX.")
            }
            endpoint = URL(string: "https://api.bfl.ai/v1/flux-2-pro")!
            body = [
                "prompt": flux2Prompt(prompt, newScene: newScene),
                "input_image": png.base64EncodedString(),
                "width": tw,
                "height": th,
                "seed": Int(seed % 2_147_483_647),
                "output_format": "png",
                "safety_tolerance": safetyTolerance,
            ]
        }

        let result = try await run(endpoint: endpoint, body: body, key: key, isCancelled: isCancelled, status: status, progress: progress)
        // Original pixels stay exact; tone along the border is matched.
        return MaskOps.composite(base: canvas, fill: result, hole: hole)
    }

    /// Submits a job, polls until it is ready and downloads the image.
    /// Typical generation time used for the progress estimate (seconds).
    static let typicalSeconds = 18.0

    private static func run(endpoint: URL, body: [String: Any], key: String,
                            isCancelled: @escaping () -> Bool,
                            status: @escaping (String) -> Void,
                            progress: @escaping (Double) -> Void) async throws -> RGBImage {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(key, forHTTPHeaderField: "x-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 120

        status("FLUX: надсилаю зображення…")
        progress(0.03)
        var (data, response) = try await URLSession.shared.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 422,
           let text = String(data: data, encoding: .utf8), text.contains("safety_tolerance"),
           var retryBody = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] {
            // This endpoint accepts a lower maximum.
            retryBody["safety_tolerance"] = safetyToleranceFallback
            request.httpBody = try JSONSerialization.data(withJSONObject: retryBody)
            (data, response) = try await URLSession.shared.data(for: request)
        }
        progress(0.12)
        try check(response, data)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(message: "FLUX повернув неочікувану відповідь.")
        }
        let pollURL: URL
        if let p = json["polling_url"] as? String, let u = URL(string: p) {
            pollURL = u
        } else if let id = json["id"] as? String,
                  let u = URL(string: "https://api.bfl.ai/v1/get_result?id=\(id)") {
            pollURL = u
        } else {
            throw Failure(message: "FLUX повернув неочікувану відповідь.")
        }

        status("FLUX: генерація…")
        let started = Date()
        let deadline = Date().addingTimeInterval(300)
        var sampleURL: URL?
        while sampleURL == nil {
            if isCancelled() { throw OutpaintCancelled() }
            if Date() > deadline { throw Failure(message: "FLUX не відповів за 5 хвилин.") }
            // Poll often at first, then back off a little.
            let elapsed = 300 - deadline.timeIntervalSinceNow
            try await Task.sleep(nanoseconds: elapsed < 20 ? 400_000_000 : 1_000_000_000)
            var poll = URLRequest(url: pollURL)
            poll.setValue(key, forHTTPHeaderField: "x-key")
            poll.setValue("application/json", forHTTPHeaderField: "Accept")
            let (pdata, presp) = try await URLSession.shared.data(for: poll)
            try check(presp, pdata)
            guard let pj = try JSONSerialization.jsonObject(with: pdata) as? [String: Any] else { continue }
            let state = (pj["status"] as? String) ?? ""
            // The service rarely reports progress; estimate it from the elapsed time.
            let busy: Double = Date().timeIntervalSince(started)
            var p: Double = 1 - Foundation.exp(-busy / (typicalSeconds / 2))
            if let reported = pj["progress"] as? Double, reported > 0 { p = max(p * 0.5, min(1, reported)) }
            progress(0.12 + 0.78 * min(0.98, p))
            if state != "Ready" {
                status(state == "Pending" || state.isEmpty ? "FLUX: генерація… \(Int(busy)) с" : "FLUX: \(state.lowercased())… \(Int(busy)) с")
            }
            switch state {
            case "Ready":
                if let result = pj["result"] as? [String: Any], let sample = result["sample"] as? String {
                    sampleURL = URL(string: sample)
                } else {
                    throw Failure(message: "FLUX не повернув зображення.")
                }
            case "Pending", "Queued", "Processing", "":
                continue
            case "Content Moderated":
                throw Failure(message: "FLUX відхилив згенерований результат модерацією вмісту.", moderated: true)
            case "Request Moderated":
                throw Failure(message: "FLUX відхилив вхідне зображення або опис модерацією вмісту (буває з артами казино/слотів).", moderated: true)
            case "Task not found":
                throw Failure(message: "FLUX втратив завдання. Спробуйте ще раз.")
            default:
                throw Failure(message: "FLUX: \(state)")
            }
        }

        status("FLUX: завантажую результат…")
        progress(0.92)
        guard let url = sampleURL else { throw Failure(message: "FLUX не повернув зображення.") }
        let (imgData, imgResp) = try await URLSession.shared.data(from: url)
        try check(imgResp, imgData)
        guard let src = CGImageSourceCreateWithData(imgData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let result = RGBImage(cgImage: cg, width: cg.width, height: cg.height) else {
            throw Failure(message: "Не вдалося прочитати зображення від FLUX.")
        }
        progress(0.97)
        return result
    }

    static func flux2Prompt(_ user: String, newScene: Bool = false) -> String {
        var p = "Replace every solid magenta (#FF00FF) area with a seamless, natural continuation of the surrounding picture in the same art style. Continue the background exactly as it looks next to the magenta area: if it is a plain or white background, keep it plain or white; do not invent a new scene, sky or landscape. Objects cut off by the magenta area (for example pots, coins, characters) continue and are completed naturally. Keep all other pixels exactly as they are. No magenta may remain. No text, no letters, no captions, no logos, no watermark, no borders."
        if newScene {
            p = "Replace every solid magenta (#FF00FF) area with a rich, detailed continuation of the scene in the same art style: extend the composition with fitting background scenery and objects, and complete objects cut off by the magenta area. Full, opaque scene edge to edge. Keep all other pixels exactly as they are. No magenta may remain. No text, no letters, no captions, no logos, no watermark, no borders."
        }
        let t = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty && !containsNonLatinLetters(t) { p = "In the magenta area add: \(t). " + p }
        return p
    }

    /// Always tells FLUX to continue the existing picture; FLUX only understands
    /// English, and text it cannot parse tends to be drawn as lettering, so a
    /// non-Latin user description is not sent.
    static let basePrompt = "Seamlessly extend the existing image in the same art style. Continue the background exactly as it looks at the edges of the image: if it is a plain or white background, keep it plain or white; do not invent a new scene, sky or landscape. Objects cut off at the edges (for example pots, coins, characters) continue and are completed naturally. No text, no letters, no captions, no logos, no watermark, no borders."

    static func containsNonLatinLetters(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            CharacterSet.letters.contains(s) && !(s.value < 0x250) // beyond Latin / Latin Extended
        }
    }

    static let newScenePrompt = "Seamlessly extend the existing image in the same art style with a rich, detailed continuation of the scene: fitting background scenery and objects, cut-off objects completed. Full, opaque scene edge to edge. No text, no letters, no captions, no logos, no watermark, no borders."

    static func fullPrompt(_ user: String, newScene: Bool = false) -> String {
        let base = newScene ? newScenePrompt : basePrompt
        let t = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || containsNonLatinLetters(t) { return base }
        return "\(t). \(base)"
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw Failure(message: "FLUX не прийняв ключ цього акаунта (код \(http.statusCode)). Увійдіть заново в Налаштуваннях.")
        case 402: throw Failure(message: "На рахунку FLUX закінчилися кредити — поповніть баланс на dashboard.bfl.ai.")
        case 422: throw Failure(message: "FLUX не прийняв параметри запиту: \((String(data: data, encoding: .utf8) ?? "").prefix(300))")
        case 429: throw Failure(message: "Забагато одночасних запитів до FLUX. Зачекайте трохи.")
        default: throw Failure(message: "FLUX відповів помилкою \(http.statusCode).")
        }
    }

    /// High-quality JPEG: uploads several times smaller than PNG.
    static func encodeJPEG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// White = area to process.
    static func maskPNG(_ mask: [Bool], w: Int, h: Int) -> Data? {
        let bytes = mask.map { $0 ? UInt8(255) : 0 }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return encodePNG(cg)
    }

    static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
