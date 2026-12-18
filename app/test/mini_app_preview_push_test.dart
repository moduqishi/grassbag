import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
  });

  tearDown(() {
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
  });

  test('preview_push renders transiently without mutating registry or persisted storage', () async {
    const src = '''
import { NavigationStack, VStack, Text, Button, Storage } from "scripting";
export default function App() {
  const hits = (Storage.get("hits") || 0) + 1;
  Storage.set("hits", hits);
  console.warn("preview-warn-" + hits);
  return (
    <NavigationStack navigationTitle="热预览演示">
      <VStack spacing={12}>
        <Text>{"第 " + hits + " 次渲染"}</Text>
        <Button title="点击" action={() => {}} />
      </VStack>
    </NavigationStack>
  );
}
''';

    final res = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'preview_push',
      payload: <String, dynamic>{
        'previewSessionId': 'session-alpha',
        'files': <String, String>{'index.tsx': src},
        'captureTelemetry': true,
      },
    );

    expect(res['ok'], isTrue);
    expect(res['previewSessionId'], 'session-alpha');
    expect(res['previewActive'], isTrue);
    expect(res['transient'], isTrue);
    expect(res['renderMs'], isA<int>());
    expect(res['errors'], isEmpty);
    expect(res['layoutWarnings'], isA<List<Object?>>());
    expect(res['uiOutline'], contains('热预览演示'));
    expect(res['uiOutline'], contains('第 1 次渲染'));
    final logs = res['consoleLogs'] as List<dynamic>;
    expect(logs.length, 1);
    expect((logs.first as Map)['level'], 'warn');
    expect((logs.first as Map)['message'], 'preview-warn-1');

    // Never registered in official GbMiniAppRegistry
    expect(GbMiniAppRegistry.instance.customApps, isEmpty);
    expect(
      GbMiniAppRegistry.instance.findById('__transient_preview__session-alpha'),
      isNull,
    );
    // Never persisted to GrassBagStorage / SharedPreferences
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.contains('session-alpha')), isEmpty);
  });

  test('transient preview storage persists across pushes, resets on resetStorage, and LRU evicts at 8 sessions', () async {
    const src = '''
import { Text, Storage } from "scripting";
export default function App() {
  const n = (Storage.get("counter") || 0) + 1;
  Storage.set("counter", n);
  return <Text>{"count=" + n}</Text>;
}
''';

    // Push #1 -> count=1
    final r1 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'sess-keep',
      'files': <String, String>{'index.tsx': src},
    });
    expect(r1['ok'], isTrue);
    expect(r1['uiOutline'], contains('count=1'));

    // Push #2 same session -> count=2 (preserved in memory)
    final r2 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'sess-keep',
      'files': <String, String>{'index.tsx': src},
    });
    expect(r2['ok'], isTrue);
    expect(r2['uiOutline'], contains('count=2'));
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('sess-keep')?['counter'], 2);

    // Push #3 with resetStorage=true -> resets to count=1
    final r3 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'sess-keep',
      'files': <String, String>{'index.tsx': src},
      'resetStorage': true,
    });
    expect(r3['ok'], isTrue);
    expect(r3['uiOutline'], contains('count=1'));

    // Explicit clear session removes stored state
    GbMiniAppTestRunner.clearTransientPreviewSession('sess-keep');
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('sess-keep'), isNull);

    // LRU cap = 8: create 10 sessions, touch s0 before overflow so s0 stays and s1/s2 evict
    for (var i = 0; i < 8; i++) {
      await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
        'previewSessionId': 'lru-$i',
        'files': <String, String>{'index.tsx': src},
      });
    }
    expect(GbMiniAppTestRunner.transientPreviewSessionCount, 8);
    // Touch lru-0 to promote it to MRU
    await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'lru-0',
      'files': <String, String>{'index.tsx': src},
    });
    // Add 2 more sessions -> lru-1 and lru-2 should be evicted, lru-0 stays
    await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'lru-8',
      'files': <String, String>{'index.tsx': src},
    });
    await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'lru-9',
      'files': <String, String>{'index.tsx': src},
    });
    expect(GbMiniAppTestRunner.transientPreviewSessionCount, 8);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('lru-0')?['counter'], 2);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('lru-1'), isNull);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('lru-2'), isNull);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('lru-9')?['counter'], 1);
  });

  test('restrictedPreview blocks high-risk APIs, emits layoutWarnings, and caps consoleLogs at 30', () async {
    const src = '''
import { Section, Card, Text, WebView } from "scripting";
export default function App() {
  for (let i = 0; i < 45; i++) {
    console.log("line-" + i);
  }
  const hasFetch = typeof fetch !== "undefined";
  const hasKeychain = typeof Keychain !== "undefined";
  const hasFileManager = typeof FileManager !== "undefined";
  return (
    <Section header="Sandbox">
      <Card>
        <Text>{"unsafe=" + hasFetch + "," + hasKeychain + "," + hasFileManager}</Text>
        <WebView url="https://example.com" />
      </Card>
    </Section>
  );
}
''';

    final res = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'sandbox-check',
      'files': <String, String>{'index.tsx': src},
    });
    expect(res['ok'], isTrue);
    expect(res['uiOutline'], contains('unsafe=false,false,false'));
    final logs = res['consoleLogs'] as List<dynamic>;
    expect(logs.length, 30);
    expect((logs.first as Map)['message'], 'line-15');
    expect((logs.last as Map)['message'], 'line-44');
    final warnings = (res['layoutWarnings'] as List<dynamic>).cast<String>();
    expect(warnings.any((w) => w.contains('WebView')), isTrue);
    expect(warnings.any((w) => w.contains('Card')), isTrue);
  });

  test('invalid previewSessionId, empty files, and syntax errors fail cleanly', () async {
    final badId = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': '../bad',
      'files': <String, String>{'index.tsx': 'export default function App() { return null; }'},
    });
    expect(badId['ok'], isFalse);
    expect(badId['code'], 'invalid_preview_session_id');
    expect(badId['previewActive'], isFalse);
    expect(badId['transient'], isTrue);

    final empty = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'valid-id',
      'files': <String, String>{},
    });
    expect(empty['ok'], isFalse);
    expect(empty['code'], 'invalid_files');

    final broken = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'valid-id-2',
      'files': <String, String>{'index.tsx': 'export default function Broken( {'},
    });
    expect(broken['ok'], isFalse);
    expect(broken['code'], 'syntax_error');
    expect((broken['errors'] as List<dynamic>).isNotEmpty, isTrue);
  });

  test('MiniAppToolAccess accepts both protocol 2 and protocol 3', () {
    final v2 = MiniAppToolAccess.fromResponse(<String, dynamic>{
      'ok': true,
      'capabilities': <String, dynamic>{
        'protocol': 2,
        'ready': true,
        'tools': <String>['miniapp_list', 'miniapp_build', 'miniapp_inspect'],
      },
    });
    expect(v2.canBuild, isTrue);
    expect(v2.canHotPreview, isFalse);

    final v3 = MiniAppToolAccess.fromResponse(<String, dynamic>{
      'ok': true,
      'capabilities': <String, dynamic>{
        'protocol': 3,
        'ready': true,
        'tools': <String>[
          'miniapp_list',
          'miniapp_build',
          'miniapp_inspect',
          'miniapp_preview_push',
        ],
      },
    });
    expect(v3.canBuild, isTrue);
    expect(v3.canHotPreview, isTrue);
  });
}
