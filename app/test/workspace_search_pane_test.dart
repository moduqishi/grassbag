import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:grassbag/ui/detail/workspace_search_pane.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {}
  }

  Future<void> loadFamilyWithCjk(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = 0;
    for (final path in paths) {
      final f = File(path);
      if (!f.existsSync()) continue;
      try {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added++;
      } catch (_) {}
    }
    if (added > 0) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ];
  await loadFamilyWithCjk('Roboto', sansWithCjk);
  await loadFamilyWithCjk('FlutterTest', sansWithCjk);
  await loadFamilyWithCjk('SFPro', sansWithCjk);
  await loadFamilyWithCjk('.SF Pro Text', sansWithCjk);
  await loadFamilyWithCjk('.SF UI Text', sansWithCjk);
  await loadFamilyWithCjk('.AppleSystemUIFont', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemText', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemDisplay', sansWithCjk);
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('SF Mono', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('Menlo', '/System/Library/Fonts/Menlo.ttc');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );

  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle(
                  'packages/cupertino_icons/CupertinoIcons',
                  ttf.path,
                );
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

ThemeData _buildTestTheme(Brightness brightness) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  final applied = base.textTheme.apply(
    fontFamily: 'Roboto',
    fontFamilyFallback: _kFallbackFamilies,
  );
  return base.copyWith(
    cupertinoOverrideTheme: const CupertinoThemeData(
      textTheme: CupertinoTextThemeData(
        textStyle: TextStyle(
          fontFamily: 'Roboto',
          fontFamilyFallback: _kFallbackFamilies,
        ),
      ),
    ),
    textTheme: applied.copyWith(
      labelMedium: applied.labelMedium?.copyWith(fontFamily: 'HiraginoSansGB'),
    ),
  );
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outputPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final bytes = byteData!.buffer.asUint8List();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(bytes, flush: true);
  });
}

/// Delegating [AgentKernelPort] allowing tests to override capabilities and
/// descriptor identity to verify dynamic kernel gating with zero DSH literals.
class _OverrideKernel implements AgentKernelPort {
  _OverrideKernel(
    this._delegate, {
    KernelCapabilities? capabilities,
    KernelRuntimeDescriptor? descriptor,
  })  : _capabilities = capabilities ?? _delegate.capabilities,
        _descriptor = descriptor ?? _delegate.descriptor;

  final AgentKernelPort _delegate;
  final KernelCapabilities _capabilities;
  final KernelRuntimeDescriptor _descriptor;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _capabilities;

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      _delegate.decodeRuntimeModuleApproval(
        interactionId: interactionId,
        wireKind: wireKind,
        payload: payload,
        sessionId: sessionId,
        subagentLabel: subagentLabel,
        defaultModuleName: defaultModuleName,
        defaultSummary: defaultSummary,
      );

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

const WorkspaceSearchResult _kSampleLightResult = WorkspaceSearchResult(
  ok: true,
  query: 'cancelSignal',
  engine: 'rg',
  truncated: false,
  durationMs: 14,
  totalMatches: 5,
  matches: [
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/workspace_search_pane.dart',
      line: 342,
      column: 15,
      text: '              cancelSignal: cancelCompleter.future,',
      submatches: [
        WorkspaceSearchSubmatch(start: 14, end: 26, match: 'cancelSignal'),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/workspace_search_pane.dart',
      line: 356,
      column: 15,
      text: '              cancelSignal: cancelCompleter.future,',
      submatches: [
        WorkspaceSearchSubmatch(start: 14, end: 26, match: 'cancelSignal'),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'packages/gbridge-client-dart/lib/src/client.dart',
      line: 1151,
      column: 19,
      text: '    Future<void>? cancelSignal,',
      submatches: [
        WorkspaceSearchSubmatch(start: 18, end: 30, match: 'cancelSignal'),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'packages/gbridge-client-dart/lib/src/client.dart',
      line: 1170,
      column: 18,
      text: '    final data = cancelSignal != null',
      submatches: [
        WorkspaceSearchSubmatch(start: 17, end: 29, match: 'cancelSignal'),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'packages/gbridge-client-dart/lib/src/client.dart',
      line: 1175,
      column: 13,
      text: '            cancelSignal: cancelSignal,',
      submatches: [
        WorkspaceSearchSubmatch(start: 12, end: 24, match: 'cancelSignal'),
        WorkspaceSearchSubmatch(start: 26, end: 38, match: 'cancelSignal'),
      ],
    ),
  ],
);

const WorkspaceSearchResult _kSampleDarkTruncatedResult = WorkspaceSearchResult(
  ok: true,
  query: r'FresnelGlass\w+',
  engine: 'rg',
  truncated: true,
  durationMs: 28,
  totalMatches: 120,
  matches: [
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/workspace_search_pane.dart',
      line: 531,
      column: 12,
      text: '    return GrassBagFresnelGlassSurface(',
      submatches: [
        WorkspaceSearchSubmatch(
          start: 19,
          end: 38,
          match: 'FresnelGlassSurface',
        ),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/workspace_search_pane.dart',
      line: 691,
      column: 18,
      text: '          child: GrassBagFresnelGlassSurface(',
      submatches: [
        WorkspaceSearchSubmatch(
          start: 25,
          end: 44,
          match: 'FresnelGlassSurface',
        ),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/session_detail_page.dart',
      line: 1307,
      column: 18,
      text: '          child: GrassBagFresnelGlassSurface(',
      submatches: [
        WorkspaceSearchSubmatch(
          start: 25,
          end: 44,
          match: 'FresnelGlassSurface',
        ),
      ],
    ),
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/session_detail_page.dart',
      line: 6496,
      column: 23,
      text: '              GrassBagFresnelGlassSurface(',
      submatches: [
        WorkspaceSearchSubmatch(
          start: 22,
          end: 41,
          match: 'FresnelGlassSurface',
        ),
      ],
    ),
  ],
);

void _seedConnectedWorkspace(
  GrassBagController ctrl, {
  bool isTemporaryChat = false,
  String? temporaryChatCwd,
  String activeWorkspace = '/Users/dev/projects/grassbag',
  AgentKernelPort? kernel,
  Capabilities? liveCapabilities,
  ConnectionPhase phase = ConnectionPhase.connected,
  bool directMode = false,
}) {
  const session = ChatSessionItem(
    id: 'sess-r3f1-demo',
    title: 'Pocket IDE 全文搜索实现',
    group: '今天',
    cwd: '/Users/dev/projects/grassbag',
  );
  final baseHost = ctrl.state.activeHost;
  final patchedHost = baseHost.copyWith(directMode: directMode);
  ctrl.state = ctrl.state.copyWith(
    connectionPhase: phase,
    glassTier: GrassBagGlassTier.frosted,
    modelName: 'deepseek-chat',
    hosts: [patchedHost],
    activeHostId: patchedHost.id,
    sessions: isTemporaryChat ? const [] : const [session],
    activeSessionId: isTemporaryChat ? null : session.id,
    isTemporaryChat: isTemporaryChat,
    temporaryChatCwd: temporaryChatCwd,
    activeWorkspace: activeWorkspace,
    kernel: kernel,
    liveCapabilities: liveCapabilities,
    workspaceFiles: const [
      WorkspaceFileNode(
        name: 'session_detail_page.dart',
        path: 'app/lib/ui/detail/session_detail_page.dart',
        isDir: false,
        subtitle: '295 KB · Dart',
      ),
      WorkspaceFileNode(
        name: 'workspace_search_pane.dart',
        path: 'app/lib/ui/detail/workspace_search_pane.dart',
        isDir: false,
        subtitle: '28 KB · Dart',
      ),
      WorkspaceFileNode(
        name: 'client.dart',
        path: 'packages/gbridge-client-dart/lib/src/client.dart',
        isDir: false,
        subtitle: '84 KB · Dart',
      ),
    ],
    workspaceDiffs: const [
      WorkspaceDiffRecord(
        path: 'app/lib/ui/detail/session_detail_page.dart',
        summary: '修改',
        added: 65,
        removed: 4,
        unifiedDiff: '',
      ),
    ],
  );
}

void main() {
  final captureDir = Platform.environment['GB_R3F1_CAPTURE_DIR']?.trim() ?? '';

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('WorkspaceSearchPane pure helpers & isolation logic', () {
    test('resolveWorkspaceSearchScope isolates temporary chat from normal workspaces', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final base = container.read(appProvider);
      final tempWithoutSandbox = base.copyWith(
        isTemporaryChat: true,
        activeSessionId: null,
        temporaryChatCwd: null,
        activeWorkspace: '/Users/dev/secret-repo',
        workspaces: const [
          WorkspaceItem(
            id: 'ws-secret',
            name: 'secret-repo',
            path: '/Users/dev/secret-repo',
          ),
        ],
      );
      final scopeEmpty = resolveWorkspaceSearchScope(tempWithoutSandbox);
      expect(scopeEmpty.isTemporary, isTrue);
      expect(scopeEmpty.scopeId, isEmpty);
      expect(scopeEmpty.sessionId, isNull);

      final tempWithSandbox = tempWithoutSandbox.copyWith(
        temporaryChatCwd: '/tmp/ephemeral-sandbox-42',
      );
      final scopeTemp = resolveWorkspaceSearchScope(tempWithSandbox);
      expect(scopeTemp.isTemporary, isTrue);
      expect(scopeTemp.scopeId, '/tmp/ephemeral-sandbox-42');
      expect(scopeTemp.sessionId, isNull);
    });

    test('resolveWorkspaceSearchAvailability enforces kernel, host & directMode gates', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final base = container.read(appProvider).copyWith(
        connectionPhase: ConnectionPhase.connected,
        activeWorkspace: '/Users/dev/grassbag',
      );
      final scope = resolveWorkspaceSearchScope(base);

      final minKernel = _OverrideKernel(
        base.kernel,
        capabilities: const KernelCapabilities.minimal(),
      );
      expect(
        resolveWorkspaceSearchAvailability(
          base.copyWith(kernel: minKernel),
          scope: scope,
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        WorkspaceSearchAvailability.kernelUnsupported,
      );

      expect(
        resolveWorkspaceSearchAvailability(
          base.copyWith(connectionPhase: ConnectionPhase.disconnected),
          scope: scope,
          hasLiveClient: false,
          isVanillaDirect: false,
        ),
        WorkspaceSearchAvailability.offline,
      );

      expect(
        resolveWorkspaceSearchAvailability(
          base,
          scope: scope,
          hasLiveClient: true,
          isVanillaDirect: true,
        ),
        WorkspaceSearchAvailability.directModeUnsupported,
      );

      final capsNoSearch = Capabilities.fromJson(const {
        'v': 1,
        'domains': {
          'files': {'ok': true},
          'search': {'ok': false},
        },
      });
      expect(
        resolveWorkspaceSearchAvailability(
          base.copyWith(liveCapabilities: capsNoSearch),
          scope: scope,
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        WorkspaceSearchAvailability.hostCapabilityUnsupported,
      );

      expect(
        resolveWorkspaceSearchAvailability(
          base,
          scope: scope,
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        WorkspaceSearchAvailability.ready,
      );
    });

    test('groupWorkspaceSearchMatches preserves ordering & splits dir/fileName', () {
      final groups = groupWorkspaceSearchMatches(_kSampleLightResult.matches);
      expect(groups.length, 2);
      expect(groups[0].fileName, 'workspace_search_pane.dart');
      expect(groups[0].dirPath, 'app/lib/ui/detail');
      expect(groups[0].matches.length, 2);
      expect(groups[1].fileName, 'client.dart');
      expect(groups[1].dirPath, 'packages/gbridge-client-dart/lib/src');
      expect(groups[1].matches.length, 3);
    });

    test('buildWorkspaceSearchSnippet expands tabs, trims indent, windows long lines & clamps highlights', () {
      const rawLine =
          '\t\tfinal veryLongIdentifierPrefixBeforeTargetToken = computeCancelSignal(cancelSignal);';
      final start = rawLine.indexOf('cancelSignal');
      final match = WorkspaceSearchMatch(
        path: 'lib/a.dart',
        line: 12,
        column: start + 1,
        text: rawLine,
        submatches: [
          WorkspaceSearchSubmatch(
            start: start,
            end: start + 'cancelSignal'.length,
            match: 'cancelSignal',
          ),
        ],
      );
      final snippet = buildWorkspaceSearchSnippet(
        match,
        query: 'cancelSignal',
        regex: false,
        caseSensitive: false,
      );
      expect(snippet.text.startsWith('…'), isTrue);
      expect(snippet.highlights.length, 1);
      final h = snippet.highlights.first;
      expect(snippet.text.substring(h.start, h.end), 'cancelSignal');
    });
  });

  group('WorkspaceSearchPane widget behavior, cancellation & gating', () {
    testWidgets(
      'kernel capability gate renders frameless 70dp empty state using dynamic kernel name with zero DSH hardcoding',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        final customKernel = _OverrideKernel(
          ctrl.state.kernel,
          capabilities: const KernelCapabilities.minimal(),
          descriptor: const KernelRuntimeDescriptor(
            kernelId: 'custom-runtime',
            displayName: 'OpenAgent Engine',
            shortName: 'OpenAgent',
            configPathHint: '~/.openagent',
            installGuide: 'install openagent',
          ),
        );
        _seedConnectedWorkspace(ctrl, kernel: customKernel);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: _buildTestTheme(Brightness.dark),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: WorkspaceSearchPane(
                    onOpenMatch: (_) {},
                    searchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async =>
                        _kSampleLightResult,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('workspace-search-kernel-unsupported')),
          findsOneWidget,
        );
        expect(find.textContaining('OpenAgent'), findsAtLeastNWidgets(1));
        expect(find.textContaining('DSH'), findsNothing);
      },
    );

    testWidgets(
      'debounces rapid input, cancels stale in-flight search via cancelSignal, prevents out-of-order overwrite, and cancels on dispose',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedConnectedWorkspace(container.read(appProvider.notifier));

        final calls = <({
          String query,
          Completer<WorkspaceSearchResult> response,
          bool cancelled,
        })>[];
        final cancelledFlags = <bool>[];

        Future<WorkspaceSearchResult> fakeExecutor({
          required String workspaceId,
          required String query,
          required bool regex,
          required bool caseSensitive,
          String? glob,
          int? maxResults,
          String? path,
          String? sessionId,
          required Future<void> cancelSignal,
        }) {
          final idx = calls.length;
          final response = Completer<WorkspaceSearchResult>();
          cancelledFlags.add(false);
          calls.add((query: query, response: response, cancelled: false));
          unawaited(
            cancelSignal.then((_) {
              cancelledFlags[idx] = true;
            }),
          );
          return response.future;
        }

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: _buildTestTheme(Brightness.light),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: WorkspaceSearchPane(
                    debounceDuration: const Duration(milliseconds: 200),
                    onOpenMatch: (_) {},
                    searchExecutor: fakeExecutor,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final textField = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );

        // Rapid typing within 200ms debounce collapses to 1 call.
        await tester.enterText(textField, 'a');
        await tester.pump(const Duration(milliseconds: 80));
        await tester.enterText(textField, 'al');
        await tester.pump(const Duration(milliseconds: 80));
        await tester.enterText(textField, 'alpha');
        expect(calls, isEmpty);

        await tester.pump(const Duration(milliseconds: 220));
        expect(calls.length, 1);
        expect(calls[0].query, 'alpha');
        expect(cancelledFlags[0], isFalse);
        expect(find.byKey(const ValueKey('workspace-search-loading')), findsOneWidget);

        // New input immediately aborts in-flight request #0 via cancelSignal!
        await tester.enterText(textField, 'beta');
        await tester.pump();
        expect(cancelledFlags[0], isTrue);

        await tester.pump(const Duration(milliseconds: 220));
        expect(calls.length, 2);
        expect(calls[1].query, 'beta');

        // Resolve newer request #1 first, then resolve stale request #0 out of order.
        calls[1].response.complete(
          const WorkspaceSearchResult(
            ok: true,
            query: 'beta',
            engine: 'rg',
            truncated: false,
            durationMs: 9,
            totalMatches: 1,
            matches: [
              WorkspaceSearchMatch(
                path: 'lib/fresh_beta.dart',
                line: 21,
                column: 1,
                text: 'final betaFreshToken = true;',
                submatches: [
                  WorkspaceSearchSubmatch(start: 6, end: 10, match: 'beta'),
                ],
              ),
            ],
          ),
        );
        await tester.pump();
        expect(find.text('fresh_beta.dart'), findsOneWidget);

        calls[0].response.complete(
          const WorkspaceSearchResult(
            ok: true,
            query: 'alpha',
            engine: 'rg',
            truncated: false,
            durationMs: 99,
            totalMatches: 1,
            matches: [
              WorkspaceSearchMatch(
                path: 'lib/stale_alpha.dart',
                line: 3,
                column: 1,
                text: 'final staleAlpha = false;',
              ),
            ],
          ),
        );
        await tester.pump();
        // Stale response MUST NOT overwrite fresh result!
        expect(find.text('fresh_beta.dart'), findsOneWidget);
        expect(find.text('stale_alpha.dart'), findsNothing);

        // Start a 3rd hanging request, then unmount pane -> cancelSignal must fire!
        await tester.enterText(textField, 'gamma');
        await tester.pump(const Duration(milliseconds: 220));
        expect(calls.length, 3);
        expect(cancelledFlags[2], isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(cancelledFlags[2], isTrue);
      },
    );

    testWidgets(
      'filter toggles (Aa / .* / Glob), truncated badge, monospace 12.0/1.52 gutter & temporary chat isolation',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        _seedConnectedWorkspace(
          ctrl,
          isTemporaryChat: true,
          temporaryChatCwd: '/tmp/ephemeral-sandbox-99',
          activeWorkspace: '/Users/dev/forbidden-workspace',
        );

        String? capturedWsId;
        bool? capturedCase;
        bool? capturedRegex;
        String? capturedGlob;
        WorkspaceSearchMatch? openedMatch;

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: _buildTestTheme(Brightness.dark),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: WorkspaceSearchPane(
                    debounceDuration: Duration.zero,
                    onOpenMatch: (m) => openedMatch = m,
                    searchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async {
                      capturedWsId = workspaceId;
                      capturedCase = caseSensitive;
                      capturedRegex = regex;
                      capturedGlob = glob;
                      return _kSampleDarkTruncatedResult;
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('workspace-search-temp-badge')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-case')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-regex')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-glob')));
        await tester.pump(const Duration(milliseconds: 220));

        final globInput = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-glob-field')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(globInput, 'app/lib/**/*.dart');
        await tester.pump();

        final searchInput = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(searchInput, r'FresnelGlass\w+');
        await tester.pump();

        expect(capturedWsId, '/tmp/ephemeral-sandbox-99');
        expect(capturedCase, isTrue);
        expect(capturedRegex, isTrue);
        expect(capturedGlob, 'app/lib/**/*.dart');

        expect(
          find.byKey(const ValueKey('workspace-search-truncated-badge')),
          findsOneWidget,
        );
        expect(find.text('已截断'), findsOneWidget);
        expect(find.text('28 ms'), findsOneWidget);

        // Verify U3-aligned 12.0 / 1.52 + tabularFigures + StrutStyle gutter typography
        final gutterLineFinder = find.byKey(const ValueKey('search-gutter-line-531'));
        expect(gutterLineFinder, findsOneWidget);
        final gutterText = tester.widget<Text>(gutterLineFinder);
        expect(gutterText.style?.fontSize, 12.0);
        expect(gutterText.style?.height, 1.52);
        expect(
          gutterText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(gutterText.strutStyle?.forceStrutHeight, isTrue);

        // Tap a match row and verify exact path + lineNumber callback
        await tester.tap(
          find.byKey(
            const ValueKey(
              'workspace-search-match-app/lib/ui/detail/workspace_search_pane.dart:531',
            ),
          ),
        );
        await tester.pump();
        expect(openedMatch?.path, 'app/lib/ui/detail/workspace_search_pane.dart');
        expect(openedMatch?.line, 531);
      },
    );

    testWidgets(
      'SessionDetailContent quick-search pill mounts Tab 6 and match tap opens file preview at exact line number',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedConnectedWorkspace(container.read(appProvider.notifier));

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: _buildTestTheme(Brightness.light),
              home: SessionDetailContent(
                isTabletPane: false,
                initialTab: 0,
                onOpenTerminal: () {},
                onOpenWebUi: () {},
                onOpenHostDetail: (_) {},
                workspaceSearchExecutor: ({
                  required workspaceId,
                  required query,
                  required regex,
                  required caseSensitive,
                  glob,
                  maxResults,
                  path,
                  sessionId,
                  required cancelSignal,
                }) async =>
                    _kSampleLightResult,
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }

        // Quick-search pill on Tab 0 jumps cleanly to Tab 6 (Search)
        final quickSearch = find.byKey(const ValueKey('workbench-quick-search-pill'));
        expect(quickSearch, findsOneWidget);
        await tester.tap(quickSearch);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }

        expect(find.byKey(const ValueKey('workspace-search-pane')), findsOneWidget);

        final searchInput = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(searchInput, 'cancelSignal');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('workspace_search_pane.dart'), findsAtLeastNWidgets(1));
        expect(find.text('client.dart'), findsAtLeastNWidgets(1));

        // Tap line 342 hit -> opens unified FilePreviewSheet carrying L342 anchor
        final matchRow = find.byKey(
          const ValueKey(
            'workspace-search-match-app/lib/ui/detail/workspace_search_pane.dart:342',
          ),
        );
        await tester.ensureVisible(matchRow);
        await tester.pump();
        await tester.tap(matchRow);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }

        expect(find.textContaining('L342'), findsAtLeastNWidgets(1));
        expect(tester.takeException(), isNull);
      },
    );
  });

  testWidgets(
    'R3-F1 golden capture (Light grouped results, Dark regex+truncated, Dark 70dp empty & native spinner)',
    (tester) async {
      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
      }

      Future<void> configurePhone() async {
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(390 * 2.0, 844 * 2.0);
        tester.view.viewPadding = const FakeViewPadding(top: 44 * 2, bottom: 34 * 2);
        tester.view.padding = const FakeViewPadding(top: 44 * 2, bottom: 34 * 2);
      }

      // 1. Light 390x844 @2x: Search tab with grouped file results & keyword highlights
      await configurePhone();
      {
        final container = ProviderContainer();
        _seedConnectedWorkspace(container.read(appProvider.notifier));
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTestTheme(Brightness.light),
              home: DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamily: 'Roboto',
                  fontFamilyFallback: _kFallbackFamilies,
                ),
                child: RepaintBoundary(
                  key: boundaryKey,
                  child: SessionDetailContent(
                    isTabletPane: false,
                    initialTab: 0,
                    onOpenTerminal: () {},
                    onOpenWebUi: () {},
                    onOpenHostDetail: (_) {},
                    workspaceSearchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async =>
                        _kSampleLightResult,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workbench-quick-search-pill')));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        final input = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(input, 'cancelSignal');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 120));
        expect(tester.takeException(), isNull);
        expect(find.text('5 处命中 · 2 个文件'), findsOneWidget);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$captureDir/after_light.png',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        container.dispose();
      }

      // 2. Dark 390x844 @2x: Regex + Case + Glob + Truncated badge + gutter highlight
      await configurePhone();
      {
        final container = ProviderContainer();
        _seedConnectedWorkspace(container.read(appProvider.notifier));
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTestTheme(Brightness.dark),
              home: DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamily: 'Roboto',
                  fontFamilyFallback: _kFallbackFamilies,
                ),
                child: RepaintBoundary(
                  key: boundaryKey,
                  child: SessionDetailContent(
                    isTabletPane: false,
                    initialTab: 0,
                    onOpenTerminal: () {},
                    onOpenWebUi: () {},
                    onOpenHostDetail: (_) {},
                    workspaceSearchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async =>
                        _kSampleDarkTruncatedResult,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workbench-quick-search-pill')));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-case')));
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-regex')));
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-glob')));
        await tester.pump(const Duration(milliseconds: 220));
        final globInput = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-glob-field')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(globInput, 'app/lib/**/*.dart');
        await tester.pump(const Duration(milliseconds: 40));
        final input = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(input, r'FresnelGlass\w+');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 120));
        expect(tester.takeException(), isNull);
        expect(find.text('已截断'), findsOneWidget);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$captureDir/after_dark.png',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        container.dispose();
      }

      // 3. Dark 390x844 @2x: Frameless 70dp no-match empty state
      await configurePhone();
      {
        final container = ProviderContainer();
        _seedConnectedWorkspace(container.read(appProvider.notifier));
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTestTheme(Brightness.dark),
              home: DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamily: 'Roboto',
                  fontFamilyFallback: _kFallbackFamilies,
                ),
                child: RepaintBoundary(
                  key: boundaryKey,
                  child: SessionDetailContent(
                    isTabletPane: false,
                    initialTab: 0,
                    onOpenTerminal: () {},
                    onOpenWebUi: () {},
                    onOpenHostDetail: (_) {},
                    workspaceSearchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async =>
                        const WorkspaceSearchResult(
                      ok: true,
                      query: 'legacyDshHook',
                      engine: 'rg',
                      truncated: false,
                      durationMs: 7,
                      totalMatches: 0,
                      matches: [],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workbench-quick-search-pill')));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workspace-search-toggle-case')));
        await tester.pump(const Duration(milliseconds: 40));
        final input = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(input, 'legacyDshHook');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 120));
        expect(
          find.byKey(const ValueKey('workspace-search-no-match-empty')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$captureDir/empty_dark.png',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        container.dispose();
      }

      // 4. Dark 390x844 @2x: Open-canvas native CupertinoActivityIndicator loading state
      await configurePhone();
      {
        final container = ProviderContainer();
        _seedConnectedWorkspace(container.read(appProvider.notifier));
        final boundaryKey = GlobalKey();
        final hang = Completer<WorkspaceSearchResult>();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTestTheme(Brightness.dark),
              home: DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamily: 'Roboto',
                  fontFamilyFallback: _kFallbackFamilies,
                ),
                child: RepaintBoundary(
                  key: boundaryKey,
                  child: SessionDetailContent(
                    isTabletPane: false,
                    initialTab: 0,
                    onOpenTerminal: () {},
                    onOpenWebUi: () {},
                    onOpenHostDetail: (_) {},
                    workspaceSearchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) =>
                        hang.future,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.tap(find.byKey(const ValueKey('workbench-quick-search-pill')));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        final input = find.descendant(
          of: find.byKey(const ValueKey('workspace-search-input')),
          matching: find.byType(CupertinoTextField),
        );
        await tester.enterText(input, 'AgentKernelPort');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          find.byKey(const ValueKey('workspace-search-loading')),
          findsOneWidget,
        );
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        expect(tester.takeException(), isNull);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$captureDir/loading_dark.png',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        container.dispose();
      }

      tester.view.reset();
    },
  );
}
