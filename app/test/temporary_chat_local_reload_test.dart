import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> until(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready()) {
      if (watch.elapsed > const Duration(seconds: 7)) {
        fail('Local bridge did not settle');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  for (final scenario in ['warm', 'cold', 'lostAck', 'rotated']) {
    final uds =
        Platform.isMacOS || Platform.environment['GRASSBAG_UDS_TEST'] == '1';
    test('local ${uds ? "UDS" : "loopback"} first temporary send: $scenario',
        () async {
      SharedPreferences.setMockInitialValues({});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.disableAutoAppUpdateCheck = true;
      final previous = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = previous);
      final scratch = await Directory.systemTemp.createTemp('gb-ws-');
      addTearDown(() => scratch.delete(recursive: true));
      final node = await Process.start(
          'node',
          [
            'test/fixtures/temporary_reload.mjs',
            scratch.path,
            scenario,
            uds ? 'uds' : 'local'
          ],
          environment: {
            'HOME': scratch.path,
            'DSH_HOME': '${scratch.path}/dsh',
            'PATH': Platform.environment['PATH'] ?? ''
          },
          includeParentEnvironment: false);
      final notices = <Map>[];
      node.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.startsWith('{')) notices.add(jsonDecode(line) as Map);
      });
      final errors = StringBuffer();
      node.stderr.transform(utf8.decoder).listen(errors.write);
      addTearDown(() async {
        await node.stdin.close();
        final code = await node.exitCode.timeout(const Duration(seconds: 3),
            onTimeout: () {
          node.kill(ProcessSignal.sigkill);
          return -1;
        });
        expect(code, 0, reason: errors.toString());
      });
      Future<Map> message(String kind) async {
        await until(() => notices.any((n) => n['kind'] == kind));
        return notices.removeAt(notices.indexWhere((n) => n['kind'] == kind));
      }

      Future<Map> status() async {
        node.stdin.writeln('status');
        return message('status');
      }

      final info = await message('ready');
      final bridge =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('dev.grassbag/native');
      bridge.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'runtime.status') {
          return {
            'engineRunning': true,
            'engineState': 'running',
            'initialized': true,
            'bridgeSocketPath': uds ? '${scratch.path}/gb.sock' : '',
            'bridgeToken': 'local-fixture-token',
            'udsReady': uds,
            'bridgeReady': true,
            'bridgeHttpUrl': uds ? '' : 'http://127.0.0.1:${info["port"]}',
          };
        }
        return null;
      });
      addTearDown(() => bridge.setMockMethodCallHandler(channel, null));
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      await ctrl.refreshNativeStatus(forceFresh: true);
      await until(() =>
          ctrl.state.isDshConnected &&
          ctrl.state.liveCapabilities?.host.isLocalAndroid == true);
      expect(ctrl.state.activeHost.isLocal, true);
      await message('upgrade');
      ctrl.startTemporaryChat(announce: false);
      expect(await ctrl.sendPrompt('离线测试'), true,
          reason: ctrl.state.offlineUnsentNotice);
      expect(ctrl.state.activeSessionId, 'fixture-local');
      node.stdin.writeln('reload');
      final boot = await message('boot');
      expect(boot['changed'], true);
      expect(boot['adopted'], scenario != 'cold');
      await message('upgrade');
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (scenario == 'cold' || scenario == 'rotated') {
        await until(() => ctrl.state.activeSessionId == null);
        expect(ctrl.state.isTemporaryChat, true);
        expect(ctrl.getComposerDraftForActiveHost(), '离线测试');
        expect(ctrl.state.offlineUnsentNotice, contains('状态不明'));
      } else {
        expect(ctrl.state.activeSessionId, 'fixture-local',
            reason: ctrl.state.offlineUnsentNotice);
        final hot = await status();
        expect(hot['exists'], true);
        expect(hot['subscribed'], true);
        expect(ctrl.state.offlineUnsentNotice, isNull);
        expect(ctrl.state.turns.single.userMessage?.text, '离线测试');
        final stableKey = ctrl.state.turns.single.stableKey;
        node.stdin.writeln('startWithSnapshot');
        await message('started');
        await until(() => ctrl.state.turns.lastOrNull?.turnId == 'fixture-turn');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(ctrl.state.isStreaming, isTrue);
        expect(ctrl.state.turns.single.stableKey, stableKey);
        expect(ctrl.state.turns.single.userMessage?.text, '离线测试');
        node.stdin.writeln('reply');
        await message('replied');
        await until(() => !ctrl.state.isStreaming);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(ctrl.state.turns.single.stableKey, stableKey);
        expect(ctrl.state.turns.single.userMessage?.text, '离线测试');
        expect(ctrl.state.turns.single.combinedAssistantProse, contains('收到'));
      }
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(
          ctrl.state.sessions.where((s) => s.id == 'fixture-local'), isEmpty);
      ctrl.handleAppDetached();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final finalState = await status();
      expect(finalState['posts'], 1);
      expect(finalState['creations'], 1);
      expect(finalState['exists'], scenario == 'rotated');
      expect(ctrl.state.isTemporaryChat, false);
      expect(ctrl.state.turns, isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys()) {
        expect(prefs.get(k).toString(), isNot(contains('离线测试')));
      }
    }, skip: Platform.isWindows);
  }
}
