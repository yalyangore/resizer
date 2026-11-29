import AppKit
import Foundation

/// Checks GitHub Releases for a newer version, downloads its DMG, replaces the
/// running app bundle and relaunches.
@MainActor
final class Updater: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, notes: String)
        case downloading(Double)
        case installing
        case failed(String)
    }

    struct Release: Equatable {
        let version: String
        let notes: String
        let dmgURL: URL
    }

    @Published private(set) var state: State = .idle
    private(set) var latest: Release?
    private var downloadTask: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?

    /// "owner/repo" from Info.plist (key ResizerUpdateRepository).
    var repository: String {
        (Bundle.main.object(forInfoDictionaryKey: "ResizerUpdateRepository") as? String) ?? "yalyangore/resizer"
    }

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    /// Updating replaces the .app bundle, so it only works when running from one.
    var canInstall: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    var failureMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    // MARK: Check

    func check() {
        guard !isBusy else { return }
        state = .checking
        let repo = repository
        let current = currentVersion
        Task {
            do {
                let release = try await Self.fetchLatest(repository: repo)
                self.latest = release
                if Self.isNewer(release.version, than: current) {
                    self.state = .available(version: release.version, notes: release.notes)
                } else {
                    self.state = .upToDate
                }
            } catch {
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Latest release via the GitHub API; if the API refuses (rate limit for
    /// unauthenticated requests is 60/hour per IP, answered with 403/429), falls
    /// back to the github.com "releases/latest" redirect, which has no such limit.
    nonisolated static func fetchLatest(repository: String) async throws -> Release {
        let api = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Resizer-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        var apiProblem = ""
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200, let release = try? parse(data) { return release }
            apiProblem = "API: \(code)"
        } catch {
            apiProblem = error.localizedDescription
        }
        do {
            return try await fetchLatestViaRedirect(repository: repository)
        } catch let e as UpdateError {
            throw e
        } catch {
            throw UpdateError("Не вдалося перевірити оновлення (\(apiProblem); \(error.localizedDescription)).")
        }
    }

    /// github.com/<repo>/releases/latest redirects to .../releases/tag/vX.Y.Z;
    /// the DMG follows the build's naming: Resizer-X.Y.Z.dmg.
    nonisolated static func fetchLatestViaRedirect(repository: String) async throws -> Release {
        let url = URL(string: "https://github.com/\(repository)/releases/latest")!
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("Resizer-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, let final = http.url else {
            throw UpdateError("GitHub не відповів.")
        }
        if http.statusCode == 404 {
            throw UpdateError("Релізів не знайдено в репозиторії \(repository) (він має бути публічним).")
        }
        guard (200..<400).contains(http.statusCode) else {
            throw UpdateError("GitHub відповів кодом \(http.statusCode). Спробуйте пізніше.")
        }
        let parts = final.path.split(separator: "/")
        guard let tagIndex = parts.firstIndex(of: "tag"), tagIndex + 1 < parts.count else {
            throw UpdateError("Релізів не знайдено в репозиторії \(repository).")
        }
        let tag = String(parts[tagIndex + 1]).removingPercentEncoding ?? String(parts[tagIndex + 1])
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let dmg = URL(string: "https://github.com/\(repository)/releases/download/\(tag)/Resizer-\(version).dmg") else {
            throw UpdateError("Некоректна назва релізу: \(tag).")
        }
        return Release(version: version, notes: "", dmgURL: dmg)
    }

    nonisolated static func parse(_ data: Data) throws -> Release {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            throw UpdateError("Не вдалося прочитати інформацію про реліз.")
        }
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let dmg = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }),
              let link = dmg["browser_download_url"] as? String, let url = URL(string: link) else {
            throw UpdateError("У релізі \(tag) немає DMG-файлу.")
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return Release(version: version, notes: (json["body"] as? String) ?? "", dmgURL: url)
    }

    /// Numeric, dot-separated comparison ("1.10.0" > "1.9.3").
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(whereSeparator: { $0 == "." || $0 == "-" }).map { Int($0.filter(\.isNumber)) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: Install

    func downloadAndInstall() {
        guard let release = latest, !isBusy else { return }
        guard canInstall else {
            state = .failed("Автооновлення доступне лише для зібраного застосунку Resizer.app.")
            return
        }
        let appURL = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path) else {
            state = .failed("Немає прав на запис у «\(appURL.deletingLastPathComponent().path)». Перемістіть Resizer у «Програми» або оновіть вручну.")
            return
        }
        state = .downloading(0)
        let updater = self
        let task = URLSession.shared.downloadTask(with: release.dmgURL) { tmp, response, error in
            // Move the file before this callback returns (it is deleted afterwards).
            var dmg: URL?
            var failure: String?
            if let error {
                failure = error.localizedDescription
            } else if let tmp, (response as? HTTPURLResponse)?.statusCode == 200 {
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Resizer-update-\(UUID().uuidString).dmg")
                do {
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    dmg = dest
                } catch {
                    failure = error.localizedDescription
                }
            } else {
                failure = "Не вдалося завантажити оновлення."
            }
            let file = dmg
            let message = failure
            Task { @MainActor in
                updater.progressObservation = nil
                guard case .downloading = updater.state else { return } // cancelled
                if let file {
                    updater.install(dmg: file, version: release.version, appURL: appURL)
                } else {
                    updater.state = .failed(message ?? "Невідома помилка.")
                }
            }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { p, _ in
            let value = p.fractionCompleted
            Task { @MainActor in
                if case .downloading = updater.state { updater.state = .downloading(value) }
            }
        }
        downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        progressObservation = nil
        state = .idle
    }

    private func install(dmg: URL, version: String, appURL: URL) {
        state = .installing
        let updater = self
        Task.detached {
            do {
                let staged = try Self.extractApp(from: dmg, expectedVersion: version)
                try? FileManager.default.removeItem(at: dmg)
                try Self.launchReplacement(newApp: staged, oldApp: appURL)
                await MainActor.run { NSApp.terminate(nil) }
            } catch {
                try? FileManager.default.removeItem(at: dmg)
                let message = error.localizedDescription
                await MainActor.run { updater.state = .failed(message) }
            }
        }
    }

    /// Mounts the DMG, copies Resizer.app out of it and checks it.
    nonisolated static func extractApp(from dmg: URL, expectedVersion: String) throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("Resizer-update-\(UUID().uuidString)")
        let mount = work.appendingPathComponent("mnt")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen",
                                     "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        guard let appName = try fm.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError("У DMG немає застосунку.")
        }
        let staged = work.appendingPathComponent(appName)
        try run("/usr/bin/ditto", [mount.appendingPathComponent(appName).path, staged.path])

        guard let bundle = Bundle(url: staged),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
            throw UpdateError("Завантажений застосунок не схожий на Resizer.")
        }
        let got = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        if got != expectedVersion {
            throw UpdateError("Версія в DMG (\(got)) не збігається з релізом (\(expectedVersion)).")
        }
        // A Developer ID–signed Resizer only accepts updates signed by the same team.
        if let myTeam = teamIdentifier(of: Bundle.main.bundleURL) {
            do {
                try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
            } catch {
                throw UpdateError("Підпис оновлення недійсний.")
            }
            guard teamIdentifier(of: staged) == myTeam else {
                throw UpdateError("Оновлення підписане іншим розробником — встановлення скасовано.")
            }
        }
        _ = try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path])
        return staged
    }

    /// Team ID from the code signature, or nil for ad-hoc/unsigned bundles.
    nonisolated static func teamIdentifier(of url: URL) -> String? {
        guard let out = try? run("/usr/bin/codesign", ["-dv", url.path]) else { return nil }
        for line in out.split(separator: "\n") where line.hasPrefix("TeamIdentifier=") {
            let value = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
            return value == "not set" || value.isEmpty ? nil : value
        }
        return nil
    }

    /// Starts a helper script that waits for this process to exit, swaps the
    /// bundles and opens the new version.
    nonisolated static func launchReplacement(newApp: URL, oldApp: URL) throws {
        let script = """
        #!/bin/sh
        PID="$1"; NEW="$2"; OLD="$3"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        BACKUP="$OLD.update-backup"
        rm -rf "$BACKUP"
        if mv "$OLD" "$BACKUP"; then
          if mv "$NEW" "$OLD"; then
            rm -rf "$BACKUP"
          else
            mv "$BACKUP" "$OLD"
          fi
        fi
        open "$OLD"
        """
        let scriptURL = newApp.deletingLastPathComponent().appendingPathComponent("install.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, String(ProcessInfo.processInfo.processIdentifier), newApp.path, oldApp.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    @discardableResult
    nonisolated static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        if p.terminationStatus != 0 {
            throw UpdateError("\((tool as NSString).lastPathComponent) завершився з помилкою: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return out
    }
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
