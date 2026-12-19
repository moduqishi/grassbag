import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<({ScriptingEngine engine, MiniAppHostBridge bridge})> _createRuntime(
  String code, {
  String id = 'test-capabilities-parity',
  Future<String> Function(
    String prompt, {
    String? system,
    String? presetId,
    String? providerId,
    String? modelId,
    void Function(String delta, String fullText)? onChunk,
  })? aiResponder,
  List<GbMiniAppPermission> grantedPermissions = const <GbMiniAppPermission>[
    GbMiniAppPermission.storage,
    GbMiniAppPermission.files,
    GbMiniAppPermission.clipboard,
    GbMiniAppPermission.notifications,
    GbMiniAppPermission.speech,
    GbMiniAppPermission.ai,
  ],
}) async {
  final pkg = GbMiniAppPackage(
    id: id,
    name: 'Capabilities Parity Test',
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.ts',
    files: <String, String>{'index.ts': code},
  );
  await GbMiniAppPermissionManager.instance.ensureLoaded();
  for (final p in grantedPermissions) {
    await GbMiniAppPermissionManager.instance.setGrant(id, p, GbPermissionGrant.granted);
  }
  final bridge = MiniAppHostBridge(
    package: pkg,
    persistKv: false,
    aiResponder: aiResponder,
  );
  final engine = ScriptingEngine(
    files: pkg.files,
    entryFile: pkg.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  await bridge.hydrate();
  return (engine: engine, bridge: bridge);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagNativeBridge.instance.resetEventStream();
  });

  group('1. Native Bridge Wiring (PDFDocument / AudioRecorder / SpeechRecognition / Pasteboard / WebViewController)', () {
    test('PDFDocument wires pdf.open, pdf.renderPage, and pdf.close through native bridge', () async {
      final calls = <String>[];
      final fakePng = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'pdf.open':
            return <String, Object?>{
              'ok': true,
              'docId': 'doc-42',
              'pageCount': 3,
              'pages': <Object?>[
                <String, Object?>{'width': 595, 'height': 842},
                <String, Object?>{'width': 595, 'height': 842},
                <String, Object?>{'width': 612, 'height': 792},
              ],
            };
          case 'pdf.renderPage':
            final args = call.arguments as Map;
            expect(args['docId'], 'doc-42');
            expect(args['pageIndex'], 1);
            expect(args['widthPx'], 720);
            return fakePng;
          case 'pdf.close':
            final args = call.arguments as Map;
            expect(args['docId'], 'doc-42');
            return true;
        }
        return null;
      });

      const code = '''
export async function runPdf() {
  const bytes = Data.fromRawString("%PDF-1.7 fake body");
  const doc = await PDFDocument.open(bytes);
  const count = await doc.getPageCount();
  const page = await doc.renderPage(1, { widthPx: 720 });
  const b64 = page?.toBase64String?.() ?? "";
  await doc.close();
  return {
    isOpenAfterClose: doc.isOpen,
    pageCount: count,
    hasDataUrl: (page?.dataUrl ?? "").startsWith("data:image/png;base64,"),
    b64,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-pdf-bridge');
      try {
        final res = await rt.engine.callExport('runPdf') as Map;
        expect(res['pageCount'], 3);
        expect(res['hasDataUrl'], isTrue);
        expect(res['b64'], base64Encode(fakePng));
        expect(res['isOpenAfterClose'], isFalse);
        expect(calls, containsAllInOrder(<String>['pdf.open', 'pdf.renderPage', 'pdf.close']));
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('AudioRecorder wires speech.startWavRecording and speech.stopWavRecording', () async {
      final calls = <String>[];
      final fakeWav = Uint8List.fromList(utf8.encode('RIFF....WAVEfmt '));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'speech.startWavRecording':
            return <String, Object?>{'ok': true};
          case 'speech.stopWavRecording':
            return fakeWav;
        }
        return null;
      });

      const code = '''
export async function runRecorder() {
  const started = await AudioRecorder.start();
  const activeStatus = AudioRecorder.getStatus();
  const result = await AudioRecorder.stop({ saveToFile: false });
  const afterStatus = AudioRecorder.getStatus();
  return {
    started,
    wasRecording: activeStatus.isRecording,
    isRecordingAfter: afterStatus.isRecording,
    byteLength: result?.byteLength ?? 0,
    mimeType: result?.mimeType ?? "",
    base64: result?.base64 ?? "",
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-audio-recorder');
      try {
        final res = await rt.engine.callExport('runRecorder') as Map;
        expect(res['started'], isTrue);
        expect(res['wasRecording'], isTrue);
        expect(res['isRecordingAfter'], isFalse);
        expect(res['byteLength'], fakeWav.length);
        expect(res['mimeType'], 'audio/wav');
        expect(res['base64'], base64Encode(fakeWav));
        expect(calls, containsAllInOrder(<String>['speech.startWavRecording', 'speech.stopWavRecording']));
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('SpeechRecognition wires speech.isAvailable, startListening(locale), and stopListening', () async {
      final calls = <Map<String, Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        calls.add(<String, Object?>{'method': call.method, 'args': call.arguments});
        switch (call.method) {
          case 'speech.isAvailable':
            return true;
          case 'speech.startListening':
            return <String, Object?>{'ok': true};
          case 'speech.stopListening':
            return true;
        }
        return null;
      });

      const code = '''
export async function runSpeech() {
  const auth = await SpeechRecognition.requestAuthorization();
  const started = await SpeechRecognition.start({ locale: "zh-CN" });
  const during = SpeechRecognition.getTranscript();
  await SpeechRecognition.stop();
  const after = SpeechRecognition.getTranscript();
  return {
    auth,
    started,
    duringListening: during.isListening,
    locale: during.locale,
    afterListening: after.isListening,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-speech-rec');
      try {
        final res = await rt.engine.callExport('runSpeech') as Map;
        expect(res['auth'], 'authorized');
        expect(res['started'], isTrue);
        expect(res['duringListening'], isTrue);
        expect(res['locale'], 'zh-CN');
        expect(res['afterListening'], isFalse);
        final startCall = calls.firstWhere((c) => c['method'] == 'speech.startListening');
        expect((startCall['args'] as Map)['locale'], 'zh-CN');
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('Pasteboard supports image, HTML, URL, and hasStrings/hasImages/hasURLs with safe degradation', () async {
      String systemClipboardText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          systemClipboardText = ((call.arguments as Map)['text'] ?? '').toString();
          return null;
        }
        if (call.method == 'Clipboard.getData') {
          return <String, Object?>{'text': systemClipboardText};
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        if (call.method == 'clipboard.readItem') return null;
        return null;
      });

      const code = '''
export async function runPasteboard() {
  await Pasteboard.setURL("https://grassbag.dev/docs");
  const url = await Pasteboard.getURL();
  const hasUrl = await Pasteboard.hasURLs();
  const hasStr = await Pasteboard.hasStrings();

  await Pasteboard.setHTML("<b>Hello</b> <i>World</i>");
  const html = await Pasteboard.getHTML();

  const imgB64 = Crypto.base64Encode("fake-png-bytes");
  await Pasteboard.setImage(imgB64);
  const hasImg = await Pasteboard.hasImages();
  const readB64 = await Pasteboard.getImageBase64();

  await Pasteboard.clear();
  const hasImgAfter = await Pasteboard.hasImages();
  return { url, hasUrl, hasStr, html, hasImg, readB64, imgB64, hasImgAfter };
}
''';
      final rt = await _createRuntime(code, id: 'test-pasteboard-plus');
      try {
        final res = await rt.engine.callExport('runPasteboard') as Map;
        expect(res['url'], 'https://grassbag.dev/docs');
        expect(res['hasUrl'], isTrue);
        expect(res['hasStr'], isTrue);
        expect(res['html'], '<b>Hello</b> <i>World</i>');
        expect(res['hasImg'], isTrue);
        expect(res['readB64'], res['imgB64']);
        expect(res['hasImgAfter'], isFalse);
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('WebViewController wires native webview.getCookies, setCookies, and clearCookies', () async {
      final cookieStore = <String, String>{};
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'webview.setCookies':
            final args = call.arguments as Map;
            cookieStore[args['url'].toString()] = args['cookieHeader'].toString();
            return true;
          case 'webview.getCookies':
            final args = call.arguments as Map;
            return cookieStore[args['url'].toString()] ?? 'native_tok=xyz789';
          case 'webview.clearCookies':
            cookieStore.clear();
            return true;
        }
        return null;
      });

      const code = '''
export async function runCookies() {
  const wv = new WebViewController();
  await wv.setCookies("https://example.com/", "sid=hello123; theme=dark");
  const list = await wv.getCookies("https://example.com/");
  const cleared = await wv.clearCookies();
  return {
    count: list.length,
    sid: list.find((c: any) => c.name === "sid")?.value ?? "",
    theme: list.find((c: any) => c.name === "theme")?.value ?? "",
    cleared,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-wv-cookies');
      try {
        final res = await rt.engine.callExport('runCookies') as Map;
        expect(res['count'], 2);
        expect(res['sid'], 'hello123');
        expect(res['theme'], 'dark');
        expect(res['cleared'], isTrue);
        expect(
          calls,
          containsAllInOrder(<String>['webview.setCookies', 'webview.getCookies', 'webview.clearCookies']),
        );
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });
  });

  group('2. GrassBag.ai-Driven Scripting AI / Translation / Assistant APIs', () {
    test('LanguageModelSession routes respond & streamResponse with instructions, transcript, and JSON schema', () async {
      final seenPrompts = <String>[];
      final seenSystems = <String?>[];
      final rt = await _createRuntime(
        '''
export async function runLms() {
  const session = new LanguageModelSession({ instructions: "You are a concise assistant." });
  const r1 = await session.respond("Hello");
  const chunks: string[] = [];
  const r2 = await session.streamResponse("Stream me", (delta: string) => {
    chunks.push(delta);
  });
  const structured = await session.respond("Give JSON", {
    schema: { type: "object", properties: { answer: { type: "number" } } }
  });
  const transcript = session.getTranscript();
  return {
    r1,
    r2,
    chunksCount: chunks.length,
    structuredAnswer: structured.answer,
    transcriptLen: transcript.length,
  };
}
''',
        id: 'test-lms',
        aiResponder: (prompt, {system, presetId, providerId, modelId, onChunk}) async {
          seenPrompts.add(prompt);
          seenSystems.add(system);
          if (prompt.contains('Give JSON')) {
            return '{"answer": 42}';
          }
          if (prompt.contains('Stream me')) {
            onChunk?.call('Part1-', 'Part1-');
            onChunk?.call('Part2', 'Part1-Part2');
            return 'Part1-Part2';
          }
          return 'Hi there!';
        },
      );
      try {
        final res = await rt.engine.callExport('runLms') as Map;
        expect(res['r1'], 'Hi there!');
        expect(res['r2'], 'Part1-Part2');
        expect(res['chunksCount'], 2);
        expect(res['structuredAnswer'], 42);
        expect(res['transcriptLen'], 6);
        expect(seenSystems.first, contains('concise assistant'));
        // Second turn should include conversation history from first turn
        expect(seenPrompts[1], contains('Hi there!'));
        // Third turn should include JSON Schema hint in system prompt
        expect(seenSystems[2], contains('JSON Schema'));
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('Translation.translate and translateBatch route to GrassBag.ai and reject cleanly when unconfigured', () async {
      final rt = await _createRuntime(
        '''
export async function runTranslate() {
  const single = await Translation.translate("Good morning", { from: "en", to: "zh-Hans" });
  const batch = await Translation.translateBatch(["Apple", "Banana"], { from: "en", to: "zh-Hans" });
  return { single, batch };
}
''',
        id: 'test-translation',
        aiResponder: (prompt, {system, presetId, providerId, modelId, onChunk}) async {
          if (prompt.contains('Apple')) {
            return '["苹果", "香蕉"]';
          }
          return '早上好';
        },
      );
      try {
        final res = await rt.engine.callExport('runTranslate') as Map;
        expect(res['single'], '早上好');
        expect(res['single'], isNot('Good morning'));
        expect(res['batch'], <Object?>['苹果', '香蕉']);
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }

      // Unconfigured AI must throw a clear error instead of echoing input
      final unconfigured = await _createRuntime(
        '''
export async function runFail() {
  try {
    await Translation.translate("Hello", { to: "zh-Hans" });
    return { threw: false, msg: "" };
  } catch (e: any) {
    return { threw: true, msg: String(e) };
  }
}
''',
        id: 'test-translation-no-ai',
      );
      try {
        final res = await unconfigured.engine.callExport('runFail') as Map;
        expect(res['threw'], isTrue);
        expect(res['msg'].toString(), contains('AI'));
      } finally {
        unconfigured.engine.dispose();
        unconfigured.bridge.dispose();
      }
    });

    test('Assistant bridges chat/summarize/structured/streaming and AssistantTool registry', () async {
      final rt = await _createRuntime(
        '''
export async function runAssistant() {
  AssistantTool.registerExecuteTool("doubleNum", (n: number) => n * 2);
  const tools = Assistant.listTools();
  const toolOut = await Assistant.invokeTool("doubleNum", 21);
  const chatReply = await Assistant.chat("ping");
  const summary = await Assistant.summarize("long text here");
  return {
    toolCount: tools.length,
    toolOut,
    chatReply,
    summary,
  };
}
''',
        id: 'test-assistant-bridge',
        aiResponder: (prompt, {system, presetId, providerId, modelId, onChunk}) async {
          if (prompt.contains('总结')) return '核心摘要';
          return 'pong';
        },
      );
      try {
        final res = await rt.engine.callExport('runAssistant') as Map;
        expect(res['toolCount'], 1);
        expect(res['toolOut'], 42);
        expect(res['chatReply'], 'pong');
        expect(res['summary'], '核心摘要');
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });
  });

  group('3. Database / SQLite Relational SQL Engine', () {
    test('supports CREATE TABLE, INSERT, SELECT WHERE/ORDER BY/LIMIT, UPDATE, DELETE, ? params, and transaction rollback', () async {
      const code = '''
export async function runSql() {
  const db = Database.open("notes_db");
  db.execute("DROP TABLE IF EXISTS notes");
  db.execute("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, score INTEGER, tag TEXT)");
  db.execute("INSERT INTO notes (title, score, tag) VALUES (?, ?, ?)", ["Alpha", 90, "work"]);
  db.execute("INSERT INTO notes (title, score, tag) VALUES (?, ?, ?)", ["Beta's Note", 75, "personal"]);
  db.execute("INSERT INTO notes (title, score, tag) VALUES (?, ?, ?)", ["Gamma", 95, "work"]);

  const topWork = db.query(
    "SELECT title, score FROM notes WHERE tag = ? AND score >= ? ORDER BY score DESC LIMIT ?",
    ["work", 80, 2]
  );
  const agg = db.get("SELECT COUNT(*) AS cnt, SUM(score) AS total FROM notes WHERE tag = ?", ["work"]);

  db.execute("UPDATE notes SET score = ? WHERE title = ?", [88, "Beta's Note"]);
  const beta = db.get("SELECT score FROM notes WHERE title LIKE ?", ["Beta%"]);

  // Transaction rollback test
  let rolledBack = false;
  try {
    await db.transaction(async (tx: any) => {
      tx.execute("INSERT INTO notes (title, score, tag) VALUES (?, ?, ?)", ["ShouldRollback", 10, "tmp"]);
      throw new Error("boom");
    });
  } catch (e) {
    rolledBack = true;
  }
  const afterRollback = db.query("SELECT * FROM notes WHERE tag = ?", ["tmp"]);

  const del = db.execute("DELETE FROM notes WHERE score < ?", [90]);
  const remaining = db.query("SELECT title FROM notes ORDER BY score ASC");

  return {
    topTitles: topWork.map((r: any) => r.title),
    cnt: agg.cnt,
    total: agg.total,
    betaScore: beta.score,
    rolledBack,
    afterRollbackCount: afterRollback.length,
    deleted: del.changes,
    remainingTitles: remaining.map((r: any) => r.title),
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-sql-engine');
      try {
        final res = await rt.engine.callExport('runSql') as Map;
        expect(res['topTitles'], <Object?>['Gamma', 'Alpha']);
        expect(res['cnt'], 2);
        expect(res['total'], 185);
        expect(res['betaScore'], 88);
        expect(res['rolledBack'], isTrue);
        expect(res['afterRollbackCount'], 0);
        expect(res['deleted'], 1);
        expect(res['remainingTitles'], <Object?>['Alpha', 'Gamma']);
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });
  });

  group('4. Pure-Dart XMLParser & DOMParser', () {
    test('parses RSS XML with CDATA/entities and HTML with CSS selectors', () async {
      const code = '''
export function runParsers() {
  const rss = `<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel>
        <title>GrassBag &amp; Friends</title>
        <item>
          <title><![CDATA[First <Post>]]></title>
          <link>https://example.com/1</link>
          <dc:creator>Alice</dc:creator>
        </item>
        <item>
          <title>Second Post</title>
          <link>https://example.com/2</link>
          <dc:creator>Bob</dc:creator>
        </item>
      </channel>
    </rss>`;
  const xmlDoc = XMLParser.parse(rss);
  const items = xmlDoc.getElementsByTagName("item");
  const firstTitle = items[0].querySelector("title")?.textContent ?? "";
  const firstCreator = items[0].getElementsByTagName("creator")[0]?.textContent ?? "";
  const channelTitle = xmlDoc.querySelector("channel > title")?.textContent ?? "";

  const html = `<!DOCTYPE html>
    <html>
      <body>
        <div id="app" class="container main">
          <article class="card featured">
            <a href="https://grassbag.dev/a" data-kind="doc">Alpha</a>
          </article>
          <article class="card">
            <a href="https://grassbag.dev/b" data-kind="blog">Beta</a>
          </article>
        </div>
      </body>
    </html>`;
  const dom = new DOMParser().parseFromString(html, "text/html");
  const app = dom.getElementById("app");
  const links = dom.querySelectorAll("div.container > article.card a[href^=\\"https://grassbag.dev/\\"]");
  const featuredHref = dom.querySelector("article.featured a")?.getAttribute("href") ?? "";
  const secondArticleText = dom.querySelector("article:nth-child(2) a")?.textContent ?? "";

  return {
    itemCount: items.length,
    firstTitle,
    firstCreator,
    channelTitle,
    appId: app?.id ?? "",
    linkCount: links.length,
    featuredHref,
    secondArticleText,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-xml-dom');
      try {
        final res = await rt.engine.callExport('runParsers') as Map;
        expect(res['itemCount'], 2);
        expect(res['firstTitle'], 'First <Post>');
        expect(res['firstCreator'], 'Alice');
        expect(res['channelTitle'], 'GrassBag & Friends');
        expect(res['appId'], 'app');
        expect(res['linkCount'], 2);
        expect(res['featuredHref'], 'https://grassbag.dev/a');
        expect(res['secondArticleText'], 'Beta');
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });
  });

  group('5. Notification Scheduling & Crypto / SubtleCrypto', () {
    test('Notification.schedule supports timeInterval, date, getPendingNotifications, cancel, and cancelAll', () async {
      const code = '''
export async function runNotif() {
  const id1 = await Notification.schedule({
    id: "n-interval",
    title: "Reminder 1",
    body: "In 30s",
    timeInterval: 30,
  });
  const futureMs = Date.now() + 60000;
  const id2 = await Notification.schedule({
    id: "n-date",
    title: "Reminder 2",
    body: "At future date",
    date: futureMs,
  });
  const pendingBefore = await Notification.getPendingNotifications();
  await Notification.cancel(id1);
  const pendingAfterOne = await Notification.getPendingNotifications();
  await Notification.cancelAll();
  const pendingAfterAll = await Notification.getPendingNotifications();
  return {
    id1,
    id2,
    beforeCount: pendingBefore.length,
    afterOneCount: pendingAfterOne.length,
    remainingId: pendingAfterOne[0]?.id ?? "",
    afterAllCount: pendingAfterAll.length,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-notif-sched');
      try {
        final res = await rt.engine.callExport('runNotif') as Map;
        expect(res['id1'], 'n-interval');
        expect(res['id2'], 'n-date');
        expect(res['beforeCount'], 2);
        expect(res['afterOneCount'], 1);
        expect(res['remainingId'], 'n-date');
        expect(res['afterAllCount'], 0);
        expect(rt.bridge.scheduledNotificationCount, 0);
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });

    test('Crypto supports PBKDF2, AES-CBC, AES-GCM (with AAD & tamper check), and crypto.subtle', () async {
      // Standard RFC 6070 / NIST vectors verified directly on MiniAppCrypto
      expect(
        MiniAppCrypto.sha1(Uint8List.fromList(utf8.encode('abc')))
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(),
        'a9993e364706816aba3e25717850c26c9cd0d89d',
      );
      expect(
        MiniAppCrypto.sha512(Uint8List.fromList(utf8.encode('abc')))
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(),
        'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a'
        '2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f',
      );
      expect(
        MiniAppCrypto.pbkdf2(
          Uint8List.fromList(utf8.encode('password')),
          Uint8List.fromList(utf8.encode('salt')),
          iterations: 1,
          keyLength: 32,
          hash: 'SHA-256',
        ).map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
      );

      const code = '''
export async function runCrypto() {
  const uuid = Crypto.randomUUID();
  const rnd = Crypto.randomBytes(24);
  const dk = Crypto.pbkdf2("password", "salt", 2, 32, "SHA-256");

  // AES-256-CBC roundtrip
  const key = "0123456789abcdef0123456789abcdef";
  const iv16 = "abcdef0123456789";
  const cbcEnc = Crypto.aesCbcEncrypt("Hello GrassBag AES-CBC!", key, iv16);
  const cbcDec = Crypto.aesCbcDecrypt(cbcEnc.base64, key, iv16);

  // AES-256-GCM roundtrip + AAD + tamper rejection
  const iv12 = "123456789012";
  const gcmEnc = Crypto.aesGcmEncrypt("Secret GCM payload", key, iv12, "header-aad");
  const gcmDec = Crypto.aesGcmDecrypt(gcmEnc.base64, key, iv12, "header-aad");
  let tamperRejected = false;
  try {
    Crypto.aesGcmDecrypt(gcmEnc.base64, key, iv12, "wrong-aad");
  } catch (e) {
    tamperRejected = true;
  }

  // Web Crypto subtle API
  const subtleKey = await crypto.subtle.importKey(
    "raw",
    key,
    { name: "AES-GCM" },
    true,
    ["encrypt", "decrypt"]
  );
  const subtleCt = await crypto.subtle.encrypt({ name: "AES-GCM", iv: iv12 }, subtleKey, "Subtle OK");
  const subtlePt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12 }, subtleKey, subtleCt);
  const hmacKey = await crypto.subtle.importKey(
    "raw",
    "secret-key",
    { name: "HMAC", hash: "SHA-256" },
    true,
    ["sign", "verify"]
  );
  const sig = await crypto.subtle.sign({ name: "HMAC" }, hmacKey, "message");
  const sigValid = await crypto.subtle.verify({ name: "HMAC" }, hmacKey, sig, "message");
  const sigBad = await crypto.subtle.verify({ name: "HMAC" }, hmacKey, sig, "tampered");

  return {
    uuidLen: uuid.length,
    rndLen: rnd.length,
    dkLen: dk.length,
    cbcText: cbcDec.text,
    gcmText: gcmDec.text,
    tamperRejected,
    subtleText: Data.fromBytes(subtlePt).toUTF8String(),
    sigValid,
    sigBad,
  };
}
''';
      final rt = await _createRuntime(code, id: 'test-crypto-advanced');
      try {
        final res = await rt.engine.callExport('runCrypto') as Map;
        expect(res['uuidLen'], 36);
        expect(res['rndLen'], 24);
        expect(res['dkLen'], 64);
        expect(res['cbcText'], 'Hello GrassBag AES-CBC!');
        expect(res['gcmText'], 'Secret GCM payload');
        expect(res['tamperRejected'], isTrue);
        expect(res['subtleText'], 'Subtle OK');
        expect(res['sigValid'], isTrue);
        expect(res['sigBad'], isFalse);
      } finally {
        rt.engine.dispose();
        rt.bridge.dispose();
      }
    });
  });
}
