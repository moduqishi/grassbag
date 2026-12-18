import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/session_markdown_exporter.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../common/grassbag_sheets.dart';
import '../detail/session_detail_page.dart';
import '../features/jobs_page.dart';
import '../features/plugins_center_page.dart';
import '../features/presets_manager_page.dart';
import '../features/schedules_page.dart';
import '../features/subagents_page.dart';
import '../settings/settings_page.dart';
import '../terminal/terminal_page.dart';
import '../web/official_web_page.dart';
import 'command_palette_registry.dart';
import 'command_palette_sheet.dart';

/// Global intent that opens or idempotently dismisses the Command Palette.
class ToggleCommandPaletteIntent extends Intent {
  const ToggleCommandPaletteIntent();
}

/// Lightweight external controller allowing any button, mobile entry, or test
/// to open, close, or toggle the Command Palette without stacking dialogs.
class CommandPaletteController extends ChangeNotifier {
  CommandPaletteController();

  /// Shared default controller bound by [CommandPaletteShortcutHost] when no custom
  /// controller is supplied.
  static final CommandPaletteController instance = CommandPaletteController();

  bool _isOpen = false;
  VoidCallback? _openHandler;
  VoidCallback? _closeHandler;

  /// True while a Command Palette dialog is actively displayed.
  bool get isOpen => _isOpen;

  void _attach({
    required VoidCallback onOpen,
    required VoidCallback onClose,
  }) {
    _openHandler = onOpen;
    _closeHandler = onClose;
  }

  void _detach(VoidCallback onOpen) {
    if (identical(_openHandler, onOpen)) {
      _openHandler = null;
      _closeHandler = null;
      if (_isOpen) {
        _isOpen = false;
        notifyListeners();
      }
    }
  }

  void _setOpen(bool next) {
    if (_isOpen == next) return;
    _isOpen = next;
    notifyListeners();
  }

  /// Opens the Command Palette if it is not already open.
  void open() {
    if (_isOpen) return;
    _openHandler?.call();
  }

  /// Closes the Command Palette if it is currently open.
  void close() {
    if (!_isOpen) return;
    _closeHandler?.call();
  }

  /// Idempotently toggles the Command Palette (opens when closed, closes when open).
  void toggle() {
    if (_isOpen) {
      close();
    } else {
      open();
    }
  }
}

/// Inherited lookup scope exposing the nearest [CommandPaletteController].
class CommandPaletteControllerScope extends InheritedNotifier<CommandPaletteController> {
  const CommandPaletteControllerScope({
    super.key,
    required CommandPaletteController controller,
    required super.child,
  }) : super(notifier: controller);

  static CommandPaletteController? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<CommandPaletteControllerScope>()
        ?.notifier;
  }
}

/// Flattens a hierarchical [WorkspaceFileNode] tree into a deduplicated list of
/// [CommandPaletteFileEntry] items for fast fuzzy path matching.
List<CommandPaletteFileEntry> flattenWorkspaceFileNodes(
  List<WorkspaceFileNode> nodes, {
  int maxFiles = 240,
}) {
  final result = <CommandPaletteFileEntry>[];
  final seenPaths = <String>{};

  void visit(List<WorkspaceFileNode> list) {
    for (final node in list) {
      if (result.length >= maxFiles) return;
      if (node.isDir) {
        if (node.children.isNotEmpty) {
          visit(node.children);
        }
      } else {
        final normalizedPath = node.path.trim();
        if (normalizedPath.isEmpty || !seenPaths.add(normalizedPath)) continue;
        final name = node.name.trim().isNotEmpty
            ? node.name.trim()
            : normalizedPath.split('/').last;
        result.add(
          CommandPaletteFileEntry(
            path: normalizedPath,
            name: name,
            subtitle: node.subtitle,
          ),
        );
      }
    }
  }

  visit(nodes);
  return result;
}

/// Callback signature for supplying custom palette data (used in tests or custom hosts).
typedef CommandPaletteSnapshotBuilder = ({
  CommandPaletteRegistry registry,
  CommandPaletteCapabilities capabilities,
}) Function(BuildContext context, WidgetRef ref);

/// Global shortcut and Command Palette host mounted once inside [MaterialApp.builder].
///
/// Binds `⌘K` on Apple platforms and `Ctrl+K` on Windows/Linux via Flutter's
/// [Shortcuts] + [Actions] pipeline and enforces idempotent open/close behavior.
class CommandPaletteShortcutHost extends ConsumerStatefulWidget {
  const CommandPaletteShortcutHost({
    super.key,
    required this.child,
    this.navigatorKey,
    this.controller,
    this.snapshotBuilder,
    this.isApplePlatformOverride,
  });

  final Widget child;
  final GlobalKey<NavigatorState>? navigatorKey;
  final CommandPaletteController? controller;
  final CommandPaletteSnapshotBuilder? snapshotBuilder;
  final bool? isApplePlatformOverride;

  @override
  ConsumerState<CommandPaletteShortcutHost> createState() =>
      _CommandPaletteShortcutHostState();
}

class _CommandPaletteShortcutHostState
    extends ConsumerState<CommandPaletteShortcutHost> {
  final CommandPaletteRegistry _sharedRegistry = CommandPaletteRegistry();
  NavigatorState? _activeDialogNavigator;

  CommandPaletteController get _controller =>
      widget.controller ?? CommandPaletteController.instance;

  bool get _isApplePlatform {
    final override = widget.isApplePlatformOverride;
    if (override != null) return override;
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
  }

  @override
  void initState() {
    super.initState();
    _controller._attach(onOpen: _handleOpen, onClose: _handleClose);
  }

  @override
  void didUpdateWidget(covariant CommandPaletteShortcutHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? CommandPaletteController.instance)
          ._detach(_handleOpen);
      _controller._attach(onOpen: _handleOpen, onClose: _handleClose);
    }
  }

  @override
  void dispose() {
    _controller._detach(_handleOpen);
    super.dispose();
  }

  NavigatorState? _resolveNavigator() {
    return widget.navigatorKey?.currentState ??
        grassBagNavigatorKey.currentState ??
        Navigator.maybeOf(context);
  }

  void _handleClose() {
    if (!_controller.isOpen) return;
    final nav = _activeDialogNavigator ?? _resolveNavigator();
    if (nav != null && nav.canPop()) {
      nav.pop();
    } else {
      _controller._setOpen(false);
    }
  }

  void _handleOpen() {
    if (!mounted || _controller.isOpen) return;
    final nav = _resolveNavigator();
    final dialogContext = nav?.context ?? context;
    if (!dialogContext.mounted) return;

    final snapshot = widget.snapshotBuilder != null
        ? widget.snapshotBuilder!(dialogContext, ref)
        : _buildDefaultSnapshot(dialogContext, nav);

    _activeDialogNavigator = nav;
    _controller._setOpen(true);

    unawaited(
      showCommandPaletteSheet(
        dialogContext,
        registry: snapshot.registry,
        capabilities: snapshot.capabilities,
        isApplePlatform: _isApplePlatform,
        onDismissed: () {
          _activeDialogNavigator = null;
          _controller._setOpen(false);
        },
      ),
    );
  }

  ({
    CommandPaletteRegistry registry,
    CommandPaletteCapabilities capabilities,
  }) _buildDefaultSnapshot(
    BuildContext navContext,
    NavigatorState? nav,
  ) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final liveCaps = snap.liveCapabilities;
    final isConnected = snap.connectionPhase == ConnectionPhase.connected;

    bool domainAvailable(String domain) {
      if (!isConnected || liveCaps == null) return true;
      if (!liveCaps.domains.containsKey(domain)) return true;
      return liveCaps.hasDomain(domain);
    }

    final capabilities = CommandPaletteCapabilities(
      supportsWorkspaceSearch:
          domainAvailable('workspace') && domainAvailable('files'),
      supportsTerminal: domainAvailable('terminal'),
      supportsExportMarkdown: !snap.isTemporaryChat,
      supportsBackgroundJobs: domainAvailable('jobs'),
      supportsScheduledTasks: domainAvailable('schedule'),
      supportsSubagents: domainAvailable('subagents'),
      supportsPlugins: domainAvailable('plugins'),
      supportsPresets: domainAvailable('presets'),
      isTemporaryChat: snap.isTemporaryChat,
      hasActiveSession:
          snap.turns.isNotEmpty || (snap.activeSessionId?.isNotEmpty ?? false),
      isDarkTheme: snap.isDark,
    );

    void popToMainShellIfNeeded() {
      if (nav != null && nav.canPop()) {
        nav.popUntil((route) => route.isFirst);
      }
    }

    void pushPage(Widget page) {
      nav?.push(GrassBagPageRoute<void>(builder: (_) => page));
    }

    void openWebUi() => pushPage(const OfficialWebPage());

    void openSettings({
      SettingsSection? section,
      String? hostId,
    }) {
      pushPage(
        SettingsPage(
          initialSection: section,
          initialHostDetailId: hostId,
          onOpenWebUi: openWebUi,
        ),
      );
    }

    void openTerminal() => pushPage(const TerminalPage());

    void openWorkspaceSearch() {
      final sz = MediaQuery.sizeOf(navContext);
      final isTabletLayout =
          (sz.width >= 840 && sz.height >= 480) ||
              (sz.width >= 680 && sz.height >= 640);
      if (isTabletLayout) {
        popToMainShellIfNeeded();
        ctrl.requestOpenWorkbenchTab(0, ensureTabletOpen: true);
        return;
      }
      pushPage(
        SessionDetailContent(
          isTabletPane: false,
          initialTab: 0,
          onOpenTerminal: openTerminal,
          onOpenWebUi: openWebUi,
          onOpenHostDetail: (hostId) => openSettings(
            section: SettingsSection.hosts,
            hostId: hostId,
          ),
        ),
      );
    }

    Future<void> exportMarkdown() async {
      final latest = ref.read(appProvider);
      if (latest.isTemporaryChat) return;
      final activeTitle = latest.activeSession?.title ?? '新对话';
      final fileChanges = [
        for (final diff in latest.workspaceDiffs)
          SessionExportFileChange(
            path: diff.path,
            added: diff.added,
            removed: diff.removed,
            previousPath: diff.previousPath,
            summary: diff.summary,
            binary: diff.binary,
            untracked: diff.untracked,
          ),
      ];
      final exported = SessionMarkdownExporter.export(
        title: activeTitle,
        turns: latest.turns,
        sessionId: latest.activeSessionId,
        workspaceName: latest.activeWorkspaceDisplayName,
        modelName: latest.modelName,
        fileChanges: fileChanges,
        options: SessionMarkdownExportOptions(
          isTemporaryChat: false,
          hasUnloadedHistory: latest.hasMoreTurns,
        ),
      );
      await Clipboard.setData(ClipboardData(text: exported.markdown));
      ctrl.showToast('已复制 Markdown', tone: ToastTone.ok);
    }

    final sessions = [
      for (final s in snap.sessions)
        CommandPaletteSessionEntry(
          id: s.id,
          title: s.title,
          workspaceName: s.workspaceName,
          updatedAtMs: s.updatedAt,
          isActive: s.id == snap.activeSessionId,
          isRunning: s.running,
          hasPendingApproval: s.pendingApproval,
          isPinned: s.pinned,
          isArchived: s.archived,
        ),
    ];

    final files = flattenWorkspaceFileNodes(snap.workspaceFiles);

    final callbacks = CommandPaletteCallbacks(
      onNewChat: () {
        popToMainShellIfNeeded();
        ctrl.startNewChat();
      },
      onToggleTemporaryChat: () {
        popToMainShellIfNeeded();
        ctrl.toggleTemporaryChatMode();
      },
      onOpenTerminal: openTerminal,
      onWorkspaceSearch: openWorkspaceSearch,
      onExportMarkdown: exportMarkdown,
      onToggleTheme: () => ctrl.setDark(!ref.read(appProvider).isDark),
      onOpenSettings: openSettings,
      onSelectSession: (sessionId) {
        popToMainShellIfNeeded();
        ctrl.selectSession(sessionId);
      },
      onOpenFile: (path, name) {
        if (!navContext.mounted) return;
        showWorkspaceFilePreviewSheet(
          navContext,
          path: path,
          title: name,
        );
      },
      onOpenBackgroundJobs: () => pushPage(const JobsPage()),
      onOpenScheduledTasks: () => pushPage(const SchedulesPage()),
      onOpenSubagents: () => pushPage(const SubagentsPage()),
      onOpenPlugins: () => pushPage(const PluginsCenterPage()),
      onOpenPresets: () => pushPage(const PresetsManagerPage()),
    );

    final items = CommandPaletteRegistry.buildDefaultItems(
      capabilities: capabilities,
      callbacks: callbacks,
      sessions: sessions,
      files: files,
      isApplePlatform: _isApplePlatform,
    );
    _sharedRegistry.replaceAll(items);

    return (
      registry: _sharedRegistry,
      capabilities: capabilities,
    );
  }

  @override
  Widget build(BuildContext context) {
    final shortcuts = <ShortcutActivator, Intent>{
      const SingleActivator(
        LogicalKeyboardKey.keyK,
        meta: true,
        includeRepeats: false,
      ): const ToggleCommandPaletteIntent(),
      if (!_isApplePlatform)
        const SingleActivator(
          LogicalKeyboardKey.keyK,
          control: true,
          includeRepeats: false,
        ): const ToggleCommandPaletteIntent(),
    };

    return CommandPaletteControllerScope(
      controller: _controller,
      child: Shortcuts(
        shortcuts: shortcuts,
        child: Actions(
          actions: <Type, Action<Intent>>{
            ToggleCommandPaletteIntent: CallbackAction<ToggleCommandPaletteIntent>(
              onInvoke: (_) {
                _controller.toggle();
                return null;
              },
            ),
          },
          child: widget.child,
        ),
      ),
    );
  }
}
