// UYTResumableDownloads.xm - see UYTResumableDownloads.h for the overview.
//
// Pieces:
//   1. Journal      - <key>.part (raw bytes) + <key>.json (persisted length,
//                     clen, url, videoID). The .json is only rewritten after
//                     the .part was fsync'ed, so it never claims bytes that a
//                     crash or power loss could have dropped.
//   2. Protocol     - UYTResumableURLProtocol, injected into uYou's
//                     AFURLSessionManager session. Replays the .part, then
//                     fetches the rest in Range chunks, retrying forever on
//                     transient errors and re-resolving expired links.
//   3. Coordinator  - if a uYou task still dies of a transient error, swallow
//                     the failure and restart that DownloadItem with backoff
//                     (and immediately when the app becomes active again).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <errno.h>
#import <stdlib.h>
#import "UYTResumableDownloads.h"
#import "DownloadPipeline.h"
#import "UYTLog.h"

static NSString * const kUYTRDErrorDomain = @"UYTResumable";
typedef NS_ENUM(NSInteger, UYTRDErrorCode) {
    UYTRDErrorTransient     = 1,   // retry later (coordinator restarts the item)
    UYTRDErrorSourceChanged = 2,   // the video's stream changed - cannot continue
    UYTRDErrorUnresolvable  = 3,   // link expired and could not be refreshed
    UYTRDErrorDisk          = 4,   // could not write the cache file
};

static const unsigned long long kUYTRDChunkSize = 4ULL * 1024ULL * 1024ULL;
static const unsigned long long kUYTRDCheckpointBytes = 1ULL * 1024ULL * 1024ULL;
static const NSUInteger kUYTRDDiskReadSize = 512 * 1024;
static const NSUInteger kUYTRDMaxRefusedLinkRefreshes = 2;
static const NSUInteger kUYTRDMaxReresolves = 8;      // without progress; enough to rotate through every client
static const NSUInteger kUYTRDMaxHardFailures = 12;   // odd HTTP statuses, without progress

static NSTimeInterval UYTRDNow(void) { return [[NSDate date] timeIntervalSince1970]; }

static NSError *UYTRDError(UYTRDErrorCode code, NSString *why) {
    return [NSError errorWithDomain:kUYTRDErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: why ?: @"resumable download error"}];
}

#pragma mark - Settings

NSString * const UYTResumableConnectionsKey = @"uYouEnhancedDownloadConnections";

NSUInteger UYTResumableConnectionCount(void) {
    NSInteger n = [[NSUserDefaults standardUserDefaults] integerForKey:UYTResumableConnectionsKey];
    if (n < 1) n = 1;
    if (n > 8) n = 8;
    return (NSUInteger)n;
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

BOOL UYTResumableCanLoadURL(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) return NO;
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

static BOOL UYTRDIsBusy(NSString *key) {
    UYTRDEnsureState();
    __block BOOL busy = NO;
    dispatch_sync(UYTRDStateQueue(), ^{ busy = [gUYTRDBusyKeys containsObject:key]; });
    return busy;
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
@end

static BOOL gUYTRDProtocolInstalled = NO;
static BOOL gUYTRDAllowsCellular = YES;
static BOOL gUYTRDAllowsExpensive = YES;
static BOOL gUYTRDAllowsConstrained = YES;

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
        cfg.timeoutIntervalForRequest = 30;      // idle timeout per chunk; retried anyway
        cfg.timeoutIntervalForResource = 24 * 60 * 60;
        cfg.HTTPMaximumConnectionsPerHost = 16;   // up to 8 connections per stream, 2 streams per video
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

#pragma mark - The protocol

// One Range request in flight for a stream. A stream is fetched as up to
// UYTResumableConnectionCount() of these at once; pieces that finish out of
// order are kept on disk and recorded in the journal ("pieces") until the
// contiguous prefix catches up with them.
@interface UYTRDPiece : NSObject
@property (nonatomic, assign) unsigned long long start;     // first byte
@property (nonatomic, assign) unsigned long long end;       // one past the last byte
@property (nonatomic, assign) unsigned long long received;  // bytes written so far
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, assign) BOOL totalMismatch;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@end
@implementation UYTRDPiece
@end

@interface UYTResumableURLProtocol ()
@property (nonatomic, strong) NSThread *clientThread;
@property (nonatomic, copy) NSArray<NSString *> *clientModes;
@property (nonatomic, strong) dispatch_queue_t work;
@property (atomic, assign) BOOL stopped;
@property (atomic, copy) NSArray<NSURLSessionTask *> *taskSnapshot;   // for -stopLoading
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskStarts; // @synchronized

// Everything below is only touched on `work`.
@property (nonatomic, copy) NSString *key;
@property (nonatomic, strong) NSURL *currentURL;
@property (nonatomic, strong) NSMutableDictionary *journal;
@property (nonatomic, strong) NSFileHandle *handle;
@property (nonatomic, assign) unsigned long long persisted;    // contiguous bytes from 0 on disk
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *doneRanges; // [start,end) past `persisted`
@property (nonatomic, strong) NSMutableArray<UYTRDPiece *> *active;
@property (nonatomic, assign) NSUInteger connections;
@property (nonatomic, assign) unsigned long long total;        // full stream length (clen)
@property (nonatomic, assign) unsigned long long deliverFrom;  // first byte the client asked for
@property (nonatomic, assign) unsigned long long deliverTo;    // one past the last byte to send
@property (nonatomic, assign) unsigned long long sentUpTo;     // next byte the client receives
@property (nonatomic, assign) unsigned long long checkpointedAt;
@property (nonatomic, assign) BOOL clientRanged;
@property (nonatomic, assign) BOOL acquired;
@property (nonatomic, assign) BOOL activityCounted;
@property (nonatomic, assign) BOOL cleanedUp;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) BOOL reresolving;
@property (nonatomic, strong) NSError *writeError;
@property (nonatomic, assign) NSUInteger backoffStep;
@property (nonatomic, assign) NSUInteger reresolves;
@property (nonatomic, assign) NSUInteger hardFailures;
@property (nonatomic, assign) NSUInteger retryGeneration;
@property (nonatomic, copy) dispatch_block_t pendingRetry;
@property (nonatomic, strong) NSURL *reportedWorkingURL;
@end

@implementation UYTResumableURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    @try {
        NSString *method = request.HTTPMethod.length ? request.HTTPMethod.uppercaseString : @"GET";
        if (![method isEqualToString:@"GET"]) return NO;
        if ([request.URL isEqual:UYTResumableUnresolvedAudioURL()] || UYTRDStagedPath(request.URL)) return YES;
        if (!UYTRDIsMediaURL(request.URL)) return NO;
        NSString *key = UYTRDKeyForURL(request.URL);
        return key.length && UYTRDIsKnownKey(key);
    } @catch (NSException *e) {
        return NO;
    }
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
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

// Backpressure for disk replays: wait (bounded) until the client consumed
// the block, so a 1 GB .part is not queued into memory at once.
- (void)deliverAndWait:(NSData *)data {
    if (!data.length) return;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocol:self didLoadData:data];
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
}

- (void)deliver:(NSData *)data {
    if (!data.length) return;
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocol:self didLoadData:data];
    }];
}

#pragma mark Lifecycle

- (void)startLoading {
    self.clientThread = [NSThread currentThread];
    NSString *mode = [[NSRunLoop currentRunLoop] currentMode];
    self.clientModes = (mode.length && ![mode isEqualToString:NSDefaultRunLoopMode])
        ? @[NSDefaultRunLoopMode, mode] : @[NSDefaultRunLoopMode];
    self.work = dispatch_queue_create("uyt.resumable.transfer", DISPATCH_QUEUE_SERIAL);
    if ([self.request.URL isEqual:UYTResumableUnresolvedAudioURL()]) {
        [self.client URLProtocol:self didFailWithError:UYTRDError(UYTRDErrorSourceChanged, @"audio source needs resolving")];
        return;
    }
    self.key = UYTRDKeyForURL(self.request.URL);
    self.currentURL = self.request.URL;
    self.taskStarts = [NSMutableDictionary dictionary];
    self.taskSnapshot = @[];
    self.active = [NSMutableArray array];
    self.doneRanges = [NSMutableArray array];
    self.connections = UYTResumableConnectionCount();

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

    UYTRDTrackLoader(self, YES);
    UYTRDActivityChanged(YES);
    self.activityCounted = YES;
    UYTDebugInfo(@"[UYTResumable] start key=%@ range=%@ connections=%lu", self.key, range ?: @"(none)",
                 (unsigned long)self.connections);
    NSString *staged = UYTRDStagedPath(self.request.URL);
    dispatch_async(self.work, ^{
        if (staged) [self serveStagedFile:staged];
        else [self acquireAttempt:0];
    });
}

- (void)stopLoading {
    self.stopped = YES;
    for (NSURLSessionTask *t in self.taskSnapshot) [t cancel];
    dispatch_async(self.work, ^{ [self cleanup]; });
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
    self.persisted = keep;
    self.total = total;
    [self.doneRanges removeAllObjects];
    unsigned long long keepEnd = keep;
    id pieces = j[@"pieces"];
    if (j[@"bytes"] && [pieces isKindOfClass:[NSArray class]]) {
        for (id r in (NSArray *)pieces) {
            if (![r isKindOfClass:[NSArray class]] || [(NSArray *)r count] != 2) continue;
            unsigned long long s = [((NSArray *)r)[0] unsignedLongLongValue];
            unsigned long long e = [((NSArray *)r)[1] unsignedLongLongValue];
            if (s < e && s >= keep && e <= total && e <= fileSize) {
                [self.doneRanges addObject:@[@(s), @(e)]];
                keepEnd = MAX(keepEnd, e);
            }
        }
    }
    [self absorbDoneRanges];
    if (keepEnd != fileSize && ![self.handle truncateAtOffset:keepEnd error:&err]) {
        [self failWith:UYTRDError(UYTRDErrorDisk, @"cannot trim download cache file")];
        return;
    }
    self.checkpointedAt = self.persisted;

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
    [self checkpoint];

    if (!self.total) {
        [self failWith:UYTRDError(UYTRDErrorSourceChanged, @"stream length unknown")];
        return;
    }
    UYTDebugInfo(@"[UYTResumable] %@: %llu/%llu bytes contiguous + %lu saved pieces on disk (vid=%@)",
                 self.key, self.persisted, self.total, (unsigned long)self.doneRanges.count, vid ?: @"?");
    [self respondWithMIMEType:self.journal[@"mime"]];
    [self replayFromDisk];
    [self fillWorkers];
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
    [self respondWithMIMEType:[path.pathExtension isEqualToString:@"m4a"] ? @"audio/mp4" : @"video/mp4"];
    [self replayFromPath:path];
    if (self.stopped) return;
    if (self.sentUpTo == self.deliverTo) [self complete];
    else [self failWith:UYTRDError(UYTRDErrorDisk, @"could not read the staged media file")];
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

// Sends [sentUpTo, min(persisted, deliverTo)) to the client from the .part.
- (void)replayFromDisk {
    [self replayFromPath:UYTRDPartPath(self.key)];
}

- (void)replayFromPath:(NSString *)path {
    unsigned long long end = MIN(self.persisted, self.deliverTo);
    if (self.sentUpTo >= end) return;
    NSFileHandle *reader = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!reader) return;
    NSError *err = nil;
    if (![reader seekToOffset:self.sentUpTo error:&err]) { [reader closeAndReturnError:nil]; return; }
    while (!self.stopped && self.sentUpTo < end) {
        @autoreleasepool {
            unsigned long long want = MIN((unsigned long long)kUYTRDDiskReadSize, end - self.sentUpTo);
            NSData *d = [reader readDataUpToLength:(NSUInteger)want error:&err];
            if (!d.length) break;
            [self deliverAndWait:d];
            self.sentUpTo += d.length;
        }
    }
    [reader closeAndReturnError:nil];
}

#pragma mark Piece bookkeeping

// Pull finished out-of-order pieces into the contiguous prefix.
- (void)absorbDoneRanges {
    [self.doneRanges sortUsingComparator:^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
        return [a[0] compare:b[0]];
    }];
    while (self.doneRanges.count) {
        NSArray<NSNumber *> *r = self.doneRanges.firstObject;
        unsigned long long s = r[0].unsignedLongLongValue, e = r[1].unsignedLongLongValue;
        if (s > self.persisted) break;
        if (e > self.persisted) self.persisted = e;
        [self.doneRanges removeObjectAtIndex:0];
    }
}

// The first byte range from `persisted` on that is neither saved nor being
// fetched, capped at one chunk.
- (BOOL)nextGapStart:(unsigned long long *)outStart end:(unsigned long long *)outEnd {
    unsigned long long limit = self.deliverTo;
    NSMutableArray<NSArray<NSNumber *> *> *covered = [self.doneRanges mutableCopy];
    for (UYTRDPiece *p in self.active) [covered addObject:@[@(p.start), @(p.end)]];
    [covered sortUsingComparator:^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
        return [a[0] compare:b[0]];
    }];
    unsigned long long cur = self.persisted;
    for (NSArray<NSNumber *> *r in covered) {
        unsigned long long s = r[0].unsignedLongLongValue, e = r[1].unsignedLongLongValue;
        if (e <= cur) continue;
        if (s > cur) break;
        cur = e;
    }
    if (cur >= limit) return NO;
    unsigned long long gapEnd = limit;
    for (NSArray<NSNumber *> *r in covered) {
        unsigned long long s = r[0].unsignedLongLongValue;
        if (s > cur) { gapEnd = MIN(gapEnd, s); break; }
    }
    *outStart = cur;
    *outEnd = MIN(cur + kUYTRDChunkSize, gapEnd);
    return YES;
}

- (UYTRDPiece *)pieceForTask:(NSURLSessionTask *)task {
    for (UYTRDPiece *p in self.active) if (p.task == task) return p;
    return nil;
}

- (void)refreshTaskSnapshot {
    NSMutableArray<NSURLSessionTask *> *tasks = [NSMutableArray arrayWithCapacity:self.active.count];
    for (UYTRDPiece *p in self.active) if (p.task) [tasks addObject:p.task];
    self.taskSnapshot = tasks;
}

#pragma mark Network transfer

// Keep up to `connections` Range requests running; finish once everything the
// client asked for is contiguous on disk.
- (void)fillWorkers {
    if (self.stopped) { [self cleanup]; return; }
    if (self.done || self.pendingRetry || self.reresolving) return;
    while (self.active.count < self.connections) {
        unsigned long long s = 0, e = 0;
        if (![self nextGapStart:&s end:&e]) break;
        [self startPieceFrom:s to:e];
    }
    if (self.active.count == 0 && self.persisted >= self.deliverTo) {
        [self replayFromDisk];
        [self complete];
    }
}

- (void)startPieceFrom:(unsigned long long)start to:(unsigned long long)end {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:self.currentURL
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:30];
    [self.request.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        NSString *lk = k.lowercaseString;
        if ([lk isEqualToString:@"range"] || [lk hasPrefix:@"if-"] || [lk isEqualToString:@"accept-encoding"]) return;
        [r setValue:v forHTTPHeaderField:k];
    }];
    // Send the User-Agent of the client that issued this link, as that app
    // itself would; links are tied to their client.
    NSString *clientUA = UYTPipelineUserAgentForMediaURL(self.currentURL);
    if (clientUA.length) [r setValue:clientUA forHTTPHeaderField:@"User-Agent"];
    [r setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", start, end - 1] forHTTPHeaderField:@"Range"];
    [r setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];

    UYTRDPiece *p = [UYTRDPiece new];
    p.start = start;
    p.end = end;
    NSURLSessionDataTask *t = [[UYTRDRouter shared] taskWithRequest:r owner:self];
    p.task = t;
    @synchronized (self.taskStarts) { self.taskStarts[@(t.taskIdentifier)] = @(start); }
    [self.active addObject:p];
    [self refreshTaskSnapshot];
    [t resume];
}

- (NSURLSessionResponseDisposition)uyt_chunkTask:(NSURLSessionTask *)task didReceiveResponse:(NSURLResponse *)response {
    NSInteger st = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    BOOL totalMismatch = NO;
    if (st == 206) {
        NSString *cr = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Content-Range"];
        NSRange slash = [cr rangeOfString:@"/" options:NSBackwardsSearch];
        if (slash.location != NSNotFound && slash.location + 1 < cr.length) {
            NSString *tot = [cr substringFromIndex:slash.location + 1];
            if (![tot isEqualToString:@"*"]) {
                unsigned long long t = strtoull(tot.UTF8String, NULL, 10);
                totalMismatch = (t != 0 && t != self.total);
            }
        }
    }
    unsigned long long start = 0;
    @synchronized (self.taskStarts) { start = [self.taskStarts[@(task.taskIdentifier)] unsignedLongLongValue]; }
    dispatch_async(self.work, ^{
        UYTRDPiece *p = [self pieceForTask:task];
        if (!p) return;
        p.status = st;
        p.totalMismatch = totalMismatch;
    });
    // 200 is only usable for a piece that starts at byte 0 (the server ignored
    // Range and sends the file from the start; we stop once the piece is full).
    BOOL ok = (st == 206 && !totalMismatch) || (st == 200 && start == 0);
    return ok ? NSURLSessionResponseAllow : NSURLSessionResponseCancel;
}

- (void)uyt_chunkTask:(NSURLSessionTask *)task didReceiveData:(NSData *)data {
    dispatch_async(self.work, ^{
        if (self.stopped || self.cleanedUp || self.writeError || self.done) return;
        UYTRDPiece *p = [self pieceForTask:task];
        if (!p) return;
        unsigned long long offset = p.start + p.received;
        if (offset >= p.end) { [task cancel]; return; }
        unsigned long long room = p.end - offset;
        NSData *d = (unsigned long long)data.length > room
            ? [data subdataWithRange:NSMakeRange(0, (NSUInteger)room)] : data;
        NSError *err = nil;
        if (![self.handle seekToOffset:offset error:&err] || ![self.handle writeData:d error:&err]) {
            self.writeError = err ?: UYTRDError(UYTRDErrorDisk, @"write failed");
            for (UYTRDPiece *other in self.active) [other.task cancel];
            return;
        }
        if (p.received == 0 && ![self.reportedWorkingURL isEqual:self.currentURL]) {
            self.reportedWorkingURL = self.currentURL;
            UYTPipelineReportMediaStatus(self.currentURL, 206);
        }
        p.received += d.length;
        self.backoffStep = 0;
        self.hardFailures = 0;

        // The piece that continues the contiguous prefix streams straight to
        // the client; other pieces are only written and replayed later.
        if (offset == self.persisted) {
            self.persisted += d.length;
            self.reresolves = 0;
            unsigned long long sendEnd = MIN(self.persisted, self.deliverTo);
            if (sendEnd > self.sentUpTo) {
                unsigned long long from = MAX(offset, self.sentUpTo);
                NSData *out = d;
                if (from != offset || sendEnd != self.persisted) {
                    out = [d subdataWithRange:NSMakeRange((NSUInteger)(from - offset), (NSUInteger)(sendEnd - from))];
                }
                [self deliver:out];
                self.sentUpTo = sendEnd;
            }
            if (self.persisted - self.checkpointedAt >= kUYTRDCheckpointBytes) [self checkpoint];
        }
        if (p.received >= p.end - p.start) [task cancel];   // full; a 200 would keep sending
    });
}

- (void)uyt_chunkTask:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    dispatch_async(self.work, ^{
        UYTRDPiece *p = [self pieceForTask:task];
        @synchronized (self.taskStarts) { [self.taskStarts removeObjectForKey:@(task.taskIdentifier)]; }
        if (!p) return;
        [self.active removeObject:p];
        [self refreshTaskSnapshot];
        if (self.stopped) { [self cleanup]; return; }
        if (self.done || self.cleanedUp) return;

        if (self.writeError) {
            if (self.active.count) return;   // let the others wind down first
            UYTDebugErr(@"[UYTResumable] %@: disk write failed: %@ (kept %llu bytes)",
                        self.key, self.writeError.localizedDescription, self.persisted);
            [self failWith:UYTRDError(UYTRDErrorDisk, @"not enough storage to continue the download")];
            return;
        }

        BOOL full = p.received >= p.end - p.start;
        if (full) {
            if (p.start >= self.persisted && p.end > self.persisted) {
                [self.doneRanges addObject:@[@(p.start), @(p.end)]];
            }
            [self absorbDoneRanges];
            [self checkpoint];
            [self replayFromDisk];
            [self fillWorkers];
            return;
        }

        // Partial bytes of a piece that was not the prefix head are simply
        // re-requested later (the gap search starts at `persisted`).
        [self checkpoint];
        if (self.reresolving) return;
        NSInteger st = p.status;
        if (p.totalMismatch) {
            [self sourceChanged:@"server reports a different stream length"];
            return;
        }
        if (st == 401 || st == 403 || st == 404 || st == 410 || st == 416 || st == 400) {
            UYTDebugWarn(@"[UYTResumable] %@: HTTP %ld from %@ link at %llu - rotating client and refreshing",
                         self.key, (long)st, UYTPipelineClientNameForMediaURL(self.currentURL) ?: @"?", p.start);
            UYTPipelineReportMediaStatus(self.currentURL, st);
            // A small audio stream can hit the cutoff on its very first
            // request because that range covers the entire file.
            if ((st == 403 || st == 401) && self.reresolves >= kUYTRDMaxRefusedLinkRefreshes) {
                [self failWith:UYTRDError(UYTRDErrorUnresolvable,
                    [NSString stringWithFormat:@"HTTP %ld after refreshing the range at byte %llu", (long)st, p.start])];
                return;
            }
            [self reresolve];
            return;
        }
        if (st == 200 && p.start > 0) {
            [self failWith:UYTRDError(UYTRDErrorUnresolvable, @"server ignored a nonzero byte range")];
            return;
        }
        if (error && st != 200 && st != 206 && !UYTRDIsTransient(error) && error.code != NSURLErrorCancelled) {
            self.hardFailures++;
        } else if (!error && st != 200 && st != 206 && st != 429 && st < 500) {
            self.hardFailures++;
        }
        if (self.hardFailures > kUYTRDMaxHardFailures) {
            [self failWith:UYTRDError(UYTRDErrorUnresolvable,
                [NSString stringWithFormat:@"server keeps refusing the download (HTTP %ld)", (long)st])];
            return;
        }
        UYTDebugWarn(@"[UYTResumable] %@: piece %llu-%llu failed (HTTP %ld, %@) - retrying",
                     self.key, p.start, p.end, (long)st, error.localizedDescription ?: @"short read");
        [self retryLater:^{ [self fillWorkers]; }];
    });
}

#pragma mark Retry, wake-up, link refresh

// Exponential backoff, capped at 30 s, unlimited for transient trouble: the
// transfer simply waits for the network to come back. Any received byte
// resets it, and -uyt_wake (app became active) retries immediately. Only one
// retry is pending at a time; it refills every free connection.
- (void)retryLater:(dispatch_block_t)action {
    if (self.pendingRetry) return;
    static const double delays[] = {1, 2, 4, 8, 15, 30};
    NSUInteger step = MIN(self.backoffStep, (NSUInteger)5);
    self.backoffStep++;
    NSUInteger generation = ++self.retryGeneration;
    self.pendingRetry = action;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[step] * NSEC_PER_SEC)), self.work, ^{
        if (generation != self.retryGeneration || !self.pendingRetry) return;
        dispatch_block_t a = self.pendingRetry;
        self.pendingRetry = nil;
        if (self.stopped) { [self cleanup]; return; }
        a();
    });
}

- (void)uyt_wake {
    dispatch_async(self.work, ^{
        if (!self.pendingRetry || self.stopped) return;
        dispatch_block_t a = self.pendingRetry;
        self.pendingRetry = nil;
        self.retryGeneration++;
        self.backoffStep = 0;
        a();
    });
}

- (void)reresolve {
    if (self.reresolves >= kUYTRDMaxReresolves) {
        [self failWith:UYTRDError(UYTRDErrorUnresolvable, @"download link expired and could not be refreshed")];
        return;
    }
    self.reresolves++;
    self.reresolving = YES;
    // A worker may already have scheduled fillWorkers. Replace that retry
    // with the link refresh, since workers cannot run while resolving.
    self.pendingRetry = nil;
    self.retryGeneration++;
    // Other pieces are using the same dead link: stop them, they are re-filled
    // after the refresh.
    for (UYTRDPiece *p in self.active) [p.task cancel];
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
                    self.reresolves--;
                    UYTDebugWarn(@"[UYTResumable] %@: network unavailable during refresh (%@)", self.key,
                                 ferr.localizedDescription);
                    [self retryLater:^{ [self reresolve]; }];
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
                // the next client; only give up after all of them.
                NSURL *anyURL = nil;
                for (UYTStreamFormat *f in formats) { if (f.url.length) { anyURL = [NSURL URLWithString:f.url]; break; } }
                NSString *answered = UYTPipelineClientNameForMediaURL(anyURL);
                if (anyURL) UYTPipelineReportMediaStatus(anyURL, 410);
                if (self.reresolves < kUYTRDMaxReresolves) {
                    UYTDebugWarn(@"[UYTResumable] %@: %@ has no matching stream (%@) - trying another client",
                                 self.key, answered ?: @"client", sameItagOtherFile ? @"different encode" : @"quality missing");
                    [self retryLater:^{ [self reresolve]; }];
                    return;
                }
                [self failWith:UYTRDError(UYTRDErrorUnresolvable,
                    sameItagOtherFile ? @"YouTube no longer serves this exact stream - start the download again"
                                      : @"no YouTube client offers this quality any more - pick another quality")];
                return;
            }
            self.currentURL = match;
            self.journal[@"url"] = match.absoluteString ?: @"";
            UYTResumableRegisterDownloadURL(vid, match);
            [self checkpoint];
            self.reresolving = NO;
            UYTDebugInfo(@"[UYTResumable] %@: link refreshed, continuing at %llu", self.key, self.persisted);
            [self fillWorkers];
        });
    }];
}

- (void)sourceChanged:(NSString *)why {
    UYTDebugErr(@"[UYTResumable] %@: cannot continue - %@; discarding partial data", self.key, why);
    NSString *key = self.key;
    [self failWith:UYTRDError(UYTRDErrorSourceChanged,
        [NSString stringWithFormat:@"%@ - please start the download again", why])];
    // The bytes belong to a file that no longer exists upstream.
    dispatch_async(self.work, ^{ if (!UYTRDIsBusy(key)) UYTRDRemoveEntry(key); });
}

#pragma mark Finish / fail / cleanup

- (void)checkpoint {
    if (!self.journal) return;
    if (self.handle) [self.handle synchronizeAndReturnError:nil];   // data first...
    self.journal[@"bytes"] = @(self.persisted);                     // ...then the claim
    self.journal[@"pieces"] = [self.doneRanges copy] ?: @[];
    self.journal[@"updated"] = @(UYTRDNow());
    UYTRDWriteJournal(self.key, self.journal);
    self.checkpointedAt = self.persisted;
}

- (void)complete {
    if (self.done) return;
    self.done = YES;
    if (self.persisted >= self.total) self.journal[@"complete"] = @YES;
    [self checkpoint];
    UYTDebugInfo(@"[UYTResumable] %@: complete (%llu bytes)", self.key, self.persisted);
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocolDidFinishLoading:self];
    }];
    [self cleanup];
}

- (void)failWith:(NSError *)error {
    if (self.done) return;
    self.done = YES;
    for (UYTRDPiece *p in self.active) [p.task cancel];
    [self checkpoint];
    UYTDebugWarn(@"[UYTResumable] %@: failing client (%@), %llu/%llu bytes kept on disk",
                 self.key, error.localizedDescription, self.persisted, self.total);
    [self onClient:^{
        if (!self.stopped) [self.client URLProtocol:self didFailWithError:error];
    }];
    [self cleanup];
}

- (void)cleanup {
    if (self.cleanedUp) return;
    self.cleanedUp = YES;
    self.pendingRetry = nil;
    for (UYTRDPiece *p in self.active) [p.task cancel];
    if (self.handle) {
        [self checkpoint];
        [self.handle closeAndReturnError:nil];
        self.handle = nil;
    }
    if (self.acquired) { UYTRDRelease(self.key); self.acquired = NO; }
    if (self.activityCounted) { UYTRDActivityChanged(NO); self.activityCounted = NO; }
    UYTRDTrackLoader(self, NO);
}

@end

#pragma mark - Coordinator: restart DownloadItems that died of a transient error

static NSMapTable *gUYTRDTaskItems;     // NSURLSessionTask (weak) -> DownloadItem (weak)
static NSHashTable *gUYTRDPendingItems; // items waiting for an automatic restart (main thread)
static void *kUYTRDUserStoppedKey = &kUYTRDUserStoppedKey;
static void *kUYTRDRetryCountKey = &kUYTRDRetryCountKey;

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
    // A (re)start by uYou or by us clears an earlier user stop.
    objc_setAssociatedObject(item, kUYTRDUserStoppedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

id UYTResumableTrackedItem(NSURLSessionTask *task) {
    UYTRDEnsureCoordinator();
    @synchronized (gUYTRDTaskItems) { return [gUYTRDTaskItems objectForKey:task]; }
}

void UYTResumableNoteUserStopped(id item) {
    if (!item) return;
    UYTRDEnsureCoordinator();
    objc_setAssociatedObject(item, kUYTRDUserStoppedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    if ([cur isKindOfClass:[NSURLSessionTask class]] && cur.state == NSURLSessionTaskStateRunning) return;
    @try {
        UYTDebugInfo(@"[UYTResumable] restarting download item %@", item);
        ((void (*)(id, SEL))objc_msgSend)(item, @selector(createDownloadTask));
        @try { cur = [item valueForKey:@"downloadTask"]; } @catch (NSException *e) { cur = nil; }
        if ([cur isKindOfClass:[NSURLSessionTask class]] && cur.state == NSURLSessionTaskStateSuspended) [cur resume];
    } @catch (NSException *e) {
        UYTDebugErr(@"[UYTResumable] restart threw %@ - will retry", e.reason ?: e.name);
        UYTRDScheduleItemRestart(item, 0);
    }
}

static void UYTRDScheduleItemRestart(id item, NSTimeInterval forcedDelay) {
    UYTRDOnMain(^{
        NSUInteger tries = [objc_getAssociatedObject(item, kUYTRDRetryCountKey) unsignedIntegerValue];
        objc_setAssociatedObject(item, kUYTRDRetryCountKey, @(tries + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
static BOOL UYTRDStartHeal(id item, NSURLSessionTask *failedTask, NSURL *failedURL, NSString *why) {
    if (!item || UYTRDItemStopped(item)) return NO;
    NSUInteger heals = [objc_getAssociatedObject(item, kUYTRDHealCountKey) unsignedIntegerValue];
    if (heals >= kUYTRDMaxHeals) {
        UYTDebugErr(@"[UYTHeal] %@: giving up after %lu repairs (%@)", item, (unsigned long)heals, why);
        return NO;   // let uYou report it
    }
    objc_setAssociatedObject(item, kUYTRDHealCountKey, @(heals + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    __weak id weakItem = item;
    UYTPipelineFindWorkingURL(vid, audio, want, snapshot, ^(NSURL *url, NSString *how) {
        id strongItem = weakItem;
        if (!strongItem || UYTRDItemStopped(strongItem) || !UYTRDItemStillQueued(strongItem)) return;
        if ([strongItem valueForKey:@"downloadTask"] != failedTask) return;
        if (url) {
            UYTDebugInfo(@"[UYTHeal] %@ %@ leg: restarting with %@", vid, audio ? @"audio" : @"video", how);
            UYTPipelineForceRemoteURL(strongItem, url);
            UYTResumableRegisterDownloadURL(vid, url);
            UYTRDRestartItem(strongItem);
        } else if ([how isEqualToString:@"network"]) {
            // Offline right now: a repair attempt should not be used up.
            objc_setAssociatedObject(strongItem, kUYTRDHealCountKey, @(heals), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UYTRDScheduleItemRestart(strongItem, 0);
        } else {
            UYTDebugErr(@"[UYTHeal] %@ %@ leg: %@ - handing the failure back to uYou", vid, audio ? @"audio" : @"video", how);
            objc_setAssociatedObject(strongItem, kUYTRDHealCountKey, @(kUYTRDMaxHeals), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UYTRDRestartItem(strongItem);   // next failure is reported normally
        }
    });
    return YES;
}

BOOL UYTResumableHandleTaskCompletion(NSURLSessionTask *task, NSError *error) {
    @try {
        if (!task) return NO;
        NSURL *url = task.originalRequest.URL ?: task.currentRequest.URL;
        BOOL needsAudioURL = [url isEqual:UYTResumableUnresolvedAudioURL()];
        BOOL invalidURL = UYTRDIsInvalidURLError(error);
        BOOL media = UYTRDIsMediaURL(url) || UYTRDStagedPath(url) != nil;
        if (!media && !needsAudioURL && !invalidURL) return NO;
        id item = UYTResumableTrackedItem(task);
        if (!media && (!item || !(UYTPipelineItemIsAudioLeg(item) || UYTIsAudioOnly([item valueForKey:@"videoID"])))) {
            return NO;
        }
        NSInteger st = [task.response isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)task.response).statusCode : 0;

        if (!error && st < 400) {
            if (st >= 200) {
                // AF already moved the finished file into place before this
                // callback, so the cached copy is no longer needed.
                NSString *key = UYTRDKeyForURL(url);
                if (key && !UYTRDIsBusy(key)) UYTRDRemoveEntry(key);
                if (item) {
                    objc_setAssociatedObject(item, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(item, kUYTRDHealCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            return NO;
        }
        if (error && [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
            return NO;   // user pause / cancel
        }
        if (!item || UYTRDItemStopped(item)) return NO;
        if (error && [error.domain isEqualToString:kUYTRDErrorDomain] && error.code == UYTRDErrorDisk) {
            return NO;   // storage full: another source cannot help, let uYou say so
        }
        if (!needsAudioURL && error && UYTRDIsTransient(error)) {
            UYTDebugWarn(@"[UYTResumable] task for %@ died (%@ %ld) - hiding it from uYou and restarting",
                         item, error.domain, (long)error.code);
            UYTRDScheduleItemRestart(item, 0);
            return YES;
        }
        NSString *why = error ? [NSString stringWithFormat:@"%@ %ld: %@", error.domain, (long)error.code,
                                 error.localizedDescription ?: @""]
                              : [NSString stringWithFormat:@"HTTP %ld", (long)st];
        return UYTRDStartHeal(item, task, url, why);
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
                if (task) continue;
                id remote = [item valueForKey:@"remoteURL"];
                if (![remote isKindOfClass:[NSURL class]]) continue;
                NSString *key = UYTRDKeyForURL((NSURL *)remote);
                NSDictionary *j = key ? UYTRDReadJournal(key) : nil;
                if (!j || [j[@"complete"] boolValue]) continue;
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
            if (!key.length || UYTRDIsBusy(key)) continue;
            if ([name.pathExtension isEqualToString:@"json"]) {
                NSDictionary *j = UYTRDReadJournal(key);
                NSTimeInterval updated = [j[@"updated"] doubleValue];
                BOOL complete = [j[@"complete"] boolValue];
                if (!j || (complete && now - updated > 24 * 3600) || (!complete && now - updated > 21 * 24 * 3600)) {
                    UYTRDRemoveEntry(key);
                }
            } else if ([name.pathExtension isEqualToString:@"part"]) {
                if ([fm fileExistsAtPath:UYTRDJournalPath(key)]) continue;
                NSDate *mod = [[fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:name] error:nil] fileModificationDate];
                if (!mod || now - mod.timeIntervalSince1970 > 3600) {
                    [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
                }
            }
        }
    }
}

#pragma mark - Hooks

@interface DownloadItem : NSObject
- (void)createDownloadTask;
- (void)resumeDownloadTask;
- (void)cancelDownloadTask;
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

%hook AFURLSessionManager
- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
                                             progress:(void (^)(NSProgress *))progress
                                          destination:(NSURL *(^)(NSURL *, NSURLResponse *))destination
                                    completionHandler:(void (^)(NSURLResponse *, NSURL *, NSError *))completion {
    NSURL *local = gUYTRDProtocolInstalled ? UYTRDStagedTransportURL(request.URL) : nil;
    NSString *ua = UYTRDIsMediaURL(request.URL) ? UYTPipelineUserAgentForMediaURL(request.URL) : nil;
    if (local || ua.length) {
        NSMutableURLRequest *download = [request mutableCopy];
        if (local) download.URL = local;
        if (ua.length) [download setValue:ua forHTTPHeaderField:@"User-Agent"];
        request = download;
    }
    return %orig(request, progress, destination, completion);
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
%hook DownloadItem
- (void)resumeDownloadTask {
    @try {
        NSURL *remote = [self valueForKey:@"remoteURL"];
        NSString *vid = [self valueForKey:@"videoID"];
        NSURL *url = [remote isKindOfClass:[NSURL class]] ? remote : nil;
        UYTResumableRegisterDownloadURL([vid isKindOfClass:[NSString class]] ? vid : nil, url);
        NSURLSessionTask *task = [self valueForKey:@"downloadTask"];
        BOOL isAudio = UYTPipelineItemIsAudioLeg(self) || UYTIsAudioOnly(vid);
        BOOL needsAudioURL = isAudio && (!UYTResumableCanLoadURL(url) || UYTRDIsInvalidURLError(task.error));
        BOOL journaled = gUYTRDProtocolInstalled && (UYTRDKeyForURL(url) || UYTRDStagedTransportURL(url));
        if (needsAudioURL || journaled) {
            // Start a fresh request if native resume data refers to an
            // invalid URL or belongs to the old background session.
            if (!task || task.state == NSURLSessionTaskStateCompleted || task.state == NSURLSessionTaskStateCanceling) {
                if (needsAudioURL && [objc_getAssociatedObject(self, kUYTRDHealCountKey) unsignedIntegerValue] >= kUYTRDMaxHeals) {
                    objc_setAssociatedObject(self, kUYTRDHealCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    @synchronized (self) { [UYTPipelineExcludedSourcesForItem(self) removeAllObjects]; }
                }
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
            objc_setAssociatedObject(pending, kUYTRDRetryCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
