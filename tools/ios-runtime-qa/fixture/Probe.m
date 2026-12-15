// SPDX-FileCopyrightText: 2026 moduqishi
// SPDX-License-Identifier: MIT
// Standalone simulator QA. Not a Runner delegate, not a process-restart API.
#import <UIKit/UIKit.h>
#import <sys/resource.h>
#import <time.h>
#import <stdlib.h>
#import <string.h>

extern int node_start(int argc, char *argv[]);

static NSString *canonical(NSString *path) {
    if (!path) return nil;
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return nil;
    NSString *result = [NSString stringWithUTF8String:resolved];
    free(resolved);
    return result;
}

static int runNode(NSString *root, NSString *work) {
    const char *sandbox = work.fileSystemRepresentation;
    for (NSString *name in @[@"HOME", @"TMPDIR", @"XDG_DATA_HOME", @"XDG_CONFIG_HOME",
                              @"GRASSBAG_DSH_SOCKET_ROOT"]) {
        if (setenv(name.UTF8String, sandbox, 1) != 0) return 90;
    }
    for (NSString *name in @[@"NODE_OPTIONS", @"NODE_PATH", @"GRASSBAG_DSH_REGISTRY_PREPARE",
                              @"HTTP_PROXY", @"HTTPS_PROXY", @"ALL_PROXY", @"NODE_USE_ENV_PROXY",
                              @"OPENAI_API_KEY", @"DEEPSEEK_API_KEY"]) {
        unsetenv(name.UTF8String);
    }
    NSArray<NSString *> *args = @[
        @"node", @"--jitless", @"--no-addons", @"--no-global-search-paths", @"--permission",
        [@"--allow-fs-read=" stringByAppendingString:root],
        [@"--allow-fs-read=" stringByAppendingString:work],
        [@"--allow-fs-write=" stringByAppendingString:work],
        @"--require", [root stringByAppendingPathComponent:@"loopback-only.cjs"],
        [root stringByAppendingPathComponent:@"probe.mjs"], work
    ];
    // libuv expects argv to be a contiguous, writable block.
    size_t bytes = 0;
    for (NSString *arg in args) bytes += strlen(arg.UTF8String) + 1;
    char *storage = calloc(bytes, 1);
    char **argv = calloc(args.count + 1, sizeof(char *));
    if (!storage || !argv) { free(storage); free(argv); return 91; }
    size_t offset = 0;
    for (NSUInteger i = 0; i < args.count; i++) {
        const char *value = args[i].UTF8String;
        size_t length = strlen(value) + 1;
        argv[i] = memcpy(storage + offset, value, length);
        offset += length;
    }
    int status = node_start((int)args.count, argv);
    free(argv);
    free(storage);
    return status;
}

static void probe(NSString *family) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *base = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *home = [base URLByAppendingPathComponent:@"GrassBagOfflineProbe" isDirectory:YES];
    if (![fm createDirectoryAtURL:home withIntermediateDirectories:YES attributes:nil error:NULL]) return;
    NSString *root = canonical([NSBundle.mainBundle pathForResource:@"Fixture" ofType:nil]);
    NSString *work = canonical(home.path);
    if (!root || !work) return;
    struct timespec start, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    int code = runNode(root, work);
    clock_gettime(CLOCK_MONOTONIC, &end);
    struct rusage usage = {0};
    getrusage(RUSAGE_SELF, &usage);
    double elapsed = (end.tv_sec - start.tv_sec) * 1000.0 + (end.tv_nsec - start.tv_nsec) / 1000000.0;
    NSDictionary *result = @{@"exitCode":@(code), @"elapsedMs":@(elapsed),
                             @"peakRssBytes":@(usage.ru_maxrss), @"family":family};
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
    [data writeToURL:[home URLByAppendingPathComponent:@"native.json"] atomically:YES];
}

@interface GBScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@interface GBProbe : UIResponder <UIApplicationDelegate>
@end

@implementation GBProbe
- (UISceneConfiguration *)application:(UIApplication *)app
    configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:@"Offline Probe" sessionRole:session.role];
    config.delegateClass = GBScene.class;
    return config;
}
@end

@implementation GBScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [[UIViewController alloc] init];
    self.window.backgroundColor = UIColor.systemBackgroundColor;
    [self.window makeKeyAndVisible];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIUserInterfaceIdiom idiom = UIDevice.currentDevice.userInterfaceIdiom;
        NSString *family = idiom == UIUserInterfaceIdiomPad ? @"iPad" :
                           idiom == UIUserInterfaceIdiomPhone ? @"iPhone" : @"unknown";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool { probe(family); }
        });
    });
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(GBProbe.class)); }
}
