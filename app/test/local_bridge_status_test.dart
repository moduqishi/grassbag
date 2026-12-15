import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';

void main() {
  test('older hosts and unknown native states never claim a bundled plugin', () {
    expect(const NativeRuntimeStatus().localBridgeState, LocalBridgeState.unknown);
    for (final state in [null, true, 'future']) {
      final runtime = NativeRuntimeStatus.fromMap({
        'bridgeVersion': '0.2.9',
        'localBridgeState': state,
      });
      expect(runtime.localBridgeState, LocalBridgeState.unknown);
    }
  });

  test('only interprets well-formed package version and slot archive identity', () {
    final actual = NativeRuntimeStatus.fromMap({
      'localBridgeInstalledVersion': '0.2.9-rc.1',
      'localBridgeArchiveSha256': 'a' * 64,
    });
    expect(actual.localBridgeInstalledVersion, '0.2.9-rc.1');
    expect(actual.localBridgeArchiveSha256, 'a' * 64);
    final dirty = NativeRuntimeStatus.fromMap({
      'localBridgeInstalledVersion': '../0.2.9',
      'localBridgeArchiveSha256': 360,
    });
    expect(dirty.localBridgeInstalledVersion, isEmpty);
    expect(dirty.localBridgeArchiveSha256, isEmpty);
  });

  test('startup patches preserve confirmed bridge identity and inventory receipts', () {
    final installed = NativeRuntimeStatus.fromMap({
      'localBridgeState': 'bundled',
      'localBridgeInstalledVersion': '0.2.9',
      'localBridgeArchiveSha256': 'a' * 64,
      'toolkitInventoryComplete': true,
      'installedToolkits': ['core-node', 'python-uv'],
    });
    final engineEvent = installed.copyWith(
      engineRunning: true, bridgeReady: true, bridgeHttpUrl: 'http://127.0.0.1:13117',
    );
    expect(engineEvent.localBridgeState, LocalBridgeState.bundled);
    expect(engineEvent.localBridgeInstalledVersion, '0.2.9');
    expect(engineEvent.localBridgeArchiveSha256, 'a' * 64);
    expect(engineEvent.toolkitInventoryComplete, isTrue);
    expect(engineEvent.installedToolkits, ['core-node', 'python-uv']);
    expect(installed.copyWith(), installed);
    expect(installed.copyWith().hashCode, installed.hashCode);
    expect(installed.copyWith(toolkitInventoryComplete: false), isNot(installed));
    expect(NativeRuntimeStatus.fromMap({
      'localBridgeState': 'bundled',
      'localBridgeInstalledVersion': '0.2.10',
      'localBridgeArchiveSha256': 'a' * 64,
      'toolkitInventoryComplete': true,
      'installedToolkits': ['core-node', 'python-uv'],
    }), isNot(installed));
    expect(NativeRuntimeStatus.fromMap({
      'toolkitInventoryComplete': true, 'installedToolkits': [17],
    }).toolkitInventoryComplete, isFalse);
  });

  test('reports missing, bundled and different active-slot states separately', () {
    for (final state in [
      LocalBridgeState.missing,
      LocalBridgeState.bundled,
      LocalBridgeState.different,
    ]) {
      expect(
        NativeRuntimeStatus.fromMap({'localBridgeState': state.name}).localBridgeState,
        state,
      );
    }
  });
}
