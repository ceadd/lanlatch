import Foundation
import ServiceManagement

/// Launch at login through `SMAppService.mainApp`.
public enum LoginItem {
    /// True only when registered and approved; `.requiresApproval` counts as off.
    public static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Registered, but the user still has to approve it in System Settings.
    public static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    /// Registered in any form (enabled or awaiting approval), so there is something to unregister.
    public static var isRegistered: Bool { isEnabled || requiresApproval }

    /// Opens System Settings › General › Login Items, where a waiting login item is approved.
    public static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    public static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
