/// The render boundary. No Flutter/Swift types, credentials, interpreter
/// objects, executable strings, or presentation callbacks in the wire map.
/// This is independent of the public mini-app *authoring* schema.
const gbSurfaceVersion = 1;

enum GbElement {
  page,
  column,
  row,
  section,
  grid,
  hero,
  metric,
  text,
  label,
  symbol,
  button,
  toggle,
  slider,
  stepper,
  field,
  secureField,
  search,
  progress,
  spacer,
  divider,
  item,
  picker,
  code
}

enum GbInput { press, change, submit, refresh }

typedef GbHandler = void Function(Object? value);

/// Stable within a page; changing the control kind creates a new identity.
extension type const GbNodeId(String value) {}

final class GbElementNode {
  GbElementNode({
    required this.id,
    required this.kind,
    Map<String, Object> props = const {},
    List<GbElementNode> children = const [],
    Map<GbInput, GbHandler> handlers = const {},
  })  : props = Map.unmodifiable(props),
        children = List.unmodifiable(children),
        handlers = Map.unmodifiable(handlers);

  final GbNodeId id;
  final GbElement kind;
  final Map<String, Object> props;
  final List<GbElementNode> children;
  final Map<GbInput, GbHandler> handlers;

  bool accepts(GbInput event, Object? value) {
    if (props['disabled'] == true || !handlers.containsKey(event)) return false;
    if (event == GbInput.refresh) {
      return kind == GbElement.page && value == null;
    }
    if (event == GbInput.press) {
      return (kind == GbElement.button ||
              kind == GbElement.item ||
              (kind == GbElement.page && props['nativeBack'] == true)) &&
          value == null;
    }
    if (event == GbInput.submit &&
        kind != GbElement.field &&
        kind != GbElement.secureField &&
        kind != GbElement.search) {
      return false;
    }
    switch (kind) {
      case GbElement.toggle:
        return value is bool;
      case GbElement.field || GbElement.secureField || GbElement.search:
        return value is String && value.length <= 32768;
      case GbElement.picker:
        return value is int &&
            value >= 0 &&
            value < (props['options'] as List).length;
      case GbElement.stepper || GbElement.slider:
        if (value is! num || !value.isFinite) return false;
        final min = props['min'] as num;
        final max = props['max'] as num;
        final step = props['step'] as num?;
        if (value < min || value > max) return false;
        if (step == null) return true;
        final n = (value - min) / step;
        return n.isFinite && (n - n.roundToDouble()).abs() < 1e-6;
      default:
        return false;
    }
  }

  Map<String, Object> toWire() => {
        'id': id.value,
        'kind': kind.name,
        'props': props,
        'events': [for (final e in handlers.keys) e.name],
        'children': [for (final node in children) node.toWire()],
      };
}

/// Reject the entire scene on incompatibility. Never silently omit just
/// a permission prompt, a control, or an unrecognized script modifier.
final class GbSurfaceTree {
  GbSurfaceTree(this.root) {
    var units = 0;
    void visit(GbElementNode node, int depth, bool enabled) {
      final key = node.id.value;
      if (key.isEmpty ||
          key.length > 768 ||
          nodes.containsKey(node.id) ||
          nodes.length >= 512 ||
          depth > 32) {
        throw const FormatException('invalid identity or oversized tree');
      }
      enabled = enabled && node.props['disabled'] != true;
      if (enabled && node.handlers.isNotEmpty) _enabled.add(node.id);
      nodes[node.id] = node;
      units += key.length;
      for (final p in node.props.entries) {
        final v = p.value;
        if (v is String) {
          units += v.length;
        } else if (v is List<String>) {
          for (final s in v) {
            units += s.length;
          }
        } else if (v is! bool && (v is! num || !v.isFinite)) {
          throw const FormatException('invalid value');
        }
      }
      if (units > 131072) throw const FormatException('scene too large');
      for (final child in node.children) {
        visit(child, depth + 1, enabled);
      }
    }

    visit(root, 0, true);
  }

  final GbElementNode root;
  final nodes = <GbNodeId, GbElementNode>{};
  final _enabled = <GbNodeId>{};
  bool dispatch(GbNodeId id, GbInput event, Object? value) {
    final node = nodes[id];
    if (node == null || !_enabled.contains(id) || !node.accepts(event, value)) {
      return false;
    }
    node.handlers[event]!(value);
    return true;
  }
}

/// Isolated per mounted host. Samples from a replaced page, disabled action,
/// duplicate packets and old buttons must not reach the new closure table.
final class GbSurfaceSession {
  GbSurfaceSession(this.token);
  final int token;
  int _revision = 0;
  int _sequence = 0;
  GbSurfaceTree? _current;
  bool _closed = false;
  int get revision => _revision;
  int get acknowledged => _sequence;

  void update(GbSurfaceTree tree, {bool changed = true}) {
    if (_closed) return;
    _current = tree;
    if (changed) _revision++;
  }

  void close() {
    _closed = true;
    _current = null;
  }

  bool receive(Object? wire) {
    final tree = _current;
    if (_closed ||
        tree == null ||
        wire is! Map ||
        wire['version'] != gbSurfaceVersion ||
        wire['token'] != token ||
        wire['revision'] != _revision ||
        wire['id'] is! String) {
      return false;
    }
    final seq = wire['seq'];
    if (seq is! int || seq <= _sequence) return false;
    final input =
        GbInput.values.where((e) => e.name == wire['event']).firstOrNull;
    if (input == null) return false;
    final id = GbNodeId(wire['id'] as String);
    final val = wire['value'];
    if (!tree.dispatch(id, input, val)) return false;
    _sequence = seq;
    return true;
  }
}
