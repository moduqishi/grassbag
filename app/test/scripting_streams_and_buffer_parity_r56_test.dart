import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_capabilities.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

ScriptingEngine _createBareEngine(
  String code, {
  Map<String, Object?> Function(ScriptingEngine engine)? hostBindingsBuilder,
}) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder:
        hostBindingsBuilder ?? (_) => const <String, Object?>{},
  );
}

Future<Object?> _runExport(
  ScriptingEngine engine,
  String name, [
  List<Object?> args = const <Object?>[],
]) async {
  final res = await engine.callExport(name, args: args);
  expect(
    engine.lastError,
    isNull,
    reason: 'Unexpected script error: ${engine.lastError}',
  );
  return res;
}

Future<void> _cleanupBridge(MiniAppHostBridge bridge) async {
  bridge.dispose();
  final root = Directory(bridge.sandbox.rootPath);
  if (await root.exists()) {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R56-A5 (1): Web Streams (ReadableStream / WritableStream / TransformStream)', () {
    test('ReadableStream supports start, pull, cancel, locked, releaseLock, closed, tee, and for await', () async {
      final engine = _createBareEngine('''
import {
  ReadableStream as ScriptingReadableStream,
  WritableStream as ScriptingWritableStream,
  TransformStream as ScriptingTransformStream,
} from 'scripting';

export async function run() {
  // 1) start + desiredSize + locked + releaseLock + reader.closed
  let startDesired: number | null = null;
  let afterFirstEnqueueDesired: number | null = null;
  const rs = new ReadableStream(
    {
      start(controller) {
        startDesired = controller.desiredSize;
        controller.enqueue('alpha');
        afterFirstEnqueueDesired = controller.desiredSize;
        controller.enqueue('beta');
        controller.close();
      },
    },
    { highWaterMark: 2 },
  );

  const sameGlobalCtor =
    ReadableStream === ScriptingReadableStream &&
    WritableStream === ScriptingWritableStream &&
    TransformStream === ScriptingTransformStream;
  const isRs = rs instanceof ReadableStream;
  const rsTag = Object.prototype.toString.call(rs);
  const lockedBefore = rs.locked;

  const reader1 = rs.getReader();
  const lockedWithReader = rs.locked;

  let doubleLockErr = 'NO_THROW';
  try {
    rs.getReader();
  } catch (e: any) {
    doubleLockErr = e?.name ?? String(e);
  }

  let lockedCancelErr = 'NO_THROW';
  try {
    await rs.cancel('blocked');
  } catch (e: any) {
    lockedCancelErr = e?.name ?? String(e);
  }

  const first = await reader1.read();
  reader1.releaseLock();
  const lockedAfterRelease = rs.locked;

  let releasedClosedErr = 'NO_THROW';
  try {
    await reader1.closed;
  } catch (e: any) {
    releasedClosedErr = e?.name ?? String(e);
  }

  const reader2 = rs.getReader();
  const second = await reader2.read();
  const eof = await reader2.read();
  await reader2.closed;
  reader2.releaseLock();

  // 2) async pull + for await + early break cancel
  let pullCount = 0;
  let cancelReason: any = null;
  const pullStream = new ReadableStream({
    async pull(controller) {
      pullCount += 1;
      await Promise.resolve();
      if (pullCount <= 5) {
        controller.enqueue('p' + pullCount);
      } else {
        controller.close();
      }
    },
    cancel(reason) {
      cancelReason = reason ?? 'cancelled';
    },
  });

  const collectedBreak: string[] = [];
  for await (const chunk of pullStream) {
    collectedBreak.push(chunk);
    if (collectedBreak.length === 2) break;
  }
  const lockedAfterBreak = pullStream.locked;

  // 3) full for await over pull stream
  let idx = 0;
  const items = ['x', 'y', 'z'];
  const fullPull = new ReadableStream({
    pull(controller) {
      if (idx < items.length) {
        controller.enqueue(items[idx++]);
      } else {
        controller.close();
      }
    },
  });
  const fullOut: string[] = [];
  for await (const c of fullPull) {
    fullOut.push(c);
  }

  // 4) tee() produces two independent branches
  const srcForTee = new ReadableStream({
    start(c) {
      c.enqueue(10);
      c.enqueue(20);
      c.enqueue(30);
      c.close();
    },
  });
  const [branchA, branchB] = srcForTee.tee();
  const teeLocked = srcForTee.locked;
  const aOut: number[] = [];
  for await (const v of branchA) aOut.push(v);
  const bOut: number[] = [];
  for await (const v of branchB) bOut.push(v);

  // 5) controller.error propagates to reader.read() and reader.closed
  const errStream = new ReadableStream({
    start(c) {
      c.error(new Error('stream boom'));
    },
  });
  const errReader = errStream.getReader();
  let readErrMsg = '';
  try {
    await errReader.read();
  } catch (e: any) {
    readErrMsg = e?.message ?? String(e);
  }
  let closedErrMsg = '';
  try {
    await errReader.closed;
  } catch (e: any) {
    closedErrMsg = e?.message ?? String(e);
  }

  return {
    sameGlobalCtor,
    isRs,
    rsTag,
    startDesired,
    afterFirstEnqueueDesired,
    lockedBefore,
    lockedWithReader,
    doubleLockErr,
    lockedCancelErr,
    first,
    lockedAfterRelease,
    releasedClosedErr,
    second,
    eof,
    collectedBreak,
    cancelReason,
    lockedAfterBreak,
    fullOut,
    teeLocked,
    aOut,
    bOut,
    readErrMsg,
    closedErrMsg,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sameGlobalCtor'], isTrue);
      expect(res['isRs'], isTrue);
      expect(res['rsTag'], '[object ReadableStream]');
      expect(res['startDesired'], 2.0);
      expect(res['afterFirstEnqueueDesired'], 1.0);
      expect(res['lockedBefore'], isFalse);
      expect(res['lockedWithReader'], isTrue);
      expect(res['doubleLockErr'], 'TypeError');
      expect(res['lockedCancelErr'], 'TypeError');
      expect(res['first'], <String, Object?>{'value': 'alpha', 'done': false});
      expect(res['lockedAfterRelease'], isFalse);
      expect(res['releasedClosedErr'], 'TypeError');
      expect(res['second'], <String, Object?>{'value': 'beta', 'done': false});
      expect(res['eof'], <String, Object?>{'value': null, 'done': true});
      expect(res['collectedBreak'], <String>['p1', 'p2']);
      expect(res['cancelReason'], 'cancelled');
      expect(res['lockedAfterBreak'], isFalse);
      expect(res['fullOut'], <String>['x', 'y', 'z']);
      expect(res['teeLocked'], isTrue);
      expect(res['aOut'], <int>[10, 20, 30]);
      expect(res['bOut'], <int>[10, 20, 30]);
      expect(res['readErrMsg'], 'stream boom');
      expect(res['closedErrMsg'], 'stream boom');
    });

    test('WritableStream supports start, write, close, abort, locked, ready, and closed', () async {
      final engine = _createBareEngine('''
export async function run() {
  const events: string[] = [];
  const ws = new WritableStream({
    start() {
      events.push('start');
    },
    async write(chunk) {
      await Promise.resolve();
      events.push('write:' + chunk);
    },
    async close() {
      await Promise.resolve();
      events.push('close');
    },
  });

  const isWs = ws instanceof WritableStream;
  const lockedBefore = ws.locked;
  const writer = ws.getWriter();
  const lockedAfter = ws.locked;

  let doubleWriterErr = 'NO_THROW';
  try {
    ws.getWriter();
  } catch (e: any) {
    doubleWriterErr = e?.name ?? String(e);
  }

  await writer.ready;
  await writer.write('one');
  await writer.write('two');
  await writer.close();
  await writer.closed;
  writer.releaseLock();
  const lockedAfterRelease = ws.locked;

  // Abort test
  let abortedReason: any = null;
  let signalAborted = false;
  const wsAbort = new WritableStream({
    start(controller) {
      controller.signal.addEventListener('abort', () => {
        signalAborted = true;
      });
    },
    abort(reason) {
      abortedReason = reason;
    },
  });
  const w2 = wsAbort.getWriter();
  await w2.abort('user-abort');
  let writeAfterAbortErr = 'NO_THROW';
  try {
    await w2.write('late');
  } catch (e: any) {
    writeAfterAbortErr = String(e);
  }

  return {
    isWs,
    lockedBefore,
    lockedAfter,
    doubleWriterErr,
    lockedAfterRelease,
    events,
    abortedReason,
    signalAborted,
    writeAfterAbortErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isWs'], isTrue);
      expect(res['lockedBefore'], isFalse);
      expect(res['lockedAfter'], isTrue);
      expect(res['doubleWriterErr'], 'TypeError');
      expect(res['lockedAfterRelease'], isFalse);
      expect(res['events'], <String>['start', 'write:one', 'write:two', 'close']);
      expect(res['abortedReason'], 'user-abort');
      expect(res['signalAborted'], isTrue);
      expect(res['writeAfterAbortErr'], 'user-abort');
    });

    test('TransformStream supports .readable/.writable, transform, flush, identity pass-through, pipeThrough, and pipeTo', () async {
      final engine = _createBareEngine('''
export async function run() {
  const source = new ReadableStream({
    start(c) {
      c.enqueue('hello');
      c.enqueue('world');
      c.close();
    },
  });

  const upper = new TransformStream({
    start(c) {
      c.enqueue('START');
    },
    async transform(chunk, c) {
      await Promise.resolve();
      c.enqueue(String(chunk).toUpperCase());
    },
    async flush(c) {
      await Promise.resolve();
      c.enqueue('END');
    },
  });

  const identity = new TransformStream();

  const received: string[] = [];
  let sinkClosed = false;
  const sink = new WritableStream({
    write(chunk) {
      received.push(chunk);
    },
    close() {
      sinkClosed = true;
    },
  });

  const isTs = upper instanceof TransformStream;
  const readableIsRs = upper.readable instanceof ReadableStream;
  const writableIsWs = upper.writable instanceof WritableStream;

  const piped = source.pipeThrough(upper).pipeThrough(identity);
  await piped.pipeTo(sink);

  // pipeTo with preventClose keeps destination writable
  const sinkKeepOpenLog: string[] = [];
  let keepOpenClosed = false;
  const keepOpenSink = new WritableStream({
    write(c) {
      sinkKeepOpenLog.push(c);
    },
    close() {
      keepOpenClosed = true;
    },
  });
  const s2 = new ReadableStream({
    start(c) {
      c.enqueue('part1');
      c.close();
    },
  });
  await s2.pipeTo(keepOpenSink, { preventClose: true });
  const w = keepOpenSink.getWriter();
  await w.write('part2');
  await w.close();

  return {
    isTs,
    readableIsRs,
    writableIsWs,
    received,
    sinkClosed,
    sinkKeepOpenLog,
    keepOpenClosed,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isTs'], isTrue);
      expect(res['readableIsRs'], isTrue);
      expect(res['writableIsWs'], isTrue);
      expect(res['received'], <String>['START', 'HELLO', 'WORLD', 'END']);
      expect(res['sinkClosed'], isTrue);
      expect(res['sinkKeepOpenLog'], <String>['part1', 'part2']);
      expect(res['keepOpenClosed'], isTrue);
    });

    test('Web Streams and node:stream enforce bounded queue entry & byte limits to prevent OOM/DoS', () async {
      final engine = _createBareEngine('''
import { Readable } from 'node:stream';

export async function run() {
  // 1) ReadableStream entry cap (4096)
  let entryCapErr = 'NO_THROW';
  let entryEnqueued = 0;
  try {
    new ReadableStream({
      start(c) {
        for (let i = 0; i < 6000; i++) {
          c.enqueue(i);
          entryEnqueued++;
        }
      },
    });
  } catch (e: any) {
    entryCapErr = e?.name ?? String(e);
  }

  // 2) ReadableStream cumulative byte cap (2 MiB)
  let byteCapErr = 'NO_THROW';
  let byteChunksEnqueued = 0;
  try {
    const bigChunk = new Uint8Array(65536); // 64 KiB
    new ReadableStream({
      start(c) {
        for (let i = 0; i < 64; i++) {
          c.enqueue(bigChunk);
          byteChunksEnqueued++;
        }
      },
    });
  } catch (e: any) {
    byteCapErr = e?.name ?? String(e);
  }

  // 3) node:stream Readable.push entry cap
  let nodeCapErr = 'NO_THROW';
  let nodePushed = 0;
  try {
    const nr = new Readable();
    for (let i = 0; i < 6000; i++) {
      nr.push('x');
      nodePushed++;
    }
  } catch (e: any) {
    nodeCapErr = e?.name ?? String(e);
  }

  // 4) Well-behaved streaming pipeline with active consumption drains beyond entry cap safely
  let produced = 0;
  const total = 4500;
  const streamingSrc = new ReadableStream({
    pull(c) {
      if (produced < total) {
        c.enqueue(produced++);
      } else {
        c.close();
      }
    },
  });
  let consumedCount = 0;
  let lastVal = -1;
  for await (const v of streamingSrc.pipeThrough(new TransformStream())) {
    consumedCount++;
    lastVal = v;
  }

  return {
    entryCapErr,
    entryEnqueued,
    byteCapErr,
    byteChunksEnqueued,
    nodeCapErr,
    nodePushed,
    consumedCount,
    lastVal,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['entryCapErr'], 'RangeError');
      expect(res['entryEnqueued'], 4096);
      expect(res['byteCapErr'], 'RangeError');
      expect(res['byteChunksEnqueued'], 32); // 32 * 64 KiB == 2 MiB
      expect(res['nodeCapErr'], 'RangeError');
      expect(res['nodePushed'], 4096);
      expect(res['consumedCount'], 4500);
      expect(res['lastVal'], 4499);
    });
  });

  group('R56-A5 (1b): node:stream Readable / Writable / Transform / PassThrough / Duplex', () {
    test('Readable.from, manual push/read, Transform, PassThrough, Writable, pipe, and for await work end-to-end', () async {
      final engine = _createBareEngine('''
import { Readable, Writable, Transform, PassThrough, Duplex } from 'node:stream';

export async function run() {
  // 1) Readable.from(array) + for await
  const fromArrOut: string[] = [];
  for await (const chunk of Readable.from(['hello', ' ', 'node'])) {
    fromArrOut.push(chunk);
  }

  // 2) Readable.from(async generator) + for await
  async function* gen() {
    yield 'g1';
    await Promise.resolve();
    yield 'g2';
  }
  const fromAsyncOut: string[] = [];
  for await (const chunk of Readable.from(gen())) {
    fromAsyncOut.push(chunk);
  }

  // 3) Manual push / read
  const manual = new Readable();
  manual.push('m1');
  manual.push('m2');
  manual.push(null);
  const manualReads = [manual.read(), manual.read(), manual.read()];

  // 4) Full pipe chain: Readable.from -> Transform (options) -> PassThrough -> Transform (_transform/_flush) -> Writable
  const pipedOut: string[] = [];
  const tUpper = new Transform({
    transform(chunk, _enc, cb) {
      this.push(String(chunk).toUpperCase());
      cb();
    },
    flush(cb) {
      this.push('DONE');
      cb();
    },
  });
  const pt = new PassThrough();
  const tWrap = new Transform();
  tWrap._transform = function (chunk: any, _enc: any, cb: any) {
    cb(null, '[' + chunk + ']');
  };
  tWrap._flush = function (cb: any) {
    cb(null, '[EOF]');
  };
  const sink = new Writable({
    write(chunk, _enc, cb) {
      pipedOut.push(chunk);
      cb();
    },
  });

  await new Promise((resolve, reject) => {
    sink.on('finish', () => resolve(true));
    sink.on('error', (err) => reject(err));
    Readable.from(['a', 'b']).pipe(tUpper).pipe(pt).pipe(tWrap).pipe(sink);
  });

  // 5) Duplex supports independent read & write sides
  const duplexWritten: string[] = [];
  const dup = new Duplex({
    write(chunk, _enc, cb) {
      duplexWritten.push(String(chunk));
      cb();
    },
  });
  dup.push('from-read-side');
  dup.push(null);
  dup.write('to-write-side');
  dup.end();
  const dupRead = dup.read();

  // 6) Error event on destroy(err)
  let caughtErr = '';
  const errR = new Readable();
  errR.on('error', (e: any) => {
    caughtErr = e?.message ?? String(e);
  });
  errR.destroy(new Error('node-boom'));

  return {
    fromArrOut,
    fromAsyncOut,
    manualReads,
    pipedOut,
    duplexWritten,
    dupRead,
    caughtErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fromArrOut'], <String>['hello', ' ', 'node']);
      expect(res['fromAsyncOut'], <String>['g1', 'g2']);
      expect(res['manualReads'], <Object?>['m1', 'm2', null]);
      expect(res['pipedOut'], <String>['[A]', '[B]', '[DONE]', '[EOF]']);
      expect(res['duplexWritten'], <String>['to-write-side']);
      expect(res['dupRead'], 'from-read-side');
      expect(res['caughtErr'], 'node-boom');
    });
  });

  group('R56-A5 (2): Blob / Request / Response / fetch() ArrayBuffer, Response.body, and Blob.stream()', () {
    test('Blob, Request, and Response arrayBuffer() return true independent ArrayBuffer compatible with DataView, plus Response.body & Blob.stream()', () async {
      final engine = _createBareEngine('''
export async function run() {
  const payload = new Uint8Array([0x12, 0x34, 0x56, 0x78]);
  const blob = new Blob([payload], { type: 'application/octet-stream' });
  const blobAb = await blob.arrayBuffer();
  const blobDv = new DataView(blobAb);
  const blobU32 = blobDv.getUint32(0, false);

  // Mutate returned ArrayBuffer and verify original Blob is NOT corrupted
  new Uint8Array(blobAb)[0] = 0xFF;
  const blobAb2 = await blob.arrayBuffer();
  const blobFirstAfterMutate = new Uint8Array(blobAb2)[0];

  // Blob.stream() produces independent ReadableStreams
  const blobStream1 = blob.stream();
  const blobStream2 = blob.stream();
  const blobStreamChunks: number[] = [];
  for await (const chunk of blobStream1) {
    blobStreamChunks.push(...chunk);
  }
  const reader2 = blobStream2.getReader();
  const r2First = await reader2.read();
  const r2Done = await reader2.read();

  // Request.arrayBuffer()
  const req = new Request('https://example.com/bin', {
    method: 'POST',
    body: new Uint8Array([0x00, 0x2A, 0x01, 0x02]),
  });
  const reqAb = await req.arrayBuffer();
  const reqDv = new DataView(reqAb);
  const reqU16 = reqDv.getUint16(0, false);

  // Response.arrayBuffer() + Response.body + compatibility with text()/bytes()/json()/clone()
  const resp = new Response(JSON.stringify({ ok: true, n: 7 }), {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  });
  const respAb = await resp.arrayBuffer();
  const respDv = new DataView(respAb);
  const respBodySameRef = resp.body === resp.body;
  const respBodyIsRs = resp.body instanceof ReadableStream;

  // Consume resp.body via getReader()
  const bodyReader = resp.body.getReader();
  const lockedWhileReading = resp.body.locked;
  const bodyBytes: number[] = [];
  while (true) {
    const { value, done } = await bodyReader.read();
    if (done) break;
    bodyBytes.push(...value);
  }
  const bodyDecoded = new TextDecoder().decode(new Uint8Array(bodyBytes));

  // Consume cloned response body via for await
  const cloned = resp.clone();
  const cloneBytes: number[] = [];
  for await (const chunk of cloned.body) {
    cloneBytes.push(...chunk);
  }
  const cloneDecoded = new TextDecoder().decode(new Uint8Array(cloneBytes));

  // Existing convenience methods still work without regression
  const respText = await resp.text();
  const respJson = await resp.json();
  const respBytes = await resp.bytes();
  const respBlob = await resp.blob();
  const respBlobAb = await respBlob.arrayBuffer();

  return {
    blobAbIsAb: blobAb instanceof ArrayBuffer,
    blobAbNotU8: !(blobAb instanceof Uint8Array),
    blobAbNotView: !ArrayBuffer.isView(blobAb),
    blobAbTag: Object.prototype.toString.call(blobAb),
    blobU32,
    blobFirstAfterMutate,
    blobStreamIsRs: blobStream1 instanceof ReadableStream,
    blobStreamChunks,
    r2FirstBytes: [...r2First.value],
    r2Done: r2Done.done,
    reqAbIsAb: reqAb instanceof ArrayBuffer,
    reqU16,
    respAbIsAb: respAb instanceof ArrayBuffer,
    respAbFirstByte: respDv.getUint8(0),
    respBodySameRef,
    respBodyIsRs,
    lockedWhileReading,
    bodyDecoded,
    cloneDecoded,
    respText,
    respJsonN: respJson.n,
    respBytesLen: respBytes.byteLength,
    respBlobAbIsAb: respBlobAb instanceof ArrayBuffer,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['blobAbIsAb'], isTrue);
      expect(res['blobAbNotU8'], isTrue);
      expect(res['blobAbNotView'], isTrue);
      expect(res['blobAbTag'], '[object ArrayBuffer]');
      expect(res['blobU32'], 0x12345678);
      expect(res['blobFirstAfterMutate'], 0x12);
      expect(res['blobStreamIsRs'], isTrue);
      expect(res['blobStreamChunks'], <int>[0x12, 0x34, 0x56, 0x78]);
      expect(res['r2FirstBytes'], <int>[0x12, 0x34, 0x56, 0x78]);
      expect(res['r2Done'], isTrue);
      expect(res['reqAbIsAb'], isTrue);
      expect(res['reqU16'], 42);
      expect(res['respAbIsAb'], isTrue);
      expect(res['respAbFirstByte'], '{'.codeUnitAt(0));
      expect(res['respBodySameRef'], isTrue);
      expect(res['respBodyIsRs'], isTrue);
      expect(res['lockedWhileReading'], isTrue);
      expect(res['bodyDecoded'], '{"ok":true,"n":7}');
      expect(res['cloneDecoded'], '{"ok":true,"n":7}');
      expect(res['respText'], '{"ok":true,"n":7}');
      expect(res['respJsonN'], 7);
      expect(res['respBytesLen'], '{"ok":true,"n":7}'.length);
      expect(res['respBlobAbIsAb'], isTrue);
    });

    test('host fetch() Response returns true ArrayBuffer, ReadableStream body, and Blob with arrayBuffer() + stream()', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = 200;
        req.response.headers.set('content-type', 'application/octet-stream');
        req.response.add(<int>[0xCA, 0xFE, 0xBA, 0xBE]);
        await req.response.close();
      });

      final pkg = GbMiniAppPackage(
        id: 'test-r56-fetch-parity',
        name: 'R56 Fetch Parity',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.ts',
        files: <String, String>{
          'index.ts': '''
import { fetch } from 'scripting';

export async function run(url: string) {
  const resp = await fetch(url);
  const ab = await resp.arrayBuffer();
  const dv = new DataView(ab);
  const magic = dv.getUint32(0, false);

  const bodyIsRs = resp.body instanceof ReadableStream;
  const bodySame = resp.body === resp.body;
  const streamBytes: number[] = [];
  for await (const chunk of resp.body) {
    streamBytes.push(...chunk);
  }

  const readerBytes: number[] = [];
  const cloned = resp.clone();
  const reader = cloned.body.getReader();
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    readerBytes.push(...value);
  }

  const bl = await resp.blob();
  const blAb = await bl.arrayBuffer();
  const blDv = new DataView(blAb);
  const blMagic = blDv.getUint32(0, false);
  const blStreamBytes: number[] = [];
  for await (const chunk of bl.stream()) {
    blStreamBytes.push(...chunk);
  }

  return {
    ok: resp.ok,
    abIsAb: ab instanceof ArrayBuffer,
    abNotU8: !(ab instanceof Uint8Array),
    magic,
    bodyIsRs,
    bodySame,
    streamBytes,
    readerBytes,
    blIsBlob: bl instanceof Blob,
    blAbIsAb: blAb instanceof ArrayBuffer,
    blMagic,
    blStreamBytes,
  };
}
''',
        },
      );
      final bridge = MiniAppHostBridge(
        package: pkg,
        persistKv: false,
        permissionOverrideForTest: (_, __) async => true,
      );
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() async {
        engine.dispose();
        await _cleanupBridge(bridge);
      });
      await bridge.hydrate();

      final res = await _runExport(
        engine,
        'run',
        <Object?>['http://127.0.0.1:${server.port}/magic'],
      ) as Map;

      expect(res['ok'], isTrue);
      expect(res['abIsAb'], isTrue);
      expect(res['abNotU8'], isTrue);
      expect(res['magic'], 0xCAFEBABE);
      expect(res['bodyIsRs'], isTrue);
      expect(res['bodySame'], isTrue);
      expect(res['streamBytes'], <int>[0xCA, 0xFE, 0xBA, 0xBE]);
      expect(res['readerBytes'], <int>[0xCA, 0xFE, 0xBA, 0xBE]);
      expect(res['blIsBlob'], isTrue);
      expect(res['blAbIsAb'], isTrue);
      expect(res['blMagic'], 0xCAFEBABE);
      expect(res['blStreamBytes'], <int>[0xCA, 0xFE, 0xBA, 0xBE]);
    });
  });

  group('R56-A5 (3): node:buffer parity (Buffer.alloc fill, Buffer.from hex truncation, Buffer.toString)', () {
    test('Buffer.alloc supports numeric, string+encoding, and binary cyclic fills while guarding max length', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  const zeroed = [...Buffer.alloc(4)];
  const numFill = [...Buffer.alloc(4, 0x1AB)];
  const utf8Fill = Buffer.alloc(7, 'ab').toString('utf8');
  const hexFill = Buffer.alloc(5, 'a1b2', 'hex').toString('hex');
  const b64Fill = Buffer.alloc(6, 'YWJj', 'base64').toString('utf8');
  const u8Fill = [...Buffer.alloc(5, new Uint8Array([9, 8]))];
  const bufFill = [...Buffer.alloc(5, Buffer.from([1, 2, 3]))];
  const emptyStrFill = [...Buffer.alloc(4, '')];

  let overLimitErr = 'NO_THROW';
  try {
    Buffer.alloc(1048577, 0xff);
  } catch (e: any) {
    overLimitErr = e?.name ?? String(e);
  }

  return {
    zeroed,
    numFill,
    utf8Fill,
    hexFill,
    b64Fill,
    u8Fill,
    bufFill,
    emptyStrFill,
    overLimitErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['zeroed'], <int>[0, 0, 0, 0]);
      expect(res['numFill'], <int>[0xAB, 0xAB, 0xAB, 0xAB]);
      expect(res['utf8Fill'], 'abababa');
      expect(res['hexFill'], 'a1b2a1b2a1');
      expect(res['b64Fill'], 'abcabc');
      expect(res['u8Fill'], <int>[9, 8, 9, 8, 9]);
      expect(res['bufFill'], <int>[1, 2, 3, 1, 2]);
      expect(res['emptyStrFill'], <int>[0, 0, 0, 0]);
      expect(res['overLimitErr'], 'RangeError');
    });

    test('Buffer.from(hex) truncates immediately at first invalid hex pair without zero-padding', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  return {
    valid: [...Buffer.from('48656c6c6f', 'hex')],
    upper: [...Buffer.from('CAFE', 'hex')],
    badMidPair: [...Buffer.from('4865zz6c6c', 'hex')],
    badLowNibble: [...Buffer.from('486z6c', 'hex')],
    badHighNibble: [...Buffer.from('48z56c', 'hex')],
    leadingInvalid: [...Buffer.from('zz4865', 'hex')],
    oddLength: [...Buffer.from('48656', 'hex')],
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['valid'], <int>[0x48, 0x65, 0x6c, 0x6c, 0x6f]);
      expect(res['upper'], <int>[0xCA, 0xFE]);
      expect(res['badMidPair'], <int>[0x48, 0x65]);
      expect(res['badLowNibble'], <int>[0x48]);
      expect(res['badHighNibble'], <int>[0x48]);
      expect(res['leadingInvalid'], isEmpty);
      expect(res['oddLength'], <int>[0x48, 0x65]);
    });

    test('Buffer.prototype.toString supports utf8/hex/base64/base64url/ascii/latin1 and slice offsets without regressing Uint8Array.toString()', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  const hello = Buffer.from('Hello 世界');
  const raw = Buffer.from([0xfb, 0xff, 0xef, 0x01]);
  const hiBit = Buffer.from([0x41, 0xc1]);
  const ab = new ArrayBuffer(4);
  new Uint8Array(ab).set([0x41, 0x42, 0x43, 0x44]);
  const fromAb = Buffer.from(ab, 1, 2);

  // Plain Uint8Array MUST keep comma-separated decimal string semantics!
  const plainU8 = new Uint8Array([65, 66, 67]);
  const plainSub = plainU8.subarray(0, 2);
  const plainSlice = plainU8.slice(1, 3);

  let unknownEncErr = 'NO_THROW';
  try {
    hello.toString('bogus-encoding');
  } catch (e: any) {
    unknownEncErr = e?.name ?? String(e);
  }

  return {
    defaultUtf8: hello.toString(),
    explicitUtf8: hello.toString('utf-8'),
    templateStr: `\${Buffer.from('AB')}`,
    hex: raw.toString('hex'),
    base64: raw.toString('base64'),
    base64url: raw.toString('base64url'),
    ascii: hiBit.toString('ascii'),
    latin1Codes: [...hiBit.toString('latin1')].map((c) => c.charCodeAt(0)),
    binaryCodes: [...hiBit.toString('binary')].map((c) => c.charCodeAt(0)),
    rangeSlice: Buffer.from('abcdef').toString('utf8', 1, 4),
    rangeNegStart: Buffer.from('abcdef').toString('utf8', -5, 3),
    subarrayBuf: Buffer.from('abcdef').subarray(2, 5).toString('utf8'),
    sliceBuf: Buffer.from('abcdef').slice(0, 2).toString('hex'),
    fromAbStr: fromAb.toString('utf8'),
    concatStr: Buffer.concat([Buffer.from('foo'), Buffer.from('bar')]).toString(),
    plainU8Str: plainU8.toString(),
    plainU8Template: `\${plainU8}`,
    plainSubStr: plainSub.toString(),
    plainSliceStr: plainSlice.toString(),
    unknownEncErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['defaultUtf8'], 'Hello 世界');
      expect(res['explicitUtf8'], 'Hello 世界');
      expect(res['templateStr'], 'AB');
      expect(res['hex'], 'fbffef01');
      expect(res['base64'], '+//vAQ==');
      expect(res['base64url'], '-__vAQ');
      expect(res['ascii'], 'AA');
      expect(res['latin1Codes'], <int>[65, 193]);
      expect(res['binaryCodes'], <int>[65, 193]);
      expect(res['rangeSlice'], 'bcd');
      expect(res['rangeNegStart'], 'abc');
      expect(res['subarrayBuf'], 'cde');
      expect(res['sliceBuf'], '6162');
      expect(res['fromAbStr'], 'BC');
      expect(res['concatStr'], 'foobar');
      expect(res['plainU8Str'], '65,66,67');
      expect(res['plainU8Template'], '65,66,67');
      expect(res['plainSubStr'], '65,66');
      expect(res['plainSliceStr'], '66,67');
      expect(res['unknownEncErr'], 'TypeError');
    });
  });
}
