import CoreLocation
import Testing
@testable import LanLatchSystem

struct WiFiReaderTests {
    @Test func whenInUseAndAlwaysBothAuthorize() throws {
        #expect(WiFiReader.isAuthorized(.authorizedAlways))
        #expect(WiFiReader.isAuthorized(try #require(CLAuthorizationStatus(rawValue: WiFiReader.whenInUseRawValue))))
        #expect(!WiFiReader.isAuthorized(.notDetermined))
        #expect(!WiFiReader.isAuthorized(.denied))
        #expect(!WiFiReader.isAuthorized(.restricted))
    }
}
