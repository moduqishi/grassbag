import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _photo = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAACXBIWXMAAAPoAAAD6AG1e1Jr'
  'AAAAEElEQVQImWMIat0IRwzEcQB3YhiBChxn8QAAAABJRU5ErkJggg==',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platforms = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

  Future<({BuildContext context, GrassBagController ctrl})> mount(
    WidgetTester tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.startTemporaryChat(announce: false);
    late BuildContext anchor;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: grassBagNavigatorKey,
          theme: GrassBagTokens.resolve(
            GrassBagAccent.teal,
            Brightness.light,
          ).toMaterialTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                anchor = context;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (context: anchor, ctrl: ctrl);
  }

  testWidgets(
    'explicit live private gallery is not the ordinary export route',
    (tester) async {
      final host = await mount(tester);
      final owner = host.ctrl.state.chatScope;
      showImagePreviewDialog(
        host.context,
        bytes: _photo,
        title: 'private synthetic frame',
        temporaryOwner: owner,
      );
      await tester.pumpAndSettle();
      expect(find.text('临时图片预览'), findsOneWidget);
      expect(find.text('private synthetic frame'), findsOneWidget);
      expect(find.text('保存'), findsNothing);
      expect(find.text('分享'), findsNothing);
      host.ctrl.exitTemporaryChat(silent: true);
      await tester.pumpAndSettle();
      expect(find.text('临时图片预览'), findsNothing);

      showImagePreviewDialog(
        host.context,
        bytes: _photo,
        title: 'ordinary synthetic frame',
      );
      await tester.pumpAndSettle();
      expect(find.text('ordinary synthetic frame'), findsOneWidget);
      expect(find.text('保存'), findsOneWidget);
      expect(find.text('分享'), findsOneWidget);
    },
    variant: platforms,
  );

  testWidgets('stale explicit scope never opens an ordinary fallback', (
    tester,
  ) async {
    final host = await mount(tester);
    final previous = host.ctrl.state.chatScope;
    host.ctrl.exitTemporaryChat(silent: true);
    host.ctrl.startTemporaryChat(announce: false);
    expect(host.ctrl.state.chatScope, isNot(previous));
    void staleTap() => showImagePreviewDialog(
          host.context,
          bytes: _photo,
          title: 'stale synthetic frame',
          temporaryOwner: previous,
        );
    staleTap();
    await tester.pumpAndSettle();
    expect(find.text('stale synthetic frame'), findsNothing);
    host.ctrl.exitTemporaryChat(silent: true);
    staleTap();
    await tester.pumpAndSettle();
    expect(find.text('stale synthetic frame'), findsNothing);
    expect(find.text('保存'), findsNothing);
    expect(find.text('分享'), findsNothing);
  }, variant: platforms);
}
