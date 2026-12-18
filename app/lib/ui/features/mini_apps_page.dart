import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/grassbag_storage.dart';
import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import 'mini_app_review.dart';
import 'mini_app_studio_ide.dart';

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
  int _runtimeFilter = 0; // 0 = 全部, 1 = Scripting TSX, 2 = 声明式 JSON

  @override
  void initState() {
    super.initState();
    unawaited(_registry.ensureLoaded());
    unawaited(GbMiniAppSkillRegistry.instance.ensureLoaded());
    unawaited(GbMiniAppPermissionManager.instance.ensureLoaded());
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
    final route = GrassBagPageRoute<void>(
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
    if (pkg.importedCopy) {
      ref
          .read(appProvider.notifier)
          .showToast('外部程序不自动分享源码，请手动选择想分享的片段', tone: ToastTone.info);
      return;
    }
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
    if (ref.read(appProvider).isTemporaryChat) {
      ref.read(appProvider.notifier).showToast('请在普通对话中构建小程序，临时聊天不会保存项目', tone: ToastTone.info);
      return;
    }
    final ideaCtrl = TextEditingController();
    final acceptanceCtrl = TextEditingController();
    final appCtrl = ref.read(appProvider.notifier);
    final appState = ref.read(appProvider);
    final connected = appState.connectionPhase == ConnectionPhase.connected;
    final presets = appState.presets;
    var selectedPresetId = appState.activePresetId.isNotEmpty
        ? appState.activePresetId
        : (presets.isNotEmpty ? presets.first.id : 'standard');
    var modeIndex = 0; // 0 = Scripting TSX, 1 = 声明式 JSON
    var includeAiSkill = false;
    var advanced = false;
    var sending = false;
    String? problem;
    var access = appCtrl.checkMiniAppTools();
    const starterIdeas = <({String label, String prompt, String check})>[
      (
        label: '智能记账本',
        check: '新增 20 元支出再撤销，分类和月合计都要同步更新。',
        prompt: '做一个离线记账本：快速记录收支，按月查看分类统计，重开后记录还在。',
      ),
      (
        label: '习惯打卡',
        check: '同一天重复打卡不会多算，撤销后统计能回退。',
        prompt: '做一个每日习惯打卡小程序，能看到连续天数、每周进度和最近的记录。',
      ),
      (
        label: '番茄专注',
        check: '暂停再继续不丢剩余时间，完成一次后只记一条。',
        prompt: '做一个 Liquid Glass 风格番茄专注计时器：支持自定义专注时长、历史记录统计与休息提醒',
      ),
      (
        label: '倒数日看板',
        check: '新增、置顶再编辑，重开后顺序和日期仍正确。',
        prompt: '做一个重要日子倒数日小程序：支持分类标签、置顶高亮卡片、新增/编辑/删除与百分比进度',
      ),
    ];

    await showGrassBagSheet<void>(
      context,
      title: '用 AI 构建小程序',
      subtitle: '写下需求，回到对话制作。保存后可直接打开。',
      icon: CupertinoIcons.sparkles,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final preferScripting = modeIndex == 0;
            String selectedPresetName = selectedPresetId;
            for (final p in presets) {
              if (p.id == selectedPresetId) {
                selectedPresetName = p.name;
                break;
              }
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 10),
                SizedBox(
                  height: 32,
                  child: _MiniAppsEdgeFadeMask(
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.only(right: 12),
                      itemCount: starterIdeas.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 6),
                      itemBuilder: (_, idx) {
                        final ideaItem = starterIdeas[idx];
                        return GrassBagFilterChip(
                          label: ideaItem.label,
                          icon: CupertinoIcons.sparkles,
                          selected: ideaCtrl.text.trim() == ideaItem.prompt,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          fontSize: 11.5,
                          onTap: () {
                            ideaCtrl.text = ideaItem.prompt;
                            acceptanceCtrl.text = ideaItem.check;
                            setSheetState(() {});
                          },
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                GrassBagSheetSection(
                  padding: const EdgeInsets.all(14),
                  showDividers: false,
                  children: [
                    GrassBagTextField(
                      controller: ideaCtrl,
                      autofocus: true,
                      placeholder: '比如：每天记一笔开销，月底按类别看统计…',
                      maxLines: 4,
                      minLines: 3,
                    ),
                    const SizedBox(height: 10),
                    Text('怎样算做好了？',
                        style: TextStyle(color: t.text, fontWeight: FontWeight.w600, fontSize: 14)),
                    const SizedBox(height: 6),
                    GrassBagTextField(
                        controller: acceptanceCtrl,
                        placeholder: '例如：添加后能撤销，重开后数据还在（可选）',
                        minLines: 1,
                        maxLines: 3),
                    if (preferScripting) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Icon(CupertinoIcons.bolt_circle_fill, size: 16, color: t.primary),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '生成可供 AI 调用的技能',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: t.text),
                                ),
                                Text(
                                  '不会自动启用。稍后可在技能中心单独授权。',
                                  style: TextStyle(fontSize: 11, color: t.text3),
                                ),
                              ],
                            ),
                          ),
                          GrassBagGlassSwitch(
                            value: includeAiSkill,
                            tier: tier,
                            onChanged: (v) => setSheetState(() => includeAiSkill = v),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 8),
                    FutureBuilder<MiniAppToolAccess>(
                      future: access,
                      builder: (_, snapshot) {
                        final tools = snapshot.data;
                        final message = !preferScripting
                            ? 'JSON 模式提供草案，需手动检查导入。'
                            : tools?.message ?? '正在检查设备上的小程序工具…';
                        return Row(children: [
                          Expanded(child: Text(message,
                              style: TextStyle(fontSize: 12, height: 1.45,
                                  color: tools?.canBuild == true ? t.ok : t.text2))),
                          if (preferScripting && tools != null && !tools.canBuild && connected)
                            TextButton(onPressed: () => setSheetState(() {
                              access = appCtrl.checkMiniAppTools();
                            }), child: const Text('重试')),
                        ]);
                      },
                    ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: Icon(advanced ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down, size: 12),
                    onPressed: () => setSheetState(() => advanced = !advanced),
                    label: Text(advanced ? '收起设置' : '高级设置 · $selectedPresetName'),
                  ),
                ),
                if (advanced) ...[
                  GrassBagSegmentedControl(
                    labels: const ['Scripting TSX（推荐）', '声明式 JSON'],
                    selectedIndex: modeIndex,
                    tier: tier,
                    onSelected: (i) => setSheetState(() => modeIndex = i),
                  ),
                  if (presets.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 34,
                      child: _MiniAppsEdgeFadeMask(
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.only(right: 12),
                          itemCount: presets.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 6),
                          itemBuilder: (_, idx) {
                            final p = presets[idx];
                            return GrassBagFilterChip(
                              label: p.name,
                              selected: p.id == selectedPresetId,
                              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                              onTap: () => setSheetState(() => selectedPresetId = p.id),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
                if (problem != null)
                  Padding(padding: const EdgeInsets.only(bottom: 8),
                      child: Text(problem!, style: TextStyle(color: t.warn, fontSize: 13))),
                GrassBagPrimaryGlassButton(
                  label: sending ? '准备中…' : (connected ? '到主对话确认需求' : '填入主对话输入框'),
                  icon: CupertinoIcons.sparkles,
                  height: 46,
                  tier: tier,
                  onTap: () async {
                    if (sending) return;
                    if (ideaCtrl.text.trim().isEmpty) {
                      setSheetState(() => problem = '写下想法，或者点一个例子。');
                      return;
                    }
                    if (appCtrl.getComposerDraftForActiveHost().trim().isNotEmpty) {
                      setSheetState(() => problem = '主对话有未发送的草稿。请先处理，或复制这份需求。');
                      return;
                    }
                    setSheetState(() { sending = true; problem = null; });
                    final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
                      userInstruction: ideaCtrl.text.trim(),
                      acceptance: acceptanceCtrl.text.trim(),
                      preferScripting: preferScripting,
                      includeAiSkill: preferScripting && includeAiSkill,
                      isNewApp: true,
                    );
                    var accepted = false;
                    try {
                      accepted = await appCtrl.handOffMiniAppToMainChat(
                        prompt: prompt,
                        presetId: selectedPresetId,
                        autoSend: false,
                      );
                    } catch (_) {
                      // Keep the brief editable if applying the preset or routing fails.
                    } finally {
                      if (ctx.mounted && !accepted) {
                        setSheetState(() {
                          sending = false;
                          problem = '未转交到主对话，需求仍保留。请按提示处理，或复制这份需求。';
                        });
                      }
                    }
                    if (!accepted || !sheetCtx.mounted || !mounted) return;
                    Navigator.of(sheetCtx).pop();
                    Navigator.of(context).popUntil((r) => r.isFirst);
                  },
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '复制需求',
                        icon: CupertinoIcons.doc_on_doc,
                        height: 44,
                        tier: tier,
                        onTap: () async {
                          if (ideaCtrl.text.trim().isEmpty) {
                            setSheetState(() => problem = '先写下想法或选择示例。');
                            return;
                          }
                          final brief = GbMiniAppAiSkill.buildMainChatPrompt(
                            userInstruction: ideaCtrl.text,
                            acceptance: acceptanceCtrl.text,
                            preferScripting: preferScripting,
                            includeAiSkill: preferScripting && includeAiSkill,
                            isNewApp: true,
                          );
                          await Clipboard.setData(ClipboardData(text: brief));
                          if (ctx.mounted) setSheetState(() => problem = '已复制需求和验收条件。');
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '手动创建',
                        icon: CupertinoIcons.chevron_left_slash_chevron_right,
                        height: 44,
                        tier: tier,
                        onTap: () {
                          final starter = preferScripting
                              ? createBlankScriptingTemplate()
                              : _createBlankDeclarativeTemplate();
                          Navigator.of(sheetCtx).pop();
                          unawaited(_openEditor(starter));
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
    ideaCtrl.dispose();
    acceptanceCtrl.dispose();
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
                        _MiniAppsFrostedIconBadge(
                          icon: CupertinoIcons.bolt,
                          accent: t.primary,
                          size: 48,
                          radius: 15,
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
                      final res = await GbMiniAppAiSkill.installToLocalDsh();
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
    return switch (_runtimeFilter) {
      1 => list.where((a) => a.isScripting).toList(growable: false),
      2 => list.where((a) => !a.isScripting).toList(growable: false),
      _ => list,
    };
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
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = metrics.size.width >= 760.0;

    return ListenableBuilder(
      listenable: _registry,
      builder: (ctx, _) {
        final customApps = _applyFilter(_registry.customApps);
        final builtInApps = widget.showBuiltInExamples
            ? _applyFilter(_registry.builtInApps)
            : const <GbMiniAppPackage>[];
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

        return GrassBagGlassPage(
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
                              _MiniAppsNeutralGlassCard(
                                borderRadius: 22,
                                padding: const EdgeInsets.fromLTRB(14, 14, 14, 2),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    _studioActions(context, tier),
                                    const SizedBox(height: 10),
                                    Divider(
                                      height: 1,
                                      thickness: 0.5,
                                      color: t.isDark
                                          ? Colors.white.withValues(alpha: 0.08)
                                          : const Color(0x120E1E32),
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

                              const SizedBox(height: 14),
                              GrassBagSegmentedControl(
                                labels: const ['全部应用', 'Scripting TSX', '声明式 JSON'],
                                selectedIndex: _runtimeFilter,
                                tier: tier,
                                onSelected: (i) => setState(() => _runtimeFilter = i),
                              ),

                              if (isEmptyCatalog) ...[
                                const SizedBox(height: 28),
                                _MiniAppFramelessEmptyHero(
                                  tier: tier,
                                  title: _runtimeFilter == 0 ? '暂无小程序' : '当前分类暂无应用',
                                  subtitle: '用 AI 描述想法，或导入 .scripting 安装包',
                                  onCreate: _showAiBuilderSheet,
                                  onImport: _showImportHubSheet,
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

                              if (builtInApps.isNotEmpty) ...[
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
                                buildAppGrid(builtInApps),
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
        );
      },
    );
  }
}

class _MiniAppCard extends StatelessWidget {
  const _MiniAppCard({
    required this.package,
    required this.color,
    required this.onLaunch,
    required this.onMore,
  });

  final GbMiniAppPackage package;
  final Color color;
  final VoidCallback onLaunch;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final permCount = GbMiniAppPermissionManager.detectPermissions(package).length;
    final tagColor = package.isScripting
        ? t.dusk
        : (package.builtIn ? t.text2 : t.primary);
    final pillHairline = t.isDark
        ? Colors.white.withValues(alpha: 0.08)
        : const Color(0x140E1E32);

    return GrassBagSpringTap(
      pressedScale: 0.975,
      haptic: true,
      onTap: onLaunch,
      child: _MiniAppsNeutralGlassCard(
        borderRadius: 20,
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                _MiniAppsFrostedIconBadge(
                  icon: GrassBagUiAdapter.resolveIcon(package.icon),
                  accent: color,
                  size: 38,
                  radius: 11.5,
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
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: ShapeDecoration(
                          color: package.isScripting
                              ? t.dusk.withValues(alpha: t.isDark ? 0.16 : 0.10)
                              : (package.builtIn
                                  ? (t.isDark
                                      ? Colors.white.withValues(alpha: 0.065)
                                      : const Color(0x0D0E1E32))
                                  : t.primary.withValues(alpha: t.isDark ? 0.16 : 0.10)),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: package.isScripting
                                  ? t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.16)
                                  : pillHairline,
                              width: 0.5,
                            ),
                          ),
                        ),
                        child: Text(
                          package.isScripting
                              ? 'TSX'
                              : (package.builtIn ? '官方示例' : '自定义'),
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
                            color: t.isDark
                                ? Colors.white.withValues(alpha: 0.06)
                                : const Color(0x0B0E1E32),
                            shape: StadiumBorder(
                              side: BorderSide(color: pillHairline, width: 0.5),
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

/// Pure, restrained modern Apple iOS 27 neutral translucent surface.
/// Uses flat neutral frosted fill and a uniform 0.5px whisper hairline border
/// with zero skeuomorphic top arcs, colored inner glows, or heavy drop shadows.
class _MiniAppsNeutralGlassCard extends StatelessWidget {
  const _MiniAppsNeutralGlassCard({
    required this.child,
    this.borderRadius = 20.0,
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
    final highContrast = MediaQuery.highContrastOf(context);
    final fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.04)!.withValues(alpha: 0.70)
            : Colors.white.withValues(alpha: 0.78));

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

/// Crisp, flat-translucent superellipse icon badge aligned with modern iOS 27
/// restrained glass styling (subtle tinted translucency + uniform 0.5px hairline).
class _MiniAppsFrostedIconBadge extends StatelessWidget {
  const _MiniAppsFrostedIconBadge({
    required this.icon,
    required this.accent,
    this.size = 38.0,
    this.radius = 11.5,
    this.iconSize = 18.0,
  });

  final IconData icon;
  final Color accent;
  final double size;
  final double radius;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = t.isDark ? Color.lerp(accent, Colors.white, 0.24)! : accent;
    final bg = t.isDark
        ? accent.withValues(alpha: 0.16)
        : accent.withValues(alpha: 0.10);
    final rim = t.isDark
        ? accent.withValues(alpha: 0.24)
        : accent.withValues(alpha: 0.16);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: rim, width: 0.5),
        ),
      ),
      child: Icon(icon, size: iconSize, color: fg),
    );
  }
}

/// Frameless Apple iOS 27 floating empty-state hero rendered directly on the
/// atmospheric canvas with zero enclosing box: 70dp neutral frosted superellipse
/// icon badge + crisp title + single-line subtitle + floating capsule actions.
class _MiniAppFramelessEmptyHero extends StatelessWidget {
  const _MiniAppFramelessEmptyHero({
    required this.tier,
    required this.title,
    required this.subtitle,
    required this.onCreate,
    required this.onImport,
  });

  final GrassBagGlassTier tier;
  final String title;
  final String subtitle;
  final VoidCallback onCreate;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = resolveAmbientGlassTier(context) == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final badgeFill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.075)
            : Colors.white.withValues(alpha: 0.80));
    final badgeBorder = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide(
            color: t.isDark
                ? Colors.white.withValues(alpha: 0.11)
                : const Color(0x180E1E32),
            width: 0.5,
          );
    final iconColor = t.isDark ? Color.lerp(t.primary, Colors.white, 0.22)! : t.primary;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 34),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              key: const ValueKey('miniapps-empty-hero-badge'),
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
              child: Icon(
                CupertinoIcons.cube_box,
                size: 30,
                color: iconColor,
              ),
            ),
            const SizedBox(height: 18),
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
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 270),
              child: Text(
                subtitle,
                textAlign: TextAlign.center,
                maxLines: 2,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.42,
                  color: t.text3,
                ),
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                GrassBagPrimaryGlassButton(
                  label: 'AI 创建',
                  icon: CupertinoIcons.sparkles,
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  tier: tier,
                  onTap: onCreate,
                ),
                GrassBagSecondaryGlassButton(
                  label: '导入安装包',
                  icon: CupertinoIcons.tray_arrow_down,
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  tier: tier,
                  onTap: onImport,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Pure alpha [ShaderMask] fading horizontal scroll overflow at the trailing edge.
class _MiniAppsEdgeFadeMask extends StatelessWidget {
  const _MiniAppsEdgeFadeMask({required this.child});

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
