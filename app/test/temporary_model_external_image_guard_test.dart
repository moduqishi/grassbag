import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _source = 'https://invalid.invalid/fixture.png?marker=synthetic-widget';
const _bridge = 'https://bridge.invalid/fixture.png';
const _image =
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAACXBIWXMAAAPoAAAD6AG1e1Jr'
    'AAAAEElEQVQImWMIat0IRwzEcQB3YhiBChxn8QAAAABJRU5ErkJggg==';

// Never opens a socket, even for the positive ordinary-chat control.
class _OnlyRecordingClient implements HttpClient {
  final urls = <Uri>[];
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    urls.add(url);
    throw const HttpException('synthetic request counter');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Controller extends GrassBagController {
  final hostReads = <String>[];
  bool bridgeHasBytes = false;

  void promotePendingSession(String id) {
    state = state.copyWith(activeSessionId: id, isTemporaryChat: true);
  }

  @override
  bool isSameOriginAsActiveHost(String rawUrl) => rawUrl == _bridge;

  @override
  Future<Uint8List?> fetchAuthenticatedHostBytes(String rawUrl) async {
    hostReads.add(rawUrl);
    return bridgeHasBytes ? base64Decode(_image) : null;
  }
}

NormalizedTurn _markdown(String target) => NormalizedTurn(
      turnId: 'synthetic_markdown',
      status: 'completed',
      userMessage:
          const NormalizedUserMessage(id: 'fixture-user', text: 'fixture'),
      assistantText: 'Synthetic illustration\n\n![fixture]($target)',
    );

NormalizedTurn _tool(Map<String, dynamic> picture) => NormalizedTurn(
      turnId: 'synthetic_tool',
      status: 'completed',
      userMessage:
          const NormalizedUserMessage(id: 'fixture-user', text: 'fixture'),
      assistantText: 'Synthetic summary.',
      steps: [
        ToolStep(
          callId: 'synthetic-output',
          name: 'synthetic_example',
          title: 'Synthetic result',
          status: 'ok',
          images: [picture],
        ),
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.grassbag/native');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> platformCalls;
  late List<MethodCall> nativeCalls;
  late _OnlyRecordingClient network;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    GrassBagController.disableAutoAppUpdateCheck = true;
    platformCalls = [];
    nativeCalls = [];
    network = _OnlyRecordingClient();
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(native, (call) async {
      nativeCalls.add(call);
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(native, null);
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  Future<_Controller> mount(
    WidgetTester tester,
    NormalizedTurn turn, {
    bool isTemporary = true,
    bool bridgeHasBytes = false,
    ValueNotifier<NormalizedTurn>? updates,
  }) async {
    final ctrl = _Controller()..bridgeHasBytes = bridgeHasBytes;
    final pc =
        ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(pc.dispose);
    pc.read(appProvider);
    if (isTemporary) ctrl.startTemporaryChat(announce: false);
    if (turn.steps.isNotEmpty) {
      ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
      for (final step in turn.steps.whereType<ToolStep>()) {
        ctrl.toggleStepExpanded(step.callId);
      }
    }
    await tester.pumpWidget(UncontrolledProviderScope(
      container: pc,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: Scaffold(
            body: SingleChildScrollView(
          child: updates == null
              ? TurnView(turn: turn, onOpenTerminal: () {})
              : ValueListenableBuilder<NormalizedTurn>(
                  valueListenable: updates,
                  builder: (_, value, __) =>
                      TurnView(turn: value, onOpenTerminal: () {}),
                ),
        )),
      ),
    ));
    await tester.pumpAndSettle();
    return ctrl;
  }

  Future<void> waitFrame(WidgetTester tester) async {
    bool rendered() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .any((image) => image.image?.width == 4);
    for (var i = 0; i < 35 && !rendered(); i++) {
      await tester.pump(const Duration(milliseconds: 25));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
    }
    expect(rendered(), isTrue);
  }

  void checked(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      final previous = debugNetworkImageHttpClientProvider;
      debugNetworkImageHttpClientProvider = () => network;
      try {
        await body(tester);
      } finally {
        debugNetworkImageHttpClientProvider = previous;
      }
    });
  }

  Iterable<MethodCall> copies() =>
      platformCalls.where((c) => c.method == 'Clipboard.setData');

  checked('temporary model URL notice does not request, open, or copy anything',
      (tester) async {
    await mount(tester, _markdown(_source));
    expect(find.text('临时聊天不会自动加载外部图片'), findsOneWidget);
    expect(find.text('打开原图'), findsNothing);
    expect(network.urls, isEmpty);
    expect(copies(), isEmpty);
    expect(find.text('复制链接'), findsNothing);
    await tester.tap(find.text('临时聊天不会自动加载外部图片'));
    await tester.pumpAndSettle();
    expect(network.urls, isEmpty);
    expect(copies(), isEmpty);
    expect(
        nativeCalls.where((c) => c.method.toLowerCase().contains('external')),
        isEmpty);
  });

  checked('ordinary model URL still goes through its regular loader',
      (tester) async {
    await mount(tester, _markdown(_source), isTemporary: false);
    expect(network.urls, [Uri.parse(_source)]);
    expect(find.text('临时聊天不会自动加载外部图片'), findsNothing);
    expect(find.text('打开原图'), findsOneWidget);
  });

  checked('moving from ordinary to temporary replaces its network loader',
      (tester) async {
    final ctrl = await mount(tester, _markdown(_source), isTemporary: false);
    expect(network.urls, hasLength(1));
    ctrl.startTemporaryChat(announce: false);
    await tester.pumpAndSettle();
    expect(find.text('临时聊天不会自动加载外部图片'), findsOneWidget);
    expect(network.urls, hasLength(1));
  });

  checked('temporary trusted host error never falls back to Image.network',
      (tester) async {
    final ctrl = await mount(tester, _markdown(_bridge));
    expect(ctrl.hostReads, [_bridge]);
    expect(network.urls, isEmpty);
    expect(find.text('打开原图'), findsNothing);
  });

  checked('temporary trusted host success keeps the authorized image visible',
      (tester) async {
    final ctrl = await mount(tester, _markdown(_bridge), bridgeHasBytes: true);
    await waitFrame(tester);
    expect(ctrl.hostReads, [_bridge]);
    expect(find.byType(Image), findsNothing);
    expect(network.urls, isEmpty);
  });

  checked(
      'temporary model data image stays in memory without a shared provider',
      (tester) async {
    await mount(tester, _markdown('data:image/png;base64,$_image'));
    await waitFrame(tester);
    expect(find.byType(Image), findsNothing);
    expect(network.urls, isEmpty);
  });

  checked(
      'temporary tool output keeps its local frame without a shared provider',
      (tester) async {
    await mount(
        tester, _tool({'name': 'fixture.png', 'bytes': base64Decode(_image)}));
    await waitFrame(tester);
    expect(find.byType(Image), findsNothing);
    expect(network.urls, isEmpty);
  });

  checked('ordinary tool output preserves its normal image provider',
      (tester) async {
    await mount(
        tester, _tool({'name': 'fixture.png', 'bytes': base64Decode(_image)}),
        isTemporary: false);
    await waitFrame(tester);
    expect(find.byType(Image), findsOneWidget);
    expect(network.urls, isEmpty);
  });

  checked('temporary tool URL is inert and does not request it',
      (tester) async {
    await mount(tester, _tool({'name': 'tool fixture.png', 'url': _source}));
    expect(find.text('临时聊天不会自动加载外部图片'), findsOneWidget);
    expect(network.urls, isEmpty);
    expect(copies(), isEmpty);
    expect(find.text('复制链接'), findsNothing);
    await tester.tap(find.text('临时聊天不会自动加载外部图片'));
    await tester.pumpAndSettle();
    expect(network.urls, isEmpty);
    expect(copies(), isEmpty);
  });

  checked('retired temporary Markdown cannot adopt an ordinary network loader',
      (tester) async {
    final ctrl = await mount(tester, _markdown(_source));
    expect(find.text('临时聊天不会自动加载外部图片'), findsOneWidget);
    ctrl.exitTemporaryChat(silent: true);
    // The artificial old TurnView intentionally remains mounted after exit,
    // so this exercises the transition race, not ordinary navigation.
    await tester.pumpAndSettle();
    expect(find.text('临时聊天不会自动加载外部图片'), findsNothing);
    expect(find.text('打开原图'), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(network.urls, isEmpty);
    expect(copies(), isEmpty);
  });

  checked(
      'unmounted Markdown image from a retired temporary turn never loads later',
      (tester) async {
    const original = NormalizedTurn(
      turnId: 'synthetic_markdown',
      status: 'completed',
      userMessage: NormalizedUserMessage(id: 'fixture-user', text: 'fixture'),
      assistantText: 'Partial fixture without image.',
    );
    final updates = ValueNotifier(original);
    addTearDown(updates.dispose);
    final ctrl = await mount(tester, original, updates: updates);
    ctrl.exitTemporaryChat(silent: true);
    updates.value = _markdown(_source);
    await tester.pumpAndSettle();
    expect(network.urls, isEmpty);
    expect(find.byType(Image), findsNothing);
  });

  checked(
      'same-generation temporary promotion can still preview a trusted image',
      (tester) async {
    const original = NormalizedTurn(
      turnId: 'synthetic_markdown',
      status: 'completed',
      userMessage: NormalizedUserMessage(id: 'fixture-user', text: 'fixture'),
      assistantText: 'First synthetic frame.',
    );
    final updates = ValueNotifier(original);
    addTearDown(updates.dispose);
    final ctrl =
        await mount(tester, original, updates: updates, bridgeHasBytes: true);
    ctrl.promotePendingSession('fixture-id');
    updates.value = _markdown(_bridge);
    await tester.pumpAndSettle();
    await waitFrame(tester);
    expect(ctrl.hostReads, [_bridge]);
    expect(network.urls, isEmpty);
  });

  checked(
      'retired temporary tool frame cannot become an ordinary ImageProvider',
      (tester) async {
    final ctrl = await mount(
        tester, _tool({'name': 'fixture.png', 'bytes': base64Decode(_image)}));
    await waitFrame(tester);
    final frame = tester
        .widgetList<RawImage>(find.byType(RawImage))
        .firstWhere((item) => item.image != null)
        .image!;
    ctrl.exitTemporaryChat(silent: true);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(frame.debugDisposed, isTrue);
  });
}
