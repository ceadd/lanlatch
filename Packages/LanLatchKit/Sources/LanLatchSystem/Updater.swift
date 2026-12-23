import CryptoKit
import Foundation
import LanLatchCore

public enum UpdateError: Error, Equatable, CustomStringConvertible {
    /// GitHub has no published release (or the repository isn't public).
    case noReleases
    case network(String)
    case badDownload(String)
    case cannotInstall(String)

    public var description: String {
        switch self {
        case .noReleases: "No releases are published on GitHub yet."
        case .network(let why): "Couldn't reach GitHub: \(why)"
        case .badDownload(let why): "The download didn't check out: \(why)"
        case .cannotInstall(let why): "Couldn't install the update: \(why)"
        }
    }
}

/// Checks GitHub for the latest LanLatch release, downloads and verifies it, and swaps it in for the running app.
public struct Updater: Sendable {
    public static var latestReleaseURL: URL {
        #if DEBUG
        // Debug builds only: test the updater against a local server.
        if let s = ProcessInfo.processInfo.environment["LANLATCH_RELEASES_URL"], let url = URL(string: s) { return url }
        #endif
        return URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    }

    static let repository = "ceadd/lanlatch"

    /// Downloads come only from this repository's GitHub releases, over HTTPS.
    static func isTrustedDownload(_ url: URL) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LANLATCH_RELEASES_URL"] != nil { return true }
        #endif
        // No `..` (GitHub would resolve it to another repository), no credentials, no port.
        guard url.scheme == "https", url.host?.lowercased() == "github.com", url.port == nil,
              url.user == nil, url.password == nil, !url.pathComponents.contains("..") else { return false }
        return url.path.hasPrefix("/\(repository)/releases/download/")
    }

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// The running app's version, from its Info.plist.
    public static var currentVersion: AppVersion? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let short = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else { return nil }
        return AppVersion(short: short, build: build)
    }

    public func latestRelease() async throws(UpdateError) -> GitHubRelease {
        var request = URLRequest(url: Self.latestReleaseURL, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LanLatch-Updater", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw .network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw .noReleases }
        guard status == 200 else { throw .network("GitHub answered \(status)") }
        do {
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw .network("unexpected answer from GitHub")
        }
    }

    /// Downloads the release's zip, checks its SHA-256 (when GitHub lists one), unpacks it and checks that it is
    /// LanLatch, newer than `current` and validly signed. Returns the unpacked app, ready for `installAndRelaunch`.
    public func download(_ release: GitHubRelease, over current: AppVersion) async throws(UpdateError) -> URL {
        guard let asset = release.appZip, let version = release.version else {
            throw .badDownload("the release has no LanLatch zip")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.workPrefix)\(UUID().uuidString)", isDirectory: true)
        do throws(UpdateError) {
            return try await fetchAndVerify(asset: asset, version: version, over: current, into: work)
        } catch {
            // Never leave the zip and the unpacked app behind (installAndRelaunch removes them after a swap).
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    /// Download folders start with this; `installAndRelaunch` removes the folder of the app it installs.
    static let workPrefix = "LanLatchUpdate-"

    private func fetchAndVerify(asset: GitHubRelease.Asset, version: AppVersion, over current: AppVersion,
                                into work: URL) async throws(UpdateError) -> URL {
        // A fixed name: the asset's name comes from the network and never becomes a path.
        let zip = work.appendingPathComponent("update.zip")
        guard Self.isTrustedDownload(asset.url) else {
            throw .badDownload("it isn't hosted in LanLatch's GitHub releases")
        }
        // Required, so a release without one can't skip the check.
        guard let expected = asset.sha256 else { throw .badDownload("GitHub lists no checksum for it") }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            var request = URLRequest(url: asset.url, timeoutInterval: 120)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("LanLatch-Updater", forHTTPHeaderField: "User-Agent")
            let (temp, response) = try await session.download(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  // The redirect to GitHub's download host must stay on HTTPS.
                  response.url?.scheme == "https" else {
                throw UpdateError.network("download failed")
            }
            try FileManager.default.moveItem(at: temp, to: zip)
        } catch let error as UpdateError {
            throw error
        } catch {
            throw .network(error.localizedDescription)
        }

        guard let data = try? Data(contentsOf: zip, options: .mappedIfSafe) else { throw .badDownload("unreadable") }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw .badDownload("its checksum doesn't match the release") }

        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        guard Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path]) == 0 else {
            throw .badDownload("couldn't unpack the zip")
        }
        let app = unpacked.appendingPathComponent("LanLatch.app", isDirectory: true)
        // A real folder inside the download, never a link to an app elsewhere on the Mac.
        let isLink = (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? true
        guard !isLink, app.resolvingSymlinksInPath().path.hasPrefix(unpacked.resolvingSymlinksInPath().path + "/") else {
            throw .badDownload("it isn't a LanLatch app")
        }
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = bundle.infoDictionary?["CFBundleVersion"] as? String,
              let downloaded = AppVersion(short: short, build: build) else {
            throw .badDownload("it isn't a LanLatch app")
        }
        guard downloaded == version, current < downloaded else {
            throw .badDownload("its version doesn't match the release")
        }
        guard Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else {
            throw .badDownload("its code signature isn't valid")
        }
        return app
    }

    /// Replaces the running app with `newApp` once this process exits, then opens it. Call `NSApp.terminate`
    /// right after. The swap runs in a detached shell; paths are passed as arguments, never in the script text.
    public static func installAndRelaunch(_ newApp: URL) throws(UpdateError) {
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw .cannotInstall("LanLatch can't write to \(parent.path). Move it to your Applications folder.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The download folder (…/LanLatchUpdate-<id>/unpacked/LanLatch.app), removed after the copy; only when
        // the path has that shape, so nothing else is ever deleted.
        let work = newApp.deletingLastPathComponent().deletingLastPathComponent()
        let workPath = work.lastPathComponent.hasPrefix(workPrefix) ? work.path : ""
        process.arguments = ["-c", swapScript, "lanlatch-update",
                             String(ProcessInfo.processInfo.processIdentifier), newApp.path, target.path, workPath,
                             "/usr/bin/open"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw .cannotInstall(error.localizedDescription)
        }
    }

    /// Arguments: the process to wait for, the new app, the app to replace, the download folder ("" for none) and
    /// the tool that opens the result. Whatever fails, an app is opened at the end: LanLatch has already quit, so
    /// giving up silently would leave the user without it.
    static let swapScript = """
        pid="$1"; new="$2"; target="$3"; work="$4"; open="$5"
        while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
        backup="$target.old-$$"
        if mv "$target" "$backup"; then
          if /usr/bin/ditto "$new" "$target"; then
            rm -rf "$backup"
          else
            rm -rf "$target"; mv "$backup" "$target"
          fi
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$target" 2>/dev/null
        [ -n "$work" ] && rm -rf "$work"
        "$open" "$target"
        """

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
