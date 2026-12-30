import SwiftUI
import LanLatchCore
import LanLatchSystem

/// Mockup B detail pane for one server.
struct ServerDetailView: View {
    let model: AppModel
    let serverID: UUID

    private enum AccountKind: Hashable { case guest, user }

    @State private var nameText = ""
    @State private var addressText = ""
    @State private var addressError: String?
    @State private var accountKind: AccountKind = .guest
    @State private var accountName = ""
    @State private var password = ""
    @State private var hasSavedPassword = false
    @State private var credentialNote: String?
    @State private var credentialError: String?
    @State private var missing: Set<String> = []
    @State private var refreshing = false
    @State private var refreshError: String?
    @State private var confirmDelete = false
    @State private var loaded = false
    @State private var credentialTask: Task<Void, Never>?

    private var server: Server? { model.servers.first { $0.id == serverID } }
    private let credentials = KeychainCredentialStore()

    var body: some View {
        if let server {
            VStack(spacing: 0) {
                header(server)
                Form {
                    connectionSection(server)
                    ConnectionRulesSection(model: model, server: server) { homeWiFi, ethernet in
                        var s = server
                        s.homeWiFi = homeWiFi
                        s.connectOnEthernet = ethernet
                        model.save(s)
                    }
                    AlternateRouteSection(model: model, server: server) { route in
                        var s = server
                        s.alternate = route
                        model.save(s)
                    }
                    sharesSection(server)
                    activitySection(server)
                    Section {
                        Button("Delete Server…", role: .destructive) { confirmDelete = true }
                            .frame(maxWidth: .infinity)
                    }
                }
                .formStyle(.grouped)
            }
            .onAppear { if !loaded { load(server); loaded = true } }
            .confirmationDialog("Remove “\(server.displayName)” from LanLatch?", isPresented: $confirmDelete) {
                Button("Remove", role: .destructive) { model.delete(server.id) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Shares LanLatch mounted will be disconnected. Your saved password stays in Keychain.")
            }
        }
    }

    // MARK: Sections

    private func header(_ server: Server) -> some View {
        PageHeader {
            CommitField(title: "Name", text: $nameText, onCommit: commitName)
                .textFieldStyle(.plain)
        } subtitle: {
            HStack(spacing: 6) {
                Circle().fill(model.status[server.id].dotColor).frame(width: 7, height: 7)
                Text(statusLine(server))
            }
        } actions: {
            Button("Unmount All") { unmountAll(server) }
                .disabled((model.mountedShares[server.id] ?? []).isEmpty)
            Button("Reconnect") { model.reconnect() }
                .buttonStyle(.borderedProminent)
        }
    }

    private func connectionSection(_ server: Server) -> some View {
        Section("Connection") {
            CommitField(title: "Address", text: $addressText, prompt: "smb://nas.local", onCommit: commitAddress)
            if let addressError { ErrorText(addressError) }
            Picker("Sign in as", selection: $accountKind) {
                Text("Guest").tag(AccountKind.guest)
                Text("Registered User").tag(AccountKind.user)
            }
            .onChange(of: accountKind) { _, _ in commitAccount() }
            if accountKind == .user {
                CommitField(title: "Name", text: $accountName, prompt: "Name", onCommit: commitAccount)
                CommitField(title: "Password", text: $password, secure: true,
                            prompt: hasSavedPassword ? "Saved in Keychain" : "Required", onCommit: commitPassword)
                if let credentialError { ErrorText(credentialError) }
                if let credentialNote { HelpText(credentialNote) }
            }
        }
    }

    private func sharesSection(_ server: Server) -> some View {
        Section {
            if server.shares.isEmpty {
                HelpText("No shares yet. Click Refresh to load them from the server.")
            }
            ForEach(server.shares, id: \.name) { share in
                shareRow(server, share)
            }
        } header: {
            HStack {
                Text("Shares")
                Spacer()
                if let refreshError { Text(refreshError).foregroundStyle(Palette.red).font(.system(size: 11)) }
                Button(refreshing ? "Refreshing…" : "Refresh") { Task { await refreshShares(server) } }
                    .disabled(refreshing)
                    .controlSize(.small)
            }
        } footer: {
            HelpText("Shares that are switched on mount when LanLatch starts and reconnect after network changes.")
        }
    }

    private func shareRow(_ server: Server, _ share: Share) -> some View {
        let mounted = model.mountedShares[server.id]?.contains(share.name) == true
        let isMissing = missing.contains(share.name)
        let mountPoint = model.mountPoints[server.id]?[share.name]
        return HStack(spacing: 10) {
            Image(systemName: mounted ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                .foregroundStyle(mounted ? Palette.green : .secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(share.name).font(.system(size: 13, weight: .medium))
                Group {
                    if isMissing {
                        Text("Not found on the server").foregroundStyle(Palette.amber)
                    } else if mounted {
                        Text(mountPoint ?? "Mounted").truncationMode(.middle)
                    } else {
                        Text("Not mounted")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if isMissing {
                Button("Remove") { removeShare(server, share.name) }
                    .controlSize(.small)
            }
            Toggle("Mount \(share.name) at login", isOn: Binding(
                get: { share.mountAtLaunch },
                set: { setMountAtLaunch(server, share.name, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Mount when LanLatch starts")
        }
    }

    private func activitySection(_ server: Server) -> some View {
        let entry = model.activity.last { $0.serverName == server.displayName }
        return Section("Last Event") {
            if let entry {
                LabeledContent {
                    Text(ActivityDate.label(entry.date)).foregroundStyle(.secondary)
                } label: {
                    Text(entry.message).lineLimit(2)
                }
            } else {
                HelpText("Nothing yet")
            }
        }
    }

    // MARK: Status

    private func statusLine(_ server: Server) -> String {
        let mounted = model.mountedShares[server.id]?.count ?? 0
        let status = model.status[server.id]
        switch status {
        case .connected(let route), .switchingPending(from: let route, to: _):
            let via = route == .alternate ? "alternate address" : "main address"
            return "Connected over \(via) · \(mounted) \(mounted == 1 ? "share" : "shares") mounted"
        case .waitingForNetwork: return "Unreachable · waiting for network"
        case .away: return "Away from home · not connecting"
        case .authFailed: return "Sign-in failed · check the name and password"
        case .error(let message): return message
        case .paused: return "Paused · reconnect automatically is off"
        case .idle, .none: return "Not connected"
        }
    }

    // MARK: Actions

    private func load(_ server: Server) {
        nameText = server.displayName
        addressText = server.primary.displayString
        switch server.account {
        case .guest: accountKind = .guest
        case .user(let name): accountKind = .user; accountName = name
        }
        refreshSavedPasswordFlag(server)
    }

    private func refreshSavedPasswordFlag(_ server: Server) {
        if model.isDemo {
            hasSavedPassword = true
        } else if case .user(let name) = server.account {
            // Attributes only: reading the password just to say it exists made macOS ask for Keychain access after
            // an update. Either address counts, as when mounting.
            let hosts = [server.primary.host] + (server.alternate.map { [$0.address.host] } ?? [])
            hasSavedPassword = KeychainCredentialStore.smbSavedLogins().contains { login in
                login.account == name && hosts.contains { $0.caseInsensitiveCompare(login.host) == .orderedSame }
            }
        } else {
            hasSavedPassword = false
        }
    }

    private func commitName() {
        guard var s = server else { return }
        let trimmed = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { nameText = s.displayName; return }
        guard trimmed != s.displayName else { return }
        s.displayName = trimmed
        model.save(s)
    }

    private func commitAddress() {
        guard let s = server else { return }
        switch AddressParser.parse(addressText) {
        case .failure(let error):
            addressError = AlternateRouteSection.message(for: error)
        case .success(let parsed):
            addressError = nil
            addressText = parsed.address.displayString
            guard parsed.address != s.primary else { return }
            inOrder { await change { $0.primary = parsed.address } }
        }
    }

    private func commitAccount() {
        guard let account = typedAccount else { return }
        inOrder { await change { $0.account = account } }
    }

    /// The account as chosen and typed; nil while a registered user has no name.
    private var typedAccount: Account? {
        guard accountKind == .user else { return .guest }
        let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : .user(name: name)
    }

    /// Runs changes that use the Keychain one after another. macOS may ask the user first, and the window must keep
    /// working while it does.
    private func inOrder(_ work: @escaping @MainActor () async -> Void) {
        let previous = credentialTask
        credentialTask = Task {
            await previous?.value
            await work()
        }
    }

    /// Changes the server's address or account. The password is copied first, so the engine finds it.
    private func change(_ edit: (inout Server) -> Void) async {
        guard let old = server else { return }
        var new = old
        edit(&new)
        guard new != old else { return }
        await copyPasswordIfNeeded(from: old, to: new)
        // Other settings may have changed while macOS was asking.
        guard var current = server else { return }
        edit(&current)
        model.save(current)
        refreshSavedPasswordFlag(current)
    }

    /// When the host or user name changes, copy the saved password to the new Keychain item. The old item stays.
    private func copyPasswordIfNeeded(from old: Server, to new: Server) async {
        guard case .user(let oldName) = old.account, case .user(let newName) = new.account,
              old.primary.host != new.primary.host || oldName != newName else { return }
        let credentials = self.credentials
        let from = old.primary.host, to = new.primary.host
        let saved = await KeychainWork.run { () -> Bool in
            guard let pw = (try? credentials.password(host: from, account: oldName)) ?? nil,
                  ((try? credentials.password(host: to, account: newName)) ?? nil) == nil else { return true }
            return (try? credentials.setPassword(pw, host: to, account: newName)) != nil
        }
        credentialError = saved ? nil : "Couldn't save the password to Keychain"
    }

    private func commitPassword() {
        guard !password.isEmpty else { return }
        let typed = password
        password = ""
        // Save the typed account name first so the password goes under the right Keychain account.
        guard let account = typedAccount, case .user(let name) = account else {
            credentialError = "Enter a name before the password."
            return
        }
        inOrder {
            await change { $0.account = account }
            guard let host = server?.primary.host else { return }
            let credentials = self.credentials
            let saved = await KeychainWork.run {
                (try? credentials.setPassword(typed, host: host, account: name)) != nil
            }
            credentialError = saved ? nil : "Couldn't save the password to Keychain"
            credentialNote = saved ? "Saved in Keychain." : nil
            guard saved, let s = server else { return }
            hasSavedPassword = true
            model.save(s)
            model.reconnect()
        }
    }

    private func unmountAll(_ server: Server) {
        for name in (model.mountedShares[server.id] ?? []).sorted() { model.eject(server: server, share: name) }
    }

    private func setMountAtLaunch(_ server: Server, _ name: String, _ on: Bool) {
        var s = server
        guard let i = s.shares.firstIndex(where: { $0.name == name }) else { return }
        s.shares[i].mountAtLaunch = on
        model.save(s)
    }

    private func removeShare(_ server: Server, _ name: String) {
        var s = server
        s.shares.removeAll { $0.name == name }
        missing.remove(name)
        model.save(s)
    }

    private func refreshShares(_ server: Server) async {
        refreshing = true
        refreshError = nil
        defer { refreshing = false }
        // Like the engine: the password may be saved under either address, and away from home only the
        // alternate (e.g. VPN) address answers.
        let addresses = [server.primary] + (server.alternate.map { [$0.address] } ?? [])
        var pw: String?
        if case .user(let name) = server.account {
            let credentials = self.credentials
            pw = await KeychainWork.run {
                addresses.lazy.compactMap { (try? credentials.password(host: $0.host, account: name)) ?? nil }.first
            }
        }
        var result: Result<[String], ShareListError> = .failure(.unreachable)
        for address in addresses {
            do {
                result = .success(try await SMBUtilShareLister().listShares(address: address, account: server.account,
                                                                            password: pw))
            } catch {
                result = .failure(error)
            }
            if case .failure(.unreachable) = result { continue }
            break
        }
        switch result {
        case .success(let fresh):
            guard var current = self.server else { return }
            let merged = ShareListMerge.merge(existing: current.shares, fresh: fresh)
            missing = merged.missing
            if merged.shares != current.shares {
                current.shares = merged.shares
                model.save(current)
            }
        case .failure(let error):
            switch error {
            case .authFailed: refreshError = "Couldn't sign in. Check the name and password."
            case .passwordRequired: refreshError = "No saved password. Enter it under Sign in."
            case .unreachable: refreshError = "The server didn't answer."
            case .other(let message): refreshError = message
            }
        }
    }
}
