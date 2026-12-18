import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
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
    GbMiniAppTestRunner.setTransientPreviewClockForTest(null);
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
  });

  tearDown(() {
    GbMiniAppTestRunner.setTransientPreviewClockForTest(null);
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

  test('runTransientPreviewPush deep-copies and merges payload["theme"] into transientPkg.scriptingMeta["theme"]', () async {
    const src = '''
import { VStack, Text } from "scripting";
export default function App() {
  const th = Script.metadata.theme || {};
  return (
    <VStack>
      <Text>{th.preset + ":" + th.accentColor}</Text>
      <Text>{"surf=" + (th.light && th.light.surface)}</Text>
    </VStack>
  );
}
''';

    final callerTheme = <String, dynamic>{
      'accentColor': '#B85D3B',
      'colorScheme': 'dark',
      'light': <String, dynamic>{
        'surface': '#FAF8F5',
      },
    };

    final res = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'theme-merge-sess',
      'files': <String, String>{
        'script.json': '''
{
  "name": "主题热预览",
  "theme": {
    "preset": "editorial",
    "accentColor": "#112233",
    "light": {
      "surface": "#FFFFFF",
      "ink": "#1A1A1A"
    }
  }
}
''',
        'index.tsx': src,
      },
      'theme': callerTheme,
    });

    expect(res['ok'], isTrue);
    expect(res['uiOutline'], contains('editorial:#B85D3B'));
    expect(res['uiOutline'], contains('surf=#FAF8F5'));

    // Mutate caller's map after push to prove deep-copy isolation
    callerTheme['accentColor'] = '#000000';
    (callerTheme['light'] as Map<String, dynamic>)['surface'] = '#000000';

    final pkg = GbMiniAppTestRunner.debugLastTransientPreviewPackage;
    expect(pkg, isNotNull);
    final mergedTheme = pkg!.scriptingMeta['theme'] as Map<String, dynamic>;
    expect(mergedTheme['preset'], 'editorial');
    expect(mergedTheme['accentColor'], '#B85D3B');
    expect(mergedTheme['colorScheme'], 'dark');
    final mergedLight = mergedTheme['light'] as Map<String, dynamic>;
    expect(mergedLight['surface'], '#FAF8F5');
    expect(mergedLight['ink'], '#1A1A1A');
    expect(pkg.theme, isNotNull);
    expect(pkg.theme!.preset, MiniAppThemePreset.editorial);
    expect(pkg.theme!.accentColor, '#B85D3B');
    expect(pkg.theme!.colorScheme, MiniAppColorSchemePreference.dark);

    // Non-Map payload['theme'] is safely ignored without throwing
    final ignoredRes = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'theme-invalid-ignored',
      'files': <String, String>{'index.tsx': src},
      'theme': 'not-a-map',
    });
    expect(ignoredRes['ok'], isTrue);
    expect(GbMiniAppTestRunner.debugLastTransientPreviewPackage?.scriptingMeta['theme'], isNull);
  });

  test('transient preview storage enforces 512 KiB per-session byte budget with explicit diagnostic error', () async {
    // 1. Write 300 KiB -> succeeds
    const writeOkSrc = '''
import { Text, Storage } from "scripting";
export default function App() {
  const chunk = "a".repeat(1000).repeat(308);
  const ok = Storage.set("chunkA", chunk);
  return <Text>{"okA=" + ok}</Text>;
}
''';
    final r1 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'quota-sess',
      'files': <String, String>{'index.tsx': writeOkSrc},
    });
    expect(r1['ok'], isTrue);
    expect(r1['uiOutline'], contains('okA=true'));
    expect(
      GbMiniAppTestRunner.debugTransientPreviewStorageBytes('quota-sess'),
      greaterThan(300 * 1024),
    );

    // 2. Write another 300 KiB -> exceeds 512 KiB budget, gracefully refused with clear diagnostic error
    const writeOverSrc = '''
import { Text, Storage } from "scripting";
export default function App() {
  const chunk = "b".repeat(1000).repeat(308);
  const ok = Storage.set("chunkB", chunk);
  return <Text>{"okB=" + ok}</Text>;
}
''';
    final r2 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'quota-sess',
      'files': <String, String>{'index.tsx': writeOverSrc},
    });
    expect(r2['ok'], isFalse);
    expect(r2['uiOutline'], contains('okB=false'));
    final errs = (r2['errors'] as List<dynamic>).cast<String>();
    expect(errs, isNotEmpty);
    expect(errs.any((e) => e.contains('512 KiB') && e.contains('chunkB')), isTrue);

    // Existing key remains intact and rejected key was not persisted
    final snap = GbMiniAppTestRunner.debugTransientPreviewStorage('quota-sess');
    expect(snap, isNotNull);
    expect(snap!.containsKey('chunkA'), isTrue);
    expect(snap.containsKey('chunkB'), isFalse);

    // 3. Removing chunkA frees budget so chunkB succeeds cleanly
    const freeAndWriteSrc = '''
import { Text, Storage } from "scripting";
export default function App() {
  Storage.remove("chunkA");
  const ok = Storage.set("chunkB", "b".repeat(1000).repeat(308));
  return <Text>{"freedB=" + ok}</Text>;
}
''';
    final r3 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'quota-sess',
      'files': <String, String>{'index.tsx': freeAndWriteSrc},
    });
    expect(r3['ok'], isTrue);
    expect(r3['uiOutline'], contains('freedB=true'));
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('quota-sess')?.containsKey('chunkB'), isTrue);
  });

  test('transient preview storage lazily evicts idle sessions after 15-minute TTL using injectable clock', () async {
    var fakeNow = DateTime.utc(2026, 12, 19, 10, 0, 0);
    GbMiniAppTestRunner.setTransientPreviewClockForTest(() => fakeNow);

    const src = '''
import { Text, Storage } from "scripting";
export default function App() {
  const n = (Storage.get("hits") || 0) + 1;
  Storage.set("hits", n);
  return <Text>{"hits=" + n}</Text>;
}
''';

    // T0: create session ttl-a -> hits=1
    final r1 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'ttl-a',
      'files': <String, String>{'index.tsx': src},
    });
    expect(r1['ok'], isTrue);
    expect(r1['uiOutline'], contains('hits=1'));

    // T0 + 14m (within 15m TTL): session stays alive and refreshes access timestamp
    fakeNow = fakeNow.add(const Duration(minutes: 14));
    final r2 = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'ttl-a',
      'files': <String, String>{'index.tsx': src},
    });
    expect(r2['ok'], isTrue);
    expect(r2['uiOutline'], contains('hits=2'));

    // T0 + 28m (14m since last touch): still alive! Also create ttl-b at T0 + 28m.
    fakeNow = fakeNow.add(const Duration(minutes: 14));
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('ttl-a')?['hits'], 2);
    await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'ttl-b',
      'files': <String, String>{'index.tsx': src},
    });
    expect(GbMiniAppTestRunner.transientPreviewSessionCount, 2);

    // Advance 1m -> ttl-a has now been idle for 15m (since T0+14m) while ttl-b is idle 1m.
    // Pushing ttl-c lazily evicts ttl-a while preserving ttl-b.
    fakeNow = fakeNow.add(const Duration(minutes: 1));
    await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'ttl-c',
      'files': <String, String>{'index.tsx': src},
    });
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('ttl-a'), isNull);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('ttl-b')?['hits'], 1);
    expect(GbMiniAppTestRunner.debugTransientPreviewStorage('ttl-c')?['hits'], 1);
    expect(GbMiniAppTestRunner.transientPreviewSessionCount, 2);

    // Advance 15m more -> all idle sessions expire cleanly and pushing ttl-a restarts from hits=1
    fakeNow = fakeNow.add(const Duration(minutes: 15));
    expect(GbMiniAppTestRunner.transientPreviewSessionCount, 0);
    final rReset = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
      'previewSessionId': 'ttl-a',
      'files': <String, String>{'index.tsx': src},
    });
    expect(rReset['ok'], isTrue);
    expect(rReset['uiOutline'], contains('hits=1'));
  });
}
