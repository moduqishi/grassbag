#import "include/GbNodeMobileBridge.h"
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>

typedef int (*gb_node_start_fn)(int argc, char *argv[]);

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

- (gb_node_start_fn)resolveNodeStartSymbol {
  if (_resolvedEntry != NULL) return _resolvedEntry;
  NSOperatingSystemVersion ver = NSProcessInfo.processInfo.operatingSystemVersion;
  if (ver.majorVersion < 17) {
    return NULL;
  }
  void *sym = dlsym(RTLD_DEFAULT, "node_start");
  if (!sym) {
    NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
    if (fwDir.length > 0) {
      NSString *dylib = [fwDir stringByAppendingPathComponent:@"NodeMobile.framework/NodeMobile"];
      if ([NSFileManager.defaultManager fileExistsAtPath:dylib]) {
        void *handle = dlopen(dylib.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (handle) {
          sym = dlsym(handle, "node_start");
        }
      }
    }
  }
  _resolvedEntry = (gb_node_start_fn)sym;
  return _resolvedEntry;
}

- (BOOL)isSupported {
  [_lock lock];
  gb_node_start_fn fn = [self resolveNodeStartSymbol];
  [_lock unlock];
  return fn != NULL;
}

- (NSString *)unsupportedReason {
  NSOperatingSystemVersion ver = NSProcessInfo.processInfo.operatingSystemVersion;
  if (ver.majorVersion < 17) {
    return [NSString stringWithFormat:@"本机 Node 24 引擎要求 iOS / iPadOS 17.0 及以上（当前系统为 %ld.%ld），你仍可连接电脑或远程 DSH 服务。",
            (long)ver.majorVersion, (long)ver.minorVersion];
  }
  if (!self.isSupported) {
    return @"当前安装包未嵌入 NodeMobile.framework（请先执行 bash runtime/scripts/build-ios-vendors.sh 后重新构建）。";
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
    NSString *reason = self.unsupportedReason ?: @"NodeMobile.framework 不可用";
    [_lock unlock];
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
    @"--max-old-space-size=768",
    scriptPath
  ];

  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 8 * 1024 * 1024);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);

  pthread_t tid;
  int rc = pthread_create(&tid, &attr, gb_nodemobile_thread_main, (__bridge_retained void *)spec);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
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
