import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
  });

  final VoidCallback? onOpenHostSettings;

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

  void _launchApp(GbMiniAppPackage pkg) {
    if (pkg.isScripting && ScriptingPackageImporter.isExtensionOnly(pkg.entryFile)) {
      ref.read(appProvider.notifier).showToast('系统扩展仅支持查看和编辑源码', tone: ToastTone.info);
      unawaited(_openEditor(pkg));
      return;
    }
    Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => GbMiniAppHostRunner(
          package: pkg,
          onOpenHostSettings: widget.onOpenHostSettings,
          onEditSchema: () => _openEditor(pkg, replaceCurrent: false),
          onAiTune: (ctxPrompt) => _handOffMiniAppToMainChat(pkg, ctxPrompt),
        ),
      ),
    );
  }

  Future<void> _handOffMiniAppToMainChat(GbMiniAppPackage pkg, String ctxPrompt) async {
    if (pkg.importedCopy || ref.read(appProvider).isTemporaryChat) {
      ref
          .read(appProvider.notifier)
          .showToast('外部程序和临时聊天不自动分享源码，请手动选择想分享的片段', tone: ToastTone.info);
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
      title: '导入 iOS Scripting / 小程序包',
      subtitle: '支持官方 .scripting / .zip（单包或多脚本合集）、.tsx、scripting:// 与 GitHub 链接',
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
                      title: const Text('从剪贴板智能导入'),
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

  Future<void> _showCreatePickerSheet() async {
    await showGrassBagSheet<void>(
      context,
      title: '新建原生小程序',
      subtitle: '选择 Scripting TSX 脚本模式或声明式 JSON 模式',
      icon: CupertinoIcons.plus_app_fill,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return GrassBagSheetSection(
          dividerIndent: 52,
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.sparkles,
                color: t.primary,
                size: 34,
                iconSize: 17,
                filled: true,
              ),
              title: const Text('新建 Scripting TSX 小程序（推荐）'),
              subtitle: const Text('兼容 iOS Scripting 语法 · React Hooks · 多文件模块 · 权限按需申请'),
              showChevron: true,
              onTap: () {
                Navigator.of(sheetCtx).pop();
                unawaited(_openEditor(createBlankScriptingTemplate()));
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.cube_box,
                color: t.dusk,
                size: 34,
                iconSize: 17,
                filled: true,
              ),
              title: const Text('新建声明式 JSON 小程序'),
              subtitle: const Text('GbUiProtocol v2 零代码配置 · 多页状态机 · 表达式绑定'),
              showChevron: true,
              onTap: () {
                Navigator.of(sheetCtx).pop();
                unawaited(_openEditor(createBlankMiniAppTemplate()));
              },
            ),
          ],
        );
      },
    );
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
      subtitle: '写下想法，或选个例子。先试用，满意再保存。',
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
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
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
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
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
                          problem = '没有切换对话，需求还在。请检查当前连接或复制需求。';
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
      title: '小程序 AI 技能中心',
      subtitle: '让 GrassBag 主对话 AI 直接调用各小程序扩展能力完成任务',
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
                  GrassBagSheetSection(
                    padding: const EdgeInsets.all(14),
                    children: [
                      Text(
                        '还没有小程序技能。创建时开启「生成可供 AI 调用的技能」，保存后再在这里选择启用。',
                        style: TextStyle(fontSize: 12.5, height: 1.5, color: t.text2),
                      ),
                    ],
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
                        label: '同步全部技能到 DSH 主对话',
                        icon: CupertinoIcons.arrow_2_circlepath,
                        height: 40,
                        tier: tier,
                        onTap: () async {
                          final status = await appCtrl.checkMiniAppTools();
                          final ok = status.canInvoke;
                          appCtrl.showToast(
                            ok
                                ? '已同步 ${GbMiniAppSkillRegistry.instance.enabledSkills.length} 项小程序技能到 DSH（调用时需在设备确认）'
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
                  '已内置官方 Scripting 文档规范与 GrassBag 扩展组件 Skill。同步到本机 DSH 后，标准预设、小码酱与任何自定义预设均可直接在主对话通过 /skill:${GbMiniAppAiSkill.skillName} 与原生 miniapp_* 工具构建和修改小程序。',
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
                    label: '一键同步到本机 DSH',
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
              title: const Text('交给 DSH 主对话 AI 修改'),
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
        final builtInApps = _applyFilter(_registry.builtInApps);
        final totalCount = _registry.customApps.length + _registry.builtInApps.length;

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
                              // Architecture Hero Card
                              GrassBagCard(
                                borderRadius: 22,
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        GrassBagSquircleIcon(
                                          icon: CupertinoIcons.cube_box_fill,
                                          color: t.primary,
                                          size: 44,
                                          iconSize: 21,
                                          filled: true,
                                        ),
                                        const SizedBox(width: 13),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Flexible(
                                                    child: Text(
                                                      '小程序工坊',
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 16,
                                                        fontWeight: FontWeight.w700,
                                                        letterSpacing: -0.25,
                                                        color: t.text,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  GrassBagUiAdapter.of(ctx).buildBadge(
                                                    ctx,
                                                    label: 'Scripting',
                                                    tone: GbSemanticTone.accent,
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                '说说想做什么，或导入 .scripting 项目。保存前先检查依赖和权限。',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  height: 1.42,
                                                  color: t.text2,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 14),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        GrassBagPrimaryGlassButton(
                                          label: '用 AI 构建小程序',
                                          icon: CupertinoIcons.sparkles,
                                          height: 38,
                                          tier: tier,
                                          onTap: _showAiBuilderSheet,
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '导入 .scripting / 链接',
                                          icon: CupertinoIcons.tray_arrow_down_fill,
                                          height: 38,
                                          tier: tier,
                                          onTap: _showImportHubSheet,
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '新建 Scripting TSX',
                                          icon: CupertinoIcons.chevron_left_slash_chevron_right,
                                          height: 38,
                                          tier: tier,
                                          onTap: () => _openEditor(createBlankScriptingTemplate()),
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '从剪贴板导入',
                                          icon: CupertinoIcons.doc_on_clipboard,
                                          height: 38,
                                          tier: tier,
                                          onTap: _importFromClipboard,
                                        ),
                                        ListenableBuilder(
                                          listenable: GbMiniAppSkillRegistry.instance,
                                          builder: (_, __) {
                                            final cnt = GbMiniAppSkillRegistry.instance.enabledSkills.length;
                                            return GrassBagSecondaryGlassButton(
                                              label: cnt > 0 ? 'AI 技能中心 ($cnt)' : 'AI 技能中心',
                                              icon: CupertinoIcons.bolt_fill,
                                              height: 38,
                                              tier: tier,
                                              onTap: _showAiSkillsCenterSheet,
                                            );
                                          },
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '内置 AI Skill',
                                          icon: CupertinoIcons.book_fill,
                                          height: 38,
                                          tier: tier,
                                          onTap: _showBuiltInSkillSheet,
                                        ),
                                      ],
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

                              if (customApps.isNotEmpty) ...[
                                const SizedBox(height: 18),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                  child: Text(
                                    '我的自定义原生应用（${customApps.length}）',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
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
                                    '内置官方示例小程序（可一键运行、查权限或二次定制）',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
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
                      title: '小程序与应用工坊',
                      subtitle: '$totalCount 个原生应用 · 支持 .scripting 包',
                      tier: tier,
                      scrollProgressListenable: scrollProgress,
                      onBack: () => Navigator.of(ctx).pop(),
                      trailing: GrassBagGlassCircleButton(
                        icon: CupertinoIcons.plus,
                        tooltip: '新建自定义小程序',
                        tier: tier,
                        useOwnLayer: false,
                        onTap: _showCreatePickerSheet,
                      ),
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

    return GrassBagSpringTap(
      pressedScale: 0.97,
      haptic: true,
      onTap: onLaunch,
      child: GrassBagCard(
        borderRadius: 20,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                GrassBagSquircleIcon(
                  icon: GrassBagUiAdapter.resolveIcon(package.icon),
                  color: color,
                  size: 38,
                  iconSize: 18,
                  filled: true,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        decoration: ShapeDecoration(
                          color: package.isScripting
                              ? t.dusk.withValues(alpha: 0.14)
                              : (package.builtIn ? t.fill2 : t.primarySoft),
                          shape: const StadiumBorder(),
                        ),
                        child: Text(
                          package.isScripting
                              ? 'TSX'
                              : (package.builtIn ? '官方示例' : '自定义'),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: package.isScripting
                                ? t.dusk
                                : (package.builtIn ? t.text3 : t.primary),
                          ),
                        ),
                      ),
                      if (permCount > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          decoration: ShapeDecoration(
                            color: t.fill2,
                            shape: const StadiumBorder(),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.lock_shield, size: 10, color: t.text3),
                              const SizedBox(width: 2),
                              Text(
                                '$permCount',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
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
                  icon: Icon(CupertinoIcons.ellipsis_circle, size: 18, color: t.text3),
                ),
              ],
            ),
            const SizedBox(height: 11),
            Text(
              package.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: t.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              package.subtitle.isNotEmpty
                  ? package.subtitle
                  : (package.isScripting ? 'Scripting TSX 原生小程序' : '自定义声明式原生小程序'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: t.text2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-featured Multi-File Mini-App Studio IDE entry point.
///
/// Delegates to [MiniAppStudioIdePage] with hierarchical file/folder explorer,
/// multi-tab syntax-highlighted TS/TSX/JSON editor, Find & Replace, Diagnostics,
/// automated self-test, live Preview, and seamless DSH Main Chat collaboration.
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
