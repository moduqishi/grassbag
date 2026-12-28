import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven Apple Liquid Glass Multi-Channel Gateway & Persistent Group
/// Chats Hub (`capabilities.messagingGateway || capabilities.groupChats`).
///
/// Three segments:
/// 0. 消息平台 — 21-platform status grid, config sheet, connectivity test & QR/Bot onboarding
/// 1. 配对与 Webhooks — pending pairing approvals with badge + global & per-hook toggles
/// 2. 常驻群聊 — persistent multi-agent (cross-host) group rooms with incremental logs,
///    `@mention` composer, inline command approval cards, and continue/stop/retry controls.
class GatewayCenterPage extends ConsumerStatefulWidget {
  const GatewayCenterPage({
    super.key,
    this.initialTabIndex = 0,
    this.initialRoomId,
    this.gatewayPortOverride,
  });

  final int initialTabIndex;
  final String? initialRoomId;
  final KernelGatewayPort? gatewayPortOverride;

  @override
  ConsumerState<GatewayCenterPage> createState() => _GatewayCenterPageState();
}

class _GatewayCenterPageState extends ConsumerState<GatewayCenterPage> {
  late int _tabIndex;
  int _tabDirection = 1;

  bool _loading = true;
  String? _loadError;
  String _platformFilter = 'all'; // all | connected | pending | disabled
  String _platformsSignature = '';

  List<KernelMessagingPlatform> _platforms = const <KernelMessagingPlatform>[];
  KernelPairingSnapshot _pairings = const KernelPairingSnapshot();
  bool _webhooksGlobalEnabled = false;
  List<KernelWebhookEntry> _webhooks = const <KernelWebhookEntry>[];
  List<KernelGroupChatSummary> _groups = const <KernelGroupChatSummary>[];

  // Active group room detail state
  String? _activeRoomId;
  bool _loadingRoom = false;
  KernelGroupChatState? _activeRoomState;
  List<KernelGroupMessage> _roomMessages = const <KernelGroupMessage>[];
  int _roomLastSeq = 0;
  final TextEditingController _groupInputCtrl = TextEditingController();

  final Set<String> _busyKeys = <String>{};

  @override
  void initState() {
    super.initState();
    _tabIndex = widget.initialTabIndex.clamp(0, 2);
    _activeRoomId = widget.initialRoomId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _groupInputCtrl.dispose();
    super.dispose();
  }

  KernelGatewayPort? _resolvePort() =>
      widget.gatewayPortOverride ?? ref.read(appProvider.notifier).gatewayPort;

  Future<void> _loadAll({bool silent = false}) async {
    final port = _resolvePort();
    if (port == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port
            .listPlatforms()
            .catchError((_) => const <KernelMessagingPlatform>[]),
        port.getPlatformsSignature().catchError((_) => ''),
        port.loadPairings().catchError((_) => const KernelPairingSnapshot()),
        port.listWebhooks().catchError(
              (_) => (
                globalEnabled: false,
                webhooks: const <KernelWebhookEntry>[],
              ),
            ),
        port
            .listGroupChats(includeAll: true)
            .catchError((_) => const <KernelGroupChatSummary>[]),
      ]);
      if (!mounted) return;
      final platforms = results[0] as List<KernelMessagingPlatform>;
      final signature = results[1] as String;
      final pairings = results[2] as KernelPairingSnapshot;
      final webhooksRes =
          results[3] as ({bool globalEnabled, List<KernelWebhookEntry> webhooks});
      final groups = results[4] as List<KernelGroupChatSummary>;

      setState(() {
        _platforms = platforms;
        _platformsSignature = signature;
        _pairings = pairings;
        _webhooksGlobalEnabled = webhooksRes.globalEnabled;
        _webhooks = webhooksRes.webhooks;
        _groups = groups;
        _loading = false;
        _loadError = null;
      });
      ref
          .read(appProvider.notifier)
          .setPendingPairingCount(pairings.pending.length);

      if (_activeRoomId != null && _activeRoomId!.isNotEmpty) {
        await _openGroupRoom(_activeRoomId!, resetLog: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _openGroupRoom(String roomId, {bool resetLog = false}) async {
    final port = _resolvePort();
    if (port == null) return;
    if (mounted) {
      setState(() {
        _activeRoomId = roomId;
        _loadingRoom = true;
        if (resetLog) {
          _roomMessages = const <KernelGroupMessage>[];
          _roomLastSeq = 0;
        }
      });
    }
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port.loadGroupState(roomId),
        port.loadGroupLog(
          roomId,
          sinceSeq: resetLog ? null : (_roomLastSeq > 0 ? _roomLastSeq : null),
        ),
      ]);
      if (!mounted || _activeRoomId != roomId) return;
      final roomState = results[0] as KernelGroupChatState;
      final logRes =
          results[1] as ({List<KernelGroupMessage> messages, int lastSeq});

      final merged = resetLog
          ? logRes.messages
          : <KernelGroupMessage>[
              ..._roomMessages,
              for (final m in logRes.messages)
                if (!_roomMessages.any((old) => old.seq == m.seq)) m,
            ];

      setState(() {
        _activeRoomState = roomState;
        _roomMessages = merged;
        _roomLastSeq = logRes.lastSeq > roomState.lastSeq
            ? logRes.lastSeq
            : roomState.lastSeq;
        _loadingRoom = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingRoom = false);
      ref.read(appProvider.notifier).showToast('加载群聊失败：$e', tone: ToastTone.error);
    }
  }

  // ---------------------------------------------------------------------------
  // Platform Config, Connectivity Test & Onboarding Sheet
  // ---------------------------------------------------------------------------

  Future<void> _openPlatformSheet(KernelMessagingPlatform platform) async {
    final port = _resolvePort();
    if (port == null) return;

    final fields = platform.fields.isNotEmpty
        ? platform.fields
        : _defaultFieldsForPlatform(platform.id);
    final controllers = <String, TextEditingController>{
      for (final f in fields)
        f.key: TextEditingController(
          text: (platform.config[f.key] ?? '').toString(),
        ),
    };
    var enabled = platform.enabled;
    var saving = false;
    var testing = false;
    KernelPlatformTestResult? testResult;
    KernelPlatformOnboardingSession? onboarding;
    var onboardingBusy = false;

    await showGrassBagSheet<void>(
      context,
      title: platform.displayName,
      subtitle: '${platform.category} · ${platform.description}',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GrassBagFresnelGlassSurface(
                  borderRadius: 16,
                  elevated: false,
                  paintTopSheen: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '启用 ${platform.displayName} 渠道',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              platform.connected
                                  ? '当前在线 · ${platform.statusDetail.isNotEmpty ? platform.statusDetail : '已连通'}'
                                  : '保存凭据并开启后将由网关常驻接入',
                              style: TextStyle(fontSize: 11.5, color: t.text3),
                            ),
                          ],
                        ),
                      ),
                      GrassBagGlassSwitch(
                        value: enabled,
                        tier: tier,
                        activeColor: t.primary,
                        onChanged: (v) => setSheetState(() => enabled = v),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                for (final f in fields) ...[
                  Text(
                    f.label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2,
                    ),
                  ),
                  const SizedBox(height: 6),
                  GrassBagTextField(
                    controller: controllers[f.key]!,
                    insideGlass: true,
                    obscureText: f.secret,
                    monospace: f.secret || f.key.contains('url'),
                    placeholder:
                        f.placeholder.isNotEmpty ? f.placeholder : f.key,
                    fontSize: 13.5,
                  ),
                  const SizedBox(height: 10),
                ],
                if (platform.supportsOnboarding) ...[
                  GrassBagFresnelGlassSurface(
                    borderRadius: 16,
                    elevated: false,
                    paintTopSheen: false,
                    tintColor: t.primarySoft.withValues(
                      alpha: t.isDark ? 0.16 : 0.48,
                    ),
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              platform.onboardingKind == 'qr'
                                  ? CupertinoIcons.qrcode
                                  : CupertinoIcons.sparkles,
                              size: 16,
                              color: t.primary,
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                platform.onboardingKind == 'qr'
                                    ? '扫码配对引导（二维码 / 配对码）'
                                    : '交互式 Bot 接入引导',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                            ),
                            if (onboarding == null)
                              GrassBagSecondaryGlassButton(
                                label: onboardingBusy ? '启动中…' : '开始引导',
                                height: 30,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                tier: tier,
                                insideGlass: true,
                                enabled: !onboardingBusy,
                                onTap: () async {
                                  setSheetState(() => onboardingBusy = true);
                                  try {
                                    final sess =
                                        await port.startPlatformOnboarding(
                                      platform.id,
                                    );
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() {
                                      onboarding = sess;
                                      onboardingBusy = false;
                                    });
                                  } catch (e) {
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() => onboardingBusy = false);
                                    ref
                                        .read(appProvider.notifier)
                                        .showToast('启动引导失败：$e',
                                            tone: ToastTone.error);
                                  }
                                },
                              ),
                          ],
                        ),
                        if (onboarding != null) ...[
                          const SizedBox(height: 10),
                          if (onboarding!.instructions.isNotEmpty)
                            Text(
                              onboarding!.instructions,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.4,
                                color: t.text2,
                              ),
                            ),
                          if (onboarding!.qrImageBase64.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            Center(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: Image.memory(
                                  base64Decode(onboarding!.qrImageBase64),
                                  width: 148,
                                  height: 148,
                                  fit: BoxFit.contain,
                                ),
                              ),
                            ),
                          ] else if (onboarding!.qrPayload.isNotEmpty ||
                              onboarding!.pairingCode.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: t.fill1,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    CupertinoIcons.qrcode_viewfinder,
                                    size: 18,
                                    color: t.primary,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      onboarding!.pairingCode.isNotEmpty
                                          ? '配对码：${onboarding!.pairingCode}'
                                          : onboarding!.qrPayload,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.text,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              GrassBagSecondaryGlassButton(
                                label: '刷新状态',
                                height: 32,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                tier: tier,
                                insideGlass: true,
                                enabled: !onboardingBusy,
                                onTap: () async {
                                  setSheetState(() => onboardingBusy = true);
                                  try {
                                    final next =
                                        await port.pollPlatformOnboarding(
                                      onboarding!.id,
                                    );
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() {
                                      onboarding = next;
                                      onboardingBusy = false;
                                    });
                                  } catch (e) {
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() => onboardingBusy = false);
                                  }
                                },
                              ),
                              GrassBagPrimaryGlassButton(
                                label: '应用接入',
                                icon: CupertinoIcons.checkmark_alt,
                                height: 32,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                tier: tier,
                                insideGlass: true,
                                enabled: !onboardingBusy,
                                onTap: () async {
                                  setSheetState(() => onboardingBusy = true);
                                  try {
                                    final applied =
                                        await port.applyPlatformOnboarding(
                                      onboarding!.id,
                                    );
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() {
                                      onboarding = applied;
                                      onboardingBusy = false;
                                      enabled = true;
                                    });
                                    ref.read(appProvider.notifier).showToast(
                                          '${platform.displayName} 引导已应用',
                                          tone: ToastTone.ok,
                                        );
                                    unawaited(_loadAll(silent: true));
                                  } catch (e) {
                                    if (!sheetCtx.mounted) return;
                                    setSheetState(() => onboardingBusy = false);
                                    ref
                                        .read(appProvider.notifier)
                                        .showToast('应用引导失败：$e',
                                            tone: ToastTone.error);
                                  }
                                },
                              ),
                              GrassBagSecondaryGlassButton(
                                label: '取消引导',
                                height: 32,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                tier: tier,
                                insideGlass: true,
                                enabled: !onboardingBusy,
                                onTap: () async {
                                  final oid = onboarding!.id;
                                  setSheetState(() => onboardingBusy = true);
                                  try {
                                    await port.cancelPlatformOnboarding(oid);
                                  } catch (_) {}
                                  if (!sheetCtx.mounted) return;
                                  setSheetState(() {
                                    onboarding = null;
                                    onboardingBusy = false;
                                  });
                                },
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (testResult != null) ...[
                  GrassBagStatusBanner(
                    tone: testResult!.ok
                        ? GrassBagBannerTone.ok
                        : GrassBagBannerTone.error,
                    icon: testResult!.ok
                        ? CupertinoIcons.checkmark_seal_fill
                        : CupertinoIcons.exclamationmark_triangle_fill,
                    title: testResult!.ok ? '连通测试通过' : '连通测试失败',
                    message: [
                      testResult!.message,
                      if (testResult!.botIdentity.isNotEmpty)
                        '账号：${testResult!.botIdentity}',
                      if (testResult!.latencyMs != null)
                        '${testResult!.latencyMs}ms',
                    ].join(' · '),
                    borderRadius: 14,
                  ),
                  const SizedBox(height: 12),
                ],
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: testing ? '测试中…' : '连通测试',
                        icon: CupertinoIcons.bolt_fill,
                        tier: tier,
                        insideGlass: true,
                        enabled: !testing && !saving,
                        onTap: () async {
                          setSheetState(() => testing = true);
                          try {
                            final res = await port.testPlatform(platform.id);
                            if (!sheetCtx.mounted) return;
                            setSheetState(() {
                              testResult = res;
                              testing = false;
                            });
                          } catch (e) {
                            if (!sheetCtx.mounted) return;
                            setSheetState(() {
                              testResult = KernelPlatformTestResult(
                                ok: false,
                                message: e.toString(),
                              );
                              testing = false;
                            });
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GrassBagPrimaryGlassButton(
                        label: saving ? '保存中…' : '保存配置',
                        icon: CupertinoIcons.checkmark_alt,
                        tier: tier,
                        insideGlass: true,
                        enabled: !saving,
                        onTap: () async {
                          setSheetState(() => saving = true);
                          final payload = <String, dynamic>{
                            'enabled': enabled,
                            for (final entry in controllers.entries)
                              if (entry.value.text.trim().isNotEmpty)
                                entry.key: entry.value.text.trim(),
                          };
                          try {
                            await port.savePlatformConfig(platform.id, payload);
                            if (!sheetCtx.mounted) return;
                            Navigator.of(sheetCtx).pop();
                            if (mounted) {
                              ref.read(appProvider.notifier).showToast(
                                    '已保存 ${platform.displayName} 配置',
                                    tone: ToastTone.ok,
                                  );
                              unawaited(_loadAll(silent: true));
                            }
                          } catch (e) {
                            if (!sheetCtx.mounted) return;
                            setSheetState(() => saving = false);
                            ref
                                .read(appProvider.notifier)
                                .showToast('保存配置失败：$e', tone: ToastTone.error);
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );

    for (final c in controllers.values) {
      c.dispose();
    }
  }

  List<KernelMessagingPlatformField> _defaultFieldsForPlatform(
    String platformId,
  ) {
    return switch (platformId) {
      'telegram' => const [
          KernelMessagingPlatformField(
            key: 'bot_token',
            label: 'Bot Token',
            secret: true,
            placeholder: '123456:ABC-DEF...',
          ),
          KernelMessagingPlatformField(
            key: 'allowed_users',
            label: '允许访问用户 ID（逗号分隔）',
            placeholder: '例如 10023456',
          ),
        ],
      'discord' => const [
          KernelMessagingPlatformField(
            key: 'bot_token',
            label: 'Discord Bot Token',
            secret: true,
            placeholder: '输入应用 Bot Token',
          ),
          KernelMessagingPlatformField(
            key: 'guild_id',
            label: '服务器 Guild ID（可选）',
            placeholder: '留空允许全部已邀请服务器',
          ),
        ],
      'slack' => const [
          KernelMessagingPlatformField(
            key: 'bot_token',
            label: 'Bot OAuth Token (xoxb-...)',
            secret: true,
            placeholder: 'xoxb-...',
          ),
          KernelMessagingPlatformField(
            key: 'app_token',
            label: 'App-Level Token (xapp-...)',
            secret: true,
            placeholder: 'xapp-...',
          ),
        ],
      'matrix' => const [
          KernelMessagingPlatformField(
            key: 'homeserver_url',
            label: 'Homeserver 地址',
            placeholder: 'https://matrix.example.org',
          ),
          KernelMessagingPlatformField(
            key: 'access_token',
            label: 'Access Token',
            secret: true,
            placeholder: 'syt_...',
          ),
        ],
      'email' => const [
          KernelMessagingPlatformField(
            key: 'imap_host',
            label: 'IMAP 服务器',
            placeholder: 'imap.example.com',
          ),
          KernelMessagingPlatformField(
            key: 'smtp_host',
            label: 'SMTP 服务器',
            placeholder: 'smtp.example.com',
          ),
          KernelMessagingPlatformField(
            key: 'password',
            label: '应用专用密码',
            secret: true,
            placeholder: '输入授权码',
          ),
        ],
      _ => const [
          KernelMessagingPlatformField(
            key: 'token',
            label: '访问令牌 / 凭据',
            secret: true,
            placeholder: '输入平台 Token 或密钥',
          ),
          KernelMessagingPlatformField(
            key: 'endpoint',
            label: '服务端点（可选）',
            placeholder: 'https://...',
          ),
        ],
    };
  }

  // ---------------------------------------------------------------------------
  // Pairing & Webhook Actions
  // ---------------------------------------------------------------------------

  Future<void> _approvePairing(KernelPairingEntry entry) async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('pair:${entry.id}')) return;
    setState(() => _busyKeys.add('pair:${entry.id}'));
    try {
      await port.approvePairing(entry.code.isNotEmpty ? entry.code : entry.id);
      if (!mounted) return;
      final remaining = _pairings.pending.where((p) => p.id != entry.id).toList();
      setState(() {
        _pairings = KernelPairingSnapshot(
          pending: remaining,
          approved: [
            KernelPairingEntry(
              id: entry.id,
              code: entry.code,
              platform: entry.platform,
              userLabel: entry.userLabel,
              deviceLabel: entry.deviceLabel,
              status: 'approved',
              createdAt: entry.createdAt,
              approvedAt: '刚刚',
            ),
            ..._pairings.approved,
          ],
        );
        _busyKeys.remove('pair:${entry.id}');
      });
      ref.read(appProvider.notifier).setPendingPairingCount(remaining.length);
      ref.read(appProvider.notifier).showToast('已批准配对请求', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('pair:${entry.id}'));
      ref.read(appProvider.notifier).showToast('批准失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _revokePairing(KernelPairingEntry entry) async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('pair:${entry.id}')) return;
    setState(() => _busyKeys.add('pair:${entry.id}'));
    try {
      await port.revokePairing(entry.code.isNotEmpty ? entry.code : entry.id);
      if (!mounted) return;
      final nextPending = _pairings.pending.where((p) => p.id != entry.id).toList();
      final nextApproved = _pairings.approved.where((p) => p.id != entry.id).toList();
      setState(() {
        _pairings = KernelPairingSnapshot(
          pending: nextPending,
          approved: nextApproved,
        );
        _busyKeys.remove('pair:${entry.id}');
      });
      ref.read(appProvider.notifier).setPendingPairingCount(nextPending.length);
      ref.read(appProvider.notifier).showToast('已吊销该配对授权', tone: ToastTone.info);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('pair:${entry.id}'));
      ref.read(appProvider.notifier).showToast('吊销失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _clearPendingPairings() async {
    final port = _resolvePort();
    if (port == null || _pairings.pending.isEmpty) return;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '清空全部待审配对？',
      message: '将清空当前 ${_pairings.pending.length} 条待审批设备/用户配对请求。',
      confirmLabel: '确认清空',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await port.clearPendingPairings();
      if (!mounted) return;
      setState(() {
        _pairings = KernelPairingSnapshot(
          pending: const <KernelPairingEntry>[],
          approved: _pairings.approved,
        );
      });
      ref.read(appProvider.notifier).setPendingPairingCount(0);
      ref.read(appProvider.notifier).showToast('已清空全部待审配对', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('清空失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _toggleWebhooksGlobal(bool enabled) async {
    final port = _resolvePort();
    if (port == null) return;
    setState(() => _webhooksGlobalEnabled = enabled);
    try {
      await port.setWebhooksGlobalEnabled(enabled);
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast(
            enabled ? '已开启全局 Webhooks 监听' : '已暂停全局 Webhooks 监听',
            tone: ToastTone.ok,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _webhooksGlobalEnabled = !enabled);
      ref.read(appProvider.notifier).showToast('切换失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _toggleWebhook(KernelWebhookEntry entry, bool enabled) async {
    final port = _resolvePort();
    if (port == null) return;
    setState(() {
      _webhooks = _webhooks
          .map((w) => w.name == entry.name ? w.copyWith(enabled: enabled) : w)
          .toList(growable: false);
    });
    try {
      await port.setWebhookEnabled(entry.name, enabled: enabled);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _webhooks = _webhooks
            .map((w) => w.name == entry.name ? w.copyWith(enabled: !enabled) : w)
            .toList(growable: false);
      });
      ref.read(appProvider.notifier).showToast('切换 Webhook 失败：$e',
          tone: ToastTone.error);
    }
  }

  // ---------------------------------------------------------------------------
  // Group Chat Actions
  // ---------------------------------------------------------------------------

  Future<void> _openCreateGroupSheet() async {
    final port = _resolvePort();
    if (port == null) return;
    final nameCtrl = TextEditingController();
    final goalCtrl = TextEditingController();
    final customMemberCtrl = TextEditingController();
    final presetCandidates = <String>[
      'architect',
      'reviewer',
      'ops-guardian',
      'security-auditor',
      'researcher@node-gpu',
      'release-bot@node-ci',
    ];
    final selected = <String>{'architect', 'reviewer'};
    var creating = false;

    await showGrassBagSheet<void>(
      context,
      title: '新建常驻多机群聊',
      subtitle: '选择 2–6 个智能体成员（支持跨机 @节点）并设定共享讨论目标',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '群聊名称',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 6),
                GrassBagTextField(
                  controller: nameCtrl,
                  insideGlass: true,
                  placeholder: '例如：发布前架构与安全评审群',
                  fontSize: 13.5,
                ),
                const SizedBox(height: 12),
                Text(
                  '共享目标（Shared Goal）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 6),
                GrassBagTextField(
                  controller: goalCtrl,
                  insideGlass: true,
                  maxLines: 3,
                  minLines: 2,
                  placeholder: '描述本次多智能体协作要达成的目标与验收标准…',
                  fontSize: 13,
                ),
                const SizedBox(height: 12),
                Text(
                  '群成员（已选 ${selected.length}/6，至少 2 位）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 7,
                  runSpacing: 7,
                  children: [
                    for (final m in presetCandidates)
                      GrassBagFilterChip(
                        label: m,
                        selected: selected.contains(m),
                        onTap: () {
                          setSheetState(() {
                            if (selected.contains(m)) {
                              selected.remove(m);
                            } else if (selected.length < 6) {
                              selected.add(m);
                            }
                          });
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagTextField(
                        controller: customMemberCtrl,
                        insideGlass: true,
                        placeholder: '添加自定义成员或跨机成员（如 bot@host）',
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagSecondaryGlassButton(
                      label: '添加',
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: tier,
                      insideGlass: true,
                      onTap: () {
                        final clean = customMemberCtrl.text.trim();
                        if (clean.isEmpty || selected.length >= 6) return;
                        setSheetState(() {
                          if (!presetCandidates.contains(clean)) {
                            presetCandidates.add(clean);
                          }
                          selected.add(clean);
                          customMemberCtrl.clear();
                        });
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '取消',
                        tier: tier,
                        insideGlass: true,
                        onTap: () => Navigator.of(sheetCtx).pop(),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GrassBagPrimaryGlassButton(
                        label: creating ? '创建中…' : '创建并进入',
                        icon: CupertinoIcons.chat_bubble_2_fill,
                        tier: tier,
                        insideGlass: true,
                        enabled: !creating && selected.length >= 2,
                        onTap: () async {
                          final name = nameCtrl.text.trim().isEmpty
                              ? '多智能体协作群'
                              : nameCtrl.text.trim();
                          setSheetState(() => creating = true);
                          try {
                            final created = await port.createGroupChat(
                              name: name,
                              members: selected.toList(growable: false),
                              goal: goalCtrl.text.trim(),
                            );
                            if (!sheetCtx.mounted) return;
                            Navigator.of(sheetCtx).pop();
                            if (mounted) {
                              setState(() {
                                _groups = [created, ..._groups];
                              });
                              ref
                                  .read(appProvider.notifier)
                                  .showToast('已创建常驻群聊「${created.name}」',
                                      tone: ToastTone.ok);
                              unawaited(
                                _openGroupRoom(created.roomId, resetLog: true),
                              );
                            }
                          } catch (e) {
                            if (!sheetCtx.mounted) return;
                            setSheetState(() => creating = false);
                            ref
                                .read(appProvider.notifier)
                                .showToast('创建群聊失败：$e', tone: ToastTone.error);
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );

    nameCtrl.dispose();
    goalCtrl.dispose();
    customMemberCtrl.dispose();
  }

  Future<void> _sendGroupMessage() async {
    final port = _resolvePort();
    final roomId = _activeRoomId;
    final text = _groupInputCtrl.text.trim();
    if (port == null || roomId == null || text.isEmpty) return;
    _groupInputCtrl.clear();
    try {
      await port.sendGroupMessage(roomId, text);
      if (!mounted) return;
      await _openGroupRoom(roomId);
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('发送失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _handleGroupApproval(
    KernelGroupApprovalItem item,
    String choice,
  ) async {
    final port = _resolvePort();
    final roomId = _activeRoomId;
    if (port == null || roomId == null) return;
    setState(() => _busyKeys.add('grp-app:${item.id}'));
    try {
      await port.approveGroupAction(roomId, item.id, choice: choice);
      if (!mounted) return;
      setState(() => _busyKeys.remove('grp-app:${item.id}'));
      ref.read(appProvider.notifier).showToast(
            choice == 'deny' ? '已拒绝该群内命令' : '已批准群内命令执行',
            tone: choice == 'deny' ? ToastTone.info : ToastTone.ok,
          );
      await _openGroupRoom(roomId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('grp-app:${item.id}'));
      ref.read(appProvider.notifier).showToast('审批操作失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _runGroupControl(String action) async {
    final port = _resolvePort();
    final roomId = _activeRoomId;
    if (port == null || roomId == null) return;
    setState(() => _busyKeys.add('grp-ctrl:$action'));
    try {
      switch (action) {
        case 'continue':
          await port.continueGroupChat(roomId);
          ref.read(appProvider.notifier).showToast('已续跑常驻群聊讨论',
              tone: ToastTone.ok);
        case 'stop':
          await port.stopGroupChat(roomId);
          ref.read(appProvider.notifier).showToast('已暂停群聊自动发言',
              tone: ToastTone.info);
        case 'retry':
          await port.retryGroupChat(roomId);
          ref.read(appProvider.notifier).showToast('已重试最近一轮群聊发言',
              tone: ToastTone.ok);
        case 'discard':
          await port.discardGroupChat(roomId);
          ref.read(appProvider.notifier).showToast('已丢弃待发送轮次',
              tone: ToastTone.info);
      }
      if (!mounted) return;
      setState(() => _busyKeys.remove('grp-ctrl:$action'));
      await _openGroupRoom(roomId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('grp-ctrl:$action'));
      ref.read(appProvider.notifier).showToast('操作失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _openEditGroupContextSheet() async {
    final port = _resolvePort();
    final state = _activeRoomState;
    if (port == null || state == null) return;
    final nameCtrl = TextEditingController(text: state.name);
    final goalCtrl = TextEditingController(text: state.goal);
    final notesCtrl = TextEditingController(text: state.notes);
    final membersCtrl = TextEditingController(
      text: state.members.map((m) => m.id).join(', '),
    );
    var saving = false;

    await showGrassBagSheet<void>(
      context,
      title: '编辑群聊目标与成员',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('群聊名称',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: nameCtrl,
                insideGlass: true,
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('共享目标',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: goalCtrl,
                insideGlass: true,
                maxLines: 3,
                minLines: 2,
                fontSize: 13,
              ),
              const SizedBox(height: 10),
              Text('共享笔记（可选）',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: notesCtrl,
                insideGlass: true,
                maxLines: 2,
                fontSize: 13,
              ),
              const SizedBox(height: 10),
              Text('群成员（逗号分隔，2–6 人）',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: membersCtrl,
                insideGlass: true,
                monospace: true,
                fontSize: 12.5,
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '解散群聊',
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        final ok = await showGrassBagConfirmDialog(
                          sheetCtx,
                          title: '解散群聊「${state.name}」？',
                          message: '解散后将停止后台讨论并归档此常驻群聊。',
                          confirmLabel: '确认解散',
                          isDestructive: true,
                        );
                        if (!ok || !sheetCtx.mounted) return;
                        setSheetState(() => saving = true);
                        try {
                          await port.disbandGroupChat(state.roomId);
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            setState(() {
                              _activeRoomId = null;
                              _activeRoomState = null;
                              _groups = _groups
                                  .where((g) => g.roomId != state.roomId)
                                  .toList(growable: false);
                            });
                            ref
                                .read(appProvider.notifier)
                                .showToast('已解散群聊', tone: ToastTone.info);
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() => saving = false);
                          ref
                              .read(appProvider.notifier)
                              .showToast('解散失败：$e', tone: ToastTone.error);
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: saving ? '保存中…' : '保存更改',
                      icon: CupertinoIcons.checkmark_alt,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        setSheetState(() => saving = true);
                        try {
                          if (nameCtrl.text.trim().isNotEmpty &&
                              nameCtrl.text.trim() != state.name) {
                            await port.renameGroupChat(
                              state.roomId,
                              nameCtrl.text.trim(),
                            );
                          }
                          await port.updateGroupContext(
                            state.roomId,
                            goal: goalCtrl.text.trim(),
                            notes: notesCtrl.text.trim(),
                          );
                          final parsedMembers = membersCtrl.text
                              .split(',')
                              .map((s) => s.trim())
                              .where((s) => s.isNotEmpty)
                              .toList(growable: false);
                          if (parsedMembers.length >= 2) {
                            await port.updateGroupMembers(
                              state.roomId,
                              parsedMembers,
                            );
                          }
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref
                                .read(appProvider.notifier)
                                .showToast('已更新群聊配置', tone: ToastTone.ok);
                            unawaited(_openGroupRoom(state.roomId));
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() => saving = false);
                          ref
                              .read(appProvider.notifier)
                              .showToast('更新失败：$e', tone: ToastTone.error);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );

    nameCtrl.dispose();
    goalCtrl.dispose();
    notesCtrl.dispose();
    membersCtrl.dispose();
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          messagingCap: s.kernel.capabilities.messagingGateway,
          groupsCap: s.kernel.capabilities.groupChats,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final port = _resolvePort();
    final canUse = widget.gatewayPortOverride != null ||
        slice.messagingCap ||
        slice.groupsCap;

    final connectedCount = _platforms.where((p) => p.connected).length;
    final pendingPairsCount = _pairings.pending.length;
    final pairingTabLabel = pendingPairsCount > 0
        ? '配对与钩子 ($pendingPairsCount)'
        : '配对与钩子';
    final groupsTabLabel =
        _groups.isNotEmpty ? '常驻群聊 (${_groups.length})' : '常驻群聊';

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: isWide ? 820 : double.infinity,
                    ),
                    child: RefreshIndicator.adaptive(
                      edgeOffset: topPad + 74,
                      onRefresh: () => _loadAll(silent: true),
                      child: CustomScrollView(
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        slivers: [
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              16,
                              topPad + 76,
                              16,
                              32 + botPad,
                            ),
                            sliver: SliverToBoxAdapter(
                              child: !canUse
                                  ? GrassBagFeatureEmptyCard(
                                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                                      title: '当前内核未开放多渠道网关',
                                      subtitle: '连接支持多渠道消息网关与常驻群聊的主机后自动点亮。',
                                      tier: slice.glassTier,
                                    )
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        GrassBagLiquidSegmentedControl(
                                          labels: [
                                            '消息平台',
                                            pairingTabLabel,
                                            groupsTabLabel,
                                          ],
                                          selectedIndex: _tabIndex,
                                          tier: slice.glassTier,
                                          onSelected: (i) {
                                            if (i == _tabIndex) return;
                                            setState(() {
                                              _tabDirection =
                                                  i > _tabIndex ? 1 : -1;
                                              _tabIndex = i;
                                            });
                                          },
                                        ),
                                        const SizedBox(height: 14),
                                        if (_loadError != null) ...[
                                          GrassBagStatusBanner(
                                            tone: GrassBagBannerTone.error,
                                            icon: CupertinoIcons
                                                .exclamationmark_triangle_fill,
                                            title: '加载网关数据失败',
                                            message: _loadError!,
                                            borderRadius: 18,
                                            trailing:
                                                GrassBagSecondaryGlassButton(
                                              label: '重试',
                                              height: 30,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 10,
                                              ),
                                              tier: slice.glassTier,
                                              insideGlass: true,
                                              onTap: () => unawaited(_loadAll()),
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                        ],
                                        if (_loading)
                                          const Padding(
                                            padding: EdgeInsets.symmetric(
                                              vertical: 48,
                                            ),
                                            child: Center(
                                              child: GrassBagActivityIndicator(
                                                radius: 13,
                                              ),
                                            ),
                                          )
                                        else if (port == null)
                                          GrassBagFeatureEmptyCard(
                                            icon:
                                                CupertinoIcons.wifi_exclamationmark,
                                            title: '尚未连接到远程主机',
                                            subtitle:
                                                '连接在线主机后即可管理 21 个消息平台、配对审批与常驻多机群聊。',
                                            tier: slice.glassTier,
                                          )
                                        else
                                          GrassBagDirectionalTabSwitcher(
                                            direction: _tabDirection,
                                            duration: const Duration(
                                              milliseconds: 180,
                                            ),
                                            child: switch (_tabIndex) {
                                              0 => _buildPlatformsTab(
                                                  t,
                                                  slice.glassTier,
                                                  isWide,
                                                ),
                                              1 => _buildPairingAndWebhooksTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              _ => _buildGroupsTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                            },
                                          ),
                                      ],
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '多渠道网关与群聊',
                  subtitle: _tabIndex == 2 && _activeRoomState != null
                      ? '群聊：${_activeRoomState!.name}'
                      : '$connectedCount/${_platforms.length} 平台已连通 · ${_groups.length} 个常驻群',
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () {
                    if (_tabIndex == 2 && _activeRoomId != null) {
                      setState(() {
                        _activeRoomId = null;
                        _activeRoomState = null;
                      });
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新网关状态',
                    tier: slice.glassTier,
                    useOwnLayer: false,
                    onTap: () => unawaited(_loadAll()),
                  ),
                ),
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 0: 21 Messaging Platforms Grid
  // ---------------------------------------------------------------------------

  Widget _buildPlatformsTab(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    bool isWide,
  ) {
    final connected = _platforms.where((p) => p.connected).length;
    final configured =
        _platforms.where((p) => !p.connected && (p.configured || p.enabled)).length;
    final disabled = _platforms.length - connected - configured;

    final filtered = _platforms.where((p) {
      return switch (_platformFilter) {
        'connected' => p.connected,
        'pending' => !p.connected && (p.configured || p.enabled),
        'disabled' => !p.connected && !p.configured && !p.enabled,
        _ => true,
      };
    }).toList(growable: false);

    return Column(
      key: const ValueKey('gateway-tab-platforms'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.antenna_radiowaves_left_right,
                    accent: t.primary,
                    size: 38,
                    borderRadius: 12,
                    iconSize: 18,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${_platforms.length} 渠道消息网关全景',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '已连 $connected · 待配 $configured · 未启用 $disabled${_platformsSignature.isNotEmpty ? ' · 签名已同步' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 11),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  GrassBagFilterChip(
                    label: '全部 (${_platforms.length})',
                    selected: _platformFilter == 'all',
                    onTap: () => setState(() => _platformFilter = 'all'),
                  ),
                  GrassBagFilterChip(
                    label: '已连接 ($connected)',
                    selected: _platformFilter == 'connected',
                    onTap: () => setState(() => _platformFilter = 'connected'),
                  ),
                  GrassBagFilterChip(
                    label: '待配置 ($configured)',
                    selected: _platformFilter == 'pending',
                    onTap: () => setState(() => _platformFilter = 'pending'),
                  ),
                  GrassBagFilterChip(
                    label: '未启用 ($disabled)',
                    selected: _platformFilter == 'disabled',
                    onTap: () => setState(() => _platformFilter = 'disabled'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final cols = isWide ? 3 : 2;
            const spacing = 10.0;
            final cardW = (constraints.maxWidth - spacing * (cols - 1)) / cols;
            return Wrap(
              spacing: spacing,
              runSpacing: spacing,
              children: [
                for (final p in filtered)
                  SizedBox(
                    width: cardW,
                    child: _buildPlatformCard(p, t),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildPlatformCard(KernelMessagingPlatform p, GrassBagTokens t) {
    final (statusLabel, tone, accent) = p.connected
        ? ('已连接', GrassBagFeatureStatusTone.success, t.ok)
        : ((p.configured || p.enabled)
            ? ('待配置', GrassBagFeatureStatusTone.warning, t.warn)
            : ('未启用', GrassBagFeatureStatusTone.neutral, t.text3));

    final icon = _iconForPlatform(p.id);
    return GrassBagSpringTap(
      pressedScale: 0.97,
      borderRadius: 20,
      haptic: true,
      onTap: () => unawaited(_openPlatformSheet(p)),
      child: GrassBagFresnelGlassSurface(
        borderRadius: 20,
        elevated: false,
        paintTopSheen: false,
        tintColor: p.connected
            ? (t.isDark
                ? t.ok.withValues(alpha: 0.11)
                : Color.lerp(Colors.white, t.ok, 0.06)!.withValues(alpha: 0.86))
            : (t.isDark
                ? Colors.white.withValues(alpha: 0.065)
                : Colors.white.withValues(alpha: 0.80)),
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                GrassBagFrostedIconBadge(
                  icon: icon,
                  accent: p.connected ? accent : t.primary,
                  size: 34,
                  borderRadius: 10.5,
                  iconSize: 16,
                ),
                const Spacer(),
                Flexible(
                  child: GrassBagFeatureStatusPill(
                    label: statusLabel,
                    tone: tone,
                    showDot: p.connected,
                    compact: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              p.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              p.statusDetail.isNotEmpty ? p.statusDetail : p.description,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.3, height: 1.32, color: t.text3),
            ),
            if (p.supportsOnboarding) ...[
              const SizedBox(height: 7),
              Row(
                children: [
                  Icon(
                    p.onboardingKind == 'qr'
                        ? CupertinoIcons.qrcode
                        : CupertinoIcons.wand_stars,
                    size: 11.5,
                    color: t.primary,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      p.onboardingKind == 'qr' ? '支持扫码引导' : '支持 Bot 引导',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.8,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  IconData _iconForPlatform(String id) {
    return switch (id) {
      'telegram' => CupertinoIcons.paperplane_fill,
      'discord' => CupertinoIcons.gamecontroller_fill,
      'slack' => CupertinoIcons.number_square_fill,
      'whatsapp' || 'whatsapp_cloud' => CupertinoIcons.phone_circle_fill,
      'signal' || 'simplex' => CupertinoIcons.lock_shield_fill,
      'matrix' || 'irc' || 'raft' => CupertinoIcons.cube_box_fill,
      'email' => CupertinoIcons.mail_solid,
      'sms' => CupertinoIcons.chat_bubble_text_fill,
      'ntfy' => CupertinoIcons.bell_fill,
      'a2a' => CupertinoIcons.arrow_2_circlepath_circle_fill,
      _ => CupertinoIcons.bubble_left_bubble_right_fill,
    };
  }

  // ---------------------------------------------------------------------------
  // Tab 1: Pairing Approvals & Webhooks
  // ---------------------------------------------------------------------------

  Widget _buildPairingAndWebhooksTab(
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    return Column(
      key: const ValueKey('gateway-tab-pairing'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pending Pairing Requests Header
        Row(
          children: [
            Text(
              '待审配对请求',
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: t.text2,
              ),
            ),
            const SizedBox(width: 8),
            if (_pairings.pending.isNotEmpty)
              GrassBagFeatureStatusPill(
                label: '${_pairings.pending.length} 待审',
                tone: GrassBagFeatureStatusTone.warning,
                showDot: true,
                compact: true,
              ),
            const Spacer(),
            if (_pairings.pending.isNotEmpty)
              GrassBagSecondaryGlassButton(
                label: '清空待审',
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_clearPendingPairings()),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (_pairings.pending.isEmpty)
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
            child: Row(
              children: [
                Icon(CupertinoIcons.checkmark_shield_fill,
                    size: 20, color: t.ok),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '当前没有待审批的外部设备或用户配对请求',
                    style: TextStyle(fontSize: 13, color: t.text2),
                  ),
                ),
              ],
            ),
          )
        else
          for (final item in _pairings.pending) ...[
            GrassBagCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      GrassBagFrostedIconBadge(
                        icon: CupertinoIcons.person_badge_plus_fill,
                        accent: t.warn,
                        size: 36,
                        borderRadius: 11,
                        iconSize: 17,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.userLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${item.platform}${item.deviceLabel.isNotEmpty ? ' · ${item.deviceLabel}' : ''}${item.createdAt.isNotEmpty ? ' · ${item.createdAt}' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.8, color: t.text3),
                            ),
                          ],
                        ),
                      ),
                      GrassBagFeatureStatusPill(
                        label: item.code,
                        tone: GrassBagFeatureStatusTone.primary,
                        compact: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagSecondaryGlassButton(
                          label: '吊销拒绝',
                          icon: CupertinoIcons.xmark,
                          height: 36,
                          tier: tier,
                          insideGlass: true,
                          enabled: !_busyKeys.contains('pair:${item.id}'),
                          onTap: () => unawaited(_revokePairing(item)),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: GrassBagPrimaryGlassButton(
                          label: '批准配对',
                          icon: CupertinoIcons.checkmark_alt,
                          height: 36,
                          tier: tier,
                          insideGlass: true,
                          enabled: !_busyKeys.contains('pair:${item.id}'),
                          onTap: () => unawaited(_approvePairing(item)),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
        if (_pairings.approved.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            '已授权设备与用户 (${_pairings.approved.length})',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: t.text2,
            ),
          ),
          const SizedBox(height: 8),
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Column(
              children: [
                for (var i = 0; i < _pairings.approved.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: t.sep),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Row(
                      children: [
                        Icon(CupertinoIcons.checkmark_seal_fill,
                            size: 16, color: t.ok),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _pairings.approved[i].userLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              Text(
                                '${_pairings.approved[i].platform} · ${_pairings.approved[i].deviceLabel}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style:
                                    TextStyle(fontSize: 11.5, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                        GrassBagSecondaryGlassButton(
                          label: '吊销',
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          onTap: () =>
                              unawaited(_revokePairing(_pairings.approved[i])),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 18),
        // Webhooks section
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.link_circle_fill,
                accent: t.dusk,
                size: 38,
                borderRadius: 12,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Webhooks 入站网关',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _webhooksGlobalEnabled
                          ? '已开启 · 共 ${_webhooks.length} 个已注册 Webhook'
                          : '总开关已暂停，入站事件不会触发任务',
                      style: TextStyle(fontSize: 12, color: t.text3),
                    ),
                  ],
                ),
              ),
              GrassBagGlassSwitch(
                value: _webhooksGlobalEnabled,
                tier: tier,
                activeColor: t.primary,
                onChanged: (v) => unawaited(_toggleWebhooksGlobal(v)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (_webhooks.isEmpty)
          GrassBagCard(
            padding: const EdgeInsets.all(16),
            child: Text(
              '暂无已注册的 Webhook 回调条目',
              style: TextStyle(fontSize: 13, color: t.text3),
            ),
          )
        else
          for (final hook in _webhooks) ...[
            GrassBagCard(
              padding: const EdgeInsets.all(14),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                hook.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            GrassBagFeatureStatusPill(
                              label: hook.enabled ? '已启用' : '已停用',
                              tone: hook.enabled
                                  ? GrassBagFeatureStatusTone.success
                                  : GrassBagFeatureStatusTone.neutral,
                              compact: true,
                            ),
                          ],
                        ),
                        if (hook.path.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            hook.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              color: t.primary,
                            ),
                          ),
                        ],
                        if (hook.description.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            hook.description,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: t.text3),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  GrassBagGlassSwitch(
                    value: hook.enabled,
                    tier: tier,
                    activeColor: t.ok,
                    onChanged: (v) => unawaited(_toggleWebhook(hook, v)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 9),
          ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: Persistent Multi-Agent Group Chats (List & Room Detail)
  // ---------------------------------------------------------------------------

  Widget _buildGroupsTab(GrassBagTokens t, GrassBagGlassTier tier) {
    if (_activeRoomId != null) {
      return _buildGroupRoomDetail(t, tier);
    }

    return Column(
      key: const ValueKey('gateway-tab-groups-list'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.chat_bubble_2_fill,
                accent: t.primary,
                size: 38,
                borderRadius: 12,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '网关常驻多机群聊',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '支持 2–6 位本地或跨机智能体持久化协作讨论',
                      style: TextStyle(fontSize: 12, color: t.text3),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              GrassBagPrimaryGlassButton(
                label: '新建群聊',
                icon: CupertinoIcons.add,
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openCreateGroupSheet()),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (_groups.isEmpty)
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.chat_bubble_2,
            title: '还没有常驻群聊',
            subtitle: '创建一个多智能体群聊室，设定共享目标并让不同专长或跨主机节点协同推进。',
            actionLabel: '新建群聊',
            actionIcon: CupertinoIcons.add,
            primaryAction: true,
            onAction: () => unawaited(_openCreateGroupSheet()),
            tier: tier,
          )
        else
          for (final g in _groups) ...[
            GrassBagSpringTap(
              pressedScale: 0.985,
              borderRadius: 22,
              haptic: true,
              onTap: () => unawaited(_openGroupRoom(g.roomId, resetLog: true)),
              child: GrassBagCard(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            g.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: t.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildGroupStatusPill(
                          g.status,
                          pendingApprovals: g.pendingApprovalsCount,
                        ),
                      ],
                    ),
                    if (g.goal.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        g.goal,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.38,
                          color: t.text2,
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final m in g.members)
                          GrassBagFeatureStatusPill(
                            label: m.isRemote && m.hostLabel.isNotEmpty
                                ? '${m.displayName}@${m.hostLabel}'
                                : m.displayName,
                            tone: m.isRemote
                                ? GrassBagFeatureStatusTone.primary
                                : GrassBagFeatureStatusTone.neutral,
                            compact: true,
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text(
                          '${g.members.length} 位成员 · ${g.messageCount} 条记录',
                          style: TextStyle(fontSize: 11.5, color: t.text3),
                        ),
                        if (g.hasRemotePeers) ...[
                          const SizedBox(width: 8),
                          GrassBagFeatureStatusPill(
                            label: '跨机协同',
                            tone: GrassBagFeatureStatusTone.primary,
                            compact: true,
                          ),
                        ],
                        const Spacer(),
                        Icon(
                          CupertinoIcons.chevron_right,
                          size: 14,
                          color: t.text3,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
  }

  Widget _buildGroupRoomDetail(GrassBagTokens t, GrassBagGlassTier tier) {
    final room = _activeRoomState;
    if (_loadingRoom && room == null) {
      return const Padding(
        key: ValueKey('gateway-tab-group-loading'),
        padding: EdgeInsets.symmetric(vertical: 48),
        child: Center(child: GrassBagActivityIndicator(radius: 13)),
      );
    }
    if (room == null) {
      return GrassBagFeatureEmptyCard(
        key: const ValueKey('gateway-tab-group-empty'),
        icon: CupertinoIcons.chat_bubble_2,
        title: '群聊详情不可用',
        actionLabel: '返回列表',
        onAction: () => setState(() => _activeRoomId = null),
        tier: tier,
      );
    }

    return Column(
      key: ValueKey('gateway-tab-group-room:${room.roomId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Room header + Shared Goal + Members
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  GrassBagSecondaryGlassButton(
                    label: '群列表',
                    icon: CupertinoIcons.chevron_left,
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => setState(() {
                      _activeRoomId = null;
                      _activeRoomState = null;
                    }),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      room.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                  ),
                  _buildGroupStatusPill(
                    room.status,
                    pendingApprovals: room.pendingApprovals.length,
                  ),
                  const SizedBox(width: 6),
                  GrassBagGlassCircleButton(
                    icon: CupertinoIcons.slider_horizontal_3,
                    tooltip: '编辑目标与成员',
                    size: 30,
                    tier: tier,
                    useOwnLayer: false,
                    onTap: () => unawaited(_openEditGroupContextSheet()),
                  ),
                ],
              ),
              if (room.goal.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: t.isDark
                        ? t.primary.withValues(alpha: 0.14)
                        : Color.lerp(Colors.white, t.primary, 0.08)!
                            .withValues(alpha: 0.90),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(CupertinoIcons.flag_fill,
                          size: 13.5, color: t.primary),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          '共享目标：${room.goal}',
                          style: TextStyle(
                            fontSize: 12.2,
                            height: 1.38,
                            color: t.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 9),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final m in room.members)
                    GrassBagSpringTap(
                      pressedScale: 0.94,
                      onTap: () {
                        final cur = _groupInputCtrl.text;
                        final mention = '@${m.id} ';
                        _groupInputCtrl.text =
                            cur.isEmpty ? mention : '$cur $mention';
                        _groupInputCtrl.selection = TextSelection.collapsed(
                          offset: _groupInputCtrl.text.length,
                        );
                      },
                      child: GrassBagFeatureStatusPill(
                        label: m.isRemote && m.hostLabel.isNotEmpty
                            ? '@${m.displayName} · ${m.hostLabel}'
                            : '@${m.displayName}',
                        tone: m.isRemote
                            ? GrassBagFeatureStatusTone.primary
                            : GrassBagFeatureStatusTone.neutral,
                        showDot: m.online,
                        compact: true,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Inline Group Command Approval Cards
        for (final app in room.pendingApprovals) ...[
          GrassBagFresnelGlassSurface(
            borderRadius: 20,
            elevated: false,
            paintTopSheen: false,
            tintColor: (app.risk == 'high' || app.risk == 'critical')
                ? (t.isDark
                    ? t.err.withValues(alpha: 0.18)
                    : Color.lerp(Colors.white, t.err, 0.10)!
                        .withValues(alpha: 0.92))
                : (t.isDark
                    ? t.warn.withValues(alpha: 0.18)
                    : Color.lerp(Colors.white, t.warn, 0.11)!
                        .withValues(alpha: 0.92)),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      CupertinoIcons.shield_lefthalf_fill,
                      size: 17,
                      color: (app.risk == 'high' || app.risk == 'critical')
                          ? t.err
                          : t.warn,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '群内命令审批 · ${app.agentName}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: t.text,
                        ),
                      ),
                    ),
                    GrassBagFeatureStatusPill(
                      label: app.risk.toUpperCase(),
                      tone: (app.risk == 'high' || app.risk == 'critical')
                          ? GrassBagFeatureStatusTone.danger
                          : GrassBagFeatureStatusTone.warning,
                      compact: true,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: t.isDark
                        ? Colors.black.withValues(alpha: 0.35)
                        : Colors.white.withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Text(
                    app.command,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: t.text,
                    ),
                  ),
                ),
                if (app.summary.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    app.summary,
                    style: TextStyle(fontSize: 12, color: t.text2),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    GrassBagPrimaryGlassButton(
                      label: '允许一次',
                      icon: CupertinoIcons.checkmark_alt,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: tier,
                      insideGlass: true,
                      enabled: !_busyKeys.contains('grp-app:${app.id}'),
                      onTap: () => unawaited(_handleGroupApproval(app, 'once')),
                    ),
                    if (app.allowSession)
                      GrassBagSecondaryGlassButton(
                        label: '本会话放行',
                        height: 34,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        tier: tier,
                        insideGlass: true,
                        enabled: !_busyKeys.contains('grp-app:${app.id}'),
                        onTap: () =>
                            unawaited(_handleGroupApproval(app, 'session')),
                      ),
                    GrassBagSecondaryGlassButton(
                      label: '拒绝',
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      tier: tier,
                      insideGlass: true,
                      enabled: !_busyKeys.contains('grp-app:${app.id}'),
                      onTap: () => unawaited(_handleGroupApproval(app, 'deny')),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],

        // Incremental Message Stream
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    '群聊增量消息流 (${_roomMessages.length})',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: t.text3,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    'seq #$_roomLastSeq',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: t.text3,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (_roomMessages.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Text(
                    '暂无讨论消息，发送第一条 @mention 指令开启协作。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: t.text3),
                  ),
                )
              else
                for (var i = 0; i < _roomMessages.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _buildGroupMessageBubble(_roomMessages[i], t),
                ],
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Control actions & @mention composer
        GrassBagCard(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GrassBagPrimaryGlassButton(
                    label: '继续讨论',
                    icon: CupertinoIcons.play_fill,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    enabled: !_busyKeys.contains('grp-ctrl:continue'),
                    onTap: () => unawaited(_runGroupControl('continue')),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '暂停',
                    icon: CupertinoIcons.pause_fill,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    enabled: !_busyKeys.contains('grp-ctrl:stop'),
                    onTap: () => unawaited(_runGroupControl('stop')),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '重试',
                    icon: CupertinoIcons.arrow_counterclockwise,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    enabled: !_busyKeys.contains('grp-ctrl:retry'),
                    onTap: () => unawaited(_runGroupControl('retry')),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '同步增量',
                    icon: CupertinoIcons.refresh,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => unawaited(_openGroupRoom(room.roomId)),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: GrassBagTextField(
                      controller: _groupInputCtrl,
                      insideGlass: true,
                      placeholder: '输入消息或点上方成员 @mention 指定发言…',
                      fontSize: 13,
                      onSubmitted: (_) => unawaited(_sendGroupMessage()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GrassBagPrimaryGlassButton(
                    label: '发送',
                    icon: CupertinoIcons.arrow_up,
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => unawaited(_sendGroupMessage()),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildGroupMessageBubble(KernelGroupMessage msg, GrassBagTokens t) {
    final isUser = msg.senderKind == 'user';
    final bg = isUser
        ? t.primarySoft.withValues(alpha: t.isDark ? 0.24 : 0.65)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.06)
            : const Color(0xFFF3F6FA));
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                msg.senderName,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: isUser ? t.primary : t.text,
                ),
              ),
              if (msg.hostLabel.isNotEmpty) ...[
                const SizedBox(width: 6),
                GrassBagFeatureStatusPill(
                  label: msg.hostLabel,
                  tone: GrassBagFeatureStatusTone.primary,
                  compact: true,
                ),
              ],
              const Spacer(),
              if (msg.timestamp.isNotEmpty)
                Text(
                  msg.timestamp,
                  style: TextStyle(fontSize: 10.8, color: t.text3),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            msg.text,
            style: TextStyle(fontSize: 13, height: 1.42, color: t.text),
          ),
        ],
      ),
    );
  }

  Widget _buildGroupStatusPill(String status, {int pendingApprovals = 0}) {
    if (pendingApprovals > 0 || status == 'awaiting_approval') {
      return GrassBagFeatureStatusPill(
        label: pendingApprovals > 0 ? '$pendingApprovals 待审批' : '待审批',
        tone: GrassBagFeatureStatusTone.warning,
        showDot: true,
        compact: true,
      );
    }
    return switch (status) {
      'running' || 'active' => const GrassBagFeatureStatusPill(
          label: '讨论中',
          tone: GrassBagFeatureStatusTone.success,
          showDot: true,
          compact: true,
        ),
      'paused' => const GrassBagFeatureStatusPill(
          label: '已达上限暂停',
          tone: GrassBagFeatureStatusTone.warning,
          compact: true,
        ),
      _ => const GrassBagFeatureStatusPill(
          label: '常驻就绪',
          tone: GrassBagFeatureStatusTone.neutral,
          compact: true,
        ),
    };
  }
}
