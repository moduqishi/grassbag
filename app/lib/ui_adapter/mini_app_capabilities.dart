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
  final MiniAppFileSandbox sandbox;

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
  final List<GbScriptingWebViewSession> _webViewSessions = <GbScriptingWebViewSession>[];
  final Map<String, Timer> _scheduledNotifications = <String, Timer>{};
  final Set<String> _dispatchedNotificationIds = <String>{};
  final Set<VoidCallback> _activeEphemeralAiCancels = <VoidCallback>{};
  int _notificationSeq = 0;

  @visibleForTesting
  int get openWebSocketCount => _openWebSockets.length;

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
    _dispatchedNotificationIds.clear();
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
    final ok = await GbMiniAppPermissionManager.instance.ensurePermission(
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
    final officialExtras = _buildOfficialScriptingExtendedModules(engine);

    return <String, Object?>{
      // Standard iOS Scripting APIs
      'Storage': storageObj,
      'localStorage': storageObj,
      'FileManager': fileManagerObj,
      'fetch': fetchFn,
      'WebSocket': webSocketObj,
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
      if (key.isEmpty) return null;
      final shared = args.length > 1 && isSharedOpt(args[1]);
      return _cloneJsonSafe(storeFor(shared)[key]);
    }

    Object? setFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return false;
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
      if (key.isEmpty) return false;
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
      if (key.isEmpty) return null;
      final shared = args.length > 1 && isSharedOpt(args[1]);
      final raw = storeFor(shared)[key];
      if (raw is Map && raw['__gb_stored_data_b64__'] is String) {
        try {
          return _makeDataObject(base64Decode(raw['__gb_stored_data_b64__'] as String));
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
      storeFor(shared).clear();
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
        return storeFor(shared).containsKey(key);
      }),
      'keys': ScriptingHostFunction.sync((args) {
        final shared = args.isNotEmpty && isSharedOpt(args[0]);
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <String>[];
        return storeFor(shared).keys.toList();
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

      if (url.isEmpty) {
        throw ArgumentError('fetch 需要提供有效的 URL');
      }
      if (signal is Map && signal['aborted'] == true) {
        throw StateError('AbortError: 请求已取消');
      }
      await _requirePermission(
        GbMiniAppPermission.network,
        reason: '访问网络地址 $url',
      );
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
      final timeoutMs = (init['timeout'] as num?)?.toInt() ?? 20000;
      final resp = await miniAppHttpFetch(
        url,
        method: method,
        headers: headers,
        bodyBytes: bodyBytes,
        timeout: Duration(milliseconds: timeoutMs.clamp(1000, 60000)),
      );
      return buildResponseObj(resp);
    });
  }

  // ---------------------------------------------------------------------------
  // 4. Pasteboard / Clipboard
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildPasteboardApi() {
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
      'hasStrings': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '检测剪贴板内容');
        try {
          final data = await Clipboard.getData(Clipboard.kTextPlain);
          return (data?.text ?? '').isNotEmpty;
        } catch (_) {
          return false;
        }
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
        final body = (opts['body'] ?? opts['subtitle'] ?? '').toString();
        final id = (opts['id'] ??
                opts['identifier'] ??
                'gb-miniapp-${package.id}-${DateTime.now().millisecondsSinceEpoch}-${++_notificationSeq}')
            .toString();
        final delaySec = (opts['delaySeconds'] as num?)?.toDouble() ??
            (opts['seconds'] as num?)?.toDouble() ??
            0;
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

        if (delaySec > 0 && delaySec <= 3600) {
          if (_disposed) return id;
          _scheduledNotifications.remove(id)?.cancel();
          late final Timer timer;
          timer = Timer(Duration(milliseconds: (delaySec * 1000).round()), () {
            if (identical(_scheduledNotifications[id], timer)) {
              _scheduledNotifications.remove(id);
            }
            if (_disposed) return;
            unawaited(dispatch());
          });
          _scheduledNotifications[id] = timer;
        } else {
          await dispatch();
        }
        return id;
      }),
      'cancel': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (id.isNotEmpty) {
          _scheduledNotifications.remove(id)?.cancel();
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
      'batteryState': 'unplugged',
      'batteryLevel': 0.85,
      'proximityState': false,
      'orientation': size.width > size.height ? 'landscapeLeft' : 'portrait',
      'colorScheme': brightness == Brightness.dark ? 'dark' : 'light',
      'isDarkMode': brightness == Brightness.dark,
      '__gb_getters__': <String, ScriptingCallable>{
        'orientation': ScriptingHostFunction.sync((_) {
          final s = currentSize();
          return s.width > s.height ? 'landscapeLeft' : 'portrait';
        }),
        'isPortrait': ScriptingHostFunction.sync((_) {
          final s = currentSize();
          return s.height >= s.width;
        }),
        'isLandscape': ScriptingHostFunction.sync((_) {
          final s = currentSize();
          return s.width > s.height;
        }),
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
      'setBrightness': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && args[0] is num) {
          currentBrightness = (args[0] as num).toDouble().clamp(0.0, 1.0);
          devObj['brightness'] = currentBrightness;
        }
        return true;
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
    return <String, Object?>{
      'sha256': ScriptingHostFunction.sync((args) {
        final bytes = _coerceBytes(args.isNotEmpty ? args[0] : '');
        return _bytesToHex(MiniAppCrypto.sha256(bytes));
      }),
      'hmacSha256': ScriptingHostFunction.sync((args) {
        final key = _coerceBytes(args.isNotEmpty ? args[0] : '');
        final msg = _coerceBytes(args.length > 1 ? args[1] : '');
        return _bytesToHex(MiniAppCrypto.hmacSha256(key, msg));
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
        return utf8.decode(base64Decode(raw), allowMalformed: true);
      }),
      'randomUUID': ScriptingHostFunction.sync((_) => MiniAppCrypto.randomUuidV4()),
      'randomBytes': ScriptingHostFunction.sync((args) {
        final len = ((args.isNotEmpty ? args[0] as num? : 16)?.toInt() ?? 16).clamp(1, 4096);
        final rng = math.Random.secure();
        return List<int>.generate(len, (_) => rng.nextInt(256));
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
        var s = args.isNotEmpty && args[0] is num ? (args[0] as num).toInt() : 0;
        var e = args.length > 1 && args[1] is num ? (args[1] as num).toInt() : len;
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
        var s = args.length > 1 && args[1] is num ? (args[1] as num).toInt() : 0;
        var e = args.length > 2 && args[2] is num ? (args[2] as num).toInt() : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        return _makeDataObject(Uint8List.fromList(bytes.sublist(s, e)));
      }),
      'fromBase64String': ScriptingHostFunction.sync((args) {
        final s = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final cleaned = s.contains(',') ? s.split(',').last : s;
        return _makeDataObject(base64Decode(cleaned.trim()));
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

  // ---------------------------------------------------------------------------
  // 10. Safari / ShareSheet / Speech / Photo / Camera / DocumentPicker / Keychain
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildSafariApi() {
    Future<bool> openUrl(List<Object?> args) async {
      await _requirePermission(GbMiniAppPermission.browser, reason: '在系统浏览器中打开链接');
      final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        throw ArgumentError('仅允许打开 http(s) 安全链接');
      }
      return GrassBagNativeBridge.instance.openExternalUrl(url);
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
        final url = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (url.isEmpty) return false;
        await GrassBagNativeBridge.instance.shareText(url);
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
        return GrassBagNativeBridge.instance.decodeQrImageBytes(base64Decode(raw));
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
    if (raw is Uint8List) return raw;
    if (raw is Map) {
      if (raw['toBytes'] is ScriptingCallable) {
        final res = (raw['toBytes'] as ScriptingCallable).callSync(const []);
        return _coerceBytes(res);
      }
      if (raw['__gb_uint8__'] is List<int>) {
        return Uint8List.fromList(raw['__gb_uint8__'] as List<int>);
      }
    }
    if (raw is String) {
      try {
        return base64Decode(raw.trim());
      } catch (_) {
        return Uint8List.fromList(utf8.encode(raw));
      }
    }
    return _coerceBytes(raw);
  }

  Map<String, Object?> _buildZipApi() {
    return <String, Object?>{
      'archive': ScriptingHostFunction.sync((args) {
        final rawMap = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final files = <String, Uint8List>{};
        rawMap.forEach((k, v) {
          final name = k.toString().trim();
          if (name.isEmpty) return;
          if (v is Map && v['toBytes'] is ScriptingCallable) {
            files[name] = _coerceBytes((v['toBytes'] as ScriptingCallable).callSync(const []));
          } else {
            files[name] = _coerceBytes(v);
          }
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
        final listing = parseArchiveBytes(bytes, filename: 'archive.zip');
        final out = <String, Object?>{};
        for (final entry in listing.entries) {
          if (entry.isDir) continue;
          final content = extractArchiveEntryBytes(bytes, entry.path, filename: 'archive.zip');
          if (content != null) {
            out[entry.path] = utf8.decode(content, allowMalformed: true);
          }
        }
        return out;
      }),
    };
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
        final rows = _ensureDbTable(tableName);
        return <Object?>[for (final r in rows) _cloneJsonSafe(r)];
      }),
      'find': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return const <Object?>[];
        final filter = args.isNotEmpty ? args[0] : null;
        final rows = _ensureDbTable(tableName);
        return <Object?>[
          for (final r in rows)
            if (_matchesFilter(r, filter)) _cloneJsonSafe(r),
        ];
      }),
      'findOne': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
        final filter = args.isNotEmpty ? args[0] : null;
        final rows = _ensureDbTable(tableName);
        for (final r in rows) {
          if (_matchesFilter(r, filter)) return _cloneJsonSafe(r);
        }
        return null;
      }),
      'update': ScriptingHostFunction.sync((args) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage) || args.length < 2) return 0;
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
        final rows = _ensureDbTable(tableName);
        if (args.isEmpty) return rows.length;
        return rows.where((r) => _matchesFilter(r, args[0])).length;
      }),
      'clear': ScriptingHostFunction.sync((_) {
        if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
        _ensureDbTable(tableName).clear();
        _scheduleKvPersist();
        return true;
      }),
    };
  }

  Map<String, Object?> _buildDatabaseApi() {
    return <String, Object?>{
      'open': ScriptingHostFunction.sync((args) {
        final name = (args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '');
        return _buildDatabaseTableHandle(name.isNotEmpty ? name : 'default');
      }),
      'tables': ScriptingHostFunction.sync((_) => _ensureDbStore().keys.toList()),
      'drop': ScriptingHostFunction.sync((args) {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (name.isEmpty) return false;
        final removed = _ensureDbStore().remove(name) != null;
        if (removed) _scheduleKvPersist();
        return removed;
      }),
      'insert': ScriptingHostFunction.sync((args) {
        if (args.length < 2) return null;
        final h = _buildDatabaseTableHandle(args[0]?.toString() ?? 'default');
        return (h['insert'] as ScriptingCallable).callSync([args[1]]);
      }),
      'query': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return const <Object?>[];
        final h = _buildDatabaseTableHandle(args[0]?.toString() ?? 'default');
        return (h['find'] as ScriptingCallable).callSync(args.length > 1 ? [args[1]] : const []);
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
      'fetchEvents': ScriptingHostFunction.async((args) async {
        return (table['find'] as ScriptingCallable).callSync(args);
      }),
      'createEvent': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'title': args.isNotEmpty ? args[0]?.toString() ?? '新日程' : '新日程'};
        raw.putIfAbsent('startDate', () => DateTime.now().toIso8601String());
        return (table['insert'] as ScriptingCallable).callSync([raw]);
      }),
      'updateEvent': ScriptingHostFunction.async((args) async {
        if (args.length < 2) return false;
        return ((table['update'] as ScriptingCallable).callSync([args[0], args[1]]) as num? ?? 0) > 0;
      }),
      'deleteEvent': ScriptingHostFunction.async((args) async {
        return ((table['remove'] as ScriptingCallable).callSync(args) as num? ?? 0) > 0;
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
    return <String, Object?>{
      'fetchReminders': ScriptingHostFunction.async((args) async {
        return (table['find'] as ScriptingCallable).callSync(args);
      }),
      'createReminder': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'title': args.isNotEmpty ? args[0]?.toString() ?? '新提醒' : '新提醒'};
        raw.putIfAbsent('completed', () => false);
        return (table['insert'] as ScriptingCallable).callSync([raw]);
      }),
      'toggleReminder': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final hit = (table['findOne'] as ScriptingCallable).callSync([id]);
        if (hit is! Map) return false;
        final next = !(hit['completed'] == true);
        return ((table['update'] as ScriptingCallable).callSync([
                  id,
                  <String, Object?>{'completed': next},
                ]) as num? ??
                0) >
            0;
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
        final rawSrc = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (rawSrc.isEmpty) return false;
        double vol = currentVolume;
        if (args.length > 1) {
          if (args[1] is num) {
            vol = (args[1] as num).toDouble().clamp(0.0, 1.0);
          } else if (args[1] is Map && (args[1] as Map)['volume'] is num) {
            vol = ((args[1] as Map)['volume'] as num).toDouble().clamp(0.0, 1.0);
          }
        }
        String resolved = rawSrc;
        if (!rawSrc.startsWith('http://') &&
            !rawSrc.startsWith('https://') &&
            !rawSrc.startsWith('file://') &&
            !rawSrc.startsWith('data:') &&
            !rawSrc.startsWith('/')) {
          resolved = _joinPaths([sandbox.rootPath, rawSrc]);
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
    return <String, Object?>{
      'isAvailable': true,
      'ask': ai['sendToChat'],
      'send': ai['sendToChat'],
      'activeModel': ai['activeModel'],
      'listModels': ai['listModels'],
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
        final askJson = ai['askJson'] as ScriptingCallable?;
        if (prompt.isNotEmpty && askJson != null) {
          return askJson.callAsync([prompt, opts]);
        }
        return <String, Object?>{'ok': true, 'prompt': prompt};
      }),
      'requestStreaming': ScriptingHostFunction.async((args) async {
        final prompt = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final onChunk = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        final streamFn = ai['stream'] as ScriptingCallable?;
        if (prompt.isNotEmpty && streamFn != null) {
          final full = await streamFn.callAsync([prompt, onChunk]);
          return <Object?>[
            <String, Object?>{'type': 'text', 'content': full?.toString() ?? ''},
            <String, Object?>{'type': 'done'},
          ];
        }
        return <Object?>[
          <String, Object?>{'type': 'text', 'content': ''},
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
                  return _makeUiImageObject(bytes: base64Decode(b64), filePath: path);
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
          return _makeUiImageObject(bytes: base64Decode(payload.trim()));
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
        final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (url.isEmpty) return null;
        return <String, Object?>{
          '__gb_uiimage__': true,
          'url': url,
          'imageUrl': url,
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
        return session.toJsObject();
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
      final raw = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
      if (raw.isEmpty) return false;
      final lower = raw.toLowerCase();
      ScriptingVNode vnode;
      if (raw.startsWith('http://') || raw.startsWith('https://')) {
        vnode = ScriptingVNode(tag: 'WebView', props: <String, Object?>{'url': raw, 'height': 520});
      } else if (lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.gif')) {
        vnode = ScriptingVNode(
          tag: 'Image',
          props: <String, Object?>{'filePath': raw, 'height': 360, 'scaledToFit': true},
        );
      } else {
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
      'fetchAll': ScriptingHostFunction.async((_) async {
        return (table['all'] as ScriptingCallable).callSync(const []);
      }),
      'search': ScriptingHostFunction.async((args) async {
        final q = (args.isNotEmpty ? args[0]?.toString() ?? '' : '').trim().toLowerCase();
        final all = (table['all'] as ScriptingCallable).callSync(const []) as List<Object?>;
        if (q.isEmpty) return all;
        return all.where((item) {
          if (item is! Map) return false;
          final hay = '${item['givenName'] ?? ''} ${item['familyName'] ?? ''} ${item['name'] ?? ''} ${item['phone'] ?? ''} ${item['email'] ?? ''}'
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
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final input = args.length > 1 ? args[1]?.toString() : null;
        if (name.isEmpty) return false;
        if (!kIsWeb &&
            (defaultTargetPlatform == TargetPlatform.iOS ||
                defaultTargetPlatform == TargetPlatform.macOS)) {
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
              await ctrl.runScheduleNow(s.id);
              _emitToast('已通过 GrassBag 自动化运行「${s.name}」', ToastTone.ok);
              return true;
            }
          }
        }
        if (name.startsWith('http://') || name.startsWith('https://')) {
          return GrassBagNativeBridge.instance.openExternalUrl(name);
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
        int port = (initCfg['port'] as num?)?.toInt() ?? 22;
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
              port = (cfg['port'] as num?)?.toInt() ?? port;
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
          if (src is String) {
            currentUrl = src;
          } else if (src is Map) {
            currentUrl = (src['url'] ?? src['uri'] ?? src['filePath'])?.toString();
          }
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
            currentTime = (args[0] as num).toDouble().clamp(0, double.infinity);
            ctrl['currentTime'] = currentTime;
          }
          return true;
        }),
        'setRate': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is num) {
            rate = (args[0] as num).toDouble().clamp(0.25, 4.0);
            ctrl['rate'] = rate;
          }
          return true;
        }),
        'setVolume': ScriptingHostFunction.async((args) async {
          if (args.isNotEmpty && args[0] is num) {
            volume = (args[0] as num).toDouble().clamp(0.0, 1.0);
            ctrl['volume'] = volume;
          }
          return true;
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
            closeCode = cArgs.isNotEmpty && cArgs[0] is num ? (cArgs[0] as num).toInt() : 1000;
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
    return <String, Object?>{
      'version': '3.0.0',
      'protocolVersion': kGbUiProtocolVersion,
      'skills': skillsApi,
      'skill': skillsApi,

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
  // 12. Official scriptingapp.github.io/zh/ Parity Modules
  //     (Archive, JWT, L10n, DateFormatter, DateComponents, QRCode, LocalAuth,
  //      Intent, Path2D, EditorController, ScriptSession, WebScraper,
  //      CloudSharedData, ImageRenderer, ScreenshotMaker, Extended Services)
  // ---------------------------------------------------------------------------

  Map<String, Object?> _buildArchiveApi(Map<String, Object?> zipObj) {
    Map<String, Object?> openArchiveInstance(String path, String mode) {
      Uint8List readArchiveBytes() {
        try {
          return sandbox.readAsBytesSync(path);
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
          final entryPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final consumer = args.length > 1 && args[1] is ScriptingCallable ? args[1] as ScriptingCallable : null;
          final bytes = readArchiveBytes();
          final data = extractArchiveEntryBytes(bytes, entryPath, filename: 'archive.zip');
          if (data != null && consumer != null) {
            consumer.callSync([_makeDataObject(data)]);
          }
          return null;
        }),
        'extractTo': ScriptingHostFunction.async((args) async {
          final entryPath = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
          final dest = args.length > 1 ? args[1]?.toString() ?? '' : '';
          final bytes = readArchiveBytes();
          final data = extractArchiveEntryBytes(bytes, entryPath, filename: 'archive.zip');
          if (data != null && dest.isNotEmpty) {
            await sandbox.writeAsBytes(dest, data);
          }
          return true;
        }),
      };
    }

    return <String, Object?>{
      ...zipObj,
      'openForMode': ScriptingHostFunction.sync((args) {
        final p = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final mode = args.length > 1 ? args[1]?.toString() ?? 'read' : 'read';
        return openArchiveInstance(p, mode);
      }),
      'createZip': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final src = opts['source']?.toString() ?? opts['sourcePath']?.toString() ?? '';
        final dest = opts['destination']?.toString() ?? opts['destPath']?.toString() ?? '';
        final zipFn = zipObj['zip'] as ScriptingCallable?;
        if (zipFn != null && src.isNotEmpty && dest.isNotEmpty) {
          await zipFn.callAsync([src, dest]);
        }
        return <String, Object?>{'ok': true, 'destination': dest};
      }),
      'extractZip': ScriptingHostFunction.async((args) async {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : const <Object?, Object?>{};
        final src = opts['source']?.toString() ?? opts['sourcePath']?.toString() ?? '';
        final dest = opts['destination']?.toString() ?? opts['destPath']?.toString() ?? '';
        final unzipFn = zipObj['unzip'] as ScriptingCallable?;
        if (unzipFn != null && src.isNotEmpty && dest.isNotEmpty) {
          await unzipFn.callAsync([src, dest]);
        }
        return <String, Object?>{'ok': true, 'destination': dest};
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
      return base64Decode(s);
    }

    Map<String, Object?> decodeParts(String token) {
      final parts = token.split('.');
      if (parts.length < 2) {
        throw FormatException('Invalid JWT format');
      }
      final header = jsonDecode(utf8.decode(b64UrlDecode(parts[0]))) as Map;
      final payload = jsonDecode(utf8.decode(b64UrlDecode(parts[1]))) as Map;
      return <String, Object?>{
        'header': Map<String, Object?>.from(header),
        'payload': Map<String, Object?>.from(payload),
        'signature': parts.length > 2 ? parts[2] : '',
      };
    }

    Map<String, Object?> createJwtInstance(List<Object?> ctorArgs) {
      final cfg = ctorArgs.isNotEmpty && ctorArgs[0] is Map
          ? Map<String, Object?>.from(ctorArgs[0] as Map)
          : <String, Object?>{};
      final defaultAlg = (cfg['algorithm']?.toString() ?? 'HS256').toUpperCase();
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
          final alg = (opts['algorithm']?.toString() ?? defaultAlg).toUpperCase();
          final secret = opts.containsKey('secret') ? _coerceBytes(opts['secret']) : defaultSecret;
          final header = <String, Object?>{
            'alg': alg,
            'typ': 'JWT',
            if ((opts['kid']?.toString() ?? defaultKid) != null) 'kid': opts['kid']?.toString() ?? defaultKid,
          };
          final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          if (!payload.containsKey('iat') && opts['noTimestamp'] != true) {
            payload['iat'] = nowSec;
          }
          if (opts['expiresIn'] is num) {
            payload['exp'] = nowSec + (opts['expiresIn'] as num).toInt();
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
          final secret = opts.containsKey('secret') ? _coerceBytes(opts['secret']) : defaultSecret;
          final parts = token.split('.');
          if (parts.length != 3) throw StateError('Invalid JWT');
          final expected = b64UrlEncode(
            MiniAppCrypto.hmacSha256(secret, Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}'))),
          );
          if (expected != parts[2]) {
            throw StateError('JWT signature verification failed');
          }
          final decoded = decodeParts(token);
          final payload = decoded['payload'] as Map<String, Object?>;
          final exp = payload['exp'];
          if (exp is num && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp.toInt()) {
            throw StateError('JWT expired');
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
        return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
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
            (m['year'] as num?)?.toInt() ?? now.year,
            (m['month'] as num?)?.toInt() ?? now.month,
            (m['day'] as num?)?.toInt() ?? now.day,
            (m['hour'] as num?)?.toInt() ?? 0,
            (m['minute'] as num?)?.toInt() ?? 0,
            (m['second'] as num?)?.toInt() ?? 0,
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

  Map<String, Object?> _buildLocalAuthApi() => <String, Object?>{
        'isAvailable': true,
        'isBiometricsAvailable': !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS),
        'biometryType': !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
            ? 'faceID'
            : (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS ? 'touchID' : 'none'),
        'authenticate': ScriptingHostFunction.async((args) async {
          final reason = args.isNotEmpty ? args[0]?.toString() ?? '验证您的身份以继续' : '验证您的身份以继续';
          final ctx = _ctx;
          if (ctx == null) return true;
          return showGrassBagConfirmDialog(
            ctx,
            title: '安全身份验证',
            message: reason,
            confirmLabel: '验证通过',
            cancelLabel: '取消',
          );
        }),
      };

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
            final s = ((ctrl['selectionStart'] as num?)?.toInt() ?? content.length).clamp(0, content.length);
            final e = ((ctrl['selectionEnd'] as num?)?.toInt() ?? content.length).clamp(s, content.length);
            ctrl['content'] = content.replaceRange(s, e, text);
            ctrl['selectionStart'] = s + text.length;
            ctrl['selectionEnd'] = s + text.length;
            engine.triggerRerender();
            return null;
          });
          ctrl['getSelectedText'] = ScriptingHostFunction.async((_) async {
            final content = ctrl['content']?.toString() ?? '';
            final s = ((ctrl['selectionStart'] as num?)?.toInt() ?? 0).clamp(0, content.length);
            final e = ((ctrl['selectionEnd'] as num?)?.toInt() ?? 0).clamp(s, content.length);
            return content.substring(s, e);
          });
          ctrl['setSelection'] = ScriptingHostFunction.sync((a) {
            ctrl['selectionStart'] = (a.isNotEmpty && a[0] is num) ? (a[0] as num).toInt() : 0;
            ctrl['selectionEnd'] = (a.length > 1 && a[1] is num) ? (a[1] as num).toInt() : ctrl['selectionStart'];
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

  Map<String, Object?> _buildCloudSharedDataApi() => <String, Object?>{
        '__gb_builtin_type__': 'CloudSharedData',
        '__ctor__': ScriptingHostFunction.sync((args) {
          final storeId = args.firstOrNull?.toString() ?? 'default';
          final prefix = '__cloud__:$storeId:';
          return <String, Object?>{
            'id': storeId,
            'put': ScriptingHostFunction.async((a) async {
              final k = a.isNotEmpty ? a[0]?.toString() ?? '' : '';
              final v = a.length > 1 ? _cloneJsonSafe(a[1]) : null;
              _sharedKvCache['$prefix$k'] = v;
              return true;
            }),
            'get': ScriptingHostFunction.async((a) async {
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
              final k = a.isNotEmpty ? a[0]?.toString() ?? '' : '';
              _sharedKvCache.remove('$prefix$k');
              return true;
            }),
            'writeFile': ScriptingHostFunction.async((a) async {
              final bytes = _coerceBytes(a.firstOrNull);
              _sharedKvCache['${prefix}__file__'] = base64Encode(bytes);
              return true;
            }),
            'readFile': ScriptingHostFunction.async((_) async {
              final raw = _sharedKvCache['${prefix}__file__'];
              if (raw is String) return _makeDataObject(base64Decode(raw));
              return null;
            }),
            'share': ScriptingHostFunction.async((_) async => <String, Object?>{'url': 'grassbag://shared/$storeId'}),
          };
        }),
      };

  Map<String, Object?> _buildOfficialScriptingExtendedModules(ScriptingEngine engine) {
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
      'Translation': <String, Object?>{
        'isAvailable': true,
        'translate': ScriptingHostFunction.async((args) async => args.firstOrNull?.toString() ?? ''),
      },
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
      'AudioRecorder': <String, Object?>{
        'isRecording': false,
        'start': ScriptingHostFunction.async((_) async => false),
        'stop': ScriptingHostFunction.async((_) async => null),
      },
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
      'SpeechRecognition': <String, Object?>{
        'isAvailable': false,
        'requestAuthorization': ScriptingHostFunction.async((_) async => 'denied'),
        'start': ScriptingHostFunction.async((_) async => null),
        'stop': ScriptingHostFunction.async((_) async => null),
      },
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
      'Vision': <String, Object?>{
        'recognizeText': ScriptingHostFunction.async((_) async => const <String>[]),
        'detectBarcodes': ScriptingHostFunction.async((_) async => const <String>[]),
      },
      'PDFDocument': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((args) => <String, Object?>{
              'pageCount': 0,
              'path': args.firstOrNull?.toString() ?? '',
              'getText': ScriptingHostFunction.sync((_) => ''),
            }),
      },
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
        'translate': ScriptingHostFunction.async((a) async => a.firstOrNull?.toString() ?? ''),
      },
      'LanguageModelSession': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'respond': ScriptingHostFunction.async((a) async => ''),
              'streamResponse': ScriptingHostFunction.async((a) async => ''),
            }),
      },
      'AssistantTool': <String, Object?>{
        'registerExecuteTool': ScriptingHostFunction.sync((_) => null),
        'registerExecuteToolWithApproval': ScriptingHostFunction.sync((_) => null),
        'registerApprovalRequest': ScriptingHostFunction.sync((_) => null),
      },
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
          final ms = a.isNotEmpty && a[0] is num ? (a[0] as num).toInt().clamp(0, 10000) : 0;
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

Uint8List _coerceBytes(Object? raw) {
  if (raw == null) return Uint8List(0);
  if (raw is Uint8List) return raw;
  if (raw is Map) {
    if (raw['__gb_data__'] is Uint8List) return raw['__gb_data__'] as Uint8List;
    if (raw['__gb_uint8__'] is List<int>) return Uint8List.fromList(raw['__gb_uint8__'] as List<int>);
    if (raw['__gb_blob__'] is List<int>) return Uint8List.fromList(raw['__gb_blob__'] as List<int>);
    if (raw['toBytes'] is ScriptingCallable) {
      return _coerceBytes((raw['toBytes'] as ScriptingCallable).callSync(const []));
    }
    if (raw['__gb_uiimage__'] == true && raw['base64'] is String) {
      try {
        return base64Decode(raw['base64'] as String);
      } catch (_) {}
    }
  }
  if (raw is List) {
    return Uint8List.fromList(
      [for (final e in raw) ((e is num ? e.toInt() : 0) & 0xFF)],
    );
  }
  return Uint8List.fromList(utf8.encode(raw.toString()));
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
    final rng = math.Random.secure();
    final bytes = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = _bytesToHex(bytes);
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20, 32)}';
  }
}
