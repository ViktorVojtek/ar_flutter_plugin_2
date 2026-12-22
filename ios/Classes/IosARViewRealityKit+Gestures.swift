import Foundation
import UIKit
import ARKit
import RealityKit

// MARK: - Gesture Management Extension

@available(iOS 13.0, *)
extension IosARViewRealityKit: UIGestureRecognizerDelegate {
    
    // MARK: - Helper Methods
    
    /// Find the root entity that we manage (has a name in entityCollection)
    private func findManagedEntity(from entity: Entity) -> Entity {
        // First check if this entity itself is managed
        if entityCollection[entity.name] != nil {
            return entity
        }
        
        // Traverse up to find a managed entity
        var current: Entity? = entity
        while let parent = current?.parent, !(parent is Scene), !(parent is AnchorEntity) {
            if let parentEntity = parent as? Entity {
                if entityCollection[parentEntity.name] != nil {
                    return parentEntity
                }
                current = parentEntity
            } else {
                break
            }
        }
        
        // Traverse down to find a managed entity (in case we hit a wrapper)
        var managed = entity
        entity.children.forEach { child in
            if let childEntity = child as? Entity, entityCollection[childEntity.name] != nil {
                managed = childEntity
            }
        }
        
        return managed
    }
    
    // MARK: - Pan under the finger

    /// Where the entity's origin is on screen relative to the finger. Nil when
    /// the entity cannot follow the finger: its origin is behind the camera, or
    /// the camera is so close to the plane the entity moves in (its height, or
    /// its wall) that every ray runs along it.
    private func screenOffsetOfOrigin(_ entity: Entity, finger: CGPoint) -> CGPoint? {
        guard let camera = arView.session.currentFrame?.camera else { return nil }
        if case .notAvailable = camera.trackingState { return nil }
        let origin = entity.position(relativeTo: nil)
        let eye = camera.transform.columns.3
        if entity.components[WallPlacementComponent.self] != nil {
            if abs(simd_dot(SIMD3<Float>(eye.x, eye.y, eye.z) - origin, wallFacing(entity))) < 0.2 { return nil }
        } else if abs(origin.y - eye.y) < 0.2 {
            return nil
        }
        let inCamera = camera.transform.inverse * SIMD4<Float>(origin.x, origin.y, origin.z, 1)
        guard inCamera.z < -0.05, let point = arView.project(origin) else { return nil }
        return CGPoint(x: point.x - finger.x, y: point.y - finger.y)
    }

    /// Pan step that keeps the entity under the finger: its origin goes where
    /// the ray through the finger (shifted by the offset it had when the drag
    /// began) meets the entity's own height. A fixed distance per point moved
    /// a far model only a fraction of the finger's way, so it could hardly be
    /// pushed away.
    private func panUnderFinger() {
        guard let entity = selectedEntity, let offset = panScreenOffset,
              let camera = arView.session.currentFrame?.camera,
              let ray = arView.ray(through: CGPoint(x: panTouchLocation.x + offset.x,
                                                    y: panTouchLocation.y + offset.y))
        else { return }
        let eye = camera.transform.columns.3
        let position = entity.position(relativeTo: nil)
        if entity.components[WallPlacementComponent.self] != nil {
            panOnWall(entity, normal: wallFacing(entity), origin: ray.origin, direction: ray.direction)
            return
        }
        let height = position.y - eye.y
        let direction = ray.direction
        let along = simd_length(SIMD2<Float>(direction.x, direction.z))
        // Ground distance at which the entity is as far from the camera as a pan may take it.
        let limit = max(0, maxPanDistanceMeters * maxPanDistanceMeters - height * height).squareRoot()
        // A finger at the horizon or past it points at no place of the entity's
        // height: the entity waits at the limit, in the finger's direction.
        let reach = direction.y * height > 0 ? min(height / direction.y * along, limit) : limit
        let target = along < 1e-6
            ? SIMD3<Float>(eye.x, position.y, eye.z)
            : SIMD3<Float>(eye.x + direction.x / along * reach, position.y, eye.z + direction.z / along * reach)
        entity.setPosition(target, relativeTo: nil)
    }

    /// A wall entity goes where the ray meets the wall's plane through its
    /// origin, from either side: an entity the user turned to face away from
    /// the camera still moves. A ray along the plane, or one that meets it
    /// behind the camera or past the pan limit, leaves the entity where it is.
    private func panOnWall(_ entity: Entity, normal: SIMD3<Float>, origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let facing = simd_dot(direction, normal)
        guard abs(facing) > 1e-3 else { return }
        let distance = simd_dot(entity.position(relativeTo: nil) - origin, normal) / facing
        let target = origin + direction * distance
        guard distance > 0, simd_distance(target, origin) <= maxPanDistanceMeters else { return }
        entity.setPosition(target, relativeTo: nil)
    }

    func endPanFollowing() {
        panScreenOffset = nil
        panUpdateSubscription?.cancel()
        panUpdateSubscription = nil
    }

    // MARK: - Gesture Setup
    
    func setupTapGesture() {
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tapGesture.delegate = self
        arView.addGestureRecognizer(tapGesture)
        print("✅ Tap gesture enabled")
    }
    
    func setupPanGesture() {
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.maximumNumberOfTouches = 1
        panGesture.delegate = self
        arView.addGestureRecognizer(panGesture)
        self.panGesture = panGesture
        print("✅ Pan gesture enabled")
    }
    
    func setupRotationGesture() {
        let rotationGesture = UIRotationGestureRecognizer(target: self, action: #selector(handleRotation(_:)))
        rotationGesture.delegate = self
        arView.addGestureRecognizer(rotationGesture)
        self.rotationGesture = rotationGesture
        print("✅ Rotation gesture enabled")
    }
    
    func setupPinchGesture() {
        let pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinchGesture.delegate = self
        arView.addGestureRecognizer(pinchGesture)
        self.pinchGesture = pinchGesture
        print("✅ Pinch gesture enabled")
    }
    
    // MARK: - Gesture Handlers
    
    @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
        let location = recognizer.location(in: arView)
        
        // First, check if user tapped on an entity (for selection)
        if let entity = arView.entity(at: location) {
            let rootEntity = findManagedEntity(from: entity)
            
            // Update selection state
            selectedEntity = rootEntity
            
            // Notify Flutter about entity tap
            DispatchQueue.main.async {
                self.objectManagerChannel.invokeMethod("onNodeTap", arguments: [rootEntity.name])
                // Also send selection changed event (like Android does)
                self.objectManagerChannel.invokeMethod("onSelectionChanged", arguments: rootEntity.name)
            }
            
            if debugGesturesEnabled {
                print("👆 Tapped entity: \(rootEntity.name) - selected")
            }
            return
        }
        
        // No entity hit - deselect current entity and check for plane/point (for placement)
        let wasSelected = selectedEntity != nil
        if wasSelected {
            selectedEntity = nil
            // Notify Flutter about deselection
            DispatchQueue.main.async {
                self.objectManagerChannel.invokeMethod("onSelectionChanged", arguments: nil)
            }
            if debugGesturesEnabled {
                print("👆 Tapped empty space - deselected")
            }
        }
        
        // Check for plane/point hit (for placement)
        if let result = arView.raycast(from: location, allowing: .estimatedPlane, alignment: .any).first {
            // Convert to anchor transform
            let transform = result.worldTransform
            let position = SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
            
            // Notify Flutter about plane/point tap
            let tapData: [String: Any] = [
                "x": position.x,
                "y": position.y,
                "z": position.z,
                "transform": serializeMatrix(transform)
            ]
            
            DispatchQueue.main.async {
                self.sessionManagerChannel.invokeMethod("onTap", arguments: tapData)
            }
            
            if debugGesturesEnabled {
                print("👆 Tap at plane/point: \(position)")
            }
        } else if wasSelected {
            // No plane hit but we did deselect - send empty space tap event
            DispatchQueue.main.async {
                self.objectManagerChannel.invokeMethod("onEmptySpaceTap", arguments: nil)
            }
        }
    }
    
    @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
        let location = recognizer.location(in: arView)
        
        switch recognizer.state {
        case .began:
            // The drag belongs to the entity the finger went down on; by the
            // time the recognizer begins, the finger has moved a few points.
            let translation = recognizer.translation(in: arView)
            let touchDown = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            if let entity = arView.entity(at: touchDown) {
                let rootEntity = findManagedEntity(from: entity)
                selectedEntity = rootEntity
                recognizer.setTranslation(.zero, in: arView)
                panTouchLocation = location
                panScreenOffset = screenOffsetOfOrigin(rootEntity, finger: location)
                if panScreenOffset != nil {
                    // A held finger keeps its entity while the phone moves.
                    panUpdateSubscription = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] _ in
                        self?.panUnderFinger()
                    }
                }
                
                let velocity = recognizer.velocity(in: arView)
                
                let panData: [String: Any] = [
                    "entityName": rootEntity.name,
                    "translationX": translation.x,
                    "translationY": translation.y,
                    "velocityX": velocity.x,
                    "velocityY": velocity.y
                ]
                
                DispatchQueue.main.async {
                    self.objectManagerChannel.invokeMethod("onPanStart", arguments: panData)
                }
                
                if debugGesturesEnabled {
                    print("🖐️ Pan started on: \(rootEntity.name) (root entity)")
                }
            }
            
        case .changed:
            guard let entity = selectedEntity else { return }
            
            // Get translation and velocity BEFORE we reset it
            let translation = recognizer.translation(in: arView)
            let velocity = recognizer.velocity(in: arView)
            
            panTouchLocation = location
            if panScreenOffset != nil {
                panUnderFinger()
            } else if entity.components[WallPlacementComponent.self] != nil {
                // Along the wall: right on screen is right along it, up is up.
                let panScale: Float = 0.004
                let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), wallFacing(entity)))
                let movement = right * Float(translation.x) * panScale
                    - SIMD3<Float>(0, 1, 0) * Float(translation.y) * panScale
                entity.setPosition(entity.position(relativeTo: nil) + movement, relativeTo: nil)
                recognizer.setTranslation(.zero, in: arView)
            } else if let camera = arView.session.currentFrame?.camera {
                // Convert 2D pan to 3D movement on the horizontal (XZ) plane
                let cameraTransform = camera.transform
                
                // Get camera's forward direction projected onto horizontal plane
                // Column 2 is backward, so we negate it to get forward
                var cameraForward = SIMD3<Float>(-cameraTransform.columns.2.x, 0, -cameraTransform.columns.2.z)
                if simd_length(cameraForward) > 0.001 {
                    cameraForward = simd_normalize(cameraForward)
                } else {
                    cameraForward = SIMD3<Float>(0, 0, -1)
                }
                
                // Compute right vector as cross product of forward and world-up
                // This ensures right is truly perpendicular to forward on the horizontal plane
                let worldUp = SIMD3<Float>(0, 1, 0)
                let cameraRight = simd_normalize(simd_cross(cameraForward, worldUp))
                
                let panScale: Float = 0.004
                let deltaX = Float(translation.x) * panScale
                let deltaY = Float(translation.y) * panScale
                
                // Save original position for distance check
                let originalPosition = entity.position(relativeTo: nil)
                
                // Calculate world-space movement:
                // - Swipe right on screen (positive deltaX) = move right in world
                // - Swipe up on screen (negative deltaY) = move forward in world
                // A hanging model above eye level moves down the screen as it
                // moves away, so "finger up" brings it closer instead.
                let forwardSign: Float =
                    entity.components[CeilingPlacementComponent.self] != nil
                        && entity.visualBounds(relativeTo: nil).center.y > cameraTransform.columns.3.y ? -1 : 1
                let worldMovement = cameraRight * deltaX - cameraForward * deltaY * forwardSign
                
                // Apply movement in world space
                entity.setPosition(originalPosition + worldMovement, relativeTo: nil)
                
                // Past the limit an entity can still be brought back, only not pushed further.
                let cameraPosition = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
                let newPosition = entity.position(relativeTo: nil)
                let distanceFromCamera = simd_distance(newPosition, cameraPosition)
                
                if distanceFromCamera > maxPanDistanceMeters
                    && distanceFromCamera >= simd_distance(originalPosition, cameraPosition) {
                    entity.setPosition(originalPosition, relativeTo: nil)
                    if debugGesturesEnabled {
                        print("⚠️ Pan limited: distance \(distanceFromCamera)m exceeds max \(maxPanDistanceMeters)m")
                    }
                }
                
                // Reset translation AFTER we've used it
                recognizer.setTranslation(.zero, in: arView)
            }
            
            // Send notification to Flutter with the translation we just processed
            let panData: [String: Any] = [
                "entityName": entity.name,
                "translationX": translation.x,
                "translationY": translation.y,
                "velocityX": velocity.x,
                "velocityY": velocity.y,
                "positionX": entity.position.x,
                "positionY": entity.position.y,
                "positionZ": entity.position.z
            ]
            
            DispatchQueue.main.async {
                self.objectManagerChannel.invokeMethod("onPanChange", arguments: panData)
            }
            
        case .ended, .cancelled:
            if let entity = selectedEntity {
                let velocity = recognizer.velocity(in: arView)
                
                let panData: [String: Any] = [
                    "entityName": entity.name,
                    "velocityX": velocity.x,
                    "velocityY": velocity.y,
                    "finalPositionX": entity.position.x,
                    "finalPositionY": entity.position.y,
                    "finalPositionZ": entity.position.z
                ]
                
                DispatchQueue.main.async {
                    self.objectManagerChannel.invokeMethod("onPanEnd", arguments: panData)
                }
                
                if debugGesturesEnabled {
                    print("🖐️ Pan ended on: \(entity.name)")
                }
                if var wall = entity.components[WallPlacementComponent.self] {
                    wall.followsPlanes = true
                    entity.components.set(wall)
                    snapToWall(entity, maxTurn: wallSnapTurn)
                }
            }
            selectedEntity = nil
            endPanFollowing()
            
        default:
            break
        }
    }
    
    @objc func handleRotation(_ recognizer: UIRotationGestureRecognizer) {
        let location = recognizer.location(in: arView)
        
        switch recognizer.state {
        case .began:
            if let entity = arView.entity(at: location) {
                let rootEntity = findManagedEntity(from: entity)
                selectedEntity = rootEntity
                
                let rotationData: [String: Any] = [
                    "entityName": rootEntity.name,
                    "rotation": recognizer.rotation,
                    "velocity": recognizer.velocity
                ]
                
                DispatchQueue.main.async {
                    self.objectManagerChannel.invokeMethod("onRotationStart", arguments: rotationData)
                }
                
                if debugGesturesEnabled {
                    print("🔄 Rotation started on: \(rootEntity.name) (root entity)")
                }
            }
            
        case .changed:
            guard let entity = selectedEntity else { return }
            
            // Apply rotation around Y axis (vertical/up axis in world space)
            // UIRotationGestureRecognizer: positive = counter-clockwise
            // RealityKit Y-axis rotation: positive = counter-clockwise when looking down
            // We negate to make clockwise finger rotation = clockwise object rotation
            let rotation = -Float(recognizer.rotation)
            
            // Create rotation quaternion around world Y-axis
            let rotationQuat = simd_quatf(angle: rotation, axis: [0, 1, 0])
            
            if entity.components[WallPlacementComponent.self] != nil {
                turnOnWall(entity, by: rotationQuat)
            } else {
                // Apply rotation in world space by getting world orientation, rotating, and setting back
                let worldOrientation = entity.orientation(relativeTo: nil)
                entity.setOrientation(rotationQuat * worldOrientation, relativeTo: nil)
            }
            
            // Reset rotation
            recognizer.rotation = 0
            
            let rotationData: [String: Any] = [
                "entityName": entity.name,
                "rotation": rotation,
                "velocity": recognizer.velocity
            ]
            
            DispatchQueue.main.async {
                self.objectManagerChannel.invokeMethod("onRotationChange", arguments: rotationData)
            }
            
        case .ended, .cancelled:
            if let entity = selectedEntity {
                let rotationData: [String: Any] = [
                    "entityName": entity.name,
                    "finalRotation": recognizer.rotation,
                    "velocity": recognizer.velocity
                ]
                
                DispatchQueue.main.async {
                    self.objectManagerChannel.invokeMethod("onRotationEnd", arguments: rotationData)
                }
                
                if debugGesturesEnabled {
                    print("🔄 Rotation ended on: \(entity.name)")
                }
                // A turn close to a wall plane settles flat on it; a bigger one
                // is the user's, and planes leave it alone until the next drag.
                if var wall = entity.components[WallPlacementComponent.self],
                   !snapToWall(entity, maxTurn: wallSnapTurnAfterTurning) {
                    wall.followsPlanes = false
                    entity.components.set(wall)
                    print("📐 Wall: \(entity.name) turned to \(wallFacing(entity)), no wall plane within 20°, left as turned")
                }
            }
            selectedEntity = nil
            
        default:
            break
        }
    }
    
    @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        let location = recognizer.location(in: arView)
        
        switch recognizer.state {
        case .began:
            if let entity = arView.entity(at: location) {
                let rootEntity = findManagedEntity(from: entity)
                selectedEntity = rootEntity
                if debugGesturesEnabled {
                    print("🤏 Pinch started on: \(rootEntity.name) (root entity)")
                }
            }
            
        case .changed:
            guard let entity = selectedEntity else { return }
            
            // Apply scale
            let scale = Float(recognizer.scale)
            entity.scale *= SIMD3<Float>(repeating: scale)
            
            // Reset scale
            recognizer.scale = 1.0
            
        case .ended, .cancelled:
            if let entity = selectedEntity {
                if debugGesturesEnabled {
                    print("🤏 Pinch ended on: \(entity.name)")
                }
            }
            selectedEntity = nil
            
        default:
            break
        }
    }
    
    // MARK: - UIGestureRecognizerDelegate
    
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // Allow pan and rotation to work simultaneously
        return true
    }
}
