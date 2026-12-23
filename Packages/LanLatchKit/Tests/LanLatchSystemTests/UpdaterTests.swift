import Foundation
import Testing
@testable import LanLatchSystem

struct UpdaterTests {
    @Test func downloadsOnlyFromThisRepositorysReleasesOverHTTPS() {
        func trusted(_ s: String) -> Bool { Updater.isTrustedDownload(URL(string: s)!) }
        #expect(trusted("https://github.com/ceadd/lanlatch/releases/download/v1.1.0-b20/LanLatch-1.1.0-b20.zip"))
        #expect(!trusted("http://github.com/ceadd/lanlatch/releases/download/v1.1.0-b20/LanLatch.zip"))
        #expect(!trusted("https://github.com/someone/lanlatch/releases/download/v9/LanLatch.zip"))
        #expect(!trusted("https://evil.example/ceadd/lanlatch/releases/download/v9/LanLatch.zip"))
        #expect(!trusted("https://github.com.evil.example/ceadd/lanlatch/releases/download/v9/LanLatch.zip"))
    }

    @Test func refusesPathsThatLeaveTheRepositoryAndOddAuthorities() {
        func trusted(_ s: String) -> Bool { Updater.isTrustedDownload(URL(string: s)!) }
        #expect(!trusted("https://github.com/ceadd/lanlatch/releases/download/../../../evil/x/releases/download/v9/LanLatch.zip"))
        #expect(!trusted("https://github.com/ceadd/lanlatch/releases/download/%2E%2E/%2E%2E/evil/LanLatch.zip"))
        #expect(!trusted("https://user:pw@github.com/ceadd/lanlatch/releases/download/v9/LanLatch.zip"))
        #expect(!trusted("https://github.com:8443/ceadd/lanlatch/releases/download/v9/LanLatch.zip"))
    }

    /// Runs the swap script on throwaway folders. Returns what the "app" holds afterwards and whether it was opened.
    private func swap(lockFolder: Bool = false, newExists: Bool = true) throws -> (content: String?, opened: Bool) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("LLSwap-\(UUID().uuidString)")
        let apps = root.appendingPathComponent("Applications"), new = root.appendingPathComponent("new.app")
        let target = apps.appendingPathComponent("LanLatch.app"), opened = root.appendingPathComponent("opened")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appendingPathComponent("v"))
        if newExists {
            try fm.createDirectory(at: new, withIntermediateDirectories: true)
            try Data("new".utf8).write(to: new.appendingPathComponent("v"))
        }
        let opener = root.appendingPathComponent("opener")
        try Data("#!/bin/sh\n[ -e \"$1/v\" ] && touch '\(opened.path)'\n".utf8).write(to: opener)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        if lockFolder { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: apps.path) }
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: apps.path)
            try? fm.removeItem(at: root)
        }
        let quit = Process()  // stands in for the app that has quit
        quit.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try quit.run(); quit.waitUntilExit()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", Updater.swapScript, "test", String(quit.processIdentifier), new.path, target.path, "",
                       opener.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return (try? String(contentsOf: target.appendingPathComponent("v"), encoding: .utf8),
                fm.fileExists(atPath: opened.path))
    }

    @Test func swapInstallsTheNewAppAndOpensIt() throws {
        let r = try swap()
        #expect(r.content == "new" && r.opened)
    }

    @Test func failedSwapKeepsAndReopensTheOldApp() throws {
        let locked = try swap(lockFolder: true)
        #expect(locked.content == "old" && locked.opened)
        let missing = try swap(newExists: false)
        #expect(missing.content == "old" && missing.opened)
    }
}
