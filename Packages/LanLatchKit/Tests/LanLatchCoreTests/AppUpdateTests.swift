import Foundation
import Testing
@testable import LanLatchCore

struct AppUpdateTests {
    @Test func parsesTags() {
        #expect(AppVersion(tag: "v1.0.0-b9") == AppVersion(components: [1, 0, 0], build: 9))
        #expect(AppVersion(tag: "1.2") == AppVersion(components: [1, 2], build: 0))
        #expect(AppVersion(tag: "v1.0.0-beta") == nil)
        #expect(AppVersion(tag: "latest") == nil)
    }

    @Test func ordersByVersionThenBuild() throws {
        let current = try #require(AppVersion(short: "1.0.0", build: "8"))
        #expect(current < AppVersion(tag: "v1.0.0-b9")!)
        #expect(current < AppVersion(tag: "v1.0.1-b1")!)
        #expect(!(current < AppVersion(tag: "v1.0.0-b8")!))
        #expect(!(current < AppVersion(tag: "v0.9.9-b99")!))
        #expect(AppVersion(tag: "v1.0-b8")! == current)
    }

    @Test func decodesGitHubReleaseAndPicksZip() throws {
        let json = """
        {"tag_name":"v1.0.0-b9","name":"LanLatch 1.0.0 (build 9)","body":"Fixes","html_url":"https://github.com/o/r/releases/tag/v1.0.0-b9",
         "draft":false,"prerelease":false,
         "assets":[{"name":"notes.txt","browser_download_url":"https://x/notes.txt","size":3},
                   {"name":"LanLatch-1.0.0-b9.zip","browser_download_url":"https://x/LanLatch-1.0.0-b9.zip","size":100,
                    "digest":"sha256:ABCDEF"}]}
        """
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
        #expect(release.appZip?.name == "LanLatch-1.0.0-b9.zip")
        #expect(release.appZip?.sha256 == "abcdef")
        #expect(release.isUpdate(over: AppVersion(components: [1, 0, 0], build: 8)))
        #expect(!release.isUpdate(over: AppVersion(components: [1, 0, 0], build: 9)))
        var draft = release
        draft.draft = true
        #expect(!draft.isUpdate(over: AppVersion(components: [1, 0, 0], build: 1)))
    }
}
