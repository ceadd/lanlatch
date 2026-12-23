import AppKit
import SwiftUI
import LanLatchCore
import LanLatchSystem

enum Palette {
    static let green = Color(red: 0x0e / 255, green: 0x9f / 255, blue: 0x6e / 255)
    static let greenText = Color(red: 0x07 / 255, green: 0x5e / 255, blue: 0x41 / 255)
    static let greenTint = Color(red: 0xd6 / 255, green: 0xf3 / 255, blue: 0xe7 / 255)
    static let indigo = Color(red: 0x5b / 255, green: 0x5b / 255, blue: 0xd6 / 255)
    static let amber = Color(red: 0xd9 / 255, green: 0x82 / 255, blue: 0x1e / 255)
    static let red = Color(red: 0xd9 / 255, green: 0x3b / 255, blue: 0x3b / 255)
}

/// Mockup A: the menu bar popover.
struct MenuBarView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.availableUpdate != nil || model.updateState == .installing {
                UpdateBanner(state: model.updateState) { Task { await model.installUpdate() } }
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
            if model.localNetworkBlocked {
                LocalNetworkBlockedBanner(retry: { model.refreshLocalNetworkAccess() })
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            if model.servers.isEmpty {
                emptyState
            } else {
                // Many shares would make the popover taller than the screen: scroll past a comfortable height.
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(model.servers) { server in
                            ServerCard(model: model, server: server)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxHeight: 440)
                .fixedSize(horizontal: false, vertical: true)
                mountButtons
            }
            Divider()
            menuItems
        }
        .frame(width: 360)
        .onAppear {
            model.refreshLaunchAtLogin()
            model.refreshLocalNetworkAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshLaunchAtLogin()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("LanLatch").font(.system(size: 15, weight: .bold))
                Text(summary).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            if !model.servers.isEmpty { NetworkChip(kind: networkKind) }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var summary: String {
        if model.servers.isEmpty { return "No servers yet" }
        switch model.menuBarState {
        case .latched: return "All shares latched"
        case .paused: return "Paused: reconnect automatically is off"
        case .trouble:
            for s in model.servers {
                switch model.status[s.id] {
                case .authFailed: return "Couldn't sign in to \(s.displayName)"
                case .waitingForNetwork: return "\(s.displayName) is unreachable"
                case .error: return "\(s.displayName) has a problem"
                default: continue
                }
            }
            return "Something needs attention"
        case .unlatched:
            let mounted = model.servers.reduce(0) { $0 + ShareCounts(model: model, server: $1).mounted }
            return mounted == 0 ? "Nothing mounted" : "Some shares aren't mounted"
        }
    }

    private var networkKind: NetworkChip.Kind {
        let routes = model.servers.compactMap { model.status[$0.id]?.activeRoute }
        if routes.contains(.alternate) { return .alternate }
        if routes.contains(.primary) { return .home }
        return .offline
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No servers yet").font(.system(size: 14, weight: .semibold))
            Text("Add your NAS and LanLatch keeps its shares mounted.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add a server…") {
                model.pendingAddServer = true
                SettingsActivation.open(openSettings, model: model)
            }
            .buttonStyle(FilledButtonStyle())
            .frame(width: 160)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }

    // MARK: Buttons and menu

    private var anyMounted: Bool { model.servers.contains { !(model.mountedShares[$0.id] ?? []).isEmpty } }

    private var mountButtons: some View {
        HStack(spacing: 8) {
            Button("Mount all") { model.mountAll() }
                .buttonStyle(FilledButtonStyle())
            Button("Unmount all") { model.unmountAll() }
                .buttonStyle(OutlineButtonStyle())
                .disabled(!anyMounted)
        }
        .padding(12)
    }

    private var menuItems: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: $model.autoReconnect) {
                Text("Reconnect automatically").font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Color(red: 0x34 / 255, green: 0xc7 / 255, blue: 0x59 / 255))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            MenuItemButton(title: "Open in Finder") {
                if let s = model.servers.first(where: { !(model.mountedShares[$0.id] ?? []).isEmpty }) {
                    model.revealInFinder(server: s)
                }
            }
            .disabled(!anyMounted)
            MenuItemButton(title: "Settings…") { SettingsActivation.open(openSettings, model: model) }
                .keyboardShortcut(",")
            MenuItemButton(title: "Quit LanLatch") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

// MARK: - Server card

@MainActor
private struct ShareCounts {
    let mounted: Int
    let total: Int

    init(model: AppModel, server: Server) {
        let names = model.mountedShares[server.id] ?? []
        mounted = server.shares.filter { names.contains($0.name) }.count
        total = server.shares.count
    }
}

private struct ServerCard: View {
    let model: AppModel
    let server: Server

    private func alternateLine(_ alternate: AlternateRoute) -> String {
        switch alternate.rule {
        case .vpn(let vpn): "With \(vpn.name): \(alternate.address.hostLabel)"
        case .primaryUnreachable: "Fallback: \(alternate.address.hostLabel)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(red: 0x3a / 255, green: 0x42 / 255, blue: 0x50 / 255))
                    .frame(width: 34, height: 34)
                    .background(Color(red: 0xee / 255, green: 0xf1 / 255, blue: 0xf6 / 255),
                                in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.displayName).font(.system(size: 14, weight: .semibold))
                    Text(routeLine).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                let counts = ShareCounts(model: model, server: server)
                Text("\(counts.mounted) of \(counts.total)").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if !server.shares.isEmpty { Divider() }
            ForEach(server.shares, id: \.name) { share in
                ShareRow(model: model, server: server, share: share)
            }
            if let alternate = server.alternate, status?.activeRoute != .alternate {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield").foregroundStyle(Palette.indigo)
                    Text(alternateLine(alternate)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
    }

    private var status: ServerStatus? { model.status[server.id] }

    private var routeLine: String {
        switch status {
        case .connected(let route), .switchingPending(from: let route, to: _):
            let name = route == .alternate ? "Alternate" : "Main"
            return "\(name) address · \(server.address(for: route)?.hostLabel ?? "")"
        case .waitingForNetwork: return "Unreachable · waiting for network"
        case .away:
            if case .vpn(let vpn)? = server.alternate?.rule { return "Away from home · connects at home or over \(vpn.name)" }
            return "Away from home · connects on a home network"
        case .authFailed: return "Sign-in failed · check Settings"
        case .error(let message): return message
        case .paused: return "Paused · \(server.primary.hostLabel)"
        case .idle, .none: return "Not connected · \(server.primary.hostLabel)"
        }
    }
}

private struct ShareRow: View {
    let model: AppModel
    let server: Server
    let share: Share

    var body: some View {
        let mounted = model.mountedShares[server.id]?.contains(share.name) == true
        let wanted = model.wantedShares[server.id]?.contains(share.name) == true
        HStack(spacing: 10) {
            Circle()
                .fill(mounted ? Palette.green : wanted ? Palette.amber : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
            Text(share.name).font(.system(size: 13)).lineLimit(1)
            Spacer()
            if mounted {
                Button { model.eject(server: server, share: share.name) } label: {
                    Image(systemName: "eject").font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unmount \(share.name)")
                .help("Unmount \(share.name)")
            } else {
                Button("Mount") { model.mount(server: server, share: share.name) }
                    .buttonStyle(.link)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.green)
                    .frame(height: 26)
                    .accessibilityLabel("Mount \(share.name)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 3)
    }
}

// MARK: - Pieces

private struct NetworkChip: View {
    enum Kind { case home, alternate, offline }
    let kind: Kind

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 7, height: 7)
            Text(title)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(text)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(background, in: Capsule())
    }

    private var title: String {
        switch kind {
        case .home: "Home network"
        case .alternate: "Alternate address"
        case .offline: "Not connected"
        }
    }

    private var dot: Color {
        switch kind {
        case .home: Palette.green
        case .alternate: Palette.indigo
        case .offline: .secondary
        }
    }

    private var text: Color {
        switch kind {
        case .home: Palette.greenText
        case .alternate: Palette.indigo
        case .offline: .secondary
        }
    }

    private var background: Color {
        switch kind {
        case .home: Palette.greenTint
        case .alternate: Palette.indigo.opacity(0.14)
        case .offline: Color.secondary.opacity(0.14)
        }
    }
}

private struct MenuItemButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
                .background(hovering && isEnabled ? Color.primary.opacity(0.08) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct FilledButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(Palette.green.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
    }
}

private struct OutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { OutlineButton(configuration: configuration) }

    /// A view, so it can read whether the button is enabled (a ButtonStyle can't).
    private struct OutlineButton: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isEnabled ? .primary : .tertiary)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(Color(nsColor: .controlBackgroundColor).opacity(configuration.isPressed ? 0.7 : 1),
                            in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(isEnabled ? 0.15 : 0.08)))
                .contentShape(Rectangle())
        }
    }
}

extension ServerAddress {
    /// The host (and a non-default port) without `smb://`, for the menu's narrow lines.
    var hostLabel: String { port.map { "\(host):\($0)" } ?? host }
}

extension ServerStatus {
    /// The route whose mounts are in use, if any.
    var activeRoute: Route? {
        switch self {
        case .connected(let r), .switchingPending(from: let r, to: _): r == .none ? nil : r
        default: nil
        }
    }
}

/// Shown at the top of the popover when a newer release is on GitHub, while it installs, and if that fails.
private struct UpdateBanner: View {
    let state: AppModel.UpdateState
    let install: () -> Void

    private var title: String {
        switch state {
        case .installing: "Installing the update…"
        case .installFailed: "Update failed"
        default: "Update available"
        }
    }

    private var buttonTitle: String { if case .installFailed = state { "Try Again" } else { "Install" } }

    private var detail: String {
        switch state {
        case .available(let release): "Version \(release.version?.description ?? release.tag)"
        case .installFailed(_, let message): message
        default: "LanLatch will reopen by itself"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 18)).foregroundStyle(Palette.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if state == .installing {
                ProgressView().controlSize(.small)
            } else {
                Button(buttonTitle, action: install)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(Palette.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}
