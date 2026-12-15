// SPDX-FileCopyrightText: 2026 moduqishi
// SPDX-License-Identifier: MIT
// Linux smoke test only. With an actual NodeMobile binary these hooks are
// supplied by the compiled Node recipe, never loaded from the test harness.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { createHash } = require('node:crypto');
assert.equal(process.platform, 'linux');
assert.equal(process.versions.mobile, undefined);
assert.equal(globalThis.WebAssembly, undefined);
const path = process.env.GRASSBAG_TEST_WASM;
assert.equal(createHash('sha256').update(readFileSync(path)).digest('hex'),
  '32dc2c61507f417dc83e9208a7bbc43797fb4076b24b35343044a92d9772237c');
process.env.UNDICI_NO_WASM_SIMD = '1';
globalThis.WebAssembly = require(path).WebAssembly;
