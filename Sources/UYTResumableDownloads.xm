// UYTResumableDownloads.xm - see UYTResumableDownloads.h for the overview.
//
// Pieces:
//   1. Journal      - <key>.part (raw bytes) + <key>.json (persisted length,
//                     clen, url, videoID). The .json is only rewritten after
//                     the .part was fsync'ed, so it never claims bytes that a
//                     crash or power loss could have dropped.
//   2. Protocol     - UYTResumableURLProtocol, injected into uYou's
//                     AFURLSessionManager session. Replays the .part, then
//                     fetches the missing ranges over several connections.
//                     Every range has its own retry state and deadline, idle
//                     connections take over the tail of slow ones, streams
//                     share a global connection budget, and expired links are
//                     re-resolved. Scheduling decisions live in UYTRDPlan.h.
//   3. Coordinator  - if a uYou task still dies of a transient error, swallow
//                     the failure and restart that DownloadItem with backoff
//                     (and immediately when the app becomes active again).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <errno.h>
#import <stdlib.h>
#import <stdio.h>
#import "UYTResumableDownloads.h"
#import "DownloadPipeline.h"
#import "UYTLog.h"
#import "UYTRDPlan.h"

static NSString * const kUYTRDErrorDomain = @"UYTResumable";
typedef NS_ENUM(NSInteger, UYTRDErrorCode) {
    UYTRDErrorTransient     = 1,   // retry later (coordinator restarts the item)
    UYTRDErrorSourceChanged = 2,   // the video's stream changed - cannot continue
    UYTRDErrorUnresolvable  = 3,   // link expired and could not be refreshed
    UYTRDErrorDisk          = 4,   // could not write the cache file
    UYTRDErrorRangeRejected = 5,   // response did not match the requested byte range
};

static const NSUInteger kUYTRDDiskReadSize = 1024 * 1024;  // replay block handed to the client
static const NSUInteger kUYTRDMaxRefreshMisses = 2;       // refresh answers without this exact stream

static NSTimeInterval UYTRDNow(void) { return [[NSDate date] timeIntervalSince1970]; }

static NSError *UYTRDError(UYTRDErrorCode code, NSString *why) {
    return [NSError errorWithDomain:kUYTRDErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: why ?: @"resumable download error"}];
}

#pragma mark - Settings

NSString * const UYTResumableConnectionsKey = @"uYouEnhancedDownloadConnections";

NSUInteger UYTResumableDefaultConnectionCount(void) { return kUYTRDDefaultConnections; }

NSUInteger UYTResumableConnectionCount(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    id stored = [d objectForKey:UYTResumableConnectionsKey];
    BOOL has = [stored respondsToSelector:@selector(integerValue)];
    NSInteger n = has ? [stored integerValue] : 0;
    return uytrd_preferred_connections((int)MAX(MIN(n, (NSInteger)1000), (NSInteger)-1), has ? 1 : 0);
}

#pragma mark - Error classification

static BOOL UYTRDIsTransient(NSError *e) {
    if (!e) return NO;
    if ([e.domain isEqualToString:kUYTRDErrorDomain]) return e.code == UYTRDErrorTransient;
    if ([e.domain isEqualToString:NSURLErrorDomain]) {
        switch (e.code) {
            case NSURLErrorTimedOut:
            case NSURLErrorNetworkConnectionLost:
            case NSURLErrorNotConnectedToInternet:
            case NSURLErrorCannotConnectToHost:
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
            case NSURLErrorInternationalRoamingOff:
            case NSURLErrorCallIsActive:
            case NSURLErrorDataNotAllowed:
            case NSURLErrorSecureConnectionFailed:
            case NSURLErrorBackgroundSessionWasDisconnected:
                return YES;
            default:
                return NO;
        }
    }
    if ([e.domain isEqualToString:NSPOSIXErrorDomain]) {
        switch (e.code) {
            case ECONNRESET: case ECONNABORTED: case ENETDOWN: case ENETUNREACH:
            case ENETRESET: case ETIMEDOUT: case EPIPE: case EHOSTUNREACH:
                return YES;
            default:
                return NO;
        }
    }
    return NO;
}

#pragma mark - Paths and journal

static NSString *UYTRDDirectory(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Application Support, not Caches/tmp: iOS purges those under storage
        // pressure while the app is not running, which is exactly when a
        // half-finished download has to survive.
        NSString *base = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
        if (!base.length) base = NSTemporaryDirectory();
        NSString *d = [base stringByAppendingPathComponent:@"UYTResumable"];
        [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSURL fileURLWithPath:d isDirectory:YES] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        dir = d;
    });
    return dir;
}

static NSString *UYTRDPartPath(NSString *key) {
    return [UYTRDDirectory() stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"part"]];
}

static NSString *UYTRDJournalPath(NSString *key) {
    return [UYTRDDirectory() stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];
}

static NSMutableDictionary *UYTRDReadJournal(NSString *key) {
    NSData *d = [NSData dataWithContentsOfFile:UYTRDJournalPath(key)];
    if (!d.length) return nil;
    id j = nil;
    @try { j = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil]; }
    @catch (NSException *e) { j = nil; }
    return [j isKindOfClass:[NSMutableDictionary class]] ? (NSMutableDictionary *)j : nil;
}

static BOOL UYTRDWriteJournal(NSString *key, NSDictionary *journal) {
    if (!key.length || !journal) return NO;
    NSData *d = nil;
    @try { d = [NSJSONSerialization dataWithJSONObject:journal options:0 error:nil]; }
    @catch (NSException *e) { d = nil; }
    return d && [d writeToFile:UYTRDJournalPath(key) options:NSDataWritingAtomic error:nil];
}

static void UYTRDRemoveEntry(NSString *key) {
    if (!key.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:UYTRDJournalPath(key) error:nil];
    [fm removeItemAtPath:UYTRDPartPath(key) error:nil];
}

#pragma mark - URL identity

static NSDictionary<NSString *, NSString *> *UYTRDQuery(NSURL *url) {
    NSMutableDictionary<NSString *, NSString *> *q = [NSMutableDictionary dictionary];
    if (!url) return q;
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *it in c.queryItems ?: @[]) {
        if (it.name.length && it.value && !q[it.name]) q[it.name] = it.value;
    }
    return q;
}

static BOOL UYTRDIsMediaURL(NSURL *url) {
    if (!url) return NO;
    NSString *host = url.host.lowercaseString ?: @"";
    BOOL googleVideo = [host isEqualToString:@"googlevideo.com"] || [host hasSuffix:@".googlevideo.com"];
    return googleVideo && [url.path rangeOfString:@"videoplayback"].location != NSNotFound;
}

static NSString *UYTRDSanitize(NSString *s) {
    if (!s.length) return @"";
    NSMutableString *out = [NSMutableString string];
    NSCharacterSet *ok = [NSCharacterSet characterSetWithCharactersInString:
                          @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
    for (NSUInteger i = 0; i < s.length && out.length < 48; i++) {
        unichar ch = [s characterAtIndex:i];
        if ([ok characterIsMember:ch]) [out appendFormat:@"%C", ch];
    }
    return out;
}

// The key names the exact media file, independent of the (expiring) URL:
// itag + lmt (the format's last-modified stamp) + clen (its byte length).
// A refreshed link for the same stream yields the same key, so the bytes
// already on disk stay valid. No clen -> no key -> not claimed (plain uYou).
static NSString *UYTRDKeyForURL(NSURL *url) {
    if (!UYTRDIsMediaURL(url)) return nil;
    NSDictionary<NSString *, NSString *> *q = UYTRDQuery(url);
    NSString *itag = UYTRDSanitize(q[@"itag"]);
    NSString *clen = UYTRDSanitize(q[@"clen"]);
    if (!itag.length || !clen.length || strtoull(clen.UTF8String, NULL, 10) == 0) return nil;
    NSString *lmt = UYTRDSanitize(q[@"lmt"]);
    if (lmt.length) return [NSString stringWithFormat:@"%@_%@_%@", itag, lmt, clen];
    NSString *vidHint = UYTRDSanitize(q[@"id"]);
    if (vidHint.length) return [NSString stringWithFormat:@"%@_%@_%@", itag, vidHint, clen];
    return nil;
}

static unsigned long long UYTRDClenOfURL(NSURL *url) {
    NSString *clen = UYTRDQuery(url)[@"clen"];
    return clen.length ? strtoull(clen.UTF8String, NULL, 10) : 0;
}

// uYou hands staged SABR files to its download session. Use a private URL
// handled by this protocol so the AF destination and completion still run.
static NSString * const kUYTRDStagedHost = @"uyt-staged.invalid";
static NSString * const kUYTRDCleanRequest = @"UYTResumableCleanRequest";
static NSString * const kUYTRDWholeRequest = @"UYTResumableWholeRequest";
static NSString * const kUYTRDCreatingItem = @"UYTResumableCreatingItem";
static void *kUYTRDNextRequestKey = &kUYTRDNextRequestKey;
static void *kUYTRDLastFailureKey = &kUYTRDLastFailureKey;
static void *kUYTRDWholeTaskKey = &kUYTRDWholeTaskKey;
// @{task, pct}: progress of a running repair (SABR download) for that task.
static void *kUYTRDHealProgressKey = &kUYTRDHealProgressKey;

static NSString *UYTRDStagedDirectory(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
    return [docs stringByAppendingPathComponent:@"Downloaded"];
}

static NSString *UYTRDStagedPath(NSURL *url) {
    if (![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:kUYTRDStagedHost]) return nil;
    NSString *name = url.lastPathComponent;
    if (![url.path isEqualToString:[@"/" stringByAppendingString:name ?: @""]]) return nil;
    if (![@[@"m4a", @"mp4"] containsObject:name.pathExtension]) return nil;
    return [UYTRDStagedDirectory() stringByAppendingPathComponent:name];
}

static NSURL *UYTRDStagedTransportURL(NSURL *file) {
    if (!file.isFileURL || ![file.path.stringByDeletingLastPathComponent isEqualToString:UYTRDStagedDirectory()]) return nil;
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = @"https";
    components.host = kUYTRDStagedHost;
    components.path = [@"/" stringByAppendingString:file.lastPathComponent];
    NSURL *url = components.URL;
    return UYTRDStagedPath(url) ? url : nil;
}

NSURL *UYTResumableUnresolvedAudioURL(void) {
    static NSURL *url;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        url = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@/resolve-audio", kUYTRDStagedHost]];
    });
    return url;
}

static NSURL *UYTRDFreshSourceURL(void) {
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://%@/retry-download", kUYTRDStagedHost]];
}

BOOL UYTResumableCanLoadURL(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) return NO;
    if ([url isEqual:UYTRDFreshSourceURL()]) return YES;
    if (url.isFileURL) return UYTRDStagedTransportURL(url) != nil;
    NSString *scheme = url.scheme.lowercaseString;
    return url.host.length && ![url.host isEqualToString:kUYTRDStagedHost] &&
        ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]);
}

static BOOL UYTRDIsInvalidURLError(NSError *error) {
    return [error.domain isEqualToString:NSURLErrorDomain] &&
        (error.code == NSURLErrorUnsupportedURL || error.code == NSURLErrorBadURL);
}

#pragma mark - Shared state (registry of download keys, keys being transferred)

static dispatch_queue_t UYTRDStateQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("uyt.resumable.state", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static NSMutableDictionary<NSString *, NSString *> *gUYTRDKeyVideo;   // key -> videoID ("" = unknown)
static NSMutableSet<NSString *> *gUYTRDBusyKeys;                       // keys with a live transfer

static void UYTRDEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gUYTRDKeyVideo = [NSMutableDictionary dictionary];
        gUYTRDBusyKeys = [NSMutableSet set];
    });
}

void UYTResumableRegisterDownloadURL(NSString *videoID, NSURL *url) {
    @try {
        NSString *key = UYTRDKeyForURL(url);
        if (!key) return;
        NSString *vid = videoID.length ? [videoID copy] : @"";
        UYTRDEnsureState();
        dispatch_sync(UYTRDStateQueue(), ^{
            NSString *old = gUYTRDKeyVideo[key];
            if (!old.length || vid.length) gUYTRDKeyVideo[key] = vid;
        });
    } @catch (NSException *e) {}
}

static BOOL UYTRDIsKnownKey(NSString *key) {
    if (!key.length) return NO;
    UYTRDEnsureState();
    __block BOOL known = NO;
    dispatch_sync(UYTRDStateQueue(), ^{ known = gUYTRDKeyVideo[key] != nil; });
    // A journal on disk means we started this exact stream before (possibly in
    // an earlier launch): claim it so the saved bytes are reused.
    return known || [[NSFileManager defaultManager] fileExistsAtPath:UYTRDJournalPath(key)];
}

static NSString *UYTRDVideoIDForKey(NSString *key) {
    if (!key.length) return nil;
    UYTRDEnsureState();
    __block NSString *vid = nil;
    dispatch_sync(UYTRDStateQueue(), ^{ vid = gUYTRDKeyVideo[key]; });
    return vid.length ? vid : nil;
}

static BOOL UYTRDTryAcquire(NSString *key) {
    UYTRDEnsureState();
    __block BOOL ok = NO;
    dispatch_sync(UYTRDStateQueue(), ^{
        if (![gUYTRDBusyKeys containsObject:key]) { [gUYTRDBusyKeys addObject:key]; ok = YES; }
    });
    return ok;
}

static void UYTRDRelease(NSString *key) {
    if (!key.length) return;
    UYTRDEnsureState();
    dispatch_sync(UYTRDStateQueue(), ^{ [gUYTRDBusyKeys removeObject:key]; });
}

static void UYTRDRemoveIdleEntry(NSString *key) {
    if (!key.length || !UYTRDTryAcquire(key)) return;
    @try { UYTRDRemoveEntry(key); }
    @finally { UYTRDRelease(key); }
}

#pragma mark - Background execution while transfers run

static NSInteger gUYTRDActiveTransfers = 0;                 // main thread only
static UIBackgroundTaskIdentifier gUYTRDBackgroundTask = 0; // set to Invalid in %ctor

static void UYTRDActivityChanged(BOOL began) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gUYTRDActiveTransfers += began ? 1 : -1;
        if (gUYTRDActiveTransfers < 0) gUYTRDActiveTransfers = 0;
        UIApplication *app = [UIApplication sharedApplication];
        if (!app) return;
        if (gUYTRDActiveTransfers > 0 && gUYTRDBackgroundTask == UIBackgroundTaskInvalid) {
            // Buys a few minutes after the user leaves the app. Every chunk is
            // already journaled, so expiry only pauses the transfer.
            gUYTRDBackgroundTask = [app beginBackgroundTaskWithName:@"uYouEnhanced download" expirationHandler:^{
                if (gUYTRDBackgroundTask != UIBackgroundTaskInvalid) {
                    [app endBackgroundTask:gUYTRDBackgroundTask];
                    gUYTRDBackgroundTask = UIBackgroundTaskInvalid;
                }
            }];
        } else if (gUYTRDActiveTransfers == 0 && gUYTRDBackgroundTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:gUYTRDBackgroundTask];
            gUYTRDBackgroundTask = UIBackgroundTaskInvalid;
        }
    });
}

#pragma mark - Upstream session (our own, never routed through the protocol)

@class UYTResumableURLProtocol;

@interface UYTResumableURLProtocol : NSURLProtocol
- (NSURLSessionResponseDisposition)uyt_chunkTask:(NSURLSessionTask *)task didReceiveResponse:(NSURLResponse *)response;
- (void)uyt_chunkTask:(NSURLSessionTask *)task didReceiveData:(NSData *)data;
- (void)uyt_chunkTask:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error;
- (void)uyt_wake;
- (void)uyt_refill;
@end

static void UYTRDRefreshItemProgress(NSURLSessionTask *task);

static BOOL gUYTRDProtocolInstalled = NO;
static BOOL gUYTRDAllowsCellular = YES;
static BOOL gUYTRDAllowsExpensive = YES;
static BOOL gUYTRDAllowsConstrained = YES;

static void UYTRDBudgetRelease(BOOL wake);

@interface UYTRDRouter : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMapTable<NSNumber *, UYTResumableURLProtocol *> *owners;
@property (nonatomic, strong) NSObject *lock;
+ (instancetype)shared;
- (NSURLSessionDataTask *)taskWithRequest:(NSURLRequest *)request owner:(UYTResumableURLProtocol *)owner;
@end

@implementation UYTRDRouter

+ (instancetype)shared {
    static UYTRDRouter *router = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        router = [UYTRDRouter new];
        router.owners = [NSMapTable strongToWeakObjectsMapTable];
        router.lock = [NSObject new];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 20;       // idle timeout per request; the range is retried
        cfg.timeoutIntervalForResource = 30 * 60;  // a slow 8 MiB request keeps its received bytes anyway
        cfg.HTTPMaximumConnectionsPerHost = kUYTRDGlobalConnections;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.URLCache = nil;
        // Honour the same network policy uYou's own session uses.
        cfg.allowsCellularAccess = gUYTRDAllowsCellular;
        cfg.allowsExpensiveNetworkAccess = gUYTRDAllowsExpensive;
        cfg.allowsConstrainedNetworkAccess = gUYTRDAllowsConstrained;
        NSOperationQueue *q = [NSOperationQueue new];
        q.maxConcurrentOperationCount = 1;
        q.name = @"uyt.resumable.router";
        router.session = [NSURLSession sessionWithConfiguration:cfg delegate:router delegateQueue:q];
    });
    return router;
}

- (NSURLSessionDataTask *)taskWithRequest:(NSURLRequest *)request owner:(UYTResumableURLProtocol *)owner {
    NSURLSessionDataTask *t = [self.session dataTaskWithRequest:request];
    @synchronized (self.lock) { [self.owners setObject:owner forKey:@(t.taskIdentifier)]; }
    return t;
}

- (UYTResumableURLProtocol *)ownerOf:(NSURLSessionTask *)task remove:(BOOL)remove {
    @synchronized (self.lock) {
        NSNumber *k = @(task.taskIdentifier);
        UYTResumableURLProtocol *o = [self.owners objectForKey:k];
        if (remove) [self.owners removeObjectForKey:k];
        return o;
    }
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    UYTResumableURLProtocol *o = [self ownerOf:dataTask remove:NO];
    completionHandler(o ? [o uyt_chunkTask:dataTask didReceiveResponse:response] : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    UYTResumableURLProtocol *o = [self ownerOf:dataTask remove:NO];
    if (o) [o uyt_chunkTask:dataTask didReceiveData:data];
    else [dataTask cancel];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    UYTResumableURLProtocol *o = [self ownerOf:task remove:YES];
    // Every router task holds one slot of the shared connection budget,
    // whether or not its owner still exists.
    UYTRDBudgetRelease(YES);
    if (o) [o uyt_chunkTask:task didCompleteWithError:error];
}

@end

#pragma mark - Live transfers (for the wake-up on app activation)

static NSHashTable<UYTResumableURLProtocol *> *gUYTRDLiveLoaders;
static NSObject *gUYTRDLiveLock;

static void UYTRDTrackLoader(UYTResumableURLProtocol *p, BOOL add) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gUYTRDLiveLoaders = [NSHashTable weakObjectsHashTable];
        gUYTRDLiveLock = [NSObject new];
    });
    @synchronized (gUYTRDLiveLock) {
        if (add) [gUYTRDLiveLoaders addObject:p];
        else [gUYTRDLiveLoaders removeObject:p];
    }
}

static void UYTRDWakeAllLoaders(void) {
    if (!gUYTRDLiveLock) return;
    NSArray<UYTResumableURLProtocol *> *all = nil;
    @synchronized (gUYTRDLiveLock) { all = gUYTRDLiveLoaders.allObjects; }
    for (UYTResumableURLProtocol *p in all) [p uyt_wake];
}

#pragma mark - Connection budget shared by every live stream

// All streams (both legs of every download) share kUYTRDGlobalConnections
// requests. Each stream may use its preference up to an equal share, and a
// stream with nothing in flight may always start one request. The router
// releases a slot when a request really finishes, even if its owner is gone.
static NSObject *gUYTRDBudgetLock;
static NSHashTable<UYTResumableURLProtocol *> *gUYTRDBudgetStreams;
static unsigned gUYTRDInFlight = 0;

static void UYTRDEnsureBudget(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gUYTRDBudgetLock = [NSObject new];
        gUYTRDBudgetStreams = [NSHashTable weakObjectsHashTable];
    });
}

static void UYTRDBudgetWakeAll(void) {
    NSArray<UYTResumableURLProtocol *> *all = nil;
    @synchronized (gUYTRDBudgetLock) { all = gUYTRDBudgetStreams.allObjects; }
    for (UYTResumableURLProtocol *p in all) [p uyt_refill];
}

static void UYTRDBudgetJoin(UYTResumableURLProtocol *p, BOOL join) {
    UYTRDEnsureBudget();
    @synchronized (gUYTRDBudgetLock) {
        if (join) [gUYTRDBudgetStreams addObject:p];
        else [gUYTRDBudgetStreams removeObject:p];
    }
    // Shares change for everybody when a stream comes or goes.
    UYTRDBudgetWakeAll();
}

static unsigned UYTRDBudgetShare(unsigned preferred) {
    UYTRDEnsureBudget();
    @synchronized (gUYTRDBudgetLock) {
        return uytrd_fair_share(preferred, (unsigned)MAX((NSUInteger)1, gUYTRDBudgetStreams.allObjects.count));
    }
}

static BOOL UYTRDBudgetAcquire(unsigned mine, unsigned preferred) {
    UYTRDEnsureBudget();
    @synchronized (gUYTRDBudgetLock) {
        unsigned share = uytrd_fair_share(preferred, (unsigned)MAX((NSUInteger)1, gUYTRDBudgetStreams.allObjects.count));
        if (!uytrd_may_start(mine, share, gUYTRDInFlight)) return NO;
        gUYTRDInFlight++;
        return YES;
    }
}

static void UYTRDBudgetRelease(BOOL wake) {
    UYTRDEnsureBudget();
    @synchronized (gUYTRDBudgetLock) { if (gUYTRDInFlight) gUYTRDInFlight--; }
    if (wake) UYTRDBudgetWakeAll();
}

#pragma mark - Progress snapshots for the UI

@interface UYTRDTaskProgress : NSObject
@property (atomic, assign) unsigned long long have;
@property (atomic, assign) unsigned long long total;
@property (atomic, assign) double rate;
@property (atomic, assign) float shownPct;
@property (atomic, assign) float lastNotifiedPct;
@property (atomic, assign) double lastNotify;
@property (atomic, assign) BOOL managed;
@property (atomic, assign) BOOL validated;
@end
@implementation UYTRDTaskProgress
@end

static void *kUYTRDTaskProgressKey = &kUYTRDTaskProgressKey;
static NSObject *gUYTRDProgressLock;

static UYTRDTaskProgress *UYTRDProgressForTask(NSURLSessionTask *task, BOOL create) {
    if (!task) return nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gUYTRDProgressLock = [NSObject new]; });
    @synchronized (gUYTRDProgressLock) {
        UYTRDTaskProgress *tp = objc_getAssociatedObject(task, kUYTRDTaskProgressKey);
        if (!tp && create) {
            tp = [UYTRDTaskProgress new];
            objc_setAssociatedObject(task, kUYTRDTaskProgressKey, tp, OBJC_ASSOCIATION_RETAIN);
        }
        return tp;
    }
}

static NSMapTable<NSURLSessionTask *, UYTResumableURLProtocol *> *gUYTRDTaskLoaders;   // weak -> weak

static void UYTRDRegisterTaskLoader(NSURLSessionTask *task, UYTResumableURLProtocol *p) {
    if (!task) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gUYTRDTaskLoaders = [NSMapTable weakToWeakObjectsMapTable]; });
    @synchronized (gUYTRDTaskLoaders) {
        if (p) [gUYTRDTaskLoaders setObject:p forKey:task];
        else [gUYTRDTaskLoaders removeObjectForKey:task];
    }
}

static UYTResumableURLProtocol *UYTRDLoaderForTask(NSURLSessionTask *task) {
    if (!task || !gUYTRDTaskLoaders) return nil;
    @synchronized (gUYTRDTaskLoaders) { return [gUYTRDTaskLoaders objectForKey:task]; }
}

#pragma mark - The protocol

// One Range request in flight. `limit` can shrink while it runs (another
// request takes over its tail); bytes past `limit` are dropped.
@interface UYTRDPiece : NSObject
@property (nonatomic, assign) unsigned long long start;       // first byte requested
@property (nonatomic, assign) unsigned long long requestEnd;  // one past the last byte requested
@property (nonatomic, assign) unsigned long long limit;       // one past the last byte still wanted
@property (nonatomic, assign) unsigned long long acceptEnd;   // one past the last byte the response carries
@property (nonatomic, assign) unsigned long long serverEnd;   // where the server stops sending
@property (nonatomic, assign) unsigned long long received;    // bytes written so far
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, assign) UYTRDResponseVerdict verdict;
@property (nonatomic, assign) BOOL responded;
@property (nonatomic, assign) BOOL retired;                   // cancelled by us; callbacks are stale
@property (nonatomic, assign) BOOL reachedLimit;              // cancelled by us after the last wanted byte
@property (nonatomic, assign) NSUInteger generation;          // link generation it was started with
@property (nonatomic, assign) double retryAfter;
@property (nonatomic, assign) double startedAt;
@property (nonatomic, assign) UYTRDWork work;                 // retry state of this range
@property (nonatomic, strong) NSURLSessionDataTask *task;
@end
@implementation UYTRDPiece
- (unsigned long long)cursor { return self.start + self.received; }
@end

@interface UYTResumableURLProtocol () {
    UYTRDSpanSet _doneSpans; // on disk past the prefix (work queue only)
    UYTRDWorkList _missing;  // still to fetch, with retry state (work queue only)
}
@property (nonatomic, strong) NSThread *clientThread;
@property (nonatomic, copy) NSArray<NSString *> *clientModes;
@property (atomic, strong) dispatch_queue_t work;
@property (atomic, assign) BOOL stopped;
@property (atomic, copy) NSArray<NSURLSessionTask *> *taskSnapshot;   // for -stopLoading
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *taskRanges; // @synchronized
@property (atomic, assign) unsigned long long total;                  // full stream length (clen)
@property (atomic, assign) BOOL refillQueued;

// Snapshot for the progress UI (written on `work`, read anywhere).
@property (atomic, assign) unsigned long long statHave;
@property (atomic, assign) double statRate;
@property (atomic, weak) NSURLSessionTask *clientTask;
@property (nonatomic, strong) UYTRDTaskProgress *taskProgress;

// Everything below is only touched on `work`.
@property (nonatomic, copy) NSString *key;
@property (nonatomic, strong) NSURL *currentURL;
@property (nonatomic, assign) NSUInteger urlGeneration;
@property (nonatomic, strong) NSMutableDictionary *journal;
@property (nonatomic, strong) NSFileHandle *handle;
@property (nonatomic, strong) NSFileHandle *reader;
@property (nonatomic, copy) NSString *readPath;
@property (nonatomic, assign) BOOL delivering;
@property (nonatomic, assign) unsigned long long persisted;    // contiguous bytes from 0 on disk
@property (nonatomic, strong) NSMutableArray<UYTRDPiece *> *pieces;   // in flight, including retired
@property (nonatomic, assign) unsigned preferredConnections;
@property (nonatomic, assign) unsigned long long deliverFrom;  // first byte the client asked for
@property (nonatomic, assign) unsigned long long deliverTo;    // one past the last byte to send
@property (nonatomic, assign) unsigned long long sentUpTo;     // next byte the client receives
@property (nonatomic, assign) unsigned long long dirtyBytes;   // written since the last checkpoint
@property (nonatomic, assign) double lastCheckpoint;
@property (nonatomic, assign) BOOL checkpointScheduled;
@property (nonatomic, assign) BOOL clientRanged;
@property (nonatomic, assign) BOOL acquired;
@property (nonatomic, assign) BOOL joinedBudget;
@property (nonatomic, assign) BOOL activityCounted;
@property (nonatomic, assign) BOOL cleanedUp;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, assign) BOOL refreshWaiting;             // refresh waits for the network
@property (nonatomic, assign) NSUInteger refreshGeneration;
@property (nonatomic, assign) NSUInteger refreshMisses;        // answers without this stream
@property (nonatomic, assign) NSUInteger refreshesWithoutBytes;
@property (nonatomic, assign) NSUInteger refreshBackoff;
@property (nonatomic, assign) double throttleUntil;
@property (nonatomic, assign) double wakeDeadline;
@property (nonatomic, assign) NSUInteger wakeGeneration;
@property (nonatomic, assign) double startedAt;
@property (nonatomic, assign) unsigned long long fetchedBytes; // network bytes this attempt
@property (nonatomic, assign) unsigned long long resumedBytes; // bytes found on disk at start
@property (nonatomic, assign) unsigned long long sampleBytes;
@property (nonatomic, assign) double sampleStart;
@property (nonatomic, assign) double lastPublish;
@property (nonatomic, assign) NSUInteger steals;
@property (nonatomic, assign) NSUInteger failures;
@property (nonatomic, strong) NSURL *reportedWorkingURL;
@end

@implementation UYTResumableURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    @try {
        NSString *method = request.HTTPMethod.length ? request.HTTPMethod.uppercaseString : @"GET";
        if (![method isEqualToString:@"GET"]) return NO;
        if ([request.URL isEqual:UYTResumableUnresolvedAudioURL()] || [request.URL isEqual:UYTRDFreshSourceURL()] ||
            UYTRDStagedPath(request.URL)) return YES;
        if ([NSURLProtocol propertyForKey:kUYTRDWholeRequest inRequest:request] || !UYTRDIsMediaURL(request.URL)) return NO;
        NSString *key = UYTRDKeyForURL(request.URL);
        return key.length && UYTRDIsKnownKey(key);
    } @catch (NSException *e) {
        return NO;
    }
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)dealloc {
    uytrd_set_free(&_doneSpans);
    uytrd_work_free(&_missing);
}

#pragma mark Client-thread plumbing

- (void)uyt_runBlock:(dispatch_block_t)block {
    if (block) block();
}

// NSURLProtocol client callbacks must happen on the thread that called
// -startLoading, in its run-loop mode, and in order.
- (void)onClient:(dispatch_block_t)block {
    NSThread *t = self.clientThread;
    if (!t || !block) return;
    [self performSelector:@selector(uyt_runBlock:) onThread:t withObject:[block copy]
            waitUntilDone:NO modes:self.clientModes ?: @[NSDefaultRunLoopMode]];
}

- (NSUInteger)liveCount {
    NSUInteger n = 0;
    for (UYTRDPiece *p in self.pieces) if (!p.retired) n++;
    return n;
}

// Deliver cached and live bytes through the same ordered pump. At most one
// block waits for a client, and its run loop never blocks the transfer queue.
- (void)pumpClient {
    if (self.delivering || self.stopped || self.done) return;
    if (self.sentUpTo >= self.deliverTo && self.persisted >= self.deliverTo && [self liveCount] == 0) {
        [self complete];
        return;
    }
    unsigned long long end = MIN(self.persisted, self.deliverTo);
    if (self.sentUpTo >= end) return;

    if (!self.reader) self.reader = [NSFileHandle fileHandleForReadingAtPath:self.readPath];
    NSUInteger count = (NSUInteger)MIN((unsigned long long)kUYTRDDiskReadSize, end - self.sentUpTo);
    NSData *data = nil;
    if ([self.reader seekToOffset:self.sentUpTo error:nil]) data = [self.reader readDataUpToLength:count error:nil];
    if (data.length != count) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"download cache could not be read")];
        return;
    }
    self.delivering = YES;
    [self onClient:^{
        if (self.stopped) return;
        [self.client URLProtocol:self didLoadData:data];
        dispatch_async(self.work, ^{
            self.delivering = NO;
            self.sentUpTo += data.length;
            [self pumpClient];
        });
    }];
}

#pragma mark Lifecycle

- (void)startLoading {
    self.clientThread = [NSThread currentThread];
    NSString *mode = [[NSRunLoop currentRunLoop] currentMode];
    self.clientModes = (mode.length && ![mode isEqualToString:NSDefaultRunLoopMode])
        ? @[NSDefaultRunLoopMode, mode] : @[NSDefaultRunLoopMode];
    self.work = dispatch_queue_create("uyt.resumable.transfer", DISPATCH_QUEUE_SERIAL);
    if (self.stopped) return;
    if ([self.request.URL isEqual:UYTResumableUnresolvedAudioURL()] || [self.request.URL isEqual:UYTRDFreshSourceURL()]) {
        [self.client URLProtocol:self didFailWithError:UYTRDError(UYTRDErrorSourceChanged, @"download source needs resolving")];
        return;
    }
    self.key = UYTRDKeyForURL(self.request.URL);
    self.currentURL = self.request.URL;
    self.taskRanges = [NSMutableDictionary dictionary];
    self.taskSnapshot = @[];
    self.pieces = [NSMutableArray array];
    self.preferredConnections = (unsigned)UYTResumableConnectionCount();
    self.startedAt = UYTRDNow();

    // A resume (uYou pause -> resume data) asks for "bytes=A-" or "bytes=A-B".
    self.deliverFrom = 0;
    self.deliverTo = 0;
    self.clientRanged = NO;
    NSString *range = [self.request valueForHTTPHeaderField:@"Range"];
    if ([range hasPrefix:@"bytes="]) {
        NSArray<NSString *> *parts = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
        if (parts.count == 2 && parts[0].length) {
            self.deliverFrom = strtoull(parts[0].UTF8String, NULL, 10);
            if (parts[1].length) self.deliverTo = strtoull(parts[1].UTF8String, NULL, 10) + 1;
            self.clientRanged = YES;
        }
    }

    NSURLSessionTask *clientTask = nil;
    @try { clientTask = self.task; } @catch (NSException *e) { clientTask = nil; }
    self.clientTask = clientTask;
    UYTRDTrackLoader(self, YES);
    UYTRDActivityChanged(YES);
    self.activityCounted = YES;
    UYTDebugInfo(@"[UYTResumable] start key=%@ range=%@ connections=%u", self.key, range ?: @"(none)",
                 self.preferredConnections);
    NSString *staged = UYTRDStagedPath(self.request.URL);
    dispatch_async(self.work, ^{
        if (staged) [self serveStagedFile:staged];
        else [self acquireAttempt:0];
    });
}

- (void)stopLoading {
    self.stopped = YES;
    for (NSURLSessionTask *t in self.taskSnapshot) [t cancel];
    dispatch_queue_t work = self.work;
    if (work) dispatch_async(work, ^{ [self cleanup]; });
}

- (void)acquireAttempt:(NSUInteger)attempt {
    if (self.stopped) { [self cleanup]; return; }
    if (!self.key.length) { [self failWith:UYTRDError(UYTRDErrorSourceChanged, @"stream has no stable identity")]; return; }
    if (UYTRDTryAcquire(self.key)) {
        self.acquired = YES;
        [self begin];
        return;
    }
    // An earlier attempt for the same stream is still shutting down.
    if (attempt >= 120) {
        [self failWith:UYTRDError(UYTRDErrorTransient, @"previous transfer of this stream is still closing")];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), self.work, ^{
        [self acquireAttempt:attempt + 1];
    });
}

- (void)begin {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *part = UYTRDPartPath(self.key);
    self.readPath = part;
    if ([NSURLProtocol propertyForKey:kUYTRDCleanRequest inRequest:self.request]) {
        // Holding the key lock, discard prior resume data before accepting
        // bytes for this request. A concurrent loader cannot see both versions.
        UYTRDRemoveEntry(self.key);
        self.deliverFrom = self.deliverTo = 0;
        self.clientRanged = NO;
    }
    NSMutableDictionary *j = UYTRDReadJournal(self.key) ?: [NSMutableDictionary dictionary];

    unsigned long long urlClen = UYTRDClenOfURL(self.currentURL);
    unsigned long long jClen = [j[@"clen"] unsignedLongLongValue];
    if (urlClen && jClen && urlClen != jClen) {
        UYTDebugWarn(@"[UYTResumable] %@: length changed %llu -> %llu, starting over", self.key, jClen, urlClen);
        [fm removeItemAtPath:part error:nil];
        j = [NSMutableDictionary dictionary];
    }
    if (![fm fileExistsAtPath:part] && ![fm createFileAtPath:part contents:nil attributes:nil]) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"cannot create download cache file")];
        return;
    }
    self.handle = [NSFileHandle fileHandleForUpdatingAtPath:part];
    if (!self.handle) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"cannot open download cache file")];
        return;
    }

    // Only trust what the journal confirmed AND the file still holds: the
    // contiguous prefix plus any out-of-order pieces that were fsync'ed.
    unsigned long long fileSize = 0;
    NSError *err = nil;
    if (![self.handle seekToEndReturningOffset:&fileSize error:&err]) fileSize = 0;
    unsigned long long total = urlClen ? urlClen : jClen;
    unsigned long long confirmed = j[@"bytes"] ? [j[@"bytes"] unsignedLongLongValue] : 0;
    unsigned long long keep = MIN(confirmed, fileSize);
    if (keep > total) keep = 0;
    unsigned long long prefix = keep;
    unsigned long long keepEnd = keep;
    uytrd_set_clear(&_doneSpans);
    id pieces = j[@"pieces"];
    if (j[@"bytes"] && [pieces isKindOfClass:[NSArray class]]) {
        for (id r in (NSArray *)pieces) {
            if (![r isKindOfClass:[NSArray class]] || [(NSArray *)r count] != 2) continue;
            id s0 = ((NSArray *)r)[0], e0 = ((NSArray *)r)[1];
            if (![s0 isKindOfClass:[NSNumber class]] || ![e0 isKindOfClass:[NSNumber class]]) continue;
            unsigned long long s = [s0 unsignedLongLongValue];
            unsigned long long e = [e0 unsignedLongLongValue];
            if (s < e && s >= keep && e <= total && e <= fileSize) {
                uytrd_set_add(&_doneSpans, s, e);
                keepEnd = MAX(keepEnd, e);
            }
        }
    }
    uytrd_set_absorb(&_doneSpans, &prefix);
    self.persisted = prefix;
    self.total = total;
    if (keepEnd != fileSize && ![self.handle truncateAtOffset:keepEnd error:&err]) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"cannot trim download cache file")];
        return;
    }
    BOOL hadCachedData = (keepEnd != fileSize || self.persisted > 0 || _doneSpans.n > 0);

    NSDictionary<NSString *, NSString *> *q = UYTRDQuery(self.currentURL);
    j[@"key"] = self.key;
    j[@"url"] = self.currentURL.absoluteString ?: @"";
    j[@"itag"] = q[@"itag"] ?: @"";
    if (q[@"lmt"].length) j[@"lmt"] = q[@"lmt"];
    if (q[@"mime"].length) j[@"mime"] = q[@"mime"];
    NSString *vid = UYTRDVideoIDForKey(self.key);
    if (vid.length) j[@"videoID"] = vid;
    if (!j[@"created"]) j[@"created"] = @(UYTRDNow());
    j[@"clen"] = @(total);
    [j removeObjectForKey:@"complete"];
    self.journal = j;
    if (hadCachedData) [self checkpoint];

    if (!self.total) {
        [self failWith:UYTRDError(UYTRDErrorSourceChanged, @"stream length unknown")];
        return;
    }
    [self respondWithMIMEType:self.journal[@"mime"]];
    if (!uytrd_work_from_gaps(&_missing, &_doneSpans, self.persisted, self.deliverTo)) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"out of memory")];
        return;
    }
    self.resumedBytes = self.persisted + uytrd_set_bytes(&_doneSpans);
    NSURLSessionTask *clientTask = self.clientTask;
    UYTRDTaskProgress *tp = UYTRDProgressForTask(clientTask, YES);
    if (tp) {
        tp.managed = YES;
        tp.validated = NO;
        tp.total = self.total;
        tp.have = MIN(self.resumedBytes, self.total);
        self.taskProgress = tp;
    }
    UYTRDRegisterTaskLoader(clientTask, self);
    [self publishStats];
    if (clientTask && self.resumedBytes > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ UYTRDRefreshItemProgress(clientTask); });
    }
    UYTDebugInfo(@"[UYTResumable] %@: %llu/%llu bytes on disk (%llu contiguous, %lu saved spans), %llu to fetch (vid=%@)",
                 self.key, self.resumedBytes, self.total, self.persisted, (unsigned long)_doneSpans.n,
                 uytrd_work_bytes(&_missing), vid ?: @"?");
    self.joinedBudget = YES;
    UYTRDBudgetJoin(self, YES);
    [self fillWorkers];
    [self pumpClient];
}

#pragma mark Response + disk replay

- (NSString *)lastModifiedHeader {
    // Stable across attempts so NSURLSession resume data stays valid.
    NSString *lmt = self.journal[@"lmt"];
    NSTimeInterval t = lmt.length ? (double)strtoull(lmt.UTF8String, NULL, 10) / 1000000.0
                                  : [self.journal[@"created"] doubleValue];
    if (t <= 0) t = 1577836800; // 2020-01-01
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    f.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
}

- (void)serveStagedFile:(NSString *)path {
    if (self.stopped) return;
    self.total = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileSize];
    if (!self.total) {
        [self failWith:UYTRDError(UYTRDErrorSourceChanged, @"staged media file is missing or empty")];
        return;
    }
    self.persisted = self.total;
    self.readPath = path;
    [self respondWithMIMEType:[path.pathExtension isEqualToString:@"m4a"] ? @"audio/mp4" : @"video/mp4"];
    [self pumpClient];
}

- (void)respondWithMIMEType:(NSString *)mime {
    if (self.deliverFrom >= self.total) { self.deliverFrom = 0; self.clientRanged = NO; }
    if (!self.deliverTo || self.deliverTo > self.total || self.deliverTo <= self.deliverFrom) self.deliverTo = self.total;
    self.sentUpTo = self.deliverFrom;

    NSMutableDictionary<NSString *, NSString *> *h = [NSMutableDictionary dictionary];
    h[@"Content-Type"] = mime.length ? mime : @"application/octet-stream";
    h[@"Accept-Ranges"] = @"bytes";
    if (self.key.length) {
        h[@"ETag"] = [NSString stringWithFormat:@"\"%@\"", self.key];
        h[@"Last-Modified"] = [self lastModifiedHeader];
    }
    h[@"Content-Length"] = [NSString stringWithFormat:@"%llu", self.deliverTo - self.deliverFrom];
    NSInteger status = 200;
    if (self.clientRanged) {
        status = 206;
        h[@"Content-Range"] = [NSString stringWithFormat:@"bytes %llu-%llu/%llu",
                               self.deliverFrom, self.deliverTo - 1, self.total];
    }
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:status
                                                         HTTPVersion:@"HTTP/1.1" headerFields:h];
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocol:self didReceiveResponse:resp
                                 cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    }];
}

#pragma mark Bookkeeping

- (UYTRDPiece *)pieceForTask:(NSURLSessionTask *)task {
    for (UYTRDPiece *p in self.pieces) if (p.task == task) return p;
    return nil;
}

- (void)refreshTaskSnapshot {
    NSMutableArray<NSURLSessionTask *> *tasks = [NSMutableArray arrayWithCapacity:self.pieces.count];
    for (UYTRDPiece *p in self.pieces) if (p.task) [tasks addObject:p.task];
    self.taskSnapshot = tasks;
}

// Put the unfinished part of a request back on the work list.
- (void)requeueRemainderOf:(UYTRDPiece *)p work:(UYTRDWork)w {
    unsigned long long from = MAX([p cursor], self.persisted);
    if (from >= p.limit) return;
    w.start = from;
    w.end = p.limit;
    uytrd_work_add(&_missing, w);
}

// Stop a request we no longer want; any later callback from it is ignored.
- (void)retirePiece:(UYTRDPiece *)p requeue:(BOOL)requeue {
    if (p.retired) return;
    p.retired = YES;
    if (requeue) {
        UYTRDWork w = p.work;
        w.notBefore = 0;
        [self requeueRemainderOf:p work:w];
    }
    [p.task cancel];
}

- (void)retireAllRequeue:(BOOL)requeue {
    for (UYTRDPiece *p in [self.pieces copy]) [self retirePiece:p requeue:requeue];
}

- (unsigned long long)remainingBytes {
    unsigned long long left = uytrd_work_bytes(&_missing);
    for (UYTRDPiece *p in self.pieces) if (!p.retired && p.limit > [p cursor]) left += p.limit - [p cursor];
    return left;
}

- (void)publishStats {
    unsigned long long have = self.persisted + uytrd_set_bytes(&_doneSpans);
    self.statHave = have;
    UYTRDTaskProgress *tp = self.taskProgress;
    if (tp) {
        tp.total = self.total;
        tp.have = MIN(have, self.total);
        tp.rate = self.statRate;
    }
}

#pragma mark Scheduling

- (void)uyt_refill {
    if (self.refillQueued) return;
    self.refillQueued = YES;
    dispatch_queue_t work = self.work;
    if (!work) { self.refillQueued = NO; return; }
    dispatch_async(work, ^{
        self.refillQueued = NO;
        if (!self.cleanedUp) [self fillWorkers];
    });
}

- (void)wakeAt:(double)deadline {
    if (self.wakeDeadline > 0 && self.wakeDeadline <= deadline) return;
    self.wakeDeadline = deadline;
    NSUInteger generation = ++self.wakeGeneration;
    double delay = MAX(0.05, deadline - UYTRDNow());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.work, ^{
        if (generation != self.wakeGeneration) return;
        self.wakeDeadline = 0;
        if (self.stopped) { [self cleanup]; return; }
        [self fillWorkers];
    });
}

// Keep every connection this stream may use busy: take the earliest ready
// range within the lookahead window, or split the request with the most
// bytes left. A range waiting out its backoff never blocks the others.
- (void)fillWorkers {
    if (self.stopped) { [self cleanup]; return; }
    if (self.done || self.cleanedUp || !self.handle) return;
    if (self.refreshing) { [self pumpClient]; return; }
    double now = UYTRDNow();
    if (self.throttleUntil > now) {
        [self wakeAt:self.throttleUntil];
        [self pumpClient];
        return;
    }
    unsigned preferred = self.preferredConnections;
    unsigned share = UYTRDBudgetShare(preferred);
    unsigned long long chunk = uytrd_chunk_size([self remainingBytes], share);
    unsigned long long lookahead = uytrd_lookahead_end(self.persisted, chunk, share, self.deliverTo);
    while (UYTRDBudgetAcquire((unsigned)self.pieces.count, preferred)) {
        UYTRDWork w;
        if (uytrd_work_take(&_missing, now, lookahead, chunk, &w)) {
            [self startPiece:w];
            continue;
        }
        if ([self stealInto:lookahead]) continue;
        UYTRDBudgetRelease(NO);
        break;
    }
    double deadline = uytrd_work_next_deadline(&_missing, now, lookahead);
    if (deadline > now) [self wakeAt:deadline];
    [self pumpClient];
}

- (BOOL)stealInto:(unsigned long long)lookahead {
    NSMutableArray<UYTRDPiece *> *live = [NSMutableArray array];
    for (UYTRDPiece *p in self.pieces) if (!p.retired && [p cursor] < lookahead) [live addObject:p];
    if (!live.count) return NO;
    size_t n = live.count;
    uint64_t *cursor = (uint64_t *)calloc(n, sizeof(uint64_t));
    uint64_t *limit = (uint64_t *)calloc(n, sizeof(uint64_t));
    if (!cursor || !limit) { free(cursor); free(limit); return NO; }
    for (size_t i = 0; i < n; i++) {
        cursor[i] = [live[i] cursor];
        limit[i] = MIN(live[i].limit, live[i].responded ? live[i].acceptEnd : live[i].limit);
    }
    size_t index = 0;
    uint64_t mid = 0;
    int ok = uytrd_pick_steal(cursor, limit, n, &index, &mid);
    free(cursor);
    free(limit);
    if (!ok) return NO;
    UYTRDPiece *victim = live[index];
    unsigned long long oldLimit = victim.limit;
    victim.limit = mid;
    self.steals++;
    [self startPiece:uytrd_work_make(mid, oldLimit)];
    return YES;
}

- (void)startPiece:(UYTRDWork)w {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:self.currentURL
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:20];
    [self.request.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        NSString *lk = k.lowercaseString;
        if ([lk isEqualToString:@"range"] || [lk hasPrefix:@"if-"] || [lk isEqualToString:@"accept-encoding"]) return;
        [r setValue:v forHTTPHeaderField:k];
    }];
    // Send the User-Agent of the client that issued this link, as that app
    // itself would; links are tied to their client.
    NSString *clientUA = UYTPipelineUserAgentForMediaURL(self.currentURL);
    if (clientUA.length) [r setValue:clientUA forHTTPHeaderField:@"User-Agent"];
    [r setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", w.start, w.end - 1] forHTTPHeaderField:@"Range"];
    [r setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];

    UYTRDPiece *p = [UYTRDPiece new];
    p.start = w.start;
    p.requestEnd = w.end;
    p.limit = w.end;
    p.acceptEnd = w.end;
    p.serverEnd = w.end;
    p.generation = self.urlGeneration;
    p.startedAt = UYTRDNow();
    w.notBefore = 0;
    p.work = w;
    NSURLSessionDataTask *t = [[UYTRDRouter shared] taskWithRequest:r owner:self];
    if (!t) {
        UYTRDBudgetRelease(NO);
        return;
    }
    p.task = t;
    @synchronized (self.taskRanges) { self.taskRanges[@(t.taskIdentifier)] = @[@(w.start), @(w.end)]; }
    [self.pieces addObject:p];
    [self refreshTaskSnapshot];
    [t resume];
}

#pragma mark Network callbacks

// Runs on the router queue: decide synchronously whether to accept the body.
- (NSURLSessionResponseDisposition)uyt_chunkTask:(NSURLSessionTask *)task didReceiveResponse:(NSURLResponse *)response {
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    NSInteger st = http.statusCode;
    NSArray<NSNumber *> *range = nil;
    @synchronized (self.taskRanges) { range = self.taskRanges[@(task.taskIdentifier)]; }
    if (range.count != 2) return NSURLSessionResponseCancel;
    unsigned long long start = range[0].unsignedLongLongValue, end = range[1].unsignedLongLongValue;
    NSString *contentRange = st == 206 ? [http valueForHTTPHeaderField:@"Content-Range"] : nil;
    uint64_t acceptEnd = end;
    UYTRDResponseVerdict verdict = uytrd_classify_response((long)st, contentRange.UTF8String,
                                                           response.expectedContentLength,
                                                           response.MIMEType.UTF8String, start, end,
                                                           self.total, &acceptEnd);
    unsigned long long serverEnd = st == 200 ? self.total : acceptEnd;
    if (st == 206 && verdict == UYTRDResponseAccept) {
        unsigned long long first = 0, last = 0, length = 0;
        if (sscanf(contentRange.UTF8String, "bytes %llu-%llu/%llu", &first, &last, &length) == 3) serverEnd = last + 1;
    }
    double retryAfter = [[http valueForHTTPHeaderField:@"Retry-After"] doubleValue];
    dispatch_async(self.work, ^{
        UYTRDPiece *p = [self pieceForTask:task];
        if (!p || p.retired) return;
        p.responded = YES;
        p.status = st;
        p.verdict = verdict;
        p.acceptEnd = acceptEnd;
        p.serverEnd = serverEnd;
        p.retryAfter = retryAfter;
        if (verdict == UYTRDResponseAccept && acceptEnd < p.limit) {
            // Short answer: hand the rest to another request now.
            UYTRDWork rest = uytrd_work_make(acceptEnd, p.limit);
            p.limit = acceptEnd;
            uytrd_work_add(&_missing, rest);
            [self fillWorkers];
        }
    });
    return verdict == UYTRDResponseAccept ? NSURLSessionResponseAllow : NSURLSessionResponseCancel;
}

- (void)uyt_chunkTask:(NSURLSessionTask *)task didReceiveData:(NSData *)data {
    dispatch_async(self.work, ^{
        if (self.stopped || self.cleanedUp || self.done) return;
        UYTRDPiece *p = [self pieceForTask:task];
        if (!p || p.retired || !p.responded || p.verdict != UYTRDResponseAccept) return;
        unsigned long long offset = [p cursor];
        unsigned long long end = MIN(p.acceptEnd, p.limit);
        if (offset >= end) {
            p.reachedLimit = YES;
            [task cancel];
            return;
        }
        unsigned long long room = end - offset;
        NSData *d = (unsigned long long)data.length > room
            ? [data subdataWithRange:NSMakeRange(0, (NSUInteger)room)] : data;
        NSError *err = nil;
        if (![self.handle seekToOffset:offset error:&err] || ![self.handle writeData:d error:&err]) {
            UYTDebugErr(@"[UYTResumable] %@: disk write failed: %@ (kept %llu bytes)",
                        self.key, err.localizedDescription ?: @"?", self.persisted);
            [self failWith:UYTRDError(UYTRDErrorDisk, @"not enough storage to continue the download")];
            return;
        }
        if (p.received == 0 && ![self.reportedWorkingURL isEqual:self.currentURL]) {
            self.reportedWorkingURL = self.currentURL;
            UYTPipelineReportMediaStatus(self.currentURL, 206);
        }
        if (p.generation == self.urlGeneration) self.refreshesWithoutBytes = 0;
        p.received += d.length;
        self.fetchedBytes += d.length;
        unsigned long long before = self.persisted;
        unsigned long long prefix = before;
        uytrd_set_add(&_doneSpans, offset, offset + d.length);
        uytrd_set_absorb(&_doneSpans, &prefix);
        self.persisted = prefix;
        [self noteDirty:d.length];
        [self noteRate:d.length];
        if (prefix > before) [self pumpClient];
        if (offset + d.length >= end && end < p.serverEnd) {
            // Our share of this response is complete but the server would
            // keep sending (stolen tail, or a whole-file 200).
            p.reachedLimit = YES;
            [task cancel];
        }
    });
}

- (void)uyt_chunkTask:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    dispatch_async(self.work, ^{
        @synchronized (self.taskRanges) { [self.taskRanges removeObjectForKey:@(task.taskIdentifier)]; }
        UYTRDPiece *p = [self pieceForTask:task];
        if (!p) return;
        [self.pieces removeObject:p];
        [self refreshTaskSnapshot];
        if (self.stopped) { [self cleanup]; return; }
        if (self.done || self.cleanedUp) return;
        if (p.retired) { [self fillWorkers]; return; }

        unsigned long long end = MIN(p.acceptEnd, p.limit);
        if (p.verdict == UYTRDResponseAccept && p.responded && [p cursor] >= end) {
            // Everything this request still owned is on disk.
            if (end < p.limit) {
                UYTRDWork rest = uytrd_work_make(end, p.limit);
                uytrd_work_add(&_missing, rest);
            }
            [self fillWorkers];
            return;
        }
        [self handleFailureOf:p error:error];
    });
}

#pragma mark Failure policy

- (void)handleFailureOf:(UYTRDPiece *)p error:(NSError *)error {
    if (p.responded && p.verdict == UYTRDResponseTotalMismatch) {
        [self sourceChanged:@"server reports a different stream length"];
        return;
    }
    if (p.responded && p.verdict == UYTRDResponseRangeRejected) {
        NSDictionary *context = @{NSLocalizedDescriptionKey: @"server rejected the requested byte range",
                                  @"sourceURL": self.currentURL};
        [self failWith:[NSError errorWithDomain:kUYTRDErrorDomain code:UYTRDErrorRangeRejected userInfo:context]];
        return;
    }
    UYTRDFailure f;
    memset(&f, 0, sizeof f);
    f.status = p.responded ? (long)p.status : 0;
    f.transientError = UYTRDIsTransient(error) ? 1 : 0;
    f.timeoutLike = ([error.domain isEqualToString:NSURLErrorDomain] &&
                     (error.code == NSURLErrorTimedOut || error.code == NSURLErrorCannotConnectToHost ||
                      error.code == NSURLErrorCannotFindHost)) ? 1 : 0;
    f.received = p.received;
    f.linkCurrent = p.generation == self.urlGeneration ? 1 : 0;
    UYTRDWork w = p.work;
    UYTRDAction action = uytrd_failure_action(&w, f);
    p.work = w;
    self.failures++;
    double now = UYTRDNow();
    NSString *client = UYTPipelineClientNameForMediaURL(self.currentURL) ?: @"?";

    switch (action) {
        case UYTRDActionRequeue:
            w.notBefore = 0;
            break;
        case UYTRDActionBackoff: {
            double delay = uytrd_backoff_delay(w.attempts);
            delay *= 0.8 + 0.4 * ((double)arc4random_uniform(1000) / 1000.0);   // spread retries
            w.notBefore = now + delay;
            break;
        }
        case UYTRDActionThrottle: {
            double wait = MIN(MAX(p.retryAfter, 15.0), 300.0);
            self.throttleUntil = MAX(self.throttleUntil, now + wait);
            w.notBefore = self.throttleUntil;
            UYTDebugWarn(@"[UYTResumable] %@: HTTP 429 - pausing this stream for %.0fs", self.key, wait);
            break;
        }
        case UYTRDActionRefresh:
            UYTDebugWarn(@"[UYTResumable] %@: HTTP %ld from %@ link at %llu - refreshing the link",
                         self.key, (long)f.status, client, [p cursor]);
            if (f.status) UYTPipelineReportMediaStatus(self.currentURL, f.status);
            [self requeueRemainderOf:p work:w];
            [self reresolve];
            return;
        case UYTRDActionFailUnresolvable: {
            if (f.status) UYTPipelineReportMediaStatus(self.currentURL, f.status);
            NSString *reason = [NSString stringWithFormat:@"HTTP %ld after refreshing the range at byte %llu",
                                (long)f.status, [p cursor]];
            [self failWith:[NSError errorWithDomain:kUYTRDErrorDomain code:UYTRDErrorUnresolvable
                                          userInfo:@{NSLocalizedDescriptionKey: reason, @"sourceURL": self.currentURL}]];
            return;
        }
        case UYTRDActionFailHard:
            [self failWith:[NSError errorWithDomain:kUYTRDErrorDomain code:UYTRDErrorUnresolvable
                                          userInfo:@{NSLocalizedDescriptionKey:
                                                         [NSString stringWithFormat:@"server keeps refusing the download (HTTP %ld)", (long)f.status],
                                                     @"sourceURL": self.currentURL}]];
            return;
    }
    if (action != UYTRDActionRequeue || !p.received) {
        UYTDebugWarn(@"[UYTResumable] %@: range %llu-%llu failed (HTTP %ld, %@, attempt %u) - retrying in %.1fs",
                     self.key, [p cursor], p.limit, (long)f.status, error.localizedDescription ?: @"short read",
                     w.attempts, MAX(0.0, w.notBefore - now));
    }
    [self requeueRemainderOf:p work:w];
    [self fillWorkers];
}

#pragma mark Wake-up, link refresh

// App became active: retry everything that waits on a backoff right away.
- (void)uyt_wake {
    dispatch_queue_t work = self.work;
    if (!work) return;
    dispatch_async(work, ^{
        if (self.stopped || self.done || self.cleanedUp) return;
        uytrd_work_wake(&_missing);
        self.refreshBackoff = 0;
        if (self.refreshWaiting) {
            self.refreshWaiting = NO;
            self.refreshGeneration++;
            [self refreshLink];
            return;
        }
        [self fillWorkers];
    });
}

// Every request uses the same dead link: retire them all (their unfinished
// parts go back on the work list) and look the stream up again.
- (void)reresolve {
    if (self.refreshing) return;
    NSUInteger maxRefreshes = (self.fetchedBytes == 0 && self.resumedBytes == 0) ? 1 : 4;
    if (++self.refreshesWithoutBytes > maxRefreshes) {
        [self failWith:[NSError errorWithDomain:kUYTRDErrorDomain code:UYTRDErrorUnresolvable
                                      userInfo:@{NSLocalizedDescriptionKey: @"download link keeps expiring without delivering data",
                                                 @"sourceURL": self.currentURL}]];
        return;
    }
    self.refreshing = YES;
    self.refreshWaiting = NO;
    self.refreshGeneration++;
    self.refreshMisses = 0;
    [self retireAllRequeue:YES];
    if (self.dirtyBytes) [self checkpoint];
    [self refreshLink];
}

- (void)retryRefreshLater {
    static const double delays[] = {1, 2, 4, 8, 15, 30};
    double delay = delays[MIN(self.refreshBackoff, (NSUInteger)5)];
    self.refreshBackoff++;
    self.refreshWaiting = YES;
    NSUInteger gen = ++self.refreshGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.work, ^{
        if (gen != self.refreshGeneration || !self.refreshWaiting) return;
        self.refreshWaiting = NO;
        [self refreshLink];
    });
}

- (void)refreshLink {
    if (self.stopped) { [self cleanup]; return; }
    if (self.done) return;
    NSString *vid = self.journal[@"videoID"];
    if (!vid.length) vid = UYTRDVideoIDForKey(self.key);
    if (!vid.length) {
        [self failWith:UYTRDError(UYTRDErrorUnresolvable, @"download link expired (video unknown)")];
        return;
    }
    [UYTDownloadPipeline fetchFormatsForVideoID:vid completion:^(NSArray<UYTStreamFormat *> *formats, NSError *ferr) {
        dispatch_async(self.work, ^{
            if (self.stopped) { [self cleanup]; return; }
            if (self.done) return;
            if (!formats.count) {
                if (UYTRDIsTransient(ferr)) {
                    UYTDebugWarn(@"[UYTResumable] %@: network unavailable during refresh (%@)", self.key,
                                 ferr.localizedDescription);
                    [self retryRefreshLater];
                } else {
                    [self failWith:UYTRDError(UYTRDErrorUnresolvable,
                        ferr.localizedDescription ?: @"no fresh links for this stream")];
                }
                return;
            }
            NSURL *match = nil;
            BOOL sameItagOtherFile = NO;
            NSString *itag = self.journal[@"itag"];
            for (UYTStreamFormat *f in formats) {
                NSURL *u = f.url.length ? [NSURL URLWithString:f.url] : nil;
                if (!u) continue;
                if ([UYTRDKeyForURL(u) isEqualToString:self.key]) { match = u; break; }
                if (itag.length && [[NSString stringWithFormat:@"%ld", (long)f.itag] isEqualToString:itag]) sameItagOtherFile = YES;
            }
            if (!match) {
                // The client that answered may simply not offer this stream
                // (or offers a different encode of it). Cool it down and ask
                // the next client; only give up after a few of them.
                NSURL *anyURL = nil;
                for (UYTStreamFormat *f in formats) { if (f.url.length) { anyURL = [NSURL URLWithString:f.url]; break; } }
                NSString *answered = UYTPipelineClientNameForMediaURL(anyURL);
                if (anyURL) UYTPipelineReportMediaStatus(anyURL, 410);
                if (++self.refreshMisses < kUYTRDMaxRefreshMisses) {
                    UYTDebugWarn(@"[UYTResumable] %@: %@ has no matching stream (%@) - trying another client",
                                 self.key, answered ?: @"client", sameItagOtherFile ? @"different encode" : @"quality missing");
                    [self refreshLink];
                    return;
                }
                [self failWith:UYTRDError(UYTRDErrorUnresolvable,
                    sameItagOtherFile ? @"YouTube no longer serves this exact stream - start the download again"
                                      : @"no YouTube client offers this quality any more - pick another quality")];
                return;
            }
            self.currentURL = match;
            self.urlGeneration++;
            self.journal[@"url"] = match.absoluteString ?: @"";
            UYTResumableRegisterDownloadURL(vid, match);
            [self checkpoint];
            self.refreshing = NO;
            self.refreshBackoff = 0;
            uytrd_work_wake(&_missing);
            UYTDebugInfo(@"[UYTResumable] %@: link refreshed (generation %lu), %llu bytes still to fetch",
                         self.key, (unsigned long)self.urlGeneration, [self remainingBytes]);
            [self fillWorkers];
        });
    }];
}

- (void)sourceChanged:(NSString *)why {
    UYTDebugErr(@"[UYTResumable] %@: cannot continue - %@; discarding partial data", self.key, why);
    // Invalidate the cache while its key is still held. A new transfer may
    // acquire the key as soon as failWith: releases it.
    [self retireAllRequeue:NO];
    self.journal = nil;
    [self.reader closeAndReturnError:nil];
    self.reader = nil;
    [self.handle closeAndReturnError:nil];
    self.handle = nil;
    UYTRDRemoveEntry(self.key);
    [self failWith:UYTRDError(UYTRDErrorSourceChanged, why)];
}

#pragma mark Durability, rate, progress

// Data first, then the claim: the journal never describes bytes that a crash
// or power loss could still drop. Batched by bytes and time.
- (void)checkpoint {
    if (!self.journal) return;
    if (self.handle && ![self.handle synchronizeAndReturnError:nil]) return;
    NSMutableArray<NSArray<NSNumber *> *> *spans = [NSMutableArray arrayWithCapacity:_doneSpans.n];
    for (size_t i = 0; i < _doneSpans.n; i++) [spans addObject:@[@(_doneSpans.v[i].start), @(_doneSpans.v[i].end)]];
    self.journal[@"bytes"] = @(self.persisted);
    self.journal[@"pieces"] = spans;
    self.journal[@"updated"] = @(UYTRDNow());
    if (UYTRDWriteJournal(self.key, self.journal)) {
        self.dirtyBytes = 0;
        self.lastCheckpoint = UYTRDNow();
    }
}

- (void)noteDirty:(unsigned long long)bytes {
    self.dirtyBytes += bytes;
    double now = UYTRDNow();
    if (uytrd_checkpoint_now(self.dirtyBytes, now - self.lastCheckpoint)) {
        [self checkpoint];
        return;
    }
    if (self.checkpointScheduled) return;
    self.checkpointScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kUYTRDCheckpointInterval * NSEC_PER_SEC)), self.work, ^{
        self.checkpointScheduled = NO;
        if (!self.cleanedUp && self.dirtyBytes) [self checkpoint];
    });
}

- (void)noteRate:(unsigned long long)bytes {
    double now = UYTRDNow();
    if (self.sampleStart <= 0) self.sampleStart = now;
    self.sampleBytes += bytes;
    double dt = now - self.sampleStart;
    if (dt >= 1.0) {
        double inst = (double)self.sampleBytes / dt;
        self.statRate = self.statRate > 0 ? self.statRate * 0.6 + inst * 0.4 : inst;
        self.sampleBytes = 0;
        self.sampleStart = now;
    }
    [self publishStats];
    if (now - self.lastPublish >= 0.25) {
        self.lastPublish = now;
        NSURLSessionTask *task = self.clientTask;
        if (task) dispatch_async(dispatch_get_main_queue(), ^{ UYTRDRefreshItemProgress(task); });
    }
}

#pragma mark Finish / fail / cleanup

- (void)logSummary:(NSString *)outcome {
    double elapsed = MAX(0.001, UYTRDNow() - self.startedAt);
    UYTDebugInfo(@"[UYTResumable] %@: %@ - %llu/%llu bytes on disk, %llu fetched in %.1fs (%.0f KiB/s), "
                 @"%llu resumed, %u connections, %lu splits, %lu failed requests, link generation %lu",
                 self.key, outcome, self.persisted + uytrd_set_bytes(&_doneSpans), self.total, self.fetchedBytes, elapsed,
                 (double)self.fetchedBytes / elapsed / 1024.0, self.resumedBytes, UYTRDBudgetShare(self.preferredConnections),
                 (unsigned long)self.steals, (unsigned long)self.failures, (unsigned long)self.urlGeneration);
}

- (void)complete {
    if (self.done) return;
    // Validate before handing the bytes over: everything requested must be
    // delivered and on disk, and a full stream must have its exact length.
    if (self.sentUpTo != self.deliverTo) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"download ended before all bytes were delivered")];
        return;
    }
    if (self.key.length && self.handle) {
        unsigned long long fileSize = 0;
        BOOL sizeOK = [self.handle seekToEndReturningOffset:&fileSize error:nil];
        BOOL fullStream = (self.deliverTo == self.total);
        BOOL valid = sizeOK && (fullStream
            ? (fileSize == self.total && self.persisted == self.total && _doneSpans.n == 0)
            : (fileSize >= self.deliverTo && self.persisted >= self.deliverTo));
        if (!valid) {
            [self failWith:UYTRDError(UYTRDErrorDisk, @"download cache length does not match the stream")];
            return;
        }
    }
    self.done = YES;
    [self retireAllRequeue:NO];
    if (self.persisted >= self.total) self.journal[@"complete"] = @YES;
    [self checkpoint];
    [self publishStats];
    [self logSummary:@"complete"];
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocolDidFinishLoading:self];
    }];
    [self cleanup];
}

- (void)failWith:(NSError *)error {
    if (self.done) return;
    self.done = YES;
    [self retireAllRequeue:NO];
    [self checkpoint];
    [self logSummary:[NSString stringWithFormat:@"failing client (%@)", error.localizedDescription]];
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocol:self didFailWithError:error];
    }];
    [self cleanup];
}

- (void)cleanup {
    if (self.cleanedUp) return;
    self.cleanedUp = YES;
    self.wakeGeneration++;
    self.refreshGeneration++;
    self.refreshWaiting = NO;
    for (UYTRDPiece *p in self.pieces) { p.retired = YES; [p.task cancel]; }
    [self.reader closeAndReturnError:nil];
    self.reader = nil;
    if (self.handle) {
        [self checkpoint];
        [self.handle closeAndReturnError:nil];
        self.handle = nil;
    }
    if (self.acquired) { UYTRDRelease(self.key); self.acquired = NO; }
    if (self.activityCounted) { UYTRDActivityChanged(NO); self.activityCounted = NO; }
    if (self.joinedBudget) { self.joinedBudget = NO; UYTRDBudgetJoin(self, NO); }
    UYTRDRegisterTaskLoader(self.clientTask, nil);
    UYTRDTrackLoader(self, NO);
}

@end

#pragma mark - Progress shown by uYou

BOOL UYTResumableProgressForTask(NSURLSessionTask *task, unsigned long long *have, unsigned long long *total, double *rate) {
    UYTRDTaskProgress *tp = UYTRDProgressForTask(task, NO);
    if (tp && tp.managed && tp.total) {
        if (have) *have = MIN(tp.have, tp.total);
        if (total) *total = tp.total;
        if (rate) *rate = tp.rate;
        return YES;
    }
    UYTResumableURLProtocol *p = UYTRDLoaderForTask(task);
    if (!p || p.cleanedUp || !p.total) return NO;
    if (have) *have = MIN(p.statHave, p.total);
    if (total) *total = p.total;
    if (rate) *rate = p.statRate;
    return YES;
}

void UYTResumableMarkTaskValidated(NSURLSessionTask *task) {
    UYTRDTaskProgress *tp = UYTRDProgressForTask(task, NO);
    if (!tp || !tp.managed) return;
    tp.have = tp.total;
    tp.shownPct = 100.0f;
    tp.validated = YES;
}

// DownloadItem.progress is a float percentage, totalSize/downloadedSize/speed
// are NSByteCountFormatter strings and remainingTime an int (seconds), exactly
// as uYou's AF progress block fills them. Bytes on disk count, whatever their
// order, so the bar moves while out-of-order ranges arrive. Progress stays
// monotonic per attempt and below 100 until didFinishDownloadingToURL: validates
// and hands off the file.
BOOL UYTResumableApplyProgress(id item) {
    @try {
        NSURLSessionTask *task = [item valueForKey:@"downloadTask"];
        if (![task isKindOfClass:[NSURLSessionTask class]]) return YES;
        // While a repair downloads the SABR stream the failed task is still the
        // item's task: show the repair's progress instead (never backwards).
        NSDictionary *heal = objc_getAssociatedObject(item, kUYTRDHealProgressKey);
        if (heal && heal[@"task"] == task) {
            if (![NSThread isMainThread] || ![item respondsToSelector:@selector(setProgress:)]) return YES;
            float shown = 0.0f;
            @try { shown = [[item valueForKey:@"progress"] floatValue]; } @catch (NSException *e) {}
            float pct = [heal[@"pct"] floatValue];
            if (pct > shown) ((void (*)(id, SEL, float))objc_msgSend)(item, @selector(setProgress:), pct);
            return YES;
        }
        UYTRDTaskProgress *tp = UYTRDProgressForTask(task, NO);
        if (!tp || !tp.managed || !tp.total) return YES;
        if (![NSThread isMainThread]) {
            dispatch_async(dispatch_get_main_queue(), ^{ UYTRDRefreshItemProgress(task); });
            return NO;
        }
        NSUInteger status = [[item valueForKey:@"status"] unsignedIntegerValue];
        id err = [item valueForKey:@"error"];
        if (err || (status != 1 && !tp.validated)) return YES;
        if (![item respondsToSelector:@selector(setProgress:)]) return YES;

        unsigned long long total = tp.total;
        if (tp.validated) {
            ((void (*)(id, SEL, float))objc_msgSend)(item, @selector(setProgress:), 100.0f);
            NSString *full = [NSByteCountFormatter stringFromByteCount:(long long)total countStyle:NSByteCountFormatterCountStyleFile];
            if ([item respondsToSelector:@selector(setDownloadedSize:)])
                ((void (*)(id, SEL, id))objc_msgSend)(item, @selector(setDownloadedSize:), full);
            if ([item respondsToSelector:@selector(setTotalSize:)])
                ((void (*)(id, SEL, id))objc_msgSend)(item, @selector(setTotalSize:), full);
            if ([item respondsToSelector:@selector(setRemainingTime:)])
                ((void (*)(id, SEL, int))objc_msgSend)(item, @selector(setRemainingTime:), 0);
            return YES;
        }

        if (task.state != NSURLSessionTaskStateRunning && status != 1) return YES;
        unsigned long long have = MIN(tp.have, total);
        float pct = uytrd_progress_percent(have, total, tp.shownPct, 0);
        tp.shownPct = pct;
        ((void (*)(id, SEL, float))objc_msgSend)(item, @selector(setProgress:), pct);
        if ([item respondsToSelector:@selector(setDownloadedSize:)])
            ((void (*)(id, SEL, id))objc_msgSend)(item, @selector(setDownloadedSize:),
                [NSByteCountFormatter stringFromByteCount:(long long)have countStyle:NSByteCountFormatterCountStyleFile]);
        if ([item respondsToSelector:@selector(setTotalSize:)])
            ((void (*)(id, SEL, id))objc_msgSend)(item, @selector(setTotalSize:),
                [NSByteCountFormatter stringFromByteCount:(long long)total countStyle:NSByteCountFormatterCountStyleFile]);
        double rate = tp.rate;
        if (rate > 1) {
            if ([item respondsToSelector:@selector(setSpeed:)])
                ((void (*)(id, SEL, id))objc_msgSend)(item, @selector(setSpeed:),
                    [NSByteCountFormatter stringFromByteCount:(long long)rate countStyle:NSByteCountFormatterCountStyleFile]);
            if ([item respondsToSelector:@selector(setRemainingTime:)]) {
                double left = (double)(total - have) / rate;
                ((void (*)(id, SEL, int))objc_msgSend)(item, @selector(setRemainingTime:), (int)MIN(left, 359999.0));
            }
        }
        double now = UYTRDNow();
        if (tp.lastNotify > 0 && (now - tp.lastNotify) < 0.2 &&
            fabsf(pct - tp.lastNotifiedPct) < 2.0f && pct > 0.0f && pct < 99.9f) {
            return NO;
        }
        tp.lastNotify = now;
        tp.lastNotifiedPct = pct;
        return YES;
    } @catch (NSException *e) {
        return YES;
    }
}

// Main thread. Ask uYou to redraw an item whose bytes arrived out of order
// (its own progress block only fires when the contiguous prefix grows).
static void UYTRDRefreshItemProgress(NSURLSessionTask *task) {
    @try {
        id item = UYTResumableTrackedItem(task);
        if (!item || [item valueForKey:@"downloadTask"] != task || task.state != NSURLSessionTaskStateRunning) return;
        if ([item respondsToSelector:@selector(updateProgress)])
            ((void (*)(id, SEL))objc_msgSend)(item, @selector(updateProgress));
    } @catch (NSException *e) {}
}

#pragma mark - Coordinator: restart DownloadItems that died of a transient error

static NSMapTable *gUYTRDTaskItems;     // NSURLSessionTask (weak) -> DownloadItem (weak)
static NSHashTable *gUYTRDPendingItems; // items waiting for an automatic restart (main thread)
static void *kUYTRDUserStoppedKey = &kUYTRDUserStoppedKey;
static void *kUYTRDRetryCountKey = &kUYTRDRetryCountKey;
static void *kUYTRDHealingTaskKey = &kUYTRDHealingTaskKey;

static void UYTRDEnsureCoordinator(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gUYTRDTaskItems = [NSMapTable weakToWeakObjectsMapTable];
        gUYTRDPendingItems = [NSHashTable weakObjectsHashTable];
    });
}

static void UYTRDOnMain(dispatch_block_t b) {
    if ([NSThread isMainThread]) b();
    else dispatch_async(dispatch_get_main_queue(), b);
}

void UYTResumableCreateTaskForItem(id item, dispatch_block_t create) {
    NSMutableDictionary *context = NSThread.currentThread.threadDictionary;
    id previous = context[kUYTRDCreatingItem];
    context[kUYTRDCreatingItem] = item;
    @try { create(); }
    @finally {
        if (previous) context[kUYTRDCreatingItem] = previous;
        else [context removeObjectForKey:kUYTRDCreatingItem];
    }
}

void UYTResumableTrackTask(id item, NSURLSessionTask *task) {
    if (!item || !task) return;
    UYTRDEnsureCoordinator();
    if (!gUYTRDProtocolInstalled) {
        static dispatch_once_t warnOnce;
        dispatch_once(&warnOnce, ^{
            UYTDebugWarn(@"[UYTResumable] uYou's session was created before the resumable protocol could be "
                         @"installed: transient failures are still auto-restarted, but bytes are not cached");
        });
    }
    @synchronized (gUYTRDTaskItems) { [gUYTRDTaskItems setObject:item forKey:task]; }
    // A (re)start by uYou or by us clears an earlier user stop and stale heal state.
    objc_setAssociatedObject(item, kUYTRDUserStoppedKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (objc_getAssociatedObject(item, kUYTRDHealingTaskKey) != task) {
        objc_setAssociatedObject(item, kUYTRDHealingTaskKey, nil, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(item, kUYTRDHealProgressKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

id UYTResumableTrackedItem(NSURLSessionTask *task) {
    UYTRDEnsureCoordinator();
    @synchronized (gUYTRDTaskItems) { return [gUYTRDTaskItems objectForKey:task]; }
}

void UYTResumableNoteUserStopped(id item) {
    if (!item) return;
    UYTRDEnsureCoordinator();
    objc_setAssociatedObject(item, kUYTRDUserStoppedKey, @YES, OBJC_ASSOCIATION_RETAIN);
    UYTRDOnMain(^{ [gUYTRDPendingItems removeObject:item]; });
}

static BOOL UYTRDItemStopped(id item) {
    if ([objc_getAssociatedObject(item, kUYTRDUserStoppedKey) boolValue]) return YES;
    @try {
        // DownloadsManager sets status 3 before cancelling a paused task.
        if ([[item valueForKey:@"status"] unsignedIntegerValue] == 3) return YES;
    } @catch (NSException *e) {}
    return NO;
}

// Only restart items uYou still lists as downloading (a cancelled item is
// removed from that list), when the list can be found at all.
static BOOL UYTRDItemStillQueued(id item) {
    @try {
        Class mgrClass = NSClassFromString(@"DownloadsManager");
        id mgr = [mgrClass respondsToSelector:@selector(sharedInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(mgrClass, @selector(sharedInstance)) : nil;
        if (!mgr) return YES;
        for (NSString *k in @[@"downloadItemsArray", @"activeDownloadItems", @"downloadingItems"]) {
            id list = nil;
            @try { list = [mgr valueForKey:k]; } @catch (NSException *e) { list = nil; }
            if ([list isKindOfClass:[NSArray class]]) {
                if ([(NSArray *)list containsObject:item]) return YES;
                // Items may be listed via their uYouItem instead.
                id ui = nil;
                @try { ui = [item valueForKey:@"uYouItem"]; } @catch (NSException *e) { ui = nil; }
                return ui && [(NSArray *)list containsObject:ui];
            }
        }
    } @catch (NSException *e) {}
    return YES;
}

static void UYTRDScheduleItemRestart(id item, NSTimeInterval forcedDelay);

static void UYTRDRestartItem(id item) {
    if (![NSThread isMainThread]) {
        UYTRDOnMain(^{ UYTRDRestartItem(item); });
        return;
    }
    [gUYTRDPendingItems removeObject:item];
    if (UYTRDItemStopped(item)) {
        UYTDebugInfo(@"[UYTResumable] not restarting %@: paused/cancelled by user", item);
        return;
    }
    if (!UYTRDItemStillQueued(item)) {
        UYTDebugInfo(@"[UYTResumable] not restarting %@: no longer in uYou's queue", item);
        return;
    }
    NSURLSessionTask *cur = nil;
    @try { cur = [item valueForKey:@"downloadTask"]; } @catch (NSException *e) { cur = nil; }
    if ([cur isKindOfClass:[NSURLSessionTask class]] &&
        (cur.state == NSURLSessionTaskStateRunning || cur.state == NSURLSessionTaskStateCanceling)) {
        if (!objc_getAssociatedObject(item, kUYTRDNextRequestKey)) return;
        // Wait for the old native task to settle before starting the replacement once.
        if (cur.state == NSURLSessionTaskStateRunning &&
            objc_getAssociatedObject(item, kUYTRDHealingTaskKey) != cur) {
            [cur cancel];
        }
        if ([objc_getAssociatedObject(item, kUYTRDRetryCountKey) unsignedIntegerValue] < 8) {
            UYTRDScheduleItemRestart(item, 0.25);
            return;
        }
        [cur cancel];
    }
    @try {
        UYTDebugInfo(@"[UYTResumable] restarting download item %@", item);
        ((void (*)(id, SEL))objc_msgSend)(item, @selector(createDownloadTask));
        @try { cur = [item valueForKey:@"downloadTask"]; } @catch (NSException *e) { cur = nil; }
        if ([cur isKindOfClass:[NSURLSessionTask class]]) {
            objc_setAssociatedObject(item, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN);
            if (cur.state == NSURLSessionTaskStateSuspended) [cur resume];
        } else {
            UYTRDScheduleItemRestart(item, 0);
        }
    } @catch (NSException *e) {
        UYTDebugErr(@"[UYTResumable] restart threw %@ - will retry", e.reason ?: e.name);
        UYTRDScheduleItemRestart(item, 0);
    }
}

static void UYTRDScheduleItemRestart(id item, NSTimeInterval forcedDelay) {
    UYTRDOnMain(^{
        NSUInteger tries = [objc_getAssociatedObject(item, kUYTRDRetryCountKey) unsignedIntegerValue];
        objc_setAssociatedObject(item, kUYTRDRetryCountKey, @(tries + 1), OBJC_ASSOCIATION_RETAIN);
        static const double delays[] = {2, 4, 8, 15, 30, 60};
        double delay = forcedDelay > 0 ? forcedDelay : delays[MIN(tries, (NSUInteger)5)];
        [gUYTRDPendingItems addObject:item];
        __weak id weakItem = item;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            id strongItem = weakItem;
            if (strongItem && [gUYTRDPendingItems containsObject:strongItem]) UYTRDRestartItem(strongItem);
        });
    });
}

#pragma mark - Healing: a leg failed for good - find a source YouTube serves and restart

static void *kUYTRDHealCountKey = &kUYTRDHealCountKey;
static const NSUInteger kUYTRDMaxHeals = 4;

// Failure that is not the network's fault (HTTP 4xx/5xx from a direct link,
// link unusable, our own "could not refresh"): instead of letting uYou mark
// the item failed, look for a working source for this leg - other clients,
// AAC/other itags, muxed streams, the player's SABR stream - and restart it.
static BOOL UYTRDStartHeal(id item, NSURLSessionTask *failedTask, NSURL *failedURL, NSError *failure,
                           void (^reportFailure)(NSError *error)) {
    if (!item || UYTRDItemStopped(item)) return NO;
    NSString *why = failure.localizedDescription;
    NSUInteger heals = [objc_getAssociatedObject(item, kUYTRDHealCountKey) unsignedIntegerValue];
    if (heals >= kUYTRDMaxHeals) {
        UYTDebugErr(@"[UYTHeal] %@: giving up after %lu repairs (%@)", item, (unsigned long)heals, why);
        return NO;   // let uYou report it
    }
    objc_setAssociatedObject(item, kUYTRDHealCountKey, @(heals + 1), OBJC_ASSOCIATION_RETAIN);
    NSString *vid = nil;
    @try { vid = [item valueForKey:@"videoID"]; } @catch (NSException *e) { vid = nil; }
    if (![vid isKindOfClass:[NSString class]] || !vid.length) return NO;
    NSMutableSet<NSString *> *excluded = UYTPipelineExcludedSourcesForItem(item);
    @synchronized (item) {
        if (UYTRDIsMediaURL(failedURL)) [excluded addObject:UYTPipelineSourceKeyForURL(failedURL)];
        if (UYTRDStagedPath(failedURL)) [excluded addObject:@"sabr"];
    }
    BOOL audio = UYTPipelineItemIsAudioLeg(item) || UYTIsAudioOnly(vid);
    NSInteger want = [UYTRDQuery(failedURL)[@"itag"] integerValue];
    NSSet<NSString *> *snapshot = nil;
    @synchronized (item) { snapshot = [excluded copy]; }
    UYTDebugWarn(@"[UYTHeal] %@ %@ leg failed (%@) - looking for a working source (repair %lu/%lu)",
                 vid, audio ? @"audio" : @"video", why, (unsigned long)(heals + 1), (unsigned long)kUYTRDMaxHeals);
    objc_setAssociatedObject(item, kUYTRDHealingTaskKey, failedTask, OBJC_ASSOCIATION_RETAIN);
    __weak id weakItem = item;
    // SABR repairs download the whole stream before the leg restarts: keep the
    // bar moving meanwhile (uYou's updateProgress only posts a redraw notice).
    UYTHealProgress healProgress = ^(double fraction) {
        UYTRDOnMain(^{
            id it = weakItem;
            if (!it || UYTRDItemStopped(it) || [it valueForKey:@"downloadTask"] != failedTask ||
                objc_getAssociatedObject(it, kUYTRDHealingTaskKey) != failedTask) return;
            float pct = (float)(MIN(MAX(fraction, 0.0), 1.0) * 99.0);
            NSDictionary *prev = objc_getAssociatedObject(it, kUYTRDHealProgressKey);
            if (prev[@"task"] == failedTask && pct < [prev[@"pct"] floatValue] + 1.0f) return;
            objc_setAssociatedObject(it, kUYTRDHealProgressKey, @{@"task": failedTask, @"pct": @(pct)},
                                     OBJC_ASSOCIATION_RETAIN);
            if ([it respondsToSelector:@selector(updateProgress)])
                ((void (*)(id, SEL))objc_msgSend)(it, @selector(updateProgress));
        });
    };
    UYTPipelineFindWorkingURLWithProgress(vid, audio, want, snapshot, healProgress, ^(NSURL *url, NSString *how, BOOL whole) {
        id strongItem = weakItem;
        if (!strongItem) return;
        objc_setAssociatedObject(strongItem, kUYTRDHealProgressKey, nil, OBJC_ASSOCIATION_RETAIN);
        if (objc_getAssociatedObject(strongItem, kUYTRDHealingTaskKey) == failedTask) {
            objc_setAssociatedObject(strongItem, kUYTRDHealingTaskKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
        if (UYTRDItemStopped(strongItem) || !UYTRDItemStillQueued(strongItem)) return;
        if ([strongItem valueForKey:@"downloadTask"] != failedTask) return;
        if (url) {
            objc_setAssociatedObject(strongItem, kUYTRDNextRequestKey, whole ? @"whole" : @"clean",
                                     OBJC_ASSOCIATION_RETAIN);
            UYTDebugInfo(@"[UYTHeal] %@ %@ leg: downloading from byte zero with %@", vid, audio ? @"audio" : @"video", how);
            UYTPipelineForceRemoteURL(strongItem, url);
            UYTResumableRegisterDownloadURL(vid, url);
            UYTRDRestartItem(strongItem);
        } else if ([how isEqualToString:@"network"]) {
            // Offline right now: a repair attempt should not be used up.
            objc_setAssociatedObject(strongItem, kUYTRDHealCountKey, @(heals), OBJC_ASSOCIATION_RETAIN);
            UYTRDScheduleItemRestart(strongItem, 0);
        } else {
            UYTDebugErr(@"[UYTHeal] %@ %@ leg: %@", vid, audio ? @"audio" : @"video", how);
            NSString *reason = [NSString stringWithFormat:@"%@. %@", why, how];
            NSError *result = [NSError errorWithDomain:kUYTRDErrorDomain code:UYTRDErrorUnresolvable
                                            userInfo:@{NSLocalizedDescriptionKey: reason, NSUnderlyingErrorKey: failure}];
            objc_setAssociatedObject(strongItem, kUYTRDLastFailureKey, result, OBJC_ASSOCIATION_RETAIN);
            reportFailure(result);
        }
    });
    return YES;
}

BOOL UYTResumableHandleTaskCompletion(NSURLSessionTask *task, NSError *error,
                                      void (^reportFailure)(NSError *error)) {
    @try {
        if (!task) return NO;
        NSURL *url = task.originalRequest.URL ?: task.currentRequest.URL;
        BOOL resolveSource = [url isEqual:UYTRDFreshSourceURL()] || [url isEqual:UYTResumableUnresolvedAudioURL()];
        BOOL invalidURL = UYTRDIsInvalidURLError(error);
        BOOL media = UYTRDIsMediaURL(url) || UYTRDStagedPath(url) != nil;
        if (!media && !resolveSource && !invalidURL) return NO;
        id item = UYTResumableTrackedItem(task);
        if (!item) return NO;
        // A retry may replace a task while its old AF callback is in flight.
        if ([item valueForKey:@"downloadTask"] != task) return YES;
        NSInteger st = [task.response isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)task.response).statusCode : 0;

        if (!error && st < 400) {
            if (st >= 200) {
                // AF already moved the finished file into place before this
                // callback, so the cached copy is no longer needed.
                UYTRDRemoveIdleEntry(UYTRDKeyForURL(url));
                objc_setAssociatedObject(item, kUYTRDLastFailureKey, nil, OBJC_ASSOCIATION_RETAIN);
                objc_setAssociatedObject(item, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN);
                objc_setAssociatedObject(item, kUYTRDHealCountKey, nil, OBJC_ASSOCIATION_RETAIN);
            }
            return NO;
        }
        if (error && [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
            return NO;   // user pause / cancel
        }
        if (!item || UYTRDItemStopped(item)) return NO;
        if (([error.domain isEqualToString:kUYTRDErrorDomain] && error.code == UYTRDErrorDisk) ||
            ([error.domain isEqualToString:NSCocoaErrorDomain] &&
             (error.code == NSFileWriteOutOfSpaceError || error.code == NSFileWriteNoPermissionError)) ||
            ([error.domain isEqualToString:NSPOSIXErrorDomain] && error.code == ENOSPC)) {
            return NO;
        }
        if (st == 429 || (st >= 500 && st < 600)) {
            NSString *retry = [(NSHTTPURLResponse *)task.response valueForHTTPHeaderField:@"Retry-After"];
            UYTRDScheduleItemRestart(item, st == 429 ? MIN(MAX(retry.doubleValue, 15.0), 300.0) : 0);
            return YES;
        }
        if (!resolveSource && error && UYTRDIsTransient(error)) {
            UYTDebugWarn(@"[UYTResumable] task for %@ died (%@ %ld) - hiding it from uYou and restarting",
                         item, error.domain, (long)error.code);
            UYTRDScheduleItemRestart(item, 0);
            return YES;
        }
        NSError *failure = error ?: UYTRDError(UYTRDErrorUnresolvable, [NSString stringWithFormat:@"HTTP %ld", (long)st]);
        objc_setAssociatedObject(item, kUYTRDLastFailureKey, failure, OBJC_ASSOCIATION_RETAIN);
        if ([error.domain isEqualToString:kUYTRDErrorDomain] && error.code == UYTRDErrorRangeRejected &&
            ![objc_getAssociatedObject(task, kUYTRDWholeTaskKey) boolValue]) {
            NSURL *source = error.userInfo[@"sourceURL"] ?: url;
            UYTRDOnMain(^{
                if (UYTRDItemStopped(item) || !UYTRDItemStillQueued(item) || [item valueForKey:@"downloadTask"] != task) return;
                objc_setAssociatedObject(item, kUYTRDNextRequestKey, @"whole", OBJC_ASSOCIATION_RETAIN);
                UYTPipelineForceRemoteURL(item, source);
                UYTDebugInfo(@"[UYTHeal] restarting %@ as a full request after range rejection", [item valueForKey:@"videoID"]);
                UYTRDRestartItem(item);
            });
            return YES;
        }
        id reported = failure.userInfo[@"sourceURL"];
        NSURL *failedSource = [reported isKindOfClass:NSURL.class] ? reported : url;
        return UYTRDStartHeal(item, task, failedSource, failure, reportFailure);
    } @catch (NSException *e) {
        return NO;
    }
}

#pragma mark - After a crash / kill: pick up items uYou restored but did not start

// uYou persists its queue (downloading.json). Items it brings back un-paused
// but never restarts would otherwise sit at their old percentage forever.
// Only items with NO task at all and an unfinished journal on disk are
// touched, so anything uYou is (re)starting itself is left alone.
static void UYTRDResumeOrphanedItems(void) {
    @try {
        Class mgrClass = NSClassFromString(@"DownloadsManager");
        id mgr = [mgrClass respondsToSelector:@selector(sharedInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(mgrClass, @selector(sharedInstance)) : nil;
        if (!mgr) return;
        NSArray *list = nil;
        for (NSString *k in @[@"downloadItemsArray", @"activeDownloadItems", @"downloadingItems"]) {
            id l = nil;
            @try { l = [mgr valueForKey:k]; } @catch (NSException *e) { l = nil; }
            if ([l isKindOfClass:[NSArray class]]) { list = [(NSArray *)l copy]; break; }
        }
        NSUInteger restarted = 0;
        for (id item in list ?: @[]) {
            @try {
                if (![item respondsToSelector:@selector(createDownloadTask)]) continue;
                if (UYTRDItemStopped(item)) continue;
                id task = [item valueForKey:@"downloadTask"];
                if (task && [task state] != NSURLSessionTaskStateCompleted) continue;
                NSUInteger status = [[item valueForKey:@"status"] unsignedIntegerValue];
                if (status == 2 || status == 6) continue;
                id remote = [item valueForKey:@"remoteURL"];
                if (![remote isKindOfClass:[NSURL class]]) continue;
                NSString *key = UYTRDKeyForURL((NSURL *)remote);
                NSDictionary *j = key ? UYTRDReadJournal(key) : nil;
                if (!j) continue;
                NSString *vid = nil;
                @try { vid = [item valueForKey:@"videoID"]; } @catch (NSException *e) { vid = nil; }
                UYTResumableRegisterDownloadURL([vid isKindOfClass:[NSString class]] ? vid : j[@"videoID"], (NSURL *)remote);
                UYTDebugInfo(@"[UYTResumable] relaunch: resuming orphaned item %@ (%@ of %@ bytes on disk)",
                             vid ?: key, j[@"bytes"], j[@"clen"]);
                UYTRDRestartItem(item);
                restarted++;
            } @catch (NSException *e) {}
        }
        if (restarted) UYTDebugInfo(@"[UYTResumable] relaunch: resumed %lu interrupted download(s)", (unsigned long)restarted);
    } @catch (NSException *e) {}
}

#pragma mark - Housekeeping

// Finished entries are kept a day (in case the app died between our finish
// and AF moving the file), unfinished ones three weeks.
static void UYTRDCollectGarbage(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = UYTRDDirectory();
    NSTimeInterval now = UYTRDNow();
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        @autoreleasepool {
            NSString *key = [name stringByDeletingPathExtension];
            if (!key.length) continue;
            if ([name.pathExtension isEqualToString:@"json"]) {
                NSDictionary *j = UYTRDReadJournal(key);
                NSTimeInterval updated = [j[@"updated"] doubleValue];
                BOOL complete = [j[@"complete"] boolValue];
                if (!j || (complete && now - updated > 24 * 3600) || (!complete && now - updated > 21 * 24 * 3600)) {
                    UYTRDRemoveIdleEntry(key);
                }
            } else if ([name.pathExtension isEqualToString:@"part"]) {
                if ([fm fileExistsAtPath:UYTRDJournalPath(key)]) continue;
                NSDate *mod = [[fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:name] error:nil] fileModificationDate];
                if (!mod || now - mod.timeIntervalSince1970 > 3600) {
                    UYTRDRemoveIdleEntry(key);
                }
            }
        }
    }
}

#pragma mark - Hooks

@interface DownloadsManager : NSObject
- (id)downloadItemForIdentifier:(id)identifier;
@end

@interface DownloadItem : NSObject
- (void)createDownloadTask;
- (void)resumeDownloadTask;
- (void)cancelDownloadTask;
- (void)updateProgress;
- (float)progress;
- (void)setProgress:(float)progress;
- (void)setDownloadedSize:(NSString *)downloadedSize;
- (void)setTotalSize:(NSString *)totalSize;
- (void)setSpeed:(NSString *)speed;
- (void)setRemainingTime:(int)remainingTime;
@end

// uYou's DownloadsManager creates the com.miro.uyou background session.
// Background sessions cannot run NSURLProtocol. Give this manager a standard
// session and rely on the journal for resumption after suspension or relaunch.
%hook NSURLSession
+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                  delegate:(id)delegate
                             delegateQueue:(NSOperationQueue *)queue {
    @try {
        Class af = NSClassFromString(@"AFURLSessionManager");
        BOOL uYouBackground = [configuration.identifier isEqualToString:@"com.miro.uyou"];
        if (configuration && af && [delegate isKindOfClass:af] &&
            (uYouBackground || !configuration.identifier.length)) {
            NSURLSessionConfiguration *c = uYouBackground
                ? [NSURLSessionConfiguration defaultSessionConfiguration] : [configuration copy];
            c.allowsCellularAccess = configuration.allowsCellularAccess;
            c.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess;
            c.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess;
            c.HTTPMaximumConnectionsPerHost = kUYTRDGlobalConnections;
            NSMutableArray *classes = [c.protocolClasses mutableCopy] ?: [NSMutableArray array];
            Class mine = [UYTResumableURLProtocol class];
            if (![classes containsObject:mine]) [classes insertObject:mine atIndex:0];
            c.protocolClasses = classes;
            gUYTRDProtocolInstalled = YES;
            gUYTRDAllowsCellular = c.allowsCellularAccess;
            gUYTRDAllowsExpensive = c.allowsExpensiveNetworkAccess;
            gUYTRDAllowsConstrained = c.allowsConstrainedNetworkAccess;
            UYTDebugInfo(@"[UYTResumable] resumable protocol installed on %@ session%@",
                         NSStringFromClass([delegate class]), uYouBackground ? @" (com.miro.uyou)" : @"");
            configuration = c;
        }
    } @catch (NSException *e) {}
    return %orig(configuration, delegate, queue);
}
%end

@interface UYTRDTaskBox : NSObject
@property (atomic, weak) NSURLSessionTask *task;
@end
@implementation UYTRDTaskBox
@end

// DownloadItem's totalSize/downloadedSize/speed properties are nonatomic strong.
// AFNetworking fires its progress block on a background session queue; wrap it
// so managed tasks use our main-thread progress path and non-managed tasks
// update DownloadItem on the main thread too.
static void (^UYTRDWrapProgress(void (^progress)(NSProgress *), UYTRDTaskBox *box))(NSProgress *) {
    if (!progress) return nil;
    void (^orig)(NSProgress *) = [progress copy];
    return ^(NSProgress *p) {
        NSURLSessionTask *t = box.task;
        if (t && UYTRDProgressForTask(t, NO).managed) return;
        UYTRDOnMain(^{ orig(p); });
    };
}

%hook AFURLSessionManager
- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
                                             progress:(void (^)(NSProgress *))progress
                                          destination:(NSURL *(^)(NSURL *, NSURLResponse *))destination
                                    completionHandler:(void (^)(NSURLResponse *, NSURL *, NSError *))completion {
    id item = NSThread.currentThread.threadDictionary[kUYTRDCreatingItem];
    NSString *restart = item ? objc_getAssociatedObject(item, kUYTRDNextRequestKey) : nil;
    NSURL *local = gUYTRDProtocolInstalled ? UYTRDStagedTransportURL(request.URL) : nil;
    NSString *ua = UYTRDIsMediaURL(request.URL) ? UYTPipelineUserAgentForMediaURL(request.URL) : nil;
    if (local || ua.length || restart) {
        NSMutableURLRequest *download = [request mutableCopy];
        if (local) download.URL = local;
        if (ua.length) [download setValue:ua forHTTPHeaderField:@"User-Agent"];
        if (restart && UYTRDIsMediaURL(request.URL)) {
            [NSURLProtocol setProperty:@YES forKey:kUYTRDCleanRequest inRequest:download];
            if ([restart isEqualToString:@"whole"]) {
                [NSURLProtocol setProperty:@YES forKey:kUYTRDWholeRequest inRequest:download];
                [download setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
            }
            [download setValue:nil forHTTPHeaderField:@"Range"];
            [download setValue:nil forHTTPHeaderField:@"If-Range"];
        }
        request = download;
    }
    UYTRDTaskBox *box = [UYTRDTaskBox new];
    NSURLSessionDownloadTask *task = %orig(request, UYTRDWrapProgress(progress, box), destination, completion);
    box.task = task;
    if (item && task) {
        if (restart) {
            objc_setAssociatedObject(item, kUYTRDNextRequestKey, nil, OBJC_ASSOCIATION_RETAIN);
            if ([restart isEqualToString:@"whole"] && UYTRDIsMediaURL(request.URL)) {
                objc_setAssociatedObject(task, kUYTRDWholeTaskKey, @YES, OBJC_ASSOCIATION_RETAIN);
            }
        }
        UYTResumableTrackTask(item, task);
    }
    return task;
}

- (NSURLSessionDownloadTask *)downloadTaskWithResumeData:(NSData *)resumeData
                                                progress:(void (^)(NSProgress *))progress
                                             destination:(NSURL *(^)(NSURL *, NSURLResponse *))destination
                                       completionHandler:(void (^)(NSURLResponse *, NSURL *, NSError *))completion {
    UYTRDTaskBox *box = [UYTRDTaskBox new];
    NSURLSessionDownloadTask *task = %orig(resumeData, UYTRDWrapProgress(progress, box), destination, completion);
    box.task = task;
    return task;
}
%end

%group UYTRDCancelHook
%hook DownloadItem
- (void)cancelDownloadTask {
    UYTResumableNoteUserStopped(self);
    %orig;
}
%end
%end

%group UYTRDResumeHook
%hook DownloadsManager
- (void)resumeDownloadWithDownloadIdentifier:(id)identifier {
    id item = [self downloadItemForIdentifier:identifier];
    if ([[item valueForKey:@"status"] unsignedIntegerValue] == 6) {
        NSError *failure = [item valueForKey:@"error"] ?: UYTRDError(UYTRDErrorUnresolvable, @"previous download failed");
        objc_setAssociatedObject(item, kUYTRDLastFailureKey, failure, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(item, kUYTRDHealCountKey, nil, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(item, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN);
        @synchronized (item) { [UYTPipelineExcludedSourcesForItem(item) removeAllObjects]; }
    }
    %orig;
}
%end
%hook DownloadItem
- (void)resumeDownloadTask {
    // May run asynchronously: own the item (Logos' self is unretained).
    __strong id keepItem = self;
    UYTRDOnMain(^{ [gUYTRDPendingItems removeObject:keepItem]; });
    @try {
        NSURL *remote = [self valueForKey:@"remoteURL"];
        NSString *vid = [self valueForKey:@"videoID"];
        NSURL *url = [remote isKindOfClass:[NSURL class]] ? remote : nil;
        UYTResumableRegisterDownloadURL([vid isKindOfClass:[NSString class]] ? vid : nil, url);
        NSURLSessionTask *task = [self valueForKey:@"downloadTask"];
        if (task && objc_getAssociatedObject(self, kUYTRDHealingTaskKey) == task) {
            return;
        }
        BOOL isAudio = UYTPipelineItemIsAudioLeg(self) || UYTIsAudioOnly(vid);
        BOOL needsAudioURL = isAudio && (!UYTResumableCanLoadURL(url) || UYTRDIsInvalidURLError(task.error));
        BOOL journaled = gUYTRDProtocolInstalled &&
            (UYTRDKeyForURL(url) || UYTRDStagedTransportURL(url) || [url isEqual:UYTRDFreshSourceURL()]);
        BOOL replaceTask = !task || task.state == NSURLSessionTaskStateCompleted || task.state == NSURLSessionTaskStateCanceling;
        NSError *lastFailure = objc_getAssociatedObject(self, kUYTRDLastFailureKey);
        BOOL retryFailed = lastFailure != nil && vid.length > 0;
        if (retryFailed) {
            objc_setAssociatedObject(self, kUYTRDLastFailureKey, nil, OBJC_ASSOCIATION_RETAIN);
            objc_setAssociatedObject(self, kUYTRDHealCountKey, nil, OBJC_ASSOCIATION_RETAIN);
            objc_setAssociatedObject(self, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN);
            @synchronized (self) { [UYTPipelineExcludedSourcesForItem(self) removeAllObjects]; }
            UYTPipelineForceRemoteURL(self, UYTRDFreshSourceURL());
            if (task && (task.state == NSURLSessionTaskStateRunning ||
                         task.state == NSURLSessionTaskStateCanceling ||
                         task.state == NSURLSessionTaskStateSuspended)) {
                if (task.state != NSURLSessionTaskStateCanceling) [task cancel];
                objc_setAssociatedObject(self, kUYTRDNextRequestKey, @"fresh", OBJC_ASSOCIATION_RETAIN);
                UYTRDScheduleItemRestart(self, 0.25);
                return;
            }
            replaceTask = YES;
        }
        if (retryFailed || needsAudioURL || journaled) {
            if (replaceTask) {
                [self createDownloadTask];
                task = [self valueForKey:@"downloadTask"];
            }
            if (task) {
                UYTResumableTrackTask(self, task);
                [task resume];
                return;
            }
        }
    } @catch (NSException *e) {}
    %orig;
    @try {
        id task = [self valueForKey:@"downloadTask"];
        if ([task isKindOfClass:[NSURLSessionTask class]]) UYTResumableTrackTask(self, task);
    } @catch (NSException *e) {}
}
%end
%end

%ctor {
    gUYTRDBackgroundTask = UIBackgroundTaskInvalid;
    UYTRDEnsureState();
    UYTRDEnsureCoordinator();
    %init;

    Class item = NSClassFromString(@"DownloadItem");
    if (item && [item instancesRespondToSelector:@selector(cancelDownloadTask)]) %init(UYTRDCancelHook);
    if (item && [item instancesRespondToSelector:@selector(resumeDownloadTask)]) %init(UYTRDResumeHook);

    // Coming back to the app: retry waiting transfers/items right away
    // instead of waiting out their backoff.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        UYTRDWakeAllLoaders();
        for (id pending in gUYTRDPendingItems.allObjects) {
            objc_setAssociatedObject(pending, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN);
            UYTRDRestartItem(pending);
        }
    }];

    // Give uYou time to restore its queue (and start what it wants) first.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UYTRDResumeOrphanedItems();
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try { UYTRDCollectGarbage(); } @catch (NSException *e) {}
    });
}
