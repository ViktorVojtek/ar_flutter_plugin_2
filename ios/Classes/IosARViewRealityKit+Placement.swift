import Foundation
import ARKit
import RealityKit

/// Marks an entity that hangs from the ceiling: its top is on the attachment
/// point and panning treats it as an object above eye level.
struct CeilingPlacementComponent: Component {}

/// Marks an entity that hangs on a wall: its front (+Z) faces the room.
/// Panning keeps it on the wall's plane and turning it pivots about the
/// middle of its back.
struct WallPlacementComponent: Component {
    /// The middle of the model's back, in the entity's own space.
    var back: SIMD3<Float>
    /// Whether a detected wall plane may still pull the model onto itself.
    /// A turn that leaves it off every plane clears this; a drag sets it.
    var followsPlanes = true
    /// Plane updates leave the model alone until its snap animation is over.
    var settlesAt: TimeInterval = 0
}

/// A wall model's bottom stays this far above a known floor.
private let wallFloorClearance: Float = 0.05

/// Walls farther than this are not offered: the model would be too small to judge.
private let farthestWall: Float = 6.0

/// A detected wall plane pulls a model onto itself from no farther than this
/// in front of or behind its back, and from this far past the plane's edges.
private let snapReach: Float = 0.4
private let snapMargin: Float = 0.3

/// A wall seen flatter than this (cosine to its normal) takes no model that waits for a wall.
private let settleFacing: Float = 0.35

/// How far a plane may turn a model: after a drag or a plane update, and
/// after the user turned it.
let wallSnapTurn: Float = 45 * .pi / 180
let wallSnapTurnAfterTurning: Float = 20 * .pi / 180

// MARK: - Floor, ceiling and wall placement
extension IosARViewRealityKit {

    /// The wall at the centre of the screen: the point on it and its level
    /// normal towards the camera. Nil while no wall is known there.
    func findWall() -> (position: SIMD3<Float>, normal: SIMD3<Float>)? {
        guard let frame = arView.session.currentFrame else { return nil }
        if case .notAvailable = frame.camera.trackingState { return nil }
        let camera = frame.camera.transform.columns.3
        let eye = SIMD3<Float>(camera.x, camera.y, camera.z)
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)

        for target in [ARRaycastQuery.Target.existingPlaneGeometry, .estimatedPlane] {
            for hit in arView.raycast(from: center, allowing: target, alignment: .vertical) {
                // A plane's normal is its y axis.
                let axes = (hit.anchor as? ARPlaneAnchor)?.transform ?? hit.worldTransform
                var normal = SIMD3<Float>(axes.columns.1.x, 0, axes.columns.1.z)
                // A wall's normal is level; a slanted surface is no wall to hang on.
                guard simd_length(normal) > 0.9 else { continue }
                normal = simd_normalize(normal)
                let position = SIMD3<Float>(
                    hit.worldTransform.columns.3.x, hit.worldTransform.columns.3.y, hit.worldTransform.columns.3.z)
                guard simd_distance(position, eye) <= farthestWall else { continue }
                if simd_dot(normal, eye - position) < 0 { normal = -normal }
                print("📐 Wall: \(position) normal \(normal) from \(target == .existingPlaneGeometry ? "a plane" : "an estimate")")
                return (position, normal)
            }
        }
        return nil
    }

    /// World height of the floor under the camera, nil while none is known.
    func estimateFloorY() -> Float? {
        guard let frame = arView.session.currentFrame else { return nil }
        let camera = frame.camera.transform.columns.3
        // A floor is well below a hand-held camera; anything closer is furniture.
        let highestFloorY = camera.y - 0.5

        var floors: [(y: Float, area: Float)] = []
        var others: [(y: Float, area: Float)] = []
        for case let plane as ARPlaneAnchor in frame.anchors where plane.alignment == .horizontal {
            let y = (plane.transform * SIMD4<Float>(plane.center, 1)).y
            guard y < highestFloorY else { continue }
            let area = plane.extent.x * plane.extent.z
            if ARPlaneAnchor.isClassificationSupported {
                switch plane.classification {
                case .floor: floors.append((y, area))
                case .table, .seat: break
                default: others.append((y, area))
                }
            } else {
                others.append((y, area))
            }
        }

        if let floor = floors.max(by: { $0.area < $1.area }) {
            print("📐 Floor: y=\(floor.y) from a floor plane, camera y=\(camera.y)")
            return floor.y
        }
        if let lowest = others.filter({ $0.area >= 0.1 }).min(by: { $0.y < $1.y }) {
            print("📐 Floor: y=\(lowest.y) from the lowest plane, camera y=\(camera.y)")
            return lowest.y
        }

        let query = ARRaycastQuery(
            origin: SIMD3<Float>(camera.x, camera.y, camera.z),
            direction: SIMD3<Float>(0, -1, 0),
            allowing: .estimatedPlane,
            alignment: .horizontal
        )
        if let hit = arView.session.raycast(query).first, hit.worldTransform.columns.3.y < highestFloorY {
            print("📐 Floor: y=\(hit.worldTransform.columns.3.y) from a raycast, camera y=\(camera.y)")
            return hit.worldTransform.columns.3.y
        }
        return nil
    }

    /// Puts the entity on the floor (its origin at `worldY`) or under the
    /// ceiling (the top of its bounds at `worldY`), keeping its horizontal
    /// position and rotation.
    func applyNodePlacement(_ entity: Entity, ceiling: Bool, worldY: Float) {
        let position = entity.position(relativeTo: nil)
        var referenceY = position.y
        if ceiling {
            let bounds = entity.visualBounds(relativeTo: nil)
            if bounds.isEmpty {
                print("⚠️ Placement: no bounds for \(entity.name), hanging it by its origin")
            } else {
                referenceY = bounds.max.y
            }
        }
        entity.setPosition(
            SIMD3<Float>(position.x, position.y + (worldY - referenceY), position.z),
            relativeTo: nil
        )

        if ceiling {
            CeilingPlacementComponent.registerComponent()
            entity.components.set(CeilingPlacementComponent())
        } else {
            entity.components.remove(CeilingPlacementComponent.self)
        }
        setGroundingShadow(entity, casts: !ceiling)
        reseatAccentLights(for: entity, aim: ceiling ? .fromBelow : .fromAbove)
        print("📐 Placement: \(entity.name) → \(ceiling ? "ceiling" : "floor") at y=\(worldY)")
    }

    /// Hangs the entity on the wall its anchor is on. The anchor's +Z is the
    /// wall's normal; the back of the model's bounds (a model's front is its
    /// +Z) goes on the wall and the centre of their face on the anchor, lifted
    /// when the model would reach into a known floor.
    func applyWallPlacement(_ entity: Entity) {
        guard let anchor = entity.parent else { return }
        let bounds = entity.visualBounds(relativeTo: anchor)
        if bounds.isEmpty {
            print("⚠️ Placement: no bounds for \(entity.name), hanging it by its origin")
        } else {
            let back = SIMD3<Float>(bounds.center.x, bounds.center.y, bounds.min.z)
            entity.setPosition(entity.position(relativeTo: anchor) - back, relativeTo: anchor)
            if let floorY = estimateFloorY() {
                let bottom = entity.visualBounds(relativeTo: nil).min.y
                if bottom < floorY + wallFloorClearance {
                    var position = entity.position(relativeTo: nil)
                    position.y += floorY + wallFloorClearance - bottom
                    entity.setPosition(position, relativeTo: nil)
                }
            }
        }

        let placed = entity.visualBounds(relativeTo: anchor)
        let backOnAnchor = placed.isEmpty
            ? entity.position(relativeTo: anchor)
            : SIMD3<Float>(placed.center.x, placed.center.y, placed.min.z)
        WallPlacementComponent.registerComponent()
        entity.components.set(WallPlacementComponent(back: entity.convert(position: backOnAnchor, from: anchor)))
        entity.components.remove(CeilingPlacementComponent.self)
        setGroundingShadow(entity, casts: false)
        reseatAccentLights(for: entity, aim: .fromFront)
        print("📐 Placement: \(entity.name) → wall at \(entity.position(relativeTo: nil)), normal \(wallFacing(entity))")
        // The entity joined the scene this frame, too early for a move animation.
        snapToWall(entity, maxTurn: wallSnapTurn, animated: false)
    }

    /// Where a wall entity faces: its +Z, level, out of the wall.
    func wallFacing(_ entity: Entity) -> SIMD3<Float> {
        var facing = entity.convert(direction: SIMD3<Float>(0, 0, 1), to: nil)
        facing.y = 0
        return simd_length(facing) > 1e-4 ? simd_normalize(facing) : SIMD3<Float>(0, 0, 1)
    }

    /// Turns the wall entity about its back's vertical and moves it along its
    /// normal so its back lies on the nearest detected wall plane: one within
    /// reach of its back and at most `maxTurn` away from its facing. Returns
    /// whether such a plane was found.
    @discardableResult
    func snapToWall(_ entity: Entity, maxTurn: Float, animated: Bool = true) -> Bool {
        guard var wall = entity.components[WallPlacementComponent.self],
              let frame = arView.session.currentFrame else { return false }
        let back = entity.convert(position: wall.back, to: nil)
        let facing = wallFacing(entity)

        var best: (normal: SIMD3<Float>, offset: Float, turn: Float, plane: UUID)?
        for case let plane as ARPlaneAnchor in frame.anchors where plane.alignment == .vertical {
            var normal = SIMD3<Float>(plane.transform.columns.1.x, 0, plane.transform.columns.1.z)
            guard simd_length(normal) > 0.9 else { continue }
            normal = simd_normalize(normal)
            if simd_dot(normal, facing) < 0 { normal = -normal }
            let turn = acos(min(1, simd_dot(normal, facing)))
            guard turn <= maxTurn else { continue }
            let origin = plane.transform.columns.3
            let offset = simd_dot(back - SIMD3<Float>(origin.x, origin.y, origin.z), normal)
            guard abs(offset) <= snapReach else { continue }
            let onPlane = plane.transform.inverse * SIMD4<Float>(back, 1)
            guard abs(onPlane.x - plane.center.x) <= plane.extent.x / 2 + snapMargin,
                  abs(onPlane.z - plane.center.z) <= plane.extent.z / 2 + snapMargin
            else { continue }
            if let found = best, abs(found.offset) + found.turn / 4 <= abs(offset) + turn / 4 { continue }
            best = (normal, offset, turn, plane.identifier)
        }
        guard let snap = best else { return false }
        wall.followsPlanes = true
        guard snap.turn > 0.5 * .pi / 180 || abs(snap.offset) > 0.005 else {
            entity.components.set(wall)
            return true
        }

        let target = hanging(entity, back: back, at: back - snap.normal * snap.offset, normal: snap.normal)
        let noticeable = snap.turn > 2 * .pi / 180 || abs(snap.offset) > 0.02
        if noticeable && animated {
            entity.move(to: target, relativeTo: nil, duration: 0.25, timingFunction: .easeInOut)
            wall.settlesAt = CACurrentMediaTime() + 0.3
        } else {
            entity.setTransformMatrix(target.matrix, relativeTo: nil)
        }
        if noticeable {
            print("📐 Wall snap: \(entity.name) turned \(snap.turn * 180 / .pi)°, moved \(snap.offset) m onto plane \(snap.plane)")
        }
        entity.components.set(wall)
        return true
    }

    /// The world transform of a wall entity, its back now at `back`, once it
    /// faces along `normal` with its back at `at`.
    private func hanging(
        _ entity: Entity, back: SIMD3<Float>, at: SIMD3<Float>, normal: SIMD3<Float>
    ) -> Transform {
        let facing = wallFacing(entity)
        let sine = simd_cross(facing, normal).y
        let turn = simd_quatf(angle: atan2(sine, simd_dot(facing, normal)), axis: [0, 1, 0])
        return Transform(
            scale: entity.scale(relativeTo: nil),
            rotation: turn * entity.orientation(relativeTo: nil),
            translation: at + turn.act(entity.position(relativeTo: nil) - back))
    }

    /// Hangs a wall entity placed without a known wall on the nearest detected
    /// one behind or in front of it as the camera sees it, so it stays where
    /// it is on screen, however far it is from that wall and however it is
    /// turned. False while there is no such wall or a gesture holds the entity.
    func settleOnWall(_ entity: Entity) -> Bool {
        guard entity !== selectedEntity,
              var wall = entity.components[WallPlacementComponent.self],
              let frame = arView.session.currentFrame,
              case .normal = frame.camera.trackingState else { return false }
        let camera = frame.camera.transform.columns.3
        let eye = SIMD3<Float>(camera.x, camera.y, camera.z)
        let back = entity.convert(position: wall.back, to: nil)
        let away = simd_distance(back, eye)
        guard away >= 0.1 else { return false }
        let ray = (back - eye) / away

        var found: (at: SIMD3<Float>, normal: SIMD3<Float>, distance: Float)?
        for case let plane as ARPlaneAnchor in frame.anchors where plane.alignment == .vertical {
            var normal = SIMD3<Float>(plane.transform.columns.1.x, 0, plane.transform.columns.1.z)
            guard simd_length(normal) > 0.9 else { continue }
            normal = simd_normalize(normal)
            let origin = plane.transform.columns.3
            var toEye = simd_dot(eye - SIMD3<Float>(origin.x, origin.y, origin.z), normal)
            if toEye < 0 {
                normal = -normal
                toEye = -toEye
            }
            let approach = -simd_dot(ray, normal)
            guard approach >= settleFacing else { continue }
            let distance = toEye / approach
            guard distance <= found?.distance ?? farthestWall else { continue }
            let at = eye + ray * distance
            let onPlane = plane.transform.inverse * SIMD4<Float>(at, 1)
            guard abs(onPlane.x - plane.center.x) <= plane.extent.x / 2 + snapMargin,
                  abs(onPlane.z - plane.center.z) <= plane.extent.z / 2 + snapMargin
            else { continue }
            found = (at, normal, distance)
        }
        guard var target = found else { return false }

        if let floorY = estimateFloorY() {
            let bounds = entity.visualBounds(relativeTo: nil)
            if !bounds.isEmpty {
                target.at.y = max(target.at.y, floorY + wallFloorClearance + back.y - bounds.min.y)
            }
        }
        entity.move(
            to: hanging(entity, back: back, at: target.at, normal: target.normal),
            relativeTo: nil, duration: 0.25, timingFunction: .easeInOut)
        wall.followsPlanes = true
        wall.settlesAt = CACurrentMediaTime() + 0.3
        entity.components.set(wall)
        print("📐 Wall settled: \(entity.name) moved from \(away) m to \(target.distance) m from the camera")
        return true
    }

    /// A wall plane that appears or grows pulls the wall models near it onto
    /// itself, unless one is held by a gesture or was turned off its wall.
    func snapWallEntitiesToPlanes() {
        let now = CACurrentMediaTime()
        for entity in entityCollection.values where entity !== selectedEntity {
            guard let wall = entity.components[WallPlacementComponent.self],
                  wall.followsPlanes, now >= wall.settlesAt else { continue }
            snapToWall(entity, maxTurn: wallSnapTurn)
        }
    }

    /// Turns a wall entity about the vertical through the middle of its back,
    /// so it stays on its wall.
    func turnOnWall(_ entity: Entity, by turn: simd_quatf) {
        guard let wall = entity.components[WallPlacementComponent.self] else { return }
        let back = entity.convert(position: wall.back, to: nil)
        entity.setOrientation(turn * entity.orientation(relativeTo: nil), relativeTo: nil)
        entity.setPosition(back + turn.act(entity.position(relativeTo: nil) - back), relativeTo: nil)
    }

    /// A hanging model has no ground under it to shade.
    private func setGroundingShadow(_ entity: Entity, casts: Bool) {
        guard #available(iOS 18.0, *) else { return }
        entity.visit { child in
            if child.components[ModelComponent.self] != nil {
                child.components.set(GroundingShadowComponent(castsShadow: casts))
            }
        }
    }

    private enum LightAim { case fromAbove, fromBelow, fromFront }

    /// The accent lights sit at fixed offsets from the anchor, which suits a
    /// model standing on it. After a placement change they are aimed at the
    /// model again: from above for a floor model, from below for a hanging
    /// one, from the room for a model on a wall (the anchor's +Z).
    private func reseatAccentLights(for entity: Entity, aim: LightAim) {
        guard let anchor = entity.parent else { return }
        let bounds = entity.visualBounds(relativeTo: anchor)
        guard !bounds.isEmpty else { return }

        let target: SIMD3<Float>
        let keyOffset: SIMD3<Float>
        let rimOffset: SIMD3<Float>
        switch aim {
        case .fromBelow:
            target = bounds.center
            keyOffset = SIMD3<Float>(-0.5, -0.5, 0.3)
            rimOffset = SIMD3<Float>(0.5, -0.3, -0.4)
        case .fromFront:
            target = bounds.center
            keyOffset = SIMD3<Float>(-0.5, 0.4, 0.6)
            rimOffset = SIMD3<Float>(0.5, 0.2, 0.5)
        case .fromAbove:
            let base = SIMD3<Float>(bounds.center.x, bounds.min.y, bounds.center.z)
            target = base + SIMD3<Float>(0, 0.3, 0)
            keyOffset = SIMD3<Float>(-0.5, 0.5, 0.3)
            rimOffset = SIMD3<Float>(0.5, 0.3, -0.4)
        }
        for (name, offset) in [("__accent_key__", keyOffset), ("__accent_rim__", rimOffset)] {
            guard let light = anchor.children.first(where: { $0.name == name }) else { continue }
            light.look(at: target, from: target + offset, relativeTo: anchor)
        }
    }
}
