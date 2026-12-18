import 'mini_app_theme.dart';
import 'surface_tree.dart';
import 'ui_expression.dart';
import 'ui_protocol.dart';

/// A single render projection for two distinct authoring contracts. An SDUI
/// string is ALWAYS literal; even text that looks like a mini-app expression
/// must not evaluate against host data. All actions stay as local closures.
final class GbDeclarativeSurface {
  GbDeclarativeSurface.miniApp({
    required this.onChange,
    required this.onAction,
    required this.copy,
  }) : sduiButton = null;
  GbDeclarativeSurface.sdui({
    required this.sduiButton,
    required this.copy,
  })  : onChange = null,
        onAction = null;

  final void Function(String key, Object? value)? onChange;
  final void Function(GbExpressionContext context, GbUiAction action)? onAction;
  final GbElementNode Function(String path, Map<String, dynamic> item)?
      sduiButton;
  final void Function(String value) copy;
  int _visits = 0;

  bool get _literal => sduiButton != null;

  GbSurfaceTree? compile(
    Map<String, dynamic> node, {
    GbExpressionContext expression = const GbExpressionContext(),
    List<GbElementNode> prefix = const [],
    bool compact = false,
    void Function()? onRefresh,
    MiniAppThemeConfig? themeConfig,
    MiniAppThemeData? themeData,
  }) {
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
    _visits = 0;
    try {
      final body = _node(node, 'body', expression, 0, compact);
      return GbSurfaceTree(
        GbElementNode(
          id: const GbNodeId('declared'),
          kind: GbElement.page,
          handlers: {
            if (onRefresh != null) GbInput.refresh: (_) => onRefresh()
          },
          children: [
            ...prefix,
            if (body != null) body,
          ],
        ),
        theme: themeMeta,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Never _reject() =>
      throw const FormatException('unsupported declarative surface');

  List<Map<String, dynamic>> _maps(Object? raw) {
    if (raw is! List || raw.length > 512 || raw.any((v) => v is! Map)) {
      _reject();
    }
    return [for (final v in raw) Map<String, dynamic>.from(v as Map)];
  }

  GbElementNode? _node(Map<String, dynamic> node, String path,
      GbExpressionContext e, int depth, bool compact) {
    if (depth > 24 || ++_visits > 512) _reject();
    if (node['style'] is Map ||
        node['surfaceStyle'] != null ||
        node['theme'] != null) {
      _reject();
    }
    final raw = node['type']?.toString() ?? 'text';
    final type = _literal ? raw : raw.trim().toLowerCase();
    if (!_literal &&
        type != 'if' &&
        !e.resolveBool(node['when'], fallback: true)) {
      return null;
    }
    String string(Object? value, [String fallback = '']) => _literal
        ? (value?.toString() ?? fallback)
        : e.resolveString(value, fallback: fallback);
    double number(Object? value, [double fallback = 0]) {
      if (!_literal) return e.resolveDouble(value, fallback: fallback);
      final n = double.tryParse(value?.toString() ?? '');
      return n != null && n.isFinite ? n : fallback;
    }

    void allow(String attrs) {
      final keys = {'type', if (!_literal) 'when', ...attrs.split(' ')};
      if (node.keys.any((key) => !keys.contains(key))) _reject();
    }

    GbElementNode leaf(
      GbElement kind,
      Map<String, Object> props, {
      List<GbElementNode> children = const [],
      Map<GbInput, GbHandler> handlers = const {},
    }) =>
        GbElementNode(
            id: GbNodeId('$path:${kind.name}'),
            kind: kind,
            props: props,
            handlers: handlers,
            children: children);
    GbElementNode? child(Map<String, dynamic> data, Object suffix,
            [GbExpressionContext? expr]) =>
        _node(data, '$path/$suffix', expr ?? e, depth + 1, compact);
    List<GbElementNode> children(List<Map<String, dynamic>> list) => [
          for (final (i, n) in list.indexed)
            if (child(n, i) case final c?) c
        ];
    String tone([String fallback = 'neutral']) =>
        switch (string(node['tone'], fallback)) {
          'good' || 'ok' || 'success' => 'ok',
          'warn' || 'warning' => 'warn',
          'bad' || 'danger' || 'error' => 'error',
          'accent' || 'info' || 'primary' => 'accent',
          'muted' => 'muted',
          _ => 'neutral'
        };
    final label = string(node['label'] ?? node['title']);
    final gap = number(node['gap'] ?? node['spacing'], 10).clamp(0, 64);
    switch (type) {
      case 'column':
      case 'row':
      case 'vstack':
      case 'hstack':
      case 'card':
      case 'section':
        final section = type == 'section' || type == 'card';
        final row = type == 'row' || type == 'hstack';
        if (_literal && (type == 'vstack' || type == 'hstack')) _reject();
        allow(section
            ? 'title subtitle children gap spacing'
            : 'children gap spacing');
        final entries = children(_maps(node['children']));
        if (section) {
          return leaf(
              GbElement.section,
              {
                'header': string(node['title']),
                'footer': string(node['subtitle'])
              },
              children: entries);
        }
        if (row && compact && entries.length > 2) {
          return leaf(GbElement.grid, {'columns': 2, 'spacing': gap},
              children: entries);
        }
        return leaf(row ? GbElement.row : GbElement.column,
            {'spacing': gap, if (row) 'alignment': 'top'},
            children: entries);
      case 'text':
        allow(_literal ? 'value style tone' : 'value text style tone');
        final style = string(node['style']);
        return leaf(GbElement.text, {
          'title': string(node['value'] ?? node['text']),
          'tone': tone(),
          'font': switch (style) {
            'headline' => 'title3',
            'title' => 'headline',
            'subtitle' => 'subheadline',
            'mono' => 'mono',
            'caption' => 'caption',
            _ => 'body'
          }
        });
      case 'metric':
        allow('label value delta hint tone');
        return leaf(GbElement.metric, {
          'title': label,
          'value': string(node['value'], '-'),
          'delta': string(node['delta'] ?? node['hint']),
          'tone': tone(),
          'flex': 1
        });
      case 'alert':
        allow('title message value tone');
        final style = tone('warn');
        return leaf(GbElement.hero, {
          'title': string(node['title']),
          'subtitle': string(node['message'] ?? node['value']),
          'icon': switch (style) {
            'ok' => 'checkmark.circle',
            'accent' => 'info.circle',
            _ => 'exclamationmark.triangle'
          },
          'tone': style
        });
      case 'kv_list':
        allow('items');
        final rows = <GbElementNode>[];
        for (final (i, item) in _maps(node['items']).indexed) {
          if (item.keys
              .any((k) => !const {'key', 'value', 'copyable'}.contains(k))) {
            _reject();
          }
          final key = string(item['key']), value = string(item['value']);
          rows.add(GbElementNode(
              id: GbNodeId('$path/kv$i'),
              kind: GbElement.row,
              children: [
                GbElementNode(
                    id: GbNodeId('$path/key$i'),
                    kind: GbElement.text,
                    props: {'title': key, 'foregroundStyle': 'secondary'}),
                GbElementNode(
                    id: GbNodeId('$path/value$i'),
                    kind: GbElement.text,
                    props: {'title': value, 'flex': 1}),
                if (item['copyable'] == true)
                  GbElementNode(
                      id: GbNodeId('$path/copy$i'),
                      kind: GbElement.button,
                      props: {
                        'title': '复制',
                        'accessibilityLabel': '复制$key',
                        'icon': 'doc.on.doc'
                      },
                      handlers: {
                        GbInput.press: (_) => copy(value)
                      }),
              ]));
        }
        return leaf(GbElement.column, {'spacing': 12}, children: rows);
      case 'progress':
        allow(_literal ? 'value max label' : 'value max label style tone');
        final max = number(node['max'], 100);
        final indeterminate = !_literal &&
            (string(node['style']) == 'circular' ||
                (node['value'] == null && string(node['style']) != 'linear'));
        return leaf(GbElement.progress, {
          'title': label,
          'tone': tone('accent'),
          if (!indeterminate)
            'value': max <= 0 ? 0.0 : (number(node['value']) / max).clamp(0, 1)
        });
      case 'actions':
        allow('items');
        final items = _maps(node['items']);
        if (items.any(
            (item) => item.containsKey('type') && item['type'] != 'button')) {
          _reject();
        }
        return leaf(GbElement.column, {'spacing': 8},
            children: children([
              for (final item in items) {...item, 'type': 'button'}
            ]));
      case 'button':
        if (_literal) {
          allow('id actionId label style variant confirmText payload');
          if (node['payload'] != null && node['payload'] is! Map) _reject();
          return sduiButton!(path, node);
        }
        allow('label action onTap style variant fullWidth expanded');
        final action = GbUiAction.tryParse(node['action'] ?? node['onTap']);
        if (action == null) _reject();
        final style = string(node['style'] ?? node['variant']);
        return leaf(GbElement.button, {
          'title': string(node['label'], '执行'),
          'buttonStyle': style,
          if (style == 'danger' || style == 'destructive' || action.destructive)
            'role': 'destructive',
          if (node['fullWidth'] == true || node['expanded'] == true)
            'fullWidth': true
        }, handlers: {
          GbInput.press: (_) => onAction!(e, action)
        });
    }

    if (_literal) _reject();
    switch (type) {
      case 'divider':
        allow('');
        return leaf(GbElement.divider, {});
      case 'if':
        allow('condition test then else children gap spacing');
        final yes =
            e.resolveBool(node['condition'] ?? node['test'] ?? node['when']);
        final branch = node[yes ? 'then' : 'else'];
        if (branch is Map) {
          return child(
              Map<String, dynamic>.from(branch), yes ? 'then' : 'else');
        }
        if (yes && node['children'] is List) {
          return leaf(GbElement.column, {'spacing': gap},
              children: children(_maps(node['children'])));
        }
        return null;
      case 'for_each':
        allow('items template itemTemplate item empty emptyText gap spacing');
        final items = e.resolve(node['items']);
        if (items is! List || items.isEmpty) {
          final empty = node['empty'];
          if (empty is Map) {
            return child(Map<String, dynamic>.from(empty), 'empty');
          }
          return leaf(GbElement.text, {
            'title': string(node['emptyText']),
            'foregroundStyle': 'secondary'
          });
        }
        final rawTemplate =
            node['template'] ?? node['itemTemplate'] ?? node['item'];
        if (items.length > 512 || rawTemplate is! Map) _reject();
        final template = Map<String, dynamic>.from(rawTemplate);
        final rows = <GbElementNode>[];
        for (final (i, item) in items.indexed) {
          final key = item is Map && item['id'] != null
              ? 'key:${Uri.encodeComponent(item['id'].toString())}'
              : 'index:$i';
          final entry = child(template, key, e.withLoop(item: item, index: i));
          if (entry != null) rows.add(entry);
        }
        return leaf(GbElement.column,
            {'spacing': number(node['gap'] ?? node['spacing'], 8).clamp(0, 48)},
            children: rows);
    }
    final bind = node['bind']?.toString().trim() ?? '';
    if (bind.isEmpty || bind.contains('.') || onChange == null) _reject();
    final current = e.state[bind];
    void change(Object? value, {int? index}) {
      final act = GbUiAction.tryParse(node['onChange'] ?? node['action']);
      onChange!(bind, value);
      if (act != null) {
        onAction!(
            e,
            GbUiAction(
                type: act.type,
                target: act.target ?? bind,
                value: value,
                payload: {
                  ...?act.payload,
                  'value': value,
                  if (index != null) 'index': index
                },
                confirmTitle: act.confirmTitle,
                confirmMessage: act.confirmMessage,
                destructive: act.destructive,
                steps: act.steps));
      }
    }

    const attrs = 'bind label title value';
    switch (type) {
      case 'switch':
      case 'toggle':
        allow('$attrs subtitle onChange action');
        return leaf(GbElement.toggle, {
          'title': label,
          'subtitle': string(node['subtitle']),
          'value': GbExpressionContext.isTruthy(current)
        }, handlers: {
          GbInput.change: change
        });
      case 'slider':
      case 'stepper':
        final slider = type == 'slider';
        allow('$attrs min max unit ${slider ? 'divisions' : 'step'}');
        final lo = number(node['min']), hi = number(node['max'], 100);
        final div = e.resolveInt(node['divisions']);
        final step = slider
            ? (div > 0 ? (hi - lo) / div : null)
            : number(node['step'], 1);
        final value = number(current, lo);
        if (!(hi > lo) ||
            value < lo ||
            value > hi ||
            !(hi - lo).isFinite ||
            (step != null &&
                (step <= 0 ||
                    step > hi - lo ||
                    (hi - lo) / step > 1000000 ||
                    (((value - lo) / step) -
                                ((value - lo) / step).roundToDouble())
                            .abs() >
                        1e-6))) {
          _reject();
        }
        return leaf(slider ? GbElement.slider : GbElement.stepper, {
          'title': label,
          'min': lo,
          'max': hi,
          if (step != null) 'step': step,
          'value': value,
          'unit': string(node['unit'])
        }, handlers: {
          GbInput.change: (v) {
            if (v is num && !v.isFinite) return;
            change(!slider && v is num && v == v.roundToDouble() ? v.round() : v);
          }
        });
      case 'search_bar':
      case 'text_field':
        final search = type == 'search_bar';
        allow(search
            ? 'bind value placeholder'
            : 'bind value placeholder label maxLines onSubmit');
        final text = current?.toString() ?? '';
        if (e.resolveInt(node['maxLines'], fallback: 1) != 1 ||
            text.length > 32768 ||
            text.contains('\n')) {
          _reject();
        }
        final submit = GbUiAction.tryParse(node['onSubmit']);
        return leaf(search ? GbElement.search : GbElement.field, {
          'title': label,
          'value': text,
          'placeholder': string(node['placeholder'], search ? '搜索…' : '')
        }, handlers: {
          GbInput.change: change,
          if (submit != null)
            GbInput.submit: (v) {
              if (e.state[bind] != v) onChange!(bind, v);
              onAction!(e, submit);
            }
        });
      case 'picker':
      case 'segmented':
        final segmented = type == 'segmented';
        allow(segmented
            ? 'bind value options labels valueMode onChange'
            : '$attrs options style pickerStyle');
        final opts = node['options'] ?? node['labels'];
        if (opts is! List || opts.isEmpty || opts.length > 128) _reject();
        final labels = <String>[], values = <String>[];
        for (final item in opts) {
          if (item is Map &&
              item.keys.any((k) => k != 'label' && k != 'value')) {
            _reject();
          }
          labels
              .add(string(item is Map ? item['label'] ?? item['value'] : item));
          values
              .add(string(item is Map ? item['value'] ?? item['label'] : item));
        }
        if (labels.contains('')) _reject();
        final byIndex =
            segmented && (current is int || node['valueMode'] == 'index');
        final selected = byIndex
            ? (int.tryParse('$current') ?? 0).clamp(0, labels.length - 1)
            : values.indexOf(current?.toString() ?? values.first);
        final style = segmented
            ? 'segmented'
            : string(node['style'] ?? node['pickerStyle'], 'menu');
        if (selected < 0 || !const {'segmented', 'menu'}.contains(style)) {
          _reject();
        }
        return leaf(GbElement.picker, {
          'title': label,
          'options': labels,
          'value': selected,
          'pickerStyle': style
        }, handlers: {
          GbInput.change: (v) {
            if (v is num && v.isFinite && v >= 0) {
              final idx = v.toInt();
              if (idx >= 0 && idx < values.length) {
                change(byIndex ? idx : values[idx], index: idx);
              }
            }
          }
        });
      default:
        _reject();
    }
  }
}
