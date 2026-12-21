import Foundation
import ARKit
import RealityKit

/// Marks an entity that hangs from the ceiling: its top is on the attachment
/// point and panning treats it as an object above eye level.
struct CeilingPlacementComponent: Component {}

/// Marks an entity that hangs on a wall. `normal` is level and points from
/// the wall into the room; panning keeps the entity on the wall's plane.
struct WallPlacementComponent: Component {
    var normal: SIMD3<Float>
}

/// A wall model's bottom stays this far above a known floor.
private let wallFloorClearance: Float = 0.05

/// Walls farther than this are not offered: the model would be too small to judge.
private let farthestWall: Float = 6.0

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

        var normal = anchor.convert(direction: SIMD3<Float>(0, 0, 1), to: nil)
        normal.y = 0
        normal = simd_length(normal) > 1e-4 ? simd_normalize(normal) : SIMD3<Float>(0, 0, 1)
        WallPlacementComponent.registerComponent()
        entity.components.set(WallPlacementComponent(normal: normal))
        entity.components.remove(CeilingPlacementComponent.self)
        setGroundingShadow(entity, casts: false)
        reseatAccentLights(for: entity, aim: .fromFront)
        print("📐 Placement: \(entity.name) → wall at \(entity.position(relativeTo: nil)), normal \(normal)")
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
