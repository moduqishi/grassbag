import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'command_palette_registry.dart';

void _runCommandPaletteCallback(
  String itemId,
  FutureOr<void> Function() callback, {
  bool deferToMicrotask = false,
}) {
  void execute() {
    unawaited(
      Future<void>.sync(callback).catchError((Object error, StackTrace stack) {
        debugPrint(
          '[CommandPalette] Command "$itemId" execution failed: $error\n$stack',
        );
      }),
    );
  }

  if (deferToMicrotask) {
    scheduleMicrotask(execute);
  } else {
    execute();
  }
}

/// Displays the floating Apple Liquid Glass Command Palette dialog.
///
/// Returns the executed [CommandPaletteItem], or `null` if dismissed.
Future<CommandPaletteItem?> showCommandPaletteSheet(
  BuildContext context, {
  required CommandPaletteRegistry registry,
  required CommandPaletteCapabilities capabilities,
  bool isApplePlatform = true,
  String initialQuery = '',
  CommandPaletteFilterTab initialFilterTab = CommandPaletteFilterTab.all,
  GrassBagGlassTier? glassTier,
  VoidCallback? onDismissed,
}) async {
  final tokens = GrassBagTokens.of(context);
  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final barrierColor = tokens.isDark
      ? const Color(0x46070B14)
      : const Color(0x1C0E1E32);

  try {
    return await showGeneralDialog<CommandPaletteItem>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭命令面板',
      barrierColor: barrierColor,
      transitionDuration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 210),
      pageBuilder: (dialogCtx, _, __) {
        return _CommandPaletteDialogFrame(
          registry: registry,
          capabilities: capabilities,
          isApplePlatform: isApplePlatform,
          initialQuery: initialQuery,
          initialFilterTab: initialFilterTab,
          glassTier: glassTier,
        );
      },
      transitionBuilder: (dialogCtx, animation, _, child) {
        if (reduceMotion) return child;
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.965, end: 1.0).animate(curved),
            alignment: Alignment.topCenter,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, -0.018),
                end: Offset.zero,
              ).animate(curved),
              child: child,
            ),
          ),
        );
      },
    );
  } finally {
    onDismissed?.call();
  }
}

class _CommandPaletteDialogFrame extends StatelessWidget {
  const _CommandPaletteDialogFrame({
    required this.registry,
    required this.capabilities,
    required this.isApplePlatform,
    required this.initialQuery,
    required this.initialFilterTab,
    this.glassTier,
  });

  final CommandPaletteRegistry registry;
  final CommandPaletteCapabilities capabilities;
  final bool isApplePlatform;
  final String initialQuery;
  final CommandPaletteFilterTab initialFilterTab;
  final GrassBagGlassTier? glassTier;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final size = media.size;
    final isCompact = size.width < 600;
    final horizontalMargin = isCompact ? 12.0 : 24.0;
    final panelWidth = isCompact
        ? math.max(280.0, size.width - horizontalMargin * 2)
        : math.min(640.0, size.width - horizontalMargin * 2);
    final topOffset = isCompact
        ? media.padding.top + 12.0
        : (size.height * 0.11).clamp(52.0, 108.0);
    final bottomInset = math.max(media.viewInsets.bottom, media.padding.bottom);
    final availableHeight = math.max(
      260.0,
      size.height - topOffset - bottomInset - (isCompact ? 14.0 : 32.0),
    );
    final maxHeight = math.min(isCompact ? 520.0 : 548.0, availableHeight);

    return Material(
      type: MaterialType.transparency,
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => Navigator.of(context).maybePop(),
            ),
          ),
          Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: EdgeInsets.only(
                top: topOffset,
                left: horizontalMargin,
                right: horizontalMargin,
                bottom: bottomInset + 12.0,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: panelWidth,
                  maxHeight: maxHeight,
                ),
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: capabilities,
                  isApplePlatform: isApplePlatform,
                  initialQuery: initialQuery,
                  initialFilterTab: initialFilterTab,
                  glassTier: glassTier,
                  onClose: () => Navigator.of(context).maybePop(),
                  onSelectItem: (item) {
                    Navigator.of(context).pop(item);
                    final callback = item.onExecute;
                    if (callback != null) {
                      _runCommandPaletteCallback(
                        item.id,
                        callback,
                        deferToMicrotask: true,
                      );
                    }
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Floating Apple Liquid Glass Command Palette surface.
///
/// Can be displayed inside [showCommandPaletteSheet] or embedded directly for previews and tests.
class CommandPalettePanel extends StatefulWidget {
  const CommandPalettePanel({
    super.key,
    required this.registry,
    required this.capabilities,
    this.isApplePlatform = true,
    this.initialQuery = '',
    this.initialFilterTab = CommandPaletteFilterTab.all,
    this.initialSelectedIndex = 0,
    this.autofocus = true,
    this.glassTier,
    this.onClose,
    this.onSelectItem,
  });

  final CommandPaletteRegistry registry;
  final CommandPaletteCapabilities capabilities;
  final bool isApplePlatform;
  final String initialQuery;
  final CommandPaletteFilterTab initialFilterTab;
  final int initialSelectedIndex;
  final bool autofocus;
  final GrassBagGlassTier? glassTier;
  final VoidCallback? onClose;
  final ValueChanged<CommandPaletteItem>? onSelectItem;

  @override
  State<CommandPalettePanel> createState() => _CommandPalettePanelState();
}

class _CommandPalettePanelState extends State<CommandPalettePanel> {
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;
  final ScrollController _scrollController = ScrollController();

  late CommandPaletteFilterTab _activeTab;
  late List<CommandPaletteSectionGroup> _groups;
  late List<CommandPaletteMatch> _flatMatches;
  final Map<String, GlobalKey> _rowKeys = <String, GlobalKey>{};
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(text: widget.initialQuery);
    _searchFocusNode = FocusNode(onKeyEvent: _handleKeyEvent);
    _activeTab = widget.initialFilterTab;
    _recomputeMatches(preferredIndex: widget.initialSelectedIndex);
    _searchController.addListener(_onQueryChanged);
  }

  @override
  void didUpdateWidget(covariant CommandPalettePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.registry != widget.registry ||
        oldWidget.capabilities != widget.capabilities) {
      _recomputeMatches(preferredIndex: _selectedIndex);
    }
  }

  @override
  void dispose() {
    _searchController.removeListener(_onQueryChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    setState(() {
      _recomputeMatches(preferredIndex: 0);
    });
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _recomputeMatches({int preferredIndex = 0}) {
    _groups = widget.registry.query(
      query: _searchController.text,
      capabilities: widget.capabilities,
      filterTab: _activeTab,
    );
    _flatMatches = [
      for (final group in _groups) ...group.matches,
    ];
    if (_flatMatches.isEmpty) {
      _selectedIndex = 0;
    } else {
      _selectedIndex = preferredIndex.clamp(0, _flatMatches.length - 1);
    }
    final activeIds = {for (final m in _flatMatches) m.item.id};
    _rowKeys.removeWhere((id, _) => !activeIds.contains(id));
    for (final m in _flatMatches) {
      _rowKeys.putIfAbsent(m.item.id, GlobalKey.new);
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.escape) {
      widget.onClose?.call();
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelection(1);
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelection(-1);
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (_flatMatches.isNotEmpty &&
          _selectedIndex >= 0 &&
          _selectedIndex < _flatMatches.length) {
        _triggerItem(_flatMatches[_selectedIndex].item);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.tab && event is KeyDownEvent) {
      final tabs = CommandPaletteFilterTab.values;
      final nextIdx = (_activeTab.index + 1) % tabs.length;
      _selectTab(tabs[nextIdx]);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  void _moveSelection(int delta) {
    if (_flatMatches.isEmpty) return;
    final next = (_selectedIndex + delta) % _flatMatches.length;
    setState(() {
      _selectedIndex = next < 0 ? next + _flatMatches.length : next;
    });
    _ensureSelectedRowVisible();
  }

  void _ensureSelectedRowVisible() {
    if (_flatMatches.isEmpty) return;
    final id = _flatMatches[_selectedIndex].item.id;
    final key = _rowKeys[id];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = key?.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: GrassBagMotion.duration(
          context,
          const Duration(milliseconds: 140),
        ),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
      Scrollable.ensureVisible(
        ctx,
        duration: GrassBagMotion.duration(
          context,
          const Duration(milliseconds: 140),
        ),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  void _selectTab(CommandPaletteFilterTab tab) {
    if (_activeTab == tab) return;
    GrassBagHaptics.selection();
    setState(() {
      _activeTab = tab;
      _recomputeMatches(preferredIndex: 0);
    });
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _clearQueryAndFilters() {
    GrassBagHaptics.selection();
    _searchController.clear();
    setState(() {
      _activeTab = CommandPaletteFilterTab.all;
      _recomputeMatches(preferredIndex: 0);
    });
  }

  void _triggerItem(CommandPaletteItem item) {
    GrassBagHaptics.confirm();
    widget.registry.recordUsage(item, capabilities: widget.capabilities);
    final handler = widget.onSelectItem;
    if (handler != null) {
      handler(item);
    } else {
      final cb = item.onExecute;
      if (cb != null) {
        _runCommandPaletteCallback(item.id, cb);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = widget.glassTier != null
        ? resolveEffectiveGlassTier(context, widget.glassTier!)
        : resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency ||
            effectiveTier == GrassBagGlassTier.solid;
    final useLiveBackdrop = !highContrast && !reduceTransparency;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 480;
        const radius = 22.0;

        final isFrosted = effectiveTier == GrassBagGlassTier.frosted;
        final double blurSigma = isFrosted ? 28.0 : 16.0;
        final Color surfaceTint = t.isDark
            ? Color.lerp(t.cardSolid, t.sheetTop, isFrosted ? 0.18 : 0.28)!
                .withValues(alpha: isFrosted ? 0.78 : 0.56)
            : Color.lerp(t.cardSolid, t.sheetTop, isFrosted ? 0.25 : 0.35)!
                .withValues(alpha: isFrosted ? 0.80 : 0.62);

        final content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSearchHeader(context, t, isCompact: isCompact),
            _buildFilterBar(context, t, isCompact: isCompact),
            Container(
              height: 0.5,
              color: t.sep,
            ),
            Flexible(
              child: _flatMatches.isEmpty
                  ? _buildEmptyState(context, t, isCompact: isCompact)
                  : _buildResultList(
                      context,
                      t,
                      isCompact: isCompact,
                      effectiveTier: effectiveTier,
                    ),
            ),
            Container(
              height: 0.5,
              color: t.sep,
            ),
            _buildFooterBar(
              context,
              t,
              isCompact: isCompact,
              effectiveTier: effectiveTier,
              highContrast: highContrast,
            ),
          ],
        );

        final Widget glassShell;
        if (useLiveBackdrop) {
          glassShell = ClipRSuperellipse(
            borderRadius: BorderRadius.circular(radius),
            child: BackdropFilter(
              key: const ValueKey('command-palette-live-backdrop-filter'),
              filter: ui.ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
                tileMode: ui.TileMode.clamp,
              ),
              child: GrassBagFresnelGlassSurface(
                key: const ValueKey('command-palette-glass-surface'),
                borderRadius: radius,
                elevated: false,
                innerWell: false,
                paintTopSheen: false,
                tintColor: surfaceTint,
                clipBehavior: Clip.antiAlias,
                child: content,
              ),
            ),
          );
        } else {
          glassShell = DecoratedBox(
            key: const ValueKey('command-palette-solid-surface'),
            decoration: ShapeDecoration(
              color: t.cardSolid,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(radius),
                side: BorderSide(
                  color: highContrast ? t.sepStrong : t.sep,
                  width: highContrast ? 1.0 : 0.5,
                ),
              ),
            ),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(radius),
              child: content,
            ),
          );
        }

        return Semantics(
          label: '命令面板',
          scopesRoute: true,
          explicitChildNodes: true,
          child: glassShell,
        );
      },
    );
  }

  Widget _buildSearchHeader(
    BuildContext context,
    GrassBagTokens t, {
    required bool isCompact,
  }) {
    final hasQuery = _searchController.text.isNotEmpty;
    final shortcutHint = widget.isApplePlatform ? '⌘K' : 'Ctrl+K';

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isCompact ? 14 : 18,
        isCompact ? 12 : 14,
        isCompact ? 12 : 16,
        8,
      ),
      child: Row(
        children: [
          Icon(
            CupertinoIcons.search,
            size: isCompact ? 17 : 18,
            color: t.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              key: const Key('command_palette_search_field'),
              controller: _searchController,
              focusNode: _searchFocusNode,
              autofocus: widget.autofocus,
              textInputAction: TextInputAction.go,
              cursorColor: t.primary,
              style: TextStyle(
                fontSize: isCompact ? 15 : 15.5,
                fontWeight: FontWeight.w500,
                color: t.text,
                height: 1.3,
              ),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                focusedBorder: InputBorder.none,
                enabledBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 4),
                hintText: '搜索命令、会话或文件…',
                hintStyle: TextStyle(
                  fontSize: isCompact ? 14.5 : 15,
                  fontWeight: FontWeight.w400,
                  color: t.text3,
                ),
              ),
              onSubmitted: (_) {
                if (_flatMatches.isNotEmpty &&
                    _selectedIndex >= 0 &&
                    _selectedIndex < _flatMatches.length) {
                  _triggerItem(_flatMatches[_selectedIndex].item);
                }
              },
            ),
          ),
          if (hasQuery) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: '清空搜索',
              child: GestureDetector(
                key: const Key('command_palette_clear_button'),
                onTap: () {
                  GrassBagHaptics.selection();
                  _searchController.clear();
                },
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    CupertinoIcons.xmark_circle_fill,
                    size: 17,
                    color: t.text3,
                  ),
                ),
              ),
            ),
          ],
          if (widget.capabilities.isTemporaryChat) ...[
            const SizedBox(width: 6),
            _TemporaryModeBadge(compact: isCompact),
          ],
          const SizedBox(width: 8),
          if (isCompact)
            GrassBagSpringTap(
              onTap: () => widget.onClose?.call(),
              pressedScale: 0.92,
              enablePointerGlow: false,
              child: GrassBagFresnelGlassSurface(
                isCircle: true,
                elevated: false,
                innerWell: true,
                paintTopSheen: false,
                width: 28,
                height: 28,
                alignment: Alignment.center,
                child: Icon(
                  CupertinoIcons.xmark,
                  size: 13.5,
                  color: t.text2,
                ),
              ),
            )
          else
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!hasQuery) ...[
                  _GlassKeycap(label: shortcutHint, muted: true),
                  const SizedBox(width: 6),
                ],
                GrassBagSpringTap(
                  onTap: () => widget.onClose?.call(),
                  pressedScale: 0.94,
                  enablePointerGlow: false,
                  child: const _GlassKeycap(label: 'ESC'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildFilterBar(
    BuildContext context,
    GrassBagTokens t, {
    required bool isCompact,
  }) {
    final totalCount = _flatMatches.length;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isCompact ? 12 : 16,
        2,
        isCompact ? 12 : 16,
        10,
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: Row(
                children: [
                  for (var i = 0; i < CommandPaletteFilterTab.values.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    _buildFilterChip(
                      CommandPaletteFilterTab.values[i],
                      isCompact: isCompact,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!isCompact) ...[
            const SizedBox(width: 10),
            Text(
              '$totalCount 项',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: t.text3,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterChip(
    CommandPaletteFilterTab tab, {
    required bool isCompact,
  }) {
    return _CommandFilterCapsule(
      key: Key('command_palette_tab_${tab.name}'),
      label: tab.label,
      selected: _activeTab == tab,
      compact: isCompact,
      onTap: () => _selectTab(tab),
    );
  }

  Widget _buildResultList(
    BuildContext context,
    GrassBagTokens t, {
    required bool isCompact,
    required GrassBagGlassTier effectiveTier,
  }) {
    final children = <Widget>[];
    var flatIdx = 0;

    for (var g = 0; g < _groups.length; g++) {
      final group = _groups[g];
      children.add(
        Padding(
          padding: EdgeInsets.fromLTRB(
            isCompact ? 16 : 20,
            g == 0 ? 10 : 14,
            isCompact ? 16 : 20,
            5,
          ),
          child: Row(
            children: [
              Text(
                group.section.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.25,
                  color: t.text3,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${group.matches.length}',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: t.text3.withValues(alpha: 0.72),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      );

      for (final match in group.matches) {
        final currentIndex = flatIdx;
        final isSelected = currentIndex == _selectedIndex;
        children.add(
          _CommandPaletteRow(
            key: _rowKeys[match.item.id],
            match: match,
            selected: isSelected,
            compact: isCompact,
            effectiveTier: effectiveTier,
            onHover: () {
              if (_selectedIndex != currentIndex) {
                setState(() => _selectedIndex = currentIndex);
              }
            },
            onTap: () => _triggerItem(match.item),
          ),
        );
        flatIdx++;
      }
    }

    return ListView(
      controller: _scrollController,
      padding: const EdgeInsets.only(bottom: 10),
      shrinkWrap: true,
      physics: const BouncingScrollPhysics(),
      children: children,
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    GrassBagTokens t, {
    required bool isCompact,
  }) {
    final hasFilter = _searchController.text.trim().isNotEmpty ||
        _activeTab != CommandPaletteFilterTab.all;

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: isCompact ? 20 : 28,
        vertical: isCompact ? 28 : 36,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagFresnelGlassSurface(
            isCircle: true,
            elevated: false,
            innerWell: true,
            paintTopSheen: false,
            width: 48,
            height: 48,
            alignment: Alignment.center,
            child: Icon(
              CupertinoIcons.search,
              size: 20,
              color: t.text3,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '未找到匹配项',
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              color: t.text,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '换个关键词试试，或切换上方分组筛选',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: t.text3,
            ),
          ),
          if (hasFilter) ...[
            const SizedBox(height: 14),
            GrassBagSpringTap(
              onTap: _clearQueryAndFilters,
              pressedScale: 0.95,
              enablePointerGlow: false,
              child: GrassBagFresnelGlassSurface(
                isPill: true,
                elevated: false,
                innerWell: true,
                paintTopSheen: false,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                child: Text(
                  '清空筛选',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.primary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFooterBar(
    BuildContext context,
    GrassBagTokens t, {
    required bool isCompact,
    required GrassBagGlassTier effectiveTier,
    required bool highContrast,
  }) {
    final Color footerTint;
    if (highContrast) {
      footerTint = t.bgGrouped;
    } else if (effectiveTier == GrassBagGlassTier.solid) {
      footerTint = t.isDark
          ? Color.alphaBlend(
              Colors.white.withValues(alpha: 0.032),
              t.cardSolid,
            )
          : Color.lerp(t.cardSolid, t.bgGrouped, 0.55)!;
    } else if (effectiveTier == GrassBagGlassTier.frosted) {
      footerTint = t.isDark
          ? Colors.white.withValues(alpha: 0.04)
          : t.text.withValues(alpha: 0.028);
    } else {
      footerTint = t.isDark
          ? Colors.white.withValues(alpha: 0.028)
          : t.text.withValues(alpha: 0.018);
    }

    return DecoratedBox(
      key: const ValueKey('command-palette-footer-bar'),
      decoration: BoxDecoration(color: footerTint),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: isCompact ? 14 : 18,
          vertical: isCompact ? 8.5 : 9.5,
        ),
        child: isCompact
            ? Row(
                children: [
                  Icon(
                    widget.capabilities.isTemporaryChat
                        ? CupertinoIcons.eye_slash
                        : CupertinoIcons.sparkles,
                    size: 12.5,
                    color: widget.capabilities.isTemporaryChat ? t.dusk : t.text3,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      widget.capabilities.isTemporaryChat
                          ? '临时会话 · 仅内存运行，不写入历史'
                          : '轻点直达 · 切换胶囊按类型筛选',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: widget.capabilities.isTemporaryChat
                            ? t.dusk
                            : t.text3,
                      ),
                    ),
                  ),
                ],
              )
            : Row(
                children: [
                  const _FooterHint(keys: '↑↓', label: '选择'),
                  const SizedBox(width: 14),
                  const _FooterHint(keys: '↵', label: '执行'),
                  const SizedBox(width: 14),
                  const _FooterHint(keys: 'Tab', label: '分组'),
                  const SizedBox(width: 14),
                  const _FooterHint(keys: 'ESC', label: '关闭'),
                  const Spacer(),
                  if (widget.capabilities.isTemporaryChat)
                    Text(
                      '临时会话 · 不写入历史',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: t.dusk,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}

class _CommandPaletteRow extends StatefulWidget {
  const _CommandPaletteRow({
    super.key,
    required this.match,
    required this.selected,
    required this.compact,
    required this.effectiveTier,
    required this.onHover,
    required this.onTap,
  });

  final CommandPaletteMatch match;
  final bool selected;
  final bool compact;
  final GrassBagGlassTier effectiveTier;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  State<_CommandPaletteRow> createState() => _CommandPaletteRowState();
}

class _CommandPaletteRowState extends State<_CommandPaletteRow> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final item = widget.match.item;
    final selected = widget.selected;
    final animDur = GrassBagMotion.duration(
      context,
      const Duration(milliseconds: 120),
    );

    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = widget.effectiveTier == GrassBagGlassTier.solid;
    final isFrosted = widget.effectiveTier == GrassBagGlassTier.frosted;

    final Color rowBg;
    final BorderSide rowBorderSide;
    if (selected) {
      rowBg = t.isDark
          ? Colors.white.withValues(alpha: isSolid ? 0.10 : (isFrosted ? 0.08 : 0.095))
          : t.text.withValues(alpha: isSolid ? 0.065 : (isFrosted ? 0.055 : 0.050));
      rowBorderSide = highContrast
          ? BorderSide(color: t.primary, width: 1.25)
          : BorderSide.none;
    } else if (_hovering) {
      rowBg = t.isDark
          ? Colors.white.withValues(alpha: 0.045)
          : t.text.withValues(alpha: 0.032);
      rowBorderSide = BorderSide.none;
    } else {
      rowBg = Colors.transparent;
      rowBorderSide = BorderSide.none;
    }

    final iconSpec = _resolveIconSpec(item.icon, t);

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: widget.compact ? 8 : 10,
        vertical: 1.5,
      ),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          setState(() => _hovering = true);
          widget.onHover();
        },
        onExit: (_) {
          if (mounted) setState(() => _hovering = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: animDur,
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 8 : 10,
              vertical: widget.compact ? 7.5 : 7.5,
            ),
            decoration: ShapeDecoration(
              color: rowBg,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(13),
                side: rowBorderSide,
              ),
            ),
            child: Row(
              children: [
                // Left refined accent indicator bar on active selection
                AnimatedContainer(
                  duration: animDur,
                  curve: Curves.easeOutCubic,
                  width: 3,
                  height: selected ? 20 : 0,
                  margin: const EdgeInsets.only(right: 8),
                  decoration: BoxDecoration(
                    color: selected ? t.primary : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                GrassBagSquircleIcon(
                  icon: iconSpec.icon,
                  color: selected ? t.primary : iconSpec.color,
                  filled: selected,
                  size: widget.compact ? 28 : 30,
                  iconSize: widget.compact ? 14.5 : 15.5,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _HighlightedText(
                        text: item.title,
                        highlights: widget.match.titleHighlights,
                        baseStyle: TextStyle(
                          fontSize: widget.compact ? 13.5 : 13.8,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          color: selected
                              ? (highContrast ? t.text : t.primary)
                              : t.text,
                          height: 1.25,
                        ),
                        highlightColor: t.primary,
                        highlightBg: t.primary.withValues(
                          alpha: t.isDark ? 0.20 : 0.12,
                        ),
                      ),
                      if (item.subtitle != null && item.subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 1.5),
                        _HighlightedText(
                          text: item.subtitle!,
                          highlights: widget.match.subtitleHighlights,
                          baseStyle: TextStyle(
                            fontSize: widget.compact ? 11.5 : 11.8,
                            fontWeight: FontWeight.w400,
                            color: selected ? t.text2 : t.text3,
                            height: 1.22,
                          ),
                          highlightColor: t.primary,
                          highlightBg: t.primary.withValues(
                            alpha: t.isDark ? 0.16 : 0.10,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (item.badgeLabel != null && item.badgeLabel!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  _StatusBadgePill(
                    label: item.badgeLabel!,
                    icon: item.icon,
                  ),
                ],
                if (!widget.compact &&
                    item.shortcutLabel != null &&
                    item.shortcutLabel!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  _GlassKeycap(
                    label: item.shortcutLabel!,
                    active: selected,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static ({IconData icon, Color color}) _resolveIconSpec(
    CommandPaletteIcon icon,
    GrassBagTokens t,
  ) {
    return switch (icon) {
      CommandPaletteIcon.newChat => (
          icon: CupertinoIcons.plus_bubble_fill,
          color: t.primary,
        ),
      CommandPaletteIcon.temporaryChat => (
          icon: CupertinoIcons.eye_slash_fill,
          color: t.dusk,
        ),
      CommandPaletteIcon.terminal => (
          icon: CupertinoIcons.chevron_left_slash_chevron_right,
          color: t.ok,
        ),
      CommandPaletteIcon.workspaceSearch => (
          icon: CupertinoIcons.doc_text_search,
          color: t.primary,
        ),
      CommandPaletteIcon.exportMarkdown => (
          icon: CupertinoIcons.doc_on_clipboard_fill,
          color: t.primaryHi,
        ),
      CommandPaletteIcon.themeDark => (
          icon: CupertinoIcons.moon_stars_fill,
          color: t.dusk,
        ),
      CommandPaletteIcon.themeLight => (
          icon: CupertinoIcons.sun_max_fill,
          color: t.warn,
        ),
      CommandPaletteIcon.settings => (
          icon: CupertinoIcons.slider_horizontal_3,
          color: t.text2,
        ),
      CommandPaletteIcon.session => (
          icon: CupertinoIcons.chat_bubble_2_fill,
          color: t.primary,
        ),
      CommandPaletteIcon.sessionRunning => (
          icon: CupertinoIcons.waveform_path_ecg,
          color: t.ok,
        ),
      CommandPaletteIcon.sessionPending => (
          icon: CupertinoIcons.exclamationmark_bubble_fill,
          color: t.warn,
        ),
      CommandPaletteIcon.sessionPinned => (
          icon: CupertinoIcons.pin_fill,
          color: t.primary,
        ),
      CommandPaletteIcon.fileCode => (
          icon: CupertinoIcons.doc_text_fill,
          color: t.primaryHi,
        ),
      CommandPaletteIcon.fileDocument => (
          icon: CupertinoIcons.doc_richtext,
          color: t.ok,
        ),
      CommandPaletteIcon.fileGeneric => (
          icon: CupertinoIcons.doc_fill,
          color: t.text2,
        ),
      CommandPaletteIcon.backgroundJobs => (
          icon: CupertinoIcons.layers_alt_fill,
          color: t.ok,
        ),
      CommandPaletteIcon.scheduledTasks => (
          icon: CupertinoIcons.clock_fill,
          color: t.warn,
        ),
      CommandPaletteIcon.subagents => (
          icon: CupertinoIcons.person_2_fill,
          color: t.dusk,
        ),
      CommandPaletteIcon.plugins => (
          icon: CupertinoIcons.cube_box_fill,
          color: t.primary,
        ),
      CommandPaletteIcon.presets => (
          icon: CupertinoIcons.sparkles,
          color: t.dusk,
        ),
    };
  }
}

class _HighlightedText extends StatelessWidget {
  const _HighlightedText({
    required this.text,
    required this.highlights,
    required this.baseStyle,
    required this.highlightColor,
    required this.highlightBg,
  });

  final String text;
  final List<CommandHighlightSpan> highlights;
  final TextStyle baseStyle;
  final Color highlightColor;
  final Color highlightBg;

  @override
  Widget build(BuildContext context) {
    if (highlights.isEmpty) {
      return Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: baseStyle,
      );
    }

    final spans = <TextSpan>[];
    var cursor = 0;
    for (final span in highlights) {
      final start = span.start.clamp(0, text.length);
      final end = span.end.clamp(0, text.length);
      if (start >= end || start < cursor) continue;
      if (start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, start)));
      }
      spans.add(
        TextSpan(
          text: text.substring(start, end),
          style: baseStyle.copyWith(
            color: highlightColor,
            fontWeight: FontWeight.w700,
            backgroundColor: highlightBg,
          ),
        ),
      );
      cursor = end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }

    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: spans,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _TemporaryModeBadge extends StatelessWidget {
  const _TemporaryModeBadge({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      isPill: true,
      elevated: false,
      paintTopSheen: false,
      tintColor: t.duskSoft,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7.5 : 9,
        vertical: 3.5,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            CupertinoIcons.eye_slash_fill,
            size: 11.5,
            color: t.dusk,
          ),
          const SizedBox(width: 4),
          Text(
            '临时会话',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: t.dusk,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusBadgePill extends StatelessWidget {
  const _StatusBadgePill({
    required this.label,
    required this.icon,
  });

  final String label;
  final CommandPaletteIcon icon;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final (Color fg, Color bg) = switch (icon) {
      CommandPaletteIcon.sessionRunning => (t.ok, t.okSoft),
      CommandPaletteIcon.sessionPending => (t.warn, t.warnSoft),
      CommandPaletteIcon.temporaryChat => (t.dusk, t.duskSoft),
      _ => (t.primary, t.primarySoft),
    };
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: bg,
        shape: const StadiumBorder(),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _GlassKeycap extends StatelessWidget {
  const _GlassKeycap({
    required this.label,
    this.active = false,
    this.muted = false,
  });

  final String label;
  final bool active;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      borderRadius: 6,
      elevated: false,
      innerWell: !active,
      paintTopSheen: false,
      tintColor: active
          ? t.primary.withValues(alpha: t.isDark ? 0.24 : 0.14)
          : null,
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 3),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.8,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
          color: active
              ? t.primary
              : (muted ? t.text3 : t.text2),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _CommandFilterCapsule extends StatelessWidget {
  const _CommandFilterCapsule({
    super.key,
    required this.label,
    required this.selected,
    required this.compact,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = selected ? t.onPrimary : t.text2;
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.94,
      enablePointerGlow: false,
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        elevated: false,
        innerWell: !selected,
        paintTopSheen: false,
        tintColor: selected ? t.primary : null,
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 11 : 12.5,
          vertical: compact ? 5.5 : 6,
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: compact ? 11.5 : 12,
            fontWeight: FontWeight.w600,
            color: fg,
            height: 1.2,
          ),
        ),
      ),
    );
  }
}

class _FooterHint extends StatelessWidget {
  const _FooterHint({
    required this.keys,
    required this.label,
  });

  final String keys;
  final String label;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _GlassKeycap(label: keys, muted: true),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: t.text3,
          ),
        ),
      ],
    );
  }
}
