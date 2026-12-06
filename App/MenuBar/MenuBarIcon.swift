import SwiftUI
import LanLatchSystem

/// The menu bar extra's label: one SF Symbol for the overall state.
struct MenuBarIcon: View {
    let model: AppModel

    var body: some View {
        let state = model.menuBarState
        Image(systemName: state.symbolName)
            .accessibilityLabel(Self.label(state))
    }

    static func label(_ state: MenuBarState) -> String {
        switch state {
        case .latched: "LanLatch: all shares mounted"
        case .trouble: "LanLatch: needs attention"
        case .unlatched: "LanLatch: not mounted"
        case .paused: "LanLatch: paused"
        }
    }
}
