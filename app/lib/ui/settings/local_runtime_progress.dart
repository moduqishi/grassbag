import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

// Native percent values for A/B upgrades are internal stage markers, not bytes.
int? localCoreUpdateStep(String stage) => switch (stage) {
  'upgrade_prepare' => 1,
  'upgrade_npm' => 2,
  'upgrade_verify' => 3,
  'upgrade_switch' => 4,
  _ => null,
};

bool localContainerIsInitializing({
  required bool engineStarting,
  required String stage,
  required int progress,
}) =>
    !stage.startsWith('upgrade_') &&
    (engineStarting || (progress > 0 && progress < 100));

/// Three-stage initialization labels for local container bootstrap.
const List<String> kLocalContainerInitSteps = <String>[
  '准备环境',
  '部署核心',
  '启动服务',
];

/// Maps local container initialization stage/percent onto a 0..2 step index.
int localContainerInitStepIndex({
  required String stage,
  required int progress,
  bool engineStarting = false,
}) {
  if (stage == 'engine_boot' || engineStarting || progress >= 80) {
    return 2;
  }
  if (stage == 'engine' || progress >= 45) {
    return 1;
  }
  return 0;
}

/// Optical Apple iOS 26/27 Liquid Glass three-stage horizontal stepper track
/// shared by remote host pairing (`连接 → 授权 → 会话`) and local container
/// initialization (`准备环境 → 部署核心 → 启动服务`).
///
/// Strictly honors [GrassBagMotion.reduceMotion] (zero animation / static
/// luminous indicator when reduced motion is enabled).
class GrassBagThreeStageStepper extends StatelessWidget {
  const GrassBagThreeStageStepper({
    super.key,
    required this.steps,
    required this.activeIndex,
    this.completedAll = false,
    this.compact = false,
  });

  final List<String> steps;
  final int activeIndex;
  final bool completedAll;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    assert(steps.length == 3, 'GrassBagThreeStageStepper requires 3 steps.');
    final t = GrassBagTokens.of(context);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final animDuration = GrassBagMotion.duration(
      context,
      const Duration(milliseconds: 220),
    );
    final clampedActive = activeIndex.clamp(0, steps.length - 1);
    final nodeSize = compact ? 22.0 : 26.0;

    Widget buildNode(int idx) {
      final isDone = completedAll || idx < clampedActive;
      final isActive = !completedAll && idx == clampedActive;

      final Color bg;
      final Color borderColor;

      if (isDone) {
        bg = t.ok;
        borderColor = t.ok;
      } else if (isActive) {
        bg = t.primary.withValues(alpha: t.isDark ? 0.18 : 0.11);
        borderColor = t.primary.withValues(alpha: t.isDark ? 0.55 : 0.40);
      } else {
        bg = t.isDark
            ? Colors.white.withValues(alpha: 0.05)
            : const Color(0x0B142638);
        borderColor = t.sep;
      }

      Widget inner;
      if (isDone) {
        inner = Icon(
          CupertinoIcons.checkmark_alt,
          size: compact ? 12.5 : 14,
          color: Colors.white,
        );
      } else if (isActive) {
        inner = reduceMotion
            ? Container(
                width: compact ? 7.5 : 8.5,
                height: compact ? 7.5 : 8.5,
                decoration: BoxDecoration(
                  color: t.primary,
                  shape: BoxShape.circle,
                ),
              )
            : GrassBagActivityIndicator(
                radius: compact ? 5.5 : 6.2,
                color: t.primary,
              );
      } else {
        inner = Text(
          '${idx + 1}',
          style: TextStyle(
            fontSize: compact ? 10.5 : 11,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: t.text3,
            height: 1.0,
          ),
        );
      }

      return AnimatedContainer(
        key: ValueKey('stepper-node-$idx'),
        duration: animDuration,
        curve: Curves.easeOutCubic,
        width: nodeSize,
        height: nodeSize,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
          border: Border.all(color: borderColor, width: isActive ? 0.9 : 0.5),
        ),
        alignment: Alignment.center,
        child: inner,
      );
    }

    Widget buildConnector(int leftIdx) {
      final isCompletedSeg = completedAll || leftIdx < clampedActive;
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 2,
              color: t.isDark
                  ? Colors.white.withValues(alpha: 0.09)
                  : const Color(0x16142638),
              child: Align(
                alignment: Alignment.centerLeft,
                child: AnimatedFractionallySizedBox(
                  duration: animDuration,
                  curve: Curves.easeOutCubic,
                  widthFactor: isCompletedSeg ? 1.0 : 0.0,
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(999),
                      color: t.ok,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final totalWidth = constraints.maxWidth;
            final colWidth = totalWidth / 3.0;
            final halfNode = nodeSize / 2.0;
            final edgePad = (colWidth / 2.0 - halfNode).clamp(0.0, double.infinity);
            return Padding(
              padding: EdgeInsets.symmetric(horizontal: edgePad),
              child: Row(
                children: [
                  buildNode(0),
                  buildConnector(0),
                  buildNode(1),
                  buildConnector(1),
                  buildNode(2),
                ],
              ),
            );
          },
        ),
        SizedBox(height: compact ? 6 : 8),
        Row(
          children: [
            for (var i = 0; i < steps.length; i++)
              Expanded(
                child: Text(
                  steps[i],
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: compact ? 11 : 12,
                    fontWeight: (completedAll || i <= clampedActive)
                        ? FontWeight.w600
                        : FontWeight.w400,
                    letterSpacing: -0.1,
                    color: (completedAll || i < clampedActive)
                        ? t.ok
                        : (i == clampedActive ? t.text : t.text3),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}
