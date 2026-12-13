import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';

// Production enables the infinite pulse only on app bindings, so ordinary
// pumpAndSettle-based tests never exercise controller creation. Opt this file
// into that branch with the test clock and advance frames explicitly.
class _AppTickerBinding extends AutomatedTestWidgetsFlutterBinding
    implements WidgetsFlutterBinding {}

void main() {
  _AppTickerBinding();

  testWidgets('host status can pulse again on reconnect, resume and thermal recovery', (t) async {
    final old = GrassBagGlassConfig.thermalReliefLevel;
    GrassBagGlassConfig.thermalReliefLevel = 0;
    addTearDown(() => GrassBagGlassConfig.thermalReliefLevel = old);
    Future<void> render(bool pulsing, {bool visible = true, bool reduced = false}) async {
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: TickerMode(
          enabled: visible,
          child: GrassBagStatusDot(color: const Color(0xff007aff), pulsing: pulsing),
        ),
      ));
      await t.pump(const Duration(milliseconds: 20));
      expect(t.takeException(), isNull);
    }

    Future<void> checkActive(bool active) async {
      await t.pump(const Duration(milliseconds: 80));
      expect(t.takeException(), isNull);
      expect(t.binding.transientCallbackCount, active ? 1 : 0);
    }

    await render(false);
    await checkActive(false);
    for (var i = 0; i < 3; i++) {
      await render(true);
      await checkActive(true);
      await render(false);
      await checkActive(false);
    }
    await render(true);
    await render(true, visible: false);
    await checkActive(false);
    await render(true);
    await checkActive(true);
    await render(true, reduced: true);
    await checkActive(false);
    await render(true);
    await checkActive(true);
    GrassBagGlassConfig.thermalReliefLevel = 2;
    await checkActive(false);
    GrassBagGlassConfig.thermalReliefLevel = 0;
    await checkActive(true);
    await t.pumpWidget(const SizedBox.shrink());
    await checkActive(false);
  });
}
