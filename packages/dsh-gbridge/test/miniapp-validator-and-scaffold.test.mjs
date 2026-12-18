import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { inflateRawSync } from 'node:zlib';

import { validateMiniAppProject } from '../lib/miniapp-validator.js';
import { scaffoldMiniAppProject, SCAFFOLD_TEMPLATES } from '../lib/miniapp-scaffold.js';
import { packageMiniAppFiles, PACKAGE_LIMITS, crc32 } from '../lib/miniapp-packager.js';

function readZipEntries(buf) {
  assert.ok(Buffer.isBuffer(buf) && buf.length >= 22, 'expected valid ZIP buffer');
  assert.equal(buf.readUInt32LE(0), 0x04034b50, 'missing ZIP local file header signature');
  const eocdOff = buf.length - 22;
  assert.equal(buf.readUInt32LE(eocdOff), 0x06054b50, 'missing ZIP EOCD signature');
  const count = buf.readUInt16LE(eocdOff + 10);
  const cdSize = buf.readUInt32LE(eocdOff + 12);
  const cdOff = buf.readUInt32LE(eocdOff + 16);
  assert.equal(cdOff + cdSize, eocdOff);

  const out = new Map();
  let pos = cdOff;
  for (let i = 0; i < count; i++) {
    assert.equal(buf.readUInt32LE(pos), 0x02014b50, 'missing ZIP central directory signature');
    const flags = buf.readUInt16LE(pos + 8);
    const method = buf.readUInt16LE(pos + 10);
    const expectedCrc = buf.readUInt32LE(pos + 16);
    const compSize = buf.readUInt32LE(pos + 20);
    const uncompSize = buf.readUInt32LE(pos + 24);
    const nameLen = buf.readUInt16LE(pos + 28);
    const extraLen = buf.readUInt16LE(pos + 30);
    const commentLen = buf.readUInt16LE(pos + 32);
    const localOff = buf.readUInt32LE(pos + 42);
    const name = buf.subarray(pos + 46, pos + 46 + nameLen).toString('utf8');

    assert.equal(buf.readUInt32LE(localOff), 0x04034b50);
    assert.equal(buf.readUInt16LE(localOff + 6), flags);
    assert.equal(buf.readUInt16LE(localOff + 8), method);
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    const comp = buf.subarray(dataStart, dataStart + compSize);
    const raw = method === 0 ? comp : inflateRawSync(comp);
    assert.equal(raw.length, uncompSize, `size mismatch for ${name}`);
    assert.equal(crc32(raw), expectedCrc, `CRC32 mismatch for ${name}`);
    out.set(name, raw);
    pos += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}

function baseProject(tsx, manifestPatch = {}, extraFiles = {}) {
  const manifest = {
    id: 'demo-app',
    name: '示例应用',
    entryFile: 'index.tsx',
    permissions: ['storage'],
    theme: { preset: 'liquidGlass', glassBlur: 18, glassOpacity: 0.78, radiusScale: 1.0 },
    ...manifestPatch,
  };
  return {
    'script.json': JSON.stringify(manifest, null, 2),
    'index.tsx': tsx,
    ...extraFiles,
  };
}

// --- 1. Scaffold templates & self-validation (7 tests) ---

for (const template of SCAFFOLD_TEMPLATES) {
  test(`scaffold template "${template}" generates valid files and passes strict validation with 0 errors and 0 designWarnings`, () => {
    const res = scaffoldMiniAppProject({ template });
    assert.equal(res.ok, true);
    assert.equal(res.template, template);
    assert.equal(res.entryFile, 'index.tsx');
    assert.ok(res.files['script.json']);
    assert.ok(res.files['index.tsx']);
    assert.ok(res.files['tests/smoke.test.ts']);
    assert.match(res.files['tests/smoke.test.ts'], /export function runTests\s*\(/);

    const check = validateMiniAppProject({
      files: res.files,
      entryFile: res.entryFile,
      strictDesignAudit: true,
    });
    assert.equal(check.ok, true, `unexpected diagnostics for ${template}: ${JSON.stringify(check)}`);
    assert.equal(check.errors.length, 0);
    assert.equal(check.warnings.length, 0);
    assert.equal(check.designWarnings.length, 0);
    assert.ok(check.stats.durationMs < 200);
  });
}

test('scaffold supports custom name, description, icon, themePreset, accentColor, and includeSkill=true', () => {
  const res = scaffoldMiniAppProject({
    template: 'liquid-glass-tool',
    name: 'Focus Flow',
    description: 'Custom focus app',
    icon: 'timer',
    themePreset: 'minimalFlat',
    accentColor: '#10B981',
    includeSkill: true,
  });
  assert.equal(res.ok, true);
  assert.equal(res.appId, 'focus-flow');
  assert.equal(res.manifest.theme.preset, 'minimalFlat');
  assert.equal(res.manifest.theme.accentColor, '#10B981');
  assert.ok(res.files['skills.ts']);
  assert.equal(res.manifest.skills.length, 1);

  const check = validateMiniAppProject({ files: res.files, strictDesignAudit: true });
  assert.equal(check.ok, true, JSON.stringify(check));
  assert.equal(check.errors.length, 0);
  assert.equal(check.designWarnings.length, 0);
});

test('scaffold rejects unknown template or unknown themePreset cleanly', () => {
  const badTpl = scaffoldMiniAppProject({ template: 'non-existent-template' });
  assert.equal(badTpl.ok, false);
  assert.match(badTpl.error, /未知模板/);

  const badPreset = scaffoldMiniAppProject({ template: 'liquid-glass-tool', themePreset: 'neonCyber' });
  assert.equal(badPreset.ok, false);
  assert.match(badPreset.error, /未知主题预设/);
});

// --- 2. Syntax, JSX structure & module graph validation (7 tests) ---

test('validator catches unmatched and unclosed brackets with exact file/line/column', () => {
  const files = baseProject(`import { Text } from "scripting";\nexport default function App() {\n  return (<Text>hi</Text>;\n}\n`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'SYNTAX_UNCLOSED_BRACKET' || e.code === 'SYNTAX_UNMATCHED_BRACKET'));
  assert.ok(res.errors[0].line >= 1 && res.errors[0].column >= 1 && res.errors[0].fixHint.length > 0);
});

test('validator catches mismatched and unclosed JSX tags', () => {
  const files = baseProject(`import { VStack, Text } from "scripting";\nexport default function App() {\n  return <VStack><Text>Hello</VStack>;\n}\n`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'JSX_TAG_MISMATCH'));
  assert.ok(res.errors.some((e) => e.code === 'JSX_UNCLOSED_TAG'));
});

test('validator catches unterminated strings and block comments', () => {
  const files = baseProject(`import { Text } from "scripting";\nconst s = "unclosed;\n/* never closed\n`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.filter((e) => e.code === 'SYNTAX_UNTERMINATED').length >= 2);
});

test('validator rejects relative path traversal and unsafe file keys', () => {
  const files = baseProject(
    `import { secret } from "../../outside";\nimport { Text } from "scripting";\nexport default function App() { return <Text>{secret}</Text>; }\n`,
    {},
    { '../evil.ts': 'export const x = 1;' },
  );
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'IMPORT_PATH_TRAVERSAL'));
  assert.ok(res.errors.some((e) => e.code === 'UNSAFE_PATH'));
});

test('validator catches missing relative module imports and accepts existing local relative modules', () => {
  const missingRes = validateMiniAppProject({
    files: baseProject(`import { helper } from "./missing";\nimport { Text } from "scripting";\nexport default function App() { return <Text>{helper()}</Text>; }\n`),
  });
  assert.equal(missingRes.ok, false);
  assert.ok(missingRes.errors.some((e) => e.code === 'IMPORT_NOT_FOUND'));

  const okRes = validateMiniAppProject({
    files: baseProject(
      `import { CustomRow } from "./components/Row";\nimport { VStack } from "scripting";\nexport default function App() { return <VStack><CustomRow /></VStack>; }\n`,
      {},
      { 'components/Row.tsx': `import { Text } from "scripting";\nexport function CustomRow() { return <Text>OK</Text>; }\n` },
    ),
  });
  assert.equal(okRes.ok, true, JSON.stringify(okRes));
});

test('validator forbids importing react, react-dom, vue, and bare third-party npm packages', () => {
  const files = baseProject(
    `import React from "react";\nimport { render } from "react-dom";\nimport { createApp } from "vue";\nimport _ from "lodash";\nexport default function App() { return null; }\n`,
  );
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  const banned = res.errors.filter((e) => e.code === 'IMPORT_BANNED_PACKAGE');
  assert.equal(banned.length, 3);
  assert.ok(banned.every((e) => e.fixHint.includes('scripting')));
  assert.ok(res.errors.some((e) => e.code === 'IMPORT_UNSUPPORTED_PACKAGE' && e.message.includes('lodash')));
});

test('validator handles TypeScript generics, regexes, comparisons, and JSX contractions without false positives', () => {
  const files = baseProject(`import { VStack, Text, useState } from "scripting";
export default function App() {
  const [items] = useState<string[]>(["a", "b"]);
  const re = /'/g;
  const small = items.length < 5;
  return <VStack><Text>{small && !re.test("x") ? "It's fine" : "Full"}</Text></VStack>;
}
`);
  const res = validateMiniAppProject({ files, strictDesignAudit: true });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.errors.length, 0);
  assert.equal(res.designWarnings.length, 0);
});

// --- 3. Scripting whitelist, typos & props contracts (5 tests) ---

test('validator catches unknown scripting imports and typos like FlatList and TouchableOpacity with targeted fixHints', () => {
  const files = baseProject(`import { FlatList, TouchableOpacity, VStack } from "scripting";
export default function App() {
  return <VStack><FlatList /><TouchableOpacity /></VStack>;
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  const impErrs = res.errors.filter((e) => e.code === 'SCRIPTING_UNKNOWN_IMPORT');
  assert.equal(impErrs.length, 2);
  assert.ok(impErrs.some((e) => e.fixHint.includes('ForEach')));
  assert.ok(impErrs.some((e) => e.fixHint.includes('Button')));
  const jsxErrs = res.errors.filter((e) => e.code === 'JSX_UNKNOWN_COMPONENT');
  assert.equal(jsxErrs.length, 2);
});

test('validator catches onClick, onChange, and event.target.value mistakes', () => {
  const files = baseProject(`import { VStack, Button, TextField, useState } from "scripting";
export default function App() {
  const [v, setV] = useState("");
  return (
    <VStack>
      <TextField value={v} onChange={(e) => setV(e.target.value)} />
      <Button title="保存" onClick={() => setV("")} />
    </VStack>
  );
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'PROP_WRONG_EVENT_NAME' && e.message.includes('onClick')));
  assert.ok(res.errors.some((e) => e.code === 'PROP_WRONG_EVENT_NAME' && e.message.includes('onChange')));
  assert.ok(res.errors.some((e) => e.code === 'DOM_EVENT_TARGET'));
});

test('validator enforces Picker non-empty options, Button/TextField prop hints, and ForEach missing key warning', () => {
  const files = baseProject(`import { VStack, Picker, Button, TextField, ForEach, Text } from "scripting";
export default function App() {
  return (
    <VStack>
      <Picker value="a" options={[]} onChanged={() => {}} />
      <Button />
      <TextField />
      <ForEach><Text>row</Text></ForEach>
    </VStack>
  );
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'PROP_EMPTY_OPTIONS'));
  assert.ok(res.warnings.some((w) => w.code === 'PROP_MISSING_ACTION'));
  assert.ok(res.warnings.some((w) => w.code === 'PROP_MISSING_REQUIRED'));
  assert.ok(res.warnings.some((w) => w.code === 'JSX_MISSING_KEY'));
});

test('validator rejects missing required script.json fields and invalid JSON', () => {
  const badJson = validateMiniAppProject({
    files: { 'script.json': '{bad', 'index.tsx': 'import { Text } from "scripting"; export default () => <Text>x</Text>;' },
  });
  assert.equal(badJson.ok, false);
  assert.ok(badJson.errors.some((e) => e.code === 'MANIFEST_INVALID_JSON'));

  const missingFields = validateMiniAppProject({
    files: { 'script.json': JSON.stringify({ id: '' }), 'index.tsx': 'import { Text } from "scripting"; export default () => <Text>x</Text>;' },
  });
  assert.equal(missingFields.ok, false);
  const mf = missingFields.errors.filter((e) => e.code === 'MANIFEST_MISSING_FIELD');
  assert.equal(mf.length, 3);
});

test('validator rejects invalid theme preset and out-of-range glassBlur / glassOpacity / radiusScale', () => {
  const files = baseProject(`import { Text } from "scripting";\nexport default function App() { return <Text>ok</Text>; }\n`, {
    theme: {
      preset: 'ultraNeon',
      surfaceStyle: 'plastic',
      glassBlur: 48,
      glassOpacity: 0.2,
      radiusScale: 2.5,
      accentColor: '#12345',
    },
  });
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.ok(res.errors.some((e) => e.code === 'THEME_INVALID_PRESET'));
  assert.ok(res.errors.some((e) => e.code === 'THEME_INVALID_SURFACE'));
  assert.equal(res.errors.filter((e) => e.code === 'THEME_OUT_OF_RANGE').length, 3);
  assert.ok(res.errors.some((e) => e.code === 'THEME_INVALID_COLOR'));
});

// --- 4. Security & permissions static audit (3 tests) ---

test('validator warns on undeclared sensitive API permissions and clears warnings once declared', () => {
  const code = `import { VStack, Button, FileManager, Keychain, GrassBag } from "scripting";
export default function App() {
  const run = async () => {
    await fetch("https://example.com");
    await FileManager.readAsString("a.txt");
    await Keychain.get("tok");
    await GrassBag.ai.ask("hi");
    await GrassBag.phone.status();
  };
  return <VStack><Button title="运行" action={run} /></VStack>;
}
`;
  const undeclared = validateMiniAppProject({ files: baseProject(code, { permissions: ['storage'] }) });
  const permWarnings = undeclared.warnings.filter((w) => w.code === 'PERMISSION_UNDECLARED');
  assert.equal(permWarnings.length, 5);

  const declared = validateMiniAppProject({
    files: baseProject(code, { permissions: ['storage', 'network', 'files', 'keychain', 'ai', 'phone_control'] }),
  });
  assert.equal(declared.warnings.filter((w) => w.code === 'PERMISSION_UNDECLARED').length, 0);
});

test('validator blocks forbidden DOM and dynamic eval APIs (document.*, window.alert, eval, new Function)', () => {
  const files = baseProject(`import { Text } from "scripting";
export default function App() {
  const el = document.querySelector("#x");
  window.alert("hi");
  eval("1+1");
  const fn = new Function("return 1");
  return <Text>{String(el) + fn()}</Text>;
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.equal(res.errors.filter((e) => e.code === 'SECURITY_FORBIDDEN_DOM').length, 2);
  assert.equal(res.errors.filter((e) => e.code === 'SECURITY_FORBIDDEN_EVAL').length, 2);
});

test('validator warns on hardcoded API secrets', () => {
  const files = baseProject(`import { Text } from "scripting";
const KEY = "sk-1234567890abcdefghijklmno";
export default function App() { return <Text>{KEY.slice(0, 3)}</Text>; }
`);
  const res = validateMiniAppProject({ files });
  assert.ok(res.warnings.some((w) => w.code === 'SECURITY_HARDCODED_SECRET'));
});

// --- 5. iOS 27 design anti-pattern audit (6 tests) ---

test('design audit detects DESIGN_NESTED_CARD when Card/Section is nested inside Card/Section', () => {
  const files = baseProject(`import { Section, Card, Text } from "scripting";
export default function App() {
  return <Section header="外层"><Card><Text>内层盒子</Text></Card></Section>;
}
`);
  const nonStrict = validateMiniAppProject({ files });
  assert.equal(nonStrict.ok, true);
  assert.ok(nonStrict.designWarnings.some((w) => w.code === 'DESIGN_NESTED_CARD'));

  const strict = validateMiniAppProject({ files, strictDesignAudit: true });
  assert.equal(strict.ok, false);
  assert.equal(strict.designWarnings[0].severity, 'error');
});

test('design audit detects DESIGN_BANNED_HTML for <div>, <span>, <table>', () => {
  const files = baseProject(`export default function App() {
  return <div><span>hi</span><table></table></div>;
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, false);
  assert.equal(res.designWarnings.filter((w) => w.code === 'DESIGN_BANNED_HTML').length, 3);
  assert.equal(res.errors.filter((e) => e.code === 'JSX_BANNED_HTML').length, 3);
});

test('design audit detects DESIGN_HEAVY_GLASS_LIST inside ForEach', () => {
  const files = baseProject(`import { ForEach, HStack, Text } from "scripting";
export default function App() {
  return <ForEach>{["a"].map((x) => <HStack key={x} glassEffect><Text>{x}</Text></HStack>)}</ForEach>;
}
`);
  const res = validateMiniAppProject({ files, strictDesignAudit: true });
  assert.equal(res.ok, false);
  assert.ok(res.designWarnings.some((w) => w.code === 'DESIGN_HEAVY_GLASS_LIST'));
});

test('design audit detects DESIGN_OVERSIZED_BUTTON when Button height > 54', () => {
  const files = baseProject(`import { VStack, Button } from "scripting";
export default function App() {
  return <VStack><Button title="超大按钮" height={64} action={() => {}} /></VStack>;
}
`);
  const res = validateMiniAppProject({ files, strictDesignAudit: true });
  assert.equal(res.ok, false);
  assert.ok(res.designWarnings.some((w) => w.code === 'DESIGN_OVERSIZED_BUTTON'));
});

test('design audit detects DESIGN_HARDCODED_COLOR and allows theme-adapted colors', () => {
  const bad = validateMiniAppProject({
    files: baseProject(`import { VStack, Card, Text } from "scripting";
export default function App() {
  return <VStack background="#000000"><Card style={{ backgroundColor: "#ffffff" }}><Text>x</Text></Card></VStack>;
}
`),
    strictDesignAudit: true,
  });
  assert.equal(bad.ok, false);
  assert.equal(bad.designWarnings.filter((w) => w.code === 'DESIGN_HARDCODED_COLOR').length, 2);

  const good = validateMiniAppProject({
    files: baseProject(`import { VStack, Text, useColorScheme } from "scripting";
export default function App() {
  const colorScheme = useColorScheme();
  return <VStack background={colorScheme === "dark" ? "#000000" : "#ffffff"}><Text>x</Text></VStack>;
}
`),
    strictDesignAudit: true,
  });
  assert.equal(good.ok, true, JSON.stringify(good));
  assert.equal(good.designWarnings.length, 0);
});

// --- 6. Packager ZIP generation, SHA-256 & security/budget limits (6 tests) ---

test('packageMiniAppFiles produces a valid standard ZIP with deterministic SHA-256 and lossless round-trip', () => {
  const scaffold = scaffoldMiniAppProject({ template: 'liquid-glass-dashboard', includeSkill: true });
  const p1 = packageMiniAppFiles({ files: scaffold.files, entryFile: scaffold.entryFile });
  const p2 = packageMiniAppFiles({ files: scaffold.files, entryFile: scaffold.entryFile });

  assert.equal(p1.ok, true);
  assert.equal(p1.fileCount, Object.keys(scaffold.files).length);
  assert.equal(p1.bytes, p1.zipBuffer.length);
  assert.equal(p1.manifest.id, scaffold.appId);
  assert.equal(p1.sha256, createHash('sha256').update(p1.zipBuffer).digest('hex'));
  assert.equal(p1.sha256, p2.sha256, 'packaging identical inputs must produce deterministic SHA-256');

  const unpacked = readZipEntries(p1.zipBuffer);
  assert.equal(unpacked.size, Object.keys(scaffold.files).length);
  for (const [relPath, expectedText] of Object.entries(scaffold.files)) {
    assert.equal(unpacked.get(relPath).toString('utf8'), expectedText, `content mismatch for ${relPath}`);
  }
});

test('packageMiniAppFiles rejects path traversal, absolute paths, backslashes, and case-insensitive duplicates', () => {
  for (const badPath of ['../escape.ts', '/etc/passwd', 'a\\b.ts', 'dir/./x.ts', 'bad\u0000.ts']) {
    const res = packageMiniAppFiles({ files: { [badPath]: 'x' } });
    assert.equal(res.ok, false, `expected rejection for ${badPath}`);
    assert.equal(res.code, 'UNSAFE_PATH');
  }
  const dup = packageMiniAppFiles({ files: { 'index.tsx': 'a', 'Index.tsx': 'b' } });
  assert.equal(dup.ok, false);
  assert.equal(dup.code, 'DUPLICATE_PATH');
});

test('packageMiniAppFiles enforces 2 MiB single-file limit', () => {
  const tooBig = Buffer.alloc(PACKAGE_LIMITS.maxFileBytes + 1, 0x61);
  const res = packageMiniAppFiles({ files: { 'big.bin': tooBig } });
  assert.equal(res.ok, false);
  assert.equal(res.code, 'FILE_TOO_LARGE');
});

test('packageMiniAppFiles enforces 32 MiB total unpacked budget', () => {
  const files = {};
  const chunk = Buffer.alloc(2 * 1024 * 1024, 0x62); // 2 MiB each
  for (let i = 0; i < 17; i++) files[`chunk_${i}.bin`] = chunk; // 34 MiB total
  const res = packageMiniAppFiles({ files });
  assert.equal(res.ok, false);
  assert.equal(res.code, 'UNPACKED_TOO_LARGE');
});

test('packageMiniAppFiles enforces 1,024 max file count limit', () => {
  const files = {};
  for (let i = 0; i <= PACKAGE_LIMITS.maxFiles; i++) files[`f_${i}.txt`] = 'x';
  const res = packageMiniAppFiles({ files });
  assert.equal(res.ok, false);
  assert.equal(res.code, 'TOO_MANY_FILES');
});

test('packageMiniAppFiles rejects missing entryFile and invalid script.json', () => {
  const missingEntry = packageMiniAppFiles({ files: { 'a.tsx': 'export default () => null;' }, entryFile: 'index.tsx' });
  assert.equal(missingEntry.ok, false);
  assert.equal(missingEntry.code, 'MISSING_ENTRY_FILE');

  const badManifest = packageMiniAppFiles({ files: { 'script.json': '{invalid', 'index.tsx': 'export default () => null;' } });
  assert.equal(badManifest.ok, false);
  assert.equal(badManifest.code, 'INVALID_MANIFEST');
});
