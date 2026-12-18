import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// Human-friendly Chinese labels & hints for real `@deepseek-ai/dsh` settings keys.
const Map<String, (String, String?)> kDshFieldCatalog = {
  // Models & Providers
  'provider': ('模型提供方', '如 deepseek-official / deepseek-account / opencode'),
  'model': ('模型 ID', '新建对话或子代理使用的模型标识'),
  'models': ('模型列表', '配置该渠道暴露的可用模型与能力参数'),
  'providers': ('自定义模型渠道', '配置 OpenAI / Anthropic / Gemini 或兼容聚合渠道'),
  'displayName': ('显示名称', '在模型列表中展示的友好名称'),
  'api': ('协议类型', '如 openai-completions / anthropic-messages / google'),
  'id': ('标识 ID', null),
  'name': ('名称', null),
  'reasoningEffort': ('默认思考深度', '平衡推理质量与响应速度'),
  'reasoningEfforts': ('推理深度映射', '各推理档位对应的上游参数值'),
  'thinking': ('启用深度思考模式', '开启模型推理链输出'),
  'thinkingBudgets': ('思考 Token 预算', '按推理档位配置思考预算上限'),
  'maxTokens': ('单次回复最大 Token', '控制单次输出长度上限'),
  'defaultMaxTokens': ('默认最大输出 Token', '未单独指定时的模型输出上限'),
  'contextWindow': ('上下文窗口', '模型支持的最大上下文 Token 数'),
  'defaultContextWindow': ('默认上下文窗口', '用于上下文压缩与用量估算'),
  'contextWindowOverrides': ('单模型上下文覆盖', '按模型 ID 自定义上下文窗口大小'),
  'input': ('支持输入模态', '如 text / image'),
  'defaultInput': ('默认输入模态', '未单独指定时模型接受的输入类型'),
  'compat': ('协议兼容选项', '针对第三方兼容网关的字段微调'),
  'modelOverrides': ('模型参数覆盖', '按模型 ID 单独覆盖参数'),
  'streamIdleTimeoutMs': ('流式空闲超时 (ms)', '等待模型首包或下一分片的超时时间'),
  'requestTimeoutMs': ('请求超时 (ms)', '单次 API 请求超时时间'),
  'transportMaxRetries': ('网络最大重试次数', '请求瞬断时的自动重试次数'),
  'retry': ('重试策略', '配置错误码重试次数与退避间隔'),
  'backoff': ('退避策略', '重试等待间隔与抖动比例'),
  'mode': ('模式', null),
  'maxRetries': ('最大重试次数', null),
  'retryableCodes': ('可重试错误码', '遇到这些错误码时自动重试'),
  'initialDelayMs': ('初始延迟 (ms)', null),
  'maxDelayMs': ('最大延迟 (ms)', null),
  'jitterRatio': ('随机抖动比例', '0 到 1 之间，避免并发雪崩'),
  'maxAttempts': ('最大重连次数', null),
  'baseURL': ('API 接口地址', '留空使用官方地址；自定义兼容网关需含前缀'),
  'apiBase': ('API 接口地址', '自定义服务端地址'),
  'apiKey': ('API 密钥', '直接填写密钥或优先使用下方环境变量引用'),
  'apiKeyEnv': ('密钥环境变量名', '从宿主机环境变量或凭据库读取'),
  'headers': ('自定义请求头', '随请求附带的 HTTP Headers'),
  'offloadSeenImagesForCache': ('缓存历史图片以省 Token', '卸载已读图片内容优化上下文缓存'),
  'filterModelsByPlan': ('按套餐过滤模型', '仅显示当前订阅计划支持的模型'),
  'visibleModels': ('可见模型列表', '限定在模型选择器中展示的模型 ID'),
  'modelVisibility': ('模型显隐开关表', '按模型 ID 单独控制是否显示'),
  'webSearch': ('启用渠道联网搜索', null),
  'showSidebarQuota': ('侧边栏显示配额', null),
  'accounts': ('多账号配置', '配置轮换或分流使用的多组账号凭据'),
  'label': ('标签名称', null),
  'zdr': ('零数据保留 (ZDR)', '仅路由至承诺零数据留存的端点'),
  'lang': ('默认语言', null),
  'workingDir': ('工作目录', null),
  'modelsCachePath': ('模型缓存路径', null),
  'modelAccountRules': ('模型账号分流规则', null),
  'credentialCleanupRefs': ('待清理凭据引用', null),
  'accountEnrollmentTasks': ('账号注册任务', null),
  'maxRequestImageBytes': ('单请求图片总大小上限 (字节)', null),
  'maxRequestImages': ('单请求最多图片数', null),
  'requestImagePixelBudget': ('图片像素总预算', null),
  'requestImageMaxBytes': ('单张图片最大字节数', null),
  'imageOffloadCountQuantum': ('图片卸载计数粒度', null),

  // Agent, Permissions, Subagent, Shell
  'defaultPreset': ('默认操作权限预设', '控制文件编辑与终端命令的默认审批级别'),
  'selectedDefault': ('默认 Agent 预设', '新建对话默认使用的角色与工具组合'),
  'maxParallelToolCalls': ('单轮最大并发工具数', '同一步内最多同时执行的工具数量'),
  'maxDepth': ('子智能体最大递归深度', '0 禁用子智能体，1 仅允许主 Agent 派生'),
  'maxActiveSubagents': ('子智能体并行数量上限', '同时存活的子智能体总数上限'),
  'enabled': ('启用此功能', null),
  'allowedModels': ('授权子智能体模型列表', '允许 Agent 为子智能体自主选择的模型白名单'),
  'cwd': ('默认工作目录', 'Shell 未指定目录时的默认起始路径'),
  'timeoutMs': ('命令超时 (ms)', '单条命令允许运行的最长时间'),
  'maxTimeoutMs': ('最大允许超时 (ms)', '工具单次可申请的最大超时上限'),
  'maxOutputBytes': ('单流输出上限 (字节)', '超过此大小的输出自动溢写至临时文件'),
  'maxSpillBytes': ('溢写文件最大容量 (字节)', '磁盘完整输出文件的最大保留体积'),
  'graceMs': ('优雅终止宽限期 (ms)', '发送 SIGTERM 后等待进程退出的毫秒数'),

  // Web Search & Fetch
  'searchProvider': ('网页搜索提供方', 'web_search 工具默认使用的搜索引擎'),
  'fetchProvider': ('网页抓取提供方', 'web_fetch 工具默认使用的内容抓取引擎'),
  'count': ('每次搜索结果数', '1–50 条，默认 10 条'),
  'searchRequestsPerSecond': ('搜索速率限制 (QPS)', '每秒最多发起的搜索请求数'),
  'sendOriginalQuestion': ('附带原始提问', '将用户原始问题一并发送以提升相关性'),
  'searchBilling': ('搜索计费方式', '自动跟随当前会话，或固定使用账号/API Key'),
  'fetchBilling': ('抓取计费方式', '自动跟随当前会话，或固定使用账号/API Key'),
  'searchBaseURL': ('搜索 API 地址', '留空使用官方地址'),
  'searchApiKeyEnv': ('搜索密钥环境变量', null),
  'fetchBaseURL': ('抓取 API 地址', '留空使用官方地址'),
  'fetchApiKeyEnv': ('抓取密钥环境变量', null),
  'apiVersion': ('API 版本', null),
  'maxUses': ('单次请求最多搜索次数', '每次对话请求允许的服务端搜索次数上限'),

  // MCP
  'servers': ('MCP 服务器列表', '按名称配置 stdio 或 Streamable HTTP MCP 服务'),
  'transport': ('传输协议', '本地命令行 stdio 或远程 Streamable HTTP'),
  'command': ('启动命令', '如 npx / uvx / node / python3'),
  'args': ('命令行参数', '逐条添加传递给启动命令的参数'),
  'env': ('环境变量', '仅注入该 MCP 子进程的键值对'),
  'url': ('服务地址 (URL)', '远程 Streamable HTTP MCP 服务端点'),
  'toolCallTimeoutMs': ('工具调用超时 (ms)', null),
  'startupTimeoutMs': ('服务启动超时 (ms)', null),
  'closeTimeoutMs': ('服务关闭超时 (ms)', null),
  'reconnect': ('自动重连策略', '连接断开时的自动重连与退避配置'),

  // UI, Conversation, Theme, Account
  'preference': ('偏好模式', null),
  'fontSize': ('正文字号', '对话阅读区域基础字体大小'),
  'codeFontSize': ('代码字号', '代码块与差异视图字体大小'),
  'terminalFontSize': ('终端字号', '交互式终端字体大小'),
  'textFontFamily': ('正文字体族', '留空使用系统默认字体'),
  'codeFontFamily': ('代码字体族', '留空使用等宽系统字体'),
  'terminalFontFamily': ('终端字体族', '留空使用终端默认等宽字体'),
  'busyEnter': ('回复中按回车行为', '选择排队等待回复完成或立即插话引导'),
  'transcriptView': ('轨迹详细程度', '控制思考与工具步骤的默认展示密度'),
  'collapseTiming': ('过程折叠时机', '回复完成时或下次输入时自动折叠过程'),
  'foldedReplies': ('自动折叠范围', '控制哪些历史轮次的回复过程自动收起'),
  'performanceUsage': ('性能与用量统计', '控制回复底部耗时与 Token 统计密度'),
  'linkOpening': ('链接打开方式', '在侧边栏预览或新标签页打开'),
  'developerTools': ('开发者工具', '显示高级调试信息与开发者入口'),
  'version': ('配置版本', null),
  'step': ('引导步骤', null),
  'purpose': ('使用场景', null),
  'process': ('思考展示偏好', null),
  'completion': ('完成状态', null),
  'usage': ('用量展示偏好', null),
  'welcomeNoticeVersion': ('已读欢迎版本', null),
};

/// Human-readable Chinese labels for common DSH enum/const option values.
const Map<String, String> kDshOptionLabels = {
  'auto': '自动',
  'account': '官方账号',
  'api-key': 'API Key',
  'light': '浅色',
  'dark': '深色',
  'system': '跟随系统',
  'queue': '排队发送',
  'steer': '立即插话',
  'compact': '紧凑',
  'standard': '标准',
  'normal': '常规',
  'detailed': '详细',
  'verbose': '完整',
  'expanded': '展开',
  'completion': '回复完成时',
  'next-input': '下次输入时',
  'never': '从不自动折叠',
  'all': '全部折叠',
  'previous': '仅历史轮次',
  'final': '仅保留最终答复',
  'none': '不折叠',
  'hidden': '隐藏',
  'sidebar': '侧边栏预览',
  'new-tab': '新标签打开',
  'external': '外部浏览器',
  'stdio': '本地命令 (stdio)',
  'streamable-http': '远程 HTTP (Streamable)',
  'always': '持续重试',
  'off': '关闭',
  'low': '低',
  'medium': '中',
  'high': '高',
  'max': '极高',
  'zh-CN': '简体中文',
  'en-US': 'English',
  'office': '办公写作',
  'development': '软件研发',
  'both': '综合场景',
  'text': '文本 (text)',
  'image': '图片 (image)',
};

const Set<String> _kForbiddenDictKeys = {
  '__proto__',
  'constructor',
  'prototype',
};

const Set<String> _kModeledSchemaKeys = {
  'type',
  'title',
  'description',
  'default',
  'constValue',
  'required',
  'hidden',
  'readOnly',
  'nullable',
  'allowCustom',
  'secret',
  'format',
  'role',
  'enum',
  'altConsts',
  'minimum',
  'maximum',
  'step',
  'properties',
  'items',
  'additionalProperties',
  'variants',
};

/// DSH Schemastery (`{ uid, refs }`) & JSON-Schema normalizer implementing
/// [SchemaNormalizerPort].
///
/// All `@deepseek-ai/dsh` Schemastery wire-graph resolution and DSH settings
/// field metadata enrichment live exclusively in this adapter.
class DshSchemaNormalizer implements SchemaNormalizerPort {
  const DshSchemaNormalizer();

  static const DshSchemaNormalizer instance = DshSchemaNormalizer();

  @override
  FormFieldSpec normalizeToFieldSpec(
    Map<String, dynamic> rawSchema, {
    String rootKey = '',
  }) {
    final normalizedMap = normalizeToJsonSchema(rawSchema);
    return _fieldSpecFromNormalizedMap(
      normalizedMap,
      key: rootKey,
      enrichFromCatalog: rootKey.isNotEmpty,
    );
  }

  @override
  List<FormSectionSpec> buildSections(FormFieldSpec rootSpec) =>
      rootSpec.toSections();

  @override
  Map<String, dynamic> normalizeToJsonSchema(Map<String, dynamic> raw) {
    if (!raw.containsKey('uid') || raw['refs'] is! Map) {
      return Map<String, dynamic>.from(_deepCopyDynamic(raw) as Map);
    }
    final refs = <String, Map<String, dynamic>>{};
    for (final e in (raw['refs'] as Map).entries) {
      if (e.value is Map) {
        refs[e.key.toString()] = Map<String, dynamic>.from(e.value as Map);
      }
    }
    return _resolveSchemasteryRef(raw['uid'].toString(), refs, <String>{});
  }

  @override
  String resolveFieldTitle(String key, {String? explicitTitle}) {
    if (explicitTitle != null && explicitTitle.isNotEmpty) return explicitTitle;
    return kDshFieldCatalog[key]?.$1 ?? key;
  }

  @override
  String? resolveFieldDescription(String key, {String? explicitDescription}) {
    if (explicitDescription != null && explicitDescription.isNotEmpty) {
      return explicitDescription;
    }
    return kDshFieldCatalog[key]?.$2;
  }

  @override
  String resolveOptionLabel(Object? rawOption) {
    final s = '$rawOption';
    return kDshOptionLabels[s] ?? s;
  }

  @override
  bool matchesSecretPath(List<String> path, Iterable<String> secretPaths) {
    if (path.isEmpty) return false;
    final dotted = path.join('.');
    final last = path.last;
    for (final pattern in secretPaths) {
      if (pattern == dotted || pattern == last) return true;
      if (!pattern.contains('*')) continue;
      final segs = pattern.split('.');
      if (segs.length != path.length) continue;
      var ok = true;
      for (var i = 0; i < segs.length; i++) {
        if (segs[i] != '*' && segs[i] != path[i]) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
    return false;
  }

  @override
  List<FormMutationOp> computeMutationOps(
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    Set<String> secretPaths = const {},
  }) {
    final ops = <FormMutationOp>[];

    bool deepEq(dynamic a, dynamic b) {
      if (identical(a, b)) return true;
      if (a is Map && b is Map) {
        if (a.length != b.length) return false;
        for (final e in a.entries) {
          if (!b.containsKey(e.key) || !deepEq(e.value, b[e.key])) return false;
        }
        return true;
      }
      if (a is List && b is List) {
        if (a.length != b.length) return false;
        for (var i = 0; i < a.length; i++) {
          if (!deepEq(a[i], b[i])) return false;
        }
        return true;
      }
      return a == b;
    }

    void walk(
      Map<String, dynamic> oldM,
      Map<String, dynamic> newM,
      List<String> prefix,
    ) {
      final allKeys = <String>{...oldM.keys, ...newM.keys};
      for (final k in allKeys) {
        final path = [...prefix, k];
        final hadOld = oldM.containsKey(k);
        final hasNew = newM.containsKey(k);
        final oldV = oldM[k];
        final newV = newM[k];
        final isSecretPath = matchesSecretPath(path, secretPaths);
        if (isSecretPath &&
            (!hasNew || newV == null || (newV is String && newV.isEmpty))) {
          // Leave redacted secret untouched unless explicitly replaced with a new non-empty value.
          continue;
        }
        if (!hasNew && hadOld) {
          ops.add(FormMutationOp(kind: FormMutationOpKind.unset, path: path));
        } else if (hasNew && !hadOld) {
          ops.add(
            FormMutationOp(
              kind: FormMutationOpKind.set,
              path: path,
              value: _deepCopyDynamic(newV),
            ),
          );
        } else if (oldV is Map && newV is Map) {
          walk(
            Map<String, dynamic>.from(oldV),
            Map<String, dynamic>.from(newV),
            path,
          );
        } else if (!deepEq(oldV, newV)) {
          ops.add(
            FormMutationOp(
              kind: FormMutationOpKind.set,
              path: path,
              value: _deepCopyDynamic(newV),
            ),
          );
        }
      }
    }

    walk(before, after, const []);
    return ops;
  }

  @override
  String? validateDictKey(String rawKey) {
    final k = rawKey.trim();
    if (k.isEmpty) return '请输入唯一的条目名称';
    if (_kForbiddenDictKeys.contains(k)) {
      return '名称「$k」为保留关键字，请更换其他名称';
    }
    if (k.contains('.')) {
      return '条目名称不能包含小数点 (.)';
    }
    for (final cu in k.codeUnits) {
      if (cu <= 0x1F || cu == 0x7F) {
        return '条目名称不能包含不可见控制字符';
      }
    }
    return null;
  }

  @override
  num? parseFiniteNumber(String raw, {required bool isInteger}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (isInteger) return int.tryParse(trimmed);
    final asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(trimmed);
    if (asDouble == null || !asDouble.isFinite) return null;
    return asDouble;
  }

  FormFieldSpec _fieldSpecFromNormalizedMap(
    Map<String, dynamic> raw, {
    required String key,
    required bool enrichFromCatalog,
  }) {
    final typeStr = raw['type']?.toString() ?? 'string';
    final kind = _parseKind(typeStr);
    final catalog = enrichFromCatalog ? kDshFieldCatalog[key] : null;
    final explicitTitle = raw['title']?.toString();
    final title = (explicitTitle != null && explicitTitle.isNotEmpty)
        ? explicitTitle
        : (catalog?.$1 ?? '');
    final explicitDesc = raw['description']?.toString();
    final description = (explicitDesc != null && explicitDesc.isNotEmpty)
        ? explicitDesc
        : catalog?.$2;

    final role = _parseRole(raw['role']?.toString());
    final isSecret = raw['secret'] == true || role == FormFieldRole.secret;
    final format = raw['format']?.toString();

    final rawEnum = raw['enum'];
    final enumValues = rawEnum is List
        ? List<Object?>.unmodifiable(rawEnum)
        : const <Object?>[];

    final rawAltConsts = raw['altConsts'];
    final altConsts = rawAltConsts is List
        ? List<Object?>.unmodifiable(rawAltConsts)
        : const <Object?>[];

    final optionLabels = <String, String>{};
    for (final v in enumValues) {
      final s = '$v';
      final lbl = kDshOptionLabels[s];
      if (lbl != null) optionLabels[s] = lbl;
    }
    for (final v in altConsts) {
      final s = '$v';
      final lbl = kDshOptionLabels[s];
      if (lbl != null) optionLabels[s] = lbl;
    }
    if (kind == FormFieldKind.constant && raw['constValue'] != null) {
      final s = '${raw['constValue']}';
      final lbl = kDshOptionLabels[s];
      if (lbl != null) optionLabels[s] = lbl;
    }

    final properties = <FormFieldSpec>[];
    if (raw['properties'] is Map) {
      for (final entry in (raw['properties'] as Map).entries) {
        final childKey = entry.key.toString();
        if (entry.value is! Map) continue;
        properties.add(
          _fieldSpecFromNormalizedMap(
            Map<String, dynamic>.from(entry.value as Map),
            key: childKey,
            enrichFromCatalog: true,
          ),
        );
      }
    }

    FormFieldSpec? itemSpec;
    if (kind == FormFieldKind.array) {
      final rawItems = raw['items'];
      itemSpec = rawItems is Map
          ? _fieldSpecFromNormalizedMap(
              Map<String, dynamic>.from(rawItems),
              key: '',
              enrichFromCatalog: false,
            )
          : const FormFieldSpec(kind: FormFieldKind.string);
    }

    FormFieldSpec? valueSpec;
    if (kind == FormFieldKind.dict) {
      final rawAdditional = raw['additionalProperties'];
      valueSpec = rawAdditional is Map
          ? _fieldSpecFromNormalizedMap(
              Map<String, dynamic>.from(rawAdditional),
              key: '',
              enrichFromCatalog: false,
            )
          : const FormFieldSpec(kind: FormFieldKind.any);
    }

    final variants = <FormFieldSpec>[];
    if (kind == FormFieldKind.oneOf && raw['variants'] is List) {
      for (final v in raw['variants'] as List) {
        if (v is! Map) continue;
        variants.add(
          _fieldSpecFromNormalizedMap(
            Map<String, dynamic>.from(v),
            key: '',
            enrichFromCatalog: false,
          ),
        );
      }
    }

    final extraAttributes = <String, dynamic>{
      for (final e in raw.entries)
        if (!_kModeledSchemaKeys.contains(e.key))
          e.key: _deepCopyDynamic(e.value),
    };

    return FormFieldSpec(
      key: key,
      kind: kind,
      title: title,
      description: description,
      defaultValue: raw.containsKey('default')
          ? _deepCopyDynamic(raw['default'])
          : null,
      hasDefault: raw.containsKey('default'),
      constValue: raw['constValue'],
      required: raw['required'] == true,
      hidden: raw['hidden'] == true,
      readOnly: raw['readOnly'] == true,
      nullable: raw['nullable'] == true,
      allowCustom: raw['allowCustom'] == true,
      isSecret: isSecret,
      format: format,
      role: role,
      enumValues: enumValues,
      optionLabels: optionLabels,
      altConsts: altConsts,
      minimum: raw['minimum'] is num ? raw['minimum'] as num : null,
      maximum: raw['maximum'] is num ? raw['maximum'] as num : null,
      step: raw['step'] is num ? (raw['step'] as num).toDouble() : null,
      properties: properties,
      itemSpec: itemSpec,
      valueSpec: valueSpec,
      variants: variants,
      extraAttributes: extraAttributes,
    );
  }

  static FormFieldKind _parseKind(String type) => switch (type) {
        'object' => FormFieldKind.object,
        'dict' => FormFieldKind.dict,
        'array' => FormFieldKind.array,
        'oneOf' => FormFieldKind.oneOf,
        'const' => FormFieldKind.constant,
        'boolean' => FormFieldKind.boolean,
        'integer' => FormFieldKind.integer,
        'number' => FormFieldKind.number,
        'any' => FormFieldKind.any,
        _ => FormFieldKind.string,
      };

  static FormFieldRole _parseRole(String? role) => switch (role) {
        'secret' => FormFieldRole.secret,
        'credential-ref' => FormFieldRole.credentialRef,
        'textarea' => FormFieldRole.textarea,
        _ => FormFieldRole.standard,
      };

  static String _pickLocalizedDesc(dynamic raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map) {
      final zh = raw['zh'] ?? raw['zh-CN'];
      if (zh != null && zh.toString().trim().isNotEmpty) {
        return zh.toString().trim();
      }
      final en = raw['en'] ?? raw['en-US'];
      if (en != null && en.toString().trim().isNotEmpty) {
        return en.toString().trim();
      }
      for (final v in raw.values) {
        if (v != null && v.toString().trim().isNotEmpty) {
          return v.toString().trim();
        }
      }
    }
    return raw.toString().trim();
  }

  static Map<String, dynamic> _resolveSchemasteryRef(
    String id,
    Map<String, Map<String, dynamic>> refs,
    Set<String> visited,
  ) {
    if (!visited.add(id)) return const {'type': 'any'};
    final node = refs[id];
    if (node == null) return const {'type': 'string'};

    final type = node['type']?.toString() ?? 'string';
    final meta = node['meta'] is Map
        ? Map<String, dynamic>.from(node['meta'] as Map)
        : const <String, dynamic>{};

    final out = <String, dynamic>{};
    final desc = _pickLocalizedDesc(meta['description']);
    if (desc.isNotEmpty) out['description'] = desc;
    if (meta.containsKey('default')) out['default'] = meta['default'];
    if (meta['required'] == true) out['required'] = true;
    if (meta['hidden'] == true) out['hidden'] = true;
    final role = meta['role']?.toString();
    if (role == 'secret' || role == 'credential-ref' || role == 'textarea') {
      out['secret'] = role == 'secret';
      out['role'] = role;
    }

    switch (type) {
      case 'object':
        out['type'] = 'object';
        final dict = node['dict'];
        final props = <String, dynamic>{};
        if (dict is Map) {
          for (final entry in dict.entries) {
            final key = entry.key.toString();
            final child = _resolveSchemasteryRef(
              entry.value.toString(),
              refs,
              Set<String>.from(visited),
            );
            final info = kDshFieldCatalog[key];
            if (info != null) {
              child.putIfAbsent('title', () => info.$1);
              if (info.$2 != null) {
                child.putIfAbsent('description', () => info.$2);
              }
            }
            props[key] = child;
          }
        }
        out['properties'] = props;
        break;

      case 'intersect':
        final props = <String, dynamic>{};
        final oneOfBranches = <List<Map<String, dynamic>>>[];
        final list = node['list'];
        if (list is List) {
          for (final childId in list) {
            final resolved = _resolveSchemasteryRef(
              childId.toString(),
              refs,
              Set<String>.from(visited),
            );
            if (resolved['type'] == 'oneOf' && resolved['variants'] is List) {
              final branchVariants = (resolved['variants'] as List)
                  .whereType<Map<String, dynamic>>()
                  .toList(growable: false);
              if (branchVariants.isNotEmpty) {
                oneOfBranches.add(branchVariants);
              }
            } else if (resolved['properties'] is Map) {
              props.addAll(
                Map<String, dynamic>.from(resolved['properties'] as Map),
              );
            }
          }
        }
        if (oneOfBranches.isNotEmpty) {
          final mergedVariants = <Map<String, dynamic>>[];
          for (final variant in oneOfBranches.first) {
            final merged = Map<String, dynamic>.from(variant);
            final variantProps = variant['properties'] is Map
                ? Map<String, dynamic>.from(variant['properties'] as Map)
                : <String, dynamic>{};
            merged['type'] = 'object';
            merged['properties'] = <String, dynamic>{
              ...props,
              ...variantProps,
            };
            mergedVariants.add(merged);
          }
          out['type'] = 'oneOf';
          out['variants'] = mergedVariants;
        } else {
          out['type'] = 'object';
          out['properties'] = props;
        }
        break;

      case 'union':
        final list = node['list'];
        final constValues = <dynamic>[];
        final objectVariants = <Map<String, dynamic>>[];
        bool nullable = false;
        bool hasOpenString = false;
        String? fallbackType;
        Map<String, dynamic>? singleNonNullSchema;

        void collectUnionBranch(String childId) {
          final childNode = refs[childId];
          if (childNode == null) return;
          final ct = childNode['type']?.toString();
          if (ct == 'const') {
            final v = childNode['value'];
            if (v == null) {
              nullable = true;
            } else {
              constValues.add(v);
            }
          } else if (ct == 'union' && childNode['list'] is List) {
            for (final grandId in childNode['list'] as List) {
              collectUnionBranch(grandId.toString());
            }
          } else if (ct == 'object' || ct == 'intersect') {
            objectVariants.add(
              _resolveSchemasteryRef(childId, refs, Set<String>.from(visited)),
            );
          } else if (ct == 'string') {
            hasOpenString = true;
            fallbackType ??= 'string';
            singleNonNullSchema ??= _resolveSchemasteryRef(
              childId,
              refs,
              Set<String>.from(visited),
            );
          } else if (ct == 'boolean' ||
              ct == 'number' ||
              ct == 'natural' ||
              ct == 'percent' ||
              ct == 'array' ||
              ct == 'dict' ||
              ct == 'any') {
            fallbackType ??=
                (ct == 'natural' || ct == 'percent') ? 'number' : ct;
            singleNonNullSchema ??= _resolveSchemasteryRef(
              childId,
              refs,
              Set<String>.from(visited),
            );
          }
        }

        if (list is List) {
          for (final childId in list) {
            collectUnionBranch(childId.toString());
          }
        }

        if (nullable) out['nullable'] = true;

        void mergePreservingOuter(Map<String, dynamic> child) {
          final merged = <String, dynamic>{...child, ...out};
          out
            ..clear()
            ..addAll(merged);
        }

        if (objectVariants.length >= 2) {
          out['type'] = 'oneOf';
          out['variants'] = objectVariants;
        } else if (objectVariants.length == 1 && constValues.isEmpty) {
          mergePreservingOuter(objectVariants.first);
          if (nullable) out['nullable'] = true;
        } else if (objectVariants.length == 1 && constValues.isNotEmpty) {
          mergePreservingOuter(objectVariants.first);
          out['altConsts'] = constValues;
        } else if (singleNonNullSchema != null &&
            (singleNonNullSchema!['type'] == 'dict' ||
                singleNonNullSchema!['type'] == 'array') &&
            constValues.isNotEmpty) {
          mergePreservingOuter(singleNonNullSchema!);
          out['altConsts'] = constValues;
        } else if (constValues.isNotEmpty) {
          out['type'] = constValues.every((v) => v is bool)
              ? 'boolean'
              : (constValues.every((v) => v is num) ? 'number' : 'string');
          out['enum'] = constValues;
          if (hasOpenString || meta['loose'] == true) {
            out['allowCustom'] = true;
          }
        } else if (singleNonNullSchema != null) {
          mergePreservingOuter(singleNonNullSchema!);
          if (nullable) out['nullable'] = true;
        } else {
          out['type'] = fallbackType ?? 'string';
        }
        break;

      case 'const':
        final val = node['value'];
        out['type'] = 'const';
        out['constValue'] = val;
        out['readOnly'] = true;
        out.putIfAbsent('default', () => val);
        break;

      case 'boolean':
        out['type'] = 'boolean';
        break;

      case 'number':
      case 'natural':
      case 'percent':
        final step = (meta['step'] as num?)?.toDouble() ??
            (type == 'natural' ? 1.0 : null);
        out['type'] = (step != null && step == 1.0) ? 'integer' : 'number';
        if (meta['min'] is num) out['minimum'] = meta['min'];
        if (meta['max'] is num) out['maximum'] = meta['max'];
        if (step != null) out['step'] = step;
        break;

      case 'array':
        out['type'] = 'array';
        if (node['inner'] != null) {
          out['items'] = _resolveSchemasteryRef(
            node['inner'].toString(),
            refs,
            Set<String>.from(visited),
          );
        } else {
          out['items'] = const {'type': 'string'};
        }
        break;

      case 'dict':
        out['type'] = 'dict';
        if (node['inner'] != null) {
          out['additionalProperties'] = _resolveSchemasteryRef(
            node['inner'].toString(),
            refs,
            Set<String>.from(visited),
          );
        } else {
          out['additionalProperties'] = const {'type': 'any'};
        }
        break;

      case 'any':
        out['type'] = 'any';
        break;

      default:
        out['type'] = 'string';
    }
    return out;
  }

  static dynamic _deepCopyDynamic(dynamic src) {
    if (src is Map) {
      return <String, dynamic>{
        for (final e in src.entries) e.key.toString(): _deepCopyDynamic(e.value),
      };
    }
    if (src is List) {
      return [for (final item in src) _deepCopyDynamic(item)];
    }
    return src;
  }
}

// ---------------------------------------------------------------------------
// Compatibility Top-Level Helpers (delegating directly to DshSchemaNormalizer)
// ---------------------------------------------------------------------------

/// Convert real `@deepseek-ai/dsh` Schemastery `{ uid, refs }` wire graph into a complete
/// recursive JSON-Schema-like tree preserving objects, dicts, arrays, unions, intersections,
/// discriminated object unions (`oneOf`), consts, secrets, bounds, and localized descriptions.
Map<String, dynamic> normalizeSchemasteryToJsonSchema(
  Map<String, dynamic> raw,
) =>
    DshSchemaNormalizer.instance.normalizeToJsonSchema(raw);

/// Generate sensible schema-compliant defaults for newly added object/dict/array items.
dynamic buildDefaultValueForSchema(Map<String, dynamic> schema) =>
    DshSchemaNormalizer.instance
        .normalizeToFieldSpec(schema)
        .buildDefaultValue();

/// Validates a dictionary entry key for Schemastery configs so prototype
/// pollution keys, dot-path separators, and control characters cannot corrupt
/// DSH `settings/mutate` paths.
String? validateSchemasteryDictKey(String rawKey) =>
    DshSchemaNormalizer.instance.validateDictKey(rawKey);

/// Parses an integer or finite floating-point number (rejecting `NaN`,
/// `Infinity`, and `-Infinity` which break JSON encoding).
num? parseFiniteSchemaNumber(String raw, {required bool isInteger}) =>
    DshSchemaNormalizer.instance.parseFiniteNumber(raw, isInteger: isInteger);

/// Matches a concrete path (e.g. `['providers', 'myRelay', 'apiKey']`) against
/// DSH `secrets` path specs including `*` wildcard segments (`providers.*.apiKey`).
bool matchesSchemasterySecretPath(
  List<String> path,
  Iterable<String> secretPaths,
) =>
    DshSchemaNormalizer.instance.matchesSecretPath(path, secretPaths);

/// Compute minimal DSH `settings/mutate` patch ops (`set` / `unset`) between [before] and [after]
/// so untouched redacted `role('secret')` paths are NEVER overwritten or wiped on save.
List<Map<String, dynamic>> computeSchemasteryMutationOps(
  Map<String, dynamic> before,
  Map<String, dynamic> after, {
  Set<String> secretPaths = const {},
}) =>
    [
      for (final op in DshSchemaNormalizer.instance.computeMutationOps(
        before,
        after,
        secretPaths: secretPaths,
      ))
        op.toWireMap(),
    ];
