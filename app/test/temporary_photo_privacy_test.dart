import 'dart:async';
import 'dart:typed_data' show BytesBuilder;
import 'package:grassbag/services/temporary_photo.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _native = MethodChannel('dev.grassbag/native');

// One flat gray component; two zero Huffman bits per 8×8 block.
// Bounded synthetic fixture; no external assets.
Uint8List _solidJpeg(int width, int height) {
  final bytes = BytesBuilder()..add([255, 216]);
  void segment(int type, List<int> payload) {
    final length = payload.length + 2;
    bytes
      ..add([255, type, length >> 8, length & 255])
      ..add(payload);
  }

  segment(219, [0, ...List<int>.filled(64, 1)]);
  segment(192, [
    8,
    height >> 8,
    height & 255,
    width >> 8,
    width & 255,
    1,
    1,
    0x11,
    0,
  ]);
  segment(196, [
    0,
    1,
    ...List<int>.filled(15, 0),
    0,
    16,
    1,
    ...List<int>.filled(15, 0),
    0,
  ]);
  segment(218, [1, 1, 0, 0, 63, 0]);
  final scanBits = 2 * ((width + 7) ~/ 8) * ((height + 7) ~/ 8);
  final scan = Uint8List((scanBits + 7) ~/ 8);
  if (scanBits % 8 != 0) scan.last = (1 << (8 - scanBits % 8)) - 1;
  bytes
    ..add(scan)
    ..add([255, 217]);
  return bytes.takeBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const events = MethodChannel('dev.grassbag/native_events');
  late GrassBagController controller;
  late List<MethodCall> pickers;
  late List<MethodCall> cleanups;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    messenger.setMockMethodCallHandler(events, (_) async => null);
    pickers = [];
    cleanups = [];
    messenger.setMockMethodCallHandler(_native, (call) async {
      if (call.method == 'ephemeral.clearTempFiles') {
        cleanups.add(call);
        return true;
      }
      if (!call.method.startsWith('picker.')) return null;
      pickers.add(call);
      if (call.method == 'picker.captureTemporaryPhoto') {
        final frame = _solidJpeg(8, 8);
        return {
          'ticket': call.arguments['ticket'],
          'bytes': Uint8List.fromList([
            0xff,
            0xd8,
            0xff,
            0xe1,
            0,
            10,
            ...'Exif GPS'.codeUnits,
            0xff,
            0xfe,
            0,
            6,
            ...'note'.codeUnits,
            ...frame.skip(2)
          ]),
          'name': 'must-not-survive.jpg'
        };
      }
      return {
        'name': call.method == 'picker.takePhoto'
            ? 'synthetic.jpg'
            : 'synthetic.txt',
        'mimeType':
            call.method == 'picker.takePhoto' ? 'image/jpeg' : 'text/plain',
        'bytes': Uint8List.fromList([42]),
        'size': 1,
      };
    });
    controller = GrassBagController();
  });

  tearDown(() {
    controller.dispose();
    messenger.setMockMethodCallHandler(events, null);
    messenger.setMockMethodCallHandler(_native, null);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test(
        '$platform temporary camera receives only upright metadata-free private bytes',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      controller.startTemporaryChat(announce: false);
      await controller.pickComposerAttachment(source: 'camera');
      final call = pickers.single;
      expect(call.method, 'picker.captureTemporaryPhoto');
      expect((call.arguments as Map).keys, ['ticket']);
      final photo = controller.state.pendingAttachments.single;
      expect(photo.name, 'photo.jpg');
      expect(photo.mimeType, 'image/jpeg');
      expect(photo.bytes, orderedEquals(_solidJpeg(8, 8)));
      expect(photo.sizeBytes, photo.bytes!.length);
      final beforeExit = cleanups.length;
      controller.exitTemporaryChat(silent: true);
      expect(controller.state.pendingAttachments, isEmpty);
      expect(cleanups.length, greaterThan(beforeExit));
    });

    for (final problem in [
      'wrong ticket',
      'malformed',
      'denied',
      'missing method',
      'cancelled'
    ]) {
      test('$platform private camera $problem never opens the ordinary picker',
          () async {
        debugDefaultTargetPlatformOverride = platform;
        controller.startTemporaryChat(announce: false);
        messenger.setMockMethodCallHandler(_native, (call) async {
          if (!call.method.startsWith('picker.')) return null;
          pickers.add(call);
          if (problem == 'missing method') throw MissingPluginException();
          if (problem == 'cancelled') return null;
          if (problem == 'denied') {
            return {'error': 'sensitive native exception'};
          }
          return {
            'ticket':
                problem == 'wrong ticket' ? 'other' : call.arguments['ticket'],
            'bytes': problem == 'malformed' ? Uint8List(2) : _solidJpeg(8, 8)
          };
        });
        await controller.pickComposerAttachment(source: 'camera');
        expect(pickers.single.method, 'picker.captureTemporaryPhoto');
        expect(controller.state.pendingAttachments, isEmpty);
        if (problem != 'cancelled') {
          expect(controller.state.toast?.text, contains('拍照失败'));
          expect(controller.state.toast?.text, isNot(contains('sensitive')));
        }
      });
    }

    for (final change in ['exit', 'generation', 'session', 'host']) {
      test(
          '$platform private camera cancels on $change and rejects a delayed result',
          () async {
        debugDefaultTargetPlatformOverride = platform;
        controller.startTemporaryChat(announce: false);
        controller.state =
            controller.state.copyWith(activeSessionId: 'synthetic');
        final reply = Completer<Map<String, Object?>>();
        final start = Completer<void>();
        messenger.setMockMethodCallHandler(_native, (call) async {
          if (!call.method.startsWith('picker.')) return null;
          pickers.add(call);
          if (call.method == 'picker.captureTemporaryPhoto') {
            start.complete();
            return reply.future;
          }
          return true;
        });
        final pending = controller.pickComposerAttachment(source: 'camera');
        await start.future.timeout(const Duration(seconds: 2), onTimeout: () {
          fail('Private camera request never reached its native entry');
        });
        await controller.pickComposerAttachment(source: 'camera');
        expect(pickers.length, 1);
        final ticket = pickers.first.arguments['ticket'];
        switch (change) {
          case 'host':
            controller.state = controller.state.copyWith(activeHostId: 'other');
            break;
          case 'session':
            controller.state =
                controller.state.copyWith(activeSessionId: 'other');
            break;
          case 'generation':
            controller.state = controller.state.copyWith(
                sessionRenderGen: controller.state.sessionRenderGen + 1);
            break;
          default:
            controller.exitTemporaryChat(silent: true);
        }
        reply.complete({'ticket': ticket, 'bytes': _solidJpeg(8, 8)});
        await pending;
        expect(pickers.map((c) => c.method),
            ['picker.captureTemporaryPhoto', 'picker.cancelTemporaryPhoto']);
        expect(pickers.last.arguments, {'ticket': ticket});
        expect(controller.state.pendingAttachments, isEmpty);
      });
    }
  }

  for (final reason in ['permission_denied', 'no_camera']) {
    test('temporary camera explains a local capability failure: $reason',
        () async {
      controller.startTemporaryChat(announce: false);
      messenger.setMockMethodCallHandler(_native, (call) async {
        if (call.method != 'picker.captureTemporaryPhoto') return null;
        return {'error': reason};
      });
      await controller.pickComposerAttachment(source: 'camera');
      expect(controller.state.pendingAttachments, isEmpty);
      expect(controller.state.toast?.text,
          contains(reason == 'no_camera' ? '没有可用摄像头' : '相机未授权'));
    });
  }

  test(
      'temporary JPEG rejects oversized geometry, unsupported frames and trailing data',
      () {
    final valid = _solidJpeg(8, 8);
    expect(privateCameraJpeg(_solidJpeg(2049, 8)), isNull);
    expect(privateCameraJpeg(Uint8List.fromList([...valid, 99])), isNull);
    expect(
        privateCameraJpeg(Uint8List.fromList(
            [0xff, 0xd8, 0xff, 0xe1, 0xff, 0xff, 0xff, 0xd9])),
        isNull);
    for (var n = 0; n < valid.length; n++) {
      expect(privateCameraJpeg(Uint8List.sublistView(valid, 0, n)), isNull);
    }
  });

  for (final source in ['file', 'gallery']) {
    test('temporary $source is not attached to a different session', () async {
      controller.startTemporaryChat(announce: false);
      controller.state = controller.state.copyWith(activeSessionId: 'first');
      final reply = Completer<Map<String, Object?>>();
      final start = Completer<void>();
      messenger.setMockMethodCallHandler(_native, (call) async {
        if (call.method != 'picker.pickFile') return null;
        start.complete();
        return reply.future;
      });
      final pending = controller.pickComposerAttachment(source: source);
      await start.future.timeout(const Duration(seconds: 2));
      controller.state = controller.state.copyWith(activeSessionId: 'second');
      reply.complete({
        'name': 'first.jpg',
        'mimeType': 'image/jpeg',
        'bytes': _solidJpeg(8, 8),
        'size': _solidJpeg(8, 8).length,
      });
      await pending;
      expect(controller.state.pendingAttachments, isEmpty);
    });
  }

  test('iOS ordinary camera still receives its exact attachment', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await controller.pickComposerAttachment(source: 'camera');
    expect(pickers.single.method, 'picker.takePhoto');
    expect(pickers.single.arguments, {'temporary': false});
    expect(controller.state.pendingAttachments.single.name, 'synthetic.jpg');
  });

  test('old iOS capture cannot retire or attach to a reopened temporary room',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    controller.startTemporaryChat(announce: false);
    final oldReply = Completer<Map<String, Object?>>();
    final newReply = Completer<Map<String, Object?>>();
    final oldStarted = Completer<String>();
    final newStarted = Completer<String>();
    messenger.setMockMethodCallHandler(_native, (call) async {
      if (call.method == 'ephemeral.clearTempFiles') {
        cleanups.add(call);
        return true;
      }
      if (!call.method.startsWith('picker.')) return null;
      pickers.add(call);
      if (call.method == 'picker.cancelTemporaryPhoto') return true;
      if (call.method != 'picker.captureTemporaryPhoto') {
        fail('Temporary camera used ${call.method}');
      }
      final ticket = (call.arguments as Map)['ticket'] as String;
      if (!oldStarted.isCompleted) {
        oldStarted.complete(ticket);
        return oldReply.future;
      }
      newStarted.complete(ticket);
      return newReply.future;
    });
    final pendingOld = controller.pickComposerAttachment(source: 'camera');
    final oldTicket =
        await oldStarted.future.timeout(const Duration(seconds: 2));
    controller.exitTemporaryChat(silent: true);
    controller.startTemporaryChat(announce: false);
    final pendingNew = controller.pickComposerAttachment(source: 'camera');
    final newTicket =
        await newStarted.future.timeout(const Duration(seconds: 2));
    expect(newTicket, isNot(oldTicket));
    final cleanupsBeforeLateReply = cleanups.length;
    oldReply.complete({'ticket': oldTicket, 'bytes': _solidJpeg(16, 16)});
    await pendingOld;
    expect(controller.state.pendingAttachments, isEmpty);
    expect(cleanups, hasLength(cleanupsBeforeLateReply));
    await controller.pickComposerAttachment(source: 'camera');
    expect(pickers.map((c) => c.method), [
      'picker.captureTemporaryPhoto',
      'picker.cancelTemporaryPhoto',
      'picker.captureTemporaryPhoto',
    ]);
    expect(pickers[1].arguments, {'ticket': oldTicket});
    newReply.complete({'ticket': newTicket, 'bytes': _solidJpeg(8, 8)});
    await pendingNew;
    expect(controller.state.pendingAttachments.single.bytes,
        orderedEquals(_solidJpeg(8, 8)));
  });

  test('ordinary camera still receives its exact attachment', () async {
    await controller.pickComposerAttachment(source: 'camera');
    expect(pickers.single.method, 'picker.takePhoto');
    expect(pickers.single.arguments, {'temporary': false});
    expect(controller.state.pendingAttachments.single.name, 'synthetic.jpg');
  });

  test('selecting a pre-existing local file still works in temporary composer',
      () async {
    controller.state = controller.state.copyWith(isTemporaryChat: true);
    await controller.pickComposerAttachment(source: 'file');
    expect(pickers.single.method, 'picker.pickFile');
    expect(controller.state.pendingAttachments.single.name, 'synthetic.txt');
  });
}
