import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { verifyFixtureLock } from '../../scripts/dsh-compatibility.mjs';

const [path, version, addonVersion] = process.argv.slice(2);
const lock = JSON.parse(readFileSync(path, 'utf8'));
verifyFixtureLock(lock, version);
const name = 'node-addon-require-builtin-linux-arm64-gnu';
assert.match(addonVersion, /^\d+\.\d+\.\d+$/);
assert.equal(lock.packages[''].optionalDependencies[name], addonVersion);
const addon = lock.packages['node_modules/' + name];
assert.equal(addon.version, addonVersion);
assert.deepEqual(addon.cpu, ['arm64']);
assert.deepEqual(addon.os, ['linux']);
assert.deepEqual(addon.libc, ['glibc']);
console.log('Verified exact official DSH release and ' + (Object.keys(lock.packages).length - 1) + ' npm package identities');
