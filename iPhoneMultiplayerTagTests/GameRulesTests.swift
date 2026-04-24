import simd
import XCTest
@testable import iPhoneMultiplayerTag

final class GameRulesTests: XCTestCase {
    func testApplyHitDamagesThenEliminatesAndSchedulesRespawn() {
        let shooterID = UUID(uuidString: "10000000-0000-0000-0000-000000000000")!
        let targetID = UUID(uuidString: "20000000-0000-0000-0000-000000000000")!
        let now: TimeInterval = 100

        var players = [
            shooterID: PlayerState(id: shooterID, displayName: "Shooter", color: .cyan, status: .alive),
            targetID: PlayerState(id: targetID, displayName: "Target", color: .magenta, status: .alive)
        ]

        for index in 0..<4 {
            let result = GameRules.applyHit(
                players: players,
                shotID: UUID(),
                shooterID: shooterID,
                targetID: targetID,
                hitPosition: SIMD3<Float>(0, 0, -1),
                now: now + TimeInterval(index)
            )
            XCTAssertNotNil(result)
            players = result!.players
        }

        XCTAssertEqual(players[targetID]?.health, 0)
        XCTAssertEqual(players[targetID]?.status, .respawning)
        XCTAssertEqual(players[targetID]?.respawnReadyAt, now + 3 + GameConstants.respawnDelay)
        XCTAssertEqual(players[shooterID]?.score, 1)

        let respawned = GameRules.updateRespawns(players: players, now: now + 3 + GameConstants.respawnDelay)
        XCTAssertEqual(respawned[targetID]?.health, GameConstants.maxHealth)
        XCTAssertEqual(respawned[targetID]?.status, .alive)
    }

    func testNearestHitUsesForgivingColocalizedTargetPose() {
        let shooterID = UUID(uuidString: "30000000-0000-0000-0000-000000000000")!
        let targetID = UUID(uuidString: "40000000-0000-0000-0000-000000000000")!
        let now: TimeInterval = 20

        let shot = Shot(
            id: UUID(),
            shooterID: shooterID,
            origin: SIMD3<Float>(0, 0, 0),
            direction: SIMD3<Float>(0, 0, -1),
            spawnTime: now
        )

        var targetMatrix = matrix_identity_float4x4
        targetMatrix.columns.3 = SIMD4<Float>(0.2, 0, -2, 1)

        let target = PlayerState(
            id: targetID,
            displayName: "Target",
            color: .magenta,
            status: .alive,
            lastTransform: TransformSnapshot(matrix: targetMatrix, timestamp: now),
            trackingStatus: .colocalized
        )

        let candidate = GameRules.nearestHit(
            for: shot,
            players: [
                shooterID: PlayerState(id: shooterID, displayName: "Shooter", color: .cyan, status: .alive),
                targetID: target
            ],
            now: now
        )

        XCTAssertEqual(candidate?.targetID, targetID)
        XCTAssertNotNil(candidate?.distance)
    }

    func testHealthPickupRestoresHealthAndRemovesPickup() {
        let playerID = UUID(uuidString: "50000000-0000-0000-0000-000000000000")!
        let pickupID = UUID(uuidString: "60000000-0000-0000-0000-000000000000")!
        let now: TimeInterval = 42

        var playerMatrix = matrix_identity_float4x4
        playerMatrix.columns.3 = SIMD4<Float>(0.05, 0, 0, 1)

        let player = PlayerState(
            id: playerID,
            displayName: "Player",
            color: .lime,
            health: 25,
            status: .alive,
            lastTransform: TransformSnapshot(matrix: playerMatrix, timestamp: now),
            trackingStatus: .colocalized
        )
        let pickup = HealthPickup(id: pickupID, position: SIMD3<Float>(0, 0, 0), spawnTime: now)

        XCTAssertEqual(GameRules.nearestHealthPickup(for: player, pickups: [pickup], now: now)?.id, pickupID)

        let result = GameRules.applyHealthPickup(
            players: [playerID: player],
            pickups: [pickup],
            playerID: playerID,
            pickupID: pickupID
        )

        XCTAssertEqual(result?.players[playerID]?.health, GameConstants.maxHealth)
        XCTAssertEqual(result?.pickups, [])
    }
}
