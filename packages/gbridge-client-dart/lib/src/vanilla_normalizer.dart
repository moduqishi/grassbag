import 'dart:collection';
import 'dart:convert';

/// Pure-Dart faithful port of `packages/dsh-gbridge/lib/normalizer.js` so GrassBag can
/// connect directly to stock `@deepseek-ai/dsh` (`dsh web`) with ZERO plugins installed
/// and still render full structured turns, thinking steps, tool cards, secret masking,
/// live Dock Stack telemetry, and lazy full tool outputs.
class VanillaDshNormalizer {
  VanillaDshNormalizer({
    this.maxCachedToolOutputs = 400,
    this.maxCacheBytes = 12 * 1024 * 1024,
  });

  static const int _maxSingleToolOutputChars = 512 * 1024;

  final int maxCachedToolOutputs;
  final int maxCacheBytes;
  final LinkedHashMap<String, ({Map<String, dynamic> record, int bytes})> _toolOutputs =
      LinkedHashMap<String, ({Map<String, dynamic> record, int bytes})>();
  int _toolOutputBytes = 0;
  final Map<String, _SessionStreamStat> _turnStats = <String, _SessionStreamStat>{};
  final Map<String, _TurnFailureContext> _sessionFailureContexts =
      <String, _TurnFailureContext>{};

  _TurnFailureContext _ensureFailureContext(String sessionId) {
    return _sessionFailureContexts.putIfAbsent(sessionId, _TurnFailureContext.new);
  }

  static const _forbiddenInlineImageKeys = <String>[
    'data',
    'base64',
    'mimeType',
    'source',
    'image',
  ];

  static List<Map<String, dynamic>> _findMalformedContentBlocks(List<dynamic> blocks) {
    final findings = <Map<String, dynamic>>[];
    for (final raw in blocks) {
      if (raw is! Map) continue;
      final b = _asStringMap(raw);
      if (b['type'] != 'image') continue;
      final att = b['attachment'];
      final attMap = att is Map ? _asStringMap(att) : null;
      final attId = attMap?['attachmentId'];
      final hasValidId = attId is String && attId.trim().isNotEmpty;
      final forbidden = _forbiddenInlineImageKeys.where((k) => b[k] != null).toList();
      if (!hasValidId || forbidden.isNotEmpty) {
        findings.add({
          'blockType': 'image',
          'blockKeys': b.keys.toList(growable: false),
          'reason': forbidden.isNotEmpty
              ? 'inline_provider_image_block_forbidden'
              : (attMap == null ? 'missing_image_attachment' : 'missing_attachment_id'),
        });
      }
    }
    return findings;
  }

  static final RegExp _secretQuickTrigger = RegExp(
    r'(?:sk-|gh[pousr]_|github_pat_|AKIA|AIza|-----BEGIN )',
  );

  static final List<RegExp> _secretPatterns = <RegExp>[
    RegExp(r'\bsk-ant-[A-Za-z0-9_-]{16,}\b'),
    RegExp(r'\bsk-(?!ant-)[A-Za-z0-9_-]{20,}\b'),
    RegExp(r'\bgh[pousr]_[A-Za-z0-9]{20,}\b'),
    RegExp(r'\bgithub_pat_[A-Za-z0-9_]{22,}\b'),
    RegExp(r'\bAKIA[0-9A-Z]{16}\b'),
    RegExp(r'\bAIza[0-9A-Za-z_-]{30,}\b'),
    RegExp(r'-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]{0,16384}?-----END [A-Z ]*PRIVATE KEY-----'),
  ];

  static List<Map<String, dynamic>> detectSecretRanges(String text) {
    if (text.length < 16 || !_secretQuickTrigger.hasMatch(text)) {
      return const <Map<String, dynamic>>[];
    }
    final raw = <({int start, int end, int visiblePrefix})>[];
    for (final re in _secretPatterns) {
      for (final m in re.allMatches(text)) {
        final len = m.end - m.start;
        final visiblePrefix = len - 6 < 0 ? 0 : (len - 6 > 8 ? 8 : len - 6);
        raw.add((start: m.start, end: m.end, visiblePrefix: visiblePrefix));
      }
    }
    if (raw.isEmpty) return const <Map<String, dynamic>>[];
    raw.sort((a, b) {
      final c = a.start.compareTo(b.start);
      return c != 0 ? c : b.end.compareTo(a.end);
    });
    final merged = <({int start, int end, int visiblePrefix})>[raw.first];
    for (var i = 1; i < raw.length; i++) {
      final prev = merged.last;
      final cur = raw[i];
      if (cur.start <= prev.end) {
        if (cur.end > prev.end) {
          merged[merged.length - 1] = (
            start: prev.start,
            end: cur.end,
            visiblePrefix: prev.visiblePrefix,
          );
        }
      } else {
        merged.add(cur);
      }
    }
    return [
      for (final r in merged)
        {'start': r.start, 'end': r.end, 'visiblePrefix': r.visiblePrefix},
    ];
  }

  static String previewLine(Object? text, {int maxChars = 160}) {
    if (text is! String) return '';
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    final nl = trimmed.indexOf('\n');
    final first = (nl >= 0 ? trimmed.substring(0, nl) : trimmed).replaceAll('\r', '');
    return first.length > maxChars ? '${first.substring(0, maxChars - 1)}…' : first;
  }

  static Map<String, dynamic>? _tryParseJsonObject(Object? val) {
    if (val is Map) {
      return Map<String, dynamic>.from(val);
    }
    if (val is! String) return null;
    final trimmed = val.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static const _phoneKeyLabels = <String, String>{
    'back': '返回键',
    'home': '主屏键',
    'recents': '最近任务',
    'enter': '回车键',
    'notifications': '通知栏',
    'quick_settings': '快捷设置',
  };

  static String _extractToolTarget(
    String tool,
    Object? args,
    Map<String, dynamic>? parsedOut,
  ) {
    final n = tool.toLowerCase();
    final a = args is Map ? args : const <dynamic, dynamic>{};
    if (n.startsWith('phone_')) {
      switch (n) {
        case 'phone_open':
          final app = a['appName'] ??
              a['app'] ??
              parsedOut?['opened'] ??
              parsedOut?['label'] ??
              a['package'] ??
              a['packageName'] ??
              a['url'] ??
              parsedOut?['package'];
          return app is String ? previewLine(app, maxChars: 60) : '';
        case 'phone_batch':
          final actions = a['actions'];
          if (actions is List && actions.isNotEmpty) {
            return '连续执行 ${actions.length} 步';
          }
          return '批量操控';
        case 'phone_scroll':
          const dirMap = {'up': '向上滚动', 'down': '向下滚动', 'left': '向左滚动', 'right': '向右滚动'};
          final dir = a['direction']?.toString().toLowerCase() ?? '';
          final dirLabel = dirMap[dir] ?? '滚动屏幕';
          if (a['pages'] is num && (a['pages'] as num) != 1) {
            return '$dirLabel (${a['pages']}页)';
          }
          return dirLabel;
        case 'phone_virtual_display':
          const actMap = {
            'status': '查看虚拟屏状态',
            'start': '启动后台虚拟屏',
            'stop': '关闭虚拟屏',
            'show_monitor': '显示虚拟屏监看窗',
            'hide_monitor': '收起虚拟屏监看窗',
            'bring_to_main': '切回主屏显示',
          };
          final act = a['action']?.toString().toLowerCase() ?? '';
          return actMap[act] ?? '管理虚拟屏';
        case 'phone_tap':
        case 'phone_long_press':
          final lbl = a['label'] ?? a['text'] ?? a['desc'] ?? a['description'] ?? parsedOut?['label'];
          if (lbl is String && lbl.trim().isNotEmpty) return previewLine(lbl, maxChars: 50);
          if (a['nodeId'] != null && a['nodeId'].toString().trim().isNotEmpty) {
            return '元素 ${a['nodeId']}';
          }
          if (a['x'] != null && a['y'] != null) return '(${a['x']}, ${a['y']})';
          return '';
        case 'phone_swipe':
          const dirMap = {'up': '向上滑动', 'down': '向下滑动', 'left': '向左滑动', 'right': '向右滑动'};
          final dir = a['direction']?.toString().toLowerCase() ?? '';
          if (dirMap.containsKey(dir)) return dirMap[dir]!;
          if (a['x1'] != null && a['y1'] != null && a['x2'] != null && a['y2'] != null) {
            return '(${a['x1']},${a['y1']}) → (${a['x2']},${a['y2']})';
          }
          return '滑动屏幕';
        case 'phone_type':
          final txt = a['text'] ?? a['value'] ?? a['input'];
          return (txt is String && txt.trim().isNotEmpty)
              ? '「${previewLine(txt, maxChars: 40)}」'
              : '';
        case 'phone_key':
          final rawKey = (a['action'] ?? a['key'] ?? '').toString();
          return _phoneKeyLabels[rawKey.toLowerCase()] ?? previewLine(rawKey, maxChars: 40);
        case 'phone_intent':
          final kind = a['kind'] ?? a['target'] ?? a['action'] ?? a['uri'] ?? a['url'];
          return kind is String ? previewLine(kind, maxChars: 60) : '';
        case 'phone_wait':
          if (a['ms'] is num) {
            final ms = a['ms'] as num;
            return ms >= 1000 ? '${(ms / 1000).toStringAsFixed(1)}s' : '${ms.round()}ms';
          }
          if (a['seconds'] is num) return '${a['seconds']}s';
          return '等待界面稳定';
        case 'phone_handoff':
          final msg = a['message'] ?? a['reason'] ?? a['prompt'];
          return (msg is String && msg.trim().isNotEmpty)
              ? previewLine(msg, maxChars: 60)
              : '等待人工确认';
        case 'phone_return_app':
          final sum = a['summary'] ?? a['reason'] ?? a['message'];
          return (sum is String && sum.trim().isNotEmpty)
              ? previewLine(sum, maxChars: 60)
              : '回到 GrassBag';
        case 'phone_screen':
          final lbl = parsedOut?['appLabel'] ??
              parsedOut?['appName'] ??
              parsedOut?['package'] ??
              parsedOut?['packageName'];
          return (lbl is String && lbl.trim().isNotEmpty)
              ? previewLine(lbl, maxChars: 50)
              : '读取当前界面';
        case 'phone_screenshot':
          return '截取当前屏幕';
        case 'phone_apps':
          final q = a['query'];
          return (q is String && q.trim().isNotEmpty)
              ? '搜索「${previewLine(q, maxChars: 40)}」'
              : '已安装应用列表';
      }
    }
    final candidate = a['command'] ??
        a['cmd'] ??
        a['file_path'] ??
        a['filePath'] ??
        a['path'] ??
        a['pattern'] ??
        a['glob'] ??
        a['regex'] ??
        a['query'] ??
        a['url'] ??
        a['description'] ??
        a['title'] ??
        a['name'] ??
        a['target'];
    return candidate is String ? previewLine(candidate, maxChars: 100) : '';
  }

  static String _summarizeHumanToolOutput(
    String tool,
    String outStr,
    Map<String, dynamic>? parsedOut,
  ) {
    if (parsedOut == null) return previewLine(outStr, maxChars: 220);
    if (parsedOut['ok'] == false || parsedOut['blocked'] == true || parsedOut['error'] != null) {
      final hint = parsedOut['hint'];
      if (hint is String && hint.trim().isNotEmpty) {
        return previewLine(hint, maxChars: 180);
      }
      final err = parsedOut['error'];
      final errText = err is String
          ? err
          : (err is Map
              ? (err['message'] ?? err['detail'] ?? '执行失败')
              : (parsedOut['message'] ?? parsedOut['reason'] ?? '执行失败'));
      return previewLine(errText.toString(), maxChars: 180);
    }
    final n = tool.toLowerCase();
    if (n.startsWith('phone_')) {
      if (n == 'phone_batch') {
        final done = parsedOut['completedSteps'];
        final total = parsedOut['totalSteps'];
        final app = (parsedOut['appLabel'] ?? parsedOut['package'] ?? '').toString().trim();
        if (done is num && total is num) {
          return app.isNotEmpty
              ? '${previewLine(app, maxChars: 28)} · 完成 ${done.round()}/${total.round()} 步'
              : '完成 ${done.round()}/${total.round()} 步';
        }
        return parsedOut['ok'] == true ? '批量操控完成' : '';
      }
      if (n == 'phone_virtual_display') {
        if (parsedOut['active'] == true) {
          final id = parsedOut['displayId'];
          return id != null ? '虚拟屏运行中 (#$id)' : '虚拟屏运行中';
        }
        if (parsedOut['active'] == false) return '虚拟屏已关闭';
        return parsedOut['ok'] == true ? '已完成' : '';
      }
      if (n == 'phone_open') {
        final opened = parsedOut['opened'] ?? parsedOut['label'] ?? parsedOut['appName'];
        if (opened != null && opened.toString().trim().isNotEmpty) {
          return '已打开 ${previewLine(opened.toString(), maxChars: 40)}';
        }
        return parsedOut['ok'] == true ? '已打开应用' : '';
      }
      if (n == 'phone_screenshot') {
        if (parsedOut['width'] != null && parsedOut['height'] != null) {
          return '${parsedOut['width']}×${parsedOut['height']}';
        }
        return parsedOut['ok'] == true ? '截屏完成' : '';
      }
      if (n == 'phone_screen') {
        final app = (parsedOut['appLabel'] ??
                parsedOut['appName'] ??
                parsedOut['package'] ??
                parsedOut['packageName'] ??
                '')
            .toString();
        final elements = parsedOut['elements'];
        final nodes = parsedOut['nodes'];
        final count = elements is List
            ? elements.length
            : (nodes is List
                ? nodes.length
                : (parsedOut['count'] is num
                    ? (parsedOut['count'] as num).round()
                    : (parsedOut['nodeCount'] is num
                        ? (parsedOut['nodeCount'] as num).round()
                        : null)));
        if (app.isNotEmpty && count != null) return '${previewLine(app, maxChars: 32)} · $count 元素';
        if (app.isNotEmpty) return previewLine(app, maxChars: 40);
        if (count != null) return '$count 个元素';
        return parsedOut['ok'] == true ? '已读取界面' : '';
      }
      if (n == 'phone_apps') {
        final apps = parsedOut['apps'];
        final count = apps is List ? apps.length : (parsedOut['count'] is num ? (parsedOut['count'] as num).round() : null);
        return count != null ? '$count 个应用' : (parsedOut['ok'] == true ? '已列出' : '');
      }
      if (n == 'phone_return_app') {
        return parsedOut['ok'] == true ? '已返回应用' : '';
      }
      final msg = parsedOut['message'] ?? parsedOut['summary'] ?? parsedOut['status'];
      if (msg is String && msg.trim().isNotEmpty) return previewLine(msg, maxChars: 60);
      return parsedOut['ok'] == true ? '已完成' : '';
    }
    final msg = parsedOut['summary'] ?? parsedOut['message'];
    if (msg is String && msg.trim().isNotEmpty) return previewLine(msg, maxChars: 160);
    return '';
  }

  static ({String title, String summary}) _extractUpstreamPresentation(Object? presentation) {
    if (presentation is! Map) return (title: '', summary: '');
    final p = _asStringMap(presentation);
    final record = p['record'] is Map ? _asStringMap(p['record'] as Map) : null;
    final rawTitle = p['title'] ?? p['label'] ?? record?['title'] ?? record?['label'];
    final rawSummary =
        p['summary'] ?? p['caption'] ?? p['subtitle'] ?? record?['summary'] ?? record?['caption'];
    return (
      title: (rawTitle is String && rawTitle.trim().isNotEmpty)
          ? previewLine(rawTitle, maxChars: 120)
          : '',
      summary: (rawSummary is String && rawSummary.trim().isNotEmpty)
          ? previewLine(rawSummary, maxChars: 220)
          : '',
    );
  }

  static ({String title, String summary, bool hasFullOutput}) summarizeTool(
    Object? name,
    Object? args, [
    Object? output,
    Map<String, dynamic>? preParsedOut,
    bool hasPreParsedOut = false,
    Object? presentation,
  ]) {
    final tool = (name?.toString().isNotEmpty == true) ? name.toString() : 'tool';
    final parsedOut = hasPreParsedOut ? preParsedOut : _tryParseJsonObject(output);
    final hasOutput = output is String ? output.isNotEmpty : output != null;
    final outStr = parsedOut != null
        ? ''
        : output is String
            ? output
            : (hasOutput ? _safeJsonPreview(output, 400) : '');
    final upstream = _extractUpstreamPresentation(presentation ?? parsedOut?['presentation']);
    final target = upstream.title.isNotEmpty ? '' : _extractToolTarget(tool, args, parsedOut);
    final title = upstream.title.isNotEmpty
        ? upstream.title
        : (target.isNotEmpty ? '$tool · $target' : tool);
    final summary = upstream.summary.isNotEmpty
        ? upstream.summary
        : _summarizeHumanToolOutput(tool, outStr, parsedOut);
    return (title: title, summary: summary, hasFullOutput: hasOutput);
  }

  static ({String? code, String message})? extractFailureInfo(
    Object? reason, [
    Map<String, dynamic> data = const <String, dynamic>{},
    _TurnFailureContext? context,
  ]) {
    ({String? code, String message})? base;
    if (reason is Map) {
      final kind = (reason['kind'] ?? reason['status'] ?? '').toString();
      if (kind == 'error') {
        final err = reason['error'] is Map ? reason['error'] as Map : reason;
        final code = err['code'] is String ? err['code'] as String : null;
        final msg = _formatErrorObject(err);
        base = (code: code, message: msg.isNotEmpty ? msg : '执行过程中发生未知错误');
      } else if (kind == 'aborted') {
        final inner = reason['reason'] is Map ? reason['reason'] as Map : null;
        if (inner != null &&
            inner['kind'] == 'hook' &&
            inner['reason'] == 'deepseek-account/signed-out') {
          return (code: 'ACCOUNT_SIGNED_OUT', message: 'DeepSeek 账号已退出登录，当前回复已中止。');
        }
        if (inner != null && inner['message'] != null) {
          return (
            code: inner['code']?.toString() ?? 'ABORTED',
            message: inner['message'].toString(),
          );
        }
        return null;
      } else if (kind == 'interrupted') {
        return (code: 'INTERRUPTED', message: 'DSH 进程在本轮回复完成前意外退出。');
      }
    }
    if (base == null && reason == 'error') {
      final err = data['error'];
      final code = (err is Map && err['code'] is String)
          ? err['code'] as String
          : (data['code'] is String ? data['code'] as String : null);
      final msg = _formatErrorObject(err ?? data);
      base = (code: code, message: msg.isNotEmpty ? msg : '执行过程中发生错误');
    }
    if (base == null && data['error'] != null) {
      final err = data['error'];
      final code = (err is Map && err['code'] is String)
          ? err['code'] as String
          : (data['code'] is String ? data['code'] as String : null);
      final msg = _formatErrorObject(err);
      base = (code: code, message: msg.isNotEmpty ? msg : err.toString());
    }
    if (base == null) return null;
    return _enrichFailureInfo(base, context);
  }

  static ({String? code, String message}) _enrichFailureInfo(
    ({String? code, String message}) fail,
    _TurnFailureContext? context,
  ) {
    if (context == null) return fail;
    final codeUpper = (fail.code ?? '').toUpperCase();
    final isOpaque = codeUpper.isEmpty || codeUpper == 'UNKNOWN' || codeUpper == 'INTERNAL_ERROR';
    final mentionsAttachment = RegExp(
      r'''attachmentid|attachment\b|reading ['"]attachment''',
      caseSensitive: false,
    ).hasMatch(fail.message);
    final extras = <String>[];
    if (context.malformedBlocks.isNotEmpty && (isOpaque || mentionsAttachment)) {
      final latest = context.malformedBlocks.last;
      final blockType = latest['blockType']?.toString() ?? 'unknown';
      final keys = (latest['blockKeys'] is List)
          ? (latest['blockKeys'] as List).map((e) => e.toString()).join(',')
          : '';
      final toolLabel = (latest['toolName']?.toString().isNotEmpty == true)
          ? latest['toolName'].toString()
          : (context.lastToolName.isNotEmpty ? context.lastToolName : 'tool');
      final reason = latest['reason']?.toString() ?? 'invalid_content_block';
      final hint = (reason == 'inline_provider_image_block_forbidden' ||
              reason == 'missing_image_attachment' ||
              reason == 'missing_attachment_id')
          ? '缺少 attachment.attachmentId'
          : reason;
      final diag = '检测到工具 $toolLabel 返回了异常内容块 {type:"$blockType", keys:[$keys]}（$hint）';
      if (!fail.message.contains(toolLabel) || !fail.message.contains('异常内容块')) {
        extras.add(diag);
      }
    } else if (mentionsAttachment && context.lastToolName.isNotEmpty) {
      final diag = '疑似工具 ${context.lastToolName} 返回了未入库的图像块（缺少 attachment.attachmentId）';
      if (!fail.message.contains(context.lastToolName)) extras.add(diag);
    } else if (isOpaque &&
        context.lastToolName.isNotEmpty &&
        !fail.message.contains(context.lastToolName)) {
      extras.add('最近调用工具: ${context.lastToolName}');
    }
    if (extras.isEmpty) return fail;
    return (code: fail.code, message: '${fail.message} · ${extras.join(' · ')}');
  }

  void cacheToolOutput(String sessionId, String callId, Map<String, dynamic> record) {
    if (sessionId.isEmpty || callId.isEmpty) return;
    final key = '$sessionId:$callId';
    final prevEntry = _toolOutputs.remove(key);
    if (prevEntry != null) {
      _toolOutputBytes -= prevEntry.bytes;
    }
    final prev = prevEntry?.record;
    final normalized = (prev != null &&
            record['output'] == null &&
            record['status'] == 'running' &&
            (prev['output'] != null || prev['status'] != 'running'))
        ? <String, dynamic>{
            ...prev,
            if (prev['args'] == null && record['args'] != null) 'args': record['args'],
          }
        : Map<String, dynamic>.from(record);
    var bytes = 256;
    final out = normalized['output'];
    if (out is String) {
      if (out.length > _maxSingleToolOutputChars) {
        normalized['output'] =
            '${out.substring(0, _maxSingleToolOutputChars)}\n…[已截断，原始长度 ${out.length} 字符]';
        normalized['truncated'] = true;
      }
      final finalOut = normalized['output'] as String;
      bytes = finalOut.length * 2 < 128 ? 128 : finalOut.length * 2;
    } else if (out != null) {
      var jsonLen = 512;
      try {
        final encoded = jsonEncode(out);
        jsonLen = encoded.length;
        if (jsonLen > _maxSingleToolOutputChars) {
          normalized['output'] =
              '${encoded.substring(0, _maxSingleToolOutputChars)}\n…[已截断，原始长度 $jsonLen 字符]';
          normalized['truncated'] = true;
          jsonLen = (normalized['output'] as String).length;
        }
      } catch (_) {}
      bytes = jsonLen * 2 < 256 ? 256 : jsonLen * 2;
    }
    final args = normalized['args'];
    if (args is String) {
      bytes += args.length * 2;
    } else if (args != null) {
      try {
        bytes += jsonEncode(args).length * 2;
      } catch (_) {
        bytes += 256;
      }
    }
    _toolOutputs[key] = (record: normalized, bytes: bytes);
    _toolOutputBytes += bytes;
    while ((_toolOutputs.length > maxCachedToolOutputs || _toolOutputBytes > maxCacheBytes) &&
        _toolOutputs.length > 1) {
      final oldestKey = _toolOutputs.keys.first;
      final oldest = _toolOutputs.remove(oldestKey);
      if (oldest != null) _toolOutputBytes -= oldest.bytes;
    }
  }

  Map<String, dynamic>? getToolOutput(String sessionId, String callId) {
    final key = '$sessionId:$callId';
    final hit = _toolOutputs.remove(key);
    if (hit == null) return null;
    _toolOutputs[key] = hit;
    return hit.record;
  }

  /// Normalize raw DSH session records/events into GrassBag `NormalizedTurn` JSON maps.
  List<Map<String, dynamic>> normalizeEvents(
    String sessionId,
    List<dynamic> rawEvents, {
    bool incremental = false,
    String? activeTurnId,
    bool isSteer = false,
    void Function(String)? onOpeningTurn,
  }) {
    final turns = <Map<String, dynamic>>[];
    final confirmedUserIds = incremental ? null : <String>{};
    Map<String, dynamic>? current;
    final toolIndex = <String, Map<String, dynamic>>{};
    final toolStartTimes = <String, int>{};
    final inboxTracker = incremental ? null : VanillaInboxTracker();
    final turnDiagnostics = Expando<_TurnFailureContext>();
    _TurnFailureContext getTurnDiag(Map<String, dynamic> turn) {
      var d = turnDiagnostics[turn];
      if (d == null) {
        d = _TurnFailureContext();
        turnDiagnostics[turn] = d;
      }
      return d;
    }

    _TurnFailureContext mergedFailureContext(Map<String, dynamic> turn) {
      final local = getTurnDiag(turn);
      final live = incremental && sessionId.isNotEmpty ? _sessionFailureContexts[sessionId] : null;
      final out = _TurnFailureContext();
      out.lastToolName = local.lastToolName.isNotEmpty ? local.lastToolName : (live?.lastToolName ?? '');
      out.malformedBlocks.addAll(
        local.malformedBlocks.isNotEmpty ? local.malformedBlocks : (live?.malformedBlocks ?? const []),
      );
      return out;
    }

    void promoteIntermediateProse(Map<String, dynamic> turn, int seq) {
      final text = turn['assistantText'] as String? ?? '';
      final trimmed = text.trim();
      if (trimmed.isEmpty) return;
      final steps = turn['steps'] as List<Map<String, dynamic>>;
      steps.add({
        'kind': 'reasoning',
        'role': 'prose',
        'id': 'narration-$seq-${steps.length}',
        'text': trimmed,
        'collapsedPreview': previewLine(trimmed),
      });
      turn['assistantText'] = '';
    }

    void restoreFallbackNarration(Map<String, dynamic> turn) {
      if (turn['status'] == 'streaming') return;
      final text = turn['assistantText'] as String? ?? '';
      if (text.trim().isNotEmpty) return;
      final steps = turn['steps'] as List<Map<String, dynamic>>;
      for (var idx = steps.length - 1; idx >= 0; idx--) {
        final s = steps[idx];
        final id = s['id']?.toString() ?? '';
        final stepText = s['text']?.toString() ?? '';
        if (s['kind'] == 'reasoning' &&
            (s['role'] == 'prose' || id.startsWith('narration-')) &&
            stepText.isNotEmpty) {
          turn['assistantText'] = stepText;
          steps.removeAt(idx);
          return;
        }
      }
    }

    Map<String, dynamic> ensureTurn(String? seedId, int seq) {
      if (current == null) {
        final resolvedId = (incremental && activeTurnId != null && activeTurnId.isNotEmpty)
            ? activeTurnId
            : ((seedId != null && seedId.isNotEmpty) ? seedId : 'turn-${turns.length + 1}');
        current = <String, dynamic>{
          'turnId': resolvedId,
          'seqStart': seq,
          'seqEnd': seq,
          'status': incremental ? 'streaming' : 'completed',
          'steps': <Map<String, dynamic>>[],
          'assistantText': '',
          'deliverables': <dynamic>[],
        };
        turns.add(current!);
      }
      final prevEnd = (current!['seqEnd'] as num?)?.toInt() ?? 0;
      if (seq > prevEnd) current!['seqEnd'] = seq;
      return current!;
    }

    for (var i = 0; i < rawEvents.length; i++) {
      final rawEntry = rawEvents[i];
      if (rawEntry is! Map) continue;
      final entryMap = _asStringMap(rawEntry);
      final ev = (entryMap['type'] == 'event' && entryMap['event'] is Map)
          ? _asStringMap(entryMap['event'] as Map)
          : entryMap;
      if (ev['surfaceOp'] != null && ev['surfaceOp'] != 'append') {
        final targetTurn = current ?? (turns.isNotEmpty ? turns.last : null);
        final targetSteps = targetTurn?['steps'];
        if (targetSteps is List<Map<String, dynamic>>) {
          final hasCompaction = targetSteps.any(
            (s) => s['kind'] == 'notice' && s['level'] == 'compaction',
          );
          if (!hasCompaction) {
            targetSteps.add({
              'kind': 'notice',
              'level': 'compaction',
              'text': '已精简早期对话上下文以释放窗口空间',
            });
          }
        }
        continue;
      }
      final type = (ev['type'] ?? ev['kind'] ?? '').toString();
      final seq = (ev['seq'] is num) ? (ev['seq'] as num).toInt() : i;
      final rawData = ev['data'] ?? ev['payload'] ?? ev;
      final data = rawData is Map ? _asStringMap(rawData) : ev;

      if (type == 'agent/inbox/spliced') {
        inboxTracker?.applyEvent(ev);
        continue;
      }

      if (type == 'user/message' ||
          type == 'user_message' ||
          (type == 'message' && data['role'] == 'user')) {
        final msg = data['message'] is Map ? _asStringMap(data['message'] as Map) : data;
        final text = _extractText(msg);
        final contentList = msg['content'] is List ? msg['content'] as List : const <dynamic>[];
        final contentAttachments = <Map<String, dynamic>>[];
        for (final b in contentList) {
          if (b is Map && (b['type'] == 'image' || b['type'] == 'file')) {
            final att = <String, dynamic>{'type': b['type']};
            if (b['attachment'] is Map) {
              att.addAll(_asStringMap(b['attachment'] as Map));
            }
            if (b['name'] != null) att['name'] = b['name'];
            if (b['mediaType'] != null) att['mimeType'] = b['mediaType'];
            if (b['mimeType'] != null) att['mimeType'] = b['mimeType'];
            if (b['data'] is String && (b['data'] as String).isNotEmpty) {
              att['data'] = b['data'];
            }
            if (b['base64'] is String && (b['base64'] as String).isNotEmpty) {
              att['base64'] = b['base64'];
            }
            if (b['url'] is String && (b['url'] as String).isNotEmpty) {
              att['url'] = b['url'];
            }
            if (b['uri'] is String && (b['uri'] as String).isNotEmpty) {
              att['uri'] = b['uri'];
            }
            if (b['image'] is String && (b['image'] as String).isNotEmpty) {
              att['data'] = b['image'];
            }
            if (b['source'] is Map) {
              final src = b['source'] as Map;
              if (src['data'] is String && (src['data'] as String).isNotEmpty) {
                att['data'] = src['data'];
              }
              if (src['media_type'] != null) {
                att['mimeType'] ??= src['media_type'];
              }
            }
            contentAttachments.add(att);
          }
        }
        final rawAtts =
            msg['attachments'] ?? msg['submittedAttachments'] ?? data['submittedAttachments'];
        final mergedAttachments = (rawAtts is List && rawAtts.isNotEmpty)
            ? rawAtts
            : contentAttachments;
        if (!_isHumanUserMessage(msg, data, text) && mergedAttachments.isEmpty) {
          continue;
        }
        final msgId = (msg['id'] ?? ev['id'])?.toString() ?? '';
        if (msgId.isNotEmpty && confirmedUserIds?.add(msgId) == false) continue;
        final canReuse = current != null &&
            current!['userMessage'] == null &&
            (current!['steps'] as List).isEmpty &&
            (current!['assistantText'] as String).isEmpty;
        final wasOpenStreamingTurn = current != null && current!['status'] == 'streaming';
        final claimedNextStep = !incremental &&
            inboxTracker != null &&
            msgId.isNotEmpty &&
            inboxTracker.consumeClaimedNextStep(msgId);
        final midTurnSteer = incremental
            ? isSteer
            : (!canReuse && (wasOpenStreamingTurn || claimedNextStep));
        if (!canReuse) {
          if (current != null && current!['status'] == 'streaming' && !incremental) {
            current!['status'] = 'completed';
            restoreFallbackNarration(current!);
          }
          current = null;
        }
        final canonicalSeed = midTurnSteer
            ? (ev['turnId']?.toString() ?? (msgId.isNotEmpty ? 'steer-$msgId' : 'steer-$seq'))
            : ((ev['turnId'] ?? ev['id'])?.toString() ?? 'turn-$seq');
        final turn = ensureTurn(canonicalSeed, seq);
        if (midTurnSteer) {
          turn['isSteer'] = true;
        }
        final hydrated = _extractReferencesAndCleanText(
          text,
          msg['references'] is List ? msg['references'] as List : const <dynamic>[],
        );
        turn['userMessage'] = {
          'id': msgId.isNotEmpty ? msgId : 'msg-$seq',
          'text': hydrated.cleanText,
          'attachments': mergedAttachments,
          'references': hydrated.references,
          'maskedRanges': detectSecretRanges(hydrated.cleanText),
          'createdAt': (ev['time'] is num)
              ? (ev['time'] as num).toInt()
              : DateTime.now().millisecondsSinceEpoch,
        };
        if (!canReuse && !incremental) {
          turn['status'] = (midTurnSteer && wasOpenStreamingTurn) ? 'streaming' : 'completed';
        }
        continue;
      }

      if (type == 'turn/start' || type == 'turn_start') {
        if (current != null && current!['status'] == 'streaming') {
          current!['status'] = 'completed';
          restoreFallbackNarration(current!);
        }
        if (current != null &&
            ((current!['assistantText'] as String).isNotEmpty ||
                (current!['steps'] as List).isNotEmpty ||
                current!['userMessage'] != null)) {
          current = null;
        }
        final seed = data['turnId']?.toString() ??
            (data['turn'] != null ? 'turn-${data['turn']}' : ev['id']?.toString());
        final turn = ensureTurn(seed, seq);
        turn['status'] = 'streaming';
        continue;
      }

      if (type == 'tool/call' || type == 'tool_call') {
        final turn = ensureTurn(ev['turnId']?.toString(), seq);
        promoteIntermediateProse(turn, seq);
        final steps = turn['steps'] as List<Map<String, dynamic>>;
        final callId =
            (data['callId'] ?? data['id'] ?? 'call-$seq-${steps.length}').toString();
        Object? parsedArgs = data['arguments'] ?? data['input'] ?? const <String, dynamic>{};
        if (parsedArgs is String) {
          try {
            parsedArgs = jsonDecode(parsedArgs);
          } catch (_) {}
        }
        final toolName = (data['name'] ?? 'tool').toString();
        getTurnDiag(turn).lastToolName = toolName;
        if (incremental && sessionId.isNotEmpty) {
          _ensureFailureContext(sessionId).lastToolName = toolName;
        }
        final sum = summarizeTool(toolName, parsedArgs, null, null, false, data['presentation']);
        final subSid = _extractSubagentSessionId(toolName, data, parsedArgs, null);
        if (ev['time'] is num && !toolStartTimes.containsKey(callId)) {
          toolStartTimes[callId] = (ev['time'] as num).toInt();
        }
        if (!toolIndex.containsKey(callId)) {
          final step = <String, dynamic>{
            'kind': 'tool',
            'callId': callId,
            'name': toolName,
            'title': sum.title,
            'status': 'running',
            'summary': sum.summary,
            'hasFullOutput': false,
            if (subSid.isNotEmpty) 'subagentSessionId': subSid,
          };
          steps.add(step);
          toolIndex[callId] = step;
        } else if (subSid.isNotEmpty && toolIndex[callId]!['subagentSessionId'] == null) {
          toolIndex[callId]!['subagentSessionId'] = subSid;
        }
        cacheToolOutput(sessionId, callId, {
          'callId': callId,
          'name': toolName,
          'args': parsedArgs,
          'output': null,
          'status': 'running',
        });
        continue;
      }

      if (type == 'assistant/message' ||
          type == 'assistant_message' ||
          (type == 'message' && data['role'] == 'assistant')) {
        final turn = ensureTurn(ev['turnId']?.toString(), seq);
        final steps = turn['steps'] as List<Map<String, dynamic>>;
        final msg = data['message'] is Map ? _asStringMap(data['message'] as Map) : data;
        final msgId = (msg['id'] ?? data['messageId'] ?? ev['id'])?.toString().trim();
        if (msgId != null && msgId.isNotEmpty) {
          turn['assistantMessageId'] = msgId;
        }
        final blocks = msg['content'] is List
            ? msg['content'] as List
            : (data['content'] is List ? data['content'] as List : null);
        if (blocks != null) {
          for (final rawB in blocks) {
            if (rawB is! Map) continue;
            final b = _asStringMap(rawB);
            final bType = b['type']?.toString() ?? '';
            if (bType == 'reasoning' || bType == 'thinking') {
              final rText = (b['text'] ?? b['thinking'] ?? '').toString();
              if (rText.isNotEmpty) {
                promoteIntermediateProse(turn, seq);
                steps.add({
                  'kind': 'reasoning',
                  'id': (b['id'] ?? 'reason-$seq-${steps.length}').toString(),
                  'text': rText,
                  'collapsedPreview': previewLine(rText),
                });
              }
            } else if (bType == 'tool-call' || bType == 'tool_use' || bType == 'toolCall') {
              promoteIntermediateProse(turn, seq);
              final callId =
                  (b['id'] ?? b['callId'] ?? 'call-$seq-${steps.length}').toString();
              Object? bArgs = b['arguments'] ?? b['input'] ?? const <String, dynamic>{};
              if (bArgs is String) {
                try {
                  bArgs = jsonDecode(bArgs);
                } catch (_) {}
              }
              final bToolName = (b['name'] ?? 'tool').toString();
              getTurnDiag(turn).lastToolName = bToolName;
              if (incremental && sessionId.isNotEmpty) {
                _ensureFailureContext(sessionId).lastToolName = bToolName;
              }
              final sum = summarizeTool(bToolName, bArgs, null, null, false, b['presentation']);
              final bSubSid = _extractSubagentSessionId(bToolName, b, bArgs, null);
              if (ev['time'] is num && !toolStartTimes.containsKey(callId)) {
                toolStartTimes[callId] = (ev['time'] as num).toInt();
              }
              if (!toolIndex.containsKey(callId)) {
                final step = <String, dynamic>{
                  'kind': 'tool',
                  'callId': callId,
                  'name': (b['name'] ?? 'tool').toString(),
                  'title': sum.title,
                  'status': 'running',
                  'summary': sum.summary,
                  'hasFullOutput': false,
                  if (bSubSid.isNotEmpty) 'subagentSessionId': bSubSid,
                };
                steps.add(step);
                toolIndex[callId] = step;
              } else if (bSubSid.isNotEmpty && toolIndex[callId]!['subagentSessionId'] == null) {
                toolIndex[callId]!['subagentSessionId'] = bSubSid;
              }
              final existingCached = getToolOutput(sessionId, callId);
              if (existingCached == null ||
                  (existingCached['output'] == null && existingCached['status'] == 'running')) {
                cacheToolOutput(sessionId, callId, {
                  'callId': callId,
                  'name': (b['name'] ?? 'tool').toString(),
                  'args': bArgs,
                  'output': existingCached?['output'],
                  'status': existingCached?['status'] ?? 'running',
                });
              }
            } else if (bType == 'text') {
              final chunk = (b['text'] ?? '').toString();
              if (chunk.isNotEmpty) {
                final curText = turn['assistantText'] as String;
                if (curText.isNotEmpty && !curText.endsWith('\n') && !chunk.startsWith('\n')) {
                  turn['assistantText'] = '$curText\n\n$chunk';
                } else {
                  turn['assistantText'] = '$curText$chunk';
                }
              }
            }
          }
        } else {
          final t = _extractText(msg);
          if (t.isNotEmpty) {
            final curText = turn['assistantText'] as String;
            if (curText.isNotEmpty && !curText.endsWith('\n') && !t.startsWith('\n')) {
              turn['assistantText'] = '$curText\n\n$t';
            } else {
              turn['assistantText'] = '$curText$t';
            }
          }
        }
        final rawUsage = data['usage'] ?? msg['usage'];
        if (rawUsage is Map) {
          _accumulateUsage(turn, _asStringMap(rawUsage));
        }
        continue;
      }

      if (type == 'tool/result' ||
          type == 'tool_result' ||
          (type == 'message' && data['role'] == 'tool')) {
        final turn = ensureTurn(ev['turnId']?.toString(), seq);
        final steps = turn['steps'] as List<Map<String, dynamic>>;
        final msg = data['message'] is Map ? _asStringMap(data['message'] as Map) : data;
        final msgSource = msg['source'] is Map ? msg['source'] as Map : null;
        final callId = (msg['toolCallId'] ??
                msg['callId'] ??
                msgSource?['callId'] ??
                data['callId'] ??
                data['toolCallId'] ??
                msg['id'] ??
                'call-$seq')
            .toString();
        final rawOut = msg['content'] ?? data['output'] ?? data['result'] ?? data['content'] ?? '';
        final output = rawOut is List ? _extractText({'content': rawOut}) : rawOut;
        final toolImages = _extractToolImageAttachments(rawOut);
        final parsedOut = _tryParseJsonObject(output);
        final rawErr = data['error'];
        final hasTruthyErr = rawErr != null && rawErr != false && !(rawErr is String && rawErr.trim().isEmpty);
        final isError = hasTruthyErr ||
            msg['isError'] == true ||
            data['isError'] == true ||
            parsedOut?['ok'] == false ||
            parsedOut?['blocked'] == true;
        final prev = getToolOutput(sessionId, callId);
        final existing = toolIndex[callId];
        final toolName = existing?['name']?.toString() ??
            prev?['name']?.toString() ??
            (msg['name'] ?? data['name'] ?? 'tool').toString();
        final effectiveArgs = prev?['args'] ?? data['arguments'] ?? const <String, dynamic>{};
        final diag = getTurnDiag(turn);
        diag.lastToolName = toolName;
        if (incremental && sessionId.isNotEmpty) {
          _ensureFailureContext(sessionId).lastToolName = toolName;
        }
        if (rawOut is List) {
          final malformed = _findMalformedContentBlocks(rawOut);
          for (final bad in malformed) {
            final entry = <String, dynamic>{...bad, 'toolName': toolName};
            diag.malformedBlocks.add(entry);
            if (incremental && sessionId.isNotEmpty) {
              _ensureFailureContext(sessionId).malformedBlocks.add(entry);
            }
          }
        }
        final sum = summarizeTool(
          toolName,
          effectiveArgs,
          output,
          parsedOut,
          true,
          data['presentation'] ?? msg['presentation'],
        );
        final effectiveHasFull =
            sum.hasFullOutput || (isError && output.toString().trim().isNotEmpty);
        final resSubSid = _extractSubagentSessionId(toolName, data, effectiveArgs, parsedOut);
        if (existing != null) {
          existing['status'] = isError ? 'error' : 'ok';
          final canUpgradeTitle = sum.title.isNotEmpty &&
              sum.title != toolName &&
              (existing['title'] == null ||
                  existing['title'] == toolName ||
                  (toolName.toLowerCase().startsWith('phone_') && sum.title != existing['title']));
          if (canUpgradeTitle) {
            existing['title'] = sum.title;
          }
          if (sum.summary.isNotEmpty) existing['summary'] = sum.summary;
          existing['hasFullOutput'] = effectiveHasFull;
          final startedAt = toolStartTimes[callId];
          final inferredDur = data['durationMs'] is num
              ? data['durationMs']
              : (ev['time'] is num && startedAt != null && (ev['time'] as num).toInt() >= startedAt
                  ? (ev['time'] as num).toInt() - startedAt
                  : null);
          if (inferredDur is num) existing['durationMs'] = inferredDur;
          if (resSubSid.isNotEmpty) {
            existing['subagentSessionId'] = resSubSid;
          }
          if (toolImages.isNotEmpty) {
            existing['images'] = toolImages;
          }
        } else {
          final startedAt = toolStartTimes[callId];
          final inferredDur = data['durationMs'] is num
              ? data['durationMs']
              : (ev['time'] is num && startedAt != null && (ev['time'] as num).toInt() >= startedAt
                  ? (ev['time'] as num).toInt() - startedAt
                  : null);
          final step = <String, dynamic>{
            'kind': 'tool',
            'callId': callId,
            'name': toolName,
            'title': sum.title,
            'status': isError ? 'error' : 'ok',
            'summary': sum.summary,
            'hasFullOutput': effectiveHasFull,
            if (inferredDur is num) 'durationMs': inferredDur,
            if (resSubSid.isNotEmpty) 'subagentSessionId': resSubSid,
            if (toolImages.isNotEmpty) 'images': toolImages,
          };
          steps.add(step);
          toolIndex[callId] = step;
        }
        cacheToolOutput(sessionId, callId, {
          'callId': callId,
          'name': toolName,
          'args': effectiveArgs,
          'output': (isError && (output == null || output.toString().isEmpty) && data['error'] != null)
              ? _formatErrorObject(data['error'])
              : output,
          if (toolImages.isNotEmpty) 'images': toolImages,
          if (data['meta'] != null) 'meta': data['meta'],
          'status': isError ? 'error' : 'ok',
        });
        continue;
      }

      if (type == 'error' ||
          type == 'turn/error' ||
          type == 'step/error' ||
          type == 'assistant/error') {
        final turn = ensureTurn(ev['turnId']?.toString(), seq);
        final fail = extractFailureInfo('error', data, mergedFailureContext(turn));
        if (fail != null) {
          turn['status'] = 'error';
          turn['errorMessage'] = fail.message;
          if (fail.code != null) turn['errorCode'] = fail.code;
          (turn['steps'] as List<Map<String, dynamic>>).add({
            'kind': 'notice',
            'level': 'error',
            'text': fail.code != null ? '[${fail.code}] ${fail.message}' : fail.message,
          });
        }
        continue;
      }

      if (type == 'turn/end' || type == 'turn_end') {
        final turn = ensureTurn(data['turnId']?.toString(), seq);
        final rawReason = data['reason'];
        final reason = rawReason is Map
            ? (rawReason['kind'] ?? rawReason['status'])?.toString()
            : (rawReason ?? data['status'])?.toString();
        final fail = extractFailureInfo(rawReason, data, mergedFailureContext(turn));
        final rawTurnErr = data['error'];
        final hasTruthyTurnErr = rawTurnErr != null &&
            rawTurnErr != false &&
            !(rawTurnErr is String && rawTurnErr.trim().isEmpty);
        turn['status'] = (reason == 'cancelled' || (reason == 'aborted' && fail == null))
            ? 'cancelled'
            : (reason == 'error' ||
                    reason == 'interrupted' ||
                    fail != null ||
                    hasTruthyTurnErr)
                ? 'error'
                : 'completed';
        if (fail != null) {
          turn['errorMessage'] = fail.message;
          if (fail.code != null) turn['errorCode'] = fail.code;
          final noticeText =
              fail.code != null ? '[${fail.code}] ${fail.message}' : fail.message;
          final steps = turn['steps'] as List<Map<String, dynamic>>;
          final exists = steps.any(
            (s) => s['kind'] == 'notice' && s['level'] == 'error' && s['text'] == noticeText,
          );
          if (!exists) {
            steps.add({'kind': 'notice', 'level': 'error', 'text': noticeText});
          }
        }
        if (data['usage'] is Map) {
          final u = _asStringMap(data['usage'] as Map);
          final prevUsage = turn['usage'] is Map ? _asStringMap(turn['usage'] as Map) : null;
          final nextDur = u['durationMs'] != null
              ? _numInt(u['durationMs'])
              : (prevUsage?['durationMs'] is num ? (prevUsage!['durationMs'] as num).toInt() : null);
          turn['usage'] = {
            'inputTokens': _numInt(u['uncachedInputTokens'] ?? u['inputTokens'] ?? u['promptTokens']),
            'outputTokens': _numInt(u['outputTokens'] ?? u['completionTokens']),
            if (u['cacheReadTokens'] != null) 'cacheReadTokens': _numInt(u['cacheReadTokens']),
            if (u['cacheWriteTokens'] != null) 'cacheWriteTokens': _numInt(u['cacheWriteTokens']),
            if (nextDur != null) 'durationMs': nextDur,
          };
        }
        if (data['deliverables'] is List) {
          turn['deliverables'] = data['deliverables'];
        }
        restoreFallbackNarration(turn);
        current = null;
        continue;
      }
    }

    for (final t in turns) {
      restoreFallbackNarration(t);
    }

    bool visible(Map<String, dynamic> t) =>
        t['userMessage'] != null ||
        (t['steps'] as List).isNotEmpty ||
        (t['assistantText'] as String).trim().isNotEmpty ||
        (t['errorMessage']?.toString().isNotEmpty == true);
    // The follow cursor may land after turn/start but before user/message.
    // Keep its routing identity without displaying a blank turn.
    final tail = current;
    if (!incremental && tail != null && tail['status'] == 'streaming' && !visible(tail)) {
      onOpeningTurn?.call(tail['turnId'] as String);
    }
    return turns.where(visible).toList(growable: false);
  }

  Map<String, dynamic> observeStreamChunk(String sessionId, Map<String, dynamic> chunk) {
    final now = DateTime.now().millisecondsSinceEpoch;
    var stat = _turnStats[sessionId];
    final ctype = chunk['type']?.toString() ?? '';
    if (stat == null || ctype == 'turn/start') {
      stat = _SessionStreamStat(startedAt: now);
      _turnStats[sessionId] = stat;
    } else if (ctype == 'step/start') {
      stat.activeDecodeMs = 0;
      stat.lastDecodeAt = 0;
      stat.estTokens = 0.0;
      stat.target = null;
      if (stat.phase == 'tool') stat.phase = 'thinking';
    }
    String extractText() {
      if (chunk['texts'] is List) {
        final buf = StringBuffer();
        for (final s in chunk['texts'] as List) {
          if (s != null) buf.write(s.toString());
        }
        return buf.toString();
      }
      return (chunk['text'] ?? chunk['delta'] ?? '').toString();
    }

    double estimateTokens(String text) {
      if (text.isEmpty) return 0.0;
      var cjk = 0;
      var other = 0;
      for (var i = 0; i < text.length; i++) {
        if (text.codeUnitAt(i) >= 0x2E80) {
          cjk += 1;
        } else {
          other += 1;
        }
      }
      return cjk / 1.5 + other / 3.8;
    }

    void recordDecode(String text) {
      final tok = estimateTokens(text);
      if (tok <= 0) return;
      if (stat!.lastDecodeAt > 0) {
        final dt = now - stat.lastDecodeAt;
        if (dt > 0 && dt <= 1500) {
          stat.activeDecodeMs += dt > 600 ? 600 : dt;
        }
      }
      stat.lastDecodeAt = now;
      stat.estTokens += tok;
    }

    final kind = chunk['kind']?.toString() ?? '';
    if (ctype == 'reasoning-delta' || ctype == 'reasoning-chunks' || kind == 'reasoning') {
      if (stat.phase == 'tool') {
        stat.activeDecodeMs = 0;
        stat.lastDecodeAt = 0;
        stat.estTokens = 0.0;
        stat.target = null;
      }
      stat.phase = 'thinking';
      recordDecode(extractText());
    } else if (ctype == 'text-delta' || ctype == 'text-chunks' || kind == 'text') {
      if (stat.phase == 'tool') {
        stat.activeDecodeMs = 0;
        stat.lastDecodeAt = 0;
        stat.estTokens = 0.0;
        stat.target = null;
      }
      stat.phase = 'streaming';
      recordDecode(extractText());
    } else if (ctype == 'tool-call-delta' || ctype == 'tool-call-chunks' || kind == 'tool-call') {
      stat.phase = 'tool';
      stat.lastDecodeAt = 0;
      if (chunk['name'] != null) stat.target = chunk['name'].toString();
    }
    final elapsedMs = (now - stat.startedAt).clamp(1, 1 << 30);
    final tps = (stat.phase != 'tool' && stat.activeDecodeMs >= 200 && stat.estTokens >= 1.0)
        ? ((stat.estTokens * 10000) / stat.activeDecodeMs).round() / 10.0
        : null;
    return {
      'phase': stat.phase,
      if (stat.target != null) 'target': stat.target,
      if (tps != null) 'tps': tps,
      'elapsedMs': elapsedMs,
    };
  }

  /// Extract enriched failure info using the live session's recorded tool/contract context
  /// BEFORE `clearSessionStat` wipes `_sessionFailureContexts`.
  ({String? code, String message})? extractFailureForSession(
    String sessionId,
    Object? reason, [
    Map<String, dynamic> data = const <String, dynamic>{},
  ]) {
    final ctx = _sessionFailureContexts[sessionId];
    return extractFailureInfo(reason, data, ctx);
  }

  void clearSessionStat(String sessionId) {
    _turnStats.remove(sessionId);
    _sessionFailureContexts.remove(sessionId);
  }

  void purgeSession(String sessionId) {
    if (sessionId.isEmpty) return;
    clearSessionStat(sessionId);
    final prefix = '$sessionId:';
    final staleKeys = _toolOutputs.keys.where((k) => k.startsWith(prefix)).toList(growable: false);
    for (final k in staleKeys) {
      final removed = _toolOutputs.remove(k);
      if (removed != null) {
        _toolOutputBytes = (_toolOutputBytes - removed.bytes).clamp(0, maxCacheBytes * 4);
      }
    }
  }

  static List<Map<String, dynamic>> _extractToolImageAttachments(Object? rawOut) {
    if (rawOut is! List) return const <Map<String, dynamic>>[];
    final out = <Map<String, dynamic>>[];
    for (final raw in rawOut) {
      if (raw is! Map) continue;
      final b = _asStringMap(raw);
      if (b['type'] != 'image') continue;
      final att = b['attachment'] is Map ? _asStringMap(b['attachment'] as Map) : null;
      final attId = (att?['attachmentId'] ?? b['attachmentId'])?.toString().trim() ?? '';
      if (attId.isEmpty) continue;
      out.add({
        'type': 'image',
        'attachmentId': attId,
        'mediaType': (att?['mediaType'] ?? b['mediaType'] ?? b['mimeType'] ?? 'image/jpeg').toString(),
        if (att?['bytes'] is num && (att!['bytes'] as num) > 0) 'bytes': (att['bytes'] as num).toInt(),
        if (att?['width'] is num && (att!['width'] as num) > 0) 'width': (att['width'] as num).toInt(),
        if (att?['height'] is num && (att!['height'] as num) > 0) 'height': (att['height'] as num).toInt(),
        if (att?['name'] is String && (att!['name'] as String).isNotEmpty) 'name': att['name'],
      });
    }
    return out;
  }

  static String _extractSubagentSessionId(
    String toolName,
    Map<String, dynamic> data,
    Object? args,
    Map<String, dynamic>? parsedOut,
  ) {
    final direct = data['subagentSessionId'] ??
        data['childSessionId'] ??
        parsedOut?['subagentSessionId'] ??
        parsedOut?['childSessionId'] ??
        parsedOut?['conversationId'];
    if (direct is String && direct.trim().isNotEmpty) return direct.trim();
    final n = toolName.toLowerCase();
    if (n.contains('subagent') || n == 'task' || n == 'delegate' || n == 'send_message') {
      final a = args is Map ? args : const <dynamic, dynamic>{};
      final cand = a['subagentSessionId'] ??
          a['sessionId'] ??
          a['conversationId'] ??
          a['recipient'] ??
          parsedOut?['sessionId'] ??
          parsedOut?['agentId'];
      if (cand is String && cand.trim().isNotEmpty) return cand.trim();
    }
    return '';
  }

  static void _accumulateUsage(Map<String, dynamic> turn, Map<String, dynamic> msgUsage) {
    final prev = turn['usage'] is Map ? _asStringMap(turn['usage'] as Map) : null;
    final stepIn = _numInt(
      msgUsage['uncachedInputTokens'] ?? msgUsage['inputTokens'] ?? msgUsage['promptTokens'],
    );
    final stepOut = _numInt(msgUsage['outputTokens'] ?? msgUsage['completionTokens']);
    final stepCacheRead = _numInt(msgUsage['cacheReadTokens']);
    final stepCacheWrite = _numInt(msgUsage['cacheWriteTokens']);
    final stepDur = _numInt(msgUsage['durationMs']);
    turn['usage'] = {
      'inputTokens': _numInt(prev?['inputTokens']) + stepIn,
      'outputTokens': _numInt(prev?['outputTokens']) + stepOut,
      if (prev?['cacheReadTokens'] != null || msgUsage['cacheReadTokens'] != null)
        'cacheReadTokens': _numInt(prev?['cacheReadTokens']) + stepCacheRead,
      if (prev?['cacheWriteTokens'] != null || msgUsage['cacheWriteTokens'] != null)
        'cacheWriteTokens': _numInt(prev?['cacheWriteTokens']) + stepCacheWrite,
      if (prev?['durationMs'] != null || msgUsage['durationMs'] != null)
        'durationMs': _numInt(prev?['durationMs']) + stepDur,
    };
  }

  static int _numInt(Object? v) => v is num ? v.toInt() : 0;

  static Map<String, dynamic> _asStringMap(Map raw) {
    if (raw is Map<String, dynamic>) return raw;
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  static bool _isHumanUserMessage(
    Map<String, dynamic> msg,
    Map<String, dynamic> data,
    String text,
  ) {
    final source = msg['source'] ?? data['source'];
    if (source is Map) {
      final kind = source['kind']?.toString() ?? '';
      return kind == 'user' || kind == 'retry';
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('<system-reminder>') ||
        trimmed.startsWith('<openviking-context') ||
        trimmed.startsWith('Time sampled while preparing turn')) {
      return false;
    }
    return true;
  }

  static ({String cleanText, List<Map<String, dynamic>> references}) _extractReferencesAndCleanText(
    String rawText,
    List<dynamic> explicitRefs,
  ) {
    final refs = <Map<String, dynamic>>[];
    final seen = <String>{};
    void addRef(Object? r) {
      if (r is! Map) return;
      final kind = (r['kind'] ?? 'file').toString();
      final path = (r['path'] ?? r['id'] ?? r['value'] ?? '').toString().trim();
      if (path.isEmpty) return;
      final key = '$kind:$path';
      if (!seen.add(key)) return;
      final segs = path.split('/').where((s) => s.isNotEmpty).toList();
      refs.add({
        'kind': kind,
        'path': path,
        'label': (r['label'] ?? (segs.isNotEmpty ? segs.last : path)).toString(),
      });
    }

    for (final r in explicitRefs) {
      addRef(r);
    }

    final lines = rawText.replaceAll('\r\n', '\n').split('\n');
    var startIdx = 0;
    final fileRe = RegExp(r'^\[引用文件:\s*(.+?)\]$');
    final folderRe = RegExp(r'^\[引用目录:\s*(.+?)\]$');
    final sessRe = RegExp(r'^\[引用会话:\s*(.+?)\s*\(([^)]+)\)\]$');
    final vFileRe = RegExp(r'^@file:(.+)$');
    final vSessRe = RegExp(r'^@session:(\S+)$');

    while (startIdx < lines.length) {
      final trimmed = lines[startIdx].trim();
      if (trimmed.isEmpty) {
        if (startIdx > 0) {
          startIdx++;
          continue;
        }
        break;
      }
      final fm = fileRe.firstMatch(trimmed);
      if (fm != null) {
        final p = fm.group(1)!.trim();
        addRef({'kind': 'file', 'path': p});
        startIdx++;
        continue;
      }
      final dm = folderRe.firstMatch(trimmed);
      if (dm != null) {
        final p = dm.group(1)!.trim();
        final segs = p.replaceAll(RegExp(r'/+$'), '').split('/').where((s) => s.isNotEmpty).toList();
        addRef({
          'kind': 'folder',
          'path': p,
          if (segs.isNotEmpty) 'label': '${segs.last}/',
        });
        startIdx++;
        continue;
      }
      final sm = sessRe.firstMatch(trimmed);
      if (sm != null) {
        addRef({'kind': 'session', 'path': sm.group(2)!.trim(), 'label': sm.group(1)!.trim()});
        startIdx++;
        continue;
      }
      final vfm = vFileRe.firstMatch(trimmed);
      if (vfm != null) {
        final p = vfm.group(1)!.trim();
        addRef({'kind': 'file', 'path': p});
        startIdx++;
        continue;
      }
      final vsm = vSessRe.firstMatch(trimmed);
      if (vsm != null) {
        final sid = vsm.group(1)!.trim();
        addRef({'kind': 'session', 'path': sid, 'label': sid});
        startIdx++;
        continue;
      }
      break;
    }
    final cleanText = startIdx > 0 ? lines.sublist(startIdx).join('\n').trimLeft() : rawText;
    return (cleanText: cleanText, references: refs);
  }

  static String _extractText(Object? data) {
    if (data is String) return data;
    if (data is Map) {
      if (data['text'] is String) return data['text'] as String;
      if (data['content'] is String) return data['content'] as String;
      if (data['content'] is List) {
        final buf = StringBuffer();
        for (final b in data['content'] as List) {
          if (b is Map && b['type'] == 'text' && b['text'] is String) {
            final part = b['text'] as String;
            if (part.isEmpty) continue;
            final cur = buf.toString();
            if (cur.isNotEmpty && !cur.endsWith('\n') && !part.startsWith('\n')) {
              buf.write('\n');
            }
            buf.write(part);
          }
        }
        return buf.toString();
      }
    }
    return '';
  }

  static String _formatErrorObject(Object? err) {
    if (err == null) return '';
    if (err is String) return err.trim();
    if (err is! Map) return err.toString();
    final parts = <String>[];
    final main = err['message'] ?? err['reason'] ?? err['detail'] ?? err['summary'] ?? err['error'];
    final rawName = err['name'];
    final errName = (rawName is String && rawName.trim().isNotEmpty && rawName.trim() != 'Error')
        ? rawName.trim()
        : '';
    if (main is String && main.trim().isNotEmpty) {
      final trimmed = main.trim();
      parts.add(errName.isNotEmpty && !trimmed.startsWith(errName) ? '$errName: $trimmed' : trimmed);
    } else if (errName.isNotEmpty) {
      parts.add(errName);
    }
    if (err['reason'] is String &&
        (err['reason'] as String).trim().isNotEmpty &&
        !parts.any((p) => p.contains((err['reason'] as String).trim()))) {
      parts.add((err['reason'] as String).trim());
    }
    final details = err['details'] is Map ? err['details'] as Map : null;
    final toolName = err['toolName'] ?? err['tool'] ?? details?['toolName'] ?? details?['tool'];
    if (toolName is String && toolName.trim().isNotEmpty && !parts.any((p) => p.contains(toolName.trim()))) {
      parts.add('工具: ${toolName.trim()}');
    }
    final shape = details?['shape'] is Map ? details!['shape'] as Map : null;
    final blockType = err['blockType'] ?? details?['blockType'] ?? shape?['type'];
    final blockKeys = err['blockKeys'] ?? details?['blockKeys'] ?? shape?['keys'];
    if (blockType is String && blockType.trim().isNotEmpty) {
      final shapeDesc = (blockKeys is List && blockKeys.isNotEmpty)
          ? '{type:"${blockType.trim()}", keys:[${blockKeys.join(',')}]}'
          : '{type:"${blockType.trim()}"}';
      if (!parts.any((p) => p.contains(shapeDesc))) parts.add('块形状: $shapeDesc');
    }
    final endpoint = err['endpoint'] ?? details?['endpoint'];
    if (endpoint is String && endpoint.trim().isNotEmpty && !parts.any((p) => p.contains(endpoint.trim()))) {
      parts.add('接口: ${endpoint.trim()}');
    }
    if (err['status'] is num && !parts.any((p) => p.contains('${err['status']}'))) {
      parts.add('HTTP ${err['status']}');
    }
    if (err['cause'] != null) {
      final c = _formatErrorObject(err['cause']);
      if (c.isNotEmpty && !parts.contains(c)) parts.add('原因: $c');
    }
    final codeUpper = (err['code']?.toString() ?? '').toUpperCase();
    if ((codeUpper.isEmpty || codeUpper == 'UNKNOWN') && err['stack'] is String) {
      final frame = _extractTopStackFrame(err['stack'] as String);
      if (frame.isNotEmpty && !parts.any((p) => p.contains(frame))) {
        parts.add('位置: $frame');
      }
    }
    if (parts.isNotEmpty) return parts.join(' · ');
    return _safeJsonPreview(err, 400);
  }

  static String _extractTopStackFrame(String stack) {
    final lines = stack.split('\n');
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('at ')) continue;
      if (line.contains('node:internal/') || line.contains('(node:')) continue;
      final m = RegExp(r'([A-Za-z0-9@._-]+/[A-Za-z0-9@._/-]+:\d+)(?::\d+)?').firstMatch(line);
      if (m != null) {
        final segs = m.group(1)!.split('/');
        return segs.length > 3 ? segs.sublist(segs.length - 3).join('/') : m.group(1)!;
      }
      return line.length > 93 ? line.substring(3, 93) : line.substring(3);
    }
    return '';
  }

  static String _safeJsonPreview(Object? val, int max) {
    try {
      final s = jsonEncode(val);
      return s.length > max ? '${s.substring(0, max)}…' : s;
    } catch (_) {
      final s = val.toString();
      return s.length > max ? s.substring(0, max) : s;
    }
  }
}

class _TurnFailureContext {
  String lastToolName = '';
  final List<Map<String, dynamic>> malformedBlocks = <Map<String, dynamic>>[];
}

class _SessionStreamStat {
  _SessionStreamStat({required this.startedAt});
  final int startedAt;
  int activeDecodeMs = 0;
  int lastDecodeAt = 0;
  double estTokens = 0.0;
  String phase = 'thinking';
  String? target;
}

/// Pure-Dart DSH `agent/inbox/spliced` & `projections.values.inbox` tracker
/// mirroring `packages/dsh-gbridge/lib/inbox-queue.js` for Vanilla Direct Mode parity.
class VanillaInboxTracker {
  final List<Map<String, dynamic>> _nextStep = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> _nextTurn = <Map<String, dynamic>>[];
  final Set<String> _claimedNextStepIds = <String>{};
  bool hasObservedInbox = false;

  static bool isUserAuthored(Map<String, dynamic> msg) {
    final src = msg['source'];
    if (src is! Map) return true;
    final kind = src['kind']?.toString().trim().toLowerCase() ?? '';
    return kind.isEmpty || kind == 'user';
  }

  static Map<String, dynamic>? normalizeItem(Object? rawItem, String mode) {
    if (rawItem is! Map) return null;
    final item = Map<String, dynamic>.from(rawItem);
    final msg = item['message'] is Map
        ? Map<String, dynamic>.from(item['message'] as Map)
        : item;
    if (!isUserAuthored(msg)) return null;
    final id = (item['id'] ?? msg['id'] ?? item['itemId'] ?? '').toString().trim();
    if (id.isEmpty) return null;

    final textParts = <String>[];
    var attachmentCount = 0;
    final rawContent = msg['content'];
    if (rawContent is List) {
      for (final part in rawContent) {
        if (part is! Map) continue;
        final pType = part['type']?.toString() ?? '';
        if (pType == 'text') {
          final t = part['text']?.toString() ?? '';
          if (t.trim().isNotEmpty) textParts.add(t);
        } else if (pType == 'image' || pType == 'file') {
          attachmentCount += 1;
        }
      }
    } else if (rawContent is String && rawContent.trim().isNotEmpty) {
      textParts.add(rawContent);
    }
    if (textParts.isEmpty) {
      final direct = (msg['text'] ?? item['text'])?.toString() ?? '';
      if (direct.trim().isNotEmpty) textParts.add(direct);
    }
    if (attachmentCount == 0) {
      final atts = msg['attachments'] ?? item['attachments'];
      if (atts is List) attachmentCount = atts.length;
    }

    final trimmed = textParts.join('\n').trim();
    final hasText = trimmed.isNotEmpty;
    final hasAttachments = attachmentCount > 0;
    if (!hasText && !hasAttachments) return null;

    final displayText = hasText
        ? trimmed
        : (attachmentCount == 1 ? '[附带 1 个附件]' : '[附带 $attachmentCount 个附件]');
    final src = msg['source'];
    final rpcId = src is Map ? src['rpcId']?.toString().trim() : item['rpcId']?.toString().trim();
    final createdAt = (msg['createdAt'] ?? item['createdAt']) is num
        ? ((msg['createdAt'] ?? item['createdAt']) as num).toInt()
        : null;

    return {
      'id': id,
      'mode': mode == 'steer' ? 'steer' : 'queue',
      'text': displayText,
      'hasText': hasText,
      'hasAttachments': hasAttachments,
      'attachmentCount': attachmentCount,
      if (rpcId != null && rpcId.isNotEmpty) 'rpcId': rpcId,
      if (createdAt != null) 'createdAt': createdAt,
    };
  }

  static List<Map<String, dynamic>>? extractQueueFromInboxProjection(Object? rawInbox) {
    if (rawInbox is! Map) return null;
    final rawSteer = rawInbox['next-step'] ?? rawInbox['nextStep'] ?? rawInbox['steering'];
    final rawQueue = rawInbox['next-turn'] ?? rawInbox['nextTurn'] ?? rawInbox['queued'];
    if (rawSteer is! List && rawQueue is! List) return null;

    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    void collect(Object? list, String mode) {
      if (list is! List) return;
      for (final item in list) {
        final norm = normalizeItem(item, mode);
        if (norm == null) continue;
        final id = norm['id'] as String;
        if (seen.add(id)) out.add(norm);
      }
    }

    collect(rawSteer, 'steer');
    collect(rawQueue, 'queue');
    return out;
  }

  void resetFromProjection(Object? rawInbox) {
    if (rawInbox is! Map) return;
    final rawSteer = rawInbox['next-step'] ?? rawInbox['nextStep'] ?? rawInbox['steering'];
    final rawQueue = rawInbox['next-turn'] ?? rawInbox['nextTurn'] ?? rawInbox['queued'];
    if (rawSteer is! List && rawQueue is! List) return;
    _nextStep
      ..clear()
      ..addAll(rawSteer is List
          ? rawSteer.whereType<Map>().map((m) => Map<String, dynamic>.from(m))
          : const <Map<String, dynamic>>[]);
    _nextTurn
      ..clear()
      ..addAll(rawQueue is List
          ? rawQueue.whereType<Map>().map((m) => Map<String, dynamic>.from(m))
          : const <Map<String, dynamic>>[]);
    hasObservedInbox = true;
  }

  void resetFromEvents(List<dynamic> rawEvents) {
    _nextStep.clear();
    _nextTurn.clear();
    _claimedNextStepIds.clear();
    hasObservedInbox = false;
    for (final rawEntry in rawEvents) {
      if (rawEntry is! Map) continue;
      final ev = rawEntry['type'] == 'event' && rawEntry['event'] is Map
          ? Map<String, dynamic>.from(rawEntry['event'] as Map)
          : Map<String, dynamic>.from(rawEntry);
      if (ev['type'] == 'agent/inbox/spliced') {
        applyEvent(ev);
      }
    }
  }

  bool applyEvent(Map<String, dynamic> ev) {
    if (ev['type'] != 'agent/inbox/spliced') return false;
    final splice = ev['data'];
    if (splice is! Map) return false;
    final target = splice['target']?.toString() ?? '';
    final List<Map<String, dynamic>> list;
    if (target == 'next-step') {
      list = _nextStep;
    } else if (target == 'next-turn') {
      list = _nextTurn;
    } else {
      return false;
    }

    final rawInserted = splice['inserted'];
    final inserted = rawInserted is List
        ? rawInserted.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
        : const <Map<String, dynamic>>[];
    final rawStart = splice['start'] is num ? (splice['start'] as num).toInt() : list.length;
    final start = rawStart.clamp(0, list.length);
    final rawRemoved = splice['removedCount'] is num ? (splice['removedCount'] as num).toInt() : 0;
    final removedCount = rawRemoved.clamp(0, list.length - start);

    final removed = list.sublist(start, start + removedCount);
    list.replaceRange(start, start + removedCount, inserted);
    hasObservedInbox = true;

    if (target == 'next-step') {
      final outcome = splice['outcome']?.toString() ?? '';
      if (removedCount > 0 && outcome != 'canceled') {
        _claimedNextStepIds.clear();
        for (final msg in removed) {
          final id = msg['id']?.toString() ?? '';
          if (id.isNotEmpty && isUserAuthored(msg)) {
            _claimedNextStepIds.add(id);
          }
        }
      } else if (inserted.isNotEmpty) {
        for (final msg in inserted) {
          final id = msg['id']?.toString() ?? '';
          if (id.isNotEmpty) _claimedNextStepIds.remove(id);
        }
      }
    }
    return true;
  }

  bool consumeClaimedNextStep(String msgId) => _claimedNextStepIds.remove(msgId);

  List<Map<String, dynamic>> getQueue() {
    return extractQueueFromInboxProjection({
          'next-step': _nextStep,
          'next-turn': _nextTurn,
        }) ??
        const <Map<String, dynamic>>[];
  }
}
