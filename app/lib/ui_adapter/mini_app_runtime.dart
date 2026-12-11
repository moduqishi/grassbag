import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import '../state/app_state.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import 'flutter_impeller_backend.dart';
import 'ui_adapter_renderer.dart';
import 'ui_expression.dart';
import 'ui_protocol.dart';
import 'ui_viewport.dart';

/// Deep-clones JSON-safe structures so Mini-App state mutations never mutate package templates.
Object? _deepCloneJson(Object? value) {
  if (value is Map) {
    return <String, dynamic>{
      for (final e in value.entries) e.key.toString(): _deepCloneJson(e.value),
    };
  }
  if (value is List) {
    return [for (final item in value) _deepCloneJson(item)];
  }
  return value;
}

/// Reactive state container, page navigator, and action executor for a running GrassBag Mini-App.
///
/// Completely UI-backend agnostic: drives `FlutterImpellerUiBackend` today and any future
/// native SwiftUI/AppKit/UIKit backend tomorrow through the exact same `GbUiProtocol v1` contract.
class GbMiniAppController extends ChangeNotifier {
  GbMiniAppController({
    required GbMiniAppPackage package,
    this.persistState = true,
  })  : _package = package,
        _state = _cloneState(package.initialState),
        _pageStack = <String>[package.initialPage];

  final bool persistState;
  GbMiniAppPackage _package;
  Map<String, dynamic> _state;
  List<String> _pageStack;
  bool _hydrated = false;
  bool _disposed = false;
  Timer? _persistTimer;

  static Map<String, dynamic> _cloneState(Map<String, dynamic> src) {
    final cloned = _deepCloneJson(src);
    return cloned is Map<String, dynamic> ? cloned : <String, dynamic>{};
  }

  GbMiniAppPackage get package => _package;
  Map<String, dynamic> get state => Map<String, dynamic>.unmodifiable(_state);
  List<String> get pageStack => List<String>.unmodifiable(_pageStack);
  String get currentPageId => _pageStack.isNotEmpty ? _pageStack.last : _package.initialPage;
  bool get canPopPage => _pageStack.length > 1;
  bool get hydrated => _hydrated;

  GbMiniAppPageSpec? get currentPage => _package.pageById(currentPageId);

  /// Hydrates saved local state from [GrassBagStorage] without discarding new schema defaults.
  Future<void> hydrate() async {
    if (!persistState || _hydrated) {
      _hydrated = true;
      return;
    }
    final saved = await GrassBagStorage.instance.loadMiniAppState(_package.id);
    if (_disposed) return;
    if (saved != null && saved.isNotEmpty) {
      final merged = _cloneState(_package.initialState);
      for (final entry in saved.entries) {
        merged[entry.key] = _deepCloneJson(entry.value);
      }
      _state = merged;
    }
    _hydrated = true;
    notifyListeners();
  }

  /// Hot-reloads the controller with an updated package schema (used by the Live Studio Editor!).
  void updatePackage(GbMiniAppPackage next, {bool resetStateIfMissing = false}) {
    final sameId = next.id == _package.id;
    _package = next;
    if (!sameId || resetStateIfMissing) {
      _state = _cloneState(next.initialState);
      _pageStack = <String>[next.initialPage];
    } else {
      for (final entry in next.initialState.entries) {
        _state.putIfAbsent(entry.key, () => _deepCloneJson(entry.value));
      }
      if (!_package.pages.containsKey(currentPageId)) {
        _pageStack = <String>[next.initialPage];
      }
    }
    notifyListeners();
  }

  GbExpressionContext buildContext({Map<String, dynamic> host = const <String, dynamic>{}}) {
    return GbExpressionContext(state: _state, host: host);
  }

  void _schedulePersist() {
    if (!persistState || _disposed) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 180), () {
      if (_disposed) return;
      unawaited(GrassBagStorage.instance.saveMiniAppState(_package.id, _cloneState(_state)));
    });
  }

  void setStateValue(String key, Object? value) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return;
    final parts = trimmed.split('.');
    if (parts.length == 1) {
      _state[trimmed] = _deepCloneJson(value);
    } else {
      Map<String, dynamic> cursor = _state;
      for (var i = 0; i < parts.length - 1; i++) {
        final seg = parts[i];
        final existing = cursor[seg];
        if (existing is Map<String, dynamic>) {
          cursor = existing;
        } else if (existing is Map) {
          final copy = Map<String, dynamic>.from(existing);
          cursor[seg] = copy;
          cursor = copy;
        } else {
          final created = <String, dynamic>{};
          cursor[seg] = created;
          cursor = created;
        }
      }
      cursor[parts.last] = _deepCloneJson(value);
    }
    _schedulePersist();
    notifyListeners();
  }

  Object? readStateValue(String key) {
    final parts = key.trim().split('.');
    Object? cur = _state;
    for (final seg in parts) {
      if (cur is Map && cur.containsKey(seg)) {
        cur = cur[seg];
      } else {
        return null;
      }
    }
    return cur;
  }

  void toggleState(String key) {
    final cur = GbExpressionContext.isTruthy(readStateValue(key));
    setStateValue(key, !cur);
  }

  void increment(String key, {num by = 1, num? min, num? max}) {
    final raw = readStateValue(key);
    final current = raw is num ? raw : (num.tryParse(raw?.toString() ?? '') ?? 0);
    num next = current + by;
    if (min != null && next < min) next = min;
    if (max != null && next > max) next = max;
    if (next is double && next == next.roundToDouble() && by is int && current is int) {
      next = next.toInt();
    }
    setStateValue(key, next);
  }

  bool appendItem(
    String listKey,
    Object? item, {
    String? clearKey,
    bool rejectEmptyString = true,
  }) {
    if (item == null) return false;
    if (rejectEmptyString && item is String && item.trim().isEmpty) return false;
    if (rejectEmptyString && item is Map) {
      final title = item['title'] ?? item['label'] ?? item['text'];
      if (title is String && title.trim().isEmpty) return false;
    }
    final rawList = readStateValue(listKey);
    final nextList = rawList is List ? List<dynamic>.from(rawList) : <dynamic>[];
    nextList.add(_deepCloneJson(item));
    _state[listKey] = nextList;
    if (clearKey != null && clearKey.trim().isNotEmpty) {
      _state[clearKey.trim()] = '';
    }
    _schedulePersist();
    notifyListeners();
    return true;
  }

  bool toggleListItemField(String listKey, int index, String field) {
    final rawList = readStateValue(listKey);
    if (rawList is! List || index < 0 || index >= rawList.length) return false;
    final nextList = List<dynamic>.from(rawList);
    final row = nextList[index];
    if (row is! Map) return false;
    final updated = Map<String, dynamic>.from(row);
    updated[field] = !GbExpressionContext.isTruthy(updated[field]);
    nextList[index] = updated;
    _state[listKey] = nextList;
    _schedulePersist();
    notifyListeners();
    return true;
  }

  bool removeItem(String listKey, int index) {
    final rawList = readStateValue(listKey);
    if (rawList is! List || index < 0 || index >= rawList.length) return false;
    final nextList = List<dynamic>.from(rawList)..removeAt(index);
    _state[listKey] = nextList;
    _schedulePersist();
    notifyListeners();
    return true;
  }

  void navigate(String pageId) {
    final id = pageId.trim();
    if (id.isEmpty || !_package.pages.containsKey(id)) return;
    if (_pageStack.isNotEmpty && _pageStack.last == id) return;
    _pageStack = <String>[..._pageStack, id];
    notifyListeners();
  }

  bool popPage() {
    if (_pageStack.length <= 1) return false;
    _pageStack = _pageStack.sublist(0, _pageStack.length - 1);
    notifyListeners();
    return true;
  }

  Future<void> resetState() async {
    _state = _cloneState(_package.initialState);
    _pageStack = <String>[_package.initialPage];
    if (persistState) {
      _persistTimer?.cancel();
      await GrassBagStorage.instance.clearMiniAppState(_package.id);
    }
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Executes any declarative [GbUiAction] in the context of the live Mini-App state & host.
  Future<String?> executeAction(
    GbUiAction action, {
    BuildContext? context,
    Map<String, dynamic> host = const <String, dynamic>{},
    FutureOr<void> Function(String prompt)? onSendPrompt,
    FutureOr<String?> Function(String actionId, Map<String, dynamic>? payload)? onSduiAction,
    VoidCallback? onOpenHostSettings,
    void Function(String msg, ToastTone tone)? onToast,
  }) async {
    final expr = buildContext(host: host);

    if (context != null &&
        ((action.confirmTitle != null && action.confirmTitle!.isNotEmpty) ||
            (action.confirmMessage != null && action.confirmMessage!.isNotEmpty))) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: expr.resolveString(action.confirmTitle, fallback: '确认执行操作'),
        message: expr.resolveString(action.confirmMessage, fallback: '是否继续执行该操作？'),
        confirmLabel: action.destructive ? '确认删除' : '确认',
        isDestructive: action.destructive,
      );
      if (!ok) return null;
    }

    final type = action.type.trim().toLowerCase();
    final target = action.target != null ? expr.resolveString(action.target) : '';
    final payload = action.payload != null
        ? Map<String, dynamic>.from(
            expr.resolve(action.payload, deep: true) as Map,
          )
        : const <String, dynamic>{};

    switch (type) {
      case 'set_state':
        if (target.isNotEmpty) {
          setStateValue(target, expr.resolve(action.value, deep: true));
        }
        return null;

      case 'toggle_state':
        if (target.isNotEmpty) {
          toggleState(target);
        }
        return null;

      case 'increment':
        if (target.isNotEmpty) {
          final byVal = expr.resolveDouble(action.value ?? payload['by'], fallback: 1.0);
          final minVal = payload['min'] is num ? payload['min'] as num : null;
          final maxVal = payload['max'] is num ? payload['max'] as num : null;
          final byNum = byVal == byVal.roundToDouble() ? byVal.toInt() : byVal;
          increment(target, by: byNum, min: minVal, max: maxVal);
        }
        return null;

      case 'append_item':
        if (target.isNotEmpty) {
          final rawItem = expr.resolve(action.value ?? payload['item'], deep: true);
          final clearKey = payload['clearKey']?.toString();
          final added = appendItem(target, rawItem, clearKey: clearKey);
          if (!added) {
            final emptyMsg = payload['emptyMessage']?.toString();
            if (emptyMsg != null && emptyMsg.isNotEmpty) {
              onToast?.call(emptyMsg, ToastTone.info);
            }
          }
        }
        return null;

      case 'toggle_item':
        if (target.isNotEmpty) {
          final idx = expr.resolveInt(action.value ?? payload['index'], fallback: -1);
          final field = payload['field']?.toString().trim().isNotEmpty == true
              ? payload['field'].toString().trim()
              : 'done';
          toggleListItemField(target, idx, field);
        }
        return null;

      case 'remove_item':
        if (target.isNotEmpty) {
          final idx = expr.resolveInt(action.value ?? payload['index'], fallback: -1);
          removeItem(target, idx);
        }
        return null;

      case 'reset_state':
        await resetState();
        onToast?.call('已恢复初始状态', ToastTone.info);
        return null;

      case 'navigate':
        if (target.isNotEmpty) {
          navigate(target);
        }
        return null;

      case 'pop':
        popPage();
        return null;

      case 'toast':
        final msg = expr.resolveString(action.value ?? payload['message'] ?? target);
        if (msg.isNotEmpty) {
          final toneStr = payload['tone']?.toString().toLowerCase() ?? 'info';
          final tone = switch (toneStr) {
            'ok' || 'good' || 'success' => ToastTone.ok,
            'error' || 'err' || 'danger' => ToastTone.error,
            _ => ToastTone.info,
          };
          onToast?.call(msg, tone);
        }
        return null;

      case 'copy':
        final text = expr.resolveString(action.value ?? payload['text'] ?? target);
        if (text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
          onToast?.call(
            payload['toast']?.toString() ?? '已复制到剪贴板',
            ToastTone.ok,
          );
        }
        return null;

      case 'open_url':
        final url = expr.resolveString(action.value ?? payload['url'] ?? target).trim();
        if (url.startsWith('http://') || url.startsWith('https://')) {
          await GrassBagNativeBridge.instance.openExternalUrl(url);
        } else if (url.isNotEmpty) {
          onToast?.call('仅允许打开 http(s) 安全链接', ToastTone.error);
        }
        return null;

      case 'dsh_prompt':
        final prompt = expr.resolveString(action.value ?? payload['prompt'] ?? target).trim();
        if (prompt.isEmpty) {
          onToast?.call('请输入要发送的内容', ToastTone.info);
          return null;
        }
        if (onSendPrompt != null) {
          await onSendPrompt(prompt);
        } else {
          await Clipboard.setData(ClipboardData(text: prompt));
          onToast?.call('提示词已复制到剪贴板', ToastTone.ok);
        }
        return null;

      case 'sdui_action':
        if (target.isNotEmpty && onSduiAction != null) {
          return await onSduiAction(target, payload.isEmpty ? null : payload);
        }
        return null;

      case 'open_host_settings':
        onOpenHostSettings?.call();
        return null;

      case 'batch':
        String? lastMsg;
        for (final step in action.steps) {
          final res = await executeAction(
            step,
            context: (context != null && context.mounted) ? context : null,
            host: host,
            onSendPrompt: onSendPrompt,
            onSduiAction: onSduiAction,
            onOpenHostSettings: onOpenHostSettings,
            onToast: onToast,
          );
          if (res != null && res.isNotEmpty) lastMsg = res;
        }
        return lastMsg;

      default:
        return null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _persistTimer?.cancel();
    super.dispose();
  }
}

/// Native Mini-App Runner powered by GrassBag's decoupled UI Adapter Layer.
///
/// Works seamlessly both as a full pushable native screen (`embedded: false`) and as a
/// live hot-reloading preview canvas inside the Mini-App Studio Editor (`embedded: true`).
class GbMiniAppHostRunner extends ConsumerStatefulWidget {
  const GbMiniAppHostRunner({
    super.key,
    required this.package,
    this.controller,
    this.embedded = false,
    this.onEditSchema,
    this.onSendPrompt,
    this.onOpenHostSettings,
  });

  final GbMiniAppPackage package;
  final GbMiniAppController? controller;
  final bool embedded;
  final VoidCallback? onEditSchema;
  final FutureOr<void> Function(String prompt)? onSendPrompt;
  final VoidCallback? onOpenHostSettings;

  @override
  ConsumerState<GbMiniAppHostRunner> createState() => _GbMiniAppHostRunnerState();
}

class _GbMiniAppHostRunnerState extends ConsumerState<GbMiniAppHostRunner> {
  GbMiniAppController? _ownedController;

  GbMiniAppController get _ctrl => widget.controller ?? _ownedController!;

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) {
      _ownedController = GbMiniAppController(
        package: widget.package,
        persistState: !widget.embedded,
      );
      unawaited(_ownedController!.hydrate());
    }
  }

  @override
  void didUpdateWidget(covariant GbMiniAppHostRunner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller == null && _ownedController != null) {
      if (oldWidget.package.id != widget.package.id ||
          jsonEncode(oldWidget.package.toJson()) != jsonEncode(widget.package.toJson())) {
        _ownedController!.updatePackage(
          widget.package,
          resetStateIfMissing: oldWidget.package.id != widget.package.id,
        );
      }
    }
  }

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  Map<String, dynamic> _buildHostContext(GrassBagAppState state) {
    final host = state.activeHost;
    final connected = state.connectionPhase == ConnectionPhase.connected;
    final modelLabel = state.activeModelId.trim().isNotEmpty
        ? state.activeModelId.trim()
        : (state.activeModelProvider.trim().isNotEmpty
            ? state.activeModelProvider.trim()
            : '默认模型');
    final ws = state.activeWorkspaceDisplayName.isNotEmpty
        ? state.activeWorkspaceDisplayName
        : (state.activeWorkspace.isNotEmpty ? state.activeWorkspace : '默认工作区');
    return <String, dynamic>{
      'id': host.id,
      'name': host.name,
      'address': host.address,
      'isLocal': host.isLocal,
      'connected': connected,
      'status': connected
          ? '已连接'
          : (host.needsAuth ? '待授权' : '离线'),
      'model': modelLabel,
      'provider': state.activeModelProvider,
      'workspace': ws,
      'platform': GrassBagAppleNativeUi.isMacOs
          ? 'macOS'
          : (GrassBagAppleNativeUi.isIosOrIpad ? 'iOS / iPadOS' : 'Android / Web'),
      'sessionCount': state.sessions.length,
      'pendingApprovals': state.pendingInteractions.length,
      'bridgeMode': host.bridged ? 'gbridge' : (host.directMode ? 'direct' : 'offline'),
    };
  }

  Future<String?> _handleAction(
    GbUiAction action,
    Map<String, dynamic> hostMap,
  ) async {
    final appCtrl = ref.read(appProvider.notifier);
    return _ctrl.executeAction(
      action,
      context: context,
      host: hostMap,
      onToast: (msg, tone) => appCtrl.showToast(msg, tone: tone),
      onOpenHostSettings: widget.onOpenHostSettings ??
          () => appCtrl.showToast('请前往「设置 → 本机与远程主机」管理连接', tone: ToastTone.info),
      onSendPrompt: (prompt) async {
        if (widget.onSendPrompt != null) {
          await widget.onSendPrompt!(prompt);
          return;
        }
        final snap = ref.read(appProvider);
        if (snap.connectionPhase != ConnectionPhase.connected) {
          await Clipboard.setData(ClipboardData(text: prompt));
          appCtrl.showToast('当前未连接主机，提示词已复制到剪贴板', tone: ToastTone.info);
          return;
        }
        unawaited(appCtrl.sendPrompt(prompt));
        appCtrl.showToast('已发送至 GrassBag 对话', tone: ToastTone.ok);
        if (!widget.embedded && mounted) {
          Navigator.of(context).popUntil((r) => r.isFirst);
        }
      },
      onSduiAction: (actionId, payload) async {
        return appCtrl.invokeSduiAction(
          'miniapp:${_ctrl.package.id}',
          actionId,
          payload,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = ref.watch(appProvider);
    final t = GrassBagTokens.of(context);
    final hostMap = _buildHostContext(appState);

    return ListenableBuilder(
      listenable: _ctrl,
      builder: (ctx, _) {
        final page = _ctrl.currentPage;
        final expr = _ctrl.buildContext(host: hostMap);
        final pageTitle = page != null
            ? expr.resolveString(page.title, fallback: _ctrl.package.name)
            : _ctrl.package.name;
        final pageSubtitle = page?.subtitle != null && page!.subtitle!.isNotEmpty
            ? expr.resolveString(page.subtitle)
            : (_ctrl.canPopPage ? _ctrl.package.name : _ctrl.package.subtitle);

        final Widget renderedBody = page == null
            ? GrassBagUiAdapter.of(ctx).buildEmptyState(
                ctx,
                title: '页面未定义',
                subtitle: '该小程序未配置有效的页面节点',
                icon: CupertinoIcons.cube_box,
                tier: appState.glassTier,
              )
            : GbUiNodeRenderer(
                node: page.body,
                tier: appState.glassTier,
                exprContext: expr,
                onStateChange: (k, v) => _ctrl.setStateValue(k, v),
                onAction: (action) => _handleAction(action, hostMap),
                onCopied: (label) => ref
                    .read(appProvider.notifier)
                    .showToast('已复制 $label', tone: ToastTone.ok),
              );

        if (widget.embedded) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_ctrl.canPopPage)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      GrassBagSecondaryGlassButton(
                        label: '返回上页',
                        icon: CupertinoIcons.chevron_back,
                        height: 34,
                        tier: appState.glassTier,
                        onTap: _ctrl.popPage,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          pageTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              renderedBody,
            ],
          );
        }

        final metrics = GbViewportMetrics.of(ctx);
        final topPad = metrics.effectiveTopInset;
        final botPad = metrics.bottomSafeInset;
        final isWide = metrics.size.width >= 760.0;

        void handleBack() {
          if (_ctrl.canPopPage) {
            _ctrl.popPage();
          } else {
            Navigator.of(ctx).pop();
          }
        }

        return PopScope(
          canPop: !_ctrl.canPopPage,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _ctrl.canPopPage) {
              _ctrl.popPage();
            }
          },
          child: GrassBagGlassPage(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: GrassBagScrollProgressHost(
                builder: (scrollCtx, scrollProgress) => Stack(
                  children: [
                    Positioned.fill(
                      child: SingleChildScrollView(
                        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        padding: EdgeInsets.fromLTRB(
                          16,
                          topPad + 78,
                          16,
                          44 + botPad,
                        ),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: isWide ? 760.0 : double.infinity,
                            ),
                            child: renderedBody,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: GrassBagUnifiedHeader(
                        title: pageTitle,
                        subtitle: pageSubtitle.isNotEmpty ? pageSubtitle : null,
                        tier: appState.glassTier,
                        scrollProgressListenable: scrollProgress,
                        onBack: handleBack,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.onEditSchema != null) ...[
                              GrassBagGlassCircleButton(
                                icon: CupertinoIcons.pencil,
                                tooltip: '编辑小程序源码',
                                tier: appState.glassTier,
                                useOwnLayer: false,
                                onTap: widget.onEditSchema!,
                              ),
                              const SizedBox(width: 8),
                            ],
                            GrassBagGlassCircleButton(
                              icon: CupertinoIcons.arrow_counterclockwise,
                              tooltip: '重置小程序状态',
                              tier: appState.glassTier,
                              useOwnLayer: false,
                              onTap: () => unawaited(_ctrl.resetState()),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const GrassBagToastOverlay(bottomOffset: 28),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
