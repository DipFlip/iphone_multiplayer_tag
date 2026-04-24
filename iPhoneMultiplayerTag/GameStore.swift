import ARKit
import Foundation
import MultipeerConnectivity
import SwiftUI
import UIKit

@MainActor
final class GameStore: ObservableObject {
    @Published private(set) var players: [UUID: PlayerState]
    @Published private(set) var phase: GamePhase = .lobby
    @Published private(set) var activeShots: [Shot] = []
    @Published private(set) var effects: [HitEffect] = []
    @Published private(set) var healthPickups: [HealthPickup] = []
    @Published private(set) var statusText = "Looking for players"
    @Published private(set) var connectedPeerCount = 0
    @Published private(set) var roundWinnerID: UUID?
    @Published private(set) var shootStatus: ShootStatus = .notInRound
    @Published private(set) var hitFeedbackTrigger = 0

    let localPlayerID: UUID

    private let network: MultipeerGameSession
    private var peerToPlayerID: [MCPeerID: UUID] = [:]
    private var participantPoseTimes: [UUID: TimeInterval] = [:]
    private var participantTransformsByARSessionID: [UUID: TransformSnapshot] = [:]
    private var networkPlayerTransforms: [UUID: TransformSnapshot] = [:]
    private var localARSessionID: UUID?
    private var hasStartedNetworking = false
    private var timer: Timer?
    private var lastPoseBroadcastAt: TimeInterval = 0
    private var lastShotAt: TimeInterval = 0
    private var lastHealthPickupSpawnAt: TimeInterval = 0
    private var collaborationReceiver: ((Data) -> Void)?
    private var pendingHitShotIDs = Set<UUID>()

    init() {
        let identity = Self.loadOrCreateIdentity()
        localPlayerID = identity
        let displayName = Self.loadDisplayName() ?? UIDevice.current.name
        let peerDisplayName = "\(displayName)-\(identity.uuidString.prefix(4))"
        network = MultipeerGameSession(displayName: peerDisplayName)

        let localPlayer = PlayerState(
            id: identity,
            displayName: displayName,
            color: PlayerPalette.palette(for: identity)
        )
        players = [identity: localPlayer]

        configureNetworkCallbacks()
        startTimer()
    }

    deinit {
        timer?.invalidate()
        network.stop()
    }

    var sortedPlayers: [PlayerState] {
        players.values.sorted { lhs, rhs in
            lhs.id.uuidString < rhs.id.uuidString
        }
    }

    var localPlayer: PlayerState {
        players[localPlayerID] ?? PlayerState(
            id: localPlayerID,
            displayName: Self.loadDisplayName() ?? UIDevice.current.name,
            color: PlayerPalette.palette(for: localPlayerID)
        )
    }

    var hostID: UUID? {
        let activeIDs = players.values
            .filter { $0.status != .disconnected }
            .map(\.id)
        return HostElection.hostID(from: activeIDs)
    }

    var isHost: Bool {
        hostID == localPlayerID
    }

    var hostName: String {
        guard let hostID, let host = players[hostID] else { return "None" }
        return host.displayName
    }

    func startNetworking() {
        guard !hasStartedNetworking else { return }
        hasStartedNetworking = true
        network.start()
        sendHello()
    }

    var canShoot: Bool {
        shootStatus == .ready
    }

    func setDisplayName(_ rawName: String) {
        let displayName = Self.sanitizedDisplayName(rawName)
        guard displayName != localPlayer.displayName else { return }

        UserDefaults.standard.set(displayName, forKey: Self.displayNameKey)
        updatePlayer(localPlayerID) { player in
            player.displayName = displayName
        }
        sendHello()
    }

    func setCollaborationReceiver(_ receiver: @escaping (Data) -> Void) {
        collaborationReceiver = receiver
    }

    func publishLocalARSession(identifier: UUID) {
        guard localARSessionID != identifier else { return }
        localARSessionID = identifier
        updatePlayer(localPlayerID) { player in
            player.arSessionID = identifier
        }
        sendHello()
    }

    func sendCollaborationData(_ data: ARSession.CollaborationData) {
        guard !network.connectedPeers.isEmpty,
              let encodedData = try? NSKeyedArchiver.archivedData(withRootObject: data, requiringSecureCoding: true)
        else {
            return
        }

        let priority: CollaborationPriority = data.priority == .critical ? .critical : .optional
        network.sendToAll(.collaboration(CollaborationEnvelope(data: encodedData, priority: priority)), reliably: priority == .critical)
    }

    func updateLocalCameraTransform(_ matrix: simd_float4x4, trackingStatus: TrackingStatus, timestamp: TimeInterval) {
        let snapshot = TransformSnapshot(matrix: matrix, timestamp: timestamp)
        networkPlayerTransforms[localPlayerID] = snapshot
        updatePlayer(localPlayerID) { player in
            player.lastTransform = snapshot
            player.trackingStatus = trackingStatus
        }
        updateShootStatus(now: timestamp)

        guard timestamp - lastPoseBroadcastAt >= GameConstants.poseBroadcastInterval else { return }
        lastPoseBroadcastAt = timestamp
        network.sendToAll(.game(.playerState(localPlayer)), reliably: false)
    }

    func updateParticipantTransform(arSessionID: UUID, matrix: simd_float4x4, timestamp: TimeInterval) {
        let snapshot = TransformSnapshot(matrix: matrix, timestamp: timestamp)
        participantTransformsByARSessionID[arSessionID] = snapshot
        guard let playerID = players.values.first(where: { $0.arSessionID == arSessionID })?.id else { return }
        applyParticipantTransform(snapshot, to: playerID)
    }

    func hostWorldPosition(_ position: SIMD3<Float>, now: TimeInterval) -> SIMD3<Float>? {
        guard let transform = hostWorldToLocalTransform(now: now) else { return nil }
        let result = transform * SIMD4<Float>(position.x, position.y, position.z, 1)
        return SIMD3<Float>(result.x, result.y, result.z)
    }

    func setReady(_ isReady: Bool) {
        guard phase != .inRound else { return }

        if phase == .roundEnded {
            phase = .lobby
            roundWinnerID = nil
            activeShots.removeAll()
            effects.removeAll()
            healthPickups.removeAll()
        }

        updatePlayer(localPlayerID) { player in
            player.isReady = isReady
            player.status = isReady ? .ready : .lobby
        }
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
        network.sendToAll(.game(.ready(playerID: localPlayerID, isReady: isReady)), reliably: true)
        checkStartConditions()
    }

    func shoot() {
        let now = Date.timeIntervalSinceReferenceDate
        updateShootStatus(now: now)
        guard canShoot,
              let transform = localPlayer.lastTransform
        else {
            return
        }

        lastShotAt = now
        let request = FireRequest(
            shotID: UUID(),
            shooterID: localPlayerID,
            origin: CodableVector3(transform.position),
            direction: CodableVector3(transform.forward),
            requestedAt: now
        )

        if isHost {
            handleFireRequest(request)
        } else {
            let predictedShot = Shot(
                id: request.shotID,
                shooterID: request.shooterID,
                origin: request.origin.simd,
                direction: request.direction.simd,
                spawnTime: now
            )
            appendShotIfNeeded(predictedShot)
            network.sendToAll(.game(.fireRequest(request)), reliably: true)
        }
        updateShootStatus(now: now)
    }

    func registerObstacleHit(shotID: UUID, position: SIMD3<Float>) {
        guard isHost,
              phase == .inRound,
              let shot = activeShots.first(where: { $0.id == shotID })
        else {
            return
        }

        pendingHitShotIDs.remove(shotID)
        let event = ObstacleHitEvent(
            shotID: shotID,
            position: CodableVector3(position),
            color: players[shot.shooterID]?.color ?? .orange,
            timestamp: Date.timeIntervalSinceReferenceDate
        )
        applyObstacleHitEvent(event)
        network.sendToAll(.game(.obstacleHit(event)), reliably: true)
    }

    private func configureNetworkCallbacks() {
        network.onPacket = { [weak self] packet, peerID in
            self?.handle(packet, from: peerID)
        }
        network.onPeerStateChanged = { [weak self] peerID, state in
            self?.handlePeer(peerID, changedTo: state)
        }
        network.onError = { [weak self] message in
            self?.statusText = message
        }
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    private func handle(_ packet: NetworkPacket, from peerID: MCPeerID) {
        switch packet {
        case let .collaboration(envelope):
            collaborationReceiver?(envelope.data)
        case let .game(message):
            handle(message, from: peerID)
        }
    }

    private func handle(_ message: GameMessage, from peerID: MCPeerID) {
        switch message {
        case let .hello(hello):
            peerToPlayerID[peerID] = hello.playerID
            mergePlayer(
                PlayerState(
                    id: hello.playerID,
                    displayName: hello.displayName,
                    color: hello.color,
                    health: players[hello.playerID]?.health ?? GameConstants.maxHealth,
                    score: players[hello.playerID]?.score ?? 0,
                    status: players[hello.playerID]?.status ?? .lobby,
                    isReady: players[hello.playerID]?.isReady ?? false,
                    arSessionID: hello.arSessionID,
                    lastTransform: players[hello.playerID]?.lastTransform,
                    trackingStatus: players[hello.playerID]?.trackingStatus ?? .unknown,
                    respawnReadyAt: players[hello.playerID]?.respawnReadyAt
                )
            )
            checkStartConditions()

        case let .ready(playerID, isReady):
            updatePlayer(playerID) { player in
                player.isReady = isReady
                player.status = isReady ? .ready : .lobby
            }
            checkStartConditions()

        case let .startRound(snapshot):
            applyRoundStart(snapshot)

        case let .fireRequest(request):
            guard isHost else { return }
            handleFireRequest(request)

        case let .shotSpawned(shot):
            appendShotIfNeeded(shot)

        case let .hitConfirmed(event):
            applyHitEvent(event)

        case let .obstacleHit(event):
            applyObstacleHitEvent(event)

        case let .playerState(player):
            guard player.id != localPlayerID else { return }
            mergePlayer(player)

        case let .scoreboard(snapshot):
            mergeScoreboard(snapshot)

        case let .healthPickups(pickups):
            healthPickups = pickups

        case let .roundEnded(roundEnded):
            applyRoundEnded(roundEnded)

        case .resyncRequest:
            guard isHost else { return }
            broadcastScoreboard(reliably: true)
            broadcastHealthPickups(reliably: true)
        }
    }

    private func handlePeer(_ peerID: MCPeerID, changedTo state: MCSessionState) {
        connectedPeerCount = network.connectedPeers.count
        switch state {
        case .connected:
            statusText = "\(connectedPeerCount + 1) player(s) connected"
            sendHello()
        case .notConnected:
            if let playerID = peerToPlayerID[peerID] {
                updatePlayer(playerID) { player in
                    player.status = .disconnected
                    player.isReady = false
                }
            }
            peerToPlayerID[peerID] = nil
            statusText = "\(connectedPeerCount + 1) player(s) connected"
        case .connecting:
            statusText = "Connecting to \(peerID.displayName)"
        @unknown default:
            break
        }
    }

    private func sendHello() {
        let message = HelloMessage(
            playerID: localPlayerID,
            displayName: localPlayer.displayName,
            color: localPlayer.color,
            arSessionID: localARSessionID
        )
        network.sendToAll(.game(.hello(message)), reliably: true)
    }

    private func checkStartConditions() {
        guard isHost, phase == .lobby else { return }

        let activePlayers = players.values.filter { $0.status != .disconnected }
        guard activePlayers.count >= GameConstants.minPlayers,
              activePlayers.count <= GameConstants.maxPlayers,
              activePlayers.allSatisfy(\.isReady)
        else {
            return
        }

        let now = Date.timeIntervalSinceReferenceDate
        let roundPlayers = GameRules.resetForRound(players: players, now: now, resetScores: true)
        players = roundPlayers
        phase = .inRound
        roundWinnerID = nil
        healthPickups.removeAll()
        lastHealthPickupSpawnAt = now - GameConstants.healthPickupSpawnInterval
        updateShootStatus(now: now)

        let snapshot = RoundSnapshot(startedAt: now, players: sortedPlayers)
        network.sendToAll(.game(.startRound(snapshot)), reliably: true)
        broadcastHealthPickups(reliably: true)
    }

    private func applyRoundStart(_ snapshot: RoundSnapshot) {
        rememberHostTransform(from: snapshot.players)
        var updated = players
        for player in snapshot.players {
            updated[player.id] = playerByApplyingNetworkState(player, preservingPoseFrom: updated[player.id])
        }
        players = updated
        phase = .inRound
        roundWinnerID = nil
        activeShots.removeAll()
        effects.removeAll()
        healthPickups.removeAll()
        lastHealthPickupSpawnAt = snapshot.startedAt - GameConstants.healthPickupSpawnInterval
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func handleFireRequest(_ request: FireRequest) {
        guard phase == .inRound,
              let shooter = players[request.shooterID],
              shooter.isAlive
        else {
            return
        }

        let now = Date.timeIntervalSinceReferenceDate
        guard let shooterTransform = trustedShotTransform(for: request.shooterID, now: now) else {
            return
        }

        let shot = Shot(
            id: request.shotID,
            shooterID: request.shooterID,
            origin: shooterTransform.position,
            direction: shooterTransform.forward,
            spawnTime: now
        )
        appendShotIfNeeded(shot)
        network.sendToAll(.game(.shotSpawned(shot)), reliably: true)

        guard let candidate = GameRules.nearestHit(for: shot, players: players, now: now) else { return }
        pendingHitShotIDs.insert(shot.id)
        let delay = TimeInterval(candidate.distance / shot.speed)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor in
                self?.confirmHit(shot: shot, candidate: candidate)
            }
        }
    }

    private func confirmHit(shot: Shot, candidate: HitCandidate) {
        guard pendingHitShotIDs.remove(shot.id) != nil,
              phase == .inRound
        else {
            return
        }

        let now = Date.timeIntervalSinceReferenceDate
        guard let result = GameRules.applyHit(
            players: players,
            shotID: shot.id,
            shooterID: shot.shooterID,
            targetID: candidate.targetID,
            hitPosition: candidate.position,
            now: now
        ) else {
            return
        }

        players = result.players
        applyHitEvent(result.event)
        network.sendToAll(.game(.hitConfirmed(result.event)), reliably: true)

        if let shooter = players[shot.shooterID], shooter.score >= GameConstants.winningScore {
            endRound(winnerID: shooter.id)
        } else {
            broadcastScoreboard(reliably: true)
        }
    }

    private func applyHitEvent(_ event: HitEvent) {
        activeShots.removeAll { $0.id == event.shotID }
        updatePlayer(event.targetID) { player in
            player.health = event.targetHealth
            player.status = event.isElimination ? .respawning : .alive
            player.respawnReadyAt = event.respawnReadyAt
        }
        updatePlayer(event.shooterID) { player in
            player.score = event.shooterScore
        }
        let targetColor = players[event.targetID]?.color ?? .cyan
        effects.append(contentsOf: makeHitParticles(at: event.position.simd, color: targetColor, startTime: event.timestamp))
        if event.targetID == localPlayerID {
            triggerLocalHitFeedback()
        }
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func applyObstacleHitEvent(_ event: ObstacleHitEvent) {
        activeShots.removeAll { $0.id == event.shotID }
        effects.append(contentsOf: makeObstacleHitParticles(
            at: event.position.simd,
            color: event.color,
            startTime: event.timestamp
        ))
    }

    private func endRound(winnerID: UUID) {
        phase = .roundEnded
        roundWinnerID = winnerID
        healthPickups.removeAll()
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
        let roundEnded = RoundEnded(winnerID: winnerID, endedAt: Date.timeIntervalSinceReferenceDate, players: sortedPlayers)
        network.sendToAll(.game(.roundEnded(roundEnded)), reliably: true)
        broadcastHealthPickups(reliably: true)
    }

    private func applyRoundEnded(_ roundEnded: RoundEnded) {
        rememberHostTransform(from: roundEnded.players)
        var updated = players
        for player in roundEnded.players {
            updated[player.id] = playerByApplyingNetworkState(player, preservingPoseFrom: updated[player.id])
        }
        players = updated
        phase = .roundEnded
        roundWinnerID = roundEnded.winnerID
        healthPickups.removeAll()
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func mergeScoreboard(_ snapshot: ScoreboardSnapshot) {
        rememberHostTransform(from: snapshot.players)
        var updated = players
        for player in snapshot.players {
            updated[player.id] = playerByApplyingNetworkState(player, preservingPoseFrom: updated[player.id])
        }
        players = updated
        phase = snapshot.phase
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func broadcastScoreboard(reliably: Bool) {
        let snapshot = ScoreboardSnapshot(phase: phase, players: sortedPlayers)
        network.sendToAll(.game(.scoreboard(snapshot)), reliably: reliably)
    }

    private func broadcastHealthPickups(reliably: Bool) {
        network.sendToAll(.game(.healthPickups(healthPickups)), reliably: reliably)
    }

    private func tick() {
        let now = Date.timeIntervalSinceReferenceDate
        activeShots.removeAll { now - $0.spawnTime > $0.lifetime + 0.25 }
        effects.removeAll { now - $0.startTime > $0.lifetime }
        markStalePeerPoses(now: now)
        updateShootStatus(now: now)

        guard isHost, phase == .inRound else { return }
        let updated = GameRules.updateRespawns(players: players, now: now)
        if updated != players {
            players = updated
            broadcastScoreboard(reliably: true)
            updateShootStatus(now: now)
        }

        var pickupsChanged = false
        if healthPickups.count < GameConstants.maxHealthPickups,
           now - lastHealthPickupSpawnAt >= GameConstants.healthPickupSpawnInterval,
           spawnHealthPickup(now: now) {
            pickupsChanged = true
        }

        if collectHealthPickups(now: now) {
            pickupsChanged = true
            broadcastScoreboard(reliably: true)
        }

        if pickupsChanged {
            broadcastHealthPickups(reliably: true)
        }
    }

    private func markStalePeerPoses(now: TimeInterval) {
        for id in players.keys where id != localPlayerID {
            guard let transform = players[id]?.lastTransform,
                  now - transform.timestamp > GameConstants.stalePoseInterval,
                  players[id]?.trackingStatus != .stale
            else {
                continue
            }
            updatePlayer(id) { player in
                player.trackingStatus = .stale
            }
        }
    }

    private func updateShootStatus(now: TimeInterval) {
        let nextStatus: ShootStatus
        if phase != .inRound {
            nextStatus = .notInRound
        } else if !localPlayer.isAlive {
            nextStatus = .respawning
        } else if localPlayer.lastTransform == nil {
            nextStatus = .tracking
        } else if now - lastShotAt < GameConstants.shotCooldown {
            nextStatus = .cooldown
        } else {
            nextStatus = .ready
        }

        if shootStatus != nextStatus {
            shootStatus = nextStatus
        }
    }

    private func spawnHealthPickup(now: TimeInterval) -> Bool {
        guard let origin = localPlayer.lastTransform?.position else { return false }

        let angle = Float.random(in: 0..<(Float.pi * 2))
        let distance = Float.random(in: 0.85...2.25)
        let position = origin + SIMD3<Float>(
            cos(angle) * distance,
            Float.random(in: -0.15...0.25),
            sin(angle) * distance
        )

        healthPickups.append(HealthPickup(position: position, spawnTime: now))
        lastHealthPickupSpawnAt = now
        return true
    }

    private func collectHealthPickups(now: TimeInterval) -> Bool {
        var didCollect = false
        for player in sortedPlayers where !healthPickups.isEmpty {
            guard let pickup = GameRules.nearestHealthPickup(for: player, pickups: healthPickups, now: now),
                  let result = GameRules.applyHealthPickup(
                    players: players,
                    pickups: healthPickups,
                    playerID: player.id,
                    pickupID: pickup.id
                  )
            else {
                continue
            }

            players = result.players
            healthPickups = result.pickups
            didCollect = true
        }
        return didCollect
    }

    private func triggerLocalHitFeedback() {
        hitFeedbackTrigger &+= 1

        let impact = UIImpactFeedbackGenerator(style: .heavy)
        impact.prepare()
        impact.impactOccurred(intensity: 0.75)

        let notification = UINotificationFeedbackGenerator()
        notification.notificationOccurred(.warning)
    }

    private func makeHitParticles(at position: SIMD3<Float>, color: PlayerPalette, startTime: TimeInterval) -> [HitEffect] {
        (0..<GameConstants.hitParticleCount).map { _ in
            let angle = Float.random(in: 0..<(Float.pi * 2))
            let horizontalSpeed = Float.random(in: 0.35...1.05)
            let upwardSpeed = Float.random(in: 0.55...1.25)
            let velocity = SIMD3<Float>(
                cos(angle) * horizontalSpeed,
                upwardSpeed,
                sin(angle) * horizontalSpeed
            )

            return HitEffect(
                id: UUID(),
                origin: CodableVector3(position),
                velocity: CodableVector3(velocity),
                color: color,
                radius: Float.random(in: 0.025...0.055),
                lifetime: TimeInterval.random(in: 0.3...1.0),
                startTime: startTime
            )
        }
    }

    private func makeObstacleHitParticles(at position: SIMD3<Float>, color: PlayerPalette, startTime: TimeInterval) -> [HitEffect] {
        (0..<GameConstants.obstacleHitParticleCount).map { _ in
            let angle = Float.random(in: 0..<(Float.pi * 2))
            let horizontalSpeed = Float.random(in: 0.18...0.55)
            let upwardSpeed = Float.random(in: 0.25...0.65)
            let velocity = SIMD3<Float>(
                cos(angle) * horizontalSpeed,
                upwardSpeed,
                sin(angle) * horizontalSpeed
            )

            return HitEffect(
                id: UUID(),
                origin: CodableVector3(position),
                velocity: CodableVector3(velocity),
                color: color,
                radius: Float.random(in: 0.016...0.032),
                lifetime: TimeInterval.random(in: 0.22...0.48),
                startTime: startTime
            )
        }
    }

    private func appendShotIfNeeded(_ shot: Shot) {
        guard !activeShots.contains(where: { $0.id == shot.id }) else { return }
        activeShots.append(shot)
    }

    private func mergePlayer(_ player: PlayerState) {
        let existing = players[player.id]
        if let transform = player.lastTransform {
            networkPlayerTransforms[player.id] = transform
        }
        let didChangeARSession = player.id != localPlayerID &&
            player.arSessionID != nil &&
            player.arSessionID != existing?.arSessionID

        if didChangeARSession {
            participantPoseTimes[player.id] = nil
        }

        let incoming = playerByDroppingRemotePose(player, existing: existing, resetPose: didChangeARSession)
        if var existing = players[incoming.id] {
            if didChangeARSession {
                existing.lastTransform = nil
                existing.trackingStatus = .unknown
            }
            players[incoming.id] = merged(existing: existing, incoming: incoming)
        } else if activePlayerCount < GameConstants.maxPlayers || incoming.id == localPlayerID {
            players[incoming.id] = incoming
        }

        if incoming.id != localPlayerID, let arSessionID = incoming.arSessionID {
            applyCachedParticipantTransform(for: incoming.id, arSessionID: arSessionID)
        }
    }

    private func merged(existing: PlayerState, incoming: PlayerState) -> PlayerState {
        if incoming.id == localPlayerID {
            return existing
        }

        var merged = existing
        merged.displayName = incoming.displayName
        merged.color = incoming.color
        merged.arSessionID = incoming.arSessionID ?? existing.arSessionID
        merged.lastTransform = existing.lastTransform
        merged.trackingStatus = existing.trackingStatus

        if phase == .lobby {
            merged.status = incoming.status
            merged.isReady = incoming.isReady
        }

        return merged
    }

    private func playerByDroppingRemotePose(
        _ incoming: PlayerState,
        existing: PlayerState?,
        resetPose: Bool
    ) -> PlayerState {
        guard incoming.id != localPlayerID else { return incoming }

        var player = incoming
        if !resetPose, participantPoseTimes[incoming.id] != nil {
            player.lastTransform = existing?.lastTransform
            player.trackingStatus = existing?.trackingStatus ?? .unknown
        } else {
            player.lastTransform = nil
            player.trackingStatus = .unknown
        }
        return player
    }

    private func playerByApplyingNetworkState(_ incoming: PlayerState, preservingPoseFrom existing: PlayerState?) -> PlayerState {
        var player = incoming
        player.arSessionID = incoming.arSessionID ?? existing?.arSessionID
        player.lastTransform = existing?.lastTransform
        player.trackingStatus = existing?.trackingStatus ?? .unknown
        return player
    }

    private func applyCachedParticipantTransform(for playerID: UUID, arSessionID: UUID) {
        guard let snapshot = participantTransformsByARSessionID[arSessionID] else { return }
        applyParticipantTransform(snapshot, to: playerID)
    }

    private func applyParticipantTransform(_ snapshot: TransformSnapshot, to playerID: UUID) {
        participantPoseTimes[playerID] = snapshot.timestamp
        updatePlayer(playerID) { player in
            player.lastTransform = snapshot
            player.trackingStatus = .colocalized
        }
    }

    private func rememberHostTransform(from snapshotPlayers: [PlayerState]) {
        let activeIDs = snapshotPlayers
            .filter { $0.status != .disconnected }
            .map(\.id)
        guard let snapshotHostID = HostElection.hostID(from: activeIDs),
              let transform = snapshotPlayers.first(where: { $0.id == snapshotHostID })?.lastTransform
        else {
            return
        }
        networkPlayerTransforms[snapshotHostID] = transform
    }

    private func hostWorldToLocalTransform(now: TimeInterval) -> simd_float4x4? {
        guard let hostID else { return nil }

        if hostID == localPlayerID {
            return matrix_identity_float4x4
        }

        guard let hostWorldTransform = networkPlayerTransforms[hostID],
              let localHostTransform = players[hostID]?.lastTransform,
              players[hostID]?.trackingStatus == .colocalized,
              now - localHostTransform.timestamp <= GameConstants.stalePoseInterval
        else {
            return nil
        }

        return localHostTransform.matrix * simd_inverse(hostWorldTransform.matrix)
    }

    private func trustedShotTransform(for shooterID: UUID, now: TimeInterval) -> TransformSnapshot? {
        guard let shooter = players[shooterID],
              let transform = shooter.lastTransform
        else {
            return nil
        }

        if shooterID == localPlayerID {
            return transform
        }

        guard shooter.trackingStatus == .colocalized,
              now - transform.timestamp <= GameConstants.stalePoseInterval
        else {
            return nil
        }
        return transform
    }

    private var activePlayerCount: Int {
        players.values.filter { $0.status != .disconnected }.count
    }

    private func updatePlayer(_ id: UUID, mutate: (inout PlayerState) -> Void) {
        guard var player = players[id] else { return }
        mutate(&player)
        players[id] = player
    }

    private static func loadOrCreateIdentity() -> UUID {
        let key = "LocalPlayerID"
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: key), let id = UUID(uuidString: stored) {
            return id
        }

        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }

    private static let displayNameKey = "LocalPlayerDisplayName"

    private static func loadDisplayName() -> String? {
        guard let name = UserDefaults.standard.string(forKey: displayNameKey) else { return nil }
        return sanitizedDisplayName(name)
    }

    private static func sanitizedDisplayName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = "Player"
        return String((trimmed.isEmpty ? fallback : trimmed).prefix(20))
    }
}
