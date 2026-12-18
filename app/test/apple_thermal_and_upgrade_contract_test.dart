import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
  });

  group('GrassBagNativeBridge.upgradeAbSlot', () {
    test('omits expectedSha256 when null or blank and forwards trimmed lowercase digest when provided', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final recorded = <Map<Object?, Object?>>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        expect(call.method, 'runtime.upgradeAb');
        recorded.add(Map<Object?, Object?>.from(call.arguments as Map));
        return <String, Object?>{'ok': true};
      });

      final bridge = GrassBagNativeBridge.instance;

      await bridge.upgradeAbSlot(version: '1.2.3');
      await bridge.upgradeAbSlot(
        version: '1.2.3',
        remoteUrl: 'https://example.invalid/dsh-gbridge.tgz',
        expectedSha256: '   ',
      );
      await bridge.upgradeAbSlot(
        version: '1.2.4',
        remoteUrl: 'https://example.invalid/dsh-gbridge-1.2.4.tgz',
        expectedSha256: '  ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789  ',
      );

      expect(recorded, <Map<Object?, Object?>>[
        <Object?, Object?>{'version': '1.2.3'},
        <Object?, Object?>{
          'version': '1.2.3',
          'remoteUrl': 'https://example.invalid/dsh-gbridge.tgz',
        },
        <Object?, Object?>{
          'version': '1.2.4',
          'remoteUrl': 'https://example.invalid/dsh-gbridge-1.2.4.tgz',
          'expectedSha256':
              'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789',
        },
      ]);
    });
  });

  group('GrassBagNativeBridge.getPowerThermalStatus', () {
    Future<
        ({
          bool powerSaveMode,
          int thermalStatus,
          int thermalReliefLevel,
          bool shouldThrottleGlass,
        })> queryWithPayload(
      TargetPlatform platform,
      Map<String, Object?>? payload,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        expect(call.method, 'device.powerThermalStatus');
        return payload;
      });
      return GrassBagNativeBridge.instance.getPowerThermalStatus();
    }

    test('prefers explicit native thermalReliefLevel and clamps to 0..3', () async {
      final explicit = await queryWithPayload(
        TargetPlatform.macOS,
        <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 1,
          'thermalReliefLevel': 3,
          'platform': 'macos',
        },
      );
      expect(explicit.thermalReliefLevel, 3);
      expect(explicit.shouldThrottleGlass, isTrue);

      final clampedHigh = await queryWithPayload(
        TargetPlatform.android,
        <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 0,
          'thermalReliefLevel': 9,
        },
      );
      expect(clampedHigh.thermalReliefLevel, 3);

      final clampedLow = await queryWithPayload(
        TargetPlatform.iOS,
        <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 3,
          'thermalReliefLevel': -2,
        },
      );
      expect(clampedLow.thermalReliefLevel, 0);
      expect(clampedLow.shouldThrottleGlass, isFalse);
    });

    test('maps Apple 0..3 thermal scale accurately when thermalReliefLevel is omitted', () async {
      for (final target in <TargetPlatform>[TargetPlatform.iOS, TargetPlatform.macOS]) {
        final nominal = await queryWithPayload(target, <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 0,
        });
        expect(nominal.thermalReliefLevel, 0);
        expect(nominal.shouldThrottleGlass, isFalse);

        final nominalLowPower = await queryWithPayload(target, <String, Object?>{
          'powerSaveMode': true,
          'thermalStatus': 0,
        });
        expect(nominalLowPower.thermalReliefLevel, 1);
        expect(nominalLowPower.shouldThrottleGlass, isFalse);

        final fair = await queryWithPayload(target, <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 1,
        });
        expect(fair.thermalReliefLevel, 1);
        expect(fair.shouldThrottleGlass, isFalse);

        final serious = await queryWithPayload(target, <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 2,
        });
        expect(serious.thermalReliefLevel, 2);
        expect(serious.shouldThrottleGlass, isTrue);

        final critical = await queryWithPayload(target, <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': 3,
        });
        expect(critical.thermalReliefLevel, 3);
        expect(critical.shouldThrottleGlass, isTrue);
      }

      // Explicit Apple platform tag takes precedence even if host target is Android.
      final taggedMac = await queryWithPayload(TargetPlatform.android, <String, Object?>{
        'powerSaveMode': false,
        'thermalStatus': 2,
        'platform': 'macos',
      });
      expect(taggedMac.thermalReliefLevel, 2);
      expect(taggedMac.shouldThrottleGlass, isTrue);

      final taggedIos = await queryWithPayload(TargetPlatform.android, <String, Object?>{
        'powerSaveMode': false,
        'thermalStatus': 3,
        'platform': 'ios',
      });
      expect(taggedIos.thermalReliefLevel, 3);
      expect(taggedIos.shouldThrottleGlass, isTrue);
    });

    test('preserves Android 0..6 thermal scale mapping without regression', () async {
      final expectedByStatus = <int, int>{
        0: 0,
        1: 0,
        2: 1,
        3: 2,
        4: 3,
        5: 3,
        6: 3,
      };
      for (final entry in expectedByStatus.entries) {
        final st = await queryWithPayload(TargetPlatform.android, <String, Object?>{
          'powerSaveMode': false,
          'thermalStatus': entry.key,
        });
        expect(st.thermalReliefLevel, entry.value, reason: 'Android status ${entry.key}');
        expect(st.shouldThrottleGlass, entry.value >= 2);
      }

      final androidLowPower = await queryWithPayload(TargetPlatform.android, <String, Object?>{
        'powerSaveMode': true,
        'thermalStatus': 0,
      });
      expect(androidLowPower.thermalReliefLevel, 1);

      final androidThrottleFlag = await queryWithPayload(TargetPlatform.android, <String, Object?>{
        'powerSaveMode': false,
        'thermalStatus': 1,
        'shouldThrottleGlass': true,
      });
      expect(androidThrottleFlag.thermalReliefLevel, 0);
      expect(androidThrottleFlag.shouldThrottleGlass, isTrue);

      // Explicit android platform tag overrides macOS target platform.
      final taggedAndroid = await queryWithPayload(TargetPlatform.macOS, <String, Object?>{
        'powerSaveMode': false,
        'thermalStatus': 2,
        'platform': 'android',
      });
      expect(taggedAndroid.thermalReliefLevel, 1);
      expect(taggedAndroid.shouldThrottleGlass, isFalse);
    });

    test('returns safe zeroed defaults when native channel returns null', () async {
      final empty = await queryWithPayload(TargetPlatform.macOS, null);
      expect(empty.powerSaveMode, isFalse);
      expect(empty.thermalStatus, 0);
      expect(empty.thermalReliefLevel, 0);
      expect(empty.shouldThrottleGlass, isFalse);
    });
  });
}
