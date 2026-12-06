import CoreLocation
import CoreWLAN
import Foundation

/// Reads the current Wi-Fi network name. macOS only reveals it while Location is authorized.
///
/// The `CLLocationManager` is created and used on the main actor; its authorization status is mirrored
/// under a lock so `currentSSID()` can be called from any thread.
public final class WiFiReader: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var status: CLAuthorizationStatus = .notDetermined
    @MainActor private var manager: CLLocationManager?
    private var _onAuthorizationChange: (@Sendable () -> Void)?
    /// Called (on the main thread) when Location access changes after setup, so a Wi-Fi rule can be re-checked
    /// as soon as the network name becomes readable or stops being readable.
    public var onAuthorizationChange: (@Sendable () -> Void)? {
        get { lock.withLock { _onAuthorizationChange } }
        set { lock.withLock { _onAuthorizationChange = newValue } }
    }

    public override init() {
        super.init()
        if Thread.isMainThread {
            MainActor.assumeIsolated { setUp() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.setUp() } }
        }
    }

    @MainActor private func setUp() {
        guard manager == nil else { return }
        let m = CLLocationManager()
        m.delegate = self
        manager = m
        store(m.authorizationStatus)
    }

    private func store(_ s: CLAuthorizationStatus) { lock.withLock { status = s } }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let new = manager.authorizationStatus
        let changed = lock.withLock { () -> Bool in
            defer { status = new }
            return status != new
        }
        if changed { onAuthorizationChange?() }
    }

    /// Raw value of `.authorizedWhenInUse`, which the macOS SDK marks unavailable but which can still be reported.
    static let whenInUseRawValue: Int32 = 4

    /// When-in-use and always both let LanLatch read the network name.
    static func isAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        status == .authorizedAlways || status.rawValue == whenInUseRawValue
    }

    /// `known` is false unless Location is authorized; then `ssid` is nil.
    /// When known, a nil `ssid` means the Mac is not on Wi-Fi.
    public func currentSSID() -> (ssid: String?, known: Bool) {
        guard Self.isAuthorized(lock.withLock({ status })) else { return (nil, false) }
        return (CWWiFiClient.shared().interface()?.ssid(), true)
    }

    private var cachedInterfaceName: String?

    /// The Wi-Fi device's BSD name (e.g. `en0`), readable without Location access. Cached once found: it is read
    /// on every network poll, and each CoreWLAN read is an XPC round trip to airportd.
    public func interfaceName() -> String? {
        if let name = lock.withLock({ cachedInterfaceName }) { return name }
        let name = CWWiFiClient.shared().interface()?.interfaceName
        if let name { lock.withLock { cachedInterfaceName = name } }
        return name
    }

    /// Whether Location access lets LanLatch read the network name (no CoreWLAN call).
    public var canReadSSID: Bool { Self.isAuthorized(lock.withLock { status }) }

    /// True until the user has answered the Location prompt.
    public func isAuthorizationUndetermined() -> Bool { lock.withLock { status } == .notDetermined }

    /// True when the user has refused Location access (or it is restricted), so asking again does nothing.
    public func isAuthorizationDenied() -> Bool {
        let s = lock.withLock { status }
        return s == .denied || s == .restricted
    }

    /// Asks for Location access (needed to read the SSID).
    public func requestAuthorization() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.setUp()
                self.manager?.requestWhenInUseAuthorization()
            }
        }
    }
}
