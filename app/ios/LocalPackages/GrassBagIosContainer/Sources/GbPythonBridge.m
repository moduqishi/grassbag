#import "include/GbPythonBridge.h"
#include <dlfcn.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Minimal CPython 3 Stable ABI / Limited API function pointer types.
// Using only exported functions (zero struct layout dependencies across Python 3.11-3.15+).
typedef void *gb_py_obj;
typedef int gb_py_gil_state;

typedef void (*gb_py_initialize_ex_fn)(int initsigs);
typedef int (*gb_py_is_initialized_fn)(void);
typedef const char *(*gb_py_get_version_fn)(void);
typedef gb_py_gil_state (*gb_py_gil_ensure_fn)(void);
typedef void (*gb_py_gil_release_fn)(gb_py_gil_state state);
typedef void *(*gb_py_eval_save_thread_fn)(void);
typedef int (*gb_py_run_simple_string_fn)(const char *command);
typedef gb_py_obj (*gb_py_import_module_fn)(const char *name);
typedef gb_py_obj (*gb_py_getattr_string_fn)(gb_py_obj o, const char *attr_name);
typedef gb_py_obj (*gb_py_tuple_new_fn)(ssize_t len);
typedef int (*gb_py_tuple_set_item_fn)(gb_py_obj p, ssize_t pos, gb_py_obj o);
typedef gb_py_obj (*gb_py_object_call_object_fn)(gb_py_obj callable, gb_py_obj args);
typedef gb_py_obj (*gb_py_unicode_from_str_size_fn)(const char *u, ssize_t size);
typedef const char *(*gb_py_unicode_as_utf8_fn)(gb_py_obj unicode);
typedef void (*gb_py_err_set_interrupt_fn)(void);
typedef int (*gb_py_err_check_signals_fn)(void);
typedef void (*gb_py_err_clear_fn)(void);
typedef void (*gb_py_decref_fn)(gb_py_obj o);

typedef struct {
  gb_py_initialize_ex_fn initialize_ex;
  gb_py_is_initialized_fn is_initialized;
  gb_py_get_version_fn get_version;
  gb_py_gil_ensure_fn gil_ensure;
  gb_py_gil_release_fn gil_release;
  gb_py_eval_save_thread_fn eval_save_thread;
  gb_py_run_simple_string_fn run_simple_string;
  gb_py_import_module_fn import_module;
  gb_py_getattr_string_fn getattr_string;
  gb_py_tuple_new_fn tuple_new;
  gb_py_tuple_set_item_fn tuple_set_item;
  gb_py_object_call_object_fn object_call_object;
  gb_py_unicode_from_str_size_fn unicode_from_str_size;
  gb_py_unicode_as_utf8_fn unicode_as_utf8;
  gb_py_err_set_interrupt_fn err_set_interrupt;
  gb_py_err_check_signals_fn err_check_signals;
  gb_py_err_clear_fn err_clear;
  gb_py_decref_fn decref;
} GbPythonApi;

static void gb_clear_pending_python_interrupt(const GbPythonApi *api) {
  if (api == NULL) return;
  if (api->err_check_signals != NULL) {
    (void)api->err_check_signals();
  }
  if (api->err_clear != NULL) {
    api->err_clear();
  }
}

@interface _GbPythonTimeoutGuard : NSObject {
 @public
  _Atomic BOOL didTimeout;
  _Atomic BOOL finished;
}
@end

@implementation _GbPythonTimeoutGuard
- (instancetype)init {
  if (self = [super init]) {
    atomic_init(&didTimeout, NO);
    atomic_init(&finished, NO);
  }
  return self;
}
@end

static NSTimeInterval const kGbPythonDefaultTimeoutMs = 30000.0;
static NSTimeInterval const kGbPythonMinTimeoutMs = 100.0;
static NSTimeInterval const kGbPythonMaxTimeoutMs = 120000.0;
static NSString *const kGbPythonUnavailableDefaultReason =
    @"当前安装包未内嵌原生 Python 3 运行时（Python.xcframework），如需使用 python3 请开启构建内嵌或连接远程主机。";

// Embedded Python execution harness registered in `sys.modules['_gb_py_harness']`.
// Handles `-V/--version`, `-h/--help`, `-c <code>`, `-m <module>`, `script.py`, stdin `-`,
// stdout/stderr capture, stdin injection, cwd/env isolation, and SystemExit/KeyboardInterrupt.
static const char *const kGbPythonHarnessSource =
    "import io, json, os, re, runpy, sys, traceback, types\n"
    "_mod = types.ModuleType('_gb_py_harness')\n"
    "_GB_SENSITIVE_ENV_PREFIXES = ('IOS_NATIVE_RPC_', 'IOS_SUPERVISOR_', 'GRASSBAG_IOS_SUPERVISOR_', 'GBRIDGE_')\n"
    "_GB_SENSITIVE_ENV_RE = re.compile(r'(?:^|_)(?:TOKEN|SECRET|PASSWORD|PASSWD|KEY|COOKIE|CREDENTIAL)(?:$|_)', re.IGNORECASE)\n"
    "_GB_BLOCKED_RUNTIME_ENV = ('PYTHONHOME', 'PYTHONPATH', 'DYLD_LIBRARY_PATH', 'DYLD_INSERT_LIBRARIES', 'LD_PRELOAD', 'LD_LIBRARY_PATH')\n"
    "def _gb_is_sensitive_env_key(key):\n"
    "    upper = key.upper()\n"
    "    for prefix in _GB_SENSITIVE_ENV_PREFIXES:\n"
    "        if upper.startswith(prefix):\n"
    "            return True\n"
    "    return bool(_GB_SENSITIVE_ENV_RE.search(key))\n"
    "class _GbTextStream(io.StringIO):\n"
    "    def __init__(self, initial_bytes=b''):\n"
    "        super().__init__(initial_bytes.decode('utf-8', errors='replace'))\n"
    "        self.buffer = io.BytesIO(initial_bytes)\n"
    "    @property\n"
    "    def encoding(self):\n"
    "        return 'utf-8'\n"
    "    @property\n"
    "    def errors(self):\n"
    "        return 'replace'\n"
    "_GB_MAX_OUTPUT_BYTES = 2 * 1024 * 1024\n"
    "_GB_TRUNCATED_NOTICE = '\\n[输出已截断：超过 2 MiB 上限]\\n'\n"
    "class _GbLimitedBuffer(io.BytesIO):\n"
    "    def __init__(self, parent):\n"
    "        super().__init__()\n"
    "        self._parent = parent\n"
    "    def write(self, b):\n"
    "        mv = memoryview(b)\n"
    "        orig_len = mv.nbytes\n"
    "        if orig_len == 0 or self._parent._truncated:\n"
    "            return orig_len\n"
    "        remaining = self._parent._max_bytes - self._parent._used_bytes\n"
    "        if remaining <= 0:\n"
    "            self._parent._truncated = True\n"
    "            return orig_len\n"
    "        if orig_len <= remaining:\n"
    "            self._parent._used_bytes += orig_len\n"
    "            super().write(mv)\n"
    "        else:\n"
    "            super().write(mv[:remaining])\n"
    "            self._parent._used_bytes = self._parent._max_bytes\n"
    "            self._parent._truncated = True\n"
    "        return orig_len\n"
    "    def writelines(self, lines):\n"
    "        for line in lines:\n"
    "            self.write(line)\n"
    "class _GbOutStream(io.StringIO):\n"
    "    def __init__(self, max_bytes=_GB_MAX_OUTPUT_BYTES):\n"
    "        super().__init__()\n"
    "        self._max_bytes = max_bytes\n"
    "        self._used_bytes = 0\n"
    "        self._truncated = False\n"
    "        self._raw = _GbLimitedBuffer(self)\n"
    "    @property\n"
    "    def encoding(self):\n"
    "        return 'utf-8'\n"
    "    @property\n"
    "    def errors(self):\n"
    "        return 'replace'\n"
    "    @property\n"
    "    def buffer(self):\n"
    "        return self._raw\n"
    "    def write(self, s):\n"
    "        if not isinstance(s, str):\n"
    "            raise TypeError(f'write() argument must be str, not {type(s).__name__}')\n"
    "        orig_len = len(s)\n"
    "        if orig_len == 0 or self._truncated:\n"
    "            return orig_len\n"
    "        remaining = self._max_bytes - self._used_bytes\n"
    "        if remaining <= 0:\n"
    "            self._truncated = True\n"
    "            return orig_len\n"
    "        candidate = s if orig_len <= remaining else s[:remaining]\n"
    "        encoded = candidate.encode('utf-8', errors='replace')\n"
    "        if orig_len > remaining or len(encoded) > remaining:\n"
    "            prefix = encoded[:remaining].decode('utf-8', errors='ignore')\n"
    "            super().write(prefix)\n"
    "            self._used_bytes = self._max_bytes\n"
    "            self._truncated = True\n"
    "        else:\n"
    "            self._used_bytes += len(encoded)\n"
    "            super().write(s)\n"
    "        return orig_len\n"
    "    def writelines(self, lines):\n"
    "        for line in lines:\n"
    "            self.write(line)\n"
    "    def collect_text(self):\n"
    "        raw_bytes = self._raw.getvalue()\n"
    "        text = self.getvalue()\n"
    "        if raw_bytes:\n"
    "            text = text + raw_bytes.decode('utf-8', errors='replace')\n"
    "        if self._truncated:\n"
    "            text = text + _GB_TRUNCATED_NOTICE\n"
    "        return text\n"
    "def _gb_is_within(target, roots):\n"
    "    real_t = os.path.realpath(target)\n"
    "    for r in roots:\n"
    "        if not r:\n"
    "            continue\n"
    "        real_r = os.path.realpath(r)\n"
    "        if real_t == real_r or real_t.startswith(real_r + os.sep):\n"
    "            return True\n"
    "    return False\n"
    "def _gb_exec(payload_json):\n"
    "    req = json.loads(payload_json)\n"
    "    args = [str(a) for a in req.get('args', [])]\n"
    "    cwd = str(req.get('cwd', '') or '')\n"
    "    allowed_roots = [str(r) for r in req.get('allowedRoots', []) if r]\n"
    "    stdin_str = str(req.get('stdin', '') or '')\n"
    "    env_overlay = req.get('env') or {}\n"
    "    out_stream = _GbOutStream()\n"
    "    err_stream = _GbOutStream()\n"
    "    in_stream = _GbTextStream(stdin_str.encode('utf-8', errors='replace'))\n"
    "    old_argv = list(sys.argv)\n"
    "    old_path = list(sys.path)\n"
    "    old_stdin, old_stdout, old_stderr = sys.stdin, sys.stdout, sys.stderr\n"
    "    old_cwd = None\n"
    "    try:\n"
    "        old_cwd = os.getcwd()\n"
    "    except Exception:\n"
    "        old_cwd = None\n"
    "    original_env = dict(os.environ)\n"
    "    exit_code = 0\n"
    "    interrupted = False\n"
    "    try:\n"
    "        sys.stdin, sys.stdout, sys.stderr = in_stream, out_stream, err_stream\n"
    "        if cwd:\n"
    "            if allowed_roots and not _gb_is_within(cwd, allowed_roots):\n"
    "                err_stream.write(f'python3: EACCES: permission denied (outside sandbox root): {cwd}\\n')\n"
    "                return json.dumps({'exitCode': 1, 'stdout': '', 'stderr': err_stream.collect_text(), 'interrupted': False})\n"
    "            os.chdir(cwd)\n"
    "        for hk in list(os.environ.keys()):\n"
    "            if _gb_is_sensitive_env_key(hk):\n"
    "                os.environ.pop(hk, None)\n"
    "        for k, v in env_overlay.items():\n"
    "            ks = str(k)\n"
    "            ku = ks.upper()\n"
    "            if ks in _GB_BLOCKED_RUNTIME_ENV or ku.startswith('DYLD_') or _gb_is_sensitive_env_key(ks):\n"
    "                continue\n"
    "            os.environ[ks] = str(v)\n"
    "        idx = 0\n"
    "        while idx < len(args) and args[idx] in ('-u', '-B', '-E', '-s', '-S', '-I', '-O', '-OO', '-q', '-P'):\n"
    "            idx += 1\n"
    "        rest = args[idx:]\n"
    "        if not rest:\n"
    "            if stdin_str:\n"
    "                sys.argv = ['']\n"
    "                code_obj = compile(stdin_str, '<stdin>', 'exec')\n"
    "                exec(code_obj, {'__name__': '__main__', '__file__': '<stdin>'})\n"
    "            else:\n"
    "                out_stream.write(f'Python {sys.version.split()[0]}\\n')\n"
    "        elif rest[0] in ('-V', '--version'):\n"
    "            out_stream.write(f'Python {sys.version.split()[0]}\\n')\n"
    "        elif rest[0] in ('-h', '--help'):\n"
    "            out_stream.write('usage: python3 [-V] [-c cmd | -m mod | file | -] [arg] ...\\n')\n"
    "        elif rest[0] == '-c':\n"
    "            if len(rest) < 2:\n"
    "                err_stream.write('Argument expected for the -c option\\n')\n"
    "                exit_code = 2\n"
    "            else:\n"
    "                src = rest[1]\n"
    "                sys.argv = ['-c'] + rest[2:]\n"
    "                if cwd and cwd not in sys.path:\n"
    "                    sys.path.insert(0, cwd)\n"
    "                code_obj = compile(src, '<string>', 'exec')\n"
    "                exec(code_obj, {'__name__': '__main__', '__file__': '<string>'})\n"
    "        elif rest[0] == '-m':\n"
    "            if len(rest) < 2:\n"
    "                err_stream.write('Argument expected for the -m option\\n')\n"
    "                exit_code = 2\n"
    "            else:\n"
    "                mod_name = rest[1]\n"
    "                sys.argv = [mod_name] + rest[2:]\n"
    "                if cwd and cwd not in sys.path:\n"
    "                    sys.path.insert(0, cwd)\n"
    "                runpy.run_module(mod_name, run_name='__main__', alter_sys=True)\n"
    "        elif rest[0] == '-':\n"
    "            sys.argv = ['-'] + rest[1:]\n"
    "            code_obj = compile(stdin_str, '<stdin>', 'exec')\n"
    "            exec(code_obj, {'__name__': '__main__', '__file__': '<stdin>'})\n"
    "        else:\n"
    "            script_arg = rest[0]\n"
    "            script_path = script_arg if os.path.isabs(script_arg) else os.path.abspath(script_arg)\n"
    "            if allowed_roots and not _gb_is_within(script_path, allowed_roots):\n"
    "                err_stream.write(f'python3: EACCES: permission denied (outside sandbox root): {script_arg}\\n')\n"
    "                exit_code = 1\n"
    "            elif not os.path.isfile(script_path):\n"
    "                err_stream.write(f\"python3: can't open file '{script_arg}': [Errno 2] No such file or directory\\n\")\n"
    "                exit_code = 2\n"
    "            else:\n"
    "                sys.argv = [script_path] + rest[1:]\n"
    "                script_dir = os.path.dirname(script_path)\n"
    "                if script_dir and script_dir not in sys.path:\n"
    "                    sys.path.insert(0, script_dir)\n"
    "                runpy.run_path(script_path, run_name='__main__')\n"
    "    except SystemExit as exc:\n"
    "        if exc.code is None:\n"
    "            exit_code = 0\n"
    "        elif isinstance(exc.code, int):\n"
    "            exit_code = exc.code\n"
    "        else:\n"
    "            err_stream.write(str(exc.code) + '\\n')\n"
    "            exit_code = 1\n"
    "    except KeyboardInterrupt:\n"
    "        interrupted = True\n"
    "        exit_code = 124\n"
    "    except BaseException:\n"
    "        traceback.print_exc(file=err_stream)\n"
    "        exit_code = 1\n"
    "    finally:\n"
    "        sys.stdin, sys.stdout, sys.stderr = old_stdin, old_stdout, old_stderr\n"
    "        sys.argv[:] = old_argv\n"
    "        sys.path[:] = old_path\n"
    "        for k in list(os.environ.keys()):\n"
    "            if k not in original_env:\n"
    "                os.environ.pop(k, None)\n"
    "        for k, v in original_env.items():\n"
    "            if os.environ.get(k) != v:\n"
    "                os.environ[k] = v\n"
    "        if old_cwd:\n"
    "            try:\n"
    "                os.chdir(old_cwd)\n"
    "            except Exception:\n"
    "                pass\n"
    "    return json.dumps({'exitCode': exit_code, 'stdout': out_stream.collect_text(), 'stderr': err_stream.collect_text(), 'interrupted': interrupted})\n"
    "_mod.exec_request = _gb_exec\n"
    "sys.modules['_gb_py_harness'] = _mod\n";

static NSString *gb_canonicalize_path(NSString *rawPath) {
  if (rawPath.length == 0) return nil;
  NSString *standardized = [rawPath stringByStandardizingPath];
  char resolved[PATH_MAX];
  if (realpath(standardized.fileSystemRepresentation, resolved) != NULL) {
    return [NSString stringWithUTF8String:resolved];
  }
  // Walk up to deepest existing ancestor so non-existent leaf paths still resolve symlinks safely.
  NSMutableArray<NSString *> *trailing = [NSMutableArray array];
  NSString *cur = standardized;
  while (cur.length > 1) {
    if (realpath(cur.fileSystemRepresentation, resolved) != NULL) {
      NSString *base = [NSString stringWithUTF8String:resolved];
      for (NSString *comp in [trailing reverseObjectEnumerator]) {
        base = [base stringByAppendingPathComponent:comp];
      }
      return base;
    }
    NSString *last = [cur lastPathComponent];
    NSString *parent = [cur stringByDeletingLastPathComponent];
    if ([parent isEqualToString:cur]) break;
    if (last.length > 0) [trailing addObject:last];
    cur = parent;
  }
  return standardized;
}

static BOOL gb_path_within_roots(NSString *canonicalPath, NSArray<NSString *> *roots) {
  if (canonicalPath.length == 0) return NO;
  for (NSString *root in roots) {
    if (root.length == 0 || [root isEqualToString:@"/"]) continue;
    if ([canonicalPath isEqualToString:root]) return YES;
    NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
    if ([canonicalPath hasPrefix:prefix]) return YES;
  }
  return NO;
}

@implementation GbPythonBridge {
  NSLock *_stateLock;
  dispatch_queue_t _execQueue;
  dispatch_queue_t _timerQueue;
  void *_dlHandle;
  GbPythonApi _api;
  BOOL _symbolsLoaded;
  BOOL _initialized;
  BOOL _mainGilReleased;
  void *_mainThreadState;
  BOOL _harnessLoaded;
  NSString *_lastLoadError;
  NSString *_pythonVersion;
}

+ (GbPythonBridge *)shared {
  static GbPythonBridge *inst;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    inst = [[GbPythonBridge alloc] init];
  });
  return inst;
}

- (instancetype)init {
  if (self = [super init]) {
    _stateLock = [[NSLock alloc] init];
    _execQueue = dispatch_queue_create("dev.grassbag.ios.python.exec", DISPATCH_QUEUE_SERIAL);
    _timerQueue = dispatch_queue_create("dev.grassbag.ios.python.timer", DISPATCH_QUEUE_SERIAL);
    _dlHandle = NULL;
    memset(&_api, 0, sizeof(_api));
  }
  return self;
}

- (NSArray<NSString *> *)allowedSandboxRoots {
  NSMutableOrderedSet<NSString *> *roots = [NSMutableOrderedSet orderedSet];
  void (^addRoot)(NSString *) = ^(NSString *path) {
    NSString *canon = gb_canonicalize_path(path);
    if (canon.length > 0 && ![canon isEqualToString:@"/"]) {
      [roots addObject:canon];
    }
  };
  addRoot(NSHomeDirectory());
  addRoot(NSTemporaryDirectory());
  NSArray<NSString *> *appSupportDirs =
      NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
  if (appSupportDirs.firstObject) addRoot(appSupportDirs.firstObject);
  NSArray<NSString *> *docDirs =
      NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  if (docDirs.firstObject) addRoot(docDirs.firstObject);

  const char *envHome = getenv("GRASSBAG_IOS_HOST_HOME");
  if (envHome && envHome[0] != '\0') addRoot([NSString stringWithUTF8String:envHome]);
  const char *envDocs = getenv("DSH_IOS_DOCUMENTS");
  if (envDocs && envDocs[0] != '\0') addRoot([NSString stringWithUTF8String:envDocs]);
  const char *envTmp = getenv("GRASSBAG_IOS_SHARED_TMP");
  if (envTmp && envTmp[0] != '\0') addRoot([NSString stringWithUTF8String:envTmp]);
  return [roots array];
}

- (nullable NSString *)frameworkBinaryPath {
  NSFileManager *fm = NSFileManager.defaultManager;
  const char *envPath = getenv("GRASSBAG_IOS_PYTHON_FRAMEWORK");
  if (envPath && envPath[0] != '\0') {
    NSString *p = [NSString stringWithUTF8String:envPath];
    if ([fm fileExistsAtPath:p]) return p;
  }

  NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
  if (fwDir.length > 0) {
    NSString *embedded = [fwDir stringByAppendingPathComponent:@"Python.framework/Python"];
    if ([fm fileExistsAtPath:embedded]) return embedded;
  }

  // Optional on-demand downloaded Python.framework inside Application Support
  NSArray<NSString *> *appSupportDirs =
      NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
  if (appSupportDirs.firstObject.length > 0) {
    NSString *sandboxFw = [appSupportDirs.firstObject
        stringByAppendingPathComponent:@"grassbag-runtime/python/Python.framework/Python"];
    if ([fm fileExistsAtPath:sandboxFw]) return sandboxFw;
  }
  return nil;
}

- (nullable NSString *)stdlibPath {
  NSFileManager *fm = NSFileManager.defaultManager;
  BOOL isDir = NO;
  const char *envStdlib = getenv("GRASSBAG_IOS_PYTHON_STDLIB");
  if (envStdlib && envStdlib[0] != '\0') {
    NSString *p = [NSString stringWithUTF8String:envStdlib];
    if ([fm fileExistsAtPath:p isDirectory:&isDir] && isDir) return p;
  }

  NSString *resPath = NSBundle.mainBundle.resourcePath;
  if (resPath.length > 0) {
    NSArray<NSString *> *candidates = @[
      [resPath stringByAppendingPathComponent:@"GrassBagIosPython.bundle/python-stdlib"],
      [resPath stringByAppendingPathComponent:@"GrassBagIosRuntime.bundle/python-stdlib"],
      [resPath stringByAppendingPathComponent:@"python-stdlib"],
    ];
    for (NSString *cand in candidates) {
      if ([fm fileExistsAtPath:cand isDirectory:&isDir] && isDir) return cand;
    }
  }

  NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
  if (fwDir.length > 0) {
    NSString *fwStdlib = [fwDir stringByAppendingPathComponent:@"Python.framework/python-stdlib"];
    if ([fm fileExistsAtPath:fwStdlib isDirectory:&isDir] && isDir) return fwStdlib;
  }

  NSArray<NSString *> *appSupportDirs =
      NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
  if (appSupportDirs.firstObject.length > 0) {
    NSString *sandboxStdlib = [appSupportDirs.firstObject
        stringByAppendingPathComponent:@"grassbag-runtime/python/python-stdlib"];
    if ([fm fileExistsAtPath:sandboxStdlib isDirectory:&isDir] && isDir) return sandboxStdlib;
  }
  return nil;
}

- (BOOL)isAvailable {
  [_stateLock lock];
  if (_symbolsLoaded) {
    [_stateLock unlock];
    return YES;
  }
  if (_lastLoadError != nil) {
    [_stateLock unlock];
    return NO;
  }
  [_stateLock unlock];

  // Lazy check: do NOT dlopen Python.framework during cold-launch status polls.
  if (dlsym(RTLD_DEFAULT, "Py_InitializeEx") != NULL) {
    return YES;
  }
  return self.frameworkBinaryPath.length > 0;
}

- (BOOL)isInitialized {
  [_stateLock lock];
  BOOL inited = _initialized;
  [_stateLock unlock];
  return inited;
}

- (nullable NSString *)unavailableReason {
  if (self.isAvailable) return nil;
  [_stateLock lock];
  NSString *loadErr = _lastLoadError;
  [_stateLock unlock];
  if (loadErr.length > 0) {
    return [NSString stringWithFormat:@"Python.framework 加载失败：%@", loadErr];
  }
  return kGbPythonUnavailableDefaultReason;
}

- (NSDictionary<NSString *, id> *)statusDictionary {
  BOOL avail = self.isAvailable;
  [_stateLock lock];
  BOOL inited = _initialized;
  NSString *ver = _pythonVersion ?: @"";
  [_stateLock unlock];

  return @{
    @"ok": @YES,
    @"available": @(avail),
    @"initialized": @(inited),
    @"version": ver,
    @"frameworkPath": self.frameworkBinaryPath ?: @"",
    @"stdlibPath": self.stdlibPath ?: @"",
    @"reason": avail ? @"" : (self.unavailableReason ?: kGbPythonUnavailableDefaultReason),
  };
}

- (BOOL)resolveSymbolsLocked {
  if (_symbolsLoaded) return YES;

  void *handle = RTLD_DEFAULT;
  if (dlsym(RTLD_DEFAULT, "Py_InitializeEx") == NULL) {
    NSString *binaryPath = self.frameworkBinaryPath;
    if (binaryPath.length == 0) {
      _lastLoadError = kGbPythonUnavailableDefaultReason;
      return NO;
    }
    handle = dlopen(binaryPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (handle == NULL) {
      const char *err = dlerror();
      _lastLoadError = err ? [NSString stringWithUTF8String:err] : @"dlopen(Python.framework) failed";
      NSLog(@"[GrassBagIosContainer] dlopen(Python.framework) failed: %@", _lastLoadError);
      return NO;
    }
    _dlHandle = handle;
  }

#define GB_LOAD_PY_SYM(field, symName, fnType)                                                     \
  do {                                                                                             \
    void *_s = dlsym(handle, symName);                                                             \
    if (_s == NULL) {                                                                              \
      const char *_e = dlerror();                                                                  \
      _lastLoadError = [NSString stringWithFormat:@"dlsym(%s) missing: %s", symName, _e ?: "nil"]; \
      NSLog(@"[GrassBagIosContainer] %@", _lastLoadError);                                         \
      return NO;                                                                                   \
    }                                                                                              \
    _api.field = (fnType)_s;                                                                       \
  } while (0)

  GB_LOAD_PY_SYM(initialize_ex, "Py_InitializeEx", gb_py_initialize_ex_fn);
  GB_LOAD_PY_SYM(is_initialized, "Py_IsInitialized", gb_py_is_initialized_fn);
  GB_LOAD_PY_SYM(get_version, "Py_GetVersion", gb_py_get_version_fn);
  GB_LOAD_PY_SYM(gil_ensure, "PyGILState_Ensure", gb_py_gil_ensure_fn);
  GB_LOAD_PY_SYM(gil_release, "PyGILState_Release", gb_py_gil_release_fn);
  GB_LOAD_PY_SYM(eval_save_thread, "PyEval_SaveThread", gb_py_eval_save_thread_fn);
  GB_LOAD_PY_SYM(run_simple_string, "PyRun_SimpleString", gb_py_run_simple_string_fn);
  GB_LOAD_PY_SYM(import_module, "PyImport_ImportModule", gb_py_import_module_fn);
  GB_LOAD_PY_SYM(getattr_string, "PyObject_GetAttrString", gb_py_getattr_string_fn);
  GB_LOAD_PY_SYM(tuple_new, "PyTuple_New", gb_py_tuple_new_fn);
  GB_LOAD_PY_SYM(tuple_set_item, "PyTuple_SetItem", gb_py_tuple_set_item_fn);
  GB_LOAD_PY_SYM(object_call_object, "PyObject_CallObject", gb_py_object_call_object_fn);
  GB_LOAD_PY_SYM(unicode_from_str_size, "PyUnicode_FromStringAndSize", gb_py_unicode_from_str_size_fn);
  GB_LOAD_PY_SYM(unicode_as_utf8, "PyUnicode_AsUTF8", gb_py_unicode_as_utf8_fn);
  GB_LOAD_PY_SYM(err_set_interrupt, "PyErr_SetInterrupt", gb_py_err_set_interrupt_fn);
  GB_LOAD_PY_SYM(err_clear, "PyErr_Clear", gb_py_err_clear_fn);
  GB_LOAD_PY_SYM(decref, "Py_DecRef", gb_py_decref_fn);

#undef GB_LOAD_PY_SYM

  _api.err_check_signals = (gb_py_err_check_signals_fn)dlsym(handle, "PyErr_CheckSignals");

  _lastLoadError = nil;
  _symbolsLoaded = YES;
  return YES;
}

- (BOOL)ensureInterpreterReadyOnExecQueue:(NSString *_Nullable *_Nullable)outError {
  [_stateLock lock];
  if (![self resolveSymbolsLocked]) {
    NSString *err = _lastLoadError ?: kGbPythonUnavailableDefaultReason;
    [_stateLock unlock];
    if (outError) *outError = err;
    return NO;
  }

  BOOL didInitializeHere = NO;
  if (!_initialized) {
    NSString *stdlib = self.stdlibPath;
    if (stdlib.length > 0) {
      NSString *pyHome = [stdlib stringByDeletingLastPathComponent];
      setenv("PYTHONHOME", pyHome.fileSystemRepresentation, 1);
      NSString *dynload = [stdlib stringByAppendingPathComponent:@"lib-dynload"];
      NSString *pyPath = [NSFileManager.defaultManager fileExistsAtPath:dynload]
                             ? [NSString stringWithFormat:@"%@:%@", stdlib, dynload]
                             : stdlib;
      setenv("PYTHONPATH", pyPath.fileSystemRepresentation, 1);
    }
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
    setenv("PYTHONNOUSERSITE", "1", 1);
    setenv("PYTHONUTF8", "1", 1);
    setenv("PYTHONIOENCODING", "utf-8", 1);

    if (!_api.is_initialized()) {
      // Pass 0 so CPython never installs signal handlers that conflict with iOS / NodeMobile.
      _api.initialize_ex(0);
      didInitializeHere = YES;
    }

    const char *ver = _api.get_version ? _api.get_version() : NULL;
    if (ver) {
      NSString *fullVer = [NSString stringWithUTF8String:ver];
      NSRange spaceRange = [fullVer rangeOfString:@" "];
      _pythonVersion = (spaceRange.location != NSNotFound) ? [fullVer substringToIndex:spaceRange.location] : fullVer;
    }
    _initialized = YES;
  }

  BOOL needHarness = !_harnessLoaded;
  BOOL shouldReleaseMainGil = didInitializeHere && !_mainGilReleased;
  [_stateLock unlock];

  if (didInitializeHere) {
    // Py_InitializeEx(0) leaves the main GIL held on the initializing OS thread.
    // Load _gb_py_harness while holding it, then release the main GIL once via PyEval_SaveThread()
    // so subsequent GCD worker threads on _execQueue can acquire it via PyGILState_Ensure().
    int rc = 0;
    if (needHarness) {
      rc = _api.run_simple_string(kGbPythonHarnessSource);
    }
    if (shouldReleaseMainGil && _api.eval_save_thread != NULL) {
      void *savedState = _api.eval_save_thread();
      [_stateLock lock];
      _mainThreadState = savedState;
      _mainGilReleased = YES;
      [_stateLock unlock];
    }
    if (needHarness) {
      if (rc != 0) {
        if (outError) *outError = @"无法初始化内置 Python 执行桥接模块 (_gb_py_harness)";
        return NO;
      }
      [_stateLock lock];
      _harnessLoaded = YES;
      [_stateLock unlock];
    }
    return YES;
  }

  if (needHarness) {
    gb_py_gil_state gil = _api.gil_ensure();
    int rc = _api.run_simple_string(kGbPythonHarnessSource);
    _api.gil_release(gil);
    if (rc != 0) {
      if (outError) *outError = @"无法初始化内置 Python 执行桥接模块 (_gb_py_harness)";
      return NO;
    }
    [_stateLock lock];
    _harnessLoaded = YES;
    [_stateLock unlock];
  }
  return YES;
}

- (NSDictionary<NSString *, id> *)executeRequest:(NSDictionary<NSString *, id> *)request {
  NSDate *startedAt = [NSDate date];
  if (!self.isAvailable) {
    return @{
      @"ok": @NO,
      @"available": @NO,
      @"exitCode": @127,
      @"stdout": @"",
      @"stderr": [NSString stringWithFormat:@"%@\n", self.unavailableReason ?: kGbPythonUnavailableDefaultReason],
      @"timedOut": @NO,
      @"durationMs": @0,
    };
  }

  NSArray<NSString *> *allowedRoots = [self allowedSandboxRoots];
  NSString *rawCwd = [request[@"cwd"] isKindOfClass:[NSString class]] ? (NSString *)request[@"cwd"] : @"";
  NSString *effectiveCwd = rawCwd.length > 0 ? gb_canonicalize_path(rawCwd) : allowedRoots.firstObject;
  if (effectiveCwd.length > 0 && !gb_path_within_roots(effectiveCwd, allowedRoots)) {
    return @{
      @"ok": @NO,
      @"available": @YES,
      @"exitCode": @1,
      @"stdout": @"",
      @"stderr": [NSString stringWithFormat:@"python3: EACCES: permission denied (outside sandbox root): %@\n", rawCwd],
      @"timedOut": @NO,
      @"durationMs": @0,
    };
  }

  NSArray *rawArgs = [request[@"args"] isKindOfClass:[NSArray class]] ? (NSArray *)request[@"args"] : @[];
  NSMutableArray<NSString *> *args = [NSMutableArray arrayWithCapacity:rawArgs.count];
  for (id item in rawArgs) {
    [args addObject:[item description]];
  }

  NSString *stdinText = @"";
  if ([request[@"stdinBase64"] isKindOfClass:[NSString class]] && ((NSString *)request[@"stdinBase64"]).length > 0) {
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:(NSString *)request[@"stdinBase64"] options:0];
    if (decoded) {
      stdinText = [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] ?: @"";
    }
  } else if ([request[@"stdin"] isKindOfClass:[NSString class]]) {
    stdinText = (NSString *)request[@"stdin"];
  }

  NSDictionary *rawEnv = [request[@"env"] isKindOfClass:[NSDictionary class]] ? (NSDictionary *)request[@"env"] : @{};
  NSMutableDictionary<NSString *, NSString *> *safeEnv = [NSMutableDictionary dictionary];
  for (id key in rawEnv) {
    if ([key isKindOfClass:[NSString class]]) {
      safeEnv[(NSString *)key] = [rawEnv[key] description];
    }
  }

  double timeoutMs = kGbPythonDefaultTimeoutMs;
  if ([request[@"timeoutMs"] isKindOfClass:[NSNumber class]]) {
    timeoutMs = [(NSNumber *)request[@"timeoutMs"] doubleValue];
  }
  if (timeoutMs < kGbPythonMinTimeoutMs) timeoutMs = kGbPythonMinTimeoutMs;
  if (timeoutMs > kGbPythonMaxTimeoutMs) timeoutMs = kGbPythonMaxTimeoutMs;

  NSDictionary *payloadObj = @{
    @"args": args,
    @"cwd": effectiveCwd ?: @"",
    @"allowedRoots": allowedRoots,
    @"stdin": stdinText,
    @"env": safeEnv,
  };
  NSError *jsonErr = nil;
  NSData *payloadData = [NSJSONSerialization dataWithJSONObject:payloadObj options:0 error:&jsonErr];
  if (!payloadData || jsonErr) {
    return @{
      @"ok": @NO,
      @"available": @YES,
      @"exitCode": @1,
      @"stdout": @"",
      @"stderr": @"python3: 无法序列化请求参数\n",
      @"timedOut": @NO,
      @"durationMs": @0,
    };
  }

  __block NSDictionary<NSString *, id> *resultDict = nil;
  dispatch_sync(_execQueue, ^{
    NSString *initErr = nil;
    if (![self ensureInterpreterReadyOnExecQueue:&initErr]) {
      resultDict = @{
        @"ok": @NO,
        @"available": @NO,
        @"exitCode": @127,
        @"stdout": @"",
        @"stderr": [NSString stringWithFormat:@"%@\n", initErr ?: kGbPythonUnavailableDefaultReason],
        @"timedOut": @NO,
      };
      return;
    }

    _GbPythonTimeoutGuard *timeoutGuard = [[_GbPythonTimeoutGuard alloc] init];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_timerQueue);
    uint64_t delayNs = (uint64_t)(timeoutMs * (double)NSEC_PER_MSEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs), DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
      if (atomic_load_explicit(&timeoutGuard->finished, memory_order_acquire)) {
        return;
      }
      atomic_store_explicit(&timeoutGuard->didTimeout, YES, memory_order_release);
      if (self->_api.err_set_interrupt) {
        self->_api.err_set_interrupt();
      }
    });
    dispatch_resume(timer);

    NSString *rawResultJson = nil;
    gb_py_gil_state gil = self->_api.gil_ensure();
    // Clear any residual SIGINT / exception state before starting this request.
    gb_clear_pending_python_interrupt(&self->_api);

    gb_py_obj harnessMod = self->_api.import_module("_gb_py_harness");
    gb_py_obj execFn = harnessMod ? self->_api.getattr_string(harnessMod, "exec_request") : NULL;
    gb_py_obj pyArg = self->_api.unicode_from_str_size((const char *)payloadData.bytes, (ssize_t)payloadData.length);
    gb_py_obj tuple = (execFn && pyArg) ? self->_api.tuple_new(1) : NULL;
    gb_py_obj pyRes = NULL;

    if (tuple) {
      // PyTuple_SetItem steals a reference to pyArg on success.
      if (self->_api.tuple_set_item(tuple, 0, pyArg) == 0) {
        pyArg = NULL;
        pyRes = self->_api.object_call_object(execFn, tuple);
      }
    }

    // Mark finished and drain any in-flight timer handler before clearing residual SIGINT.
    atomic_store_explicit(&timeoutGuard->finished, YES, memory_order_release);
    dispatch_source_cancel(timer);
    dispatch_sync(self->_timerQueue, ^{});

    if (pyRes) {
      const char *utf8 = self->_api.unicode_as_utf8(pyRes);
      if (utf8) {
        rawResultJson = [NSString stringWithUTF8String:utf8];
      }
    }

    // Clear any late SIGINT injected right before timer cancellation so it cannot kill the next request.
    gb_clear_pending_python_interrupt(&self->_api);

    if (pyRes) self->_api.decref(pyRes);
    if (tuple) self->_api.decref(tuple);
    if (pyArg) self->_api.decref(pyArg);
    if (execFn) self->_api.decref(execFn);
    if (harnessMod) self->_api.decref(harnessMod);
    self->_api.gil_release(gil);

    BOOL didTimeout = atomic_load_explicit(&timeoutGuard->didTimeout, memory_order_acquire);

    if (rawResultJson.length > 0) {
      NSData *resData = [rawResultJson dataUsingEncoding:NSUTF8StringEncoding];
      NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:resData options:0 error:nil];
      if ([parsed isKindOfClass:[NSDictionary class]]) {
        NSNumber *exitCode = [parsed[@"exitCode"] isKindOfClass:[NSNumber class]] ? parsed[@"exitCode"] : @0;
        NSString *stdoutStr = [parsed[@"stdout"] isKindOfClass:[NSString class]] ? parsed[@"stdout"] : @"";
        NSString *stderrStr = [parsed[@"stderr"] isKindOfClass:[NSString class]] ? parsed[@"stderr"] : @"";
        BOOL interrupted = [parsed[@"interrupted"] boolValue] || didTimeout;
        if (didTimeout) {
          exitCode = @124;
          NSString *timeoutNotice = [NSString stringWithFormat:@"python3: 执行超时（超过 %.0f ms 已中止）\n", timeoutMs];
          stderrStr = stderrStr.length > 0 ? [stderrStr stringByAppendingString:timeoutNotice] : timeoutNotice;
        }
        resultDict = @{
          @"ok": @YES,
          @"available": @YES,
          @"exitCode": exitCode,
          @"stdout": stdoutStr,
          @"stderr": stderrStr,
          @"timedOut": @(interrupted),
        };
        return;
      }
    }

    resultDict = @{
      @"ok": @NO,
      @"available": @YES,
      @"exitCode": didTimeout ? @124 : @1,
      @"stdout": @"",
      @"stderr": didTimeout
          ? [NSString stringWithFormat:@"python3: 执行超时（超过 %.0f ms 已中止）\n", timeoutMs]
          : @"python3: 内置解释器调用异常\n",
      @"timedOut": @(didTimeout),
    };
  });

  NSTimeInterval elapsedMs = [[NSDate date] timeIntervalSinceDate:startedAt] * 1000.0;
  NSMutableDictionary<NSString *, id> *finalResult = [resultDict mutableCopy];
  finalResult[@"durationMs"] = @((NSInteger)elapsedMs);
  return finalResult;
}

@end
