import Foundation
import LanLatchCore

public protocol SnapshotProviding: Sendable {
    func snapshot(needsSSID: Bool) async -> NetworkSnapshot
}

/// Wi-Fi, wired and VPN state from the interface list; the Wi-Fi name from CoreWLAN when a rule needs it.
public struct SystemSnapshotProvider: SnapshotProviding {
    private let wifi: WiFiReader

    public init(wifi: WiFiReader = WiFiReader()) {
        self.wifi = wifi
    }

    public func snapshot(needsSSID: Bool) async -> NetworkSnapshot {
        Self.make(wifi: wifi, needsSSID: needsSSID)
    }

    /// The full snapshot, Wi-Fi name included when readable; for change detection and the Settings card.
    public static func current(wifi: WiFiReader) -> NetworkSnapshot { make(wifi: wifi, needsSSID: true) }

    /// Reads the network name only while the Wi-Fi interface has an IPv4 address: off Wi-Fi it can't matter, and
    /// skipping it saves a CoreWLAN round trip on every poll.
    private static func make(wifi: WiFiReader, needsSSID: Bool) -> NetworkSnapshot {
        let interfaces = InterfaceReader.current()
        let wifiName = wifi.interfaceName()
        var ssid: String?
        var known = false
        if needsSSID, wifi.canReadSSID {
            known = true
            if interfaces.contains(where: { $0.name == wifiName && $0.isUp && $0.family == .ipv4 }) {
                (ssid, known) = wifi.currentSSID()
            }
        }
        return NetworkSnapshot.from(interfaces: interfaces, wifiInterface: wifiName, ssid: ssid, ssidKnown: known)
    }
}
