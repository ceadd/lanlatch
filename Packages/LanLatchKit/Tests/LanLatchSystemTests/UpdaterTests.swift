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
}
