import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/detail/checkpoint_diff_sheet.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealMacOsFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          final bytes = await f.readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('.AppleSystemUIFont', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('CupertinoSystemText', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('CupertinoSystemDisplay', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);

  // Load CupertinoIcons from package_config or pub cache so icons render crisply.
  String? cupertinoTtf;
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
                  : Directory(
                      pkgConfig.parent.uri.resolve(rootUri).toFilePath(),
                    );
              final candidate = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(candidate).existsSync()) {
                cupertinoTtf = candidate;
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf == null) {
    final home = Platform.environment['HOME'] ?? '';
    final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
    if (pubCacheDir.existsSync()) {
      for (final entry in pubCacheDir.listSync()) {
        if (entry is Directory && entry.path.contains('cupertino_icons-')) {
          final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
          if (File(candidate).existsSync()) {
            cupertinoTtf = candidate;
            break;
          }
        }
      }
    }
  }
  if (cupertinoTtf != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
  }
}

class _MinimalAgentKernelPort implements AgentKernelPort {
  _MinimalAgentKernelPort(this._delegate);

  final AgentKernelPort _delegate;

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'minimal-agent',
        displayName: 'Generic Agent Kernel',
        shortName: 'AgentCore',
        configPathHint: '~/.agent/config.json',
        installGuide: 'agent serve',
      );

  @override
  KernelCapabilities get capabilities => const KernelCapabilities.minimal();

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

const _sampleCheckpoint = CheckpointSummary(
  id: 'ckpt-r4f2-001',
  label: '重构液态玻璃渲染引擎前备份',
  branch: 'feat/checkpoint-diff-r4f2',
  createdAtMs: 1766074200000,
  treeSha: '8ca37ef9a21b40d5c8e3f',
);

const _sampleDiffMain = '''
diff --git a/app/lib/ui/detail/checkpoint_diff_sheet.dart b/app/lib/ui/detail/checkpoint_diff_sheet.dart
index 1029ab3..74cc21e 100644
--- a/app/lib/ui/detail/checkpoint_diff_sheet.dart
+++ b/app/lib/ui/detail/checkpoint_diff_sheet.dart
@@ -128,8 +128,11 @@ class _CheckpointDiffSheetState
   bool _loading = false;
-  bool _createBackupBeforeRestore = false;
-  bool _allowPartialSelection = false;
+  bool _createBackupBeforeRestore = true;
+  bool _allowPartialSelection = true;
+  final Set<String> _selectedPaths = <String>{};
   String? _activePreviewPath;
@@ -240,5 +243,8 @@ Future<void> _executeRollback() async
   final resp = await client.restoreWorkspaceCheckpoint(
     scope.scopeId,
     checkpointId: widget.checkpoint.id,
-    skipAutoBackup: true,
+    paths: orderedSelected,
+    skipAutoBackup: !_createBackupBeforeRestore,
+    sessionId: scope.sessionId,
   );
''';

const _sampleDiffSecondary = '''
diff --git a/app/lib/ui/detail/session_detail_page.dart b/app/lib/ui/detail/session_detail_page.dart
index 9ab120f..3fe882a 100644
--- a/app/lib/ui/detail/session_detail_page.dart
+++ b/app/lib/ui/detail/session_detail_page.dart
@@ -5478,6 +5478,7 @@ Widget _buildCheckpointTile
   GrassBagSecondaryGlassButton(
-    label: '回滚',
+    label: '预览回滚',
     height: 30,
-    onTap: () => ctrl.restoreWorkspaceCheckpoint(id),
+    onTap: () => _openCheckpointDiffPreview(sheetCtx, ckpt),
   );
''';

const _sampleDiffAdded = '''
diff --git a/app/lib/ui/detail/rollback_guard_notes.md b/app/lib/ui/detail/rollback_guard_notes.md
new file mode 100644
--- /dev/null
+++ b/app/lib/ui/detail/rollback_guard_notes.md
@@ -0,0 +1,4 @@
+# Checkpoint Rollback Safety
+- Always create a shadow backup snapshot before partial restore.
+- Keep untracked sibling files untouched unless explicitly checked.
+- Degrade gracefully on minimal kernels and temporary chat sessions.
''';

WorkspaceCheckpointDiffResult _buildSampleDiffResult({
  bool includeBinary = false,
}) {
  final files = <WorkspaceCheckpointDiffFile>[
    const WorkspaceCheckpointDiffFile(
      path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
      status: 'modified',
      additions: 14,
      deletions: 4,
      diff: _sampleDiffMain,
    ),
    const WorkspaceCheckpointDiffFile(
      path: 'app/lib/ui/detail/session_detail_page.dart',
      status: 'modified',
      additions: 6,
      deletions: 3,
      diff: _sampleDiffSecondary,
    ),
    const WorkspaceCheckpointDiffFile(
      path: 'app/lib/ui/detail/rollback_guard_notes.md',
      status: 'added',
      additions: 4,
      deletions: 0,
      diff: _sampleDiffAdded,
    ),
    if (includeBinary)
      const WorkspaceCheckpointDiffFile(
        path: 'app/assets/brand/icon_preview.png',
        status: 'modified',
        additions: 0,
        deletions: 0,
        binary: true,
        diff: '',
      ),
  ];
  return WorkspaceCheckpointDiffResult(
    checkpointId: _sampleCheckpoint.id,
    files: files,
    diff: '$_sampleDiffMain\n$_sampleDiffSecondary\n$_sampleDiffAdded',
    totalAdditions: files.fold<int>(0, (s, f) => s + f.additions),
    totalDeletions: files.fold<int>(0, (s, f) => s + f.deletions),
    checkpoint: const {
      'id': 'ckpt-r4f2-001',
      'label': '重构液态玻璃渲染引擎前备份',
      'branch': 'feat/checkpoint-diff-r4f2',
    },
  );
}

Capabilities _buildCapabilities({
  bool filesOk = true,
  List<String> filesFeatures = const [
    'browse',
    'changes',
    'gitOps',
    'checkpoints',
    'checkpointDiff',
    'checkpointPartialRestore',
  ],
  Map<String, dynamic> rawCaps = const {
    'checkpointDiff': true,
    'checkpointPartialRestore': true,
  },
}) {
  return Capabilities.fromJson({
    'v': 1,
    'bootId': 'boot-r4f2',
    'capabilities': rawCaps,
    'domains': {
      'files': {
        'ok': filesOk,
        'features': filesFeatures,
      },
    },
  });
}

GrassBagAppState _seedReadyState(
  GrassBagController ctrl, {
  GrassBagGlassTier glassTier = GrassBagGlassTier.liquid,
  ConnectionPhase phase = ConnectionPhase.connected,
  bool isTemporaryChat = false,
  bool directMode = false,
  AgentKernelPort? kernel,
  Capabilities? liveCapabilities,
  String workspace = '/Users/dev/projects/grassbag',
}) {
  const session = ChatSessionItem(
    id: 'sess-r4f2-demo',
    title: 'Checkpoint 局部回滚预览',
    group: '今天',
    cwd: '/Users/dev/projects/grassbag',
  );
  final host = ctrl.state.localHost.copyWith(
    online: phase == ConnectionPhase.connected,
    bridged: !directMode,
    directMode: directMode,
  );
  final next = ctrl.state.copyWith(
    onboardingCompleted: true,
    connectionPhase: phase,
    glassTier: glassTier,
    isTemporaryChat: isTemporaryChat,
    hosts: [host],
    sessions: const [session],
    activeSessionId: isTemporaryChat ? null : session.id,
    activeWorkspace: workspace,
    kernel: kernel ?? ctrl.state.kernel,
    liveCapabilities: liveCapabilities ?? _buildCapabilities(),
  );
  ctrl.state = next;
  return next;
}

Widget _wrapHarness(
  Widget child, {
  required ProviderContainer container,
  required Brightness brightness,
  GlobalKey? boundaryKey,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool useRealFonts = false,
  bool withAtmosphericBackdrop = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = useRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  Widget home = child;
  if (withAtmosphericBackdrop) {
    home = GrassBagGlassPage(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Subtle atmospheric backdrop so optical Liquid Glass sheet refraction
          // reads crisply in both light and pure neutral dark mode.
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: brightness == Brightness.dark
                    ? const [
                        Color(0xFF0A0C10),
                        Color(0xFF10131A),
                        Color(0xFF0B0D12),
                      ]
                    : const [
                        Color(0xFFEEF3F9),
                        Color(0xFFF6F8FB),
                        Color(0xFFE7EFF7),
                      ],
              ),
            ),
          ),
          // Soft ambient color orbs behind the frosted glass sheet
          Positioned(
            top: -40,
            right: -30,
            child: Container(
              width: 220,
              height: 220,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    tokens.primary.withValues(
                      alpha: brightness == Brightness.dark ? 0.14 : 0.16,
                    ),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 80,
            left: -40,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    tokens.ok.withValues(
                      alpha: brightness == Brightness.dark ? 0.10 : 0.11,
                    ),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          SafeArea(child: child),
        ],
      ),
    );
  }

  Widget app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (context, inner) {
      Widget body = GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          child: GrassBagGlobalToastHost(
            child: inner ?? const SizedBox.shrink(),
          ),
        ),
      );
      if (useRealFonts) {
        body = DefaultTextStyle.merge(
          style: const TextStyle(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: ['SFPro', 'ArialUnicode'],
          ),
          child: body,
        );
      }
      return body;
    },
    home: Scaffold(
      backgroundColor: brightness == Brightness.dark
          ? const Color(0xFF0B0D12)
          : const Color(0xFFF2F5FA),
      body: home,
    ),
  );

  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }

  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: app,
    ),
  );
}

Future<void> _maybeCapturePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_R4F2_CAPTURE_DIR']?.trim() ?? '';
  if (dir.isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    await File('${outDir.path}/$filename')
        .writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
  });

  tearDown(() {
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
  });

  group('CheckpointDiffSheet pure models & capability gating', () {
    test('CheckpointSummary.fromMap formats label, shortSha, and time cleanly',
        () {
      final summary = CheckpointSummary.fromMap({
        'id': 'ckpt-123456',
        'label': '重构前快照',
        'branch': 'main',
        'createdAt': DateTime(2026, 12, 18, 9, 5).millisecondsSinceEpoch,
        'treeSha': 'abcdef1234567890',
      });
      expect(summary.id, 'ckpt-123456');
      expect(summary.label, '重构前快照');
      expect(summary.branch, 'main');
      expect(summary.shortSha, 'abcdef1');
      expect(summary.formattedTime, '12/18 09:05');

      final fallback = CheckpointSummary.fromMap({'id': 'ckpt-fallback'});
      expect(fallback.label, 'ckpt-fallback');
      expect(fallback.formattedTime, isEmpty);
    });

    test('computeCheckpointSelectionStats aggregates full, partial, and empty',
        () {
      final diff = _buildSampleDiffResult();
      final all = computeCheckpointSelectionStats(
        diff.files,
        diff.files.map((f) => f.path).toSet(),
      );
      expect(all.allSelected, isTrue);
      expect(all.noneSelected, isFalse);
      expect(all.selectedFiles, 3);
      expect(all.selectedAdditions, 24);
      expect(all.selectedDeletions, 7);

      final partial = computeCheckpointSelectionStats(
        diff.files,
        {'app/lib/ui/detail/checkpoint_diff_sheet.dart'},
      );
      expect(partial.isPartialSelection, isTrue);
      expect(partial.selectedFiles, 1);
      expect(partial.selectedAdditions, 14);
      expect(partial.selectedDeletions, 4);

      final empty = computeCheckpointSelectionStats(diff.files, const {});
      expect(empty.noneSelected, isTrue);
      expect(empty.selectedAdditions, 0);
      expect(empty.selectedDeletions, 0);
    });

    test('resolveCheckpointDiffScope enforces temporary chat isolation', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final normalState = _seedReadyState(ctrl);
      final normalScope = resolveCheckpointDiffScope(normalState);
      expect(normalScope.isTemporary, isFalse);
      expect(normalScope.scopeId, 'sess-r4f2-demo');
      expect(normalScope.sessionId, 'sess-r4f2-demo');

      final tempState = _seedReadyState(
        ctrl,
        isTemporaryChat: true,
        workspace: '/Users/dev/projects/persistent-repo',
      );
      final tempScope = resolveCheckpointDiffScope(tempState);
      expect(tempScope.isTemporary, isTrue);
      expect(tempScope.scopeId, isNot('/Users/dev/projects/persistent-repo'));
    });

    test('resolveCheckpointDiffAvailability gates kernel, temp, offline, host',
        () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final baseKernel = ctrl.state.kernel;

      final readyState = _seedReadyState(ctrl);
      final readyScope = resolveCheckpointDiffScope(readyState);
      expect(
        resolveCheckpointDiffAvailability(
          readyState,
          scope: readyScope,
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        CheckpointDiffAvailability.ready,
      );

      final tempState = _seedReadyState(ctrl, isTemporaryChat: true);
      expect(
        resolveCheckpointDiffAvailability(
          tempState,
          scope: resolveCheckpointDiffScope(tempState),
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        CheckpointDiffAvailability.temporaryChatUnsupported,
      );

      final minKernelState = _seedReadyState(
        ctrl,
        kernel: _MinimalAgentKernelPort(baseKernel),
      );
      expect(
        resolveCheckpointDiffAvailability(
          minKernelState,
          scope: resolveCheckpointDiffScope(minKernelState),
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        CheckpointDiffAvailability.kernelUnsupported,
      );

      final offlineState = _seedReadyState(
        ctrl,
        phase: ConnectionPhase.disconnected,
        kernel: baseKernel,
      );
      expect(
        resolveCheckpointDiffAvailability(
          offlineState,
          scope: resolveCheckpointDiffScope(offlineState),
          hasLiveClient: false,
          isVanillaDirect: false,
        ),
        CheckpointDiffAvailability.offline,
      );

      final directState = _seedReadyState(
        ctrl,
        directMode: true,
        kernel: baseKernel,
      );
      expect(
        resolveCheckpointDiffAvailability(
          directState,
          scope: resolveCheckpointDiffScope(directState),
          hasLiveClient: true,
          isVanillaDirect: true,
        ),
        CheckpointDiffAvailability.directModeUnsupported,
      );

      final legacyHostState = _seedReadyState(
        ctrl,
        kernel: baseKernel,
        liveCapabilities: _buildCapabilities(
          filesFeatures: const ['browse', 'checkpoints'],
          rawCaps: const {},
        ),
      );
      expect(
        resolveCheckpointDiffAvailability(
          legacyHostState,
          scope: resolveCheckpointDiffScope(legacyHostState),
          hasLiveClient: true,
          isVanillaDirect: false,
        ),
        CheckpointDiffAvailability.hostCapabilityUnsupported,
      );
      expect(
        resolveSupportsPartialCheckpointRestore(legacyHostState),
        isFalse,
      );
    });
  });

  group('CheckpointDiffSheet interactions & guardrails', () {
    testWidgets(
      'supports per-file selection, select-all/invert, diff switching, auto-backup toggle, and partial restore',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedReadyState(
          container.read(appProvider.notifier),
          glassTier: GrassBagGlassTier.frosted,
        );

        final diffData = _buildSampleDiffResult(includeBinary: true);
        List<String>? capturedPaths;
        bool? capturedBackup;
        CheckpointRestoreOutcome? closedOutcome;

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(10),
              child: CheckpointDiffSheet(
                checkpoint: _sampleCheckpoint,
                diffLoader: ({
                  required workspaceId,
                  required checkpointId,
                  sessionId,
                  required cancelSignal,
                }) async =>
                    diffData,
                restoreExecutor: ({
                  required workspaceId,
                  required checkpointId,
                  paths,
                  required createBackupBeforeRestore,
                  sessionId,
                }) async {
                  capturedPaths = paths;
                  capturedBackup = createBackupBeforeRestore;
                  return CheckpointRestoreOutcome(
                    restored: true,
                    partial: true,
                    restoredPaths: paths ?? const [],
                    backupCheckpointId: 'ckpt-backup-auto',
                  );
                },
                onClose: (outcome) => closedOutcome = outcome,
              ),
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
          ),
        );

        await tester.pumpAndSettle();

        // Header summary & initial state
        expect(find.text('重构液态玻璃渲染引擎前备份'), findsOneWidget);
        expect(find.text('已选 4/4 文件'), findsOneWidget);
        expect(find.text('回滚全部 4 个文件'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('ckpt-diff-dual-gutter')),
          findsWidgets,
        );

        // Uncheck one file -> partial selection label updates
        await tester.tap(
          find.byKey(
            const ValueKey(
              'ckpt-file-checkbox-app/lib/ui/detail/session_detail_page.dart',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('已选 3/4 文件'), findsOneWidget);
        expect(find.text('回滚所选 3 个文件'), findsOneWidget);

        // Invert selection -> selects ONLY session_detail_page.dart (1/4)
        await tester.tap(find.byKey(const ValueKey('ckpt-invert-select-btn')));
        await tester.pumpAndSettle();
        expect(find.text('已选 1/4 文件'), findsOneWidget);
        expect(find.text('回滚所选 1 个文件'), findsOneWidget);

        // Select all -> 4/4, then deselect all -> 0/4 disables confirm button
        await tester.tap(find.byKey(const ValueKey('ckpt-select-all-btn')));
        await tester.pumpAndSettle();
        expect(find.text('已选 4/4 文件'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('ckpt-select-all-btn')));
        await tester.pumpAndSettle();
        expect(find.text('已选 0/4 文件'), findsOneWidget);
        expect(find.text('请选择要回滚的文件'), findsOneWidget);

        // Tapping disabled confirm button does NOT invoke restoreExecutor
        await tester.tap(find.byKey(const ValueKey('ckpt-confirm-rollback-btn')));
        await tester.pumpAndSettle();
        expect(capturedPaths, isNull);

        // Switch preview to newly-added file & binary file
        await tester.tap(
          find.byKey(
            const ValueKey(
              'ckpt-file-row-app/lib/ui/detail/rollback_guard_notes.md',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('勾选回滚后将从工作区移除'), findsOneWidget);

        await tester.tap(
          find.byKey(
            const ValueKey(
              'ckpt-file-row-app/assets/brand/icon_preview.png',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('二进制文件变更'), findsOneWidget);

        // Select two specific files and toggle auto-backup OFF then execute
        await tester.tap(
          find.byKey(
            const ValueKey(
              'ckpt-file-checkbox-app/lib/ui/detail/checkpoint_diff_sheet.dart',
            ),
          ),
        );
        await tester.tap(
          find.byKey(
            const ValueKey(
              'ckpt-file-checkbox-app/lib/ui/detail/rollback_guard_notes.md',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('回滚所选 2 个文件'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('ckpt-auto-backup-switch')));
        await tester.pumpAndSettle();
        expect(find.textContaining('已关闭保护备份'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('ckpt-confirm-rollback-btn')));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }

        expect(
          capturedPaths,
          const [
            'app/lib/ui/detail/checkpoint_diff_sheet.dart',
            'app/lib/ui/detail/rollback_guard_notes.md',
          ],
        );
        expect(capturedBackup, isFalse);
        expect(closedOutcome?.restored, isTrue);
        expect(closedOutcome?.partial, isTrue);

        // Drain toast & controller background timers cleanly before teardown.
        container.read(appProvider.notifier).dismissToast();
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      're-entrancy guard prevents duplicate rollback and surfaces inline error cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedReadyState(
          container.read(appProvider.notifier),
          glassTier: GrassBagGlassTier.frosted,
        );

        var restoreCalls = 0;
        final pendingRestore = Completer<CheckpointRestoreOutcome>();

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(10),
              child: CheckpointDiffSheet(
                checkpoint: _sampleCheckpoint,
                initialDiff: _buildSampleDiffResult(),
                restoreExecutor: ({
                  required workspaceId,
                  required checkpointId,
                  paths,
                  required createBackupBeforeRestore,
                  sessionId,
                }) {
                  restoreCalls++;
                  return pendingRestore.future;
                },
              ),
            ),
            container: container,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.frosted,
          ),
        );
        await tester.pumpAndSettle();

        // Tap confirm twice rapidly while in-flight
        final confirmBtn =
            find.byKey(const ValueKey('ckpt-confirm-rollback-btn'));
        await tester.tap(confirmBtn);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(confirmBtn);
        await tester.pump(const Duration(milliseconds: 40));

        expect(restoreCalls, 1);
        expect(find.text('正在回滚…'), findsOneWidget);
        expect(find.byType(GrassBagActivityIndicator), findsOneWidget);

        // Complete with error -> keeps sheet open and shows error banner
        pendingRestore.complete(
          const CheckpointRestoreOutcome(
            restored: false,
            errorMessage: '工作区文件被外部进程锁定，请稍后重试',
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('ckpt-restore-error-banner')),
          findsOneWidget,
        );
        expect(find.textContaining('被外部进程锁定'), findsOneWidget);
        expect(find.text('回滚全部 3 个文件'), findsOneWidget);
      },
    );

    testWidgets(
      'empty diff, minimal kernel, temporary chat, offline, and in-flight cancel behave gracefully',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        // 1) Empty diff -> frameless 70dp empty state
        _seedReadyState(ctrl, glassTier: GrassBagGlassTier.frosted);
        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(10),
              child: CheckpointDiffSheet(
                checkpoint: _sampleCheckpoint,
                initialDiff: const WorkspaceCheckpointDiffResult(
                  checkpointId: 'ckpt-r4f2-001',
                  files: [],
                  diff: '',
                ),
              ),
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
        expect(find.text('当前工作区与该快照完全一致'), findsOneWidget);

        // 2) Minimal kernel -> zero DSH hardcoding, uses kernelShortName
        final baseKernel = ctrl.state.kernel;
        _seedReadyState(
          ctrl,
          glassTier: GrassBagGlassTier.frosted,
          kernel: _MinimalAgentKernelPort(baseKernel),
        );
        await tester.pumpAndSettle();
        expect(find.text('当前内核暂不支持快照差异预览'), findsOneWidget);
        expect(find.textContaining('AgentCore'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);

        // 3) Temporary chat -> sandbox isolation empty state
        _seedReadyState(
          ctrl,
          glassTier: GrassBagGlassTier.frosted,
          kernel: baseKernel,
          isTemporaryChat: true,
        );
        await tester.pumpAndSettle();
        expect(find.text('临时聊天不支持快照回滚'), findsOneWidget);

        // 4) In-flight diff load cancels cleanly on dispose
        _seedReadyState(
          ctrl,
          glassTier: GrassBagGlassTier.frosted,
          kernel: baseKernel,
          isTemporaryChat: false,
        );
        var cancelled = false;
        final neverDone = Completer<WorkspaceCheckpointDiffResult>();
        await tester.pumpWidget(
          _wrapHarness(
            CheckpointDiffSheet(
              key: const ValueKey('cancel-test-sheet'),
              checkpoint: _sampleCheckpoint,
              diffLoader: ({
                required workspaceId,
                required checkpointId,
                sessionId,
                required cancelSignal,
              }) {
                cancelSignal.then((_) => cancelled = true);
                return neverDone.future;
              },
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.byType(GrassBagLoadingIndicator), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(cancelled, isTrue);
      },
    );

    testWidgets(
      'SessionDetailContent mounts checkpoint preview entry without breaking Search Tab 6 or Diffs tab',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedReadyState(
          container.read(appProvider.notifier),
          glassTier: GrassBagGlassTier.frosted,
          isTemporaryChat: true,
        );

        await tester.pumpWidget(
          _wrapHarness(
            SessionDetailContent(
              isTabletPane: false,
              initialTab: 1,
              onOpenTerminal: () {},
              onOpenWebUi: () {},
              onOpenHostDetail: (_) {},
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        // Tab 6 Search still present in segmented bar
        expect(find.text('搜索'), findsOneWidget);
        expect(find.text('代码快照'), findsOneWidget);

        // Tapping 代码快照 in temporary chat opens graceful degradation CheckpointDiffSheet
        await tester.tap(find.text('代码快照'));
        await tester.pumpAndSettle();
        expect(find.text('临时聊天不支持快照回滚'), findsOneWidget);
      },
    );
  });

  group('R4-F2 Apple iOS 27 Liquid Glass 2x comparison renders', () {
    Future<void> pumpOpticalLiquidFrames(WidgetTester tester) async {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 45));
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }

    testWidgets('renders Light 390x844 @2x checkpoint diff rollback sheet',
        (tester) async {
      await tester.runAsync(_loadRealMacOsFontsForScreenshots);
      await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 24);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 24);
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      _seedReadyState(
        container.read(appProvider.notifier),
        glassTier: GrassBagGlassTier.liquid,
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 744),
                child: CheckpointDiffSheet(
                  checkpoint: _sampleCheckpoint,
                  initialDiff: _buildSampleDiffResult(),
                ),
              ),
            ),
          ),
          container: container,
          brightness: Brightness.light,
          boundaryKey: boundaryKey,
          tier: GrassBagGlassTier.liquid,
          useRealFonts: true,
          withAtmosphericBackdrop: true,
        ),
      );
      await pumpOpticalLiquidFrames(tester);

      // Uncheck one file to highlight partial rollback UX clearly (2/3 files)
      await tester.tap(
        find.byKey(
          const ValueKey(
            'ckpt-file-checkbox-app/lib/ui/detail/rollback_guard_notes.md',
          ),
        ),
      );
      await pumpOpticalLiquidFrames(tester);

      expect(find.text('已选 2/3 文件'), findsOneWidget);
      expect(find.text('回滚所选 2 个文件'), findsOneWidget);
      await _maybeCapturePng(
        tester,
        boundaryKey,
        'r4-f2-checkpoint-diff-light.png',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('renders Dark 390x844 @2x checkpoint diff rollback sheet',
        (tester) async {
      await tester.runAsync(_loadRealMacOsFontsForScreenshots);
      await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 24);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 24);
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      _seedReadyState(
        container.read(appProvider.notifier),
        glassTier: GrassBagGlassTier.liquid,
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 744),
                child: CheckpointDiffSheet(
                  checkpoint: _sampleCheckpoint,
                  initialDiff: _buildSampleDiffResult(),
                ),
              ),
            ),
          ),
          container: container,
          brightness: Brightness.dark,
          boundaryKey: boundaryKey,
          tier: GrassBagGlassTier.liquid,
          useRealFonts: true,
          withAtmosphericBackdrop: true,
        ),
      );
      await pumpOpticalLiquidFrames(tester);

      expect(find.text('回滚全部 3 个文件'), findsOneWidget);
      await _maybeCapturePng(
        tester,
        boundaryKey,
        'r4-f2-checkpoint-diff-dark.png',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets(
      'renders Wide Dual-Pane + Frameless 70dp Empty/Degraded @2x showcase',
      (tester) async {
        await tester.runAsync(_loadRealMacOsFontsForScreenshots);
        await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());
        tester.view.physicalSize = const Size(980, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final readyContainer = ProviderContainer();
        final degradedContainer = ProviderContainer();
        addTearDown(readyContainer.dispose);
        addTearDown(degradedContainer.dispose);

        _seedReadyState(
          readyContainer.read(appProvider.notifier),
          glassTier: GrassBagGlassTier.liquid,
        );
        final degradedCtrl = degradedContainer.read(appProvider.notifier);
        _seedReadyState(
          degradedCtrl,
          glassTier: GrassBagGlassTier.liquid,
          kernel: _MinimalAgentKernelPort(degradedCtrl.state.kernel),
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Top: Wide Dual-Pane Checkpoint Diff Preview (940 x 540)
                  SizedBox(
                    height: 540,
                    child: CheckpointDiffSheet(
                      checkpoint: _sampleCheckpoint,
                      initialDiff: _buildSampleDiffResult(),
                      showDragHandle: false,
                    ),
                  ),
                  const SizedBox(height: 18),
                  // Bottom: Side-by-side Frameless 70dp Empty & Degraded States
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: CheckpointDiffSheet(
                            checkpoint: _sampleCheckpoint,
                            initialDiff: const WorkspaceCheckpointDiffResult(
                              checkpointId: 'ckpt-r4f2-001',
                              files: [],
                              diff: '',
                            ),
                            showDragHandle: false,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: UncontrolledProviderScope(
                            container: degradedContainer,
                            child: const CheckpointDiffSheet(
                              checkpoint: _sampleCheckpoint,
                              showDragHandle: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            container: readyContainer,
            brightness: Brightness.dark,
            boundaryKey: boundaryKey,
            tier: GrassBagGlassTier.liquid,
            useRealFonts: true,
            withAtmosphericBackdrop: true,
          ),
        );
        await pumpOpticalLiquidFrames(tester);

        expect(find.byType(GrassBagFramelessEmptyState), findsNWidgets(2));
        expect(find.text('当前工作区与该快照完全一致'), findsOneWidget);
        expect(find.text('当前内核暂不支持快照差异预览'), findsOneWidget);

        await _maybeCapturePng(
          tester,
          boundaryKey,
          'r4-f2-checkpoint-diff-empty-and-wide.png',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        readyContainer.dispose();
        degradedContainer.dispose();
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });
}
