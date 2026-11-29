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

/// Black Forest Labs FLUX.1 Fill [pro] (paid, per image).
enum FluxClient {
    static let endpoint = URL(string: "https://api.bfl.ai/v1/flux-pro-1.0-fill")!
    static let keysPage = URL(string: "https://dashboard.bfl.ai/")!
    /// Approximate price per image, shown in the UI.
    static let approxPricePerImage = 0.05
    /// Longest side sent to the service.
    static let maxSide = 1440


    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Fills the `hole` of `canvas` and returns the full-resolution result with
    /// the original pixels untouched.
    static func fill(canvas: RGBImage, hole: [Bool], prompt: String, seed: UInt64, apiKey: String?,
                     isCancelled: @escaping () -> Bool,
                     status: @escaping (String) -> Void) async throws -> RGBImage {
        guard let key = apiKey, !key.isEmpty else {
            throw Failure(message: "Увійдіть в акаунт FLUX: Resizer → Налаштування (⌘,).")
        }

        // Size accepted by the model: multiples of 32, longest side <= maxSide.
        let W = canvas.width, H = canvas.height
        let s = min(1, Double(maxSide) / Double(max(W, H)))
        let up = max(1, 512 / Double(max(W, H)))   // tiny images: enlarge a bit
        let scale = s < 1 ? s : min(up, Double(maxSide) / Double(max(W, H)))
        func round32(_ v: Double) -> Int { max(256, Int((v / 32).rounded()) * 32) }
        let tw = round32(Double(W) * scale), th = round32(Double(H) * scale)
        let small = canvas.resized(width: tw, height: th)
        let smallHole = MaskOps.resample(hole, w: W, h: H, toW: tw, toH: th)

        guard let imagePNG = pngData(rgb: small, hole: smallHole),
              let maskPNG = pngData(mask: smallHole, w: tw, h: th) else {
            throw Failure(message: "Не вдалося підготувати зображення для FLUX.")
        }

        var body: [String: Any] = [
            "image": imagePNG.base64EncodedString(),
            "mask": maskPNG.base64EncodedString(),
            "steps": 50,
            "guidance": 30,
            "output_format": "png",
            "safety_tolerance": 2,
            "prompt_upsampling": false,
            "seed": Int(seed % 2_147_483_647),
        ]
        body["prompt"] = fullPrompt(prompt)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(key, forHTTPHeaderField: "x-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 120

        status("FLUX: надсилаю зображення…")
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, data)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pollString = json["polling_url"] as? String, let pollURL = URL(string: pollString) else {
            throw Failure(message: "FLUX повернув неочікувану відповідь.")
        }

        // Poll until ready.
        status("FLUX: генерація…")
        let deadline = Date().addingTimeInterval(300)
        var sampleURL: URL?
        while sampleURL == nil {
            if isCancelled() { throw OutpaintCancelled() }
            if Date() > deadline { throw Failure(message: "FLUX не відповів за 5 хвилин.") }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            var poll = URLRequest(url: pollURL)
            poll.setValue(key, forHTTPHeaderField: "x-key")
            poll.setValue("application/json", forHTTPHeaderField: "Accept")
            let (pdata, presp) = try await URLSession.shared.data(for: poll)
            try check(presp, pdata)
            guard let pj = try JSONSerialization.jsonObject(with: pdata) as? [String: Any] else { continue }
            let state = (pj["status"] as? String) ?? ""
            switch state {
            case "Ready":
                if let result = pj["result"] as? [String: Any], let sample = result["sample"] as? String {
                    sampleURL = URL(string: sample)
                } else {
                    throw Failure(message: "FLUX не повернув зображення.")
                }
            case "Pending", "Queued", "Processing", "":
                continue
            case "Content Moderated", "Request Moderated":
                throw Failure(message: "FLUX відхилив запит модерацією вмісту.")
            case "Task not found":
                throw Failure(message: "FLUX втратив завдання. Спробуйте ще раз.")
            default:
                throw Failure(message: "FLUX: \(state)")
            }
        }

        status("FLUX: завантажую результат…")
        guard let url = sampleURL else { throw Failure(message: "FLUX не повернув зображення.") }
        let (imgData, imgResp) = try await URLSession.shared.data(from: url)
        try check(imgResp, imgData)
        guard let src = CGImageSourceCreateWithData(imgData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let result = RGBImage(cgImage: cg, width: cg.width, height: cg.height) else {
            throw Failure(message: "Не вдалося прочитати зображення від FLUX.")
        }
        return MaskOps.composite(base: canvas, fill: result, hole: hole)
    }

    /// Always tells FLUX to continue the existing picture; FLUX only understands
    /// English, and text it cannot parse tends to be drawn as lettering, so a
    /// non-Latin user description is not sent.
    static let basePrompt = "Seamlessly extend the existing image: continue the same scene, objects, background, colors, lighting and art style naturally. No text, no letters, no captions, no logos, no watermark, no borders."

    static func containsNonLatinLetters(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            CharacterSet.letters.contains(s) && !(s.value < 0x250) // beyond Latin / Latin Extended
        }
    }

    static func fullPrompt(_ user: String) -> String {
        let t = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || containsNonLatinLetters(t) { return basePrompt }
        return "\(t). \(basePrompt)"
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

    private static func pngData(rgb: RGBImage, hole: [Bool]) -> Data? {
        var img = rgb
        for i in 0..<(img.width * img.height) where hole[i] {
            img.pixels[3 * i] = 0; img.pixels[3 * i + 1] = 0; img.pixels[3 * i + 2] = 0
        }
        guard let cg = img.makeCGImage() else { return nil }
        return encodePNG(cg)
    }

    /// White = area to fill.
    private static func pngData(mask: [Bool], w: Int, h: Int) -> Data? {
        let bytes = mask.map { $0 ? UInt8(255) : 0 }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return encodePNG(cg)
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
