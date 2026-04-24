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

    func testRoundTripsHealthPickupSnapshot() throws {
        let pickup = HealthPickup(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            position: SIMD3<Float>(1, 2, 3),
            spawnTime: 10
        )
        let packet = NetworkPacket.game(.healthPickups([pickup]))

        let data = try NetworkCodec.encode(packet)
        XCTAssertEqual(try NetworkCodec.decode(data), packet)
    }

    func testRoundTripsObstacleHitEvent() throws {
        let event = ObstacleHitEvent(
            shotID: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
            position: CodableVector3(SIMD3<Float>(1, 0, -2)),
            color: .orange,
            timestamp: 12
        )
        let packet = NetworkPacket.game(.obstacleHit(event))

        let data = try NetworkCodec.encode(packet)
        XCTAssertEqual(try NetworkCodec.decode(data), packet)
    }
}
