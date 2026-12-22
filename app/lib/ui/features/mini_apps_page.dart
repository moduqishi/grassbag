import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../data/grassbag_storage.dart';
import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/mini_app_launch_route.dart';
import '../../ui_adapter/mini_app_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import 'mini_app_review.dart';
import 'mini_app_studio_ide.dart';

/// Form-factor descriptor shown in Step 1 of the AI Mini-App Creation flow.
@immutable
class MiniAppFormFactorOption {
  const MiniAppFormFactorOption({
    required this.id,
    required this.label,
    required this.icon,
    required this.promptHint,
  });

  final String id;
  final String label;
  final IconData icon;
  final String promptHint;
}

/// Supported form-factor options for [MiniAppCreationBrief.formFactor].
const List<MiniAppFormFactorOption> kMiniAppFormFactorOptions =
    <MiniAppFormFactorOption>[
  MiniAppFormFactorOption(
    id: 'auto',
    label: '自动判断',
    icon: CupertinoIcons.sparkles,
    promptHint: '根据需求自动选择最贴合场景的页面结构与导航方式',
  ),
  MiniAppFormFactorOption(
    id: 'singleTool',
    label: '单页效率工具',
    icon: CupertinoIcons.hammer,
    promptHint: '聚焦单页核心操作，即开即用、一步完成任务',
  ),
  MiniAppFormFactorOption(
    id: 'multiTabApp',
    label: '多 Tab 独立应用',
    icon: CupertinoIcons.square_grid_2x2,
    promptHint: '提供清晰的底部多 Tab 导航，像独立 App 一样分区管理内容与统计',
  ),
  MiniAppFormFactorOption(
    id: 'dashboard',
    label: '数据看板',
    icon: CupertinoIcons.chart_bar_alt_fill,
    promptHint: '以关键指标卡、趋势统计与可筛选明细列表为主视图',
  ),
  MiniAppFormFactorOption(
    id: 'contentNotes',
    label: '内容记录',
    icon: CupertinoIcons.doc_text,
    promptHint: '以清晰可读的条目流、标签归类与离线持久化记录为主体验',
  ),
];

/// Immutable structured brief produced by the 3-step AI Mini-App Creation flow.
///
/// Keeps user intent, form factor, visual theme preset, optional accent color,
/// style notes, and minimal-privilege AI capability toggles strongly typed so
/// every kernel receives a clean, deterministic creation prompt with zero
/// hardcoded kernel names.
@immutable
class MiniAppCreationBrief {
  const MiniAppCreationBrief({
    this.goal = '',
    this.formFactor = 'auto',
    this.themePreset = MiniAppThemePreset.liquidGlass,
    this.accentColor,
    this.customStyleNote = '',
    this.exposeAiSkill = false,
    this.enableInAppAi = false,
    this.acceptance = '',
    this.preferScripting = true,
  });

  /// One-sentence user goal describing what the Mini-App should do.
  final String goal;

  /// Target application structure: `'auto'`, `'singleTool'`, `'multiTabApp'`,
  /// `'dashboard'`, or `'contentNotes'`.
  final String formFactor;

  /// Selected visual style preset (defaults to [MiniAppThemePreset.liquidGlass]).
  final MiniAppThemePreset themePreset;

  /// Optional theme accent color (Apple HIG swatch id like `'emerald'` or CSS hex).
  final String? accentColor;

  /// Optional natural-language style guidance when [themePreset] is `custom`.
  final String customStyleNote;

  /// Whether to register main-chat callable AI skills (default `false` — minimal privilege).
  final bool exposeAiSkill;

  /// Whether to use embedded in-app `GrassBag.ai` capabilities (default `false` — minimal privilege).
  final bool enableInAppAi;

  /// Optional acceptance criteria provided in advanced settings.
  final String acceptance;

  /// Whether to target Scripting TSX (`true`, default) or declarative JSON (`false`).
  final bool preferScripting;

  MiniAppCreationBrief copyWith({
    String? goal,
    String? formFactor,
    MiniAppThemePreset? themePreset,
    String? accentColor,
    bool clearAccentColor = false,
    String? customStyleNote,
    bool? exposeAiSkill,
    bool? enableInAppAi,
    String? acceptance,
    bool? preferScripting,
  }) {
    return MiniAppCreationBrief(
      goal: goal ?? this.goal,
      formFactor: formFactor ?? this.formFactor,
      themePreset: themePreset ?? this.themePreset,
      accentColor: clearAccentColor ? null : (accentColor ?? this.accentColor),
      customStyleNote: customStyleNote ?? this.customStyleNote,
      exposeAiSkill: exposeAiSkill ?? this.exposeAiSkill,
      enableInAppAi: enableInAppAi ?? this.enableInAppAi,
      acceptance: acceptance ?? this.acceptance,
      preferScripting: preferScripting ?? this.preferScripting,
    );
  }

  static MiniAppFormFactorOption _resolveFormFactor(String id) {
    for (final opt in kMiniAppFormFactorOptions) {
      if (opt.id == id) return opt;
    }
    return kMiniAppFormFactorOptions.first;
  }

  static String _presetDisplayName(MiniAppThemePreset preset) => switch (preset) {
        MiniAppThemePreset.liquidGlass => 'iOS 27 液态玻璃',
        MiniAppThemePreset.minimalFlat => '极简平面',
        MiniAppThemePreset.editorial => '暖纸杂志',
        MiniAppThemePreset.solidNative => '经典实色',
        MiniAppThemePreset.custom => '自定义',
      };

  /// Generates a clear, structured AI creation prompt parameterized by the
  /// active kernel's [kernelName] and [supportsRpcTools] capability flag.
  String toPrompt({
    required String kernelName,
    required bool supportsRpcTools,
  }) {
    final sb = StringBuffer();
    final cleanGoal = goal.trim();
    final cleanKernel = kernelName.trim().isNotEmpty ? kernelName.trim() : '当前内核';
    final formOpt = _resolveFormFactor(formFactor);
    final cleanAccent = accentColor?.trim();
    final hasAccent = cleanAccent != null && cleanAccent.isNotEmpty;
    final cleanStyleNote = customStyleNote.trim();
    final cleanAcceptance = acceptance.trim();
    final modeLabel = preferScripting
        ? 'Scripting TSX 原生小程序'
        : 'GbUiProtocol v$kGbUiProtocolVersion 声明式 JSON 小程序';

    sb.writeln('请帮我创建一个 $modeLabel：');
    sb.writeln(cleanGoal.isNotEmpty ? cleanGoal : '请设计并实现一个精致实用的原生小程序');
    sb.writeln();

    sb.writeln('## 应用形态与外观设计');
    sb.writeln('- 应用形态：${formOpt.label}（`formFactor: "${formOpt.id}"`）—— ${formOpt.promptHint}。');
    sb.writeln(
      '- 外观预设：`${themePreset.name}`（${_presetDisplayName(themePreset)}），请在 `script.json` 的 `"theme"` 中声明 `"preset": "${themePreset.name}"`。',
    );
    if (hasAccent) {
      final swatch = findMiniAppAccentSwatch(cleanAccent);
      final swatchDesc = swatch != null ? '（${swatch.label}）' : '';
      sb.writeln(
        '- 主题强调色：`"accentColor": "$cleanAccent"`$swatchDesc，请将其配置到 `theme.accentColor` 并在关键操作与徽章中克制点缀。',
      );
    } else {
      sb.writeln('- 主题强调色：随预设默认配色，保持主画布纯净中性，避免整屏着色污染。');
    }
    if (cleanStyleNote.isNotEmpty) {
      sb.writeln('- 风格补充描述：$cleanStyleNote');
    }
    sb.writeln(
      '- 设计基线：默认遵循 Apple iOS 27 独立 App 规范（纯净中性画布、轻透液态玻璃/匹配预设质感、克制留白、清晰层级、支持浅/深色与大字号，避免硬框堆叠或 45° 反光装饰）。',
    );
    sb.writeln();

    sb.writeln('## 能力边界与最小权限');
    if (preferScripting && exposeAiSkill) {
      sb.writeln(
        '- 主对话 AI 技能：启用（`exposeAiSkill: true`）。请在 `script.json` 的 `"skills"` 注册 1~2 个高价值技能并在 `skills.ts` 导出对应 async 处理函数（共享同一份 `Storage`），仅注册不自动授权。',
      );
    } else {
      sb.writeln('- 主对话 AI 技能：关闭（最小权限：不要创建或注册 AI 技能）。');
    }
    if (preferScripting && enableInAppAi) {
      sb.writeln(
        '- 应用内嵌 AI：启用（`enableInAppAi: true`）。可在核心场景按需调用 `GrassBag.ai` 辅助解析或生成，并清晰展示加载与失败回退。',
      );
    } else {
      sb.writeln('- 应用内嵌 AI：关闭（最小权限：不要调用应用内嵌 AI 接口）。');
    }
    sb.writeln('- 最小权限守卫：不要引入未要求的网络请求、系统权限或真实个人数据；离线重开保留本地状态。');
    sb.writeln(
      '- 验收标准：${cleanAcceptance.isNotEmpty ? cleanAcceptance : "首屏清晰、空状态有引导、完成一次核心操作后退出重开数据仍完整。"}',
    );
    sb.writeln();

    if (!preferScripting) {
      sb.writeln('## 交付方式（$cleanKernel）');
      sb.writeln(
        '- 仅输出合法的 GbUiProtocol v$kGbUiProtocolVersion 声明式 JSON 配置，供我在工坊检查和导入。不要调用 TSX 构建工具。',
      );
      return sb.toString().trim();
    }

    if (supportsRpcTools) {
      sb.writeln('## 校验与热预览流程（$cleanKernel · 支持实时连接）');
      sb.writeln('- 先用三句话列出首屏布局、核心操作与本地数据结构，再生成完整多文件工程与可执行 `runTests()`。');
      sb.writeln(
        '- 先通过 `miniapp_list` 确认设备工具就绪，再用 `miniapp_build`（`previewOnly: true`）执行离线校验与热预览；修复所有自测问题后，经设备确认再提交保存（不要跳过校验或直接发布）。',
      );
    } else {
      sb.writeln('## 离线草案交付（$cleanKernel · 不支持实时连接）');
      sb.writeln(
        '- 当前运行内核（$cleanKernel）不支持实时工具连接，请不要调用设备写入工具；请直接输出完整、可离线校验的 `gb-miniapp-patch` JSON 草案（包含 `script.json`、`index.tsx` 与 `runTests()`），由我审阅后手动导入工坊。',
      );
    }
    return sb.toString().trim();
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppCreationBrief &&
          goal == other.goal &&
          formFactor == other.formFactor &&
          themePreset == other.themePreset &&
          accentColor == other.accentColor &&
          customStyleNote == other.customStyleNote &&
          exposeAiSkill == other.exposeAiSkill &&
          enableInAppAi == other.enableInAppAi &&
          acceptance == other.acceptance &&
          preferScripting == other.preferScripting;

  @override
  int get hashCode => Object.hash(
        goal,
        formFactor,
        themePreset,
        accentColor,
        customStyleNote,
        exposeAiSkill,
        enableInAppAi,
        acceptance,
        preferScripting,
      );
}

/// Native Mini-Apps & iOS Scripting Compatible App Center powered by GrassBag's UI Adapter Layer.
///
/// Supports:
/// - Full iOS Scripting TSX/TS/JSX/JS runtime + React Hooks + 60+ SwiftUI & GrassBag native components
/// - Real `.scripting` / `.zip` package import & export, `.tsx`/`.ts`/`.js` & `scripting://` URL import
/// - Declarative `GbUiProtocol v1/v2` JSON Mini-Apps
/// - Granular per-app permissions management + GrassBag AI/Workspace/Host/Phone superpowers
class MiniAppsCenterPage extends ConsumerStatefulWidget {
  const MiniAppsCenterPage({
    super.key,
    this.onOpenHostSettings,
    @visibleForTesting this.showBuiltInExamples = true,
  });

  final VoidCallback? onOpenHostSettings;

  /// Controls whether built-in showcase apps are included in the catalog grid.
  /// Defaults to `true` in production; tests may set `false` to exercise the
  /// frameless empty state deterministically.
  @visibleForTesting
  final bool showBuiltInExamples;

  @override
  ConsumerState<MiniAppsCenterPage> createState() => _MiniAppsCenterPageState();
}

class _MiniAppsCenterPageState extends ConsumerState<MiniAppsCenterPage> {
  final GbMiniAppRegistry _registry = GbMiniAppRegistry.instance;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';
  int _runtimeFilter = 0; // 0 = 全部, 1 = Scripting TSX, 2 = 声明式 JSON

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(_onSearchChanged);
    unawaited(_registry.ensureLoaded());
    unawaited(GbMiniAppSkillRegistry.instance.ensureLoaded());
    unawaited(GbMiniAppPermissionManager.instance.ensureLoaded());
  }

  void _onSearchChanged() {
    final next = _searchCtrl.text;
    if (next != _searchQuery && mounted) {
      setState(() => _searchQuery = next);
    }
  }

  void _clearSearch() {
    if (_searchCtrl.text.isEmpty && _searchQuery.isEmpty) return;
    _searchCtrl.clear();
    if (mounted) {
      setState(() => _searchQuery = '');
    }
  }

  @override
  void dispose() {
    _searchCtrl.removeListener(_onSearchChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _launchApp(GbMiniAppPackage pkg, {bool replaceCurrent = false}) {
    if (!mounted) return;
    final installed = _registry.findById(pkg.id);
    if (!identical(installed, pkg)) {
      ref.read(appProvider.notifier).showToast(
        installed == null ? '小程序已删除，无法打开' : '小程序已更新，请从工坊重新打开',
        tone: ToastTone.warn,
      );
      return;
    }
    if (pkg.isScripting && ScriptingPackageImporter.isExtensionOnly(pkg.entryFile)) {
      ref.read(appProvider.notifier).showToast('系统扩展仅支持查看和编辑源码', tone: ToastTone.info);
      unawaited(_openEditor(pkg, replaceCurrent: replaceCurrent));
      return;
    }
    unawaited(_registry.recordOpened(pkg.id));
    final route = GrassBagMiniAppRoute<void>(
      builder: (_) => GbMiniAppHostRunner(
        package: pkg,
        installedOnly: true,
        onReopenInstalled: (latest) => _launchApp(latest, replaceCurrent: true),
        onOpenHostSettings: widget.onOpenHostSettings,
        onEditSchema: () => _openEditor(pkg, replaceCurrent: false),
        onAiTune: (ctxPrompt) => _handOffMiniAppToMainChat(pkg, ctxPrompt),
      ),
    );
    final nav = Navigator.of(context);
    if (replaceCurrent) {
      unawaited(nav.pushReplacement(route));
    } else {
      unawaited(nav.push(route));
    }
  }

  Future<void> _handOffMiniAppToMainChat(GbMiniAppPackage pkg, String ctxPrompt) async {
    final hasError = ctxPrompt.contains('出现以下问题');
    final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
      userInstruction: hasError ? ctxPrompt : '',
      package: pkg,
      preferScripting: pkg.isScripting,
    );
    final ready = await ref.read(appProvider.notifier).handOffMiniAppToMainChat(
          prompt: prompt, package: pkg, autoSend: false);
    if (mounted && ready) {
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  Future<void> _openEditor(
    GbMiniAppPackage initialPkg, {
    bool replaceCurrent = false,
  }) async {
    final nav = Navigator.of(context);
    final route = GrassBagPageRoute<GbMiniAppPackage?>(
      builder: (_) => MiniAppEditorPage(
        initialPackage: initialPkg,
        onOpenHostSettings: widget.onOpenHostSettings,
      ),
    );
    final saved = replaceCurrent
        ? await nav.pushReplacement(route)
        : await nav.push(route);
    if (saved != null && mounted) {
      ref.read(appProvider.notifier).showToast('已保存小程序「${saved.name}」', tone: ToastTone.ok);
    }
  }

  Future<void> _importFromClipboard() async {
    final ctrl = ref.read(appProvider.notifier);
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) {
      ctrl.showToast('剪贴板为空，请先复制 .tsx 脚本、JSON 配置或 scripting:// 链接', tone: ToastTone.info);
      return;
    }
    if (!mounted) return;
    await reviewIncomingMiniApp(context, ref, clipboard: raw);
  }

  Future<void> _importFromFile() async {
    final ctrl = ref.read(appProvider.notifier);
    final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: '*/*');
    if (!mounted || picked == null) return;
    if (picked.error != null && picked.error!.isNotEmpty) {
      ctrl.showToast(picked.error!, tone: ToastTone.info);
      return;
    }
    if (picked.bytes.isEmpty) {
      ctrl.showToast('所选文件内容为空', tone: ToastTone.warn);
      return;
    }
    await reviewIncomingMiniApp(context, ref,
        incoming: IncomingScriptingPayload(
          kind: 'file',
          name: picked.name,
          bytes: picked.bytes,
        ));
  }

  Future<void> _showImportHubSheet() async {
    final urlCtrl = TextEditingController();
    var busy = false;
    String? inlineError;

    await showGrassBagSheet<void>(
      context,
      title: '导入小程序',
      subtitle: '支持 .scripting / .zip / .tsx、scripting:// 与 GitHub 链接',
      icon: CupertinoIcons.tray_arrow_down_fill,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            Future<void> runUrlImport() async {
              final raw = urlCtrl.text.trim();
              if (raw.isEmpty) {
                setSheetState(() => inlineError = '请先输入或粘贴 scripting://、https:// 或 GitHub 链接');
                return;
              }
              setSheetState(() {
                busy = true;
                inlineError = null;
              });
              Navigator.of(sheetCtx).pop();
              if (mounted) {
                await reviewIncomingMiniApp(context, ref,
                    incoming: IncomingScriptingPayload(kind: 'url', uri: raw));
              }
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagSheetSection(
                  dividerIndent: 52,
                  children: [
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.archivebox_fill,
                        color: t.primary,
                        size: 34,
                        iconSize: 17,
                        filled: true,
                      ),
                      title: const Text('选择本地 .scripting / .zip / .tsx 文件'),
                      subtitle: const Text('先检查入口、依赖和权限，经你确认才保存'),
                      showChevron: true,
                      onTap: busy
                          ? null
                          : () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(_importFromFile());
                            },
                    ),
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.doc_on_clipboard_fill,
                        color: t.ok,
                        size: 34,
                        iconSize: 17,
                        filled: true,
                      ),
                      title: const Text('从剪贴板导入'),
                      subtitle: const Text('自动识别 TSX 代码、JSON 配置、scripting:// 或直链'),
                      showChevron: true,
                      onTap: busy
                          ? null
                          : () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(_importFromClipboard());
                            },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                GrassBagSheetSection(
                  padding: const EdgeInsets.all(14),
                  children: [
                    Text(
                      '通过链接直接下载导入',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 8),
                    GrassBagTextField(
                      controller: urlCtrl,
                      placeholder: '粘贴 scripting://import_scripts?urls=[...] 或 .scripting / GitHub 链接',
                      maxLines: 2,
                      minLines: 1,
                      onSubmitted: (_) => unawaited(runUrlImport()),
                    ),
                    if (inlineError != null && inlineError!.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        inlineError!,
                        style: TextStyle(fontSize: 12, color: t.err, height: 1.35),
                      ),
                    ],
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        GrassBagSecondaryGlassButton(
                          label: '粘贴',
                          icon: CupertinoIcons.doc_on_clipboard,
                          height: 38,
                          tier: tier,
                          onTap: busy
                              ? null
                              : () async {
                                  final clip = await Clipboard.getData(Clipboard.kTextPlain);
                                  final text = clip?.text?.trim() ?? '';
                                  if (text.isNotEmpty) {
                                    urlCtrl.text = text;
                                    setSheetState(() => inlineError = null);
                                  }
                                },
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GrassBagPrimaryGlassButton(
                            label: busy ? '正在下载并校验…' : '检查链接',
                            icon: busy
                                ? CupertinoIcons.arrow_2_circlepath
                                : CupertinoIcons.cloud_download_fill,
                            height: 38,
                            tier: tier,
                            onTap: busy ? null : () => unawaited(runUrlImport()),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
    urlCtrl.dispose();
  }

  Future<void> _showDeveloperTools() async {
    final action = await showGrassBagSheet<String>(
      context,
      title: '开发工具',
      icon: CupertinoIcons.chevron_left_slash_chevron_right,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final count = GbMiniAppSkillRegistry.instance.enabledSkills.length;
        Widget tool(String id, IconData icon, Color tint, String title, String hint) =>
            GrassBagListTile(
              leading: GrassBagSquircleIcon(icon: icon, color: tint, size: 34, iconSize: 17, filled: true),
              title: Text(title),
              subtitle: Text(hint),
              showChevron: true,
              onTap: () => Navigator.of(sheetCtx).pop(id),
            );
        return GrassBagSheetSection(
          dividerIndent: 52,
          children: [
            tool('tsx', CupertinoIcons.chevron_left_slash_chevron_right, t.primary,
                '新建 Scripting TSX', '从空白项目开始编写脚本'),
            tool('json', CupertinoIcons.cube_box, t.dusk, '新建声明式 JSON', '通过配置定义界面和交互'),
            tool('skills', CupertinoIcons.bolt_fill, t.ok, 'AI 技能中心',
                count == 0 ? '管理小程序提供的技能' : '已启用 $count 项技能'),
            tool('guide', CupertinoIcons.book_fill, t.primary, '内置 AI Skill', '查看开发指南和调用示例'),
          ],
        );
      },
    );
    if (!mounted) return;
    switch (action) {
      case 'tsx':
        await _openEditor(createBlankScriptingTemplate());
      case 'json':
        await _openEditor(createBlankMiniAppTemplate());
      case 'skills':
        await _showAiSkillsCenterSheet();
      case 'guide':
        await _showBuiltInSkillSheet();
    }
  }

  Future<void> _showAiBuilderSheet() async {
    final appCtrl = ref.read(appProvider.notifier);
    final appState = ref.read(appProvider);
    final kernel = appState.kernel;
    final supportsRpcTools = kernel.capabilities.miniAppRpcTools;
    final kernelName = kernel.descriptor.effectiveShortName;
    final presets = appState.presets;
    final defaultPresetId = appState.activePresetId.isNotEmpty
        ? appState.activePresetId
        : (presets.isNotEmpty ? presets.first.id : 'standard');

    await showGrassBagSheet<void>(
      context,
      title: '用 AI 创建小程序',
      subtitle: supportsRpcTools
          ? '一句话描述想法，AI 自动设计、校验并热预览'
          : '当前内核不支持实时连接，将为你生成离线草案',
      icon: CupertinoIcons.sparkles,
      bodyBuilder: (sheetCtx) {
        return MiniAppAiBuilderSheetContent(
          presets: presets,
          initialPresetId: defaultPresetId,
          isTemporaryChat: appState.isTemporaryChat,
          supportsRpcTools: supportsRpcTools,
          kernelName: kernelName,
          glassTier: appState.glassTier,
          hasExistingDraft: () => appCtrl.getComposerDraftForActiveHost().trim().isNotEmpty,
          onCopyPrompt: (prompt) async {
            await Clipboard.setData(ClipboardData(text: prompt));
          },
          onSubmitBrief: (brief, prompt, presetId) async {
            var accepted = false;
            try {
              accepted = await appCtrl.handOffMiniAppToMainChat(
                prompt: prompt,
                presetId: presetId,
                autoSend: false,
              );
            } catch (_) {
              accepted = false;
            }
            if (accepted && sheetCtx.mounted && mounted) {
              Navigator.of(sheetCtx).pop();
              Navigator.of(context).popUntil((r) => r.isFirst);
            }
            return accepted;
          },
          onOpenManualEditor: (preferScripting) {
            final starter = preferScripting
                ? createBlankScriptingTemplate()
                : _createBlankDeclarativeTemplate();
            if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
            if (mounted) unawaited(_openEditor(starter));
          },
        );
      },
    );
  }

  GbMiniAppPackage _createBlankDeclarativeTemplate() {
    return GbMiniAppPackage(
      id: 'custom-json-${DateTime.now().millisecondsSinceEpoch}',
      name: '新建声明式小程序',
      subtitle: 'GbUiProtocol v$kGbUiProtocolVersion 声明式应用',
      icon: 'sparkles',
      accent: 'teal',
      version: '1.0.0',
      author: '我',
      builtIn: false,
      runtimeKind: GbMiniAppRuntimeKind.declarative,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{
        'home': GbMiniAppPageSpec(
          id: 'home',
          title: '新建声明式小程序',
          body: <String, dynamic>{
            'type': 'column',
            'children': [
              <String, dynamic>{'type': 'text', 'text': '欢迎使用 GrassBag Studio IDE'},
            ],
          },
        ),
      },
    );
  }

  Future<void> _showAiSkillsCenterSheet() async {
    final appCtrl = ref.read(appProvider.notifier);
    final appState = ref.read(appProvider);
    final tier = appState.glassTier;
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    if (!mounted) return;

    await showGrassBagSheet<void>(
      context,
      title: '小程序 AI 技能',
      subtitle: '允许主对话 AI 调用小程序能力',
      icon: CupertinoIcons.bolt_fill,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return ListenableBuilder(
          listenable: GbMiniAppSkillRegistry.instance,
          builder: (_, __) {
            final allSkills = GbMiniAppSkillRegistry.instance.allSkills;
            final audit = GbMiniAppSkillRegistry.instance.auditLog;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (allSkills.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: CupertinoIcons.bolt,
                          accent: t.primary,
                          size: 48,
                          borderRadius: 15,
                          iconSize: 21,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '暂无小程序技能',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '创建时开启「生成可供 AI 调用的技能」后再来启用',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text3),
                        ),
                      ],
                    ),
                  )
                else
                  GrassBagSheetSection(
                    dividerIndent: 14,
                    children: [
                      for (final s in allSkills)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(CupertinoIcons.bolt_circle_fill, size: 17, color: s.enabled ? t.primary : t.text3),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      '${s.appName} · ${s.name}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.text),
                                    ),
                                  ),
                                  GrassBagGlassSwitch(
                                    value: s.enabled,
                                    tier: tier,
                                    onChanged: (v) => unawaited(
                                      GbMiniAppSkillRegistry.instance.setSkillEnabled(s.appId, s.id, v),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                s.description,
                                style: TextStyle(fontSize: 12, color: t.text2, height: 1.38),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '${s.slashCommand} · ${s.mode == "foreground" ? "前台界面" : "后台无痕"}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'SF Mono',
                                        fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                                        fontSize: 10.5,
                                        color: t.text3,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  GrassBagFilterChip(
                                    label: '测试调用',
                                    icon: CupertinoIcons.play_fill,
                                    selected: s.enabled,
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                    fontSize: 11.5,
                                    onTap: () async {
                                      if (!s.enabled) return;
                                      final res = await GbMiniAppSkillRegistry.instance.invokeSkill(
                                        appId: s.appId,
                                        skillId: s.id,
                                        caller: 'skills_center',
                                        appState: appState,
                                        appController: appCtrl,
                                        contextGetter: () => mounted ? context : null,
                                      );
                                      appCtrl.showToast(
                                        res.ok ? res.summary : (res.error ?? '技能调用失败'),
                                        tone: res.ok ? ToastTone.ok : ToastTone.error,
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                if (audit.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text('最近 AI 调用记录', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: t.text3)),
                  const SizedBox(height: 6),
                  GrassBagSheetSection(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    children: [
                      for (final log in audit.take(4))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              Icon(
                                log.ok ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.xmark_circle_fill,
                                size: 13,
                                color: log.ok ? t.ok : t.err,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '${log.appName}·${log.skillName}: ${log.summary}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11.5, color: t.text2),
                                ),
                              ),
                              Text('${log.durationMs}ms', style: TextStyle(fontSize: 10.5, color: t.text3)),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagPrimaryGlassButton(
                        label: '同步全部技能到主对话',
                        icon: CupertinoIcons.arrow_2_circlepath,
                        height: 40,
                        tier: tier,
                        onTap: () async {
                          final status = await appCtrl.checkMiniAppTools();
                          final ok = status.canInvoke;
                          appCtrl.showToast(
                            ok
                                ? '已同步 ${GbMiniAppSkillRegistry.instance.enabledSkills.length} 项小程序技能到主对话（调用时需在设备确认）'
                                : status.invocationMessage,
                            tone: ok ? ToastTone.ok : ToastTone.info,
                          );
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
  }

  Future<void> _showBuiltInSkillSheet() async {
    final appCtrl = ref.read(appProvider.notifier);
    final tier = ref.read(appProvider).glassTier;
    await showGrassBagSheet<void>(
      context,
      title: GbMiniAppAiSkill.skillTitle,
      subtitle: '内置 Skill · ${GbMiniAppAiSkill.skillName} v${GbMiniAppAiSkill.skillVersion}',
      icon: CupertinoIcons.sparkles,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagSheetSection(
              padding: const EdgeInsets.all(14),
              children: [
                Text(
                  '内置 Scripting 与 GrassBag 扩展组件规范。同步到本机引擎后，可在主对话使用 /skill:${GbMiniAppAiSkill.skillName} 构建和修改小程序。',
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: t.text2),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '复制 SKILL.md',
                    icon: CupertinoIcons.doc_on_doc,
                    height: 40,
                    tier: tier,
                    onTap: () async {
                      await Clipboard.setData(
                        const ClipboardData(text: GbMiniAppAiSkill.skillMarkdown),
                      );
                      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                      appCtrl.showToast('已复制完整 SKILL.md', tone: ToastTone.ok);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: '一键同步到本机引擎',
                    icon: CupertinoIcons.arrow_down_doc_fill,
                    height: 40,
                    tier: tier,
                    onTap: () async {
                      final res = await GbMiniAppAiSkill.installToLocalKernel(
                        kernel: ref.read(appProvider).kernel,
                      );
                      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                      if (res.ok) {
                        appCtrl.showToast('已安装 Skill 到 ${res.path}', tone: ToastTone.ok);
                      } else {
                        appCtrl.showToast(res.error ?? '当前平台请直接复制 SKILL.md', tone: ToastTone.info);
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
  }

  bool _pinning = false;

  Future<void> _pinHome(GbMiniAppPackage pkg) async {
    if (_pinning || !mounted) return;
    final ctrl = ref.read(appProvider.notifier);
    final original = ref.read(appProvider);
    bool current() => mounted &&
        !ref.read(appProvider).isTemporaryChat &&
        ref.read(appProvider).activeHostId == original.activeHostId &&
        identical(_registry.findById(pkg.id), pkg);

    if (original.isTemporaryChat || !current() || !MiniAppHome.eligible(pkg)) return;
    _pinning = true;
    try {
      final agreed = await showGrassBagConfirmDialog(context,
        title: '添加「${pkg.name}」到桌面？',
        message: '将使用当前版本与本机数据独立运行，不连接对话或主机；修改项目后需重新添加。',
        confirmLabel: '继续添加',
        cancelLabel: '取消');
      if (!agreed || !mounted) return;
      final ticket = await MiniAppHome.ticket(pkg);
      if (!current()) {
        if (mounted) ctrl.showToast('项目或会话已变化，请重新核对', tone: ToastTone.warn);
        return;
      }
      final response = await GrassBagNativeBridge.instance.pinMiniAppHome(ticket, pkg.name);
      if (!current()) return;
      final message = switch (response) {
        'requested' => '已请求添加，请在系统桌面确认',
        'pinned' => '当前版本已有桌面快捷方式',
        'unsupported' => '当前桌面不支持添加快捷方式，可在工坊打开',
        _ => '暂时无法添加，请解锁设备后重试',
      };
      ctrl.showToast(message, tone: response == 'requested' || response == 'pinned'
          ? ToastTone.info : ToastTone.warn);
    } finally {
      _pinning = false;
    }
  }

  Future<void> _progressCard(GbMiniAppPackage pkg) async {
    if (_pinning || !mounted || !MiniAppProgressCard.supports(pkg)) return;
    final ctrl = ref.read(appProvider.notifier);
    final host = ref.read(appProvider).activeHostId;
    final native = GrassBagNativeBridge.instance;
    bool current() => mounted && !ref.read(appProvider).isTemporaryChat &&
        ref.read(appProvider).activeHostId == host &&
        identical(_registry.findById(pkg.id), pkg);
    Future<MiniAppProgress?> read() async => MiniAppProgressCard.parse(
        (await GrassBagStorage.instance.loadMiniAppKv(pkg.id))[MiniAppProgressCard.field]);
    if (!current()) return;
    _pinning = true;
    try {
      final key = await MiniAppHome.ticket(pkg);
      await GbMiniAppPermissionManager.instance.ensureLoaded();
      if (!current()) return;
      final active = await native.progressActive(key);
      if (!mounted || !current()) return;
      if (active) {
        final add = await showGrassBagSheet<bool>(context, title: '桌面进度卡',
          subtitle: pkg.name, icon: CupertinoIcons.chart_bar_fill,
          bodyBuilder: (ctx) => GrassBagSheetSection(children: [
            GrassBagListTile(
              title: const Text('再添加一张'),
              onTap: () => Navigator.of(ctx).pop(true),
            ),
            GrassBagListTile(
              title: const Text('停止桌面显示'),
              subtitle: const Text('清空此项目的所有进度卡，不删除小程序或本机记录'),
              onTap: () => Navigator.of(ctx).pop(false),
            ),
          ]));
        if (!current() || add == null) return;
        if (!add) {
          final ok = await native.retireMiniAppProgress(MiniAppHome.prefix(pkg.id));
          if (current()) {
            ctrl.showToast(ok ? '进度卡已停用，可在桌面移除空卡片' : '停用失败，请在桌面移除',
                tone: ok ? ToastTone.info : ToastTone.warn);
          }
          return;
        }
      }
      if (!MiniAppProgressCard.granted(pkg.id)) {
        ctrl.showToast('本机存储权限已关闭，无法显示进度', tone: ToastTone.warn);
        return;
      }
      final card = await read();
      if (!mounted || !current()) return;
      if (card == null) {
        ctrl.showToast('尚无可显示的进度，请先运行已保存的小程序并记录一次', tone: ToastTone.info);
        return;
      }
      final agreed = await showGrassBagConfirmDialog(context,
        title: '添加桌面进度卡？',
        message: '「${pkg.name}」  ${card.value} / ${card.goal}\n\n'
            '桌面可看到名称和进度。每次在小程序中保存进度后更新，不在后台运行。'
            '点卡片打开本机版本，修改项目后需重新添加。可从此菜单停止显示。',
        confirmLabel: '继续添加', cancelLabel: '取消');
      if (!agreed || !current()) return;
      final latest = await read();
      if (!current()) return;
      if (!MiniAppProgressCard.granted(pkg.id) || latest != card) {
        ctrl.showToast('权限或进度已变化，请重新核对', tone: ToastTone.warn);
        return;
      }
      final result = await native.pinMiniAppProgress(key, pkg.name, card.value, card.goal);
      if (!current()) return;
      ctrl.showToast(switch (result) {
        'requested' => '请在系统桌面确认添加进度卡',
        'unsupported' => '当前系统或桌面不支持添加进度卡',
        _ => '暂时无法添加进度卡，请稍后重试',
      }, tone: result == 'requested' ? ToastTone.info : ToastTone.warn);
    } finally {
      _pinning = false;
    }
  }

  Future<void> _showAppMenu(GbMiniAppPackage pkg) async {
    final appCtrl = ref.read(appProvider.notifier);
    final tier = ref.read(appProvider).glassTier;
    final perms = GbMiniAppPermissionManager.detectPermissions(pkg);

    await showGrassBagSheet<void>(
      context,
      title: pkg.name,
      subtitle:
          '${pkg.isScripting ? "Scripting TSX" : "声明式 JSON"} · ${pkg.builtIn ? "官方示例" : "自定义"} · v${pkg.version}',
      icon: GrassBagUiAdapter.resolveIcon(pkg.icon),
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return GrassBagSheetSection(
          dividerIndent: 52,
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.play_fill,
                color: t.primary,
                size: 32,
                iconSize: 15,
              ),
              title:
                  Text(ScriptingPackageImporter.isExtensionOnly(pkg.entryFile) ? '查看源码' : '立即运行'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _launchApp(pkg);
              },
            ),
            GrassBagListTile(
              key: ValueKey('miniapp-toggle-pin-${pkg.id}'),
              leading: GrassBagSquircleIcon(
                icon: _registry.isPinned(pkg.id)
                    ? CupertinoIcons.pin_slash_fill
                    : CupertinoIcons.pin_fill,
                color: _registry.isPinned(pkg.id) ? t.warn : t.primary,
                size: 32,
                iconSize: 15,
              ),
              title: Text(_registry.isPinned(pkg.id) ? '取消置顶' : '置顶到常用'),
              subtitle: Text(
                _registry.isPinned(pkg.id)
                    ? '从小程序中心顶部「常用 / 最近」快启栏移出'
                    : '固定到小程序中心顶部快启栏，与桌面快捷方式相互独立',
              ),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                final nowPinned = await _registry.togglePin(pkg.id);
                if (mounted) {
                  appCtrl.showToast(
                    nowPinned ? '已置顶「${pkg.name}」到常用' : '已取消置顶「${pkg.name}」',
                    tone: ToastTone.ok,
                  );
                }
              },
            ),
            if (GrassBagNativeBridge.instance.isAndroidNative &&
                !ref.read(appProvider).isTemporaryChat && MiniAppHome.eligible(pkg))
              GrassBagListTile(
                key: const ValueKey('miniapp-pin-home'),
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.plus_app,
                  color: t.primary,
                  size: 32, iconSize: 15,
                ),
                title: const Text('添加到桌面'),
                subtitle: const Text('直接打开本机版，保留这份小程序的数据'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  unawaited(_pinHome(pkg));
                },
              ),
            if (GrassBagNativeBridge.instance.isAndroidNative &&
                !ref.read(appProvider).isTemporaryChat && MiniAppProgressCard.supports(pkg))
              GrassBagListTile(
                key: const ValueKey('miniapp-pin-progress'),
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.chart_bar_fill, color: t.primary, size: 32, iconSize: 15,
                ),
                title: const Text('桌面进度卡'),
                subtitle: const Text('添加或管理桌面上的进度小组件'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  unawaited(_progressCard(pkg));
                },
              ),
            if (!pkg.builtIn && ScriptingRunLink.canPreview(pkg) && !ref.read(appProvider).isTemporaryChat)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.link,
                  color: t.primary,
                  size: 32,
                  iconSize: 15,
                ),
                title: const Text('复制试用链接'),
                subtitle: const Text('只含项目名称，对方需先安装同名小程序'),
                onTap: () async {
                  if (ref.read(appProvider).isTemporaryChat) return;
                  if (_registry.allApps.where((p) => p.name == pkg.name).length != 1 ||
                      !identical(_registry.findById(pkg.id), pkg)) {
                    appCtrl.showToast('项目已更改或有重名，请先在工坊核对名称', tone: ToastTone.warn);
                    return;
                  }
                  Navigator.of(sheetCtx).pop();
                  try {
                    await Clipboard.setData(ClipboardData(text: ScriptingRunLink.forName(pkg.name)));
                    if (mounted) appCtrl.showToast('已复制试用链接，不含源码或数据', tone: ToastTone.ok);
                  } catch (_) {
                    if (mounted) appCtrl.showToast('无法访问剪贴板，请稍后重试', tone: ToastTone.error);
                  }
                },
              ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.lock_shield_fill,
                color: t.warn,
                size: 32,
                iconSize: 15,
              ),
              title: const Text('权限与能力管理'),
              subtitle: Text(
                perms.isEmpty
                    ? '未声明特殊权限，可按需开启 GrassBag 全权限'
                    : '检测到 ${perms.length} 项权限：${perms.take(3).map((e) => e.label).join("、")}${perms.length > 3 ? "…" : ""}',
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                unawaited(showMiniAppPermissionsSheet(context, pkg, tier: tier));
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.sparkles,
                color: t.primary,
                size: 32,
                iconSize: 15,
              ),
              title: const Text('交给主对话 AI 修改'),
              subtitle: const Text('携带当前小程序上下文返回主对话，用任意预设继续迭代'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handOffMiniAppToMainChat(pkg, '');
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.pencil,
                color: t.dusk,
                size: 32,
                iconSize: 15,
              ),
              title: Text(pkg.builtIn ? '在源码工坊中编辑（存为自定义）' : '在源码工坊中编辑源码'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                unawaited(_openEditor(pkg));
              },
            ),
            if (_registry.previousVersion(pkg.id) != null)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.arrow_counterclockwise,
                    color: t.primary,
                    size: 32,
                    iconSize: 15),
                title: const Text('还原上个版本'),
                subtitle: const Text('仅限本次打开应用期间，不更改已有数据'),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final ok = await showGrassBagConfirmDialog(context,
                      title: '还原「${pkg.name}」？',
                      message: '将恢复上一次保存的项目文件。不会回滚数据或权限。',
                      confirmLabel: '还原版本');
                  if (!ok || !mounted) return;
                  try {
                    final restored =
                        await _registry.restorePrevious(pkg.id, revision: pkg.updatedAtMs);
                    if (mounted) {
                      appCtrl.showToast(restored ? '已恢复上个版本' : '项目已变化，请重新查看',
                          tone: restored ? ToastTone.ok : ToastTone.warn);
                    }
                  } catch (_) {
                    if (mounted) appCtrl.showToast('还原失败，原项目已保留', tone: ToastTone.error);
                  }
                },
              ),
            if (pkg.isScripting)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.archivebox_fill,
                  color: t.ok,
                  size: 32,
                  iconSize: 15,
                ),
                title: const Text('导出 .scripting 安装包'),
                subtitle: const Text('兼容 iOS Scripting 标准的 ZIP 包（含 script.json）'),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final Uint8List bytes;
                  try {
                    bytes = ScriptingPackageImporter.exportAsScriptingZipBytes(pkg);
                  } catch (_) {
                    appCtrl.showToast('打包失败，请检查文件路径和大小', tone: ToastTone.error);
                    return;
                  }
                  final shared = await GrassBagNativeBridge.instance.shareFileBytes(
                    bytes: bytes,
                    filename: '${pkg.id}.scripting',
                    mimeType: 'application/zip',
                  );
                  if (!shared) {
                    appCtrl.showToast('没有分享文件。可从项目菜单复制完整项目 JSON。', tone: ToastTone.info);
                  } else {
                    appCtrl.showToast('已导出 ${pkg.id}.scripting', tone: ToastTone.ok);
                  }
                },
              ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.doc_on_doc,
                color: t.ok,
                size: 32,
                iconSize: 15,
              ),
              title: Text(pkg.isScripting ? '复制完整项目 JSON' : '复制小程序 JSON'),
              subtitle: const Text('便于分享、版本管理或交给 AI 二次迭代'),
              onTap: () async {
                final text = pkg.toPrettyJson();
                await Clipboard.setData(ClipboardData(text: text));
                if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                appCtrl.showToast('已复制「${pkg.name}」的源码', tone: ToastTone.ok);
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.plus_square_on_square,
                color: t.primary,
                size: 32,
                iconSize: 15,
              ),
              title: const Text('创建副本并定制'),
              onTap: () async {
                if (ModalRoute.of(sheetCtx)?.isCurrent != true) return;
                Navigator.of(sheetCtx).pop();
                try {
                  final copy = await _registry.duplicateApp(pkg);
                  if (mounted) appCtrl.showToast('已创建副本「${copy.name}」', tone: ToastTone.ok);
                } catch (_) {
                  if (mounted) appCtrl.showToast('副本未保存，请检查本机存储后重试', tone: ToastTone.error);
                }
              },
            ),
            if (!pkg.builtIn)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.trash,
                  color: t.err,
                  size: 32,
                  iconSize: 15,
                ),
                title: Text('删除小程序', style: TextStyle(color: t.err, fontWeight: FontWeight.w600)),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final ok = await showGrassBagConfirmDialog(
                    context,
                    title: '删除「${pkg.name}」？',
                    message: '删除后该自定义小程序及其本地存储数据与权限记录将被清除。',
                    confirmLabel: '删除',
                    isDestructive: true,
                  );
                  if (ok) {
                    await _registry.deleteCustomApp(pkg.id);
                    appCtrl.showToast('已删除小程序「${pkg.name}」', tone: ToastTone.info);
                  }
                },
              ),
          ],
        );
      },
    );
  }

  Color _accentColorFor(String accentName, GrassBagTokens t) {
    return switch (accentName.toLowerCase()) {
      'indigo' || 'purple' => t.dusk,
      'emerald' || 'green' || 'ok' => t.ok,
      'amber' || 'orange' || 'warn' => t.warn,
      'rose' || 'red' || 'coral' => t.err,
      _ => t.primary,
    };
  }

  List<GbMiniAppPackage> _applyFilter(List<GbMiniAppPackage> list) {
    final runtimeFiltered = switch (_runtimeFilter) {
      1 => list.where((a) => a.isScripting),
      2 => list.where((a) => !a.isScripting),
      _ => list,
    };
    final query = _searchQuery.trim();
    if (query.isEmpty) {
      return runtimeFiltered.toList(growable: false);
    }
    return runtimeFiltered
        .where((a) => GbMiniAppRegistry.matchesSearchQuery(a, query))
        .toList(growable: false);
  }

  Widget _studioActions(BuildContext context, GrassBagGlassTier tier) {
    final scale = MediaQuery.textScalerOf(context).scale(14);
    final height = scale > 20 ? scale + 28 : 48.0;
    final create = GrassBagPrimaryGlassButton(
      label: 'AI 创建',
      icon: CupertinoIcons.sparkles,
      height: height,
      tier: tier,
      onTap: _showAiBuilderSheet,
    );
    final importButton = GrassBagSecondaryGlassButton(
      label: '导入',
      icon: CupertinoIcons.tray_arrow_down_fill,
      height: height,
      tier: tier,
      insideGlass: true,
      onTap: _showImportHubSheet,
    );
    return LayoutBuilder(builder: (_, bounds) {
      if (bounds.maxWidth < 10 * scale + 110) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          create,
          const SizedBox(height: 8),
          importButton,
        ]);
      }
      return Row(children: [
        Expanded(child: create),
        const SizedBox(width: 10),
        Expanded(child: importButton),
      ]);
    });
  }

  @override
  Widget build(BuildContext context) {
    final glass = _resolveMiniAppsGlassState(
      context,
      requestedTier: ref.watch(appProvider.select((s) => s.glassTier)),
    );
    final tier = glass.tier;
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = metrics.size.width >= 760.0;

    return ListenableBuilder(
      listenable: _registry,
      builder: (ctx, _) {
        final hasSearchQuery = _searchQuery.trim().isNotEmpty;
        final customApps = _registry.sortByPinAndRecent(_applyFilter(_registry.customApps));
        final builtInApps = widget.showBuiltInExamples
            ? _applyFilter(_registry.builtInApps)
            : const <GbMiniAppPackage>[];
        final flagshipApps = builtInApps
            .where((a) => isFlagshipMiniAppId(a.id))
            .toList(growable: false);
        final otherBuiltInApps = _registry.sortByPinAndRecent(
          builtInApps.where((a) => !isFlagshipMiniAppId(a.id)),
        );
        final quickLaunchCandidates = <GbMiniAppPackage>[
          ..._registry.customApps,
          if (widget.showBuiltInExamples) ..._registry.builtInApps,
        ];
        final quickLaunchApps = _registry.quickLaunchApps(quickLaunchCandidates);
        final totalCount = _registry.customApps.length +
            (widget.showBuiltInExamples ? _registry.builtInApps.length : 0);
        final isEmptyCatalog = customApps.isEmpty && builtInApps.isEmpty;

        Widget buildAppGrid(List<GbMiniAppPackage> apps) {
          return LayoutBuilder(
            builder: (_, box) {
              final availW = box.maxWidth.isFinite ? box.maxWidth : 360.0;
              final cols = availW >= 680 ? 3 : (availW >= 420 ? 2 : 1);
              final rows = <Widget>[];
              for (var i = 0; i < apps.length; i += cols) {
                if (i > 0) rows.add(const SizedBox(height: 10));
                rows.add(
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (var c = 0; c < cols; c++) ...[
                        if (c > 0) const SizedBox(width: 10),
                        Expanded(
                          child: (i + c < apps.length)
                              ? _MiniAppCard(
                                  package: apps[i + c],
                                  color: _accentColorFor(apps[i + c].accent, t),
                                  isPinned: _registry.isPinned(apps[i + c].id),
                                  onLaunch: () => _launchApp(apps[i + c]),
                                  onMore: () => _showAppMenu(apps[i + c]),
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  ),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: rows,
              );
            },
          );
        }

        Widget buildFlagshipRow(List<GbMiniAppPackage> apps) {
          final textScale = MediaQuery.textScalerOf(ctx).scale(14);
          if (textScale > 18 || apps.length != 3) {
            return buildAppGrid(apps);
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < apps.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                Expanded(
                  child: _MiniAppCard(
                    package: apps[i],
                    color: _accentColorFor(apps[i].accent, t),
                    compactFlagship: true,
                    isPinned: _registry.isPinned(apps[i].id),
                    onLaunch: () => _launchApp(apps[i]),
                    onMore: () => _showAppMenu(apps[i]),
                  ),
                ),
              ],
            ],
          );
        }

        return GrassBagGlassTierScope(
          tier: tier,
          child: GrassBagGlassPage(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: GrassBagScrollProgressHost(
              builder: (scrollCtx, scrollProgress) => Stack(
                children: [
                  Positioned.fill(
                    child: SingleChildScrollView(
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      padding: EdgeInsets.fromLTRB(16, topPad + 78, 16, 44 + botPad),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: isWide ? 840.0 : double.infinity,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _MiniAppsSearchBar(
                                controller: _searchCtrl,
                                hasQuery: _searchQuery.isNotEmpty,
                                onClear: _clearSearch,
                              ),
                              if (!hasSearchQuery && quickLaunchApps.isNotEmpty) ...[
                                const SizedBox(height: 12),
                                _MiniAppsQuickLaunchBar(
                                  apps: quickLaunchApps,
                                  isPinned: _registry.isPinned,
                                  accentFor: (accent) => _accentColorFor(accent, t),
                                  onLaunch: _launchApp,
                                  onMore: _showAppMenu,
                                ),
                              ],
                              if (!hasSearchQuery) ...[
                                const SizedBox(height: 12),
                                GrassBagNeutralGlassCard(
                                  borderRadius: 22,
                                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 2),
                                  borderColor:
                                      glass.useAccessibleSolid ? t.sepStrong : null,
                                  borderWidth:
                                      glass.useAccessibleSolid ? 1.0 : null,
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      _studioActions(context, tier),
                                      const SizedBox(height: 10),
                                      Divider(
                                        height: 1,
                                        thickness: glass.highContrast ? 1.0 : 0.5,
                                        color: _neutralDividerColor(
                                          t,
                                          useAccessibleSolid:
                                              glass.useAccessibleSolid,
                                          lightAlpha: 0.07,
                                          darkAlpha: 0.08,
                                        ),
                                      ),
                                      TextButton(
                                        key: const ValueKey('studio-developer-tools'),
                                        onPressed: _showDeveloperTools,
                                        style: TextButton.styleFrom(
                                          foregroundColor: t.text2,
                                          minimumSize: const Size(48, 48),
                                          padding: const EdgeInsets.symmetric(horizontal: 4),
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              CupertinoIcons.chevron_left_slash_chevron_right,
                                              size: 16,
                                              color: t.text2,
                                            ),
                                            const SizedBox(width: 9),
                                            Text(
                                              '开发工具',
                                              style: TextStyle(
                                                fontSize: 14,
                                                fontWeight: FontWeight.w500,
                                                letterSpacing: -0.15,
                                                color: t.text,
                                              ),
                                            ),
                                            if (MediaQuery.textScalerOf(ctx).scale(14) < 17)
                                              Expanded(
                                                child: Text(
                                                  'TSX、JSON 和技能',
                                                  maxLines: 1,
                                                  textAlign: TextAlign.end,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: t.text3,
                                                    fontWeight: FontWeight.w400,
                                                    fontSize: 12.5,
                                                  ),
                                                ),
                                              )
                                            else
                                              const Spacer(),
                                            const SizedBox(width: 6),
                                            Icon(CupertinoIcons.chevron_right, size: 13, color: t.text3),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],

                              const SizedBox(height: 14),
                              GrassBagSegmentedControl(
                                labels: const ['全部应用', 'Scripting TSX', '声明式 JSON'],
                                selectedIndex: _runtimeFilter,
                                tier: tier,
                                onSelected: (i) => setState(() => _runtimeFilter = i),
                              ),

                              if (isEmptyCatalog && hasSearchQuery) ...[
                                const SizedBox(height: 28),
                                GrassBagFramelessEmptyState(
                                  key: const ValueKey('miniapps-search-empty-state'),
                                  icon: CupertinoIcons.search,
                                  title: '未找到匹配的小程序',
                                  subtitle:
                                      '没有找到与「${_searchQuery.trim()}」匹配的名称、简介、ID、作者或标签',
                                  actionLabel: '清空搜索',
                                  actionIcon: CupertinoIcons.xmark_circle,
                                  onAction: _clearSearch,
                                  tier: tier,
                                ),
                              ] else if (isEmptyCatalog) ...[
                                const SizedBox(height: 28),
                                Stack(
                                  alignment: Alignment.topCenter,
                                  children: [
                                    GrassBagFramelessEmptyState(
                                      icon: CupertinoIcons.cube_box,
                                      title: _runtimeFilter == 0 ? '暂无小程序' : '当前分类暂无应用',
                                      subtitle: '用 AI 描述想法，或导入 .scripting 安装包',
                                      actionLabel: 'AI 创建',
                                      actionIcon: CupertinoIcons.sparkles,
                                      onAction: _showAiBuilderSheet,
                                      secondaryActionLabel: '导入安装包',
                                      secondaryActionIcon: CupertinoIcons.tray_arrow_down,
                                      onSecondaryAction: _showImportHubSheet,
                                      tier: tier,
                                    ),
                                    const Positioned(
                                      top: 32,
                                      child: IgnorePointer(
                                        child: SizedBox(
                                          key: ValueKey('miniapps-empty-hero-badge'),
                                          width: 70,
                                          height: 70,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],

                              if (customApps.isNotEmpty) ...[
                                const SizedBox(height: 18),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                  child: Text(
                                    '我的小程序（${customApps.length}）',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: -0.1,
                                      color: t.text3,
                                    ),
                                  ),
                                ),
                                buildAppGrid(customApps),
                              ],

                              if (flagshipApps.isNotEmpty) ...[
                                const SizedBox(height: 18),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                  child: Row(
                                    children: [
                                      Text(
                                        '官方标杆样板',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          letterSpacing: -0.1,
                                          color: t.text3,
                                        ),
                                      ),
                                      if (MediaQuery.textScalerOf(ctx).scale(14) < 17) ...[
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            '液态玻璃 · 杂志暖纸 · 极简平面',
                                            maxLines: 1,
                                            textAlign: TextAlign.end,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w400,
                                              color: t.text3,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                buildFlagshipRow(flagshipApps),
                              ],

                              if (otherBuiltInApps.isNotEmpty) ...[
                                const SizedBox(height: 18),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                  child: Text(
                                    '示例小程序',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: -0.1,
                                      color: t.text3,
                                    ),
                                  ),
                                ),
                                buildAppGrid(otherBuiltInApps),
                              ],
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
                      title: '小程序工坊',
                      subtitle: '$totalCount 个应用 · 支持 .scripting',
                      tier: tier,
                      scrollProgressListenable: scrollProgress,
                      onBack: () => Navigator.of(ctx).pop(),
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

typedef _MiniAppsGlassState = ({
  GrassBagGlassTier tier,
  bool isSolid,
  bool highContrast,
  bool reduceTransparency,
  bool useAccessibleSolid,
});

_MiniAppsGlassState _resolveMiniAppsGlassState(
  BuildContext context, {
  GrassBagGlassTier? requestedTier,
}) {
  final ambientTier = resolveAmbientGlassTier(context);
  final effectiveTier = requestedTier == null
      ? ambientTier
      : resolveEffectiveGlassTier(context, requestedTier);
  final tier =
      effectiveTier.index > ambientTier.index ? effectiveTier : ambientTier;
  final highContrast = MediaQuery.highContrastOf(context);
  final reduceTransparency =
      GlassAccessibilityData.of(context).reduceTransparency;
  final isSolid =
      tier == GrassBagGlassTier.solid || highContrast || reduceTransparency;
  return (
    tier: tier,
    isSolid: isSolid,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    useAccessibleSolid: highContrast || reduceTransparency,
  );
}

Color _neutralDividerColor(
  GrassBagTokens t, {
  required bool useAccessibleSolid,
  required double lightAlpha,
  required double darkAlpha,
}) {
  if (useAccessibleSolid) return t.sepStrong;
  return t.isDark
      ? Colors.white.withValues(alpha: darkAlpha)
      : Colors.black.withValues(alpha: lightAlpha);
}

Color _neutralPillFill(
  GrassBagTokens t, {
  required GrassBagGlassTier tier,
  required bool isSolid,
  required bool useAccessibleSolid,
  double lightLiquidAlpha = 0.055,
  double lightClassicAlpha = 0.065,
  double lightSolidAlpha = 0.075,
  double darkLiquidAlpha = 0.075,
  double darkClassicAlpha = 0.09,
  double darkSolidAlpha = 0.11,
}) {
  if (useAccessibleSolid) {
    final overlay = t.isDark
        ? Colors.white.withValues(alpha: darkSolidAlpha)
        : Colors.black.withValues(alpha: lightSolidAlpha);
    return Color.alphaBlend(overlay, t.cardSolid);
  }
  if (t.isDark) {
    final alpha = isSolid
        ? darkSolidAlpha
        : (tier == GrassBagGlassTier.liquid ? darkLiquidAlpha : darkClassicAlpha);
    return Colors.white.withValues(alpha: alpha);
  }
  final alpha = isSolid
      ? lightSolidAlpha
      : (tier == GrassBagGlassTier.liquid ? lightLiquidAlpha : lightClassicAlpha);
  return Colors.black.withValues(alpha: alpha);
}

Color _tintedPillFill(
  GrassBagTokens t,
  Color accent, {
  required GrassBagGlassTier tier,
  required bool isSolid,
  required bool useAccessibleSolid,
  double darkLiquidAlpha = 0.16,
  double darkClassicAlpha = 0.19,
  double darkSolidAlpha = 0.22,
  double lightLiquidAlpha = 0.10,
  double lightClassicAlpha = 0.12,
  double lightSolidAlpha = 0.15,
}) {
  final alpha = t.isDark
      ? (isSolid
          ? darkSolidAlpha
          : (tier == GrassBagGlassTier.liquid ? darkLiquidAlpha : darkClassicAlpha))
      : (isSolid
          ? lightSolidAlpha
          : (tier == GrassBagGlassTier.liquid ? lightLiquidAlpha : lightClassicAlpha));
  if (useAccessibleSolid) {
    return Color.alphaBlend(accent.withValues(alpha: alpha), t.cardSolid);
  }
  return accent.withValues(alpha: alpha);
}

class _MiniAppsSearchBar extends StatelessWidget {
  const _MiniAppsSearchBar({
    required this.controller,
    required this.hasQuery,
    required this.onClear,
  });

  final TextEditingController controller;
  final bool hasQuery;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    return GrassBagNeutralGlassCard(
      key: const ValueKey('miniapps-search-bar'),
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      borderColor: glass.useAccessibleSolid ? t.sepStrong : null,
      borderWidth: glass.useAccessibleSolid ? 1.0 : null,
      child: Row(
        children: [
          Icon(
            CupertinoIcons.search,
            size: 16,
            color: t.text3,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              key: const ValueKey('miniapps-search-field'),
              controller: controller,
              textInputAction: TextInputAction.search,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w400,
                letterSpacing: -0.1,
                color: t.text,
              ),
              cursorColor: t.primary,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
                hintText: '搜索小程序名称、简介、ID、作者或标签',
                hintStyle: TextStyle(
                  fontSize: 13.5,
                  color: t.text3,
                ),
              ),
            ),
          ),
          if (hasQuery)
            Semantics(
              button: true,
              label: '清空搜索',
              child: GestureDetector(
                key: const ValueKey('miniapps-search-clear'),
                behavior: HitTestBehavior.opaque,
                onTap: onClear,
                child: SizedBox(
                  width: 30,
                  height: 30,
                  child: Center(
                    child: Icon(
                      CupertinoIcons.xmark_circle_fill,
                      size: 16,
                      color: t.text3,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MiniAppsQuickLaunchBar extends StatelessWidget {
  const _MiniAppsQuickLaunchBar({
    required this.apps,
    required this.isPinned,
    required this.accentFor,
    required this.onLaunch,
    required this.onMore,
  });

  final List<GbMiniAppPackage> apps;
  final bool Function(String appId) isPinned;
  final Color Function(String accentName) accentFor;
  final void Function(GbMiniAppPackage pkg) onLaunch;
  final void Function(GbMiniAppPackage pkg) onMore;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    final pinnedCount = apps.where((a) => isPinned(a.id)).length;
    final recentCount = apps.length - pinnedCount;
    final metaLabel = pinnedCount > 0 && recentCount > 0
        ? '$pinnedCount 置顶 · $recentCount 最近'
        : (pinnedCount > 0 ? '$pinnedCount 个已置顶' : '最近使用');

    return Column(
      key: const ValueKey('miniapps-quick-launch-bar'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 6, 7),
          child: Row(
            children: [
              Icon(
                pinnedCount > 0 ? CupertinoIcons.pin_fill : CupertinoIcons.clock_fill,
                size: 12,
                color: pinnedCount > 0 ? t.primary : t.text3,
              ),
              const SizedBox(width: 5),
              Text(
                '常用 / 最近',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.1,
                  color: t.text3,
                ),
              ),
              const Spacer(),
              Text(
                metaLabel,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: t.text3,
                ),
              ),
            ],
          ),
        ),
        GrassBagEdgeFadeMask(
          fadeEnd: true,
          fadeWidth: 22,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.only(right: 12),
            child: Row(
              children: [
                for (var i = 0; i < apps.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  _QuickLaunchPill(
                    package: apps[i],
                    accent: accentFor(apps[i].accent),
                    pinned: isPinned(apps[i].id),
                    glass: glass,
                    onTap: () => onLaunch(apps[i]),
                    onLongPress: () => onMore(apps[i]),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _QuickLaunchPill extends StatelessWidget {
  const _QuickLaunchPill({
    required this.package,
    required this.accent,
    required this.pinned,
    required this.glass,
    required this.onTap,
    required this.onLongPress,
  });

  final GbMiniAppPackage package;
  final Color accent;
  final bool pinned;
  final _MiniAppsGlassState glass;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GestureDetector(
      onLongPress: onLongPress,
      child: GrassBagSpringTap(
        key: ValueKey('miniapp-quick-launch-${package.id}'),
        pressedScale: 0.96,
        haptic: true,
        borderRadius: 15,
        onTap: onTap,
        child: GrassBagNeutralGlassCard(
          borderRadius: 15,
          padding: const EdgeInsets.fromLTRB(7, 6, 11, 6),
          borderColor: glass.useAccessibleSolid
              ? (pinned && glass.highContrast ? accent : t.sepStrong)
              : null,
          borderWidth: glass.useAccessibleSolid ? 1.0 : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagFrostedIconBadge(
                icon: GrassBagUiAdapter.resolveIcon(package.icon),
                accent: accent,
                size: 26,
                borderRadius: 8,
                iconSize: 13.5,
              ),
              const SizedBox(width: 7),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 118),
                child: Text(
                  package.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.15,
                    color: t.text,
                  ),
                ),
              ),
              if (pinned) ...[
                const SizedBox(width: 5),
                Icon(
                  CupertinoIcons.pin_fill,
                  size: 10.5,
                  color: accent,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniAppCard extends StatelessWidget {
  const _MiniAppCard({
    required this.package,
    required this.color,
    required this.onLaunch,
    required this.onMore,
    this.compactFlagship = false,
    this.isPinned = false,
  });

  final GbMiniAppPackage package;
  final Color color;
  final VoidCallback onLaunch;
  final VoidCallback onMore;
  final bool compactFlagship;
  final bool isPinned;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    final permCount = GbMiniAppPermissionManager.detectPermissions(package).length;
    final flagshipMeta = flagshipMiniAppMetaForId(package.id);
    final tagColor = flagshipMeta != null
        ? color
        : (package.isScripting
            ? t.dusk
            : (package.builtIn ? t.text2 : t.primary));

    if (compactFlagship && flagshipMeta != null) {
      return GrassBagSpringTap(
        key: ValueKey('miniapp-card-${package.id}'),
        pressedScale: 0.97,
        haptic: true,
        onTap: onLaunch,
        child: GrassBagNeutralGlassCard(
          borderRadius: 18,
          padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
          borderColor: glass.useAccessibleSolid ? t.sepStrong : null,
          borderWidth: glass.useAccessibleSolid ? 1.0 : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: GrassBagUiAdapter.resolveIcon(package.icon),
                    accent: color,
                    size: 34,
                    borderRadius: 10.5,
                    iconSize: 16.5,
                  ),
                  const Spacer(),
                  if (isPinned)
                    Padding(
                      padding: const EdgeInsets.only(right: 2),
                      child: Icon(
                        CupertinoIcons.pin_fill,
                        key: ValueKey('miniapp-card-pinned-${package.id}'),
                        size: 11,
                        color: color,
                      ),
                    ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onMore,
                    child: Semantics(
                      button: true,
                      label: '${package.name}的更多操作',
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: Center(
                          child: Icon(
                            CupertinoIcons.ellipsis,
                            size: 15,
                            color: t.text3,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                package.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.25,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 5),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                decoration: ShapeDecoration(
                  color: _tintedPillFill(
                    t,
                    color,
                    tier: glass.tier,
                    isSolid: glass.isSolid,
                    useAccessibleSolid: glass.useAccessibleSolid,
                  ),
                  shape: StadiumBorder(
                    side: glass.useAccessibleSolid
                        ? BorderSide(
                            color: glass.highContrast ? color : t.sepStrong,
                            width: 0.9,
                          )
                        : BorderSide.none,
                  ),
                ),
                child: Text(
                  flagshipMeta.presetLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return GrassBagSpringTap(
      key: ValueKey('miniapp-card-${package.id}'),
      pressedScale: 0.975,
      haptic: true,
      onTap: onLaunch,
      child: GrassBagNeutralGlassCard(
        borderRadius: 20,
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 14),
        borderColor: glass.useAccessibleSolid ? t.sepStrong : null,
        borderWidth: glass.useAccessibleSolid ? 1.0 : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                GrassBagFrostedIconBadge(
                  icon: GrassBagUiAdapter.resolveIcon(package.icon),
                  accent: color,
                  size: 38,
                  borderRadius: 11.5,
                  iconSize: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 5,
                    runSpacing: 4,
                    children: [
                      if (isPinned)
                        Container(
                          key: ValueKey('miniapp-card-pinned-${package.id}'),
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          decoration: ShapeDecoration(
                            color: _tintedPillFill(
                              t,
                              color,
                              tier: glass.tier,
                              isSolid: glass.isSolid,
                              useAccessibleSolid: glass.useAccessibleSolid,
                            ),
                            shape: StadiumBorder(
                              side: glass.useAccessibleSolid
                                  ? BorderSide(
                                      color: glass.highContrast ? color : t.sepStrong,
                                      width: 0.9,
                                    )
                                  : BorderSide.none,
                            ),
                          ),
                          child: Icon(
                            CupertinoIcons.pin_fill,
                            size: 10,
                            color: color,
                          ),
                        ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: ShapeDecoration(
                          color: flagshipMeta != null
                              ? _tintedPillFill(
                                  t,
                                  color,
                                  tier: glass.tier,
                                  isSolid: glass.isSolid,
                                  useAccessibleSolid: glass.useAccessibleSolid,
                                )
                              : (package.isScripting
                                  ? _tintedPillFill(
                                      t,
                                      t.dusk,
                                      tier: glass.tier,
                                      isSolid: glass.isSolid,
                                      useAccessibleSolid:
                                          glass.useAccessibleSolid,
                                    )
                                  : (package.builtIn
                                      ? _neutralPillFill(
                                          t,
                                          tier: glass.tier,
                                          isSolid: glass.isSolid,
                                          useAccessibleSolid:
                                              glass.useAccessibleSolid,
                                          lightLiquidAlpha: 0.055,
                                          lightClassicAlpha: 0.065,
                                          lightSolidAlpha: 0.075,
                                          darkLiquidAlpha: 0.075,
                                          darkClassicAlpha: 0.09,
                                          darkSolidAlpha: 0.11,
                                        )
                                      : _tintedPillFill(
                                          t,
                                          t.primary,
                                          tier: glass.tier,
                                          isSolid: glass.isSolid,
                                          useAccessibleSolid:
                                              glass.useAccessibleSolid,
                                        ))),
                          shape: StadiumBorder(
                            side: glass.useAccessibleSolid
                                ? BorderSide(
                                    color: glass.highContrast
                                        ? (flagshipMeta != null
                                            ? color
                                            : (package.isScripting
                                                ? t.dusk
                                                : t.sepStrong))
                                        : t.sepStrong,
                                    width: 0.9,
                                  )
                                : BorderSide.none,
                          ),
                        ),
                        child: Text(
                          flagshipMeta != null
                              ? flagshipMeta.presetLabel
                              : (package.isScripting
                                  ? 'TSX'
                                  : (package.builtIn ? '官方示例' : '自定义')),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                            color: tagColor,
                          ),
                        ),
                      ),
                      if (permCount > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: ShapeDecoration(
                            color: _neutralPillFill(
                              t,
                              tier: glass.tier,
                              isSolid: glass.isSolid,
                              useAccessibleSolid: glass.useAccessibleSolid,
                              lightLiquidAlpha: 0.047,
                              lightClassicAlpha: 0.057,
                              lightSolidAlpha: 0.068,
                              darkLiquidAlpha: 0.07,
                              darkClassicAlpha: 0.085,
                              darkSolidAlpha: 0.10,
                            ),
                            shape: StadiumBorder(
                              side: glass.useAccessibleSolid
                                  ? BorderSide(color: t.sepStrong, width: 0.9)
                                  : BorderSide.none,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.lock_shield, size: 10, color: t.text3),
                              const SizedBox(width: 3),
                              Text(
                                '$permCount',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.text3,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '${package.name}的更多操作',
                  onPressed: onMore,
                  constraints: const BoxConstraints.tightFor(width: 48, height: 48),
                  padding: EdgeInsets.zero,
                  icon: Icon(CupertinoIcons.ellipsis, size: 17, color: t.text3),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                package.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.25,
                  color: t.text,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                package.subtitle.isNotEmpty
                    ? package.subtitle
                    : (package.isScripting ? 'Scripting TSX 原生小程序' : '自定义声明式原生小程序'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.42,
                  color: t.text2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Apple iOS 27 3-step AI Mini-App creation wizard body hosted inside
/// [showGrassBagSheet] (and directly mountable in widget/golden tests).
class MiniAppAiBuilderSheetContent extends StatefulWidget {
  const MiniAppAiBuilderSheetContent({
    super.key,
    this.presets = const <PresetOption>[],
    this.initialPresetId = 'standard',
    this.isTemporaryChat = false,
    this.supportsRpcTools = true,
    this.kernelName = '当前内核',
    this.glassTier = GrassBagGlassTier.frosted,
    required this.hasExistingDraft,
    required this.onSubmitBrief,
    required this.onOpenManualEditor,
    this.onCopyPrompt,
    this.initialBrief,
    this.initialShowSwatches = false,
  });

  final List<PresetOption> presets;
  final String initialPresetId;
  final bool isTemporaryChat;
  final bool supportsRpcTools;
  final String kernelName;
  final GrassBagGlassTier glassTier;
  final bool Function() hasExistingDraft;
  final Future<bool> Function(
    MiniAppCreationBrief brief,
    String prompt,
    String presetId,
  ) onSubmitBrief;
  final void Function(bool preferScripting) onOpenManualEditor;
  final Future<void> Function(String prompt)? onCopyPrompt;
  final MiniAppCreationBrief? initialBrief;
  final bool initialShowSwatches;

  @override
  State<MiniAppAiBuilderSheetContent> createState() =>
      _MiniAppAiBuilderSheetContentState();
}

class _MiniAppAiBuilderSheetContentState
    extends State<MiniAppAiBuilderSheetContent> {
  static const List<({String id, String label, String prompt, String check})>
      _starterIdeas = <({String id, String label, String prompt, String check})>[
    (
      id: 'ledger',
      label: '智能记账本',
      prompt: '做一个离线记账本：快速记录收支，按月查看分类统计，重开后记录还在。',
      check: '新增 20 元支出再撤销，分类和月合计都要同步更新。',
    ),
    (
      id: 'habit',
      label: '习惯打卡',
      prompt: '做一个每日习惯打卡小程序，能看到连续天数、每周进度和最近的记录。',
      check: '同一天重复打卡不会多算，撤销后统计能回退。',
    ),
    (
      id: 'focus',
      label: '番茄专注',
      prompt: '做一个番茄专注计时器：支持自定义专注时长、历史记录统计与温和休息提醒。',
      check: '暂停再继续不丢剩余时间，完成一次后只记一条。',
    ),
  ];

  late final TextEditingController _goalCtrl;
  late final TextEditingController _customStyleCtrl;
  late final TextEditingController _acceptanceCtrl;
  late final ScrollController _presetScrollCtrl;
  late String _formFactor;
  late MiniAppThemePreset _themePreset;
  String? _accentColor;
  late bool _exposeAiSkill;
  late bool _enableInAppAi;
  late bool _preferScripting;
  late String _selectedPresetId;
  late bool _showSwatches;
  bool _showAdvanced = false;
  bool _sending = false;
  bool _presetCanScrollStart = false;
  bool _presetCanScrollEnd = true;
  String? _problem;
  String? _okNotice;

  @override
  void initState() {
    super.initState();
    final b = widget.initialBrief ?? const MiniAppCreationBrief();
    _goalCtrl = TextEditingController(text: b.goal);
    _customStyleCtrl = TextEditingController(text: b.customStyleNote);
    _acceptanceCtrl = TextEditingController(text: b.acceptance);
    _presetScrollCtrl = ScrollController();
    _formFactor = b.formFactor;
    _themePreset = b.themePreset;
    _accentColor = b.accentColor;
    _exposeAiSkill = b.exposeAiSkill;
    _enableInAppAi = b.enableInAppAi;
    _preferScripting = b.preferScripting;
    _selectedPresetId = widget.initialPresetId;
    _showSwatches =
        widget.initialShowSwatches || _themePreset == MiniAppThemePreset.custom;
    _goalCtrl.addListener(_onGoalChanged);
    _presetScrollCtrl.addListener(_syncPresetScrollEdges);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_presetScrollCtrl.hasClients) return;
      if (_themePreset == MiniAppThemePreset.solidNative ||
          _themePreset == MiniAppThemePreset.custom) {
        _presetScrollCtrl.jumpTo(_presetScrollCtrl.position.maxScrollExtent);
      }
      _syncPresetScrollEdges();
    });
  }

  void _syncPresetScrollEdges() {
    if (!mounted || !_presetScrollCtrl.hasClients) return;
    final pos = _presetScrollCtrl.position;
    final start = pos.pixels > 4.0;
    final end = pos.pixels < (pos.maxScrollExtent - 4.0);
    if (start != _presetCanScrollStart || end != _presetCanScrollEnd) {
      setState(() {
        _presetCanScrollStart = start;
        _presetCanScrollEnd = end;
      });
    }
  }

  void _onGoalChanged() {
    if (!mounted) return;
    if (_problem != null && _goalCtrl.text.trim().isNotEmpty) {
      setState(() => _problem = null);
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _goalCtrl.removeListener(_onGoalChanged);
    _presetScrollCtrl.removeListener(_syncPresetScrollEdges);
    _goalCtrl.dispose();
    _customStyleCtrl.dispose();
    _acceptanceCtrl.dispose();
    _presetScrollCtrl.dispose();
    super.dispose();
  }

  MiniAppCreationBrief _buildBrief() {
    return MiniAppCreationBrief(
      goal: _goalCtrl.text.trim(),
      formFactor: _formFactor,
      themePreset: _themePreset,
      accentColor: _accentColor,
      customStyleNote: _customStyleCtrl.text.trim(),
      exposeAiSkill: _preferScripting && _exposeAiSkill,
      enableInAppAi: _preferScripting && _enableInAppAi,
      acceptance: _acceptanceCtrl.text.trim(),
      preferScripting: _preferScripting,
    );
  }

  Color _resolvedActiveAccent(GrassBagTokens t) {
    final swatch = findMiniAppAccentSwatch(_accentColor);
    if (swatch != null) return swatch.colorFor(t.isDark);
    if (_accentColor != null) {
      final parsed = MiniAppThemeColorUtils.parseColor(
        _accentColor,
        isDark: t.isDark,
      );
      if (parsed != null) return parsed;
    }
    return t.primary;
  }

  Future<void> _handleCopy() async {
    if (widget.isTemporaryChat) return;
    if (_goalCtrl.text.trim().isEmpty) {
      setState(() {
        _okNotice = null;
        _problem = '先写下想法，或点选一个灵感示例。';
      });
      return;
    }
    final prompt = _buildBrief().toPrompt(
      kernelName: widget.kernelName,
      supportsRpcTools: widget.supportsRpcTools,
    );
    if (widget.onCopyPrompt != null) {
      await widget.onCopyPrompt!(prompt);
    } else {
      await Clipboard.setData(ClipboardData(text: prompt));
    }
    if (!mounted) return;
    setState(() {
      _problem = null;
      _okNotice = '已复制 AI 创建指令，可直接粘贴到主对话。';
    });
  }

  Future<void> _handleSubmit() async {
    if (_sending || widget.isTemporaryChat) return;
    if (_goalCtrl.text.trim().isEmpty) {
      setState(() {
        _okNotice = null;
        _problem = '先写下想法，或点选一个灵感示例。';
      });
      return;
    }
    if (widget.hasExistingDraft()) {
      setState(() {
        _okNotice = null;
        _problem = '主对话有未发送的草稿，已保留原草稿不覆盖。请先处理或复制这份指令。';
      });
      return;
    }
    setState(() {
      _sending = true;
      _problem = null;
      _okNotice = null;
    });
    final brief = _buildBrief();
    final prompt = brief.toPrompt(
      kernelName: widget.kernelName,
      supportsRpcTools: widget.supportsRpcTools,
    );
    var accepted = false;
    try {
      accepted = await widget.onSubmitBrief(brief, prompt, _selectedPresetId);
    } catch (_) {
      accepted = false;
    }
    if (!mounted || accepted) return;
    setState(() {
      _sending = false;
      _problem = '未能转交到主对话，已保留你的配置。请重试或复制这份指令。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(
      context,
      requestedTier: widget.glassTier,
    );
    final tier = glass.tier;
    final isSolid = glass.isSolid;
    final activeAccent = _resolvedActiveAccent(t);
    final goalReady = _goalCtrl.text.trim().isNotEmpty;
    final canSubmit = !widget.isTemporaryChat && goalReady && !_sending;
    final isInteractive = !widget.isTemporaryChat;
    final hairline = _neutralDividerColor(
      t,
      useAccessibleSolid: glass.useAccessibleSolid,
      lightAlpha: 0.08,
      darkAlpha: 0.085,
    );
    final activeSwatch = findMiniAppAccentSwatch(_accentColor);
    final showSwatchDrawer =
        _showSwatches || _themePreset == MiniAppThemePreset.custom;

    return GrassBagGlassTierScope(
      tier: tier,
      child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.isTemporaryChat) ...[
          _BuilderNoticeBanner(
            key: const ValueKey('ai-builder-temp-chat-banner'),
            icon: CupertinoIcons.eye_slash,
            accent: t.warn,
            title: '临时聊天不支持创建持久化小程序',
            subtitle: '请切换回普通对话后再让 AI 设计并保存项目',
          ),
          const SizedBox(height: 12),
        ] else if (!widget.supportsRpcTools) ...[
          _BuilderNoticeBanner(
            key: const ValueKey('ai-builder-offline-banner'),
            icon: CupertinoIcons.doc_text,
            accent: activeAccent,
            title: '当前内核（${widget.kernelName}）不支持实时连接，将为你生成离线草案',
          ),
          const SizedBox(height: 12),
        ],

        // ── Step 1: 想法与形态 ─────────────────────────────────────────────
        _BuilderStepHeader(
          step: '1',
          title: '想法与形态',
        ),
        const SizedBox(height: 7),
        GrassBagTextField(
          key: const ValueKey('ai-builder-goal-input'),
          controller: _goalCtrl,
          enabled: isInteractive,
          insideGlass: true,
          borderRadius: 16,
          minLines: 2,
          maxLines: 4,
          fontSize: 13.8,
          style: TextStyle(
            fontSize: 13.8,
            height: 1.48,
            fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
            fontFamilyFallback:
                Theme.of(context).textTheme.bodyMedium?.fontFamilyFallback,
            color: isInteractive ? t.text : t.text3,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
          placeholder: '一句话描述想法，例如：离线记账本、习惯打卡或番茄专注…',
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 30,
          child: GrassBagEdgeFadeMask(
            fadeEnd: true,
            fadeWidth: 26,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(right: 16),
              itemCount: _starterIdeas.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, idx) {
                final item = _starterIdeas[idx];
                final selected = _goalCtrl.text.trim() == item.prompt;
                return _MiniPillChip(
                  key: ValueKey('ai-builder-idea-${item.id}'),
                  label: item.label,
                  icon: CupertinoIcons.sparkles,
                  selected: selected,
                  accent: activeAccent,
                  enabled: isInteractive,
                  compact: true,
                  onTap: () {
                    _goalCtrl.text = item.prompt;
                    if (_acceptanceCtrl.text.trim().isEmpty) {
                      _acceptanceCtrl.text = item.check;
                    }
                    setState(() {
                      _problem = null;
                      _okNotice = null;
                    });
                  },
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 32,
          child: GrassBagEdgeFadeMask(
            fadeEnd: true,
            fadeWidth: 28,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(right: 18),
              itemCount: kMiniAppFormFactorOptions.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, idx) {
                final opt = kMiniAppFormFactorOptions[idx];
                return _MiniPillChip(
                  key: ValueKey('ai-builder-form-${opt.id}'),
                  label: opt.label,
                  icon: opt.icon,
                  selected: _formFactor == opt.id,
                  accent: activeAccent,
                  enabled: isInteractive,
                  onTap: () => setState(() => _formFactor = opt.id),
                );
              },
            ),
          ),
        ),

        const SizedBox(height: 14),

        // ── Step 2: 外观风格微缩选择器 ─────────────────────────────────────
        _BuilderStepHeader(
          step: '2',
          title: '外观风格',
          trailing: GrassBagSpringTap(
            key: const ValueKey('ai-builder-swatch-toggle'),
            onTap: isInteractive
                ? () => setState(() => _showSwatches = !showSwatchDrawer)
                : () {},
            pressedScale: 0.96,
            borderRadius: 99,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: ShapeDecoration(
                color: showSwatchDrawer
                    ? _tintedPillFill(
                        t,
                        activeAccent,
                        tier: tier,
                        isSolid: isSolid,
                        useAccessibleSolid: glass.useAccessibleSolid,
                      )
                    : _neutralPillFill(
                        t,
                        tier: tier,
                        isSolid: isSolid,
                        useAccessibleSolid: glass.useAccessibleSolid,
                        lightLiquidAlpha: 0.051,
                        lightClassicAlpha: 0.061,
                        lightSolidAlpha: 0.072,
                        darkLiquidAlpha: 0.07,
                        darkClassicAlpha: 0.085,
                        darkSolidAlpha: 0.10,
                      ),
                shape: StadiumBorder(
                  side: glass.useAccessibleSolid
                      ? BorderSide(
                          color: showSwatchDrawer && glass.highContrast
                              ? activeAccent
                              : t.sepStrong,
                          width: 0.9,
                        )
                      : BorderSide.none,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: activeSwatch?.colorFor(t.isDark) ?? activeAccent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    activeSwatch != null ? activeSwatch.label : '主题色',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: showSwatchDrawer ? activeAccent : t.text2,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    showSwatchDrawer
                        ? CupertinoIcons.chevron_up
                        : CupertinoIcons.chevron_down,
                    size: 10,
                    color: showSwatchDrawer ? activeAccent : t.text3,
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (_, box) {
            const cardWidth = 86.0;
            const gap = 8.0;
            final totalStripW =
                MiniAppThemePreset.values.length * cardWidth +
                (MiniAppThemePreset.values.length - 1) * gap;
            final fitsAll = box.maxWidth >= totalStripW;
            return SizedBox(
              height: 100,
              child: GrassBagEdgeFadeMask(
                fadeStart: !fitsAll && _presetCanScrollStart,
                fadeEnd: !fitsAll && _presetCanScrollEnd,
                fadeWidth: 26,
                child: SingleChildScrollView(
                  controller: _presetScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.only(right: fitsAll ? 0 : 12),
                  child: Row(
                    children: [
                      for (var idx = 0; idx < MiniAppThemePreset.values.length; idx++) ...[
                        if (idx > 0) const SizedBox(width: gap),
                        _MiniAppThemePresetCard(
                          key: ValueKey('ai-builder-preset-${MiniAppThemePreset.values[idx].name}'),
                          preset: MiniAppThemePreset.values[idx],
                          width: cardWidth,
                          selected: _themePreset == MiniAppThemePreset.values[idx],
                          accentColor: activeAccent,
                          enabled: isInteractive,
                          onTap: () {
                            final preset = MiniAppThemePreset.values[idx];
                            setState(() {
                              _themePreset = preset;
                              if (preset == MiniAppThemePreset.custom) {
                                _showSwatches = true;
                              }
                            });
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        AnimatedSize(
          duration: GrassBagMotion.duration(
            context,
            const Duration(milliseconds: 200),
          ),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: showSwatchDrawer
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  _AccentSwatchDot(
                                    key: const ValueKey('ai-builder-swatch-auto'),
                                    color: null,
                                    selected: _accentColor == null,
                                    enabled: isInteractive,
                                    tooltip: '跟随预设',
                                    onTap: () =>
                                        setState(() => _accentColor = null),
                                  ),
                                  const SizedBox(width: 6),
                                  for (final swatch in kMiniAppAccentSwatches) ...[
                                    _AccentSwatchDot(
                                      key: ValueKey(
                                        'ai-builder-swatch-${swatch.id}',
                                      ),
                                      color: swatch.colorFor(t.isDark),
                                      selected: _accentColor == swatch.id,
                                      enabled: isInteractive,
                                      tooltip: swatch.label,
                                      onTap: () => setState(
                                        () => _accentColor = swatch.id,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          Text(
                            activeSwatch?.label ?? '跟随预设',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: t.text3,
                            ),
                          ),
                        ],
                      ),
                      if (_themePreset == MiniAppThemePreset.custom) ...[
                        const SizedBox(height: 8),
                        GrassBagTextField(
                          key: const ValueKey('ai-builder-custom-style-input'),
                          controller: _customStyleCtrl,
                          enabled: isInteractive,
                          insideGlass: true,
                          borderRadius: 13,
                          fontSize: 13,
                          minLines: 1,
                          maxLines: 2,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          placeholder: '补充风格描述（可选，例如：极简黑白杂志风、深海极光风）',
                        ),
                      ],
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),

        const SizedBox(height: 14),

        // ── Step 3: 能力选项（默认最小权限，折叠高级参数） ────────────────────
        _BuilderStepHeader(
          step: '3',
          title: '高级能力',
          trailing: GestureDetector(
            key: const ValueKey('ai-builder-advanced-toggle'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _showAdvanced = !_showAdvanced),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _showAdvanced ? '收起设置' : '高级设置',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: t.text3,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    _showAdvanced
                        ? CupertinoIcons.chevron_up
                        : CupertinoIcons.chevron_down,
                    size: 11,
                    color: t.text3,
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 7),
        GrassBagNeutralGlassCard(
          borderRadius: 16,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          borderColor: glass.useAccessibleSolid ? t.sepStrong : null,
          borderWidth: glass.useAccessibleSolid ? 1.0 : null,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _CapabilityToggleRow(
                icon: CupertinoIcons.bolt_circle,
                title: '生成主对话 AI 技能',
                caption: '默认关',
                value: _exposeAiSkill,
                accent: activeAccent,
                tier: tier,
                enabled: isInteractive && _preferScripting,
                switchKey: const ValueKey('ai-builder-skill-switch'),
                onChanged: (v) => setState(() => _exposeAiSkill = v),
              ),
              Divider(
                height: glass.highContrast ? 1.0 : 0.5,
                thickness: glass.highContrast ? 1.0 : 0.5,
                color: hairline,
              ),
              _CapabilityToggleRow(
                icon: CupertinoIcons.sparkles,
                title: '应用内嵌 AI',
                caption: '默认关',
                value: _enableInAppAi,
                accent: activeAccent,
                tier: tier,
                enabled: isInteractive && _preferScripting,
                switchKey: const ValueKey('ai-builder-inapp-ai-switch'),
                onChanged: (v) => setState(() => _enableInAppAi = v),
              ),
            ],
          ),
        ),

        AnimatedSize(
          duration: GrassBagMotion.duration(
            context,
            const Duration(milliseconds: 200),
          ),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _showAdvanced
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagSegmentedControl(
                        labels: const ['Scripting TSX（推荐）', '声明式 JSON'],
                        selectedIndex: _preferScripting ? 0 : 1,
                        tier: tier,
                        onSelected: (i) =>
                            setState(() => _preferScripting = i == 0),
                      ),
                      if (widget.presets.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 32,
                          child: GrassBagEdgeFadeMask(
                            fadeEnd: true,
                            fadeWidth: 24,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.only(right: 16),
                              itemCount: widget.presets.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(width: 6),
                              itemBuilder: (_, idx) {
                                final p = widget.presets[idx];
                                return _MiniPillChip(
                                  label: p.name,
                                  selected: p.id == _selectedPresetId,
                                  accent: activeAccent,
                                  enabled: isInteractive,
                                  compact: true,
                                  onTap: () => setState(
                                    () => _selectedPresetId = p.id,
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      GrassBagTextField(
                        controller: _acceptanceCtrl,
                        enabled: isInteractive,
                        insideGlass: true,
                        borderRadius: 13,
                        fontSize: 12.8,
                        minLines: 1,
                        maxLines: 2,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        placeholder: '验收标准（可选，例如：新增后能撤销，重开数据还在）',
                      ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () =>
                              widget.onOpenManualEditor(_preferScripting),
                          icon: Icon(
                            CupertinoIcons.chevron_left_slash_chevron_right,
                            size: 13,
                            color: t.text2,
                          ),
                          label: Text(
                            '手动创建空白工程',
                            style: TextStyle(fontSize: 12, color: t.text2),
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),

        if (_problem != null) ...[
          const SizedBox(height: 10),
          Text(
            _problem!,
            style: TextStyle(fontSize: 12.5, height: 1.4, color: t.warn),
          ),
        ] else if (_okNotice != null) ...[
          const SizedBox(height: 10),
          Text(
            _okNotice!,
            style: TextStyle(fontSize: 12.5, height: 1.4, color: t.ok),
          ),
        ],

        const SizedBox(height: 14),

        // ── Bottom Action Bar ──────────────────────────────────────────────
        Row(
          children: [
            Builder(
              builder: (context) {
                final copyEnabled = !widget.isTemporaryChat && goalReady;
                final copyFill = glass.useAccessibleSolid
                    ? Color.alphaBlend(
                        t.isDark
                            ? Colors.white.withValues(
                                alpha: copyEnabled ? 0.12 : 0.05,
                              )
                            : Colors.black.withValues(
                                alpha: copyEnabled ? 0.06 : 0.03,
                              ),
                        t.cardSolid,
                      )
                    : (t.isDark
                        ? Colors.white.withValues(
                            alpha: copyEnabled
                                ? (isSolid ? 0.12 : (tier == GrassBagGlassTier.liquid ? 0.09 : 0.105))
                                : 0.038,
                          )
                        : Colors.white.withValues(
                            alpha: copyEnabled
                                ? (isSolid ? 0.92 : (tier == GrassBagGlassTier.liquid ? 0.78 : 0.86))
                                : 0.38,
                          ));
                final copyIconColor = copyEnabled
                    ? t.text2
                    : t.text2.withValues(alpha: t.text2.a * 0.42);
                return Semantics(
                  button: true,
                  enabled: copyEnabled,
                  label: '复制 AI 指令',
                  child: Tooltip(
                    message: '复制 AI 指令',
                    child: GrassBagSpringTap(
                      key: const ValueKey('ai-builder-copy'),
                      onTap: copyEnabled ? () => unawaited(_handleCopy()) : () {},
                      pressedScale: 0.95,
                      borderRadius: 22,
                      child: Container(
                        width: 44,
                        height: 44,
                        alignment: Alignment.center,
                        decoration: ShapeDecoration(
                          color: copyFill,
                          shape: CircleBorder(
                            side: glass.useAccessibleSolid
                                ? BorderSide(color: t.sepStrong, width: 1.0)
                                : BorderSide.none,
                          ),
                        ),
                        child: Icon(
                          CupertinoIcons.doc_on_doc,
                          size: 17,
                          color: copyIconColor,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagIos27ActionButton(
                key: const ValueKey('ai-builder-submit'),
                label: _sending ? '准备中…' : '交给 AI 开始制作',
                icon: CupertinoIcons.sparkles,
                height: 44,
                expanded: true,
                loading: _sending,
                enabled: canSubmit,
                variant: GrassBagIos27ButtonStyle.primary,
                onTap: canSubmit ? () => unawaited(_handleSubmit()) : null,
              ),
            ),
          ],
        ),
      ],
      ),
    );
  }
}

class _BuilderStepHeader extends StatelessWidget {
  const _BuilderStepHeader({
    required this.step,
    required this.title,
    this.trailing,
  });

  final String step;
  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Row(
      children: [
        Text(
          '$step · $title',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.1,
            color: t.text3,
          ),
        ),
        const Spacer(),
        if (trailing != null) trailing!,
      ],
    );
  }
}

class _BuilderNoticeBanner extends StatelessWidget {
  const _BuilderNoticeBanner({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    this.subtitle,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    return GrassBagNeutralGlassCard(
      borderRadius: 14,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      borderColor: glass.useAccessibleSolid ? t.sepStrong : null,
      borderWidth: glass.useAccessibleSolid ? 1.0 : null,
      child: Row(
        children: [
          GrassBagFrostedIconBadge(
            icon: icon,
            accent: accent,
            size: 28,
            borderRadius: 9,
            iconSize: 13.5,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    height: 1.32,
                    color: t.text,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Text(
                    subtitle!,
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.35,
                      color: t.text3,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniPillChip extends StatelessWidget {
  const _MiniPillChip({
    super.key,
    required this.label,
    this.icon,
    required this.selected,
    required this.accent,
    required this.enabled,
    required this.onTap,
    this.compact = false,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    final baseBg = selected
        ? _tintedPillFill(
            t,
            accent,
            tier: glass.tier,
            isSolid: glass.isSolid,
            useAccessibleSolid: glass.useAccessibleSolid,
            darkLiquidAlpha: 0.20,
            darkClassicAlpha: 0.22,
            darkSolidAlpha: 0.24,
            lightLiquidAlpha: 0.12,
            lightClassicAlpha: 0.14,
            lightSolidAlpha: 0.16,
          )
        : _neutralPillFill(
            t,
            tier: glass.tier,
            isSolid: glass.isSolid,
            useAccessibleSolid: glass.useAccessibleSolid,
            lightLiquidAlpha: 0.051,
            lightClassicAlpha: 0.061,
            lightSolidAlpha: 0.072,
            darkLiquidAlpha: 0.07,
            darkClassicAlpha: 0.085,
            darkSolidAlpha: 0.10,
          );
    final baseFg = selected
        ? (t.isDark ? Color.lerp(accent, Colors.white, 0.28)! : accent)
        : t.text2;
    final bg = enabled ? baseBg : baseBg.withValues(alpha: baseBg.a * 0.48);
    final fg = enabled ? baseFg : baseFg.withValues(alpha: baseFg.a * 0.48);
    final baseRim =
        selected && glass.highContrast ? accent : t.sepStrong;

    final chip = Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 10 : 11,
        vertical: compact ? 5 : 6,
      ),
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(
          side: glass.useAccessibleSolid
              ? BorderSide(
                  color: enabled ? baseRim : baseRim.withValues(alpha: 0.48),
                  width: 0.9,
                )
              : BorderSide.none,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: compact ? 11.5 : 12.5, color: fg),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 11.5 : 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              letterSpacing: -0.1,
              color: fg,
            ),
          ),
        ],
      ),
    );

    if (!enabled) return chip;
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.96,
      borderRadius: 99,
      child: chip,
    );
  }
}

/// Miniature visual style card rendered in Step 2 of the AI Creation flow.
class _MiniAppThemePresetCard extends StatelessWidget {
  const _MiniAppThemePresetCard({
    super.key,
    required this.preset,
    required this.width,
    required this.selected,
    required this.accentColor,
    required this.enabled,
    required this.onTap,
  });

  final MiniAppThemePreset preset;
  final double width;
  final bool selected;
  final Color accentColor;
  final bool enabled;
  final VoidCallback onTap;

  String get _displayLabel => switch (preset) {
        MiniAppThemePreset.liquidGlass => '液态玻璃',
        MiniAppThemePreset.minimalFlat => '极简平面',
        MiniAppThemePreset.editorial => '暖纸杂志',
        MiniAppThemePreset.solidNative => '经典实色',
        MiniAppThemePreset.custom => '自定义',
      };

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    final isSolid = glass.isSolid;
    final cardFill = glass.useAccessibleSolid
        ? (selected
            ? Color.alphaBlend(
                accentColor.withValues(alpha: t.isDark ? 0.10 : 0.05),
                t.cardSolid,
              )
            : t.cardSolid)
        : (t.isDark
            ? Colors.white.withValues(
                alpha: selected
                    ? (isSolid ? 0.12 : 0.095)
                    : (isSolid ? 0.072 : 0.052),
              )
            : Colors.white.withValues(
                alpha: selected
                    ? (isSolid ? 0.98 : 0.92)
                    : (isSolid ? 0.86 : 0.68),
              ));
    final checkFg = MiniAppThemeColorUtils.accessibleOnColor(accentColor);

    final body = Container(
      width: width,
      padding: const EdgeInsets.fromLTRB(5, 5, 5, 7),
      decoration: ShapeDecoration(
        color: cardFill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(15),
          side: selected
              ? BorderSide(
                  color: accentColor,
                  width: glass.highContrast ? 1.8 : 1.5,
                )
              : (glass.useAccessibleSolid
                  ? BorderSide(color: t.sepStrong, width: 0.9)
                  : BorderSide.none),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            children: [
              _MiniAppThemePresetThumbnail(
                preset: preset,
                isDark: t.isDark,
                accentColor: accentColor,
              ),
              if (selected)
                Positioned(
                  top: 4,
                  right: 4,
                  child: Container(
                    width: 15,
                    height: 15,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: accentColor,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      CupertinoIcons.check_mark,
                      size: 9,
                      color: checkFg,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            _displayLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11.2,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              letterSpacing: -0.1,
              color: selected ? t.text : t.text2,
            ),
          ),
        ],
      ),
    );

    if (!enabled) return GrassBagControlledOpacity(opacity: 0.48, child: body);
    return Semantics(
      button: true,
      selected: selected,
      label: '$_displayLabel风格',
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.96,
        borderRadius: 15,
        child: body,
      ),
    );
  }
}

/// Real miniature UI preview canvas for each of the 5 [MiniAppThemePreset] styles.
class _MiniAppThemePresetThumbnail extends StatelessWidget {
  const _MiniAppThemePresetThumbnail({
    required this.preset,
    required this.isDark,
    required this.accentColor,
  });

  final MiniAppThemePreset preset;
  final bool isDark;
  final Color accentColor;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 60,
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(10),
        child: switch (preset) {
          MiniAppThemePreset.liquidGlass => _buildLiquidGlassPreview(),
          MiniAppThemePreset.minimalFlat => _buildMinimalFlatPreview(),
          MiniAppThemePreset.editorial => _buildEditorialPreview(),
          MiniAppThemePreset.solidNative => _buildSolidNativePreview(),
          MiniAppThemePreset.custom => _buildCustomPreview(),
        },
      ),
    );
  }

  Widget _buildLiquidGlassPreview() {
    final topBg = isDark ? const Color(0xFF10141C) : const Color(0xFFE7F0FA);
    final botBg = isDark ? const Color(0xFF0B0E14) : const Color(0xFFF5F8FD);
    final glassFill = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.white.withValues(alpha: 0.84);
    final barMain = isDark
        ? Colors.white.withValues(alpha: 0.55)
        : const Color(0xFF1F2B3D).withValues(alpha: 0.48);
    final barSub = isDark
        ? Colors.white.withValues(alpha: 0.24)
        : const Color(0xFF1F2B3D).withValues(alpha: 0.18);

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [topBg, botBg],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: -12,
            right: -10,
            child: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    accentColor.withValues(alpha: isDark ? 0.34 : 0.28),
                    accentColor.withValues(alpha: 0.0),
                  ],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(6),
            child: Column(
              children: [
                Container(
                  height: 23,
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  decoration: ShapeDecoration(
                    color: glassFill,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          color: accentColor.withValues(alpha: 0.88),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              height: 3.5,
                              width: 28,
                              decoration: BoxDecoration(
                                color: barMain,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Container(
                              height: 2.5,
                              width: 18,
                              decoration: BoxDecoration(
                                color: barSub,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: ShapeDecoration(
                            color: glassFill,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          child: Align(
                            alignment: Alignment.bottomLeft,
                            child: Container(
                              height: 3,
                              width: 16,
                              decoration: BoxDecoration(
                                color: accentColor.withValues(alpha: 0.78),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: ShapeDecoration(
                            color: glassFill,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          child: Align(
                            alignment: Alignment.bottomLeft,
                            child: Container(
                              height: 3,
                              width: 14,
                              decoration: BoxDecoration(
                                color: barSub,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMinimalFlatPreview() {
    final bg = isDark ? const Color(0xFF0E1014) : const Color(0xFFFFFFFF);
    final line = isDark ? const Color(0xFF2B313C) : const Color(0xFFD6DDE6);
    final ink = isDark ? const Color(0xFFE6EAF0) : const Color(0xFF14181F);
    final sub = isDark ? const Color(0xFF6B7280) : const Color(0xFF94A3B8);

    return ColoredBox(
      color: bg,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 5),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.06)
                    : const Color(0x0B14181F),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 3.5,
                      decoration: BoxDecoration(
                        color: ink.withValues(alpha: 0.78),
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: accentColor,
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Container(height: 0.6, color: line),
            const SizedBox(height: 5),
            Container(height: 3, width: 42, color: ink.withValues(alpha: 0.62)),
            const SizedBox(height: 4),
            Container(height: 2.5, width: 28, color: sub.withValues(alpha: 0.55)),
          ],
        ),
      ),
    );
  }

  Widget _buildEditorialPreview() {
    final paper = isDark ? const Color(0xFF1D1A16) : const Color(0xFFF7F2E7);
    final ink = isDark ? const Color(0xFFF3EDE2) : const Color(0xFF231E18);
    final rule = isDark ? const Color(0xFF3A3229) : const Color(0xFFDCCFB9);
    final terracotta =
        isDark ? const Color(0xFFE08B67) : const Color(0xFFC25B3F);

    return ColoredBox(
      color: paper,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(7, 6, 7, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(width: 16, height: 2, color: terracotta),
            const SizedBox(height: 3),
            Text(
              'Aa',
              style: TextStyle(
                fontFamily: 'Georgia',
                fontFamilyFallback: const ['Songti SC', 'HiraginoSansGB'],
                fontSize: 14,
                height: 1.05,
                fontWeight: FontWeight.w600,
                color: ink,
              ),
            ),
            const SizedBox(height: 4),
            Container(height: 0.7, color: rule),
            const SizedBox(height: 4),
            Container(
              height: 2.5,
              width: 44,
              color: ink.withValues(alpha: 0.45),
            ),
            const SizedBox(height: 3),
            Container(
              height: 2.5,
              width: 30,
              color: ink.withValues(alpha: 0.25),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSolidNativePreview() {
    final bg = isDark ? const Color(0xFF0A0B0E) : const Color(0xFFEFEFF4);
    final card = isDark ? const Color(0xFF1C1E24) : const Color(0xFFFFFFFF);
    final div = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : const Color(0x18000000);
    final bar = isDark
        ? Colors.white.withValues(alpha: 0.56)
        : const Color(0xFF1C1C1E).withValues(alpha: 0.48);

    return ColoredBox(
      color: bg,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Column(
          children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
                decoration: BoxDecoration(
                  color: card,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: accentColor,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Container(
                            height: 3,
                            decoration: BoxDecoration(
                              color: bar,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ],
                    ),
                    Container(height: 0.5, color: div),
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: accentColor.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Container(
                            height: 3,
                            decoration: BoxDecoration(
                              color: bar.withValues(alpha: 0.55),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 5),
            Container(
              height: 9,
              decoration: BoxDecoration(
                color: accentColor,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomPreview() {
    final bg = isDark ? const Color(0xFF11151E) : const Color(0xFFF1F4F9);
    final dotBlue = isDark ? const Color(0xFF4DB8FF) : const Color(0xFF147EC2);
    final dotEmerald =
        isDark ? const Color(0xFF30C48D) : const Color(0xFF1F9D73);
    final dotCoral = isDark ? const Color(0xFFFF7A68) : const Color(0xFFE05A47);
    final dotAmber = isDark ? const Color(0xFFF5A623) : const Color(0xFFE08A1E);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        gradient: RadialGradient(
          center: const Alignment(0.0, -0.2),
          radius: 0.95,
          colors: [
            accentColor.withValues(alpha: isDark ? 0.11 : 0.14),
            bg,
          ],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _dot(dotBlue),
                const SizedBox(width: 4),
                _dot(dotEmerald),
                const SizedBox(width: 4),
                _dot(dotAmber),
                const SizedBox(width: 4),
                _dot(dotCoral),
              ],
            ),
            const SizedBox(height: 7),
            Icon(
              CupertinoIcons.slider_horizontal_3,
              size: 14,
              color: isDark
                  ? Colors.white.withValues(alpha: 0.68)
                  : const Color(0xFF334155),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dot(Color c) => Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: c,
          shape: BoxShape.circle,
        ),
      );
}

class _AccentSwatchDot extends StatelessWidget {
  const _AccentSwatchDot({
    super.key,
    required this.color,
    required this.selected,
    required this.enabled,
    required this.tooltip,
    required this.onTap,
  });

  final Color? color;
  final bool selected;
  final bool enabled;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final glass = _resolveMiniAppsGlassState(context);
    final alphaScale = enabled ? 1.0 : 0.45;
    final baseRingColor = color ?? t.primary;
    final ringColor = enabled
        ? baseRingColor
        : baseRingColor.withValues(alpha: baseRingColor.a * alphaScale);
    final baseFill = color ??
        _neutralPillFill(
          t,
          tier: glass.tier,
          isSolid: glass.isSolid,
          useAccessibleSolid: glass.useAccessibleSolid,
          lightLiquidAlpha: 0.07,
          lightClassicAlpha: 0.08,
          lightSolidAlpha: 0.09,
          darkLiquidAlpha: 0.095,
          darkClassicAlpha: 0.11,
          darkSolidAlpha: 0.13,
        );
    final fillColor =
        enabled ? baseFill : baseFill.withValues(alpha: baseFill.a * alphaScale);
    final baseInnerBorder = glass.useAccessibleSolid
        ? t.sepStrong
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.14)
            : Colors.black.withValues(alpha: 0.095));
    final innerBorderColor = enabled
        ? baseInnerBorder
        : baseInnerBorder.withValues(alpha: baseInnerBorder.a * alphaScale);
    final baseIconColor = selected ? t.primary : t.text3;
    final iconColor = enabled
        ? baseIconColor
        : baseIconColor.withValues(alpha: baseIconColor.a * alphaScale);
    final baseDotColor =
        color == null ? null : MiniAppThemeColorUtils.accessibleOnColor(color!);
    final dotColor = baseDotColor == null || enabled
        ? baseDotColor
        : baseDotColor.withValues(alpha: baseDotColor.a * alphaScale);

    final inner = Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: fillColor,
        shape: BoxShape.circle,
        border: (color == null && !selected)
            ? (glass.useAccessibleSolid
                ? Border.all(color: innerBorderColor, width: 1.0)
                : null)
            : null,
      ),
      child: color == null
          ? Icon(
              CupertinoIcons.sparkles,
              size: 12,
              color: iconColor,
            )
          : (selected
              ? Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                )
              : null),
    );

    final framed = Container(
      width: 30,
      height: 30,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: selected
            ? Border.all(
                color: ringColor,
                width: glass.highContrast ? 1.9 : 1.5,
              )
            : null,
      ),
      child: inner,
    );

    return Semantics(
      button: true,
      selected: selected,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: enabled
            ? GrassBagSpringTap(
                onTap: onTap,
                pressedScale: 0.90,
                borderRadius: 99,
                child: framed,
              )
            : framed,
      ),
    );
  }
}

class _CapabilityToggleRow extends StatelessWidget {
  const _CapabilityToggleRow({
    required this.icon,
    required this.title,
    required this.caption,
    required this.value,
    required this.accent,
    required this.tier,
    required this.enabled,
    required this.switchKey,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String caption;
  final bool value;
  final Color accent;
  final GrassBagGlassTier tier;
  final bool enabled;
  final Key switchKey;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final baseIconColor = value ? accent : t.text3;
    final baseTitleColor = t.text;
    final baseCaptionColor = value ? accent : t.text3;
    final iconColor = enabled
        ? baseIconColor
        : baseIconColor.withValues(alpha: baseIconColor.a * 0.48);
    final titleColor = enabled
        ? baseTitleColor
        : baseTitleColor.withValues(alpha: baseTitleColor.a * 0.48);
    final captionColor = enabled
        ? baseCaptionColor
        : baseCaptionColor.withValues(alpha: baseCaptionColor.a * 0.48);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Icon(
            icon,
            size: 16,
            color: iconColor,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.2,
                fontWeight: FontWeight.w500,
                color: titleColor,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            value ? '已开' : caption,
            style: TextStyle(
              fontSize: 11,
              fontWeight: value ? FontWeight.w600 : FontWeight.w400,
              color: captionColor,
            ),
          ),
          const SizedBox(width: 8),
          GrassBagGlassSwitch(
            key: switchKey,
            value: value,
            tier: tier,
            onChanged: enabled ? onChanged : null,
          ),
        ],
      ),
    );
  }
}

/// Full-featured Multi-File Mini-App Studio IDE entry point.
///
/// Delegates to [MiniAppStudioIdePage] with hierarchical file/folder explorer,
/// multi-tab syntax-highlighted TS/TSX/JSON editor, Find & Replace, Diagnostics,
/// automated self-test, live Preview, and seamless Main Chat collaboration.
class MiniAppEditorPage extends StatelessWidget {
  const MiniAppEditorPage({
    super.key,
    required this.initialPackage,
    this.onOpenHostSettings,
  });

  final GbMiniAppPackage initialPackage;
  final VoidCallback? onOpenHostSettings;

  @override
  Widget build(BuildContext context) {
    return MiniAppStudioIdePage(
      initialPackage: initialPackage,
      onOpenHostSettings: onOpenHostSettings,
    );
  }
}
