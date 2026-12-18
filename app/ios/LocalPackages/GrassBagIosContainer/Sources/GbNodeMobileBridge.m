#import "include/GbNodeMobileBridge.h"
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>

typedef int (*gb_node_start_fn)(int argc, char *argv[]);
static NSInteger const gb_minimum_mobile_os_major = 17;

@interface GbNodeSpec : NSObject
@property (nonatomic, copy) NSArray<NSString *> *args;
@property (nonatomic) gb_node_start_fn entry;
@end

@implementation GbNodeSpec
@end

static void *gb_nodemobile_thread_main(void *ctx) {
  @autoreleasepool {
    pthread_setname_np("grassbag-nodemobile");
    // Block SIGUSR1 on NodeMobile & its child libuv/V8 threads so iSH-ARM64's SIGUSR1
    // syscall-wakeup signals never trigger Node's V8 Inspector on port 9229.
    sigset_t usr1;
    sigemptyset(&usr1);
    sigaddset(&usr1, SIGUSR1);
    pthread_sigmask(SIG_BLOCK, &usr1, NULL);

    GbNodeSpec *spec = (__bridge_transfer GbNodeSpec *)ctx;
    NSArray<NSString *> *args = spec.args;
    size_t totalBytes = 0;
    for (NSString *arg in args) {
      totalBytes += strlen(arg.UTF8String) + 1;
    }
    // libuv requires argv strings to reside in a single contiguous writable memory block.
    char *storage = (char *)calloc(totalBytes + 16, 1);
    char **argv = (char **)calloc(args.count + 1, sizeof(char *));
    if (!storage || !argv) {
      free(storage);
      free(argv);
      return NULL;
    }
    size_t offset = 0;
    for (NSUInteger i = 0; i < args.count; i++) {
      const char *str = args[i].UTF8String;
      size_t len = strlen(str) + 1;
      argv[i] = (char *)memcpy(storage + offset, str, len);
      offset += len;
    }
    argv[args.count] = NULL;
    int rc = spec.entry((int)args.count, argv);
    NSLog(@"[GrassBagIosContainer] NodeMobile supervisor exited with status %d", rc);
    free(argv);
    free(storage);
  }
  return NULL;
}

@implementation GbNodeMobileBridge {
  NSLock *_lock;
  BOOL _started;
  gb_node_start_fn _resolvedEntry;
  NSString *_lastLoadError;
}

+ (GbNodeMobileBridge *)shared {
  static GbNodeMobileBridge *inst;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    inst = [[GbNodeMobileBridge alloc] init];
  });
  return inst;
}

- (instancetype)init {
  if (self = [super init]) {
    _lock = [[NSLock alloc] init];
    _started = NO;
    _resolvedEntry = NULL;
  }
  return self;
}

- (NSString *)embeddedNodeMobileBinaryPath {
  NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
  if (fwDir.length == 0) return nil;
  return [fwDir stringByAppendingPathComponent:@"NodeMobile.framework/NodeMobile"];
}

- (gb_node_start_fn)resolveNodeStartSymbol {
  if (_resolvedEntry != NULL) return _resolvedEntry;
  NSOperatingSystemVersion ver = NSProcessInfo.processInfo.operatingSystemVersion;
  if (ver.majorVersion < gb_minimum_mobile_os_major) {
    return NULL;
  }
  void *sym = dlsym(RTLD_DEFAULT, "node_start");
  if (!sym) {
    NSString *dylib = [self embeddedNodeMobileBinaryPath];
    if (dylib.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:dylib]) {
      void *handle = dlopen(dylib.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
      if (handle) {
        sym = dlsym(handle, "node_start");
        if (!sym) {
          const char *err = dlerror();
          _lastLoadError = err ? [NSString stringWithUTF8String:err] : @"node_start symbol missing";
          NSLog(@"[GrassBagIosContainer] dlsym(node_start) failed: %@", _lastLoadError);
        }
      } else {
        const char *err = dlerror();
        _lastLoadError = err ? [NSString stringWithUTF8String:err] : @"dlopen failed";
        NSLog(@"[GrassBagIosContainer] dlopen(NodeMobile) failed: %@", _lastLoadError);
      }
    }
  }
  if (sym) {
    _lastLoadError = nil;
  }
  _resolvedEntry = (gb_node_start_fn)sym;
  return _resolvedEntry;
}

- (BOOL)isSupported {
  [_lock lock];
  if (_resolvedEntry != NULL) {
    [_lock unlock];
    return YES;
  }
  if (_lastLoadError != nil) {
    [_lock unlock];
    return NO;
  }
  NSOperatingSystemVersion ver = NSProcessInfo.processInfo.operatingSystemVersion;
  if (ver.majorVersion < gb_minimum_mobile_os_major) {
    [_lock unlock];
    return NO;
  }
  // Keep eligibility checks lazy (no dlopen of 61 MB NodeMobile.framework on cold-launch status polls).
  BOOL present = (dlsym(RTLD_DEFAULT, "node_start") != NULL);
  if (!present) {
    NSString *dylib = [self embeddedNodeMobileBinaryPath];
    present = (dylib.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:dylib]);
  }
  [_lock unlock];
  return present;
}

- (NSInteger)minimumOSMajor {
  return gb_minimum_mobile_os_major;
}

- (NSString *)unsupportedCode {
  if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < self.minimumOSMajor) {
    return @"os_unsupported";
  }
  return self.isSupported ? nil : @"host_unavailable";
}

- (NSString *)unsupportedReason {
  NSString *code = self.unsupportedCode;
  if ([code isEqualToString:@"os_unsupported"]) {
    NSOperatingSystemVersion ver = NSProcessInfo.processInfo.operatingSystemVersion;
    return [NSString stringWithFormat:@"本机运行要求 iOS / iPadOS %ld 或更新版本（当前版本为 %ld.%ld）。",
            (long)self.minimumOSMajor, (long)ver.majorVersion, (long)ver.minorVersion];
  }
  if ([code isEqualToString:@"host_unavailable"]) {
    [_lock lock];
    NSString *loadErr = _lastLoadError;
    [_lock unlock];
    if (loadErr.length > 0) {
      return [NSString stringWithFormat:@"NodeMobile.framework 加载失败：%@", loadErr];
    }
    return @"当前安装包不含可用的本机运行组件。";
  }
  return nil;
}

- (BOOL)isStarted {
  [_lock lock];
  BOOL s = _started;
  [_lock unlock];
  return s;
}

- (BOOL)startSupervisorWithScriptPath:(NSString *)scriptPath
                              homeDir:(NSString *)homeDir
                               tmpDir:(NSString *)tmpDir
                       supervisorPort:(uint16_t)supervisorPort
                      supervisorToken:(NSString *)supervisorToken
                        nativeRpcPort:(uint16_t)nativeRpcPort
                       nativeRpcToken:(NSString *)nativeRpcToken
                                error:(NSError **)outError {
  [_lock lock];
  if (_started) {
    [_lock unlock];
    return YES;
  }
  gb_node_start_fn entry = [self resolveNodeStartSymbol];
  if (entry == NULL) {
    NSString *loadErr = _lastLoadError;
    [_lock unlock];
    NSString *reason = loadErr.length > 0
      ? [NSString stringWithFormat:@"NodeMobile.framework 加载失败：%@", loadErr]
      : (self.unsupportedReason ?: @"NodeMobile.framework 不可用");
    if (outError) {
      *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                      code:1001
                                  userInfo:@{NSLocalizedDescriptionKey: reason}];
    }
    return NO;
  }

  setenv("HOME", homeDir.fileSystemRepresentation, 1);
  setenv("TMPDIR", tmpDir.fileSystemRepresentation, 1);
  setenv("GRASSBAG_IOS_SUPERVISOR_PORT", [NSString stringWithFormat:@"%u", supervisorPort].UTF8String, 1);
  setenv("GRASSBAG_IOS_SUPERVISOR_TOKEN", supervisorToken.UTF8String, 1);
  setenv("IOS_NATIVE_RPC_PORT", [NSString stringWithFormat:@"%u", nativeRpcPort].UTF8String, 1);
  setenv("IOS_NATIVE_RPC_TOKEN", nativeRpcToken.UTF8String, 1);
  unsetenv("NODE_OPTIONS");

  GbNodeSpec *spec = [[GbNodeSpec alloc] init];
  spec.entry = entry;
  spec.args = @[
    @"node",
    @"--jitless",
    @"--expose-internals",
    @"--expose-gc",
    @"--max-old-space-size=128",
    scriptPath
  ];

  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 8 * 1024 * 1024);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);

  pthread_t tid;
  void *retainedSpec = (__bridge_retained void *)spec;
  int rc = pthread_create(&tid, &attr, gb_nodemobile_thread_main, retainedSpec);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    (void)(__bridge_transfer GbNodeSpec *)retainedSpec;
    [_lock unlock];
    if (outError) {
      *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                      code:1002
                                  userInfo:@{NSLocalizedDescriptionKey: @"无法创建 NodeMobile 宿主线程"}];
    }
    return NO;
  }

  _started = YES;
  [_lock unlock];
  return YES;
}

@end
