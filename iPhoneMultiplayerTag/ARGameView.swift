import ARKit
import Combine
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
        context.coordinator.updateSceneState(
            in: arView,
            players: store.sortedPlayers,
            shots: store.activeShots,
            effects: store.effects,
            pickups: store.healthPickups,
            localPlayerID: store.localPlayerID
        )
    }

    final class Coordinator: NSObject, ARSessionDelegate {
        private weak var store: GameStore?
        private weak var arView: ARView?
        private var rootAnchor: AnchorEntity?
        private var shotEntities: [UUID: ModelEntity] = [:]
        private var visualShots: [UUID: VisualShot] = [:]
        private var peerEntities: [UUID: Entity] = [:]
        private var peerTrackerStyleKeys: [UUID: String] = [:]
        private var peerSmoothedPositions: [UUID: SIMD3<Float>] = [:]
        private var effectEntities: [UUID: ModelEntity] = [:]
        private var pickupEntities: [UUID: ModelEntity] = [:]
        private var skullTexture: TextureResource?
        private var sceneUpdateSubscription: (any Cancellable)?
        private var latestPlayers: [PlayerState] = []
        private var latestShots: [Shot] = []
        private var latestEffects: [HitEffect] = []
        private var latestPickups: [HealthPickup] = []
        private var latestLocalPlayerID: UUID?
        private var obstacleHitShotIDs = Set<UUID>()

        private struct VisualShot {
            var origin: SIMD3<Float>
            var direction: SIMD3<Float>
            var speed: Float
            var maxRange: Float
            var spawnTime: TimeInterval

            func position(at time: TimeInterval) -> SIMD3<Float> {
                let age = max(0, Float(time - spawnTime))
                let travel = min(maxRange, age * speed)
                return origin + direction * travel
            }
        }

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
            configureOcclusion(on: arView, configuration: configuration)
            arView.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
            sceneUpdateSubscription = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self, weak arView] _ in
                guard let arView else { return }
                Task { @MainActor in
                    self?.renderScene(in: arView)
                }
            }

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

        private func configureOcclusion(on arView: ARView, configuration: ARWorldTrackingConfiguration) {
            arView.environment.sceneUnderstanding.options.insert(.occlusion)
            arView.environment.sceneUnderstanding.options.insert(.collision)

            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                configuration.sceneReconstruction = .meshWithClassification
            } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                configuration.sceneReconstruction = .mesh
            }

            if ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentationWithDepth) {
                configuration.frameSemantics.insert(.personSegmentationWithDepth)
            }
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
                configuration.frameSemantics.insert(.smoothedSceneDepth)
            } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                configuration.frameSemantics.insert(.sceneDepth)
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

        @MainActor
        func updateSceneState(
            in arView: ARView,
            players: [PlayerState],
            shots: [Shot],
            effects: [HitEffect],
            pickups: [HealthPickup],
            localPlayerID: UUID
        ) {
            latestPlayers = players
            latestShots = shots
            latestEffects = effects
            latestPickups = pickups
            latestLocalPlayerID = localPlayerID
            renderScene(in: arView)
        }

        @MainActor
        private func renderScene(in arView: ARView) {
            guard let localPlayerID = latestLocalPlayerID else { return }
            let root = ensureRootAnchor(in: arView)
            let now = Date.timeIntervalSinceReferenceDate
            let playersByID = Dictionary(uniqueKeysWithValues: latestPlayers.map { ($0.id, $0) })

            syncShots(latestShots, playersByID: playersByID, now: now, root: root, arView: arView)
            syncPeers(
                latestPlayers,
                localPlayerID: localPlayerID,
                cameraPosition: arView.cameraTransform.translation,
                root: root
            )
            syncEffects(latestEffects, now: now, root: root)
            syncPickups(latestPickups, now: now, root: root)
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

        @MainActor
        private func syncShots(
            _ shots: [Shot],
            playersByID: [UUID: PlayerState],
            now: TimeInterval,
            root: AnchorEntity,
            arView: ARView
        ) {
            let liveIDs = Set(shots.map(\.id))
            removeMissingEntities(from: &shotEntities, liveIDs: liveIDs)
            visualShots = visualShots.filter { liveIDs.contains($0.key) }
            obstacleHitShotIDs = obstacleHitShotIDs.filter { liveIDs.contains($0) }

            for shot in shots {
                guard let visualShot = visualShots[shot.id] ?? makeVisualShot(for: shot, playersByID: playersByID, now: now) else {
                    continue
                }
                visualShots[shot.id] = visualShot

                let entity = shotEntities[shot.id] ?? makeSphereEntity(
                    radius: shot.radius,
                    color: playersByID[shot.shooterID]?.color ?? .cyan,
                    alpha: 1.0
                )
                if shotEntities[shot.id] == nil {
                    shotEntities[shot.id] = entity
                    root.addChild(entity)
                }

                let position = visualShot.position(at: now)
                if store?.isHost == true,
                   !obstacleHitShotIDs.contains(shot.id),
                   let hitPosition = obstacleHitPosition(for: shot, currentPosition: position, in: arView) {
                    obstacleHitShotIDs.insert(shot.id)
                    store?.registerObstacleHit(shotID: shot.id, position: hitPosition)
                    entity.removeFromParent()
                    shotEntities[shot.id] = nil
                    continue
                }

                entity.position = position
            }
        }

        private func makeVisualShot(for shot: Shot, playersByID: [UUID: PlayerState], now: TimeInterval) -> VisualShot? {
            if let shooter = playersByID[shot.shooterID],
               let transform = shooter.lastTransform,
               shooter.trackingStatus != .unknown,
               shooter.trackingStatus != .stale {
                let visualSpawnTime = shot.shooterID == latestLocalPlayerID ? shot.spawnTime : now
                return VisualShot(
                    origin: transform.position,
                    direction: transform.forward,
                    speed: shot.speed,
                    maxRange: shot.maxRange,
                    spawnTime: visualSpawnTime
                )
            }

            guard shot.shooterID == latestLocalPlayerID else { return nil }
            return VisualShot(
                origin: shot.origin.simd,
                direction: shot.direction.simd,
                speed: shot.speed,
                maxRange: shot.maxRange,
                spawnTime: shot.spawnTime
            )
        }

        private func obstacleHitPosition(for shot: Shot, currentPosition: SIMD3<Float>, in arView: ARView) -> SIMD3<Float>? {
            let origin = shot.origin.simd
            let direction = simd_normalize(shot.direction.simd)
            let traveledDistance = simd_length(currentPosition - origin)
            guard traveledDistance > 0.2 else { return nil }

            let query = ARRaycastQuery(
                origin: origin,
                direction: direction,
                allowing: .estimatedPlane,
                alignment: .any
            )
            let maxHitDistance = min(traveledDistance + shot.radius, shot.maxRange)

            return arView.session.raycast(query)
                .compactMap { result -> (position: SIMD3<Float>, distance: Float)? in
                    let column = result.worldTransform.columns.3
                    let position = SIMD3<Float>(column.x, column.y, column.z)
                    let offset = position - origin
                    let distance = simd_dot(offset, direction)
                    let lateralDistance = simd_length(offset - direction * distance)

                    guard distance > 0.2,
                          distance <= maxHitDistance,
                          lateralDistance < 0.14
                    else {
                        return nil
                    }
                    return (position, distance)
                }
                .min { $0.distance < $1.distance }?
                .position
        }

        private func syncPeers(
            _ players: [PlayerState],
            localPlayerID: UUID,
            cameraPosition: SIMD3<Float>,
            root: AnchorEntity
        ) {
            let remotePlayers = players.filter {
                $0.id != localPlayerID &&
                    $0.status != .disconnected &&
                    $0.lastTransform != nil &&
                    $0.trackingStatus != .unknown
            }
            let liveIDs = Set(remotePlayers.map(\.id))
            removeMissingEntities(from: &peerEntities, liveIDs: liveIDs)
            peerTrackerStyleKeys = peerTrackerStyleKeys.filter { liveIDs.contains($0.key) }
            peerSmoothedPositions = peerSmoothedPositions.filter { liveIDs.contains($0.key) }

            for player in remotePlayers {
                guard let transform = player.lastTransform else { continue }
                let entity = peerEntities[player.id] ?? Entity()
                if peerEntities[player.id] == nil {
                    peerEntities[player.id] = entity
                    root.addChild(entity)
                }
                configureTrackerEntity(entity, for: player)

                let targetPosition = transform.position
                let currentPosition = peerSmoothedPositions[player.id] ?? targetPosition
                let distance = simd_distance(currentPosition, targetPosition)
                let smoothedPosition = distance > 1.5 ? targetPosition : currentPosition + (targetPosition - currentPosition) * 0.18
                peerSmoothedPositions[player.id] = smoothedPosition

                entity.position = smoothedPosition
                faceCameraUpright(entity, from: smoothedPosition, cameraPosition: cameraPosition)
                entity.isEnabled = true
                entity.scale = player.isAlive ? SIMD3<Float>(repeating: 1) : SIMD3<Float>(repeating: 0.85)
            }
        }

        private func faceCameraUpright(_ entity: Entity, from position: SIMD3<Float>, cameraPosition: SIMD3<Float>) {
            let levelCameraPosition = SIMD3<Float>(cameraPosition.x, position.y, cameraPosition.z)
            guard simd_distance(levelCameraPosition, position) > 0.001 else { return }
            entity.look(at: levelCameraPosition, from: position, relativeTo: nil)
        }

        @MainActor
        private func syncEffects(_ effects: [HitEffect], now: TimeInterval, root: AnchorEntity) {
            let visibleEffects = effects.compactMap { effect -> (effect: HitEffect, position: SIMD3<Float>)? in
                guard let position = store?.hostWorldPosition(effect.position(at: now), now: now) else { return nil }
                return (effect, position)
            }
            let liveIDs = Set(visibleEffects.map(\.effect.id))
            removeMissingEntities(from: &effectEntities, liveIDs: liveIDs)

            for visibleEffect in visibleEffects {
                let effect = visibleEffect.effect
                let entity = effectEntities[effect.id] ?? makeSphereEntity(
                    radius: effect.radius,
                    color: effect.color,
                    alpha: 0.9
                )
                if effectEntities[effect.id] == nil {
                    effectEntities[effect.id] = entity
                    root.addChild(entity)
                }
                entity.position = visibleEffect.position
                entity.scale = SIMD3<Float>(repeating: effect.scale(at: now))
            }
        }

        @MainActor
        private func syncPickups(_ pickups: [HealthPickup], now: TimeInterval, root: AnchorEntity) {
            let visiblePickups = pickups.compactMap { pickup -> (pickup: HealthPickup, position: SIMD3<Float>)? in
                guard let position = store?.hostWorldPosition(pickup.displayPosition(at: now), now: now) else { return nil }
                return (pickup, position)
            }
            let liveIDs = Set(visiblePickups.map(\.pickup.id))
            removeMissingEntities(from: &pickupEntities, liveIDs: liveIDs)

            for visiblePickup in visiblePickups {
                let pickup = visiblePickup.pickup
                let entity = pickupEntities[pickup.id] ?? makeDiamondEntity()
                if pickupEntities[pickup.id] == nil {
                    pickupEntities[pickup.id] = entity
                    root.addChild(entity)
                }

                entity.position = visiblePickup.position
                let spin = simd_quatf(angle: Float(now - pickup.spawnTime) * 1.8, axis: SIMD3<Float>(0, 1, 0))
                let tilt = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(1, 0, 0)) *
                    simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 0, 1))
                entity.orientation = spin * tilt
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

        private func removeMissingEntities(from entities: inout [UUID: Entity], liveIDs: Set<UUID>) {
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

        private func makeDiamondEntity() -> ModelEntity {
            var material = SimpleMaterial(color: .red.withAlphaComponent(0.92), isMetallic: false)
            material.roughness = .float(0.25)
            return ModelEntity(
                mesh: .generateBox(size: GameConstants.healthPickupVisualSize, cornerRadius: 0.01),
                materials: [material]
            )
        }

        private func configureTrackerEntity(_ entity: Entity, for player: PlayerState) {
            let styleKey = "\(player.isAlive)-\(player.color.rawValue)-\(player.trackingStatus.rawValue)"
            guard peerTrackerStyleKeys[player.id] != styleKey || entity.children.isEmpty else { return }

            entity.children.removeAll()
            if player.isAlive {
                addShieldTarget(to: entity, color: player.color, alpha: alpha(for: player))
            } else {
                addSkullTarget(to: entity)
            }
            peerTrackerStyleKeys[player.id] = styleKey
        }

        private func addShieldTarget(to entity: Entity, color: PlayerPalette, alpha: CGFloat) {
            let layers: [(UIColor, Float, Float)] = [
                (.systemRed, 0.21, 0.000),
                (.white, 0.165, 0.004),
                (.systemRed, 0.120, 0.008),
                (color.uiColor, 0.070, 0.012)
            ]

            for layer in layers {
                let child = ModelEntity(
                    mesh: makeDoubleSidedDiskMesh(radius: layer.1),
                    materials: [SimpleMaterial(color: layer.0.withAlphaComponent(alpha), isMetallic: false)]
                )
                child.position = SIMD3<Float>(0, 0, -layer.2)
                entity.addChild(child)
            }

            let centerDot = ModelEntity(
                mesh: .generateSphere(radius: 0.026),
                materials: [SimpleMaterial(color: UIColor.white.withAlphaComponent(alpha), isMetallic: false)]
            )
            centerDot.position = SIMD3<Float>(0, 0, -0.020)
            entity.addChild(centerDot)
        }

        private func addSkullTarget(to entity: Entity) {
            let skull = ModelEntity(
                mesh: makeDoubleSidedQuadMesh(width: 0.34, height: 0.34),
                materials: [skullMaterial()]
            )
            entity.addChild(skull)
        }

        private func makeDoubleSidedDiskMesh(radius: Float, segments: Int = 48) -> MeshResource {
            var positions = [SIMD3<Float>(0, 0, 0)]
            var indices: [UInt32] = []

            for index in 0..<segments {
                let angle = Float(index) / Float(segments) * 2 * Float.pi
                positions.append(SIMD3<Float>(cos(angle) * radius, sin(angle) * radius, 0))
            }

            for index in 1...segments {
                let next = index == segments ? 1 : index + 1
                indices.append(contentsOf: [0, UInt32(index), UInt32(next)])
                indices.append(contentsOf: [0, UInt32(next), UInt32(index)])
            }

            var descriptor = MeshDescriptor(name: "double-sided-disk")
            descriptor.positions = MeshBuffers.Positions(positions)
            descriptor.primitives = .triangles(indices)
            return (try? MeshResource.generate(from: [descriptor])) ?? .generateSphere(radius: radius)
        }

        private func makeDoubleSidedQuadMesh(width: Float, height: Float) -> MeshResource {
            let halfWidth = width / 2
            let halfHeight = height / 2
            var descriptor = MeshDescriptor(name: "double-sided-quad")
            descriptor.positions = MeshBuffers.Positions([
                SIMD3<Float>(-halfWidth, -halfHeight, 0),
                SIMD3<Float>(halfWidth, -halfHeight, 0),
                SIMD3<Float>(halfWidth, halfHeight, 0),
                SIMD3<Float>(-halfWidth, halfHeight, 0)
            ])
            descriptor.textureCoordinates = MeshBuffers.TextureCoordinates([
                SIMD2<Float>(0, 0),
                SIMD2<Float>(1, 0),
                SIMD2<Float>(1, 1),
                SIMD2<Float>(0, 1)
            ])
            descriptor.primitives = .triangles([0, 1, 2, 0, 2, 3, 0, 2, 1, 0, 3, 2])
            return (try? MeshResource.generate(from: [descriptor])) ?? .generateBox(width: width, height: height, depth: 0.01)
        }

        private func skullMaterial() -> any RealityKit.Material {
            guard let texture = skullTextureResource() else {
                return SimpleMaterial(color: UIColor.white.withAlphaComponent(0.95), isMetallic: false)
            }

            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.blending = .transparent(opacity: .init(floatLiteral: 1.0))
            return material
        }

        private func skullTextureResource() -> TextureResource? {
            if let skullTexture {
                return skullTexture
            }

            let url = Bundle.main.url(forResource: "skull", withExtension: "png", subdirectory: "Resources") ??
                Bundle.main.url(forResource: "skull", withExtension: "png")
            guard let url,
                  let image = UIImage(contentsOfFile: url.path),
                  let cgImage = image.cgImage,
                  let texture = try? TextureResource.generate(from: cgImage, options: .init(semantic: .color))
            else {
                return nil
            }

            skullTexture = texture
            return texture
        }

        private func alpha(for player: PlayerState) -> CGFloat {
            if !player.isAlive {
                return 0.95
            }
            return player.trackingStatus == .stale ? 0.62 : 0.95
        }
    }
}
