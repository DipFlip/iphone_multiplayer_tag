import XCTest
@testable import iPhoneMultiplayerTag

final class NetworkPacketTests: XCTestCase {
    func testRoundTripsGameMessage() throws {
        let playerID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let packet = NetworkPacket.game(.hello(HelloMessage(
            playerID: playerID,
            displayName: "Device",
            color: .cyan,
            arSessionID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        )))

        let data = try NetworkCodec.encode(packet)
        XCTAssertEqual(try NetworkCodec.decode(data), packet)
    }

    func testRoundTripsCollaborationEnvelope() throws {
        let packet = NetworkPacket.collaboration(CollaborationEnvelope(data: Data([1, 2, 3]), priority: .critical))

        let data = try NetworkCodec.encode(packet)
        XCTAssertEqual(try NetworkCodec.decode(data), packet)
    }
}
