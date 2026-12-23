import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter/services.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import '../state/app_state.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/archive_preview_utils.dart';
import '../ui/common/grassbag_sheets.dart';
import 'mini_app_host_policy.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'mini_app_progress.dart';
import 'scripting_package_importer.dart';
import 'scripting_runtime.dart';
import 'scripting_webview_bridge.dart';
import 'ui_protocol.dart';

/// One admission check shared by Scripting, declarative actions and headless
/// skill calls. A local callback, clipboard write or optimistic bubble is
/// not proof that a chat host accepted the message.
class MiniAppChatHandoff {
  bool _pending = false;

  Future<bool> send(
    String text, {
    required GbMiniAppPackage package,
    required GrassBagAppState? source,
    required GrassBagController? controller,
    required bool Function() current,
    required void Function(String, ToastTone) toast,
    BuildContext? context,
    FutureOr<void> Function(String)? onSendPrompt,
    VoidCallback? onAccepted,
  }) async {
    bool active() => current() && (context == null || (context.mounted && ModalRoute.isCurrentOf(context) != false));
    if (_pending || !active()) return false;
    final prompt = text.trim();
    if (prompt.isEmpty) {
      toast('请输入要发送的内容', ToastTone.info);
      return false;
    }
    if (onSendPrompt == null && controller?.isMiniAppChatTarget(source) != true) {
      toast('未发送，请先连接对话主机', ToastTone.warn);
      return false;
    }

    var accepted = false;
    _pending = true;
    try {
      final grants = GbMiniAppPermissionManager.instance;
      const ai = GbMiniAppPermission.ai;
      await grants.ensureLoaded();
      if (!active() || (context != null && !context.mounted)) return false;
      // A background skill must not turn a missing UI into a permission.
      final headless = onSendPrompt == null && context == null;
      final allowed = headless
          ? grants.isEffectiveGranted(package.id, ai)
          : await grants.ensurePermission(package.id, package.name, ai,
              context: (context?.mounted ?? false) ? context : null, reason: '向 GrassBag AI 对话发送消息');
      if (!active()) return false;
      if (!allowed || (onSendPrompt == null && !grants.isEffectiveGranted(package.id, ai)) ||
          grants.grantState(package.id, ai) == GbPermissionGrant.denied) {
        toast('未发送，小程序没有 AI 对话权限', ToastTone.warn);
        return false;
      }
      if (onSendPrompt != null) {
        // Legacy embedders can still consume a prompt, but their void hook
        // cannot confirm delivery.
        await onSendPrompt(prompt);
        return false;
      }
      if (controller == null || source == null || !controller.isMiniAppChatTarget(source)) {
        toast('对话已切换，未发送', ToastTone.warn);
        return false;
      }
      if (controller.isMiniAppCommand(prompt)) {
        toast('小程序只能发送普通消息，请在对话中输入指令', ToastTone.info);
        return false;
      }
      accepted = await controller.sendPrompt(
        prompt, miniAppSource: source, includePendingAttachments: false,
      );
      // The host receipt is authoritative even if the originating route has
      // since closed. Do not pop a successor route or toast on a different chat.
      if (!active() || !controller.isMiniAppChatTarget(source, afterSend: true)) return accepted;
      if (accepted) {
        toast(source.isStreaming ? '对话已接收消息' : '已发送至 GrassBag 对话', ToastTone.ok);
        onAccepted?.call();
      } else {
        toast('未确认发送，请先核对对话，避免重复发送', ToastTone.warn);
      }
      return accepted;
    } catch (_) {
      if (!accepted && active() && (controller == null ||
          controller.isMiniAppChatTarget(source, afterSend: true))) {
        toast('未确认发送，请先核对对话，避免重复发送', ToastTone.warn);
      }
      return accepted;
    } finally {
      _pending = false;
    }
  }
}

/// Host callback bundle supplied by [GbMiniAppHostRunner] (or tests) to power GrassBag's
/// full Scripting API + exclusive GrassBag Superpowers SDK inside any [ScriptingEngine].
class MiniAppHostBridge {
  MiniAppHostBridge({
    required this.package,
    this.contextGetter,
    this.readAppState,
    this.readAppController,
    this.onSendPrompt,
    this.onChatAccepted,
    this.onToast,
    this.onOpenHostSettings,
    this.aiResponder,
    bool persistKv = true,
    this.ownsStorage,
    this.validationOnly = false,
    this.homeShortcut = false,
    this.stillInstalled,
    this.progressPublisher,
    this.trialParameters = const {},
    this.permissionOverrideForTest,
  }) : _persistKv = persistKv, sandbox = MiniAppFileSandbox(package.id);

  /// Optional global hooks wired by `GbMiniAppSkillRegistry` (avoids circular imports).
  static void Function(String appId, String appName, Map<String, dynamic> spec)?
      onRuntimeSkillRegistered;
  static List<Map<String, dynamic>> Function()? onListAllSkills;
  static Future<Map<String, dynamic>> Function(
    String appId,
    String skillId,
    Map<String, dynamic> args,
  )? onCrossAppSkillInvoke;

  final GbMiniAppPackage package;
  final BuildContext? Function()? contextGetter;
  final GrassBagAppState? Function()? readAppState;
  final GrassBagController? Function()? readAppController;
  final FutureOr<void> Function(String prompt)? onSendPrompt;
  final VoidCallback? onChatAccepted;
  final _chatHandoff = MiniAppChatHandoff();
  final void Function(String message, ToastTone tone)? onToast;
  final VoidCallback? onOpenHostSettings;

  /// Optional custom AI completion handler (used by tests or custom host adapters).
  final Future<String> Function(
    String prompt, {
    String? system,
    String? presetId,
    String? providerId,
    String? modelId,
    void Function(String delta, String fullText)? onChunk,
  })? aiResponder;
  final bool _persistKv;
  final bool Function()? ownsStorage;
  bool get persistKv => _persistKv && ownsStorage?.call() != false;
  final bool validationOnly;
  /// Offline, installed-app entry. This deliberately differs from both the
  /// empty trial Storage and the fully connected foreground Studio host.
  final bool homeShortcut;
  final bool Function()? stillInstalled;
  final MiniAppProgressPublisher? progressPublisher;

  /// Preview only. A launch URL cannot impersonate another script or turn
  /// the isolated bridge into the installed app's persistent host.
  final Map<String, String> trialParameters;
  @visibleForTesting
  final Future<bool> Function(GbMiniAppPermission perm, String? reason)?
      permissionOverrideForTest;
  final MiniAppFileSandbox sandbox;

  static const Set<String> _reservedInternalKvKeys = <String>{
    '__gb_db__',
    '__gb_file_bookmarks__',
  };

  static bool _isReservedInternalKvKey(String key) =>
      _reservedInternalKvKeys.contains(key);

  static bool _isReservedInternalDbKey(String name) =>
      name.trim().toLowerCase().startsWith('__sql_');

  static const int maxOpenSqlDatabases = 16;

  final Map<String, dynamic> _kvCache = <String, dynamic>{};
  final Map<String, String> _keychainCache = <String, String>{};
  static final Map<String, dynamic> _sharedKv = <String, dynamic>{};
  final _privateSharedKv = <String, dynamic>{};
  Map<String, dynamic> get _sharedKvCache =>
      validationOnly || homeShortcut || ownsStorage?.call() == false || package.requiresSkillConsent
          ? _privateSharedKv : _sharedKv;
  static const int maxOpenWebSockets = 16;

  static final Map<String, ({MiniAppHostBridge owner, ScriptingCallable handler})>
      _scriptSessionServices =
      <String, ({MiniAppHostBridge owner, ScriptingCallable handler})>{};
  final Set<String> _ownedSessionServices = <String>{};

  @visibleForTesting
  static int get activeScriptSessionServiceCount => _scriptSessionServices.length;

  @visibleForTesting
  static bool hasScriptSessionService(String name) => _scriptSessionServices.containsKey(name);

  static const Duration defaultKeychainHydrateTimeout = Duration(milliseconds: 2000);
  static final Map<String, Future<void>> _keychainWriteQueues = <String, Future<void>>{};

  final Map<String, Map<String, Object?>> _liveActivities = <String, Map<String, Object?>>{};
  final Map<String, ScriptingCallable> _appIntents = <String, ScriptingCallable>{};
  final Map<String, ({Map<String, dynamic> spec, ScriptingCallable handler})> runtimeSkills =
      <String, ({Map<String, dynamic> spec, ScriptingCallable handler})>{};
  final List<MiniAppWebSocketHandle> _openWebSockets = <MiniAppWebSocketHandle>[];
  int _pendingWebSockets = 0;
  static const int maxOpenEventSources = 16;
  final List<MiniAppEventSourceHandle> _openEventSources = <MiniAppEventSourceHandle>[];
  int _pendingEventSources = 0;
  static final Map<String, Map<String, Object?>> _sharedMeshKv =
      <String, Map<String, Object?>>{};
  final Map<String, Map<String, Object?>> _privateMeshKv =
      <String, Map<String, Object?>>{};
  Map<String, Map<String, Object?>> get _meshKvStore =>
      validationOnly || homeShortcut || ownsStorage?.call() == false || package.requiresSkillConsent
          ? _privateMeshKv
          : _sharedMeshKv;
  bool _meshHydrated = false;
  final List<GbScriptingWebViewSession> _webViewSessions = <GbScriptingWebViewSession>[];
  final Map<String, Timer> _scheduledNotifications = <String, Timer>{};
  final Map<String, Map<String, Object?>> _pendingNotifications = <String, Map<String, Object?>>{};
  final Set<String> _dispatchedNotificationIds = <String>{};
  final Set<VoidCallback> _activeEphemeralAiCancels = <VoidCallback>{};
  final Set<String> _openPdfDocIds = <String>{};
  final Map<String, ({Map<String, Object?> spec, ScriptingCallable handler})> _assistantTools =
      <String, ({Map<String, Object?> spec, ScriptingCallable handler})>{};
  final Map<String, _MiniAppSqlEngine> _sqlEngines = <String, _MiniAppSqlEngine>{};
  StreamSubscription<NativeEvent>? _speechEventSub;
  bool _audioRecorderActive = false;
  bool _speechListeningActive = false;
  Uint8List? _pasteboardImageBytes;
  String? _pasteboardHtml;
  String? _pasteboardUrl;
  int _notificationSeq = 0;

  @visibleForTesting
  int get openWebSocketCount => _openWebSockets.length;

  @visibleForTesting
  int get openEventSourceCount => _openEventSources.length;

  @visibleForTesting
  int get openSqlEngineCount => _sqlEngines.length;

  @visibleForTesting
  Future<Map<String, Object?>> Function()? mcpListToolsOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String server,
    String tool,
    Map<String, Object?> args,
  )? mcpCallToolOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String action,
    Map<String, Object?> args,
  )? phoneControlOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String command,
    Map<String, Object?> opts,
  )? hostExecOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(String path)? workspaceReadOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String path,
    String content,
    Map<String, Object?> opts,
  )? workspaceWriteOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String op,
    Map<String, Object?> args,
  )? workspaceGitOverrideForTest;

  @visibleForTesting
  Future<Map<String, Object?>> Function(
    String op,
    Map<String, Object?> payload,
  )? meshTransportOverrideForTest;

  @visibleForTesting
  static void clearSharedMeshKvForTest() {
    _sharedMeshKv.clear();
  }

  @visibleForTesting
  static void clearSharedKvForTest() {
    _sharedKv.clear();
  }

  @visibleForTesting
  int get scheduledNotificationCount => _scheduledNotifications.length;

  @visibleForTesting
  int get activeEphemeralAiQueryCount => _activeEphemeralAiCancels.length;

  @visibleForTesting
  Duration keychainHydrateTimeout = defaultKeychainHydrateTimeout;

  @visibleForTesting
  Duration ephemeralAiPollInterval = const Duration(seconds: 2);

  @visibleForTesting
  Duration ephemeralAiTimeout = const Duration(seconds: 90);

  @visibleForTesting
  Future<String?> Function(String key)? keychainGetOverrideForTest;

  @visibleForTesting
  Future<void> Function(String key, String value)? keychainPutOverrideForTest;

  bool _keychainHydrateFailed = false;
  final Map<String, String> _keychainPendingSets = <String, String>{};
  final Set<String> _keychainPendingRemovals = <String>{};

  @visibleForTesting
  bool get keychainHydrateFailed => _keychainHydrateFailed;

  @visibleForTesting
  Future<void> flushKeychainForTest() =>
      _keychainWriteQueues['gb_miniapp_kc_${package.id}'] ?? Future<void>.value();

  bool _audioPlayedByBridge = false;
  bool _backgroundKeepAlive = false;
  bool _kvHydrated = false;
  Timer? _kvSaveTimer;
  bool _disposed = false;

  Future<String?> _readKeychainSecret(String secretKey) {
    final override = keychainGetOverrideForTest;
    if (override != null) return override(secretKey);
    return GrassBagNativeBridge.instance.getSecret(secretKey);
  }

  Future<void> _writeKeychainSecret(String secretKey, String encoded) {
    final override = keychainPutOverrideForTest;
    if (override != null) return override(secretKey, encoded);
    return GrassBagNativeBridge.instance.putSecret(secretKey, encoded);
  }

  void _enqueueKeychainPersist(Map<String, String> snapshot) {
    if (!persistKv || validationOnly || _disposed) return;
    final secretKey = 'gb_miniapp_kc_${package.id}';
    final prior = _keychainWriteQueues[secretKey];
    Future<void> run() async {
      if (prior != null) {
        try {
          await prior;
        } catch (_) {}
      }
      try {
        Map<String, String> payload = snapshot;
        if (_keychainHydrateFailed) {
          // Hydration previously timed out or failed; retry loading remote Vault before
          // persisting so we never overwrite existing remote secrets with a partial snapshot.
          final rawKc = await _readKeychainSecret(secretKey).timeout(keychainHydrateTimeout);
          final merged = <String, String>{};
          if (rawKc != null && rawKc.isNotEmpty) {
            final decoded = jsonDecode(rawKc);
            if (decoded is Map) {
              for (final e in decoded.entries) {
                merged[e.key.toString()] = e.value?.toString() ?? '';
              }
            }
          }
          for (final removedKey in _keychainPendingRemovals) {
            merged.remove(removedKey);
          }
          merged.addAll(_keychainPendingSets);
          _keychainHydrateFailed = false;
          _keychainPendingSets.clear();
          _keychainPendingRemovals.clear();
          if (!_disposed) {
            _keychainCache
              ..clear()
              ..addAll(merged);
          }
          payload = merged;
        }
        await _writeKeychainSecret(secretKey, jsonEncode(payload));
      } catch (_) {
        // Preserve _keychainHydrateFailed if retry failed; never overwrite remote Vault blindly.
      }
    }

    late final Future<void> tail;
    tail = run().whenComplete(() {
      if (identical(_keychainWriteQueues[secretKey], tail)) {
        _keychainWriteQueues.remove(secretKey);
      }
    });
    _keychainWriteQueues[secretKey] = tail;
    unawaited(tail);
  }

  BuildContext? get _ctx {
    final c = contextGetter?.call();
    return (c != null && c.mounted) ? c : null;
  }

  Future<void> hydrate() async {
    if (_kvHydrated || validationOnly) return;
    _kvHydrated = true;
    await GbMiniAppPermissionManager.instance.ensureLoaded();
    if (_disposed || ownsStorage?.call() == false) return;
    if (homeShortcut) {
      if (persistKv && !_disposed && _isSyncPermitted(GbMiniAppPermission.storage)) {
        final loaded = await GrassBagStorage.instance.loadMiniAppKv(package.id);
        if (!_disposed && stillInstalled?.call() != false) _kvCache.addAll(loaded);
      }
      return;
    }
    // Always sync bundled package sources & binary assets into `Script.directory`
    // so real exported `.scripting` packages accessing `Path.join(Script.directory, ...)` work immediately.
    if (package.files.isNotEmpty) {
      try {
        await sandbox.syncPackageFiles(package.files);
      } catch (_) {
        // Non-fatal in restricted/test environments
      }
    }
    if (!persistKv) return;
    final loaded = await GrassBagStorage.instance.loadMiniAppKv(package.id);
    if (_disposed || !persistKv) return;
    _kvCache
      ..clear()
      ..addAll(loaded);
    // Only incur a native Keychain/Vault IPC round-trip when this script actually uses Keychain.
    final usesKeychain = package.files.values.any((src) => src.contains('Keychain'));
    if (usesKeychain) {
      final secretKey = 'gb_miniapp_kc_${package.id}';
      try {
        final rawKc = await _readKeychainSecret(secretKey).timeout(keychainHydrateTimeout);
        _keychainHydrateFailed = false;
        if (!_disposed && rawKc != null && rawKc.isNotEmpty) {
          final decoded = jsonDecode(rawKc);
          if (decoded is Map) {
            final hydrated = <String, String>{
              for (final e in decoded.entries) e.key.toString(): e.value?.toString() ?? '',
            };
            // Preserve any local writes made before hydrate finished.
            for (final k in _keychainPendingRemovals) {
              hydrated.remove(k);
            }
            hydrated.addAll(_keychainPendingSets);
            _keychainCache
              ..clear()
              ..addAll(hydrated);
          }
        }
      } catch (_) {
        // Hydration timed out or failed: guard against blindly wiping existing remote secrets.
        _keychainHydrateFailed = true;
      }
    }
  }

  void _scheduleKvPersist() {
    if (!persistKv || validationOnly || _disposed) return;
    _kvSaveTimer?.cancel();
    _kvSaveTimer = Timer(const Duration(milliseconds: 120), () {
      if (_disposed || !persistKv || stillInstalled?.call() == false) return;
      unawaited(_saveKv());
    });
  }

  Future<void> clearStorage() async {
    _kvCache.clear();
    _kvSaveTimer?.cancel();
    if (persistKv) {
      await GrassBagStorage.instance.clearMiniAppKv(package.id);
      await progressPublisher?.saved(null);
    }
  }

  /// Flushes any debounced `Storage.set` writes immediately (essential for headless AI Skills!).
  Future<void> flushStorageNow() async {
    _kvSaveTimer?.cancel();
    _kvSaveTimer = null;
    if (!persistKv || validationOnly || _disposed || stillInstalled?.call() == false) return;
    await _saveKv();
  }

  Future<void> _saveKv() async {
    final snapshot = Map<String, dynamic>.from(_kvCache);
    final progress = progressPublisher;
    final next = progress == null ? null : MiniAppProgressCard.parse(snapshot[MiniAppProgressCard.field]);
    final saved = await GrassBagStorage.instance.saveMiniAppKvConfirmed(package.id, snapshot);
    if (saved && progress != null && stillInstalled?.call() == true) {
      await progress.saved(next);
    }
  }

  void dispose() {
    // A fast Back must not cancel the last edit in an installed app. Never
    // write a stale runner's pending snapshot after deletion/replacement.
    if (stillInstalled != null && _kvSaveTimer?.isActive == true) {
      unawaited(flushStorageNow());
    }
    _disposed = true;
    _kvSaveTimer?.cancel();
    for (final cancelAi in List<VoidCallback>.of(_activeEphemeralAiCancels)) {
      try {
        cancelAi();
      } catch (_) {}
    }
    _activeEphemeralAiCancels.clear();
    for (final timer in _scheduledNotifications.values) {
      timer.cancel();
    }
    _scheduledNotifications.clear();
    _pendingNotifications.clear();
    _dispatchedNotificationIds.clear();
    for (final docId in List<String>.of(_openPdfDocIds)) {
      unawaited(GrassBagNativeBridge.instance.closeNativePdf(docId));
    }
    _openPdfDocIds.clear();
    if (_audioRecorderActive) {
      _audioRecorderActive = false;
      unawaited(GrassBagNativeBridge.instance.stopWavRecording());
    }
    if (_speechEventSub != null) {
      unawaited(_speechEventSub!.cancel());
      _speechEventSub = null;
    }
    if (_speechListeningActive) {
      _speechListeningActive = false;
      unawaited(GrassBagNativeBridge.instance.cancelSpeechListening());
    }
    _assistantTools.clear();
    _sqlEngines.clear();
    for (final serviceId in List<String>.of(_ownedSessionServices)) {
      final entry = _scriptSessionServices[serviceId];
      if (entry != null && identical(entry.owner, this)) {
        _scriptSessionServices.remove(serviceId);
      }
    }
    _ownedSessionServices.clear();
    _pendingWebSockets = 0;
    for (final ws in List<MiniAppWebSocketHandle>.of(_openWebSockets)) {
      try {
        ws.close(1001, 'disposed');
      } catch (_) {}
    }
    _openWebSockets.clear();
    _pendingEventSources = 0;
    for (final es in List<MiniAppEventSourceHandle>.of(_openEventSources)) {
      try {
        es.close();
      } catch (_) {}
    }
    _openEventSources.clear();
    for (final session in List<GbScriptingWebViewSession>.of(_webViewSessions)) {
      try {
        session.dispose();
      } catch (_) {}
    }
    _webViewSessions.clear();
    if (_audioPlayedByBridge) {
      _audioPlayedByBridge = false;
      unawaited(GrassBagNativeBridge.instance.stopAudio());
    }
  }

  Future<void> _requirePermission(
    GbMiniAppPermission perm, {
    String? reason,
  }) async {
    final override = permissionOverrideForTest;
    final ok = override != null
        ? await override(perm, reason)
        : await GbMiniAppPermissionManager.instance.ensurePermission(
            package.id,
            package.name,
            perm,
            context: _ctx,
            reason: reason,
          );
    if (!ok) {
      throw StateError('权限被拒绝：${perm.label} (${perm.id})');
    }
  }

  bool _isSyncPermitted(GbMiniAppPermission perm) {
    if (homeShortcut && (_disposed || perm != GbMiniAppPermission.storage ||
        stillInstalled?.call() == false)) {
      return false;
    }
    final mgr = GbMiniAppPermissionManager.instance;
    if (mgr.isEffectiveGranted(package.id, perm)) return true;
    if (perm.autoGrantByDefault &&
        mgr.grantState(package.id, perm) != GbPermissionGrant.denied) {
      return true;
    }
    return false;
  }

  /// Sync sandbox file ops (strictly jailed to this Mini-App's isolated directory) are permitted
  /// unless the user explicitly revoked `files` permission, matching official iOS Scripting startup semantics.
  bool _isSandboxFileSyncPermitted() {
    return GbMiniAppPermissionManager.instance.grantState(
          package.id,
          GbMiniAppPermission.files,
        ) !=
        GbPermissionGrant.denied;
  }

  void _emitToast(String msg, ToastTone tone) {
    if (msg.trim().isEmpty) return;
    if (onToast != null) {
      onToast!(msg, tone);
      return;
    }
    readAppController?.call()?.showToast(msg, tone: tone);
  }

  // Pure formatting, shared with the restricted preview. Encoding the name
  // as one segment avoids treating a literal '%' as an escape sequence.
  String _runUrl(List<Object?> args, {bool single = false}) {
    final name = args.isNotEmpty ? args[0]?.toString() ?? package.name : package.name;
    final params = args.length > 1 && args[1] is Map ? args[1] as Map : null;
    final query = <String,String>{
      if (params != null)
        for (final e in params.entries) e.key.toString(): e.value?.toString() ?? '',
    };
    return Uri(scheme:'scripting',host:single ? 'run_single' : 'run',
        pathSegments:[name],queryParameters:query.isEmpty ? null : query).toString();
  }

  /// Builds the full global + `"scripting"` / `"grassbag"` module host bindings dictionary.
  Map<String, Object?> buildBindings(ScriptingEngine engine) {
    if (homeShortcut) {
      // An allow-list, not a clone of the connected environment with some
      // methods deleted. A shortcut carries no runtime grants or parameters.
      final storage = _buildStorageApi();
      return <String, Object?>{
        'Navigation': _buildNavigationApi(engine),
        'Storage': storage,
        'localStorage': storage,
        'Script': <String, Object?>{
          'name': package.name,
          'id': package.id,
          'env': 'index',
          'queryParameters': const <String, Object?>{},
          'invocation': Map<String, Object?>.unmodifiable({
            'id': MiniAppCrypto.randomUuidV4(),
            'source': 'other',
            'caller': null,
          }),
          'exit': ScriptingHostFunction.sync((args) {
            engine.requestExit(args.firstOrNull);
            return null;
          }),
        },
      };
    }
    if (validationOnly) {
      // Explicit allow-list. No shared Storage, keychain, disk hydration, HTTP,
      // real host or phone, live skill registration, OS prompts or UI callbacks.
      final storage = _buildStorageApi();
      final skills = _buildSkillsSdkApi()..remove('invoke');
      final gb = <String, Object?>{
        'skills': skills,
        'skill': skills,
        'host': <String, Object?>{
          'active': ScriptingHostFunction.sync((_) => {'name': '离线自测', 'status': '离线'}),
        },
      };
      return <String, Object?>{
        'Navigation': _buildNavigationApi(engine),
        'Widget': _buildWidgetApi(engine),
        'Storage': storage,
        'localStorage': storage,
        'Script': <String, Object?>{
          'name': package.name,
          'id': package.id,
          'env': engine.isWidgetMode ? 'widget' : 'index',
          'queryParameters': Map<String,Object?>.of(trialParameters),
          'createRunURLScheme': ScriptingHostFunction.sync(_runUrl),
          'invocation': Map<String,Object?>.unmodifiable({
            'id': MiniAppCrypto.randomUuidV4(),
            'source': 'other',
            'caller': null,
          }),
          'exit': ScriptingHostFunction.sync((_) => null)
        },
        'Device': <String, Object?>{
          'systemName': '自测',
          'colorScheme': 'light',
          'screen': {'width': 390.0, 'height': 844.0}
        },
        'Path': _buildPathApi(),
        'GrassBag': gb,
        'gb': gb,
      };
    }
    engine.configureHostSandbox(
      packageId: package.id,
      sandboxRoot: sandbox.rootPath,
    );
    final storageObj = _buildStorageApi();
    final fileManagerObj = _buildFileManagerApi();
    final fetchFn = _buildFetchApi();
    final pasteboardObj = _buildPasteboardApi();
    final hapticObj = _buildHapticApi();
    final notificationObj = _buildNotificationApi();
    final deviceObj = _buildDeviceApi();
    final dialogObj = _buildDialogApi();
    final pathObj = _buildPathApi();
    final cryptoObj = _buildCryptoApi();
    final dataObj = _buildDataApi();
    final safariObj = _buildSafariApi();
    final shareSheetObj = _buildShareSheetApi();
    final speechObj = _buildSpeechApi();
    final photoObj = _buildPhotoApi();
    final cameraObj = _buildCameraApi();
    final docPickerObj = _buildDocumentPickerApi();
    final keychainObj = _buildKeychainApi();
    final scriptObj = _buildScriptApi(engine);
    final navigationObj = _buildNavigationApi(engine);
    final widgetObj = _buildWidgetApi(engine);
    final networkObj = _buildNetworkApi();
    final zipObj = _buildZipApi();
    final databaseObj = _buildDatabaseApi();
    final liveActivityObj = _buildLiveActivityApi(engine);
    final calendarObj = _buildCalendarApi();
    final reminderObj = _buildReminderApi();
    final audioPlayerObj = _buildAudioPlayerApi();
    final uiImageObj = _buildUiImageApi();
    final webViewControllerObj = _buildWebViewControllerApi(engine);
    final backgroundKeeperObj = _buildBackgroundKeeperApi();
    final appIntentManagerObj = _buildAppIntentManagerApi();
    final quickLookObj = _buildQuickLookApi(engine);
    final contactsObj = _buildContactsApi();
    final locationObj = _buildLocationApi();
    final healthObj = _buildHealthApi();
    final shortcutObj = _buildShortcutApi();
    final controlWidgetObj = _buildControlWidgetApi(engine);
    final customKeyboardObj = _buildCustomKeyboardApi();
    final sshClientObj = _buildSshClientApi();
    final webSocketObj = _buildWebSocketApi(engine);
    final eventSourceObj = _buildEventSourceApi(engine);
    final uuidObj = _buildUuidApi();
    final sharedAudioSessionObj = _buildSharedAudioSessionApi();
    final videoControllerObj = _buildVideoPlaybackControllerApi(engine);
    final dragGestureFn = _buildDragGestureApi();
    final grassbagObj = _buildGrassBagSuperpowersApi(engine);
    final assistantObj = _buildAssistantApi(grassbagObj);
    final archiveObj = _buildArchiveApi(zipObj);
    final jwtObj = _buildJwtApi();
    final l10nObj = _buildL10nApi();
    final dateFormatterObj = _buildDateFormatterApi();
    final dateComponentsObj = _buildDateComponentsApi();
    final qrCodeObj = _buildQrCodeApi();
    final localAuthObj = _buildLocalAuthApi();
    final intentObj = _buildIntentApi();
    final path2dObj = _buildPath2dApi();
    final editorControllerObj = _buildEditorControllerApi(engine);
    final scriptSessionObj = _buildScriptSessionApi();
    final webScraperObj = _buildWebScraperApi();
    final cloudSharedDataObj = _buildCloudSharedDataApi();
    final officialExtras = _buildOfficialScriptingExtendedModules(engine, grassbagObj);
    final domParserObj = _buildDomParserApi();
    final xmlParserObj = _buildXmlParserApi();

    return <String, Object?>{
      // Standard iOS Scripting APIs
      'Storage': storageObj,
      'localStorage': storageObj,
      'FileManager': fileManagerObj,
      'fetch': fetchFn,
      'WebSocket': webSocketObj,
      'EventSource': eventSourceObj,
      'UUID': uuidObj,
      'SharedAudioSession': sharedAudioSessionObj,
      'VideoPlaybackController': videoControllerObj,
      'DragGesture': dragGestureFn,
      'Pasteboard': pasteboardObj,
      'Clipboard': pasteboardObj,
      'HapticFeedback': hapticObj,
      'Notification': notificationObj,
      'Device': deviceObj,
      'Dialog': dialogObj,
      'Path': pathObj,
      'Path2D': path2dObj,
      'Crypto': cryptoObj,
      'crypto': cryptoObj,
      'DOMParser': domParserObj,
      'XMLParser': xmlParserObj,
      'JWT': jwtObj,
      'Data': dataObj,
      'UIImage': uiImageObj,
      'Safari': safariObj,
      'Browser': safariObj,
      'ShareSheet': shareSheetObj,
      'Speech': speechObj,
      'AudioPlayer': audioPlayerObj,
      'Photo': photoObj,
      'Photos': photoObj,
      'Camera': cameraObj,
      'DocumentPicker': docPickerObj,
      'Keychain': keychainObj,
      'Script': scriptObj,
      'AppEvents': <String, Object?>{
        'scenePhase': <String, Object?>{
          'current': 'active',
          'addListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
          'removeListener': ScriptingHostFunction.sync((_) => null),
        },
        'colorScheme': <String, Object?>{
          'addListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
          'removeListener': ScriptingHostFunction.sync((_) => null),
        },
      },
      'ScriptSession': scriptSessionObj,
      'Navigation': navigationObj,
      'Widget': widgetObj,
      'ControlWidget': controlWidgetObj,
      'LiveActivity': liveActivityObj,
      'MapCameraPosition': <String, Object?>{
        'automatic': ScriptingHostFunction.sync(
          (_) => <String, Object?>{'type': 'automatic', 'followsHeading': false},
        ),
        'region': ScriptingHostFunction.sync((a) {
          final reg = a.isNotEmpty && a[0] is Map
              ? Map<String, Object?>.from(a[0] as Map)
              : <String, Object?>{};
          return <String, Object?>{'type': 'region', 'region': reg};
        }),
        'camera': ScriptingHostFunction.sync((a) {
          final cam = a.isNotEmpty && a[0] is Map
              ? Map<String, Object?>.from(a[0] as Map)
              : <String, Object?>{};
          return <String, Object?>{'type': 'camera', 'camera': cam};
        }),
        'userLocation': ScriptingHostFunction.sync((a) {
          final opts = a.isNotEmpty && a[0] is Map
              ? Map<String, Object?>.from(a[0] as Map)
              : <String, Object?>{};
          return <String, Object?>{'type': 'userLocation', ...opts};
        }),
        'item': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'item', 'item': a.firstOrNull}),
        'rect': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'rect', 'rect': a.firstOrNull}),
      },
      'Network': networkObj,
      'Zip': zipObj,
      'Archive': archiveObj,
      'Database': databaseObj,
      'SQLite': databaseObj,
      'Calendar': calendarObj,
      'Reminder': reminderObj,
      'Reminders': reminderObj,
      'Contacts': contactsObj,
      'Location': locationObj,
      'Health': healthObj,
      'Shortcut': shortcutObj,
      'Shortcuts': shortcutObj,
      'QuickLook': quickLookObj,
      'WebViewController': webViewControllerObj,
      'WebScraper': webScraperObj,
      'EditorController': editorControllerObj,
      'BackgroundKeeper': backgroundKeeperObj,
      'AppIntentManager': appIntentManagerObj,
      'Intent': intentObj,
      'CustomKeyboard': customKeyboardObj,
      'SSHClient': sshClientObj,
      'Assistant': assistantObj,
      'L10n': l10nObj,
      'DateFormatter': dateFormatterObj,
      'DateComponents': dateComponentsObj,
      'QRCode': qrCodeObj,
      'LocalAuth': localAuthObj,
      'CloudSharedData': cloudSharedDataObj,
      ...officialExtras,
      // GrassBag Exclusive Superpowers SDK
      'GrassBag': grassbagObj,
      'gb': grassbagObj,
    };
  }

  // ---------------------------------------------------------------------------
  // 1. Storage (Official Scripting sync KV + shared domain + Data support)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildStorageApi() {
    bool isSharedOpt(Object? opt) => opt is Map && opt['shared'] == true;
    Map<String, dynamic> storeFor(bool shared) => shared ? _sharedKvCache : _kvCache;

    void persistDomain(bool shared) {
      if (!shared) {
        _scheduleKvPersist();
      } else if (persistKv && !_disposed && !validationOnly && !homeShortcut && !package.requiresSkillConsent) {
        unawaited(
          GrassBagStorage.instance.saveMiniAppKv(
            '__gb_shared__',
            Map<String, dynamic>.from(_sharedKvCache),
          ),
        );
      }
    }

    Object? getFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty || _isReservedInternalKvKey(key)) return null;
      final shared = args.length > 1 && isSharedOpt(args[1]);
      return _cloneJsonSafe(storeFor(shared)[key]);
    }

    Object? setFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty || _isReservedInternalKvKey(key)) return false;
      final shared = args.length > 2 && isSharedOpt(args[2]);
      if (homeShortcut && shared) return false;
      if (key == MiniAppProgressCard.field && GrassBagNativeBridge.instance.isAndroidNative &&
          persistKv && !validationOnly && (shared || progressPublisher?.inScope() != true)) {
        return false;
      }
      final val = args.length > 1 ? _cloneJsonSafe(args[1]) : null;
      final store = storeFor(shared);
      if (val == null) {
        store.remove(key);
      } else {
        store[key] = val;
      }
      persistDomain(shared);
      return true;
    }

    Object? setDataFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty || _isReservedInternalKvKey(key)) return false;
      final shared = args.length > 2 && isSharedOpt(args[2]);
      if (homeShortcut && shared) return false;
      final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
      storeFor(shared)[key] = <String, Object?>{
        '__gb_stored_data_b64__': base64Encode(bytes),
      };
      persistDomain(shared);
      return true;
    }

    Object? getDataFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty || _isReservedInternalKvKey(key)) return null;
      final shared = args.length > 1 && isSharedOpt(args[1]);
      final raw = storeFor(shared)[key];
      if (raw is Map && raw['__gb_stored_data_b64__'] is String) {
        try {
          return _makeDataObject(
            _safeBase64Decode(
              raw['__gb_stored_data_b64__'] as String,
              maxBytes: _maxCoerceBytesLength,
            ),
          );
        } on RangeError {
          rethrow;
        } catch (_) {
          return null;
        }
      }
      if (raw is String) {
        return _makeDataObject(Uint8List.fromList(utf8.encode(raw)));
      }
      return null;
    }

    Object? removeFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty || _isReservedInternalKvKey(key)) return false;
      final shared = args.length > 1 && isSharedOpt(args[1]);
      if (homeShortcut && shared) return false;
      final removed = storeFor(shared).remove(key) != null;
      persistDomain(shared);
      return removed;
    }

    Object? clearFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final shared = args.isNotEmpty && isSharedOpt(args[0]);
      if (homeShortcut && shared) return false;
      storeFor(shared).removeWhere((k, _) => !_isReservedInternalKvKey(k));
      persistDomain(shared);
      return true;
    }

    return <String, Object?>{
      'get': ScriptingHostFunction.sync(getFn),
      'getItem': ScriptingHostFunction.sync(getFn),
      'set': ScriptingHostFunction.sync(setFn),
      'setItem': ScriptingHostFunction.sync(setFn),
      'setData': ScriptingHostFunction.sync(setDataFn),
      'getData': ScriptingHostFunction.sync(getDataFn),
      'remove': ScriptingHostFunction.sync(removeFn),
      'removeItem': ScriptingHostFunction.sync(removeFn),
      'contains': ScriptingHostFunction.sync((args) {
        final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final shared = args.length > 1 && isSharedOpt(args[1]);
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
        if (key.isEmpty || _isReservedInternalKvKey(key)) return false;
        return storeFor(shared).containsKey(key);
      }),
      'keys': ScriptingHostFunction.sync((args) {
        final shared = args.isNotEmpty && isSharedOpt(args[0]);
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <String>[];
        return storeFor(shared).keys.where((k) => !_isReservedInternalKvKey(k)).toList();
      }),
      'clear': ScriptingHostFunction.sync(clearFn),
    };
  }

  // ---------------------------------------------------------------------------
  // 2. FileManager (Sandboxed per-app real FS on IO + virtual FS on Web)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildFileManagerApi() {
    void requireSyncFilePerm() {
      if (!_isSandboxFileSyncPermitted()) {
        throw StateError('权限被拒绝：${GbMiniAppPermission.files.label} (files)');
      }
    }

    late final Map<String, Object?> fm;
    final listAsync = ScriptingHostFunction.async((args) async {
      requireSyncFilePerm();
      final path = args.isNotEmpty ? args[0]?.toString() ?? '' : sandbox.documentsPath;
      return sandbox.listContents(path);
    });
    final listSync = ScriptingHostFunction.sync((args) {
      requireSyncFilePerm();
      final path = args.isNotEmpty ? args[0]?.toString() ?? '' : sandbox.documentsPath;
      return sandbox.listContentsSync(path);
    });

    String guessMimeType(String path) {
      final lower = path.toLowerCase();
      if (lower.endsWith('.json')) return 'application/json';
      if (lower.endsWith('.txt') || lower.endsWith('.log') || lower.endsWith('.md')) return 'text/plain';
      if (lower.endsWith('.html') || lower.endsWith('.htm')) return 'text/html';
      if (lower.endsWith('.css')) return 'text/css';
      if (lower.endsWith('.js') || lower.endsWith('.ts') || lower.endsWith('.tsx')) return 'text/javascript';
      if (lower.endsWith('.png')) return 'image/png';
      if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
      if (lower.endsWith('.gif')) return 'image/gif';
      if (lower.endsWith('.webp')) return 'image/webp';
      if (lower.endsWith('.svg')) return 'image/svg+xml';
      if (lower.endsWith('.pdf')) return 'application/pdf';
      if (lower.endsWith('.zip') || lower.endsWith('.scripting')) return 'application/zip';
      if (lower.endsWith('.sqlite') || lower.endsWith('.db')) return 'application/x-sqlite3';
      return 'application/octet-stream';
    }

    fm = <String, Object?>{
      'documentsDirectory': sandbox.documentsPath,
      'appGroupDocumentsDirectory': sandbox.documentsPath,
      'iCloudDocumentsDirectory': sandbox.documentsPath,
      'isiCloudEnabled': false,
      'isWebDAVAvailable': false,
      'webDAVDocumentsDirectory': sandbox.documentsPath,
      'safariBrowserDirectory': sandbox.documentsPath,
      'safariBrowserStorageDirectory': sandbox.documentsPath,
      'safariBrowserDownloadsDirectory': sandbox.documentsPath,
      'safariBrowserUserscriptsDirectory': sandbox.documentsPath,
      'temporaryDirectory': sandbox.tempPath,
      'scriptsDirectory': sandbox.rootPath,
      'local': ScriptingHostFunction.sync((_) => fm),
      'iCloud': ScriptingHostFunction.sync((_) => fm),
      'isFileStoredIniCloud': ScriptingHostFunction.sync((_) => false),
      'isiCloudFileDownloaded': ScriptingHostFunction.sync((_) => true),
      'downloadFileFromiCloud': ScriptingHostFunction.async((_) async => true),
      'getShareUrlOfiCloudFile': ScriptingHostFunction.sync((_) => ''),
      'mimeType': ScriptingHostFunction.sync((a) => guessMimeType(a.firstOrNull?.toString() ?? '')),
      'destinationOfSymbolicLink': ScriptingHostFunction.sync((a) => a.firstOrNull?.toString() ?? ''),
      'joinPath': ScriptingHostFunction.sync(
        (args) => _joinPaths(args.map((e) => e?.toString() ?? '').toList()),
      ),
      // Async APIs (strictly jailed to this Mini-App's isolated sandbox; honors explicit `denied` without blocking boot modals)
      'exists': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.exists(path);
      }),
      'isFile': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return (await sandbox.exists(path)) && !(await sandbox.isDirectory(path));
      }),
      'isDirectory': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.isDirectory(path);
      }),
      'isLink': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        return false;
      }),
      'isBinaryFile': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = await sandbox.readAsBytes(path);
        return bytes.take(512).any((b) => b == 0);
      }),
      'createLink': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length >= 2) {
          final linkPath = args[0]?.toString() ?? '';
          final targetPath = args[1]?.toString() ?? '';
          if (await sandbox.exists(targetPath)) {
            await sandbox.copyFile(targetPath, linkPath);
          }
        }
        return null;
      }),
      'readAsString': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.readAsString(path);
      }),
      'writeAsString': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        await sandbox.writeAsString(path, content);
        return true;
      }),
      'appendText': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        await sandbox.appendText(path, content);
        return true;
      }),
      'appendData': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final extra = _coerceBytes(args.length > 1 ? args[1] : null);
        final prev = await sandbox.exists(path) ? await sandbox.readAsBytes(path) : Uint8List(0);
        await sandbox.writeAsBytes(path, Uint8List.fromList(<int>[...prev, ...extra]));
        return true;
      }),
      'readAsBytes': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = await sandbox.readAsBytes(path);
        return ScriptingEngine.createJsUint8Array(bytes);
      }),
      'writeAsBytes': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
        await sandbox.writeAsBytes(path, bytes);
        return true;
      }),
      'readAsData': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = await sandbox.readAsBytes(path);
        return _makeDataObject(bytes);
      }),
      'writeAsData': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
        await sandbox.writeAsBytes(path, bytes);
        return true;
      }),
      'listContents': listAsync,
      'readDirectory': listAsync,
      'addFileBookmark': ScriptingHostFunction.sync((args) {
        final path = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (path.isEmpty) return null;
        final name = args.length > 1 && args[1]?.toString().trim().isNotEmpty == true
            ? args[1]!.toString().trim()
            : path.split('/').last;
        final raw = _kvCache['__gb_file_bookmarks__'];
        final next = raw is Map ? Map<String, Object?>.from(raw) : <String, Object?>{};
        next[name] = path;
        _kvCache['__gb_file_bookmarks__'] = next;
        _scheduleKvPersist();
        return name;
      }),
      'bookmarkedPath': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (name.isEmpty) return null;
        final raw = _kvCache['__gb_file_bookmarks__'];
        if (raw is Map && raw[name] is String) return raw[name];
        return null;
      }),
      'bookmarkExists': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final raw = _kvCache['__gb_file_bookmarks__'];
        return name.isNotEmpty && raw is Map && raw[name] is String;
      }),
      'fileBookmarkExists': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final raw = _kvCache['__gb_file_bookmarks__'];
        return name.isNotEmpty && raw is Map && raw[name] is String;
      }),
      'removeFileBookmark': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final raw = _kvCache['__gb_file_bookmarks__'];
        if (name.isNotEmpty && raw is Map) {
          final next = Map<String, Object?>.from(raw)..remove(name);
          _kvCache['__gb_file_bookmarks__'] = next;
          _scheduleKvPersist();
          return true;
        }
        return false;
      }),
      'getAllFileBookmarks': ScriptingHostFunction.sync((_) {
        final raw = _kvCache['__gb_file_bookmarks__'];
        if (raw is Map) {
          return raw.entries
              .map((e) => <String, Object?>{'name': e.key.toString(), 'path': e.value?.toString() ?? ''})
              .toList();
        }
        return const <Object?>[];
      }),
      'createDirectory': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await sandbox.createDirectory(path);
        return true;
      }),
      'remove': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await sandbox.remove(path);
        return true;
      }),
      'copyFile': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        await sandbox.copyFile(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'moveFile': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        await sandbox.moveFile(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'rename': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        await sandbox.moveFile(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'stat': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.stat(path);
      }),
      'zip': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length < 2) return null;
        final src = args[0]?.toString() ?? '';
        final dest = args[1]?.toString() ?? '';
        if (await sandbox.exists(src) && !(await sandbox.isDirectory(src))) {
          final bytes = await sandbox.readAsBytes(src);
          final name = src.split('/').last;
          final zipBytes = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{name: bytes});
          await sandbox.writeAsBytes(dest, zipBytes);
        }
        return null;
      }),
      'unzip': ScriptingHostFunction.async((args) async {
        requireSyncFilePerm();
        if (args.length >= 2) {
          await sandbox.createDirectory(args[1]?.toString() ?? '');
        }
        return null;
      }),
      'present': ScriptingHostFunction.async((_) async => false),
      'openInMenu': ScriptingHostFunction.async((_) async => null),
      'optionsMenu': ScriptingHostFunction.async((_) async => null),
      // Official Scripting Sync APIs (`existsSync`, `readAsStringSync`, `readAsBytesSync`, etc.)
      'existsSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.existsSync(path);
      }),
      'isFileSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.existsSync(path) && !sandbox.isDirectorySync(path);
      }),
      'isDirectorySync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.isDirectorySync(path);
      }),
      'isLinkSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        return false;
      }),
      'isBinaryFileSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = sandbox.readAsBytesSync(path);
        return bytes.take(512).any((b) => b == 0);
      }),
      'createLinkSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length >= 2) {
          final linkPath = args[0]?.toString() ?? '';
          final targetPath = args[1]?.toString() ?? '';
          if (sandbox.existsSync(targetPath)) {
            sandbox.copyFileSync(targetPath, linkPath);
          }
        }
        return null;
      }),
      'readAsStringSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.readAsStringSync(path);
      }),
      'writeAsStringSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        sandbox.writeAsStringSync(path, content);
        return true;
      }),
      'appendTextSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        sandbox.appendTextSync(path, content);
        return true;
      }),
      'appendDataSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final extra = _coerceBytes(args.length > 1 ? args[1] : null);
        final prev = sandbox.existsSync(path) ? sandbox.readAsBytesSync(path) : Uint8List(0);
        sandbox.writeAsBytesSync(path, Uint8List.fromList(<int>[...prev, ...extra]));
        return true;
      }),
      'readAsBytesSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return ScriptingEngine.createJsUint8Array(sandbox.readAsBytesSync(path));
      }),
      'writeAsBytesSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
        sandbox.writeAsBytesSync(path, bytes);
        return true;
      }),
      'readAsDataSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _makeDataObject(sandbox.readAsBytesSync(path));
      }),
      'writeAsDataSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
        sandbox.writeAsBytesSync(path, bytes);
        return true;
      }),
      'listContentsSync': listSync,
      'readDirectorySync': listSync,
      'createDirectorySync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        sandbox.createDirectorySync(path);
        return true;
      }),
      'removeSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        sandbox.removeSync(path);
        return true;
      }),
      'copyFileSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        sandbox.copyFileSync(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'moveFileSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        sandbox.moveFileSync(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'renameSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length < 2) return false;
        sandbox.moveFileSync(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'statSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.statSync(path);
      }),
      'zipSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length < 2) return null;
        final src = args[0]?.toString() ?? '';
        final dest = args[1]?.toString() ?? '';
        if (sandbox.existsSync(src) && !sandbox.isDirectorySync(src)) {
          final bytes = sandbox.readAsBytesSync(src);
          final name = src.split('/').last;
          final zipBytes = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{name: bytes});
          sandbox.writeAsBytesSync(dest, zipBytes);
        }
        return null;
      }),
      'unzipSync': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        if (args.length >= 2) {
          sandbox.createDirectorySync(args[1]?.toString() ?? '');
        }
        return null;
      }),
    };
    return fm;
  }

  // ---------------------------------------------------------------------------
  // 3. fetch(input, init) — Web/Scripting standard Request/Headers/FormData/Response
  // ---------------------------------------------------------------------------
  ScriptingHostFunction _buildFetchApi() {
    void absorbHeaders(Object? rawHeaders, Map<String, String> target) {
      if (rawHeaders is Map) {
        if (rawHeaders['__gb_headers__'] is Map<String, String>) {
          target.addAll(rawHeaders['__gb_headers__'] as Map<String, String>);
        } else {
          for (final entry in rawHeaders.entries) {
            final k = entry.key.toString();
            if (!k.startsWith('__gb_') && entry.value is! ScriptingCallable) {
              target[k] = entry.value?.toString() ?? '';
            }
          }
        }
      } else if (rawHeaders is List) {
        for (final row in rawHeaders) {
          if (row is List && row.length >= 2) {
            target[row[0].toString()] = row[1]?.toString() ?? '';
          }
        }
      }
    }

    Map<String, Object?> buildResponseObj(MiniAppHttpResponse resp) {
      final headersObj = ScriptingEngine.createJsHeaders(resp.headers);
      return <String, Object?>{
        '__gb_response__': true,
        'ok': resp.ok,
        'status': resp.status,
        'statusText': resp.statusText,
        'url': resp.url,
        'headers': headersObj,
        'text': ScriptingHostFunction.async((_) async => resp.bodyText),
        'json': ScriptingHostFunction.async((_) async => jsonDecode(resp.bodyText)),
        'bytes': ScriptingHostFunction.async((_) async => ScriptingEngine.createJsUint8Array(resp.bodyBytes)),
        'arrayBuffer': ScriptingHostFunction.async(
          (_) async => ScriptingEngine.createJsUint8Array(resp.bodyBytes),
        ),
        'blob': ScriptingHostFunction.async((_) async => <String, Object?>{
              '__gb_blob__': resp.bodyBytes.toList(),
              'size': resp.bodyBytes.length,
              'type': resp.headers['content-type'] ?? '',
              'text': ScriptingHostFunction.async((_) async => resp.bodyText),
              'bytes': ScriptingHostFunction.async(
                (_) async => ScriptingEngine.createJsUint8Array(resp.bodyBytes),
              ),
              'arrayBuffer': ScriptingHostFunction.async(
                (_) async => ScriptingEngine.createJsUint8Array(resp.bodyBytes),
              ),
            }),
        'data': ScriptingHostFunction.async((_) async => _makeDataObject(resp.bodyBytes)),
        'clone': ScriptingHostFunction.sync((_) => buildResponseObj(resp)),
      };
    }

    return ScriptingHostFunction.async((args) async {
      final input = args.isNotEmpty ? args[0] : null;
      String url = '';
      String method = 'GET';
      final headers = <String, String>{};
      Object? rawBody;
      Object? signal;

      if (input is Map && input['__gb_request__'] == true) {
        url = input['url']?.toString().trim() ?? '';
        method = (input['method']?.toString().trim().isNotEmpty == true)
            ? input['method'].toString().trim().toUpperCase()
            : 'GET';
        absorbHeaders(input['headers'], headers);
        rawBody = input['body'];
        signal = input['signal'];
      } else if (input is Map && input['__gb_url__'] == true) {
        url = input['href']?.toString().trim() ?? '';
      } else {
        url = input?.toString().trim() ?? '';
      }

      final init = args.length > 1 && args[1] is Map
          ? Map<String, Object?>.from(args[1] as Map)
          : const <String, Object?>{};
      if (init['method']?.toString().trim().isNotEmpty == true) {
        method = init['method'].toString().trim().toUpperCase();
      }
      if (init.containsKey('headers')) {
        absorbHeaders(init['headers'], headers);
      }
      if (init.containsKey('body')) {
        rawBody = init['body'];
      }
      if (init.containsKey('signal')) {
        signal = init['signal'];
      }

      Object normalizeAbortReason(Object? rawReason) {
        if (rawReason == null) {
          return <String, Object?>{
            '__gb_error__': true,
            'name': 'AbortError',
            'message': 'The operation was aborted.',
            'toString': ScriptingHostFunction.sync((_) => 'AbortError: The operation was aborted.'),
          };
        }
        if (rawReason is StateError) {
          final msg = rawReason.message;
          if (msg.startsWith('AbortError')) {
            return <String, Object?>{
              '__gb_error__': true,
              'name': 'AbortError',
              'message': msg,
              'toString': ScriptingHostFunction.sync((_) => msg),
            };
          }
        }
        return rawReason;
      }

      if (url.isEmpty) {
        throw ArgumentError('fetch 需要提供有效的 URL');
      }
      if (signal is Map && signal['aborted'] == true) {
        throw ScriptingJsException(normalizeAbortReason(signal['reason']));
      }

      MiniAppAbortSignal? nativeSignal;
      void Function()? unsubscribeJsSignal;
      if (signal is Map) {
        final signalMap = signal;
        final sig = MiniAppAbortSignal();
        nativeSignal = sig;
        final addDart = signalMap['__gb_add_abort_listener__'];
        final removeDart = signalMap['__gb_remove_abort_listener__'];
        if (addDart is void Function(void Function(Object?))) {
          void onJsAbort(Object? reason) {
            sig.abort(normalizeAbortReason(reason ?? signalMap['reason']));
          }

          addDart(onJsAbort);
          if (removeDart is void Function(void Function(Object?))) {
            unsubscribeJsSignal = () => removeDart(onJsAbort);
          }
        } else {
          final addJs = signalMap['addEventListener'];
          final removeJs = signalMap['removeEventListener'];
          if (addJs is ScriptingCallable) {
            final cb = ScriptingHostFunction.sync((_) {
              sig.abort(normalizeAbortReason(signalMap['reason']));
              return null;
            });
            addJs.callSync(<Object?>['abort', cb], thisObj: signalMap);
            if (removeJs is ScriptingCallable) {
              unsubscribeJsSignal = () {
                removeJs.callSync(<Object?>['abort', cb], thisObj: signalMap);
              };
            }
          }
        }
        if (signalMap['aborted'] == true) {
          sig.abort(normalizeAbortReason(signalMap['reason']));
        }
      }

      Future<T> raceWithAbort<T>(Future<T> future) {
        final sig = nativeSignal;
        if (sig == null) return future;
        if (sig.aborted) {
          future.ignore();
          return Future<T>.error(ScriptingJsException(normalizeAbortReason(sig.reason)));
        }
        final completer = Completer<T>();
        void onAbort(Object? reason) {
          if (!completer.isCompleted) {
            completer.completeError(ScriptingJsException(normalizeAbortReason(reason)));
          }
        }

        sig.addListener(onAbort);
        future.then(
          (value) {
            sig.removeListener(onAbort);
            if (!completer.isCompleted) completer.complete(value);
          },
          onError: (Object err, StackTrace st) {
            sig.removeListener(onAbort);
            if (!completer.isCompleted) completer.completeError(err, st);
          },
        );
        return completer.future;
      }

      try {
        await raceWithAbort(
          _requirePermission(
            GbMiniAppPermission.network,
            reason: '访问网络地址 $url',
          ),
        );
        if (nativeSignal != null && nativeSignal.aborted) {
          throw ScriptingJsException(normalizeAbortReason(nativeSignal.reason));
        }

        Uint8List? bodyBytes;
        if (rawBody != null) {
          if (rawBody is String) {
            bodyBytes = Uint8List.fromList(utf8.encode(rawBody));
          } else if (rawBody is Uint8List) {
            bodyBytes = rawBody;
          } else if (rawBody is Map && rawBody['__gb_formdata__'] is List<List<Object?>>) {
            final entries = rawBody['__gb_formdata__'] as List<List<Object?>>;
            final encoded = entries
                .map((e) => '${Uri.encodeQueryComponent(e[0].toString())}=${Uri.encodeQueryComponent(e[1]?.toString() ?? '')}')
                .join('&');
            bodyBytes = Uint8List.fromList(utf8.encode(encoded));
            headers.putIfAbsent('content-type', () => 'application/x-www-form-urlencoded; charset=utf-8');
          } else if (rawBody is Map && rawBody['__gb_usp__'] is List<List<String>>) {
            final fn = rawBody['toString'];
            final str = fn is ScriptingCallable ? (fn.callSync(const [])?.toString() ?? '') : '';
            bodyBytes = Uint8List.fromList(utf8.encode(str));
            headers.putIfAbsent('content-type', () => 'application/x-www-form-urlencoded; charset=utf-8');
          } else if (rawBody is Map &&
              (rawBody['__gb_uint8__'] is List<int> ||
                  rawBody['__gb_blob__'] is List<int> ||
                  rawBody['__gb_data__'] is Uint8List ||
                  rawBody['toBytes'] is ScriptingCallable)) {
            bodyBytes = _coerceBytes(rawBody);
          } else if (rawBody is List) {
            bodyBytes = _coerceBytes(rawBody);
          } else {
            bodyBytes = Uint8List.fromList(utf8.encode(jsonEncode(_cloneJsonSafe(rawBody))));
            headers.putIfAbsent('content-type', () => 'application/json');
          }
        }
        final timeoutMs = _toSafeInt(init['timeout'], fallback: 20000);
        final resp = await miniAppHttpFetch(
          url,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          timeout: Duration(milliseconds: timeoutMs.clamp(1000, 60000)),
          signal: nativeSignal,
        );
        return buildResponseObj(resp);
      } catch (e) {
        if (e is ScriptingJsException) rethrow;
        if (nativeSignal != null && nativeSignal.aborted) {
          throw ScriptingJsException(normalizeAbortReason(nativeSignal.reason));
        }
        rethrow;
      } finally {
        unsubscribeJsSignal?.call();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // 4. Pasteboard / Clipboard
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildPasteboardApi() {
    bool looksLikeUrl(String s) {
      final t = s.trim();
      if (t.isEmpty || t.contains(RegExp(r'\s'))) return false;
      final uri = Uri.tryParse(t);
      if (uri == null || !uri.hasScheme) return false;
      final scheme = uri.scheme.toLowerCase();
      return (scheme == 'http' || scheme == 'https')
          ? uri.host.isNotEmpty
          : (scheme == 'mailto' || scheme == 'tel' || scheme == 'sms' || scheme == 'ftp');
    }

    Future<String> readPlainText() async {
      try {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return data?.text ?? '';
      } catch (_) {
        return '';
      }
    }

    Future<bool> writePlainText(String text) async {
      try {
        await Clipboard.setData(ClipboardData(text: text));
        return true;
      } catch (_) {
        return false;
      }
    }

    return <String, Object?>{
      'getString': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取系统剪贴板文本');
        try {
          final data = await Clipboard.getData(Clipboard.kTextPlain);
          return data?.text ?? '';
        } on PlatformException {
          _emitToast('浏览器或系统限制读取剪贴板，请使用快捷键粘贴', ToastTone.warn);
          return '';
        } catch (_) {
          _emitToast('无法读取系统剪贴板，请使用快捷键粘贴', ToastTone.warn);
          return '';
        }
      }),
      'setString': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '写入系统剪贴板');
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        try {
          await Clipboard.setData(ClipboardData(text: text));
          return true;
        } on PlatformException {
          _emitToast('剪贴板写入受限，请手动复制', ToastTone.warn);
          return false;
        } catch (_) {
          _emitToast('剪贴板写入受限，请手动复制', ToastTone.warn);
          return false;
        }
      }),
      'getImage': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取系统剪贴板图片');
        try {
          final item = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
          if (item != null && item.bytes.isNotEmpty) {
            return _makeUiImageObject(bytes: item.bytes);
          }
        } catch (_) {}
        final cached = _pasteboardImageBytes;
        if (cached != null && cached.isNotEmpty) {
          return _makeUiImageObject(bytes: cached);
        }
        return null;
      }),
      'getImageBase64': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取系统剪贴板图片');
        try {
          final item = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
          if (item != null && item.bytes.isNotEmpty) {
            return base64Encode(item.bytes);
          }
        } catch (_) {}
        final cached = _pasteboardImageBytes;
        if (cached != null && cached.isNotEmpty) {
          return base64Encode(cached);
        }
        return null;
      }),
      'setImage': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '写入图片到剪贴板');
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw == null) {
          _pasteboardImageBytes = null;
          return false;
        }
        Uint8List bytes;
        if (raw is String) {
          final cleaned = raw.contains(',') ? raw.split(',').last.trim() : raw.trim();
          try {
            bytes = _safeBase64Decode(cleaned);
          } on RangeError {
            rethrow;
          } catch (_) {
            bytes = _coerceBytes(raw);
          }
        } else {
          bytes = _coerceBytes(raw);
        }
        if (bytes.isEmpty) return false;
        _pasteboardImageBytes = bytes;
        return true;
      }),
      'getHTML': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取剪贴板 HTML');
        if (_pasteboardHtml != null && _pasteboardHtml!.isNotEmpty) {
          return _pasteboardHtml!;
        }
        final text = await readPlainText();
        if (text.contains('<') && text.contains('>')) return text;
        return '';
      }),
      'setHTML': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '写入 HTML 到剪贴板');
        final html = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        _pasteboardHtml = html;
        final plain = args.length > 1 && args[1] != null
            ? args[1].toString()
            : html.replaceAll(RegExp(r'<[^>]*>'), '').trim();
        await writePlainText(plain.isNotEmpty ? plain : html);
        return true;
      }),
      'getURL': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取剪贴板链接');
        final text = (await readPlainText()).trim();
        if (looksLikeUrl(text)) return text;
        if (_pasteboardUrl != null && _pasteboardUrl!.isNotEmpty) {
          return _pasteboardUrl!;
        }
        return null;
      }),
      'setURL': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '写入链接到剪贴板');
        final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (url.isEmpty) return false;
        _pasteboardUrl = url;
        await writePlainText(url);
        return true;
      }),
      'hasStrings': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '检测剪贴板内容');
        return (await readPlainText()).isNotEmpty;
      }),
      'hasImages': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '检测剪贴板图片');
        if (_pasteboardImageBytes != null && _pasteboardImageBytes!.isNotEmpty) {
          return true;
        }
        try {
          final item = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
          return item != null && item.bytes.isNotEmpty;
        } catch (_) {
          return false;
        }
      }),
      'hasURLs': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '检测剪贴板链接');
        final text = (await readPlainText()).trim();
        if (looksLikeUrl(text)) return true;
        return _pasteboardUrl != null && _pasteboardUrl!.isNotEmpty;
      }),
      'clear': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '清空剪贴板');
        _pasteboardImageBytes = null;
        _pasteboardHtml = null;
        _pasteboardUrl = null;
        await writePlainText('');
        return true;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 5. HapticFeedback
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildHapticApi() {
    Object? fire(Future<void> Function() fn) {
      if (_isSyncPermitted(GbMiniAppPermission.haptics)) {
        unawaited(fn());
      }
      return null;
    }

    return <String, Object?>{
      'lightImpact': ScriptingHostFunction.sync((_) => fire(HapticFeedback.lightImpact)),
      'mediumImpact': ScriptingHostFunction.sync((_) => fire(HapticFeedback.mediumImpact)),
      'heavyImpact': ScriptingHostFunction.sync((_) => fire(HapticFeedback.heavyImpact)),
      'softImpact': ScriptingHostFunction.sync((_) => fire(HapticFeedback.lightImpact)),
      'rigidImpact': ScriptingHostFunction.sync((_) => fire(HapticFeedback.heavyImpact)),
      'selection': ScriptingHostFunction.sync((_) => fire(HapticFeedback.selectionClick)),
      'notificationSuccess': ScriptingHostFunction.sync((_) => fire(HapticFeedback.mediumImpact)),
      'notificationWarning': ScriptingHostFunction.sync((_) => fire(HapticFeedback.lightImpact)),
      'notificationError': ScriptingHostFunction.sync((_) => fire(HapticFeedback.heavyImpact)),
    };
  }

  // ---------------------------------------------------------------------------
  // 6. Notification
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildNotificationApi() {
    DateTime? parseTriggerDate(Object? raw) {
      if (raw == null) return null;
      if (raw is DateTime) return raw;
      if (raw is num) {
        if (!raw.isFinite) return null;
        final ms = _toSafeInt(raw);
        // Treat small values (< 1e11) as epoch seconds, otherwise epoch ms
        final epochMs = (ms < 100000000000 ? ms * 1000 : ms).clamp(-8640000000000000, 8640000000000000);
        return DateTime.fromMillisecondsSinceEpoch(epochMs);
      }
      if (raw is Map && raw['getTime'] is ScriptingCallable) {
        final ts = (raw['getTime'] as ScriptingCallable).callSync(const []);
        if (ts is num && ts.isFinite) {
          return DateTime.fromMillisecondsSinceEpoch(
            _toSafeInt(ts, min: -8640000000000000, max: 8640000000000000),
          );
        }
      }
      if (raw is String && raw.trim().isNotEmpty) {
        return DateTime.tryParse(raw.trim());
      }
      return null;
    }

    return <String, Object?>{
      'requestPermission': ScriptingHostFunction.async((_) async {
        return GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.notifications,
          context: _ctx,
          reason: '请求系统通知权限',
        );
      }),
      'schedule': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.notifications, reason: '发送系统通知提醒');
        final opts = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{
                'title': args.isNotEmpty ? args[0]?.toString() ?? package.name : package.name,
                'body': args.length > 1 ? args[1]?.toString() ?? '' : '',
              };
        final title = opts['title']?.toString().trim().isNotEmpty == true
            ? opts['title'].toString().trim()
            : package.name;
        final subtitle = opts['subtitle']?.toString() ?? '';
        final body = (opts['body'] ?? subtitle).toString();
        final id = (opts['id'] ??
                opts['identifier'] ??
                'gb-miniapp-${package.id}-${DateTime.now().millisecondsSinceEpoch}-${++_notificationSeq}')
            .toString();

        final trigger = opts['trigger'] is Map ? opts['trigger'] as Map : const <Object?, Object?>{};
        final now = DateTime.now();
        final explicitDate = parseTriggerDate(opts['date'] ?? opts['fireDate'] ?? trigger['date']);
        double delaySec = (opts['timeInterval'] as num?)?.toDouble() ??
            (trigger['timeInterval'] as num?)?.toDouble() ??
            (opts['delaySeconds'] as num?)?.toDouble() ??
            (opts['seconds'] as num?)?.toDouble() ??
            ((opts['delayMs'] as num?)?.toDouble() != null
                ? (opts['delayMs'] as num).toDouble() / 1000.0
                : 0.0);
        if (explicitDate != null) {
          final diffMs = explicitDate.difference(now).inMilliseconds;
          delaySec = diffMs > 0 ? diffMs / 1000.0 : 0.0;
        }
        final repeats = opts['repeats'] == true || trigger['repeats'] == true;
        final userInfo = opts['userInfo'] is Map
            ? Map<String, Object?>.from(opts['userInfo'] as Map)
            : const <String, Object?>{};

        Future<void> dispatch() async {
          if (_disposed) return;
          if (_dispatchedNotificationIds.length >= 256) {
            _dispatchedNotificationIds.remove(_dispatchedNotificationIds.first);
          }
          _dispatchedNotificationIds.add(id);
          if (GrassBagNativeBridge.instance.hasNativeChannel) {
            await GrassBagNativeBridge.instance.postAlertNotification(
              title,
              body.isEmpty ? title : body,
              tag: id,
              kind: 'miniapp',
            );
          } else {
            _emitToast('$title${body.isNotEmpty ? '：$body' : ''}', ToastTone.info);
          }
        }

        if (delaySec > 0 && delaySec <= 86400) {
          if (_disposed) return id;
          _scheduledNotifications.remove(id)?.cancel();
          final triggerAt = explicitDate ?? now.add(Duration(milliseconds: (delaySec * 1000).round()));
          _pendingNotifications[id] = <String, Object?>{
            'id': id,
            'identifier': id,
            'title': title,
            'subtitle': subtitle,
            'body': body,
            'timeInterval': delaySec,
            'repeats': repeats,
            'scheduledAt': now.millisecondsSinceEpoch,
            'triggerAt': triggerAt.millisecondsSinceEpoch,
            'triggerDate': triggerAt.toIso8601String(),
            if (userInfo.isNotEmpty) 'userInfo': userInfo,
          };
          late final Timer timer;
          timer = Timer(Duration(milliseconds: (delaySec * 1000).round()), () {
            if (identical(_scheduledNotifications[id], timer)) {
              _scheduledNotifications.remove(id);
              _pendingNotifications.remove(id);
            }
            if (_disposed) return;
            unawaited(dispatch());
          });
          _scheduledNotifications[id] = timer;
        } else {
          _scheduledNotifications.remove(id)?.cancel();
          _pendingNotifications.remove(id);
          await dispatch();
        }
        return id;
      }),
      'getPendingNotifications': ScriptingHostFunction.async((_) async {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        return <Object?>[
          for (final entry in _pendingNotifications.values)
            <String, Object?>{
              ...entry,
              'remainingSeconds': math.max(
                0.0,
                (_toSafeInt(entry['triggerAt'], fallback: nowMs) - nowMs) / 1000.0,
              ),
            },
        ];
      }),
      'getPending': ScriptingHostFunction.async((_) async {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        return <Object?>[
          for (final entry in _pendingNotifications.values)
            <String, Object?>{
              ...entry,
              'remainingSeconds': math.max(
                0.0,
                (_toSafeInt(entry['triggerAt'], fallback: nowMs) - nowMs) / 1000.0,
              ),
            },
        ];
      }),
      'cancel': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (id.isNotEmpty) {
          _scheduledNotifications.remove(id)?.cancel();
          _pendingNotifications.remove(id);
          _dispatchedNotificationIds.remove(id);
          try {
            await GrassBagNativeBridge.instance.cancelAlertNotification(id);
          } catch (_) {}
        }
        return true;
      }),
      'cancelAll': ScriptingHostFunction.async((_) async {
        final pendingIds = _scheduledNotifications.keys.toList(growable: false);
        for (final timer in _scheduledNotifications.values) {
          timer.cancel();
        }
        _scheduledNotifications.clear();
        _pendingNotifications.clear();
        final allIds = <String>{...pendingIds, ..._dispatchedNotificationIds};
        _dispatchedNotificationIds.clear();
        for (final id in allIds) {
          try {
            await GrassBagNativeBridge.instance.cancelAlertNotification(id);
          } catch (_) {}
        }
        return true;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 7. Device
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildDeviceApi() {
    Size currentSize() {
      final ctx = _ctx;
      final mq = ctx != null ? MediaQuery.maybeOf(ctx) : null;
      return mq?.size ?? const Size(390, 844);
    }

    double currentDpr() {
      final ctx = _ctx;
      final mq = ctx != null ? MediaQuery.maybeOf(ctx) : null;
      return mq?.devicePixelRatio ?? 2.0;
    }

    Brightness currentBrightnessMode() {
      final ctx = _ctx;
      return ctx != null ? Theme.of(ctx).brightness : Brightness.dark;
    }

    final size = currentSize();
    final dpr = currentDpr();
    final brightness = currentBrightnessMode();
    final platformName = kIsWeb
        ? 'Web'
        : switch (defaultTargetPlatform) {
            TargetPlatform.iOS => 'iOS',
            TargetPlatform.macOS => 'macOS',
            TargetPlatform.android => 'Android',
            TargetPlatform.windows => 'Windows',
            TargetPlatform.linux => 'Linux',
            TargetPlatform.fuchsia => 'Fuchsia',
          };
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    final isIos = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final isPad = isIos && size.shortestSide >= 600;
    final platformLocale = ui.PlatformDispatcher.instance.locale;
    final osLocaleTag = platformLocale.toLanguageTag();
    final langCode = platformLocale.languageCode.isNotEmpty ? platformLocale.languageCode : 'zh';
    final countryCode = platformLocale.countryCode ?? (langCode == 'zh' ? 'CN' : 'US');
    final scriptCode = platformLocale.scriptCode ?? (langCode == 'zh' ? 'Hans' : null);
    final systemLocale = countryCode.isNotEmpty ? '${langCode}_$countryCode' : langCode;
    final languageTag = osLocaleTag.isNotEmpty ? osLocaleTag : '$langCode-$countryCode';
    final preferredLangs = <String>[
      languageTag,
      if (!languageTag.toLowerCase().startsWith('en')) 'en-US',
    ];
    final systemLocales = <String>[
      systemLocale,
      languageTag,
      if (!systemLocale.toLowerCase().startsWith('en')) 'en_US',
    ];
    var currentBrightness = 0.8;
    var batteryLevel = 0.85;
    var batteryState = 'unplugged';
    var isLowPowerModeEnabled = false;
    String? nativeOrientation;
    var wakeLockEnabled = false;
    var supportedOrientations = <Object?>['portrait', 'landscapeLeft', 'landscapeRight'];
    final screenObj = <String, Object?>{
      'width': size.width,
      'height': size.height,
      'scale': dpr,
      '__gb_getters__': <String, ScriptingCallable>{
        'width': ScriptingHostFunction.sync((_) => currentSize().width),
        'height': ScriptingHostFunction.sync((_) => currentSize().height),
        'scale': ScriptingHostFunction.sync((_) => currentDpr()),
      },
    };
    final sceneBoundsObj = <String, Object?>{
      'x': 0.0,
      'y': 0.0,
      'width': size.width,
      'height': size.height,
      '__gb_getters__': <String, ScriptingCallable>{
        'width': ScriptingHostFunction.sync((_) => currentSize().width),
        'height': ScriptingHostFunction.sync((_) => currentSize().height),
      },
    };
    late final Map<String, Object?> devObj;

    void applyNativeDeviceStatus(Map<String, dynamic> status) {
      final rawBat = status['batteryLevel'];
      if (rawBat is num && rawBat.isFinite) {
        batteryLevel = rawBat.toDouble();
        devObj['batteryLevel'] = batteryLevel;
      }
      final rawState = status['batteryState']?.toString().trim();
      if (rawState != null && rawState.isNotEmpty) {
        batteryState = rawState;
        devObj['batteryState'] = batteryState;
      }
      if (status.containsKey('isLowPowerMode')) {
        isLowPowerModeEnabled = status['isLowPowerMode'] == true;
        devObj['isLowPowerModeEnabled'] = isLowPowerModeEnabled;
      }
      final rawBright = status['brightness'];
      if (rawBright is num && rawBright.isFinite && rawBright >= 0) {
        currentBrightness = rawBright.toDouble().clamp(0.0, 1.0);
        devObj['brightness'] = currentBrightness;
      }
      final rawOrient = status['orientation']?.toString().trim();
      if (rawOrient != null && rawOrient.isNotEmpty && rawOrient != 'unknown') {
        nativeOrientation = rawOrient;
        devObj['orientation'] = rawOrient;
        devObj['isPortrait'] = rawOrient.startsWith('portrait');
        devObj['isLandscape'] = rawOrient.startsWith('landscape');
      }
    }

    Future<Map<String, Object?>> refreshNativeDeviceStatus() async {
      await _requirePermission(GbMiniAppPermission.device, reason: '读取设备电量、亮度与屏幕方向状态');
      final res = await GrassBagNativeBridge.instance.deviceGetStatus();
      if (res['ok'] == true) {
        applyNativeDeviceStatus(res);
      }
      return <String, Object?>{
        'ok': res['ok'] == true,
        'batteryLevel': batteryLevel,
        'batteryState': batteryState,
        'isLowPowerMode': isLowPowerModeEnabled,
        'isLowPowerModeEnabled': isLowPowerModeEnabled,
        'brightness': currentBrightness,
        'orientation': nativeOrientation ??
            (currentSize().width > currentSize().height ? 'landscapeLeft' : 'portrait'),
        'platform': res['platform']?.toString() ?? platformName.toLowerCase(),
        if (res['unsupported'] == true) 'unsupported': true,
        if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
        if (res['error'] != null) 'error': res['error']?.toString(),
      };
    }

    devObj = <String, Object?>{
      'systemName': platformName,
      'platform': platformName.toLowerCase(),
      'systemVersion': 'GrassBag Runtime v$kGbUiProtocolVersion',
      'appVersion': '2.0.0',
      'appBuildNumber': '200',
      'physicalMemory': 8 * 1024 * 1024 * 1024,
      'availableMemory': 4 * 1024 * 1024 * 1024,
      'processMemoryUsage': 128 * 1024 * 1024,
      'model': isPad ? 'iPad' : '$platformName Device',
      'localizedModel': isPad ? 'iPad' : '$platformName Device',
      'name': 'GrassBag ($platformName)',
      'isMac': isMac,
      'isIOS': isIos,
      'isiPhone': isIos && !isPad,
      'isiPad': isPad,
      'isiOSAppOnMac': isMac,
      'isAndroid': isAndroid,
      'isWeb': kIsWeb,
      'isPad': isPad,
      'isDesktop': isMac,
      'isMobile': isIos || isAndroid,
      'isPortrait': size.height >= size.width,
      'isLandscape': size.width > size.height,
      'isFlat': false,
      'batteryState': batteryState,
      'batteryLevel': batteryLevel,
      'proximityState': false,
      'orientation': size.width > size.height ? 'landscapeLeft' : 'portrait',
      'colorScheme': brightness == Brightness.dark ? 'dark' : 'light',
      'isDarkMode': brightness == Brightness.dark,
      '__gb_getters__': <String, ScriptingCallable>{
        'orientation': ScriptingHostFunction.sync((_) {
          if (nativeOrientation != null) return nativeOrientation!;
          final s = currentSize();
          return s.width > s.height ? 'landscapeLeft' : 'portrait';
        }),
        'isPortrait': ScriptingHostFunction.sync((_) {
          if (nativeOrientation != null) return nativeOrientation!.startsWith('portrait');
          final s = currentSize();
          return s.height >= s.width;
        }),
        'isLandscape': ScriptingHostFunction.sync((_) {
          if (nativeOrientation != null) return nativeOrientation!.startsWith('landscape');
          final s = currentSize();
          return s.width > s.height;
        }),
        'batteryLevel': ScriptingHostFunction.sync((_) => batteryLevel),
        'batteryState': ScriptingHostFunction.sync((_) => batteryState),
        'isLowPowerModeEnabled': ScriptingHostFunction.sync((_) => isLowPowerModeEnabled),
        'brightness': ScriptingHostFunction.sync((_) => currentBrightness),
        'colorScheme': ScriptingHostFunction.sync(
          (_) => currentBrightnessMode() == Brightness.dark ? 'dark' : 'light',
        ),
        'isDarkMode': ScriptingHostFunction.sync(
          (_) => currentBrightnessMode() == Brightness.dark,
        ),
        'isPad': ScriptingHostFunction.sync(
          (_) => isIos && currentSize().shortestSide >= 600,
        ),
        'isiPad': ScriptingHostFunction.sync(
          (_) => isIos && currentSize().shortestSide >= 600,
        ),
        'isiPhone': ScriptingHostFunction.sync(
          (_) => isIos && currentSize().shortestSide < 600,
        ),
        'isWakeLockEnabled': ScriptingHostFunction.sync((_) => Future<bool>.value(wakeLockEnabled)),
      },
      'brightness': currentBrightness,
      'getStatus': ScriptingHostFunction.async((_) => refreshNativeDeviceStatus()),
      'refreshStatus': ScriptingHostFunction.async((_) => refreshNativeDeviceStatus()),
      'setBrightness': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.device, reason: '调节设备屏幕亮度');
        if (args.isEmpty || args[0] is! num) {
          return const <String, Object?>{
            'ok': false,
            'error': '缺少有效的 brightness 参数（0.0..1.0）',
          };
        }
        final clamped = (args[0] as num).toDouble().clamp(0.0, 1.0);
        currentBrightness = clamped;
        devObj['brightness'] = clamped;
        final res = await GrassBagNativeBridge.instance.deviceSetBrightness(clamped);
        if (res['ok'] == true && res['brightness'] is num) {
          currentBrightness = (res['brightness'] as num).toDouble().clamp(0.0, 1.0);
          devObj['brightness'] = currentBrightness;
        }
        return <String, Object?>{
          'ok': res['ok'] == true,
          'brightness': currentBrightness,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'setWakeLockEnabled': ScriptingHostFunction.sync((args) {
        wakeLockEnabled = args.isNotEmpty && args[0] == true;
        return true;
      }),
      'supportedInterfaceOrientations': supportedOrientations,
      'userConfiguredInterfaceOrientations': supportedOrientations,
      'setSupportedInterfaceOrientations': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is List) {
          supportedOrientations = List<Object?>.from(args[0] as List);
          devObj['supportedInterfaceOrientations'] = supportedOrientations;
          devObj['userConfiguredInterfaceOrientations'] = supportedOrientations;
        }
        return true;
      }),
      'screen': screenObj,
      'sceneBounds': sceneBoundsObj,
      'isLowPowerModeEnabled': false,
      'locale': languageTag,
      'systemLocale': systemLocale,
      'systemLocales': systemLocales,
      'preferredLanguages': preferredLangs,
      'systemLanguageTag': languageTag,
      'systemLanguageCode': langCode,
      'systemCountryCode': countryCode,
      'systemScriptCode': scriptCode,
      'networkInterfaces': ScriptingHostFunction.sync((_) => <String, Object?>{
            'lo0': const <Map<String, Object?>>[
              <String, Object?>{
                'address': '127.0.0.1',
                'netmask': '255.0.0.0',
                'family': 'IPv4',
                'mac': '00:00:00:00:00:00',
                'isInternal': true,
                'cidr': '127.0.0.1/8',
              },
            ],
          }),
      'getNetworkState': ScriptingHostFunction.async((_) async {
        return const <String, Object?>{
          'isConnected': true,
          'isWiFi': true,
          'isCellular': false,
          'isExpensive': false,
          'isConstrained': false,
          'type': 'wifi',
          'status': 'satisfied',
        };
      }),
      'addNetworkChangeListener': ScriptingHostFunction.sync((args) {
        return ScriptingHostFunction.sync((_) => null);
      }),
      'removeNetworkChangeListener': ScriptingHostFunction.sync((_) => null),
      'addBatteryStateListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'removeBatteryStateListener': ScriptingHostFunction.sync((_) => null),
      'addBatteryLevelListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'removeBatteryLevelListener': ScriptingHostFunction.sync((_) => null),
      'addOrientationListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'removeOrientationListener': ScriptingHostFunction.sync((_) => null),
      'addOrientationChangeListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'addProximityStateListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'removeProximityStateListener': ScriptingHostFunction.sync((_) => null),
      'getPowerThermalStatus': ScriptingHostFunction.async((_) async {
        final st = await GrassBagNativeBridge.instance.getPowerThermalStatus();
        return <String, Object?>{
          'powerSaveMode': st.powerSaveMode,
          'thermalStatus': st.thermalStatus,
          'thermalReliefLevel': st.thermalReliefLevel,
          'shouldThrottleGlass': st.shouldThrottleGlass,
        };
      }),
    };
    return devObj;
  }

  // ---------------------------------------------------------------------------
  // 8. Dialog (Scripting Dialog.alert / confirm / prompt / actionSheet)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildDialogApi() {
    return <String, Object?>{
      'alert': ScriptingHostFunction.async((args) async {
        final opts = _parseDialogArgs(args, defaultTitle: package.name);
        final ctx = _ctx;
        if (ctx == null) {
          _emitToast(opts.message.isNotEmpty ? opts.message : opts.title, ToastTone.info);
          return true;
        }
        await showGrassBagConfirmDialog(
          ctx,
          title: opts.title,
          message: opts.message,
          confirmLabel: opts.confirmLabel ?? '好的',
          cancelLabel: '',
        );
        return true;
      }),
      'confirm': ScriptingHostFunction.async((args) async {
        final opts = _parseDialogArgs(args, defaultTitle: '请确认');
        final ctx = _ctx;
        if (ctx == null) return true;
        return showGrassBagConfirmDialog(
          ctx,
          title: opts.title,
          message: opts.message,
          confirmLabel: opts.confirmLabel ?? '确认',
          cancelLabel: opts.cancelLabel ?? '取消',
          isDestructive: opts.destructive,
        );
      }),
      'prompt': ScriptingHostFunction.async((args) async {
        final opts = _parseDialogArgs(args, defaultTitle: '请输入');
        final ctx = _ctx;
        if (ctx == null) return opts.defaultValue ?? '';
        final ctrl = TextEditingController(text: opts.defaultValue ?? '');
        try {
          final result = await showGrassBagSheet<String?>(
            ctx,
            title: opts.title,
            subtitle: opts.message.isNotEmpty ? opts.message : null,
            icon: CupertinoIcons.pencil,
            bodyBuilder: (sheetCtx) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  GrassBagSheetSection(
                    padding: const EdgeInsets.all(12),
                    children: [
                      GrassBagTextField(
                        controller: ctrl,
                        autofocus: true,
                        obscureText: opts.obscureText,
                        placeholder: opts.placeholder ?? '请输入内容…',
                        onSubmitted: (v) => Navigator.of(sheetCtx).pop(v),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagSecondaryGlassButton(
                          label: opts.cancelLabel ?? '取消',
                          height: 40,
                          tier: readAppState?.call()?.glassTier ?? GrassBagGlassTier.liquid,
                          onTap: () => Navigator.of(sheetCtx).pop(null),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: GrassBagPrimaryGlassButton(
                          label: opts.confirmLabel ?? '确定',
                          height: 40,
                          tier: readAppState?.call()?.glassTier ?? GrassBagGlassTier.liquid,
                          onTap: () => Navigator.of(sheetCtx).pop(ctrl.text),
                        ),
                      ),
                    ],
                  ),
                ],
              );
            },
          );
          return result;
        } finally {
          ctrl.dispose();
        }
      }),
      'actionSheet': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : const <String, Object?>{};
        final title = opts['title']?.toString() ?? '请选择操作';
        final message = opts['message']?.toString() ?? '';
        final rawActions = opts['actions'];
        final actions = <({String title, bool destructive})>[];
        if (rawActions is List) {
          for (final item in rawActions) {
            if (item is String) {
              actions.add((title: item, destructive: false));
            } else if (item is Map) {
              actions.add((
                title: (item['title'] ?? item['label'] ?? '').toString(),
                destructive: item['destructive'] == true || item['role'] == 'destructive',
              ));
            }
          }
        }
        final ctx = _ctx;
        if (ctx == null || actions.isEmpty) return null;
        final chosen = await showGrassBagSheet<int>(
          ctx,
          title: title,
          subtitle: message.isNotEmpty ? message : null,
          bodyBuilder: (sheetCtx) {
            final t = GrassBagTokens.of(sheetCtx);
            return GrassBagSheetSection(
              children: [
                for (var i = 0; i < actions.length; i++)
                  GrassBagListTile(
                    title: Text(
                      actions[i].title,
                      style: TextStyle(
                        color: actions[i].destructive ? t.err : t.text,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onTap: () => Navigator.of(sheetCtx).pop(i),
                  ),
              ],
            );
          },
        );
        return chosen;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 9. Path, Crypto (pure-Dart SHA-256 / HMAC-SHA256 / MD5 / Base64 / UUID), Data
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildPathApi() {
    return <String, Object?>{
      'join': ScriptingHostFunction.sync(
        (args) => _joinPaths(args.map((e) => e?.toString() ?? '').toList()),
      ),
      'basename': ScriptingHostFunction.sync((args) {
        final p = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').replaceAll('\\', '/');
        final trimmed = p.replaceFirst(RegExp(r'/+$'), '');
        final idx = trimmed.lastIndexOf('/');
        return idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
      }),
      'dirname': ScriptingHostFunction.sync((args) {
        final p = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').replaceAll('\\', '/');
        final trimmed = p.replaceFirst(RegExp(r'/+$'), '');
        final idx = trimmed.lastIndexOf('/');
        if (idx < 0) return '.';
        if (idx == 0) return '/';
        return trimmed.substring(0, idx);
      }),
      'extname': ScriptingHostFunction.sync((args) {
        final p = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').replaceAll('\\', '/');
        final base = p.split('/').last;
        final dot = base.lastIndexOf('.');
        return dot > 0 ? base.substring(dot) : '';
      }),
      'normalize': ScriptingHostFunction.sync(
        (args) => _joinPaths([args.isNotEmpty ? args[0]?.toString() ?? '' : '']),
      ),
    };
  }

  Map<String, Object?> _buildCryptoApi() {
    String algoName(Object? alg) {
      if (alg is String) return alg.trim().toUpperCase();
      if (alg is Map && alg['name'] != null) return alg['name'].toString().trim().toUpperCase();
      return '';
    }

    String hashNameFromAlg(Object? alg) {
      if (alg is Map && alg['hash'] != null) return algoName(alg['hash']);
      return 'SHA-256';
    }

    Uint8List digestByName(String name, Uint8List data) {
      return switch (name.toUpperCase()) {
        'SHA-1' || 'SHA1' => MiniAppCrypto.sha1(data),
        'SHA-256' || 'SHA256' => MiniAppCrypto.sha256(data),
        'SHA-512' || 'SHA512' => MiniAppCrypto.sha512(data),
        'MD5' => MiniAppCrypto.md5(data),
        _ => throw ArgumentError('Unsupported digest algorithm: $name'),
      };
    }

    Uint8List hmacByName(String hash, Uint8List key, Uint8List data) {
      return switch (hash.toUpperCase()) {
        'SHA-1' || 'SHA1' => MiniAppCrypto.hmacSha1(key, data),
        'SHA-256' || 'SHA256' => MiniAppCrypto.hmacSha256(key, data),
        'SHA-512' || 'SHA512' => MiniAppCrypto.hmacSha512(key, data),
        _ => throw ArgumentError('Unsupported HMAC hash: $hash'),
      };
    }

    Uint8List extractKeyBytes(Object? keyObj) {
      if (keyObj is Map && keyObj['__gb_crypto_key__'] is Uint8List) {
        return keyObj['__gb_crypto_key__'] as Uint8List;
      }
      return _coerceBytes(keyObj);
    }

    Map<String, Object?> makeCryptoKey(
      Uint8List rawBytes, {
      required Map<String, Object?> algorithm,
      bool extractable = true,
      List<String> usages = const <String>[],
    }) {
      return <String, Object?>{
        '__gb_crypto_key__': Uint8List.fromList(rawBytes),
        'type': 'secret',
        'extractable': extractable,
        'algorithm': algorithm,
        'usages': usages,
      };
    }

    final subtleObj = <String, Object?>{
      'digest': ScriptingHostFunction.async((args) async {
        final name = algoName(args.isNotEmpty ? args[0] : 'SHA-256');
        final data = _coerceBytes(args.length > 1 ? args[1] : null);
        return ScriptingEngine.createJsUint8Array(digestByName(name, data));
      }),
      'importKey': ScriptingHostFunction.async((args) async {
        final format = (args.isNotEmpty ? args[0]?.toString() ?? 'raw' : 'raw').toLowerCase();
        if (format != 'raw') {
          throw ArgumentError('Only "raw" key import format is supported (got $format)');
        }
        final keyBytes = _coerceBytes(args.length > 1 ? args[1] : null);
        final rawAlg = args.length > 2 ? args[2] : const <String, Object?>{};
        final algMap = rawAlg is Map
            ? Map<String, Object?>.from(rawAlg)
            : <String, Object?>{'name': rawAlg?.toString() ?? 'AES-GCM'};
        final extractable = args.length > 3 ? args[3] == true : true;
        final usages = args.length > 4 && args[4] is List
            ? <String>[for (final u in args[4] as List) u.toString()]
            : const <String>[];
        return makeCryptoKey(keyBytes, algorithm: algMap, extractable: extractable, usages: usages);
      }),
      'exportKey': ScriptingHostFunction.async((args) async {
        final format = (args.isNotEmpty ? args[0]?.toString() ?? 'raw' : 'raw').toLowerCase();
        if (format != 'raw') {
          throw ArgumentError('Only "raw" key export format is supported (got $format)');
        }
        final key = args.length > 1 ? args[1] : null;
        if (key is Map && key['extractable'] == false) {
          throw StateError('CryptoKey is not extractable');
        }
        return ScriptingEngine.createJsUint8Array(extractKeyBytes(key));
      }),
      'generateKey': ScriptingHostFunction.async((args) async {
        final rawAlg = args.isNotEmpty ? args[0] : const <String, Object?>{'name': 'AES-GCM', 'length': 256};
        final algMap = rawAlg is Map
            ? Map<String, Object?>.from(rawAlg)
            : <String, Object?>{'name': rawAlg?.toString() ?? 'AES-GCM'};
        final name = algoName(algMap);
        final bitLen = _toSafeInt(
          algMap['length'],
          fallback: name == 'HMAC' ? 256 : 256,
        );
        final byteLen = (bitLen ~/ 8).clamp(16, 64);
        final extractable = args.length > 1 ? args[1] == true : true;
        final usages = args.length > 2 && args[2] is List
            ? <String>[for (final u in args[2] as List) u.toString()]
            : const <String>[];
        return makeCryptoKey(
          MiniAppCrypto.randomBytes(byteLen),
          algorithm: algMap,
          extractable: extractable,
          usages: usages,
        );
      }),
      'deriveBits': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final baseKey = extractKeyBytes(args.length > 1 ? args[1] : null);
        final bitLen = _parsePbkdf2BitLength(args.length > 2 ? args[2] : null, fallbackBits: 256);
        final salt = _coerceBytes(alg['salt']);
        final iterations = _parsePbkdf2Iterations(alg['iterations'], fallback: 100000);
        final hash = hashNameFromAlg(alg);
        final keyBytes = ((bitLen + 7) ~/ 8).clamp(1, MiniAppCrypto.maxPbkdf2KeyBytes);
        final derived = MiniAppCrypto.pbkdf2(
          baseKey,
          salt,
          iterations: iterations,
          keyLength: keyBytes,
          hash: hash,
        );
        return ScriptingEngine.createJsUint8Array(derived);
      }),
      'deriveKey': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final baseKey = extractKeyBytes(args.length > 1 ? args[1] : null);
        final derivedAlg = args.length > 2 && args[2] is Map
            ? Map<String, Object?>.from(args[2] as Map)
            : <String, Object?>{'name': 'AES-GCM', 'length': 256};
        final bitLen = _parsePbkdf2BitLength(derivedAlg['length'], fallbackBits: 256);
        final salt = _coerceBytes(alg['salt']);
        final iterations = _parsePbkdf2Iterations(alg['iterations'], fallback: 100000);
        final hash = hashNameFromAlg(alg);
        final derived = MiniAppCrypto.pbkdf2(
          baseKey,
          salt,
          iterations: iterations,
          keyLength: (bitLen ~/ 8).clamp(16, 64),
          hash: hash,
        );
        final extractable = args.length > 3 ? args[3] == true : true;
        final usages = args.length > 4 && args[4] is List
            ? <String>[for (final u in args[4] as List) u.toString()]
            : const <String>[];
        return makeCryptoKey(derived, algorithm: derivedAlg, extractable: extractable, usages: usages);
      }),
      'sign': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty ? args[0] : const <String, Object?>{'name': 'HMAC'};
        final keyObj = args.length > 1 ? args[1] : null;
        final data = _coerceBytes(args.length > 2 ? args[2] : null);
        final keyBytes = extractKeyBytes(keyObj);
        final keyAlg = keyObj is Map ? keyObj['algorithm'] : null;
        final hash = (alg is Map && alg['hash'] != null)
            ? algoName(alg['hash'])
            : hashNameFromAlg(keyAlg);
        return ScriptingEngine.createJsUint8Array(hmacByName(hash, keyBytes, data));
      }),
      'verify': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty ? args[0] : const <String, Object?>{'name': 'HMAC'};
        final keyObj = args.length > 1 ? args[1] : null;
        final sig = _coerceBytes(args.length > 2 ? args[2] : null);
        final data = _coerceBytes(args.length > 3 ? args[3] : null);
        final keyBytes = extractKeyBytes(keyObj);
        final keyAlg = keyObj is Map ? keyObj['algorithm'] : null;
        final hash = (alg is Map && alg['hash'] != null)
            ? algoName(alg['hash'])
            : hashNameFromAlg(keyAlg);
        final expected = hmacByName(hash, keyBytes, data);
        return MiniAppCrypto.constantTimeEquals(sig, expected);
      }),
      'encrypt': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final name = algoName(alg);
        final keyBytes = extractKeyBytes(args.length > 1 ? args[1] : null);
        final data = _coerceBytes(args.length > 2 ? args[2] : null);
        final iv = _coerceBytes(alg['iv']);
        if (name == 'AES-CBC') {
          return ScriptingEngine.createJsUint8Array(MiniAppCrypto.aesCbcEncrypt(data, keyBytes, iv));
        }
        if (name == 'AES-GCM') {
          final aad = alg['additionalData'] != null ? _coerceBytes(alg['additionalData']) : null;
          final tagBits = _toSafeInt(alg['tagLength'], fallback: 128);
          return ScriptingEngine.createJsUint8Array(
            MiniAppCrypto.aesGcmEncrypt(data, keyBytes, iv, aad: aad, tagLength: tagBits ~/ 8),
          );
        }
        throw ArgumentError('Unsupported SubtleCrypto encrypt algorithm: $name');
      }),
      'decrypt': ScriptingHostFunction.async((args) async {
        final alg = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final name = algoName(alg);
        final keyBytes = extractKeyBytes(args.length > 1 ? args[1] : null);
        final data = _coerceBytes(args.length > 2 ? args[2] : null);
        final iv = _coerceBytes(alg['iv']);
        if (name == 'AES-CBC') {
          return ScriptingEngine.createJsUint8Array(MiniAppCrypto.aesCbcDecrypt(data, keyBytes, iv));
        }
        if (name == 'AES-GCM') {
          final aad = alg['additionalData'] != null ? _coerceBytes(alg['additionalData']) : null;
          final tagBits = _toSafeInt(alg['tagLength'], fallback: 128);
          return ScriptingEngine.createJsUint8Array(
            MiniAppCrypto.aesGcmDecrypt(data, keyBytes, iv, aad: aad, tagLength: tagBits ~/ 8),
          );
        }
        throw ArgumentError('Unsupported SubtleCrypto decrypt algorithm: $name');
      }),
    };

    return <String, Object?>{
      'sha1': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return _bytesToHex(MiniAppCrypto.sha1(bytes));
      }),
      'sha256': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return _bytesToHex(MiniAppCrypto.sha256(bytes));
      }),
      'sha512': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return _bytesToHex(MiniAppCrypto.sha512(bytes));
      }),
      'hmacSha1': ScriptingHostFunction.sync((args) {
        final key = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final msg = _coerceBytes(args.length > 1 ? args[1] : '');
        return _bytesToHex(MiniAppCrypto.hmacSha1(key, msg));
      }),
      'hmacSha256': ScriptingHostFunction.sync((args) {
        final key = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final msg = _coerceBytes(args.length > 1 ? args[1] : '');
        return _bytesToHex(MiniAppCrypto.hmacSha256(key, msg));
      }),
      'hmacSha512': ScriptingHostFunction.sync((args) {
        final key = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final msg = _coerceBytes(args.length > 1 ? args[1] : '');
        return _bytesToHex(MiniAppCrypto.hmacSha512(key, msg));
      }),
      'md5': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return _bytesToHex(MiniAppCrypto.md5(bytes));
      }),
      'base64Encode': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return base64Encode(bytes);
      }),
      'base64Decode': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return utf8.decode(_safeBase64Decode(raw), allowMalformed: true);
      }),
      'randomUUID': ScriptingHostFunction.sync((_) => MiniAppCrypto.randomUuidV4()),
      'randomBytes': ScriptingHostFunction.sync((args) {
        final len = _toSafeInt(args.isNotEmpty ? args[0] : null, fallback: 16, min: 1, max: 4096);
        return MiniAppCrypto.randomBytes(len).toList();
      }),
      'getRandomValues': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return ScriptingEngine.createJsUint8Array(MiniAppCrypto.randomBytes(16));
        final target = args[0];
        if (target is Map && target['__gb_uint8__'] is List<int>) {
          final buf = target['__gb_uint8__'] as List<int>;
          if (buf.length > MiniAppCrypto.maxGetRandomValuesBytes) {
            throw RangeError(
              'QuotaExceededError: Crypto.getRandomValues byteLength (${buf.length}) exceeds maximum allowed (${MiniAppCrypto.maxGetRandomValuesBytes} bytes)',
            );
          }
          final rand = MiniAppCrypto.randomBytes(buf.length);
          for (var i = 0; i < buf.length; i++) {
            buf[i] = rand[i];
          }
          return target;
        }
        if (target is List) {
          if (target.length > MiniAppCrypto.maxGetRandomValuesBytes) {
            throw RangeError(
              'QuotaExceededError: Crypto.getRandomValues byteLength (${target.length}) exceeds maximum allowed (${MiniAppCrypto.maxGetRandomValuesBytes} bytes)',
            );
          }
          final rand = MiniAppCrypto.randomBytes(target.length);
          for (var i = 0; i < target.length; i++) {
            target[i] = rand[i];
          }
          return target;
        }
        return ScriptingEngine.createJsUint8Array(MiniAppCrypto.randomBytes(16));
      }),
      'pbkdf2': ScriptingHostFunction.sync((args) {
        final password = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final salt = _coerceBytes(args.length > 1 ? args[1] : '');
        final iterations = _parsePbkdf2Iterations(args.length > 2 ? args[2] : null, fallback: 100000);
        final keyLength = _parsePbkdf2ByteLength(args.length > 3 ? args[3] : null, fallbackBytes: 32);
        final hash = (args.length > 4 && args[4] is String) ? args[4] as String : 'SHA-256';
        return _bytesToHex(
          MiniAppCrypto.pbkdf2(password, salt, iterations: iterations, keyLength: keyLength, hash: hash),
        );
      }),
      'pbkdf2Bytes': ScriptingHostFunction.sync((args) {
        final password = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final salt = _coerceBytes(args.length > 1 ? args[1] : '');
        final iterations = _parsePbkdf2Iterations(args.length > 2 ? args[2] : null, fallback: 100000);
        final keyLength = _parsePbkdf2ByteLength(args.length > 3 ? args[3] : null, fallbackBytes: 32);
        final hash = (args.length > 4 && args[4] is String) ? args[4] as String : 'SHA-256';
        return MiniAppCrypto.pbkdf2(password, salt, iterations: iterations, keyLength: keyLength, hash: hash).toList();
      }),
      'aesCbcEncrypt': ScriptingHostFunction.sync((args) {
        final plaintext = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final key = _coerceBytes(args.length > 1 ? args[1] : '');
        final iv = args.length > 2 && args[2] != null
            ? _coerceBytes(args[2])
            : MiniAppCrypto.randomBytes(16);
        final ct = MiniAppCrypto.aesCbcEncrypt(plaintext, key, iv);
        return <String, Object?>{
          'ciphertext': ct.toList(),
          'base64': base64Encode(ct),
          'hex': _bytesToHex(ct),
          'iv': iv.toList(),
          'ivBase64': base64Encode(iv),
          'data': _makeDataObject(ct),
        };
      }),
      'aesCbcDecrypt': ScriptingHostFunction.sync((args) {
        final ctRaw = args.isNotEmpty ? args[0] : '';
        final ct = ctRaw is String ? _safeBase64Decode(ctRaw.trim()) : _coerceBytes(ctRaw);
        final key = _coerceBytes(args.length > 1 ? args[1] : '');
        final ivRaw = args.length > 2 ? args[2] : '';
        final iv = ivRaw is String && ivRaw.length != 16 ? _safeBase64Decode(ivRaw.trim(), maxBytes: 1024) : _coerceBytes(ivRaw);
        final pt = MiniAppCrypto.aesCbcDecrypt(ct, key, iv);
        return <String, Object?>{
          'plaintext': utf8.decode(pt, allowMalformed: true),
          'text': utf8.decode(pt, allowMalformed: true),
          'bytes': pt.toList(),
          'data': _makeDataObject(pt),
        };
      }),
      'aesGcmEncrypt': ScriptingHostFunction.sync((args) {
        final plaintext = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final key = _coerceBytes(args.length > 1 ? args[1] : '');
        final iv = args.length > 2 && args[2] != null
            ? _coerceBytes(args[2])
            : MiniAppCrypto.randomBytes(12);
        final aad = args.length > 3 && args[3] != null ? _coerceBytes(args[3]) : null;
        final combined = MiniAppCrypto.aesGcmEncrypt(plaintext, key, iv, aad: aad);
        final ctOnly = combined.sublist(0, combined.length - 16);
        final tag = combined.sublist(combined.length - 16);
        return <String, Object?>{
          'ciphertext': ctOnly.toList(),
          'tag': tag.toList(),
          'combined': combined.toList(),
          'base64': base64Encode(combined),
          'hex': _bytesToHex(combined),
          'iv': iv.toList(),
          'ivBase64': base64Encode(iv),
          'data': _makeDataObject(combined),
        };
      }),
      'aesGcmDecrypt': ScriptingHostFunction.sync((args) {
        final ctRaw = args.isNotEmpty ? args[0] : '';
        final combined = ctRaw is String ? _safeBase64Decode(ctRaw.trim()) : _coerceBytes(ctRaw);
        final key = _coerceBytes(args.length > 1 ? args[1] : '');
        final ivRaw = args.length > 2 ? args[2] : '';
        final iv = ivRaw is String && ivRaw.length != 12 ? _safeBase64Decode(ivRaw.trim(), maxBytes: 1024) : _coerceBytes(ivRaw);
        final aad = args.length > 3 && args[3] != null ? _coerceBytes(args[3]) : null;
        final pt = MiniAppCrypto.aesGcmDecrypt(combined, key, iv, aad: aad);
        return <String, Object?>{
          'plaintext': utf8.decode(pt, allowMalformed: true),
          'text': utf8.decode(pt, allowMalformed: true),
          'bytes': pt.toList(),
          'data': _makeDataObject(pt),
        };
      }),
      'subtle': subtleObj,
    };
  }

  Map<String, Object?> _buildDomParserApi() {
    Object? parseFromString(List<Object?> args) {
      final markup = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final mime = args.length > 1 ? args[1]?.toString().toLowerCase() ?? 'text/html' : 'text/html';
      final isXml = mime.contains('xml') && !mime.contains('xhtml');
      final doc = _MiniAppXmlDomParser.parse(markup, isXml: isXml);
      return doc.toDocumentJsObject();
    }

    return <String, Object?>{
      'parseFromString': ScriptingHostFunction.sync(parseFromString),
      '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
            'parseFromString': ScriptingHostFunction.sync(parseFromString),
          }),
    };
  }

  Map<String, Object?> _buildXmlParserApi() {
    Object? parseDoc(List<Object?> args) {
      final xml = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      return _MiniAppXmlDomParser.parse(xml, isXml: true).toDocumentJsObject();
    }

    Object? toJson(List<Object?> args) {
      final xml = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      return _MiniAppXmlDomParser.parse(xml, isXml: true).toPlainJson();
    }

    return <String, Object?>{
      'parse': ScriptingHostFunction.sync(parseDoc),
      'parseFromString': ScriptingHostFunction.sync(parseDoc),
      'toJSON': ScriptingHostFunction.sync(toJson),
      '__ctor__': ScriptingHostFunction.sync((args) {
        final initialXml = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return <String, Object?>{
          'parse': ScriptingHostFunction.sync((pArgs) {
            final xml = pArgs.isNotEmpty ? pArgs[0]?.toString() ?? '' : initialXml;
            return _MiniAppXmlDomParser.parse(xml, isXml: true).toDocumentJsObject();
          }),
          'parseFromString': ScriptingHostFunction.sync(parseDoc),
          'toJSON': ScriptingHostFunction.sync((pArgs) {
            final xml = pArgs.isNotEmpty ? pArgs[0]?.toString() ?? '' : initialXml;
            return _MiniAppXmlDomParser.parse(xml, isXml: true).toPlainJson();
          }),
        };
      }),
    };
  }

  Map<String, Object?> _makeDataObject(Uint8List bytes) {
    return <String, Object?>{
      '__gb_data__': bytes,
      'length': bytes.length,
      'byteLength': bytes.length,
      'slice': ScriptingHostFunction.sync((args) {
        final len = bytes.length;
        var s = args.isNotEmpty ? _toSafeInt(args[0], fallback: 0) : 0;
        var e = args.length > 1 ? _toSafeInt(args[1], fallback: len) : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        return _makeDataObject(Uint8List.fromList(bytes.sublist(s, e)));
      }),
      'toRawString': ScriptingHostFunction.sync(
        (_) => utf8.decode(bytes, allowMalformed: true),
      ),
      'toUTF8String': ScriptingHostFunction.sync(
        (_) => utf8.decode(bytes, allowMalformed: true),
      ),
      'toBase64String': ScriptingHostFunction.sync((_) => base64Encode(bytes)),
      'toHexString': ScriptingHostFunction.sync((_) => _bytesToHex(bytes)),
      'toBytes': ScriptingHostFunction.sync((_) => bytes.toList()),
      'toUint8Array': ScriptingHostFunction.sync((_) => ScriptingEngine.createJsUint8Array(bytes)),
    };
  }

  Map<String, Object?> _buildDataApi() {
    Object? fromStr(List<Object?> args) {
      final s = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      return _makeDataObject(Uint8List.fromList(utf8.encode(s)));
    }

    return <String, Object?>{
      'fromString': ScriptingHostFunction.sync(fromStr),
      'fromRawString': ScriptingHostFunction.sync(fromStr),
      'fromUTF8String': ScriptingHostFunction.sync(fromStr),
      'slice': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : null);
        final len = bytes.length;
        var s = args.length > 1 ? _toSafeInt(args[1], fallback: 0) : 0;
        var e = args.length > 2 ? _toSafeInt(args[2], fallback: len) : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        return _makeDataObject(Uint8List.fromList(bytes.sublist(s, e)));
      }),
      'fromBase64String': ScriptingHostFunction.sync((args) {
        final s = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final cleaned = s.contains(',') ? s.split(',').last : s;
        return _makeDataObject(_safeBase64Decode(cleaned.trim()));
      }),
      'fromHexString': ScriptingHostFunction.sync((args) {
        final hex = (args.isNotEmpty ? args[0]?.toString() ?? '' : '')
            .replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
        final out = <int>[];
        for (var i = 0; i + 1 < hex.length; i += 2) {
          out.add(int.parse(hex.substring(i, i + 2), radix: 16));
        }
        return _makeDataObject(Uint8List.fromList(out));
      }),
      'fromBytes': ScriptingHostFunction.sync((args) {
        return _makeDataObject(_coerceBytes(args.isNotEmpty ? args[0] : null));
      }),
      'fromFile': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '读取文件为 Data 对象');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _makeDataObject(await sandbox.readAsBytes(path));
      }),
      'fromFileSync': ScriptingHostFunction.sync((args) {
        if (!_isSandboxFileSyncPermitted()) {
          throw StateError('权限被拒绝：${GbMiniAppPermission.files.label} (files)');
        }
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _makeDataObject(sandbox.readAsBytesSync(path));
      }),
    };
  }

  String _resolveMiniAppSandboxLocalPath(String rawPath) {
    if (rawPath.contains('\u0000')) {
      throw ArgumentError('本地路径包含非法空字节');
    }
    for (var i = 0; i < rawPath.length; i++) {
      final code = rawPath.codeUnitAt(i);
      if (code <= 0x1F || code == 0x7F) {
        throw ArgumentError('本地路径包含非法控制字符');
      }
    }
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('本地路径不能为空');
    }
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('file:') ||
        RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed)) {
      throw ArgumentError('禁止使用 file:// 或非受控协议访问本地路径');
    }
    if (RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed) ||
        trimmed.startsWith(r'\\')) {
      throw ArgumentError('禁止访问小程序沙盒外的绝对路径');
    }

    String stripTrailingSlash(String p) {
      var s = p.replaceAll('\\', '/');
      while (s.length > 1 && s.endsWith('/')) {
        s = s.substring(0, s.length - 1);
      }
      return s;
    }

    final normRoot = stripTrailingSlash(sandbox.rootPath);
    final normalizedInput = trimmed.replaceAll('\\', '/');
    final candidate = normalizedInput.startsWith('/')
        ? _joinPaths([normalizedInput])
        : _joinPaths([normRoot, normalizedInput]);
    final normCandidate = stripTrailingSlash(candidate);

    if (normCandidate != normRoot && !normCandidate.startsWith('$normRoot/')) {
      throw ArgumentError('路径越界，禁止访问小程序沙盒外文件');
    }

    // Run through sandbox.statSync so IO platforms also enforce canonical
    // symlink-escape verification against sandbox.rootPath.
    final st = sandbox.statSync(normCandidate);
    final resolvedFromSandbox = st['path']?.toString();
    if (resolvedFromSandbox != null && resolvedFromSandbox.isNotEmpty) {
      final normResolved = stripTrailingSlash(resolvedFromSandbox);
      if (normResolved != normRoot && !normResolved.startsWith('$normRoot/')) {
        throw ArgumentError('路径解析越界，禁止访问小程序沙盒外文件');
      }
      return normResolved;
    }
    return normCandidate;
  }

  // ---------------------------------------------------------------------------
  // 10. Safari / ShareSheet / Speech / Photo / Camera / DocumentPicker / Keychain
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildSafariApi() {
    Future<bool> openUrl(List<Object?> args) async {
      await _requirePermission(GbMiniAppPermission.browser, reason: '在系统浏览器中打开链接');
      final rawUrl = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final safeUri = _validateMiniAppExternalHttpUrl(
        rawUrl,
        blockRestrictedHosts: false,
      );
      return GrassBagNativeBridge.instance.openExternalUrl(safeUri.toString());
    }

    return <String, Object?>{
      'openURL': ScriptingHostFunction.async(openUrl),
      'open': ScriptingHostFunction.async(openUrl),
      'present': ScriptingHostFunction.async(openUrl),
    };
  }

  Map<String, Object?> _buildShareSheetApi() {
    return <String, Object?>{
      'presentText': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.share, reason: '分享文本内容');
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (text.isEmpty) return false;
        if (GrassBagNativeBridge.instance.hasNativeChannel) {
          await GrassBagNativeBridge.instance.shareText(text);
        } else {
          try {
            await Clipboard.setData(ClipboardData(text: text));
            _emitToast('已复制到剪贴板以便分享', ToastTone.ok);
          } catch (_) {
            _emitToast('剪贴板写入受限，请手动复制分享', ToastTone.warn);
            return false;
          }
        }
        return true;
      }),
      'presentURL': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.share, reason: '分享链接');
        final rawUrl = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (hasMiniAppUnsafeUrlCharacters(rawUrl)) {
          throw ArgumentError('链接包含非法控制字符或反斜杠');
        }
        if (rawUrl.trim().isEmpty) return false;
        final safeUri = _validateMiniAppExternalHttpUrl(
          rawUrl,
          blockRestrictedHosts: true,
        );
        final normalizedUrl = safeUri.toString();
        if (GrassBagNativeBridge.instance.hasNativeChannel) {
          await GrassBagNativeBridge.instance.shareText(normalizedUrl);
        } else {
          try {
            await Clipboard.setData(ClipboardData(text: normalizedUrl));
            _emitToast('已复制链接到剪贴板以便分享', ToastTone.ok);
          } catch (_) {
            _emitToast('剪贴板写入受限，请手动复制分享', ToastTone.warn);
            return false;
          }
        }
        return true;
      }),
      'presentFile': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.share, reason: '导出并分享文件');
        final name = args.isNotEmpty ? args[0]?.toString() ?? 'export.txt' : 'export.txt';
        final text = args.length > 1 ? args[1]?.toString() ?? '' : '';
        return GrassBagNativeBridge.instance.shareTextFile(text: text, filename: name);
      }),
    };
  }

  Map<String, Object?> _buildSpeechApi() {
    return <String, Object?>{
      'speak': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.speech, reason: '使用系统 TTS 朗读文本');
        final text = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (text.isEmpty) return false;
        final ok = await GrassBagNativeBridge.instance.speakTts(
          text,
          utteranceId: 'miniapp-${package.id}',
        );
        if (!ok) {
          _emitToast('语音朗读（当前平台模拟）：$text', ToastTone.info);
        }
        return ok;
      }),
      'stop': ScriptingHostFunction.async((_) async {
        await GrassBagNativeBridge.instance.stopTts();
        return true;
      }),
      'startListening': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.speech, reason: '启用麦克风语音听写');
        final locale = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final res = await GrassBagNativeBridge.instance.startSpeechListening(locale: locale);
        return <String, Object?>{'ok': res.ok, 'error': res.error};
      }),
      'stopListening': ScriptingHostFunction.async((_) async {
        await GrassBagNativeBridge.instance.stopSpeechListening();
        return true;
      }),
    };
  }

  Map<String, Object?> _buildPhotoApi() {
    return <String, Object?>{
      'pickPhotos': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.media, reason: '从相册选择照片');
        final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: 'image/*');
        if (picked == null) return const <Object?>[];
        if (picked.error != null) throw StateError(picked.error!);
        return <Object?>[
          <String, Object?>{
            'name': picked.name,
            'mimeType': picked.mimeType,
            'size': picked.size,
            'base64': base64Encode(picked.bytes),
          },
        ];
      }),
      'saveImage': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.media, reason: '保存图片到系统相册');
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : null);
        final name = args.length > 1 ? args[1]?.toString() ?? 'image.png' : 'image.png';
        final res = await GrassBagNativeBridge.instance.saveImageBytes(
          bytes: bytes,
          filename: name,
        );
        return <String, Object?>{
          'ok': res.ok,
          'location': res.location,
          'error': res.error,
        };
      }),
    };
  }

  Map<String, Object?> _buildCameraApi() {
    return <String, Object?>{
      'takePhoto': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.camera, reason: '调起系统相机拍照');
        final picked = await GrassBagNativeBridge.instance.takePhotoAttachment();
        if (picked == null) return null;
        if (picked.error != null) throw StateError(picked.error!);
        return <String, Object?>{
          'name': picked.name,
          'mimeType': picked.mimeType,
          'size': picked.size,
          'base64': base64Encode(picked.bytes),
        };
      }),
      'decodeQrBase64': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.camera, reason: '识别图片中的二维码');
        final raw = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (raw.isEmpty) return null;
        return GrassBagNativeBridge.instance.decodeQrImageBytes(_safeBase64Decode(raw));
      }),
    };
  }

  Map<String, Object?> _buildDocumentPickerApi() {
    return <String, Object?>{
      'pickFiles': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '选择本地文档');
        final mime = args.isNotEmpty ? args[0]?.toString() ?? '*/*' : '*/*';
        final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: mime);
        if (picked == null) return const <Object?>[];
        if (picked.error != null) throw StateError(picked.error!);
        final isText = picked.mimeType.startsWith('text/') ||
            picked.name.endsWith('.json') ||
            picked.name.endsWith('.md') ||
            picked.name.endsWith('.tsx') ||
            picked.name.endsWith('.ts') ||
            picked.name.endsWith('.js');
        return <Object?>[
          <String, Object?>{
            'name': picked.name,
            'mimeType': picked.mimeType,
            'size': picked.size,
            if (isText) 'text': utf8.decode(picked.bytes, allowMalformed: true),
            'base64': base64Encode(picked.bytes),
          },
        ];
      }),
      'pickFileBookmark': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '选择并收藏本地文件书签');
        final bookmarkName = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: '*/*');
        if (picked == null || picked.bytes.isEmpty) return null;
        final safeName = picked.name.isNotEmpty ? picked.name : 'picked_${DateTime.now().millisecondsSinceEpoch}';
        final dstPath = '${sandbox.documentsPath}/bookmarks/$safeName';
        await sandbox.writeAsBytes(dstPath, picked.bytes);
        final key = bookmarkName.isNotEmpty ? bookmarkName : safeName;
        final raw = _kvCache['__gb_file_bookmarks__'];
        final next = raw is Map ? Map<String, Object?>.from(raw) : <String, Object?>{};
        next[key] = dstPath;
        _kvCache['__gb_file_bookmarks__'] = next;
        _scheduleKvPersist();
        return <String, Object?>{'name': key, 'path': dstPath, 'fileName': safeName};
      }),
    };
  }

  Map<String, Object?> _buildKeychainApi() {
    // Official Scripting `Keychain` API is synchronous and strictly isolated per script:
    // `Keychain.get(key): string | null`, `set(key, val): boolean`, `remove(key): boolean`,
    // `contains(key): boolean`. Also compatible with `await Keychain.get(...)`.
    bool allowed() {
      if (_disposed || validationOnly || homeShortcut) return false;
      return GbMiniAppPermissionManager.instance.isEffectiveGranted(
        package.id,
        GbMiniAppPermission.keychain,
      );
    }

    void persistKeychain() {
      _enqueueKeychainPersist(Map<String, String>.from(_keychainCache));
    }

    return <String, Object?>{
      'get': ScriptingHostFunction.sync((args) {
        if (!allowed()) return null;
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (k.isEmpty) return null;
        return _keychainCache[k];
      }),
      'set': ScriptingHostFunction.sync((args) {
        if (!allowed()) return false;
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final v = args.length > 1 ? args[1]?.toString() ?? '' : '';
        if (k.isEmpty) return false;
        _keychainCache[k] = v;
        if (_keychainHydrateFailed) {
          _keychainPendingSets[k] = v;
          _keychainPendingRemovals.remove(k);
        }
        persistKeychain();
        return true;
      }),
      'remove': ScriptingHostFunction.sync((args) {
        if (!allowed()) return false;
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (k.isEmpty) return false;
        final removed = _keychainCache.remove(k) != null;
        if (_keychainHydrateFailed) {
          _keychainPendingRemovals.add(k);
          _keychainPendingSets.remove(k);
          persistKeychain();
          return true;
        }
        if (removed) persistKeychain();
        return removed;
      }),
      'contains': ScriptingHostFunction.sync((args) {
        if (!allowed()) return false;
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return k.isNotEmpty && _keychainCache.containsKey(k);
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 11. Script / Navigation / Widget (Core Scripting Lifecycle APIs)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildScriptApi(ScriptingEngine engine) {
    final resumeListeners = <ScriptingCallable>[];
    final errorListeners = <ScriptingCallable>[];
    final invocationId = MiniAppCrypto.randomUuidV4();
    return <String, Object?>{
      'name': package.name,
      'id': package.id,
      'version': package.version,
      'directory': sandbox.rootPath,
      'env': engine.isWidgetMode ? 'widget' : 'index',
      'widgetParameter': '',
      'invocation': <String, Object?>{
        'id': invocationId,
        'source': 'other',
        'caller': null,
      },
      'runtimeEnv': <String, Object?>{
        'runtime': 'grassbag',
        'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
        'protocolVersion': kGbUiProtocolVersion,
      },
      'metadata': <String, Object?>{
        'id': package.id,
        'name': package.name,
        'description': package.subtitle,
        'version': package.version,
        'author': package.author,
        'icon': package.icon,
        'color': package.accent,
        ...package.scriptingMeta,
      },
      'queryParameters': const <String, Object?>{},
      'onResume': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args.first is ScriptingCallable) {
          final cb = args.first as ScriptingCallable;
          resumeListeners.add(cb);
          return ScriptingHostFunction.sync((_) {
            resumeListeners.remove(cb);
            return null;
          });
        }
        return ScriptingHostFunction.sync((_) => null);
      }),
      'onError': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args.first is ScriptingCallable) {
          final cb = args.first as ScriptingCallable;
          errorListeners.add(cb);
          return ScriptingHostFunction.sync((_) {
            errorListeners.remove(cb);
            return null;
          });
        }
        return ScriptingHostFunction.sync((_) => null);
      }),
      'onHomeTabEvent': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'removeHomeTabEventListener': ScriptingHostFunction.sync((_) => null),
      'onMinimize': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'onBackground': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
      'supportsMinimization': ScriptingHostFunction.sync((_) => true),
      'enableMinimize': ScriptingHostFunction.sync((_) => true),
      'hasFullAccess': ScriptingHostFunction.sync((_) => true),
      'requestAccess': ScriptingHostFunction.async((_) async => true),
      'requestFullAccess': ScriptingHostFunction.async((_) async => true),
      'run': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final target = opts['name']?.toString() ?? (args.isNotEmpty ? args[0]?.toString() ?? '' : '');
        engine.logConsole('info', ['Script.run("$target")']);
        return null;
      }),
      'reload': ScriptingHostFunction.async((_) async {
        await engine.start();
        return true;
      }),
      'supports': ScriptingHostFunction.sync((args) {
        final cap = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').trim().toLowerCase();
        if (GbMiniAppPermission.fromId(cap) != null) return true;
        return const <String>{
          'network',
          'zip',
          'archive',
          'jwt',
          'qrcode',
          'localauth',
          'l10n',
          'dateformatter',
          'webscraper',
          'database',
          'sqlite',
          'widget',
          'controlwidget',
          'liveactivity',
          'assistant',
          'calendar',
          'reminder',
          'reminders',
          'contacts',
          'location',
          'health',
          'shortcut',
          'shortcuts',
          'quicklook',
          'uiimage',
          'webview',
          'webviewcontroller',
          'backgroundkeeper',
          'appintent',
          'appintentmanager',
          'customkeyboard',
          'headers',
          'formdata',
          'observable',
          'websocket',
          'canvas',
          'table',
          'audioplayer',
          'glasseffect',
          'modifiers',
          'path2d',
          'editor',
        }.contains(cap);
      }),
      'createWidget': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) {
          engine.presentWidget(raw);
        }
        return raw;
      }),
      'present': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) return engine.presentElement(raw);
        if (raw is ScriptingCallable) {
          return engine.presentElement(ScriptingVNode(tag: 'Presented', componentFn: raw));
        }
        return null;
      }),
      'createRunURLScheme': ScriptingHostFunction.sync(_runUrl),
      'createRunSingleURLScheme': ScriptingHostFunction.sync((args) => _runUrl(args,single:true)),
      'createOpenURLScheme': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString() ?? package.name : package.name;
        return Uri(scheme: 'scripting', host: 'open', path: '/$name').toString();
      }),
      'createDocumentationURLScheme': ScriptingHostFunction.sync((args) {
        final title = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return Uri(
          scheme: 'scripting',
          host: 'documentation',
          queryParameters: title.isEmpty ? null : {'title': title},
        ).toString();
      }),
      'createImportScriptsURLScheme': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0] : const <Object?>[];
        final urls = raw is List ? raw.map((e) => e.toString()).toList() : <String>[raw.toString()];
        return Uri(
          scheme: 'scripting',
          host: 'import_scripts',
          queryParameters: {'urls': jsonEncode(urls)},
        ).toString();
      }),
      'exit': ScriptingHostFunction.sync((args) {
        engine.requestExit(args.isNotEmpty ? args[0] : null);
        return null;
      }),
    };
  }

  Map<String, Object?> _buildNavigationApi(ScriptingEngine engine) {
    return <String, Object?>{
      'present': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) {
          return engine.presentElement(raw);
        }
        if (raw is ScriptingCallable) {
          return engine.presentElement(ScriptingVNode(tag: 'Presented', componentFn: raw));
        }
        if (raw is Map && (raw['element'] is ScriptingVNode || raw['element'] is ScriptingCallable)) {
          final sheet = raw['modalPresentationStyle']?.toString().toLowerCase() == 'sheet' ||
              raw['isSheet'] == true ||
              raw['asSheet'] == true;
          final elem = raw['element'];
          final vnode = elem is ScriptingVNode
              ? elem
              : ScriptingVNode(tag: 'Presented', componentFn: elem as ScriptingCallable);
          return engine.presentElement(
            vnode,
            title: raw['title']?.toString(),
            asSheet: sheet,
          );
        }
        return null;
      }),
      'dismiss': ScriptingHostFunction.sync((args) {
        engine.dismissPresented(args.isNotEmpty ? args[0] : null);
        return null;
      }),
      'useDismiss': ScriptingHostFunction.sync((_) {
        return ScriptingHostFunction.sync((args) {
          engine.dismissPresented(args.isNotEmpty ? args[0] : null);
          return null;
        });
      }),
    };
  }

  Map<String, Object?> _buildWidgetApi(ScriptingEngine engine) {
    Object? presentFn(List<Object?> args) {
      final raw = args.isNotEmpty ? args[0] : null;
      if (raw is ScriptingVNode) {
        engine.presentWidget(raw);
      }
      return null;
    }

    return <String, Object?>{
      'present': ScriptingHostFunction.sync(presentFn),
      'preview': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) {
          engine.presentWidget(raw);
        }
        return null;
      }),
      'family': 'systemMedium',
      'parameter': '',
      'displaySize': const <String, Object?>{'width': 336.0, 'height': 166.0},
      'isTransparentMode': false,
      'isBlurMode': false,
      'isTransparentBackground': false,
      'openApp': ScriptingHostFunction.sync((_) => true),
      'reloadAll': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
      'reloadUserWidgets': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
      'reloadTestWidgets': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 11b. Network / Zip / Database (SQLite-style) / LiveActivity / Calendar /
  //      Reminder / AudioPlayer / Assistant
  // ---------------------------------------------------------------------------

  Map<String, Object?> _buildNetworkApi() {
    return <String, Object?>{
      'isConnected': true,
      'getLocalIps': ScriptingHostFunction.async((_) async {
        final ips = await GrassBagNativeBridge.instance.getLocalDeviceIps();
        return ips.cast<Object?>().toList();
      }),
      'status': ScriptingHostFunction.async((_) async {
        final ips = await GrassBagNativeBridge.instance.getLocalDeviceIps();
        return <String, Object?>{
          'connected': true,
          'localIps': ips.cast<Object?>().toList(),
          'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
        };
      }),
    };
  }

  Uint8List _coerceZipInput(Object? raw) {
    if (raw == null) return Uint8List(0);
    if (raw is String) {
      try {
        return _safeBase64Decode(raw.trim(), maxBytes: _maxZipExtractTotalBytes);
      } on RangeError {
        rethrow;
      } catch (_) {
        return _coerceBytes(raw);
      }
    }
    return _coerceBytes(raw);
  }

  Map<String, Object?> _buildZipApi() {
    return <String, Object?>{
      'archive': ScriptingHostFunction.sync((args) {
        final rawMap = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        if (rawMap.length > _maxArchiveEntries) {
          throw StateError('Zip.archive 归档条目数超过安全上限 ($_maxArchiveEntries)');
        }
        final files = <String, Uint8List>{};
        var totalBytes = 0;
        rawMap.forEach((k, v) {
          if (files.length >= _maxArchiveEntries) {
            throw StateError('Zip.archive 归档条目数超过安全上限 ($_maxArchiveEntries)');
          }
          final safeName = _validateSafeArchiveEntryPath(k?.toString() ?? '');
          final entryBytes = _coerceBytes(v, maxBytes: _maxArchiveSingleEntryBytes);
          if (entryBytes.length > _maxArchiveSingleEntryBytes) {
            throw StateError(
              'Zip.archive 单条目字节超过安全上限 ($_maxArchiveSingleEntryBytes bytes)',
            );
          }
          totalBytes += entryBytes.length;
          if (totalBytes > _maxZipExtractTotalBytes) {
            throw StateError(
              'Zip.archive 归档总字节超过安全上限 ($_maxZipExtractTotalBytes bytes)',
            );
          }
          files[safeName] = entryBytes;
        });
        final zipBytes = ScriptingPackageImporter.buildStoredZip(files);
        return _makeDataObject(zipBytes);
      }),
      'list': ScriptingHostFunction.sync((args) {
        final bytes = _coerceZipInput(args.isNotEmpty ? args[0] : null);
        if (bytes.isEmpty) return const <Object?>[];
        final listing = parseArchiveBytes(bytes, filename: 'archive.zip');
        return <Object?>[
          for (final entry in listing.entries)
            <String, Object?>{
              'name': entry.path,
              'size': entry.size,
              'compressedSize': entry.compressedSize,
              'isDirectory': entry.isDir,
            },
        ];
      }),
      'extract': ScriptingHostFunction.sync((args) {
        final bytes = _coerceZipInput(args.isNotEmpty ? args[0] : null);
        if (bytes.isEmpty) return <String, Object?>{};
        final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
        final maxTotalBytes = _toSafeInt(
          opts['maxTotalBytes'],
          fallback: _maxZipExtractTotalBytes,
          min: 1,
          max: _maxZipExtractTotalBytes,
        );
        final maxEntries = _toSafeInt(
          opts['maxEntries'],
          fallback: _maxArchiveEntries,
          min: 1,
          max: _maxArchiveEntries,
        );
        final listing = parseArchiveBytes(bytes, filename: 'archive.zip');
        if (listing.entries.length > maxEntries) {
          throw StateError('ZIP 归档条目数 (${listing.entries.length}) 超过安全上限 ($maxEntries)');
        }
        final out = <String, Object?>{};
        var totalExtractedBytes = 0;
        for (final entry in listing.entries) {
          if (entry.isDir) continue;
          final safeEntryPath = _validateSafeArchiveEntryPath(entry.path);
          final remaining = maxTotalBytes - totalExtractedBytes;
          if (entry.size > remaining) {
            throw StateError('ZIP 解压累计字节超过安全上限 ($maxTotalBytes bytes)');
          }
          final content = extractArchiveEntryBytes(
            bytes,
            safeEntryPath,
            filename: 'archive.zip',
            maxBytes: remaining,
          );
          if (content == null) {
            throw StateError('ZIP 条目解压失败或超过安全字节上限: $safeEntryPath');
          }
          totalExtractedBytes += content.length;
          if (totalExtractedBytes > maxTotalBytes) {
            throw StateError('ZIP 解压累计字节超过安全上限 ($maxTotalBytes bytes)');
          }
          out[safeEntryPath] = utf8.decode(content, allowMalformed: true);
        }
        return out;
      }),
    };
  }

  Map<String, dynamic>? _peekDbStore() {
    final existing = _kvCache['__gb_db__'];
    if (existing is Map<String, dynamic>) {
      return existing;
    }
    if (existing is Map) {
      return existing.map((k, v) => MapEntry(k.toString(), v));
    }
    return null;
  }

  Map<String, dynamic> _ensureDbStore() {
    final existing = _kvCache['__gb_db__'];
    if (existing is Map) {
      final typed = existing.map((k, v) => MapEntry(k.toString(), v));
      _kvCache['__gb_db__'] = typed;
      return typed;
    }
    final fresh = <String, dynamic>{};
    _kvCache['__gb_db__'] = fresh;
    return fresh;
  }

  List<Map<String, dynamic>>? _peekDbTable(String table) {
    final db = _peekDbStore();
    if (db == null) return null;
    final raw = db[table];
    if (raw is! List) return null;
    return <Map<String, dynamic>>[
      for (final r in raw)
        if (r is Map) r.map((k, v) => MapEntry(k.toString(), v)),
    ];
  }

  List<Map<String, dynamic>> _ensureDbTable(String table) {
    final db = _ensureDbStore();
    final raw = db[table];
    if (raw is List) {
      final rows = <Map<String, dynamic>>[
        for (final r in raw)
          if (r is Map) r.map((k, v) => MapEntry(k.toString(), v)),
      ];
      db[table] = rows;
      return rows;
    }
    final fresh = <Map<String, dynamic>>[];
    db[table] = fresh;
    return fresh;
  }

  bool _matchesFilter(Map<String, dynamic> row, Object? filter) {
    if (filter == null) return true;
    if (filter is ScriptingCallable) {
      final res = filter.callSync([_cloneJsonSafe(row)]);
      return res == true || (res is num && res != 0) || (res is String && res.isNotEmpty);
    }
    if (filter is String) {
      return row['id']?.toString() == filter;
    }
    if (filter is Map) {
      for (final e in filter.entries) {
        if (row[e.key.toString()] != e.value) return false;
      }
      return true;
    }
    return false;
  }

  Map<String, Object?> _buildDatabaseTableHandle(String tableName) {
    return <String, Object?>{
      'name': tableName,
      'insert': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
        if (_isReservedInternalDbKey(tableName)) return null;
        final rawRow = args.isNotEmpty && args[0] is Map
            ? Map<String, dynamic>.from(_cloneJsonSafe(args[0]) as Map)
            : <String, dynamic>{};
        rawRow.putIfAbsent('id', () => MiniAppCrypto.randomUuidV4());
        rawRow.putIfAbsent('createdAt', () => DateTime.now().millisecondsSinceEpoch);
        final rows = _ensureDbTable(tableName);
        rows.add(rawRow);
        _scheduleKvPersist();
        return _cloneJsonSafe(rawRow);
      }),
      'all': ScriptingHostFunction.sync((_) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <Object?>[];
        final rows = _peekDbTable(tableName);
        if (rows == null) return const <Object?>[];
        return <Object?>[for (final r in rows) _cloneJsonSafe(r)];
      }),
      'find': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <Object?>[];
        final filter = args.isNotEmpty ? args[0] : null;
        final rows = _peekDbTable(tableName);
        if (rows == null) return const <Object?>[];
        return <Object?>[
          for (final r in rows)
            if (_matchesFilter(r, filter)) _cloneJsonSafe(r),
        ];
      }),
      'findOne': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
        final filter = args.isNotEmpty ? args[0] : null;
        final rows = _peekDbTable(tableName);
        if (rows == null) return null;
        for (final r in rows) {
          if (_matchesFilter(r, filter)) return _cloneJsonSafe(r);
        }
        return null;
      }),
      'update': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage) || args.length < 2) return 0;
        if (_peekDbTable(tableName) == null) return 0;
        final filter = args[0];
        final patch = args[1] is Map ? _cloneJsonSafe(args[1]) as Map : const <String, dynamic>{};
        final rows = _ensureDbTable(tableName);
        var updated = 0;
        for (final r in rows) {
          if (_matchesFilter(r, filter)) {
            patch.forEach((k, v) => r[k.toString()] = v);
            r['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
            updated++;
          }
        }
        if (updated > 0) _scheduleKvPersist();
        return updated;
      }),
      'remove': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage) || args.isEmpty) return 0;
        if (_peekDbTable(tableName) == null) return 0;
        final filter = args[0];
        final rows = _ensureDbTable(tableName);
        final before = rows.length;
        rows.removeWhere((r) => _matchesFilter(r, filter));
        final removed = before - rows.length;
        if (removed > 0) _scheduleKvPersist();
        return removed;
      }),
      'count': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return 0;
        final rows = _peekDbTable(tableName);
        if (rows == null) return 0;
        if (args.isEmpty) return rows.length;
        return rows.where((r) => _matchesFilter(r, args[0])).length;
      }),
      'clear': ScriptingHostFunction.sync((_) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
        if (_isReservedInternalDbKey(tableName)) return false;
        final db = _peekDbStore();
        if (db == null || !db.containsKey(tableName)) return true;
        _ensureDbTable(tableName).clear();
        _scheduleKvPersist();
        return true;
      }),
    };
  }

  _MiniAppSqlEngine _getSqlEngine([String dbName = 'default']) {
    final clean = dbName.trim().isEmpty ? 'default' : dbName.trim();
    final existing = _sqlEngines[clean];
    if (existing != null) return existing;
    if (_sqlEngines.length >= maxOpenSqlDatabases) {
      throw StateError('同时打开的数据库数量已达上限 ($maxOpenSqlDatabases)，请先 close() 不再使用的数据库');
    }
    final safeName = clean.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final dbPath = _joinPaths([sandbox.documentsPath, '_db', '$safeName.sqlite.json']);
    final engine = _MiniAppSqlEngine(
      name: clean,
      loadPersisted: () {
        try {
          if (sandbox.existsSync(dbPath)) {
            final raw = sandbox.readAsStringSync(dbPath);
            if (raw.trim().isNotEmpty) {
              final decoded = jsonDecode(raw);
              if (decoded is Map<String, dynamic>) return decoded;
            }
          }
        } catch (_) {}
        final store = _peekDbStore();
        final kvState = store?['__sql_$safeName'];
        if (kvState is Map) {
          return Map<String, dynamic>.from(kvState);
        }
        return null;
      },
      savePersisted: (snapshot) {
        final store = _ensureDbStore();
        store['__sql_$safeName'] = snapshot;
        _scheduleKvPersist();
        try {
          sandbox.writeAsStringSync(dbPath, jsonEncode(snapshot));
        } catch (_) {}
      },
    );
    _sqlEngines[clean] = engine;
    return engine;
  }

  Map<String, Object?> _buildSqlConnectionHandle(String name) {
    final cleanName = name.trim().isEmpty ? 'default' : name.trim();
    _MiniAppSqlEngine getSql() => _getSqlEngine(cleanName);
    final tableHandle = _buildDatabaseTableHandle(name);

    List<Object?> extractParams(List<Object?> args, int startIdx) {
      if (args.length <= startIdx) return const <Object?>[];
      if (args.length == startIdx + 1 && args[startIdx] is List) {
        return List<Object?>.from(args[startIdx] as List);
      }
      return args.sublist(startIdx);
    }

    Object? execSql(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) {
        throw StateError('权限被拒绝：本地键值存储 (storage)');
      }
      final statement = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final params = extractParams(args, 1);
      return getSql().execute(statement, params);
    }

    List<Object?> querySql(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <Object?>[];
      final statement = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final params = extractParams(args, 1);
      return getSql().query(statement, params);
    }

    late final Map<String, Object?> handle;
    handle = <String, Object?>{
      ...tableHandle,
      'execute': ScriptingHostFunction.sync(execSql),
      'exec': ScriptingHostFunction.sync(execSql),
      'run': ScriptingHostFunction.sync(execSql),
      'query': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return const <Object?>[];
        final first = args[0]?.toString().trim() ?? '';
        if (_MiniAppSqlEngine.looksLikeSql(first)) {
          return querySql(args);
        }
        return (tableHandle['find'] as ScriptingCallable).callSync(args);
      }),
      'get': ScriptingHostFunction.sync((args) {
        final rows = querySql(args);
        return rows.isNotEmpty ? rows.first : null;
      }),
      'queryOne': ScriptingHostFunction.sync((args) {
        final rows = querySql(args);
        return rows.isNotEmpty ? rows.first : null;
      }),
      'all': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is String && _MiniAppSqlEngine.looksLikeSql(args[0] as String)) {
          return querySql(args);
        }
        return (tableHandle['all'] as ScriptingCallable).callSync(const []);
      }),
      'transaction': ScriptingHostFunction.async((args) async {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) {
          throw StateError('权限被拒绝：本地键值存储 (storage)');
        }
        final fn = args.isNotEmpty && args[0] is ScriptingCallable
            ? args[0] as ScriptingCallable
            : null;
        if (fn == null) return null;
        final sql = getSql();
        return sql.runTransaction(() async {
          final res = await fn.callAsync([handle]);
          return res is ScriptingPromise ? await res.future : res;
        });
      }),
      'tables': ScriptingHostFunction.sync((_) {
        final store = _peekDbStore();
        final set = <String>{
          if (store != null) ...store.keys.where((k) => !k.startsWith('__sql_')),
          ...getSql().tableNames,
        };
        return set.toList();
      }),
      'close': ScriptingHostFunction.sync((_) {
        final existing = _sqlEngines.remove(cleanName);
        if (existing != null) {
          existing.abortActiveManualTransaction();
          final safeName = cleanName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
          final hasPersistedSql = _peekDbStore()?.containsKey('__sql_$safeName') == true;
          if (existing.tableNames.isNotEmpty || hasPersistedSql) {
            existing.persist();
          }
        }
        return true;
      }),
    };
    return handle;
  }

  Map<String, Object?> _buildDatabaseApi() {
    Map<String, Object?>? defaultConnCache;
    Map<String, Object?> getDefaultConn() =>
        defaultConnCache ??= _buildSqlConnectionHandle('default');

    return <String, Object?>{
      'open': ScriptingHostFunction.sync((args) {
        final name = (args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '');
        final clean = name.isNotEmpty ? name : 'default';
        _getSqlEngine(clean);
        return _buildSqlConnectionHandle(clean);
      }),
      'tables': ScriptingHostFunction.sync((_) {
        final store = _peekDbStore();
        final sql = _getSqlEngine('default');
        final set = <String>{
          if (store != null) ...store.keys.where((k) => !k.startsWith('__sql_')),
          ...sql.tableNames,
        };
        return set.toList();
      }),
      'drop': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (name.isEmpty || _isReservedInternalDbKey(name)) return false;
        final existingStore = _peekDbStore();
        var removedKv = false;
        if (existingStore != null && existingStore.containsKey(name)) {
          removedKv = _ensureDbStore().remove(name) != null;
        }
        final removedSql = _getSqlEngine('default').dropTableIfExists(name);
        if (removedKv) _scheduleKvPersist();
        return removedKv || removedSql;
      }),
      'insert': ScriptingHostFunction.sync((args) {
        if (args.length < 2) return null;
        final h = _buildDatabaseTableHandle(args[0]?.toString() ?? 'default');
        return (h['insert'] as ScriptingCallable).callSync([args[1]]);
      }),
      'query': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return const <Object?>[];
        final first = args[0]?.toString().trim() ?? '';
        if (_MiniAppSqlEngine.looksLikeSql(first)) {
          return (getDefaultConn()['query'] as ScriptingCallable).callSync(args);
        }
        final h = _buildDatabaseTableHandle(first.isNotEmpty ? first : 'default');
        return (h['find'] as ScriptingCallable).callSync(args.length > 1 ? [args[1]] : const []);
      }),
      'execute': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['execute'] as ScriptingCallable).callSync(args);
      }),
      'exec': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['exec'] as ScriptingCallable).callSync(args);
      }),
      'run': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['run'] as ScriptingCallable).callSync(args);
      }),
      'get': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['get'] as ScriptingCallable).callSync(args);
      }),
      'queryOne': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['queryOne'] as ScriptingCallable).callSync(args);
      }),
      'all': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is String && _MiniAppSqlEngine.looksLikeSql(args[0] as String)) {
          return (getDefaultConn()['query'] as ScriptingCallable).callSync(args);
        }
        if (args.isNotEmpty) {
          final h = _buildDatabaseTableHandle(args[0]?.toString() ?? 'default');
          return (h['all'] as ScriptingCallable).callSync(const []);
        }
        return const <Object?>[];
      }),
      'transaction': ScriptingHostFunction.async((args) async {
        final fn = getDefaultConn()['transaction'] as ScriptingCallable;
        final res = await fn.callAsync(args);
        return res is ScriptingPromise ? await res.future : res;
      }),
      'close': ScriptingHostFunction.sync((args) {
        return (getDefaultConn()['close'] as ScriptingCallable).callSync(args);
      }),
    };
  }

  Map<String, Object?> _buildLiveActivityApi(ScriptingEngine engine) {
    return <String, Object?>{
      'register': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString() ?? 'LiveActivity' : 'LiveActivity';
        final builder = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        Map<String, Object?>? currentState;
        String? activeId;

        Map<String, Object?> makeHandle(String id, Map<String, Object?> record) {
          return <String, Object?>{
            'id': id,
            'name': name,
            'state': currentState,
            'update': ScriptingHostFunction.async((uArgs) async {
              final next = uArgs.isNotEmpty && uArgs[0] is Map
                  ? Map<String, Object?>.from(uArgs[0] as Map)
                  : <String, Object?>{};
              currentState = next;
              record['state'] = next;
              record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
              if (builder != null) {
                final vnode = builder.callSync([next]);
                if (vnode is ScriptingVNode) record['vnode'] = vnode;
              }
              engine.triggerRerender();
              return true;
            }),
            'end': ScriptingHostFunction.async((_) async {
              _liveActivities.remove(id);
              record['active'] = false;
              engine.triggerRerender();
              return true;
            }),
          };
        }

        Map<String, Object?> createInstance() {
          Map<String, Object?>? instState;
          String? instId;
          final updateListeners = <ScriptingCallable>[];
          final stateListeners = <ScriptingCallable>[];
          late final Map<String, Object?> inst;

          inst = <String, Object?>{
            'id': instId,
            'name': name,
            'state': instState,
            'activityState': 'inactive',
            'start': ScriptingHostFunction.async((sArgs) async {
              final state = sArgs.isNotEmpty && sArgs[0] is Map
                  ? Map<String, Object?>.from(sArgs[0] as Map)
                  : <String, Object?>{};
              instState = state;
              currentState = state;
              instId = 'la-$name-${DateTime.now().millisecondsSinceEpoch}';
              activeId = instId;
              inst['id'] = instId;
              inst['state'] = state;
              inst['activityState'] = 'active';
              final record = <String, Object?>{
                'id': instId,
                'name': name,
                'active': true,
                'state': state,
                'startedAt': DateTime.now().millisecondsSinceEpoch,
              };
              _liveActivities[instId!] = record;
              if (builder != null) {
                final vnode = builder.callSync([state]);
                if (vnode is ScriptingVNode) record['vnode'] = vnode;
              }
              for (final cb in List<ScriptingCallable>.of(stateListeners)) {
                cb.callSync(['active']);
              }
              engine.triggerRerender();
              return true;
            }),
            'update': ScriptingHostFunction.async((uArgs) async {
              final next = uArgs.isNotEmpty && uArgs[0] is Map
                  ? Map<String, Object?>.from(uArgs[0] as Map)
                  : <String, Object?>{};
              instState = next;
              currentState = next;
              inst['state'] = next;
              final id = instId;
              if (id != null && _liveActivities.containsKey(id)) {
                final record = _liveActivities[id]!;
                record['state'] = next;
                record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
                if (builder != null) {
                  final vnode = builder.callSync([next]);
                  if (vnode is ScriptingVNode) record['vnode'] = vnode;
                }
              }
              for (final cb in List<ScriptingCallable>.of(updateListeners)) {
                cb.callSync([next]);
              }
              engine.triggerRerender();
              return true;
            }),
            'end': ScriptingHostFunction.async((eArgs) async {
              if (eArgs.isNotEmpty && eArgs[0] is Map) {
                instState = Map<String, Object?>.from(eArgs[0] as Map);
                inst['state'] = instState;
              }
              final id = instId;
              if (id != null) {
                final record = _liveActivities.remove(id);
                if (record != null) record['active'] = false;
              }
              inst['activityState'] = 'ended';
              for (final cb in List<ScriptingCallable>.of(stateListeners)) {
                cb.callSync(['ended']);
              }
              engine.triggerRerender();
              return true;
            }),
            'getState': ScriptingHostFunction.sync((_) => instState),
            'addUpdateListener': ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty && a.first is ScriptingCallable) {
                updateListeners.add(a.first as ScriptingCallable);
              }
              return null;
            }),
            'removeUpdateListener': ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty) updateListeners.remove(a.first);
              return null;
            }),
            'addActivityStateListener': ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty && a.first is ScriptingCallable) {
                stateListeners.add(a.first as ScriptingCallable);
              }
              return null;
            }),
            'removeActivityStateListener': ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty) stateListeners.remove(a.first);
              return null;
            }),
            'preview': ScriptingHostFunction.sync((pArgs) {
              final state = pArgs.isNotEmpty && pArgs[0] is Map
                  ? Map<String, Object?>.from(pArgs[0] as Map)
                  : (instState ?? currentState ?? <String, Object?>{});
              return builder?.callSync([state]);
            }),
          };
          return inst;
        }

        return <String, Object?>{
          'name': name,
          '__call__': ScriptingHostFunction.sync((_) => createInstance()),
          'start': ScriptingHostFunction.async((sArgs) async {
            final state = sArgs.isNotEmpty && sArgs[0] is Map
                ? Map<String, Object?>.from(sArgs[0] as Map)
                : <String, Object?>{};
            currentState = state;
            activeId = 'la-$name-${DateTime.now().millisecondsSinceEpoch}';
            final record = <String, Object?>{
              'id': activeId,
              'name': name,
              'active': true,
              'state': state,
              'startedAt': DateTime.now().millisecondsSinceEpoch,
            };
            _liveActivities[activeId!] = record;
            if (builder != null) {
              final vnode = builder.callSync([state]);
              if (vnode is ScriptingVNode) record['vnode'] = vnode;
            }
            engine.triggerRerender();
            return makeHandle(activeId!, record);
          }),
          'getState': ScriptingHostFunction.sync((_) => currentState),
          'preview': ScriptingHostFunction.sync((pArgs) {
            final state = pArgs.isNotEmpty && pArgs[0] is Map
                ? Map<String, Object?>.from(pArgs[0] as Map)
                : (currentState ?? <String, Object?>{});
            return builder?.callSync([state]);
          }),
        };
      }),
      'areActivitiesEnabled': true,
      'getAllActivities': ScriptingHostFunction.async((_) async {
        return _liveActivities.values.map((r) => Map<String, Object?>.from(r)).toList();
      }),
      'endAllActivities': ScriptingHostFunction.async((_) async {
        _liveActivities.clear();
        engine.triggerRerender();
        return true;
      }),
      'start': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'title': args.isNotEmpty ? args[0]?.toString() ?? package.name : package.name};
        final id = (raw['id']?.toString().trim().isNotEmpty == true)
            ? raw['id'].toString().trim()
            : 'la-${DateTime.now().millisecondsSinceEpoch}';
        final record = <String, Object?>{
          'id': id,
          'active': true,
          'startedAt': DateTime.now().millisecondsSinceEpoch,
          ...raw,
        };
        _liveActivities[id] = record;
        engine.triggerRerender();
        return Map<String, Object?>.from(record);
      }),
      'update': ScriptingHostFunction.sync((args) {
        if (args.length < 2) return false;
        final id = args[0]?.toString() ?? '';
        final existing = _liveActivities[id];
        if (existing == null) return false;
        if (args[1] is Map) {
          (args[1] as Map).forEach((k, v) => existing[k.toString()] = v);
        }
        existing['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        engine.triggerRerender();
        return true;
      }),
      'end': ScriptingHostFunction.sync((args) {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final removed = _liveActivities.remove(id) != null;
        if (removed) engine.triggerRerender();
        return removed;
      }),
      'get': ScriptingHostFunction.sync((args) {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final hit = _liveActivities[id];
        return hit != null ? Map<String, Object?>.from(hit) : null;
      }),
      'list': ScriptingHostFunction.sync(
        (_) => [for (final v in _liveActivities.values) Map<String, Object?>.from(v)],
      ),
    };
  }

  Map<String, Object?> _buildCalendarApi() {
    final table = _buildDatabaseTableHandle('__calendar_events__');
    String formatIcsUtc(String raw) {
      final dt = (DateTime.tryParse(raw) ?? DateTime.now()).toUtc();
      String two(int n) => n.toString().padLeft(2, '0');
      return '${dt.year}${two(dt.month)}${two(dt.day)}T${two(dt.hour)}${two(dt.minute)}${two(dt.second)}Z';
    }

    String buildIcs(List<Map<String, Object?>> events) {
      final sb = StringBuffer()
        ..writeln('BEGIN:VCALENDAR')
        ..writeln('VERSION:2.0')
        ..writeln('PRODID:-//GrassBag//Scripting MiniApp//ZH');
      for (final ev in events) {
        final uid = (ev['id'] ?? MiniAppCrypto.randomUuidV4()).toString();
        final summary = (ev['title'] ?? '新日程').toString().replaceAll('\n', r'\n');
        final start = formatIcsUtc(ev['startDate']?.toString() ?? DateTime.now().toIso8601String());
        final endRaw = ev['endDate']?.toString();
        final end = endRaw != null && endRaw.isNotEmpty
            ? formatIcsUtc(endRaw)
            : formatIcsUtc(
                (DateTime.tryParse(ev['startDate']?.toString() ?? '') ?? DateTime.now())
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
              );
        sb
          ..writeln('BEGIN:VEVENT')
          ..writeln('UID:$uid@grassbag.app')
          ..writeln('DTSTAMP:${formatIcsUtc(DateTime.now().toIso8601String())}')
          ..writeln('DTSTART:$start')
          ..writeln('DTEND:$end')
          ..writeln('SUMMARY:$summary');
        final notes = (ev['notes'] ?? ev['description'] ?? '').toString().trim();
        if (notes.isNotEmpty) {
          sb.writeln('DESCRIPTION:${notes.replaceAll('\n', r'\n')}');
        }
        final loc = (ev['location'] ?? '').toString().trim();
        if (loc.isNotEmpty) {
          sb.writeln('LOCATION:${loc.replaceAll('\n', r'\n')}');
        }
        sb.writeln('END:VEVENT');
      }
      sb.writeln('END:VCALENDAR');
      return sb.toString();
    }

    List<Map<String, Object?>> resolveEvents(Object? arg) {
      if (arg is Map) {
        return [arg.map((k, v) => MapEntry(k.toString(), v))];
      }
      if (arg is String && arg.trim().isNotEmpty) {
        final hit = (table['findOne'] as ScriptingCallable).callSync([arg.trim()]);
        if (hit is Map) return [hit.map((k, v) => MapEntry(k.toString(), v))];
        return const [];
      }
      final all = (table['all'] as ScriptingCallable).callSync(const []) as List<Object?>;
      return [
        for (final r in all)
          if (r is Map) r.map((k, v) => MapEntry(k.toString(), v)),
      ];
    }

    return <String, Object?>{
      'listCalendars': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.calendar, reason: '读取系统日历列表');
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : const <Object?, Object?>{};
        final entityType = opts['entityType']?.toString().trim() ?? 'event';
        final res = await GrassBagNativeBridge.instance.calendarListCalendars(
          entityType: entityType.isEmpty ? 'event' : entityType,
        );
        return <String, Object?>{
          'ok': res['ok'] == true,
          'calendars': res['calendars'] is List ? res['calendars'] : const <Object?>[],
          if (res['permissionDenied'] == true) 'permissionDenied': true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'listEvents': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.calendar, reason: '读取系统日历日程');
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : const <Object?, Object?>{};
        final rawIds = opts['calendarIds'];
        final calIds = rawIds is List
            ? rawIds.map((e) => e?.toString().trim() ?? '').where((s) => s.isNotEmpty).toList()
            : null;
        final res = await GrassBagNativeBridge.instance.calendarListEvents(
          startDate: opts['startDate'],
          endDate: opts['endDate'],
          calendarIds: calIds,
          limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
        );
        if (res['ok'] == true) {
          return <String, Object?>{
            'ok': true,
            'events': res['events'] is List ? res['events'] : const <Object?>[],
          };
        }
        final localEvents = (table['all'] as ScriptingCallable).callSync(const []);
        return <String, Object?>{
          'ok': false,
          'events': localEvents is List ? localEvents : const <Object?>[],
          'fallback': true,
          if (res['permissionDenied'] == true) 'permissionDenied': true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'fetchEvents': ScriptingHostFunction.async((args) async {
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '读取系统日历日程',
        );
        if (permitted) {
          final opts = args.isNotEmpty && args[0] is Map
              ? args[0] as Map
              : const <Object?, Object?>{};
          final rawIds = opts['calendarIds'];
          final calIds = rawIds is List
              ? rawIds.map((e) => e?.toString().trim() ?? '').where((s) => s.isNotEmpty).toList()
              : null;
          final res = await GrassBagNativeBridge.instance.calendarListEvents(
            startDate: opts['startDate'],
            endDate: opts['endDate'],
            calendarIds: calIds,
            limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
          );
          if (res['ok'] == true && res['events'] is List) {
            return res['events'];
          }
        }
        return (table['find'] as ScriptingCallable).callSync(args);
      }),
      'createEvent': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'title': args.isNotEmpty ? args[0]?.toString() ?? '新日程' : '新日程'};
        raw.putIfAbsent('startDate', () => DateTime.now().toIso8601String());
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '创建系统日历日程',
        );
        if (permitted) {
          final res = await GrassBagNativeBridge.instance.calendarCreateEvent(
            title: raw['title']?.toString() ?? '新日程',
            startDate: raw['startDate'],
            endDate: raw['endDate'],
            notes: raw['notes']?.toString() ?? raw['description']?.toString(),
            location: raw['location']?.toString(),
            url: raw['url']?.toString(),
            isAllDay: raw['isAllDay'] == true,
            calendarId: raw['calendarId']?.toString(),
          );
          if (res['ok'] == true) {
            final eventMap = res['event'] is Map
                ? Map<String, Object?>.from(res['event'] as Map)
                : <String, Object?>{
                    ...raw,
                    if (res['id'] != null) 'id': res['id']?.toString(),
                  };
            // Mirror into local sandbox table so `Calendar.exportICS(ev.id)` works seamlessly.
            (table['insert'] as ScriptingCallable).callSync([Map<String, Object?>.from(eventMap)]);
            return eventMap;
          }
        }
        return (table['insert'] as ScriptingCallable).callSync([raw]);
      }),
      'updateEvent': ScriptingHostFunction.async((args) async {
        if (args.length < 2) return false;
        return ((table['update'] as ScriptingCallable).callSync([args[0], args[1]]) as num? ?? 0) > 0;
      }),
      'deleteEvent': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (id.isEmpty) return false;
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '删除系统日历日程',
        );
        final localRemoved =
            ((table['remove'] as ScriptingCallable).callSync([id]) as num? ?? 0) > 0;
        if (permitted) {
          final res = await GrassBagNativeBridge.instance.calendarDeleteEvent(id);
          if (res['ok'] == true) return true;
        }
        return localRemoved;
      }),
      'exportICS': ScriptingHostFunction.sync((args) {
        return buildIcs(resolveEvents(args.isNotEmpty ? args[0] : null));
      }),
      'shareEventICS': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.share, reason: '导出 .ics 日历文件');
        final ics = buildIcs(resolveEvents(args.isNotEmpty ? args[0] : null));
        return GrassBagNativeBridge.instance.shareTextFile(
          text: ics,
          filename: '${package.id}_events.ics',
          mimeType: 'text/calendar',
        );
      }),
    };
  }

  Map<String, Object?> _buildReminderApi() {
    final table = _buildDatabaseTableHandle('__reminders__');
    Future<Object?> createReminderImpl(List<Object?> args, {required bool requireNativePerm}) async {
      final raw = args.isNotEmpty && args[0] is Map
          ? Map<String, Object?>.from(args[0] as Map)
          : <String, Object?>{'title': args.isNotEmpty ? args[0]?.toString() ?? '新提醒' : '新提醒'};
      raw.putIfAbsent('completed', () => false);
      bool permitted;
      if (requireNativePerm) {
        await _requirePermission(GbMiniAppPermission.calendar, reason: '创建系统提醒事项');
        permitted = true;
      } else {
        permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '创建系统提醒事项',
        );
      }
      if (permitted) {
        final res = await GrassBagNativeBridge.instance.reminderCreate(
          title: raw['title']?.toString() ?? '新提醒',
          notes: raw['notes']?.toString(),
          dueDate: raw['dueDate'],
          priority: _toSafeInt(raw['priority'], fallback: 0),
          calendarId: raw['calendarId']?.toString(),
        );
        if (res['ok'] == true) {
          final remMap = res['reminder'] is Map
              ? Map<String, Object?>.from(res['reminder'] as Map)
              : <String, Object?>{
                  ...raw,
                  if (res['id'] != null) 'id': res['id']?.toString(),
                };
          (table['insert'] as ScriptingCallable).callSync([Map<String, Object?>.from(remMap)]);
          return remMap;
        }
      }
      return (table['insert'] as ScriptingCallable).callSync([raw]);
    }

    return <String, Object?>{
      'list': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.calendar, reason: '读取系统提醒事项');
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : const <Object?, Object?>{};
        final rawIds = opts['calendarIds'];
        final calIds = rawIds is List
            ? rawIds.map((e) => e?.toString().trim() ?? '').where((s) => s.isNotEmpty).toList()
            : null;
        final res = await GrassBagNativeBridge.instance.reminderList(
          completed: opts['completed'] is bool ? opts['completed'] as bool : null,
          calendarIds: calIds,
          limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
        );
        if (res['ok'] == true) {
          return <String, Object?>{
            'ok': true,
            'reminders': res['reminders'] is List ? res['reminders'] : const <Object?>[],
          };
        }
        final localList = (table['all'] as ScriptingCallable).callSync(const []);
        return <String, Object?>{
          'ok': false,
          'reminders': localList is List ? localList : const <Object?>[],
          'fallback': true,
          if (res['permissionDenied'] == true) 'permissionDenied': true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'fetchReminders': ScriptingHostFunction.async((args) async {
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '读取系统提醒事项',
        );
        if (permitted) {
          final opts = args.isNotEmpty && args[0] is Map
              ? args[0] as Map
              : const <Object?, Object?>{};
          final rawIds = opts['calendarIds'];
          final calIds = rawIds is List
              ? rawIds.map((e) => e?.toString().trim() ?? '').where((s) => s.isNotEmpty).toList()
              : null;
          final res = await GrassBagNativeBridge.instance.reminderList(
            completed: opts['completed'] is bool ? opts['completed'] as bool : null,
            calendarIds: calIds,
            limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
          );
          if (res['ok'] == true && res['reminders'] is List) {
            return res['reminders'];
          }
        }
        return (table['find'] as ScriptingCallable).callSync(args);
      }),
      'create': ScriptingHostFunction.async(
        (args) => createReminderImpl(args, requireNativePerm: true),
      ),
      'createReminder': ScriptingHostFunction.async(
        (args) => createReminderImpl(args, requireNativePerm: false),
      ),
      'complete': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.calendar, reason: '更新系统提醒完成状态');
        final id = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (id.isEmpty) return const <String, Object?>{'ok': false, 'error': '缺少提醒 id'};
        final completed = args.length > 1 ? args[1] != false : true;
        final res = await GrassBagNativeBridge.instance.reminderComplete(
          id,
          completed: completed,
        );
        if (res['ok'] == true) {
          (table['update'] as ScriptingCallable).callSync([
            id,
            <String, Object?>{'completed': completed, 'isCompleted': completed},
          ]);
          return <String, Object?>{
            'ok': true,
            'id': id,
            'isCompleted': completed,
            'completed': completed,
          };
        }
        final updated = ((table['update'] as ScriptingCallable).callSync([
                  id,
                  <String, Object?>{'completed': completed, 'isCompleted': completed},
                ]) as num? ??
                0) >
            0;
        return <String, Object?>{
          'ok': updated,
          'id': id,
          'isCompleted': completed,
          'fallback': true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'toggleReminder': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (id.isEmpty) return false;
        final hit = (table['findOne'] as ScriptingCallable).callSync([id]);
        final next = hit is Map ? !(hit['completed'] == true || hit['isCompleted'] == true) : true;
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.calendar,
          context: _ctx,
          reason: '切换提醒完成状态',
        );
        final localOk = hit is Map &&
            ((table['update'] as ScriptingCallable).callSync([
                      id,
                      <String, Object?>{'completed': next, 'isCompleted': next},
                    ]) as num? ??
                    0) >
                0;
        if (permitted) {
          final res = await GrassBagNativeBridge.instance.reminderComplete(id, completed: next);
          if (res['ok'] == true) return true;
        }
        return localOk;
      }),
      'deleteReminder': ScriptingHostFunction.async((args) async {
        return ((table['remove'] as ScriptingCallable).callSync(args) as num? ?? 0) > 0;
      }),
    };
  }

  Map<String, Object?> _buildAudioPlayerApi() {
    var playing = false;
    var currentVolume = 1.0;

    late final Map<String, Object?> api;
    api = <String, Object?>{
      'isPlaying': false,
      'volume': 1.0,
      'play': ScriptingHostFunction.async((args) async {
        final rawArg = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final rawSrc = rawArg.trim();
        if (rawSrc.isEmpty) return false;
        double vol = currentVolume;
        if (args.length > 1) {
          if (args[1] is num) {
            vol = (args[1] as num).toDouble().clamp(0.0, 1.0);
          } else if (args[1] is Map && (args[1] as Map)['volume'] is num) {
            vol = ((args[1] as Map)['volume'] as num).toDouble().clamp(0.0, 1.0);
          }
        }
        final lower = rawSrc.toLowerCase();
        final String resolved;
        if (lower.startsWith('http://') || lower.startsWith('https://')) {
          await _requirePermission(
            GbMiniAppPermission.network,
            reason: '播放远程网络音频',
          );
          final safeUri = _validateMiniAppExternalHttpUrl(
            rawArg,
            blockRestrictedHosts: true,
          );
          resolved = safeUri.toString();
        } else if (lower.startsWith('data:')) {
          if (hasMiniAppUnsafeUrlCharacters(rawArg) ||
              !lower.startsWith('data:audio/')) {
            throw ArgumentError('仅允许合法的 data:audio/ 内联音频数据');
          }
          resolved = rawSrc;
        } else {
          resolved = _resolveMiniAppSandboxLocalPath(rawArg);
        }
        final res = await GrassBagNativeBridge.instance.playAudio(resolved, volume: vol);
        playing = res['ok'] == true;
        currentVolume = vol;
        api['isPlaying'] = playing;
        api['volume'] = currentVolume;
        if (playing) _audioPlayedByBridge = true;
        return playing;
      }),
      'pause': ScriptingHostFunction.async((_) async {
        final ok = await GrassBagNativeBridge.instance.pauseAudio();
        if (ok) {
          playing = false;
          api['isPlaying'] = false;
        }
        return ok;
      }),
      'resume': ScriptingHostFunction.async((_) async {
        final ok = await GrassBagNativeBridge.instance.resumeAudio();
        if (ok) {
          playing = true;
          api['isPlaying'] = true;
        }
        return ok;
      }),
      'setVolume': ScriptingHostFunction.async((args) async {
        final vol = (args.isNotEmpty && args[0] is num ? (args[0] as num).toDouble() : 1.0)
            .clamp(0.0, 1.0);
        currentVolume = vol;
        api['volume'] = vol;
        return GrassBagNativeBridge.instance.setAudioVolume(vol);
      }),
      'speak': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.speech, reason: '朗读语音内容');
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (text.isEmpty) return false;
        return GrassBagNativeBridge.instance.speakTts(text);
      }),
      'stop': ScriptingHostFunction.async((_) async {
        playing = false;
        api['isPlaying'] = false;
        await GrassBagNativeBridge.instance.stopAudio();
        await GrassBagNativeBridge.instance.stopTts();
        return true;
      }),
      'beep': ScriptingHostFunction.sync((_) {
        if (_isSyncPermitted(GbMiniAppPermission.haptics)) {
          unawaited(HapticFeedback.lightImpact());
        }
        return true;
      }),
    };
    return api;
  }

  Map<String, Object?> _buildAssistantApi(Map<String, Object?> grassbagObj) {
    final ai = grassbagObj['ai'] as Map<String, Object?>;
    final sendToChat = ai['sendToChat'] as ScriptingCallable?;
    final aiAsk = ai['ask'] as ScriptingCallable?;
    final aiAskJson = ai['askJson'] as ScriptingCallable?;
    final aiStream = ai['stream'] as ScriptingCallable?;
    final aiSummarize = ai['summarize'] as ScriptingCallable?;
    final translationApi = _buildTranslationApi();

    return <String, Object?>{
      'isAvailable': aiResponder != null ||
          readAppState?.call()?.connectionPhase == ConnectionPhase.connected ||
          sendToChat != null,
      'ask': ai['sendToChat'],
      'send': ai['sendToChat'],
      'chat': ScriptingHostFunction.async((args) async {
        final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (prompt.trim().isEmpty) return '';
        if (aiAsk == null) {
          throw StateError('GrassBag AI 服务不可用');
        }
        return aiAsk.callAsync(args);
      }),
      'complete': ScriptingHostFunction.async((args) async {
        final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (prompt.trim().isEmpty) return '';
        if (aiAsk == null) {
          throw StateError('GrassBag AI 服务不可用');
        }
        return aiAsk.callAsync(args);
      }),
      'summarize': ScriptingHostFunction.async((args) async {
        if (aiSummarize == null) {
          throw StateError('GrassBag AI 摘要服务不可用');
        }
        return aiSummarize.callAsync(args);
      }),
      'translate': translationApi['translate'],
      'activeModel': ai['activeModel'],
      'listModels': ai['listModels'],
      'registerTool': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return false;
        String name = '';
        Map<String, Object?> spec = <String, Object?>{};
        ScriptingCallable? handler;
        if (args[0] is Map) {
          final cfg = Map<String, Object?>.from(args[0] as Map);
          name = (cfg['name'] ?? cfg['id'] ?? '').toString().trim();
          spec = cfg;
          if (cfg['execute'] is ScriptingCallable) {
            handler = cfg['execute'] as ScriptingCallable;
          } else if (cfg['handler'] is ScriptingCallable) {
            handler = cfg['handler'] as ScriptingCallable;
          } else if (args.length > 1 && args[1] is ScriptingCallable) {
            handler = args[1] as ScriptingCallable;
          }
        } else {
          name = args[0]?.toString().trim() ?? '';
          if (args.length > 1 && args[1] is ScriptingCallable) {
            handler = args[1] as ScriptingCallable;
            spec = <String, Object?>{'name': name};
          } else if (args.length > 2 && args[1] is Map && args[2] is ScriptingCallable) {
            spec = Map<String, Object?>.from(args[1] as Map)..['name'] = name;
            handler = args[2] as ScriptingCallable;
          }
        }
        if (name.isEmpty || handler == null) return false;
        _assistantTools[name] = (spec: spec, handler: handler);
        return true;
      }),
      'unregisterTool': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        return _assistantTools.remove(name) != null;
      }),
      'listTools': ScriptingHostFunction.sync((_) => <Object?>[
            for (final e in _assistantTools.entries)
              <String, Object?>{
                'name': e.key,
                'description': e.value.spec['description']?.toString() ?? '',
                'requiresApproval': e.value.spec['requiresApproval'] == true,
              },
          ]),
      'invokeTool': ScriptingHostFunction.async((args) async {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final entry = _assistantTools[name];
        if (entry == null) {
          throw StateError('未找到已注册的 Assistant 工具：$name');
        }
        final callArgs = args.length > 1 ? args.sublist(1) : const <Object?>[];
        final res = await entry.handler.callAsync(callArgs);
        return res is ScriptingPromise ? await res.future : res;
      }),
      'startConversation': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final msg = (opts['message'] ?? opts['prompt'] ?? (args.isNotEmpty && args[0] is String ? args[0] : '')).toString();
        if (msg.isEmpty || sendToChat == null) return false;
        return await sendToChat.callAsync([msg]) == true;
      }),
      'present': ScriptingHostFunction.async((_) async => true),
      'dismiss': ScriptingHostFunction.async((_) async => true),
      'stopConversation': ScriptingHostFunction.async((_) async => true),
      'requestStructuredData': ScriptingHostFunction.async((args) async {
        final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
        if (prompt.trim().isEmpty) {
          throw ArgumentError('requestStructuredData requires a non-empty prompt');
        }
        if (aiAskJson == null) {
          throw StateError('GrassBag AI 结构化数据服务不可用');
        }
        return aiAskJson.callAsync([prompt, opts]);
      }),
      'requestStreaming': ScriptingHostFunction.async((args) async {
        final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final onChunk = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        if (prompt.trim().isEmpty) {
          return <Object?>[
            <String, Object?>{'type': 'text', 'content': ''},
            <String, Object?>{'type': 'done'},
          ];
        }
        if (aiStream == null) {
          throw StateError('GrassBag AI 流式服务不可用');
        }
        final full = await aiStream.callAsync([prompt, onChunk]);
        return <Object?>[
          <String, Object?>{'type': 'text', 'content': full?.toString() ?? ''},
          <String, Object?>{'type': 'done'},
        ];
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 11c. Official iOS Scripting Extended Modules (UIImage, WebViewController,
  //      BackgroundKeeper, AppIntentManager, QuickLook, Contacts, Location,
  //      Health, Shortcut, ControlWidget, CustomKeyboard, SSHClient)
  // ---------------------------------------------------------------------------

  Map<String, Object?> _makeUiImageObject({
    Uint8List? bytes,
    String? filePath,
    String? systemName,
  }) {
    final raw = bytes ?? Uint8List(0);
    final b64 = raw.isNotEmpty ? base64Encode(raw) : '';
    return <String, Object?>{
      '__gb_uiimage__': true,
      if (filePath != null) 'filePath': filePath,
      if (systemName != null) 'systemName': systemName,
      if (b64.isNotEmpty) 'base64': b64,
      if (b64.isNotEmpty) 'dataUrl': 'data:image/png;base64,$b64',
      'size': <String, Object?>{'width': 0, 'height': 0},
      'toBase64String': ScriptingHostFunction.sync((_) => b64),
      'toPNGData': ScriptingHostFunction.sync((_) => _makeDataObject(raw)),
      'toJPEGData': ScriptingHostFunction.sync((_) => _makeDataObject(raw)),
      'toBytes': ScriptingHostFunction.sync((_) => raw.toList()),
    };
  }

  Map<String, Object?> _buildUiImageApi() {
    return <String, Object?>{
      'fromFile': ScriptingHostFunction.sync((args) {
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (path.isEmpty) return null;
        if (!_isSandboxFileSyncPermitted()) {
          throw StateError('权限被拒绝：${GbMiniAppPermission.files.label} (files)');
        }
        try {
          final bytes = sandbox.readAsBytesSync(path);
          return _makeUiImageObject(bytes: bytes, filePath: path);
        } catch (_) {
          // Also check bundled package data-URL assets by normalized relative path
          final clean = path.replaceAll('\\', '/');
          for (final entry in package.files.entries) {
            if (clean == entry.key || clean.endsWith('/${entry.key}')) {
              final val = entry.value;
              if (val.startsWith('data:') && val.contains(';base64,')) {
                try {
                  final b64 = val.substring(val.indexOf(';base64,') + 8);
                  return _makeUiImageObject(bytes: _safeBase64Decode(b64), filePath: path);
                } on RangeError {
                  rethrow;
                } catch (_) {}
              }
            }
          }
          return null;
        }
      }),
      'fromBase64String': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (raw.isEmpty) return null;
        try {
          final payload = raw.contains(',') ? raw.split(',').last : raw;
          return _makeUiImageObject(bytes: _safeBase64Decode(payload.trim()));
        } on RangeError {
          rethrow;
        } catch (_) {
          return null;
        }
      }),
      'fromData': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : null);
        if (bytes.isEmpty) return null;
        return _makeUiImageObject(bytes: bytes);
      }),
      'fromURL': ScriptingHostFunction.async((args) async {
        final rawUrl = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (hasMiniAppUnsafeUrlCharacters(rawUrl)) {
          throw ArgumentError('链接包含非法控制字符或反斜杠');
        }
        if (rawUrl.trim().isEmpty) return null;
        final safeUri = _validateMiniAppExternalHttpUrl(
          rawUrl,
          blockRestrictedHosts: true,
        );
        final normalized = safeUri.toString();
        return <String, Object?>{
          '__gb_uiimage__': true,
          'url': normalized,
          'imageUrl': normalized,
          'size': const <String, Object?>{'width': 256, 'height': 256},
        };
      }),
      'fromSystemName': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString() ?? 'sparkles' : 'sparkles';
        return _makeUiImageObject(systemName: name);
      }),
    };
  }

  Map<String, Object?> _buildWebViewControllerApi(ScriptingEngine engine) {
    List<Map<String, Object?>> parseCookieHeader(String header, String targetUrl) {
      final host = Uri.tryParse(targetUrl)?.host ?? '';
      final out = <Map<String, Object?>>[];
      for (final part in header.split(';')) {
        final trimmed = part.trim();
        if (trimmed.isEmpty) continue;
        final eq = trimmed.indexOf('=');
        if (eq <= 0) continue;
        final name = trimmed.substring(0, eq).trim();
        final value = trimmed.substring(eq + 1).trim();
        if (name.isEmpty) continue;
        out.add(<String, Object?>{
          'name': name,
          'value': value,
          if (host.isNotEmpty) 'domain': host,
          'path': '/',
        });
      }
      return out;
    }

    String buildCookieHeader(Map<String, Object?> cookie) {
      final name = cookie['name']?.toString().trim() ?? '';
      final value = cookie['value']?.toString() ?? '';
      if (name.isEmpty) return '';
      final parts = <String>['$name=$value'];
      final path = cookie['path']?.toString().trim() ?? '';
      if (path.isNotEmpty) parts.add('Path=$path');
      final domain = cookie['domain']?.toString().trim() ?? '';
      if (domain.isNotEmpty) parts.add('Domain=$domain');
      if (cookie['secure'] == true) parts.add('Secure');
      if (cookie['httpOnly'] == true) parts.add('HttpOnly');
      return parts.join('; ');
    }

    String resolveCookieUrl(GbScriptingWebViewSession session, {String? explicitUrl, String? domain}) {
      if (explicitUrl != null && explicitUrl.trim().isNotEmpty) return explicitUrl.trim();
      if (session.url != null && session.url!.trim().isNotEmpty) return session.url!.trim();
      if (session.baseUrl != null && session.baseUrl!.trim().isNotEmpty) return session.baseUrl!.trim();
      if (domain != null && domain.trim().isNotEmpty) {
        final cleanDom = domain.trim().replaceFirst(RegExp(r'^\.+'), '');
        if (cleanDom.isNotEmpty) return 'https://$cleanDom/';
      }
      return '';
    }

    return <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((args) {
        final opts = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : null;
        final session = GbScriptingWebViewSession(
          engine: engine,
          options: opts,
          readSandboxFile: (path) async {
            if (package.files.containsKey(path)) return package.files[path];
            final clean = path.startsWith('/') ? path.substring(1) : path;
            if (package.files.containsKey(clean)) return package.files[clean];
            try {
              return await sandbox.readAsString(path);
            } catch (_) {
              return null;
            }
          },
        );
        _webViewSessions.add(session);
        final jsObj = session.toJsObject();

        jsObj['getCookies'] = ScriptingHostFunction.async((cArgs) async {
          final rawTarget = cArgs.firstOrNull?.toString().trim() ?? '';
          final targetUrl = resolveCookieUrl(session, explicitUrl: rawTarget);
          final merged = <String, Map<String, Object?>>{};
          final targetLower = rawTarget.toLowerCase();
          for (final c in session.cookies) {
            final dom = (c['domain']?.toString() ?? '').toLowerCase();
            if (targetLower.isEmpty || dom.isEmpty || targetLower.contains(dom)) {
              final key = '${c['name'] ?? ''}@@$dom';
              merged[key] = Map<String, Object?>.from(c);
            }
          }
          if (GrassBagNativeBridge.instance.hasNativeChannel && targetUrl.isNotEmpty) {
            final nativeHeader = await GrassBagNativeBridge.instance.getWebViewCookies(targetUrl);
            if (nativeHeader != null && nativeHeader.isNotEmpty) {
              for (final nc in parseCookieHeader(nativeHeader, targetUrl)) {
                final dom = (nc['domain']?.toString() ?? '').toLowerCase();
                final key = '${nc['name'] ?? ''}@@$dom';
                merged[key] = nc;
              }
            }
          }
          return merged.values.toList(growable: false);
        });

        jsObj['setCookie'] = ScriptingHostFunction.async((cArgs) async {
          if (cArgs.isEmpty || cArgs[0] is! Map) return false;
          final next = Map<String, Object?>.from(cArgs[0] as Map);
          final name = next['name']?.toString().trim() ?? '';
          if (name.isEmpty) return false;
          session.cookies.removeWhere((c) => c['name'] == name && c['domain'] == next['domain']);
          session.cookies.add(next);
          if (GrassBagNativeBridge.instance.hasNativeChannel) {
            final explicitUrl = cArgs.length > 1 ? cArgs[1]?.toString() : null;
            final targetUrl = resolveCookieUrl(
              session,
              explicitUrl: explicitUrl,
              domain: next['domain']?.toString(),
            );
            final header = buildCookieHeader(next);
            if (targetUrl.isNotEmpty && header.isNotEmpty) {
              await GrassBagNativeBridge.instance.setWebViewCookies(targetUrl, header);
            }
          }
          return true;
        });

        jsObj['setCookies'] = ScriptingHostFunction.async((cArgs) async {
          if (cArgs.isEmpty) return false;
          // Supports: setCookies(url, "a=1; b=2"), setCookies(url, [{name, value}]), setCookies([{name, value}])
          if (cArgs.length >= 2 && cArgs[0] is String) {
            final targetUrl = (cArgs[0] as String).trim();
            final payload = cArgs[1];
            if (payload is String) {
              final parsed = parseCookieHeader(payload, targetUrl);
              for (final c in parsed) {
                session.cookies.removeWhere((e) => e['name'] == c['name'] && e['domain'] == c['domain']);
                session.cookies.add(c);
              }
              if (GrassBagNativeBridge.instance.hasNativeChannel && targetUrl.isNotEmpty) {
                return GrassBagNativeBridge.instance.setWebViewCookies(targetUrl, payload);
              }
              return parsed.isNotEmpty;
            }
            if (payload is List) {
              var ok = true;
              final headerParts = <String>[];
              for (final item in payload) {
                if (item is Map) {
                  final next = Map<String, Object?>.from(item);
                  final name = next['name']?.toString().trim() ?? '';
                  if (name.isEmpty) continue;
                  session.cookies.removeWhere((c) => c['name'] == name && c['domain'] == next['domain']);
                  session.cookies.add(next);
                  final h = buildCookieHeader(next);
                  if (h.isNotEmpty) headerParts.add(h);
                }
              }
              if (GrassBagNativeBridge.instance.hasNativeChannel && targetUrl.isNotEmpty && headerParts.isNotEmpty) {
                ok = await GrassBagNativeBridge.instance.setWebViewCookies(targetUrl, headerParts.join('; '));
              }
              return ok;
            }
          } else if (cArgs[0] is List) {
            for (final item in cArgs[0] as List) {
              if (item is Map) {
                final next = Map<String, Object?>.from(item);
                final name = next['name']?.toString().trim() ?? '';
                if (name.isEmpty) continue;
                session.cookies.removeWhere((c) => c['name'] == name && c['domain'] == next['domain']);
                session.cookies.add(next);
                if (GrassBagNativeBridge.instance.hasNativeChannel) {
                  final targetUrl = resolveCookieUrl(session, domain: next['domain']?.toString());
                  final header = buildCookieHeader(next);
                  if (targetUrl.isNotEmpty && header.isNotEmpty) {
                    await GrassBagNativeBridge.instance.setWebViewCookies(targetUrl, header);
                  }
                }
              }
            }
            return true;
          }
          return false;
        });

        final clearCookiesFn = ScriptingHostFunction.async((_) async {
          session.cookies.clear();
          if (GrassBagNativeBridge.instance.hasNativeChannel) {
            return GrassBagNativeBridge.instance.clearWebViewCookies();
          }
          return true;
        });
        jsObj['clearCookies'] = clearCookiesFn;
        jsObj['clearAllCookies'] = clearCookiesFn;

        return jsObj;
      }),
    };
  }

  Map<String, Object?> _buildBackgroundKeeperApi() {
    return <String, Object?>{
      'keepAlive': ScriptingHostFunction.sync((_) {
        _backgroundKeepAlive = true;
        return true;
      }),
      'start': ScriptingHostFunction.sync((_) {
        _backgroundKeepAlive = true;
        return true;
      }),
      'stopKeepAlive': ScriptingHostFunction.sync((_) {
        _backgroundKeepAlive = false;
        return true;
      }),
      'stop': ScriptingHostFunction.sync((_) {
        _backgroundKeepAlive = false;
        return true;
      }),
      'isKeepingAlive': ScriptingHostFunction.sync((_) => _backgroundKeepAlive),
      'isActive': ScriptingHostFunction.sync((_) => _backgroundKeepAlive),
    };
  }

  Map<String, Object?> _buildAppIntentManagerApi() {
    return <String, Object?>{
      'register': ScriptingHostFunction.sync((args) {
        String name = 'default';
        ScriptingCallable? perform;
        if (args.isNotEmpty && args[0] is Map) {
          final cfg = args[0] as Map;
          name = (cfg['name'] ?? cfg['id'] ?? 'default').toString();
          if (cfg['perform'] is ScriptingCallable) perform = cfg['perform'] as ScriptingCallable;
        } else {
          name = args.isNotEmpty ? args[0]?.toString() ?? 'default' : 'default';
          if (args.length > 1 && args[1] is ScriptingCallable) {
            perform = args[1] as ScriptingCallable;
          }
        }
        if (perform != null) {
          _appIntents[name] = perform;
        }
        return <String, Object?>{
          'name': name,
          'run': ScriptingHostFunction.async((rArgs) async {
            final fn = _appIntents[name];
            if (fn == null) return null;
            return fn.callAsync(rArgs);
          }),
        };
      }),
      'run': ScriptingHostFunction.async((args) async {
        final name = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final fn = _appIntents[name];
        if (fn == null) return null;
        return fn.callAsync(args.length > 1 ? args.sublist(1) : const []);
      }),
      'list': ScriptingHostFunction.sync((_) => _appIntents.keys.toList()),
    };
  }

  Map<String, Object?> _buildQuickLookApi(ScriptingEngine engine) {
    Future<Object?> previewPathOrUrl(List<Object?> args) async {
      final rawArg = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final raw = rawArg.trim();
      if (raw.isEmpty) return false;
      final lower = raw.toLowerCase();
      ScriptingVNode vnode;
      if (lower.startsWith('http://') || lower.startsWith('https://')) {
        await _requirePermission(
          GbMiniAppPermission.network,
          reason: '在快速预览中加载远程网页',
        );
        final safeUri = _validateMiniAppExternalHttpUrl(
          rawArg,
          blockRestrictedHosts: true,
        );
        vnode = ScriptingVNode(
          tag: 'WebView',
          props: <String, Object?>{'url': safeUri.toString(), 'height': 520},
        );
      } else if (lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.gif')) {
        final safePath = _resolveMiniAppSandboxLocalPath(rawArg);
        vnode = ScriptingVNode(
          tag: 'Image',
          props: <String, Object?>{'filePath': safePath, 'height': 360, 'scaledToFit': true},
        );
      } else {
        if (lower.startsWith('file:')) {
          throw ArgumentError('禁止使用 file:// 协议预览本地文件');
        }
        String content = raw;
        try {
          if (sandbox.existsSync(raw)) content = sandbox.readAsStringSync(raw);
        } catch (_) {}
        final codeExt = <String, String>{
          '.ts': 'typescript',
          '.tsx': 'tsx',
          '.js': 'javascript',
          '.jsx': 'jsx',
          '.json': 'json',
          '.py': 'python',
          '.sh': 'bash',
          '.yaml': 'yaml',
          '.yml': 'yaml',
          '.css': 'css',
          '.html': 'html',
          '.sql': 'sql',
        };
        String? lang;
        for (final e in codeExt.entries) {
          if (lower.endsWith(e.key)) {
            lang = e.value;
            break;
          }
        }
        vnode = lang != null
            ? ScriptingVNode(
                tag: 'CodeBlock',
                props: <String, Object?>{'code': content, 'language': lang},
              )
            : ScriptingVNode(tag: 'Markdown', props: <String, Object?>{'content': content});
      }
      await engine.presentElement(vnode, title: '快速预览', asSheet: true);
      return true;
    }

    return <String, Object?>{
      'previewURL': ScriptingHostFunction.async(previewPathOrUrl),
      'previewFile': ScriptingHostFunction.async(previewPathOrUrl),
      'previewText': ScriptingHostFunction.async((args) async {
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final title = args.length > 1 ? args[1]?.toString() ?? '文本预览' : '文本预览';
        final vnode = ScriptingVNode(tag: 'Markdown', props: <String, Object?>{'content': text});
        await engine.presentElement(vnode, title: title, asSheet: true);
        return true;
      }),
    };
  }

  Map<String, Object?> _buildContactsApi() {
    final table = _buildDatabaseTableHandle('__contacts__');
    String buildVCard(List<Map<String, Object?>> contacts) {
      final sb = StringBuffer();
      for (final c in contacts) {
        final given = (c['givenName'] ?? c['firstName'] ?? '').toString().trim();
        final family = (c['familyName'] ?? c['lastName'] ?? '').toString().trim();
        final name = (c['name'] ?? '$given $family'.trim()).toString().trim();
        final fn = name.isNotEmpty ? name : '未命名联系人';
        sb
          ..writeln('BEGIN:VCARD')
          ..writeln('VERSION:3.0')
          ..writeln('FN:$fn')
          ..writeln('N:$family;${given.isNotEmpty ? given : fn};;;');
        final phone = (c['phone'] ?? c['phoneNumber'] ?? '').toString().trim();
        if (phone.isNotEmpty) sb.writeln('TEL;TYPE=CELL:$phone');
        final email = (c['email'] ?? '').toString().trim();
        if (email.isNotEmpty) sb.writeln('EMAIL:$email');
        final org = (c['organization'] ?? c['company'] ?? '').toString().trim();
        if (org.isNotEmpty) sb.writeln('ORG:$org');
        sb.writeln('END:VCARD');
      }
      return sb.toString();
    }

    List<Map<String, Object?>> resolveContacts(Object? arg) {
      if (arg is Map) {
        return [arg.map((k, v) => MapEntry(k.toString(), v))];
      }
      if (arg is String && arg.trim().isNotEmpty) {
        final hit = (table['findOne'] as ScriptingCallable).callSync([arg.trim()]);
        if (hit is Map) return [hit.map((k, v) => MapEntry(k.toString(), v))];
        return const [];
      }
      final all = (table['all'] as ScriptingCallable).callSync(const []) as List<Object?>;
      return [
        for (final r in all)
          if (r is Map) r.map((k, v) => MapEntry(k.toString(), v)),
      ];
    }

    return <String, Object?>{
      'getAll': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.contacts, reason: '读取系统通讯录联系人');
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : const <Object?, Object?>{};
        final res = await GrassBagNativeBridge.instance.contactsGetAll(
          limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
          offset: _toSafeInt(opts['offset'], fallback: 0, min: 0),
        );
        if (res['ok'] == true) {
          final contacts = res['contacts'] is List ? res['contacts'] as List : const <Object?>[];
          return <String, Object?>{
            'ok': true,
            'contacts': contacts,
            'total': _toSafeInt(res['total'], fallback: contacts.length, min: 0),
          };
        }
        final localAll = (table['all'] as ScriptingCallable).callSync(const []) as List<Object?>;
        return <String, Object?>{
          'ok': false,
          'contacts': localAll,
          'total': localAll.length,
          'fallback': true,
          if (res['permissionDenied'] == true) 'permissionDenied': true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'fetchAll': ScriptingHostFunction.async((args) async {
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.contacts,
          context: _ctx,
          reason: '读取系统通讯录联系人',
        );
        if (permitted) {
          final opts = args.isNotEmpty && args[0] is Map
              ? args[0] as Map
              : const <Object?, Object?>{};
          final res = await GrassBagNativeBridge.instance.contactsGetAll(
            limit: _toSafeInt(opts['limit'], fallback: 200, min: 0),
            offset: _toSafeInt(opts['offset'], fallback: 0, min: 0),
          );
          if (res['ok'] == true && res['contacts'] is List) {
            return res['contacts'];
          }
        }
        return (table['all'] as ScriptingCallable).callSync(const []);
      }),
      'search': ScriptingHostFunction.async((args) async {
        String query = '';
        int limit = 50;
        if (args.isNotEmpty && args[0] is Map) {
          final m = args[0] as Map;
          query = m['query']?.toString().trim() ?? '';
          limit = _toSafeInt(m['limit'], fallback: 50, min: 0);
        } else {
          query = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').trim();
          if (args.length > 1 && args[1] is Map) {
            limit = _toSafeInt((args[1] as Map)['limit'], fallback: 50, min: 0);
          } else if (args.length > 1 && args[1] is num) {
            limit = _toSafeInt(args[1], fallback: 50, min: 0);
          }
        }
        final permitted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.contacts,
          context: _ctx,
          reason: '检索系统通讯录联系人',
        );
        if (permitted) {
          final res = await GrassBagNativeBridge.instance.contactsSearch(
            query: query,
            limit: limit,
          );
          if (res['ok'] == true && res['contacts'] is List) {
            return res['contacts'];
          }
        }
        final q = query.toLowerCase();
        final all = (table['all'] as ScriptingCallable).callSync(const []) as List<Object?>;
        if (q.isEmpty) return all;
        return all.where((item) {
          if (item is! Map) return false;
          final hay =
              '${item['givenName'] ?? ''} ${item['familyName'] ?? ''} ${item['name'] ?? ''} ${item['phone'] ?? ''} ${item['email'] ?? ''}'
                  .toLowerCase();
          return hay.contains(q);
        }).toList();
      }),
      'create': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'name': args.isNotEmpty ? args[0]?.toString() ?? '联系人' : '联系人'};
        return (table['insert'] as ScriptingCallable).callSync([raw]);
      }),
      'add': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'name': args.isNotEmpty ? args[0]?.toString() ?? '联系人' : '联系人'};
        return (table['insert'] as ScriptingCallable).callSync([raw]);
      }),
      'update': ScriptingHostFunction.async((args) async {
        if (args.length < 2) return false;
        return ((table['update'] as ScriptingCallable).callSync([args[0], args[1]]) as num? ?? 0) > 0;
      }),
      'remove': ScriptingHostFunction.async((args) async {
        return ((table['remove'] as ScriptingCallable).callSync(args) as num? ?? 0) > 0;
      }),
      'exportVCard': ScriptingHostFunction.sync((args) {
        return buildVCard(resolveContacts(args.isNotEmpty ? args[0] : null));
      }),
      'shareVCard': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.share, reason: '导出 .vcf 联系人名片');
        final vcf = buildVCard(resolveContacts(args.isNotEmpty ? args[0] : null));
        return GrassBagNativeBridge.instance.shareTextFile(
          text: vcf,
          filename: '${package.id}_contacts.vcf',
          mimeType: 'text/vcard',
        );
      }),
    };
  }

  Map<String, Object?> _buildLocationApi() {
    Future<Map<String, Object?>> getPos(List<Object?> _) async {
      await _requirePermission(GbMiniAppPermission.location, reason: '读取设备当前位置坐标');
      return GrassBagNativeBridge.instance.getCurrentLocation();
    }

    return <String, Object?>{
      'requestPermission': ScriptingHostFunction.async((_) async {
        return GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.location,
          context: _ctx,
          reason: '请求获取设备位置信息',
        );
      }),
      'requestCurrent': ScriptingHostFunction.async(getPos),
      'getCurrentPosition': ScriptingHostFunction.async(getPos),
    };
  }

  Map<String, Object?> _buildHealthApi() {
    return <String, Object?>{
      'isHealthDataAvailable': false,
      'requestAuthorization': ScriptingHostFunction.async((_) async => false),
      'querySamples': ScriptingHostFunction.async((_) async => const <Object?>[]),
      'queryStatistics': ScriptingHostFunction.async((_) async => null),
    };
  }

  Map<String, Object?> _buildShortcutApi() {
    return <String, Object?>{
      'run': ScriptingHostFunction.async((args) async {
        final rawName = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final name = rawName.trim();
        final input = args.length > 1 ? args[1]?.toString() : null;
        if (name.isEmpty) return false;
        if (!kIsWeb &&
            (defaultTargetPlatform == TargetPlatform.iOS ||
                defaultTargetPlatform == TargetPlatform.macOS)) {
          await _requirePermission(
            GbMiniAppPermission.automation,
            reason: '调用系统快捷指令「$name」',
          );
          final uri = Uri(
            scheme: 'shortcuts',
            host: 'run-shortcut',
            queryParameters: <String, String>{
              'name': name,
              if (input != null && input.isNotEmpty) 'input': 'text',
              if (input != null && input.isNotEmpty) 'text': input,
            },
          );
          return GrassBagNativeBridge.instance.openExternalUrl(uri.toString());
        }
        // Cross-platform fallback on Android & Web: match DSH schedule by name/id or open URL directly!
        final st = readAppState?.call();
        final ctrl = readAppController?.call();
        if (st != null && ctrl != null) {
          for (final s in st.schedules) {
            if (s.id == name || s.name.toLowerCase() == name.toLowerCase()) {
              await _requirePermission(
                GbMiniAppPermission.automation,
                reason: '通过快捷指令触发主机定时任务「${s.name}」',
              );
              await ctrl.runScheduleNow(s.id);
              _emitToast('已通过 GrassBag 自动化运行「${s.name}」', ToastTone.ok);
              return true;
            }
          }
        }
        final lowerName = name.toLowerCase();
        if (lowerName.startsWith('http://') || lowerName.startsWith('https://')) {
          await _requirePermission(
            GbMiniAppPermission.browser,
            reason: '通过快捷指令在外部浏览器打开链接',
          );
          final safeUri = _validateMiniAppExternalHttpUrl(
            rawName,
            blockRestrictedHosts: false,
          );
          return GrassBagNativeBridge.instance.openExternalUrl(safeUri.toString());
        }
        final kernelName = st?.kernel.descriptor.effectiveShortName ?? '核心服务';
        _emitToast('快捷指令「$name」已在当前平台记录（可在 $kernelName 定时任务中绑定同名任务跨端执行）', ToastTone.info);
        return false;
      }),
    };
  }

  Map<String, Object?> _buildControlWidgetApi(ScriptingEngine engine) {
    return <String, Object?>{
      'present': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) engine.presentWidget(raw);
        return null;
      }),
      'reloadAll': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
      'reloadTimelines': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
    };
  }

  Map<String, Object?> _buildCustomKeyboardApi() {
    return <String, Object?>{
      'isActive': false,
      'insertText': ScriptingHostFunction.sync((_) => false),
      'deleteBackward': ScriptingHostFunction.sync((_) => false),
      'dismiss': ScriptingHostFunction.sync((_) => true),
      'setToolbar': ScriptingHostFunction.sync((_) => true),
    };
  }

  Map<String, Object?> _buildSshClientApi() {
    return <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((ctorArgs) {
        final initCfg = ctorArgs.isNotEmpty && ctorArgs[0] is Map
            ? Map<String, Object?>.from(ctorArgs[0] as Map)
            : <String, Object?>{};
        String host = initCfg['host']?.toString() ?? '';
        int port = _toSafeInt(initCfg['port'], fallback: 22);
        String username = initCfg['username']?.toString() ?? '';
        String? identityFile = initCfg['identityFile']?.toString();
        bool connected = false;

        late final Map<String, Object?> client;
        client = <String, Object?>{
          'isConnected': false,
          'connect': ScriptingHostFunction.async((args) async {
            if (args.isNotEmpty && args[0] is Map) {
              final cfg = args[0] as Map;
              host = cfg['host']?.toString() ?? host;
              port = _toSafeInt(cfg['port'], fallback: port);
              username = cfg['username']?.toString() ?? username;
              identityFile = cfg['identityFile']?.toString() ?? identityFile;
            }
            if (host.trim().isEmpty || username.trim().isEmpty) {
              throw ArgumentError('SSHClient.connect 需要提供 host 和 username');
            }
            buildValidatedMiniAppSshArgs(
              host: host,
              port: port,
              username: username,
              command: '',
              identityFile: identityFile,
              sandboxRoot: sandbox.rootPath,
            );
            await _requirePermission(
              GbMiniAppPermission.phoneControl,
              reason: '建立 SSH 连接至 $username@$host:$port',
            );
            connected = true;
            client['isConnected'] = true;
            return true;
          }),
          'execute': ScriptingHostFunction.async((args) async {
            final cmd = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
            if (!connected) throw StateError('SSHClient 尚未连接');
            if (cmd.isEmpty) return <String, Object?>{'ok': true, 'exitCode': 0, 'stdout': '', 'stderr': ''};
            await _requirePermission(
              GbMiniAppPermission.phoneControl,
              reason: '通过 SSH 在 $username@$host 执行命令：$cmd',
            );
            final res = await miniAppRunSshCommand(
              host: host,
              port: port,
              username: username,
              command: cmd,
              identityFile: identityFile,
              sandboxRoot: sandbox.rootPath,
            );
            return <String, Object?>{
              'ok': res.ok,
              'exitCode': res.exitCode,
              'stdout': res.stdout,
              'stderr': res.stderr,
            };
          }),
          'disconnect': ScriptingHostFunction.async((_) async {
            connected = false;
            client['isConnected'] = false;
            return true;
          }),
        };
        return client;
      }),
    };
  }

  /// Official Scripting `UUID` helper (`UUID.string()`, `new UUID().uuidString`).
  Map<String, Object?> _buildUuidApi() {
    Map<String, Object?> makeUuidInstance() {
      final id = MiniAppCrypto.randomUuidV4().toUpperCase();
      return <String, Object?>{
        'uuidString': id,
        'toString': ScriptingHostFunction.sync((_) => id),
      };
    }

    return <String, Object?>{
      'string': ScriptingHostFunction.sync((_) => MiniAppCrypto.randomUuidV4().toUpperCase()),
      '__call__': ScriptingHostFunction.sync((_) => makeUuidInstance()),
      '__ctor__': ScriptingHostFunction.sync((_) => makeUuidInstance()),
    };
  }

  /// Official Scripting `SharedAudioSession` bridge.
  Map<String, Object?> _buildSharedAudioSessionApi() {
    final listeners = <ScriptingCallable>[];
    return <String, Object?>{
      'currentRoute': const <String, Object?>{
        'outputs': <Object?>[
          <String, Object?>{
            'portType': 'builtInSpeaker',
            'portName': 'Speaker',
            'channels': 2,
          },
        ],
        'inputs': <Object?>[],
      },
      'addRouteChangeListener': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is ScriptingCallable) {
          listeners.add(args[0] as ScriptingCallable);
        }
        return null;
      }),
      'removeRouteChangeListener': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty) listeners.remove(args[0]);
        return null;
      }),
      'setCategory': ScriptingHostFunction.async((_) async => true),
      'setActive': ScriptingHostFunction.async((_) async => true),
    };
  }

  /// Official Scripting `DragGesture(opts)` chainable gesture descriptor.
  ScriptingHostFunction _buildDragGestureApi() {
    return ScriptingHostFunction.sync((args) {
      final opts = args.isNotEmpty && args[0] is Map
          ? Map<String, Object?>.from(args[0] as Map)
          : <String, Object?>{};
      late final Map<String, Object?> g;
      g = <String, Object?>{
        '__gb_gesture__': 'drag',
        ...opts,
        'onChanged': ScriptingHostFunction.sync((a) {
          g['onChangedHandler'] = a.isNotEmpty ? a[0] : null;
          return g;
        }),
        'onEnded': ScriptingHostFunction.sync((a) {
          g['onEndedHandler'] = a.isNotEmpty ? a[0] : null;
          return g;
        }),
        'updating': ScriptingHostFunction.sync((a) {
          g['updatingHandler'] = a.isNotEmpty ? a[0] : null;
          return g;
        }),
      };
      return g;
    });
  }

  /// Official Scripting `VideoPlaybackController` (capabilities + playback session bridge).
  Map<String, Object?> _buildVideoPlaybackControllerApi(ScriptingEngine engine) {
    Map<String, Object?> capabilitiesPayload() => const <String, Object?>{
          'system': true,
          'native': <String, Object?>{
            'available': false,
            'reason': 'GrassBag 使用跨端原生播放与外部播放器桥接',
            'dualLayerDolbyAvailable': false,
          },
          'nativeSpatialOutputLayouts': <Object?>[],
          'nativeObjectAudioFormats': <Object?>[],
          'nativeHeightAudioFormats': <Object?>[],
          'nativePictureInPicture': false,
          'nativeBackgroundAudio': false,
        };

    Map<String, Object?> createControllerInstance() {
      String? currentUrl;
      var playing = false;
      var currentTime = 0.0;
      var duration = 0.0;
      var rate = 1.0;
      var volume = 1.0;
      var muted = false;
      final listeners = <String, List<ScriptingCallable>>{};
      late final Map<String, Object?> ctrl;

      void emit(String type, [Object? payload]) {
        for (final fn in List<ScriptingCallable>.of(listeners[type] ?? const [])) {
          unawaited(engine.invokeCallback(fn, [payload]));
        }
      }

      ctrl = <String, Object?>{
        '__gb_video_controller__': true,
        'state': 'idle',
        'currentTime': currentTime,
        'duration': duration,
        'rate': rate,
        'volume': volume,
        'muted': muted,
        'url': currentUrl,
        'mediaInfo': null,
        'getCapabilities': ScriptingHostFunction.sync((_) => capabilitiesPayload()),
        'open': ScriptingHostFunction.async((args) async {
          final src = args.isNotEmpty ? args[0] : null;
          String? rawUrl;
          if (src is String) {
            rawUrl = src;
          } else if (src is Map) {
            rawUrl = (src['url'] ?? src['uri'] ?? src['filePath'])?.toString();
          }
          final safeUri = _validateMiniAppExternalHttpUrl(
            rawUrl ?? '',
            blockRestrictedHosts: true,
          );
          currentUrl = safeUri.toString();
          ctrl['url'] = currentUrl;
          ctrl['state'] = 'ready';
          engine.triggerRerender();
          emit('ready', <String, Object?>{'url': currentUrl});
          return true;
        }),
        'play': ScriptingHostFunction.async((_) async {
          playing = true;
          ctrl['state'] = 'playing';
          emit('stateChange', 'playing');
          return true;
        }),
        'pause': ScriptingHostFunction.async((_) async {
          playing = false;
          ctrl['state'] = 'paused';
          emit('stateChange', 'paused');
          return true;
        }),
        'seek': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is num) {
            final target = (args[0] as num).toDouble();
            if (!target.isFinite) return false;
            currentTime = target < 0.0 ? 0.0 : target;
            ctrl['currentTime'] = currentTime;
            return true;
          }
          return false;
        }),
        'setRate': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is num) {
            final nextRate = (args[0] as num).toDouble();
            if (!nextRate.isFinite) return false;
            rate = nextRate.clamp(0.25, 4.0);
            ctrl['rate'] = rate;
            return true;
          }
          return false;
        }),
        'setVolume': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is num) {
            final nextVolume = (args[0] as num).toDouble();
            if (!nextVolume.isFinite) return false;
            volume = nextVolume.clamp(0.0, 1.0);
            ctrl['volume'] = volume;
            return true;
          }
          return false;
        }),
        'stop': ScriptingHostFunction.async((_) async {
          playing = false;
          ctrl['state'] = 'stopped';
          return true;
        }),
        'dispose': ScriptingHostFunction.async((_) async {
          playing = false;
          listeners.clear();
          ctrl['state'] = 'disposed';
          return null;
        }),
        'isPlaying': ScriptingHostFunction.sync((_) => playing),
        'addEventListener': ScriptingHostFunction.sync((args) {
          if (args.length >= 2 && args[1] is ScriptingCallable) {
            listeners
                .putIfAbsent(args[0].toString(), () => <ScriptingCallable>[])
                .add(args[1] as ScriptingCallable);
          }
          return null;
        }),
        'removeEventListener': ScriptingHostFunction.sync((args) {
          if (args.length >= 2) listeners[args[0].toString()]?.remove(args[1]);
          return null;
        }),
      };
      return ctrl;
    }

    return <String, Object?>{
      'getCapabilities': ScriptingHostFunction.sync((_) => capabilitiesPayload()),
      '__ctor__': ScriptingHostFunction.sync((_) => createControllerInstance()),
    };
  }

  /// Real cross-platform WebSocket (`dart:io` on macOS/iOS/Android + browser `window.WebSocket` on Web).
  Map<String, Object?> _buildWebSocketApi(ScriptingEngine engine) {
    return <String, Object?>{
      '__gb_builtin_type__': 'WebSocket',
      'CONNECTING': 0,
      'OPEN': 1,
      'CLOSING': 2,
      'CLOSED': 3,
      '__ctor__': ScriptingHostFunction.sync((args) {
        final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        List<String>? protocols;
        if (args.length > 1) {
          if (args[1] is String && (args[1] as String).trim().isNotEmpty) {
            protocols = [(args[1] as String).trim()];
          } else if (args[1] is List) {
            protocols = (args[1] as List)
                .map((e) => e?.toString().trim() ?? '')
                .where((s) => s.isNotEmpty)
                .toList();
          }
        }
        _openWebSockets.removeWhere((h) => h.readyState == 3);
        if (_openWebSockets.length + _pendingWebSockets >= maxOpenWebSockets) {
          throw StateError('WebSocket 并发连接数已达到安全上限 ($maxOpenWebSockets)');
        }
        _pendingWebSockets++;
        var pendingReleased = false;
        void releasePending() {
          if (!pendingReleased) {
            pendingReleased = true;
            if (_pendingWebSockets > 0) _pendingWebSockets--;
          }
        }

        final listeners = <String, List<ScriptingCallable>>{};
        final preConnectQueue = <Object>[];
        MiniAppWebSocketHandle? handle;
        var closeRequested = false;
        var closeEmitted = false;
        var closeCode = 1000;
        var closeReason = '';

        late final Map<String, Object?> wsObj;

        void emit(String type, Map<String, Object?> event) {
          if (_disposed || engine.disposed) return;
          if (type == 'close') {
            if (closeEmitted) return;
            closeEmitted = true;
          }
          final propHandler = wsObj['on$type'];
          if (propHandler is ScriptingCallable) {
            unawaited(engine.invokeCallback(propHandler, [event]));
          }
          for (final fn in List<ScriptingCallable>.of(listeners[type] ?? const [])) {
            unawaited(engine.invokeCallback(fn, [event]));
          }
        }

        wsObj = <String, Object?>{
          '__gb_ws__': true,
          'url': url,
          'readyState': 0,
          'CONNECTING': 0,
          'OPEN': 1,
          'CLOSING': 2,
          'CLOSED': 3,
          'onopen': null,
          'onmessage': null,
          'onerror': null,
          'onclose': null,
          'send': ScriptingHostFunction.sync((sArgs) {
            if (sArgs.isEmpty || wsObj['readyState'] == 2 || wsObj['readyState'] == 3) return null;
            final raw = sArgs[0];
            final Object payload;
            if (raw is Uint8List) {
              payload = raw;
            } else if (raw is Map &&
                (raw['__gb_uint8__'] is List<int> ||
                    raw['__gb_blob__'] is List<int> ||
                    raw['__gb_data__'] is Uint8List)) {
              payload = _coerceBytes(raw);
            } else {
              payload = raw?.toString() ?? '';
            }
            final h = handle;
            if (h != null) {
              h.send(payload);
            } else if (preConnectQueue.length < 64) {
              preConnectQueue.add(payload);
            }
            return null;
          }),
          'close': ScriptingHostFunction.sync((cArgs) {
            if (wsObj['readyState'] == 3) return null;
            closeRequested = true;
            closeCode = cArgs.isNotEmpty ? _toSafeInt(cArgs[0], fallback: 1000) : 1000;
            closeReason = cArgs.length > 1 ? cArgs[1]?.toString() ?? '' : '';
            wsObj['readyState'] = 2;
            final h = handle;
            if (h != null) {
              h.close(closeCode, closeReason);
              wsObj['readyState'] = h.readyState;
              if (h.readyState == 3) {
                _openWebSockets.remove(h);
                emit('close', <String, Object?>{
                  'type': 'close',
                  'code': closeCode,
                  'reason': closeReason,
                  'wasClean': true,
                });
              }
            } else {
              releasePending();
              wsObj['readyState'] = 3;
              emit('close', <String, Object?>{
                'type': 'close',
                'code': closeCode,
                'reason': closeReason,
                'wasClean': true,
              });
            }
            return null;
          }),
          'addEventListener': ScriptingHostFunction.sync((a) {
            if (a.length >= 2 && a[1] is ScriptingCallable) {
              listeners
                  .putIfAbsent(a[0].toString(), () => <ScriptingCallable>[])
                  .add(a[1] as ScriptingCallable);
            }
            return null;
          }),
          'removeEventListener': ScriptingHostFunction.sync((a) {
            if (a.length >= 2) listeners[a[0].toString()]?.remove(a[1]);
            return null;
          }),
        };

        unawaited(() async {
          try {
            await _requirePermission(
              GbMiniAppPermission.network,
              reason: '建立 WebSocket 连接 $url',
            );
          } catch (e) {
            releasePending();
            wsObj['readyState'] = 3;
            emit('error', <String, Object?>{'message': e.toString()});
            emit('close', <String, Object?>{'code': 1008, 'reason': e.toString(), 'wasClean': false});
            return;
          }
          if (_disposed || engine.disposed || closeRequested) {
            releasePending();
            wsObj['readyState'] = 3;
            return;
          }
          _openWebSockets.removeWhere((h) => h.readyState == 3);
          if (_openWebSockets.length >= maxOpenWebSockets) {
            releasePending();
            wsObj['readyState'] = 3;
            const msg = 'WebSocket 并发连接数已达到安全上限 ($maxOpenWebSockets)';
            emit('error', <String, Object?>{'message': msg});
            emit('close', <String, Object?>{'code': 1008, 'reason': msg, 'wasClean': false});
            return;
          }
          late final MiniAppWebSocketHandle created;
          created = MiniAppWebSocketHandle.connect(
            url,
            protocols: protocols,
            onOpen: () {
              wsObj['readyState'] = 1;
              if (preConnectQueue.isNotEmpty) {
                for (final item in List<Object>.of(preConnectQueue)) {
                  created.send(item);
                }
                preConnectQueue.clear();
              }
              emit('open', <String, Object?>{'type': 'open'});
            },
            onMessage: (data) {
              final jsData = data is Uint8List ? ScriptingEngine.createJsUint8Array(data) : data;
              emit('message', <String, Object?>{'type': 'message', 'data': jsData});
            },
            onError: (err) {
              emit('error', <String, Object?>{'type': 'error', 'message': err});
            },
            onClose: (code, reason) {
              wsObj['readyState'] = 3;
              _openWebSockets.remove(created);
              emit('close', <String, Object?>{
                'type': 'close',
                'code': code,
                'reason': reason,
                'wasClean': code == 1000,
              });
            },
          );
          handle = created;
          _openWebSockets.add(created);
          releasePending();
        }());

        return wsObj;
      }),
    };
  }

  Map<String, Object?> _buildEventSourceApi(ScriptingEngine engine) {
    return <String, Object?>{
      '__gb_builtin_type__': 'EventSource',
      'CONNECTING': MiniAppEventSourceHandle.connecting,
      'OPEN': MiniAppEventSourceHandle.open,
      'CLOSED': MiniAppEventSourceHandle.closed,
      '__ctor__': ScriptingHostFunction.sync((args) {
        final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final opts = args.length > 1 && args[1] is Map
            ? args[1] as Map
            : const <Object?, Object?>{};
        final withCredentials = opts['withCredentials'] == true;
        final headers = <String, String>{};
        if (opts['headers'] is Map) {
          (opts['headers'] as Map).forEach((k, v) {
            final key = k?.toString().trim() ?? '';
            if (key.isNotEmpty && v != null) headers[key] = v.toString();
          });
        }
        final lastEventIdOpt = opts['lastEventId']?.toString();
        final connectTimeoutMs = _tryToSafeInt(opts['timeoutMs']);

        _openEventSources.removeWhere((h) => h.readyState == MiniAppEventSourceHandle.closed);
        if (_openEventSources.length + _pendingEventSources >= maxOpenEventSources) {
          throw StateError('EventSource 并发连接数已达到安全上限 ($maxOpenEventSources)');
        }
        _pendingEventSources++;
        var pendingReleased = false;
        void releasePending() {
          if (!pendingReleased) {
            pendingReleased = true;
            if (_pendingEventSources > 0) _pendingEventSources--;
          }
        }

        final listeners = <String, List<ScriptingCallable>>{};
        MiniAppEventSourceHandle? handle;
        var closeRequested = false;

        late final Map<String, Object?> esObj;

        void emit(String type, Map<String, Object?> event) {
          if (_disposed || engine.disposed) return;
          if (type == 'open' || type == 'message' || type == 'error') {
            final propHandler = esObj['on$type'];
            if (propHandler is ScriptingCallable) {
              unawaited(engine.invokeCallback(propHandler, [event]));
            }
          }
          for (final fn in List<ScriptingCallable>.of(listeners[type] ?? const [])) {
            unawaited(engine.invokeCallback(fn, [event]));
          }
        }

        esObj = <String, Object?>{
          '__gb_eventsource__': true,
          'url': url,
          'withCredentials': withCredentials,
          'readyState': MiniAppEventSourceHandle.connecting,
          'lastEventId': lastEventIdOpt ?? '',
          'CONNECTING': MiniAppEventSourceHandle.connecting,
          'OPEN': MiniAppEventSourceHandle.open,
          'CLOSED': MiniAppEventSourceHandle.closed,
          'onopen': null,
          'onmessage': null,
          'onerror': null,
          'close': ScriptingHostFunction.sync((_) {
            if (esObj['readyState'] == MiniAppEventSourceHandle.closed) return null;
            closeRequested = true;
            esObj['readyState'] = MiniAppEventSourceHandle.closed;
            final h = handle;
            if (h != null) {
              h.close();
              _openEventSources.remove(h);
            } else {
              releasePending();
            }
            return null;
          }),
          'addEventListener': ScriptingHostFunction.sync((lArgs) {
            if (lArgs.length < 2 || lArgs[1] is! ScriptingCallable) return null;
            final type = lArgs[0]?.toString() ?? '';
            if (type.isEmpty) return null;
            listeners.putIfAbsent(type, () => <ScriptingCallable>[]).add(
                  lArgs[1] as ScriptingCallable,
                );
            return null;
          }),
          'removeEventListener': ScriptingHostFunction.sync((lArgs) {
            if (lArgs.length < 2) return null;
            final type = lArgs[0]?.toString() ?? '';
            listeners[type]?.remove(lArgs[1]);
            return null;
          }),
        };

        unawaited(() async {
          // Defer to the next event-loop turn so the caller can attach
          // `onopen` / `onmessage` / `onerror` / `addEventListener` right after `new EventSource(...)`.
          await Future<void>.delayed(Duration.zero);
          if (_disposed || engine.disposed || closeRequested) {
            releasePending();
            esObj['readyState'] = MiniAppEventSourceHandle.closed;
            return;
          }
          try {
            await _requirePermission(
              GbMiniAppPermission.network,
              reason: '建立 EventSource (SSE) 实时流连接：$url',
            );
          } catch (e) {
            releasePending();
            esObj['readyState'] = MiniAppEventSourceHandle.closed;
            emit('error', <String, Object?>{'type': 'error', 'message': e.toString()});
            return;
          }
          if (_disposed || engine.disposed || closeRequested) {
            releasePending();
            esObj['readyState'] = MiniAppEventSourceHandle.closed;
            return;
          }
          late final MiniAppEventSourceHandle created;
          created = MiniAppEventSourceHandle.connect(
            url,
            headers: headers,
            withCredentials: withCredentials,
            lastEventId: lastEventIdOpt,
            connectTimeout: connectTimeoutMs != null && connectTimeoutMs > 0
                ? Duration(milliseconds: connectTimeoutMs.clamp(500, 120000))
                : const Duration(seconds: 20),
            onOpen: () {
              esObj['readyState'] = MiniAppEventSourceHandle.open;
              emit('open', <String, Object?>{'type': 'open'});
            },
            onEvent: (ev) {
              esObj['lastEventId'] = ev.lastEventId;
              final eventType = ev.type.isEmpty ? 'message' : ev.type;
              emit(eventType, <String, Object?>{
                'type': eventType,
                'data': ev.data,
                'lastEventId': ev.lastEventId,
                if (ev.id != null) 'id': ev.id,
                if (ev.origin != null) 'origin': ev.origin,
                if (ev.retryMs != null) 'retry': ev.retryMs,
              });
            },
            onError: (err) {
              emit('error', <String, Object?>{'type': 'error', 'message': err});
            },
            onClose: () {
              esObj['readyState'] = MiniAppEventSourceHandle.closed;
              _openEventSources.remove(created);
            },
          );
          handle = created;
          _openEventSources.add(created);
          releasePending();
        }());

        return esObj;
      }),
    };
  }

  /// Executes an isolated ephemeral AI completion for embedded Mini-App AI calls
  /// (`GrassBag.ai.ask` / `askJson` / `stream` / `Assistant.requestStructuredData`) without
  /// polluting the user's main GrassBag chat history.
  Future<String> _runEphemeralAiQuery(
    String prompt, {
    String? system,
    String? presetId,
    String? providerId,
    String? modelId,
    void Function(String delta, String fullText)? onChunk,
  }) async {
    final cleanPrompt = prompt.trim();
    if (cleanPrompt.isEmpty) return '';
    if (aiResponder != null) {
      return aiResponder!(
        cleanPrompt,
        system: system,
        presetId: presetId,
        providerId: providerId,
        modelId: modelId,
        onChunk: onChunk,
      );
    }
    if (_disposed) {
      throw StateError('小程序已关闭，AI 请求已取消');
    }
    final appCtrl = readAppController?.call();
    final appState = readAppState?.call();
    final client = appCtrl?.liveClient;
    if (client == null || appState?.connectionPhase != ConnectionPhase.connected) {
      final kernelName = appState?.kernel.descriptor.effectiveShortName ?? '核心';
      throw StateError('当前未连接到 $kernelName AI 服务，无法执行 GrassBag.ai 请求');
    }

    final effectivePreset = (presetId != null && presetId.trim().isNotEmpty)
        ? presetId.trim()
        : (appState!.activePresetId.isNotEmpty ? appState.activePresetId : 'standard');
    final fullPrompt = (system != null && system.trim().isNotEmpty)
        ? '[System Instructions]\n${system.trim()}\n\n[User Request]\n$cleanPrompt'
        : cleanPrompt;

    final summary = await client.createSession(
      title: 'MiniApp AI · ${package.name}',
      presetId: effectivePreset,
      provider: providerId,
      model: modelId,
      ephemeral: true,
    );
    final sid = summary.id;
    if (_disposed) {
      unawaited(
        client.deleteSession(sid, ephemeral: true).catchError((_) => <String, dynamic>{}),
      );
      throw StateError('小程序已关闭，AI 请求已取消');
    }

    final channel = 'session:$sid';
    final reducer = TurnStreamReducer();
    final completer = Completer<String>();
    completer.future.ignore();
    var lastText = '';
    StreamSubscription<StreamFrame>? sub;
    Timer? pollTimer;
    Timer? timeoutTimer;
    var subscribed = false;
    var cleanedUp = false;
    Future<void>? subCancelFuture;

    void emitProgress(String nextText) {
      if (_disposed || completer.isCompleted) return;
      if (nextText.length > lastText.length && nextText.startsWith(lastText)) {
        final delta = nextText.substring(lastText.length);
        lastText = nextText;
        onChunk?.call(delta, nextText);
      } else if (nextText != lastText && nextText.isNotEmpty) {
        lastText = nextText;
        onChunk?.call(nextText, nextText);
      }
    }

    void cleanupResources() {
      if (cleanedUp) return;
      cleanedUp = true;
      pollTimer?.cancel();
      pollTimer = null;
      timeoutTimer?.cancel();
      timeoutTimer = null;
      final activeSub = sub;
      sub = null;
      if (activeSub != null) {
        subCancelFuture = activeSub.cancel();
        unawaited(subCancelFuture);
      }
      if (subscribed) {
        subscribed = false;
        try {
          client.stream.unsubscribe(channel);
        } catch (_) {}
      }
      unawaited(
        client.deleteSession(sid, ephemeral: true).catchError((_) => <String, dynamic>{}),
      );
    }

    void completeWith(String text, [Object? error, StackTrace? stackTrace]) {
      if (completer.isCompleted) return;
      pollTimer?.cancel();
      pollTimer = null;
      timeoutTimer?.cancel();
      timeoutTimer = null;
      if (error != null) {
        completer.completeError(error, stackTrace);
      } else {
        completer.complete(text);
      }
    }

    String extractFrameMessage(Map<String, dynamic>? data, String fallback) {
      if (data != null) {
        final direct = data['errorMessage'] ?? data['message'];
        if (direct != null && direct.toString().trim().isNotEmpty) {
          return direct.toString().trim();
        }
        final err = data['error'];
        if (err is Map) {
          final nested = err['message'] ?? err['detail'] ?? err['error'];
          if (nested != null && nested.toString().trim().isNotEmpty) {
            return nested.toString().trim();
          }
        } else if (err != null && err != false && err.toString().trim().isNotEmpty) {
          return err.toString().trim();
        }
      }
      if (reducer.turns.isNotEmpty) {
        final turnErr = reducer.turns.last.errorMessage ?? reducer.turns.last.errorCode;
        if (turnErr != null && turnErr.trim().isNotEmpty) {
          return turnErr.trim();
        }
      }
      return fallback;
    }

    late final VoidCallback cancelQuery;
    cancelQuery = () {
      _activeEphemeralAiCancels.remove(cancelQuery);
      cleanupResources();
      completeWith('', StateError('小程序已关闭，AI 请求已取消'));
    };
    _activeEphemeralAiCancels.add(cancelQuery);

    try {
      client.stream.subscribe(channel, force: true);
      subscribed = true;
      sub = client.stream.frames.listen((frame) {
        if (completer.isCompleted || frame.channel != channel) return;
        if (reducer.apply(frame) && reducer.turns.isNotEmpty) {
          final turn = reducer.turns.last;
          emitProgress(turn.assistantText);
          final st = turn.status.toLowerCase();
          if (st == 'completed' || st == 'done' || st == 'idle') {
            completeWith(turn.assistantText);
          } else if (st == 'error' || st == 'failed') {
            completeWith('', StateError(turn.errorMessage ?? turn.errorCode ?? 'AI 执行失败'));
          } else if (st == 'cancelled' || st == 'aborted') {
            completeWith('', StateError(turn.errorMessage ?? 'AI 请求已取消'));
          }
        }
        if (completer.isCompleted) return;
        final ft = (frame.type ?? '').toLowerCase();
        if (ft == 'turn.end' ||
            ft == 'turn.completed' ||
            ft == 'turn_end' ||
            ft == 'session_idle' ||
            ft == 'turn_done') {
          final data = frame.dataMap;
          final rawReason = data?['reason'] ?? data?['status'];
          final reason = (rawReason is Map
                  ? (rawReason['kind'] ?? rawReason['status'] ?? '')
                  : (rawReason ?? ''))
              .toString()
              .toLowerCase();
          if (reason == 'cancelled' || reason == 'aborted') {
            completeWith('', StateError(extractFrameMessage(data, 'AI 请求已取消')));
          } else if (reason == 'error' || reason == 'failed' || data?['error'] != null) {
            completeWith('', StateError(extractFrameMessage(data, 'AI 生成出错')));
          } else {
            final text = reducer.turns.isNotEmpty ? reducer.turns.last.assistantText : lastText;
            emitProgress(text);
            completeWith(text);
          }
        } else if (ft == 'turn.error' || ft == 'turn_error' || ft == 'error') {
          completeWith('', StateError(extractFrameMessage(frame.dataMap, 'AI 生成出错')));
        } else if (ft == 'turn.cancelled' ||
            ft == 'turn_cancelled' ||
            ft == 'cancelled' ||
            ft == 'aborted') {
          completeWith('', StateError(extractFrameMessage(frame.dataMap, 'AI 请求已取消')));
        }
      });

      pollTimer = Timer.periodic(ephemeralAiPollInterval, (_) async {
        if (_disposed || completer.isCompleted) return;
        try {
          final resp = await client.getSessionTurns(sid);
          if (_disposed || completer.isCompleted || resp.turns.isEmpty) return;
          final turn = resp.turns.last;
          emitProgress(turn.assistantText);
          final st = turn.status.toLowerCase();
          if (st == 'completed' || st == 'done' || st == 'idle') {
            completeWith(turn.assistantText);
          } else if (st == 'error' || st == 'failed') {
            completeWith('', StateError(turn.errorMessage ?? turn.errorCode ?? 'AI 执行失败'));
          } else if (st == 'cancelled' || st == 'aborted') {
            completeWith('', StateError(turn.errorMessage ?? 'AI 请求已取消'));
          }
        } catch (_) {}
      });

      timeoutTimer = Timer(ephemeralAiTimeout, () {
        completeWith(
          lastText.isNotEmpty ? lastText : '',
          lastText.isNotEmpty ? null : TimeoutException('AI 请求超时'),
        );
      });

      unawaited(
        client.sendMessage(sid, text: fullPrompt).catchError((Object e, StackTrace st) {
          completeWith('', e, st);
          return <String, dynamic>{};
        }),
      );
      return await completer.future;
    } finally {
      _activeEphemeralAiCancels.remove(cancelQuery);
      cleanupResources();
      if (subCancelFuture != null) {
        try {
          await subCancelFuture;
        } catch (_) {}
      }
    }
  }

  static Object? _extractJsonFromAiReply(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return <String, Object?>{};
    // 1. Direct JSON
    if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
        (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
      try {
        return jsonDecode(trimmed);
      } catch (_) {}
    }
    // 2. Fenced ```json ... ```
    final fence = RegExp(r'```(?:json)?\s*\r?\n([\s\S]*?)```', caseSensitive: false)
        .firstMatch(trimmed);
    if (fence != null) {
      final body = (fence.group(1) ?? '').trim();
      try {
        return jsonDecode(body);
      } catch (_) {}
    }
    // 3. First `{ ... }` or `[ ... ]` slice
    final firstBrace = trimmed.indexOf('{');
    final lastBrace = trimmed.lastIndexOf('}');
    if (firstBrace >= 0 && lastBrace > firstBrace) {
      try {
        return jsonDecode(trimmed.substring(firstBrace, lastBrace + 1));
      } catch (_) {}
    }
    final firstArr = trimmed.indexOf('[');
    final lastArr = trimmed.lastIndexOf(']');
    if (firstArr >= 0 && lastArr > firstArr) {
      try {
        return jsonDecode(trimmed.substring(firstArr, lastArr + 1));
      } catch (_) {}
    }
    return <String, Object?>{'text': trimmed};
  }

  Map<String, Object?> _buildSkillsSdkApi() {
    return <String, Object?>{
      'register': ScriptingHostFunction.sync((args) {
        if (args.isEmpty || args[0] is! Map) return false;
        final raw = Map<String, dynamic>.from(args[0] as Map);
        final rawId = (raw['id'] ?? raw['name'] ?? '').toString().trim();
        final handler = raw['handler'] ?? raw['execute'] ?? raw['run'];
        if (rawId.isEmpty || handler is! ScriptingCallable) return false;
        final safeSpec = <String, dynamic>{
          for (final e in raw.entries)
            if (e.value is! ScriptingCallable) e.key: e.value,
          'id': rawId,
        };
        runtimeSkills[rawId] = (spec: safeSpec, handler: handler);
        if (!validationOnly) onRuntimeSkillRegistered?.call(package.id, package.name, safeSpec);
        return true;
      }),
      'unregister': ScriptingHostFunction.sync((args) {
        final id = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (id.isEmpty) return false;
        return runtimeSkills.remove(id) != null;
      }),
      'list': ScriptingHostFunction.sync((_) {
        if (!validationOnly && onListAllSkills != null) {
          return onListAllSkills!();
        }
        return [for (final e in runtimeSkills.values) e.spec];
      }),
      'invoke': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.ai, reason: '跨小程序调用已注册 AI 技能');
        final targetApp = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final targetSkill = args.length > 1 ? args[1]?.toString().trim() ?? '' : '';
        final callArgs = args.length > 2 && args[2] is Map
            ? Map<String, dynamic>.from(args[2] as Map)
            : <String, dynamic>{};
        if (targetApp.isEmpty || targetSkill.isEmpty) {
          throw ArgumentError('GrassBag.skills.invoke(appId, skillId, args) 需要 appId 与 skillId');
        }
        if (onCrossAppSkillInvoke != null) {
          return onCrossAppSkillInvoke!(targetApp, targetSkill, callArgs);
        }
        throw StateError('技能调度器尚未就绪');
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 12. GrassBag Exclusive Superpowers SDK (`GrassBag` & `gb`)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildGrassBagSuperpowersApi(ScriptingEngine engine) {
    final skillsApi = _buildSkillsSdkApi();
    final agentApi = _buildGrassBagAgentApi(engine);
    final mcpApi = _buildGrassBagMcpApi();
    final phoneControlApi = _buildGrassBagPhoneControlApi();
    final meshApi = _buildGrassBagMeshApi();
    return <String, Object?>{
      'version': '4.0.0',
      'protocolVersion': kGbUiProtocolVersion,
      'skills': skillsApi,
      'skill': skillsApi,
      'agent': agentApi,
      'mcp': mcpApi,
      'phoneControl': phoneControlApi,
      'mesh': meshApi,

      // GrassBag.ai — Embedded isolated AI completions (`ask`/`askJson`/`stream`/`summarize`)
      // + main chat dispatch (`sendToChat`) + model/session discovery!
      'ai': <String, Object?>{
        'ask': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '调用 GrassBag 内置 AI 能力');
          final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
          return _runEphemeralAiQuery(
            prompt,
            system: opts['system']?.toString(),
            presetId: opts['presetId']?.toString(),
            providerId: opts['provider']?.toString(),
            modelId: opts['model']?.toString(),
          );
        }),
        'askJson': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '调用 GrassBag 结构化 JSON AI 能力');
          final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
          final schemaHint = opts['schema'] != null
              ? '\n请严格遵循以下 JSON Schema：\n${jsonEncode(opts['schema'])}'
              : '';
          final sys = '${opts['system'] ?? ''}\n你必须仅返回合法 JSON，不要附加任何解释或 Markdown 前后缀。$schemaHint'.trim();
          final reply = await _runEphemeralAiQuery(
            prompt,
            system: sys,
            presetId: opts['presetId']?.toString(),
            providerId: opts['provider']?.toString(),
            modelId: opts['model']?.toString(),
          );
          return _extractJsonFromAiReply(reply);
        }),
        'stream': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '流式调用 GrassBag 内置 AI');
          final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final onChunk = args.length > 1 && args[1] is ScriptingCallable
              ? args[1] as ScriptingCallable
              : null;
          final opts = args.length > 2 && args[2] is Map ? args[2] as Map : const <Object?, Object?>{};
          return _runEphemeralAiQuery(
            prompt,
            system: opts['system']?.toString(),
            presetId: opts['presetId']?.toString(),
            providerId: opts['provider']?.toString(),
            modelId: opts['model']?.toString(),
            onChunk: onChunk == null
                ? null
                : (delta, full) {
                    try {
                      onChunk.callSync([delta, full]);
                    } catch (_) {}
                  },
          );
        }),
        'summarize': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '调用 GrassBag AI 摘要');
          final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
          final style = opts['style']?.toString() ?? '简洁要点';
          return _runEphemeralAiQuery(
            '请用中文按「$style」风格总结以下内容：\n\n$text',
            presetId: opts['presetId']?.toString(),
          );
        }),
        'sendToChat': ScriptingHostFunction.async((args) async {
          if (_disposed || validationOnly || homeShortcut || stillInstalled?.call() == false) return false;
          final prompt = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
          return _chatHandoff.send(
            prompt,
            package: package,
            source: readAppState?.call(),
            controller: readAppController?.call(),
            context: _ctx,
            current: () => !_disposed && stillInstalled?.call() != false,
            toast: _emitToast,
            onSendPrompt: onSendPrompt,
            onAccepted: onChatAccepted,
          );
        }),
        'activeModel': ScriptingHostFunction.sync((_) {
          final st = readAppState?.call();
          return <String, Object?>{
            'id': st?.activeModelId ?? '',
            'provider': st?.activeModelProvider ?? '',
            'name': st?.modelName ?? '默认模型',
            'effort': st?.modelEffort ?? '',
          };
        }),
        'listSessions': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '读取 GrassBag 会话列表');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final s in st.sessions.take(50))
              <String, Object?>{
                'id': s.id,
                'title': s.title,
                'workspace': s.workspaceName ?? s.cwd ?? '',
                'running': s.running,
                'pendingApproval': s.pendingApproval,
                'updatedAt': s.updatedAt,
              },
          ];
        }),
        'listModels': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '读取可用 AI 模型列表');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final g in st.modelGroups)
              <String, Object?>{
                'provider': g.id,
                'name': g.name,
                'models': [
                  for (final m in g.models)
                    <String, Object?>{'id': m.id, 'name': m.name},
                ],
              },
          ];
        }),
      },

      // GrassBag.workspace — Inspect DSH workspace files, diffs, and workspaces!
      'workspace': <String, Object?>{
        'current': ScriptingHostFunction.sync((_) {
          final st = readAppState?.call();
          return <String, Object?>{
            'path': st?.activeWorkspace ?? '',
            'name': st?.activeWorkspaceDisplayName ?? '默认工作区',
            'currentSubpath': st?.workspaceCurrentPath ?? '',
            'fileCount': st?.workspaceFiles.length ?? 0,
            'diffCount': st?.workspaceDiffs.length ?? 0,
          };
        }),
        'listWorkspaces': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.workspace, reason: '读取工作区列表');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final w in st.workspaces)
              <String, Object?>{
                'id': w.id,
                'name': w.name,
                'path': w.path,
                'branch': w.branch,
                'sessionCount': w.sessionCount,
              },
          ];
        }),
        'listFiles': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.workspace, reason: '浏览当前工作区文件');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final f in st.workspaceFiles.take(120))
              <String, Object?>{
                'name': f.name,
                'path': f.path,
                'isDir': f.isDir,
                'subtitle': f.subtitle,
              },
          ];
        }),
        'readFile': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.workspace, reason: '读取工作区源码文件');
          final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final ctrl = readAppController?.call();
          if (ctrl == null || path.isEmpty) {
            return <String, Object?>{'text': '', 'error': true};
          }
          return ctrl.readWorkspaceFilePage(path);
        }),
        'getDiffs': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.workspace, reason: '查看当前工作区 Git 变更');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final d in st.workspaceDiffs.take(80))
              <String, Object?>{
                'path': d.path,
                'summary': d.summary,
                'added': d.added,
                'removed': d.removed,
                'untracked': d.untracked,
              },
          ];
        }),
        'writeFile': ScriptingHostFunction.async((args) async {
          final rawPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
          final opts = args.length > 2 && args[2] is Map
              ? Map<String, Object?>.from(args[2] as Map)
              : const <String, Object?>{};
          await _requirePermission(
            GbMiniAppPermission.workspaceWrite,
            reason: '向当前工作区写入文件：$rawPath',
          );
          final safePath = _sanitizeWorkspaceRelPath(rawPath);
          if (safePath == null) {
            return const <String, Object?>{
              'ok': false,
              'blocked': true,
              'error': '非法工作区路径：禁止绝对路径或目录穿越 (..)',
            };
          }
          final override = workspaceWriteOverrideForTest;
          if (override != null) {
            return override(safePath, content, opts);
          }
          final ctrl = readAppController?.call();
          if (ctrl == null) {
            return const <String, Object?>{
              'ok': false,
              'available': false,
              'error': '尚未连接到宿主机工作区',
            };
          }
          final expectedMtime = opts['expectedMtimeMs'] is num
              ? opts['expectedMtimeMs'] as num
              : null;
          final res = await ctrl.writeWorkspaceFileContent(
            safePath,
            content,
            expectedMtimeMs: expectedMtime,
          );
          return <String, Object?>{
            'ok': res.ok,
            'path': safePath,
            if (res.mtimeMs != null) 'mtimeMs': res.mtimeMs,
            if (res.error != null) 'error': res.error,
          };
        }),
        'applyPatch': ScriptingHostFunction.async((args) async {
          final rawPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final patchSpec = args.length > 1 ? args[1] : null;
          await _requirePermission(
            GbMiniAppPermission.workspaceWrite,
            reason: '向工作区文件应用补丁：$rawPath',
          );
          final safePath = _sanitizeWorkspaceRelPath(rawPath);
          if (safePath == null) {
            return const <String, Object?>{
              'ok': false,
              'blocked': true,
              'error': '非法工作区路径：禁止绝对路径或目录穿越 (..)',
            };
          }
          final readOverride = workspaceReadOverrideForTest;
          final ctrl = readAppController?.call();
          final Map<String, Object?> readRes;
          if (readOverride != null) {
            readRes = await readOverride(safePath);
          } else if (ctrl != null) {
            final page = await ctrl.readWorkspaceFilePage(safePath);
            readRes = page.map((k, v) => MapEntry(k, v));
          } else {
            return const <String, Object?>{
              'ok': false,
              'available': false,
              'error': '尚未连接到宿主机工作区',
            };
          }
          if (readRes['error'] == true) {
            return <String, Object?>{
              'ok': false,
              'path': safePath,
              'error': readRes['message']?.toString() ?? '读取目标文件失败',
            };
          }
          final original = readRes['text']?.toString() ?? '';
          final applied = _applyWorkspacePatchText(original, patchSpec);
          if (!applied.ok) {
            return <String, Object?>{
              'ok': false,
              'path': safePath,
              'error': applied.error ?? '补丁应用失败',
            };
          }
          final writeOverride = workspaceWriteOverrideForTest;
          if (writeOverride != null) {
            final wr = await writeOverride(safePath, applied.content, const <String, Object?>{});
            return <String, Object?>{
              ...wr,
              'path': safePath,
              'replacements': applied.replacements,
            };
          }
          final res = await ctrl!.writeWorkspaceFileContent(safePath, applied.content);
          return <String, Object?>{
            'ok': res.ok,
            'path': safePath,
            'replacements': applied.replacements,
            if (res.mtimeMs != null) 'mtimeMs': res.mtimeMs,
            if (res.error != null) 'error': res.error,
          };
        }),
        'git': <String, Object?>{
          'status': ScriptingHostFunction.async((_) async {
            await _requirePermission(GbMiniAppPermission.workspace, reason: '查询工作区 Git 状态');
            final override = workspaceGitOverrideForTest;
            if (override != null) {
              return override('status', const <String, Object?>{});
            }
            final ctrl = readAppController?.call();
            if (ctrl == null) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'error': '尚未连接到宿主机工作区',
              };
            }
            final st = await ctrl.getWorkspaceGitStatus();
            return <String, Object?>{'ok': st['error'] == null, ...st};
          }),
          'diff': ScriptingHostFunction.async((args) async {
            await _requirePermission(GbMiniAppPermission.workspace, reason: '查询工作区 Git 差异');
            final opts = args.isNotEmpty && args[0] is Map
                ? Map<String, Object?>.from(args[0] as Map)
                : <String, Object?>{
                    if (args.isNotEmpty && args[0] is String) 'path': args[0].toString(),
                  };
            final override = workspaceGitOverrideForTest;
            if (override != null) {
              return override('diff', opts);
            }
            final st = readAppState?.call();
            if (st == null) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'diffs': <Object?>[],
                'error': '尚未连接到宿主机工作区',
              };
            }
            final filterPath = opts['path']?.toString().trim() ?? '';
            final items = <Object?>[
              for (final d in st.workspaceDiffs)
                if (filterPath.isEmpty || d.path == filterPath || d.path.contains(filterPath))
                  <String, Object?>{
                    'path': d.path,
                    'summary': d.summary,
                    'added': d.added,
                    'removed': d.removed,
                    'untracked': d.untracked,
                  },
            ];
            return <String, Object?>{'ok': true, 'diffs': items};
          }),
          'stage': ScriptingHostFunction.async((args) async {
            await _requirePermission(
              GbMiniAppPermission.workspaceWrite,
              reason: '暂存工作区 Git 变更',
            );
            final opts = args.isNotEmpty && args[0] is Map
                ? Map<String, Object?>.from(args[0] as Map)
                : const <String, Object?>{};
            final paths = opts['paths'] is List
                ? (opts['paths'] as List)
                    .map((e) => e?.toString().trim() ?? '')
                    .where((s) => s.isNotEmpty)
                    .toList()
                : null;
            final all = opts['all'] == true;
            final override = workspaceGitOverrideForTest;
            if (override != null) {
              return override('stage', <String, Object?>{
                if (paths != null) 'paths': paths,
                'all': all,
              });
            }
            final ctrl = readAppController?.call();
            if (ctrl == null) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'error': '尚未连接到宿主机工作区',
              };
            }
            final ok = await ctrl.stageWorkspaceGit(paths: paths, all: all);
            return <String, Object?>{'ok': ok};
          }),
        },
      },

      // GrassBag.host — Live DSH host telemetry, hosts list, SDUI RPC!
      'host': <String, Object?>{
        'active': ScriptingHostFunction.sync((_) {
          final st = readAppState?.call();
          final host = st?.activeHost;
          final connected = st?.connectionPhase == ConnectionPhase.connected;
          return <String, Object?>{
            'id': host?.id ?? 'local',
            'name': host?.name ?? '本机环境',
            'address': host?.address ?? '',
            'isLocal': host?.isLocal ?? true,
            'connected': connected,
            'status': connected ? '已连接' : '离线',
            'dshVersion': host?.dshVersion ?? '',
            'bridgeMode': (host?.bridged ?? false)
                ? 'gbridge'
                : ((host?.directMode ?? false) ? 'direct' : 'offline'),
          };
        }),
        'list': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.hostRpc, reason: '读取已配置的主机清单');
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final h in st.hosts)
              <String, Object?>{
                'id': h.id,
                'name': h.name,
                'address': h.address,
                'online': h.online,
                'isLocal': h.isLocal,
                'dshVersion': h.dshVersion,
              },
          ];
        }),
        'openSettings': ScriptingHostFunction.sync((_) {
          onOpenHostSettings?.call();
          return true;
        }),
        'invokeSduiAction': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.hostRpc, reason: '调用宿主机 SDUI 动作');
          final actionId = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final payload = args.length > 1 && args[1] is Map
              ? Map<String, dynamic>.from(args[1] as Map)
              : null;
          final ctrl = readAppController?.call();
          if (ctrl == null || actionId.isEmpty) return null;
          return ctrl.invokeSduiAction('miniapp:${package.id}', actionId, payload);
        }),
        'exec': ScriptingHostFunction.async((args) async {
          final command = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
          final opts = args.length > 1 && args[1] is Map
              ? Map<String, Object?>.from(args[1] as Map)
              : const <String, Object?>{};
          await _requirePermission(
            GbMiniAppPermission.hostExec,
            reason: '在宿主机安全执行命令：$command',
          );
          if (command.isEmpty) {
            return const <String, Object?>{'ok': false, 'error': '命令不能为空'};
          }
          final blockReason = _checkHostExecCommandSafety(command);
          if (blockReason != null) {
            return <String, Object?>{
              'ok': false,
              'blocked': true,
              'error': blockReason,
            };
          }
          final override = hostExecOverrideForTest;
          if (override != null) {
            return override(command, opts);
          }
          final ctrl = readAppController?.call();
          if (ctrl == null) {
            return const <String, Object?>{
              'ok': false,
              'available': false,
              'error': '当前未连接支持安全命令执行的宿主机',
            };
          }
          final cwd = opts['cwd']?.toString();
          final timeoutMs = _toSafeInt(opts['timeoutMs'], fallback: 15000, min: 500, max: 120000);
          final raw = await ctrl.invokeSduiAction(
            'miniapp:${package.id}',
            'host.exec',
            <String, dynamic>{
              'command': command,
              if (cwd != null && cwd.trim().isNotEmpty) 'cwd': cwd.trim(),
              'timeoutMs': timeoutMs,
            },
          );
          if (raw == null) {
            return const <String, Object?>{
              'ok': false,
              'available': false,
              'error': '宿主机未返回命令执行结果',
            };
          }
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map) {
              return decoded.map((k, v) => MapEntry(k.toString(), v));
            }
          } catch (_) {}
          return <String, Object?>{'ok': true, 'stdout': raw, 'exitCode': 0};
        }),
      },

      // GrassBag.cron — View & trigger DSH schedules!
      'cron': <String, Object?>{
        'list': ScriptingHostFunction.async((_) async {
          final kernelName =
              readAppState?.call()?.kernel.descriptor.effectiveShortName ?? '核心';
          await _requirePermission(
            GbMiniAppPermission.automation,
            reason: '读取 $kernelName 定时任务',
          );
          final st = readAppState?.call();
          if (st == null) return const <Object?>[];
          return <Object?>[
            for (final s in st.schedules)
              <String, Object?>{
                'id': s.id,
                'name': s.name,
                'cronExpr': s.cronExpr,
                'humanSchedule': s.humanSchedule,
                'enabled': s.enabled,
                'lastStatus': s.lastStatus,
                'lastRunAt': s.lastRunAt,
              },
          ];
        }),
        'runNow': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.automation, reason: '立即触发定时任务');
          final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final ctrl = readAppController?.call();
          if (ctrl == null || id.isEmpty) return false;
          await ctrl.runScheduleNow(id);
          return true;
        }),
      },

      // GrassBag.phone — Native OS permissions, Shizuku/ADB status & privileged shell (high-risk!)
      'phone': <String, Object?>{
        'getPermissions': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.phoneControl, reason: '读取系统与无障碍权限状态');
          final st = await GrassBagNativeBridge.instance.getPermissionsStatus();
          if (st == null) {
            return <String, Object?>{
              'available': false,
              'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
            };
          }
          return <String, Object?>{
            'available': true,
            'accessibilityEnabled': st.accessibilityEnabled,
            'overlayGranted': st.overlayGranted,
            'allFilesGranted': st.allFilesGranted,
            'batteryOptIgnored': st.batteryOptIgnored,
            'notificationsGranted': st.notificationsGranted,
            'cameraGranted': st.cameraGranted,
            'microphoneGranted': st.microphoneGranted,
            'adbPrivilegeReady': st.adbPrivilegeReady,
            'activePrivilegeChannel': st.activePrivilegeChannel,
          };
        }),
        'requestPermission': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.phoneControl, reason: '请求系统运行时权限');
          final target = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          if (target.isEmpty) return <String, Object?>{'granted': false};
          return GrassBagNativeBridge.instance.requestRuntimePermission(target);
        }),
        'openPermissionSettings': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.phoneControl, reason: '跳转系统权限设置页');
          final target = args.isNotEmpty ? args[0]?.toString() ?? 'app_details' : 'app_details';
          await GrassBagNativeBridge.instance.openPermissionSettings(target);
          return true;
        }),
        'getAdbStatus': ScriptingHostFunction.async((_) async {
          await _requirePermission(GbMiniAppPermission.phoneControl, reason: '查看 ADB / Shizuku 特权状态');
          final st = await GrassBagNativeBridge.instance.getAdbPrivilegeStatus();
          if (st == null) {
            return <String, Object?>{'privilegeReady': false, 'activeChannel': 'none'};
          }
          return <String, Object?>{
            'privilegeReady': st.privilegeReady,
            'activeChannel': st.activeChannel,
            'activeChannelLabel': st.activeChannelDetailLabel,
            'shizukuReady': st.shizukuReady,
            'adbConnected': st.adbConnected,
          };
        }),
        'execAdbShell': ScriptingHostFunction.async((args) async {
          final cmd = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
          await _requirePermission(
            GbMiniAppPermission.phoneControl,
            reason: '执行本机特权 Shell 命令：$cmd',
          );
          if (cmd.isEmpty) return <String, Object?>{'ok': false, 'error': '空命令'};
          return GrassBagNativeBridge.instance.execAdbPrivilegedShell(cmd);
        }),
      },

      // GrassBag.ui — Native Liquid Glass toast, haptics, theme info
      'ui': <String, Object?>{
        'toast': ScriptingHostFunction.sync((args) {
          final msg = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final toneRaw = args.length > 1 ? args[1]?.toString().toLowerCase() ?? 'info' : 'info';
          final tone = switch (toneRaw) {
            'ok' || 'good' || 'success' => ToastTone.ok,
            'warn' || 'warning' => ToastTone.warn,
            'error' || 'err' || 'danger' => ToastTone.error,
            _ => ToastTone.info,
          };
          _emitToast(msg, tone);
          return true;
        }),
        'haptic': ScriptingHostFunction.sync((args) {
          final style = args.isNotEmpty ? args[0]?.toString().toLowerCase() ?? 'light' : 'light';
          if (_isSyncPermitted(GbMiniAppPermission.haptics)) {
            switch (style) {
              case 'heavy':
                unawaited(HapticFeedback.heavyImpact());
              case 'medium':
                unawaited(HapticFeedback.mediumImpact());
              case 'selection':
                unawaited(HapticFeedback.selectionClick());
              default:
                unawaited(HapticFeedback.lightImpact());
            }
          }
          return true;
        }),
        'isDark': ScriptingHostFunction.sync((_) {
          final ctx = _ctx;
          return ctx != null ? Theme.of(ctx).brightness == Brightness.dark : true;
        }),
        'glassTier': ScriptingHostFunction.sync(
          (_) => readAppState?.call()?.glassTier.name ?? GrassBagGlassTier.liquid.name,
        ),
      },

      // GrassBag.permissions — Self-inspect & request Mini-App permissions cleanly!
      'permissions': <String, Object?>{
        'list': ScriptingHostFunction.sync(
          (_) => GbMiniAppPermissionManager.instance.snapshotForApp(package.id),
        ),
        'check': ScriptingHostFunction.sync((args) {
          final raw = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final perm = GbMiniAppPermission.fromId(raw);
          if (perm == null) return false;
          return GbMiniAppPermissionManager.instance.isEffectiveGranted(package.id, perm);
        }),
        'request': ScriptingHostFunction.async((args) async {
          final raw = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final perm = GbMiniAppPermission.fromId(raw);
          if (perm == null) return false;
          final reason = args.length > 1 ? args[1]?.toString() : null;
          return GbMiniAppPermissionManager.instance.ensurePermission(
            package.id,
            package.name,
            perm,
            context: _ctx,
            reason: reason,
          );
        }),
        'openManager': ScriptingHostFunction.async((_) async {
          final ctx = _ctx;
          if (ctx == null) return false;
          await showMiniAppPermissionsSheet(ctx, package);
          return true;
        }),
      },
    };
  }

  // ---------------------------------------------------------------------------
  // 11c. GrassBag Superpowers v4 SDK
  //      (agent, mcp, phoneControl, workspace write/patch/git, host.exec, mesh)
  // ---------------------------------------------------------------------------

  static String? _sanitizeWorkspaceRelPath(String rawPath) {
    final normalized = rawPath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty) return null;
    if (normalized.startsWith('/') || normalized.startsWith('~')) return null;
    if (RegExp(r'^[A-Za-z]:').hasMatch(normalized)) return null;
    final segments = normalized.split('/');
    final clean = <String>[];
    for (final seg in segments) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') return null;
      clean.add(seg);
    }
    if (clean.isEmpty) return null;
    return clean.join('/');
  }

  static String? _checkHostExecCommandSafety(String command) {
    final lower = command.toLowerCase();
    final blockedPatterns = <RegExp>[
      RegExp(r'(?:^|\s|;|&|\|)rm\s+-[a-z]*r[a-z]*f[a-z]*\s+(?:/|\*|~)(?:\s|$)'),
      RegExp(r'(?:^|\s|;|&|\|)rm\s+-[a-z]*f[a-z]*r[a-z]*\s+(?:/|\*|~)(?:\s|$)'),
      RegExp(r'(?:^|\s|;|&|\|)(?:mkfs(?:\.[a-z0-9]+)?|fdisk|parted|wipefs)\b'),
      RegExp(r'(?:^|\s|;|&|\|)dd\s+if=/dev/'),
      RegExp(r':\(\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:'),
      RegExp(r'(?:^|\s|;|&|\|)(?:shutdown|reboot|poweroff|halt)\b'),
    ];
    for (final re in blockedPatterns) {
      if (re.hasMatch(lower)) {
        return '命令触发高危安全策略拦截，已拒绝执行';
      }
    }
    return null;
  }

  static ({bool ok, String content, int replacements, String? error})
      _applyWorkspacePatchText(String original, Object? patchSpec) {
    if (patchSpec == null) {
      return (ok: false, content: original, replacements: 0, error: '缺少补丁内容');
    }

    // 1. Structured replacement object or list: { find, replace, all? }
    List<Map<Object?, Object?>>? ops;
    if (patchSpec is Map && (patchSpec.containsKey('find') || patchSpec.containsKey('target'))) {
      ops = <Map<Object?, Object?>>[patchSpec];
    } else if (patchSpec is Map && patchSpec['edits'] is List) {
      ops = (patchSpec['edits'] as List).whereType<Map<Object?, Object?>>().toList();
    } else if (patchSpec is List) {
      ops = patchSpec.whereType<Map<Object?, Object?>>().toList();
    }
    if (ops != null) {
      if (ops.isEmpty) {
        return (ok: false, content: original, replacements: 0, error: '补丁操作列表为空');
      }
      var current = original;
      var total = 0;
      for (final op in ops) {
        final find = (op['find'] ?? op['target'])?.toString() ?? '';
        final replace = (op['replace'] ?? op['replacement'])?.toString() ?? '';
        final replaceAll = op['all'] == true;
        if (find.isEmpty) {
          return (ok: false, content: original, replacements: 0, error: '补丁 find/target 不能为空');
        }
        if (!current.contains(find)) {
          return (ok: false, content: original, replacements: 0, error: '未匹配到待替换内容：$find');
        }
        if (replaceAll) {
          final count = find.allMatches(current).length;
          current = current.replaceAll(find, replace);
          total += count;
        } else {
          current = current.replaceFirst(find, replace);
          total += 1;
        }
      }
      return (ok: true, content: current, replacements: total, error: null);
    }

    // 2. Unified diff string (`@@ -a,b +c,d @@`)
    if (patchSpec is String) {
      final lines = patchSpec.split('\n');
      final origLines = original.split('\n');
      final out = <String>[];
      var origIdx = 0;
      var hunksApplied = 0;
      var i = 0;
      while (i < lines.length) {
        final line = lines[i];
        final hunkMatch = RegExp(r'^@@\s+-(\d+)(?:,(\d+))?\s+\+(\d+)(?:,(\d+))?\s+@@').firstMatch(line);
        if (hunkMatch == null) {
          i++;
          continue;
        }
        final startOrig = (int.tryParse(hunkMatch.group(1) ?? '1') ?? 1) - 1;
        if (startOrig < origIdx || startOrig > origLines.length) {
          return (ok: false, content: original, replacements: 0, error: 'Unified Diff 行号越界');
        }
        while (origIdx < startOrig) {
          out.add(origLines[origIdx++]);
        }
        i++;
        while (i < lines.length && !lines[i].startsWith('@@')) {
          final hLine = lines[i];
          if (hLine.startsWith(r'\ No newline')) {
            i++;
            continue;
          }
          if (hLine.startsWith(' ')) {
            final expected = hLine.substring(1);
            if (origIdx >= origLines.length || origLines[origIdx] != expected) {
              return (
                ok: false,
                content: original,
                replacements: 0,
                error: 'Unified Diff 上下文不匹配：$expected',
              );
            }
            out.add(origLines[origIdx++]);
          } else if (hLine.startsWith('-')) {
            final expected = hLine.substring(1);
            if (origIdx >= origLines.length || origLines[origIdx] != expected) {
              return (
                ok: false,
                content: original,
                replacements: 0,
                error: 'Unified Diff 删除行不匹配：$expected',
              );
            }
            origIdx++;
          } else if (hLine.startsWith('+')) {
            out.add(hLine.substring(1));
          } else {
            break;
          }
          i++;
        }
        hunksApplied++;
      }
      if (hunksApplied == 0) {
        return (ok: false, content: original, replacements: 0, error: '未解析到有效的 Unified Diff 区块');
      }
      while (origIdx < origLines.length) {
        out.add(origLines[origIdx++]);
      }
      return (ok: true, content: out.join('\n'), replacements: hunksApplied, error: null);
    }

    return (ok: false, content: original, replacements: 0, error: '不支持的补丁格式');
  }

  static ({String name, Map<String, Object?> arguments})? _extractAgentToolCall(String reply) {
    final trimmed = reply.trim();
    if (trimmed.isEmpty) return null;
    Object? parsed;
    try {
      parsed = _extractJsonFromAiReply(trimmed);
    } catch (_) {
      return null;
    }
    if (parsed is! Map) return null;
    Map<Object?, Object?>? callObj;
    if (parsed['tool_call'] is Map) {
      callObj = parsed['tool_call'] as Map<Object?, Object?>;
    } else if (parsed['toolCall'] is Map) {
      callObj = parsed['toolCall'] as Map<Object?, Object?>;
    } else if (parsed['tool_calls'] is List && (parsed['tool_calls'] as List).isNotEmpty) {
      final first = (parsed['tool_calls'] as List).first;
      if (first is Map) callObj = first;
    } else if (parsed['tool'] is String) {
      callObj = <Object?, Object?>{
        'name': parsed['tool'],
        'arguments': parsed['args'] ?? parsed['arguments'] ?? const <String, Object?>{},
      };
    }
    if (callObj == null) return null;
    final name = (callObj['name'] ?? callObj['tool'])?.toString().trim() ?? '';
    if (name.isEmpty) return null;
    final rawArgs = callObj['arguments'] ?? callObj['args'];
    Map<String, Object?> argsMap = const <String, Object?>{};
    if (rawArgs is Map) {
      argsMap = rawArgs.map((k, v) => MapEntry(k.toString(), v));
    } else if (rawArgs is String && rawArgs.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgs);
        if (decoded is Map) {
          argsMap = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {}
    }
    return (name: name, arguments: argsMap);
  }

  static String? _extractAgentFinalText(String reply) {
    final trimmed = reply.trim();
    if (!trimmed.startsWith('{') && !trimmed.contains('"final"')) return null;
    try {
      final parsed = _extractJsonFromAiReply(trimmed);
      if (parsed is Map && parsed.containsKey('final')) {
        return parsed['final']?.toString() ?? '';
      }
    } catch (_) {}
    return null;
  }

  Map<String, Object?> _buildGrassBagAgentApi(ScriptingEngine engine) {
    return <String, Object?>{
      'run': ScriptingHostFunction.async((args) async {
        await _requirePermission(
          GbMiniAppPermission.agent,
          reason: '运行 GrassBag 多轮自主 Agent',
        );
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : <Object?, Object?>{
                if (args.isNotEmpty) 'prompt': args[0]?.toString() ?? '',
              };
        final prompt = opts['prompt']?.toString().trim() ?? '';
        if (prompt.isEmpty) {
          return const <String, Object?>{
            'ok': false,
            'output': '',
            'turns': 0,
            'steps': <Object?>[],
            'error': 'prompt 不能为空',
          };
        }
        final userSystem = (opts['systemPrompt'] ?? opts['system'])?.toString().trim() ?? '';
        final maxTurns = _toSafeInt(opts['maxTurns'], fallback: 6, min: 1, max: 16);
        final onStep = opts['onStep'] is ScriptingCallable
            ? opts['onStep'] as ScriptingCallable
            : null;
        final onToken = opts['onToken'] is ScriptingCallable
            ? opts['onToken'] as ScriptingCallable
            : null;
        final presetId = opts['presetId']?.toString();
        final providerId = opts['provider']?.toString();
        final modelId = opts['model']?.toString();

        // Parse tool definitions (supports Array<{name, description, parameters, execute|handler}>
        // or Record<name, Function | {description, parameters, execute|handler}>)
        final toolSpecs = <Map<String, Object?>>[];
        final toolHandlers = <String, ScriptingCallable>{};
        final rawTools = opts['tools'];
        if (rawTools is List) {
          for (final item in rawTools) {
            if (item is! Map) continue;
            final name = item['name']?.toString().trim() ?? '';
            final fn = item['execute'] ?? item['handler'] ?? item['run'];
            if (name.isEmpty || fn is! ScriptingCallable) continue;
            toolHandlers[name] = fn;
            toolSpecs.add(<String, Object?>{
              'name': name,
              'description': item['description']?.toString() ?? '',
              if (item['parameters'] != null) 'parameters': _cloneJsonSafe(item['parameters']),
            });
          }
        } else if (rawTools is Map) {
          rawTools.forEach((k, v) {
            final name = k?.toString().trim() ?? '';
            if (name.isEmpty) return;
            if (v is ScriptingCallable) {
              toolHandlers[name] = v;
              toolSpecs.add(<String, Object?>{'name': name, 'description': ''});
            } else if (v is Map) {
              final fn = v['execute'] ?? v['handler'] ?? v['run'];
              if (fn is ScriptingCallable) {
                toolHandlers[name] = fn;
                toolSpecs.add(<String, Object?>{
                  'name': name,
                  'description': v['description']?.toString() ?? '',
                  if (v['parameters'] != null) 'parameters': _cloneJsonSafe(v['parameters']),
                });
              }
            }
          });
        }

        final toolGuide = toolSpecs.isEmpty
            ? ''
            : '\n可用工具清单（JSON）：\n${jsonEncode(toolSpecs)}\n'
                '若需调用工具，请仅返回 JSON：{"tool_call":{"name":"工具名","arguments":{...}}}；'
                '若任务已完成，请直接输出最终答复或 {"final":"最终答复"}。';
        final composedSystem = '$userSystem$toolGuide'.trim();

        final transcript = StringBuffer()..writeln('用户目标：$prompt');
        final steps = <Map<String, Object?>>[];
        var toolCallCount = 0;
        var lastReply = '';

        Future<void> emitStep(Map<String, Object?> step) async {
          steps.add(step);
          if (onStep != null && !_disposed && !engine.disposed) {
            try {
              await engine.invokeCallback(onStep, [step]);
            } catch (_) {}
          }
        }

        for (var turn = 1; turn <= maxTurns; turn++) {
          if (_disposed || engine.disposed) {
            return <String, Object?>{
              'ok': false,
              'output': lastReply,
              'turns': turn - 1,
              'steps': steps,
              'toolCalls': toolCallCount,
              'error': '小程序已关闭，Agent 执行已中止',
            };
          }
          final reply = await _runEphemeralAiQuery(
            transcript.toString(),
            system: composedSystem.isEmpty ? null : composedSystem,
            presetId: presetId,
            providerId: providerId,
            modelId: modelId,
            onChunk: onToken == null
                ? null
                : (delta, full) {
                    try {
                      onToken.callSync([delta, full]);
                    } catch (_) {}
                  },
          );
          lastReply = reply;

          final call = toolHandlers.isNotEmpty ? _extractAgentToolCall(reply) : null;
          if (call != null) {
            final handler = toolHandlers[call.name];
            if (handler != null) {
              toolCallCount++;
              Object? toolResult;
              String? toolError;
              try {
                toolResult = await engine.invokeCallback(handler, [call.arguments]);
              } catch (e) {
                toolError = e.toString();
              }
              final safeResult = toolError != null
                  ? <String, Object?>{'ok': false, 'error': toolError}
                  : _cloneJsonSafe(toolResult);
              await emitStep(<String, Object?>{
                'turn': turn,
                'type': 'tool_call',
                'tool': call.name,
                'args': call.arguments,
                'result': safeResult,
                if (toolError != null) 'error': toolError,
              });
              transcript
                ..writeln('\n[Turn $turn ToolCall] ${call.name}(${jsonEncode(call.arguments)})')
                ..writeln('[Turn $turn ToolResult] ${jsonEncode(safeResult)}')
                ..writeln('请基于以上工具结果继续推理，必要时再次调用工具或直接给出最终答复。');
              continue;
            }
            // Unknown tool name: feed back error observation so the model can recover.
            await emitStep(<String, Object?>{
              'turn': turn,
              'type': 'tool_error',
              'tool': call.name,
              'error': '未注册工具：${call.name}',
            });
            transcript.writeln(
              '\n[Turn $turn ToolError] 工具 "${call.name}" 不存在，可用工具：${toolHandlers.keys.join(", ")}。',
            );
            continue;
          }

          final finalText = _extractAgentFinalText(reply) ?? reply;
          await emitStep(<String, Object?>{
            'turn': turn,
            'type': 'final',
            'content': finalText,
          });
          return <String, Object?>{
            'ok': true,
            'output': finalText,
            'turns': turn,
            'steps': steps,
            'toolCalls': toolCallCount,
            'maxTurnsReached': false,
          };
        }

        return <String, Object?>{
          'ok': true,
          'output': lastReply,
          'turns': maxTurns,
          'steps': steps,
          'toolCalls': toolCallCount,
          'maxTurnsReached': true,
        };
      }),
    };
  }

  Map<String, Object?> _buildGrassBagMcpApi() {
    return <String, Object?>{
      'listTools': ScriptingHostFunction.async((_) async {
        await _requirePermission(
          GbMiniAppPermission.mcp,
          reason: '枚举宿主机已配置的 MCP 工具服务',
        );
        final override = mcpListToolsOverrideForTest;
        if (override != null) {
          return override();
        }
        final st = readAppState?.call();
        final connected = st?.connectionPhase == ConnectionPhase.connected;
        if (st == null || !connected) {
          return const <String, Object?>{
            'ok': false,
            'available': false,
            'servers': <Object?>[],
            'tools': <Object?>[],
            'message': '当前未连接到宿主机，无法枚举 MCP 工具',
          };
        }
        final servers = <Map<String, Object?>>[
          for (final s in st.mcpServers)
            <String, Object?>{
              'name': s.name,
              'status': s.status,
              'transport': s.transport,
              'endpoint': s.endpoint,
              'toolsCount': s.toolsCount,
              if (s.lastLatencyMs != null) 'lastLatencyMs': s.lastLatencyMs,
              if (s.error != null) 'error': s.error,
            },
        ];
        final tools = <Map<String, Object?>>[
          for (final s in st.mcpServers)
            if (s.status == 'connected')
              <String, Object?>{
                'server': s.name,
                'transport': s.transport,
                'toolsCount': s.toolsCount,
                'status': s.status,
              },
        ];
        return <String, Object?>{
          'ok': true,
          'available': true,
          'servers': servers,
          'tools': tools,
        };
      }),
      'call': ScriptingHostFunction.async((args) async {
        final server = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final tool = args.length > 1 ? args[1]?.toString().trim() ?? '' : '';
        final toolArgs = args.length > 2 && args[2] is Map
            ? Map<String, Object?>.from(args[2] as Map)
            : const <String, Object?>{};
        await _requirePermission(
          GbMiniAppPermission.mcp,
          reason: '调用宿主 MCP 工具：$server.$tool',
        );
        if (server.isEmpty || tool.isEmpty) {
          return const <String, Object?>{
            'ok': false,
            'error': '调用 MCP 工具需要提供非空的 server 与 tool 名称',
          };
        }
        final override = mcpCallToolOverrideForTest;
        if (override != null) {
          return override(server, tool, toolArgs);
        }
        final ctrl = readAppController?.call();
        final st = readAppState?.call();
        if (ctrl == null || st?.connectionPhase != ConnectionPhase.connected) {
          return <String, Object?>{
            'ok': false,
            'available': false,
            'server': server,
            'tool': tool,
            'error': '当前未连接支持 MCP 工具调用的宿主机',
          };
        }
        final raw = await ctrl.invokeSduiAction(
          'miniapp:${package.id}',
          'mcp.call',
          <String, dynamic>{
            'server': server,
            'tool': tool,
            'arguments': toolArgs,
          },
        );
        if (raw == null) {
          return <String, Object?>{
            'ok': false,
            'available': false,
            'server': server,
            'tool': tool,
            'error': '宿主机未返回 MCP 工具调用结果',
          };
        }
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            return decoded.map((k, v) => MapEntry(k.toString(), v));
          }
        } catch (_) {}
        return <String, Object?>{
          'ok': true,
          'server': server,
          'tool': tool,
          'result': raw,
        };
      }),
    };
  }

  Map<String, Object?> _buildGrassBagPhoneControlApi() {
    Future<Map<String, Object?>> runPhoneAction(
      String action,
      Map<String, Object?> payload, {
      required String reason,
      Future<Map<String, Object?>> Function()? nativeFallback,
    }) async {
      await _requirePermission(GbMiniAppPermission.phoneControl, reason: reason);
      final override = phoneControlOverrideForTest;
      if (override != null) {
        return override(action, payload);
      }
      if (nativeFallback != null) {
        return nativeFallback();
      }
      return <String, Object?>{
        'ok': false,
        'available': false,
        'action': action,
        'error': '当前设备未启用手机自动化控制通道',
      };
    }

    Future<Map<String, Object?>> snapshotTreeImpl() {
      return runPhoneAction(
        'snapshotUiTree',
        const <String, Object?>{},
        reason: '抓取当前屏幕 UI 节点树',
        nativeFallback: () async {
          if (!GrassBagNativeBridge.instance.isAndroidNative) {
            return const <String, Object?>{
              'ok': false,
              'available': false,
              'xml': '',
              'nodes': <Object?>[],
              'error': '当前平台不支持原生 UI 树抓取（需 Android 无障碍/ADB 特权通道）',
            };
          }
          final res = await GrassBagNativeBridge.instance.execAdbPrivilegedShell(
            'uiautomator dump /dev/tty',
          );
          final xml = res['stdout']?.toString() ?? res['output']?.toString() ?? '';
          return <String, Object?>{
            'ok': res['ok'] == true,
            'available': res['ok'] == true,
            'xml': xml,
            if (res['error'] != null) 'error': res['error']?.toString(),
          };
        },
      );
    }

    return <String, Object?>{
      'snapshotUiTree': ScriptingHostFunction.async((_) => snapshotTreeImpl()),
      'tap': ScriptingHostFunction.async((args) async {
        final target = args.isNotEmpty ? args[0] : null;
        int? x;
        int? y;
        String? selector;
        if (target is Map) {
          if (target['x'] is num) x = (target['x'] as num).round();
          if (target['y'] is num) y = (target['y'] as num).round();
          selector = (target['text'] ?? target['selector'] ?? target['id'])?.toString().trim();
        } else if (target is String) {
          selector = target.trim();
        } else if (args.length >= 2 && args[0] is num && args[1] is num) {
          x = (args[0] as num).round();
          y = (args[1] as num).round();
        }
        return runPhoneAction(
          'tap',
          <String, Object?>{
            if (x != null) 'x': x,
            if (y != null) 'y': y,
            if (selector != null && selector.isNotEmpty) 'selector': selector,
          },
          reason: x != null && y != null
              ? '模拟点击屏幕坐标 ($x, $y)'
              : '模拟点击界面元素：${selector ?? "unknown"}',
          nativeFallback: () async {
            if (x == null || y == null) {
              return const <String, Object?>{
                'ok': false,
                'action': 'tap',
                'error': '需要提供有效坐标 { x, y } 或已连接的 UI 选择器通道',
              };
            }
            if (!GrassBagNativeBridge.instance.isAndroidNative) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'action': 'tap',
                'error': '当前平台不支持原生屏幕点击自动化',
              };
            }
            final res = await GrassBagNativeBridge.instance.execAdbPrivilegedShell(
              'input tap $x $y',
            );
            return <String, Object?>{
              'ok': res['ok'] == true,
              'action': 'tap',
              'x': x,
              'y': y,
              if (res['error'] != null) 'error': res['error']?.toString(),
            };
          },
        );
      }),
      'typeText': ScriptingHostFunction.async((args) async {
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return runPhoneAction(
          'typeText',
          <String, Object?>{'text': text},
          reason: '向当前焦点输入框键入文本',
          nativeFallback: () async {
            if (text.isEmpty) {
              return const <String, Object?>{'ok': false, 'action': 'typeText', 'error': '输入文本为空'};
            }
            if (!GrassBagNativeBridge.instance.isAndroidNative) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'action': 'typeText',
                'error': '当前平台不支持原生文本输入自动化',
              };
            }
            final sanitized = text
                .replaceAll(RegExp(r'[\r\n]'), ' ')
                .replaceAll("'", "'\\''")
                .replaceAll(' ', '%s');
            final res = await GrassBagNativeBridge.instance.execAdbPrivilegedShell(
              "input text '$sanitized'",
            );
            return <String, Object?>{
              'ok': res['ok'] == true,
              'action': 'typeText',
              'length': text.length,
              if (res['error'] != null) 'error': res['error']?.toString(),
            };
          },
        );
      }),
      'swipe': ScriptingHostFunction.async((args) async {
        final from = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final to = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
        final opts = args.length > 2 && args[2] is Map ? args[2] as Map : const <Object?, Object?>{};
        final x1 = (from['x'] as num?)?.round();
        final y1 = (from['y'] as num?)?.round();
        final x2 = (to['x'] as num?)?.round();
        final y2 = (to['y'] as num?)?.round();
        final durationMs = _toSafeInt(opts['durationMs'], fallback: 300, min: 50, max: 5000);
        return runPhoneAction(
          'swipe',
          <String, Object?>{
            'from': <String, Object?>{'x': x1, 'y': y1},
            'to': <String, Object?>{'x': x2, 'y': y2},
            'durationMs': durationMs,
          },
          reason: '模拟滑动屏幕手势',
          nativeFallback: () async {
            if (x1 == null || y1 == null || x2 == null || y2 == null) {
              return const <String, Object?>{
                'ok': false,
                'action': 'swipe',
                'error': 'swipe 需要提供 from({x,y}) 与 to({x,y}) 坐标',
              };
            }
            if (!GrassBagNativeBridge.instance.isAndroidNative) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'action': 'swipe',
                'error': '当前平台不支持原生滑动手势自动化',
              };
            }
            final res = await GrassBagNativeBridge.instance.execAdbPrivilegedShell(
              'input swipe $x1 $y1 $x2 $y2 $durationMs',
            );
            return <String, Object?>{
              'ok': res['ok'] == true,
              'action': 'swipe',
              'durationMs': durationMs,
              if (res['error'] != null) 'error': res['error']?.toString(),
            };
          },
        );
      }),
      'screenshot': ScriptingHostFunction.async((_) async {
        return runPhoneAction(
          'screenshot',
          const <String, Object?>{},
          reason: '截取当前设备屏幕图像',
          nativeFallback: () async {
            if (!GrassBagNativeBridge.instance.isAndroidNative) {
              return const <String, Object?>{
                'ok': false,
                'available': false,
                'mimeType': 'image/png',
                'error': '当前平台不支持原生截屏自动化',
              };
            }
            final res = await GrassBagNativeBridge.instance.execAdbPrivilegedShell(
              'screencap -p | base64 -w 0',
            );
            final b64 = (res['stdout']?.toString() ?? res['output']?.toString() ?? '').trim();
            return <String, Object?>{
              'ok': res['ok'] == true && b64.isNotEmpty,
              'available': res['ok'] == true,
              'mimeType': 'image/png',
              'base64': b64,
              if (res['error'] != null) 'error': res['error']?.toString(),
            };
          },
        );
      }),
      'waitFor': ScriptingHostFunction.async((args) async {
        final selector = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final timeoutMs = _toSafeInt(
          args.length > 1 ? args[1] : null,
          fallback: 5000,
          min: 50,
          max: 30000,
        );
        await _requirePermission(
          GbMiniAppPermission.phoneControl,
          reason: '等待屏幕出现目标元素：$selector',
        );
        if (selector.isEmpty) {
          return const <String, Object?>{
            'ok': false,
            'matched': false,
            'error': 'selector 不能为空',
          };
        }
        final sw = Stopwatch()..start();
        while (sw.elapsedMilliseconds <= timeoutMs) {
          final snap = await snapshotTreeImpl();
          final xml = snap['xml']?.toString() ?? '';
          final nodes = snap['nodes'];
          if (xml.contains(selector)) {
            return <String, Object?>{
              'ok': true,
              'matched': true,
              'selector': selector,
              'elapsedMs': sw.elapsedMilliseconds,
            };
          }
          if (nodes is List) {
            for (final n in nodes) {
              if (n is Map) {
                final text = '${n['text'] ?? ''} ${n['id'] ?? ''} ${n['contentDesc'] ?? ''}';
                if (text.contains(selector)) {
                  return <String, Object?>{
                    'ok': true,
                    'matched': true,
                    'selector': selector,
                    'node': n,
                    'elapsedMs': sw.elapsedMilliseconds,
                  };
                }
              }
            }
          }
          if (snap['available'] == false && snap['ok'] != true) {
            return <String, Object?>{
              'ok': false,
              'matched': false,
              'selector': selector,
              'elapsedMs': sw.elapsedMilliseconds,
              'error': snap['error']?.toString() ?? 'UI 树抓取不可用',
            };
          }
          if (sw.elapsedMilliseconds >= timeoutMs) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        return <String, Object?>{
          'ok': false,
          'matched': false,
          'selector': selector,
          'elapsedMs': sw.elapsedMilliseconds,
          'error': '等待元素超时 (${timeoutMs}ms)：$selector',
        };
      }),
    };
  }

  Future<void> _ensureMeshKvHydrated() async {
    if (_meshHydrated || !persistKv || validationOnly || homeShortcut || package.requiresSkillConsent) {
      _meshHydrated = true;
      return;
    }
    _meshHydrated = true;
    try {
      final loaded = await GrassBagStorage.instance.loadMiniAppKv('__gb_mesh_kv__');
      for (final entry in loaded.entries) {
        if (entry.value is Map) {
          _meshKvStore[entry.key] = Map<String, Object?>.from(entry.value as Map);
        }
      }
    } catch (_) {}
  }

  void _persistMeshKv() {
    if (!persistKv || validationOnly || homeShortcut || package.requiresSkillConsent || _disposed) {
      return;
    }
    unawaited(
      GrassBagStorage.instance.saveMiniAppKv(
        '__gb_mesh_kv__',
        Map<String, dynamic>.from(_meshKvStore),
      ),
    );
  }

  Map<String, Object?> _buildGrassBagMeshApi() {
    final kvApi = <String, Object?>{
      'get': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.mesh, reason: '读取跨设备 Mesh 键值状态');
        final key = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (key.isEmpty) return null;
        await _ensureMeshKvHydrated();
        final transport = meshTransportOverrideForTest;
        if (transport != null) {
          final remote = await transport('kv.get', <String, Object?>{'key': key});
          if (remote['ok'] == true && remote.containsKey('value')) {
            return remote['value'];
          }
        }
        final entry = _meshKvStore[key];
        return entry != null ? _cloneJsonSafe(entry['value']) : null;
      }),
      'set': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.mesh, reason: '写入并同步跨设备 Mesh 键值状态');
        final key = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (key.isEmpty) {
          return const <String, Object?>{'ok': false, 'error': 'Mesh KV key 不能为空'};
        }
        await _ensureMeshKvHydrated();
        final safeVal = args.length > 1 ? _cloneJsonSafe(args[1]) : null;
        final updatedAt = DateTime.now().millisecondsSinceEpoch;
        final record = <String, Object?>{
          'key': key,
          'value': safeVal,
          'updatedAt': updatedAt,
          'sourceAppId': package.id,
        };
        _meshKvStore[key] = record;
        _persistMeshKv();
        var synced = false;
        final transport = meshTransportOverrideForTest;
        if (transport != null) {
          final res = await transport('kv.set', record);
          synced = res['ok'] == true;
        } else {
          final ctrl = readAppController?.call();
          if (ctrl != null && readAppState?.call()?.connectionPhase == ConnectionPhase.connected) {
            final res = await ctrl.invokeSduiAction(
              'miniapp:${package.id}',
              'mesh.kv.set',
              Map<String, dynamic>.from(record),
            );
            synced = res != null;
          }
        }
        return <String, Object?>{
          'ok': true,
          'key': key,
          'updatedAt': updatedAt,
          'synced': synced,
        };
      }),
      'delete': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.mesh, reason: '删除跨设备 Mesh 键值状态');
        final key = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (key.isEmpty) return const <String, Object?>{'ok': false, 'deleted': false};
        await _ensureMeshKvHydrated();
        final existed = _meshKvStore.remove(key) != null;
        _persistMeshKv();
        final transport = meshTransportOverrideForTest;
        if (transport != null) {
          await transport('kv.delete', <String, Object?>{'key': key});
        }
        return <String, Object?>{'ok': true, 'key': key, 'deleted': existed};
      }),
      'list': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.mesh, reason: '枚举跨设备 Mesh 键值列表');
        final prefix = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await _ensureMeshKvHydrated();
        final keys = _meshKvStore.keys
            .where((k) => !k.startsWith('__handoff__:') && (prefix.isEmpty || k.startsWith(prefix)))
            .toList()
          ..sort();
        return <Object?>[
          for (final k in keys)
            <String, Object?>{
              'key': k,
              'value': _cloneJsonSafe(_meshKvStore[k]?['value']),
              'updatedAt': _meshKvStore[k]?['updatedAt'],
            },
        ];
      }),
    };

    return <String, Object?>{
      'kv': kvApi,
      'handoff': ScriptingHostFunction.async((args) async {
        final miniAppId = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final state = args.length > 1 ? _cloneJsonSafe(args[1]) : const <String, Object?>{};
        final opts = args.length > 2 && args[2] is Map
            ? Map<String, Object?>.from(args[2] as Map)
            : const <String, Object?>{};
        await _requirePermission(
          GbMiniAppPermission.mesh,
          reason: '向其他设备发起小程序接力：$miniAppId',
        );
        if (miniAppId.isEmpty) {
          return const <String, Object?>{'ok': false, 'error': 'handoff 需要提供目标 miniAppId'};
        }
        await _ensureMeshKvHydrated();
        final createdAt = DateTime.now().millisecondsSinceEpoch;
        final handoffId = MiniAppCrypto.randomUuidV4();
        final envelope = <String, Object?>{
          'handoffId': handoffId,
          'miniAppId': miniAppId,
          'fromAppId': package.id,
          if (opts['targetDevice'] != null) 'targetDevice': opts['targetDevice']?.toString(),
          'state': state,
          'createdAt': createdAt,
        };
        _meshKvStore['__handoff__:$miniAppId'] = <String, Object?>{
          'key': '__handoff__:$miniAppId',
          'value': envelope,
          'updatedAt': createdAt,
          'sourceAppId': package.id,
        };
        _persistMeshKv();
        var dispatched = false;
        final transport = meshTransportOverrideForTest;
        if (transport != null) {
          final res = await transport('handoff', envelope);
          dispatched = res['ok'] == true;
        } else {
          final ctrl = readAppController?.call();
          if (ctrl != null && readAppState?.call()?.connectionPhase == ConnectionPhase.connected) {
            final res = await ctrl.invokeSduiAction(
              'miniapp:${package.id}',
              'mesh.handoff',
              Map<String, dynamic>.from(envelope),
            );
            dispatched = res != null;
          }
        }
        return <String, Object?>{
          'ok': true,
          ...envelope,
          'dispatched': dispatched,
        };
      }),
      'getHandoff': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.mesh, reason: '读取跨设备接力状态');
        final miniAppId = args.isNotEmpty && args[0]?.toString().trim().isNotEmpty == true
            ? args[0]!.toString().trim()
            : package.id;
        await _ensureMeshKvHydrated();
        final record = _meshKvStore['__handoff__:$miniAppId'];
        if (record == null) return null;
        return _cloneJsonSafe(record['value']);
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 12. Official scriptingapp.github.io/zh/ Parity Modules
  //     (Archive, JWT, L10n, DateFormatter, DateComponents, QRCode, LocalAuth,
  //      Intent, Path2D, EditorController, ScriptSession, WebScraper,
  //      CloudSharedData, ImageRenderer, ScreenshotMaker, Extended Services)
  // ---------------------------------------------------------------------------

  Map<String, Object?> _buildArchiveApi(Map<String, Object?> zipObj) {
    void requireSyncFilePerm() {
      if (!_isSandboxFileSyncPermitted()) {
        throw StateError('权限被拒绝：${GbMiniAppPermission.files.label} (files)');
      }
    }

    Map<String, Object?> openArchiveInstance(String path, String mode) {
      Uint8List readArchiveBytes({bool skipSyncPermCheck = false}) {
        if (!skipSyncPermCheck) {
          requireSyncFilePerm();
        }
        if (path.trim().isEmpty) return Uint8List(0);
        final safePath = _resolveMiniAppSandboxLocalPath(path);
        try {
          return sandbox.readAsBytesSync(safePath);
        } catch (_) {
          return Uint8List(0);
        }
      }

      List<Map<String, Object?>> listEntries() {
        final bytes = readArchiveBytes();
        if (bytes.isEmpty) return const [];
        final listing = parseArchiveBytes(bytes, filename: 'archive.zip');
        return [
          for (final entry in listing.entries)
            <String, Object?>{
              'path': entry.path,
              'type': entry.isDir ? 'directory' : 'file',
              'uncompressedSize': entry.size,
              'compressedSize': entry.compressedSize,
            },
        ];
      }

      return <String, Object?>{
        'path': path,
        'mode': mode,
        'entries': ScriptingHostFunction.sync((_) => listEntries()),
        'getEntryPaths': ScriptingHostFunction.sync(
          (_) => [for (final e in listEntries()) e['path']],
        ),
        'getEntry': ScriptingHostFunction.sync((args) {
          final p = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          for (final e in listEntries()) {
            if (e['path'] == p) return e;
          }
          return null;
        }),
        'contains': ScriptingHostFunction.sync((args) {
          final p = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          return listEntries().any((e) => e['path'] == p);
        }),
        'extract': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.files, reason: '读取归档条目');
          final entryPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final consumer = args.length > 1 && args[1] is ScriptingCallable ? args[1] as ScriptingCallable : null;
          if (entryPath.trim().isEmpty) return null;
          final safeEntryPath = _validateSafeArchiveEntryPath(entryPath);
          final bytes = readArchiveBytes(skipSyncPermCheck: true);
          if (bytes.isEmpty) return null;
          final data = extractArchiveEntryBytes(
            bytes,
            safeEntryPath,
            filename: 'archive.zip',
            maxBytes: _maxZipExtractTotalBytes,
          );
          if (data != null && consumer != null) {
            consumer.callSync([_makeDataObject(data)]);
          }
          return null;
        }),
        'extractTo': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.files, reason: '解压归档条目到沙盒');
          final entryPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final dest = args.length > 1 ? args[1]?.toString() ?? '' : '';
          if (entryPath.trim().isEmpty || dest.trim().isEmpty) {
            return false;
          }
          final safeEntryPath = _validateSafeArchiveEntryPath(entryPath);
          final safeDest = _resolveMiniAppSandboxLocalPath(dest);
          final bytes = readArchiveBytes(skipSyncPermCheck: true);
          if (bytes.isEmpty) return false;
          final data = extractArchiveEntryBytes(
            bytes,
            safeEntryPath,
            filename: 'archive.zip',
            maxBytes: _maxZipExtractTotalBytes,
          );
          if (data == null) return false;
          await sandbox.writeAsBytes(safeDest, data);
          return true;
        }),
      };
    }

    (String src, String dest) parseArchiveSrcDest(List<Object?> args) {
      if (args.isNotEmpty && args[0] is Map) {
        final opts = args[0] as Map;
        final src = opts['source']?.toString() ?? opts['sourcePath']?.toString() ?? '';
        final dest = opts['destination']?.toString() ?? opts['destPath']?.toString() ?? '';
        return (src, dest);
      }
      final src = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final dest = args.length > 1 ? args[1]?.toString() ?? '' : '';
      return (src, dest);
    }

    return <String, Object?>{
      ...zipObj,
      'openForMode': ScriptingHostFunction.sync((args) {
        requireSyncFilePerm();
        final p = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final mode = args.length > 1 ? args[1]?.toString() ?? 'read' : 'read';
        return openArchiveInstance(p, mode);
      }),
      'createZip': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '创建 ZIP 归档文件');
        final (src, dest) = parseArchiveSrcDest(args);
        final safeSrc = _resolveMiniAppSandboxLocalPath(src);
        final safeDest = _resolveMiniAppSandboxLocalPath(dest);
        if (!await sandbox.exists(safeSrc)) {
          throw StateError('Archive.createZip 源路径不存在: $src');
        }
        final files = <String, Uint8List>{};
        var totalPackedBytes = 0;

        Future<void> collectDir(String dirPath, String relPrefix, {int depth = 0}) async {
          if (depth > _maxArchiveDirDepth) {
            throw StateError('Archive.createZip 目录递归深度超过安全上限 ($_maxArchiveDirDepth)');
          }
          final entries = await sandbox.listContents(dirPath);
          for (final name in entries) {
            final childPath = '$dirPath/$name';
            final safeChild = _resolveMiniAppSandboxLocalPath(childPath);
            if (safeChild == safeDest) continue;
            final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
            if (await sandbox.isDirectory(safeChild)) {
              await collectDir(safeChild, rel, depth: depth + 1);
            } else {
              if (files.length >= _maxArchiveEntries) {
                throw StateError('Archive.createZip 归档条目数超过安全上限 ($_maxArchiveEntries)');
              }
              final safeEntry = _validateSafeArchiveEntryPath(rel);
              final bytes = await sandbox.readAsBytes(safeChild);
              if (bytes.length > _maxArchiveSingleEntryBytes) {
                throw StateError(
                  'Archive.createZip 单条目字节超过安全上限 ($_maxArchiveSingleEntryBytes bytes)',
                );
              }
              totalPackedBytes += bytes.length;
              if (totalPackedBytes > _maxZipExtractTotalBytes) {
                throw StateError('Archive.createZip 打包总字节超过安全上限 ($_maxZipExtractTotalBytes bytes)');
              }
              files[safeEntry] = bytes;
            }
          }
        }

        if (await sandbox.isDirectory(safeSrc)) {
          await collectDir(safeSrc, '');
        } else {
          final baseName = _validateSafeArchiveEntryPath(safeSrc.split('/').last);
          final bytes = await sandbox.readAsBytes(safeSrc);
          if (bytes.length > _maxArchiveSingleEntryBytes) {
            throw StateError(
              'Archive.createZip 单条目字节超过安全上限 ($_maxArchiveSingleEntryBytes bytes)',
            );
          }
          if (bytes.length > _maxZipExtractTotalBytes) {
            throw StateError('Archive.createZip 打包总字节超过安全上限 ($_maxZipExtractTotalBytes bytes)');
          }
          files[baseName] = bytes;
        }

        final zipBytes = ScriptingPackageImporter.buildStoredZip(files);
        await sandbox.writeAsBytes(safeDest, zipBytes);
        return <String, Object?>{
          'ok': true,
          'destination': safeDest,
          'entryCount': files.length,
          'bytes': zipBytes.length,
        };
      }),
      'extractZip': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '解压 ZIP 归档文件');
        final (src, dest) = parseArchiveSrcDest(args);
        final safeSrc = _resolveMiniAppSandboxLocalPath(src);
        final safeDest = _resolveMiniAppSandboxLocalPath(dest);
        if (!await sandbox.exists(safeSrc) || await sandbox.isDirectory(safeSrc)) {
          throw StateError('Archive.extractZip 源压缩包不存在: $src');
        }
        final archiveBytes = await sandbox.readAsBytes(safeSrc);
        if (archiveBytes.length < 22 ||
            archiveBytes[0] != 0x50 ||
            archiveBytes[1] != 0x4B) {
          throw const FormatException('Archive.extractZip 源文件不是有效的 ZIP 归档');
        }
        final listing = parseArchiveBytes(archiveBytes, filename: 'archive.zip');
        if (listing.entries.length > _maxArchiveEntries) {
          throw StateError(
            'Archive.extractZip 归档条目数 (${listing.entries.length}) 超过安全上限 ($_maxArchiveEntries)',
          );
        }
        await sandbox.createDirectory(safeDest);
        var totalExtractedBytes = 0;
        final extractedEntries = <String>[];
        for (final entry in listing.entries) {
          final safeEntryPath = _validateSafeArchiveEntryPath(entry.path);
          final safeTarget = _resolveMiniAppSandboxLocalPath('$safeDest/$safeEntryPath');
          if (safeTarget != safeDest && !safeTarget.startsWith('$safeDest/')) {
            throw ArgumentError('ZIP 条目路径越界，禁止解压到目标目录之外: ${entry.path}');
          }
          if (entry.isDir) {
            await sandbox.createDirectory(safeTarget);
            continue;
          }
          final remaining = _maxZipExtractTotalBytes - totalExtractedBytes;
          if (entry.size > remaining) {
            throw StateError('Archive.extractZip 累计解压字节超过安全上限 ($_maxZipExtractTotalBytes bytes)');
          }
          final content = extractArchiveEntryBytes(
            archiveBytes,
            safeEntryPath,
            filename: 'archive.zip',
            maxBytes: remaining,
          );
          if (content == null) {
            throw StateError('Archive.extractZip 条目解压失败或超过安全字节上限: $safeEntryPath');
          }
          totalExtractedBytes += content.length;
          if (totalExtractedBytes > _maxZipExtractTotalBytes) {
            throw StateError('Archive.extractZip 累计解压字节超过安全上限 ($_maxZipExtractTotalBytes bytes)');
          }
          await sandbox.writeAsBytes(safeTarget, content);
          extractedEntries.add(safeEntryPath);
        }
        return <String, Object?>{
          'ok': true,
          'destination': safeDest,
          'extractedCount': extractedEntries.length,
          'entries': extractedEntries,
          'bytes': totalExtractedBytes,
        };
      }),
    };
  }

  Map<String, Object?> _buildJwtApi() {
    String b64UrlEncode(Uint8List bytes) =>
        base64Url.encode(bytes).replaceAll('=', '');

    Uint8List b64UrlDecode(String raw) {
      var s = raw.replaceAll('-', '+').replaceAll('_', '/');
      while (s.length % 4 != 0) {
        s += '=';
      }
      return _safeBase64Decode(s, maxBytes: _maxJwtSegmentBytes);
    }

    String requireHs256Algorithm(Object? rawAlg, {bool throwStateError = false}) {
      final alg = rawAlg is String ? rawAlg.trim().toUpperCase() : '';
      if (alg.isEmpty || alg == 'NONE' || alg != 'HS256') {
        final display = alg.isEmpty ? '(empty)' : alg;
        final msg = 'Unsupported JWT algorithm: $display (only HS256 is allowed)';
        if (throwStateError) {
          throw StateError(msg);
        }
        throw ArgumentError(msg);
      }
      return 'HS256';
    }

    Map<String, Object?> decodeParts(String token) {
      final parts = token.split('.');
      if (parts.length < 2 || parts.length > 3 || parts[0].isEmpty || parts[1].isEmpty) {
        throw const FormatException('Invalid JWT format');
      }
      final headerRaw = jsonDecode(utf8.decode(b64UrlDecode(parts[0])));
      if (headerRaw is! Map) {
        throw const FormatException('Invalid JWT header: expected JSON object');
      }
      final payloadRaw = jsonDecode(utf8.decode(b64UrlDecode(parts[1])));
      if (payloadRaw is! Map) {
        throw const FormatException('Invalid JWT payload: expected JSON object');
      }
      return <String, Object?>{
        'header': Map<String, Object?>.from(headerRaw),
        'payload': Map<String, Object?>.from(payloadRaw),
        'signature': parts.length > 2 ? parts[2] : '',
      };
    }

    Map<String, Object?> createJwtInstance(List<Object?> ctorArgs) {
      final cfg = ctorArgs.isNotEmpty && ctorArgs[0] is Map
          ? Map<String, Object?>.from(ctorArgs[0] as Map)
          : <String, Object?>{};
      final defaultAlg = cfg.containsKey('algorithm')
          ? requireHs256Algorithm(cfg['algorithm'])
          : 'HS256';
      final defaultSecret = _coerceBytes(cfg['secret'] ?? cfg['privateKey'] ?? '');
      final defaultKid = cfg['kid']?.toString();

      return <String, Object?>{
        'sign': ScriptingHostFunction.sync((args) {
          final payload = args.isNotEmpty && args[0] is Map
              ? Map<String, Object?>.from(args[0] as Map)
              : <String, Object?>{};
          final opts = args.length > 1 && args[1] is Map
              ? Map<String, Object?>.from(args[1] as Map)
              : const <String, Object?>{};
          final alg = opts.containsKey('algorithm')
              ? requireHs256Algorithm(opts['algorithm'])
              : defaultAlg;
          final secret = opts.containsKey('secret') ? _coerceBytes(opts['secret']) : defaultSecret;
          if (secret.isEmpty) {
            throw ArgumentError('JWT secret must not be empty');
          }
          final header = <String, Object?>{
            'alg': alg,
            'typ': 'JWT',
            if ((opts['kid']?.toString() ?? defaultKid) != null) 'kid': opts['kid']?.toString() ?? defaultKid,
          };
          final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          if (!payload.containsKey('iat') && opts['noTimestamp'] != true) {
            payload['iat'] = nowSec;
          }
          if (opts.containsKey('expiresIn') && opts['expiresIn'] != null) {
            final expiresIn = opts['expiresIn'];
            if (expiresIn is! num || !expiresIn.isFinite) {
              throw ArgumentError('JWT expiresIn must be a finite number');
            }
            payload['exp'] = nowSec + _toSafeInt(expiresIn);
          }
          if (payload.containsKey('exp') && payload['exp'] != null) {
            final exp = payload['exp'];
            if (exp is num && !exp.isFinite) {
              throw ArgumentError('JWT exp claim must be a finite number');
            }
          }
          if (payload.containsKey('nbf') && payload['nbf'] != null) {
            final nbf = payload['nbf'];
            if (nbf is num && !nbf.isFinite) {
              throw ArgumentError('JWT nbf claim must be a finite number');
            }
          }
          final hSeg = b64UrlEncode(Uint8List.fromList(utf8.encode(jsonEncode(header))));
          final pSeg = b64UrlEncode(Uint8List.fromList(utf8.encode(jsonEncode(_cloneJsonSafe(payload)))));
          final signingInput = Uint8List.fromList(utf8.encode('$hSeg.$pSeg'));
          final sigBytes = MiniAppCrypto.hmacSha256(secret, signingInput);
          return '$hSeg.$pSeg.${b64UrlEncode(sigBytes)}';
        }),
        'verify': ScriptingHostFunction.sync((args) {
          final token = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final opts = args.length > 1 && args[1] is Map
              ? Map<String, Object?>.from(args[1] as Map)
              : const <String, Object?>{};
          if (opts.containsKey('algorithm')) {
            requireHs256Algorithm(opts['algorithm'], throwStateError: true);
          }
          final secret = opts.containsKey('secret') ? _coerceBytes(opts['secret']) : defaultSecret;
          if (secret.isEmpty) {
            throw ArgumentError('JWT secret must not be empty');
          }
          final parts = token.split('.');
          if (parts.length != 3 || parts[0].isEmpty || parts[1].isEmpty || parts[2].isEmpty) {
            throw StateError('Invalid JWT');
          }
          final decoded = decodeParts(token);
          final header = decoded['header'] as Map<String, Object?>;
          requireHs256Algorithm(header['alg'], throwStateError: true);

          final expectedSigBytes = MiniAppCrypto.hmacSha256(
            secret,
            Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}')),
          );
          final Uint8List providedSigBytes;
          try {
            providedSigBytes = b64UrlDecode(parts[2]);
          } on FormatException {
            throw StateError('JWT signature verification failed');
          }
          final expectedEncodedBytes = Uint8List.fromList(utf8.encode(b64UrlEncode(expectedSigBytes)));
          final providedEncodedBytes = Uint8List.fromList(utf8.encode(parts[2]));
          final sigValid = MiniAppCrypto.constantTimeEquals(expectedSigBytes, providedSigBytes) &&
              MiniAppCrypto.constantTimeEquals(expectedEncodedBytes, providedEncodedBytes);
          if (!sigValid) {
            throw StateError('JWT signature verification failed');
          }

          final payload = decoded['payload'] as Map<String, Object?>;
          final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          if (payload.containsKey('nbf') && payload['nbf'] != null) {
            final nbf = payload['nbf'];
            if (nbf is! num || !nbf.isFinite) {
              throw StateError('Invalid JWT nbf claim');
            }
            if (nowSec < _toSafeInt(nbf)) {
              throw StateError('JWT not yet valid');
            }
          }
          if (payload.containsKey('exp') && payload['exp'] != null) {
            final exp = payload['exp'];
            if (exp is! num || !exp.isFinite) {
              throw StateError('Invalid JWT exp claim');
            }
            if (nowSec > _toSafeInt(exp)) {
              throw StateError('JWT expired');
            }
          }
          return payload;
        }),
        'decode': ScriptingHostFunction.sync((args) {
          final token = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          return decodeParts(token);
        }),
      };
    }

    return <String, Object?>{
      '__gb_builtin_type__': 'JWT',
      '__ctor__': ScriptingHostFunction.sync(createJwtInstance),
      'decode': ScriptingHostFunction.sync((args) {
        final token = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return decodeParts(token);
      }),
    };
  }

  Map<String, Object?> _buildL10nApi() {
    final loc = ui.PlatformDispatcher.instance.locale;
    final langCode = loc.languageCode.isNotEmpty ? loc.languageCode : 'zh';
    final localeTag = loc.countryCode != null && loc.countryCode!.isNotEmpty
        ? '${loc.languageCode}-${loc.countryCode}'
        : langCode;
    final catalog = <String, Map<String, String>>{};

    return <String, Object?>{
      'locale': localeTag,
      'languageCode': langCode,
      'preferredLanguages': <String>[localeTag, langCode, 'en'],
      'register': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is Map) {
          (args[0] as Map).forEach((lang, table) {
            if (table is Map) {
              final bucket = catalog.putIfAbsent(lang.toString(), () => <String, String>{});
              table.forEach((k, v) => bucket[k.toString()] = v?.toString() ?? '');
            }
          });
        }
        return true;
      }),
      't': ScriptingHostFunction.sync((args) {
        final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final params = args.length > 1 && args[1] is Map ? args[1] as Map : null;
        var resolved = catalog[localeTag]?[key] ?? catalog[langCode]?[key] ?? catalog['en']?[key] ?? key;
        if (params != null) {
          params.forEach((k, v) {
            resolved = resolved.replaceAll('{$k}', v?.toString() ?? '').replaceAll('{{$k}}', v?.toString() ?? '');
          });
        }
        return resolved;
      }),
      'localize': ScriptingHostFunction.sync((args) {
        if (args.isEmpty || args[0] is! Map) return args.firstOrNull?.toString() ?? '';
        final m = args[0] as Map;
        return (m[localeTag] ?? m[langCode] ?? m['zh'] ?? m['en'] ?? m.values.firstOrNull ?? '').toString();
      }),
    };
  }

  Map<String, Object?> _buildDateFormatterApi() {
    DateTime parseJsDate(Object? raw) {
      if (raw is Map && raw['__gb_date__'] is DateTime) {
        return raw['__gb_date__'] as DateTime;
      }
      if (raw is num) {
        if (!raw.isFinite) return DateTime.now();
        return DateTime.fromMillisecondsSinceEpoch(
          _toSafeInt(raw, min: -8640000000000000, max: 8640000000000000),
        );
      }
      if (raw is String) {
        return DateTime.tryParse(raw) ?? DateTime.now();
      }
      return DateTime.now();
    }

    String pad2(int n) => n.toString().padLeft(2, '0');

    String formatWithPattern(DateTime dt, String? pattern, String? dateStyle, String? timeStyle) {
      if (pattern != null && pattern.isNotEmpty) {
        return pattern
            .replaceAll('yyyy', dt.year.toString().padLeft(4, '0'))
            .replaceAll('yy', (dt.year % 100).toString().padLeft(2, '0'))
            .replaceAll('MM', pad2(dt.month))
            .replaceAll('dd', pad2(dt.day))
            .replaceAll('HH', pad2(dt.hour))
            .replaceAll('hh', pad2(dt.hour % 12 == 0 ? 12 : dt.hour % 12))
            .replaceAll('mm', pad2(dt.minute))
            .replaceAll('ss', pad2(dt.second));
      }
      final showDate = dateStyle != 'none';
      final showTime = timeStyle != null && timeStyle != 'none';
      final datePart = '${dt.year}-${pad2(dt.month)}-${pad2(dt.day)}';
      final timePart = '${pad2(dt.hour)}:${pad2(dt.minute)}${timeStyle == 'long' || timeStyle == 'full' ? ':${pad2(dt.second)}' : ''}';
      if (showDate && showTime) return '$datePart $timePart';
      if (showTime) return timePart;
      return datePart;
    }

    return <String, Object?>{
      '__gb_builtin_type__': 'DateFormatter',
      'localizedString': ScriptingHostFunction.sync((args) {
        final dt = parseJsDate(args.firstOrNull);
        final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
        return formatWithPattern(dt, null, opts['dateStyle']?.toString(), opts['timeStyle']?.toString());
      }),
      'dateFormat': ScriptingHostFunction.sync((args) => args.firstOrNull?.toString() ?? 'yyyy-MM-dd'),
      '__ctor__': ScriptingHostFunction.sync((_) {
        final inst = <String, Object?>{
          'dateFormat': '',
          'dateStyle': 'medium',
          'timeStyle': 'short',
          'locale': ui.PlatformDispatcher.instance.locale.toLanguageTag(),
          'timeZone': DateTime.now().timeZoneName,
        };
        inst['string'] = ScriptingHostFunction.sync((args) {
          final dt = parseJsDate(args.firstOrNull);
          return formatWithPattern(
            dt,
            inst['dateFormat']?.toString(),
            inst['dateStyle']?.toString(),
            inst['timeStyle']?.toString(),
          );
        });
        inst['date'] = ScriptingHostFunction.sync((args) {
          final dt = DateTime.tryParse(args.firstOrNull?.toString() ?? '');
          if (dt == null) return null;
          return <String, Object?>{'__gb_date__': dt, 'getTime': ScriptingHostFunction.sync((_) => dt.millisecondsSinceEpoch)};
        });
        inst['setLocalizedDateFormatFromTemplate'] = ScriptingHostFunction.sync((args) {
          inst['dateFormat'] = args.firstOrNull?.toString() ?? '';
          return null;
        });
        return inst;
      }),
    };
  }

  Map<String, Object?> _buildDateComponentsApi() => <String, Object?>{
        '__gb_builtin_type__': 'DateComponents',
        '__ctor__': ScriptingHostFunction.sync((args) {
          final m = args.isNotEmpty && args[0] is Map
              ? Map<String, Object?>.from(args[0] as Map)
              : <String, Object?>{};
          final now = DateTime.now();
          final dt = DateTime(
            _toSafeInt(m['year'], fallback: now.year),
            _toSafeInt(m['month'], fallback: now.month),
            _toSafeInt(m['day'], fallback: now.day),
            _toSafeInt(m['hour'], fallback: 0),
            _toSafeInt(m['minute'], fallback: 0),
            _toSafeInt(m['second'], fallback: 0),
          );
          return <String, Object?>{
            ...m,
            'year': dt.year,
            'month': dt.month,
            'day': dt.day,
            'hour': dt.hour,
            'minute': dt.minute,
            'second': dt.second,
            'weekday': dt.weekday,
            'date': <String, Object?>{
              '__gb_date__': dt,
              'getTime': ScriptingHostFunction.sync((_) => dt.millisecondsSinceEpoch),
              'toISOString': ScriptingHostFunction.sync((_) => dt.toIso8601String()),
            },
          };
        }),
      };

  Map<String, Object?> _buildQrCodeApi() => <String, Object?>{
        'generate': ScriptingHostFunction.async((args) async {
          final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          if (text.isEmpty) return null;
          return <String, Object?>{
            '__gb_uiimage__': true,
            '__gb_qrcode_text__': text,
            'size': const <String, Object?>{'width': 256, 'height': 256},
          };
        }),
        'parse': ScriptingHostFunction.async((args) async => null),
        'parseImage': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is Map && (args[0] as Map)['__gb_qrcode_text__'] is String) {
            return (args[0] as Map)['__gb_qrcode_text__'];
          }
          return null;
        }),
        'scan': ScriptingHostFunction.async((_) async {
          final ctx = _ctx;
          if (ctx == null) return null;
          return (_buildDialogApi()['prompt'] as ScriptingCallable).callAsync([
            <String, Object?>{
              'title': '扫码输入',
              'message': '当前运行在桌面/非相机环境，可手动输入二维码内容',
              'placeholder': 'https://...',
            },
          ]);
        }),
      };

  Map<String, Object?> _buildLocalAuthApi() {
    var available = true;
    var biometricsAvailable = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.android);
    var biometryType = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
        ? 'faceID'
        : (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS ? 'touchID' : 'none');

    late final Map<String, Object?> api;

    Future<Map<String, Object?>> authenticateDetailed(List<Object?> args) async {
      await _requirePermission(
        GbMiniAppPermission.biometrics,
        reason: '调用系统生物识别或锁屏密码验证身份',
      );
      String reason = '验证您的身份以继续';
      bool allowDeviceCredential = true;
      String? cancelTitle;
      String? fallbackTitle;
      if (args.isNotEmpty && args[0] is Map) {
        final opts = args[0] as Map;
        if (opts['reason'] != null && opts['reason'].toString().trim().isNotEmpty) {
          reason = opts['reason'].toString().trim();
        }
        if (opts['allowDeviceCredential'] is bool) {
          allowDeviceCredential = opts['allowDeviceCredential'] as bool;
        }
        cancelTitle = opts['cancelTitle']?.toString();
        fallbackTitle = opts['fallbackTitle']?.toString();
      } else {
        if (args.isNotEmpty && args[0] != null && args[0].toString().trim().isNotEmpty) {
          reason = args[0].toString().trim();
        }
        if (args.length > 1 && args[1] is Map) {
          final opts = args[1] as Map;
          if (opts['allowDeviceCredential'] is bool) {
            allowDeviceCredential = opts['allowDeviceCredential'] as bool;
          }
          cancelTitle = opts['cancelTitle']?.toString();
          fallbackTitle = opts['fallbackTitle']?.toString();
        }
      }

      final res = await GrassBagNativeBridge.instance.localAuthAuthenticate(
        reason: reason,
        allowDeviceCredential: allowDeviceCredential,
        cancelTitle: cancelTitle,
        fallbackTitle: fallbackTitle,
      );
      if (res['biometryType'] is String) {
        biometryType = res['biometryType'] as String;
        api['biometryType'] = biometryType;
      }
      if (res['unsupported'] == true || res['bridgeUnavailable'] == true) {
        final ctx = _ctx;
        if (ctx != null && ctx.mounted) {
          final confirmed = await showGrassBagConfirmDialog(
            ctx,
            title: '安全身份验证',
            message: reason,
            confirmLabel: '验证通过',
            cancelLabel: '取消',
          );
          return <String, Object?>{
            'ok': confirmed,
            'biometryType': 'fallback_dialog',
            'fallback': true,
            if (!confirmed) 'error': '用户取消验证',
          };
        }
        return <String, Object?>{
          'ok': false,
          'biometryType': 'none',
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          'error': res['error']?.toString() ?? '当前设备不支持本地身份验证',
        };
      }
      return <String, Object?>{
        'ok': res['ok'] == true,
        'biometryType': res['biometryType']?.toString() ?? biometryType,
        if (res['error'] != null) 'error': res['error']?.toString(),
      };
    }

    api = <String, Object?>{
      'isAvailable': available,
      'isBiometricsAvailable': biometricsAvailable,
      'biometryType': biometryType,
      '__gb_getters__': <String, ScriptingCallable>{
        'isAvailable': ScriptingHostFunction.sync((_) => available),
        'isBiometricsAvailable': ScriptingHostFunction.sync((_) => biometricsAvailable),
        'biometryType': ScriptingHostFunction.sync((_) => biometryType),
      },
      'canEvaluate': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : const <Object?, Object?>{};
        final allowDeviceCredential = opts['allowDeviceCredential'] != false;
        final res = await GrassBagNativeBridge.instance.localAuthCanEvaluate(
          allowDeviceCredential: allowDeviceCredential,
        );
        if (res['ok'] == true) {
          available = res['canEvaluate'] == true;
          biometryType = res['biometryType']?.toString() ?? 'none';
          biometricsAvailable = available && biometryType != 'none';
          api['isAvailable'] = available;
          api['isBiometricsAvailable'] = biometricsAvailable;
          api['biometryType'] = biometryType;
        }
        return <String, Object?>{
          'ok': res['ok'] == true,
          'canEvaluate': res['canEvaluate'] == true,
          'biometryType': res['biometryType']?.toString() ?? biometryType,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'authenticate': ScriptingHostFunction.async((args) async {
        final detailed = await authenticateDetailed(args);
        final wantsDetailed = (args.isNotEmpty && args[0] is Map && (args[0] as Map)['detailed'] == true) ||
            (args.length > 1 && args[1] is Map && (args[1] as Map)['detailed'] == true);
        return wantsDetailed ? detailed : detailed['ok'] == true;
      }),
      'authenticateWithResult': ScriptingHostFunction.async(authenticateDetailed),
    };
    return api;
  }

  Map<String, Object?> _buildVisionApi() {
    return <String, Object?>{
      'recognizeText': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.media, reason: '执行原生 Vision OCR 文字识别');
        Uint8List? bytes;
        String? base64Str;
        String? path;
        bool accurate = true;
        bool usesLanguageCorrection = true;
        List<String>? languages;

        void parseOptions(Map opts) {
          if (opts['accurate'] is bool) accurate = opts['accurate'] as bool;
          if (opts['usesLanguageCorrection'] is bool) {
            usesLanguageCorrection = opts['usesLanguageCorrection'] as bool;
          }
          if (opts['languages'] is List) {
            languages = (opts['languages'] as List)
                .map((e) => e?.toString().trim() ?? '')
                .where((s) => s.isNotEmpty)
                .toList();
          }
        }

        if (args.isNotEmpty) {
          final first = args[0];
          if (first is Uint8List) {
            bytes = first;
          } else if (first is Map) {
            if (first['__gb_data__'] is Uint8List ||
                first['__gb_uint8__'] is List<int> ||
                first['__gb_blob__'] is List<int> ||
                first['__gb_uiimage__'] == true) {
              final coerced = _coerceBytes(first);
              if (coerced.isNotEmpty) bytes = coerced;
            } else {
              parseOptions(first);
              final rawBytes = first['bytes'] ?? first['image'] ?? first['data'];
              if (rawBytes is Uint8List) {
                bytes = rawBytes;
              } else if (rawBytes is Map) {
                final coerced = _coerceBytes(rawBytes);
                if (coerced.isNotEmpty) bytes = coerced;
              }
              if (first['base64'] is String) base64Str = first['base64'] as String;
              if (first['path'] is String) path = first['path'] as String;
            }
          } else if (first is String) {
            final trimmed = first.trim();
            if (trimmed.startsWith('data:image/') ||
                (!trimmed.contains('/') && !trimmed.contains('\\') && trimmed.length >= 24)) {
              base64Str = trimmed;
            } else if (trimmed.isNotEmpty) {
              path = trimmed;
            }
          }
        }
        if (args.length > 1 && args[1] is Map) {
          parseOptions(args[1] as Map);
        }

        // Resolve sandbox-relative file path cleanly before passing to native bridge.
        if (bytes == null && (base64Str == null || base64Str.isEmpty) && path != null && path.isNotEmpty) {
          try {
            if (sandbox.existsSync(path)) {
              final sandboxBytes = sandbox.readAsBytesSync(path);
              if (sandboxBytes.isNotEmpty) {
                bytes = sandboxBytes;
                path = null;
              }
            }
          } catch (_) {}
        }

        final res = await GrassBagNativeBridge.instance.visionRecognizeText(
          bytes: bytes,
          base64: base64Str,
          path: path,
          accurate: accurate,
          usesLanguageCorrection: usesLanguageCorrection,
          languages: languages,
        );
        final blocks = res['blocks'] is List ? res['blocks'] as List : const <Object?>[];
        final text = res['text']?.toString() ?? '';
        final lines = blocks
            .whereType<Map>()
            .map((b) => b['text']?.toString() ?? '')
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
        return <String, Object?>{
          'ok': res['ok'] == true,
          'text': text,
          'blocks': blocks,
          'lines': lines.isNotEmpty
              ? lines
              : (text.isNotEmpty ? text.split('\n') : const <String>[]),
          if (res.containsKey('supported')) 'supported': res['supported'] == true,
          if (res['unsupported'] == true) 'unsupported': true,
          if (res['bridgeUnavailable'] == true) 'bridgeUnavailable': true,
          if (res['reason'] != null) 'reason': res['reason']?.toString(),
          if (res['error'] != null) 'error': res['error']?.toString(),
        };
      }),
      'detectBarcodes': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.media, reason: '识别图片中的二维码/条码');
        if (args.isEmpty) return const <String>[];
        final bytes = _coerceBytes(args[0]);
        if (bytes.isEmpty) return const <String>[];
        final decoded = await GrassBagNativeBridge.instance.decodeQrImageBytes(bytes);
        if (decoded == null || decoded.isEmpty) return const <String>[];
        return <String>[decoded];
      }),
    };
  }

  Map<String, Object?> _buildIntentApi() => <String, Object?>{
        'isCalledFromShareSheet': false,
        'isCalledFromShortcuts': false,
        'textsParameter': const <String>[],
        'urlsParameter': const <String>[],
        'filePathsParameter': const <String>[],
        'imagesParameter': const <Object?>[],
        'shortcutParameter': null,
        'text': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'text', 'value': a.firstOrNull?.toString() ?? ''}),
        'json': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'json', 'value': _cloneJsonSafe(a.firstOrNull)}),
        'number': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'number', 'value': a.firstOrNull}),
        'boolean': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'boolean', 'value': a.firstOrNull == true}),
        'url': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'url', 'value': a.firstOrNull?.toString() ?? ''}),
        'file': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'file', 'value': a.firstOrNull?.toString() ?? ''}),
        'image': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'image', 'value': a.firstOrNull}),
      };

  Map<String, Object?> _buildPath2dApi() => <String, Object?>{
        '__gb_builtin_type__': 'Path2D',
        '__ctor__': ScriptingHostFunction.sync((_) {
          final cmds = <Map<String, Object?>>[];
          late final Map<String, Object?> path;
          path = <String, Object?>{
            '__gb_path2d__': cmds,
            'isEmpty': true,
            'moveTo': ScriptingHostFunction.sync((a) {
              cmds.add({'op': 'moveTo', 'x': a.isNotEmpty ? a[0] : 0, 'y': a.length > 1 ? a[1] : 0});
              path['isEmpty'] = false;
              return path;
            }),
            'move': ScriptingHostFunction.sync((a) {
              final pt = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'moveTo', 'x': pt['x'] ?? 0, 'y': pt['y'] ?? 0});
              path['isEmpty'] = false;
              return path;
            }),
            'lineTo': ScriptingHostFunction.sync((a) {
              cmds.add({'op': 'lineTo', 'x': a.isNotEmpty ? a[0] : 0, 'y': a.length > 1 ? a[1] : 0});
              path['isEmpty'] = false;
              return path;
            }),
            'addLine': ScriptingHostFunction.sync((a) {
              final pt = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'lineTo', 'x': pt['x'] ?? (a.isNotEmpty ? a[0] : 0), 'y': pt['y'] ?? (a.length > 1 ? a[1] : 0)});
              path['isEmpty'] = false;
              return path;
            }),
            'addRect': ScriptingHostFunction.sync((a) {
              final r = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'rect', 'x': r['x'] ?? 0, 'y': r['y'] ?? 0, 'w': r['width'] ?? 40, 'h': r['height'] ?? 40});
              path['isEmpty'] = false;
              return path;
            }),
            'addRoundedRect': ScriptingHostFunction.sync((a) {
              final r = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              final rad = a.length > 1 ? a[1] : 8;
              cmds.add({'op': 'rrect', 'x': r['x'] ?? 0, 'y': r['y'] ?? 0, 'w': r['width'] ?? 40, 'h': r['height'] ?? 40, 'r': rad});
              path['isEmpty'] = false;
              return path;
            }),
            'addEllipse': ScriptingHostFunction.sync((a) {
              final r = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'oval', 'x': r['x'] ?? 0, 'y': r['y'] ?? 0, 'w': r['width'] ?? 40, 'h': r['height'] ?? 40});
              path['isEmpty'] = false;
              return path;
            }),
            'addQuadCurve': ScriptingHostFunction.sync((a) {
              final to = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              final ctrl = a.length > 1 && a[1] is Map ? a[1] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'quad', 'x': to['x'] ?? 0, 'y': to['y'] ?? 0, 'cx': ctrl['x'] ?? 0, 'cy': ctrl['y'] ?? 0});
              path['isEmpty'] = false;
              return path;
            }),
            'addCurve': ScriptingHostFunction.sync((a) {
              final to = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
              final c1 = a.length > 1 && a[1] is Map ? a[1] as Map : const <Object?, Object?>{};
              final c2 = a.length > 2 && a[2] is Map ? a[2] as Map : const <Object?, Object?>{};
              cmds.add({'op': 'cubic', 'x': to['x'] ?? 0, 'y': to['y'] ?? 0, 'c1x': c1['x'] ?? 0, 'c1y': c1['y'] ?? 0, 'c2x': c2['x'] ?? 0, 'c2y': c2['y'] ?? 0});
              path['isEmpty'] = false;
              return path;
            }),
            'closeSubpath': ScriptingHostFunction.sync((_) {
              cmds.add({'op': 'close'});
              return path;
            }),
          };
          return path;
        }),
      };

  Map<String, Object?> _buildEditorControllerApi(ScriptingEngine engine) => <String, Object?>{
        '__gb_builtin_type__': 'EditorController',
        '__ctor__': ScriptingHostFunction.sync((args) {
          final opts = args.isNotEmpty && args[0] is Map
              ? Map<String, Object?>.from(args[0] as Map)
              : const <String, Object?>{};
          final ctrl = <String, Object?>{
            '__gb_editor_controller__': true,
            'content': opts['content']?.toString() ?? '',
            'ext': opts['ext']?.toString() ?? 'tsx',
            'readOnly': opts['readOnly'] == true,
            'onContentChanged': null,
            'selectionStart': 0,
            'selectionEnd': 0,
          };
          ctrl['appendContent'] = ScriptingHostFunction.sync((a) {
            ctrl['content'] = '${ctrl['content'] ?? ''}${a.firstOrNull?.toString() ?? ''}';
            engine.triggerRerender();
            return null;
          });
          ctrl['replaceSelection'] = ScriptingHostFunction.sync((a) {
            final text = a.firstOrNull?.toString() ?? '';
            final content = ctrl['content']?.toString() ?? '';
            final s = _toSafeInt(ctrl['selectionStart'], fallback: content.length, min: 0, max: content.length);
            final e = _toSafeInt(ctrl['selectionEnd'], fallback: content.length, min: s, max: content.length);
            ctrl['content'] = content.replaceRange(s, e, text);
            ctrl['selectionStart'] = s + text.length;
            ctrl['selectionEnd'] = s + text.length;
            engine.triggerRerender();
            return null;
          });
          ctrl['getSelectedText'] = ScriptingHostFunction.async((_) async {
            final content = ctrl['content']?.toString() ?? '';
            final s = _toSafeInt(ctrl['selectionStart'], fallback: 0, min: 0, max: content.length);
            final e = _toSafeInt(ctrl['selectionEnd'], fallback: 0, min: s, max: content.length);
            return content.substring(s, e);
          });
          ctrl['setSelection'] = ScriptingHostFunction.sync((a) {
            ctrl['selectionStart'] = a.isNotEmpty ? _toSafeInt(a[0], fallback: 0) : 0;
            ctrl['selectionEnd'] = a.length > 1
                ? _toSafeInt(a[1], fallback: _toSafeInt(ctrl['selectionStart']))
                : ctrl['selectionStart'];
            return null;
          });
          ctrl['selectAll'] = ScriptingHostFunction.sync((_) {
            ctrl['selectionStart'] = 0;
            ctrl['selectionEnd'] = (ctrl['content']?.toString() ?? '').length;
            return null;
          });
          ctrl['scrollToLine'] = ScriptingHostFunction.sync((_) => null);
          ctrl['scrollToPosition'] = ScriptingHostFunction.sync((_) => null);
          ctrl['scrollSelectionIntoView'] = ScriptingHostFunction.sync((_) => null);
          ctrl['searchText'] = ScriptingHostFunction.async((a) async {
            final query = a.firstOrNull?.toString() ?? '';
            final content = ctrl['content']?.toString() ?? '';
            if (query.isEmpty) return const <Object?>[];
            final matches = <Map<String, Object?>>[];
            var pos = 0;
            while (true) {
              final idx = content.indexOf(query, pos);
              if (idx < 0) break;
              final line = '\n'.allMatches(content.substring(0, idx)).length + 1;
              matches.add({'start': idx, 'end': idx + query.length, 'line': line});
              pos = idx + query.length;
            }
            return matches;
          });
          ctrl['present'] = ScriptingHostFunction.async((a) async {
            final pOpts = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <Object?, Object?>{};
            return engine.presentElement(
              ScriptingVNode(tag: 'Editor', props: {'controller': ctrl}),
              title: pOpts['navigationTitle']?.toString() ?? '代码编辑器',
            );
          });
          ctrl['dismiss'] = ScriptingHostFunction.async((_) async {
            engine.dismissPresented();
            return null;
          });
          ctrl['dispose'] = ScriptingHostFunction.sync((_) => null);
          return ctrl;
        }),
      };

  Map<String, Object?> _buildScriptSessionApi() {
    String registerService(List<Object?> args) {
      if (_disposed || args.isEmpty || args[0] is! ScriptingCallable) {
        return '';
      }
      final existing = _scriptSessionServices[package.name];
      if (existing != null &&
          !identical(existing.owner, this) &&
          !existing.owner._disposed &&
          existing.owner.package.id != package.id) {
        return '';
      }
      if (existing != null && !identical(existing.owner, this)) {
        existing.owner._ownedSessionServices.remove(package.name);
      }
      _scriptSessionServices[package.name] = (
        owner: this,
        handler: args[0] as ScriptingCallable,
      );
      _ownedSessionServices.add(package.name);
      return package.name;
    }

    return <String, Object?>{
      'serve': ScriptingHostFunction.sync(registerService),
      'register': ScriptingHostFunction.sync(registerService),
      'unregister': ScriptingHostFunction.sync((args) {
        final id = args.isNotEmpty ? args[0]?.toString() ?? package.name : package.name;
        if (!_ownedSessionServices.contains(id)) {
          return false;
        }
        final entry = _scriptSessionServices[id];
        if (entry != null && identical(entry.owner, this)) {
          _scriptSessionServices.remove(id);
        }
        _ownedSessionServices.remove(id);
        return true;
      }),
      'call': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final name = opts['name']?.toString() ?? '';
        final msg = opts['message'];
        final entry = _scriptSessionServices[name];
        if (entry == null || entry.owner._disposed) {
          throw StateError('SCRIPT_SESSION_SERVER_NOT_REGISTERED: $name');
        }
        return entry.handler.callAsync([
          msg,
          <String, Object?>{
            'id': MiniAppCrypto.randomUuidV4(),
            'source': 'scriptSessionCall',
            'caller': <String, Object?>{'name': package.name, 'env': 'index'},
          },
        ]);
      }),
      'request': ScriptingHostFunction.async((args) async {
        final msg = args.isNotEmpty ? args[0] : null;
        final entry = _scriptSessionServices[package.name];
        if (entry == null || entry.owner._disposed) return null;
        return entry.handler.callAsync([
          msg,
          <String, Object?>{
            'id': MiniAppCrypto.randomUuidV4(),
            'source': 'scriptSessionRequest',
            'caller': <String, Object?>{'name': package.name, 'env': ''},
          },
        ]);
      }),
    };
  }

  Map<String, Object?> _buildWebScraperApi() => <String, Object?>{
        'fetchHtml': ScriptingHostFunction.async((args) async {
          final sw = Stopwatch()..start();
          final opts = args.isNotEmpty && args[0] is Map
              ? Map<String, Object?>.from(args[0] as Map)
              : <String, Object?>{'url': args.firstOrNull?.toString() ?? ''};
          final url = opts['url']?.toString() ?? '';
          final taskId = opts['taskId']?.toString() ?? MiniAppCrypto.randomUuidV4();
          try {
            await _requirePermission(GbMiniAppPermission.network, reason: '抓取网页：$url');
            final res = await miniAppHttpFetch(url, method: 'GET');
            return <String, Object?>{
              'ok': res.status >= 200 && res.status < 400,
              'taskId': taskId,
              'url': url,
              'html': utf8.decode(res.bodyBytes, allowMalformed: true),
              'timing': <String, Object?>{'totalMs': sw.elapsedMilliseconds},
            };
          } catch (e) {
            return <String, Object?>{
              'ok': false,
              'taskId': taskId,
              'url': url,
              'error': <String, Object?>{'code': 'NETWORK_ERROR', 'message': '$e'},
              'timing': <String, Object?>{'totalMs': sw.elapsedMilliseconds},
            };
          }
        }),
        'scrape': ScriptingHostFunction.async((args) async {
          return (_buildWebScraperApi()['fetchHtml'] as ScriptingCallable).callAsync(args);
        }),
        'cancel': ScriptingHostFunction.sync((_) => true),
      };

  int _estimateCloudSharedEntryBytes(String key, Object? value) {
    if (value == null) return 0;
    if (value is String) {
      if (key.endsWith(':__file__')) {
        var padding = 0;
        if (value.endsWith('==')) {
          padding = 2;
        } else if (value.endsWith('=')) {
          padding = 1;
        }
        return math.max(0, ((value.length * 3) ~/ 4) - padding);
      }
      return utf8.encode(value).length;
    }
    try {
      return utf8.encode(jsonEncode(value)).length;
    } catch (_) {
      return value.toString().length;
    }
  }

  void _enforceCloudSharedQuota(String targetKey, int nextEntryBytes) {
    if (nextEntryBytes > _maxCloudSharedSingleValueBytes) {
      throw RangeError(
        'CloudSharedData 单条数据体积 ($nextEntryBytes bytes) 超过安全上限 ($_maxCloudSharedSingleValueBytes bytes)',
      );
    }
    var otherBytes = 0;
    _sharedKvCache.forEach((k, v) {
      if (k.startsWith('__cloud__:') && k != targetKey) {
        otherBytes += _estimateCloudSharedEntryBytes(k, v);
      }
    });
    if (otherBytes + nextEntryBytes > _maxCloudSharedTotalBytes) {
      throw StateError(
        'CloudSharedData 缓存总容量 (${otherBytes + nextEntryBytes} bytes) 超过安全上限 ($_maxCloudSharedTotalBytes bytes)',
      );
    }
  }

  Map<String, Object?> _buildCloudSharedDataApi() => <String, Object?>{
        '__gb_builtin_type__': 'CloudSharedData',
        '__ctor__': ScriptingHostFunction.sync((args) {
          final storeId = args.firstOrNull?.toString() ?? 'default';
          final prefix = '__cloud__:$storeId:';
          return <String, Object?>{
            'id': storeId,
            'put': ScriptingHostFunction.async((a) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '写入共享云存储数据');
              final k = a.isNotEmpty ? a[0]?.toString() ?? '' : '';
              final v = a.length > 1 ? _cloneJsonSafe(a[1]) : null;
              final fullKey = '$prefix$k';
              _enforceCloudSharedQuota(fullKey, _estimateCloudSharedEntryBytes(fullKey, v));
              _sharedKvCache[fullKey] = v;
              return true;
            }),
            'get': ScriptingHostFunction.async((a) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '读取共享云存储数据');
              final k = a.isNotEmpty ? a[0]?.toString() ?? '' : '';
              if (!_sharedKvCache.containsKey('$prefix$k')) return null;
              return <String, Object?>{
                'key': k,
                'value': _cloneJsonSafe(_sharedKvCache['$prefix$k']),
                'hasBlob': false,
                'blob': null,
              };
            }),
            'entries': ScriptingHostFunction.async((_) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '读取共享云存储条目');
              final out = <Map<String, Object?>>[];
              _sharedKvCache.forEach((k, v) {
                if (k.startsWith(prefix)) {
                  out.add({
                    'key': k.substring(prefix.length),
                    'value': _cloneJsonSafe(v),
                    'hasBlob': false,
                  });
                }
              });
              return out;
            }),
            'remove': ScriptingHostFunction.async((a) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '删除共享云存储数据');
              final k = a.isNotEmpty ? a[0]?.toString() ?? '' : '';
              _sharedKvCache.remove('$prefix$k');
              return true;
            }),
            'writeFile': ScriptingHostFunction.async((a) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '写入共享云存储文件');
              final bytes = _coerceBytes(
                a.firstOrNull,
                maxBytes: _maxCloudSharedSingleValueBytes,
              );
              final fileKey = '${prefix}__file__';
              _enforceCloudSharedQuota(fileKey, bytes.length);
              _sharedKvCache[fileKey] = base64Encode(bytes);
              return true;
            }),
            'readFile': ScriptingHostFunction.async((_) async {
              await _requirePermission(GbMiniAppPermission.storage, reason: '读取共享云存储文件');
              final raw = _sharedKvCache['${prefix}__file__'];
              if (raw is String) {
                return _makeDataObject(
                  _safeBase64Decode(raw, maxBytes: _maxCloudSharedSingleValueBytes),
                );
              }
              return null;
            }),
            'share': ScriptingHostFunction.async((_) async => <String, Object?>{'url': 'grassbag://shared/$storeId'}),
          };
        }),
      };

  Map<String, Object?> _buildPdfDocumentApi() {
    Future<Uint8List> resolvePdfBytes(Object? source) async {
      if (source == null) return Uint8List(0);
      if (source is Uint8List) return _coerceBytes(source);
      if (source is Map) {
        if (source['__gb_data__'] is Uint8List) return _coerceBytes(source['__gb_data__']);
        if (source['bytes'] != null) return _coerceBytes(source['bytes']);
        if (source['data'] != null) return _coerceBytes(source['data']);
        if (source['base64'] is String) {
          final raw = (source['base64'] as String).trim();
          final payload = raw.contains(',') ? raw.split(',').last.trim() : raw;
          try {
            return _safeBase64Decode(payload, maxBytes: _maxZipExtractTotalBytes);
          } on RangeError {
            rethrow;
          } catch (_) {}
        }
        if (source['path'] is String) {
          return resolvePdfBytes(source['path']);
        }
        return _coerceBytes(source);
      }
      if (source is List) return _coerceBytes(source);
      if (source is String) {
        final s = source.trim();
        if (s.isEmpty) return Uint8List(0);
        if (s.startsWith('data:') && s.contains(';base64,')) {
          try {
            return _safeBase64Decode(
              s.substring(s.indexOf(';base64,') + 8).trim(),
              maxBytes: _maxZipExtractTotalBytes,
            );
          } on RangeError {
            rethrow;
          } catch (_) {
            return Uint8List(0);
          }
        }
        // Check bundled package files first (own package assets do not require sandbox files perm)
        final clean = s.replaceAll('\\', '/');
        for (final entry in package.files.entries) {
          if (clean == entry.key || clean.endsWith('/${entry.key}')) {
            final val = entry.value;
            if (val.startsWith('data:') && val.contains(';base64,')) {
              try {
                return _safeBase64Decode(
                  val.substring(val.indexOf(';base64,') + 8).trim(),
                  maxBytes: _maxZipExtractTotalBytes,
                );
              } on RangeError {
                rethrow;
              } catch (_) {}
            }
            return Uint8List.fromList(utf8.encode(val));
          }
        }
        // Fallback: raw base64 PDF payload (no path separator and not a .pdf filename)
        final looksLikeFilePath =
            s.contains('/') || s.contains('\\') || s.toLowerCase().endsWith('.pdf');
        if (!looksLikeFilePath && s.length >= 16) {
          try {
            return _safeBase64Decode(s, maxBytes: _maxZipExtractTotalBytes);
          } on RangeError {
            rethrow;
          } catch (_) {}
        }
        // Reading from sandbox local file requires files permission
        await _requirePermission(GbMiniAppPermission.files, reason: '读取沙盒 PDF 文件');
        final safePath = _resolveMiniAppSandboxLocalPath(s);
        try {
          if (await sandbox.exists(safePath)) {
            return await sandbox.readAsBytes(safePath);
          }
        } catch (_) {}
      }
      return Uint8List(0);
    }

    Map<String, Object?> createPdfHandle(Object? source) {
      String? docId;
      int pageCount = 0;
      List<Map<String, Object?>> pages = const <Map<String, Object?>>[];
      String? lastError;
      final path = source is String ? source : (source is Map ? source['path']?.toString() ?? '' : '');

      late final Map<String, Object?> handle;

      Future<bool> ensureOpened() async {
        if (docId != null && docId!.isNotEmpty) return true;
        final bytes = await resolvePdfBytes(source);
        if (bytes.isEmpty) {
          lastError = 'PDF 内容为空或文件路径不存在';
          handle['error'] = lastError;
          return false;
        }
        final opened = await GrassBagNativeBridge.instance.openNativePdf(bytes);
        if (!opened.ok || opened.docId == null || opened.docId!.isEmpty) {
          lastError = opened.error ?? '无法打开 PDF 文档';
          handle['error'] = lastError;
          handle['isOpen'] = false;
          return false;
        }
        docId = opened.docId;
        pageCount = opened.pageCount;
        pages = <Map<String, Object?>>[
          for (var i = 0; i < opened.pages.length; i++)
            <String, Object?>{
              'index': i,
              'width': opened.pages[i].width,
              'height': opened.pages[i].height,
            },
        ];
        lastError = null;
        _openPdfDocIds.add(docId!);
        handle['docId'] = docId;
        handle['pageCount'] = pageCount;
        handle['pages'] = pages;
        handle['isOpen'] = true;
        handle['error'] = null;
        return true;
      }

      Future<Map<String, Object?>?> renderPageImpl(int pageIndex, {int widthPx = 1080}) async {
        if (!await ensureOpened() || docId == null) return null;
        if (pageIndex < 0 || (pageCount > 0 && pageIndex >= pageCount)) return null;
        final pngBytes = await GrassBagNativeBridge.instance.renderNativePdfPage(
          docId: docId!,
          pageIndex: pageIndex,
          widthPx: widthPx.clamp(120, 4096),
        );
        if (pngBytes == null || pngBytes.isEmpty) return null;
        final b64 = base64Encode(pngBytes);
        final pageMeta = pageIndex < pages.length ? pages[pageIndex] : null;
        return <String, Object?>{
          ..._makeDataObject(pngBytes),
          '__gb_uiimage__': true,
          'pageIndex': pageIndex,
          'width': pageMeta?['width'] ?? widthPx,
          'height': pageMeta?['height'] ?? 0,
          'mimeType': 'image/png',
          'base64': b64,
          'dataUrl': 'data:image/png;base64,$b64',
          'toPNGData': ScriptingHostFunction.sync((_) => _makeDataObject(pngBytes)),
        };
      }

      handle = <String, Object?>{
        'path': path,
        'docId': null,
        'pageCount': 0,
        'pages': const <Object?>[],
        'isOpen': false,
        'error': null,
        'open': ScriptingHostFunction.async((_) async {
          final ok = await ensureOpened();
          return <String, Object?>{
            'ok': ok,
            'docId': docId,
            'pageCount': pageCount,
            'pages': pages,
            if (lastError != null) 'error': lastError,
          };
        }),
        'getPageCount': ScriptingHostFunction.async((_) async {
          await ensureOpened();
          return pageCount;
        }),
        'renderPage': ScriptingHostFunction.async((args) async {
          final pageIndex = args.isNotEmpty ? _toSafeInt(args[0], fallback: 0) : 0;
          var widthPx = 1080;
          if (args.length > 1) {
            if (args[1] is num) {
              widthPx = _toSafeInt(args[1], fallback: 1080);
            } else if (args[1] is Map) {
              final opts = args[1] as Map;
              widthPx = _tryToSafeInt(opts['widthPx']) ??
                  _tryToSafeInt(opts['width']) ??
                  1080;
            }
          }
          return renderPageImpl(pageIndex, widthPx: widthPx);
        }),
        'renderPageAsBase64': ScriptingHostFunction.async((args) async {
          final pageIndex = args.isNotEmpty ? _toSafeInt(args[0], fallback: 0) : 0;
          final widthPx = args.length > 1 ? _toSafeInt(args[1], fallback: 1080) : 1080;
          final rendered = await renderPageImpl(pageIndex, widthPx: widthPx);
          return rendered?['base64'];
        }),
        'getPage': ScriptingHostFunction.async((args) async {
          if (!await ensureOpened()) return null;
          final idx = args.isNotEmpty ? _toSafeInt(args[0], fallback: 0) : 0;
          if (idx < 0 || (pageCount > 0 && idx >= pageCount)) return null;
          final meta = idx < pages.length
              ? Map<String, Object?>.from(pages[idx])
              : <String, Object?>{'index': idx, 'width': 595, 'height': 842};
          meta['render'] = ScriptingHostFunction.async((rArgs) async {
            final w = rArgs.isNotEmpty && rArgs[0] is num
                ? _toSafeInt(rArgs[0], fallback: 1080)
                : (rArgs.isNotEmpty && rArgs[0] is Map
                    ? _toSafeInt((rArgs[0] as Map)['widthPx'], fallback: 1080)
                    : 1080);
            return renderPageImpl(idx, widthPx: w);
          });
          return meta;
        }),
        'getText': ScriptingHostFunction.sync((_) => ''),
        'close': ScriptingHostFunction.async((_) async {
          final id = docId;
          if (id != null && id.isNotEmpty) {
            docId = null;
            _openPdfDocIds.remove(id);
            handle['docId'] = null;
            handle['isOpen'] = false;
            await GrassBagNativeBridge.instance.closeNativePdf(id);
          }
          return true;
        }),
        'dispose': ScriptingHostFunction.async((_) async {
          final id = docId;
          if (id != null && id.isNotEmpty) {
            docId = null;
            _openPdfDocIds.remove(id);
            handle['docId'] = null;
            handle['isOpen'] = false;
            await GrassBagNativeBridge.instance.closeNativePdf(id);
          }
          return true;
        }),
      };
      return handle;
    }

    Future<Map<String, Object?>> openStatic(List<Object?> args) async {
      final handle = createPdfHandle(args.firstOrNull);
      await (handle['open'] as ScriptingCallable).callAsync(const []);
      return handle;
    }

    return <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((args) => createPdfHandle(args.firstOrNull)),
      'open': ScriptingHostFunction.async(openStatic),
      'fromFile': ScriptingHostFunction.async(openStatic),
      'fromData': ScriptingHostFunction.async(openStatic),
    };
  }

  Map<String, Object?> _buildAudioRecorderApi() {
    DateTime? startedAt;
    double lastDurationSec = 0.0;
    String? lastPath;
    String? lastError;

    double currentDuration() {
      if (_audioRecorderActive && startedAt != null) {
        return DateTime.now().difference(startedAt!).inMilliseconds / 1000.0;
      }
      return lastDurationSec;
    }

    late final Map<String, Object?> api;
    api = <String, Object?>{
      'isRecording': false,
      'duration': 0.0,
      'start': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.speech, reason: '启动原生麦克风录音');
        if (_audioRecorderActive) return true;
        final res = await GrassBagNativeBridge.instance.startWavRecording();
        if (res.ok) {
          _audioRecorderActive = true;
          startedAt = DateTime.now();
          lastError = null;
          api['isRecording'] = true;
          api['duration'] = 0.0;
          return true;
        }
        lastError = res.error ?? '录音启动失败';
        api['isRecording'] = false;
        return false;
      }),
      'stop': ScriptingHostFunction.async((args) async {
        if (!_audioRecorderActive) return null;
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final elapsed = startedAt != null
            ? DateTime.now().difference(startedAt!).inMilliseconds / 1000.0
            : 0.0;
        _audioRecorderActive = false;
        startedAt = null;
        lastDurationSec = elapsed;
        api['isRecording'] = false;
        api['duration'] = elapsed;
        final bytes = await GrassBagNativeBridge.instance.stopWavRecording();
        if (bytes == null || bytes.isEmpty) {
          return null;
        }
        String? savedPath;
        if (opts['saveToFile'] != false) {
          final customPath = opts['path']?.toString().trim() ?? opts['outputPath']?.toString().trim() ?? '';
          final target = customPath.isNotEmpty
              ? customPath
              : _joinPaths([sandbox.documentsPath, 'recording_${DateTime.now().millisecondsSinceEpoch}.wav']);
          try {
            await sandbox.writeAsBytes(target, bytes);
            savedPath = target;
            lastPath = target;
          } catch (_) {}
        }
        return <String, Object?>{
          'ok': true,
          if (savedPath != null) 'path': savedPath,
          if (savedPath != null) 'filePath': savedPath,
          'duration': elapsed,
          'byteLength': bytes.length,
          'mimeType': 'audio/wav',
          'base64': base64Encode(bytes),
          'data': _makeDataObject(bytes),
        };
      }),
      'getDuration': ScriptingHostFunction.sync((_) => currentDuration()),
      'getStatus': ScriptingHostFunction.sync((_) => <String, Object?>{
            'isRecording': _audioRecorderActive,
            'duration': currentDuration(),
            if (lastPath != null) 'filePath': lastPath,
            if (lastError != null) 'error': lastError,
          }),
    };
    api['__ctor__'] = ScriptingHostFunction.sync((_) => api);
    return api;
  }

  Map<String, Object?> _buildSpeechRecognitionApi() {
    String lastPartial = '';
    String lastFinal = '';
    String activeLocale = '';
    String? lastError;
    ScriptingCallable? onPartialCb;
    ScriptingCallable? onFinalCb;
    ScriptingCallable? onResultCb;
    ScriptingCallable? onErrorCb;
    Completer<String>? pendingFinalCompleter;

    void attachEventStream() {
      if (_speechEventSub != null) return;
      _speechEventSub = GrassBagNativeBridge.instance.events.listen((event) {
        if (_disposed) return;
        switch (event.type) {
          case 'speech.partial':
            final text = event.data['text']?.toString() ?? '';
            lastPartial = text;
            try {
              onPartialCb?.callSync([text]);
              onResultCb?.callSync([<String, Object?>{'text': text, 'isFinal': false}]);
            } catch (_) {}
            break;
          case 'speech.final':
            final text = event.data['text']?.toString() ?? '';
            lastFinal = text;
            lastPartial = text;
            try {
              onFinalCb?.callSync([text]);
              onResultCb?.callSync([<String, Object?>{'text': text, 'isFinal': true}]);
            } catch (_) {}
            if (pendingFinalCompleter != null && !pendingFinalCompleter!.isCompleted) {
              pendingFinalCompleter!.complete(text);
            }
            break;
          case 'speech.error':
            final msg = event.data['message']?.toString() ?? event.data['code']?.toString() ?? 'speech_error';
            lastError = msg;
            try {
              onErrorCb?.callSync([msg]);
            } catch (_) {}
            if (pendingFinalCompleter != null && !pendingFinalCompleter!.isCompleted) {
              pendingFinalCompleter!.complete(lastFinal.isNotEmpty ? lastFinal : lastPartial);
            }
            break;
        }
      });
    }

    Future<void> detachEventStream() async {
      final sub = _speechEventSub;
      _speechEventSub = null;
      if (sub != null) {
        await sub.cancel();
      }
    }

    late final Map<String, Object?> api;
    api = <String, Object?>{
      'isAvailable': GrassBagNativeBridge.instance.hasNativeChannel,
      'isListening': false,
      'checkAvailability': ScriptingHostFunction.async((_) async {
        final ok = await GrassBagNativeBridge.instance.isNativeSpeechAvailable();
        api['isAvailable'] = ok;
        return ok;
      }),
      'requestAuthorization': ScriptingHostFunction.async((_) async {
        final granted = await GbMiniAppPermissionManager.instance.ensurePermission(
          package.id,
          package.name,
          GbMiniAppPermission.speech,
          context: _ctx,
          reason: '请求原生语音识别权限',
        );
        if (!granted) return 'denied';
        final avail = await GrassBagNativeBridge.instance.isNativeSpeechAvailable();
        api['isAvailable'] = avail;
        return avail ? 'authorized' : 'restricted';
      }),
      'start': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.speech, reason: '启动原生语音识别');
        final opts = args.isNotEmpty && args[0] is Map
            ? args[0] as Map
            : <Object?, Object?>{
                if (args.isNotEmpty && args[0] is String) 'locale': args[0],
              };
        activeLocale = (opts['locale'] ?? opts['language'] ?? '').toString().trim();
        onPartialCb = opts['onPartial'] is ScriptingCallable ? opts['onPartial'] as ScriptingCallable : onPartialCb;
        onFinalCb = opts['onFinal'] is ScriptingCallable ? opts['onFinal'] as ScriptingCallable : onFinalCb;
        onResultCb = opts['onResult'] is ScriptingCallable ? opts['onResult'] as ScriptingCallable : onResultCb;
        onErrorCb = opts['onError'] is ScriptingCallable ? opts['onError'] as ScriptingCallable : onErrorCb;
        lastPartial = '';
        lastFinal = '';
        lastError = null;
        attachEventStream();
        final res = await GrassBagNativeBridge.instance.startSpeechListening(locale: activeLocale);
        if (res.ok) {
          _speechListeningActive = true;
          api['isListening'] = true;
          api['isAvailable'] = true;
          return true;
        }
        lastError = res.error ?? '语音识别启动失败';
        _speechListeningActive = false;
        api['isListening'] = false;
        await detachEventStream();
        return false;
      }),
      'stop': ScriptingHostFunction.async((_) async {
        _speechListeningActive = false;
        api['isListening'] = false;
        await GrassBagNativeBridge.instance.stopSpeechListening();
        await detachEventStream();
        return lastFinal.isNotEmpty ? lastFinal : lastPartial;
      }),
      'cancel': ScriptingHostFunction.async((_) async {
        _speechListeningActive = false;
        api['isListening'] = false;
        lastPartial = '';
        lastFinal = '';
        await GrassBagNativeBridge.instance.cancelSpeechListening();
        await detachEventStream();
        return true;
      }),
      'recognize': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final timeoutMs = _toSafeInt(opts['timeoutMs'], fallback: 10000, min: 200, max: 60000);
        pendingFinalCompleter = Completer<String>();
        final started = await (api['start'] as ScriptingCallable).callAsync(args);
        if (started != true) {
          pendingFinalCompleter = null;
          return '';
        }
        try {
          final text = await pendingFinalCompleter!.future.timeout(
            Duration(milliseconds: timeoutMs),
            onTimeout: () => lastFinal.isNotEmpty ? lastFinal : lastPartial,
          );
          return text;
        } finally {
          pendingFinalCompleter = null;
          await (api['stop'] as ScriptingCallable).callAsync(const []);
        }
      }),
      'getTranscript': ScriptingHostFunction.sync((_) => <String, Object?>{
            'text': lastFinal.isNotEmpty ? lastFinal : lastPartial,
            'partial': lastPartial,
            'finalText': lastFinal,
            'isListening': _speechListeningActive,
            'locale': activeLocale,
            if (lastError != null) 'error': lastError,
          }),
    };
    return api;
  }

  Map<String, Object?> _buildTranslationApi() {
    Future<String> translateSingle(String text, {String? from, String? to, String? presetId}) async {
      await _requirePermission(GbMiniAppPermission.ai, reason: '调用 GrassBag AI 执行文本翻译');
      if (text.trim().isEmpty) return '';
      final targetLang = (to != null && to.trim().isNotEmpty) ? to.trim() : 'zh-Hans';
      final sourceSpec = (from != null && from.trim().isNotEmpty && from.trim().toLowerCase() != 'auto')
          ? '源语言：${from.trim()}，'
          : '自动检测源语言，';
      final system =
          '你是专业翻译引擎。请将用户输入精准翻译为目标语言（$targetLang）。仅输出译文本身，不要添加任何解释、前缀、引号或 Markdown 包装。';
      final reply = await _runEphemeralAiQuery(
        '$sourceSpec目标语言：$targetLang\n待翻译文本：\n$text',
        system: system,
        presetId: presetId,
      );
      return reply.trim();
    }

    Future<String> handleTranslate(List<Object?> args) async {
      if (args.isEmpty) return '';
      String text = '';
      String? from;
      String? to;
      String? presetId;
      if (args[0] is Map) {
        final m = args[0] as Map;
        text = (m['text'] ?? m['source'] ?? m['input'] ?? '').toString();
        from = (m['from'] ?? m['sourceLanguage'])?.toString();
        to = (m['to'] ?? m['targetLanguage'] ?? m['target'])?.toString();
        presetId = m['presetId']?.toString();
      } else {
        text = args[0]?.toString() ?? '';
        if (args.length > 1) {
          if (args[1] is Map) {
            final opts = args[1] as Map;
            from = (opts['from'] ?? opts['sourceLanguage'])?.toString();
            to = (opts['to'] ?? opts['targetLanguage'] ?? opts['target'])?.toString();
            presetId = opts['presetId']?.toString();
          } else if (args[1] is String) {
            to = args[1] as String;
          }
        }
      }
      return translateSingle(text, from: from, to: to, presetId: presetId);
    }

    return <String, Object?>{
      'isAvailable': aiResponder != null ||
          readAppState?.call()?.connectionPhase == ConnectionPhase.connected,
      'translate': ScriptingHostFunction.async(handleTranslate),
      'translateBatch': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.ai, reason: '调用 GrassBag AI 执行批量翻译');
        final rawList = args.isNotEmpty && args[0] is List ? args[0] as List : const <Object?>[];
        if (rawList.isEmpty) return const <String>[];
        final texts = <String>[for (final item in rawList) item?.toString() ?? ''];
        final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <Object?, Object?>{};
        final from = (opts['from'] ?? opts['sourceLanguage'])?.toString();
        final to = (opts['to'] ?? opts['targetLanguage'] ?? opts['target'] ?? (args.length > 1 && args[1] is String ? args[1] : null))
            ?.toString();
        final presetId = opts['presetId']?.toString();
        final targetLang = (to != null && to.trim().isNotEmpty) ? to.trim() : 'zh-Hans';
        final sourceSpec = (from != null && from.trim().isNotEmpty && from.trim().toLowerCase() != 'auto')
            ? '源语言：${from.trim()}，'
            : '';
        final system =
            '你是专业批量翻译引擎。请将输入的 JSON 字符串数组逐项翻译为目标语言（$targetLang），必须严格返回一个等长 JSON 字符串数组，不要输出任何额外说明或 Markdown 代码块。';
        final reply = await _runEphemeralAiQuery(
          '$sourceSpec目标语言：$targetLang\n输入数组：\n${jsonEncode(texts)}',
          system: system,
          presetId: presetId,
        );
        final parsed = _extractJsonFromAiReply(reply);
        if (parsed is List && parsed.length == texts.length) {
          return <String>[for (final item in parsed) item?.toString() ?? ''];
        }
        // Fallback: translate items individually to guarantee length parity.
        final out = <String>[];
        for (final t in texts) {
          out.add(await translateSingle(t, from: from, to: targetLang, presetId: presetId));
        }
        return out;
      }),
    };
  }

  Map<String, Object?> _buildLanguageModelSessionApi() {
    Map<String, Object?> createSession(List<Object?> args) {
      final cfg = args.isNotEmpty && args[0] is Map
          ? Map<String, Object?>.from(args[0] as Map)
          : <String, Object?>{
              if (args.isNotEmpty && args[0] is String) 'instructions': args[0],
            };
      final baseInstructions = (cfg['instructions'] ?? cfg['system'] ?? '').toString().trim();
      final defaultModel = (cfg['model'] ?? cfg['modelId'])?.toString();
      final defaultProvider = cfg['provider']?.toString();
      final defaultPreset = cfg['presetId']?.toString();
      final transcript = <Map<String, Object?>>[];
      if (cfg['transcript'] is List) {
        for (final item in cfg['transcript'] as List) {
          if (item is Map) {
            transcript.add(<String, Object?>{
              'role': (item['role'] ?? 'user').toString(),
              'content': (item['content'] ?? item['text'] ?? '').toString(),
            });
          }
        }
      }

      late final Map<String, Object?> sessionObj;

      String buildConversationPrompt(String userPrompt) {
        if (transcript.isEmpty) return userPrompt;
        final sb = StringBuffer('[Conversation History]\n');
        for (final turn in transcript) {
          final role = turn['role']?.toString() ?? 'user';
          final content = turn['content']?.toString() ?? '';
          if (content.isNotEmpty) {
            sb.writeln('$role: $content');
          }
        }
        sb.writeln('\n[Current User Prompt]');
        sb.write(userPrompt);
        return sb.toString();
      }

      String? buildEffectiveSystem(Map<Object?, Object?> opts) {
        final parts = <String>[];
        if (baseInstructions.isNotEmpty) parts.add(baseInstructions);
        final overrideSys = (opts['instructions'] ?? opts['system'])?.toString().trim() ?? '';
        if (overrideSys.isNotEmpty) parts.add(overrideSys);
        final schema = opts['schema'] ?? opts['responseSchema'];
        if (schema != null) {
          parts.add('你必须仅返回合法 JSON，不要包含 Markdown 代码块或多余文字，并严格遵循以下 JSON Schema：\n${jsonEncode(schema)}');
        } else if (opts['json'] == true) {
          parts.add('你必须仅返回合法 JSON，不要包含 Markdown 代码块或多余文字。');
        }
        return parts.isEmpty ? null : parts.join('\n\n');
      }

      Future<Object?> runTurn(
        String prompt,
        Map<Object?, Object?> opts, {
        ScriptingCallable? onChunk,
      }) async {
        await _requirePermission(GbMiniAppPermission.ai, reason: '调用 LanguageModelSession AI 对话');
        final cleanPrompt = prompt.trim();
        if (cleanPrompt.isEmpty) return '';
        sessionObj['isResponding'] = true;
        try {
          final sys = buildEffectiveSystem(opts);
          final fullPrompt = buildConversationPrompt(cleanPrompt);
          final reply = await _runEphemeralAiQuery(
            fullPrompt,
            system: sys,
            presetId: opts['presetId']?.toString() ?? defaultPreset,
            providerId: opts['provider']?.toString() ?? defaultProvider,
            modelId: (opts['model'] ?? opts['modelId'])?.toString() ?? defaultModel,
            onChunk: onChunk == null
                ? null
                : (delta, full) {
                    try {
                      onChunk.callSync([delta, full]);
                    } catch (_) {}
                  },
          );
          transcript.add(<String, Object?>{'role': 'user', 'content': cleanPrompt});
          transcript.add(<String, Object?>{'role': 'assistant', 'content': reply});
          sessionObj['transcript'] = <Object?>[
            for (final t in transcript) Map<String, Object?>.from(t),
          ];
          if (opts['schema'] != null || opts['responseSchema'] != null || opts['json'] == true) {
            return _extractJsonFromAiReply(reply);
          }
          return reply;
        } finally {
          sessionObj['isResponding'] = false;
        }
      }

      sessionObj = <String, Object?>{
        'instructions': baseInstructions,
        'isResponding': false,
        'transcript': <Object?>[for (final t in transcript) Map<String, Object?>.from(t)],
        'respond': ScriptingHostFunction.async((rArgs) async {
          final prompt = rArgs.isNotEmpty ? rArgs[0]?.toString() ?? '' : '';
          final opts = rArgs.length > 1 && rArgs[1] is Map ? rArgs[1] as Map : const <Object?, Object?>{};
          return runTurn(prompt, opts);
        }),
        'streamResponse': ScriptingHostFunction.async((rArgs) async {
          final prompt = rArgs.isNotEmpty ? rArgs[0]?.toString() ?? '' : '';
          Map<Object?, Object?> opts = const <Object?, Object?>{};
          ScriptingCallable? onChunk;
          if (rArgs.length > 1 && rArgs[1] is ScriptingCallable) {
            onChunk = rArgs[1] as ScriptingCallable;
            if (rArgs.length > 2 && rArgs[2] is Map) opts = rArgs[2] as Map;
          } else if (rArgs.length > 1 && rArgs[1] is Map) {
            opts = rArgs[1] as Map;
            if (rArgs.length > 2 && rArgs[2] is ScriptingCallable) {
              onChunk = rArgs[2] as ScriptingCallable;
            } else if (opts['onChunk'] is ScriptingCallable) {
              onChunk = opts['onChunk'] as ScriptingCallable;
            } else if (opts['onUpdate'] is ScriptingCallable) {
              onChunk = opts['onUpdate'] as ScriptingCallable;
            }
          }
          return runTurn(prompt, opts, onChunk: onChunk);
        }),
        'getTranscript': ScriptingHostFunction.sync((_) => <Object?>[
              for (final t in transcript) Map<String, Object?>.from(t),
            ]),
        'reset': ScriptingHostFunction.sync((_) {
          transcript.clear();
          sessionObj['transcript'] = const <Object?>[];
          return true;
        }),
      };
      return sessionObj;
    }

    return <String, Object?>{
      'isAvailable': aiResponder != null ||
          readAppState?.call()?.connectionPhase == ConnectionPhase.connected,
      '__ctor__': ScriptingHostFunction.sync(createSession),
    };
  }

  Map<String, Object?> _buildAssistantToolApi() {
    Object? registerTool(List<Object?> args, {required bool requiresApproval}) {
      if (args.isEmpty) return false;
      String name = '';
      Map<String, Object?> spec = <String, Object?>{'requiresApproval': requiresApproval};
      ScriptingCallable? handler;
      if (args[0] is Map) {
        final cfg = Map<String, Object?>.from(args[0] as Map);
        name = (cfg['name'] ?? cfg['id'] ?? '').toString().trim();
        spec = <String, Object?>{...cfg, 'requiresApproval': requiresApproval};
        if (cfg['execute'] is ScriptingCallable) {
          handler = cfg['execute'] as ScriptingCallable;
        } else if (cfg['handler'] is ScriptingCallable) {
          handler = cfg['handler'] as ScriptingCallable;
        } else if (args.length > 1 && args[1] is ScriptingCallable) {
          handler = args[1] as ScriptingCallable;
        }
      } else {
        name = args[0]?.toString().trim() ?? '';
        spec['name'] = name;
        if (args.length > 1 && args[1] is ScriptingCallable) {
          handler = args[1] as ScriptingCallable;
        } else if (args.length > 2 && args[2] is ScriptingCallable) {
          if (args[1] is Map) {
            spec.addAll(Map<String, Object?>.from(args[1] as Map));
          }
          handler = args[2] as ScriptingCallable;
        }
      }
      if (name.isEmpty || handler == null) return false;
      _assistantTools[name] = (spec: spec, handler: handler);
      return true;
    }

    return <String, Object?>{
      'registerExecuteTool': ScriptingHostFunction.sync((a) => registerTool(a, requiresApproval: false)),
      'registerExecuteToolWithApproval': ScriptingHostFunction.sync((a) => registerTool(a, requiresApproval: true)),
      'registerApprovalRequest': ScriptingHostFunction.sync((a) => registerTool(a, requiresApproval: true)),
      'listTools': ScriptingHostFunction.sync((_) => _assistantTools.keys.toList()),
    };
  }

  Map<String, Object?> _buildOfficialScriptingExtendedModules(
    ScriptingEngine engine,
    Map<String, Object?> grassbagObj,
  ) {
    final translationApi = _buildTranslationApi();
    final pdfDocumentApi = _buildPdfDocumentApi();
    final audioRecorderApi = _buildAudioRecorderApi();
    final speechRecognitionApi = _buildSpeechRecognitionApi();
    final languageModelSessionApi = _buildLanguageModelSessionApi();
    final assistantToolApi = _buildAssistantToolApi();
    Map<String, Object?> makeGestureCtor(String kind) => <String, Object?>{
          '__call__': ScriptingHostFunction.sync((_) {
            final g = <String, Object?>{'kind': kind};
            g['onChanged'] = ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty) g['onChangedCb'] = a.first;
              return g;
            });
            g['onEnded'] = ScriptingHostFunction.sync((a) {
              if (a.isNotEmpty) g['onEndedCb'] = a.first;
              return g;
            });
            return g;
          }),
        };

    return <String, Object?>{
      'MagnifyGesture': makeGestureCtor('magnify'),
      'LongPressGesture': makeGestureCtor('longPress'),
      'TapGesture': makeGestureCtor('tap'),
      'Accessibility': <String, Object?>{
        'isVoiceOverRunning': false,
        'isReduceMotionEnabled': false,
        'isBoldTextEnabled': false,
        'announce': ScriptingHostFunction.sync((args) {
          engine.logConsole('info', ['[Accessibility]', ...args]);
          return null;
        }),
      },
      'ImageRenderer': <String, Object?>{
        'render': ScriptingHostFunction.async((_) async => _makeUiImageObject()),
      },
      'ScreenshotMaker': <String, Object?>{
        'capture': ScriptingHostFunction.async((_) async => _makeUiImageObject()),
      },
      'RemotePush': <String, Object?>{
        'isSupported': false,
        'getToken': ScriptingHostFunction.async((_) async => null),
        'requestPermission': ScriptingHostFunction.async((_) async => false),
      },
      'Translation': translationApi,
      'Weather': <String, Object?>{
        'current': ScriptingHostFunction.async((_) async => <String, Object?>{
              'temperature': 22.0,
              'condition': 'clear',
              'symbolName': 'sun.max.fill',
              'humidity': 0.45,
            }),
      },
      'VideoPlaybackCache': <String, Object?>{
        'clear': ScriptingHostFunction.async((_) async => true),
        'getSize': ScriptingHostFunction.async((_) async => 0),
      },
      'VideoPictureInPictureController': <String, Object?>{
        'isSupported': ScriptingHostFunction.sync((_) => false),
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'status': 'idle',
              'start': ScriptingHostFunction.async((_) async => false),
              'stop': ScriptingHostFunction.async((_) async => true),
              'dispose': ScriptingHostFunction.async((_) async => null),
            }),
      },
      'AudioRecorder': audioRecorderApi,
      'VideoRecorder': <String, Object?>{
        'isRecording': false,
        'start': ScriptingHostFunction.async((_) async => false),
        'stop': ScriptingHostFunction.async((_) async => null),
      },
      'DownloadManager': <String, Object?>{
        'download': ScriptingHostFunction.async((args) async {
          final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : <Object?, Object?>{'url': args.firstOrNull};
          final url = opts['url']?.toString() ?? '';
          final dest = opts['destination']?.toString() ?? _joinPaths([sandbox.documentsPath, 'download_${DateTime.now().millisecondsSinceEpoch}']);
          await _requirePermission(GbMiniAppPermission.network, reason: '下载文件：$url');
          await _requirePermission(GbMiniAppPermission.files, reason: '将下载内容保存到沙盒文件：$dest');
          final res = await miniAppHttpFetch(url, method: 'GET');
          await sandbox.writeAsBytes(dest, res.bodyBytes);
          return <String, Object?>{'path': dest, 'status': res.status, 'bytes': res.bodyBytes.length};
        }),
      },
      'BackgroundURLSession': <String, Object?>{
        'download': ScriptingHostFunction.async((args) async => null),
        'upload': ScriptingHostFunction.async((args) async => null),
      },
      'OAuth2': <String, Object?>{
        'authenticate': ScriptingHostFunction.async((_) async => null),
      },
      'SpeechRecognition': speechRecognitionApi,
      'NaturalLanguage': <String, Object?>{
        'detectLanguage': ScriptingHostFunction.sync((args) {
          final s = args.firstOrNull?.toString() ?? '';
          return RegExp(r'[\u4e00-\u9fff]').hasMatch(s) ? 'zh-Hans' : 'en';
        }),
        'tokenize': ScriptingHostFunction.sync((args) {
          final s = args.firstOrNull?.toString() ?? '';
          return s.split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
        }),
      },
      'Vision': _buildVisionApi(),
      'PDFDocument': pdfDocumentApi,
      'SystemMusicPlayer': <String, Object?>{
        'playbackState': 'stopped',
        'play': ScriptingHostFunction.async((_) async => false),
        'pause': ScriptingHostFunction.async((_) async => false),
        'skipToNextItem': ScriptingHostFunction.async((_) async => false),
        'skipToPreviousItem': ScriptingHostFunction.async((_) async => false),
      },
      'MediaLibrary': <String, Object?>{
        'requestAuthorization': ScriptingHostFunction.async((_) async => 'denied'),
        'getSongs': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'Mail': <String, Object?>{
        'canSendMail': false,
        'present': ScriptingHostFunction.async((_) async => 'cancelled'),
      },
      'MessageUI': <String, Object?>{
        'canSendText': false,
        'present': ScriptingHostFunction.async((_) async => 'cancelled'),
      },
      'AppStore': <String, Object?>{
        'lookup': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'Spotlight': <String, Object?>{
        'indexItems': ScriptingHostFunction.async((_) async => true),
        'deleteItems': ScriptingHostFunction.async((_) async => true),
      },
      'AlarmManager': <String, Object?>{
        'list': ScriptingHostFunction.async((_) async => const <Object?>[]),
        'schedule': ScriptingHostFunction.async((_) async => true),
        'cancel': ScriptingHostFunction.async((_) async => true),
      },
      'Bonjour': <String, Object?>{
        'browse': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'HomeKit': <String, Object?>{
        'homes': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'HMHomeManager': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'homes': const <Object?>[],
              'primaryHome': null,
              'addEventListener': ScriptingHostFunction.sync((_) => null),
              'removeEventListener': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'Contact': _buildContactsApi(),
      'Haptics': _buildHapticApi(),
      'HapticEngine': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'start': ScriptingHostFunction.async((_) async => true),
              'stop': ScriptingHostFunction.async((_) async => null),
              'playPattern': ScriptingHostFunction.async((_) async => true),
              'makePlayer': ScriptingHostFunction.sync((_) => <String, Object?>{
                    'start': ScriptingHostFunction.sync((_) => true),
                    'stop': ScriptingHostFunction.sync((_) => true),
                  }),
            }),
      },
      'HapticPattern': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'events': a.firstOrNull ?? const []})},
      'HapticEvent': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': a.firstOrNull?.toString() ?? 'transient'})},
      'ScreenCapture': <String, Object?>{
        'isSupported': false,
        'createSession': ScriptingHostFunction.async((_) async => throw StateError('当前环境不支持原生屏幕录制')),
      },
      'HeadphoneMotionManager': <String, Object?>{
        'isDeviceMotionAvailable': false,
        'isDeviceMotionActive': false,
        'startDeviceMotionUpdates': ScriptingHostFunction.sync((_) => false),
        'stopDeviceMotionUpdates': ScriptingHostFunction.sync((_) => null),
      },
      'BluetoothCentralManager': <String, Object?>{
        'state': 'poweredOff',
        'startScan': ScriptingHostFunction.async((_) async => false),
        'stopScan': ScriptingHostFunction.sync((_) => null),
        'retrievePeripherals': ScriptingHostFunction.async((_) async => const <Object?>[]),
        'retrieveConnectedPeripherals': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'BluetoothPeripheralManager': <String, Object?>{
        'state': 'poweredOff',
        'startAdvertising': ScriptingHostFunction.async((_) async => false),
        'stopAdvertising': ScriptingHostFunction.sync((_) => null),
      },
      'BluetoothBackground': const <String, Object?>{},
      'MapSearch': <String, Object?>{
        'search': ScriptingHostFunction.async((_) async => const <Object?>[]),
        'searchPointsOfInterest': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'MapDirections': <String, Object?>{
        'calculate': ScriptingHostFunction.async((_) async => const <String, Object?>{'routes': <Object?>[]}),
        'calculateETA': ScriptingHostFunction.async((_) async => const <String, Object?>{'expectedTravelTime': 0}),
      },
      'MapSnapshotter': <String, Object?>{
        'take': ScriptingHostFunction.async((_) async => _makeUiImageObject()),
      },
      'MapLookAround': <String, Object?>{
        'request': ScriptingHostFunction.async((_) async => null),
      },
      'MapUtils': <String, Object?>{
        'distance': ScriptingHostFunction.sync((_) => 0.0),
        'regionFromCoordinates': ScriptingHostFunction.sync((_) => const <String, Object?>{'latitude': 0.0, 'longitude': 0.0, 'latitudeDelta': 0.05, 'longitudeDelta': 0.05}),
        'regionContains': ScriptingHostFunction.sync((_) => true),
      },
      'GitHub': <String, Object?>{
        'searchRepositories': ScriptingHostFunction.async((_) async => const <Object?>[]),
        'searchIssues': ScriptingHostFunction.async((_) async => const <Object?>[]),
        'searchCode': ScriptingHostFunction.async((_) async => const <Object?>[]),
      },
      'Keyboard': <String, Object?>{
        'dismiss': ScriptingHostFunction.sync((_) => null),
        'isVisible': false,
      },
      'FontPicker': <String, Object?>{
        'pick': ScriptingHostFunction.async((_) async => null),
      },
      'DocumentInteraction': <String, Object?>{
        'present': ScriptingHostFunction.async((_) async => false),
        'openInMenu': ScriptingHostFunction.async((_) async => false),
        'optionsMenu': ScriptingHostFunction.async((_) async => false),
      },
      'AirPlay': <String, Object?>{
        'presentRoutePicker': ScriptingHostFunction.async((_) async => null),
      },
      'AVPlayer': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'url': a.firstOrNull?.toString() ?? '',
              'rate': 0.0,
              'volume': 1.0,
              'currentTime': 0.0,
              'duration': 0.0,
              'play': ScriptingHostFunction.sync((_) => null),
              'pause': ScriptingHostFunction.sync((_) => null),
              'seek': ScriptingHostFunction.async((_) async => true),
              'dispose': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'AVAsset': <String, Object?>{
        'fromURL': ScriptingHostFunction.sync((a) => <String, Object?>{
              'url': a.firstOrNull?.toString() ?? '',
              'duration': 0.0,
              'tracks': const <Object?>[],
              'loadMetadata': ScriptingHostFunction.async((_) async => const <Object?>[]),
            }),
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'url': a.firstOrNull?.toString() ?? '',
              'duration': 0.0,
              'tracks': const <Object?>[],
            }),
      },
      'AVAudio': const <String, Object?>{},
      'AVAudioEngine': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'isRunning': false,
              'start': ScriptingHostFunction.async((_) async => false),
              'stop': ScriptingHostFunction.sync((_) => null),
              'dispose': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'AVCaptureDevice': <String, Object?>{
        'devices': ScriptingHostFunction.sync((_) => const <Object?>[]),
        'defaultDevice': ScriptingHostFunction.sync((_) => null),
      },
      'AudioCapture': <String, Object?>{
        'isAvailable': false,
        'start': ScriptingHostFunction.async((_) async => false),
        'stop': ScriptingHostFunction.async((_) async => null),
      },
      'Sound': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'play': ScriptingHostFunction.async((_) async => true),
              'stop': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'MediaPlayer': <String, Object?>{
        'nowPlayingInfo': null,
      },
      'MediaComposer': <String, Object?>{
        'compose': ScriptingHostFunction.async((_) async => null),
      },
      'VideoEditor': <String, Object?>{
        'canEditVideo': ScriptingHostFunction.sync((_) => false),
        'present': ScriptingHostFunction.async((_) async => null),
      },
      'ImageIO': <String, Object?>{
        'readMetadata': ScriptingHostFunction.async((_) async => const <String, Object?>{}),
      },
      'ExternalDisplay': <String, Object?>{
        'isConnected': false,
      },
      'IntentMemoryStorage': _buildStorageApi(),
      'DeviceServices': const <String, Object?>{},
      'MailUI': <String, Object?>{
        'canSendMail': false,
        'present': ScriptingHostFunction.async((_) async => 'cancelled'),
      },
      'TranslationUIProvider': <String, Object?>{
        'translate': translationApi['translate'],
      },
      'LanguageModelSession': languageModelSessionApi,
      'AssistantTool': assistantToolApi,
      'HttpServer': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'start': ScriptingHostFunction.async((_) async => false),
              'stop': ScriptingHostFunction.async((_) async => null),
              'route': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'HttpRequest': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? a.first : <String, Object?>{})},
      'HttpResponse': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? a.first : <String, Object?>{})},
      'WebSocketSession': _buildWebSocketApi(engine),
      'SocketIOClient': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'connect': ScriptingHostFunction.sync((_) => null),
              'disconnect': ScriptingHostFunction.sync((_) => null),
              'on': ScriptingHostFunction.sync((_) => null),
              'emit': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'SocketManager': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'defaultSocket': <String, Object?>{
                'connect': ScriptingHostFunction.sync((_) => null),
                'disconnect': ScriptingHostFunction.sync((_) => null),
                'on': ScriptingHostFunction.sync((_) => null),
                'emit': ScriptingHostFunction.sync((_) => null),
              },
            }),
      },
      'SFTPClient': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'connect': ScriptingHostFunction.async((_) async => false),
              'disconnect': ScriptingHostFunction.async((_) async => null),
              'listDirectory': ScriptingHostFunction.async((_) async => const <Object?>[]),
            }),
      },
      'Shell': <String, Object?>{
        'run': ScriptingHostFunction.async((_) async => const <String, Object?>{'exitCode': 1, 'stdout': '', 'stderr': 'Shell unavailable in sandbox'}),
      },
      'Python': <String, Object?>{
        'run': ScriptingHostFunction.async((_) async => null),
      },
      'Rime': <String, Object?>{
        'setup': ScriptingHostFunction.async((_) async => false),
      },
      'Thread': <String, Object?>{
        'sleep': ScriptingHostFunction.async((a) async {
          final ms = a.isNotEmpty ? _toSafeInt(a[0], fallback: 0, min: 0, max: 10000) : 0;
          await Future<void>.delayed(Duration(milliseconds: ms));
          return null;
        }),
      },
      'CalendarEvent': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{})},
      'RecurrenceRule': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{})},
      'RecurrenceEnd': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{})},
      'EventAlarm': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{})},
      'HealthUnit': <String, Object?>{
        'count': ScriptingHostFunction.sync((_) => 'count'),
        'percent': ScriptingHostFunction.sync((_) => '%'),
        'second': ScriptingHostFunction.sync((_) => 's'),
        'minute': ScriptingHostFunction.sync((_) => 'min'),
        'hour': ScriptingHostFunction.sync((_) => 'hr'),
        'meter': ScriptingHostFunction.sync((_) => 'm'),
        'kilometer': ScriptingHostFunction.sync((_) => 'km'),
        'kilocalorie': ScriptingHostFunction.sync((_) => 'kcal'),
        'gram': ScriptingHostFunction.sync((_) => 'g'),
        'kilogram': ScriptingHostFunction.sync((_) => 'kg'),
        'fromString': ScriptingHostFunction.sync((a) => a.firstOrNull?.toString() ?? 'count'),
      },
      'ChartAxisLabelFormat': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{}),
      },
      'EditMode': const <String, Object?>{'inactive': 'inactive', 'active': 'active', 'transient': 'transient'},
      'UIImageSymbolConfiguration': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{})},
      'TabViewCustomization': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{})},
    };
  }
}

// =============================================================================
// Helpers & Pure-Dart Zero-Dependency Crypto (SHA-256, HMAC-SHA256, MD5, UUIDv4)
// =============================================================================

({
  String title,
  String message,
  String? confirmLabel,
  String? cancelLabel,
  String? placeholder,
  String? defaultValue,
  bool destructive,
  bool obscureText,
}) _parseDialogArgs(List<Object?> args, {required String defaultTitle}) {
  if (args.isNotEmpty && args[0] is Map) {
    final m = Map<String, Object?>.from(args[0] as Map);
    return (
      title: (m['title']?.toString().trim().isNotEmpty == true)
          ? m['title'].toString().trim()
          : defaultTitle,
      message: (m['message'] ?? m['subtitle'] ?? '').toString(),
      confirmLabel: m['confirmLabel']?.toString() ?? m['buttonLabel']?.toString() ?? m['okLabel']?.toString(),
      cancelLabel: m['cancelLabel']?.toString(),
      placeholder: m['placeholder']?.toString(),
      defaultValue: m['defaultValue']?.toString() ?? m['value']?.toString(),
      destructive: m['destructive'] == true,
      obscureText: m['obscureText'] == true,
    );
  }
  final first = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
  final second = args.length > 1 ? args[1]?.toString() ?? '' : '';
  if (second.isEmpty) {
    return (
      title: defaultTitle,
      message: first,
      confirmLabel: null,
      cancelLabel: null,
      placeholder: null,
      defaultValue: null,
      destructive: false,
      obscureText: false,
    );
  }
  return (
    title: first.isNotEmpty ? first : defaultTitle,
    message: second,
    confirmLabel: null,
    cancelLabel: null,
    placeholder: null,
    defaultValue: null,
    destructive: false,
    obscureText: false,
  );
}

Uri _validateMiniAppExternalHttpUrl(
  String raw, {
  required bool blockRestrictedHosts,
}) {
  if (hasMiniAppUnsafeUrlCharacters(raw)) {
    throw ArgumentError('链接包含非法控制字符或反斜杠');
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('链接不能为空');
  }
  if (hasMiniAppAuthorityUserInfo(trimmed)) {
    throw ArgumentError('禁止在链接中携带凭据或 userInfo (@)');
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.trim().isEmpty) {
    throw ArgumentError('仅允许合法的 http(s) 外部链接');
  }
  if (blockRestrictedHosts && isMiniAppRestrictedHost(uri.host)) {
    throw ArgumentError('出于安全策略，禁止访问本机、内网元数据或受限主机：${uri.host}');
  }
  return uri;
}

String _joinPaths(List<String> segments) {
  final cleaned = segments.where((s) => s.isNotEmpty).join('/').replaceAll('\\', '/');
  final isAbs = cleaned.startsWith('/');
  final stack = <String>[];
  for (final part in cleaned.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (stack.isNotEmpty && stack.last != '..') {
        stack.removeLast();
      } else if (!isAbs) {
        stack.add('..');
      }
    } else {
      stack.add(part);
    }
  }
  final joined = stack.join('/');
  return isAbs ? '/$joined' : (joined.isEmpty ? '.' : joined);
}

const int _maxZipExtractTotalBytes = 32 * 1024 * 1024;
const int _maxArchiveEntries = 2000;
const int _maxArchiveSingleEntryBytes = 16 * 1024 * 1024;
const int _maxArchiveDirDepth = 32;
const int _maxCloudSharedSingleValueBytes = 4 * 1024 * 1024;
const int _maxCloudSharedTotalBytes = 16 * 1024 * 1024;
const int _maxCoerceBytesDepth = 4;
const int _maxCoerceBytesLength = 32 * 1024 * 1024;
const int _maxBase64DecodedBytes = 16 * 1024 * 1024;
const int _maxJwtSegmentBytes = 1 * 1024 * 1024;

Uint8List _safeBase64Decode(String raw, {int maxBytes = _maxBase64DecodedBytes}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return Uint8List(0);
  final maxEncodedChars = ((maxBytes + 2) ~/ 3) * 4;
  if (trimmed.length > maxEncodedChars) {
    throw RangeError(
      'Base64 输入长度 (${trimmed.length}) 超过安全上限 (最大解码 $maxBytes bytes)',
    );
  }
  var padding = 0;
  if (trimmed.endsWith('==')) {
    padding = 2;
  } else if (trimmed.endsWith('=')) {
    padding = 1;
  }
  final estimatedBytes = ((trimmed.length + 3) ~/ 4) * 3 - padding;
  if (estimatedBytes > maxBytes) {
    throw RangeError(
      'Base64 解码体积 ($estimatedBytes bytes) 超过安全上限 ($maxBytes bytes)',
    );
  }
  final decoded = base64Decode(trimmed);
  if (decoded.length > maxBytes) {
    throw RangeError(
      'Base64 解码体积 (${decoded.length} bytes) 超过安全上限 ($maxBytes bytes)',
    );
  }
  return decoded;
}

int _parsePbkdf2Iterations(Object? raw, {int fallback = 100000}) {
  if (raw == null) return fallback;
  if (raw is! num || !raw.isFinite) {
    throw ArgumentError.value(raw, 'iterations', 'PBKDF2 iterations must be a finite integer');
  }
  final truncated = raw.truncateToDouble();
  if (truncated < 1 || truncated > MiniAppCrypto.maxPbkdf2Iterations) {
    throw RangeError(
      'PBKDF2 iterations ($raw) out of allowed range (1..${MiniAppCrypto.maxPbkdf2Iterations})',
    );
  }
  return truncated.toInt();
}

int _parsePbkdf2BitLength(Object? raw, {int fallbackBits = 256}) {
  if (raw == null) return fallbackBits;
  if (raw is! num || !raw.isFinite) {
    throw ArgumentError.value(raw, 'length', 'PBKDF2 derived bit length must be a finite integer');
  }
  final truncated = raw.truncateToDouble();
  if (truncated < 1 || truncated > MiniAppCrypto.maxPbkdf2KeyBits) {
    throw RangeError(
      'PBKDF2 derived bit length ($raw) out of allowed range (1..${MiniAppCrypto.maxPbkdf2KeyBits})',
    );
  }
  return truncated.toInt();
}

int _parsePbkdf2ByteLength(Object? raw, {int fallbackBytes = 32}) {
  if (raw == null) return fallbackBytes;
  if (raw is! num || !raw.isFinite) {
    throw ArgumentError.value(raw, 'keyLength', 'PBKDF2 keyLength must be a finite integer');
  }
  final truncated = raw.truncateToDouble();
  if (truncated < 1 || truncated > MiniAppCrypto.maxPbkdf2KeyBytes) {
    throw RangeError(
      'PBKDF2 keyLength ($raw) out of allowed range (1..${MiniAppCrypto.maxPbkdf2KeyBytes} bytes)',
    );
  }
  return truncated.toInt();
}

Uint8List _coerceBytes(
  Object? raw, {
  int depth = 0,
  int maxBytes = _maxCoerceBytesLength,
}) {
  if (depth > _maxCoerceBytesDepth) {
    throw StateError('字节转换递归深度超过安全上限 ($_maxCoerceBytesDepth)');
  }
  if (raw == null) return Uint8List(0);
  if (raw is Uint8List) {
    if (raw.length > maxBytes) {
      throw RangeError('字节长度 (${raw.length}) 超过安全上限 ($maxBytes bytes)');
    }
    return raw;
  }
  if (raw is Map) {
    final gbData = raw['__gb_data__'];
    if (gbData is Uint8List) {
      if (gbData.length > maxBytes) {
        throw RangeError('字节长度 (${gbData.length}) 超过安全上限 ($maxBytes bytes)');
      }
      return gbData;
    }
    final gbUint8 = raw['__gb_uint8__'];
    if (gbUint8 is List<int>) {
      if (gbUint8.length > maxBytes) {
        throw RangeError('字节长度 (${gbUint8.length}) 超过安全上限 ($maxBytes bytes)');
      }
      return Uint8List.fromList(gbUint8);
    }
    final gbBlob = raw['__gb_blob__'];
    if (gbBlob is List<int>) {
      if (gbBlob.length > maxBytes) {
        throw RangeError('字节长度 (${gbBlob.length}) 超过安全上限 ($maxBytes bytes)');
      }
      return Uint8List.fromList(gbBlob);
    }
    if (raw['toBytes'] is ScriptingCallable) {
      final res = (raw['toBytes'] as ScriptingCallable).callSync(const []);
      if (identical(res, raw)) {
        throw StateError('字节转换检测到自引用对象 (toBytes 返回自身)');
      }
      return _coerceBytes(res, depth: depth + 1, maxBytes: maxBytes);
    }
    if (raw['__gb_uiimage__'] == true && raw['base64'] is String) {
      try {
        return _safeBase64Decode(raw['base64'] as String, maxBytes: maxBytes);
      } on RangeError {
        rethrow;
      } catch (_) {}
    }
  }
  if (raw is List) {
    if (raw.length > maxBytes) {
      throw RangeError('字节数组长度 (${raw.length}) 超过安全上限 ($maxBytes bytes)');
    }
    return Uint8List.fromList(
      [for (final e in raw) (_toSafeInt(e) & 0xFF)],
    );
  }
  final text = raw.toString();
  if (text.length > maxBytes) {
    throw RangeError('字符串字节长度 (${text.length}) 超过安全上限 ($maxBytes bytes)');
  }
  final encoded = utf8.encode(text);
  if (encoded.length > maxBytes) {
    throw RangeError('字符串 UTF-8 字节长度 (${encoded.length}) 超过安全上限 ($maxBytes bytes)');
  }
  return Uint8List.fromList(encoded);
}

String _validateSafeArchiveEntryPath(String rawPath) {
  if (rawPath.contains('\u0000')) {
    throw ArgumentError('归档条目路径包含非法空字节');
  }
  for (var i = 0; i < rawPath.length; i++) {
    final code = rawPath.codeUnitAt(i);
    if (code <= 0x1F || code == 0x7F) {
      throw ArgumentError('归档条目路径包含非法控制字符');
    }
  }
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('归档条目路径不能为空');
  }
  if (trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      RegExp(r'^[a-zA-Z]:').hasMatch(trimmed)) {
    throw ArgumentError('归档条目路径禁止使用绝对路径: $rawPath');
  }
  final segments = trimmed.split(RegExp(r'[/\\]'));
  final safeParts = <String>[];
  for (final seg in segments) {
    if (seg == '..') {
      throw ArgumentError('归档条目路径禁止包含上级目录跳转 (..): $rawPath');
    }
    if (seg.isEmpty || seg == '.') continue;
    safeParts.add(seg);
  }
  if (safeParts.isEmpty) {
    throw ArgumentError('归档条目路径无效: $rawPath');
  }
  return safeParts.join('/');
}

int _toSafeInt(Object? raw, {int fallback = 0, int? min, int? max}) {
  int clampResult(int v) {
    var out = v;
    if (min != null && out < min) out = min;
    if (max != null && out > max) out = max;
    return out;
  }

  if (raw is int) return clampResult(raw);
  if (raw is double) {
    if (!raw.isFinite) return clampResult(fallback);
    final trunc = raw.truncateToDouble();
    if (trunc >= 9007199254740991.0) {
      return clampResult(max ?? 9007199254740991);
    }
    if (trunc <= -9007199254740991.0) {
      return clampResult(min ?? -9007199254740991);
    }
    return clampResult(trunc.toInt());
  }
  return clampResult(fallback);
}

int? _tryToSafeInt(Object? raw, {int? min, int? max}) {
  if (raw is! num || !raw.isFinite) return null;
  return _toSafeInt(raw, min: min, max: max);
}

String _bytesToHex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Object? _cloneJsonSafe(Object? v) {
  if (v == null || v is bool || v is num || v is String) return v;
  if (v is List) return [for (final item in v) _cloneJsonSafe(item)];
  if (v is Map) {
    return <String, dynamic>{
      for (final e in v.entries) e.key.toString(): _cloneJsonSafe(e.value),
    };
  }
  return v.toString();
}

/// Zero-dependency pure-Dart FIPS 180-4 SHA-256, RFC 2104 HMAC-SHA256, RFC 1321 MD5, and RFC 4122 UUIDv4.
abstract final class MiniAppCrypto {
  static const int maxPbkdf2Iterations = 600000;
  static const int maxPbkdf2KeyBytes = 1024;
  static const int maxPbkdf2KeyBits = maxPbkdf2KeyBytes * 8;
  static const int maxGetRandomValuesBytes = 65536;

  static const List<int> _sha256K = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  static int _rotr32(int x, int n) => ((x >>> n) | ((x << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF;
  static int _rotl32(int x, int n) => (((x << n) & 0xFFFFFFFF) | (x >>> (32 - n))) & 0xFFFFFFFF;

  static Uint8List sha256(Uint8List data) {
    var h0 = 0x6a09e667;
    var h1 = 0xbb67ae85;
    var h2 = 0x3c6ef372;
    var h3 = 0xa54ff53a;
    var h4 = 0x510e527f;
    var h5 = 0x9b05688c;
    var h6 = 0x1f83d9ab;
    var h7 = 0x5be0cd19;

    final bitLen = data.length * 8;
    final rem = (data.length + 1 + 8) % 64;
    final padLen = rem == 0 ? 0 : 64 - rem;
    final padded = Uint8List(data.length + 1 + padLen + 8)
      ..setAll(0, data)
      ..[data.length] = 0x80;
    final bd = ByteData.sublistView(padded);
    bd.setUint32(padded.length - 8, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(padded.length - 4, bitLen & 0xFFFFFFFF, Endian.big);

    final w = Uint32List(64);
    for (var offset = 0; offset < padded.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4, Endian.big);
      }
      for (var i = 16; i < 64; i++) {
        final s0 = _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final s1 = _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
      }
      var a = h0;
      var b = h1;
      var c = h2;
      var d = h3;
      var e = h4;
      var f = h5;
      var g = h6;
      var h = h7;
      for (var i = 0; i < 64; i++) {
        final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
        final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
        final temp1 = (h + s1 + ch + _sha256K[i] + w[i]) & 0xFFFFFFFF;
        final s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xFFFFFFFF;
        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xFFFFFFFF;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xFFFFFFFF;
      }
      h0 = (h0 + a) & 0xFFFFFFFF;
      h1 = (h1 + b) & 0xFFFFFFFF;
      h2 = (h2 + c) & 0xFFFFFFFF;
      h3 = (h3 + d) & 0xFFFFFFFF;
      h4 = (h4 + e) & 0xFFFFFFFF;
      h5 = (h5 + f) & 0xFFFFFFFF;
      h6 = (h6 + g) & 0xFFFFFFFF;
      h7 = (h7 + h) & 0xFFFFFFFF;
    }

    final out = Uint8List(32);
    final ob = ByteData.sublistView(out);
    ob.setUint32(0, h0, Endian.big);
    ob.setUint32(4, h1, Endian.big);
    ob.setUint32(8, h2, Endian.big);
    ob.setUint32(12, h3, Endian.big);
    ob.setUint32(16, h4, Endian.big);
    ob.setUint32(20, h5, Endian.big);
    ob.setUint32(24, h6, Endian.big);
    ob.setUint32(28, h7, Endian.big);
    return out;
  }

  static Uint8List hmacSha256(Uint8List key, Uint8List message) {
    const blockSize = 64;
    final k0 = Uint8List(blockSize);
    final normalizedKey = key.length > blockSize ? sha256(key) : key;
    k0.setAll(0, normalizedKey);
    final ipad = Uint8List(blockSize + message.length);
    final opad = Uint8List(blockSize + 32);
    for (var i = 0; i < blockSize; i++) {
      ipad[i] = k0[i] ^ 0x36;
      opad[i] = k0[i] ^ 0x5c;
    }
    ipad.setAll(blockSize, message);
    opad.setAll(blockSize, sha256(ipad));
    return sha256(opad);
  }

  static const List<int> _md5S = <int>[
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
  ];

  static const List<int> _md5K = <int>[
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
  ];

  static Uint8List md5(Uint8List data) {
    var a0 = 0x67452301;
    var b0 = 0xefcdab89;
    var c0 = 0x98badcfe;
    var d0 = 0x10325476;

    final bitLen = data.length * 8;
    final rem = (data.length + 1 + 8) % 64;
    final padLen = rem == 0 ? 0 : 64 - rem;
    final padded = Uint8List(data.length + 1 + padLen + 8)
      ..setAll(0, data)
      ..[data.length] = 0x80;
    final bd = ByteData.sublistView(padded);
    bd.setUint32(padded.length - 8, bitLen & 0xFFFFFFFF, Endian.little);
    bd.setUint32(padded.length - 4, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.little);

    final m = Uint32List(16);
    for (var offset = 0; offset < padded.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        m[i] = bd.getUint32(offset + i * 4, Endian.little);
      }
      var a = a0;
      var b = b0;
      var c = c0;
      var d = d0;
      for (var i = 0; i < 64; i++) {
        int f;
        int g;
        if (i < 16) {
          f = (b & c) | ((~b & 0xFFFFFFFF) & d);
          g = i;
        } else if (i < 32) {
          f = (d & b) | ((~d & 0xFFFFFFFF) & c);
          g = (5 * i + 1) % 16;
        } else if (i < 48) {
          f = b ^ c ^ d;
          g = (3 * i + 5) % 16;
        } else {
          f = c ^ (b | (~d & 0xFFFFFFFF));
          g = (7 * i) % 16;
        }
        f = (f + a + _md5K[i] + m[g]) & 0xFFFFFFFF;
        a = d;
        d = c;
        c = b;
        b = (b + _rotl32(f, _md5S[i])) & 0xFFFFFFFF;
      }
      a0 = (a0 + a) & 0xFFFFFFFF;
      b0 = (b0 + b) & 0xFFFFFFFF;
      c0 = (c0 + c) & 0xFFFFFFFF;
      d0 = (d0 + d) & 0xFFFFFFFF;
    }

    final out = Uint8List(16);
    final ob = ByteData.sublistView(out);
    ob.setUint32(0, a0, Endian.little);
    ob.setUint32(4, b0, Endian.little);
    ob.setUint32(8, c0, Endian.little);
    ob.setUint32(12, d0, Endian.little);
    return out;
  }

  static String randomUuidV4() {
    final bytes = randomBytes(16);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = _bytesToHex(bytes);
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20, 32)}';
  }

  static Uint8List randomBytes(int length) {
    final n = length.clamp(0, 65536);
    final rng = math.Random.secure();
    return Uint8List.fromList(List<int>.generate(n, (_) => rng.nextInt(256)));
  }

  static bool constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static Uint8List sha1(Uint8List data) {
    var h0 = 0x67452301;
    var h1 = 0xEFCDAB89;
    var h2 = 0x98BADCFE;
    var h3 = 0x10325476;
    var h4 = 0xC3D2E1F0;

    final bitLen = data.length * 8;
    final rem = (data.length + 1 + 8) % 64;
    final padLen = rem == 0 ? 0 : 64 - rem;
    final padded = Uint8List(data.length + 1 + padLen + 8)
      ..setAll(0, data)
      ..[data.length] = 0x80;
    final bd = ByteData.sublistView(padded);
    bd.setUint32(padded.length - 8, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(padded.length - 4, bitLen & 0xFFFFFFFF, Endian.big);

    final w = Uint32List(80);
    for (var offset = 0; offset < padded.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4, Endian.big);
      }
      for (var i = 16; i < 80; i++) {
        w[i] = _rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4;
      for (var i = 0; i < 80; i++) {
        int f, k;
        if (i < 20) {
          f = (b & c) | ((~b & 0xFFFFFFFF) & d);
          k = 0x5A827999;
        } else if (i < 40) {
          f = b ^ c ^ d;
          k = 0x6ED9EBA1;
        } else if (i < 60) {
          f = (b & c) | (b & d) | (c & d);
          k = 0x8F1BBCDC;
        } else {
          f = b ^ c ^ d;
          k = 0xCA62C1D6;
        }
        final temp = (_rotl32(a, 5) + f + e + k + w[i]) & 0xFFFFFFFF;
        e = d;
        d = c;
        c = _rotl32(b, 30);
        b = a;
        a = temp;
      }
      h0 = (h0 + a) & 0xFFFFFFFF;
      h1 = (h1 + b) & 0xFFFFFFFF;
      h2 = (h2 + c) & 0xFFFFFFFF;
      h3 = (h3 + d) & 0xFFFFFFFF;
      h4 = (h4 + e) & 0xFFFFFFFF;
    }

    final out = Uint8List(20);
    final ob = ByteData.sublistView(out);
    ob.setUint32(0, h0, Endian.big);
    ob.setUint32(4, h1, Endian.big);
    ob.setUint32(8, h2, Endian.big);
    ob.setUint32(12, h3, Endian.big);
    ob.setUint32(16, h4, Endian.big);
    return out;
  }

  static Uint8List hmacSha1(Uint8List key, Uint8List message) {
    const blockSize = 64;
    final k0 = Uint8List(blockSize);
    final normalizedKey = key.length > blockSize ? sha1(key) : key;
    k0.setAll(0, normalizedKey);
    final ipad = Uint8List(blockSize + message.length);
    final opad = Uint8List(blockSize + 20);
    for (var i = 0; i < blockSize; i++) {
      ipad[i] = k0[i] ^ 0x36;
      opad[i] = k0[i] ^ 0x5c;
    }
    ipad.setAll(blockSize, message);
    opad.setAll(blockSize, sha1(ipad));
    return sha1(opad);
  }

  // Web-safe 32-bit-pair SHA-512 (FIPS 180-4)
  static const List<int> _sha512KHi = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    0xca273ece, 0xd186b8c7, 0xeada7dd6, 0xf57d4f7f, 0x06f067aa, 0x0a637dc5, 0x113f9804, 0x1b710b35,
    0x28db77f5, 0x32caab7b, 0x3c9ebe0a, 0x431d67c4, 0x4cc5d4be, 0x597f299c, 0x5fcb6fab, 0x6c44198c,
  ];
  static const List<int> _sha512KLo = <int>[
    0xd728ae22, 0x23ef65cd, 0xec4d3b2f, 0x8189dbbc, 0xf348b538, 0xb605d019, 0xaf194f9b, 0xda6d8118,
    0xa3030242, 0x45706fbe, 0x4ee4b28c, 0xd5ffb4e2, 0xf27b896f, 0x3b1696b1, 0x25c71235, 0xcf692694,
    0x9ef14ad2, 0x384f25e3, 0x8b8cd5b5, 0x77ac9c65, 0x592b0275, 0x6ea6e483, 0xbd41fbd4, 0x831153b5,
    0xee66dfab, 0x2db43210, 0x98fb213f, 0xbeef0ee4, 0x3da88fc2, 0x930aa725, 0xe003826f, 0x0a0e6e70,
    0x46d22ffc, 0x5c26c926, 0x5ac42aed, 0x9d95b3df, 0x8baf63de, 0x3c77b2a8, 0x47edaee6, 0x1482353b,
    0x4cf10364, 0xbc423001, 0xd0f89791, 0x0654be30, 0xd6ef5218, 0x5565a910, 0x5771202a, 0x32bbd1b8,
    0xb8d2d0c8, 0x5141ab53, 0xdf8eeb99, 0xe19b48a8, 0xc5c95a63, 0xe3418acb, 0x7763e373, 0xd6b2b8a3,
    0x5defb2fc, 0x43172f60, 0xa1f0ab72, 0x1a6439ec, 0x23631e28, 0xde82bde9, 0xb2c67915, 0xe372532b,
    0xea26619c, 0x21c0c207, 0xcde0eb1e, 0xee6ed178, 0x72176fba, 0xa2c898a6, 0xbef90dae, 0x131c471b,
    0x23047d84, 0x40c72493, 0x15c9bebc, 0x9c100d4c, 0xcb3e42b6, 0xfc657e2a, 0x3ad6faec, 0x4a475817,
  ];

  static Uint8List sha512(Uint8List data) {
    final hHi = Uint32List.fromList([
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]);
    final hLo = Uint32List.fromList([
      0xf3bcc908, 0x84caa73b, 0xfe94f82b, 0x5f1d36f1,
      0xade682d1, 0x2b3e6c1f, 0xfb41bd6b, 0x137e2179,
    ]);

    final bitLen = data.length * 8;
    final rem = (data.length + 1 + 16) % 128;
    final padLen = rem == 0 ? 0 : 128 - rem;
    final padded = Uint8List(data.length + 1 + padLen + 16)
      ..setAll(0, data)
      ..[data.length] = 0x80;
    final bd = ByteData.sublistView(padded);
    bd.setUint32(padded.length - 8, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(padded.length - 4, bitLen & 0xFFFFFFFF, Endian.big);

    final wHi = Uint32List(80);
    final wLo = Uint32List(80);

    (int, int) rotr64(int hi, int lo, int n) {
      if (n < 32) {
        return (
          ((hi >>> n) | ((lo << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF,
          ((lo >>> n) | ((hi << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF,
        );
      }
      final m = n - 32;
      if (m == 0) return (lo, hi);
      return (
        ((lo >>> m) | ((hi << (32 - m)) & 0xFFFFFFFF)) & 0xFFFFFFFF,
        ((hi >>> m) | ((lo << (32 - m)) & 0xFFFFFFFF)) & 0xFFFFFFFF,
      );
    }

    (int, int) shr64(int hi, int lo, int n) => (
          (hi >>> n) & 0xFFFFFFFF,
          ((lo >>> n) | ((hi << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF,
        );

    (int, int) add64(int aHi, int aLo, int bHi, int bLo) {
      final loSum = aLo + bLo;
      final carry = loSum >= 0x100000000 ? 1 : 0;
      return ((aHi + bHi + carry) & 0xFFFFFFFF, loSum & 0xFFFFFFFF);
    }

    for (var offset = 0; offset < padded.length; offset += 128) {
      for (var i = 0; i < 16; i++) {
        wHi[i] = bd.getUint32(offset + i * 8, Endian.big);
        wLo[i] = bd.getUint32(offset + i * 8 + 4, Endian.big);
      }
      for (var i = 16; i < 80; i++) {
        final (a1Hi, a1Lo) = rotr64(wHi[i - 15], wLo[i - 15], 1);
        final (a2Hi, a2Lo) = rotr64(wHi[i - 15], wLo[i - 15], 8);
        final (a3Hi, a3Lo) = shr64(wHi[i - 15], wLo[i - 15], 7);
        final s0Hi = a1Hi ^ a2Hi ^ a3Hi;
        final s0Lo = a1Lo ^ a2Lo ^ a3Lo;

        final (b1Hi, b1Lo) = rotr64(wHi[i - 2], wLo[i - 2], 19);
        final (b2Hi, b2Lo) = rotr64(wHi[i - 2], wLo[i - 2], 61);
        final (b3Hi, b3Lo) = shr64(wHi[i - 2], wLo[i - 2], 6);
        final s1Hi = b1Hi ^ b2Hi ^ b3Hi;
        final s1Lo = b1Lo ^ b2Lo ^ b3Lo;

        final (t1Hi, t1Lo) = add64(wHi[i - 16], wLo[i - 16], s0Hi, s0Lo);
        final (t2Hi, t2Lo) = add64(wHi[i - 7], wLo[i - 7], s1Hi, s1Lo);
        final (sumHi, sumLo) = add64(t1Hi, t1Lo, t2Hi, t2Lo);
        wHi[i] = sumHi;
        wLo[i] = sumLo;
      }

      var aHi = hHi[0], aLo = hLo[0];
      var bHi = hHi[1], bLo = hLo[1];
      var cHi = hHi[2], cLo = hLo[2];
      var dHi = hHi[3], dLo = hLo[3];
      var eHi = hHi[4], eLo = hLo[4];
      var fHi = hHi[5], fLo = hLo[5];
      var gHi = hHi[6], gLo = hLo[6];
      var hhHi = hHi[7], hhLo = hLo[7];

      for (var i = 0; i < 80; i++) {
        final (e1Hi, e1Lo) = rotr64(eHi, eLo, 14);
        final (e2Hi, e2Lo) = rotr64(eHi, eLo, 18);
        final (e3Hi, e3Lo) = rotr64(eHi, eLo, 41);
        final s1Hi = e1Hi ^ e2Hi ^ e3Hi;
        final s1Lo = e1Lo ^ e2Lo ^ e3Lo;

        final chHi = (eHi & fHi) ^ ((~eHi & 0xFFFFFFFF) & gHi);
        final chLo = (eLo & fLo) ^ ((~eLo & 0xFFFFFFFF) & gLo);

        var (t1Hi, t1Lo) = add64(hhHi, hhLo, s1Hi, s1Lo);
        (t1Hi, t1Lo) = add64(t1Hi, t1Lo, chHi, chLo);
        (t1Hi, t1Lo) = add64(t1Hi, t1Lo, _sha512KHi[i], _sha512KLo[i]);
        (t1Hi, t1Lo) = add64(t1Hi, t1Lo, wHi[i], wLo[i]);

        final (a1Hi, a1Lo) = rotr64(aHi, aLo, 28);
        final (a2Hi, a2Lo) = rotr64(aHi, aLo, 34);
        final (a3Hi, a3Lo) = rotr64(aHi, aLo, 39);
        final s0Hi = a1Hi ^ a2Hi ^ a3Hi;
        final s0Lo = a1Lo ^ a2Lo ^ a3Lo;

        final majHi = (aHi & bHi) ^ (aHi & cHi) ^ (bHi & cHi);
        final majLo = (aLo & bLo) ^ (aLo & cLo) ^ (bLo & cLo);
        final (t2Hi, t2Lo) = add64(s0Hi, s0Lo, majHi, majLo);

        hhHi = gHi;
        hhLo = gLo;
        gHi = fHi;
        gLo = fLo;
        fHi = eHi;
        fLo = eLo;
        final (neHi, neLo) = add64(dHi, dLo, t1Hi, t1Lo);
        eHi = neHi;
        eLo = neLo;
        dHi = cHi;
        dLo = cLo;
        cHi = bHi;
        cLo = bLo;
        bHi = aHi;
        bLo = aLo;
        final (naHi, naLo) = add64(t1Hi, t1Lo, t2Hi, t2Lo);
        aHi = naHi;
        aLo = naLo;
      }

      final valsHi = [aHi, bHi, cHi, dHi, eHi, fHi, gHi, hhHi];
      final valsLo = [aLo, bLo, cLo, dLo, eLo, fLo, gLo, hhLo];
      for (var i = 0; i < 8; i++) {
        final (nh, nl) = add64(hHi[i], hLo[i], valsHi[i], valsLo[i]);
        hHi[i] = nh;
        hLo[i] = nl;
      }
    }

    final out = Uint8List(64);
    final ob = ByteData.sublistView(out);
    for (var i = 0; i < 8; i++) {
      ob.setUint32(i * 8, hHi[i], Endian.big);
      ob.setUint32(i * 8 + 4, hLo[i], Endian.big);
    }
    return out;
  }

  static Uint8List hmacSha512(Uint8List key, Uint8List message) {
    const blockSize = 128;
    final k0 = Uint8List(blockSize);
    final normalizedKey = key.length > blockSize ? sha512(key) : key;
    k0.setAll(0, normalizedKey);
    final ipad = Uint8List(blockSize + message.length);
    final opad = Uint8List(blockSize + 64);
    for (var i = 0; i < blockSize; i++) {
      ipad[i] = k0[i] ^ 0x36;
      opad[i] = k0[i] ^ 0x5c;
    }
    ipad.setAll(blockSize, message);
    opad.setAll(blockSize, sha512(ipad));
    return sha512(opad);
  }

  /// RFC 2898 PBKDF2-HMAC (SHA-256 default, also supports SHA-512 and SHA-1).
  static Uint8List pbkdf2(
    Uint8List password,
    Uint8List salt, {
    int iterations = 100000,
    int keyLength = 32,
    String hash = 'SHA-256',
  }) {
    if (iterations < 1 || iterations > maxPbkdf2Iterations) {
      throw RangeError.range(
        iterations,
        1,
        maxPbkdf2Iterations,
        'iterations',
        'PBKDF2 iterations must be between 1 and $maxPbkdf2Iterations',
      );
    }
    if (keyLength < 1 || keyLength > maxPbkdf2KeyBytes) {
      throw RangeError.range(
        keyLength,
        1,
        maxPbkdf2KeyBytes,
        'keyLength',
        'PBKDF2 keyLength must be between 1 and $maxPbkdf2KeyBytes bytes',
      );
    }
    final iter = iterations;
    final dkLen = keyLength;
    final normalizedHash = hash.trim().toUpperCase();
    Uint8List Function(Uint8List, Uint8List) prf;
    int hLen;
    if (normalizedHash == 'SHA-512' || normalizedHash == 'SHA512') {
      prf = hmacSha512;
      hLen = 64;
    } else if (normalizedHash == 'SHA-1' || normalizedHash == 'SHA1') {
      prf = hmacSha1;
      hLen = 20;
    } else {
      prf = hmacSha256;
      hLen = 32;
    }

    final blocks = (dkLen + hLen - 1) ~/ hLen;
    final out = Uint8List(dkLen);
    final saltBlock = Uint8List(salt.length + 4)..setAll(0, salt);
    final sbBd = ByteData.sublistView(saltBlock);

    var outOffset = 0;
    for (var blockIndex = 1; blockIndex <= blocks; blockIndex++) {
      sbBd.setUint32(salt.length, blockIndex, Endian.big);
      var u = prf(password, saltBlock);
      final t = Uint8List.fromList(u);
      for (var i = 1; i < iter; i++) {
        u = prf(password, u);
        for (var j = 0; j < hLen; j++) {
          t[j] ^= u[j];
        }
      }
      final take = math.min(hLen, dkLen - outOffset);
      out.setRange(outOffset, outOffset + take, t);
      outOffset += take;
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // FIPS 197 AES-128 / AES-192 / AES-256 + AES-CBC (PKCS#7) + AES-GCM (NIST SP 800-38D)
  // ---------------------------------------------------------------------------

  static const List<int> _aesSbox = <int>[
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
  ];

  static const List<int> _aesInvSbox = <int>[
    0x52, 0x09, 0x6a, 0xd5, 0x30, 0x36, 0xa5, 0x38, 0xbf, 0x40, 0xa3, 0x9e, 0x81, 0xf3, 0xd7, 0xfb,
    0x7c, 0xe3, 0x39, 0x82, 0x9b, 0x2f, 0xff, 0x87, 0x34, 0x8e, 0x43, 0x44, 0xc4, 0xde, 0xe9, 0xcb,
    0x54, 0x7b, 0x94, 0x32, 0xa6, 0xc2, 0x23, 0x3d, 0xee, 0x4c, 0x95, 0x0b, 0x42, 0xfa, 0xc3, 0x4e,
    0x08, 0x2e, 0xa1, 0x66, 0x28, 0xd9, 0x24, 0xb2, 0x76, 0x5b, 0xa2, 0x49, 0x6d, 0x8b, 0xd1, 0x25,
    0x72, 0xf8, 0xf6, 0x64, 0x86, 0x68, 0x98, 0x16, 0xd4, 0xa4, 0x5c, 0xcc, 0x5d, 0x65, 0xb6, 0x92,
    0x6c, 0x70, 0x48, 0x50, 0xfd, 0xed, 0xb9, 0xda, 0x5e, 0x15, 0x46, 0x57, 0xa7, 0x8d, 0x9d, 0x84,
    0x90, 0xd8, 0xab, 0x00, 0x8c, 0xbc, 0xd3, 0x0a, 0xf7, 0xe4, 0x58, 0x05, 0xb8, 0xb3, 0x45, 0x06,
    0xd0, 0x2c, 0x1e, 0x8f, 0xca, 0x3f, 0x0f, 0x02, 0xc1, 0xaf, 0xbd, 0x03, 0x01, 0x13, 0x8a, 0x6b,
    0x3a, 0x91, 0x11, 0x41, 0x4f, 0x67, 0xdc, 0xea, 0x97, 0xf2, 0xcf, 0xce, 0xf0, 0xb4, 0xe6, 0x73,
    0x96, 0xac, 0x74, 0x22, 0xe7, 0xad, 0x35, 0x85, 0xe2, 0xf9, 0x37, 0xe8, 0x1c, 0x75, 0xdf, 0x6e,
    0x47, 0xf1, 0x1a, 0x71, 0x1d, 0x29, 0xc5, 0x89, 0x6f, 0xb7, 0x62, 0x0e, 0xaa, 0x18, 0xbe, 0x1b,
    0xfc, 0x56, 0x3e, 0x4b, 0xc6, 0xd2, 0x79, 0x20, 0x9a, 0xdb, 0xc0, 0xfe, 0x78, 0xcd, 0x5a, 0xf4,
    0x1f, 0xdd, 0xa8, 0x33, 0x88, 0x07, 0xc7, 0x31, 0xb1, 0x12, 0x10, 0x59, 0x27, 0x80, 0xec, 0x5f,
    0x60, 0x51, 0x7f, 0xa9, 0x19, 0xb5, 0x4a, 0x0d, 0x2d, 0xe5, 0x7a, 0x9f, 0x93, 0xc9, 0x9c, 0xef,
    0xa0, 0xe0, 0x3b, 0x4d, 0xae, 0x2a, 0xf5, 0xb0, 0xc8, 0xeb, 0xbb, 0x3c, 0x83, 0x53, 0x99, 0x61,
    0x17, 0x2b, 0x04, 0x7e, 0xba, 0x77, 0xd6, 0x26, 0xe1, 0x69, 0x14, 0x63, 0x55, 0x21, 0x0c, 0x7d,
  ];

  static const List<int> _aesRcon = <int>[0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36];

  static int _xtime(int x) => ((x << 1) ^ ((x & 0x80) != 0 ? 0x1b : 0x00)) & 0xFF;

  static int _gfMul(int a, int b) {
    var p = 0;
    var aa = a;
    var bb = b;
    for (var i = 0; i < 8; i++) {
      if ((bb & 1) != 0) p ^= aa;
      aa = _xtime(aa);
      bb >>= 1;
    }
    return p & 0xFF;
  }

  static ({Uint8List roundKeys, int rounds}) _aesExpandKey(Uint8List key) {
    final nk = key.length ~/ 4;
    if (key.length != 16 && key.length != 24 && key.length != 32) {
      throw ArgumentError('AES key must be 16, 24, or 32 bytes (got ${key.length})');
    }
    final nr = nk + 6;
    final totalWords = 4 * (nr + 1);
    final w = Uint8List(totalWords * 4);
    w.setAll(0, key);
    final temp = Uint8List(4);
    for (var i = nk; i < totalWords; i++) {
      temp[0] = w[(i - 1) * 4];
      temp[1] = w[(i - 1) * 4 + 1];
      temp[2] = w[(i - 1) * 4 + 2];
      temp[3] = w[(i - 1) * 4 + 3];
      if (i % nk == 0) {
        final t0 = temp[0];
        temp[0] = _aesSbox[temp[1]] ^ _aesRcon[i ~/ nk];
        temp[1] = _aesSbox[temp[2]];
        temp[2] = _aesSbox[temp[3]];
        temp[3] = _aesSbox[t0];
      } else if (nk > 6 && i % nk == 4) {
        for (var j = 0; j < 4; j++) {
          temp[j] = _aesSbox[temp[j]];
        }
      }
      for (var j = 0; j < 4; j++) {
        w[i * 4 + j] = w[(i - nk) * 4 + j] ^ temp[j];
      }
    }
    return (roundKeys: w, rounds: nr);
  }

  static void _aesEncryptBlock(Uint8List block, Uint8List rk, int nr) {
    for (var i = 0; i < 16; i++) {
      block[i] ^= rk[i];
    }
    for (var round = 1; round <= nr; round++) {
      for (var i = 0; i < 16; i++) {
        block[i] = _aesSbox[block[i]];
      }
      // ShiftRows
      var t = block[1];
      block[1] = block[5];
      block[5] = block[9];
      block[9] = block[13];
      block[13] = t;

      t = block[2];
      block[2] = block[10];
      block[10] = t;
      t = block[6];
      block[6] = block[14];
      block[14] = t;

      t = block[15];
      block[15] = block[11];
      block[11] = block[7];
      block[7] = block[3];
      block[3] = t;

      if (round < nr) {
        for (var c = 0; c < 4; c++) {
          final i = c * 4;
          final s0 = block[i], s1 = block[i + 1], s2 = block[i + 2], s3 = block[i + 3];
          final x0 = _xtime(s0 ^ s1);
          final x1 = _xtime(s1 ^ s2);
          final x2 = _xtime(s2 ^ s3);
          final x3 = _xtime(s3 ^ s0);
          final all = s0 ^ s1 ^ s2 ^ s3;
          block[i] = s0 ^ x0 ^ all;
          block[i + 1] = s1 ^ x1 ^ all;
          block[i + 2] = s2 ^ x2 ^ all;
          block[i + 3] = s3 ^ x3 ^ all;
        }
      }
      final rkOff = round * 16;
      for (var i = 0; i < 16; i++) {
        block[i] ^= rk[rkOff + i];
      }
    }
  }

  static void _aesDecryptBlock(Uint8List block, Uint8List rk, int nr) {
    var rkOff = nr * 16;
    for (var i = 0; i < 16; i++) {
      block[i] ^= rk[rkOff + i];
    }
    for (var round = nr - 1; round >= 0; round--) {
      // InvShiftRows
      var t = block[13];
      block[13] = block[9];
      block[9] = block[5];
      block[5] = block[1];
      block[1] = t;

      t = block[2];
      block[2] = block[10];
      block[10] = t;
      t = block[6];
      block[6] = block[14];
      block[14] = t;

      t = block[3];
      block[3] = block[7];
      block[7] = block[11];
      block[11] = block[15];
      block[15] = t;

      for (var i = 0; i < 16; i++) {
        block[i] = _aesInvSbox[block[i]];
      }
      rkOff = round * 16;
      for (var i = 0; i < 16; i++) {
        block[i] ^= rk[rkOff + i];
      }
      if (round > 0) {
        for (var c = 0; c < 4; c++) {
          final i = c * 4;
          final s0 = block[i], s1 = block[i + 1], s2 = block[i + 2], s3 = block[i + 3];
          block[i] = _gfMul(s0, 0x0e) ^ _gfMul(s1, 0x0b) ^ _gfMul(s2, 0x0d) ^ _gfMul(s3, 0x09);
          block[i + 1] = _gfMul(s0, 0x09) ^ _gfMul(s1, 0x0e) ^ _gfMul(s2, 0x0b) ^ _gfMul(s3, 0x0d);
          block[i + 2] = _gfMul(s0, 0x0d) ^ _gfMul(s1, 0x09) ^ _gfMul(s2, 0x0e) ^ _gfMul(s3, 0x0b);
          block[i + 3] = _gfMul(s0, 0x0b) ^ _gfMul(s1, 0x0d) ^ _gfMul(s2, 0x09) ^ _gfMul(s3, 0x0e);
        }
      }
    }
  }

  static Uint8List aesCbcEncrypt(Uint8List plaintext, Uint8List key, Uint8List iv) {
    if (iv.length != 16) {
      throw ArgumentError('AES-CBC IV must be 16 bytes (got ${iv.length})');
    }
    final expanded = _aesExpandKey(key);
    final padLen = 16 - (plaintext.length % 16);
    final padded = Uint8List(plaintext.length + padLen)..setAll(0, plaintext);
    for (var i = plaintext.length; i < padded.length; i++) {
      padded[i] = padLen;
    }
    final out = Uint8List(padded.length);
    final prev = Uint8List.fromList(iv);
    final block = Uint8List(16);
    for (var off = 0; off < padded.length; off += 16) {
      for (var i = 0; i < 16; i++) {
        block[i] = padded[off + i] ^ prev[i];
      }
      _aesEncryptBlock(block, expanded.roundKeys, expanded.rounds);
      out.setRange(off, off + 16, block);
      prev.setAll(0, block);
    }
    return out;
  }

  static Uint8List aesCbcDecrypt(Uint8List ciphertext, Uint8List key, Uint8List iv) {
    if (iv.length != 16) {
      throw ArgumentError('AES-CBC IV must be 16 bytes (got ${iv.length})');
    }
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw ArgumentError('AES-CBC ciphertext length must be a positive multiple of 16');
    }
    final expanded = _aesExpandKey(key);
    final out = Uint8List(ciphertext.length);
    final prev = Uint8List.fromList(iv);
    final block = Uint8List(16);
    for (var off = 0; off < ciphertext.length; off += 16) {
      block.setRange(0, 16, ciphertext, off);
      _aesDecryptBlock(block, expanded.roundKeys, expanded.rounds);
      for (var i = 0; i < 16; i++) {
        out[off + i] = block[i] ^ prev[i];
      }
      prev.setRange(0, 16, ciphertext, off);
    }
    // Constant-time PKCS#7 padding validation
    final padLen = out.last;
    var bad = (padLen < 1 || padLen > 16) ? 1 : 0;
    final checkStart = out.length - 16;
    for (var i = 0; i < 16; i++) {
      final isPadByte = (16 - i) <= padLen;
      if (isPadByte && out[checkStart + i] != padLen) {
        bad |= 1;
      }
    }
    if (bad != 0) {
      throw StateError('AES-CBC padding verification failed');
    }
    return Uint8List.sublistView(out, 0, out.length - padLen);
  }

  static Uint8List _gcmMulBlock(Uint8List x, Uint8List y) {
    final z = Uint8List(16);
    final v = Uint8List.fromList(y);
    for (var i = 0; i < 128; i++) {
      final xBit = (x[i >> 3] >> (7 - (i & 7))) & 1;
      if (xBit != 0) {
        for (var j = 0; j < 16; j++) {
          z[j] ^= v[j];
        }
      }
      final lsb = v[15] & 1;
      for (var j = 15; j > 0; j--) {
        v[j] = ((v[j] >> 1) | ((v[j - 1] & 1) << 7)) & 0xFF;
      }
      v[0] = (v[0] >> 1) & 0xFF;
      if (lsb != 0) {
        v[0] ^= 0xE1;
      }
    }
    return z;
  }

  static Uint8List _ghash(Uint8List h, Uint8List aad, Uint8List ciphertext) {
    final y = Uint8List(16);
    void feed(Uint8List data) {
      for (var off = 0; off < data.length; off += 16) {
        final take = math.min(16, data.length - off);
        for (var i = 0; i < take; i++) {
          y[i] ^= data[off + i];
        }
        final next = _gcmMulBlock(y, h);
        y.setAll(0, next);
      }
    }

    feed(aad);
    feed(ciphertext);
    final lenBlock = Uint8List(16);
    final lb = ByteData.sublistView(lenBlock);
    final aadBits = aad.length * 8;
    final ctBits = ciphertext.length * 8;
    lb.setUint32(0, (aadBits ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    lb.setUint32(4, aadBits & 0xFFFFFFFF, Endian.big);
    lb.setUint32(8, (ctBits ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    lb.setUint32(12, ctBits & 0xFFFFFFFF, Endian.big);
    for (var i = 0; i < 16; i++) {
      y[i] ^= lenBlock[i];
    }
    return _gcmMulBlock(y, h);
  }

  static void _inc32(Uint8List counter) {
    final bd = ByteData.sublistView(counter);
    final next = (bd.getUint32(12, Endian.big) + 1) & 0xFFFFFFFF;
    bd.setUint32(12, next, Endian.big);
  }

  static Uint8List _gcmBuildJ0(Uint8List h, Uint8List iv) {
    if (iv.length == 12) {
      final j0 = Uint8List(16)..setAll(0, iv);
      j0[15] = 1;
      return j0;
    }
    return _ghash(h, Uint8List(0), iv);
  }

  static Uint8List _gctr(Uint8List rk, int nr, Uint8List icb, Uint8List input) {
    if (input.isEmpty) return Uint8List(0);
    final out = Uint8List(input.length);
    final cb = Uint8List.fromList(icb);
    final ks = Uint8List(16);
    for (var off = 0; off < input.length; off += 16) {
      ks.setAll(0, cb);
      _aesEncryptBlock(ks, rk, nr);
      final take = math.min(16, input.length - off);
      for (var i = 0; i < take; i++) {
        out[off + i] = input[off + i] ^ ks[i];
      }
      _inc32(cb);
    }
    return out;
  }

  static Uint8List aesGcmEncrypt(
    Uint8List plaintext,
    Uint8List key,
    Uint8List iv, {
    Uint8List? aad,
    int tagLength = 16,
  }) {
    if (iv.isEmpty) throw ArgumentError('AES-GCM IV must not be empty');
    if (tagLength < 12 || tagLength > 16) {
      throw ArgumentError('AES-GCM tagLength must be between 12 and 16 bytes');
    }
    final expanded = _aesExpandKey(key);
    final h = Uint8List(16);
    _aesEncryptBlock(h, expanded.roundKeys, expanded.rounds);
    final j0 = _gcmBuildJ0(h, iv);
    final icb = Uint8List.fromList(j0);
    _inc32(icb);
    final ct = _gctr(expanded.roundKeys, expanded.rounds, icb, plaintext);
    final s = _ghash(h, aad ?? Uint8List(0), ct);
    final fullTag = _gctr(expanded.roundKeys, expanded.rounds, j0, s);
    final out = Uint8List(ct.length + tagLength)
      ..setAll(0, ct)
      ..setRange(ct.length, ct.length + tagLength, fullTag);
    return out;
  }

  static Uint8List aesGcmDecrypt(
    Uint8List ciphertextAndTag,
    Uint8List key,
    Uint8List iv, {
    Uint8List? aad,
    int tagLength = 16,
  }) {
    if (iv.isEmpty) throw ArgumentError('AES-GCM IV must not be empty');
    if (tagLength < 12 || tagLength > 16) {
      throw ArgumentError('AES-GCM tagLength must be between 12 and 16 bytes');
    }
    if (ciphertextAndTag.length < tagLength) {
      throw StateError('AES-GCM ciphertext too short');
    }
    final expanded = _aesExpandKey(key);
    final h = Uint8List(16);
    _aesEncryptBlock(h, expanded.roundKeys, expanded.rounds);
    final j0 = _gcmBuildJ0(h, iv);
    final ctLen = ciphertextAndTag.length - tagLength;
    final ct = Uint8List.sublistView(ciphertextAndTag, 0, ctLen);
    final providedTag = Uint8List.sublistView(ciphertextAndTag, ctLen);
    final s = _ghash(h, aad ?? Uint8List(0), ct);
    final expectedTag = Uint8List.sublistView(
      _gctr(expanded.roundKeys, expanded.rounds, j0, s),
      0,
      tagLength,
    );
    if (!constantTimeEquals(providedTag, expectedTag)) {
      throw StateError('AES-GCM authentication failed');
    }
    final icb = Uint8List.fromList(j0);
    _inc32(icb);
    return _gctr(expanded.roundKeys, expanded.rounds, icb, ct);
  }
}

// =============================================================================
// Lightweight Pure-Dart Relational SQL Engine (Database / SQLite)
// =============================================================================

class _SqlColumnDef {
  _SqlColumnDef({
    required this.name,
    this.type = 'TEXT',
    this.primaryKey = false,
    this.autoIncrement = false,
    this.notNull = false,
    this.defaultValue,
  });

  factory _SqlColumnDef.fromJson(Map<String, dynamic> m) => _SqlColumnDef(
        name: m['name']?.toString() ?? '',
        type: m['type']?.toString() ?? 'TEXT',
        primaryKey: m['primaryKey'] == true,
        autoIncrement: m['autoIncrement'] == true,
        notNull: m['notNull'] == true,
        defaultValue: m['defaultValue'],
      );

  final String name;
  final String type;
  final bool primaryKey;
  final bool autoIncrement;
  final bool notNull;
  final Object? defaultValue;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'type': type,
        'primaryKey': primaryKey,
        'autoIncrement': autoIncrement,
        'notNull': notNull,
        'defaultValue': defaultValue,
      };
}

class _SqlTable {
  _SqlTable({
    required this.name,
    required this.columns,
    required this.rows,
    this.nextRowId = 1,
  });

  factory _SqlTable.fromJson(Map<String, dynamic> m) => _SqlTable(
        name: m['name']?.toString() ?? '',
        columns: < _SqlColumnDef>[
          if (m['columns'] is List)
            for (final c in m['columns'] as List)
              if (c is Map) _SqlColumnDef.fromJson(Map<String, dynamic>.from(c)),
        ],
        rows: <Map<String, dynamic>>[
          if (m['rows'] is List)
            for (final r in m['rows'] as List)
              if (r is Map) Map<String, dynamic>.from(r),
        ],
        nextRowId: _toSafeInt(m['nextRowId'], fallback: 1, min: 1),
      );

  final String name;
  final List<_SqlColumnDef> columns;
  final List<Map<String, dynamic>> rows;
  int nextRowId;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'columns': [for (final c in columns) c.toJson()],
        'rows': [for (final r in rows) _cloneJsonSafe(r)],
        'nextRowId': nextRowId,
      };
}

class _MiniAppSqlEngine {
  static const int maxSqlLength = 256 * 1024;
  static const int maxStatementsPerBatch = 200;
  static const int maxTablesPerDb = 64;
  static const int maxRowsPerTable = 50000;
  static const int maxInsertTuples = 2000;

  _MiniAppSqlEngine({
    required this.name,
    required this.loadPersisted,
    required this.savePersisted,
  }) {
    final loaded = loadPersisted();
    if (loaded != null) {
      restoreSnapshot(loaded);
    }
  }

  final String name;
  final Map<String, dynamic>? Function() loadPersisted;
  final void Function(Map<String, dynamic> snapshot) savePersisted;

  final Map<String, _SqlTable> _tables = <String, _SqlTable>{};
  Map<String, dynamic>? _manualTxSnapshot;
  Future<void> _txQueue = Future<void>.value();
  bool _inAsyncTx = false;
  final Object _txZoneKey = Object();

  bool get _inTransaction => _manualTxSnapshot != null || _inAsyncTx;

  void abortActiveManualTransaction() {
    final snap = _manualTxSnapshot;
    _manualTxSnapshot = null;
    if (snap != null) {
      restoreSnapshot(snap);
    }
  }

  Future<T> runTransaction<T>(Future<T> Function() action) {
    if (identical(Zone.current[_txZoneKey], this)) {
      return Future<T>.error(
        StateError('Nested transaction() on the same database is not supported'),
      );
    }
    final prev = _txQueue;
    final completer = Completer<void>();
    _txQueue = completer.future;

    Future<T> run() async {
      try {
        await prev;
      } catch (_) {}
      try {
        if (_manualTxSnapshot != null) {
          throw StateError(
            'Cannot start transaction() while a manual BEGIN transaction is active',
          );
        }
        final snapshot = createSnapshot();
        _inAsyncTx = true;
        try {
          final result = await runZoned(
            action,
            zoneValues: <Object?, Object?>{_txZoneKey: this},
          );
          _manualTxSnapshot = null;
          persist();
          return result;
        } catch (_) {
          _manualTxSnapshot = null;
          restoreSnapshot(snapshot);
          rethrow;
        } finally {
          _inAsyncTx = false;
        }
      } finally {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
    }

    return run();
  }

  List<String> get tableNames => _tables.keys.toList(growable: false);

  static bool looksLikeSql(String s) {
    final upper = s.trimLeft().toUpperCase();
    return upper.startsWith('SELECT ') ||
        upper.startsWith('INSERT ') ||
        upper.startsWith('UPDATE ') ||
        upper.startsWith('DELETE ') ||
        upper.startsWith('CREATE ') ||
        upper.startsWith('DROP ') ||
        upper.startsWith('ALTER ') ||
        upper.startsWith('BEGIN') ||
        upper.startsWith('COMMIT') ||
        upper.startsWith('ROLLBACK') ||
        upper.startsWith('PRAGMA ');
  }

  Map<String, dynamic> createSnapshot() => <String, dynamic>{
        'tables': <String, dynamic>{
          for (final e in _tables.entries) e.key: e.value.toJson(),
        },
      };

  void restoreSnapshot(Map<String, dynamic> snapshot) {
    _tables.clear();
    final rawTables = snapshot['tables'];
    if (rawTables is Map) {
      for (final e in rawTables.entries) {
        if (e.value is Map) {
          final table = _SqlTable.fromJson(Map<String, dynamic>.from(e.value as Map));
          _tables[table.name.toLowerCase()] = table;
        }
      }
    }
  }

  void persist() {
    savePersisted(createSnapshot());
  }

  bool dropTableIfExists(String tableName) {
    final removed = _tables.remove(tableName.trim().toLowerCase()) != null;
    if (removed) persist();
    return removed;
  }

  Object? execute(String rawSql, [List<Object?> params = const <Object?>[]]) {
    if (rawSql.length > maxSqlLength) {
      throw RangeError(
        'SQL statement length (${rawSql.length}) exceeds maximum allowed ($maxSqlLength chars)',
      );
    }
    final statements = _splitStatements(rawSql);
    if (statements.isEmpty) return <String, Object?>{'changes': 0};
    if (statements.length == 1) {
      return _executeSingle(statements.first, params);
    }
    final startedManualTxInBatch = _manualTxSnapshot == null;
    Object? last;
    var paramCursor = 0;
    try {
      for (final stmt in statements) {
        final count = _countPlaceholders(stmt);
        final slice = params.length >= paramCursor + count
            ? params.sublist(paramCursor, paramCursor + count)
            : const <Object?>[];
        paramCursor += count;
        last = _executeSingle(stmt, slice);
      }
      return last;
    } catch (_) {
      if (startedManualTxInBatch && _manualTxSnapshot != null) {
        abortActiveManualTransaction();
      }
      rethrow;
    }
  }

  List<Object?> query(String rawSql, [List<Object?> params = const <Object?>[]]) {
    if (rawSql.length > maxSqlLength) {
      throw RangeError(
        'SQL query length (${rawSql.length}) exceeds maximum allowed ($maxSqlLength chars)',
      );
    }
    final res = _executeSingle(rawSql.trim().replaceFirst(RegExp(r';+\s*$'), ''), params);
    if (res is List) return res;
    return const <Object?>[];
  }

  Object? _executeSingle(String stmt, List<Object?> params) {
    final clean = stmt.trim();
    if (clean.isEmpty) return <String, Object?>{'changes': 0};
    final upper = clean.toUpperCase();

    if (upper == 'BEGIN' || upper.startsWith('BEGIN ')) {
      if (_manualTxSnapshot != null || _inAsyncTx) {
        throw StateError('Transaction already active: nested BEGIN is not allowed');
      }
      _manualTxSnapshot = createSnapshot();
      return <String, Object?>{'ok': true};
    }
    if (upper == 'COMMIT' || upper.startsWith('COMMIT ')) {
      _manualTxSnapshot = null;
      if (!_inAsyncTx) persist();
      return <String, Object?>{'ok': true};
    }
    if (upper == 'ROLLBACK' || upper.startsWith('ROLLBACK ')) {
      abortActiveManualTransaction();
      return <String, Object?>{'ok': true};
    }

    Object? dispatchStatement() {
      if (upper.startsWith('CREATE TABLE')) {
        return _execCreateTable(clean);
      }
      if (upper.startsWith('DROP TABLE')) {
        return _execDropTable(clean);
      }
      if (upper.startsWith('ALTER TABLE')) {
        return _execAlterTable(clean);
      }
      if (upper.startsWith('INSERT ')) {
        return _execInsert(clean, params);
      }
      if (upper.startsWith('SELECT ')) {
        return _execSelect(clean, params);
      }
      if (upper.startsWith('UPDATE ')) {
        return _execUpdate(clean, params);
      }
      if (upper.startsWith('DELETE ')) {
        return _execDelete(clean, params);
      }
      throw FormatException('Unsupported SQL statement: $clean');
    }

    if (_manualTxSnapshot != null) {
      try {
        return dispatchStatement();
      } catch (_) {
        abortActiveManualTransaction();
        rethrow;
      }
    }
    return dispatchStatement();
  }

  Map<String, Object?> _execCreateTable(String sql) {
    final m = RegExp(
      r'^CREATE\s+TABLE\s+(IF\s+NOT\s+EXISTS\s+)?([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)\s*\(([\s\S]+)\)$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid CREATE TABLE syntax: $sql');
    final ifNotExists = m.group(1) != null;
    final rawName = _unquoteIdent(m.group(2)!);
    final key = rawName.toLowerCase();
    if (_tables.containsKey(key)) {
      if (ifNotExists) return <String, Object?>{'ok': true, 'created': false};
      throw StateError('Table already exists: $rawName');
    }
    if (_tables.length >= maxTablesPerDb) {
      throw StateError('Database table count exceeds maximum allowed ($maxTablesPerDb)');
    }
    final colParts = _splitTopLevelComma(m.group(3)!);
    final cols = <_SqlColumnDef>[];
    for (final part in colParts) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final up = trimmed.toUpperCase();
      if (up.startsWith('PRIMARY KEY') || up.startsWith('FOREIGN KEY') || up.startsWith('UNIQUE') || up.startsWith('CHECK') || up.startsWith('CONSTRAINT')) {
        continue;
      }
      final tokens = trimmed.split(RegExp(r'\s+'));
      final colName = _unquoteIdent(tokens.first);
      final colType = tokens.length > 1 ? tokens[1].toUpperCase() : 'TEXT';
      final isPk = up.contains('PRIMARY KEY');
      final isAuto = up.contains('AUTOINCREMENT') || (isPk && colType.startsWith('INT'));
      final isNotNull = up.contains('NOT NULL');
      Object? defVal;
      final defMatch = RegExp(r'\bDEFAULT\s+(.+?)(?:\s+(?:NOT\s+NULL|PRIMARY|UNIQUE|CHECK)|$)', caseSensitive: false)
          .firstMatch(trimmed);
      if (defMatch != null) {
        defVal = _parseLiteral(defMatch.group(1)!.trim());
      }
      cols.add(_SqlColumnDef(
        name: colName,
        type: colType,
        primaryKey: isPk,
        autoIncrement: isAuto,
        notNull: isNotNull,
        defaultValue: defVal,
      ));
    }
    _tables[key] = _SqlTable(name: rawName, columns: cols, rows: <Map<String, dynamic>>[]);
    if (!_inTransaction) persist();
    return <String, Object?>{'ok': true, 'created': true, 'table': rawName};
  }

  Map<String, Object?> _execDropTable(String sql) {
    final m = RegExp(
      r'^DROP\s+TABLE\s+(IF\s+EXISTS\s+)?([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid DROP TABLE syntax: $sql');
    final ifExists = m.group(1) != null;
    final rawName = _unquoteIdent(m.group(2)!);
    final existed = _tables.remove(rawName.toLowerCase()) != null;
    if (!existed && !ifExists) throw StateError('No such table: $rawName');
    if (existed && !_inTransaction) persist();
    return <String, Object?>{'ok': true, 'dropped': existed};
  }

  Map<String, Object?> _execAlterTable(String sql) {
    final m = RegExp(
      r'^ALTER\s+TABLE\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)\s+ADD\s+(?:COLUMN\s+)?(.+)$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid ALTER TABLE syntax: $sql');
    final table = _requireTable(_unquoteIdent(m.group(1)!));
    final colDef = m.group(2)!.trim();
    final tokens = colDef.split(RegExp(r'\s+'));
    final colName = _unquoteIdent(tokens.first);
    final colType = tokens.length > 1 ? tokens[1].toUpperCase() : 'TEXT';
    table.columns.add(_SqlColumnDef(name: colName, type: colType));
    for (final row in table.rows) {
      row.putIfAbsent(colName, () => null);
    }
    if (!_inTransaction) persist();
    return <String, Object?>{'ok': true};
  }

  Map<String, Object?> _execInsert(String sql, List<Object?> params) {
    final m = RegExp(
      r'^INSERT\s+(?:OR\s+(REPLACE|IGNORE)\s+)?INTO\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)\s*(?:\(([^)]*)\))?\s*VALUES\s*([\s\S]+)$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid INSERT syntax: $sql');
    final conflictMode = m.group(1)?.toUpperCase();
    final table = _requireTable(_unquoteIdent(m.group(2)!));
    final explicitCols = m.group(3) != null
        ? _splitTopLevelComma(m.group(3)!).map((s) => _unquoteIdent(s.trim())).where((s) => s.isNotEmpty).toList()
        : table.columns.map((c) => c.name).toList();
    final valueGroups = _extractValueTuples(m.group(4)!);
    if (valueGroups.length > maxInsertTuples) {
      throw RangeError(
        'INSERT value tuple count (${valueGroups.length}) exceeds maximum allowed ($maxInsertTuples)',
      );
    }
    if (conflictMode != 'REPLACE' &&
        conflictMode != 'IGNORE' &&
        table.rows.length + valueGroups.length > maxRowsPerTable) {
      throw StateError(
        'Table "${table.name}" row count would exceed maximum allowed ($maxRowsPerTable)',
      );
    }
    final pkCol = table.columns.where((c) => c.primaryKey).firstOrNull;
    var paramIdx = 0;
    var changes = 0;
    Object? lastId;

    for (final tuple in valueGroups) {
      final rawVals = _splitTopLevelComma(tuple);
      final row = <String, dynamic>{};
      for (final col in table.columns) {
        row[col.name] = col.defaultValue;
      }
      for (var i = 0; i < explicitCols.length && i < rawVals.length; i++) {
        final token = rawVals[i].trim();
        Object? val;
        if (token == '?') {
          val = paramIdx < params.length ? params[paramIdx++] : null;
        } else {
          val = _parseLiteral(token);
        }
        row[explicitCols[i]] = _cloneJsonSafe(val);
      }
      if (pkCol != null && (row[pkCol.name] == null) && pkCol.autoIncrement) {
        row[pkCol.name] = table.nextRowId++;
      } else if (pkCol != null && row[pkCol.name] is int) {
        final v = row[pkCol.name] as int;
        if (v >= table.nextRowId) table.nextRowId = v + 1;
      }
      if (pkCol != null && row[pkCol.name] != null) {
        final existingIdx = table.rows.indexWhere((r) => r[pkCol.name] == row[pkCol.name]);
        if (existingIdx >= 0) {
          if (conflictMode == 'IGNORE') continue;
          if (conflictMode == 'REPLACE') {
            table.rows[existingIdx] = row;
            changes++;
            lastId = row[pkCol.name];
            continue;
          }
          throw StateError('UNIQUE constraint failed: ${table.name}.${pkCol.name}');
        }
      }
      if (table.rows.length >= maxRowsPerTable) {
        throw StateError(
          'Table "${table.name}" row count exceeds maximum allowed ($maxRowsPerTable)',
        );
      }
      table.rows.add(row);
      changes++;
      lastId = pkCol != null ? row[pkCol.name] : table.rows.length;
    }
    if (changes > 0 && !_inTransaction) persist();
    return <String, Object?>{'changes': changes, 'lastInsertRowId': lastId};
  }

  List<Object?> _execSelect(String sql, List<Object?> params) {
    final m = RegExp(
      r'^SELECT\s+(DISTINCT\s+)?([\s\S]+?)\s+FROM\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)(?:\s+WHERE\s+([\s\S]+?))?(?:\s+ORDER\s+BY\s+([\s\S]+?))?(?:\s+LIMIT\s+([0-9?]+)(?:\s+OFFSET\s+([0-9?]+))?)?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid SELECT syntax: $sql');
    final distinct = m.group(1) != null;
    final selectList = m.group(2)!.trim();
    final table = _requireTable(_unquoteIdent(m.group(3)!));
    final whereClause = m.group(4)?.trim();
    final orderByClause = m.group(5)?.trim();
    final limitToken = m.group(6)?.trim();
    final offsetToken = m.group(7)?.trim();

    final paramCursor = _SqlParamCursor(params);
    List<Map<String, dynamic>> filtered;
    if (whereClause != null && whereClause.isNotEmpty) {
      final whereParams = _sliceWhereParams(whereClause, paramCursor);
      filtered = <Map<String, dynamic>>[
        for (final row in table.rows)
          if (_evalWhere(whereClause, row, whereParams)) row,
      ];
    } else {
      filtered = List<Map<String, dynamic>>.from(table.rows);
    }

    if (orderByClause != null && orderByClause.isNotEmpty) {
      final specs = _splitTopLevelComma(orderByClause).map((part) {
        final tokens = part.trim().split(RegExp(r'\s+'));
        final col = _unquoteIdent(tokens.first);
        final desc = tokens.length > 1 && tokens[1].toUpperCase() == 'DESC';
        return (col: col, desc: desc);
      }).toList(growable: false);
      filtered.sort((a, b) {
        for (final spec in specs) {
          final cmp = _compareSqlValues(a[spec.col], b[spec.col]);
          if (cmp != 0) return spec.desc ? -cmp : cmp;
        }
        return 0;
      });
    }

    int? limitVal;
    if (limitToken != null) {
      limitVal = limitToken == '?' ? _tryToSafeInt(paramCursor.next()) : int.tryParse(limitToken);
    }
    int offsetVal = 0;
    if (offsetToken != null) {
      offsetVal = (offsetToken == '?' ? _tryToSafeInt(paramCursor.next()) : int.tryParse(offsetToken)) ?? 0;
    }

    // Check for aggregate functions (COUNT, SUM, AVG, MIN, MAX)
    final projParts = _splitTopLevelComma(selectList).map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    final hasAggregate = projParts.any((p) => RegExp(r'^(COUNT|SUM|AVG|MIN|MAX)\s*\(', caseSensitive: false).hasMatch(p));
    if (hasAggregate) {
      final aggRow = <String, Object?>{};
      for (final part in projParts) {
        final am = RegExp(
          r'^(COUNT|SUM|AVG|MIN|MAX)\s*\(\s*([^)]+)\s*\)(?:\s+AS\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?))?$',
          caseSensitive: false,
        ).firstMatch(part);
        if (am != null) {
          final fn = am.group(1)!.toUpperCase();
          final arg = am.group(2)!.trim();
          final alias = am.group(3) != null ? _unquoteIdent(am.group(3)!) : part;
          if (fn == 'COUNT') {
            aggRow[alias] = arg == '*'
                ? filtered.length
                : filtered.where((r) => r[_unquoteIdent(arg)] != null).length;
          } else {
            final col = _unquoteIdent(arg);
            final nums = <num>[
              for (final r in filtered)
                if (r[col] is num) r[col] as num,
            ];
            if (fn == 'SUM') {
              num sum = 0;
              for (final n in nums) {
                sum += n;
              }
              aggRow[alias] = nums.isEmpty ? null : sum;
            } else if (fn == 'AVG') {
              num sum = 0;
              for (final n in nums) {
                sum += n;
              }
              aggRow[alias] = nums.isEmpty ? null : sum / nums.length;
            } else if (fn == 'MIN') {
              aggRow[alias] = nums.isEmpty ? null : nums.reduce((a, b) => a < b ? a : b);
            } else if (fn == 'MAX') {
              aggRow[alias] = nums.isEmpty ? null : nums.reduce((a, b) => a > b ? a : b);
            }
          }
        }
      }
      return <Object?>[aggRow];
    }

    var sliced = filtered;
    if (offsetVal > 0) {
      sliced = offsetVal >= sliced.length ? const <Map<String, dynamic>>[] : sliced.sublist(offsetVal);
    }
    if (limitVal != null && limitVal >= 0 && limitVal < sliced.length) {
      sliced = sliced.sublist(0, limitVal);
    }

    final out = <Object?>[];
    final seen = <String>{};
    for (final row in sliced) {
      Map<String, Object?> projected;
      if (projParts.length == 1 && projParts.first == '*') {
        projected = Map<String, Object?>.from(_cloneJsonSafe(row) as Map);
      } else {
        projected = <String, Object?>{};
        for (final part in projParts) {
          final asMatch = RegExp(r'^(.+?)\s+AS\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)$', caseSensitive: false)
              .firstMatch(part);
          final srcCol = _unquoteIdent((asMatch?.group(1) ?? part).trim());
          final outCol = _unquoteIdent((asMatch?.group(2) ?? srcCol).trim());
          projected[outCol] = _cloneJsonSafe(row[srcCol]);
        }
      }
      if (distinct) {
        final sig = jsonEncode(projected);
        if (!seen.add(sig)) continue;
      }
      out.add(projected);
    }
    return out;
  }

  Map<String, Object?> _execUpdate(String sql, List<Object?> params) {
    final m = RegExp(
      r'^UPDATE\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)\s+SET\s+([\s\S]+?)(?:\s+WHERE\s+([\s\S]+))?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid UPDATE syntax: $sql');
    final table = _requireTable(_unquoteIdent(m.group(1)!));
    final setClause = m.group(2)!.trim();
    final whereClause = m.group(3)?.trim();

    final paramCursor = _SqlParamCursor(params);
    final assignments = <({String col, Object? value})>[];
    for (final part in _splitTopLevelComma(setClause)) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final col = _unquoteIdent(part.substring(0, eq).trim());
      final rhs = part.substring(eq + 1).trim();
      final val = rhs == '?' ? paramCursor.next() : _parseLiteral(rhs);
      assignments.add((col: col, value: _cloneJsonSafe(val)));
    }
    final whereParams = (whereClause != null && whereClause.isNotEmpty)
        ? _sliceWhereParams(whereClause, paramCursor)
        : const <Object?>[];

    var changes = 0;
    for (final row in table.rows) {
      if (whereClause == null || whereClause.isEmpty || _evalWhere(whereClause, row, whereParams)) {
        for (final a in assignments) {
          row[a.col] = a.value;
        }
        changes++;
      }
    }
    if (changes > 0 && !_inTransaction) persist();
    return <String, Object?>{'changes': changes};
  }

  Map<String, Object?> _execDelete(String sql, List<Object?> params) {
    final m = RegExp(
      r'^DELETE\s+FROM\s+([`"\[]?[A-Za-z_][A-Za-z0-9_]*[`"\]]?)(?:\s+WHERE\s+([\s\S]+))?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (m == null) throw FormatException('Invalid DELETE syntax: $sql');
    final table = _requireTable(_unquoteIdent(m.group(1)!));
    final whereClause = m.group(2)?.trim();
    final before = table.rows.length;
    if (whereClause == null || whereClause.isEmpty) {
      table.rows.clear();
    } else {
      table.rows.removeWhere((row) => _evalWhere(whereClause, row, params));
    }
    final changes = before - table.rows.length;
    if (changes > 0 && !_inTransaction) persist();
    return <String, Object?>{'changes': changes};
  }

  _SqlTable _requireTable(String rawName) {
    final t = _tables[rawName.trim().toLowerCase()];
    if (t == null) throw StateError('No such table: $rawName');
    return t;
  }

  static String _unquoteIdent(String s) {
    final t = s.trim();
    if (t.length >= 2 &&
        ((t.startsWith('`') && t.endsWith('`')) ||
            (t.startsWith('"') && t.endsWith('"')) ||
            (t.startsWith('[') && t.endsWith(']')))) {
      return t.substring(1, t.length - 1);
    }
    return t;
  }

  static List<String> _splitStatements(String sql) {
    final out = <String>[];
    final buf = StringBuffer();
    var inSingle = false;
    var inDouble = false;
    for (var i = 0; i < sql.length; i++) {
      final ch = sql[i];
      if (ch == "'" && !inDouble) {
        inSingle = !inSingle;
        buf.write(ch);
      } else if (ch == '"' && !inSingle) {
        inDouble = !inDouble;
        buf.write(ch);
      } else if (ch == ';' && !inSingle && !inDouble) {
        final s = buf.toString().trim();
        if (s.isNotEmpty) {
          if (out.length >= maxStatementsPerBatch) {
            throw RangeError(
              'SQL batch statement count exceeds maximum allowed ($maxStatementsPerBatch)',
            );
          }
          out.add(s);
        }
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    final rem = buf.toString().trim();
    if (rem.isNotEmpty) {
      if (out.length >= maxStatementsPerBatch) {
        throw RangeError(
          'SQL batch statement count exceeds maximum allowed ($maxStatementsPerBatch)',
        );
      }
      out.add(rem);
    }
    return out;
  }

  static int _countPlaceholders(String sql) {
    var count = 0;
    var inSingle = false;
    var inDouble = false;
    for (var i = 0; i < sql.length; i++) {
      final ch = sql[i];
      if (ch == "'" && !inDouble) {
        inSingle = !inSingle;
      } else if (ch == '"' && !inSingle) {
        inDouble = !inDouble;
      } else if (ch == '?' && !inSingle && !inDouble) {
        count++;
      }
    }
    return count;
  }

  static List<Object?> _sliceWhereParams(String whereClause, _SqlParamCursor cursor) {
    final count = _countPlaceholders(whereClause);
    return <Object?>[for (var i = 0; i < count; i++) cursor.next()];
  }

  static List<String> _splitTopLevelComma(String s) {
    final out = <String>[];
    final buf = StringBuffer();
    var depth = 0;
    var inSingle = false;
    var inDouble = false;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == "'" && !inDouble) {
        inSingle = !inSingle;
        buf.write(ch);
      } else if (ch == '"' && !inSingle) {
        inDouble = !inDouble;
        buf.write(ch);
      } else if (!inSingle && !inDouble && ch == '(') {
        depth++;
        buf.write(ch);
      } else if (!inSingle && !inDouble && ch == ')') {
        if (depth > 0) depth--;
        buf.write(ch);
      } else if (!inSingle && !inDouble && depth == 0 && ch == ',') {
        out.add(buf.toString());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    if (buf.isNotEmpty) out.add(buf.toString());
    return out;
  }

  static List<String> _extractValueTuples(String valuesClause) {
    final out = <String>[];
    var i = 0;
    while (i < valuesClause.length) {
      while (i < valuesClause.length && valuesClause[i] != '(') {
        i++;
      }
      if (i >= valuesClause.length) break;
      i++; // skip '('
      final start = i;
      var depth = 1;
      var inSingle = false;
      var inDouble = false;
      while (i < valuesClause.length && depth > 0) {
        final ch = valuesClause[i];
        if (ch == "'" && !inDouble) {
          if (inSingle && i + 1 < valuesClause.length && valuesClause[i + 1] == "'") {
            i += 2;
            continue;
          }
          inSingle = !inSingle;
        } else if (ch == '"' && !inSingle) {
          inDouble = !inDouble;
        } else if (!inSingle && !inDouble) {
          if (ch == '(') depth++;
          if (ch == ')') depth--;
        }
        if (depth > 0) i++;
      }
      if (out.length >= maxInsertTuples) {
        throw RangeError(
          'INSERT value tuple count exceeds maximum allowed ($maxInsertTuples)',
        );
      }
      out.add(valuesClause.substring(start, i));
      i++; // skip ')'
    }
    return out;
  }

  static Object? _parseLiteral(String token) {
    final t = token.trim();
    if (t.isEmpty) return null;
    final up = t.toUpperCase();
    if (up == 'NULL') return null;
    if (up == 'TRUE') return true;
    if (up == 'FALSE') return false;
    if (t.length >= 2 && t.startsWith("'") && t.endsWith("'")) {
      return t.substring(1, t.length - 1).replaceAll("''", "'");
    }
    if (t.length >= 2 && t.startsWith('"') && t.endsWith('"')) {
      return t.substring(1, t.length - 1);
    }
    final iVal = int.tryParse(t);
    if (iVal != null) return iVal;
    final dVal = double.tryParse(t);
    if (dVal != null) return dVal;
    return t;
  }

  static int _compareSqlValues(Object? a, Object? b) {
    if (a == null && b == null) return 0;
    if (a == null) return -1;
    if (b == null) return 1;
    if (a is num && b is num) return a.compareTo(b);
    if (a is bool && b is bool) return (a ? 1 : 0).compareTo(b ? 1 : 0);
    return a.toString().compareTo(b.toString());
  }

  static bool _evalWhere(String expr, Map<String, dynamic> row, List<Object?> params) {
    final cursor = _SqlParamCursor(params);
    return _evalOr(expr.trim(), row, cursor);
  }

  static List<String> _splitTopLevelKeyword(String s, String keyword) {
    final out = <String>[];
    var start = 0;
    var depth = 0;
    var inSingle = false;
    var inDouble = false;
    final upper = s.toUpperCase();
    final kwLen = keyword.length;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == "'" && !inDouble) {
        inSingle = !inSingle;
      } else if (ch == '"' && !inSingle) {
        inDouble = !inDouble;
      } else if (!inSingle && !inDouble) {
        if (ch == '(') depth++;
        if (ch == ')' && depth > 0) depth--;
        if (depth == 0 && i + kwLen <= s.length && upper.startsWith(keyword, i)) {
          final prevOk = i == 0 || RegExp(r'[\s)]').hasMatch(s[i - 1]);
          final nextOk = i + kwLen == s.length || RegExp(r'[\s(]').hasMatch(s[i + kwLen]);
          if (prevOk && nextOk) {
            out.add(s.substring(start, i).trim());
            start = i + kwLen;
            i += kwLen - 1;
          }
        }
      }
    }
    if (out.isEmpty) return <String>[s];
    out.add(s.substring(start).trim());
    return out;
  }

  static bool _evalOr(String expr, Map<String, dynamic> row, _SqlParamCursor cursor) {
    final parts = _splitTopLevelKeyword(expr, 'OR');
    if (parts.length > 1) {
      var result = false;
      for (final p in parts) {
        // Always consume placeholders deterministically
        final r = _evalAnd(p, row, cursor);
        result = result || r;
      }
      return result;
    }
    return _evalAnd(expr, row, cursor);
  }

  static bool _evalAnd(String expr, Map<String, dynamic> row, _SqlParamCursor cursor) {
    // Handle BETWEEN ... AND ... without splitting its internal AND
    final upper = expr.toUpperCase();
    if (!upper.contains(' BETWEEN ')) {
      final parts = _splitTopLevelKeyword(expr, 'AND');
      if (parts.length > 1) {
        var result = true;
        for (final p in parts) {
          final r = _evalNot(p, row, cursor);
          result = result && r;
        }
        return result;
      }
    }
    return _evalNot(expr, row, cursor);
  }

  static bool _evalNot(String expr, Map<String, dynamic> row, _SqlParamCursor cursor) {
    final trimmed = expr.trim();
    if (trimmed.startsWith('(') && trimmed.endsWith(')') && _isSingleParenGroup(trimmed)) {
      return _evalOr(trimmed.substring(1, trimmed.length - 1).trim(), row, cursor);
    }
    if (RegExp(r'^NOT\s+', caseSensitive: false).hasMatch(trimmed)) {
      return !_evalNot(trimmed.replaceFirst(RegExp(r'^NOT\s+', caseSensitive: false), ''), row, cursor);
    }
    return _evalPredicate(trimmed, row, cursor);
  }

  static bool _isSingleParenGroup(String s) {
    var depth = 0;
    var inSingle = false;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == "'") inSingle = !inSingle;
      if (inSingle) continue;
      if (ch == '(') depth++;
      if (ch == ')') depth--;
      if (depth == 0 && i < s.length - 1) return false;
    }
    return depth == 0;
  }

  static Object? _resolveOperand(String token, Map<String, dynamic> row, _SqlParamCursor cursor) {
    final t = token.trim();
    if (t == '?') return cursor.next();
    if ((t.startsWith("'") && t.endsWith("'")) ||
        t.toUpperCase() == 'NULL' ||
        t.toUpperCase() == 'TRUE' ||
        t.toUpperCase() == 'FALSE' ||
        num.tryParse(t) != null) {
      return _parseLiteral(t);
    }
    final ident = _unquoteIdent(t);
    if (row.containsKey(ident)) return row[ident];
    final lower = ident.toLowerCase();
    for (final e in row.entries) {
      if (e.key.toLowerCase() == lower) return e.value;
    }
    return null;
  }

  static bool _evalPredicate(String pred, Map<String, dynamic> row, _SqlParamCursor cursor) {
    // IS NOT NULL / IS NULL
    final isNullMatch = RegExp(r'^(.+?)\s+IS\s+(NOT\s+)?NULL$', caseSensitive: false).firstMatch(pred);
    if (isNullMatch != null) {
      final val = _resolveOperand(isNullMatch.group(1)!, row, cursor);
      final negated = isNullMatch.group(2) != null;
      return negated ? val != null : val == null;
    }
    // BETWEEN
    final betweenMatch = RegExp(r'^(.+?)\s+BETWEEN\s+(.+?)\s+AND\s+(.+)$', caseSensitive: false).firstMatch(pred);
    if (betweenMatch != null) {
      final lhs = _resolveOperand(betweenMatch.group(1)!, row, cursor);
      final low = _resolveOperand(betweenMatch.group(2)!, row, cursor);
      final high = _resolveOperand(betweenMatch.group(3)!, row, cursor);
      return _compareSqlValues(lhs, low) >= 0 && _compareSqlValues(lhs, high) <= 0;
    }
    // IN / NOT IN
    final inMatch = RegExp(r'^(.+?)\s+(NOT\s+)?IN\s*\(([\s\S]+)\)$', caseSensitive: false).firstMatch(pred);
    if (inMatch != null) {
      final lhs = _resolveOperand(inMatch.group(1)!, row, cursor);
      final negated = inMatch.group(2) != null;
      final items = _splitTopLevelComma(inMatch.group(3)!)
          .map((t) => _resolveOperand(t, row, cursor))
          .toList(growable: false);
      final found = items.any((v) => _sqlEquals(lhs, v));
      return negated ? !found : found;
    }
    // LIKE / NOT LIKE
    final likeMatch = RegExp(r'^(.+?)\s+(NOT\s+)?LIKE\s+(.+)$', caseSensitive: false).firstMatch(pred);
    if (likeMatch != null) {
      final lhs = _resolveOperand(likeMatch.group(1)!, row, cursor)?.toString() ?? '';
      final negated = likeMatch.group(2) != null;
      final pattern = _resolveOperand(likeMatch.group(3)!, row, cursor)?.toString() ?? '';
      final matched = _sqlLikeMatch(lhs, pattern);
      return negated ? !matched : matched;
    }
    // Binary comparison operators
    final cmpMatch = RegExp(r'^(.+?)\s*(<=|>=|<>|!=|==|=|<|>)\s*(.+)$').firstMatch(pred);
    if (cmpMatch != null) {
      final lhs = _resolveOperand(cmpMatch.group(1)!, row, cursor);
      final op = cmpMatch.group(2)!;
      final rhs = _resolveOperand(cmpMatch.group(3)!, row, cursor);
      if (lhs == null || rhs == null) {
        if (op == '!=' || op == '<>') return lhs != rhs;
        return false;
      }
      return switch (op) {
        '=' || '==' => _sqlEquals(lhs, rhs),
        '!=' || '<>' => !_sqlEquals(lhs, rhs),
        '<' => _compareSqlValues(lhs, rhs) < 0,
        '<=' => _compareSqlValues(lhs, rhs) <= 0,
        '>' => _compareSqlValues(lhs, rhs) > 0,
        '>=' => _compareSqlValues(lhs, rhs) >= 0,
        _ => false,
      };
    }
    final val = _resolveOperand(pred, row, cursor);
    return val == true || (val is num && val != 0);
  }

  static bool _sqlLikeMatch(String text, String pattern) {
    final t = text.toLowerCase().runes.toList(growable: false);
    final p = pattern.toLowerCase().runes.toList(growable: false);
    const percent = 0x25; // '%'
    const underscore = 0x5F; // '_'
    var ti = 0;
    var pi = 0;
    var starPi = -1;
    var starTi = 0;

    while (ti < t.length) {
      if (pi < p.length && (p[pi] == underscore || p[pi] == t[ti])) {
        ti++;
        pi++;
      } else if (pi < p.length && p[pi] == percent) {
        starPi = pi;
        starTi = ti;
        pi++;
      } else if (starPi != -1) {
        pi = starPi + 1;
        starTi++;
        ti = starTi;
      } else {
        return false;
      }
    }

    while (pi < p.length && p[pi] == percent) {
      pi++;
    }
    return pi == p.length;
  }

  static bool _sqlEquals(Object? a, Object? b) {
    if (a == b) return true;
    if (a is num && b is num) return a == b;
    if (a == null || b == null) return false;
    return a.toString() == b.toString();
  }
}

class _SqlParamCursor {
  _SqlParamCursor(this.params);
  final List<Object?> params;
  int _index = 0;

  Object? next() => _index < params.length ? params[_index++] : null;
}

// =============================================================================
// Lightweight Pure-Dart XML & HTML Parser (XMLParser / DOMParser)
// =============================================================================

class _MiniAppDomNode {
  _MiniAppDomNode({
    required this.nodeType,
    required this.tagName,
    this.text = '',
    Map<String, String>? attributes,
    this.isXml = false,
  }) : attributes = attributes ?? <String, String>{};

  final int nodeType; // 1 = element, 3 = text, 9 = document
  final String tagName;
  final String text;
  final Map<String, String> attributes;
  final bool isXml;
  final List<_MiniAppDomNode> childNodes = <_MiniAppDomNode>[];
  _MiniAppDomNode? parent;

  List<_MiniAppDomNode> get children =>
      childNodes.where((n) => n.nodeType == 1).toList(growable: false);

  String get localName {
    final colon = tagName.indexOf(':');
    return colon >= 0 ? tagName.substring(colon + 1) : tagName;
  }

  String get id => attributes['id'] ?? '';
  String get className => attributes['class'] ?? '';
  List<String> get classList =>
      className.trim().isEmpty ? const <String>[] : className.trim().split(RegExp(r'\s+'));

  String get textContent {
    if (nodeType == 3) return text;
    final sb = StringBuffer();
    final stack = <_MiniAppDomNode>[...childNodes.reversed];
    while (stack.isNotEmpty) {
      final curr = stack.removeLast();
      if (curr.nodeType == 3) {
        sb.write(curr.text);
      } else {
        for (var i = curr.childNodes.length - 1; i >= 0; i--) {
          stack.add(curr.childNodes[i]);
        }
      }
    }
    return sb.toString();
  }

  String get innerHTML {
    return _innerHtmlWithDepth(0, _MiniAppXmlDomParser.maxDepth);
  }

  String _innerHtmlWithDepth(int depth, int maxDepth) {
    if (nodeType == 3) return text;
    if (depth > maxDepth) return '';
    final sb = StringBuffer();
    for (final c in childNodes) {
      sb.write(c._outerHtmlWithDepth(depth + 1, maxDepth));
    }
    return sb.toString();
  }

  String get outerHTML {
    return _outerHtmlWithDepth(0, _MiniAppXmlDomParser.maxDepth);
  }

  String _outerHtmlWithDepth(int depth, int maxDepth) {
    if (nodeType == 3) return text;
    if (nodeType == 9) return _innerHtmlWithDepth(depth, maxDepth);
    if (depth > maxDepth) return '';
    final sb = StringBuffer('<$tagName');
    attributes.forEach((k, v) {
      sb.write(' $k="${v.replaceAll('"', '&quot;')}"');
    });
    if (childNodes.isEmpty && isXml) {
      sb.write('/>');
      return sb.toString();
    }
    sb.write('>');
    sb.write(_innerHtmlWithDepth(depth, maxDepth));
    sb.write('</$tagName>');
    return sb.toString();
  }

  void appendChild(_MiniAppDomNode child) {
    child.parent = this;
    childNodes.add(child);
  }

  List<_MiniAppDomNode> descendants() {
    final out = <_MiniAppDomNode>[];
    final stack = <_MiniAppDomNode>[...childNodes.reversed];
    while (stack.isNotEmpty) {
      final curr = stack.removeLast();
      if (curr.nodeType == 1) {
        out.add(curr);
        for (var i = curr.childNodes.length - 1; i >= 0; i--) {
          stack.add(curr.childNodes[i]);
        }
      }
    }
    return out;
  }

  _MiniAppDomNode? getElementById(String targetId) {
    if (targetId.isEmpty) return null;
    for (final el in descendants()) {
      if (el.id == targetId) return el;
    }
    return null;
  }

  List<_MiniAppDomNode> getElementsByTagName(String query) {
    final q = query.trim();
    if (q.isEmpty) return const <_MiniAppDomNode>[];
    final lower = q.toLowerCase();
    return <_MiniAppDomNode>[
      for (final el in descendants())
        if (q == '*' ||
            (isXml
                ? (el.tagName == q || el.localName == q || el.tagName.toLowerCase() == lower)
                : el.tagName.toLowerCase() == lower))
          el,
    ];
  }

  List<_MiniAppDomNode> getElementsByClassName(String names) {
    final wanted = names.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (wanted.isEmpty) return const <_MiniAppDomNode>[];
    return <_MiniAppDomNode>[
      for (final el in descendants())
        if (wanted.every((w) => el.classList.contains(w))) el,
    ];
  }

  List<_MiniAppDomNode> querySelectorAll(String selectorList) {
    final selectors = selectorList
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    if (selectors.isEmpty) return const <_MiniAppDomNode>[];
    final all = descendants();
    final matched = <_MiniAppDomNode>[];
    final seen = <_MiniAppDomNode>{};
    for (final el in all) {
      for (final sel in selectors) {
        if (_matchesSelector(el, sel, scopeRoot: this)) {
          if (seen.add(el)) matched.add(el);
          break;
        }
      }
    }
    return matched;
  }

  _MiniAppDomNode? querySelector(String selectorList) {
    final list = querySelectorAll(selectorList);
    return list.isNotEmpty ? list.first : null;
  }

  static bool _matchesSelector(
    _MiniAppDomNode el,
    String selector, {
    required _MiniAppDomNode scopeRoot,
  }) {
    final parts = _tokenizeSelector(selector);
    if (parts.isEmpty) return false;
    return _matchTokensFromRight(el, parts, parts.length - 1, scopeRoot);
  }

  static List<({String combinator, String compound})> _tokenizeSelector(String sel) {
    final out = <({String combinator, String compound})>[];
    var i = 0;
    var pendingComb = '';
    while (i < sel.length) {
      while (i < sel.length && sel[i].trim().isEmpty) {
        i++;
      }
      if (i >= sel.length) break;
      if (sel[i] == '>' || sel[i] == '+' || sel[i] == '~') {
        pendingComb = sel[i];
        i++;
        continue;
      }
      final start = i;
      var inBracket = false;
      var inQuote = '';
      while (i < sel.length) {
        final ch = sel[i];
        if (inQuote.isNotEmpty) {
          if (ch == inQuote) inQuote = '';
        } else if (ch == '"' || ch == "'") {
          inQuote = ch;
        } else if (ch == '[') {
          inBracket = true;
        } else if (ch == ']') {
          inBracket = false;
        } else if (!inBracket && (ch.trim().isEmpty || ch == '>' || ch == '+' || ch == '~')) {
          break;
        }
        i++;
      }
      final compound = sel.substring(start, i);
      out.add((combinator: out.isEmpty ? '' : (pendingComb.isEmpty ? ' ' : pendingComb), compound: compound));
      pendingComb = '';
    }
    return out;
  }

  static bool _matchTokensFromRight(
    _MiniAppDomNode el,
    List<({String combinator, String compound})> parts,
    int idx,
    _MiniAppDomNode scopeRoot,
  ) {
    if (!_matchesCompound(el, parts[idx].compound)) return false;
    if (idx == 0) return true;
    final comb = parts[idx].combinator;
    if (comb == '>') {
      final p = el.parent;
      if (p == null || p == scopeRoot || p.nodeType != 1) return false;
      return _matchTokensFromRight(p, parts, idx - 1, scopeRoot);
    }
    if (comb == ' ') {
      var p = el.parent;
      while (p != null && p != scopeRoot && p.nodeType == 1) {
        if (_matchTokensFromRight(p, parts, idx - 1, scopeRoot)) return true;
        p = p.parent;
      }
      return false;
    }
    if (comb == '+' || comb == '~') {
      final p = el.parent;
      if (p == null) return false;
      final siblings = p.children;
      final pos = siblings.indexOf(el);
      if (pos <= 0) return false;
      if (comb == '+') {
        return _matchTokensFromRight(siblings[pos - 1], parts, idx - 1, scopeRoot);
      }
      for (var s = pos - 1; s >= 0; s--) {
        if (_matchTokensFromRight(siblings[s], parts, idx - 1, scopeRoot)) return true;
      }
      return false;
    }
    return false;
  }

  static bool _matchesCompound(_MiniAppDomNode el, String compound) {
    var rest = compound.trim();
    if (rest.isEmpty) return false;
    // Extract pseudo-classes (:first-child, :last-child, :nth-child(n))
    final pseudoMatches = RegExp(r':([a-zA-Z-]+)(?:\(([^)]*)\))?').allMatches(rest).toList();
    rest = rest.replaceAll(RegExp(r':([a-zA-Z-]+)(?:\(([^)]*)\))?'), '');

    // Extract attribute selectors [attr], [attr=val], [attr^=val], [attr$=val], [attr*=val]
    final attrMatches = RegExp(r'\[([^\]]+)\]').allMatches(rest).toList();
    rest = rest.replaceAll(RegExp(r'\[([^\]]+)\]'), '');

    // Remaining: optional tag + #id + .class...
    final tagMatch = RegExp(r'^([*A-Za-z0-9_:-]+)').firstMatch(rest);
    if (tagMatch != null) {
      final tag = tagMatch.group(1)!;
      if (tag != '*') {
        final match = el.isXml
            ? (el.tagName == tag || el.localName == tag || el.tagName.toLowerCase() == tag.toLowerCase())
            : (el.tagName.toLowerCase() == tag.toLowerCase());
        if (!match) return false;
      }
      rest = rest.substring(tag.length);
    }

    for (final m in RegExp(r'([#.])([A-Za-z0-9_-]+)').allMatches(rest)) {
      final kind = m.group(1);
      final val = m.group(2)!;
      if (kind == '#' && el.id != val) return false;
      if (kind == '.' && !el.classList.contains(val)) return false;
    }

    for (final am in attrMatches) {
      final inner = am.group(1)!.trim();
      final opMatch = RegExp(r'^([A-Za-z0-9_:-]+)\s*(\^=|\$=|\*=|=)\s*(.+)$').firstMatch(inner);
      if (opMatch == null) {
        if (!el.attributes.containsKey(inner)) return false;
      } else {
        final key = opMatch.group(1)!;
        final op = opMatch.group(2)!;
        var expected = opMatch.group(3)!.trim();
        if (expected.length >= 2 &&
            ((expected.startsWith('"') && expected.endsWith('"')) ||
                (expected.startsWith("'") && expected.endsWith("'")))) {
          expected = expected.substring(1, expected.length - 1);
        }
        final actual = el.attributes[key];
        if (actual == null) return false;
        final ok = switch (op) {
          '=' => actual == expected,
          '^=' => actual.startsWith(expected),
          '\$=' => actual.endsWith(expected),
          '*=' => actual.contains(expected),
          _ => false,
        };
        if (!ok) return false;
      }
    }

    for (final pm in pseudoMatches) {
      final name = pm.group(1)!.toLowerCase();
      final arg = pm.group(2)?.trim() ?? '';
      final siblings = el.parent?.children ?? const <_MiniAppDomNode>[];
      final idx = siblings.indexOf(el);
      if (name == 'first-child' && idx != 0) return false;
      if (name == 'last-child' && idx != siblings.length - 1) return false;
      if (name == 'nth-child') {
        final n = int.tryParse(arg);
        if (n == null || idx + 1 != n) return false;
      }
    }
    return true;
  }

  Map<String, Object?> toJsObject({
    int depth = 0,
    int maxDepth = _MiniAppXmlDomParser.maxDepth,
  }) {
    if (nodeType == 3) {
      return <String, Object?>{
        'nodeType': 3,
        'nodeName': '#text',
        'textContent': text,
        'text': text,
      };
    }
    final childNodeObjs = <Object?>[];
    final childElemObjs = <Map<String, Object?>>[];
    if (depth < maxDepth) {
      for (final c in childNodes) {
        final obj = c.toJsObject(depth: depth + 1, maxDepth: maxDepth);
        childNodeObjs.add(obj);
        if (c.nodeType == 1) {
          childElemObjs.add(obj);
        }
      }
    }
    final txt = textContent;
    final remainingDepth = maxDepth - depth;
    return <String, Object?>{
      'nodeType': nodeType,
      'nodeName': tagName,
      'tagName': tagName,
      'localName': localName,
      'id': id,
      'className': className,
      'classList': classList,
      'attributes': Map<String, Object?>.from(attributes),
      'children': childElemObjs,
      'childNodes': childNodeObjs,
      'firstElementChild': childElemObjs.isNotEmpty ? childElemObjs.first : null,
      'lastElementChild': childElemObjs.isNotEmpty ? childElemObjs.last : null,
      'textContent': txt,
      'innerText': txt,
      'text': txt,
      'innerHTML': _innerHtmlWithDepth(0, remainingDepth < 0 ? 0 : remainingDepth),
      'outerHTML': _outerHtmlWithDepth(0, remainingDepth < 0 ? 0 : remainingDepth),
      'getAttribute': ScriptingHostFunction.sync((args) {
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return attributes[k];
      }),
      'hasAttribute': ScriptingHostFunction.sync((args) {
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return attributes.containsKey(k);
      }),
      'getElementById': ScriptingHostFunction.sync((args) {
        final target = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return getElementById(target)?.toJsObject(maxDepth: maxDepth);
      }),
      'getElementsByTagName': ScriptingHostFunction.sync((args) {
        final tag = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return <Object?>[
          for (final el in getElementsByTagName(tag)) el.toJsObject(maxDepth: maxDepth),
        ];
      }),
      'getElementsByClassName': ScriptingHostFunction.sync((args) {
        final cls = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return <Object?>[
          for (final el in getElementsByClassName(cls)) el.toJsObject(maxDepth: maxDepth),
        ];
      }),
      'querySelector': ScriptingHostFunction.sync((args) {
        final sel = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return querySelector(sel)?.toJsObject(maxDepth: maxDepth);
      }),
      'querySelectorAll': ScriptingHostFunction.sync((args) {
        final sel = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return <Object?>[
          for (final el in querySelectorAll(sel)) el.toJsObject(maxDepth: maxDepth),
        ];
      }),
    };
  }

  Map<String, Object?> toDocumentJsObject({
    int maxDepth = _MiniAppXmlDomParser.maxDepth,
  }) {
    final base = toJsObject(depth: 0, maxDepth: maxDepth);
    final bodyEl = getElementsByTagName('body').firstOrNull;
    final headEl = getElementsByTagName('head').firstOrNull;
    return <String, Object?>{
      ...base,
      'documentElement': base['firstElementChild'],
      'body': bodyEl?.toJsObject(depth: 1, maxDepth: maxDepth),
      'head': headEl?.toJsObject(depth: 1, maxDepth: maxDepth),
      'title': getElementsByTagName('title').firstOrNull?.textContent ?? '',
      'toJSON': ScriptingHostFunction.sync((_) => toPlainJson(maxDepth: maxDepth)),
    };
  }

  Object? toPlainJson({
    int depth = 0,
    int maxDepth = _MiniAppXmlDomParser.maxDepth,
  }) {
    if (depth > maxDepth) {
      return null;
    }
    if (nodeType == 9) {
      final root = children.isNotEmpty ? children.first : null;
      if (root == null) return <String, Object?>{};
      return <String, Object?>{
        root.tagName: root.toPlainJson(depth: depth + 1, maxDepth: maxDepth),
      };
    }
    if (nodeType == 3) return text;
    final childElems = children;
    if (childElems.isEmpty && attributes.isEmpty) {
      return textContent.trim();
    }
    final out = <String, Object?>{};
    if (attributes.isNotEmpty) {
      out['@attributes'] = Map<String, Object?>.from(attributes);
    }
    if (childElems.isEmpty) {
      final txt = textContent.trim();
      if (txt.isNotEmpty) out['#text'] = txt;
      return out;
    }
    for (final c in childElems) {
      final val = c.toPlainJson(depth: depth + 1, maxDepth: maxDepth);
      final existing = out[c.tagName];
      if (existing == null) {
        out[c.tagName] = val;
      } else if (existing is List) {
        existing.add(val);
      } else {
        out[c.tagName] = <Object?>[existing, val];
      }
    }
    return out;
  }
}

abstract final class _MiniAppXmlDomParser {
  static const int maxInputBytes = 2 * 1024 * 1024;
  static const int maxNodes = 50000;
  static const int maxDepth = 128;

  static const Set<String> _htmlVoidTags = <String>{
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
    'link', 'meta', 'param', 'source', 'track', 'wbr',
  };

  static _MiniAppDomNode parse(String input, {required bool isXml}) {
    if (input.length > maxInputBytes) {
      throw FormatException('XML/HTML 输入体积超过安全上限 ($maxInputBytes 字节)');
    }
    final doc = _MiniAppDomNode(nodeType: 9, tagName: '#document', isXml: isXml);
    final stack = <_MiniAppDomNode>[doc];
    var nodeCount = 0;
    var i = 0;
    final len = input.length;

    void appendWithLimit(_MiniAppDomNode parent, _MiniAppDomNode child) {
      nodeCount++;
      if (nodeCount > maxNodes) {
        throw FormatException('XML/HTML 节点数量超过安全上限 ($maxNodes)');
      }
      parent.appendChild(child);
    }

    while (i < len) {
      final lt = input.indexOf('<', i);
      if (lt < 0) {
        final rem = _decodeEntities(input.substring(i));
        if (rem.isNotEmpty) {
          appendWithLimit(
            stack.last,
            _MiniAppDomNode(nodeType: 3, tagName: '#text', text: rem, isXml: isXml),
          );
        }
        break;
      }
      if (lt > i) {
        final txt = _decodeEntities(input.substring(i, lt));
        if (txt.isNotEmpty) {
          appendWithLimit(
            stack.last,
            _MiniAppDomNode(nodeType: 3, tagName: '#text', text: txt, isXml: isXml),
          );
        }
      }

      // CDATA
      if (input.startsWith('<![CDATA[', lt)) {
        final end = input.indexOf(']]>', lt + 9);
        final content = end >= 0 ? input.substring(lt + 9, end) : input.substring(lt + 9);
        appendWithLimit(
          stack.last,
          _MiniAppDomNode(nodeType: 3, tagName: '#text', text: content, isXml: isXml),
        );
        i = end >= 0 ? end + 3 : len;
        continue;
      }
      // Comment
      if (input.startsWith('<!--', lt)) {
        final end = input.indexOf('-->', lt + 4);
        i = end >= 0 ? end + 3 : len;
        continue;
      }
      // Processing instruction <?xml ... ?>
      if (input.startsWith('<?', lt)) {
        final end = input.indexOf('?>', lt + 2);
        i = end >= 0 ? end + 2 : len;
        continue;
      }
      // DOCTYPE / declaration
      if (input.startsWith('<!', lt)) {
        final end = input.indexOf('>', lt + 2);
        i = end >= 0 ? end + 1 : len;
        continue;
      }

      final gt = _findTagClose(input, lt + 1);
      if (gt < 0) break;
      final tagInner = input.substring(lt + 1, gt).trim();
      i = gt + 1;
      if (tagInner.isEmpty) continue;

      // Closing tag
      if (tagInner.startsWith('/')) {
        final closeName = tagInner.substring(1).trim();
        final closeLower = closeName.toLowerCase();
        for (var k = stack.length - 1; k >= 1; k--) {
          final matches = isXml
              ? stack[k].tagName == closeName
              : stack[k].tagName.toLowerCase() == closeLower;
          if (matches) {
            stack.removeRange(k, stack.length);
            break;
          }
        }
        continue;
      }

      final selfClosing = tagInner.endsWith('/');
      final cleanInner = selfClosing ? tagInner.substring(0, tagInner.length - 1).trim() : tagInner;
      final parsedTag = _parseTagAndAttrs(cleanInner);
      if (parsedTag.name.isEmpty) continue;

      if (stack.length > maxDepth) {
        throw FormatException('XML/HTML 嵌套深度超过安全上限 ($maxDepth)');
      }

      final el = _MiniAppDomNode(
        nodeType: 1,
        tagName: parsedTag.name,
        attributes: parsedTag.attrs,
        isXml: isXml,
      );
      appendWithLimit(stack.last, el);

      final lowerName = parsedTag.name.toLowerCase();
      final isVoid = !isXml && _htmlVoidTags.contains(lowerName);
      if (!selfClosing && !isVoid) {
        if (!isXml && (lowerName == 'script' || lowerName == 'style')) {
          final closeRe = RegExp('</$lowerName\\s*>', caseSensitive: false);
          final closeMatch = closeRe.firstMatch(input.substring(i));
          if (closeMatch != null) {
            final rawText = input.substring(i, i + closeMatch.start);
            if (rawText.isNotEmpty) {
              appendWithLimit(
                el,
                _MiniAppDomNode(nodeType: 3, tagName: '#text', text: rawText, isXml: isXml),
              );
            }
            i += closeMatch.end;
            continue;
          }
        }
        stack.add(el);
      }
    }
    return doc;
  }

  static int _findTagClose(String s, int start) {
    var quote = '';
    for (var i = start; i < s.length; i++) {
      final ch = s[i];
      if (quote.isNotEmpty) {
        if (ch == quote) quote = '';
      } else if (ch == '"' || ch == "'") {
        quote = ch;
      } else if (ch == '>') {
        return i;
      }
    }
    return -1;
  }

  static ({String name, Map<String, String> attrs}) _parseTagAndAttrs(String raw) {
    var i = 0;
    while (i < raw.length && raw[i].trim().isNotEmpty) {
      i++;
    }
    final name = raw.substring(0, i);
    final attrs = <String, String>{};
    while (i < raw.length) {
      while (i < raw.length && raw[i].trim().isEmpty) {
        i++;
      }
      if (i >= raw.length) break;
      final keyStart = i;
      while (i < raw.length && raw[i] != '=' && raw[i].trim().isNotEmpty) {
        i++;
      }
      final key = raw.substring(keyStart, i).trim();
      if (key.isEmpty) {
        i++;
        continue;
      }
      while (i < raw.length && raw[i].trim().isEmpty) {
        i++;
      }
      if (i < raw.length && raw[i] == '=') {
        i++;
        while (i < raw.length && raw[i].trim().isEmpty) {
          i++;
        }
        String val = '';
        if (i < raw.length && (raw[i] == '"' || raw[i] == "'")) {
          final q = raw[i++];
          final valStart = i;
          while (i < raw.length && raw[i] != q) {
            i++;
          }
          val = _decodeEntities(raw.substring(valStart, i));
          if (i < raw.length) i++;
        } else {
          final valStart = i;
          while (i < raw.length && raw[i].trim().isNotEmpty) {
            i++;
          }
          val = _decodeEntities(raw.substring(valStart, i));
        }
        attrs[key] = val;
      } else {
        attrs[key] = '';
      }
    }
    return (name: name, attrs: attrs);
  }

  static String _decodeEntities(String s) {
    if (!s.contains('&')) return s;
    return s.replaceAllMapped(RegExp(r'&(#[xX][0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);'), (m) {
      final token = m.group(1)!;
      if (token.startsWith('#x') || token.startsWith('#X')) {
        final code = int.tryParse(token.substring(2), radix: 16);
        return code != null ? String.fromCharCode(code) : m.group(0)!;
      }
      if (token.startsWith('#')) {
        final code = int.tryParse(token.substring(1));
        return code != null ? String.fromCharCode(code) : m.group(0)!;
      }
      return switch (token) {
        'amp' => '&',
        'lt' => '<',
        'gt' => '>',
        'quot' => '"',
        'apos' => "'",
        'nbsp' => ' ',
        _ => m.group(0)!,
      };
    });
  }
}
