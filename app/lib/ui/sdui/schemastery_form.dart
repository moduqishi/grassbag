import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../kernel/agent_kernel_port.dart';
import '../../kernel/kernel_models.dart';
import '../../state/app_state.dart' show kDefaultAgentKernel;
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/surface_host.dart';
import '../../ui_adapter/surface_tree.dart';
import '../common/grassbag_sheets.dart';
import 'sdui_security.dart';

export '../../kernel/agent_kernel_port.dart'
    show AgentKernelPort, SchemaNormalizerPort, SchemaNormalizerPortHelpers;
export '../../kernel/kernel_models.dart'
    show
        FormFieldKind,
        FormFieldRole,
        FormFieldSpec,
        FormSectionSpec,
        SchemaDynamicOption;

part 'schema_surface.dart';

/// Normalizes a raw schema payload into a recursive JSON-Schema-like tree via
/// the active [AgentKernelPort]'s [SchemaNormalizerPort].
Map<String, dynamic> normalizeSchemasteryToJsonSchema(
  Map<String, dynamic> raw, {
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel).schemaNormalizer.normalizeToJsonSchema(raw);

/// Generates sensible schema-compliant defaults for newly added object/dict/array items.
dynamic buildDefaultValueForSchema(
  Map<String, dynamic> schema, {
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel)
        .schemaNormalizer
        .buildDefaultValueForSchema(schema);

/// Validates a dictionary entry key before inserting into a settings map.
String? validateSchemasteryDictKey(
  String rawKey, {
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel).schemaNormalizer.validateDictKey(rawKey);

/// Parses an integer or finite floating-point number (rejecting NaN/Infinity).
num? parseFiniteSchemaNumber(
  String raw, {
  required bool isInteger,
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel)
        .schemaNormalizer
        .parseFiniteNumber(raw, isInteger: isInteger);

/// Matches a concrete field [path] against kernel secret path patterns (including `*`).
bool matchesSchemasterySecretPath(
  List<String> path,
  Iterable<String> secretPaths, {
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel)
        .schemaNormalizer
        .matchesSecretPath(path, secretPaths);

/// Computes minimal `set`/`unset` wire patch ops between [before] and [after]
/// while preserving untouched redacted [secretPaths].
List<Map<String, dynamic>> computeSchemasteryMutationOps(
  Map<String, dynamic> before,
  Map<String, dynamic> after, {
  Set<String> secretPaths = const {},
  AgentKernelPort? kernel,
}) =>
    (kernel ?? kDefaultAgentKernel).schemaNormalizer.computeWireMutationOps(
          before,
          after,
          secretPaths: secretPaths,
        );

dynamic _deepCopyDynamic(dynamic src) =>
    sduiSafeDeepCopy(src, maxDepth: kSduiMaxDepth, maxNodes: 2000);

/// Complete Recursive Kernel-Agnostic Schema Form Renderer driven by [FormFieldSpec] IR.
///
/// Accepts either a pre-normalized [fieldSpec] IR or a raw [schema] payload
/// normalized through [schemaNormalizer] / [kernel]. Supports `object`,
/// `dict<object>`, `dict<boolean>`, `dict<string>`, `dict<number>`,
/// `array<object>`, `array<string>`, `oneOf` discriminated unions, `enum`,
/// `boolean`, `number`, `string`, `secret`, `credential-ref`, `const`, plus a
/// live JSON toggle and inline save error reporting.
class SchemasteryForm extends StatefulWidget {
  const SchemasteryForm({
    super.key,
    this.schema = const {},
    this.fieldSpec,
    required this.initialValues,
    required this.tier,
    required this.onSubmit,
    this.kernel,
    this.schemaNormalizer,
    this.namespaceId = '',
    this.secretPaths = const [],
    this.submitLabel = '保存配置',
    this.readOnly = false,
    this.readOnlyMessage,
    this.dynamicOptions = const {},
    this.availableModels = const [],
    this.showJsonToggle = true,
    this.ownsViewport = false,
    this.viewportTitle = '',
    this.viewportSubtitle = '',
    this.viewportPadding = EdgeInsets.zero,
    this.insideGlass = true,
    this.onDirtyChanged,
    this.nestingDepth = 0,
  });

  /// Raw schema payload normalized through [schemaNormalizer] when [fieldSpec] is null.
  final Map<String, dynamic> schema;

  /// Optional pre-normalized kernel-agnostic [FormFieldSpec] IR.
  final FormFieldSpec? fieldSpec;

  final Map<String, dynamic> initialValues;
  final GrassBagGlassTier tier;

  /// Return `null` when saved successfully, or a human-readable error message when rejected.
  final Future<String?> Function(Map<String, dynamic> values) onSubmit;

  /// Optional kernel adapter; defaults to the active Phase 1 adapter when omitted.
  final AgentKernelPort? kernel;

  /// Optional schema normalizer override; defaults to [kernel]'s normalizer.
  final SchemaNormalizerPort? schemaNormalizer;

  final String namespaceId;
  final List<String> secretPaths;
  final String submitLabel;
  final bool readOnly;
  final String? readOnlyMessage;

  /// Keyed by `'ns.field'` or `'field'` (e.g. `'web.searchProvider'`).
  final Map<String, List<SchemaDynamicOption>> dynamicOptions;

  /// Optional list of `(providerId, modelId, displayLabel)` for quick-picking `allowedModels`.
  final List<(String, String, String)> availableModels;

  final bool showJsonToggle;

  /// Only for a full, bounded sheet or page, never inline/list/scroll children.
  final bool ownsViewport;
  final String viewportTitle;
  final String viewportSubtitle;
  final EdgeInsets viewportPadding;
  final bool insideGlass;
  final ValueChanged<bool>? onDirtyChanged;
  final int nestingDepth;

  @override
  State<SchemasteryForm> createState() => _SchemasteryFormState();
}

class _SchemasteryFormState extends State<SchemasteryForm> {
  late Map<String, dynamic> _values;
  late FormFieldSpec _rootSpec;
  late Map<String, dynamic> _projectedSchemaMap;
  bool _dirty = false;
  int _editSeq = 0;
  int _saveGeneration = 0;
  bool _saving = false;
  bool _jsonMode = false;
  bool _userToggledJsonMode = false;
  bool _copiedError = false;
  String? _saveError;
  String? _jsonParseError;
  final Map<String, String> _fieldErrors = <String, String>{};
  final Map<String, String> _pendingFieldErrors = <String, String>{};
  Timer? _jsonValidateTimer;
  Timer? _copiedErrorTimer;
  Timer? _pendingSheetTimer;
  final Map<String, Timer> _numValidateTimers = <String, Timer>{};
  final TextEditingController _jsonCtrl = TextEditingController();
  final FocusNode _jsonFocusNode = FocusNode();

  AgentKernelPort get _kernel => widget.kernel ?? kDefaultAgentKernel;
  SchemaNormalizerPort get _normalizer =>
      widget.schemaNormalizer ?? _kernel.schemaNormalizer;

  void _syncRootSpec() {
    try {
      _rootSpec =
          widget.fieldSpec ?? _normalizer.normalizeToFieldSpec(widget.schema);
      _projectedSchemaMap = _rootSpec.toNormalizedSchemaMap();
    } catch (_) {
      _rootSpec = const FormFieldSpec(kind: FormFieldKind.any);
      _projectedSchemaMap = const <String, dynamic>{};
    }
  }

  void _cancelAllNumValidateTimers() {
    for (final t in _numValidateTimers.values) {
      t.cancel();
    }
    _numValidateTimers.clear();
  }

  bool _hasStructuredProperties() => _rootSpec.hasStructuredProperties;

  @override
  void initState() {
    super.initState();
    _syncRootSpec();
    _values = _deepCopyMap(widget.initialValues);
    if (!_hasStructuredProperties()) {
      _jsonMode = true;
      _syncJsonText(force: true);
    }
  }

  @override
  void didUpdateWidget(covariant SchemasteryForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    final schemaChanged = oldWidget.schema != widget.schema ||
        oldWidget.fieldSpec != widget.fieldSpec ||
        oldWidget.kernel != widget.kernel ||
        oldWidget.schemaNormalizer != widget.schemaNormalizer ||
        oldWidget.namespaceId != widget.namespaceId;
    if (schemaChanged) {
      _saveGeneration++;
      _saving = false;
      _saveError = null;
      _copiedError = false;
      _copiedErrorTimer?.cancel();
      _cancelAllNumValidateTimers();
      _jsonValidateTimer?.cancel();
      _pendingFieldErrors.clear();
      _fieldErrors.clear();
      _syncRootSpec();
      final hasStruct = _hasStructuredProperties();
      if (hasStruct && _jsonMode && !_userToggledJsonMode) {
        _jsonMode = false;
        _jsonParseError = null;
      } else if (!hasStruct && !_jsonMode) {
        _jsonMode = true;
        _syncJsonText(force: true);
      }
    }
    if (oldWidget.initialValues != widget.initialValues && !_dirty) {
      _values = _deepCopyMap(widget.initialValues);
      _cancelAllNumValidateTimers();
      _jsonValidateTimer?.cancel();
      _pendingFieldErrors.clear();
      _fieldErrors.clear();
      if (_jsonMode && !_jsonFocusNode.hasFocus) _syncJsonText();
    }
  }

  @override
  void dispose() {
    _saveGeneration++;
    _jsonValidateTimer?.cancel();
    _copiedErrorTimer?.cancel();
    _pendingSheetTimer?.cancel();
    _cancelAllNumValidateTimers();
    _jsonFocusNode.dispose();
    _jsonCtrl.dispose();
    super.dispose();
  }

  dynamic _readRawPath(List<String> path) {
    dynamic cur = _values;
    for (final seg in path) {
      if (cur is Map && cur.containsKey(seg)) {
        cur = cur[seg];
      } else {
        return null;
      }
    }
    return cur;
  }

  void _syncJsonText({bool force = false}) {
    _jsonValidateTimer?.cancel();
    String nextText;
    try {
      final safe = sduiToJsonEncodable(
        _values,
        maxDepth: kSduiMaxDepth,
        maxNodes: 2000,
      );
      nextText = const JsonEncoder.withIndent('  ').convert(safe);
    } catch (_) {
      nextText = '{}';
    }
    if (force || (!_jsonFocusNode.hasFocus && _jsonCtrl.text != nextText)) {
      _jsonCtrl.text = nextText;
    }
    _jsonParseError = null;
  }

  Map<String, dynamic> _deepCopyMap(Map<String, dynamic> src) {
    return sduiToStringKeyMap(_deepCopyDynamic(src));
  }

  dynamic _readPath(List<String> path, dynamic fallback) {
    dynamic cur = _values;
    for (final seg in path) {
      if (cur is Map && cur.containsKey(seg)) {
        cur = cur[seg];
      } else {
        return fallback;
      }
    }
    return cur ?? fallback;
  }

  void _setDirty(bool next) {
    if (_dirty == next) return;
    _dirty = next;
    widget.onDirtyChanged?.call(next);
  }

  void _writePath(
    List<String> path,
    dynamic value, {
    bool removeIfNull = false,
    bool rebuild = true,
  }) {
    if (widget.readOnly || !mounted || path.isEmpty) return;
    void applyMutation() {
      _setDirty(true);
      _editSeq++;
      _saveError = null;
      Map<String, dynamic> cur = _values;
      for (var i = 0; i < path.length - 1; i++) {
        final seg = path[i];
        if (cur[seg] is! Map<String, dynamic>) {
          cur[seg] = cur[seg] is Map
              ? sduiToStringKeyMap(cur[seg])
              : <String, dynamic>{};
        }
        cur = cur[seg] as Map<String, dynamic>;
      }
      if (removeIfNull && value == null) {
        cur.remove(path.last);
      } else {
        cur[path.last] = value;
      }
    }

    // Avoid full-form rebuilds on every text keystroke once the form is already dirty & error-free.
    if (!rebuild && _dirty && _saveError == null) {
      applyMutation();
    } else {
      setState(applyMutation);
    }
  }

  List<SchemaDynamicOption>? _lookupDynamicOptions(List<String> path) {
    final fullKey = widget.namespaceId.isNotEmpty
        ? '${widget.namespaceId}.${path.join('.')}'
        : path.join('.');
    return widget.dynamicOptions[fullKey] ?? widget.dynamicOptions[path.join('.')];
  }

  void _clearBranchErrors(List<String> path) {
    final prefix = path.join('.');
    if (prefix.isEmpty) {
      _fieldErrors.clear();
      _pendingFieldErrors.clear();
      return;
    }
    _fieldErrors.removeWhere((k, _) => k == prefix || k.startsWith('$prefix.'));
    _pendingFieldErrors.removeWhere((k, _) => k == prefix || k.startsWith('$prefix.'));
  }

  Future<void> _handleSave() async {
    if (_saving || widget.readOnly) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _jsonValidateTimer?.cancel();
    final isRawJson = _jsonMode || !_hasStructuredProperties();
    if (isRawJson) {
      try {
        final parsed = jsonDecode(_jsonCtrl.text);
        if (parsed is! Map) {
          setState(() => _jsonParseError = '根节点必须为 JSON 对象 ({ ... })');
          return;
        }
        _values = _deepCopyMap(sduiToStringKeyMap(parsed));
        _jsonParseError = null;
      } catch (e) {
        setState(() => _jsonParseError = 'JSON 语法错误：$e');
        return;
      }
    } else if (_fieldErrors.isNotEmpty || _pendingFieldErrors.isNotEmpty) {
      _cancelAllNumValidateTimers();
      _fieldErrors.addAll(_pendingFieldErrors);
      setState(() => _saveError = _fieldErrors.values.first);
      return;
    }
    HapticFeedback.lightImpact();
    final seqAtSave = _editSeq;
    final genAtSave = _saveGeneration;
    setState(() {
      _saving = true;
      _saveError = null;
      _copiedError = false;
      _copiedErrorTimer?.cancel();
    });
    String? err;
    try {
      err = await widget.onSubmit(_deepCopyMap(_values));
    } catch (e) {
      err = e.toString();
    } finally {
      if (mounted && genAtSave == _saveGeneration) {
        setState(() {
          _saving = false;
          if (err == null) {
            if (_editSeq == seqAtSave) {
              _setDirty(false);
              _fieldErrors.clear();
              _pendingFieldErrors.clear();
              // Keep the freshly submitted `_values` (do NOT overwrite with stale `widget.initialValues`
              // before the parent finishes rebuilding with the persisted config!).
              if (_jsonMode) _syncJsonText();
            }
            _saveError = null;
          } else {
            _saveError = err;
          }
        });
      }
    }
  }

  void _selectEditorMode(int idx) {
    if (idx == 1 && !_jsonMode) {
      _cancelAllNumValidateTimers();
      _jsonValidateTimer?.cancel();
      _pendingFieldErrors.clear();
      _fieldErrors.clear();
      _syncJsonText(force: true);
      setState(() {
        _userToggledJsonMode = true;
        _jsonMode = true;
      });
    } else if (idx == 0 && _jsonMode) {
      try {
        final parsed = jsonDecode(_jsonCtrl.text);
        if (parsed is Map) {
          _cancelAllNumValidateTimers();
          _jsonValidateTimer?.cancel();
          _pendingFieldErrors.clear();
          setState(() {
            _values = _deepCopyMap(sduiToStringKeyMap(parsed));
            _fieldErrors.clear();
            _jsonParseError = null;
            _userToggledJsonMode = true;
            _jsonMode = false;
          });
        } else {
          setState(() => _jsonParseError = '根节点必须为 JSON 对象');
        }
      } catch (e) {
        setState(() => _jsonParseError = 'JSON 格式无效，无法切回可视化：$e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.ownsViewport) return _compatibility(context);
    Widget fallback(BuildContext ctx) => SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: widget.viewportPadding,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (widget.viewportTitle.isNotEmpty)
              Text(widget.viewportTitle, style: Theme.of(ctx).textTheme.titleLarge),
            if (widget.viewportSubtitle.isNotEmpty) Text(widget.viewportSubtitle),
            _compatibility(ctx),
          ]),
        );
    if (GbPageScope.of(context) == null ||
        _jsonMode ||
        _saveError != null ||
        _fieldErrors.isNotEmpty ||
        _pendingFieldErrors.isNotEmpty) {
      return fallback(context);
    }
    final tree = _schemaSurface(
      widget,
      _projectedSchemaMap,
      kernel: _kernel,
      normalizer: _normalizer,
      read: _readPath,
      options: _lookupDynamicOptions,
      dirty: _dirty,
      saving: _saving,
      write: (path, value) => _writePath(path, value, removeIfNull: true),
      editJson: () => _selectEditorMode(1),
      save: _handleSave,
    );
    return tree == null
        ? fallback(context)
        : GbSurfaceHost(
            owner: this,
            tree: tree,
            padding: widget.viewportPadding,
            fallback: fallback,
          );
  }

  Widget _compatibility(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasProps = _rootSpec.properties.isNotEmpty;
    final isRootOneOf =
        !hasProps && _rootSpec.kind == FormFieldKind.oneOf && _rootSpec.variants.isNotEmpty;
    final hasStructured = hasProps || isRootOneOf;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.readOnly)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.warn,
              icon: CupertinoIcons.lock_fill,
              message: widget.readOnlyMessage ?? '当前部署将此配置设为只读，仅支持查看。',
              borderRadius: 14,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            ),
          ),

        if (widget.showJsonToggle && hasStructured) ...[
          Row(
            children: [
              Expanded(
                child: GrassBagSegmentedControl(
                  labels: const ['可视化配置', 'JSON 源码'],
                  selectedIndex: _jsonMode ? 1 : 0,
                  tier: widget.tier,
                  height: 34,
                  onSelected: _selectEditorMode,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],

        GrassBagDirectionalTabSwitcher(
          direction: (_jsonMode || !hasStructured) ? 1 : -1,
          duration: const Duration(milliseconds: 175),
          child: KeyedSubtree(
            key: ValueKey('schema-editor-mode-${_jsonMode || !hasStructured}'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_jsonMode || !hasStructured)
                  _buildRawJsonEditor(context)
                else if (isRootOneOf)
                  ..._buildRootOneOfFields(context, _rootSpec.variants)
                else
                  ..._buildStructuredSections(context, _rootSpec),
              ],
            ),
          ),
        ),

        if (_saveError != null) ...[
          const SizedBox(height: 12),
          GrassBagFresnelGlassSurface(
            borderRadius: 14,
            innerWell: true,
            tintColor: t.errSoft,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(CupertinoIcons.exclamationmark_triangle_fill, size: 14, color: t.err),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _kernel.formatSaveErrorTitle(),
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.err),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagSpringTap(
                      enablePointerGlow: false,
                      haptic: true,
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: _saveError!));
                        setState(() => _copiedError = true);
                        _copiedErrorTimer?.cancel();
                        _copiedErrorTimer = Timer(const Duration(milliseconds: 1400), () {
                          if (mounted) setState(() => _copiedError = false);
                        });
                      },
                      child: GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        interactive: true,
                        tintColor: (_copiedError ? t.ok : t.err)
                            .withValues(alpha: t.isDark ? 0.22 : 0.14),
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                        child: Text(
                          _copiedError ? '已复制' : '复制报错',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: _copiedError ? t.ok : t.err,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                SelectableText(
                  _saveError!,
                  contextMenuBuilder: buildGrassBagEditableContextMenu,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    height: 1.4,
                    color: t.isDark ? t.err : t.text,
                  ),
                ),
              ],
            ),
          ),
        ],

        if (!widget.readOnly) ...[
          const SizedBox(height: 14),
          GrassBagPrimaryGlassButton(
            label: _kernel.formatSavingLabel(
              saving: _saving,
              dirty: _dirty,
              submitLabel: widget.submitLabel,
            ),
            icon: _saving ? CupertinoIcons.hourglass : CupertinoIcons.checkmark_alt,
            height: 44,
            tier: widget.tier,
            // Always render as lightweight frosted glass (never live premium shader inside scrollable forms).
            insideGlass: true,
            enabled: !_saving,
            onTap: _saving ? null : _handleSave,
          ),
        ],
      ],
    );
  }

  Widget _buildRawJsonEditor(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _jsonCtrl,
          focusNode: _jsonFocusNode,
          readOnly: widget.readOnly,
          insideGlass: true,
          monospace: true,
          fontSize: 12,
          minLines: 6,
          maxLines: 14,
          borderRadius: 16,
          padding: const EdgeInsets.all(12),
          hasError: _jsonParseError != null,
          onChanged: (v) {
            _editSeq++;
            if (!_dirty) {
              setState(() => _setDirty(true));
            }
            _jsonValidateTimer?.cancel();
            _jsonValidateTimer = Timer(const Duration(milliseconds: 220), () {
              if (!mounted) return;
              String? nextErr;
              try {
                final decoded = jsonDecode(v);
                if (decoded is! Map) {
                  nextErr = '需要 JSON 对象 ({ ... })';
                }
              } catch (e) {
                nextErr = 'JSON 语法错误：$e';
              }
              if (nextErr != _jsonParseError) {
                setState(() => _jsonParseError = nextErr);
              }
            });
          },
        ),
        if (_jsonParseError != null)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 4),
            child: Text(_jsonParseError!, style: TextStyle(fontSize: 11.5, color: t.err)),
          ),
      ],
    );
  }

  String _labelForOption(dynamic rawOpt, {FormFieldSpec? spec}) {
    final s = rawOpt.toString();
    final specLabel = spec?.optionLabels[s];
    if (specLabel != null && specLabel.isNotEmpty) return specLabel;
    return _normalizer.resolveOptionLabel(rawOpt);
  }

  (String?, List<String>) _resolveVariantLabels(List<FormFieldSpec> variants) {
    String? discKey;
    final labels = <String>[];
    for (var i = 0; i < variants.length; i++) {
      String? foundVal;
      FormFieldSpec? constProp;
      for (final prop in variants[i].properties) {
        if (prop.kind == FormFieldKind.constant) {
          discKey ??= prop.key;
          if (prop.key == discKey) {
            foundVal = prop.constValue?.toString();
            constProp = prop;
            break;
          }
        }
      }
      labels.add(
        foundVal != null
            ? _labelForOption(foundVal, spec: constProp)
            : '模式 ${i + 1}',
      );
    }
    return (discKey, labels);
  }

  int _resolveActiveVariantIndex(
    List<FormFieldSpec> variants,
    String? discKey,
    Map<String, dynamic> currentMap,
  ) {
    if (discKey == null || !currentMap.containsKey(discKey)) return 0;
    final curDisc = currentMap[discKey]?.toString();
    for (var i = 0; i < variants.length; i++) {
      final prop = variants[i].propertyByKey(discKey);
      if (prop != null && prop.constValue?.toString() == curDisc) {
        return i;
      }
    }
    return 0;
  }

  List<Widget> _buildRootOneOfFields(
    BuildContext context,
    List<FormFieldSpec> variants,
  ) {
    if (variants.isEmpty) return const [];
    final t = GrassBagTokens.of(context);
    final (discKey, variantLabels) = _resolveVariantLabels(variants);
    final activeIdx =
        _resolveActiveVariantIndex(variants, discKey, _values).clamp(0, variants.length - 1);
    final activeVariant = variants[activeIdx];
    final discTitle = discKey != null
        ? _normalizer.resolveFieldTitle(discKey)
        : '配置模式';

    return [
      Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: _buildFormSection(
          header: discTitle,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '切换类型后自动适配对应字段',
                    style: TextStyle(fontSize: 12, color: t.text3),
                  ),
                  const SizedBox(height: 9),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < variants.length; i++)
                        _EnumChip(
                          label: variantLabels[i],
                          selected: i == activeIdx,
                          enabled: !widget.readOnly,
                          onTap: () {
                            if (widget.readOnly || i == activeIdx) return;
                            final target = variants[i];
                            final fresh = target.buildDefaultValue();
                            final nextMap = fresh is Map<String, dynamic>
                                ? Map<String, dynamic>.from(fresh)
                                : <String, dynamic>{};
                            for (final prop in target.properties) {
                              if (prop.kind == FormFieldKind.constant) {
                                nextMap[prop.key] = prop.constValue;
                              } else if (_values.containsKey(prop.key)) {
                                nextMap[prop.key] = _deepCopyDynamic(_values[prop.key]);
                              }
                            }
                            _cancelAllNumValidateTimers();
                            _pendingFieldErrors.clear();
                            setState(() {
                              _values = nextMap;
                              _fieldErrors.clear();
                              _setDirty(true);
                              _editSeq++;
                              _saveError = null;
                            });
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      if (activeVariant.properties.isNotEmpty)
        ..._buildStructuredSections(context, activeVariant),
    ];
  }

  List<Widget> _buildStructuredSections(
    BuildContext context,
    FormFieldSpec objectSpec,
  ) {
    final t = GrassBagTokens.of(context);
    final sections = _normalizer.buildSections(objectSpec);
    final budget = SduiRenderBudget(maxNodes: kSduiMaxNodes);
    final out = <Widget>[];
    var truncated = false;
    for (final section in sections) {
      if (budget.isExhausted) {
        truncated = true;
        break;
      }
      final children = <Widget>[];
      for (final field in section.fields) {
        if (!budget.tryConsume()) {
          truncated = true;
          break;
        }
        children.add(
          _buildField(context, [...section.pathPrefix, field.key], field),
        );
      }
      if (children.isEmpty) continue;
      out.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: _buildFormSection(
            header: section.title,
            children: children,
          ),
        ),
      );
    }
    if (truncated) {
      out.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 14, left: 4),
          child: Text(
            '（表单字段数量超过上限，其余字段已省略，可切换至 JSON 源码查看）',
            style: TextStyle(fontSize: 12, color: t.text3),
          ),
        ),
      );
    }
    return out;
  }

  Widget _buildFormSection({String? header, required List<Widget> children}) {
    if (widget.insideGlass) {
      return GrassBagSheetSection(header: header, children: children);
    }
    return GrassBagGroupedSection(header: header, children: children);
  }

  Widget _buildField(
    BuildContext context,
    List<String> path,
    FormFieldSpec spec,
  ) {
    if (path.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final key = path.last;
    final title = spec.title.isNotEmpty
        ? spec.title
        : _normalizer.resolveFieldTitle(key);
    final desc = spec.description ?? _normalizer.resolveFieldDescription(key);
    final defVal = spec.hasDefault ? spec.defaultValue : null;
    final current = _readPath(path, defVal);
    final dynOpts = _lookupDynamicOptions(path);

    // 1. Read-only const
    if (spec.kind == FormFieldKind.constant || spec.readOnly) {
      return GrassBagListTile(
        title: Text(title),
        subtitle: desc != null ? Text(desc) : null,
        trailing: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 3.5),
            child: Text(
              '${current ?? spec.constValue ?? ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text2),
            ),
          ),
        ),
      );
    }

    // 2. Boolean toggle
    if (spec.kind == FormFieldKind.boolean) {
      final boolVal = current == true;
      return GrassBagListTile(
        title: Text(title),
        subtitle: desc != null ? Text(desc) : null,
        trailing: GrassBagGlassSwitch(
          value: boolVal,
          tier: widget.tier,
          onChanged: widget.readOnly ? null : (v) => _writePath(path, v),
        ),
      );
    }

    // 3. Dynamic options injected from live kernel APIs
    if (dynOpts != null && dynOpts.isNotEmpty) {
      final curStr = current?.toString() ?? '';
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text)),
            if (desc != null) ...[
              const SizedBox(height: 2),
              Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
            ],
            const SizedBox(height: 10),
            for (final opt in dynOpts)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: GrassBagSpringTap(
                  enabled: !widget.readOnly,
                  borderRadius: 14,
                  onTap: () {
                    if (!widget.readOnly) _writePath(path, opt.value);
                  },
                  pressedScale: 0.98,
                  haptic: true,
                  child: CustomPaint(
                    foregroundPainter: widget.tier == GrassBagGlassTier.solid
                        ? null
                        : GrassBagFresnelRimPainter(
                            isDark: t.isDark,
                            borderRadius: 14,
                            accent: curStr == opt.value ? t.primary : null,
                            tinted: curStr == opt.value,
                            innerWell: curStr != opt.value,
                            frosted: widget.tier == GrassBagGlassTier.frosted,
                            paintTopSheen: curStr == opt.value,
                            strokeWidth: curStr == opt.value ? 1.0 : 0.75,
                          ),
                    child: AnimatedContainer(
                      duration: GrassBagMotion.duration(
                        context,
                        const Duration(milliseconds: 160),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: ShapeDecoration(
                        color: widget.tier == GrassBagGlassTier.solid
                            ? (curStr == opt.value ? t.primarySoft : t.fill1)
                            : null,
                        gradient: widget.tier == GrassBagGlassTier.solid
                            ? null
                            : LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: curStr == opt.value
                                    ? [
                                        t.primary.withValues(alpha: t.isDark ? 0.24 : 0.14),
                                        t.primary.withValues(alpha: t.isDark ? 0.10 : 0.05),
                                      ]
                                    : (t.isDark
                                        ? [
                                            Colors.white.withValues(alpha: 0.085),
                                            Colors.white.withValues(alpha: 0.03),
                                          ]
                                        : [
                                            Colors.white.withValues(alpha: 0.68),
                                            Colors.white.withValues(alpha: 0.42),
                                          ]),
                              ),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: widget.tier == GrassBagGlassTier.solid
                              ? BorderSide(
                                  color: curStr == opt.value ? t.primary : t.sep,
                                  width: curStr == opt.value ? 1.1 : 0.5,
                                )
                              : BorderSide.none,
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  opt.label,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: curStr == opt.value ? t.primary : t.text,
                                  ),
                                ),
                                if (opt.description.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    opt.description,
                                    style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (curStr == opt.value)
                            Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: t.primary),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    // 4. Discriminated Union of Objects (`oneOf`, e.g. retry: normal | always)
    if (spec.kind == FormFieldKind.oneOf && spec.variants.isNotEmpty) {
      return _buildOneOfField(context, path, title, desc, spec, current);
    }

    // 5. Enum (union of consts, nullable or open-string aware)
    if (spec.enumValues.isNotEmpty) {
      final isNullable = spec.nullable;
      final allowCustom = spec.allowCustom;
      final isNumericEnum = spec.isNumeric;
      final isIntegerEnum = spec.kind == FormFieldKind.integer;
      final options = spec.enumValues.map((e) => e.toString()).toList(growable: false);
      // For nullable enums, respect explicit absence/null without snapping back to `default`.
      final effectiveEnumVal = isNullable ? _readRawPath(path) : current;
      final curStr = effectiveEnumVal?.toString();
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text)),
            if (desc != null) ...[
              const SizedBox(height: 2),
              Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (isNullable)
                  _EnumChip(
                    label: '未设置',
                    selected: curStr == null || curStr.isEmpty,
                    enabled: !widget.readOnly,
                    onTap: () {
                      if (widget.readOnly) return;
                      FocusManager.instance.primaryFocus?.unfocus();
                      final customKey = '${path.join('.')}_custom_enum';
                      _pendingFieldErrors.remove(customKey);
                      _fieldErrors.remove(customKey);
                      _writePath(path, null, removeIfNull: true);
                    },
                  ),
                for (var i = 0; i < spec.enumValues.length; i++)
                  _EnumChip(
                    label: _labelForOption(options[i], spec: spec),
                    selected: curStr == options[i],
                    enabled: !widget.readOnly,
                    onTap: () {
                      if (widget.readOnly) return;
                      FocusManager.instance.primaryFocus?.unfocus();
                      final customKey = '${path.join('.')}_custom_enum';
                      _pendingFieldErrors.remove(customKey);
                      _fieldErrors.remove(customKey);
                      _writePath(path, spec.enumValues[i]);
                    },
                  ),
              ],
            ),
            if (allowCustom) ...[
              const SizedBox(height: 8),
              () {
                final customErrKey = '${path.join('.')}_custom_enum';
                final customErr = _fieldErrors[customErrKey];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _InlineTextInput(
                      key: ValueKey(customErrKey),
                      fieldKey: customErrKey,
                      initialValue: (curStr != null && !options.contains(curStr)) ? curStr : '',
                      placeholder: '或输入自定义值…',
                      numeric: isNumericEnum,
                      readOnly: widget.readOnly,
                      hasError: customErr != null,
                      onChanged: (v) {
                        final trimmed = v.trim();
                        if (trimmed.isEmpty) {
                          _pendingFieldErrors.remove(customErrKey);
                          final hadErr = _fieldErrors.remove(customErrKey) != null;
                          _writePath(path, null, removeIfNull: true, rebuild: hadErr);
                          return;
                        }
                        if (isNumericEnum) {
                          final parsed = _normalizer.parseFiniteNumber(
                            trimmed,
                            isInteger: isIntegerEnum,
                          );
                          if (parsed != null) {
                            _pendingFieldErrors.remove(customErrKey);
                            final hadErr = _fieldErrors.remove(customErrKey) != null;
                            _writePath(path, parsed, rebuild: hadErr);
                          } else {
                            final errMsg = '$title 需要有效的${isIntegerEnum ? '整数' : '数字'}';
                            _pendingFieldErrors[customErrKey] = errMsg;
                            setState(() {
                              _fieldErrors[customErrKey] = errMsg;
                              _setDirty(true);
                              _editSeq++;
                            });
                          }
                        } else {
                          _writePath(path, v);
                        }
                      },
                    ),
                    if (customErr != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4, left: 4),
                        child: Text(customErr, style: TextStyle(fontSize: 11.5, color: t.err)),
                      ),
                  ],
                );
              }(),
            ],
          ],
        ),
      );
    }

    // 6. Number / Integer
    if (spec.isNumeric) {
      final isInt = spec.kind == FormFieldKind.integer || spec.step == 1.0;
      final sliderBounds = sduiResolveSliderBounds(
        minimum: spec.minimum,
        maximum: spec.maximum,
        isInteger: isInt,
      );
      if (sliderBounds != null) {
        final numCur = sduiClampSliderValue(
          current,
          min: sliderBounds.min,
          max: sliderBounds.max,
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(15, 12, 15, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                    ),
                  ),
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    child: Text(
                      isInt ? '${numCur.round()}' : numCur.toStringAsFixed(2),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ],
              ),
              if (desc != null) ...[
                const SizedBox(height: 2),
                Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
              ],
              const SizedBox(height: 4),
              SizedBox(
                width: double.infinity,
                child: GrassBagGlassSlider(
                  value: numCur,
                  min: sliderBounds.min,
                  max: sliderBounds.max,
                  divisions: sliderBounds.divisions,
                  tier: widget.tier,
                  activeColor: t.primary,
                  onChanged: widget.readOnly
                      ? null
                      : (v) {
                          if (!v.isFinite) return;
                          final clamped = v
                              .clamp(sliderBounds.min, sliderBounds.max)
                              .toDouble();
                          _writePath(
                            path,
                            isInt
                                ? clamped.round()
                                : double.parse(clamped.toStringAsFixed(2)),
                          );
                        },
                ),
              ),
            ],
          ),
        );
      }

      final rawMin = spec.minimum?.toDouble();
      final rawMax = spec.maximum?.toDouble();
      var safeMin = (rawMin != null && rawMin.isFinite) ? rawMin : null;
      var safeMax = (rawMax != null && rawMax.isFinite) ? rawMax : null;
      if (safeMin != null && safeMax != null && safeMin > safeMax) {
        // Ignore inverted/malformed min > max bounds rather than locking out all edits.
        safeMin = null;
        safeMax = null;
      }
      final numPathKey = path.join('.');
      final rawInValues = _readPath(path, null);
      final fieldErr = _fieldErrors[numPathKey];
      final isIntegerField = spec.kind == FormFieldKind.integer;
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                  ),
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 132),
                  child: Text(
                    key,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
                  ),
                ),
              ],
            ),
            if (desc != null) ...[
              const SizedBox(height: 2),
              Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
            ],
            const SizedBox(height: 8),
            _InlineTextInput(
              key: ValueKey('${numPathKey}_num'),
              fieldKey: '${numPathKey}_num',
              initialValue: rawInValues?.toString() ?? '',
              placeholder: defVal != null ? '默认 $defVal' : '留空使用默认值',
              mono: true,
              numeric: true,
              readOnly: widget.readOnly,
              hasError: fieldErr != null,
              onChanged: (v) {
                final trimmed = v.trim();
                _numValidateTimers.remove(numPathKey)?.cancel();
                if (trimmed.isEmpty) {
                  _pendingFieldErrors.remove(numPathKey);
                  final hadErr = _fieldErrors.remove(numPathKey) != null;
                  _writePath(path, null, removeIfNull: true, rebuild: hadErr);
                  return;
                }
                final parsed = _normalizer.parseFiniteNumber(
                  trimmed,
                  isInteger: isIntegerField,
                );
                String? pendingErr;
                if (parsed == null) {
                  pendingErr = '$title 需要有效的${isIntegerField ? '整数' : '数字'}';
                } else if (safeMin != null && parsed < safeMin) {
                  pendingErr = '$title 不能小于 $safeMin';
                } else if (safeMax != null && parsed > safeMax) {
                  pendingErr = '$title 不能大于 $safeMax';
                }
                if (pendingErr == null) {
                  _pendingFieldErrors.remove(numPathKey);
                  final hadErr = _fieldErrors.remove(numPathKey) != null;
                  _writePath(path, parsed, rebuild: hadErr);
                } else {
                  // Record synchronously so tapping Save within 450ms still catches invalid input,
                  // while debouncing the inline banner so multi-digit typing doesn't bounce layout.
                  final errMsg = pendingErr;
                  final wasDirty = _dirty;
                  _setDirty(true);
                  _editSeq++;
                  _pendingFieldErrors[numPathKey] = errMsg;
                  if (!wasDirty) setState(() {});
                  _numValidateTimers[numPathKey] = Timer(const Duration(milliseconds: 450), () {
                    _numValidateTimers.remove(numPathKey);
                    if (!mounted) return;
                    if (_pendingFieldErrors[numPathKey] == errMsg &&
                        _fieldErrors[numPathKey] != errMsg) {
                      setState(() => _fieldErrors[numPathKey] = errMsg);
                    }
                  });
                }
              },
            ),
            if (fieldErr != null)
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 4),
                child: Text(fieldErr, style: TextStyle(fontSize: 11.5, color: t.err)),
              ),
          ],
        ),
      );
    }

    // 6b. Optional const alternatives for object/dict/array unions (e.g. `false | Record<...>`)
    if ((spec.kind == FormFieldKind.object ||
            spec.kind == FormFieldKind.dict ||
            spec.kind == FormFieldKind.array) &&
        spec.altConsts.isNotEmpty) {
      final rawCur = _readRawPath(path);
      final isAltConst = spec.altConsts.any((c) => rawCur == c);
      Widget buildStructuredBody() {
        if (spec.kind == FormFieldKind.object && spec.properties.isNotEmpty) {
          final mapVal = current is Map ? sduiToStringKeyMap(current) : <String, dynamic>{};
          return Padding(
            padding: const EdgeInsets.fromLTRB(15, 0, 15, 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '自定义对象 (${spec.properties.length} 项)',
                    style: TextStyle(fontSize: 12.5, color: t.text2),
                  ),
                ),
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () => _openNestedObjectSheet(
                    context,
                    title: title,
                    spec: spec,
                    initialValue: mapVal,
                    pathPrefix: path,
                    onApply: (updated) => _writePath(path, updated),
                  ),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    child: Text(
                      widget.readOnly ? '查看' : '编辑',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        if (spec.kind == FormFieldKind.array) {
          return _buildArrayField(context, path, title, desc, spec, current);
        }
        return _buildDictField(context, path, title, desc, spec, current);
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(15, 12, 15, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text)),
                if (desc != null) ...[
                  const SizedBox(height: 2),
                  Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _EnumChip(
                      label: '自定义配置',
                      selected: !isAltConst,
                      enabled: !widget.readOnly,
                      onTap: () {
                        if (widget.readOnly || !isAltConst) return;
                        _clearBranchErrors(path);
                        _writePath(path, spec.buildDefaultValue());
                      },
                    ),
                    for (final c in spec.altConsts)
                      _EnumChip(
                        label: c == false
                            ? '禁用 (false)'
                            : (c == true ? '启用 (true)' : _labelForOption(c, spec: spec)),
                        selected: rawCur == c,
                        enabled: !widget.readOnly,
                        onTap: () {
                          if (widget.readOnly) return;
                          _clearBranchErrors(path);
                          _writePath(path, c);
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
          if (!isAltConst) buildStructuredBody(),
        ],
      );
    }

    // 7. Nested Object (recursive!)
    if (spec.kind == FormFieldKind.object && spec.properties.isNotEmpty) {
      final mapVal = current is Map ? sduiToStringKeyMap(current) : <String, dynamic>{};
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      if (desc != null) Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
                    ],
                  ),
                ),
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () => _openNestedObjectSheet(
                    context,
                    title: title,
                    spec: spec,
                    initialValue: mapVal,
                    pathPrefix: path,
                    onApply: (updated) => _writePath(path, updated),
                  ),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    child: Text(
                      widget.readOnly
                          ? '查看 (${spec.properties.length} 项)'
                          : '编辑 (${spec.properties.length} 项)',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    // 8. Array (`array<string>`, `array<object>`, `array<enum>`)
    if (spec.kind == FormFieldKind.array) {
      return _buildArrayField(context, path, title, desc, spec, current);
    }

    // 9. Dict (`dict<object>`, `dict<boolean>`, `dict<string>`, `dict<number>`)
    if (spec.kind == FormFieldKind.dict) {
      return _buildDictField(context, path, title, desc, spec, current);
    }

    // 10. String / Secret / Credential-ref / Any fallback
    final dottedPath = path.join('.');
    final isRedactedSecret = _normalizer.matchesSecretPath(path, widget.secretPaths);
    final isSecret = spec.isPasswordFormat || spec.isSecret || isRedactedSecret;
    final isCredRef = spec.role == FormFieldRole.credentialRef;
    final isTextarea = spec.role == FormFieldRole.textarea;
    final rawStrVal = _readPath(path, null);
    final secretPlaceholder = isRedactedSecret
        ? '已配置（留空保持不变，输入新值可覆盖）'
        : (defVal != null && defVal.toString().isNotEmpty ? '默认 $defVal' : '输入 $title');
    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                ),
              ),
              if (isRedactedSecret)
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  tintColor: t.okSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                  child: Text(
                    '已加密保存',
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: t.ok),
                  ),
                )
              else if (isCredRef)
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  tintColor: t.primarySoft,
                  padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                  child: Text(
                    '环境变量',
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ),
            ],
          ),
          if (desc != null) ...[
            const SizedBox(height: 2),
            Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
          ],
          const SizedBox(height: 8),
          _InlineTextInput(
            key: ValueKey('${dottedPath}_str'),
            fieldKey: '${dottedPath}_str',
            initialValue: rawStrVal?.toString() ?? '',
            placeholder: secretPlaceholder,
            secret: isSecret,
            multiline: isTextarea,
            mono: isCredRef ||
                key.toLowerCase().contains('url') ||
                key.toLowerCase().contains('path'),
            readOnly: widget.readOnly,
            onChanged: (v) => _writePath(
              path,
              v.isEmpty && !spec.required ? null : v,
              removeIfNull: true,
              rebuild: false,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOneOfField(
    BuildContext context,
    List<String> path,
    String title,
    String? desc,
    FormFieldSpec spec,
    dynamic current,
  ) {
    final t = GrassBagTokens.of(context);
    final variants = spec.variants;
    if (variants.isEmpty) return const SizedBox.shrink();
    final curMap = current is Map ? sduiToStringKeyMap(current) : <String, dynamic>{};

    final (discKey, variantLabels) = _resolveVariantLabels(variants);
    final activeIdx =
        _resolveActiveVariantIndex(variants, discKey, curMap).clamp(0, variants.length - 1);
    final activeVariant = variants[activeIdx];

    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                    ),
                    if (desc != null) Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
                  ],
                ),
              ),
              GrassBagSpringTap(
                enablePointerGlow: false,
                haptic: true,
                onTap: () => _openNestedObjectSheet(
                  context,
                  title: '$title (${variantLabels[activeIdx]})',
                  spec: activeVariant,
                  initialValue: () {
                    if (curMap.isNotEmpty) return curMap;
                    final def = activeVariant.buildDefaultValue();
                    return def is Map
                        ? sduiToStringKeyMap(def)
                        : <String, dynamic>{};
                  }(),
                  pathPrefix: path,
                  onApply: (updated) => _writePath(path, updated),
                ),
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: true,
                  tintColor: t.primarySoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                  child: Text(
                    widget.readOnly ? '查看详情' : '详细设置',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < variants.length; i++)
                _EnumChip(
                  label: variantLabels[i],
                  selected: i == activeIdx,
                  enabled: !widget.readOnly,
                  onTap: () {
                    if (widget.readOnly || i == activeIdx) return;
                    final target = variants[i];
                    final fresh = target.buildDefaultValue();
                    final nextMap = fresh is Map
                        ? sduiToStringKeyMap(fresh)
                        : <String, dynamic>{};
                    for (final prop in target.properties) {
                      if (prop.kind == FormFieldKind.constant) {
                        nextMap[prop.key] = prop.constValue;
                      } else if (curMap.containsKey(prop.key)) {
                        nextMap[prop.key] = _deepCopyDynamic(curMap[prop.key]);
                      }
                    }
                    _clearBranchErrors(path);
                    _writePath(path, nextMap);
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildArrayField(
    BuildContext context,
    List<String> path,
    String title,
    String? desc,
    FormFieldSpec spec,
    dynamic current,
  ) {
    final t = GrassBagTokens.of(context);
    final itemSpec = spec.itemSpec ?? const FormFieldSpec(kind: FormFieldKind.string);
    final list = current is List ? List<dynamic>.from(current) : <dynamic>[];
    final visibleCount = list.length > kSduiMaxNodes ? kSduiMaxNodes : list.length;
    final truncatedItems = list.length - visibleCount;

    // Case A: array<object> / array<oneOf>
    if (itemSpec.kind == FormFieldKind.object || itemSpec.kind == FormFieldKind.oneOf) {
      final isAllowedModels = path.last == 'allowedModels' && widget.availableModels.isNotEmpty;
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      if (desc != null) Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
                    ],
                  ),
                ),
                Text('${list.length} 项', style: TextStyle(fontSize: 12, color: t.text3)),
              ],
            ),
            const SizedBox(height: 10),
            if (list.isEmpty)
              GrassBagFresnelGlassSurface(
                borderRadius: 12,
                innerWell: true,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                child: Text('暂无条目，点击下方按钮添加', style: TextStyle(fontSize: 12.5, color: t.text3)),
              )
            else ...[
              for (var i = 0; i < visibleCount; i++)
                _ComplexEntryTile(
                  title: _summarizeObjectItem(list[i], fallback: '条目 #${i + 1}'),
                  subtitle: _summarizeObjectMeta(list[i]),
                  deleteConfirmMessage: _kernel.formatDeleteEntryMessage(),
                  onTap: () {
                    final itemMap = list[i] is Map
                        ? sduiToStringKeyMap(list[i])
                        : <String, dynamic>{};
                    _openNestedObjectSheet(
                      context,
                      title: '$title · #${i + 1}',
                      spec: itemSpec,
                      initialValue: itemMap,
                      pathPrefix: [...path, '$i'],
                      onApply: (updated) {
                        final rawCur = _readRawPath(path);
                        final next = rawCur is List
                            ? List<dynamic>.from(rawCur)
                            : List<dynamic>.from(list);
                        if (i >= 0 && i < next.length) {
                          next[i] = updated;
                        } else {
                          next.add(updated);
                        }
                        _writePath(path, next);
                      },
                    );
                  },
                  onDelete: widget.readOnly
                      ? null
                      : () {
                          if (!mounted || widget.readOnly) return;
                          final rawCur = _readRawPath(path);
                          final next = rawCur is List
                              ? List<dynamic>.from(rawCur)
                              : List<dynamic>.from(list);
                          if (i >= 0 && i < next.length) {
                            next.removeAt(i);
                            _writePath(path, next);
                          }
                        },
                ),
              if (truncatedItems > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '（条目超过上限，已省略其余 $truncatedItems 项）',
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                ),
            ],
            if (!widget.readOnly) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  if (isAllowedModels) ...[
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '选取模型',
                        icon: CupertinoIcons.sparkles,
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: widget.tier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => _openPickAllowedModelSheet(context, path, list),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '新增一项',
                      icon: CupertinoIcons.add,
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tier: widget.tier,
                      insideGlass: true,
                      onTap: () {
                        final fresh = itemSpec.buildDefaultValue();
                        final map = fresh is Map<String, dynamic> ? fresh : <String, dynamic>{};
                        _openNestedObjectSheet(
                          context,
                          title: '新增 $title',
                          spec: itemSpec,
                          initialValue: map,
                          pathPrefix: [...path, '*'],
                          onApply: (created) {
                            final rawCur = _readRawPath(path);
                            final base = rawCur is List ? rawCur : list;
                            _writePath(path, [...base, created]);
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    // Case B: array<enum> / array<string> / array<number>
    final isNumericItem = itemSpec.isNumeric;
    final isIntegerItem = itemSpec.kind == FormFieldKind.integer;
    final rawItemEnums = itemSpec.enumValues;
    final itemEnums = rawItemEnums.map((e) => e.toString()).toList(growable: false);
    final strItems = list.map((e) => e.toString()).toList(growable: false);

    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                ),
              ),
              Text('${strItems.length} 项', style: TextStyle(fontSize: 12, color: t.text3)),
            ],
          ),
          if (desc != null) ...[
            const SizedBox(height: 2),
            Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
          ],
          if (itemEnums.isNotEmpty) ...[
            const SizedBox(height: 9),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (var i = 0; i < itemEnums.length; i++)
                  _EnumChip(
                    label: _labelForOption(itemEnums[i], spec: itemSpec),
                    selected: strItems.contains(itemEnums[i]),
                    enabled: !widget.readOnly,
                    onTap: () {
                      if (widget.readOnly) return;
                      final rawCur = _readRawPath(path);
                      final next = rawCur is List
                          ? List<dynamic>.from(rawCur)
                          : List<dynamic>.from(list);
                      final existingIdx = next.indexWhere((e) => e.toString() == itemEnums[i]);
                      if (existingIdx >= 0) {
                        next.removeAt(existingIdx);
                      } else {
                        next.add(rawItemEnums[i]);
                      }
                      _writePath(path, next);
                    },
                  ),
              ],
            ),
          ],
          if (strItems.isNotEmpty &&
              (itemEnums.isEmpty || strItems.any((e) => !itemEnums.contains(e)))) ...[
            const SizedBox(height: 9),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (var i = 0; i < strItems.length; i++)
                  if (itemEnums.isEmpty || !itemEnums.contains(strItems[i]))
                    GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      tintColor: t.primarySoft,
                      padding: EdgeInsets.only(
                        left: 11,
                        right: widget.readOnly ? 11 : 4,
                        top: 3.5,
                        bottom: 3.5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              strItems[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: t.primary,
                              ),
                            ),
                          ),
                          if (!widget.readOnly) ...[
                            const SizedBox(width: 2),
                            Tooltip(
                              message: '移除「${strItems[i]}」',
                              excludeFromSemantics: true,
                              child: Semantics(
                                button: true,
                                label: '移除「${strItems[i]}」',
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    final rawCur = _readRawPath(path);
                                    final next = rawCur is List
                                        ? List<dynamic>.from(rawCur)
                                        : List<dynamic>.from(list);
                                    if (i >= 0 && i < next.length) {
                                      next.removeAt(i);
                                      _writePath(path, next);
                                    }
                                  },
                                  child: SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: Center(
                                      child: Icon(
                                        CupertinoIcons.xmark_circle_fill,
                                        size: 15,
                                        color: t.primary,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
              ],
            ),
          ],
          if (!widget.readOnly && (itemEnums.isEmpty || itemSpec.allowCustom)) ...[
            const SizedBox(height: 9),
            _QuickAddChipInput(
              key: ValueKey('${path.join('.')}_array_quick_add'),
              placeholder: isNumericItem ? '输入数值后点击添加…' : '输入后点击添加…',
              numeric: isNumericItem,
              onAdd: (val) {
                final rawCur = _readRawPath(path);
                final base = rawCur is List ? rawCur : list;
                if (isNumericItem) {
                  final parsed = _normalizer.parseFiniteNumber(
                    val,
                    isInteger: isIntegerItem,
                  );
                  if (parsed == null) return false;
                  _writePath(path, [...base, parsed]);
                  return true;
                } else {
                  _writePath(path, [...base, val]);
                  return true;
                }
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDictField(
    BuildContext context,
    List<String> path,
    String title,
    String? desc,
    FormFieldSpec spec,
    dynamic current,
  ) {
    final t = GrassBagTokens.of(context);
    final valSpec = spec.valueSpec ?? const FormFieldSpec(kind: FormFieldKind.string);
    final map = current is Map ? sduiToStringKeyMap(current) : <String, dynamic>{};
    final visibleEntries = map.entries.take(kSduiMaxNodes).toList(growable: false);
    final truncatedEntries = map.length - visibleEntries.length;

    // Case A: dict<object> / dict<oneOf>
    if (valSpec.kind == FormFieldKind.object || valSpec.kind == FormFieldKind.oneOf) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      if (desc != null) Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
                    ],
                  ),
                ),
                Text('${map.length} 项', style: TextStyle(fontSize: 12, color: t.text3)),
              ],
            ),
            const SizedBox(height: 10),
            if (map.isEmpty)
              GrassBagFresnelGlassSurface(
                borderRadius: 12,
                innerWell: true,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                child: Text('暂未配置任何条目，点击下方新增', style: TextStyle(fontSize: 12.5, color: t.text3)),
              )
            else ...[
              for (final entry in visibleEntries)
                _ComplexEntryTile(
                  title: entry.key,
                  subtitle: _summarizeObjectMeta(entry.value),
                  deleteConfirmMessage: _kernel.formatDeleteEntryMessage(),
                  onTap: () {
                    final itemMap = entry.value is Map
                        ? sduiToStringKeyMap(entry.value)
                        : <String, dynamic>{};
                    _openNestedObjectSheet(
                      context,
                      title: entry.key,
                      subtitle: title,
                      spec: valSpec,
                      initialValue: itemMap,
                      pathPrefix: [...path, entry.key],
                      onApply: (updated) {
                        final rawCur = _readRawPath(path);
                        final next = rawCur is Map
                            ? sduiToStringKeyMap(rawCur)
                            : Map<String, dynamic>.from(map);
                        next[entry.key] = updated;
                        _writePath(path, next);
                      },
                    );
                  },
                  onDelete: widget.readOnly
                      ? null
                      : () {
                          if (!mounted || widget.readOnly) return;
                          final rawCur = _readRawPath(path);
                          final next = rawCur is Map
                              ? sduiToStringKeyMap(rawCur)
                              : Map<String, dynamic>.from(map);
                          next.remove(entry.key);
                          _writePath(path, next);
                        },
                ),
              if (truncatedEntries > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '（条目超过上限，已省略其余 $truncatedEntries 项）',
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                ),
            ],
            if (!widget.readOnly) ...[
              const SizedBox(height: 8),
              GrassBagSecondaryGlassButton(
                label: '新增条目',
                icon: CupertinoIcons.add,
                height: 36,
                tier: widget.tier,
                insideGlass: true,
                accentForeground: true,
                onTap: () => _openAddDictObjectSheet(context, path, title, valSpec, map),
              ),
            ],
          ],
        ),
      );
    }

    // Case B: dict<boolean>
    if (valSpec.kind == FormFieldKind.boolean) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                  ),
                ),
                Text('${map.length} 项', style: TextStyle(fontSize: 12, color: t.text3)),
              ],
            ),
            if (desc != null) ...[
              const SizedBox(height: 2),
              Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
            ],
            const SizedBox(height: 9),
            if (map.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text('暂无条目', style: TextStyle(fontSize: 12.5, color: t.text3)),
              )
            else
              for (final entry in visibleEntries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 12,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                    child: Row(
                      children: [
                        Expanded(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.readOnly
                                ? null
                                : () {
                                    HapticFeedback.lightImpact();
                                    final rawCur = _readRawPath(path);
                                    final next = rawCur is Map
                                        ? sduiToStringKeyMap(rawCur)
                                        : Map<String, dynamic>.from(map);
                                    next[entry.key] = !(next[entry.key] == true);
                                    _writePath(path, next);
                                  },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Text(
                                entry.key,
                                style: TextStyle(fontFamily: 'monospace', fontSize: 12.5, color: t.text),
                              ),
                            ),
                          ),
                        ),
                        GrassBagGlassSwitch(
                          value: entry.value == true,
                          tier: widget.tier,
                          onChanged: widget.readOnly
                              ? null
                              : (v) {
                                  final rawCur = _readRawPath(path);
                                  final next = rawCur is Map
                                      ? sduiToStringKeyMap(rawCur)
                                      : Map<String, dynamic>.from(map);
                                  next[entry.key] = v;
                                  _writePath(path, next);
                                },
                        ),
                        if (!widget.readOnly) ...[
                          const SizedBox(width: 4),
                          Tooltip(
                            message: '删除「${entry.key}」',
                            excludeFromSemantics: true,
                            child: Semantics(
                              button: true,
                              label: '删除「${entry.key}」',
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () async {
                                  HapticFeedback.selectionClick();
                                  final ok = await showGrassBagConfirmDialog(
                                    context,
                                    title: '删除配置项「${entry.key}」？',
                                    message: '移除后点击底部「保存配置」即生效。',
                                    confirmLabel: '删除',
                                    isDestructive: true,
                                  );
                                  if (!ok || !mounted || widget.readOnly) return;
                                  final rawCur = _readRawPath(path);
                                  final next = rawCur is Map
                                      ? sduiToStringKeyMap(rawCur)
                                      : Map<String, dynamic>.from(map);
                                  next.remove(entry.key);
                                  _writePath(path, next);
                                },
                                child: SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: Center(
                                    child: Icon(CupertinoIcons.trash, size: 15.5, color: t.text3),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            if (!widget.readOnly)
              _QuickAddChipInput(
                key: ValueKey('${path.join('.')}_dict_bool_quick_add'),
                placeholder: '输入键名后添加开关…',
                onAdd: (k) {
                  if (_normalizer.validateDictKey(k) != null) return false;
                  final rawCur = _readRawPath(path);
                  final next = rawCur is Map
                      ? sduiToStringKeyMap(rawCur)
                      : Map<String, dynamic>.from(map);
                  next[k] = true;
                  _writePath(path, next);
                  return true;
                },
              ),
          ],
        ),
      );
    }

    // Case C: dict<string> / dict<number> / dict<any>
    final isNumVal = valSpec.isNumeric;
    final isIntVal = valSpec.kind == FormFieldKind.integer;
    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: t.text),
                ),
              ),
              Text('${map.length} 对', style: TextStyle(fontSize: 12, color: t.text3)),
            ],
          ),
          if (desc != null) ...[
            const SizedBox(height: 2),
            Text(desc, style: TextStyle(fontSize: 12, color: t.text3)),
          ],
          const SizedBox(height: 9),
          for (final entry in visibleEntries)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 12,
                innerWell: true,
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                child: Row(
                  children: [
                    Flexible(
                      flex: 4,
                      child: Text(
                        entry.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text('=', style: TextStyle(color: t.text3)),
                    ),
                    Expanded(
                      flex: 5,
                      child: Text(
                        '${entry.value}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text2),
                      ),
                    ),
                    if (!widget.readOnly)
                      Tooltip(
                        message: '删除「${entry.key}」',
                        excludeFromSemantics: true,
                        child: Semantics(
                          button: true,
                          label: '删除「${entry.key}」',
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              final rawCur = _readRawPath(path);
                              final next = rawCur is Map
                                  ? sduiToStringKeyMap(rawCur)
                                  : Map<String, dynamic>.from(map);
                              next.remove(entry.key);
                              _writePath(path, next);
                            },
                            child: SizedBox(
                              width: 40,
                              height: 40,
                              child: Center(
                                child: Icon(CupertinoIcons.xmark_circle_fill, size: 16, color: t.text3),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (!widget.readOnly)
            _QuickAddKeyValueInput(
              key: ValueKey('${path.join('.')}_dict_kv_quick_add'),
              keyPlaceholder: '键名',
              valPlaceholder: isNumVal ? '数值' : '值',
              numericValue: isNumVal,
              onAdd: (k, v) {
                final keyErr = _normalizer.validateDictKey(k);
                if (keyErr != null) return keyErr;
                final rawCur = _readRawPath(path);
                final next = rawCur is Map
                    ? sduiToStringKeyMap(rawCur)
                    : Map<String, dynamic>.from(map);
                if (isNumVal) {
                  final parsed = _normalizer.parseFiniteNumber(v, isInteger: isIntVal);
                  if (parsed == null) return isIntVal ? '请输入有效整数' : '请输入有效数值';
                  next[k] = parsed;
                } else {
                  next[k] = v;
                }
                _writePath(path, next);
                return null;
              },
            ),
        ],
      ),
    );
  }

  List<String> _scopedSecretPaths(List<String> pathPrefix) {
    if (pathPrefix.isEmpty || widget.secretPaths.isEmpty) return widget.secretPaths;
    final out = <String>[];
    for (final raw in widget.secretPaths) {
      final segs = raw.split('.');
      if (segs.length <= pathPrefix.length) continue;
      var matches = true;
      for (var i = 0; i < pathPrefix.length; i++) {
        if (segs[i] != pathPrefix[i] && segs[i] != '*' && pathPrefix[i] != '*') {
          matches = false;
          break;
        }
      }
      if (matches) {
        out.add(segs.sublist(pathPrefix.length).join('.'));
      }
    }
    return out;
  }

  void _openNestedObjectSheet(
    BuildContext context, {
    required String title,
    String? subtitle,
    required FormFieldSpec spec,
    required Map<String, dynamic> initialValue,
    required ValueChanged<Map<String, dynamic>> onApply,
    List<String> pathPrefix = const [],
  }) {
    if (widget.nestingDepth >= kSduiMaxDepth) return;
    final nestedSecrets = _scopedSecretPaths(pathPrefix);
    var nestedDirty = false;
    showGrassBagSheet<void>(
      context,
      title: title,
      subtitle: subtitle ?? '编辑子配置属性',
      expandable: true,
      onWillDismiss: () async {
        if (!nestedDirty || !context.mounted) return true;
        return showGrassBagConfirmDialog(
          context,
          title: '放弃未保存的子配置改动？',
          message: '当前子项有未应用的修改，关闭后将不会保留。',
          confirmLabel: '放弃修改',
          isDestructive: true,
        );
      },
      bodyBuilder: (ctx) => SchemasteryForm(
        namespaceId: widget.namespaceId,
        secretPaths: nestedSecrets,
        fieldSpec: spec,
        kernel: _kernel,
        schemaNormalizer: _normalizer,
        initialValues: initialValue,
        tier: widget.tier,
        readOnly: widget.readOnly,
        submitLabel: '确定应用',
        dynamicOptions: widget.dynamicOptions,
        availableModels: widget.availableModels,
        nestingDepth: widget.nestingDepth + 1,
        onDirtyChanged: (d) => nestedDirty = d,
        onSubmit: (updated) async {
          nestedDirty = false;
          if (mounted) onApply(updated);
          if (ctx.mounted) Navigator.of(ctx).pop();
          return null;
        },
      ),
    );
  }

  void _openAddDictObjectSheet(
    BuildContext context,
    List<String> path,
    String dictTitle,
    FormFieldSpec valSpec,
    Map<String, dynamic> currentMap,
  ) {
    showGrassBagSheet<void>(
      context,
      title: '新增 $dictTitle 条目',
      subtitle: '输入唯一标识名称（英文/数字/连字符）',
      bodyBuilder: (ctx) => _AddDictObjectKeyBody(
        placeholder: path.last == 'servers'
            ? '例如 filesystem 或 github'
            : (path.last == 'providers' ? '例如 my-openai' : '条目键名'),
        existingKeys: currentMap.keys.toSet(),
        tier: widget.tier,
        validateKey: _normalizer.validateDictKey,
        onNext: (k) {
          Navigator.of(ctx).pop();
          final fresh = valSpec.buildDefaultValue();
          final initMap = fresh is Map ? sduiToStringKeyMap(fresh) : <String, dynamic>{};
          _pendingSheetTimer?.cancel();
          _pendingSheetTimer = Timer(const Duration(milliseconds: 180), () {
            if (!mounted || !context.mounted) return;
            _openNestedObjectSheet(
              context,
              title: k,
              subtitle: '配置 $dictTitle · $k',
              spec: valSpec,
              initialValue: initMap,
              pathPrefix: [...path, k],
              onApply: (created) {
                final rawCur = _readRawPath(path);
                final next = rawCur is Map
                    ? sduiToStringKeyMap(rawCur)
                    : Map<String, dynamic>.from(currentMap);
                next[k] = created;
                _writePath(path, next);
              },
            );
          });
        },
      ),
    );
  }

  void _openPickAllowedModelSheet(
    BuildContext context,
    List<String> path,
    List<dynamic> currentList,
  ) {
    showGrassBagSheet<void>(
      context,
      title: '选择授权模型',
      subtitle: '点选允许子智能体使用的模型',
      bodyBuilder: (ctx) {
        final t = GrassBagTokens.of(ctx);
        return GrassBagSheetSection(
          children: [
            for (final m in widget.availableModels)
              GrassBagListTile(
                title: Text(m.$3, style: TextStyle(fontWeight: FontWeight.w500, color: t.text)),
                subtitle: Text('${m.$1} / ${m.$2}', style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5)),
                trailing: currentList.any((e) => e is Map && e['provider'] == m.$1 && e['model'] == m.$2)
                    ? Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: t.primary)
                    : Icon(CupertinoIcons.plus_circle, size: 18, color: t.text3),
                onTap: () {
                  final rawCur = _readRawPath(path);
                  final base = rawCur is List ? rawCur : currentList;
                  final exists = base.any((e) => e is Map && e['provider'] == m.$1 && e['model'] == m.$2);
                  if (!exists) {
                    _writePath(path, [...base, {'provider': m.$1, 'model': m.$2}]);
                  }
                  Navigator.of(ctx).pop();
                },
              ),
          ],
        );
      },
    );
  }

  String _summarizeObjectItem(dynamic item, {required String fallback}) {
    if (item is! Map) return item.toString();
    final primary = item['displayName'] ??
        item['name'] ??
        item['label'] ??
        item['model'] ??
        item['id'] ??
        item['command'] ??
        item['url'];
    if (primary != null && primary.toString().trim().isNotEmpty) {
      if (item['provider'] != null && primary == item['model']) {
        return '${item['provider']} / $primary';
      }
      return primary.toString();
    }
    return fallback;
  }

  String _summarizeObjectMeta(dynamic item) {
    if (item is! Map) return '';
    final bits = <String>[];
    if (item['displayName'] != null && item['displayName'].toString().isNotEmpty) {
      bits.add(item['displayName'].toString());
    }
    if (item['transport'] != null) bits.add(item['transport'].toString());
    if (item['api'] != null) bits.add(item['api'].toString());
    if (item['baseURL'] != null && item['baseURL'].toString().isNotEmpty) {
      bits.add(item['baseURL'].toString());
    }
    if (item['command'] != null && item['command'].toString().isNotEmpty) {
      bits.add(item['command'].toString());
    }
    if (item['url'] != null && item['url'].toString().isNotEmpty) {
      bits.add(item['url'].toString());
    }
    if (item['models'] is List) bits.add('${(item['models'] as List).length} 个模型');
    if (item['contextWindow'] != null) bits.add('${item['contextWindow']} ctx');
    if (item['apiKeyEnv'] != null && item['apiKeyEnv'].toString().isNotEmpty) {
      bits.add(item['apiKeyEnv'].toString());
    }
    if (item['enabled'] == false) bits.add('已停用');
    return bits.isEmpty ? '${item.length} 个属性 · 点击编辑' : bits.join(' · ');
  }
}

class _EnumChip extends StatelessWidget {
  const _EnumChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.enabled = true,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final chip = GrassBagFilterChip(
      label: label,
      selected: selected,
      onTap: enabled ? onTap : () {},
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      fontSize: 12.5,
    );
    if (enabled) return chip;
    return IgnorePointer(
      child: Opacity(opacity: 0.6, child: chip),
    );
  }
}

class _ComplexEntryTile extends StatelessWidget {
  const _ComplexEntryTile({
    required this.title,
    required this.subtitle,
    required this.deleteConfirmMessage,
    required this.onTap,
    this.onDelete,
  });

  final String title;
  final String subtitle;
  final String deleteConfirmMessage;
  final VoidCallback onTap;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: GrassBagSpringTap(
        onTap: onTap,
        borderRadius: 14,
        pressedScale: 0.985,
        haptic: true,
        child: GrassBagFresnelGlassSurface(
          borderRadius: 14,
          innerWell: true,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    if (subtitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: t.text3),
                      ),
                    ],
                  ],
                ),
              ),
              if (onDelete != null)
                Tooltip(
                  message: '删除「$title」',
                  excludeFromSemantics: true,
                  child: Semantics(
                    button: true,
                    label: '删除「$title」',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () async {
                        HapticFeedback.selectionClick();
                        final ok = await showGrassBagConfirmDialog(
                          context,
                          title: '删除「$title」？',
                          message: deleteConfirmMessage,
                          confirmLabel: '删除',
                          isDestructive: true,
                        );
                        if (ok && context.mounted) onDelete!();
                      },
                      child: SizedBox(
                        width: 40,
                        height: 40,
                        child: Center(
                          child: Icon(CupertinoIcons.trash, size: 15.5, color: t.err),
                        ),
                      ),
                    ),
                  ),
                ),
              Icon(CupertinoIcons.chevron_right, size: 13.5, color: t.text3),
            ],
          ),
        ),
      ),
    );
  }
}

class _AddDictObjectKeyBody extends StatefulWidget {
  const _AddDictObjectKeyBody({
    required this.placeholder,
    required this.tier,
    required this.validateKey,
    required this.onNext,
    this.existingKeys = const {},
  });

  final String placeholder;
  final GrassBagGlassTier tier;
  final String? Function(String rawKey) validateKey;
  final ValueChanged<String> onNext;
  final Set<String> existingKeys;

  @override
  State<_AddDictObjectKeyBody> createState() => _AddDictObjectKeyBodyState();
}

class _AddDictObjectKeyBodyState extends State<_AddDictObjectKeyBody> {
  final TextEditingController _keyCtrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _keyCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final k = _keyCtrl.text.trim();
    final keyErr = widget.validateKey(k);
    if (keyErr != null) {
      setState(() => _error = keyErr);
      return;
    }
    if (widget.existingKeys.contains(k)) {
      setState(() => _error = '已存在同名条目「$k」，请更换名称或直接编辑原有条目');
      return;
    }
    widget.onNext(k);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _keyCtrl,
          autofocus: true,
          insideGlass: true,
          monospace: true,
          placeholder: widget.placeholder,
          fontSize: 14,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          hasError: _error != null,
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _submit(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 6),
          Text(_error!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 14),
        GrassBagPrimaryGlassButton(
          label: '下一步：配置属性',
          icon: CupertinoIcons.arrow_right,
          tier: widget.tier,
          insideGlass: true,
          onTap: _submit,
        ),
      ],
    );
  }
}

class _InlineTextInput extends StatefulWidget {
  const _InlineTextInput({
    super.key,
    required this.fieldKey,
    required this.initialValue,
    required this.placeholder,
    required this.onChanged,
    this.secret = false,
    this.mono = false,
    this.numeric = false,
    this.multiline = false,
    this.readOnly = false,
    this.hasError = false,
  });

  final String fieldKey;
  final String initialValue;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final bool secret;
  final bool mono;
  final bool numeric;
  final bool multiline;
  final bool readOnly;
  final bool hasError;

  @override
  State<_InlineTextInput> createState() => _InlineTextInputState();
}

class _InlineTextInputState extends State<_InlineTextInput> {
  late bool _obscure;
  late TextEditingController _ctrl;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _obscure = widget.secret;
    _ctrl = TextEditingController(text: widget.initialValue);
  }

  @override
  void didUpdateWidget(covariant _InlineTextInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fieldKey != widget.fieldKey || oldWidget.secret != widget.secret) {
      _obscure = widget.secret;
    }
    if (oldWidget.fieldKey != widget.fieldKey) {
      _ctrl.value = TextEditingValue(
        text: widget.initialValue,
        selection: TextSelection.collapsed(offset: widget.initialValue.length),
      );
    } else if (!_focusNode.hasFocus &&
        oldWidget.initialValue != widget.initialValue &&
        _ctrl.text != widget.initialValue) {
      _ctrl.value = TextEditingValue(
        text: widget.initialValue,
        selection: TextSelection.collapsed(offset: widget.initialValue.length),
      );
    }
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagTextField(
      key: ValueKey(widget.fieldKey),
      controller: _ctrl,
      focusNode: _focusNode,
      readOnly: widget.readOnly,
      obscureText: _obscure,
      insideGlass: true,
      monospace: widget.mono,
      minLines: widget.multiline ? 2 : 1,
      maxLines: widget.multiline ? 5 : 1,
      keyboardType: widget.numeric
          ? const TextInputType.numberWithOptions(decimal: true, signed: true)
          : (widget.multiline ? TextInputType.multiline : TextInputType.text),
      fontSize: 13.5,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      placeholder: widget.placeholder,
      hasError: widget.hasError,
      suffix: widget.secret
          ? Tooltip(
              message: _obscure ? '显示密钥' : '隐藏密钥',
              excludeFromSemantics: true,
              child: Semantics(
                button: true,
                label: _obscure ? '显示密钥' : '隐藏密钥',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _obscure = !_obscure);
                  },
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: Center(
                      child: Icon(
                        _obscure ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                        size: 16,
                        color: t.text3,
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
      onChanged: widget.onChanged,
    );
  }
}

class _QuickAddChipInput extends StatefulWidget {
  const _QuickAddChipInput({
    super.key,
    required this.placeholder,
    required this.onAdd,
    this.numeric = false,
  });
  final String placeholder;
  final bool Function(String value) onAdd;
  final bool numeric;

  @override
  State<_QuickAddChipInput> createState() => _QuickAddChipInputState();
}

class _QuickAddChipInputState extends State<_QuickAddChipInput> {
  final _ctrl = TextEditingController();
  String? _err;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _ctrl.text.trim();
    if (v.isEmpty) return;
    final ok = widget.onAdd(v);
    if (ok) {
      _ctrl.clear();
      if (_err != null) setState(() => _err = null);
    } else {
      setState(() => _err = '格式无效，请检查后重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: GrassBagTextField(
                controller: _ctrl,
                placeholder: widget.placeholder,
                insideGlass: true,
                monospace: true,
                keyboardType: widget.numeric
                    ? const TextInputType.numberWithOptions(decimal: true, signed: true)
                    : TextInputType.text,
                fontSize: 12.5,
                borderRadius: 12,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                hasError: _err != null,
                onChanged: (_) {
                  if (_err != null) setState(() => _err = null);
                },
                onSubmitted: (_) => _submit(),
              ),
            ),
            const SizedBox(width: 8),
            GrassBagSpringTap(
              enablePointerGlow: false,
              onTap: _submit,
              haptic: true,
              child: GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                interactive: true,
                tintColor: t.primarySoft,
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                child: Text('添加', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.primary)),
              ),
            ),
          ],
        ),
        if (_err != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4),
            child: Text(_err!, style: TextStyle(fontSize: 11, color: t.err)),
          ),
      ],
    );
  }
}

class _QuickAddKeyValueInput extends StatefulWidget {
  const _QuickAddKeyValueInput({
    super.key,
    required this.keyPlaceholder,
    required this.valPlaceholder,
    required this.onAdd,
    this.numericValue = false,
  });

  final String keyPlaceholder;
  final String valPlaceholder;
  final String? Function(String key, String val) onAdd;
  final bool numericValue;

  @override
  State<_QuickAddKeyValueInput> createState() => _QuickAddKeyValueInputState();
}

class _QuickAddKeyValueInputState extends State<_QuickAddKeyValueInput> {
  final _kCtrl = TextEditingController();
  final _vCtrl = TextEditingController();
  final _vFocus = FocusNode();
  String? _err;

  @override
  void dispose() {
    _kCtrl.dispose();
    _vCtrl.dispose();
    _vFocus.dispose();
    super.dispose();
  }

  void _submit() {
    final k = _kCtrl.text.trim();
    final v = _vCtrl.text.trim();
    if (k.isEmpty) {
      if (v.isNotEmpty) {
        setState(() => _err = '请先输入键名');
      }
      return;
    }
    final err = widget.onAdd(k, v);
    if (err == null) {
      _kCtrl.clear();
      _vCtrl.clear();
      if (_err != null) setState(() => _err = null);
    } else {
      setState(() => _err = err);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              flex: 4,
              child: GrassBagTextField(
                controller: _kCtrl,
                placeholder: widget.keyPlaceholder,
                insideGlass: true,
                monospace: true,
                textInputAction: TextInputAction.next,
                onChanged: (_) {
                  if (_err != null) setState(() => _err = null);
                },
                onSubmitted: (_) => _vFocus.requestFocus(),
                fontSize: 12,
                borderRadius: 12,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              flex: 4,
              child: GrassBagTextField(
                controller: _vCtrl,
                focusNode: _vFocus,
                placeholder: widget.valPlaceholder,
                insideGlass: true,
                monospace: true,
                textInputAction: TextInputAction.done,
                keyboardType: widget.numericValue
                    ? const TextInputType.numberWithOptions(decimal: true, signed: true)
                    : TextInputType.text,
                fontSize: 12,
                borderRadius: 12,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                hasError: _err != null,
                onChanged: (_) {
                  if (_err != null) setState(() => _err = null);
                },
                onSubmitted: (_) => _submit(),
              ),
            ),
            const SizedBox(width: 6),
            Tooltip(
              message: '添加键值对',
              excludeFromSemantics: true,
              child: Semantics(
                button: true,
                label: '添加键值对',
                child: GrassBagSpringTap(
                  enablePointerGlow: false,
                  onTap: _submit,
                  haptic: true,
                  child: GrassBagFresnelGlassSurface(
                    isCircle: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.primarySoft,
                    width: 40,
                    height: 40,
                    alignment: Alignment.center,
                    child: Icon(CupertinoIcons.add, size: 16, color: t.primary),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (_err != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4),
            child: Text(_err!, style: TextStyle(fontSize: 11, color: t.err)),
          ),
      ],
    );
  }
}
