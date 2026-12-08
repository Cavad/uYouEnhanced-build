
#import <Foundation/Foundation.h>

// Typed, nil-safe file size helpers. (Foundation's NSDictionary(NSFileAttributes)
// -fileSize also works, but only on a non-nil attributes dictionary; these
// return 0 for missing files or attributes instead.)
static inline unsigned long long UYTSizeOfAttrs(NSDictionary * _Nullable attrs) {
    if (![attrs isKindOfClass:[NSDictionary class]]) return 0;
    id value = attrs[NSFileSize];
    if (![value respondsToSelector:@selector(unsignedLongLongValue)]) return 0;
    return [value unsignedLongLongValue];
}

static inline unsigned long long UYTSizeOfFile(NSString * _Nullable path) {
    if (!path.length) return 0;
    return UYTSizeOfAttrs([[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil]);
}
