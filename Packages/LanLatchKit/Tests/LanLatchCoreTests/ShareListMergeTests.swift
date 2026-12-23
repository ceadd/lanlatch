import Testing
@testable import LanLatchCore

struct ShareListMergeTests {
    @Test func keepsExistingTogglesAndAppendsNewSharesOff() {
        let existing = [Share(name: "Media", mountAtLaunch: true), Share(name: "Docs", mountAtLaunch: false)]
        let result = ShareListMerge.merge(existing: existing, fresh: ["Docs", "Media", "Backup"])
        #expect(result.shares == [Share(name: "Media", mountAtLaunch: true),
                                  Share(name: "Docs", mountAtLaunch: false),
                                  Share(name: "Backup", mountAtLaunch: false)])
        #expect(result.missing.isEmpty)
    }

    @Test func flagsVanishedSharesButKeepsThem() {
        let existing = [Share(name: "Media", mountAtLaunch: true), Share(name: "Old", mountAtLaunch: true)]
        let result = ShareListMerge.merge(existing: existing, fresh: ["Media"])
        #expect(result.shares == existing)
        #expect(result.missing == ["Old"])
    }

    @Test func ignoresDuplicateFreshNames() {
        let result = ShareListMerge.merge(existing: [], fresh: ["A", "A", "B"])
        #expect(result.shares.map(\.name) == ["A", "B"])
    }

    @Test func nameThatOnlyChangedCaseIsTheSameShare() {
        let existing = [Share(name: "media", mountAtLaunch: true)]
        let result = ShareListMerge.merge(existing: existing, fresh: ["Media"])
        #expect(result.shares == existing)
        #expect(result.missing.isEmpty)
    }
}
