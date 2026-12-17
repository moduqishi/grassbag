#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^GbIshDataCallback)(NSData *chunk);
typedef void (^GbIshExitCallback)(int exitCode);

@interface GbIshBridge : NSObject

@property (class, readonly) GbIshBridge *shared;

/// True when `libish.a`, `libish_emu.a`, and `libfakefs.a` were linked at build time.
@property (nonatomic, readonly) BOOL isAvailable;

/// True once the iSH-ARM64 Alpine Linux kernel has booted in this process.
@property (nonatomic, readonly) BOOL isBooted;

/// Boots the embedded iSH-ARM64 kernel once per process against `rootfsPath` (containing `data/` and `meta.db`),
/// and bind-mounts host directories into the Alpine guest:
///   - `/root`                   -> `hostHomePath`
///   - `/var/grassbag/documents` -> `hostDocumentsPath`
///   - `/tmp/grassbag-shared`    -> `hostSharedTmpPath`
///   - `/etc/resolv.conf`        -> `dnsResolvConfPath`
///   - `/etc/grassbag-rpc.env`   -> `rpcEnvFilePath`
- (BOOL)bootWithRootPath:(NSString *)rootfsPath
            hostHomePath:(NSString *)hostHomePath
       hostDocumentsPath:(NSString *)hostDocumentsPath
       hostSharedTmpPath:(NSString *)hostSharedTmpPath
       dnsResolvConfPath:(NSString *)dnsResolvConfPath
          rpcEnvFilePath:(NSString *)rpcEnvFilePath
                   error:(NSError * _Nullable * _Nullable)outError;

/// Refreshes iOS system DNS servers into the bind-mounted `resolv.conf` file (safe across network switches).
- (void)refreshSystemDns;

/// Re-installs iSH-ARM64's non-SA_RESTART `SIGUSR1` handler after co-resident runtimes (such as NodeMobile) initialize.
- (void)reassertSignalHandlers;

/// Spawns a non-interactive process inside Alpine Linux with real-time stdout/stderr pipes.
/// Returns positive guest PID (> 1) on success, or -1 on error.
- (int)executeArgv:(NSArray<NSString *> *)argv
               cwd:(NSString *)guestCwd
       environment:(nullable NSDictionary<NSString *, NSString *> *)environment
         stdinData:(nullable NSData *)stdinData
          onStdout:(nullable GbIshDataCallback)onStdout
          onStderr:(nullable GbIshDataCallback)onStderr
            onExit:(nullable GbIshExitCallback)onExit;

/// Sends a POSIX signal (`SIGINT`, `SIGTERM`, `SIGKILL`, `SIGHUP`) to a running guest PID and its process group.
- (BOOL)signalProcessGroup:(int)guestPid signalName:(NSString *)signalName;

/// Opens an independent POSIX PTY shell session (`/bin/sh -l`) inside Alpine Linux for `tabId`.
- (BOOL)openPtyTab:(NSString *)tabId
               cwd:(NSString *)guestCwd
              cols:(int)cols
              rows:(int)rows
       environment:(nullable NSDictionary<NSString *, NSString *> *)environment
          onOutput:(GbIshDataCallback)onOutput
            onExit:(GbIshExitCallback)onExit;

- (BOOL)writePtyTab:(NSString *)tabId data:(NSData *)data;
- (BOOL)resizePtyTab:(NSString *)tabId cols:(int)cols rows:(int)rows;
- (BOOL)signalPtyTab:(NSString *)tabId signalName:(NSString *)signalName;
- (void)closePtyTab:(NSString *)tabId;

@end

NS_ASSUME_NONNULL_END
