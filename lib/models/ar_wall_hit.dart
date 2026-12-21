import 'package:vector_math/vector_math_64.dart';

/// A wall the camera looks at: a point on it and its normal, level and
/// pointing from the wall into the room.
class ARWallHit {
  const ARWallHit({required this.position, required this.normal});

  final Vector3 position;
  final Vector3 normal;

  /// Null unless [map] holds a position and a normal of three numbers each.
  static ARWallHit? fromMap(Map<dynamic, dynamic>? map) {
    final position = _vector(map?['position']);
    final normal = _vector(map?['normal']);
    if (position == null || normal == null || normal.length < 1e-6) return null;
    return ARWallHit(position: position, normal: normal.normalized());
  }

  static Vector3? _vector(Object? value) {
    if (value is! List || value.length != 3) return null;
    if (value.any((v) => v is! num)) return null;
    return Vector3(
      (value[0] as num).toDouble(),
      (value[1] as num).toDouble(),
      (value[2] as num).toDouble(),
    );
  }
}
