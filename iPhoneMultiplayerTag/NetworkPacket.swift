import Foundation

enum CollaborationPriority: String, Codable, Equatable {
    case critical
    case optional
}

struct CollaborationEnvelope: Codable, Equatable {
    var data: Data
    var priority: CollaborationPriority
}

enum NetworkPacket: Codable, Equatable {
    case collaboration(CollaborationEnvelope)
    case game(GameMessage)
}

enum GameMessage: Codable, Equatable {
    case hello(HelloMessage)
    case ready(playerID: UUID, isReady: Bool)
    case startRound(RoundSnapshot)
    case fireRequest(FireRequest)
    case shotSpawned(Shot)
    case hitConfirmed(HitEvent)
    case obstacleHit(ObstacleHitEvent)
    case playerState(PlayerState)
    case scoreboard(ScoreboardSnapshot)
    case healthPickups([HealthPickup])
    case roundEnded(RoundEnded)
    case resyncRequest(requesterID: UUID)
}

enum NetworkCodec {
    static let encoder = JSONEncoder()
    static let decoder = JSONDecoder()

    static func encode(_ packet: NetworkPacket) throws -> Data {
        try encoder.encode(packet)
    }

    static func decode(_ data: Data) throws -> NetworkPacket {
        try decoder.decode(NetworkPacket.self, from: data)
    }
}
