import Foundation
import Testing
@testable import LanLatchSystem

private func run(_ tool: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private struct DiskImage {
    let dmg: String
    let mountPoint: String

    static func attach() throws -> DiskImage {
        let dmg = NSTemporaryDirectory() + "LLTest-\(UUID().uuidString).dmg"
        let (c1, o1) = run("/usr/bin/hdiutil", ["create", "-size", "2m", "-fs", "APFS", "-volname", "LLTest", dmg])
        try #require(c1 == 0, "\(o1)")
        let (c2, o2) = run("/usr/bin/hdiutil", ["attach", "-nobrowse", dmg])
        try #require(c2 == 0, "\(o2)")
        let line = o2.split(separator: "\n").first { $0.contains("/Volumes/") }
        let mp = line.flatMap { l in l.range(of: "/Volumes/").map { String(l[$0.lowerBound...]) } }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return DiskImage(dmg: dmg, mountPoint: try #require(mp))
    }

    func cleanUp() {
        _ = run("/usr/bin/hdiutil", ["detach", "-force", mountPoint])
        try? FileManager.default.removeItem(atPath: dmg)
    }
}

struct MounterTests {
    @Test func epermIsPermissionDeniedNotAuthFailure() {
        #expect(Mounter.mapMountStatus(EPERM) == .permissionDenied)
        #expect(Mounter.mapMountStatus(EAUTH) == .authFailed)
    }

    @Test func freshDirectoryIsNotBusy() throws {
        let dir = NSTemporaryDirectory() + "ll-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(!Mounter().isBusy(mountPoint: dir))
    }

    @Test func volumeWithOpenFileIsBusyAndUnmountReportsBusy() async throws {
        let image = try DiskImage.attach()
        defer { image.cleanUp() }
        let mounter = Mounter()
        #expect(!mounter.isBusy(mountPoint: image.mountPoint))

        let path = image.mountPoint + "/held.txt"
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        #expect(mounter.isBusy(mountPoint: image.mountPoint))

        do {
            try await mounter.unmount(mountPoint: image.mountPoint, force: false)
            Issue.record("unmount unexpectedly succeeded")
        } catch {
            #expect(error == .busy)
        }
    }

    @Test func unmountThatNeverAnswersTimesOut() async {
        #expect(await Mounter.firstAnswer(within: .milliseconds(50)) { _ in } == .timedOut)
        #expect(await Mounter.firstAnswer(within: .seconds(5)) { $0(nil) } == nil)
        #expect(await Mounter.firstAnswer(within: .seconds(5)) { $0(.busy) } == .busy)
    }
}
