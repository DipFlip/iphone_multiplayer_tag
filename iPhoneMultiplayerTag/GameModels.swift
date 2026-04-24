import Foundation
import SwiftUI
import UIKit
import simd

enum GameConstants {
    static let minPlayers = 2
    static let maxPlayers = 4
    static let maxHealth = 100
    static let shotDamage = 25
    static let eliminationScore = 1
    static let winningScore = 5
    static let respawnDelay: TimeInterval = 3
    static let shotSpeed: Float = 8
    static let shotRadius: Float = 0.06
    static let shotMaxRange: Float = 10
    static let hitRadius: Float = 0.35
    static let stalePoseInterval: TimeInterval = 1.5
    static let shotCooldown: TimeInterval = 0.35
    static let poseBroadcastInterval: TimeInterval = 0.12
    static let hitParticleCount = 10
    static let obstacleHitParticleCount = 3
    static let hitParticleGravity: Float = -3.8
    static let healthPickupSpawnInterval: TimeInterval = 5
    static let maxHealthPickups = 4
    static let healthPickupRange: Float = 0.20
    static let healthPickupVisualSize: Float = 0.09
    static let healthPickupFloatAmplitude: Float = 0.08
    static let healthPickupFloatPeriod: TimeInterval = 5
}

enum ShootStatus: Equatable {
    case notInRound
    case tracking
    case ready
    case cooldown
    case respawning
}

enum PlayerPalette: Int, Codable, CaseIterable, Equatable, Hashable {
    case cyan
    case magenta
    case lime
    case orange

    static func palette(for id: UUID) -> PlayerPalette {
        let total = id.uuidString.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        let index = total % PlayerPalette.allCases.count
        return PlayerPalette.allCases[index]
    }

    var swiftUIColor: Color {
        switch self {
        case .cyan:
            return Color(red: 0.0, green: 0.85, blue: 1.0)
        case .magenta:
            return Color(red: 1.0, green: 0.18, blue: 0.70)
        case .lime:
            return Color(red: 0.48, green: 1.0, blue: 0.20)
        case .orange:
            return Color(red: 1.0, green: 0.55, blue: 0.05)
        }
    }

    var uiColor: UIColor {
        UIColor(swiftUIColor)
    }
}

enum PlayerStatus: String, Codable, Equatable {
    case lobby
    case ready
    case alive
    case respawning
    case disconnected
}

enum TrackingStatus: String, Codable, Equatable {
    case unknown
    case localizing
    case colocalized
    case stale
}

enum GamePhase: String, Codable, Equatable {
    case lobby
    case inRound
    case roundEnded
}

struct CodableVector3: Codable, Equatable, Hashable {
    var x: Float
    var y: Float
    var z: Float

    init(x: Float, y: Float, z: Float) {
        self.x = x
        self.y = y
        self.z = z
    }

    init(_ value: SIMD3<Float>) {
        self.init(x: value.x, y: value.y, z: value.z)
    }

    var simd: SIMD3<Float> {
        SIMD3<Float>(x, y, z)
    }
}

struct TransformSnapshot: Codable, Equatable {
    var values: [Float]
    var timestamp: TimeInterval

    init(matrix: simd_float4x4, timestamp: TimeInterval) {
        values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z, matrix.columns.0.w,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z, matrix.columns.1.w,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z, matrix.columns.2.w,
            matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z, matrix.columns.3.w
        ]
        self.timestamp = timestamp
    }

    var matrix: simd_float4x4 {
        guard values.count == 16 else { return matrix_identity_float4x4 }
        return simd_float4x4(
            SIMD4<Float>(values[0], values[1], values[2], values[3]),
            SIMD4<Float>(values[4], values[5], values[6], values[7]),
            SIMD4<Float>(values[8], values[9], values[10], values[11]),
            SIMD4<Float>(values[12], values[13], values[14], values[15])
        )
    }

    var position: SIMD3<Float> {
        let column = matrix.columns.3
        return SIMD3<Float>(column.x, column.y, column.z)
    }

    var forward: SIMD3<Float> {
        let column = matrix.columns.2
        return simd_normalize(SIMD3<Float>(-column.x, -column.y, -column.z))
    }
}

struct PlayerState: Identifiable, Codable, Equatable {
    var id: UUID
    var displayName: String
    var color: PlayerPalette
    var health: Int
    var score: Int
    var status: PlayerStatus
    var isReady: Bool
    var arSessionID: UUID?
    var lastTransform: TransformSnapshot?
    var trackingStatus: TrackingStatus
    var respawnReadyAt: TimeInterval?

    init(
        id: UUID,
        displayName: String,
        color: PlayerPalette,
        health: Int = GameConstants.maxHealth,
        score: Int = 0,
        status: PlayerStatus = .lobby,
        isReady: Bool = false,
        arSessionID: UUID? = nil,
        lastTransform: TransformSnapshot? = nil,
        trackingStatus: TrackingStatus = .unknown,
        respawnReadyAt: TimeInterval? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.color = color
        self.health = health
        self.score = score
        self.status = status
        self.isReady = isReady
        self.arSessionID = arSessionID
        self.lastTransform = lastTransform
        self.trackingStatus = trackingStatus
        self.respawnReadyAt = respawnReadyAt
    }

    var isAlive: Bool {
        status == .alive && health > 0
    }
}

struct Shot: Identifiable, Codable, Equatable {
    var id: UUID
    var shooterID: UUID
    var origin: CodableVector3
    var direction: CodableVector3
    var speed: Float
    var radius: Float
    var maxRange: Float
    var spawnTime: TimeInterval

    init(
        id: UUID = UUID(),
        shooterID: UUID,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        speed: Float = GameConstants.shotSpeed,
        radius: Float = GameConstants.shotRadius,
        maxRange: Float = GameConstants.shotMaxRange,
        spawnTime: TimeInterval
    ) {
        self.id = id
        self.shooterID = shooterID
        self.origin = CodableVector3(origin)
        self.direction = CodableVector3(simd_normalize(direction))
        self.speed = speed
        self.radius = radius
        self.maxRange = maxRange
        self.spawnTime = spawnTime
    }

    func position(at time: TimeInterval) -> SIMD3<Float> {
        let age = max(0, Float(time - spawnTime))
        let travel = min(maxRange, age * speed)
        return origin.simd + direction.simd * travel
    }

    var lifetime: TimeInterval {
        TimeInterval(maxRange / speed)
    }
}

struct HitEffect: Identifiable, Equatable {
    var id: UUID
    var origin: CodableVector3
    var velocity: CodableVector3
    var color: PlayerPalette
    var radius: Float
    var lifetime: TimeInterval
    var startTime: TimeInterval

    func position(at time: TimeInterval) -> SIMD3<Float> {
        let age = max(0, Float(time - startTime))
        let gravity = SIMD3<Float>(0, GameConstants.hitParticleGravity, 0)
        return origin.simd + velocity.simd * age + 0.5 * gravity * age * age
    }

    func scale(at time: TimeInterval) -> Float {
        let progress = min(1, max(0, Float((time - startTime) / lifetime)))
        return max(0.05, 1 - progress)
    }
}

struct HealthPickup: Identifiable, Codable, Equatable {
    var id: UUID
    var position: CodableVector3
    var spawnTime: TimeInterval

    init(id: UUID = UUID(), position: SIMD3<Float>, spawnTime: TimeInterval) {
        self.id = id
        self.position = CodableVector3(position)
        self.spawnTime = spawnTime
    }

    func displayPosition(at time: TimeInterval) -> SIMD3<Float> {
        let phase = Float((time - spawnTime) / GameConstants.healthPickupFloatPeriod) * 2 * Float.pi
        let offset = sin(phase) * GameConstants.healthPickupFloatAmplitude
        return position.simd + SIMD3<Float>(0, offset, 0)
    }
}

struct HelloMessage: Codable, Equatable {
    var playerID: UUID
    var displayName: String
    var color: PlayerPalette
    var arSessionID: UUID?
}

struct FireRequest: Codable, Equatable {
    var shotID: UUID
    var shooterID: UUID
    var origin: CodableVector3
    var direction: CodableVector3
    var requestedAt: TimeInterval
}

struct HitEvent: Codable, Equatable {
    var shotID: UUID
    var shooterID: UUID
    var targetID: UUID
    var position: CodableVector3
    var damage: Int
    var targetHealth: Int
    var shooterScore: Int
    var isElimination: Bool
    var respawnReadyAt: TimeInterval?
    var timestamp: TimeInterval
}

struct ObstacleHitEvent: Codable, Equatable {
    var shotID: UUID
    var position: CodableVector3
    var color: PlayerPalette
    var timestamp: TimeInterval
}

struct RoundSnapshot: Codable, Equatable {
    var startedAt: TimeInterval
    var players: [PlayerState]
}

struct ScoreboardSnapshot: Codable, Equatable {
    var phase: GamePhase
    var players: [PlayerState]
}

struct RoundEnded: Codable, Equatable {
    var winnerID: UUID
    var endedAt: TimeInterval
    var players: [PlayerState]
}
