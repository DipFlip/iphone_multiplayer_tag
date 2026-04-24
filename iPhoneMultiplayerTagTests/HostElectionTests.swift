import XCTest
@testable import iPhoneMultiplayerTag

final class HostElectionTests: XCTestCase {
    func testElectsLowestUUIDString() {
        let high = UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000")!
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let middle = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000000")!

        XCTAssertEqual(HostElection.hostID(from: [high, low, middle]), low)
    }
}
