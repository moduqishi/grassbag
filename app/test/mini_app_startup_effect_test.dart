import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

Future<GbMiniAppTestReport> _checkStartup({
  required String hooks,
  String selfTest = '',
}) {
  return GbMiniAppTestRunner.runFullSuite(
    GbMiniAppPackage(
      id: 'counter-fixture',
      name: 'Counter fixture',
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'main',
      pages: const {},
      files: {
        'index.tsx': '''
import { Button, Storage, Text, VStack, useEffect, useState } from "scripting";
export default function App() {
  const [n, setN] = useState(0);
  $hooks
  return <VStack>
    <Text>{'Count: ' + String(n)}</Text>
    <Button title="Increase" action={() => setN(n + 1)} />
  </VStack>;
}
$selfTest
''',
      },
    ),
  );
}

void main() {
  for (final hasSelfTest in [false, true]) {
    test('reports mount errors before evaluating self-tests ($hasSelfTest)',
        () async {
      final report = await _checkStartup(
        hooks: 'useEffect(() => { setN(Storage.getString("count")); }, []);',
        selfTest:
            hasSelfTest ? 'export function runTests() { return true; }' : '',
      );

      expect(report.passed, isFalse, reason: report.toAiFeedbackMarkdown());
      expect(report.syntaxErrors, isEmpty);
      expect(report.renderedNodeCount, greaterThan(0));
      expect(report.consoleErrors.single, contains('useEffect'));
      expect(report.consoleErrors.single, contains('Storage.getString'));
      final diagnosis =
          report.checks.singleWhere((c) => c.id == 'console_errors');
      expect(diagnosis.stage, 'runtime');
      expect(diagnosis.isFail, isTrue);
      final selfTests = report.checks.where((c) => c.stage == 'custom_test');
      if (hasSelfTest) {
        expect(selfTests.single.isPass, isTrue);
      } else {
        expect(selfTests, isEmpty);
      }
      expect(
          report.toAiFeedbackMarkdown(), isNot(contains('TEST_CONSOLE_ERROR')));
    });
  }

  test('captures an immediate rejected startup promise', () async {
    final report = await _checkStartup(
      hooks: 'useEffect(async () => { await Promise.resolve(1); '
          'throw new Error("startup counter could not load"); }, []);',
    );
    expect(report.passed, isFalse, reason: report.toAiFeedbackMarkdown());
    expect(report.consoleErrors.single,
        contains('startup counter could not load'));
  });

  test('a later startup effect clearing the console cannot hide failure',
      () async {
    final report = await _checkStartup(
      hooks: 'useEffect(() => { console.error("erased fixture"); }, []); '
          'useEffect(() => { console.clear(); }, []);',
    );
    expect(report.passed, isFalse, reason: report.toAiFeedbackMarkdown());
    expect(report.consoleErrors, isEmpty);
    expect(report.checks.singleWhere((c) => c.id == 'console_errors').isFail,
        isTrue);
    expect(report.toAiFeedbackMarkdown(), isNot(contains('erased fixture')));
  });

  test('a healthy or still-pending mount effect does not block headless checks',
      () async {
    final report = await _checkStartup(
      hooks: 'useEffect(() => { setN(Storage.get("count") || 0); }, []); '
          'useEffect(() => new Promise(() => {}), []);',
      selfTest: 'export function runTests() { return true; }',
    );
    expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());
    expect(report.consoleErrors, isEmpty);
  });
}
