# GrassBag iOS Dual-Layer Container Third-Party Notices

GrassBag's iPhone & iPad local DSH engine combines two isolated layers:

1. **Native Engine Layer (`NodeMobile.xcframework`) — MIT License**
   - Upstream Node.js 24 (`https://nodejs.org/`) with `nodejs-mobile` iOS patches (`--jitless`, `node:sqlite`, `polywasm` WebAssembly interpreter; no Apple hardware JIT entitlement required).
   - Runs `@deepseek-ai/dsh` (MIT) and `dsh-gbridge` (MIT) natively on Apple Silicon (`arm64`).

2. **Linux Terminal & Command Container Layer (`OpenMinis/ish-arm64`) — GPL-3.0 License**
   - Upstream repository: `https://github.com/OpenMinis/ish-arm64` (pinned commit `8a61cd5d3a6e226d6a56cfd556123b8658225f69`, derived from `ish-app/ish`).
   - Provides user-space ARM64 (`aarch64`) Linux syscall emulation (Asbestos threaded-code gadget interpreter) and SQLite-backed `fakefs` with bind mounts to host workspace storage, executing Alpine Linux 3.21 (`aarch64`) userland (`/bin/sh`, `apk`, `git`, `python3`, `curl`, `rg`, etc.) and interactive POSIX PTY terminals on un-jailbroken iOS / iPadOS.
   - Because `ish-arm64` (`libish.a`, `libish_emu.a`, `libfakefs.a`) is licensed under the **GNU General Public License v3.0 (GPL-3.0)**, any binary IPA build of GrassBag for iOS/iPadOS that links `ish-arm64` is subject to the terms of the GPL-3.0 (including complete corresponding source availability via `runtime/scripts/build-ios-vendors.sh` and `app/ios/LocalPackages/GrassBagIosContainer/`). Android, macOS, Web, and `packages/*` builds do not link or include `ish-arm64` and remain under the root MIT License.
