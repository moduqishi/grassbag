import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven native Apple Liquid Glass Skills Center (`capabilities.skillsManagement`).
///
/// Three segments:
/// 0. 已装技能 — source tags, usage stats, enable & anti-overwrite lock switches, SKILL.md editor, create & hot reload
/// 1. 技能市场 — 7-source Hub filter + search, SKILL.md/files preview, quarantine security scan shield, install/update/uninstall
/// 2. 自进化图谱 — Curator status card (pause/resume/run) + Learning Journey node list, detail/edit & archive/delete
class SkillsCenterPage extends ConsumerStatefulWidget {
  const SkillsCenterPage({
    super.key,
    this.initialTabIndex = 0,
    this.skillsPortOverride,
    this.initialPinnedScanIdentifier,
  });

  final int initialTabIndex;
  final KernelSkillsPort? skillsPortOverride;

  /// Optional identifier whose quarantine scan report is automatically expanded
  /// inline on initial load (useful for deep links and visual verification).
  final String? initialPinnedScanIdentifier;

  @override
  ConsumerState<SkillsCenterPage> createState() => _SkillsCenterPageState();
}

class _SkillsCenterPageState extends ConsumerState<SkillsCenterPage> {
  late int _tabIndex;
  int _tabDirection = 1;

  bool _loading = true;
  bool _reloadingSkills = false;
  bool _searchingHub = false;
  String? _loadError;

  List<KernelSkillEntry> _installed = const <KernelSkillEntry>[];
  List<KernelSkillHubSource> _hubSources = const <KernelSkillHubSource>[];
  List<KernelHubSkillEntry> _hubResults = const <KernelHubSkillEntry>[];
  String _selectedHubSource = '';
  final TextEditingController _hubSearchCtrl = TextEditingController();

  final Map<String, KernelSkillScanReport> _scanReports =
      <String, KernelSkillScanReport>{};
  final Map<String, KernelHubSkillPreview> _hubPreviews =
      <String, KernelHubSkillPreview>{};
  final Map<String, String> _hubStatusMessages = <String, String>{};
  final Set<String> _busyKeys = <String>{};

  KernelCuratorStatus _curator = const KernelCuratorStatus();
  List<KernelLearningNode> _learningNodes = const <KernelLearningNode>[];

  @override
  void initState() {
    super.initState();
    _tabIndex = widget.initialTabIndex.clamp(0, 2);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _hubSearchCtrl.dispose();
    super.dispose();
  }

  KernelSkillsPort? _resolvePort() {
    return widget.skillsPortOverride ?? ref.read(appProvider.notifier).skillsPort;
  }

  Future<void> _loadAll({bool silent = false}) async {
    final port = _resolvePort();
    if (port == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port.listInstalledSkills(),
        port
            .listHubSources()
            .catchError((_) => const <KernelSkillHubSource>[]),
        port
            .searchHub(
              query: _hubSearchCtrl.text.trim(),
              source: _selectedHubSource.isEmpty ? null : _selectedHubSource,
            )
            .catchError((_) => const <KernelHubSkillEntry>[]),
        port
            .loadCuratorStatus()
            .catchError((_) => const KernelCuratorStatus()),
        port
            .listLearningNodes()
            .catchError((_) => const <KernelLearningNode>[]),
      ]);
      if (!mounted) return;
      setState(() {
        _installed = results[0] as List<KernelSkillEntry>;
        _hubSources = results[1] as List<KernelSkillHubSource>;
        _hubResults = results[2] as List<KernelHubSkillEntry>;
        _curator = results[3] as KernelCuratorStatus;
        _learningNodes = results[4] as List<KernelLearningNode>;
        _loading = false;
        _loadError = null;
      });

      final pinned = widget.initialPinnedScanIdentifier;
      if (pinned != null &&
          pinned.isNotEmpty &&
          !_scanReports.containsKey(pinned)) {
        unawaited(_runInlineScan(pinned));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _runInlineScan(String identifier, {String? source}) async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('scan:$identifier')) return;
    setState(() => _busyKeys.add('scan:$identifier'));
    try {
      final report = await port.scanHubSkill(identifier, source: source);
      if (!mounted) return;
      setState(() {
        _scanReports[identifier] = report;
        _busyKeys.remove('scan:$identifier');
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('scan:$identifier'));
      ref.read(appProvider.notifier).showToast('安全扫描失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _searchHub({String? sourceOverride}) async {
    final port = _resolvePort();
    if (port == null) return;
    if (sourceOverride != null) {
      _selectedHubSource = sourceOverride;
    }
    setState(() => _searchingHub = true);
    try {
      final list = await port.searchHub(
        query: _hubSearchCtrl.text.trim(),
        source: _selectedHubSource.isEmpty ? null : _selectedHubSource,
      );
      if (!mounted) return;
      setState(() {
        _hubResults = list;
        _searchingHub = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _searchingHub = false);
      ref.read(appProvider.notifier).showToast('检索技能市场失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _reloadSkills() async {
    final port = _resolvePort();
    if (port == null || _reloadingSkills) return;
    setState(() => _reloadingSkills = true);
    try {
      await port.reloadSkills();
      await _loadAll(silent: true);
      if (!mounted) return;
      setState(() => _reloadingSkills = false);
      ref.read(appProvider.notifier).showToast('已完成技能热重载', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _reloadingSkills = false);
      ref.read(appProvider.notifier).showToast('热重载失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _toggleSkill(KernelSkillEntry skill, bool enabled) async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('toggle:${skill.name}')) return;
    setState(() {
      _busyKeys.add('toggle:${skill.name}');
      _installed = _installed
          .map((s) => s.name == skill.name ? s.copyWith(enabled: enabled) : s)
          .toList(growable: false);
    });
    try {
      await port.toggleSkill(skill.name, enabled: enabled);
      if (!mounted) return;
      setState(() => _busyKeys.remove('toggle:${skill.name}'));
      ref.read(appProvider.notifier).showToast(
            enabled ? '已启用技能「${skill.name}」' : '已停用技能「${skill.name}」',
            tone: ToastTone.info,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyKeys.remove('toggle:${skill.name}');
        _installed = _installed
            .map((s) => s.name == skill.name ? s.copyWith(enabled: !enabled) : s)
            .toList(growable: false);
      });
      ref.read(appProvider.notifier).showToast('切换技能状态失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _toggleSkillLock(KernelSkillEntry skill, bool locked) async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('lock:${skill.name}')) return;
    setState(() {
      _busyKeys.add('lock:${skill.name}');
      _installed = _installed
          .map((s) => s.name == skill.name ? s.copyWith(locked: locked) : s)
          .toList(growable: false);
    });
    try {
      await port.setSkillLock(skill.name, locked: locked);
      if (!mounted) return;
      setState(() => _busyKeys.remove('lock:${skill.name}'));
      ref.read(appProvider.notifier).showToast(
            locked
                ? '已加锁「${skill.name}」（防止后台自进化覆写）'
                : '已解锁「${skill.name}」',
            tone: ToastTone.ok,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyKeys.remove('lock:${skill.name}');
        _installed = _installed
            .map((s) => s.name == skill.name ? s.copyWith(locked: !locked) : s)
            .toList(growable: false);
      });
      ref.read(appProvider.notifier).showToast('切换锁定状态失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _openSkillEditorSheet(KernelSkillEntry skill) async {
    final port = _resolvePort();
    if (port == null) return;
    KernelSkillDocument doc;
    try {
      doc = await port.loadSkillDocument(skill.name);
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('读取 SKILL.md 失败：$e', tone: ToastTone.error);
      return;
    }
    if (!mounted) return;
    final contentCtrl = TextEditingController(text: doc.content);
    await showGrassBagSheet<void>(
      context,
      title: 'SKILL.md · ${skill.name}',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var saving = false;
        return StatefulBuilder(
          builder: (_, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  GrassBagFeatureStatusPill(
                    label: _localizeSkillSource(skill.source),
                    tone: GrassBagFeatureStatusTone.primary,
                    compact: true,
                  ),
                  if (skill.locked)
                    const GrassBagFeatureStatusPill(
                      label: '已加锁 · 防自进化覆写',
                      tone: GrassBagFeatureStatusTone.warning,
                      icon: CupertinoIcons.lock_fill,
                      compact: true,
                    ),
                  if (doc.path.isNotEmpty)
                    GrassBagFeatureStatusPill(
                      label: doc.path,
                      tone: GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                ],
              ),
              if (doc.files.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '附属文件：${doc.files.join(' · ')}',
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ],
              const SizedBox(height: 12),
              GrassBagTextField(
                controller: contentCtrl,
                insideGlass: true,
                monospace: true,
                minLines: 8,
                maxLines: 16,
                fontSize: 12.5,
                placeholder: '# ${skill.name}\n\n在此编写技能指令与约束…',
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '关闭',
                      tier: tier,
                      insideGlass: true,
                      onTap: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: saving ? '保存中…' : '保存 SKILL.md',
                      icon: CupertinoIcons.checkmark_alt,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        setSheetState(() => saving = true);
                        try {
                          await port.saveSkillDocument(
                            skill.name,
                            contentCtrl.text,
                          );
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref.read(appProvider.notifier).showToast(
                                  '已保存「${skill.name}」的 SKILL.md',
                                  tone: ToastTone.ok,
                                );
                            unawaited(_loadAll(silent: true));
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() => saving = false);
                          ref
                              .read(appProvider.notifier)
                              .showToast('保存失败：$e', tone: ToastTone.error);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
    contentCtrl.dispose();
  }

  Future<void> _openCreateSkillSheet() async {
    final port = _resolvePort();
    if (port == null) return;
    final nameCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final contentCtrl = TextEditingController(
      text: '---\nname: my-skill\ndescription: 简述技能用途\n---\n\n# 技能步骤\n1. ',
    );
    await showGrassBagSheet<void>(
      context,
      title: '新建技能',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var saving = false;
        String? err;
        return StatefulBuilder(
          builder: (_, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('技能标识', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: nameCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: '例如：release-checklist',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('简介', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: descCtrl,
                insideGlass: true,
                placeholder: '一句话描述该技能的触发场景与能力',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('SKILL.md 正文', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: contentCtrl,
                insideGlass: true,
                monospace: true,
                minLines: 6,
                maxLines: 12,
                fontSize: 12.5,
              ),
              if (err != null) ...[
                const SizedBox(height: 8),
                Text(err!, style: TextStyle(fontSize: 12, color: t.err)),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '取消',
                      tier: tier,
                      insideGlass: true,
                      onTap: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: saving ? '创建中…' : '创建技能',
                      icon: CupertinoIcons.add,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        final name = nameCtrl.text.trim();
                        if (name.isEmpty) {
                          setSheetState(() => err = '请填写技能标识名');
                          return;
                        }
                        setSheetState(() {
                          saving = true;
                          err = null;
                        });
                        try {
                          await port.createSkill(
                            name: name,
                            description: descCtrl.text.trim(),
                            content: contentCtrl.text,
                          );
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref.read(appProvider.notifier).showToast(
                                  '已创建技能「$name」',
                                  tone: ToastTone.ok,
                                );
                            unawaited(_loadAll(silent: true));
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() {
                            saving = false;
                            err = '创建失败：$e';
                          });
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
    nameCtrl.dispose();
    descCtrl.dispose();
    contentCtrl.dispose();
  }

  Future<void> _openHubDetailAndScanSheet(KernelHubSkillEntry entry) async {
    final port = _resolvePort();
    if (port == null) return;
    KernelHubSkillPreview? preview = _hubPreviews[entry.identifier];
    KernelSkillScanReport? scan = _scanReports[entry.identifier];

    await showGrassBagSheet<void>(
      context,
      title: entry.name,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var loadingPreview = preview == null;
        var scanning = scan == null;
        var actionBusy = false;
        String? statusMsg = _hubStatusMessages[entry.identifier];
        var isInstalled = entry.installed;

        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            if (loadingPreview) {
              loadingPreview = false;
              port
                  .previewHubSkill(entry.identifier, source: entry.source)
                  .then((p) {
                if (!ctx.mounted) return;
                _hubPreviews[entry.identifier] = p;
                setSheetState(() => preview = p);
              }).catchError((_) {});
            }
            if (scanning) {
              scanning = false;
              port
                  .scanHubSkill(entry.identifier, source: entry.source)
                  .then((r) {
                if (!ctx.mounted) return;
                _scanReports[entry.identifier] = r;
                setSheetState(() => scan = r);
              }).catchError((e) {
                if (!ctx.mounted) return;
                setSheetState(() => statusMsg = '隔离区扫描失败：$e');
              });
            }

            final blocked = scan?.policy.toLowerCase() == 'block';

            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    GrassBagFeatureStatusPill(
                      label: _localizeHubSource(entry.source),
                      tone: GrassBagFeatureStatusTone.primary,
                      compact: true,
                    ),
                    if (entry.version.isNotEmpty)
                      GrassBagFeatureStatusPill(
                        label: 'v${entry.version}',
                        tone: GrassBagFeatureStatusTone.neutral,
                        compact: true,
                      ),
                    if (isInstalled)
                      const GrassBagFeatureStatusPill(
                        label: '已安装',
                        tone: GrassBagFeatureStatusTone.success,
                        icon: CupertinoIcons.checkmark_alt,
                        compact: true,
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                if (scan == null)
                  GrassBagFresnelGlassSurface(
                    borderRadius: 14,
                    innerWell: true,
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        GrassBagActivityIndicator(radius: 8, color: t.primary),
                        const SizedBox(width: 10),
                        Text(
                          '正在隔离区执行安全扫描与策略分级…',
                          style: TextStyle(fontSize: 12.5, color: t.text2),
                        ),
                      ],
                    ),
                  )
                else
                  _QuarantineScanShieldCard(report: scan!),
                const SizedBox(height: 12),
                if (preview != null && preview!.files.isNotEmpty) ...[
                  Text(
                    '包含文件（${preview!.files.length}）',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final f in preview!.files)
                        GrassBagFeatureStatusPill(
                          label: f,
                          tone: GrassBagFeatureStatusTone.neutral,
                          compact: true,
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                ],
                Text(
                  'SKILL.md 预览',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 6),
                GrassBagFresnelGlassSurface(
                  borderRadius: 14,
                  innerWell: true,
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    (preview?.skillMd.isNotEmpty ?? false)
                        ? preview!.skillMd
                        : (entry.description.isNotEmpty
                            ? entry.description
                            : '正在加载技能说明文档…'),
                    maxLines: 12,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      height: 1.42,
                      color: t.text2,
                    ),
                  ),
                ),
                if (statusMsg != null && statusMsg!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    statusMsg!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: t.primary,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.end,
                  children: [
                    if (isInstalled) ...[
                      GrassBagSecondaryGlassButton(
                        label: actionBusy ? '处理中…' : '卸载',
                        icon: CupertinoIcons.trash,
                        tier: tier,
                        insideGlass: true,
                        destructive: true,
                        enabled: !actionBusy,
                        onTap: () async {
                          setSheetState(() => actionBusy = true);
                          try {
                            final msg = await port.uninstallHubSkill(entry.name);
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              isInstalled = false;
                              statusMsg = msg;
                            });
                            if (mounted) {
                              _hubStatusMessages[entry.identifier] = msg;
                              unawaited(_loadAll(silent: true));
                            }
                          } catch (e) {
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              statusMsg = '卸载失败：$e';
                            });
                          }
                        },
                      ),
                      GrassBagPrimaryGlassButton(
                        label: actionBusy ? '更新中…' : '更新技能',
                        icon: CupertinoIcons.arrow_down_circle,
                        tier: tier,
                        insideGlass: true,
                        enabled: !actionBusy,
                        onTap: () async {
                          setSheetState(() => actionBusy = true);
                          try {
                            final msg = await port.updateHubSkill(entry.name);
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              statusMsg = msg;
                            });
                            if (mounted) {
                              _hubStatusMessages[entry.identifier] = msg;
                              unawaited(_loadAll(silent: true));
                            }
                          } catch (e) {
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              statusMsg = '更新失败：$e';
                            });
                          }
                        },
                      ),
                    ] else
                      GrassBagPrimaryGlassButton(
                        label: blocked
                            ? '已被安全策略拦截'
                            : (actionBusy
                                ? '安装中…'
                                : (scan?.policy.toLowerCase() == 'ask'
                                    ? '确认风险并安装'
                                    : '一键安装')),
                        icon: blocked
                            ? CupertinoIcons.shield_slash_fill
                            : CupertinoIcons.cloud_download_fill,
                        tier: tier,
                        insideGlass: true,
                        enabled: !actionBusy && !blocked && scan != null,
                        onTap: () async {
                          setSheetState(() => actionBusy = true);
                          try {
                            final msg = await port.installHubSkill(
                              entry.identifier,
                              source: entry.source,
                              confirmationToken: scan?.confirmationToken,
                            );
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              isInstalled = true;
                              statusMsg = msg;
                            });
                            if (mounted) {
                              _hubStatusMessages[entry.identifier] = msg;
                              unawaited(_loadAll(silent: true));
                            }
                          } catch (e) {
                            if (!ctx.mounted) return;
                            setSheetState(() {
                              actionBusy = false;
                              statusMsg = '安装失败：$e';
                            });
                          }
                        },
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

  Future<void> _toggleCuratorPaused() async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('curator-pause')) return;
    final nextPaused = !_curator.paused;
    setState(() => _busyKeys.add('curator-pause'));
    try {
      await port.setCuratorPaused(nextPaused);
      if (!mounted) return;
      setState(() {
        _curator = _curator.copyWith(paused: nextPaused);
        _busyKeys.remove('curator-pause');
      });
      ref.read(appProvider.notifier).showToast(
            nextPaused ? '已暂停后台自进化整理' : '已恢复后台自进化整理',
            tone: ToastTone.info,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('curator-pause'));
      ref.read(appProvider.notifier).showToast('切换整理状态失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _runCuratorNow() async {
    final port = _resolvePort();
    if (port == null || _busyKeys.contains('curator-run')) return;
    setState(() => _busyKeys.add('curator-run'));
    try {
      final msg = await port.runCuratorNow();
      if (!mounted) return;
      setState(() => _busyKeys.remove('curator-run'));
      ref.read(appProvider.notifier).showToast(msg, tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('curator-run'));
      ref.read(appProvider.notifier).showToast('立即整理失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _openLearningNodeSheet(KernelLearningNode node) async {
    final port = _resolvePort();
    if (port == null) return;
    KernelLearningNode detail = node;
    try {
      detail = await port.loadLearningNode(node.id);
    } catch (_) {}
    if (!mounted) return;

    final titleCtrl = TextEditingController(text: detail.title);
    final summaryCtrl = TextEditingController(text: detail.summary);
    final contentCtrl = TextEditingController(text: detail.content);

    await showGrassBagSheet<void>(
      context,
      title: '学习节点详情',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var busy = false;
        var archived = detail.archived;
        return StatefulBuilder(
          builder: (_, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  GrassBagFeatureStatusPill(
                    label: detail.kind,
                    tone: GrassBagFeatureStatusTone.primary,
                    compact: true,
                  ),
                  if (archived)
                    const GrassBagFeatureStatusPill(
                      label: '已归档',
                      tone: GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                  for (final tag in detail.tags)
                    GrassBagFeatureStatusPill(
                      label: '#$tag',
                      tone: GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Text('节点标题', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: titleCtrl,
                insideGlass: true,
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('摘要', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: summaryCtrl,
                insideGlass: true,
                maxLines: 3,
                fontSize: 13,
              ),
              const SizedBox(height: 10),
              Text('沉淀正文', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: contentCtrl,
                insideGlass: true,
                minLines: 4,
                maxLines: 10,
                fontSize: 12.5,
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  GrassBagSecondaryGlassButton(
                    label: '删除',
                    icon: CupertinoIcons.trash,
                    tier: tier,
                    insideGlass: true,
                    destructive: true,
                    enabled: !busy,
                    onTap: () async {
                      final ok = await showGrassBagConfirmDialog(
                        sheetCtx,
                        title: '删除学习节点？',
                        message: '删除后「${detail.title}」将从学习图谱中永久移除。',
                        confirmLabel: '删除',
                        isDestructive: true,
                      );
                      if (!ok || !sheetCtx.mounted) return;
                      setSheetState(() => busy = true);
                      try {
                        await port.deleteLearningNode(detail.id);
                        if (!sheetCtx.mounted) return;
                        Navigator.of(sheetCtx).pop();
                        if (mounted) {
                          ref.read(appProvider.notifier).showToast('已删除学习节点', tone: ToastTone.info);
                          unawaited(_loadAll(silent: true));
                        }
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => busy = false);
                        ref.read(appProvider.notifier).showToast('删除失败：$e', tone: ToastTone.error);
                      }
                    },
                  ),
                  GrassBagSecondaryGlassButton(
                    label: archived ? '取消归档' : '归档',
                    icon: CupertinoIcons.archivebox,
                    tier: tier,
                    insideGlass: true,
                    enabled: !busy,
                    onTap: () async {
                      setSheetState(() => busy = true);
                      try {
                        await port.updateLearningNode(
                          detail.id,
                          archived: !archived,
                        );
                        if (!sheetCtx.mounted) return;
                        setSheetState(() {
                          archived = !archived;
                          busy = false;
                        });
                        if (mounted) unawaited(_loadAll(silent: true));
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => busy = false);
                        ref.read(appProvider.notifier).showToast('更新归档失败：$e', tone: ToastTone.error);
                      }
                    },
                  ),
                  GrassBagPrimaryGlassButton(
                    label: busy ? '保存中…' : '保存修改',
                    icon: CupertinoIcons.checkmark_alt,
                    tier: tier,
                    insideGlass: true,
                    enabled: !busy,
                    onTap: () async {
                      setSheetState(() => busy = true);
                      try {
                        await port.updateLearningNode(
                          detail.id,
                          title: titleCtrl.text.trim(),
                          summary: summaryCtrl.text.trim(),
                          content: contentCtrl.text,
                        );
                        if (!sheetCtx.mounted) return;
                        Navigator.of(sheetCtx).pop();
                        if (mounted) {
                          ref.read(appProvider.notifier).showToast('已更新学习节点', tone: ToastTone.ok);
                          unawaited(_loadAll(silent: true));
                        }
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => busy = false);
                        ref.read(appProvider.notifier).showToast('保存失败：$e', tone: ToastTone.error);
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );

    titleCtrl.dispose();
    summaryCtrl.dispose();
    contentCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          skillsCap: s.kernel.capabilities.skillsManagement,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final port = _resolvePort();
    final canUse = widget.skillsPortOverride != null || slice.skillsCap;

    final enabledCount = _installed.where((s) => s.enabled).length;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints:
                        BoxConstraints(maxWidth: isWide ? 760 : double.infinity),
                    child: RefreshIndicator.adaptive(
                      edgeOffset: topPad + 74,
                      onRefresh: () => _loadAll(silent: true),
                      child: CustomScrollView(
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        slivers: [
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              16,
                              topPad + 76,
                              16,
                              32 + botPad,
                            ),
                            sliver: SliverToBoxAdapter(
                              child: !canUse
                                  ? GrassBagFeatureEmptyCard(
                                      icon: CupertinoIcons.wand_stars,
                                      title: '当前内核未开放技能中心',
                                      subtitle: '切换至支持技能管理与安全市场的主机后将自动点亮。',
                                      tier: slice.glassTier,
                                    )
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        GrassBagLiquidSegmentedControl(
                                          labels: [
                                            '已装技能 (${_installed.length})',
                                            '技能市场',
                                            '自进化图谱',
                                          ],
                                          selectedIndex: _tabIndex,
                                          tier: slice.glassTier,
                                          onSelected: (i) {
                                            if (i == _tabIndex) return;
                                            setState(() {
                                              _tabDirection =
                                                  i > _tabIndex ? 1 : -1;
                                              _tabIndex = i;
                                            });
                                          },
                                        ),
                                        const SizedBox(height: 14),
                                        if (_loadError != null) ...[
                                          GrassBagStatusBanner(
                                            tone: GrassBagBannerTone.error,
                                            icon: CupertinoIcons
                                                .exclamationmark_triangle_fill,
                                            title: '同步技能中心失败',
                                            message: _loadError!,
                                            borderRadius: 18,
                                            trailing:
                                                GrassBagSecondaryGlassButton(
                                              label: '重试',
                                              height: 30,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 10,
                                              ),
                                              tier: slice.glassTier,
                                              insideGlass: true,
                                              onTap: () => unawaited(_loadAll()),
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                        ],
                                        if (_loading)
                                          const Padding(
                                            padding: EdgeInsets.symmetric(
                                              vertical: 48,
                                            ),
                                            child: Center(
                                              child: GrassBagActivityIndicator(
                                                radius: 13,
                                              ),
                                            ),
                                          )
                                        else if (port == null)
                                          GrassBagFeatureEmptyCard(
                                            icon: CupertinoIcons
                                                .wifi_exclamationmark,
                                            title: '尚未连接到远程主机',
                                            subtitle:
                                                '恢复连接后可管理本地技能、执行市场安全扫描与查看学习图谱。',
                                            tier: slice.glassTier,
                                          )
                                        else
                                          GrassBagDirectionalTabSwitcher(
                                            direction: _tabDirection,
                                            duration: const Duration(
                                              milliseconds: 180,
                                            ),
                                            child: switch (_tabIndex) {
                                              0 => _buildInstalledTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              1 => _buildHubTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              _ => _buildLearningGraphTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                            },
                                          ),
                                      ],
                                    ),
                            ),
                          ),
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
                  title: '技能中心',
                  subtitle: '$enabledCount/${_installed.length} 技能启用 · 隔离区安全扫描',
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: canUse && port != null
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagGlassCircleButton(
                              icon: CupertinoIcons.arrow_2_circlepath,
                              tooltip: '热重载技能',
                              tier: slice.glassTier,
                              useOwnLayer: false,
                              onTap: () => unawaited(_reloadSkills()),
                            ),
                            const SizedBox(width: 8),
                            GrassBagGlassCircleButton(
                              icon: CupertinoIcons.add,
                              tooltip: '新建技能',
                              tier: slice.glassTier,
                              useOwnLayer: false,
                              onTap: () => unawaited(_openCreateSkillSheet()),
                            ),
                          ],
                        )
                      : null,
                ),
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInstalledTab(GrassBagTokens t, GrassBagGlassTier tier) {
    if (_installed.isEmpty) {
      return GrassBagFeatureEmptyCard(
        key: const ValueKey('skills-installed-empty'),
        icon: CupertinoIcons.sparkles,
        title: '暂无已安装技能',
        subtitle: '可前往「技能市场」安全安装，或点击右上角「+」新建专属 SKILL.md。',
        actionLabel: '浏览技能市场',
        actionIcon: CupertinoIcons.compass_fill,
        primaryAction: true,
        tier: tier,
        onAction: () => setState(() {
          _tabDirection = 1;
          _tabIndex = 1;
        }),
      );
    }

    return Column(
      key: const ValueKey('skills-tab-installed'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final skill in _installed) ...[
          _buildInstalledSkillCard(t, tier, skill),
          const SizedBox(height: 11),
        ],
      ],
    );
  }

  Widget _buildInstalledSkillCard(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelSkillEntry skill,
  ) {
    final sourceTone = switch (skill.source.toLowerCase()) {
      'bundled' || 'official' => GrassBagFeatureStatusTone.primary,
      'hub' || 'market' => GrassBagFeatureStatusTone.success,
      'external' => GrassBagFeatureStatusTone.warning,
      _ => GrassBagFeatureStatusTone.neutral,
    };

    return GrassBagCard(
      key: ValueKey('installed-skill-${skill.name}'),
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GrassBagFrostedIconBadge(
                icon: skill.locked
                    ? CupertinoIcons.lock_shield_fill
                    : CupertinoIcons.wand_stars,
                accent: skill.locked
                    ? t.warn
                    : (skill.enabled ? t.primary : t.text3),
                size: 38,
                borderRadius: 11.5,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            skill.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        GrassBagFeatureStatusPill(
                          label: _localizeSkillSource(skill.source),
                          tone: sourceTone,
                          compact: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      skill.description.isNotEmpty
                          ? skill.description
                          : '点击查看并在线编辑 SKILL.md',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.36,
                        color: t.text2,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              GrassBagLiquidSwitch(
                key: ValueKey('skill-enable-switch-${skill.name}'),
                value: skill.enabled,
                tier: tier,
                onChanged: (v) => unawaited(_toggleSkill(skill, v)),
              ),
            ],
          ),
          const SizedBox(height: 11),
          GrassBagFresnelGlassSurface(
            borderRadius: 13,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            child: Row(
              children: [
                Icon(
                  skill.locked
                      ? CupertinoIcons.lock_fill
                      : CupertinoIcons.lock_open,
                  size: 13.5,
                  color: skill.locked ? t.warn : t.text3,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    skill.locked
                        ? '已加锁 · 防止 Agent 自进化覆写'
                        : '加锁保护（防 Agent 自进化覆写）',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          skill.locked ? FontWeight.w600 : FontWeight.w500,
                      color: skill.locked ? t.warn : t.text2,
                    ),
                  ),
                ),
                GrassBagLiquidSwitch(
                  key: ValueKey('skill-lock-switch-${skill.name}'),
                  value: skill.locked,
                  activeColor: t.warn,
                  tier: tier,
                  onChanged: (v) => unawaited(_toggleSkillLock(skill, v)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              if (skill.usageCount > 0 || skill.lastUsedAt.isNotEmpty)
                Expanded(
                  child: Text(
                    [
                      if (skill.usageCount > 0) '调用 ${skill.usageCount} 次',
                      if (skill.lastUsedAt.isNotEmpty)
                        '最近 ${skill.lastUsedAt}',
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                )
              else
                Expanded(
                  child: Text(
                    '尚未调用记录',
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                ),
              GrassBagSecondaryGlassButton(
                label: '编辑 SKILL.md',
                icon: CupertinoIcons.doc_text,
                height: 31,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openSkillEditorSheet(skill)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildHubTab(GrassBagTokens t, GrassBagGlassTier tier) {
    return Column(
      key: const ValueKey('skills-tab-hub'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGlassSearchBar(
          controller: _hubSearchCtrl,
          placeholder: '搜索 7 源技能市场（如 git-review、docker、sql）',
          tier: tier,
          insideGlass: true,
          onSubmitted: (_) => unawaited(_searchHub()),
          onChanged: (val) {
            if (val.isEmpty) unawaited(_searchHub());
          },
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 7),
                child: GrassBagFilterChip(
                  label: '全部 7 源',
                  selected: _selectedHubSource.isEmpty,
                  onTap: () => unawaited(_searchHub(sourceOverride: '')),
                ),
              ),
              for (final src in _hubSources)
                Padding(
                  padding: const EdgeInsets.only(right: 7),
                  child: GrassBagFilterChip(
                    label: src.count != null
                        ? '${src.displayName} (${src.count})'
                        : src.displayName,
                    selected: _selectedHubSource == src.id,
                    onTap: () => unawaited(_searchHub(sourceOverride: src.id)),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (_searchingHub)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 36),
            child: Center(child: GrassBagActivityIndicator(radius: 12)),
          )
        else if (_hubResults.isEmpty)
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.search,
            title: '未找到匹配的社区技能',
            subtitle: '尝试更换关键词或切换至「全部 7 源」重新检索。',
            actionLabel: '重新加载推荐',
            tier: tier,
            onAction: () {
              _hubSearchCtrl.clear();
              unawaited(_searchHub(sourceOverride: ''));
            },
          )
        else
          for (final item in _hubResults) ...[
            _buildHubSkillCard(t, tier, item),
            const SizedBox(height: 11),
          ],
      ],
    );
  }

  Widget _buildHubSkillCard(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelHubSkillEntry item,
  ) {
    final scan = _scanReports[item.identifier];
    final scanning = _busyKeys.contains('scan:${item.identifier}');
    final statusMsg = _hubStatusMessages[item.identifier];

    return GrassBagCard(
      key: ValueKey('hub-skill-${item.identifier}'),
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.cube_box_fill,
                accent: item.installed ? t.ok : t.primary,
                size: 38,
                borderRadius: 11.5,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          item.name,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: t.text,
                          ),
                        ),
                        GrassBagFeatureStatusPill(
                          label: _localizeHubSource(item.source),
                          tone: GrassBagFeatureStatusTone.primary,
                          compact: true,
                        ),
                        if (item.installed)
                          GrassBagFeatureStatusPill(
                            label: item.hasUpdate ? '可更新' : '已安装',
                            tone: item.hasUpdate
                                ? GrassBagFeatureStatusTone.warning
                                : GrassBagFeatureStatusTone.success,
                            compact: true,
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      item.description.isNotEmpty
                          ? item.description
                          : item.identifier,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.38,
                        color: t.text2,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (scan != null) ...[
            const SizedBox(height: 10),
            _QuarantineScanShieldCard(report: scan),
          ],
          if (statusMsg != null && statusMsg.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              statusMsg,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: t.ok,
              ),
            ),
          ],
          const SizedBox(height: 11),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              GrassBagSecondaryGlassButton(
                label: scanning ? '扫描中…' : '安全扫描',
                icon: CupertinoIcons.shield_lefthalf_fill,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                enabled: !scanning,
                onTap: () =>
                    unawaited(_runInlineScan(item.identifier, source: item.source)),
              ),
              GrassBagPrimaryGlassButton(
                label: item.installed ? '预览 / 管理' : '预览并安装',
                icon: item.installed
                    ? CupertinoIcons.doc_text
                    : CupertinoIcons.cloud_download,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 13),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openHubDetailAndScanSheet(item)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLearningGraphTab(GrassBagTokens t, GrassBagGlassTier tier) {
    final pausing = _busyKeys.contains('curator-pause');
    final runningNow = _busyKeys.contains('curator-run') || _curator.running;

    return Column(
      key: const ValueKey('skills-tab-learning'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Curator Status Card
        GrassBagCard(
          key: const ValueKey('skills-curator-card'),
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.sparkles,
                    accent: _curator.paused ? t.warn : t.ok,
                    size: 40,
                    borderRadius: 12,
                    iconSize: 19,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              'Curator 自进化整理引擎',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                            const SizedBox(width: 6),
                            GrassBagFeatureStatusPill(
                              label: runningNow
                                  ? '整理中'
                                  : (_curator.paused ? '已暂停' : '运行就绪'),
                              tone: runningNow
                                  ? GrassBagFeatureStatusTone.primary
                                  : (_curator.paused
                                      ? GrassBagFeatureStatusTone.warning
                                      : GrassBagFeatureStatusTone.success),
                              showDot: true,
                              pulsing: runningNow,
                              compact: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _curator.summary.isNotEmpty
                              ? _curator.summary
                              : '自动从历史会话提炼可复用技能与经验节点（已加锁技能受保护）。',
                          style: TextStyle(fontSize: 12, color: t.text2),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  GrassBagFeatureStatusPill(
                    label: '图谱节点 ${_learningNodes.length}',
                    tone: GrassBagFeatureStatusTone.neutral,
                    compact: true,
                  ),
                  if (_curator.pendingRefinements > 0)
                    GrassBagFeatureStatusPill(
                      label: '待提炼 ${_curator.pendingRefinements}',
                      tone: GrassBagFeatureStatusTone.primary,
                      compact: true,
                    ),
                  if (_curator.lastRunAt.isNotEmpty)
                    GrassBagFeatureStatusPill(
                      label: '上次：${_curator.lastRunAt}',
                      tone: GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  GrassBagSecondaryGlassButton(
                    label: pausing
                        ? '切换中…'
                        : (_curator.paused ? '恢复整理' : '暂停整理'),
                    icon: _curator.paused
                        ? CupertinoIcons.play_fill
                        : CupertinoIcons.pause_fill,
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    enabled: !pausing,
                    onTap: () => unawaited(_toggleCuratorPaused()),
                  ),
                  const SizedBox(width: 8),
                  GrassBagPrimaryGlassButton(
                    label: runningNow ? '整理中…' : '立即整理',
                    icon: CupertinoIcons.wand_stars,
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    tier: tier,
                    insideGlass: true,
                    enabled: !runningNow,
                    onTap: () => unawaited(_runCuratorNow()),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Learning Journey 学习节点（${_learningNodes.length}）',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: t.text3,
            ),
          ),
        ),
        if (_learningNodes.isEmpty)
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.graph_circle,
            title: '尚无学习图谱节点',
            subtitle: '执行「立即整理」或持续使用智能体协作后，沉淀出的模式与经验将呈现在此。',
            actionLabel: '立即触发整理',
            tier: tier,
            onAction: () => unawaited(_runCuratorNow()),
          )
        else
          for (final node in _learningNodes) ...[
            GrassBagSpringTap(
              onTap: () => unawaited(_openLearningNodeSheet(node)),
              borderRadius: 22,
              child: GrassBagCard(
                key: ValueKey('learning-node-${node.id}'),
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        GrassBagFeatureStatusPill(
                          label: node.kind,
                          tone: node.archived
                              ? GrassBagFeatureStatusTone.neutral
                              : GrassBagFeatureStatusTone.primary,
                          compact: true,
                        ),
                        if (node.archived) ...[
                          const SizedBox(width: 6),
                          const GrassBagFeatureStatusPill(
                            label: '已归档',
                            tone: GrassBagFeatureStatusTone.neutral,
                            compact: true,
                          ),
                        ],
                        const Spacer(),
                        if (node.updatedAt.isNotEmpty)
                          Text(
                            node.updatedAt,
                            style: TextStyle(fontSize: 11, color: t.text3),
                          ),
                      ],
                    ),
                    const SizedBox(height: 7),
                    Text(
                      node.title,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    if (node.summary.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        node.summary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          color: t.text2,
                        ),
                      ),
                    ],
                    if (node.tags.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final tag in node.tags.take(4))
                            GrassBagFeatureStatusPill(
                              label: '#$tag',
                              tone: GrassBagFeatureStatusTone.neutral,
                              compact: true,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
  }

  static String _localizeSkillSource(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'bundled' || 'builtin' => '内置',
      'hub' || 'market' => '市场',
      'external' => '外部',
      'official' => '官方',
      _ => '本地',
    };
  }

  static String _localizeHubSource(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'official' => '官方精选',
      'well-known' => '知名站点',
      'github' => 'GitHub',
      'lobehub' => 'LobeHub',
      'browse-sh' => 'Browse.sh',
      'url' => '自定义 URL',
      _ => raw.isEmpty ? '社区索引' : '社区索引',
    };
  }
}

/// Quarantine Security Scan Shield card highlighting verdict,
/// `critical/high/medium/low` risk bars, and `allow/ask/block` policy.
class _QuarantineScanShieldCard extends StatelessWidget {
  const _QuarantineScanShieldCard({required this.report});

  final KernelSkillScanReport report;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final verdictLower = report.verdict.toLowerCase();
    final policyLower = report.policy.toLowerCase();

    final (IconData shieldIcon, Color shieldColor, String verdictLabel) =
        switch (verdictLower) {
      'safe' || 'pass' || 'clean' => (
          CupertinoIcons.checkmark_shield_fill,
          t.ok,
          '隔离区安全通过',
        ),
      'caution' || 'warn' || 'warning' => (
          CupertinoIcons.shield_lefthalf_fill,
          t.warn,
          '存在待审风险（需确认）',
        ),
      'dangerous' || 'blocked' || 'fail' => (
          CupertinoIcons.xmark_shield_fill,
          t.err,
          '高危风险告警',
        ),
      _ => (
          CupertinoIcons.shield_fill,
          t.primary,
          '安全评估：${report.verdict}',
        ),
    };

    final (String policyLabel, GrassBagFeatureStatusTone policyTone) =
        switch (policyLower) {
      'allow' => ('策略：允许 (allow)', GrassBagFeatureStatusTone.success),
      'block' => ('策略：拦截 (block)', GrassBagFeatureStatusTone.danger),
      _ => ('策略：需确认 (ask)', GrassBagFeatureStatusTone.warning),
    };

    return GrassBagFresnelGlassSurface(
      key: const ValueKey('quarantine-scan-shield'),
      borderRadius: 16,
      innerWell: true,
      tintColor: shieldColor.withValues(alpha: t.isDark ? 0.13 : 0.08),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(shieldIcon, size: 19, color: shieldColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  verdictLabel,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: shieldColor,
                  ),
                ),
              ),
              GrassBagFeatureStatusPill(
                label: policyLabel,
                tone: policyTone,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 9),
          // 4-level risk severity bar
          Row(
            children: [
              _RiskBucketChip(
                label: '严重 ${report.criticalCount}',
                color: t.err,
                active: report.criticalCount > 0,
              ),
              const SizedBox(width: 6),
              _RiskBucketChip(
                label: '高危 ${report.highCount}',
                color: const Color(0xFFEA580C),
                active: report.highCount > 0,
              ),
              const SizedBox(width: 6),
              _RiskBucketChip(
                label: '中危 ${report.mediumCount}',
                color: t.warn,
                active: report.mediumCount > 0,
              ),
              const SizedBox(width: 6),
              _RiskBucketChip(
                label: '低危 ${report.lowCount}',
                color: t.primary,
                active: report.lowCount > 0,
              ),
            ],
          ),
          if (report.tier1Summary.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Tier-1 复核：${report.tier1Summary}',
              style: TextStyle(fontSize: 11.5, color: t.text2),
            ),
          ],
          if (report.findings.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final f in report.findings.take(3))
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(top: 5, right: 7),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: f.severity == 'critical' || f.severity == 'high'
                            ? t.err
                            : (f.severity == 'medium' ? t.warn : t.primary),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        '${f.title}${f.detail.isNotEmpty ? ' — ${f.detail}' : ''}',
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.35,
                          color: t.text2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _RiskBucketChip extends StatelessWidget {
  const _RiskBucketChip({
    required this.label,
    required this.color,
    required this.active,
  });

  final String label;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 4.5, horizontal: 4),
        decoration: ShapeDecoration(
          color: active
              ? color.withValues(alpha: t.isDark ? 0.22 : 0.14)
              : (t.isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04)),
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(9),
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: active ? color : t.text3,
          ),
        ),
      ),
    );
  }
}
