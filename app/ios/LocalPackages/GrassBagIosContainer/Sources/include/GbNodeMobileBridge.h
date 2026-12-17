#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface GbNodeMobileBridge : NSObject

@property (class, readonly) GbNodeMobileBridge *shared;

/// True when `NodeMobile.framework` is embedded and the current iOS/iPadOS version (>= 17.0) supports it.
@property (nonatomic, readonly) BOOL isSupported;

/// Architecture-neutral preflight code; nil means this host can start the container runtime.
@property (nonatomic, readonly, nullable) NSString *unsupportedCode;
@property (nonatomic, readonly) NSInteger minimumOSMajor;

/// Human-readable reason when `isSupported` is NO, or nil when supported.
@property (nonatomic, readonly, nullable) NSString *unsupportedReason;

/// True once the process-singleton `node_start` supervisor thread has been launched.
@property (nonatomic, readonly) BOOL isStarted;

/// Starts `ios-node-supervisor.mjs` on a dedicated 8 MiB background pthread (`node_start`).
/// Idempotent: returns YES if already started.
- (BOOL)startSupervisorWithScriptPath:(NSString *)scriptPath
                              homeDir:(NSString *)homeDir
                               tmpDir:(NSString *)tmpDir
                       supervisorPort:(uint16_t)supervisorPort
                      supervisorToken:(NSString *)supervisorToken
                        nativeRpcPort:(uint16_t)nativeRpcPort
                       nativeRpcToken:(NSString *)nativeRpcToken
                                error:(NSError * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
