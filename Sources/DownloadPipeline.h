
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface UYTStreamFormat : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) NSInteger itag;
@property (nonatomic, copy) NSString *mimeType;
@property (nonatomic, assign) BOOL hasVideo;
@property (nonatomic, assign) BOOL hasAudio;
@property (nonatomic, assign) long long bitrate;
@property (nonatomic, copy) NSString *qualityLabel;
@property (nonatomic, assign) NSInteger containerRank; // cached
@property (nonatomic, assign) NSInteger codecRank;     // cached
@property (nonatomic, assign) BOOL isOriginalAudio;    // original-language track (not auto-dubbed)
@property (nonatomic, assign) BOOL isDRCAudio;         // loudness-compressed ("stable volume") variant
@end

@interface UYTDownloadPipeline : NSObject
+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    isShorts:(BOOL)isShorts
                    progress:(void (^_Nullable)(double fractionComplete, unsigned long long bytesDownloaded))progress
                    completion:(void (^)(NSArray<UYTStreamFormat *> * _Nullable formats, NSError * _Nullable error))completion;
+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<UYTStreamFormat *> * _Nullable formats, NSError * _Nullable error))completion;
+ (nullable UYTStreamFormat *)bestMuxedFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestAudioFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats
                                qualityLabel:(nullable NSString *)qualityLabel;
@end

void UYTDriveDownloadItemProgressForVideoID(NSString * _Nullable vid, double fractionComplete, unsigned long long bytesDownloaded);
void UYTWriteFinalDownloadProgress(id _Nullable item, NSString * _Nullable filePath);

void UYTStoreResolvedURLs(NSString * _Nullable vid, NSString * _Nullable muxedURL, NSString * _Nullable audioURL, NSString * _Nullable videoURL);
NSString * _Nullable UYTResolvedURLForVideo(NSString * _Nullable vid, BOOL audio);
NSString * _Nullable UYTResolvedVideoURL(NSString * _Nullable vid);
NSString * _Nullable UYTAudioOnlyURL(NSString * _Nullable vid);

void UYTMarkAudioOnly(NSString * _Nullable vid, BOOL audioOnly);
BOOL UYTIsAudioOnly(NSString * _Nullable vid);

void UYTRegisterRemoteURLForVideoID(NSString * _Nullable vid, NSString * _Nullable url);

void UYTRefreshResolvedURLsForVideo(NSString * _Nullable vid);

/// How YouTube's media server answered a request for a googlevideo URL. A
/// 401/403/410 means links from the innertube client that issued the URL
/// (its c= parameter) are refused right now - typically that client needs a
/// GVS PO token - so the client is put in cooldown and the next resolve
/// rotates to another one. 200/206 marks the client as working.
void UYTPipelineReportMediaStatus(NSURL * _Nullable mediaURL, NSInteger httpStatus);

/// User-Agent of the innertube client that issued this media URL, or nil.
NSString * _Nullable UYTPipelineUserAgentForMediaURL(NSURL * _Nullable mediaURL);

/// The innertube client name (c= parameter) of a media URL, or nil.
NSString * _Nullable UYTPipelineClientNameForMediaURL(NSURL * _Nullable mediaURL);

/// "itag:client:version" identity of a stream source (for exclusion lists).
NSString *UYTPipelineSourceKeyForURL(NSURL * _Nullable url);

/// Sources that already failed for this DownloadItem (mutable, per item).
NSMutableSet<NSString *> * _Nullable UYTPipelineExcludedSourcesForItem(id _Nullable item);

/// YES when the DownloadItem is the audio leg of a video download.
BOOL UYTPipelineItemIsAudioLeg(id _Nullable item);

/// Find a source for one leg that YouTube really serves right now: rotates
/// innertube clients, probes the head and tail of adaptive streams, then tries
/// the player's SABR stream and progressive muxed streams. Calls back on
/// the main queue; url is nil when
/// nothing works ("network" in how = offline, retry later).
typedef void (^UYTWorkingSourceCompletion)(NSURL * _Nullable url, NSString *how, BOOL wholeFile);
void UYTPipelineFindWorkingURL(NSString *vid, BOOL audio, NSInteger wantItag, NSSet<NSString *> * _Nullable excluded,
                               UYTWorkingSourceCompletion done);
/// Same, reporting the fraction (0-1) of a SABR download while one runs
/// (main queue), so the leg's bar keeps moving during the repair.
typedef void (^UYTHealProgress)(double fraction);
void UYTPipelineFindWorkingURLWithProgress(NSString *vid, BOOL audio, NSInteger wantItag,
                                           NSSet<NSString *> * _Nullable excluded,
                                           UYTHealProgress _Nullable progress, UYTWorkingSourceCompletion done);

/// Point a DownloadItem at a verified source (bypasses re-selection once).
void UYTPipelineForceRemoteURL(id _Nullable item, NSURL * _Nullable url);

NS_ASSUME_NONNULL_END