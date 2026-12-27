import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

import 'mock_hermes_gateway.dart';

void main() {
  group('Suite 6: ETag/304 Caching, 12 Functional Domains & Specialized WebSockets', () {
    late MockHermesGateway gateway;
    late HermesClient client;

    setUp(() async {
      gateway = await MockHermesGateway.start();
      client = HermesClient(endpoint: gateway.endpoint);
      await client.auth.loginWithPasswordNative(
        username: 'alice',
        password: 'secret-pass',
      );
    });

    tearDown(() async {
      await client.dispose();
      await gateway.close();
    });

    test('caches ETag and transparently serves 304 Not Modified for sessions, messages & sidebar', () async {
      final firstSessions = await client.sessions.listSessions();
      expect(firstSessions.fromCache, isFalse);
      expect(firstSessions.etag, '"sessions-v1"');
      expect(firstSessions.data.first.id, 'sess-1');

      final secondSessions = await client.sessions.listSessions();
      expect(secondSessions.fromCache, isTrue);
      expect(secondSessions.data.first.title, 'Remote Hermes Build');

      final firstMsgs = await client.sessions.getMessages('sess-1');
      expect(firstMsgs.fromCache, isFalse);
      expect(firstMsgs.data, hasLength(2));

      final secondMsgs = await client.sessions.getMessages('sess-1');
      expect(secondMsgs.fromCache, isTrue);
      expect(secondMsgs.data.last.content, 'Hi from remote!');

      final sb1 = await client.profiles.getSidebar(background: true);
      final sb2 = await client.profiles.getSidebar(background: true);
      expect(sb1.fromCache, isFalse);
      expect(sb2.fromCache, isTrue);
      expect(gateway.notModifiedCount, 3);
    });

    test('covers Memory, Skills Hub Scan, Cron, Config Schema, .env Reveal, Git Review, Platforms, MCP & Subagents', () async {
      // Domain 3: Memory & Pending Memory
      final mem = await client.memory.getMemory();
      expect(mem.memoryMd, contains('Likes Dart'));
      final pending = await client.memory.listPending();
      expect(pending.single.id, 'pm-1');
      final approved = await client.memory.approvePending('pm-1');
      expect(approved['status'], 'approved');
      final discarded = await client.memory.discardPending('pm-1');
      expect(discarded['status'], 'discarded');

      // Domain 4: Skills & Hub Security Scan
      final skills = await client.skills.listSkills();
      expect(skills.single.name, 'git-review');
      final scan = await client.skills.scanHubSkill('nous/demo-skill');
      expect(scan.verdict, 'caution');
      expect(scan.policy, 'ask');
      expect(scan.findings, hasLength(1));

      // Domain 5: Cron Jobs & Runs
      final jobs = await client.cron.listJobs();
      expect(jobs.single.id, 'cron-1');
      final runs = await client.cron.listJobRuns('cron-1');
      expect(runs.single.status, 'succeeded');

      // Domain 8: MCP Servers
      final mcp = await client.tools.listMcpServers();
      expect(mcp.single.name, 'github');

      // Domain 9: Config Schema & .env Reveal
      final schema = await client.config.getSchema();
      expect(schema.tabs, containsAll(['general', 'models', 'security']));
      final env = await client.config.listEnv();
      expect(env.single.key, 'OPENAI_API_KEY');
      final revealed = await client.config.revealEnv('OPENAI_API_KEY');
      expect(revealed['value'], 'sk-revealed-secret-value');

      // Domain 10: 21 Messaging Platforms
      final platforms = await client.messaging.listPlatforms();
      expect(platforms.map((p) => p.id), containsAll(['telegram', 'discord']));

      // Domain 11: Git Review
      final review = await client.files.getGitReview(cwd: '/workspace/app');
      expect(review['branch'], 'main');

      // Domain 12: Subagents & RPCs (`groups.list`, `subagent.steer`)
      final subagents = await client.ops.listSubagents();
      expect(subagents.single.subagentId, 'sub-1');

      await client.gateway.connect();
      final groups = await client.messaging.listGroupsRpc();
      expect(groups.single.roomId, 'room-1');
      final steer = await client.ops.steerSubagentRpc('sub-1', 'check edge cases');
      expect(steer['ok'], isTrue);
    });

    test('supports multipart file upload and HTTP Range 206 media/file download + streaming', () async {
      final uploadRes = await client.chat.uploadAttachment(
        filename: 'notes.txt',
        bytes: Uint8List.fromList(utf8.encode('hello-upload-bytes')),
        contentType: 'text/plain',
        sessionId: 'sess-1',
      );
      expect(uploadRes['ok'], isTrue);
      expect(uploadRes['is_multipart'], isTrue);
      expect(uploadRes['contains_payload'], isTrue);

      final rangeRes = await client.files.downloadMedia(
        'clip.bin',
        rangeStart: 0,
        rangeEnd: 9,
      );
      expect(rangeRes.statusCode, 206);
      expect(utf8.decode(rangeRes.bytes), '0123456789');

      final streamed = <int>[];
      await for (final chunk in client.files.streamMedia('clip.bin', rangeStart: 10, rangeEnd: 19)) {
        streamed.addAll(chunk);
      }
      expect(utf8.decode(streamed), 'ABCDEFGHIJ');
    });

    test('Host Terminal WS (/api/host-terminal) ALWAYS mints host-terminal ticket and never sends ?token=', () async {
      final term = await client.files.openHostTerminal(
        cwd: '/srv/project',
        sessionId: 'pty-resume-42',
      );
      try {
        final events = <HermesTerminalEvent>[];
        final gotEcho = Completer<void>();
        final gotResize = Completer<void>();
        final sub = term.events.listen((ev) {
          events.add(ev);
          if (ev.type == 'output' && ev.data == 'echo:ls\n' && !gotEcho.isCompleted) {
            gotEcho.complete();
          }
          if (ev.type == 'resized' && !gotResize.isCompleted) {
            gotResize.complete();
          }
        });

        term.sendInput('ls\n');
        term.resize(cols: 120, rows: 40);
        await Future.wait([
          gotEcho.future.timeout(const Duration(seconds: 5)),
          gotResize.future.timeout(const Duration(seconds: 5)),
        ]);
        await sub.cancel();

        // Verify upgrade used `ticket=` and NEVER `token=`
        final termReq = gateway.recordedRequests.firstWhere(
          (r) => r['path'] == '/api/host-terminal',
        );
        final q = termReq['query'] as Map<String, String>;
        expect(q.containsKey('token'), isFalse);
        expect(q['ticket'], startsWith('tkt_host-terminal_'));
        expect(q['session_id'], 'pty-resume-42');
      } finally {
        await term.close();
      }
    });

    test('Audio STT (/api/audio/transcribe-stream) and TTS (/api/audio/speak-stream) stream Int16 PCM', () async {
      // 1. Streaming STT
      final stt = await client.chat.openTranscribeStream();
      try {
        final finalCompleter = Completer<HermesTranscribeEvent>();
        final sub = stt.events.listen((ev) {
          if (ev.isFinal && !finalCompleter.isCompleted) {
            finalCompleter.complete(ev);
          }
        });
        stt.start(sampleRate: 16000, channels: 1);
        stt.sendPcm(Uint8List.fromList(List.filled(320, 7)));
        stt.commit();
        final result = await finalCompleter.future.timeout(const Duration(seconds: 5));
        await sub.cancel();
        expect(result.text, 'transcribed 320 bytes');
      } finally {
        await stt.close();
      }

      // 2. Streaming TTS
      final tts = await client.chat.openSpeakStream();
      try {
        final receivedPcm = <int>[];
        final endCompleter = Completer<void>();
        final sub = tts.events.listen((ev) {
          if (ev.pcmBytes != null) receivedPcm.addAll(ev.pcmBytes!);
          if (ev.type == 'audio_end' && !endCompleter.isCompleted) {
            endCompleter.complete();
          }
        });
        tts.speak('Hello Hermes', utteranceId: 'u-42');
        await endCompleter.future.timeout(const Duration(seconds: 5));
        await sub.cancel();
        expect(receivedPcm, [1, 2, 3, 4, 5, 6, 7, 8]);
      } finally {
        await tts.close();
      }
    });

    test('Bot Screen Display WS (/api/display/ws) obtains display_ticket via display.observe and exchanges binary RFB frames', () async {
      await client.gateway.connect();
      final display = await client.ops.openDisplay(sessionId: 'sess-1');
      try {
        expect(display.viewerId, 'viewer-1');
        expect(display.displayTicket, startsWith('disp-ticket-'));

        final frames = <Uint8List>[];
        final echoed = Completer<void>();
        final sub = display.rfbFrames.listen((frame) {
          frames.add(frame);
          if (frame.length == 3 && frame[0] == 0xAA && !echoed.isCompleted) {
            echoed.complete();
          }
        });

        display.sendRfb(Uint8List.fromList([0xAA, 0xBB, 0xCC]));
        await echoed.future.timeout(const Duration(seconds: 5));
        await sub.cancel();

        final lease = await display.acquireLease(ttlSeconds: 30);
        expect(lease['method'], 'display.lease.acquire');
        final release = await display.releaseLease();
        expect(release['method'], 'display.lease.release');
      } finally {
        await display.close();
      }
    });
  });
}
