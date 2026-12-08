#import <UIKit/UIKit.h>

// Back up uYou's downloads (videos, audio, thumbnails and the uyoudb.sqlite
// library) to a folder the user picks in Files, and merge such a backup back
// in - e.g. after deleting and reinstalling the app.

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

void UYTBackupPresentExport(UIViewController *presenter);
void UYTBackupPresentImport(UIViewController *presenter);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
