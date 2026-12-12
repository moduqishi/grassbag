import 'dart:async';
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
  final isLink = incoming?.isUrl == true ||
      RegExp(r'^(?:https?|scripting)://', caseSensitive: false).hasMatch(text);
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
    final hosts = sources
        .map((s) => Uri.parse(ScriptingPackageImporter.normalizeRemoteDownloadUrl(s)).host)
        .toSet();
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
      decoration: BoxDecoration(
          color: t.primary.withValues(alpha: .06), borderRadius: BorderRadius.circular(18)),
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

/// The bridge waits 60 s; the reviewer expires before that deadline. Removing
/// this exact route on timeout must never pop another dialog above it.
Future<bool> reviewMiniAppBuild(
    BuildContext context, WidgetRef ref, MiniAppBuildReview proposal) async {
  final tier = ref.read(appProvider).glassTier;
  final pkg = proposal.candidate;
  final oldPermissions = proposal.previous == null
      ? <GbMiniAppPermission>{}
      : GbMiniAppPermissionManager.detectPermissions(proposal.previous!).toSet();
  final added =
      GbMiniAppPermissionManager.detectPermissions(pkg).where((p) => !oldPermissions.contains(p));
  ModalRoute<dynamic>? route;
  final timeout = Timer(const Duration(seconds: 38), () {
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
            Text('变更 ${proposal.changed.length} 个文件，删除 ${proposal.deleted.length} 个',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text)),
            if (added.isNotEmpty)
              Text('新增能力：${added.map((p) => p.label).join('、')}', style: TextStyle(color: t.warn)),
            for (final key in proposal.deleted) Text('删除：$key', style: TextStyle(color: t.warn)),
            for (final key in proposal.changed)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(
                    '${proposal.previous?.files.containsKey(key) == true ? '修改' : '新增'}：$key',
                    style: TextStyle(fontSize: 14, color: t.text)),
                children: [
                  for (final version in [
                    ('原始', proposal.previous?.files[key]),
                    ('候选', pkg.files[key])
                  ])
                    if (version.$2 != null)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText('${version.$1}：\n${_sourcePreview(version.$2!)}',
                              style: TextStyle(
                                  fontFamily: 'monospace', fontSize: 12, color: t.text2))),
                ],
              ),
            if (proposal.report.checks.any((c) => c.isWarn))
              Text(
                  proposal.report.checks
                      .where((c) => c.isWarn)
                      .take(4)
                      .map((c) => c.detail)
                      .join('\n'),
                  style: TextStyle(color: t.warn)),
            const SizedBox(height: 8),
            Text('只保存文件，不会启动脚本或启用 AI 技能。此确认将在 38 秒后失效。',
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
