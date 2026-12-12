import 'dart:async';
import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';

/// Common entry for Files, external links, the hub picker and clipboard.
/// No evaluation, registry change or first launch on receipt.
Future<void> reviewIncomingMiniApp(
  BuildContext context,
  WidgetRef ref, {
  IncomingScriptingPayload? incoming,
  String? clipboard,
}) async {
  final ctrl = ref.read(appProvider.notifier);
  final registry = GbMiniAppRegistry.instance;
  final text = clipboard?.trim() ?? '';
  final isLink =
      incoming?.isUrl == true || RegExp(r'^(?:https?|scripting)://', caseSensitive: false).hasMatch(text);
  final ScriptingImportResult result;
  if (isLink) {
    final url = incoming?.uri ?? text;
    final sources = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(url);
    if (sources.isEmpty ||
        sources.length > 8 ||
        sources.any((s) => !ScriptingPackageImporter.acceptsDownload(s))) {
      ctrl.showToast('请选择 1 至 8 个 HTTPS 脚本直链，或从本地导入', tone: ToastTone.warn);
      return;
    }
    final hosts =
        sources.map((s) => Uri.parse(ScriptingPackageImporter.normalizeRemoteDownloadUrl(s)).host).toSet();
    final proceed = await showGrassBagConfirmDialog(
      context,
      title: '下载后先检查',
      message: '将从 ${hosts.join("、")} 获取 ${sources.length} 个文件。只下载可信来源的脚本，确认前不会安装或运行。',
      confirmLabel: '下载并检查',
    );
    if (!proceed || !context.mounted) return;
    result = await ScriptingPackageImporter.importFromUrl(url);
  } else if (incoming?.isFile == true) {
    result = await registry.reviewBytes(incoming!.bytes!, fileName: incoming.name);
  } else {
    result = await registry.reviewText(text);
  }
  if (!context.mounted) return;
  await showMiniAppReview(context, ref, result);
}

String _description(GbMiniAppPackage pkg) {
  if (!pkg.isScripting) return '声明式界面';
  if (ScriptingPackageImporter.isExtensionOnly(pkg.entryFile)) return '系统扩展 · 仅源码';
  if (pkg.entryFile == pkg.widgetFile) return '小组件 · 仅应用内预览';
  return '应用入口';
}

/// Shows all warnings, including rejected items in a partial collection.
/// Multi-package selection is opt-in, never "install and run the first".
Future<void> showMiniAppReview(
  BuildContext context,
  WidgetRef ref,
  ScriptingImportResult result,
) async {
  final ctrl = ref.read(appProvider.notifier);
  final tier = ref.read(appProvider).glassTier;
  final apps = result.allPackages;
  final valid = result.ok && apps.isNotEmpty;
  final selected = <int>{if (valid && apps.length == 1) 0};
  final issues = [...result.errors, ...result.warnings];
  final choice = await showGrassBagSheet<List<GbMiniAppPackage>>(
    context,
    title: valid ? '检查小程序' : '无法导入',
    subtitle: valid ? '还没有运行任何代码。确认后将作为独立副本保存。' : '请先按提示修正文件，原有项目不会改变。',
    icon: CupertinoIcons.shield_lefthalf_fill,
    expandable: true,
    bodyBuilder: (sheetCtx) {
      final t = GrassBagTokens.of(sheetCtx);
      return StatefulBuilder(
          builder: (ctx, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (apps.length > 1) Text('选择要保存的项目（${selected.length}/${apps.length}）'),
                  for (final (i, pkg) in apps.indexed) ...[
                    _PackageReview(
                        pkg: pkg,
                        selected: apps.length == 1 ? null : selected.contains(i),
                        onSelect: (on) => setState(() {
                              if (on) {
                                selected.add(i);
                              } else {
                                selected.remove(i);
                              }
                            })),
                    const SizedBox(height: 12),
                  ],
                  if (issues.isNotEmpty) ...[
                    Text(valid ? '兼容性提示（${issues.length}）' : '检查结果',
                        style: TextStyle(color: t.warn, fontWeight: FontWeight.w700)),
                    for (final issue in issues.take(16))
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: SelectableText(issue,
                            style: TextStyle(color: t.text2, fontSize: 13, height: 1.45)),
                      ),
                    if (issues.length > 16) Text('另有 ${issues.length - 16} 条提示，建议分批检查。'),
                    const SizedBox(height: 12),
                  ],
                  if (valid) ...[
                    Text('静态检查不能证明所有功能都可用。不会沿用旧项目数据或授权，AI 技能默认关闭。',
                        style: TextStyle(color: t.text2, height: 1.5, fontSize: 13)),
                    const SizedBox(height: 14),
                    GrassBagPrimaryGlassButton(
                      label: apps.length == 1 ? '保存副本，不运行' : '保存选中的 ${selected.length} 个副本',
                      tier: tier,
                      height: 46,
                      icon: CupertinoIcons.tray_arrow_down_fill,
                      onTap: selected.isEmpty
                          ? null
                          : () => Navigator.of(sheetCtx).pop([for (final i in selected) apps[i]]),
                    ),
                    const SizedBox(height: 8),
                  ],
                  GrassBagSecondaryGlassButton(
                    label: valid ? '取消导入' : '知道了',
                    tier: tier,
                    height: 44,
                    onTap: () => Navigator.of(sheetCtx).pop(),
                  ),
                ],
              ));
    },
  );
  if (choice == null || choice.isEmpty || !context.mounted) return;
  try {
    final installed = await GbMiniAppRegistry.instance.installReviewed(choice);
    if (context.mounted) {
      ctrl.showToast('已保存 ${installed.length} 个副本，可在小程序工坊查看', tone: ToastTone.ok);
    }
  } catch (_) {
    if (context.mounted) ctrl.showToast('未能保存，请检查存储空间后重试', tone: ToastTone.error);
  }
}

class _PackageReview extends StatelessWidget {
  const _PackageReview({required this.pkg, this.selected, this.onSelect});
  final GbMiniAppPackage pkg;
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final permissions = GbMiniAppPermissionManager.detectPermissions(pkg);
    final skills = GbMiniAppSkillSpec.extractFromPackage(pkg);
    final denied = permissions.where((p) => p.risk != GbPermissionRisk.low).toList();
    return Container(
      decoration:
          BoxDecoration(color: t.primary.withValues(alpha: .06), borderRadius: BorderRadius.circular(18)),
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
              child: Text(pkg.name,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.text, fontWeight: FontWeight.w700, fontSize: 17))),
          if (selected != null)
            Checkbox.adaptive(
                value: selected,
                onChanged: (v) => onSelect?.call(v ?? false),
                semanticLabel: '选择 ${pkg.name}'),
        ]),
        const SizedBox(height: 6),
        Text('${_description(pkg)} · ${pkg.files.length} 个文件', style: TextStyle(color: t.text2)),
        if (pkg.isScripting) Text(pkg.entryFile, style: TextStyle(color: t.text3, fontSize: 12)),
        const SizedBox(height: 12),
        Text('可能用到的权限', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
        const SizedBox(height: 4),
        Text(permissions.isEmpty ? '未识别到特殊权限' : permissions.map((p) => p.label).join('、'),
            style: TextStyle(color: denied.isEmpty ? t.text2 : t.warn, height: 1.45, fontSize: 13)),
        if (skills.isNotEmpty)
          Text('AI 技能：${skills.map((s) => s.name).take(6).join('、')}（未启用）',
              style: TextStyle(color: t.text2, fontSize: 13)),
      ]),
    );
  }
}

/// The bridge waits up to 135 s; the reviewer expires before that deadline. Removing
/// this exact route on timeout must never pop another dialog above it.
Future<bool> reviewMiniAppBuild(BuildContext context, WidgetRef ref, MiniAppBuildReview proposal) async {
  final tier = ref.read(appProvider).glassTier;
  final pkg = proposal.candidate;
  final oldPermissions = proposal.previous == null
      ? <GbMiniAppPermission>{}
      : GbMiniAppPermissionManager.detectPermissions(proposal.previous!).toSet();
  final added = GbMiniAppPermissionManager.detectPermissions(pkg).where((p) => !oldPermissions.contains(p));
  ModalRoute<dynamic>? route;
  final timeout = Timer(const Duration(seconds: 116), () {
    final target = route;
    if (target != null && target.isActive) target.navigator?.removeRoute(target);
  });
  try {
    return await showGrassBagSheet<bool>(context,
            title: proposal.previous == null ? '保存 AI 新项目？' : '应用 AI 修改？',
            subtitle: '离线自测通过，不代表真机功能已验证。未确认将保留原样。',
            icon: CupertinoIcons.sparkles,
            expandable: true, bodyBuilder: (ctx) {
          route = ModalRoute.of(ctx);
          final t = GrassBagTokens.of(ctx);
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _PackageReview(pkg: pkg),
            const SizedBox(height: 12),
            _ProposalTrial(package: pkg, tier: tier),
            const SizedBox(height: 12),
            Text('变更 ${proposal.changed.length} 个文件，删除 ${proposal.deleted.length} 个',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text)),
            if (added.isNotEmpty)
              Text('新增能力：${added.map((p) => p.label).join('、')}', style: TextStyle(color: t.warn)),
            for (final key in proposal.deleted) Text('删除：$key', style: TextStyle(color: t.warn)),
            for (final key in proposal.changed)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('${proposal.previous?.files.containsKey(key) == true ? '修改' : '新增'}：$key',
                    style: TextStyle(fontSize: 14, color: t.text)),
                children: [
                  for (final version in [('原始', proposal.previous?.files[key]), ('候选', pkg.files[key])])
                    if (version.$2 != null)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText('${version.$1}：\n${_sourcePreview(version.$2!)}',
                              style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text2))),
                ],
              ),
            if (proposal.report.checks.any((c) => c.isWarn))
              Text(proposal.report.checks.where((c) => c.isWarn).take(4).map((c) => c.detail).join('\n'),
                  style: TextStyle(color: t.warn)),
            const SizedBox(height: 8),
            Text('只保存文件，不会启动脚本或启用 AI 技能。请在两分钟内确认。',
                style: TextStyle(color: t.text2, height: 1.45, fontSize: 13)),
            const SizedBox(height: 14),
            GrassBagPrimaryGlassButton(
                label: '确认保存', tier: tier, height: 46, onTap: () => Navigator.of(ctx).pop(true)),
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
                label: '暂不保存', tier: tier, height: 44, onTap: () => Navigator.of(ctx).pop(false)),
          ]);
        }) ??
        false;
  } finally {
    timeout.cancel();
  }
}

String _sourcePreview(String value) => value.startsWith('data:')
    ? '[二进制资源]'
    : value.length <= 4096
        ? value
        : '${value.substring(0, 4096)}\n…（仅显示前 4096 个字符）';

/// Starts only after a user tap. Run the real interpreter, but with the same
/// isolated, non-persistent bindings as automated validation; never mount the
/// normal host, which can hydrate existing project data and has live services.
class _ProposalTrial extends StatefulWidget {
  const _ProposalTrial({required this.package, required this.tier});
  final GbMiniAppPackage package;
  final GrassBagGlassTier tier;

  @override
  State<_ProposalTrial> createState() => _ProposalTrialState();
}

class _ProposalTrialState extends State<_ProposalTrial> {
  MiniAppHostBridge? _bridge;
  ScriptingEngine? _engine;
  bool _ready = false;
  String? _error;

  Future<void> _start() async {
    if (_engine != null) return;
    final pkg = widget.package;
    final bridge = _bridge = MiniAppHostBridge(package: pkg, validationOnly: true, persistKv: false);
    final engine = _engine = ScriptingEngine(
      files: pkg.files,
      entryFile: pkg.entryFile,
      hostBindingsBuilder: bridge.buildBindings,
      restrictedPreview: true,
    );
    setState(() {});
    try {
      await engine.start().timeout(const Duration(seconds: 5));
      if (!mounted || !identical(engine, _engine)) return;
      setState(() => _ready = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(engine, _engine)) return;
        unawaited(Scrollable.ensureVisible(context,
            alignment: 0.06,
            duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 220),
            curve: Curves.easeOut));
      });
    } catch (_) {
      if (mounted && identical(engine, _engine)) setState(() => _error = '试用失败。可以取消并让 AI 调整。');
    }
  }

  void _stop() {
    _engine?.dispose();
    _engine = null;
    _bridge?.dispose();
    _bridge = null;
    _error = null;
    _ready = false;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final engine = _engine;
    final t = GrassBagTokens.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      GrassBagSecondaryGlassButton(
        label: engine == null ? '试用草稿' : '结束试用',
        icon: engine == null ? CupertinoIcons.play_fill : CupertinoIcons.stop_fill,
        tier: widget.tier,
        height: 44,
        onTap: () {
          if (engine == null) {
            unawaited(_start());
          } else {
            setState(_stop);
          }
        },
      ),
      if (engine != null) ...[
        const SizedBox(height: 8),
        Text('未保存 · 试用数据将在关闭后清空。联网、外部操作和部分组件不可用。',
            style: TextStyle(color: t.text2, fontSize: 12, height: 1.4)),
        const SizedBox(height: 8),
        Container(
          height: 260,
          clipBehavior: Clip.antiAlias,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: t.fill1, borderRadius: BorderRadius.circular(16)),
          child: ListenableBuilder(
            listenable: engine,
            builder: (context, _) {
              if (_error != null) return Text(_error!);
              if (!_ready) return const Center(child: CupertinoActivityIndicator());
              final tree = engine.renderResolvedTree();
              if (tree == null || engine.lastError != null) {
                return const Center(child: Text('无法试用此页面，请让 AI 检查后再保存。'));
              }
              final view = ScriptingVNodeRenderer(node: tree, engine: engine, tier: widget.tier);
              return ScriptingVNodeRenderer.prefersFullBleedViewport(tree)
                  ? view
                  : SingleChildScrollView(child: view);
            },
          ),
        ),
      ],
    ]);
  }
}

Future<bool> reviewMiniAppSkillCall(
    BuildContext context, WidgetRef ref, GbMiniAppSkillSpec skill, Map<String, dynamic> args) async {
  final tier = ref.read(appProvider).glassTier;
  final preview = const JsonEncoder.withIndent('  ').convert(args);
  // Do not approve opaque arguments that cannot fit the review.
  if (preview.length > 4096) {
    ref.read(appProvider.notifier).showToast('参数太长，无法完整核对。请简化后再试。', tone: ToastTone.warn);
    return false;
  }
  ModalRoute<dynamic>? route;
  final timer = Timer(const Duration(seconds: 28), () {
    final target = route;
    if (target != null && target.isActive) target.navigator?.removeRoute(target);
  });
  try {
    return await showGrassBagSheet<bool>(context,
            title: '允许本次调用？',
            subtitle: '${skill.appName} · ${skill.name}',
            icon: CupertinoIcons.hand_raised_fill, bodyBuilder: (ctx) {
          route = ModalRoute.of(ctx);
          final t = GrassBagTokens.of(ctx);
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(skill.mode == 'foreground' ? '只请求打开小程序。请在前台完成操作。' : '此操作可能修改小程序数据。确认后，执行结果将返回当前对话。',
                style: TextStyle(color: t.text, height: 1.45)),
            const SizedBox(height: 10),
            Text('${skill.appId} / ${skill.id}', style: TextStyle(color: t.text3, fontSize: 12)),
            if (args.isNotEmpty) SelectableText(preview, style: TextStyle(color: t.text2, fontSize: 13)),
            const SizedBox(height: 14),
            GrassBagPrimaryGlassButton(
                label: '允许一次', tier: tier, height: 46, onTap: () => Navigator.of(ctx).pop(true)),
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
                label: '取消调用', tier: tier, height: 44, onTap: () => Navigator.of(ctx).pop(false)),
          ]);
        }) ??
        false;
  } finally {
    timer.cancel();
  }
}
