import SwiftUI
import LanLatchCore

/// "When to connect": the home Wi-Fi networks and Ethernet on which the main address is used.
struct ConnectionRulesSection: View {
    let model: AppModel
    let server: Server
    let onChange: (_ homeWiFi: [String], _ connectOnEthernet: Bool) -> Void

    @State private var ssidText: String
    @State private var ethernet: Bool

    init(model: AppModel, server: Server, onChange: @escaping ([String], Bool) -> Void) {
        self.model = model
        self.server = server
        self.onChange = onChange
        _ssidText = State(initialValue: SSIDList.format(server.homeWiFi))
        _ethernet = State(initialValue: server.connectOnEthernet)
    }

    private var summary: AppModel.NetworkSummary { model.networkSummary }

    var body: some View {
        Section {
            CommitField(title: "Home Wi-Fi", text: $ssidText, prompt: "Any network", onCommit: commit)
            if let ssid = summary.ssid, !SSIDList.parse(ssidText).contains(ssid) {
                LabeledContent("Current network") {
                    HStack(spacing: 8) {
                        Text(ssid).foregroundStyle(.secondary)
                        Button("Add") {
                            ssidText = SSIDList.format(SSIDList.parse(ssidText) + [ssid])
                            commit()
                        }
                        .controlSize(.small)
                    }
                }
            } else if summary.onWiFi && !summary.ssidKnown {
                LabeledContent("Current network") {
                    LocationAccessButton(model: model, denied: summary.locationDenied)
                }
            }
            Toggle(isOn: $ethernet) {
                Text("Connect on Ethernet")
                Text("A wired network has no name; with this on, LanLatch tries the main address there.")
            }
            .onChange(of: ethernet) { _, _ in commit() }
        } header: {
            Text("When to Connect")
        } footer: {
            HelpText(ssidHelp)
        }
    }

    private var ssidHelp: String {
        if SSIDList.parse(ssidText).isEmpty {
            return "The main address is used on any Wi-Fi network. Add your home network (names separated by commas) so LanLatch doesn't try elsewhere, like at a friend's."
        }
        // Mention the VPN only for a server that has one.
        guard case .vpn(let vpn)? = server.alternate?.rule else {
            return "The main address is used only on these networks. Anywhere else LanLatch unmounts and stops trying."
        }
        return "The main address is used only on these networks. Anywhere else LanLatch unmounts and stops trying, unless \(vpn.name) is connected."
    }

    private func commit() {
        let ssids = SSIDList.parse(ssidText)
        if !ssids.isEmpty, server.homeWiFi.isEmpty { model.requestWiFiAuthorization() }
        if ssids != server.homeWiFi || ethernet != server.connectOnEthernet { onChange(ssids, ethernet) }
    }
}
