import 'dart:typed_data';

import 'package:ar_flutter_plugin_2/models/ar_anchor.dart';
import 'package:ar_flutter_plugin_2/models/ar_node.dart';
import 'package:ar_flutter_plugin_2/utils/json_converters.dart';
import 'package:flutter/services.dart';
import 'package:vector_math/vector_math_64.dart';

// Type definitions to enforce a consistent use of the API
typedef NodeTapResultHandler = void Function(List<String> nodes);
typedef NodePanStartHandler = void Function(String node);
typedef NodePanChangeHandler = void Function(String node);
typedef NodePanEndHandler = void Function(String node, Matrix4 transform);
typedef NodeRotationStartHandler = void Function(String node);
typedef NodeRotationChangeHandler = void Function(String node);
typedef NodeRotationEndHandler = void Function(String node, Matrix4 transform);
typedef NodeSelectionChangedHandler = void Function(String? selectedNodeId);

/// ARCore-style gesture callback for transformed nodes
typedef NodeTransformedHandler = void Function(String nodeName, Vector3 position, Vector4 rotation);

/// Manages the all node-related actions of an [ARView]
class ARObjectManager {
  /// Platform channel used for communication from and to [ARObjectManager]
  late MethodChannel _channel;

  /// Debugging status flag. If true, all platform calls are printed. Defaults to false.
  final bool debug;

  /// Callback function that is invoked when the platform detects a tap on a node
  NodeTapResultHandler? onNodeTap;
  NodePanStartHandler? onPanStart;
  NodePanChangeHandler? onPanChange;
  NodePanEndHandler? onPanEnd;
  NodeRotationStartHandler? onRotationStart;
  NodeRotationChangeHandler? onRotationChange;
  NodeRotationEndHandler? onRotationEnd;

  /// ARCore-style gesture callback for when a transformable node is moved via gestures
  NodeTransformedHandler? onNodeTransformed;
  
  /// Callback function that is invoked when the platform changes the selection state of a node
  NodeSelectionChangedHandler? onSelectionChanged;

  ARObjectManager(int id, {this.debug = false}) {
    print("🏗️ ARObjectManager constructor called with id: $id");
    _channel = MethodChannel('arobjects_$id');
    _channel.setMethodCallHandler(_platformCallHandler);
    print("📡 Method channel 'arobjects_$id' set up");
    if (debug) {
      print("ARObjectManager initialized");
    }
    print("✅ ARObjectManager constructor completed");
  }

  /// Releases the platform channel handler (and the callbacks it holds) once
  /// the AR view is gone.
  void dispose() {
    _channel.setMethodCallHandler(null);
  }

  Future<void> _platformCallHandler(MethodCall call) {
    if (debug) {
      print('_platformCallHandler call ${call.method} ${call.arguments}');
    }
    try {
      switch (call.method) {
        case 'onError':
          print(call.arguments);
          break;
        case 'onNodeTap':
          if (onNodeTap != null) {
            try {
              // Handle the arguments more flexibly to avoid casting issues
              final arguments = call.arguments;
              if (arguments != null) {
                List<String> tappedNodes;
                if (arguments is List) {
                  tappedNodes = arguments.map((tappedNode) => tappedNode.toString()).toList();
                } else {
                  // Single node case - wrap in list
                  tappedNodes = [arguments.toString()];
                }
                onNodeTap!(tappedNodes);
              }
            } catch (e) {
              if (debug) {
                print('Error in onNodeTap: $e');
                print('Arguments: ${call.arguments}');
                print('Arguments type: ${call.arguments.runtimeType}');
              }
            }
          }
          break;
        case 'onPanStart':
          if (onPanStart != null) {
            // Handle both String (SceneKit) and Map (RealityKit) argument types
            final args = call.arguments;
            String? nodeName;
            if (args is String) {
              nodeName = args;
            } else if (args is Map) {
              final argsMap = Map<String, dynamic>.from(args);
              nodeName = argsMap["entityName"] as String? ?? argsMap["name"] as String?;
            }
            if (nodeName != null) {
              onPanStart!(nodeName);
            }
          }
          break;
        case 'onPanChange':
          if (onPanChange != null) {
            // Handle both String (SceneKit) and Map (RealityKit) argument types
            final args = call.arguments;
            String? nodeName;
            if (args is String) {
              nodeName = args;
            } else if (args is Map) {
              final argsMap = Map<String, dynamic>.from(args);
              nodeName = argsMap["entityName"] as String? ?? argsMap["name"] as String?;
            }
            if (nodeName != null) {
              onPanChange!(nodeName);
            }
          }
          break;
        case 'onPanEnd':
          if (onPanEnd != null) {
            // Handle arguments more flexibly to support iOS _Map<Object?, Object?> type
            final args = call.arguments;
            if (args != null && args is Map) {
              final Map<String, dynamic> argsMap = Map<String, dynamic>.from(args);
              // Support both "name" (SceneKit) and "entityName" (RealityKit) keys
              final nodeName = argsMap["name"] as String? ?? argsMap["entityName"] as String?;
              if (nodeName != null) {
                // RealityKit sends position data instead of transform matrix
                // Create identity matrix for now - the actual position is already applied on iOS side
                final transform = argsMap['transform'] != null 
                    ? MatrixConverter().fromJson(argsMap['transform'] as List)
                    : Matrix4.identity();
                onPanEnd!(nodeName, transform);
              }
            }
          }
          break;
        case 'onRotationStart':
          if (onRotationStart != null) {
            // Handle both String (SceneKit) and Map (RealityKit) argument types
            final args = call.arguments;
            String? nodeName;
            if (args is String) {
              nodeName = args;
            } else if (args is Map) {
              final argsMap = Map<String, dynamic>.from(args);
              nodeName = argsMap["entityName"] as String? ?? argsMap["name"] as String?;
            }
            if (nodeName != null) {
              onRotationStart!(nodeName);
            }
          }
          break;
        case 'onRotationChange':
          if (onRotationChange != null) {
            // Handle both String (SceneKit) and Map (RealityKit) argument types
            final args = call.arguments;
            String? nodeName;
            if (args is String) {
              nodeName = args;
            } else if (args is Map) {
              final argsMap = Map<String, dynamic>.from(args);
              nodeName = argsMap["entityName"] as String? ?? argsMap["name"] as String?;
            }
            if (nodeName != null) {
              onRotationChange!(nodeName);
            }
          }
          break;
        case 'onRotationEnd':
          if (onRotationEnd != null) {
            // Handle arguments more flexibly to support iOS _Map<Object?, Object?> type
            final args = call.arguments;
            if (args != null && args is Map) {
              final Map<String, dynamic> argsMap = Map<String, dynamic>.from(args);
              // Support both "name" (SceneKit) and "entityName" (RealityKit) keys
              final nodeName = argsMap["name"] as String? ?? argsMap["entityName"] as String?;
              if (nodeName != null) {
                // RealityKit sends rotation data instead of transform matrix
                // Create identity matrix for now - the actual rotation is already applied on iOS side
                final transform = argsMap['transform'] != null 
                    ? MatrixConverter().fromJson(argsMap['transform'] as List)
                    : Matrix4.identity();
                onRotationEnd!(nodeName, transform);
              }
            }
          }
          break;
        case 'onEmptySpaceTap':
          // Fallback event for when normal plane/point tap fails
          // This can be used for deselecting objects
          if (debug) {
            print('🎯 Received onEmptySpaceTap - this can be used for deselecting objects');
          }
          // You can add a callback here for empty space taps if needed
          // For example: onEmptySpaceTap?.call();
          break;
        case 'onNodeTransformed':
          if (onNodeTransformed != null) {
            if (debug) {
              print('[ARObjectManager] Received onNodeTransformed callback');
            }
            try {
              final args = call.arguments;
              if (args != null && args is Map) {
                final Map<String, dynamic> argsMap = Map<String, dynamic>.from(args);
                final String nodeName = argsMap['nodeName'] as String;
                
                final List positionList = argsMap['position'] as List;
                final Vector3 position = Vector3(
                  (positionList[0] as num).toDouble(),
                  (positionList[1] as num).toDouble(), 
                  (positionList[2] as num).toDouble()
                );
                
                final List rotationList = argsMap['rotation'] as List;
                final Vector4 rotation = Vector4(
                  (rotationList[0] as num).toDouble(),
                  (rotationList[1] as num).toDouble(),
                  (rotationList[2] as num).toDouble(),
                  (rotationList[3] as num).toDouble()
                );
                
                if (debug) {
                  print('[ARObjectManager] Node $nodeName transformed - Position: $position, Rotation: $rotation');
                }
                onNodeTransformed!(nodeName, position, rotation);
              }
            } catch (e) {
              if (debug) {
                print('[ARObjectManager] Error handling onNodeTransformed: $e');
              }
            }
          } else if (debug) {
            print('[ARObjectManager] WARNING: onNodeTransformed callback received but no handler set!');
          }
          break;
        case 'onSelectionChanged':
          if (debug) {
            print('[ARObjectManager] 🔄 RECEIVED onSelectionChanged with arguments: ${call.arguments}');
          }
          if (onSelectionChanged != null) {
            final selectedNodeId = call.arguments as String?;
            if (debug) {
              print('[ARObjectManager] 🔄 Calling onSelectionChanged handler with: $selectedNodeId');
            }
            onSelectionChanged!(selectedNodeId);
          }
          // No handler is expected behavior - selection tracking is optional
          break;
        default:
          if (debug) {
            print('Unimplemented method ${call.method} ');
          }
      }
    } catch (e) {
      print('Error caught: ' + e.toString());
    }
    return Future.value();
  }

  /// Sets up the AR Object Manager
  onInitialize() {
    print("🎯 ARObjectManager.onInitialize called");
    print("📤 Calling _channel.invokeMethod('init', {})");
    _channel.invokeMethod<void>('init', {});
    print("📤 ARObjectManager init method call completed");
  }

  /// Add given node to the given anchor of the underlying AR scene (or to its top-level if no anchor is given) and listen to any changes made to its transformation
  Future<String?> addNode(ARNode node, {ARPlaneAnchor? planeAnchor}) async {
    try {
      node.transformNotifier.addListener(() {
        _channel.invokeMethod<void>('transformationChanged', {
          'name': node.name,
          'transformation':
              MatrixValueNotifierConverter().toJson(node.transformNotifier)
        });
      });
      if (planeAnchor != null) {
        planeAnchor.childNodes.add(node.name);
        String? nodeName = await _channel.invokeMethod<String>('addNodeToPlaneAnchor',
            {'node': node.toMap(), 'anchor': planeAnchor.toJson()});
        return nodeName; // Return the node name directly from native side
      } else {
        String? nodeName = await _channel.invokeMethod<String>('addNode', node.toMap());
        return nodeName; // Return the node name directly from native side
      }
    } on PlatformException {
      return null;
    }
  }

  /// Remove given node from the AR Scene
  removeNode(ARNode node) {
    _channel.invokeMethod<String>('removeNode', {'name': node.name});
  }

  /// Deep-destroy native + GPU resources for this node
  Future<bool> removeNodeDeep(String nodeId) async {
    try {
      final result = await _channel.invokeMethod<bool>('removeNodeDeep', {'nodeId': nodeId});
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in removeNodeDeep: $e');
      }
      return false;
    }
  }

  /// Purge GLTF/material/texture caches on the native side
  Future<bool> purgeCaches() async {
    try {
      final result = await _channel.invokeMethod<bool>('purgeCaches', {});
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in purgeCaches: $e');
      }
      return false;
    }
  }

  /// Create node that SHARES already-decoded asset by URI (no duplicate decode)
  Future<String?> createNodeFromAsset({
    required String uri,
    required Float64List transformMatrix,
  }) async {
    try {
      final result = await _channel.invokeMethod<String>('createNodeFromAsset', {
        'uri': uri,
        'transformMatrix': transformMatrix,
      });
      return result;
    } catch (e) {
      if (debug) {
        print('Error in createNodeFromAsset: $e');
      }
      return null;
    }
  }

  /// Optional: expose memory info for diagnostics
  Future<Map<String, dynamic>> getMemoryInfo() async {
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>('getMemoryInfo', {});
      return Map<String, dynamic>.from(result ?? {});
    } catch (e) {
      if (debug) {
        print('Error in getMemoryInfo: $e');
      }
      return {};
    }
  }

  // =================================================================
  // Transform Gesture Control Methods for Android Single-Object Mode
  // =================================================================

  /// Enable transform gestures for a specific node (Android single-object mode)
  Future<bool> enableTransformGestures(String nodeId) async {
    try {
      if (debug) {
        print('ARObjectManager: Enabling transform gestures for node: $nodeId');
      }
      final result = await _channel.invokeMethod<bool>('enableTransformGestures', nodeId);
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in enableTransformGestures: $e');
      }
      return false;
    }
  }

  /// Disable transform gestures for a specific node
  Future<bool> disableTransformGestures(String nodeId) async {
    try {
      if (debug) {
        print('ARObjectManager: Disabling transform gestures for node: $nodeId');
      }
      final result = await _channel.invokeMethod<bool>('disableTransformGestures', nodeId);
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in disableTransformGestures: $e');
      }
      return false;
    }
  }

  /// Select a specific node in the transformation system
  Future<bool> selectNode(String nodeId) async {
    try {
      if (debug) {
        print('ARObjectManager: Selecting node: $nodeId');
      }
      final result = await _channel.invokeMethod<bool>('selectNode', nodeId);
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in selectNode: $e');
      }
      return false;
    }
  }

  /// Deselect all nodes in the transformation system
  Future<bool> deselectAllNodes() async {
    try {
      if (debug) {
        print('ARObjectManager: Deselecting all nodes');
      }
      final result = await _channel.invokeMethod<bool>('deselectAllNodes');
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in deselectAllNodes: $e');
      }
      return false;
    }
  }

  /// Moves a placed node to the floor or the ceiling (not to a wall: a wall
  /// node is placed by its anchor, see [ARNodePlacement.wall]).
  /// [worldY] is the world height of the surface it attaches to: the floor
  /// under the model's origin, or the ceiling above the model's top. The
  /// node keeps its horizontal position and rotation.
  Future<bool> setNodePlacement(String nodeId,
      {required ARNodePlacement placement, required double worldY}) async {
    try {
      final result = await _channel.invokeMethod<bool>('setNodePlacement', {
        'nodeId': nodeId,
        'placement': placement.name,
        'worldY': worldY,
      });
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in setNodePlacement: $e');
      }
      return false;
    }
  }

  /// Hangs a [ARNodePlacement.wall] node that was placed without a known wall
  /// on the wall plane detected where the camera sees the node, so it stays
  /// where it is on screen. False while there is no such wall or the user
  /// holds the node; ask again then.
  Future<bool> settleOnWall(String nodeId) async {
    try {
      final result =
          await _channel.invokeMethod<bool>('settleOnWall', {'nodeId': nodeId});
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in settleOnWall: $e');
      }
      return false;
    }
  }

  // =================================================================
  // Height-Locked Panning Methods
  // =================================================================

  /// Enable height-locked panning mode - objects will pan freely but stay at detected floor height
  /// [tolerance] - Height tolerance in meters (default: 0.05m = 5cm)
  Future<bool> enableHeightLockedPanning({double tolerance = 0.05}) async {
    try {
      if (debug) {
        print('ARObjectManager: Enabling height-locked panning with tolerance: ${tolerance}m');
      }
      final result = await _channel.invokeMethod<bool>('enableHeightLockedPanning', tolerance);
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in enableHeightLockedPanning: $e');
      }
      return false;
    }
  }

  /// Disable height-locked panning mode - return to normal ARCore plane-based panning
  Future<bool> disableHeightLockedPanning() async {
    try {
      if (debug) {
        print('ARObjectManager: Disabling height-locked panning');
      }
      final result = await _channel.invokeMethod<bool>('disableHeightLockedPanning');
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in disableHeightLockedPanning: $e');
      }
      return false;
    }
  }

  /// Set the floor height for a specific node (usually called automatically when object is placed)
  /// [nodeId] - The unique ID of the node
  /// [height] - The floor height in meters
  Future<bool> setNodeFloorHeight(String nodeId, double height) async {
    try {
      if (debug) {
        print('ARObjectManager: Setting floor height for node $nodeId: ${height}m');
      }
      final result = await _channel.invokeMethod<bool>('setNodeFloorHeight', {
        'nodeId': nodeId,
        'height': height,
      });
      return result ?? false;
    } catch (e) {
      if (debug) {
        print('Error in setNodeFloorHeight: $e');
      }
      return false;
    }
  }

  /// Get the stored floor height for a specific node
  /// [nodeId] - The unique ID of the node
  /// Returns the floor height in meters, or null if not found
  Future<double?> getNodeFloorHeight(String nodeId) async {
    try {
      if (debug) {
        print('ARObjectManager: Getting floor height for node: $nodeId');
      }
      final result = await _channel.invokeMethod<double?>('getNodeFloorHeight', nodeId);
      return result;
    } catch (e) {
      if (debug) {
        print('Error in getNodeFloorHeight: $e');
      }
      return null;
    }
  }
}
