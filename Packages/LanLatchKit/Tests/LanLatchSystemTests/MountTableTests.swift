import Testing
@testable import LanLatchSystem

struct MountTableTests {
    @Test func parsesBonjourNameWithUserAndEncodedShare() {
        let r = MountTable.parse(fromName: "//alex@nas._smb._tcp.local/Projects%20Archives",
                                 mountPoint: "/Volumes/Projects Archives")
        #expect(r?.host == "nas")
        #expect(r?.rawHost == "nas.local")
        #expect(r?.share == "Projects Archives")
    }

    @Test func stripsPortFromHost() {
        let r = MountTable.parse(fromName: "//alex@nas.local:1445/Media", mountPoint: "/Volumes/Media")
        #expect(r?.host == "nas")
        #expect(r?.rawHost == "nas.local")
        #expect(r?.port == 1445)
        #expect(r?.share == "Media")
    }

    @Test func stripsPortFromBracketedIPv6AndKeepsBareIPv6() {
        let bracketed = MountTable.parse(fromName: "//[fd00::5]:1445/Media", mountPoint: "/Volumes/Media")
        #expect(bracketed?.host == "fd00::5")
        #expect(bracketed?.port == 1445)
        let bare = MountTable.parse(fromName: "//fd00::5/Media", mountPoint: "/Volumes/Media")
        #expect(bare?.host == "fd00::5")
        #expect(bare?.port == nil)
    }

    @Test func parsesGuestWithIPAddress() {
        let r = MountTable.parse(fromName: "//GUEST:@192.168.1.20/Media", mountPoint: "/Volumes/Media")
        #expect(r?.host == "192.168.1.20")
        #expect(r?.share == "Media")
    }

    @Test func decodesUnicodeAndReservedCharacters() {
        let r = MountTable.parse(fromName: "//nas/M%C3%BAsica%20%26%20Fotos", mountPoint: "/Volumes/x")
        #expect(r?.host == "nas")
        #expect(r?.share == "Música & Fotos")
    }

    @Test func rejectsNonNetworkDevice() {
        #expect(MountTable.parse(fromName: "/dev/disk3s1", mountPoint: "/") == nil)
    }

    @Test func readsRealMountTableWithoutCrashing() {
        let records = MountTable().smbMounts(ownedMountPoints: [])
        #expect(records.allSatisfy { !$0.mountPoint.isEmpty })
    }
}
