import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _native = MethodChannel('dev.grassbag/native');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late GrassBagController controller;
  late List<MethodCall> pickers;

  late List<MethodCall> nativeCalls;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    controller = GrassBagController();
    pickers = [];
    nativeCalls = [];
    messenger.setMockMethodCallHandler(_native, (call) async {
      nativeCalls.add(call);
      if (call.method == 'ephemeral.clearTempFiles') {
        return {'ok': true};
      }
      if (!call.method.startsWith('picker.')) return null;
      pickers.add(call);
      return {
        'name': call.method == 'picker.takePhoto' ? 'synthetic.jpg' : 'synthetic.txt',
        'mimeType': call.method == 'picker.takePhoto' ? 'image/jpeg' : 'text/plain',
        'bytes': Uint8List.fromList([42]),
        'size': 1,
      };
    });
  });

  tearDown(() {
    controller.dispose();
    messenger.setMockMethodCallHandler(_native, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('temporary camera captures via isolated ephemeral cache and wipes on exit', () async {
    controller.startTemporaryChat(announce: false);
    await controller.pickComposerAttachment(source: 'camera');
    expect(pickers.single.method, 'picker.takePhoto');
    expect(pickers.single.arguments, {'temporary': true});
    expect(controller.state.pendingAttachments.single.name, 'synthetic.jpg');
    expect(controller.state.pendingAttachments.single.bytes, Uint8List.fromList([42]));

    controller.exitTemporaryChat(silent: true);
    expect(controller.state.pendingAttachments, isEmpty);
    expect(nativeCalls.any((c) => c.method == 'ephemeral.clearTempFiles'), isTrue);
  });

  test('ordinary camera still receives its exact attachment', () async {
    await controller.pickComposerAttachment(source: 'camera');
    expect(pickers.single.method, 'picker.takePhoto');
    expect(pickers.single.arguments, {'temporary': false});
    expect(controller.state.pendingAttachments.single.name, 'synthetic.jpg');
  });

  test('selecting a pre-existing local file still works in temporary composer', () async {
    controller.state = controller.state.copyWith(isTemporaryChat: true);
    await controller.pickComposerAttachment(source: 'file');
    expect(pickers.single.method, 'picker.pickFile');
    expect(controller.state.pendingAttachments.single.name, 'synthetic.txt');
  });
}
