/**
 * GrassBag iOS Built-in Module Loader Stand-in (`ios-require-builtin-shim.mjs`)
 * Replaces `node-addon-require-builtin` inside iOS NodeMobile (--jitless --expose-internals)
 * without loading any Mach-O `.node` dlopen addon.
 */
import { createRequire } from 'node:module';

const internalRequire = createRequire(import.meta.url);

export function requireBuiltin(id) {
  return internalRequire(id);
}

export function isAllowedInternalId() {
  return true;
}

export function getNativeBindingInfo() {
  return {
    mode: 'js-expose-internals',
    product: 'require-builtin',
    backend: 'nodemobile-ios',
    abi: 'napi-v9',
  };
}

export default {
  requireBuiltin,
  isAllowedInternalId,
  getNativeBindingInfo,
};
