
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "DownloadPipeline.h"
#import "UYTFileSize.h"
#import "UYTResumableDownloads.h"
#import "UYTMediaKit.h"
#import "UYTSABR.h"
#import "UYTRDPlan.h"
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <sys/utsname.h>

@interface DownloadsManager : NSObject
+ (instancetype)sharedInstance;
@end

@interface AFHTTPSessionManager : NSObject
- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
                                             progress:(void (^)(NSProgress *progress))progressPtr
                                          destination:(NSURL *(^)(NSURL *targetPath, NSURLResponse *response))destination
                                    completionHandler:(void (^)(NSURLResponse *response, NSURL *filePath, NSError *error))completionHandler;
@end

@interface DownloadItem : NSObject
@property (nonatomic, strong) NSString *videoID;
@property (nonatomic, strong) NSString *filePath;
@property (nonatomic, strong) NSString *cachedPath;
@property (nonatomic, strong) NSString *downloadIdentifier;
@property (nonatomic, strong) NSURL *remoteURL;
@end

static NSString * const UYTInnertubeURL = @"https://www.youtube.com/youtubei/v1/player?key=AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc";
static NSString * const UYTFallbackAppVersion = @"20.10.4"; // never reuse as an ANDROID clientVersion (HTTP 400 -> -1002, #1010)

static NSString *UYTAppVersion(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (!v.length) v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
        cached = v.length ? v : UYTFallbackAppVersion;
    });
    return cached;
}

static NSString *UYTIOSVersion(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cached = [[UIDevice currentDevice] systemVersion] ?: @"0.0";
    });
    return cached;
}

// Innertube's IOS client expects the hardware identifier ("iPhone16,2"), as
// the real app sends it; -[UIDevice model] only says "iPhone".
static NSString *UYTIOSModel(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct utsname info;
        NSString *machine = nil;
        if (uname(&info) == 0) machine = [NSString stringWithCString:info.machine encoding:NSUTF8StringEncoding];
        if (![machine hasPrefix:@"iPhone"] && ![machine hasPrefix:@"iPad"] && ![machine hasPrefix:@"iPod"]) machine = nil;
        cached = machine.length ? machine : @"iPhone16,2";
    });
    return cached;
}

#import "UYTLog.h"
#import "YTSigDecipher.h"

@implementation UYTStreamFormat
// The rank caches use -1 as "not computed yet". NSObject zero-fills ivars, so
// without this every format read back a cached rank of 0 and ranking silently
// degraded to "highest bitrate wins" (picking VP9/AV1 webm over mp4/avc1).
- (instancetype)init {
    if ((self = [super init])) {
        _containerRank = -1;
        _codecRank = -1;
    }
    return self;
}
@end

// hasVideo/hasAudio come from WHICH LIST the format arrived in, not a
// qualityLabel probe (raw adaptiveFormats have none - the old test misflagged
// video-only formats, so the audio slot could get the whole video).
static UYTStreamFormat *UYTStreamFormatFromDict(NSDictionary *f, NSString *url, BOOL fromMuxedList) {
    UYTStreamFormat *sf = [[UYTStreamFormat alloc] init];
    sf.url = url;
    sf.itag = [f[@"itag"] integerValue];
    sf.mimeType = f[@"mimeType"];
    sf.bitrate = [f[@"bitrate"] longLongValue];
    sf.qualityLabel = f[@"qualityLabel"];
    // Videos with auto-dubbed languages list one audio stream per language, all
    // with the same itag/bitrate. Without this the first one (often a dub) wins.
    NSString *xtags = @"";
    NSURLComponents *urlParts = [NSURLComponents componentsWithString:url ?: @""];
    for (NSURLQueryItem *q in urlParts.queryItems ?: @[]) {
        if ([q.name isEqualToString:@"xtags"]) { xtags = q.value ?: @""; break; }
    }
    NSDictionary *track = [f[@"audioTrack"] isKindOfClass:[NSDictionary class]] ? f[@"audioTrack"] : nil;
    BOOL isDefault = [track[@"audioIsDefault"] boolValue];
    BOOL isDubbed = [track[@"isAutoDubbed"] boolValue] || [xtags containsString:@"acont=dubbed"];
    sf.isOriginalAudio = !isDubbed && (isDefault || !track || [xtags containsString:@"acont=original"]);
    sf.isDRCAudio = [xtags containsString:@"drc=1"];
    NSString *m = (sf.mimeType ?: @"").lowercaseString;
    if (fromMuxedList) {
        sf.hasVideo = YES;
        sf.hasAudio = YES;
    } else if ([m hasPrefix:@"audio/"]) {
        sf.hasVideo = NO;
        sf.hasAudio = YES;
    } else {
        sf.hasVideo = YES;
        sf.hasAudio = NO;
    }
    return sf;
}

static NSInteger UYTFormatContainerRank(UYTStreamFormat *f);
static NSInteger UYTFormatCodecRank(UYTStreamFormat *f);
static BOOL UYTFormatIsBetter(UYTStreamFormat *candidate, UYTStreamFormat *current);
static NSString *UYTFormatDesc(UYTStreamFormat *f);
static void UYTResolvedEntrySet(NSString *vid, NSString *key, id value);

@implementation UYTDownloadPipeline

// ============================================================================
// Innertube client table
// ============================================================================
// One record per client keeps clientName + clientVersion + User-Agent a
// self-consistent triple (a mismatched triple answers HTTP 400).

static NSArray<NSDictionary *> *UYTClientProfiles(void) {
    static NSArray *profiles = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *iosVersion = UYTAppVersion();
        NSString *iosUA = [NSString stringWithFormat:
            @"com.google.ios.youtube/%@ (%@; U; CPU iPhone OS %@ like Mac OS X; en_US)",
            iosVersion, UYTIOSModel(),
            [UYTIOSVersion() stringByReplacingOccurrencesOfString:@"." withString:@"_"]];

        // Ordered best -> worst. Rotation walks this list in this order.
        // Re-checked 2026-12-08 against live innertube + googlevideo (probe of
        // TOaMI-MCFOQ and others): the running app's own IOS identity
        // (21.49.x) now answers with SABR-only / ciphered formats, ANDROID
        // 19.09.39 answers HTTP 400 and ANDROID_TESTSUITE is UNPLAYABLE.
        NSArray *rows = @[
            // 0 - pinned iOS release that still gets direct, downloadable
            //     URLs for audio and video (same profile yt-dlp uses).
            @{@"name": @"IOS", @"version": @"20.10.4",
              @"ua": @"com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
              @"make": @"Apple", @"model": @"iPhone16,2",
              @"osName": @"iPhone", @"osVersion": @"18.3.2.22D82"},

            // 1 - Android release with direct URLs (newer ones are SABR-only
            //     apart from itag 18).
            @{@"name": @"ANDROID", @"version": @"20.10.38",
              @"ua": @"com.google.android.youtube/20.10.38 (Linux; U; Android 15; SM-S928B Build/BP1A.250305.009; en_US)",
              @"make": @"samsung", @"model": @"SM-S928B",
              @"osName": @"Android", @"osVersion": @"15"},

            // 2 - the running app's own identity: still useful when YouTube
            //     hands it direct URLs, but no longer first.
            @{@"name": @"IOS", @"version": iosVersion, @"ua": iosUA,
              @"make": @"Apple", @"model": UYTIOSModel(),
              @"osName": @"iPhone", @"osVersion": UYTIOSVersion()},

            // 3 - Android VR has its own format ladder (may hit the bot check
            //     on flagged IPs).
            @{@"name": @"ANDROID_VR", @"version": @"1.62.27",
              @"ua": @"com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
              @"make": @"Oculus", @"model": @"Quest 3",
              @"osName": @"Android", @"osVersion": @"12L"},

            // 4 - TV embedded player (ciphered; needs the signature decoder).
            @{@"name": @"TVHTML5_SIMPLY_EMBEDDED_PLAYER", @"version": @"2.0",
              @"ua": @"Mozilla/5.0 (PlayStation; PlayStation 4/12.00) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Safari/605.1.15",
              @"make": @"Sony", @"model": @"PlayStation 4",
              @"osName": @"PlayStation", @"osVersion": @"12.00"},

            // 5 - mobile web. Most likely to need a PO token, hence last.
            @{@"name": @"MWEB", @"version": @"2.20250311.03.00",
              @"ua": [NSString stringWithFormat:
                  @"Mozilla/5.0 (iPhone; CPU iPhone OS %@ like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                  [UYTIOSVersion() stringByReplacingOccurrencesOfString:@"." withString:@"_"]],
              @"make": @"Apple", @"model": @"iPhone",
              @"osName": @"iPhone", @"osVersion": UYTIOSVersion()},

            // This release serves itag 18 on videos where the older Android
            // client only returns adaptive URLs. Use it for the muxed fallback.
            @{@"name": @"ANDROID", @"version": @"20.45.36",
              @"ua": @"com.google.android.youtube/20.45.36 (Linux; U; Android 15; SM-S928B Build/BP1A.250305.009; en_US)",
              @"make": @"samsung", @"model": @"SM-S928B",
              @"osName": @"Android", @"osVersion": @"15", @"muxedOnly": @YES},
        ];

        NSMutableArray *built = [NSMutableArray arrayWithCapacity:rows.count];
        for (NSDictionary *r in rows) {
            [built addObject:@{
                @"name": r[@"name"],
                @"version": r[@"version"],
                @"userAgent": r[@"ua"],
                @"muxedOnly": r[@"muxedOnly"] ?: @NO,
                @"context": @{
                    @"context": @{@"client": @{
                        @"clientName": r[@"name"],
                        @"clientVersion": r[@"version"],
                        @"deviceMake": r[@"make"],
                        @"deviceModel": r[@"model"],
                        @"osName": r[@"osName"],
                        @"osVersion": r[@"osVersion"],
                        @"hl": @"en",
                        @"timeZone": @"UTC",
                        @"utcOffsetMinutes": @0
                    }},
                    @"contentCheckOk": @YES,
                    @"racyCheckOk": @YES
                }
            }];
        }
        profiles = built;
    });
    return profiles;
}

// ============================================================================
// Per-client health
// ============================================================================
// A 400/403 kills a client for a while; remember and skip it so retries rotate
// onto a working client instead of re-paying the same doomed round-trip.

static const NSTimeInterval UYTClientCooldown = 120.0;

static NSMutableDictionary<NSNumber *, NSNumber *> *UYTClientStrikes; // idx -> strikes
static NSMutableDictionary<NSNumber *, NSDate *> *UYTClientRetryAfter; // idx -> date
static NSObject *UYTClientHealthLock;
static int UYTLastGoodClient = 0;

static void UYTEnsureClientHealth(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UYTClientStrikes = [NSMutableDictionary dictionary];
        UYTClientRetryAfter = [NSMutableDictionary dictionary];
        UYTClientHealthLock = [NSObject new];
    });
}

static void UYTPenalizeClient(int idx, NSInteger weight) {
    UYTEnsureClientHealth();
    @synchronized(UYTClientHealthLock) {
        NSNumber *k = @(idx);
        NSInteger strikes = UYTClientStrikes[k].integerValue + weight;
        UYTClientStrikes[k] = @(strikes);
        // Exponential backoff, capped at 4 strikes: a transient blip recovers
        // in ~2 min, a client YouTube retired is only re-probed every ~16 min.
        NSInteger shift = strikes - 1;
        if (shift < 0) shift = 0;
        if (shift > 3) shift = 3;
        UYTClientRetryAfter[k] = [NSDate dateWithTimeIntervalSinceNow:UYTClientCooldown * (1 << shift)];
    }
}

static void UYTRewardClient(int idx) {
    UYTEnsureClientHealth();
    @synchronized(UYTClientHealthLock) {
        [UYTClientStrikes removeObjectForKey:@(idx)];
        [UYTClientRetryAfter removeObjectForKey:@(idx)];
        UYTLastGoodClient = idx;
    }
}

static int UYTLastGoodClientIndex(void) {
    UYTEnsureClientHealth();
    @synchronized(UYTClientHealthLock) {
        return UYTLastGoodClient;
    }
}

static BOOL UYTClientInCooldown(int idx) {
    UYTEnsureClientHealth();
    @synchronized(UYTClientHealthLock) {
        NSNumber *k = @(idx);
        NSDate *retry = UYTClientRetryAfter[k];
        if (!retry) return NO;
        if ([retry timeIntervalSinceNow] <= 0) {
            // Cooldown expired: forget the strikes so a recovered client
            // starts from a clean slate.
            [UYTClientRetryAfter removeObjectForKey:k];
            [UYTClientStrikes removeObjectForKey:k];
            return NO;
        }
        return YES;
    }
}

// Rotation order: the client that worked last goes first, then every client
// that is not in cooldown, then - only when nothing else is left - the ones
// still cooling down. Degraded clients are kept, just pushed to the back.
static NSArray<NSNumber *> *UYTClientOrder(BOOL muxed) {
    NSArray<NSDictionary *> *profiles = UYTClientProfiles();
    NSInteger count = (NSInteger)profiles.count;
    NSMutableArray<NSNumber *> *ready = [NSMutableArray array];
    NSMutableArray<NSNumber *> *cooling = [NSMutableArray array];

    int lastGood = UYTLastGoodClientIndex();
    // A last-good client that has since been penalised goes to the cooling
    // list like any other, instead of being retried first forever.
    BOOL lastGoodUsable = lastGood >= 0 && lastGood < count && !UYTClientInCooldown(lastGood) &&
                          ![profiles[lastGood][@"muxedOnly"] boolValue];
    if (lastGoodUsable) [ready addObject:@(lastGood)];
    for (NSInteger i = 0; i < count; i++) {
        if ([profiles[i][@"muxedOnly"] boolValue]) {
            if (muxed) [ready insertObject:@(i) atIndex:0];
            continue;
        }
        if (lastGoodUsable && i == lastGood) continue;
        if (UYTClientInCooldown((int)i)) [cooling addObject:@(i)];
        else [ready addObject:@(i)];
    }
    [ready addObjectsFromArray:cooling];
    return ready;
}

+ (NSDictionary *)clientProfileForIndex:(int)idx {
    NSArray *profiles = UYTClientProfiles();
    return profiles[idx >= 0 && idx < (int)profiles.count ? idx : 0];
}

+ (NSDictionary *)clientContextForIndex:(int)idx {
    return [self clientProfileForIndex:idx][@"context"];
}

+ (NSString *)userAgentForClientIndex:(int)idx {
    return [self clientProfileForIndex:idx][@"userAgent"];
}

+ (NSString *)clientNameForIndex:(int)idx {
    NSString *n = [self clientProfileForIndex:idx][@"name"];
    return n.length ? n : @"?";
}

// Innertube reports *why* it refused in the body; surface it for the log.
+ (NSString *)hintFromResponseData:(NSData *)data {
    if (!data.length) return @"empty body";
    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) return @"unparseable body";
        id play = ((NSDictionary *)json)[@"playabilityStatus"];
        if ([play isKindOfClass:[NSDictionary class]]) {
            NSString *status = ((NSDictionary *)play)[@"status"];
            NSString *reason = ((NSDictionary *)play)[@"reason"];
            if (status.length) return reason.length
                ? [NSString stringWithFormat:@"%@ (%@)", status, reason] : status;
        }
        id errors = nil;
        id top = ((NSDictionary *)json)[@"error"];
        if ([top isKindOfClass:[NSDictionary class]]) errors = ((NSDictionary *)top)[@"errors"];
        if ([errors isKindOfClass:[NSArray class]] && ((NSArray *)errors).count) {
            id msg = ((NSDictionary *)((NSArray *)errors).firstObject)[@"message"];
            if ([msg isKindOfClass:[NSString class]]) return msg;
        }
        return @"no streamingData";
    } @catch (NSException *e) {
        return @"unparseable body";
    }
}

+ (void)tryClient:(int)idx
          onVideo:(NSString *)videoID
         progress:(void (^)(double frac, unsigned long long bytes))progress
       completion:(void (^)(NSArray<UYTStreamFormat *> *formats, NSError *error))completion {
    NSString *clientName = [self clientNameForIndex:idx];
    NSMutableDictionary *body = [[self clientContextForIndex:idx] mutableCopy];
    body[@"videoId"] = videoID;
    body[@"playbackContext"] = @{@"contentPlaybackContext": @{@"html5Preference": @"HTML5_PREF_WANTS"}};

    NSURL *url = [NSURL URLWithString:UYTInnertubeURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                      cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[self userAgentForClientIndex:idx] forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    if (progress) progress(0.0, 0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]]
                ? (NSInteger)((NSHTTPURLResponse *)resp).statusCode : 200;

            if (err || !data) {
                UYTPenalizeClient(idx, 1);
                UYTDebugErr(@"fetch %@ (client %d) network error for %@: %@", clientName, idx, videoID,
                            err.localizedDescription ?: @"empty response");
                completion(@[], err ?: [NSError errorWithDomain:@"UYTDownload" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"empty response"}]);
                return;
            }

            // 400/403 = Innertube refused the client triple: penalise hard.
            if (status == 400 || status == 401 || status == 403) {
                UYTPenalizeClient(idx, 2);
                UYTDebugErr(@"fetch %@ (client %d) REJECTED HTTP %ld for %@: %@", clientName, idx,
                            (long)status, videoID, [self hintFromResponseData:data]);
                completion(@[], [NSError errorWithDomain:@"UYTDownload" code:-1002 userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Innertube rejected %@ (HTTP %ld)", clientName, (long)status],
                    @"UYTHTTPStatus": @(status),
                    @"UYTClientName": clientName
                }]);
                return;
            }

            if (status >= 500) {
                // Server-side: penalise softly, these often recover on their own.
                UYTPenalizeClient(idx, 1);
                UYTDebugErr(@"fetch %@ (client %d) server error HTTP %ld for %@", clientName, idx,
                            (long)status, videoID);
                completion(@[], [NSError errorWithDomain:@"UYTDownload" code:-1 userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Innertube HTTP %ld", (long)status],
                    @"UYTHTTPStatus": @(status),
                    @"UYTClientName": clientName
                }]);
                return;
            }
            NSMutableArray *out = [NSMutableArray array];
            NSMutableArray<NSDictionary *> *ciphered = [NSMutableArray array];
            NSMutableArray<NSNumber *> *cipheredIsMuxed = [NSMutableArray array];
            id jsonObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSDictionary *json = [jsonObj isKindOfClass:[NSDictionary class]] ? jsonObj : nil;
            id streamingData = json[@"streamingData"];
            if ([streamingData isKindOfClass:[NSDictionary class]]) {
                id streams = ((NSDictionary *)streamingData)[@"adaptiveFormats"];
                id muxed = ((NSDictionary *)streamingData)[@"formats"];
                NSArray *lists[2] = {
                    [streams isKindOfClass:[NSArray class]] ? streams : @[],
                    [muxed isKindOfClass:[NSArray class]] ? muxed : @[]
                };
                BOOL muxedOnly = [[self clientProfileForIndex:idx][@"muxedOnly"] boolValue];
                for (int li = muxedOnly ? 1 : 0; li < 2; li++) {
                    for (NSDictionary *f in lists[li]) {
                        if (![f isKindOfClass:[NSDictionary class]]) continue;
                        NSString *u = f[@"url"];
                        if ([u isKindOfClass:[NSString class]] && u.length) {
                            [out addObject:UYTStreamFormatFromDict(f, u, li == 1)];
                            continue;
                        }
                        if (muxedOnly) continue;
                        NSString *cipher = f[@"signatureCipher"] ?: f[@"cipher"];
                        if ([cipher isKindOfClass:[NSString class]] && cipher.length) {
                            [ciphered addObject:f];
                            [cipheredIsMuxed addObject:@(li == 1)];
                        }
                    }
                }
            }
            if (!out.count && !ciphered.count) {
                // A 200 with no streamingData is a dead client too; rotate it.
                UYTPenalizeClient(idx, 1);
                UYTDebugErr(@"fetch %@ (client %d) no usable URLs for %@: %@", clientName, idx, videoID,
                            [self hintFromResponseData:data]);
                completion(@[], [NSError errorWithDomain:@"UYTDownload" code:-1002 userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@ returned no playable formats", clientName],
                    @"UYTHTTPStatus": @(status),
                    @"UYTClientName": clientName
                }]);
                return;
            }
            if (!ciphered.count) {
                UYTDebugInfo(@"fetch %@ (client %d) OK: %lu formats for %@", clientName, idx,
                             (unsigned long)out.count, videoID);
                completion(out, nil);
                return;
            }
            UYTDebugInfo(@"[UYTPipeline] client %d (%@): %lu direct + %lu ciphered for %@", idx,
                         clientName, (unsigned long)out.count, (unsigned long)ciphered.count, videoID);
            [UYTSigDecipher playerContextForVideoID:videoID completion:^(UYTPlayerJSContext *player, NSError *sigErr) {
                if (!player) {
                    UYTDebugErr(@"[UYTPipeline] decipher unavailable for %@ (%@)", videoID,
                                sigErr.localizedDescription ?: @"no player context");
                    // A client whose formats are ALL ciphered/SABR is useless to
                    // us while the decoder cannot handle the current player.js:
                    // cool it down so the rotation stops paying for it first.
                    if (!out.count) UYTPenalizeClient(idx, 2);
                    if (out.count) {
                        completion(out, nil);
                    } else {
                        completion(@[], sigErr ?: [NSError errorWithDomain:@"UYTDownload" code:-1002 userInfo:@{
                            NSLocalizedDescriptionKey: @"signature decipher unavailable",
                            @"UYTClientName": clientName
                        }]);
                    }
                    return;
                }
                NSUInteger deciphered = 0;
                for (NSUInteger ci = 0; ci < ciphered.count; ci++) {
                    NSDictionary *f = ciphered[ci];
                    BOOL isMuxed = ci < cipheredIsMuxed.count ? [cipheredIsMuxed[ci] boolValue] : NO;
                    NSString *cipher = f[@"signatureCipher"] ?: f[@"cipher"];
                    NSString *resolved = [UYTSigDecipher resolveURLFromSignatureCipher:cipher usingPlayer:player];
                    if (!resolved.length) continue;
                    [out addObject:UYTStreamFormatFromDict(f, resolved, isMuxed)];
                    deciphered++;
                }
                UYTDebugInfo(@"[UYTPipeline] deciphered %lu/%lu ciphered for %@", (unsigned long)deciphered,
                             (unsigned long)ciphered.count, videoID);
                if (out.count) {
                    UYTDebugInfo(@"fetch client %d OK: %lu formats for %@", idx, (unsigned long)out.count, videoID);
                    completion(out, nil);
                } else {
                    completion(@[], [NSError errorWithDomain:@"UYTDownload" code:-1002 userInfo:@{NSLocalizedDescriptionKey: @"all formats undecipherable"}]);
                }
            }];
        }];
    [task resume];
}

// order is snapshotted per download: each client is tried at most once.
+ (void)attempt:(NSUInteger)n
          order:(NSArray<NSNumber *> *)order
        onVideo:(NSString *)videoID
       progress:(void (^)(double frac, unsigned long long bytes))progress
     completion:(void (^)(NSArray<UYTStreamFormat *> *formats, NSError *error))completion
     lastError:(NSError *)lastError {
    if (n >= order.count) {
        NSString *tried = [order componentsJoinedByString:@", "];
        UYTDebugErr(@"all %lu clients failed for %@ (tried indices: %@; last: %@)",
                    (unsigned long)order.count, videoID, tried,
                    lastError.localizedDescription ?: @"no formats");
        completion(@[], lastError ?: [NSError errorWithDomain:@"UYTDownload" code:-1 userInfo:@{
            NSLocalizedDescriptionKey: @"no client produced formats"
        }]);
        return;
    }
    int idx = order[n].intValue;
    [self tryClient:idx onVideo:videoID progress:progress completion:^(NSArray<UYTStreamFormat *> *formats, NSError *error) {
        if (formats.count) {
            // This client works: clear its strikes so the next download starts
            // from it first and the cooldown budget is released.
            UYTRewardClient(idx);
            UYTDebugInfo(@"[UYTPipeline] %@ (client %d) served %@ with %lu formats",
                         [self clientNameForIndex:idx], idx, videoID, (unsigned long)formats.count);
            completion(formats, nil);
        } else {
            [self attempt:(n + 1) order:order onVideo:videoID progress:progress
                completion:completion lastError:error ?: lastError];
        }
    }];
}

+ (void)fetchFormatsForVideoID:(NSString *)videoID
                     isShorts:(BOOL)isShorts
                     progress:(void (^)(double frac, unsigned long long bytes))progress
                   completion:(void (^)(NSArray<UYTStreamFormat *> *, NSError *))completion {
    (void)isShorts;
    // Order is recomputed per call, so a retry lands on a different client.
    NSArray<NSNumber *> *order = UYTClientOrder(NO);
    UYTDebugInfo(@"[UYTPipeline] resolving %@ via clients: %@", videoID,
                 [order componentsJoinedByString:@", "]);
    [self attempt:0 order:order onVideo:videoID progress:progress completion:completion lastError:nil];
}

+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<UYTStreamFormat *> *, NSError *))completion {
    [self fetchFormatsForVideoID:videoID isShorts:NO progress:nil completion:completion];
}

+ (UYTStreamFormat *)bestMuxedFormat:(NSArray<UYTStreamFormat *> *)formats {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *f in formats)
        if (f.hasVideo && f.hasAudio && UYTFormatIsBetter(f, best)) best = f;
    return best;
}

+ (UYTStreamFormat *)bestAudioFormat:(NSArray<UYTStreamFormat *> *)formats {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *f in formats)
        if (f.hasAudio && !f.hasVideo && UYTFormatIsBetter(f, best)) best = f;
    return best;
}

+ (UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> *)formats {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *f in formats)
        if (f.hasVideo && !f.hasAudio && UYTFormatIsBetter(f, best)) best = f;
    return best;
}

// #973: preferred quality may include an FPS suffix that YouTube omits from
// qualityLabel (for example 1440p60 requested on a 1440p50-only video).
static NSString *UYTRequestedResolution(NSString *qualityLabel) {
    if (!qualityLabel.length) return nil;
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"([0-9]{3,4})p"
                                                          options:NSRegularExpressionCaseInsensitive
                                                            error:nil];
    });
    NSTextCheckingResult *match = [regex firstMatchInString:qualityLabel
                                                    options:0
                                                      range:NSMakeRange(0, qualityLabel.length)];
    if (!match || match.numberOfRanges < 2) return nil;
    return [qualityLabel substringWithRange:[match rangeAtIndex:1]];
}

+ (UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> *)formats
                       qualityLabel:(NSString *)qualityLabel {
    if (!qualityLabel.length) return [self bestVideoFormat:formats];
    UYTStreamFormat *exact = nil;
    UYTStreamFormat *sameResolution = nil;
    NSString *wantedResolution = UYTRequestedResolution(qualityLabel);
    for (UYTStreamFormat *f in formats) {
        if (!f.hasVideo || f.hasAudio) continue;
        NSString *ql = f.qualityLabel.length ? f.qualityLabel
            : [NSString stringWithFormat:@"%ldp", (long)f.itag];
        if ([ql isEqualToString:qualityLabel]) {
            if (UYTFormatIsBetter(f, exact)) exact = f;
        }
        NSString *candidateResolution = UYTRequestedResolution(ql);
        if (wantedResolution.length && [candidateResolution isEqualToString:wantedResolution] &&
            UYTFormatIsBetter(f, sameResolution)) {
            sameResolution = f;
        }
    }
    return exact ?: sameResolution ?: [self bestVideoFormat:formats];
}

// mp4 (avc1+mp4a) is stream-copyable; webm forces a transcode that kept
// failing with ffmpeg rc=1, so rank mp4/avc1 first and fall back to webm.
static NSInteger UYTFormatContainerRank(UYTStreamFormat *f) {
     if (f.containerRank >= 0) return f.containerRank;
     NSString *m = f.mimeType.lowercaseString ?: @"";
     NSInteger r = 3;
     if ([m hasPrefix:@"video/mp4"] || [m hasPrefix:@"audio/mp4"]) r = 0;
     else if ([m hasPrefix:@"audio/"]) r = 1;
     else if ([m hasPrefix:@"video/webm"] || [m hasPrefix:@"audio/webm"]) r = 2;
     f.containerRank = r;
     return r;
 }

 static NSInteger UYTFormatCodecRank(UYTStreamFormat *f) {
     if (f.codecRank >= 0) return f.codecRank;
     NSString *m = f.mimeType.lowercaseString ?: @"";
     NSInteger r = 2;
     if (f.hasVideo) {
         if ([m containsString:@"avc1"]) r = 0;
         else if ([m containsString:@"hev1"] || [m containsString:@"hvc1"]) r = 1;
         else if ([m containsString:@"av01"]) r = 2;
         else if ([m containsString:@"vp9"] || [m containsString:@"vp09"]) r = 3;
         else r = 4;
     } else if ([m containsString:@"mp4a"]) r = 0;
     else if ([m containsString:@"opus"]) r = 1;
     else r = 2;
     f.codecRank = r;
     return r;
 }

 static BOOL UYTFormatIsBetter(UYTStreamFormat *candidate, UYTStreamFormat *current) {
    if (!current) return YES;
    // Downloads must pick the original-language track, not an auto-dub, and
    // prefer the untouched mix over the loudness-compressed (DRC) variant.
    if (candidate.hasAudio && !candidate.hasVideo && current.hasAudio && !current.hasVideo) {
        if (candidate.isOriginalAudio != current.isOriginalAudio) return candidate.isOriginalAudio;
        if (candidate.isDRCAudio != current.isDRCAudio) return !candidate.isDRCAudio;
    }
    NSInteger cc = UYTFormatContainerRank(candidate), cu = UYTFormatContainerRank(current);
    if (cc != cu) return cc < cu;
    NSInteger kc = UYTFormatCodecRank(candidate), ku = UYTFormatCodecRank(current);
    if (kc != ku) return kc < ku;
    return candidate.bitrate > current.bitrate;
}

static NSString *UYTFormatDesc(UYTStreamFormat *f) {
    if (!f) return @"nil";
    return [NSString stringWithFormat:@"itag=%ld %@ %@ %lldkbps orig=%d drc=%d", (long)f.itag,
            f.qualityLabel.length ? f.qualityLabel : @"-", f.mimeType ?: @"-", f.bitrate / 1000,
            f.isOriginalAudio, f.isDRCAudio];
}

@end

#pragma mark - Media-server feedback (client rotation driven by real downloads)

NSString *UYTPipelineClientNameForMediaURL(NSURL *mediaURL) {
    if (!mediaURL) return nil;
    NSURLComponents *comps = [NSURLComponents componentsWithURL:mediaURL resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *q in comps.queryItems ?: @[]) {
        if ([q.name isEqualToString:@"c"] && q.value.length) return q.value;
    }
    return nil;
}

static NSArray<NSNumber *> *UYTClientIndicesForMediaURL(NSURL *url) {
    NSMutableArray<NSNumber *> *exact = [NSMutableArray array];
    NSMutableArray<NSNumber *> *byName = [NSMutableArray array];
    NSString *c = UYTPipelineClientNameForMediaURL(url);
    if (!c.length) return exact;
    NSString *cver = nil;
    NSString *itag = nil;
    NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *q in comps.queryItems ?: @[]) {
        if ([q.name isEqualToString:@"cver"]) cver = q.value;
        if ([q.name isEqualToString:@"itag"]) itag = q.value;
    }
    NSArray<NSDictionary *> *profiles = UYTClientProfiles();
    for (NSUInteger i = 0; i < profiles.count; i++) {
        if (![profiles[i][@"name"] isEqualToString:c]) continue;
        [byName addObject:@(i)];
        if (cver.length && [profiles[i][@"version"] isEqualToString:cver]) [exact addObject:@(i)];
        else if (!cver.length && [itag isEqualToString:@"18"] && [profiles[i][@"muxedOnly"] boolValue]) {
            [exact addObject:@(i)];
        }
    }
    return exact.count ? exact : byName;
}

void UYTPipelineReportMediaStatus(NSURL *mediaURL, NSInteger httpStatus) {
    @try {
        NSArray<NSNumber *> *idxs = UYTClientIndicesForMediaURL(mediaURL);
        if (!idxs.count) return;
        if (httpStatus == 401 || httpStatus == 403 || httpStatus == 410) {
            UYTEnsureClientHealth();
            for (NSNumber *i in idxs) {
                UYTPenalizeClient(i.intValue, 2);
                @synchronized(UYTClientHealthLock) {
                    if (UYTLastGoodClient == i.intValue) UYTLastGoodClient = -1;
                }
            }
            UYTDebugWarn(@"[UYTPipeline] media server refused %@ links (HTTP %ld) - next resolve rotates to another client",
                         UYTPipelineClientNameForMediaURL(mediaURL), (long)httpStatus);
        } else if (httpStatus == 200 || httpStatus == 206) {
            UYTRewardClient(idxs.firstObject.intValue);
        }
    } @catch (NSException *e) {}
}

NSString *UYTPipelineUserAgentForMediaURL(NSURL *mediaURL) {
    @try {
        NSArray<NSNumber *> *idxs = UYTClientIndicesForMediaURL(mediaURL);
        if (!idxs.count) return nil;
        NSString *ua = UYTClientProfiles()[idxs.firstObject.unsignedIntegerValue][@"userAgent"];
        return ua.length ? ua : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

void UYTRefreshResolvedURLsForVideo(NSString *vid) {
    if (!vid.length) return;
    UYTDebugInfo(@"refreshing resolved URLs for %@ (client rotation)", vid);
    [UYTDownloadPipeline fetchFormatsForVideoID:vid isShorts:NO progress:nil completion:^(NSArray<UYTStreamFormat *> *formats, NSError *error) {
        @try {
            if (!formats.count) {
                UYTDebugErr(@"refresh: still no formats for %@ (%@)", vid, error.localizedDescription ?: @"none");
                return;
            }
            UYTStreamFormat *muxed = [UYTDownloadPipeline bestMuxedFormat:formats];
            UYTStreamFormat *audio = [UYTDownloadPipeline bestAudioFormat:formats];
            UYTStreamFormat *video = [UYTDownloadPipeline bestVideoFormat:formats];
            UYTDebugInfo(@"[UYTPipeline] refresh pick for %@: muxed=%@ audio=%@ video=%@", vid,
                         UYTFormatDesc(muxed), UYTFormatDesc(audio), UYTFormatDesc(video));
            if (UYTIsAudioOnly(vid)) {
                UYTStoreResolvedURLs(vid, nil, audio.url, nil);
            } else {
                UYTStoreResolvedURLs(vid, muxed.url, audio.url, video.url);
            }
            if (audio.mimeType.length) UYTResolvedEntrySet(vid, @"audioMime", audio.mimeType);
            UYTResolvedEntrySet(vid, @"formats", formats);   // per-leg selection picks from this
            UYTRegisterRemoteURLForVideoID(vid, video.url);
            UYTRegisterRemoteURLForVideoID(vid, audio.url);
            UYTRegisterRemoteURLForVideoID(vid, muxed.url);
            UYTDebugInfo(@"[UYTPipeline] refreshed resolved URLs for %@", vid);
        } @catch (NSException *e) {}
    }];
}

static NSMutableDictionary<NSString *, NSMutableDictionary *> *UYTResolvedStore;
static NSObject *UYTResolvedStoreLock;

static void UYTEnsureResolvedStoreLock(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UYTResolvedStore = [NSMutableDictionary dictionary];
        UYTResolvedStoreLock = [NSObject new];
    });
}

static NSDictionary *UYTResolvedEntrySnapshot(NSString *vid) {
    if (!vid.length) return nil;
    UYTEnsureResolvedStoreLock();
    @synchronized(UYTResolvedStoreLock) {
        return [UYTResolvedStore[vid] copy];
    }
}

static void UYTResolvedEntrySet(NSString *vid, NSString *key, id value) {
    if (!vid.length || !key.length) return;
    UYTEnsureResolvedStoreLock();
    @synchronized(UYTResolvedStoreLock) {
        NSMutableDictionary *entry = UYTResolvedStore[vid];
        if (!entry) {
            entry = [NSMutableDictionary dictionary];
            UYTResolvedStore[vid] = entry;
        }
        entry[key] = value ?: [NSNull null];
    }
}

static NSString *UYTStagedCanonicalPathFor(NSString *vid, NSString *ext) {
    @try {
        if (!vid.length || !ext.length) return nil;
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
        NSString *path = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"Downloaded/%@.%@", vid, ext]];
        return [[NSFileManager defaultManager] fileExistsAtPath:path] ? path : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

static NSString *UYTFileURLString(NSString *path) {
    return path.length ? [NSURL fileURLWithPath:path].absoluteString : nil;
}

void UYTStoreResolvedURLs(NSString *vid, NSString *muxedURL, NSString *audioURL, NSString *videoURL) {
    @try {
        UYTResolvedEntrySet(vid, @"muxed", muxedURL);
        UYTResolvedEntrySet(vid, @"audio", audioURL);
        UYTResolvedEntrySet(vid, @"video", videoURL);
    } @catch (NSException *e) {}
}

void UYTRegisterRemoteURLForVideoID(NSString *vid, NSString *url) {
    @try {
        if (vid.length && url.length) {
            UYTResolvedEntrySet(vid, @"remote", url);
        }
    } @catch (NSException *e) {}
}

NSString *UYTResolvedVideoURL(NSString *vid) {
    @try {
        if (!vid.length) return nil;
        NSString *staged = UYTStagedCanonicalPathFor(vid, @"mp4");
        if (staged.length) return UYTFileURLString(staged);
        NSDictionary *entry = UYTResolvedEntrySnapshot(vid);
        if (!entry) return nil;
        NSString *muxed = entry[@"muxed"];
        if ([muxed isKindOfClass:[NSString class]] && [muxed length]) return muxed;
        NSString *video = entry[@"video"];
        if ([video isKindOfClass:[NSString class]] && [video length]) return video;
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

NSString *UYTResolvedURLForVideo(NSString *vid, BOOL audio) {
    @try {
        if (!vid.length) return nil;
        if (audio) {
            NSString *stagedAudio = UYTStagedCanonicalPathFor(vid, @"m4a");
            if (stagedAudio.length) return UYTFileURLString(stagedAudio);
            NSDictionary *entry = UYTResolvedEntrySnapshot(vid);
            if (entry) {
                NSString *audioURL = entry[@"audio"];
                if ([audioURL isKindOfClass:[NSString class]] && [audioURL length]) return audioURL;
            }
            if (UYTIsAudioOnly(vid)) return nil;
        }
        NSString *videoURL = UYTResolvedVideoURL(vid);
        if (videoURL.length) return videoURL;
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

void UYTMarkAudioOnly(NSString *vid, BOOL audioOnly) {
    @try {
        UYTResolvedEntrySet(vid, @"audioOnly", @(audioOnly));
    } @catch (NSException *e) {}
}

BOOL UYTIsAudioOnly(NSString *vid) {
    @try {
        if (!vid.length) return NO;
        NSDictionary *entry = UYTResolvedEntrySnapshot(vid);
        if (!entry) return NO;
        NSNumber *flag = entry[@"audioOnly"];
        if ([flag isKindOfClass:[NSNumber class]]) return flag.boolValue;
        NSString *audio = entry[@"audio"];
        NSString *video = entry[@"video"];
        NSString *muxed = entry[@"muxed"];
        BOOL onlyAudioInfo = ([audio isKindOfClass:[NSString class]] && [audio length])
                          && !([video isKindOfClass:[NSString class]] && [video length])
                          && !([muxed isKindOfClass:[NSString class]] && [muxed length]);
        return onlyAudioInfo;
    } @catch (NSException *e) {
        return NO;
    }
}

// Did the refresh pick an MP4-class audio stream (itag 140 mp4a, or an already
// staged .m4a)? If so the audio leg should be named .m4a, not uYou's default
// .webm - AVFoundation chokes on the fake .webm extension later.
static BOOL UYTResolvedAudioIsMP4(NSString *vid) {
    @try {
        if (!vid.length) return NO;
        if (UYTStagedCanonicalPathFor(vid, @"m4a").length) return YES;
        NSDictionary *entry = UYTResolvedEntrySnapshot(vid);
        if (!entry) return NO;
        id mime = entry[@"audioMime"];
        if ([mime isKindOfClass:[NSString class]]) {
            NSString *m = [mime lowercaseString];
            if ([m hasPrefix:@"audio/mp4"]) return YES;
            if ([m containsString:@"mp4a"]) return YES;
            return NO;
        }
        id audio = entry[@"audio"];
        if ([audio isKindOfClass:[NSString class]] && [audio hasPrefix:@"file://"]) return YES;
        return NO;
    } @catch (NSException *e) {
        return NO;
    }
}

// Audio-only requests must never be swapped onto a muxed/video stream, or the
// audio file silently becomes the whole video and conversion fails downstream.
NSString *UYTAudioOnlyURL(NSString *vid) {
    @try {
        if (!vid.length) return nil;
        NSString *stagedAudio = UYTStagedCanonicalPathFor(vid, @"m4a");
        if (stagedAudio.length) return UYTFileURLString(stagedAudio);
        NSDictionary *entry = UYTResolvedEntrySnapshot(vid);
        if (!entry) return nil;
        id audio = entry[@"audio"];
        if ([audio isKindOfClass:[NSString class]] && [audio length]) return audio;
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

static NSString *UYTGetResolvedURL(NSString *vid) {
    if (UYTIsAudioOnly(vid)) {
        NSString *audioOnlyURL = UYTAudioOnlyURL(vid);
        if (audioOnlyURL.length) return audioOnlyURL;
        UYTDebugWarn(@"[UYTPipeline] audio-only %@ has no audio URL - refusing muxed/video", vid);
        return nil;
    }
    return UYTResolvedVideoURL(vid);
}

static void UYTSafeSetValue(id obj, NSString *key, id value) {
    if (!obj || !key.length) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}

void UYTDriveDownloadItemProgressForVideoID(NSString *vid, double fractionComplete, unsigned long long bytesDownloaded) {
    @try {
        if (!vid.length) return;
        NSNumber *frac = @(fractionComplete);
        NSNumber *bytes = @((unsigned long long)bytesDownloaded);
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                id manager = [%c(DownloadsManager) sharedInstance];
                if (!manager) return;
                id queue = nil;
                for (NSString *key in @[@"activeDownloadItems", @"allDownloadItems", @"downloads", @"downloadList", @"downloadingItems"]) {
                    @try { queue = [manager valueForKey:key]; if (queue) break; } @catch (NSException *e) {}
                }
                if (![queue isKindOfClass:[NSArray class]]) return;
                for (id item in (NSArray *)queue) {
                    NSString *iv = nil;
                    @try { iv = [item respondsToSelector:@selector(videoID)] ? [item videoID] : [item valueForKey:@"videoID"]; } @catch (NSException *e) {}
                    if (![iv isKindOfClass:[NSString class]] || ![iv isEqualToString:vid]) continue;
                    static NSArray *UYTProgressKeys = nil;
                    static dispatch_once_t once;
                    dispatch_once(&once, ^{
                        UYTProgressKeys = @[@"progress", @"progressValue", @"downloadProgress"];
                    });
                    for (NSString *k in UYTProgressKeys) UYTSafeSetValue(item, k, frac);
                    static NSArray *UYTBytesKeys = nil;
                    static dispatch_once_t once2;
                    dispatch_once(&once2, ^{
                        UYTBytesKeys = @[@"bytesDownloaded", @"downloadedBytes"];
                    });
                    for (NSString *k in UYTBytesKeys) UYTSafeSetValue(item, k, bytes);
                    break;
                }
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {}
}

void UYTWriteFinalDownloadProgress(id item, NSString *filePath) {
    @try {
        if (!item) return;
        NSNumber *size = @(UYTSizeOfFile(filePath));
        static NSArray *UYTProgressKeys = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            UYTProgressKeys = @[@"progress", @"progressValue", @"downloadProgress"];
        });
        for (NSString *k in UYTProgressKeys) UYTSafeSetValue(item, k, @1.0);
        static NSArray *UYTBytesKeys = nil;
        static dispatch_once_t once2;
        dispatch_once(&once2, ^{
            UYTBytesKeys = @[@"bytesDownloaded", @"downloadedBytes", @"size"];
        });
        for (NSString *k in UYTBytesKeys) UYTSafeSetValue(item, k, size);
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                id manager = [%c(DownloadsManager) sharedInstance];
                if (!manager) return;
                UYTSafeSetValue(manager, @"bytesDownloaded", size);
                UYTSafeSetValue(manager, @"totalBytesDownloaded", size);
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {}
}

@interface AFURLSessionManagerTaskDelegate : NSObject
@property (nonatomic, strong) NSURL *downloadFileURL;
@end

static NSString *UYTURLItag(NSURL *url) {
    if (!url) return nil;
    @try {
        NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *q in comps.queryItems ?: @[]) {
            if ([q.name isEqualToString:@"itag"]) return q.value;
        }
    } @catch (NSException *e) {}
    return nil;
}

// Map a failing media URL back to its video so a googlevideo 403/zero-byte
// response can invalidate the cached URL and trigger exactly one re-resolve.
static NSString *UYTVideoIDForMediaURL(NSURL *url) {
    if (!url.absoluteString.length) return nil;
    UYTEnsureResolvedStoreLock();
    @synchronized(UYTResolvedStoreLock) {
        for (NSString *vid in UYTResolvedStore) {
            NSDictionary *entry = UYTResolvedStore[vid];
            for (NSString *key in @[@"remote", @"muxed", @"audio", @"video"]) {
                id value = entry[key];
                if ([value isKindOfClass:NSString.class] && [value isEqualToString:url.absoluteString]) return vid;
            }
        }
    }
    return nil;
}

static void UYTClearResolvedURLsForVideo(NSString *vid) {
    if (!vid.length) return;
    UYTEnsureResolvedStoreLock();
    @synchronized(UYTResolvedStoreLock) {
        NSMutableDictionary *entry = UYTResolvedStore[vid];
        for (NSString *key in @[@"remote", @"muxed", @"audio", @"video", @"audioMime"]) {
            [entry removeObjectForKey:key];
        }
    }
}

// Is this googlevideo URL an audio-only stream? Checks the mime= query value
// first, then falls back to the well-known audio itags.
static BOOL UYTURLLooksAudio(NSURL *url) {
    if (!url) return NO;
    @try {
        NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *q in comps.queryItems ?: @[]) {
            if ([q.name isEqualToString:@"mime"] && q.value.length) {
                return [q.value.lowercaseString hasPrefix:@"audio"];
            }
        }
    } @catch (NSException *e) {}
    static NSSet<NSString *> *audioItags = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        audioItags = [NSSet setWithArray:@[@"139", @"140", @"141", @"171", @"172", @"249", @"250",
                                           @"251", @"256", @"258", @"327", @"338", @"599", @"600"]];
    });
    NSString *itag = UYTURLItag(url);
    return itag.length && [audioItags containsObject:itag];
}

// uYou names the two legs "<videoID>_Audio" / "<videoID>_Video". Match the
// suffix of the leg name (ignoring any extension) so a video ID that happens to
// contain "Audio"/"Video" cannot flip the leg. Returns -1 when undecided.
static NSInteger UYTLegFromName(NSString *name) {
    if (!name.length) return -1;
    NSString *stem = [[name lastPathComponent] stringByDeletingPathExtension];
    if ([stem hasSuffix:@"_Video"]) return 0;
    if ([stem hasSuffix:@"_Audio"]) return 1;
    return -1;
}


#pragma mark - Per-leg stream selection, link probing and healing

static void *UYTDownloadItemAudioLegKey = &UYTDownloadItemAudioLegKey;   // set in -[DownloadItem init...]
static void *UYTForcedRemoteURLKey = &UYTForcedRemoteURLKey;
static void *UYTExcludedSourcesKey = &UYTExcludedSourcesKey;

static NSString *UYTURLParam(NSURL *url, NSString *name) {
    if (!url) return nil;
    NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *q in comps.queryItems ?: @[]) {
        if ([q.name isEqualToString:name]) return q.value;
    }
    return nil;
}

NSString *UYTPipelineSourceKeyForURL(NSURL *url) {
    return [NSString stringWithFormat:@"%@:%@:%@", UYTURLItag(url) ?: @"?",
            UYTPipelineClientNameForMediaURL(url) ?: @"?", UYTURLParam(url, @"cver") ?: @""];
}

NSMutableSet<NSString *> *UYTPipelineExcludedSourcesForItem(id item) {
    if (!item) return nil;
    @synchronized (item) {
        NSMutableSet *set = objc_getAssociatedObject(item, UYTExcludedSourcesKey);
        if (!set) {
            set = [NSMutableSet set];
            objc_setAssociatedObject(item, UYTExcludedSourcesKey, set, OBJC_ASSOCIATION_RETAIN);
        }
        return set;
    }
}

BOOL UYTPipelineItemIsAudioLeg(id item) {
    if (!item) return NO;
    NSNumber *leg = objc_getAssociatedObject(item, UYTDownloadItemAudioLegKey);
    if (![leg isKindOfClass:[NSNumber class]]) {
        DownloadItem *download = item;
        NSInteger storedLeg = UYTLegFromName(download.downloadIdentifier);
        if (storedLeg < 0) storedLeg = UYTLegFromName(download.filePath);
        return storedLeg == 1;
    }
    return leg.boolValue;
}

static NSArray<UYTStreamFormat *> *UYTStoredFormats(NSString *vid) {
    id f = UYTResolvedEntrySnapshot(vid)[@"formats"];
    return [f isKindOfClass:[NSArray class]] ? (NSArray *)f : nil;
}

static NSInteger UYTFormatHeight(UYTStreamFormat *f) {
    return f.qualityLabel.length ? (NSInteger)[f.qualityLabel integerValue] : 0;   // "720p60" -> 720
}

static NSArray<UYTStreamFormat *> *UYTSortedBest(NSArray<UYTStreamFormat *> *list) {
    return [list sortedArrayUsingComparator:^NSComparisonResult(UYTStreamFormat *a, UYTStreamFormat *b) {
        if (UYTFormatIsBetter(a, b)) return NSOrderedAscending;
        if (UYTFormatIsBetter(b, a)) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// Ordered candidates for one leg of a download:
//  audio: AAC/m4a first (merges natively, no conversion step that can fail),
//         then exactly what uYou asked for, then any audio, then muxed streams
//         (the merge takes their audio track);
//  video: exactly the itag uYou asked for, then the same quality, then the
//         nearest quality at or below it, then muxed.
// Sources already known to fail for this item are skipped.
static NSArray<UYTStreamFormat *> *UYTCandidateFormatsEx(NSArray<UYTStreamFormat *> *formats, BOOL audio,
                                                         NSInteger wantItag, NSSet<NSString *> *excluded,
                                                         BOOL adaptive, BOOL muxedToo) {
    NSMutableArray<UYTStreamFormat *> *usable = [NSMutableArray array];
    NSString *wantLabel = nil;
    for (UYTStreamFormat *f in formats) {
        if (wantItag > 0 && f.itag == wantItag && f.qualityLabel.length) wantLabel = f.qualityLabel;
        if (!f.url.length) continue;
        NSURL *u = [NSURL URLWithString:f.url];
        if (!UYTResumableCanLoadURL(u)) continue;
        if (excluded.count && [excluded containsObject:UYTPipelineSourceKeyForURL(u)]) continue;
        [usable addObject:f];
    }
    NSMutableArray<UYTStreamFormat *> *legOnly = [NSMutableArray array];
    NSMutableArray<UYTStreamFormat *> *muxed = [NSMutableArray array];
    for (UYTStreamFormat *f in usable) {
        if (f.hasAudio && f.hasVideo) [muxed addObject:f];
        else if (audio ? (f.hasAudio && !f.hasVideo) : (f.hasVideo && !f.hasAudio)) [legOnly addObject:f];
    }
    NSMutableArray<UYTStreamFormat *> *out = [NSMutableArray array];
    void (^add)(UYTStreamFormat *) = ^(UYTStreamFormat *f) { if (f && ![out containsObject:f]) [out addObject:f]; };
    if (!adaptive) [legOnly removeAllObjects];
    NSArray<UYTStreamFormat *> *best = UYTSortedBest(legOnly);
    if (audio) {
        for (UYTStreamFormat *f in best)
            if ([f.mimeType.lowercaseString hasPrefix:@"audio/mp4"] && f.isOriginalAudio && !f.isDRCAudio) add(f);
        for (UYTStreamFormat *f in legOnly) if (wantItag > 0 && f.itag == wantItag) add(f);
        for (UYTStreamFormat *f in best) add(f);
    } else {
        NSArray<UYTStreamFormat *> *exactMatches = adaptive && muxedToo ? usable : legOnly;
        for (UYTStreamFormat *f in exactMatches) if (wantItag > 0 && f.itag == wantItag) add(f);
        if (wantLabel.length) for (UYTStreamFormat *f in best) if ([f.qualityLabel isEqualToString:wantLabel]) add(f);
        NSInteger wantH = wantLabel.length ? [wantLabel integerValue] : 0;
        NSArray<UYTStreamFormat *> *byNearness = [best sortedArrayUsingComparator:^NSComparisonResult(UYTStreamFormat *a, UYTStreamFormat *b) {
            NSInteger ha = UYTFormatHeight(a), hb = UYTFormatHeight(b);
            NSInteger sa = wantH <= 0 ? -ha : (ha <= wantH ? wantH - ha : 100000 + ha - wantH);
            NSInteger sb = wantH <= 0 ? -hb : (hb <= wantH ? wantH - hb : 100000 + hb - wantH);
            if (sa != sb) return sa < sb ? NSOrderedAscending : NSOrderedDescending;
            if (UYTFormatIsBetter(a, b)) return NSOrderedAscending;
            if (UYTFormatIsBetter(b, a)) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (UYTStreamFormat *f in byNearness) add(f);
    }
    if (muxedToo) for (UYTStreamFormat *f in UYTSortedBest(muxed)) add(f);
    return out;
}

static NSArray<UYTStreamFormat *> *UYTCandidateFormats(NSArray<UYTStreamFormat *> *formats, BOOL audio,
                                                       NSInteger wantItag, NSSet<NSString *> *excluded) {
    return UYTCandidateFormatsEx(formats, audio, wantItag, excluded, YES, YES);
}

// --- probing: ask for the first KB and look only at the status line ---------

@interface UYTProbeRouter : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, void (^)(NSInteger)> *waiters;
@end
@implementation UYTProbeRouter
+ (instancetype)shared {
    static UYTProbeRouter *r = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        r = [UYTProbeRouter new];
        r.waiters = [NSMutableDictionary dictionary];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 6;
        cfg.timeoutIntervalForResource = 12;
        cfg.URLCache = nil;
        NSOperationQueue *q = [NSOperationQueue new];
        q.maxConcurrentOperationCount = 1;
        r.session = [NSURLSession sessionWithConfiguration:cfg delegate:r delegateQueue:q];
    });
    return r;
}
- (void)finish:(NSURLSessionTask *)t status:(NSInteger)status {
    void (^w)(NSInteger) = nil;
    @synchronized (self.waiters) {
        w = self.waiters[@(t.taskIdentifier)];
        [self.waiters removeObjectForKey:@(t.taskIdentifier)];
    }
    if (w) w(status);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSInteger st = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    [self finish:dataTask status:st];
    completionHandler(NSURLSessionResponseCancel);   // never pull the body
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    BOOL offline = [error.domain isEqualToString:NSURLErrorDomain] &&
        (error.code == NSURLErrorNotConnectedToInternet || error.code == NSURLErrorDataNotAllowed);
    [self finish:task status:offline ? -2 : -1];   // no-op if the response already answered
}
@end

static void UYTProbeRange(NSURL *url, unsigned long long from, void (^done)(NSInteger status));

// Without a GVS PO token YouTube now serves only about the first minute of an
// adaptive stream (measured 2026-12-08: ~31-34% of the file, everything after
// that answers 403). A probe of byte 0 alone passes such a link, so probe the
// head AND the last KB: a link that is cut off is rejected before any download.
static void UYTProbeMediaURL(NSURL *url, void (^done)(NSInteger status)) {
    if ([url isFileURL]) {
        done([[NSFileManager defaultManager] fileExistsAtPath:url.path] ? 200 : 404);
        return;
    }
    // One quick retry per range on a transient timeout.
    void (^probeOnce)(unsigned long long, void (^)(NSInteger)) = ^(unsigned long long from, void (^cb)(NSInteger)) {
        UYTProbeRange(url, from, ^(NSInteger st) {
            if (st != -1) { cb(st); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ UYTProbeRange(url, from, cb); });
        });
    };
    unsigned long long clen = strtoull([UYTURLParam(url, @"clen") ?: @"0" UTF8String], NULL, 10);
    if (clen <= 4096) {
        probeOnce(0, done);
        return;
    }
    // Probe the tail first: 206 confirms reachability AND no cutoff in 1 RTT;
    // 401/403/410 rejects a cutoff/expired link in 1 RTT. Only fall back to
    // byte 0 when the server ignores or rejects ranges (200/416).
    probeOnce(clen - 1024, ^(NSInteger tail) {
        if (tail == 200 || tail == 416) {
            probeOnce(0, done);
            return;
        }
        done(tail);
    });
}

static void UYTProbeRange(NSURL *url, unsigned long long from, void (^done)(NSInteger status)) {
    if ([url isFileURL]) {
        done([[NSFileManager defaultManager] fileExistsAtPath:url.path] ? 200 : 404);
        return;
    }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:6];
    [r setValue:[NSString stringWithFormat:@"bytes=%llu-%llu", from, from + 1023] forHTTPHeaderField:@"Range"];
    NSString *ua = UYTPipelineUserAgentForMediaURL(url);
    if (ua.length) [r setValue:ua forHTTPHeaderField:@"User-Agent"];
    UYTProbeRouter *router = [UYTProbeRouter shared];
    NSURLSessionDataTask *t = [router.session dataTaskWithRequest:r];
    @synchronized (router.waiters) { router.waiters[@(t.taskIdentifier)] = [done copy]; }
    [t resume];
}

// --- healing: find a source for this leg that YouTube really serves --------

// Phases: 0-1 = full-quality adaptive streams (two innertube rounds, clients
// refused in round 0 are in cooldown for round 1), 2 = the player's own SABR
// session (full quality, carries the app's token, needs this video to be
// playing), 3 = muxed progressive streams (itag 18: 360p with AAC audio,
// still served completely), then give up.
static void UYTHealPhase(NSString *vid, BOOL audio, NSInteger wantItag, NSMutableSet<NSString *> *excluded,
                         NSUInteger phase, UYTHealProgress progress, UYTWorkingSourceCompletion done);

// Candidates are probed in parallel, but uytrd_probe_plan (UYTRDPlan.h, unit-
// and fuzz-tested on the PC) decides from the answers exactly as the old
// one-at-a-time search did: probing ahead only makes the answer arrive sooner.
// A cut-off video used to cost one round trip per candidate here; now it costs
// one for all of them.
static const size_t kUYTProbeBatch = 4;        // probes in flight per search
static const size_t kUYTProbeBudget = 8;       // probes per phase
static const double kUYTProbePatience = 1.5;   // s a slower better link may hold up a working one
static const long kUYTProbeNotAsked = -3;      // budget spent: counts as unusable, excludes nothing

// One search. In-flight probes keep it alive until they answer; it holds no
// block that points back at it, so there is no cycle to break.
@interface UYTProbeSearch : NSObject
@end
@implementation UYTProbeSearch {
@public
    NSString *_vid;
    BOOL _audio;
    NSMutableSet<NSString *> *_excluded;
    NSArray<UYTStreamFormat *> *_cands;
    UYTWorkingSourceCompletion _done;
    dispatch_block_t _exhausted;
    size_t _n;
    NSMutableData *_st;              // long[n]  probe state, rank order
    NSMutableData *_group;           // int[n]   client group of adaptive links, else -1
    NSMutableData *_skip;            // uchar[n] excluded before the search
    NSArray *_urls;                  // NSURL or NSNull
    NSArray<NSString *> *_sources;
    NSArray<NSString *> *_clientKeys;
    dispatch_queue_t _q;
    BOOL _finished, _impatient, _patienceArmed;
    size_t _launched;
}

- (void)launchProbe:(size_t)j {
    ((long *)_st.mutableBytes)[j] = UYTRD_PROBE_PENDING;
    _launched++;
    NSURL *u = _urls[j];
    UYTStreamFormat *f = _cands[j];
    NSString *vid = _vid;
    BOOL audio = _audio;
    dispatch_queue_t q = _q;
    UYTProbeMediaURL(u, ^(NSInteger status) {
        dispatch_async(q, ^{
            long s = status == 0 ? -1 : (long)status;   // 0 means "in flight" to the planner
            ((long *)self->_st.mutableBytes)[j] = s;
            UYTDebugInfo(@"[UYTHeal] %@ %@ probe %@ via %@ -> %ld", vid, audio ? @"audio" : @"video",
                         UYTFormatDesc(f), UYTPipelineClientNameForMediaURL(u) ?: @"?", s);
            [self step];
        });
    });
}

// Runs on _q only.
- (void)step {
    if (_finished) return;
    long *st = (long *)_st.mutableBytes;
    const int *group = (const int *)_group.bytes;
    const unsigned char *skip = (const unsigned char *)_skip.bytes;
    size_t n = _n, idx = 0;
    int plan;
    for (;;) {
        plan = uytrd_probe_plan(st, group, skip, n, _impatient, &idx);
        if (plan != UYTRD_PLAN_PROBE) break;
        if (_launched >= kUYTProbeBudget) { st[idx] = kUYTProbeNotAsked; continue; }
        size_t out[kUYTProbeBatch];
        size_t c = uytrd_probe_batch(st, group, skip, n, idx, MIN(kUYTProbeBatch, kUYTProbeBudget - _launched), out);
        for (size_t k = 0; k < c; k++) [self launchProbe:out[k]];
    }
    if (plan == UYTRD_PLAN_WAIT) {
        if (!_impatient && !_patienceArmed && uytrd_probe_should_wait_impatiently(st, n)) {
            _patienceArmed = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kUYTProbePatience * NSEC_PER_SEC)), _q, ^{
                self->_impatient = YES;
                [self step];
            });
        }
        return;
    }
    _finished = YES;
    // The same bookkeeping the one-at-a-time search did for each answer.
    for (size_t i = 0; i < n; i++) {
        long s = st[i];
        if (s == UYTRD_PROBE_UNPROBED || s == UYTRD_PROBE_PENDING || s == kUYTProbeNotAsked || uytrd_probe_ok(s)) continue;
        if (s == 401 || s == 403 || s == 410) UYTPipelineReportMediaStatus(_urls[i], s);
        if (s > 0 && _sources[i].length) [_excluded addObject:_sources[i]];
        if (group[i] >= 0 && (s == 401 || s == 403)) [_excluded addObject:_clientKeys[i]];
    }
    if (plan == UYTRD_PLAN_PICK) {
        NSURL *u = _urls[idx];
        UYTStreamFormat *f = _cands[idx];
        UYTPipelineReportMediaStatus(u, st[idx]);
        _done(u, [NSString stringWithFormat:@"%@ via %@%@", UYTFormatDesc(f), UYTPipelineClientNameForMediaURL(u) ?: @"?",
                  (f.hasAudio && f.hasVideo) ? @" (muxed fallback)" : @""], st[idx] == 200);
    } else if (plan == UYTRD_PLAN_OFFLINE) {
        _done(nil, @"network", NO);   // device is offline; keep the retry budget
    } else {
        _exhausted();
    }
}
@end

static void UYTProbeCandidates(NSString *vid, BOOL audio, NSMutableSet<NSString *> *excluded,
                               NSArray<UYTStreamFormat *> *cands,
                               UYTWorkingSourceCompletion done, dispatch_block_t exhausted) {
    size_t n = MIN(cands.count, (NSUInteger)64);
    if (!n) { exhausted(); return; }
    UYTProbeSearch *s = [UYTProbeSearch new];
    s->_vid = vid;
    s->_audio = audio;
    s->_excluded = excluded;
    s->_cands = cands;
    s->_done = [done copy];
    s->_exhausted = [exhausted copy];
    s->_n = n;
    s->_st = [NSMutableData dataWithLength:n * sizeof(long)];
    s->_group = [NSMutableData dataWithLength:n * sizeof(int)];
    s->_skip = [NSMutableData dataWithLength:n];
    long *st = (long *)s->_st.mutableBytes;
    int *group = (int *)s->_group.mutableBytes;
    unsigned char *skip = (unsigned char *)s->_skip.mutableBytes;
    NSMutableArray *urls = [NSMutableArray arrayWithCapacity:n];
    NSMutableArray<NSString *> *sources = [NSMutableArray arrayWithCapacity:n];
    NSMutableArray<NSString *> *clientKeys = [NSMutableArray arrayWithCapacity:n];
    NSMutableDictionary<NSString *, NSNumber *> *groupIDs = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < n; i++) {
        UYTStreamFormat *f = cands[i];
        NSURL *u = f.url.length ? [NSURL URLWithString:f.url] : nil;
        BOOL adaptive = !(f.hasAudio && f.hasVideo);
        NSString *source = u ? (UYTPipelineSourceKeyForURL(u) ?: @"") : @"";
        NSString *clientKey = [NSString stringWithFormat:@"client:%@:%@",
                               (u ? UYTPipelineClientNameForMediaURL(u) : nil) ?: @"?", (u ? UYTURLParam(u, @"cver") : nil) ?: @""];
        [urls addObject:u ?: (id)NSNull.null];
        [sources addObject:source];
        [clientKeys addObject:clientKey];
        st[i] = UYTRD_PROBE_UNPROBED;
        skip[i] = !u || (source.length && [excluded containsObject:source]) ||
                  (adaptive && [excluded containsObject:clientKey]);
        group[i] = -1;
        if (adaptive) {
            NSNumber *g = groupIDs[clientKey];
            if (!g) { g = @((int)groupIDs.count); groupIDs[clientKey] = g; }
            group[i] = g.intValue;
        }
    }
    s->_urls = urls;
    s->_sources = sources;
    s->_clientKeys = clientKeys;
    s->_q = dispatch_queue_create("uyt.heal.probe", DISPATCH_QUEUE_SERIAL);
    dispatch_async(s->_q, ^{ [s step]; });
}

// Videos whose adaptive links YouTube cuts off (no PO token): remembered for a
// while so the other leg and later repairs go straight to the SABR stream.
static NSMutableDictionary<NSString *, NSDate *> *UYTCutOffVideos;
static const NSTimeInterval kUYTCutOffMemory = 30 * 60;

static BOOL UYTVideoAdaptiveCutOff(NSString *vid) {
    if (!vid.length) return NO;
    @synchronized ([UYTStreamFormat class]) {
        NSDate *at = UYTCutOffVideos[vid];
        if (at && -at.timeIntervalSinceNow < kUYTCutOffMemory) return YES;
        if (at) [UYTCutOffVideos removeObjectForKey:vid];
        return NO;
    }
}

static void UYTNoteAdaptiveRefusals(NSString *vid, NSSet<NSString *> *excluded) {
    unsigned refused = 0;
    for (NSString *key in excluded) if ([key hasPrefix:@"client:"]) refused++;
    if (!vid.length || !uytrd_adaptive_cut_off(refused)) return;
    @synchronized ([UYTStreamFormat class]) {
        if (!UYTCutOffVideos) UYTCutOffVideos = [NSMutableDictionary dictionary];
        if (!UYTCutOffVideos[vid]) UYTDebugInfo(@"[UYTHeal] %@: %u clients' adaptive links are cut off - SABR first from now on", vid, refused);
        UYTCutOffVideos[vid] = [NSDate date];
    }
}

static BOOL UYTHealSABRUsable(NSString *vid, NSSet<NSString *> *excluded) {
    return ![excluded containsObject:@"sabr"] && UYTSABRHasValidCaptureForVideoID(vid);
}

static void UYTHealWithMuxed(NSString *vid, BOOL audio, NSMutableSet<NSString *> *excluded,
                             NSArray<NSNumber *> *order, NSUInteger attempt, UYTWorkingSourceCompletion done) {
    if (attempt >= order.count) {
        done(nil, @"No working adaptive, SABR, or muxed source", NO);
        return;
    }
    // Fetch fresh progressive URLs and keep searching if all of one client's
    // URLs are excluded or fail the probe. Cooldowns reflect adaptive refusals.
    [UYTDownloadPipeline tryClient:order[attempt].intValue onVideo:vid progress:nil completion:^(NSArray<UYTStreamFormat *> *formats, NSError *error) {
        if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorNotConnectedToInternet) {
            done(nil, @"network", NO);
            return;
        }
        NSArray<UYTStreamFormat *> *cands = UYTCandidateFormatsEx(formats ?: @[], audio, 0, excluded, NO, YES);
        UYTProbeCandidates(vid, audio, excluded, cands, done, ^{
            UYTHealWithMuxed(vid, audio, excluded, order, attempt + 1, done);
        });
    }];
}

static void UYTHealPhase(NSString *vid, BOOL audio, NSInteger wantItag, NSMutableSet<NSString *> *excluded,
                         NSUInteger phase, UYTHealProgress progress, UYTWorkingSourceCompletion done) {
    if (phase == 2) {
        if ([excluded containsObject:@"sabr"] || !UYTSABRHasValidCaptureForVideoID(vid)) {
            UYTDebugInfo(@"[UYTHeal] %@: no usable SABR capture - trying muxed streams", vid);
            UYTHealPhase(vid, audio, wantItag, excluded, 3, progress, done);
            return;
        }
        UYTDebugInfo(@"[UYTHeal] %@: direct links are cut off - using the player's SABR stream", vid);
        void (^sabrProgress)(double, unsigned long long) = nil;
        if (progress) sabrProgress = ^(double f, unsigned long long bytes) { (void)bytes; progress(f); };
        UYTSABRFallbackDownloadForVideoID(vid, nil, audio, sabrProgress, ^(BOOL success, NSString *error) {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
            NSString *staged = [docs stringByAppendingPathComponent:
                                [NSString stringWithFormat:@"Downloaded/%@.%@", vid, audio ? @"m4a" : @"mp4"]];
            if (success && UYTSizeOfFile(staged) > 0) {
                done([NSURL fileURLWithPath:staged], @"the player's SABR stream", NO);
            } else {
                UYTDebugWarn(@"[UYTHeal] %@: SABR fallback failed (%@) - trying muxed", vid, error ?: @"?");
                UYTHealPhase(vid, audio, wantItag, excluded, 3, progress, done);
            }
        });
        return;
    }
    if (phase == 3) {
        UYTHealWithMuxed(vid, audio, excluded, UYTClientOrder(YES), 0, done);
        return;
    }
    // Re-ask innertube: refused clients are in cooldown, so the rotation hands
    // out links from another one.
    [UYTDownloadPipeline fetchFormatsForVideoID:vid isShorts:NO progress:nil
                                     completion:^(NSArray<UYTStreamFormat *> *formats, NSError *error) {
        // The clients offer different adaptive formats. Keep the newest
        // URLs first and retain other formats seen during the repair.
        NSMutableArray<UYTStreamFormat *> *merged = [NSMutableArray arrayWithArray:formats ?: @[]];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (UYTStreamFormat *f in merged) if (f.url) [seen addObject:f.url];
        for (UYTStreamFormat *f in UYTStoredFormats(vid) ?: @[]) {
            if (f.url && ![seen containsObject:f.url]) { [merged addObject:f]; [seen addObject:f.url]; }
        }
        if (!merged.count && [error.domain isEqualToString:NSURLErrorDomain] &&
            error.code == NSURLErrorNotConnectedToInternet) {
            done(nil, @"network", NO);
            return;
        }
        if (merged.count) UYTResolvedEntrySet(vid, @"formats", merged);
        NSArray<UYTStreamFormat *> *cands = UYTCandidateFormatsEx(merged, audio, wantItag, excluded, YES, NO);
        UYTDebugInfo(@"[UYTHeal] %@ phase %lu: %lu adaptive %@ candidates", vid, (unsigned long)phase,
                     (unsigned long)cands.count, audio ? @"audio" : @"video");
        UYTProbeCandidates(vid, audio, excluded, cands, done, ^{
            UYTNoteAdaptiveRefusals(vid, excluded);
            unsigned next = uytrd_heal_next_phase((unsigned)phase, UYTVideoAdaptiveCutOff(vid),
                                                  UYTHealSABRUsable(vid, excluded));
            UYTHealPhase(vid, audio, wantItag, excluded, next, progress, done);
        });
    }];
}

void UYTPipelineFindWorkingURL(NSString *vid, BOOL audio, NSInteger wantItag, NSSet<NSString *> *excluded,
                               UYTWorkingSourceCompletion done) {
    UYTPipelineFindWorkingURLWithProgress(vid, audio, wantItag, excluded, nil, done);
}

void UYTPipelineFindWorkingURLWithProgress(NSString *vid, BOOL audio, NSInteger wantItag, NSSet<NSString *> *excluded,
                                           UYTHealProgress progress, UYTWorkingSourceCompletion done) {
    if (!vid.length || !done) return;
    NSMutableSet<NSString *> *ex = [excluded mutableCopy] ?: [NSMutableSet set];
    UYTWorkingSourceCompletion finish = ^(NSURL *u, NSString *how, BOOL wholeFile) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(u, how ?: @"", wholeFile); });
    };
    // Off the caller's thread: the SABR check below waits on the SABR queue.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unsigned first = uytrd_heal_first_phase(UYTVideoAdaptiveCutOff(vid), UYTHealSABRUsable(vid, ex));
        if (first) UYTDebugInfo(@"[UYTHeal] %@: adaptive links known to be cut off - going straight to SABR", vid);
        UYTHealPhase(vid, audio, wantItag, ex, first, progress, finish);
    });
}

void UYTPipelineForceRemoteURL(id item, NSURL *url) {
    if (!item || !url) return;
    objc_setAssociatedObject(item, UYTForcedRemoteURLKey, url, OBJC_ASSOCIATION_RETAIN);
    @try {
        ((void (*)(id, SEL, NSURL *))objc_msgSend)(item, @selector(setRemoteURL:), url);
    } @catch (NSException *e) {}
}

static void *UYTDownloadResultErrorKey = &UYTDownloadResultErrorKey;

static NSError *UYTDownloadHTTPFailure(NSInteger status) {
    NSString *reason = [NSString stringWithFormat:@"Media download returned HTTP %ld", (long)status];
    return [NSError errorWithDomain:@"UYTDownload" code:status userInfo:@{NSLocalizedDescriptionKey: reason}];
}

static BOOL UYTIsGoogleVideoDownload(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"googlevideo.com"] || [host hasSuffix:@".googlevideo.com"];
}

%hook AFURLSessionManagerTaskDelegate

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
 didFinishDownloadingToURL:(NSURL *)location {
    NSURL *url = task.originalRequest.URL ?: task.currentRequest.URL;
    DownloadItem *item = UYTResumableTrackedItem(task);
    if (!item) {
        %orig;
        return;
    }
    if ([item valueForKey:@"downloadTask"] != task) return;
    NSInteger status = [task.response isKindOfClass:[NSHTTPURLResponse class]]
        ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
    if (status >= 400) {
        objc_setAssociatedObject(task, UYTDownloadResultErrorKey, UYTDownloadHTTPFailure(status),
                                 OBJC_ASSOCIATION_RETAIN);
        return;
    }

    unsigned long long bytes = UYTSizeOfFile(location.path);
    long long expected = task.response.expectedContentLength;
    long long streamLength = [UYTURLParam(url, @"clen") longLongValue];
    if (streamLength > 0 && ![task.originalRequest valueForHTTPHeaderField:@"Range"].length) expected = streamLength;
    NSString *mime = task.response.MIMEType.lowercaseString;
    if (!bytes || (expected > 0 && bytes != (unsigned long long)expected) ||
        [mime hasPrefix:@"text/"] || [mime isEqualToString:@"application/json"]) {
        NSError *failure = [NSError errorWithDomain:@"UYTDownload" code:NSURLErrorBadServerResponse
                                          userInfo:@{NSLocalizedDescriptionKey: @"Incomplete or invalid media response"}];
        objc_setAssociatedObject(task, UYTDownloadResultErrorKey, failure, OBJC_ASSOCIATION_RETAIN);
        return;
    }
    BOOL muxedAudio = UYTIsGoogleVideoDownload(url) && (UYTPipelineItemIsAudioLeg(item) || UYTIsAudioOnly(item.videoID)) &&
        ([UYTURLItag(url) isEqualToString:@"18"] || [UYTURLParam(url, @"mime") hasPrefix:@"video/"]);
    NSURL *source = location;
    if (muxedAudio) {
        // Use a unique staging path so a concurrent audio download cannot
        // replace this task's extracted track before AF installs it.
        NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"m4a"];
        NSString *output = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        if (!UYTFFExtractMP4AudioToM4a(location.path, output)) {
            NSError *error = [NSError errorWithDomain:@"UYTDownload" code:-1
                                             userInfo:@{NSLocalizedDescriptionKey: @"Could not extract audio from the fallback stream"}];
            objc_setAssociatedObject(task, UYTDownloadResultErrorKey, error, OBJC_ASSOCIATION_RETAIN);
            return;
        }
        UYTDebugInfo(@"[UYTPipeline] extracted audio from muxed itag=%@ for %@", UYTURLItag(url), item.videoID);
        source = [NSURL fileURLWithPath:output];
        bytes = UYTSizeOfFile(output);
    }

    // The bundled AF delegate uses a move which fails if a previous attempt
    // left the leg on disk. Replace a stale leg atomically before completion.
    NSString *destination = item.filePath;
    NSFileManager *files = [NSFileManager defaultManager];
    NSError *moveError = nil;
    NSURL *target = destination.length ? [NSURL fileURLWithPath:destination] : nil;
    BOOL directory = NO;
    if (target && [files fileExistsAtPath:destination isDirectory:&directory] && !directory) {
        if ([files replaceItemAtURL:target withItemAtURL:source backupItemName:nil options:0 resultingItemURL:nil error:&moveError]) {
            self.downloadFileURL = target;
        }
    } else {
        %orig(session, task, source);
    }

    if (moveError || !target || UYTSizeOfFile(destination) != bytes) {
        NSError *failure = moveError ?: [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError
                                                        userInfo:@{NSLocalizedDescriptionKey: @"Could not save the downloaded media"}];
        objc_setAssociatedObject(task, UYTDownloadResultErrorKey, failure, OBJC_ASSOCIATION_RETAIN);
    } else {
        UYTResumableMarkTaskValidated(task);
    }
    if (muxedAudio) [files removeItemAtURL:source error:nil];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    error = error ?: objc_getAssociatedObject(task, UYTDownloadResultErrorKey);
    @try {
        NSURL *url = task.originalRequest.URL ?: task.currentRequest.URL;
        if (UYTIsGoogleVideoDownload(url)) {
            NSInteger status = 0;
            if ([task.response isKindOfClass:[NSHTTPURLResponse class]]) {
                status = [(NSHTTPURLResponse *)task.response statusCode];
            }
            long long got = task.countOfBytesReceived;
            long long expected = task.countOfBytesExpectedToReceive;
            BOOL tracked = UYTResumableTrackedItem(task) != nil;
            if (!error && tracked && status >= 400) {
                error = UYTDownloadHTTPFailure(status);
            }
            if (error || status >= 400) {
                UYTDebugErr(@"[UYTPipeline] task FAILED itag=%@ client=%@ status=%ld error=%@ %ld %@ (got %lld/%lld)",
                            UYTURLItag(url), UYTPipelineClientNameForMediaURL(url) ?: @"?", (long)status,
                            error.domain ?: @"-", (long)error.code,
                            error.localizedDescription ?: @"no NSError", got, expected);
                if (status >= 400) UYTPipelineReportMediaStatus(url, status);
                // #1024: a media-host 403/0-byte response invalidates the
                // resolved URL. Drop it and re-resolve once per cooldown window
                // instead of letting uYou report a false "Completed".
                NSString *vid = tracked ? nil : UYTVideoIDForMediaURL(url);
                if (vid.length) {
                    static NSMutableDictionary<NSString *, NSDate *> *lastFailure;
                    static dispatch_once_t onceToken;
                    dispatch_once(&onceToken, ^{ lastFailure = [NSMutableDictionary dictionary]; });
                    BOOL shouldRefresh = NO;
                    @synchronized (lastFailure) {
                        NSDate *last = lastFailure[vid];
                        if (!last || -last.timeIntervalSinceNow > 30.0) {
                            lastFailure[vid] = [NSDate date];
                            shouldRefresh = YES;
                        }
                    }
                    if (shouldRefresh) {
                        UYTClearResolvedURLsForVideo(vid);
                        UYTDebugInfo(@"[UYTPipeline] re-resolving %@ after media-host failure", vid);
                        UYTRefreshResolvedURLsForVideo(vid);
                    }
                }
            } else {
                UYTDebugInfo(@"[UYTPipeline] task done itag=%@ status=%ld (got %lld/%lld)",
                             UYTURLItag(url), (long)status, got, expected);
            }
        }
    } @catch (NSException *e) {}
    // Network drop / timeout on a download: keep it away from uYou (which
    // would mark the item failed) and restart the item instead - the bytes
    // already fetched are replayed from UYTResumable's cache.
    //
    // The failure may be reported much later (after a source search). By then
    // AFURLSessionManager has dropped this task delegate, and Logos' `self` is
    // __unsafe_unretained: the block must own the delegate, or %orig runs on
    // freed memory (seen on device as -[OS_xpc_dictionary manager]).
    __strong id keepDelegate = self;
    __block BOOL reported = NO;
    if (UYTResumableHandleTaskCompletion(task, error, ^(NSError *failure) {
        [session.delegateQueue addOperationWithBlock:^{
            if (reported || !keepDelegate) return;
            reported = YES;
            id item = UYTResumableTrackedItem(task);
            if (item && [item valueForKey:@"downloadTask"] == task) %orig(session, task, failure);
        }];
    })) return;
    %orig(session, task, error);
}
%end

%hook DownloadsManager
- (void)startDownloadWithDownloadItem:(id)item {
    @try {
        id ui = [item valueForKey:@"uYouItem"];
        UYTDebugInfo(@"[UYTPipeline] startDownload file=%@ cached=%@ uYou.tmpAudio=%@ uYou.tmpVideo=%@",
                     [item valueForKey:@"filePath"], [item valueForKey:@"cachedPath"],
                     ui ? [ui valueForKey:@"tmpAudioPath"] : nil,
                     ui ? [ui valueForKey:@"tmpVideoPath"] : nil);
    } @catch (NSException *e) {}
    %orig;
}
%end

%hook DownloadItem

// uYou makes TWO DownloadItems per video download (…_Audio and …_Video) sharing
// the same videoID, so the resolved-store audio-only flag can't tell them apart.
// Record which leg this item is so setRemoteURL: routes the audio leg to the
// AUDIO stream and the video leg to the muxed/video stream (otherwise the audio
// file gets the whole video and -map 0:a:0 matches no streams).

- (id)initWithVideoID:(id)videoID
             uYouItem:(id)uYouItem
           downloadID:(id)downloadID
                  url:(id)url
             filePath:(id)filePath
           cachedPath:(id)cachedPath
                 type:(int)type {

    BOOL audioLeg = NO;
    @try {
        NSString *base = [downloadID respondsToSelector:@selector(hasSuffix:)]
                       ? (NSString *)downloadID : [downloadID description] ?: @"";
        NSString *path = [filePath respondsToSelector:@selector(hasSuffix:)]
                       ? (NSString *)filePath : [filePath description] ?: @"";
        NSInteger leg = UYTLegFromName(base);
        if (leg < 0) leg = UYTLegFromName(path);
        if (leg >= 0) {
            audioLeg = (leg == 1);
        } else {
            // Legacy substring probe, with the video ID stripped first so an ID
            // like "...Video..." cannot decide the leg.
            NSString *vidStr = [videoID description] ?: @"";
            NSString *b = vidStr.length ? [base stringByReplacingOccurrencesOfString:vidStr withString:@""] : base;
            NSString *p = vidStr.length ? [path stringByReplacingOccurrencesOfString:vidStr withString:@""] : path;
            if ([b rangeOfString:@"Video"].location != NSNotFound ||
                [p rangeOfString:@"Video"].location != NSNotFound) {
                audioLeg = NO;
            } else if ([b rangeOfString:@"Audio"].location != NSNotFound ||
                       [p rangeOfString:@"Audio"].location != NSNotFound) {
                audioLeg = YES;
            }
        }

        // uYouItem derives its own tmpAudioPath/cachedAudioPath (…_Audio.webm)
        // from audioFormat, while isDownloadFinished gates on those names.
        // Renaming only the DownloadItem paths desyncs the two and uYou never
        // finalizes the leg (observed: both rename variants stall forever).
        // Keep uYou's names; AVFoundation is handled downstream by the
        // content-sniffed mp4→m4a copy in addMetadata/merge.
        if (leg < 0 && [url isKindOfClass:[NSString class]]) {
            audioLeg = audioLeg || UYTURLLooksAudio([NSURL URLWithString:url]);
        }
        BOOL audioMP4 = UYTResolvedAudioIsMP4([videoID description]);

        objc_setAssociatedObject(self, UYTDownloadItemAudioLegKey, @(audioLeg),
                                 OBJC_ASSOCIATION_RETAIN);
        UYTDebugInfo(@"[UYTPipeline] DownloadItem init vid=%@ downloadID=%@ file=%@ cached=%@ title=%@ leg=%@ audioMP4=%d",
                     videoID, downloadID, filePath, cachedPath, [uYouItem valueForKey:@"title"],
                     audioLeg ? @"AUDIO" : @"VIDEO", audioMP4);
    } @catch (NSException *e) {
        UYTDebugInfo(@"[UYTPipeline] DownloadItem init vid=%@ (detail lookup failed: %@)", videoID, e.reason ?: e);
    }

    if ((audioLeg || UYTIsAudioOnly([videoID description])) &&
        (![url isKindOfClass:[NSString class]] || ![url length])) {
        NSString *source = [url isKindOfClass:[NSURL class]] ? [url absoluteString] : nil;
        url = source.length ? source : UYTResumableUnresolvedAudioURL().absoluteString;
    }
    return %orig(videoID, uYouItem, downloadID, url, filePath, cachedPath, type);
}

- (void)setRemoteURL:(NSURL *)url {
    NSString *vid = self.videoID ?: @"";
    if (!vid.length) {
        %orig;
        return;
    }

    // The audio leg and audio-only requests take the audio stream; only the
    // video leg/muxed requests may take the muxed/video stream.
    BOOL isAudioLeg = UYTPipelineItemIsAudioLeg(self);
    BOOL audioOnly = UYTIsAudioOnly(vid);
    if (UYTResumableCanLoadURL(url)) UYTRegisterRemoteURLForVideoID(vid, url.absoluteString);

    // A source the healer verified (or the SABR capture file): use it as is.
    NSURL *forced = objc_getAssociatedObject(self, UYTForcedRemoteURLKey);
    if (forced) {
        objc_setAssociatedObject(self, UYTForcedRemoteURLKey, nil, OBJC_ASSOCIATION_RETAIN);
        UYTRegisterRemoteURLForVideoID(vid, forced.absoluteString);
        UYTDebugInfo(@"[UYTPipeline] %@ leg %@ -> verified source itag=%@ client=%@",
                     (isAudioLeg || audioOnly) ? @"audio" : @"video", vid, UYTURLItag(forced),
                     forced.isFileURL ? @"file" : (UYTPipelineClientNameForMediaURL(forced) ?: @"?"));
        %orig(forced);
        return;
    }

    // Pick from the full resolved list: the itag uYou asked for (or AAC for
    // the audio leg), from a client that serves direct links. The old path
    // below handed the video leg the 360p muxed stream whenever it existed.
    NSArray<UYTStreamFormat *> *stored = UYTStoredFormats(vid);
    if (stored.count) {
        NSInteger want = [UYTURLItag(url) integerValue];
        NSSet<NSString *> *excluded = nil;
        @synchronized (self) { excluded = [UYTPipelineExcludedSourcesForItem(self) copy]; }
        UYTStreamFormat *pick = UYTCandidateFormats(stored, isAudioLeg || audioOnly, want, excluded).firstObject;
        NSURL *pickURL = pick.url.length ? [NSURL URLWithString:pick.url] : nil;
        if (pickURL) {
            UYTRegisterRemoteURLForVideoID(vid, pick.url);
            UYTDebugInfo(@"[UYTPipeline] %@ leg %@: asked itag=%ld -> %@ via %@",
                         (isAudioLeg || audioOnly) ? @"audio" : @"video", vid, (long)want,
                         UYTFormatDesc(pick), UYTPipelineClientNameForMediaURL(pickURL) ?: @"?");
            %orig(pickURL);
            return;
        }
    }

    NSString *working = (isAudioLeg || audioOnly) ? UYTAudioOnlyURL(vid) : UYTGetResolvedURL(vid);
    if (working.length) {
        NSURL *fixed = [NSURL URLWithString:working];
        if (UYTResumableCanLoadURL(fixed)) {
            UYTRegisterRemoteURLForVideoID(vid, working);
            if (isAudioLeg || audioOnly) {
                UYTDebugInfo(@"[UYTPipeline] audio leg %@ -> audio stream itag=%@ host=%@",
                             vid, UYTURLItag(fixed), fixed.host);
            } else {
                UYTDebugInfo(@"[UYTPipeline] swapped broken task URL -> innertube itag=%@ host=%@ for %@",
                             UYTURLItag(fixed), fixed.host, vid);
            }
            %orig(fixed);
            return;
        }
    }

    if (isAudioLeg || audioOnly) {
        if (!UYTResumableCanLoadURL(url)) {
            UYTDebugWarn(@"[UYTPipeline] %@ audio URL missing or unsupported (scheme=%@) - resolving a replacement",
                         vid, url.scheme ?: @"none");
            %orig(UYTResumableUnresolvedAudioURL());
            return;
        }

        // The innertube refresh is async and frequently loses the race with
        // uYou's own setRemoteURL:. uYou's URL is fine for this leg as long
        // as it really is an audio stream, so only refuse muxed/video URLs.
        if (UYTURLLooksAudio(url)) {
            UYTDebugInfo(@"[UYTPipeline] %@ %@: no resolved audio yet, keeping uYou's audio URL itag=%@",
                         isAudioLeg ? @"audio leg" : @"audio-only request", vid, UYTURLItag(url));
            %orig;
            return;
        }
        // The resolved store can be empty for a moment while the refresh task is
        // still running. Refusing here produced a 0-byte audio leg (#1030), so
        // trust uYou's URL as the last resort instead. If it is muxed, the ffmpeg
        // conversion extracts its audio track with -map 0:a:0.
        UYTDebugWarn(@"[UYTPipeline] %@ %@ has no resolved audio URL - using uYou's URL %@",
                     isAudioLeg ? @"audio leg" : @"audio-only request", vid,
                     url.path.length ? url.path : @"(nil)");
        %orig;
        return;
    }

    %orig;
}

- (void)createDownloadTask {
    @try {
        NSURL *remote = self.remoteURL;
        if (self.videoID.length && !UYTResumableCanLoadURL(remote) &&
            (UYTPipelineItemIsAudioLeg(self) || UYTIsAudioOnly(self.videoID))) {
            // A restored item may still have an invalid URL, and a prefetch
            // might have finished since the item was initialized.
            self.remoteURL = remote;
            remote = self.remoteURL;
        }
        // Make the URL known to the resumable layer before the task exists.
        UYTResumableRegisterDownloadURL(self.videoID, [remote isKindOfClass:[NSURL class]] ? remote : nil);
        UYTDebugInfo(@"[UYTPipeline] createDownloadTask vid=%@ itag=%@ host=%@ file=%@ cached=%@",
                     self.videoID ?: @"(nil)", UYTURLItag(remote),
                     remote ? remote.host : @"(nil)",
                     [self valueForKey:@"filePath"], [self valueForKey:@"cachedPath"]);
    } @catch (NSException *e) {}

    UYTResumableCreateTaskForItem(self, ^{ %orig; });

    @try {
        id task = nil;
        @try { task = [self valueForKey:@"downloadTask"]; } @catch (NSException *e) {}
        if ([task isKindOfClass:[NSURLSessionTask class]]) UYTResumableTrackTask(self, task);
        UYTDebugInfo(@"[UYTPipeline] createDownloadTask %@ status=%@ error=%@",
                     task ? @"started" : @"NO TASK",
                     [self valueForKey:@"status"], [self valueForKey:@"error"]);
    } @catch (NSException *e) {}
}

static void *UYTProgressLogKey = &UYTProgressLogKey;

- (void)updateProgress {
    // Bytes the resumable engine holds on disk, in any order, instead of the
    // contiguous prefix uYou's own progress block sees.
    if (!UYTResumableApplyProgress(self)) return;
    %orig;
    @try {
        id prog = [self valueForKey:@"progress"];
        double pv = [prog respondsToSelector:@selector(doubleValue)] ? [prog doubleValue] : -1.0;
        BOOL edge = pv < 0.001 || pv > 0.999;
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        NSNumber *last = objc_getAssociatedObject(self, UYTProgressLogKey);
        if (last && !edge && (now - last.doubleValue) < 2.0) return;
        objc_setAssociatedObject(self, UYTProgressLogKey, @(now), OBJC_ASSOCIATION_RETAIN);
        UYTDebugInfo(@"[UYTPipeline] progress vid=%@ p=%.2f total=%@ dl=%@ status=%@ error=%@",
                     self.videoID ?: @"(nil)", pv,
                     [self valueForKey:@"totalSize"], [self valueForKey:@"downloadedSize"],
                     [self valueForKey:@"status"], [self valueForKey:@"error"]);
    } @catch (NSException *e) {}
}
%end

%ctor {
    %init;
}

