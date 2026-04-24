import ARKit
import RealityKit
import SwiftUI
import UIKit

struct ARGameView: UIViewRepresentable {
    @ObservedObject var store: GameStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero)
        arView.automaticallyConfigureSession = false
        context.coordinator.attach(to: arView)
        return arView
    }

    func updateUIView(_ arView: ARView, context: Context) {
        context.coordinator.syncScene(
            in: arView,
            players: store.sortedPlayers,
            shots: store.activeShots,
            effects: store.effects,
            localPlayerID: store.localPlayerID
        )
    }

    final class Coordinator: NSObject, ARSessionDelegate {
        private weak var store: GameStore?
        private weak var arView: ARView?
        private var rootAnchor: AnchorEntity?
        private var shotEntities: [UUID: ModelEntity] = [:]
        private var peerEntities: [UUID: ModelEntity] = [:]
        private var peerSmoothedPositions: [UUID: SIMD3<Float>] = [:]
        private var effectEntities: [UUID: ModelEntity] = [:]

        init(store: GameStore) {
            self.store = store
            super.init()
        }

        @MainActor
        func attach(to arView: ARView) {
            self.arView = arView
            arView.session.delegate = self
            let configuration = ARWorldTrackingConfiguration()
            configuration.isCollaborationEnabled = true
            configuration.environmentTexturing = .automatic
            arView.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])

            DispatchQueue.main.async { [weak self, weak arView] in
                guard let arView else { return }
                self?.store?.publishLocalARSession(identifier: arView.session.identifier)
                self?.store?.setCollaborationReceiver { [weak arView] data in
                    guard let collaborationData = try? NSKeyedUnarchiver.unarchivedObject(
                        ofClass: ARSession.CollaborationData.self,
                        from: data
                    ) else {
                        return
                    }
                    arView?.session.update(with: collaborationData)
                }
            }
        }

        func session(_ session: ARSession, didOutputCollaborationData data: ARSession.CollaborationData) {
            Task { @MainActor [weak self] in
                self?.store?.sendCollaborationData(data)
            }
        }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            let status = trackingStatus(for: frame)
            Task { @MainActor [weak self] in
                self?.store?.publishLocalARSession(identifier: session.identifier)
                self?.store?.updateLocalCameraTransform(
                    frame.camera.transform,
                    trackingStatus: status,
                    timestamp: Date.timeIntervalSinceReferenceDate
                )
            }
        }

        func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
            updateParticipantAnchors(anchors)
        }

        func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
            updateParticipantAnchors(anchors)
        }

        private func updateParticipantAnchors(_ anchors: [ARAnchor]) {
            let now = Date.timeIntervalSinceReferenceDate
            for case let participant as ARParticipantAnchor in anchors {
                guard let sessionID = participant.sessionIdentifier else { continue }
                Task { @MainActor [weak self] in
                    self?.store?.updateParticipantTransform(
                        arSessionID: sessionID,
                        matrix: participant.transform,
                        timestamp: now
                    )
                }
            }
        }

        private func trackingStatus(for frame: ARFrame) -> TrackingStatus {
            switch frame.worldMappingStatus {
            case .mapped, .extending:
                return .colocalized
            case .limited:
                return .localizing
            case .notAvailable:
                return .unknown
            @unknown default:
                return .unknown
            }
        }

        func syncScene(
            in arView: ARView,
            players: [PlayerState],
            shots: [Shot],
            effects: [HitEffect],
            localPlayerID: UUID
        ) {
            let root = ensureRootAnchor(in: arView)
            let now = Date.timeIntervalSinceReferenceDate
            let playersByID = Dictionary(uniqueKeysWithValues: players.map { ($0.id, $0) })

            syncShots(shots, playersByID: playersByID, now: now, root: root)
            syncPeers(players, localPlayerID: localPlayerID, root: root)
            syncEffects(effects, now: now, root: root)
        }

        private func ensureRootAnchor(in arView: ARView) -> AnchorEntity {
            if let rootAnchor {
                return rootAnchor
            }

            let root = AnchorEntity(world: SIMD3<Float>(repeating: 0))
            arView.scene.addAnchor(root)
            rootAnchor = root
            return root
        }

        private func syncShots(_ shots: [Shot], playersByID: [UUID: PlayerState], now: TimeInterval, root: AnchorEntity) {
            let liveIDs = Set(shots.map(\.id))
            removeMissingEntities(from: &shotEntities, liveIDs: liveIDs)

            for shot in shots {
                let entity = shotEntities[shot.id] ?? makeSphereEntity(
                    radius: shot.radius,
                    color: playersByID[shot.shooterID]?.color ?? .cyan,
                    alpha: 1.0
                )
                if shotEntities[shot.id] == nil {
                    shotEntities[shot.id] = entity
                    root.addChild(entity)
                }
                entity.position = shot.position(at: now)
            }
        }

        private func syncPeers(_ players: [PlayerState], localPlayerID: UUID, root: AnchorEntity) {
            let remotePlayers = players.filter { $0.id != localPlayerID && $0.status != .disconnected }
            let liveIDs = Set(remotePlayers.map(\.id))
            removeMissingEntities(from: &peerEntities, liveIDs: liveIDs)
            peerSmoothedPositions = peerSmoothedPositions.filter { liveIDs.contains($0.key) }

            for player in remotePlayers {
                guard let transform = player.lastTransform else { continue }
                let entity = peerEntities[player.id] ?? makeSphereEntity(
                    radius: 0.16,
                    color: player.color,
                    alpha: player.isAlive ? 0.85 : 0.35
                )
                if peerEntities[player.id] == nil {
                    peerEntities[player.id] = entity
                    root.addChild(entity)
                }

                let targetPosition = transform.position
                let currentPosition = peerSmoothedPositions[player.id] ?? targetPosition
                let distance = simd_distance(currentPosition, targetPosition)
                let smoothedPosition = distance > 1.5 ? targetPosition : currentPosition + (targetPosition - currentPosition) * 0.18
                peerSmoothedPositions[player.id] = smoothedPosition

                entity.position = smoothedPosition
                entity.isEnabled = true
                entity.scale = player.isAlive ? SIMD3<Float>(repeating: 1) : SIMD3<Float>(repeating: 0.65)
                updateSphereMaterial(entity, color: player.color, alpha: alpha(for: player))
            }
        }

        private func syncEffects(_ effects: [HitEffect], now: TimeInterval, root: AnchorEntity) {
            let liveIDs = Set(effects.map(\.id))
            removeMissingEntities(from: &effectEntities, liveIDs: liveIDs)

            for effect in effects {
                let entity = effectEntities[effect.id] ?? makeSphereEntity(
                    radius: effect.radius,
                    color: effect.color,
                    alpha: 0.9
                )
                if effectEntities[effect.id] == nil {
                    effectEntities[effect.id] = entity
                    root.addChild(entity)
                }
                entity.position = effect.position(at: now)
                entity.scale = SIMD3<Float>(repeating: effect.scale(at: now))
            }
        }

        private func removeMissingEntities(from entities: inout [UUID: ModelEntity], liveIDs: Set<UUID>) {
            let staleIDs = entities.keys.filter { !liveIDs.contains($0) }
            for id in staleIDs {
                guard let entity = entities[id] else { continue }
                entity.removeFromParent()
                entities[id] = nil
            }
        }

        private func makeSphereEntity(radius: Float, color: PlayerPalette, alpha: CGFloat) -> ModelEntity {
            let material = SimpleMaterial(color: color.uiColor.withAlphaComponent(alpha), isMetallic: false)
            return ModelEntity(mesh: .generateSphere(radius: radius), materials: [material])
        }

        private func updateSphereMaterial(_ entity: ModelEntity, color: PlayerPalette, alpha: CGFloat) {
            entity.model?.materials = [SimpleMaterial(color: color.uiColor.withAlphaComponent(alpha), isMetallic: false)]
        }

        private func alpha(for player: PlayerState) -> CGFloat {
            if !player.isAlive {
                return 0.32
            }
            return player.trackingStatus == .stale ? 0.42 : 0.82
        }
    }
}
