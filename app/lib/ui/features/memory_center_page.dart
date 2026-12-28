import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven native Apple Liquid Glass Memory Center (`capabilities.memoryManagement`).
///
/// Three segments:
/// 0. 核心记忆 — inspect/edit `MEMORY.md` and `USER.md` with char stats, save & double-confirm reset
/// 1. 待审队列 — review pending agent memory proposals with Approve / Edit & Approve / Discard
/// 2. 外部记忆 — manage 8 external memory providers with switch, schema config, setup & OAuth
class MemoryCenterPage extends ConsumerStatefulWidget {
  const MemoryCenterPage({
    super.key,
    this.initialTabIndex = 0,
    this.memoryPortOverride,
    this.onLaunchExternalUrl,
  });

  final int initialTabIndex;
  final KernelMemoryPort? memoryPortOverride;
  final Future<void> Function(Uri url)? onLaunchExternalUrl;

  @override
  ConsumerState<MemoryCenterPage> createState() => _MemoryCenterPageState();
}

class _MemoryCenterPageState extends ConsumerState<MemoryCenterPage> {
  late int _tabIndex;
  int _tabDirection = 1;

  bool _loading = true;
  bool _savingCore = false;
  String? _loadError;

  KernelMemorySnapshot _snapshot = const KernelMemorySnapshot();
  List<KernelPendingMemoryItem> _pending = const <KernelPendingMemoryItem>[];
  List<KernelMemoryProviderInfo> _providers =
      const <KernelMemoryProviderInfo>[];

  final TextEditingController _memoryDocCtrl = TextEditingController();
  final TextEditingController _userDocCtrl = TextEditingController();
  String _savedMemoryDoc = '';
  String _savedUserDoc = '';

  final Set<String> _busyIds = <String>{};

  @override
  void initState() {
    super.initState();
    _tabIndex = widget.initialTabIndex.clamp(0, 2);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _memoryDocCtrl.dispose();
    _userDocCtrl.dispose();
    super.dispose();
  }

  KernelMemoryPort? _resolvePort() {
    return widget.memoryPortOverride ?? ref.read(appProvider.notifier).memoryPort;
  }

  bool get _hasCoreDirty =>
      _memoryDocCtrl.text != _savedMemoryDoc ||
      _userDocCtrl.text != _savedUserDoc;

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
        port.loadMemory(),
        port
            .listPendingWrites()
            .catchError((_) => const <KernelPendingMemoryItem>[]),
        port
            .listExternalProviders()
            .catchError((_) => const <KernelMemoryProviderInfo>[]),
      ]);
      if (!mounted) return;
      final snap = results[0] as KernelMemorySnapshot;
      final pending = results[1] as List<KernelPendingMemoryItem>;
      final externalProviders = results[2] as List<KernelMemoryProviderInfo>;
      final mergedProviders =
          externalProviders.isNotEmpty ? externalProviders : snap.providers;

      setState(() {
        _snapshot = snap;
        _pending = pending;
        _providers = mergedProviders;
        _savedMemoryDoc = snap.memoryDoc;
        _savedUserDoc = snap.userDoc;
        _memoryDocCtrl.text = snap.memoryDoc;
        _userDocCtrl.text = snap.userDoc;
        _loading = false;
        _loadError = null;
      });
      ref.read(appProvider.notifier).setPendingMemoryCount(pending.length);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _saveCoreMemory() async {
    final port = _resolvePort();
    if (port == null || _savingCore) return;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '保存核心记忆？',
      message:
          '将把当前编辑的 MEMORY.md（${_memoryDocCtrl.text.length} 字符）与 USER.md（${_userDocCtrl.text.length} 字符）同步写入远程主机。',
      confirmLabel: '确认保存',
    );
    if (!ok || !mounted) return;
    setState(() => _savingCore = true);
    try {
      await port.saveMemory(
        memoryDoc: _memoryDocCtrl.text,
        userDoc: _userDocCtrl.text,
      );
      if (!mounted) return;
      setState(() {
        _savedMemoryDoc = _memoryDocCtrl.text;
        _savedUserDoc = _userDocCtrl.text;
        _savingCore = false;
      });
      ref.read(appProvider.notifier).showToast('核心记忆已保存并同步', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _savingCore = false);
      ref
          .read(appProvider.notifier)
          .showToast('保存核心记忆失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _resetCoreMemory(String target, String label) async {
    final port = _resolvePort();
    if (port == null || _savingCore) return;
    final step1 = await showGrassBagConfirmDialog(
      context,
      title: '重置 $label？',
      message: '此操作会清空远程主机中的 $label 内容，重置后无法恢复。',
      confirmLabel: '继续',
      isDestructive: true,
    );
    if (!step1 || !mounted) return;
    final step2 = await showGrassBagConfirmDialog(
      context,
      title: '二次确认：彻底清空 $label',
      message: '请再次确认要清空 $label 记忆文档。',
      confirmLabel: '确认重置',
      isDestructive: true,
    );
    if (!step2 || !mounted) return;
    setState(() => _savingCore = true);
    try {
      await port.resetMemory(target: target);
      if (!mounted) return;
      await _loadAll(silent: true);
      if (!mounted) return;
      setState(() => _savingCore = false);
      ref.read(appProvider.notifier).showToast('已重置 $label', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _savingCore = false);
      ref.read(appProvider.notifier).showToast('重置失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _approvePending(
    KernelPendingMemoryItem item, {
    String? editedContent,
  }) async {
    final port = _resolvePort();
    if (port == null || _busyIds.contains(item.id)) return;
    setState(() => _busyIds.add(item.id));
    try {
      await port.approvePendingWrite(item.id, editedContent: editedContent);
      if (!mounted) return;
      final remaining = _pending.where((p) => p.id != item.id).toList();
      setState(() {
        _pending = remaining;
        _busyIds.remove(item.id);
      });
      ref.read(appProvider.notifier).setPendingMemoryCount(remaining.length);
      ref.read(appProvider.notifier).showToast('已批准并写入记忆', tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(item.id));
      ref.read(appProvider.notifier).showToast('批准失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _discardPending(KernelPendingMemoryItem item) async {
    final port = _resolvePort();
    if (port == null || _busyIds.contains(item.id)) return;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '丢弃待审记忆？',
      message: '丢弃后该条提议不会写入长期记忆。',
      confirmLabel: '丢弃',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busyIds.add(item.id));
    try {
      await port.discardPendingWrite(item.id);
      if (!mounted) return;
      final remaining = _pending.where((p) => p.id != item.id).toList();
      setState(() {
        _pending = remaining;
        _busyIds.remove(item.id);
      });
      ref.read(appProvider.notifier).setPendingMemoryCount(remaining.length);
      ref.read(appProvider.notifier).showToast('已丢弃该条记忆提议', tone: ToastTone.info);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(item.id));
      ref.read(appProvider.notifier).showToast('丢弃失败：$e', tone: ToastTone.error);
    }
  }

  void _openEditAndApproveSheet(KernelPendingMemoryItem item) {
    final editCtrl = TextEditingController(text: item.content);
    showGrassBagSheet<void>(
      context,
      title: '编辑后批准写入',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                GrassBagFeatureStatusPill(
                  label: item.target.toLowerCase() == 'user'
                      ? 'USER.md'
                      : 'MEMORY.md',
                  tone: GrassBagFeatureStatusTone.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.source,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.text3),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            GrassBagTextField(
              controller: editCtrl,
              insideGlass: true,
              maxLines: 8,
              minLines: 5,
              fontSize: 13.5,
              placeholder: '编辑待写入的记忆内容…',
            ),
            const SizedBox(height: 14),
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
                    label: '确认写入',
                    icon: CupertinoIcons.checkmark_alt,
                    tier: tier,
                    insideGlass: true,
                    onTap: () {
                      final text = editCtrl.text.trim();
                      if (text.isEmpty) return;
                      Navigator.of(sheetCtx).pop();
                      unawaited(_approvePending(item, editedContent: text));
                    },
                  ),
                ),
              ],
            ),
          ],
        );
      },
    ).whenComplete(editCtrl.dispose);
  }

  Future<void> _selectProvider(KernelMemoryProviderInfo provider) async {
    final port = _resolvePort();
    if (port == null || _busyIds.contains(provider.id)) return;
    setState(() => _busyIds.add(provider.id));
    try {
      await port.selectExternalProvider(provider.id);
      if (!mounted) return;
      setState(() {
        _snapshot = _snapshot.copyWith(activeProvider: provider.id);
        _providers = _providers
            .map((p) => p.copyWith(active: p.id == provider.id))
            .toList(growable: false);
        _busyIds.remove(provider.id);
      });
      ref
          .read(appProvider.notifier)
          .showToast('已切换外部记忆至 ${provider.displayName}', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(provider.id));
      ref.read(appProvider.notifier).showToast('切换失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _setupProvider(KernelMemoryProviderInfo provider) async {
    final port = _resolvePort();
    if (port == null || _busyIds.contains('setup:${provider.id}')) return;
    setState(() => _busyIds.add('setup:${provider.id}'));
    try {
      final msg = await port.setupProvider(provider.id);
      if (!mounted) return;
      setState(() => _busyIds.remove('setup:${provider.id}'));
      ref.read(appProvider.notifier).showToast(
            '${provider.displayName}：$msg',
            tone: ToastTone.ok,
          );
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove('setup:${provider.id}'));
      ref
          .read(appProvider.notifier)
          .showToast('初始化 ${provider.displayName} 失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _launchProviderOAuth(KernelMemoryProviderInfo provider) async {
    final port = _resolvePort();
    if (port == null || _busyIds.contains('oauth:${provider.id}')) return;
    setState(() => _busyIds.add('oauth:${provider.id}'));
    try {
      final res = await port.startProviderOAuth(provider.id);
      if (!mounted) return;
      setState(() => _busyIds.remove('oauth:${provider.id}'));
      final url = res.authorizeUrl;
      if (url != null && url.isNotEmpty) {
        final uri = Uri.tryParse(url);
        if (uri != null) {
          if (widget.onLaunchExternalUrl != null) {
            await widget.onLaunchExternalUrl!(uri);
          } else {
            await GrassBagNativeBridge.instance.openExternalUrl(uri.toString());
          }
        }
        if (!mounted) return;
        ref.read(appProvider.notifier).showToast(
              '已在浏览器打开 ${provider.displayName} 授权页',
              tone: ToastTone.info,
            );
      } else if (res.connected) {
        ref.read(appProvider.notifier).showToast(
              '${provider.displayName} 已完成 OAuth 授权',
              tone: ToastTone.ok,
            );
        unawaited(_loadAll(silent: true));
      } else {
        ref.read(appProvider.notifier).showToast(
              res.message.isNotEmpty
                  ? res.message
                  : '已发起 ${provider.displayName} 授权',
              tone: ToastTone.info,
            );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove('oauth:${provider.id}'));
      ref.read(appProvider.notifier).showToast('OAuth 发起失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _openProviderConfigSheet(KernelMemoryProviderInfo provider) async {
    final port = _resolvePort();
    if (port == null) return;
    Map<String, dynamic> existing = Map<String, dynamic>.from(provider.config);
    try {
      final loaded = await port.loadProviderConfig(provider.id);
      if (loaded.isNotEmpty) existing = loaded;
    } catch (_) {}
    if (!mounted) return;

    final fields = provider.schemaFields.isNotEmpty
        ? provider.schemaFields
        : <KernelMemoryProviderField>[
            const KernelMemoryProviderField(
              key: 'api_key',
              label: 'API Key / Token',
              secret: true,
              placeholder: '输入访问密钥',
            ),
            const KernelMemoryProviderField(
              key: 'base_url',
              label: '服务地址（可选）',
              placeholder: 'https://api.example.com',
            ),
          ];

    final controllers = <String, TextEditingController>{
      for (final f in fields)
        f.key: TextEditingController(
          text: (existing[f.key] ?? f.defaultValue).toString(),
        ),
    };
    final extraKeyCtrl = TextEditingController();
    final extraValCtrl = TextEditingController();

    await showGrassBagSheet<void>(
      context,
      title: '配置 ${provider.displayName}',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var saving = false;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                provider.description,
                style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text2),
              ),
              const SizedBox(height: 14),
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
                  placeholder: f.placeholder.isNotEmpty ? f.placeholder : f.key,
                  fontSize: 13.5,
                ),
                if (f.description.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    f.description,
                    style: TextStyle(fontSize: 11, color: t.text3),
                  ),
                ],
                const SizedBox(height: 12),
              ],
              Text(
                '自定义键值对（可选）',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: t.text2,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: GrassBagTextField(
                      controller: extraKeyCtrl,
                      insideGlass: true,
                      monospace: true,
                      placeholder: '键名',
                      fontSize: 12.5,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GrassBagTextField(
                      controller: extraValCtrl,
                      insideGlass: true,
                      monospace: true,
                      placeholder: '键值',
                      fontSize: 12.5,
                    ),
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
                      label: saving ? '保存中…' : '保存配置',
                      icon: CupertinoIcons.checkmark_alt,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        setSheetState(() => saving = true);
                        final payload = <String, dynamic>{};
                        for (final entry in controllers.entries) {
                          final val = entry.value.text.trim();
                          if (val.isNotEmpty) payload[entry.key] = val;
                        }
                        if (extraKeyCtrl.text.trim().isNotEmpty) {
                          payload[extraKeyCtrl.text.trim()] =
                              extraValCtrl.text.trim();
                        }
                        try {
                          await port.saveProviderConfig(provider.id, payload);
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref.read(appProvider.notifier).showToast(
                                  '已保存 ${provider.displayName} 配置',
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
          ),
        );
      },
    );

    for (final c in controllers.values) {
      c.dispose();
    }
    extraKeyCtrl.dispose();
    extraValCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          memoryCap: s.kernel.capabilities.memoryManagement,
          connected: s.connectionPhase == ConnectionPhase.connected,
          activeHostId: s.activeHostId,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final port = _resolvePort();
    final canUse = widget.memoryPortOverride != null || slice.memoryCap;

    final pendingLabel =
        _pending.isNotEmpty ? '待审队列 (${_pending.length})' : '待审队列';

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints:
                        BoxConstraints(maxWidth: isWide ? 760 : double.infinity),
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
                                      icon: CupertinoIcons.book_circle,
                                      title: '当前内核未开放记忆中心',
                                      subtitle: '切换至支持长期记忆管理的主机后将自动点亮此面板。',
                                      tier: slice.glassTier,
                                    )
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        GrassBagLiquidSegmentedControl(
                                          labels: [
                                            '核心记忆',
                                            pendingLabel,
                                            '外部记忆',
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
                                            title: '同步记忆数据失败',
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
                                                '连接在线主机后即可浏览与编辑核心记忆、审批待写队列及外部记忆源。',
                                            tier: slice.glassTier,
                                          )
                                        else
                                          GrassBagDirectionalTabSwitcher(
                                            direction: _tabDirection,
                                            duration: const Duration(
                                              milliseconds: 180,
                                            ),
                                            child: switch (_tabIndex) {
                                              0 => _buildCoreMemoryTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              1 => _buildPendingTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              _ => _buildExternalProvidersTab(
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
                  title: '记忆中心',
                  subtitle: _pending.isNotEmpty
                      ? '${_pending.length} 条记忆待审批'
                      : (_snapshot.activeProvider != null
                          ? '外部记忆：${_snapshot.activeProvider}'
                          : '双层核心记忆与外部检索'),
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新记忆中心',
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

  Widget _buildCoreMemoryTab(GrassBagTokens t, GrassBagGlassTier tier) {
    final memChars = _memoryDocCtrl.text.length;
    final memLines =
        _memoryDocCtrl.text.isEmpty ? 0 : _memoryDocCtrl.text.split('\n').length;
    final userChars = _userDocCtrl.text.length;
    final userLines =
        _userDocCtrl.text.isEmpty ? 0 : _userDocCtrl.text.split('\n').length;

    return Column(
      key: const ValueKey('memory-tab-core'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Action bar card
        GrassBagCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.doc_text_fill,
                accent: t.primary,
                size: 36,
                borderRadius: 11,
                iconSize: 17,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '核心记忆文档',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _hasCoreDirty
                          ? '检测到未保存改动 · 共 ${memChars + userChars} 字符'
                          : '已与远程主机同步 · 共 ${memChars + userChars} 字符',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: _hasCoreDirty ? t.warn : t.text3,
                      ),
                    ),
                  ],
                ),
              ),
              GrassBagPrimaryGlassButton(
                label: _savingCore ? '保存中…' : '保存更改',
                icon: CupertinoIcons.checkmark_alt,
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 13),
                tier: tier,
                insideGlass: true,
                enabled: !_savingCore && _hasCoreDirty,
                onTap: _saveCoreMemory,
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildDocEditorCard(
          t: t,
          tier: tier,
          fieldKey: const ValueKey('memory-doc-editor'),
          title: 'MEMORY.md',
          subtitle: '智能体长期工作记忆与项目事实沉淀',
          icon: CupertinoIcons.layers_alt_fill,
          accent: t.primary,
          controller: _memoryDocCtrl,
          chars: memChars,
          lines: memLines,
          onReset: () => _resetCoreMemory('memory', 'MEMORY.md'),
        ),
        const SizedBox(height: 12),
        _buildDocEditorCard(
          t: t,
          tier: tier,
          fieldKey: const ValueKey('user-doc-editor'),
          title: 'USER.md',
          subtitle: '用户偏好、编码习惯与协作画像',
          icon: CupertinoIcons.person_crop_circle_fill,
          accent: t.isDark ? const Color(0xFF56C2B2) : const Color(0xFF2D746D),
          controller: _userDocCtrl,
          chars: userChars,
          lines: userLines,
          onReset: () => _resetCoreMemory('user', 'USER.md'),
        ),
      ],
    );
  }

  Widget _buildDocEditorCard({
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
    required Key fieldKey,
    required String title,
    required String subtitle,
    required IconData icon,
    required Color accent,
    required TextEditingController controller,
    required int chars,
    required int lines,
    required VoidCallback onReset,
  }) {
    return GrassBagCard(
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: icon,
                accent: accent,
                size: 34,
                borderRadius: 10,
                iconSize: 16,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.2,
                        color: t.text,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: t.text3),
                    ),
                  ],
                ),
              ),
              GrassBagFeatureStatusPill(
                label: '$chars 字 · $lines 行',
                tone: GrassBagFeatureStatusTone.neutral,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 11),
          GrassBagTextField(
            key: fieldKey,
            controller: controller,
            insideGlass: true,
            monospace: true,
            minLines: 6,
            maxLines: 14,
            fontSize: 12.5,
            placeholder: '在此记录 $title 内容（支持 Markdown）…',
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              GrassBagSecondaryGlassButton(
                label: '安全重置',
                icon: CupertinoIcons.trash,
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                destructive: true,
                enabled: !_savingCore,
                onTap: onReset,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPendingTab(GrassBagTokens t, GrassBagGlassTier tier) {
    if (_pending.isEmpty) {
      return GrassBagFeatureEmptyCard(
        key: const ValueKey('memory-tab-pending-empty'),
        icon: CupertinoIcons.checkmark_seal_fill,
        accentColor: t.ok,
        title: '待审队列已清空',
        subtitle: '当开启记忆写入审批时，智能体提议的新增或修改条目会先在此等待你的确认。',
        actionLabel: '刷新队列',
        actionIcon: CupertinoIcons.refresh,
        tier: tier,
        onAction: () => unawaited(_loadAll()),
      );
    }

    return Column(
      key: const ValueKey('memory-tab-pending'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.shield_lefthalf_fill,
          title: '记忆写入审核护栏已启用',
          message: '以下 ${_pending.length} 条记忆由智能体提议写入，经你批准后才会持久化到核心记忆文档。',
          borderRadius: 18,
          padding: const EdgeInsets.all(12),
        ),
        const SizedBox(height: 12),
        for (final item in _pending) ...[
          _buildPendingItemCard(t, tier, item),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _buildPendingItemCard(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelPendingMemoryItem item,
  ) {
    final busy = _busyIds.contains(item.id);
    final isUserTarget = item.target.toLowerCase() == 'user';
    final actionLabel = switch (item.action.toLowerCase()) {
      'replace' || 'update' => '更新条目',
      'remove' || 'delete' => '移除条目',
      _ => '新增条目',
    };

    return GrassBagCard(
      key: ValueKey('pending-memory-${item.id}'),
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagFeatureStatusPill(
                label: isUserTarget ? 'USER.md' : 'MEMORY.md',
                tone: GrassBagFeatureStatusTone.primary,
                icon: CupertinoIcons.doc_text_fill,
              ),
              const SizedBox(width: 6),
              GrassBagFeatureStatusPill(
                label: actionLabel,
                tone: GrassBagFeatureStatusTone.warning,
              ),
              const Spacer(),
              if (item.createdAt != null && item.createdAt!.isNotEmpty)
                Text(
                  item.createdAt!,
                  style: TextStyle(fontSize: 11, color: t.text3),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '来源：${item.source}',
            style: TextStyle(fontSize: 11.5, color: t.text3),
          ),
          const SizedBox(height: 10),
          GrassBagFresnelGlassSurface(
            borderRadius: 14,
            innerWell: true,
            width: double.infinity,
            tintColor: t.isDark
                ? t.warn.withValues(alpha: 0.08)
                : t.warn.withValues(alpha: 0.06),
            padding: const EdgeInsets.all(12),
            child: Text(
              item.diffPreview.isNotEmpty ? item.diffPreview : item.content,
              style: TextStyle(
                fontSize: 13,
                height: 1.46,
                color: t.text,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              GrassBagSecondaryGlassButton(
                label: '丢弃',
                icon: CupertinoIcons.xmark,
                height: 33,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                destructive: true,
                enabled: !busy,
                onTap: () => unawaited(_discardPending(item)),
              ),
              GrassBagSecondaryGlassButton(
                label: '编辑后批准',
                icon: CupertinoIcons.pencil,
                height: 33,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                enabled: !busy,
                onTap: () => _openEditAndApproveSheet(item),
              ),
              GrassBagPrimaryGlassButton(
                label: busy ? '处理中…' : '批准写入',
                icon: CupertinoIcons.checkmark_alt,
                height: 33,
                padding: const EdgeInsets.symmetric(horizontal: 13),
                tier: tier,
                insideGlass: true,
                enabled: !busy,
                onTap: () => unawaited(_approvePending(item)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildExternalProvidersTab(GrassBagTokens t, GrassBagGlassTier tier) {
    return Column(
      key: const ValueKey('memory-tab-providers'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 10),
          child: Text(
            '8 大外部长期记忆引擎（与核心文档叠加生效，出站内容自动脱敏）',
            style: TextStyle(fontSize: 12, color: t.text3),
          ),
        ),
        for (final provider in _providers) ...[
          _buildProviderCard(t, tier, provider),
          const SizedBox(height: 11),
        ],
      ],
    );
  }

  Widget _buildProviderCard(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelMemoryProviderInfo provider,
  ) {
    final switching = _busyIds.contains(provider.id);
    final settingUp = _busyIds.contains('setup:${provider.id}');
    final launchingOAuth = _busyIds.contains('oauth:${provider.id}');
    final accent = provider.active
        ? t.ok
        : (provider.configured ? t.primary : t.text3);

    return GrassBagCard(
      key: ValueKey('memory-provider-${provider.id}'),
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: provider.active
                    ? CupertinoIcons.checkmark_shield_fill
                    : CupertinoIcons.cloud_fill,
                accent: accent,
                size: 38,
                borderRadius: 11.5,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            provider.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        GrassBagFeatureStatusPill(
                          label: provider.active
                              ? '已激活'
                              : (provider.oauthConnected
                                  ? 'OAuth 已连'
                                  : (provider.configured ? '已配置' : '未配置')),
                          tone: provider.active
                              ? GrassBagFeatureStatusTone.success
                              : (provider.configured
                                  ? GrassBagFeatureStatusTone.primary
                                  : GrassBagFeatureStatusTone.neutral),
                          showDot: provider.active,
                          compact: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      provider.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: t.text2,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              GrassBagSecondaryGlassButton(
                label: '配置参数',
                icon: CupertinoIcons.slider_horizontal_3,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openProviderConfigSheet(provider)),
              ),
              GrassBagSecondaryGlassButton(
                label: settingUp ? '初始化中…' : '一键 Setup',
                icon: CupertinoIcons.wand_stars,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                enabled: !settingUp,
                onTap: () => unawaited(_setupProvider(provider)),
              ),
              if (provider.supportsOAuth)
                GrassBagSecondaryGlassButton(
                  label: launchingOAuth
                      ? '授权中…'
                      : (provider.oauthConnected ? '重连 OAuth' : '浏览器 OAuth'),
                  icon: CupertinoIcons.globe,
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  tier: tier,
                  insideGlass: true,
                  accentForeground: !provider.oauthConnected,
                  enabled: !launchingOAuth,
                  onTap: () => unawaited(_launchProviderOAuth(provider)),
                ),
              if (provider.active)
                const GrassBagFeatureStatusPill(
                  label: '当前启用',
                  tone: GrassBagFeatureStatusTone.success,
                  icon: CupertinoIcons.checkmark_alt,
                )
              else
                GrassBagPrimaryGlassButton(
                  label: switching ? '切换中…' : '激活使用',
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  tier: tier,
                  insideGlass: true,
                  enabled: !switching,
                  onTap: () => unawaited(_selectProvider(provider)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
