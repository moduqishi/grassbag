import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createTestEngine(
  String source, {
  Map<String, String> extraFiles = const <String, String>{},
  Map<String, Object?> Function(ScriptingEngine engine)? hostBindingsBuilder,
  bool Function()? keyboardVisibleProvider,
  Map<String, Object?> Function()? windowDimensionsProvider,
}) {
  return ScriptingEngine(
    files: <String, String>{
      'index.tsx': source,
      ...extraFiles,
    },
    entryFile: 'index.tsx',
    hostBindingsBuilder: hostBindingsBuilder ??
        (engine) => <String, Object?>{
              'Navigation': <String, Object?>{
                'present': ScriptingHostFunction.sync((args) {
                  final el = args.isNotEmpty && args[0] is ScriptingVNode
                      ? args[0] as ScriptingVNode
                      : const ScriptingVNode(tag: 'Text', children: ['']);
                  return ScriptingPromise(engine.presentElement(el));
                }),
                'dismiss': ScriptingHostFunction.sync((args) {
                  engine.dismissPresented(args.isNotEmpty ? args[0] : null);
                  return null;
                }),
              },
            },
    keyboardVisibleProvider: keyboardVisibleProvider,
    windowDimensionsProvider: windowDimensionsProvider,
  );
}

Future<Object?> _runExport(
  String source, {
  String exportName = 'run',
  Map<String, String> extraFiles = const <String, String>{},
}) async {
  final engine = _createTestEngine(source, extraFiles: extraFiles);
  addTearDown(engine.dispose);
  return engine.callExport(exportName);
}

List<String> _collectTexts(ScriptingVNode? node) {
  if (node == null) return const <String>[];
  final out = <String>[];
  void walk(Object? item) {
    if (item == null) return;
    if (item is String) {
      out.add(item);
      return;
    }
    if (item is ScriptingVNode) {
      for (final c in item.children) {
        walk(c);
      }
    }
  }

  walk(node);
  return out;
}

void main() {
  group('P1-A.1 TS namespace 真编译', () {
    test('basic namespace with exported const, function, and private helper', () async {
      final res = await _runExport('''
        namespace MathUtil {
          const factor = 10;
          export const base = 5;
          export function scale(n: number): number {
            return (n + base) * factor;
          }
        }
        export function run() {
          return { base: MathUtil.base, scaled: MathUtil.scale(2), secret: MathUtil.factor };
        }
      ''');
      expect(res, <String, Object?>{'base': 5, 'scaled': 70, 'secret': null});
    });

    test('nested dotted namespace A.B.C builds nested objects', () async {
      final res = await _runExport('''
        namespace App.Core.Version {
          export const major = 2;
          export const minor = 5;
          export function label() {
            return major + '.' + minor;
          }
        }
        export function run() {
          return App.Core.Version.label();
        }
      ''');
      expect(res, '2.5');
    });

    test('nested block namespace inside namespace', () async {
      final res = await _runExport('''
        namespace Outer {
          export namespace Inner {
            export const value = 42;
          }
          export const doubled = Inner.value * 2;
        }
        export function run() {
          return [Outer.Inner.value, Outer.doubled];
        }
      ''');
      expect(res, [42, 84]);
    });

    test('declaration merging across two namespace blocks', () async {
      final res = await _runExport('''
        namespace Config {
          export const host = 'localhost';
        }
        namespace Config {
          export const port = 8080;
          export function url() {
            return host + ':' + port;
          }
        }
        export function run() {
          return [Config.host, Config.port];
        }
      ''');
      expect(res, ['localhost', 8080]);
    });

    test('declaration merging function with same-name namespace', () async {
      final res = await _runExport('''
        function buildLabel(name: string) {
          return buildLabel.prefix + name + buildLabel.suffix;
        }
        namespace buildLabel {
          export const prefix = '[';
          export const suffix = ']';
        }
        export function run() {
          return {
            called: buildLabel('GrassBag'),
            prefix: buildLabel.prefix,
            type: typeof buildLabel,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'called': '[GrassBag]',
        'prefix': '[',
        'type': 'function',
      });
    });

    test('declaration merging class with same-name namespace and cross-module export', () async {
      final res = await _runExport(
        '''
        import { Box } from './box';
        export function run() {
          const b = new Box(3);
          return [b.size, Box.defaultTag, Box.createDefault().size];
        }
        ''',
        extraFiles: <String, String>{
          'box.ts': '''
            export class Box {
              size: number;
              constructor(size: number) {
                this.size = size;
              }
            }
            export namespace Box {
              export const defaultTag = 'card';
              export function createDefault() {
                return new Box(99);
              }
            }
          ''',
        },
      );
      expect(res, [3, 'card', 99]);
    });
  });

  group('P1-A.2 Generator function* / async function* / yield / yield*', () {
    test('sync generator .next() protocol and Symbol.iterator spread', () async {
      final res = await _runExport('''
        function* range(start: number, end: number) {
          for (let i = start; i < end; i++) {
            yield i;
          }
          return 'finished';
        }
        export function run() {
          const g = range(1, 4);
          const steps = [g.next(), g.next(), g.next(), g.next(), g.next()];
          const spread = [...range(10, 13)];
          const fromArr = Array.from(range(5, 8));
          return { steps, spread, fromArr };
        }
      ''');
      final map = res as Map;
      expect(map['spread'], [10, 11, 12]);
      expect(map['fromArr'], [5, 6, 7]);
      final steps = map['steps'] as List;
      expect(steps[0], <String, Object?>{'value': 1, 'done': false});
      expect(steps[1], <String, Object?>{'value': 2, 'done': false});
      expect(steps[2], <String, Object?>{'value': 3, 'done': false});
      expect(steps[3], <String, Object?>{'value': 'finished', 'done': true});
      expect(steps[4], <String, Object?>{'value': null, 'done': true});
    });

    test('two-way sync generator receives values passed into .next(val)', () async {
      final res = await _runExport('''
        function* adder() {
          const a = yield 'need-a';
          const b = yield 'need-b';
          return a + b;
        }
        export function run() {
          const g = adder();
          const s1 = g.next();
          const s2 = g.next(15);
          const s3 = g.next(27);
          return [s1.value, s2.value, s3.value, s3.done];
        }
      ''');
      expect(res, ['need-a', 'need-b', 42, true]);
    });

    test('infinite sync generator stops lazily on for..of break', () async {
      final res = await _runExport('''
        function* naturals() {
          let n = 1;
          while (true) {
            yield n++;
          }
        }
        export function run() {
          const out: number[] = [];
          for (const x of naturals()) {
            out.push(x);
            if (x >= 5) break;
          }
          return out;
        }
      ''');
      expect(res, [1, 2, 3, 4, 5]);
    });

    test('sync generator .return() runs finally block and terminates', () async {
      final res = await _runExport('''
        const log: string[] = [];
        function* gen() {
          try {
            yield 1;
            yield 2;
          } finally {
            log.push('cleaned');
          }
        }
        export function run() {
          const g = gen();
          const a = g.next();
          const b = g.return('early');
          const c = g.next();
          return { a, b, c, log };
        }
      ''');
      final map = res as Map;
      expect(map['a'], <String, Object?>{'value': 1, 'done': false});
      expect(map['b'], <String, Object?>{'value': 'early', 'done': true});
      expect(map['c'], <String, Object?>{'value': null, 'done': true});
      expect(map['log'], ['cleaned']);
    });

    test('sync generator .throw() is caught by inner try/catch', () async {
      final res = await _runExport('''
        function* resilient() {
          try {
            yield 'first';
            yield 'never';
          } catch (e) {
            yield 'caught:' + e;
          }
        }
        export function run() {
          const g = resilient();
          const s1 = g.next();
          const s2 = g.throw('boom');
          const s3 = g.next();
          return [s1.value, s2.value, s3.done];
        }
      ''');
      expect(res, ['first', 'caught:boom', true]);
    });

    test('yield* delegates to another generator and to an array', () async {
      final res = await _runExport('''
        function* inner() {
          yield 'b';
          yield 'c';
          return 'inner-ret';
        }
        function* outer() {
          yield 'a';
          const ret = yield* inner();
          yield* ['d', 'e'];
          yield ret;
        }
        export function run() {
          return [...outer()];
        }
      ''');
      expect(res, ['a', 'b', 'c', 'd', 'e', 'inner-ret']);
    });

    test('class generator method and object literal generator method', () async {
      final res = await _runExport('''
        class Sequence {
          *items() {
            yield 10;
            yield 20;
          }
        }
        const obj = {
          *letters() {
            yield 'x';
            yield 'y';
          }
        };
        export function run() {
          const seq = new Sequence();
          return { classGen: [...seq.items()], objGen: [...obj.letters()] };
        }
      ''');
      expect(res, <String, Object?>{
        'classGen': [10, 20],
        'objGen': ['x', 'y'],
      });
    });

    test('async function* supports await, yield, yield*, .next(), .return(), and .throw()', () async {
      final res = await _runExport('''
        async function* sub() {
          yield await Promise.resolve(2);
          yield await Promise.resolve(3);
        }
        async function* mainGen() {
          yield await Promise.resolve(1);
          yield* sub();
          return 'done';
        }
        async function* catchable() {
          try {
            yield 'ok';
          } catch (err) {
            yield 'recovered:' + err;
          }
        }
        export async function run() {
          const g = mainGen();
          const s1 = await g.next();
          const s2 = await g.next();
          const s3 = await g.next();
          const s4 = await g.next();

          const g2 = catchable();
          const c1 = await g2.next();
          const c2 = await g2.throw('err42');
          const c3 = await g2.return('stop');
          return {
            seq: [s1.value, s2.value, s3.value, s4.value, s4.done],
            caught: [c1.value, c2.value, c3.value, c3.done],
          };
        }
      ''');
      expect(res, <String, Object?>{
        'seq': [1, 2, 3, 'done', true],
        'caught': ['ok', 'recovered:err42', 'stop', true],
      });
    });
  });

  group('P1-A.3 for await (const x of asyncIterable)', () {
    test('for await consumes async function* generator', () async {
      final res = await _runExport('''
        async function* chunks() {
          yield await Promise.resolve('hello');
          yield await Promise.resolve(' ');
          yield await Promise.resolve('world');
        }
        export async function run() {
          let acc = '';
          for await (const c of chunks()) {
            acc += c;
          }
          return acc;
        }
      ''');
      expect(res, 'hello world');
    });

    test('for await consumes custom Symbol.asyncIterator and invokes .return() on break', () async {
      final res = await _runExport('''
        let closed = false;
        const asyncSrc = {
          [Symbol.asyncIterator]() {
            let i = 0;
            return {
              next() {
                i++;
                return Promise.resolve({ value: i * 10, done: i > 5 });
              },
              return() {
                closed = true;
                return Promise.resolve({ value: null, done: true });
              }
            };
          }
        };
        export async function run() {
          const collected: number[] = [];
          for await (const v of asyncSrc) {
            collected.push(v);
            if (v === 20) break;
          }
          return { collected, closed };
        }
      ''');
      expect(res, <String, Object?>{
        'collected': [10, 20],
        'closed': true,
      });
    });

    test('for await consumes ReadableStream via getReader().read()', () async {
      final res = await _runExport('''
        let released = false;
        const fakeStream = {
          getReader() {
            const items = ['chunk1', 'chunk2', 'chunk3'];
            let idx = 0;
            return {
              read() {
                if (idx < items.length) {
                  return Promise.resolve({ value: items[idx++], done: false });
                }
                return Promise.resolve({ value: null, done: true });
              },
              releaseLock() {
                released = true;
              }
            };
          }
        };
        export async function run() {
          const out: string[] = [];
          for await (const part of fakeStream) {
            out.push(part);
          }
          return { out, released };
        }
      ''');
      expect(res, <String, Object?>{
        'out': ['chunk1', 'chunk2', 'chunk3'],
        'released': true,
      });
    });

    test('for await awaits elements of an array of Promises', () async {
      final res = await _runExport('''
        export async function run() {
          const arr = [Promise.resolve(3), Promise.resolve(6), Promise.resolve(9)];
          let sum = 0;
          for await (const n of arr) {
            sum += n;
          }
          return sum;
        }
      ''');
      expect(res, 18);
    });
  });

  group('P1-A.4 ES2022 static { ... } initialization blocks', () {
    test('static block runs at class definition time with this === class constructor', () async {
      final res = await _runExport('''
        class Registry {
          static entries: string[] = [];
          static {
            this.entries.push('init-1');
            this.ready = true;
          }
          static ready = false;
        }
        export function run() {
          return { entries: Registry.entries, ready: Registry.ready };
        }
      ''');
      // `static ready = false` declared AFTER static block overwrites it in declaration order!
      expect(res, <String, Object?>{
        'entries': ['init-1'],
        'ready': false,
      });
    });

    test('interleaved static fields and multiple static blocks execute in exact declaration order', () async {
      final res = await _runExport('''
        const order: string[] = [];
        class Pipeline {
          static a = (order.push('field-a'), 2);
          static {
            order.push('block-1');
            this.b = this.a * 10;
          }
          static c = (order.push('field-c'), 5);
          static {
            order.push('block-2');
            this.total = this.b + this.c;
          }
        }
        export function run() {
          return { order, total: Pipeline.total };
        }
      ''');
      expect(res, <String, Object?>{
        'order': ['field-a', 'block-1', 'field-c', 'block-2'],
        'total': 25,
      });
    });

    test('static block can read and write static private fields', () async {
      final res = await _runExport('''
        class Counter {
          static #seed = 100;
          static {
            this.#seed += 23;
          }
          static getSeed() {
            return this.#seed;
          }
        }
        export function run() {
          return Counter.getSeed();
        }
      ''');
      expect(res, 123);
    });
  });

  group('P1-A.5 Private fields #field / this.#field / #method()', () {
    test('private #value is strictly isolated from public value on the same instance', () async {
      final res = await _runExport('''
        class Vault {
          #value = 100;
          value = 1;
          getSecret() {
            return this.#value;
          }
          bumpSecret(delta: number) {
            this.#value += delta;
          }
        }
        export function run() {
          const v = new Vault();
          v.value = 999;
          v.bumpSecret(23);
          return { pub: v.value, priv: v.getSecret() };
        }
      ''');
      expect(res, <String, Object?>{'pub': 999, 'priv': 123});
    });

    test('private fields are hidden from Object.keys, Object.entries, for..in, and JSON.stringify', () async {
      final res = await _runExport('''
        class Account {
          #pin = '0000';
          owner = 'Alice';
          check(p: string) {
            return this.#pin === p;
          }
        }
        export function run() {
          const acc = new Account();
          const forInKeys: string[] = [];
          for (const k in acc) forInKeys.push(k);
          return {
            keys: Object.keys(acc),
            forInKeys,
            json: JSON.stringify(acc),
            ok: acc.check('0000'),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'keys': ['owner'],
        'forInKeys': ['owner'],
        'json': '{"owner":"Alice"}',
        'ok': true,
      });
    });

    test('private methods and private getters/setters work cleanly', () async {
      final res = await _runExport('''
        class Wallet {
          #cents = 0;
          #format(n: number) {
            return '\$' + (n / 100).toFixed(2);
          }
          get #balance() {
            return this.#cents;
          }
          set #balance(v: number) {
            this.#cents = v;
          }
          deposit(c: number) {
            this.#balance = this.#balance + c;
          }
          display() {
            return this.#format(this.#balance);
          }
        }
        export function run() {
          const w = new Wallet();
          w.deposit(250);
          w.deposit(75);
          return w.display();
        }
      ''');
      expect(res, '\$3.25');
    });

    test('static private fields and static private methods', () async {
      final res = await _runExport('''
        class IdGen {
          static #seq = 0;
          static #next() {
            this.#seq += 1;
            return 'id-' + this.#seq;
          }
          static create() {
            return this.#next();
          }
        }
        export function run() {
          return [IdGen.create(), IdGen.create()];
        }
      ''');
      expect(res, ['id-1', 'id-2']);
    });

    test('private field optional chaining and #field in obj brand check', () async {
      final res = await _runExport('''
        class Token {
          #secret = 'xyz';
          static hasSecret(obj: any) {
            return #secret in obj;
          }
          static readSecret(obj: any) {
            return obj?.#secret ?? 'none';
          }
        }
        export function run() {
          const t = new Token();
          return {
            hasOnToken: Token.hasSecret(t),
            hasOnPlain: Token.hasSecret({ secret: 'fake' }),
            readOnToken: Token.readSecret(t),
            readOnNull: Token.readSecret(null),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'hasOnToken': true,
        'hasOnPlain': false,
        'readOnToken': 'xyz',
        'readOnNull': 'none',
      });
    });
  });

  group('P1-A.6 TS Decorators @dec / @dec(...)', () {
    test('class decorator and decorator factory mutate class metadata', () async {
      final res = await _runExport('''
        function sealed(target: any) {
          target.sealed = true;
        }
        function tag(name: string) {
          return function (target: any) {
            target.tag = name;
          };
        }
        @sealed
        @tag('v2')
        class Service {}
        export function run() {
          return { sealed: Service.sealed, tag: Service.tag };
        }
      ''');
      expect(res, <String, Object?>{'sealed': true, 'tag': 'v2'});
    });

    test('class decorator can replace class constructor', () async {
      final res = await _runExport('''
        function withDefaultName(Base: any) {
          return class extends Base {
            extra = 'wrapped';
          };
        }
        @withDefaultName
        class Item {
          base = 'orig';
        }
        export function run() {
          const it = new Item();
          return [it.base, it.extra];
        }
      ''');
      expect(res, ['orig', 'wrapped']);
    });

    test('method decorator wraps method invocation and preserves this', () async {
      final res = await _runExport('''
        function multiply(factor: number) {
          return function (target: any, key: string, descriptor: any) {
            const orig = descriptor.value;
            descriptor.value = function (...args: any[]) {
              return orig.apply(this, args) * factor;
            };
            return descriptor;
          };
        }
        class Calc {
          offset = 5;
          @multiply(3)
          add(x: number) {
            return this.offset + x;
          }
        }
        export function run() {
          const c = new Calc();
          return c.add(4);
        }
      ''');
      expect(res, 27);
    });

    test('stacked decorators apply bottom-up per TC39/TS spec', () async {
      final res = await _runExport('''
        const trace: string[] = [];
        function first() {
          trace.push('eval-first');
          return function (target: any, key: string, desc: any) {
            trace.push('apply-first');
            const orig = desc.value;
            desc.value = function () {
              return 'first(' + orig.call(this) + ')';
            };
            return desc;
          };
        }
        function second() {
          trace.push('eval-second');
          return function (target: any, key: string, desc: any) {
            trace.push('apply-second');
            const orig = desc.value;
            desc.value = function () {
              return 'second(' + orig.call(this) + ')';
            };
            return desc;
          };
        }
        class Greeter {
          @first()
          @second()
          hi() {
            return 'ok';
          }
        }
        export function run() {
          return { trace, out: new Greeter().hi() };
        }
      ''');
      expect(res, <String, Object?>{
        'trace': ['eval-first', 'eval-second', 'apply-second', 'apply-first'],
        'out': 'first(second(ok))',
      });
    });

    test('property decorator and decorated exported class', () async {
      final res = await _runExport('''
        function uppercase(target: any, key: string) {
          const backing = '__' + key;
          Object.defineProperty(target, key, {
            get() {
              return this[backing];
            },
            set(v: string) {
              this[backing] = String(v).toUpperCase();
            },
            enumerable: true,
            configurable: true,
          });
        }
        function markExported(cls: any) {
          cls.exportedMark = 'yes';
        }
        @markExported
        export class User {
          @uppercase
          name = 'alice';
        }
        export function run() {
          const u = new User();
          return { name: u.name, mark: User.exportedMark };
        }
      ''');
      expect(res, <String, Object?>{'name': 'ALICE', 'mark': 'yes'});
    });
  });

  group('P1-A.7 Proxy & Reflect', () {
    test('Proxy get and set traps with Reflect forwarding', () async {
      final res = await _runExport('''
        const log: string[] = [];
        const target: any = { count: 1 };
        const p = new Proxy(target, {
          get(t, prop, receiver) {
            log.push('get:' + prop);
            return Reflect.get(t, prop, receiver);
          },
          set(t, prop, value, receiver) {
            log.push('set:' + prop + '=' + value);
            return Reflect.set(t, prop, value * 2, receiver);
          }
        });
        export function run() {
          const initial = p.count;
          p.count = 5;
          const after = p.count;
          return { initial, after, raw: target.count, log };
        }
      ''');
      expect(res, <String, Object?>{
        'initial': 1,
        'after': 10,
        'raw': 10,
        'log': ['get:count', 'set:count=5', 'get:count'],
      });
    });

    test('Proxy has and deleteProperty traps', () async {
      final res = await _runExport('''
        const target: any = { _secret: 1, visible: 2 };
        const p = new Proxy(target, {
          has(t, prop) {
            if (String(prop).startsWith('_')) return false;
            return Reflect.has(t, prop);
          },
          deleteProperty(t, prop) {
            if (String(prop).startsWith('_')) return false;
            return Reflect.deleteProperty(t, prop);
          }
        });
        export function run() {
          const hasSecret = '_secret' in p;
          const hasVisible = 'visible' in p;
          const delSecret = delete p._secret;
          const delVisible = delete p.visible;
          return {
            hasSecret,
            hasVisible,
            delSecret,
            delVisible,
            stillSecret: '_secret' in target,
            stillVisible: 'visible' in target,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'hasSecret': false,
        'hasVisible': true,
        'delSecret': false,
        'delVisible': true,
        'stillSecret': true,
        'stillVisible': false,
      });
    });

    test('Proxy ownKeys trap controls Object.keys, Reflect.ownKeys, and for..in', () async {
      final res = await _runExport('''
        const p = new Proxy({ a: 1, _b: 2, c: 3 }, {
          ownKeys(t) {
            return Reflect.ownKeys(t).filter((k: string) => !k.startsWith('_'));
          }
        });
        export function run() {
          const loopKeys: string[] = [];
          for (const k in p) loopKeys.push(k);
          return {
            objKeys: Object.keys(p),
            refKeys: Reflect.ownKeys(p),
            loopKeys,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'objKeys': ['a', 'c'],
        'refKeys': ['a', 'c'],
        'loopKeys': ['a', 'c'],
      });
    });

    test('Proxy apply and construct traps', () async {
      final res = await _runExport('''
        function sum(a: number, b: number) {
          return a + b;
        }
        const sumProxy = new Proxy(sum, {
          apply(target, thisArg, args) {
            return Reflect.apply(target, thisArg, args) * 10;
          }
        });
        class Point {
          x: number;
          y: number;
          constructor(x: number, y: number) {
            this.x = x;
            this.y = y;
          }
        }
        const PointProxy = new Proxy(Point, {
          construct(target, args) {
            const inst = Reflect.construct(target, args);
            inst.tagged = true;
            return inst;
          }
        });
        export function run() {
          const pt = new PointProxy(3, 4);
          return {
            applied: sumProxy(2, 5),
            point: [pt.x, pt.y, pt.tagged],
            typeofFnProxy: typeof sumProxy,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'applied': 70,
        'point': [3, 4, true],
        'typeofFnProxy': 'function',
      });
    });

    test('Proxy.revocable throws TypeError after revoke()', () async {
      final res = await _runExport('''
        export function run() {
          const { proxy, revoke } = Proxy.revocable({ a: 1 }, {});
          const before = proxy.a;
          revoke();
          let errName = '';
          try {
            const _ = proxy.a;
          } catch (e: any) {
            errName = e.name;
          }
          return { before, errName };
        }
      ''');
      expect(res, <String, Object?>{'before': 1, 'errName': 'TypeError'});
    });

    test('Reflect standalone methods work on plain objects and functions', () async {
      final res = await _runExport('''
        export function run() {
          const obj: any = { x: 1 };
          Reflect.defineProperty(obj, 'y', { value: 2, enumerable: true, writable: true, configurable: true });
          const desc = Reflect.getOwnPropertyDescriptor(obj, 'y');
          Reflect.set(obj, 'x', 10);
          const hasY = Reflect.has(obj, 'y');
          const deleted = Reflect.deleteProperty(obj, 'y');
          return {
            x: Reflect.get(obj, 'x'),
            descVal: desc?.value,
            hasY,
            deleted,
            keys: Reflect.ownKeys(obj),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'x': 10,
        'descVal': 2,
        'hasY': true,
        'deleted': true,
        'keys': ['x'],
      });
    });
  });

  group('P1-A.8 WeakMap & WeakSet', () {
    test('WeakMap supports set, get, has, delete, null values, and iterable init', () async {
      final res = await _runExport('''
        export function run() {
          const k1 = { id: 1 };
          const k2 = { id: 2 };
          const wm = new WeakMap([[k1, 'alpha']]);
          wm.set(k2, null);
          const before = {
            v1: wm.get(k1),
            has1: wm.has(k1),
            has2: wm.has(k2),
            v2: wm.get(k2),
            isInst: wm instanceof WeakMap,
            tag: Object.prototype.toString.call(wm),
          };
          const del1 = wm.delete(k1);
          const delAgain = wm.delete(k1);
          return { before, del1, delAgain, has1After: wm.has(k1) };
        }
      ''');
      expect(res, <String, Object?>{
        'before': <String, Object?>{
          'v1': 'alpha',
          'has1': true,
          'has2': true,
          'v2': null,
          'isInst': true,
          'tag': '[object WeakMap]',
        },
        'del1': true,
        'delAgain': false,
        'has1After': false,
      });
    });

    test('WeakSet supports add, has, delete, iterable init, and identity semantics', () async {
      final res = await _runExport('''
        export function run() {
          const a = { n: 1 };
          const b = { n: 1 };
          const ws = new WeakSet([a]);
          const hasA = ws.has(a);
          const hasB = ws.has(b);
          ws.add(b);
          const hasBAfter = ws.has(b);
          const delA = ws.delete(a);
          return {
            hasA,
            hasB,
            hasBAfter,
            delA,
            hasAAfter: ws.has(a),
            isInst: ws instanceof WeakSet,
            tag: Object.prototype.toString.call(ws),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'hasA': true,
        'hasB': false,
        'hasBAfter': true,
        'delA': true,
        'hasAAfter': false,
        'isInst': true,
        'tag': '[object WeakSet]',
      });
    });

    test('WeakMap and WeakSet reject primitive keys with TypeError on write', () async {
      final res = await _runExport('''
        export function run() {
          const wm = new WeakMap();
          const ws = new WeakSet();
          let wmErr = '';
          let wsErr = '';
          try {
            wm.set('bad' as any, 1);
          } catch (e: any) {
            wmErr = e.name;
          }
          try {
            ws.add(123 as any);
          } catch (e: any) {
            wsErr = e.name;
          }
          return {
            wmErr,
            wsErr,
            wmHasPrim: wm.has('bad' as any),
            wsHasPrim: ws.has(123 as any),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'wmErr': 'TypeError',
        'wsErr': 'TypeError',
        'wmHasPrim': false,
        'wsHasPrim': false,
      });
    });
  });

  group('P1-A.9 Object.defineProperty / defineProperties / getOwnPropertyDescriptor', () {
    test('defineProperty enforces enumerable: false and writable: false', () async {
      final res = await _runExport('''
        export function run() {
          const obj: any = { pub: 1 };
          Object.defineProperty(obj, 'hidden', {
            value: 42,
            enumerable: false,
            writable: false,
            configurable: false,
          });
          obj.hidden = 999;
          const delRes = delete obj.hidden;
          const forInKeys: string[] = [];
          for (const k in obj) forInKeys.push(k);
          return {
            val: obj.hidden,
            delRes,
            keys: Object.keys(obj),
            forInKeys,
            ownNames: Object.getOwnPropertyNames(obj),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'val': 42,
        'delRes': false,
        'keys': ['pub'],
        'forInKeys': ['pub'],
        'ownNames': ['pub', 'hidden'],
      });
    });

    test('defineProperty accessor get/set and getOwnPropertyDescriptor', () async {
      final res = await _runExport('''
        export function run() {
          let internal = 10;
          const obj: any = {};
          Object.defineProperty(obj, 'score', {
            get() {
              return internal;
            },
            set(v: number) {
              internal = v * 2;
            },
            enumerable: true,
            configurable: true,
          });
          const initial = obj.score;
          obj.score = 25;
          const desc = Object.getOwnPropertyDescriptor(obj, 'score');
          return {
            initial,
            after: obj.score,
            hasGet: typeof desc?.get === 'function',
            hasSet: typeof desc?.set === 'function',
            enumerable: desc?.enumerable,
            keys: Object.keys(obj),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'initial': 10,
        'after': 50,
        'hasGet': true,
        'hasSet': true,
        'enumerable': true,
        'keys': ['score'],
      });
    });

    test('Object.defineProperties defines multiple properties at once', () async {
      final res = await _runExport('''
        export function run() {
          const obj: any = {};
          Object.defineProperties(obj, {
            a: { value: 1, enumerable: true, writable: true },
            b: { value: 2, enumerable: false, writable: false },
          });
          return { a: obj.a, b: obj.b, keys: Object.keys(obj) };
        }
      ''');
      expect(res, <String, Object?>{
        'a': 1,
        'b': 2,
        'keys': ['a'],
      });
    });

    test('Object.getOwnPropertyDescriptor on plain object, missing key, and Array.length', () async {
      final res = await _runExport('''
        export function run() {
          const obj = { x: 7 };
          const dx = Object.getOwnPropertyDescriptor(obj, 'x');
          const dMissing = Object.getOwnPropertyDescriptor(obj, 'nope');
          const dArrLen = Object.getOwnPropertyDescriptor([1, 2, 3], 'length');
          return {
            xVal: dx?.value,
            xEnum: dx?.enumerable,
            xWritable: dx?.writable,
            missing: dMissing,
            arrLen: dArrLen?.value,
            arrLenEnum: dArrLen?.enumerable,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'xVal': 7,
        'xEnum': true,
        'xWritable': true,
        'missing': null,
        'arrLen': 3,
        'arrLenEnum': false,
      });
    });
  });

  group('P1-A.10 RegExp named capture groups (?<name>...) & flags', () {
    test('RegExp.exec populates match.groups, match.index, and match.input', () async {
      final res = await _runExport(r'''
        export function run() {
          const re = /(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})/;
          const m = re.exec('date: 2026-12-19 ok');
          return {
            full: m[0],
            g1: m[1],
            year: m.groups.year,
            month: m.groups.month,
            day: m.groups.day,
            index: m.index,
            input: m.input,
          };
        }
      ''');
      expect(res, <String, Object?>{
        'full': '2026-12-19',
        'g1': '2026',
        'year': '2026',
        'month': '12',
        'day': '19',
        'index': 6,
        'input': 'date: 2026-12-19 ok',
      });
    });

    test('String.prototype.match and matchAll expose named .groups', () async {
      final res = await _runExport(r'''
        export function run() {
          const single = 'user=alice'.match(/(?<key>\w+)=(?<val>\w+)/);
          const all = Array.from('a=1 b=2'.matchAll(/(?<k>\w+)=(?<v>\d+)/g));
          return {
            singleKey: single.groups.key,
            singleVal: single.groups.val,
            pairs: all.map((m: any) => m.groups.k + ':' + m.groups.v),
          };
        }
      ''');
      expect(res, <String, Object?>{
        'singleKey': 'user',
        'singleVal': 'alice',
        'pairs': ['a:1', 'b:2'],
      });
    });

    test('String.prototype.replace supports \$<name> templates and callback groups arg', () async {
      final res = await _runExport(r'''
        export function run() {
          const s1 = '2026-12-19'.replace(/(?<y>\d{4})-(?<m>\d{2})-(?<d>\d{2})/, '$<d>/$<m>/$<y>');
          const s2 = 'foo=3 bar=4'.replace(/(?<k>\w+)=(?<v>\d+)/g, (...args: any[]) => {
            const groups = args[args.length - 1];
            return groups.k + ':' + (Number(groups.v) * 10);
          });
          return { s1, s2 };
        }
      ''');
      expect(res, <String, Object?>{
        's1': '19/12/2026',
        's2': 'foo:30 bar:40',
      });
    });

    test('RegExp flags s/u/y/g/i/m and stateful lastIndex', () async {
      final res = await _runExport(r'''
        export function run() {
          const reDotAll = /a.b/s;
          const reSticky = /\d+/y;
          reSticky.lastIndex = 4;
          const stickyHit = reSticky.exec('abc 42 xyz');
          const stickyNext = reSticky.exec('abc 42 xyz');
          const reGlobal = /\w+/g;
          const g1 = reGlobal.exec('one two');
          const g2 = reGlobal.exec('one two');
          const g3 = reGlobal.exec('one two');
          return {
            dotAllFlag: reDotAll.dotAll,
            dotAllMatch: reDotAll.test('a\nb'),
            stickyFlag: reSticky.sticky,
            stickyHit: stickyHit?.[0],
            stickyNext,
            globalMatches: [g1?.[0], g2?.[0], g3],
          };
        }
      ''');
      expect(res, <String, Object?>{
        'dotAllFlag': true,
        'dotAllMatch': true,
        'stickyFlag': true,
        'stickyHit': '42',
        'stickyNext': null,
        'globalMatches': ['one', 'two', null],
      });
    });
  });

  group('P1-A.11 Reactive Hooks & Unmount Cleanup', () {
    test('useKeyboardVisible reacts to viewport keyboard visibility updates and notifies listeners', () async {
      final engine = _createTestEngine('''
        import { useKeyboardVisible } from 'scripting';
        export default function App() {
          const kb = useKeyboardVisible();
          return <Text>{kb ? 'kb:open' : 'kb:closed'}</Text>;
        }
      ''');
      addTearDown(engine.dispose);

      var notifyCount = 0;
      engine.addListener(() => notifyCount++);
      await engine.start();

      expect(_collectTexts(engine.renderResolvedTree()), ['kb:closed']);
      final before = notifyCount;

      engine.updateViewportMetrics(keyboardVisible: true);
      await Future<void>.delayed(Duration.zero);
      expect(notifyCount, greaterThan(before));
      expect(_collectTexts(engine.renderResolvedTree()), ['kb:open']);

      engine.updateViewportMetrics(keyboardVisible: false);
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['kb:closed']);
    });

    testWidgets('useKeyboardVisible and useWindowDimensions react to Flutter viewInsets and physicalSize changes',
        (tester) async {
      tester.view.devicePixelRatio = 2.0;
      tester.view.physicalSize = const Size(780, 1688);
      tester.view.viewInsets = FakeViewPadding.zero;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewInsets();
      });

      final engine = _createTestEngine('''
        import { useKeyboardVisible, useWindowDimensions } from 'scripting';
        export default function App() {
          const kb = useKeyboardVisible();
          const dims = useWindowDimensions();
          return <Text>{dims.width + 'x' + dims.height + ':' + (kb ? 'kb' : 'no-kb')}</Text>;
        }
      ''');
      addTearDown(engine.dispose);

      await engine.start();
      expect(_collectTexts(engine.renderResolvedTree()), ['390x844:no-kb']);

      // Simulate keyboard opening + landscape rotation via Flutter platform metrics
      tester.view.viewInsets = const FakeViewPadding(bottom: 600);
      tester.view.physicalSize = const Size(1688, 780);
      await tester.pump();
      await tester.pump(Duration.zero);

      expect(_collectTexts(engine.renderResolvedTree()), ['844x390:kb']);
    });

    test('useWindowDimensions reacts to updateViewportMetrics rotation/split-screen', () async {
      final engine = _createTestEngine('''
        import { useWindowDimensions } from 'scripting';
        export default function App() {
          const { width, height, scale } = useWindowDimensions();
          return <Text>{width + 'x' + height + '@' + scale}</Text>;
        }
      ''');
      addTearDown(engine.dispose);

      await engine.start();
      engine.updateViewportMetrics(width: 414, height: 896, scale: 3);
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['414x896@3']);

      engine.updateViewportMetrics(width: 1024, height: 768, scale: 2);
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['1024x768@2']);
    });

    test('useAgentResponse is truly reactive across idle -> loading -> done -> cancel -> reset', () async {
      final firstCompleter = Completer<String>();
      final secondCompleter = Completer<String>();
      var callNum = 0;

      final engine = _createTestEngine(
        '''
        import { useAgentResponse } from 'scripting';
        let latestAgent: any = null;
        export default function App() {
          const agent = useAgentResponse();
          latestAgent = agent;
          return <Text>{agent.status + ':' + agent.text + ':' + (agent.loading ? '1' : '0')}</Text>;
        }
        export function triggerSend(q: string) {
          return latestAgent.send(q);
        }
        export function triggerCancel() {
          latestAgent.cancel();
        }
        export function triggerReset() {
          latestAgent.reset();
        }
        ''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'GrassBag': <String, Object?>{
            'ai': <String, Object?>{
              'ask': ScriptingHostFunction.async((_) async {
                callNum++;
                return callNum == 1 ? firstCompleter.future : secondCompleter.future;
              }),
            },
          },
        },
      );
      addTearDown(engine.dispose);

      await engine.start();
      expect(_collectTexts(engine.renderResolvedTree()), ['idle::0']);

      // Start first request -> immediately transitions to loading
      final p1 = engine.callExport('triggerSend', args: ['hello']);
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['loading::1']);

      // Complete first request -> transitions to done with text
      firstCompleter.complete('world');
      await p1;
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['done:world:0']);

      // Start second request then cancel before it resolves -> stays cancelled
      final p2 = engine.callExport('triggerSend', args: ['second']);
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['loading::1']);

      await engine.callExport('triggerCancel');
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['cancelled::0']);

      secondCompleter.complete('stale-ignored');
      await p2;
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['cancelled::0']);

      // Reset returns to idle
      await engine.callExport('triggerReset');
      await Future<void>.delayed(Duration.zero);
      expect(_collectTexts(engine.renderResolvedTree()), ['idle::0']);
    });

    test('Navigation push/pop executes useEffect unmount cleanup and prevents timer leaks', () async {
      final engine = _createTestEngine('''
        import { useEffect, Navigation } from 'scripting';
        const events: string[] = [];

        function DetailPage({ id }: { id: string }) {
          useEffect(() => {
            events.push('mount:' + id);
            const timer = setInterval(() => {}, 5000);
            return () => {
              clearInterval(timer);
              events.push('unmount:' + id);
            };
          }, []);
          return <Text>{'detail:' + id}</Text>;
        }

        function HomePage() {
          useEffect(() => {
            events.push('mount:home');
            return () => events.push('unmount:home');
          }, []);
          return <Text>home</Text>;
        }

        export default HomePage;
        export function pushDetail(id: string) {
          Navigation.present(<DetailPage id={id} />);
        }
        export function popDetail() {
          Navigation.dismiss();
        }
        export function getEvents() {
          return events;
        }
      ''');
      addTearDown(engine.dispose);

      await engine.start();
      expect(_collectTexts(engine.renderResolvedTree()), ['home']);
      await Future<void>.delayed(Duration.zero);
      expect(await engine.callExport('getEvents'), ['mount:home']);

      // Push Detail #1
      await engine.callExport('pushDetail', args: ['A']);
      expect(_collectTexts(engine.renderResolvedTree()), ['detail:A']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.activeTimerCount, 1);

      // Push same component Detail #2 on top of Detail #1
      await engine.callExport('pushDetail', args: ['B']);
      expect(_collectTexts(engine.renderResolvedTree()), ['detail:B']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.activeTimerCount, 1);

      // Pop Detail #2 -> unmount:B runs immediately & timer is cleared!
      await engine.callExport('popDetail');
      await Future<void>.delayed(Duration.zero);
      expect(engine.activeTimerCount, 0);
      final eventsAfterPopB = (await engine.callExport('getEvents')) as List;
      expect(eventsAfterPopB, contains('unmount:B'));

      // Pop Detail #1 -> back to home
      await engine.callExport('popDetail');
      expect(_collectTexts(engine.renderResolvedTree()), ['home']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.activeTimerCount, 0);
    });

    test('Controlled TabView switching tabs unmounts inactive tab useEffect cleanups', () async {
      final engine = _createTestEngine('''
        import { useState, useEffect } from 'scripting';
        const log: string[] = [];
        let switchTab: any = null;

        function TabA() {
          useEffect(() => {
            log.push('mount:A');
            const id = setInterval(() => {}, 10000);
            return () => {
              clearInterval(id);
              log.push('unmount:A');
            };
          }, []);
          return <Text>Tab A Body</Text>;
        }

        function TabB() {
          useEffect(() => {
            log.push('mount:B');
            const id = setInterval(() => {}, 10000);
            return () => {
              clearInterval(id);
              log.push('unmount:B');
            };
          }, []);
          return <Text>Tab B Body</Text>;
        }

        export default function App() {
          const [tab, setTab] = useState(0);
          switchTab = setTab;
          return (
            <TabView selection={tab}>
              <VStack title="First" value={0}><TabA /></VStack>
              <VStack title="Second" value={1}><TabB /></VStack>
            </TabView>
          );
        }

        export function selectTab(i: number) {
          switchTab(i);
        }
        export function getLog() {
          return log;
        }
      ''');
      addTearDown(engine.dispose);

      await engine.start();
      // Initially Tab 0 is active
      expect(_collectTexts(engine.renderResolvedTree()), ['Tab A Body']);
      await Future<void>.delayed(Duration.zero);
      expect(await engine.callExport('getLog'), ['mount:A']);
      expect(engine.activeTimerCount, 1);

      // Switch to Tab 1 -> TabA unmounts (cleanup clears its timer), TabB mounts
      await engine.callExport('selectTab', args: [1]);
      expect(_collectTexts(engine.renderResolvedTree()), ['Tab B Body']);
      await Future<void>.delayed(Duration.zero);
      expect(await engine.callExport('getLog'), ['mount:A', 'unmount:A', 'mount:B']);
      expect(engine.activeTimerCount, 1);

      // Switch back to Tab 0 -> TabB unmounts, TabA remounts cleanly
      await engine.callExport('selectTab', args: [0]);
      expect(_collectTexts(engine.renderResolvedTree()), ['Tab A Body']);
      await Future<void>.delayed(Duration.zero);
      expect(await engine.callExport('getLog'), ['mount:A', 'unmount:A', 'mount:B', 'unmount:B', 'mount:A']);
      expect(engine.activeTimerCount, 1);
    });
  });
}
