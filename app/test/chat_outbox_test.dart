import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/chat_outbox.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = 'client-turn-101-n-1';
  const second = 'client-turn-102-n-2';
  PendingOutboxItem entry(String request,
          {String host = 'a', String status = 'failed'}) =>
      PendingOutboxItem(
          id: request,
          hostId: host,
          sessionId: 's',
          text: '继续',
          status: status);
  final outbox = ChatOutbox();
  setUp(() {
    outbox.removeSessions('a', {'s'});
    outbox.removeSessions('b', {'s'});
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });
  tearDown(GrassBagStorage.instance.resetCacheForTest);
  test(
      'only a confirmed attempt in the exact requested session can clear a record',
      () {
    outbox.record(entry(id));
    outbox.record(entry(second, host: 'b'));
    expect(outbox.probes('a', 's'), {id});
    for (final scope in ['wrong', 's']) {
      final response = TurnsPage.fromJson({
        'sessionId': scope,
        'turns': [],
        'acceptedRequestIds': [id, second, false],
      });
      outbox.reconcile(
          hostId: 'a',
          sessionId: 's',
          page: response,
          probed: scope == 's' ? {second} : {id},
          currentDraft: '另一个草稿');
      expect(outbox.items, hasLength(2));
    }
    final receipt = TurnsPage.fromJson({
      'sessionId': 's',
      'acceptedRequestIds': [id, second]
    });
    outbox.reconcile(
        hostId: 'a',
        sessionId: 's',
        page: receipt,
        probed: {id},
        currentDraft: '');
    expect(outbox.items.single.id, second);
    expect(outbox.fail(id, 'a', 's', 'late'), false);
    expect(outbox.removeSessions('a', {'s'}), false);
    expect(outbox.items.single.hostId, 'b');
  });

  test('a malformed legacy timestamp never prevents recovering the next draft',
      () {
    outbox.hydrate([
      {...entry(id).toMap(), 'updatedAtMs': 'unknown'},
      entry(second).toMap(),
    ]);
    expect(outbox.items.first.updatedAtMs, 0);
    expect(outbox.items.map((item) => item.id), [id, second]);
  });

  test('after restart a legacy host cannot silently remove identical prompts',
      () {
    outbox
        .hydrate([entry(id, status: 'sending').toMap(), entry(second).toMap()]);
    expect(outbox.items.every((e) => e.needsReview), true);
    final old = TurnsPage.fromJson({
      'sessionId': 's',
      'turns': [
        {
          'turnId': 'historical',
          'userMessage': {'text': '继续'}
        },
      ]
    });
    final result = outbox.reconcile(
        hostId: 'a',
        sessionId: 's',
        page: old,
        probed: outbox.probes('a', 's'),
        currentDraft: '');
    expect(result.draft, '继续');
    expect(outbox.items.map((e) => e.status), ['restored', 'failed']);
    final again = outbox.reconcile(
        hostId: 'a',
        sessionId: 's',
        page: old,
        probed: outbox.probes('a', 's'),
        currentDraft: '继续');
    expect(again.draft, isNull);
    expect(outbox.items.last.needsReview, true);
  });

  test(
      'queued snapshots keep their own values and removal wins after an interrupted send',
      () async {
    final storage = GrassBagStorage.instance;
    outbox.record(entry(id, status: 'sending'));
    final staged = outbox.snapshot();
    final before = storage.savePendingOutbox(staged);
    outbox.fail(id, 'a', 's', '断开');
    expect(staged.single['status'], 'sending');
    final failed = storage.savePendingOutbox(outbox.snapshot());
    outbox.remove(id);
    final cleared = storage.savePendingOutbox(outbox.snapshot());
    expect(await Future.wait([before, failed, cleared]), everyElement(isTrue));
    expect(await storage.loadPendingOutbox(), isEmpty);
    expect(
        await storage.savePendingOutbox([
          {'unsupported': Object()}
        ]),
        false);
    expect(await storage.savePendingOutbox([entry(id).toMap()]), true);
    expect((await storage.loadPendingOutbox()).single['id'], id);
  });
}
