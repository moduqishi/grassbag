import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/models_dev_service.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../web/deepseek_signin_page.dart';
import 'dsh_settings_sheets.dart';

class _ProviderPresetSpec {
  const _ProviderPresetSpec({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.settingsNs,
    required this.apiProtocol,
    required this.defaultBaseUrl,
    required this.envRef,
    required this.icon,
    required this.color,
    this.isCustomTemplate = false,
  });

  final String id;
  final String name;
  final String subtitle;
  final String settingsNs;
  final String apiProtocol;
  final String defaultBaseUrl;
  final String envRef;
  final IconData icon;
  final Color color;
  final bool isCustomTemplate;
}

/// Resolves a valid upstream API wire protocol through [ProviderCodecPort],
/// ignoring non-protocol storage labels and inferring sensible defaults.
String resolveProviderApiProtocol({
  String? explicit,
  String providerId = '',
  String baseUrl = '',
  ProviderCodecPort? codec,
}) =>
    (codec ?? kDefaultAgentKernel.providerCodec).resolveApiProtocol(
      explicit: explicit,
      providerId: providerId,
      baseUrl: baseUrl,
    );

String _protocolZhLabel(String? proto, ProviderCodecPort codec) =>
    codec.protocolDisplayLabel(proto);

String _formatCtxWindow(int? tokens) {
  if (tokens == null || tokens <= 0) return '';
  if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(tokens % 1000000 == 0 ? 0 : 1)}M';
  return '${(tokens / 1000).round()}K';
}

/// Flagship Cherry Studio × Cursor × iOS 26 Model & Provider Configuration View.
///
/// Unifies default model/effort switching, configured providers, 1-tap popular/custom
/// OpenAI-compatible relay setup, inline model management, global model search, and
/// collapsible raw engine schemas into one intuitive screen.
class DshModelConfigView extends ConsumerStatefulWidget {
  const DshModelConfigView({super.key, this.onOpenHostSettings});

  final VoidCallback? onOpenHostSettings;

  @override
  ConsumerState<DshModelConfigView> createState() => _DshModelConfigViewState();
}

class _DshModelConfigViewState extends ConsumerState<DshModelConfigView> {
  int _tabIndex = 0; // 0 = 模型渠道, 1 = 全部模型
  int _prevTabIndex = 0;
  bool _refreshing = false;
  bool _autoCompleting = false;
  bool _showAllBuiltin = false;
  bool _showRawSchemas = false;
  final TextEditingController _providerSearchCtrl = TextEditingController();
  final TextEditingController _modelSearchCtrl = TextEditingController();
  String _providerSearch = '';
  String _modelSearch = '';
  String? _modelGroupFilter; // null = 全部
  int _allModelsLimit = 60;
  int _builtinProvidersLimit = 40;
  Timer? _providerSearchTimer;
  Timer? _modelSearchTimer;

  @override
  void dispose() {
    _providerSearchTimer?.cancel();
    _modelSearchTimer?.cancel();
    _providerSearchCtrl.dispose();
    _modelSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshCatalog() async {
    if (_refreshing) return;
    final ctrl = ref.read(appProvider.notifier);
    if (!ref.read(appProvider).isDshConnected) {
      ctrl.showToast('当前未连接主机，无法刷新模型目录', tone: ToastTone.warn);
      return;
    }
    setState(() => _refreshing = true);
    try {
      await ctrl.refreshModelCatalog();
      if (mounted) {
        ctrl.showToast('已刷新模型与渠道目录', tone: ToastTone.ok);
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _autoCompleteAllModels() async {
    if (_autoCompleting) return;
    setState(() => _autoCompleting = true);
    try {
      await ref.read(appProvider.notifier).autoCompleteAllProvidersFromHost();
    } finally {
      if (mounted) setState(() => _autoCompleting = false);
    }
  }

  List<_ProviderPresetSpec> _quickPresets(
    GrassBagTokens t,
    ProviderCodecPort codec,
  ) =>
      [
        _ProviderPresetSpec(
          id: 'custom-openai',
          name: '自定义中转 / 兼容站',
          subtitle: '任意 OpenAI / Claude / Gemini 接口',
          settingsNs: codec.multiProviderNamespace,
          apiProtocol: 'openai-completions',
          defaultBaseUrl: '',
          envRef: '',
          icon: CupertinoIcons.plus_circle_fill,
          color: t.primary,
          isCustomTemplate: true,
        ),
        _ProviderPresetSpec(
          id: 'deepseek-official',
          name: 'DeepSeek 官方',
          subtitle: 'api.deepseek.com',
          settingsNs: codec.builtinOfficialNamespace,
          apiProtocol: 'openai-completions',
          defaultBaseUrl: 'https://api.deepseek.com',
          envRef: 'DEEPSEEK_API_KEY',
          icon: CupertinoIcons.sparkles,
          color: const Color(0xFF3B82F6),
        ),
        _ProviderPresetSpec(
          id: 'openai',
          name: 'OpenAI',
          subtitle: 'GPT / o3 / Codex',
          settingsNs: codec.multiProviderNamespace,
          apiProtocol: 'openai-responses',
          defaultBaseUrl: 'https://api.openai.com/v1',
          envRef: 'OPENAI_API_KEY',
          icon: CupertinoIcons.bolt_fill,
          color: const Color(0xFF10A37F),
        ),
        _ProviderPresetSpec(
          id: 'anthropic',
          name: 'Anthropic Claude',
          subtitle: 'Claude Sonnet / Opus',
          settingsNs: codec.multiProviderNamespace,
          apiProtocol: 'anthropic-messages',
          defaultBaseUrl: 'https://api.anthropic.com',
          envRef: 'ANTHROPIC_API_KEY',
          icon: CupertinoIcons.flame_fill,
          color: const Color(0xFFD97757),
        ),
        _ProviderPresetSpec(
          id: 'google',
          name: 'Google Gemini',
          subtitle: 'Gemini 2.5 Pro / Flash',
          settingsNs: codec.multiProviderNamespace,
          apiProtocol: 'openai-completions',
          defaultBaseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
          envRef: 'GEMINI_API_KEY',
          icon: CupertinoIcons.sun_max_fill,
          color: const Color(0xFF4285F4),
        ),
        _ProviderPresetSpec(
          id: 'openrouter',
          name: 'OpenRouter 聚合',
          subtitle: '单密钥聚合 100+ 模型',
          settingsNs: codec.multiProviderNamespace,
          apiProtocol: 'openai-completions',
          defaultBaseUrl: 'https://openrouter.ai/api/v1',
          envRef: 'OPENROUTER_API_KEY',
          icon: CupertinoIcons.arrow_branch,
          color: const Color(0xFF8B5CF6),
        ),
      ];

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          modelGroups: s.modelGroups,
          providerCredentials: s.providerCredentials,
          dshNamespaces: s.dshNamespaces,
          activeModelProvider: s.activeModelProvider,
          activeModelId: s.activeModelId,
          modelName: s.modelName,
          modelShort: s.modelShort,
          modelEffort: s.modelEffort,
          modelEffortId: s.modelEffortId,
          connectionPhase: s.connectionPhase,
          hydratingDomains: s.hydratingDomains,
          routableProviders: s.routableProviders,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);

    final groups = state.modelGroups;
    final totalModels = groups.fold<int>(0, (acc, g) => acc + g.models.length);
    final activeEntry = state.effectiveActiveModelEntry;
    final hasUsableModel = activeEntry != null;
    final effectiveModelName = activeEntry?.name ?? state.modelName;
    final effectiveModelShort = activeEntry?.shortLabel ?? state.modelShort;
    final effectiveProviderId = activeEntry?.providerId ?? state.activeModelProvider;
    final effectiveModelId = activeEntry?.id ?? state.activeModelId;
    final supportsReasoning = activeEntry != null && activeEntry.efforts.isNotEmpty;
    final effortOpts = supportsReasoning ? activeEntry.efforts : const <ModelEffortOption>[];
    int curEffortIdx = 0;
    if (effortOpts.isNotEmpty) {
      final matchedIdx = effortOpts.indexWhere(
        (e) =>
            (state.modelEffortId.isNotEmpty && e.id == state.modelEffortId) ||
            (state.modelEffort.isNotEmpty && e.zhLabel == state.modelEffort),
      );
      if (matchedIdx >= 0) {
        curEffortIdx = matchedIdx;
      } else {
        final defIdx = effortOpts.indexWhere((e) => e.id == activeEntry?.defaultEffort);
        curEffortIdx = (defIdx >= 0 ? defIdx : 0).clamp(0, effortOpts.length - 1);
      }
    }

    final codec = state.kernel.providerCodec;
    final settingsPort = state.kernel.settingsPort;
    final kernelShortName = state.kernel.descriptor.effectiveShortName;
    final piAiNs = state.effectiveDshNamespaces
        .where((n) => codec.isMultiProviderNamespace(n.ns))
        .firstOrNull;
    final piAiProviders = piAiNs != null
        ? codec.extractMultiProviderEntries(piAiNs.value)
        : const <String, dynamic>{};

    final configuredProviders = state.providerCredentials.where((p) => p.configured).toList(growable: false);
    final unconfiguredProviders = state.providerCredentials.where((p) => !p.configured).toList(growable: false);
    final manifestModelNs = state.dshSettingsSections
            .where((s) => s.id == 'models')
            .firstOrNull
            ?.namespaces
            .toSet() ??
        const <String>{};
    final llmNamespaces = state.effectiveDshNamespaces
        .where((ns) =>
            settingsPort.isModelProviderNamespace(ns.ns) ||
            manifestModelNs.contains(ns.ns))
        .toList(growable: false);
    final isConnected = state.connectionPhase == ConnectionPhase.connected;

    final hideTopEmptyHeroForAllModelsTab = _tabIndex == 1 && groups.isEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Default Model & Effort Hero OR Frameless Floating Offline / Empty Hero
        if (!hasUsableModel) ...[
          if (!hideTopEmptyHeroForAllModelsTab) ...[
            if (!isConnected)
              _ModelFramelessEmptyHero(
                badgeKey: const ValueKey('model-config-offline-hero-badge'),
                icon: CupertinoIcons.wifi_exclamationmark,
                accent: t.warn,
                title: '等待连接 $kernelShortName 核心',
                statusTag: state.hydratingDomains ? '正在同步模型目录…' : '尚未配置可用模型',
                subtitle: '模型与密钥由连接的 $kernelShortName 主机统一管理。',
                loading: state.hydratingDomains,
                topPadding: 14,
                bottomPadding: 18,
                actions: [
                  GrassBagSecondaryGlassButton(
                    label: '重试连接',
                    icon: CupertinoIcons.refresh,
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    tier: state.glassTier,
                    accentForeground: true,
                    onTap: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
                  ),
                  if (widget.onOpenHostSettings != null)
                    GrassBagSecondaryGlassButton(
                      label: '前往主机管理',
                      icon: CupertinoIcons.tray_2_fill,
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      tier: state.glassTier,
                      onTap: widget.onOpenHostSettings,
                    ),
                ],
              )
            else
              _ModelFramelessEmptyHero(
                badgeKey: const ValueKey('model-config-empty-hero-badge'),
                icon: CupertinoIcons.sparkles,
                accent: t.primary,
                title: state.hydratingDomains ? '正在同步模型目录…' : '尚未配置可用模型',
                subtitle: '登录 DeepSeek 或添加自定义渠道即可开始',
                loading: state.hydratingDomains,
                topPadding: 14,
                bottomPadding: 18,
                actions: state.hydratingDomains
                    ? const []
                    : [
                        GrassBagPrimaryGlassButton(
                          label: '登录 DeepSeek',
                          icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          tier: state.glassTier,
                          onTap: () => unawaited(launchDeepSeekSignInFlow(context, ref)),
                        ),
                        GrassBagSecondaryGlassButton(
                          label: '添加自定义渠道',
                          icon: CupertinoIcons.plus_circle,
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 15),
                          tier: state.glassTier,
                          accentForeground: true,
                          onTap: () => showVisualProviderEditorSheet(
                            context,
                            providerId: '',
                            settingsNs: codec.multiProviderNamespace,
                            initialDisplayName: '',
                            initialBaseUrl: '',
                            initialEnvRef: '',
                            initialProtocol: 'openai-completions',
                            isCustomNew: true,
                          ),
                        ),
                      ],
              ),
            const SizedBox(height: 14),
          ],
        ] else ...[
          if (!isConnected) ...[
            _ModelFlatPlatter(
              borderRadius: 20,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      _ModelFrostedIconBadge(
                        icon: CupertinoIcons.wifi_exclamationmark,
                        accent: t.warn,
                        size: 36,
                        radius: 11,
                        iconSize: 17,
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '等待连接 $kernelShortName 核心',
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '模型与密钥由连接的 $kernelShortName 主机统一管理。',
                              style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagSecondaryGlassButton(
                          label: '重试连接',
                          icon: CupertinoIcons.refresh,
                          height: 34,
                          tier: state.glassTier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
                        ),
                      ),
                      if (widget.onOpenHostSettings != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: GrassBagSecondaryGlassButton(
                            label: '前往主机管理',
                            icon: CupertinoIcons.tray_2_fill,
                            height: 34,
                            tier: state.glassTier,
                            insideGlass: true,
                            onTap: widget.onOpenHostSettings,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          _ModelFlatPlatter(
            borderRadius: 22,
            padding: const EdgeInsets.all(15),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    _ModelFrostedIconBadge(
                      icon: CupertinoIcons.sparkles,
                      accent: t.primary,
                      size: 38,
                      radius: 11.5,
                      iconSize: 18,
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(
                        effectiveModelName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.25,
                          color: t.text,
                        ),
                      ),
                    ),
                    if (isConnected && !state.activeHost.directMode) ...[
                      const SizedBox(width: 6),
                      Tooltip(
                        message: '从 models.dev 一键补全自定义模型参数',
                        child: _ModelIconCircleButton(
                          onTap: _autoCompleteAllModels,
                          loading: _autoCompleting,
                          icon: CupertinoIcons.wand_stars,
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Tooltip(
                      message: '刷新模型目录',
                      child: _ModelIconCircleButton(
                        onTap: _refreshCatalog,
                        loading: _refreshing,
                        icon: CupertinoIcons.refresh,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (activeEntry.providerName.isNotEmpty) ...[
                      Flexible(
                        flex: 0,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 118),
                          child: _ModelNeutralPill(
                            accent: t.primary,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                            child: Text(
                              activeEntry.providerName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: t.isDark
                                    ? Color.lerp(t.primary, Colors.white, 0.24)!
                                    : t.primary,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    Expanded(
                      child: Text(
                        '$effectiveProviderId / $effectiveModelId',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.2,
                          color: t.text3,
                        ),
                      ),
                    ),
                    if (totalModels > 0) ...[
                      const SizedBox(width: 8),
                      GrassBagSecondaryGlassButton(
                        label: '切换',
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        tier: state.glassTier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => showModelSheet(context, ref),
                      ),
                    ],
                  ],
                ),
                AnimatedSize(
                  duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (supportsReasoning) ...[
                        const SizedBox(height: 13),
                        Padding(
                          padding: const EdgeInsets.only(left: 2, bottom: 6),
                          child: Text(
                            '默认推理思考深度',
                            style: TextStyle(fontSize: 11.5, color: t.text3),
                          ),
                        ),
                        GrassBagSegmentedControl(
                          labels: [for (final e in effortOpts) e.zhLabel],
                          selectedIndex: curEffortIdx,
                          tier: state.glassTier,
                          height: 36,
                          onSelected: (idx) {
                            final picked = effortOpts[idx];
                            ctrl.setModel(
                              effectiveModelName,
                              effectiveModelShort,
                              provider: effectiveProviderId,
                              modelId: effectiveModelId,
                              effort: picked.zhLabel,
                              effortId: picked.id,
                            );
                          },
                        ),
                      ] else ...[
                        const SizedBox(height: 11),
                        _ModelInsetWell(
                          borderRadius: 12,
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                          child: Row(
                            children: [
                              Icon(CupertinoIcons.info_circle, size: 14, color: t.text3),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  '当前模型不支持调节思考深度',
                                  style: TextStyle(fontSize: 12, color: t.text3),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],

        // 2. Clean 2-Tab Switcher: Providers vs All Models
        GrassBagSegmentedControl(
          labels: [
            '模型渠道 (${configuredProviders.length})',
            '全部模型 ($totalModels)',
          ],
          selectedIndex: _tabIndex,
          tier: state.glassTier,
          height: 38,
          onSelected: (idx) => setState(() {
            _prevTabIndex = _tabIndex;
            _tabIndex = idx;
          }),
        ),
        const SizedBox(height: 14),

        GrassBagDirectionalTabSwitcher(
          direction: _tabIndex >= _prevTabIndex ? 1 : -1,
          duration: const Duration(milliseconds: 175),
          child: KeyedSubtree(
            key: ValueKey('model-tab-$_tabIndex'),
            child: _tabIndex == 0
                ? _buildProvidersTab(
                    context,
                    state: state,
                    t: t,
                    configured: configuredProviders,
                    unconfigured: unconfiguredProviders,
                    piAiProviders: piAiProviders,
                    llmNamespaces: llmNamespaces,
                  )
                : _buildAllModelsTab(
                    context,
                    state: state,
                    ctrl: ctrl,
                    t: t,
                    groups: groups,
                    totalModels: totalModels,
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildProvidersTab(
    BuildContext context, {
    required GrassBagAppState state,
    required GrassBagTokens t,
    required List<ProviderCredentialItem> configured,
    required List<ProviderCredentialItem> unconfigured,
    required Map<String, dynamic> piAiProviders,
    required List<DshSettingsNamespace> llmNamespaces,
  }) {
    final codec = state.kernel.providerCodec;
    final presets = _quickPresets(t, codec);
    final pq = _providerSearch.trim().toLowerCase();
    final matchedConfigured = pq.isEmpty
        ? configured
        : configured
            .where((p) =>
                p.name.toLowerCase().contains(pq) ||
                p.id.toLowerCase().contains(pq) ||
                p.envRef.toLowerCase().contains(pq))
            .toList(growable: false);
    final filteredUnconfigured = pq.isEmpty
        ? unconfigured
        : unconfigured
            .where((p) =>
                p.name.toLowerCase().contains(pq) ||
                p.id.toLowerCase().contains(pq) ||
                p.envRef.toLowerCase().contains(pq))
            .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // A. Configured / Active Providers (Always right at top!)
        if (matchedConfigured.isNotEmpty) ...[
          _ModelGroupedPlatter(
            header: pq.isEmpty
                ? '已启用渠道 (${configured.length})'
                : '已启用渠道匹配 (${matchedConfigured.length})',
            dividerIndent: 60,
            children: [
              for (final p in matchedConfigured)
                GrassBagListTile(
                  leading: _ModelFrostedIconBadge(
                    icon: p.id == 'deepseek-official' || p.id == 'deepseek-account'
                        ? CupertinoIcons.sparkles
                        : (piAiProviders.containsKey(p.id)
                            ? CupertinoIcons.bolt_horizontal_circle_fill
                            : CupertinoIcons.checkmark_seal_fill),
                    accent: t.ok,
                    size: 36,
                    radius: 11,
                    iconSize: 17,
                  ),
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(
                          p.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (p.modelsCount > 0)
                        _ModelNeutralPill(
                          accent: t.ok,
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
                          child: Text(
                            '${p.modelsCount} 模型',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: t.isDark
                                  ? Color.lerp(t.ok, Colors.white, 0.22)!
                                  : t.ok,
                            ),
                          ),
                        ),
                    ],
                  ),
                  subtitle: Text(
                    p.baseUrl.isNotEmpty
                        ? '${_protocolZhLabel(p.description, codec)} · ${p.baseUrl}'
                        : '${_protocolZhLabel(p.description, codec)} · ${p.envRef}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  showChevron: true,
                  onTap: () {
                    if (p.isAccountManaged) {
                      if (p.configured && p.modelsCount > 0) {
                        setState(() {
                          _prevTabIndex = _tabIndex;
                          _tabIndex = 1;
                          _modelGroupFilter = p.id;
                        });
                      } else {
                        unawaited(launchDeepSeekSignInFlow(context, ref));
                      }
                      return;
                    }
                    if (p.isPluginManaged) {
                      final pluginNs = state.effectiveDshNamespaces
                          .where((n) => n.ns == p.settingsNs)
                          .firstOrNull;
                      if (pluginNs != null) {
                        showDshNamespaceEditorSheet(context, ref, pluginNs);
                      } else if (p.modelsCount > 0) {
                        setState(() {
                          _prevTabIndex = _tabIndex;
                          _tabIndex = 1;
                          _modelGroupFilter = p.id;
                        });
                      } else {
                        ref.read(appProvider.notifier).showToast(
                              '「${p.name}」由插件托管，可在插件中心管理账号与授权',
                              tone: ToastTone.info,
                            );
                      }
                      return;
                    }
                    showVisualProviderEditorSheet(
                      context,
                      providerId: p.id,
                      settingsNs: p.settingsNs,
                      initialDisplayName: p.name,
                      initialBaseUrl: p.baseUrl,
                      initialEnvRef: p.envRef,
                      initialProtocol: resolveProviderApiProtocol(
                        explicit: piAiProviders[p.id] is Map
                            ? (piAiProviders[p.id] as Map)['api']?.toString()
                            : p.description,
                        providerId: p.id,
                        baseUrl: p.baseUrl,
                        codec: codec,
                      ),
                      isCustomNew: false,
                    );
                  },
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],

        // B. 1-Tap Quick Add Presets (2-column grid — Custom OpenAI Relay + Top 5 Providers)
        Padding(
          padding: const EdgeInsets.only(left: 6, bottom: 8),
          child: Text(
            '快捷添加渠道 / 自定义中转站',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text3),
          ),
        ),
        LayoutBuilder(
          builder: (ctx, box) {
            final twoCol = box.maxWidth >= 320;
            final credById = <String, ProviderCredentialItem>{
              for (final p in state.providerCredentials) p.id: p,
            };
            Widget buildCard(_ProviderPresetSpec spec) {
              final existing = credById[spec.id];
              final isConfigured = !spec.isCustomTemplate && (existing?.configured ?? false);
              return GrassBagSpringTap(
                pressedScale: 0.97,
                enablePointerGlow: false,
                haptic: true,
                onTap: () {
                  if (spec.isCustomTemplate) {
                    showVisualProviderEditorSheet(
                      context,
                      providerId: '',
                      settingsNs: codec.multiProviderNamespace,
                      initialDisplayName: '',
                      initialBaseUrl: '',
                      initialEnvRef: '',
                      initialProtocol: 'openai-completions',
                      isCustomNew: true,
                    );
                  } else {
                    final piCfg = piAiProviders[spec.id] is Map
                        ? Map<String, dynamic>.from(piAiProviders[spec.id] as Map)
                        : null;
                    showVisualProviderEditorSheet(
                      context,
                      providerId: spec.id,
                      settingsNs: existing?.settingsNs ?? spec.settingsNs,
                      initialDisplayName: existing?.name ?? spec.name,
                      initialBaseUrl: (existing?.baseUrl.isNotEmpty == true)
                          ? existing!.baseUrl
                          : spec.defaultBaseUrl,
                      initialEnvRef: (existing?.envRef.isNotEmpty == true)
                          ? existing!.envRef
                          : spec.envRef,
                      initialProtocol: resolveProviderApiProtocol(
                        explicit: piCfg?['api']?.toString() ?? spec.apiProtocol,
                        providerId: spec.id,
                        baseUrl: (existing?.baseUrl.isNotEmpty == true)
                            ? existing!.baseUrl
                            : spec.defaultBaseUrl,
                        codec: codec,
                      ),
                      isCustomNew: false,
                    );
                  }
                },
                child: _ModelFlatPlatter(
                  borderRadius: 18,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      _ModelFrostedIconBadge(
                        icon: spec.icon,
                        accent: spec.color,
                        size: 30,
                        radius: 9.5,
                        iconSize: 14.5,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    spec.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.6,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: -0.2,
                                      color: t.text,
                                    ),
                                  ),
                                ),
                                if (isConfigured) ...[
                                  const SizedBox(width: 4),
                                  Icon(CupertinoIcons.checkmark_circle_fill, size: 12.5, color: t.ok),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              spec.subtitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10.8, height: 1.28, color: t.text3),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            if (!twoCol) {
              return Column(
                children: [
                  for (final s in presets)
                    Padding(padding: const EdgeInsets.only(bottom: 8), child: buildCard(s)),
                ],
              );
            }
            return Column(
              children: [
                for (int i = 0; i < presets.length; i += 2) ...[
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: buildCard(presets[i])),
                        const SizedBox(width: 8),
                        Expanded(
                          child: i + 1 < presets.length
                              ? buildCard(presets[i + 1])
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ),
                  ),
                  if (i + 2 < presets.length) const SizedBox(height: 8),
                ],
              ],
            );
          },
        ),
        const SizedBox(height: 16),

        // C. Collapsible & Searchable All Other Built-in Providers (Zero visual clutter!)
        if (unconfigured.isNotEmpty) ...[
          _ModelFlatPlatter(
            borderRadius: 22,
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GrassBagListTile(
                  leading: _ModelFrostedIconBadge(
                    icon: CupertinoIcons.search,
                    accent: t.text2,
                    size: 32,
                    radius: 10,
                    iconSize: 15,
                  ),
                  title: Text(
                    '更多内置渠道 (${unconfigured.length})',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  subtitle: const Text('按名称搜索 Groq、Mistral、xAI、SiliconFlow、Bedrock 等'),
                  trailing: AnimatedRotation(
                    turns: _showAllBuiltin ? 0.5 : 0.0,
                    duration: GrassBagMotion.duration(context, GrassBagMotion.disclosureDuration),
                    curve: Curves.easeOutCubic,
                    child: Icon(
                      CupertinoIcons.chevron_down,
                      size: 14,
                      color: t.text3,
                    ),
                  ),
                  onTap: () => setState(() => _showAllBuiltin = !_showAllBuiltin),
                ),
                GrassBagSmoothDisclosure(
                  expanded: _showAllBuiltin,
                  fade: false,
                  child: _showAllBuiltin
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Divider(height: 0.5, color: t.sep),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                    child: GrassBagGlassSearchBar(
                      controller: _providerSearchCtrl,
                      placeholder: '搜索渠道名称或密钥标识…',
                      tier: state.glassTier,
                      insideGlass: true,
                      onChanged: (v) {
                        _providerSearchTimer?.cancel();
                        if (v.isEmpty) {
                          if (_providerSearch.isNotEmpty) {
                            setState(() {
                              _providerSearch = '';
                              _builtinProvidersLimit = 40;
                            });
                          }
                          return;
                        }
                        _providerSearchTimer = Timer(const Duration(milliseconds: 120), () {
                          if (mounted && _providerSearch != v) {
                            setState(() {
                              _providerSearch = v;
                              _builtinProvidersLimit = 40;
                            });
                          }
                        });
                      },
                    ),
                  ),
                  if (filteredUnconfigured.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '未找到匹配「$_providerSearch」的内置渠道',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12.5, color: t.text3),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              GrassBagPrimaryGlassButton(
                                label: '用「${_providerSearch.trim()}」新建自定义渠道',
                                icon: CupertinoIcons.plus_circle,
                                height: 34,
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                tier: state.glassTier,
                                insideGlass: true,
                                onTap: () => showVisualProviderEditorSheet(
                                  context,
                                  providerId: '',
                                  settingsNs: codec.multiProviderNamespace,
                                  initialDisplayName: _providerSearch.trim(),
                                  initialBaseUrl: '',
                                  initialEnvRef: '',
                                  initialProtocol: 'openai-completions',
                                  isCustomNew: true,
                                ),
                              ),
                              GrassBagSecondaryGlassButton(
                                label: '清除搜索',
                                height: 34,
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                tier: state.glassTier,
                                insideGlass: true,
                                onTap: () {
                                  _providerSearchTimer?.cancel();
                                  _providerSearchCtrl.clear();
                                  setState(() => _providerSearch = '');
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else ...[
                    for (int i = 0; i < math.min(filteredUnconfigured.length, _builtinProvidersLimit); i++) ...[
                      Builder(
                        builder: (_) {
                          final p = filteredUnconfigured[i];
                          return GrassBagListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
                            title: Text(p.name, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.text)),
                            subtitle: Text(
                              p.baseUrl.isNotEmpty ? '${p.envRef} · ${p.baseUrl}' : p.envRef,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: _ModelNeutralPill(
                              accent: t.primary,
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                              child: Text(
                                '配置',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.isDark
                                      ? Color.lerp(t.primary, Colors.white, 0.24)!
                                      : t.primary,
                                ),
                              ),
                            ),
                            onTap: () {
                              if (p.isAccountManaged) {
                                unawaited(launchDeepSeekSignInFlow(context, ref));
                                return;
                              }
                              if (p.isPluginManaged) {
                                final pluginNs = state.effectiveDshNamespaces
                                    .where((n) => n.ns == p.settingsNs)
                                    .firstOrNull;
                                if (pluginNs != null) {
                                  showDshNamespaceEditorSheet(context, ref, pluginNs);
                                }
                                return;
                              }
                              final inferredProto = resolveProviderApiProtocol(
                                providerId: p.id,
                                baseUrl: p.baseUrl,
                                codec: codec,
                              );
                              showVisualProviderEditorSheet(
                                context,
                                providerId: p.id,
                                settingsNs: p.settingsNs,
                                initialDisplayName: p.name,
                                initialBaseUrl: p.baseUrl,
                                initialEnvRef: p.envRef,
                                initialProtocol: inferredProto,
                                isCustomNew: false,
                              );
                            },
                          );
                        },
                      ),
                      if (i < math.min(filteredUnconfigured.length, _builtinProvidersLimit) - 1)
                        Divider(height: 0.5, indent: 15, endIndent: 15, color: t.sep),
                    ],
                    if (filteredUnconfigured.length > _builtinProvidersLimit) ...[
                      Divider(height: 0.5, color: t.sep),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        child: GrassBagSecondaryGlassButton(
                          label: '展开更多渠道（还有 ${filteredUnconfigured.length - _builtinProvidersLimit} 个）',
                          icon: CupertinoIcons.chevron_down,
                          height: 34,
                          tier: state.glassTier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () => setState(() => _builtinProvidersLimit += 50),
                        ),
                      ),
                    ],
                  ],
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],

        // D. Low-level Raw Engine Schemas (Tucked cleanly at bottom for power users)
        if (llmNamespaces.isNotEmpty)
          _ModelFlatPlatter(
            borderRadius: 22,
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GrassBagListTile(
                  leading: _ModelFrostedIconBadge(
                    icon: CupertinoIcons.slider_horizontal_3,
                    accent: t.text3,
                    size: 30,
                    radius: 9.5,
                    iconSize: 14,
                  ),
                  title: Text(
                    '高级引擎参数（开发者）',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.text2),
                  ),
                  subtitle: Text('${llmNamespaces.length} 个底层配置模块 · 超时、兼容性开关与源码'),
                  trailing: AnimatedRotation(
                    turns: _showRawSchemas ? 0.5 : 0.0,
                    duration: GrassBagMotion.duration(context, GrassBagMotion.disclosureDuration),
                    curve: Curves.easeOutCubic,
                    child: Icon(
                      CupertinoIcons.chevron_down,
                      size: 13.5,
                      color: t.text3,
                    ),
                  ),
                  onTap: () => setState(() => _showRawSchemas = !_showRawSchemas),
                ),
                GrassBagSmoothDisclosure(
                  expanded: _showRawSchemas,
                  fade: false,
                  child: _showRawSchemas
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Divider(height: 0.5, color: t.sep),
                            for (int i = 0; i < llmNamespaces.length; i++) ...[
                              GrassBagListTile(
                                contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
                                title: Text(llmNamespaces[i].title, style: TextStyle(fontSize: 13.5, color: t.text)),
                                subtitle: Text(llmNamespaces[i].ns, style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text3)),
                                showChevron: true,
                                onTap: () => showDshNamespaceEditorSheet(context, ref, llmNamespaces[i]),
                              ),
                              if (i < llmNamespaces.length - 1)
                                Divider(height: 0.5, indent: 15, endIndent: 15, color: t.sep),
                            ],
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildAllModelsTab(
    BuildContext context, {
    required GrassBagAppState state,
    required GrassBagController ctrl,
    required GrassBagTokens t,
    required List<ModelCatalogGroup> groups,
    required int totalModels,
  }) {
    final kernelShortName = state.kernel.descriptor.effectiveShortName;
    if (groups.isEmpty) {
      final connected = state.connectionPhase == ConnectionPhase.connected;
      return _ModelFramelessEmptyHero(
        badgeKey: const ValueKey('model-config-all-models-empty-badge'),
        icon: connected ? CupertinoIcons.sparkles : CupertinoIcons.wifi_exclamationmark,
        accent: connected ? t.primary : t.warn,
        title: connected ? '暂未加载到可用模型' : '尚未连接到 $kernelShortName 主机',
        subtitle: connected
            ? '在「模型渠道」配置 DeepSeek、OpenAI、Claude 或中转站密钥，保存后自动同步。'
            : '连接运行中的 $kernelShortName 主机后将自动同步全部可用模型目录。',
        topPadding: 96,
        bottomPadding: 48,
        actions: [
          GrassBagSecondaryGlassButton(
            label: connected ? '去配置模型渠道' : '重新探测主机',
            icon: connected ? CupertinoIcons.plus_circle : CupertinoIcons.refresh,
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            tier: state.glassTier,
            accentForeground: true,
            onTap: () {
              if (connected) {
                setState(() {
                  _prevTabIndex = _tabIndex;
                  _tabIndex = 0;
                });
              } else {
                ctrl.probeAndRefreshHost(state.activeHostId);
              }
            },
          ),
          if (!connected && widget.onOpenHostSettings != null)
            GrassBagSecondaryGlassButton(
              label: '前往主机管理',
              icon: CupertinoIcons.tray_2_fill,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              tier: state.glassTier,
              onTap: widget.onOpenHostSettings,
            ),
        ],
      );
    }

    final credById = <String, ProviderCredentialItem>{
      for (final p in state.providerCredentials) p.id: p,
    };
    final routableIds = state.routableProviders.toSet();
    final activeGroupFilter = (_modelGroupFilter != null && groups.any((g) => g.id == _modelGroupFilter))
        ? _modelGroupFilter
        : null;
    final q = _modelSearch.trim().toLowerCase();
    final visibleEntries = <(ModelCatalogGroup, ModelCatalogEntry)>[];
    for (final g in groups) {
      if (activeGroupFilter != null && g.id != activeGroupFilter) continue;
      for (final m in g.models) {
        if (q.isEmpty ||
            m.name.toLowerCase().contains(q) ||
            m.id.toLowerCase().contains(q) ||
            m.description.toLowerCase().contains(q) ||
            g.name.toLowerCase().contains(q)) {
          visibleEntries.add((g, m));
        }
      }
    }

    // Hoist effective active model resolution ONCE outside the N-row loop (eliminates O(N^2) scan!).
    final eff = state.effectiveActiveModelEntry;
    final effId = eff?.id ?? state.activeModelId;
    final effProv = eff?.providerId ?? state.activeModelProvider;
    final shownModelsCount = math.min(visibleEntries.length, _allModelsLimit);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGlassSearchBar(
          controller: _modelSearchCtrl,
          placeholder: '全局搜索全部 $totalModels 个模型或渠道…',
          tier: state.glassTier,
          insideGlass: true,
          onChanged: (v) {
            _modelSearchTimer?.cancel();
            if (v.isEmpty) {
              if (_modelSearch.isNotEmpty) {
                setState(() {
                  _modelSearch = '';
                  _allModelsLimit = 60;
                });
              }
              return;
            }
            _modelSearchTimer = Timer(const Duration(milliseconds: 120), () {
              if (mounted && _modelSearch != v) {
                setState(() {
                  _modelSearch = v;
                  _allModelsLimit = 60;
                });
              }
            });
          },
        ),
        if (groups.length > 1) ...[
          const SizedBox(height: 10),
          _ModelEdgeFadeMask(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.hardEdge,
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.only(right: 22),
              child: Row(
                children: [
                  _FilterPill(
                    label: '全部 ($totalModels)',
                    active: activeGroupFilter == null,
                    onTap: () => setState(() {
                      _modelGroupFilter = null;
                      _allModelsLimit = 60;
                    }),
                  ),
                  for (final g in groups) ...[
                    const SizedBox(width: 6),
                    _FilterPill(
                      label: '${g.name} (${g.models.length})',
                      active: activeGroupFilter == g.id,
                      onTap: () => setState(() {
                        _modelGroupFilter = g.id;
                        _allModelsLimit = 60;
                      }),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (visibleEntries.isEmpty)
          _ModelFramelessEmptyHero(
            badgeKey: const ValueKey('model-config-search-empty-badge'),
            icon: CupertinoIcons.search,
            accent: t.text2,
            title: _modelSearch.trim().isNotEmpty
                ? '未找到匹配「$_modelSearch」的模型'
                : '当前筛选下暂无可用模型',
            subtitle: '请尝试其他关键词，或清除当前筛选条件查看全部模型。',
            topPadding: 24,
            bottomPadding: 30,
            actions: [
              GrassBagSecondaryGlassButton(
                label: '清除搜索与筛选',
                icon: CupertinoIcons.clear_circled,
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                tier: state.glassTier,
                accentForeground: true,
                onTap: () {
                  _modelSearchTimer?.cancel();
                  _modelSearchCtrl.clear();
                  setState(() {
                    _modelSearch = '';
                    _modelGroupFilter = null;
                    _allModelsLimit = 60;
                  });
                },
              ),
            ],
          )
        else
          _ModelFlatPlatter(
            borderRadius: 22,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (int i = 0; i < shownModelsCount; i++) ...[
                  Builder(
                    builder: (_) {
                      final g = visibleEntries[i].$1;
                      final m = visibleEntries[i].$2;
                      final selected = effId == m.id &&
                          (effProv.isEmpty || effProv == g.id);
                      final cred = credById[g.id];
                      final isRoutable =
                          routableIds.contains(g.id) || (cred?.configured ?? false);
                      final codec = state.kernel.providerCodec;
                      final canEditParams = cred != null &&
                          codec.isMultiProviderNamespace(cred.settingsNs) &&
                          !cred.isPluginManaged &&
                          !cred.isAccountManaged;
                      final ctxTag = _formatCtxWindow(m.contextWindow);
                      final activeTint = t.isDark
                          ? Color.lerp(t.primary, Colors.white, 0.24)!
                          : t.primary;
                      return GrassBagListTile(
                        selected: false,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 10),
                        title: Text(
                          m.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                            letterSpacing: -0.15,
                            color: selected ? activeTint : t.text,
                          ),
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 5,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 120),
                                  child: _ModelNeutralPill(
                                    accent: selected ? t.primary : null,
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
                                    child: Text(
                                      g.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w500,
                                        color: selected ? activeTint : t.text2,
                                      ),
                                    ),
                                  ),
                                ),
                                if (!isRoutable)
                                  _ModelNeutralPill(
                                    accent: t.warn,
                                    padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
                                    child: Text(
                                      '需配置密钥',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: t.isDark
                                            ? Color.lerp(t.warn, Colors.white, 0.2)!
                                            : t.warn,
                                      ),
                                    ),
                                  )
                                else if (ctxTag.isNotEmpty)
                                  _ModelNeutralPill(
                                    padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
                                    child: Text(
                                      ctxTag,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 10,
                                        fontWeight: FontWeight.w500,
                                        color: t.text3,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 3.5),
                            Text(
                              m.description.isNotEmpty
                                  ? m.description
                                  : '${m.id}${m.supportsReasoning ? ' · 支持思考深度' : ''}${m.supportsImage ? ' · 识图' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: t.text3,
                              ),
                            ),
                          ],
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (canEditParams)
                              Tooltip(
                                message: '编辑模型参数',
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => showModelParamsEditorSheet(
                                    context,
                                    providerId: g.id,
                                    entry: m,
                                  ),
                                  child: SizedBox(
                                    width: 42,
                                    height: 42,
                                    child: Center(
                                      child: Icon(
                                        CupertinoIcons.slider_horizontal_3,
                                        size: 16.5,
                                        color: t.text3,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (selected)
                              Icon(CupertinoIcons.checkmark_circle_fill, size: 19, color: t.primary),
                          ],
                        ),
                        onTap: () {
                          if (!isRoutable) {
                            if (g.id == 'deepseek-account' || cred?.isAccountManaged == true) {
                              unawaited(launchDeepSeekSignInFlow(context, ref));
                            } else if (cred?.isPluginManaged == true) {
                              final pluginNs = state.effectiveDshNamespaces
                                  .where((n) => n.ns == cred!.settingsNs)
                                  .firstOrNull;
                              if (pluginNs != null) {
                                showDshNamespaceEditorSheet(context, ref, pluginNs);
                              } else {
                                ctrl.showToast('该模型由插件提供，请先在插件中心完成登录或配置', tone: ToastTone.info);
                              }
                            } else {
                              final targetCred = cred;
                              showVisualProviderEditorSheet(
                                context,
                                providerId: g.id,
                                settingsNs: targetCred?.settingsNs ?? codec.multiProviderNamespace,
                                initialDisplayName: targetCred?.name ?? g.name,
                                initialBaseUrl: targetCred?.baseUrl ?? '',
                                initialEnvRef: targetCred?.envRef ?? '',
                                initialProtocol: resolveProviderApiProtocol(
                                  providerId: g.id,
                                  baseUrl: targetCred?.baseUrl ?? '',
                                  codec: codec,
                                ),
                                isCustomNew: false,
                              );
                            }
                            return;
                          }
                          ctrl.setModel(
                            m.name,
                            m.shortLabel,
                            provider: g.id,
                            modelId: m.id,
                            effortId: m.efforts.any((e) => e.id == state.modelEffortId)
                                ? state.modelEffortId
                                : m.defaultEffort,
                          );
                        },
                      );
                    },
                  ),
                  if (i < shownModelsCount - 1)
                    Divider(height: 0.5, indent: 15, endIndent: 15, color: t.sep),
                ],
                if (visibleEntries.length > shownModelsCount) ...[
                  Divider(height: 0.5, color: t.sep),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: GrassBagSecondaryGlassButton(
                      label: '加载更多模型（还有 ${visibleEntries.length - shownModelsCount} 个）',
                      icon: CupertinoIcons.chevron_down,
                      height: 34,
                      tier: state.glassTier,
                      insideGlass: true,
                      accentForeground: true,
                      onTap: () => setState(() => _allModelsLimit += 80),
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

class _FilterPill extends StatelessWidget {
  const _FilterPill({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GrassBagFilterChip(
      label: label,
      selected: active,
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      fontSize: 12,
    );
  }
}

String _normalizeRelayBaseUrl(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(s)) {
    final lower = s.toLowerCase();
    final isLocalOrLan = lower.startsWith('localhost') ||
        lower.startsWith('127.') ||
        lower.startsWith('10.') ||
        lower.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[0-1])\.').hasMatch(lower);
    s = '${isLocalOrLan ? 'http' : 'https'}://$s';
  }
  s = s.replaceAll(RegExp(r'/+$'), '');
  // Strip accidentally pasted full API endpoint suffixes from provider docs.
  const endpointSuffixes = [
    '/chat/completions',
    '/responses',
    '/messages',
    '/models',
  ];
  final lower = s.toLowerCase();
  for (final suffix in endpointSuffixes) {
    if (lower.endsWith(suffix)) {
      s = s.substring(0, s.length - suffix.length).replaceAll(RegExp(r'/+$'), '');
      break;
    }
  }
  return s;
}

class _DirtyTracker {
  bool value = false;
}

/// All-in-One Visual Provider & Custom Model Workbench Sheet.
/// Owns its own [ConsumerState] `ref` and controllers (zero disposed-ref risk!).
void showVisualProviderEditorSheet(
  BuildContext context, {
  required String providerId,
  required String settingsNs,
  required String initialDisplayName,
  required String initialBaseUrl,
  required String initialEnvRef,
  String? initialProtocol,
  bool isCustomNew = false,
}) {
  final dirtyNotifier = _DirtyTracker();
  unawaited(
    showGrassBagSheet<void>(
      context,
      title: isCustomNew
          ? '添加自定义渠道'
          : '配置 ${initialDisplayName.isNotEmpty ? initialDisplayName : providerId}',
      subtitle: isCustomNew ? '选模板或手动填写接口信息' : null,
      expandable: true,
      scrollableBody: false,
      shrinkWrapBody: true,
      onWillDismiss: () async {
        if (!dirtyNotifier.value) return true;
        if (!context.mounted) return true;
        return showGrassBagConfirmDialog(
          context,
          title: '放弃更改？',
          message: '未保存的渠道配置将会丢失。',
          confirmLabel: '放弃',
          isDestructive: true,
        );
      },
      bodyBuilder: (_) => _VisualProviderEditorBody(
        outerContext: context,
        providerId: providerId,
        settingsNs: settingsNs,
        initialDisplayName: initialDisplayName,
        initialBaseUrl: initialBaseUrl,
        initialEnvRef: initialEnvRef,
        initialProtocol: initialProtocol,
        isCustomNew: isCustomNew,
        dirtyNotifier: dirtyNotifier,
      ),
    ),
  );
}

class _VisualProviderEditorBody extends ConsumerStatefulWidget {
  const _VisualProviderEditorBody({
    required this.outerContext,
    required this.providerId,
    required this.settingsNs,
    required this.initialDisplayName,
    required this.initialBaseUrl,
    required this.initialEnvRef,
    required this.initialProtocol,
    required this.isCustomNew,
    this.dirtyNotifier,
  });

  final BuildContext outerContext;
  final String providerId;
  final String settingsNs;
  final String initialDisplayName;
  final String initialBaseUrl;
  final String initialEnvRef;
  final String? initialProtocol;
  final bool isCustomNew;
  final _DirtyTracker? dirtyNotifier;

  @override
  ConsumerState<_VisualProviderEditorBody> createState() => _VisualProviderEditorBodyState();
}

class _VisualProviderEditorBodyState extends ConsumerState<_VisualProviderEditorBody> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _idCtrl;
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _envRefCtrl;

  // Inline "Add / Edit Model" mini-form controllers
  final TextEditingController _newModelIdCtrl = TextEditingController();
  final TextEditingController _newModelNameCtrl = TextEditingController();
  final TextEditingController _newModelCtxCtrl = TextEditingController(text: '200000');
  final TextEditingController _newModelMaxTokCtrl = TextEditingController(text: '16384');
  final TextEditingController _discoveredFilterCtrl = TextEditingController();
  int _newModelCtx = 200000;
  int _newModelMaxTok = 16384;
  bool _newModelVision = true;
  bool _newModelReasoning = false;
  Map<String, String?> _newModelEffortMap = <String, String?>{
    'off': null,
    'low': 'low',
    'medium': 'medium',
    'high': 'high',
  };
  bool _showAddModel = false;
  int? _editingModelIndex;
  Timer? _modelsDevDebounce;
  int _modelsDevReqSeq = 0;
  bool _modelsDevLoading = false;
  ModelsDevSpec? _modelsDevMatched;
  List<ModelsDevSpec> _modelsDevSuggestions = const [];
  bool _userEditedNewModelParams = false;
  List<Map<String, dynamic>> _discoveredPool = const [];
  final Set<String> _selectedDiscoveredIds = <String>{};
  bool _userTouchedDiscoveredSelection = false;
  bool _setAsDefaultAfterSave = false;

  late String _protocol;
  late final String _generatedFallbackId;
  bool _protocolManuallyPicked = false;
  bool _obscureKey = true;
  bool _showAdvancedEnv = false;
  bool _showEndpointSettings = true;
  bool _saving = false;
  bool _testingConnection = false;
  bool _discovering = false;
  String? _errorMsg;
  String? _probeSuccessMsg;
  String? _lastTplName;
  String? _lastTplModel;
  late List<Map<String, dynamic>> _models;
  late Set<String> _savedModelIds;

  bool _isBuiltinProvider(String pid) {
    if (pid == 'deepseek-official' || pid == 'deepseek-account') return true;
    final cred = ref
        .read(appProvider)
        .providerCredentials
        .where((p) => p.id == pid)
        .firstOrNull;
    return cred?.isBuiltin == true;
  }

  static const _kCustomQuickTemplates = <({
    String label,
    String name,
    String protocol,
    String baseUrl,
    String sampleModel,
  })>[
    (
      label: 'DeepSeek API',
      name: 'DeepSeek API',
      protocol: 'openai-completions',
      baseUrl: 'https://api.deepseek.com/v1',
      sampleModel: 'deepseek-chat',
    ),
    (
      label: 'OpenAI 中转',
      name: '我的 OpenAI 中转',
      protocol: 'openai-completions',
      baseUrl: '',
      sampleModel: 'gpt-4.1',
    ),
    (
      label: 'OpenRouter',
      name: 'OpenRouter',
      protocol: 'openai-completions',
      baseUrl: 'https://openrouter.ai/api/v1',
      sampleModel: 'anthropic/claude-sonnet-4',
    ),
    (
      label: 'SiliconFlow',
      name: 'SiliconFlow 硅基流动',
      protocol: 'openai-completions',
      baseUrl: 'https://api.siliconflow.cn/v1',
      sampleModel: 'deepseek-ai/DeepSeek-V3',
    ),
    (
      label: '阿里云百炼',
      name: '阿里云百炼 DashScope',
      protocol: 'openai-completions',
      baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
      sampleModel: 'qwen-max-latest',
    ),
    (
      label: '火山方舟',
      name: '火山方舟 Ark',
      protocol: 'openai-completions',
      baseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
      sampleModel: 'doubao-1-5-pro-32k-250115',
    ),
    (
      label: 'Moonshot Kimi',
      name: 'Moonshot Kimi',
      protocol: 'openai-completions',
      baseUrl: 'https://api.moonshot.cn/v1',
      sampleModel: 'kimi-k2-0711-preview',
    ),
    (
      label: 'Claude 中转',
      name: '我的 Claude 中转',
      protocol: 'anthropic-messages',
      baseUrl: '',
      sampleModel: 'claude-sonnet-4-5',
    ),
    (
      label: 'Ollama 本地',
      name: 'Ollama 本地模型',
      protocol: 'openai-completions',
      baseUrl: 'http://127.0.0.1:11434/v1',
      sampleModel: 'qwen2.5-coder:7b',
    ),
    (
      label: 'Gemini 兼容',
      name: 'Gemini 中转',
      protocol: 'openai-completions',
      baseUrl: '',
      sampleModel: 'gemini-2.5-pro',
    ),
  ];

  void _applyCustomTemplate(({
    String label,
    String name,
    String protocol,
    String baseUrl,
    String sampleModel,
  }) tpl) {
    setState(() {
      _errorMsg = null;
      final curName = _nameCtrl.text.trim();
      if (curName.isEmpty || curName == _lastTplName) {
        _nameCtrl.text = tpl.name;
      }
      _baseUrlCtrl.text = tpl.baseUrl;
      _protocol = tpl.protocol;
      _protocolManuallyPicked = true;
      // Keep endpoint settings expanded for relay templates with user-supplied URLs so users
      // never accidentally leak relay API keys to an official endpoint!
      _showEndpointSettings = tpl.baseUrl.isEmpty;
      final curModel = _newModelIdCtrl.text.trim();
      if (curModel.isEmpty || curModel == _lastTplModel) {
        _newModelIdCtrl.text = tpl.sampleModel;
      }
      _lastTplName = tpl.name;
      _lastTplModel = tpl.sampleModel;
    });
    _markDirty();
  }

  void _markDirty() {
    final dn = widget.dirtyNotifier;
    if (dn != null && !dn.value) {
      dn.value = true;
    }
  }

  ProviderCodecPort get _codec => ref.read(appProvider).kernel.providerCodec;

  void _maybeInferProtocolFromUrl(String url) {
    _markDirty();
    if (_protocolManuallyPicked || !_codec.isMultiProviderNamespace(widget.settingsNs)) return;
    final lower = url.trim().toLowerCase();
    String? inferred;
    if (lower.contains('anthropic')) {
      inferred = 'anthropic-messages';
    } else if (lower.contains('openai.com') && widget.providerId == 'openai') {
      inferred = 'openai-responses';
    } else if (_protocol == 'anthropic-messages' && lower.isNotEmpty) {
      inferred = 'openai-completions';
    }
    if (inferred != null && inferred != _protocol) {
      setState(() => _protocol = inferred!);
    }
  }

  Future<void> _discoverModels({bool testOnly = false}) async {
    if (_discovering || _testingConnection || _saving) return;
    final rawBaseUrl = _baseUrlCtrl.text.trim();
    if (rawBaseUrl.isEmpty) {
      setState(() => _errorMsg = '请先填写 API 地址 (Base URL) 后再测试或拉取模型列表');
      return;
    }
    final baseUrl = _normalizeRelayBaseUrl(rawBaseUrl);
    final parsed = Uri.tryParse(baseUrl);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      setState(() => _errorMsg = 'API 地址格式无效，请检查域名或端口（例如 https://api.example.com/v1）');
      return;
    }
    if (baseUrl != rawBaseUrl) {
      _baseUrlCtrl.text = baseUrl;
    }
    setState(() {
      if (testOnly) {
        _testingConnection = true;
      } else {
        _discovering = true;
      }
      _errorMsg = null;
      _probeSuccessMsg = null;
    });
    final pid = _derivedProviderId();
    final existingCred = ref
        .read(appProvider)
        .providerCredentials
        .where((p) => p.id == widget.providerId)
        .firstOrNull;
    final alreadyHasKey = !widget.isCustomNew &&
        (existingCred?.configured ?? false) &&
        existingCred?.maskedKey != '免密钥端点';
    final typedKey = _apiKeyCtrl.text.trim();
    final initialNormUrl = widget.initialBaseUrl.trim().isEmpty
        ? ''
        : _normalizeRelayBaseUrl(widget.initialBaseUrl.trim());
    final baseUrlChanged =
        initialNormUrl.isNotEmpty && baseUrl.toLowerCase() != initialNormUrl.toLowerCase();
    // Avoid HTTP 403 credential_base_url_mismatch on gbridge: never send stored apiKeyEnv for
    // brand-new keyless endpoints (Ollama/vLLM) or when Base URL changed without re-entering key!
    if (alreadyHasKey && typedKey.isEmpty && baseUrlChanged) {
      setState(() {
        _testingConnection = false;
        _discovering = false;
        _errorMsg = '修改 API 地址后请重新填入 API Key 再测试连通，或先保存配置';
      });
      return;
    }
    final canResolveStoredEnv =
        !widget.isCustomNew && alreadyHasKey && typedKey.isEmpty && !baseUrlChanged;
    List<Map<String, dynamic>> discovered = const [];
    String? discoverError;
    var discoverReachable = false;
    try {
      final res = await ref.read(appProvider.notifier).discoverProviderModels(
            providerId: pid,
            apiProtocol: _protocol,
            baseUrl: baseUrl,
            settingsNs: widget.settingsNs,
            apiKeyValue: typedKey,
            envRef: canResolveStoredEnv ? _derivedEnvRef(pid) : null,
            testOnly: testOnly,
          );
      if (res.resolvedBaseUrl != null &&
          res.resolvedBaseUrl!.isNotEmpty &&
          res.resolvedBaseUrl != _baseUrlCtrl.text.trim()) {
        _baseUrlCtrl.text = res.resolvedBaseUrl!;
        _markDirty();
      }
      discovered = res.models;
      discoverError = res.error;
      discoverReachable = res.reachable;
      // Best-effort enrich discovered `/v1/models` items with accurate models.dev parameters
      // while keeping the busy indicator active and capped to a short timeout.
      if (!testOnly && discovered.isNotEmpty) {
        final catalog = await ModelsDevCatalogService.instance
            .loadCatalog()
            .timeout(const Duration(seconds: 2), onTimeout: () => const <ModelsDevSpec>[])
            .catchError((_) => const <ModelsDevSpec>[]);
        discovered = [
          for (final raw in discovered)
            () {
              final copy = Map<String, dynamic>.from(raw);
              final mid = copy['id']?.toString() ?? '';
              final hadLegacyReasoning = copy.remove('reasoning') == true;
              final spec = catalog.isEmpty ? null : ModelsDevCatalogService.matchInList(catalog, mid);
              if (spec != null) {
                if ((copy['name']?.toString().trim().isEmpty ?? true) || copy['name'] == mid) {
                  copy['name'] = spec.name;
                }
                if (spec.contextWindow != null && spec.contextWindow! > 0) {
                  copy['contextWindow'] = spec.contextWindow;
                }
                if (spec.maxOutputTokens != null && spec.maxOutputTokens! > 0) {
                  copy['maxTokens'] = spec.maxOutputTokens;
                }
                copy['input'] = spec.supportsImage ? const ['text', 'image'] : const ['text'];
                if (spec.reasoning || spec.reasoningEfforts.isNotEmpty) {
                  copy['reasoningEfforts'] = _codec.serializeReasoningEffortMap(
                    _codec.reasoningEffortsFromExternalNames(spec.reasoningEfforts),
                  );
                }
              } else if (hadLegacyReasoning && copy['reasoningEfforts'] == null) {
                copy['reasoningEfforts'] = _codec.serializeReasoningEffortMap(const <String, String?>{
                  'off': null,
                  'low': 'low',
                  'medium': 'medium',
                  'high': 'high',
                });
              }
              return copy;
            }(),
        ];
      }
    } finally {
      if (mounted) {
        setState(() {
          _testingConnection = false;
          _discovering = false;
        });
      }
    }
    if (!mounted) return;
    setState(() {
      if (!discoverReachable) {
        _errorMsg = discoverError?.isNotEmpty == true
            ? discoverError
            : '未能连接到该接口，请检查 Base URL、协议类型或 API 密钥是否正确；也可在下方手动填写模型 ID。';
        if (_models.isEmpty) {
          _showAddModel = true;
        }
      } else if (discovered.isEmpty) {
        _probeSuccessMsg = '接口连通正常，但未返回可用模型列表，可在下方手动填写模型 ID。';
        if (_models.isEmpty) {
          _showAddModel = true;
        }
      } else {
        _probeSuccessMsg = '连通正常，发现 ${discovered.length} 个模型';
        final existingIds = _models.map((m) => m['id']?.toString()).toSet();
        final fresh = discovered
            .where((m) {
              final id = m['id']?.toString() ?? '';
              return id.isNotEmpty && !existingIds.contains(id);
            })
            .toList(growable: false);
        final isBuiltin = !widget.isCustomNew && _isBuiltinProvider(pid);
        if (!testOnly) {
          if (!isBuiltin && fresh.length <= 6) {
            if (fresh.isNotEmpty) {
              _models.addAll(fresh);
              _markDirty();
              if (_editingModelIndex == null) {
                _newModelIdCtrl.clear();
                _newModelNameCtrl.clear();
                _showAddModel = false;
              }
            }
            _discoveredPool = const [];
            _selectedDiscoveredIds.clear();
          } else {
            _discoveredPool = fresh;
            _selectedDiscoveredIds.clear();
            if (!isBuiltin) {
              _selectedDiscoveredIds.addAll(fresh.take(5).map((m) => m['id'].toString()));
            }
          }
        } else if (fresh.isNotEmpty && _codec.isMultiProviderNamespace(widget.settingsNs)) {
          _discoveredPool = fresh;
          _selectedDiscoveredIds.clear();
        }
      }
    });
  }

  void _commitSelectedDiscoveredModels({bool all = false}) {
    if (_discoveredPool.isEmpty) return;
    final existingIds = _models.map((m) => m['id']?.toString()).toSet();
    final toAdd = all
        ? _discoveredPool
        : _discoveredPool.where((m) => _selectedDiscoveredIds.contains(m['id']?.toString()));
    setState(() {
      for (final m in toAdd) {
        final id = m['id']?.toString() ?? '';
        if (id.isNotEmpty && !existingIds.contains(id)) {
          _models.add(Map<String, dynamic>.from(m));
          existingIds.add(id);
        }
      }
      _discoveredPool = const [];
      _selectedDiscoveredIds.clear();
      _discoveredFilterCtrl.clear();
      if (_models.isNotEmpty && _editingModelIndex == null) {
        _newModelIdCtrl.clear();
        _newModelNameCtrl.clear();
        _showAddModel = false;
      }
    });
    _markDirty();
  }

  @override
  void initState() {
    super.initState();
    _generatedFallbackId = 'custom-${DateTime.now().millisecondsSinceEpoch % 100000}';
    _nameCtrl = TextEditingController(text: widget.initialDisplayName);
    _idCtrl = TextEditingController(text: widget.providerId);
    _baseUrlCtrl = TextEditingController(text: widget.initialBaseUrl);
    _apiKeyCtrl = TextEditingController();
    _envRefCtrl = TextEditingController(text: widget.initialEnvRef);
    final state = ref.read(appProvider);
    final codec = state.kernel.providerCodec;
    _protocol = codec.resolveApiProtocol(
      explicit: widget.initialProtocol,
      providerId: widget.providerId,
      baseUrl: widget.initialBaseUrl,
    );

    if (!codec.isMultiProviderNamespace(widget.settingsNs) &&
        !codec.isManagedOrReadonlyNamespace(widget.settingsNs)) {
      final directNs = state.effectiveDshNamespaces
          .where((n) => n.ns == widget.settingsNs)
          .firstOrNull;
      if (directNs != null) {
        final conn =
            codec.extractDirectNamespaceConnection(directNs.ns, directNs.value);
        if (_baseUrlCtrl.text.isEmpty && conn.baseUrl.isNotEmpty) {
          _baseUrlCtrl.text = conn.baseUrl;
        }
        if (_envRefCtrl.text.isEmpty && conn.envRef.isNotEmpty) {
          _envRefCtrl.text = conn.envRef;
        }
      }
    }

    final piAiNs = state.effectiveDshNamespaces
        .where((n) => codec.isMultiProviderNamespace(n.ns))
        .firstOrNull;
    final existingCfg = (piAiNs != null && widget.providerId.isNotEmpty)
        ? codec.extractProviderEntry(piAiNs.value, widget.providerId)
        : null;
    if (existingCfg != null && existingCfg['api'] is String) {
      final savedApi = existingCfg['api'].toString().trim();
      if (codec.isSupportedApiProtocol(savedApi)) {
        _protocol = savedApi;
      }
    }
    if (existingCfg != null && existingCfg['baseURL'] is String && _baseUrlCtrl.text.isEmpty) {
      _baseUrlCtrl.text = existingCfg['baseURL'].toString();
    }
    if (existingCfg != null && existingCfg['apiKeyEnv'] is String && _envRefCtrl.text.isEmpty) {
      _envRefCtrl.text = existingCfg['apiKeyEnv'].toString();
    }
    final rawModels = existingCfg?['models'];
    _models = rawModels is List
        ? rawModels
            .whereType<Map<dynamic, dynamic>>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList()
        : <Map<String, dynamic>>[];
    _savedModelIds = _models
        .map((m) => m['id']?.toString() ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();

    final initCred = state.providerCredentials
        .where((p) => p.id == widget.providerId)
        .firstOrNull;
    _setAsDefaultAfterSave = widget.isCustomNew ||
        !(initCred?.configured ?? false) ||
        !state.hasAvailableModels;

    // When connected, keep the manual Add Model form collapsed so the 1-tap auto-discover CTA leads;
    // when offline (auto-discover unavailable), open it immediately so manual entry is ready.
    if (widget.isCustomNew && state.connectionPhase != ConnectionPhase.connected) {
      _showAddModel = true;
    }
  }

  @override
  void dispose() {
    _modelsDevDebounce?.cancel();
    _nameCtrl.dispose();
    _idCtrl.dispose();
    _baseUrlCtrl.dispose();
    _apiKeyCtrl.dispose();
    _envRefCtrl.dispose();
    _newModelIdCtrl.dispose();
    _newModelNameCtrl.dispose();
    _newModelCtxCtrl.dispose();
    _newModelMaxTokCtrl.dispose();
    _discoveredFilterCtrl.dispose();
    super.dispose();
  }

  void _scheduleNewModelLookup(String query, {bool forceFill = false}) {
    _modelsDevDebounce?.cancel();
    final q = query.trim();
    if (q.length < 2) {
      if (forceFill) {
        ref.read(appProvider.notifier).showToast('请先输入至少 2 个字符的模型 ID', tone: ToastTone.info);
      }
      if (_modelsDevSuggestions.isNotEmpty || _modelsDevMatched != null || _modelsDevLoading) {
        setState(() {
          _modelsDevSuggestions = const [];
          _modelsDevMatched = null;
          _modelsDevLoading = false;
        });
      }
      return;
    }
    _modelsDevDebounce = Timer(Duration(milliseconds: forceFill ? 10 : 420), () {
      unawaited(_runNewModelLookup(q, forceFill: forceFill));
    });
  }

  Future<void> _runNewModelLookup(String query, {bool forceFill = false}) async {
    final seq = ++_modelsDevReqSeq;
    if (mounted) setState(() => _modelsDevLoading = true);
    final results = await Future.wait([
      ModelsDevCatalogService.instance.lookupModel(query),
      ModelsDevCatalogService.instance.searchSuggestions(query, limit: 5),
    ]);
    if (!mounted || seq != _modelsDevReqSeq) return;
    var matched = results[0] as ModelsDevSpec?;
    var suggestions = results[1] as List<ModelsDevSpec>;
    if (matched == null && suggestions.isEmpty) {
      final hostRes = await ref.read(appProvider.notifier).lookupHostModelAutocomplete(
            query,
            providerId: _idCtrl.text.trim(),
            baseUrl: _baseUrlCtrl.text.trim(),
          );
      if (!mounted || seq != _modelsDevReqSeq) return;
      if (hostRes != null) {
        matched = hostRes.matched;
        suggestions = hostRes.suggestions;
      }
    }
    setState(() {
      _modelsDevLoading = false;
      _modelsDevSuggestions = suggestions;
      if (matched != null) {
        final shouldAutoApply = forceFill || (!_userEditedNewModelParams && _editingModelIndex == null);
        if (shouldAutoApply) {
          _applyModelsDevSpecToNewForm(matched, overwriteId: false);
        } else {
          _modelsDevMatched = matched;
        }
      } else {
        _modelsDevMatched = null;
      }
    });
    if (forceFill && matched == null) {
      ref.read(appProvider.notifier).showToast(
            suggestions.isEmpty
                ? 'models.dev 未收录该模型 ID，可手动调整下方参数'
                : '未精确匹配到该模型，可从下方候选条目点选填充',
            tone: ToastTone.info,
          );
    }
  }

  void _applyModelsDevSpecToNewForm(ModelsDevSpec spec, {required bool overwriteId}) {
    _markDirty();
    if (overwriteId) {
      _newModelIdCtrl.text = spec.id;
    }
    if (spec.name.isNotEmpty) {
      _newModelNameCtrl.text = spec.name;
    }
    if (spec.contextWindow != null && spec.contextWindow! > 0) {
      _newModelCtx = spec.contextWindow!;
      _newModelCtxCtrl.text = '${spec.contextWindow}';
    }
    if (spec.maxOutputTokens != null && spec.maxOutputTokens! > 0) {
      _newModelMaxTok = spec.maxOutputTokens!;
      _newModelMaxTokCtrl.text = '${spec.maxOutputTokens}';
    }
    _newModelVision = spec.supportsImage;
    _newModelReasoning = spec.reasoning || spec.reasoningEfforts.isNotEmpty;
    if (_newModelReasoning) {
      _newModelEffortMap = _codec.reasoningEffortsFromExternalNames(spec.reasoningEfforts);
    }
    _modelsDevMatched = spec;
    _errorMsg = null;
  }

  String _derivedProviderId() {
    if (!widget.isCustomNew && widget.providerId.isNotEmpty) return widget.providerId;
    final explicit = _idCtrl.text.trim();
    if (explicit.isNotEmpty) {
      final clean = explicit
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
          .replaceAll(RegExp(r'^-+|-+$'), '');
      if (clean.isNotEmpty) return clean;
    }
    final fromName = _nameCtrl.text
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (fromName.isNotEmpty) {
      final existingIds = ref.read(appProvider).providerCredentials.map((p) => p.id.toLowerCase()).toSet();
      if (!existingIds.contains(fromName)) return fromName;
      final customCandidate = '$fromName-custom';
      if (!existingIds.contains(customCandidate)) return customCandidate;
      for (var i = 2; i < 100; i++) {
        final numbered = '$fromName-$i';
        if (!existingIds.contains(numbered)) return numbered;
      }
    }
    return _generatedFallbackId;
  }

  String _derivedEnvRef(String pid) {
    final raw = _envRefCtrl.text.trim().isNotEmpty
        ? _envRefCtrl.text.trim()
        : '${pid.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]+'), '_')}_API_KEY';
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_').replaceAll(RegExp(r'^_+'), '');
    if (cleaned.isEmpty) return 'CUSTOM_API_KEY';
    if (RegExp(r'^[0-9]').hasMatch(cleaned)) return 'P_$cleaned';
    return cleaned;
  }

  void _startEditingModel(int index) {
    final m = _models[index];
    final ctx = (m['contextWindow'] as num?)?.toInt() ?? 128000;
    final maxTok = (m['maxTokens'] as num?)?.toInt() ?? 16384;
    final rawInput = m['input'];
    final hasVision = rawInput is List && rawInput.any((e) => e.toString().toLowerCase().contains('image'));
    final rawEfforts = m['reasoningEfforts'];
    final hasReasoning = m['reasoning'] == true ||
        (rawEfforts is Map && rawEfforts.isNotEmpty);
    final parsedEffortMap = _codec.normalizeReasoningEffortMap(rawEfforts);
    setState(() {
      _editingModelIndex = index;
      _showAddModel = true;
      _errorMsg = null;
      _userEditedNewModelParams = true;
      _modelsDevMatched = null;
      _modelsDevSuggestions = const [];
      _newModelIdCtrl.text = m['id']?.toString() ?? '';
      _newModelNameCtrl.text = m['name']?.toString() ?? '';
      _newModelCtx = ctx;
      _newModelCtxCtrl.text = '$ctx';
      _newModelMaxTok = maxTok;
      _newModelMaxTokCtrl.text = '$maxTok';
      _newModelVision = hasVision;
      _newModelReasoning = hasReasoning;
      _newModelEffortMap = parsedEffortMap;
    });
  }

  void _cancelEditingModel() {
    _modelsDevDebounce?.cancel();
    setState(() {
      _editingModelIndex = null;
      _userEditedNewModelParams = false;
      _modelsDevMatched = null;
      _modelsDevSuggestions = const [];
      _newModelIdCtrl.clear();
      _newModelNameCtrl.clear();
      _newModelCtx = 200000;
      _newModelCtxCtrl.text = '200000';
      _newModelMaxTok = 16384;
      _newModelMaxTokCtrl.text = '16384';
      _newModelVision = true;
      _newModelReasoning = false;
      _newModelEffortMap = <String, String?>{
        'off': null,
        'low': 'low',
        'medium': 'medium',
        'high': 'high',
      };
      _showAddModel = false;
    });
  }

  bool _addCustomModel() {
    final id = _newModelIdCtrl.text.trim();
    if (id.isEmpty) {
      setState(() => _errorMsg = '请先填写模型 ID，例如 gpt-4.1 或 claude-sonnet-4-5');
      return false;
    }
    final ctxText = _newModelCtxCtrl.text.trim();
    final maxTokText = _newModelMaxTokCtrl.text.trim();
    final parsedCtx = ctxText.isEmpty ? _newModelCtx : int.tryParse(ctxText);
    final parsedMaxTok = maxTokText.isEmpty ? _newModelMaxTok : int.tryParse(maxTokText);
    if (parsedCtx == null || parsedCtx <= 0) {
      setState(() => _errorMsg = '上下文窗口必须为正整数');
      return false;
    }
    if (parsedMaxTok == null || parsedMaxTok <= 0) {
      setState(() => _errorMsg = '最大输出 Token 必须为正整数');
      return false;
    }
    final safeCtx = parsedCtx;
    final safeMaxTok = parsedMaxTok;
    if (safeMaxTok > safeCtx) {
      setState(() => _errorMsg = '最大输出 Token ($safeMaxTok) 不能大于上下文窗口 ($safeCtx)');
      return false;
    }
    final isEditing = _editingModelIndex != null &&
        _editingModelIndex! >= 0 &&
        _editingModelIndex! < _models.length;
    if (isEditing) {
      final duplicate = _models.asMap().entries.any(
            (e) => e.key != _editingModelIndex && e.value['id']?.toString() == id,
          );
      if (duplicate) {
        setState(() => _errorMsg = '模型 ID「$id」已存在于当前渠道列表中');
        return false;
      }
    }
    final name = _newModelNameCtrl.text.trim().isEmpty ? id : _newModelNameCtrl.text.trim();

    final baseObj = isEditing
        ? Map<String, dynamic>.from(_models[_editingModelIndex!])
        : <String, dynamic>{};

    baseObj['id'] = id;
    baseObj['name'] = name;
    baseObj['contextWindow'] = safeCtx;
    baseObj['maxTokens'] = safeMaxTok;
    baseObj['input'] = _newModelVision ? ['text', 'image'] : ['text'];
    baseObj.remove('reasoning');
    if (_newModelReasoning) {
      final err = _validateEffortMap(_newModelEffortMap);
      if (err != null) {
        setState(() => _errorMsg = err);
        return false;
      }
      baseObj['reasoningEfforts'] = _codec.serializeReasoningEffortMap(_newModelEffortMap);
    } else {
      baseObj['reasoningEfforts'] = false;
    }

    setState(() {
      _errorMsg = null;
      if (isEditing) {
        _models[_editingModelIndex!] = baseObj;
        _editingModelIndex = null;
        _showAddModel = false;
      } else {
        _models.removeWhere((m) => m['id']?.toString() == id);
        _models.add(baseObj);
      }
      _userEditedNewModelParams = false;
      _modelsDevMatched = null;
      _modelsDevSuggestions = const [];
      _newModelIdCtrl.clear();
      _newModelNameCtrl.clear();
    });
    _markDirty();
    return true;
  }

  Future<void> _save() async {
    if (_saving || _discovering) return;
    final pid = _derivedProviderId();
    final name = _nameCtrl.text.trim().isEmpty ? pid : _nameCtrl.text.trim();
    final rawBaseUrl = _baseUrlCtrl.text.trim();
    final baseUrl = _normalizeRelayBaseUrl(rawBaseUrl);
    if (baseUrl != rawBaseUrl && baseUrl.isNotEmpty) {
      _baseUrlCtrl.text = baseUrl;
    }
    final envRef = _derivedEnvRef(pid);
    final secret = _apiKeyCtrl.text.trim();

    if (widget.isCustomNew && baseUrl.isEmpty) {
      setState(() => _errorMsg = '请填写 API 地址 (Base URL)，例如 https://api.example.com/v1');
      return;
    }
    if (baseUrl.isNotEmpty) {
      final parsedUrl = Uri.tryParse(baseUrl);
      if (parsedUrl == null ||
          (parsedUrl.scheme != 'http' && parsedUrl.scheme != 'https') ||
          parsedUrl.host.isEmpty) {
        setState(() => _errorMsg = 'API 地址格式无效，请以 http:// 或 https:// 开头并包含主机名');
        return;
      }
    }
    if (widget.isCustomNew) {
      final existingIds = ref.read(appProvider).providerCredentials.map((p) => p.id.toLowerCase()).toSet();
      if (existingIds.contains(pid.toLowerCase())) {
        setState(() {
          _showAdvancedEnv = true;
          _errorMsg = '渠道 ID「$pid」已存在，请在「密钥标识设置」中修改渠道 ID 或直接编辑原有渠道';
        });
        return;
      }
    }
    final isCustomProvider = widget.isCustomNew || !_isBuiltinProvider(pid);
    // Auto-commit user-selected (or custom-provider discovered) models on Save so users who
    // pulled models on a custom relay and clicked Save directly never hit an empty-models error,
    // while built-in providers remain untouched unless the user explicitly toggled discovered pills!
    final isMultiProvider = _codec.isMultiProviderNamespace(widget.settingsNs);
    if (_selectedDiscoveredIds.isNotEmpty &&
        isMultiProvider &&
        (isCustomProvider || _userTouchedDiscoveredSelection)) {
      _commitSelectedDiscoveredModels(all: false);
    }
    if ((_showAddModel || (isCustomProvider && _models.isEmpty)) &&
        _newModelIdCtrl.text.trim().isNotEmpty) {
      if (!_addCustomModel()) return;
    }
    if (isCustomProvider && isMultiProvider && _models.isEmpty) {
      setState(() {
        _showAddModel = true;
        _errorMsg = '自定义中转站请至少添加或自动拉取 1 个模型后再保存';
      });
      return;
    }

    setState(() {
      _saving = true;
      _errorMsg = null;
    });

    String? err;
    try {
      err = await ref.read(appProvider.notifier).saveProviderConfig(
            providerId: pid,
            settingsNs: widget.settingsNs,
            displayName: name,
            apiProtocol: _protocol,
            baseUrl: baseUrl,
            envRef: envRef,
            apiKeyValue: secret,
            customModels: isMultiProvider ? _models : null,
            isCustomProvider: isCustomProvider,
          );
    } catch (e) {
      err = e.toString();
    } finally {
      if (mounted && err != null) {
        setState(() {
          _saving = false;
          _errorMsg = err;
        });
      } else if (mounted && _saving) {
        setState(() => _saving = false);
      }
    }

    if (!mounted || err != null) return;
    if (_setAsDefaultAfterSave) {
      final updatedGroups = ref.read(appProvider).modelGroups;
      final group = updatedGroups.where((g) => g.id == pid).firstOrNull;
      final firstEntry = group != null && group.models.isNotEmpty ? group.models.first : null;
      if (firstEntry != null) {
        await ref.read(appProvider.notifier).setModel(
              firstEntry.name,
              firstEntry.shortLabel,
              provider: pid,
              modelId: firstEntry.id,
              effortId: firstEntry.defaultEffort,
            );
      } else if (_models.isNotEmpty) {
        final firstId = (_models.first['id'] ?? '').toString().trim();
        final firstName = (_models.first['name'] ?? firstId).toString().trim();
        if (firstId.isNotEmpty) {
          await ref.read(appProvider.notifier).setModel(
                firstName.isNotEmpty ? firstName : firstId,
                firstName.isNotEmpty ? firstName : firstId,
                provider: pid,
                modelId: firstId,
              );
        }
      }
    }
    if (!mounted) return;
    widget.dirtyNotifier?.value = false;
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          modelGroups: s.modelGroups,
          providerCredentials: s.providerCredentials,
          dshNamespaces: s.dshNamespaces,
          activeModelProvider: s.activeModelProvider,
          activeModelId: s.activeModelId,
          connectionPhase: s.connectionPhase,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final tier = state.glassTier;
    final codec = state.kernel.providerCodec;
    final kernelShortName = state.kernel.descriptor.effectiveShortName;
    final isPiAi = codec.isMultiProviderNamespace(widget.settingsNs);
    final isBuiltinOfficial = codec.isBuiltinOfficialNamespace(widget.settingsNs);

    final existingCred = state.providerCredentials
        .where((p) => p.id == widget.providerId)
        .firstOrNull;
    final alreadyHasKey = !widget.isCustomNew &&
        (existingCred?.configured ?? false) &&
        existingCred?.maskedKey != '免密钥端点';
    final liveGroup = state.modelGroups.where((g) => g.id == widget.providerId).firstOrNull;
    final piAiNs = state.effectiveDshNamespaces
        .where((n) => codec.isMultiProviderNamespace(n.ns))
        .firstOrNull;
    final canDeleteCustom = !widget.isCustomNew &&
        isPiAi &&
        piAiNs != null &&
        codec.extractMultiProviderEntries(piAiNs.value).containsKey(widget.providerId);

    final apiProtocols = codec.supportedApiProtocolOptions;
    final protocolLabel = apiProtocols
            .where((p) => p.$1 == _protocol)
            .firstOrNull
            ?.$2 ??
        'OpenAI 兼容';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
        if (!isPiAi && _probeSuccessMsg != null) ...[
          _ModelInsetWell(
            borderRadius: 13,
            accent: t.ok,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(CupertinoIcons.checkmark_circle_fill, size: 14, color: t.ok),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(_probeSuccessMsg!, style: TextStyle(fontSize: 12, color: t.ok)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],

        // DeepSeek official quick switch: offer 1-tap account sign-in before manual API Key entry
        if (isBuiltinOfficial && !widget.isCustomNew) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.info,
            icon: CupertinoIcons.sparkles,
            title: '不想手动填 API Key？',
            message: '支持一键登录 DeepSeek 账号免密直连，额度与网页版同步。',
            padding: const EdgeInsets.all(11),
            borderRadius: 14,
            action: GrassBagPrimaryGlassButton(
              label: '一键登录 DeepSeek 账号',
              icon: CupertinoIcons.person_crop_circle_badge_checkmark,
              height: 34,
              tier: tier,
              insideGlass: true,
              onTap: () {
                final outer = widget.outerContext;
                Navigator.of(context).pop();
                Future<void>.delayed(const Duration(milliseconds: 160), () {
                  if (outer.mounted) launchDeepSeekSignInFlow(outer, ref);
                });
              },
            ),
          ),
          const SizedBox(height: 12),
        ],

        // 0. 1-Tap Relay Templates for Brand New Custom Channels
        if (widget.isCustomNew && isPiAi) ...[
          Text('快捷填充常见中转模板', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (int i = 0; i < _kCustomQuickTemplates.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  _FilterPill(
                    label: _kCustomQuickTemplates[i].label,
                    active: _baseUrlCtrl.text.trim() == _kCustomQuickTemplates[i].baseUrl,
                    onTap: () => _applyCustomTemplate(_kCustomQuickTemplates[i]),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // 1-3. Collapsible Provider Name + Protocol + Base URL summary when prefilled by a template
        if (isPiAi && widget.isCustomNew && !_showEndpointSettings && _baseUrlCtrl.text.trim().isNotEmpty) ...[
          GrassBagSpringTap(
            onTap: () => setState(() => _showEndpointSettings = true),
            pressedScale: 0.985,
            enablePointerGlow: false,
            haptic: true,
            child: _ModelInsetWell(
              borderRadius: 14,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${_nameCtrl.text.trim().isEmpty ? '自定义渠道' : _nameCtrl.text.trim()} · $protocolLabel',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _baseUrlCtrl.text.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '修改地址',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 11),
        ] else ...[
          // 1. Provider Name (and optional ID on new custom relay)
          if (isPiAi) ...[
            Text('渠道名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
            const SizedBox(height: 5),
            GrassBagTextField(
              controller: _nameCtrl,
              insideGlass: true,
              onChanged: (_) => _markDirty(),
              placeholder: '例如：我的中转站 / OpenAI / DeepSeek',
              fontSize: 13.5,
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
            ),
            const SizedBox(height: 10),
          ],

          // 2. API Protocol Selector (only for multi-provider registry channels)
          if (isPiAi) ...[
            Text('接口协议', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
            const SizedBox(height: 6),
            GrassBagSegmentedControl(
              labels: [for (final proto in apiProtocols) proto.$2],
              selectedIndex: apiProtocols
                  .indexWhere((p) => p.$1 == _protocol)
                  .clamp(0, apiProtocols.length - 1),
              tier: tier,
              height: 36,
              onSelected: (idx) {
                setState(() {
                  _protocol = apiProtocols[idx].$1;
                  _protocolManuallyPicked = true;
                });
                _markDirty();
              },
            ),
            const SizedBox(height: 5),
            Text(
              switch (_protocol) {
                'openai-responses' => 'OpenAI 原生 Responses 接口（适用于 OpenAI 官方 GPT / o3 / Codex）',
                'anthropic-messages' => 'Anthropic Claude 原生 Messages 接口（/v1/messages）',
                _ => '兼容绝大多数中转站、DeepSeek、硅基流动、百炼、Ollama 与 OneAPI（/chat/completions）',
              },
              style: TextStyle(fontSize: 11, height: 1.35, color: t.text3),
            ),
            const SizedBox(height: 10),
          ],

          // 3. Base URL
          Text('API 地址 (Base URL)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
          const SizedBox(height: 5),
          GrassBagTextField(
            controller: _baseUrlCtrl,
            insideGlass: true,
            monospace: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            onChanged: (v) {
              _maybeInferProtocolFromUrl(v);
              setState(() {});
            },
            placeholder: _protocol == 'anthropic-messages'
                ? 'https://api.anthropic.com'
                : 'https://api.example.com/v1',
            fontSize: 13,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          ),
          Builder(
            builder: (_) {
              final rawTrimmed = _baseUrlCtrl.text.trim();
              if (rawTrimmed.isEmpty) return const SizedBox(height: 11);
              final clean = rawTrimmed.replaceAll(RegExp(r'/+$'), '');
              final parsed = Uri.tryParse(clean);
              final needsV1Hint = isPiAi &&
                  _protocol.startsWith('openai') &&
                  parsed != null &&
                  parsed.hasAuthority &&
                  (parsed.path.isEmpty || parsed.path == '/');
              final endpointSuffix = switch (_protocol) {
                'anthropic-messages' => clean.endsWith('/v1') ? '/messages' : '/v1/messages',
                'openai-responses' => '/responses',
                _ => '/chat/completions',
              };
              return Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 11),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '请求预览: $clean$endpointSuffix',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
                      ),
                    ),
                    if (needsV1Hint) ...[
                      const SizedBox(width: 8),
                      GrassBagSpringTap(
                        pressedScale: 0.93,
                        enablePointerGlow: false,
                        haptic: true,
                        onTap: () {
                          setState(() {
                            _baseUrlCtrl.text = '$clean/v1';
                          });
                          _markDirty();
                        },
                        child: _ModelNeutralPill(
                          accent: t.primary,
                          padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                          child: Text(
                            '补全 /v1',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: t.isDark
                                  ? Color.lerp(t.primary, Colors.white, 0.24)!
                                  : t.primary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ],

        // 4. API Key with Paste + Eye Toggle + Configured Status Pill
        Row(
          children: [
            Text('API 密钥 (Key)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
            const SizedBox(width: 8),
            if (alreadyHasKey)
              _ModelNeutralPill(
                accent: t.ok,
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
                child: Text(
                  '已配置',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: t.isDark ? Color.lerp(t.ok, Colors.white, 0.22)! : t.ok,
                  ),
                ),
              ),
            const Spacer(),
            GrassBagSpringTap(
              pressedScale: 0.94,
              enablePointerGlow: false,
              haptic: true,
              onTap: () => setState(() => _showAdvancedEnv = !_showAdvancedEnv),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Text(
                  _showAdvancedEnv ? '隐藏密钥标识' : '密钥标识设置',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: t.primary),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        GrassBagTextField(
          controller: _apiKeyCtrl,
          insideGlass: true,
          monospace: true,
          obscureText: _obscureKey,
          onChanged: (_) => _markDirty(),
          placeholder: alreadyHasKey ? '留空保持当前密钥，或粘贴新密钥覆盖…' : 'sk-…',
          fontSize: 13,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          suffix: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagSpringTap(
                pressedScale: 0.92,
                enablePointerGlow: false,
                haptic: true,
                onTap: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  final pasted = data?.text?.trim() ?? '';
                  if (!mounted) return;
                  if (pasted.isEmpty) {
                    ctrl.showToast('剪贴板为空', tone: ToastTone.info);
                    return;
                  }
                  _apiKeyCtrl.text = pasted;
                  _markDirty();
                  setState(() => _errorMsg = null);
                  ctrl.showToast('已从剪贴板填入密钥', tone: ToastTone.ok);
                },
                child: Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: _ModelNeutralPill(
                    borderRadius: 8,
                    accent: t.primary,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
                    child: Text(
                      '粘贴',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: t.isDark
                            ? Color.lerp(t.primary, Colors.white, 0.24)!
                            : t.primary,
                      ),
                    ),
                  ),
                ),
              ),
              Tooltip(
                message: _obscureKey ? '显示密钥' : '隐藏密钥',
                child: GrassBagSpringTap(
                  pressedScale: 0.88,
                  enablePointerGlow: false,
                  haptic: true,
                  minHitWidth: 40,
                  minHitHeight: 40,
                  onTap: () => setState(() => _obscureKey = !_obscureKey),
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: Center(
                      child: Icon(
                        _obscureKey ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                        size: 16,
                        color: t.text3,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),

        // Optional Advanced ID + EnvRef fields (tucked out of the way by default!)
        if (_showAdvancedEnv) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              if (widget.isCustomNew) ...[
                Expanded(
                  child: GrassBagTextField(
                    controller: _idCtrl,
                    insideGlass: true,
                    monospace: true,
                    placeholder: '渠道 ID（如 my-relay）',
                    fontSize: 12,
                    borderRadius: 12,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                    onChanged: (_) => _markDirty(),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: GrassBagTextField(
                  controller: _envRefCtrl,
                  insideGlass: true,
                  monospace: true,
                  placeholder: '密钥变量名（如 CPA_API_KEY）',
                  fontSize: 12,
                  borderRadius: 12,
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                  onChanged: (_) => _markDirty(),
                ),
              ),
            ],
          ),
        ],

        // 5a. Built-in / Live-synced models for this provider (when not already listed as custom models)
        if (!widget.isCustomNew &&
            liveGroup != null &&
            liveGroup.models.isNotEmpty &&
            (!isPiAi || _models.isEmpty)) ...[
          const SizedBox(height: 14),
          Text(
            '该渠道可用模型 (${liveGroup.models.length})',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
          ),
          const SizedBox(height: 6),
          _ModelInsetWell(
            borderRadius: 15,
            child: Column(
              children: [
                for (int i = 0; i < liveGroup.models.length && i < 6; i++) ...[
                  Builder(
                    builder: (_) {
                      final m = liveGroup.models[i];
                      final isDefault = state.activeModelId == m.id &&
                          state.activeModelProvider == liveGroup.id;
                      return GrassBagListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        title: Text(
                          m.name,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: isDefault ? FontWeight.w600 : FontWeight.w500,
                            color: isDefault ? t.primary : t.text,
                          ),
                        ),
                        subtitle: Text(m.id, style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3)),
                        trailing: isDefault
                            ? Icon(CupertinoIcons.checkmark_circle_fill, size: 17, color: t.primary)
                            : _ModelNeutralPill(
                                accent: t.primary,
                                padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3),
                                child: Text(
                                  '设为默认',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: t.isDark
                                        ? Color.lerp(t.primary, Colors.white, 0.24)!
                                        : t.primary,
                                  ),
                                ),
                              ),
                        onTap: () => ctrl.setModel(
                          m.name,
                          m.shortLabel,
                          provider: liveGroup.id,
                          modelId: m.id,
                          effortId: m.defaultEffort,
                        ),
                      );
                    },
                  ),
                  if (i < liveGroup.models.length - 1 && i < 5)
                    Divider(height: 0.5, indent: 12, endIndent: 12, color: t.sep),
                ],
                if (liveGroup.models.length > 6)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                    child: Text(
                      '还有 ${liveGroup.models.length - 6} 个模型，可在「全部模型」标签页搜索切换',
                      style: TextStyle(fontSize: 11, color: t.text3),
                    ),
                  ),
              ],
            ),
          ),
        ],

        // 5b. Connectivity test for non-pi-ai providers (e.g. DeepSeek Official / custom proxy)
        if (!isPiAi && state.connectionPhase == ConnectionPhase.connected) ...[
          const SizedBox(height: 12),
          GrassBagSecondaryGlassButton(
            label: _testingConnection ? '正在测试连通性…' : '测试连通',
            icon: CupertinoIcons.checkmark_shield,
            height: 40,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            enabled: !_discovering && !_testingConnection && !_saving,
            onTap: (_discovering || _testingConnection || _saving)
                ? null
                : () => _discoverModels(testOnly: true),
          ),
        ],

        // 5c. Single clear Test & Fetch button + Visual Custom Models List
        if (isPiAi) ...[
          const SizedBox(height: 12),
          if (state.connectionPhase == ConnectionPhase.connected) ...[
            GrassBagSecondaryGlassButton(
              label: _discovering ? '正在测试并拉取模型…' : '测试连通并拉取模型',
              icon: CupertinoIcons.cloud_download,
              height: 40,
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              enabled: !_discovering && !_testingConnection && !_saving,
              onTap: (_discovering || _testingConnection || _saving)
                  ? null
                  : () => _discoverModels(testOnly: false),
            ),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              Expanded(
                child: Text(
                  '模型列表 (${_models.length})',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
                ),
              ),
              GrassBagSpringTap(
                onTap: () {
                  if (_showAddModel) {
                    _cancelEditingModel();
                  } else {
                    setState(() => _showAddModel = true);
                  }
                },
                pressedScale: 0.94,
                enablePointerGlow: false,
                haptic: true,
                child: _ModelNeutralPill(
                  accent: _showAddModel ? null : t.primary,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5.5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _showAddModel ? CupertinoIcons.minus_circle : CupertinoIcons.plus_circle_fill,
                        size: 13.5,
                        color: _showAddModel
                            ? t.text2
                            : (t.isDark ? Color.lerp(t.primary, Colors.white, 0.24)! : t.primary),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _showAddModel ? '收起添加' : '手动添加',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _showAddModel
                              ? t.text2
                              : (t.isDark ? Color.lerp(t.primary, Colors.white, 0.24)! : t.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (_probeSuccessMsg != null) ...[
            _ModelInsetWell(
              borderRadius: 13,
              accent: t.ok,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(CupertinoIcons.checkmark_circle_fill, size: 14, color: t.ok),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(_probeSuccessMsg!, style: TextStyle(fontSize: 12, color: t.ok)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (_models.isNotEmpty)
            _ModelInsetWell(
              borderRadius: 15,
              child: Column(
                children: [
                  for (int i = 0; i < _models.length; i++) ...[
                    Builder(
                      builder: (_) {
                        final m = _models[i];
                        final mid = m['id']?.toString() ?? '';
                        final mname = m['name']?.toString().isNotEmpty == true
                            ? m['name'].toString()
                            : mid;
                        final ctxLabel = _formatCtxWindow((m['contextWindow'] as num?)?.toInt());
                        final maxTokLabel = _formatCtxWindow((m['maxTokens'] as num?)?.toInt());
                        final hasReasoning = m['reasoning'] == true ||
                            (m['reasoningEfforts'] is Map && (m['reasoningEfforts'] as Map).isNotEmpty);
                        final isDefault = state.activeModelId == mid &&
                            state.activeModelProvider == widget.providerId;
                        final isEditingThis = _editingModelIndex == i;
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      mname,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: isDefault ? t.primary : t.text,
                                      ),
                                    ),
                                    if (ctxLabel.isNotEmpty || hasReasoning || mname != mid)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 2),
                                        child: Wrap(
                                          spacing: 6,
                                          runSpacing: 2,
                                          crossAxisAlignment: WrapCrossAlignment.center,
                                          children: [
                                            if (mname != mid)
                                              Text(
                                                mid,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontFamily: 'monospace',
                                                  fontSize: 10.5,
                                                  color: t.text3,
                                                ),
                                              ),
                                            if (ctxLabel.isNotEmpty)
                                              Text(
                                                maxTokLabel.isNotEmpty ? '$ctxLabel / $maxTokLabel' : ctxLabel,
                                                style: TextStyle(fontSize: 10.5, color: t.text3),
                                              ),
                                            if (hasReasoning)
                                              Text(
                                                '思考',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: t.primary,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if (!widget.isCustomNew &&
                                  mid.isNotEmpty &&
                                  _savedModelIds.contains(mid))
                                GrassBagSpringTap(
                                  enablePointerGlow: false,
                                  haptic: true,
                                  onTap: () {
                                    final short = mname.contains('/')
                                        ? mname.split('/').last
                                        : mname;
                                    final catalogEntry = liveGroup?.models
                                        .where((entry) => entry.id == mid)
                                        .firstOrNull;
                                    String? fallbackEffort;
                                    if (m['reasoningEfforts'] is Map &&
                                        (m['reasoningEfforts'] as Map).isNotEmpty) {
                                      final keys = (m['reasoningEfforts'] as Map)
                                          .keys
                                          .map((k) => k.toString())
                                          .toList();
                                      fallbackEffort = keys.contains('medium')
                                          ? 'medium'
                                          : keys.first;
                                    } else if (hasReasoning) {
                                      fallbackEffort = 'medium';
                                    }
                                    ctrl.setModel(
                                      mname,
                                      short.length > 18 ? '${short.substring(0, 17)}…' : short,
                                      provider: widget.providerId,
                                      modelId: mid,
                                      effortId: catalogEntry?.defaultEffort ?? fallbackEffort,
                                    );
                                  },
                                  child: _ModelNeutralPill(
                                    accent: isDefault ? t.primary : null,
                                    padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
                                    child: Text(
                                      isDefault ? '当前默认' : '设为默认',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: isDefault
                                            ? (t.isDark
                                                ? Color.lerp(t.primary, Colors.white, 0.24)!
                                                : t.primary)
                                            : t.text2,
                                      ),
                                    ),
                                  ),
                                ),
                              const SizedBox(width: 8),
                              Tooltip(
                                message: '编辑模型参数',
                                child: GrassBagSpringTap(
                                  pressedScale: 0.88,
                                  haptic: true,
                                  minHitWidth: 40,
                                  minHitHeight: 40,
                                  onTap: () => _startEditingModel(i),
                                  child: SizedBox(
                                    width: 38,
                                    height: 38,
                                    child: Center(
                                      child: Icon(
                                        CupertinoIcons.pencil_circle,
                                        size: 17.5,
                                        color: isEditingThis ? t.primary : t.text2,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Tooltip(
                                message: '移除此模型',
                                child: GrassBagSpringTap(
                                  pressedScale: 0.88,
                                  haptic: true,
                                  minHitWidth: 40,
                                  minHitHeight: 40,
                                  onTap: () async {
                                    final modelLabel =
                                        (_models[i]['name'] ?? _models[i]['id'] ?? '该模型').toString();
                                    final ok = await showGrassBagConfirmDialog(
                                      context,
                                      title: '移除模型「$modelLabel」？',
                                      message: '移除后点击底部「保存并刷新模型」即生效。',
                                      confirmLabel: '移除',
                                      isDestructive: true,
                                    );
                                    if (!ok || !mounted) return;
                                    if (i >= _models.length) return;
                                    if (_editingModelIndex == i) {
                                      _models.removeAt(i);
                                      _cancelEditingModel();
                                    } else {
                                      setState(() {
                                        if (_editingModelIndex != null && i < _editingModelIndex!) {
                                          _editingModelIndex = _editingModelIndex! - 1;
                                        }
                                        _models.removeAt(i);
                                      });
                                    }
                                    _markDirty();
                                  },
                                  child: SizedBox(
                                    width: 38,
                                    height: 38,
                                    child: Center(
                                      child: Icon(CupertinoIcons.trash, size: 15.5, color: t.err),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    if (i < _models.length - 1) Divider(height: 0.5, indent: 12, endIndent: 12, color: t.sep),
                  ],
                ],
              ),
            ),
          if (_discoveredPool.isNotEmpty) ...[
            const SizedBox(height: 8),
            _ModelInsetWell(
              borderRadius: 15,
              accent: t.ok,
              padding: const EdgeInsets.all(11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        '已发现 ${_discoveredPool.length} 个远端模型（点选导入）',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_selectedDiscoveredIds.isNotEmpty) ...[
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => setState(() => _selectedDiscoveredIds.clear()),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                child: Text(
                                  '清空勾选',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w500,
                                    color: t.text2,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _commitSelectedDiscoveredModels(all: true),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                              child: Text(
                                '全部添加',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() {
                              _discoveredPool = const [];
                              _selectedDiscoveredIds.clear();
                            }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                              child: Text(
                                '收起',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: t.text3,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  GrassBagGlassSearchBar(
                    controller: _discoveredFilterCtrl,
                    placeholder: '筛选模型 ID…',
                    tier: tier,
                    insideGlass: true,
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 8),
                  Builder(
                    builder: (_) {
                      final q = _discoveredFilterCtrl.text.trim().toLowerCase();
                      final filteredDiscovered = _discoveredPool.where((m) {
                        if (q.isEmpty) return true;
                        return (m['id']?.toString().toLowerCase().contains(q) ?? false) ||
                            (m['name']?.toString().toLowerCase().contains(q) ?? false);
                      }).toList(growable: false);
                      final visibleDiscovered = filteredDiscovered.take(40).toList(growable: false);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 140),
                            child: SingleChildScrollView(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  for (final dm in visibleDiscovered)
                                    _FilterPill(
                                      label: dm['id']?.toString() ?? '',
                                      active: _selectedDiscoveredIds.contains(dm['id']?.toString()),
                                      onTap: () {
                                        setState(() {
                                          _userTouchedDiscoveredSelection = true;
                                          final id = dm['id']?.toString() ?? '';
                                          if (!_selectedDiscoveredIds.add(id)) {
                                            _selectedDiscoveredIds.remove(id);
                                          }
                                        });
                                        _markDirty();
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ),
                          if (filteredDiscovered.length > 40) ...[
                            const SizedBox(height: 6),
                            Text(
                              '已展示前 40 / ${filteredDiscovered.length} 个模型，输入关键词可继续筛选',
                              style: TextStyle(fontSize: 11, color: t.text3),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  GrassBagPrimaryGlassButton(
                    label: '添加已选模型 (${_selectedDiscoveredIds.length})',
                    icon: CupertinoIcons.plus_circle,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    enabled: _selectedDiscoveredIds.isNotEmpty,
                    onTap: _selectedDiscoveredIds.isEmpty
                        ? null
                        : () => _commitSelectedDiscoveredModels(all: false),
                  ),
                ],
              ),
            ),
          ],
          if (_showAddModel) ...[
            const SizedBox(height: 8),
            _ModelInsetWell(
              borderRadius: 15,
              padding: const EdgeInsets.all(11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        _editingModelIndex != null ? '编辑模型参数' : '新增自定义模型',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GrassBagSpringTap(
                            onTap: _modelsDevLoading
                                ? () {}
                                : () => _scheduleNewModelLookup(_newModelIdCtrl.text, forceFill: true),
                            pressedScale: 0.94,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 13,
                                  height: 13,
                                  child: Center(
                                    child: _modelsDevLoading
                                        ? GrassBagActivityIndicator(radius: 6, color: t.primary)
                                        : Icon(CupertinoIcons.sparkles, size: 12, color: t.primary),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _modelsDevLoading ? '查询中…' : 'models.dev 智能填充',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (_editingModelIndex != null) ...[
                            const SizedBox(width: 10),
                            GestureDetector(
                              onTap: _cancelEditingModel,
                              child: Text('取消编辑', style: TextStyle(fontSize: 11.5, color: t.text3)),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  GrassBagTextField(
                    controller: _newModelIdCtrl,
                    insideGlass: true,
                    monospace: true,
                    placeholder: '输入模型 ID 自动匹配 models.dev（如 gpt-5 / claude-sonnet-4-5）',
                    fontSize: 12.5,
                    borderRadius: 12,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8.5),
                    onChanged: (v) {
                      _markDirty();
                      _scheduleNewModelLookup(v);
                    },
                  ),
                  if (_modelsDevMatched != null) ...[
                    const SizedBox(height: 6),
                    _ModelsDevMatchedChip(
                      spec: _modelsDevMatched!,
                      onReapply: () => setState(
                        () => _applyModelsDevSpecToNewForm(_modelsDevMatched!, overwriteId: false),
                      ),
                    ),
                  ],
                  if (_modelsDevSuggestions.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      children: [
                        for (final s in _modelsDevSuggestions)
                          _FilterPill(
                            label:
                                '${s.id}${s.contextWindow != null ? ' · ${(s.contextWindow! / 1000).round()}K' : ''}',
                            active: _modelsDevMatched?.id == s.id,
                            onTap: () => setState(() {
                              _userEditedNewModelParams = false;
                              _applyModelsDevSpecToNewForm(s, overwriteId: true);
                              _modelsDevSuggestions = const [];
                            }),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 7),
                  GrassBagTextField(
                    controller: _newModelNameCtrl,
                    insideGlass: true,
                    placeholder: '显示名称（选填，默认同模型 ID）',
                    fontSize: 12.5,
                    borderRadius: 12,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8.5),
                    onChanged: (_) => _markDirty(),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('上下文窗口 (Tokens)', style: TextStyle(fontSize: 11, color: t.text3)),
                            const SizedBox(height: 4),
                            GrassBagTextField(
                              controller: _newModelCtxCtrl,
                              insideGlass: true,
                              monospace: true,
                              keyboardType: TextInputType.number,
                              placeholder: '200000',
                              fontSize: 12,
                              borderRadius: 12,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              onChanged: (v) {
                                _userEditedNewModelParams = true;
                                final parsed = int.tryParse(v.trim());
                                if (parsed != null && parsed > 0 && parsed != _newModelCtx) {
                                  setState(() => _newModelCtx = parsed);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('最大输出 (Max Tokens)', style: TextStyle(fontSize: 11, color: t.text3)),
                            const SizedBox(height: 4),
                            GrassBagTextField(
                              controller: _newModelMaxTokCtrl,
                              insideGlass: true,
                              monospace: true,
                              keyboardType: TextInputType.number,
                              placeholder: '16384',
                              fontSize: 12,
                              borderRadius: 12,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              onChanged: (v) {
                                _userEditedNewModelParams = true;
                                final parsed = int.tryParse(v.trim());
                                if (parsed != null && parsed > 0) _newModelMaxTok = parsed;
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final ctxOpt in const [(64000, '64K'), (128000, '128K'), (200000, '200K'), (1000000, '1M')])
                        _FilterPill(
                          label: ctxOpt.$2,
                          active: _newModelCtx == ctxOpt.$1,
                          onTap: () => setState(() {
                            _userEditedNewModelParams = true;
                            _newModelCtx = ctxOpt.$1;
                            _newModelCtxCtrl.text = '${ctxOpt.$1}';
                          }),
                        ),
                      _FilterPill(
                        label: _newModelVision ? '✓ 识图' : '纯文本',
                        active: _newModelVision,
                        onTap: () => setState(() {
                          _userEditedNewModelParams = true;
                          _newModelVision = !_newModelVision;
                        }),
                      ),
                      _FilterPill(
                        label: _newModelReasoning ? '✓ 深度思考' : '标准推理',
                        active: _newModelReasoning,
                        onTap: () => setState(() {
                          _userEditedNewModelParams = true;
                          _newModelReasoning = !_newModelReasoning;
                        }),
                      ),
                    ],
                  ),
                  if (_newModelReasoning) ...[
                    const SizedBox(height: 9),
                    _ReasoningEffortsEditor(
                      efforts: _newModelEffortMap,
                      onChanged: (next) => setState(() {
                        _userEditedNewModelParams = true;
                        _newModelEffortMap = next;
                      }),
                    ),
                  ],
                  const SizedBox(height: 9),
                  GrassBagSecondaryGlassButton(
                    label: _editingModelIndex != null ? '更新该模型参数' : '添加到模型列表',
                    icon: _editingModelIndex != null ? CupertinoIcons.checkmark_alt : CupertinoIcons.plus,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: _addCustomModel,
                  ),
                ],
              ),
            ),
          ],
        ],

        const SizedBox(height: 8),
              ],
            ),
          ),
        ),
        // Sticky Bottom Action Bar — "保存并刷新模型" is ALWAYS visible above the fold!
        Divider(height: 0.5, color: t.sep),
        const SizedBox(height: 10),
        if (_errorMsg != null) ...[
          _ModelInsetWell(
            borderRadius: 13,
            accent: t.err,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Text(_errorMsg!, style: TextStyle(fontSize: 12.5, color: t.err)),
          ),
          const SizedBox(height: 10),
        ],
        if (isPiAi || isBuiltinOfficial)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _ModelInsetWell(
              borderRadius: 14,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(CupertinoIcons.sparkles, size: 14.5, color: t.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '保存后设为当前默认模型',
                      style: TextStyle(
                        fontSize: 12.8,
                        fontWeight: FontWeight.w500,
                        color: t.text,
                      ),
                    ),
                  ),
                  GrassBagGlassSwitch(
                    value: _setAsDefaultAfterSave,
                    tier: tier,
                    onChanged: (v) {
                      setState(() => _setAsDefaultAfterSave = v);
                      _markDirty();
                    },
                  ),
                ],
              ),
            ),
          ),
        Row(
          children: [
            if (alreadyHasKey && existingCred != null && existingCred.envRef.isNotEmpty) ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '清除密钥',
                  tier: tier,
                  insideGlass: true,
                  destructive: true,
                  enabled: !_saving,
                  onTap: _saving
                      ? null
                      : () async {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '清除「${existingCred.name}」的 API 密钥？',
                      message: '清除环境变量 ${existingCred.envRef} 后，该渠道模型将暂时无法调用，需重新填入密钥。',
                      confirmLabel: '确认清除',
                      isDestructive: true,
                    );
                    if (ok && context.mounted) {
                      Navigator.of(context).pop();
                      unawaited(ctrl.removeProviderCredential(existingCred.envRef));
                    }
                  },
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              flex: 2,
              child: GrassBagPrimaryGlassButton(
                label: _saving ? '保存中…' : '保存并刷新模型',
                icon: CupertinoIcons.checkmark_alt,
                tier: tier,
                insideGlass: true,
                enabled: !_saving && !_discovering,
                onTap: (_saving || _discovering) ? null : _save,
              ),
            ),
          ],
        ),
        if (canDeleteCustom) ...[
          const SizedBox(height: 8),
          Builder(
            builder: (_) {
              final isBuiltin = _isBuiltinProvider(widget.providerId);
              return Center(
                child: GestureDetector(
                  onTap: _saving
                      ? null
                      : () async {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: isBuiltin
                          ? '重置「${widget.initialDisplayName}」为默认配置？'
                          : '移除渠道「${widget.initialDisplayName}」？',
                      message: isBuiltin
                          ? '将清除此内置渠道的自定义接口地址与模型覆盖，恢复 $kernelShortName 默认配置。'
                          : codec.formatDeleteCustomProviderMessage(),
                      confirmLabel: isBuiltin ? '重置' : '移除',
                      isDestructive: true,
                    );
                    if (ok && context.mounted) {
                      Navigator.of(context).pop();
                      unawaited(
                        ctrl.deleteCustomProvider(
                          widget.providerId,
                          isCustom: !isBuiltin,
                        ),
                      );
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Text(
                      isBuiltin ? '重置为 $kernelShortName 默认渠道配置' : '删除此自定义渠道',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: t.err),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

/// Dedicated sheet to edit a single model's parameters (`name`, `contextWindow`, `maxTokens`,
/// `reasoning`, `supportsImage`) and persist through [ProviderCodecPort].
void showModelParamsEditorSheet(
  BuildContext context, {
  required String providerId,
  required ModelCatalogEntry entry,
}) {
  final dirty = _DirtyTracker();
  final kernelShortName = ProviderScope.containerOf(context, listen: false)
      .read(appProvider)
      .kernel
      .descriptor
      .effectiveShortName;
  showGrassBagSheet<void>(
    context,
    title: '编辑模型参数',
    subtitle: '$providerId / ${entry.id}',
    expandable: true,
    onWillDismiss: () async {
      if (!dirty.value) return true;
      if (!context.mounted) return true;
      return showGrassBagConfirmDialog(
        context,
        title: '放弃未保存的模型参数？',
        message: '你修改的模型参数尚未写入 $kernelShortName，现在关闭将会丢失。',
        confirmLabel: '放弃修改',
        isDestructive: true,
      );
    },
    bodyBuilder: (_) => _ModelParamsEditorBody(
      providerId: providerId,
      entry: entry,
      dirtyNotifier: dirty,
    ),
  );
}

class _ModelParamsEditorBody extends ConsumerStatefulWidget {
  const _ModelParamsEditorBody({
    required this.providerId,
    required this.entry,
    this.dirtyNotifier,
  });

  final String providerId;
  final ModelCatalogEntry entry;
  final _DirtyTracker? dirtyNotifier;

  @override
  ConsumerState<_ModelParamsEditorBody> createState() => _ModelParamsEditorBodyState();
}

class _ModelParamsEditorBodyState extends ConsumerState<_ModelParamsEditorBody> {
  late final TextEditingController _idCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _ctxCtrl;
  late final TextEditingController _maxTokCtrl;
  late bool _reasoning;
  late Map<String, String?> _effortMap;
  late bool _vision;
  bool _setDefault = false;
  bool _saving = false;
  bool _modelsDevLoading = false;
  ModelsDevSpec? _modelsDevMatched;
  List<ModelsDevSpec> _modelsDevSuggestions = const [];
  Timer? _modelsDevDebounce;
  int _modelsDevReqSeq = 0;
  String? _err;

  @override
  void initState() {
    super.initState();
    final e = widget.entry;
    _idCtrl = TextEditingController(text: e.id);
    _nameCtrl = TextEditingController(text: e.name);
    _ctxCtrl = TextEditingController(text: '${e.contextWindow ?? 128000}');
    _maxTokCtrl = TextEditingController(text: '${e.maxTokens ?? 16384}');
    _reasoning = e.supportsReasoning;
    // Load stored wire spelling map through ProviderCodecPort if available!
    final st = ref.read(appProvider);
    final codec = st.kernel.providerCodec;
    final piAiNs = st.effectiveDshNamespaces
        .where((n) => codec.isMultiProviderNamespace(n.ns))
        .firstOrNull;
    final storedModel = piAiNs != null
        ? codec.extractStoredModelRaw(piAiNs.value, widget.providerId, e.id)
        : null;
    if (storedModel != null && storedModel['reasoningEfforts'] is Map) {
      _effortMap = codec.normalizeReasoningEffortMap(storedModel['reasoningEfforts']);
    } else if (e.efforts.isNotEmpty) {
      final canonicalIds = {
        for (final l in codec.canonicalReasoningLevels) l.$1,
      };
      final map = <String, String?>{};
      for (final ef in e.efforts) {
        final k = ef.id.toLowerCase();
        if (canonicalIds.contains(k)) {
          map[k] = k == 'off' ? null : k;
        }
      }
      _effortMap = map.isNotEmpty
          ? map
          : <String, String?>{'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'};
    } else {
      _effortMap = <String, String?>{'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'};
    }
    _vision = e.supportsImage;
  }

  @override
  void dispose() {
    _modelsDevDebounce?.cancel();
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _ctxCtrl.dispose();
    _maxTokCtrl.dispose();
    super.dispose();
  }

  void _scheduleLookup(String query, {bool forceFill = false}) {
    _modelsDevDebounce?.cancel();
    final q = query.trim();
    if (q.length < 2) {
      setState(() {
        _modelsDevSuggestions = const [];
        _modelsDevMatched = null;
        _modelsDevLoading = false;
      });
      return;
    }
    _modelsDevDebounce = Timer(Duration(milliseconds: forceFill ? 10 : 420), () {
      unawaited(_runLookup(q, forceFill: forceFill));
    });
  }

  Future<void> _runLookup(String query, {bool forceFill = false}) async {
    final seq = ++_modelsDevReqSeq;
    if (mounted) setState(() => _modelsDevLoading = true);
    final results = await Future.wait([
      ModelsDevCatalogService.instance.lookupModel(query),
      ModelsDevCatalogService.instance.searchSuggestions(query, limit: 5),
    ]);
    if (!mounted || seq != _modelsDevReqSeq) return;
    var matched = results[0] as ModelsDevSpec?;
    var suggestions = results[1] as List<ModelsDevSpec>;
    if (matched == null && suggestions.isEmpty) {
      final hostRes = await ref.read(appProvider.notifier).lookupHostModelAutocomplete(
            query,
            providerId: widget.providerId,
          );
      if (!mounted || seq != _modelsDevReqSeq) return;
      if (hostRes != null) {
        matched = hostRes.matched;
        suggestions = hostRes.suggestions;
      }
    }
    setState(() {
      _modelsDevLoading = false;
      _modelsDevSuggestions = suggestions;
      _modelsDevMatched = matched;
      if (matched != null && forceFill) {
        _applySpec(matched, overwriteId: false);
      } else if (matched == null && forceFill) {
        ref.read(appProvider.notifier).showToast('models.dev 暂未收录「$query」，可手动填写参数', tone: ToastTone.info);
      }
    });
  }

  void _markDirty() {
    final dn = widget.dirtyNotifier;
    if (dn != null && !dn.value) {
      dn.value = true;
    }
  }

  void _applySpec(ModelsDevSpec spec, {required bool overwriteId}) {
    if (overwriteId) _idCtrl.text = spec.id;
    if (spec.name.isNotEmpty) _nameCtrl.text = spec.name;
    if (spec.contextWindow != null && spec.contextWindow! > 0) {
      _ctxCtrl.text = '${spec.contextWindow}';
    }
    if (spec.maxOutputTokens != null && spec.maxOutputTokens! > 0) {
      _maxTokCtrl.text = '${spec.maxOutputTokens}';
    }
    _vision = spec.supportsImage;
    _reasoning = spec.reasoning || spec.reasoningEfforts.isNotEmpty;
    if (_reasoning) {
      _effortMap = ref
          .read(appProvider)
          .kernel
          .providerCodec
          .reasoningEffortsFromExternalNames(spec.reasoningEfforts);
    }
    _modelsDevMatched = spec;
    _err = null;
    _markDirty();
  }

  Future<void> _save() async {
    final id = _idCtrl.text.trim();
    if (id.isEmpty) {
      setState(() => _err = '模型 ID 不能为空');
      return;
    }
    final ctx = int.tryParse(_ctxCtrl.text.trim());
    final maxTok = int.tryParse(_maxTokCtrl.text.trim());
    if (_ctxCtrl.text.trim().isNotEmpty && (ctx == null || ctx <= 0)) {
      setState(() => _err = '上下文窗口必须为正整数');
      return;
    }
    if (_maxTokCtrl.text.trim().isNotEmpty && (maxTok == null || maxTok <= 0)) {
      setState(() => _err = '最大输出 Token 必须为正整数');
      return;
    }
    if (ctx != null && maxTok != null && maxTok > ctx) {
      setState(() => _err = '最大输出 Token ($maxTok) 不能大于上下文窗口 ($ctx)');
      return;
    }
    if (_reasoning) {
      final effortErr = _validateEffortMap(_effortMap);
      if (effortErr != null) {
        setState(() => _err = effortErr);
        return;
      }
    }
    final codec = ref.read(appProvider).kernel.providerCodec;
    if (id != widget.entry.id) {
      final st = ref.read(appProvider);
      final group = st.modelGroups.where((g) => g.id == widget.providerId).firstOrNull;
      final dupInCatalog = group?.models.any((m) => m.id == id) == true;
      final piAiNs = st.effectiveDshNamespaces
          .where((n) => codec.isMultiProviderNamespace(n.ns))
          .firstOrNull;
      final dupInConfig = piAiNs != null &&
          codec.hasStoredModelId(piAiNs.value, widget.providerId, id);
      if (dupInCatalog || dupInConfig) {
        setState(() => _err = '模型 ID「$id」已存在于当前渠道中，请勿重复命名');
        return;
      }
    }
    final normalizedEffortMap = _reasoning
        ? <String, String?>{
            for (final e in codec.orderReasoningEffortMap(_effortMap).entries)
              e.key: e.key == 'off'
                  ? (e.value?.trim().isNotEmpty == true ? e.value!.trim() : null)
                  : (e.value?.trim().isNotEmpty == true ? e.value!.trim() : e.key),
          }
        : null;
    setState(() {
      _saving = true;
      _err = null;
    });
    String? err;
    try {
      err = await ref.read(appProvider.notifier).saveModelParams(
            providerId: widget.providerId,
            modelId: id,
            previousModelId: widget.entry.id,
            displayName: _nameCtrl.text.trim(),
            contextWindow: ctx,
            maxTokens: maxTok,
            reasoning: _reasoning,
            reasoningEffortMap: normalizedEffortMap,
            supportsImage: _vision,
            setAsDefault: _setDefault,
          );
    } catch (e) {
      err = e.toString();
    } finally {
      if (mounted && err != null) {
        setState(() {
          _saving = false;
          _err = err;
        });
      } else if (mounted && _saving) {
        setState(() => _saving = false);
      }
    }
    if (!mounted || err != null) return;
    widget.dirtyNotifier?.value = false;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final curCtx = int.tryParse(_ctxCtrl.text.trim()) ?? 0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('模型 ID', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
            const Spacer(),
            GrassBagSpringTap(
              onTap: _modelsDevLoading
                  ? () {}
                  : () => _scheduleLookup(_idCtrl.text, forceFill: true),
              pressedScale: 0.94,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_modelsDevLoading)
                    GrassBagActivityIndicator(radius: 6, color: t.primary)
                  else
                    Icon(CupertinoIcons.sparkles, size: 12.5, color: t.primary),
                  const SizedBox(width: 4),
                  Text(
                    _modelsDevLoading ? '正在拉取…' : '从 models.dev 智能填充',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        GrassBagTextField(
          controller: _idCtrl,
          insideGlass: true,
          monospace: true,
          fontSize: 13,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          onChanged: (v) {
            _markDirty();
            _scheduleLookup(v);
          },
        ),
        if (_modelsDevMatched != null) ...[
          const SizedBox(height: 7),
          _ModelsDevMatchedChip(
            spec: _modelsDevMatched!,
            onReapply: () => setState(() => _applySpec(_modelsDevMatched!, overwriteId: false)),
          ),
        ],
        if (_modelsDevSuggestions.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 5,
            runSpacing: 5,
            children: [
              for (final s in _modelsDevSuggestions)
                _FilterPill(
                  label: '${s.id}${s.contextWindow != null ? ' · ${(s.contextWindow! / 1000).round()}K' : ''}',
                  active: _modelsDevMatched?.id == s.id,
                  onTap: () => setState(() {
                    _applySpec(s, overwriteId: true);
                    _modelsDevSuggestions = const [];
                  }),
                ),
            ],
          ),
        ],
        const SizedBox(height: 10),
        Text('显示名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
        const SizedBox(height: 5),
        GrassBagTextField(
          controller: _nameCtrl,
          insideGlass: true,
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          onChanged: (_) => _markDirty(),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('上下文窗口', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
                  const SizedBox(height: 5),
                  GrassBagTextField(
                    controller: _ctxCtrl,
                    insideGlass: true,
                    monospace: true,
                    keyboardType: TextInputType.number,
                    fontSize: 13,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                    onChanged: (_) {
                      _markDirty();
                      setState(() {});
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('最大输出 Token', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text2)),
                  const SizedBox(height: 5),
                  GrassBagTextField(
                    controller: _maxTokCtrl,
                    insideGlass: true,
                    monospace: true,
                    keyboardType: TextInputType.number,
                    fontSize: 13,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                    onChanged: (_) => _markDirty(),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final opt in const [(32000, '32K'), (64000, '64K'), (128000, '128K'), (200000, '200K'), (1000000, '1M')])
              _FilterPill(
                label: opt.$2,
                active: curCtx == opt.$1,
                onTap: () {
                  _markDirty();
                  setState(() => _ctxCtrl.text = '${opt.$1}');
                },
              ),
          ],
        ),
        const SizedBox(height: 12),
        GrassBagSheetSection(
          children: [
            GrassBagListTile(
              title: const Text('支持深度思考（可自定义档位与参数）'),
              trailing: GrassBagGlassSwitch(
                value: _reasoning,
                tier: tier,
                activeColor: t.ok,
                onChanged: (v) {
                  _markDirty();
                  setState(() => _reasoning = v);
                },
              ),
            ),
            if (_reasoning)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
                child: _ReasoningEffortsEditor(
                  efforts: _effortMap,
                  onChanged: (next) {
                    _markDirty();
                    setState(() => _effortMap = next);
                  },
                ),
              ),
            GrassBagListTile(
              title: const Text('支持图片视觉输入'),
              trailing: GrassBagGlassSwitch(
                value: _vision,
                tier: tier,
                activeColor: t.ok,
                onChanged: (v) {
                  _markDirty();
                  setState(() => _vision = v);
                },
              ),
            ),
            GrassBagListTile(
              title: const Text('保存后设为默认模型'),
              trailing: GrassBagGlassSwitch(
                value: _setDefault,
                tier: tier,
                onChanged: (v) {
                  _markDirty();
                  setState(() => _setDefault = v);
                },
              ),
            ),
          ],
        ),
        if (_err != null) ...[
          const SizedBox(height: 10),
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.error,
            message: _err!,
            borderRadius: 14,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
        ],
        const SizedBox(height: 14),
        GrassBagPrimaryGlassButton(
          label: ref.read(appProvider).kernel.formatSavingLabel(
                saving: _saving,
                dirty: false,
                submitLabel: '保存模型参数',
              ),
          icon: CupertinoIcons.checkmark_alt,
          tier: tier,
          insideGlass: true,
          enabled: !_saving,
          onTap: _saving ? null : _save,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Canonical Reasoning Efforts + Custom Wire Spelling Editor (via ProviderCodecPort)
// ---------------------------------------------------------------------------

String? _validateEffortMap(Map<String, String?> src) {
  final activeKeys = src.keys.where((k) => k != 'off').toList(growable: false);
  if (activeKeys.isEmpty) {
    return '开启深度思考时，请至少保留 1 个非关闭 (off) 的思考档位';
  }
  return null;
}

class _ModelsDevMatchedChip extends StatelessWidget {
  const _ModelsDevMatchedChip({
    required this.spec,
    required this.onReapply,
  });

  final ModelsDevSpec spec;
  final VoidCallback onReapply;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final parts = <String>[
      if (spec.contextWindow != null) '上下文 ${(spec.contextWindow! / 1000).round()}K',
      if (spec.maxOutputTokens != null) '输出 ${(spec.maxOutputTokens! / 1000).round()}K',
      if (spec.reasoning) '深度思考',
      if (spec.supportsImage) '识图',
    ];
    return _ModelInsetWell(
      borderRadius: 12,
      accent: t.ok,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Row(
        children: [
          Icon(CupertinoIcons.checkmark_seal_fill, size: 13.5, color: t.ok),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              'models.dev 已匹配 ${spec.name}${parts.isNotEmpty ? ' · ${parts.join(' · ')}' : ''}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.2, fontWeight: FontWeight.w500, color: t.ok),
            ),
          ),
          const SizedBox(width: 6),
          GrassBagSpringTap(
            onTap: onReapply,
            pressedScale: 0.92,
            child: Text(
              '重新填充',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: t.primary),
            ),
          ),
        ],
      ),
    );
  }
}

/// Interactive editor for canonical `reasoningEfforts` offering all 7 tiers
/// (`off | minimal | low | medium | high | xhigh | max`) plus per-tier customizable
/// wire parameter values (e.g., `max -> ultra`, `off -> null`).
class _ReasoningEffortsEditor extends StatefulWidget {
  const _ReasoningEffortsEditor({
    required this.efforts,
    required this.onChanged,
  });

  final Map<String, String?> efforts;
  final ValueChanged<Map<String, String?>> onChanged;

  @override
  State<_ReasoningEffortsEditor> createState() => _ReasoningEffortsEditorState();
}

class _ReasoningEffortsEditorState extends State<_ReasoningEffortsEditor> {
  bool _showWireCustom = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final codec = ProviderScope.containerOf(context, listen: false)
        .read(appProvider)
        .kernel
        .providerCodec;
    final canonicalLevels = codec.canonicalReasoningLevels;
    final ordered = codec.orderReasoningEffortMap(widget.efforts);
    final hasCustomWire = ordered.entries.any(
      (e) => e.key == 'off' ? (e.value?.isNotEmpty == true) : (e.value != null && e.value != e.key),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '思考深度档位（点选启用/停用）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: t.text3),
              ),
            ),
            const SizedBox(width: 8),
            GrassBagSpringTap(
              onTap: () => setState(() => _showWireCustom = !_showWireCustom),
              pressedScale: 0.94,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _showWireCustom ? CupertinoIcons.chevron_up : CupertinoIcons.slider_horizontal_3,
                      size: 11.5,
                      color: hasCustomWire ? t.primary : t.text3,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _showWireCustom ? '收起参数映射' : (hasCustomWire ? '已自定义参数' : '自定义发送值'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: hasCustomWire ? t.primary : t.text3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final lvl in canonicalLevels)
              _FilterPill(
                label: '${lvl.$2} (${lvl.$1})',
                active: ordered.containsKey(lvl.$1),
                onTap: () {
                  final next = Map<String, String?>.from(ordered);
                  if (next.containsKey(lvl.$1)) {
                    final nonOffCount = next.keys.where((k) => k != 'off').length;
                    if (lvl.$1 != 'off' && nonOffCount <= 1) {
                      ProviderScope.containerOf(context, listen: false)
                          .read(appProvider.notifier)
                          .showToast('至少保留一个推理档位', tone: ToastTone.info);
                      return;
                    }
                    next.remove(lvl.$1);
                  } else {
                    next[lvl.$1] = lvl.$1 == 'off' ? null : lvl.$1;
                  }
                  widget.onChanged(codec.orderReasoningEffortMap(next));
                },
              ),
          ],
        ),
        if (_showWireCustom) ...[
          const SizedBox(height: 8),
          Divider(height: 0.5, color: t.sep),
          const SizedBox(height: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '为每个档位自定义发送给 API 的 reasoning_effort 值（留空则使用默认档位名；off 留空表示不发送参数）',
                style: TextStyle(fontSize: 10.8, height: 1.38, color: t.text3),
              ),
              const SizedBox(height: 7),
              for (final entry in ordered.entries) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 68,
                        child: Text(
                          entry.key,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: t.text2,
                          ),
                        ),
                      ),
                      Expanded(
                        child: _WireValueField(
                          key: ValueKey('wire-${entry.key}'),
                          levelKey: entry.key,
                          initialValue: entry.value ?? '',
                          onChanged: (val) {
                            final next = Map<String, String?>.from(ordered);
                            final trimmed = val.trim();
                            next[entry.key] = trimmed.isEmpty ? null : trimmed;
                            widget.onChanged(next);
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

class _WireValueField extends StatefulWidget {
  const _WireValueField({
    super.key,
    required this.levelKey,
    required this.initialValue,
    required this.onChanged,
  });

  final String levelKey;
  final String initialValue;
  final ValueChanged<String> onChanged;

  @override
  State<_WireValueField> createState() => _WireValueFieldState();
}

class _WireValueFieldState extends State<_WireValueField> {
  late final TextEditingController _ctrl;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
    _focusNode = FocusNode();
  }

  @override
  void didUpdateWidget(covariant _WireValueField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focusNode.hasFocus && oldWidget.initialValue != widget.initialValue && _ctrl.text != widget.initialValue) {
      _ctrl.value = TextEditingValue(
        text: widget.initialValue,
        selection: TextSelection.collapsed(offset: widget.initialValue.length),
      );
    }
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GrassBagTextField(
      controller: _ctrl,
      focusNode: _focusNode,
      insideGlass: true,
      monospace: true,
      fontSize: 11.5,
      borderRadius: 10,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6.5),
      placeholder: widget.levelKey == 'off' ? '留空（不发送）' : '默认 ${widget.levelKey}（如 ultra）',
      onChanged: widget.onChanged,
    );
  }
}

// ---------------------------------------------------------------------------
// Modern Apple iOS 27 Minimalist Flat-Translucent Primitives (Model Config)
// ---------------------------------------------------------------------------

/// Restrained translucent liquid frosted platter aligned with approved R4-U6:
/// uses native [GrassBagFresnelGlassSurface] with soft translucent tint,
/// `elevated: false` (zero dirty shadows), and `paintTopSheen: false`
/// (zero old skeuomorphic white top specular arcs). Inner pills/wells/badges
/// never nest [GrassBagFresnelGlassSurface], eliminating all glass-on-glass.
class _ModelFlatPlatter extends StatelessWidget {
  const _ModelFlatPlatter({
    required this.child,
    this.borderRadius = 22.0,
    this.padding,
  });

  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.035 : 0.055)!
                .withValues(alpha: isLiquid ? 0.62 : 0.76)
            : Colors.white.withValues(alpha: isLiquid ? 0.72 : 0.84));

    if (highContrast) {
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: fill,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(borderRadius),
            side: BorderSide(color: t.sepStrong, width: 1.0),
          ),
        ),
        child: padding != null ? Padding(padding: padding!, child: child) : child,
      );
    }

    return GrassBagFresnelGlassSurface(
      borderRadius: borderRadius,
      padding: padding,
      elevated: false,
      paintTopSheen: false,
      tintColor: fill,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// Restrained iOS 27 grouped section built on [_ModelFlatPlatter] with crisp
/// 0.5px indented hairline dividers and calm section header typography.
class _ModelGroupedPlatter extends StatelessWidget {
  const _ModelGroupedPlatter({
    required this.children,
    this.header,
    this.dividerIndent = 60.0,
  });

  final List<Widget> children;
  final String? header;
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      rows.add(children[i]);
      if (i < children.length - 1) {
        rows.add(
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: dividerIndent,
            endIndent: 16,
            color: t.sep,
          ),
        );
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, bottom: 8),
            child: Text(
              header!,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.12,
                color: t.text3,
              ),
            ),
          ),
        _ModelFlatPlatter(
          borderRadius: 22,
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: rows,
          ),
        ),
      ],
    );
  }
}

/// Low-contrast flat-translucent inset well nested inside platters or sheets
/// (zero nested glass, zero Fresnel rim, zero shadow, borderless outside High
/// Contrast mode; adapts translucency across `liquid` / `frosted` / `solid`).
class _ModelInsetWell extends StatelessWidget {
  const _ModelInsetWell({
    required this.child,
    this.borderRadius = 14.0,
    this.accent,
    this.padding,
  });

  final Widget child;
  final double borderRadius;
  final Color? accent;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final Color fill;
    if (accent != null) {
      fill = accent!.withValues(
        alpha: t.isDark
            ? (isSolid ? 0.19 : (isLiquid ? 0.12 : 0.155))
            : (isSolid ? 0.13 : (isLiquid ? 0.08 : 0.105)),
      );
    } else {
      fill = t.isDark
          ? Colors.white.withValues(
              alpha: isSolid ? 0.095 : (isLiquid ? 0.05 : 0.072),
            )
          : const Color(0xFF0F2236).withValues(
              alpha: isSolid ? 0.072 : (isLiquid ? 0.036 : 0.052),
            );
    }
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;

    return Container(
      padding: padding,
      decoration: ShapeDecoration(
        color: fill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: side,
        ),
      ),
      child: child,
    );
  }
}

/// Calm low-contrast flat-translucent pill/tag for inside cards and rows
/// (zero nested glass, zero specular Fresnel rims, borderless outside High
/// Contrast mode; adapts translucency across `liquid` / `frosted` / `solid`).
class _ModelNeutralPill extends StatelessWidget {
  const _ModelNeutralPill({
    required this.child,
    this.accent,
    this.borderRadius,
    this.padding = const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
  });

  final Widget child;
  final Color? accent;
  final double? borderRadius;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final Color fill;
    if (accent != null) {
      fill = accent!.withValues(
        alpha: t.isDark
            ? (isSolid ? 0.21 : (isLiquid ? 0.145 : 0.175))
            : (isSolid ? 0.145 : (isLiquid ? 0.09 : 0.118)),
      );
    } else {
      fill = t.isDark
          ? Colors.white.withValues(
              alpha: isSolid ? 0.115 : (isLiquid ? 0.068 : 0.09),
            )
          : const Color(0xFF0F2236).withValues(
              alpha: isSolid ? 0.085 : (isLiquid ? 0.048 : 0.066),
            );
    }
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    final ShapeBorder shape = borderRadius != null
        ? RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(borderRadius!),
            side: side,
          )
        : StadiumBorder(side: side);

    return Container(
      padding: padding,
      decoration: ShapeDecoration(color: fill, shape: shape),
      child: child,
    );
  }
}

/// Restrained circular neutral icon button (flat translucent, borderless outside
/// High Contrast mode, adapting translucency across `liquid` / `frosted` / `solid`)
/// using native `CupertinoActivityIndicator` when loading.
class _ModelIconCircleButton extends StatelessWidget {
  const _ModelIconCircleButton({
    required this.onTap,
    required this.icon,
    this.loading = false,
  });

  final VoidCallback onTap;
  final IconData icon;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final fill = t.isDark
        ? Colors.white.withValues(
            alpha: isSolid ? 0.12 : (isLiquid ? 0.072 : 0.095),
          )
        : const Color(0xFF0F2236).withValues(
            alpha: isSolid ? 0.085 : (isLiquid ? 0.046 : 0.065),
          );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;

    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.88,
      enablePointerGlow: false,
      haptic: true,
      child: Container(
        width: 32,
        height: 32,
        alignment: Alignment.center,
        decoration: ShapeDecoration(
          color: fill,
          shape: CircleBorder(side: side),
        ),
        child: loading
            ? GrassBagActivityIndicator(radius: 7, color: t.primary)
            : Icon(icon, size: 15, color: t.text2),
      ),
    );
  }
}

/// Crisp flat-translucent superellipse icon badge aligned with modern iOS 27
/// restrained styling (borderless outside High Contrast mode; adapts tinted
/// translucency across `liquid` / `frosted` / `solid`).
class _ModelFrostedIconBadge extends StatelessWidget {
  const _ModelFrostedIconBadge({
    required this.icon,
    required this.accent,
    this.size = 36.0,
    this.radius = 11.0,
    this.iconSize = 17.0,
  });

  final IconData icon;
  final Color accent;
  final double size;
  final double radius;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final fg = t.isDark ? Color.lerp(accent, Colors.white, 0.24)! : accent;
    final bg = accent.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.23 : (isLiquid ? 0.155 : 0.19))
          : (isSolid ? 0.155 : (isLiquid ? 0.095 : 0.125)),
    );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(radius),
          side: side,
        ),
      ),
      child: Icon(icon, size: iconSize, color: fg),
    );
  }
}

/// Frameless Apple iOS 27 floating empty & offline hero rendered directly on the
/// ambient page canvas with zero enclosing box: 70dp soft micro-frosted squircle
/// icon + crisp title + calm subtitle + floating translucent action capsules.
class _ModelFramelessEmptyHero extends StatelessWidget {
  const _ModelFramelessEmptyHero({
    this.badgeKey,
    required this.icon,
    required this.accent,
    required this.title,
    required this.subtitle,
    this.statusTag,
    this.loading = false,
    this.topPadding = 24.0,
    this.bottomPadding = 28.0,
    this.actions = const [],
  });

  final Key? badgeKey;
  final IconData icon;
  final Color accent;
  final String title;
  final String subtitle;
  final String? statusTag;
  final bool loading;
  final double topPadding;
  final double bottomPadding;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final badgeFill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.075 : 0.105)
            : Colors.white.withValues(alpha: isLiquid ? 0.78 : 0.88));
    final badgeBorder = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    final iconColor =
        t.isDark ? Color.lerp(accent, Colors.white, 0.22)! : accent;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, topPadding, 16, bottomPadding),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              key: badgeKey,
              width: 70,
              height: 70,
              alignment: Alignment.center,
              decoration: ShapeDecoration(
                color: badgeFill,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(21),
                  side: badgeBorder,
                ),
              ),
              child: loading
                  ? GrassBagActivityIndicator(radius: 11, color: iconColor)
                  : Icon(icon, size: 30, color: iconColor),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 17.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
                color: t.text,
              ),
            ),
            if (statusTag != null && statusTag!.isNotEmpty) ...[
              const SizedBox(height: 7),
              _ModelNeutralPill(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2.5),
                child: Text(
                  statusTag!,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: t.text2,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 7),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 292),
              child: Text(
                subtitle,
                textAlign: TextAlign.center,
                maxLines: 3,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.44,
                  color: t.text3,
                ),
              ),
            ),
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: actions,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Pure alpha [ShaderMask] fading horizontal scroll overflow at the trailing edge.
class _ModelEdgeFadeMask extends StatelessWidget {
  const _ModelEdgeFadeMask({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [Colors.white, Colors.white, Colors.transparent],
        stops: [0.0, 0.90, 1.0],
      ).createShader(bounds),
      child: child,
    );
  }
}
