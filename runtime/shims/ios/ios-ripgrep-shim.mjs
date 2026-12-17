/**
 * GrassBag iOS Ripgrep Shim (`ios-ripgrep-shim.mjs`)
 * Points `@vscode/ripgrep` to `/usr/local/bin/rg` (which runs Alpine `rg` via iSH-ARM64
 * or falls back to a built-in Node fast regex search wrapper).
 */
export const rgPath = '/usr/local/bin/rg';
export default { rgPath };
