import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const native = MethodChannel('dev.grassbag/native');
const actorFile = '旅行助手.md';
const actorText = '只推荐安静的景点。';

/// Test-owned, in-memory host. Real GrassBag and gbridge controllers still do
/// the handshake, HTTP writes, file encoding, refresh, detail and selection.
class _Host {
  final catalog = <String, Map<String, dynamic>>{
    'standard': {
      'id': 'standard',
      'name': '标准模式',
      'source': 'builtin',
      'enabled': true
    },
  };
  final writes = <String>[];
  final selections = <String>[];
  final sockets = <WebSocket>[];
  String? imported;
  int reads = 0;
  bool reject = false;
  late HttpServer server;
  String get address => 'http://127.0.0.1:${server.port}';

  Future<void> start(bool local) async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path.replaceFirst('/gbridge/v1/', '');
      if (path == 'stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.listen((raw) {
          if (jsonDecode(raw.toString())['op'] == 'hello') {
            ws.add(jsonEncode({
              'op': 'welcome',
              'v': 1,
              'bootId': 'presets',
              'currentSeq': 1,
              'resumed': false,
              'replayedCount': 0,
              'heartbeatMs': 30000,
              'pendingInteractions': []
            }));
          }
        });
        return;
      }
      if (req.uri.path == '/' && req.uri.queryParameters['token'] == 'test') {
        req.response
          ..statusCode = 303
          ..headers.set('set-cookie',
              'gbridge-lan-auth-${server.port}=test; Path=/; HttpOnly')
          ..headers.set('location', '/');
        await req.response.close();
        return;
      }
      final String raw;
      try {
        raw = await utf8.decoder.bind(req).join();
      } on HttpException {
        // The app can cancel a background miniapp catalog sync on disconnect.
        // Never swallow truncation of a preset request under test.
        if (path != 'miniapps/catalog') rethrow;
        return;
      }
      final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw);
      var out = <String, dynamic>{'ok': true};
      if (path == 'capabilities') {
        out = {
          'v': 1,
          'bridgeVersion': '0.2.5',
          'dshVersion': '0.3.0-rc.2',
          'bootId': 'presets',
          'host': {
            'name': local ? '本机' : '电脑',
            'platform': local ? 'android' : 'darwin',
            'arch': 'arm64',
            'isLocalAndroid': local
          },
          'transport': {
            'wsPath': '/gbridge/v1/stream',
            'coalesceMs': 16,
            'replayCapacity': 200
          },
          'domains': {
            'chat': {
              'ok': true,
              'features': ['turns']
            },
            'settings': {
              'ok': true,
              'features': ['models']
            }
          },
        };
      } else if (path == 'sessions') {
        out = {'sessions': []};
      } else if (path == 'presets' && req.method == 'GET') {
        reads++;
        out = {
          'presets': catalog.values.toList(),
          'selectedDefault': 'standard'
        };
      } else if ((path == 'presets/import' || path == 'presets') &&
          req.method == 'POST') {
        writes.add(path);
        if (reject) {
          req.response.statusCode = 409;
          out = {
            'error': {'code': 'preset/conflict', 'message': '同名预设已存在'}
          };
        } else {
          final file = path == 'presets/import';
          if (file) {
            imported = utf8.decode(base64Decode(body['dataBase64'] as String));
          }
          final id = file ? 'travel' : body['id'] as String;
          final preset = <String, dynamic>{
            'id': id,
            'name': file ? '旅行助手' : body['name'],
            'source': 'local',
            'enabled': true,
            'editable': true,
            'managedByGrassbag': true,
            'personaPrefix': file ? imported : body['personaPrefix'],
          };
          catalog[id] = preset;
          out = {'ok': true, 'preset': preset, 'restartRequired': false};
        }
      } else if (path == 'presets/select') {
        final id = body['id'] as String;
        selections.add(id);
        out = {'ok': true, 'agentPreset': id};
      } else if (path.startsWith('presets/')) {
        out = {'preset': catalog[Uri.decodeComponent(path.substring(8))]};
      }
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(out));
      await req.response.close();
    });
  }

  Future<void> close() async {
    for (final ws in sockets) {
      unawaited(ws.close());
    }
    await server.close(force: true);
  }
}

Widget manager(ProviderContainer container, Key key) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        key: key,
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: const PresetsManagerPage(),
      ),
    );

Future<void> frame(WidgetTester t) async {
  await t.pump();
  await t
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
  await t.pump(const Duration(milliseconds: 240));
  await t.pump(const Duration(milliseconds: 350));
}

Future<void> waitFor(
    WidgetTester t, bool Function() condition, String why) async {
  for (var i = 0; i < 30 && !condition(); i++) {
    await frame(t);
  }
  expect(condition(), isTrue, reason: why);
}

Future<void> tap(WidgetTester t, Finder f) async {
  expect(f, findsOneWidget);
  await t.ensureVisible(f);
  await t.pump(const Duration(milliseconds: 180));
  await t.tap(f);
  await frame(t);
  await frame(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final local in [true, false]) {
    testWidgets(
        'Android ${local ? 'local' : 'paired'}: create and import persist on host, reopen and select',
        (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.reset);
      final previous = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = previous);
      GrassBagController.allowLoopbackRemoteForTest = true;
      final host = _Host();
      await t.runAsync(() => host.start(local));
      addTearDown(host.close);
      final messenger = t.binding.defaultBinaryMessenger;
      const events = MethodChannel('dev.grassbag/native_events');
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(events, null));
      messenger.setMockMethodCallHandler(native, (call) async {
        if (call.method == 'runtime.status') {
          return {
            'initialized': true,
            'engineRunning': true,
            'engineState': 'running',
            'bridgeReady': true,
            'bridgeHttpUrl': host.address,
            'bridgeToken': 'test',
            'udsReady': false
          };
        }
        if (call.method == 'picker.pickFile') {
          return {
            'name': actorFile,
            'mimeType': 'text/markdown',
            'bytes': Uint8List.fromList(utf8.encode(actorText))
          };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final ctrl = c.read(appProvider.notifier);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      await t.runAsync(() async {
        if (local) {
          await ctrl.refreshNativeStatus(forceFresh: true);
        } else {
          final result = await ctrl
              .connectRemoteInput('${host.address}/?token=test&name=Demo');
          expect(result.connected, isTrue,
              reason: result.diagnosis.kind.toString());
        }
      });
      await waitFor(
          t,
          () => ctrl.state.connectionPhase == ConnectionPhase.connected,
          'handshake ${ctrl.state.connectionPhase}');
      expect(ctrl.state.activeHost.isLocal, local);
      expect(ctrl.liveClient?.isVanillaDirect, isFalse);
      await t.pumpWidget(manager(c, UniqueKey()));
      await frame(t);
      await tap(t, find.text('新建预设'));
      expect(find.text('新建本地预设'), findsOneWidget);
      await t.enterText(find.byType(EditableText).first, 'Writer');
      await tap(t, find.text('创建并启用预设'));
      await waitFor(t, () => find.text('新建本地预设').evaluate().isEmpty,
          'create: ${host.writes}, selections: ${host.selections}');
      expect(host.writes, ['presets']);
      expect(host.selections, ['writer']);
      expect(find.text('Writer'), findsOneWidget);
      await tap(t, find.text('导入本地预设'));
      await tap(t, find.text('点击选择本地预设文件'));
      expect(find.text(actorFile), findsOneWidget);
      host.reject = true;
      await tap(t, find.text('立即导入预设'));
      await waitFor(t, () => host.writes.length == 2, 'server rejection');
      expect(host.catalog.length, 2);
      expect(find.text(actorFile), findsOneWidget);
      expect(ctrl.state.presets.map((p) => p.id), contains('writer'));
      host.reject = false;
      await tap(t, find.text('立即导入预设'));
      await waitFor(t, () => find.text('立即导入预设').evaluate().isEmpty,
          'successful import: ${host.writes}');
      expect(host.imported, actorText);
      expect(host.writes, ['presets', 'presets/import', 'presets/import']);
      final before = host.reads;
      await t.pumpWidget(manager(c, UniqueKey()));
      await waitFor(t, () => host.reads > before, 'reopen reloads the catalog');
      await frame(t);
      for (final (name, id) in [('Writer', 'writer'), ('旅行助手', 'travel')]) {
        await tap(t, find.text(name));
        await tap(t, find.text('应用于当前会话'));
        await waitFor(t, () => host.selections.last == id, 'select $id');
        expect(ctrl.state.activePresetId, id);
      }
      expect(host.selections, ['writer', 'writer', 'travel']);
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
      await t.pump();
      await t.pump(const Duration(seconds: 6));
    });
  }
}
