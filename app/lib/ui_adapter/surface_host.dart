import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import 'surface_tree.dart';

const gbSurfaceChannel = 'dev.grassbag/surfaces/v1';

/// One native host per bounded page, never per leaf or per list row.
abstract interface class GbPageBackend {
  bool supports(GbSurfaceTree tree);
  Widget build(GbPageRequest page, WidgetBuilder fallback);
}

final class GbPageRequest {
  const GbPageRequest(
      {required this.owner, required this.tree, required this.style});
  final Object owner;
  final GbSurfaceTree tree;
  final Map<String, Object> style;
}

class GbPageScope extends InheritedWidget {
  const GbPageScope({super.key, required this.backend, required super.child});
  final GbPageBackend? backend;
  static GbPageBackend? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GbPageScope>()?.backend;
  // Only move navigation into the same SwiftUI host on iOS runners that
  // advertise the complete bar. Desktop window chrome stays in its owner.
  static bool nativeChrome(BuildContext context) {
    final backend = of(context);
    return defaultTargetPlatform == TargetPlatform.iOS &&
        backend is GbSwiftBackend &&
        backend.pageChrome;
  }

  @override
  bool updateShouldNotify(GbPageScope oldWidget) =>
      backend != oldWidget.backend;
}

/// Negotiate a capability set once per engine. An old runner, a disabled
/// preference, web, and Android never attempt to instantiate an Apple view.
class GbPageRoot extends StatefulWidget {
  const GbPageRoot({super.key, required this.child});
  final Widget child;
  @override
  State<GbPageRoot> createState() => _GbPageRootState();
}

class _GbPageRootState extends State<GbPageRoot> {
  GbPageBackend? _backend;
  bool _connecting = false;

  void _ensureConnected() {
    if (_backend != null || _connecting) return;
    if (!GrassBagAppleNativeUi.isApplePlatform ||
        !const bool.fromEnvironment('GRASSBAG_APPLE_SURFACES',
            defaultValue: true)) {
      return;
    }
    _connecting = true;
    unawaited(GbSwiftBackend.connect().then((backend) {
      _connecting = false;
      if (mounted && backend != null) setState(() => _backend = backend);
    }));
  }

  void _onNativeEnabledChanged() {
    if (GrassBagAppleNativeUi.enabled.value) {
      _ensureConnected();
    }
  }

  @override
  void initState() {
    super.initState();
    GrassBagAppleNativeUi.enabled.addListener(_onNativeEnabledChanged);
    _ensureConnected();
  }

  @override
  void dispose() {
    GrassBagAppleNativeUi.enabled.removeListener(_onNativeEnabledChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: GrassBagAppleNativeUi.enabled,
        child: widget.child,
        builder: (_, enabled, child) =>
            GbPageScope(backend: enabled ? _backend : null, child: child!),
      );
}

/// Build the whole compatibility page (including its own scroll owner)
/// whenever the native backend cannot represent it without losing behavior.
class GbSurfaceHost extends StatelessWidget {
  const GbSurfaceHost({
    super.key,
    required this.owner,
    required this.tree,
    required this.fallback,
    this.padding = EdgeInsets.zero,
  });
  final Object owner;
  final GbSurfaceTree tree;
  final WidgetBuilder fallback;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final backend = GbPageScope.of(context);
    if (backend == null || !backend.supports(tree)) return fallback(context);
    final t = GrassBagTokens.of(context);
    final style = <String, Object>{
      'dark': Theme.of(context).brightness == Brightness.dark,
      'accent': t.primary.toARGB32(),
      'ink': t.text.toARGB32(),
      'secondary': t.text2.toARGB32(),
      'surface': t.card.toARGB32(),
      'solidSurface': t.cardSolid.toARGB32(),
      'warning': t.warn.toARGB32(),
      'material':
          (GrassBagGlassTierScope.maybeOf(context) ?? GrassBagGlassTier.frosted)
              .name,
      'solid': MediaQuery.highContrastOf(context),
      'top': padding.top,
      'bottom': padding.bottom,
      'left': padding.left,
      'right': padding.right,
    };
    return LayoutBuilder(builder: (ctx, box) {
      if (!box.hasBoundedHeight ||
          !box.hasBoundedWidth ||
          box.biggest.isEmpty) {
        return fallback(ctx);
      }
      return backend.build(
          GbPageRequest(owner: owner, tree: tree, style: style), fallback);
    });
  }
}

class GbSwiftBackend implements GbPageBackend {
  const GbSwiftBackend._(
      this.supported, this.editorVersion, this.seededMount, this.pageChrome);
  final bool seededMount;
  final bool pageChrome;
  final int editorVersion;
  final Set<String> supported;
  static Future<GbSwiftBackend?> connect() async {
    try {
      final r = await const MethodChannel(gbSurfaceChannel)
          .invokeMapMethod<Object?, Object?>('capabilities')
          .timeout(const Duration(seconds: 2));
      if (r?['version'] != gbSurfaceVersion || r?['kinds'] is! List) {
        return null;
      }
      return GbSwiftBackend._(
          (r!['kinds'] as List).whereType<String>().toSet(),
          r['editorVersion'] == 1 ? 1 : 0,
          r['seedVersion'] == 1,
          r['chromeVersion'] == 1);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on TimeoutException {
      return null;
    } on TypeError {
      return null;
    }
  }

  @override
  bool supports(GbSurfaceTree tree) =>
      tree.nodes.values.every((n) => supported.contains(n.kind.name));

  @override
  Widget build(GbPageRequest page, WidgetBuilder fallback) => _SwiftPage(
      key: ObjectKey(page.owner),
      page: page,
      fallback: fallback,
      seeded: seededMount);
}

/// Keep closures local even for identical consecutive trees. Compare typed
/// values before marshalling, and only replace props on unchanged topology.
/// This object owns no ticker, scheduler or view.
class GbSurfaceLink {
  GbSurfaceLink(GbPageRequest page)
      : session = GbSurfaceSession(++_token),
        _last = page {
    session.update(page.tree);
  }
  static int _token = 0;
  final GbSurfaceSession session;
  GbPageRequest _last;

  Map<String, Object> snapshot() => {
        'version': gbSurfaceVersion,
        'token': session.token,
        'revision': session.revision,
        'ack': session.acknowledged,
        'style': _last.style,
        'tree': _last.tree.root.toWire(),
      };

  static bool _propsMatch(
      Map<String, Object> before, Map<String, Object> after) {
    if (before.length != after.length) return false;
    for (final entry in before.entries) {
      final a = entry.value;
      final b = after[entry.key];
      if (a == b) continue;
      if (a is List<String> && b is List<String> && listEquals(a, b)) continue;
      return false;
    }
    return true;
  }

  Map<String, Object>? advance(GbPageRequest page) {
    final previous = _last;
    _last = page;
    final old = previous.tree.nodes;
    final next = page.tree.nodes;
    var reset =
        old.length != next.length || previous.tree.root.id != page.tree.root.id;
    final props = <String, Object>{};
    if (!reset) {
      for (final n in next.values) {
        final before = old[n.id];
        if (before == null ||
            before.kind != n.kind ||
            !listEquals(
                before.handlers.keys.toList(), n.handlers.keys.toList()) ||
            !listEquals(before.children.map((x) => x.id).toList(),
                n.children.map((x) => x.id).toList())) {
          reset = true;
          break;
        }
        if (!_propsMatch(before.props, n.props)) props[n.id.value] = n.props;
      }
    }
    final changed =
        reset || props.isNotEmpty || !mapEquals(previous.style, page.style);
    session.update(page.tree, changed: changed);
    if (!changed) return null;
    if (reset) return snapshot();
    return {
      'version': gbSurfaceVersion,
      'token': session.token,
      'revision': session.revision,
      'ack': session.acknowledged,
      'style': page.style,
      'props': props,
    };
  }
}

class _SwiftPage extends StatefulWidget {
  const _SwiftPage(
      {super.key,
      required this.page,
      required this.fallback,
      required this.seeded});
  final bool seeded;
  final GbPageRequest page;
  final WidgetBuilder fallback;
  @override
  State<_SwiftPage> createState() => _SwiftPageState();
}

class _SwiftPageState extends State<_SwiftPage> {
  late final _link = GbSurfaceLink(widget.page);
  // Creation and first layout share the same immutable frame. While the
  // platform view is being allocated, edits may advance _link independently.
  late Map<String, Object>? _initial = widget.seeded ? _link.snapshot() : null;
  MethodChannel? _channel;
  bool _failed = false;
  bool _inFlight = false;
  bool _dirty = false;

  @override
  void didUpdateWidget(_SwiftPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_failed) return;
    final delta = _link.advance(widget.page);
    if (delta != null && _channel != null) unawaited(_send(delta));
  }

  void _created(int id) {
    if (!mounted || _failed) return;
    final channel = MethodChannel('$gbSurfaceChannel/$id');
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'event') throw MissingPluginException();
      if (!mounted || _failed || ModalRoute.of(context)?.isCurrent == false) {
        return false;
      }
      return _link.session.receive(call.arguments);
    });
    final revision = _initial?['revision'];
    _initial = null;
    if (revision == _link.session.revision) {
      unawaited(_send(
          {'token': _link.session.token, 'revision': _link.session.revision},
          confirming: true));
    } else {
      unawaited(_send(_link.snapshot()));
    }
  }

  Future<void> _send(Map<String, Object> update,
      {bool confirming = false}) async {
    if (_inFlight) {
      _dirty = true;
      return;
    }
    _inFlight = true;
    try {
      var frame = update;
      while (mounted && _channel != null) {
        _dirty = false;
        final accepted = await _channel!
            .invokeMethod<bool>(confirming ? 'confirm' : 'apply', frame)
            .timeout(const Duration(seconds: 3));
        if (confirming) {
          confirming = false;
          if (accepted != true) {
            // The embedding lost or rejected creationParams. Repair once
            // with the latest validated snapshot before falling back.
            frame = _link.snapshot();
            continue;
          }
        }
        if (accepted != true) {
          _fail();
          return;
        }
        if (!_dirty) break;
        // An arbitrary number of newer edits collapse to one latest snapshot.
        frame = _link.snapshot();
      }
    } on Object {
      _fail();
    } finally {
      _inFlight = false;
    }
  }

  void _fail() {
    if (!mounted || _failed) return;
    _detach();
    setState(() => _failed = true);
  }

  void _detach() {
    _link.session.close();
    final channel = _channel;
    _channel = null;
    channel?.setMethodCallHandler(null);
    if (channel != null) {
      channel.invokeMethod<void>('dispose').ignore();
    }
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return widget.fallback(context);
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return AppKitView(
          viewType: gbSurfaceChannel,
          creationParams: _initial,
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _created);
    }
    return UiKitView(
      viewType: gbSurfaceChannel,
      creationParams: _initial,
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _created,
      gestureRecognizers: {
        Factory<OneSequenceGestureRecognizer>(
            () => VerticalDragGestureRecognizer())
      },
    );
  }
}
