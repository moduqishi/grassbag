import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Flat groups within the existing glass platter: five tools don't mean five more materials.
class AndroidPlusAction {
  const AndroidPlusAction(
    this.id,
    this.label,
    this.icon,
    this.onTap, {
    this.accessibleLabel,
    this.detail,
    this.warning = false,
    this.value,
    this.wrap,
  });

  final String id, label;
  final IconData icon;
  final VoidCallback onTap;
  final String? accessibleLabel, detail;
  final bool warning;
  final bool? value;
  final Widget Function(Widget control)? wrap;
}

class AndroidComposerPlus extends StatelessWidget {
  const AndroidComposerPlus({
    super.key,
    required this.showingTools,
    required this.shortcuts,
    required this.modeActions,
    required this.additionalActions,
    required this.tier,
  });

  final bool showingTools;
  final List<AndroidPlusAction> shortcuts, modeActions, additionalActions;
  final GrassBagGlassTier tier;

  ButtonStyle _style(BuildContext context, {required bool tile}) {
    return TextButton.styleFrom(
      foregroundColor: GrassBagTokens.of(context).text,
      padding: EdgeInsets.symmetric(
        horizontal: tile ? 3 : 8,
        vertical: tile ? 3 : 4,
      ),
      alignment: tile ? Alignment.center : AlignmentDirectional.centerStart,
      visualDensity: VisualDensity.standard,
      minimumSize: Size(48, tile ? 52 : 48),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
    );
  }

  Widget _button(
    BuildContext context,
    AndroidPlusAction a,
    Widget contents, {
    required bool tile,
  }) {
    final control = Semantics(
      container: true,
      label: a.accessibleLabel ?? a.label,
      value: a.detail,
      button: a.value == null,
      toggled: a.value,
      enabled: true,
      onTap: a.onTap,
      excludeSemantics: true,
      child: TextButton(
        key: ValueKey('composer-plus-${a.id}'),
        onPressed: a.onTap,
        style: _style(context, tile: tile),
        child: contents,
      ),
    );
    return a.wrap?.call(control) ?? control;
  }

  Color _accentFor(GrassBagTokens t, AndroidPlusAction a) {
    if (a.warning) return t.warn;
    return switch (a.id) {
      'gallery' => t.isDark ? const Color(0xFF4CA2F2) : const Color(0xFF2B7FC3),
      'camera' => t.isDark ? const Color(0xFF7B87F5) : const Color(0xFF535EC0),
      'file' => t.isDark ? const Color(0xFF2DC496) : const Color(0xFF1F9D63),
      'terminal' => t.isDark ? const Color(0xFF93A3B8) : const Color(0xFF475569),
      'reference' => t.primary,
      'command' => t.dusk,
      'voice' => t.isDark ? const Color(0xFFEA8F5C) : const Color(0xFFC2571A),
      'permission' => t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63),
      'plan' => t.dusk,
      'preset' => t.primary,
      'miniapp' => t.primary,
      'editor' => t.primary,
      'team' => t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
      'phone' => t.ok,
      _ => t.text2,
    };
  }

  Widget _shortcut(BuildContext context, AndroidPlusAction a) {
    final t = GrassBagTokens.of(context);
    final accent = _accentFor(t, a);
    final wellAlpha = a.id == 'more'
        ? (t.isDark ? 0.08 : 0.055)
        : (t.isDark ? 0.16 : 0.11);
    return _button(
      context,
      a,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 31,
            height: 31,
            alignment: Alignment.center,
            decoration: ShapeDecoration(
              color: accent.withValues(alpha: wellAlpha),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: Icon(a.icon, size: 16.5, color: a.id == 'more' ? t.text2 : accent),
          ),
          const SizedBox(height: 3),
          Text(
            a.label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: t.text2,
              fontSize: 11.2,
              fontWeight: FontWeight.w500,
              height: 1.15,
            ),
          ),
        ],
      ),
      tile: true,
    );
  }

  Widget _row(BuildContext context, AndroidPlusAction a) {
    final t = GrassBagTokens.of(context);
    final accent = _accentFor(t, a);
    final ink = a.warning ? t.warn : t.text2;
    final showBadge = a.id != 'back';
    return _button(
      context,
      a,
      Row(
        children: [
          if (showBadge)
            Container(
              width: 28,
              height: 28,
              alignment: Alignment.center,
              decoration: ShapeDecoration(
                color: accent.withValues(alpha: t.isDark ? 0.18 : 0.11),
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(8.5),
                ),
              ),
              child: Icon(a.icon, size: 14.5, color: accent),
            )
          else
            SizedBox(width: 24, child: Icon(a.icon, size: 16, color: t.text2)),
          const SizedBox(width: 10),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                final heading = Text(
                  a.label,
                  style: TextStyle(
                    color: t.text,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    height: 1.25,
                  ),
                );
                if (a.detail == null) return heading;
                final multiline = a.detail!.contains('\n');
                final stacked = multiline || box.maxWidth < 200 ||
                    MediaQuery.textScalerOf(context).scale(14) > 20;
                final valueText = Text(
                  a.detail!,
                  maxLines: multiline ? null : (stacked ? 2 : 1),
                  overflow: multiline ? TextOverflow.visible : TextOverflow.ellipsis,
                  textAlign: stacked ? TextAlign.start : TextAlign.end,
                  style: TextStyle(
                    color: ink,
                    fontSize: a.warning ? 11.5 : 12.5,
                    fontWeight: a.warning ? FontWeight.w600 : FontWeight.w500,
                    height: 1.25,
                  ),
                );
                final value = a.warning && !multiline
                    ? Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
                        decoration: ShapeDecoration(
                          color: t.warnSoft,
                          shape: RoundedSuperellipseBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        child: valueText,
                      )
                    : valueText;
                return stacked
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [heading, const SizedBox(height: 2), value],
                      )
                    : Row(
                        children: [
                          Expanded(child: heading),
                          const SizedBox(width: 10),
                          ConstrainedBox(
                              constraints:
                                  BoxConstraints(maxWidth: box.maxWidth * 0.59),
                              child: value),
                        ],
                      );
              },
            ),
          ),
          const SizedBox(width: 8),
          if (a.value == null)
            Icon(CupertinoIcons.chevron_right, size: 13, color: t.text3)
          else
            // The whole line is the single focus and tap target; retain the existing
            // visual glass switch without a second independently tappable control.
            ExcludeFocus(
              child: IgnorePointer(
                child: GrassBagGlassSwitch(
                  value: a.value!,
                  tier: tier,
                  onChanged: (_) => a.onTap(),
                ),
              ),
            ),
        ],
      ),
      tile: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final readingScale = MediaQuery.textScalerOf(context).scale(14);
        final heightTight =
            constraints.hasBoundedHeight && constraints.maxHeight < 216;
        final columns = constraints.maxWidth < 290 || readingScale > 21 ? 3 : 4;
        final dockModesFirst = heightTight || readingScale > 21;
        Widget shortcutsBlock = Column(
          children: [
            for (var start = 0; start < shortcuts.length; start += columns)
              Row(
                children: [
                  for (var slot = 0; slot < columns; slot++)
                    Expanded(
                      child: start + slot < shortcuts.length
                          ? _shortcut(context, shortcuts[start + slot])
                          : const SizedBox(),
                    ),
                ],
              ),
          ],
        );
        Widget modes = Column(
          children: [for (final a in modeActions) _row(context, a)],
        );
        Widget separator() => Divider(
              height: 6,
              thickness: 0.5,
              indent: 10,
              endIndent: 10,
              color: t.sep,
            );
        return SingleChildScrollView(
          key: ValueKey(('android-plus-menu', showingTools)),
          primary: false,
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: showingTools
                ? [for (final a in additionalActions) _row(context, a)]
                : dockModesFirst
                    ? [modes, separator(), shortcutsBlock]
                    : [shortcutsBlock, separator(), modes],
          ),
        );
      },
    );
  }
}
