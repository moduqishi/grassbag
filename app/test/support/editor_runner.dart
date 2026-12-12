import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

/// Real platform-view creation, codec and lifecycle; only the OS is doubled.
class EditorRunner {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final channels = <MethodChannel>[];
  final editors = <MethodChannel>[];
  final pages = <MethodChannel>[];
  final frames = <Map>[];
  final pageFrames = <Map>[];
  final disposed = <String>{};
  bool reject = false;
  int version = 1, sequence = 0;
  Map get last => frames.last;

  void install() {
    messenger.setMockMethodCallHandler(
        const MethodChannel(gbSurfaceChannel),
        (call) async => {
              'version': 1,
              'editorVersion': version,
              'kinds': [for (final kind in GbElement.values) kind.name],
            });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        final type = args['viewType'];
        expect(type, anyOf(gbSurfaceChannel, gbEditorChannel));
        final channel = MethodChannel('$type/${args['id']}');
        channels.add(channel);
        final editor = type == gbEditorChannel;
        (editor ? editors : pages).add(channel);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'dispose') {
            disposed.add(channel.name);
            return null;
          }
          expect(call.method, 'apply');
          (editor ? frames : pageFrames).add(call.arguments as Map);
          return !reject;
        });
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      messenger.setMockMethodCallHandler(
          const MethodChannel(gbSurfaceChannel), null);
      for (final c in channels) {
        messenger.setMockMethodCallHandler(c, null);
      }
    });
  }

  Future<bool> _emit(MethodChannel channel, Map<String, Object?> event) async {
    final bytes = channel.codec.encodeMethodCall(MethodCall('event', event));
    final reply = Completer<bool>();
    await messenger.handlePlatformMessage(channel.name, bytes, (answer) {
      reply.complete(
          answer != null && channel.codec.decodeEnvelope(answer) == true);
    });
    return reply.future;
  }

  Future<bool> emit(String kind, Map<String, Object?> fields,
          {MethodChannel? channel}) =>
      _emit(channel ?? editors.last, {
        'kind': kind,
        'token': last['token'],
        'epoch': last['epoch'],
        'seq': ++sequence,
        ...fields,
      });

  Future<bool> edit(String text,
          {int? start,
          int? end,
          int mark = -1,
          int limit = -1,
          int? epoch,
          MethodChannel? channel}) =>
      emit(
          "edit",
          {
            'text': text,
            'start': start ?? text.length,
            'end': end ?? text.length,
            'mark': mark,
            'limit': limit,
            if (epoch != null) 'epoch': epoch
          },
          channel: channel);

  Future<bool> press(String id) => _emit(pages.last, {
        'version': 1,
        'token': pageFrames.last['token'],
        'revision': pageFrames.last['revision'],
        'seq': ++sequence,
        'event': 'press',
        'id': id,
        'value': null,
      });
}
