import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';

/// Native Mini-Apps & Custom Native App Center powered by GrassBag's UI Adapter Layer.
///
/// Users can launch built-in showcase Mini-Apps, author & live-preview custom native apps
/// in the Studio Editor, paste AI-generated `GbUiProtocol v1` JSON from clipboard, or ask
/// GrassBag AI to generate a brand-new native Mini-App in 1 click.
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

  @override
  void initState() {
    super.initState();
    unawaited(_registry.ensureLoaded());
  }

  void _launchApp(GbMiniAppPackage pkg) {
    Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => GbMiniAppHostRunner(
          package: pkg,
          onOpenHostSettings: widget.onOpenHostSettings,
          onEditSchema: () => _openEditor(pkg, replaceCurrent: false),
        ),
      ),
    );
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
      ctrl.showToast('剪贴板为空，请先复制小程序 JSON 配置', tone: ToastTone.info);
      return;
    }
    final res = await _registry.importFromJson(raw);
    if (!mounted) return;
    if (!res.ok || res.package == null) {
      ctrl.showToast(res.errors.firstOrNull ?? 'JSON 校验失败', tone: ToastTone.error);
      return;
    }
    ctrl.showToast('已导入并安装「${res.package!.name}」', tone: ToastTone.ok);
    _launchApp(res.package!);
  }

  Future<void> _showAiBuilderSheet() async {
    final ideaCtrl = TextEditingController();
    final appCtrl = ref.read(appProvider.notifier);
    final connected = ref.read(appProvider).connectionPhase == ConnectionPhase.connected;

    await showGrassBagSheet<void>(
      context,
      title: '用 AI 构建原生小程序',
      subtitle: '描述你想要的原生工具或应用，一键生成 GbUiProtocol v1 协议配置',
      icon: CupertinoIcons.sparkles,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagSheetSection(
              padding: const EdgeInsets.all(14),
              children: [
                GrassBagTextField(
                  controller: ideaCtrl,
                  autofocus: true,
                  placeholder: '例如：帮我做一个带计时滑块和打卡列表的番茄钟习惯追踪器...',
                  maxLines: 4,
                  minLines: 3,
                ),
                const SizedBox(height: 10),
                Text(
                  '提示：AI 生成代码块后，点击复制再回到此处点击「从剪贴板导入」即可立即作为原生小程序运行。',
                  style: TextStyle(fontSize: 12, height: 1.45, color: t.text3),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '复制生成提示词',
                    icon: CupertinoIcons.doc_on_doc,
                    height: 42,
                    tier: tier,
                    onTap: () async {
                      final prompt = GbMiniAppRegistry.buildAiMiniAppGeneratorPrompt(ideaCtrl.text);
                      await Clipboard.setData(ClipboardData(text: prompt));
                      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                      appCtrl.showToast('已复制 AI 构建提示词', tone: ToastTone.ok);
                    },
                  ),
                ),
                if (connected) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: '发送给 DSH 生成',
                      icon: CupertinoIcons.paperplane_fill,
                      height: 42,
                      tier: tier,
                      onTap: () {
                        final prompt = GbMiniAppRegistry.buildAiMiniAppGeneratorPrompt(ideaCtrl.text);
                        Navigator.of(sheetCtx).pop();
                        unawaited(appCtrl.sendPrompt(prompt));
                        appCtrl.showToast('已发送构建请求到对话', tone: ToastTone.ok);
                        if (mounted) {
                          Navigator.of(context).popUntil((r) => r.isFirst);
                        }
                      },
                    ),
                  ),
                ],
              ],
            ),
          ],
        );
      },
    );
    ideaCtrl.dispose();
  }

  Future<void> _showAppMenu(GbMiniAppPackage pkg) async {
    final appCtrl = ref.read(appProvider.notifier);
    await showGrassBagSheet<void>(
      context,
      title: pkg.name,
      subtitle: pkg.builtIn ? '官方内置示例 · v${pkg.version}' : '自定义小程序 · id: ${pkg.id}',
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
              title: const Text('立即运行'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _launchApp(pkg);
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.pencil,
                color: t.dusk,
                size: 32,
                iconSize: 15,
              ),
              title: Text(pkg.builtIn ? '在工坊中编辑（存为自定义）' : '在工坊中编辑源码'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _openEditor(pkg);
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.doc_on_doc,
                color: t.ok,
                size: 32,
                iconSize: 15,
              ),
              title: const Text('复制小程序 JSON'),
              subtitle: const Text('便于分享、版本管理或交给 AI 二次迭代'),
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: pkg.toPrettyJson()));
                if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                appCtrl.showToast('已复制「${pkg.name}」的 JSON 配置', tone: ToastTone.ok);
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.plus_square_on_square,
                color: t.warn,
                size: 32,
                iconSize: 15,
              ),
              title: const Text('创建副本并定制'),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                final copy = await _registry.duplicateApp(pkg);
                if (mounted) {
                  appCtrl.showToast('已创建副本「${copy.name}」', tone: ToastTone.ok);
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
                    message: '删除后该自定义小程序及其本地保存状态将被清除。',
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
        final customApps = _registry.customApps;
        final builtInApps = _registry.builtInApps;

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
                            maxWidth: isWide ? 820.0 : double.infinity,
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
                                                      'GrassBag 原生小程序工坊',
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
                                                    label: 'UI 转接层 v$kGbUiProtocolVersion',
                                                    tone: GbSemanticTone.accent,
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                '基于 GrassBag 统一声明式 UI 转接层，离线与联机都能运行你或 AI 构建的原生交互应用。',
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
                                          label: '新建可视化源码',
                                          icon: CupertinoIcons.plus,
                                          height: 38,
                                          tier: tier,
                                          onTap: () => _openEditor(createBlankMiniAppTemplate()),
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '从剪贴板导入',
                                          icon: CupertinoIcons.doc_on_clipboard,
                                          height: 38,
                                          tier: tier,
                                          onTap: _importFromClipboard,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),

                              if (customApps.isNotEmpty) ...[
                                const SizedBox(height: 20),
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

                              const SizedBox(height: 20),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                child: Text(
                                  '内置官方示例小程序（可一键运行或二次定制）',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.text3,
                                  ),
                                ),
                              ),
                              buildAppGrid(builtInApps),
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
                      subtitle: '${customApps.length + builtInApps.length} 个原生应用',
                      tier: tier,
                      scrollProgressListenable: scrollProgress,
                      onBack: () => Navigator.of(ctx).pop(),
                      trailing: GrassBagGlassCircleButton(
                        icon: CupertinoIcons.plus,
                        tooltip: '新建自定义小程序',
                        tier: tier,
                        useOwnLayer: false,
                        onTap: () => _openEditor(createBlankMiniAppTemplate()),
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
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: ShapeDecoration(
                    color: package.builtIn ? t.fill2 : t.primarySoft,
                    shape: const StadiumBorder(),
                  ),
                  child: Text(
                    package.builtIn ? '官方示例' : '自定义',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: package.builtIn ? t.text3 : t.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onMore,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      CupertinoIcons.ellipsis_circle,
                      size: 18,
                      color: t.text3,
                    ),
                  ),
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
              package.subtitle.isNotEmpty ? package.subtitle : '自定义声明式原生小程序',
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

/// Live Mini-App Studio Editor: real-time JSON schema validation + instant live interactive
/// preview rendered directly by GrassBag's UI Adapter Layer (`GbMiniAppHostRunner`).
class MiniAppEditorPage extends ConsumerStatefulWidget {
  const MiniAppEditorPage({
    super.key,
    required this.initialPackage,
    this.onOpenHostSettings,
  });

  final GbMiniAppPackage initialPackage;
  final VoidCallback? onOpenHostSettings;

  @override
  ConsumerState<MiniAppEditorPage> createState() => _MiniAppEditorPageState();
}

class _MiniAppEditorPageState extends ConsumerState<MiniAppEditorPage> {
  late final TextEditingController _jsonCtrl;
  late GbMiniAppPackage _previewPkg;
  List<String> _errors = const [];
  int _mobileTab = 0; // 0 = Live Preview, 1 = JSON Source

  @override
  void initState() {
    super.initState();
    // If editing a built-in showcase app, assign a custom id automatically so users never clobber built-in defaults unintentionally.
    final editable = widget.initialPackage.builtIn
        ? widget.initialPackage.copyWith(
            id: '${widget.initialPackage.id}-custom',
            name: '${widget.initialPackage.name}（定制版）',
            author: '我',
            builtIn: false,
          )
        : widget.initialPackage;
    _previewPkg = editable;
    _jsonCtrl = TextEditingController(text: editable.toPrettyJson());
  }

  @override
  void dispose() {
    _jsonCtrl.dispose();
    super.dispose();
  }

  void _onJsonChanged(String raw) {
    final res = GbMiniAppValidationResult.parseAndValidateJson(raw);
    setState(() {
      if (res.ok && res.package != null) {
        _previewPkg = res.package!;
        _errors = const [];
      } else {
        _errors = res.errors;
      }
    });
  }

  Future<void> _saveAndClose() async {
    final res = GbMiniAppValidationResult.parseAndValidateJson(_jsonCtrl.text);
    if (!res.ok || res.package == null) {
      setState(() => _errors = res.errors);
      ref
          .read(appProvider.notifier)
          .showToast(res.errors.firstOrNull ?? '请先修复 JSON 配置错误', tone: ToastTone.error);
      return;
    }
    await GbMiniAppRegistry.instance.upsertCustomApp(res.package!);
    if (mounted) {
      Navigator.of(context).pop(res.package!);
    }
  }

  Future<void> _pasteJson() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) return;
    _jsonCtrl.text = raw;
    _onJsonChanged(raw);
  }

  @override
  Widget build(BuildContext context) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isSplit = metrics.size.width >= 860.0;

    final editorPane = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_errors.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.error,
              icon: CupertinoIcons.exclamationmark_triangle_fill,
              title: 'Schema 校验未通过',
              message: _errors.join('\n'),
              borderRadius: 16,
              padding: const EdgeInsets.all(11),
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.ok,
              icon: CupertinoIcons.checkmark_seal_fill,
              title: 'Schema 校验通过 · 实时渲染中',
              message: 'id: ${_previewPkg.id} · ${_previewPkg.pages.length} 个页面',
              borderRadius: 16,
              padding: const EdgeInsets.all(11),
            ),
          ),
        Row(
          children: [
            GrassBagSecondaryGlassButton(
              label: '粘贴 JSON',
              icon: CupertinoIcons.doc_on_clipboard,
              height: 34,
              tier: tier,
              onTap: _pasteJson,
            ),
            const SizedBox(width: 8),
            GrassBagSecondaryGlassButton(
              label: '格式化',
              icon: CupertinoIcons.text_alignleft,
              height: 34,
              tier: tier,
              onTap: () {
                if (_errors.isEmpty) {
                  _jsonCtrl.text = _previewPkg.toPrettyJson();
                }
              },
            ),
          ],
        ),
        const SizedBox(height: 10),
        GrassBagCard(
          borderRadius: 18,
          padding: const EdgeInsets.all(12),
          child: TextField(
            controller: _jsonCtrl,
            onChanged: _onJsonChanged,
            maxLines: isSplit ? 28 : 20,
            minLines: 14,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.45,
              fontFamily: 'SF Mono',
              fontFamilyFallback: const ['Menlo', 'monospace'],
              color: t.text,
            ),
            decoration: const InputDecoration.collapsed(
              hintText: '在此编辑 GbUiProtocol v1 JSON...',
            ),
          ),
        ),
      ],
    );

    final previewPane = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Row(
            children: [
              Text(
                '实时原生预览（Impeller UI 转接层）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.text3,
                ),
              ),
              const Spacer(),
              GrassBagUiAdapter.of(context).buildBadge(
                context,
                label: _previewPkg.name,
                tone: GbSemanticTone.accent,
              ),
            ],
          ),
        ),
        GbMiniAppHostRunner(
          key: ValueKey('preview-${_previewPkg.id}'),
          package: _previewPkg,
          embedded: true,
          onOpenHostSettings: widget.onOpenHostSettings,
        ),
      ],
    );

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (scrollCtx, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: isSplit
                    ? Padding(
                        padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 20 + botPad),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              flex: 5,
                              child: SingleChildScrollView(
                                physics: const BouncingScrollPhysics(),
                                child: editorPane,
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              flex: 6,
                              child: SingleChildScrollView(
                                physics: const BouncingScrollPhysics(),
                                child: previewPane,
                              ),
                            ),
                          ],
                        ),
                      )
                    : SingleChildScrollView(
                        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        padding: EdgeInsets.fromLTRB(16, topPad + 78, 16, 44 + botPad),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            GrassBagSegmentedControl(
                              labels: const ['实时原生预览', 'JSON 源码'],
                              selectedIndex: _mobileTab,
                              tier: tier,
                              onSelected: (i) => setState(() => _mobileTab = i),
                            ),
                            const SizedBox(height: 14),
                            if (_mobileTab == 0) previewPane else editorPane,
                          ],
                        ),
                      ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '小程序实时工坊',
                  subtitle: _previewPkg.name,
                  tier: tier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(scrollCtx).pop(),
                  trailing: GrassBagGlassPillButton(
                    tier: tier,
                    height: 38,
                    useOwnLayer: false,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    onTap: _saveAndClose,
                    child: Text(
                      '保存安装',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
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
}
