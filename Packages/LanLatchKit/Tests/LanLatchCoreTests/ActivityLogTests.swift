import Foundation
import Testing
@testable import LanLatchCore

struct ActivityLogTests {
    @Test func capsAtCapacityDroppingOldest() {
        let cap = ActivityLog.capacity
        #expect(cap == 500)
        var log = ActivityLog()
        for i in 0...cap { log.append(ActivityEntry(serverName: "S", kind: .info, message: "entry \(i)")) }
        #expect(log.entries.count == cap)
        #expect(log.entries.first?.message == "entry 1")
        #expect(log.entries.last?.message == "entry \(cap)")
        // An older, longer saved log is trimmed on load.
        let long = ActivityLog(entries: (0..<(cap + 150)).map { ActivityEntry(serverName: nil, kind: .info, message: "\($0)") })
        #expect(long.entries.count == cap && long.entries.first?.message == "150")
        log.clear()
        #expect(log.entries.isEmpty)
    }

    @Test func exportTextHasOneLinePerEntryWithoutPasswords() {
        var log = ActivityLog()
        log.append(ActivityEntry(serverName: "Test NAS", kind: .mount, message: "Mounted A"))
        log.append(ActivityEntry(serverName: nil, kind: .evaluation, message: "Evaluating servers (launch)"))
        log.append(ActivityEntry(serverName: "Test NAS", kind: .error, message: "Sign-in rejected",
                                 notification: .authFailed))
        let text = log.exportText()
        let lines = text.split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].contains("[mount] Test NAS: Mounted A"))
        #expect(lines[1].contains("[evaluation] Evaluating servers (launch)"))
        #expect(!text.lowercased().contains("password"))
    }

    @Test func savesAndLoads() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ll-activity-\(UUID().uuidString)").appendingPathComponent("activity.json")
        var log = ActivityLog()
        log.append(ActivityEntry(serverName: "S", kind: .routeChange, message: "Switched", notification: .switched))
        try log.save(to: url)
        #expect(ActivityLog.load(from: url).entries == log.entries)
        #expect(ActivityLog.load(from: url.appendingPathExtension("missing")).entries.isEmpty)
    }
}

struct ActivityEntryNotificationDetailTests {
    @Test func switchedDetailRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ll-activity-\(UUID().uuidString)").appendingPathComponent("activity.json")
        var log = ActivityLog()
        log.append(ActivityEntry(serverName: "S", kind: .routeChange, message: "Switched", notification: .switched,
                                 route: .alternate, shareCount: 3))
        try log.save(to: url)
        let loaded = try #require(ActivityLog.load(from: url).entries.first)
        #expect(loaded.route == .alternate)
        #expect(loaded.shareCount == 3)
    }

    @Test func entriesWithoutDetailStillDecode() throws {
        let json = """
        {"entries":[{"id":"00000000-0000-0000-0000-000000000001","date":0,"serverName":"S","kind":"info","message":"m"}]}
        """
        let log = try JSONDecoder().decode(ActivityLog.self, from: Data(json.utf8))
        #expect(log.entries.first?.route == nil)
        #expect(log.entries.first?.shareCount == nil)
    }
}
