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
        vertical: tile ? 6 : 5,
      ),
      alignment: tile ? Alignment.center : AlignmentDirectional.centerStart,
      visualDensity: VisualDensity.standard,
      minimumSize: Size(48, tile ? 54 : 48),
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

  Widget _shortcut(BuildContext context, AndroidPlusAction a) {
    final t = GrassBagTokens.of(context);
    return _button(
      context,
      a,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(a.icon, size: 20, color: t.text),
          const SizedBox(height: 4),
          Text(
            a.label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(color: t.text2, fontSize: 12, height: 1.18),
          ),
        ],
      ),
      tile: true,
    );
  }

  Widget _row(BuildContext context, AndroidPlusAction a) {
    final t = GrassBagTokens.of(context);
    final ink = a.warning ? t.warn : t.text2;
    return _button(
      context,
      a,
      Row(
        children: [
          SizedBox(width: 23, child: Icon(a.icon, size: 17, color: ink)),
          const SizedBox(width: 8),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                final heading = Text(
                  a.label,
                  style: TextStyle(color: t.text, fontSize: 14, height: 1.25),
                );
                if (a.detail == null) return heading;
                final multiline = a.detail!.contains('\n');
                final stacked = multiline || box.maxWidth < 200 ||
                    MediaQuery.textScalerOf(context).scale(14) > 20;
                final value = Text(
                  a.detail!,
                  maxLines: multiline ? null : (stacked ? 2 : 1),
                  overflow: multiline ? TextOverflow.visible : TextOverflow.ellipsis,
                  textAlign: stacked ? TextAlign.start : TextAlign.end,
                  style: TextStyle(color: ink, fontSize: 12.5, height: 1.25),
                );
                return stacked
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [heading, value],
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
              thickness: 0.65,
              indent: 8,
              endIndent: 8,
              color: t.sep,
            );
        return SingleChildScrollView(
          key: ValueKey(('android-plus-menu', showingTools)),
          primary: false,
          padding: const EdgeInsets.fromLTRB(12, 7, 12, 7),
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
