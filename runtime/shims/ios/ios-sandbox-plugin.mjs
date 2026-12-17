/**
 * GrassBag iOS Sandbox Provider (`ios-sandbox-plugin.mjs`)
 * Replaces `@deepseek-ai/dsh-sandbox-local` (which invokes macOS `sandbox-exec` / Linux `bwrap`).
 * On iOS, commands execute inside the sandboxed iSH-ARM64 Alpine `fakefs` container
 * with explicit bind mounts only to the user's GrassBag workspace and `/root`.
 */
import { SandboxProvider, writableRoots } from '@deepseek-ai/dsh-sandbox';

export const IOS_CONFINE_MARKER = '/bin/grassbag-ios-confine';

export class GrassBagIosSandboxProvider extends SandboxProvider {
  async confine(argv, policy) {
    const roots = writableRoots(policy);
    return {
      argv: [IOS_CONFINE_MARKER, ...roots.flatMap((root) => ['--write', root]), '--', ...argv],
      enforcement: 'partial',
      denialSignatures: ['EACCES: permission denied', 'EROFS: read-only file system'],
      runnerFailureRules: [],
    };
  }
}

export default GrassBagIosSandboxProvider;
