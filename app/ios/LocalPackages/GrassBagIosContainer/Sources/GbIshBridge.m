#import "include/GbIshBridge.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <netdb.h>
#include <os/proc.h>
#include <pthread.h>
#include <resolv.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH

#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

#define ISH_INTERNAL 1
#include "ish/kernel/init.h"
#include "ish/kernel/calls.h"
#include "ish/kernel/task.h"
#include "ish/kernel/signal.h"
#include "ish/kernel/fs.h"
#include "ish/kernel/mm.h"
#include "ish/fs/devices.h"
#include "ish/fs/fd.h"
#include "ish/fs/tty.h"
#include "ish/fs/real.h"
#include "ish/fs/fake.h"

extern void (*die_handler)(const char *msg);
extern const char *sock_tmp_prefix;
extern struct tty_driver real_tty_driver;

// Park only the faulting guest pthread instead of calling abort() on the host iOS App.
static void gb_ish_embedded_die_handler(const char *msg) {
  NSLog(@"[GrassBagIosContainer] iSH guest fatal: %s (parking guest thread only)", msg ?: "unknown");
  if (current != NULL && pthread_equal(pids_lock.owner, pthread_self())) {
    unlock(&pids_lock);
  }
  sigset_t all;
  sigfillset(&all);
  pthread_sigmask(SIG_BLOCK, &all, NULL);
  select(0, NULL, NULL, NULL, NULL);
  __builtin_unreachable();
}

@class GbIshExecContext;
@class GbIshPtySession;

static NSLock *g_registryLock = nil;
static NSMutableDictionary<NSNumber *, GbIshExecContext *> *g_activeExecs = nil;
static NSMutableDictionary<NSString *, GbIshPtySession *> *g_activePtys = nil;

// Serializes all iSH guest task creation (`become_new_init_child` -> fd/tty setup -> `do_execve` -> `task_start`)
// so concurrent HTTP RPC / PTY threads never corrupt iSH's process table or fakefs state.
static pthread_mutex_t g_spawnMutex = PTHREAD_MUTEX_INITIALIZER;

// Protects on-demand memory governor timer state (strictly balanced GCD suspend/resume).
// Lock ordering invariant: never acquire g_governorMutex while holding g_registryLock or g_spawnMutex.
static pthread_mutex_t g_governorMutex = PTHREAD_MUTEX_INITIALIZER;
static dispatch_source_t g_memTimer = nil;
static dispatch_source_t g_memPressure = nil;
static BOOL g_memTimerRunning = NO;
static BOOL g_appInBackground = NO;

static const uint64_t kGbIshMaxAnonBytes = 384ULL * 1024ULL * 1024ULL; // 384 MiB hard ceiling
static const uint64_t kGbIshMemPollIntervalNs = 1500ULL * NSEC_PER_MSEC; // 1.5s (< 2s iSH stale window)
static const uint64_t kGbIshMemPollLeewayNs = 100ULL * NSEC_PER_MSEC;

static void gb_ish_memory_governor_tick(bool critical) {
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  uint64_t footprint = 0;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
    footprint = info.phys_footprint;
  }
  uint64_t avail = 0;
  if (@available(iOS 13.0, *)) {
    avail = (uint64_t)os_proc_available_memory();
  }
  if (footprint == 0 || avail == 0) return;
  ish_set_memory_status(footprint + avail, avail, critical);
}

static void gb_ish_sync_memory_governor_timer(void) {
  BOOL shouldTickNow = NO;
  pthread_mutex_lock(&g_governorMutex);
  if (g_memTimer != nil) {
    [g_registryLock lock];
    BOOL hasActiveWorkloads = (g_activeExecs.count > 0 || g_activePtys.count > 0);
    [g_registryLock unlock];

    BOOL shouldRun = hasActiveWorkloads && !g_appInBackground;
    if (shouldRun && !g_memTimerRunning) {
      dispatch_source_set_timer(
        g_memTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)kGbIshMemPollIntervalNs),
        kGbIshMemPollIntervalNs,
        kGbIshMemPollLeewayNs
      );
      dispatch_resume(g_memTimer);
      g_memTimerRunning = YES;
      shouldTickNow = YES;
    } else if (!shouldRun && g_memTimerRunning) {
      dispatch_suspend(g_memTimer);
      g_memTimerRunning = NO;
    }
  }
  pthread_mutex_unlock(&g_governorMutex);
  if (shouldTickNow) {
    gb_ish_memory_governor_tick(false);
  }
}

static void gb_ish_start_memory_governor(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    size_t hostPage = (size_t)getpagesize();
    size_t avail = 0;
    if (@available(iOS 13.0, *)) {
      avail = os_proc_available_memory();
    }
    if (avail > 0 && hostPage > 0) {
      uint64_t scaledBytes = (uint64_t)((double)avail * 0.30);
      uint64_t cappedBytes = scaledBytes < kGbIshMaxAnonBytes ? scaledBytes : kGbIshMaxAnonBytes;
      long pages = (long)(cappedBytes / (uint64_t)hostPage);
      if (pages > 0) {
        ish_set_anon_page_limit(pages);
      }
    }

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    pthread_mutex_lock(&g_governorMutex);
    // Created suspended by GCD; resumed on-demand only when foreground + active exec/PTY > 0.
    g_memTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(
      g_memTimer,
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)kGbIshMemPollIntervalNs),
      kGbIshMemPollIntervalNs,
      kGbIshMemPollLeewayNs
    );
    dispatch_source_set_event_handler(g_memTimer, ^{
      gb_ish_memory_governor_tick(false);
    });
    g_memTimerRunning = NO;
    pthread_mutex_unlock(&g_governorMutex);

    g_memPressure = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
      0,
      DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
      q
    );
    dispatch_source_set_event_handler(g_memPressure, ^{
      bool crit = (dispatch_source_get_data(g_memPressure) & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0;
      gb_ish_memory_governor_tick(crit);
    });
    dispatch_resume(g_memPressure);

#if TARGET_OS_IPHONE
    static id g_bgObserver = nil;
    static id g_fgObserver = nil;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    g_bgObserver = [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                                   object:nil
                                    queue:nil
                               usingBlock:^(__unused NSNotification *note) {
      pthread_mutex_lock(&g_governorMutex);
      g_appInBackground = YES;
      pthread_mutex_unlock(&g_governorMutex);
      gb_ish_sync_memory_governor_timer();
    }];
    g_fgObserver = [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                                   object:nil
                                    queue:nil
                               usingBlock:^(__unused NSNotification *note) {
      pthread_mutex_lock(&g_governorMutex);
      g_appInBackground = NO;
      pthread_mutex_unlock(&g_governorMutex);
      gb_ish_sync_memory_governor_timer();
    }];
    (void)g_bgObserver;
    (void)g_fgObserver;
#endif
  });
  gb_ish_memory_governor_tick(false);
  gb_ish_sync_memory_governor_timer();
}

// Completely tears down a `struct task` created by `become_new_init_child()` whose
// host pthread was never started (error path cleanup for adhoc_fd / pty / do_execve / task_start).
static void gb_ish_destroy_unstarted_task(struct task *task) {
  if (task == NULL) return;
  if (task->mm != NULL) {
    lock(&task->general_lock);
    struct mm *mm = task->mm;
    task->mm = NULL;
    task->mem = NULL;
    unlock(&task->general_lock);
    mm_release(mm);
  }
  if (task->files != NULL) {
    fdtable_release(task->files);
    task->files = NULL;
  }
  if (task->fs != NULL) {
    fs_info_release(task->fs);
    task->fs = NULL;
  }
  if (task->futex_pipe[0] != -1) {
    close(task->futex_pipe[0]);
    task->futex_pipe[0] = -1;
  }
  if (task->futex_pipe[1] != -1) {
    close(task->futex_pipe[1]);
    task->futex_pipe[1] = -1;
  }

  lock(&pids_lock);
  if (task->sighand != NULL) {
    sighand_release(task->sighand);
    task->sighand = NULL;
  }
  struct tgroup *group = task->group;
  if (group != NULL) {
    list_remove_safe(&task->group_links);
    if (list_empty(&group->threads)) {
      lock(&group->lock);
      task_leave_session(task);
      list_remove_safe(&group->pgroup);
      unlock(&group->lock);
      cond_destroy(&group->child_exit);
      cond_destroy(&group->stopped_cond);
      free(group);
      atomic_fetch_sub_explicit(&ish_live_guest_procs, 1, memory_order_relaxed);
    }
    task->group = NULL;
  }
  cond_destroy(&task->pause);
  cond_destroy(&task->ptrace.cond);
  task_destroy(task);
  unlock(&pids_lock);
}

static int gb_linux_signal_from_name(NSString *name) {
  NSString *upper = [name uppercaseString];
  if ([upper isEqualToString:@"SIGINT"] || [upper isEqualToString:@"INT"]) return SIGINT_;
  if ([upper isEqualToString:@"SIGKILL"] || [upper isEqualToString:@"KILL"]) return SIGKILL_;
  if ([upper isEqualToString:@"SIGHUP"] || [upper isEqualToString:@"HUP"]) return SIGHUP_;
  if ([upper isEqualToString:@"SIGQUIT"] || [upper isEqualToString:@"QUIT"]) return SIGQUIT_;
  return SIGTERM_;
}

// ============================================================================
// Pipe Execution Context
// ============================================================================
@interface GbIshExecContext : NSObject {
@public
  atomic_bool _finalized;
  atomic_int _openStreams;
  atomic_bool _hasExitCode;
  atomic_int _exitCode;
}
@property (nonatomic) int guestPid;
@property (nonatomic, copy, nullable) GbIshDataCallback onStdout;
@property (nonatomic, copy, nullable) GbIshDataCallback onStderr;
@property (nonatomic, copy, nullable) GbIshExitCallback onExit;
@end

@implementation GbIshExecContext
- (instancetype)init {
  if (self = [super init]) {
    atomic_init(&_finalized, false);
    atomic_init(&_openStreams, 2);
    atomic_init(&_hasExitCode, false);
    atomic_init(&_exitCode, 0);
  }
  return self;
}
@end

// ============================================================================
// PTY Session Context
// ============================================================================
// Lock ordering invariant for PTY lifecycle:
//   g_spawnMutex -> g_registryLock (never held across _ttyLock)
//   _ttyLock -> tty->lock (never acquire g_registryLock / g_spawnMutex / g_governorMutex / pids_lock
//   or invoke onOutput/onExit while holding _ttyLock; gb_pty_tty_write runs under tty->lock and
//   therefore must never acquire _ttyLock).
@interface GbIshPtySession : NSObject {
@public
  struct tty_driver _driver;
  struct tty *_tty;
  atomic_bool _closed;
  NSLock *_ttyLock;
}
@property (nonatomic, copy) NSString *tabId;
@property (nonatomic) int shellPid;
@property (nonatomic, copy) GbIshDataCallback onOutput;
@property (nonatomic, copy) GbIshExitCallback onExit;
@end

@implementation GbIshPtySession
- (instancetype)init {
  if (self = [super init]) {
    memset(&_driver, 0, sizeof(_driver));
    _tty = NULL;
    atomic_init(&_closed, false);
    _ttyLock = [[NSLock alloc] init];
  }
  return self;
}
@end

static int gb_console_tty_init(struct tty *tty) { (void)tty; return 0; }
static int gb_console_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
  (void)tty;
  (void)buf;
  (void)blocking;
  return (int)len;
}
static void gb_console_tty_cleanup(struct tty *tty) { (void)tty; }

static const struct tty_driver_ops gb_console_ops = {
  .init = gb_console_tty_init,
  .write = gb_console_tty_write,
  .cleanup = gb_console_tty_cleanup,
};
DEFINE_TTY_DRIVER(gb_console_driver, &gb_console_ops, TTY_CONSOLE_MAJOR, 64);

static int gb_pty_tty_init(struct tty *tty) { (void)tty; return 0; }
static int gb_pty_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
  (void)blocking;
  if (tty != NULL && tty->data != NULL && len > 0) {
    GbIshPtySession *sess = (__bridge GbIshPtySession *)tty->data;
    if (sess && !atomic_load(&sess->_closed)) {
      NSData *chunk = [NSData dataWithBytes:buf length:len];
      GbIshDataCallback cb = sess.onOutput;
      if (cb) {
        cb(chunk);
      }
    }
  }
  return (int)len;
}
static void gb_pty_tty_cleanup(struct tty *tty) {
  if (tty) tty->data = NULL;
}

static const struct tty_driver_ops gb_pty_ops = {
  .init = gb_pty_tty_init,
  .write = gb_pty_tty_write,
  .cleanup = gb_pty_tty_cleanup,
};

static void gb_try_finish_exec(GbIshExecContext *ctx) {
  if (!ctx) return;
  if (atomic_load(&ctx->_openStreams) > 0 || !atomic_load(&ctx->_hasExitCode)) {
    return;
  }
  if (atomic_exchange(&ctx->_finalized, true)) {
    return;
  }
  [g_registryLock lock];
  [g_activeExecs removeObjectForKey:@(ctx.guestPid)];
  [g_registryLock unlock];
  gb_ish_sync_memory_governor_timer();

  int code = atomic_load(&ctx->_exitCode);
  GbIshExitCallback cb = ctx.onExit;
  if (cb) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      cb(code);
    });
  }
}

static void gb_ish_process_exit_hook(struct task *task, int code) {
  if (task == NULL || !task_is_leader(task)) return;
  int pid = (int)task->pid;

  GbIshExecContext *execCtx = nil;
  NSMutableArray<GbIshPtySession *> *exitedPtys = nil;

  [g_registryLock lock];
  execCtx = g_activeExecs[@(pid)];
  for (NSString *key in g_activePtys) {
    GbIshPtySession *sess = g_activePtys[key];
    if (sess.shellPid == pid) {
      if (!exitedPtys) exitedPtys = [NSMutableArray array];
      [exitedPtys addObject:sess];
    }
  }
  for (GbIshPtySession *sess in exitedPtys) {
    [g_activePtys removeObjectForKey:sess.tabId];
  }
  [g_registryLock unlock];
  if (exitedPtys.count > 0) {
    gb_ish_sync_memory_governor_timer();
  }

  if (execCtx) {
    // Extract normal exit status vs signal termination
    int normalizedCode = ((code & 0x7f) == 0) ? ((code >> 8) & 0xff) : (128 + (code & 0x7f));
    atomic_store(&execCtx->_exitCode, normalizedCode);
    atomic_store(&execCtx->_hasExitCode, true);
    gb_try_finish_exec(execCtx);
  }

  for (GbIshPtySession *sess in exitedPtys) {
    BOOL shouldNotify = NO;
    GbIshExitCallback cb = nil;
    [sess->_ttyLock lock];
    if (!atomic_exchange(&sess->_closed, true)) {
      shouldNotify = YES;
      cb = sess.onExit;
    }
    struct tty *tty = sess->_tty;
    sess->_tty = NULL;
    if (tty != NULL) {
      lock(&tty->lock);
      tty->data = NULL;
      unlock(&tty->lock);
    }
    [sess->_ttyLock unlock];
    if (shouldNotify && cb) {
      int normalizedCode = ((code & 0x7f) == 0) ? ((code >> 8) & 0xff) : (128 + (code & 0x7f));
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        cb(normalizedCode);
      });
    }
  }
}

static void gb_build_envp_buffer(
  NSDictionary<NSString *, NSString *> * _Nullable customEnv,
  char *envp_buf,
  size_t cap
) {
  __block size_t pos = 0;
  void (^appendEntry)(NSString *) = ^(NSString *entry) {
    const char *s = entry.UTF8String;
    if (!s) return;
    size_t len = strlen(s) + 1;
    if (pos + len + 2 < cap) {
      memcpy(envp_buf + pos, s, len);
      pos += len;
    }
  };

  NSMutableDictionary<NSString *, NSString *> *merged = [@{
    @"TERM": @"xterm-256color",
    @"HOME": @"/root",
    @"DSH_HOME": @"/root/.dsh",
    @"PATH": @"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin",
    @"LANG": @"C.UTF-8",
    @"CHARSET": @"UTF-8",
    @"ENV": @"/etc/profile",
    @"OPENSSL_armcap": @"0",
    @"GODEBUG": @"asyncpreemptoff=1",
    @"GOMAXPROCS": @"2",
    @"PYTHONMALLOC": @"malloc",
    @"PYTHONDONTWRITEBYTECODE": @"1",
  } mutableCopy];

  NSTimeZone *tz = [NSTimeZone systemTimeZone];
  NSInteger secs = tz.secondsFromGMT;
  NSInteger hrs = secs / 3600;
  NSInteger mins = labs(secs % 3600) / 60;
  merged[@"TZ"] = (mins != 0)
    ? [NSString stringWithFormat:@"LCL%+ld:%02ld", (long)-hrs, (long)mins]
    : [NSString stringWithFormat:@"LCL%+ld", (long)-hrs];

  if (customEnv) {
    for (NSString *k in customEnv) {
      if (k.length > 0 && customEnv[k] != nil) {
        merged[k] = customEnv[k];
      }
    }
  }
  for (NSString *k in merged) {
    appendEntry([NSString stringWithFormat:@"%@=%@", k, merged[k]]);
  }
  envp_buf[pos] = '\0';
}

#endif // GRASSBAG_HAS_ISH

@implementation GbIshBridge {
  NSLock *_bootLock;
  BOOL _booted;
  NSString *_dnsResolvConfPath;
}

+ (void)initialize {
  if (self == [GbIshBridge class]) {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
    g_registryLock = [[NSLock alloc] init];
    g_activeExecs = [NSMutableDictionary dictionary];
    g_activePtys = [NSMutableDictionary dictionary];
#endif
  }
}

+ (GbIshBridge *)shared {
  static GbIshBridge *inst;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    inst = [[GbIshBridge alloc] init];
  });
  return inst;
}

- (instancetype)init {
  if (self = [super init]) {
    _bootLock = [[NSLock alloc] init];
    _booted = NO;
  }
  return self;
}

- (BOOL)isAvailable {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  return YES;
#else
  return NO;
#endif
}

- (BOOL)isBooted {
  [_bootLock lock];
  BOOL b = _booted;
  [_bootLock unlock];
  return b;
}

- (BOOL)bootWithRootPath:(NSString *)rootfsPath
            hostHomePath:(NSString *)hostHomePath
       hostDocumentsPath:(NSString *)hostDocumentsPath
       hostSharedTmpPath:(NSString *)hostSharedTmpPath
       dnsResolvConfPath:(NSString *)dnsResolvConfPath
          rpcEnvFilePath:(NSString *)rpcEnvFilePath
                   error:(NSError **)outError {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  [_bootLock lock];
  if (_booted) {
    [_bootLock unlock];
    return YES;
  }

  _dnsResolvConfPath = [dnsResolvConfPath copy];
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *dataPath = [rootfsPath stringByAppendingPathComponent:@"data"];
  NSString *metaPath = [rootfsPath stringByAppendingPathComponent:@"meta.db"];
  if (![fm fileExistsAtPath:dataPath] || ![fm fileExistsAtPath:metaPath]) {
    [_bootLock unlock];
    if (outError) {
      *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                      code:2001
                                  userInfo:@{NSLocalizedDescriptionKey: @"Alpine Linux 容器目录未就绪（缺少 data/ 或 meta.db）"}];
    }
    return NO;
  }

  die_handler = gb_ish_embedded_die_handler;
  gb_ish_start_memory_governor();
  setenv("ISH_NETLINK_STUB", "1", 0);

#if !TARGET_OS_SIMULATOR
  NSString *tempDir = NSTemporaryDirectory();
  if ([tempDir hasPrefix:@"/private/"]) {
    tempDir = [tempDir substringFromIndex:strlen("/private")];
  }
  NSString *prefix = [tempDir stringByAppendingString:@"gbsk"];
  const size_t kSunPathMax = sizeof(((struct sockaddr_un *)0)->sun_path);
  if (prefix.UTF8String && strlen(prefix.UTF8String) + 12 < kSunPathMax) {
    sock_tmp_prefix = strdup(prefix.UTF8String);
  }
#endif

  int err = mount_root(&fakefs, dataPath.fileSystemRepresentation);
  if (err < 0) {
    [_bootLock unlock];
    if (outError) {
      *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                      code:2002
                                  userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"挂载 Alpine fakefs 失败 (errno=%d)", err]}];
    }
    return NO;
  }

  char canonicalData[PATH_MAX];
  if (realpath(dataPath.fileSystemRepresentation, canonicalData) != NULL) {
    fakefs_set_rootfs_data_path(canonicalData);
  }

  err = become_first_process();
  if (err < 0) {
    [_bootLock unlock];
    if (outError) {
      *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                      code:2003
                                  userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"初始化 Alpine PID 1 失败 (errno=%d)", err]}];
    }
    return NO;
  }
  current->thread = pthread_self();

  // Create essential device nodes & directories
  generic_mkdirat(NULL, "/dev", 0755);
  generic_mkdirat(NULL, "/dev/pts", 0755);
  generic_mkdirat(NULL, "/dev/shm", 01777);
  generic_mkdirat(NULL, "/proc", 0555);
  generic_mkdirat(NULL, "/etc", 0755);
  generic_mkdirat(NULL, "/root", 0700);
  generic_mkdirat(NULL, "/var", 0755);
  generic_mkdirat(NULL, "/var/grassbag", 0755);
  generic_mkdirat(NULL, "/var/grassbag/documents", 0755);
  generic_mkdirat(NULL, "/tmp", 01777);
  generic_mkdirat(NULL, "/tmp/grassbag-shared", 0755);

  for (int i = 1; i <= 7; i++) {
    char ttyPath[32];
    snprintf(ttyPath, sizeof(ttyPath), "/dev/tty%d", i);
    generic_mknodat(NULL, ttyPath, S_IFCHR | 0666, dev_make(TTY_CONSOLE_MAJOR, i));
  }
  generic_mknodat(NULL, "/dev/tty", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR));
  generic_mknodat(NULL, "/dev/console", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_CONSOLE_MINOR));
  generic_mknodat(NULL, "/dev/ptmx", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR));
  generic_mknodat(NULL, "/dev/null", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_NULL_MINOR));
  generic_mknodat(NULL, "/dev/zero", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_ZERO_MINOR));
  generic_mknodat(NULL, "/dev/full", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_FULL_MINOR));
  generic_mknodat(NULL, "/dev/random", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_RANDOM_MINOR));
  generic_mknodat(NULL, "/dev/urandom", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_URANDOM_MINOR));

  // Ensure seed entries exist in fakefs before file-level bind mounts
  struct fd *seedRpc = generic_open("/etc/grassbag-rpc.env", O_WRONLY_ | O_CREAT_, 0644);
  if (!IS_ERR(seedRpc)) fd_close(seedRpc);
  struct fd *seedDns = generic_open("/etc/resolv.conf", O_WRONLY_ | O_CREAT_, 0644);
  if (!IS_ERR(seedDns)) fd_close(seedDns);

  do_mount(&procfs, "proc", "/proc", "", 0);
  do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);

  tty_drivers[TTY_CONSOLE_MAJOR] = &gb_console_driver;
  set_console_device(TTY_CONSOLE_MAJOR, 1);
  create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);

  exit_hook = gb_ish_process_exit_hook;

  // Bind-mount DNS, RPC env, shared `/root` (workspace & ~/.dsh), and iOS Documents
  [self refreshSystemDns];
  fakefs_bind_mount("/etc/resolv.conf", dnsResolvConfPath.fileSystemRepresentation, false);
  if (rpcEnvFilePath.length > 0) {
    fakefs_bind_mount("/etc/grassbag-rpc.env", rpcEnvFilePath.fileSystemRepresentation, true);
  }
  if (hostHomePath.length > 0) {
    fakefs_bind_mount("/root", hostHomePath.fileSystemRepresentation, false);
  }
  if (hostDocumentsPath.length > 0) {
    fakefs_bind_mount("/var/grassbag/documents", hostDocumentsPath.fileSystemRepresentation, false);
  }
  if (hostSharedTmpPath.length > 0) {
    fakefs_bind_mount("/tmp/grassbag-shared", hostSharedTmpPath.fileSystemRepresentation, false);
  }

  _booted = YES;
  [_bootLock unlock];
  NSLog(@"[GrassBagIosContainer] iSH-ARM64 Alpine Linux kernel booted & workspace bind-mounted.");
  return YES;
#else
  if (outError) {
    *outError = [NSError errorWithDomain:@"GrassBagIosContainer"
                                    code:2000
                                userInfo:@{NSLocalizedDescriptionKey: @"当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机"}];
  }
  return NO;
#endif
}

- (void)refreshSystemDns {
  NSString *path = _dnsResolvConfPath;
  if (path.length == 0) return;

  static NSLock *dnsLock;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ dnsLock = [[NSLock alloc] init]; });

  [dnsLock lock];
  @try {
    NSMutableString *conf = [NSMutableString string];
    struct __res_state res;
    memset(&res, 0, sizeof(res));
    int written = 0;
    if (res_ninit(&res) == 0) {
      union res_sockaddr_union servers[32];
      int count = res_getservers(&res, servers, 32);
      for (int i = 0; i < count; i++) {
        if (servers[i].sin.sin_len == 0) continue;
        char addrBuf[INET6_ADDRSTRLEN];
        const char *rendered = NULL;
        if (servers[i].sin.sin_family == AF_INET) {
          rendered = inet_ntop(AF_INET, &servers[i].sin.sin_addr, addrBuf, sizeof(addrBuf));
        } else if (servers[i].sin.sin_family == AF_INET6) {
          rendered = inet_ntop(AF_INET6, &servers[i].sin6.sin6_addr, addrBuf, sizeof(addrBuf));
        }
        if (rendered != NULL) {
          [conf appendFormat:@"nameserver %s\n", rendered];
          written++;
        }
      }
      // Always res_ndestroy (never res_nclose) to release libnotify registrations on iOS!
      res_ndestroy(&res);
    }
    if (written == 0) {
      [conf appendString:@"nameserver 223.5.5.5\nnameserver 8.8.8.8\nnameserver 1.1.1.1\n"];
    }
    [conf writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
  } @finally {
    [dnsLock unlock];
  }
}

- (void)reassertSignalHandlers {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  extern void sigusr1_handler(int sig);
  struct sigaction sigact;
  memset(&sigact, 0, sizeof(sigact));
  sigact.sa_handler = sigusr1_handler;
  sigact.sa_flags = 0;
  sigemptyset(&sigact.sa_mask);
  sigaddset(&sigact.sa_mask, SIGUSR1);
  sigaction(SIGUSR1, &sigact, NULL);
  signal(SIGPIPE, SIG_IGN);
#endif
}

- (int)executeArgv:(NSArray<NSString *> *)argv
               cwd:(NSString *)guestCwd
       environment:(NSDictionary<NSString *, NSString *> *)environment
         stdinData:(NSData *)stdinData
          onStdout:(GbIshDataCallback)onStdout
          onStderr:(GbIshDataCallback)onStderr
            onExit:(GbIshExitCallback)onExit {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (!self.isBooted || argv.count == 0) {
    return -1;
  }

  int outPipe[2] = {-1, -1};
  int errPipe[2] = {-1, -1};
  int inPipe[2] = {-1, -1};
  if (pipe(outPipe) != 0 || pipe(errPipe) != 0) {
    if (outPipe[0] >= 0) { close(outPipe[0]); close(outPipe[1]); }
    if (errPipe[0] >= 0) { close(errPipe[0]); close(errPipe[1]); }
    return -1;
  }
  BOOL hasStdin = (stdinData != nil && stdinData.length > 0);
  if (hasStdin && pipe(inPipe) != 0) {
    close(outPipe[0]); close(outPipe[1]);
    close(errPipe[0]); close(errPipe[1]);
    return -1;
  }

  // Launch via `/bin/sh -c 'cd "$1" 2>/dev/null || cd /root; shift; exec "$@"' sh <cwd> <argv...>`
  // so relative executables on guest PATH and working directory changes work atomically inside fakefs.
  NSMutableArray<NSString *> *wrapped = [NSMutableArray arrayWithObjects:
    @"/bin/sh",
    @"-c",
    @"cd \"$1\" 2>/dev/null || cd /root; shift; exec \"$@\"",
    @"sh",
    (guestCwd.length > 0 ? guestCwd : @"/root/workspace"),
    nil
  ];
  [wrapped addObjectsFromArray:argv];

  char *argv_buf = (char *)calloc(ARGV_MAX, 1);
  char *envp_buf = (char *)calloc(16384, 1);
  if (!argv_buf || !envp_buf) {
    free(argv_buf); free(envp_buf);
    close(outPipe[0]); close(outPipe[1]);
    close(errPipe[0]); close(errPipe[1]);
    if (hasStdin) { close(inPipe[0]); close(inPipe[1]); }
    return -1;
  }

  size_t pos = 0;
  size_t argc = 0;
  for (NSString *arg in wrapped) {
    const char *s = arg.UTF8String ?: "";
    size_t len = strlen(s) + 1;
    if (pos + len + 2 >= ARGV_MAX) break;
    memcpy(argv_buf + pos, s, len);
    pos += len;
    argc++;
  }
  argv_buf[pos] = '\0';
  gb_build_envp_buffer(environment, envp_buf, 16384);

  GbIshExecContext *ctx = [[GbIshExecContext alloc] init];
  ctx.onStdout = onStdout;
  ctx.onStderr = onStderr;
  ctx.onExit = onExit;

  // Refresh iSH footprint stamp immediately before spawning so do_execve never hits stale brake.
  gb_ish_memory_governor_tick(false);

  pthread_mutex_lock(&g_spawnMutex);
  struct task *saved_current = current;
  int err = become_new_init_child();
  if (err < 0) {
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    free(argv_buf); free(envp_buf);
    close(outPipe[0]); close(outPipe[1]);
    close(errPipe[0]); close(errPipe[1]);
    if (hasStdin) { close(inPipe[0]); close(inPipe[1]); }
    return -1;
  }

  struct task *task = current;
  task_setsid(task);

  int realIn = hasStdin ? dup(inPipe[0]) : open("/dev/null", O_RDONLY);
  int realOut = dup(outPipe[1]);
  int realErr = dup(errPipe[1]);
  struct fd *fd0 = (realIn >= 0) ? adhoc_fd_create(&realfs_fdops) : NULL;
  struct fd *fd1 = (realOut >= 0) ? adhoc_fd_create(&realfs_fdops) : NULL;
  struct fd *fd2 = (realErr >= 0) ? adhoc_fd_create(&realfs_fdops) : NULL;

  if (!fd0 || !fd1 || !fd2 || realIn < 0 || realOut < 0 || realErr < 0) {
    if (fd0) { fd0->real_fd = -1; fd_close(fd0); }
    if (fd1) { fd1->real_fd = -1; fd_close(fd1); }
    if (fd2) { fd2->real_fd = -1; fd_close(fd2); }
    if (realIn >= 0) close(realIn);
    if (realOut >= 0) close(realOut);
    if (realErr >= 0) close(realErr);
    gb_ish_destroy_unstarted_task(task);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    free(argv_buf); free(envp_buf);
    close(outPipe[0]); close(outPipe[1]);
    close(errPipe[0]); close(errPipe[1]);
    if (hasStdin) { close(inPipe[0]); close(inPipe[1]); }
    return -1;
  }

  fd0->real_fd = realIn;
  fd1->real_fd = realOut;
  fd2->real_fd = realErr;
  task->files->files[0] = fd0;
  task->files->files[1] = fd1;
  task->files->files[2] = fd2;

  close(outPipe[1]);
  close(errPipe[1]);
  if (hasStdin) close(inPipe[0]);

  err = do_execve("/bin/sh", argc, argv_buf, envp_buf);
  free(argv_buf);
  free(envp_buf);

  if (err < 0) {
    gb_ish_destroy_unstarted_task(task);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    close(outPipe[0]);
    close(errPipe[0]);
    if (hasStdin) close(inPipe[1]);
    return -1;
  }

  int guestPid = (int)task->pid;
  ctx.guestPid = guestPid;
  [g_registryLock lock];
  g_activeExecs[@(guestPid)] = ctx;
  [g_registryLock unlock];

  int startErr = task_start(task);
  if (startErr < 0) {
    [g_registryLock lock];
    [g_activeExecs removeObjectForKey:@(guestPid)];
    [g_registryLock unlock];
    gb_ish_destroy_unstarted_task(task);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    gb_ish_sync_memory_governor_timer();
    close(outPipe[0]);
    close(errPipe[0]);
    if (hasStdin) close(inPipe[1]);
    return -1;
  }
  current = saved_current;
  pthread_mutex_unlock(&g_spawnMutex);
  gb_ish_sync_memory_governor_timer();

  if (hasStdin) {
    int writeFd = inPipe[1];
    NSData *payload = [stdinData copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      const uint8_t *bytes = (const uint8_t *)payload.bytes;
      size_t total = payload.length;
      size_t written = 0;
      while (written < total) {
        ssize_t n = write(writeFd, bytes + written, total - written);
        if (n <= 0) {
          if (n < 0 && errno == EINTR) continue;
          break;
        }
        written += (size_t)n;
      }
      close(writeFd);
    });
  }

  void (^spawnReader)(int, GbIshDataCallback) = ^(int readFd, GbIshDataCallback cb) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      uint8_t buf[8192];
      while (true) {
        ssize_t n = read(readFd, buf, sizeof(buf));
        if (n > 0) {
          if (cb) {
            cb([NSData dataWithBytes:buf length:(NSUInteger)n]);
          }
        } else if (n < 0 && errno == EINTR) {
          continue;
        } else {
          break;
        }
      }
      close(readFd);
      if (atomic_fetch_sub(&ctx->_openStreams, 1) == 1) {
        gb_try_finish_exec(ctx);
      }
    });
  };

  spawnReader(outPipe[0], onStdout);
  spawnReader(errPipe[0], onStderr);
  return guestPid;
#else
  (void)argv; (void)guestCwd; (void)environment; (void)stdinData;
  (void)onStdout; (void)onStderr; (void)onExit;
  return -1;
#endif
}

- (BOOL)signalProcessGroup:(int)guestPid signalName:(NSString *)signalName {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (!self.isBooted || guestPid <= 1) return NO;
  int sig = gb_linux_signal_from_name(signalName);
  BOOL signaled = NO;
  lock(&pids_lock);
  struct task *t = pid_get_task((dword_t)guestPid);
  if (t != NULL && t->group != NULL) {
    dword_t pgid = t->group->pgid;
    if (pgid > 1) {
      send_group_signal(pgid, sig, SIGINFO_NIL);
    }
    send_signal(t, sig, SIGINFO_NIL);
    signaled = YES;
  }
  unlock(&pids_lock);

  if (signaled && sig == SIGTERM_) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      lock(&pids_lock);
      struct task *stillAlive = pid_get_task((dword_t)guestPid);
      if (stillAlive != NULL && stillAlive->group != NULL) {
        if (stillAlive->group->pgid > 1) {
          send_group_signal(stillAlive->group->pgid, SIGKILL_, SIGINFO_NIL);
        }
        send_signal(stillAlive, SIGKILL_, SIGINFO_NIL);
      }
      unlock(&pids_lock);
    });
  }
  return signaled;
#else
  (void)guestPid; (void)signalName;
  return NO;
#endif
}

- (BOOL)openPtyTab:(NSString *)tabId
               cwd:(NSString *)guestCwd
              cols:(int)cols
              rows:(int)rows
       environment:(NSDictionary<NSString *, NSString *> *)environment
          onOutput:(GbIshDataCallback)onOutput
            onExit:(GbIshExitCallback)onExit {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (!self.isBooted || tabId.length == 0) return NO;
  [self closePtyTab:tabId];

  GbIshPtySession *sess = [[GbIshPtySession alloc] init];
  sess.tabId = tabId;
  sess.onOutput = onOutput;
  sess.onExit = onExit;
  sess->_driver.ops = &gb_pty_ops;

  NSString *targetCwd = guestCwd.length > 0 ? guestCwd : @"/root/workspace";
  NSArray<NSString *> *cmd = @[
    @"/bin/sh",
    @"-c",
    @"cd \"$1\" 2>/dev/null || cd /root; exec /bin/sh -l",
    @"sh",
    targetCwd
  ];

  char argv_buf[4096];
  size_t pos = 0;
  size_t argc = 0;
  for (NSString *arg in cmd) {
    const char *s = arg.UTF8String ?: "";
    size_t len = strlen(s) + 1;
    if (pos + len + 2 >= sizeof(argv_buf)) break;
    memcpy(argv_buf + pos, s, len);
    pos += len;
    argc++;
  }
  argv_buf[pos] = '\0';

  char envp_buf[16384];
  gb_build_envp_buffer(environment, envp_buf, sizeof(envp_buf));

  struct winsize_ ws = {
    .row = (word_t)MAX(8, MIN(200, rows)),
    .col = (word_t)MAX(20, MIN(400, cols)),
    .xpixel = 0,
    .ypixel = 0,
  };

  gb_ish_memory_governor_tick(false);

  pthread_mutex_lock(&g_spawnMutex);
  struct task *saved_current = current;
  int err = become_new_init_child();
  if (err < 0) {
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    return NO;
  }

  struct task *task = current;
  struct tty *tty = pty_open_fake(&sess->_driver);
  if (IS_ERR(tty) || tty == NULL) {
    gb_ish_destroy_unstarted_task(task);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    return NO;
  }
  sess->_tty = tty;
  tty->data = (__bridge void *)sess;

  lock(&tty->lock);
  tty_set_winsize(tty, ws);
  unlock(&tty->lock);

  NSString *ptsPath = [NSString stringWithFormat:@"/dev/pts/%d", tty->num];
  err = create_stdio(ptsPath.fileSystemRepresentation, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
  if (err < 0) {
    tty->data = NULL;
    sess->_tty = NULL;
    gb_ish_destroy_unstarted_task(task);
    lock(&ttys_lock);
    tty_release(tty);
    unlock(&ttys_lock);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    return NO;
  }

  err = do_execve("/bin/sh", argc, argv_buf, envp_buf);
  if (err < 0) {
    tty->data = NULL;
    sess->_tty = NULL;
    gb_ish_destroy_unstarted_task(task);
    lock(&ttys_lock);
    tty_release(tty);
    unlock(&ttys_lock);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    return NO;
  }

  sess.shellPid = (int)task->pid;
  [g_registryLock lock];
  g_activePtys[tabId] = sess;
  [g_registryLock unlock];

  int startErr = task_start(task);
  if (startErr < 0) {
    [g_registryLock lock];
    [g_activePtys removeObjectForKey:tabId];
    [g_registryLock unlock];
    [sess->_ttyLock lock];
    atomic_store(&sess->_closed, true);
    struct tty *failedTty = sess->_tty;
    sess->_tty = NULL;
    if (failedTty != NULL) {
      lock(&failedTty->lock);
      failedTty->data = NULL;
      unlock(&failedTty->lock);
    }
    [sess->_ttyLock unlock];
    gb_ish_destroy_unstarted_task(task);
    lock(&ttys_lock);
    tty_release(tty);
    unlock(&ttys_lock);
    current = saved_current;
    pthread_mutex_unlock(&g_spawnMutex);
    gb_ish_sync_memory_governor_timer();
    return NO;
  }
  current = saved_current;
  pthread_mutex_unlock(&g_spawnMutex);
  gb_ish_sync_memory_governor_timer();
  return YES;
#else
  (void)tabId; (void)guestCwd; (void)cols; (void)rows;
  (void)environment; (void)onOutput; (void)onExit;
  return NO;
#endif
}

- (BOOL)writePtyTab:(NSString *)tabId data:(NSData *)data {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (tabId.length == 0 || data.length == 0) return NO;
  GbIshPtySession *sess = nil;
  [g_registryLock lock];
  sess = g_activePtys[tabId];
  [g_registryLock unlock];
  if (!sess) return NO;
  [sess->_ttyLock lock];
  struct tty *tty = sess->_tty;
  if (tty == NULL || atomic_load(&sess->_closed)) {
    [sess->_ttyLock unlock];
    return NO;
  }
  tty_input(tty, (const char *)data.bytes, data.length, false);
  [sess->_ttyLock unlock];
  return YES;
#else
  (void)tabId; (void)data;
  return NO;
#endif
}

- (BOOL)resizePtyTab:(NSString *)tabId cols:(int)cols rows:(int)rows {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (tabId.length == 0) return NO;
  GbIshPtySession *sess = nil;
  [g_registryLock lock];
  sess = g_activePtys[tabId];
  [g_registryLock unlock];
  if (!sess) return NO;
  struct winsize_ ws = {
    .row = (word_t)MAX(8, MIN(200, rows)),
    .col = (word_t)MAX(20, MIN(400, cols)),
    .xpixel = 0,
    .ypixel = 0,
  };
  [sess->_ttyLock lock];
  struct tty *tty = sess->_tty;
  if (tty == NULL || atomic_load(&sess->_closed)) {
    [sess->_ttyLock unlock];
    return NO;
  }
  lock(&tty->lock);
  tty_set_winsize(tty, ws);
  unlock(&tty->lock);
  [sess->_ttyLock unlock];
  return YES;
#else
  (void)tabId; (void)cols; (void)rows;
  return NO;
#endif
}

- (BOOL)signalPtyTab:(NSString *)tabId signalName:(NSString *)signalName {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (tabId.length == 0) return NO;
  GbIshPtySession *sess = nil;
  [g_registryLock lock];
  sess = g_activePtys[tabId];
  [g_registryLock unlock];
  if (!sess) return NO;

  BOOL isSigInt = [[signalName uppercaseString] isEqualToString:@"SIGINT"];
  int sig = isSigInt ? SIGINT_ : gb_linux_signal_from_name(signalName);
  pid_t_ fg = 0;
  pid_t_ sid = 0;

  [sess->_ttyLock lock];
  struct tty *tty = sess->_tty;
  if (tty == NULL || atomic_load(&sess->_closed)) {
    [sess->_ttyLock unlock];
    return NO;
  }
  if (isSigInt) {
    const char ctrlC = 0x03;
    tty_input(tty, &ctrlC, 1, false);
    [sess->_ttyLock unlock];
    return YES;
  }
  lock(&tty->lock);
  fg = tty->fg_group;
  sid = tty->session;
  unlock(&tty->lock);
  [sess->_ttyLock unlock];

  lock(&pids_lock);
  if (fg > 1) {
    send_group_signal((dword_t)fg, sig, SIGINFO_NIL);
  } else if (sid > 1) {
    send_group_signal((dword_t)sid, sig, SIGINFO_NIL);
  }
  unlock(&pids_lock);
  return YES;
#else
  (void)tabId; (void)signalName;
  return NO;
#endif
}

- (void)closePtyTab:(NSString *)tabId {
#if defined(GRASSBAG_HAS_ISH) && GRASSBAG_HAS_ISH
  if (tabId.length == 0) return;
  GbIshPtySession *sess = nil;
  [g_registryLock lock];
  sess = g_activePtys[tabId];
  if (sess) [g_activePtys removeObjectForKey:tabId];
  [g_registryLock unlock];
  if (!sess) return;
  gb_ish_sync_memory_governor_timer();

  pid_t_ sid = 0;
  [sess->_ttyLock lock];
  atomic_store(&sess->_closed, true);
  struct tty *tty = sess->_tty;
  sess->_tty = NULL;
  if (tty != NULL) {
    lock(&tty->lock);
    tty->data = NULL;
    sid = tty->session;
    tty_hangup(tty);
    unlock(&tty->lock);
  }
  [sess->_ttyLock unlock];

  if (sid > 1) {
    lock(&pids_lock);
    struct pid *pid = pid_get((dword_t)sid);
    if (pid != NULL) {
      struct tgroup *group;
      list_for_each_entry(&pid->session, group, session) {
        send_signal(group->leader, SIGHUP_, SIGINFO_NIL);
        send_signal(group->leader, SIGKILL_, SIGINFO_NIL);
      }
    }
    unlock(&pids_lock);
  }
#else
  (void)tabId;
#endif
}

@end
