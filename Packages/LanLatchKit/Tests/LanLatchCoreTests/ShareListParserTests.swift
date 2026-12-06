import Testing
@testable import LanLatchCore

struct ShareListParserTests {
    static let fixture = """
    Share                                           Type    Comments
    -------------------------------
    Media Pool                                      Disk
    Projects Archives                               Disk    Printer files
    IPC$                                            Pipe    IPC Service
    homes                                           Disk    user home
    ADMIN$                                          Disk
    HP LaserJet                                     Printer

    6 shares listed
    """

    @Test func parsesDiskSharesOnly() {
        #expect(ShareListParser.parse(Self.fixture) == ["Media Pool", "Projects Archives", "homes"])
    }

    @Test func emptyOutputGivesNoShares() {
        #expect(ShareListParser.parse("") == [])
    }

    @Test func windowsLineEndings() {
        let crlf = Self.fixture.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(ShareListParser.parse(crlf) == ["Media Pool", "Projects Archives", "homes"])
    }

    /// Mirrors smbutil's `%-48s%-8s%s` byte padding.
    static func row(_ name: String, _ type: String = "Disk", _ comment: String = "") -> String {
        let pad = max(0, 48 - name.utf8.count)
        let tpad = max(0, 8 - type.utf8.count)
        return name + String(repeating: " ", count: pad) + type + String(repeating: " ", count: tpad) + comment
    }

    @Test func columnBasedRows() {
        let long47 = String(repeating: "a", count: 47)
        let long50 = String(repeating: "b", count: 50)
        let out = ["Share  Type  Comments", "-------------------------------",
                   Self.row(long47), Self.row(long50, "Disk", "c"), Self.row("Música & Fotos"),
                   Self.row("Backup  Disk Images", "Disk", "x"), Self.row("IPC$", "Pipe"), "", "5 shares listed"].joined(separator: "\n")
        #expect(ShareListParser.parse(out) == [long47, long50, "Música & Fotos", "Backup  Disk Images"])
    }
}
