import 'dart:async';
import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import 'mini_app_changes_page.dart';
import 'mini_app_import_diagnostics.dart';

(String, String?, int, bool) _importScope(GrassBagAppState state) =>
    (state.activeHostId, state.activeSessionId, state.sessionRenderGen, state.isTemporaryChat);

/// Common entry for Files, external links, the hub picker and clipboard.
/// No evaluation, registry change or first launch on receipt.
Future<void> reviewIncomingMiniApp(
  BuildContext context,
  WidgetRef ref, {
  IncomingScriptingPayload? incoming,
  String? clipboard,
}) async {
  final ctrl = ref.read(appProvider.notifier);
  final origin = _importScope(ref.read(appProvider));
  if (origin.$4) {
    ctrl.showToast('请退出临时对话后再导入小程序', tone: ToastTone.info);
    return;
  }
  bool stillCurrent() => context.mounted && _importScope(ref.read(appProvider)) == origin;
  final registry = GbMiniAppRegistry.instance;
  final text = clipboard?.trim() ?? '';
  final isLink =
      incoming?.isUrl == true || RegExp(r'^(?:https?|scripting)://', caseSensitive: false).hasMatch(text);
  final ScriptingImportResult result;
  if (isLink) {
    final url = incoming?.uri ?? text;
    if (ScriptingRunLink.recognizes(url)) {
      await _reviewRunLink(context, ref, url);
      return;
    }
    if (url.toLowerCase().startsWith('scripting://run_single/')) {
      ctrl.showToast('暂不支持复用同一脚本实例，请在工坊打开项目', tone: ToastTone.warn);
      return;
    }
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
    if (!proceed || !context.mounted || !stillCurrent()) return;
    result = await ScriptingPackageImporter.importFromUrl(url);
  } else if (incoming?.isFile == true) {
    result = await registry.reviewBytes(incoming!.bytes!, fileName: incoming.name);
  } else {
    result = await registry.reviewText(text);
  }
  if (!context.mounted || !stillCurrent()) return;
  await showMiniAppReview(context, ref, result);
}

/// An external app (or a pasted URL) may only request a user-reviewed,
/// disposable preview of one exact locally installed project. No background
/// starts, installs, caller privileges, AI handoff or persisted URL metadata.
Future<void> _reviewRunLink(BuildContext context, WidgetRef ref, String url) async {
  final ctrl = ref.read(appProvider.notifier);
  final state = ref.read(appProvider);
  if (state.isTemporaryChat) {
    ctrl.showToast('临时对话不处理小程序试用链接', tone: ToastTone.info);
    return;
  }
  final link = ScriptingRunLink.parse(url);
  if (link == null) {
    ctrl.showToast('试用链接无效，请核对项目名称和参数格式', tone: ToastTone.warn);
    return;
  }
  final registry = GbMiniAppRegistry.instance;
  bool sameScope() {
    if (!context.mounted) return false;
    final now = ref.read(appProvider);
    return !now.isTemporaryChat && now.activeHostId == state.activeHostId &&
        now.activeSessionId == state.activeSessionId && now.sessionRenderGen == state.sessionRenderGen;
  }

  try {
    await registry.ensureLoaded();
  } catch (_) {
    if (context.mounted) ctrl.showToast('无法读取本机小程序，请先到工坊检查', tone: ToastTone.error);
    return;
  }
  if (!context.mounted || !sameScope()) return;
  List<GbMiniAppPackage> matches() =>
      registry.allApps.where((pkg) => pkg.name == link.name).toList(growable: false);
  final found = matches();
  if (found.length != 1) {
    ctrl.showToast(found.isEmpty ? '本机未安装同名小程序，请先在工坊导入'
        : '有多个同名小程序，请在工坊改名后再试', tone: ToastTone.warn);
    return;
  }
  final project = found.single;
  if (!ScriptingRunLink.canPreview(project)) {
    ctrl.showToast('试用链接只支持带应用入口的 Scripting 项目', tone: ToastTone.warn);
    return;
  }
  final details = [
    '${project.name} · ${project.importedCopy ? "导入副本" : "本机项目"}',
    if (link.parameters.isNotEmpty) ...[
      '',
      '链接传入的文本参数',
      for (final entry in link.parameters.entries)
        '${jsonEncode(entry.key)}: ${jsonEncode(entry.value)}',
    ],
    '',
    '链接来源未经验证。仅在受限环境中运行本机代码，不读取已有数据，不保存本次操作。',
  ].join('\n');
  final accepted = await showGrassBagConfirmDialog(
    context, title: '试用已安装的小程序？', message: details, confirmLabel: '隔离试用',
    icon: CupertinoIcons.play_circle,
  );
  if (!accepted || !context.mounted) return;
  bool current() {
    final result = matches();
    return sameScope() && result.length == 1 && identical(result.single, project);
  }

  if (!current()) {
    ctrl.showToast('项目或会话已变化，请重新核对试用链接', tone: ToastTone.warn);
    return;
  }
  await previewChatMiniApp(context, project, tier: state.glassTier,
      link: link, stillCurrent: current);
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
  final origin = _importScope(ref.read(appProvider));
  if (origin.$4) return;
  final tier = ref.read(appProvider).glassTier;
  final registry = GbMiniAppRegistry.instance;
  final apps = result.allPackages;
  final valid = result.ok && apps.isNotEmpty;
  final selected = <int>{if (valid && apps.length == 1) 0};
  final issues = [...result.errors, ...result.warnings];
  if (valid) {
    try {
      await registry.ensureLoaded();
    } catch (_) {
      if (context.mounted) ctrl.showToast('无法核对本机项目，请稍后重试', tone: ToastTone.error);
      return;
    }
  }
  if (!context.mounted || _importScope(ref.read(appProvider)) != origin) return;
  final plan = MiniAppImportPlan(registry.allApps, apps);
  // Scan each source once, not on every collection checkbox toggle.
  final permissions = <GbMiniAppPackage, List<GbMiniAppPermission>>{};
  List<GbMiniAppPermission> detect(GbMiniAppPackage p) =>
      permissions.putIfAbsent(p, () => GbMiniAppPermissionManager.detectPermissions(p));
  final added = [
    for (final row in plan.items)
      if (row.previous == null)
        const <GbMiniAppPermission>[]
      else
        detect(row.source).where((p) => !detect(row.previous!).contains(p)).toList(),
  ];

  // Retire this specific review (including any read-only source comparison)
  // on a session switch. Never pop a newer unrelated dialog or route.
  ModalRoute<dynamic>? review;
  final details = <Route<void>>[];
  bool expired = false;
  bool current() => !expired && context.mounted && _importScope(ref.read(appProvider)) == origin;
  void expire() {
    expired = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final route in [...details.reversed, if (review != null) review!]) {
        if (route.isActive) route.navigator?.removeRoute(route);
      }
    });
  }

  final scope = ref.listenManual(appProvider.select(_importScope), (_, next) => expire());
  Future<void> open(Widget child) async {
    final parent = details.isEmpty ? review : details.last;
    if (!current() || parent?.isCurrent != true) return;
    final page = MaterialPageRoute<void>(builder: (_) => child);
    details.add(page);
    try {
      await parent!.navigator!.push(page);
    } finally {
      details.remove(page);
    }
  }

  try {
    final choice = await showGrassBagSheet<Set<int>>(
      context,
      title: valid ? '检查小程序' : '无法导入',
      subtitle: valid ? '还没有运行任何代码。确认后将作为独立副本保存。' : '请先按提示修正文件，原有项目不会改变。',
      icon: CupertinoIcons.shield_lefthalf_fill,
      expandable: true,
      bodyBuilder: (sheetCtx) {
        review = ModalRoute.of(sheetCtx);
        if (expired) {
          expire();
          return const SizedBox.shrink();
        }
        void finish([Set<int>? items]) {
          if (review?.isCurrent != true || details.isNotEmpty) return;
          Navigator.of(sheetCtx).pop(items);
        }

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
                          item: plan.items[i],
                          detected: detect(pkg),
                          added: added[i],
                          openDetails: open,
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
                      if (issues.length > 16)
                        ImportDetailButton(
                          label: '查看全部 ${issues.length} 条检查结果',
                          onTap: () => open(ImportDetailsPage(issues: issues, openDetails: open)),
                        ),
                      const SizedBox(height: 12),
                    ],
                    if (valid) ...[
                      Text('静态检查不能证明所有功能都可用。不会沿用旧项目数据或授权，AI 技能默认关闭。',
                          style: TextStyle(color: t.text2, height: 1.5, fontSize: 13)),
                      const SizedBox(height: 14),
                      GrassBagPrimaryGlassButton(
                        label: apps.length == 1 ? '保存副本，不运行' : '保存选中的 ${selected.length} 个副本',
                        tier: tier,
                        height: 48,
                        icon: CupertinoIcons.tray_arrow_down_fill,
                        onTap: selected.isEmpty ? null : () => finish(Set.unmodifiable(selected)),
                      ),
                      const SizedBox(height: 8),
                    ],
                    GrassBagSecondaryGlassButton(
                      label: valid ? '取消导入' : '知道了',
                      tier: tier,
                      height: 48,
                      onTap: () => finish(),
                    ),
                  ],
                ));
      },
    );
    if (choice == null || choice.isEmpty || !current()) return;
    final installed = await registry.installSelection(plan, choice, stillCurrent: current);
    if (!current()) return;
    if (installed == null) {
      ctrl.showToast('本机项目已变化，请重新检查后再保存', tone: ToastTone.warn);
      return;
    }
    ctrl.showToast('已保存 ${installed.length} 个副本，可在小程序工坊查看', tone: ToastTone.ok);
  } catch (_) {
    if (current()) ctrl.showToast('未能保存，请检查存储空间后重试', tone: ToastTone.error);
  } finally {
    scope.close();
  }
}

class _PackageReview extends StatelessWidget {
  const _PackageReview(
      {required this.pkg,
      this.selected,
      this.onSelect,
      this.item,
      this.detected,
      this.added = const [],
      this.openDetails});
  final GbMiniAppPackage pkg;
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  final MiniAppImportItem? item;
  final List<GbMiniAppPermission>? detected;
  final List<GbMiniAppPermission> added;
  final ValueChanged<Widget>? openDetails;
  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final permissions = detected ?? GbMiniAppPermissionManager.detectPermissions(pkg);
    final skills = GbMiniAppSkillSpec.extractFromPackage(pkg);
    // The comparison already calls out new requests. Keep the rest visible
    // without repeating a warning or implying any existing grant carries over.
    final remaining = permissions.where((p) => !added.contains(p)).toList();
    final warn = remaining.any((p) => p.risk != GbPermissionRisk.low);
    return GrassBagNeutralGlassCard(
      borderRadius: 20,
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
              child: Text(pkg.name,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: t.text,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.25,
                      fontSize: 17))),
          if (selected != null)
            Checkbox.adaptive(
                value: selected,
                onChanged: (v) => onSelect?.call(v ?? false),
                semanticLabel: '选择 ${item?.localName ?? pkg.name}'),
        ]),
        const SizedBox(height: 6),
        Text('${_description(pkg)} · ${pkg.files.length} 个文件',
            style: TextStyle(color: t.text2, fontSize: 13.5, height: 1.35)),
        if (pkg.isScripting) ...[
          const SizedBox(height: 2),
          Text(pkg.entryFile, style: TextStyle(color: t.text3, fontSize: 12)),
        ],
        if (item != null && openDetails != null) ...[
          const SizedBox(height: 6),
          MiniAppImportComparison(item: item!, added: added, openDetails: openDetails!),
        ],
        if (added.isEmpty || remaining.isNotEmpty) ...[
          Divider(color: t.sep, height: 22, thickness: 0.5),
          Text(added.isEmpty ? '可能用到的权限' : '其他可能用到的权限',
              style: TextStyle(fontWeight: FontWeight.w600, color: t.text, fontSize: 14)),
          const SizedBox(height: 4),
          Text(remaining.isEmpty ? '未识别到特殊权限' : remaining.map((p) => p.label).join('、'),
              style: TextStyle(color: warn ? t.warn : t.text2, height: 1.45, fontSize: 13)),
        ],
        if (skills.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text('AI 技能：${skills.map((s) => s.name).take(6).join('、')}（未启用）',
              style: TextStyle(color: t.text2, fontSize: 13, height: 1.4)),
        ],
      ]),
    );
  }
}

/// The bridge waits up to 135 s; the reviewer expires before that deadline. Removing
/// this exact route on timeout must never pop another dialog above it.
Future<bool> reviewMiniAppBuild(BuildContext context, WidgetRef ref, MiniAppBuildReview proposal, {Future<bool>? chatDeadline}) async {
  final tier = ref.read(appProvider).glassTier;
  final pkg = proposal.candidate;
  final oldPermissions = proposal.previous == null
      ? <GbMiniAppPermission>{}
      : GbMiniAppPermissionManager.detectPermissions(proposal.previous!).toSet();
  final added = GbMiniAppPermissionManager.detectPermissions(pkg).where((p) => !oldPermissions.contains(p));
  ModalRoute<dynamic>? route;
  ModalRoute<void>? detail;
  void closeDetail() {
    final current = detail;
    if (current != null && current.isActive) current.navigator?.removeRoute(current);
  }
  var expired = false;
  void expire() {
    expired = true;
    closeDetail();
    final target = route;
    if (target != null && target.isActive) target.navigator?.removeRoute(target);
  }

  final scope = ref.listenManual(
    appProvider.select((s) => (s.activeHostId, s.activeSessionId, s.isTemporaryChat)),
    (_, next) => expire(),
  );
  final timeout = Timer(const Duration(seconds: 116), expire);
  chatDeadline?.then((_) => expire());
  try {
    return await showGrassBagSheet<bool>(context,
            title: proposal.previous == null ? '保存 AI 新项目？' : '应用 AI 修改？',
            subtitle: '离线${proposal.report.statusLabel}，不代表真机功能已验证。未确认将保留原样。',
            icon: CupertinoIcons.sparkles,
            expandable: true, bodyBuilder: (ctx) {
          route = ModalRoute.of(ctx);
          if (expired) {
            WidgetsBinding.instance.addPostFrameCallback((_) => expire());
            return const SizedBox.shrink();
          }
          void finish(bool save) {
            if (expired || detail != null || route?.isCurrent != true) return;
            route!.navigator?.pop(save);
          }
          final t = GrassBagTokens.of(ctx);
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _PackageReview(pkg: pkg),
            const SizedBox(height: 12),
            if (chatDeadline == null) ...[
              GrassBagSecondaryGlassButton(
                label: '试用草稿',
                icon: CupertinoIcons.arrow_up_left_arrow_down_right,
                tier: tier,
                height: 46,
                onTap: () async {
                  if (expired || detail != null || route?.isCurrent != true) return;
                  try {
                    await previewChatMiniApp(ctx, pkg, tier: tier, draft: true, onRoute: (page) => detail = page);
                  } finally {
                    detail = null;
                  }
                },
              ),
              const SizedBox(height: 8),
              Text('全屏预览不会联网或使用已有数据，部分组件受限。关闭后试用数据会清空。',
                style: TextStyle(color: t.text2, height: 1.4, fontSize: 12)),
              const SizedBox(height: 12),
            ],
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('文件改动 · ${proposal.changed.length + proposal.deleted.length} 个',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text)),
                  if (added.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text('新增能力：${added.map((p) => p.label).join('、')}',
                        style: TextStyle(color: t.warn, fontSize: 13, height: 1.4)),
                  ],
                ],
              ),
            ),
            if (proposal.deleted.isNotEmpty || proposal.changed.isNotEmpty)
              Builder(builder: (listCtx) {
                final changeKeys = [...proposal.deleted, ...proposal.changed];
                final showTrailingLabel = MediaQuery.sizeOf(listCtx).width >=
                    MediaQuery.textScalerOf(listCtx).scale(13) * 23;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: GrassBagNeutralGlassCard(
                    borderRadius: 20,
                    padding: EdgeInsets.zero,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < changeKeys.length; i++) ...[
                          if (i > 0)
                            Padding(
                              padding: const EdgeInsets.only(left: 56, right: 14),
                              child: ColoredBox(
                                color: t.sep,
                                child: const SizedBox(height: 0.5, width: double.infinity),
                              ),
                            ),
                          () {
                            final key = changeKeys[i];
                            final existsNext = pkg.files.containsKey(key);
                            final existsPrev = proposal.previous?.files.containsKey(key) == true;
                            final isDeleted = !existsNext;
                            final isModified = existsNext && existsPrev;
                            final actionLabel = isDeleted
                                ? '删除'
                                : isModified
                                    ? '修改'
                                    : '新增';
                            final badgeColor = isDeleted
                                ? t.err
                                : isModified
                                    ? t.warn
                                    : t.ok;
                            final badgeBg = isDeleted
                                ? t.errSoft
                                : isModified
                                    ? t.warnSoft
                                    : t.okSoft;
                            final badgeIcon = isDeleted
                                ? CupertinoIcons.minus
                                : isModified
                                    ? CupertinoIcons.pencil
                                    : CupertinoIcons.plus;
                            return Semantics(
                              button: true,
                              child: GrassBagSpringTap(
                                pressedScale: 0.985,
                                minHitHeight: 52,
                                onTap: () async {
                                  if (expired || detail != null || route?.isCurrent != true) return;
                                  final page = MaterialPageRoute<void>(
                                    settings: const RouteSettings(name: '/chat/mini-app-changes'),
                                    builder: (_) => MiniAppChangesPage(
                                      path: key,
                                      before: proposal.previous?.files[key],
                                      after: pkg.files[key],
                                    ),
                                  );
                                  detail = page;
                                  try {
                                    await Navigator.of(ctx, rootNavigator: true).push(page);
                                  } finally {
                                    detail = null;
                                  }
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                                  child: Row(
                                    children: [
                                      ExcludeSemantics(
                                        child: DecoratedBox(
                                          decoration: ShapeDecoration(
                                            color: badgeBg,
                                            shape: RoundedSuperellipseBorder(
                                              borderRadius: BorderRadius.circular(9),
                                            ),
                                          ),
                                          child: SizedBox(
                                            width: 28,
                                            height: 28,
                                            child: Icon(badgeIcon, size: 14, color: badgeColor),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      Expanded(
                                        child: Text(
                                          '$actionLabel：$key',
                                          style: TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w500,
                                            color: isDeleted ? t.err : t.text,
                                            height: 1.35,
                                          ),
                                        ),
                                      ),
                                      if (showTrailingLabel) ...[
                                        const SizedBox(width: 8),
                                        Text('查看改动',
                                            style: TextStyle(fontSize: 12.5, color: t.text2)),
                                      ],
                                      const SizedBox(width: 4),
                                      Icon(CupertinoIcons.chevron_right, size: 15, color: t.text3),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }(),
                        ],
                      ],
                    ),
                  ),
                );
              }),
            if (proposal.report.checks.any((c) => c.isWarn))
              Text(proposal.report.checks.where((c) => c.isWarn).take(4).map((c) => c.detail).join('\n'),
                  style: TextStyle(color: t.warn)),
            const SizedBox(height: 8),
            Text('只保存文件，不会启动脚本或启用 AI 技能。请在两分钟内确认。',
                style: TextStyle(color: t.text2, height: 1.45, fontSize: 13)),
            const SizedBox(height: 14),
            LayoutBuilder(builder: (ctx, box) {
              final cancel = GrassBagSecondaryGlassButton(
                  label: '暂不保存', tier: tier, height: 48, onTap: () => finish(false));
              final save = GrassBagPrimaryGlassButton(
                  label: '确认保存', tier: tier, height: 48, onTap: () => finish(true));
              if (box.maxWidth < MediaQuery.textScalerOf(ctx).scale(16) * 15) {
                return Column(children: [save, const SizedBox(height: 8), cancel]);
              }
              return Row(children: [Expanded(child: cancel), const SizedBox(width: 12), Expanded(child: save)]);
            }),
          ]);
        }) ??
        false;
  } finally {
    timeout.cancel();
    scope.close();
    closeDetail();
  }
}

/// A disposable, full-viewport trial, not the installed host. Only an explicit
/// tap creates a new interpreter. Close destroys hooks, KV and all bindings.
Future<void> previewChatMiniApp(
  BuildContext context,
  GbMiniAppPackage package, {
  required GrassBagGlassTier tier,
  bool draft = false,
  ScriptingRunLink? link,
  bool Function()? stillCurrent,
  ValueChanged<ModalRoute<void>>? onRoute,
}) {
  final route = MaterialPageRoute<void>(
    settings: const RouteSettings(name: '/chat/mini-app-preview'),
    builder: (_) => _ChatMiniAppTrial(
        package: package, tier: tier, draft: draft, link: link, stillCurrent: stillCurrent),
  );
  onRoute?.call(route);
  return Navigator.of(context, rootNavigator: true).push(route);
}

class _ChatMiniAppTrial extends ConsumerStatefulWidget {
  const _ChatMiniAppTrial({required this.package, required this.tier, required this.draft,
      this.link, this.stillCurrent});
  final ScriptingRunLink? link;
  final bool Function()? stillCurrent;
  final GbMiniAppPackage package;
  final GrassBagGlassTier tier;
  final bool draft;

  @override
  ConsumerState<_ChatMiniAppTrial> createState() => _ChatMiniAppTrialState();
}

class _ChatMiniAppTrialState extends ConsumerState<_ChatMiniAppTrial> {
  late final MiniAppHostBridge _bridge;
  bool _started = false;
  late final ScriptingEngine _engine;
  bool _ready = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final pkg = widget.package;
    if (widget.stillCurrent?.call() == false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).removeRoute(ModalRoute.of(context)!);
      });
      return;
    }
    _started = true;
    _bridge = MiniAppHostBridge(package: pkg, validationOnly: true, persistKv: false,
        trialParameters: widget.link?.parameters ?? const {});
    _engine = ScriptingEngine(
      files: pkg.files,
      entryFile: pkg.entryFile,
      hostBindingsBuilder: _bridge.buildBindings,
      restrictedPreview: true,
    );
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      await _engine.start().timeout(const Duration(seconds: 5));
      if (mounted) setState(() => _ready = true);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    if (_started) {
      _engine.dispose();
      _bridge.dispose();
    }
    super.dispose();
  }

  Widget _canvas(
    BuildContext context,
    Widget? _,
    double topClearance,
    EdgeInsets viewPad,
    double bottomInset,
  ) {
    final t = GrassBagTokens.of(context);
    if (_failed) {
      return Padding(
        padding: EdgeInsets.fromLTRB(24, topClearance, 24, 24 + bottomInset),
        child: Center(
          child: Text(
            widget.link != null
                ? '试用失败，请在工坊检查项目入口与依赖。'
                : '试用失败，返回对话让 AI 调整。',
            textAlign: TextAlign.center,
            style: TextStyle(color: t.text2, fontSize: 14, height: 1.45),
          ),
        ),
      );
    }
    if (!_ready) {
      return Padding(
        padding: EdgeInsets.only(top: topClearance, bottom: bottomInset),
        child: const Center(child: GrassBagActivityIndicator()),
      );
    }
    final tree = _engine.renderResolvedTree();
    if (tree == null || _engine.lastError != null) {
      return Padding(
        padding: EdgeInsets.fromLTRB(24, topClearance, 24, 24 + bottomInset),
        child: Center(
          child: Text(
            widget.link != null
                ? '未得到可显示的界面，请在工坊运行自测。'
                : '暂时无法显示这个页面，请让 AI 检查。',
            textAlign: TextAlign.center,
            style: TextStyle(color: t.text2, fontSize: 14, height: 1.45),
          ),
        ),
      );
    }
    final surface = ScriptingSurface.compile(tree, _engine);
    final padding = EdgeInsets.fromLTRB(
      16 + viewPad.left,
      topClearance,
      16 + viewPad.right,
      24 + bottomInset,
    );
    Widget fallback(BuildContext context) {
      final view = ScriptingVNodeRenderer(
        node: surface == null ? tree : ScriptingSurface.grassBagNode(surface),
        engine: _engine,
        tier: widget.tier,
      );
      if (ScriptingVNodeRenderer.prefersFullBleedViewport(tree)) {
        return Padding(
          padding: EdgeInsets.only(top: topClearance),
          child: view,
        );
      }
      return SingleChildScrollView(
        padding: padding,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: view,
          ),
        ),
      );
    }

    return surface == null
        ? fallback(context)
        : GbSurfaceHost(owner: _engine, tree: surface, padding: padding, fallback: fallback);
  }

  @override
  Widget build(BuildContext context) {
    if (!_started) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final clampedActionScaler =
        MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.15);
    ref.listen(appProvider.select((s) => (s.activeHostId, s.activeSessionId, s.isTemporaryChat)), (_, next) {
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    });
    return GrassBagGlassPage(
      child: Scaffold(
        key: const ValueKey('chat-miniapp-preview'),
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, progress) => Stack(
            children: [
              Positioned.fill(
                child: KeyedSubtree(
                  key: const ValueKey('miniapp-trial-viewport'),
                  child: ListenableBuilder(
                    listenable: _engine,
                    builder: (ctx, w) => _canvas(
                      ctx,
                      w,
                      metrics.contentTopClearance,
                      metrics.viewPadding,
                      metrics.bottomSafeInset,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: widget.package.name,
                  subtitle: widget.link != null
                      ? '链接试用 · 不保存数据'
                      : widget.draft
                          ? '草稿预览 · 未保存'
                          : '项目预览 · 试用数据不会保留',
                  tier: widget.tier,
                  scrollProgressListenable: progress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: GrassBagGlassPillButton(
                    tier: widget.tier,
                    height: 44,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    useOwnLayer: false,
                    onTap: () => Navigator.of(context).maybePop(),
                    child: Text(
                      '结束试用',
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      textScaler: clampedActionScaler,
                      style: TextStyle(
                        color: highContrast ? t.text : t.primary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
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
