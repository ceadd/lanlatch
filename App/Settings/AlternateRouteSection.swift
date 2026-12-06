import SwiftUI
import LanLatchCore

/// "Away From Home": the alternate address and when to use it. Saves through `onChange` once the address parses.
struct AlternateRouteSection: View {
    let model: AppModel
    let server: Server
    let onChange: (AlternateRoute?) -> Void

    private enum RuleKind: Hashable { case vpn, unreachable }
    /// The VPN picker's choice: a known range, or a range typed by hand.
    private enum VPNChoice: Hashable { case match(VPNMatch), custom }

    @State private var enabled: Bool
    @State private var addressText: String
    @State private var addressError: String?
    @State private var ruleKind: RuleKind
    @State private var vpnChoice: VPNChoice
    @State private var customRange: String
    @State private var rangeError: String?
    @State private var prefer: Bool
    @State private var detected: [DetectedVPN] = []

    init(model: AppModel, server: Server, onChange: @escaping (AlternateRoute?) -> Void) {
        self.model = model
        self.server = server
        self.onChange = onChange
        let alt = server.alternate
        _enabled = State(initialValue: alt != nil)
        _addressText = State(initialValue: alt?.address.displayString ?? "")
        _prefer = State(initialValue: alt?.preferPrimaryIfReachable ?? true)
        switch alt?.rule {
        case .primaryUnreachable?:
            _ruleKind = State(initialValue: .unreachable)
            _vpnChoice = State(initialValue: .match(.tailscale)); _customRange = State(initialValue: "")
        case .vpn(let m)?:
            _ruleKind = State(initialValue: .vpn)
            _vpnChoice = State(initialValue: .match(m)); _customRange = State(initialValue: m.network)
        case nil:
            _ruleKind = State(initialValue: .vpn)
            _vpnChoice = State(initialValue: .match(.tailscale)); _customRange = State(initialValue: "")
        }
    }

    /// Tailscale always, the saved VPN, and every VPN connected now.
    private var vpnOptions: [VPNMatch] {
        var out: [VPNMatch] = [.tailscale]
        if case .vpn(let m)? = server.alternate?.rule, !out.contains(m) { out.append(m) }
        for d in detected where !out.contains(d.match) { out.append(d.match) }
        return out
    }

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Text("Use an alternate address")
                Text("Reach the NAS another way when you're not home, for example over Tailscale.")
            }
            .onChange(of: enabled) { _, _ in commit() }
            if enabled {
                CommitField(title: "Alternate address", text: $addressText, prompt: "smb://100.64.0.5",
                            onCommit: commit)
                if let addressError { ErrorText(addressError) }
                Picker("Use it when", selection: $ruleKind) {
                    Text("A VPN is connected").tag(RuleKind.vpn)
                    Text("The main address doesn't answer").tag(RuleKind.unreachable)
                }
                .onChange(of: ruleKind) { _, _ in commit() }
                if ruleKind == .vpn { vpnControls }
            }
        } header: {
            Text("Away From Home")
        } footer: {
            if enabled { HelpText(footer) }
        }
        .onAppear { detected = model.connectedVPNs() }
        .onChange(of: model.networkSummary) { _, s in detected = s.vpns }
    }

    private var footer: String {
        switch ruleKind {
        case .vpn:
            "Only the chosen VPN counts: LanLatch never tries the alternate address over another VPN, such as a public one."
        case .unreachable:
            "On a home network, LanLatch falls back to the alternate address when the main one doesn't answer."
        }
    }

    @ViewBuilder private var vpnControls: some View {
        Picker("VPN", selection: $vpnChoice) {
            ForEach(vpnOptions, id: \.self) { m in
                Text(label(for: m)).tag(VPNChoice.match(m))
            }
            Divider()
            Text("Other Range…").tag(VPNChoice.custom)
        }
        .onChange(of: vpnChoice) { _, _ in commit() }
        if vpnChoice == .custom {
            CommitField(title: "VPN address range", text: $customRange, prompt: "10.8.0.0/24", onCommit: commit)
            if let rangeError { ErrorText(rangeError) }
        }
        Toggle(isOn: $prefer) {
            Text("At home, use the main address")
            Text(prefer
                 ? "On a home network the local connection is faster, even with the VPN connected."
                 : "Off: always the alternate address while the VPN is connected, even at home.")
        }
        .onChange(of: prefer) { _, _ in commit() }
    }

    private func label(for m: VPNMatch) -> String {
        let connected = detected.contains { $0.match == m }
        let name = m == .tailscale ? "Tailscale (\(m.network))" : m.name
        return connected ? "\(name) · connected" : name
    }

    private func commit() {
        guard enabled else {
            addressError = nil
            rangeError = nil
            if server.alternate != nil { onChange(nil) }
            return
        }
        let address: ServerAddress
        switch AddressParser.parse(addressText) {
        case .success(let parsed): address = parsed.address; addressError = nil
        case .failure(let error): addressError = Self.message(for: error); return
        }
        let rule: AlternateRule
        switch ruleKind {
        case .unreachable:
            rule = .primaryUnreachable
        case .vpn:
            switch vpnChoice {
            case .match(let m): rule = .vpn(m)
            case .custom:
                let m = VPNMatch(name: "VPN \(customRange.trimmingCharacters(in: .whitespaces))",
                                 network: customRange.trimmingCharacters(in: .whitespaces))
                guard m.isValid else { rangeError = "Enter a range like 10.8.0.0/24."; return }
                rule = .vpn(m)
            }
        }
        rangeError = nil
        let route = AlternateRoute(address: address, rule: rule, preferPrimaryIfReachable: prefer)
        if route != server.alternate { onChange(route) }
    }

    static func message(for error: AddressParseError) -> String {
        switch error {
        case .empty: "Enter an address."
        case .unsupportedScheme: "Only smb:// addresses are supported."
        case .invalidHost: "That doesn't look like a server name or IP address."
        case .invalidPort: "The port must be a number from 1 to 65535."
        }
    }
}
