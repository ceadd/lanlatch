import Foundation
import Testing
import LanLatchCore
import LanLatchSystem

private let a = UUID()
private let b = UUID()

struct MenuBarStateTests {
    @Test func allWantedMountedIsLatched() {
        let state = MenuBarState.from(statuses: [a: .connected(.primary)], mounted: [a: ["X", "Y"]],
                                      wanted: [a: ["X", "Y"]], autoReconnect: true)
        #expect(state == .latched)
        #expect(state.symbolName == "externaldrive.connected.to.line.below.fill")
    }

    @Test func troubleStatusesWin() {
        for status: ServerStatus in [.authFailed, .error("e"), .waitingForNetwork] {
            let state = MenuBarState.from(statuses: [a: .connected(.primary), b: status], mounted: [a: ["X"]],
                                          wanted: [a: ["X"]], autoReconnect: true)
            #expect(state == .trouble)
            #expect(state.symbolName == "externaldrive.fill.trianglebadge.exclamationmark")
        }
    }

    @Test func nothingMountedIsUnlatched() {
        let state = MenuBarState.from(statuses: [a: .idle], mounted: [a: []], wanted: [a: ["X"]], autoReconnect: true)
        #expect(state == .unlatched)
        #expect(state.symbolName == "externaldrive.connected.to.line.below")
        #expect(MenuBarState.from(statuses: [:], mounted: [:], wanted: [:], autoReconnect: true) == .unlatched)
    }

    @Test func partlyMountedIsNotLatched() {
        let state = MenuBarState.from(statuses: [a: .connected(.primary)], mounted: [a: ["X"]],
                                      wanted: [a: ["X", "Y"]], autoReconnect: true)
        #expect(state == .unlatched)
    }

    @Test func autoReconnectOffIsPaused() {
        let state = MenuBarState.from(statuses: [a: .authFailed], mounted: [a: ["X"]], wanted: [a: ["X"]],
                                      autoReconnect: false)
        #expect(state == .paused)
        #expect(state.symbolName == "externaldrive")
    }
}
