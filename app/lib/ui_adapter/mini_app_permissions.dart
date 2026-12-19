import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import 'mini_app_home.dart';
import 'ui_protocol.dart';

enum GbPermissionRisk { low, medium, high }

enum GbPermissionGrant { ask, granted, denied }

/// Complete granular capability & permission matrix for GrassBag Mini-Apps & Scripting scripts.
/// Covers ALL standard iOS Scripting capabilities PLUS GrassBag exclusive AI/Host/Phone superpowers.
enum GbMiniAppPermission {
  storage(
    id: 'storage',
    label: '本地键值存储',
    description: '读写当前小程序隔离沙盒内的 Storage 持久化数据',
    icon: CupertinoIcons.tray_full,
    risk: GbPermissionRisk.low,
    autoGrantByDefault: true,
  ),
  haptics(
    id: 'haptics',
    label: '触感反馈',
    description: '触发轻触、震动与选择反馈（HapticFeedback）',
    icon: CupertinoIcons.waveform,
    risk: GbPermissionRisk.low,
    autoGrantByDefault: true,
  ),
  device(
    id: 'device',
    label: '设备与外观信息',
    description: '读取屏幕尺寸、平台、深浅色模式与低电量状态',
    icon: CupertinoIcons.device_phone_portrait,
    risk: GbPermissionRisk.low,
    autoGrantByDefault: true,
  ),
  network(
    id: 'network',
    label: '网络请求（fetch）',
    description: '发起 HTTP / HTTPS 请求访问外部或局域网 API',
    icon: CupertinoIcons.globe,
    risk: GbPermissionRisk.medium,
  ),
  clipboard(
    id: 'clipboard',
    label: '系统剪贴板',
    description: '读取与写入系统剪贴板内容（Pasteboard / Clipboard）',
    icon: CupertinoIcons.doc_on_clipboard,
    risk: GbPermissionRisk.medium,
  ),
  notifications(
    id: 'notifications',
    label: '系统通知提醒',
    description: '向系统通知栏发送与取消本地提醒通知',
    icon: CupertinoIcons.bell_fill,
    risk: GbPermissionRisk.medium,
    nativeRuntimeTarget: 'notifications',
  ),
  files(
    id: 'files',
    label: '沙盒文件与文档选择',
    description: '在小程序隔离目录读写文件或唤起系统文档选择器',
    icon: CupertinoIcons.folder_fill,
    risk: GbPermissionRisk.medium,
  ),
  media(
    id: 'media',
    label: '相册与图片选择',
    description: '从系统相册选取照片或保存生成图片到相册',
    icon: CupertinoIcons.photo_fill_on_rectangle_fill,
    risk: GbPermissionRisk.medium,
    nativeRuntimeTarget: 'photos',
  ),
  camera(
    id: 'camera',
    label: '相机拍照与扫码',
    description: '调起原生相机拍照或识别图像中的二维码',
    icon: CupertinoIcons.camera_fill,
    risk: GbPermissionRisk.medium,
    nativeRuntimeTarget: 'camera',
  ),
  speech(
    id: 'speech',
    label: '语音朗读与识别',
    description: '使用原生 TTS 朗读文本或调用麦克风进行语音听写',
    icon: CupertinoIcons.mic_fill,
    risk: GbPermissionRisk.medium,
    nativeRuntimeTarget: 'microphone',
  ),
  location(
    id: 'location',
    label: '位置信息（GPS / 定位）',
    description: '获取设备当前经纬度与精度信息（Location）',
    icon: CupertinoIcons.location_fill,
    risk: GbPermissionRisk.medium,
    nativeRuntimeTarget: 'location',
  ),
  browser(
    id: 'browser',
    label: '外部浏览器跳转',
    description: '在系统浏览器 / Safari 中打开网页链接',
    icon: CupertinoIcons.compass_fill,
    risk: GbPermissionRisk.low,
    autoGrantByDefault: true,
  ),
  share(
    id: 'share',
    label: '系统分享面板',
    description: '通过系统原生分享面板导出文本或文件',
    icon: CupertinoIcons.share,
    risk: GbPermissionRisk.low,
    autoGrantByDefault: true,
  ),
  keychain(
    id: 'keychain',
    label: '硬件加密钥匙串',
    description: '读写当前小程序隔离命名空间内的安全凭据（Keychain / Keystore）',
    icon: CupertinoIcons.lock_shield_fill,
    risk: GbPermissionRisk.medium,
  ),
  biometrics(
    id: 'biometrics',
    label: '生物识别验证',
    description: '调起 Face ID / Touch ID / 指纹或设备锁屏验证身份（LocalAuth）',
    icon: CupertinoIcons.lock_circle_fill,
    risk: GbPermissionRisk.medium,
  ),
  calendar(
    id: 'calendar',
    label: '系统日历与提醒',
    description: '读取、创建与管理设备原生系统日历日程与提醒事项（Calendar / Reminder）',
    icon: CupertinoIcons.calendar,
    risk: GbPermissionRisk.medium,
  ),
  contacts(
    id: 'contacts',
    label: '系统通讯录',
    description: '检索与读取设备系统通讯录联系人信息（Contacts）',
    icon: CupertinoIcons.person_2_fill,
    risk: GbPermissionRisk.medium,
  ),
  ai(
    id: 'ai',
    label: 'GrassBag AI 对话与模型',
    description: '读取当前模型/会话列表，或向 GrassBag AI 对话发送指令',
    icon: CupertinoIcons.sparkles,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  agent(
    id: 'agent',
    label: '自主多轮 Agent 引擎',
    description: '运行多轮自主推理 Agent 并在授权范围内回调小程序自定义工具（GrassBag.agent）',
    icon: CupertinoIcons.bolt_circle_fill,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  mcp(
    id: 'mcp',
    label: '宿主 MCP 工具调用',
    description: '高危权限：枚举并调用宿主机已接入的 MCP 外部工具服务（GrassBag.mcp）',
    icon: CupertinoIcons.wrench_fill,
    risk: GbPermissionRisk.high,
    isGrassBagExclusive: true,
  ),
  workspace(
    id: 'workspace',
    label: '工作区文件与 Diff',
    description: '浏览当前工作区目录、读取源码片段与查看 Git 变更',
    icon: CupertinoIcons.doc_text_search,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  workspaceWrite(
    id: 'workspace_write',
    label: '工作区写入与 Git 变更',
    description: '高危权限：向宿主机工作区写入文件、应用补丁或暂存 Git 变更（GrassBag.workspace）',
    icon: CupertinoIcons.pencil_ellipsis_rectangle,
    risk: GbPermissionRisk.high,
    isGrassBagExclusive: true,
  ),
  hostRpc(
    id: 'host_rpc',
    label: '主机遥测与控制',
    description: '读取已连接主机状态、服务能力与调用授权 SDUI 动作',
    icon: CupertinoIcons.desktopcomputer,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  hostExec(
    id: 'host_exec',
    label: '宿主机安全命令执行',
    description: '高危权限：在宿主机工作区执行受控终端命令（GrassBag.host.exec）',
    icon: CupertinoIcons.chevron_left_slash_chevron_right,
    risk: GbPermissionRisk.high,
    isGrassBagExclusive: true,
  ),
  automation(
    id: 'automation',
    label: '定时任务与自动化',
    description: '查看或触发主机定时调度任务（Cron / Schedules）',
    icon: CupertinoIcons.clock_fill,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  mesh(
    id: 'mesh',
    label: '跨设备 Mesh 同步与接力',
    description: '在已配对设备间同步键值状态并发起小程序跨端接力（GrassBag.mesh）',
    icon: CupertinoIcons.arrow_2_circlepath_circle_fill,
    risk: GbPermissionRisk.medium,
    isGrassBagExclusive: true,
  ),
  phoneControl(
    id: 'phone_control',
    label: '本机设备高级控制 / ADB',
    description: '高危权限：查询系统权限状态、ADB/Shizuku 通道、UI 自动化控制与特权命令',
    icon: CupertinoIcons.shield_lefthalf_fill,
    risk: GbPermissionRisk.high,
    isGrassBagExclusive: true,
  );

  const GbMiniAppPermission({
    required this.id,
    required this.label,
    required this.description,
    required this.icon,
    required this.risk,
    this.nativeRuntimeTarget,
    this.autoGrantByDefault = false,
    this.isGrassBagExclusive = false,
  });

  final String id;
  final String label;
  final String description;
  final IconData icon;
  final GbPermissionRisk risk;
  final String? nativeRuntimeTarget;
  final bool autoGrantByDefault;
  final bool isGrassBagExclusive;

  static GbMiniAppPermission? fromId(String raw) {
    final norm = raw.trim().toLowerCase().replaceAll('-', '_');
    for (final p in GbMiniAppPermission.values) {
      if (p.id == norm || p.name.toLowerCase() == norm) return p;
    }
    return switch (norm) {
      'http' || 'internet' || 'fetch' || 'websocket' || 'eventsource' => GbMiniAppPermission.network,
      'pasteboard' => GbMiniAppPermission.clipboard,
      'notification' || 'notify' => GbMiniAppPermission.notifications,
      'file' || 'filemanager' || 'fs' || 'document' => GbMiniAppPermission.files,
      'photo' || 'photos' || 'gallery' || 'vision' || 'ocr' => GbMiniAppPermission.media,
      'mic' || 'microphone' || 'tts' => GbMiniAppPermission.speech,
      'gps' || 'geo' || 'geolocation' => GbMiniAppPermission.location,
      'safari' || 'url' => GbMiniAppPermission.browser,
      'secret' || 'secrets' || 'vault' => GbMiniAppPermission.keychain,
      'localauth' || 'local_auth' || 'biometric' || 'faceid' || 'touchid' => GbMiniAppPermission.biometrics,
      'calendars' || 'reminder' || 'reminders' || 'eventkit' => GbMiniAppPermission.calendar,
      'contact' || 'addressbook' => GbMiniAppPermission.contacts,
      'agent_loop' || 'autonomous_agent' => GbMiniAppPermission.agent,
      'mcp_tools' || 'mcp_call' => GbMiniAppPermission.mcp,
      'workspace_edit' || 'workspace_patch' || 'git' => GbMiniAppPermission.workspaceWrite,
      'host' || 'rpc' || 'dsh' => GbMiniAppPermission.hostRpc,
      'host_command' || 'exec' => GbMiniAppPermission.hostExec,
      'cron' || 'schedule' || 'schedules' => GbMiniAppPermission.automation,
      'handoff' || 'mesh_sync' => GbMiniAppPermission.mesh,
      'phone' || 'adb' || 'shell' || 'terminal' || 'phonecontrol' => GbMiniAppPermission.phoneControl,
      _ => null,
    };
  }
}

/// Manages per-Mini-App permission grants, static capability detection, runtime consent prompts,
/// and OS-level runtime permission forwarding through [GrassBagNativeBridge].
class GbMiniAppPermissionManager extends ChangeNotifier {
  GbMiniAppPermissionManager._();

  static final GbMiniAppPermissionManager instance = GbMiniAppPermissionManager._();

  bool _loaded = false;
  Future<void>? _loadFuture;
  int _loadGeneration = 0;
  Future<void>? _writeTail;
  final Map<String, Map<String, GbPermissionGrant>> _grants = {};
  final Map<String, Set<String>> _sessionOnceGrants = {};
  final Map<String, Future<bool>> _inFlightPrompts = {};

  /// Test-only opt-in for legacy headless tests that exercise medium-risk capabilities
  /// without mounting a UI [BuildContext]. Production default is strictly fail-closed (`false`).
  @visibleForTesting
  bool allowHeadlessMediumRiskForTest = false;

  @visibleForTesting
  Future<Map<String, Map<String, String>>> Function()? loadAllOverrideForTest;

  @visibleForTesting
  Future<String> Function(
    String appId,
    String appName,
    GbMiniAppPermission perm,
    String? reason,
  )? promptOverrideForTest;

  @visibleForTesting
  int get inFlightPromptCount => _inFlightPrompts.length;

  bool get loaded => _loaded;

  Future<void> ensureLoaded({bool force = false}) {
    if (_loaded && !force) return Future<void>.value();
    if (!force && _loadFuture != null) return _loadFuture!;
    final gen = ++_loadGeneration;
    final future = _runLoad(gen, force: force);
    _loadFuture = future;
    return future;
  }

  Future<void> _runLoad(int gen, {required bool force}) async {
    try {
      if (force) {
        while (_writeTail != null) {
          try {
            await _writeTail;
          } catch (_) {}
        }
      }
      final loader = loadAllOverrideForTest ?? GrassBagStorage.instance.loadAllMiniAppPermissions;
      final all = await loader();
      if (gen != _loadGeneration) return;
      _grants.clear();
      for (final entry in all.entries) {
        final appMap = <String, GbPermissionGrant>{};
        for (final p in entry.value.entries) {
          appMap[p.key] = _parseGrant(p.value);
        }
        _grants[entry.key] = appMap;
      }
      _loaded = true;
      notifyListeners();
    } finally {
      if (gen == _loadGeneration) {
        _loadFuture = null;
      }
    }
  }

  Future<void> _enqueueWrite(Future<void> Function() task) {
    final prior = _writeTail;
    Future<void> run() async {
      if (prior != null) {
        try {
          await prior;
        } catch (_) {}
      }
      await task();
    }

    final result = run();
    late final Future<void> tail;
    tail = result.then(
      (_) {
        if (identical(_writeTail, tail)) _writeTail = null;
      },
      onError: (_) {
        if (identical(_writeTail, tail)) _writeTail = null;
      },
    );
    _writeTail = tail;
    return result;
  }

  static GbPermissionGrant _parseGrant(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'granted' || 'allow' || 'true' => GbPermissionGrant.granted,
      'denied' || 'deny' || 'false' => GbPermissionGrant.denied,
      _ => GbPermissionGrant.ask,
    };
  }

  static String _serializeGrant(GbPermissionGrant g) {
    return switch (g) {
      GbPermissionGrant.granted => 'granted',
      GbPermissionGrant.denied => 'denied',
      GbPermissionGrant.ask => 'ask',
    };
  }

  GbPermissionGrant grantState(String appId, GbMiniAppPermission perm) {
    final stored = _grants[appId]?[perm.id];
    if (stored != null) return stored;
    if (perm.autoGrantByDefault) return GbPermissionGrant.granted;
    return GbPermissionGrant.ask;
  }

  bool isEffectiveGranted(String appId, GbMiniAppPermission perm) {
    if (_sessionOnceGrants[appId]?.contains(perm.id) == true) return true;
    return grantState(appId, perm) == GbPermissionGrant.granted;
  }

  Map<String, String> snapshotForApp(String appId) {
    return <String, String>{
      for (final p in GbMiniAppPermission.values)
        p.id: isEffectiveGranted(appId, p)
            ? 'granted'
            : _serializeGrant(grantState(appId, p)),
    };
  }

  Future<void> setGrant(
    String appId,
    GbMiniAppPermission perm,
    GbPermissionGrant grant,
  ) async {
    await ensureLoaded();
    final map = _grants.putIfAbsent(appId, () => <String, GbPermissionGrant>{});
    map[perm.id] = grant;
    if (grant != GbPermissionGrant.granted) {
      _sessionOnceGrants[appId]?.remove(perm.id);
      if (perm == GbMiniAppPermission.storage) {
        await GrassBagNativeBridge.instance.retireMiniAppProgress(MiniAppHome.prefix(appId));
      }
    }
    final snapshot = map.map((k, v) => MapEntry(k, _serializeGrant(v)));
    notifyListeners();
    await _enqueueWrite(
      () => GrassBagStorage.instance.saveMiniAppPermissions(appId, snapshot),
    );
  }

  Future<void> revokeAll(String appId) async {
    await ensureLoaded();
    _grants.remove(appId);
    _sessionOnceGrants.remove(appId);
    notifyListeners();
    await _enqueueWrite(() async {
      await GrassBagNativeBridge.instance.retireMiniAppProgress(MiniAppHome.prefix(appId));
      await GrassBagStorage.instance.clearMiniAppPermissions(appId);
    });
  }

  /// Ensures a permission is granted before executing a sensitive Mini-App / Scripting API.
  ///
  /// - Low-risk permissions auto-grant by default (unless explicitly denied by the user).
  /// - Medium & high-risk permissions prompt the user via a Liquid Glass consent sheet
  ///   offering "允许一次", "始终允许", or "拒绝", and forward OS runtime permissions
  ///   (notifications, camera, microphone, photos) via [GrassBagNativeBridge].
  /// - Concurrent requests for the same `(appId, perm)` deduplicate into a single in-flight
  ///   consent prompt so multiple parallel calls never stack duplicate modal sheets.
  /// - When called without a mounted [BuildContext] (headless or after widget unmount),
  ///   any non-granted (`ask`) permission fails closed (`false`) by default.
  Future<bool> ensurePermission(
    String appId,
    String appName,
    GbMiniAppPermission perm, {
    BuildContext? context,
    String? reason,
  }) async {
    await ensureLoaded();
    final key = '$appId:${perm.id}';
    final inFlight = _inFlightPrompts[key];
    if (inFlight != null) {
      return inFlight;
    }

    if (_sessionOnceGrants[appId]?.contains(perm.id) == true) return true;
    final current = grantState(appId, perm);
    if (current == GbPermissionGrant.granted) {
      await _maybeRequestNativeOsPermission(perm);
      return true;
    }
    if (current == GbPermissionGrant.denied) return false;

    if (context == null || !context.mounted) {
      if (allowHeadlessMediumRiskForTest && perm.risk != GbPermissionRisk.high) {
        return true;
      }
      return false;
    }

    final promptFuture = _promptAndApplyPermission(
      appId: appId,
      appName: appName,
      perm: perm,
      context: context,
      reason: reason,
    );
    _inFlightPrompts[key] = promptFuture;
    try {
      return await promptFuture;
    } finally {
      if (identical(_inFlightPrompts[key], promptFuture)) {
        _inFlightPrompts.remove(key);
      }
    }
  }

  Future<bool> _promptAndApplyPermission({
    required String appId,
    required String appName,
    required GbMiniAppPermission perm,
    required BuildContext context,
    String? reason,
  }) async {
    final override = promptOverrideForTest;
    final String choice;
    if (override != null) {
      choice = await override(appId, appName, perm, reason);
    } else {
      choice = await _showPermissionPromptDialog(
        context,
        appName: appName,
        perm: perm,
        reason: reason,
      );
    }
    if (choice == 'always') {
      await setGrant(appId, perm, GbPermissionGrant.granted);
      await _maybeRequestNativeOsPermission(perm);
      return true;
    }
    if (choice == 'once') {
      _sessionOnceGrants.putIfAbsent(appId, () => <String>{}).add(perm.id);
      await _maybeRequestNativeOsPermission(perm);
      return true;
    }
    if (choice == 'deny_always') {
      await setGrant(appId, perm, GbPermissionGrant.denied);
    }
    return false;
  }

  Future<void> _maybeRequestNativeOsPermission(GbMiniAppPermission perm) async {
    final target = perm.nativeRuntimeTarget;
    if (target == null || !GrassBagNativeBridge.instance.hasNativeChannel) return;
    try {
      await GrassBagNativeBridge.instance.requestRuntimePermission(target);
    } catch (_) {}
  }

  Future<String> _showPermissionPromptDialog(
    BuildContext context, {
    required String appName,
    required GbMiniAppPermission perm,
    String? reason,
  }) async {
    final result = await showGrassBagSheet<String>(
      context,
      title: '「$appName」请求权限',
      subtitle: perm.label,
      icon: perm.icon,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final riskColor = switch (perm.risk) {
          GbPermissionRisk.high => t.err,
          GbPermissionRisk.medium => t.warn,
          GbPermissionRisk.low => t.ok,
        };
        final riskText = switch (perm.risk) {
          GbPermissionRisk.high => '高危特权',
          GbPermissionRisk.medium => '敏感能力',
          GbPermissionRisk.low => '常规能力',
        };
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagSheetSection(
              padding: const EdgeInsets.all(14),
              children: [
                Row(
                  children: [
                    GrassBagSquircleIcon(
                      icon: perm.icon,
                      color: riskColor,
                      size: 38,
                      iconSize: 19,
                      filled: true,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  perm.label,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: t.text,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: ShapeDecoration(
                                  color: riskColor.withValues(alpha: 0.14),
                                  shape: const StadiumBorder(),
                                ),
                                child: Text(
                                  riskText,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: riskColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            reason != null && reason.trim().isNotEmpty
                                ? '${perm.description}\n用途：$reason'
                                : perm.description,
                            style: TextStyle(fontSize: 12.5, height: 1.42, color: t.text2),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '仅本次允许',
                    height: 42,
                    tier: GrassBagGlassTier.liquid,
                    onTap: () => Navigator.of(sheetCtx).pop('once'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: '始终允许',
                    height: 42,
                    tier: GrassBagGlassTier.liquid,
                    onTap: () => Navigator.of(sheetCtx).pop('always'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              label: '拒绝此权限',
              height: 38,
              tier: GrassBagGlassTier.liquid,
              onTap: () => Navigator.of(sheetCtx).pop('deny_always'),
            ),
          ],
        );
      },
    );
    return result ?? 'cancel';
  }

  /// Statically analyzes Scripting TSX/JS source files + declared permissions to compute
  /// the complete permission manifest shown in Mini-App Hub & Studio IDE.
  static List<GbMiniAppPermission> detectPermissions(GbMiniAppPackage pkg) {
    final found = <GbMiniAppPermission>{};
    for (final raw in pkg.permissions) {
      final p = GbMiniAppPermission.fromId(raw);
      if (p != null) found.add(p);
    }
    final combined = pkg.files.entries
        .where((e) =>
            RegExp(r'\.(?:[jt]sx?|[mc]js|json)$', caseSensitive: false).hasMatch(e.key) &&
            !e.value.startsWith('data:'))
        .map((e) => e.value)
        .join('\n');
    if (combined.isNotEmpty) {
      void match(RegExp re, GbMiniAppPermission perm) {
        if (re.hasMatch(combined)) found.add(perm);
      }

      match(RegExp(r'\bStorage\b'), GbMiniAppPermission.storage);
      match(RegExp(r'\bHapticFeedback\b|\bhaptic\b'), GbMiniAppPermission.haptics);
      match(RegExp(r'\bDevice\b'), GbMiniAppPermission.device);
      match(RegExp(r'\b(fetch|Network|WebSocket|EventSource|SSHClient|WebScraper)\b'),
          GbMiniAppPermission.network);
      match(RegExp(r'\b(Pasteboard|Clipboard)\b'), GbMiniAppPermission.clipboard);
      match(RegExp(r'\bNotification\b'), GbMiniAppPermission.notifications);
      match(RegExp(r'\b(FileManager|DocumentPicker)\b'), GbMiniAppPermission.files);
      match(RegExp(r'\b(Photo|Photos|Vision)\b'), GbMiniAppPermission.media);
      match(RegExp(r'\bCamera\b'), GbMiniAppPermission.camera);
      match(RegExp(r'\bSpeech\b'), GbMiniAppPermission.speech);
      match(RegExp(r'\bLocation\.'), GbMiniAppPermission.location);
      match(RegExp(r'\b(Safari|Browser)\b'), GbMiniAppPermission.browser);
      match(RegExp(r'\bShareSheet\b'), GbMiniAppPermission.share);
      match(RegExp(r'\bKeychain\b'), GbMiniAppPermission.keychain);
      match(RegExp(r'\bLocalAuth\b'), GbMiniAppPermission.biometrics);
      match(RegExp(r'\b(Calendar|Reminder|Reminders)\b'), GbMiniAppPermission.calendar);
      match(RegExp(r'\b(Contacts|Contact)\b'), GbMiniAppPermission.contacts);
      match(RegExp(r'\b(GrassBag|gb)\.ai\b'), GbMiniAppPermission.ai);
      match(RegExp(r'\b(GrassBag|gb)\.agent\b'), GbMiniAppPermission.agent);
      match(RegExp(r'\b(GrassBag|gb)\.mcp\b'), GbMiniAppPermission.mcp);
      match(RegExp(r'\b(GrassBag|gb)\.workspace\b'), GbMiniAppPermission.workspace);
      match(RegExp(r'\b(GrassBag|gb)\.workspace\.(writeFile|applyPatch|git)\b'),
          GbMiniAppPermission.workspaceWrite);
      match(RegExp(r'\b(GrassBag|gb)\.host\b'), GbMiniAppPermission.hostRpc);
      match(RegExp(r'\b(GrassBag|gb)\.host\.exec\b'), GbMiniAppPermission.hostExec);
      match(RegExp(r'\b(GrassBag|gb)\.cron\b'), GbMiniAppPermission.automation);
      match(RegExp(r'\b(GrassBag|gb)\.mesh\b'), GbMiniAppPermission.mesh);
      match(RegExp(r'\b(GrassBag|gb)\.(phone|phoneControl)\b'), GbMiniAppPermission.phoneControl);
    }
    return found.toList(growable: false);
  }

  void resetForTest() {
    _loadGeneration++;
    _loadFuture = null;
    _writeTail = null;
    _loaded = false;
    _grants.clear();
    _sessionOnceGrants.clear();
    _inFlightPrompts.clear();
    allowHeadlessMediumRiskForTest = false;
    loadAllOverrideForTest = null;
    promptOverrideForTest = null;
  }
}

/// Interactive Liquid Glass permissions management sheet for any Mini-App or Scripting script.
Future<void> showMiniAppPermissionsSheet(
  BuildContext context,
  GbMiniAppPackage pkg, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) async {
  final mgr = GbMiniAppPermissionManager.instance;
  await mgr.ensureLoaded();
  if (!context.mounted) return;

  final detected = GbMiniAppPermissionManager.detectPermissions(pkg).toSet();
  final ordered = <GbMiniAppPermission>[
    ...detected,
    for (final p in GbMiniAppPermission.values)
      if (!detected.contains(p)) p,
  ];

  await showGrassBagSheet<void>(
    context,
    title: '权限与能力管理',
    subtitle: '${pkg.name} · 检测到 ${detected.length} 项声明/调用权限',
    icon: CupertinoIcons.lock_shield_fill,
    bodyBuilder: (sheetCtx) {
      final t = GrassBagTokens.of(sheetCtx);
      return ListenableBuilder(
        listenable: mgr,
        builder: (ctx, _) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (GrassBagNativeBridge.instance.hasNativeChannel)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: GrassBagSecondaryGlassButton(
                    label: '打开系统应用权限设置',
                    icon: CupertinoIcons.gear,
                    height: 36,
                    tier: tier,
                    onTap: () => unawaited(
                      GrassBagNativeBridge.instance.openPermissionSettings('app_details'),
                    ),
                  ),
                ),
              GrassBagSheetSection(
                dividerIndent: 52,
                children: [
                  for (final perm in ordered)
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: perm.icon,
                        color: perm.risk == GbPermissionRisk.high
                            ? t.err
                            : (perm.isGrassBagExclusive ? t.dusk : t.primary),
                        size: 32,
                        iconSize: 15,
                      ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              perm.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (detected.contains(perm)) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                              decoration: ShapeDecoration(
                                color: t.primarySoft,
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                '已声明',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ),
                          ],
                          if (perm.isGrassBagExclusive) ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                              decoration: ShapeDecoration(
                                color: t.dusk.withValues(alpha: 0.14),
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                'GrassBag 扩展',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: t.dusk,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        perm.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: GrassBagGlassSwitch(
                        value: mgr.isEffectiveGranted(pkg.id, perm),
                        tier: tier,
                        activeColor: perm.risk == GbPermissionRisk.high ? t.err : t.primary,
                        onChanged: (next) => unawaited(
                          mgr.setGrant(
                            pkg.id,
                            perm,
                            next ? GbPermissionGrant.granted : GbPermissionGrant.denied,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              GrassBagSecondaryGlassButton(
                label: '重置为默认询问策略',
                icon: CupertinoIcons.arrow_counterclockwise,
                height: 36,
                tier: tier,
                onTap: () => unawaited(mgr.revokeAll(pkg.id)),
              ),
            ],
          );
        },
      );
    },
  );
}
