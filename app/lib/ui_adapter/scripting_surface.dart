import 'dart:async';

import 'mini_app_theme.dart';
import 'scripting_runtime.dart';
import 'surface_tree.dart';

/// Lowers only an already resolved UI tree. A single ScriptingEngine still
/// owns hooks, closures, heap, permissions, navigation and persistence.
final class ScriptingSurface {
  ScriptingSurface._(this.engine);
  final ScriptingEngine engine;
  int _remaining = 512;

  static const _unsupportedThemeTags = {'ThemeProvider', 'ErrorBoundary'};

  static GbSurfaceTree? compile(
    ScriptingVNode root,
    ScriptingEngine engine, {
    MiniAppThemeConfig? themeConfig,
    MiniAppThemeData? themeData,
  }) {
    if (engine.disposed) return null;
    if (!GbSurfaceThemeMeta.canRenderNatively(
      themeConfig,
      resolvedTheme: themeData,
    )) {
      return null;
    }
    final themeMeta = GbSurfaceThemeMeta.resolve(
      config: themeConfig,
      resolvedTheme: themeData,
    );
    try {
      return GbSurfaceTree(
        ScriptingSurface._(engine)._lower(root, '', 0, 0),
        theme: themeMeta,
      );
    } on FormatException {
      return null; // Whole-page compatibility renderer, never a partial tree.
    }
  }

  /// Project the same immutable tree onto GrassBag's existing renderer.
  /// No second evaluator, no script source, and no host bridge round-trip.
  static ScriptingVNode grassBagNode(GbSurfaceTree tree) {
    ScriptingVNode project(GbElementNode node) {
      final p = <String, Object?>{...node.props};
      final layout = p.remove('layout');
      final tag = layout is String
          ? layout
          : _tags.entries.firstWhere((e) => e.value == node.kind).key;
      if (node.kind == GbElement.symbol) p['systemName'] = p.remove('icon');
      if (node.kind == GbElement.picker) {
        p['value'] = (p['options'] as List)[p['value'] as int];
      }
      for (final event in node.handlers.keys) {
        final name = switch (event) {
          GbInput.press => 'action',
          GbInput.change => 'onChanged',
          GbInput.submit => 'onSubmitted',
          GbInput.refresh => 'onRefresh',
        };
        p[name] = ScriptingHostFunction.sync((args) {
          Object? value = event == GbInput.press ? null : args.firstOrNull;
          if (node.kind == GbElement.picker) {
            value = (p['options'] as List).indexOf(value.toString());
          }
          tree.dispatch(node.id, event, value);
          return null;
        });
      }
      return ScriptingVNode(
          tag: tag,
          key: node.id.value,
          isFragment: layout == 'fragment',
          props: p,
          children: node.kind == GbElement.text
              ? [p.remove('title') ?? '']
              : node.children.map(project).toList());
    }

    return project(tree.root);
  }

  static const _tags = {
    'NavigationStack': GbElement.page,
    'NavigationView': GbElement.page,
    'List': GbElement.column,
    'Form': GbElement.column,
    'ScrollView': GbElement.column,
    'VStack': GbElement.column,
    'HStack': GbElement.row,
    'Section': GbElement.section,
    'MetricGrid': GbElement.grid,
    'HeroCard': GbElement.hero,
    'MetricCard': GbElement.metric,
    'Text': GbElement.text,
    'Label': GbElement.label,
    'Image': GbElement.symbol,
    'Button': GbElement.button,
    'Toggle': GbElement.toggle,
    'Stepper': GbElement.stepper,
    'Slider': GbElement.slider,
    'TextField': GbElement.field,
    'SecureField': GbElement.secureField,
    'SearchBar': GbElement.search,
    'Divider': GbElement.divider,
    'Spacer': GbElement.spacer,
    'ProgressView': GbElement.progress,
    'Picker': GbElement.picker,
    'CodeBlock': GbElement.code,
  };

  static const _containers = {
    GbElement.page,
    GbElement.column,
    GbElement.row,
    GbElement.grid,
    GbElement.section,
  };
  static const _fields = {
    GbElement.field,
    GbElement.secureField,
    GbElement.search
  };
  static const _change = {
    'onChanged',
    'onChange',
    'onValueChange',
    'onChangeText'
  };

  Never _unsupported() =>
      throw const FormatException('unsupported script node');

  GbElementNode _lower(
      ScriptingVNode node, String parent, int index, int depth) {
    if (--_remaining < 0 || depth > 32 || (engine.restrictedPreview && !node.previewSafe)) _unsupported();
    if (!node.isFragment && _unsupportedThemeTags.contains(node.tag)) {
      _unsupported();
    }
    if (node.props['__gb_theme_provider__'] == true ||
        node.props['__gb_error_boundary__'] == true) {
      _unsupported();
    }
    if (node.props['style'] is Map) _unsupported();
    if (node.props.containsKey('surfaceStyle') &&
        node.props['surfaceStyle'] != null) {
      _unsupported();
    }
    final kind =
        node.isFragment ? GbElement.column : _tags[node.tag] ?? _unsupported();
    final props = Map<String, Object?>.of(node.props)..remove('key');
    final key = node.key ?? node.props['key'];
    if (key != null && key is! String && key is! num) _unsupported();
    final id =
        '$parent/${kind.name}:${key == null ? index : "key-${Uri.encodeComponent(key.toString())}"}';
    if (id.length > 768) _unsupported();
    final p = <String, Object>{};
    final handlers = <GbInput, GbHandler>{};
    final children = <GbElementNode>[];

    Object? take(Iterable<String> names) {
      for (final k in names) {
        if (props.containsKey(k)) return props.remove(k);
      }
      return null;
    }

    String string(Object? v) =>
        v is String || v is num ? v.toString() : _unsupported();
    num number(Object? v) => v is num && v.isFinite ? v : _unsupported();
    void scalar(String target, [List<String>? names]) {
      final v = take(names ?? [target]);
      if (v != null) p[target] = string(v);
    }

    void flag(String name) {
      final v = props.remove(name);
      if (v != null) p[name] = v is bool ? v : _unsupported();
    }

    ScriptingCallable? callback(Iterable<String> keys) {
      final v = take(keys);
      return v == null
          ? null
          : v is ScriptingCallable
              ? v
              : _unsupported();
    }

    void fire(ScriptingCallable? cb, [List<Object?> args = const []]) {
      if (cb != null && !engine.disposed) {
        unawaited(engine.invokeCallback(cb, args));
      }
    }

    flag('disabled');
    scalar('accessibilityLabel');
    scalar('preferredColorScheme');
    if (props.containsKey('flex')) p['flex'] = number(props.remove('flex'));
    if (_containers.contains(kind)) {
      if (kind == GbElement.column) {
        p['layout'] = node.isFragment ? 'fragment' : node.tag;
      }
      if (kind == GbElement.section) {
        scalar('header');
        scalar('footer');
      }
      if (kind == GbElement.page) scalar('navigationTitle');
      if (kind == GbElement.grid) {
        final columns = number(props.remove('columns') ?? 2);
        if (columns < 1 || columns > 6 || columns != columns.toInt()) {
          _unsupported();
        }
        p['columns'] = columns.toInt();
      }
      if (props.containsKey('spacing')) {
        p['spacing'] = number(props.remove('spacing')).clamp(0, 120);
      }
      scalar('alignment');
      for (final child in node.children) {
        if (child == null || child is bool) continue;
        final sub = child is ScriptingVNode
            ? child
            : ScriptingVNode(tag: 'Text', children: [string(child)]);
        children.add(_lower(sub, id, children.length, depth + 1));
      }
    } else {
      scalar('title', ['title', 'label']);
      scalar('subtitle');
      scalar('icon', ['systemImage', 'icon', 'systemName']);
      if (node.children.isNotEmpty) {
        if (p['title'] != null) _unsupported();
        p['title'] = node.children.map(string).join();
      }
      switch (kind) {
        case GbElement.hero || GbElement.metric:
          scalar('value');
          scalar('delta');
          scalar('badge');
          scalar('tone');
        case GbElement.text || GbElement.label:
          if (p['title'] == null) scalar('title', ['text', 'value']);
          scalar('font');
          flag('bold');
          scalar('foregroundStyle');
        case GbElement.symbol:
          if (p['icon'] == null) _unsupported();
        case GbElement.code:
          scalar('code');
          scalar('language');
        case GbElement.button:
          final cb = callback(['action', 'onPress', 'onTap', 'onClick']);
          if (cb != null) handlers[GbInput.press] = (_) => fire(cb);
          scalar('buttonStyle');
          scalar('role');
        case GbElement.progress:
          final value = props.remove('value');
          final total = number(props.remove('total') ?? 1);
          if (total <= 0) _unsupported();
          if (value != null) p['value'] = (number(value) / total).clamp(0, 1);
        case GbElement.spacer || GbElement.divider:
          break;
        case GbElement.toggle ||
              GbElement.slider ||
              GbElement.stepper ||
              GbElement.field ||
              GbElement.search ||
              GbElement.secureField ||
              GbElement.picker:
          final raw = take(_fields.contains(kind)
              ? ['value', 'text']
              : kind == GbElement.toggle
                  ? ['value', 'isOn', 'checked']
                  : kind == GbElement.picker
                      ? ['value', 'selection']
                      : ['value']);
          final observable = raw is Map ? raw['__gb_observable__'] : null;
          final obs = observable is ScriptingObservable ? observable : null;
          final value = obs == null ? raw : obs.value;
          final cb = callback(_change);
          Object? Function(Object?) convert = (v) => v;
          if (_fields.contains(kind)) {
            p['value'] = string(value ?? '');
            if (props.remove('maxLines') case final lines? when lines != 1) {
              _unsupported();
            }
            scalar('placeholder', ['placeholder', 'prompt']);
            final submit = callback(['onSubmit', 'onSubmitted']);
            if (submit != null) {
              handlers[GbInput.submit] = (v) => fire(submit, [v]);
            }
          } else if (kind == GbElement.toggle) {
            p['value'] = value is bool ? value : _unsupported();
          } else if (kind == GbElement.picker) {
            final options = props.remove('options');
            if (options is! List || options.isEmpty || options.length > 128) {
              _unsupported();
            }
            final labels = List<String>.unmodifiable(options.map(string));
            final idx = labels.indexOf(string(value));
            if (idx < 0 || labels.toSet().length != labels.length) {
              _unsupported();
            }
            p['value'] = idx;
            p['options'] = labels;
            scalar('pickerStyle', ['pickerStyle', 'style']);
            convert = (v) => options[v as int];
          } else {
            final min = number(props.remove('min') ?? 0);
            final max = number(props.remove('max') ?? 100);
            final step =
                props.remove('step') ?? (kind == GbElement.stepper ? 1 : null);
            final current = number(value ?? min);
            if (max <= min ||
                !(max - min).isFinite ||
                current < min ||
                current > max) {
              _unsupported();
            }
            p.addAll({'min': min, 'max': max, 'value': current});
            if (step != null) {
              final stride = number(step);
              if (stride <= 0 ||
                  stride > max - min ||
                  (max - min) / stride > 1000000) {
                _unsupported();
              }
              p['step'] = stride;
              if (stride is int && min is int && max is int && current is int) {
                convert = (v) => (v as num).round();
              }
            }
            scalar('unit');
          }
          if (obs != null || cb != null) {
            handlers[GbInput.change] = (v) {
              if (engine.disposed) return;
              final next = convert(v);
              obs?.setValue(next);
              fire(cb, [next]);
            };
          }
        default:
          _unsupported();
      }
    }
    if (props.isNotEmpty) _unsupported();
    return GbElementNode(
        id: GbNodeId(id),
        kind: kind,
        props: p,
        handlers: handlers,
        children: children);
  }
}
