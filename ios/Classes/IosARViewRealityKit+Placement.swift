import Foundation
import ARKit
import RealityKit

/// Marks an entity that hangs from the ceiling: its top is on the attachment
/// point and panning treats it as an object above eye level.
struct CeilingPlacementComponent: Component {}

// MARK: - Floor and ceiling placement
extension IosARViewRealityKit {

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
        reseatAccentLights(for: entity, ceiling: ceiling)
        print("📐 Placement: \(entity.name) → \(ceiling ? "ceiling" : "floor") at y=\(worldY)")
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

    /// The accent lights sit at fixed offsets from the anchor, which suits a
    /// model standing on it. After a placement change they are aimed at the
    /// model again: from above for a floor model, from below for a hanging one.
    private func reseatAccentLights(for entity: Entity, ceiling: Bool) {
        guard let anchor = entity.parent else { return }
        let bounds = entity.visualBounds(relativeTo: anchor)
        guard !bounds.isEmpty else { return }

        let target: SIMD3<Float>
        let keyOffset: SIMD3<Float>
        let rimOffset: SIMD3<Float>
        if ceiling {
            target = bounds.center
            keyOffset = SIMD3<Float>(-0.5, -0.5, 0.3)
            rimOffset = SIMD3<Float>(0.5, -0.3, -0.4)
        } else {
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
