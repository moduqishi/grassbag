import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../ui_adapter/surface_host.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../features/presets_manager_page.dart';
import '../sdui/schemastery_form.dart';
import 'model_config_view.dart';

/// Build live dynamic schema option map from connected host metadata.
Map<String, List<SchemaDynamicOption>> buildDynamicSchemaOptions(GrassBagAppState state) {
  final settingsPort = state.kernel.settingsPort;
  final out = <String, List<SchemaDynamicOption>>{};
  for (final e in state.dshDynamicOptions.entries) {
    out[e.key] = [
      for (final o in e.value)
        SchemaDynamicOption(value: o.value, label: o.label, description: o.description),
    ];
  }
  final permKey =
      settingsPort.dynamicOptionKey(SettingsDomain.permissions, 'defaultPreset');
  if (!out.containsKey(permKey) && state.effectivePermissionTiers.isNotEmpty) {
    out[permKey] = [
      for (final p in state.effectivePermissionTiers)
        if (p.id != 'auto')
          SchemaDynamicOption(value: p.id, label: p.name, description: p.desc),
    ];
  }
  final presetKey = settingsPort.dynamicOptionKey(
      SettingsDomain.presetRegistry, 'selectedDefault');
  if (!out.containsKey(presetKey) && state.presets.isNotEmpty) {
    out[presetKey] = [
      for (final p in state.presets)
        SchemaDynamicOption(value: p.id, label: p.name, description: p.desc),
    ];
  }
  return out;
}

/// Flatten live DSH model catalog for quick model pickers inside Schemastery forms.
List<(String, String, String)> buildAvailableModelTuples(GrassBagAppState state) {
  final out = <(String, String, String)>[];
  for (final g in state.modelGroups) {
    for (final m in g.models) {
      out.add((g.id, m.id, '${m.name} (${g.name})'));
    }
  }
  return out;
}

/// Open a live recursive Schemastery editor sheet for ANY real DSH namespace.
void showDshNamespaceEditorSheet(
  BuildContext context,
  WidgetRef ref,
  DshSettingsNamespace ns,
) {
  var isDirty = false;
  final nativeViewport = GbPageScope.of(context) != null;
  final openingHost = ref.read(appProvider).activeHostId;
  int? editedRevision;
  showGrassBagSheet<void>(
    context,
    title: ns.title,
    scrollableBody: !nativeViewport,
    subtitle: '${ns.ns} · ${ns.subtitle}',
    expandable: true,
    onWillDismiss: () async {
      if (!isDirty || !context.mounted) return true;
      return showGrassBagConfirmDialog(
        context,
        title: '放弃未保存修改？',
        message: '「${ns.title}」的更改尚未保存，离开后将丢失。',
        confirmLabel: '放弃修改',
        isDestructive: true,
      );
    },
    bodyBuilder: (ctx) => Consumer(
      builder: (cCtx, cRef, _) {
        cRef.watch(
          appProvider.select(
            (s) => (
              activeHostId: s.activeHostId,
              dshNamespaces: s.dshNamespaces,
              dshDynamicOptions: s.dshDynamicOptions,
              presets: s.presets,
              permissionTiers: s.permissionTiers,
              modelGroups: s.modelGroups,
              glassTier: s.glassTier,
              connectionPhase: s.connectionPhase,
            ),
          ),
        );
        final state = cRef.read(appProvider);
        final ctrl = cRef.read(appProvider.notifier);
        final currentNs = state.activeHostId == openingHost
            ? state.effectiveDshNamespaces.where((n) => n.ns == ns.ns).firstOrNull : null;
        final liveNs = currentNs ?? ns;
        return SchemasteryForm(
          ownsViewport: nativeViewport,
          kernel: state.kernel,
          namespaceId: liveNs.ns,
          secretPaths: liveNs.secrets,
          schema: liveNs.schema,
          initialValues: liveNs.value,
          tier: state.glassTier,
          readOnly: currentNs == null || !liveNs.writable || !state.isDshConnected,
          dynamicOptions: buildDynamicSchemaOptions(state),
          availableModels: buildAvailableModelTuples(state),
          submitLabel: '保存配置',
          onDirtyChanged: (dirty) {
            isDirty = dirty;
            editedRevision = dirty ? liveNs.revision : null;
          },
          onSubmit: (vals) async {
            final current = cRef.read(appProvider);
            final latest = current.effectiveDshNamespaces.where((n) => n.ns == ns.ns).firstOrNull;
            if (!current.isDshConnected || current.activeHostId != openingHost ||
                latest == null || !latest.writable) {
              return '主机或写入权限已变化，请重新打开配置。';
            }
            if (latest.revision != (editedRevision ?? liveNs.revision)) {
              return '配置已在其他位置更新。请复制当前修改后重新打开，避免覆盖较新的设置。';
            }
            final ops = [
              for (final op in current.kernel.schemaNormalizer.computeMutationOps(
                liveNs.value,
                vals,
                secretPaths: liveNs.secrets.toSet(),
              ))
                op.toWireMap(),
            ];
            if (ops.isEmpty) {
              isDirty = false;
              ctrl.showToast('配置未发生变化', tone: ToastTone.info);
              if (cCtx.mounted) Navigator.of(cCtx).pop();
              return null;
            }
            final err = await ctrl.mutateDshNamespace(liveNs.ns, ops);
            if (err == null) {
              isDirty = false;
              if (cCtx.mounted) Navigator.of(cCtx).pop();
            }
            return err;
          },
        );
      },
    ),
  );
}

/// Searchable external LLM Providers & API Credentials sheet (`/gbridge/v1/providers` & `/credentials`).
/// Configured providers always stay pinned at top, and tapping any row opens the unified visual editor.
void showProviderCredentialsSheet(BuildContext context, WidgetRef ref) {
  showGrassBagSheet<void>(
    context,
    title: '模型渠道与 API 密钥',
    subtitle: '已配置渠道置顶，支持添加自定义中转站',
    bodyBuilder: (_) => const _SearchableProviderCredentialsBody(),
  );
}

class _SearchableProviderCredentialsBody extends ConsumerStatefulWidget {
  const _SearchableProviderCredentialsBody();

  @override
  ConsumerState<_SearchableProviderCredentialsBody> createState() =>
      _SearchableProviderCredentialsBodyState();
}

class _SearchableProviderCredentialsBodyState
    extends ConsumerState<_SearchableProviderCredentialsBody> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          providerCredentials: s.providerCredentials,
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
          kernel: s.kernel,
        ),
      ),
    );
    final st = ref.read(appProvider);
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final kernelName = st.kernel.descriptor.effectiveShortName;
    final q = _query.trim().toLowerCase();
    final sorted = List<ProviderCredentialItem>.of(st.providerCredentials)
      ..sort((a, b) => (b.configured ? 1 : 0) - (a.configured ? 1 : 0));
    final visible = q.isEmpty
        ? sorted
        : sorted
            .where((p) =>
                p.name.toLowerCase().contains(q) ||
                p.id.toLowerCase().contains(q) ||
                p.envRef.toLowerCase().contains(q))
            .toList(growable: false);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGlassSearchBar(
          controller: _searchCtrl,
          placeholder: '搜索 ${st.providerCredentials.length} 个模型渠道或密钥变量…',
          tier: st.glassTier,
          insideGlass: true,
          onChanged: (v) => setState(() => _query = v),
        ),
        const SizedBox(height: 10),
        GrassBagSecondaryGlassButton(
          label: '添加自定义中转站 / OpenAI 兼容渠道',
          icon: CupertinoIcons.plus_circle_fill,
          tier: st.glassTier,
          insideGlass: true,
          accentForeground: true,
          onTap: () {
            final navCtx = Navigator.of(context, rootNavigator: true).context;
            Navigator.of(context).pop();
            Future<void>.delayed(const Duration(milliseconds: 180), () {
              if (!navCtx.mounted) return;
              showVisualProviderEditorSheet(
                navCtx,
                providerId: '',
                settingsNs: st.kernel.providerCodec.multiProviderNamespace,
                initialDisplayName: '',
                initialBaseUrl: '',
                initialEnvRef: '',
                initialProtocol: 'openai-completions',
                isCustomNew: true,
              );
            });
          },
        ),
        const SizedBox(height: 10),
        if (visible.isEmpty)
          GrassBagSheetSection(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
            children: [
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    st.providerCredentials.isEmpty
                        ? '暂未获取到渠道列表，请确认 $kernelName 主机已连接'
                        : '未找到匹配「$_query」的渠道',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: t.text3),
                  ),
                  if (q.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    GrassBagSecondaryGlassButton(
                      label: '清除搜索',
                      height: 32,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: st.glassTier,
                      insideGlass: true,
                      onTap: () {
                        _searchCtrl.clear();
                        setState(() => _query = '');
                      },
                    ),
                  ],
                ],
              ),
            ],
          )
        else
          GrassBagSheetSection(
            dividerIndent: 56,
            children: [
              for (final p in visible)
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: p.configured
                        ? CupertinoIcons.checkmark_seal_fill
                        : CupertinoIcons.lock_fill,
                    color: p.configured ? t.ok : t.text3,
                    size: 32,
                    iconSize: 15,
                    filled: p.configured,
                  ),
                  title: Text(p.name, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                  subtitle: Text(
                    p.configured
                        ? '${p.envRef} · ${p.baseUrl.isNotEmpty ? p.baseUrl : (p.maskedKey.isEmpty ? '已配置' : p.maskedKey)}'
                        : '${p.envRef} · 未配置密钥',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: p.configured
                          ? (isSolid
                              ? t.okSoft
                              : t.ok.withValues(alpha: t.isDark ? 0.18 : 0.11))
                          : (isSolid
                              ? (t.isDark ? t.fill2 : t.fill1)
                              : (t.isDark
                                  ? const Color(0xFFFFFFFF).withValues(
                                      alpha: ambientTier == GrassBagGlassTier.liquid ? 0.08 : 0.10,
                                    )
                                  : const Color(0x0E122436))),
                      shape: StadiumBorder(
                        side: highContrast
                            ? BorderSide(
                                color: p.configured ? t.ok : t.sepStrong,
                                width: 0.9,
                              )
                            : BorderSide.none,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 3.5),
                      child: Text(
                        p.configured ? '编辑' : '配置',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: p.configured ? t.ok : t.text2,
                        ),
                      ),
                    ),
                  ),
                  onTap: () {
                    final navCtx = Navigator.of(context, rootNavigator: true).context;
                    final codec = st.kernel.providerCodec;
                    final piAiNs = st.effectiveDshNamespaces
                        .where((n) => n.ns == codec.multiProviderNamespace)
                        .firstOrNull;
                    final piCfg = piAiNs != null
                        ? codec.extractProviderEntry(piAiNs.value, p.id)
                        : null;
                    final proto = codec.resolveApiProtocol(
                      explicit: piCfg?['api']?.toString() ?? p.description,
                      providerId: p.id,
                      baseUrl: p.baseUrl,
                    );
                    Navigator.of(context).pop();
                    Future<void>.delayed(const Duration(milliseconds: 180), () {
                      if (!navCtx.mounted) return;
                      showVisualProviderEditorSheet(
                        navCtx,
                        providerId: p.id,
                        settingsNs: p.settingsNs,
                        initialDisplayName: p.name,
                        initialBaseUrl: p.baseUrl,
                        initialEnvRef: p.envRef,
                        initialProtocol: proto,
                        isCustomNew: false,
                      );
                    });
                  },
                ),
            ],
          ),
      ],
    );
  }
}

/// Real Config Export / Import JSON Sync Sheet (disposes `TextEditingController` cleanly).
void showConfigSyncSheet(BuildContext context, WidgetRef ref) {
  showGrassBagSheet<void>(
    context,
    title: '偏好与主机同步',
    subtitle: '仅含外观偏好与脱敏主机清单，不含模型与令牌',
    bodyBuilder: (_) => const _ConfigSyncSheetBody(),
  );
}

class _ConfigSyncSheetBody extends ConsumerStatefulWidget {
  const _ConfigSyncSheetBody();

  @override
  ConsumerState<_ConfigSyncSheetBody> createState() => _ConfigSyncSheetBodyState();
}

class _ConfigSyncSheetBodyState extends ConsumerState<_ConfigSyncSheetBody> {
  late final TextEditingController _jsonCtrl;
  String? _err;

  bool _replaceHosts = false;

  @override
  void initState() {
    super.initState();
    _jsonCtrl = TextEditingController(text: ref.read(appProvider.notifier).exportConfigJson());
  }

  @override
  void dispose() {
    _jsonCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final ctrl = ref.read(appProvider.notifier);
    final preview = ctrl.previewImportConfigJson(_jsonCtrl.text);
    final addedHosts = (preview?['addedHosts'] as int?) ?? 0;
    final updatedHosts = (preview?['updatedHosts'] as int?) ?? 0;
    final preservedHosts = (preview?['preservedExistingHosts'] as int?) ?? 0;
    final originChanged = (preview?['originChangedHosts'] as int?) ?? 0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _jsonCtrl,
          insideGlass: true,
          monospace: true,
          fontSize: 11.5,
          minLines: 8,
          maxLines: 11,
          borderRadius: 16,
          padding: const EdgeInsets.all(12),
          hasError: _err != null,
          onChanged: (_) {
            setState(() => _err = null);
          },
        ),
        if (preview != null) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9.5),
            decoration: ShapeDecoration(
              color: originChanged > 0
                  ? (isSolid
                      ? Color.alphaBlend(
                          t.warn.withValues(alpha: t.isDark ? 0.16 : 0.10),
                          t.cardSolid,
                        )
                      : t.warn.withValues(
                          alpha: t.isDark
                              ? (ambientTier == GrassBagGlassTier.liquid ? 0.13 : 0.16)
                              : (ambientTier == GrassBagGlassTier.liquid ? 0.08 : 0.10),
                        ))
                  : (isSolid
                      ? (t.isDark ? t.fill2 : t.fill1)
                      : (t.isDark
                          ? const Color(0xFFFFFFFF).withValues(
                              alpha: ambientTier == GrassBagGlassTier.liquid ? 0.072 : 0.09,
                            )
                          : const Color(0x0E122436))),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(14),
                side: highContrast
                    ? BorderSide(
                        color: originChanged > 0 ? t.warn : t.sepStrong,
                        width: 1.0,
                      )
                    : BorderSide.none,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _replaceHosts
                      ? '替换模式预览：新增 $addedHosts 台 · 更新 $updatedHosts 台 · 移除现有未列出 $preservedHosts 台主机及其凭证'
                      : '合并模式预览：新增 $addedHosts 台 · 更新 $updatedHosts 台 · 保留现有 $preservedHosts 台主机及凭证',
                  style: TextStyle(fontSize: 11.5, color: t.text, height: 1.35),
                ),
                if (originChanged > 0) ...[
                  const SizedBox(height: 3),
                  Text(
                    '有 $originChanged 台主机地址已变化，将不会复用旧凭证（需重新认证）',
                    style: TextStyle(fontSize: 11, color: t.warn, height: 1.3),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 8),
          GrassBagSheetSection(
            children: [
              GrassBagListTile(
                title: Text(
                  '覆盖替换主机列表',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: _replaceHosts ? t.warn : t.text,
                  ),
                ),
                subtitle: const Text('开启后将清空未列出的远程主机与凭证'),
                trailing: GrassBagGlassSwitch(
                  value: _replaceHosts,
                  tier: tier,
                  onChanged: (v) => setState(() => _replaceHosts = v),
                ),
              ),
            ],
          ),
        ],
        if (preview == null && _jsonCtrl.text.trim().isNotEmpty && _err == null) ...[
          const SizedBox(height: 6),
          Text(
            'JSON 语法尚未有效，请检查引号、逗号或粘贴完整的配置快照',
            style: TextStyle(fontSize: 11.5, color: t.warn),
          ),
        ],
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '复制快照',
                icon: CupertinoIcons.doc_on_doc,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Clipboard.setData(ClipboardData(text: _jsonCtrl.text));
                  ctrl.showToast('已复制脱敏后的配置快照 JSON');
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '粘贴替换',
                icon: CupertinoIcons.doc_on_clipboard,
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                onTap: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (!mounted) return;
                  final txt = data?.text?.trim() ?? '';
                  if (txt.isEmpty) {
                    ctrl.showToast('剪贴板为空', tone: ToastTone.info);
                    return;
                  }
                  setState(() {
                    _jsonCtrl.text = txt;
                    _err = null;
                  });
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        GrassBagPrimaryGlassButton(
          label: _replaceHosts ? '覆盖替换主机并应用' : '合并应用配置快照',
          icon: CupertinoIcons.square_arrow_down,
          tier: tier,
          insideGlass: true,
          onTap: () async {
            if (_replaceHosts) {
              final confirmed = await showGrassBagConfirmDialog(
                context,
                title: '覆盖替换全部远程主机？',
                message: '此操作会移除快照中未列出的现有远程主机及其已保存凭证，无法恢复。确认继续吗？',
                confirmLabel: '确认覆盖应用',
                isDestructive: true,
              );
              if (!confirmed || !context.mounted) return;
            }
            final ok = ctrl.importConfigJson(
              _jsonCtrl.text,
              replaceHosts: _replaceHosts,
            );
            if (ok) {
              if (context.mounted) Navigator.of(context).pop();
            } else {
              setState(() => _err = '配置 JSON 格式无效，请检查语法后重试');
            }
          },
        ),
      ],
    );
  }
}

/// Open local preset creation & management sheet.
void showCreatePresetSheet(BuildContext context, WidgetRef ref) {
  final state = ref.read(appProvider);
  if (!state.isDshConnected) {
    final kernelName = state.kernel.descriptor.effectiveShortName;
    ref.read(appProvider.notifier).showToast(
          '请先连接到运行中的 $kernelName 主机后再创建或管理角色预设',
          tone: ToastTone.warn,
        );
    return;
  }
  showEditLocalPresetSheet(context, ref);
}
