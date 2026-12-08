#import "uYouPlus.h"
#import "uYouPatches.h"
#import "UYTMediaKit.h"
#import "DownloadPipeline.h"
#import "UYTFileSize.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// ---------------------------------------------------------------------------
// UYTLog compat
// ---------------------------------------------------------------------------
#if __has_include("UYTLog.h")
#import "UYTLog.h"
#define UYTPatchInfo(fmt, ...) do { UYTDebugInfo(fmt, ##__VA_ARGS__); HBLogInfo(fmt, ##__VA_ARGS__); } while (0)
#define UYTPatchWarn(fmt, ...) do { UYTDebugWarn(fmt, ##__VA_ARGS__); HBLogWarn(fmt, ##__VA_ARGS__); } while (0)
#define UYTPatchErr(fmt, ...)  do { UYTDebugErr(fmt, ##__VA_ARGS__);  HBLogError(fmt, ##__VA_ARGS__); } while (0)
#else
#define UYTPatchInfo(fmt, ...) HBLogInfo(fmt, ##__VA_ARGS__)
#define UYTPatchWarn(fmt, ...) HBLogWarn(fmt, ##__VA_ARGS__)
#define UYTPatchErr(fmt, ...)  HBLogError(fmt, ##__VA_ARGS__)
#endif

# pragma mark - uYou Patches
// Fixes below carry the issue number they address in the comment above them.

// Shared access group / sideloading utilities
static NSString *uYouAccessGroupIDInternal() {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
                           (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
                           @"bundleSeedID", kSecAttrAccount,
                           @"", kSecAttrService,
                           (id)kCFBooleanTrue, kSecReturnAttributes,
                           nil];
    CFDictionaryRef result = nil;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
        if (status != errSecSuccess) {
            return nil;
        }
    }
    NSString *accessGroup = [(__bridge NSDictionary *)result objectForKey:(__bridge NSString *)kSecAttrAccessGroup];
    if (accessGroup) {
        NSArray *components = [accessGroup componentsSeparatedByString:@"."];
        if (components.count >= 2) {
            return components[0];
        }
    }
    return accessGroup;
}

static BOOL uYouIsSideStoreInternal() {
    NSString *accessGroup = uYouAccessGroupIDInternal();
    if (accessGroup && ![accessGroup isEqualToString:@""]) {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        NSString *embeddedProfile = [bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:embeddedProfile]) {
            NSData *profileData = [NSData dataWithContentsOfFile:embeddedProfile];
            if (profileData) {
                NSString *profileString = [[NSString alloc] initWithData:profileData encoding:NSASCIIStringEncoding];
                if ([profileString containsString:@"SideStore"] || [profileString containsString:@"sidestore"]) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

NSString *uYouAccessGroupID() {
    return uYouAccessGroupIDInternal();
}

BOOL uYouIsSideStore() {
    return uYouIsSideStoreInternal();
}

// ============================================================================
// MARK: - Core uYou Fixes
// ============================================================================

%group gYouFixes

// Workaround for qnblackcat/uYouPlus#10 - Prevent crash on nil traitCollection
%hook UIViewController
- (UITraitCollection *)traitCollection {
    @try {
        return %orig;
    } @catch(NSException *e) {
        return [UITraitCollection currentTraitCollection];
    }
}
%end

// Fix stretched artwork in uYou's player view - https://github.com/MiRO92/uYou-for-YouTube/issues/287
%hook ArtworkImageView
- (id)imageView {
    UIImageView *imageView = %orig;
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    // Make artwork a bit bigger
    UIView *artworkImageView = imageView.superview;
    if (artworkImageView != nil && !artworkImageView.translatesAutoresizingMaskIntoConstraints) {
        [artworkImageView.leftAnchor constraintEqualToAnchor:artworkImageView.superview.leftAnchor constant:16].active = YES;
        [artworkImageView.rightAnchor constraintEqualToAnchor:artworkImageView.superview.rightAnchor constant:-16].active = YES;
    }
    return imageView;
}
%end

// Fix navigation bar showing a lighter grey with default dark mode
// https://github.com/therealFoxster/uYouPlus/commit/8db8197
%hook YTCommonColorPalette
- (UIColor *)brandBackgroundSolid {
    BOOL darkPageStyle = NO;
    if ([self respondsToSelector:@selector(pageStyle)]) {
        darkPageStyle = (self.pageStyle == 1);
    } else {
        darkPageStyle = (UITraitCollection.currentTraitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    return darkPageStyle ? [UIColor colorWithRed:0.05882352941176471 green:0.05882352941176471 blue:0.05882352941176471 alpha:1.0] : %orig;
}
%end

// Fix uYou's appearance not updating if the app is backgrounded
static DownloadsPagerVC *downloadsPagerVC;
static NSUInteger selectedTabIndex;
%hook DownloadsPagerVC
- (id)init {
    downloadsPagerVC = %orig;
    return downloadsPagerVC;
}
- (void)viewPager:(id)viewPager didChangeTabToIndex:(NSUInteger)arg1 fromTabIndex:(NSUInteger)arg2 {
    %orig; selectedTabIndex = arg1;
}
%end
static void refreshUYouAppearance() {
    if (!downloadsPagerVC) return;
    @try {
    [downloadsPagerVC updatePageStyles];
    for (UIViewController *vc in [downloadsPagerVC viewControllers]) {
        if ([vc isKindOfClass:%c(DownloadingVC)]) {
            [(DownloadingVC *)vc updatePageStyles];
            for (UITableViewCell *cell in [(DownloadingVC *)vc tableView].visibleCells)
                if ([cell isKindOfClass:%c(DownloadingCell)])
                    [(DownloadingCell *)cell updatePageStyles];
        }
        else if ([vc isKindOfClass:%c(DownloadedVC)]) {
            [(DownloadedVC *)vc updatePageStyles];
            for (UITableViewCell *cell in [(DownloadedVC *)vc tableView].visibleCells)
                if ([cell isKindOfClass:%c(DownloadedCell)])
                    [(DownloadedCell *)cell updatePageStyles];
        }
    }
    for (UIView *subview in [downloadsPagerVC view].subviews) {
        if ([subview isKindOfClass:[UIScrollView class]]) {
            UIScrollView *tabs = (UIScrollView *)subview;
            NSUInteger i = 0;
            for (UIView *item in tabs.subviews) {
                if ([item isKindOfClass:[UILabel class]]) {
                    UILabel *tabLabel = (UILabel *)item;
                    if (i == selectedTabIndex) {} // Selected tab should be excluded
                    else [tabLabel setTextColor:[UILabel _defaultColor]];
                    i++;
                }
            }
        }
    }
    } @catch (NSException *e) {
        UYTPatchWarn(@"[uYouPatches] refreshUYouAppearance failed: %@", e);
    }
}
%hook UIViewController
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ refreshUYouAppearance(); });
}
%end

// Prevent uYou's playback from colliding with YouTube's
%hook PlayerVC
- (void)close {
    %orig;
    [[%c(PlayerManager) sharedInstance] setSource:nil];
}
%end
// Temporarily disable uYou's bouncy animation cause it's buggy
%hook SSBouncyButton
- (void)beginShrinkAnimation {}
- (void)beginEnlargeAnimation {}
%end

// Fix uYou download dialog image + label spacing
%hook GOODialogView
- (id)imageView {
    UIImageView *imageView = %orig;
    UILabel *dialogTitleLabel = nil;
    @try { dialogTitleLabel = [self valueForKey:@"titleLabel"]; } @catch (NSException *e) {}
    if ([dialogTitleLabel.text containsString:@"uYou\n"]) {
        // Load icon_clipped.png from uYouBundle.bundle
        NSString *bundlePath = [[NSBundle mainBundle] pathForResource:@"uYouBundle" ofType:@"bundle"];
        NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
        NSString *iconPath = [bundle pathForResource:@"icon_clipped" ofType:@"png"];
        UIImage *icon = [UIImage imageWithContentsOfFile:iconPath];
        [imageView setImage:icon];
        // Resize image to 30x30
        CGSize size = CGSizeMake(30, 30);
        UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
        [icon drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *resizedImage = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        [imageView setImage:resizedImage];
    }
    return imageView;
}
// Increase space between uYou label and video title
- (id)titleLabel {
    UILabel *titleLabel = %orig;
    if ([titleLabel.text containsString:@"uYou\n"] &&
        ![titleLabel.text containsString:@"uYou\n\n"]
    ) {
        NSString *text = [titleLabel.text stringByReplacingOccurrencesOfString:@"uYou\n" withString:@"uYou\n\n"];
        [titleLabel setText:text];
    }
    return titleLabel;
}
%end

%end // gYouFixes

// Fix uYou varispeed controller fallback.
%group gVarispeedFallbackFix
%hook YTPlayerViewController
- (id)varispeedController {
    id controller = %orig;
    if (controller == nil && [self respondsToSelector:@selector(overlayManager)]) {
        @try {
            id overlayManager = [self overlayManager];
            if (overlayManager && [overlayManager respondsToSelector:@selector(varispeedController)])
                controller = [overlayManager varispeedController];
        } @catch (NSException *e) {
            UYTPatchWarn(@"[uYouPatches] varispeedController fallback failed: %@", e);
        }
    }
    return controller;
}
%end
%end // gVarispeedFallbackFix

// uYou Download Fixes (#948, #70, #520, #241, #814, #813, #735)

%group gYouDownloadFixes

// --- Background Download Session Support (#70, #159) ---
%hook DownloadsManager
- (void)setupURLSessionConfiguration {
    %orig;
}
%end

// --- Prevent Idle Timer During Downloads (#813) ---
static BOOL uYouDownloadIsActive = NO;
static NSInteger uYouActiveDownloadCount = 0;
static NSTimer *uYouIdleCheckTimer = nil;

// Is anything in uYou's downloading list still working (downloading, waiting
// for an automatic restart, or converting)? Paused items do not count.
// Unknown layout -> assume yes, i.e. keep the old behaviour.
static BOOL UYTAnyDownloadInProgress(void) {
    @try {
        Class mgrClass = NSClassFromString(@"DownloadsManager");
        id mgr = [mgrClass respondsToSelector:@selector(sharedInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(mgrClass, @selector(sharedInstance)) : nil;
        if (!mgr) return YES;
        for (NSString *k in @[@"downloadItemsArray", @"activeDownloadItems", @"downloadingItems"]) {
            id list = nil;
            @try { list = [mgr valueForKey:k]; } @catch (NSException *e) { list = nil; }
            if (![list isKindOfClass:[NSArray class]]) continue;
            for (id item in (NSArray *)list) {
                BOOL paused = NO;
                @try { paused = [[item valueForKey:@"isPaused"] boolValue]; } @catch (NSException *e) { paused = NO; }
                if (!paused) return YES;
            }
            return NO;
        }
    } @catch (NSException *e) {}
    return YES;
}

// Before: the idle timer was disabled on the first download and only ever
// re-enabled when the app went to the background, so the screen never
// auto-locked again. Now it is re-enabled once nothing is left to do.
static void UYTArmIdleTimerCheck(void) {
    if (uYouIdleCheckTimer) return;
    uYouIdleCheckTimer = [NSTimer scheduledTimerWithTimeInterval:20.0 repeats:YES block:^(NSTimer *timer) {
        if (UYTAnyDownloadInProgress()) return;
        [timer invalidate];
        uYouIdleCheckTimer = nil;
        uYouDownloadIsActive = NO;
        uYouActiveDownloadCount = 0;
        [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
        UYTPatchInfo(@"%@", @"[uYouPatches] downloads finished - screen auto-lock re-enabled");
    }];
}

// --- WebM Audio Format Fix (#771, #465, #814) ---
static BOOL uYouConvertWebmAudioToM4a(NSString *webmPath, NSString *m4aPath) {
    if (!webmPath || !m4aPath) return NO;

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:webmPath]) return NO;
    if ([webmPath isEqualToString:m4aPath]) return NO;

    if (!UYTFFConvertWebmAudioToM4a(webmPath, m4aPath)) {
        UYTPatchWarn(@"[uYouPatches] WebM to M4A conversion failed: %@", webmPath);
        return NO;
    }

    AVURLAsset *check = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:m4aPath] options:nil];
    AVAssetTrack *audioTrack = [[check tracksWithMediaType:AVMediaTypeAudio] firstObject];
    unsigned long long fileSize = [[fm attributesOfItemAtPath:m4aPath error:nil] fileSize];
    if (audioTrack && CMTimeCompare(check.duration, kCMTimeZero) > 0) {
        UYTPatchInfo(@"[uYouPatches] WebM->M4A conversion succeeded: %@ (%llu bytes, %.1fs)",
                     m4aPath, fileSize, CMTimeGetSeconds(check.duration));
        return YES;
    }
    UYTPatchWarn(@"[uYouPatches] WebM->M4A output exists but has no valid audio track/duration: %@", m4aPath);
    [fm removeItemAtPath:m4aPath error:nil];
    return NO;
}

// Point uYouItem's tmpAudioPath at the converted m4a via audioFormat (#1010:
// tmpAudioPath has no setter, so KVC on it throws NSUnknownKeyException).
static BOOL UYTPointItemAtConvertedAudio(id uyouItem, NSString *m4aPath) {
    @try {
        [uyouItem setValue:@"m4a" forKey:@"audioFormat"];
        NSString *now = [uyouItem valueForKey:@"tmpAudioPath"];
        if (![now isEqualToString:m4aPath]) {
            UYTPatchWarn(@"[uYouPatches] tmpAudioPath is %@ after conversion, expected %@", now, m4aPath);
            return NO;
        }
        UYTPatchInfo(@"[uYouPatches] item now points at converted audio %@", m4aPath);
        return YES;
    } @catch (NSException *e) {
        UYTPatchWarn(@"[uYouPatches] could not point item at converted audio: %@", e);
        return NO;
    }
}

%hook DownloadsManager
- (void)getLinksLocallyPlayerItem:(id)item videoID:(id)videoID sourceView:(id)sourceView isShorts:(BOOL)isShorts {
    // Prefetch working stream URLs (#1010): setRemoteURL: in DownloadPipeline.xm
    // swaps any broken URL for the resolved one. Best case fixes the HTTP 400
    // dead end; worst case uYou keeps its own URL.
    if (videoID) {
        @try {
            NSString *vid = [NSString stringWithFormat:@"%@", videoID];
            if (vid.length) UYTRefreshResolvedURLsForVideo(vid);
        } @catch (NSException *e) {
            UYTPatchWarn(@"[uYouPatches] resolved-URL refresh failed: %@", e);
        }
    }
    %orig;
    uYouActiveDownloadCount++;
    if (!uYouDownloadIsActive) {
        uYouDownloadIsActive = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
        });
    }
    dispatch_async(dispatch_get_main_queue(), ^{ UYTArmIdleTimerCheck(); });
}
%end

// --- uYou's own converter ("Conversion failed with code %d") ---
// uYou.dylib's bundled old MobileFFmpeg can't decode webm/opus, so log calls
// so a report shows what the converter was handed before it fails with rc != 0.
%hook DownloadsManager
- (int)convertVideo:(id)video toAudio:(id)audio {
    @try {
        NSString *videoDesc = video ? [NSString stringWithFormat:@"%@ (%@)", NSStringFromClass([video class]), video] : @"(nil)";
        NSString *audioDesc = audio ? [NSString stringWithFormat:@"%@ (%@)", NSStringFromClass([audio class]), audio] : @"(nil)";
        UYTPatchInfo(@"[uYouPatches] convertVideo:toAudio: called video=%@ audio=%@", videoDesc, audioDesc);
    } @catch (NSException *e) {
        UYTPatchWarn(@"[uYouPatches] convertVideo:toAudio: arg description failed: %@", e);
    }
    int rc = %orig;
    @try {
        UYTPatchInfo(@"[uYouPatches] convertVideo:toAudio: rc=%d", rc);
    } @catch (NSException *e) {}
    return rc;
}
%end

// --- Format Detection Fallback (#735, #814, #520) ---
%hook uYouItem
- (BOOL)isMP4 {
    BOOL origResult = %orig;
    if (origResult) return YES;

    NSString *typeAndQuality = [self valueForKey:@"typeAndQuality"];
    if (!typeAndQuality) {
        typeAndQuality = self.qualityLabel;
    }

    if (typeAndQuality) {
        NSString *lower = [typeAndQuality lowercaseString];
        if ([lower containsString:@"audio"] ||
            [lower containsString:@"mp4a"] ||
            [lower containsString:@"mp4v"] ||
            [lower containsString:@"mp4"] ||
            [lower containsString:@"avc1"] ||
            [lower containsString:@"video/mp4"]) {
            return YES;
        }
    }

    NSString *filePath = self.filePath;
    if (filePath) {
        return [[filePath pathExtension] isEqualToString:@"mp4"];
    }

    return NO;
}
%end

// Keep media finalization separate from network concurrency. Both leg
// callbacks can see the same pair of inputs and attempt to merge them.
static NSString * const UYTFinalizationErrorDomain = @"UYTDownloadFinalization";

static BOOL UYTContainsPlayableMedia(NSString *path, BOOL video) {
    if (!path.length || !UYTSizeOfFile(path)) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    CMTime duration = asset.duration;
    return CMTIME_IS_NUMERIC(duration) && CMTimeCompare(duration, kCMTimeZero) > 0 &&
        [asset tracksWithMediaType:AVMediaTypeAudio].count > 0 &&
        (!video || [asset tracksWithMediaType:AVMediaTypeVideo].count > 0);
}

static void UYTFinalizationFailed(DownloadItem *item, uYouItem *media, NSString *reason) {
    item.error = [NSError errorWithDomain:UYTFinalizationErrorDomain code:-1
                                 userInfo:@{NSLocalizedDescriptionKey: reason}];
    item.status = 6;
    media.isConverting = NO;
    media.conversionInfoText = reason;
    [item updateProgress];
    UYTPatchWarn(@"[UYTFinalize] %@: %@", item.videoID, reason);
}

static void UYTMuxVideoDownload(DownloadsManager *manager, DownloadItem *item, uYouItem *media,
                                NSMutableDictionary *executions) {
    static NSMutableSet<NSString *> *activePaths;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        activePaths = [NSMutableSet set];
        queue = dispatch_queue_create("uyt.download.finalization", DISPATCH_QUEUE_SERIAL);
    });

    NSString *dest = media.filePath;
    NSString *nativeOutput = media.tmpMP4Path;
    NSString *video = media.tmpVideoPath;
    NSString *audio = media.tmpAudioPath;
    if (!dest.length || !nativeOutput.length || !UYTSizeOfFile(video) || !UYTSizeOfFile(audio)) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([activePaths containsObject:dest]) return;
        for (DownloadItem *leg in manager.downloadItemsArray) {
            if (leg.uYouItem == media && leg.status != 2) return;
        }
        [activePaths addObject:dest];
        media.isConverting = YES;
        media.conversionInfoText = @"Combining video and audio";
        [item updateProgress];
        dispatch_async(queue, ^{
            NSString *name = [NSString stringWithFormat:@"uyt-merge-%@.mp4", NSUUID.UUID.UUIDString];
            NSString *stage = [dest.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
            BOOL existing = UYTContainsPlayableMedia(dest, YES);
            BOOL prepared = existing || (UYTFFSmartRemuxToMP4(video, audio, stage) && UYTContainsPlayableMedia(stage, YES));
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL success = prepared;
                NSFileManager *files = NSFileManager.defaultManager;
                BOOL stillQueued = NO;
                for (DownloadItem *queued in manager.downloadItemsArray) {
                    if (queued.uYouItem == media) { stillQueued = YES; break; }
                }
                if (!stillQueued || item.status == 3) {
                    [activePaths removeObject:dest];
                    [files removeItemAtPath:stage error:nil];
                    media.isConverting = NO;
                    return;
                }

                NSError *err = nil;
                if (success && !existing && [files fileExistsAtPath:dest]) {
                    success = [files replaceItemAtURL:[NSURL fileURLWithPath:dest]
                                       withItemAtURL:[NSURL fileURLWithPath:stage] backupItemName:nil
                                              options:0 resultingItemURL:nil error:&err];
                } else if (success && !existing) {
                    success = [files moveItemAtPath:stage toPath:dest error:&err];
                }

                if (!success) {
                    [activePaths removeObject:dest];
                    [files removeItemAtPath:stage error:nil];
                    UYTFinalizationFailed(item, media, err.localizedDescription ?: @"Could not combine the downloaded tracks");
                    return;
                }

                // With its intermediate outputs absent, the native callback
                // registers the file already installed at filePath. Leave
                // both source tracks available until registration succeeds.
                [files removeItemAtPath:nativeOutput error:nil];
                if ([media respondsToSelector:@selector(tmpMKVPath)] && media.tmpMKVPath.length) {
                    [files removeItemAtPath:media.tmpMKVPath error:nil];
                }
                static long long nextExecutionID = -1;
                long long executionID = nextExecutionID--;
                NSString *key = [NSString stringWithFormat:@"%lld", executionID];
                executions[key] = media;
                [manager executeCallback:executionID :0];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    [activePaths removeObject:dest];
                    [executions removeObjectForKey:key];
                    if (![manager.downloadItemsArray containsObject:item]) {
                        [files removeItemAtPath:audio error:nil];
                        [files removeItemAtPath:video error:nil];
                    } else if (item.status != 3) {
                        UYTFinalizationFailed(item, media, @"Could not register the completed video");
                    }
                });
            });
        });
    });
}

static BOOL UYTFinalizeMP4(DownloadsManager *manager, DownloadItem *item) {
    uYouItem *media = item.uYouItem;
    if (![manager respondsToSelector:@selector(executeCallback::)] ||
        ![media respondsToSelector:@selector(tmpMP4Path)] ||
        ![media.filePath.pathExtension.lowercaseString isEqualToString:@"mp4"]) return NO;
    id executions = [manager valueForKey:@"ffmpegExecutions"];
    if (![executions isKindOfClass:NSMutableDictionary.class]) return NO;
    UYTMuxVideoDownload(manager, item, media, executions);
    return YES;
}

%hook DownloadsManager

- (void)addMetadataToAudioForDownloadItem:(DownloadItem *)item {
    uYouItem *media = item.uYouItem;
    NSString *audio = media.tmpAudioPath;
    if (!UYTSizeOfFile(audio)) {
        UYTFinalizationFailed(item, media, @"The downloaded audio file is missing");
        return;
    }
    if ([audio.pathExtension.lowercaseString isEqualToString:@"webm"]) {
        NSString *m4a = [audio.stringByDeletingPathExtension stringByAppendingPathExtension:@"m4a"];
        if (!uYouConvertWebmAudioToM4a(audio, m4a) || !UYTPointItemAtConvertedAudio(media, m4a)) {
            UYTFinalizationFailed(item, media, @"Could not prepare the downloaded audio");
            return;
        }
    }
    @try {
        %orig;
    } @catch (NSException *error) {
        UYTFinalizationFailed(item, media, @"Could not save the downloaded audio metadata");
    }
}

- (void)mergeAudioWithVideoForDownloadItem:(DownloadItem *)item {
    if (!UYTFinalizeMP4(self, item)) %orig;
}

- (void)mergeAudioWithMP4VideoForDownloadItem:(DownloadItem *)item {
    if (!UYTFinalizeMP4(self, item)) %orig;
}

- (void)resumeDownloadWithDownloadIdentifier:(id)identifier {
    DownloadItem *item = [self downloadItemForIdentifier:identifier];
    uYouItem *media = item.uYouItem;
    if (item.status == 6 && [item.error.domain isEqualToString:UYTFinalizationErrorDomain] && [media isDownloadFinished]) {
        item.error = nil;
        item.status = 2;
        if (media.type == 0) [self addMetadataToAudioForDownloadItem:item];
        else [self mergeAudioWithVideoForDownloadItem:item];
        return;
    }
    %orig;
}

%end

// --- Idle Timer Restore on App Background (#813) ---
%hook YTAppDelegate
- (void)applicationDidEnterBackground:(UIApplication *)application {
    if (uYouDownloadIsActive) {
        uYouDownloadIsActive = NO;
        uYouActiveDownloadCount = 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            [uYouIdleCheckTimer invalidate];
            uYouIdleCheckTimer = nil;
            [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
        });
    }
    %orig;
}
%end

%end // gYouDownloadFixes

// --- Speed overlay / auto-fullscreen regressions (#795, #681) ---
%group gYouSpeedFixes

// Persistent playback rate storage
static float uYouSavedPlaybackRate = 0.0f;

// When the current video was activated. YouTube resets the rate to 1.0 while
// it brings up a NEW video; that reset must not overwrite the user's speed.
// A 1.0 outside that window is the user choosing normal speed and must stick
// (previously 1x could never be selected again: every 1.0 was "repaired").
static CFAbsoluteTime uYouLastVideoActivation = 0;
static const CFTimeInterval kUYTVideoSwitchWindow = 3.0;

static BOOL UYTInVideoSwitchWindow(void) {
    return uYouLastVideoActivation > 0 &&
           (CFAbsoluteTimeGetCurrent() - uYouLastVideoActivation) < kUYTVideoSwitchWindow;
}

static void UYTSavePlaybackRate(float rate) {
    if (rate <= 0.0f) return;
    uYouSavedPlaybackRate = rate;
    [[NSUserDefaults standardUserDefaults] setFloat:rate forKey:@"uYouSavedPlaybackRate"];
}

// --- Prevent Speed Reset During Video Transitions (#681) ---
%hook YTMainAppVideoPlayerOverlayViewController
- (void)setPlaybackRate:(CGFloat)rate {
    %orig(rate);

    if (rate != 1.0f) {
        UYTSavePlaybackRate((float)rate);
    } else if (!UYTInVideoSwitchWindow()) {
        // Explicit 1x from the speed menu: remember it, so nothing below
        // re-applies the old speed.
        UYTSavePlaybackRate(1.0f);
    }
}

- (CGFloat)currentPlaybackRate {
    CGFloat rate = %orig;

    // Rate 1.0 with a saved non-1.0 rate right after a video switch means the
    // system reset it; re-apply.
    if (rate == 1.0f && uYouSavedPlaybackRate > 0.0f && uYouSavedPlaybackRate != 1.0f) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                [self setPlaybackRate:uYouSavedPlaybackRate];
            } @catch (NSException *e) {
                UYTPatchWarn(@"[uYouPatches] Failed to restore playback rate: %@", e);
            }
        });
    }

    return rate;
}
%end

// --- Enforce Speed on Player VC Level (#681, #795) ---
%hook YTPlayerViewController
- (void)setPlaybackRate:(float)rate {
    %orig(rate);
    if (rate != 1.0f) {
        UYTSavePlaybackRate(rate);
    } else if (!UYTInVideoSwitchWindow()) {
        UYTSavePlaybackRate(1.0f);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);
    uYouLastVideoActivation = CFAbsoluteTimeGetCurrent();

    // Restore saved playback rate when player appears (on next runloop)
    float savedRate = [[NSUserDefaults standardUserDefaults] floatForKey:@"uYouSavedPlaybackRate"];
    if (savedRate > 0.0f && savedRate != 1.0f) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                [self setPlaybackRate:savedRate];
            } @catch (NSException *e) {
                UYTPatchWarn(@"[uYouPatches] Failed to restore playback rate on appear: %@", e);
            }
        });
    }
}
%end

// --- Hook the HAM Player to maintain rate (#681) ---
%hook HAMPlayerInternal
- (void)setRate:(float)rate {
    // Only a reset that happens while a new video is coming up is undone; a
    // 1.0 at any other time is the user's choice (or a pause/resume) and goes
    // through untouched.
    if (rate == 1.0f && uYouSavedPlaybackRate > 0.0f && uYouSavedPlaybackRate != 1.0f &&
        UYTInVideoSwitchWindow()) {
        float currentRate = [self rate];
        if (currentRate > 0.0f && currentRate != 1.0f) {
            %orig(uYouSavedPlaybackRate);
            return;
        }
    }
    %orig(rate);
}
%end

%end // gYouSpeedFixes

// #956: the native gear-menu speed picker goes through the varispeed
// delegate instead of the overlay/player-rate hooks, so persist that choice.
%group gVarispeedPersistence
%hook YTPlayerViewController
- (void)varispeedSwitchController:(id)controller didSelectRate:(float)rate {
    %orig;
    // A pick in the speed menu is always deliberate - 1x included, or the
    // old speed would be re-applied over the user's choice.
    UYTSavePlaybackRate(rate);
}
%end
%end // gVarispeedPersistence

// #956: current YouTube builds can route the same picker through the
// overlay manager's varispeed delegate, so persist that path too.
%group gVarispeedOverlayPersistence
%hook YTPlayerOverlayManager
- (void)varispeedSwitchController:(id)controller didSelectRate:(float)rate {
    %orig;
    // A pick in the speed menu is always deliberate - 1x included, or the
    // old speed would be re-applied over the user's choice.
    UYTSavePlaybackRate(rate);
}
%end
%end // gVarispeedOverlayPersistence

// Autoplay / next-video switches happen inside one player view, so
// viewDidAppear alone misses them. Registered only if this YouTube build has
// the callback.
%group gYouSpeedVideoSwitch
%hook YTPlayerViewController
- (void)playbackController:(id)playbackController didActivateVideo:(id)video withPlaybackData:(id)playbackData {
    uYouLastVideoActivation = CFAbsoluteTimeGetCurrent();
    %orig;
}
%end
%end

%group gYouFullscreenFixes

// --- Fix Swipe-to-Exit Fullscreen When Related Videos Disabled (#57) ---
// Note: shouldShowAutonavEndscreen is already hooked in uYouPlus.xm (gSection5).
// Ensure the fullscreen engagement overlay doesn't block gestures
// when related videos are disabled
%hook YTFullScreenEngagementOverlayController
- (BOOL)isEnabled {
    // When noSuggestedVideo is enabled, completely disable the overlay
    // so it never appears and can't block swipe-to-dismiss
    if (UYTHideSuggestedVideoEnabled()) {
        return NO;
    }

    // Also check repeatVideo - existing behavior
    return IS_ENABLED(@"repeatVideo") ? NO : %orig;
}
%end

// Prevent the "More Videos" / "Related Videos" overlay from blocking
// user interaction when it has no content to show
%hook YTFullScreenEngagementOverlayView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    // If noSuggestedVideo is enabled, pass touches through (don't consume them)
    if (UYTHideSuggestedVideoEnabled()) {
        [self.nextResponder touchesBegan:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (UYTHideSuggestedVideoEnabled()) {
        [self.nextResponder touchesMoved:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (UYTHideSuggestedVideoEnabled()) {
        [self.nextResponder touchesEnded:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (UYTHideSuggestedVideoEnabled()) {
        [self.nextResponder touchesCancelled:touches withEvent:event];
        return;
    }
    %orig;
}
%end

%end // gYouFullscreenFixes

// --- uYou "Reorder Tabs" integration ---------------------------------------
// Class is declared in uYouPlusThemes.h; category adds the init signature.
@interface settingsReorderTable (ReorderTabsIntegration)
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer;
@end

%group gReorderTabsIntegration
%hook settingsReorderTable
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer {
    if ([key isKindOfClass:[NSString class]] && [(NSString *)key isEqualToString:@"reorderedTabs"]) {
        @try {
            NSMutableArray *newItems = [items mutableCopy];
            NSMutableArray *newDefaults = [defaults mutableCopy];
            if (![newItems containsObject:@"Notifications"]) {
                [newItems addObject:@"Notifications"];
                [newDefaults addObject:@"FEnotifications_inbox"];
            }
            return %orig(title, newItems, newDefaults, key, header, footer);
        } @catch (NSException *e) {
            UYTPatchWarn(@"[uYouPatches] Reorder Tabs Notifications injection failed: %@", e);
        }
    }
    return %orig;
}
%end
%end

@interface YTFloatingPivotBarView : UIView
- (void)setRenderer:(id)renderer;
@end

// Private type for the item we inject. Keep uYou's historical 999 renderer
// alone so the legacy bar keeps whatever artwork uYou itself supplies.
static int const UYUPivotUYouIconType = 996;
static NSString * const UYUPivotUYouIdentifier = @"com.miro.uyou";
static NSString * const UYUPivotUYouLegacyIdentifier = @"uYou";
static NSString * const UYUPivotUYouTitle = @"uYou";

static id UYUPivotGet(id obj, NSString *name) {
    if (!obj || !name.length) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void UYUPivotSet(id obj, NSString *name, id value) {
    if (!obj || !name.length) return;
    SEL sel = NSSelectorFromString(name);
    if ([obj respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, value);
        return;
    }
    NSString *key = name;
    if ([key hasPrefix:@"set"] && key.length > 4) {
        key = [key substringFromIndex:3];
        if ([key hasSuffix:@":"]) key = [key substringToIndex:key.length - 1];
        key = [[key substringToIndex:1].lowercaseString stringByAppendingString:[key substringFromIndex:1]];
    }
    @try {
        [obj setValue:value forKey:key];
    } @catch (NSException *exception) {}
}

static void UYUPivotSetInt(id obj, NSString *name, int value) {
    if (!obj || !name.length) return;
    SEL sel = NSSelectorFromString(name);
    if ([obj respondsToSelector:sel]) {
        ((void (*)(id, SEL, int))objc_msgSend)(obj, sel, value);
        return;
    }
    NSString *key = name;
    if ([key hasPrefix:@"set"] && key.length > 4) {
        key = [key substringFromIndex:3];
        if ([key hasSuffix:@":"]) key = [key substringToIndex:key.length - 1];
        key = [[key substringToIndex:1].lowercaseString stringByAppendingString:[key substringFromIndex:1]];
    }
    @try {
        [obj setValue:@(value) forKey:key];
    } @catch (NSException *exception) {}
}

static NSArray *UYUPivotItems(id renderer, NSString **setterName) {
    static NSArray *getters;
    static NSArray *setters;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        getters = @[@"itemsArray", @"items", @"pivotBarItemsArray", @"pivotBarItems"];
        setters = @[@"setItemsArray:", @"setItems:", @"setPivotBarItemsArray:", @"setPivotBarItems:"];
    });
    for (NSUInteger i = 0; i < getters.count; i++) {
        id value = UYUPivotGet(renderer, getters[i]);
        if ([value isKindOfClass:NSArray.class]) {
            if (setterName) *setterName = setters[i];
            return value;
        }
    }
    return nil;
}

static NSString *UYUPivotToken(id item, NSUInteger depth) {
    if (!item || depth > 3) return @"";

    for (NSString *key in @[@"pivotIdentifier", @"tabIdentifier", @"browseId"]) {
        id value = UYUPivotGet(item, key);
        if ([value isKindOfClass:NSString.class] && [value length]) {
            return ((NSString *)value).lowercaseString;
        }
    }

    for (NSString *key in @[@"pivotBarItemRenderer", @"pivotBarIconOnlyItemRenderer", @"renderer", @"item", @"supportedRenderer"]) {
        id nested = UYUPivotGet(item, key);
        if (nested && nested != item) {
            NSString *token = UYUPivotToken(nested, depth + 1);
            if (token.length) return token;
        }
    }

    id endpoint = UYUPivotGet(item, @"navigationEndpoint") ?: UYUPivotGet(item, @"navEndpoint") ?: UYUPivotGet(item, @"_navEndpoint");
    id browse = UYUPivotGet(endpoint, @"browseEndpoint") ?: endpoint;
    id browseId = UYUPivotGet(browse, @"browseId");
    if ([browseId isKindOfClass:NSString.class] && [browseId length]) {
        return ((NSString *)browseId).lowercaseString;
    }
    return @"";
}

static BOOL UYUUsesIconOnlyPivotItems(NSArray *items) {
    NSUInteger iconOnlyCount = 0;
    NSUInteger fullCount = 0;
    for (id item in items) {
        if (UYUPivotGet(item, @"pivotBarIconOnlyItemRenderer")) iconOnlyCount++;
        else if (UYUPivotGet(item, @"pivotBarItemRenderer")) fullCount++;
    }
    return iconOnlyCount > fullCount;
}

static BOOL UYUIsUYouIdentifier(NSString *identifier) {
    NSString *token = identifier.lowercaseString;
    if (!token.length) return NO;
    return [token isEqualToString:UYUPivotUYouIdentifier.lowercaseString]
        || [token isEqualToString:UYUPivotUYouLegacyIdentifier.lowercaseString];
}

static NSString *UYUPivotTokenKey(NSString *token) {
    NSString *value = token.lowercaseString;
    if (!value.length) return nil;
    if ([value containsString:@"com.miro.uyou"] || [value isEqualToString:@"uyou"]) return @"uyou";
    if ([value containsString:@"fenotifications_inbox"] || [value isEqualToString:@"notifications"]) return @"fenotifications_inbox";
    if ([value containsString:@"feshorts"] || [value isEqualToString:@"shorts"]) return @"feshorts";
    if ([value containsString:@"feuploads"] || [value isEqualToString:@"create"]) return @"feuploads";
    if ([value containsString:@"feexplore"] || [value isEqualToString:@"explore"]) return @"feexplore";
    if ([value containsString:@"fesubscriptions"] || [value isEqualToString:@"subscriptions"]) return @"fesubscriptions";
    if ([value containsString:@"feaccount"] || [value containsString:@"library"] || [value isEqualToString:@"you"]) return @"feaccount";
    if ([value containsString:@"fetrending"] || [value isEqualToString:@"trending"]) return @"fetrending";
    // uYou stores Home as FEwhat_to_watch. Missing this mapping made every
    // unlisted item (including Home) fall through to the end of the bar after
    // the Floaty Pivot Bar compatibility reorder.
    NSString *compact = [value stringByReplacingOccurrencesOfString:@"_" withString:@""];
    if ([value containsString:@"fewhat_to_watch"] || [compact containsString:@"fewhattowatch"] ||
        [value containsString:@"fetopmost"] || [value isEqualToString:@"home"]) {
        return @"fetopmost";
    }
    return nil;
}

static NSArray<NSString *> *UYUPivotReorderTokens(void) {
    NSArray *order = [[NSUserDefaults standardUserDefaults] arrayForKey:@"reorderedTabs"];
    if (!order.count) return @[];

    NSMutableArray<NSString *> *tokens = [NSMutableArray arrayWithCapacity:order.count];
    for (id value in order) {
        NSString *candidate = nil;
        if ([value isKindOfClass:NSString.class]) {
            candidate = value;
        } else if ([value isKindOfClass:NSDictionary.class]) {
            candidate = value[@"id"] ?: value[@"value"] ?: value[@"identifier"] ?: value[@"title"];
        }
        NSString *token = UYUPivotTokenKey(candidate);
        if (token) [tokens addObject:token];
    }
    return tokens.copy;
}

static NSDictionary<NSString *, NSString *> *UYUPivotHiddenTabKeys(void) {
    static NSDictionary *keys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keys = @{
            @"uyou": @"hideUYouTab",
            @"feshorts": @"hideShortsTab",
            @"feuploads": @"hideCreateTab",
            @"feexplore": @"hideExploreTab",
            @"fesubscriptions": @"hideSubscriptionsTab",
            @"feaccount": @"hideLibraryTab",
            @"fetrending": @"hideTrendingTab"
        };
    });
    return keys;
}

static BOOL UYUIsPivotTabHidden(NSString *token) {
    NSString *key = UYUPivotHiddenTabKeys()[token];
    if (!key) return NO;
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

static NSUInteger UYURemoveHiddenPivotTabs(NSMutableArray *items) {
    if (!items.count) return 0;
    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
    [items enumerateObjectsUsingBlock:^(id item, NSUInteger idx, BOOL *stop) {
        NSString *token = UYUPivotTokenKey(UYUPivotToken(item, 0));
        if (token && UYUIsPivotTabHidden(token)) [indexes addIndex:idx];
    }];
    NSUInteger removed = indexes.count;
    if (removed) [items removeObjectsAtIndexes:indexes];
    return removed;
}

static NSArray *UYUPivotReorderedItems(NSArray *items) {
    NSArray<NSString *> *order = UYUPivotReorderTokens();
    if (!order.count) return items;

    NSMutableArray *result = [NSMutableArray arrayWithCapacity:items.count];
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    for (NSString *token in order) {
        [items enumerateObjectsUsingBlock:^(id item, NSUInteger idx, BOOL *stop) {
            if ([used containsIndex:idx]) return;
            if (![UYUPivotTokenKey(UYUPivotToken(item, 0)) isEqualToString:token]) return;
            [result addObject:item];
            [used addIndex:idx];
            *stop = YES;
        }];
    }
    [items enumerateObjectsUsingBlock:^(id item, NSUInteger idx, BOOL *stop) {
        if (![used containsIndex:idx]) [result addObject:item];
    }];
    return result;
}

static id UYUMakeUYouBrowseCommand(void) {
    Class endpointClass = %c(YTIBrowseEndpoint);
    Class commandClass = %c(YTICommand);
    if (!endpointClass || !commandClass) return nil;

    id endpoint = [[endpointClass alloc] init];
    UYUPivotSet(endpoint, @"setBrowseId:", UYUPivotUYouIdentifier);
    id command = [[commandClass alloc] init];
    UYUPivotSet(command, @"setBrowseEndpoint:", endpoint);
    return command;
}

static BOOL UYUHasUYouPivotItem(NSArray *items) {
    for (id item in items) {
        if (UYUIsUYouIdentifier(UYUPivotToken(item, 0))) return YES;
    }
    return NO;
}

static BOOL UYUUYouTabHidden(void) {
    return UYUIsPivotTabHidden(@"uyou");
}

static UIImage *UYUUYouPivotIcon(UIColor *color, BOOL isSelected) {
    NSString *bundlePath = [[NSBundle mainBundle] pathForResource:@"uYouBundle" ofType:@"bundle"];
    if (!bundlePath.length) {
        for (NSString *candidate in @[@"/var/jb/Library/Application Support/uYouBundle.bundle",
                                      @"/Library/Application Support/uYouBundle.bundle"]) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                bundlePath = candidate;
                break;
            }
        }
    }
    if (!bundlePath.length) return nil;

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    // glyph = outlined uYou icon (unselected), glyph.filled = selected/filled variant
    // icon_clipped = solid blob fallback (used when neither glyph resource is available)
    NSString *resourceName = isSelected ? @"glyph.filled" : @"glyph";
    UIImage *icon = [UIImage imageWithContentsOfFile:[bundle pathForResource:resourceName ofType:@"png"]];
    if (!icon) {
        icon = [UIImage imageWithContentsOfFile:[bundle pathForResource:@"icon_clipped" ofType:@"png"]];
    }
    if (!icon) return nil;

    CGSize size = CGSizeMake(24, 24);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    [icon drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    UIImage *base = resized ?: icon;
    if (color) {
        if ([base respondsToSelector:@selector(imageWithTintColor:renderingMode:)]) {
            return [base imageWithTintColor:color renderingMode:UIImageRenderingModeAlwaysOriginal];
        }
        return [%c(QTMIcon) tintImage:base color:color] ?: [base imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    return [base imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static id UYUMakeUYouPivotItem(NSArray *items) {
    id supported = nil;

    if (UYUUsesIconOnlyPivotItems(items)) {
        id itemBar = [[%c(YTIPivotBarIconOnlyItemRenderer) alloc] init];
        UYUPivotSet(itemBar, @"setPivotIdentifier:", UYUPivotUYouIdentifier);
        id icon = [[%c(YTIIcon) alloc] init];
        UYUPivotSetInt(icon, @"setIconType:", UYUPivotUYouIconType);
        UYUPivotSet(itemBar, @"setIcon:", icon);
        supported = [[%c(YTIPivotBarSupportedRenderers) alloc] init];
        UYUPivotSet(supported, @"setPivotBarIconOnlyItemRenderer:", itemBar);
    }

    if (!supported) {
        Class rendererClass = %c(YTIPivotBarRenderer);
        SEL factory = @selector(pivotSupportedRenderersWithBrowseId:title:iconType:);
        if (rendererClass && [rendererClass respondsToSelector:factory]) {
            supported = ((id (*)(id, SEL, id, id, int))objc_msgSend)(
                rendererClass,
                factory,
                UYUPivotUYouIdentifier,
                UYUPivotUYouTitle,
                UYUPivotUYouIconType
            );
        }
    }

    if (!supported) {
        id itemBar = [[%c(YTIPivotBarItemRenderer) alloc] init];
        UYUPivotSet(itemBar, @"setPivotIdentifier:", UYUPivotUYouIdentifier);
        id icon = [[%c(YTIIcon) alloc] init];
        UYUPivotSetInt(icon, @"setIconType:", UYUPivotUYouIconType);
        UYUPivotSet(itemBar, @"setIcon:", icon);
        id command = UYUMakeUYouBrowseCommand();
        if (command) UYUPivotSet(itemBar, @"setNavigationEndpoint:", command);
        id formattedTitle = [%c(YTIFormattedString) formattedStringWithString:UYUPivotUYouTitle];
        UYUPivotSet(itemBar, @"setTitle:", formattedTitle);
        supported = [[%c(YTIPivotBarSupportedRenderers) alloc] init];
        UYUPivotSet(supported, @"setPivotBarItemRenderer:", itemBar);
    }

    id nested = UYUPivotGet(supported, @"pivotBarItemRenderer")
        ?: UYUPivotGet(supported, @"pivotBarIconOnlyItemRenderer");
    UYUPivotSet(nested, @"setPivotIdentifier:", UYUPivotUYouIdentifier);
    id icon = UYUPivotGet(nested, @"icon");
    if (!icon) {
        icon = [[%c(YTIIcon) alloc] init];
        UYUPivotSetInt(icon, @"setIconType:", UYUPivotUYouIconType);
        UYUPivotSet(nested, @"setIcon:", icon);
    }
    UYUPivotSetInt(icon, @"setIconType:", UYUPivotUYouIconType);

    if (nested && !UYUPivotGet(nested, @"navigationEndpoint") && !UYUPivotGet(nested, @"navEndpoint")) {
        id command = UYUMakeUYouBrowseCommand();
        if (command) UYUPivotSet(nested, @"setNavigationEndpoint:", command);
    }
    UYTDebugInfo(@"[uYouPatches] built uYou pivot item with browseId %@", UYUPivotUYouIdentifier);
    return supported;
}

static void UYUApplyUYouPivotItem(id bar, id renderer) {
    @try {
        NSString *setterName = nil;
        NSArray *items = UYUPivotItems(renderer, &setterName);
        if (!items) {
            UYTDebugInfo(@"[uYouPatches] no pivot item array on %@", NSStringFromClass([bar class]));
            return;
        }
        NSUInteger originalCount = items.count;

        NSMutableArray *working = [items mutableCopy];
        NSUInteger removed = UYURemoveHiddenPivotTabs(working);
        if (!UYUUYouTabHidden() && !UYUHasUYouPivotItem(working)) {
            id uYouItem = UYUMakeUYouPivotItem(working);
            if (uYouItem) [working addObject:uYouItem];
        }

        NSArray *finalItems = UYUPivotReorderedItems(working);
        BOOL changed = ![finalItems isEqualToArray:items];
        if (changed) {
            if ([items isKindOfClass:NSMutableArray.class]) {
                [(NSMutableArray *)items setArray:finalItems];
            } else if (setterName) {
                UYUPivotSet(renderer, setterName, finalItems);
            } else {
                UYTPatchWarn(@"[uYouPatches] could not persist pivot bar changes on %@",
                             NSStringFromClass([bar class]));
            }
        }

        UYTPatchInfo(@"[uYouPatches] %@: %lu -> %lu item(s), changed=%d, removed %lu hidden tab(s), uYou=%d",
                     NSStringFromClass([bar class]), (unsigned long)originalCount,
                     (unsigned long)finalItems.count, (int)changed, (unsigned long)removed,
                     (int)(UYUHasUYouPivotItem(finalItems) && !UYUUYouTabHidden()));
    } @catch (NSException *exception) {
        UYTPatchWarn(@"[uYouPatches] modern uYou tab injection failed on %@: %@",
                     NSStringFromClass([bar class]), exception.reason);
    }
}

%group gUYouPivotBarIcon
%hook YTAppPivotBarItemStyle
- (UIImage *)pivotBarItemIconImageWithIconType:(int)type color:(UIColor *)color useNewIcons:(BOOL)isNew selected:(BOOL)isSelected {
    if (type == UYUPivotUYouIconType) return UYUUYouPivotIcon(color, isSelected);
    return %orig;
}
- (UIImage *)pivotBarItemIconImageWithIconType:(int)type color:(UIColor *)color {
    if (type == UYUPivotUYouIconType) return UYUUYouPivotIcon(color, NO);
    return %orig;
}
%end
%end

// Only the Floaty Pivot Bar needs this compatibility pass. uYou itself already
// handles YTPivotBarView (tab injection, hide/reorder, and its own icon
// variants); hooking that class here replaced its behavior and broke Home
// placement on the legacy bar.
%group gUYouFloatingPivotBar
%hook YTFloatingPivotBarView
- (void)setRenderer:(id)renderer {
    UYUApplyUYouPivotItem(self, renderer);
    %orig(renderer);
}
%end
%end

%ctor {
    // Load saved playback rate
    float savedRate = [[NSUserDefaults standardUserDefaults] floatForKey:@"uYouSavedPlaybackRate"];
    if (savedRate > 0.0f) {
        uYouSavedPlaybackRate = savedRate;
    }

    // Always initialize core uYou fixes
    %init(gYouFixes);

    // Notifications row in uYou's Reorder Tabs table
    if (%c(settingsReorderTable)) {
        %init(gReorderTabsIntegration);
    }

    // Inject uYou's own tab into the Floaty Pivot Bar. The legacy bar is left
    // entirely to uYou's own implementation.
    Class pivotStyleClass = %c(YTAppPivotBarItemStyle);
    if (pivotStyleClass && [pivotStyleClass instancesRespondToSelector:
        @selector(pivotBarItemIconImageWithIconType:color:useNewIcons:selected:)]) {
        %init(gUYouPivotBarIcon);
    }
    if (%c(YTFloatingPivotBarView) != Nil) {
        %init(gUYouFloatingPivotBar);
    }

    // Varispeed fallback: only when YTPlayerViewController really implements
    // varispeedController (otherwise %orig would be NULL -> null-IMP crash).
    Class playerVCClass = %c(YTPlayerViewController);
    if (playerVCClass && [playerVCClass instancesRespondToSelector:@selector(varispeedController)]) {
        %init(gVarispeedFallbackFix);
    }
    if (playerVCClass && [playerVCClass instancesRespondToSelector:
        @selector(varispeedSwitchController:didSelectRate:)]) {
        %init(gVarispeedPersistence);
    }
    Class overlayManagerClass = objc_getClass("YTPlayerOverlayManager");
    if (overlayManagerClass && [overlayManagerClass instancesRespondToSelector:
        @selector(varispeedSwitchController:didSelectRate:)]) {
        %init(gVarispeedOverlayPersistence);
    }

    // Always on: downloads flow through these hooks regardless of the
    // kReplaceYTDownloadWithuYou toggle (that toggle only reroutes the button).
    UYTPatchInfo(@"[uYouPatches] arming gYouDownloadFixes (toggle=%d)", (int)IS_ENABLED(kReplaceYTDownloadWithuYou));
    %init(gYouDownloadFixes);

    // Speed fixes: only register when EVERY hooked selector exists on this
    // YouTube build, or respondsToSelector: lies and the next caller SIGABRTs.
    Class overlayVCClass = %c(YTMainAppVideoPlayerOverlayViewController);
    Class hamPlayerClass = %c(HAMPlayerInternal);
    BOOL speedFixesSafe =
        overlayVCClass != nil &&
        [overlayVCClass instancesRespondToSelector:@selector(setPlaybackRate:)] &&
        [overlayVCClass instancesRespondToSelector:@selector(currentPlaybackRate)] &&
        playerVCClass != nil &&
        [playerVCClass instancesRespondToSelector:@selector(setPlaybackRate:)] &&
        hamPlayerClass != nil &&
        [hamPlayerClass instancesRespondToSelector:@selector(setRate:)] &&
        [hamPlayerClass instancesRespondToSelector:@selector(rate)];
    if (speedFixesSafe) {
        %init(gYouSpeedFixes);
        if ([playerVCClass instancesRespondToSelector:@selector(playbackController:didActivateVideo:withPlaybackData:)]) {
            %init(gYouSpeedVideoSwitch);
        }
    } else {
        UYTPatchWarn(@"%@", @"[uYouPatches] Skipping gYouSpeedFixes: playback-rate selectors missing on this YouTube build");
    }

    // Initialize fullscreen fixes (always active when noSuggestedVideo is used)
    %init(gYouFullscreenFixes);
}