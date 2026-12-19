import test from 'node:test';
import assert from 'node:assert/strict';

import {
  JSX_COMPONENT_WHITELIST,
  SCRIPTING_API_EXPORTS,
  SCRIPTING_EXPORTS,
  validateMiniAppProject,
} from '../lib/miniapp-validator.js';

function makeProject(tsx, manifestPatch = {}, extraFiles = {}) {
  const manifest = {
    id: 'parity-demo',
    name: 'Parity Demo',
    entryFile: 'index.tsx',
    permissions: ['storage'],
    ...manifestPatch,
  };
  return {
    'script.json': JSON.stringify(manifest, null, 2),
    'index.tsx': tsx,
    ...extraFiles,
  };
}

// --- 1. Scripting Phase 1~4 JSX & API whitelist parity ---

test('JSX_COMPONENT_WHITELIST includes Phase 2 TimelineView, ViewThatFits, Popover, and Chip', () => {
  for (const tag of ['TimelineView', 'ViewThatFits', 'Popover', 'Chip']) {
    assert.ok(JSX_COMPONENT_WHITELIST.has(tag), `missing JSX component: ${tag}`);
    assert.ok(SCRIPTING_EXPORTS.has(tag), `missing from SCRIPTING_EXPORTS: ${tag}`);
  }

  const files = makeProject(`import { VStack, TimelineView, ViewThatFits, Popover, Chip, Text } from "scripting";
export default function App() {
  return (
    <VStack>
      <TimelineView schedule="periodic">
        <ViewThatFits>
          <Popover isPresented={false}>
            <Chip title="Live" />
            <Text>Ready</Text>
          </Popover>
        </ViewThatFits>
      </TimelineView>
    </VStack>
  );
}
`);
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.errors.length, 0);
});

test('SCRIPTING_API_EXPORTS includes Phase 1~4 Web, Gesture, NavigationPath, and EventSource symbols', () => {
  const expectedApis = [
    'EventSource',
    'DOMParser',
    'XMLSerializer',
    'NavigationPath',
    'SpatialTapGesture',
    'SimultaneousGesture',
    'SequenceGesture',
    'ExclusiveGesture',
    'FormData',
    'URL',
    'URLSearchParams',
    'TextEncoder',
    'TextDecoder',
    'Blob',
    'File',
    'Request',
    'Response',
    'BroadcastChannel',
  ];
  for (const api of expectedApis) {
    assert.ok(SCRIPTING_API_EXPORTS.has(api), `missing API export: ${api}`);
    assert.ok(SCRIPTING_EXPORTS.has(api), `missing from SCRIPTING_EXPORTS: ${api}`);
  }

  const files = makeProject(
    `import {
  VStack,
  Text,
  EventSource,
  DOMParser,
  XMLSerializer,
  NavigationPath,
  SpatialTapGesture,
  SimultaneousGesture,
  SequenceGesture,
  ExclusiveGesture,
  FormData,
  URL,
  URLSearchParams,
  TextEncoder,
  TextDecoder,
  Blob,
  File,
  Request,
  Response,
  BroadcastChannel,
} from "scripting";

export default function App() {
  const path = new NavigationPath();
  const parser = new DOMParser();
  const serializer = new XMLSerializer();
  const fd = new FormData();
  const u = new URL("https://example.com/?a=1");
  const usp = new URLSearchParams(u.search);
  const enc = new TextEncoder();
  const dec = new TextDecoder();
  const blob = new Blob(["hi"]);
  const file = new File(["hi"], "a.txt");
  const req = new Request("https://example.com");
  const res = new Response("ok");
  const ch = new BroadcastChannel("demo");
  const es = new EventSource("https://example.com/sse");
  const g1 = SpatialTapGesture();
  const g2 = SimultaneousGesture(g1);
  const g3 = SequenceGesture(g1);
  const g4 = ExclusiveGesture(g1);
  return <VStack><Text>{String(Boolean(path && parser && serializer && fd && usp && enc && dec && blob && file && req && res && ch && es && g2 && g3 && g4))}</Text></VStack>;
}
`,
    { permissions: ['storage', 'network'] },
  );

  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.errors.length, 0);
  assert.equal(res.warnings.length, 0);
});

// --- 2. @/, ~/, and tsconfig.json compilerOptions.paths alias resolution & traversal protection ---

test('validator resolves @/ and ~/ aliases to src/* and root fallback, and tracks imported local JSX components', () => {
  const files = makeProject(
    `import { VStack } from "scripting";
import { HeaderBadge } from "@/components/HeaderBadge";
import { formatLabel } from "~/utils/format";
export default function App() {
  return <VStack><HeaderBadge label={formatLabel("ok")} /></VStack>;
}
`,
    {},
    {
      'src/components/HeaderBadge.tsx': `import { Text } from "scripting";\nexport function HeaderBadge({ label }: { label: string }) { return <Text>{label}</Text>; }\n`,
      'utils/format.ts': `export function formatLabel(v: string) { return v.trim(); }\n`,
    },
  );
  const res = validateMiniAppProject({ files });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.errors.length, 0);
});

test('validator resolves tsconfig.json compilerOptions.paths (including JSONC comments, baseUrl, exact & wildcard) and flags missing alias targets as IMPORT_NOT_FOUND', () => {
  const tsconfig = `{
    // JSONC comment allowed
    "compilerOptions": {
      "baseUrl": "./src",
      "paths": {
        "@ui/*": ["components/*"],
        "@config": ["config/app.ts"],
      }
    }
  }`;

  const okRes = validateMiniAppProject({
    files: makeProject(
      `import { VStack } from "scripting";
import { StatusPill } from "@ui/StatusPill";
import { APP_TITLE } from "@config";
export default function App() {
  return <VStack><StatusPill title={APP_TITLE} /></VStack>;
}
`,
      {},
      {
        'tsconfig.json': tsconfig,
        'src/components/StatusPill.tsx': `import { Text } from "scripting";\nexport function StatusPill({ title }: { title: string }) { return <Text>{title}</Text>; }\n`,
        'src/config/app.ts': `export const APP_TITLE = "GrassBag";\n`,
      },
    ),
  });
  assert.equal(okRes.ok, true, JSON.stringify(okRes));
  assert.equal(okRes.errors.length, 0);

  const missingRes = validateMiniAppProject({
    files: makeProject(
      `import { Text } from "scripting";
import { Missing } from "@ui/DoesNotExist";
export default function App() { return <Text>{String(Missing)}</Text>; }
`,
      {},
      { 'tsconfig.json': tsconfig },
    ),
  });
  assert.equal(missingRes.ok, false);
  assert.ok(missingRes.errors.some((e) => e.code === 'IMPORT_NOT_FOUND'));
  assert.ok(!missingRes.errors.some((e) => e.code === 'IMPORT_UNSUPPORTED_PACKAGE'));
});

test('validator blocks path traversal via @/, ~/, and tsconfig.json compilerOptions.paths / baseUrl', () => {
  // 1) Built-in @/ and ~/ traversal
  const atTraversal = validateMiniAppProject({
    files: makeProject(`import { Text } from "scripting";
import { a } from "@/../outside";
import { b } from "~/../../etc/passwd";
export default function App() { return <Text>{String(a) + String(b)}</Text>; }
`),
  });
  assert.equal(atTraversal.ok, false);
  assert.equal(
    atTraversal.errors.filter((e) => e.code === 'IMPORT_PATH_TRAVERSAL').length,
    2,
    JSON.stringify(atTraversal.errors),
  );

  // 2) tsconfig.json paths mapping outside project root
  const tsconfigEscape = validateMiniAppProject({
    files: makeProject(
      `import { Text } from "scripting";
import { secret } from "@escape/token";
export default function App() { return <Text>{String(secret)}</Text>; }
`,
      {},
      {
        'tsconfig.json': JSON.stringify({
          compilerOptions: {
            paths: {
              '@escape/*': ['../../outside/*'],
            },
          },
        }),
      },
    ),
  });
  assert.equal(tsconfigEscape.ok, false);
  assert.ok(
    tsconfigEscape.errors.some((e) => e.code === 'IMPORT_PATH_TRAVERSAL'),
    JSON.stringify(tsconfigEscape.errors),
  );

  // 3) tsconfig.json valid paths target combined with .. traversal in specifier
  const specifierEscape = validateMiniAppProject({
    files: makeProject(
      `import { Text } from "scripting";
import { secret } from "@src/../../outside";
export default function App() { return <Text>{String(secret)}</Text>; }
`,
      {},
      {
        'tsconfig.json': JSON.stringify({
          compilerOptions: {
            paths: {
              '@src/*': ['./src/*'],
            },
          },
        }),
      },
    ),
  });
  assert.equal(specifierEscape.ok, false);
  assert.ok(
    specifierEscape.errors.some((e) => e.code === 'IMPORT_PATH_TRAVERSAL'),
    JSON.stringify(specifierEscape.errors),
  );

  // 4) tsconfig.json baseUrl escaping project root
  const baseUrlEscape = validateMiniAppProject({
    files: makeProject(
      `import { Text } from "scripting";
import { x } from "@lib/foo";
export default function App() { return <Text>{String(x)}</Text>; }
`,
      {},
      {
        'tsconfig.json': JSON.stringify({
          compilerOptions: {
            baseUrl: '../outside',
            paths: {
              '@lib/*': ['lib/*'],
            },
          },
        }),
      },
    ),
  });
  assert.equal(baseUrlEscape.ok, false);
  assert.ok(
    baseUrlEscape.errors.some((e) => e.code === 'IMPORT_PATH_TRAVERSAL'),
    JSON.stringify(baseUrlEscape.errors),
  );
});

// --- 3. PERM_RULES for Phase 3-A / 4-A native APIs & EventSource ---

test('validator warns on undeclared EventSource, LocalAuth, Contacts, Calendar, Reminder, Vision permissions and clears when declared', () => {
  const code = `import { VStack, Button, EventSource, LocalAuth, Contacts, Calendar, Reminder, Vision } from "scripting";
export default function App() {
  const run = async () => {
    const es = new EventSource("https://example.com/events");
    await LocalAuth.authenticate("Unlock");
    await Contacts.getAll();
    await Calendar.getEvents();
    await Reminder.getAll();
    await Vision.recognizeText("img.png");
    es.close();
  };
  return <VStack><Button title="Run" action={run} /></VStack>;
}
`;
  const undeclared = validateMiniAppProject({
    files: makeProject(code, { permissions: ['storage'] }),
  });
  assert.equal(undeclared.ok, true, JSON.stringify(undeclared.errors));
  const permWarnings = undeclared.warnings.filter((w) => w.code === 'PERMISSION_UNDECLARED');
  assert.equal(permWarnings.length, 6, JSON.stringify(permWarnings));
  assert.ok(permWarnings.some((w) => w.message.includes('EventSource') && w.message.includes('"network"')));
  assert.ok(permWarnings.some((w) => w.message.includes('LocalAuth') && w.message.includes('"biometrics"')));
  assert.ok(permWarnings.some((w) => w.message.includes('Contacts') && w.message.includes('"contacts"')));
  assert.ok(permWarnings.some((w) => w.message.includes('Calendar') && w.message.includes('"calendar"')));
  assert.ok(permWarnings.some((w) => w.message.includes('Reminder') && w.message.includes('"calendar"')));
  assert.ok(permWarnings.some((w) => w.message.includes('Vision') && w.message.includes('"media"')));

  // Canonical permission IDs clear all 6 warnings
  const declaredCanonical = validateMiniAppProject({
    files: makeProject(code, {
      permissions: ['network', 'biometrics', 'contacts', 'calendar', 'media'],
    }),
  });
  assert.equal(declaredCanonical.warnings.filter((w) => w.code === 'PERMISSION_UNDECLARED').length, 0);

  // Alias permission names also clear all 6 warnings
  const declaredAliases = validateMiniAppProject({
    files: makeProject(code, {
      permissions: ['eventsource', 'localauth', 'contact', 'reminder', 'vision'],
    }),
  });
  assert.equal(declaredAliases.warnings.filter((w) => w.code === 'PERMISSION_UNDECLARED').length, 0);
});

// --- 4. Official .scripting manifest compatibility (omitted entryFile & localized name object) ---

test('validateManifest accepts official .scripting manifest omitting entryFile (defaults to index.tsx) and localized name object', () => {
  const officialManifest = {
    id: 'official-script',
    name: { en: 'Weather Pro', zh: '天气专业版' },
    version: '1.0.0',
  };
  const res = validateMiniAppProject({
    files: {
      'script.json': JSON.stringify(officialManifest, null, 2),
      'index.tsx': `import { Text } from "scripting";\nexport default function App() { return <Text>OK</Text>; }\n`,
    },
  });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.errors.length, 0);
  assert.equal(res.stats.entryFile, 'index.tsx');
});

test('validateManifest rejects empty localized name object and explicit empty entryFile', () => {
  const emptyLocalizedName = validateMiniAppProject({
    files: {
      'script.json': JSON.stringify({ id: 'bad-name', name: { en: '', zh: '   ' } }),
      'index.tsx': `import { Text } from "scripting";\nexport default function App() { return <Text>OK</Text>; }\n`,
    },
  });
  assert.equal(emptyLocalizedName.ok, false);
  assert.ok(
    emptyLocalizedName.errors.some((e) => e.code === 'MANIFEST_MISSING_FIELD' && e.message.includes('"name"')),
    JSON.stringify(emptyLocalizedName.errors),
  );

  const emptyExplicitEntry = validateMiniAppProject({
    files: {
      'script.json': JSON.stringify({ id: 'bad-entry', name: { en: 'Ok' }, entryFile: '   ' }),
      'index.tsx': `import { Text } from "scripting";\nexport default function App() { return <Text>OK</Text>; }\n`,
    },
  });
  assert.equal(emptyExplicitEntry.ok, false);
  assert.ok(
    emptyExplicitEntry.errors.some((e) => e.code === 'MANIFEST_MISSING_FIELD' && e.message.includes('"entryFile"')),
    JSON.stringify(emptyExplicitEntry.errors),
  );
});
