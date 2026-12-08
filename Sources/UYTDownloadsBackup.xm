// UYTDownloadsBackup.xm - export uYou's downloads to a folder in Files and
// import such a folder back (see UYTDownloadsBackup.h).
//
// Backup folder layout ("uYouEnhanced Downloads <date>/"):
//   uYou/...                    copy of uYou's library folder (Video/, Audio/,
//                               thumbnails, ...) with a consistent snapshot of
//                               uyoudb.sqlite taken through SQLite's backup API
//   _container/...              files the library references OUTSIDE that
//                               folder, stored relative to the app container
//   uYouEnhanced-backup.json    manifest (counts, sizes, format version)
//
// Import never deletes or overwrites anything: missing files are copied in,
// existing ones are kept, and library rows are merged with INSERT OR IGNORE.
// Absolute paths in the library contain the old app container's UUID, which
// changes on every reinstall, so they are rebased onto the current container.

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sqlite3.h>
#import <objc/runtime.h>
#import "UYTDownloadsBackup.h"
#import "UYTLog.h"

static NSString * const kUYTBackupManifestName = @"uYouEnhanced-backup.json";
static NSString * const kUYTBackupLibraryName = @"uYou";
static NSString * const kUYTBackupContainerName = @"_container";
static NSString * const kUYTBackupDBName = @"uyoudb.sqlite";

#pragma mark - Paths

static NSString *UYTBackupDocumentsDir(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

// The folder that holds uYou's uyoudb.sqlite (its media folders live next to it).
static NSString *UYTBackupLibraryDir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = UYTBackupDocumentsDir();
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    NSArray<NSString *> *candidates = @[
        [docs stringByAppendingPathComponent:@"uYou"],
        docs,
        [lib stringByAppendingPathComponent:@"Application Support/uYou"],
        [lib stringByAppendingPathComponent:@"uYou"],
    ];
    for (NSString *c in candidates) {
        if ([fm fileExistsAtPath:[c stringByAppendingPathComponent:kUYTBackupDBName]]) return c;
    }
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:docs];
    for (NSString *rel in en) {
        if (en.level > 3) { [en skipDescendants]; continue; }
        if ([rel.lastPathComponent isEqualToString:kUYTBackupDBName]) {
            return [docs stringByAppendingPathComponent:rel.stringByDeletingLastPathComponent];
        }
    }
    return nil;
}

// "/var/mobile/Containers/Data/Application/<UUID>/x" -> "<this container>/x".
static NSString *UYTBackupRebaseContainerPath(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || ![path hasPrefix:@"/"]) return path;
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^(/private)?/var/mobile/Containers/Data/Application/[0-9A-Fa-f-]{36}/" options:0 error:nil];
    });
    NSTextCheckingResult *m = [re firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
    if (!m) return path;
    return [[NSHomeDirectory() stringByAppendingString:@"/"] stringByAppendingString:[path substringFromIndex:NSMaxRange(m.range)]];
}

static BOOL UYTBackupPathIsInside(NSString *path, NSString *dir) {
    NSString *p = path.stringByStandardizingPath, *d = dir.stringByStandardizingPath;
    return [p isEqualToString:d] || [p hasPrefix:[d stringByAppendingString:@"/"]];
}

// Files that only exist while a download or merge is running.
static BOOL UYTBackupIsTransientFile(NSString *rel) {
    NSString *name = rel.lastPathComponent;
    NSString *lower = name.lowercaseString;
    if ([name hasPrefix:kUYTBackupDBName]) return YES;          // live DB, -wal, -shm, -journal
    if ([lower isEqualToString:@"downloading.json"]) return YES;
    if ([lower isEqualToString:@".ds_store"]) return YES;
    if ([lower hasSuffix:@".dat"] || [lower hasSuffix:@".part"] || [lower hasSuffix:@".tmp"]) return YES;
    NSString *stem = name.stringByDeletingPathExtension;
    if ([stem hasSuffix:@"_Audio"] || [stem hasSuffix:@"_Video"]) return YES; // unmerged legs
    return NO;
}

static NSString *UYTBackupSizeString(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

#pragma mark - SQLite

static BOOL UYTBackupSnapshotDB(NSString *src, NSString *dst) {
    sqlite3 *from = NULL, *to = NULL;
    BOOL ok = NO;
    if (sqlite3_open_v2(src.fileSystemRepresentation, &from, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK &&
        sqlite3_open(dst.fileSystemRepresentation, &to) == SQLITE_OK) {
        sqlite3_backup *b = sqlite3_backup_init(to, "main", from, "main");
        if (b) {
            int rc = SQLITE_OK;
            int waits = 0;
            do {
                rc = sqlite3_backup_step(b, -1);
                if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) { sqlite3_sleep(50); waits++; }
            } while ((rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && waits < 200);
            ok = (rc == SQLITE_DONE);
            sqlite3_backup_finish(b);
        }
    }
    if (from) sqlite3_close(from);
    if (to) sqlite3_close(to);
    return ok;
}

// All rows of `downloads` as column-name -> value (NSString/NSNumber/NSData/NSNull).
static NSArray<NSDictionary<NSString *, id> *> *UYTBackupReadRows(NSString *dbPath) {
    NSMutableArray *rows = [NSMutableArray array];
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return rows;
    }
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT * FROM downloads", -1, &st, NULL) == SQLITE_OK) {
        int n = sqlite3_column_count(st);
        while (sqlite3_step(st) == SQLITE_ROW) {
            NSMutableDictionary *row = [NSMutableDictionary dictionary];
            for (int i = 0; i < n; i++) {
                NSString *col = [NSString stringWithUTF8String:sqlite3_column_name(st, i) ?: ""];
                id v = [NSNull null];
                switch (sqlite3_column_type(st, i)) {
                    case SQLITE_INTEGER: v = @(sqlite3_column_int64(st, i)); break;
                    case SQLITE_FLOAT: v = @(sqlite3_column_double(st, i)); break;
                    case SQLITE_TEXT: {
                        const unsigned char *t = sqlite3_column_text(st, i);
                        NSString *str = t ? [NSString stringWithUTF8String:(const char *)t] : nil;
                        v = str ? (id)str : (id)[NSNull null];
                        break;
                    }
                    case SQLITE_BLOB: {
                        const void *b = sqlite3_column_blob(st, i);
                        int len = sqlite3_column_bytes(st, i);
                        v = b ? [NSData dataWithBytes:b length:(NSUInteger)len] : [NSData data];
                        break;
                    }
                    default: break;
                }
                if (col.length) row[col] = v;
            }
            [rows addObject:row];
        }
    }
    if (st) sqlite3_finalize(st);
    sqlite3_close(db);
    return rows;
}

static void UYTBackupBind(sqlite3_stmt *st, int idx, id v) {
    if ([v isKindOfClass:[NSString class]]) {
        sqlite3_bind_text(st, idx, [(NSString *)v UTF8String], -1, SQLITE_TRANSIENT);
    } else if ([v isKindOfClass:[NSNumber class]]) {
        const char *t = [(NSNumber *)v objCType];
        if (t && (t[0] == 'd' || t[0] == 'f')) sqlite3_bind_double(st, idx, [(NSNumber *)v doubleValue]);
        else sqlite3_bind_int64(st, idx, [(NSNumber *)v longLongValue]);
    } else if ([v isKindOfClass:[NSData class]]) {
        sqlite3_bind_blob(st, idx, [(NSData *)v bytes], (int)[(NSData *)v length], SQLITE_TRANSIENT);
    } else {
        sqlite3_bind_null(st, idx);
    }
}

// Merge rows into the live library. Returns the number of rows added, -1 on error.
static NSInteger UYTBackupMergeRows(NSString *liveDB, NSArray<NSDictionary<NSString *, id> *> *rows, NSString **errOut) {
    sqlite3 *db = NULL;
    if (sqlite3_open(liveDB.fileSystemRepresentation, &db) != SQLITE_OK) {
        if (errOut) *errOut = [NSString stringWithFormat:@"cannot open library: %s", db ? sqlite3_errmsg(db) : "?"];
        if (db) sqlite3_close(db);
        return -1;
    }
    sqlite3_busy_timeout(db, 5000);
    // Only columns the live table really has.
    NSMutableArray<NSString *> *liveCols = [NSMutableArray array];
    sqlite3_stmt *info = NULL;
    if (sqlite3_prepare_v2(db, "PRAGMA table_info(downloads)", -1, &info, NULL) == SQLITE_OK) {
        while (sqlite3_step(info) == SQLITE_ROW) {
            const unsigned char *name = sqlite3_column_text(info, 1);
            if (name) [liveCols addObject:[NSString stringWithUTF8String:(const char *)name]];
        }
    }
    if (info) sqlite3_finalize(info);
    if (!liveCols.count) {
        if (errOut) *errOut = @"the library has no downloads table yet";
        sqlite3_close(db);
        return -1;
    }
    NSInteger added = 0;
    sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL);
    for (NSDictionary<NSString *, id> *row in rows) {
        NSMutableArray<NSString *> *cols = [NSMutableArray array];
        for (NSString *c in liveCols) if (row[c]) [cols addObject:c];
        if (!cols.count) continue;
        NSMutableArray<NSString *> *quoted = [NSMutableArray array];
        NSMutableArray<NSString *> *marks = [NSMutableArray array];
        for (NSString *c in cols) {
            [quoted addObject:[NSString stringWithFormat:@"\"%@\"", [c stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]]];
            [marks addObject:@"?"];
        }
        NSString *sql = [NSString stringWithFormat:@"INSERT OR IGNORE INTO downloads (%@) VALUES (%@)",
                         [quoted componentsJoinedByString:@","], [marks componentsJoinedByString:@","]];
        sqlite3_stmt *st = NULL;
        if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) != SQLITE_OK) continue;
        for (NSUInteger i = 0; i < cols.count; i++) {
            id v = row[cols[i]];
            if ([cols[i] isEqualToString:@"path"]) v = UYTBackupRebaseContainerPath(v);
            UYTBackupBind(st, (int)i + 1, v);
        }
        if (sqlite3_step(st) == SQLITE_DONE) added += sqlite3_changes(db);
        sqlite3_finalize(st);
    }
    sqlite3_exec(db, "COMMIT", NULL, NULL, NULL);
    sqlite3_close(db);
    return added;
}

#pragma mark - UI helpers

static UIViewController *UYTBackupTopController(UIViewController *vc) {
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

static void UYTBackupAlert(UIViewController *presenter, NSString *title, NSString *message, NSArray<UIAlertAction *> *extra) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    for (UIAlertAction *x in extra) [a addAction:x];
    if (!extra.count) [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [UYTBackupTopController(presenter) presentViewController:a animated:YES completion:nil];
}

static void UYTBackupRestartApp(void) {
    [[UIApplication sharedApplication] performSelector:@selector(suspend)];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
}

#pragma mark - Coordinator (document picker delegate)

typedef NS_ENUM(NSInteger, UYTBackupMode) { UYTBackupModeExport, UYTBackupModeImport };

@interface UYTBackupCoordinator : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, assign) UYTBackupMode mode;
@property (nonatomic, weak) UIViewController *presenter;
@property (nonatomic, copy) NSString *stagingRoot;   // export: temp parent to delete afterwards
@property (nonatomic, copy) NSString *summary;       // export: what was packed
@end

static UYTBackupCoordinator *gUYTBackupActive;   // keeps the delegate alive while the picker is up

static void UYTBackupRunImport(NSURL *folder, UIViewController *presenter);

@implementation UYTBackupCoordinator

- (void)finish {
    if (self.stagingRoot.length) [[NSFileManager defaultManager] removeItemAtPath:self.stagingRoot error:nil];
    if (gUYTBackupActive == self) gUYTBackupActive = nil;
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [self finish];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    UYTBackupCoordinator *keepAlive = self;   // -finish drops the last strong reference
    UIViewController *presenter = keepAlive.presenter;
    NSString *summary = keepAlive.summary ?: @"";
    if (self.mode == UYTBackupModeExport) {
        NSString *where = urls.firstObject.path.stringByDeletingLastPathComponent.lastPathComponent ?: @"Files";
        UYTDebugInfo(@"[UYTBackup] exported to %@", urls.firstObject.path);
        [self finish];
        if (presenter) UYTBackupAlert(presenter, @"Downloads exported",
            [NSString stringWithFormat:@"%@\n\nSaved to \"%@\". Keep this folder to restore your downloads after reinstalling: Settings > uYouEnhanced > Downloads > Import.", summary, where], nil);
        return;
    }
    NSURL *folder = urls.firstObject;
    [self finish];
    if (folder && presenter) UYTBackupRunImport(folder, presenter);
}

@end

#pragma mark - Export

void UYTBackupPresentExport(UIViewController *presenter) {
    NSString *libDir = UYTBackupLibraryDir();
    if (!libDir) {
        UYTBackupAlert(presenter, @"Nothing to export", @"No uYou downloads library was found on this device yet.", nil);
        return;
    }
    UIAlertController *progress = [UIAlertController alertControllerWithTitle:@"Preparing backup" message:@"Collecting downloads..." preferredStyle:UIAlertControllerStyleAlert];
    [UYTBackupTopController(presenter) presentViewController:progress animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDateFormatter *df = [NSDateFormatter new];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.dateFormat = @"yyyy-MM-dd HH.mm";
        NSString *stagingRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"UYTBackup-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSString *backup = [stagingRoot stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"uYouEnhanced Downloads %@", [df stringFromDate:[NSDate date]]]];
        NSString *libOut = [backup stringByAppendingPathComponent:kUYTBackupLibraryName];
        NSString *error = nil;
        unsigned long long bytes = 0;
        NSUInteger files = 0;
        NSArray *rows = @[];
        @try {
            [fm createDirectoryAtPath:libOut withIntermediateDirectories:YES attributes:nil error:nil];
            // 1. The library folder. On APFS these copies are clones: instant
            //    and they take no extra space.
            NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:libDir];
            for (NSString *rel in en) {
                @autoreleasepool {
                    NSString *src = [libDir stringByAppendingPathComponent:rel];
                    BOOL isDir = NO;
                    if (![fm fileExistsAtPath:src isDirectory:&isDir]) continue;
                    if (isDir) {
                        [fm createDirectoryAtPath:[libOut stringByAppendingPathComponent:rel] withIntermediateDirectories:YES attributes:nil error:nil];
                        continue;
                    }
                    if (UYTBackupIsTransientFile(rel)) continue;
                    NSError *e = nil;
                    if ([fm copyItemAtPath:src toPath:[libOut stringByAppendingPathComponent:rel] error:&e]) {
                        files++;
                        bytes += [[fm attributesOfItemAtPath:src error:nil] fileSize];
                    } else {
                        UYTDebugWarn(@"[UYTBackup] skipped %@: %@", rel, e.localizedDescription);
                    }
                }
            }
            // 2. A consistent snapshot of the library database.
            NSString *dbOut = [libOut stringByAppendingPathComponent:kUYTBackupDBName];
            if (!UYTBackupSnapshotDB([libDir stringByAppendingPathComponent:kUYTBackupDBName], dbOut)) {
                error = @"Could not read the downloads library (uyoudb.sqlite).";
            }
            rows = error ? @[] : UYTBackupReadRows(dbOut);
            // 3. Files the library points to outside its own folder.
            NSString *home = NSHomeDirectory();
            for (NSDictionary *row in rows) {
                NSString *p = UYTBackupRebaseContainerPath(row[@"path"]);
                if (![p isKindOfClass:[NSString class]] || !p.length) continue;
                NSString *abs = [p hasPrefix:@"/"] ? p : [UYTBackupDocumentsDir() stringByAppendingPathComponent:p];
                if (UYTBackupPathIsInside(abs, libDir) || !UYTBackupPathIsInside(abs, home)) continue;
                if (![fm fileExistsAtPath:abs]) continue;
                NSString *rel = [abs.stringByStandardizingPath substringFromIndex:home.stringByStandardizingPath.length + 1];
                NSString *dst = [[backup stringByAppendingPathComponent:kUYTBackupContainerName] stringByAppendingPathComponent:rel];
                [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                if (![fm fileExistsAtPath:dst] && [fm copyItemAtPath:abs toPath:dst error:nil]) {
                    files++;
                    bytes += [[fm attributesOfItemAtPath:abs error:nil] fileSize];
                }
            }
            // 4. Manifest.
            NSDictionary *manifest = @{
                @"format": @1,
                @"created": @([[NSDate date] timeIntervalSince1970]),
                @"videos": @(rows.count),
                @"files": @(files),
                @"bytes": @(bytes),
                @"libraryRelativeToHome": UYTBackupPathIsInside(libDir, NSHomeDirectory())
                    ? [libDir.stringByStandardizingPath substringFromIndex:NSHomeDirectory().stringByStandardizingPath.length] : libDir,
            };
            NSData *json = [NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted error:nil];
            [json writeToFile:[backup stringByAppendingPathComponent:kUYTBackupManifestName] atomically:YES];
        } @catch (NSException *e) {
            error = [NSString stringWithFormat:@"Backup failed: %@", e.reason ?: e.name];
        }
        NSString *summary = [NSString stringWithFormat:@"%lu videos, %lu files, %@.",
                             (unsigned long)rows.count, (unsigned long)files, UYTBackupSizeString(bytes)];
        UYTDebugInfo(@"[UYTBackup] staged %@ at %@ (%@)", summary, backup, error ?: @"ok");

        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                if (error) {
                    [fm removeItemAtPath:stagingRoot error:nil];
                    UYTBackupAlert(presenter, @"Export failed", error, nil);
                    return;
                }
                UYTBackupCoordinator *c = [UYTBackupCoordinator new];
                c.mode = UYTBackupModeExport;
                c.presenter = presenter;
                c.stagingRoot = stagingRoot;
                c.summary = summary;
                gUYTBackupActive = c;
                UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                    initForExportingURLs:@[[NSURL fileURLWithPath:backup isDirectory:YES]] asCopy:YES];
                picker.delegate = c;
                [UYTBackupTopController(presenter) presentViewController:picker animated:YES completion:nil];
            }];
        });
    });
}

#pragma mark - Import

void UYTBackupPresentImport(UIViewController *presenter) {
    if (!UYTBackupLibraryDir()) {
        UYTBackupAlert(presenter, @"Open Downloads first",
            @"uYou has not created its downloads library on this install yet. Open the uYou Downloads screen once, then import again.", nil);
        return;
    }
    UYTBackupCoordinator *c = [UYTBackupCoordinator new];
    c.mode = UYTBackupModeImport;
    c.presenter = presenter;
    gUYTBackupActive = c;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.delegate = c;
    picker.allowsMultipleSelection = NO;
    [UYTBackupTopController(presenter) presentViewController:picker animated:YES completion:nil];
}

// Copy one file out of the (possibly iCloud) backup, downloading it if needed.
static BOOL UYTBackupCoordinatedCopy(NSURL *src, NSString *dst, NSError **err) {
    __block BOOL ok = NO;
    __block NSError *inner = nil;
    NSError *coordErr = nil;
    NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coord coordinateReadingItemAtURL:src options:NSFileCoordinatorReadingWithoutChanges error:&coordErr byAccessor:^(NSURL *readURL) {
        NSError *e = nil;
        ok = [[NSFileManager defaultManager] copyItemAtURL:readURL toURL:[NSURL fileURLWithPath:dst] error:&e];
        inner = e;
    }];
    if (err) *err = inner ?: coordErr;
    return ok;
}

static void UYTBackupRunImport(NSURL *folder, UIViewController *presenter) {
    UIAlertController *progress = [UIAlertController alertControllerWithTitle:@"Importing downloads" message:@"Reading backup..." preferredStyle:UIAlertControllerStyleAlert];
    [UYTBackupTopController(presenter) presentViewController:progress animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [folder startAccessingSecurityScopedResource];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *error = nil;
        NSUInteger copied = 0, skipped = 0, failed = 0;
        unsigned long long bytes = 0;
        NSInteger added = 0;
        @try {
            NSString *root = folder.path;
            NSString *bak = nil;
            if ([fm fileExistsAtPath:[[root stringByAppendingPathComponent:kUYTBackupLibraryName] stringByAppendingPathComponent:kUYTBackupDBName]]) {
                bak = [root stringByAppendingPathComponent:kUYTBackupLibraryName];
            } else if ([fm fileExistsAtPath:[root stringByAppendingPathComponent:kUYTBackupDBName]]) {
                bak = root;   // the user picked the inner uYou folder
            }
            NSString *libDir = UYTBackupLibraryDir();
            if (!bak) {
                error = @"This folder is not a uYouEnhanced downloads backup (no uYou/uyoudb.sqlite inside).";
            } else if (!libDir) {
                error = @"uYou's downloads library was not found. Open the uYou Downloads screen once, then try again.";
            } else {
                // 1. Media, thumbnails and other library files.
                NSMutableArray<NSString *> *rels = [NSMutableArray array];
                NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:bak];
                for (NSString *rel in en) {
                    BOOL isDir = NO;
                    [fm fileExistsAtPath:[bak stringByAppendingPathComponent:rel] isDirectory:&isDir];
                    if (!isDir && !UYTBackupIsTransientFile(rel) && ![rel.lastPathComponent isEqualToString:kUYTBackupManifestName]) {
                        [rels addObject:rel];
                    }
                }
                NSString *containerSrc = [root stringByAppendingPathComponent:kUYTBackupContainerName];
                NSMutableArray<NSString *> *containerRels = [NSMutableArray array];
                if (bak != root && [fm fileExistsAtPath:containerSrc]) {
                    NSDirectoryEnumerator<NSString *> *cen = [fm enumeratorAtPath:containerSrc];
                    for (NSString *rel in cen) {
                        BOOL isDir = NO;
                        [fm fileExistsAtPath:[containerSrc stringByAppendingPathComponent:rel] isDirectory:&isDir];
                        if (!isDir && ![rel.pathComponents containsObject:@".."]) [containerRels addObject:rel];
                    }
                }
                NSUInteger total = rels.count + containerRels.count, done = 0;
                NSArray *jobs = @[@[bak, libDir, rels], @[containerSrc, NSHomeDirectory(), containerRels]];
                for (NSArray *job in jobs) {
                    NSString *srcBase = job[0], *dstBase = job[1];
                    for (NSString *rel in (NSArray<NSString *> *)job[2]) {
                        @autoreleasepool {
                            done++;
                            NSString *dst = [dstBase stringByAppendingPathComponent:rel];
                            if (!UYTBackupPathIsInside(dst, NSHomeDirectory())) { failed++; continue; }
                            NSString *src = [srcBase stringByAppendingPathComponent:rel];
                            unsigned long long size = [[fm attributesOfItemAtPath:src error:nil] fileSize];
                            if ([fm fileExistsAtPath:dst]) { skipped++; continue; }   // never overwrite
                            [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                            NSError *e = nil;
                            if (UYTBackupCoordinatedCopy([NSURL fileURLWithPath:src], dst, &e)) {
                                copied++;
                                bytes += size;
                            } else {
                                failed++;
                                UYTDebugWarn(@"[UYTBackup] import of %@ failed: %@", rel, e.localizedDescription);
                            }
                            if (done % 5 == 0 || done == total) {
                                NSString *msg = [NSString stringWithFormat:@"Copying files %lu of %lu (%@)...",
                                                 (unsigned long)done, (unsigned long)total, UYTBackupSizeString(bytes)];
                                dispatch_async(dispatch_get_main_queue(), ^{ progress.message = msg; });
                            }
                        }
                    }
                }
                // 2. Library rows (with paths rebased onto this install).
                NSString *tmpDB = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"UYTImport-%@.sqlite", NSUUID.UUID.UUIDString]];
                NSError *e = nil;
                if (UYTBackupCoordinatedCopy([NSURL fileURLWithPath:[bak stringByAppendingPathComponent:kUYTBackupDBName]], tmpDB, &e)) {
                    NSArray *rows = UYTBackupReadRows(tmpDB);
                    NSString *mergeErr = nil;
                    added = UYTBackupMergeRows([libDir stringByAppendingPathComponent:kUYTBackupDBName], rows, &mergeErr);
                    if (added < 0) error = [NSString stringWithFormat:@"Files were copied, but the library could not be updated: %@", mergeErr ?: @"unknown error"];
                    [fm removeItemAtPath:tmpDB error:nil];
                } else {
                    error = [NSString stringWithFormat:@"Could not read the backup library: %@", e.localizedDescription ?: @"unknown error"];
                }
            }
        } @catch (NSException *ex) {
            error = [NSString stringWithFormat:@"Import failed: %@", ex.reason ?: ex.name];
        }
        if (scoped) [folder stopAccessingSecurityScopedResource];
        UYTDebugInfo(@"[UYTBackup] import: %ld rows added, %lu copied, %lu already present, %lu failed (%@)",
                     (long)added, (unsigned long)copied, (unsigned long)skipped, (unsigned long)failed, error ?: @"ok");

        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                if (error) {
                    UYTBackupAlert(presenter, @"Import problem", error, nil);
                    return;
                }
                NSString *msg = [NSString stringWithFormat:@"%ld videos added to the library, %lu files copied (%@), %lu already present%@.\n\nRestart YouTube to see them in Downloads.",
                                 (long)added, (unsigned long)copied, UYTBackupSizeString(bytes), (unsigned long)skipped,
                                 failed ? [NSString stringWithFormat:@", %lu failed", (unsigned long)failed] : @""];
                UYTBackupAlert(presenter, @"Downloads imported", msg, @[
                    [UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil],
                    [UIAlertAction actionWithTitle:@"Restart now" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { UYTBackupRestartApp(); }],
                ]);
            }];
        });
    });
}

#pragma mark - Button on uYou's Downloads screen

@interface DownloadsPagerVC : UIViewController
@end

static void *kUYTBackupButtonKey = &kUYTBackupButtonKey;

%hook DownloadsPagerVC
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try {
        if (objc_getAssociatedObject(self, kUYTBackupButtonKey)) return;
        __weak UIViewController *weakSelf = self;
        UIMenu *menu = [UIMenu menuWithTitle:@"Back up downloads" children:@[
            [UIAction actionWithTitle:@"Export videos to folder" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                              handler:^(UIAction *a) { if (weakSelf) UYTBackupPresentExport(weakSelf); }],
            [UIAction actionWithTitle:@"Import videos from folder" image:[UIImage systemImageNamed:@"square.and.arrow.down"] identifier:nil
                              handler:^(UIAction *a) { if (weakSelf) UYTBackupPresentImport(weakSelf); }],
        ]];
        UIImage *icon = [UIImage systemImageNamed:@"externaldrive.badge.timemachine"] ?: [UIImage systemImageNamed:@"square.and.arrow.up.on.square"];
        UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithImage:icon menu:menu];
        item.accessibilityLabel = @"Back up downloads";
        NSArray *existing = self.navigationItem.rightBarButtonItems ?: @[];
        self.navigationItem.rightBarButtonItems = [existing arrayByAddingObject:item];
        objc_setAssociatedObject(self, kUYTBackupButtonKey, item, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {
        UYTDebugWarn(@"[UYTBackup] could not add the Downloads button: %@", e.reason ?: e.name);
    }
}
%end

%ctor {
    if (NSClassFromString(@"DownloadsPagerVC")) %init;
}
