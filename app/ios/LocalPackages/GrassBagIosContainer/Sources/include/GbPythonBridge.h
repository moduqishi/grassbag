#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Lazy-loaded native ARM64 CPython 3 bridge for iOS (PEP 730 `Python.xcframework`).
///
/// Never links `Python.framework` eagerly at launch: resolves CPython Stable ABI symbols
/// via `dlopen(..., RTLD_NOW | RTLD_GLOBAL)` + `dlsym()` on first execution, serializes
/// interpreter access on a dedicated GCD queue with GIL guards, confines working directory
/// to allowed sandbox roots, and supports timeout interruption via `PyErr_SetInterrupt()`.
@interface GbPythonBridge : NSObject

@property (class, readonly) GbPythonBridge *shared;

/// Lazy availability check (does NOT trigger `dlopen` on cold-launch status polls).
@property (nonatomic, readonly) BOOL isAvailable;

/// True once the embedded CPython 3 interpreter has been initialized in this process.
@property (nonatomic, readonly) BOOL isInitialized;

/// Human-readable reason when `isAvailable` is NO, or nil when available.
@property (nonatomic, readonly, nullable) NSString *unavailableReason;

/// Resolved `Python.framework/Python` binary path if present on disk, or nil.
@property (nonatomic, readonly, nullable) NSString *frameworkBinaryPath;

/// Resolved `python-stdlib` directory path if present on disk, or nil.
@property (nonatomic, readonly, nullable) NSString *stdlibPath;

/// Structured status dictionary for `/v1/python/status`.
- (NSDictionary<NSString *, id> *)statusDictionary;

/// Executes a Python 3 invocation request dictionary (used by `/v1/python/exec`):
///   - `args`: NSArray<NSString *> (e.g. `["-c", "print(1+1)"]`, `["-m", "json.tool"]`, `["script.py", "a"]`)
///   - `cwd`: NSString (must reside inside allowed app sandbox roots)
///   - `stdin`: NSString (optional UTF-8 stdin)
///   - `stdinBase64`: NSString (optional base64 stdin; takes precedence over `stdin`)
///   - `env`: NSDictionary<NSString *, NSString *> (optional per-call environment overlay)
///   - `timeoutMs`: NSNumber (optional execution timeout in milliseconds; default 30000, max 120000)
///
/// Returns `{ ok, available, exitCode, stdout, stderr, timedOut, durationMs }`.
- (NSDictionary<NSString *, id> *)executeRequest:(NSDictionary<NSString *, id> *)request;

@end

NS_ASSUME_NONNULL_END
