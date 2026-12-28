import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:gbridge_client/gbridge_client.dart';
import 'package:hermes_client/hermes_client.dart';

import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'hermes_feature_extensions.dart';
import 'hermes_provider_codec.dart';
import 'hermes_schema_normalizer.dart';
import 'hermes_settings_port.dart';

/// Internal pending reverse-request tracker so `respondInteraction` resolves
/// the live JSON-RPC Server -> Client request cleanly (or falls back to RPC).
class _PendingServerInteraction {
  _PendingServerInteraction({
    required this.interaction,
    required this.method,
    this.rpcId,
    this.completer,
  });

  final PendingInteraction interaction;
  final String method;
  final Object? rpcId;
  final Completer<Map<String, dynamic>>? completer;
}

/// Real-time [AgentKernelStream] bridging [HermesGatewaySocket] (bidirectional
/// JSON-RPC 2.0 `/api/ws` with `server_requests: true` & `seq`/`replay_epoch`
/// replay) and [HermesHostTerminalSocket]s into GrassBag's neutral [StreamFrame]
/// contract.
class HermesKernelStream implements AgentKernelStream {
  HermesKernelStream({
    required HermesClient client,
    required this.onPendingInteractionsChanged,
    required this.onToolOutputCached,
    this.defaultProfile,
    this.profileForSession,
  }) : _client = client {
    _bindGatewayStreams();
  }

  final HermesClient _client;
  final void Function() onPendingInteractionsChanged;
  final void Function(String sessionId, String callId, String output)
      onToolOutputCached;
  final String? defaultProfile;
  final String? Function(String sessionId)? profileForSession;

  final StreamController<StreamFrame> _framesController =
      StreamController<StreamFrame>.broadcast();
  final StreamController<ConnectionPhase> _phasesController =
      StreamController<ConnectionPhase>.broadcast();
  final StreamController<WelcomeInfo> _welcomesController =
      StreamController<WelcomeInfo>.broadcast();

  final Set<String> _subscribedChannels = <String>{};
  final Set<String> _streamedTextSessions = <String>{};
  final Set<String> _streamedReasoningSessions = <String>{};
  final Map<String, String> _activeTurnIdBySession = <String, String>{};
  final Map<String, _PendingServerInteraction> _pendingById =
      <String, _PendingServerInteraction>{};
  final Map<String, HermesHostTerminalSocket> _terminals =
      <String, HermesHostTerminalSocket>{};
  final Map<String, StreamSubscription<HermesTerminalEvent>> _terminalSubs =
      <String, StreamSubscription<HermesTerminalEvent>>{};
  final Map<String, String> _terminalServerSessionIds = <String, String>{};
  final Map<String, List<Map<String, dynamic>>> _subagentsBySession =
      <String, List<Map<String, dynamic>>>{};

  StreamSubscription<HermesConnectionPhase>? _phaseSub;
  StreamSubscription<HermesGatewayEvent>? _eventSub;
  StreamSubscription<HermesReplayTruncatedEvent>? _truncatedSub;

  ConnectionPhase _phase = ConnectionPhase.disconnected;
  WelcomeInfo? _lastWelcome;
  int _lastSeq = 0;
  int _reconnectAttempt = 0;
  bool _disposed = false;

  @override
  Stream<StreamFrame> get frames => _framesController.stream;

  @override
  Stream<ConnectionPhase> get phases => _phasesController.stream;

  @override
  Stream<WelcomeInfo> get welcomes => _welcomesController.stream;

  @override
  ConnectionPhase get phase => _phase;

  @override
  WelcomeInfo? get lastWelcome => _lastWelcome;

  @override
  int get lastSeq => _lastSeq;

  @override
  int get reconnectAttempt => _reconnectAttempt;

  List<PendingInteraction> get pendingInteractions => _pendingById.values
      .map((e) => e.interaction)
      .toList(growable: false);

  /// Registers a live [HermesHostTerminalSocket] so stdin/resize/output flow
  /// seamlessly through GrassBag's neutral `terminal:<id>` stream channel.
  void attachHostTerminal(
    String terminalId,
    HermesHostTerminalSocket socket,
  ) {
    _detachHostTerminal(terminalId);
    _terminals[terminalId] = socket;
    _terminalSubs[terminalId] = socket.events.listen(
      (ev) {
        if (ev.sessionId != null && ev.sessionId!.isNotEmpty) {
          _terminalServerSessionIds[terminalId] = ev.sessionId!;
        }
        if (ev.type == 'output' && ev.data != null && ev.data!.isNotEmpty) {
          _emitFrame(
            StreamFrame(
              op: 'event',
              seq: ++_lastSeq,
              channel: 'terminal:$terminalId',
              type: 'terminal.output',
              ts: DateTime.now().millisecondsSinceEpoch,
              data: <String, dynamic>{
                'terminalId': terminalId,
                'data': ev.data,
                if (ev.sessionId != null) 'sessionId': ev.sessionId,
              },
            ),
          );
        } else if (ev.type == 'exit') {
          _emitFrame(
            StreamFrame(
              op: 'event',
              seq: ++_lastSeq,
              channel: 'terminal:$terminalId',
              type: 'terminal.exit',
              ts: DateTime.now().millisecondsSinceEpoch,
              data: <String, dynamic>{
                'terminalId': terminalId,
                'exitCode': ev.exitCode ?? 0,
              },
            ),
          );
        }
      },
      onDone: () {
        _terminals.remove(terminalId);
        _terminalSubs.remove(terminalId);
      },
    );
  }

  String? hostTerminalSessionId(String terminalId) =>
      _terminalServerSessionIds[terminalId];

  List<Map<String, dynamic>> listAttachedTerminals() => <Map<String, dynamic>>[
        for (final entry in _terminals.entries)
          <String, dynamic>{
            'id': entry.key,
            'terminalId': entry.key,
            'title': 'Hermes Host PTY',
            'status': 'running',
            if (_terminalServerSessionIds[entry.key] != null)
              'serverSessionId': _terminalServerSessionIds[entry.key],
          },
      ];

  Future<void> closeHostTerminal(String terminalId) async {
    final sock = _terminals.remove(terminalId);
    final sub = _terminalSubs.remove(terminalId);
    await sub?.cancel();
    await sock?.close(1000, 'closed_by_client');
  }

  void _detachHostTerminal(String terminalId) {
    _terminalSubs.remove(terminalId)?.cancel();
    _terminals.remove(terminalId)?.close(1000, 'replaced');
  }

  void _bindGatewayStreams() {
    final gw = _client.gateway;

    // Register P0 reverse server-request handlers (with server_requests: true!).
    gw.registerServerRequestHandler(
      HermesServerRequestMethods.approval,
      _handleApprovalReverseRequest,
    );
    gw.registerServerRequestHandler(
      HermesServerRequestMethods.clarify,
      _handleClarifyReverseRequest,
    );
    for (final secretMethod in const <String>[
      HermesServerRequestMethods.sudo,
      HermesServerRequestMethods.secret,
      HermesServerRequestMethods.vaultCode,
      HermesServerRequestMethods.vaultSaveLogin,
      HermesServerRequestMethods.vaultUnlockPrompt,
      HermesServerRequestMethods.displayInstallSudo,
    ]) {
      gw.registerServerRequestHandler(
        secretMethod,
        _handleSecureInputReverseRequest,
      );
    }

    _phaseSub = gw.phases.listen((p) {
      final mapped = _mapPhase(p);
      if (mapped == ConnectionPhase.reconnecting) {
        _reconnectAttempt++;
      } else if (mapped == ConnectionPhase.connected) {
        _reconnectAttempt = 0;
      }
      _setPhase(mapped);
    });

    _eventSub = gw.events.listen(_translateGatewayEvent);

    _truncatedSub = gw.replayTruncated.listen((ev) {
      _emitFrame(
        StreamFrame(
          op: 'event',
          seq: ++_lastSeq,
          channel: 'session:${ev.sessionId}',
          type: 'session.replay_truncated',
          ts: DateTime.now().millisecondsSinceEpoch,
          data: <String, dynamic>{
            'sessionId': ev.sessionId,
            if (ev.previousEpoch != null) 'previousEpoch': ev.previousEpoch,
            if (ev.newEpoch != null) 'newEpoch': ev.newEpoch,
          },
        ),
      );
    });
  }

  Future<Map<String, dynamic>> _handleApprovalReverseRequest(
    HermesServerRequest req,
  ) async {
    final params = req.params;
    final requestId =
        req.requestId ?? req.id.toString();
    final sessionId = req.sessionId;

    // CRITICAL Hermes contract: immediately acknowledge `approval.received`
    // so the backend starts the approval timeout countdown accurately.
    unawaited(
      _client.gateway
          .approvalReceived(requestId, sessionId: sessionId)
          .catchError((_) => const <String, dynamic>{}),
    );

    final rawChoices = params['choices'];
    final choices = rawChoices is List
        ? rawChoices.map((e) => e.toString()).toList(growable: false)
        : <String>[
            'once',
            if (params['allow_session'] != false) 'session',
            if (params['allow_permanent'] == true) 'always',
            'deny',
          ];

    final payload = <String, dynamic>{
      'requestId': requestId,
      if (sessionId != null) 'sessionId': sessionId,
      'command': (params['command'] ?? params['description'] ?? '').toString(),
      'description': (params['description'] ?? params['why'] ?? '').toString(),
      'toolName': (params['tool_name'] ?? params['kind'] ?? 'terminal').toString(),
      'kind': (params['kind'] ?? 'approval').toString(),
      if (params['path'] != null) 'path': params['path'].toString(),
      if (params['access'] != null) 'access': params['access'].toString(),
      if (params['host'] != null) 'host': params['host'].toString(),
      if (params['risk'] != null) 'risk': params['risk'].toString(),
      if (params['why'] != null) 'why': params['why'].toString(),
      if (params['effect'] != null) 'effect': params['effect'].toString(),
      if (params['rule_proposal'] != null)
        'ruleProposal': params['rule_proposal'],
      if (params['file_diff'] != null) 'fileDiff': params['file_diff'],
      'allowPermanent': params['allow_permanent'] == true,
      'allowSession': params['allow_session'] != false,
      'smartDenied': params['smart_denied'] == true,
      'choices': choices,
      'hermesMethod': req.method,
    };

    return _registerPendingInteraction(
      id: requestId,
      kind: 'approval',
      event: req.method,
      rpcId: req.id,
      sessionId: sessionId,
      payload: payload,
    );
  }

  Future<Map<String, dynamic>> _handleClarifyReverseRequest(
    HermesServerRequest req,
  ) {
    final params = req.params;
    final requestId = req.requestId ?? req.id.toString();
    final sessionId = req.sessionId;
    final rawQuestions = params['questions'];
    final questions = <Map<String, dynamic>>[];
    if (rawQuestions is List) {
      for (var i = 0; i < rawQuestions.length; i++) {
        final item = rawQuestions[i];
        if (item is! Map) continue;
        final q = Map<String, dynamic>.from(item);
        final options = q['options'] ?? q['choices'];
        questions.add(<String, dynamic>{
          'id': (q['id'] ?? q['question_id'] ?? 'q_$i').toString(),
          'question': (q['question'] ?? q['prompt'] ?? q['text'] ?? '').toString(),
          'header': (q['header'] ?? q['title'] ?? '').toString(),
          'multiSelect': q['multi_select'] == true ||
              q['multiSelect'] == true ||
              q['type'] == 'multi_select',
          'allowFreeText': q['allow_free_text'] != false &&
              q['free_text'] != false,
          if (options is List) 'options': options,
        });
      }
    }
    final payload = <String, dynamic>{
      'requestId': requestId,
      if (sessionId != null) 'sessionId': sessionId,
      'questions': questions,
      if (params['owner'] != null) 'owner': params['owner'],
      if (params['execution_generation'] != null)
        'executionGeneration': params['execution_generation'],
      if (params['prompt_id'] != null) 'promptId': params['prompt_id'],
      'hermesMethod': req.method,
    };

    return _registerPendingInteraction(
      id: requestId,
      kind: 'user_questions',
      event: req.method,
      rpcId: req.id,
      sessionId: sessionId,
      payload: payload,
    );
  }

  Future<Map<String, dynamic>> _handleSecureInputReverseRequest(
    HermesServerRequest req,
  ) {
    final params = req.params;
    final requestId = req.requestId ?? req.id.toString();
    final sessionId = req.sessionId;
    final promptText = switch (req.method) {
      HermesServerRequestMethods.sudo =>
        '需要 sudo 密码以执行：${params['command'] ?? '特权命令'}',
      HermesServerRequestMethods.displayInstallSudo =>
        '安装远程虚拟屏幕依赖需要 sudo 密码',
      HermesServerRequestMethods.secret =>
        (params['prompt']?.toString().trim().isNotEmpty == true)
            ? params['prompt'].toString()
            : '请输入密钥环境变量 ${params['env_var'] ?? ''}',
      HermesServerRequestMethods.vaultCode =>
        '请输入 ${params['site'] ?? '目标站点'} 的一次性验证码 (2FA/OTP)${params['hint'] != null ? '（${params['hint']}）' : ''}',
      HermesServerRequestMethods.vaultSaveLogin =>
        '请提供并保存 ${params['site'] ?? params['origin'] ?? '目标站点'} 的登录凭据',
      HermesServerRequestMethods.vaultUnlockPrompt =>
        '请输入主密码以解锁 ${params['display_name'] ?? params['backend'] ?? '凭据库'}',
      _ => (params['prompt'] ?? '请输入安全信息').toString(),
    };

    final payload = <String, dynamic>{
      'requestId': requestId,
      if (sessionId != null) 'sessionId': sessionId,
      'secureInput': true,
      'secretKind': req.method,
      'prompt': promptText,
      if (params['command'] != null) 'command': params['command'],
      if (params['env_var'] != null) 'envVar': params['env_var'],
      if (params['site'] != null) 'site': params['site'],
      if (params['origin'] != null) 'origin': params['origin'],
      if (params['hint'] != null) 'hint': params['hint'],
      if (params['backend'] != null) 'backend': params['backend'],
      'questions': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'value',
          'header': '安全输入',
          'question': promptText,
          'secret': true,
          'allowFreeText': true,
        },
      ],
      'hermesMethod': req.method,
    };

    return _registerPendingInteraction(
      id: requestId,
      kind: 'user_questions',
      event: req.method,
      rpcId: req.id,
      sessionId: sessionId,
      payload: payload,
    );
  }

  void _registerCanonicalPromptNotification({
    required String id,
    required String kind,
    required String event,
    required String? sessionId,
    required Map<String, dynamic> payload,
  }) {
    final interaction = PendingInteraction(
      id: id,
      kind: kind,
      event: event,
      sessionId: sessionId,
      payload: Map<String, dynamic>.unmodifiable(payload),
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    _pendingById[id] = _PendingServerInteraction(
      interaction: interaction,
      method: event,
    );
    onPendingInteractionsChanged();

    _emitFrame(
      StreamFrame(
        op: 'event',
        seq: ++_lastSeq,
        channel: 'host',
        type: 'interaction.requested',
        ts: interaction.createdAt,
        data: <String, dynamic>{
          'id': interaction.id,
          'kind': interaction.kind,
          'event': interaction.event,
          if (interaction.sessionId != null)
            'sessionId': interaction.sessionId,
          'payload': interaction.payload,
          'createdAt': interaction.createdAt,
        },
      ),
    );
  }

  Future<Map<String, dynamic>> _registerPendingInteraction({
    required String id,
    required String kind,
    required String event,
    required Object rpcId,
    required String? sessionId,
    required Map<String, dynamic> payload,
  }) {
    final completer = Completer<Map<String, dynamic>>();
    final interaction = PendingInteraction(
      id: id,
      kind: kind,
      event: event,
      sessionId: sessionId,
      payload: Map<String, dynamic>.unmodifiable(payload),
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    _pendingById[id] = _PendingServerInteraction(
      interaction: interaction,
      method: event,
      rpcId: rpcId,
      completer: completer,
    );
    onPendingInteractionsChanged();

    _emitFrame(
      StreamFrame(
        op: 'event',
        seq: ++_lastSeq,
        channel: 'host',
        type: 'interaction.requested',
        ts: interaction.createdAt,
        data: <String, dynamic>{
          'id': interaction.id,
          'kind': interaction.kind,
          'event': interaction.event,
          if (interaction.sessionId != null)
            'sessionId': interaction.sessionId,
          'payload': interaction.payload,
          'createdAt': interaction.createdAt,
        },
      ),
    );
    return completer.future;
  }

  /// Resolves a pending reverse server request (either via direct JSON-RPC
  /// response or via explicit `approval.respond` / `clarify.respond` /
  /// `request.answer` RPC when recovered across reconnect).
  Future<Map<String, dynamic>> resolvePendingInteraction(
    String interactionId, {
    Object? decision,
    Object? answers,
    Map<String, dynamic>? outcome,
    String? sessionId,
  }) async {
    final pending = _pendingById.remove(interactionId);
    onPendingInteractionsChanged();

    final method = pending?.method ?? '';
    final sid = sessionId ?? pending?.interaction.sessionId;
    Map<String, dynamic> rpcResult;

    if (method == HermesServerRequestMethods.approval ||
        (method.isEmpty && decision != null)) {
      final choice = _normalizeApprovalChoice(decision);
      final reason = outcome?['reason']?.toString();
      rpcResult = <String, dynamic>{
        'choice': choice,
        'decision': choice,
        if (reason != null && reason.isNotEmpty) 'reason': reason,
        if (outcome?['all'] == true) 'all': true,
        if (outcome?['include'] is List) 'include': outcome!['include'],
      };
      if (pending?.completer != null && !pending!.completer!.isCompleted) {
        pending.completer!.complete(rpcResult);
      } else {
        await _client.gateway.respondApproval(
          interactionId,
          decision: choice,
          sessionId: sid,
          note: reason,
        );
      }
    } else if (method == HermesServerRequestMethods.clarify) {
      final ansPayload = answers ?? outcome?['answers'] ?? const <String, dynamic>{};
      rpcResult = <String, dynamic>{
        'answers': ansPayload,
        'outcome': (outcome?['outcome'] ?? 'submitted').toString(),
      };
      if (pending?.completer != null && !pending!.completer!.isCompleted) {
        pending.completer!.complete(rpcResult);
      } else {
        await _client.gateway.respondClarify(
          interactionId,
          answer: ansPayload,
          sessionId: sid,
        );
      }
    } else {
      // sudo / secret / vault.code / vault.save_login / vault.unlock_prompt
      final extracted = _extractSecureAnswerValue(answers, outcome);
      rpcResult = <String, dynamic>{'value': extracted};
      if (pending?.completer != null && !pending!.completer!.isCompleted) {
        pending.completer!.complete(rpcResult);
      } else {
        try {
          await _client.gateway.requestMap('request.answer', <String, dynamic>{
            'id': interactionId,
            'result': rpcResult,
          });
        } catch (_) {
          await _client.gateway.answerServerRequestRpc(interactionId, rpcResult);
        }
      }
    }

    _emitFrame(
      StreamFrame(
        op: 'event',
        seq: ++_lastSeq,
        channel: 'host',
        type: 'interaction.resolved',
        ts: DateTime.now().millisecondsSinceEpoch,
        data: <String, dynamic>{
          'id': interactionId,
          if (sid != null) 'sessionId': sid,
        },
      ),
    );
    return <String, dynamic>{'ok': true, 'id': interactionId, 'result': rpcResult};
  }

  static String _normalizeApprovalChoice(Object? raw) {
    final s = (raw ?? 'deny').toString().trim().toLowerCase();
    switch (s) {
      case 'allow':
      case 'approve':
      case 'approved':
      case 'once':
      case 'allow_once':
      case 'yes':
      case 'true':
        return 'once';
      case 'session':
      case 'allow_session':
      case 'for_session':
        return 'session';
      case 'always':
      case 'allow_always':
      case 'permanent':
        return 'always';
      default:
        return 'deny';
    }
  }

  static String _extractSecureAnswerValue(
    Object? answers,
    Map<String, dynamic>? outcome,
  ) {
    if (outcome != null && outcome['value'] != null) {
      return outcome['value'].toString();
    }
    if (answers is String) return answers;
    if (answers is Map) {
      if (answers['value'] != null) return answers['value'].toString();
      if (answers.values.isNotEmpty) return answers.values.first.toString();
    }
    if (answers is List && answers.isNotEmpty) {
      return answers.first.toString();
    }
    return '';
  }

  void _translateGatewayEvent(HermesGatewayEvent ev) {
    final seq = ev.seq ?? (++_lastSeq);
    if (seq > _lastSeq) _lastSeq = seq;
    final ts = DateTime.now().millisecondsSinceEpoch;
    final sid = ev.sessionId;
    final sessionChannel =
        (sid != null && sid.isNotEmpty) ? 'session:$sid' : 'host';
    final p = ev.params;

    switch (ev.method) {
      // 1. Streaming replies & chain-of-thought reasoning
      case HermesNotificationMethods.messageStart:
        final turnId = (p['turn_id'] ?? p['turnId'] ?? 'turn-$seq').toString();
        if (sid != null && sid.isNotEmpty) {
          _streamedTextSessions.remove(sid);
          _streamedReasoningSessions.remove(sid);
          _activeTurnIdBySession[sid] = turnId;
        }
        // Emit neutral `turn.start` directly (avoids `turn/start` chunk's
        // `'turn-'` prefix mangling that would mismatch `turn.completed`!).
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.start',
            ts: ts,
            data: <String, dynamic>{
              'turnId': turnId,
            },
          ),
        );
        return;

      case HermesNotificationMethods.messageDelta:
      case HermesNotificationMethods.messageInterim:
        // Real Hermes emits `message.interim` with `already_streamed: true` when
        // the same text was already pushed via `message.delta`; skip duplicates.
        if (ev.method == HermesNotificationMethods.messageInterim &&
            p['already_streamed'] == true) {
          return;
        }
        final rawText = p['text'];
        final deltaText = rawText == null
            ? (ev.method == HermesNotificationMethods.messageInterim ? '\n\n' : '')
            : rawText.toString();
        if (deltaText.isEmpty) return;
        if (sid != null && sid.isNotEmpty) {
          _streamedTextSessions.add(sid);
        }
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        _emitFrame(
          StreamFrame(
            op: 'delta',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.delta',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'chunk': <String, dynamic>{
                'type': 'text-delta',
                'text': deltaText,
              },
            },
          ),
        );
        return;

      case HermesNotificationMethods.reasoningStarted:
      case HermesNotificationMethods.reasoningDelta:
      case HermesNotificationMethods.reasoningAvailable:
      case HermesNotificationMethods.thinkingDelta:
        final text = (p['text'] ?? p['reasoning'] ?? p['delta'] ?? '').toString();
        if (text.isEmpty) return;
        if (sid != null && sid.isNotEmpty) {
          _streamedReasoningSessions.add(sid);
        }
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        _emitFrame(
          StreamFrame(
            op: 'delta',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.delta',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'chunk': <String, dynamic>{
                'type': 'reasoning-delta',
                if (p['id'] != null) 'id': p['id'].toString(),
                'text': text,
              },
            },
          ),
        );
        return;

      case HermesNotificationMethods.messageComplete:
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        // Real Hermes may deliver non-streamed reasoning/text only in `message.complete`.
        final finalReasoning =
            (p['reasoning'] ?? p['reasoning_content'] ?? '').toString();
        if (finalReasoning.isNotEmpty &&
            (sid == null || !_streamedReasoningSessions.contains(sid))) {
          _emitFrame(
            StreamFrame(
              op: 'delta',
              seq: seq,
              channel: sessionChannel,
              type: 'turn.delta',
              ts: ts,
              data: <String, dynamic>{
                if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
                'chunk': <String, dynamic>{
                  'type': 'reasoning-delta',
                  'text': finalReasoning,
                },
              },
            ),
          );
        }
        final finalText = (p['text'] ?? '').toString();
        if (finalText.isNotEmpty &&
            (sid == null || !_streamedTextSessions.contains(sid))) {
          _emitFrame(
            StreamFrame(
              op: 'delta',
              seq: seq,
              channel: sessionChannel,
              type: 'turn.delta',
              ts: ts,
              data: <String, dynamic>{
                if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
                'chunk': <String, dynamic>{
                  'type': 'text-delta',
                  'text': finalText,
                },
              },
            ),
          );
        }
        if (sid != null && sid.isNotEmpty) {
          _streamedTextSessions.remove(sid);
          _streamedReasoningSessions.remove(sid);
          _activeTurnIdBySession.remove(sid);
        }
        final rawUsage = p['usage'];
        Map<String, dynamic>? mappedUsage;
        if (rawUsage is Map) {
          mappedUsage = _normalizeUsageMap(Map<String, dynamic>.from(rawUsage));
        }
        final rawStatus = (p['status'] ?? 'completed').toString().toLowerCase();
        final status = rawStatus == 'complete' ? 'completed' : rawStatus;
        final err = p['error'] ?? p['failure_reason'];
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.completed',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'status': status,
              'reason': status,
              if (mappedUsage != null) 'usage': mappedUsage,
              if (err != null) 'error': err,
              if (err != null) 'errorMessage': err.toString(),
            },
          ),
        );
        return;

      // 2. Tools & risk
      case HermesNotificationMethods.toolGenerating:
      case HermesNotificationMethods.toolStart:
        final callId = (p['tool_id'] ?? p['call_id'] ?? p['id'] ?? 'tool-$seq')
            .toString();
        final name = (p['name'] ?? p['tool_name'] ?? 'tool').toString();
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        _emitFrame(
          StreamFrame(
            op: 'delta',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.delta',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'chunk': <String, dynamic>{
                'type': 'tool-call',
                'callId': callId,
                'name': name,
              },
            },
          ),
        );
        return;

      case HermesNotificationMethods.toolProgress:
        final callId = (p['tool_id'] ?? p['call_id'] ?? p['id'] ?? '').toString();
        final name = (p['name'] ?? 'tool').toString();
        final msg = (p['message'] ?? p['text'] ?? '').toString();
        final pct = p['percent'];
        final output = msg.isNotEmpty
            ? (pct != null ? '[$pct%] $msg\n' : '$msg\n')
            : (pct != null ? '进度 $pct%\n' : '');
        if (output.isEmpty) return;
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        _emitFrame(
          StreamFrame(
            op: 'delta',
            seq: seq,
            channel: sessionChannel,
            type: 'turn.delta',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'chunk': <String, dynamic>{
                'type': 'tool_output',
                'callId': callId,
                'name': name,
                'output': output,
              },
            },
          ),
        );
        return;

      case HermesNotificationMethods.toolComplete:
        final callId = (p['tool_id'] ?? p['call_id'] ?? p['id'] ?? 'tool-$seq')
            .toString();
        final name = (p['name'] ?? p['tool_name'] ?? 'tool').toString();
        final rawResult = p['result_text'] ?? p['summary'] ?? p['result'];
        final resultText = rawResult == null
            ? ''
            : (rawResult is Map || rawResult is List)
                ? const JsonEncoder.withIndent('  ').convert(rawResult)
                : rawResult.toString();
        if (sid != null && resultText.isNotEmpty) {
          onToolOutputCached(sid, callId, resultText);
        }
        final durationMs = p['duration_s'] is num
            ? ((p['duration_s'] as num) * 1000).round()
            : (p['duration_ms'] as num?)?.toInt();
        final hasErr = p['error'] != null ||
            p['status'] == 'error' ||
            p['success'] == false;
        final turnId = (p['turn_id'] ?? p['turnId'])?.toString() ??
            (sid != null ? _activeTurnIdBySession[sid] : null);
        // Emit neutral `tool.result` directly so `TurnStreamReducer` updates the
        // live streaming turn's tool step without creating a duplicate turn.
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: 'tool.result',
            ts: ts,
            data: <String, dynamic>{
              if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
              'callId': callId,
              'name': name,
              'title': name,
              'status': hasErr ? 'error' : 'ok',
              'isError': hasErr,
              'summary': resultText.length > 260
                  ? '${resultText.substring(0, 259)}…'
                  : resultText,
              'hasFullOutput': resultText.isNotEmpty,
              if (durationMs != null) 'durationMs': durationMs,
            },
          ),
        );
        if (p['todos'] is List && sid != null) {
          _emitTodoProjection(sid, p['todos'] as List, seq, ts);
        }
        return;

      case HermesNotificationMethods.toolOutputRisk:
        final risk = (p['risk'] ?? 'warning').toString();
        final findings = p['findings']?.toString() ?? '检测到潜在工具输出风险';
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: 'session.event',
            ts: ts,
            data: <String, dynamic>{
              'normalizedTurn': <String, dynamic>{
                'turnId': (p['turn_id'] ?? 'turn-$seq').toString(),
                'status': 'streaming',
                'steps': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'kind': 'notice',
                    'level': risk == 'critical' || risk == 'high'
                        ? 'error'
                        : 'warn',
                    'text': '安全风险提示 ($risk)：$findings',
                  },
                ],
              },
            },
          ),
        );
        return;

      case HermesNotificationMethods.todoUpdated:
        if (sid != null && p['todos'] is List) {
          _emitTodoProjection(sid, p['todos'] as List, seq, ts);
        }
        return;

      // 3. Subagents
      case HermesNotificationMethods.subagentSpawnRequested:
      case HermesNotificationMethods.subagentStart:
      case HermesNotificationMethods.subagentThinking:
      case HermesNotificationMethods.subagentTool:
      case HermesNotificationMethods.subagentProgress:
      case HermesNotificationMethods.subagentComplete:
        if (sid != null) {
          _mergeAndEmitSubagentProjection(sid, ev.method, p, seq, ts);
        }
        return;

      // 4. Session info / usage / title / control / status
      case HermesNotificationMethods.sessionUpdated:
      case HermesNotificationMethods.sessionInfo:
      case HermesNotificationMethods.sessionUsage:
      case HermesNotificationMethods.sessionTitle:
      case HermesNotificationMethods.sessionControlUpdate:
        if (sid != null) {
          final values = <String, dynamic>{};
          if (p['title'] != null) values['title'] = p['title'].toString();
          if (p['model'] != null || p['provider'] != null) {
            values['modelSelection'] = <String, dynamic>{
              if (p['provider'] != null) 'provider': p['provider'].toString(),
              if (p['model'] != null) 'model': p['model'].toString(),
              if (p['reasoning_effort'] != null)
                'reasoningEffort': p['reasoning_effort'].toString(),
            };
          }
          if (p['input_tokens'] != null ||
              p['output_tokens'] != null ||
              p['usage'] is Map) {
            final u = p['usage'] is Map
                ? Map<String, dynamic>.from(p['usage'] as Map)
                : p;
            values['tokenUsage'] = _normalizeUsageMap(u);
          }
          if (p['goal'] != null) values['goal'] = p['goal'];
          _emitFrame(
            StreamFrame(
              op: 'event',
              seq: seq,
              channel: sessionChannel,
              type: 'projection.updated',
              ts: ts,
              data: <String, dynamic>{
                'projections': <String, dynamic>{'values': values},
                if (p['tps'] != null)
                  'activity': <String, dynamic>{
                    'tps': p['tps'],
                    'phase': (p['phase'] ?? 'streaming').toString(),
                  },
              },
            ),
          );
        }
        return;

      case HermesNotificationMethods.statusUpdate:
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: 'session.status',
            ts: ts,
            data: <String, dynamic>{
              'running': p['running'] == true || p['state'] == 'running',
              'kind': (p['kind'] ?? 'status').toString(),
              'raw': p,
            },
          ),
        );
        return;

      // 5. Canonical session-authority prompt notifications & cancellations
      case HermesNotificationMethods.approvalRequest:
        final reqId =
            (p['prompt_id'] ?? p['request_id'] ?? p['id'] ?? 'approval-$seq')
                .toString();
        unawaited(
          _client.gateway
              .approvalReceived(reqId, sessionId: sid)
              .catchError((_) => const <String, dynamic>{}),
        );
        final rawChoices = p['choices'];
        final choices = rawChoices is List
            ? rawChoices.map((e) => e.toString()).toList(growable: false)
            : <String>[
                'once',
                if (p['allow_session'] != false) 'session',
                if (p['allow_permanent'] == true) 'always',
                'deny',
              ];
        _registerCanonicalPromptNotification(
          id: reqId,
          kind: 'approval',
          event: HermesServerRequestMethods.approval,
          sessionId: sid,
          payload: <String, dynamic>{
            'requestId': reqId,
            'promptId': reqId,
            if (sid != null) 'sessionId': sid,
            'command': (p['command'] ?? p['description'] ?? '').toString(),
            'description': (p['description'] ?? p['why'] ?? '').toString(),
            'toolName': (p['tool_name'] ?? p['kind'] ?? 'terminal').toString(),
            'kind': (p['kind'] ?? 'approval').toString(),
            if (p['path'] != null) 'path': p['path'].toString(),
            if (p['risk'] != null) 'risk': p['risk'].toString(),
            if (p['why'] != null) 'why': p['why'].toString(),
            if (p['file_diff'] != null) 'fileDiff': p['file_diff'],
            'allowPermanent': p['allow_permanent'] == true,
            'allowSession': p['allow_session'] != false,
            'choices': choices,
            'hermesMethod': HermesNotificationMethods.approvalRequest,
          },
        );
        return;

      case HermesNotificationMethods.clarifyRequest:
        final reqId =
            (p['prompt_id'] ?? p['request_id'] ?? p['id'] ?? 'clarify-$seq')
                .toString();
        final rawQuestions = p['questions'];
        final questions = <Map<String, dynamic>>[];
        if (rawQuestions is List) {
          for (var i = 0; i < rawQuestions.length; i++) {
            final item = rawQuestions[i];
            if (item is! Map) continue;
            final q = Map<String, dynamic>.from(item);
            final options = q['options'] ?? q['choices'];
            questions.add(<String, dynamic>{
              'id': (q['id'] ?? q['question_id'] ?? 'q_$i').toString(),
              'question':
                  (q['question'] ?? q['prompt'] ?? q['text'] ?? '').toString(),
              'header': (q['header'] ?? q['title'] ?? '').toString(),
              'multiSelect': q['multi_select'] == true ||
                  q['multiSelect'] == true ||
                  q['type'] == 'multi_select',
              'allowFreeText':
                  q['allow_free_text'] != false && q['free_text'] != false,
              if (options is List) 'options': options,
            });
          }
        }
        _registerCanonicalPromptNotification(
          id: reqId,
          kind: 'user_questions',
          event: HermesServerRequestMethods.clarify,
          sessionId: sid,
          payload: <String, dynamic>{
            'requestId': reqId,
            'promptId': reqId,
            if (sid != null) 'sessionId': sid,
            'questions': questions,
            if (p['execution_generation'] != null)
              'executionGeneration': p['execution_generation'],
            'hermesMethod': HermesNotificationMethods.clarifyRequest,
          },
        );
        return;

      case HermesNotificationMethods.approvalSettled:
      case HermesNotificationMethods.clarifySettled:
      case HermesNotificationMethods.requestCancel:
      case HermesNotificationMethods.approvalCancelled:
        final reqId = (p['prompt_id'] ?? p['request_id'] ?? p['id'])?.toString();
        if (reqId != null && reqId.isNotEmpty) {
          final removed = _pendingById.remove(reqId);
          if (removed?.completer != null && !removed!.completer!.isCompleted) {
            removed.completer!.complete(const <String, dynamic>{
              'outcome': 'cancelled',
              'choice': 'deny',
            });
          }
          onPendingInteractionsChanged();
          _emitFrame(
            StreamFrame(
              op: 'event',
              seq: seq,
              channel: 'host',
              type: 'interaction.resolved',
              ts: ts,
              data: <String, dynamic>{
                'id': reqId,
                if (sid != null) 'sessionId': sid,
                'reason': (p['reason'] ?? p['choice'] ?? 'settled').toString(),
              },
            ),
          );
        }
        return;

      // 6. BTW, Background, Prompt Suggestion & 10 Change Signals
      case HermesNotificationMethods.btwComplete:
      case HermesNotificationMethods.backgroundComplete:
      case HermesNotificationMethods.promptSuggestion:
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: sessionChannel,
            type: ev.method,
            ts: ts,
            data: Map<String, dynamic>.from(p),
          ),
        );
        return;

      default:
        // Includes all 10 `*.changed` signals & extension notifications!
        _emitFrame(
          StreamFrame(
            op: 'event',
            seq: seq,
            channel: ev.isChangeSignal ? 'host' : sessionChannel,
            type: ev.method,
            ts: ts,
            data: Map<String, dynamic>.from(p),
          ),
        );
    }
  }

  void _emitTodoProjection(
    String sessionId,
    List<dynamic> todos,
    int seq,
    int ts,
  ) {
    _emitFrame(
      StreamFrame(
        op: 'event',
        seq: seq,
        channel: 'session:$sessionId',
        type: 'projection.updated',
        ts: ts,
        data: <String, dynamic>{
          'projections': <String, dynamic>{
            'values': <String, dynamic>{'todos': todos},
          },
        },
      ),
    );
  }

  void _mergeAndEmitSubagentProjection(
    String sessionId,
    String method,
    Map<String, dynamic> p,
    int seq,
    int ts,
  ) {
    final list = _subagentsBySession.putIfAbsent(
      sessionId,
      () => <Map<String, dynamic>>[],
    );
    final subId =
        (p['subagent_id'] ?? p['child_session_id'] ?? p['id'] ?? 'sub-$seq')
            .toString();
    final idx = list.indexWhere((e) => e['id'] == subId);
    final status = method == HermesNotificationMethods.subagentComplete
        ? (p['status']?.toString() ?? 'completed')
        : (p['status']?.toString() ?? 'running');
    final entry = <String, dynamic>{
      'id': subId,
      'sessionId': (p['child_session_id'] ?? subId).toString(),
      'name': (p['name'] ?? p['goal'] ?? '子代理').toString(),
      'role': (p['role'] ?? 'subagent').toString(),
      'status': status,
      'running': status == 'running',
      'summary': (p['summary'] ?? p['goal'] ?? '').toString(),
      if (p['model'] != null) 'model': p['model'].toString(),
      if (p['output_tail'] != null) 'outputPreview': p['output_tail'].toString(),
      if (p['duration_seconds'] is num)
        'durationMs': ((p['duration_seconds'] as num) * 1000).round(),
    };
    if (idx >= 0) {
      list[idx] = <String, dynamic>{...list[idx], ...entry};
    } else {
      list.add(entry);
    }
    _emitFrame(
      StreamFrame(
        op: 'event',
        seq: seq,
        channel: 'session:$sessionId',
        type: 'projection.updated',
        ts: ts,
        data: <String, dynamic>{
          'projections': <String, dynamic>{
            'values': <String, dynamic>{
              'subagents': List<Map<String, dynamic>>.from(list),
            },
          },
        },
      ),
    );
  }

  static Map<String, dynamic> _normalizeUsageMap(Map<String, dynamic> u) {
    return <String, dynamic>{
      'inputTokens':
          (u['input_tokens'] ?? u['inputTokens'] ?? u['prompt_tokens'] ?? 0),
      'outputTokens': (u['output_tokens'] ??
          u['outputTokens'] ??
          u['completion_tokens'] ??
          0),
      if (u['cache_read_tokens'] != null || u['cacheReadTokens'] != null)
        'cacheReadTokens': u['cache_read_tokens'] ?? u['cacheReadTokens'],
      if (u['cache_write_tokens'] != null || u['cacheWriteTokens'] != null)
        'cacheWriteTokens': u['cache_write_tokens'] ?? u['cacheWriteTokens'],
      if (u['cost_usd'] != null || u['cost'] != null)
        'cost': u['cost_usd'] ?? u['cost'],
      if (u['duration_ms'] != null || u['durationMs'] != null)
        'durationMs': u['duration_ms'] ?? u['durationMs'],
    };
  }

  ConnectionPhase _mapPhase(HermesConnectionPhase p) => switch (p) {
        HermesConnectionPhase.disconnected => ConnectionPhase.disconnected,
        HermesConnectionPhase.connecting => ConnectionPhase.connecting,
        HermesConnectionPhase.handshaking => ConnectionPhase.bootstrapping,
        HermesConnectionPhase.connected => ConnectionPhase.connected,
        HermesConnectionPhase.reconnecting => ConnectionPhase.reconnecting,
        HermesConnectionPhase.needsAuth => ConnectionPhase.needsAuth,
        HermesConnectionPhase.error => ConnectionPhase.error,
      };

  void _setPhase(ConnectionPhase next) {
    if (_phase == next) return;
    _phase = next;
    if (!_phasesController.isClosed) {
      _phasesController.add(next);
    }
  }

  void _emitFrame(StreamFrame frame) {
    if (!_framesController.isClosed) {
      _framesController.add(frame);
    }
  }

  @override
  Future<WelcomeInfo> connect() async {
    final hello = await _client.gateway.connect();
    final ready = _client.gateway.lastReady;
    final info = WelcomeInfo(
      bootId: ready?.replayEpoch ?? 'hermes-epoch',
      currentSeq: _lastSeq,
      resumed: hello != null && hello.perSessionReplay.isNotEmpty,
      replayedCount: hello?.perSessionReplay
              .fold<int>(0, (sum, c) => sum + c.events.length) ??
          0,
      heartbeatMs: _client.gateway.heartbeatInterval.inMilliseconds,
      pendingInteractions: pendingInteractions,
    );
    _lastWelcome = info;
    if (!_welcomesController.isClosed) {
      _welcomesController.add(info);
    }
    return info;
  }

  @override
  void subscribe(String channel, {bool force = false}) {
    final added = _subscribedChannels.add(channel);
    if ((added || force) && channel.startsWith('session:')) {
      final sid = channel.substring('session:'.length).trim();
      if (sid.isNotEmpty) {
        final sessionProfile = profileForSession?.call(sid) ?? defaultProfile;
        _client.gateway.trackSession(sid, profile: sessionProfile);
        // Real Hermes requires `session.resume` to attach a WS client to an
        // existing session's live event stream and capture execution_generation.
        if (_client.gateway.isConnected) {
          unawaited(
            _client.sessions
                .resumeSessionRpc(
                  sid,
                  profile: sessionProfile,
                  omitMessages: true,
                )
                .catchError((_) => const <String, dynamic>{}),
          );
        }
      }
    }
  }

  @override
  void unsubscribe(String channel) {
    _subscribedChannels.remove(channel);
    if (channel.startsWith('session:')) {
      final sid = channel.substring('session:'.length).trim();
      if (sid.isNotEmpty) {
        _client.gateway.untrackSession(sid);
      }
    }
  }

  @override
  void sendTerminalInput(String terminalId, String data) {
    _terminals[terminalId]?.sendInput(data);
  }

  @override
  void sendTerminalResize(String terminalId, int cols, int rows) {
    _terminals[terminalId]?.resize(cols: cols, rows: rows);
  }

  @override
  void sendPing([String? id]) {
    if (_client.gateway.isConnected) {
      unawaited(_client.gateway.ping().catchError((_) => const <String, dynamic>{}));
    }
  }

  @override
  void pauseReconnect() {}

  @override
  void resumeReconnect() {}

  @override
  void reconnectNow() {
    unawaited(connect().catchError((_) => const WelcomeInfo(
          bootId: '',
          currentSeq: 0,
          resumed: false,
          replayedCount: 0,
          heartbeatMs: 15000,
          pendingInteractions: <PendingInteraction>[],
        )));
  }

  @override
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 6),
    bool force = false,
  }) async {
    if (!_client.gateway.isConnected) return false;
    try {
      final res = await _client.gateway.ping().timeout(timeout);
      return res['ok'] == true || res['pong'] == true || res.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    for (final id in List<String>.from(_terminals.keys)) {
      await closeHostTerminal(id);
    }
    await _client.gateway.disconnect();
    _setPhase(ConnectionPhase.disconnected);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final p in _pendingById.values) {
      if (p.completer != null && !p.completer!.isCompleted) {
        p.completer!.complete(const <String, dynamic>{
          'outcome': 'cancelled',
          'choice': 'deny',
        });
      }
    }
    _pendingById.clear();
    await _phaseSub?.cancel();
    await _eventSub?.cancel();
    await _truncatedSub?.cancel();
    await disconnect();
    if (!_framesController.isClosed) await _framesController.close();
    if (!_phasesController.isClosed) await _phasesController.close();
    if (!_welcomesController.isClosed) await _welcomesController.close();
  }
}

/// Full [AgentKernelClient] implementation backed by `packages/hermes-client-dart`'s
/// [HermesClient], illuminating GrassBag's neutral UI for remote Hermes Gateways.
///
/// Also exposes strongly-typed Hermes domain handles (`rawClient`, `memoryApi`,
/// `skillsApi`, `messagingApi`, `profilesApi`, `configApi`, `opsApi`, `cronApi`,
/// `modelsApi`, `toolsApi`, `filesApi`) for Milestone 4 native panels.
class HermesKernelClient
    implements AgentKernelClient, KernelFeatureExtensionsProvider {
  HermesKernelClient(
    this.config, {
    HermesClient? clientOverride,
  })  : endpoint = config.endpoint,
        _activeProfile = config.activeProfile {
    if (config.endpoint.isUnixSocket || config.endpoint.baseUri == null) {
      throw ArgumentError(
        'HermesKernelClient is strictly remote HTTP/HTTPS and forbids Unix socket / local container endpoints.',
      );
    }
    _onCookieUpdated = config.onCookieUpdated;
    _onAuthCredentialsRotated = config.onAuthCredentialsRotated;

    final initialBundle = _buildInitialTokenBundle(config);
    _client = clientOverride ??
        HermesClient(
          endpoint: HermesEndpoint(
            baseUri: config.endpoint.baseUri!,
            tlsPolicy: HermesTlsPolicy(
              allowSelfSigned: config.allowBadCertificates,
            ),
            defaultProfile: config.activeProfile,
          ),
          initialCredentials: initialBundle,
          httpTimeout: config.timeout ?? const Duration(seconds: 25),
          clientName: config.clientId,
          clientPlatform: kIsWeb
              ? 'webapp'
              : (defaultTargetPlatform == TargetPlatform.android ||
                      defaultTargetPlatform == TargetPlatform.iOS)
                  ? 'mobile'
                  : 'desktop',
          autoReconnect: config.autoReconnect,
          random: config.reconnectRandom,
          onCredentialsChanged: _handleCredentialsChanged,
        );

    _stream = HermesKernelStream(
      client: _client,
      defaultProfile: _activeProfile,
      profileForSession: _profileForSession,
      onPendingInteractionsChanged: () {},
      onToolOutputCached: (sid, callId, output) {
        _toolOutputCache['$sid::$callId'] = output;
      },
    );
  }

  final KernelClientConfig config;

  @override
  final HostEndpoint endpoint;

  late final HermesClient _client;
  late final HermesKernelStream _stream;
  late final HermesFeatureExtensions _featureExtensions =
      HermesFeatureExtensions(
    client: _client,
    activeProfileGetter: () => _activeProfile,
    activeProfileSetter: (profile) => activeProfile = profile,
  );

  @override
  KernelMemoryPort get memoryPort => _featureExtensions.memoryPort;

  @override
  KernelSkillsPort get skillsPort => _featureExtensions.skillsPort;

  @override
  KernelProfilesPort get profilesPort => _featureExtensions.profilesPort;

  @override
  KernelSystemOpsPort get systemOpsPort => _featureExtensions.systemOpsPort;

  @override
  KernelCronExtensionsPort get cronExtensionsPort =>
      _featureExtensions.cronExtensionsPort;

  @override
  KernelGatewayPort get gatewayPort => _featureExtensions.gatewayPort;

  @override
  KernelVoiceLivePort get voiceLivePort => _featureExtensions.voiceLivePort;

  @override
  KernelRemoteScreenPort get remoteScreenPort =>
      _featureExtensions.remoteScreenPort;

  @override
  KernelGitReviewPort get gitReviewPort => _featureExtensions.gitReviewPort;

  String? _activeProfile;
  void Function(String cookieHeader)? _onCookieUpdated;
  void Function(KernelAuthCredentialsResult credentials)?
      _onAuthCredentialsRotated;

  final Map<String, String> _toolOutputCache = <String, String>{};
  final Map<String, String> _workspaceCwdById = <String, String>{};
  final Map<String, String> _sessionProfileById = <String, String>{};
  Capabilities? _cachedCapabilities;
  HermesDiscoveryResult? _lastDiscovery;
  int _terminalSeq = 0;

  static const List<String> _backgroundSessionSources = <String>[
    'cron',
    'subagent',
    'tool',
    'oneshot',
    'kanban',
  ];

  String? _profileForSession(String sessionId) =>
      _sessionProfileById[sessionId] ?? _activeProfile;

  // Strongly-typed extension handles for Milestone 4 panels
  HermesClient get rawClient => _client;
  HermesMemoryApi get memoryApi => _client.memory;
  HermesSkillsApi get skillsApi => _client.skills;
  HermesMessagingApi get messagingApi => _client.messaging;
  HermesProfilesApi get profilesApi => _client.profiles;
  HermesConfigApi get configApi => _client.config;
  HermesOpsApi get opsApi => _client.ops;
  HermesCronApi get cronApi => _client.cron;
  HermesModelsApi get modelsApi => _client.models;
  HermesToolsApi get toolsApi => _client.tools;
  HermesFilesApi get filesApi => _client.files;
  HermesDiscoveryResult? get lastDiscovery => _lastDiscovery;

  String? get activeProfile => _activeProfile;
  set activeProfile(String? profile) {
    final clean = profile?.trim();
    _activeProfile = (clean == null || clean.isEmpty) ? null : clean;
  }

  @override
  AgentKernelStream get stream => _stream;

  @override
  bool get isVanillaDirect => false;

  @override
  String? get cookieHeader => _client.auth.credentials.cookieHeader;

  @override
  void setCookieHeader(String? cookie) {
    final clean = cookie?.trim();
    final cur = _client.auth.credentials;
    final nextKind = (clean != null && clean.isNotEmpty && !cur.hasBearer)
        ? HermesAuthKind.legacyCookie
        : cur.kind;
    _client.auth.setCredentials(
      cur.copyWith(
        kind: nextKind,
        cookieHeader: (clean == null || clean.isEmpty) ? null : clean,
      ),
      notify: false,
    );
  }

  @override
  void setOnCookieUpdated(void Function(String cookieHeader)? callback) {
    _onCookieUpdated = callback;
  }

  @override
  void clearPairCode() {}

  @override
  void evictAuthCookies() {
    final cur = _client.auth.credentials;
    if (!cur.hasCookie) return;
    _client.auth.setCredentials(
      HermesTokenBundle(
        kind: cur.hasBearer ? cur.kind : HermesAuthKind.none,
        accessToken: cur.accessToken,
        refreshToken: cur.refreshToken,
        expiresAtEpochSec: cur.expiresAtEpochSec,
        provider: cur.provider,
        userId: cur.userId,
        loginId: cur.loginId,
        useSessionTokenHeader: cur.useSessionTokenHeader,
        portalAccessToken: cur.portalAccessToken,
        portalRefreshToken: cur.portalRefreshToken,
        cloudAgentId: cur.cloudAgentId,
      ),
      notify: false,
    );
  }

  @override
  Map<String, String> buildAuthHeaders() {
    final creds = _client.auth.credentials;
    final headers = <String, String>{};
    if (creds.hasBearer) {
      if (creds.useSessionTokenHeader) {
        headers['X-Hermes-Session-Token'] = creds.accessToken!;
      } else {
        headers['Authorization'] = 'Bearer ${creds.accessToken!}';
      }
    }
    if (creds.hasCookie) {
      headers['Cookie'] = creds.cookieHeader!;
    }
    return headers;
  }

  @override
  Future<Uint8List> requestAuthenticatedBytes(
    String method,
    String path, {
    Map<String, String>? query,
  }) async {
    return _wrapErrors(() async {
      final res = await _client.transport.sendRaw(
        method: method,
        path: path,
        query: query,
      );
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw buildHttpException(res);
      }
      return res.bytes;
    });
  }

  @override
  void resetConnectionPool() => _client.resetConnectionPool();

  @override
  Capabilities enableVanillaDirectMode({
    required String dshVersion,
    String? hostName,
    dynamic initialSessionsRaw,
  }) {
    return _cachedCapabilities ??
        _buildCapabilities(
          version: dshVersion,
          hostName: hostName ?? endpoint.baseUri!.host,
          installId: 'hermes-${endpoint.baseUri!.host}',
        );
  }

  // ---------------------------------------------------------------------------
  // Discovery, Auth & Bootstrap
  // ---------------------------------------------------------------------------

  @override
  Future<bool> exchangeAuthToken([String? token]) async {
    final clean = (token ?? endpoint.token ?? '').trim();
    if (clean.isEmpty) return false;
    final cur = _client.auth.credentials;
    if (!cur.hasBearer) {
      _client.auth.authenticateWithSessionToken(clean);
    }
    return true;
  }

  @override
  Future<HostProbeResult> probeHost({bool includeBootstrap = false}) async {
    return _wrapErrors(() async {
      final discovery = await _client.discovery.discover(
        includeAuthenticatedIdentity: _client.auth.credentials.isAuthenticated,
        probeReverseProxyHints: false,
      );
      _lastDiscovery = discovery;

      if (!discovery.reachable) {
        final htmlIssue = discovery.issues
            .where((i) => i.code == 'proxy_html_intercepted')
            .firstOrNull;
        if (htmlIssue != null) {
          return HostProbeNeedsAuth(
            isHtmlLoginPage: true,
            message: htmlIssue.message,
          );
        }
        final tlsIssue = discovery.issues
            .where((i) => i.code == 'self_signed_tls')
            .firstOrNull;
        if (tlsIssue != null) {
          throw GbridgeException(
            status: 0,
            code: 'gbridge/tls_cert',
            message: tlsIssue.message,
          );
        }
        final firstErr = discovery.issues.firstOrNull;
        throw GbridgeException(
          status: 0,
          code: 'gbridge/network',
          message: firstErr?.message ?? '无法连通远程 Hermes Gateway',
        );
      }

      final version = discovery.health?.displayVersion.isNotEmpty == true
          ? discovery.health!.displayVersion
          : (discovery.status?.version.isNotEmpty == true
              ? discovery.status!.version
              : '0.24.0');

      var user = discovery.user;
      var hostIdentity = discovery.hostIdentity;

      if (discovery.authRequired) {
        if (!_client.auth.credentials.isAuthenticated) {
          return HostProbeNeedsAuth(
            dshVersion: version,
            hasGbridge: true,
            message: discovery.isSessionTokenOnlyMode
                ? '远端 Hermes 需要 Deployment Session Token'
                : '远端 Hermes 需要账号密码或浏览器登录认证',
          );
        }
        // Verify authenticated identity (triggering Singleflight refresh on 401)
        if (user == null) {
          try {
            user = await _client.discovery.fetchAuthMe();
            hostIdentity ??= await _client.discovery
                .fetchHostIdentity()
                .catchError((_) => const HermesHostIdentity(installId: ''));
          } on HermesException catch (e) {
            if (e.isUnauthorized || e.isForbidden) {
              return HostProbeNeedsAuth(
                dshVersion: version,
                hasGbridge: true,
                message: '登录凭证已过期或无效，请重新登录 Hermes',
              );
            }
          }
        }
      }

      if (hostIdentity != null &&
          hostIdentity.profile.isNotEmpty &&
          (_activeProfile == null || _activeProfile!.isEmpty)) {
        _activeProfile = hostIdentity.profile;
      }

      final statusRaw = discovery.status?.raw ?? const <String, dynamic>{};
      final hostName = (hostIdentity?.hostname.isNotEmpty == true)
          ? hostIdentity!.hostname
          : ((statusRaw['hostname']?.toString().trim().isNotEmpty == true)
              ? statusRaw['hostname'].toString().trim()
              : endpoint.baseUri!.host);
      final installId = (hostIdentity?.installId.isNotEmpty == true)
          ? hostIdentity!.installId
          : ((statusRaw['install_id']?.toString().trim().isNotEmpty == true)
              ? statusRaw['install_id'].toString().trim()
              : 'hermes-${endpoint.baseUri!.host}');

      final caps = _buildCapabilities(
        version: version,
        hostName: hostName,
        installId: installId,
        surface: hostIdentity?.surface ?? 'webapp',
      );
      _cachedCapabilities = caps;

      Map<String, dynamic>? bootstrapPayload;
      if (includeBootstrap) {
        bootstrapPayload = await getBootstrap(includeArchived: true).timeout(
          const Duration(seconds: 12),
          onTimeout: () => _buildBootstrapPayload(
            caps: caps,
            sessions: const <SessionSummary>[],
            workspaces: const <String, dynamic>{'workspaces': <Object>[]},
            models: const <String, dynamic>{},
            account: const <String, dynamic>{},
          ),
        );
      }

      return HostProbeFull(caps, bootstrapPayload: bootstrapPayload);
    });
  }

  @override
  Future<Capabilities> getCapabilities() async {
    if (_cachedCapabilities != null) return _cachedCapabilities!;
    final probe = await probeHost(includeBootstrap: false);
    if (probe is HostProbeFull) return probe.capabilities;
    throw const GbridgeException(
      status: 401,
      code: 'gbridge/needs_auth',
      message: '远端 Hermes 需要先完成身份认证',
    );
  }

  @override
  Future<Map<String, dynamic>> getBootstrap({bool includeArchived = true}) async {
    return _wrapErrors(() async {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        listSessions(includeArchived: includeArchived)
            .timeout(const Duration(seconds: 8))
            .catchError((_) => const <SessionSummary>[]),
        listWorkspaces()
            .timeout(const Duration(seconds: 8))
            .catchError((_) => const <String, dynamic>{'workspaces': <Object>[]}),
        getModels()
            .timeout(const Duration(seconds: 8))
            .catchError((_) => const <String, dynamic>{}),
        getAccount(fast: true)
            .timeout(const Duration(seconds: 6))
            .catchError((_) => const <String, dynamic>{}),
      ]);

      final sessions = results[0] as List<SessionSummary>;
      final workspaces = results[1] as Map<String, dynamic>;
      final models = results[2] as Map<String, dynamic>;
      final account = results[3] as Map<String, dynamic>;
      final caps = _cachedCapabilities ??
          _buildCapabilities(
            version: _lastDiscovery?.health?.version ?? '0.24.0',
            hostName: endpoint.baseUri!.host,
            installId: 'hermes-${endpoint.baseUri!.host}',
          );

      return _buildBootstrapPayload(
        caps: caps,
        sessions: sessions,
        workspaces: workspaces,
        models: models,
        account: account,
      );
    });
  }

  static Map<String, dynamic> _buildBootstrapPayload({
    required Capabilities caps,
    required List<SessionSummary> sessions,
    required Map<String, dynamic> workspaces,
    required Map<String, dynamic> models,
    required Map<String, dynamic> account,
  }) =>
      <String, dynamic>{
        'capabilities': <String, dynamic>{
          'v': caps.v,
          'bridgeVersion': caps.bridgeVersion,
          'bridgeMode': caps.bridgeMode,
          'dshVersion': caps.dshVersion,
          'bootId': caps.bootId,
          'host': <String, dynamic>{
            'name': caps.host.name,
            'platform': caps.host.platform,
            'arch': caps.host.arch,
            'isLocalAndroid': false,
          },
          'domains': <String, dynamic>{
            for (final entry in caps.domains.entries)
              entry.key: <String, dynamic>{
                'ok': entry.value.ok,
                'features': entry.value.features,
              },
          },
          'endpointsCount': caps.endpointsCount,
        },
        'sessionsOk': true,
        'sessions': <Map<String, dynamic>>[
          for (final s in sessions) _sessionSummaryToJson(s),
        ],
        'workspacesOk': true,
        'workspaces': workspaces['workspaces'] ?? const <Object>[],
        'modelsOk': true,
        'models': models,
        'accountOk': true,
        'account': account,
      };

  @override
  Future<OverviewSnapshot> getOverview() async {
    return _wrapErrors(() async {
      final caps = await getCapabilities();
      final sessions = await listSessions().catchError((_) => const <SessionSummary>[]);
      final account = await getAccount(fast: true).catchError((_) => const <String, dynamic>{});
      return OverviewSnapshot(
        v: caps.v,
        bootId: caps.bootId,
        bridgeVersion: caps.bridgeVersion,
        dshVersion: caps.dshVersion,
        host: caps.host,
        pendingInteractionsCount: _stream.pendingInteractions.length,
        activeStreamsCount: sessions.where((s) => s.running).length,
        account: account.isEmpty ? null : account,
        sessionsCount: sessions.length,
      );
    });
  }

  @override
  Future<WebTicket> createWebTicket({
    String? sessionId,
    String? navKind,
    String? navTarget,
  }) async {
    final targetUri = endpoint.resolveHttpUri('/');
    return WebTicket(
      ticket: '',
      expiresAt: DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
      authenticatedUrl: targetUri.toString(),
      sessionId: sessionId,
    );
  }

  // Fallback stubs (Hermes always runs full native protocol)
  @override
  Future<SessionSummary> createFallbackSession({
    String? workspaceId,
    String? title,
    bool ephemeral = false,
  }) =>
      createSession(workspaceId: workspaceId, title: title, ephemeral: ephemeral);

  @override
  Future<Map<String, dynamic>> sendFallbackPrompt(String sessionId, String text) =>
      sendMessage(sessionId, text: text);

  @override
  Future<Map<String, dynamic>> cancelFallbackSession(String sessionId) =>
      cancelSession(sessionId);

  @override
  Future<Map<String, dynamic>> deleteFallbackSession(
    String sessionId, {
    bool ephemeral = false,
  }) =>
      deleteSession(sessionId, ephemeral: ephemeral);

  @override
  Future<HelperInstallResult> installHelperBundle({
    String packageSpec = kOfficialGbridgeAcceleratedUrl,
    String? registryUrl,
    String? expectedSha256,
    String? officialReleaseTag,
    Future<Uint8List> Function(Uri uri)? fetchRemoteBytes,
    Duration pollTimeout = const Duration(seconds: 35),
    Duration pollInterval = const Duration(milliseconds: 900),
    void Function(String stage)? onProgress,
  }) async {
    throw const GbridgeException(
      status: 501,
      code: 'gbridge/endpoint_unsupported',
      message: 'Hermes 原生远程网关无需安装连接助手插件。',
    );
  }

  // ---------------------------------------------------------------------------
  // SDUI v1 (Hermes does not use DSH SDUI)
  // ---------------------------------------------------------------------------

  @override
  Future<List<SduiSurfaceMeta>> listSduiSurfaces() async =>
      const <SduiSurfaceMeta>[];

  @override
  Future<SduiView> getSduiView(String viewId, {String? sessionId}) async {
    throw const GbridgeException(
      status: 404,
      code: 'gbridge/endpoint_unsupported',
      message: 'Hermes 不使用 DSH SDUI 视图',
    );
  }

  @override
  Future<Map<String, dynamic>> invokeSduiAction(
    String viewId,
    String actionId, [
    Map<String, dynamic>? payload,
  ]) async =>
      const <String, dynamic>{'ok': false, 'unsupported': true};

  // ---------------------------------------------------------------------------
  // Chat, Sessions & Interactions
  // ---------------------------------------------------------------------------

  @override
  Future<List<SessionSummary>> listSessions({
    String? workspaceId,
    bool includeArchived = false,
  }) async {
    return _wrapErrors(() async {
      final byId = <String, HermesSession>{};
      final cronFallback = <HermesSession>[];

      void absorbSessions(
        List<HermesSession> rows, {
        bool isCronBucket = false,
      }) {
        for (final s in rows) {
          if (s.id.isEmpty || s.hidden || s.isInternalChild) continue;
          if (s.profile.trim().isNotEmpty) {
            _sessionProfileById[s.id] = s.profile.trim();
          }
          if (isCronBucket) {
            cronFallback.add(s);
          } else {
            byId.putIfAbsent(s.id, () => s);
          }
        }
      }

      List<HermesSession> parseSlice(Object? rawSlice) {
        final Object? rows = rawSlice is Map
            ? (rawSlice['sessions'] ?? rawSlice['items'])
            : rawSlice;
        if (rows is! List) return const <HermesSession>[];
        return asJsonMapList(rows)
            .map(HermesSession.fromJson)
            .where((s) => s.id.isNotEmpty)
            .toList(growable: false);
      }

      // 1. Primary path (matches official Hermes Desktop & Mobile):
      //    `GET /api/profiles/sessions/sidebar?recents_profile=all&recents_limit=100&recents_exclude=cron,subagent,tool,oneshot,kanban`
      //    This returns ALL user chats across all profiles (`recents` + `messaging`)
      //    without letting automated cron/background runs drown out real chats.
      var sidebarOk = false;
      try {
        final sidebarResp = await _client.profiles.getSidebar(
          recentsProfile: 'all',
          recentsLimit: 100,
          recentsExclude: _backgroundSessionSources,
          cronLimit: 15,
          messagingLimit: 50,
          messagingExclude: const <String>['cron', 'subagent', 'tool', 'oneshot'],
        );
        final sidebar = sidebarResp.data;
        sidebarOk = true;
        absorbSessions(parseSlice(sidebar['recents']));
        absorbSessions(parseSlice(sidebar['messaging']));
        // Older/flat response compatibility
        if (byId.isEmpty && sidebar['sessions'] is List) {
          absorbSessions(parseSlice(sidebar['sessions']));
        }
        absorbSessions(parseSlice(sidebar['cron']), isCronBucket: true);
      } on HermesException catch (e) {
        if (e.isUnauthorized || e.isForbidden) rethrow;
      }

      // 2. When includeArchived is true (GrassBag default), also fetch archived
      //    user chats across all profiles via `GET /api/profiles/sessions`.
      if (includeArchived && sidebarOk) {
        try {
          final archivedRows = await _client.sessions.listProfileSessions(
            profile: 'all',
            order: 'recent',
            archivedMode: 'only',
            excludeSources: _backgroundSessionSources,
            limit: 100,
          );
          absorbSessions(archivedRows.data);
        } on HermesException catch (e) {
          if (e.isUnauthorized || e.isForbidden) rethrow;
        } catch (_) {}
      }

      // 3. Fallback when sidebar failed or returned zero user chats:
      //    try cross-profile `/api/profiles/sessions`, then profile-scoped `/api/sessions`.
      if (byId.isEmpty) {
        try {
          final allProfileRows = await _client.sessions.listProfileSessions(
            profile: 'all',
            order: 'recent',
            archivedMode: includeArchived ? 'include' : 'exclude',
            excludeSources: _backgroundSessionSources,
            limit: 200,
          );
          absorbSessions(allProfileRows.data);
        } on HermesException catch (e) {
          if (e.isUnauthorized || e.isForbidden) rethrow;
        } catch (_) {}
      }

      if (byId.isEmpty) {
        try {
          final cached = await _client.sessions.listSessions(
            profile: _activeProfile,
            projectId: workspaceId,
            order: 'recent',
            archivedMode: includeArchived ? 'include' : 'exclude',
            excludeSources: _backgroundSessionSources,
            limit: 200,
          );
          absorbSessions(cached.data);
        } on HermesException catch (e) {
          if (e.isUnauthorized || e.isForbidden) rethrow;
          if (!sidebarOk) rethrow;
        }
      }

      // 4. Only surface cron runs in the main list if the host truly has ZERO
      //    normal/messaging user sessions so a brand-new host isn't blank.
      if (byId.isEmpty && cronFallback.isNotEmpty) {
        for (final s in cronFallback) {
          byId.putIfAbsent(s.id, () => s);
        }
      }

      Iterable<HermesSession> filtered = byId.values;
      if (!includeArchived) {
        filtered = filtered.where((s) => !s.archived);
      }
      if (workspaceId != null && workspaceId.trim().isNotEmpty) {
        final targetWs = workspaceId.trim();
        final wsCwd = _workspaceCwdById[targetWs];
        filtered = filtered.where(
          (s) =>
              s.projectId == targetWs ||
              (wsCwd != null && wsCwd.isNotEmpty && s.cwd == wsCwd),
        );
      }

      final summaries = filtered.map(_mapSessionSummary).toList(growable: false);
      summaries.sort(
        (a, b) => (b.updatedAt ?? 0).compareTo(a.updatedAt ?? 0),
      );
      return summaries;
    });
  }

  @override
  Future<SessionSummary> createSession({
    String? workspaceId,
    String? cwd,
    String? title,
    String? presetId,
    String? permission,
    String? provider,
    String? model,
    String? reasoningEffort,
    bool ephemeral = false,
    TemporaryModelChoice? temporaryModel,
  }) async {
    return _wrapErrors(() async {
      final resolvedCwd = cwd ?? (workspaceId != null ? _workspaceCwdById[workspaceId] : null);
      if (_client.gateway.isConnected) {
        final isCanonical = _client.gateway.lastReady?.sessionAuthority == true;
        final createParams = <String, dynamic>{
          if (_activeProfile != null) 'profile': _activeProfile,
          // Official `CanonicalCreateParams` only permits cli|tui|gui|acp|tool|oneshot.
          'source': 'gui',
          if (workspaceId != null && workspaceId.isNotEmpty)
            'project_id': workspaceId,
          if (resolvedCwd != null && resolvedCwd.isNotEmpty) 'cwd': resolvedCwd,
          if (title != null && title.isNotEmpty) 'title': title,
          if (provider != null && provider.isNotEmpty) 'provider': provider,
          if (model != null && model.isNotEmpty) 'model': model,
          if (reasoningEffort != null && reasoningEffort.isNotEmpty)
            (isCanonical ? 'reasoning' : 'reasoning_effort'): reasoningEffort,
          if (!isCanonical && ephemeral) 'close_on_disconnect': true,
        };
        Map<String, dynamic> res;
        try {
          res = await _client.gateway.requestMap('session.create', createParams);
        } on HermesException catch (e) {
          if (e.rpcCode == 4000 || e.rpcCode == 4001) {
            // Retry with minimal universal `session.create` parameters if an older
            // gateway rejects an optional field.
            res = await _client.gateway.requestMap(
              'session.create',
              <String, dynamic>{
                if (_activeProfile != null) 'profile': _activeProfile,
                'source': 'gui',
                if (resolvedCwd != null && resolvedCwd.isNotEmpty)
                  'cwd': resolvedCwd,
                if (title != null && title.isNotEmpty) 'title': title,
                if (provider != null && provider.isNotEmpty)
                  'provider': provider,
                if (model != null && model.isNotEmpty) 'model': model,
              },
            );
          } else {
            rethrow;
          }
        }
        final sid = (res['session_id'] ??
                res['stored_session_id'] ??
                res['id'] ??
                '')
            .toString();
        if (sid.isNotEmpty) {
          final gen = asIntOrNull(res['execution_generation']);
          final rev = asIntOrNull(res['revision']);
          if (_activeProfile != null && _activeProfile!.isNotEmpty) {
            _sessionProfileById[sid] = _activeProfile!;
          }
          _client.gateway.trackSession(
            sid,
            profile: _activeProfile,
            executionGeneration: gen,
            revision: rev,
          );
          return SessionSummary(
            id: sid,
            title: title?.trim().isNotEmpty == true ? title!.trim() : '新对话',
            workspaceId: workspaceId,
            cwd: resolvedCwd,
            lastModelProvider: provider,
            lastModelId: model,
            lastReasoningEffort: reasoningEffort,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
            ephemeral: ephemeral,
            raw: res,
          );
        }
      }
      // REST fallback if WS not yet connected
      final res = await _client.transport.requestJson(
        'POST',
        '/api/sessions',
        body: <String, dynamic>{
          if (_activeProfile != null) 'profile': _activeProfile,
          if (title != null) 'title': title,
          if (resolvedCwd != null) 'cwd': resolvedCwd,
          if (model != null) 'model': model,
          if (provider != null) 'provider': provider,
        },
      );
      final hs = HermesSession.fromJson(
        res['session'] is Map ? asJsonMap(res['session']) : res,
      );
      return _mapSessionSummary(hs);
    });
  }

  @override
  Future<List<Map<String, dynamic>>> searchSessions(
    String query, {
    int? limit,
  }) =>
      _wrapErrors(
        () => _client.sessions.searchSessions(
          query,
          profile: _activeProfile,
          limit: limit,
        ),
      );

  @override
  Future<Map<String, dynamic>> patchSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? pinned,
  }) =>
      _wrapErrors(
        () => _client.sessions.updateSession(
          sessionId,
          title: title,
          archived: archived,
          pinned: pinned,
          profile: _profileForSession(sessionId),
        ),
      );

  @override
  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    bool ephemeral = false,
    String? ephemeralLease,
  }) =>
      _wrapErrors(() async {
        final sessionProfile = _profileForSession(sessionId);
        _client.gateway.untrackSession(sessionId);
        _sessionProfileById.remove(sessionId);
        return _client.sessions.deleteSession(
          sessionId,
          profile: sessionProfile,
        );
      });

  @override
  Future<bool> confirmIdleChatInput(
    String sessionId, {
    required bool ephemeral,
  }) async =>
      true;

  @override
  Future<TurnsPage> getSessionTurns(
    String sessionId, {
    int limit = 40,
    String? before,
    bool withProjections = true,
    Set<String> checkRequestIds = const <String>{},
  }) async {
    return _wrapErrors(() async {
      // CRITICAL: Always resolve the session's owning profile so cross-profile
      // sessions never 404, and ALWAYS return `sessionId` verbatim (replacing
      // it with a descendant ID causes AppState's session-mismatch guard to
      // reject the load and render a blank chat screen!). Real Hermes
      // `GET /api/sessions/{id}/messages` already includes compression lineage
      // server-side via `include_lineage=True`.
      final sessionProfile = _profileForSession(sessionId);
      final beforeCursor = before != null ? int.tryParse(before) : null;

      final page = await _client.sessions.getMessagesPage(
        sessionId,
        profile: sessionProfile,
        limit: limit * 4,
        beforeCursor: beforeCursor,
        order: 'latest',
        includeCompacted: true,
      );

      // Best-effort attach live WS stream & execution_generation on initial open.
      if (beforeCursor == null && _client.gateway.isConnected) {
        unawaited(
          _client.sessions
              .resumeSessionRpc(
                sessionId,
                profile: sessionProfile,
                omitMessages: true,
              )
              .catchError((_) => const <String, dynamic>{}),
        );
      }

      final turns = _foldHermesMessagesToTurns(
        page.messages,
        sessionId: sessionId,
        onToolOutputCached: (callId, output) {
          _toolOutputCache['$sessionId::$callId'] = output;
        },
      );
      Map<String, dynamic>? projections;
      if (withProjections) {
        projections = await getSessionProjections(sessionId)
            .catchError((_) => const <String, dynamic>{});
      }
      return TurnsPage(
        sessionId: sessionId,
        turns: turns,
        hasMore: page.hasMore,
        nextCursor: page.nextCursor?.toString(),
        projections: (projections != null && projections.isNotEmpty)
            ? projections
            : null,
      );
    });
  }

  @override
  Future<Map<String, dynamic>> getToolOutput(
    String sessionId,
    String callId, {
    int? beforeSeq,
  }) async {
    final cached = _toolOutputCache['$sessionId::$callId'];
    if (cached != null) {
      return <String, dynamic>{'output': cached, 'callId': callId};
    }
    final rowId = int.tryParse(callId);
    if (rowId != null) {
      final msg = await _wrapErrors(
        () => _client.sessions.getMessageByRowId(
          sessionId,
          rowId,
          profile: _profileForSession(sessionId),
        ),
      );
      return <String, dynamic>{'output': msg.content, 'callId': callId};
    }
    return const <String, dynamic>{'output': ''};
  }

  @override
  Future<({bool current, bool accepted})> checkTemporaryOwner(
    String sessionId, {
    required String lease,
    String? requestId,
  }) async =>
      (current: true, accepted: false);

  @override
  Future<Map<String, dynamic>> sendMessage(
    String sessionId, {
    required String text,
    String mode = 'auto',
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? references,
    String? clientRequestId,
    bool? clearQueue,
    bool ephemeral = false,
    String? ephemeralLease,
  }) async {
    return _wrapErrors(() async {
      final sessionProfile = _profileForSession(sessionId);
      _client.gateway.trackSession(sessionId, profile: sessionProfile);

      // Process multimodal attachments (upload via multipart or attach_bytes).
      final attachedRefs = <Map<String, dynamic>>[];
      if (attachments != null && attachments.isNotEmpty) {
        for (final att in attachments) {
          final uploaded = await _uploadHermesAttachment(sessionId, att);
          if (uploaded != null) attachedRefs.add(uploaded);
        }
      }

      if (mode == 'steer') {
        return _client.gateway.steerSession(
          sessionId,
          text,
          profile: sessionProfile,
        );
      }
      if (mode == 'redirect') {
        return _client.gateway.redirectSession(
          sessionId,
          text,
          profile: sessionProfile,
        );
      }
      if (mode == 'btw') {
        try {
          return await _client.gateway.requestMap('prompt.btw', <String, dynamic>{
            'session_id': sessionId,
            'text': text,
            if (attachedRefs.isNotEmpty) 'attachments': attachedRefs,
          });
        } on HermesException catch (e) {
          if (e.rpcCode == -32601) {
            return _client.chat.sendBtw(
              sessionId,
              text,
              profile: sessionProfile,
            );
          }
          rethrow;
        }
      }
      if (mode == 'background') {
        return _client.gateway.requestMap('prompt.background', <String, dynamic>{
          'session_id': sessionId,
          'text': text,
          if (attachedRefs.isNotEmpty) 'attachments': attachedRefs,
        });
      }

      final params = <String, dynamic>{
        'session_id': sessionId,
        'text': text,
        if (mode == 'queue') 'queued': true,
        if (sessionProfile != null) 'profile': sessionProfile,
        if (attachedRefs.isNotEmpty) 'attachments': attachedRefs,
        if (clientRequestId != null && clientRequestId.isNotEmpty)
          'submission_id': clientRequestId,
      };
      try {
        return await _client.gateway.requestMap('prompt.submit', params);
      } on HermesException catch (e) {
        if (e.rpcCode == -32601) {
          return _client.chat.sendMessage(
            sessionId,
            text,
            attachments: attachedRefs.isEmpty ? null : attachedRefs,
            profile: sessionProfile,
          );
        }
        rethrow;
      }
    });
  }

  /// Edits and re-sends from a specific message row using Hermes `truncate_before_row_id`.
  Future<Map<String, dynamic>> editAndResendPrompt(
    String sessionId, {
    required int truncateBeforeRowId,
    required String text,
  }) =>
      _wrapErrors(
        () => _client.gateway.requestMap('prompt.submit', <String, dynamic>{
          'session_id': sessionId,
          'text': text,
          'truncate_before_row_id': truncateBeforeRowId,
          'confirm_truncate': true,
        }),
      );

  @override
  Future<Map<String, dynamic>> cancelSession(
    String sessionId, {
    bool clearQueue = false,
    bool ephemeral = false,
    String? ephemeralLease,
  }) async {
    return _wrapErrors(() async {
      final res = await _client.gateway.interruptSession(sessionId);
      if (clearQueue) {
        await _client.gateway
            .requestMap('prompt.cancel', <String, dynamic>{'session_id': sessionId})
            .catchError((_) => _client.gateway.cancelPrompt(sessionId))
            .catchError((_) => const <String, dynamic>{});
      }
      return res;
    });
  }

  @override
  Future<bool> moveQueuedTurnFirst(
    String sessionId, {
    required String id,
    required List<String> expected,
    required String bootId,
    required bool ephemeral,
    String? ephemeralLease,
  }) async {
    try {
      await _client.gateway.requestMap('prompt.steer_queued', <String, dynamic>{
        'session_id': sessionId,
        'admission_id': id,
      });
      return true;
    } catch (_) {
      try {
        await _client.gateway.steerQueuedPrompt(sessionId, id);
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  @override
  Future<Map<String, dynamic>> updateQueue(
    String sessionId,
    Map<String, dynamic> body, {
    bool ephemeral = false,
  }) async {
    return _wrapErrors(() async {
      final action = (body['action'] ?? '').toString().trim().toLowerCase();
      final itemId = (body['id'] ?? body['admissionId'] ?? '').toString();
      if (action == 'delete' || action == 'cancel' || action == 'remove') {
        try {
          return await _client.gateway.requestMap('prompt.cancel', <String, dynamic>{
            'session_id': sessionId,
            if (itemId.isNotEmpty) 'admission_id': itemId,
          });
        } catch (_) {
          return _client.gateway.cancelPrompt(sessionId, promptId: itemId);
        }
      }
      if (action == 'edit' || action == 'replace') {
        final text = (body['text'] ?? '').toString();
        try {
          return await _client.gateway.requestMap('prompt.replace_queued', <String, dynamic>{
            'session_id': sessionId,
            'admission_id': itemId,
            'submission_id': itemId,
            'text': text,
          });
        } catch (_) {
          return _client.gateway.replaceQueuedPrompt(sessionId, itemId, text);
        }
      }
      if (action == 'steer') {
        try {
          return await _client.gateway.requestMap('prompt.steer_queued', <String, dynamic>{
            'session_id': sessionId,
            'admission_id': itemId,
          });
        } catch (_) {
          return _client.gateway.steerQueuedPrompt(sessionId, itemId);
        }
      }
      return const <String, dynamic>{'ok': true};
    });
  }

  @override
  Future<Map<String, dynamic>> forkSession(
    String sessionId, {
    String? turnId,
    int? atSeq,
    String? title,
    bool replaceEphemeral = false,
  }) =>
      _wrapErrors(() async {
        if (_client.gateway.isConnected) {
          try {
            return await _client.gateway.requestMap(
              atSeq == null ? 'session.branch_whole' : 'session.branch',
              <String, dynamic>{
                'session_id': sessionId,
                if (title != null) 'name': title,
                if (atSeq != null) 'count': atSeq,
              },
            );
          } on HermesException catch (e) {
            if (e.rpcCode != -32601) rethrow;
          }
        }
        return _client.sessions.branchSession(
          sessionId,
          atRowId: atSeq,
          title: title,
          profile: _activeProfile,
        );
      });

  /// Hermes-specific session undo, compress & approval rule helpers.
  Future<Map<String, dynamic>> undoSession(String sessionId) => _wrapErrors(
        () => _client.sessions.undoSession(sessionId, profile: _activeProfile),
      );

  Future<Map<String, dynamic>> compressSession(String sessionId) => _wrapErrors(
        () => _client.sessions.compressSession(sessionId, profile: _activeProfile),
      );

  Future<Map<String, dynamic>> saveApprovalRule(
    String sessionId,
    String requestId,
  ) =>
      _wrapErrors(
        () => _client.gateway.requestMap('approval.save_rule', <String, dynamic>{
          'session_id': sessionId,
          'request_id': requestId,
        }),
      );

  Future<Map<String, dynamic>> lockClarifyAnswer(
    String requestId,
    String questionId,
    Object answer,
  ) =>
      _wrapErrors(
        () => _client.gateway.requestMap('clarify.lock', <String, dynamic>{
          'request_id': requestId,
          'question_id': questionId,
          'answer': answer,
        }),
      );

  @override
  Future<Map<String, dynamic>> exportSessionMarkdown(String sessionId) =>
      _wrapErrors(
        () => _client.sessions.exportSession(
          sessionId,
          format: 'markdown',
          profile: _activeProfile,
        ),
      );

  @override
  Future<Uint8List> exportSessionZip(
    String sessionId, {
    bool includeDescendants = true,
  }) async {
    final jsonMap = await _wrapErrors(
      () => _client.sessions.exportSession(
        sessionId,
        format: 'json',
        profile: _activeProfile,
      ),
    );
    return Uint8List.fromList(utf8.encode(jsonEncode(jsonMap)));
  }

  @override
  Future<Map<String, dynamic>> listMessageFeedback(String sessionId) async =>
      const <String, dynamic>{'feedback': <Object>[]};

  @override
  Future<Map<String, dynamic>> putMessageFeedback(
    String sessionId, {
    required String messageId,
    required String rating,
    String? comment,
    String? ifVersion,
  }) async {
    final rowId = int.tryParse(messageId);
    if (_client.gateway.isConnected && rowId != null) {
      return _wrapErrors(
        () => _client.gateway.requestMap('message.react', <String, dynamic>{
          'session_id': sessionId,
          'row_id': rowId,
          'emoji': rating == 'up' || rating == 'like' ? '👍' : '👎',
        }),
      );
    }
    return const <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> deleteMessageFeedback(
    String sessionId, {
    required String messageId,
    String? ifVersion,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> getSessionReferences(
    String sessionId, {
    String query = '',
  }) async {
    if (_client.gateway.isConnected) {
      try {
        final res = await _client.gateway.requestMap('complete.path', <String, dynamic>{
          'session_id': sessionId,
          'query': query,
        });
        return <String, dynamic>{
          'references': res['items'] ?? res['completions'] ?? const <Object>[],
        };
      } catch (_) {}
    }
    return const <String, dynamic>{'references': <Object>[]};
  }

  @override
  Future<Map<String, dynamic>> listCommands({String? sessionId}) async {
    return _wrapErrors(() async {
      if (_client.gateway.isConnected) {
        try {
          final catalog = await _client.gateway.requestMap('commands.catalog');
          final raw = catalog['commands'] ?? catalog['items'];
          if (raw is List) {
            return <String, dynamic>{'commands': raw};
          }
        } catch (_) {}
      }
      final list = await _client.chat
          .listSlashCommands(profile: _activeProfile)
          .catchError((_) => const <Map<String, dynamic>>[]);
      return <String, dynamic>{'commands': list};
    });
  }

  @override
  Future<Map<String, dynamic>> listSkills({String? sessionId}) async {
    return _wrapErrors(() async {
      final list = await _client.skills.listSkills(profile: _activeProfile);
      return <String, dynamic>{
        'skills': <Map<String, dynamic>>[
          for (final s in list)
            <String, dynamic>{
              'name': s.name,
              'description': s.description,
              'source': s.source,
              'enabled': s.enabled,
              'locked': s.locked,
              if (s.path != null) 'path': s.path,
            },
        ],
      };
    });
  }

  @override
  Future<Uint8List> downloadAttachment(
    String attachmentId, {
    String? sessionId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
  }) async {
    return _wrapErrors(() async {
      final res = attachmentId.contains('/')
          ? await _client.files.downloadMedia(attachmentId)
          : await _client.files.downloadManagedFile(
              attachmentId,
              profile: _activeProfile,
            );
      return res.bytes;
    });
  }

  @override
  Future<Map<String, dynamic>> getSessionGoals(String sessionId) async {
    if (_client.gateway.isConnected) {
      try {
        return await _client.gateway.requestMap(
          'session.control.read',
          <String, dynamic>{'session_id': sessionId},
        );
      } catch (_) {}
    }
    return const <String, dynamic>{'goals': <Object>[]};
  }

  @override
  Future<Map<String, dynamic>> mutateSessionGoal(
    String sessionId, {
    required String action,
    Map<String, dynamic> payload = const <String, dynamic>{},
  }) async {
    if (_client.gateway.isConnected) {
      return _wrapErrors(
        () => _client.gateway.requestMap('session.control', <String, dynamic>{
          'session_id': sessionId,
          'action': action,
          'args': payload,
        }),
      );
    }
    return const <String, dynamic>{'ok': false};
  }

  @override
  Future<Map<String, dynamic>> executeSlashCommand(
    String sessionId, {
    required String command,
    Map<String, dynamic>? args,
    bool ephemeral = false,
  }) async {
    return _wrapErrors(() async {
      try {
        return await _client.gateway.requestMap('slash.exec', <String, dynamic>{
          'session_id': sessionId,
          'command': command,
          if (args != null) 'args': args,
        });
      } on HermesException catch (e) {
        if (e.rpcCode == -32601) {
          return _client.chat.executeSlashCommand(
            sessionId,
            command,
            profile: _activeProfile,
          );
        }
        rethrow;
      }
    });
  }

  @override
  Future<List<PendingInteraction>> listPendingInteractions() async =>
      _stream.pendingInteractions;

  @override
  Future<Map<String, dynamic>> respondInteraction(
    String interactionId, {
    Object? decision,
    Object? answers,
    Map<String, dynamic>? outcome,
    String? sessionId,
    String? callId,
  }) =>
      _wrapErrors(
        () => _stream.resolvePendingInteraction(
          interactionId,
          decision: decision,
          answers: answers,
          outcome: outcome,
          sessionId: sessionId,
        ),
      );

  @override
  Future<Map<String, dynamic>> getPermissionsCatalog() async =>
      const <String, dynamic>{
        'presets': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'ask',
            'name': '安全询问 (Ask)',
            'description': '危险命令与敏感文件写入前弹出审批确认',
          },
          <String, dynamic>{
            'id': 'smart',
            'name': '智能审批 (Smart)',
            'description': '自动放行安全只读操作，高风险命令触发审批',
          },
          <String, dynamic>{
            'id': 'yolo',
            'name': '全自动放行 (YOLO)',
            'description': '自动批准所有工具执行（高风险）',
          },
        ],
      };

  // ---------------------------------------------------------------------------
  // Workspaces, Files, Terminals, Subagents, Jobs & Schedules
  // ---------------------------------------------------------------------------

  @override
  Future<Map<String, dynamic>> listWorkspaces() async {
    return _wrapErrors(() async {
      final workspaces = <Map<String, dynamic>>[];
      try {
        final projects = await _client.sessions.listProjects(profile: _activeProfile);
        for (final p in projects.data) {
          final path = p.primaryCwd ?? (p.folders.isNotEmpty ? p.folders.first : '/');
          _workspaceCwdById[p.id] = path;
          workspaces.add(<String, dynamic>{
            'id': p.id,
            'name': p.name,
            'path': path,
            'cwd': path,
            'folders': p.folders,
          });
        }
      } on HermesException catch (e) {
        if (!e.isNotFound) rethrow;
      }
      if (workspaces.isEmpty) {
        try {
          final res = await _client.transport.requestJson(
            'GET',
            '/api/chat/workspaces',
            query: const <String, String>{'scan': '0'},
          );
          final rawList = asJsonMapList(res['workspaces'] ?? res['data']);
          for (var i = 0; i < rawList.length; i++) {
            final item = rawList[i];
            final path = (item['path'] ?? item['cwd'] ?? '').toString();
            final id = (item['id'] ?? 'ws-$i').toString();
            if (path.isNotEmpty) _workspaceCwdById[id] = path;
            workspaces.add(<String, dynamic>{
              'id': id,
              'name': (item['name'] ?? path.split('/').last).toString(),
              'path': path,
              'cwd': path,
            });
          }
        } catch (_) {}
      }
      return <String, dynamic>{'workspaces': workspaces};
    });
  }

  @override
  Future<Map<String, dynamic>> createWorkspace({
    required String path,
    String? name,
  }) async {
    return _wrapErrors(() async {
      final project = await _client.sessions.createProject(
        name: name?.trim().isNotEmpty == true ? name!.trim() : path.split('/').last,
        primaryCwd: path,
        folders: <String>[path],
        profile: _activeProfile,
      );
      _workspaceCwdById[project.id] = path;
      return <String, dynamic>{
        'workspace': <String, dynamic>{
          'id': project.id,
          'name': project.name,
          'path': path,
        },
      };
    });
  }

  @override
  Future<Map<String, dynamic>> patchWorkspace(
    String workspaceId, {
    String? name,
    String? beforeId,
  }) =>
      _wrapErrors(
        () => _client.sessions.updateProject(
          workspaceId,
          <String, dynamic>{if (name != null) 'name': name},
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> deleteWorkspace(String workspaceId) =>
      _wrapErrors(() async {
        _workspaceCwdById.remove(workspaceId);
        return _client.sessions.deleteProject(
          workspaceId,
          profile: _activeProfile,
        );
      });

  @override
  Future<Map<String, dynamic>> browseFs({String? path}) async {
    return _wrapErrors(() async {
      final target = (path == null || path.trim().isEmpty) ? '.' : path.trim();
      final entries = await _client.files.listDirectory(
        target,
        profile: _activeProfile,
      );
      return <String, dynamic>{
        'path': target,
        'entries': <Map<String, dynamic>>[
          for (final e in entries)
            <String, dynamic>{
              'name': e.name,
              'path': e.path,
              'isDir': e.isDir,
              'type': e.isDir ? 'directory' : 'file',
              if (e.size != null) 'size': e.size,
              if (e.modifiedAt != null) 'modifiedAt': e.modifiedAt,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> mkdirFs({
    required String path,
    String? name,
  }) =>
      _wrapErrors(
        () => _client.transport.requestJson(
          'POST',
          '/api/files/mkdir',
          body: <String, dynamic>{
            'path': name != null && name.isNotEmpty ? '$path/$name' : path,
          },
        ),
      );

  @override
  Future<Uint8List> renderOfficePreview(
    String workspaceId, {
    required String path,
  }) async =>
      Uint8List(0);

  @override
  Future<Map<String, dynamic>> listTerminalShells({String? sessionId}) async =>
      const <String, dynamic>{'shells': <String>['/bin/bash', '/bin/zsh', '/bin/sh']};

  @override
  Future<Map<String, dynamic>> patchTerminal(
    String terminalId, {
    String? sessionId,
    String? title,
    int? cols,
    int? rows,
    bool? retain,
  }) async {
    if (cols != null && rows != null) {
      _stream.sendTerminalResize(terminalId, cols, rows);
    }
    return <String, dynamic>{'ok': true, 'terminalId': terminalId};
  }

  @override
  Future<Map<String, dynamic>> getSessionProjections(String sessionId) async {
    return _wrapErrors(() async {
      final sessionProfile = _profileForSession(sessionId);
      final values = <String, dynamic>{};
      try {
        final ctx = await _client.sessions.getContextBreakdown(
          sessionId,
          profile: sessionProfile,
        );
        if (ctx.contextWindow > 0 || ctx.totalTokens > 0) {
          values['tokenUsage'] = <String, dynamic>{
            'inputTokens': ctx.totalTokens,
            'outputTokens': 0,
            'contextWindow': ctx.contextWindow,
          };
          values['contextBreakdown'] = ctx.categories;
          values['contextFiles'] = ctx.contextFiles;
        }
      } catch (_) {}
      try {
        final subs = await _client.ops.listSubagents(
          sessionId: sessionId,
          profile: sessionProfile,
        );
        if (subs.isNotEmpty) {
          values['subagents'] = <Map<String, dynamic>>[
            for (final s in subs)
              <String, dynamic>{
                'id': s.subagentId,
                'sessionId': s.childSessionId ?? s.subagentId,
                'name': s.goal.isNotEmpty ? s.goal : s.subagentId,
                'role': 'subagent',
                'status': s.status,
                'running': s.status == 'running',
                'summary': s.goal,
                if (s.model != null) 'model': s.model,
              },
          ];
        }
      } catch (_) {}
      return <String, dynamic>{'values': values};
    });
  }

  @override
  Future<Map<String, dynamic>> promptSubagent(
    String subagentId, {
    required String text,
    String? parentSessionId,
    String delivery = 'steer',
  }) =>
      _wrapErrors(() => _client.ops.steerSubagentRpc(subagentId, text));

  @override
  Future<Map<String, dynamic>> interruptSubagent(
    String subagentId, {
    String? parentSessionId,
  }) =>
      _wrapErrors(() => _client.ops.interruptSubagentRpc(subagentId));

  @override
  Future<Map<String, dynamic>> listJobs({String? sessionId}) async {
    return _wrapErrors(() async {
      final procs = await _client.ops
          .listBackgroundProcesses(profile: _activeProfile)
          .catchError((_) => const <Map<String, dynamic>>[]);
      return <String, dynamic>{'jobs': procs};
    });
  }

  @override
  Future<Map<String, dynamic>> killJob(String jobId, {String? sessionId}) =>
      _wrapErrors(() => _client.ops.killBackgroundProcess(jobId));

  @override
  Future<Map<String, dynamic>> listSchedules() async {
    return _wrapErrors(() async {
      final jobs = await _client.cron.listJobs(profile: _activeProfile);
      return <String, dynamic>{
        'schedules': <Map<String, dynamic>>[
          for (final j in jobs)
            <String, dynamic>{
              'id': j.id,
              'name': j.name,
              'prompt': j.prompt,
              'schedule': j.schedule,
              'cron': j.schedule,
              'enabled': j.enabled && !j.paused,
              'paused': j.paused,
              'pinned': j.pinned,
              'profile': j.profile,
              if (j.deliver != null) 'deliver': j.deliver,
              if (j.deliver != null) 'deliveryTarget': j.deliver,
              if (j.failureDeliver != null) 'failureDeliver': j.failureDeliver,
              if (j.timezone != null) 'timezone': j.timezone,
              if (j.model != null) 'model': j.model,
              if (j.provider != null) 'provider': j.provider,
              if (j.lastRunAt != null) 'lastRunAt': j.lastRunAt,
              if (j.nextRunAt != null) 'nextRunAt': j.nextRunAt,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> createSchedule(Map<String, dynamic> body) async {
    return _wrapErrors(() async {
      final created = await _client.cron.createJob(
        body,
        profile: _activeProfile,
      );
      return <String, dynamic>{'ok': true, 'id': created.id, 'job': created.raw};
    });
  }

  @override
  Future<Map<String, dynamic>> pruneInactiveSchedules() async =>
      const <String, dynamic>{'ok': true, 'pruned': 0};

  @override
  Future<Map<String, dynamic>> getScheduleHistory(String scheduleId) async {
    return _wrapErrors(() async {
      final runs = await _client.cron.listJobRuns(
        scheduleId,
        profile: _activeProfile,
      );
      return <String, dynamic>{
        'runs': <Map<String, dynamic>>[
          for (final r in runs)
            <String, dynamic>{
              'id': r.id,
              'status': r.status,
              if (r.startedAt != null) 'startedAt': r.startedAt,
              if (r.finishedAt != null) 'finishedAt': r.finishedAt,
              if (r.sessionId != null) 'sessionId': r.sessionId,
              if (r.error != null) 'error': r.error,
              if (r.outputPreview != null) 'outputPreview': r.outputPreview,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> patchSchedule(
    String scheduleId,
    Map<String, dynamic> body,
  ) async {
    return _wrapErrors(() async {
      if (body.length == 1 && body.containsKey('enabled')) {
        return body['enabled'] == true
            ? _client.cron.resumeJob(scheduleId, profile: _activeProfile)
            : _client.cron.pauseJob(scheduleId, profile: _activeProfile);
      }
      if (body['action'] == 'cancel') {
        return _client.cron.cancelJob(scheduleId, profile: _activeProfile);
      }
      return _client.cron.updateJob(
        scheduleId,
        body,
        profile: _activeProfile,
      );
    });
  }

  @override
  Future<Map<String, dynamic>> deleteSchedule(String scheduleId) =>
      _wrapErrors(
        () => _client.cron.deleteJob(scheduleId, profile: _activeProfile),
      );

  @override
  Future<Map<String, dynamic>> runScheduleNow(String scheduleId) =>
      _wrapErrors(
        () => _client.cron.triggerJob(scheduleId, profile: _activeProfile),
      );

  @override
  Future<Map<String, dynamic>> getWorkspaceFileTree(
    String workspaceId, {
    String? path,
    String? sessionId,
  }) async {
    final targetPath = _resolveWorkspacePath(workspaceId, path);
    return browseFs(path: targetPath);
  }

  @override
  Future<WorkspaceSearchResult> searchWorkspaceFiles(
    String workspaceId, {
    required String query,
    bool regex = false,
    bool caseSensitive = false,
    String? glob,
    int? maxResults,
    String? path,
    String? sessionId,
    Future<void>? cancelSignal,
  }) async {
    return _wrapErrors(() async {
      final sw = Stopwatch()..start();
      final results = await _client.sessions
          .searchSessions(query, profile: _activeProfile, limit: maxResults ?? 30)
          .catchError((_) => const <Map<String, dynamic>>[]);
      sw.stop();
      final matches = <WorkspaceSearchMatch>[
        for (final r in results)
          WorkspaceSearchMatch(
            path: (r['path'] ?? r['title'] ?? r['session_id'] ?? '').toString(),
            line: asIntOrNull(r['line'] ?? r['row_id']) ?? 1,
            column: 1,
            text: (r['snippet'] ?? r['preview'] ?? r['text'] ?? '').toString(),
          ),
      ];
      return WorkspaceSearchResult(
        ok: true,
        query: query,
        engine: 'hermes-fts5',
        truncated: false,
        durationMs: sw.elapsedMilliseconds,
        totalMatches: matches.length,
        matches: matches,
      );
    });
  }

  @override
  Future<Map<String, dynamic>> readWorkspaceFile(
    String workspaceId,
    String path, {
    int? offset,
    int? limit,
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final fullPath = _resolveWorkspacePath(workspaceId, path);
      try {
        return await _client.transport.requestJson(
          'GET',
          '/api/fs/read-text',
          query: <String, String>{
            'path': fullPath,
            if (_activeProfile != null) 'profile': _activeProfile!,
          },
        );
      } on HermesException catch (e) {
        if (!e.isNotFound) rethrow;
        return _client.files.readWorkspaceFile(fullPath, profile: _activeProfile);
      }
    });
  }

  @override
  Future<Uint8List> readWorkspaceFileBytes(
    String workspaceId,
    String path, {
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final fullPath = _resolveWorkspacePath(workspaceId, path);
      final res = await _client.transport.downloadBytes(
        '/api/fs/download',
        query: <String, String>{
          'path': fullPath,
          if (_activeProfile != null) 'profile': _activeProfile!,
        },
      );
      return res.bytes;
    });
  }

  @override
  Future<Map<String, dynamic>> listWorkspaceArchive(
    String workspaceId,
    String path, {
    String? sessionId,
    int? maxEntries,
  }) async =>
      const <String, dynamic>{'entries': <Object>[]};

  @override
  Future<Uint8List> readWorkspaceArchiveEntry(
    String workspaceId,
    String path, {
    required String entry,
    String? sessionId,
  }) async =>
      Uint8List(0);

  @override
  Future<Map<String, dynamic>> getWorkspaceFileChanges(
    String workspaceId, {
    String? sessionId,
    String? scope,
  }) async {
    return _wrapErrors(() async {
      final cwd = _resolveWorkspacePath(workspaceId, null);
      return _client.files.getGitDiff(
        cwd: cwd,
        staged: scope == 'staged',
        profile: _activeProfile,
      );
    });
  }

  @override
  Future<Map<String, dynamic>> writeWorkspaceFile(
    String workspaceId, {
    required String path,
    required String content,
    String? encoding,
    num? expectedMtimeMs,
    bool createParents = true,
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final fullPath = _resolveWorkspacePath(workspaceId, path);
      try {
        return await _client.transport.requestJson(
          'POST',
          '/api/fs/write-text',
          body: <String, dynamic>{'path': fullPath, 'content': content},
        );
      } on HermesException catch (e) {
        if (!e.isNotFound) rethrow;
        return _client.files.writeWorkspaceFile(
          fullPath,
          content,
          profile: _activeProfile,
        );
      }
    });
  }

  @override
  Future<Map<String, dynamic>> mutateWorkspaceFile(
    String workspaceId, {
    required String action,
    required String path,
    String? newPath,
    String? content,
    bool overwrite = false,
    bool recursive = true,
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final fullPath = _resolveWorkspacePath(workspaceId, path);
      if (action == 'rename' && newPath != null) {
        return _client.transport.requestJson(
          'POST',
          '/api/fs/rename',
          body: <String, dynamic>{
            'from': fullPath,
            'to': _resolveWorkspacePath(workspaceId, newPath),
          },
        );
      }
      if (action == 'delete') {
        return _client.transport.requestJson(
          'DELETE',
          '/api/files',
          query: <String, String>{'path': fullPath},
        );
      }
      if (action == 'mkdir') {
        return mkdirFs(path: fullPath);
      }
      return const <String, dynamic>{'ok': true};
    });
  }

  @override
  Future<Map<String, dynamic>> getWorkspaceGitStatus(
    String workspaceId, {
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.getGitStatus(
          cwd: _resolveWorkspacePath(workspaceId, null),
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> stageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.stageGitFiles(
          cwd: _resolveWorkspacePath(workspaceId, null),
          paths: paths ?? const <String>[],
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> unstageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.unstageGitReviewFiles(
          cwd: _resolveWorkspacePath(workspaceId, null),
          paths: paths ?? const <String>[],
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> discardWorkspaceGit(
    String workspaceId, {
    required List<String> paths,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.revertGitReviewFiles(
          cwd: _resolveWorkspacePath(workspaceId, null),
          paths: paths,
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> commitWorkspaceGit(
    String workspaceId, {
    required String message,
    bool stageAll = false,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.commitGitChanges(
          cwd: _resolveWorkspacePath(workspaceId, null),
          message: message,
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> pushWorkspaceGit(
    String workspaceId, {
    String? remote,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.pushGitReview(
          cwd: _resolveWorkspacePath(workspaceId, null),
          remote: remote,
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> checkoutWorkspaceGit(
    String workspaceId, {
    required String branch,
    bool create = false,
    String? sessionId,
  }) =>
      _wrapErrors(
        () => _client.files.switchGitBranch(
          cwd: _resolveWorkspacePath(workspaceId, null),
          branch: branch,
          create: create,
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> listWorkspaceCheckpoints(
    String workspaceId, {
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final sid = sessionId ?? workspaceId;
      if (_client.gateway.isConnected) {
        try {
          final res = await _client.gateway.requestMap(
            'rollback.list',
            <String, dynamic>{'session_id': sid},
          );
          if (res['checkpoints'] is List) return res;
        } catch (_) {}
      }
      final list = await _client.sessions.listRollbackCheckpoints(
        sid,
        profile: _activeProfile,
      );
      return <String, dynamic>{
        'checkpoints': <Map<String, dynamic>>[
          for (final c in list)
            <String, dynamic>{
              'id': c.hash,
              'hash': c.hash,
              'label': c.summary,
              if (c.timestamp != null) 'createdAt': c.timestamp,
              'files': c.files,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> createWorkspaceCheckpoint(
    String workspaceId, {
    String? label,
    String? sessionId,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<WorkspaceCheckpointDiffResult> getWorkspaceCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  }) async {
    return _wrapErrors(() async {
      final sid = sessionId ?? workspaceId;
      Map<String, dynamic> raw;
      if (_client.gateway.isConnected) {
        try {
          raw = await _client.gateway.requestMap(
            checkpointId == 'session' ? 'rollback.session_diff' : 'rollback.diff',
            <String, dynamic>{
              'session_id': sid,
              if (checkpointId != 'session') 'hash': checkpointId,
            },
          );
        } catch (_) {
          raw = await _client.sessions.previewRollback(
            sid,
            checkpointId,
            profile: _activeProfile,
          );
        }
      } else {
        raw = await _client.sessions.previewRollback(
          sid,
          checkpointId,
          profile: _activeProfile,
        );
      }
      return WorkspaceCheckpointDiffResult.fromJson(<String, dynamic>{
        'checkpointId': checkpointId,
        ...raw,
      });
    });
  }

  @override
  Future<WorkspaceCheckpointDiffResult> getCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  }) =>
      getWorkspaceCheckpointDiff(
        workspaceId,
        checkpointId,
        sessionId: sessionId,
        cancelSignal: cancelSignal,
      );

  @override
  Future<Map<String, dynamic>> restoreWorkspaceCheckpoint(
    String workspaceId, {
    required String checkpointId,
    List<String>? paths,
    bool skipAutoBackup = false,
    String? sessionId,
  }) async {
    return _wrapErrors(() async {
      final sid = sessionId ?? workspaceId;
      if (_client.gateway.isConnected) {
        try {
          return await _client.gateway.requestMap('rollback.restore', <String, dynamic>{
            'session_id': sid,
            'hash': checkpointId,
            if (paths != null && paths.isNotEmpty) 'paths': paths,
          });
        } catch (_) {}
      }
      return _client.sessions.executeRollback(
        sid,
        checkpointId,
        profile: _activeProfile,
      );
    });
  }

  @override
  Future<Map<String, dynamic>> deleteWorkspaceCheckpoint(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> listListeningPorts() async =>
      const <String, dynamic>{'ports': <Object>[]};

  @override
  Future<PreviewHttpResult> proxyPreviewHttp(
    int port,
    String subPath, {
    String method = 'GET',
    Map<String, String>? query,
    String? rawQuery,
    Uint8List? bodyBytes,
    String? contentType,
  }) async {
    throw const GbridgeException(
      status: 501,
      code: 'gbridge/endpoint_unsupported',
      message: 'Hermes 远程主机暂不支持端口预览代理',
    );
  }

  @override
  Future<Map<String, dynamic>> uploadTemporaryFile(
    String sessionId, {
    required String lease,
    required String name,
    required String data,
  }) async {
    final bytes = base64Decode(data);
    return _wrapErrors(
      () => _client.chat.uploadAttachment(
        filename: name,
        bytes: Uint8List.fromList(bytes),
        sessionId: sessionId,
        profile: _activeProfile,
      ),
    );
  }

  @override
  Future<Uint8List> uploadBinary(
    Uint8List bytes, {
    required String filename,
    String? sessionId,
    String contentType = 'application/octet-stream',
    bool ephemeral = false,
  }) async {
    final res = await _wrapErrors(
      () => _client.chat.uploadAttachment(
        filename: filename,
        bytes: bytes,
        contentType: contentType,
        sessionId: sessionId,
        profile: _activeProfile,
      ),
    );
    return Uint8List.fromList(utf8.encode(jsonEncode(res)));
  }

  @override
  Future<Map<String, dynamic>> listTerminals({String? sessionId}) async =>
      <String, dynamic>{'terminals': _stream.listAttachedTerminals()};

  @override
  Future<Map<String, dynamic>> createTerminal({
    String? cwd,
    String? shell,
    String? sessionId,
    int? cols,
    int? rows,
  }) async {
    return _wrapErrors(() async {
      final termId = 'hermes-pty-${++_terminalSeq}';
      final socket = await _client.files.openHostTerminal(
        sessionId: _stream.hostTerminalSessionId(termId),
        cwd: cwd,
        profile: _activeProfile,
      );
      _stream.attachHostTerminal(termId, socket);
      if (cols != null && rows != null) {
        socket.resize(cols: cols, rows: rows);
      }
      return <String, dynamic>{
        'terminal': <String, dynamic>{
          'id': termId,
          'terminalId': termId,
          'title': 'Hermes Host PTY',
          'status': 'running',
        },
        'terminalId': termId,
      };
    });
  }

  @override
  Future<Map<String, dynamic>> closeTerminal(
    String terminalId, {
    String? sessionId,
  }) async {
    await _stream.closeHostTerminal(terminalId);
    return <String, dynamic>{'ok': true, 'terminalId': terminalId};
  }

  @override
  Future<Map<String, dynamic>> setSessionPermission(
    String sessionId,
    String preset,
  ) async {
    return _wrapErrors(() async {
      if (_client.gateway.isConnected) {
        final cmd = preset == 'yolo' ? '/yolo on' : '/approvals $preset';
        return executeSlashCommand(sessionId, command: cmd);
      }
      return _client.config.updateConfig(
        <String, dynamic>{
          'security': <String, dynamic>{
            'approval_mode': preset,
            'yolo': preset == 'yolo',
          },
        },
        profile: _activeProfile,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // Models, Presets (Profiles), Settings Schema, MCP & Account
  // ---------------------------------------------------------------------------

  @override
  Future<Map<String, dynamic>> getModels({String? sessionId}) async {
    return _wrapErrors(() async {
      Future<Map<String, dynamic>> tryGet(
        String primary,
        String fallback,
      ) async {
        try {
          return await _client.transport.requestJson(
            'GET',
            primary,
            query: _activeProfile != null
                ? <String, String>{'profile': _activeProfile!}
                : null,
          );
        } on HermesException catch (e) {
          if (e.isNotFound) {
            return _client.transport
                .requestJson(
                  'GET',
                  fallback,
                  query: _activeProfile != null
                      ? <String, String>{'profile': _activeProfile!}
                      : null,
                )
                .catchError((_) => const <String, dynamic>{});
          }
          return const <String, dynamic>{};
        }
      }

      final results = await Future.wait<Object?>(<Future<Object?>>[
        tryGet('/api/model/options', '/api/models/options'),
        tryGet('/api/model/info', '/api/models/info'),
        tryGet('/api/model/auxiliary', '/api/models/auxiliary'),
        tryGet('/api/model/moa', '/api/models/moa'),
        _client.transport
            .requestJson('GET', '/api/providers/custom-endpoints')
            .then((j) => asJsonMapList(j['endpoints'] ?? j['data']))
            .catchError(
              (_) => _client.models
                  .listCustomEndpoints()
                  .catchError((_) => const <Map<String, dynamic>>[]),
            ),
      ]);

      return HermesProviderCodec.instance.buildModelCatalogPayload(
        optionsRaw: results[0] as Map<String, dynamic>,
        infoRaw: results[1] as Map<String, dynamic>,
        auxiliaryRaw: results[2] as Map<String, dynamic>,
        moaRaw: results[3] as Map<String, dynamic>,
        customEndpoints: results[4] as List<Map<String, dynamic>>,
      );
    });
  }

  @override
  Future<void> selectTemporaryModel(
    String sessionId, {
    required String lease,
    required TemporaryModelChoice choice,
  }) async {
    await selectModel(sessionId, <String, dynamic>{
      'provider': choice.provider,
      'model': choice.model,
      if (choice.effortId.isNotEmpty) 'reasoningEffort': choice.effortId,
    });
  }

  @override
  Future<Map<String, dynamic>> selectModel(
    String sessionId,
    Map<String, dynamic> body,
  ) async {
    return _wrapErrors(() async {
      final model = (body['model'] ?? '').toString().trim();
      final provider = body['provider']?.toString().trim();
      final reasoning =
          (body['reasoningEffort'] ?? body['reasoning_effort'])?.toString().trim();
      final sessionProfile =
          sessionId.isNotEmpty ? _profileForSession(sessionId) : _activeProfile;

      final res = await _client.models.setModel(
        model: model,
        provider: provider,
        reasoningEffort: reasoning,
        scope: 'main',
        confirmExpensiveModel: true,
        profile: sessionProfile,
      );

      // Best-effort sync live WS session model & reasoning immediately so the
      // active conversation switches without needing a reconnect.
      if (_client.gateway.isConnected && sessionId.isNotEmpty) {
        if (model.isNotEmpty) {
          unawaited(
            _client.gateway
                .requestMap('config.set', <String, dynamic>{
                  'session_id': sessionId,
                  'key': 'model',
                  'value': model,
                  'confirm_expensive_model': true,
                })
                .catchError((_) => const <String, dynamic>{}),
          );
        }
        if (reasoning != null && reasoning.isNotEmpty) {
          unawaited(
            _client.gateway
                .requestMap('config.set', <String, dynamic>{
                  'session_id': sessionId,
                  'key': 'reasoning',
                  'value': reasoning,
                })
                .catchError((_) => const <String, dynamic>{}),
          );
        }
      }
      return res;
    });
  }

  @override
  Future<Map<String, dynamic>> listPresets() async {
    return _wrapErrors(() async {
      final profiles = await _client.profiles
          .listProfiles()
          .catchError((_) => const <HermesProfile>[]);
      return <String, dynamic>{
        'presets': <Map<String, dynamic>>[
          for (final p in profiles)
            <String, dynamic>{
              'id': p.name,
              'name': p.displayName.isNotEmpty ? p.displayName : p.name,
              'description': p.description,
              'enabled': true,
              'active': p.isActive,
              if (p.model != null) 'model': p.model,
              if (p.provider != null) 'provider': p.provider,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> readPreset(String id) =>
      _wrapErrors(() => _client.profiles.getSoul(id));

  @override
  Future<Map<String, dynamic>> importPreset(Map<String, dynamic> body) =>
      _wrapErrors(() => _client.profiles.importProfile(body));

  @override
  Future<Map<String, dynamic>> createPreset(Map<String, dynamic> body) async {
    final created = await _wrapErrors(() => _client.profiles.createProfile(body));
    return <String, dynamic>{'ok': true, 'id': created.name, 'profile': created.raw};
  }

  @override
  Future<Map<String, dynamic>> updatePreset(
    String id,
    Map<String, dynamic> body,
  ) =>
      _wrapErrors(() => _client.profiles.updateProfile(id, body));

  @override
  Future<Map<String, dynamic>> deletePreset(String id) =>
      _wrapErrors(() => _client.profiles.deleteProfile(id));

  @override
  Future<Uint8List> exportPresetZip(String id) async {
    final res = await _wrapErrors(() => _client.profiles.exportProfile(id));
    return Uint8List.fromList(utf8.encode(jsonEncode(res)));
  }

  @override
  Future<Uint8List> exportAllPresetsZip() async => Uint8List(0);

  @override
  Future<Map<String, dynamic>> selectPreset(Map<String, dynamic> body) async {
    final name = (body['id'] ?? body['presetId'] ?? body['name'] ?? '').toString().trim();
    if (name.isEmpty) return const <String, dynamic>{'ok': false};
    final res = await _wrapErrors(() => _client.profiles.switchProfile(name));
    _activeProfile = name;
    return res;
  }

  @override
  Future<Map<String, dynamic>> getSettingsSchema({bool forceFresh = false}) async {
    return _wrapErrors(() async {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        _client.config.getSchema(profile: _activeProfile),
        _client.config
            .getConfig(profile: _activeProfile)
            .catchError((_) => const <String, dynamic>{}),
      ]);
      final schema = results[0] as HermesConfigSchema;
      final configValues = results[1] as Map<String, dynamic>;
      final normalized =
          HermesSchemaNormalizer.instance.normalizeToJsonSchema(schema.raw);
      final props = normalized['properties'];
      final namespaces = <Map<String, dynamic>>[];
      if (props is Map) {
        for (final entry in props.entries) {
          final tab = entry.key.toString();
          if (entry.value is! Map) continue;
          final tabSchema = Map<String, dynamic>.from(entry.value as Map);
          final tabVal = configValues[tab] is Map
              ? Map<String, dynamic>.from(configValues[tab] as Map)
              : const <String, dynamic>{};
          namespaces.add(<String, dynamic>{
            'namespace': tab,
            'title': tabSchema['title'] ?? tab,
            'description': tabSchema['description'] ?? '',
            'schema': tabSchema,
            'value': tabVal,
          });
        }
      }
      return <String, dynamic>{
        'namespaces': namespaces,
        'schema': normalized,
        'config': configValues,
      };
    });
  }

  @override
  Future<Map<String, dynamic>> getSettingsManifest() async {
    return <String, dynamic>{
      'groups': <Map<String, dynamic>>[
        for (final tab in HermesSettingsPort.canonicalConfigTabs)
          <String, dynamic>{
            'id': tab,
            'namespace': tab,
            'title': HermesSchemaNormalizer.instance.resolveFieldTitle(tab),
            'group': 'hermes',
          },
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> checkSystemUpdate() =>
      _wrapErrors(() => _client.ops.checkUpdate());

  @override
  Future<Map<String, dynamic>> organizeWorkspacesByCwd() async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> attachSessionToWorkspace(
    String workspaceId,
    String sessionId,
  ) =>
      _wrapErrors(
        () => _client.sessions.updateSession(
          sessionId,
          projectId: workspaceId,
          profile: _activeProfile,
        ),
      );

  @override
  Future<Map<String, dynamic>> patchSettings(Map<String, dynamic> patch) async {
    return _wrapErrors(() async {
      final ns = patch['namespace']?.toString().trim();
      final rawOps = patch['ops'];
      if (rawOps is List && rawOps.isNotEmpty) {
        final ops = <FormMutationOp>[];
        for (final item in rawOps) {
          if (item is! Map) continue;
          final opStr = item['op']?.toString() ?? 'set';
          final rawPath = item['path'];
          final pathList = rawPath is List
              ? rawPath.map((e) => e.toString()).toList(growable: false)
              : <String>[];
          if (pathList.isEmpty) continue;
          ops.add(
            FormMutationOp(
              kind: opStr == 'unset'
                  ? FormMutationOpKind.unset
                  : FormMutationOpKind.set,
              path: pathList,
              value: item['value'],
            ),
          );
        }
        final putPayload = HermesSchemaNormalizer.instance.buildPutConfigPayload(
          ops,
          namespacePrefix: ns,
        );
        return _client.config.updateConfig(putPayload, profile: _activeProfile);
      }
      final value = patch['value'];
      if (ns != null && ns.isNotEmpty && value is Map) {
        return _client.config.updateConfig(
          <String, dynamic>{ns: Map<String, dynamic>.from(value)},
          profile: _activeProfile,
        );
      }
      return _client.config.updateConfig(patch, profile: _activeProfile);
    });
  }

  @override
  Future<Map<String, dynamic>> listPluginBundles() async {
    final list = await _wrapErrors(
      () => _client.messaging
          .listPlugins()
          .catchError((_) => const <Map<String, dynamic>>[]),
    );
    return <String, dynamic>{'bundles': list};
  }

  @override
  Future<Map<String, dynamic>> listPluginEntries() async =>
      const <String, dynamic>{'entries': <Object>[]};

  @override
  Future<Map<String, dynamic>> listPluginInventory() async {
    final list = await _wrapErrors(
      () => _client.messaging
          .listPlugins()
          .catchError((_) => const <Map<String, dynamic>>[]),
    );
    return <String, dynamic>{'inventory': list};
  }

  @override
  Future<Map<String, dynamic>> listPluginRegistries() async =>
      const <String, dynamic>{'registries': <Object>[]};

  @override
  Future<Map<String, dynamic>> inspectPlugin(Map<String, dynamic> body) async =>
      const <String, dynamic>{'ok': false};

  @override
  Future<Map<String, dynamic>> installPlugin(Map<String, dynamic> body) =>
      _wrapErrors(() => _client.messaging.installPlugin(body));

  @override
  Future<Map<String, dynamic>> cancelPluginInstall(String requestId) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> setPluginBundleEnabled(
    String name,
    bool enabled,
  ) =>
      _wrapErrors(
        () => _client.messaging.togglePlugin(name, enabled: enabled),
      );

  @override
  Future<Map<String, dynamic>> setPluginEntryEnabled(
    String id,
    bool enabled,
  ) =>
      setPluginBundleEnabled(id, enabled);

  @override
  Future<Map<String, dynamic>> removePluginBundle(String name) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> listDynamicCordis() async =>
      const <String, dynamic>{'inventory': <Object>[]};

  @override
  Future<Map<String, dynamic>> dynamicCordisAction(
    String id,
    String action, {
    String? agentId,
  }) async =>
      const <String, dynamic>{'ok': false, 'unsupported': true};

  @override
  Future<Map<String, dynamic>> listProviders() async {
    return _wrapErrors(() async {
      final list = await _client.models
          .listProviders()
          .catchError((_) => const <Map<String, dynamic>>[]);
      return <String, dynamic>{'providers': list};
    });
  }

  @override
  Future<Map<String, dynamic>> discoverProviderModels(
    Map<String, dynamic> body,
  ) =>
      getModels();

  @override
  Future<Map<String, dynamic>> getModelsAutocomplete({
    String? settingsNs,
    String? provider,
    String? query,
    String? baseUrl,
    bool overwrite = false,
    bool refresh = false,
  }) =>
      getModels();

  @override
  Future<Map<String, dynamic>> applyModelsAutocomplete(
    Map<String, dynamic> body,
  ) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> completeAccountSignInCallback(
    String callbackUrl,
  ) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> getAccount({bool fast = false}) async {
    return _wrapErrors(() async {
      try {
        final me = await _client.discovery.fetchAuthMe();
        return <String, dynamic>{
          'signedIn': true,
          'userId': me.userId,
          'displayName': me.displayName,
          'provider': me.provider,
          if (me.expiresAt != null) 'expiresAt': me.expiresAt,
        };
      } on HermesException catch (e) {
        if (e.isUnauthorized || e.isForbidden) {
          return const <String, dynamic>{'signedIn': false};
        }
        return const <String, dynamic>{'signedIn': false};
      }
    });
  }

  @override
  Future<Map<String, dynamic>> accountAction(
    String action, [
    Map<String, dynamic> body = const <String, dynamic>{},
  ]) async {
    if (action == 'logout' || action == 'signout') {
      await _wrapErrors(() => _client.auth.logout());
      return const <String, dynamic>{'ok': true, 'signedIn': false};
    }
    return const <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> listMcpServers() async {
    return _wrapErrors(() async {
      final list = await _client.tools.listMcpServers(profile: _activeProfile);
      return <String, dynamic>{
        'servers': <Map<String, dynamic>>[
          for (final s in list)
            <String, dynamic>{
              'name': s.name,
              'transport': s.transport,
              'enabled': s.enabled,
              'status': s.status,
              if (s.url != null) 'url': s.url,
              if (s.command != null) 'command': s.command,
              'tools': s.tools,
              'toolsCount': s.tools.length,
            },
        ],
      };
    });
  }

  @override
  Future<Map<String, dynamic>> mcpAction(String name, String action) async {
    return _wrapErrors(() async {
      switch (action.trim().toLowerCase()) {
        case 'test':
        case 'reconnect':
        case 'restart':
          return _client.tools.testMcpServer(name, profile: _activeProfile);
        case 'enable':
          return _client.tools.setMcpServerEnabled(
            name,
            enabled: true,
            profile: _activeProfile,
          );
        case 'disable':
          return _client.tools.setMcpServerEnabled(
            name,
            enabled: false,
            profile: _activeProfile,
          );
        case 'delete':
        case 'remove':
          return _client.tools.deleteMcpServer(name, profile: _activeProfile);
        case 'tools':
          final tools = await _client.tools.listMcpServerTools(
            name,
            profile: _activeProfile,
          );
          return <String, dynamic>{'ok': true, 'tools': tools};
        case 'auth':
        case 'oauth':
          return _client.tools.startMcpServerOAuth(
            name,
            profile: _activeProfile,
          );
        default:
          return _client.tools.testMcpServer(name, profile: _activeProfile);
      }
    });
  }

  @override
  Future<Map<String, dynamic>> listWebProviders() async =>
      const <String, dynamic>{'providers': <Object>[]};

  @override
  Future<Map<String, dynamic>> listPluginMarketIndexes() async =>
      const <String, dynamic>{'indexes': <Object>[]};

  @override
  Future<Map<String, dynamic>> setPluginMarketIndexes(List<String> urls) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> searchPluginMarket(Map<String, dynamic> body) async =>
      const <String, dynamic>{'items': <Object>[]};

  @override
  Future<Map<String, dynamic>> readPluginMarketDetail(
    Map<String, dynamic> body,
  ) async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> readPluginBundleDetail(
    String name, {
    String language = 'zh-CN',
    bool refresh = false,
  }) async =>
      const <String, dynamic>{};

  @override
  Future<Uint8List> readPluginDetailFile({
    required String bundle,
    String document = 'README.md',
    required String path,
  }) async =>
      Uint8List(0);

  @override
  Future<Map<String, dynamic>> listPluginVersions(
    String name, {
    String? registry,
  }) async =>
      const <String, dynamic>{'versions': <Object>[]};

  @override
  Future<Map<String, dynamic>> probeFastestPluginRegistry() async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> listPluginClientModules() async =>
      const <String, dynamic>{'modules': <Object>[]};

  @override
  Future<Map<String, dynamic>> updatePluginBundle(
    String name, {
    String version = 'latest',
    Map<String, dynamic>? options,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> getPluginAutoUpdateStatus({
    bool check = false,
  }) async =>
      const <String, dynamic>{'enabled': false};

  @override
  Future<Map<String, dynamic>> setPluginAutoUpdateConfig({
    bool? autoUpdateBridge,
    bool? autoUpdatePlugins,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> applyPluginAutoUpdates({
    String target = 'all',
    List<String>? names,
    bool force = false,
  }) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> setTeamMode(String sessionId, bool enabled) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> getCredentials({List<String>? refs}) async {
    return _wrapErrors(() async {
      final env = await _client.config.listEnv(profile: _activeProfile);
      return <String, dynamic>{
        'credentials': <String, dynamic>{
          for (final e in env)
            if (refs == null || refs.isEmpty || refs.contains(e.key))
              e.key: <String, dynamic>{
                'isSet': e.isSet,
                'masked': e.redactedValue,
                if (e.provider != null) 'provider': e.provider,
              },
        },
      };
    });
  }

  @override
  Future<Map<String, dynamic>> setCredential(Map<String, dynamic> body) async {
    final key = (body['key'] ?? body['ref'] ?? body['name'] ?? '').toString().trim();
    final value = (body['value'] ?? body['secret'] ?? '').toString();
    if (key.isEmpty) return const <String, dynamic>{'ok': false};
    return _wrapErrors(
      () => _client.config.setEnv(key, value, profile: _activeProfile),
    );
  }

  @override
  Future<Map<String, dynamic>> unsetCredential(Map<String, dynamic> body) async {
    final key = (body['key'] ?? body['ref'] ?? body['name'] ?? '').toString().trim();
    if (key.isEmpty) return const <String, dynamic>{'ok': false};
    return _wrapErrors(
      () => _client.config.deleteEnv(key, profile: _activeProfile),
    );
  }

  @override
  Future<Map<String, dynamic>> listSubscriptions() async =>
      const <String, dynamic>{'subscriptions': <Object>[]};

  @override
  Future<Map<String, dynamic>> subscriptionAction(
    String action,
    Map<String, dynamic> body,
  ) async =>
      const <String, dynamic>{'ok': true};

  @override
  Future<Map<String, dynamic>> getAuthUsage() =>
      _wrapErrors(() => _client.ops.getUsageAnalytics(profile: _activeProfile));

  @override
  Future<Map<String, dynamic>> getSpeechConfig() =>
      _wrapErrors(() => _client.chat.getVoiceStatus(profile: _activeProfile));

  @override
  Future<Map<String, dynamic>> updateSpeechConfig(Map<String, dynamic> body) =>
      _wrapErrors(
        () => _client.chat.updateWakeConfig(body, profile: _activeProfile),
      );

  @override
  Future<Map<String, dynamic>> transcribeSpeech(Map<String, dynamic> body) async {
    final b64 = (body['audio'] ?? body['data'] ?? '').toString();
    final bytes = b64.isNotEmpty ? base64Decode(b64) : Uint8List(0);
    return _wrapErrors(
      () => _client.chat.transcribeAudio(
        audioBytes: Uint8List.fromList(bytes),
        filename: (body['filename'] ?? 'audio.wav').toString(),
        contentType: (body['contentType'] ?? 'audio/wav').toString(),
        language: body['language']?.toString(),
        profile: _activeProfile,
      ),
    );
  }

  @override
  Future<Map<String, dynamic>> translateCot(
    String text, {
    String targetLang = 'zh-CN',
  }) async =>
      <String, dynamic>{'text': text, 'translated': false};

  @override
  Future<Map<String, dynamic>> syncMiniAppCatalog(
    Map<String, dynamic> catalog,
  ) async =>
      const <String, dynamic>{'ok': false, 'unsupported': true};

  @override
  Future<Map<String, dynamic>> respondMiniAppRpc({
    required String callId,
    required bool ok,
    Map<String, dynamic>? result,
    String? error,
  }) async =>
      const <String, dynamic>{'ok': false, 'unsupported': true};

  @override
  Future<void> dispose() async {
    await _stream.dispose();
    await _client.dispose();
  }

  // ---------------------------------------------------------------------------
  // Internal Helpers
  // ---------------------------------------------------------------------------

  void _handleCredentialsChanged(HermesTokenBundle bundle) {
    if (bundle.cookieHeader != null && bundle.cookieHeader!.isNotEmpty) {
      _onCookieUpdated?.call(bundle.cookieHeader!);
    }
    _onAuthCredentialsRotated?.call(
      KernelAuthCredentialsResult(
        accessToken: bundle.accessToken,
        refreshToken: bundle.refreshToken,
        loginId: bundle.loginId,
        cookieHeader: bundle.cookieHeader,
        authMode: _authModeFromKind(bundle.kind, bundle.provider),
        provider: bundle.provider,
        username: bundle.userId,
        expiresAtEpochSec: bundle.expiresAtEpochSec,
        authMetaJson: jsonEncode(<String, dynamic>{
          'kind': bundle.kind.name,
          if (bundle.provider != null) 'provider': bundle.provider,
          if (bundle.expiresAtEpochSec != null)
            'expires_at': bundle.expiresAtEpochSec,
          if (bundle.useSessionTokenHeader) 'use_session_token_header': true,
          if (bundle.cloudAgentId != null) 'cloud_agent_id': bundle.cloudAgentId,
        }),
        activeProfile: _activeProfile,
      ),
    );
  }

  static HermesTokenBundle _buildInitialTokenBundle(KernelClientConfig cfg) {
    Map<String, dynamic> meta = const <String, dynamic>{};
    if (cfg.authMeta != null && cfg.authMeta!.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(cfg.authMeta!);
        if (decoded is Map) meta = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }

    final token = cfg.endpoint.token?.trim();
    final cookie = cfg.endpoint.cookie?.trim();
    final refresh = cfg.refreshToken?.trim();
    final loginId = cfg.loginId?.trim();
    final kindRaw = meta['kind']?.toString().trim();

    HermesAuthKind kind;
    if (kindRaw == HermesAuthKind.cloudMachinePass.name ||
        cfg.authMode == 'portal') {
      kind = HermesAuthKind.cloudMachinePass;
    } else if (kindRaw == HermesAuthKind.sessionToken.name ||
        cfg.authMode == 'token') {
      kind = HermesAuthKind.sessionToken;
    } else if (kindRaw == HermesAuthKind.legacyCookie.name ||
        (cfg.authMode == 'cookie' && (token == null || token.isEmpty))) {
      kind = HermesAuthKind.legacyCookie;
    } else if (token != null && token.isNotEmpty) {
      kind = (refresh != null && refresh.isNotEmpty) ||
              cfg.authMode == 'password' ||
              cfg.authMode == 'browser' ||
              kindRaw == HermesAuthKind.nativePkce.name
          ? HermesAuthKind.nativePkce
          : HermesAuthKind.sessionToken;
    } else if (cookie != null && cookie.isNotEmpty) {
      kind = HermesAuthKind.legacyCookie;
    } else {
      kind = HermesAuthKind.none;
    }

    return HermesTokenBundle(
      kind: kind,
      accessToken: (token != null && token.isNotEmpty) ? token : null,
      refreshToken: (refresh != null && refresh.isNotEmpty) ? refresh : null,
      expiresAtEpochSec: asIntOrNull(meta['expires_at']),
      provider: asNonEmptyString(meta['provider']),
      userId: cfg.authUsername,
      loginId: (loginId != null && loginId.isNotEmpty) ? loginId : null,
      cookieHeader: (cookie != null && cookie.isNotEmpty) ? cookie : null,
      useSessionTokenHeader: meta['use_session_token_header'] == true,
      cloudAgentId: asNonEmptyString(meta['cloud_agent_id']),
    );
  }

  static String _authModeFromKind(HermesAuthKind kind, String? provider) {
    return switch (kind) {
      HermesAuthKind.nativePkce =>
        (provider == 'basic') ? 'password' : 'browser',
      HermesAuthKind.sessionToken => 'token',
      HermesAuthKind.cloudMachinePass => 'portal',
      HermesAuthKind.legacyCookie => 'cookie',
      HermesAuthKind.none => 'none',
    };
  }

  static Capabilities _buildCapabilities({
    required String version,
    required String hostName,
    required String installId,
    String surface = 'webapp',
  }) {
    final domains = <String, DomainCapability>{
      'chat': const DomainCapability(
        ok: true,
        features: <String>['streaming', 'reasoning', 'tools', 'attachments', 'slashCommands'],
      ),
      'sessions': const DomainCapability(
        ok: true,
        features: <String>['search', 'fork', 'undo', 'compress', 'steer', 'btw', 'background'],
      ),
      'workspaces': const DomainCapability(ok: true, features: <String>['projects']),
      'models': const DomainCapability(ok: true, features: <String>['reasoningEffort', 'auxiliary', 'moa', 'customEndpoints']),
      'schedules': const DomainCapability(ok: true, features: <String>['cron', 'runs', 'pause', 'trigger', 'deliveryTargets']),
      'mcp': const DomainCapability(ok: true, features: <String>['servers', 'test', 'toggle', 'tools', 'oauth']),
      'subagents': const DomainCapability(ok: true, features: <String>['list', 'tail', 'steer', 'interrupt']),
      'files': const DomainCapability(
        ok: true,
        features: <String>['tree', 'read', 'write', 'search', 'checkpointDiff', 'checkpointPartialRestore', 'git'],
      ),
      'terminal': DomainCapability(
        ok: surface == 'webapp',
        features: const <String>['pty', 'ticketAuth', 'keepalive120s'],
      ),
      'skills': const DomainCapability(ok: true, features: <String>['local', 'hub', 'scan', 'curator']),
      'memory': const DomainCapability(ok: true, features: <String>['files', 'pendingApproval', 'providers']),
      'gateway': const DomainCapability(ok: true, features: <String>['platforms', 'pairing', 'webhooks', 'groups']),
      'profiles': const DomainCapability(ok: true, features: <String>['list', 'switch', 'soul']),
      'config': const DomainCapability(ok: true, features: <String>['schema', 'yaml', 'env']),
      'git': const DomainCapability(ok: true, features: <String>['status', 'diff', 'stage', 'commit', 'push', 'pr']),
      'voice': const DomainCapability(ok: true, features: <String>['transcribe', 'speak', 'stream', 'live', 'wake']),
      'display': const DomainCapability(ok: true, features: <String>['vnc', 'lease']),
      'usage': const DomainCapability(ok: true, features: <String>['analytics', 'models']),
      'account': const DomainCapability(ok: true),
      'presets': const DomainCapability(ok: true),
      'permissions': const DomainCapability(ok: true),
      'commands': const DomainCapability(ok: true),
      'jobs': const DomainCapability(ok: true),
      'settings': const DomainCapability(ok: true, features: <String>['schema']),
    };

    return Capabilities(
      v: 1,
      bridgeVersion: 'hermes-native',
      dshVersion: version,
      bootId: installId,
      host: HostInfo(
        name: hostName,
        platform: 'remote',
        arch: 'hermes',
        isLocalAndroid: false,
      ),
      transport: const TransportCapabilities(
        wsPath: '/api/ws',
        coalesceMs: 16,
        replayCapacity: 512,
      ),
      domains: Map<String, DomainCapability>.unmodifiable(domains),
      endpointsCount: 392,
      bridgeMode: 'hermes-gateway',
      rawCapabilities: const <String, dynamic>{
        'kernel': 'hermes',
        'checkpointDiff': true,
        'checkpointPartialRestore': true,
      },
    );
  }

  static int? _parseHermesTimestampMs(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim();
    if (clean.isEmpty) return null;
    final numVal = num.tryParse(clean);
    if (numVal != null) {
      // Real Hermes emits float/int epoch seconds (e.g. 1744000000.123).
      return numVal >= 100000000000 ? numVal.round() : (numVal * 1000).round();
    }
    return DateTime.tryParse(clean)?.millisecondsSinceEpoch;
  }

  static String? _sourceBadgeLabel(String? source) {
    final clean = (source ?? '').trim().toLowerCase();
    if (clean.isEmpty ||
        clean == 'cli' ||
        clean == 'tui' ||
        clean == 'gui' ||
        clean == 'web' ||
        clean == 'mobile' ||
        clean == 'desktop' ||
        clean == 'acp') {
      return null;
    }
    return switch (clean) {
      'cron' => '定时任务',
      'telegram' => 'Telegram',
      'discord' => 'Discord',
      'slack' => 'Slack',
      'whatsapp' => 'WhatsApp',
      'whatsapp_cloud' => 'WhatsApp Cloud',
      'signal' => 'Signal',
      'matrix' => 'Matrix',
      'teams' => 'Teams',
      'line' => 'LINE',
      'email' => 'Email',
      'sms' => 'SMS',
      'subagent' => '子代理',
      _ => clean,
    };
  }

  static SessionSummary _mapSessionSummary(HermesSession s) {
    final updatedMs = _parseHermesTimestampMs(s.updatedAt) ??
        _parseHermesTimestampMs(s.createdAt);
    final raw = Map<String, dynamic>.from(s.raw);
    if (s.profile.isNotEmpty && !raw.containsKey('profile')) {
      raw['profile'] = s.profile;
    }
    if (s.source.isNotEmpty && !raw.containsKey('source')) {
      raw['source'] = s.source;
    }
    final title = s.displayTitle.isNotEmpty ? s.displayTitle : '新对话';
    final profileClean = s.profile.trim();
    final profileTag = (profileClean.isNotEmpty &&
            profileClean.toLowerCase() != 'default')
        ? profileClean
        : null;
    final sourceTag = _sourceBadgeLabel(s.source);
    final metaParts = <String>[
      if (profileTag != null) profileTag,
      if (sourceTag != null) sourceTag,
    ];
    String? wsName;
    if (metaParts.isNotEmpty) {
      wsName = metaParts.join(' · ');
    }
    return SessionSummary(
      id: s.id,
      title: title,
      workspaceId: s.projectId,
      workspaceName: wsName,
      cwd: s.cwd,
      agentPreset: s.profile,
      lastModelProvider: s.provider,
      lastModelId: s.model,
      updatedAt: updatedMs,
      archived: s.archived,
      pinned: s.pinned,
      running: s.running,
      unread: s.unread,
      raw: raw,
    );
  }

  static Map<String, dynamic> _sessionSummaryToJson(SessionSummary s) =>
      <String, dynamic>{
        'sessionId': s.id,
        'title': s.title,
        if (s.workspaceId != null) 'workspaceId': s.workspaceId,
        if (s.workspaceName != null) 'workspaceName': s.workspaceName,
        if (s.cwd != null) 'cwd': s.cwd,
        if (s.agentPreset != null) 'agentPreset': s.agentPreset,
        if (s.lastModelProvider != null || s.lastModelId != null)
          'projections': <String, dynamic>{
            'values': <String, dynamic>{
              'modelSelection': <String, dynamic>{
                if (s.lastModelProvider != null)
                  'provider': s.lastModelProvider,
                if (s.lastModelId != null) 'model': s.lastModelId,
              },
            },
          },
        if (s.updatedAt != null) 'updatedAt': s.updatedAt,
        'archived': s.archived,
        'pinned': s.pinned,
        'running': s.running,
        'unread': s.unread,
        if (s.raw['profile'] != null) 'profile': s.raw['profile'],
        if (s.raw['source'] != null) 'source': s.raw['source'],
      };

  static List<NormalizedTurn> _foldHermesMessagesToTurns(
    List<HermesMessage> messages, {
    String? sessionId,
    void Function(String callId, String output)? onToolOutputCached,
  }) {
    final turns = <NormalizedTurn>[];
    NormalizedUserMessage? currentUser;
    String? currentTurnId;
    final steps = <NormalizedStep>[];
    final assistantBuf = StringBuffer();
    String? lastAssistantId;
    var turnSeq = 0;

    void flushTurn() {
      if (currentUser == null && steps.isEmpty && assistantBuf.isEmpty) return;
      turnSeq++;
      turns.add(
        NormalizedTurn(
          turnId: currentTurnId ?? 'hermes-turn-$turnSeq',
          seqStart: turnSeq,
          seqEnd: turnSeq,
          status: 'completed',
          userMessage: currentUser,
          steps: List<NormalizedStep>.unmodifiable(steps),
          assistantText: assistantBuf.toString().trim(),
          assistantMessageId: lastAssistantId,
        ),
      );
      currentUser = null;
      currentTurnId = null;
      steps.clear();
      assistantBuf.clear();
      lastAssistantId = null;
    }

    for (final m in messages) {
      if (m.displayKind == 'hidden') continue;
      final role = m.role.toLowerCase();
      if (role == 'system') continue;

      if (role == 'user') {
        flushTurn();
        final createdAt = _parseHermesTimestampMs(m.createdAt);
        currentUser = NormalizedUserMessage(
          id: m.id.isNotEmpty ? m.id : 'u-${m.rowId ?? turnSeq}',
          text: m.content,
          createdAt: createdAt,
        );
        currentTurnId = m.turnId ?? 'hermes-turn-${m.rowId ?? (turns.length + 1)}';
      } else if (role == 'assistant') {
        currentTurnId ??= m.turnId ?? 'hermes-turn-${m.rowId ?? (turns.length + 1)}';
        if (m.reasoning != null && m.reasoning!.trim().isNotEmpty) {
          final rText = m.reasoning!.trim();
          steps.add(
            ReasoningStep(
              id: 'reason-${m.id.isNotEmpty ? m.id : steps.length}',
              text: rText,
              collapsedPreview: rText.split('\n').first,
            ),
          );
        }
        // When an assistant message carries BOTH text AND tool_calls, treat
        // the interim prose before tool calls as a reasoning/prose step so it
        // renders in chronological order above the tool cards rather than
        // colliding with the final reply.
        final hasTools = m.toolCalls.isNotEmpty;
        if (hasTools && m.content.trim().isNotEmpty) {
          final interim = m.content.trim();
          steps.add(
            ReasoningStep(
              id: 'prose-${m.id.isNotEmpty ? m.id : steps.length}',
              text: interim,
              collapsedPreview: interim.split('\n').first,
              role: 'prose',
            ),
          );
        }
        for (final tc in m.toolCalls) {
          final callId =
              (tc['id'] ?? tc['tool_call_id'] ?? 'tc-${steps.length}').toString();
          final fn = tc['function'] is Map ? tc['function'] as Map : tc;
          final name = (fn['name'] ?? tc['name'] ?? 'tool').toString();
          steps.add(
            ToolStep(
              callId: callId,
              name: name,
              title: name,
              status: 'ok',
            ),
          );
        }
        if (!hasTools && m.content.trim().isNotEmpty) {
          if (assistantBuf.isNotEmpty) assistantBuf.write('\n\n');
          assistantBuf.write(m.content);
          lastAssistantId = m.id;
        }
      } else if (role == 'tool') {
        final callId = m.toolCallId ?? m.id;
        if (m.content.isNotEmpty && callId.isNotEmpty) {
          onToolOutputCached?.call(callId, m.content);
        }
        final existingIdx =
            steps.indexWhere((s) => s is ToolStep && s.callId == callId);
        final summary = m.content.length > 240
            ? '${m.content.substring(0, 239)}…'
            : m.content;
        if (existingIdx >= 0) {
          final prev = steps[existingIdx] as ToolStep;
          steps[existingIdx] = prev.copyWith(
            summary: summary,
            hasFullOutput: m.content.isNotEmpty,
          );
        } else {
          steps.add(
            ToolStep(
              callId: callId,
              name: m.toolName ?? 'tool',
              title: m.toolName ?? 'tool',
              status: 'ok',
              summary: summary,
              hasFullOutput: m.content.isNotEmpty,
            ),
          );
        }
      }
    }
    flushTurn();
    return turns;
  }

  Future<Map<String, dynamic>?> _uploadHermesAttachment(
    String sessionId,
    Map<String, dynamic> att,
  ) async {
    final filename = (att['name'] ?? att['filename'] ?? 'attachment.bin').toString();
    final mediaType =
        (att['mediaType'] ?? att['mimeType'] ?? 'application/octet-stream')
            .toString();
    Uint8List? bytes;
    final rawBytes = att['bytes'] ?? att['previewBytes'];
    if (rawBytes is Uint8List) {
      bytes = rawBytes;
    } else if (rawBytes is List<int>) {
      bytes = Uint8List.fromList(rawBytes);
    } else if (att['data'] is String && (att['data'] as String).isNotEmpty) {
      try {
        bytes = base64Decode(att['data'] as String);
      } catch (_) {}
    }
    if (bytes == null || bytes.isEmpty) return att;

    if (mediaType.startsWith('image/') && _client.gateway.isConnected) {
      try {
        return await _client.gateway.requestMap(
          'image.attach_bytes',
          <String, dynamic>{
            'session_id': sessionId,
            'filename': filename,
            'media_type': mediaType,
            'data': base64Encode(bytes),
          },
        );
      } catch (_) {}
    }

    final uploaded = await _client.chat.uploadAttachment(
      filename: filename,
      bytes: bytes,
      contentType: mediaType,
      sessionId: sessionId,
      profile: _activeProfile,
    );
    if (mediaType == 'application/pdf' && _client.gateway.isConnected) {
      try {
        await _client.gateway.requestMap('pdf.attach', <String, dynamic>{
          'session_id': sessionId,
          'staged_upload': uploaded['id'] ?? uploaded['path'] ?? uploaded,
        });
      } catch (_) {}
    } else if (_client.gateway.isConnected) {
      try {
        await _client.gateway.requestMap('file.attach', <String, dynamic>{
          'session_id': sessionId,
          'staged_upload': uploaded['id'] ?? uploaded['path'] ?? uploaded,
        });
      } catch (_) {}
    }
    return uploaded;
  }

  String _resolveWorkspacePath(String workspaceId, String? subPath) {
    final base = _workspaceCwdById[workspaceId] ?? workspaceId;
    if (subPath == null || subPath.trim().isEmpty) return base;
    final cleanSub = subPath.trim();
    if (cleanSub.startsWith('/')) return cleanSub;
    if (base == '.' || base.isEmpty) return cleanSub;
    return base.endsWith('/') ? '$base$cleanSub' : '$base/$cleanSub';
  }

  Future<T> _wrapErrors<T>(Future<T> Function() fn) async {
    try {
      return await fn();
    } on GbridgeException {
      rethrow;
    } on HermesException catch (e) {
      final mappedCode = switch (e.code) {
        'hermes/tls_error' => 'gbridge/tls_cert',
        'hermes/unauthorized' || 'hermes/invalid_credentials' => 'gbridge/http_401',
        'hermes/rate_limited' => 'gbridge/rate_limited',
        _ => e.code,
      };
      throw GbridgeException(
        status: e.status,
        code: mappedCode,
        message: e.message,
        details: e.details,
      );
    }
  }
}
