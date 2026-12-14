part of 'mini_app_skill_registry.dart';

/// Only the local state subset of the UI protocol is safe without a live
/// runner. Keep this closed by default: no Flutter context, host, clipboard,
/// fallback navigation or implicit approval. The controller is disposable
/// scratch state; only the registry can commit a fully successful plan.
class _ActionIssue implements Exception {
  const _ActionIssue(this.code, this.path, this.message);
  final String code;
  final String path;
  final String message;
}

class _StepBindings extends GbExpressionContext {
  _StepBindings(Map<String, dynamic> state, this.args, this.path) : super(state: state);
  final Map<String, dynamic> args;
  final String path;

  // Resolve parameters exactly once. Values supplied by callers are data, not
  // another round of templates, actions, destination keys or confirmation flags.
  @override
  Object? evaluate(String rawExpr) {
    final expression = rawExpr.trim();
    if (expression.startsWith('args.')) {
      final name = expression.substring(5);
      if (!args.containsKey(name)) {
        throw _ActionIssue('MISSING_ARGUMENT', path, '缺少技能引用的参数，请检查 args。');
      }
      return args[name];
    }
    return super.evaluate(expression);
  }
}

class _LocalActionPlan {
  static const _permitted = {
    'set_state',
    'toggle_state',
    'increment',
    'append_item',
    'toggle_item',
    'remove_item',
    'reset_state',
  };
  static const _foreground = {
    'navigate',
    'pop',
    'toast',
    'copy',
    'open_url',
    'open_host_settings',
    'dsh_prompt',
    'sdui_action',
  };
  final _steps = <({String path, GbUiAction action})>[];
  int _count = 0;

  _LocalActionPlan(Map<String, dynamic> root) {
    _check(root, 'action', 0);
  }

  void _check(Object? node, String path, int depth) {
    Never bad(String message) => throw _ActionIssue('INVALID_ACTION', path, message);
    if (depth > 16 || ++_count > 256) bad('批次过深或步骤过多，请拆分。');
    if (node is! Map<String, dynamic>) bad('步骤必须是包含 type 的动作对象。');
    if (node['type'] is! String) bad('请声明动作 type。');
    final kind = (node['type'] as String).trim().toLowerCase();
    if (_foreground.contains(kind) ||
        node['destructive'] == true ||
        node['style'] == 'danger' ||
        node['confirm'] == true ||
        node['requiresConfirmation'] == true ||
        ['confirmTitle', 'confirmText', 'confirmMessage']
            .any((k) => node[k]?.toString().isNotEmpty == true)) {
      throw _ActionIssue('FOREGROUND_REQUIRED', path, '需要前台操作或单独确认，请自行打开小程序。');
    }
    if (kind == 'batch') {
      final children = node['steps'];
      if (children is! List || children.isEmpty) bad('batch 需要非空 steps 数组。');
      for (var i = 0; i < children.length; i++) {
        _check(children[i], '$path.steps[$i]', depth + 1);
      }
      return;
    }
    if (!_permitted.contains(kind)) {
      throw _ActionIssue('UNSUPPORTED_ACTION', path, '此动作不支持后台执行，请检查技能定义。');
    }
    if (node.containsKey('steps')) bad('只有 batch 可以包含步骤。');
    if (node['payload'] != null && node['payload'] is! Map<String, dynamic>) bad('payload 必须是对象。');
    final action = GbUiAction.tryParse(node);
    if (action == null) bad('动作格式无效。');
    if (kind != 'reset_state') {
      final target = node['target'] ?? node['key'] ?? node['id'];
      if (target is! String ||
          target.trim().isEmpty ||
          action.target != target ||
          target.contains('{{') ||
          target.split('.').any((p) => p.trim().isEmpty)) {
        bad('请指定固定的本地状态 target。');
      }
      if (kind.endsWith('_item') && target.contains('.')) bad('列表动作须指向顶层列表。');
      if (kind == 'set_state' && action.value == null && !node.containsKey('value')) bad('缺少 value。');
    }
    _steps.add((path: path, action: action));
  }

  Future<void> stage(GbMiniAppController ctrl, Map<String, dynamic> args) async {
    for (final step in _steps) {
      final action = step.action;
      final path = step.path;
      Never bad(String reason) => throw _ActionIssue('INVALID_STATE_ACTION', path, reason);
      final target = action.target?.trim() ?? '';
      final kind = action.type.trim().toLowerCase();
      final expr = _StepBindings(ctrl.state, args, path);
      final payload = action.payload ?? const <String, dynamic>{};
      Object? value(Object? raw) => expr.resolve(raw, deep: true);
      num number(Object? raw) {
        final parsed = raw is num
            ? raw
            : raw is String
                ? num.tryParse(raw)
                : null;
        if (parsed == null || !parsed.isFinite) bad('需要有效数字。');
        return parsed;
      }

      final segments = target.split('.');
      Object? parent = ctrl.state;
      for (final segment in segments.take(segments.length - 1)) {
        parent = (parent as Map?)?[segment];
        if (parent != null && parent is! Map) bad('目标路径会覆盖已有的非对象数据。');
      }
      final old = ctrl.readStateValue(target);
      switch (kind) {
        case 'set_state':
          final next = value(action.value);
          if (next == null && action.value != null) bad('未找到要设置的值。');
          ctrl.setStateValue(target, next);
        case 'toggle_state':
          ctrl.toggleState(target);
        case 'increment':
          final by = number(value(action.value ?? payload['by'] ?? 1));
          final min = payload['min'] == null ? null : number(value(payload['min']));
          final max = payload['max'] == null ? null : number(value(payload['max']));
          if (min != null && max != null && min > max) bad('min 不能大于 max。');
          if (old != null) number(old);
          ctrl.increment(target, by: by, min: min, max: max);
          number(ctrl.readStateValue(target));
        case 'append_item':
          if (old != null && old is! List) bad('目标不是列表。');
          final clear = payload['clearKey'];
          if (clear != null &&
              (clear is! String || clear.contains('.') || clear.contains('{{') || clear.trim() == target)) {
            bad('请检查 clearKey。');
          }
          if (!ctrl.appendItem(target, value(action.value ?? payload['item']), clearKey: clear as String?)) {
            bad('要添加的内容为空。');
          }
        case 'toggle_item':
        case 'remove_item':
          final index = number(value(action.value ?? payload['index']));
          if (index < 0 || index != index.truncateToDouble() || old is! List || index >= old.length) {
            bad('列表位置不存在，请先读取最新数据。');
          }
          if (kind == 'toggle_item') {
            final field = payload['field'] ?? 'done';
            if (field is! String ||
                field.trim().isEmpty ||
                field.contains('{{') ||
                !ctrl.toggleListItemField(target, index.toInt(), field.trim())) {
              bad('无法切换该字段。');
            }
          } else if (!ctrl.removeItem(target, index.toInt())) {
            bad('无法移除该项。');
          }
        case 'reset_state':
          if (!await ctrl.resetState()) bad('重置未完成。');
        default:
          bad('此动作没有本地实现。');
      }
    }
  }
}
