import Foundation
import Observation
import LanLatchCore
import LanLatchSystem

/// State and actions behind the add-a-server sheet. Pure rules live in LanLatchCore (`AddServerCopy`).
@MainActor @Observable
final class AddServerModel {
    var found: [DiscoveredServer] = []
    /// `.denied` when macOS Local Network privacy blocks LanLatch (discovery then finds nothing).
    var localNetwork: LocalNetworkStatus = .unknown
    var progress: [DiscoverySource: Double] = [:]
    var selected: DiscoveredServer.ID? {
        didSet { if selected != oldValue, !followingSelection { selectionChanged() } }
    }

    var manualInput = ""
    var manualError: String?
    var isChecking = false

    var account: Account = .user(name: "") {
        didSet { if account != oldValue { invalidateListing() } }
    }
    var password = "" {
        didSet { if password != oldValue { invalidateListing() } }
    }
    var hasSavedPassword = false

    var shares: [Share] = []
    var listError: String?
    var isListing = false
    var didList = false
    /// The password is being saved; nothing can be changed until then.
    var isAdding = false
    /// The sheet was closed.
    @ObservationIgnored var cancelled = false

    /// Set while `selected` follows its row to a new id: the same server, so what was typed stays.
    @ObservationIgnored private var followingSelection = false
    /// Changes with every new choice of server, to drop a share listing that answers too late.
    @ObservationIgnored private var selectionCount = 0
    @ObservationIgnored private var lastUserName = ""
    @ObservationIgnored private var typedPorts: [DiscoveredServer.ID: Int] = [:]
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let lister: any ShareListing
    @ObservationIgnored private let probe: any Probing
    @ObservationIgnored private let existingServers: () -> [Server]
    @ObservationIgnored private let savedLogins: () -> [SavedLogin]
    /// The Keychain login (Finder's or ours) found for the selected server; never holds the password.
    @ObservationIgnored private var savedLogin: SavedLogin?
    /// The password that just listed shares successfully, kept only until Add or the next change.
    @ObservationIgnored private var verifiedPassword: String?

    init(existingServers: @escaping () -> [Server],
         credentials: any CredentialStoring = KeychainCredentialStore(),
         lister: any ShareListing = SMBUtilShareLister(),
         probe: any Probing = ReachabilityProbe(),
         savedLogins: @escaping () -> [SavedLogin] = KeychainCredentialStore.smbSavedLogins) {
        self.existingServers = existingServers
        self.savedLogins = savedLogins
        self.credentials = credentials
        self.lister = lister
        self.probe = probe
    }

    // MARK: Derived

    var selectedServer: DiscoveredServer? { found.first { $0.id == selected } }

    /// Any of the three searches is still going.
    var isDiscovering: Bool { [.bonjour, .scan, .recent].contains(where: isRunning) }

    func isRunning(_ source: DiscoverySource) -> Bool { progress[source] != 1 && discoveryTask != nil }

    func count(_ source: DiscoverySource) -> Int { found.filter { $0.sources.contains(source) }.count }

    var userName: String {
        get { if case .user(let name) = account { name } else { "" } }
        set { account = .user(name: newValue) }
    }

    var isGuest: Bool {
        get { account == .guest }
        set {
            if newValue {
                if case .user(let name) = account { lastUserName = name }
                account = .guest
            } else {
                account = .user(name: lastUserName.isEmpty ? NSUserName() : lastUserName)
                refreshSavedPassword()
            }
        }
    }

    var canSignIn: Bool {
        guard selectedServer != nil, !isListing else { return false }
        if case .user(let name) = account { return !name.trimmingCharacters(in: .whitespaces).isEmpty }
        return true
    }

    /// An existing server with the same normalized primary host, or configured by this server's IPv4.
    var duplicate: Server? {
        guard let server = selectedServer else { return nil }
        return existingServers().first { server.isSameServer(as: $0) }
    }

    var selectedShareCount: Int { shares.filter(\.mountAtLaunch).count }

    /// The selected server's address can be saved and mounted (AddressParser accepts it, a URL can be built).
    var hasValidAddress: Bool { selectedServer.map { address(for: $0).isValid } ?? false }

    var canAdd: Bool {
        selectedServer != nil && hasValidAddress && selectedShareCount > 0 && duplicate == nil && !isListing
    }

    // MARK: Discovery

    func startDiscovery() {
        stopDiscovery()
        progress = [:]
        discoveryTask = Task { [weak self] in
            if let host = LocalNetworkAccess.probeHost() {
                let status = await LocalNetworkAccess.check(host: host)
                await MainActor.run { self?.localNetwork = status }
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for await event in BonjourBrowser().browse() { await self?.apply(event) }
                    await self?.finish(.bonjour)
                }
                group.addTask { [weak self] in
                    let scanner = SubnetScanner(probe: ReachabilityProbe())
                    for await event in scanner.scan(interfaces: InterfaceReader.current()) {
                        await self?.apply(event)
                    }
                    await self?.finish(.scan)
                }
                group.addTask { [weak self] in
                    for await event in RecentServersReader().servers() { await self?.apply(event) }
                    await self?.finish(.recent)
                }
            }
        }
    }

    func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    private func apply(_ event: DiscoveryEvent) {
        guard !Task.isCancelled else { return }
        if let server = event.server { add(found: server) }
        if let p = event.progress { progress[p.source] = max(progress[p.source] ?? 0, p.fraction) }
    }

    /// Merges `server` into the list and returns its row's id. The selection and a typed port follow a row whose id
    /// changes (a server used before that the scan now finds), instead of the choice vanishing mid-sign-in.
    @discardableResult
    private func add(found server: DiscoveredServer) -> DiscoveredServer.ID {
        let merged = DiscoveryMerge.mergeTracking(found, server)
        found = merged.servers
        for old in merged.replaced {
            if let port = typedPorts.removeValue(forKey: old) { typedPorts[merged.id] = port }
            if selected == old {
                followingSelection = true
                selected = merged.id
                followingSelection = false
            }
        }
        return merged.id
    }

    private func finish(_ source: DiscoverySource) {
        guard !Task.isCancelled else { return }
        progress[source] = 1
    }

    // MARK: Manual entry

    func checkManual() async {
        manualError = nil
        switch AddressParser.parse(manualInput) {
        case .failure(let error):
            manualError = AddServerCopy.message(for: error)
        case .success(let parsed):
            isChecking = true
            defer { isChecking = false }
            guard await probe.isReachable(parsed.address, timeout: .seconds(3)) else {
                manualError = AddServerCopy.unreachable
                return
            }
            let host = parsed.address.host
            let entry = DiscoveredServer(ipv4: Self.isIPv4(host) ? host : nil, host: host,
                                         port: parsed.address.port, sources: [.manual])
            // The row may go by another id: the server may already be in the list under its IP address.
            let id = add(found: entry)
            if let port = parsed.address.port { typedPorts[id] = port }
            selected = id
        }
    }

    // MARK: Sign in

    func signInAndList() async {
        guard let server = selectedServer else { return }
        let choice = selectionCount
        let requestAccount = account
        let requestPassword = password
        isListing = true
        listError = nil
        defer { isListing = false }
        let target = address(for: server)
        var pw: String?
        if case .user(let name) = requestAccount {
            if requestPassword.isEmpty {
                // Use the saved login: ours under the address, else Finder's under any of the server's names.
                let hosts = [target.host] + (savedLogin.map { $0.account == name ? [$0.host] : [] } ?? [])
                let credentials = self.credentials
                pw = await KeychainWork.run {
                    hosts.lazy.compactMap { (try? credentials.password(host: $0, account: name)) ?? nil }.first
                }
                guard selectionCount == choice, account == requestAccount, password == requestPassword else { return }
                guard pw != nil else {
                    listError = "Enter the password for \(name). No saved password was found."
                    return
                }
            } else {
                pw = requestPassword
            }
        }
        do {
            let names = try await lister.listShares(address: target, account: requestAccount, password: pw)
            guard selectionCount == choice, account == requestAccount, password == requestPassword else { return }
            shares = names.map { Share(name: $0, mountAtLaunch: true) }
            didList = true
            verifiedPassword = pw
            if names.isEmpty { listError = "Signed in, but no shares are available for this account" }
        } catch {
            guard selectionCount == choice, account == requestAccount, password == requestPassword else { return }
            shares = []
            didList = false
            switch error {
            case .authFailed:
                listError = requestPassword.isEmpty
                    ? "The saved password was rejected. Type the password to try again."
                    : "The server rejected that name or password"
            case .passwordRequired: listError = "Enter the password for this account"
            case .unreachable: listError = "Couldn't list shares: the server didn't answer"
            case .other(let reason): listError = "Couldn't list shares: \(String(reason.prefix(120)))"
            }
        }
    }

    // MARK: Add

    func makeServer() -> Server {
        let found = selectedServer
        let host = found?.preferredHost ?? ""
        return Server(id: UUID(), displayName: found?.name ?? host,
                      primary: found.map(address(for:)) ?? ServerAddress(host: host),
                      alternate: nil, account: account, shares: shares)
    }

    /// Saves a typed password to the Keychain (never deletes), then hands the server to `save`.
    func add(save: (Server) -> Void) async -> UUID? {
        guard canAdd, !isAdding else { return nil }
        let server = makeServer()
        // Store the password that worked under the server's address, so mounting finds it.
        let toSave = password.isEmpty ? verifiedPassword : password
        if case .user(let name) = account, let toSave, !toSave.isEmpty {
            // Off the main thread: macOS may ask for Keychain access first.
            isAdding = true
            defer { isAdding = false }
            let credentials = self.credentials, host = server.primary.host
            let saved = await KeychainWork.run { () -> Bool in
                if ((try? credentials.password(host: host, account: name)) ?? nil) == toSave { return true }
                return (try? credentials.setPassword(toSave, host: host, account: name)) != nil
            }
            guard !cancelled else { return nil }
            if !saved {
                listError = "Couldn't save the password to the Keychain"
                return nil
            }
        }
        verifiedPassword = nil
        stopDiscovery()
        save(server)
        return server.id
    }

    // MARK: Helpers

    /// Whether a saved login exists for the selected server and typed name. Attributes only: no Keychain prompt.
    func refreshSavedPassword() {
        guard let server = selectedServer, case .user(let name) = account, !name.isEmpty else {
            hasSavedPassword = false
            return
        }
        let host = address(for: server).host
        let logins = savedLogins()
        hasSavedPassword = logins.contains { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.account == name }
            || savedLogin?.account == name
    }

    /// Credentials changed after a listing: the share list no longer proves they work.
    private func invalidateListing() {
        shares = []
        didList = false
        verifiedPassword = nil
    }

    private func selectionChanged() {
        selectionCount += 1
        shares = []
        didList = false
        listError = nil
        password = ""
        savedLogin = selectedServer.flatMap { SavedLogin.best(for: $0, in: savedLogins()) }
        if let saved = savedLogin, !saved.account.isEmpty, account != .guest {
            account = .user(name: saved.account)   // the account Finder signed in with
        } else if case .user(let name) = account, name.isEmpty {
            account = .user(name: NSUserName())
        }
        refreshSavedPassword()
    }

    /// Typed ports are kept as typed; discovered 445 is the default and left implicit.
    private func address(for server: DiscoveredServer) -> ServerAddress {
        let port = typedPorts[server.id] ?? (server.port == 445 ? nil : server.port)
        return ServerAddress(host: server.preferredHost, port: port)
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}
