import Foundation
import simd

struct HitCandidate: Equatable {
    var targetID: UUID
    var distance: Float
    var position: SIMD3<Float>
}

enum HostElection {
    static func hostID(from playerIDs: [UUID]) -> UUID? {
        playerIDs.min { $0.uuidString < $1.uuidString }
    }
}

enum HitMath {
    static func intersectionDistance(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        maxDistance: Float,
        targetCenter: SIMD3<Float>,
        radius: Float
    ) -> Float? {
        let normalizedDirection = simd_normalize(direction)
        let originToCenter = origin - targetCenter
        let b = simd_dot(originToCenter, normalizedDirection)
        let c = simd_dot(originToCenter, originToCenter) - radius * radius

        if c <= 0 {
            return 0
        }

        let discriminant = b * b - c
        guard discriminant >= 0 else { return nil }

        let sqrtDiscriminant = sqrt(discriminant)
        let first = -b - sqrtDiscriminant
        let second = -b + sqrtDiscriminant
        let hitDistance = first >= 0 ? first : second

        guard hitDistance >= 0, hitDistance <= maxDistance else { return nil }
        return hitDistance
    }
}

enum GameRules {
    static func resetForRound(players: [UUID: PlayerState], now: TimeInterval, resetScores: Bool) -> [UUID: PlayerState] {
        var updated = players
        for id in updated.keys {
            guard var player = updated[id], player.status != .disconnected else { continue }
            player.health = GameConstants.maxHealth
            if resetScores {
                player.score = 0
            }
            player.status = .alive
            player.isReady = false
            player.respawnReadyAt = nil
            updated[id] = player
        }
        return updated
    }

    static func updateRespawns(players: [UUID: PlayerState], now: TimeInterval) -> [UUID: PlayerState] {
        var updated = players
        for id in updated.keys {
            guard var player = updated[id],
                  player.status == .respawning,
                  let respawnReadyAt = player.respawnReadyAt,
                  now >= respawnReadyAt
            else {
                continue
            }

            player.health = GameConstants.maxHealth
            player.status = .alive
            player.respawnReadyAt = nil
            updated[id] = player
        }
        return updated
    }

    static func applyHit(
        players: [UUID: PlayerState],
        shotID: UUID,
        shooterID: UUID,
        targetID: UUID,
        hitPosition: SIMD3<Float>,
        now: TimeInterval
    ) -> (players: [UUID: PlayerState], event: HitEvent)? {
        guard shooterID != targetID,
              var shooter = players[shooterID],
              var target = players[targetID],
              shooter.status != .disconnected,
              target.isAlive
        else {
            return nil
        }

        target.health = max(0, target.health - GameConstants.shotDamage)
        let eliminated = target.health == 0

        if eliminated {
            shooter.score += GameConstants.eliminationScore
            target.status = .respawning
            target.respawnReadyAt = now + GameConstants.respawnDelay
        }

        var updated = players
        updated[shooterID] = shooter
        updated[targetID] = target

        let event = HitEvent(
            shotID: shotID,
            shooterID: shooterID,
            targetID: targetID,
            position: CodableVector3(hitPosition),
            damage: GameConstants.shotDamage,
            targetHealth: target.health,
            shooterScore: shooter.score,
            isElimination: eliminated,
            respawnReadyAt: target.respawnReadyAt,
            timestamp: now
        )
        return (updated, event)
    }

    static func nearestHit(
        for shot: Shot,
        players: [UUID: PlayerState],
        now: TimeInterval,
        hitRadius: Float = GameConstants.hitRadius
    ) -> HitCandidate? {
        players.values
            .filter { player in
                guard player.id != shot.shooterID,
                      player.isAlive,
                      player.trackingStatus == .colocalized,
                      let timestamp = player.lastTransform?.timestamp
                else {
                    return false
                }
                return now - timestamp <= GameConstants.stalePoseInterval
            }
            .compactMap { player -> HitCandidate? in
                guard let transform = player.lastTransform,
                      let distance = HitMath.intersectionDistance(
                        origin: shot.origin.simd,
                        direction: shot.direction.simd,
                        maxDistance: shot.maxRange,
                        targetCenter: transform.position,
                        radius: hitRadius
                      )
                else {
                    return nil
                }

                let position = shot.origin.simd + shot.direction.simd * distance
                return HitCandidate(targetID: player.id, distance: distance, position: position)
            }
            .min { $0.distance < $1.distance }
    }
}
