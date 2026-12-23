import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart' show TurnView;
import 'support/editor_runner.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show NormalizedTurn, NormalizedUserMessage;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart' show GrassBagPrimaryGlassButton, GrassBagSecondaryGlassButton;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

class _MockEphemeralHost {
  late HttpServer server;
  int get port => server.port;

  final List<Map<String, dynamic>> createPayloads = [];
  final List<String> deletedEphemeralIds = [];
  final temporaryRetryForks = <(String, Map<String, dynamic>)>[];
  final completedTemporaryRetryForks = <String>[];
  bool allowTemporaryRetryFork = false;
  Completer<void>? holdTemporaryRetryFork;
  final List<String> deletedNormalIds = [];
  final deleteResults = <String, Map<String, dynamic>>{};
  Map<String, dynamic>? ephemeralDeleteResult;
  int ephemeralDeleteStatus = 200;
  Completer<void>? pauseEphemeralDelete;
  final completedEphemeralDeletes = <String>[];
  Completer<void>? holdInboxRead;
  Completer<void>? holdAttachment;
  final attachmentReads = <String?>[];
  int inboxReads = 0;
  final List<Map<String, dynamic>> uploadedFiles = [];
  final List<List<int>> auditPickedUploadBodies = [];
  final List<String> readFileScopes = [];
  final List<Map<String, dynamic>> settingsWrites = [];
  final List<String> sentMessageSessionIds = [];
  final turnControlTrace = <String>[];
  int authoritativeQueued = 0;
  bool authoritativeRunning = false;
  bool noInputState = false;
  bool failModelReceipt = false;
  Map<String, dynamic>? explicitGlobalModel;
  final temporaryModels = <String, String>{};
  final receivedModels = <String?>[];
  bool advertiseSessionModel = false;
  bool ignoreGlobalModelWrite = false;
  bool advertiseFreshDefaultModel = true;
  Completer<void>? holdGlobalModelWrite;

  final List<String> attemptIds = [];
  final decisions = <(String,String)>[];
  final answers = <Map<String, dynamic>>[];
  Completer<void>? holdAnswer;
  bool eventsNotReady = false;
  bool mismatchedReceipt = false;
  final Set<String> expiredSessionIds = {};
  bool acknowledgeIsolation = true;
  bool advertiseEphemeral = true;
  bool advertiseAttachmentCleanup = false;
  bool rejectCreate = false;
  bool rejectMessage = false;
  bool replyPageEmpty = false;
  bool retainOnReload = false;
  bool rejectOwner = false;
  int proofChecks = 0;
  String? lastPrompt;
  String ordinarySessionId = 'sess-saved-1';
  String? ordinaryHistory;
  bool ordinaryPageEmpty = false;
  List<Map<String, dynamic>>? historyOverride;
  bool acceptMessage = true;
  bool unknownAck = false;
  String? lastMessageLease;
  List<Object?> messageAttachments = [];
  List<String> referencePaths = [];
  final List<String> receiptProbes = [];
  final List<String> acceptedRequestIds = [];
  String? lastReply;
  int temporaryPageRequests = 0;
  final modes=<String>[];
  bool returnQueue=false;
  bool advertiseNext = false;
  String? configuredPermission;
  bool advertiseLocalAndroid = false;
  String? advertisedAuditDshVersion;
  int? overlayRejectionStatus;
  bool retainDefaultOnWrite = false;
  Completer<void>? holdPermissionDefault;
  bool stableModelDefault = false;
  int completedSpeechReads = 0;
  String? configuredRole;
  bool advertiseReadOnly = true;
  int permissionReads = 0;
  Completer<void>? holdCatalog;
  Completer<void>? holdModeError;
  Completer<void>? holdPermission;
  bool refusePermission = false;
  int permissionCalls = 0;
  final permissionSelections = <(String, String)>[];
  int roleCalls = 0;
  final planCalls = <bool>[];
  final planControlCommands = <String>[];
  final planSideMessages = <String>[];
  Completer<void>? holdPlanReceipt;
  bool rejectPlanReceipt = false;
  int teamCalls = 0;

  bool wrongOrder = false;
  final nextChanges = <Map<String, dynamic>>[];
  final temporaryNext = <bool>[];
  final queue=<Map<String,dynamic>>[];
  final queueChanges = <(String,String,bool)>[];
  Completer<void>? holdQueue;
  Completer<void>? holdCancel;
  Completer<void>? holdQueueSend;
  bool exposeQueue = false;
  List<Map<String, dynamic>>? autoInboxReply;
  Map<String, dynamic>? cancelReply;
  int cancelStatus = 200;
  final cancelCalls = <({String sid, bool temporary, Map<String, dynamic> body})>[];
  bool denyRemoval = false;
  bool refuseAck = false;
  Completer<void>? holdFirstCreate;
  Completer<void>? holdMessageResponse;
  int messageReplies = 0;
  String currentBootId = 'boot-ephem-test';
  WebSocket? activeWs;
  final miniAppReplies = <Map<String, dynamic>>[];
  final Map<String, List<Map<String, dynamic>>> goalsBySession = {};
  final List<Map<String, dynamic>> terminalCreateRequests = [];
  final List<String> closedTerminalIds = [];
  int _ephemCounter = 0;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/gbridge/v1/attachments/synthetic') {
        attachmentReads.add(req.uri.queryParameters['sessionId']);
        final value = attachmentReads.length;
        await holdAttachment?.future;
        req.response.headers.contentType = ContentType.binary;
        req.response.add([value]);
        await req.response.close();
        return;
      }
      Future<void> resJson(Map<String, dynamic> data, {int status = 200}) async {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(data));
        await req.response.close();
        if (req.method == 'POST' && path.endsWith('/messages')) messageReplies++;
      }

      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        activeWs = ws;
        ws.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['op'] == 'hello') {
            ws.add(
              jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': currentBootId,
                'serverSeq': 1,
                'replayed': 0,
                'gap': false,
              }),
            );
          } else if (msg['op'] == 'ping') {
            ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
          }
        });
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/miniapps/rpc-result') {
        miniAppReplies.add(jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>);
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (path == '/gbridge/v1/capabilities') {
        await resJson({
          'v': 1,
          'bridgeVersion': '0.2.1',
          'dshVersion': advertisedAuditDshVersion ?? '0.2.2-rc.5',
          'bootId': 'boot-ephem-test',
          'host': {
            'name': 'MacStudio',
            'platform': 'darwin',
            'arch': 'arm64',
            'isLocalAndroid': advertiseLocalAndroid,
          },
          'transport': {
            'wsPath': '/gbridge/v1/stream',
            'coalesceMs': 16,
            'replayCapacity': 200,
          },
          'domains': {
            'chat': {
              'ok': true,
              'features': ['steer', 'queue', 'fork', 'export', if (advertiseEphemeral) 'ephemeral', if (advertiseAttachmentCleanup) 'ephemeralAttachmentCleanup', if (advertiseSessionModel) 'ephemeralSessionModel', if (advertiseNext) 'queue-next-v1'],
            },
            'files': {
              'ok': true,
              'features': ['workspaces', 'browse', 'upload'],
            },
            if (explicitGlobalModel != null && advertiseFreshDefaultModel)
              'settings': {'ok': true, 'features': ['freshDefaultModelSettings']},
          },
          'endpointsCount': 42,
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/interactions/') && path.endsWith('/respond') && req.method == 'POST') {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String,dynamic>;
        if (body.containsKey('answers') || body['decision'] == 'skip') {
          answers.add({'id': req.uri.pathSegments[3], ...body});
          await holdAnswer?.future;
          if (eventsNotReady) {
            await resJson({'error': {'code': 'dsh/events_not_ready', 'message': 'connecting'}}, status: 409);
          } else {
            await resJson({'v': 1, 'settled': true, 'id': mismatchedReceipt ? 'wrong' : req.uri.pathSegments[3]});
          }
          return;
        }
        decisions.add((req.uri.pathSegments[3], body['decision'] as String));
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (path == '/gbridge/v1/settings/schema' && (configuredPermission != null || explicitGlobalModel != null)) {
        await resJson({
          'v': 1,
          if (req.uri.queryParameters['fresh'] == 'true' && advertiseFreshDefaultModel) 'fresh': true,
          'description': {'writable': true, 'namespaces': [
          if (configuredPermission != null)
            {'ns': 'permission', 'schema': {}, 'revision': 7, 'value': {'defaultPreset': configuredPermission}},
          if (explicitGlobalModel != null)
            {'ns': 'agent-default-model', 'schema': {}, 'revision': 1, 'value': explicitGlobalModel},
        ]}});
        return;
      }
      if (path == '/gbridge/v1/permissions/catalog') {
        permissionReads++;
        final observedDefault = configuredPermission;
        await holdCatalog?.future;
        await resJson({
          'v': 1,
          if (observedDefault != null)
            'catalog': {
              'defaultPreset': observedDefault,
              'options': [
                if (advertiseReadOnly) {'value': 'read-only'},
                {'value': 'workspace-write'},
                {'value': 'danger-full-access'},
              ],
            },
        });
        return;
      }

      if (path == '/gbridge/v1/presets' && configuredRole != null) {
        await resJson({
          'v': 1,
          'selectedDefault': configuredRole,
          'presets': [
            for (final id in ['standard', 'minimal', 'ptc']) {'id': id}
          ],
        });
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/presets/select') {
        roleCalls++;
        await resJson({'v': 1, 'scope': 'default', 'lockedSession': true});
        return;
      }
      if (req.method == 'POST' && (path.endsWith('/commands') || path.endsWith('/team'))) {
        if (path.endsWith('/commands')) {
          planCalls.add(req.uri.queryParameters['ephemeral'] == 'true');
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final command = body['command']?.toString() ?? '';
          planControlCommands.add(command);
          turnControlTrace.add('plan:$command');
          // The official command takes an optional user message, not an "on" token.
          if (command.startsWith('/plan ') && command != '/plan off') {
            planSideMessages.add(command.substring('/plan '.length));
          }
          await holdPlanReceipt?.future;
          if (rejectPlanReceipt) {
            await resJson({'v': 1, 'ok': false, 'kind': 'error', 'text': 'synthetic plan rejection'});
            return;
          }
        } else {
          teamCalls++;
        }
        final held = holdModeError;
        if (held != null) {
          await held.future;
          await resJson({'error': {'code': 'gbridge/rejected', 'message': 'synthetic rejection'}}, status: 400);
        } else {
          await resJson({'v': 1, 'ok': true, 'result': {'kind': 'success'}});
        }
        return;
      }

      if (allowTemporaryRetryFork && req.method == 'POST' && path.endsWith('/fork')) {
        final sid = req.uri.pathSegments[3];
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        temporaryRetryForks.add((sid, body));
        await holdTemporaryRetryFork?.future;
        expect(body['replaceEphemeral'], isTrue);
        expect(body.containsKey('title'), isFalse);
        final replacement = 'ephem-live-${++_ephemCounter}';
        // The connector returns the exact replacement and keeps the same lease.
        historyOverride = historyOverride!.take(1).toList();
        await resJson({'v': 1, 'result': {'sessionId': replacement}});
        completedTemporaryRetryForks.add(replacement);
        return;
      }

      if (req.method == 'GET' && path.endsWith('/input-state')) {
        if (noInputState) {
          await resJson({'error': {'code': 'gbridge/input_state_unavailable'}}, status: 409);
        } else {
          await resJson({
            'sessionId': req.uri.pathSegments[3],
            'running': authoritativeRunning,
            'queued': authoritativeQueued,
            'pendingInput': 0,
          });
        }
        return;
      }
      if (req.method == 'PUT' && path.endsWith('/temporary-model')) {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final sid = req.uri.pathSegments[3];
        expect(sid, startsWith('ephem-live-'));
        expect(req.uri.queryParameters, isEmpty);
        expect(body['ephemeralLease'], 'test-grant-on-reload');
        expect(body['bootId'], 'boot-ephem-test');
        expect(advertiseSessionModel, isTrue);
        turnControlTrace.add('temp:${body['model']}:${body['reasoningEffort']}');
        temporaryModels[sid] = body['model'] as String;
        await resJson({
          'v': 1, 'sessionId': sid, 'ephemeral': true, 'result': {
            'selected': {
              'provider': body['provider'],
              'model': failModelReceipt ? 'different' : body['model'],
              if (body['reasoningEffort'] != null) 'reasoningEffort': body['reasoningEffort'],
            },
          },
        });
        return;
      }
      if (req.method == 'PUT' && path.endsWith('/model')) {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        turnControlTrace.add('model:${body['model']}:${body['reasoningEffort']}');
        await resJson({'v': 1, 'result': {'selected': failModelReceipt ? {'model': 'different'} : body}});
        return;
      }

      if (path == '/gbridge/v1/models') {
        await resJson({
          'v': 1, 'catalog': {
          if (stableModelDefault) 'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
          'routableProviders': ['deepseek'],
          'groups': [{
            'id': 'deepseek', 'name': 'DeepSeek', 'routable': true,
            'models': [
              {'id': 'deepseek-chat', 'name': 'DeepSeek V3', 'provider': 'deepseek'},
              {'id': 'fixture-next', 'name': 'Next', 'provider': 'deepseek', 'reasoning': {
                'defaultEffort': 'low', 'efforts': [{'id': 'low'}, {'id': 'high'}],
              }},
            ],
          }]},
        });
        return;
      }

      if (path == '/gbridge/v1/bootstrap') {
        await resJson({
          'v': 1,
          'capabilities': {
            'v': 1,
            'bridgeVersion': '0.2.1',
            'dshVersion': '0.2.2-rc.5',
            'bootId': 'boot-ephem-test',
            'host': {
              'name': 'MacStudio',
              'platform': 'darwin',
              'arch': 'arm64',
              'isLocalAndroid': advertiseLocalAndroid,
            },
            'transport': {
              'wsPath': '/gbridge/v1/stream',
              'coalesceMs': 16,
              'replayCapacity': 200,
            },
            'domains': {
              'chat': {'ok': true, 'features': [if (advertiseEphemeral) 'ephemeral', if (advertiseAttachmentCleanup) 'ephemeralAttachmentCleanup', if (advertiseSessionModel) 'ephemeralSessionModel', if (advertiseNext) 'queue-next-v1']},
              'files': {'ok': true, 'features': ['workspaces', 'upload']},
              if (explicitGlobalModel != null && advertiseFreshDefaultModel)
                'settings': {'ok': true, 'features': ['freshDefaultModelSettings']},
            },
            'endpointsCount': 42,
          },
          'sessions': [
            {
              'sessionId': ordinarySessionId,
              'title': '常规历史项目对话',
              'workspaceId': 'ws-1',
              'workspaceName': 'grassbag',
              'cwd': '/Users/test/grassbag',
              'updatedAt': 1700000000000,
              'running': false,
            },
          ],
          'sessionsOk': true,
          'workspaces': [
            {
              'id': 'ws-1',
              'workspaceId': 'ws-1',
              'name': 'grassbag',
              'title': 'grassbag',
              'path': '/Users/test/grassbag',
              'rootPath': '/Users/test/grassbag',
              'explicit': true,
              'sessionIds': [ordinarySessionId],
              'sessionCount': 1,
            },
          ],
          'workspacesOk': true,
          'models': {'catalog': {
            'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
            'routableProviders': ['deepseek'],
            'groups': [
              {
                'id': 'deepseek',
                'name': 'DeepSeek',
                'models': [
                  {'id': 'deepseek-chat', 'name': 'DeepSeek V3'},
                ],
              },
            ],
          }},
          'modelsOk': true,
          'account': {'state': {'status': 'signed-in'}},
        });
        return;
      }

      if (req.method == 'GET' && path == '/gbridge/v1/sessions') {
        await resJson({
          'v': 1,
          'sessions': [
            {
              'sessionId': ordinarySessionId,
              'title': '常规历史项目对话',
              'workspaceId': 'ws-1',
              'workspaceName': 'grassbag',
              'cwd': '/Users/test/grassbag',
              'updatedAt': 1700000000000,
              'running': false,
            },
          ],
        });
        return;
      }

      if (req.method == 'GET' && path == '/gbridge/v1/workspaces') {
        await resJson({
          'v': 1,
          'workspaces': [
            {
              'id': 'ws-1',
              'workspaceId': 'ws-1',
              'name': 'grassbag',
              'title': 'grassbag',
              'path': '/Users/test/grassbag',
              'rootPath': '/Users/test/grassbag',
              'explicit': true,
              'sessionIds': [ordinarySessionId],
              'sessionCount': 1,
            },
          ],
        });
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/sessions') {
        final raw = await utf8.decoder.bind(req).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        createPayloads.add(body);
        if (rejectCreate) {
          await resJson({'error': {'code': 'gbridge/unavailable', 'message': 'host unavailable'}}, status: 503);
          return;
        }
        final isEphem = body['ephemeral'] == true && acknowledgeIsolation;
        final sid = isEphem ? 'ephem-live-${++_ephemCounter}' : 'normal-live-${++_ephemCounter}';
        final instance = _ephemCounter;
        if (instance == 1) await holdFirstCreate?.future;
        await resJson(
          {
            'v': 1,
            'session': {
              'sessionId': sid,
              'ephemeral': isEphem,
              if (isEphem && retainOnReload) 'ephemeralLease': 'test-grant-on-reload',
              'cwd': isEphem
                  ? '/tmp/grassbag-ephemeral/ephem-box-$instance'
                  : '/Users/test/grassbag',
            },
          },
          status: 201,
        );
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/uploads') {
        final bytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        if (req.uri.queryParameters['ephemeral'] == 'true' && advertiseAttachmentCleanup) {
          final payload = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
          final file = payload['request'] as Map;
          auditPickedUploadBodies.add(base64Decode(file['data'] as String));
          uploadedFiles.add({
            'sessionId': req.uri.queryParameters['sessionId'],
            'filename': file['name'],
            'lease': payload['ephemeralLease'],
            'query': req.uri.queryParameters.keys.toList(),
          });
          await resJson({'v': 1, 'upload': {'receiptId': 'rcpt-temp-file-1'}});
          return;
        }
        auditPickedUploadBodies.add(bytes);
        uploadedFiles.add({
          'sessionId': req.uri.queryParameters['sessionId'],
          'ephemeral': req.uri.queryParameters['ephemeral'],
          'filename': req.uri.queryParameters['filename'],
          'size': bytes.length,
        });
        await resJson({'v': 1, 'receiptId': 'rcpt-temp-file-1'});
        return;
      }

      if (req.method == 'POST' && path.endsWith('/messages')) {
        final segs = req.uri.pathSegments;
        final sessIdx = segs.indexOf('sessions');
        final sid = sessIdx >= 0 && sessIdx + 1 < segs.length ? segs[sessIdx + 1] : '';
        if (sid.startsWith('ephem-live-')) {
          expect(req.uri.queryParameters['ephemeral'], 'true');
          receivedModels.add(temporaryModels[sid] ?? explicitGlobalModel?['model']?.toString());
        }
        final payload = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        lastPrompt = payload['text'] as String?;
        turnControlTrace.add('send:$lastPrompt');
        lastMessageLease = payload['ephemeralLease'] as String?;
        messageAttachments = (payload['attachments'] as List?)?.cast<Object?>() ?? [];
        referencePaths = [
          for (final row in (payload['references'] as List? ?? const [])) row['path'] as String,
        ];
        sentMessageSessionIds.add(sid);
        attemptIds.add(payload['clientRequestId']?.toString() ?? '');
        modes.add(payload['mode']?.toString() ?? 'auto');
        if (returnQueue && const ['queue','steer'].contains(payload['mode'])) {
          await holdQueueSend?.future;
          queue.add({'id':'item-${queue.length+1}','mode':payload['mode'],
            'text':payload['text'],'rpcId':payload['clientRequestId']});
          await resJson({'v':1,'result':{'accepted':true},'queue':queue});
          return;
        }
        await holdMessageResponse?.future;
        if (rejectOwner) {
          await resJson({'error': {'code': 'gbridge/ephemeral_owner_changed', 'message': 'stale'}}, status: 409);
          return;
        }
        if (rejectMessage) {
          await resJson({'error': {'code': 'gbridge/upstream_error', 'message': 'synthetic-failure'}}, status: 503);
          return;
        }
        if (expiredSessionIds.contains(sid)) {
          await resJson(
            {
              'v': 1,
              'error': {
                'code': 'gbridge/ephemeral_expired',
                'message': '临时聊天会话已过期并自动清理',
              },
            },
            status: 410,
          );
          return;
        }
        await resJson({
          'v': 1,
          if (!unknownAck) 'result': {'accepted': acceptMessage},
          if (autoInboxReply != null) 'queue': autoInboxReply,
        });
        return;
      }

      if (req.method == 'POST' && path.endsWith('/cancel')) {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        cancelCalls.add((
          sid: req.uri.pathSegments[3],
          temporary: req.uri.queryParameters['ephemeral'] == 'true',
          body: body,
        ));
        await holdCancel?.future;
        await resJson(cancelReply ?? {'v': 1, 'result': {'accepted': true}}, status: cancelStatus);
        return;
      }

      if (req.method == 'PATCH' && path.endsWith('/queue/next')) {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final expected = body['expected'] as List;
        final id = body['itemId'];
        nextChanges.add(body);
        temporaryNext.add(req.uri.queryParameters['ephemeral'] == 'true');
        await holdQueue?.future;
        await resJson({
          'v': 1,
          'result': {
            'accepted': !refuseAck,
            'order': wrongOrder ? expected : [id, ...expected.where((item) => item != id)],
          },
        });
        return;
      }

      if (req.method == 'PATCH' && path.endsWith('/queue')) {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String,dynamic>;
        final action = body['action'] as String;
        queueChanges.add((action,body['itemId']?.toString() ?? '',req.uri.queryParameters['ephemeral']=='true'));
        await holdQueue?.future;
        if(denyRemoval) {
          await resJson({'error':{'code':'rejected','message':'synthetic refusal'}}, status:400);
        } else {
          await resJson({'v':1,'result':{'accepted':!refuseAck}});
        }
        return;
      }

      if (req.method == 'PATCH' && path.startsWith('/gbridge/v1/settings')) {
        final raw = await utf8.decoder.bind(req).join();
        final value = jsonDecode(raw) as Map<String, dynamic>;
        settingsWrites.add(value);
        if (value['ns'] == 'agent-default-model' && explicitGlobalModel != null) {
          await holdGlobalModelWrite?.future;
          if (!ignoreGlobalModelWrite) {
            for (final op in (value['ops'] as List).cast<Map<String, dynamic>>()) {
              final field = (op['path'] as List).single as String;
              if (op['op'] == 'set') explicitGlobalModel![field] = op['value'];
              if (op['op'] == 'unset') explicitGlobalModel!.remove(field);
            }
          }
          await resJson({'v': 1, 'result': {'revision': 2, 'value': explicitGlobalModel}});
          return;
        }
        if (value['ns'] == 'permission' && value['patch'] is Map) {
          await holdPermissionDefault?.future;
          if (overlayRejectionStatus case final status?) {
            await resJson({'error': {
              'code': status == 502 ? 'gbridge/upstream_error' : 'gbridge/settings_rejected',
              'message': 'Configuration for "permission" is overridden by a home patch or command-line overlay',
              'details': {'endpoint': 'settings/update', 'upstreamCode': 'settings/rejected',
                'upstreamDetails': {'ns': 'permission'}},
            }}, status: status);
            return;
          }
          if (!retainDefaultOnWrite) {
            configuredPermission = (value['patch'] as Map)['defaultPreset']?.toString();
          }
          await resJson({'v': 1, 'result': {'ns': 'permission', 'schema': {}, 'revision': 8,
            'value': {'defaultPreset': configuredPermission}}});
          return;
        }
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (req.method == 'PUT' && path.endsWith('/permission')) {
        final payload = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final segs = req.uri.pathSegments;
        permissionSelections.add((segs[segs.length - 2], payload['preset']?.toString() ?? ''));
        turnControlTrace.add('permission:${payload['preset']}');
        permissionCalls++;
        await holdPermission?.future;
        if (refusePermission) {
          await resJson({'error': {'code': 'gbridge/permission_error', 'message': 'synthetic rejection'}}, status: 400);
          return;
        }
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (req.method == 'GET' && path.contains('/workspaces/') && path.endsWith('/files/read')) {
        final segs = req.uri.pathSegments;
        final wsIdx = segs.indexOf('workspaces');
        final scopeId = wsIdx >= 0 && wsIdx + 1 < segs.length ? segs[wsIdx + 1] : '';
        readFileScopes.add(scopeId);
        await resJson({
          'v': 1,
          'file': {
            'path': req.uri.queryParameters['path'] ?? 'scratch.md',
            'text': 'from-scope:$scopeId',
            'lines': 1,
            'eof': true,
          },
        });
        return;
      }

      if (req.method == 'DELETE' && path.startsWith('/gbridge/v1/sessions/')) {
        final sid = Uri.decodeComponent(path.substring('/gbridge/v1/sessions/'.length));
        if (req.uri.queryParameters['ephemeral'] == 'true') {
          deletedEphemeralIds.add(sid);
          final response = ephemeralDeleteResult;
          final outcome = ephemeralDeleteStatus;
          await pauseEphemeralDelete?.future;
          if (response != null) {
            await resJson({'v': 1, ...response}, status: outcome);
            completedEphemeralDeletes.add(sid);
            return;
          }
        } else {
          deletedNormalIds.add(sid);
          final response = deleteResults[sid];
          if (response != null) {
            await resJson({'v': 1, ...response}, status: response['error'] == null ? 200 : 503);
            return;
          }
        }
        await resJson({'v': 1, 'deleted': true, 'ephemeral': req.uri.queryParameters['ephemeral'] == 'true'});
        return;
      }

      if (path == '/gbridge/v1/settings/manifest') {
        // A permanently empty fixture forces the controller to cold-reload
        // every domain during teardown and can race HttpClient.close().
        await resJson({
          'v': 1,
          'sections': [{'id': 'general', 'title': '通用', 'order': 1}],
        });
        return;
      }

      if (path == '/gbridge/v1/speech/config') {
        await resJson({'v': 1, 'configured': true});
        completedSpeechReads++;
        return;
      }
      if (path.endsWith('/ephemeral') && retainOnReload) {
        proofChecks++;
        final reqId = req.uri.queryParameters['requestId'];
        await resJson({
          'v': 1, 'ephemeral': true, 'sessionId': 'ephem-live-1',
          if (reqId != null) 'requestId': reqId,
          if (reqId != null) 'delivery': acceptedRequestIds.contains(reqId) ? 'accepted' : 'unknown',
          'ephemeralLease': 'test-grant-on-reload',
        });
        return;
      }
      if (path.endsWith('/goals') && req.method == 'GET') {
        final sid = path.split('/')[4];
        await resJson({
          'v': 1,
          'goals': goalsBySession[sid] ?? const <Map<String, dynamic>>[],
        });
        return;
      }
      if (path.endsWith('/goals') && (req.method == 'POST' || req.method == 'PATCH')) {
        final sid = path.split('/')[4];
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final act = body['action']?.toString() ?? 'create';
        final list = goalsBySession.putIfAbsent(sid, () => <Map<String, dynamic>>[]);
        if (act == 'create') {
          final created = <String, dynamic>{
            'id': 'goal-srv-${list.length + 1}',
            'objective': body['objective']?.toString() ?? '',
            'criteria': body['criteria']?.toString() ?? '',
            'status': 'active',
            'revision': 1,
          };
          list
            ..clear()
            ..add(created);
          await resJson({
            'v': 1,
            'result': {
              'goal': created,
              'ref': {'id': created['id'], 'revision': 1},
            },
          });
          return;
        }
        if (act == 'clear') {
          list.clear();
          await resJson({'v': 1, 'result': {'cleared': true}});
          return;
        }
        await resJson({'v': 1, 'result': {'ok': true}});
        return;
      }
      if (path == '/gbridge/v1/terminals/shells' && req.method == 'GET') {
        await resJson({
          'v': 1,
          'shells': ['/bin/zsh'],
        });
        return;
      }
      if (path == '/gbridge/v1/terminals' && req.method == 'POST') {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        terminalCreateRequests.add(body);
        final tid = 'pty-${terminalCreateRequests.length}';
        await resJson({
          'v': 1,
          'terminal': {
            'id': tid,
            'sessionId': body['sessionId'],
            'cwd': body['cwd'],
          },
        });
        return;
      }
      if (path.startsWith('/gbridge/v1/terminals/') && req.method == 'DELETE') {
        final tid = path.split('/').last;
        closedTerminalIds.add(tid);
        await resJson({'v': 1, 'closed': true});
        return;
      }
      if (path.endsWith('/turns')) {
        final sid = path.split('/')[4];
        if (sid.startsWith('ephem-live-')) temporaryPageRequests++;
        final probe = req.uri.queryParameters['checkRequestIds'];
        if (probe != null) receiptProbes.add(probe);
        final queueSnapshot = [...queue];
        if (req.uri.queryParameters['limit'] == '1' && req.uri.queryParameters['withProjections'] == 'false') {
          inboxReads++;
          await holdInboxRead?.future;
        }
        await resJson({
          if (exposeQueue) 'queue': queueSnapshot,
          if (probe != null) 'acceptedRequestIds': acceptedRequestIds,
          'v': 1,
          'sessionId': sid,
          'hasMore': false,
          'turns': historyOverride ?? [
            if (sid.startsWith('ephem-live-') ? (!replyPageEmpty && lastReply != null) : !ordinaryPageEmpty)
            {
              'turnId': 't-1',
              'status': 'completed',
              'userMessage': {'id': 'u-1', 'text': ordinaryHistory ?? lastPrompt ?? '历史提问'},
              'assistantText': lastReply ?? '历史回答',
              'steps': const [],
            },
          ],
        });
        return;
      }

      await resJson({'v': 1});
    });
  }

  Future<void> stop() async {
    for (final gate in [holdCancel, holdQueueSend, holdQueue, holdFirstCreate, holdMessageResponse, holdInboxRead]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await server.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpOverrides? prevHttpOverrides;

  // A previous Android picker case can verify the singleton native bridge.
  // Subsequent controllers may subscribe even when this case is not Android.
  const nativeEvents = MethodChannel('dev.grassbag/native_events');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    GrassBagNativeBridge.instance.resetForTest();
    messenger.setMockMethodCallHandler(nativeEvents, (_) async => null);
    prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
  });

  tearDown(() {
    GrassBagNativeBridge.instance.resetForTest();
    messenger.setMockMethodCallHandler(nativeEvents, null);
    HttpOverrides.global = prevHttpOverrides;
    GrassBagController.allowLoopbackRemoteForTest = false;
  });

  Future<void> drainEventLoop({int turns = 4}) async {
    for (var i = 0; i < turns; i++) {
      final c = Completer<void>();
      Timer.run(c.complete);
      await c.future;
    }
  }

  Future<void> pauseRealTimer(Duration duration) {
    final c = Completer<void>();
    Timer(duration, c.complete);
    return c.future;
  }

  Future<void> yieldRealAsync() async {
    await drainEventLoop(turns: 2);
    await pauseRealTimer(const Duration(milliseconds: 3));
  }

  Future<void> settleLoopbackIo() async {
    await drainEventLoop(turns: 4);
    await pauseRealTimer(const Duration(milliseconds: 12));
    await drainEventLoop(turns: 4);
  }

  Future<void> waitForRealWallClockGuard(
    WidgetTester tester,
    Duration duration,
  ) async {
    await tester.runAsync(() async {
      final sw = Stopwatch()..start();
      while (sw.elapsed < duration) {
        await pauseRealTimer(duration - sw.elapsed);
      }
    });
  }

  Future<void> waitUntil(
    bool Function() predicate, {
    Duration timeout = const Duration(seconds: 4),
    String? reason,
  }) async {
    if (predicate()) return;
    await drainEventLoop(turns: 2);
    if (predicate()) return;
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      await pauseRealTimer(const Duration(milliseconds: 4));
      if (predicate()) return;
    }
    if (!predicate()) {
      fail(reason ?? 'Timed out waiting for predicate after ${timeout.inMilliseconds}ms');
    }
  }

  Future<void> pumpAsyncFrames(
    WidgetTester tester, {
    int count = 5,
    Duration step = const Duration(milliseconds: 100),
  }) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(yieldRealAsync);
      await tester.pump(step);
    }
  }

  Future<void> pumpUntilCondition(
    WidgetTester tester,
    bool Function() ready, {
    Duration? step = const Duration(milliseconds: 16),
    Duration timeout = const Duration(seconds: 4),
    bool pumpFrames = true,
    String? reason,
  }) async {
    if (ready()) return;
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      await tester.runAsync(() async {
        await drainEventLoop(turns: 2);
        if (!ready()) {
          await pauseRealTimer(const Duration(milliseconds: 4));
        }
      });
      if (pumpFrames) {
        if (step != null) {
          await tester.pump(step);
        } else {
          await tester.pump();
        }
      } else {
        await tester.idle();
      }
      if (ready()) return;
    }
    if (!ready()) {
      fail(reason ?? 'Timed out waiting for widget condition after ${timeout.inMilliseconds}ms');
    }
  }

  // The 400 ms second-stage batch uses real loopback sockets, and if re-armed
  // from a widget callback its delay timer may live on the test fake clock.
  // Advance both clocks together until hydration finishes before teardown.
  Future<void> finishQueueHydration(WidgetTester tester, GrassBagController ctrl) async {
    await pumpUntilCondition(
      tester,
      () => ctrl.state.speechConfigured && !ctrl.state.hydratingDomains,
      step: const Duration(milliseconds: 50),
    );
    expect(ctrl.state.speechConfigured, isTrue);
    expect(ctrl.state.hydratingDomains, isFalse);
  }

  Future<void> finishStage2HydrationIfConnected(
    WidgetTester tester,
    GrassBagController ctrl,
  ) async {
    if (!ctrl.state.isDshConnected) return;
    await pumpUntilCondition(
      tester,
      () =>
          !ctrl.state.isDshConnected ||
          (ctrl.state.speechConfigured && !ctrl.state.hydratingDomains),
      step: const Duration(milliseconds: 50),
    );
  }

  Future<GrassBagController> connectTemporary(_MockEphemeralHost mockHost,
      {ProviderContainer? provided}) async {
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = provided ?? ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await drainEventLoop();

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    ctrl.startTemporaryChat(announce: false);
    return ctrl;
  }

  Future<GrassBagController> connectOrdinary(_MockEphemeralHost host,
      {ProviderContainer? provided}) async {
    final ctrl = await connectTemporary(host, provided: provided);
    ctrl.exitTemporaryChat(silent: true);
    ctrl.selectSession('sess-saved-1');
    await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
    expect(ctrl.state.turns.single.userMessage?.text, host.ordinaryHistory);
    return ctrl;
  }


  testWidgets('Temporary slash suggestion shows retention limits, then enters locally',
      (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const events = MethodChannel('dev.grassbag/native_events');
    messenger.setMockMethodCallHandler(events, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(events, null));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost();
    final container = ProviderContainer();
    final ctrl = (await tester.runAsync(() async {
      final controller = await connectTemporary(host, provided: container);
      await waitUntil(() => controller.state.isDshConnected &&
          controller.state.connectionPhase == ConnectionPhase.connected &&
          !controller.state.hydratingDomains);
      controller.exitTemporaryChat(silent: true);
      return controller;
    }))!;
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
    await tester.pumpWidget(UncontrolledProviderScope(container: container,
      child: const GrassBagApp(skipLaunchGate: true)));
    Future<void> frames([int n = 5]) =>
        pumpAsyncFrames(tester, count: n, step: const Duration(milliseconds: 100));
    try {
      await frames(7);
      await tester.enterText(find.byType(EditableText).first, '/temp');
      await frames(7);
      final hint = find.textContaining(
        '退出时清理聊天、附件和临时工作区',
      ).hitTestable();
      expect(hint, findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(hint).didExceedMaxLines, isFalse);
      expect(find.textContaining('关闭对话即自动销毁'), findsNothing);
      await tester.tap(hint);
      await frames(7);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(host.createPayloads, isEmpty);
      expect(host.sentMessageSessionIds, isEmpty);
      ctrl.setComposerDraftForActiveHost('仅本机草稿');
      ctrl.exitTemporaryChat();
      expect(host.deletedEphemeralIds, isEmpty);
      expect(ctrl.state.toast?.text, isNot(contains('请求主机清理')));
    } finally {
      ctrl.handleAppDetached();
      await frames();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final (local, privateChat) in const [
    (true, true), (false, true), (true, false), (false, false),
  ]) {
    testWidgets('Android attachment picker contract: local=$local, temporary=$privateChat',
        (tester) async {
      final host = _MockEphemeralHost()
        ..advertiseLocalAndroid = local
        ..advertisedAuditDshVersion = '0.3.0-rc.3'
        ..retainOnReload = true;
      final c = ProviderContainer();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('dev.grassbag/native');
      const events = MethodChannel('dev.grassbag/native_events');
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(events, null));
      final pickers = <MethodCall>[];
      final jpeg = base64Decode('/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAQABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDJooor6U5D/9k=');
      final doc = utf8.encode('GB_AUDIT_SYNTHETIC_FILE');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'runtime.status' && local) {
          return {
            'engineRunning': true, 'engineState': 'running', 'initialized': true,
            'bridgeReady': true, 'udsReady': false,
            'bridgeToken': 'private-local-fixture', 'bridgeSocketPath': '',
            'bridgeHttpUrl': 'http://127.0.0.1:${host.port}',
          };
        }
        if (call.method != 'picker.pickFile') return null;
        pickers.add(call);
        final photo = (call.arguments as Map)['mime'] == 'image/*';
        final bytes = photo ? jpeg : Uint8List.fromList(doc);
        return {'name': photo ? 'synthetic.jpg' : 'synthetic.txt',
          'mimeType': photo ? 'image/jpeg' : 'text/plain',
          'size': bytes.length, 'bytes': bytes};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final ctrl = (await tester.runAsync(() async {
        if (!local) {
          final controller = await connectTemporary(host, provided: c);
          await waitUntil(() => controller.state.isDshConnected &&
              controller.state.connectionPhase == ConnectionPhase.connected &&
              !controller.state.hydratingDomains);
          return controller;
        }
        await host.start();
        addTearDown(host.stop);
        addTearDown(c.dispose);
        final controller = c.read(appProvider.notifier);
        await controller.refreshNativeStatus(forceFresh: true);
        await waitUntil(() => controller.state.isDshConnected &&
          controller.state.liveCapabilities?.host.isLocalAndroid == true &&
          !controller.state.hydratingDomains);
        controller.startTemporaryChat(announce: false);
        return controller;
      }))!;
      expect(ctrl.state.isDshConnected, isTrue);
      expect(ctrl.state.activeHost.isLocal, local);
      if (!privateChat) ctrl.exitTemporaryChat(silent: true);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
      await tester.pumpWidget(UncontrolledProviderScope(container: c,
        child: const GrassBagApp(skipLaunchGate: true)));
      Future<void> frames([int count = 5]) =>
          pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 100));
      try {
        await frames(9);
        final plus = find.byKey(const ValueKey('composer-plus-btn')).hitTestable();
        final action = find.byKey(const ValueKey('composer-action-btn')).hitTestable();
        final edit = find.byType(EditableText).first;
        expect(plus, findsOneWidget);
        for (final source in ['gallery','file']) {
          await tester.tap(plus);
          await frames(4);
          final picker = find.byKey(ValueKey('composer-plus-$source')).hitTestable();
          expect(picker, findsOneWidget);
          await tester.tap(picker);
          await frames(5);
          expect(host.uploadedFiles, isEmpty);
          expect(host.sentMessageSessionIds, isEmpty);
        }
        expect(pickers.map((p) => (p.arguments as Map)['mime']), ['image/*', '*/*']);
        expect(ctrl.state.pendingAttachments.map((a) => a.name), ['synthetic.jpg','synthetic.txt']);
        final originals = ctrl.state.pendingAttachments.toList();
        const text = 'GB_AUDIT_SYNTHETIC_TEXT';
        await tester.enterText(edit, text);
        await frames(4);
        expect(action, findsOneWidget);
        await tester.tap(action);
        await frames(10);
        if (privateChat) {
          expect(host.createPayloads, isEmpty);
          expect(host.uploadedFiles, isEmpty);
          expect(host.sentMessageSessionIds, isEmpty);
          expect(tester.widget<EditableText>(edit).controller.text, text);
          expect(identical(ctrl.state.pendingAttachments.first, originals.first), isTrue);
          expect(identical(ctrl.state.pendingAttachments.last, originals.last), isTrue);
          expect(ctrl.state.isTemporaryChat, isTrue);
          expect(ctrl.state.toast?.text, contains('移除附件'));
          final remove = find.byTooltip('移除附件').hitTestable();
          expect(remove, findsNWidgets(2));
          for (var remaining = originals.length; remaining > 0; remaining--) {
            await tester.tap(remove.first);
            await frames(2);
            expect(ctrl.state.pendingAttachments, hasLength(remaining - 1));
          }
          expect(ctrl.state.pendingAttachments, isEmpty);
          // Let the temporary notice animation and fake-clock tap debouncer settle.
          await tester.pump(const Duration(seconds: 4));
          await frames(6);
          expect(tester.widget<EditableText>(edit).controller.text, text);
          expect(action, findsOneWidget);
          await tester.tap(action);
          // The composer schedules a frame before dispatch; real time alone does not advance it.
          await frames(16);
          await tester.runAsync(() => waitUntil(() => host.messageReplies > 0));
          expect(host.sentMessageSessionIds, hasLength(1),
            reason: 'toast=${ctrl.state.toast?.text}; phase=${ctrl.state.connectionPhase}; created=${host.createPayloads.length}; '
              'draft=${tester.widget<EditableText>(edit).controller.text}; streaming=${ctrl.state.isStreaming}');
          expect(host.messageAttachments, isEmpty);
          expect(host.lastPrompt, text);
        } else {
          await tester.runAsync(() => waitUntil(() => host.messageReplies > 0));
          expect(host.sentMessageSessionIds, hasLength(1));
          expect(host.lastMessageLease, isNull);
          final image = (host.messageAttachments.first as Map);
          expect(image['type'], 'image');
          expect(image['mediaType'], 'image/jpeg');
          expect(base64Decode(image['data'] as String), jpeg);
          expect(host.uploadedFiles.single['ephemeral'], isNull);
          expect(host.uploadedFiles.single['filename'], 'synthetic.txt');
          expect(host.auditPickedUploadBodies.single, doc);
          expect((host.messageAttachments.last as Map)['receiptId'], 'rcpt-temp-file-1');
        }
        expect(ctrl.state.pendingOutbox, isEmpty);
      } finally {
        if (privateChat) {
          ctrl.handleAppDetached();
        } else {
          ctrl.startNewChat();
        }
        await frames(8);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 12));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final cleanup in ['confirmed', 'pending', 'absent', 'partial', 'wrong-session', 'legacy']) {
    test('temporary exit waits for a host cleanup receipt: $cleanup', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final gate = Completer<void>();
      final host = _MockEphemeralHost()
        ..ordinaryHistory = 'synthetic ordinary history'
        ..retainOnReload = true
        ..pauseEphemeralDelete = gate
        ..ephemeralDeleteStatus = cleanup == 'pending' ? 409 : 200
        ..ephemeralDeleteResult = switch (cleanup) {
          'pending' => {
              'error': {
                'code': 'gbridge/ephemeral_cleanup_pending',
                'message': 'fixture-only cleanup detail',
              },
            },
          'absent' => {'deleted': false, 'ephemeral': true, 'absent': true},
          'legacy' => {'deleted': true, 'ephemeral': true},
          _ => {
              'deleted': true,
              'ephemeral': true,
              'purged': {
                'purged': true,
                'sessionIds': [
                  cleanup == 'wrong-session' ? 'ephem-somewhere-else' : 'ephem-live-1',
                ],
                'deletedWorkDir': cleanup != 'partial',
              },
            },
        };
      final ctrl = await connectTemporary(host);
      expect(await ctrl.sendPrompt('synthetic private prompt'), isTrue);
      final privateId = ctrl.state.activeSessionId;

      try {
        ctrl.exitTemporaryChat();
        expect(ctrl.state.isTemporaryChat, isFalse);
        expect(ctrl.state.activeSessionId, isNull);
        expect(ctrl.state.turns, isEmpty);
        expect(ctrl.state.toast?.text, '正在确认主机清理…');

        await waitUntil(() => host.deletedEphemeralIds.isNotEmpty);
        expect(host.deletedEphemeralIds, [privateId]);
        gate.complete();

        final message = cleanup == 'confirmed'
            ? '主机清理已确认'
            : '主机清理未确认';
        await waitUntil(() => ctrl.state.toast?.text == message);
        expect(ctrl.state.toast?.text, message);
        expect(ctrl.state.toast?.tone,
            cleanup == 'confirmed' ? ToastTone.info : ToastTone.warn);
        expect(ctrl.state.toast?.detail, isNull);
        expect(host.deletedNormalIds, isEmpty);
        expect(ctrl.state.sessions.any((s) => s.id == 'sess-saved-1'), isTrue);
        ctrl.selectSession('sess-saved-1');
        await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
        expect(ctrl.state.turns.single.userMessage?.text, host.ordinaryHistory);
      } finally {
        if (!gate.isCompleted) gate.complete();
      }
    });
  }

  const cleanupChannel = MethodChannel('dev.grassbag/native');

  void mockAndroidCleanup(Future<Object?> Function(String?) reply) {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(cleanupChannel, (call) async {
      if (call.method != 'ephemeral.clearTempFiles') return null;
      final ids = (call.arguments as Map?)?['sessionIds'] as List?;
      return reply(ids?.single as String?);
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(cleanupChannel, null);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  Map<String, dynamic> cleanupReceipt(String id) => {
        'deleted': true,
        'ephemeral': true,
        'purged': {
          'purged': true,
          'sessionIds': [id],
          'deletedWorkDir': true,
        },
      };

  for (final hostOk in [true, false]) {
    for (final local in ['true', 'false', 'null', 'missing', 'legacy-type']) {
      test('Android temporary exit combines receipts: host=$hostOk local=$local', () async {
        final hostGate = Completer<void>();
        final localGate = Completer<void>();
        final localIds = <String?>[];
        mockAndroidCleanup((id) async {
          localIds.add(id);
          await localGate.future;
          if (local == 'missing') throw MissingPluginException();
          return switch (local) {
            'true' => true,
            'false' => false,
            'legacy-type' => 'cleared',
            _ => null,
          };
        });
        final host = _MockEphemeralHost()
          ..retainOnReload = true
          ..pauseEphemeralDelete = hostGate
          ..ephemeralDeleteStatus = hostOk ? 200 : 409
          ..ephemeralDeleteResult = hostOk ? cleanupReceipt('ephem-live-1') : {'error': 'pending'};
        final ctrl = await connectTemporary(host);
        expect(await ctrl.sendPrompt('synthetic'), isTrue);
        try {
          ctrl.exitTemporaryChat();
          expect(ctrl.state.isTemporaryChat, isFalse);
          expect(ctrl.state.turns, isEmpty);
          const waiting = '正在确认清理…';
          expect(ctrl.state.toast?.text, waiting);
          await waitUntil(() => host.deletedEphemeralIds.isNotEmpty && localIds.isNotEmpty);
          expect(host.deletedEphemeralIds, ['ephem-live-1']);
          expect(localIds, ['ephem-live-1']);
          hostGate.complete();
          await waitUntil(() => host.completedEphemeralDeletes.isNotEmpty);
          expect(ctrl.state.toast?.text, waiting);
          localGate.complete();

          final issues = [
            if (!hostOk) '主机清理未确认',
            if (local == 'false') '本机清理未完成' else if (local != 'true') '本机清理未确认',
          ];
          final expected = issues.isEmpty ? '清理已确认' : issues.join('；');
          await waitUntil(() => ctrl.state.toast?.text == expected);
          expect(ctrl.state.toast?.text, expected);
          expect(ctrl.state.toast?.tone, issues.isEmpty ? ToastTone.info : ToastTone.warn);
          expect(ctrl.state.toast?.detail, isNull);
          expect(host.deletedNormalIds, isEmpty);
        } finally {
          if (!hostGate.isCompleted) hostGate.complete();
          if (!localGate.isCompleted) localGate.complete();
        }
      });
    }
  }

  test('Android temporary exit without a host session still checks local cleanup', () async {
    final localIds = <String?>[];
    mockAndroidCleanup((id) async {
      localIds.add(id);
      return false;
    });
    final host = _MockEphemeralHost();
    final ctrl = await connectTemporary(host);
    expect(ctrl.state.activeSessionId, isNull);
    ctrl.exitTemporaryChat();
    const expected = '本机清理未完成';
    await waitUntil(() => ctrl.state.toast?.text == expected);
    expect(ctrl.state.toast?.text, expected);
    expect(localIds, [null]);
    expect(host.deletedEphemeralIds, isEmpty);
    expect(host.deletedNormalIds, isEmpty);
  });

  for (final delayed in ['host', 'local']) {
    test('Android temporary exit ignores a stale $delayed receipt after a newer exit', () async {
      final gate = Completer<void>();
      final oldLocalReturned = Completer<void>();
      mockAndroidCleanup((id) async {
        if (id != 'ephem-live-1' || delayed != 'local') return true;
        await gate.future;
        oldLocalReturned.complete();
        return false;
      });
      final host = _MockEphemeralHost()
        ..retainOnReload = true
        ..pauseEphemeralDelete = delayed == 'host' ? gate : null
        ..ephemeralDeleteStatus = delayed == 'host' ? 409 : 200
        ..ephemeralDeleteResult = delayed == 'host' ? {'error': 'pending'} : cleanupReceipt('ephem-live-1');
      final ctrl = await connectTemporary(host);
      expect(await ctrl.sendPrompt('synthetic first'), isTrue);
      try {
        ctrl.exitTemporaryChat();
        await waitUntil(() => host.deletedEphemeralIds.contains('ephem-live-1'));
        expect(host.deletedEphemeralIds, ['ephem-live-1']);
        ctrl.startTemporaryChat(announce: false);
        host
          ..pauseEphemeralDelete = null
          ..ephemeralDeleteStatus = 200
          ..ephemeralDeleteResult = cleanupReceipt('ephem-live-2');
        expect(await ctrl.sendPrompt('synthetic second'), isTrue);
        expect(ctrl.state.activeSessionId, 'ephem-live-2');
        ctrl.exitTemporaryChat();
        await waitUntil(() => ctrl.state.toast?.text == '清理已确认');
        expect(ctrl.state.toast?.text, '清理已确认');
        final latestNoticeId = ctrl.state.toast?.id;
        gate.complete();
        await waitUntil(() => delayed == 'host'
            ? host.completedEphemeralDeletes.contains('ephem-live-1')
            : oldLocalReturned.isCompleted);
        await settleLoopbackIo();
        expect(ctrl.state.toast?.id, latestNoticeId);
        expect(ctrl.state.toast?.text, '清理已确认');
        expect(host.deletedNormalIds, isEmpty);
      } finally {
        if (!gate.isCompleted) gate.complete();
      }
    });
  }

  for (final grant in [true, false]) {
    test('temporary DSH staging requires matching bridge cleanup and lease (grant: $grant)', () async {
      final host = _MockEphemeralHost()
        ..advertiseAttachmentCleanup = true
        ..retainOnReload = grant;
      final ctrl = await connectTemporary(host);
      final bytes = Uint8List.fromList([23, 42, 7]);
      final file = ComposerAttachment(id: 'tmp-file', name: 'notes.txt',
          mimeType: 'text/plain', sizeBytes: bytes.length, bytes: bytes);
      ctrl.addPendingAttachment(file);
      ctrl.addPendingAttachment(ComposerAttachment(id: 'tmp-image', name: 'photo.png',
          mimeType: 'image/png', sizeBytes: bytes.length, bytes: bytes));
      expect(await ctrl.sendPrompt('read privately'), grant, reason: ctrl.state.toast?.text);
      expect(ctrl.state.pendingOutbox, isEmpty);
      if (grant) {
        expect(host.uploadedFiles.single['sessionId'], 'ephem-live-1');
        expect(host.uploadedFiles.single['filename'], 'notes.txt');
        expect(host.uploadedFiles.single['lease'], 'test-grant-on-reload');
        expect(host.uploadedFiles.single['query'], unorderedEquals(['ephemeral', 'sessionId']));
        expect(host.auditPickedUploadBodies.single, bytes);
        expect(host.sentMessageSessionIds, ['ephem-live-1']);
        expect(host.lastMessageLease, 'test-grant-on-reload');
        expect((host.messageAttachments.first as Map)['receiptId'], 'rcpt-temp-file-1');
        expect((host.messageAttachments.last as Map)['data'], base64Encode(bytes));
        expect(ctrl.state.pendingAttachments, isEmpty);
      } else {
        expect(host.uploadedFiles, isEmpty);
        expect(host.sentMessageSessionIds, isEmpty);
        expect(ctrl.state.pendingAttachments, contains(file));
      }
      ctrl.exitTemporaryChat(silent: true);
      await waitUntil(() => host.deletedEphemeralIds.isNotEmpty);
      expect(host.deletedEphemeralIds, ['ephem-live-1']);
      expect(host.deletedNormalIds, isEmpty);
      expect(ctrl.state.pendingAttachments, isEmpty);
    });
  }

  test('Temporary attachment entry guards preserve a draft, then send plain text', () async {
    final host = _MockEphemeralHost()..retainOnReload = true;
    final ctrl = await connectTemporary(host);
    const text = 'GB_AUDIT_DIRECT_TEXT';
    ctrl.setComposerDraftForActiveHost(text);
    final file = ComposerAttachment(id:'from-paste-or-share', name:'fixture.txt',
        mimeType:'text/plain', sizeBytes:3, bytes:Uint8List.fromList([123,20,12]));
    ctrl.addPendingAttachment(file);
    expect(await ctrl.sendPrompt(text), isFalse);
    expect(await ctrl.enqueueMessage(text, mode: 'steer'), isFalse);
    expect(ctrl.queueBootDeferredPrompt(text), isFalse);
    expect(ctrl.state.pendingAttachments.single, same(file));
    expect(ctrl.getComposerDraftForActiveHost(), text);
    expect(host.createPayloads, isEmpty);
    expect(host.uploadedFiles, isEmpty);
    expect(host.sentMessageSessionIds, isEmpty);
    expect(ctrl.state.pendingOutbox, isEmpty);
    ctrl.removePendingAttachment(file.id);
    expect(await ctrl.sendPrompt(text), isTrue, reason: ctrl.state.toast?.text);
    expect(host.sentMessageSessionIds, ['ephem-live-1']);
    expect(host.lastPrompt, text);
    expect(host.messageAttachments, isEmpty);
    expect(host.uploadedFiles, isEmpty);
    final beforeQueue = host.sentMessageSessionIds.length;
    expect(await ctrl.enqueueMessage('old-explicit-snapshot', mode:'queue',
        explicitAttachments:[file], includePendingAttachments:false), isFalse);
    expect(host.sentMessageSessionIds.length, beforeQueue);
    expect(host.uploadedFiles, isEmpty);
    ctrl.exitTemporaryChat(silent:true);
  });

  test('Temporary native picker retiring mid-read cannot change ordinary draft', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('dev.grassbag/native');
    const events = MethodChannel('dev.grassbag/native_events');
    final picked = Completer<Map<String, Object?>>();
    final invoked = Completer<void>();
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'picker.pickFile') return null;
      invoked.complete();
      return picked.future;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(channel, null);
    });
    final host = _MockEphemeralHost();
    final ctrl = await connectTemporary(host);
    final pending = ctrl.pickComposerAttachment(source:'gallery');
    await invoked.future;
    ctrl.exitTemporaryChat(silent:true);
    ctrl.setComposerDraftForActiveHost('ordinary drafting');
    final ordinary = ComposerAttachment(id:'ordinary',name:'ordinary.txt',
        mimeType:'text/plain',sizeBytes:1,bytes:Uint8List.fromList([3]));
    ctrl.addPendingAttachment(ordinary);
    picked.complete({'name':'retired.jpg','mimeType':'image/jpeg','size':1,'bytes':Uint8List.fromList([5])});
    await pending;
    expect(ctrl.state.isTemporaryChat, isFalse);
    expect(ctrl.state.pendingAttachments.single, same(ordinary));
    expect(ctrl.getComposerDraftForActiveHost(),'ordinary drafting');
    expect(host.uploadedFiles,isEmpty);
    expect(host.sentMessageSessionIds,isEmpty);
  });


  for (final action in ['exit', 'reset', 'detach']) {
    test('private attachment download ignores a late response after $action', () async {
      final host = _MockEphemeralHost()..holdAttachment = Completer<void>();
      addTearDown(() {
        if (!host.holdAttachment!.isCompleted) host.holdAttachment!.complete();
      });
      final ctrl = await connectTemporary(host);
      expect(await ctrl.sendPrompt('合成测试'), isTrue);
      final sid = ctrl.state.activeSessionId!;
      final first = ctrl.downloadSessionAttachment('synthetic', sessionId: sid);
      final duplicate = ctrl.downloadSessionAttachment('synthetic', sessionId: sid);
      await waitUntil(() => host.attachmentReads.isNotEmpty);
      expect(host.attachmentReads, [sid]);
      switch (action) {
        case 'exit': ctrl.exitTemporaryChat(silent: true);
        case 'reset': ctrl.startTemporaryChat(announce: false);
        case 'detach': ctrl.handleAppDetached();
      }
      host.holdAttachment!.complete();
      expect(await first, isNull, reason: 'late bytes must not return to the old viewer');
      expect(await duplicate, isNull);
      // The live host is unchanged. An ordinary request may not reuse the
      // previous lease's result even if both keys are the same.
      if (ctrl.state.isTemporaryChat) ctrl.exitTemporaryChat(silent: true);
      expect(await ctrl.downloadSessionAttachment('synthetic', sessionId: sid), [2]);
      expect(await ctrl.downloadSessionAttachment('synthetic', sessionId: sid), [2]);
      expect(host.attachmentReads, [sid, sid]);
    });
  }

  test('private attachment reads never borrow an ordinary LRU entry or another session', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '普通会话';
    final ctrl = await connectOrdinary(host);
    expect(await ctrl.downloadSessionAttachment('synthetic'), [1]);
    expect(await ctrl.downloadSessionAttachment('synthetic'), [1]);
    ctrl.startTemporaryChat(announce: false);
    expect(await ctrl.sendPrompt('合成测试'), isTrue);
    final sid = ctrl.state.activeSessionId!;
    expect(await ctrl.downloadSessionAttachment('synthetic', sessionId: 'sess-saved-1'), isNull);
    expect(await ctrl.downloadSessionAttachment('synthetic'), [2]);
    expect(host.attachmentReads, ['sess-saved-1', sid]);
  });

  for (final status in [422, 502]) {
    test('permission receipt: overlay rejects once with effective value on bridge HTTP $status', () async {
      final host = _MockEphemeralHost()
        ..configuredPermission = 'workspace-write'
        ..ordinaryHistory = '原对话'
        ..overlayRejectionStatus = status
        ..holdPermissionDefault = Completer<void>();
      final ctrl = await connectOrdinary(host);
      final prior = ctrl.state.activePermissionId;
      final pending = ctrl.setPermission('danger-full-access');
      await waitUntil(() => host.settingsWrites.isNotEmpty);
      expect(host.settingsWrites, hasLength(1));
      expect(ctrl.state.activePermissionId, prior, reason: 'no speculative elevation during the write');
      expect(host.permissionSelections, isEmpty);
      host.holdPermissionDefault!.complete();
      await pending;
      expect(host.settingsWrites, hasLength(1), reason: 'do not recover non-writable settings as a revision conflict');
      expect(ctrl.state.activePermissionId, prior);
      expect(ctrl.state.toast?.text, contains('主机配置覆盖'));
      expect(ctrl.state.toast?.text, isNot(contains('模型服务暂时繁忙')));
      expect(ctrl.state.dshNamespaces.singleWhere((n) => n.ns == 'permission').value['defaultPreset'],
          'workspace-write');
      expect(host.permissionSelections, isEmpty);
    });
  }

  for (final mismatch in [false, true]) {
    test('permission receipt: acknowledged effective default must match (mismatch=$mismatch)', () async {
      final host = _MockEphemeralHost()
        ..configuredPermission = 'workspace-write'
        ..ordinaryHistory = '原对话'
        ..retainDefaultOnWrite = mismatch;
      final ctrl = await connectOrdinary(host);
      final prior = ctrl.state.activePermissionId;
      await ctrl.setPermission('read-only');
      expect(host.settingsWrites, hasLength(1));
      expect(ctrl.state.activePermissionId, mismatch ? prior : 'read-only');
      expect(host.permissionSelections, mismatch ? isEmpty : [('sess-saved-1', 'read-only')]);
      if (mismatch) expect(ctrl.state.toast?.text, contains('未确认权限切换'));
    });
  }

  for (final rejected in [false, true]) {
    test('permission receipt: Android container changes only the confirmed conversation (rejected=$rejected)', () async {
      final host = _MockEphemeralHost()
        ..advertiseLocalAndroid = true
        ..configuredPermission = 'workspace-write'
        ..ordinaryHistory = '原对话'
        ..overlayRejectionStatus = 422
        ..refusePermission = rejected;
      final ctrl = await connectOrdinary(host);
      final living = ctrl.state.activeHost;
      ctrl.state = ctrl.state.copyWith(hosts: [
        for (final item in ctrl.state.hosts)
          if (item.id == living.id) ManagedHost.fromJson({...item.toJson(), 'isLocal': true}) else item,
      ]);
      expect(ctrl.state.liveCapabilities?.host.isLocalAndroid, isTrue);
      final prior = ctrl.state.activePermissionId;
      await ctrl.setConversationPermission('read-only');
      expect(host.settingsWrites, isEmpty);
      expect(host.permissionSelections, [('sess-saved-1', 'read-only')]);
      expect(host.configuredPermission, 'workspace-write');
      expect(ctrl.state.activePermissionId, rejected ? prior : 'read-only');
    });
  }

  void seedNextTurnCatalog(GrassBagController ctrl) {
    ctrl.state = ctrl.state.copyWith(modelGroups: const [
      ModelCatalogGroup(id: 'deepseek', name: 'DeepSeek', models: [
        ModelCatalogEntry(id: 'deepseek-chat', name: 'DeepSeek V3', providerId: 'deepseek', providerName: 'DeepSeek'),
        ModelCatalogEntry(id: 'fixture-next', name: 'Next', providerId: 'deepseek', providerName: 'DeepSeek',
          defaultEffort: 'low', efforts: [
            ModelEffortOption(id: 'low', name: 'Low'),
            ModelEffortOption(id: 'high', name: 'High'),
          ]),
      ]),
    ]);
  }

  test('next-turn choices: busy model/provider, permission and plan stay local; old inbox waits', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧普通消息'
      ..stableModelDefault = true;
    final ctrl = await connectOrdinary(host);
    seedNextTurnCatalog(ctrl);
    final sid = ctrl.state.activeSessionId;
    final modelBefore = ctrl.state.activeModelId;
    final permissionBefore = ctrl.state.activePermissionId;
    expect(await ctrl.sendPrompt('A'), isTrue);
    expect(ctrl.state.isStreaming, isTrue);

    expect(await ctrl.setModel('下一模型', '下一模型', provider: 'deepseek', modelId: 'fixture-next'), isTrue);
    await ctrl.setConversationPermission('read-only');
    expect(await ctrl.setPlanMode(true), isTrue);
    expect(ctrl.state.selectedModelId, 'fixture-next');
    expect(ctrl.state.activeModelId, modelBefore);
    expect(ctrl.state.composerPermission.id, 'read-only');
    expect(ctrl.state.activePermissionId, permissionBefore);
    expect(ctrl.state.selectedPlanMode, isTrue);
    expect(ctrl.state.planMode, isFalse);
    expect(host.turnControlTrace, ['send:A']);
    expect(await ctrl.sendPrompt('B'), isFalse);
    expect(host.turnControlTrace, ['send:A']);

    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    host.authoritativeQueued = 1;
    expect(await ctrl.sendPrompt('B'), isFalse);
    expect(host.turnControlTrace, ['send:A']);
    host.authoritativeQueued = 0;
    host.authoritativeRunning = true;
    expect(await ctrl.sendPrompt('B'), isFalse);
    expect(host.turnControlTrace, ['send:A']);
    host.authoritativeRunning = false;
    expect(await ctrl.sendPrompt('B'), isTrue);
    expect(host.turnControlTrace, ['send:A', 'model:fixture-next:low', 'permission:read-only', 'plan:/plan', 'send:B']);
    expect(host.attemptIds.toSet(), hasLength(2));
    expect(host.sentMessageSessionIds, [sid, sid]);
    expect(host.settingsWrites, isEmpty);
  });

  test('next-turn choices: effort-only updates cannot affect the current tool response', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧普通消息'
      ..stableModelDefault = true;
    final ctrl = await connectOrdinary(host);
    seedNextTurnCatalog(ctrl);
    expect(await ctrl.setModel('Next', 'Next', provider: 'deepseek', modelId: 'fixture-next', effortId: 'low'), isTrue);
    expect(await ctrl.sendPrompt('low A'), isTrue);
    await ctrl.setReasoningEffort('high');
    expect(ctrl.state.selectedModelEffortId, 'high');
    expect(ctrl.state.modelEffortId, 'low');
    expect(host.turnControlTrace, ['model:fixture-next:low', 'send:low A']);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    expect(await ctrl.sendPrompt('high B'), isTrue);
    expect(host.turnControlTrace, ['model:fixture-next:low', 'send:low A', 'model:fixture-next:high', 'send:high B']);
  });

  test('next-turn choices: unknown idle state or mismatched model receipt never sends or replays', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧普通消息'
      ..stableModelDefault = true
      ..noInputState = true;
    final ctrl = await connectOrdinary(host);
    seedNextTurnCatalog(ctrl);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    expect(await ctrl.setModel('下一模型', '下一模型', provider: 'deepseek', modelId: 'fixture-next'), isTrue);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    expect(await ctrl.sendPrompt('should not send'), isFalse);
    expect(host.turnControlTrace, isEmpty);
    host.noInputState = false;
    host.failModelReceipt = true;
    expect(await ctrl.sendPrompt('should not send'), isFalse);
    expect(host.turnControlTrace, ['model:fixture-next:low']);
    expect(host.attemptIds, isEmpty);
    ctrl.startNewChat();
    expect(ctrl.state.nextChatControls, isNull);
  });

  test('next-turn choices: Temporary Chat plan and permission never write host defaults', () async {
    final host = _MockEphemeralHost()..stableModelDefault = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('private A'), isTrue);
    expect(ctrl.state.isStreaming, isTrue);
    await ctrl.setPermission('read-only');
    expect(await ctrl.setPlanMode(true), isTrue);
    expect(host.turnControlTrace, ['send:private A']);
    expect(await ctrl.setModel('不能改变主机默认', '不同', provider: 'deepseek', modelId: 'different'), isFalse);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    expect(await ctrl.sendPrompt('private B'), isTrue);
    expect(host.turnControlTrace, ['send:private A', 'permission:read-only', 'plan:/plan', 'send:private B']);
    expect(host.planCalls, [true]);
    expect(host.settingsWrites, isEmpty);
    ctrl.exitTemporaryChat(silent: true);
    expect(ctrl.state.nextChatControls, isNull);
  });

  void useSyntheticAndroidLocal(GrassBagController ctrl) {
    final host = ctrl.state.activeHost;
    ctrl.state = ctrl.state.copyWith(hosts: [
      for (final item in ctrl.state.hosts)
        if (item.id == host.id) ManagedHost.fromJson({...item.toJson(), 'isLocal': true}) else item,
    ]);
  }

  testWidgets('permission UI: Android home shows the real updated default without creating a chat', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost()
      ..advertiseLocalAndroid = true
      ..configuredPermission = 'workspace-write'
      ..configuredRole = 'standard'
      ..stableModelDefault = true
      ..ordinaryHistory = '合成聊天';
    final scope = ProviderContainer();
    final ctrl = (await tester.runAsync(() async {
      final c = await connectOrdinary(host, provided: scope);
      await waitUntil(() => host.permissionReads > 0 && c.state.presets.length == 3);
      c.startNewChat();
      useSyntheticAndroidLocal(c);
      return c;
    }))!;
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope, child: const GrassBagApp(skipLaunchGate: true),
    ));
    Future<void> frame() async {
      await pumpAsyncFrames(tester, count: 5, step: const Duration(milliseconds: 110));
      expect(tester.takeException(), isNull);
    }
    try {
      await frame();
      final home = find.byType(ChatEmptyState);
      expect(home, findsOneWidget);
      final before = ctrl.state.activePermission;
      expect(before.id, 'workspace-write');
      await tester.tap(find.descendant(of: home, matching: find.text(before.name)).hitTestable());
      await frame();
      await tester.tap(find.byKey(const ValueKey('android-permission-tier-read-only')).hitTestable());
      await frame();
      expect(find.descendant(of: home, matching: find.text('只读模式')), findsOneWidget);
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(host.permissionSelections, isEmpty);
      expect(host.configuredPermission, 'read-only');
      expect(host.settingsWrites, hasLength(1));
      expect(host.createPayloads, isEmpty);
      expect(host.attemptIds, isEmpty);
      await tester.runAsync(() => ctrl.setConversationPermission('workspace-write'));
      await frame();
      expect(find.descendant(of: home, matching: find.text(before.name)), findsOneWidget);
      expect(find.descendant(of: home, matching: find.textContaining('待应用')), findsNothing);
    } finally {
      ctrl.startNewChat();
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('permission UI: rapid Android live reversal serializes host writes without a stale result', () async {
    final host = _MockEphemeralHost()
      ..advertiseLocalAndroid = true
      ..configuredPermission = 'workspace-write'
      ..ordinaryHistory = '合成聊天'
      ..holdPermission = Completer<void>();
    final ctrl = await connectOrdinary(host);
    useSyntheticAndroidLocal(ctrl);
    final first = ctrl.setConversationPermission('read-only');
    await waitUntil(() => host.permissionSelections.isNotEmpty);
    final latest = ctrl.setConversationPermission('workspace-write');
    try {
      await settleLoopbackIo();
      expect(host.permissionSelections, [('sess-saved-1', 'read-only')]);
    } finally {
      host.holdPermission!.complete();
      await Future.wait([first, latest]);
    }
    expect(host.permissionSelections, [('sess-saved-1', 'read-only'), ('sess-saved-1', 'workspace-write')]);
    expect(ctrl.state.activePermissionId, 'workspace-write');
    expect(host.settingsWrites, isEmpty);
  });

  for (final temporary in [false, true]) {
    for (final rejected in [false, true]) {
      test('permission UI: first plan uses control only and waits for DSH (temp=$temporary, reject=$rejected)', () async {
        final host = _MockEphemeralHost()
          ..advertiseLocalAndroid = true
          ..ordinaryHistory = '合成聊天'
          ..holdPlanReceipt = Completer<void>()
          ..rejectPlanReceipt = rejected;
        final ctrl = temporary ? await connectTemporary(host) : await connectOrdinary(host);
        if (!temporary) ctrl.startNewChat();
        useSyntheticAndroidLocal(ctrl);
        expect(await ctrl.setPlanMode(true), isTrue);
        expect(host.planControlCommands, isEmpty);
        final future = ctrl.sendPrompt('唯一的合成用户消息');
        await waitUntil(() => host.planControlCommands.isNotEmpty);
        try {
          expect(host.planControlCommands, ['/plan']);
          expect(host.planSideMessages, isEmpty);
          expect(host.planCalls, [temporary]);
          expect(host.attemptIds, isEmpty);
        } finally {
          host.holdPlanReceipt!.complete();
        }
        expect(await future, !rejected);
        expect(host.attemptIds, hasLength(rejected ? 0 : 1));
        expect(host.lastPrompt, rejected ? isNull : '唯一的合成用户消息');
        expect(host.settingsWrites, isEmpty);
        if (temporary && rejected) {
          await waitUntil(() => host.deletedEphemeralIds.isNotEmpty);
        }
      });
    }

    test('permission UI: live plan reversal is control only without another send (temp=$temporary)', () async {
      final host = _MockEphemeralHost()
        ..advertiseLocalAndroid = true
        ..ordinaryHistory = '合成聊天';
      final ctrl = temporary ? await connectTemporary(host) : await connectOrdinary(host);
      if (!temporary) ctrl.startNewChat();
      useSyntheticAndroidLocal(ctrl);
      expect(await ctrl.sendPrompt('唯一的已有消息'), isTrue);
      final sid = ctrl.state.activeSessionId;
      ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
      final ids = List<String>.of(host.attemptIds);
      final queued = List<Map<String, dynamic>>.of(host.queue);
      host.holdPlanReceipt = Completer<void>();
      final enter = ctrl.setPlanMode(true);
      await waitUntil(() => host.planControlCommands.isNotEmpty);
      final exit = ctrl.setPlanMode(false);
      try {
        await settleLoopbackIo();
        expect(host.planControlCommands, ['/plan']);
        expect(ctrl.state.selectedPlanMode, isFalse);
      } finally {
        host.holdPlanReceipt!.complete();
      }
      expect(await enter, isFalse); // Superseded, not a transport failure.
      expect(await exit, isTrue);
      expect(host.planControlCommands, ['/plan', '/plan off']);
      expect(host.planCalls, [temporary, temporary]);
      expect(host.planSideMessages, isEmpty);
      expect(host.attemptIds, ids);
      expect(host.queue, queued);
      expect(ctrl.state.activeSessionId, sid);
      expect(ctrl.state.planMode, isFalse);
      expect(host.settingsWrites, isEmpty);
    });
  }

  for (final rejected in [false, true]) {
    test('permission receipt: Android home confirms a real default immediately, without empty history (reject=$rejected)', () async {
      final host = _MockEphemeralHost()
        ..advertiseLocalAndroid = true
        ..configuredPermission = 'workspace-write'
        ..ordinaryHistory = '原对话'
        ..overlayRejectionStatus = (rejected ? 422 : null)
        ..holdPermissionDefault = Completer<void>();
      final ctrl = await connectOrdinary(host);
      ctrl.startNewChat();
      useSyntheticAndroidLocal(ctrl);
      final prior = ctrl.state.activePermissionId;
      final choose = ctrl.setConversationPermission('read-only');
      await waitUntil(() => host.settingsWrites.isNotEmpty);
      expect(ctrl.state.activePermissionId, prior);
      expect(ctrl.state.composerPermission.id, prior);
      expect(host.configuredPermission, 'workspace-write');
      expect(await ctrl.sendPrompt('权限未确认前不发'), isFalse);
      expect(host.createPayloads, isEmpty);
      expect(host.attemptIds, isEmpty);
      expect(host.permissionSelections, isEmpty);
      host.holdPermissionDefault!.complete();
      await choose;
      expect(ctrl.state.activePermissionId, rejected ? prior : 'read-only');
      expect(ctrl.state.composerPermission.id, rejected ? prior : 'read-only');
      expect(host.configuredPermission, rejected ? 'workspace-write' : 'read-only');
      expect(host.settingsWrites, hasLength(1));
      expect(host.permissionSelections, isEmpty);
      expect(host.createPayloads, isEmpty);
      if (rejected) {
        expect(ctrl.state.toast?.text, contains('主机配置覆盖'));
      } else {
        expect(await ctrl.sendPrompt('只按已确认的权限发送'), isTrue);
        expect(host.createPayloads.single['permission'], 'read-only');
      }
    });
  }

  for (final scenario in ['current', 'next-chat', 'enter-private', 'already-private']) {
    testWidgets('miniapp_open terminal device receipt follows the presentation ($scenario)', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()..ordinaryHistory = '离线小程序练习';
      final container = ProviderContainer();
      final registry = GbMiniAppRegistry.instance;
      void resetRegistry() {
        registry.resetForTest();
        GbMiniAppSkillRegistry.instance.resetForTest();
        GbMiniAppPermissionManager.instance.resetForTest();
      }
      resetRegistry();
      addTearDown(resetRegistry);
      const appId = 'miniapp-open-receipt-fixture';
      final startedPrivate = scenario == 'already-private';
      final ctrl = (await tester.runAsync(() async {
        final c = startedPrivate
            ? await connectTemporary(host, provided: container)
            : await connectOrdinary(host, provided: container);
        if (startedPrivate) expect(await c.sendPrompt('只验证临时会话隔离'), isTrue);
        await registry.upsertCustomApp(const GbMiniAppPackage(
          id: appId,
          name: '离线示例',
          initialPage: 'home',
          pages: {
            'home': GbMiniAppPageSpec(id: 'home', title: '离线示例', body: {'type': 'column'})
          },
        ));
        return c;
      }))!;
      ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
      final pending = Completer<void>();
      final watch = container.listen(
        appProvider.select((s) => s.pendingLaunchMiniApp),
        (_, item) {
          if (item?.id == appId && !pending.isCompleted) pending.complete();
        },
      );
      addTearDown(watch.close);
      final attemptIds = List<String>.of(host.attemptIds);
      final callId = 'open-receipt-$scenario';
      final ide = find.byType(MiniAppStudioIdePage);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true),
      ));
      await pumpAsyncFrames(tester, count: 5, step: const Duration(milliseconds: 140));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final origin = ctrl.state.chatScope;
      expect(origin.session, isNotNull);
      expect(ctrl.state.isTemporaryChat, startedPrivate);
      expect(ctrl.canEditChatProject?.call(), isTrue);
      try {
        await tester.runAsync(() async {
          host.activeWs!.add(jsonEncode({
            'op': 'event', 'seq': 111, 'channel': 'host', 'type': 'miniapp.rpc',
            'data': {
              'callId': callId, 'op': 'open', 'protocol': 2, 'sessionId': origin.session,
              'payload': {'appId': appId, 'mode': 'ide'},
            },
          }));
        });
        // Real socket I/O and widget microtasks have different clocks. Let
        // both deliver the request while withholding the presentation frame.
        await pumpUntilCondition(
          tester,
          () => pending.isCompleted || host.miniAppReplies.isNotEmpty,
          pumpFrames: false,
          reason: 'The decoder must reach the queued request.',
        );
        expect(pending.isCompleted, isTrue, reason: 'The decoder must reach the queued request.');
        expect(ide, findsNothing);
        if (scenario == 'next-chat') ctrl.startNewChat();
        if (scenario == 'enter-private') ctrl.startTemporaryChat(announce: false);
        if (scenario == 'next-chat' || scenario == 'enter-private') {
          expect(ctrl.state.chatScope, isNot(origin));
        }

        await tester.pump();
        await pumpUntilCondition(
          tester,
          () => host.miniAppReplies.isNotEmpty,
          step: null,
          reason: 'The host must receive the mini-app reply.',
        );
        await tester.pump(const Duration(milliseconds: 420));
        expect(host.miniAppReplies, hasLength(1));
        final reply = host.miniAppReplies.single;
        expect(reply['callId'], callId);
        final shouldOpen = scenario == 'current' || scenario == 'already-private';
        expect(ide, shouldOpen ? findsOneWidget : findsNothing);
        expect(reply['ok'], shouldOpen, reason: 'A rejected presentation must not send a positive tool receipt.');
        expect(reply['result']['requested'], shouldOpen ? true : isNot(true));
        if (!shouldOpen) {
          expect(reply['result']['retryable'], false);
          expect(reply['error'], isNotEmpty);
          expect(find.byType(GbMiniAppHostRunner), findsNothing);
        }
        expect(host.attemptIds, attemptIds);
        expect(await GrassBagStorage.instance.loadMiniAppState(appId), isNull);
      } finally {
        await finishStage2HydrationIfConnected(tester, ctrl);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final temporary in [false, true]) {
    testWidgets('inline response: one visible request, explicit submission and replay safety (temporary: $temporary)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 26);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 26);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final host = _MockEphemeralHost()..ordinaryHistory = '检查专注计时器的布局';
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = temporary ? await connectTemporary(host, provided: container)
            : await connectOrdinary(host, provided: container);
        if (temporary) expect(await c.sendPrompt('检查布局'), isTrue);
        return c;
      }))!;
      final baseline = host.attemptIds.length;
      final sid = ctrl.state.activeSessionId!;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      ctrl.setDark(true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true)));
      Future<void> tick([int count=6]) async {
        await pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);
      }
      await tick();
      final phase = ctrl.state.connectionPhase;
      var seq = 20;
      Future<void> emit(String id, String kind, Map<String, dynamic> payload, {String? to}) async {
        host.activeWs!.add(jsonEncode({
          'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.requested',
          'data': {'sessionId': to ?? sid, 'id': id, 'kind': kind, 'payload': payload},
        }));
        await tick();
      }
      Future<void> question([String prompt = '趋势图默认显示几天？']) => emit('period', 'user_questions', {
        'turnId': 'turn-1', 'wait': {'callId': 'period-call'},
        'questions': [{'id': 'span', 'question': prompt, 'options': ['一周', '两周']}],
      });
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(finder);
        await tick();
      }
      final inbox = find.byKey(const ValueKey('top-pending-inbox-pill'));
      await emit('action', 'approval', {'tool': 'write_file', 'file_path': 'src/focus/timer.ts'});
      await question();
      expect(ctrl.state.activePendingInteractionCount, 2);
      expect(ctrl.state.activePendingInteractionIndex, 0);
      expect(ctrl.state.activeQuestion, isNull);
      expect(find.text('仅本次允许'), findsOneWidget);
      expect(inbox, findsNothing);
      await tap(find.bySemanticsLabel('下一项').last);
      expect(find.text('趋势图默认显示几天？'), findsOneWidget);
      expect(ctrl.state.activePendingInteractionIndex, 1);
      expect(ctrl.state.pendingApprovalInteractionId, isNull);
      expect(host.decisions, isEmpty);
      await tap(find.text('两周'));
      expect(host.answers, isEmpty);
      final original = ctrl.state.pendingInteractions.last;
      await question();
      expect(ctrl.state.pendingInteractions.last, same(original));
      await tap(find.bySemanticsLabel('上一项').last);
      await tap(find.bySemanticsLabel('下一项').last);
      expect(find.text('提交选择'), findsOneWidget);
      expect(await ctrl.resolveInteractionById('period', 'allow'), isFalse);
      ctrl.state = ctrl.state.copyWith(connectionPhase: ConnectionPhase.reconnecting);
      await tick();
      expect(await ctrl.skipUserQuestion(), isFalse);
      await tap(find.text('提交选择'));
      expect(host.answers, isEmpty);
      expect(find.text('两周'), findsOneWidget);
      ctrl.state = ctrl.state.copyWith(connectionPhase: phase);
      await tick();
      if (!temporary) {
        host.eventsNotReady = true;
        await tap(find.text('提交选择'));
        expect(host.answers, hasLength(1));
        expect(find.text('提交选择'), findsOneWidget);
        host.eventsNotReady = false;
        host.mismatchedReceipt = true;
        await tap(find.text('提交选择'));
        expect(host.answers, hasLength(2));
        expect(find.text('提交选择'), findsOneWidget);
        host.mismatchedReceipt = false;
      }
      final before = host.answers.length;
      host.holdAnswer = Completer<void>();
      await tap(find.text('提交选择'));
      expect(host.answers, hasLength(before + 1));
      expect(host.answers.last, {
        'id': 'period', 'sessionId': sid, 'callId': 'period-call',
        'answers': {'answers': [{'id': 'span', 'selected': ['两周']}]},
      });
      expect(await ctrl.resolveUserQuestion({}, expected: original), isFalse);
      expect(await ctrl.skipUserQuestion(), isFalse);
      expect(host.answers, hasLength(before + 1));
      if (temporary) {
        host.activeWs!.add(jsonEncode({
          'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.resolved',
          'data': {'id': 'period', 'sessionId': sid, 'turnId': 'turn-1', 'kind': 'user_questions'},
        }));
        await tick();
        expect(ctrl.state.activeQuestion, isNull);
      }
      host.holdAnswer!.complete();
      await tick();
      await question();
      expect(ctrl.state.activePendingInteractionCount, 1);
      expect(ctrl.state.pendingApprovalInteractionId, 'action');
      expect(find.text('趋势图默认显示几天？'), findsNothing);
      await emit('other', 'user_questions', {'questions': [
        {'question': '其他对话中的问题', 'options': ['不能一键回答']},
      ]}, to: 'background');
      await tap(inbox);
      expect(find.text('其他对话中的问题'), findsOneWidget);
      expect(find.text('不能一键回答'), findsNothing);
      expect(find.text('待审批操作'), findsNothing);
      await tester.binding.handlePopRoute();
      await tick();
      expect(host.answers, hasLength(before + 1));

      // A new request with a reused ID must not inherit an earlier answer.
      await question('第二个问题');
      await tap(find.bySemanticsLabel('下一项').last);
      expect(find.text('第二个问题'), findsOneWidget);
      expect(find.text('提交选择'), findsNothing);
      expect(await ctrl.resolveUserQuestion({}, expected: original), isFalse);
      await tap(find.text('两周'));
      final last = ctrl.state.pendingInteractions.last;
      host.holdAnswer = Completer<void>();
      await tap(find.text('提交选择'));
      await question('新的问题');
      host.activeWs!.add(jsonEncode({
        'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.resolved',
        'data': {'id': 'period', 'settledBy': 'gbridge'},
      }));
      await tick();
      expect(ctrl.state.activeQuestion?.prompt, '新的问题');
      host.holdAnswer!.complete();
      await tick();
      expect(ctrl.state.activeQuestion?.prompt, '新的问题');
      expect(find.text('提交选择'), findsNothing);
      expect(await ctrl.skipUserQuestion(expected: last), isFalse);
      tester.view.physicalSize = const Size(320, 695);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      tester.view.viewInsets = const FakeViewPadding(bottom: 305);
      await tick();
      final field = find.byType(EditableText).last;
      await tester.ensureVisible(field);
      await tester.enterText(field, '只在此处回答');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tick();
      expect(host.answers, hasLength(before + 2));
      expect(find.text('新的问题'), findsOneWidget);
      await tap(find.text('提交回答').last);
      expect(host.answers, hasLength(before + 3));
      expect(host.answers.last['answers'], {
        'answers': [{'id': 'span', 'selected': [], 'custom': '只在此处回答'}],
      });
      expect(host.decisions, isEmpty);
      expect(host.attemptIds, hasLength(baseline));
      tester.view.resetViewInsets();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      if (temporary) {
        ctrl.exitTemporaryChat(silent: true);
        await tick();
        expect(ctrl.state.pendingInteractions.where((i) => i.sessionId == sid), isEmpty);
        await question('已关闭对话不得重现');
        expect(ctrl.state.pendingInteractions.where((i) => i.sessionId == sid), isEmpty);
        expect(ctrl.state.pendingInteractions.single.id, 'other');
        final prefs = await SharedPreferences.getInstance();
        final stored = prefs.getKeys().map(prefs.get).join();
        expect(stored, isNot(contains('只在此处回答')));
        expect(stored, isNot(contains('趋势图默认显示几天？')));
      }
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });
  }

  for (final temporary in [false, true]) {
    testWidgets('approval scope: real composer and inbox bind decisions to the original request (temporary: $temporary)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 695);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 26);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 26);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final host = _MockEphemeralHost()..ordinaryHistory = '检查专注计时器的布局';
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = temporary ? await connectTemporary(host, provided: container)
            : await connectOrdinary(host, provided: container);
        if (temporary) expect(await c.sendPrompt('检查布局'), isTrue);
        return c;
      }))!;
      final baseline = host.attemptIds.length;
      final sid = ctrl.state.activeSessionId!;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      ctrl.setDark(true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true)));
      Future<void> tick([int count=6]) async {
        await pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);
      }
      await tick();
      var seq = 10;
      Future<void> request(String id, {String tool='write_file', String path='src/focus/timer.ts'}) async {
        host.activeWs!.add(jsonEncode({
          'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.requested',
          'data': {'sessionId':sid, 'id':id, 'kind':'approval', 'payload':{
            'tool':tool, 'file_path':path, 'reason':'将每次计时调整到 25 分钟',
          }},
        }));
        await tick();
        expect(ctrl.state.pendingApprovalInteractionId, id);
        // Allow the takeover's wall-clock anti-mistap guard (260ms) to expire.
        await waitForRealWallClockGuard(tester, const Duration(milliseconds: 270));
      }
      Future<void> tap(Finder f) async {
        await tester.ensureVisible(f);
        await tester.pump(const Duration(milliseconds: 260));
        await tester.tap(f);
        await tick();
      }
      void full(String label) {
        final f = find.text(label).last;
        expect(f, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(f);
        expect(paragraph.didExceedMaxLines, isFalse, reason: label);
      }
      await request('first');
      expect(find.bySemanticsLabel('仅本次允许'), findsOneWidget);
      expect(find.bySemanticsLabel('本会话允许，查看范围并确认'), findsOneWidget);
      tester.view.viewInsets = const FakeViewPadding(bottom: 305);
      await tick();
      full('仅本次允许');
      full('本会话允许');
      tester.view.resetViewInsets();
      await tick();
      full('仅本次允许');
      full('拒绝');
      full('本会话允许');
      await tap(find.text('本会话允许').last);
      expect(host.decisions, isEmpty);
      expect(find.textContaining('MacStudio', findRichText: true), findsWidgets);
      if (temporary) {
        expect(find.textContaining('当前临时聊天', findRichText: true), findsWidgets);
      }
      expect(find.textContaining('工具「write_file」'), findsOneWidget);
      await tap(find.text('取消').last);
      expect(host.decisions, isEmpty);
      await tap(find.text('仅本次允许').last);
      expect(host.decisions, [('first','allow')]);
      host.activeWs!.add(jsonEncode({
        'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.requested',
        'data': {'sessionId':sid, 'id':'first', 'kind':'approval', 'payload':{
          'tool':'write_file', 'file_path':'src/focus/timer.ts', 'reason':'将每次计时调整到 25 分钟',
        }},
      }));
      await tick();
      expect(ctrl.state.pendingApprovalInteractionId, isNull);
      expect(host.decisions, hasLength(1));
      await request('second');
      // A pending question from another session supplies a real inbox entry.
      host.activeWs!.add(jsonEncode({
        'op': 'event', 'seq': ++seq, 'channel': 'host', 'type': 'interaction.requested',
        'data': {'sessionId': 'other-session', 'id': 'question', 'kind': 'user_questions',
          'payload': {'questions': [{'question': '趋势图显示几天？'}]}},
      }));
      await tick();
      await tap(find.byKey(const ValueKey('top-pending-inbox-pill')));
      expect(find.text('待回答提问'), findsOneWidget);
      expect(find.text('待审批操作'), findsNothing);
      expect(find.text('前往回答'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tick();
      // The complete, deliberately opened global inbox still handles approvals.
      final shell = tester.element(find.byType(GrassBagShell));
      unawaited(showPendingInboxSheet(shell, shell as WidgetRef));
      await tick();
      expect(find.text('待审批操作'), findsOneWidget);
      full('仅本次允许');
      full('拒绝');
      full('本会话允许');
      await tap(find.text('本会话允许').last);
      expect(host.decisions, hasLength(1));
      // Same ID, different request. The previous dialog is not a grant.
      await request('second',path:'src/focus/other.ts');
      await tap(find.text('本会话允许').last);
      expect(host.decisions, hasLength(1));
      expect(find.textContaining('src/focus/other.ts'), findsWidgets);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await tick();
      full('本会话允许');
      full('仅本次允许');
      full('拒绝');
      await tap(find.text('本会话允许').last);
      full('本会话允许');
      await tap(find.text('取消').last);
      expect(host.decisions, hasLength(1));
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tick();
      await tap(find.text('拒绝').last);
      expect(host.decisions, [('first','allow'), ('second','deny')]);
      await tester.binding.handlePopRoute();
      await tick();
      await request('third');
      await tap(find.text('本会话允许').last);
      expect(host.decisions, hasLength(2));
      await tap(find.text('本会话允许').last);
      expect(host.decisions, [('first','allow'),('second','deny'),('third','always')]);
      await request('fourth',tool:'phone_example');
      expect(find.text('本会话允许'), findsNothing);
      expect(await ctrl.resolveApproval('always'), isFalse);
      if (!temporary) {
        ctrl.state = ctrl.state.copyWith(connectionPhase: ConnectionPhase.reconnecting);
        expect(await ctrl.resolveApproval('allow'), isFalse);
        expect(ctrl.state.pendingApprovalInteractionId, 'fourth');
        expect(host.decisions, hasLength(3));
      } else {
        ctrl.exitTemporaryChat(silent:true);
        await tick();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('src/focus/timer.ts')));
      }
      expect(host.attemptIds, hasLength(baseline));
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });
  }

  const firstQueued = QueuedMessageItem(id:'first',text:'只保留在原来的输入框',mode:'queue',serverAcked:true);
  const secondQueued = QueuedMessageItem(id:'second',text:'后续事项',mode:'queue',serverAcked:true);

  const turns = [
    QueuedMessageItem(id: 'a', rpcId: 'ra', text: 'A', mode: 'queue', serverAcked: true),
    QueuedMessageItem(id: 'b', rpcId: 'rb', text: 'B', mode: 'queue', serverAcked: true),
  ];
  const order = ['a', 'b'];
  test('queue next: legacy connections do not simulate ordering', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '旧对话';
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: turns);
    expect(ctrl.canMoveQueuedTurn, isFalse);
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    expect(host.nextChanges, isEmpty);
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, isEmpty);
  });

  test('queue next: legacy temporary session without a lease cannot mutate order', () async {
    final host = _MockEphemeralHost()..advertiseNext = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('临时对话'), isTrue);
    ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: turns);
    expect(ctrl.canMoveQueuedTurn, isFalse);
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    expect(host.nextChanges, isEmpty);
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, hasLength(1));
  });

  test('queue next: only exact verified order can move, streaming, draft and other items survive', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '旧对话'..advertiseNext = true;
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: turns);
    ctrl.setComposerDraftForActiveHost('草稿');
    expect(ctrl.canMoveQueuedTurn, isTrue);
    expect(await ctrl.moveQueuedTurnFirst('b', expected: const ['wrong', 'b']), isFalse);
    expect(await ctrl.moveQueuedTurnFirst('a', expected: order), isFalse);
    ctrl.state = ctrl.state.copyWith(isStopping: true);
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    ctrl.state = ctrl.state.copyWith(isStopping: false, queuedMessages: [turns.first, secondQueued]);
    expect(ctrl.canMoveQueuedTurn, isFalse);
    expect(host.nextChanges, isEmpty);
    ctrl.state = ctrl.state.copyWith(queuedMessages: turns);
    host.refuseAck = true;
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    host.refuseAck = false;
    host.wrongOrder = true;
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    expect(ctrl.state.queuedMessages, turns);
    host.wrongOrder = false;
    host.holdQueue = Completer<void>();
    final pending = ctrl.moveQueuedTurnFirst('b', expected: order);
    await waitUntil(() => host.nextChanges.length == 3);
    expect(await ctrl.moveQueuedTurnFirst('b', expected: order), isFalse);
    expect(await ctrl.promoteQueuedMessage('a'), isFalse);
    expect(ctrl.state.queuedMessages, turns);
    ctrl.state = ctrl.state.copyWith(queuedMessages: [turns.first, secondQueued]);
    host.holdQueue!.complete();
    expect(await pending, isFalse);
    expect(ctrl.state.queuedMessages, [turns.first, secondQueued]);
    expect(ctrl.getComposerDraftForActiveHost(), '草稿');
    expect(ctrl.state.isStreaming, isTrue);
    expect(host.nextChanges, hasLength(3));
    expect(host.attemptIds, isEmpty);
    expect(host.queueChanges, isEmpty);
  });

  test('queue next: no late change after switching conversation', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧对话'
      ..advertiseNext = true
      ..holdQueue = Completer<void>();
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: turns);
    final pending = ctrl.moveQueuedTurnFirst('b', expected: order);
    await waitUntil(() => host.nextChanges.isNotEmpty);
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('新聊天');
    host.holdQueue!.complete();
    expect(await pending, isFalse);
    expect(ctrl.getComposerDraftForActiveHost(), '新聊天');
    expect(ctrl.state.queuedMessages, isEmpty);
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, isEmpty);
  });

  test('queue scope: temporary promote/remove use the ephemeral route only',()async{
    final host=_MockEphemeralHost();
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('temporary queue test'),isTrue);
    ctrl.state=ctrl.state.copyWith(isStreaming:true,queuedMessages:const[firstQueued]);
    await ctrl.promoteQueuedMessage('first');
    await ctrl.removeQueuedMessage('first');
    expect(host.queueChanges,[('promote','first',true),('remove','first',true)]);
    expect(host.attemptIds,hasLength(1));
    ctrl.exitTemporaryChat(silent:true);
    expect(ctrl.state.lastRemovedQueuedMessage,isNull);
    expect(ctrl.state.pendingOutbox,isEmpty);
    ctrl.handleAppPaused();
    await drainEventLoop(turns: 6);
    final prefs=await SharedPreferences.getInstance();
    expect(prefs.getKeys().map(prefs.get).join(),isNot(contains(firstQueued.text)));
  });

  test('queue scope: a failed removal keeps position and never offers restoration',()async{
    final host=_MockEphemeralHost()..ordinaryHistory='旧对话'..denyRemoval=true;
    final ctrl = await connectOrdinary(host);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued,secondQueued]);
    expect(await ctrl.removeQueuedMessage('first'),isFalse);
    expect(ctrl.state.queuedMessages,[firstQueued,secondQueued]);
    expect(ctrl.state.lastRemovedQueuedMessage,isNull);
    expect(host.attemptIds,isEmpty);
  });

  test('queue scope: pending removal is not a successful removal in another conversation',()async{
    final host=_MockEphemeralHost()..ordinaryHistory='旧对话'..holdQueue=Completer<void>();
    final ctrl=await connectOrdinary(host);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued,secondQueued]);
    final removing=ctrl.removeQueuedMessage('first');
    await waitUntil(()=>host.queueChanges.isNotEmpty);
    final beforeAck=ctrl.state.lastRemovedQueuedMessage;
    ctrl.startNewChat();
    host.holdQueue!.complete();
    await removing;
    expect(host.queueChanges,[('remove','first',false)]);
    expect(beforeAck,isNull);
    expect(ctrl.state.lastRemovedQueuedMessage,isNull);
    expect(ctrl.getComposerDraftForActiveHost(),isEmpty);
    expect(host.attemptIds,isEmpty);
  });

  test('queue scope: recall all never writes to a different draft after a switch',()async{
    final host=_MockEphemeralHost()..ordinaryHistory='旧对话'..holdQueue=Completer<void>();
    final ctrl=await connectOrdinary(host);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued,secondQueued]);
    final recalling=ctrl.recallAllQueuedMessages();
    await waitUntil(()=>host.queueChanges.isNotEmpty);
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('另一份草稿');
    host.holdQueue!.complete();
    await recalling;
    expect(ctrl.getComposerDraftForActiveHost(),'另一份草稿');
    expect(host.attemptIds,isEmpty);
  });

  test('queue scope: recalled rows require explicit server acceptance; no replay or draft on denial',()async{
    final host=_MockEphemeralHost()..ordinaryHistory='旧对话'..refuseAck=true;
    final ctrl=await connectOrdinary(host);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued,secondQueued]);
    expect(await ctrl.recallAllQueuedMessages(),isFalse);
    expect(ctrl.getComposerDraftForActiveHost(),isEmpty);
    expect(ctrl.state.queuedMessages,[firstQueued,secondQueued]);
    expect(host.attemptIds,isEmpty);
  });

  // Reproduce DSH's inbox -> turn/start -> claim -> user/message sequence.
  // Cut follow at a legal cursor, before the user event has any visible text.
  for (final temporary in [false, true]) {
    testWidgets('single tap across a split follow cursor and a deliberate identical send (temporary: $temporary)',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..retainOnReload = true
        ..historyOverride = [];
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = await connectTemporary(host, provided: container);
        if (!temporary) {
          c.exitTemporaryChat(silent: true);
          c.startNewChat();
        }
        return c;
      }))!;
      ctrl.state = ctrl.state.copyWith(enterToSendOverride: true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true),
      ));
      Future<void> tick([int n = 3]) =>
          pumpAsyncFrames(tester, count: n, step: const Duration(milliseconds: 35));
      await tick(16);
      const prompt = '检查同一条消息';
      const reply = '回复已收到';
      final editor = find.byType(EditableText).first;
      final action = find.byKey(const ValueKey('composer-action-btn'));
      final bubbles = find.descendant(of: find.byType(TurnView), matching: find.textContaining(prompt));
      var seq = 0;
      void frame(String type, Map<String, dynamic> data) {
        final sid = ctrl.state.activeSessionId!;
        host.activeWs!.add(jsonEncode({
          'op': type == 'turn.delta' ? 'delta' : 'event',
          'seq': ++seq, 'channel': 'session:$sid', 'type': type,
          'data': {'sessionId': sid, ...data},
        }));
      }
      for (var n = 1; n <= 2; n++) {
        // The existing Stop -> Send guard is based on wall time (320ms).
        if (n > 1) await waitForRealWallClockGuard(tester, const Duration(milliseconds: 330));
        host.holdMessageResponse = Completer<void>();
        await tester.enterText(editor, prompt);
        await tick();
        await tester.tap(action);
        for (var i = 0; i < 100 && host.attemptIds.length < n; i++) {
          await tick(1);
        }
        expect(host.attemptIds, hasLength(n));
        final request = host.attemptIds.last;
        final turn = 'turn-$n';
        final mid = 'message-$n';
        final offset = 11 * (n - 1);
        final user = {'id': mid, 'text': prompt};
        final staged = {'id': mid, 'rpcId': request, 'mode': 'queue', 'text': prompt};
        Future<void> check(String stage) async {
          await tick();
          expect(host.attemptIds, hasLength(n), reason: stage);
          expect(host.attemptIds.toSet(), hasLength(n), reason: stage);
          expect(ctrl.state.turns, hasLength(n), reason: stage);
          expect(ctrl.state.turns.last.stableKey, request, reason: stage);
          expect(bubbles, findsNWidgets(n), reason: stage);
          expect(find.byKey(const ValueKey('composer-queue-deck')), findsNothing, reason: stage);
        }
        await check('touch');
        frame('queue.updated', {'queue': [staged], 'eventSeq': offset});
        await check('inbox');
        frame('turn.start', {'turnId': turn, 'eventSeq': offset + 1});
        await check('start');
        // Old bridges lose the open turn's identity. New bridges send the
        // hidden turn marker instead, including on a nonempty history page.
        final legacy = n == 1;
        frame('turn.snapshot', {
          'turns': host.historyOverride, 'queue': [staged],
          'projections': {}, 'rawRevision': offset + 2,
          if (!legacy) 'openingTurnId': turn,
        });
        await check('resubscribe');
        frame('queue.updated', {'queue': [], 'eventSeq': offset + 2});
        await check('claim');
        host.holdMessageResponse!.complete();
        await check('ack');
        final echo = {
          'raw': {'type': 'user/message', 'seq': offset + 5},
          'eventSeq': offset + 5,
          'normalizedTurn': {'turnId': legacy ? 'turn-5' : turn, 'status': 'streaming', 'userMessage': user},
        };
        frame('session.event', echo);
        await check('opening user message');
        frame('session.event', echo);
        frame('turn.delta', {'turnId': turn, 'chunk': {'type': 'text-delta', 'index': 0, 'text': reply}});
        await check('replayed user message');
        expect(ctrl.state.turns.last.userMessage?.id, mid);
        expect(ctrl.state.turns.last.assistantText, reply);
        host.historyOverride!.add({
          'turnId': turn, 'status': 'completed', 'userMessage': user,
          'assistantText': reply, 'steps': const [],
        });
        frame('turn.completed', {'turnId': turn, 'eventSeq': offset + 10});
        await check('completed');
        frame('turn.snapshot', {'turns': host.historyOverride, 'queue': [], 'projections': {}});
        await tester.runAsync(ctrl.retryLoadActiveSession);
        await check('HTTP history and WS snapshot');
        expect(ctrl.state.isStreaming, isFalse);
        expect(ctrl.state.pendingOutbox, isEmpty);
        expect(tester.widget<EditableText>(editor).controller.text, isEmpty);
      }
      expect(host.modes, ['auto', 'auto']);
      if (temporary) {
        ctrl.exitTemporaryChat(silent: true);
        await tick();
        final prefs = await SharedPreferences.getInstance();
        final stored = prefs.getKeys().map(prefs.get).join();
        expect(stored, isNot(contains(prompt)));
        expect(stored, isNot(contains(reply)));
      }
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }


  for (final temporary in [false, true]) {
    testWidgets('queue recall includes typing between remove and confirmation (temporary: $temporary)',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原对话'
        ..returnQueue = true
        ..retainOnReload = true
        ..holdQueue = Completer<void>();
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = temporary
            ? await connectTemporary(host, provided: container)
            : await connectOrdinary(host, provided: container);
        if (temporary) expect(await c.sendPrompt('开始测试'), isTrue);
        return c;
      }))!;
      final baseline = host.attemptIds.length;
      ctrl.state = ctrl.state.copyWith(isStreaming: true, enterToSendOverride: true);
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container, child: const GrassBagApp(skipLaunchGate: true)));
      Future<void> settle() =>
          pumpAsyncFrames(tester, count: 5, step: const Duration(milliseconds: 120));
      await settle();
      Future<void> pumpUntil(bool Function() done) =>
          pumpUntilCondition(tester, done, step: const Duration(milliseconds: 1));
      final editor = find.byType(EditableText).first;
      String draft() => tester.widget<EditableText>(editor).controller.text;
      const queued = '  queuedLine();\n\n';
      await tester.enterText(editor, queued);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await settle();
      expect(ctrl.state.queuedMessages.single.id, 'item-1');
      expect(ctrl.state.queuedMessages.single.rawSerializedText, queued);
      expect(host.modes.skip(baseline), ['queue']);

      const before = '上一个编辑版本';
      await tester.enterText(editor, before);
      await tester.pump();
      final recall = find.byKey(const ValueKey('queue-recall-next'));
      await tester.tap(recall);
      await tester.tap(recall);
      await pumpUntil(() => host.queueChanges.isNotEmpty);
      expect(draft(), before);
      expect(ctrl.state.queuedMessages, hasLength(1));
      // Keep the 400 ms draft debounce pending through the real HTTP acknowledgement.
      final latest = temporary ? '  privateLine();\n' : '';
      await tester.enterText(editor, latest);
      await tester.pump(const Duration(milliseconds: 10));
      host.holdQueue!.complete();
      await pumpUntil(() => ctrl.state.queuedMessages.isEmpty);
      await tester.pump(const Duration(milliseconds: 20));
      final quickDraft = draft();
      await settle();
      expect(host.queueChanges, [('remove', 'item-1', temporary)]);
      expect(host.attemptIds, hasLength(baseline + 1));
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(quickDraft, latest + queued);
      expect(draft(), latest + queued);
      expect(ctrl.getComposerDraftForActiveHost(), latest + queued);
      expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
      if (temporary) {
        ctrl.exitTemporaryChat(silent: true);
        await settle();
        expect(draft(), isNot(contains('privateLine')));
        final prefs = await SharedPreferences.getInstance();
        for (final sample in ['queuedLine', 'privateLine', before]) {
          expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(sample)));
        }
      }
      await finishQueueHydration(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final temporary in [false, true]) {
    for (final single in [true, false]) {
      testWidgets('paused inbox: no replay on idle (single: $single, temporary: $temporary)', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final cancelReply = Completer<void>();
        addTearDown(() {
          if (!cancelReply.isCompleted) cancelReply.complete();
        });
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '原对话'
          ..returnQueue = true
          ..retainOnReload = true
          ..holdCancel = cancelReply;
        final container = ProviderContainer();
        final ctrl = (await tester.runAsync(() async {
          final c = temporary
              ? await connectTemporary(host, provided: container)
              : await connectOrdinary(host, provided: container);
          if (temporary) expect(await c.sendPrompt('开始'), isTrue);
          return c;
        }))!;
        final before = host.attemptIds.length;
        ctrl.state = ctrl.state.copyWith(isStreaming: true, enterToSendOverride: true);
        await tester.pumpWidget(UncontrolledProviderScope(
            container: container, child: const GrassBagApp(skipLaunchGate: true)));
        Future<void> tick([int count = 5]) =>
            pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 120));
        await tick();
        final editor = find.byType(EditableText).first;
        Finder key(String value) => find.byKey(ValueKey(value));
        String draft() => tester.widget<EditableText>(editor).controller.text;
        Future<void> send(String text) async {
          await tester.enterText(editor, text);
          await tester.pump();
          await tester.tap(key('composer-action-btn'));
          await tick();
        }
        const first = '  pausedFirst();\n';
        const second = 'pausedSecond();';
        const next = 'pausedNext();';
        await send(first);
        if (!single) await send(second);
        final ids = ['item-1', if (!single) 'item-2'];
        expect(ctrl.state.queuedMessages.map((q) => q.id), ids);
        expect(host.modes.skip(before), ['queue', if (!single) 'queue']);
        expect(draft(), isEmpty);
        // Actual loopback HTTP and the widget's fake timer don't share a
        // clock. Wait for the *state* from the real response while pumping
        // frames without advancing the debounce.
        Future<void> waitForLoopback(bool Function() ready, String reason) =>
            pumpUntilCondition(tester, ready, step: null, reason: reason);

        final sid = ctrl.state.activeSessionId;
        final paused = find.textContaining('已暂停 · 发新消息继续');
        await tester.tap(key('composer-action-btn'));
        await waitForLoopback(() => host.cancelCalls.isNotEmpty, 'the host received Stop');
        expect(host.cancelCalls.single.sid, sid);
        expect(host.cancelCalls.single.temporary, temporary);
        expect(host.cancelCalls.single.body, {
          if (temporary) 'ephemeralLease': 'test-grant-on-reload',
        });
        // Even after more than the display debounce, a held response must
        // still say stopping, not paused; messages must stay in the queue.
        await tester.pump(const Duration(milliseconds: 840));
        expect(ctrl.state.isStopping, isTrue);
        expect(find.text('正在停止'), findsOneWidget);
        expect(paused, findsNothing);
        expect(ctrl.state.queuedMessages.map((q) => q.id), ids);
        expect(host.queueChanges, isEmpty);
        expect(host.attemptIds, hasLength(before + ids.length));

        cancelReply.complete();
        await waitForLoopback(
          () => !ctrl.state.isStreaming && !ctrl.state.isStopping,
          'the client applied the accepted Stop response',
        );
        await tester.pump(); // Allow the queue to observe idle and start its timer.
        expect(paused, findsNothing);
        await tester.pump(const Duration(milliseconds: 660)); // The idle caption debounces for 650 ms.
        expect(ctrl.state.isStreaming, isFalse);
        expect(ctrl.state.isStopping, isFalse);
        expect(ctrl.state.queuedMessages.map((q) => q.id), ids);
        expect(host.queueChanges, isEmpty);
        expect(host.attemptIds, hasLength(before + ids.length));

        expect(key('queue-resume-send-btn'), findsNothing);
        expect(paused, findsOneWidget);
        final semantics = tester.ensureSemantics();
        try {
          await tester.pump();
          expect(
            find.bySemanticsLabel(RegExp(r'^查看消息队列，已暂停 · 发新消息继续')),
            findsOneWidget,
          );
        } finally {
          semantics.dispose();
        }
        expect(key('queue-recall-next'), single ? findsOneWidget : findsNothing);
        await tester.tap(key('queue-collapse-toggle'));
        await tick();
        expect(find.text('发送一条新消息后，DSH 会先按原顺序处理已有队列，无需重发。'), findsOneWidget);
        for (final id in ids) {
          expect(key('queue-tile-$id'), findsOneWidget);
          expect(key('queue-interrupt-$id'), findsNothing);
        }
        if (!single) {
          tester.view.physicalSize = const Size(320, 730);
          tester.platformDispatcher.textScaleFactorTestValue = 1.5;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tick();
          expect(find.text('发送一条新消息后，DSH 会先按原顺序处理已有队列，无需重发。'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
        Navigator.of(tester.element(key('queue-details'))).pop();
        await tick();
        expect(host.queueChanges, isEmpty);
        expect(host.attemptIds, hasLength(before + ids.length));
        if (single) {
          const editing = 'liveDraft();\n';
          await tester.enterText(editor, editing);
          await tester.pump();
          host.refuseAck = true;
          await tester.tap(key('queue-recall-next'));
          await tick();
          expect(host.queueChanges, [('remove', 'item-1', temporary)]);
          expect(ctrl.state.queuedMessages.single.id, 'item-1');
          expect(draft(), editing);
          expect(host.attemptIds, hasLength(before + 1));
          host.refuseAck = false;
          await tester.tap(key('queue-recall-next'));
          await tick();
          expect(ctrl.state.queuedMessages, isEmpty);
          expect(draft(), editing + first);
          expect(host.queueChanges, List.filled(2, ('remove', 'item-1', temporary)));
          expect(host.attemptIds, hasLength(before + 1));
        } else {
          // Only a NEW, deliberate message goes to DSH. It owns the
          // original A/B entries, including their IDs and attachments.
          final beforeNextReply = host.messageReplies;
          // Composer protects taps for 320 ms of wall-clock time after
          // Stop. Pumping the fake frame clock does not advance that guard.
          await waitForRealWallClockGuard(tester, const Duration(milliseconds: 330));
          await send(next);
          // Fixed fake frames don't bound delivery to the loopback host.
          // Require its reply and the editor's completed send, then retain all
          // of the exact modes, request IDs and non-replay assertions below.
          await waitForLoopback(
            () => host.attemptIds.length > before + ids.length &&
                host.messageReplies > beforeNextReply && draft().isEmpty,
            'the host received the deliberate new send and the editor applied its reply',
          );
          expect(host.modes.skip(before), ['queue', 'queue', 'auto']);
          expect(host.attemptIds, hasLength(before + 3));
          expect(host.attemptIds.toSet(), hasLength(before + 3));
          expect(host.lastPrompt, next);
          expect(host.queueChanges, isEmpty);
          expect(ctrl.state.queuedMessages.map((q) => q.id), ids);
          expect(draft(), isEmpty);
        }
        expect(ctrl.state.pendingOutbox, isEmpty);
        expect(host.cancelCalls, hasLength(1));
        if (!temporary) {
          ctrl.startNewChat();
          await tick();
        }
        if (temporary) {
          ctrl.exitTemporaryChat(silent: true);
          await tick();
          final prefs = await SharedPreferences.getInstance();
          for (final sample in ['pausedFirst', 'pausedSecond', 'pausedNext', 'liveDraft']) {
            expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(sample)));
          }
        }
        await finishQueueHydration(tester, ctrl);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  for (final temporary in [false, true]) {
    for (final lateAck in [false, true]) {
      testWidgets('resuming an idle queue never assigns C to A (temporary: $temporary, late ack: $lateAck)',
          (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '原对话'
          ..returnQueue = true
          ..exposeQueue = true
          ..retainOnReload = true;
        final container = ProviderContainer();
        final ctrl = (await tester.runAsync(() async {
          final c = temporary
              ? await connectTemporary(host, provided: container)
              : await connectOrdinary(host, provided: container);
          if (temporary) expect(await c.sendPrompt('初始请求'), isTrue);
          return c;
        }))!;
        final before = host.attemptIds.length;
        ctrl.state = ctrl.state.copyWith(isStreaming: true, enterToSendOverride: true);
        await tester.pumpWidget(UncontrolledProviderScope(
            container: container, child: const GrassBagApp(skipLaunchGate: true)));
        Future<void> tick([int count = 4]) =>
            pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 90));
        await tick();
        final editor = find.byType(EditableText).first;
        final button = find.byKey(const ValueKey('composer-action-btn'));
        Future<void> send(String text) async {
          await tester.enterText(editor, text);
          await tester.pump();
          await tester.tap(button);
          await tick();
        }
        const first = 'A_first';
        const second = 'B_second';
        // An intentional duplicate must still have a separate identity.
        final next = lateAck ? first : 'C_new';
        final rawNext = '  $next\n';
        await send(first);
        await send(second);
        await tester.tap(button);
        await tick(9);
        expect(ctrl.state.queuedMessages.map((q) => q.id), ['item-1', 'item-2']);
        expect(ctrl.state.isStreaming, isFalse);
        expect(host.cancelCalls.single.temporary, temporary);
        final sid = ctrl.state.activeSessionId!;
        final history = <Map<String, dynamic>>[
          for (final previous in ctrl.state.turns) {
            'turnId': previous.turnId, 'status': previous.status,
            if (previous.userMessage != null) 'userMessage': {
              'id': previous.userMessage!.id, 'text': previous.userMessage!.text,
            },
            'assistantText': previous.assistantText, 'steps': const [],
          },
        ];
        host.historyOverride = history;
        final baseLength = history.length;
        host.holdMessageResponse = Completer<void>();
        await waitForRealWallClockGuard(tester, const Duration(milliseconds: 330));
        await send(rawNext);
        expect(host.attemptIds, hasLength(before + 3));
        expect(host.attemptIds.toSet(), hasLength(before + 3));
        final request = host.attemptIds.last;
        expect(ctrl.state.turns, hasLength(baseLength));
        expect(ctrl.state.queuedMessages.last.rpcId, request);
        expect(ctrl.state.queuedMessages.last.syncPending, isTrue);
        final order = [...host.queue, {'id': 'item-3', 'rpcId': request, 'mode': 'queue', 'text': next}];
        // Keep the standard path and exercise the longest existing thermal batch.
        if (!temporary && !lateAck) ctrl.state = ctrl.state.copyWith(thermalReliefLevel: 2);
        var seq = 0;
        Future<void> frame(String type, int eventSeq, Map<String, dynamic> data) async {
          host.activeWs!.add(jsonEncode({
            'op': 'event', 'seq': ++seq, 'channel': 'session:$sid', 'type': type,
            'data': {'sessionId': sid, 'eventSeq': eventSeq, ...data},
          }));
          await tick(2);
          expect(host.attemptIds, hasLength(before + 3));
          expect(ctrl.state.turns.skip(baseLength).where((t) => t.stableKey == request &&
              t.userMessage?.id != 'item-3'), isEmpty, reason: '$type at $eventSeq');
        }
        // Captured from the installed 0.2.2-rc.5 controller and real bridge:
        // A is already claimed before C is acknowledged in the [B,C] inbox.
        host.queue..clear()..addAll(order.skip(1));
        host.autoInboxReply = List.of(host.queue);
        await frame('queue.updated', 23, {'queue': host.queue});
        if (!lateAck) {
          host.holdMessageResponse!.complete();
          await tick();
        }
        expect(ctrl.state.queuedMessages.map((q) => q.id), ['item-2', 'item-3']);
        expect(ctrl.state.queuedMessages.last.rawSerializedText, rawNext);
        expect(ctrl.state.queuedMessages.last.rpcId, request);
        for (var i = 0; i < 3; i++) {
          final turn = 'resumed-$i';
          final event = 24 + 7 * i;
          final user = {'id': order[i]['id'], 'text': order[i]['text']};
          await frame('turn.start', event, {'turnId': turn});
          host.queue..clear()..addAll(order.skip(i + 1));
          await frame('queue.updated', event + 1, {'queue': host.queue});
          if (i == 1 && lateAck) {
            // This HTTP snapshot still says [B,C] but WS just claimed B.
            host.holdMessageResponse!.complete();
            await tick();
          }
          expect(ctrl.state.queuedMessages.map((q) => q.id), order.skip(i + 1).map((q) => q['id']));
          await frame('session.event', event + 3, {
            'raw': {'type': 'user/message', 'seq': event + 3},
            'normalizedTurn': {'turnId': turn, 'status': 'streaming', 'userMessage': user},
          });
          // Socket receipt isn't UI publication: user/message is coalesced for
          // 16–48 real ms. No more frames are sent until this exact event has
          // crossed the reducer. Never poll for the expected message identity.
          bool published() => ctrl.state.turns.isNotEmpty &&
              ctrl.state.turns.last.turnId == turn && ctrl.state.turns.last.seqEnd == event + 3;
          await tester.runAsync(() => waitUntil(published));
          await tester.pump();
          expect(published(), isTrue, reason: 'session cursor ${event + 3} for $turn');
          expect(host.attemptIds, hasLength(before + 3));
          expect(ctrl.state.turns.skip(baseLength).where((t) => t.stableKey == request &&
              t.userMessage?.id != 'item-3'), isEmpty);
          expect(ctrl.state.turns.skip(baseLength).map((t) => t.userMessage?.id),
              order.take(i + 1).map((q) => q['id']));
          expect(ctrl.state.turns.last.userMessage?.text, user['text']);
          expect(tester.widgetList<TurnView>(find.byType(TurnView))
              .where((v) => v.turn.userMessage?.id == user['id']), hasLength(1));
          expect(find.descendant(of: find.byType(TurnView), matching: find.textContaining(next)),
              findsNWidgets((lateAck ? 1 : 0) + (i == 2 ? 1 : 0)));
          history.add({
            'turnId': turn, 'status': 'completed', 'userMessage': user,
            'assistantText': 'ok', 'steps': const [],
          });
          await frame('turn.completed', event + 6, {'turnId': turn});
        }
        expect(ctrl.state.turns.skip(baseLength).map((t) => t.userMessage?.text), [first, second, next]);
        expect(ctrl.state.queuedMessages, isEmpty);
        expect(host.modes.skip(before), ['queue', 'queue', 'auto']);
        expect(host.queueChanges, isEmpty);
        expect(ctrl.state.pendingOutbox, isEmpty);
        if (temporary) {
          ctrl.exitTemporaryChat(silent: true);
          await tick();
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(next)));
        } else {
          ctrl.startNewChat();
          await tick();
        }
        await finishQueueHydration(tester, ctrl);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  for (final proof in ['same request', 'different request', 'no request id']) {
    test('resuming an idle queue: only exact RPC proof can carry raw refs ($proof)', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '旧对话'
        ..holdMessageResponse = Completer<void>();
      final ctrl = await connectOrdinary(host);
      ctrl.state = ctrl.state.copyWith(queuedMessages: const [firstQueued], isStreaming: false);
      // Different occurrences intentionally have the SAME text.
      const raw = '  恢复后的输入  ';
      const refs = [{'kind': 'session', 'path': 'session:synthetic-ref'}];
      final send = ctrl.sendPrompt(firstQueued.text, rawSerializedText: raw, references: refs);
      await waitUntil(() => host.attemptIds.isNotEmpty);
      final request = host.attemptIds.single;
      expect(ctrl.state.queuedMessages.last.rpcId, request);
      host.autoInboxReply = [{
        'id': 'new-item', 'mode': 'queue', 'text': firstQueued.text,
        if (proof != 'no request id') 'rpcId': proof == 'same request' ? request : 'other',
      }];
      host.holdMessageResponse!.complete();
      expect(await send, isTrue);
      expect(host.modes, ['auto']);
      expect(host.queueChanges, isEmpty);
      expect(ctrl.state.turns.single.userMessage?.text, '旧对话');
      final received = ctrl.state.queuedMessages.single;
      expect(received.id, 'new-item');
      expect(received.serverAcked, isTrue);
      expect(received.rawSerializedText, proof == 'same request' ? raw : isNull);
      expect(received.references, proof == 'same request' ? refs : isEmpty);
    });
  }

  for (final temporary in [false, true]) {
    for (final switchChat in [false, true]) {
      test('resuming an idle queue: failed or stale response (temporary: $temporary, switch: $switchChat)', () async {
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '原对话'
          ..retainOnReload = true;
        final ctrl = temporary ? await connectTemporary(host) : await connectOrdinary(host);
        if (temporary) expect(await ctrl.sendPrompt('开始'), isTrue);
        final before = host.attemptIds.length;
        ctrl.state = ctrl.state.copyWith(queuedMessages: const [firstQueued], isStreaming: false);
        host.holdMessageResponse = Completer<void>();
        host.rejectMessage = !switchChat;
        const failed = 'new-idle-prompt';
        final send = ctrl.sendPrompt(failed);
        await waitUntil(() => host.attemptIds.length > before);
        expect(ctrl.state.queuedMessages.last.syncPending, isTrue);
        if (switchChat) {
          ctrl.startNewChat();
          ctrl.setComposerDraftForActiveHost('另一个草稿');
          host.autoInboxReply = [{
            'id': 'old-message', 'mode': 'queue', 'text': failed, 'rpcId': host.attemptIds.last,
          }];
        }
        host.holdMessageResponse!.complete();
        final sent = await send;
        expect(host.attemptIds, hasLength(before + 1));
        expect(host.queueChanges, isEmpty);
        if (switchChat) {
          expect(ctrl.state.queuedMessages, isEmpty);
          expect(ctrl.getComposerDraftForActiveHost(), '另一个草稿');
        } else {
          expect(sent, isFalse);
          expect(ctrl.state.queuedMessages, const [firstQueued]);
          expect(ctrl.state.turns.where((t) => t.userMessage?.text == failed), isEmpty);
        }
        if (temporary) {
          if (!switchChat) ctrl.exitTemporaryChat(silent: true);
          expect(ctrl.state.pendingOutbox, isEmpty);
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(failed)));
        }
      });
    }
  }

  const stopFirst = QueuedMessageItem(
      id: 'first', rpcId: 'rpc-a', mode: 'queue', text: 'task A', serverAcked: true, rawSerializedText: '  task A\n');
  const stopSecond = QueuedMessageItem(
      id: 'second', rpcId: 'rpc-b', mode: 'queue', text: 'task B', serverAcked: true, rawSerializedText: '  task B\n');
  for (final temporary in [false, true]) {
    for (final gesture in ['tap', 'only stop', 'recall']) {
      testWidgets('queue stop preserves waiting messages on $gesture (temporary: $temporary)',
          (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final host = _MockEphemeralHost()
          ..retainOnReload = true
          ..ordinaryHistory = '原对话'
          ..holdCancel = Completer<void>()
          ..cancelReply = {
            'v': 1, 'result': {'accepted': true},
            'queue': const [], // A late snapshot must not replace the current queue.
          };
        final container = ProviderContainer();
        final ctrl = (await tester.runAsync(() async {
          final c = temporary
              ? await connectTemporary(host, provided: container)
              : await connectOrdinary(host, provided: container);
          if (temporary) expect(await c.sendPrompt('开始'), isTrue);
          return c;
        }))!;
        final before = host.attemptIds.length;
        ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: const [stopFirst, stopSecond]);
        await tester.pumpWidget(UncontrolledProviderScope(
            container: container, child: const GrassBagApp(skipLaunchGate: true)));
        Future<void> tick([int count = 5]) =>
            pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 30));
        await tick(8);
        final editor = find.byType(EditableText).first;
        String draft() => tester.widget<EditableText>(editor).controller.text;
        final button = find.byKey(const ValueKey('composer-action-btn'));
        if (gesture == 'tap') {
          await tester.tap(button);
        } else {
          await tester.longPress(button);
          await tick(10);
          await tester.tap(find.text(gesture == 'recall' ? '停止并撤回本轮消息' : '仅停止当前生成'));
        }
        await tick();
        expect(host.cancelCalls, hasLength(1));
        expect(draft(), isEmpty);
        expect(ctrl.state.queuedMessages, const [stopFirst, stopSecond]);
        expect(ctrl.state.toast?.text, isNot(contains('已停止生成')));
        expect(ctrl.state.isStopping, isTrue);
        await tester.enterText(editor, '  live();\n');
        await tester.pump();
        host.holdCancel!.complete();
        for (int i = 0; i < 40 && ctrl.state.isStopping; i++) {
          await tick(1);
        }
        await tick();
        expect(ctrl.state.isStopping, isFalse);
        expect(ctrl.state.isStreaming, isFalse);
        expect(draft(), '  live();\n');
        expect(ctrl.state.queuedMessages, const [stopFirst, stopSecond]);
        if (gesture == 'recall') expect(ctrl.state.toast?.text, contains('本轮未撤回，排队消息保留'));
        expect(host.deletedEphemeralIds, isEmpty);
        expect(host.deletedNormalIds, isEmpty);
        final sent = host.cancelCalls.single;
        expect(sent.sid, ctrl.state.activeSessionId);
        expect(sent.temporary, temporary);
        expect(sent.body, {
          if (temporary) 'ephemeralLease': 'test-grant-on-reload',
        });
        expect(host.queueChanges, isEmpty);
        expect(host.attemptIds, hasLength(before));
        if (temporary) {
          ctrl.exitTemporaryChat(silent: true);
          await tick();
          final prefs = await SharedPreferences.getInstance();
          for (final sample in ['live();', 'task A', 'task B']) {
            expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(sample)));
          }
        }
        // The real host binding waits 400 ms before its secondary catalog
        // requests. Do not dispose the HTTP client while they open sockets.
        await finishQueueHydration(tester, ctrl);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  for (final scenario in ['legacy', 'missing', 'denied', 'network', 'unsupported']) {
    test('queue stop requires an acknowledgement and never retries: $scenario', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原对话'
        ..cancelStatus = switch (scenario) {'network' => 503, 'unsupported' => 404, _ => 200}
        ..cancelReply = {
          'v': 1,
          if (scenario != 'missing') 'result': {'accepted': scenario != 'denied'},
        };
      final ctrl = await connectOrdinary(host);
      ctrl.state = ctrl.state.copyWith(isStreaming: true, queuedMessages: const [stopFirst]);
      ctrl.setComposerDraftForActiveHost('already typing');
      ctrl.cancelStreaming();
      await waitUntil(() => host.cancelCalls.isNotEmpty && !ctrl.state.isStopping);
      expect(host.cancelCalls.single.body, isEmpty);
      expect(host.queueChanges, isEmpty);
      expect(host.attemptIds, isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), 'already typing');
      expect(ctrl.state.pendingComposerInsert, isNull);
      expect(ctrl.state.queuedMessages, const [stopFirst]);
      expect(ctrl.state.isStreaming, scenario != 'legacy');
      expect(ctrl.state.toast?.text,
          scenario == 'legacy' ? '已停止当前生成' : contains('未确认停止'));
    });
  }

  test('queue stop does not guess an unresolved enqueue or delete it behind the user', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..returnQueue = true
      ..holdQueueSend = Completer<void>();
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    final queued = ctrl.sendPrompt('仍在途中', mode: 'queue');
    await waitUntil(() => host.attemptIds.isNotEmpty);
    expect(ctrl.state.queuedMessages.single.syncPending, isTrue);
    ctrl.cancelStreaming();
    ctrl.cancelStreaming();
    await waitUntil(() => host.cancelCalls.isNotEmpty && !ctrl.state.isStopping);
    expect(host.cancelCalls.single.body, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    host.holdQueueSend!.complete();
    expect(await queued, isTrue);
    expect(ctrl.state.queuedMessages.single.id, 'item-1');
    expect(ctrl.state.queuedMessages.single.serverAcked, isTrue);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, hasLength(1));
  });

  for (final scenario in ['unavailable', 'delayed', 'switch', 'denied', 'newer', 'safe']) {
    test('queue stop before recall requires a fresh empty inbox: $scenario', () async {
      final host = _MockEphemeralHost()..ordinaryHistory = '原对话';
      final ctrl = await connectOrdinary(host);
      final sid = ctrl.state.activeSessionId!;
      final turn = ctrl.state.turns.single;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      host.holdCancel = Completer<void>();
      host.cancelReply = {
        'v': 1,
        'result': {'accepted': scenario != 'denied'},
        if (scenario != 'unavailable') 'queue': [],
      };
      if (scenario != 'unavailable') host.exposeQueue = true;
      if (scenario == 'newer') {
        host.historyOverride = [
          {'turnId': 't-2', 'status': 'streaming', 'userMessage': {'id': 'u-2', 'text': '下一条已经开始'}},
        ];
      }
      if (scenario == 'delayed') {
        host.queue.add({'id': 'first', 'rpcId': 'rpc-a', 'mode': 'queue', 'text': 'task A'});
      }
      final outcome = ctrl.recallTurn(turn);
      await waitUntil(() => host.cancelCalls.isNotEmpty);
      if (scenario == 'switch') {
        ctrl.startNewChat();
        ctrl.setComposerDraftForActiveHost('another draft');
      }
      host.holdCancel!.complete();
      expect(await outcome, scenario == 'safe');
      expect(host.cancelCalls.single.body, isEmpty);
      expect(host.queueChanges, isEmpty);
      expect(host.attemptIds, isEmpty);
      if (scenario == 'safe') {
        expect(ctrl.getComposerDraftForActiveHost(), '原对话');
        expect(ctrl.state.activeSessionId, isNull);
        return;
      }
      expect(host.deletedNormalIds, isEmpty);
      expect(host.deletedEphemeralIds, isEmpty);
      if (scenario == 'switch') {
        expect(ctrl.getComposerDraftForActiveHost(), 'another draft');
        expect(ctrl.getComposerDraftForScope(ctrl.state.activeHostId, sid), isEmpty);
      } else {
        expect(ctrl.state.activeSessionId, sid);
        expect(ctrl.state.turns.single.turnId, turn.turnId);
        expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
        expect(ctrl.state.toast?.text, contains('未撤回'));
        if (scenario == 'delayed') expect(ctrl.state.queuedMessages.single.id, 'first');
      }
    });
  }

  test('queue recall ignores a replacement RPC while the original removal is in flight', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..returnQueue = true
      ..holdQueue = Completer<void>();
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    expect(await ctrl.sendPrompt('相同内容', mode: 'queue', rawSerializedText: '  相同内容\n'), isTrue);
    final original = ctrl.state.queuedMessages.single;
    ctrl.setComposerDraftForActiveHost('另一份草稿');
    final pending = ctrl.recallQueuedMessage(original.id);
    await waitUntil(() => host.queueChanges.isNotEmpty);
    final sid = ctrl.state.activeSessionId!;
    host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': 41, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {
        'sessionId': sid,
        'queue': [{'id': original.id, 'rpcId': 'replaced', 'mode': 'queue', 'text': original.text}],
      },
    }));
    await waitUntil(() => ctrl.state.queuedMessages.single.rpcId == 'replaced');
    host.holdQueue!.complete();
    expect(await pending, isFalse);
    expect(ctrl.getComposerDraftForActiveHost(), '另一份草稿');
    expect(ctrl.state.queuedMessages.single.rpcId, 'replaced');
    expect(ctrl.state.queuedMessages.single.rawSerializedText, isNull);
    expect(ctrl.state.pendingComposerInsert, isNull);
    expect(host.queueChanges, [('remove', original.id, false)]);
    expect(host.attemptIds, hasLength(1));
  });

  test('queue recall scopes local reference envelopes even when two hosts repeat every ID', () async {
    final first = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..returnQueue = true;
    final ctrl = await connectOrdinary(first);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    expect(await ctrl.sendPrompt('shared', mode: 'queue', rawSerializedText: '  shared\n',
        references: const [{'kind': 'file', 'path': 'local.md'}]), isTrue);
    final original = ctrl.state.queuedMessages.single;
    expect(original.references, hasLength(1));
    final sid = ctrl.state.activeSessionId!;
    final second = _MockEphemeralHost()..ordinaryHistory = '同 ID 的另一台主机';
    await second.start();
    addTearDown(second.stop);
    final target = ctrl.addRemoteHost('http://127.0.0.1:${second.port}/?token=test-tok',
        name: 'OtherHost', autoProbe: false, silent: true)!;
    await ctrl.switchHost(target.id, awaitConnect: true);
    await waitUntil(() => ctrl.state.sessions.any((s) => s.id == sid));
    ctrl.selectSession(sid);
    await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
    expect(ctrl.state.activeHostId, target.id);
    expect(ctrl.state.turns.single.userMessage?.text, second.ordinaryHistory);
    second.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': 42, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {
        'sessionId': sid,
        'queue': [{'id': original.id, 'rpcId': original.rpcId, 'mode': 'queue', 'text': original.text}],
      },
    }));
    await waitUntil(() => ctrl.state.queuedMessages.isNotEmpty);
    final current = ctrl.state.queuedMessages.single;
    expect(current.rawSerializedText, isNull);
    expect(current.references, isEmpty);
    expect(await ctrl.recallQueuedMessage(current.id), isTrue);
    expect(ctrl.getComposerDraftForActiveHost(), 'shared');
    expect(ctrl.consumePendingComposerInsert()!.hydrateReferences, isEmpty);
    expect(first.queueChanges, isEmpty);
    expect(second.queueChanges, [('remove', original.id, false)]);
    expect(first.attemptIds, hasLength(1));
    expect(second.attemptIds, isEmpty);
  });

  test('queue recall preserves a continuous legacy row, not a recycled ID after removal', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..returnQueue = true;
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    expect(await ctrl.sendPrompt('shared', mode: 'queue', rawSerializedText: '  shared\n'), isTrue);
    final original = ctrl.state.queuedMessages.single;
    final sid = ctrl.state.activeSessionId!;
    void legacyFrame(int seq) {
      host.activeWs!.add(jsonEncode({
        'op': 'event', 'seq': seq, 'channel': 'session:$sid', 'type': 'queue.updated',
        'data': {
          'sessionId': sid,
          'queue': [{'id': original.id, 'mode': 'queue', 'text': original.text}],
        },
      }));
    }
    legacyFrame(43);
    await waitUntil(() => ctrl.state.queuedMessages.single.rpcId == null);
    expect(ctrl.state.queuedMessages.single.rpcId, isNull);
    expect(ctrl.state.queuedMessages.single.rawSerializedText, '  shared\n');
    expect(await ctrl.removeQueuedMessage(original.id, allowUndo: false), isTrue);
    legacyFrame(44);
    await waitUntil(() => ctrl.state.queuedMessages.isNotEmpty);
    expect(ctrl.state.queuedMessages.single.rawSerializedText, isNull);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    expect(host.attemptIds, hasLength(1));
  });

  test('queue recall leaves remote attachments in place; restore local captures without a second post', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '原对话';
    final ctrl = await connectOrdinary(host);
    const attachment = ComposerAttachment(
        id: 'one', name: 'test.md', mimeType: 'text/plain', sizeBytes: 11, uploadedId: 'r1');
    final remote = firstQueued.copyWith(hasAttachments: true, attachmentCount: 1);
    final local = secondQueued.copyWith(
        rawSerializedText: '  pending();\n', attachments: [attachment],
        hasAttachments: true, attachmentCount: 1);
    ctrl.state = ctrl.state.copyWith(queuedMessages: [remote, local], pendingAttachments: [attachment]);
    expect(await ctrl.recallQueuedMessage(remote.id), isFalse);
    expect(host.queueChanges, isEmpty);
    expect(await ctrl.removeQueuedMessage(local.id), isTrue);
    ctrl.setComposerDraftForActiveHost('  active  ');
    ctrl.restoreRemovedQueueDraft(local.id);
    ctrl.restoreRemovedQueueDraft(local.id);
    expect(ctrl.state.pendingAttachments, [attachment]);
    expect(ctrl.getComposerDraftForActiveHost(), '  active  \n  pending();\n');
    expect(ctrl.state.queuedMessages, [remote]);
    expect(host.queueChanges, [('remove', local.id, false)]);
    expect(host.attemptIds, isEmpty);
  });

  test('queue recall does not enrich another session or reused item ID with a private envelope', () async {
    final host = _MockEphemeralHost()..returnQueue = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('开始'), isTrue);
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    expect(await ctrl.sendPrompt('localMarker', mode: 'queue',
        rawSerializedText: '  localMarker\n'), isTrue);
    final sid = ctrl.state.activeSessionId!;
    final original = ctrl.state.queuedMessages.single;
    expect(original.rawSerializedText, '  localMarker\n');
    var seq = 40;
    void queueEvent(String session, String rpc) {
      host.activeWs!.add(jsonEncode({
        'op': 'event',
        'seq': ++seq,
        'channel': 'session:$session',
        'type': 'queue.updated',
        'data': {
          'sessionId': session,
          'queue': [{'id': original.id, 'rpcId': rpc, 'mode': 'queue', 'text': 'other'}],
        },
      }));
    }
    queueEvent('sess-saved-1', original.rpcId!);
    await waitUntil(() => ctrl.queuedSessionsForActiveHost().any((s) => !s.isActive));
    final other = ctrl.queuedSessionsForActiveHost().singleWhere((s) => !s.isActive).items.single;
    queueEvent(sid, 'replacement');
    await waitUntil(() => ctrl.state.queuedMessages.single.rpcId == 'replacement');
    final replacement = ctrl.state.queuedMessages.single;
    expect(await ctrl.recallQueuedMessage(replacement.id), isTrue);
    final recalled = ctrl.getComposerDraftForActiveHost();
    ctrl.exitTemporaryChat(silent: true);
    expect(other.rawSerializedText, isNull);
    expect(other.recallDraftText, 'other');
    expect(replacement.rawSerializedText, isNull);
    expect(recalled, 'other');
    expect(ctrl.state.pendingComposerInsert, isNull);
    expect(host.attemptIds, hasLength(2));
    expect(host.queueChanges, [('remove', 'item-1', true)]);
  });

  for (final temporary in [false,true]) {
    testWidgets('queue flow: distinct identical messages, priority, edit, steer and recall (temporary: $temporary)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390,844);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原对话'
        ..returnQueue = true
        ..advertiseNext = true
        ..retainOnReload = true;
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = temporary ? await connectTemporary(host,provided:container)
            : await connectOrdinary(host,provided:container);
        if (temporary) expect(await c.sendPrompt('开始测试'),isTrue);
        return c;
      }))!;
      final baseline=host.attemptIds.length;
      ctrl.state = ctrl.state.copyWith(isStreaming:true,enterToSendOverride:true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container:container, child:const GrassBagApp(skipLaunchGate:true)));
      Future<void> tick([int count=4]) async {
        await pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 95));
        await tester.pump(const Duration(milliseconds:260));
      }
      await tick();
      final editor=find.byType(EditableText).first;
      Finder key(String value)=>find.byKey(ValueKey(value));
      Future<void> tap(String name)async{
        final target=key(name);
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tick();
      }
      expect(ctrl.state.isDshConnected,isTrue);
      const original='排队草稿测试';
      for (int index=0;index<2;index++) {
        await tester.enterText(editor,original);
        await tick(1);
        await tester.tap(key('composer-action-btn'));
        await tester.tap(key('composer-action-btn'));
        await tick();
        expect(ctrl.state.queuedMessages,hasLength(index+1));
      }
      expect(host.attemptIds.toSet(),hasLength(baseline+2));
      expect(host.attemptIds,hasLength(baseline+2));
      expect(host.modes.skip(baseline),['queue','queue']);
      expect(ctrl.state.queuedMessages.map((q)=>q.id),['item-1','item-2']);
      await tester.enterText(editor,'正在编辑');
      await tick(1);
      final beforeBrowsingDeleted = (host.deletedNormalIds.length, host.deletedEphemeralIds.length);
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.drag(key('queue-preview-vertical'), const Offset(0, -30));
      await tick();
      expect(find.text('2 / 2'), findsOneWidget);
      expect(key('queue-details'), findsNothing);
      expect(ctrl.state.queuedMessages.map((q) => q.id), ['item-1', 'item-2']);
      expect(host.attemptIds, hasLength(baseline + 2));
      expect(host.nextChanges, isEmpty);
      expect(host.queueChanges, isEmpty);
      expect(
        (host.deletedNormalIds.length, host.deletedEphemeralIds.length),
        beforeBrowsingDeleted,
      );

      await tap('queue-open-all');
      expect(host.queueChanges, isEmpty);
      final semantics = tester.ensureSemantics();
      try {
        for (var position = 1; position <= 2; position++) {
          final steer = key('queue-promote-item-$position');
          expect(steer.hitTestable(), findsOneWidget);
          expect(tester.getSize(steer).shortestSide, greaterThanOrEqualTo(48));
          expect(
            find.bySemanticsLabel('将第 $position 条改为插话，当前步骤后加入本轮'),
            findsOneWidget,
          );
        }
      } finally {
        semantics.dispose();
      }
      expect(key('queue-next-item-1'), findsNothing);
      final priority = key('queue-next-item-2');
      expect(tester.getSize(priority).shortestSide, greaterThanOrEqualTo(48));
      expect(find.bySemanticsLabel('第 2 条下轮优先，不打断当前回复'), findsOneWidget);
      expect(ctrl.canMoveQueuedTurn, isTrue);
      host.wrongOrder = true;
      await tap('queue-next-item-2');
      expect(find.text('未确认更改，请核对最新顺序。'), findsOneWidget);
      expect(ctrl.state.queuedMessages.map((q) => q.id), ['item-1', 'item-2']);
      host.wrongOrder = false;
      await tester.ensureVisible(priority);
      await tester.tap(priority);
      await tester.tap(priority);
      await tick();
      expect(find.text('未确认更改，请核对最新顺序。'), findsNothing);
      expect(ctrl.state.queuedMessages.map((q) => q.id), ['item-2', 'item-1']);
      expect(ctrl.state.queuedMessages.every((q) => q.mode == 'queue'), isTrue);
      expect(ctrl.state.isStreaming, isTrue);
      expect(key('queue-next-item-1'), findsOneWidget);
      expect(key('queue-next-item-2'), findsNothing);
      expect(host.nextChanges, hasLength(2));
      expect(host.temporaryNext, [temporary, temporary]);
      expect(host.nextChanges.last, {
        'bootId': 'boot-ephem-test', 'itemId': 'item-2', 'expected': ['item-1','item-2'],
        if (temporary) 'ephemeralLease': 'test-grant-on-reload',
      });
      expect(host.queueChanges, isEmpty);
      expect(host.attemptIds, hasLength(baseline+2));
      expect(tester.widget<EditableText>(editor).controller.text, '正在编辑');
      await tap('queue-text-item-1');
      expect(find.text('编辑排队消息'),findsOneWidget);
      await tester.enterText(find.byType(EditableText).last,'只改第一条');
      await tester.pump();
      await tester.tap(find.text('保存修改')); await tick(6);
      expect(ctrl.state.queuedMessages.map((q)=>q.cleanDisplayText),[original, '只改第一条']);
      expect(tester.getSize(key('queue-promote-item-2')).shortestSide, greaterThanOrEqualTo(48));
      await tap('queue-promote-item-2');
      expect(ctrl.state.queuedMessages.map((q)=>q.id),['item-2','item-1']);
      expect(ctrl.state.queuedMessages.first.mode,'steer');
      await tap('queue-recall-item-2');
      expect(ctrl.state.queuedMessages.single.id,'item-1');
      expect(tester.widget<EditableText>(editor).controller.text,'正在编辑\n$original');
      expect(host.queueChanges,[('edit','item-1',temporary),('promote','item-2',temporary),('remove','item-2',temporary)]);
      expect(host.attemptIds,hasLength(baseline+2),reason:'inspect/edit/promote/recall cannot emit a prompt');
      expect(ctrl.state.pendingOutbox,isEmpty);
      if(temporary){
        ctrl.exitTemporaryChat(silent:true);
        await tick();
        expect(ctrl.state.queuedMessages,isEmpty);
        final prefs=await SharedPreferences.getInstance();
        expect(prefs.getKeys().map(prefs.get).join(),isNot(contains(original)));
      }
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds:15));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  test('queue scope: stale interruption callbacks cannot replay a paused inbox', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '旧对话';
    final ctrl = await connectOrdinary(host);
    for (final rows in const [[firstQueued], [firstQueued, secondQueued]]) {
      ctrl.state = ctrl.state.copyWith(queuedMessages: rows, isStreaming: false);
      expect(await ctrl.sendQueuedMessageNow('first'), isFalse);
      expect(ctrl.state.queuedMessages, rows);
    }
    ctrl.state = ctrl.state.copyWith(queuedMessages: const [firstQueued], isStreaming: true, isStopping: true);
    expect(await ctrl.sendQueuedMessageNow('first'), isFalse);
    expect(host.attemptIds, isEmpty);
    expect(host.queueChanges, isEmpty);
  });

  test('queue scope: interruption that becomes idle mid-remove restores only after acknowledgement', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧对话'
      ..holdQueue = Completer<void>();
    final ctrl = await connectOrdinary(host);
    ctrl.state = ctrl.state.copyWith(queuedMessages: const [firstQueued], isStreaming: true);
    final run = ctrl.sendQueuedMessageNow('first');
    await waitUntil(() => host.queueChanges.isNotEmpty);
    ctrl.state = ctrl.state.copyWith(isStreaming: false);
    expect(await ctrl.sendQueuedMessageNow('first'), isFalse);
    expect(ctrl.state.queuedMessages.single, firstQueued);
    host.holdQueue!.complete();
    expect(await run, isFalse);
    expect(host.queueChanges, [('remove', 'first', false)]);
    expect(host.attemptIds, isEmpty);
    expect(ctrl.state.queuedMessages, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), contains(firstQueued.text));
  });

  test('queue scope: aborting a turn with pending siblings never emulates sorting by replay',()async{
    final host=_MockEphemeralHost()..ordinaryHistory='旧对话';
    final ctrl=await connectOrdinary(host);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued,secondQueued],isStreaming:true);
    expect(await ctrl.sendQueuedMessageNow('first'),isFalse);
    expect(host.attemptIds,isEmpty);
    expect(host.queueChanges,isEmpty);
    ctrl.state=ctrl.state.copyWith(queuedMessages:const[firstQueued]);
    expect(await ctrl.sendQueuedMessageNow('first'),isTrue);
    expect(host.modes,['interrupt']);
    expect(host.queueChanges,[('remove','first',false)]);
    expect(host.attemptIds,hasLength(1));
  });

  for (final earlier in ['继续', '检查完这一项就继续', '完全不同的旧消息']) {
    test('outbox: a refresh cannot confirm a pending prompt with older history: $earlier', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = earlier
        ..holdMessageResponse = Completer<void>();
      final ctrl = await connectOrdinary(host);
      final send = ctrl.sendPrompt('继续');
      await waitUntil(() => host.attemptIds.isNotEmpty);
      final request = host.attemptIds.single;
      expect(ctrl.state.pendingOutbox.single.id, request);
      await ctrl.retryLoadActiveSession();
      final during = ctrl.state.pendingOutbox.map((e) => (e.id, e.status)).toList();
      final stored = await GrassBagStorage.instance.loadPendingOutbox();
      host.holdMessageResponse!.complete();
      expect(await send, isTrue);
      expect(during, [(request, 'sending')]);
      expect(stored.single['id'], request);
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(host.attemptIds, hasLength(1));
    });
  }

  test('outbox: a failed repeat remains reviewable without replacing a different draft', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '检查完这一项就继续'
      ..rejectMessage = true;
    final ctrl = await connectOrdinary(host);
    expect(await ctrl.sendPrompt('继续'), isFalse);
    final request = host.attemptIds.single;
    ctrl.setComposerDraftForScope(ctrl.state.activeHostId, ctrl.state.activeSessionId, '我的下一项也要继续');
    await ctrl.retryLoadActiveSession();
    expect(ctrl.state.unsentOutboxForActiveHost.map((i) => i.id), [request]);
    expect(ctrl.getComposerDraftForActiveHost(), '我的下一项也要继续');
    expect(host.attemptIds, hasLength(1));
    host.acceptedRequestIds.add('a-different-request');
    await ctrl.retryLoadActiveSession();
    expect(ctrl.state.unsentOutboxForActiveHost.map((i) => i.id), [request]);
    host.acceptedRequestIds.add(request);
    await ctrl.retryLoadActiveSession();
    expect(host.receiptProbes.last, request);
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), '我的下一项也要继续');
    expect(host.attemptIds, hasLength(1));
  });

  for (final temporary in [false, true]) {
    for (final scenario in [
      'declined', 'unknown', 'accepted', 'early', 'late', 'ws', 'same-text',
      'edited-during-send',
      if (!temporary) ...['attachment', 'replace-attachment'],
      'replace-reference', 'during-reference', 'accepted-reference',
      'receipt', 'wrong-receipt', 'legacy-match', 'legacy-no-match',
      if (!temporary) 'late-receipt',
    ]) {
      testWidgets('queue receipt: $scenario (temporary: $temporary)', (tester) async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const events = MethodChannel('dev.grassbag/native_events');
        messenger.setMockMethodCallHandler(events, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(events, null));
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '历史对话'
          ..retainOnReload = true
          ..exposeQueue = true;
        final container = ProviderContainer();
        final ctrl = (await tester.runAsync(() async {
          final c = temporary ? await connectTemporary(host, provided: container)
              : await connectOrdinary(host, provided: container);
          if (temporary) expect(await c.sendPrompt('正在生成'), isTrue);
          return c;
        }))!;
        final before = host.attemptIds.length;
        ctrl.state = ctrl.state.copyWith(isStreaming: true, enterToSendOverride: true);
        await tester.pumpWidget(UncontrolledProviderScope(
          container: container, child: const GrassBagApp(skipLaunchGate: true)));
        Future<void> tick([int n = 5]) =>
            pumpAsyncFrames(tester, count: n, step: const Duration(milliseconds: 112));
        await tick();
        final editor = find.byType(EditableText).first;
        String draft() => tester.widget<EditableText>(editor).controller.text;
        final sid = ctrl.state.activeSessionId!;
        final withAttachment = scenario.contains('attachment');
        const original = ComposerAttachment(
          id: 'first', name: '清单.txt', mimeType: 'text/plain', sizeBytes: 10, uploadedId: 'file-1',
        );
        const replacement = ComposerAttachment(
          id: 'second', name: '清单.txt', mimeType: 'text/plain', sizeBytes: 10, uploadedId: 'file-2',
        );
        host.returnQueue = scenario == 'accepted';
        host.acceptMessage = false;
        host.unknownAck = scenario == 'unknown' || scenario.startsWith('legacy');
        host.autoInboxReply = [];
        host.rejectMessage = !host.unknownAck && scenario != 'declined';
        host.holdMessageResponse = Completer<void>();
        const raw = '  队列中的下一条\n';
        if (withAttachment) ctrl.setPendingAttachments([original]);
        final reference = scenario.endsWith('-reference');
        if (reference) {
          ctrl.insertComposerReference('a/notes.md', label: 'notes.md', insertIntoText: false);
          await tick(2);
        }
        await tester.enterText(editor, raw);
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
        await tick();
        expect(host.attemptIds.length, before + 1);
        expect(host.modes.last, 'queue');
        final req = host.attemptIds.last;
        expect(host.lastMessageLease, temporary ? 'test-grant-on-reload' : isNull);
        final row = {'id': 'item-confirmed', 'rpcId': req, 'mode': 'queue', 'text': raw.trim()};
        Future<void> sync() async {
          await tester.runAsync(() => ctrl.retryLoadActiveSession());
          await tick();
        }
        Future<void> deliver() async {
          if (scenario == 'ws') {
            host.activeWs!.add(jsonEncode({
              'op': 'event', 'seq': 47, 'channel': 'session:$sid', 'type': 'queue.updated',
              'data': {'sessionId': sid, 'eventSeq': 47, 'queue': [row]},
            }));
            await tick();
          } else {
            host.queue.add(row);
            await sync();
          }
          final confirmed = ctrl.state.queuedMessages.where((q) => q.serverAcked && q.rpcId == req);
          expect(confirmed, hasLength(1));
          expect(confirmed.single.rawSerializedText, raw);
          if (withAttachment) expect(confirmed.single.attachments, [original]);
          if (temporary) expect(ctrl.state.turns, isNotEmpty);
        }
        if (scenario == 'early') await deliver();
        if (scenario == 'receipt' || scenario == 'wrong-receipt') {
          host.acceptedRequestIds.add(scenario == 'receipt' ? req : 'foreign-id');
        }
        if (scenario.startsWith('legacy')) {
          host.autoInboxReply = [
            {...row, if (scenario == 'legacy-no-match') 'rpcId': 'other-request'},
          ];
        }
        Future<void> replaceReference() async {
          // Replace a/notes.md with b/notes.md, keeping the same display name.
          final token = find.text('notes.md', findRichText: true);
          expect(token, findsOneWidget);
          final chip = find.ancestor(of: token, matching: find.byType(Row)).at(1);
          final close = find.descendant(of: chip, matching: find.byIcon(CupertinoIcons.xmark));
          await tester.tap(close);
          await tick(5);
          expect(token, findsNothing);
          ctrl.insertComposerReference('b/notes.md', label: 'notes.md', insertIntoText: false);
          await tick(3);
          expect(token, findsOneWidget);
        }
        if (scenario == 'during-reference' || scenario == 'accepted-reference') {
          await replaceReference();
          if (scenario == 'accepted-reference') {
            host.rejectMessage = false;
            host.acceptMessage = true;
            host.autoInboxReply = [row];
          }
        }
        if (scenario == 'edited-during-send') {
          await tester.enterText(editor, raw);
          await tester.pump();
        }
        host.holdMessageResponse!.complete();
        await tick();
        final toast = ctrl.state.toast?.text;
        final initiallyAccepted = const ['accepted', 'early', 'receipt', 'legacy-match', 'accepted-reference'].contains(scenario);
        expect(draft(), initiallyAccepted ? '' : raw);
        if (scenario == 'declined') {
          expect(toast, contains('拒绝'));
        } else if (!initiallyAccepted) {
          expect(toast, contains('未确认'));
        }
        if (withAttachment) expect(ctrl.state.pendingAttachments, [original]);
        if (scenario == 'same-text') {
          // Delete and retype while the persistence debounce is still open.
          await tester.enterText(editor, '另一份草稿');
          await tester.enterText(editor, raw);
          await tester.pump();
        } else if (scenario == 'replace-attachment') {
          ctrl.setPendingAttachments([replacement]);
        } else if (scenario == 'replace-reference') {
          await replaceReference();
        }
        final later = const [
          'late', 'ws', 'same-text', 'edited-during-send',
          'attachment', 'replace-attachment', 'replace-reference', 'during-reference',
        ].contains(scenario);
        if (later) await deliver();
        if (scenario == 'late-receipt') {
          host.acceptedRequestIds.add(req);
          await sync();
        }
        final cleared = initiallyAccepted ||
            const ['late-receipt', 'late', 'ws', 'attachment'].contains(scenario);
        expect(draft(), cleared ? '' : raw);
        expect(ctrl.getComposerDraftForActiveHost(), cleared ? '' : raw);
        if (later || scenario == 'late-receipt') {
          expect(ctrl.state.toast?.text, isNot(contains('未确认')));
        }
        if (scenario == 'replace-attachment') {
          expect(ctrl.state.pendingAttachments, [replacement]);
        } else {
          expect(ctrl.state.pendingAttachments, isEmpty);
        }
        expect(host.attemptIds.length, before + 1);
        expect(host.queueChanges, isEmpty);
        expect(ctrl.state.pendingOutbox, isEmpty);
        if (reference) {
          expect(host.referencePaths, ['a/notes.md']);
          // Only a second deliberate tap can issue this second request.
          if (draft().isEmpty) await tester.enterText(editor, raw);
          host.returnQueue = true;
          ctrl.state = ctrl.state.copyWith(isStreaming: true);
          await tick(2);
          await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
          await tick();
          expect(host.attemptIds.length, before + 2);
          expect(host.attemptIds.last, isNot(req));
          expect(host.referencePaths, ['b/notes.md']);
        }
        if (temporary) {
          expect(host.receiptProbes, isEmpty);
          ctrl.exitTemporaryChat(silent: true);
        } else {
          ctrl.startNewChat();
        }
        await tick();
        await finishQueueHydration(tester, ctrl);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
        if (temporary) {
          final prefs = await SharedPreferences.getInstance();
          final dump = prefs.getKeys().map(prefs.get).join();
          expect(dump, isNot(contains(raw.trim())));
          expect(dump, isNot(contains(req)));
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  for (final temporary in [false, true]) {
    test('queue receipt: explicit steer twice is two distinct requests (temporary: $temporary)', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原始对话'
        ..retainOnReload = true
        ..returnQueue = true;
      final ctrl = temporary ? await connectTemporary(host) : await connectOrdinary(host);
      if (temporary) expect(await ctrl.sendPrompt('开始'), isTrue);
      final before = host.attemptIds.length;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      for (var i = 0; i < 2; i++) {
        expect(await ctrl.sendPrompt('同一条插话', mode: 'steer'), isTrue);
      }
      final ids = host.attemptIds.skip(before);
      expect(ids.toSet(), hasLength(2));
      expect(host.modes.skip(before), ['steer', 'steer']);
      expect(ctrl.state.queuedMessages.map((row) => row.rpcId), ids);
      expect(ctrl.state.queuedMessages.every((row) => row.serverAcked), isTrue);
      expect(host.queueChanges, isEmpty);
      if (temporary) ctrl.exitTemporaryChat(silent: true);
    });

    test('queue receipt: malformed steer and other-session evidence cannot consume a draft (temporary: $temporary)', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原始对话'
        ..retainOnReload = true
        ..exposeQueue = true;
      final ctrl = temporary ? await connectTemporary(host) : await connectOrdinary(host);
      if (temporary) expect(await ctrl.sendPrompt('开始'), isTrue);
      final before = host.attemptIds.length;
      host.unknownAck = true;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      QueueReceipt? witness;
      expect(await ctrl.sendPrompt('只在本次会话', mode: 'steer',
          onUnconfirmedQueue: (receipt) => witness = receipt), isFalse);
      final request = host.attemptIds.last;
      final row = {'id': 'different-server-id', 'rpcId': request, 'text': '只在本次会话', 'mode': 'steer'};
      final sid = ctrl.state.activeSessionId!;
      host.activeWs!.add(jsonEncode({
        'op': 'event', 'seq': 61, 'channel': 'session:other', 'type': 'queue.updated',
        'data': {'sessionId': 'other', 'queue': [
          {...row, 'id': 'another-queue-item', 'text': '其他作用域'},
        ]},
      }));
      await waitUntil(
        () => ctrl
            .queuedSessionsForActiveHost()
            .expand((session) => session.items)
            .any((item) => item.id == 'another-queue-item'),
      );
      expect(witness!.accepted, isFalse);
      expect(ctrl.queuedSessionsForActiveHost().expand((session) => session.items)
          .where((item) => item.id == 'another-queue-item').single.rawSerializedText, isNull);
      if (temporary) {
        ctrl.exitTemporaryChat(silent: true);
        ctrl.setComposerDraftForActiveHost('普通草稿');
        host.activeWs!.add(jsonEncode({
          'op': 'event', 'seq': 62, 'channel': 'session:$sid', 'type': 'queue.updated',
          'data': {'sessionId': sid, 'queue': [row]},
        }));
        await settleLoopbackIo();
        expect(ctrl.getComposerDraftForActiveHost(), '普通草稿');
        expect(ctrl.queuedSessionsForActiveHost().expand((session) => session.items)
            .any((item) => item.id == 'different-server-id'), isFalse);
        expect(host.receiptProbes, isEmpty);
      } else {
        final second = _MockEphemeralHost()
          ..exposeQueue = true
          ..ordinaryHistory = '另一台电脑'
          ..acceptedRequestIds.add(request)
          ..queue.add(row);
        await second.start();
        addTearDown(second.stop);
        final target = ctrl.addRemoteHost('http://127.0.0.1:${second.port}/?token=test-tok',
            name: 'Second', autoProbe: false, silent: true)!;
        await ctrl.switchHost(target.id, awaitConnect: true);
        ctrl.selectSession(sid);
        await waitUntil(() => ctrl.state.activeSessionId == sid && !ctrl.state.loadingSession);
        ctrl.setComposerDraftForActiveHost('同一条插话');
        await ctrl.retryLoadActiveSession();
        expect(ctrl.state.queuedMessages.single.rpcId, request);
        expect(ctrl.state.queuedMessages.single.rawSerializedText, isNull);
        expect(second.receiptProbes, isEmpty);
        expect(second.sentMessageSessionIds, isEmpty);
        expect(ctrl.getComposerDraftForActiveHost(), '同一条插话');
      }
      expect(witness!.accepted, isFalse);
      expect(host.modes.skip(before), ['steer']);
      expect(host.attemptIds.length, before + 1);
      expect(host.queueChanges, isEmpty);
      expect(ctrl.state.pendingOutbox, isEmpty);
    });
  }

  test('queue receipt: a recycled private ID uses only the new public inbox, never a late frame', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '普通对话'
      ..retainOnReload = true
      ..exposeQueue = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('私聊原始请求'), isTrue);
    final sid = ctrl.state.activeSessionId!;
    final original = host.attemptIds.single;
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => host.deletedEphemeralIds.contains(sid));
    void delayed(int seq) => host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': seq, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {'sessionId': sid, 'queue': [
        {'id': 'expired-private-item', 'rpcId': original, 'text': '过期队列内容', 'mode': 'queue'},
      ]},
    }));
    final pages = host.temporaryPageRequests;
    delayed(80);
    await settleLoopbackIo();
    expect(host.temporaryPageRequests, pages);
    expect(ctrl.queuedSessionsForActiveHost(), isEmpty);
    host.ordinarySessionId = sid;
    host.queue.add({'id': 'public-first', 'rpcId': 'new-post', 'text': '新的普通对话', 'mode': 'queue'});
    await ctrl.refreshSessionsList();
    expect(ctrl.state.sessions.single.id, sid);
    delayed(81);
    await waitUntil(() => ctrl.queuedSessionsForActiveHost().isNotEmpty);
    expect(ctrl.queuedSessionsForActiveHost().single.items.single.id, 'public-first');
    ctrl.selectSession(sid);
    await waitUntil(() => ctrl.state.activeSessionId == sid && !ctrl.state.loadingSession);
    ctrl.setComposerDraftForActiveHost('保留这份草稿');
    host.queue
      ..clear()
      ..add({'id': 'public-next', 'rpcId': 'second-post', 'text': '另一个普通任务', 'mode': 'steer'});
    delayed(82);
    await waitUntil(() => ctrl.state.queuedMessages.any((q) => q.id == 'public-next'));
    expect(ctrl.state.queuedMessages.single.id, 'public-next');
    expect(ctrl.getComposerDraftForActiveHost(), '保留这份草稿');
    expect(ctrl.queuedSessionsForActiveHost().expand((s) => s.items)
        .where((q) => q.id == 'expired-private-item'), isEmpty);
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(host.attemptIds, [original]);
    expect(host.queueChanges, isEmpty);
    expect(host.receiptProbes, isEmpty);
  });

  Future<void> pumpInbox(WidgetTester tester) =>
      pumpAsyncFrames(tester, count: 7, step: const Duration(milliseconds: 91));

  testWidgets('background inbox switches to its actual queued conversation', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost()..ordinaryHistory = '普通任务';
    final container = ProviderContainer();
    final ctrl = (await tester.runAsync(() => connectOrdinary(host, provided: container)))!;
    final sid = ctrl.state.activeSessionId!;
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('先别覆盖');
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container, child: const GrassBagApp(skipLaunchGate: true),
    ));
    await pumpInbox(tester);
    host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': 89, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {'sessionId': sid, 'queue': [
        {'id': 'one', 'rpcId': 'r1', 'text': '后台任务一', 'mode': 'queue'},
      ]},
    }));
    await pumpInbox(tester);
    final queued = ctrl.queuedSessionsForActiveHost().single;
    final shell = tester.element(find.byType(GrassBagShell));
    unawaited(showPendingInboxSheet(shell, shell as WidgetRef, backgroundOnly: true));
    await pumpInbox(tester);
    expect(find.text('后台任务一', findRichText: true), findsOneWidget);
    expect(queued.sessionId, sid);
    expect(queued.sessionTitle, '常规历史项目对话');
    final oldButton = tester.widget<GrassBagPrimaryGlassButton>(
      find.byWidgetPredicate((w) => w is GrassBagPrimaryGlassButton && w.label == '切换到该对话处理'),
    );
    expect(find.textContaining('常规历史项目对话 · ', findRichText: true), findsOneWidget);
    host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': 90, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {'sessionId': sid, 'queue': [
        {'id': 'two', 'rpcId': 'r2', 'text': '后台任务二', 'mode': 'steer'},
      ]},
    }));
    await pumpInbox(tester);
    expect(find.text('后台任务一', findRichText: true), findsNothing);
    expect(find.text('后台任务二', findRichText: true), findsOneWidget);
    oldButton.onTap!(); // A delayed click must not open a replaced row.
    await pumpInbox(tester);
    expect(ctrl.state.activeSessionId, isNull);
    final button = find.text('切换到该对话处理', findRichText: true);
    expect(button, findsOneWidget);
    await tester.tap(button);
    await pumpInbox(tester);
    final opened = ctrl.state.activeSessionId;
    final retained = ctrl.getComposerDraftForScope(ctrl.state.activeHostId, null);
    await finishQueueHydration(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 15));
    expect(opened, sid);
    expect(ctrl.queuedSessionsForActiveHost().where((entry) => !entry.isActive), isEmpty);
    expect(retained, '先别覆盖');
    expect(host.attemptIds, isEmpty);
    expect(host.queueChanges, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('background inbox also guards active remove and recall on recycled IDs', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost()..ordinaryHistory = '队列会话';
    final container = ProviderContainer();
    final ctrl = (await tester.runAsync(() => connectOrdinary(host, provided: container)))!;
    final sid = ctrl.state.activeSessionId!;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container, child: const GrassBagApp(skipLaunchGate: true),
    ));
    void emit(int seq, String text) => host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': seq, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {'sessionId': sid, 'queue': [
        {'id': 'same-item', 'rpcId': 'r-$seq', 'text': text, 'mode': 'queue'},
      ]},
    }));
    await pumpInbox(tester);
    emit(25, '先前的消息');
    await pumpInbox(tester);
    final shell = tester.element(find.byType(GrassBagShell));
    unawaited(showPendingInboxSheet(shell, shell as WidgetRef));
    await pumpInbox(tester);
    final oldRecall = tester.widget<GrassBagPrimaryGlassButton>(
      find.byWidgetPredicate((w) => w is GrassBagPrimaryGlassButton && w.label == '撤回至输入框'),
    );
    final oldRemove = tester.widget<GrassBagSecondaryGlassButton>(
      find.byWidgetPredicate((w) => w is GrassBagSecondaryGlassButton && w.label == '移出'),
    );
    emit(26, '现在的消息');
    await pumpInbox(tester);
    expect(find.text('先前的消息', findRichText: true), findsNothing);
    expect(find.text('现在的消息', findRichText: true), findsWidgets);
    oldRemove.onTap!();
    oldRecall.onTap!();
    await pumpInbox(tester);
    expect(host.queueChanges, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    await tester.tap(find.text('撤回至输入框', findRichText: true));
    await pumpInbox(tester);
    expect(host.queueChanges, [('remove', 'same-item', false)]);
    expect(ctrl.getComposerDraftForActiveHost(), '现在的消息');
    expect(ctrl.state.queuedMessages, isEmpty);
    expect(host.attemptIds, isEmpty);
    await finishQueueHydration(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 15));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('background inbox keeps opaque IDs and drops stale callbacks on replacement or host switch', () async {
    final first = _MockEphemeralHost()..ordinaryHistory = '当前会话';
    final ctrl = await connectOrdinary(first);
    const sid = 'project::task::alpha';
    var seq = 22;
    void emit(_MockEphemeralHost host, String rpc) => host.activeWs!.add(jsonEncode({
      'op': 'event', 'seq': ++seq, 'channel': 'session:$sid', 'type': 'queue.updated',
      'data': {'sessionId': sid, 'queue': [
        {'id': 'same-item', 'rpcId': rpc, 'text': '同一标题', 'mode': 'queue'},
      ]},
    }));
    emit(first, 'request-a');
    await waitUntil(() => ctrl.queuedSessionsForActiveHost().isNotEmpty);
    final scope = ctrl.state.queueScope;
    final entry = ctrl.queuedSessionsForActiveHost().single;
    final original = entry.items.single;
    final revision = ctrl.state.backgroundQueueRevision;
    expect(entry.sessionId, sid);
    expect(ctrl.isCurrentQueuedInboxRow(scope, sid, original), isTrue);
    emit(first, 'request-a'); // no-op retransmit, not a new revision
    emit(first, 'request-b');
    await waitUntil(() => ctrl.state.backgroundQueueRevision != revision);
    expect(ctrl.state.backgroundQueueRevision, revision + 1);
    expect(ctrl.isCurrentQueuedInboxRow(scope, sid, original), isFalse);
    final newer = ctrl.queuedSessionsForActiveHost().single.items.single;
    expect(newer.rpcId, 'request-b');
    expect(ctrl.isCurrentQueuedInboxRow(scope, sid, newer), isTrue);

    final second = _MockEphemeralHost()..ordinaryHistory = '另一台主机';
    await second.start();
    addTearDown(second.stop);
    final target = ctrl.addRemoteHost('http://127.0.0.1:${second.port}/?token=test-tok',
        name: 'Second', autoProbe: false, silent: true)!;
    await ctrl.switchHost(target.id, awaitConnect: true);
    await waitUntil(() => second.activeWs != null);
    expect(ctrl.queuedSessionsForActiveHost(), isEmpty);
    emit(second, 'request-b');
    await waitUntil(() => ctrl.queuedSessionsForActiveHost().isNotEmpty);
    final current = ctrl.queuedSessionsForActiveHost().single.items.single;
    expect(ctrl.isCurrentQueuedInboxRow(scope, sid, newer), isFalse);
    expect(ctrl.isCurrentQueuedInboxRow(ctrl.state.queueScope, sid, newer), isFalse);
    expect(ctrl.isCurrentQueuedInboxRow(ctrl.state.queueScope, sid, current), isTrue);
    expect([...first.attemptIds, ...second.attemptIds], isEmpty);
    expect([...first.queueChanges, ...second.queueChanges], isEmpty);
  });

  void sendInbox(_MockEphemeralHost host, String sid, int seq) => host.activeWs!.add(jsonEncode({
    'op': 'event', 'seq': seq, 'channel': 'session:$sid', 'type': 'queue.updated',
    'data': {'sessionId': sid, 'queue': [
      {'id': 'row-$seq', 'rpcId': 'r-$seq', 'text': '合成队列', 'mode': 'queue'},
    ]},
  }));

  List<String> inboxIds(GrassBagController ctrl) =>
      ctrl.queuedSessionsForActiveHost().expand((entry) => entry.items.map((item) => item.id)).toList();

  test('inbox retirement: delete and archive fallback clean only confirmed sessions', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '待删除对话'
      ..exposeQueue = true;
    final ctrl = await connectOrdinary(host);
    final sid = ctrl.state.activeSessionId!;
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('当前草稿');
    final sibling = 'project::$sid';
    final ids = [sid, 'child', 'archive', 'failed', 'missing', 'declined', sibling];
    for (var i = 0; i < ids.length; i++) {
      sendInbox(host, ids[i], 100 + i);
    }
    await waitUntil(() => inboxIds(ctrl).length == ids.length);
    final oldScope = ctrl.state.queueScope;
    final oldItem = ctrl.queuedSessionsForActiveHost().firstWhere((s) => s.sessionId == sid).items.single;
    host.deleteResults.addAll({
      sid: {'deleted': true, 'purged': {'sessionIds': [sid, 'child', 'failed']}},
      'archive': {'ok': true, 'archived': true}, // direct DSH fallback
      'failed': {'error': {'code': 'synthetic', 'message': 'rejected'}},
      'missing': {'ok': true},
      'declined': {'deleted': false},
    });
    await ctrl.deleteSessionsBatch({sid, 'archive', 'failed', 'missing', 'declined'}, silent: true);
    expect(host.deletedNormalIds, unorderedEquals([sid, 'archive', 'failed', 'missing', 'declined']));
    expect(ctrl.state.sessions.any((s) => s.id == sid), isFalse);
    expect(ctrl.isCurrentQueuedInboxRow(oldScope, sid, oldItem), isFalse);
    expect(inboxIds(ctrl), unorderedEquals(['row-103', 'row-104', 'row-105', 'row-106']));
    sendInbox(host, sid, 107);
    sendInbox(host, 'child', 108);
    sendInbox(host, 'archive', 109);
    sendInbox(host, sibling, 110);
    await waitUntil(() => inboxIds(ctrl).contains('row-110'));
    expect(inboxIds(ctrl), unorderedEquals(['row-103', 'row-104', 'row-105', 'row-110']));

    // A fresh authoritative list can reuse the ID. Only a fresh page, not
    // the old channel's payload, identifies what belongs in its new inbox.
    host.queue.add({'id': 'replacement', 'rpcId': 'r-new', 'text': '新会话', 'mode': 'queue'});
    await ctrl.refreshSessionsList();
    expect(ctrl.state.sessions.single.id, sid);
    sendInbox(host, sid, 111);
    await waitUntil(() => inboxIds(ctrl).contains('replacement'));
    expect(inboxIds(ctrl), isNot(contains('row-111')));
    expect(ctrl.getComposerDraftForActiveHost(), '当前草稿');
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, isEmpty);
  });

  test('inbox retirement: reconnect and ID reuse coalesce signals without losing the newest row', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧会话'
      ..exposeQueue = true;
    final ctrl = await connectOrdinary(host);
    final sid = ctrl.state.activeSessionId!;
    final hostId = ctrl.state.activeHostId;
    ctrl.startNewChat();
    await ctrl.deleteSessionsBatch({sid}, silent: true);
    final previousSocket = host.activeWs;
    await ctrl.switchHost(hostId, awaitConnect: true);
    await ctrl.refreshSessionsList();
    expect(ctrl.state.sessions.single.id, sid);
    await waitUntil(() => host.activeWs != null && host.activeWs != previousSocket);
    void fresh(String id) => host.queue
      ..clear()
      ..add({'id': id, 'rpcId': 'rpc-$id', 'mode': 'queue', 'text': '普通任务'});
    final gate = host.holdInboxRead = Completer<void>();
    final before = host.inboxReads;
    fresh('first-page');
    sendInbox(host, sid, 300);
    await waitUntil(() => host.inboxReads > before);
    fresh('last-page');
    for (var i = 301; i <= 305; i++) {
      sendInbox(host, sid, i);
    }
    sendInbox(host, 'unrelated', 306);
    await waitUntil(() => inboxIds(ctrl).contains('row-306')); // WS barrier
    expect(inboxIds(ctrl), ['row-306']);
    expect(host.inboxReads, before + 1);
    gate.complete();
    await waitUntil(() => inboxIds(ctrl).contains('last-page'));
    expect(host.inboxReads, before + 2);
    expect(inboxIds(ctrl), unorderedEquals(['row-306', 'last-page']));
    expect(host.attemptIds, isEmpty);
    expect(host.queueChanges, isEmpty);
  });

  test('inbox retirement: an address replacement may reuse a host key and a session ID', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '原有会话';
    final ctrl = await connectOrdinary(host);
    final sid = ctrl.state.activeSessionId!;
    final hostId = ctrl.state.activeHostId;
    await ctrl.deleteSessionsBatch({sid}, silent: true);
    expect(ctrl.inboxGeneration(hostId, sid), isPositive);
    final second = _MockEphemeralHost()..ordinaryHistory = '新主机';
    await second.start();
    addTearDown(second.stop);
    await ctrl.updateHostDetails(hostId, address: 'http://127.0.0.1:${second.port}/?token=test-tok');
    await waitUntil(() => second.activeWs != null && ctrl.state.isDshConnected);
    expect(ctrl.state.activeHostId, hostId);
    expect(ctrl.inboxGeneration(hostId, sid), 0);
    sendInbox(second, sid, 404);
    await waitUntil(() => inboxIds(ctrl).contains('row-404'));
    expect(second.inboxReads, 0);
    expect([...host.attemptIds, ...second.attemptIds], isEmpty);
    expect([...host.queueChanges, ...second.queueChanges], isEmpty);
    expect(second.deletedNormalIds, isEmpty);
  });

  test('inbox retirement: leaving private chat preserves an ordinary ID with the same suffix', () async {
    final host = _MockEphemeralHost()..ordinaryHistory = '普通会话';
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('私聊原始请求'), isTrue);
    final sid = ctrl.state.activeSessionId!;
    sendInbox(host, 'project::$sid', 201);
    await waitUntil(() => inboxIds(ctrl).contains('row-201'));
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => host.deletedEphemeralIds.contains(sid));
    sendInbox(host, sid, 202);
    sendInbox(host, 'unrelated', 203);
    await waitUntil(() => inboxIds(ctrl).contains('row-203'));
    expect(inboxIds(ctrl), unorderedEquals(['row-201', 'row-203']));
    expect(host.deletedNormalIds, isEmpty);
    expect(host.queueChanges, isEmpty);
    expect(host.attemptIds, hasLength(1));
  });

  test('inbox retirement: ambiguous receipts survive refusal but not confirmed removal', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..rejectMessage = true;
    final ctrl = await connectOrdinary(host);
    final sid = ctrl.state.activeSessionId!;
    ctrl.state = ctrl.state.copyWith(isStreaming: true);
    QueueReceipt? witness;
    expect(await ctrl.sendPrompt('只提交一次', mode: 'queue', onUnconfirmedQueue: (r) => witness = r), isFalse);
    final id = host.attemptIds.single;
    expect(host.receiptProbes, [id]);
    host.deleteResults[sid] = {'deleted': false};
    await ctrl.deleteSessionsBatch({sid}, silent: true);
    expect(ctrl.state.activeSessionId, sid);
    await ctrl.retryLoadActiveSession();
    expect(host.receiptProbes, [id, id]);
    host.deleteResults.clear();
    await ctrl.deleteSessionsBatch({sid}, silent: true);
    expect(ctrl.state.activeSessionId, isNull);
    host.acceptedRequestIds.add(id);
    await ctrl.refreshSessionsList();
    ctrl.selectSession(sid);
    await waitUntil(() => ctrl.state.activeSessionId == sid && !ctrl.state.loadingSession);
    await ctrl.retryLoadActiveSession();
    expect(host.receiptProbes, [id, id]);
    expect(witness!.accepted, isFalse);
    expect(host.attemptIds, [id]);
    expect(host.queueChanges, isEmpty);
  });

  for (final reply in ['accepted', 'refused', 'transport']) {
    testWidgets('inbox retirement: late queue reply cannot change a deleted conversation ($reply)',
        (tester) async {
      final approved = reply == 'accepted';
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '普通会话'
        ..holdMessageResponse = Completer<void>()
        ..acceptMessage = approved
        ..rejectMessage = reply == 'transport';
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() => connectOrdinary(host, provided: container)))!;
      final sid = ctrl.state.activeSessionId!;
      final hostId = ctrl.state.activeHostId;
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true),
      ));
      await pumpInbox(tester);
      const raw = '撤销这条会话';
      await tester.enterText(find.byType(EditableText).first, raw);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await pumpInbox(tester);
      expect(host.modes, ['queue']);
      await tester.runAsync(() => ctrl.deleteSessionsBatch({sid}, silent: true));
      await pumpInbox(tester);
      expect(ctrl.state.activeSessionId, isNull);
      expect(ctrl.getComposerDraftForScope(hostId, sid), isEmpty);
      if (approved) {
        // Model an independently owned same-text draft after authoritative ID reuse.
        await tester.runAsync(() => ctrl.refreshSessionsList());
        ctrl.setComposerDraftForScope(hostId, sid, raw);
      }
      ctrl.setComposerDraftForActiveHost('继续写新草稿');
      host.holdMessageResponse!.complete();
      await pumpInbox(tester);
      expect(ctrl.getComposerDraftForScope(hostId, sid), approved ? raw : isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), '继续写新草稿');
      expect(ctrl.state.queuedMessages, isEmpty);
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(host.attemptIds, hasLength(1));
      expect(host.queueChanges, isEmpty);
      expect(host.receiptProbes, isEmpty);
      await finishQueueHydration(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  Future<GrassBagController> draftShell(WidgetTester tester, _MockEphemeralHost host, {
    bool streaming = false,
    bool fresh = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    final ctrl = (await tester.runAsync(() => connectOrdinary(host, provided: container)))!;
    if (fresh) ctrl.startNewChat();
    if (streaming) ctrl.state = ctrl.state.copyWith(isStreaming: true);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container, child: const GrassBagApp(skipLaunchGate: true),
    ));
    await pumpInbox(tester);
    return ctrl;
  }

  Future<void> closeDraftShell(WidgetTester tester, GrassBagController ctrl) async {
    await finishQueueHydration(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 15));
  }

  for (final scenario in [
    'untouched', 'retyped', 'debounced', 'background', 'refused', 'lost', 'refused-edit',
    'back', 'back-edit', 'back-refused', 'lost-edit', 'blur-refused',
    'idle', 'idle-debounced', 'idle-refused-edit', 'back-ref', 'back-attachment',
  ]) {
    testWidgets('draft owner: receipt after leaving the editor ($scenario)', (tester) async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '合成会话'
        ..acceptMessage = !scenario.contains('refused')
        ..rejectMessage = scenario.contains('lost')
        ..holdMessageResponse = Completer<void>();
      final idle = scenario.startsWith('idle');
      final ctrl = await draftShell(tester, host, streaming: !idle);
      final sid = ctrl.state.activeSessionId!;
      final h = ctrl.state.activeHostId;
      final editor = find.byType(EditableText).first;
      const raw = '重复输入下一条';
      const original = ComposerAttachment(
        id: 'first', name: '同名.txt', mimeType: 'text/plain', sizeBytes: 10, uploadedId: 'file-1',
      );
      const replacement = ComposerAttachment(
        id: 'next', name: '同名.txt', mimeType: 'text/plain', sizeBytes: 10, uploadedId: 'file-2',
      );
      if (scenario == 'back-attachment') ctrl.setPendingAttachments([original]);
      if (scenario == 'back-ref') {
        ctrl.insertComposerReference('a/notes.md', label: 'notes.md', insertIntoText: false);
        await pumpInbox(tester);
      }
      await tester.enterText(editor, raw);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await pumpInbox(tester);
      expect(host.modes, [idle ? 'auto' : 'queue']);
      expect(ctrl.getComposerDraftForScope(h, sid), raw);
      if (scenario == 'blur-refused') {
        tester.widget<EditableText>(editor).focusNode.unfocus();
        await pumpInbox(tester);
      } else if (scenario == 'retyped') {
        await tester.enterText(editor, '编辑为不同内容');
        await pumpInbox(tester);
        await tester.enterText(editor, raw);
        await pumpInbox(tester);
      } else if (scenario.endsWith('debounced')) {
        // Same visible text, but a new edit before the 400 ms debounce expired.
        await tester.enterText(editor, raw);
        await tester.pump(const Duration(milliseconds: 10));
      } else if (scenario.endsWith('-edit') && !scenario.startsWith('back')) {
        await tester.enterText(editor, '新内容');
        await tester.pump(const Duration(milliseconds: 10));
      }
      ctrl.startNewChat();
      await pumpInbox(tester);
      if (scenario == 'background') {
        ctrl.setComposerDraftForScope(h, sid, '先改再恢复');
        ctrl.setComposerDraftForScope(h, sid, raw);
      }
      await tester.enterText(editor, '新会话草稿');
      await pumpInbox(tester);
      final returned = scenario.startsWith('back');
      if (returned) {
        ctrl.selectSession(sid);
        await pumpInbox(tester);
        expect(ctrl.state.activeSessionId, sid);
        if (scenario == 'back-ref') {
          expect(host.referencePaths, ['a/notes.md']);
          ctrl.insertComposerReference('b/notes.md', label: 'notes.md', insertIntoText: false);
          await pumpInbox(tester);
          expect(find.text('notes.md', findRichText: true), findsOneWidget);
        } else if (scenario == 'back-attachment') {
          ctrl.setPendingAttachments([replacement]);
          await pumpInbox(tester);
        } else if (scenario == 'back-edit') {
          await tester.enterText(editor, '编辑中');
          await tester.pump(const Duration(milliseconds: 10));
          await tester.enterText(editor, raw);
          await tester.pump(const Duration(milliseconds: 10));
        }
      }
      host.holdMessageResponse!.complete();
      await pumpInbox(tester);
      final expected = switch (scenario) {
        'untouched' || 'back' || 'idle' => '',
        'refused-edit' || 'lost-edit' || 'idle-refused-edit' => '新内容',
        _ => raw,
      };
      expect(ctrl.getComposerDraftForScope(h, sid), expected);
      expect(ctrl.getComposerDraftForScope(h, null), '新会话草稿');
      expect(tester.widget<EditableText>(editor).controller.text, returned ? expected : '新会话草稿');
      expect(host.messageReplies, 1);
      expect(host.attemptIds, hasLength(1));
      expect(host.queueChanges, isEmpty);
      if (scenario == 'back-attachment') expect(ctrl.state.pendingAttachments, [replacement]);
      if (scenario == 'back-ref') expect(find.text('notes.md', findRichText: true), findsOneWidget);
      expect(ctrl.state.pendingOutbox, scenario == 'idle-refused-edit' ? hasLength(1) : isEmpty);
      await closeDraftShell(tester, ctrl);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final action in ['leave', 'deleted', 'declined', 'address', 'temporary', 'ordinary-to-private']) {
    testWidgets('draft owner: pending edit when leaving its original context ($action)', (tester) async {
      final host = _MockEphemeralHost()..ordinaryHistory = '合成会话';
      final ctrl = await draftShell(tester, host);
      final sid = ctrl.state.activeSessionId!;
      final h = ctrl.state.activeHostId;
      if (action == 'temporary' || action == 'ordinary-to-private') {
        ctrl.startNewChat();
        if (action == 'temporary') ctrl.startTemporaryChat(announce: false);
        await pumpInbox(tester);
      }
      const raw = '仍在输入';
      await tester.enterText(find.byType(EditableText).first, raw);
      await tester.pump(const Duration(milliseconds: 10));
      expect(ctrl.getComposerDraftForScope(h, sid), isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      await finishQueueHydration(tester, ctrl);
      if (action == 'temporary' || action == 'ordinary-to-private') {
        if (action == 'ordinary-to-private') {
          ctrl.startTemporaryChat(announce: false);
          await pumpInbox(tester);
          expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
          expect(tester.widget<EditableText>(find.byType(EditableText).first).controller.text, isEmpty);
        }
        ctrl.exitTemporaryChat(silent: true);
        await pumpInbox(tester);
        expect(ctrl.state.isTemporaryChat, isFalse);
        expect(ctrl.getComposerDraftForScope(h, null), action == 'temporary' ? '' : raw);
      } else if (action == 'address') {
        final next = _MockEphemeralHost()..ordinaryHistory = '另一台主机';
        addTearDown(next.stop);
        await tester.runAsync(() async {
          await next.start();
          await ctrl.updateHostDetails(h, address: 'http://127.0.0.1:${next.port}/?token=test-tok');
          await waitUntil(() => next.activeWs != null && ctrl.state.isDshConnected);
        });
        await finishQueueHydration(tester, ctrl);
        expect(ctrl.state.isDshConnected, isTrue);
        expect(next.activeWs, isNotNull);
        expect(next.attemptIds, isEmpty);
      } else {
        if (action == 'declined') host.deleteResults[sid] = {'deleted': false};
        if (action != 'leave') {
          await tester.runAsync(() => ctrl.deleteSessionsBatch({sid}, silent: true));
        }
        if (action != 'deleted') ctrl.startNewChat();
      }
      await pumpInbox(tester);
      final retain = action == 'leave' || action == 'declined';
      expect(ctrl.getComposerDraftForScope(h, sid), retain ? raw : '');
      expect(host.attemptIds, isEmpty);
      expect(host.queueChanges, isEmpty);
      await closeDraftShell(tester, ctrl);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final action in ['promote', 'private', 'return']) {
    testWidgets('draft owner: first turn to real session ($action)', (tester) async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原会话'
        ..holdFirstCreate = Completer<void>()
        ..holdMessageResponse = Completer<void>();
      final ctrl = await draftShell(tester, host, fresh: true);
      final h = ctrl.state.activeHostId;
      final editor = find.byType(EditableText).first;
      const raw = '我想写一个小程序';
      await tester.enterText(editor, raw);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await pumpInbox(tester);
      expect(host.createPayloads, hasLength(1));
      final staged = ctrl.state.activeSessionId!;
      expect(staged, startsWith('pending-session-'));
      if (action == 'promote') {
        await tester.enterText(editor, '第一轮创建期间的草稿');
        await tester.pump(const Duration(milliseconds: 10));
      }
      host.holdFirstCreate!.complete();
      await pumpInbox(tester);
      expect(host.modes, ['auto']);
      expect(ctrl.state.activeSessionId, 'normal-live-1');
      expect(ctrl.getComposerDraftForScope(h, staged), isEmpty);
      if (action == 'private') {
        ctrl.startTemporaryChat(announce: false);
        await pumpInbox(tester);
        expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
        expect(tester.widget<EditableText>(editor).controller.text, isEmpty);
        await tester.enterText(editor, raw);
      } else if (action == 'return') {
        ctrl.startNewChat();
        await pumpInbox(tester);
        await tester.enterText(editor, '新的空白会话');
        await tester.pump(const Duration(milliseconds: 10));
        await tester.enterText(editor, raw);
      }
      await pumpInbox(tester);
      host.holdMessageResponse!.complete();
      await pumpInbox(tester);
      final expected = action == 'promote' ? '第一轮创建期间的草稿' : raw;
      expect(ctrl.getComposerDraftForActiveHost(), expected);
      expect(tester.widget<EditableText>(editor).controller.text, expected);
      if (action == 'private') {
        ctrl.exitTemporaryChat(silent: true);
        await pumpInbox(tester);
        expect(ctrl.getComposerDraftForScope(h, null), isEmpty);
      }
      if (action == 'promote') {
        // Leave the real session to disarm its normal stream watchdog.
        ctrl.startNewChat();
        await pumpInbox(tester);
        expect(ctrl.getComposerDraftForScope(h, 'normal-live-1'), expected);
        expect(ctrl.getComposerDraftForScope(h, null), isEmpty);
      }
      expect(host.messageReplies, 1);
      expect(host.attemptIds, hasLength(1));
      expect(host.queueChanges, isEmpty);
      expect(ctrl.state.pendingOutbox, isEmpty);
      await closeDraftShell(tester, ctrl);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  GbMiniAppPackage chatHandoffProject(bool tsx, String scenario) {
    const pkg = GbMiniAppPackage(
      id: 'chat-handoff',
      name: '随手记',
      permissions: ['ai'],
      initialPage: 'home',
      initialState: {'draft': ''},
      pages: {
        'home': GbMiniAppPageSpec(id: 'home', title: '随手记', body: {
          'type': 'column',
          'children': [
            {'type': 'text_field', 'bind': 'draft', 'label': '笔记'},
            {'type': 'button', 'label': '发送笔记', 'action': {
              'type': 'batch',
              'steps': [
                {
                  'type': 'batch', 'steps': [
                    {'type': 'dsh_prompt', 'value': '{{state.draft}}'},
                  ],
                },
                {'type': 'set_state', 'target': 'draft', 'value': '成功后才可清除输入'},
              ],
            }},
          ],
        }),
      },
    );
    if (!tsx) return pkg;
    return pkg.copyWith(runtimeKind: GbMiniAppRuntimeKind.scripting, pages: const {}, files: {
      'index.tsx': '''
import { VStack, Text, TextField, Button, useState, GrassBag, Assistant } from "scripting"
export default function App() {
  const [draft, setDraft] = useState("")
  const [result, setResult] = useState("待提交")
  return <VStack spacing={12}>
    <TextField title="笔记" value={draft} onChanged={text => setDraft(text)} />
    <Button title="发送笔记" action={async () => {
      const accepted = await ${scenario == 'unknown' ? 'Assistant.startConversation({ message: draft })' : 'GrassBag.ai.sendToChat(draft)'}
      setResult(accepted ? "脚本已确认" : "脚本未确认")
    }} />
    <Text>{result}</Text>
  </VStack>
}
''',
    });
  }

  for (final tsx in [false, true]) {
    for (final scenario in [
      'declined', 'reconnecting', 'accepted', 'unknown', 'unavailable', 'permission', 'private',
      'queue', 'queue-refused', 'stale', 'other-route', 'new', 'slash', 'unix-path',
      'grant-once', 'stale-permission', 'close', 'closed-failure', 'cancel-new',
    ]) {
      testWidgets('miniapp handoff: real chat destination $scenario (tsx: $tsx)', (tester) async {
        final queued = scenario.startsWith('queue');
        final localFailure = const {
          'reconnecting', 'permission', 'slash', 'stale-permission', 'cancel-new',
        }.contains(scenario);
        final success = const {'accepted', 'queue', 'new', 'private', 'unix-path', 'grant-once'}.contains(scenario);
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '历史会话'
          ..acceptMessage = scenario != 'declined' && scenario != 'queue-refused'
          ..rejectMessage = scenario == 'unavailable' || scenario == 'closed-failure'
          ..unknownAck = scenario == 'unknown'
          ..returnQueue = scenario == 'queue'
          ..holdMessageResponse = Completer<void>();
        if (queued) host.holdQueueSend = host.holdMessageResponse;
        if (scenario == 'cancel-new') host.holdFirstCreate = Completer<void>();
        final registry = GbMiniAppRegistry.instance..resetForTest();
        final grants = GbMiniAppPermissionManager.instance..resetForTest();
        addTearDown(registry.resetForTest);
        addTearDown(grants.resetForTest);
        final ctrl = await draftShell(tester, host, streaming: queued, fresh: scenario.endsWith('new'));
        await finishQueueHydration(tester, ctrl);
        const attachment = ComposerAttachment(
          id: 'unrelated', name: '草稿附件.txt', mimeType: 'text/plain', sizeBytes: 10, uploadedId: 'file-a',
        );
        const separate = '留给普通对话的草稿';
        if (scenario == 'private') {
          ctrl.startTemporaryChat();
        } else if (!scenario.endsWith('new')) {
          ctrl.setPendingAttachments([attachment]);
          await tester.enterText(find.byType(EditableText).first, separate);
          await pumpInbox(tester);
        }
        final pkg = chatHandoffProject(tsx, scenario);
        final asking = scenario == 'grant-once' || scenario == 'stale-permission';
        await tester.runAsync(() async {
          await registry.upsertCustomApp(pkg);
          if (!asking) {
            await grants.setGrant(
              pkg.id,
              GbMiniAppPermission.ai,
              scenario == 'permission' ? GbPermissionGrant.denied : GbPermissionGrant.granted,
            );
          }
        });
        final clipboard = <String>[];
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') clipboard.add((call.arguments as Map)['text'] as String);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
        if (scenario == 'reconnecting') ctrl.state = ctrl.state.copyWith(connectionPhase: ConnectionPhase.reconnecting);
        ctrl.requestLaunchMiniApp(registry.findById(pkg.id)!);
        await pumpInbox(tester);
        final runner = find.byType(GbMiniAppHostRunner);
        final note = find.descendant(of: runner, matching: find.byType(EditableText));
        expect(runner, findsOneWidget);
        expect(note, findsOneWidget);
        final text = switch(scenario) {
          'slash' => '／new',
          'unix-path' => '/README.md 请检查',
          _ => '合成笔记-$scenario',
        };
        await tester.enterText(note, text);
        await pumpInbox(tester);
        final submit = find.text('发送笔记', findRichText: true);
        expect(submit, findsOneWidget);
        await tester.tap(submit);
        await pumpInbox(tester);
        if (asking) {
          expect(host.attemptIds, isEmpty);
          final grant = find.text('仅本次允许');
          expect(grant, findsOneWidget);
          if (scenario == 'stale-permission') ctrl.startNewChat();
          await tester.tap(grant);
          await pumpInbox(tester);
        }
        if (scenario == 'cancel-new') {
          expect(host.createPayloads, hasLength(1));
          ctrl.cancelStreaming(announce: false);
          host.holdFirstCreate!.complete();
          await pumpInbox(tester);
        }
        final waiting = runner.evaluate().isNotEmpty;
        if (waiting && !localFailure) {
          await tester.tap(submit);
          await pumpInbox(tester);
        }
        if (scenario == 'stale') {
          ctrl.startNewChat();
          await pumpInbox(tester);
        }
        if (scenario.startsWith('close') && waiting) {
          Navigator.of(tester.element(runner)).pop();
          await pumpInbox(tester);
        }
        if (scenario == 'other-route' && waiting) {
          final nav = Navigator.of(tester.element(runner));
          unawaited(nav.push<void>(MaterialPageRoute(builder: (_) => const Scaffold(body: Text('另一个页面')))));
          await pumpInbox(tester);
        }
        final earlySuccess = ctrl.state.toast?.text.contains('已发送') ?? false;
        final sentBeforeResponse = host.attemptIds.length;
        host.holdMessageResponse!.complete();
        await pumpInbox(tester);
        final covered = find.text('另一个页面').evaluate().isNotEmpty;
        final remains = runner.evaluate().isNotEmpty;
        final notice = ctrl.state.toast;
        final retained = ctrl.state.pendingAttachments;
        final draft = ctrl.getComposerDraftForActiveHost();
        final temporary = ctrl.state.isTemporaryChat;
        final waitingMessages = ctrl.state.queuedMessages.map((q) => q.text).toList();
        final inOutbox = ctrl.state.pendingOutbox.map((o) => o.text).toList();
        final preserved = note.evaluate().isNotEmpty && tester.widget<EditableText>(note).controller.text == text;
        final scriptOk = find.text('脚本已确认', findRichText: true).evaluate().isNotEmpty;
        final scriptNo = find.text('脚本未确认', findRichText: true).evaluate().isNotEmpty;
        if (ctrl.state.isStreaming) ctrl.startNewChat();
        await closeDraftShell(tester, ctrl);
        expect(waiting, isTrue);
        expect(earlySuccess, isFalse);
        expect(clipboard, isEmpty);
        expect(sentBeforeResponse, localFailure ? 0 : 1);
        if (!localFailure) {
          expect(host.lastPrompt, text);
          expect(host.messageAttachments, isEmpty);
          expect(host.uploadedFiles, isEmpty);
          expect(host.referencePaths, isEmpty);
        }
        expect(host.attemptIds.length, sentBeforeResponse);
        expect(host.messageReplies, sentBeforeResponse);
        if (scenario.startsWith('close')) {
          expect(remains, isFalse);
          expect(notice?.tone, isNot(ToastTone.ok));
          expect(notice?.text, isNot(contains('已保留草稿')));
          return;
        }
        if (scenario == 'other-route') {
          expect(covered, isTrue);
          return;
        }
        if (scenario == 'private') {
          expect(temporary, isTrue);
          expect(inOutbox, isEmpty);
          expect(host.createPayloads, hasLength(1));
          expect(host.createPayloads.single['ephemeral'], isTrue);
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(text)));
        } else if (!scenario.startsWith('stale') && !scenario.endsWith('new')) {
          expect(retained.map((a) => a.id), ['unrelated']);
          expect(draft, separate);
        }
        if (scenario == 'queue') expect(waitingMessages, [text]);
        if (scenario == 'queue-refused') expect(waitingMessages, isEmpty);
        expect(remains, !success);
        if (scenario.startsWith('stale')) {
          expect(preserved, isTrue);
          expect(notice?.tone, isNot(ToastTone.ok));
        } else if (remains) {
          if (scenario == 'slash') expect(notice?.text, contains('普通消息'));
          expect(scriptOk, isFalse);
          expect(preserved, isTrue);
          if (tsx) expect(scriptNo, isTrue);
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  testWidgets('miniapp handoff: only an explicit copy writes the clipboard', (tester) async {
    final clipboard = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

    final ctrl = GbMiniAppController(package: chatHandoffProject(false, 'offline'), persistState: false);
    addTearDown(ctrl.dispose);
    await ctrl.executeAction(const GbUiAction(type: 'dsh_prompt', value: '离线的笔记'));

    final pkg = chatHandoffProject(true, 'offline');
    final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
    final engine = ScriptingEngine(files: pkg.files, entryFile: pkg.entryFile, hostBindingsBuilder: bridge.buildBindings);
    addTearDown(bridge.dispose);
    addTearDown(engine.dispose);
    final bindings = bridge.buildBindings(engine);
    final assistant = bindings['Assistant'] as Map;
    for (final name in ['ask', 'send', 'startConversation']) {
      final call = assistant[name] as ScriptingCallable;
      expect(await call.callAsync(['未连接']), isFalse);
    }
    expect(clipboard, isEmpty);
    await ctrl.executeAction(const GbUiAction(type: 'copy', value: '明确复制的笔记'));
    expect(clipboard, ['明确复制的笔记']);
  });

  test('outbox: HTTP success without prompt admission is not a receipt', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '旧记录'
      ..acceptMessage = false;
    final ctrl = await connectOrdinary(host);
    expect(await ctrl.sendPrompt('尚未确认'), isFalse);
    expect(ctrl.state.unsentOutboxForActiveHost.single.id, host.attemptIds.single);
    await ctrl.retryLoadActiveSession();
    expect(ctrl.getComposerDraftForActiveHost(), '尚未确认');
    expect(host.attemptIds, hasLength(1));
    ctrl.startTemporaryChat(announce: false);
    ctrl.setComposerDraftForActiveHost('临时草稿');
    expect(ctrl.state.unsentOutboxForActiveHost, isEmpty);
    expect(ctrl.state.unsentOutboxCountForActiveHost, 0);
    ctrl.restoreOutboxEntryToDraft(ctrl.state.pendingOutbox.single);
    expect(ctrl.state.isTemporaryChat, true);
    expect(ctrl.getComposerDraftForActiveHost(), '临时草稿');
    expect(jsonEncode(await GrassBagStorage.instance.loadPendingOutbox()), isNot(contains('临时草稿')));
    ctrl.exitTemporaryChat(silent: true);
  });

  test('outbox: a late failure cannot move a pending prompt to a newly selected host', () async {
    final source = _MockEphemeralHost()
      ..ordinaryHistory = '原对话'
      ..holdMessageResponse = Completer<void>()
      ..rejectMessage = true;
    final ctrl = await connectOrdinary(source);
    final original = ctrl.state.activeHostId;
    final second = _MockEphemeralHost();
    await second.start();
    addTearDown(second.stop);
    final target = ctrl.addRemoteHost('http://127.0.0.1:${second.port}/?token=test-tok',
        name: 'OtherHost', autoProbe: false, silent: true)!;
    final send = ctrl.sendPrompt('仅属于原主机的待处理消息');
    await waitUntil(() => source.attemptIds.isNotEmpty);
    final request = source.attemptIds.single;
    final switching = ctrl.switchHost(target.id, awaitConnect: true);
    await waitUntil(() => ctrl.state.activeHostId == target.id);
    source.holdMessageResponse!.complete();
    await switching;
    expect(await send, isFalse);
    expect(ctrl.state.activeHostId, target.id);
    expect(ctrl.state.pendingOutbox.map((e) => (e.id, e.hostId)), [(request, original)]);
    expect(ctrl.state.unsentOutboxForActiveHost, isEmpty);
    expect(second.sentMessageSessionIds, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
  });

  for (final destination in ['another', 'new', 'current']) {
    test('outbox restore: absent session never transfers a failed attempt to $destination', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原会话'
        ..rejectMessage = true;
      final ctrl = await connectOrdinary(host);
      expect(await ctrl.sendPrompt('仅属于原会话的内容'), isFalse);
      final entry = ctrl.state.unsentOutboxForActiveHost.single;
      final original = ctrl.state.activeHostId;
      ctrl.setComposerDraftForScope(original, entry.sessionId, '原有编辑内容');
      if (destination != 'current') ctrl.startNewChat();
      host.ordinarySessionId = 'other-session';
      await ctrl.refreshSessionsList();
      expect(ctrl.state.sessions.map((s) => s.id), ['other-session']);
      if (destination == 'another') {
        ctrl.selectSession('other-session');
        await waitUntil(() => !ctrl.state.loadingSession);
      }
      ctrl.setComposerDraftForScope(original, 'other-session', '另一个会话的编辑');
      ctrl.setComposerDraftForScope(original, null, '准备中的新对话');
      final current = ctrl.state.activeSessionId;
      ctrl.restoreOutboxEntryToDraft(entry);
      expect(ctrl.state.activeSessionId, current);
      expect(ctrl.getComposerDraftForScope(original, null), '准备中的新对话');
      expect(ctrl.getComposerDraftForScope(original, entry.sessionId), '原有编辑内容');
      expect(ctrl.getComposerDraftForScope(original, 'other-session'), '另一个会话的编辑');
      expect(ctrl.state.unsentOutboxForActiveHost, [entry]);
      expect(ctrl.state.toast?.text, contains('原对话'));
      expect((await GrassBagStorage.instance.loadPendingOutbox()).single['id'], entry.id);
      expect(host.attemptIds, hasLength(1));
      expect(host.createPayloads, isEmpty);

      // A later refresh recovers the exact target. This explicit action
      // restores locally without issuing another send, even for equal text.
      host.ordinarySessionId = entry.sessionId;
      await ctrl.refreshSessionsList();
      ctrl.restoreOutboxEntryToDraft(entry);
      expect(ctrl.state.activeSessionId, entry.sessionId);
      expect(ctrl.getComposerDraftForActiveHost(), '原有编辑内容\n仅属于原会话的内容');
      expect(ctrl.getComposerDraftForScope(original, null), '准备中的新对话');
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(host.attemptIds, hasLength(1));
      expect(host.createPayloads, isEmpty);
    });
  }

  test('outbox restore: a stale tap from a different host cannot switch back or alter drafts', () async {
    final source = _MockEphemeralHost()
      ..ordinaryHistory = '原会话'
      ..rejectMessage = true;
    final ctrl = await connectOrdinary(source);
    expect(await ctrl.sendPrompt('原主机的消息'), isFalse);
    final entry = ctrl.state.unsentOutboxForActiveHost.single;
    final second = _MockEphemeralHost();
    await second.start();
    addTearDown(second.stop);
    final target = ctrl.addRemoteHost('http://127.0.0.1:${second.port}/?token=test-tok',
        name: 'OtherHost', autoProbe: false, silent: true)!;
    final switching = ctrl.switchHost(target.id, awaitConnect: true);
    await waitUntil(() => ctrl.state.activeHostId == target.id);
    ctrl.setComposerDraftForScope(target.id, null, '乙主机新草稿');
    ctrl.restoreOutboxEntryToDraft(entry);
    await switching;
    expect(ctrl.state.activeHostId, target.id);
    expect(ctrl.getComposerDraftForScope(target.id, null), '乙主机新草稿');
    expect(ctrl.state.pendingOutbox, [entry]);
    expect(source.attemptIds, hasLength(1));
    expect(second.attemptIds, isEmpty);
  });

  testWidgets('outbox restore: refresh in the real inbox holds the message until an explicit second tap',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '原会话'
      ..rejectMessage = true;
    late ProviderContainer c;
    late GrassBagController ctrl;
    await tester.runAsync(() async {
      c = ProviderContainer();
      ctrl = await connectOrdinary(host, provided: c);
      expect(await ctrl.sendPrompt('待确认的问题'), isFalse);
      ctrl.startNewChat();
      ctrl.setComposerDraftForActiveHost('新对话内容');
      host.ordinarySessionId = 'someone-else';
      await ctrl.refreshSessionsList();
    });
    final entry = ctrl.state.unsentOutboxForActiveHost.single;
    var navigated = 0;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: Scaffold(body: Consumer(builder: (context, ref, _) => TextButton(
          onPressed: () => showPendingInboxSheet(context, ref, onNavigateToChat: () => navigated++),
          child: const Text('收件箱'),
        ))),
      ),
    ));
    Future<void> tick([int count = 6]) =>
        pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 100));
    await tester.tap(find.text('收件箱'));
    await tick();
    expect(find.textContaining('暂未找到原对话'), findsOneWidget);
    expect(find.text('恢复到输入框'), findsNothing);
    await tester.tap(find.text('刷新会话'));
    await tick(10);
    expect(ctrl.state.unsentOutboxForActiveHost, [entry]);
    expect(ctrl.getComposerDraftForActiveHost(), '新对话内容');
    expect(find.text('刷新会话'), findsOneWidget);
    host.ordinarySessionId = entry.sessionId;
    await tester.tap(find.text('刷新会话'));
    await tick(12);
    expect(find.text('恢复到输入框'), findsOneWidget);
    expect(ctrl.state.activeSessionId, isNull);
    expect(ctrl.state.unsentOutboxForActiveHost, [entry]);
    expect(navigated, 0);
    await tester.tap(find.text('恢复到输入框'));
    await tick(10);
    expect(navigated, 1);
    expect(ctrl.state.activeSessionId, entry.sessionId);
    expect(ctrl.getComposerDraftForActiveHost(), '待确认的问题');
    expect(ctrl.getComposerDraftForScope(entry.hostId, null), '新对话内容');
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(host.attemptIds, hasLength(1));
    expect(host.createPayloads, isEmpty);
    await finishStage2HydrationIfConnected(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tick();
    // Advance past the loopback HTTP client's idle connection timers.
    await tester.pump(const Duration(seconds: 5));
  });

  test('Temporary Chat recovers the first rejected prompt once, never retries indefinitely', () async {
    final host = _MockEphemeralHost()..expiredSessionIds.add('ephem-live-1');
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('临时首发'), isTrue);
    expect(host.sentMessageSessionIds, ['ephem-live-1', 'ephem-live-2']);
    await waitUntil(() => host.deletedEphemeralIds.contains('ephem-live-1'));
    expect(host.deletedEphemeralIds, contains('ephem-live-1'));
    expect(ctrl.state.activeSessionId, 'ephem-live-2');
    ctrl.exitTemporaryChat(silent: true);
    ctrl.startTemporaryChat(announce: false);
    host.expiredSessionIds.addAll(['ephem-live-3', 'ephem-live-4']);
    expect(await ctrl.sendPrompt('再次失效'), isFalse);
    expect(host.createPayloads.length, 4);
    expect(host.createPayloads.every((p) => p['ephemeral'] == true), isTrue);
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(ctrl.state.isStreaming, isFalse);
    ctrl.exitTemporaryChat(silent: true);
  });

  for (final advertised in [false, true]) {
    test('Temporary Chat fails closed before private uploads or messages (advertised: $advertised)', () async {
      final host = _MockEphemeralHost()
        ..advertiseEphemeral = advertised
        ..acknowledgeIsolation = false;
      final ctrl = await connectTemporary(host);
      ctrl.setComposerDraftForActiveHost('private-draft-marker');
      ctrl.addPendingAttachment(ComposerAttachment(
        id: 'private-test', name: 'private.txt', sizeBytes: 3,
        mimeType: 'text/plain', bytes: Uint8List.fromList([1,2,3]),
      ));
      expect(await ctrl.sendPrompt('private-message-marker'), isFalse);
      expect(host.createPayloads, isEmpty);
      expect(ctrl.state.pendingAttachments, hasLength(1));
      expect(ctrl.getComposerDraftForActiveHost(), 'private-draft-marker');
      ctrl.removePendingAttachment('private-test');
      expect(await ctrl.sendPrompt('private-message-marker'), isFalse);
      expect(host.createPayloads, hasLength(advertised ? 1 : 0));
      expect(host.uploadedFiles, isEmpty);
      expect(host.sentMessageSessionIds, isEmpty);
      expect(host.deletedNormalIds, isEmpty);
      expect(host.deletedEphemeralIds, isEmpty);
      expect(ctrl.state.activeSessionId, isNull);
      expect(ctrl.state.turns, isEmpty);
      expect(ctrl.state.isStreaming, isFalse);
      expect(ctrl.state.pendingAttachments, isEmpty);
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.getComposerDraftForActiveHost(), 'private-draft-marker');
      ctrl.exitTemporaryChat(silent: true);
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        expect(prefs.get(key).toString(), isNot(contains('private-')));
      }
    });
  }

  test('Temporary Chat close and immediate re-open do not share a send lock or stale session', () async {
    final gate = Completer<void>();
    final host = _MockEphemeralHost()..holdFirstCreate = gate;
    final ctrl = await connectTemporary(host);
    final old = ctrl.sendPrompt('abandoned-turn');
    await waitUntil(() => host.createPayloads.isNotEmpty);
    ctrl.exitTemporaryChat(silent: true);
    ctrl.startTemporaryChat(announce: false);
    final fresh = await ctrl.sendPrompt('fresh-turn');
    gate.complete();
    expect(await old, isFalse);
    expect(fresh, isTrue);
    await waitUntil(() => host.deletedEphemeralIds.contains('ephem-live-1'));
    expect(host.deletedEphemeralIds, ['ephem-live-1']);
    expect(host.sentMessageSessionIds, ['ephem-live-2']);
    expect(ctrl.state.activeSessionId, 'ephem-live-2');
    expect(ctrl.state.turns.single.userMessage?.text, 'fresh-turn');
    ctrl.exitTemporaryChat(silent: true);
  });

  test('GrassBag temporary drafts stay out of app history, with cleanup requested on exit and session switch', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await drainEventLoop();

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // Type a normal draft in standard New Chat before entering Temporary Chat.
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('常规项目持久化草稿');
    expect(ctrl.getComposerDraftForActiveHost(), '常规项目持久化草稿');

    // 1. Enter Temporary Chat via `/temp` slash command!
    final slashOk = await ctrl.sendPrompt('/temp');
    expect(slashOk, isTrue);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);

    // Temporary drafts must not reach the App's SharedPreferences.
    ctrl.setComposerDraftForActiveHost('绝密临时草稿-不应落盘');
    expect(ctrl.getComposerDraftForActiveHost(), '绝密临时草稿-不应落盘');

    // A selected private document must not be transmitted with a temporary message.
    ctrl.addPendingAttachment(
      ComposerAttachment(
        id: 'att-secret-1',
        name: 'secret-notes.txt',
        mimeType: 'text/plain',
        sizeBytes: 18,
        bytes: Uint8List.fromList(utf8.encode('top-secret-payload')),
      ),
    );
    expect(await ctrl.sendPrompt('请分析这份绝密临时材料'), isFalse);
    expect(mockHost.createPayloads, isEmpty);
    expect(mockHost.uploadedFiles, isEmpty);
    expect(mockHost.sentMessageSessionIds, isEmpty);
    expect(ctrl.state.pendingAttachments.single.id, 'att-secret-1');
    ctrl.removePendingAttachment('att-secret-1');
    expect(await ctrl.sendPrompt('这是绝密临时文字'), isTrue);

    final activeTempState = container.read(appProvider);
    expect(activeTempState.isTemporaryChat, isTrue);
    expect(activeTempState.activeSessionId, 'ephem-live-1');
    expect(activeTempState.temporaryChatCwd, '/tmp/grassbag-ephemeral/ephem-box-1');
    // Server received `ephemeral: true` and NO persistent workspaceId/cwd!
    expect(mockHost.createPayloads.single['ephemeral'], isTrue);
    expect(mockHost.createPayloads.single.containsKey('workspaceId'), isFalse);
    expect(mockHost.createPayloads.single.containsKey('cwd'), isFalse);
    expect(mockHost.uploadedFiles, isEmpty);
    expect(mockHost.messageAttachments, isEmpty);

    // Temporary session MUST NEVER appear in sidebar `state.sessions`!
    expect(activeTempState.sessions.any((s) => s.id == 'ephem-live-1'), isFalse);
    expect(activeTempState.sessions.map((s) => s.id), ['sess-saved-1']);

    // History-persisting actions (fork / rename / pin) must be blocked in Temporary Chat.
    expect(await ctrl.forkActiveSession(), isFalse);

    // Flush App storage timers and check preferences, offline history and outbox.
    ctrl.handleAppPaused();
    await drainEventLoop(turns: 6);
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      final rawVal = prefs.get(key)?.toString() ?? '';
      expect(rawVal.contains('ephem-live-1'), isFalse, reason: 'SharedPreferences key $key leaked ephemeral sessionId');
      expect(rawVal.contains('绝密临时'), isFalse, reason: 'SharedPreferences key $key leaked ephemeral text');
    }
    final offlineHist = await GrassBagStorage.instance.loadOfflineHistory();
    expect(jsonEncode(offlineHist).contains('ephem-live-1'), isFalse);
    final outbox = await GrassBagStorage.instance.loadPendingOutbox();
    expect(jsonEncode(outbox).contains('绝密临时'), isFalse);

    // 2. Closing Temporary Chat via `exitTemporaryChat()` immediately fires DELETE ?ephemeral=true,
    //    clears turns & temporary draft, and restores the user's normal `__new__` draft!
    ctrl.exitTemporaryChat();
    await waitUntil(() => mockHost.deletedEphemeralIds.contains('ephem-live-1'));

    final afterExit = container.read(appProvider);
    expect(afterExit.isTemporaryChat, isFalse);
    expect(afterExit.activeSessionId, isNull);
    expect(afterExit.temporaryChatCwd, isNull);
    expect(afterExit.turns, isEmpty);
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1']);
    expect(ctrl.getComposerDraftForActiveHost(), '常规项目持久化草稿');

    // 3. Start a second Temporary Chat and switch directly to a historical session (`selectSession`)
    //    -> must also request cleanup for the scoped ephemeral session.
    ctrl.startTemporaryChat();
    expect(await ctrl.sendPrompt('第二轮临时秘密提问'), isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-2');

    ctrl.selectSession('sess-saved-1');
    await waitUntil(() => mockHost.deletedEphemeralIds.length >= 2);
    expect(container.read(appProvider).isTemporaryChat, isFalse);
    expect(container.read(appProvider).activeSessionId, 'sess-saved-1');
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1', 'ephem-live-2']);
  });

  for (final warm in [false, true]) {
    testWidgets('ordinary first message survives late empty pages and snapshots (warm: $warm)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 26);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 26);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '原会话的内容'
        ..holdFirstCreate = Completer<void>()
        ..holdMessageResponse = Completer<void>();
      late ProviderContainer container;
      late GrassBagController ctrl;
      await tester.runAsync(() async {
        await host.start();
        container = ProviderContainer();
        ctrl = container.read(appProvider.notifier);
        await drainEventLoop();
        final remote = ctrl.addRemoteHost('http://127.0.0.1:${host.port}/?token=test-tok',
            name: 'Loopback', silent: true, autoProbe: false)!;
        await ctrl.switchHost(remote.id, awaitConnect: true);
        await waitUntil(() => ctrl.state.sessions.any((s) => s.id == 'sess-saved-1'));
        if (warm) {
          ctrl.selectSession('sess-saved-1');
          await waitUntil(() => ctrl.state.turns.isNotEmpty && !ctrl.state.loadingSession);
          expect(ctrl.state.turns.single.userMessage?.text, host.ordinaryHistory);
        }
      });
      addTearDown(() async {
        container.dispose();
        await host.stop();
      });
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true),
      ));
      await tester.pump(const Duration(milliseconds: 450));
      ctrl.startNewChat();
      host.ordinaryPageEmpty = true;
      host.ordinaryHistory = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.activeSessionId, isNull);
      await pumpUntilCondition(
        tester,
        () => ctrl.state.isDshConnected && ctrl.state.hasAvailableModels,
        step: const Duration(milliseconds: 16),
      );
      expect(ctrl.state.isDshConnected && ctrl.state.hasAvailableModels, true);
      final field = find.byType(EditableText).first;
      const prompt = '普通新对话的首条消息';
      const reply = '普通会话第一条回复';
      await tester.enterText(field, prompt);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await tester.pump();
      final active = find.byKey(const ValueKey('active-chat-stage'));
      expect(active, findsOneWidget);
      final stage = tester.element(active);
      final stableKey = ctrl.state.turns.single.stableKey;
      final failures = <String, int>{};
      var count = 0;
      void record(String part) {
        count++;
        void fail(String problem) => failures.update('$part: $problem', (n) => n + 1, ifAbsent: () => 1);
        if (find.byKey(const ValueKey('empty-selected-session-stage')).evaluate().isNotEmpty ||
            find.text('该对话尚无消息记录').evaluate().isNotEmpty) {
          fail('history empty');
        }
        if (find.byKey(const ValueKey('loading-chat-stage')).evaluate().isNotEmpty) fail('loading');
        if (active.evaluate().length != 1 || !identical(tester.element(active), stage)) fail('stage');
        if (ctrl.state.turns.length != 1 || ctrl.state.turns.single.stableKey != stableKey ||
            ctrl.state.turns.single.userMessage?.text != prompt ||
            find.textContaining(prompt).evaluate().isEmpty) {
          fail('prompt');
        }
      }

      Future<void> pump(String part, [int n = 5]) async {
        for (var i = 0; i < n; i++) {
          await tester.runAsync(yieldRealAsync);
          await tester.pump(const Duration(milliseconds: 16));
          record(part);
        }
      }
      record('tap');
      await pump('creating');
      expect(ctrl.state.activeSessionId, startsWith('pending-session-'));
      host.holdFirstCreate!.complete();
      for (var i = 0; host.sentMessageSessionIds.isEmpty && i < 60; i++) {
        await pump('promoting', 1);
      }
      expect(host.sentMessageSessionIds, ['normal-live-1']);
      final sid = ctrl.state.activeSessionId!;
      var seq = 1;
      void frame(String type, Map<String, dynamic> data) => host.activeWs!.add(jsonEncode({
        'op': type == 'turn.delta' ? 'delta' : 'event',
        'seq': ++seq, 'channel': 'session:$sid', 'type': type,
        'data': {'sessionId': sid, ...data},
      }));
      // Cold: the subscription snapshot is delayed beyond turn.start.
      // Warm: isolate an empty HTTP history page after a complete reply.
      void stale({bool queued = false}) {
        if (warm) return;
        frame('turn.snapshot', {
          'turns': [],
          'queue': [if (queued) {'id': 'waiting-1', 'text': '请继续', 'mode': 'queue'}],
          'projections': {},
          'rawRevision': 0,
        });
      }
      stale();
      await pump('before start');
      frame('turn.start', {'turnId': 't-1', 'eventSeq': 1});
      await pump('start');
      expect(ctrl.state.turns.single.turnId, 't-1');
      stale(queued: true);
      await pump('after start');
      if (!warm) expect(ctrl.state.queuedMessages.single.id, 'waiting-1');
      frame('session.event', {
        'raw': {'type': 'user/message', 'seq': 2},
        'eventSeq': 2,
        'normalizedTurn': {
          'turnId': 't-1', 'status': 'streaming',
          'userMessage': {'id': 'u-1', 'text': prompt},
        },
      });
      await pump('echo');
      expect(ctrl.state.pendingOutbox.map((e) => e.id), host.attemptIds);
      host.holdMessageResponse!.complete();
      await pump('ack');
      frame('turn.delta', {'turnId': 't-1', 'chunk': {'type': 'text', 'delta': reply}});
      await pump('delta');
      stale();
      await pump('mid stream');
      expect(ctrl.state.queuedMessages, isEmpty);
      expect(ctrl.state.turns.single.assistantText, reply);
      await tester.runAsync(ctrl.retryLoadActiveSession);
      await pump('HTTP before completion');
      frame('turn.completed', {'turnId': 't-1'});
      await pump('complete');
      stale();
      await pump('post completion');
      await tester.runAsync(ctrl.retryLoadActiveSession);
      await pump('HTTP after completion');
      host.lastReply = reply;
      host.ordinaryPageEmpty = false;
      await tester.runAsync(ctrl.retryLoadActiveSession);
      await pump('authoritative page');
      expect(failures, isEmpty, reason: '$count frames, warm=$warm, $failures');
      expect(ctrl.state.turns.single.assistantText, reply);
      expect(ctrl.state.turns.single.isStreaming, false);
      expect(host.attemptIds, hasLength(1));
      expect(ctrl.state.pendingOutbox, isEmpty);
      expect(tester.widget<EditableText>(field).controller.text, isEmpty);
      // A non-empty completed page ends the handoff. A subsequent genuine
      // empty refresh must render the usual history-empty UI, not stale data.
      host.ordinaryPageEmpty = true;
      await tester.runAsync(ctrl.retryLoadActiveSession);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      expect(ctrl.state.turns, isEmpty);
      expect(find.byKey(const ValueKey('empty-selected-session-stage')), findsOneWidget);
      expect(host.attemptIds, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 20));
    });
  }

  testWidgets('Only ordinary selected sessions show the history-empty card', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    final theme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: theme, home: const GrassBagShell()),
    ));
    await tester.pump(const Duration(milliseconds: 450));
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'empty-normal',
      isTemporaryChat: false,
      loadingSession: false,
      turns: const [],
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    final card = find.byKey(const ValueKey('empty-selected-session-stage'));
    expect(card, findsOneWidget);
    ctrl.state = ctrl.state.copyWith(isTemporaryChat: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(card, findsNothing);
    expect(find.byKey(const ValueKey('empty-temp-chat-toggle')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 20));
  });

  for (final temporary in [false, true]) {
    testWidgets('one submission, replayed stream, deliberate repeat (temporary: $temporary)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final host = _MockEphemeralHost()..holdMessageResponse = Completer<void>();
      late ProviderContainer container;
      late GrassBagController ctrl;
      await tester.runAsync(() async {
        await host.start();
        container = ProviderContainer();
        ctrl = container.read(appProvider.notifier);
        await drainEventLoop();
        final addedHost = ctrl.addRemoteHost(
          'http://127.0.0.1:${host.port}/?token=test-tok',
          name: 'MacStudio',
          autoProbe: false,
          silent: true,
        )!;
        await ctrl.switchHost(addedHost.id, awaitConnect: true);
        await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));
      });
      addTearDown(() async {
        container.dispose();
        await host.stop();
      });
      ctrl.startNewChat();

      ctrl.state = ctrl.state.copyWith(enterToSendOverride: true);
      final theme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: theme, home: const GrassBagShell(),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 450));
      await pumpUntilCondition(
        tester,
        () => ctrl.state.isDshConnected && ctrl.state.hasAvailableModels,
        step: const Duration(milliseconds: 25),
      );
      expect(ctrl.state.isDshConnected, isTrue);
      expect(ctrl.state.hasAvailableModels, isTrue);
      Future<void> tick([int count = 4]) =>
          pumpAsyncFrames(tester, count: count, step: const Duration(milliseconds: 18));
      if (temporary) {
        await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
      }
      final field = find.byType(EditableText).first;
      final action = find.byKey(const ValueKey('composer-action-btn'));
      const text = '发送两条相同内容的独立消息';
      await tester.enterText(field, text);
      await tester.pump(const Duration(milliseconds: 250));
      final pointer = await tester.startGesture(tester.getCenter(action));
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pointer.up();
      await tester.pump();
      await tester.tap(action);
      for (int i = 0; i < 35 && host.attemptIds.isEmpty; i++) {
        await tick(1);
      }
      await tick();
      expect(host.attemptIds, hasLength(1));
      expect(ctrl.state.isStreaming, isTrue);
      expect(ctrl.state.turns, hasLength(1));
      final stableKey = ctrl.state.turns.single.stableKey;
      final sid = ctrl.state.activeSessionId!;
      // A real reload while the server is still processing this POST must
      // neither acknowledge its local bubble nor duplicate it in the editor.
      host.ordinaryPageEmpty = true;
      await tester.runAsync(ctrl.retryLoadActiveSession);
      await tick();
      expect(ctrl.state.pendingOutbox.map((e) => e.id), temporary ? <String>[] : host.attemptIds);
      expect(host.receiptProbes, isEmpty);
      expect(ctrl.state.turns.single.stableKey, stableKey);
      expect(tester.widget<EditableText>(field).controller.text, isEmpty);
      expect(host.attemptIds, hasLength(1));
      var seq = 1;
      void frame(String type, Map<String, dynamic> data) {
        host.activeWs!.add(jsonEncode({
          'op': type == 'turn.delta' ? 'delta' : 'event', 'seq': ++seq,
          'channel': 'session:$sid', 'type': type, 'data': {'sessionId': sid, ...data},
        }));
      }
      void echo(String tid, {bool steer = false}) => frame('session.event', {
        'raw': {'type': 'user/message', 'seq': 2},
        'eventSeq': 2,
        'normalizedTurn': {
          'turnId': tid, 'status': 'streaming', 'isSteer': steer,
          'userMessage': {'id': 'u-1', 'text': text},
        },
      });
      frame('turn.start', {'turnId': 't-1', 'eventSeq': 1});
      echo('t-1');
      await tick();
      expect(ctrl.state.turns.single.userMessage?.id, 'u-1');
      // Old bridges can label the replay as a steer and route deltas under that alias.
      echo('steer-u-1', steer: true);
      frame('turn.delta', {'turnId': 'steer-u-1', 'chunk': {'type': 'text', 'delta': '第一次回复'}});
      await tick(7);
      expect(ctrl.state.turns, hasLength(1));
      expect(ctrl.state.turns.single.stableKey, stableKey);
      expect(ctrl.state.turns.single.assistantText, '第一次回复');
      expect(host.attemptIds, hasLength(1));
      host.holdMessageResponse!.complete();
      await tick(6);
      expect(tester.widget<EditableText>(field).controller.text, isEmpty);
      await tester.enterText(field, text);
      await tester.pump(const Duration(milliseconds: 260));
      await tester.tap(action);
      await tester.pump();
      await tick(8);
      expect(host.attemptIds, hasLength(2));
      expect(host.attemptIds.toSet(), hasLength(2));
      expect(host.sentMessageSessionIds, [sid, sid]);
      if (temporary) {
        expect(ctrl.state.pendingOutbox, isEmpty);
        expect(ctrl.state.sessions.map((s) => s.id), ['sess-saved-1']);
        ctrl.exitTemporaryChat(silent: true);
        await tick(5);
        expect(host.deletedEphemeralIds, contains(sid));
      } else {
        frame('turn.completed', {'turnId': 'steer-u-1'});
        await tick(7);
        expect(ctrl.state.isStreaming, isFalse);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 20));
      await tick();
    });
  }

  for (final scenario in ['success', 'emptyPage', 'first410', 'failedCreate', 'failedMessage', 'legacy', 'bootChange', 'reconnect', 'warmReload', 'ownerChanged', 'emptySnapshot', 'lateAck']) {
    testWidgets('Temporary shell tap Send: $scenario', (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final mockHost = _MockEphemeralHost();
      late ProviderContainer container;
      late GrassBagController ctrl;
      await tester.runAsync(() async {
        await mockHost.start();
        container = ProviderContainer();
        ctrl = container.read(appProvider.notifier);
        await drainEventLoop();
        final addedHost = ctrl.addRemoteHost(
          'http://127.0.0.1:${mockHost.port}/?token=test-tok',
          name: 'MacStudio',
          autoProbe: false,
          silent: true,
        )!;
        await ctrl.switchHost(addedHost.id, awaitConnect: true);
        await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));
      });
      addTearDown(() async {
        container.dispose();
        await mockHost.stop();
      });
      ctrl.startNewChat();

      final apple = defaultTargetPlatform == TargetPlatform.iOS;
      final runner = apple ? (EditorRunner()..install()) : null;
      mockHost.replyPageEmpty = scenario == 'emptyPage';
      mockHost.retainOnReload = scenario == 'warmReload' || scenario == 'ownerChanged';
      mockHost.rejectOwner = scenario == 'ownerChanged';
      mockHost.rejectCreate = scenario == 'failedCreate';
      mockHost.rejectMessage = scenario == 'failedMessage' || scenario == 'lateAck';
      mockHost.acknowledgeIsolation = scenario != 'legacy';
      if (scenario == 'first410') mockHost.expiredSessionIds.add('ephem-live-1');
      final transient = scenario == 'emptySnapshot' || scenario == 'warmReload' ||
          scenario == 'first410' || scenario == 'lateAck';
      if (transient) {
        mockHost.holdFirstCreate = Completer<void>();
        mockHost.replyPageEmpty = true;
      }
      if (scenario == 'lateAck') mockHost.holdMessageResponse = Completer<void>();
      final theme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: theme, home: const GrassBagShell(),
          builder: apple ? (_, child) => GbPageRoot(child: child!) : null,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 450));
      await pumpUntilCondition(
        tester,
        () => ctrl.state.isDshConnected && ctrl.state.hasAvailableModels,
        step: const Duration(milliseconds: 25),
      );
      expect(ctrl.state.isDshConnected, isTrue);
      expect(ctrl.state.hasAvailableModels, isTrue);
      await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(ctrl.state.isTemporaryChat, isTrue);
      final field = find.byType(EditableText).first;
      const prompt = '临时首发内容';
      final channel = runner?.editors.last;
      String draft() => runner == null
          ? tester.widget<EditableText>(field).controller.text
          : tester.widget<ChatComposerDock>(find.byType(ChatComposerDock)).controller.text;
      if (runner == null) {
        await tester.enterText(field, prompt);
      } else {
        expect(runner.last['style']['private'], isTrue);
        expect(await runner.emit('focus', {'focused': true}), isTrue);
        await tester.pump();
        expect(await runner.edit('lin', mark: 0, limit: 3), isTrue);
        expect(await runner.emit('command', {'command': 'send'}), isFalse);
        expect(mockHost.createPayloads, isEmpty);
        expect(await runner.edit(prompt), isTrue);
        expect(draft(), prompt);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      await tester.tap(find.byKey(const ValueKey('composer-action-btn')));
      await tester.pump();

      final active = find.byKey(const ValueKey('active-chat-stage'));
      final firstStage = transient ? tester.element(active) : null;
      final bubble = transient ? ctrl.state.turns.single.stableKey : null;
      void checkFrame() {
        // Also catch an outgoing AnimatedSwitcher child retained for the fade.
        expect(find.byKey(const ValueKey('empty-selected-session-stage')), findsNothing);
        expect(find.text('该对话尚无消息记录'), findsNothing);
        expect(find.byKey(const ValueKey('loading-chat-stage')), findsNothing);
        if (!transient) return;
        expect(tester.element(active), same(firstStage));
        expect(ctrl.state.turns.single.stableKey, bubble);
        expect(ctrl.state.turns.single.userMessage?.text, prompt);
        expect(find.textContaining(prompt), findsWidgets);
        expect(ctrl.state.pendingOutbox, isEmpty);
        expect(ctrl.state.isTemporaryChat, isTrue);
      }
      Future<void> tickFrame() async {
        await tester.runAsync(yieldRealAsync);
        await tester.pump(const Duration(milliseconds: 16));
        checkFrame();
      }
      if (transient) {
        checkFrame();
        await tickFrame();
        mockHost.holdFirstCreate!.complete();
      }
      Future<void> tickUntil(bool Function() ready) async {
        for (var n = 0; n < 60; n++) {
          await tickFrame();
          if (ready()) break;
        }
        await tester.pump(const Duration(milliseconds: 450));
        checkFrame();
      }
      final rejected = scenario == 'failedCreate' || scenario == 'failedMessage' ||
          scenario == 'legacy' || scenario == 'ownerChanged';
      await tickUntil(() => rejected
          ? mockHost.createPayloads.isNotEmpty && !ctrl.state.isStreaming
          : ctrl.state.activeSessionId != null && mockHost.sentMessageSessionIds.isNotEmpty &&
              (scenario == 'lateAck' || ctrl.state.sendStage == SendStage.awaitingFirstToken));
      expect(mockHost.createPayloads, isNotEmpty, reason: 'Send must reach the session creation route');
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.state.sessions.map((s) => s.id), ['sess-saved-1']);
      expect(ctrl.state.pendingOutbox, isEmpty);
      if (rejected) {
        expect(mockHost.sentMessageSessionIds,
            hasLength(scenario == 'failedMessage' || scenario == 'ownerChanged' ? 1 : 0));
        if (scenario == 'ownerChanged') {
          expect(ctrl.state.activeSessionId, isNull);
          expect(mockHost.deletedEphemeralIds, isEmpty);
        }
        if (scenario == 'failedMessage') {
          expect(ctrl.state.offlineUnsentNotice, contains('状态不明'));
        }
        expect(draft(), prompt);
        if (runner != null) {
          expect(runner.frames.lastWhere((f) => f.containsKey('text'))['text'], prompt);
        }
        expect(find.byKey(const ValueKey('composer-offline-unsent-strip')), findsOneWidget);
        expect(ctrl.state.recentErrors, isEmpty);
      } else {
        final sid = ctrl.state.activeSessionId!;
        expect(mockHost.lastPrompt, prompt);
        expect(sid, scenario == 'first410' ? 'ephem-live-2' : 'ephem-live-1');
        expect(find.byKey(const ValueKey('exit-temp-chat-btn')), findsOneWidget);
        expect(find.textContaining(prompt), findsWidgets);
        if (scenario == 'bootChange' || scenario == 'reconnect') {
          if (scenario == 'reconnect') {
            await tester.runAsync(() => ctrl.switchHost(ctrl.state.activeHostId, awaitConnect: true, announce: false));
          } else {
            mockHost.activeWs!.add(jsonEncode({
              'op': 'welcome', 'v': 1, 'bootId': 'restarted', 'serverSeq': 1,
              'replayed': 0, 'gap': false,
            }));
          }
          await tickUntil(() => ctrl.state.activeSessionId == null);
          expect(ctrl.state.isTemporaryChat, isTrue);
          expect(draft(), prompt);
          if (runner != null) {
            expect(runner.frames.lastWhere((f) => f.containsKey('text'))['text'], prompt);
          }
          expect(find.byKey(const ValueKey('composer-offline-unsent-strip')), findsOneWidget);
        } else {
          if (scenario == 'warmReload') {
            mockHost.activeWs!.add(jsonEncode({
              'op': 'welcome', 'v': 1, 'bootId': 'plugin-reloaded', 'serverSeq': 1,
              'replayed': 0, 'gap': false,
            }));
            await tickUntil(() => mockHost.proofChecks > 0);
            expect(mockHost.proofChecks, 1);
            expect(ctrl.state.activeSessionId, sid);
            expect(mockHost.sentMessageSessionIds, [sid]);
            expect(ctrl.state.offlineUnsentNotice, isNull);
            expect(find.textContaining(prompt), findsWidgets);
          }
          const reply = '临时首条回复';
          mockHost.lastReply = reply;
          void frame(int seq, String type, Map<String, dynamic> data) {
            mockHost.activeWs!.add(jsonEncode({
              'op': type == 'turn.delta' ? 'delta' : 'event', 'seq': seq,
              'channel': 'session:$sid', 'type': type,
              'data': {'sessionId': sid, 'turnId': 't-1', ...data},
            }));
          }
          var seq = 2;
          Future<void> staleSnapshot() async {
            if (!transient) return;
            frame(seq++, 'turn.snapshot', {'turns': [], 'queue': [], 'projections': {}});
            for (var i = 0; i < 5; i++) {
              await tickFrame();
            }
          }
          await staleSnapshot();
          frame(seq++, 'turn.start', {'userMessage': {'id': 'u-1', 'text': prompt}});
          if (transient) {
            await tickUntil(() => ctrl.state.turns.single.turnId == 't-1');
            expect(ctrl.state.turns.single.turnId, 't-1');
            await staleSnapshot();
            if (scenario == 'emptySnapshot') {
              unawaited(ctrl.retryLoadActiveSession());
              await tickUntil(() => !ctrl.state.loadingSession);
              expect(ctrl.state.isStreaming, isTrue);
            }
          }
          frame(seq++, 'turn.delta', {'chunk': {'type': 'text', 'delta': reply}});
          if (transient) {
            await tickUntil(() => ctrl.state.turns.single.assistantText.contains(reply));
            await staleSnapshot();
            expect(ctrl.state.turns.single.assistantText, contains(reply));
            if (scenario == 'lateAck') {
              mockHost.holdMessageResponse!.complete();
              for (var i = 0; i < 5; i++) {
                await tickFrame();
              }
              expect(ctrl.state.offlineUnsentNotice, isNull);
            }
          }
          frame(seq++, 'turn.completed', {});
          await staleSnapshot();
          await tickUntil(() => !ctrl.state.isStreaming);
          await tickUntil(() => mockHost.temporaryPageRequests > 0);
          expect(mockHost.temporaryPageRequests, greaterThan(0));
          await tester.runAsync(settleLoopbackIo);
          await tester.pump(const Duration(milliseconds: 350));
          expect(ctrl.state.isTemporaryChat, isTrue);
          expect(ctrl.state.turns.single.userMessage?.text, prompt);
          if (scenario == 'first410') {
            expect(mockHost.attemptIds.toSet(), hasLength(2));
            expect(mockHost.attemptIds, everyElement(isNotEmpty));
          }
          expect(mockHost.sentMessageSessionIds, scenario == 'first410'
              ? ['ephem-live-1', 'ephem-live-2'] : [sid]);
          expect(ctrl.state.offlineUnsentNotice, isNull);
          checkFrame();
          expect(find.textContaining(prompt), findsWidgets);
          expect(find.textContaining(reply), findsWidgets);
          expect(ctrl.state.sessions.map((s) => s.id), ['sess-saved-1']);
          if (runner != null && scenario == 'success') {
            expect(draft(), isEmpty);
            tester.widget<ChatComposerDock>(find.byType(ChatComposerDock)).onOpenTurnOutline!();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 420));
            await tester.pump();
            final tree = runner.pageFrames.first['tree'] as Map;
            expect(tree['id'], 'outline');
            expect(tree.toString(), contains(prompt));
            expect(tree.toString(), contains(reply));
            expect(tree.toString(), isNot(contains(sid)));
            expect(tree.toString(), isNot(contains('test-tok')));
            expect(await runner.edit('hidden behind sheet'), isFalse);
            expect(await runner.press('turn:0'), isTrue);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 420));
            expect(find.text('提问大纲'), findsNothing);
          }
        }
      }
      // Let staged bootstrap requests finish before tearing down the loopback host.
      await finishStage2HydrationIfConnected(tester, ctrl);
      final previouslySentFrames = runner?.frames.length ?? 0;
      ctrl.exitTemporaryChat(silent: true);
      await tester.pump();
      await tester.runAsync(settleLoopbackIo);
      await tester.pump(const Duration(milliseconds: 450));
      expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      expect(ctrl.state.turns, isEmpty);
      expect(find.textContaining(prompt), findsNothing);
      if (runner != null) {
        expect(runner.disposed, contains(channel!.name));
        expect(await runner.edit('迟到的临时文字', channel: channel), isFalse);
        expect(draft(), isEmpty);
        expect(runner.last['style']['private'], isFalse);
        expect(runner.frames.skip(previouslySentFrames).toString(), isNot(contains(prompt)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 20));
    }, variant: TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));
  }

  testWidgets('Empty state toggle, sidebar incognito button, and active shell banner clean up Temporary Chat in 1 tap', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const events = MethodChannel('dev.grassbag/native_events');
    messenger.setMockMethodCallHandler(events, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(events, null));
    await tester.binding.setSurfaceSize(const Size(430, 932));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final mockHost = _MockEphemeralHost();
    late ProviderContainer container;
    late GrassBagController ctrl;
    await tester.runAsync(() async {
      await mockHost.start();
      container = ProviderContainer();
      ctrl = container.read(appProvider.notifier);
      await drainEventLoop();
      final addedHost = ctrl.addRemoteHost(
        'http://127.0.0.1:${mockHost.port}/?token=test-tok',
        name: 'MacStudio',
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(addedHost.id, awaitConnect: true);
      await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));
    });
    addTearDown(() async {
      container.dispose();
      await mockHost.stop();
    });
    ctrl.startNewChat();
    final darkTheme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: Scaffold(
            body: ChatEmptyState(onSuggestionTap: (_) {}),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 1. Tap Empty State "临时聊天" setup chip -> morphs Empty State into Temporary Chat mode!
    expect(find.byKey(const ValueKey('empty-temp-chat-toggle')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
    await tester.pump(const Duration(milliseconds: 120));

    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(find.text('片刻私语，阅后无痕'), findsOneWidget);
    expect(find.text('退出临时聊天'), findsNothing);
    expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsNothing);
    expect(find.textContaining('原件不删，工作区外的修改不撤回'), findsOneWidget);

    // Tap the highlighted '临时聊天' mist chip again -> exits cleanly, then re-enter for drawer check
    await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
    await tester.pump(const Duration(milliseconds: 120));
    expect(container.read(appProvider).isTemporaryChat, isFalse);
    expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
    await tester.pump(const Duration(milliseconds: 120));
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    // 2. Verify Drawer incognito quick button toggles cleanly too!
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 800,
              child: SessionsSidebar(
                isTabletDocked: true,
                onOpenFeatures: () {},
                onOpenHostsSettings: () {},
                onOpenSettings: () {},
                onOpenTerminal: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('drawer-temp-chat-btn')), findsOneWidget);
    // Tap to exit -> tap again to re-enter
    await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
    await tester.pump(const Duration(milliseconds: 80));
    expect(container.read(appProvider).isTemporaryChat, isFalse);

    await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
    await tester.pump(const Duration(milliseconds: 80));
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    // 3. Mount full GrassBagShell, send a temporary prompt, verify active incognito banner & 1-tap "退出并清理"!
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: const GrassBagShell(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    await tester.runAsync(() async {
      await ctrl.sendPrompt('测试顶部一键退出并清理按钮');
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(find.text('退出并清理'), findsOneWidget);
    expect(find.byKey(const ValueKey('exit-temp-chat-btn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('exit-temp-chat-btn')));
    await tester.pump();
    await pumpUntilCondition(
      tester,
      () => mockHost.deletedEphemeralIds.contains('ephem-live-1'),
      step: const Duration(milliseconds: 25),
    );
    await tester.runAsync(settleLoopbackIo);
    await tester.pump(const Duration(milliseconds: 350));

    expect(container.read(appProvider).isTemporaryChat, isFalse);
    expect(container.read(appProvider).activeSessionId, isNull);
    expect(container.read(appProvider).turns, isEmpty);
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1']);

    // Allow the 6s receipt window, cleanup warning, and staged hydration to finish cleanly.
    await finishStage2HydrationIfConnected(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  });

  test('temporary model catalog refresh never writes a default the user did not choose', () async {
    final host = _MockEphemeralHost()..stableModelDefault = true;
    final ctrl = await connectTemporary(host);
    await waitUntil(() => !ctrl.state.hydratingDomains);
    expect(ctrl.state.isTemporaryChat, isTrue);
    expect(ctrl.state.activeSessionId, isNull);
    expect(host.settingsWrites, isEmpty);
    host.stableModelDefault = false;
    await ctrl.refreshModelCatalog();
    await settleLoopbackIo();
    expect(ctrl.state.hasAvailableModels, isTrue);
    expect(host.settingsWrites.where((body) => body['ns'] == 'agent-default-model'), isEmpty);
    expect(host.createPayloads, isEmpty);
  });

  test('temporary session model: first and later turns use the same lease without changing ordinary defaults', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'existing ordinary conversation'
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true
      ..retainOnReload = true;
    final ctrl = await connectOrdinary(host);
    ctrl.startTemporaryChat(announce: false);
    seedNextTurnCatalog(ctrl);
    final previous = ctrl.state.activeModelId;
    expect(await ctrl.setModel('Next', 'Next', provider: 'deepseek', modelId: 'fixture-next', effortId: 'low'), isTrue);
    expect(ctrl.state.selectedModelId, 'fixture-next');
    expect(ctrl.state.activeModelId, previous);
    expect(host.createPayloads, isEmpty);
    expect(host.turnControlTrace, isEmpty);
    expect(host.settingsWrites, isEmpty);
    expect(await ctrl.sendPrompt('first'), isTrue);
    final sid = ctrl.state.activeSessionId;
    expect(host.createPayloads.single['model'], isNull);
    expect(host.createPayloads.single['provider'], isNull);
    expect(host.receivedModels, ['fixture-next']);
    expect(host.turnControlTrace, ['temp:fixture-next:low', 'send:first']);
    expect(ctrl.state.selectedModelId, 'fixture-next');

    await ctrl.setReasoningEffort('high');
    expect(ctrl.state.selectedModelEffortId, 'high');
    expect(await ctrl.sendPrompt('second'), isFalse);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    host.authoritativeQueued = 1;
    expect(await ctrl.sendPrompt('second'), isFalse);
    host.authoritativeQueued = 0;
    host.authoritativeRunning = true;
    expect(await ctrl.sendPrompt('second'), isFalse);
    expect(host.turnControlTrace, ['temp:fixture-next:low', 'send:first']);
    host.authoritativeRunning = false;
    expect(await ctrl.sendPrompt('second'), isTrue);
    expect(host.turnControlTrace, ['temp:fixture-next:low', 'send:first', 'temp:fixture-next:high', 'send:second']);
    expect(ctrl.state.nextChatControls, isNull);
    expect(ctrl.state.selectedModelEffortId, 'high');

    expect(await ctrl.setModel('Base', 'Base', provider: 'deepseek', modelId: 'deepseek-chat'), isTrue);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    expect(await ctrl.sendPrompt('third'), isTrue);
    expect(host.receivedModels, ['fixture-next', 'fixture-next', 'deepseek-chat']);
    expect(host.sentMessageSessionIds, [sid, sid, sid]);
    expect(host.settingsWrites, isEmpty);
    expect(host.explicitGlobalModel?['model'], 'deepseek-chat');
    ctrl.exitTemporaryChat(silent: true);
    expect(ctrl.state.temporarySessionModel, isNull);
    expect(ctrl.state.selectedModelId, previous);
  });

  test('temporary session model: only the latest local opening choice is applied before upload or send', () async {
    final host = _MockEphemeralHost()
      ..advertiseSessionModel = true
      ..retainOnReload = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.setModel('One', 'One', provider: 'deepseek', modelId: 'first-model'), isTrue);
    expect(await ctrl.setModel('Two', 'Two', provider: 'deepseek', modelId: 'last-model'), isTrue);
    expect(ctrl.state.selectedModelId, 'last-model');
    expect(host.createPayloads, isEmpty);
    expect(host.settingsWrites, isEmpty);
    expect(await ctrl.sendPrompt('private pending'), isTrue);
    expect(host.turnControlTrace, ['temp:last-model:null', 'send:private pending']);
    expect(host.receivedModels, ['last-model']);
    ctrl.exitTemporaryChat(silent: true);
    expect(ctrl.state.selectedModelId, isNot('last-model'));
  });

  test('temporary session model: older connector cannot fall back to changing host defaults', () async {
    final host = _MockEphemeralHost()
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'old-model'}
      ..retainOnReload = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.setModel('New', 'New', provider: 'deepseek', modelId: 'new-model'), isFalse);
    expect(host.createPayloads, isEmpty);
    expect(await ctrl.sendPrompt('ordinary default'), isTrue);
    expect(await ctrl.setModel('New', 'New', provider: 'deepseek', modelId: 'new-model'), isFalse);
    expect(host.settingsWrites, isEmpty);
    expect(host.receivedModels, ['old-model']);
    expect(host.turnControlTrace, ['send:ordinary default']);
  });

  for (final grant in [true, false]) {
    test('temporary session model: unverified opening never sends and retains selection, lease=$grant', () async {
      final host = _MockEphemeralHost()
        ..advertiseSessionModel = true
        ..retainOnReload = grant
        ..failModelReceipt = true;
      final ctrl = await connectTemporary(host);
      ctrl.setComposerDraftForActiveHost('private draft');
      expect(await ctrl.setModel('Two', 'Two', provider: 'deepseek', modelId: 'second-model'), isTrue);
      expect(await ctrl.sendPrompt('private draft'), isFalse);
      expect(host.sentMessageSessionIds, isEmpty);
      expect(host.settingsWrites, isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), 'private draft');
      expect(ctrl.state.selectedModelId, 'second-model');
      expect(ctrl.state.activeSessionId, isNull);
      expect(host.turnControlTrace, grant ? ['temp:second-model:null'] : isEmpty);
    });
  }

  test('temporary session model: mismatched next-turn receipt retains both draft and desired choice', () async {
    final host = _MockEphemeralHost()
      ..advertiseSessionModel = true
      ..retainOnReload = true;
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('first'), isTrue);
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    ctrl.setComposerDraftForActiveHost('second');
    expect(await ctrl.setModel('Two', 'Two', provider: 'deepseek', modelId: 'second-model'), isTrue);
    host.failModelReceipt = true;
    expect(await ctrl.sendPrompt('second'), isFalse);
    expect(host.sentMessageSessionIds, hasLength(1));
    expect(ctrl.getComposerDraftForActiveHost(), 'second');
    expect(ctrl.state.nextChatControls?.model?.id, 'second-model');
    expect(host.settingsWrites, isEmpty);
    host.failModelReceipt = false;
    expect(await ctrl.sendPrompt('second'), isTrue);
    expect(host.sentMessageSessionIds, hasLength(2));
    expect(host.receivedModels.last, 'second-model');
    expect(host.settingsWrites, isEmpty);
  });

  test('Temporary Chat isolates file preview scope, @ references, and zero-persistence permission/model toggles', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await drainEventLoop();

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // Enter Temporary Chat BEFORE Turn 1:
    // - File reads must NOT leak files from the regular persistent workspace (`/Users/test/grassbag`)
    // - `@` references must NOT leak regular workspace files or persistent session history
    // - Permission & model switches must NOT write to persistent `settings.yml`
    ctrl.startTemporaryChat(announce: false);
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    final preTurnFile = await ctrl.readWorkspaceFileContent('secret.txt');
    expect(preTurnFile, '未选择工作区');
    expect(mockHost.readFileScopes, isEmpty);

    final preTurnRefs = await ctrl.fetchSessionReferences('');
    expect(preTurnRefs, isEmpty);

    await ctrl.setPermission('auto');
    expect(container.read(appProvider).activePermissionId, 'auto');
    await ctrl.setModel('DeepSeek V3', 'V3', provider: 'deepseek', modelId: 'deepseek-chat', silent: true);
    expect(mockHost.settingsWrites, isEmpty);

    // Send Turn 1 in Temporary Chat -> file preview resolves strictly against `ephem-live-1`!
    final sent = await ctrl.sendPrompt('在沙箱生成一个文件');
    expect(sent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(mockHost.createPayloads.single['model'], isNull);
    expect(mockHost.createPayloads.single['provider'], isNull);

    final ephemFile = await ctrl.readWorkspaceFileContent('scratch.md');
    expect(ephemFile, 'from-scope:ephem-live-1');
    expect(mockHost.readFileScopes, ['ephem-live-1']);
  });

  for (final started in [false, true]) {
    testWidgets('temporary options: live Android picker never changes the next ordinary chat (started: $started)',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '已有对话'
        ..configuredPermission = 'workspace-write'
        ..configuredRole = 'standard'
        ..retainOnReload = true;
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = await connectOrdinary(host, provided: container);
        await waitUntil(() => host.permissionReads > 0 && c.state.presets.length == 3);
        c.startTemporaryChat(announce: false);
        if (started) {
          expect(await c.sendPrompt('临时话题'), isTrue);
          c.state = c.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
        }
        return c;
      }))!;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true)));
      Future<void> tick() async {
        await pumpAsyncFrames(tester, count: 6, step: const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
      }
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> open(String name) async {
        await tester.tap(key('composer-plus-btn'));
        await tick();
        if (find.text(name).hitTestable().evaluate().isEmpty) {
          await tester.tap(key('composer-plus-more'));
          await tick();
        }
        await tester.tap(find.text(name).hitTestable());
        await tick();
      }
      await tick();
      expect(ctrl.state.activePermissionId, 'workspace-write');
      expect(ctrl.state.activePresetId, 'standard');
      await open('操作权限');
      await tester.tap(find.text('只读模式').hitTestable());
      await tick();
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(host.permissionCalls, started ? 1 : 0);
      await open('角色预设');
      await tester.tap(find.text('极简轻量').hitTestable());
      await tick();
      expect(host.roleCalls, 0);
      expect(ctrl.state.activePresetId, started ? 'standard' : 'minimal');
      if (started) {
        expect(find.textContaining('发出第一条消息后不能换角色'), findsOneWidget);
      }
      expect(host.settingsWrites, isEmpty);
      ctrl.exitTemporaryChat(silent: true);
      await tick();
      expect(ctrl.state.activePermissionId, 'workspace-write');
      expect(ctrl.state.activePresetId, 'standard');
      final editor = find.byType(EditableText).first;
      // The previous stream's Stop tap is intentionally guarded for 320ms
      // (wall clock, not the widget test's virtual time).
      if (started) await waitForRealWallClockGuard(tester, const Duration(milliseconds: 330));
      await tester.enterText(editor, '普通话题');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(tester.widget<EditableText>(editor).controller.text, '普通话题');
      await tester.tap(key('composer-action-btn'));
      await tick();
      expect(host.createPayloads, hasLength(started ? 2 : 1),
        reason: 'temporary=${ctrl.state.isTemporaryChat}; busy=${ctrl.state.isStreaming}; '
          'sid=${ctrl.state.activeSessionId};stage=${ctrl.state.sendStage}; msgs=${host.attemptIds.length}');
      expect(host.createPayloads.last['ephemeral'], isNot(true));
      expect(host.createPayloads.last['permission'], 'workspace-write');
      expect(host.createPayloads.last['presetId'], 'standard');
      expect(host.settingsWrites, isEmpty);
      ctrl.startNewChat();
      await finishStage2HydrationIfConnected(tester, ctrl);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  test('temporary options: in-memory role and read-only apply on first send, never become defaults', () async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = '已有对话'
      ..configuredPermission = 'workspace-write'
      ..configuredRole = 'ptc'
      ..retainOnReload = true;
    final ctrl = await connectOrdinary(host);
    // An existing session owns its locked role; the default applies
    // when the ordinary compose surface is on a fresh conversation.
    ctrl.startNewChat();
    await ctrl.refreshPresets();
    expect(ctrl.state.activePresetId, 'ptc');
    ctrl.startTemporaryChat(announce: false);
    await ctrl.setPreset('minimal');
    await ctrl.setPermission('read-only');
    await ctrl.refreshPresets();
    expect(await ctrl.sendPrompt('临时任务'), isTrue);
    expect(host.createPayloads.single['ephemeral'], true);
    expect(host.createPayloads.single['permission'], 'read-only');
    expect(host.createPayloads.single['presetId'], 'minimal');
    // This case covers an immediate per-session acknowledgement after the turn;
    // the busy-turn/queue contract is exercised separately in next-turn choices.
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    await ctrl.setPlanMode(true);
    await ctrl.setTeamMode(true);
    expect(host.planCalls, [true]);
    expect(host.teamCalls, 1);
    expect(host.settingsWrites, isEmpty);
    expect(host.roleCalls, 0);
    ctrl.selectSession('sess-saved-1');
    await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
    expect(ctrl.state.activeSessionId, 'sess-saved-1');
    expect(ctrl.state.turns.single.userMessage?.text, host.ordinaryHistory);
    expect(ctrl.state.activePresetId, 'ptc');
    expect(ctrl.state.activePermissionId, 'workspace-write');
    expect(ctrl.state.planMode, isFalse);
    expect(ctrl.state.teamMode, isFalse);
    expect(host.settingsWrites, isEmpty);
  });

  for (final failed in [false, true]) {
    test('temporary options: late acknowledgement cannot overwrite a new scope (failed: $failed)', () async {
      final host = _MockEphemeralHost()
        ..ordinaryHistory = '已有对话'
        ..configuredPermission = 'workspace-write'
        ..configuredRole = 'standard'
        ..holdPermission = Completer<void>()
        ..refusePermission = failed;
      final ctrl = await connectTemporary(host);
      await waitUntil(() => ctrl.state.presets.length == 3);
      await ctrl.setPermission('read-only');
      expect(await ctrl.sendPrompt('临时任务'), isTrue);
      ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
      final pending = ctrl.setPermission('danger-full-access');
      await waitUntil(() => host.permissionCalls == 1);
      expect(host.permissionCalls, 1);
      expect(host.permissionSelections.single, (ctrl.state.activeSessionId, 'danger-full-access'));
      ctrl.exitTemporaryChat(silent: true);
      host.holdPermission!.complete();
      await pending;
      expect(ctrl.state.activePermissionId, 'workspace-write');
      expect(host.settingsWrites, isEmpty);
      expect(await ctrl.sendPrompt('普通任务'), isTrue);
      expect(host.createPayloads.last['permission'], 'workspace-write');
    });
  }

  for (final temporary in [false, true]) {
    testWidgets(
      'temporary options: Android confirmation has one accessible Cancel and never applies on dismiss (temporary: $temporary)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final host = _MockEphemeralHost()
          ..ordinaryHistory = '合成历史'
          ..stableModelDefault = true
          ..configuredPermission = 'workspace-write'
          ..configuredRole = 'standard'
          ..retainOnReload = true;
        final scope = ProviderContainer();
        final ctrl = (await tester.runAsync(() async {
          final c = temporary
              ? await connectTemporary(host, provided: scope)
              : await connectOrdinary(host, provided: scope);
          await waitUntil(() => host.permissionReads > 0);
          if (temporary) {
            expect(await c.sendPrompt('合成临时对话'), isTrue);
            c.state = c.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
          }
          return c;
        }))!;
        final sid = ctrl.state.activeSessionId;
        expect(sid, isNotNull);
        expect(ctrl.state.isTemporaryChat, temporary);
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(UncontrolledProviderScope(
            container: scope,
            child: const GrassBagApp(skipLaunchGate: true),
          ));

          Future<void> tick() async {
            await pumpAsyncFrames(tester, count: 5, step: const Duration(milliseconds: 105));
            expect(tester.takeException(), isNull);
          }

          await tick();
          await finishQueueHydration(tester, ctrl);
          await tester.tap(find.byKey(const ValueKey('composer-plus-btn')).hitTestable());
          await tick();
          await tester.tap(find.byKey(const ValueKey('composer-plus-permission')).hitTestable());
          await tick();

          const warning = '开启高权限模式「完全权限」？';
          Future<void> beginConfirmation() async {
            await tester.tap(find.text('完全权限').hitTestable());
            await tick();
            expect(find.text(warning).hitTestable(), findsOneWidget);
            expect(find.textContaining('直接改文件和执行命令'), findsOneWidget);
            final actionable = tester.semantics
                .simulatedAccessibilityTraversal()
                .map((node) => node.getSemanticsData())
                .where((data) => data.hasAction(SemanticsAction.tap))
                .where((data) => data.label.split('\n').any(
                    (label) => label == '取消' || label == '确认开启'))
                .map((data) => data.label);
            expect(actionable, unorderedEquals(['取消', '确认开启']));
            expect(ctrl.state.activePermissionId, 'workspace-write');
          }

          final cancellation = <Future<void> Function()>[
            () async => tester.semantics.tap(find.semantics.byLabel('取消')),
            () => tester.tap(find.text('取消').hitTestable()),
            () => tester.tapAt(const Offset(12, 92)),
            () => tester.binding.handlePopRoute(),
          ];
          for (final dismiss in cancellation) {
            await beginConfirmation();
            await dismiss();
            await tick();
            expect(find.text(warning), findsNothing);
            expect(find.text('操作权限').hitTestable(), findsOneWidget);
            expect(ctrl.state.activeSessionId, sid);
            expect(ctrl.state.activePermissionId, 'workspace-write');
            expect(host.permissionCalls, 0);
            expect(host.settingsWrites, isEmpty);
          }

          // Scope ownership and affirmative semantics still reach precisely
          // the same mock DSH session, not another or a browser setting.
          await beginConfirmation();
          tester.semantics.tap(find.semantics.byLabel('确认开启'));
          await tick();
          await tester.runAsync(() => waitUntil(() =>
              host.permissionCalls == 1 &&
              ctrl.state.toast?.text == '操作权限：完全权限'));
          expect(ctrl.state.toast?.text, '操作权限：完全权限');
          await tick();
          expect(ctrl.state.activePermissionId, 'danger-full-access');
          expect(host.permissionSelections, [(sid, 'danger-full-access')]);
          // Active sessions switch permission per-session via PUT /sessions/:id/permission
          // without forcing a global default settings write.
          expect(host.settingsWrites, isEmpty);
          expect(find.text(warning), findsNothing);
          expect(find.text('操作权限').hitTestable(), findsNothing);
          if (temporary) {
            ctrl.exitTemporaryChat(silent: true);
            await tick();
            expect(ctrl.state.activePermissionId, 'workspace-write');
            expect(host.settingsWrites, isEmpty);
          }
        } finally {
          semantics.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 16));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('temporary options: confirming a retired high-access prompt never changes ordinary settings',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final host = _MockEphemeralHost()
      ..configuredPermission = 'workspace-write'
      ..configuredRole = 'standard';
    final scope = ProviderContainer();
    final ctrl = (await tester.runAsync(() async {
      final c = await connectTemporary(host, provided: scope);
      await waitUntil(() => c.state.presets.length == 3);
      return c;
    }))!;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: scope, child: const GrassBagApp(skipLaunchGate: true)));
    Future<void> tick() =>
        pumpAsyncFrames(tester, count: 5, step: const Duration(milliseconds: 125));
    await tick();
    await tester.tap(find.byKey(const ValueKey('composer-plus-btn')));
    await tick();
    if (find.text('操作权限').hitTestable().evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('composer-plus-more')));
      await tick();
    }
    await tester.tap(find.text('操作权限').hitTestable());
    await tick();
    await tester.tap(find.text('完全权限').hitTestable());
    await tick();
    expect(find.text('确认开启').hitTestable(), findsOneWidget);
    ctrl.exitTemporaryChat(silent: true);
    await tester.pump();
    await tester.tap(find.text('确认开启').hitTestable());
    await tick();
    expect(host.settingsWrites, isEmpty);
    expect(host.permissionCalls, 0);
    expect(ctrl.state.activePermissionId, 'workspace-write');
    expect(ctrl.state.isTemporaryChat, isFalse);
    await finishStage2HydrationIfConnected(tester, ctrl);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('temporary options: never restore beyond the ordinary host policy, including detach', () async {
    final host = _MockEphemeralHost()
      ..configuredPermission = 'read-only'
      ..configuredRole = 'ptc';
    final ctrl = await connectTemporary(host);
    await waitUntil(() => ctrl.state.presets.length == 3);
    await ctrl.setPreset('minimal');
    await ctrl.setPermission('danger-full-access');
    ctrl.handleAppDetached();
    expect(ctrl.state.activePermissionId, 'read-only');
    expect(ctrl.state.activePresetId, 'ptc');
    expect(host.roleCalls, 0);
    expect(host.settingsWrites, isEmpty);
    expect(await ctrl.sendPrompt('下一条普通任务'), isTrue);
    expect(host.createPayloads.single['permission'], 'read-only');
    expect(host.createPayloads.single['presetId'], 'ptc');
  });

  test('temporary options: a stock catalog without read-only restores the confirmed workspace policy', () async {
    final host = _MockEphemeralHost()
      ..configuredPermission = 'workspace-write'
      ..advertiseReadOnly = false
      ..configuredRole = 'standard';
    final ctrl = await connectTemporary(host);
    await waitUntil(() => ctrl.state.presets.length == 3);
    expect(ctrl.state.permissionTiers.any((t) => t.id == 'read-only'), isFalse);
    await ctrl.setPermission('danger-full-access');
    ctrl.exitTemporaryChat(silent: true);
    expect(await ctrl.sendPrompt('普通任务'), isTrue);
    expect(host.createPayloads.single['permission'], 'workspace-write');
    expect(host.settingsWrites, isEmpty);
  });

  test('temporary options: unknown host defaults require a real catalog or explicit reselection', () async {
    final host = _MockEphemeralHost()..configuredRole = 'standard';
    final ctrl = await connectTemporary(host);
    await waitUntil(() => ctrl.state.presets.length == 3);
    final reads = host.permissionReads;
    await ctrl.setPermission('danger-full-access');
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => host.permissionReads > reads);
    expect(host.permissionReads, greaterThan(reads));
    expect(ctrl.state.activePermissionId, 'read-only');
    expect(await ctrl.sendPrompt('未授权的普通任务'), isFalse);
    expect(await ctrl.sendPrompt('/help'), isFalse);
    expect(ctrl.state.toast?.text, contains('重新选择操作权限'));
    expect(host.createPayloads, isEmpty);
    expect(host.attemptIds, isEmpty);
    expect(host.settingsWrites, isEmpty);
    await ctrl.setPermission('workspace-write');
    expect(host.settingsWrites, hasLength(1));
    expect(await ctrl.sendPrompt('明确选择后发送'), isTrue);
    expect(host.createPayloads.single['permission'], 'workspace-write');
  });

  test('temporary options: fresh host check does not silently promote a new ordinary chat', () async {
    final host = _MockEphemeralHost()..configuredRole = 'standard';
    final ctrl = await connectTemporary(host);
    await waitUntil(() => ctrl.state.presets.length == 3);
    final reads = host.permissionReads;
    await ctrl.setPermission('danger-full-access');
    host.configuredPermission = 'danger-full-access';
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => host.permissionReads > reads);
    expect(host.permissionReads, greaterThan(reads));
    await settleLoopbackIo();
    expect(ctrl.state.activePermissionId, 'read-only');
    expect(await ctrl.sendPrompt('明确只读'), isTrue);
    expect(host.createPayloads.single['permission'], 'read-only');
    expect(host.settingsWrites, isEmpty);
  });

  test('temporary options: plan and team failures from a retired session cannot enable either in ordinary', () async {
    final host = _MockEphemeralHost()
      ..configuredPermission = 'workspace-write'
      ..configuredRole = 'standard';
    final ctrl = await connectTemporary(host);
    expect(await ctrl.sendPrompt('临时任务'), isTrue);
    // This case covers an immediate per-session acknowledgement after the turn;
    // the busy-turn/queue contract is exercised separately in next-turn choices.
    ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
    expect(await ctrl.setPlanMode(true), isTrue);
    expect(await ctrl.setTeamMode(true), isTrue);
    final held = host.holdModeError = Completer<void>();
    final plan = ctrl.setPlanMode(false);
    final team = ctrl.setTeamMode(false);
    await waitUntil(() => host.planCalls.length == 2 && host.teamCalls == 2);
    expect(host.planCalls, [true, true]);
    expect(host.teamCalls, 2);
    ctrl.exitTemporaryChat(silent: true);
    held.complete();
    expect(await plan, isFalse);
    expect(await team, isFalse);
    expect(ctrl.state.planMode, isFalse);
    expect(ctrl.state.teamMode, isFalse);
    expect(host.settingsWrites, isEmpty);
  });

  test('temporary options: an unconfirmed host read may not undo a deliberate ordinary choice', () async {
    final host = _MockEphemeralHost()..configuredRole = 'standard';
    final ctrl = await connectTemporary(host);
    await waitUntil(() => ctrl.state.presets.length == 3);
    final reads = host.permissionReads;
    final held = host.holdCatalog = Completer<void>();
    host.configuredPermission = 'read-only';
    await ctrl.setPermission('danger-full-access');
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => host.permissionReads > reads);
    expect(host.permissionReads, greaterThan(reads));
    // Only the read started on exit is stale. Any later rehydration
    // following the explicit PATCH sees the newly committed value.
    host.holdCatalog = null;
    host.configuredPermission = 'workspace-write';
    await ctrl.setPermission('workspace-write');
    held.complete();
    await settleLoopbackIo();
    expect(host.settingsWrites, hasLength(1));
    expect(ctrl.state.activePermissionId, 'workspace-write');
    expect(await ctrl.sendPrompt('按重新选择的权限发送'), isTrue);
    expect(host.createPayloads.single['permission'], 'workspace-write');
  });

  for (final selected in [false, true]) {
    test('temporary options: late first catalog cannot promote a placeholder or change a choice (selected: $selected)', () async {
      final hold = Completer<void>();
      final host = _MockEphemeralHost()
        ..configuredPermission = selected ? 'danger-full-access' : 'read-only'
        ..configuredRole = 'ptc'
        ..holdCatalog = hold;
      final timer = Timer(const Duration(seconds: 4), () {
        if (!hold.isCompleted) hold.complete();
      });
      addTearDown(timer.cancel);
      final ctrl = await connectTemporary(host);
      await waitUntil(() => host.permissionReads > 0);
      expect(hold.isCompleted, isFalse);
      if (selected) {
        await ctrl.setPermission('read-only');
        await ctrl.setPreset('minimal');
      }
      hold.complete();
      await waitUntil(() => ctrl.state.presets.length == 3);
      expect(ctrl.state.presets, hasLength(3));
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(ctrl.state.activePresetId, selected ? 'minimal' : 'ptc');
      ctrl.exitTemporaryChat(silent: true);
      expect(await ctrl.sendPrompt('普通任务'), isTrue);
      expect(host.createPayloads.single['permission'], 'read-only');
      expect(host.createPayloads.single['presetId'], 'ptc');
      expect(host.settingsWrites, isEmpty);
    });
  }

  for (final active in [false, true]) {
    test('temporary options: delayed catalog after exit vs active temporary (active: $active)', () async {
      final hold = Completer<void>();
      final host = _MockEphemeralHost()
        ..configuredPermission = active ? 'danger-full-access' : 'read-only'
        ..configuredRole = 'ptc'
        ..holdCatalog = hold;
      final timer = Timer(const Duration(seconds: 5), () {
        if (!hold.isCompleted) hold.complete();
      });
      addTearDown(timer.cancel);
      final ctrl = await connectTemporary(host);
      await waitUntil(() => host.permissionReads > 0);
      if (active) {
        await ctrl.setPermission('read-only');
        await ctrl.setPreset('minimal');
        expect(await ctrl.sendPrompt('临时任务'), isTrue);
      } else {
        ctrl.exitTemporaryChat(silent: true);
      }
      expect(hold.isCompleted, isFalse);
      hold.complete();
      await waitUntil(() => ctrl.state.presets.length == 3);
      expect(ctrl.state.presets, hasLength(3));
      if (!active) expect(await ctrl.sendPrompt('新任务'), isTrue);
      expect([ctrl.state.activePermissionId, ctrl.state.activePresetId,
        host.createPayloads.single['permission'], host.createPayloads.single['presetId']],
        ['read-only',active ? 'minimal' : 'ptc','read-only',active ? 'minimal':'ptc']);
    });
  }

  test('temporary options: changing host discards the old role and uses only the destination catalog', () async {
    final first = _MockEphemeralHost()
      ..configuredPermission = 'workspace-write'
      ..configuredRole = 'standard';
    final next = _MockEphemeralHost()
      ..configuredPermission = 'read-only'
      ..configuredRole = 'ptc';
    await next.start();
    addTearDown(next.stop);
    final ctrl = await connectTemporary(first);
    await waitUntil(() => ctrl.state.presets.length == 3);
    await ctrl.setPermission('auto');
    await ctrl.setPreset('minimal');
    final host = ctrl.addRemoteHost('http://127.0.0.1:${next.port}/?token=test-tok',
        name: 'Second', autoProbe: false, silent: true)!;
    await ctrl.switchHost(host.id, awaitConnect: true);
    await waitUntil(() => ctrl.state.activePresetId == 'ptc' && ctrl.state.isDshConnected);
    expect(ctrl.state.isTemporaryChat, isFalse);
    expect(ctrl.state.activePermissionId, 'read-only');
    expect(ctrl.state.activePresetId, 'ptc');
    ctrl.startNewChat();
    expect(await ctrl.sendPrompt('普通任务'), isTrue);
    expect(next.createPayloads.last['permission'], 'read-only');
    expect(next.createPayloads.last['presetId'], 'ptc');
    expect(first.settingsWrites, isEmpty);
    expect(next.settingsWrites, isEmpty);
  });

  test('Temporary Chat transparently recovers on 410 ephemeral_expired, bootId restart, and async working-directory error', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await drainEventLoop();

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // 1. Start Temporary Chat & send Turn 1 (`ephem-live-1`)
    ctrl.startTemporaryChat(announce: false);
    final firstSent = await ctrl.sendPrompt('第一句临时消息');
    expect(firstSent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(container.read(appProvider).pendingOutbox, isEmpty);

    // Finish turn 1 cleanly so sendPrompt is not in streaming queue mode
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'event',
        'seq': 2,
        'channel': 'session:ephem-live-1',
        'type': 'turn.completed',
        'data': {
          'sessionId': 'ephem-live-1',
          'turnId': 't-1',
        },
      }),
    );
    await waitUntil(() => !container.read(appProvider).isStreaming);

    // 2. Expire `ephem-live-1` on the server (HTTP 410) -> sending Turn 2 transparently creates
    //    `ephem-live-2` and delivers the prompt on the very first attempt!
    mockHost.expiredSessionIds.add('ephem-live-1');
    final recovered = await ctrl.sendPrompt('锁屏回来后的第二句');
    expect(recovered, isTrue);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-2');
    expect(mockHost.sentMessageSessionIds, ['ephem-live-1', 'ephem-live-1', 'ephem-live-2']);
    expect(container.read(appProvider).pendingOutbox, isEmpty);

    // 3. Simulate async `working-directory: directory does not exist` error from an older remote server
    //    -> immediately detaches poisoned `ephem-live-2` while preserving Temporary Chat mode!
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'event',
        'seq': 3,
        'channel': 'session:ephem-live-2',
        'type': 'turn.completed',
        'data': {
          'sessionId': 'ephem-live-2',
          'turnId': 't-2',
          'errorMessage':
              '[UNKNOWN] working-directory: directory does not exist: "/tmp/grassbag-ephemeral/ephem-box-2"; the current working directory "/tmp/grassbag-ephemeral/ephem-box-2" is also unavailable',
        },
      }),
    );
    await waitUntil(() => container.read(appProvider).activeSessionId == null);
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    // Sending again immediately spawns clean `ephem-live-3`
    final thirdSent = await ctrl.sendPrompt('自动重置后再发一句');
    expect(thirdSent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-3');

    // 4. Simulate host restart (`bootId` change on WS welcome) -> detaches dead `ephem-live-3`
    mockHost.currentBootId = 'boot-ephem-restarted-2';
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'welcome',
        'v': 1,
        'bootId': mockHost.currentBootId,
        'serverSeq': 1,
        'replayed': 0,
        'gap': false,
      }),
    );
    await waitUntil(() => container.read(appProvider).activeSessionId == null);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
  });

  test('Temporary Chat supports goals, prefix approvals, verified attachments, and zero-trace cleanup', () async {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    final mockHost = _MockEphemeralHost()
      ..advertiseAttachmentCleanup = true
      ..retainOnReload = true;
    await mockHost.start();
    final container = ProviderContainer();
    addTearDown(() async {
      container.dispose();
      await mockHost.stop();
    });

    final ctrl = container.read(appProvider.notifier);
    await drainEventLoop();
    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'TempFullParityHost',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // 1. Draft goal + verified attachment before first turn in Temporary Chat
    ctrl.startTemporaryChat(announce: false);
    expect(await ctrl.addGoal('完成临时重构验证', '全部测试通过且无残留'), isNull);
    expect(container.read(appProvider).goals.single.isDraft, isTrue);

    ctrl.addPendingAttachment(
      ComposerAttachment(
        id: 'att-verified-file',
        name: 'secret_notes.txt',
        mimeType: 'text/plain',
        sizeBytes: 5,
        bytes: Uint8List.fromList(utf8.encode('hello')),
      ),
    );
    ctrl.addPendingAttachment(
      ComposerAttachment(
        id: 'att-verified-img',
        name: 'secret_diagram.png',
        mimeType: 'image/png',
        sizeBytes: 4,
        bytes: Uint8List.fromList([137, 80, 78, 71]),
      ),
    );
    expect(await ctrl.sendPrompt('带附件与长期目标的临时提问'), isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(mockHost.uploadedFiles, hasLength(1));
    expect(mockHost.uploadedFiles.single['filename'], 'secret_notes.txt');
    expect(mockHost.messageAttachments, hasLength(2));
    await waitUntil(() => container.read(appProvider).goals.any((g) => !g.isDraft));
    expect(container.read(appProvider).goals.single.title, '完成临时重构验证');

    // 2. Session-scoped command prefix approval works in Temporary Chat
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'event',
        'seq': 10,
        'channel': 'host',
        'type': 'interaction.requested',
        'data': {
          'sessionId': 'ephem-live-1',
          'id': 'ia-prefix-1',
          'kind': 'approval',
          'payload': {
            'tool': 'bash',
            'command': 'pytest tests/unit',
          },
        },
      }),
    );
    await waitUntil(() => container.read(appProvider).pendingApprovalInteractionId == 'ia-prefix-1');
    expect(await ctrl.approveWithCommandPrefix('pytest tests/unit'), isTrue);
    expect(container.read(appProvider).sessionAllowedCommandPrefixes, contains('pytest tests/unit'));

    // 3. Exit Temporary Chat -> goals, prefix allowlist, turns, and remote ephemeral session are wiped
    ctrl.exitTemporaryChat(silent: true);
    await waitUntil(() => mockHost.deletedEphemeralIds.contains('ephem-live-1'));
    final after = container.read(appProvider);
    expect(after.isTemporaryChat, isFalse);
    expect(after.goals, isEmpty);
    expect(after.sessionAllowedCommandPrefixes, isEmpty);
    expect(mockHost.deletedEphemeralIds, contains('ephem-live-1'));

    final prefs = await SharedPreferences.getInstance();
    final joinedPrefs = prefs.getKeys().map(prefs.get).join('\n');
    expect(joinedPrefs, isNot(contains('完成临时重构验证')));
    expect(joinedPrefs, isNot(contains('secret_diagram.png')));
    expect(joinedPrefs, isNot(contains('ephem-live-1')));
  });

  testWidgets('TerminalPage isolates Temporary Chat sandbox and deletes standalone ephemeral session on exit',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    final mockHost = _MockEphemeralHost()..retainOnReload = true;
    late ProviderContainer container;
    late GrassBagController ctrl;
    await tester.runAsync(() async {
      await mockHost.start();
      container = ProviderContainer();
      ctrl = container.read(appProvider.notifier);
      await drainEventLoop();
      final addedHost = ctrl.addRemoteHost(
        'http://127.0.0.1:${mockHost.port}/?token=test-tok',
        name: 'TermSandboxHost',
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(addedHost.id, awaitConnect: true);
      await waitUntil(
        () => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'),
      );
      // Enter Temporary Chat WITHOUT sending a message yet (`activeSessionId == null`)
      ctrl.startTemporaryChat(announce: false);
    });

    await tester.runAsync(() async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: const TerminalPage(),
          ),
        ),
      );
      await waitUntil(() => mockHost.terminalCreateRequests.isNotEmpty);
    });
    await tester.pump();

    // Must NOT attach to ordinary `sess-saved-1` or `/Users/test/grassbag`; must allocate isolated `ephem-live-1`!
    expect(mockHost.createPayloads.single['ephemeral'], isTrue);
    expect(mockHost.createPayloads.single['cwd'], isNull);
    expect(mockHost.terminalCreateRequests.single['sessionId'], 'ephem-live-1');
    expect(mockHost.terminalCreateRequests.single['cwd'], '/tmp/grassbag-ephemeral/ephem-box-1');

    // Exiting Temporary Chat immediately closes the PTY and deletes standalone `ephem-live-1`!
    await tester.runAsync(() async {
      ctrl.exitTemporaryChat(silent: true);
      await waitUntil(
        () =>
            mockHost.deletedEphemeralIds.contains('ephem-live-1') &&
            mockHost.terminalCreateRequests.length >= 2,
      );
    });
    await tester.pump();

    expect(mockHost.closedTerminalIds, contains('pty-1'));
    expect(mockHost.deletedEphemeralIds, contains('ephem-live-1'));

    await tester.runAsync(() async {
      await tester.pumpWidget(const SizedBox.shrink());
    });
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() async {
      container.dispose();
      await mockHost.stop();
    });
  });

  Future<GrassBagController> openProbeModelSheet(
    WidgetTester tester,
    _MockEphemeralHost host,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    final ctrl = (await tester.runAsync(() async {
      final c = await connectTemporary(host, provided: container);
      return c;
    }))!;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await finishStage2HydrationIfConnected(tester, ctrl);
    seedNextTurnCatalog(ctrl);
    await pumpAsyncFrames(tester, count: 6);
    expect(ctrl.state.chatScope.temporary, isTrue);
    final modelPill =
        find.byKey(const ValueKey('composer-model-pill')).hitTestable();
    expect(modelPill, findsOneWidget);
    await tester.tap(modelPill);
    await pumpAsyncFrames(tester, count: 6);
    expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
    final next = find.text('Next').hitTestable();
    if (next.evaluate().isEmpty) {
      final group = find.text('DeepSeek').hitTestable();
      if (group.evaluate().isNotEmpty) {
        await tester.tap(group.first);
        await pumpAsyncFrames(tester);
      }
    }
    expect(next, findsOneWidget);
    return ctrl;
  }

  testWidgets('model sheet scope: retired temporary row cannot write regular defaults; fresh ordinary row can',
      (tester) async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'synthetic ordinary history'
      ..stableModelDefault = true
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true;
    final ctrl = await openProbeModelSheet(tester, host);
    try {
      final origin = ctrl.state.chatScope;
      expect(host.explicitGlobalModel?['model'], 'deepseek-chat');
      final initialWrites = host.settingsWrites.length;
      ctrl.exitTemporaryChat(silent: true);
      await pumpAsyncFrames(tester, count: 6);
      expect(ctrl.state.chatScope, isNot(origin));
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.activeSessionId, isNull);
      expect(ctrl.state.nextChatControls, isNull);
      expect(host.settingsWrites.length, initialWrites);
      // Real screen coordinates on the still-present old sheet, not re-opening it.
      expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
      final staleRow = find.text('Next').hitTestable();
      expect(staleRow, findsOneWidget);
      await tester.tap(staleRow);
      await pumpAsyncFrames(tester, count: 10);
      expect(host.settingsWrites.length, initialWrites);
      expect(host.explicitGlobalModel?['model'], 'deepseek-chat');
      expect(ctrl.state.activeModelId, 'deepseek-chat');
      expect(ctrl.state.isTemporaryChat, isFalse);

      // A newly opened ordinary picker still intentionally changes its default.
      Navigator.of(tester.element(find.text('模型与思考深度').hitTestable())).pop();
      await pumpAsyncFrames(tester, count: 6);
      final ordinaryPill =
          find.byKey(const ValueKey('composer-model-pill')).hitTestable();
      await tester.tap(ordinaryPill);
      await pumpAsyncFrames(tester, count: 6);
      expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Next').hitTestable());
      await pumpUntilCondition(tester,
          () => host.explicitGlobalModel?['model'] == 'fixture-next');
      expect(host.settingsWrites.skip(initialWrites).map((w) => w['ns']),
          ['agent-default-model']);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('model sheet scope: retired temporary effort cannot stage the next ordinary turn',
      (tester) async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'synthetic ordinary history'
      ..stableModelDefault = true
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true;
    final ctrl = await openProbeModelSheet(tester, host);
    try {
      final origin = ctrl.state.chatScope;
      final initialWrites = host.settingsWrites.length;
      await tester.tap(find.text('Next').hitTestable());
      await pumpAsyncFrames(tester, count: 5);
      expect(ctrl.state.selectedModelId, 'fixture-next');
      expect(ctrl.state.selectedModelEffortId, 'low');
      expect(host.settingsWrites.length, initialWrites); // valid temporary control
      final high = find.text('高').hitTestable();
      expect(high, findsOneWidget); // reasoning selection kept this sheet open
      await tester.runAsync(() async {
        ctrl.exitTemporaryChat(silent: true);
        ctrl.selectSession(host.ordinarySessionId);
        await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
        expect(await ctrl.sendPrompt('fixture ordinary busy turn'), isTrue);
      });
      // Deliberately no frame between the scope replacement and pointer tap.
      expect(ctrl.state.chatScope, isNot(origin));
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.activeSessionId, host.ordinarySessionId);
      expect(ctrl.state.isStreaming, isTrue);
      expect(ctrl.state.nextChatControls, isNull);
      expect(high, findsOneWidget);
      expect(host.turnControlTrace, ['send:fixture ordinary busy turn']);
      await tester.tap(high);
      expect(ctrl.state.nextChatControls, isNull);
      expect(ctrl.state.selectedModelEffortId, isNot('high'));
      expect(host.settingsWrites.length, initialWrites);
      expect(host.turnControlTrace, ['send:fixture ordinary busy turn']);
      // As in the existing fake-host next-turn tests, move the synthetic
      // ordinary turn to idle, then check the actual outgoing order.
      await tester.runAsync(() async {
        ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
        expect(await ctrl.sendPrompt('fixture next ordinary turn'), isTrue);
      });
      expect(host.turnControlTrace, [
        'send:fixture ordinary busy turn',
        'send:fixture next ordinary turn',
      ]);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('model sheet scope: live temporary model and effort remain usable',
      (tester) async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'synthetic ordinary history'
      ..stableModelDefault = true
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true;
    final ctrl = await openProbeModelSheet(tester, host);
    try {
      final origin = ctrl.state.chatScope;
      final initialWrites = host.settingsWrites.length;
      await tester.tap(find.text('Next').hitTestable());
      await pumpAsyncFrames(tester, count: 5);
      expect(ctrl.state.selectedModelId, 'fixture-next');
      expect(ctrl.state.selectedModelEffortId, 'low');
      final high = find.text('高').hitTestable();
      expect(high, findsOneWidget);
      await tester.tap(high);
      await pumpAsyncFrames(tester);
      expect(ctrl.state.chatScope, origin);
      expect(ctrl.state.selectedModelId, 'fixture-next');
      expect(ctrl.state.selectedModelEffortId, 'high');
      expect(host.settingsWrites.length, initialWrites);
      expect(host.turnControlTrace, isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('model sheet scope: replaced temporary draft generation retires old row',
      (tester) async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'synthetic ordinary history'
      ..stableModelDefault = true
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true;
    final ctrl = await openProbeModelSheet(tester, host);
    try {
      final origin = ctrl.state.chatScope;
      final initialWrites = host.settingsWrites.length;
      ctrl.exitTemporaryChat(silent: true);
      ctrl.startTemporaryChat(announce: false);
      await pumpAsyncFrames(tester, count: 6);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.state.chatScope.session, origin.session);
      expect(ctrl.state.chatScope, isNot(origin));
      expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Next').hitTestable());
      await pumpAsyncFrames(tester, count: 6);
      expect(ctrl.state.selectedModelId, 'deepseek-chat');
      expect(ctrl.state.temporarySessionModel, isNull);
      expect(host.settingsWrites.length, initialWrites);
      expect(host.turnControlTrace, isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('model sheet scope: same-client websocket reconnect retires old sheet, new sheet works',
      (tester) async {
    final host = _MockEphemeralHost()
      ..ordinaryHistory = 'synthetic ordinary history'
      ..stableModelDefault = true
      ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
      ..advertiseSessionModel = true;
    final ctrl = await openProbeModelSheet(tester, host);
    try {
      final scope = ctrl.state.chatScope;
      final client = ctrl.liveClient!;
      final welcome = client.stream.lastWelcome!;
      final socket = host.activeWs!;
      final writesBefore = host.settingsWrites.length;
      final modelBefore = ctrl.state.selectedModelId;
      expect(scope.temporary, isTrue);
      expect(scope.session, isNull);
      expect(client.stream.phase, ConnectionPhase.connected);
      expect(ctrl.state.temporarySessionModel, isNull);

      // Replace the network transport under the same Dart client with the
      // existing fake server protocol and an unchanged boot ID.
      await tester.runAsync(() async {
        unawaited(socket.close(WebSocketStatus.goingAway, 'fixture-only reconnect'));
      });
      await pumpUntilCondition(tester, () =>
          host.activeWs != null &&
          !identical(host.activeWs, socket) &&
          client.stream.phase == ConnectionPhase.connected &&
          client.stream.lastWelcome != null &&
          !identical(client.stream.lastWelcome, welcome));
      await pumpAsyncFrames(tester, count: 6);
      expect(identical(ctrl.liveClient, client), isTrue);
      expect(client.stream.lastWelcome?.bootId, welcome.bootId);
      expect(ctrl.state.chatScope, scope);
      expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
      final stale = find.text('Next').hitTestable();
      expect(stale, findsOneWidget);
      await tester.tap(stale);
      await pumpAsyncFrames(tester);
      expect(ctrl.state.selectedModelId, modelBefore);
      expect(ctrl.state.temporarySessionModel, isNull);
      expect(host.settingsWrites.length, writesBefore);
      expect(host.turnControlTrace, isEmpty);

      Navigator.of(tester.element(find.text('模型与思考深度').hitTestable())).pop();
      await pumpAsyncFrames(tester, count: 6);
      await tester.tap(find.byKey(const ValueKey('composer-model-pill')).hitTestable());
      await pumpAsyncFrames(tester, count: 6);
      expect(find.text('模型与思考深度').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Next').hitTestable());
      await pumpAsyncFrames(tester, count: 5);
      expect(ctrl.state.selectedModelId, 'fixture-next');
      final high = find.text('高').hitTestable();
      expect(high, findsOneWidget);
      await tester.tap(high);
      await pumpAsyncFrames(tester);
      expect(ctrl.state.selectedModelEffortId, 'high');
      expect(host.settingsWrites.length, writesBefore);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final scenario in [
    'retired-private',
    'current-private-rollback',
    'current-private-mid-rollback',
    'private-mid-rollback-selection-superseded',
    'private-mid-rollback-owner-replaced',
    'private-rollback-model-refused',
    'private-rollback-selection-superseded',
    'current-ordinary',
  ]) {
    testWidgets('model sheet scope: real model retry menu $scenario',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final host = _MockEphemeralHost()
        ..ordinaryHistory = 'synthetic ordinary history'
        ..stableModelDefault = true
        ..explicitGlobalModel = {'provider': 'deepseek', 'model': 'deepseek-chat'}
        ..advertiseSessionModel = true
        ..retainOnReload = true
        ..advertiseAttachmentCleanup = true
        ..holdAttachment = Completer<void>();
      addTearDown(() {
        if (!host.holdAttachment!.isCompleted) host.holdAttachment!.complete();
      });
      final container = ProviderContainer();
      final ordinary = scenario == 'current-ordinary';
      final duringFork = scenario == 'private-mid-rollback-selection-superseded';
      final ownerReplaced = scenario == 'private-mid-rollback-owner-replaced';
      final holdFork = duringFork || ownerReplaced;
      final mid = scenario == 'current-private-mid-rollback' || holdFork;
      final editor = duringFork ? GrassBagComposerTextController() : null;
      final focus = duringFork ? FocusNode() : null;
      if (duringFork) {
        addTearDown(() {
          editor!.dispose();
          focus!.dispose();
        });
      }
      if (holdFork) {
        final gate = host.holdTemporaryRetryFork = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
      }
      final refused = scenario == 'private-rollback-model-refused';
      final superseded = scenario == 'private-rollback-selection-superseded';
      final rollback = scenario == 'current-private-rollback' || mid || refused || superseded;
      const marker = 'synthetic model retry marker';
      final turn = NormalizedTurn(
        turnId: mid
            ? 'fixture-remote-retry-turn'
            : rollback
                ? 'fixture-remote-turn-zero'
                : 'client-turn-fixture-retry',
        status: 'error',
        errorMessage: 'synthetic unclassified failure',
        userMessage: const NormalizedUserMessage(
          id: 'fixture-retry-message',
          text: marker,
          attachments: [
            {'attachmentId': 'synthetic', 'mimeType': 'application/octet-stream', 'size': 1, 'name': 'synthetic.bin'}
          ],
        ),
      );
      final ctrl = (await tester.runAsync(() async {
        final c = ordinary
            ? await connectOrdinary(host, provided: container)
            : await connectTemporary(host, provided: container);
        seedNextTurnCatalog(c);
        if (!ordinary) {
          expect(await c.sendPrompt('synthetic temporary seed'), isTrue);
          c.state = c.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
        }
        if (mid) {
          // Use the real history sync to populate both provider state and reducer.
          const earlier = NormalizedTurn(
            turnId: 'fixture-prefix-turn',
            status: 'completed',
            seqEnd: 11,
            userMessage: NormalizedUserMessage(id: 'fixture-prefix-user', text: 'fixture first'),
          );
          host
            ..allowTemporaryRetryFork = true
            ..historyOverride = [earlier.toJson(), turn.toJson()];
          await c.retryLoadActiveSession();
          expect(c.state.turns.take(2).map((t) => t.turnId), [earlier.turnId, turn.turnId]);
        } else if (rollback) {
          // A server Turn 0 uses the real private in-place rollback route.
          c.state = c.state.copyWith(turns: [turn]);
        }
        return c;
      }))!;
      try {
        final openingSid = ctrl.state.activeSessionId!;
        final sendsBefore = List<String>.of(host.sentMessageSessionIds);
        final settingsBefore = host.settingsWrites.length;
        final controlTraceBefore = host.turnControlTrace.length;
        final createsBefore = host.createPayloads.length;
        await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                .toMaterialTheme(),
            home: Scaffold(body: Column(
              children: [
                Expanded(child: SingleChildScrollView(
                  child: TurnView(turn: turn, isLastTurn: true, onOpenTerminal: () {}),
                )),
                if (duringFork)
                  ChatComposerDock(controller: editor!, focusNode: focus!, onOpenTerminal: () {}),
              ],
            )),
          ),
        ));
        await finishStage2HydrationIfConnected(tester, ctrl);
        seedNextTurnCatalog(ctrl);
        ctrl.state = ctrl.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
        await pumpAsyncFrames(tester, count: 6);
        expect(ctrl.state.activeSessionId, openingSid);
        final retryMenu = find.text('换模型重试').hitTestable();
        expect(retryMenu, findsOneWidget);
        await tester.tap(retryMenu);
        await pumpAsyncFrames(tester, count: 6);
        expect(find.text('换模型并重试').hitTestable(), findsOneWidget);
        final next = find.text('Next').hitTestable();
        if (next.evaluate().isEmpty) {
          final group = find.text('DeepSeek').hitTestable();
          if (group.evaluate().isNotEmpty) {
            await tester.tap(group.first);
            await pumpAsyncFrames(tester);
          }
        }
        expect(next, findsOneWidget);
        await tester.tap(next);
        await pumpAsyncFrames(tester, count: 5);
        await pumpUntilCondition(tester, () => host.attachmentReads.contains(openingSid),
            reason: 'real model retry menu must reach the held attachment request');
        expect(host.sentMessageSessionIds, sendsBefore);
        if (rollback) {
          expect(ctrl.state.selectedModelId, 'fixture-next');
          expect(ctrl.state.nextChatControls?.model?.id, 'fixture-next');
          expect(host.settingsWrites.length, settingsBefore);
          if (mid) {
            // These are unrelated pending controls from the old scope, not
            // values this model choice is authorized to migrate.
            final before = ctrl.state.nextChatControls!;
            ctrl.state = ctrl.state.copyWith(deferredChatControls: (
              scope: before.scope,
              model: before.model,
              permission: 'read-only',
              plan: true,
            ));
          }
          if (refused) host.failModelReceipt = true;
          if (superseded) {
            // Even a later selection sequence ending at the same value is
            // not the original retry's selection.
            final selected = ctrl.state.nextChatControls?.model;
            await tester.runAsync(() async {
              await ctrl.setReasoningEffort('high');
              await ctrl.setReasoningEffort('low');
            });
            expect(ctrl.state.nextChatControls?.model, selected);
          }
        }
        if (scenario == 'retired-private') {
          await tester.runAsync(() async {
            ctrl.exitTemporaryChat(silent: true);
            ctrl.selectSession(host.ordinarySessionId);
            await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
          });
          expect(ctrl.state.activeSessionId, host.ordinarySessionId);
          expect(ctrl.state.isTemporaryChat, isFalse);
        }
        await tester.runAsync(() async {
          host.holdAttachment!.complete();
          await drainEventLoop(turns: 12);
        });
        ChatSessionScope? newOwnerScope;
        if (holdFork) {
          await pumpUntilCondition(tester, () => host.temporaryRetryForks.isNotEmpty,
              reason: 'remote rollback must already be awaiting its result');
          if (duringFork) {
            final modelPill = find.byKey(const ValueKey('composer-model-pill')).hitTestable();
            expect(modelPill, findsOneWidget);
            await tester.tap(modelPill);
            await pumpAsyncFrames(tester, count: 6);
            final high = find.text('高').hitTestable();
            expect(high, findsOneWidget);
            await tester.tap(high);
            await pumpAsyncFrames(tester, count: 5);
            expect(ctrl.state.selectedModelEffortId, 'high');
          } else {
            await tester.runAsync(() async {
              ctrl.exitTemporaryChat(silent: true);
              ctrl.startTemporaryChat(announce: false);
              expect(await ctrl.setModel('Base', 'Base', provider: 'deepseek', modelId: 'deepseek-chat'), isTrue);
              newOwnerScope = ctrl.state.chatScope;
            });
          }
          await tester.runAsync(() async => host.holdTemporaryRetryFork!.complete());
          await pumpUntilCondition(tester, () => host.completedTemporaryRetryForks.isNotEmpty);
          if (duringFork) {
            await pumpUntilCondition(tester, () =>
                ctrl.state.isTemporaryChat && ctrl.state.activeSessionId == host.completedTemporaryRetryForks.single,
                reason: 'already accepted private rollback must still adopt its own replacement');
          }
        }
        if (scenario == 'retired-private' || refused || superseded || holdFork) {
          if (refused) {
            await pumpUntilCondition(tester, () =>
                host.deletedEphemeralIds.where((id) => id != openingSid).isNotEmpty,
                reason: 'the rejected model receipt must retire the new temporary lease');
            expect(host.createPayloads.length, createsBefore + 1);
            expect(host.turnControlTrace.skip(controlTraceBefore), ['temp:fixture-next:low']);
          }
          await pumpAsyncFrames(tester, count: 12);
          expect(host.sentMessageSessionIds, sendsBefore);
          expect(host.lastPrompt, isNot(marker));
          expect(host.uploadedFiles, isEmpty);
          if (superseded || duringFork) {
            if (duringFork) {
              expect(ctrl.state.activeSessionId, startsWith('ephem-live-'));
              final queued = ctrl.state.nextChatControls;
              expect(queued?.scope, ctrl.state.chatScope);
              expect(queued?.model?.id, 'fixture-next');
              expect(queued?.model?.effortId, 'high');
              expect(queued?.permission, isNull);
              expect(queued?.plan, isNull);
            } else {
              expect(ctrl.state.activeSessionId, openingSid);
            }
            expect(host.createPayloads.length, createsBefore);
            expect(host.turnControlTrace.skip(controlTraceBefore), isEmpty);
          }
          if (ownerReplaced) {
            expect(newOwnerScope, isNotNull);
            expect(ctrl.state.chatScope, newOwnerScope);
            expect(ctrl.state.activeSessionId, isNull);
            expect(ctrl.state.selectedModelId, 'deepseek-chat');
            expect(host.turnControlTrace.skip(controlTraceBefore), isEmpty);
          }
          expect(host.settingsWrites.length, settingsBefore);
          if (duringFork) {
            // The kept choice is a draft, not permission to replay the old
            // message. The real composer can commit it only on a fresh send.
            final modelTitle = find.text('模型与思考深度').hitTestable();
            if (modelTitle.evaluate().isNotEmpty) {
              Navigator.of(tester.element(modelTitle)).pop();
              await pumpAsyncFrames(tester, count: 6);
            }
            const followup = 'synthetic explicit follow-up';
            final input = find.descendant(
              of: find.byType(ChatComposerDock), matching: find.byType(EditableText),
            );
            expect(input, findsOneWidget);
            await tester.enterText(input, followup);
            await pumpAsyncFrames(tester);
            final send = find.byKey(const ValueKey('composer-action-btn')).hitTestable();
            expect(send, findsOneWidget);
            await tester.tap(send);
            await pumpUntilCondition(tester, () => host.lastPrompt == followup);
            expect(host.sentMessageSessionIds, [...sendsBefore, ctrl.state.activeSessionId]);
            expect(host.turnControlTrace.skip(controlTraceBefore), [
              'temp:fixture-next:high', 'send:$followup',
            ]);
            expect(host.receivedModels.last, 'fixture-next');
            expect(host.settingsWrites.length, settingsBefore);
            expect(host.uploadedFiles, isEmpty);
          }
        } else {
          await pumpUntilCondition(tester, () => host.lastPrompt == marker);
          expect(host.sentMessageSessionIds, hasLength(sendsBefore.length + 1));
          expect(host.uploadedFiles, isNotEmpty);
          if (rollback) {
            expect(ctrl.state.isTemporaryChat, isTrue);
            expect(host.sentMessageSessionIds.last, startsWith('ephem-live-'));
            expect(host.sentMessageSessionIds.last, isNot(openingSid));
            final replacementSid = host.sentMessageSessionIds.last;
            final trace = host.turnControlTrace.skip(controlTraceBefore).toList();
            debugPrint('D03_MODEL_ASSAY receipt=${host.temporaryModels[replacementSid]} '
                'dispatched=${host.receivedModels.last} trace=$trace '
                'externalDefault=${host.explicitGlobalModel?['model']} '
                'settingsWrites=${host.settingsWrites.length - settingsBefore}');
            expect(host.explicitGlobalModel?['model'], 'deepseek-chat');
            expect(host.settingsWrites.length, settingsBefore);
            expect(host.createPayloads.last['model'], isNull);
            if (mid) {
              expect(host.createPayloads.length, createsBefore);
              final (requestedSid, forkRequest) = host.temporaryRetryForks.single;
              expect(requestedSid, openingSid);
              expect(forkRequest, {
                'turnId': 'fixture-prefix-turn',
                'atSeq': 11,
                'replaceEphemeral': true,
              });
            } else {
              expect(host.createPayloads.length, createsBefore + 1);
              expect(host.temporaryRetryForks, isEmpty);
            }
            expect(host.temporaryModels[replacementSid], 'fixture-next');
            expect(host.receivedModels.last, 'fixture-next');
            expect(trace, ['temp:fixture-next:low', 'send:$marker']);
          } else {
            expect(ctrl.state.isTemporaryChat, isFalse);
            expect(host.sentMessageSessionIds.last, host.ordinarySessionId);
          }
        }
      } finally {
        if (!host.holdAttachment!.isCompleted) host.holdAttachment!.complete();
        ctrl.startNewChat();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final scenario in [
    'warm-explicit-exit',
    'cold-accepted-before-exit',
    'warm-window-detach',
    'replacement-private-generation',
    'ordinary-owner-preserved',
    'late-failed-receipt-after-ordinary-start',
    'same-turn-id-across-scopes',
    'same-turn-restart',
    'native-stop-failure',
    'stale-temporary-view',
  ]) {
    testWidgets('D03 synthetic TTS ownership: $scenario', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final native = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('dev.grassbag/native');
      final calls = <String>[];
      final temporaryAttempts = <String>[];
      final ordinaryAttempts = <String>[];
      String? pending;
      String? playing;
      var stops = 0;
      final cold = scenario == 'cold-accepted-before-exit';
      final ordinaryOwner = scenario == 'ordinary-owner-preserved';
      final lateFailure = scenario == 'late-failed-receipt-after-ordinary-start';
      final repeatAcrossScopes = scenario == 'same-turn-id-across-scopes';
      final stopFails = scenario == 'native-stop-failure';
      final delayedAck = Completer<bool>();
      const temporaryText = 'Synthetic private TTS fixture.';
      const ordinaryText = 'Synthetic ordinary TTS fixture.';
      const temporaryTurn = 'tts-fixture-temporary-turn';
      final ordinaryTurn = repeatAcrossScopes ? temporaryTurn : 'tts-fixture-ordinary-turn';
      native.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'tts.speak':
            final arguments = Map<String, dynamic>.from(call.arguments as Map);
            final id = arguments['utteranceId'] as String;
            final spoken = arguments['text'];
            expect([temporaryText, ordinaryText], contains(spoken));
            final temp = spoken == temporaryText;
            (temp ? temporaryAttempts : ordinaryAttempts).add(id);
            calls.add(temp ? 'speak:temporary' : 'speak:ordinary');
            if (temp && lateFailure) return delayedAck.future;
            if (temp && cold) {
              // Android can acknowledge before TextToSpeech initialization.
              // The stop method clears this pending request before it starts.
              pending = id;
            } else {
              playing = id;
            }
            return true;
          case 'tts.stop':
            stops++;
            calls.add('stop');
            if (stopFails) throw PlatformException(code: 'synthetic_stop_failed');
            pending = null;
            playing = null;
            return true;
          case 'ephemeral.clearTempFiles':
            return true; // No device, paths, files or cleanup.
          default:
            return null;
        }
      });
      addTearDown(() {
        if (!delayedAck.isCompleted) delayedAck.complete(false);
        native.setMockMethodCallHandler(channel, null);
      });
      Future<void> event(String state, String utteranceId) async {
        await native.handlePlatformMessage(
          'dev.grassbag/native_events',
          const StandardMethodCodec().encodeSuccessEnvelope({
            'type': 'tts.state',
            'data': {'state': state, 'utteranceId': utteranceId},
          }),
          null,
        );
        await pumpAsyncFrames(tester, count: 4);
      }

      final host = _MockEphemeralHost()
        ..retainOnReload = true
        ..ordinaryHistory = 'Synthetic ordinary history.';
      final container = ProviderContainer();
      final ctrl = (await tester.runAsync(() async {
        final c = ordinaryOwner
            ? await connectOrdinary(host, provided: container)
            : await connectTemporary(host, provided: container);
        if (!ordinaryOwner) {
          expect(await c.sendPrompt('Synthetic local host fixture.'), isTrue);
          c.state = c.state.copyWith(isStreaming: false, sendStage: SendStage.idle);
        }
        return c;
      }))!;
      try {
        if (ordinaryOwner) {
          await tester.runAsync(() async {
            await ctrl.toggleSpeakTurn(ordinaryTurn, ordinaryText);
            expect(playing, ordinaryAttempts.single);
            ctrl.startTemporaryChat(announce: false);
            expect(await ctrl.sendPrompt('Synthetic chat without TTS.'), isTrue);
            ctrl.exitTemporaryChat(silent: true);
            await drainEventLoop(turns: 8);
          });
          expect(stops, 0);
          expect(playing, ordinaryAttempts.single);
          expect(ctrl.state.activeTtsTurnId, ordinaryTurn);
          await tester.runAsync(() async {
            ctrl.selectSession(host.ordinarySessionId);
            await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
          });
          final ordinaryReply = NormalizedTurn(
            turnId: ordinaryTurn,
            status: 'completed',
            userMessage: const NormalizedUserMessage(id: 'tts-ordinary-user', text: 'Synthetic prompt.'),
            assistantText: ordinaryText,
          );
          await tester.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                  .toMaterialTheme(),
              home: Scaffold(body: SingleChildScrollView(
                child: TurnView(turn: ordinaryReply, isLastTurn: true, onOpenTerminal: _ttsFixtureNoop),
              )),
            ),
          ));
          final stop = find.byTooltip('停止朗读').hitTestable();
          await pumpUntilCondition(tester, () => stop.evaluate().isNotEmpty,
              reason: 'return to the original ordinary reply and keep its stop control');
          await tester.tap(stop);
          await pumpUntilCondition(tester, () => stops == 1);
          expect(calls, ['speak:ordinary', 'stop']);
          expect(playing, isNull);
        } else {
          const turn = NormalizedTurn(
            turnId: temporaryTurn,
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'tts-fixture-prompt', text: 'Synthetic prompt.'),
            assistantText: temporaryText,
          );
          await tester.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                  .toMaterialTheme(),
              home: Scaffold(body: Consumer(builder: (_, ref, __) {
                if (!ref.watch(appProvider.select((s) => s.isTemporaryChat))) {
                  return const Text('Synthetic ordinary stage');
                }
                return const SingleChildScrollView(
                  child: TurnView(turn: turn, isLastTurn: true, onOpenTerminal: _ttsFixtureNoop),
                );
              })),
            ),
          ));
          await finishStage2HydrationIfConnected(tester, ctrl);
          final read = find.byTooltip('朗读回复').hitTestable();
          await pumpUntilCondition(tester, () => read.evaluate().isNotEmpty,
              reason: 'render real completed-reply read control');
          if (scenario == 'stale-temporary-view') {
            ctrl.exitTemporaryChat(silent: true);
            // The retired widget can still receive a tap before the next frame.
            expect(read, findsOneWidget);
            await tester.tap(read);
            await pumpAsyncFrames(tester);
            expect(calls, isEmpty);
            expect(ctrl.state.activeTtsTurnId, isNull);
            return;
          }
          await tester.tap(read);
          await pumpUntilCondition(tester, () => calls.isNotEmpty);
          expect(calls, ['speak:temporary']);
          final oldId = temporaryAttempts.single;
          if (cold) {
            expect(pending, oldId);
            expect(playing, isNull);
          } else if (!lateFailure) {
            expect(playing, oldId);
          }
          expect(ctrl.state.activeTtsTurnId, temporaryTurn);
          if (scenario == 'same-turn-restart') {
            final stop = find.byTooltip('停止朗读').hitTestable();
            await pumpUntilCondition(tester, () => stop.evaluate().isNotEmpty);
            await tester.tap(stop);
            await pumpUntilCondition(tester, () => stops == 1 && read.evaluate().isNotEmpty);
            await tester.tap(read);
            await pumpUntilCondition(tester, () => temporaryAttempts.length == 2);
            final newId = temporaryAttempts.last;
            await event('done', oldId);
            expect(ctrl.state.activeTtsTurnId, temporaryTurn);
            expect(playing, newId);
            expect(newId, isNot(oldId));
            await event('done', newId);
            expect(ctrl.state.activeTtsTurnId, isNull);
            expect(ctrl.state.isTtsSpeaking, isFalse);
            expect(stops, 1);
            return;
          }
          if (scenario == 'warm-window-detach') {
            ctrl.handleAppDetached();
          } else if (scenario == 'replacement-private-generation') {
            final original = ctrl.state.chatScope;
            ctrl.startTemporaryChat(announce: false);
            expect(ctrl.state.chatScope, isNot(original));
          } else {
            ctrl.exitTemporaryChat(silent: true);
          }
          await pumpAsyncFrames(tester, count: 10);
          final changingGeneration = scenario == 'replacement-private-generation';
          expect(ctrl.state.isTemporaryChat, changingGeneration);
          if (!changingGeneration) expect(find.byTooltip('朗读回复'), findsNothing);
          if (lateFailure || repeatAcrossScopes || stopFails) {
            if (stopFails) {
              // A rejected native stop cannot certify physical silence. It
              // must still retire App state and must not schedule a retry.
              expect(stops, 1);
              expect(playing, oldId);
              expect(ctrl.state.activeTtsTurnId, isNull);
              await event('speaking', oldId);
              expect(ctrl.state.isTtsSpeaking, isFalse);
            }
            await tester.runAsync(() async {
              ctrl.selectSession(host.ordinarySessionId);
              await waitUntil(() => !ctrl.state.loadingSession && ctrl.state.turns.isNotEmpty);
              await ctrl.toggleSpeakTurn(ordinaryTurn, ordinaryText);
            });
            final newId = ordinaryAttempts.single;
            expect(playing, newId);
            expect(ctrl.state.activeTtsTurnId, ordinaryTurn);
            if (lateFailure) {
              delayedAck.complete(false);
              await pumpAsyncFrames(tester, count: 9);
            } else {
              await event('stopped', oldId);
              await event('done', '');
            }
            debugPrint('D03 TTS: $scenario ordinaryActive=${ctrl.state.activeTtsTurnId == ordinaryTurn}; orderedStop=$stops.');
            expect(ctrl.state.activeTtsTurnId, ordinaryTurn);
            expect(ctrl.state.isTtsSpeaking, isTrue);
            expect(playing, newId);
            expect(newId, isNot(oldId));
            expect(calls, ['speak:temporary', 'stop', 'speak:ordinary']);
            await event('done', '$newId#1/2');
            expect(ctrl.state.isTtsSpeaking, isFalse);
            expect(ctrl.state.activeTtsTurnId, isNull);
          } else {
            if (cold && pending != null) {
              playing = pending; // Initialization finishes after Flutter left.
              pending = null;
            }
            debugPrint('D03 TTS: $scenario stopCount=$stops; ownershipCleared=${ctrl.state.activeTtsTurnId == null}; fakeStartedOrStillPlaying=${playing != null}.');
            expect(stops, 1, reason: 'retired temporary owner must stop the native request');
            expect(playing, isNull);
            expect(ctrl.state.activeTtsTurnId, isNull);
            expect(ctrl.state.isTtsSpeaking, isFalse);
            await event('speaking', oldId);
            expect(ctrl.state.isTtsSpeaking, isFalse);
          }
        }
        expect(host.deletedNormalIds, isEmpty);
      } finally {
        if (!delayedAck.isCompleted) delayedAck.complete(false);
        ctrl.startNewChat();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets(
    'native bridge resetForTest clears _pluginVerified, event stream, and test overrides across Android tests',
    (tester) async {
      final bridge = GrassBagNativeBridge.instance;
      expect(bridge.isPluginVerified, isFalse);
      expect(GrassBagNativeBridge.useWebSecretFallbackForTest, isFalse);

      const channel = MethodChannel('dev.grassbag/native');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'runtime.status') {
          return <String, Object?>{'engineRunning': false, 'initialized': true};
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final streamBefore = bridge.events;
      GrassBagNativeBridge.useWebSecretFallbackForTest = true;
      final status = await tester.runAsync(bridge.getRuntimeStatus);
      expect(status, isNotNull);
      expect(bridge.isPluginVerified, isTrue);

      // Simulate the prior Android test tearing down its channel mock.
      messenger.setMockMethodCallHandler(channel, null);

      bridge.resetForTest();
      expect(bridge.isPluginVerified, isFalse);
      expect(GrassBagNativeBridge.useWebSecretFallbackForTest, isFalse);
      expect(identical(bridge.events, streamBefore), isFalse);

      final logs = <String>[];
      final prevDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      try {
        final saved = await tester.runAsync(
          () => bridge.putSecretStrict('host_token_isolation_regression', 'secret-val'),
        );
        expect(saved, isTrue);
        final loaded = await tester.runAsync(
          () => bridge.getSecret('host_token_isolation_regression'),
        );
        expect(loaded, 'secret-val');

        final registry = GbMiniAppRegistry.instance..resetForTest();
        addTearDown(registry.resetForTest);
        final pkg = chatHandoffProject(false, 'declined');
        await tester.runAsync(() => registry.upsertCustomApp(pkg));
        expect(registry.findById(pkg.id), isNotNull);
      } finally {
        debugPrint = prevDebugPrint;
      }

      expect(
        logs.where((line) => line.contains('[NativeBridge] vault.put failed')),
        isEmpty,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}

void _ttsFixtureNoop() {}
