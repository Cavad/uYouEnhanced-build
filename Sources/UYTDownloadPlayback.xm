#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "UYTDownloadPlayback.h"
#import "UYTLog.h"

@interface PlayerManager : NSObject
@property (nonatomic, readonly) NSString *currentPlayingPath;
@property (nonatomic, strong) AVPlayer *videoPlayer;
- (void)play;
- (void)pause;
- (BOOL)isPlaying;
- (void)setAudioSessionActive;
- (void)setMetadataForCurrentIndex;
@end

@interface UIViewController (UYTDownloadPopup)
- (UIViewController *)popupContentViewController;
- (UIEdgeInsets)insetsForBottomDockingView;
@end

@interface YTPlayerViewController : UIViewController
- (UIView *)playerView;
- (float)volume;
- (BOOL)isInlinePlaybackActive;
@end

static __weak PlayerManager *UYTDownloadPlayer;
static __weak PlayerManager *UYTInterruptedDownloadPlayer;
static __weak AVPlayer *UYTInterruptedVideo;
static BOOL UYTDownloadAudioRequested;
static NSUInteger UYTDownloadPlaybackGeneration;
static NSUInteger UYTInterruptionGeneration;

BOOL UYTDownloadedPlaybackOwnsAudioSession(void) {
    PlayerManager *player = UYTDownloadPlayer;
    return player.currentPlayingPath.length > 0 || player.videoPlayer.currentItem != nil;
}

static BOOL UYTActivateDownloadAudioSession(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayback] &&
        ![session setCategory:AVAudioSessionCategoryPlayback error:&error]) {
        UYTDebugWarn(@"[UYTPlayback] playback audio category failed: %@", error.localizedDescription);
        return NO;
    }
    if (![session setActive:YES error:&error]) {
        UYTDebugWarn(@"[UYTPlayback] audio activation failed: %@", error.localizedDescription);
        return NO;
    }
    return YES;
}

%group UYTLocalPlayer

%hook PlayerManager

- (void)setAudioSessionActive {
    if (!UYTActivateDownloadAudioSession()) %orig;
}

- (void)play {
    if (self.currentPlayingPath.length) {
        UYTDownloadPlayer = self;
        UYTDownloadAudioRequested = YES;
        UYTDownloadPlaybackGeneration++;
    }
    %orig;
}

- (void)pause {
    if (UYTDownloadPlayer == self) {
        UYTDownloadAudioRequested = NO;
        UYTDownloadPlaybackGeneration++;
    }
    if (self.currentPlayingPath.length) %orig;
}

- (void)stop {
    if (UYTDownloadPlayer == self) {
        UYTDownloadAudioRequested = NO;
        UYTDownloadPlaybackGeneration++;
        UYTDownloadPlayer = nil;
    }
    %orig;
}

- (void)setVideoPlayer:(AVPlayer *)player {
    if (player) {
        player.audiovisualBackgroundPlaybackPolicy = AVPlayerAudiovisualBackgroundPlaybackPolicyContinuesIfPossible;
        UYTDownloadAudioRequested = NO;
        UYTDownloadPlayer = self;
        UYTDownloadPlaybackGeneration++;
    }
    %orig;
}

%end
%end

%group UYTWatchPlaybackHandoff
%hook YTPlayerViewController
- (void)play {
    // Only a visible foreground watch player can take audio from a download.
    // HAM itself also plays during preview, preroll, and app transitions.
    if (NSThread.isMainThread && UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        self.playerView.window && self.volume > 0 && !self.isInlinePlaybackActive) {
        PlayerManager *offline = UYTDownloadPlayer;
        if (offline.isPlaying) [offline pause];
    }
    %orig;
}
%end
%end

static void UYTObserveDownloadAudioInterruptions(void) {
    NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    [notifications addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:main
                           usingBlock:^(NSNotification *notification) {
        AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)
            [notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) {
            PlayerManager *player = UYTDownloadPlayer;
            UYTInterruptedDownloadPlayer = player;
            AVPlayer *video = player.videoPlayer;
            UYTInterruptedVideo = video.timeControlStatus != AVPlayerTimeControlStatusPaused ? video : nil;
            UYTInterruptionGeneration = UYTDownloadPlaybackGeneration;
            return;
        }

        PlayerManager *player = UYTInterruptedDownloadPlayer;
        AVPlayer *video = UYTInterruptedVideo;
        UYTInterruptedDownloadPlayer = nil;
        UYTInterruptedVideo = nil;
        AVAudioSessionInterruptionOptions options = (AVAudioSessionInterruptionOptions)
            [notification.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        if (!(options & AVAudioSessionInterruptionOptionShouldResume) || !player || player != UYTDownloadPlayer ||
            UYTInterruptionGeneration != UYTDownloadPlaybackGeneration) return;
        if (video && video == player.videoPlayer) {
            [player setAudioSessionActive];
            [video play];
        } else if (UYTDownloadAudioRequested && player.currentPlayingPath.length && !player.isPlaying) {
            [player play];
        }
    }];
    [notifications addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:main
                           usingBlock:^(__unused NSNotification *notification) {
        PlayerManager *player = UYTDownloadPlayer;
        if ((player.isPlaying || player.videoPlayer.rate > 0) &&
            ![AVAudioSession.sharedInstance.category isEqualToString:AVAudioSessionCategoryPlayback]) {
            [player setAudioSessionActive];
        }
    }];
    [notifications addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:main
                           usingBlock:^(__unused NSNotification *notification) {
        PlayerManager *player = UYTDownloadPlayer;
        if (player.isPlaying) [player setMetadataForCurrentIndex];
    }];
}

static void *UYTDownloadPopupKey = &UYTDownloadPopupKey;

static BOOL UYTIsDownloadPopup(UIViewController *controller) {
    Class player = NSClassFromString(@"PlayerVC");
    return player && [controller isKindOfClass:player];
}

static CGFloat UYTPivotTop(UIView *view, UIView *container, CGRect visible, CGFloat top) {
    if (view.hidden || view.alpha < 0.05) return top;
    CGRect frame = [view convertRect:view.bounds toView:container];
    CGRect intersection = CGRectIntersection(frame, visible);
    if (view.clipsToBounds && CGRectIsEmpty(intersection)) return top;

    Class floating = NSClassFromString(@"YTFloatingPivotBarView");
    Class classic = NSClassFromString(@"YTPivotBarView");
    if ((floating && [view isKindOfClass:floating]) || (classic && [view isKindOfClass:classic])) {
        CGRect bounds = container.bounds;
        CGFloat pivotY = CGRectGetMinY(intersection);
        if (CGRectGetWidth(intersection) >= MIN(100.0, CGRectGetWidth(bounds) * 0.4) &&
            pivotY >= CGRectGetMidY(bounds) && CGRectGetHeight(intersection) >= 24.0) {
            return MIN(top, pivotY);
        }
    }

    CGRect childBounds = view.clipsToBounds ? intersection : visible;
    for (UIView *child in view.subviews) top = UYTPivotTop(child, container, childBounds, top);
    return top;
}

%group UYTDownloadPopupLayout
%hook UIViewController

- (void)presentPopupBarWithContentViewController:(UIViewController *)content
                                     openPopup:(BOOL)open
                                      animated:(BOOL)animated
                                    completion:(void (^)(void))completion {
    objc_setAssociatedObject(self, UYTDownloadPopupKey, UYTIsDownloadPopup(content) ? @YES : nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig;
}

- (CGRect)defaultFrameForBottomDockingView_internalOrDeveloper {
    CGRect dock = %orig;
    if (![objc_getAssociatedObject(self, UYTDownloadPopupKey) boolValue] &&
        !UYTIsDownloadPopup(self.popupContentViewController)) return dock;
    UIView *container = self.viewIfLoaded;
    UIWindow *window = container.window;
    if (!window || CGRectIsEmpty(container.bounds)) return dock;

    CGFloat edge = CGRectGetMaxY(container.bounds);
    CGFloat top = UYTPivotTop(window, container, container.bounds, edge);
    if (top < edge) {
        // LNPopupController subtracts the bottom inset from this anchor
        // when it computes the closed bar frame.
        dock.origin.y = MIN(dock.origin.y, top + self.insetsForBottomDockingView.bottom);
    }
    return dock;
}

%end
%end

%ctor {
    if (NSClassFromString(@"PlayerManager")) {
        %init(UYTLocalPlayer);
        UYTObserveDownloadAudioInterruptions();
    }
    Class watch = NSClassFromString(@"YTPlayerViewController");
    if ([watch instancesRespondToSelector:@selector(play)] && [watch instancesRespondToSelector:@selector(volume)] &&
        [watch instancesRespondToSelector:@selector(isInlinePlaybackActive)]) {
        %init(UYTWatchPlaybackHandoff);
    }
    Class container = UIViewController.class;
    if ([container instancesRespondToSelector:@selector(defaultFrameForBottomDockingView_internalOrDeveloper)] &&
        [container instancesRespondToSelector:@selector(presentPopupBarWithContentViewController:openPopup:animated:completion:)]) {
        %init(UYTDownloadPopupLayout);
    }
}
