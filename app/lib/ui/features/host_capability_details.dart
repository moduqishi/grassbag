import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart' show DomainCapability;

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';

/// A read-only projection of the current authenticated host manifest.
class HostCapabilityReport {
  const HostCapabilityReport._(this.connected, this.direct, this.domains);

  factory HostCapabilityReport(GrassBagAppState state) {
    final connected = state.isDshConnected;
    final caps = connected ? state.liveCapabilities : null;
    final direct = state.activeHost.directMode || caps?.bridgeMode == 'direct';
    return HostCapabilityReport._(
      connected,
      direct,
      direct ? const {} : caps?.domains ?? const {},
    );
  }

  final bool connected;
  final bool direct;
  final Map<String, DomainCapability> domains;

  String? get availability {
    if (domains.isEmpty) return null;
    final available = domains.values.where((entry) => entry.ok).length;
    final total = domains.length;
    return '$available/$total';
  }

  String get navigationLabel {
    final value =
        availability ?? (!connected ? '未连接' : (direct ? '直连' : '尚未收到'));
    return '能力详情 · $value';
  }

  String get emptyMessage => !connected
      ? '连接主机后可查看能力清单。'
      : (direct ? '直连模式不提供连接桥的能力清单。' : '尚未收到主机能力清单。');
}

Future<void> openHostCapabilityDetails(
    BuildContext context, String hostId) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return;
  await Navigator.of(context).push<void>(
    GrassBagPageRoute<void>(
      builder: (_) => _HostCapabilityPage(hostId: hostId),
    ),
  );
}

const _names = {
  'chat': '对话',
  'files': '文件',
  'terminal': '终端',
  'subagents': '子代理',
  'jobs': '后台任务',
  'schedule': '定时任务',
  'plugins': '插件',
  'settings': '设置',
  'experimental': '实验功能',
  'sdui': '扩展面板',
  'webTicket': '网页登录',
  'phoneTools': '手机操作',
};

class _HostCapabilityPage extends ConsumerWidget {
  const _HostCapabilityPage({required this.hostId});

  final String hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appProvider.select((s) => (
          s.activeHost,
          s.connectionPhase,
          s.liveCapabilities,
          s.glassTier,
        )));
    final state = ref.read(appProvider);
    final sameHost = state.activeHostId == hostId;
    final report = HostCapabilityReport(state);
    final availability = sameHost ? report.availability : null;
    final metrics = GbViewportMetrics.of(context);
    final t = GrassBagTokens.of(context);
    final unavailable = <Widget>[];
    final available = <Widget>[];
    if (availability != null) {
      var unknown = 0;
      for (final entry in report.domains.entries) {
        final name = _names[entry.key] ?? '其他能力 ${++unknown}';
        final capability = entry.value;
        final (status, note) =
            switch ((entry.key, capability.ok, capability.reason)) {
          ('webTicket', true, _)
              when capability.clientModulesMounted == false =>
            ('可用', '未加载客户端模块，不影响网页入口。'),
          (_, true, _) => ('可用', null),
          ('phoneTools', false, 'not-android-host') => (
              '不适用',
              '仅支持本机 Android 容器。'
            ),
          ('experimental', false, _) => ('未启用', '可选功能，不影响正常使用。'),
          ('phoneTools', false, 'disabled') => ('未启用', null),
          _ => ('暂不可用', '主机暂未提供此项。'),
        };
        (capability.ok ? available : unavailable).add(
          GrassBagListTile(
            title: Text(name),
            subtitle: Text(note == null ? status : '$status · $note'),
          ),
        );
      }
    }

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, progress) => Stack(
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      metrics.effectiveTopInset + 76,
                      16,
                      metrics.bottomSafeInset + 28,
                    ),
                    children: [
                      GrassBagCard(
                        padding: const EdgeInsets.all(16),
                        child: availability == null
                            ? Text(sameHost
                                ? report.emptyMessage
                                : '主机已切换，请从当前主机重新打开。')
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Semantics(
                                    header: true,
                                    child: Text('$availability 组可用',
                                        style: TextStyle(
                                            fontSize: 17,
                                            fontWeight: FontWeight.w600,
                                            color: t.text)),
                                  ),
                                  const SizedBox(height: 4),
                                  Text('按当前连接报告统计。总数含未启用和不适用项。',
                                      style: TextStyle(
                                          fontSize: 13, color: t.text2)),
                                ],
                              ),
                      ),
                      if (unavailable.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        GrassBagGroupedSection(
                            header: '未启用或不可用', children: unavailable),
                      ],
                      if (available.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        GrassBagGroupedSection(
                            header: '可用', children: available),
                      ],
                    ],
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '能力详情',
                  subtitle: sameHost ? state.activeHost.name : null,
                  tier: state.glassTier,
                  scrollProgressListenable: progress,
                  onBack: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
