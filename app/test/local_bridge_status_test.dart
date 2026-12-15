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
