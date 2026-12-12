import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';

void main() {
  test('VanillaDshNormalizer humanizes phone_batch, phone_scroll, and phone_virtual_display', () {
    final norm = VanillaDshNormalizer();
    final turns = norm.normalizeEvents('s-vdisp', [
      {
        'seq': 1,
        'type': 'turn/start',
        'turnId': 't-1',
        'data': {'turnId': 't-1'},
      },
      {
        'seq': 2,
        'type': 'tool/call',
        'turnId': 't-1',
        'data': {
          'callId': 'c-batch',
          'name': 'phone_batch',
          'arguments': {
            'actions': [
              {'type': 'open', 'appName': '计算器'},
              {'type': 'tap', 'nodeId': 'v3'},
              {'type': 'type', 'nodeId': 'v4', 'text': '42', 'submit': true},
            ],
          },
        },
      },
      {
        'seq': 3,
        'type': 'tool/result',
        'turnId': 't-1',
        'data': {
          'callId': 'c-batch',
          'name': 'phone_batch',
          'output': '{"ok":true,"completedSteps":3,"totalSteps":3,"appLabel":"计算器"}',
        },
      },
      {
        'seq': 4,
        'type': 'tool/call',
        'turnId': 't-1',
        'data': {
          'callId': 'c-scroll',
          'name': 'phone_scroll',
          'arguments': {'direction': 'down', 'pages': 1.5},
        },
      },
      {
        'seq': 5,
        'type': 'tool/result',
        'turnId': 't-1',
        'data': {
          'callId': 'c-scroll',
          'name': 'phone_scroll',
          'output': '{"ok":true}',
        },
      },
      {
        'seq': 6,
        'type': 'tool/call',
        'turnId': 't-1',
        'data': {
          'callId': 'c-vd',
          'name': 'phone_virtual_display',
          'arguments': {'action': 'start'},
        },
      },
      {
        'seq': 7,
        'type': 'tool/result',
        'turnId': 't-1',
        'data': {
          'callId': 'c-vd',
          'name': 'phone_virtual_display',
          'output': '{"ok":true,"active":true,"displayId":5}',
        },
      },
      {
        'seq': 8,
        'type': 'turn/end',
        'turnId': 't-1',
        'data': {'turnId': 't-1'},
      },
    ]);

    expect(turns.length, 1);
    final steps = (turns.first['steps'] as List).cast<Map<String, dynamic>>();
    expect(steps.length, 3);
    expect(steps[0]['title'], 'phone_batch · 连续执行 3 步');
    expect(steps[0]['summary'], '计算器 · 完成 3/3 步');
    expect(steps[1]['title'], 'phone_scroll · 向下滚动 (1.5页)');
    expect(steps[2]['title'], 'phone_virtual_display · 启动后台虚拟屏');
    expect(steps[2]['summary'], '虚拟屏运行中 (#5)');
  });

  test('GrassBagAppState syncs virtual display preference and live display snapshot', () {
    const initial = GrassBagAppState();
    expect(initial.phoneVirtualDisplayEnabled, isFalse);
    expect(initial.virtualDisplayActive, isFalse);
    expect(initial.virtualDisplayId, -1);

    final updated = initial.copyWith(
      phoneVirtualDisplayEnabled: true,
      virtualDisplayActive: true,
      virtualDisplayId: 4,
      virtualDisplayAppLabel: '小红书',
    );
    expect(updated.phoneVirtualDisplayEnabled, isTrue);
    expect(updated.virtualDisplayActive, isTrue);
    expect(updated.virtualDisplayId, 4);
    expect(updated.virtualDisplayAppLabel, '小红书');
  });

  test('kDefaultContainerToolkits includes pre-installed agent-cli toolkit with zstd and core CLI tools', () {
    final agentCli = kDefaultContainerToolkits.firstWhere((t) => t.id == 'agent-cli');
    expect(agentCli.installed, isTrue);
    expect(agentCli.sizeLabel, contains('已预装'));
    expect(
      agentCli.packages,
      containsAll(['zstd', 'ripgrep', 'fd-find', 'git', 'jq', 'sqlite3', 'curl', 'unzip', 'openssh-client']),
    );
  });
}
