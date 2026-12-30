import SwiftUI
import LanLatchCore
import LanLatchSystem

/// Mockup B2: discover a server, sign in, pick shares.
struct AddServerSheet: View {
    let app: AppModel
    let onAdded: (UUID) -> Void
    @State private var form: AddServerModel
    @Environment(\.dismiss) private var dismiss

    init(app: AppModel, onAdded: @escaping (UUID) -> Void) {
        self.app = app
        self.onAdded = onAdded
        _form = State(initialValue: AddServerModel(existingServers: { [app] in app.servers }))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                foundColumn.frame(width: 420)
                Divider()
                signInColumn
            }
            .disabled(form.isAdding)
        }
        .frame(width: 980, height: 620)
        .onAppear {
            #if DEBUG
            // Debug screenshots: made-up servers instead of searching this Mac's network.
            if app.isDemo { DemoData.fill(form); return }
            #endif
            form.startDiscovery()
        }
        .onDisappear { form.cancelled = true; form.stopDiscovery() }
    }

    // MARK: Header and chips

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Add a server").font(.system(size: 20, weight: .bold))
                Spacer()
                Text("LanLatch searches three ways at once, so a NAS macOS can’t see still shows up")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                chip(.bonjour, running: "Bonjour · searching…", done: "Bonjour", tint: Palette.green,
                     background: Palette.greenTint.opacity(0.6), text: Palette.greenText)
                chip(.scan, running: "Scanning your network for file sharing… \(Int((form.progress[.scan] ?? 0) * 100))%",
                     done: "Network scan", tint: Palette.amber,
                     background: Palette.amber.opacity(0.14), text: Color(red: 0x7a / 255, green: 0x4a / 255, blue: 0x0c / 255))
                chip(.recent, running: "Servers you’ve used · searching…", done: "Servers you’ve used",
                     tint: .secondary, background: Color.secondary.opacity(0.12), text: .secondary)
                Spacer()
                Button("Scan again") { form.startDiscovery() }
                    .controlSize(.small)
                    .disabled(form.isDiscovering)
            }
            if form.localNetwork == .denied { LocalNetworkBlockedBanner { form.startDiscovery() } }
        }
        .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 14)
    }

    private func chip(_ source: DiscoverySource, running: String, done: String, tint: Color,
                      background: Color, text: Color) -> some View {
        let label = form.isRunning(source) ? running : "\(done) · \(form.count(source)) found"
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(label).font(.system(size: 12))
        }
        .foregroundStyle(text)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(background, in: Capsule())
    }

    // MARK: Found list and manual entry

    private var foundColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle("On your network now")
                    ForEach(form.found.filter(\.isLive)) { server in foundRow(server) }
                    if !form.found.contains(where: \.isLive) {
                        Text(form.isDiscovering ? "Looking…" : "Nothing answered on your network. Type an address below.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                    }
                    let usedBefore = form.found.filter { !$0.isLive }
                    if !usedBefore.isEmpty {
                        sectionTitle("Used before · not seen on this network right now").padding(.top, 10)
                        ForEach(usedBefore) { server in foundRow(server) }
                    }
                }
            }
            Text("Can’t see it? Type a name or address")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("Server", text: $form.manualInput, prompt: Text("nas.local, 192.168.1.20 or smb://…"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await form.checkManual() } }
                Button("Check") { Task { await form.checkManual() } }
                    .disabled(form.isChecking || form.isListing)
            }
            if let error = form.manualError {
                Text(error).font(.system(size: 12)).foregroundStyle(Palette.red)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 16)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
    }

    private func foundRow(_ server: DiscoveredServer) -> some View {
        let isSelected = form.selected == server.id
        let detail = ([server.ipv4 ?? nil, "SMB", "found by \(AddServerCopy.foundBy(server.sources))"].compactMap { $0 })
            .joined(separator: " · ")
        return Button { form.selected = server.id } label: {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.system(size: 15))
                    .frame(width: 34, height: 34)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.name ?? server.preferredHost).font(.system(size: 14, weight: .semibold))
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    if server.notVisibleInFinder {
                        Text("not visible in Finder").font(.system(size: 11)).foregroundStyle(Palette.amber)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Palette.blue.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? Palette.blue : Color.primary.opacity(0.12), lineWidth: isSelected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(form.isListing)
    }

    // MARK: Sign in and shares

    private var signInColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let server = form.selectedServer {
                signIn(server)
                sharesList(server)
            } else {
                Text("Pick a server on the left, or type its address.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .frame(maxWidth: .infinity)
    }

    private func signIn(_ server: DiscoveredServer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in to \(server.name ?? server.preferredHost)").font(.system(size: 14, weight: .semibold))
            Toggle("Guest", isOn: $form.isGuest)
            if !form.isGuest {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Name").font(.system(size: 12)).foregroundStyle(.secondary)
                        CommitField(title: "Name", text: $form.userName, onCommit: form.refreshSavedPassword)
                            .textFieldStyle(.roundedBorder).labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Password").font(.system(size: 12)).foregroundStyle(.secondary)
                        SecureField("Password", text: $form.password,
                                    prompt: Text(form.hasSavedPassword ? "Saved in Keychain" : ""))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                            .onSubmit { Task { await form.signInAndList() } }
                    }
                }
                Text(form.hasSavedPassword
                     ? "Leave the password empty to use the one saved in your Keychain."
                     : "Saved in your Mac’s Keychain. LanLatch never stores it anywhere else.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack {
                Button(form.didList ? "Refresh shares" : "Sign in and list shares") {
                    Task { await form.signInAndList() }
                }
                .disabled(!form.canSignIn)
                if form.isListing { ProgressView().controlSize(.small) }
            }
            if let error = form.listError { Text(error).font(.system(size: 12)).foregroundStyle(Palette.red) }
            if let duplicate = form.duplicate {
                Text("Already added as “\(duplicate.displayName)”").font(.system(size: 12)).foregroundStyle(Palette.amber)
            }
        }
    }

    private func sharesList(_ server: DiscoveredServer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Shares on \(server.name ?? server.preferredHost)").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("Read from the NAS after sign-in").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if form.didList, !form.shares.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach($form.shares, id: \.name) { $share in
                            Toggle(isOn: $share.mountAtLaunch) { Text(share.name).font(.system(size: 13)) }
                                .toggleStyle(.checkbox)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            if form.isAdding { ProgressView().controlSize(.small) }
            Button("Cancel") { form.cancelled = true; form.stopDiscovery(); dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(AddServerCopy.addButtonTitle(shareCount: form.selectedShareCount)) {
                Task {
                    if let id = await form.add(save: { app.save($0) }) {
                        onAdded(id)
                        dismiss()
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(Palette.blue)
            .disabled(!form.canAdd || form.isAdding)
        }
    }
}

/// Shown when macOS Local Network privacy blocks LanLatch, so "0 found" is explained and fixable.
struct LocalNetworkBlockedBanner: View {
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.amber)
            VStack(alignment: .leading, spacing: 4) {
                Text("macOS is blocking LanLatch from your local network").font(.system(size: 13, weight: .semibold))
                Text("Turn on LanLatch in System Settings → Privacy & Security → Local Network. Without it LanLatch can’t find or mount your NAS.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open Settings") { NSWorkspace.shared.open(LocalNetworkAccess.settingsURL) }
                    if let retry { Button("Try again", action: retry) }
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Palette.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
