import Testing
import LanLatchCore

struct NotificationCopyTests {
    @Test func switchedToAlternate() {
        let copy = NotificationCopy.make(kind: .switched, serverName: "Test NAS", route: .alternate, shareCount: 5)
        #expect(copy.title == "Switched Test NAS to its alternate address")
        #expect(copy.body == "5 shares remounted")
    }

    @Test func switchedToMainWithOneShare() {
        let copy = NotificationCopy.make(kind: .switched, serverName: "Test NAS", route: .primary, shareCount: 1)
        #expect(copy.title == "Switched Test NAS to its main address")
        #expect(copy.body == "1 share remounted")
    }

    @Test func lost() {
        let copy = NotificationCopy.make(kind: .lost, serverName: "Test NAS", route: nil, shareCount: nil)
        #expect(copy.title == "Test NAS is unreachable")
        #expect(copy.body == "Shares were disconnected safely and will reconnect when it's back")
    }

    @Test func authFailed() {
        let copy = NotificationCopy.make(kind: .authFailed, serverName: "Test NAS", route: nil, shareCount: nil)
        #expect(copy.title == "Couldn't sign in to Test NAS")
        #expect(copy.body == "Check the password in LanLatch Settings")
    }
}

struct NotificationGatingTests {
    @Test func eachKindFollowsItsOwnToggle() {
        let all = NotificationPrefs(onSwitch: true, onLoss: true, onAuthFailure: true)
        for kind: NotificationKind in [.switched, .lost, .authFailed] {
            #expect(NotificationCopy.shouldPost(kind: kind, prefs: all))
        }
        #expect(!NotificationCopy.shouldPost(kind: .switched, prefs: NotificationPrefs(onSwitch: false, onLoss: true, onAuthFailure: true)))
        #expect(!NotificationCopy.shouldPost(kind: .lost, prefs: NotificationPrefs(onSwitch: true, onLoss: false, onAuthFailure: true)))
        #expect(!NotificationCopy.shouldPost(kind: .authFailed, prefs: NotificationPrefs(onSwitch: true, onLoss: true, onAuthFailure: false)))
        let onlyLoss = NotificationPrefs(onSwitch: false, onLoss: true, onAuthFailure: false)
        #expect(NotificationCopy.shouldPost(kind: .lost, prefs: onlyLoss))
        #expect(!NotificationCopy.shouldPost(kind: .switched, prefs: onlyLoss))
    }

    @Test func switchingReconnectedAndDisconnected() {
        let switching = NotificationCopy.make(kind: .switching, serverName: "Test NAS", route: .primary, shareCount: nil)
        #expect(switching.title == "Switching Test NAS to its main address")
        let back = NotificationCopy.make(kind: .reconnected, serverName: "Test NAS", route: .alternate, shareCount: 2)
        #expect(back.title == "Connected to Test NAS" && back.body == "2 shares mounted from its alternate address")
        let away = NotificationCopy.make(kind: .disconnected, serverName: "Test NAS", route: nil, shareCount: nil)
        #expect(away.title == "Disconnected from Test NAS")
        #expect(!away.body.contains("VPN"))  // the server may not have one
        let none = NotificationPrefs(onSwitch: false, onLoss: false, onAuthFailure: true)
        for kind in [NotificationKind.switching, .reconnected, .disconnected] {
            #expect(!NotificationCopy.shouldPost(kind: kind, prefs: none))
        }
    }
}
