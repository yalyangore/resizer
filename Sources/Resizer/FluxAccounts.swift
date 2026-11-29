import Foundation

/// A FLUX (Black Forest Labs) account signed in on this Mac. The API key lives in
/// a private file (see `KeyFile`); the name and id are stored in UserDefaults.
struct FluxAccount: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let added: Date
    var keychainAccount: String { "bfl-key-\(id.uuidString)" }
}

/// API keys in ~/Library/Application Support/Resizer/flux-keys.json, readable only by
/// the current macOS user (0600). Not the Keychain: an app without an Apple
/// Developer ID gets a new code signature with every update, and the Keychain then
/// asks for the login password again after each one.
enum KeyFile {
    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Resizer/flux-keys.json")
    }

    static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return dict
    }

    @discardableResult
    static func save(_ keys: [String: String]) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(keys)
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}

/// Several people can sign in with their own FLUX API keys and switch between them.
@MainActor
final class FluxAccounts: ObservableObject {
    static let shared = FluxAccounts()

    @Published private(set) var accounts: [FluxAccount] = []
    @Published var activeID: UUID? {
        didSet {
            UserDefaults.standard.set(activeID?.uuidString, forKey: Self.activeKey)
            if activeID != oldValue { refreshCredits() }
        }
    }
    /// Balance per account, as reported by the service (nil = unknown).
    @Published private(set) var credits: [UUID: Double] = [:]
    @Published private(set) var creditsError: [UUID: String] = [:]

    private static let listKey = "fluxAccounts"
    private static let activeKey = "fluxActiveAccount"
    private static let legacyKeychainAccount = "bfl-api-key"

    nonisolated static let creditsURL = URL(string: "https://api.bfl.ai/v1/credits")!

    var active: FluxAccount? { accounts.first { $0.id == activeID } }
    /// Keys by account id (from `KeyFile`).
    private var keys: [String: String] = [:]
    var activeKey: String? { active.flatMap { keys[$0.id.uuidString] } }
    var isSignedIn: Bool { !(activeKey ?? "").isEmpty }

    private init() {
        keys = KeyFile.load()
        var list: [FluxAccount] = []
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let saved = try? JSONDecoder().decode([FluxAccount].self, from: data) {
            list = saved
        }
        // One-time move of keys from the Keychain (versions up to 1.5.0).
        var moved = false
        for acc in list where keys[acc.id.uuidString] == nil {
            if let k = Keychain.get(acc.keychainAccount), !k.isEmpty {
                keys[acc.id.uuidString] = k
                moved = true
            }
        }
        if !UserDefaults.standard.bool(forKey: "checkedLegacyFluxKey") {
            // Key saved by version 1.2.0 (single key) becomes the first account.
            if let legacy = Keychain.get(Self.legacyKeychainAccount), !legacy.isEmpty {
                let acc = FluxAccount(id: UUID(), name: "Мій акаунт", added: Date())
                list.append(acc)
                keys[acc.id.uuidString] = legacy
                moved = true
            }
            UserDefaults.standard.set(true, forKey: "checkedLegacyFluxKey")
        }
        if moved { KeyFile.save(keys) }
        accounts = list.filter { keys[$0.id.uuidString] != nil }
        let saved = UserDefaults.standard.string(forKey: Self.activeKey).flatMap(UUID.init(uuidString:))
        activeID = accounts.contains { $0.id == saved } ? saved : accounts.first?.id
        persist()
        refreshCredits()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: Self.listKey)
        }
    }

    // MARK: Sign in / out

    enum SignInError: LocalizedError {
        case emptyKey, rejected, keychain
        var errorDescription: String? {
            switch self {
            case .emptyKey: return "Вставте ключ API."
            case .rejected: return "BFL не прийняв цей ключ. Перевірте, що скопіювали його повністю."
            case .keychain: return "Не вдалося зберегти ключ."
            }
        }
    }

    /// Verifies the key with the service, then stores it and makes it active.
    /// Returns a warning when the key could not be verified (offline, etc.).
    func signIn(name: String, key rawKey: String) async throws -> String? {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw SignInError.emptyKey }
        var warning: String?
        var balance: Double?
        switch await Self.fetchCredits(key: key) {
        case .success(let c): balance = c
        case .failure(let e):
            if case .rejected = e { throw SignInError.rejected }
            warning = "Ключ збережено, але перевірити його не вдалося: \(e.localizedDescription)"
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = FluxAccount(id: UUID(),
                                  name: trimmedName.isEmpty ? "Акаунт \(accounts.count + 1)" : trimmedName,
                                  added: Date())
        keys[account.id.uuidString] = key
        guard KeyFile.save(keys) else {
            keys[account.id.uuidString] = nil
            throw SignInError.keychain
        }
        accounts.append(account)
        persist()
        if let balance { credits[account.id] = balance }
        activeID = account.id
        return warning
    }

    /// Signs out: forgets the account and deletes its key.
    func signOut(_ id: UUID) {
        guard let acc = accounts.first(where: { $0.id == id }) else { return }
        keys[acc.id.uuidString] = nil
        KeyFile.save(keys)
        accounts.removeAll { $0.id == id }
        credits[id] = nil
        creditsError[id] = nil
        persist()
        if activeID == id { activeID = accounts.first?.id }
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        accounts[i].name = n
        persist()
    }

    // MARK: Credits

    func refreshCredits() {
        guard let acc = active, let key = keys[acc.id.uuidString] else { return }
        let id = acc.id
        Task {
            switch await Self.fetchCredits(key: key) {
            case .success(let c):
                self.credits[id] = c
                self.creditsError[id] = nil
            case .failure(let e):
                self.creditsError[id] = e.localizedDescription
            }
        }
    }

    enum CreditsError: LocalizedError {
        case rejected, http(Int), network(String), format
        var errorDescription: String? {
            switch self {
            case .rejected: return "ключ недійсний"
            case .http(let c): return "сервер відповів кодом \(c)"
            case .network(let m): return m
            case .format: return "неочікувана відповідь сервера"
            }
        }
    }

    nonisolated static func fetchCredits(key: String) async -> Result<Double, CreditsError> {
        var req = URLRequest(url: creditsURL)
        req.setValue(key, forHTTPHeaderField: "x-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { return .failure(.rejected) }
            guard code == 200 else { return .failure(.http(code)) }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failure(.format) }
            if let d = json["credits"] as? Double { return .success(d) }
            if let n = json["credits"] as? NSNumber { return .success(n.doubleValue) }
            return .failure(.format)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    func creditsText(_ id: UUID) -> String? {
        guard let c = credits[id] else { return nil }
        return c == c.rounded() ? "\(Int(c)) кредитів" : String(format: "%.1f кредитів", c)
    }
}
