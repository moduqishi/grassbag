import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven native Apple Liquid Glass Multi-Profile, Secrets & Compute
/// Operations Center (`capabilities.runtimeProfiles || capabilities.envSecretsManagement || capabilities.globalUsageInsights`).
///
/// Three segments:
/// 0. 多实例 Profile — switch profile, edit SOUL.md / description (w/ AI auto-describe) / model / disabled skills, create & export
/// 1. 环境变量密钥 — grouped redacted `.env` secrets (`channel_managed` read-only badge), rate-limited reveal (5/30s, auto-mask on leave), CRUD
/// 2. 算力与运维 — Toolsets toggles, 6 terminal execution backend probes, GPU/VRAM + GGUF local model lifecycle & HF search, system stats, logs, Doctor/Security Audit & Self-Update
class ProfilesAndEnvPage extends ConsumerStatefulWidget {
  const ProfilesAndEnvPage({
    super.key,
    this.initialTabIndex = 0,
    this.profilesPortOverride,
    this.systemOpsPortOverride,
  });

  final int initialTabIndex;
  final KernelProfilesPort? profilesPortOverride;
  final KernelSystemOpsPort? systemOpsPortOverride;

  @override
  ConsumerState<ProfilesAndEnvPage> createState() => _ProfilesAndEnvPageState();
}

class _ProfilesAndEnvPageState extends ConsumerState<ProfilesAndEnvPage> {
  late int _tabIndex;
  int _tabDirection = 1;

  bool _loading = true;
  String? _loadError;

  // Tab 0: Profiles
  List<KernelRuntimeProfile> _profiles = const <KernelRuntimeProfile>[];

  // Tab 1: Env Secrets
  List<KernelEnvSecretEntry> _envSecrets = const <KernelEnvSecretEntry>[];
  final Map<String, String> _revealedSecrets = <String, String>{};
  int? _lastRevealRemaining;

  // Tab 2: Compute & Ops
  List<KernelToolsetEntry> _toolsets = const <KernelToolsetEntry>[];
  List<KernelTerminalBackendStatus> _terminalBackends =
      const <KernelTerminalBackendStatus>[];
  KernelLocalGpuHardware _hardware = const KernelLocalGpuHardware();
  List<KernelLocalModelEntry> _installedLocalModels =
      const <KernelLocalModelEntry>[];
  List<KernelLocalModelJob> _localModelJobs = const <KernelLocalModelJob>[];
  List<KernelLocalModelEntry> _hfSearchResults = const <KernelLocalModelEntry>[];
  bool _searchingLocalModels = false;
  final TextEditingController _ggufSearchCtrl = TextEditingController();

  KernelSystemStats _systemStats = const KernelSystemStats();
  List<KernelLogEntry> _logs = const <KernelLogEntry>[];
  String _logLevelFilter = '';
  final TextEditingController _logSearchCtrl = TextEditingController();
  KernelOpsReport? _lastOpsReport;
  KernelUpdateStatus? _updateStatus;

  final Set<String> _busyKeys = <String>{};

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
    // Automatically mask any revealed secrets when leaving this page.
    _revealedSecrets.clear();
    _ggufSearchCtrl.dispose();
    _logSearchCtrl.dispose();
    super.dispose();
  }

  KernelProfilesPort? _resolveProfilesPort() =>
      widget.profilesPortOverride ?? ref.read(appProvider.notifier).profilesPort;

  KernelSystemOpsPort? _resolveOpsPort() =>
      widget.systemOpsPortOverride ??
      ref.read(appProvider.notifier).systemOpsPort;

  Future<void> _loadAll({bool silent = false}) async {
    final profilesPort = _resolveProfilesPort();
    final opsPort = _resolveOpsPort();
    if (profilesPort == null && opsPort == null) {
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
        profilesPort != null
            ? profilesPort
                .listProfiles()
                .catchError((_) => const <KernelRuntimeProfile>[])
            : Future.value(const <KernelRuntimeProfile>[]),
        profilesPort != null
            ? profilesPort
                .listEnvSecrets()
                .catchError((_) => const <KernelEnvSecretEntry>[])
            : Future.value(const <KernelEnvSecretEntry>[]),
        opsPort != null
            ? opsPort
                .listToolsets()
                .catchError((_) => const <KernelToolsetEntry>[])
            : Future.value(const <KernelToolsetEntry>[]),
        opsPort != null
            ? opsPort
                .listTerminalBackends()
                .catchError((_) => const <KernelTerminalBackendStatus>[])
            : Future.value(const <KernelTerminalBackendStatus>[]),
        opsPort != null
            ? opsPort.loadLocalComputeState().catchError(
                  (_) => (
                    hardware: const KernelLocalGpuHardware(),
                    installed: const <KernelLocalModelEntry>[],
                    jobs: const <KernelLocalModelJob>[],
                  ),
                )
            : Future.value((
                hardware: const KernelLocalGpuHardware(),
                installed: const <KernelLocalModelEntry>[],
                jobs: const <KernelLocalModelJob>[],
              )),
        opsPort != null
            ? opsPort
                .loadSystemStats()
                .catchError((_) => const KernelSystemStats())
            : Future.value(const KernelSystemStats()),
        opsPort != null
            ? opsPort
                .loadLogs(
                  lines: 50,
                  level: _logLevelFilter.isEmpty ? null : _logLevelFilter,
                  search: _logSearchCtrl.text.trim().isEmpty
                      ? null
                      : _logSearchCtrl.text.trim(),
                )
                .catchError((_) => const <KernelLogEntry>[])
            : Future.value(const <KernelLogEntry>[]),
        opsPort != null
            ? opsPort
                .checkSelfUpdate()
                .catchError((_) => const KernelUpdateStatus())
            : Future.value(const KernelUpdateStatus()),
      ]);
      if (!mounted) return;
      final compute = results[4] as ({
        KernelLocalGpuHardware hardware,
        List<KernelLocalModelEntry> installed,
        List<KernelLocalModelJob> jobs,
      });
      setState(() {
        _profiles = results[0] as List<KernelRuntimeProfile>;
        _envSecrets = results[1] as List<KernelEnvSecretEntry>;
        _toolsets = results[2] as List<KernelToolsetEntry>;
        _terminalBackends = results[3] as List<KernelTerminalBackendStatus>;
        _hardware = compute.hardware;
        _installedLocalModels = compute.installed;
        _localModelJobs = compute.jobs;
        _systemStats = results[5] as KernelSystemStats;
        _logs = results[6] as List<KernelLogEntry>;
        final upd = results[7] as KernelUpdateStatus;
        if (upd.currentVersion.isNotEmpty || upd.latestVersion.isNotEmpty) {
          _updateStatus = upd;
        }
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  // ===========================================================================
  // Profile Actions
  // ===========================================================================

  Future<void> _switchProfile(KernelRuntimeProfile profile) async {
    final port = _resolveProfilesPort();
    if (port == null || _busyKeys.contains('switch:${profile.name}')) return;
    setState(() => _busyKeys.add('switch:${profile.name}'));
    try {
      await port.switchProfile(profile.name);
      if (!mounted) return;
      setState(() {
        _profiles = _profiles
            .map((p) => p.copyWith(isActive: p.name == profile.name))
            .toList(growable: false);
        _busyKeys.remove('switch:${profile.name}');
      });
      ref.read(appProvider.notifier).setActiveHostProfile(profile.name);
      ref
          .read(appProvider.notifier)
          .showToast('已切换实例至 ${profile.displayName}', tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('switch:${profile.name}'));
      ref.read(appProvider.notifier).showToast('切换实例失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _openProfileEditorSheet(KernelRuntimeProfile profile) async {
    final port = _resolveProfilesPort();
    if (port == null) return;
    String soulText = profile.soulPreview;
    try {
      soulText = await port.loadProfileSoul(profile.name);
    } catch (_) {}
    if (!mounted) return;

    final displayNameCtrl = TextEditingController(text: profile.displayName);
    final descCtrl = TextEditingController(text: profile.description);
    final modelCtrl = TextEditingController(text: profile.model ?? '');
    final providerCtrl = TextEditingController(text: profile.provider ?? '');
    final disabledSkillsCtrl =
        TextEditingController(text: profile.disabledSkills.join(', '));
    final soulCtrl = TextEditingController(text: soulText);

    await showGrassBagSheet<void>(
      context,
      title: '编辑实例 · ${profile.displayName}',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        var saving = false;
        var generatingDesc = false;

        return StatefulBuilder(
          builder: (_, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('显示名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: displayNameCtrl,
                insideGlass: true,
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Text('角色简介', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
                  const Spacer(),
                  GrassBagSecondaryGlassButton(
                    label: generatingDesc ? '生成中…' : 'AI 自动生成简介',
                    icon: CupertinoIcons.sparkles,
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    enabled: !generatingDesc,
                    onTap: () async {
                      setSheetState(() => generatingDesc = true);
                      try {
                        final generated =
                            await port.autoDescribeProfile(profile.name);
                        if (!sheetCtx.mounted) return;
                        if (generated.isNotEmpty) {
                          descCtrl.text = generated;
                        }
                        setSheetState(() => generatingDesc = false);
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => generatingDesc = false);
                        ref
                            .read(appProvider.notifier)
                            .showToast('AI 生成简介失败：$e', tone: ToastTone.error);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: descCtrl,
                insideGlass: true,
                maxLines: 3,
                fontSize: 13,
                placeholder: '描述该实例的专长与行为风格…',
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('绑定模型', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
                        const SizedBox(height: 6),
                        GrassBagTextField(
                          controller: modelCtrl,
                          insideGlass: true,
                          monospace: true,
                          placeholder: '如 claude-sonnet-4',
                          fontSize: 12.5,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Provider', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
                        const SizedBox(height: 6),
                        GrassBagTextField(
                          controller: providerCtrl,
                          insideGlass: true,
                          monospace: true,
                          placeholder: '如 openrouter',
                          fontSize: 12.5,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text('禁用技能（逗号分隔）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: disabledSkillsCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: 'skill-a, skill-b',
                fontSize: 12.5,
              ),
              const SizedBox(height: 10),
              Text('SOUL.md 人格与指令', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: soulCtrl,
                insideGlass: true,
                monospace: true,
                minLines: 6,
                maxLines: 12,
                fontSize: 12.5,
                placeholder: '# SOUL.md\n\n定义该实例的核心性格、语气与边界…',
              ),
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
                      label: saving ? '保存中…' : '保存实例配置',
                      icon: CupertinoIcons.checkmark_alt,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        setSheetState(() => saving = true);
                        final disabled = disabledSkillsCtrl.text
                            .split(',')
                            .map((s) => s.trim())
                            .where((s) => s.isNotEmpty)
                            .toList(growable: false);
                        try {
                          await port.saveProfileSoul(
                            profile.name,
                            soulCtrl.text,
                          );
                          await port.updateProfileConfig(
                            profile.name,
                            displayName: displayNameCtrl.text.trim(),
                            description: descCtrl.text.trim(),
                            model: modelCtrl.text.trim(),
                            provider: providerCtrl.text.trim(),
                            disabledSkills: disabled,
                          );
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref.read(appProvider.notifier).showToast(
                                  '已更新实例「${profile.name}」',
                                  tone: ToastTone.ok,
                                );
                            unawaited(_loadAll(silent: true));
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() => saving = false);
                          ref
                              .read(appProvider.notifier)
                              .showToast('保存实例失败：$e', tone: ToastTone.error);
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

    displayNameCtrl.dispose();
    descCtrl.dispose();
    modelCtrl.dispose();
    providerCtrl.dispose();
    disabledSkillsCtrl.dispose();
    soulCtrl.dispose();
  }

  Future<void> _openCreateProfileSheet() async {
    final port = _resolveProfilesPort();
    if (port == null) return;
    final nameCtrl = TextEditingController();
    final displayCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final modelCtrl = TextEditingController();

    await showGrassBagSheet<void>(
      context,
      title: '新建运行时 Profile',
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
              Text('实例标识（字母/数字/连字符）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: nameCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: '例如：code-reviewer',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('显示名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: displayCtrl,
                insideGlass: true,
                placeholder: '例如：代码评审专家',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('绑定模型（可选）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: modelCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: '留空继承默认模型',
                fontSize: 12.5,
              ),
              const SizedBox(height: 10),
              Text('角色简介（可选）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: descCtrl,
                insideGlass: true,
                maxLines: 3,
                fontSize: 13,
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
                      label: saving ? '创建中…' : '创建实例',
                      icon: CupertinoIcons.add,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        final id = nameCtrl.text.trim();
                        if (id.isEmpty) {
                          setSheetState(() => err = '请填写实例标识');
                          return;
                        }
                        setSheetState(() {
                          saving = true;
                          err = null;
                        });
                        try {
                          await port.createProfile(
                            name: id,
                            displayName: displayCtrl.text.trim(),
                            description: descCtrl.text.trim(),
                            model: modelCtrl.text.trim(),
                          );
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            ref
                                .read(appProvider.notifier)
                                .showToast('已创建实例「$id」', tone: ToastTone.ok);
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
    displayCtrl.dispose();
    descCtrl.dispose();
    modelCtrl.dispose();
  }

  Future<void> _exportProfile(KernelRuntimeProfile profile) async {
    final port = _resolveProfilesPort();
    if (port == null) return;
    try {
      final exported = await port.exportProfile(profile.name);
      if (!mounted) return;
      final pretty = const JsonEncoder.withIndent('  ').convert(exported);
      await showGrassBagSheet<void>(
        context,
        title: '导出实例 · ${profile.displayName}',
        bodyBuilder: (sheetCtx) {
          final t = GrassBagTokens.of(sheetCtx);
          final tier = ref.read(appProvider).glassTier;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagFresnelGlassSurface(
                borderRadius: 14,
                innerWell: true,
                padding: const EdgeInsets.all(12),
                child: Text(
                  pretty,
                  maxLines: 14,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFamily: 'monospace',
                    color: t.text2,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              GrassBagPrimaryGlassButton(
                label: '复制导出配置 JSON',
                icon: CupertinoIcons.doc_on_clipboard,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Clipboard.setData(ClipboardData(text: pretty));
                  Navigator.of(sheetCtx).pop();
                  ref.read(appProvider.notifier).showToast(
                        '已复制 ${profile.name} 导出数据',
                        tone: ToastTone.ok,
                      );
                },
              ),
            ],
          );
        },
      );
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('导出失败：$e', tone: ToastTone.error);
    }
  }

  // ===========================================================================
  // Environment Secrets Actions
  // ===========================================================================

  Future<void> _revealSecret(KernelEnvSecretEntry entry) async {
    final port = _resolveProfilesPort();
    if (port == null || _busyKeys.contains('reveal:${entry.key}')) return;
    if (_revealedSecrets.containsKey(entry.key)) {
      setState(() => _revealedSecrets.remove(entry.key));
      return;
    }
    setState(() => _busyKeys.add('reveal:${entry.key}'));
    try {
      final result = await port.revealEnvSecret(entry.key);
      if (!mounted) return;
      setState(() {
        _revealedSecrets[entry.key] = result.value;
        _lastRevealRemaining = result.remainingQuota;
        _busyKeys.remove('reveal:${entry.key}');
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('reveal:${entry.key}'));
      final text = e.toString();
      final isRateLimited = text.contains('429') || text.contains('rate_limit');
      ref.read(appProvider.notifier).showToast(
            isRateLimited
                ? '明文查看触发安全限流（每 30 秒最多 5 次），请稍后再试'
                : '查看明文失败：$e',
            tone: ToastTone.warn,
          );
    }
  }

  Future<void> _openEnvSecretEditorSheet({KernelEnvSecretEntry? existing}) async {
    final port = _resolveProfilesPort();
    if (port == null) return;
    final keyCtrl = TextEditingController(text: existing?.key ?? '');
    final valueCtrl = TextEditingController();
    await showGrassBagSheet<void>(
      context,
      title: existing == null ? '新增环境变量密钥' : '更新密钥 · ${existing.key}',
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
              Text('变量名', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: keyCtrl,
                insideGlass: true,
                monospace: true,
                readOnly: existing != null,
                placeholder: '例如：OPENAI_API_KEY',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('密钥值', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: valueCtrl,
                insideGlass: true,
                monospace: true,
                obscureText: true,
                placeholder: '输入新的密钥值（将安全写入远端 .env）',
                fontSize: 13.5,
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
                      label: saving ? '写入中…' : '保存密钥',
                      icon: CupertinoIcons.checkmark_alt,
                      tier: tier,
                      insideGlass: true,
                      enabled: !saving,
                      onTap: () async {
                        final k = keyCtrl.text.trim();
                        final v = valueCtrl.text.trim();
                        if (k.isEmpty || v.isEmpty) {
                          setSheetState(() => err = '请完整填写变量名和密钥值');
                          return;
                        }
                        setSheetState(() {
                          saving = true;
                          err = null;
                        });
                        try {
                          await port.setEnvSecret(k, v);
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            _revealedSecrets.remove(k);
                            ref
                                .read(appProvider.notifier)
                                .showToast('已更新密钥 $k', tone: ToastTone.ok);
                            unawaited(_loadAll(silent: true));
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() {
                            saving = false;
                            err = '保存失败：$e';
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
    keyCtrl.dispose();
    valueCtrl.dispose();
  }

  Future<void> _deleteSecret(KernelEnvSecretEntry entry) async {
    final port = _resolveProfilesPort();
    if (port == null || entry.channelManaged) return;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '删除密钥 ${entry.key}？',
      message: '删除后依赖该变量的模型或工具将无法继续调用。',
      confirmLabel: '删除',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await port.deleteEnvSecret(entry.key);
      if (!mounted) return;
      _revealedSecrets.remove(entry.key);
      ref
          .read(appProvider.notifier)
          .showToast('已移除密钥 ${entry.key}', tone: ToastTone.info);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('删除密钥失败：$e', tone: ToastTone.error);
    }
  }

  // ===========================================================================
  // Compute & System Ops Actions
  // ===========================================================================

  Future<void> _toggleToolset(KernelToolsetEntry toolset, bool enabled) async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('toolset:${toolset.name}')) return;
    setState(() {
      _busyKeys.add('toolset:${toolset.name}');
      _toolsets = _toolsets
          .map((e) => e.name == toolset.name ? e.copyWith(enabled: enabled) : e)
          .toList(growable: false);
    });
    try {
      await port.toggleToolset(toolset.name, enabled: enabled);
      if (!mounted) return;
      setState(() => _busyKeys.remove('toolset:${toolset.name}'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyKeys.remove('toolset:${toolset.name}');
        _toolsets = _toolsets
            .map((e) =>
                e.name == toolset.name ? e.copyWith(enabled: !enabled) : e)
            .toList(growable: false);
      });
      ref
          .read(appProvider.notifier)
          .showToast('切换工具集失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _selectTerminalBackend(KernelTerminalBackendStatus b) async {
    final port = _resolveOpsPort();
    if (port == null || b.active || b.status == 'unavailable') return;
    setState(() => _busyKeys.add('backend:${b.id}'));
    try {
      await port.selectTerminalBackend(b.id);
      if (!mounted) return;
      setState(() => _busyKeys.remove('backend:${b.id}'));
      ref
          .read(appProvider.notifier)
          .showToast('已切换执行后端为 ${b.displayName}', tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('backend:${b.id}'));
      ref
          .read(appProvider.notifier)
          .showToast('切换执行后端失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _ejectVram() async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('eject-vram')) return;
    setState(() => _busyKeys.add('eject-vram'));
    try {
      await port.ejectLocalModel();
      if (!mounted) return;
      setState(() => _busyKeys.remove('eject-vram'));
      ref.read(appProvider.notifier).showToast('已卸载本地模型并释放显存', tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('eject-vram'));
      ref.read(appProvider.notifier).showToast('释放显存失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _activateLocalModel(KernelLocalModelEntry model) async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('activate:${model.id}')) return;
    setState(() => _busyKeys.add('activate:${model.id}'));
    try {
      await port.activateLocalModel(model.id);
      if (!mounted) return;
      setState(() => _busyKeys.remove('activate:${model.id}'));
      ref
          .read(appProvider.notifier)
          .showToast('已激活本地模型 ${model.name}', tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('activate:${model.id}'));
      ref.read(appProvider.notifier).showToast('激活模型失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _searchLocalGguf() async {
    final port = _resolveOpsPort();
    final q = _ggufSearchCtrl.text.trim();
    if (port == null || q.isEmpty) return;
    setState(() => _searchingLocalModels = true);
    try {
      final results = await port.searchLocalModels(q);
      if (!mounted) return;
      setState(() {
        _hfSearchResults = results;
        _searchingLocalModels = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _searchingLocalModels = false);
      ref.read(appProvider.notifier).showToast('搜索 GGUF 失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _downloadLocalModel(KernelLocalModelEntry model) async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('dl:${model.id}')) return;
    setState(() => _busyKeys.add('dl:${model.id}'));
    try {
      await port.downloadLocalModel(model);
      if (!mounted) return;
      setState(() => _busyKeys.remove('dl:${model.id}'));
      ref
          .read(appProvider.notifier)
          .showToast('已开始下载 ${model.name}', tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('dl:${model.id}'));
      ref.read(appProvider.notifier).showToast('发起下载失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _toggleDownloadJob(KernelLocalModelJob job) async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('job:${job.id}')) return;
    setState(() => _busyKeys.add('job:${job.id}'));
    try {
      if (job.status == 'paused') {
        await port.resumeLocalModelDownload(job.id);
      } else {
        await port.pauseLocalModelDownload(job.id);
      }
      if (!mounted) return;
      setState(() => _busyKeys.remove('job:${job.id}'));
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('job:${job.id}'));
      ref.read(appProvider.notifier).showToast('更新下载状态失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _refreshLogsOnly() async {
    final port = _resolveOpsPort();
    if (port == null) return;
    try {
      final logs = await port.loadLogs(
        lines: 60,
        level: _logLevelFilter.isEmpty ? null : _logLevelFilter,
        search: _logSearchCtrl.text.trim().isEmpty
            ? null
            : _logSearchCtrl.text.trim(),
      );
      if (mounted) setState(() => _logs = logs);
    } catch (_) {}
  }

  Future<void> _runOpsDiagnostic({required bool securityAudit}) async {
    final port = _resolveOpsPort();
    final key = securityAudit ? 'ops-audit' : 'ops-doctor';
    if (port == null || _busyKeys.contains(key)) return;
    setState(() => _busyKeys.add(key));
    try {
      final report =
          securityAudit ? await port.runSecurityAudit() : await port.runDoctor();
      if (!mounted) return;
      setState(() {
        _lastOpsReport = report;
        _busyKeys.remove(key);
      });
      ref.read(appProvider.notifier).showToast(
            report.summary,
            tone: report.ok ? ToastTone.ok : ToastTone.warn,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove(key));
      ref.read(appProvider.notifier).showToast('诊断执行失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _checkSelfUpdate() async {
    final port = _resolveOpsPort();
    if (port == null || _busyKeys.contains('ops-update')) return;
    setState(() => _busyKeys.add('ops-update'));
    try {
      final upd = await port.checkSelfUpdate();
      if (!mounted) return;
      setState(() {
        _updateStatus = upd;
        _busyKeys.remove('ops-update');
      });
      ref.read(appProvider.notifier).showToast(
            upd.updateAvailable
                ? '发现新版本 ${upd.latestVersion}'
                : '当前版本 ${upd.currentVersion} 已是最新',
            tone: upd.updateAvailable ? ToastTone.info : ToastTone.ok,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove('ops-update'));
      ref.read(appProvider.notifier).showToast('检查更新失败：$e', tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          canProfiles: s.kernel.capabilities.runtimeProfiles,
          canEnv: s.kernel.capabilities.envSecretsManagement,
          canOps: s.kernel.capabilities.globalUsageInsights,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final canUse = widget.profilesPortOverride != null ||
        widget.systemOpsPortOverride != null ||
        slice.canProfiles ||
        slice.canEnv ||
        slice.canOps;
    final hasAnyPort =
        _resolveProfilesPort() != null || _resolveOpsPort() != null;

    final activeProfileName =
        _profiles.where((p) => p.isActive).firstOrNull?.displayName;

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
                                      icon: CupertinoIcons.slider_horizontal_3,
                                      title: '当前内核未开放多实例与算力中心',
                                      subtitle: '切换至支持多 Profile、环境变量与远程算力的主机后将自动点亮。',
                                      tier: slice.glassTier,
                                    )
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        GrassBagLiquidSegmentedControl(
                                          labels: const [
                                            '多实例 Profile',
                                            '环境变量密钥',
                                            '算力与运维',
                                          ],
                                          selectedIndex: _tabIndex,
                                          tier: slice.glassTier,
                                          onSelected: (i) {
                                            if (i == _tabIndex) return;
                                            if (_tabIndex == 1 && i != 1) {
                                              _revealedSecrets.clear();
                                            }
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
                                            title: '同步实例与算力状态失败',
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
                                        else if (!hasAnyPort)
                                          GrassBagFeatureEmptyCard(
                                            icon: CupertinoIcons
                                                .wifi_exclamationmark,
                                            title: '尚未连接到远程主机',
                                            subtitle:
                                                '连接在线主机后即可切换 Profile、管理脱敏密钥与监控远端 GPU 显存。',
                                            tier: slice.glassTier,
                                          )
                                        else
                                          GrassBagDirectionalTabSwitcher(
                                            direction: _tabDirection,
                                            duration: const Duration(
                                              milliseconds: 180,
                                            ),
                                            child: switch (_tabIndex) {
                                              0 => _buildProfilesTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              1 => _buildEnvSecretsTab(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                              _ => _buildComputeOpsTab(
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
                  title: '多实例与密钥算力',
                  subtitle: activeProfileName != null
                      ? '当前实例：$activeProfileName'
                      : 'Profile · 密钥 · 本地显存与运维',
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新状态',
                    tier: slice.glassTier,
                    useOwnLayer: false,
                    onTap: () => unawaited(_loadAll()),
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

  // ===========================================================================
  // Tab 0: Multi-Instance Profiles
  // ===========================================================================

  Widget _buildProfilesTab(GrassBagTokens t, GrassBagGlassTier tier) {
    return Column(
      key: const ValueKey('profiles-tab-instances'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '远程运行实例（${_profiles.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.text3,
                ),
              ),
            ),
            GrassBagPrimaryGlassButton(
              label: '新建 Profile',
              icon: CupertinoIcons.add,
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              tier: tier,
              insideGlass: true,
              onTap: () => unawaited(_openCreateProfileSheet()),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (_profiles.isEmpty)
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.person_2_fill,
            title: '暂无远程 Profile',
            subtitle: '每个 Profile 拥有独立配置、记忆与人格设定，适合拆分研发、运维与日常助手。',
            actionLabel: '新建 Profile',
            actionIcon: CupertinoIcons.add,
            primaryAction: true,
            tier: tier,
            onAction: () => unawaited(_openCreateProfileSheet()),
          )
        else
          for (final p in _profiles) ...[
            _buildProfileCard(t, tier, p),
            const SizedBox(height: 11),
          ],
      ],
    );
  }

  Widget _buildProfileCard(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelRuntimeProfile p,
  ) {
    final switching = _busyKeys.contains('switch:${p.name}');
    return GrassBagCard(
      key: ValueKey('runtime-profile-${p.name}'),
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.person_crop_rectangle_fill,
                accent: p.isActive ? t.ok : t.primary,
                size: 40,
                borderRadius: 12,
                iconSize: 19,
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
                          p.displayName,
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.25,
                            color: t.text,
                          ),
                        ),
                        if (p.isActive)
                          const GrassBagFeatureStatusPill(
                            label: '当前激活',
                            tone: GrassBagFeatureStatusTone.success,
                            showDot: true,
                            compact: true,
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      p.description.isNotEmpty
                          ? p.description
                          : '独立隔离配置、SOUL.md 与记忆空间（${p.name}）',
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
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (p.model != null && p.model!.isNotEmpty)
                GrassBagFeatureStatusPill(
                  label: p.provider != null && p.provider!.isNotEmpty
                      ? '${p.provider} / ${p.model}'
                      : p.model!,
                  tone: GrassBagFeatureStatusTone.primary,
                  icon: CupertinoIcons.sparkles,
                  compact: true,
                ),
              GrassBagFeatureStatusPill(
                label: '技能 ${p.skillsCount}',
                tone: GrassBagFeatureStatusTone.neutral,
                compact: true,
              ),
              GrassBagFeatureStatusPill(
                label: '工具集 ${p.toolsetsCount}',
                tone: GrassBagFeatureStatusTone.neutral,
                compact: true,
              ),
              if (p.disabledSkills.isNotEmpty)
                GrassBagFeatureStatusPill(
                  label: '禁用 ${p.disabledSkills.length} 技能',
                  tone: GrassBagFeatureStatusTone.warning,
                  compact: true,
                ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              GrassBagSecondaryGlassButton(
                label: '导出',
                icon: CupertinoIcons.share,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_exportProfile(p)),
              ),
              GrassBagSecondaryGlassButton(
                label: '编辑 SOUL / 配置',
                icon: CupertinoIcons.pencil,
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openProfileEditorSheet(p)),
              ),
              if (!p.isActive)
                GrassBagPrimaryGlassButton(
                  label: switching ? '切换中…' : '切换激活',
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  tier: tier,
                  insideGlass: true,
                  enabled: !switching,
                  onTap: () => unawaited(_switchProfile(p)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // Tab 1: Redacted `.env` Secrets
  // ===========================================================================

  Widget _buildEnvSecretsTab(GrassBagTokens t, GrassBagGlassTier tier) {
    final grouped = <String, List<KernelEnvSecretEntry>>{};
    for (final entry in _envSecrets) {
      grouped
          .putIfAbsent(entry.provider, () => <KernelEnvSecretEntry>[])
          .add(entry);
    }

    return Column(
      key: const ValueKey('profiles-tab-env'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.lock_shield_fill,
          title: '脱敏密钥保护 · 5次/30s',
          message: _lastRevealRemaining != null
              ? '明文查看受远端 5 次/30 秒限流保护（当前剩余 $_lastRevealRemaining 次），离开页面自动遮蔽。'
              : '默认仅展示脱敏片段；明文查看受 5 次/30 秒限流保护，离开页面自动遮蔽。',
          borderRadius: 18,
          padding: const EdgeInsets.all(12),
          trailing: GrassBagPrimaryGlassButton(
            label: '新增',
            icon: CupertinoIcons.add,
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            tier: tier,
            insideGlass: true,
            onTap: () => unawaited(_openEnvSecretEditorSheet()),
          ),
        ),
        const SizedBox(height: 12),
        if (_envSecrets.isEmpty)
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.lock_fill,
            title: '暂无环境变量密钥',
            subtitle: '可安全新增 Provider API Key 或自定义运行环境变量。',
            actionLabel: '新增密钥',
            actionIcon: CupertinoIcons.add,
            primaryAction: true,
            tier: tier,
            onAction: () => unawaited(_openEnvSecretEditorSheet()),
          )
        else
          for (final group in grouped.entries) ...[
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 7, top: 4),
              child: Text(
                '${group.key}（${group.value.length}）',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: t.text3,
                ),
              ),
            ),
            GrassBagCard(
              padding: const EdgeInsets.all(13),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < group.value.length; i++) ...[
                    if (i > 0)
                      Divider(height: 18, thickness: 0.5, color: t.sep),
                    _buildEnvSecretRow(t, tier, group.value[i]),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
      ],
    );
  }

  Widget _buildEnvSecretRow(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelEnvSecretEntry entry,
  ) {
    final revealed = _revealedSecrets[entry.key];
    final revealing = _busyKeys.contains('reveal:${entry.key}');

    return Column(
      key: ValueKey('env-secret-${entry.key}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                entry.key,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (entry.channelManaged)
              const GrassBagFeatureStatusPill(
                label: '频道托管只读',
                tone: GrassBagFeatureStatusTone.warning,
                icon: CupertinoIcons.lock_fill,
                compact: true,
              )
            else
              GrassBagFeatureStatusPill(
                label: entry.isSet ? '已配置' : '未设置',
                tone: entry.isSet
                    ? GrassBagFeatureStatusTone.success
                    : GrassBagFeatureStatusTone.neutral,
                compact: true,
              ),
          ],
        ),
        const SizedBox(height: 6),
        GrassBagFresnelGlassSurface(
          borderRadius: 11,
          innerWell: true,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  revealed ??
                      (entry.redactedValue.isNotEmpty
                          ? entry.redactedValue
                          : (entry.isSet ? '••••••••••••' : '（未配置）')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: revealed != null ? t.primary : t.text2,
                  ),
                ),
              ),
              if (revealed != null)
                GestureDetector(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: revealed));
                    ref.read(appProvider.notifier).showToast(
                          '已复制 ${entry.key} 明文',
                          tone: ToastTone.info,
                        );
                  },
                  child: Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Icon(
                      CupertinoIcons.doc_on_clipboard,
                      size: 14,
                      color: t.primary,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.end,
          children: [
            if (entry.isSet)
              GrassBagSecondaryGlassButton(
                label: revealing
                    ? '读取中…'
                    : (revealed != null ? '重新遮蔽' : '查看明文'),
                icon: revealed != null
                    ? CupertinoIcons.eye_slash
                    : CupertinoIcons.eye,
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                accentForeground: revealed == null,
                enabled: !revealing,
                onTap: () => unawaited(_revealSecret(entry)),
              ),
            if (!entry.channelManaged) ...[
              GrassBagSecondaryGlassButton(
                label: '修改',
                icon: CupertinoIcons.pencil,
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_openEnvSecretEditorSheet(existing: entry)),
              ),
              if (entry.isSet)
                GrassBagSecondaryGlassButton(
                  label: '删除',
                  icon: CupertinoIcons.trash,
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: tier,
                  insideGlass: true,
                  destructive: true,
                  onTap: () => unawaited(_deleteSecret(entry)),
                ),
            ],
          ],
        ),
      ],
    );
  }

  // ===========================================================================
  // Tab 2: Compute (GPU / VRAM / GGUF), Toolsets, Terminal Backends & Ops
  // ===========================================================================

  Widget _buildComputeOpsTab(GrassBagTokens t, GrassBagGlassTier tier) {
    final ejecting = _busyKeys.contains('eject-vram');
    final doctorBusy = _busyKeys.contains('ops-doctor');
    final auditBusy = _busyKeys.contains('ops-audit');
    final updateBusy = _busyKeys.contains('ops-update');

    String fmtMb(int mb) {
      if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(1)} GB';
      return '$mb MB';
    }

    return Column(
      key: const ValueKey('profiles-tab-compute'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. GPU / VRAM & Local GGUF Models Card
        GrassBagCard(
          key: const ValueKey('compute-gpu-gguf-card'),
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.gauge,
                    accent: _hardware.serverRunning ? t.ok : t.primary,
                    size: 38,
                    borderRadius: 11.5,
                    iconSize: 18,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _hardware.gpuName.isNotEmpty
                              ? _hardware.gpuName
                              : '远程 GPU 与本地 GGUF 引擎',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${_hardware.backend} · ${_hardware.serverRunning ? 'llama.cpp 运行中' : '空闲待命'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  GrassBagSecondaryGlassButton(
                    label: ejecting ? '释放中…' : '释放显存',
                    icon: CupertinoIcons.eject_fill,
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    tier: tier,
                    insideGlass: true,
                    destructive: true,
                    enabled: !ejecting,
                    onTap: () => unawaited(_ejectVram()),
                  ),
                ],
              ),
              if (_hardware.vramTotalMb > 0) ...[
                const SizedBox(height: 11),
                Row(
                  children: [
                    Text(
                      'VRAM 显存占用',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: t.text2,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${fmtMb(_hardware.vramUsedMb)} / ${fmtMb(_hardware.vramTotalMb)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: t.text2,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                GrassBagProgressBar(
                  value: _hardware.vramRatio,
                  color: _hardware.vramRatio > 0.85 ? t.warn : t.primary,
                  height: 6,
                ),
              ],
              if (_installedLocalModels.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '已装 GGUF 本地模型（${_installedLocalModels.length}）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 7),
                for (final m in _installedLocalModels) ...[
                  GrassBagFresnelGlassSurface(
                    key: ValueKey('gguf-model-${m.id}'),
                    borderRadius: 13,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 9,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                m.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                [
                                  if (m.quantization.isNotEmpty) m.quantization,
                                  if (m.formattedSize.isNotEmpty)
                                    m.formattedSize,
                                  if (m.filename.isNotEmpty) m.filename,
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (m.active)
                          const GrassBagFeatureStatusPill(
                            label: '显存加载中',
                            tone: GrassBagFeatureStatusTone.success,
                            showDot: true,
                            compact: true,
                          )
                        else
                          GrassBagPrimaryGlassButton(
                            label: _busyKeys.contains('activate:${m.id}')
                                ? '加载中…'
                                : '激活',
                            height: 29,
                            padding: const EdgeInsets.symmetric(horizontal: 11),
                            tier: tier,
                            insideGlass: true,
                            enabled: !_busyKeys.contains('activate:${m.id}'),
                            onTap: () => unawaited(_activateLocalModel(m)),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 7),
                ],
              ],
              if (_localModelJobs.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '下载队列（${_localModelJobs.length}）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
                const SizedBox(height: 6),
                for (final job in _localModelJobs) ...[
                  GrassBagFresnelGlassSurface(
                    borderRadius: 12,
                    innerWell: true,
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                job.filename.isNotEmpty
                                    ? job.filename
                                    : job.modelId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                            ),
                            Text(
                              '${(job.progress * 100).round()}%',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: t.primary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            GrassBagSecondaryGlassButton(
                              label: job.status == 'paused' ? '恢复' : '暂停',
                              height: 26,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 9),
                              tier: tier,
                              insideGlass: true,
                              onTap: () => unawaited(_toggleDownloadJob(job)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        GrassBagProgressBar(
                          value: job.progress,
                          color: job.status == 'paused' ? t.warn : t.primary,
                          height: 4.5,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
              ],
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: GrassBagTextField(
                      controller: _ggufSearchCtrl,
                      insideGlass: true,
                      placeholder: '搜索 HuggingFace GGUF 模型（如 Qwen3 / Llama）',
                      fontSize: 12.5,
                      onSubmitted: (_) => unawaited(_searchLocalGguf()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GrassBagSecondaryGlassButton(
                    label: _searchingLocalModels ? '搜索中…' : '搜索',
                    icon: CupertinoIcons.search,
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    enabled: !_searchingLocalModels,
                    onTap: () => unawaited(_searchLocalGguf()),
                  ),
                ],
              ),
              if (_hfSearchResults.isNotEmpty) ...[
                const SizedBox(height: 8),
                for (final item in _hfSearchResults.take(4)) ...[
                  GrassBagFresnelGlassSurface(
                    borderRadius: 12,
                    innerWell: true,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              if (item.quantization.isNotEmpty ||
                                  item.formattedSize.isNotEmpty)
                                Text(
                                  [item.quantization, item.formattedSize]
                                      .where((s) => s.isNotEmpty)
                                      .join(' · '),
                                  style: TextStyle(fontSize: 11, color: t.text3),
                                ),
                            ],
                          ),
                        ),
                        GrassBagPrimaryGlassButton(
                          label: _busyKeys.contains('dl:${item.id}')
                              ? '启动中…'
                              : '下载',
                          icon: CupertinoIcons.cloud_download,
                          height: 28,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          enabled: !_busyKeys.contains('dl:${item.id}'),
                          onTap: () => unawaited(_downloadLocalModel(item)),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 2. Toolsets & Terminal Execution Backends Card
        GrassBagCard(
          key: const ValueKey('compute-toolsets-backends-card'),
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '工具集开关（Toolsets）',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 8),
              if (_toolsets.isEmpty)
                Text(
                  '远端主机未上报可切换工具集。',
                  style: TextStyle(fontSize: 12, color: t.text3),
                )
              else
                for (var i = 0; i < _toolsets.length; i++) ...[
                  if (i > 0) Divider(height: 14, thickness: 0.5, color: t.sep),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  _toolsets[i].displayName,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.text,
                                  ),
                                ),
                                if (_toolsets[i].toolsCount > 0) ...[
                                  const SizedBox(width: 6),
                                  GrassBagFeatureStatusPill(
                                    label: '${_toolsets[i].toolsCount} 工具',
                                    tone: GrassBagFeatureStatusTone.neutral,
                                    compact: true,
                                  ),
                                ],
                              ],
                            ),
                            if (_toolsets[i].description.isNotEmpty)
                              Text(
                                _toolsets[i].description,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11.5, color: t.text3),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagLiquidSwitch(
                        key: ValueKey('toolset-switch-${_toolsets[i].name}'),
                        value: _toolsets[i].enabled,
                        tier: tier,
                        onChanged: (v) =>
                            unawaited(_toggleToolset(_toolsets[i], v)),
                      ),
                    ],
                  ),
                ],
              const SizedBox(height: 14),
              Divider(height: 1, thickness: 0.5, color: t.sep),
              const SizedBox(height: 12),
              Text(
                '终端执行后端实时健康探测',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final b in _terminalBackends)
                    GrassBagSpringTap(
                      enabled: b.status != 'unavailable' && !b.active,
                      onTap: () => unawaited(_selectTerminalBackend(b)),
                      borderRadius: 14,
                      child: GrassBagFresnelGlassSurface(
                        key: ValueKey('terminal-backend-${b.id}'),
                        borderRadius: 14,
                        innerWell: true,
                        tintColor: b.active
                            ? t.primary.withValues(alpha: t.isDark ? 0.22 : 0.12)
                            : null,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 8,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagStatusDot(
                              size: 6.5,
                              color: switch (b.status) {
                                'ready' => t.ok,
                                'needs_setup' => t.warn,
                                _ => t.text3,
                              },
                            ),
                            const SizedBox(width: 6),
                            Text(
                              b.displayName,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: b.active
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: b.active ? t.primary : t.text,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              b.active
                                  ? '当前'
                                  : switch (b.status) {
                                      'ready' => '就绪',
                                      'needs_setup' => '待配置',
                                      _ => '不可用',
                                    },
                              style: TextStyle(
                                fontSize: 10.5,
                                color: b.active ? t.primary : t.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 3. System Telemetry, Doctor / Security Audit / Self-Update & Logs
        GrassBagCard(
          key: const ValueKey('compute-system-ops-card'),
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.waveform_path_ecg,
                    accent: t.primary,
                    size: 36,
                    borderRadius: 11,
                    iconSize: 17,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _systemStats.hostname.isNotEmpty
                              ? '系统状态 · ${_systemStats.hostname}'
                              : '系统状态与运维诊断',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                        if (_systemStats.osLabel.isNotEmpty ||
                            _systemStats.version.isNotEmpty)
                          Text(
                            [_systemStats.osLabel, _systemStats.version]
                                .where((s) => s.isNotEmpty)
                                .join(' · '),
                            style: TextStyle(fontSize: 11.5, color: t.text3),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'CPU ${_systemStats.cpuPercent.toStringAsFixed(0)}%',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2,
                          ),
                        ),
                        const SizedBox(height: 5),
                        GrassBagProgressBar(
                          value: (_systemStats.cpuPercent / 100.0).clamp(0.0, 1.0),
                          color: t.primary,
                          height: 5.5,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _systemStats.memoryTotalMb > 0
                              ? '内存 ${fmtMb(_systemStats.memoryUsedMb)} / ${fmtMb(_systemStats.memoryTotalMb)}'
                              : '内存监控',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2,
                          ),
                        ),
                        const SizedBox(height: 5),
                        GrassBagProgressBar(
                          value: _systemStats.memoryRatio,
                          color: _systemStats.memoryRatio > 0.85 ? t.warn : t.ok,
                          height: 5.5,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GrassBagSecondaryGlassButton(
                    label: doctorBusy ? '体检中…' : '一键 Doctor',
                    icon: CupertinoIcons.heart_fill,
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    enabled: !doctorBusy,
                    onTap: () =>
                        unawaited(_runOpsDiagnostic(securityAudit: false)),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: auditBusy ? '审计中…' : '安全审计',
                    icon: CupertinoIcons.shield_lefthalf_fill,
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    enabled: !auditBusy,
                    onTap: () =>
                        unawaited(_runOpsDiagnostic(securityAudit: true)),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: updateBusy ? '检查中…' : '自更新检查',
                    icon: CupertinoIcons.arrow_up_circle,
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    tier: tier,
                    insideGlass: true,
                    accentForeground: _updateStatus?.updateAvailable == true,
                    enabled: !updateBusy,
                    onTap: () => unawaited(_checkSelfUpdate()),
                  ),
                ],
              ),
              if (_updateStatus != null) ...[
                const SizedBox(height: 10),
                GrassBagFresnelGlassSurface(
                  borderRadius: 12,
                  innerWell: true,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  child: Row(
                    children: [
                      Icon(
                        _updateStatus!.updateAvailable
                            ? CupertinoIcons.arrow_up_circle_fill
                            : CupertinoIcons.checkmark_circle_fill,
                        size: 14,
                        color:
                            _updateStatus!.updateAvailable ? t.primary : t.ok,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _updateStatus!.updateAvailable
                              ? '可更新：${_updateStatus!.currentVersion} → ${_updateStatus!.latestVersion}（${_updateStatus!.channel}）'
                              : '版本 ${_updateStatus!.currentVersion} 已是最新（${_updateStatus!.channel}）',
                          style: TextStyle(fontSize: 12, color: t.text2),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_lastOpsReport != null) ...[
                const SizedBox(height: 10),
                GrassBagFresnelGlassSurface(
                  key: const ValueKey('ops-diagnostic-report'),
                  borderRadius: 13,
                  innerWell: true,
                  tintColor: (_lastOpsReport!.ok ? t.ok : t.warn)
                      .withValues(alpha: t.isDark ? 0.14 : 0.08),
                  padding: const EdgeInsets.all(11),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${_lastOpsReport!.kind == 'security_audit' ? '安全审计报告' : 'Doctor 体检报告'} · ${_lastOpsReport!.summary}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: _lastOpsReport!.ok ? t.ok : t.warn,
                        ),
                      ),
                      for (final c in _lastOpsReport!.checks.take(6))
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            '• [${c.status.toUpperCase()}] ${c.name}${c.message.isNotEmpty ? '：${c.message}' : ''}',
                            style: TextStyle(fontSize: 11.5, color: t.text2),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Divider(height: 1, thickness: 0.5, color: t.sep),
              const SizedBox(height: 12),
              Text(
                '实时日志预览',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final lv in const <(String, String)>[
                    ('', '全部'),
                    ('INFO', 'INFO'),
                    ('WARN', 'WARN'),
                    ('ERROR', 'ERROR'),
                  ])
                    GrassBagFilterChip(
                      label: lv.$2,
                      selected: _logLevelFilter == lv.$1,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      fontSize: 11.5,
                      onTap: () {
                        setState(() => _logLevelFilter = lv.$1);
                        unawaited(_refreshLogsOnly());
                      },
                    ),
                ],
              ),
              const SizedBox(height: 8),
              GrassBagTextField(
                controller: _logSearchCtrl,
                insideGlass: true,
                placeholder: '按组件或关键词过滤日志…',
                fontSize: 12.5,
                onSubmitted: (_) => unawaited(_refreshLogsOnly()),
              ),
              const SizedBox(height: 8),
              GrassBagFresnelGlassSurface(
                borderRadius: 13,
                innerWell: true,
                padding: const EdgeInsets.all(10),
                child: _logs.isEmpty
                    ? Text(
                        '暂无匹配日志条目',
                        style: TextStyle(fontSize: 12, color: t.text3),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final entry in _logs.take(12))
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2.5),
                              child: Text(
                                '${entry.timestamp.isNotEmpty ? '[${entry.timestamp}] ' : ''}[${entry.level}] ${entry.component.isNotEmpty ? '${entry.component}: ' : ''}${entry.message}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'monospace',
                                  height: 1.35,
                                  color: entry.level == 'ERROR'
                                      ? t.err
                                      : (entry.level == 'WARN'
                                          ? t.warn
                                          : t.text2),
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
    );
  }
}
