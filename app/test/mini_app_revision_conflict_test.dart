import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/mini_app_edit_scope.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id = 'focus-concurrent-edit';
const _original = '''
import { Text } from "scripting";
export default function App() { return <Text>four rounds</Text>; }
''';
const _manual = '''
import { Text } from "scripting";
export default function App() { return <Text>personal note, four rounds</Text>; }
''';
const _ai = '''
import { Text } from "scripting";
export default function App() { return <Text>six rounds</Text>; }
''';
const _brokenAi = '''
import { Text, Storage, useEffect } from "scripting";
export default function App() {
  useEffect(() => { Storage.getString("count"); }, []);
  return <Text>six rounds</Text>;
}
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final storage = GrassBagStorage.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.grassbag/native');
  late MiniAppReviewQueue reviews;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    storage.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(
          call.method, anyOf('miniapp.retireHome', 'miniapp.retireProgress'));
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    reviews = MiniAppReviewQueue();
    addTearDown(reviews.clear);
  });

  Future<GbMiniAppPackage> install() async {
    expect(
      await registry.saveIfCurrent(
        const GbMiniAppPackage(
          id: _id,
          name: 'Focus fixture',
          runtimeKind: GbMiniAppRuntimeKind.scripting,
          initialPage: 'home',
          pages: {},
          files: {'index.tsx': _original},
        ),
        revision: null,
      ),
      true,
    );
    await storage.saveMiniAppKv(_id, {'count': 2});
    return registry.findById(_id)!;
  }

  Future<Map<String, dynamic>> build(
    GbMiniAppPackage base, {
    String source = _ai,
    bool Function()? current,
  }) =>
      GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'build',
        payload: {
          'appId': base.id,
          'baseRevision': base.updatedAtMs,
          'files': {'index.tsx': source},
          'previewOnly': true,
        },
        editScope: MiniAppEditScope(
          request: '修改小程序为六轮，保留原数据。',
          full: true,
          readOnly: false,
          current: current ?? () => true,
          project: base,
        ),
        reviews: reviews,
        stillCurrent: current ?? () => true,
      );

  void expectConflict(Map<String, dynamic> result, {required bool readable}) {
    expect(result['ok'], false, reason: '$result');
    expect(result['saved'], false);
    expect(result['retryable'], false);
    expect(result['code'], 'revision_conflict');
    expect(result.containsKey('proposalId'), false);
    expect(result.containsKey('testReport'), false);
    expect(result.containsKey('revision'), false);
    if (readable) {
      expect(result['recovery'], {
        'tool': 'miniapp_inspect',
        'args': {'appId': _id},
      });
      expect(result['error'], contains('从头读取'));
    } else {
      expect(result.containsKey('recovery'), false);
      expect(result['error'], contains('不要重新创建'));
    }
  }

  const android = TargetPlatformVariant({TargetPlatform.android});

  for (final mode in ['passed', 'failed', 'removed', 'left']) {
    testWidgets(
      'a change during headless validation does not return a stale result ($mode)',
      (tester) async {
        final base = await install();
        var here = true;
        Map<String, dynamic>? reply;
        final pending = build(
          base,
          source: mode == 'failed' || mode == 'left' ? _brokenAi : _ai,
          current: () => here,
        ).then((result) => reply = result);

        // Enter the mounted headless runner without advancing its awaited
        // startup timer. The revision changes while that snapshot is in use.
        await tester.pump();
        expect(reply, isNull);
        if (mode == 'removed') {
          await registry.deleteCustomApp(_id);
        } else {
          expect(
            await registry.saveIfCurrent(
              base.copyWith(files: {'index.tsx': _manual}),
              revision: base.updatedAtMs,
            ),
            true,
          );
        }
        if (mode == 'left') here = false;
        await tester.pump(const Duration(milliseconds: 80));
        await tester.pump();
        await pending;
        reviews.clear();

        if (mode == 'left') {
          expect(reply?['ok'], false);
          expect(reply?['retryable'], false);
          expect(reply?.containsKey('testReport'), false);
          expect(reply?.containsKey('recovery'), false);
        } else {
          expectConflict(reply!, readable: mode != 'removed');
        }
        if (mode == 'removed') {
          expect(registry.findById(_id), isNull);
        } else {
          final current = registry.findById(_id)!;
          expect(current.updatedAtMs, greaterThan(base.updatedAtMs));
          expect(current.files['index.tsx'], _manual);
          expect(await storage.loadMiniAppKv(_id), {'count': 2});
        }
      },
      variant: android,
    );
  }

  test(
      'a different commit while approval is pending does not reuse that approval',
      () async {
    final base = await install();
    final draft = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      payload: {
        'appId': _id,
        'baseRevision': base.updatedAtMs,
        'previewOnly': true,
        'files': {'index.tsx': _ai},
      },
      reviews: reviews,
    );
    expect(draft['savePolicy'], 'review');
    final result = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      payload: {'proposalId': draft['proposalId']},
      reviews: reviews,
      approveBuild: (_) async {
        expect(
          await registry.saveIfCurrent(
            base.copyWith(files: {'index.tsx': _manual}),
            revision: base.updatedAtMs,
          ),
          true,
        );
        return true;
      },
    );
    expectConflict(result, readable: true);
    expect(registry.findById(_id)?.files['index.tsx'], _manual);
    expect(await storage.loadMiniAppKv(_id), {'count': 2});
    final reused = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      payload: {'proposalId': draft['proposalId']},
      reviews: reviews,
    );
    expect(reused['saved'], false);
    expect(reused.containsKey('recovery'), false);
  });

  test(
      'a current read gives the exact new source, not permission to replay an old edit',
      () async {
    final base = await install();
    expect(
      await registry.saveIfCurrent(
        base.copyWith(files: {'index.tsx': _manual}),
        revision: base.updatedAtMs,
      ),
      true,
    );
    final conflict = await build(base);
    expectConflict(conflict, readable: true);
    final recovery = Map<String, dynamic>.from(conflict['recovery'] as Map);
    final modelRead = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: (recovery['tool'] as String).substring('miniapp_'.length),
      payload: Map<String, dynamic>.from(recovery['args'] as Map),
    );
    final current = registry.findById(_id)!;
    expect(modelRead['app']['revision'], current.updatedAtMs);
    expect(modelRead['files']['index.tsx'], _manual);
    expect(await storage.loadMiniAppKv(_id), {'count': 2});
    expect(registry.customApps, hasLength(1));
  });
}
