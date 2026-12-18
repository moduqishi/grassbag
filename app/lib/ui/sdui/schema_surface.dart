part of 'schemastery_form.dart';

// This is a projection, not a second form implementation. The editor continues
// to own the normalized schema, unsaved values, write policy, JSON, errors and
// mutation diff. Never pass raw schemas or namespace values through the codec.
GbSurfaceTree? _schemaSurface(
  SchemasteryForm form,
  Map<String, dynamic> schema, {
  required AgentKernelPort kernel,
  required SchemaNormalizerPort normalizer,
  required dynamic Function(List<String>, dynamic) read,
  required List<SchemaDynamicOption>? Function(List<String>) options,
  required bool dirty,
  required bool saving,
  required void Function(List<String>, Object?) write,
  required VoidCallback editJson,
  required Future<void> Function() save,
}) {
  if (form.secretPaths.isNotEmpty) return null;
  var nodeCount = 0;
  Never unsupported() => throw const FormatException('use full schema editor');
  void consumeBudget() {
    if (++nodeCount > kSduiMaxNodes) unsupported();
  }

  const shared = {
    'type',
    'title',
    'description',
    'default',
    'required',
    'hidden',
    'readOnly'
  };
  final privateKey = RegExp(
      r'(password|passphrase|api[_-]?key|secret|credential|bearer|access[_-]?token|^token$|authorization|cookie|private[_-]?key)',
      caseSensitive: false);

  void allowed(Map data, Set<String> keys) {
    if (data.keys.any((key) => !keys.contains(key))) unsupported();
    if (data['required'] != null && data['required'] is! bool) unsupported();
  }

  bool scalar(Object? v) =>
      v is bool || v is String || (v is num && v.isFinite);
  final locked = form.readOnly || saving;
  final page = <GbElementNode>[
    if (form.viewportTitle.isNotEmpty)
      GbElementNode(
          id: const GbNodeId('form-title'),
          kind: GbElement.text,
          props: {'title': form.viewportTitle, 'font': 'title2', 'bold': true}),
    if (form.viewportSubtitle.isNotEmpty)
      GbElementNode(
          id: const GbNodeId('form-subtitle'),
          kind: GbElement.text,
          props: {
            'title': form.viewportSubtitle,
            'foregroundStyle': 'secondary'
          }),
  ];
  final loose = <GbElementNode>[];
  final grouped = <GbElementNode>[];

  GbElementNode field(List<String> path, Map<String, dynamic> f) {
    consumeBudget();
    final key = path.last;
    final type = f['type'] ?? 'string';
    allowed(f, {...shared, 'enum', 'minimum', 'maximum', 'step', 'constValue'});
    if (!const {'const', 'string', 'boolean', 'integer', 'number'}
            .contains(type) ||
        path.any(privateKey.hasMatch)) {
      unsupported();
    }
    final id = 'field:${path.map(Uri.encodeComponent).join('/')}';
    final title = normalizer.resolveFieldTitle(
      key,
      explicitTitle: f['title']?.toString(),
    );
    final desc = normalizer.resolveFieldDescription(
      key,
      explicitDescription: f['description']?.toString(),
    );
    final current = read(path, f['default']);
    if (current != null && !scalar(current)) unsupported();
    final disabled = locked || f['readOnly'] == true || type == 'const';
    GbElementNode control(
            GbElement kind, Map<String, Object> props, GbHandler onEdit) =>
        GbElementNode(id: GbNodeId(id), kind: kind, props: {
          'title': title,
          if (desc != null) 'subtitle': desc,
          if (disabled) 'disabled': true,
          ...props
        }, handlers: {
          if (!disabled) GbInput.change: onEdit
        });
    if (type == 'const' || f['readOnly'] == true) {
      final value = current ?? f['constValue'] ?? '';
      if (!scalar(value)) unsupported();
      return GbElementNode(
          id: GbNodeId(id),
          kind: GbElement.text,
          props: {'title': '$title：$value${desc == null ? '' : '\n$desc'}'});
    }
    if (type == 'boolean') {
      if (current != null && current is! bool) unsupported();
      return control(GbElement.toggle, {'value': current == true}, (v) {
        if (v is bool) write(path, v);
      });
    }
    final dynamicOptions = options(path);
    if (dynamicOptions != null && dynamicOptions.isNotEmpty) {
      if (dynamicOptions.length > 128) unsupported();
      return GbElementNode(id: GbNodeId(id), kind: GbElement.section, props: {
        'header': title,
        if (desc != null) 'footer': desc
      }, children: [
        for (final (i, option) in dynamicOptions.indexed)
          GbElementNode(
              id: GbNodeId('$id:option:$i'),
              kind: GbElement.item,
              props: {
                'title': option.label,
                'subtitle': option.description,
                'selected': current?.toString() == option.value,
                if (disabled) 'disabled': true
              },
              handlers: {
                if (!disabled) GbInput.press: (_) => write(path, option.value)
              }),
      ]);
    }
    if (f.containsKey('enum')) {
      final values = f['enum'];
      if (values is! List ||
          values.length > 128 ||
          values.isEmpty ||
          !values.every(scalar) ||
          values.toSet().length != values.length) {
        unsupported();
      }
      final index = values.indexOf(current);
      if (index < 0) unsupported(); // never invent a selected value
      return control(
          GbElement.picker,
          {
            'options': <String>[
              for (final v in values) normalizer.resolveOptionLabel(v)
            ],
            'value': index,
            'pickerStyle': 'menu',
          }, (v) {
        final idx = v is int ? v : (v is num && v.isFinite ? v.toInt() : -1);
        if (idx >= 0 && idx < values.length) {
          write(path, values[idx]);
        }
      });
    }
    if (type == 'integer' || type == 'number') {
      final lo = f['minimum'], hi = f['maximum'];
      final integer = type == 'integer' || f['step'] == 1;
      if (lo is! num ||
          hi is! num ||
          !lo.isFinite ||
          !hi.isFinite ||
          lo >= hi ||
          hi - lo > 100 ||
          (f['step'] != null && f['step'] != 1) ||
          (integer && (lo != lo.round() || hi != hi.round()))) {
        unsupported();
      }
      final value = current ?? lo;
      if (value is! num ||
          !value.isFinite ||
          value < lo ||
          value > hi ||
          (integer && value != value.round())) {
        unsupported();
      }
      return control(
          GbElement.slider,
          {
            'value': value,
            'min': lo,
            'max': hi,
            if (integer) 'step': 1,
          }, (v) {
        if (v is! num || !v.isFinite) return;
        final clamped = v.clamp(lo, hi);
        write(
          path,
          integer ? clamped.round() : double.parse(clamped.toStringAsFixed(2)),
        );
      });
    }
    final text = read(path, null) ?? '';
    if (text is! String || text.length > 32768 || text.contains('\n')) {
      unsupported();
    }
    final d = f['default'];
    if (d != null && d is! String) unsupported();
    return control(
        GbElement.field,
        {
          'value': text,
          'placeholder': d is String && d.isNotEmpty ? '默认 $d' : '输入 $title'
        }, (v) {
      if (v is! String) return;
      write(path, v == '' && f['required'] != true ? null : v);
    });
  }

  Map<String, dynamic> properties(Map<String, dynamic> data) {
    allowed(data, {...shared, 'properties'});
    final props = data['properties'];
    if ((data['type'] ?? 'object') != 'object' ||
        data['readOnly'] == true ||
        props is! Map<String, dynamic> ||
        props.isEmpty ||
        props.length > 512) {
      unsupported();
    }
    return props;
  }

  try {
    for (final entry in properties(schema).entries) {
      final data = entry.value;
      final key = entry.key;
      if (data is! Map<String, dynamic> || key.isEmpty) unsupported();
      if (data['hidden'] == true) continue;
      if (data['type'] == 'object') {
        final children = <GbElementNode>[];
        for (final child in properties(data).entries) {
          if (child.value is! Map<String, dynamic> || child.key.isEmpty) {
            unsupported();
          }
          if (child.value['hidden'] == true) continue;
          children.add(
              field([key, child.key], child.value as Map<String, dynamic>));
        }
        if (children.isNotEmpty) {
          grouped.add(GbElementNode(
              id: GbNodeId('object:$key'),
              kind: GbElement.section,
              props: {
                'header': normalizer.resolveFieldTitle(
                  key,
                  explicitTitle: data['title']?.toString(),
                )
              },
              children: children));
        }
      } else {
        loose.add(field([key], data));
      }
    }
    if (loose.isEmpty && grouped.isEmpty) return null;
    if (form.readOnly) {
      page.add(GbElementNode(
          id: const GbNodeId('locked'),
          kind: GbElement.text,
          props: {
            'title': form.readOnlyMessage ?? '当前部署将此配置设为只读，仅支持查看。',
            'tone': 'warn'
          }));
    }
    if (form.showJsonToggle) {
      page.add(GbElementNode(
          id: const GbNodeId('json'),
          kind: GbElement.button,
          props: {
            'title': 'JSON 源码',
            'icon': 'curlybraces',
            if (saving) 'disabled': true
          },
          handlers: {
            if (!saving) GbInput.press: (_) => editJson()
          }));
    }
    if (loose.isNotEmpty) {
      page.add(GbElementNode(
          id: const GbNodeId('fields'),
          kind: GbElement.section,
          children: loose));
    }
    page.addAll(grouped);
    if (!form.readOnly) {
      page.add(GbElementNode(
          id: const GbNodeId('save'),
          kind: GbElement.button,
          props: {
            'title': kernel.formatSavingLabel(
              saving: saving,
              dirty: dirty,
              submitLabel: form.submitLabel,
            ),
            'buttonStyle': 'primary',
            'icon': saving ? 'hourglass' : 'checkmark',
            if (saving) 'disabled': true
          },
          handlers: {
            if (!saving) GbInput.press: (_) => unawaited(save())
          }));
    }
    return GbSurfaceTree(GbElementNode(
        id: const GbNodeId('form'), kind: GbElement.page, children: page));
  } on FormatException {
    return null;
  }
}
