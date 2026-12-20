import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;
import 'package:xterm/xterm.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';

enum _ModLatch { off, once, locked }

enum _TermBackend { remoteWs, androidLocal, simulated }

class _CachedHostTerminalState {
  _CachedHostTerminalState({
    required this.tabs,
    required this.activeIndex,
    required this.tabLabelSeq,
  });

  final List<_LocalTermTab> tabs;
  final int activeIndex;
  final int tabLabelSeq;
}

class _TerminalSessionStore {
  final Map<String, _CachedHostTerminalState> _byHost = <String, _CachedHostTerminalState>{};
  StreamSubscription<NativeEvent>? _bgNativeSub;

  _CachedHostTerminalState? take(String hostId) {
    final res = _byHost.remove(hostId);
    _syncBgNativeSubscription();
    return res;
  }

  void save(
    String hostId, {
    required List<_LocalTermTab> tabs,
    required int activeIndex,
    required int tabLabelSeq,
  }) {
    if (hostId.isEmpty || tabs.isEmpty) {
      _byHost.remove(hostId);
      _syncBgNativeSubscription();
      return;
    }
    _byHost[hostId] = _CachedHostTerminalState(
      tabs: tabs,
      activeIndex: activeIndex.clamp(0, tabs.length - 1),
      tabLabelSeq: tabLabelSeq,
    );
    _syncBgNativeSubscription();
  }

  void _syncBgNativeSubscription() {
    final hasLocalTabs = _byHost.values.any(
      (entry) => entry.tabs.any((t) => !t.closed && t.backend == _TermBackend.androidLocal),
    );
    if (hasLocalTabs) {
      _bgNativeSub ??= GrassBagNativeBridge.instance.events.listen(_onBgNativeEvent);
    } else {
      final sub = _bgNativeSub;
      _bgNativeSub = null;
      if (sub != null) {
        unawaited(sub.cancel());
      }
    }
  }

  /// Captures Android local Ubuntu shell output while `TerminalPage` is unmounted (e.g. user
  /// returned to Chat while `npm run build` / `apt` / `pytest` runs in the background)!
  void _onBgNativeEvent(NativeEvent evt) {
    if (evt.type != 'local_term_data' &&
        evt.type != 'local_term_mode' &&
        evt.type != 'local_term_exit') {
      return;
    }
    final id = evt.data['tabId']?.toString();
    if (id == null || id.isEmpty) return;
    _LocalTermTab? matched;
    for (final state in _byHost.values) {
      for (final t in state.tabs) {
        if (t.id == id && t.backend == _TermBackend.androidLocal && !t.closed) {
          matched = t;
          break;
        }
      }
      if (matched != null) break;
    }
    if (matched == null || matched.attachedState != null) return;
    if (evt.type == 'local_term_data') {
      final text = evt.data['data']?.toString() ?? '';
      if (text.isNotEmpty) {
        matched.terminal.write(
          matched.isLocalPty ? text : text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'),
        );
      }
    } else if (evt.type == 'local_term_mode') {
      matched.isLocalPty = evt.data['isPty'] == true;
      matched.localModeLocked = true;
    } else if (evt.type == 'local_term_exit') {
      final code = evt.data['exitCode'] ?? 0;
      matched.terminal.write('\r\n\x1b[90m[进程已退出 code=$code]\x1b[0m\r\n');
      matched.exited = true;
    }
  }

  void purgeTemporaryTabs({
    required bool isStillTemporary,
    int? keepRenderGen,
  }) {
    final emptyHosts = <String>[];
    for (final entry in _byHost.entries) {
      final keep = <_LocalTermTab>[];
      for (final tab in entry.value.tabs) {
        final shouldPurge = tab.isTemporaryScope &&
            (!isStillTemporary ||
                (keepRenderGen != null && tab.temporaryRenderGen != keepRenderGen));
        if (shouldPurge) {
          tab.closed = true;
          tab.disposeResources();
          _closeTabBackendAndOwnedSession(tab, closeRemotePty: true);
        } else if (!tab.closed) {
          keep.add(tab);
        }
      }
      if (keep.isEmpty) {
        emptyHosts.add(entry.key);
      } else if (keep.length != entry.value.tabs.length) {
        _byHost[entry.key] = _CachedHostTerminalState(
          tabs: keep,
          activeIndex: entry.value.activeIndex.clamp(0, keep.length - 1),
          tabLabelSeq: entry.value.tabLabelSeq,
        );
      }
    }
    for (final h in emptyHosts) {
      _byHost.remove(h);
    }
    _syncBgNativeSubscription();
  }

  void clearHost(String hostId) {
    final prev = _byHost.remove(hostId);
    _syncBgNativeSubscription();
    if (prev == null) return;
    for (final tab in prev.tabs) {
      tab.closed = true;
      tab.disposeResources();
      _closeTabBackendAndOwnedSession(tab, closeRemotePty: true);
    }
  }

  void disposeAll() {
    final sub = _bgNativeSub;
    _bgNativeSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    final keys = _byHost.keys.toList(growable: false);
    for (final k in keys) {
      clearHost(k);
    }
  }
}

void _closeTabBackendAndOwnedSession(
  _LocalTermTab tab, {
  GbridgeClient? fallbackClient,
  bool closeRemotePty = true,
}) {
  if (tab.isTemporaryScope || tab.ownedEphemeralSessionId != null) {
    tab.lineBuffer.clear();
    tab.terminal.write('\x1bc\x1b[3J\x1b[2J\x1b[H');
  }
  if (tab.backend == _TermBackend.androidLocal) {
    unawaited(GrassBagNativeBridge.instance.closeLocalShell(tab.id));
  } else if (tab.backend == _TermBackend.remoteWs) {
    final owner = tab.ownerClient ?? fallbackClient;
    if (owner != null) {
      if (tab.wsChannel != null) {
        owner.stream.unsubscribe(tab.wsChannel!);
      }
      if (closeRemotePty && tab.remoteTermId != null && tab.remoteTermId!.isNotEmpty) {
        unawaited(
          owner
              .closeTerminal(tab.remoteTermId!, sessionId: tab.remoteSessionId)
              .catchError((_) => const <String, dynamic>{}),
        );
      }
    }
  }
  final ownedSid = tab.ownedEphemeralSessionId;
  final ownedLease = tab.ownedEphemeralLease;
  tab.ownedEphemeralSessionId = null;
  tab.ownedEphemeralLease = null;
  if (ownedSid != null && ownedSid.isNotEmpty) {
    final owner = tab.ownerClient ?? fallbackClient;
    if (owner != null) {
      unawaited(
        owner
            .deleteSession(
              ownedSid,
              ephemeral: true,
              ephemeralLease: ownedLease,
            )
            .catchError((_) => const <String, dynamic>{}),
      );
    }
  }
}

final _terminalSessionStoreProvider = Provider<_TerminalSessionStore>((ref) {
  final store = _TerminalSessionStore();
  ref.listen<({bool temp, int gen})>(
    appProvider.select((s) => (temp: s.isTemporaryChat, gen: s.sessionRenderGen)),
    (prev, next) {
      if (prev != null && (prev.temp != next.temp || (prev.temp && prev.gen != next.gen))) {
        store.purgeTemporaryTabs(
          isStillTemporary: next.temp,
          keepRenderGen: next.temp ? next.gen : null,
        );
      }
    },
  );
  ref.onDispose(store.disposeAll);
  return store;
});

/// Multi-tab interactive Terminal powered by `xterm` with three-tier live execution:
/// 1. Live `/gbridge/v1` WebSocket PTY (`terminal:<id>`) when bridged to a remote/local DSH host.
/// 2. Real Android Kotlin `/system/bin/sh` process (`GrassBagNativeBridge.startLocalShell`) on Android.
/// 3. Clean interactive simulated shell fallback for Web preview & headless widget tests.
class TerminalPage extends ConsumerStatefulWidget {
  const TerminalPage({
    super.key,
    this.initialTerminalId,
    this.initialSessionId,
    this.initialTitle,
    this.embedded = false,
  });

  final String? initialTerminalId;
  final String? initialSessionId;
  final String? initialTitle;
  final bool embedded;

  @override
  ConsumerState<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends ConsumerState<TerminalPage>
    with SingleTickerProviderStateMixin {
  static int _tabSeq = 0;

  final List<_LocalTermTab> _tabs = [];
  final ScrollController _tabScrollCtrl = ScrollController();
  late final AnimationController _tabPulseCtrl;
  late final CurvedAnimation _tabPulseCurve;
  late final Animation<double> _tabPulseOpacity;
  int _activeIndex = 0;
  int _tabLabelSeq = 1;
  _ModLatch _ctrl = _ModLatch.off;
  _ModLatch _alt = _ModLatch.off;
  bool _imeTextMode = kIsWeb ||
      (defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS);
  double _fontSize = 12.5;
  bool? _twoRowExtraKeysOverride;
  final ScrollController _extraKeysScrollCtrl = ScrollController();
  final ScrollController _extraKeysRow2ScrollCtrl = ScrollController();
  late final _TerminalSessionStore _sessionStore;
  bool _forceClosedAllOnExit = false;
  GbridgeClient? _attachedClient;
  String _boundHostId = '';
  StreamSubscription<NativeEvent>? _nativeSub;
  StreamSubscription<StreamFrame>? _wsSub;
  StreamSubscription<WelcomeInfo>? _welcomeSub;
  final Map<String, StringBuffer> _ptyBuffers = <String, StringBuffer>{};
  Timer? _ptyFlushTimer;
  bool _bypassLatchTransform = false;
  List<({String path, String label})> _availableShells = const [];
  String _shellsFetchedForHostId = '';

  Future<void> _refreshAvailableShells(GbridgeClient client, String hostId) async {
    if (_shellsFetchedForHostId == hostId && _availableShells.isNotEmpty) return;
    _shellsFetchedForHostId = hostId;
    try {
      final sid = ref.read(appProvider).activeSessionId;
      final cleanSid = (sid != null && !sid.startsWith('pending-session-')) ? sid : null;
      final resp = await client.listTerminalShells(sessionId: cleanSid);
      if (!mounted || !identical(ref.read(appProvider.notifier).liveClient, client)) return;
      final raw = resp['shells'];
      final parsed = <({String path, String label})>[];
      final seen = <String>{};
      if (raw is List) {
        for (final item in raw) {
          if (item is String && item.trim().isNotEmpty) {
            final p = item.trim();
            if (seen.add(p)) {
              final leaf = p.split(RegExp(r'[\\/]+')).last;
              parsed.add((path: p, label: '$leaf ($p)'));
            }
          } else if (item is Map) {
            final p = (item['path'] ?? item['shellPath'] ?? item['command'] ?? '').toString().trim();
            if (p.isEmpty || !seen.add(p)) continue;
            final name = (item['name'] ?? item['label'] ?? p.split(RegExp(r'[\\/]+')).last).toString().trim();
            parsed.add((path: p, label: name == p ? p : '$name ($p)'));
          }
        }
      }
      if (parsed.isNotEmpty) {
        setState(() => _availableShells = parsed);
      }
    } catch (_) {}
  }

  void _focusTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    for (var i = 0; i < _tabs.length; i++) {
      if (i != index && _tabs[i].focusNode.hasFocus) {
        _tabs[i].focusNode.unfocus();
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index < 0 || index >= _tabs.length || _activeIndex != index) return;
      _tabs[index].focusNode.requestFocus();
    });
  }

  Future<void> _copySelection() async {
    if (_tabs.isEmpty) return;
    final tab = _tabs[_activeIndex];
    if (tab.closed) return;
    final sel = tab.terminalController.selection;
    if (sel == null) {
      ref.read(appProvider.notifier).showToast('请先长按或拖拽选中终端文本', tone: ToastTone.info);
      return;
    }
    final text = tab.terminal.buffer.getText(sel);
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted || tab.closed) return;
    tab.terminalController.clearSelection();
    ref.read(appProvider.notifier).showToast('已复制终端选区', tone: ToastTone.ok);
  }

  void _insertTerminalSnippetToComposer(
    _LocalTermTab tab,
    String snippet, {
    required bool returnToChat,
  }) {
    final formatted = '```text\n$snippet\n```';
    ref.read(appProvider.notifier).insertComposerQuote(
          formatted,
          sourceLabel: '终端 · ${_formatTerminalCwd(tab.cwd)}',
          showFeedbackToast: !returnToChat,
        );
    GrassBagHaptics.selection();
    if (returnToChat && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  String _extractRecentTerminalOutput(_LocalTermTab tab, List<String> outLines) {
    final buf = tab.terminal.buffer;
    final totalLines = buf.lines.length;
    final start = math.max(0, totalLines - 45);
    for (var i = start; i < totalLines; i++) {
      final l = buf.lines[i].getText().trimRight();
      if (l.isNotEmpty || outLines.isNotEmpty) outLines.add(l);
    }
    while (outLines.isNotEmpty && outLines.last.trim().isEmpty) {
      outLines.removeLast();
    }
    if (outLines.length > 36) {
      outLines.removeRange(0, outLines.length - 36);
    }
    return outLines.join('\n').trim();
  }

  void _quoteTerminalToChat() {
    if (_tabs.isEmpty) return;
    final tab = _tabs[_activeIndex];
    if (tab.closed) return;
    String snippet = '';
    final sel = tab.terminalController.selection;
    if (sel != null) {
      snippet = tab.terminal.buffer.getText(sel).trim();
      tab.terminalController.clearSelection();
    }
    if (snippet.isEmpty) {
      snippet = _extractRecentTerminalOutput(tab, <String>[]);
    }
    if (snippet.isEmpty) {
      ref.read(appProvider.notifier).showToast('当前终端暂无可引用的输出内容', tone: ToastTone.info);
      return;
    }
    _insertTerminalSnippetToComposer(tab, snippet, returnToChat: true);
  }

  void _handleHeaderQuoteTap(Rect? anchorRect) {
    if (_tabs.isEmpty) return;
    final tab = _tabs[_activeIndex];
    if (tab.closed) return;
    final sel = tab.terminalController.selection;
    if (sel != null) {
      final selectedText = tab.terminal.buffer.getText(sel).trim();
      tab.terminalController.clearSelection();
      if (selectedText.isNotEmpty) {
        _insertTerminalSnippetToComposer(tab, selectedText, returnToChat: true);
        return;
      }
    }
    final lines = <String>[];
    final snippet = _extractRecentTerminalOutput(tab, lines);
    if (snippet.isEmpty) {
      ref.read(appProvider.notifier).showToast('当前终端暂无可引用的输出内容', tone: ToastTone.info);
      return;
    }
    if (anchorRect == null) {
      _insertTerminalSnippetToComposer(tab, snippet, returnToChat: true);
      return;
    }
    final previewLine = lines.lastWhere((l) => l.trim().isNotEmpty, orElse: () => '').trim();
    final tier = ref.read(appProvider).glassTier;
    final t = GrassBagTokens.of(context);
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: anchorRect,
        preferAbove: false,
        menuWidth: 248.0,
        headerTitle: '引用最近 ${lines.length} 行终端输出',
        headerSubtitle: previewLine.isNotEmpty ? previewLine : null,
        items: [
          GrassBagContextMenuItem(
            label: '引用并返回对话',
            icon: CupertinoIcons.arrow_uturn_left,
            accentColor: t.primary,
            onTap: () => _insertTerminalSnippetToComposer(tab, snippet, returnToChat: true),
          ),
          GrassBagContextMenuItem(
            label: '仅插入输入框（留在终端）',
            icon: CupertinoIcons.quote_bubble,
            onTap: () => _insertTerminalSnippetToComposer(tab, snippet, returnToChat: false),
          ),
        ],
      ),
    );
  }

  Future<void> _pasteClipboard() async {
    if (_tabs.isEmpty) return;
    final tab = _tabs[_activeIndex];
    if (tab.closed) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || tab.closed) return;
    final text = data?.text ?? '';
    if (text.isEmpty) {
      ref.read(appProvider.notifier).showToast('剪贴板为空', tone: ToastTone.info);
      return;
    }
    _bypassLatchTransform = true;
    try {
      tab.terminal.paste(text);
    } finally {
      _bypassLatchTransform = false;
    }
    _scrollTabToBottomAndFocus(tab);
  }

  Future<void> _closeTabAt(int idx) async {
    if (_tabs.length <= 1 || idx < 0 || idx >= _tabs.length) return;
    final closing = _tabs[idx];
    if (!closing.exited && closing.backend != _TermBackend.simulated) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '关闭终端「${closing.title}」？',
        message: '关闭后该标签内正在运行的 Shell 进程将立即终止。',
        confirmLabel: '关闭终端',
        isDestructive: true,
      );
      if (!ok || !mounted) return;
      final currentIdx = _tabs.indexOf(closing);
      if (currentIdx < 0 || _tabs.length <= 1) return;
      idx = currentIdx;
    }
    final hadFocus = _tabs.any((t) => t.focusNode.hasFocus);
    setState(() {
      _tabs.removeAt(idx);
      if (_activeIndex >= _tabs.length) {
        _activeIndex = _tabs.length - 1;
      } else if (idx < _activeIndex) {
        _activeIndex = (_activeIndex - 1).clamp(0, _tabs.length - 1);
      }
      _ctrl = _ModLatch.off;
      _alt = _ModLatch.off;
    });
    _teardownTabs([closing], deferResourceDispose: true);
    if (hadFocus) {
      _focusTab(_activeIndex);
    }
  }

  void _enqueuePtyChunk(_LocalTermTab tab, String chunk) {
    if (chunk.isEmpty) return;
    _ptyBuffers.putIfAbsent(tab.id, StringBuffer.new).write(chunk);
    _ptyFlushTimer ??= Timer(const Duration(milliseconds: 16), _flushPtyBuffers);
  }

  void _flushPtyBuffers() {
    _ptyFlushTimer?.cancel();
    _ptyFlushTimer = null;
    if (!mounted || _ptyBuffers.isEmpty) return;
    for (final tab in _tabs) {
      final buf = _ptyBuffers.remove(tab.id);
      if (buf != null && buf.isNotEmpty) {
        tab.terminal.write(buf.toString());
      }
    }
    _ptyBuffers.clear();
  }

  void _ensureWsSubscription(GbridgeClient client) {
    if (identical(_attachedClient, client) && _wsSub != null) return;
    unawaited(_wsSub?.cancel());
    unawaited(_welcomeSub?.cancel());
    _attachedClient = client;
    _wsSub = client.stream.frames.listen((frame) {
      if (!mounted || !identical(_attachedClient, client)) return;
      _onWsFrame(client, frame);
    });
    _welcomeSub = client.stream.welcomes.listen((_) {
      if (!mounted || !identical(_attachedClient, client)) return;
      for (final t in _tabs) {
        if (!t.closed &&
            !t.exited &&
            t.backend == _TermBackend.remoteWs &&
            identical(t.ownerClient, client) &&
            t.remoteTermId != null &&
            t.remoteTermId!.isNotEmpty) {
          t.sentCols = t.lastCols;
          t.sentRows = t.lastRows;
          client.stream.sendTerminalResize(t.remoteTermId!, t.lastCols, t.lastRows);
        }
      }
    });
  }

  String _nextTabId(String hostId) =>
      'term-${hostId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}-${++_tabSeq}-${DateTime.now().millisecondsSinceEpoch}';

  String _resolveLocalCwd(GrassBagAppState appState) {
    if (appState.isTemporaryChat) {
      final tempCwd = appState.temporaryChatCwd?.trim() ?? '';
      if (tempCwd.startsWith('/')) return tempCwd;
      return '/tmp';
    }
    final wsPath = appState.activeWorkspaceItem?.path.trim() ?? '';
    if (wsPath.startsWith('/')) return wsPath;
    if (appState.activeWorkspace.startsWith('/')) return appState.activeWorkspace;
    return GrassBagNativeBridge.instance.supportsMobileContainer ? '/root/workspace' : '~';
  }

  String _resolveRemoteCwd(GrassBagAppState appState) {
    if (appState.isTemporaryChat) {
      final tempCwd = appState.temporaryChatCwd?.trim() ?? '';
      return tempCwd;
    }
    final raw = (appState.activeSession?.cwd?.trim().isNotEmpty == true)
        ? appState.activeSession!.cwd!.trim()
        : (appState.activeWorkspaceItem?.path.trim().isNotEmpty == true
            ? appState.activeWorkspaceItem!.path.trim()
            : appState.activeWorkspaceDisplayName.trim());
    if (raw.isEmpty) return '~';
    return raw.replaceFirst(RegExp(r'^/(?:Users|home)/[^/]+/'), '~/');
  }

  /// Keeps the leaf directory visible for deep paths (e.g. `…/toys/grassbag`) instead of
  /// truncating the right-most folder name off with `TextOverflow.ellipsis`.
  String _formatTerminalCwd(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length <= 24) return trimmed;
    final parts = trimmed.split('/').where((p) => p.isNotEmpty).toList(growable: false);
    if (parts.length >= 2) {
      return '…/${parts[parts.length - 2]}/${parts.last}';
    }
    return trimmed;
  }

  void _teardownTabs(
    List<_LocalTermTab> tabsToClose, {
    bool deferResourceDispose = false,
    bool closeRemotePty = true,
  }) {
    for (final tab in tabsToClose) {
      _ptyBuffers.remove(tab.id);
      tab.closed = true;
      tab.resizeDebounce?.cancel();
      tab.resizeDebounce = null;
      if (!deferResourceDispose) {
        tab.disposeResources();
      }
      _closeTabBackendAndOwnedSession(
        tab,
        fallbackClient: _attachedClient,
        closeRemotePty: closeRemotePty,
      );
    }
    if (deferResourceDispose && tabsToClose.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final tab in tabsToClose) {
          tab.disposeResources();
        }
      });
    }
    if (_ptyBuffers.isEmpty) {
      _ptyFlushTimer?.cancel();
      _ptyFlushTimer = null;
    }
  }

  void _initTabsForActiveHost() {
    final ctrl = ref.read(appProvider.notifier);
    final live = ctrl.liveClient;
    final native = GrassBagNativeBridge.instance;
    final appState = ref.read(appProvider);
    final host = appState.activeHost;
    final remoteCwd = _resolveRemoteCwd(appState);
    _boundHostId = host.id;
    _boundIsTemporary = appState.isTemporaryChat;
    _boundRenderGen = appState.sessionRenderGen;

    // Strictly isolate host backends: mobile local container shell is ONLY allowed for `host.isLocal`!
    final canUseAndroidLocal = native.supportsMobileContainer && host.isLocal;

    final initialTid = widget.initialTerminalId?.trim() ?? '';
    final attachExistingRemote = live != null && initialTid.isNotEmpty;

    final cached = _sessionStore.take(host.id);
    if (cached != null) {
      final restorable = <_LocalTermTab>[];
      final deferredOtherScope = <_LocalTermTab>[];
      final staleSimulated = <_LocalTermTab>[];
      final expiredTemporary = <_LocalTermTab>[];
      for (final t in cached.tabs) {
        if (t.closed) continue;
        if (t.isTemporaryScope &&
            (!appState.isTemporaryChat || t.temporaryRenderGen != appState.sessionRenderGen)) {
          expiredTemporary.add(t);
          continue;
        }
        if (appState.isTemporaryChat && !t.isTemporaryScope) {
          deferredOtherScope.add(t);
          continue;
        }
        // Drop simulated placeholder tabs if host is now live or Android local is ready.
        if (t.backend == _TermBackend.simulated && (live != null || canUseAndroidLocal)) {
          staleSimulated.add(t);
        } else {
          restorable.add(t);
        }
      }
      if (expiredTemporary.isNotEmpty) {
        _teardownTabs(expiredTemporary, closeRemotePty: true);
      }
      if (staleSimulated.isNotEmpty) {
        _teardownTabs(staleSimulated, closeRemotePty: false);
      }
      if (deferredOtherScope.isNotEmpty) {
        _sessionStore.save(
          host.id,
          tabs: deferredOtherScope,
          activeIndex: cached.activeIndex,
          tabLabelSeq: cached.tabLabelSeq,
        );
      }
      if (restorable.isNotEmpty) {
        _tabLabelSeq = math.max(_tabLabelSeq, cached.tabLabelSeq);
        for (final t in restorable) {
          t.attachToPage(this);
          _tabs.add(t);
          if (t.backend == _TermBackend.androidLocal) {
            _nativeSub ??= native.events.listen(_onNativeEvent);
          } else if (t.backend == _TermBackend.remoteWs && live != null) {
            _ensureWsSubscription(live);
            if (!t.exited && t.wsChannel != null && t.wsChannel!.isNotEmpty) {
              t.ownerClient = live;
              t.disconnected = false;
              live.stream.subscribe(t.wsChannel!, force: true);
              if (t.remoteTermId != null && t.remoteTermId!.isNotEmpty) {
                live.stream.sendTerminalResize(t.remoteTermId!, t.lastCols, t.lastRows);
              }
            }
          }
        }
        _activeIndex = cached.activeIndex.clamp(0, _tabs.length - 1);
        if (attachExistingRemote) {
          final existingIdx = _tabs.indexWhere((t) => t.remoteTermId == initialTid);
          if (existingIdx >= 0) {
            _activeIndex = existingIdx;
          } else {
            _ensureWsSubscription(live);
            final extraTab = _createTab(
              id: _nextTabId(host.id),
              hostId: host.id,
              title: (widget.initialTitle?.trim().isNotEmpty == true)
                  ? widget.initialTitle!.trim()
                  : 'shell #${++_tabLabelSeq}',
              cwd: remoteCwd,
              backend: _TermBackend.remoteWs,
              ownerClient: live,
            );
            _tabs.add(extraTab);
            _activeIndex = _tabs.length - 1;
            _attachExistingRemotePty(
              extraTab,
              live,
              terminalId: initialTid,
              sessionId: widget.initialSessionId,
            );
          }
        }
        return;
      }
    }

    if (attachExistingRemote || (live != null && !canUseAndroidLocal)) {
      _ensureWsSubscription(live);
      final tab = _createTab(
        id: _nextTabId(host.id),
        hostId: host.id,
        title: (widget.initialTitle?.trim().isNotEmpty == true)
            ? widget.initialTitle!.trim()
            : 'shell',
        cwd: remoteCwd,
        backend: _TermBackend.remoteWs,
        ownerClient: live,
      );
      _tabs.add(tab);
      if (attachExistingRemote) {
        _attachExistingRemotePty(
          tab,
          live,
          terminalId: initialTid,
          sessionId: widget.initialSessionId,
        );
      } else {
        unawaited(_attachRemotePty(tab, live));
      }
    } else if (canUseAndroidLocal) {
      final localCwd = _resolveLocalCwd(appState);
      final extracted = appState.nativeRuntimeStatus.containerExtracted;
      final tab = _createTab(
        id: _nextTabId(host.id),
        hostId: host.id,
        title: 'bash',
        cwd: localCwd,
        backend: _TermBackend.androidLocal,
        bootLines: [
          extracted
              ? '\x1b[90m正在启动本机 Ubuntu 24.04.5 容器 Shell…\x1b[0m'
              : '\x1b[90m正在检查本机 Linux 容器环境…\x1b[0m',
        ],
      );
      _tabs.add(tab);
      _nativeSub ??= native.events.listen(_onNativeEvent);
      unawaited(_tryUpgradeToAndroidLocalShell(tab));
    } else {
      final kernelShortName = appState.kernel.descriptor.effectiveShortName;
      final notice = host.isLocal
          ? '当前尚未连接到运行中的本机 $kernelShortName 主机。'
          : '远程主机「${host.name}」尚未连接，连接后将自动接入实时远程 PTY。';
      _tabs.add(
        _createTab(
          id: _nextTabId(host.id),
          hostId: host.id,
          title: 'shell',
          cwd: remoteCwd,
          backend: _TermBackend.simulated,
          bootLines: [
            '\x1b[33m$notice\x1b[0m',
            '\x1b[90m连接就绪后可点击右上角重连或自动接入 PTY。\x1b[0m',
          ],
        ),
      );
    }
  }

  bool _boundIsTemporary = false;
  int _boundRenderGen = 0;

  void _stashTabsIntoStore(String hostId, List<_LocalTermTab> tabsToStash) {
    final keep = <_LocalTermTab>[];
    final discard = <_LocalTermTab>[];
    final expiredTemp = <_LocalTermTab>[];
    for (final tab in tabsToStash) {
      final buf = _ptyBuffers.remove(tab.id);
      if (buf != null && buf.isNotEmpty && !tab.closed) {
        tab.terminal.write(buf.toString());
      }
      if (!tab.closed) {
        if (tab.isTemporaryScope &&
            (!_boundIsTemporary || tab.temporaryRenderGen != _boundRenderGen)) {
          expiredTemp.add(tab);
          continue;
        }
        if (tab.backend == _TermBackend.remoteWs && tab.wsChannel != null) {
          (tab.ownerClient ?? _attachedClient)?.stream.unsubscribe(tab.wsChannel!);
        }
        tab.detachFromPage();
        keep.add(tab);
      } else {
        discard.add(tab);
      }
    }
    if (expiredTemp.isNotEmpty) {
      _teardownTabs(expiredTemp, closeRemotePty: true);
    }
    if (discard.isNotEmpty) {
      _teardownTabs(discard, closeRemotePty: false);
    }
    final existingDeferred = _sessionStore.take(hostId)?.tabs ?? const <_LocalTermTab>[];
    final merged = <_LocalTermTab>[
      ...existingDeferred.where((t) => !t.closed && !keep.any((k) => k.id == t.id)),
      ...keep,
    ];
    _sessionStore.save(
      hostId,
      tabs: merged,
      activeIndex: _activeIndex,
      tabLabelSeq: _tabLabelSeq,
    );
  }

  void _handleTemporaryScopeTransition() {
    final appSnap = ref.read(appProvider);
    _boundIsTemporary = appSnap.isTemporaryChat;
    _boundRenderGen = appSnap.sessionRenderGen;
    final oldTabs = List<_LocalTermTab>.of(_tabs);
    _tabs.clear();
    _activeIndex = 0;
    _ctrl = _ModLatch.off;
    _alt = _ModLatch.off;
    final toDestroy = <_LocalTermTab>[];
    final toStash = <_LocalTermTab>[];
    for (final tab in oldTabs) {
      if (tab.closed) continue;
      if (tab.isTemporaryScope &&
          (!appSnap.isTemporaryChat || tab.temporaryRenderGen != appSnap.sessionRenderGen)) {
        toDestroy.add(tab);
      } else {
        toStash.add(tab);
      }
    }
    if (toDestroy.isNotEmpty) {
      _teardownTabs(toDestroy, deferResourceDispose: true, closeRemotePty: true);
    }
    if (toStash.isNotEmpty) {
      _stashTabsIntoStore(_boundHostId, toStash);
    }
    _initTabsForActiveHost();
    if (mounted) {
      setState(() {});
      _focusTab(_activeIndex);
    }
  }

  void _resetForHostSwitch() {
    final prevHostId = _boundHostId;
    final oldTabs = List<_LocalTermTab>.of(_tabs);
    final prevActiveIdx = _activeIndex;
    final prevLabelSeq = _tabLabelSeq;
    _tabs.clear();
    _activeIndex = 0;
    _tabLabelSeq = 1;
    _ctrl = _ModLatch.off;
    _alt = _ModLatch.off;
    for (final tab in oldTabs) {
      if (tab.backend == _TermBackend.remoteWs && tab.wsChannel != null) {
        (tab.ownerClient ?? _attachedClient)?.stream.unsubscribe(tab.wsChannel!);
      }
      tab.detachFromPage();
    }
    _sessionStore.save(
      prevHostId,
      tabs: oldTabs.where((t) => !t.closed).toList(growable: false),
      activeIndex: prevActiveIdx,
      tabLabelSeq: prevLabelSeq,
    );
    unawaited(_wsSub?.cancel());
    unawaited(_welcomeSub?.cancel());
    _wsSub = null;
    _welcomeSub = null;
    _attachedClient = null;
    _initTabsForActiveHost();
    if (mounted) {
      setState(() {});
      _focusTab(_activeIndex);
    }
  }

  Future<void> _confirmAndRestartActiveTab() async {
    if (_tabs.isEmpty) return;
    final old = _tabs[_activeIndex];
    if (!old.exited && old.backend != _TermBackend.simulated) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '重启当前终端？',
        message: '当前终端正在运行，重启将终止其中的前台进程并重新开启新会话。',
        confirmLabel: '重启终端',
        isDestructive: true,
      );
      if (ok != true || !mounted) return;
    }
    _restartActiveTab();
  }

  void _restartActiveTab() {
    if (_tabs.isEmpty) return;
    final old = _tabs[_activeIndex];
    final ctrl = ref.read(appProvider.notifier);
    final live = ctrl.liveClient;
    final native = GrassBagNativeBridge.instance;
    final appState = ref.read(appProvider);
    final host = appState.activeHost;
    final canUseAndroidLocal = native.supportsMobileContainer && host.isLocal;
    final backend = (live != null && !canUseAndroidLocal)
        ? _TermBackend.remoteWs
        : (canUseAndroidLocal ? _TermBackend.androidLocal : _TermBackend.simulated);
    final cwd = backend == _TermBackend.androidLocal
        ? _resolveLocalCwd(appState)
        : _resolveRemoteCwd(appState);
    final replacement = _createTab(
      id: _nextTabId(host.id),
      hostId: host.id,
      title: old.title,
      cwd: cwd,
      backend: backend,
      ownerClient: backend == _TermBackend.remoteWs ? live : null,
      bootLines: backend == _TermBackend.simulated
          ? ['\x1b[33m正在尝试重新连接主机「${host.name}」…\x1b[0m']
          : const [],
    );
    final hadFocus = _tabs.any((t) => t.focusNode.hasFocus);
    setState(() {
      _tabs[_activeIndex] = replacement;
    });
    _teardownTabs([old], deferResourceDispose: true);
    if (hadFocus) {
      _focusTab(_activeIndex);
    }
    if (backend == _TermBackend.remoteWs && live != null) {
      unawaited(_attachRemotePty(replacement, live));
    } else if (backend == _TermBackend.androidLocal) {
      _nativeSub ??= native.events.listen(_onNativeEvent);
      unawaited(_tryUpgradeToAndroidLocalShell(replacement));
    } else {
      unawaited(ctrl.probeAndRefreshHost(host.id));
    }
  }

  @override
  void initState() {
    super.initState();
    _sessionStore = ref.read(_terminalSessionStoreProvider);
    _tabPulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 120),
      value: 1.0,
    );
    _tabPulseCurve = CurvedAnimation(
      parent: _tabPulseCtrl,
      curve: Curves.easeOutCubic,
    );
    _tabPulseOpacity = Tween<double>(begin: 0.72, end: 1.0).animate(
      _tabPulseCurve,
    );
    _initTabsForActiveHost();
  }

  @override
  void dispose() {
    _tabScrollCtrl.dispose();
    _extraKeysScrollCtrl.dispose();
    _extraKeysRow2ScrollCtrl.dispose();
    _tabPulseCurve.dispose();
    _tabPulseCtrl.dispose();
    _ptyFlushTimer?.cancel();
    _ptyFlushTimer = null;
    unawaited(_nativeSub?.cancel());
    unawaited(_wsSub?.cancel());
    unawaited(_welcomeSub?.cancel());
    if (_forceClosedAllOnExit) {
      _ptyBuffers.clear();
      _teardownTabs(List<_LocalTermTab>.of(_tabs), closeRemotePty: true);
    } else {
      // Preserve open local shells & remote PTY tabs in `_sessionStore` across Chat <-> Terminal navigation!
      _stashTabsIntoStore(_boundHostId, List<_LocalTermTab>.of(_tabs));
      _ptyBuffers.clear();
    }
    _tabs.clear();
    super.dispose();
  }

  Future<void> _closeAllTabsAndExit() async {
    final hasLive = _tabs.any((t) => !t.exited && t.backend != _TermBackend.simulated);
    if (hasLive) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '终止全部终端并退出？',
        message: '将关闭全部 ${_tabs.length} 个标签并结束其中进程。点左上角返回可在后台保持运行。',
        confirmLabel: '全部终止',
        isDestructive: true,
      );
      if (!ok || !mounted) return;
    }
    _forceClosedAllOnExit = true;
    _sessionStore.clearHost(_boundHostId);
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _attachExistingRemotePty(
    _LocalTermTab tab,
    GbridgeClient client, {
    required String terminalId,
    String? sessionId,
  }) {
    final activeSid = ref.read(appProvider).activeSessionId;
    final cleanSid = (sessionId != null &&
            sessionId.trim().isNotEmpty &&
            !sessionId.startsWith('pending-session-'))
        ? sessionId.trim()
        : ((activeSid != null &&
                activeSid.trim().isNotEmpty &&
                !activeSid.startsWith('pending-session-'))
            ? activeSid.trim()
            : null);
    tab.backend = _TermBackend.remoteWs;
    tab.ownerClient = client;
    tab.remoteTermId = terminalId;
    tab.remoteSessionId = (cleanSid != null && cleanSid.isNotEmpty) ? cleanSid : null;
    tab.wsChannel = (tab.remoteSessionId != null && tab.remoteSessionId!.isNotEmpty)
        ? 'terminal:${tab.remoteSessionId}:$terminalId'
        : 'terminal:$terminalId';
    tab.attaching = false;
    tab.exited = false;
    tab.disconnected = false;
    _ensureWsSubscription(client);
    tab.terminal.write('\x1b[90m正在接入已有远程 PTY ($terminalId)…\x1b[0m\r\n');
    client.stream.subscribe(tab.wsChannel!, force: true);
    tab.sentCols = tab.lastCols;
    tab.sentRows = tab.lastRows;
    client.stream.sendTerminalResize(terminalId, tab.lastCols, tab.lastRows);
  }

  void _onNativeEvent(NativeEvent evt) {
    if (!mounted) return;
    if (evt.type == 'local_term_data') {
      final id = evt.data['tabId']?.toString();
      final text = evt.data['data']?.toString() ?? '';
      for (final t in _tabs) {
        if (t.id == id && t.backend == _TermBackend.androidLocal && text.isNotEmpty) {
          _enqueuePtyChunk(
            t,
            t.isLocalPty ? text : text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'),
          );
          break;
        }
      }
    } else if (evt.type == 'local_term_mode') {
      final id = evt.data['tabId']?.toString();
      final isPty = evt.data['isPty'] == true;
      for (final t in _tabs) {
        if (t.id == id && t.backend == _TermBackend.androidLocal) {
          t.isLocalPty = isPty;
          t.localModeLocked = true;
          break;
        }
      }
    } else if (evt.type == 'local_term_exit') {
      final id = evt.data['tabId']?.toString();
      final code = evt.data['exitCode'] ?? 0;
      for (final t in _tabs) {
        if (t.id == id && t.backend == _TermBackend.androidLocal) {
          _flushPtyBuffers();
          t.terminal.write('\r\n\x1b[90m[进程已退出 code=$code]\x1b[0m\r\n');
          if (!t.exited) {
            setState(() => t.exited = true);
          }
          break;
        }
      }
    }
  }

  void _onWsFrame(GbridgeClient sourceClient, StreamFrame frame) {
    if (!mounted) return;
    final ch = frame.channel ?? '';
    if (!ch.startsWith('terminal:')) return;
    final type = frame.type ?? '';
    final data = frame.dataMap;
    final tid = data?['terminalId']?.toString() ?? '';
    _LocalTermTab? target;
    for (final t in _tabs) {
      if (identical(t.ownerClient, sourceClient) &&
          (t.wsChannel == ch || (tid.isNotEmpty && t.remoteTermId == tid))) {
        target = t;
        break;
      }
    }
    if (target == null) return;

    if (type == 'term.snapshot') {
      if (target.exited) return;
      target.streamRetryTimer?.cancel();
      target.streamRetryTimer = null;
      target.streamRetryCount = 0;
      target.streamReconnecting = false;
      final screen = data?['data']?.toString() ?? data?['screen']?.toString() ?? '';
      if (target.disconnected && mounted) {
        setState(() {
          target!.disconnected = false;
        });
      }
      if (screen.isNotEmpty) {
        _flushPtyBuffers();
        target.terminal.write('\x1b[2J\x1b[H$screen');
      }
      return;
    }
    if (type == 'term.exit' || type == 'terminal.exit') {
      target.streamRetryTimer?.cancel();
      target.streamRetryTimer = null;
      target.streamReconnecting = false;
      if (target.wsChannel != null && target.wsChannel!.isNotEmpty) {
        sourceClient.stream.unsubscribe(target.wsChannel!);
      }
      _flushPtyBuffers();
      final code = data?['exitCode'] ?? data?['code'];
      final exitNote = code != null ? '[远端 PTY 已退出 code=$code · 按回车或点击右上角重启]' : '[远端 PTY 已退出 · 按回车或点击右上角重启]';
      target.terminal.write('\r\n\x1b[90m$exitNote\x1b[0m\r\n');
      if (!target.exited) {
        setState(() => target!.exited = true);
      }
      return;
    }
    if (type == 'terminal.unavailable') {
      target.streamRetryTimer?.cancel();
      target.streamRetryTimer = null;
      target.streamReconnecting = false;
      if (target.wsChannel != null && target.wsChannel!.isNotEmpty) {
        sourceClient.stream.unsubscribe(target.wsChannel!);
      }
      _flushPtyBuffers();
      final msg = data?['message']?.toString() ?? data?['error']?.toString() ?? '远端 PTY 不可用';
      target.terminal.write('\r\n\x1b[31m[$msg]\x1b[0m\r\n');
      if (!target.exited) {
        setState(() => target!.exited = true);
      }
      return;
    }
    if (type == 'terminal.stream_error' || type == 'terminal.stream_end') {
      if (target.exited) return;
      _flushPtyBuffers();
      final msg = data?['message']?.toString() ??
          data?['error']?.toString() ??
          (type == 'terminal.stream_end' ? '远端 PTY 子流已断开' : '远端 PTY 子流异常');
      const maxRetries = 4;
      final channel = target.wsChannel;
      if (channel != null &&
          channel.isNotEmpty &&
          !target.closed &&
          target.streamRetryCount < maxRetries) {
        final attempt = ++target.streamRetryCount;
        final delayMs = 500 * (1 << (attempt - 1));
        target.streamReconnecting = true;
        target.terminal.write(
          '\r\n\x1b[33m[$msg，正在尝试重新订阅（第 $attempt/$maxRetries 次）…]\x1b[0m\r\n',
        );
        target.streamRetryTimer?.cancel();
        final capturedTab = target;
        target.streamRetryTimer = Timer(Duration(milliseconds: delayMs), () {
          if (!mounted ||
              capturedTab.closed ||
              !identical(capturedTab.ownerClient, sourceClient)) {
            return;
          }
          sourceClient.stream.subscribe(channel, force: true);
        });
      } else {
        target.streamRetryTimer?.cancel();
        target.streamRetryTimer = null;
        target.streamReconnecting = false;
        target.terminal.write('\r\n\x1b[31m[$msg，自动重连已达上限，可点击重连按钮恢复]\x1b[0m\r\n');
        if (!target.exited) {
          setState(() => target!.exited = true);
        }
      }
      return;
    }

    final chunk = data?['data']?.toString() ?? data?['chunk']?.toString() ?? '';
    if (chunk.isNotEmpty) {
      if (target.exited) return;
      if (target.streamRetryCount > 0 || target.streamReconnecting) {
        target.streamRetryTimer?.cancel();
        target.streamRetryTimer = null;
        target.streamRetryCount = 0;
        target.streamReconnecting = false;
      }
      if (target.disconnected && mounted) {
        setState(() {
          target!.disconnected = false;
        });
      }
      _enqueuePtyChunk(target, chunk);
    }
  }

  void _closeIfLeakedRemotePty(
    GbridgeClient client,
    Map<String, dynamic>? res,
    String? fallbackSid,
  ) {
    if (res == null) return;
    final termObj = res['terminal'];
    final remoteId =
        (termObj is Map ? (termObj['id'] ?? termObj['terminalId']) : res['id'])?.toString() ?? '';
    final resolvedSid =
        (termObj is Map ? termObj['sessionId']?.toString() : null) ?? fallbackSid;
    if (remoteId.isNotEmpty) {
      unawaited(
        client
            .closeTerminal(remoteId, sessionId: resolvedSid)
            .catchError((_) => const <String, dynamic>{}),
      );
    }
  }

  Future<void> _attachRemotePty(_LocalTermTab tab, GbridgeClient client) async {
    tab.backend = _TermBackend.remoteWs;
    tab.ownerClient = client;
    if (mounted) {
      setState(() => tab.attaching = true);
    } else {
      tab.attaching = true;
    }
    _ensureWsSubscription(client);
    final appState = ref.read(appProvider);
    unawaited(_refreshAvailableShells(client, appState.activeHostId));
    tab.terminal.write('\x1b[90m正在连接「${appState.activeHost.name}」实时 PTY…\x1b[0m\r\n');
    try {
      final isTemp = appState.isTemporaryChat;
      final cleanTabCwd = (isTemp && tab.cwd.trim() == '~') ? '' : tab.cwd.trim();
      final desiredCwd = cleanTabCwd.isNotEmpty &&
              !(!appState.activeHost.isLocal &&
                  GrassBagController.isAndroidContainerOnlyPath(cleanTabCwd))
          ? cleanTabCwd
          : (isTemp
              ? (appState.temporaryChatCwd?.trim() ?? '')
              : (appState.activeWorkspaceItem?.path ?? ''));
      String? sid = appState.activeSessionId;
      if (sid != null && sid.startsWith('pending-session-')) sid = null;
      final activeSessionCwd = appState.activeSession?.cwd?.trim() ?? '';
      final activeMatchesDesiredCwd = desiredCwd.isEmpty ||
          activeSessionCwd.isEmpty ||
          activeSessionCwd == desiredCwd;
      final activePreset = appState.activeSession?.agentPreset;
      final presetAvailable = activePreset == null ||
          activePreset.isEmpty ||
          appState.presets.any((p) => p.id == activePreset);
      Map<String, dynamic>? res;
      if (sid != null && sid.isNotEmpty && presetAvailable && activeMatchesDesiredCwd) {
        try {
          res = await client.createTerminal(
            sessionId: sid,
            cwd: desiredCwd.isEmpty ? null : desiredCwd,
            shell: tab.requestedShell,
            cols: tab.lastCols,
            rows: tab.lastRows,
          );
        } catch (_) {
          res = null;
        }
      }
      if (!mounted || tab.closed || !identical(ref.read(appProvider.notifier).liveClient, client)) {
        _closeIfLeakedRemotePty(client, res, sid);
        return;
      }
      if (res == null && !isTemp) {
        final targetPath = desiredCwd;
        final candidate = appState.sessions
            .where((s) =>
                !s.archived &&
                !s.id.startsWith('pending-session-') &&
                (s.agentPreset == null ||
                    s.agentPreset!.isEmpty ||
                    appState.presets.any((p) => p.id == s.agentPreset)))
            .toList(growable: false);
        final preferred = targetPath.isNotEmpty
            ? candidate.where((s) => s.cwd == targetPath).firstOrNull ??
                (activeMatchesDesiredCwd ? candidate.firstOrNull : null)
            : candidate.firstOrNull;
        if (preferred != null) {
          try {
            sid = preferred.id;
            res = await client.createTerminal(
              sessionId: sid,
              cwd: targetPath.isEmpty ? null : targetPath,
              shell: tab.requestedShell,
              cols: tab.lastCols,
              rows: tab.lastRows,
            );
          } catch (_) {
            res = null;
          }
        }
      }
      if (!mounted || tab.closed || !identical(ref.read(appProvider.notifier).liveClient, client)) {
        _closeIfLeakedRemotePty(client, res, sid);
        return;
      }
      if (res == null) {
        final cwd = isTemp
            ? (desiredCwd.isNotEmpty ? desiredCwd : null)
            : (desiredCwd.isNotEmpty ? desiredCwd : appState.activeWorkspaceItem?.path);
        final safeCwd = (cwd != null &&
                cwd.isNotEmpty &&
                !(!appState.activeHost.isLocal &&
                    GrassBagController.isAndroidContainerOnlyPath(cwd)))
            ? cwd
            : null;
        final created = await client.createSession(
          cwd: isTemp ? null : safeCwd,
          presetId: 'standard',
          ephemeral: true,
        );
        final rawLease = created.raw['ephemeralLease'];
        final createdLease = (rawLease is String &&
                RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(rawLease))
            ? rawLease
            : null;
        if (!mounted || tab.closed || !identical(ref.read(appProvider.notifier).liveClient, client)) {
          unawaited(
            client
                .deleteSession(
                  created.id,
                  ephemeral: true,
                  ephemeralLease: createdLease,
                )
                .catchError((_) => const <String, dynamic>{}),
          );
          return;
        }
        sid = created.id;
        tab.ownedEphemeralSessionId = created.id;
        tab.ownedEphemeralLease = createdLease;
        if (created.cwd != null && created.cwd!.trim().isNotEmpty) {
          tab.cwd = created.cwd!.trim();
        }
        try {
          res = await client.createTerminal(
            sessionId: sid,
            cwd: isTemp ? (created.cwd ?? safeCwd) : safeCwd,
            shell: tab.requestedShell,
            cols: tab.lastCols,
            rows: tab.lastRows,
          );
        } catch (e) {
          tab.ownedEphemeralSessionId = null;
          tab.ownedEphemeralLease = null;
          unawaited(
            client
                .deleteSession(
                  created.id,
                  ephemeral: true,
                  ephemeralLease: createdLease,
                )
                .catchError((_) => const <String, dynamic>{}),
          );
          rethrow;
        }
      }
      final termObj = res['terminal'];
      final remoteId = (termObj is Map ? (termObj['id'] ?? termObj['terminalId']) : res['id'])
          ?.toString() ?? '';
      final resolvedSid = (termObj is Map ? termObj['sessionId']?.toString() : null) ?? sid;
      if (remoteId.isNotEmpty) {
        if (!mounted || tab.closed || !identical(ref.read(appProvider.notifier).liveClient, client)) {
          _closeIfLeakedRemotePty(client, res, resolvedSid);
          final ownedSid = tab.ownedEphemeralSessionId;
          final ownedLease = tab.ownedEphemeralLease;
          tab.ownedEphemeralSessionId = null;
          tab.ownedEphemeralLease = null;
          if (ownedSid != null && ownedSid.isNotEmpty) {
            unawaited(
              client
                  .deleteSession(ownedSid, ephemeral: true, ephemeralLease: ownedLease)
                  .catchError((_) => const <String, dynamic>{}),
            );
          }
          return;
        }
        final prevChannel = tab.wsChannel;
        final prevOwner = tab.ownerClient;
        if (prevChannel != null && prevOwner != null) {
          prevOwner.stream.unsubscribe(prevChannel);
        }
        tab.backend = _TermBackend.remoteWs;
        tab.ownerClient = client;
        tab.remoteTermId = remoteId;
        tab.remoteSessionId = resolvedSid;
        tab.wsChannel = (resolvedSid != null && resolvedSid.isNotEmpty)
            ? 'terminal:$resolvedSid:$remoteId'
            : 'terminal:$remoteId';
        if (mounted) {
          setState(() {
            tab.attaching = false;
            tab.exited = false;
          });
        } else {
          tab.attaching = false;
          tab.exited = false;
        }
        client.stream.subscribe(tab.wsChannel!);
        tab.sentCols = tab.lastCols;
        tab.sentRows = tab.lastRows;
        client.stream.sendTerminalResize(remoteId, tab.lastCols, tab.lastRows);
        tab.terminal.write('\x1b[32m✓ 已接入「${appState.activeHost.name}」真实 PTY ($remoteId)\x1b[0m\r\n');
        return;
      }
    } catch (e) {
      if (mounted && !tab.closed) {
        tab.terminal.write('\x1b[31m创建远端 PTY 失败：$e\x1b[0m\r\n');
      }
    } finally {
      if (tab.attaching) {
        if (mounted) {
          setState(() => tab.attaching = false);
        } else {
          tab.attaching = false;
        }
      }
    }
    if (!mounted || tab.closed) return;
    // NEVER fall back to local container shell when connected to a REMOTE host!
    if (tab.hostId == 'local' &&
        ref.read(appProvider).activeHost.isLocal &&
        GrassBagNativeBridge.instance.supportsMobileContainer) {
      _nativeSub ??= GrassBagNativeBridge.instance.events.listen(_onNativeEvent);
      await _tryUpgradeToAndroidLocalShell(tab);
    } else {
      tab.backend = _TermBackend.simulated;
      setState(() => tab.exited = true);
      tab.terminal.write('\x1b[33m远端 PTY 不可用，请检查主机状态后点击「重启终端」重试\x1b[0m\r\n');
    }
  }

  Future<void> _tryUpgradeToAndroidLocalShell(_LocalTermTab tab) async {
    final res = await GrassBagNativeBridge.instance.startLocalShellDetailed(
      tab.id,
      cwd: tab.cwd,
      cols: tab.lastCols,
      rows: tab.lastRows,
    );
    if (!mounted || tab.closed) {
      if (res['ok'] == true) {
        unawaited(GrassBagNativeBridge.instance.closeLocalShell(tab.id));
      }
      return;
    }
    if (res['ok'] != true) {
      final isIosLightweight = GrassBagNativeBridge.instance.isIosNative &&
          ref.read(appProvider).nativeRuntimeStatus.executorMode == 'nodemobile-only';
      setState(() => tab.exited = true);
      if (isIosLightweight) {
        return;
      }
      tab.terminal.write('\x1b[31m启动本机 Shell 失败：${res['error'] ?? '未知错误'}\x1b[0m\r\n');
      return;
    }
    tab.backend = _TermBackend.androidLocal;
    if (!tab.localModeLocked) {
      tab.isLocalPty = res['isPty'] == true;
    }
    if (tab.isLocalPty) {
      tab.sentCols = tab.lastCols;
      tab.sentRows = tab.lastRows;
      unawaited(GrassBagNativeBridge.instance.resizeLocalShell(tab.id, tab.lastCols, tab.lastRows));
    }
    final hasContainer = ref.read(appProvider).nativeRuntimeStatus.containerExtracted;
    final isIos = GrassBagNativeBridge.instance.isIosNative;
    final banner = hasContainer
        ? (isIos
            ? '✓ 已接入本机 Alpine 3.21 (iSH-ARM64) 实时 PTY (/bin/bash · NodeMobile 24)'
            : (tab.isLocalPty
                ? '✓ 已接入本机 Ubuntu 24.04.5 实时 PTY (/bin/bash · Node 24)'
                : '✓ 已接入本机 Ubuntu 24.04.5 容器 (/bin/bash · Node 24)'))
        : '✓ 已接入 Android 本机真实 Shell (/system/bin/sh)';
    tab.terminal.write('\r\n\x1b[32m$banner\x1b[0m\r\n');
    if (!tab.isLocalPty) {
      unawaited(
        GrassBagNativeBridge.instance.writeLocalShell(
          tab.id,
          'echo "[\$(id -un)@grassbag \$(pwd)]"\n',
        ),
      );
    }
  }

  String _applyLatchesToInput(String data) {
    if (_bypassLatchTransform || (_ctrl == _ModLatch.off && _alt == _ModLatch.off)) return data;
    var out = data;
    var ctrlTransformed = false;
    var altTransformed = false;
    if (_ctrl != _ModLatch.off && out.length == 1) {
      final code = out.toLowerCase().codeUnitAt(0);
      if (code >= 97 && code <= 122) {
        out = String.fromCharCode(code - 96);
        ctrlTransformed = true;
      } else if (out == '[' || out == '3') {
        out = '\x1b';
        ctrlTransformed = true;
      } else if (out == '\\' || out == '4') {
        out = '\x1c';
        ctrlTransformed = true;
      } else if (out == ']' || out == '5') {
        out = '\x1d';
        ctrlTransformed = true;
      } else if (out == '@' || out == ' ' || out == '2') {
        out = '\x00';
        ctrlTransformed = true;
      } else if (out == '^' || out == '6') {
        out = '\x1e';
        ctrlTransformed = true;
      } else if (out == '_' || out == '7' || out == '/') {
        out = '\x1f';
        ctrlTransformed = true;
      } else if (out == '?' || out == '8') {
        out = '\x7f';
        ctrlTransformed = true;
      }
    }
    if (_alt != _ModLatch.off && out.isNotEmpty) {
      out = '\x1b$out';
      altTransformed = true;
    }
    final clearCtrl = _ctrl == _ModLatch.once && ctrlTransformed;
    final clearAlt = _alt == _ModLatch.once && altTransformed;
    if ((clearCtrl || clearAlt) && mounted) {
      setState(() {
        if (clearCtrl) _ctrl = _ModLatch.off;
        if (clearAlt) _alt = _ModLatch.off;
      });
    }
    return out;
  }

  void _handleTabResize(_LocalTermTab tab, int w, int h) {
    if (w <= 0 || h <= 0) return;
    tab.lastCols = w;
    tab.lastRows = h;
    // Debounce SIGWINCH by 120ms & dedupe identical sizes so keyboard open/close
    // animations never flood the PTY with 60–120Hz redraw storms!
    tab.resizeDebounce?.cancel();
    tab.resizeDebounce = Timer(const Duration(milliseconds: 120), () {
      if (!mounted || tab.closed) return;
      if (tab.sentCols == tab.lastCols && tab.sentRows == tab.lastRows) return;
      final live = ref.read(appProvider.notifier).liveClient;
      if (tab.backend == _TermBackend.remoteWs &&
          tab.remoteTermId != null &&
          live != null &&
          identical(live, tab.ownerClient)) {
        tab.sentCols = tab.lastCols;
        tab.sentRows = tab.lastRows;
        live.stream.sendTerminalResize(tab.remoteTermId!, tab.lastCols, tab.lastRows);
      } else if (tab.backend == _TermBackend.androidLocal && tab.isLocalPty) {
        tab.sentCols = tab.lastCols;
        tab.sentRows = tab.lastRows;
        unawaited(
          GrassBagNativeBridge.instance.resizeLocalShell(tab.id, tab.lastCols, tab.lastRows),
        );
      }
    });
  }

  void _handleTabOutput(_LocalTermTab tab, String rawData) {
    if (!mounted || tab.closed || tab.hostId != ref.read(appProvider).activeHostId) return;
    if (tab.exited) {
      if ((rawData == '\r' || rawData == '\n') &&
          _tabs.isNotEmpty &&
          identical(_tabs[_activeIndex], tab)) {
        _restartActiveTab();
      }
      return;
    }
    final data = _applyLatchesToInput(rawData);
    final live = ref.read(appProvider.notifier).liveClient;
    if (tab.backend == _TermBackend.remoteWs) {
      if (tab.attaching) {
        return;
      }
      if (tab.remoteTermId != null &&
          live != null &&
          identical(live, tab.ownerClient)) {
        live.stream.sendTerminalInput(tab.remoteTermId!, data);
      } else if (!tab.exited) {
        tab.terminal.write('\r\n\x1b[33m[远程 PTY 连接已断开，点击右上角「重连」恢复]\x1b[0m\r\n');
        if (mounted) setState(() => tab.exited = true);
      }
      return;
    }
    if (tab.backend == _TermBackend.androidLocal && tab.isLocalPty) {
      unawaited(GrassBagNativeBridge.instance.writeLocalShell(tab.id, data));
      return;
    }
    // Line-buffered mode (Android non-PTY pipe or simulated fallback):
    // handles multi-line pastes, strips ANSI CSI sequences, supports ^C/^D, and
    // erases wide CJK / emoji grapheme clusters accurately!
    final buf = tab.lineBuffer;
    final cwd = tab.cwd;
    final isAndroidPipe = tab.backend == _TermBackend.androidLocal;
    final cleaned = data
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(_ansiEscapeRe, '');
    if (cleaned.isEmpty) return;

    for (final cluster in cleaned.characters) {
      if (cluster == '\n') {
        final line = buf.toString();
        buf.clear();
        tab.terminal.write('\r\n');
        if (isAndroidPipe) {
          unawaited(GrassBagNativeBridge.instance.writeLocalShell(tab.id, '$line\n'));
        } else {
          final cmd = line.trim();
          if (cmd.isNotEmpty) {
            _runSimulatedCommand(tab.terminal, cwd, cmd);
          }
          tab.terminal.write('\x1b[32m$cwd ❯\x1b[0m ');
        }
      } else if (cluster == '\x7f' || cluster == '\b') {
        if (buf.isNotEmpty) {
          final chars = buf.toString().characters;
          final removed = chars.last;
          buf
            ..clear()
            ..write(chars.skipLast(1).toString());
          final w = _displayWidthOfGrapheme(removed);
          tab.terminal.write(w >= 2 ? '\b\b  \b\b' : '\b \b');
        }
      } else if (cluster == '\x03') {
        buf.clear();
        if (isAndroidPipe) {
          tab.terminal.write('^C\r\n');
          unawaited(GrassBagNativeBridge.instance.signalLocalShell(tab.id, 'SIGINT'));
        } else {
          tab.terminal.write('^C\r\n\x1b[32m$cwd ❯\x1b[0m ');
        }
      } else if (cluster == '\x04') {
        if (buf.isEmpty) {
          if (isAndroidPipe) {
            tab.terminal.write('^D\r\n');
            unawaited(GrassBagNativeBridge.instance.writeLocalShell(tab.id, 'exit\n'));
          } else {
            tab.terminal.write('^D\r\n\x1b[32m$cwd ❯\x1b[0m ');
          }
        }
      } else if (cluster == '\x1b') {
        // Ignore bare Esc in line-buffered mode so cursor never jumps over prompt.
      } else {
        buf.write(cluster);
        tab.terminal.write(cluster);
      }
    }
  }

  _LocalTermTab _createTab({
    required String id,
    required String hostId,
    required String title,
    required String cwd,
    required _TermBackend backend,
    GbridgeClient? ownerClient,
    String? requestedShell,
    List<String> bootLines = const [],
  }) {
    late final _LocalTermTab tab;
    final appSnap = ref.read(appProvider);
    final term = Terminal(
      maxLines: 2000,
      onResize: (w, h, pw, ph) => tab.attachedState?._handleTabResize(tab, w, h),
      onOutput: (rawData) => tab.attachedState?._handleTabOutput(tab, rawData),
    );
    tab = _LocalTermTab(
      id: id,
      hostId: hostId,
      title: title,
      cwd: cwd,
      terminal: term,
      backend: backend,
      ownerClient: ownerClient,
      requestedShell: requestedShell,
      isTemporaryScope: appSnap.isTemporaryChat,
      temporaryRenderGen: appSnap.sessionRenderGen,
    )..attachToPage(this);
    for (final line in bootLines) {
      term.write('$line\r\n');
    }
    if (backend == _TermBackend.simulated) {
      final promptCwd = cwd.trim().isEmpty ? '临时沙箱' : cwd;
      term.write('\x1b[32m$promptCwd ❯\x1b[0m ');
    }
    return tab;
  }

  void _runSimulatedCommand(Terminal term, String cwd, String cmd) {
    if (cmd == 'clear') {
      term.write('\x1b[2J\x1b[H');
      return;
    }
    final kernelShortName =
        ref.read(appProvider).kernel.descriptor.effectiveShortName;
    term.write('\x1b[33m当前未连接运行中的 $kernelShortName 主机 PTY，无法执行: $cmd\x1b[0m\r\n');
  }

  void _addTab() => _addTabWithCwd(null);

  void _addTabWithCwd(String? customCwd, {String? shellPath, String? shellLabel}) {
    final n = ++_tabLabelSeq;
    final live = ref.read(appProvider.notifier).liveClient;
    final native = GrassBagNativeBridge.instance;
    final appState = ref.read(appProvider);
    final host = appState.activeHost;
    final canUseAndroidLocal = native.supportsMobileContainer && host.isLocal;

    final backend = (live != null && !canUseAndroidLocal)
        ? _TermBackend.remoteWs
        : (canUseAndroidLocal ? _TermBackend.androidLocal : _TermBackend.simulated);

    final baseLabel = (shellLabel != null && shellLabel.trim().isNotEmpty)
        ? shellLabel.trim()
        : (backend == _TermBackend.androidLocal ? 'bash' : 'shell');
    final newTab = _createTab(
      id: _nextTabId(host.id),
      hostId: host.id,
      title: '$baseLabel #$n',
      cwd: (customCwd != null && customCwd.trim().isNotEmpty)
          ? customCwd.trim()
          : (backend == _TermBackend.androidLocal
              ? _resolveLocalCwd(appState)
              : _resolveRemoteCwd(appState)),
      backend: backend,
      ownerClient: backend == _TermBackend.remoteWs ? live : null,
      requestedShell: shellPath,
      bootLines: backend == _TermBackend.simulated
          ? ['\x1b[90m主机「${host.name}」尚未连接，暂无法打开实时 PTY\x1b[0m']
          : const [],
    );

    setState(() {
      _tabs.add(newTab);
      _activeIndex = _tabs.length - 1;
    });
    _focusTab(_activeIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_tabScrollCtrl.hasClients) return;
      final maxExt = _tabScrollCtrl.position.maxScrollExtent;
      if (maxExt > 0) {
        if (GrassBagMotion.reduceMotion(context)) {
          _tabScrollCtrl.jumpTo(maxExt);
        } else {
          _tabScrollCtrl.animateTo(
            maxExt,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        }
      }
    });

    if (backend == _TermBackend.remoteWs && live != null) {
      unawaited(_attachRemotePty(newTab, live));
    } else if (backend == _TermBackend.androidLocal) {
      _nativeSub ??= native.events.listen(_onNativeEvent);
      unawaited(_tryUpgradeToAndroidLocalShell(newTab));
    }

    ref.read(appProvider.notifier).showToast('已新建「${host.name}」终端标签', tone: ToastTone.info);
  }

  void _scrollTabToBottomAndFocus(_LocalTermTab tab, {bool focus = true}) {
    if (focus && !tab.focusNode.hasFocus) {
      tab.focusNode.requestFocus();
    }
    if (tab.scrollController.hasClients) {
      final maxExt = tab.scrollController.position.maxScrollExtent;
      if ((maxExt - tab.scrollController.offset).abs() > 2.0) {
        tab.scrollController.jumpTo(maxExt);
      }
    }
  }

  void _toggleModifierLock(String key) {
    final tab = _tabs[_activeIndex];
    if (key == 'ctrl') {
      final next = _ctrl == _ModLatch.locked ? _ModLatch.off : _ModLatch.locked;
      GrassBagHaptics.confirm();
      setState(() => _ctrl = next);
      ref.read(appProvider.notifier).showToast(
            next == _ModLatch.locked ? '已锁定 CTRL（再次点击解除）' : '已解除 CTRL 锁定',
            tone: ToastTone.info,
          );
    } else if (key == 'alt') {
      final next = _alt == _ModLatch.locked ? _ModLatch.off : _ModLatch.locked;
      GrassBagHaptics.confirm();
      setState(() => _alt = next);
      ref.read(appProvider.notifier).showToast(
            next == _ModLatch.locked ? '已锁定 ALT（再次点击解除）' : '已解除 ALT 锁定',
            tone: ToastTone.info,
          );
    }
    if (!tab.focusNode.hasFocus) {
      tab.focusNode.requestFocus();
    }
  }

  void _promptRenameTab(int idx) {
    if (idx < 0 || idx >= _tabs.length) return;
    final target = _tabs[idx];
    final tier = ref.read(appProvider).glassTier;
    showGrassBagSheet<void>(
      context,
      title: '重命名终端标签',
      icon: CupertinoIcons.pencil,
      preferredHeight: 196,
      bodyBuilder: (sheetCtx) => _RenameTerminalTabSheetBody(
        initialTitle: target.title,
        tier: tier,
        onSave: (next) {
          if (next.isNotEmpty && mounted) {
            setState(() => target.title = next);
            if (target.backend == _TermBackend.remoteWs &&
                target.ownerClient != null &&
                target.remoteTermId != null &&
                target.remoteTermId!.isNotEmpty) {
              unawaited(
                target.ownerClient!
                    .patchTerminal(
                      target.remoteTermId!,
                      sessionId: target.remoteSessionId,
                      title: next,
                    )
                    .catchError((_) => const <String, dynamic>{}),
              );
            }
          }
          Navigator.of(sheetCtx).pop();
        },
        onCancel: () => Navigator.of(sheetCtx).pop(),
      ),
    );
  }

  void _sendExtraKey(String key) {
    final tab = _tabs[_activeIndex];
    if (key == 'ctrl') {
      // Single tap toggles `off <-> once` (and clears `locked -> off`) with 0ms latency so an
      // accidental tap can be cancelled immediately on a 2nd tap; long-press locks `CTRL`!
      final next = _ctrl == _ModLatch.off ? _ModLatch.once : _ModLatch.off;
      setState(() => _ctrl = next);
      if (!tab.focusNode.hasFocus) {
        tab.focusNode.requestFocus();
      }
      return;
    }
    if (key == 'alt') {
      final next = _alt == _ModLatch.off ? _ModLatch.once : _ModLatch.off;
      setState(() => _alt = next);
      if (!tab.focusNode.hasFocus) {
        tab.focusNode.requestFocus();
      }
      return;
    }

    if (key == 'ime_toggle') {
      GrassBagHaptics.selection();
      final next = !_imeTextMode;
      setState(() => _imeTextMode = next);
      ref.read(appProvider.notifier).showToast(
            next ? '已切换中文/语音输入模式' : '已切换终端极速直输模式',
            tone: ToastTone.info,
          );
      if (tab.focusNode.hasFocus) {
        tab.focusNode.unfocus();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || tab.closed) return;
          tab.focusNode.requestFocus();
          tab.viewKey.currentState?.requestKeyboard();
        });
      }
      return;
    }

    if (key == 'hide_kb') {
      FocusManager.instance.primaryFocus?.unfocus();
      return;
    }
    if (key == 'copy') {
      unawaited(_copySelection());
      return;
    }
    if (key == 'paste') {
      unawaited(_pasteClipboard());
      return;
    }

    final ctrlActive = _ctrl != _ModLatch.off;
    final altActive = _alt != _ModLatch.off;
    final specialKey = switch (key) {
      'esc' => TerminalKey.escape,
      'tab' => TerminalKey.tab,
      'home' => TerminalKey.home,
      'end' => TerminalKey.end,
      'left' => TerminalKey.arrowLeft,
      'up' => TerminalKey.arrowUp,
      'down' => TerminalKey.arrowDown,
      'right' => TerminalKey.arrowRight,
      _ => null,
    };
    if (specialKey != null) {
      final clearCtrl = _ctrl == _ModLatch.once;
      final clearAlt = _alt == _ModLatch.once;
      if (clearCtrl || clearAlt) {
        setState(() {
          if (clearCtrl) _ctrl = _ModLatch.off;
          if (clearAlt) _alt = _ModLatch.off;
        });
      }
      // Guard against locked Ctrl/Alt double-prefixing `keyInput`'s own escape sequence!
      _bypassLatchTransform = true;
      try {
        tab.terminal.keyInput(specialKey, ctrl: ctrlActive, alt: altActive);
      } finally {
        _bypassLatchTransform = false;
      }
      _scrollTabToBottomAndFocus(tab, focus: false);
      return;
    }
    final ctrlChar = switch (key) {
      'ctrl_c' => '\x03',
      'ctrl_d' => '\x04',
      'ctrl_z' => '\x1a',
      _ => null,
    };
    if (ctrlChar != null) {
      final clearCtrl = _ctrl == _ModLatch.once;
      if (clearCtrl) {
        setState(() {
          _ctrl = _ModLatch.off;
        });
      }
      _bypassLatchTransform = true;
      try {
        tab.terminal.textInput(ctrlChar);
      } finally {
        _bypassLatchTransform = false;
      }
      _scrollTabToBottomAndFocus(tab, focus: false);
      return;
    }
    // Single characters flow through `onOutput`, where `_applyLatchesToInput` applies Ctrl/Alt!
    tab.terminal.textInput(key);
    _scrollTabToBottomAndFocus(tab, focus: false);
  }

  void _openMoreSheet({Offset? anchor, Rect? targetRect}) {
    final activeTab = _tabs[_activeIndex];
    final tier = ref.read(appProvider).glassTier;
    final media = MediaQuery.of(context);
    final envLabel = switch (activeTab.backend) {
      _TermBackend.remoteWs => '实时远程 PTY',
      _TermBackend.androidLocal => GrassBagNativeBridge.instance.isIosNative
          ? (ref.read(appProvider).nativeRuntimeStatus.executorMode == 'nodemobile-only'
              ? '轻量模式（无本机 Shell）'
              : 'iOS 本机 Shell')
          : 'Android 本机 Shell',
      _TermBackend.simulated =>
        ref.read(appProvider).activeHost.isLocal ? '未连接本机引擎' : '等待连接远程主机',
    };
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: targetRect,
        globalAnchor: anchor ??
            targetRect?.center ??
            Offset(media.size.width - 24, media.viewPadding.top + 62),
        headerTitle: '终端选项 · $envLabel',
        items: [
          if (activeTab.terminalController.selection != null)
            GrassBagContextMenuItem(
              label: '复制选中文本',
              icon: CupertinoIcons.doc_on_doc,
              onTap: () => unawaited(_copySelection()),
            ),
          GrassBagContextMenuItem(
            label: activeTab.terminalController.selection != null
                ? '引用选中输出'
                : '引用最近输出',
            icon: CupertinoIcons.quote_bubble,
            onTap: _quoteTerminalToChat,
          ),
          GrassBagContextMenuItem(
            label: '粘贴剪贴板',
            icon: CupertinoIcons.doc_on_clipboard,
            onTap: () => unawaited(_pasteClipboard()),
          ),
          GrassBagContextMenuItem(
            label: _imeTextMode ? '关闭中文/语音输入' : '中文/语音输入',
            subtitle: _imeTextMode ? '切回直输模式' : '支持拼音与语音听写',
            icon: CupertinoIcons.globe,
            selected: _imeTextMode,
            onTap: () => _sendExtraKey('ime_toggle'),
          ),
          GrassBagContextMenuItem(
            label: '字号 (${_fontSize.toStringAsFixed(1)} pt)',
            icon: CupertinoIcons.textformat_size,
            onTap: () {
              final next = _fontSize == 12.5 ? 14.0 : (_fontSize == 14.0 ? 11.0 : 12.5);
              setState(() => _fontSize = next);
              ref.read(appProvider.notifier).showToast(
                '终端字号已切换为 ${next.toStringAsFixed(1)} pt',
                tone: ToastTone.info,
              );
            },
          ),
          GrassBagContextMenuItem(
            label: '复制最近输出',
            icon: CupertinoIcons.doc_on_doc,
            onTap: () {
              final buf = activeTab.terminal.buffer;
              final totalLines = buf.lines.length;
              final start = math.max(0, totalLines - 120);
              final lines = <String>[];
              for (var i = start; i < totalLines; i++) {
                lines.add(buf.lines[i].getText().trimRight());
              }
              final text = lines.join('\n').trim();
              if (text.isEmpty) {
                ref.read(appProvider.notifier).showToast('当前终端暂无可复制输出', tone: ToastTone.info);
                return;
              }
              Clipboard.setData(ClipboardData(text: text));
              ref.read(appProvider.notifier).showToast('已复制最近终端输出', tone: ToastTone.ok);
            },
          ),
          GrassBagContextMenuItem(
            label: '清屏',
            icon: CupertinoIcons.sparkles,
            dividerBefore: true,
            onTap: () {
              if (activeTab.backend == _TermBackend.simulated) {
                activeTab.terminal.write('\x1b[3J\x1b[2J\x1b[H');
                activeTab.terminal.write('\x1b[32m${activeTab.cwd} ❯\x1b[0m ');
              } else {
                // Send Ctrl+L (\x0c) to live PTY so the shell cleanly redraws its prompt!
                activeTab.terminal.write('\x1b[3J\x1b[2J\x1b[H');
                _bypassLatchTransform = true;
                try {
                  activeTab.terminal.textInput('\x0c');
                } finally {
                  _bypassLatchTransform = false;
                }
              }
            },
          ),
          GrassBagContextMenuItem(
            label: '重启当前终端',
            icon: CupertinoIcons.refresh,
            destructive: !activeTab.exited && activeTab.backend != _TermBackend.simulated,
            onTap: () => unawaited(_confirmAndRestartActiveTab()),
          ),
          if (_tabs.length > 1)
            GrassBagContextMenuItem(
              label: '关闭当前标签',
              icon: CupertinoIcons.xmark_circle_fill,
              destructive: true,
              dividerBefore: true,
              onTap: () => _closeTabAt(_activeIndex),
            ),
          GrassBagContextMenuItem(
            label: '终止全部终端并退出',
            subtitle: '直接点左上角返回可在后台保持终端运行',
            icon: CupertinoIcons.power,
            destructive: true,
            dividerBefore: _tabs.length <= 1,
            onTap: () => unawaited(_closeAllTabsAndExit()),
          ),
        ],
      ),
    );
  }

  static final RegExp _ansiEscapeRe = RegExp(r'\x1b\[[0-9;?]*[ -/]*[@-~]');

  static int _displayWidthOfGrapheme(String grapheme) {
    if (grapheme.isEmpty) return 0;
    final cp = grapheme.runes.first;
    // East Asian Wide / Fullwidth / CJK / Emoji ranges render 2 cells wide in terminal.
    if ((cp >= 0x1100 && cp <= 0x115F) ||
        (cp >= 0x2E80 && cp <= 0xA4CF) ||
        (cp >= 0xAC00 && cp <= 0xD7A3) ||
        (cp >= 0xF900 && cp <= 0xFAFF) ||
        (cp >= 0xFE10 && cp <= 0xFE6F) ||
        (cp >= 0xFF00 && cp <= 0xFF60) ||
        (cp >= 0xFFE0 && cp <= 0xFFE6) ||
        cp >= 0x1F300) {
      return 2;
    }
    return 1;
  }

  TerminalTheme? _cachedTerminalTheme;
  (GrassBagAccent, Color, Color)? _cachedTerminalThemeKey;

  TerminalTheme _resolveTerminalTheme(GrassBagTokens t) {
    final darkTokens = GrassBagTokens.resolve(t.accent, Brightness.dark);
    final key = (t.accent, darkTokens.codeBg, darkTokens.codeFg);
    if (_cachedTerminalTheme != null && _cachedTerminalThemeKey == key) {
      return _cachedTerminalTheme!;
    }
    final darkAccent = darkTokens.primaryHi;
    // Translucent block cursor (`alpha: 0.45`) so glyphs beneath the cursor remain 100% legible
    // across all 6 accent palettes including pure-white Graphite!
    final built = TerminalTheme(
      cursor: darkAccent.withValues(alpha: 0.45),
      selection: darkAccent.withValues(alpha: 0.35),
      foreground: darkTokens.codeFg,
      background: darkTokens.codeBg,
      black: const Color(0xFF1A2026),
      red: const Color(0xFFE69089),
      green: const Color(0xFF5DD199),
      yellow: const Color(0xFFEDB060),
      blue: const Color(0xFF8CB9D7),
      magenta: const Color(0xFFB8ABD2),
      cyan: const Color(0xFF72C6D8),
      white: const Color(0xFFE5EBF0),
      brightBlack: const Color(0xFF6B7D8C),
      brightRed: const Color(0xFFF3A7A1),
      brightGreen: const Color(0xFF7CE0AF),
      brightYellow: const Color(0xFFF4C582),
      brightBlue: const Color(0xFFA8D0EC),
      brightMagenta: const Color(0xFFCEC3E5),
      brightCyan: const Color(0xFF93DBE9),
      brightWhite: const Color(0xFFFFFFFF),
      searchHitBackground: const Color(0x66EDB060),
      searchHitBackgroundCurrent: const Color(0xAAEDB060),
      searchHitForeground: Colors.black,
    );
    _cachedTerminalThemeKey = key;
    _cachedTerminalTheme = built;
    return built;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next && next != _boundHostId) {
        _resetForHostSwitch();
      }
    });
    ref.listen<({bool temp, int gen})>(
      appProvider.select((s) => (temp: s.isTemporaryChat, gen: s.sessionRenderGen)),
      (prev, next) {
        if (prev != null && (prev.temp != next.temp || (prev.temp && prev.gen != next.gen))) {
          _handleTemporaryScopeTransition();
        }
      },
    );
    ref.listen<ConnectionPhase>(appProvider.select((s) => s.connectionPhase), (prev, next) {
      if (_tabs.isEmpty) return;
      if (next == ConnectionPhase.connected) {
        final appState = ref.read(appProvider);
        final live = ref.read(appProvider.notifier).liveClient;
        final isAndroidLocal =
            GrassBagNativeBridge.instance.supportsMobileContainer && appState.activeHost.isLocal;
        if (live != null) {
          _ensureWsSubscription(live);
        }
        if (!isAndroidLocal && live != null) {
          for (var ti = 0; ti < _tabs.length; ti++) {
            final item = _tabs[ti];
            if (item.closed || item.attaching) continue;
            // Re-attach existing live remote PTY via snapshot replay without killing it!
            if (item.backend == _TermBackend.remoteWs &&
                !item.exited &&
                item.remoteTermId != null &&
                item.remoteTermId!.isNotEmpty &&
                item.wsChannel != null &&
                item.wsChannel!.isNotEmpty) {
              if (item.disconnected || !identical(item.ownerClient, live)) {
                item.ownerClient = live;
                item.disconnected = false;
                item.terminal.write('\r\n\x1b[32m[连接已恢复，正在同步终端会话…]\x1b[0m\r\n');
                live.stream.subscribe(item.wsChannel!, force: true);
                live.stream.sendTerminalResize(item.remoteTermId!, item.lastCols, item.lastRows);
              }
              continue;
            }
            final needsNewPty = item.backend == _TermBackend.simulated ||
                (item.backend == _TermBackend.remoteWs &&
                    (!identical(item.ownerClient, live) || item.exited));
            if (needsNewPty) {
              if (ti == _activeIndex) {
                _restartActiveTab();
              } else {
                final prevOwner = item.ownerClient;
                if (item.wsChannel != null && prevOwner != null) {
                  prevOwner.stream.unsubscribe(item.wsChannel!);
                  item.wsChannel = null;
                }
                item.remoteTermId = null;
                item.remoteSessionId = null;
                item.ownerClient = live;
                item.exited = false;
                item.disconnected = false;
                unawaited(_attachRemotePty(item, live));
              }
            }
          }
          if (mounted) setState(() {});
        }
      } else if (next == ConnectionPhase.disconnected ||
          next == ConnectionPhase.error ||
          next == ConnectionPhase.needsAuth) {
        var changed = false;
        for (final t in _tabs) {
          if (t.backend == _TermBackend.remoteWs && !t.exited && !t.disconnected) {
            t.disconnected = true;
            t.terminal.write('\r\n\x1b[33m[连接暂时断开，远端终端保持运行，网络恢复后将自动续接]\x1b[0m\r\n');
            changed = true;
          }
        }
        if (changed && mounted) setState(() {});
      }
    });
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          activeHostName: s.activeHost.name,
          isLocalHost: s.activeHost.isLocal,
          executorMode: s.nativeRuntimeStatus.executorMode,
          hasPairedRemoteHosts: s.hosts.any((h) => !h.isLocal),
        ),
      ),
    );
    final hasScopedGlassTier = GrassBagGlassTierScope.maybeOf(context) != null;
    final glassTier = hasScopedGlassTier
        ? resolveAmbientGlassTier(context)
        : resolveEffectiveGlassTier(context, slice.glassTier);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final t = GrassBagTokens.of(context);
    final tab = _tabs[_activeIndex];
    final isIosLocal = !kIsWeb && GrassBagNativeBridge.instance.isIosNative;
    final isIosLightweightLocal =
        isIosLocal && slice.isLocalHost && slice.executorMode == 'nodemobile-only';
    final showLightweightGuidance =
        isIosLightweightLocal && tab.backend != _TermBackend.remoteWs;
    final botPad = MediaQuery.viewPaddingOf(context).bottom;
    final restingBottomMargin = botPad > 0 ? botPad + 8.0 : 14.0;

    // Primary shell/vim navigation, interrupt & paste cluster fits on 390px screens without scrolling!
    List<(String, String)> buildExtraKeys(bool hasSelection) => <(String, String)>[
          ('Esc', 'esc'),
          ('Tab', 'tab'),
          (
            switch (_ctrl) {
              _ModLatch.off => 'Ctrl',
              _ModLatch.once => 'Ctrl•',
              _ModLatch.locked => 'CTRL',
            },
            'ctrl',
          ),
          ('粘贴', 'paste'),
          ('^C', 'ctrl_c'),
          ('↑', 'up'),
          ('↓', 'down'),
          ('←', 'left'),
          ('→', 'right'),
          (
            switch (_alt) {
              _ModLatch.off => 'Alt',
              _ModLatch.once => 'Alt•',
              _ModLatch.locked => 'ALT',
            },
            'alt',
          ),
          ('^D', 'ctrl_d'),
          ('^Z', 'ctrl_z'),
          ('Home', 'home'),
          ('End', 'end'),
          ('|', '|'),
          ('~', '~'),
          ('/', '/'),
          ('-', '-'),
        ];

    List<(String, String)> buildExtraKeysRow1() => <(String, String)>[
          ('Esc', 'esc'),
          ('Tab', 'tab'),
          (
            switch (_ctrl) {
              _ModLatch.off => 'Ctrl',
              _ModLatch.once => 'Ctrl•',
              _ModLatch.locked => 'CTRL',
            },
            'ctrl',
          ),
          (
            switch (_alt) {
              _ModLatch.off => 'Alt',
              _ModLatch.once => 'Alt•',
              _ModLatch.locked => 'ALT',
            },
            'alt',
          ),
          ('^C', 'ctrl_c'),
          ('/', '/'),
          ('-', '-'),
          ('|', '|'),
        ];

    List<(String, String)> buildExtraKeysRow2() => <(String, String)>[
          ('粘贴', 'paste'),
          ('←', 'left'),
          ('↓', 'down'),
          ('↑', 'up'),
          ('→', 'right'),
          ('~', '~'),
          ('.', '.'),
          ('*', '*'),
          ('Home', 'home'),
          ('End', 'end'),
          ('^D', 'ctrl_d'),
          ('^Z', 'ctrl_z'),
        ];

    void handleBackToChat() {
      FocusManager.instance.primaryFocus?.unfocus();
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    }

    final headerActions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!showLightweightGuidance &&
            (tab.exited ||
                tab.disconnected ||
                tab.backend == _TermBackend.simulated)) ...[
          GrassBagGlassCircleButton(
            icon: CupertinoIcons.refresh,
            iconSize: 17,
            iconColor: t.primary,
            tooltip: tab.backend == _TermBackend.simulated
                ? '重连主机'
                : (tab.backend == _TermBackend.remoteWs ? '重连' : '重启'),
            tier: glassTier,
            useOwnLayer: false,
            onTap: () {
              if (tab.disconnected &&
                  !tab.exited &&
                  tab.backend == _TermBackend.remoteWs) {
                unawaited(
                  ref
                      .read(appProvider.notifier)
                      .probeAndRefreshHost(ref.read(appProvider).activeHost.id),
                );
              } else {
                unawaited(_confirmAndRestartActiveTab());
              }
            },
          ),
          const SizedBox(width: 8),
        ],
        if (!showLightweightGuidance) ...[
          Builder(
            builder: (quoteBtnCtx) => GrassBagGlassCircleButton(
              icon: CupertinoIcons.quote_bubble,
              iconSize: 16,
              tooltip: '引用终端输出到对话',
              tier: glassTier,
              useOwnLayer: false,
              onTap: () {
                final box = quoteBtnCtx.findRenderObject();
                final rect = (box is RenderBox && box.hasSize && box.attached)
                    ? (box.localToGlobal(Offset.zero) & box.size)
                    : null;
                _handleHeaderQuoteTap(rect);
              },
            ),
          ),
          const SizedBox(width: 8),
        ],
        Builder(
          builder: (btnCtx) => GrassBagGlassCircleButton(
            icon: CupertinoIcons.ellipsis,
            tooltip: '更多',
            tier: glassTier,
            useOwnLayer: false,
            onTap: () {
              final box = btnCtx.findRenderObject();
              final rect = (box is RenderBox && box.hasSize && box.attached)
                  ? (box.localToGlobal(Offset.zero) & box.size)
                  : null;
              _openMoreSheet(targetRect: rect);
            },
          ),
        ),
      ],
    );

    final bodyStack = Stack(
      children: [
        Column(
          children: [
            if (widget.embedded)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                child: Row(
                  children: [
                    Icon(CupertinoIcons.chevron_left_slash_chevron_right, size: 14, color: t.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        showLightweightGuidance
                            ? '轻量模式 · 未启用本机 iSH'
                            : '${slice.activeHostName} · ${_formatTerminalCwd(tab.cwd)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                      ),
                    ),
                    headerActions,
                  ],
                ),
              )
            else
              GrassBagUnifiedHeader(
                title: '终端',
                subtitle: showLightweightGuidance
                    ? '轻量模式 · 未启用本机 iSH'
                    : '${slice.activeHostName} · ${_formatTerminalCwd(tab.cwd)}',
                tier: glassTier,
                floating: false,
                minTrailingSlots: showLightweightGuidance ? 1 : 3,
                onBack: handleBackToChat,
                trailing: headerActions,
              ),
                if (showLightweightGuidance)
                  Expanded(
                    child: _IosLightweightTerminalGuidance(
                      tier: glassTier,
                      hasPairedRemoteHosts: slice.hasPairedRemoteHosts,
                      bottomPadding: restingBottomMargin + 24.0,
                      onConnectRemote: () {
                        if (slice.hasPairedRemoteHosts) {
                          showHostQuickSheet(context, ref);
                        } else {
                          showPairComputerSheet(context);
                        }
                      },
                      onPairNew: () => showPairComputerSheet(context),
                    ),
                  )
                else ...[
                SizedBox(
                  height: 42,
                  child: ListView.separated(
                    controller: _tabScrollCtrl,
                    scrollDirection: Axis.horizontal,
                    clipBehavior: Clip.none,
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _tabs.length + 1,
                    separatorBuilder: (_, __) => const SizedBox(width: 8),
                    itemBuilder: (_, idx) {
                      if (idx == _tabs.length) {
                        return Center(
                          child: GrassBagGlassLongPressTrigger(
                            tier: glassTier,
                            isCircle: true,
                            menuBuilder: (_) => GrassBagLongPressMenuSpec(
                              headerTitle: '选择 Shell 新建标签',
                              menuWidth: 210,
                              preferAbove: false,
                              items: [
                                GrassBagContextMenuItem(
                                  label: '默认 Shell',
                                  icon: CupertinoIcons.chevron_left_slash_chevron_right,
                                  onTap: _addTab,
                                ),
                                if (_availableShells.isNotEmpty)
                                  for (final sh in _availableShells)
                                    GrassBagContextMenuItem(
                                      label: sh.label,
                                      icon: CupertinoIcons.chevron_right_2,
                                      onTap: () => _addTabWithCwd(
                                        null,
                                        shellPath: sh.path,
                                        shellLabel: sh.path.split(RegExp(r'[\\/]+')).last,
                                      ),
                                    )
                                else if (ref.read(appProvider).liveCapabilities?.host.platform.toLowerCase() ==
                                    'win32') ...[
                                  GrassBagContextMenuItem(
                                    label: 'PowerShell (powershell.exe)',
                                    icon: CupertinoIcons.chevron_right_2,
                                    onTap: () => _addTabWithCwd(
                                      null,
                                      shellPath: 'powershell.exe',
                                      shellLabel: 'pwsh',
                                    ),
                                  ),
                                  GrassBagContextMenuItem(
                                    label: 'CMD (cmd.exe)',
                                    icon: CupertinoIcons.command,
                                    onTap: () => _addTabWithCwd(
                                      null,
                                      shellPath: 'cmd.exe',
                                      shellLabel: 'cmd',
                                    ),
                                  ),
                                ] else ...[
                                  GrassBagContextMenuItem(
                                    label: 'zsh (/bin/zsh)',
                                    icon: CupertinoIcons.chevron_right_2,
                                    onTap: () => _addTabWithCwd(null, shellPath: '/bin/zsh', shellLabel: 'zsh'),
                                  ),
                                  GrassBagContextMenuItem(
                                    label: 'bash (/bin/bash)',
                                    icon: CupertinoIcons.chevron_right,
                                    onTap: () => _addTabWithCwd(null, shellPath: '/bin/bash', shellLabel: 'bash'),
                                  ),
                                  GrassBagContextMenuItem(
                                    label: 'sh (/bin/sh)',
                                    icon: CupertinoIcons.command,
                                    onTap: () => _addTabWithCwd(null, shellPath: '/bin/sh', shellLabel: 'sh'),
                                  ),
                                ],
                              ],
                            ),
                            child: Tooltip(
                              message: '新建终端标签（长按选择 Shell）',
                              child: GrassBagSpringTap(
                                onTap: _addTab,
                                pressedScale: 0.90,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isCircle: true,
                                  interactive: true,
                                  width: 36,
                                  height: 36,
                                  alignment: Alignment.center,
                                  child: Icon(CupertinoIcons.add, size: 17, color: t.text2),
                                ),
                              ),
                            ),
                          ),
                        );
                      }
                      final item = _tabs[idx];
                      final active = idx == _activeIndex;
                      final canCloseInline = _tabs.length > 1;
                      final isSolid = glassTier == GrassBagGlassTier.solid ||
                          reduceTransparency ||
                          highContrast;
                      final isFrosted =
                          !isSolid && glassTier == GrassBagGlassTier.frosted;
                      final Color tabFillColor;
                      if (highContrast) {
                        tabFillColor = active
                            ? Color.lerp(
                                t.cardSolid,
                                t.primary,
                                t.isDark ? 0.22 : 0.18,
                              )!
                            : t.cardSolid;
                      } else if (isSolid) {
                        if (active) {
                          tabFillColor = Color.lerp(
                            t.cardSolid,
                            t.primary,
                            t.isDark ? 0.20 : 0.14,
                          )!;
                        } else {
                          tabFillColor = t.isDark
                              ? Color.lerp(t.cardSolid, Colors.white, 0.08)!
                              : Color.lerp(Colors.white, Colors.black, 0.05)!;
                        }
                      } else if (active) {
                        tabFillColor = t.isDark
                            ? t.primary.withValues(alpha: isFrosted ? 0.24 : 0.19)
                            : Color.lerp(
                                Colors.white,
                                t.primary,
                                isFrosted ? 0.11 : 0.09,
                              )!
                                .withValues(alpha: isFrosted ? 0.86 : 0.72);
                      } else {
                        tabFillColor = t.isDark
                            ? Colors.white.withValues(alpha: isFrosted ? 0.09 : 0.065)
                            : Colors.white.withValues(alpha: isFrosted ? 0.68 : 0.54);
                      }
                      final tabActiveFg =
                          (t.isDark && (isSolid || highContrast))
                              ? t.primaryHi
                              : t.primary;
                      final tabInactiveFg = highContrast ? t.text : t.text2;
                      return Center(
                        child: GrassBagGlassLongPressTrigger(
                          tier: glassTier,
                          anticipationBorderRadius: 999,
                          menuBuilder: (_) => GrassBagLongPressMenuSpec(
                            headerTitle: item.title,
                            headerSubtitle: _formatTerminalCwd(item.cwd),
                            menuWidth: 224.0,
                            preferAbove: false,
                            items: [
                              GrassBagContextMenuItem(
                                label: '重命名标签',
                                icon: CupertinoIcons.pencil,
                                onTap: () => _promptRenameTab(idx),
                              ),
                              GrassBagContextMenuItem(
                                label: '同目录新建标签',
                                icon: CupertinoIcons.plus_square_on_square,
                                onTap: () => _addTabWithCwd(item.cwd),
                              ),
                              GrassBagContextMenuItem(
                                label: '重启此终端',
                                icon: CupertinoIcons.refresh,
                                onTap: () {
                                  if (_activeIndex != idx) {
                                    setState(() => _activeIndex = idx);
                                  }
                                  unawaited(_confirmAndRestartActiveTab());
                                },
                              ),
                              if (_tabs.length > 1)
                                GrassBagContextMenuItem(
                                  label: '关闭此标签',
                                  icon: CupertinoIcons.trash,
                                  destructive: true,
                                  dividerBefore: true,
                                  onTap: () => unawaited(_closeTabAt(idx)),
                                ),
                            ],
                          ),
                          child: GrassBagSpringTap(
                            onTap: () {
                              if (_activeIndex == idx) return;
                              final hadFocus = _tabs.any((tabItem) => tabItem.focusNode.hasFocus);
                              setState(() {
                                _activeIndex = idx;
                                _ctrl = _ModLatch.off;
                                _alt = _ModLatch.off;
                              });
                              if (!GrassBagMotion.reduceMotion(context)) {
                                _tabPulseCtrl.forward(from: 0.0);
                              }
                              if (hadFocus) {
                                _focusTab(idx);
                              }
                            },
                            pressedScale: 0.94,
                            borderRadius: 999,
                            haptic: true,
                          child: CustomPaint(
                            foregroundPainter: isSolid
                                ? null
                                : GrassBagFresnelRimPainter(
                                    isDark: t.isDark,
                                    isPill: true,
                                    accent: active ? t.primary : null,
                                    tinted: active,
                                    innerWell: !active,
                                    frosted: isFrosted,
                                    paintTopSheen: false,
                                    strokeWidth: active ? 0.62 : 0.55,
                                  ),
                            child: AnimatedContainer(
                              duration: GrassBagMotion.duration(
                                context,
                                const Duration(milliseconds: 180),
                              ),
                              curve: Curves.easeOutCubic,
                              height: 36,
                              padding: EdgeInsets.fromLTRB(
                                13,
                                0,
                                canCloseInline ? 4 : 13,
                                0,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: tabFillColor,
                                borderRadius: BorderRadius.circular(999),
                                border: highContrast
                                    ? Border.all(
                                        color: active ? t.primary : t.sepStrong,
                                        width: 1.0,
                                      )
                                    : (isSolid
                                        ? Border.all(
                                            color: active
                                                ? t.primary.withValues(
                                                    alpha: t.isDark ? 0.46 : 0.34,
                                                  )
                                                : t.sep,
                                            width: 0.6,
                                          )
                                        : null),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  GrassBagStatusDot(
                                    size: 6.5,
                                    pulsing: item.attaching,
                                    color: (item.exited || item.closed)
                                        ? t.text3.withValues(alpha: 0.45)
                                        : (item.attaching
                                            ? t.primary
                                            : (item.backend == _TermBackend.simulated
                                                ? t.warn
                                                : (active
                                                    ? t.ok
                                                    : t.ok.withValues(alpha: 0.65)))),
                                  ),
                                  const SizedBox(width: 6.5),
                                  Text(
                                    item.title,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                      color: active ? tabActiveFg : tabInactiveFg,
                                    ),
                                  ),
                                  Builder(
                                    builder: (closeCtx) {
                                      final closeWidget = canCloseInline
                                          ? Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const SizedBox(width: 8),
                                                Tooltip(
                                                  message: '关闭此终端',
                                                  child: GestureDetector(
                                                    behavior: HitTestBehavior.opaque,
                                                    onTap: () {
                                                      GrassBagHaptics.selection();
                                                      _closeTabAt(idx);
                                                    },
                                                    child: SizedBox(
                                                      width: 34,
                                                      height: 36,
                                                      child: Center(
                                                        child: Icon(
                                                          CupertinoIcons.xmark,
                                                          size: 12.5,
                                                          color: active
                                                              ? tabActiveFg
                                                              : (highContrast
                                                                  ? t.text2
                                                                  : t.text3),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            )
                                          : const SizedBox.shrink();
                                      if (GrassBagMotion.reduceMotion(closeCtx)) {
                                        return closeWidget;
                                      }
                                      return AnimatedSize(
                                        duration: const Duration(milliseconds: 170),
                                        curve: Curves.easeOutCubic,
                                        child: closeWidget,
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: _TerminalKeyboardMargin(
                    restingBottomMargin: restingBottomMargin,
                    child: () {
                      final darkTerm = GrassBagTokens.resolve(
                        t.accent,
                        Brightness.dark,
                        highContrast: highContrast,
                      );
                      final consoleTier = glassTier;
                      final consoleSolid = consoleTier == GrassBagGlassTier.solid;
                      final consoleFrosted = consoleTier == GrassBagGlassTier.frosted;
                      final consoleHighContrast = highContrast;
                      final consoleCard = DecoratedBox(
                        decoration: ShapeDecoration(
                          color: darkTerm.codeBg,
                          shape: RoundedSuperellipseBorder(
                            borderRadius: BorderRadius.circular(24),
                            side: consoleHighContrast
                                ? BorderSide(
                                    color: t.isDark
                                        ? Colors.white.withValues(alpha: 0.28)
                                        : Colors.black.withValues(alpha: 0.28),
                                    width: 1.0,
                                  )
                                : (consoleSolid
                                    ? BorderSide(
                                        color: t.isDark
                                            ? Colors.white.withValues(alpha: 0.10)
                                            : Colors.black.withValues(alpha: 0.10),
                                        width: 0.55,
                                      )
                                    : BorderSide.none),
                          ),
                        ),
                        child: ClipRSuperellipse(
                          borderRadius: BorderRadius.circular(24),
                          child: Column(
                            children: [
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
                                  // Keep all open tabs mounted via IndexedStack so switching tabs
                                  // preserves scrollback offset, text selection & soft-keyboard focus!
                                  // GrassBagControlledOpacity elides OpacityLayer completely at 1.0.
                                  child: AnimatedBuilder(
                                    animation: _tabPulseOpacity,
                                    builder: (_, child) => GrassBagControlledOpacity(
                                      // Keep terminal console at 1.0 (zero OpacityLayer flash on tab switch!).
                                      opacity: 1.0,
                                      child: child,
                                    ),
                                    child: Stack(
                                      children: [
                                        IndexedStack(
                                          index: _activeIndex,
                                          children: [
                                            for (var idx = 0; idx < _tabs.length; idx++)
                                              () {
                                                final item = _tabs[idx];
                                                return TickerMode(
                                                  key: ValueKey(item.id),
                                                  enabled: idx == _activeIndex,
                                                  child: RepaintBoundary(
                                                    child: TerminalView(
                                                      item.terminal,
                                                      key: item.viewKey,
                                                      controller: item.terminalController,
                                                      scrollController: item.scrollController,
                                                      focusNode: item.focusNode,
                                                      onSecondaryTapDown: (details, _) {
                                                        _openMoreSheet(anchor: details.globalPosition);
                                                      },
                                                      deleteDetection: !kIsWeb &&
                                                          (defaultTargetPlatform == TargetPlatform.android ||
                                                              defaultTargetPlatform == TargetPlatform.iOS),
                                                      keyboardType: _imeTextMode
                                                          ? TextInputType.text
                                                          : TextInputType.visiblePassword,
                                                      alwaysShowCursor: true,
                                                      textStyle: TerminalStyle(
                                                        fontSize: _fontSize,
                                                        fontFamily: GrassBagAppleNativeUi.isApplePlatform
                                                            ? 'SF Mono'
                                                            : (kIsWeb ? 'Menlo' : 'monospace'),
                                                        fontFamilyFallback: const [
                                                          'SF Mono',
                                                          'Menlo',
                                                          'Monaco',
                                                          'Consolas',
                                                          'Liberation Mono',
                                                          'Courier New',
                                                          'monospace',
                                                        ],
                                                      ),
                                                      theme: _resolveTerminalTheme(t),
                                                      autofocus: false,
                                                    ),
                                                  ),
                                                );
                                              }(),
                                          ],
                                        ),
                                        // Persistent modifier-latch indicator on the console frame so
                                        // locked Ctrl/Alt is NEVER forgotten when the key bar is scrolled!
                                        if (_ctrl != _ModLatch.off || _alt != _ModLatch.off)
                                          Positioned(
                                            top: 8,
                                            right: 8,
                                            child: Tooltip(
                                              message: '点击取消修饰键锁定',
                                              child: GrassBagSpringTap(
                                                onTap: () {
                                                  GrassBagHaptics.selection();
                                                  setState(() {
                                                    _ctrl = _ModLatch.off;
                                                    _alt = _ModLatch.off;
                                                  });
                                                },
                                                pressedScale: 0.92,
                                                borderRadius: 999,
                                                enablePointerGlow: false,
                                                haptic: false,
                                                child: CustomPaint(
                                                  foregroundPainter: consoleSolid
                                                      ? null
                                                      : GrassBagFresnelRimPainter(
                                                          isDark: true,
                                                          isPill: true,
                                                          accent: darkTerm.primaryHi,
                                                          tinted: true,
                                                          frosted: consoleTier ==
                                                              GrassBagGlassTier.frosted,
                                                          paintTopSheen: false,
                                                          strokeWidth: 0.55,
                                                        ),
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 4.5,
                                                    ),
                                                    decoration: ShapeDecoration(
                                                      color: consoleSolid
                                                          ? Color.lerp(
                                                              darkTerm.codeBar,
                                                              darkTerm.primary,
                                                              0.42,
                                                            )!
                                                          : darkTerm.primary.withValues(
                                                              alpha: consoleTier ==
                                                                      GrassBagGlassTier.frosted
                                                                  ? 0.36
                                                                  : 0.28,
                                                            ),
                                                      shape: StadiumBorder(
                                                        side: consoleSolid
                                                            ? BorderSide(
                                                                color: darkTerm.primaryHi
                                                                    .withValues(alpha: 0.42),
                                                                width: 0.55,
                                                              )
                                                            : BorderSide.none,
                                                      ),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        Text(
                                                          [
                                                            if (_ctrl == _ModLatch.once) 'Ctrl•',
                                                            if (_ctrl == _ModLatch.locked) 'CTRL 锁定',
                                                            if (_alt == _ModLatch.once) 'Alt•',
                                                            if (_alt == _ModLatch.locked) 'ALT 锁定',
                                                          ].join(' + '),
                                                          style: const TextStyle(
                                                            fontFamily: 'monospace',
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.w700,
                                                            color: Colors.white,
                                                          ),
                                                        ),
                                                        const SizedBox(width: 4.5),
                                                        Icon(
                                                          CupertinoIcons.xmark,
                                                          size: 10.5,
                                                          color: Colors.white.withValues(alpha: 0.88),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        if (tab.exited && tab.backend != _TermBackend.simulated)
                                          Positioned(
                                            left: 12,
                                            bottom: 12,
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                GrassBagSpringTap(
                                                  pressedScale: 0.93,
                                                  borderRadius: 999,
                                                  enablePointerGlow: false,
                                                  haptic: true,
                                                  onTap: _restartActiveTab,
                                                  child: CustomPaint(
                                                    foregroundPainter:
                                                        (consoleSolid || consoleHighContrast)
                                                            ? null
                                                            : GrassBagFresnelRimPainter(
                                                                isDark: true,
                                                                isPill: true,
                                                                accent: darkTerm.primaryHi,
                                                                frosted: consoleFrosted,
                                                                paintTopSheen: false,
                                                                strokeWidth: 0.55,
                                                              ),
                                                    child: Container(
                                                      height: 34,
                                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                                      decoration: ShapeDecoration(
                                                        color: consoleSolid
                                                            ? Color.lerp(
                                                                darkTerm.codeBar,
                                                                Colors.white,
                                                                0.10,
                                                              )!
                                                            : Color.lerp(
                                                                darkTerm.codeBar,
                                                                Colors.white,
                                                                0.10,
                                                              )!.withValues(
                                                                alpha: consoleFrosted ? 0.86 : 0.74,
                                                              ),
                                                        shape: StadiumBorder(
                                                          side: consoleHighContrast
                                                              ? BorderSide(
                                                                  color: darkTerm.primaryHi
                                                                      .withValues(alpha: 0.78),
                                                                  width: 1.0,
                                                                )
                                                              : (consoleSolid
                                                                  ? BorderSide(
                                                                      color: darkTerm.primaryHi
                                                                          .withValues(alpha: 0.42),
                                                                      width: 0.55,
                                                                    )
                                                                  : BorderSide.none),
                                                        ),
                                                      ),
                                                      child: Row(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            CupertinoIcons.refresh,
                                                            size: 12.5,
                                                            color: darkTerm.primaryHi,
                                                          ),
                                                          const SizedBox(width: 5),
                                                          Text(
                                                            '重启终端',
                                                            style: TextStyle(
                                                              fontSize: 11.5,
                                                              fontWeight: FontWeight.w600,
                                                              color: darkTerm.codeFg,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                GrassBagSpringTap(
                                                  pressedScale: 0.93,
                                                  borderRadius: 999,
                                                  enablePointerGlow: false,
                                                  haptic: true,
                                                  onTap: _quoteTerminalToChat,
                                                  child: CustomPaint(
                                                    foregroundPainter:
                                                        (consoleSolid || consoleHighContrast)
                                                            ? null
                                                            : GrassBagFresnelRimPainter(
                                                                isDark: true,
                                                                isPill: true,
                                                                accent: darkTerm.primaryHi,
                                                                tinted: true,
                                                                frosted: consoleFrosted,
                                                                paintTopSheen: false,
                                                                strokeWidth: 0.55,
                                                              ),
                                                    child: Container(
                                                      height: 34,
                                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                                      decoration: ShapeDecoration(
                                                        color: consoleSolid
                                                            ? Color.lerp(
                                                                darkTerm.codeBar,
                                                                darkTerm.primary,
                                                                0.42,
                                                              )!
                                                            : Color.lerp(
                                                                darkTerm.codeBar,
                                                                darkTerm.primaryHi,
                                                                consoleFrosted ? 0.28 : 0.24,
                                                              )!.withValues(
                                                                alpha: consoleFrosted ? 0.88 : 0.76,
                                                              ),
                                                        shape: StadiumBorder(
                                                          side: consoleHighContrast
                                                              ? BorderSide(
                                                                  color: darkTerm.primaryHi
                                                                      .withValues(alpha: 0.86),
                                                                  width: 1.0,
                                                                )
                                                              : (consoleSolid
                                                                  ? BorderSide(
                                                                      color: darkTerm.primaryHi
                                                                          .withValues(alpha: 0.50),
                                                                      width: 0.55,
                                                                    )
                                                                  : BorderSide.none),
                                                        ),
                                                      ),
                                                      child: Row(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            CupertinoIcons.quote_bubble,
                                                            size: 12.5,
                                                            color: darkTerm.primaryHi,
                                                          ),
                                                          const SizedBox(width: 5),
                                                          Text(
                                                            '发给助手分析',
                                                            style: TextStyle(
                                                              fontSize: 11.5,
                                                              fontWeight: FontWeight.w600,
                                                              color: Colors.white.withValues(alpha: 0.94),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        Positioned(
                                          right: 12,
                                          bottom: 12,
                                          child: ListenableBuilder(
                                            listenable: tab.scrollController,
                                            builder: (ctx, __) {
                                              final sc = tab.scrollController;
                                              final scrolledUp = sc.hasClients &&
                                                  sc.positions.length == 1 &&
                                                  sc.position.hasContentDimensions &&
                                                  sc.position.hasPixels &&
                                                  (sc.position.maxScrollExtent - sc.offset) > 80.0;
                                              final dur = GrassBagMotion.duration(
                                                ctx,
                                                const Duration(milliseconds: 190),
                                              );
                                              return AnimatedSwitcher(
                                                duration: dur,
                                                reverseDuration: GrassBagMotion.duration(
                                                  ctx,
                                                  const Duration(milliseconds: 140),
                                                ),
                                                switchInCurve: Curves.easeOutCubic,
                                                switchOutCurve: Curves.easeInCubic,
                                                layoutBuilder: (currentChild, previousChildren) => Stack(
                                                  alignment: Alignment.bottomRight,
                                                  children: [
                                                    ...previousChildren,
                                                    if (currentChild != null) currentChild,
                                                  ],
                                                ),
                                                transitionBuilder: (child, anim) => FadeTransition(
                                                  opacity: anim,
                                                  child: ScaleTransition(
                                                    scale: Tween<double>(
                                                      begin: 0.88,
                                                      end: 1.0,
                                                    ).animate(anim),
                                                    alignment: Alignment.bottomRight,
                                                    child: child,
                                                  ),
                                                ),
                                                child: scrolledUp
                                                    ? GrassBagSpringTap(
                                                        key: const ValueKey('term-scroll-bottom'),
                                                        pressedScale: 0.93,
                                                        borderRadius: 999,
                                                        enablePointerGlow: false,
                                                        haptic: true,
                                                        onTap: () => _scrollTabToBottomAndFocus(
                                                          tab,
                                                          focus: false,
                                                        ),
                                                        child: CustomPaint(
                                                          foregroundPainter:
                                                              glassTier == GrassBagGlassTier.solid
                                                                  ? null
                                                                  : GrassBagFresnelRimPainter(
                                                                      isDark: true,
                                                                      borderRadius: 999,
                                                                      accent: darkTerm.primaryHi,
                                                                      frosted: glassTier ==
                                                                          GrassBagGlassTier.frosted,
                                                                      paintTopSheen: false,
                                                                      strokeWidth: 0.55,
                                                                    ),
                                                          child: Container(
                                                            height: 34,
                                                            padding: const EdgeInsets.symmetric(
                                                              horizontal: 12,
                                                            ),
                                                            decoration: ShapeDecoration(
                                                              color: darkTerm.codeBar.withValues(
                                                                alpha: glassTier ==
                                                                        GrassBagGlassTier.solid
                                                                    ? 0.96
                                                                    : (glassTier ==
                                                                            GrassBagGlassTier
                                                                                .frosted
                                                                        ? 0.80
                                                                        : 0.66),
                                                              ),
                                                              shape: StadiumBorder(
                                                                side: glassTier ==
                                                                        GrassBagGlassTier.solid
                                                                    ? BorderSide(
                                                                        color: Colors.white
                                                                            .withValues(
                                                                                alpha: 0.12),
                                                                        width: 0.55,
                                                                      )
                                                                    : BorderSide.none,
                                                              ),
                                                            ),
                                                            child: Row(
                                                              mainAxisSize: MainAxisSize.min,
                                                              children: [
                                                                Icon(
                                                                  CupertinoIcons.arrow_down,
                                                                  size: 12.5,
                                                                  color: darkTerm.primaryHi,
                                                                ),
                                                                const SizedBox(width: 4.5),
                                                                Text(
                                                                  '回到底部',
                                                                  style: TextStyle(
                                                                    fontSize: 11.5,
                                                                    fontWeight: FontWeight.w600,
                                                                    color: darkTerm.codeFg,
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                        ),
                                                      )
                                                    : const SizedBox.shrink(
                                                        key: ValueKey('term-scroll-bottom-empty'),
                                                      ),
                                              );
                                            },
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              if (!GrassBagAppleNativeUi.isMacOs &&
                                  ((!kIsWeb &&
                                          (defaultTargetPlatform == TargetPlatform.android ||
                                              defaultTargetPlatform == TargetPlatform.iOS)) ||
                                      MediaQuery.sizeOf(context).width < 840))
                                ListenableBuilder(
                                  listenable: tab.terminalController,
                                  builder: (dockCtx, __) {
                                    final hasSel = tab.terminalController.selection != null;
                                    final kbOpenNow = _TerminalKeyboardScope.isOpenOf(dockCtx);
                                    final narrowDock = MediaQuery.sizeOf(dockCtx).width < 520;
                                    final useTwoRows = _twoRowExtraKeysOverride ?? (kbOpenNow && narrowDock);
                                    final extraKeys = buildExtraKeys(hasSel);
                                    final row1Keys = buildExtraKeysRow1();
                                    final row2Keys = buildExtraKeysRow2();

                                    final trayReduceTransparency =
                                        GlassAccessibilityData.of(dockCtx)
                                            .reduceTransparency;
                                    final trayHighContrast =
                                        MediaQuery.maybeHighContrastOf(dockCtx) ??
                                            false;
                                    final trayTier = (trayHighContrast ||
                                            trayReduceTransparency)
                                        ? GrassBagGlassTier.solid
                                        : GrassBagGlassConfig.applyThermalRelief(
                                            consoleTier,
                                          );
                                    final traySolid =
                                        trayTier == GrassBagGlassTier.solid;
                                    final trayFrosted = !traySolid &&
                                        trayTier == GrassBagGlassTier.frosted;

                                    Widget buildSingleKeyPill((String, String) k) {
                                      final latch = k.$2 == 'ctrl'
                                          ? _ctrl
                                          : (k.$2 == 'alt' ? _alt : _ModLatch.off);
                                      final isActive = latch != _ModLatch.off || k.$2 == 'copy';
                                      final isLocked = latch == _ModLatch.locked;
                                      final repeatable = k.$2 == 'left' ||
                                          k.$2 == 'up' ||
                                          k.$2 == 'down' ||
                                          k.$2 == 'right' ||
                                          k.$2 == 'tab';
                                      final arrowIcon = switch (k.$2) {
                                        'up' => CupertinoIcons.arrow_up,
                                        'down' => CupertinoIcons.arrow_down,
                                        'left' => CupertinoIcons.arrow_left,
                                        'right' => CupertinoIcons.arrow_right,
                                        _ => null,
                                      };
                                      final isCompactKey = k.$1.length == 1;
                                      final keyFg = (isActive || trayHighContrast)
                                          ? Colors.white
                                          : Colors.white.withValues(alpha: 0.92);
                                      final pill = _TerminalGlassKeycap(
                                        darkTerm: darkTerm,
                                        tier: trayTier,
                                        active: isActive,
                                        locked: isLocked,
                                        minWidth: isCompactKey ? 34.0 : 40.0,
                                        horizontalPadding: isCompactKey ? 8.0 : 10.5,
                                        child: arrowIcon != null
                                            ? Semantics(
                                                label: k.$1,
                                                child: Icon(
                                                  arrowIcon,
                                                  size: 13.5,
                                                  color: keyFg,
                                                ),
                                              )
                                            : Text(
                                                k.$1,
                                                style: TextStyle(
                                                  fontFamily: 'monospace',
                                                  fontSize: 12.0,
                                                  fontWeight: isActive
                                                      ? FontWeight.w700
                                                      : FontWeight.w600,
                                                  letterSpacing: -0.15,
                                                  color: keyFg,
                                                ),
                                              ),
                                      );
                                      if (repeatable) {
                                        return _RepeatableTerminalKey(
                                          onFire: () => _sendExtraKey(k.$2),
                                          child: pill,
                                        );
                                      }
                                      return GrassBagSpringTap(
                                        key: (k.$2 == 'ctrl' || k.$2 == 'alt')
                                            ? ValueKey('term-extra-key-${k.$2}')
                                            : null,
                                        onTap: () => _sendExtraKey(k.$2),
                                        onLongPress: (k.$2 == 'ctrl' || k.$2 == 'alt')
                                            ? () => _toggleModifierLock(k.$2)
                                            : null,
                                        pressedScale: 0.91,
                                        borderRadius: 10.5,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        child: pill,
                                      );
                                    }

                                    return AnimatedContainer(
                                      key: const ValueKey('term-extra-keys-tray'),
                                      duration: GrassBagMotion.duration(
                                        dockCtx,
                                        const Duration(milliseconds: 160),
                                      ),
                                      curve: Curves.easeOutCubic,
                                      height: useTwoRows ? 90 : 52,
                                      decoration: traySolid
                                          ? BoxDecoration(
                                              color: trayHighContrast
                                                  ? Color.lerp(
                                                      darkTerm.codeBar,
                                                      Colors.black,
                                                      0.20,
                                                    )!
                                                  : darkTerm.codeBar,
                                              border: Border(
                                                top: BorderSide(
                                                  color: trayHighContrast
                                                      ? darkTerm.sepStrong
                                                      : Colors.white.withValues(
                                                          alpha: 0.12,
                                                        ),
                                                  width: trayHighContrast
                                                      ? 1.0
                                                      : 0.6,
                                                ),
                                              ),
                                            )
                                          : BoxDecoration(
                                              gradient: LinearGradient(
                                                begin: Alignment.topCenter,
                                                end: Alignment.bottomCenter,
                                                colors: [
                                                  Color.lerp(
                                                    darkTerm.codeBar,
                                                    Colors.white,
                                                    trayFrosted ? 0.04 : 0.055,
                                                  )!
                                                      .withValues(
                                                    alpha: trayFrosted
                                                        ? 0.94
                                                        : 0.88,
                                                  ),
                                                  Color.lerp(
                                                    darkTerm.codeBar,
                                                    Colors.black,
                                                    trayFrosted ? 0.05 : 0.08,
                                                  )!
                                                      .withValues(
                                                    alpha: trayFrosted
                                                        ? 0.97
                                                        : 0.94,
                                                  ),
                                                ],
                                              ),
                                            ),
                                      child: Stack(
                                        children: [
                                          if (!traySolid)
                                            // 0.5px 135°-balanced top specular hairline highlight
                                            Positioned(
                                              left: 0,
                                              right: 0,
                                              top: 0,
                                              height: 0.5,
                                              child: IgnorePointer(
                                                child: DecoratedBox(
                                                  decoration: BoxDecoration(
                                                    gradient: LinearGradient(
                                                      colors: [
                                                        Colors.white.withValues(alpha: 0.06),
                                                        Colors.white.withValues(alpha: 0.22),
                                                        Colors.white.withValues(alpha: 0.14),
                                                        Colors.white.withValues(alpha: 0.05),
                                                      ],
                                                      stops: const [0.0, 0.28, 0.72, 1.0],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: useTwoRows
                                                    ? Column(
                                                        children: [
                                                          Expanded(
                                                            child: _TerminalAlphaFadeStrip(
                                                              maskKey: const ValueKey(
                                                                'term-extra-keys-alpha-mask',
                                                              ),
                                                              controller: _extraKeysScrollCtrl,
                                                              fadeWidth: 24.0,
                                                              child: ListView.separated(
                                                                controller: _extraKeysScrollCtrl,
                                                                scrollDirection: Axis.horizontal,
                                                                physics: const BouncingScrollPhysics(),
                                                                padding: const EdgeInsets.fromLTRB(
                                                                  10,
                                                                  7,
                                                                  14,
                                                                  3.5,
                                                                ),
                                                                itemCount: row1Keys.length,
                                                                separatorBuilder: (_, __) =>
                                                                    const SizedBox(width: 6),
                                                                itemBuilder: (_, i) =>
                                                                    buildSingleKeyPill(row1Keys[i]),
                                                              ),
                                                            ),
                                                          ),
                                                          Expanded(
                                                            child: _TerminalAlphaFadeStrip(
                                                              controller: _extraKeysRow2ScrollCtrl,
                                                              fadeWidth: 24.0,
                                                              child: ListView.separated(
                                                                controller: _extraKeysRow2ScrollCtrl,
                                                                scrollDirection: Axis.horizontal,
                                                                physics: const BouncingScrollPhysics(),
                                                                padding: const EdgeInsets.fromLTRB(
                                                                  10,
                                                                  3.5,
                                                                  14,
                                                                  7,
                                                                ),
                                                                itemCount: row2Keys.length,
                                                                separatorBuilder: (_, __) =>
                                                                    const SizedBox(width: 6),
                                                                itemBuilder: (_, i) =>
                                                                    buildSingleKeyPill(row2Keys[i]),
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      )
                                                    : _TerminalAlphaFadeStrip(
                                                        maskKey: const ValueKey(
                                                          'term-extra-keys-alpha-mask',
                                                        ),
                                                        controller: _extraKeysScrollCtrl,
                                                        fadeWidth: 26.0,
                                                        child: ListView.separated(
                                                          controller: _extraKeysScrollCtrl,
                                                          scrollDirection: Axis.horizontal,
                                                          physics: const BouncingScrollPhysics(),
                                                          padding: const EdgeInsets.fromLTRB(
                                                            10,
                                                            7.5,
                                                            20,
                                                            7.5,
                                                          ),
                                                          itemCount: extraKeys.length,
                                                          separatorBuilder: (_, idx) {
                                                            final curAction = extraKeys[idx].$2;
                                                            final nextAction =
                                                                (idx + 1 < extraKeys.length)
                                                                    ? extraKeys[idx + 1].$2
                                                                    : '';
                                                            final isSignalBoundary =
                                                                curAction == 'ctrl_c' ||
                                                                    nextAction == 'ctrl_c' ||
                                                                    curAction == 'ctrl_z' ||
                                                                    nextAction == 'ctrl_d';
                                                            return SizedBox(
                                                              width: isSignalBoundary ? 10 : 6.5,
                                                            );
                                                          },
                                                          itemBuilder: (_, i) =>
                                                              buildSingleKeyPill(extraKeys[i]),
                                                        ),
                                                      ),
                                              ),
                                              if (hasSel) ...[
                                                Padding(
                                                  padding: const EdgeInsets.fromLTRB(4, 7.5, 2, 7.5),
                                                  child: GrassBagSpringTap(
                                                    onTap: () => _sendExtraKey('copy'),
                                                    pressedScale: 0.91,
                                                    borderRadius: 10.5,
                                                    enablePointerGlow: false,
                                                    haptic: true,
                                                    child: _TerminalGlassKeycap(
                                                      darkTerm: darkTerm,
                                                      tier: consoleTier,
                                                      active: true,
                                                      height: 36,
                                                      horizontalPadding: 10.5,
                                                      child: const Text(
                                                        '复制',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight: FontWeight.w600,
                                                          color: Colors.white,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                Padding(
                                                  padding: const EdgeInsets.fromLTRB(2, 7.5, 4, 7.5),
                                                  child: GrassBagSpringTap(
                                                    onTap: _quoteTerminalToChat,
                                                    pressedScale: 0.91,
                                                    borderRadius: 10.5,
                                                    enablePointerGlow: false,
                                                    haptic: true,
                                                    child: _TerminalGlassKeycap(
                                                      darkTerm: darkTerm,
                                                      tier: consoleTier,
                                                      active: true,
                                                      height: 36,
                                                      horizontalPadding: 10.5,
                                                      child: const Text(
                                                        '发给助手',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight: FontWeight.w600,
                                                          color: Colors.white,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                              if (narrowDock)
                                                Padding(
                                                  padding: const EdgeInsets.fromLTRB(2, 7.5, 5, 7.5),
                                                  child: Tooltip(
                                                    message: useTwoRows
                                                        ? '切换单排按键栏'
                                                        : '展开双排完整按键栏',
                                                    child: GrassBagSpringTap(
                                                      key: const ValueKey(
                                                        'term-toggle-two-row-keys',
                                                      ),
                                                      onTap: () => setState(
                                                        () => _twoRowExtraKeysOverride = !useTwoRows,
                                                      ),
                                                      pressedScale: 0.91,
                                                      borderRadius: 10.5,
                                                      enablePointerGlow: false,
                                                      haptic: true,
                                                      child: _TerminalGlassKeycap(
                                                        darkTerm: darkTerm,
                                                        tier: consoleTier,
                                                        active: false,
                                                        width: 32,
                                                        height: useTwoRows ? 74 : 36,
                                                        horizontalPadding: 0,
                                                        child: Icon(
                                                          useTwoRows
                                                              ? CupertinoIcons
                                                                  .rectangle_compress_vertical
                                                              : CupertinoIcons
                                                                  .rectangle_expand_vertical,
                                                          size: 14.5,
                                                          color: useTwoRows
                                                              ? darkTerm.primaryHi
                                                              : Colors.white.withValues(alpha: 0.90),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              if (!kIsWeb &&
                                                  (defaultTargetPlatform ==
                                                          TargetPlatform.android ||
                                                      defaultTargetPlatform ==
                                                          TargetPlatform.iOS)) ...[
                                                Container(
                                                  width: trayHighContrast ? 1.0 : 0.5,
                                                  height: useTwoRows ? 54 : 24,
                                                  color: trayHighContrast
                                                      ? darkTerm.sepStrong
                                                      : Colors.white.withValues(
                                                          alpha: traySolid ? 0.14 : 0.16,
                                                        ),
                                                ),
                                                Padding(
                                                  padding: const EdgeInsets.fromLTRB(6, 7.5, 0, 7.5),
                                                  child: Tooltip(
                                                    message: _imeTextMode
                                                        ? '当前：中文/语音输入 · 点击切回极速直输'
                                                        : '当前：极速直输 · 点击启用中文/语音输入',
                                                    child: GrassBagSpringTap(
                                                      onTap: () => _sendExtraKey('ime_toggle'),
                                                      pressedScale: 0.91,
                                                      borderRadius: 10.5,
                                                      enablePointerGlow: false,
                                                      haptic: false,
                                                      child: _TerminalGlassKeycap(
                                                        darkTerm: darkTerm,
                                                        tier: consoleTier,
                                                        active: _imeTextMode,
                                                        width: 38,
                                                        height: useTwoRows ? 74 : 36,
                                                        horizontalPadding: 0,
                                                        child: Text(
                                                          _imeTextMode ? '中' : 'EN',
                                                          style: TextStyle(
                                                            fontSize: 11.5,
                                                            fontWeight: FontWeight.w700,
                                                            letterSpacing: -0.1,
                                                            color: _imeTextMode
                                                                ? Colors.white
                                                                : Colors.white
                                                                    .withValues(alpha: 0.92),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                Padding(
                                                  padding: const EdgeInsets.fromLTRB(5, 7.5, 8, 7.5),
                                                  child: Builder(
                                                    builder: (kbCtx) {
                                                      final kbOpen =
                                                          _TerminalKeyboardScope.isOpenOf(kbCtx);
                                                      return Tooltip(
                                                        message: kbOpen ? '收起键盘' : '唤起键盘',
                                                        child: GrassBagSpringTap(
                                                          onTap: () {
                                                            if (kbOpen) {
                                                              _sendExtraKey('hide_kb');
                                                            } else {
                                                              _scrollTabToBottomAndFocus(tab);
                                                              final viewState =
                                                                  tab.viewKey.currentState;
                                                              if (viewState != null) {
                                                                viewState.requestKeyboard();
                                                              } else {
                                                                unawaited(
                                                                  SystemChannels.textInput
                                                                      .invokeMethod<void>(
                                                                    'TextInput.show',
                                                                  ),
                                                                );
                                                              }
                                                            }
                                                          },
                                                          pressedScale: 0.91,
                                                          borderRadius: 10.5,
                                                          enablePointerGlow: false,
                                                          haptic: true,
                                                          child: _TerminalGlassKeycap(
                                                            darkTerm: darkTerm,
                                                            tier: consoleTier,
                                                            width: 40,
                                                            height: useTwoRows ? 74 : 36,
                                                            horizontalPadding: 0,
                                                            child: Icon(
                                                              kbOpen
                                                                  ? CupertinoIcons
                                                                      .keyboard_chevron_compact_down
                                                                  : CupertinoIcons.keyboard,
                                                              size: 17,
                                                              color: Colors.white
                                                                  .withValues(alpha: 0.92),
                                                            ),
                                                          ),
                                                        ),
                                                      );
                                                    },
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ],
                                      ),
                                    );
                              },
                            ),
                          ],
                        ),
                      ),
                    );
                      if (consoleSolid || consoleHighContrast) return consoleCard;
                      return CustomPaint(
                        foregroundPainter: GrassBagFresnelRimPainter(
                          isDark: true,
                          borderRadius: 24,
                          frosted: consoleFrosted,
                          paintTopSheen: false,
                          strokeWidth: 0.55,
                        ),
                        child: consoleCard,
                      );
                    }(),
                  ),
                ),
                ],
              ],
            ),
            if (!widget.embedded)
              GrassBagToastOverlay(
                bottomOffset: restingBottomMargin + 56.0,
                includeKeyboardInset: true,
              ),
          ],
        );
    if (widget.embedded) {
      return bodyStack;
    }
    return PopScope(
      canPop: true,
      child: GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          resizeToAvoidBottomInset: false,
          body: bodyStack,
        ),
      ),
    );
  }
}

/// Non-error Liquid Glass empty-state guidance shown on iOS/iPadOS lightweight
/// (`nodemobile-only`) builds where no local iSH shell is bundled.
class _IosLightweightTerminalGuidance extends StatelessWidget {
  const _IosLightweightTerminalGuidance({
    required this.tier,
    required this.hasPairedRemoteHosts,
    required this.bottomPadding,
    required this.onConnectRemote,
    required this.onPairNew,
  });

  final GrassBagGlassTier tier;
  final bool hasPairedRemoteHosts;
  final double bottomPadding;
  final VoidCallback onConnectRemote;
  final VoidCallback onPairNew;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    return LayoutBuilder(
      builder: (context, viewport) {
        final minHeight = math.max(0.0, viewport.maxHeight - bottomPadding - 24.0);
        return SingleChildScrollView(
          physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
          padding: EdgeInsets.fromLTRB(isWide ? 40 : 28, 24, isWide ? 40 : 28, bottomPadding),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 420,
                minHeight: minHeight,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  GrassBagFresnelGlassSurface(
                    borderRadius: 20,
                    innerWell: true,
                    tintColor: t.primary.withValues(alpha: t.isDark ? 0.16 : 0.10),
                    width: 68,
                    height: 68,
                    alignment: Alignment.center,
                    child: Icon(
                      CupertinoIcons.chevron_left_slash_chevron_right,
                      size: 28,
                      color: t.primary,
                    ),
                  ),
                  const SizedBox(height: 18),
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4.5),
                    child: Text(
                      'NodeMobile 24 · 轻量模式',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.1,
                        color: t.primary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '本机未启用交互式终端',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      height: 1.25,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '当前 iOS / iPadOS 为轻量模式（未内置 iSH）。\n如需完整 Linux 终端与命令行工具，\n请连接已配对的 Mac 或 Linux 主机。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.52,
                      color: t.text2,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 280),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        GrassBagPrimaryGlassButton(
                          key: const ValueKey('term-lightweight-connect-remote-btn'),
                          label: hasPairedRemoteHosts ? '切换远程主机' : '连接远程主机',
                          icon: CupertinoIcons.desktopcomputer,
                          tier: tier,
                          onTap: onConnectRemote,
                        ),
                        if (hasPairedRemoteHosts) ...[
                          const SizedBox(height: 10),
                          GrassBagSecondaryGlassButton(
                            key: const ValueKey('term-lightweight-pair-new-btn'),
                            label: '配对新电脑',
                            icon: CupertinoIcons.plus_circle,
                            tier: tier,
                            onTap: onPairNew,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '支持扫码配对或局域网直连 Mac / Linux 主机',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.4,
                      color: t.text3,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Pure-Alpha edge-dissolving wrapper for horizontal terminal keycap rows
/// (`ShaderMask(BlendMode.dstIn)` — zero opaque dark/grey fade cover blocks).
class _TerminalAlphaFadeStrip extends StatefulWidget {
  const _TerminalAlphaFadeStrip({
    required this.controller,
    required this.child,
    this.maskKey,
    this.fadeWidth = 24.0,
  });

  final ScrollController controller;
  final Widget child;
  final Key? maskKey;
  final double fadeWidth;

  @override
  State<_TerminalAlphaFadeStrip> createState() => _TerminalAlphaFadeStripState();
}

class _TerminalAlphaFadeStripState extends State<_TerminalAlphaFadeStrip> {
  bool _fadeLeft = false;
  bool _fadeRight = true;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_sync);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(covariant _TerminalAlphaFadeStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sync);
      widget.controller.addListener(_sync);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    if (!mounted) return;
    if (!widget.controller.hasClients || widget.controller.positions.length != 1) return;
    final pos = widget.controller.position;
    if (!pos.hasContentDimensions || !pos.hasPixels) return;
    final nextLeft = pos.pixels > 1.5;
    final nextRight = pos.maxScrollExtent > 1.5 && pos.pixels < pos.maxScrollExtent - 1.5;
    if (nextLeft != _fadeLeft || nextRight != _fadeRight) {
      setState(() {
        _fadeLeft = nextLeft;
        _fadeRight = nextRight;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _sync();
        return false;
      },
      child: ShaderMask(
        key: widget.maskKey,
        blendMode: BlendMode.dstIn,
        shaderCallback: (Rect bounds) {
          if (bounds.width <= 0 || (!_fadeLeft && !_fadeRight)) {
            return const LinearGradient(
              colors: [Colors.white, Colors.white],
            ).createShader(bounds);
          }
          final edgeFrac = (widget.fadeWidth / bounds.width).clamp(0.02, 0.28);
          final leftStop = _fadeLeft ? edgeFrac : 0.0;
          final rightStop = _fadeRight ? (1.0 - edgeFrac) : 1.0;
          return LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [
              _fadeLeft ? Colors.transparent : Colors.white,
              Colors.white,
              Colors.white,
              _fadeRight ? Colors.transparent : Colors.white,
            ],
            stops: [0.0, leftStop, rightStop, 1.0],
          ).createShader(bounds);
        },
        child: widget.child,
      ),
    );
  }
}

/// Apple iOS/iPadOS virtual keyboard-grade Liquid Glass tactile micro-keycap:
/// 10.5pt superellipse with whisper-fine neutral Fresnel rim (`paintTopSheen: false`),
/// restrained contact shadow, and clear translucent glass fill consistent across
/// solid / frosted / liquid tiers.
class _TerminalGlassKeycap extends StatelessWidget {
  const _TerminalGlassKeycap({
    required this.darkTerm,
    required this.tier,
    required this.child,
    this.active = false,
    this.locked = false,
    this.width,
    this.height,
    this.minWidth = 34.0,
    this.horizontalPadding = 9.0,
  });

  final GrassBagTokens darkTerm;
  final GrassBagGlassTier tier;
  final Widget child;
  final bool active;
  final bool locked;
  final double? width;
  final double? height;
  final double minWidth;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final effectiveTier = (highContrast || reduceTransparency)
        ? GrassBagGlassTier.solid
        : GrassBagGlassConfig.applyThermalRelief(tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final isFrosted = !isSolid && effectiveTier == GrassBagGlassTier.frosted;
    final darkAccent = darkTerm.primaryHi;
    final darkPrimary = darkTerm.primary;

    final Color fillColor;
    if (highContrast) {
      if (locked) {
        fillColor = Color.lerp(darkTerm.codeBar, darkPrimary, 0.50)!;
      } else if (active) {
        fillColor = Color.lerp(darkTerm.codeBar, darkPrimary, 0.34)!;
      } else {
        fillColor = Color.lerp(darkTerm.codeBar, Colors.white, 0.14)!;
      }
    } else if (isSolid) {
      if (locked) {
        fillColor = Color.lerp(darkTerm.codeBar, darkPrimary, 0.56)!;
      } else if (active) {
        fillColor = Color.lerp(darkTerm.codeBar, darkAccent, 0.28)!;
      } else {
        fillColor = Color.lerp(darkTerm.codeBar, Colors.white, 0.11)!;
      }
    } else if (locked) {
      final base = Color.lerp(darkPrimary, darkAccent, 0.30)!;
      fillColor = base.withValues(
        alpha: isFrosted ? 0.78 : 0.66,
      );
    } else if (active) {
      fillColor = darkPrimary.withValues(alpha: isFrosted ? 0.34 : 0.26);
    } else {
      fillColor = Colors.white.withValues(
        alpha: isFrosted ? 0.11 : 0.085,
      );
    }

    final BorderSide side;
    if (highContrast) {
      side = BorderSide(
        color: (locked || active) ? darkPrimary : darkTerm.sepStrong,
        width: 1.0,
      );
    } else if (isSolid) {
      side = BorderSide(
        color: locked
            ? darkAccent.withValues(alpha: 0.76)
            : (active
                ? darkAccent.withValues(alpha: 0.42)
                : Colors.white.withValues(alpha: 0.12)),
        width: locked ? 0.75 : 0.55,
      );
    } else {
      side = BorderSide.none;
    }

    final keySurface = Container(
      width: width,
      height: height,
      constraints: width == null ? BoxConstraints(minWidth: minWidth) : null,
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: fillColor,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(10.5),
          side: side,
        ),
      ),
      child: child,
    );

    if (isSolid || highContrast) return keySurface;
    return CustomPaint(
      foregroundPainter: GrassBagFresnelRimPainter(
        isDark: true,
        borderRadius: 10.5,
        accent: (active || locked) ? darkAccent : null,
        tinted: active || locked,
        innerWell: false,
        frosted: isFrosted,
        paintTopSheen: false,
        strokeWidth: locked ? 0.65 : (active ? 0.58 : 0.50),
      ),
      child: keySurface,
    );
  }
}

class _LocalTermTab {
  _LocalTermTab({
    required this.id,
    required this.hostId,
    required this.title,
    required this.cwd,
    required this.terminal,
    required this.backend,
    this.ownerClient,
    this.requestedShell,
    this.isTemporaryScope = false,
    this.temporaryRenderGen = 0,
  });

  final String id;
  final String hostId;
  String title;
  String cwd;
  final Terminal terminal;
  final String? requestedShell;
  final bool isTemporaryScope;
  final int temporaryRenderGen;
  String? ownedEphemeralSessionId;
  String? ownedEphemeralLease;
  final StringBuffer lineBuffer = StringBuffer();
  _TerminalPageState? attachedState;
  GlobalKey<TerminalViewState> viewKey = GlobalKey<TerminalViewState>();
  TerminalController terminalController = TerminalController();
  ScrollController scrollController = ScrollController();
  FocusNode focusNode = FocusNode();
  _TermBackend backend;
  GbridgeClient? ownerClient;
  bool isLocalPty = false;
  bool localModeLocked = false;
  bool closed = false;
  bool exited = false;
  bool disconnected = false;
  bool attaching = false;
  int lastCols = 80;
  int lastRows = 24;
  int sentCols = -1;
  int sentRows = -1;
  Timer? resizeDebounce;
  Timer? streamRetryTimer;
  int streamRetryCount = 0;
  bool streamReconnecting = false;
  String? remoteTermId;
  String? remoteSessionId;
  String? wsChannel;

  bool _disposed = false;
  bool _viewDetached = false;

  void attachToPage(_TerminalPageState state) {
    attachedState = state;
    if (_viewDetached && !_disposed) {
      viewKey = GlobalKey<TerminalViewState>();
      terminalController = TerminalController();
      scrollController = ScrollController();
      focusNode = FocusNode();
      _viewDetached = false;
    }
  }

  void detachFromPage() {
    attachedState = null;
    resizeDebounce?.cancel();
    resizeDebounce = null;
    streamRetryTimer?.cancel();
    streamRetryTimer = null;
    streamReconnecting = false;
    if (_disposed || _viewDetached) return;
    _viewDetached = true;
    final oldTermCtrl = terminalController;
    final oldScrollCtrl = scrollController;
    final oldFocus = focusNode;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      oldTermCtrl.dispose();
      oldScrollCtrl.dispose();
      oldFocus.dispose();
    });
  }

  void disposeResources() {
    if (_disposed) return;
    _disposed = true;
    attachedState = null;
    resizeDebounce?.cancel();
    resizeDebounce = null;
    streamRetryTimer?.cancel();
    streamRetryTimer = null;
    if (!_viewDetached) {
      terminalController.dispose();
      scrollController.dispose();
      focusNode.dispose();
    }
  }
}

/// Repeatable soft-key button for arrow/Tab keys: fires immediately on tap and auto-repeats
/// at 65ms intervals after a 350ms hold, cancelling cleanly on lift, drag-away, or dispose.
class _RepeatableTerminalKey extends StatefulWidget {
  const _RepeatableTerminalKey({
    required this.onFire,
    required this.child,
  });

  final VoidCallback onFire;
  final Widget child;

  @override
  State<_RepeatableTerminalKey> createState() => _RepeatableTerminalKeyState();
}

class _RepeatableTerminalKeyState extends State<_RepeatableTerminalKey> {
  Timer? _holdTimer;
  Timer? _repeatTimer;
  bool _pressed = false;
  bool _repeated = false;

  void _cancelTimers() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  @override
  void dispose() {
    _cancelTimers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) {
        _repeated = false;
        if (!_pressed) setState(() => _pressed = true);
        _cancelTimers();
        _holdTimer = Timer(const Duration(milliseconds: 350), () {
          if (!mounted) return;
          _repeated = true;
          HapticFeedback.selectionClick();
          widget.onFire();
          _repeatTimer = Timer.periodic(const Duration(milliseconds: 65), (_) {
            if (!mounted) {
              _cancelTimers();
              return;
            }
            widget.onFire();
          });
        });
      },
      onTapUp: (_) {
        _cancelTimers();
        if (_pressed) setState(() => _pressed = false);
        if (!_repeated) {
          HapticFeedback.selectionClick();
          widget.onFire();
        }
      },
      onTapCancel: () {
        _cancelTimers();
        if (_pressed) setState(() => _pressed = false);
      },
      child: AnimatedScale(
        scale: (_pressed && !GrassBagMotion.reduceMotion(context)) ? 0.90 : 1.0,
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 90)),
        curve: Curves.easeOutCubic,
        child: widget.child,
      ),
    );
  }
}

/// Isolates `MediaQuery.viewInsetsOf` and settles the bottom padding 70ms after IME flight
/// so `xterm`'s `TerminalView` runs `terminal.resize()` ONCE instead of 30x per keyboard open,
/// while preserving all ambient MediaQuery accessibility & gesture settings!
class _TerminalKeyboardScope extends InheritedWidget {
  const _TerminalKeyboardScope({
    required this.kbOpen,
    required super.child,
  });

  final bool kbOpen;

  static bool isOpenOf(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<_TerminalKeyboardScope>()
            ?.kbOpen ??
        false;
  }

  @override
  bool updateShouldNotify(_TerminalKeyboardScope oldWidget) =>
      oldWidget.kbOpen != kbOpen;
}

class _TerminalKeyboardMargin extends StatelessWidget {
  const _TerminalKeyboardMargin({
    required this.restingBottomMargin,
    required this.child,
  });

  final double restingBottomMargin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Track live IME inset smoothly without freezing 320ms behind the keyboard;
    // propagate `kbOpen` BEFORE `removeViewInsets(removeBottom: true)` so the pinned
    // keyboard toggle button always knows when the IME is open!
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = math.max(restingBottomMargin, kbInset + 6.0);
    return _TerminalKeyboardScope(
      kbOpen: kbInset > 40.0,
      child: MediaQuery.removeViewInsets(
        context: context,
        removeBottom: true,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 0, 12, bottom),
          child: child,
        ),
      ),
    );
  }
}

class _RenameTerminalTabSheetBody extends StatefulWidget {
  const _RenameTerminalTabSheetBody({
    required this.initialTitle,
    required this.tier,
    required this.onSave,
    required this.onCancel,
  });

  final String initialTitle;
  final GrassBagGlassTier tier;
  final ValueChanged<String> onSave;
  final VoidCallback onCancel;

  @override
  State<_RenameTerminalTabSheetBody> createState() => _RenameTerminalTabSheetBodyState();
}

class _RenameTerminalTabSheetBodyState extends State<_RenameTerminalTabSheetBody> {
  late final TextEditingController _nameCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _nameCtrl,
          autofocus: true,
          placeholder: '输入标签名称…',
          insideGlass: true,
          textInputAction: TextInputAction.done,
          onSubmitted: (v) => widget.onSave(v.trim()),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: widget.tier,
                insideGlass: true,
                onTap: widget.onCancel,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: '保存',
                tier: widget.tier,
                insideGlass: true,
                onTap: () => widget.onSave(_nameCtrl.text.trim()),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
