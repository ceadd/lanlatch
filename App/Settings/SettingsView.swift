import SwiftUI
import LanLatchCore
import LanLatchSystem

extension Palette {
    static let blue = Color(red: 0x2f / 255, green: 0x5f / 255, blue: 0xd0 / 255)
}

enum GitHubRepo {
    static let url = URL(string: "https://github.com/ceadd/lanlatch")!
    static let releasesURL = URL(string: "https://github.com/ceadd/lanlatch/releases")!
}

/// Mockup B: sidebar (servers, General, Activity) and detail pane.
struct SettingsView: View {
    @Bindable var model: AppModel

    enum Item: Hashable {
        case server(UUID), add, general, activity
    }

    @State private var selection: Item?
    /// Page to show first (debug snapshots); nil picks the first server.
    var initialSelection: Item? = nil
    @State private var lastSelection: Item?
    @State private var showAddSheet = false
    @State private var addedServerID: UUID?

    var body: some View {
        // A fixed sidebar rather than NavigationSplitView: in a Settings window the split view's floating
        // sidebar and its toggle button crowd the window controls.
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 860, idealWidth: 900, minHeight: 620, idealHeight: 720)
        .onAppear {
            model.refreshLaunchAtLogin()
            if selection == nil {
                selection = initialSelection ?? model.servers.first.map { .server($0.id) } ?? .general
            }
        }
        .onChange(of: selection) { _, new in
            if new == .add { showAddSheet = true } else if new != nil { lastSelection = new }
        }
        .sheet(isPresented: $showAddSheet, onDismiss: afterAddSheet) {
            AddServerSheet(app: model) { addedServerID = $0 }
        }
        .onChange(of: model.pendingAddServer, initial: true) { _, pending in
            guard pending else { return }
            selection = .add
            model.pendingAddServer = false
        }
        .onChange(of: model.servers.map(\.id)) { _, ids in
            if case .server(let id) = selection, !ids.contains(id) { selection = .general }
        }
        .task {
            while !Task.isCancelled {
                model.refreshNetworkSummary()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func afterAddSheet() {
        if let id = addedServerID {
            selection = .server(id)
        } else {
            selection = lastSelection ?? .general
        }
        addedServerID = nil
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Servers") {
                ForEach(model.servers) { server in
                    Label {
                        Text(server.displayName)
                    } icon: {
                        Circle().fill(model.status[server.id].dotColor).frame(width: 8, height: 8)
                    }
                    .tag(Item.server(server.id))
                }
                Label("Add a Server…", systemImage: "plus.circle")
                    .foregroundStyle(.secondary)
                    .tag(Item.add)
            }
            Section("LanLatch") {
                Label("General", systemImage: "gearshape").tag(Item.general)
                Label("Activity", systemImage: "list.bullet.rectangle").tag(Item.activity)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { NetworkCard(model: model).padding(12) }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .server(let id):
            ServerDetailView(model: model, serverID: id).id(id)
        case .add:
            Color.clear
        case .general:
            GeneralView(model: model)
        case .activity:
            ActivityView(model: model)
        case nil:
            Color.clear
        }
    }
}

private struct NetworkCard: View {
    let model: AppModel
    private var summary: AppModel.NetworkSummary { model.networkSummary }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CURRENT NETWORK").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            row("wifi", wifiLine, dim: !summary.onWiFi)
            if summary.onWiFi && !summary.ssidKnown {
                LocationAccessButton(model: model, denied: summary.locationDenied)
                    .padding(.leading, 22)
            }
            if summary.wired { row("cable.connector", "Ethernet") }
            row("lock.shield", vpnLine, dim: summary.vpns.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
    }

    private func row(_ symbol: String, _ text: String, dim: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 14).foregroundStyle(.secondary)
            Text(text).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(dim ? .secondary : .primary)
        }
        .font(.system(size: 12, weight: .medium))
        .help(text)
    }

    private var wifiLine: String {
        guard summary.onWiFi else { return "Not on Wi-Fi" }
        guard summary.ssidKnown, let ssid = summary.ssid else { return "Wi-Fi (name hidden)" }
        return ssid
    }

    private var vpnLine: String {
        summary.vpns.isEmpty ? "No VPN" : summary.vpns.map(\.match.name).joined(separator: ", ")
    }
}

/// macOS only reveals the Wi-Fi name to apps with Location access: ask, or open Settings once refused.
struct LocationAccessButton: View {
    let model: AppModel
    let denied: Bool

    var body: some View {
        Button(denied ? "Allow in Location Settings…" : "Show Wi-Fi name…") {
            if denied {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                    NSWorkspace.shared.open(url)
                }
            } else {
                model.requestWiFiAuthorization()
            }
        }
        .buttonStyle(.link)
        .font(.system(size: 11))
    }
}

extension Optional where Wrapped == ServerStatus {
    /// Status dot colour shared by the sidebar and the server header.
    var dotColor: Color {
        switch self {
        case .connected: Palette.green
        case .switchingPending, .paused: Palette.amber
        case .authFailed, .error, .waitingForNetwork: Palette.red
        case .idle, .away, .none: Color.secondary.opacity(0.4)
        }
    }
}
