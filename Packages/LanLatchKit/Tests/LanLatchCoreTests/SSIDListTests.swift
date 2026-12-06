import Testing
@testable import LanLatchCore

struct SSIDListTests {
    @Test func parsesCommaSeparatedNames() {
        #expect(SSIDList.parse(" Home , Office,, Home ") == ["Home", "Office"])
    }

    @Test func keepsInternalSpacesAndEmptyInputGivesNone() {
        #expect(SSIDList.parse("My Wi-Fi") == ["My Wi-Fi"])
        #expect(SSIDList.parse("  ,  ").isEmpty)
    }

    @Test func formatsWithCommas() {
        #expect(SSIDList.format(["Home", "Office"]) == "Home, Office")
    }
}
