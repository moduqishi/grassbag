import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createBareEngine(String code) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder: (_) => const <String, Object?>{},
  );
}

Future<Object?> _runExport(
  ScriptingEngine engine,
  String name, [
  List<Object?> args = const <Object?>[],
]) async {
  final res = await engine.callExport(name, args: args);
  expect(engine.lastError, isNull, reason: 'Unexpected script error: ${engine.lastError}');
  return res;
}

void main() {
  group('R27-A2: Global Headers constructor & getSetCookie()', () {
    test('new Headers() is available globally without scripting import or hostBindings', () async {
      final engine = _createBareEngine('''
export function run() {
  const h = new Headers({ 'Content-Type': 'application/json', 'X-Trace': 't1' });
  h.append('x-trace', 't2');
  const fromClone = new Headers(h);
  fromClone.set('X-Trace', 'overwritten');
  return {
    isInstance: h instanceof Headers,
    cloneIsInstance: fromClone instanceof Headers,
    ct: h.get('content-type'),
    hasTrace: h.has('X-TRACE'),
    trace: h.get('x-trace'),
    cloneTrace: fromClone.get('x-trace'),
    missing: h.get('x-missing'),
    emptySetCookie: h.getSetCookie(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isInstance'], isTrue);
      expect(res['cloneIsInstance'], isTrue);
      expect(res['ct'], 'application/json');
      expect(res['hasTrace'], isTrue);
      expect(res['trace'], 't1, t2');
      expect(res['cloneTrace'], 'overwritten');
      expect(res['missing'], isNull);
      expect(res['emptySetCookie'], isEmpty);
    });

    test('Headers getSetCookie() preserves multiple Set-Cookie entries across init/append/set/delete/clone', () async {
      final engine = _createBareEngine('''
export function run() {
  const h = new Headers([
    ['Set-Cookie', 'sid=abc; Path=/; HttpOnly'],
    ['set-cookie', 'theme=dark; Expires=Wed, 21 Oct 2026 07:28:00 GMT'],
    ['X-Multi', 'a'],
    ['x-multi', 'b'],
  ]);
  const initialCookies = h.getSetCookie();
  initialCookies.push('mutated=ignored');

  h.append('SET-COOKIE', 'lang=zh');
  const afterAppend = h.getSetCookie();

  const cloned = new Headers(h);
  const clonedCookies = cloned.getSetCookie();

  h.set('Set-Cookie', 'only=1');
  const afterSet = h.getSetCookie();

  h.delete('set-cookie');
  const afterDelete = h.getSetCookie();

  return {
    multi: h.get('x-multi'),
    afterAppend,
    clonedCookies,
    afterSet,
    afterDelete,
    hasAfterDelete: h.has('set-cookie'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['multi'], 'a, b');
      expect(res['afterAppend'], [
        'sid=abc; Path=/; HttpOnly',
        'theme=dark; Expires=Wed, 21 Oct 2026 07:28:00 GMT',
        'lang=zh',
      ]);
      expect(res['clonedCookies'], [
        'sid=abc; Path=/; HttpOnly',
        'theme=dark; Expires=Wed, 21 Oct 2026 07:28:00 GMT',
        'lang=zh',
      ]);
      expect(res['afterSet'], ['only=1']);
      expect(res['afterDelete'], isEmpty);
      expect(res['hasAfterDelete'], isFalse);
    });
  });

  group('R27-A2: Request body consumption methods', () {
    test('Request supports text(), json(), bytes(), arrayBuffer(), blob(), and clone()', () async {
      final engine = _createBareEngine('''
export async function run() {
  const req = new Request('https://example.com/api', {
    method: 'post',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ hello: 'world', n: 42 }),
  });
  const cloned = req.clone();
  const txt = await req.text();
  const parsed = await cloned.json();
  const u8 = await req.bytes();
  const ab = await req.arrayBuffer();
  const bl = await req.blob();
  const blText = await bl.text();

  const binReq = new Request('https://example.com/bin', {
    method: 'PUT',
    body: new Uint8Array([65, 66, 67]),
  });
  const binText = await binReq.text();

  const abReq = new Request('https://example.com/ab', {
    method: 'PUT',
    body: { __gb_arraybuffer__: [72, 105] },
  });
  const abText = await abReq.text();

  const emptyReq = new Request('https://example.com/empty');
  const emptyText = await emptyReq.text();
  const emptyBytes = await emptyReq.bytes();

  return {
    isReq: req instanceof Request,
    headersIsHeaders: req.headers instanceof Headers,
    method: req.method,
    txt,
    parsedHello: parsed.hello,
    parsedN: parsed.n,
    u8Len: u8.byteLength,
    abLen: ab.byteLength,
    blobIsBlob: bl instanceof Blob,
    blobType: bl.type,
    blobSize: bl.size,
    blText,
    binText,
    abText,
    emptyText,
    emptyLen: emptyBytes.byteLength,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isReq'], isTrue);
      expect(res['headersIsHeaders'], isTrue);
      expect(res['method'], 'POST');
      expect(res['txt'], '{"hello":"world","n":42}');
      expect(res['parsedHello'], 'world');
      expect(res['parsedN'], 42);
      expect(res['u8Len'], 24);
      expect(res['abLen'], 24);
      expect(res['blobIsBlob'], isTrue);
      expect(res['blobType'], 'application/json');
      expect(res['blobSize'], 24);
      expect(res['blText'], '{"hello":"world","n":42}');
      expect(res['binText'], 'ABC');
      expect(res['abText'], 'Hi');
      expect(res['emptyText'], '');
      expect(res['emptyLen'], 0);
    });
  });

  group('R27-A2: Response.error(), Response.redirect(), and Response.blob()', () {
    test('Response.error() returns a network-error Response and clone() preserves type', () async {
      final engine = _createBareEngine('''
export async function run() {
  const err = Response.error();
  const cloned = err.clone();
  return {
    isResp: err instanceof Response,
    type: err.type,
    cloneType: cloned.type,
    status: err.status,
    statusText: err.statusText,
    ok: err.ok,
    url: err.url,
    text: await err.text(),
    byteLen: (await err.bytes()).byteLength,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isResp'], isTrue);
      expect(res['type'], 'error');
      expect(res['cloneType'], 'error');
      expect(res['status'], 0);
      expect(res['statusText'], '');
      expect(res['ok'], isFalse);
      expect(res['url'], '');
      expect(res['text'], '');
      expect(res['byteLen'], 0);
    });

    test('Response.redirect() validates allowed 301/302/303/307/308 status codes and sets Location', () async {
      final engine = _createBareEngine('''
export function run() {
  const def = Response.redirect('https://example.com/default');
  const validStatuses = [301, 302, 303, 307, 308];
  const validResults = validStatuses.map((s) => {
    const r = Response.redirect(new URL('https://example.com/s/' + s), s);
    return {
      isResp: r instanceof Response,
      status: r.status,
      ok: r.ok,
      location: r.headers.get('location'),
    };
  });

  const invalidStatuses = [200, 204, 300, 304, 404, 500, NaN];
  const invalidErrors = invalidStatuses.map((s) => {
    try {
      Response.redirect('https://example.com/bad', s);
      return 'NO_THROW';
    } catch (e: any) {
      return e?.name ?? String(e);
    }
  });

  let emptyUrlErr = 'NO_THROW';
  try {
    Response.redirect('');
  } catch (e: any) {
    emptyUrlErr = e?.name ?? String(e);
  }

  return {
    defStatus: def.status,
    defLocation: def.headers.get('location'),
    defOk: def.ok,
    validResults,
    invalidErrors,
    emptyUrlErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['defStatus'], 302);
      expect(res['defLocation'], 'https://example.com/default');
      expect(res['defOk'], isFalse);

      final validResults = res['validResults'] as List;
      expect(validResults.length, 5);
      final expectedStatuses = [301, 302, 303, 307, 308];
      for (var i = 0; i < expectedStatuses.length; i++) {
        final item = validResults[i] as Map;
        expect(item['isResp'], isTrue);
        expect(item['status'], expectedStatuses[i]);
        expect(item['ok'], isFalse);
        expect(item['location'], 'https://example.com/s/${expectedStatuses[i]}');
      }

      final invalidErrors = res['invalidErrors'] as List;
      expect(invalidErrors, everyElement('RangeError'));
      expect(res['emptyUrlErr'], 'TypeError');
    });

    test('Response.blob() preserves body bytes and content-type', () async {
      final engine = _createBareEngine('''
export async function run() {
  const resp = new Response('hello blob', {
    headers: { 'Content-Type': 'Text/Plain' },
  });
  const bl = await resp.blob();
  return {
    isBlob: bl instanceof Blob,
    size: bl.size,
    type: bl.type,
    text: await bl.text(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isBlob'], isTrue);
      expect(res['size'], 10);
      expect(res['type'], 'text/plain');
      expect(res['text'], 'hello blob');
    });
  });

  group('R27-A2: Blob.slice() and ArrayBuffer part decoding', () {
    test('Blob decodes ArrayBuffer (__gb_arraybuffer__), Uint8Array, Blob, and String parts', () async {
      final engine = _createBareEngine('''
export async function run() {
  const inner = new Blob(['!']);
  const blob = new Blob(
    [
      'Hi ',
      { __gb_arraybuffer__: [65, 66, 67] },
      new Uint8Array([45, 49]),
      inner,
    ],
    { type: 'Text/Plain' },
  );
  const abZero = new Blob([new ArrayBuffer(3)]);
  return {
    isBlob: blob instanceof Blob,
    size: blob.size,
    type: blob.type,
    text: await blob.text(),
    abZeroSize: abZero.size,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isBlob'], isTrue);
      expect(res['size'], 9);
      expect(res['type'], 'text/plain');
      expect(res['text'], 'Hi ABC-1!');
      expect(res['abZeroSize'], 3);
    });

    test('Blob.slice() handles positive, negative, out-of-bounds, inverted, and contentType args', () async {
      final engine = _createBareEngine('''
export async function run() {
  const b = new Blob(['0123456789'], { type: 'text/plain' });
  const full = b.slice();
  const mid = b.slice(2, 6);
  const negStart = b.slice(-3);
  const negBoth = b.slice(-5, -2);
  const clamped = b.slice(-999, 999);
  const inverted = b.slice(7, 3);
  const outRight = b.slice(50, 100);
  const withType = b.slice(undefined, 4, 'Application/Octet-Stream');
  const nanInf = b.slice(NaN, Infinity);

  return {
    fullText: await full.text(),
    fullType: full.type,
    fullIsBlob: full instanceof Blob,
    midText: await mid.text(),
    negStartText: await negStart.text(),
    negBothText: await negBoth.text(),
    clampedText: await clamped.text(),
    invertedSize: inverted.size,
    invertedText: await inverted.text(),
    outRightSize: outRight.size,
    withTypeText: await withType.text(),
    withTypeMime: withType.type,
    nanInfText: await nanInf.text(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fullText'], '0123456789');
      expect(res['fullType'], '');
      expect(res['fullIsBlob'], isTrue);
      expect(res['midText'], '2345');
      expect(res['negStartText'], '789');
      expect(res['negBothText'], '567');
      expect(res['clampedText'], '0123456789');
      expect(res['invertedSize'], 0);
      expect(res['invertedText'], '');
      expect(res['outRightSize'], 0);
      expect(res['withTypeText'], '0123');
      expect(res['withTypeMime'], 'application/octet-stream');
      expect(res['nanInfText'], '0123456789');
    });
  });

  group('R27-A2: queueMicrotask single global registration', () {
    test('queueMicrotask schedules microtasks in order', () async {
      final engine = _createBareEngine('''
export async function run() {
  const order: string[] = [];
  await new Promise<void>((resolve) => {
    queueMicrotask(() => order.push('first'));
    queueMicrotask(() => {
      order.push('second');
      resolve();
    });
    order.push('sync');
  });
  return order;
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as List;
      expect(res, ['sync', 'first', 'second']);
    });
  });
}
