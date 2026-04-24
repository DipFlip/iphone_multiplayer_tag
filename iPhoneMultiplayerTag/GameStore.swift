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
    @Published private(set) var statusText = "Looking for players"
    @Published private(set) var connectedPeerCount = 0
    @Published private(set) var roundWinnerID: UUID?
    @Published private(set) var shootStatus: ShootStatus = .notInRound

    let localPlayerID: UUID

    private let network: MultipeerGameSession
    private var peerToPlayerID: [MCPeerID: UUID] = [:]
    private var participantPoseTimes: [UUID: TimeInterval] = [:]
    private var localARSessionID: UUID?
    private var hasStartedNetworking = false
    private var timer: Timer?
    private var lastPoseBroadcastAt: TimeInterval = 0
    private var lastShotAt: TimeInterval = 0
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
        updatePlayer(localPlayerID) { player in
            player.lastTransform = TransformSnapshot(matrix: matrix, timestamp: timestamp)
            player.trackingStatus = trackingStatus
        }
        updateShootStatus(now: timestamp)

        guard timestamp - lastPoseBroadcastAt >= GameConstants.poseBroadcastInterval else { return }
        lastPoseBroadcastAt = timestamp
        network.sendToAll(.game(.playerState(localPlayer)), reliably: false)
    }

    func updateParticipantTransform(arSessionID: UUID, matrix: simd_float4x4, timestamp: TimeInterval) {
        guard let playerID = players.values.first(where: { $0.arSessionID == arSessionID })?.id else { return }
        participantPoseTimes[playerID] = timestamp
        updatePlayer(playerID) { player in
            player.lastTransform = TransformSnapshot(matrix: matrix, timestamp: timestamp)
            player.trackingStatus = .colocalized
        }
    }

    func setReady(_ isReady: Bool) {
        guard phase != .inRound else { return }

        if phase == .roundEnded {
            phase = .lobby
            roundWinnerID = nil
            activeShots.removeAll()
            effects.removeAll()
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

        case let .playerState(player):
            guard player.id != localPlayerID else { return }
            mergePlayer(player)

        case let .scoreboard(snapshot):
            mergeScoreboard(snapshot)

        case let .roundEnded(roundEnded):
            applyRoundEnded(roundEnded)

        case .resyncRequest:
            guard isHost else { return }
            broadcastScoreboard(reliably: true)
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

        let roundPlayers = GameRules.resetForRound(players: players, now: Date.timeIntervalSinceReferenceDate, resetScores: true)
        players = roundPlayers
        phase = .inRound
        roundWinnerID = nil
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)

        let snapshot = RoundSnapshot(startedAt: Date.timeIntervalSinceReferenceDate, players: sortedPlayers)
        network.sendToAll(.game(.startRound(snapshot)), reliably: true)
    }

    private func applyRoundStart(_ snapshot: RoundSnapshot) {
        var updated = players
        for player in snapshot.players {
            updated[player.id] = player
        }
        players = updated
        phase = .inRound
        roundWinnerID = nil
        activeShots.removeAll()
        effects.removeAll()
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
        let shot = Shot(
            id: request.shotID,
            shooterID: request.shooterID,
            origin: request.origin.simd,
            direction: request.direction.simd,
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
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func endRound(winnerID: UUID) {
        phase = .roundEnded
        roundWinnerID = winnerID
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
        let roundEnded = RoundEnded(winnerID: winnerID, endedAt: Date.timeIntervalSinceReferenceDate, players: sortedPlayers)
        network.sendToAll(.game(.roundEnded(roundEnded)), reliably: true)
    }

    private func applyRoundEnded(_ roundEnded: RoundEnded) {
        var updated = players
        for player in roundEnded.players {
            updated[player.id] = player
        }
        players = updated
        phase = .roundEnded
        roundWinnerID = roundEnded.winnerID
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func mergeScoreboard(_ snapshot: ScoreboardSnapshot) {
        var updated = players
        for player in snapshot.players {
            updated[player.id] = player
        }
        players = updated
        phase = snapshot.phase
        updateShootStatus(now: Date.timeIntervalSinceReferenceDate)
    }

    private func broadcastScoreboard(reliably: Bool) {
        let snapshot = ScoreboardSnapshot(phase: phase, players: sortedPlayers)
        network.sendToAll(.game(.scoreboard(snapshot)), reliably: reliably)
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

    private func appendShotIfNeeded(_ shot: Shot) {
        guard !activeShots.contains(where: { $0.id == shot.id }) else { return }
        activeShots.append(shot)
    }

    private func mergePlayer(_ player: PlayerState) {
        if let existing = players[player.id] {
            players[player.id] = merged(existing: existing, incoming: player)
        } else if activePlayerCount < GameConstants.maxPlayers || player.id == localPlayerID {
            players[player.id] = player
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
        let hasRecentParticipantPose = participantPoseTimes[incoming.id].map {
            Date.timeIntervalSinceReferenceDate - $0 < GameConstants.stalePoseInterval
        } ?? false
        if !hasRecentParticipantPose {
            merged.lastTransform = incoming.lastTransform ?? existing.lastTransform
            merged.trackingStatus = incoming.trackingStatus
        }

        if phase == .lobby {
            merged.status = incoming.status
            merged.isReady = incoming.isReady
        }

        return merged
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
