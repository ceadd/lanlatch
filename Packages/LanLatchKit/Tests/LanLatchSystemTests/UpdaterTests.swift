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
}
