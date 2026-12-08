#import <Foundation/Foundation.h>

// Crash- and network-proof continuation for uYou downloads.
//
// Every googlevideo download that uYou starts is served through an
// NSURLProtocol that keeps the bytes in a journaled file under
// Library/Application Support/UYTResumable/<itag>_<lmt>_<clen>.part:
//   * network drops / timeouts are retried internally with backoff, and a
//     task that still dies of a transient error is restarted automatically
//     (uYou never sees the failure);
//   * an expired link (403/410) is re-resolved through innertube for the same
//     itag/lmt/clen and the transfer continues at the same byte offset;
//   * after the app is killed, resuming or simply re-downloading the same video
//     at the same quality replays the bytes already on disk and only fetches
//     the rest.

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// NSUserDefaults key (NSInteger 1-8): how many Range connections each
/// download stream uses at once. Read when a transfer starts.
extern NSString * const UYTResumableConnectionsKey;
NSUInteger UYTResumableConnectionCount(void);

/// Remember that `url` is a uYou download of `videoID`, so the resumable
/// protocol claims it and can re-resolve it after the link expires.
void UYTResumableRegisterDownloadURL(NSString * _Nullable videoID, NSURL * _Nullable url);

/// Associate a uYou download task with the DownloadItem that owns it.
void UYTResumableTrackTask(id _Nullable item, NSURLSessionTask * _Nullable task);
id _Nullable UYTResumableTrackedItem(NSURLSessionTask *task);
void UYTResumableCreateTaskForItem(id item, dispatch_block_t create);

/// Accepts absolute HTTP(S) URLs and locally staged media files.
BOOL UYTResumableCanLoadURL(NSURL * _Nullable url);

/// Local request that enters recovery if the audio URL is missing or invalid.
NSURL *UYTResumableUnresolvedAudioURL(void);

/// The user paused/cancelled this DownloadItem: never auto-restart it.
void UYTResumableNoteUserStopped(id _Nullable item);

/// Call from AF's task-delegate completion. Returns YES when the coordinator
/// takes over retrying or resolving a replacement for the failed task.
BOOL UYTResumableHandleTaskCompletion(NSURLSessionTask *task, NSError * _Nullable error,
                                      void (^reportFailure)(NSError *error));

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
