import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'hermes_settings_port.dart';

/// Localized Chinese labels for Hermes Gateway's 15 config tabs & common keys.
const Map<String, (String, String?)> kHermesConfigCatalog =
    <String, (String, String?)>{
  // 15 canonical config tabs
  'general': ('常规设置', '基础运行模式、语言与默认行为'),
  'agent': ('智能体引擎', '模型迭代步数、系统提示与执行策略'),
  'terminal': ('终端执行后端', '本地/Docker/SSH/Daytona 终端后端与超时'),
  'display': ('界面与显示', '主题、字体、流式显示与提示词外观'),
  'delegation': ('子代理委派', '多代理并发深度、模型路由与隔离策略'),
  'memory': ('记忆系统', '内建记忆、写入审批与外部记忆插件'),
  'compression': ('上下文压缩', '长对话自动摘要阈值与保留轮次'),
  'security': ('安全与审批', '命令审批级别、沙箱限制与凭证脱敏'),
  'browser': ('浏览器工具', 'CDP 连接、抓取策略与无头模式'),
  'voice': ('实时语音', '语音模式、实时引擎与打断灵敏度'),
  'tts': ('语音合成 (TTS)', '朗读引擎、音色与流式输出设置'),
  'stt': ('语音识别 (STT)', '转写引擎、语言与采样设置'),
  'logging': ('日志与诊断', '日志等级、保留策略与共享指标'),
  'discord': ('Discord 平台', 'Discord 机器人与频道路由配置'),
  'auxiliary': ('辅助模型', '摘要、标题生成与轻量任务专用模型'),

  // Common Hermes config fields
  'model': ('默认模型', '当前 Profile 默认使用的推理模型'),
  'provider': ('模型提供商', '模型路由使用的 Provider 标识'),
  'reasoning_effort': ('思考深度', '平衡推理深度与首包响应速度'),
  'max_iterations': ('最大迭代轮次', '单回合工具调用循环上限'),
  'approval_mode': ('审批模式', '控制危险命令与文件改动的确认策略'),
  'yolo': ('自动放行模式 (YOLO)', '跳过常规工具确认提示（高风险）'),
  'write_approval': ('记忆写入人工审批', 'Agent 修改长期记忆前进入待审队列'),
  'backend': ('执行后端', '终端或子代理使用的运行后端'),
  'timeout': ('超时时间 (秒)', null),
  'enabled': ('启用此功能', null),
  'public_url': ('对外访问地址 (public_url)', '经反向代理暴露时的完整 HTTPS 地址'),
  'trusted_proxies': ('可信反向代理列表', '允许透传 X-Forwarded-* 的反代 IP/CIDR'),
  'api_key': ('API 密钥', '加密保护的访问凭据'),
};

const Map<String, String> kHermesOptionLabels = <String, String>{
  'ask': '每次询问',
  'smart': '智能放行',
  'auto': '自动',
  'yolo': '全部自动放行',
  'off': '关闭',
  'minimal': '极轻',
  'low': '轻度',
  'medium': '均衡',
  'high': '深度',
  'xhigh': '超高',
  'max': '极限',
  'local': '本机执行',
  'docker': 'Docker 容器',
  'ssh': '远端 SSH',
  'relay': '服务端中继',
  'direct': '客户端直连',
  'queue': '排队发送',
  'steer': '中途插话',
};

const Set<String> _kForbiddenDictKeys = <String>{
  '__proto__',
  'constructor',
  'prototype',
};

/// Normalizes Hermes Gateway's `GET /api/config/schema` (flat `fields` + `tabs`
/// or nested JSON Schema) into GrassBag's [FormFieldSpec] IR and computes
/// minimal `set`/`unset` mutations compatible with `PUT /api/config`.
class HermesSchemaNormalizer implements SchemaNormalizerPort {
  const HermesSchemaNormalizer();

  static const HermesSchemaNormalizer instance = HermesSchemaNormalizer();

  /// Converts a raw `/api/config/schema` response into a structured
  /// `{ "properties": { "<tab>": { "type": "object", "properties": ... } } }`
  /// JSON-Schema tree grouped by the 15 Hermes tabs.
  @override
  Map<String, dynamic> normalizeToJsonSchema(Map<String, dynamic> rawSchema) {
    // Already a standard JSON-schema object with `properties`?
    if (rawSchema['properties'] is Map &&
        rawSchema['fields'] is! List &&
        rawSchema['fields'] is! Map) {
      return Map<String, dynamic>.from(_deepCopy(rawSchema) as Map);
    }

    // Real `GET /api/config/schema` (`config_env.py`) returns `category_order` + `fields: Record<path, schema>`.
    final rawTabs = rawSchema['category_order'] ??
        rawSchema['tabs'] ??
        rawSchema['groups'] ??
        rawSchema['sections'];
    final orderedTabs = <String>[];
    if (rawTabs is List) {
      for (final item in rawTabs) {
        final name = item is Map
            ? (item['id'] ?? item['name'] ?? item['key'] ?? '').toString().trim()
            : item.toString().trim();
        if (name.isNotEmpty && !orderedTabs.contains(name)) {
          orderedTabs.add(name);
        }
      }
    }
    if (orderedTabs.isEmpty) {
      orderedTabs.addAll(HermesSettingsPort.canonicalConfigTabs);
    }

    final fieldsList = <dynamic>[];
    final rawFields = rawSchema['fields'];
    if (rawFields is List) {
      fieldsList.addAll(rawFields);
    } else if (rawFields is Map) {
      for (final entry in rawFields.entries) {
        if (entry.value is Map) {
          fieldsList.add(<String, dynamic>{
            'path': entry.key.toString(),
            'key': entry.key.toString(),
            ...Map<String, dynamic>.from(entry.value as Map),
          });
        }
      }
    }
    if (rawTabs is List) {
      for (final item in rawTabs) {
        if (item is Map && item['fields'] is List) {
          final tabId = (item['id'] ?? item['name'] ?? item['key'] ?? '').toString().trim();
          for (final f in item['fields'] as List) {
            if (f is Map) {
              fieldsList.add(<String, dynamic>{
                if (tabId.isNotEmpty) 'tab': tabId,
                ...Map<String, dynamic>.from(f),
              });
            }
          }
        }
      }
    }
    final groupedProps = <String, Map<String, dynamic>>{};
    for (final tab in orderedTabs) {
      groupedProps[tab] = <String, dynamic>{};
    }

    for (final item in fieldsList) {
      if (item is! Map) continue;
      final f = Map<String, dynamic>.from(item);
      final rawPath = (f['path'] ?? f['key'] ?? f['name'] ?? '').toString().trim();
      if (rawPath.isEmpty) continue;
      final tab = (f['category'] ??
              f['tab'] ??
              f['group'] ??
              f['section'] ??
              _inferTab(rawPath))
          .toString()
          .trim();
      final targetTab = tab.isEmpty ? HermesSettingsPort.nsGeneral : tab;
      final bucket = groupedProps.putIfAbsent(
        targetTab,
        () => <String, dynamic>{},
      );
      final propKey = rawPath.startsWith('$targetTab.')
          ? rawPath.substring(targetTab.length + 1)
          : rawPath;
      bucket[propKey] = _fieldEntryToJsonSchema(f, propKey);
    }

    final rootProps = <String, dynamic>{};
    for (final entry in groupedProps.entries) {
      if (entry.value.isEmpty) continue;
      rootProps[entry.key] = <String, dynamic>{
        'type': 'object',
        'title': resolveFieldTitle(entry.key),
        if (resolveFieldDescription(entry.key) != null)
          'description': resolveFieldDescription(entry.key),
        'properties': entry.value,
      };
    }

    return <String, dynamic>{
      'type': 'object',
      'title': rawSchema['title']?.toString() ?? 'Hermes 配置',
      'properties': rootProps,
    };
  }

  /// Normalizes a single Hermes tab's fields into a flat JSON schema object.
  Map<String, dynamic> extractTabSchema(
    Map<String, dynamic> rawSchema,
    String tabName,
  ) {
    final root = normalizeToJsonSchema(rawSchema);
    final props = root['properties'];
    if (props is Map && props[tabName] is Map) {
      return Map<String, dynamic>.from(props[tabName] as Map);
    }
    return <String, dynamic>{
      'type': 'object',
      'title': resolveFieldTitle(tabName),
      'properties': const <String, dynamic>{},
    };
  }

  /// Builds a Hermes `PUT /api/config` payload (`deep merge` + `unset` paths)
  /// from [FormMutationOp]s produced by [computeMutationOps].
  Map<String, dynamic> buildPutConfigPayload(
    List<FormMutationOp> ops, {
    String? namespacePrefix,
  }) {
    final patch = <String, dynamic>{};
    final unsetPaths = <List<String>>[];

    for (final op in ops) {
      final fullPath = <String>[
        if (namespacePrefix != null && namespacePrefix.trim().isNotEmpty)
          ...namespacePrefix.trim().split('.').where((s) => s.isNotEmpty),
        for (final seg in op.path)
          ...seg.split('.').where((s) => s.isNotEmpty),
      ];
      if (fullPath.isEmpty) continue;
      if (op.kind == FormMutationOpKind.unset) {
        unsetPaths.add(fullPath);
      } else {
        _setNestedValue(patch, fullPath, op.value);
      }
    }

    if (unsetPaths.isNotEmpty) {
      patch['unset'] = unsetPaths;
    }
    return patch;
  }

  @override
  FormFieldSpec normalizeToFieldSpec(
    Map<String, dynamic> rawSchema, {
    String rootKey = '',
  }) {
    final normalized = normalizeToJsonSchema(rawSchema);
    return _specFromJsonSchema(normalized, key: rootKey);
  }

  @override
  List<FormSectionSpec> buildSections(FormFieldSpec rootSpec) =>
      rootSpec.toSections();

  @override
  String resolveFieldTitle(String key, {String? explicitTitle}) {
    final trimmedExplicit = explicitTitle?.trim() ?? '';
    if (trimmedExplicit.isNotEmpty) return trimmedExplicit;
    final cleanKey = key.trim();
    final leaf = cleanKey.contains('.') ? cleanKey.split('.').last : cleanKey;
    final entry = kHermesConfigCatalog[cleanKey] ?? kHermesConfigCatalog[leaf];
    if (entry != null) return entry.$1;
    return leaf
        .replaceAll('_', ' ')
        .replaceAll('-', ' ')
        .split(' ')
        .where((s) => s.isNotEmpty)
        .map((w) => w[0].toUpperCase() + w.substring(1))
        .join(' ');
  }

  @override
  String? resolveFieldDescription(String key, {String? explicitDescription}) {
    final trimmedExplicit = explicitDescription?.trim() ?? '';
    if (trimmedExplicit.isNotEmpty) return trimmedExplicit;
    final cleanKey = key.trim();
    final leaf = cleanKey.contains('.') ? cleanKey.split('.').last : cleanKey;
    final entry = kHermesConfigCatalog[cleanKey] ?? kHermesConfigCatalog[leaf];
    return entry?.$2;
  }

  @override
  String resolveOptionLabel(Object? rawOption) {
    if (rawOption == null) return '未设置';
    final s = rawOption.toString().trim();
    return kHermesOptionLabels[s.toLowerCase()] ?? s;
  }

  @override
  bool matchesSecretPath(List<String> path, Iterable<String> secretPaths) {
    if (path.isEmpty) return false;
    final joined = path.join('.');
    for (final pattern in secretPaths) {
      final clean = pattern.trim();
      if (clean.isEmpty) continue;
      if (clean == joined) return true;
      final pSegs = clean.split('.');
      if (pSegs.length != path.length) continue;
      var matched = true;
      for (var i = 0; i < pSegs.length; i++) {
        if (pSegs[i] != '*' && pSegs[i] != path[i]) {
          matched = false;
          break;
        }
      }
      if (matched) return true;
    }
    return false;
  }

  @override
  List<FormMutationOp> computeMutationOps(
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    Set<String> secretPaths = const <String>{},
  }) {
    final ops = <FormMutationOp>[];
    _diffMaps(before, after, const <String>[], secretPaths, ops);
    return ops;
  }

  @override
  String? validateDictKey(String rawKey) {
    final trimmed = rawKey.trim();
    if (trimmed.isEmpty) return '键名不能为空';
    if (trimmed.length > 96) return '键名过长（最多 96 字符）';
    if (_kForbiddenDictKeys.contains(trimmed)) return '禁止使用保留键名 "$trimmed"';
    if (trimmed.contains('.') ||
        trimmed.contains('\n') ||
        trimmed.contains('\r') ||
        trimmed.contains('\u0000')) {
      return '键名不能包含点号或控制字符';
    }
    return null;
  }

  @override
  num? parseFiniteNumber(String raw, {required bool isInteger}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (isInteger) {
      return int.tryParse(trimmed);
    }
    final parsed = double.tryParse(trimmed);
    if (parsed == null || !parsed.isFinite) return null;
    return parsed;
  }

  String _inferTab(String rawPath) {
    final first = rawPath.split('.').first.trim().toLowerCase();
    if (HermesSettingsPort.canonicalConfigTabs.contains(first)) {
      return first;
    }
    return HermesSettingsPort.nsGeneral;
  }

  Map<String, dynamic> _fieldEntryToJsonSchema(
    Map<String, dynamic> f,
    String key,
  ) {
    final rawType = (f['type'] ?? 'string').toString().trim().toLowerCase();
    final mappedType = switch (rawType) {
      'bool' || 'boolean' => 'boolean',
      'int' || 'integer' => 'integer',
      'float' || 'double' || 'number' => 'number',
      'list' || 'array' => 'array',
      'dict' || 'map' => 'dict',
      'object' => 'object',
      'any' => 'any',
      _ => 'string',
    };
    final out = <String, dynamic>{
      'type': mappedType,
      'title': resolveFieldTitle(
        key,
        explicitTitle: (f['label'] ?? f['title'])?.toString(),
      ),
      if (resolveFieldDescription(
            key,
            explicitDescription: (f['description'] ?? f['help'])?.toString(),
          ) !=
          null)
        'description': resolveFieldDescription(
          key,
          explicitDescription: (f['description'] ?? f['help'])?.toString(),
        ),
      if (f.containsKey('default')) 'default': f['default'],
      if (f['required'] == true) 'required': true,
      if (f['read_only'] == true || f['readOnly'] == true) 'readOnly': true,
      if (f['secret'] == true || f['sensitive'] == true) 'secret': true,
      if (f['nullable'] == true) 'nullable': true,
      if (f['options'] is List) 'enum': f['options'],
      if (f['enum'] is List) 'enum': f['enum'],
      if (f['choices'] is List) 'enum': f['choices'],
      if (f['min'] is num) 'minimum': f['min'],
      if (f['minimum'] is num) 'minimum': f['minimum'],
      if (f['max'] is num) 'maximum': f['max'],
      if (f['maximum'] is num) 'maximum': f['maximum'],
      if (f['step'] is num) 'step': f['step'],
      if (f['items'] is Map) 'items': f['items'],
      if (f['properties'] is Map) 'properties': f['properties'],
    };
    if (mappedType == 'array' && !out.containsKey('items')) {
      out['items'] = const <String, dynamic>{'type': 'string'};
    }
    if (mappedType == 'dict' && !out.containsKey('additionalProperties')) {
      out['additionalProperties'] = const <String, dynamic>{'type': 'string'};
    }
    return out;
  }

  FormFieldSpec _specFromJsonSchema(
    Map<String, dynamic> schema, {
    required String key,
  }) {
    final typeStr = (schema['type'] ?? 'string').toString().trim().toLowerCase();
    final kind = switch (typeStr) {
      'object' => FormFieldKind.object,
      'dict' => FormFieldKind.dict,
      'array' => FormFieldKind.array,
      'oneof' || 'oneOf' => FormFieldKind.oneOf,
      'const' => FormFieldKind.constant,
      'boolean' || 'bool' => FormFieldKind.boolean,
      'integer' || 'int' => FormFieldKind.integer,
      'number' || 'float' || 'double' => FormFieldKind.number,
      'any' => FormFieldKind.any,
      _ => FormFieldKind.string,
    };

    final rawProps = schema['properties'];
    final props = <FormFieldSpec>[];
    if (rawProps is Map) {
      for (final entry in rawProps.entries) {
        if (entry.value is Map) {
          final k = entry.key.toString();
          props.add(
            _specFromJsonSchema(
              Map<String, dynamic>.from(entry.value as Map),
              key: k,
            ),
          );
        }
      }
    }

    final isSecret = schema['secret'] == true ||
        schema['role'] == 'secret' ||
        key.toLowerCase().contains('secret') ||
        key.toLowerCase().contains('password') ||
        key.toLowerCase().contains('api_key') ||
        key.toLowerCase().contains('token');
    final role = isSecret
        ? FormFieldRole.secret
        : (schema['format'] == 'textarea'
            ? FormFieldRole.textarea
            : FormFieldRole.standard);

    return FormFieldSpec(
      key: key,
      kind: kind,
      title: resolveFieldTitle(key, explicitTitle: schema['title']?.toString()),
      description: resolveFieldDescription(
        key,
        explicitDescription: schema['description']?.toString(),
      ),
      defaultValue: schema['default'],
      hasDefault: schema.containsKey('default'),
      constValue: schema['constValue'],
      required: schema['required'] == true,
      hidden: schema['hidden'] == true,
      readOnly: schema['readOnly'] == true,
      nullable: schema['nullable'] == true,
      allowCustom: schema['allowCustom'] == true,
      isSecret: isSecret,
      format: schema['format']?.toString(),
      role: role,
      enumValues: schema['enum'] is List
          ? List<Object?>.unmodifiable(schema['enum'] as List)
          : const <Object?>[],
      minimum: schema['minimum'] is num ? schema['minimum'] as num : null,
      maximum: schema['maximum'] is num ? schema['maximum'] as num : null,
      step: schema['step'] is num ? (schema['step'] as num).toDouble() : null,
      properties: List<FormFieldSpec>.unmodifiable(props),
      itemSpec: schema['items'] is Map
          ? _specFromJsonSchema(
              Map<String, dynamic>.from(schema['items'] as Map),
              key: '',
            )
          : null,
      valueSpec: schema['additionalProperties'] is Map
          ? _specFromJsonSchema(
              Map<String, dynamic>.from(schema['additionalProperties'] as Map),
              key: '',
            )
          : null,
    );
  }

  void _diffMaps(
    Map<String, dynamic> before,
    Map<String, dynamic> after,
    List<String> prefix,
    Set<String> secretPaths,
    List<FormMutationOp> ops,
  ) {
    final allKeys = <String>{...before.keys, ...after.keys};
    for (final k in allKeys) {
      final path = <String>[...prefix, k];
      final hasBefore = before.containsKey(k);
      final hasAfter = after.containsKey(k);
      final bVal = before[k];
      final aVal = after[k];
      final isSecret = matchesSecretPath(path, secretPaths);

      if (hasBefore && !hasAfter) {
        if (!isSecret) {
          ops.add(FormMutationOp(kind: FormMutationOpKind.unset, path: path));
        }
        continue;
      }
      if (!hasBefore && hasAfter) {
        if (isSecret && (aVal == null || aVal.toString().trim().isEmpty)) {
          continue;
        }
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: path,
            value: _deepCopy(aVal),
          ),
        );
        continue;
      }
      if (isSecret &&
          (aVal == null ||
              aVal.toString().trim().isEmpty ||
              aVal.toString() == '[REDACTED]' ||
              aVal.toString() == '********')) {
        continue;
      }
      if (bVal is Map && aVal is Map) {
        _diffMaps(
          Map<String, dynamic>.from(bVal),
          Map<String, dynamic>.from(aVal),
          path,
          secretPaths,
          ops,
        );
      } else if (!_deepEquals(bVal, aVal)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: path,
            value: _deepCopy(aVal),
          ),
        );
      }
    }
  }

  static void _setNestedValue(
    Map<String, dynamic> root,
    List<String> path,
    dynamic value,
  ) {
    var cursor = root;
    for (var i = 0; i < path.length - 1; i++) {
      final seg = path[i];
      final next = cursor[seg];
      if (next is Map<String, dynamic>) {
        cursor = next;
      } else if (next is Map) {
        final copy = Map<String, dynamic>.from(next);
        cursor[seg] = copy;
        cursor = copy;
      } else {
        final created = <String, dynamic>{};
        cursor[seg] = created;
        cursor = created;
      }
    }
    cursor[path.last] = value;
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final e in a.entries) {
        if (!b.containsKey(e.key) || !_deepEquals(e.value, b[e.key])) {
          return false;
        }
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  static dynamic _deepCopy(dynamic src) {
    if (src is Map) {
      return <String, dynamic>{
        for (final e in src.entries) e.key.toString(): _deepCopy(e.value),
      };
    }
    if (src is List) {
      return <dynamic>[for (final item in src) _deepCopy(item)];
    }
    return src;
  }
}
