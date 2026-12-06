import Foundation

/// A version as LanLatch numbers it: marketing version plus build number, e.g. 1.0.0 (9).
public struct AppVersion: Sendable, Comparable, CustomStringConvertible {
    public var components: [Int]
    public var build: Int

    public init(components: [Int], build: Int) {
        self.components = components
        self.build = build
    }

    /// From the bundle's CFBundleShortVersionString and CFBundleVersion.
    public init?(short: String, build: String) {
        guard let parts = Self.parts(short), let b = Int(build) else { return nil }
        self.init(components: parts, build: b)
    }

    /// From a release tag: `v1.0.0-b9`, `1.0.0-b9` or `v1.0.0` (build 0).
    public init?(tag: String) {
        var t = tag.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("v") || t.hasPrefix("V") { t.removeFirst() }
        let pieces = t.components(separatedBy: "-b")
        guard pieces.count <= 2, let parts = Self.parts(pieces[0]) else { return nil }
        let build = pieces.count == 2 ? Int(pieces[1]) : 0
        guard let build else { return nil }
        self.init(components: parts, build: build)
    }

    private static func parts(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.components.count, b.components.count)
        for i in 0..<n {
            let x = i < a.components.count ? a.components[i] : 0
            let y = i < b.components.count ? b.components[i] : 0
            if x != y { return x < y }
        }
        return a.build < b.build
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }

    public var description: String {
        let short = components.map(String.init).joined(separator: ".")
        return build > 0 ? "\(short) (\(build))" : short
    }
}

/// The parts of GitHub's "latest release" answer that the updater uses.
public struct GitHubRelease: Decodable, Sendable, Equatable {
    public struct Asset: Decodable, Sendable, Equatable {
        public var name: String
        public var url: URL
        public var size: Int
        /// `sha256:<hex>` when GitHub provides it.
        public var digest: String?

        enum CodingKeys: String, CodingKey {
            case name, size, digest
            case url = "browser_download_url"
        }

        public init(name: String, url: URL, size: Int, digest: String? = nil) {
            self.name = name
            self.url = url
            self.size = size
            self.digest = digest
        }

        /// The expected SHA-256 in lowercase hex, when `digest` carries one.
        public var sha256: String? {
            guard let digest, digest.lowercased().hasPrefix("sha256:") else { return nil }
            return String(digest.dropFirst(7)).lowercased()
        }
    }

    public var tag: String
    public var name: String?
    public var notes: String?
    public var page: URL
    public var draft: Bool
    public var prerelease: Bool
    public var assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case name, draft, prerelease, assets
        case tag = "tag_name"
        case notes = "body"
        case page = "html_url"
    }

    public init(tag: String, name: String? = nil, notes: String? = nil, page: URL, draft: Bool = false,
                prerelease: Bool = false, assets: [Asset]) {
        self.tag = tag
        self.name = name
        self.notes = notes
        self.page = page
        self.draft = draft
        self.prerelease = prerelease
        self.assets = assets
    }

    public var version: AppVersion? { AppVersion(tag: tag) }

    /// The app zip to install: `LanLatch…zip`.
    public var appZip: Asset? {
        assets.first { $0.name.hasPrefix("LanLatch") && $0.name.lowercased().hasSuffix(".zip") }
    }

    /// Whether this release can update a Mac running `current`.
    public func isUpdate(over current: AppVersion) -> Bool {
        guard !draft, !prerelease, let version, appZip != nil else { return false }
        return current < version
    }
}
