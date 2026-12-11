import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter/services.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import '../state/app_state.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'scripting_runtime.dart';
import 'ui_protocol.dart';

/// Host callback bundle supplied by [GbMiniAppHostRunner] (or tests) to power GrassBag's
/// full Scripting API + exclusive GrassBag Superpowers SDK inside any [ScriptingEngine].
class MiniAppHostBridge {
  MiniAppHostBridge({
    required this.package,
    this.contextGetter,
    this.readAppState,
    this.readAppController,
    this.onSendPrompt,
    this.onToast,
    this.onOpenHostSettings,
    this.persistKv = true,
  }) : sandbox = MiniAppFileSandbox(package.id);

  final GbMiniAppPackage package;
  final BuildContext? Function()? contextGetter;
  final GrassBagAppState? Function()? readAppState;
  final GrassBagController? Function()? readAppController;
  final FutureOr<void> Function(String prompt)? onSendPrompt;
  final void Function(String message, ToastTone tone)? onToast;
  final VoidCallback? onOpenHostSettings;
  final bool persistKv;
  final MiniAppFileSandbox sandbox;

  final Map<String, dynamic> _kvCache = <String, dynamic>{};
  bool _kvHydrated = false;
  Timer? _kvSaveTimer;
  bool _disposed = false;

  BuildContext? get _ctx {
    final c = contextGetter?.call();
    return (c != null && c.mounted) ? c : null;
  }

  Future<void> hydrate() async {
    if (_kvHydrated) return;
    _kvHydrated = true;
    await GbMiniAppPermissionManager.instance.ensureLoaded();
    if (!persistKv) return;
    final loaded = await GrassBagStorage.instance.loadMiniAppKv(package.id);
    if (_disposed) return;
    _kvCache
      ..clear()
      ..addAll(loaded);
  }

  void _scheduleKvPersist() {
    if (!persistKv || _disposed) return;
    _kvSaveTimer?.cancel();
    _kvSaveTimer = Timer(const Duration(milliseconds: 120), () {
      if (_disposed) return;
      unawaited(
        GrassBagStorage.instance.saveMiniAppKv(
          package.id,
          Map<String, dynamic>.from(_kvCache),
        ),
      );
    });
  }

  Future<void> clearStorage() async {
    _kvCache.clear();
    _kvSaveTimer?.cancel();
    if (persistKv) {
      await GrassBagStorage.instance.clearMiniAppKv(package.id);
    }
  }

  void dispose() {
    _disposed = true;
    _kvSaveTimer?.cancel();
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
    final mgr = GbMiniAppPermissionManager.instance;
    if (mgr.isEffectiveGranted(package.id, perm)) return true;
    if (perm.autoGrantByDefault &&
        mgr.grantState(package.id, perm) != GbPermissionGrant.denied) {
      return true;
    }
    return false;
  }

  void _emitToast(String msg, ToastTone tone) {
    if (msg.trim().isEmpty) return;
    if (onToast != null) {
      onToast!(msg, tone);
      return;
    }
    readAppController?.call()?.showToast(msg, tone: tone);
  }

  /// Builds the full global + `"scripting"` / `"grassbag"` module host bindings dictionary.
  Map<String, Object?> buildBindings(ScriptingEngine engine) {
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
    final grassbagObj = _buildGrassBagSuperpowersApi(engine);

    return <String, Object?>{
      // Standard iOS Scripting APIs
      'Storage': storageObj,
      'localStorage': storageObj,
      'FileManager': fileManagerObj,
      'fetch': fetchFn,
      'Pasteboard': pasteboardObj,
      'Clipboard': pasteboardObj,
      'HapticFeedback': hapticObj,
      'Notification': notificationObj,
      'Device': deviceObj,
      'Dialog': dialogObj,
      'Path': pathObj,
      'Crypto': cryptoObj,
      'Data': dataObj,
      'Safari': safariObj,
      'Browser': safariObj,
      'ShareSheet': shareSheetObj,
      'Speech': speechObj,
      'Photo': photoObj,
      'Photos': photoObj,
      'Camera': cameraObj,
      'DocumentPicker': docPickerObj,
      'Keychain': keychainObj,
      'Script': scriptObj,
      'Navigation': navigationObj,
      'Widget': widgetObj,
      // GrassBag Exclusive Superpowers SDK
      'GrassBag': grassbagObj,
      'gb': grassbagObj,
    };
  }

  // ---------------------------------------------------------------------------
  // 1. Storage (Scripting-compatible sync KV + async persistent GrassBagStorage)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildStorageApi() {
    Object? getFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return null;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return null;
      return _cloneJsonSafe(_kvCache[key]);
    }

    Object? setFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return false;
      final val = args.length > 1 ? _cloneJsonSafe(args[1]) : null;
      if (val == null) {
        _kvCache.remove(key);
      } else {
        _kvCache[key] = val;
      }
      _scheduleKvPersist();
      return true;
    }

    Object? removeFn(List<Object?> args) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      final removed = _kvCache.remove(key) != null;
      _scheduleKvPersist();
      return removed;
    }

    Object? clearFn(List<Object?> _) {
      if (!_isSyncPermitted(GbMiniAppPermission.storage)) return false;
      _kvCache.clear();
      _scheduleKvPersist();
      return true;
    }

    return <String, Object?>{
      'get': ScriptingHostFunction.sync(getFn),
      'getItem': ScriptingHostFunction.sync(getFn),
      'set': ScriptingHostFunction.sync(setFn),
      'setItem': ScriptingHostFunction.sync(setFn),
      'remove': ScriptingHostFunction.sync(removeFn),
      'removeItem': ScriptingHostFunction.sync(removeFn),
      'contains': ScriptingHostFunction.sync((args) {
        final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _kvCache.containsKey(key);
      }),
      'keys': ScriptingHostFunction.sync((_) => _kvCache.keys.toList()),
      'clear': ScriptingHostFunction.sync(clearFn),
    };
  }

  // ---------------------------------------------------------------------------
  // 2. FileManager (Sandboxed per-app real FS on IO + virtual FS on Web)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildFileManagerApi() {
    late final Map<String, Object?> fm;
    fm = <String, Object?>{
      'documentsDirectory': sandbox.documentsPath,
      'appGroupDocumentsDirectory': sandbox.documentsPath,
      'temporaryDirectory': sandbox.tempPath,
      'scriptsDirectory': sandbox.rootPath,
      'local': ScriptingHostFunction.sync((_) => fm),
      'iCloud': ScriptingHostFunction.sync((_) => fm),
      'joinPath': ScriptingHostFunction.sync(
        (args) => _joinPaths(args.map((e) => e?.toString() ?? '').toList()),
      ),
      'exists': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '检查沙盒文件是否存在');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.exists(path);
      }),
      'isDirectory': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '判断路径是否为目录');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.isDirectory(path);
      }),
      'readAsString': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '读取小程序沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.readAsString(path);
      }),
      'writeAsString': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '写入小程序沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        await sandbox.writeAsString(path, content);
        return true;
      }),
      'appendText': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '追加写入沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final content = args.length > 1 ? args[1]?.toString() ?? '' : '';
        await sandbox.appendText(path, content);
        return true;
      }),
      'readAsBytes': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '读取二进制沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = await sandbox.readAsBytes(path);
        return bytes.toList();
      }),
      'writeAsBytes': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '写入二进制沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final bytes = _coerceBytes(args.length > 1 ? args[1] : null);
        await sandbox.writeAsBytes(path, bytes);
        return true;
      }),
      'listContents': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '列举沙盒目录内容');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : sandbox.documentsPath;
        return sandbox.listContents(path);
      }),
      'createDirectory': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '创建沙盒目录');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await sandbox.createDirectory(path);
        return true;
      }),
      'remove': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '删除沙盒文件');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await sandbox.remove(path);
        return true;
      }),
      'copyFile': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '复制沙盒文件');
        if (args.length < 2) return false;
        await sandbox.copyFile(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'moveFile': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '移动沙盒文件');
        if (args.length < 2) return false;
        await sandbox.moveFile(args[0]?.toString() ?? '', args[1]?.toString() ?? '');
        return true;
      }),
      'stat': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.files, reason: '查看文件属性');
        final path = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return sandbox.stat(path);
      }),
    };
    return fm;
  }

  // ---------------------------------------------------------------------------
  // 3. fetch(url, init)
  // ---------------------------------------------------------------------------
  ScriptingHostFunction _buildFetchApi() {
    return ScriptingHostFunction.async((args) async {
      final url = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
      if (url.isEmpty) {
        throw ArgumentError('fetch 需要提供有效的 URL');
      }
      await _requirePermission(
        GbMiniAppPermission.network,
        reason: '访问网络地址 $url',
      );
      final init = args.length > 1 && args[1] is Map
          ? Map<String, Object?>.from(args[1] as Map)
          : const <String, Object?>{};
      final method = (init['method']?.toString().trim().isNotEmpty == true)
          ? init['method'].toString().trim().toUpperCase()
          : 'GET';
      final headers = <String, String>{};
      final rawHeaders = init['headers'];
      if (rawHeaders is Map) {
        for (final entry in rawHeaders.entries) {
          headers[entry.key.toString()] = entry.value?.toString() ?? '';
        }
      }
      Uint8List? bodyBytes;
      final rawBody = init['body'];
      if (rawBody != null) {
        if (rawBody is String) {
          bodyBytes = Uint8List.fromList(utf8.encode(rawBody));
        } else if (rawBody is Uint8List) {
          bodyBytes = rawBody;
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
      return <String, Object?>{
        'ok': resp.ok,
        'status': resp.status,
        'statusText': resp.statusText,
        'url': resp.url,
        'headers': Map<String, Object?>.from(resp.headers),
        'text': ScriptingHostFunction.async((_) async => resp.bodyText),
        'json': ScriptingHostFunction.async((_) async => jsonDecode(resp.bodyText)),
        'bytes': ScriptingHostFunction.async((_) async => resp.bodyBytes.toList()),
        'data': ScriptingHostFunction.async((_) async => _makeDataObject(resp.bodyBytes)),
      };
    });
  }

  // ---------------------------------------------------------------------------
  // 4. Pasteboard / Clipboard
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildPasteboardApi() {
    return <String, Object?>{
      'getString': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '读取系统剪贴板文本');
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return data?.text ?? '';
      }),
      'setString': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '写入系统剪贴板');
        final text = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        await Clipboard.setData(ClipboardData(text: text));
        return true;
      }),
      'hasStrings': ScriptingHostFunction.async((_) async {
        await _requirePermission(GbMiniAppPermission.clipboard, reason: '检测剪贴板内容');
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return (data?.text ?? '').isNotEmpty;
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
        final id = (opts['id'] ?? opts['identifier'] ?? 'gb-miniapp-${package.id}-${DateTime.now().millisecondsSinceEpoch}').toString();
        final delaySec = (opts['delaySeconds'] as num?)?.toDouble() ??
            (opts['seconds'] as num?)?.toDouble() ??
            0;
        Future<void> dispatch() async {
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
          Timer(Duration(milliseconds: (delaySec * 1000).round()), () {
            unawaited(dispatch());
          });
        } else {
          await dispatch();
        }
        return id;
      }),
      'cancel': ScriptingHostFunction.async((args) async {
        final id = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (id.isNotEmpty) {
          await GrassBagNativeBridge.instance.cancelAlertNotification(id);
        }
        return true;
      }),
      'cancelAll': ScriptingHostFunction.async((_) async => true),
    };
  }

  // ---------------------------------------------------------------------------
  // 7. Device
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildDeviceApi() {
    final ctx = _ctx;
    final mq = ctx != null ? MediaQuery.maybeOf(ctx) : null;
    final size = mq?.size ?? const Size(390, 844);
    final dpr = mq?.devicePixelRatio ?? 2.0;
    final brightness =
        ctx != null ? Theme.of(ctx).brightness : Brightness.dark;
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
    return <String, Object?>{
      'systemName': platformName,
      'platform': platformName.toLowerCase(),
      'systemVersion': 'GrassBag Runtime v$kGbUiProtocolVersion',
      'model': '$platformName Device',
      'name': 'GrassBag ($platformName)',
      'colorScheme': brightness == Brightness.dark ? 'dark' : 'light',
      'isDarkMode': brightness == Brightness.dark,
      'screen': <String, Object?>{
        'width': size.width,
        'height': size.height,
        'scale': dpr,
      },
      'isLowPowerModeEnabled': false,
      'locale': 'zh-CN',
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
        if (ctx == null || actions.isEmpty) return -1;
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
        return chosen ?? -1;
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
      'length': bytes.length,
      'toRawString': ScriptingHostFunction.sync(
        (_) => utf8.decode(bytes, allowMalformed: true),
      ),
      'toBase64String': ScriptingHostFunction.sync((_) => base64Encode(bytes)),
      'toHexString': ScriptingHostFunction.sync((_) => _bytesToHex(bytes)),
      'toBytes': ScriptingHostFunction.sync((_) => bytes.toList()),
    };
  }

  Map<String, Object?> _buildDataApi() {
    return <String, Object?>{
      'fromString': ScriptingHostFunction.sync((args) {
        final s = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _makeDataObject(Uint8List.fromList(utf8.encode(s)));
      }),
      'fromBase64String': ScriptingHostFunction.sync((args) {
        final s = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return _makeDataObject(base64Decode(s));
      }),
      'fromBytes': ScriptingHostFunction.sync((args) {
        return _makeDataObject(_coerceBytes(args.isNotEmpty ? args[0] : null));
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
          await Clipboard.setData(ClipboardData(text: text));
          _emitToast('已复制到剪贴板以便分享', ToastTone.ok);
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
    };
  }

  Map<String, Object?> _buildKeychainApi() {
    String scoped(String key) => 'gb_miniapp_${package.id}_$key';
    return <String, Object?>{
      'get': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.keychain, reason: '读取加密钥匙串');
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (k.isEmpty) return null;
        return GrassBagNativeBridge.instance.getSecret(scoped(k));
      }),
      'set': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.keychain, reason: '写入加密钥匙串');
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final v = args.length > 1 ? args[1]?.toString() ?? '' : '';
        if (k.isEmpty) return false;
        await GrassBagNativeBridge.instance.putSecret(scoped(k), v);
        return true;
      }),
      'remove': ScriptingHostFunction.async((args) async {
        await _requirePermission(GbMiniAppPermission.keychain, reason: '移除钥匙串凭据');
        final k = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (k.isEmpty) return false;
        await GrassBagNativeBridge.instance.deleteSecret(scoped(k));
        return true;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 11. Script / Navigation / Widget (Core Scripting Lifecycle APIs)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildScriptApi(ScriptingEngine engine) {
    return <String, Object?>{
      'name': package.name,
      'id': package.id,
      'version': package.version,
      'directory': sandbox.rootPath,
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
      'supports': ScriptingHostFunction.sync((args) {
        final cap = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return GbMiniAppPermission.fromId(cap) != null;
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
        if (raw is Map && raw['element'] is ScriptingVNode) {
          final sheet = raw['modalPresentationStyle']?.toString().toLowerCase() == 'sheet' ||
              raw['isSheet'] == true ||
              raw['asSheet'] == true;
          return engine.presentElement(
            raw['element'] as ScriptingVNode,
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
    return <String, Object?>{
      'present': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0] : null;
        if (raw is ScriptingVNode) {
          engine.presentWidget(raw);
        }
        return null;
      }),
      'family': 'systemMedium',
      'reloadAll': ScriptingHostFunction.sync((_) {
        engine.triggerRerender();
        return true;
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // 12. GrassBag Exclusive Superpowers SDK (`GrassBag` & `gb`)
  // ---------------------------------------------------------------------------
  Map<String, Object?> _buildGrassBagSuperpowersApi(ScriptingEngine engine) {
    return <String, Object?>{
      'version': '2.0.0',
      'protocolVersion': kGbUiProtocolVersion,

      // GrassBag.ai — Talk to DSH AI, list sessions, inspect active model!
      'ai': <String, Object?>{
        'sendToChat': ScriptingHostFunction.async((args) async {
          await _requirePermission(GbMiniAppPermission.ai, reason: '向 GrassBag AI 对话发送指令');
          final prompt = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
          if (prompt.isEmpty) return false;
          if (onSendPrompt != null) {
            await onSendPrompt!(prompt);
            return true;
          }
          final appState = readAppState?.call();
          final appCtrl = readAppController?.call();
          if (appCtrl != null && appState?.connectionPhase == ConnectionPhase.connected) {
            unawaited(appCtrl.sendPrompt(prompt));
            _emitToast('已派发至 GrassBag AI 对话', ToastTone.ok);
            return true;
          }
          await Clipboard.setData(ClipboardData(text: prompt));
          _emitToast('当前主机离线，AI 指令已复制到剪贴板', ToastTone.info);
          return false;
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
          await _requirePermission(GbMiniAppPermission.automation, reason: '读取 DSH 定时任务');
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
              'platform': defaultTargetPlatform.name,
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
}) _parseDialogArgs(List<Object?> args, {required String defaultTitle}) {
  if (args.isNotEmpty && args[0] is Map) {
    final m = Map<String, Object?>.from(args[0] as Map);
    return (
      title: (m['title']?.toString().trim().isNotEmpty == true)
          ? m['title'].toString().trim()
          : defaultTitle,
      message: (m['message'] ?? m['subtitle'] ?? '').toString(),
      confirmLabel: m['confirmLabel']?.toString() ?? m['okLabel']?.toString(),
      cancelLabel: m['cancelLabel']?.toString(),
      placeholder: m['placeholder']?.toString(),
      defaultValue: m['defaultValue']?.toString() ?? m['value']?.toString(),
      destructive: m['destructive'] == true,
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
