import 'dart:async';
import 'dart:convert';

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
    unawaited(GbMiniAppPermissionManager.instance.ensureLoaded());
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
      ctrl.showToast('剪贴板为空，请先复制 .tsx 脚本、JSON 配置或 scripting:// 链接', tone: ToastTone.info);
      return;
    }
    final res = await _registry.importSmartText(raw);
    if (!mounted) return;
    if (!res.ok || res.package == null) {
      ctrl.showToast(res.errors.firstOrNull ?? '导入校验失败', tone: ToastTone.error);
      return;
    }
    final fmtLabel = switch (res.sourceFormat) {
      'scripting_archive' => '.scripting 包',
      'scripting_tsx' => 'Scripting TSX',
      'scripting_url' => '远程脚本',
      _ => 'JSON 小程序',
    };
    ctrl.showToast('已导入 $fmtLabel「${res.package!.name}」', tone: ToastTone.ok);
    _launchApp(res.package!);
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
    final res = await _registry.importArchiveBytes(
      picked.bytes,
      fileName: picked.name,
    );
    if (!mounted) return;
    if (!res.ok || res.package == null) {
      ctrl.showToast(res.errors.firstOrNull ?? '无法解析所选脚本包', tone: ToastTone.error);
      return;
    }
    ctrl.showToast('已导入文件「${res.package!.name}」', tone: ToastTone.ok);
    _launchApp(res.package!);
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
              subtitle: const Text('兼容 iOS Scripting 语法 · React Hooks · 多文件模块 · 全权限桥接'),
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
    final ideaCtrl = TextEditingController();
    final appCtrl = ref.read(appProvider.notifier);
    final connected = ref.read(appProvider).connectionPhase == ConnectionPhase.connected;
    var modeIndex = 0; // 0 = Scripting TSX, 1 = 声明式 JSON

    await showGrassBagSheet<void>(
      context,
      title: '用 AI 构建原生小程序',
      subtitle: '描述需求，一键生成 Scripting TSX 或 GbUiProtocol v2 原生应用',
      icon: CupertinoIcons.sparkles,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final preferScripting = modeIndex == 0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagSegmentedControl(
                  labels: const ['Scripting TSX（推荐）', '声明式 JSON'],
                  selectedIndex: modeIndex,
                  tier: tier,
                  onSelected: (i) => setSheetState(() => modeIndex = i),
                ),
                const SizedBox(height: 10),
                GrassBagSheetSection(
                  padding: const EdgeInsets.all(14),
                  children: [
                    GrassBagTextField(
                      controller: ideaCtrl,
                      autofocus: true,
                      placeholder: '例如：帮我做一个带图表、二维码与语音播报的番茄钟习惯追踪器…',
                      maxLines: 4,
                      minLines: 3,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      preferScripting
                          ? '提示：AI 输出 TSX 代码块后，复制再点「从剪贴板导入」即可运行，支持所有 Scripting API 与 GrassBag AI/权限扩展。'
                          : '提示：AI 输出 JSON 代码块后，复制再点「从剪贴板导入」即可立即作为原生小程序运行。',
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
                          final prompt = GbMiniAppRegistry.buildAiMiniAppGeneratorPrompt(
                            ideaCtrl.text,
                            preferScripting: preferScripting,
                          );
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
                            final prompt = GbMiniAppRegistry.buildAiMiniAppGeneratorPrompt(
                              ideaCtrl.text,
                              preferScripting: preferScripting,
                            );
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
      },
    );
    ideaCtrl.dispose();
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
              title: const Text('立即运行'),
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
                icon: CupertinoIcons.pencil,
                color: t.dusk,
                size: 32,
                iconSize: 15,
              ),
              title: Text(pkg.builtIn ? '在工坊中编辑（存为自定义）' : '在工坊中编辑源码'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                unawaited(_openEditor(pkg));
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
                  final bytes = ScriptingPackageImporter.exportAsScriptingZipBytes(pkg);
                  final shared = await GrassBagNativeBridge.instance.shareFileBytes(
                    bytes: bytes,
                    filename: '${pkg.id}.scripting',
                    mimeType: 'application/zip',
                  );
                  if (!shared) {
                    await Clipboard.setData(ClipboardData(text: pkg.entrySource));
                    appCtrl.showToast('当前平台不支持文件分享面板，已复制入口 TSX 源码到剪贴板', tone: ToastTone.info);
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
              title: Text(pkg.isScripting ? '复制入口 TSX 源码' : '复制小程序 JSON'),
              subtitle: const Text('便于分享、版本管理或交给 AI 二次迭代'),
              onTap: () async {
                final text = pkg.isScripting ? pkg.entrySource : pkg.toPrettyJson();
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
                                                    label: 'Scripting + UI v$kGbUiProtocolVersion',
                                                    tone: GbSemanticTone.accent,
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                '原生支持 iOS Scripting TSX / .scripting 包导入、全量权限桥接与 GrassBag AI/主机/设备扩展能力。',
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
                                          label: '导入 .scripting / .tsx',
                                          icon: CupertinoIcons.folder_badge_plus,
                                          height: 38,
                                          tier: tier,
                                          onTap: _importFromFile,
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
                const Spacer(),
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
                if (permCount > 0) ...[
                  const SizedBox(width: 4),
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

/// Multi-File Mini-App Studio IDE:
/// - For Scripting TSX apps: multi-file tab editor (`index.tsx`, `utils.ts`, `script.json`, `+ 文件`),
///   live AST syntax checking, quick API snippet bar, hot-reload preview, live console & permissions!
/// - For Declarative JSON apps: live JSON schema validator & instant interactive Impeller preview!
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
  late final TextEditingController _codeCtrl;
  late GbMiniAppPackage _previewPkg;
  late Map<String, String> _files;
  late String _activeFile;
  List<String> _errors = const [];
  List<ScriptingConsoleEntry> _consoleLogs = const [];
  int _mobileTab = 0; // 0 = Live Preview, 1 = Source Code, 2 = Console (scripting)

  static const List<({String label, String code})> _apiSnippets = [
    (label: 'useState', code: '\nconst [val, setVal] = useState<number>(0);\n'),
    (label: 'Section', code: '\n<Section header="新分组">\n  <Text>内容</Text>\n</Section>\n'),
    (label: 'Dialog', code: '\nconst ans = await Dialog.prompt({ title: "输入", placeholder: "…" });\n'),
    (label: 'Storage', code: '\nStorage.set("key", val);\n'),
    (label: 'Crypto', code: '\nconst hash = Crypto.sha256("grassbag");\n'),
    (label: 'QrCode', code: '\n<QrCode data="https://grassbag.dev" size={160} />\n'),
    (label: 'Chart', code: '\n<Chart title="统计" kind="bar"><BarMark x="A" y={40} /><BarMark x="B" y={80} /></Chart>\n'),
    (label: 'GrassBag.ai', code: '\nawait GrassBag.ai.sendToChat("请帮我分析当前工作区");\n'),
    (label: 'GrassBag.phone', code: '\nconst perms = await GrassBag.phone.getPermissions();\n'),
  ];

  bool get _isScripting => _previewPkg.isScripting;

  @override
  void initState() {
    super.initState();
    final editable = widget.initialPackage.builtIn
        ? widget.initialPackage.copyWith(
            id: '${widget.initialPackage.id}-custom',
            name: '${widget.initialPackage.name}（定制版）',
            author: '我',
            builtIn: false,
          )
        : widget.initialPackage;
    _previewPkg = editable;
    if (editable.isScripting) {
      _files = Map<String, String>.from(editable.files);
      if (!_files.containsKey(editable.entryFile)) {
        _files[editable.entryFile] = '';
      }
      if (!_files.keys.any((k) => k.toLowerCase() == 'script.json')) {
        _files['script.json'] = const JsonEncoder.withIndent('  ')
            .convert(ScriptingPackageImporter.buildScriptJson(editable));
      }
      _activeFile = editable.entryFile;
      _codeCtrl = TextEditingController(text: _files[_activeFile] ?? '');
    } else {
      _files = const <String, String>{};
      _activeFile = 'schema.json';
      _codeCtrl = TextEditingController(text: editable.toPrettyJson());
    }
  }

  @override
  void dispose() {
    _codeCtrl.dispose();
    super.dispose();
  }

  void _selectFile(String fileName) {
    if (_activeFile == fileName) return;
    _files[_activeFile] = _codeCtrl.text;
    setState(() {
      _activeFile = fileName;
      _codeCtrl.text = _files[fileName] ?? '';
    });
  }

  Future<void> _addNewFile() async {
    final nameCtrl = TextEditingController(text: 'helper.ts');
    final created = await showGrassBagSheet<String?>(
      context,
      title: '新建模块文件',
      subtitle: '支持 .tsx / .ts / .jsx / .js / .json 相对路径 import',
      icon: CupertinoIcons.doc_text,
      bodyBuilder: (sheetCtx) {
        final tier = ref.read(appProvider).glassTier;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagSheetSection(
              padding: const EdgeInsets.all(12),
              children: [
                GrassBagTextField(
                  controller: nameCtrl,
                  autofocus: true,
                  placeholder: '例如：components/Row.tsx 或 utils.ts',
                ),
              ],
            ),
            const SizedBox(height: 12),
            GrassBagPrimaryGlassButton(
              label: '创建文件',
              height: 40,
              tier: tier,
              onTap: () => Navigator.of(sheetCtx).pop(nameCtrl.text.trim()),
            ),
          ],
        );
      },
    );
    nameCtrl.dispose();
    if (created == null || created.isEmpty || !mounted) return;
    final clean = created.replaceFirst(RegExp(r'^/+'), '');
    if (_files.containsKey(clean)) {
      _selectFile(clean);
      return;
    }
    _files[_activeFile] = _codeCtrl.text;
    final starter = clean.endsWith('.json')
        ? '{\n  "key": "value"\n}\n'
        : 'export function helper(): string {\n  return "ok";\n}\n';
    setState(() {
      _files[clean] = starter;
      _activeFile = clean;
      _codeCtrl.text = starter;
    });
    _validateAndApplyScripting();
  }

  void _insertSnippet(String snippet) {
    final text = _codeCtrl.text;
    final sel = _codeCtrl.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final next = text.replaceRange(start, end, snippet);
    _codeCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + snippet.length),
    );
    _onCodeChanged(next);
  }

  void _onCodeChanged(String raw) {
    if (_isScripting) {
      _files[_activeFile] = raw;
      _validateAndApplyScripting();
    } else {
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
  }

  void _validateAndApplyScripting() {
    final errs = <String>[];
    var nextName = _previewPkg.name;
    var nextSub = _previewPkg.subtitle;
    var nextIcon = _previewPkg.icon;
    var nextAccent = _previewPkg.accent;
    var nextMeta = _previewPkg.scriptingMeta;

    for (final entry in _files.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'script.json') {
        try {
          final decoded = jsonDecode(entry.value);
          if (decoded is Map) {
            nextMeta = Map<String, dynamic>.from(decoded);
            if (decoded['name']?.toString().trim().isNotEmpty == true) {
              nextName = decoded['name'].toString().trim();
            }
            if (decoded['description']?.toString().trim().isNotEmpty == true) {
              nextSub = decoded['description'].toString().trim();
            }
            if (decoded['icon']?.toString().trim().isNotEmpty == true) {
              nextIcon = decoded['icon'].toString().trim();
            }
            if (decoded['color']?.toString().trim().isNotEmpty == true) {
              nextAccent = decoded['color'].toString().trim();
            }
          }
        } catch (e) {
          errs.add('script.json: JSON 格式错误 ($e)');
        }
      } else if (lower.endsWith('.tsx') ||
          lower.endsWith('.ts') ||
          lower.endsWith('.jsx') ||
          lower.endsWith('.js')) {
        try {
          ScriptingParser.parse(entry.value);
        } on ScriptingSyntaxError catch (e) {
          errs.add('${entry.key}: $e');
        } catch (e) {
          errs.add('${entry.key}: $e');
        }
      }
    }

    setState(() {
      _errors = errs;
      if (errs.isEmpty) {
        final draft = _previewPkg.copyWith(
          name: nextName,
          subtitle: nextSub,
          icon: nextIcon,
          accent: nextAccent,
          files: Map<String, String>.from(_files),
          scriptingMeta: nextMeta,
        );
        final perms = GbMiniAppPermissionManager.detectPermissions(draft)
            .map((p) => p.id)
            .toList(growable: false);
        _previewPkg = draft.copyWith(permissions: perms);
      }
    });
  }

  Future<void> _saveAndClose() async {
    if (_isScripting) {
      _files[_activeFile] = _codeCtrl.text;
      _validateAndApplyScripting();
      if (_errors.isNotEmpty) {
        ref
            .read(appProvider.notifier)
            .showToast(_errors.first, tone: ToastTone.error);
        return;
      }
      await GbMiniAppRegistry.instance.upsertCustomApp(_previewPkg);
      if (mounted) Navigator.of(context).pop(_previewPkg);
      return;
    }

    final res = GbMiniAppValidationResult.parseAndValidateJson(_codeCtrl.text);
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

  Future<void> _pasteSource() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) return;
    _codeCtrl.text = raw;
    _onCodeChanged(raw);
  }

  @override
  Widget build(BuildContext context) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isSplit = metrics.size.width >= 860.0;

    final fileKeys = _isScripting ? _files.keys.toList(growable: false) : const <String>[];

    final editorPane = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_errors.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.error,
              icon: CupertinoIcons.exclamationmark_triangle_fill,
              title: _isScripting ? 'Scripting 语法校验未通过' : 'Schema 校验未通过',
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
              title: _isScripting ? 'TSX AST 校验通过 · 热更新运行中' : 'Schema 校验通过 · 实时渲染中',
              message: _isScripting
                  ? 'id: ${_previewPkg.id} · ${_files.length} 个文件 · ${_previewPkg.permissions.length} 项权限'
                  : 'id: ${_previewPkg.id} · ${_previewPkg.pages.length} 个页面',
              borderRadius: 16,
              padding: const EdgeInsets.all(11),
            ),
          ),

        if (_isScripting) ...[
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (final f in fileKeys) ...[
                  GestureDetector(
                    onTap: () => _selectFile(f),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                      decoration: ShapeDecoration(
                        color: f == _activeFile ? t.primary : t.fill2,
                        shape: const StadiumBorder(),
                      ),
                      child: Text(
                        f,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: f == _activeFile ? Colors.white : t.text2,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                GestureDetector(
                  onTap: _addNewFile,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: ShapeDecoration(
                      color: t.primarySoft,
                      shape: const StadiumBorder(),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.plus, size: 12, color: t.primary),
                        const SizedBox(width: 3),
                        Text(
                          '新建文件',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: t.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],

        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            GrassBagSecondaryGlassButton(
              label: _isScripting ? '粘贴源码' : '粘贴 JSON',
              icon: CupertinoIcons.doc_on_clipboard,
              height: 34,
              tier: tier,
              onTap: _pasteSource,
            ),
            if (!_isScripting)
              GrassBagSecondaryGlassButton(
                label: '格式化',
                icon: CupertinoIcons.text_alignleft,
                height: 34,
                tier: tier,
                onTap: () {
                  if (_errors.isEmpty) {
                    _codeCtrl.text = _previewPkg.toPrettyJson();
                  }
                },
              ),
            GrassBagSecondaryGlassButton(
              label: '权限设置',
              icon: CupertinoIcons.lock_shield,
              height: 34,
              tier: tier,
              onTap: () => unawaited(
                showMiniAppPermissionsSheet(context, _previewPkg, tier: tier),
              ),
            ),
          ],
        ),

        if (_isScripting && _activeFile != 'script.json') ...[
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (final snip in _apiSnippets) ...[
                  GestureDetector(
                    onTap: () => _insertSnippet(snip.code),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      decoration: ShapeDecoration(
                        color: t.fill1,
                        shape: StadiumBorder(side: BorderSide(color: t.sep, width: 0.7)),
                      ),
                      child: Text(
                        '+ ${snip.label}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'SF Mono',
                          color: t.text2,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
        ],

        const SizedBox(height: 10),
        GrassBagCard(
          borderRadius: 18,
          padding: const EdgeInsets.all(12),
          child: TextField(
            controller: _codeCtrl,
            onChanged: _onCodeChanged,
            maxLines: isSplit ? 28 : 20,
            minLines: 14,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.45,
              fontFamily: 'SF Mono',
              fontFamilyFallback: const ['Menlo', 'monospace'],
              color: t.text,
            ),
            decoration: InputDecoration.collapsed(
              hintText: _isScripting
                  ? '在此编写 Scripting TSX / TypeScript 代码…'
                  : '在此编辑 GbUiProtocol v2 JSON…',
            ),
          ),
        ),
      ],
    );

    final consolePane = GrassBagCard(
      borderRadius: 18,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(CupertinoIcons.chevron_left_slash_chevron_right, size: 14, color: t.primary),
              const SizedBox(width: 6),
              Text(
                '控制台输出（${_consoleLogs.length}）',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: t.text),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_consoleLogs.isEmpty)
            Text(
              '暂无日志输出。脚本中调用 console.log / warn / error 将在此显示。',
              style: TextStyle(fontSize: 12, color: t.text3),
            )
          else
            for (final entry in _consoleLogs.reversed.take(30))
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '[${entry.level.toUpperCase()}] ${entry.message}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFamily: 'SF Mono',
                    color: entry.level == 'error'
                        ? t.err
                        : (entry.level == 'warn' ? t.warn : t.text2),
                  ),
                ),
              ),
        ],
      ),
    );

    final previewPane = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Row(
            children: [
              Text(
                _isScripting ? '实时原生预览（Scripting TSX 引擎）' : '实时原生预览（Impeller UI 转接层）',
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
          onConsoleChanged: _isScripting
              ? (logs) {
                  if (mounted) {
                    setState(() => _consoleLogs = logs);
                  }
                }
              : null,
        ),
        if (_isScripting && isSplit) ...[
          const SizedBox(height: 12),
          consolePane,
        ],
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
                              labels: _isScripting
                                  ? const ['实时预览', 'TSX 源码', '控制台']
                                  : const ['实时原生预览', 'JSON 源码'],
                              selectedIndex: _mobileTab.clamp(0, _isScripting ? 2 : 1),
                              tier: tier,
                              onSelected: (i) => setState(() => _mobileTab = i),
                            ),
                            const SizedBox(height: 14),
                            if (_mobileTab == 0)
                              previewPane
                            else if (_mobileTab == 1)
                              editorPane
                            else
                              consolePane,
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
