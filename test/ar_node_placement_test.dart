import 'package:ar_flutter_plugin_2/datatypes/node_types.dart';
import 'package:ar_flutter_plugin_2/datatypes/tracking_pause.dart';
import 'package:ar_flutter_plugin_2/managers/ar_object_manager.dart';
import 'package:ar_flutter_plugin_2/managers/ar_session_manager.dart';
import 'package:ar_flutter_plugin_2/datatypes/config_planedetection.dart';
import 'package:ar_flutter_plugin_2/models/ar_node.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('a node is a floor node unless told otherwise', () {
    final node = ARNode(type: NodeType.webGLB, uri: 'https://x/m.glb');
    expect(node.toMap()['placement'], 'floor');
    expect(ARNode.fromMap(node.toMap()).placement, ARNodePlacement.floor);
  });

  test('a ceiling node says so on the channel and survives a round trip', () {
    final node = ARNode(
        type: NodeType.webGLB,
        uri: 'https://x/m.glb',
        placement: ARNodePlacement.ceiling);
    expect(node.toMap()['placement'], 'ceiling');
    expect(ARNode.fromMap(node.toMap()).placement, ARNodePlacement.ceiling);
  });

  test('a wall node says so on the channel and survives a round trip', () {
    final node = ARNode(
        type: NodeType.webGLB,
        uri: 'https://x/m.glb',
        placement: ARNodePlacement.wall);
    expect(node.toMap()['placement'], 'wall');
    expect(ARNode.fromMap(node.toMap()).placement, ARNodePlacement.wall);
  });

  test('an unknown placement reads as the floor', () {
    final map = ARNode(type: NodeType.webGLB, uri: 'https://x/m.glb').toMap()
      ..['placement'] = 'sky';
    expect(ARNode.fromMap(map).placement, ARNodePlacement.floor);
  });

  test('setNodePlacement sends the node, the placement and the height',
      () async {
    const channel = MethodChannel('arobjects_7');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final manager = ARObjectManager(7);
    final moved = await manager.setNodePlacement('node-1',
        placement: ARNodePlacement.ceiling, worldY: 1.25);

    expect(moved, isTrue);
    expect(calls.single.method, 'setNodePlacement');
    expect(calls.single.arguments,
        {'nodeId': 'node-1', 'placement': 'ceiling', 'worldY': 1.25});
  });

  test('setNodePlacement is false on a platform without it', () async {
    final manager = ARObjectManager(8);
    expect(
        await manager.setNodePlacement('node-1',
            placement: ARNodePlacement.floor, worldY: 0),
        isFalse);
  });

  test('settleOnWall sends the node and is false on a platform without it',
      () async {
    const channel = MethodChannel('arobjects_13');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(await ARObjectManager(13).settleOnWall('node-1'), isTrue);
    expect(calls.single.method, 'settleOnWall');
    expect(calls.single.arguments, {'nodeId': 'node-1'});
    expect(await ARObjectManager(14).settleOnWall('node-1'), isFalse);
  });

  test('getFloorHeight is the platform answer, null when there is none',
      () async {
    const channel = MethodChannel('arsession_9');
    double? answer = -1.31;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'getFloorHeight' ? answer : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final manager = ARSessionManager(
        9, _FakeContext(), PlaneDetectionConfig.horizontal);
    expect(await manager.getFloorHeight(), -1.31);
    answer = null;
    expect(await manager.getFloorHeight(), isNull);
  });

  test('setWallDepthSearch passes the switch and is false without support',
      () async {
    const channel = MethodChannel('arsession_15');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'setWallDepthSearch' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final manager = ARSessionManager(
        15, _FakeContext(), PlaneDetectionConfig.horizontalAndVertical);
    expect(await manager.setWallDepthSearch(true), isTrue);
    expect(calls.last.arguments, {'enable': true});
    messenger.setMockMethodCallHandler(channel, null);
    expect(await manager.setWallDepthSearch(true), isFalse);
  });

  test('findWall is the point and the unit normal the platform found',
      () async {
    const channel = MethodChannel('arsession_10');
    Object? answer = {
      'position': [0.5, 1.2, -2.0],
      'normal': [0.0, 0.0, 2.0],
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'findWall' ? answer : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final manager = ARSessionManager(
        10, _FakeContext(), PlaneDetectionConfig.horizontalAndVertical);
    final wall = await manager.findWall();
    expect(wall!.position, Vector3(0.5, 1.2, -2.0));
    expect(wall.normal, Vector3(0, 0, 1));

    answer = null;
    expect(await manager.findWall(), isNull);
    answer = {'position': [0.5, 1.2], 'normal': [0.0, 0.0, 1.0]};
    expect(await manager.findWall(), isNull);
    answer = {'position': [0.5, 1.2, -2.0], 'normal': [0.0, 0.0, 0.0]};
    expect(await manager.findWall(), isNull);
  });

  test('findWall is null on a platform without it', () async {
    final manager = ARSessionManager(
        11, _FakeContext(), PlaneDetectionConfig.horizontalAndVertical);
    expect(await manager.findWall(), isNull);
  });

  test('a tracking pause reaches the app with its reason, and its end as null',
      () async {
    final manager = ARSessionManager(
        12, _FakeContext(), PlaneDetectionConfig.horizontalAndVertical);
    final told = <ARTrackingPause?>[];
    manager.onTrackingPauseChanged = told.add;
    Future<void> platformSays(String? pause) =>
        messenger.handlePlatformMessage(
            'arsession_12',
            const StandardMethodCodec()
                .encodeMethodCall(MethodCall('onTrackingPauseChanged', pause)),
            (_) {});

    await platformSays('insufficientLight');
    await platformSays(null);
    await platformSays('somethingNewer');
    expect(told,
        [ARTrackingPause.insufficientLight, null, ARTrackingPause.other]);
  });
}

class _FakeContext extends Fake implements BuildContext {}
