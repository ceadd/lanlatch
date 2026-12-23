import SwiftUI
import LanLatchCore

struct GeneralView: View {
    @Bindable var model: AppModel

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader { Text("General") }
            form
        }
        .onAppear {
            model.refreshLaunchAtLogin()
            model.refreshNotificationPermission()
        }
        // Back from System Settings: notice a permission just turned on.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLaunchAtLogin()
            model.refreshNotificationPermission()
        }
    }

    private var form: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: $model.launchAtLogin)
                if model.needsLoginApproval {
                    LabeledContent {
                        Button("Open Login Items") { model.openLoginItemsSettings() }
                    } label: {
                        Text("Waiting for your approval")
                        Text("Allow LanLatch in System Settings › General › Login Items.")
                    }
                }
                Toggle(isOn: $model.autoReconnect) {
                    Text("Reconnect automatically")
                    Text("Mount shares again after network changes, sleep and VPN switches.")
                }
            }
            if let error = model.lastError, !model.needsLoginApproval {
                Section { ErrorText(error) }
            }
            Section("Notifications") {
                if model.notificationsAllowed == false {
                    LabeledContent {
                        Button("Open Notification Settings") { model.openNotificationSettings() }
                    } label: {
                        Text("Notifications are turned off")
                        Text("macOS blocks LanLatch's notifications. Turn on Allow Notifications for LanLatch.")
                    }
                }
                Toggle("When a server switches address or reconnects", isOn: $model.notifyOnSwitch)
                Toggle("When a server disconnects or becomes unreachable", isOn: $model.notifyOnLoss)
                Toggle("When sign-in fails", isOn: $model.notifyOnAuthFailure)
            }
            Section("Software Update") {
                LabeledContent("Installed") { Text("Version \(version)").foregroundStyle(.secondary) }
                updateRow
                Toggle(isOn: $model.autoCheckUpdates) {
                    Text("Check for updates automatically")
                    Text("Looks for a new release on GitHub about once a week.")
                }
            }
            Section("About") {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LanLatch").font(.system(size: 17, weight: .bold))
                        Text("Version \(version)").foregroundStyle(.secondary)
                        Text("Made by CEADD").font(.system(size: 13, weight: .semibold))
                    }
                }
                .padding(.vertical, 4)
                Link("github.com/ceadd/lanlatch", destination: GitHubRepo.url)
                Link("Release notes on GitHub", destination: GitHubRepo.releasesURL)
                HelpText("Free and open source under the MIT License.")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var updateRow: some View {
        switch model.updateState {
        case .available(let release):
            LabeledContent {
                HStack(spacing: 8) {
                    Link("What's New", destination: Self.releasePage(release))
                    Button("Install and Relaunch") { Task { await model.installUpdate() } }
                        .buttonStyle(.borderedProminent)
                }
            } label: {
                Text("Version \(release.version?.description ?? release.tag) is available")
            }
        case .installFailed(_, let message):
            LabeledContent {
                Button("Try Again") { Task { await model.installUpdate() } }
            } label: {
                Text(message).foregroundStyle(Palette.red)
            }
        case .installing:
            LabeledContent("Downloading and installing…") { ProgressView().controlSize(.small) }
        case .checking:
            LabeledContent("Checking GitHub…") { ProgressView().controlSize(.small) }
        case .upToDate:
            LabeledContent("LanLatch is up to date") { checkButton }
        case .failed(let message):
            LabeledContent {
                checkButton
            } label: {
                Text(message).foregroundStyle(Palette.red)
            }
        case .idle:
            LabeledContent("Updates") { checkButton }
        }
    }

    /// The release's page from GitHub's answer, opened only when it is an https page on github.com.
    private static func releasePage(_ release: GitHubRelease) -> URL {
        let page = release.page
        return page.scheme == "https" && page.host?.lowercased() == "github.com" ? page : GitHubRepo.releasesURL
    }

    private var checkButton: some View {
        Button("Check for Updates") { Task { await model.checkForUpdates() } }
    }
}
