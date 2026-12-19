import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show NormalizedTurn;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Fake HTTP stack that keeps image requests open while emitting optional
/// partial bytes so [Image.network] remains deterministically in either the
/// indeterminate (`pct == null`) or determinate (`pct != null`) loading state.
class _StalledImageHttpOverrides extends HttpOverrides {
  final List<StreamController<List<int>>> _controllers = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _StalledHttpClient(_controllers);
  }

  void dispose() {
    for (final c in _controllers) {
      if (!c.isClosed) {
        c.close();
      }
    }
    _controllers.clear();
  }
}

class _StalledHttpClient implements HttpClient {
  _StalledHttpClient(this._controllers);

  final List<StreamController<List<int>>> _controllers;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    return _StalledHttpClientRequest(url, _controllers);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StalledHttpClientRequest implements HttpClientRequest {
  _StalledHttpClientRequest(this.uri, this._controllers);

  @override
  final Uri uri;
  final List<StreamController<List<int>>> _controllers;

  @override
  final HttpHeaders headers = _NoopHttpHeaders();

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  int contentLength = 0;

  @override
  bool persistentConnection = true;

  @override
  Future<HttpClientResponse> close() async {
    final isDeterminate = uri.path.contains('progress');
    final controller = StreamController<List<int>>();
    _controllers.add(controller);
    scheduleMicrotask(() {
      if (controller.isClosed) return;
      if (isDeterminate) {
        // Emit 64 bytes out of 100 bytes so expectedTotalBytes > 0 and pct == 0.64.
        controller.add(List<int>.filled(64, 0x42));
      } else {
        // Emit an empty chunk with unknown total size so Image.network enters
        // loadingBuilder with expectedTotalBytes == null (pct == null).
        controller.add(const <int>[]);
      }
    });
    return _StalledHttpClientResponse(
      controller.stream,
      contentLength: isDeterminate ? 100 : -1,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StalledHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _StalledHttpClientResponse(this._stream, {required this.contentLength});

  final Stream<List<int>> _stream;

  @override
  final int contentLength;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  String get reasonPhrase => 'OK';

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  HttpHeaders get headers => _NoopHttpHeaders();

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopHttpHeaders implements HttpHeaders {
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void removeAll(String name) {}
  @override
  String? value(String name) => null;
  @override
  void forEach(void Function(String name, List<String> values) action) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
}

Widget _wrapApp(
  Widget home, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      builder: (ctx, child) {
        final mq = MediaQuery.of(ctx);
        return GlassAccessibilityScope(
          child: GrassBagGlassTierScope(
            tier: GrassBagGlassTier.frosted,
            child: MediaQuery(
              data: mq.copyWith(disableAnimations: disableAnimations),
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: home,
    ),
  );
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    PaintingBinding.instance.imageCache.clear();
    debugResetRememberedImagePreviewSurface();
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets(
      'Chat inline image attachment ($mode) renders glass ring for pct != null and activity indicator for pct == null without CircularProgressIndicator',
      (tester) async {
        final overrides = _StalledImageHttpOverrides();
        addTearDown(overrides.dispose);

        await HttpOverrides.runZoned(() async {
          _configurePhoneViewport(tester);
          final container = ProviderContainer();
          final turn = NormalizedTurn(
            turnId: 'r13-b2-inline-$mode',
            status: 'completed',
            userMessage: null,
            steps: const [],
            assistantText: [
              '![未知大小](https://example.com/r13-b2-indeterminate.png?mode=$mode)',
              '',
              '![确定进度](https://example.com/r13-b2-progress.png?mode=$mode)',
            ].join('\n'),
          );

          await tester.pumpWidget(
            _wrapApp(
              Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: TurnView(turn: turn, onOpenTerminal: () {}),
                ),
              ),
              container: container,
              brightness: brightness,
            ),
          );
          await tester.pump(const Duration(milliseconds: 120));
          await tester.pump(const Duration(milliseconds: 120));

          expect(tester.takeException(), isNull);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.byType(GrassBagActivityIndicator), findsOneWidget);
          expect(find.byType(GrassBagGlassProgressRing), findsOneWidget);
          expect(find.text('加载图片中…'), findsOneWidget);

          final pctText = tester.widget<Text>(find.text('加载图片 64%'));
          expect(
            pctText.style?.fontFeatures,
            contains(const FontFeature.tabularFigures()),
          );

          final ring = tester.widget<GrassBagGlassProgressRing>(
            find.byType(GrassBagGlassProgressRing),
          );
          expect(ring.value, closeTo(0.64, 0.01));
          expect(ring.size, 30);
          expect(ring.centerLabel, isNull);

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(milliseconds: 100));
        }, createHttpClient: overrides.createHttpClient);
      },
    );

    testWidgets(
      'Fullscreen image lightbox ($mode) renders glass ring with centered percentage for pct != null without CircularProgressIndicator',
      (tester) async {
        final overrides = _StalledImageHttpOverrides();
        addTearDown(overrides.dispose);

        await HttpOverrides.runZoned(() async {
          _configurePhoneViewport(tester);
          final container = ProviderContainer();
          final surface = brightness == Brightness.light
              ? GrassBagImagePreviewSurface.light
              : GrassBagImagePreviewSurface.dark;
          late BuildContext hostContext;

          await tester.pumpWidget(
            _wrapApp(
              Scaffold(
                body: Builder(
                  builder: (ctx) {
                    hostContext = ctx;
                    return const SizedBox.shrink();
                  },
                ),
              ),
              container: container,
              brightness: brightness,
            ),
          );

          // Determinate loading state (pct == 0.64).
          showImagePreviewDialog(
            hostContext,
            url: 'https://example.com/r13-b2-lightbox-progress.png?mode=$mode',
            title: '进度预览',
            initialSurface: surface,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 150));

          expect(tester.takeException(), isNull);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.byType(GrassBagGlassProgressRing), findsOneWidget);

          final ring = tester.widget<GrassBagGlassProgressRing>(
            find.byType(GrassBagGlassProgressRing),
          );
          expect(ring.value, closeTo(0.64, 0.01));
          expect(ring.centerLabel, '64%');
          expect(ring.size, 56);

          final centerPct = tester.widget<Text>(find.text('64%'));
          expect(
            centerPct.style?.fontFeatures,
            contains(const FontFeature.tabularFigures()),
          );

          // Dismiss the first lightbox cleanly.
          Navigator.of(hostContext, rootNavigator: true).pop();
          await tester.pumpAndSettle(const Duration(milliseconds: 300));

          // Indeterminate loading state (pct == null).
          showImagePreviewDialog(
            hostContext,
            url: 'https://example.com/r13-b2-lightbox-indeterminate.png?mode=$mode',
            title: '未知大小预览',
            initialSurface: surface,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 150));

          expect(tester.takeException(), isNull);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.byType(GrassBagGlassProgressRing), findsNothing);
          expect(find.byType(GrassBagActivityIndicator), findsOneWidget);
          final indicator = tester.widget<GrassBagActivityIndicator>(
            find.byType(GrassBagActivityIndicator),
          );
          expect(indicator.radius, 13);

          Navigator.of(hostContext, rootNavigator: true).pop();
          await tester.pumpAndSettle(const Duration(milliseconds: 300));
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
        }, createHttpClient: overrides.createHttpClient);
      },
    );
  }

  testWidgets('GrassBagGlassProgressRing handles boundary values, reduceMotion, and semantics',
      (tester) async {
    final container = ProviderContainer();
    for (final v in [double.nan, -0.5, 0.0, 0.02, 0.64, 1.0, 1.8]) {
      final expectedPct = v.isFinite ? (v.clamp(0.0, 1.0) * 100).round() : 0;
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: GrassBagGlassProgressRing(
              value: v,
              size: 56,
              strokeWidth: 2.8,
              centerLabel: '$expectedPct%',
              semanticLabel: '大图加载进度',
            ),
          ),
          container: container,
          brightness: Brightness.dark,
          disableAnimations: true,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final sem = tester.widget<Semantics>(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == '大图加载进度',
        ),
      );
      expect(sem.properties.value, '$expectedPct%');
      final tween = tester.widget<TweenAnimationBuilder<double>>(
        find.byType(TweenAnimationBuilder<double>),
      );
      expect(tween.duration, Duration.zero);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });

  test('Static guard: image loading files contain zero bare CircularProgressIndicator calls', () {
    for (final rel in const [
      'lib/ui/chat/turn_process_widget.dart',
      'lib/ui/common/grassbag_sheets.dart',
    ]) {
      final src = File(rel).readAsStringSync();
      expect(
        src.contains('CircularProgressIndicator('),
        isFalse,
        reason: '$rel must not instantiate bare Material CircularProgressIndicator',
      );
      expect(
        src.contains('CircularProgressIndicator.adaptive'),
        isFalse,
        reason: '$rel must not instantiate CircularProgressIndicator.adaptive',
      );
    }
  });
}
