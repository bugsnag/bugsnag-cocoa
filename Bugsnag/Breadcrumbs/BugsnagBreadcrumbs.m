//
//  BugsnagBreadcrumbs.m
//  Bugsnag
//
//  Created by Jamie Lynch on 26/03/2020.
//  Copyright © 2020 Bugsnag. All rights reserved.
//

#import "BugsnagBreadcrumbs.h"

#import "BSGFileLocations.h"
#import "BSGFilesystem.h"
#import "BSGJSONSerialization.h"
#import "BSGUtils.h"
#import "BSG_KSCrashReportWriter.h"
#import "BSG_RFC3339DateTool.h"
#import "BugsnagBreadcrumb+Private.h"
#import "BugsnagCollections.h"
#import "BugsnagConfiguration+Private.h"
#import "BugsnagLogger.h"

#import <errno.h>
#import <fcntl.h>
#import <stdatomic.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

//
// Breadcrumbs are stored as a linked list of JSON encoded C strings
// so that they are accessible at crash time.
//

struct bsg_breadcrumb_list_item {
    struct bsg_breadcrumb_list_item *next;
    char jsonData[]; // MUST be null terminated
};

static _Atomic(struct bsg_breadcrumb_list_item *) g_breadcrumbs_head;
static atomic_bool g_writing_crash_report;

#pragma mark - Persistent store

//
// Breadcrumbs are also persisted so that they are accessible at next launch if an OOM or thermal kill is detected.
//
// They are stored in breadcrumbs.bin: a header block followed by one 4 KB slot per breadcrumb (maxBreadcrumbs slots),
// used as a ring. Breadcrumb number n (counting from 1 after each reset) is written to slot (n - 1) % slotCount, so
// once the ring is full each breadcrumb overwrites the oldest one.
//
//   [header, 4 KB][slot 0, 4 KB][slot 1, 4 KB]...    slot: [number, 8][length, 4][flags, 4][JSON, up to 4080]
//
// A breadcrumb whose JSON does not fit in a slot is written in full to "<generation>-<number>.overflow" in the same
// directory, and its slot holds only the length and BSGBreadcrumbSlotOverflow. The generation, in the header, is a
// random number chosen at each reset, so a file name is never reused. Overflow files are deleted when their slot is
// reused or the store is reset, so breadcrumbs are never truncated and the directory never holds more than slotCount
// of them.
//
// Crash safety: a slot is written with two pwrite() calls: first the record with number 0, so a slot that is being
// overwritten is never read as either breadcrumb, then the number. An overflow file is written before the number, so
// a slot never refers to a partly written file. Data written with pwrite() survives the process being killed (an OOM
// or thermal kill). No fsync, by design: after a reboot BSGRunContext reports no kill for the launch before it, so
// the file is not read.
//
// Breadcrumbs that fit in a slot are written on the calling thread, under the same lock as the in-memory list: two
// pwrite() calls, no file created. Creating a file takes milliseconds, so overflow files are written, and replaced ones
// deleted, on a serial queue of their own (never the shared file system queue, where breadcrumb writes used to delay
// saving events); the slot's number is written once the file is complete, unless the slot has been reused meanwhile.
// A kill before then loses just that breadcrumb. Write failures (e.g. a full disk) are logged; the breadcrumb is kept
// in memory.
//
// The descriptor is kept open for the life of the store, which is how it keeps working while the device is locked
// (BSGOpenFileWithoutCompleteProtection changes NSFileProtectionComplete to NSFileProtectionCompleteUnlessOpen). It
// is locked with flock(), so another process using the same directory (e.g. a second copy of a macOS app) does not
// persist breadcrumbs. In the same process, a new store takes the file over from the previous one.
//
// If the file cannot be opened or locked, breadcrumbs are kept in memory only.
//
// Earlier versions of the SDK wrote each breadcrumb to "<number>.json". If the store has no breadcrumbs, those files
// (if any) are read instead, as the previous launch was made by such a version; -removeAllBreadcrumbs deletes them.
//

#define BSGBreadcrumbStoreMagic         0x52425342u // "BSBR" in little-endian order
#define BSGBreadcrumbStoreVersion       1u

// One file system allocation block, so writing a slot touches one block.
#define BSGBreadcrumbSlotSize           4096u
// The header has a block to itself, so that the slots are aligned to blocks.
#define BSGBreadcrumbStoreHeaderSize    ((off_t)BSGBreadcrumbSlotSize)
// Larger than BugsnagConfiguration's maximum maxBreadcrumbs; a header with more slots is not valid.
#define BSGBreadcrumbStoreMaxSlotCount  1000u

#define BSGBreadcrumbSlotOverflow       1u

static NSString * const BSGBreadcrumbStoreFileName = @"breadcrumbs.bin";
static NSString * const BSGBreadcrumbOverflowExtension = @"overflow";

struct bsg_breadcrumb_store_header {
    uint32_t magic;
    uint32_t version;
    uint32_t slotSize;
    uint32_t slotCount;
    uint32_t generation; // Names this store's overflow files; chosen at random at each reset
    uint32_t reserved;
};

struct bsg_breadcrumb_slot_header {
    uint64_t number;    // 0 if the slot is empty or being written
    uint32_t length;    // Length of the JSON
    uint32_t flags;     // BSGBreadcrumbSlotOverflow if the JSON is in "<generation>-<number>.overflow"
};

_Static_assert(sizeof(struct bsg_breadcrumb_slot_header) == 16, "slot header must be 16 bytes");

#define BSGBreadcrumbSlotPayloadSize ((uint32_t)(BSGBreadcrumbSlotSize - sizeof(struct bsg_breadcrumb_slot_header)))

static off_t BSGBreadcrumbSlotOffset(uint32_t slot) {
    return BSGBreadcrumbStoreHeaderSize + (off_t)slot * BSGBreadcrumbSlotSize;
}

static BOOL BSGBreadcrumbStoreWrite(int fd, const void *bytes, size_t length, off_t offset) {
    while (length > 0) {
        const ssize_t written = pwrite(fd, bytes, length, offset);
        if (written < 0) {
            if (errno == EINTR) {
                continue;
            }
            return NO;
        }
        if (written == 0) {
            errno = EIO;
            return NO;
        }
        bytes = (const uint8_t *)bytes + written;
        length -= (size_t)written;
        offset += written;
    }
    return YES;
}

/// Returns NO on error or if the file ends first (e.g. a slot that has never been written).
static BOOL BSGBreadcrumbStoreRead(int fd, void *bytes, size_t length, off_t offset) {
    while (length > 0) {
        const ssize_t count = pread(fd, bytes, length, offset);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            return NO;
        }
        if (count == 0) {
            return NO;
        }
        bytes = (uint8_t *)bytes + count;
        length -= (size_t)count;
        offset += count;
    }
    return YES;
}

static BOOL BSGBreadcrumbStoreReadHeader(int fd, struct bsg_breadcrumb_store_header *header) {
    return (BSGBreadcrumbStoreRead(fd, header, sizeof(*header), 0) &&
            header->magic == BSGBreadcrumbStoreMagic &&
            header->version == BSGBreadcrumbStoreVersion &&
            header->slotSize == BSGBreadcrumbSlotSize &&
            header->slotCount > 0 && header->slotCount <= BSGBreadcrumbStoreMaxSlotCount);
}

/// Whether breadcrumbs.bin may have been initialised by a launch with this version of the SDK, given that it has no
/// valid header: YES unless it is empty. An empty file is what a store creates when it opens (at the first launch after
/// an upgrade, before the previous launch's breadcrumbs are read); contents without a valid header are a damaged store.
static BOOL BSGBreadcrumbStoreWithoutHeaderMayBeInitialised(int fd) {
    struct stat st;
    return fstat(fd, &st) != 0 || st.st_size != 0;
}

/// Whether `header` can be a breadcrumb written to `slot` of a ring of `slotCount` slots.
static BOOL BSGBreadcrumbSlotIsValid(const struct bsg_breadcrumb_slot_header *header, uint32_t slot, uint32_t slotCount) {
    if (header->number == 0 || (header->number - 1) % slotCount != slot || header->length == 0) {
        return NO;
    }
    if (header->flags == 0) {
        return header->length <= BSGBreadcrumbSlotPayloadSize;
    }
    return header->flags == BSGBreadcrumbSlotOverflow;
}

static dispatch_queue_t BSGBreadcrumbOverflowQueue(void) {
    static dispatch_once_t onceToken;
    static dispatch_queue_t queue;
    dispatch_once(&onceToken, ^{
        // Objects autoreleased by a block are released when it ends: otherwise they would only be released when the
        // queue goes idle, so during a burst of large breadcrumbs they (and the JSON they refer to) would accumulate.
        dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        attributes = dispatch_queue_attr_make_with_qos_class(attributes, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("com.bugsnag.breadcrumbs.overflow", attributes);
    });
    return queue;
}

static NSString * BSGBreadcrumbOverflowName(uint32_t generation, uint64_t number) {
    return [NSString stringWithFormat:@"%08x-%llu.%@", generation, (unsigned long long)number, BSGBreadcrumbOverflowExtension];
}

// Only files with the exact names the SDK writes are read or deleted; anything else in the directory is left alone.

/// Whether `length` characters of `name` from `start` are decimal digits (at least one).
static BOOL BSGBreadcrumbNameHasDigits(NSString *name, NSUInteger start, NSUInteger length) {
    if (length == 0 || start + length > name.length) {
        return NO;
    }
    for (NSUInteger i = start; i < start + length; i++) {
        const unichar c = [name characterAtIndex:i];
        if (c < '0' || c > '9') {
            return NO;
        }
    }
    return YES;
}

/// Whether `length` characters of `name` from `start` are ASCII letters or digits.
static BOOL BSGBreadcrumbNameHasAlphanumerics(NSString *name, NSUInteger start, NSUInteger length) {
    if (start + length > name.length) {
        return NO;
    }
    for (NSUInteger i = start; i < start + length; i++) {
        const unichar c = [name characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) {
            return NO;
        }
    }
    return YES;
}

/// Whether `length` characters of `name` from `start` are lowercase hexadecimal digits.
static BOOL BSGBreadcrumbNameHasHexDigits(NSString *name, NSUInteger start, NSUInteger length) {
    if (start + length > name.length) {
        return NO;
    }
    for (NSUInteger i = start; i < start + length; i++) {
        const unichar c = [name characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
            return NO;
        }
    }
    return YES;
}

/// "<generation>-<number>.overflow", as BSGBreadcrumbOverflowName() writes.
static BOOL BSGBreadcrumbIsOverflowName(NSString *name) {
    NSString *suffix = [@"." stringByAppendingString:BSGBreadcrumbOverflowExtension];
    if (name.length < 10 + suffix.length || ![name hasSuffix:suffix] || [name characterAtIndex:8] != '-' ||
        !BSGBreadcrumbNameHasHexDigits(name, 0, 8)) {
        return NO;
    }
    return BSGBreadcrumbNameHasDigits(name, 9, name.length - 9 - suffix.length);
}

/// "<number>.json", written by earlier versions of the SDK.
static BOOL BSGBreadcrumbIsLegacyName(NSString *name) {
    return [name hasSuffix:@".json"] && BSGBreadcrumbNameHasDigits(name, 0, name.length - 5);
}

/// A partially written file of an earlier version of the SDK, which wrote "<number>.json" atomically. Foundation names
/// the temporary file ".dat.nosync43c9.RZFc3z" on older OS versions and "5.json.sb-ae4f5909-uk5Fse" on newer ones.
static BOOL BSGBreadcrumbIsLegacyTemporaryName(NSString *name) {
    // ".dat.nosync" + 4 hex + "." + 6 alphanumerics
    if (name.length == 22 && [name hasPrefix:@".dat.nosync"]) {
        return (BSGBreadcrumbNameHasHexDigits(name, 11, 4) && [name characterAtIndex:15] == '.' &&
                BSGBreadcrumbNameHasAlphanumerics(name, 16, 6));
    }
    // "<number>.json" + ".sb-" + 8 hex + "-" + 6 alphanumerics
    const NSRange marker = [name rangeOfString:@".json.sb-"];
    if (marker.location == NSNotFound || name.length != NSMaxRange(marker) + 15) {
        return NO;
    }
    const NSUInteger start = NSMaxRange(marker);
    return (BSGBreadcrumbNameHasDigits(name, 0, marker.location) && BSGBreadcrumbNameHasHexDigits(name, start, 8) &&
            [name characterAtIndex:start + 8] == '-' && BSGBreadcrumbNameHasAlphanumerics(name, start + 9, 6));
}

/// Writes a large breadcrumb's JSON to its own file. Not with NSData, which would also fsync() it (see the crash safety
/// note above). Returns NO with errno set on error.
static BOOL BSGBreadcrumbWriteOverflowFile(NSString *path, NSData *data) {
    const int fd = BSGOpenFileWithoutFollowingLinks(path, O_WRONLY | O_CREAT | O_TRUNC);
    if (fd == -1) {
        return NO;
    }
    const BOOL success = BSGBreadcrumbStoreWrite(fd, data.bytes, data.length, 0);
    const int error = errno;
    close(fd);
    if (!success) {
        unlink(path.fileSystemRepresentation);
        errno = error;
        return NO;
    }
    // As the per-breadcrumb JSON files of earlier versions were, so every file in the directory has the backup policy
    [BSGFilesystem applyFileBackupSupportToPath:path];
    return YES;
}

/// The largest breadcrumb file of an earlier SDK version that is read. Breadcrumbs have no size limit, so this is far
/// above any realistic one; it only stops something else in the directory being read into memory.
static const off_t BSGBreadcrumbLegacyFileMaxSize = 16 * 1024 * 1024;

/// Reads a breadcrumb file without following a link at `path`, and only if it is a regular file of exactly
/// `expectedLength` bytes, or (if `expectedLength` is negative) of at most `maxLength` bytes. Returns nil otherwise.
static NSData * BSGBreadcrumbReadFile(NSString *path, off_t expectedLength, off_t maxLength) {
    const int fd = BSGOpenFileWithoutFollowingLinks(path, O_RDONLY);
    if (fd == -1) {
        return nil;
    }
    NSMutableData *data = nil;
    struct stat info;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) &&
        (expectedLength >= 0 ? info.st_size == expectedLength : info.st_size <= maxLength)) {
        data = [NSMutableData dataWithLength:(NSUInteger)info.st_size];
        if (data && !BSGBreadcrumbStoreRead(fd, data.mutableBytes, data.length, 0)) {
            data = nil;
        }
    }
    close(fd);
    return data;
}

typedef NS_ENUM(NSInteger, BSGBreadcrumbStoreState) {
    /// Breadcrumbs are not persisted: maxBreadcrumbs is 0, or OOMs and thermal kills are not reported.
    BSGBreadcrumbStoreStateDisabled,
    /// The file is open and locked.
    BSGBreadcrumbStoreStateOpen,
    /// The file could not be opened, or was handed over to a newer store in this process, or another process holds
    /// the lock. Breadcrumbs are kept in memory only.
    BSGBreadcrumbStoreStateUnavailable,
};

#pragma mark -

@interface BugsnagBreadcrumbs ()

@property (readonly, nonatomic) NSString *breadcrumbsPath;

@property (nonatomic) BugsnagConfiguration *config;
@property (nonatomic) unsigned int nextBreadcrumbNumber;
@property (nonatomic) unsigned int maxBreadcrumbs;

// Persistent store state, accessed under @synchronized (self)

@property (nonatomic) BSGBreadcrumbStoreState storeState;
/// Whether the file may belong to another store (another process holds the lock, or it was handed over), so it must
/// not be deleted.
@property (nonatomic) BOOL storeInUseElsewhere;
/// breadcrumbs.bin, while storeState is BSGBreadcrumbStoreStateOpen; else -1.
@property (nonatomic) int fd;
/// The number of slots: maxBreadcrumbs.
@property (nonatomic) uint32_t slotCount;
/// Whether nextNumber and the slots' overflow flags have been read or reset since the file was opened.
@property (nonatomic) BOOL storeReady;
/// The number of the next breadcrumb to be written.
@property (nonatomic) uint64_t nextNumber;
/// Whether the last write failed (so that failures are logged once until a write succeeds).
@property (nonatomic) BOOL lastWriteFailed;
/// Names the overflow files of the store's current contents (see the header).
@property (nonatomic) uint32_t generation;
/// One flag per slot: whether it refers to a complete overflow file. Allocated once, slotCount bytes.
@property (nonatomic) uint8_t *overflowSlots;
/// Per slot: the number of the breadcrumb whose overflow file is being written, else 0. Allocated once.
@property (nonatomic) uint64_t *pendingOverflowNumbers;
/// A slot's worth of bytes in which records are assembled. Allocated once.
@property (nonatomic) uint8_t *slotBuffer;

@end

// The store that holds breadcrumbs.bin in this process; guarded by @synchronized ([BugsnagBreadcrumbs class]).
// A process has one breadcrumbs directory ([BSGFileLocations current] is created once), so this is its store.
static __weak BugsnagBreadcrumbs *g_openStore;

#pragma mark -


@implementation BugsnagBreadcrumbs

- (instancetype)initWithConfiguration:(BugsnagConfiguration *)config {
    if (!(self = [super init])) {
        return nil;
    }

    _config = config;
    // Capture maxBreadcrumbs to protect against config being changed after initialization
    _maxBreadcrumbs = (unsigned int)config.maxBreadcrumbs;

    _breadcrumbsPath = [BSGFileLocations current].breadcrumbs;
    _fd = -1;
    _storeState = BSGBreadcrumbStoreStateDisabled;

    if (_maxBreadcrumbs > 0 && [self shouldWriteToDisk]) {
        [self openStore];
    }

    return self;
}

- (void)dealloc {
    if (_fd != -1) {
        close(_fd);
    }
    free(_overflowSlots);
    free(_pendingOverflowNumbers);
    free(_slotBuffer);
}

- (NSArray<BugsnagBreadcrumb *> *)breadcrumbs {
    NSMutableArray<BugsnagBreadcrumb *> *breadcrumbs = [NSMutableArray array];
    @synchronized (self) {
        for (struct bsg_breadcrumb_list_item *item = atomic_load(&g_breadcrumbs_head); item != NULL; item = item->next) {
            NSError *error = nil;
            NSData *data = [NSData dataWithBytesNoCopy:item->jsonData length:strlen(item->jsonData) freeWhenDone:NO];
            NSDictionary *JSONObject = BSGJSONDictionaryFromData(data, 0, &error);
            if (!JSONObject) {
                bsg_log_err(@"Unable to parse breadcrumb: %@", error);
                continue;
            }
            BugsnagBreadcrumb *breadcrumb = [BugsnagBreadcrumb breadcrumbFromDict:JSONObject];
            if (!breadcrumb) {
                bsg_log_err(@"Unexpected breadcrumb payload in buffer");
                continue;
            }
            [breadcrumbs addObject:breadcrumb];
        }
    }
    return breadcrumbs;
}

- (NSArray<BugsnagBreadcrumb *> *)breadcrumbsBeforeDate:(nonnull NSDate *)date {
    // Because breadcrumbs are stored with only millisecond accuracy, we must also round the beforeDate in the same way.
    NSString *dateString = [BSG_RFC3339DateTool stringFromDate:date];
    return BSGArrayMap(self.breadcrumbs, ^id _Nullable(BugsnagBreadcrumb *crumb) {
        // Using `timestampString` is more efficient because `timestamp` is a computed by parsing `timestampString`.
        if ([crumb.timestampString compare:dateString] == NSOrderedDescending) {
            return nil;
        }
        return crumb;
    });
}

- (void)addBreadcrumb:(BugsnagBreadcrumb *)crumb {
    if (self.maxBreadcrumbs == 0) {
        return;
    }
    if (![crumb isValid] || ![self shouldSendBreadcrumb:crumb]) {
        return;
    }
    NSData *data = [self dataForBreadcrumb:crumb];
    if (!data) {
        return;
    }
    [self addBreadcrumbWithData:data writeToDisk:[self shouldWriteToDisk]];
}

- (void)addBreadcrumbWithData:(NSData *)data writeToDisk:(BOOL)writeToDisk {
    struct bsg_breadcrumb_list_item *newItem = calloc(1, sizeof(struct bsg_breadcrumb_list_item) + data.length + 1);
    if (!newItem) {
        return;
    }
    [data getBytes:newItem->jsonData length:data.length];

    @synchronized (self) {
        const unsigned int breadcrumbNumber = self.nextBreadcrumbNumber;
        const BOOL deleteOld = breadcrumbNumber >= self.maxBreadcrumbs;
        self.nextBreadcrumbNumber = breadcrumbNumber + 1;

        struct bsg_breadcrumb_list_item *head = atomic_load(&g_breadcrumbs_head);
        if (head) {
            struct bsg_breadcrumb_list_item *tail = head;
            while (tail->next) {
                tail = tail->next;
            }
            tail->next = newItem;
            if (deleteOld) {
                atomic_store(&g_breadcrumbs_head, head->next);
                while (atomic_load(&g_writing_crash_report)) { continue; }
                free(head);
            }
        } else {
            atomic_store(&g_breadcrumbs_head, newItem);
        }

        if (writeToDisk) {
            [self persistBreadcrumbData:data];
        }
    }
}

- (BOOL)shouldSendBreadcrumb:(BugsnagBreadcrumb *)crumb {
    for (BugsnagOnBreadcrumbBlock block in self.config.onBreadcrumbBlocks) {
        @try {
            if (!block(crumb)) {
                return NO;
            }
        } @catch (NSException *exception) {
            bsg_log_err(@"Error from onBreadcrumb callback: %@", exception);
        }
    }
    return YES;
}

- (BOOL)shouldWriteToDisk {
#if TARGET_OS_WATCH
    return NO;
#else
    return self.config.enabledErrorTypes.ooms || self.config.enabledErrorTypes.thermalKills;
#endif
}

- (void)removeAllBreadcrumbs {
    BOOL deleteStore = NO;
    @synchronized (self) {
        struct bsg_breadcrumb_list_item *item = atomic_exchange(&g_breadcrumbs_head, NULL);
        while (item) {
            struct bsg_breadcrumb_list_item *next = item->next;
            free(item);
            item = next;
        }
        self.nextBreadcrumbNumber = 0;
        if (self.storeState == BSGBreadcrumbStoreStateOpen) {
            [self resetStore];
        } else {
            // Breadcrumbs from an earlier launch must not be reported with an OOM from a later launch that did not
            // persist its own breadcrumbs. A file another store may be using is left alone.
            deleteStore = !self.storeInUseElsewhere;
        }
    }
    // Captures no reference to self, so that a store can be deallocated (closing its file) without waiting for this.
    NSString *directory = self.breadcrumbsPath;
    dispatch_async(BSGGetFileSystemQueue(), ^{
        [BugsnagBreadcrumbs removeFilesInDirectory:directory includingStore:deleteStore];
    });
}

#pragma mark - Persistent store

- (NSString *)storePath {
    return [self.breadcrumbsPath stringByAppendingPathComponent:BSGBreadcrumbStoreFileName];
}

- (NSString *)overflowPathForGeneration:(uint32_t)generation number:(uint64_t)number {
    return [self.breadcrumbsPath stringByAppendingPathComponent:BSGBreadcrumbOverflowName(generation, number)];
}

/// Opens and locks breadcrumbs.bin, taking it over from an earlier store in this process. Its contents are read later:
/// by -cachedBreadcrumbs, or before the first write (see -prepareStore).
- (void)openStore {
    @synchronized ([BugsnagBreadcrumbs class]) {
        // An earlier store's overflow files are completed first, so that this store reads their slots as written
        dispatch_sync(BSGBreadcrumbOverflowQueue(), ^{});
        [g_openStore closeStoreForHandOver];

        const int fd = [self openStoreFile];
        if (fd == -1) {
            const int error = errno;
            bsg_log_warn(@"Breadcrumbs will not be persisted: could not open %@ (%d)", BSGBreadcrumbStoreFileName, error);
            self.storeState = BSGBreadcrumbStoreStateUnavailable;
            return;
        }
        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            const int error = errno;
            if (error == EWOULDBLOCK) {
                bsg_log_info(@"Breadcrumbs will not be persisted because another Bugsnag client is using %@",
                             BSGBreadcrumbStoreFileName);
                close(fd);
                self.storeState = BSGBreadcrumbStoreStateUnavailable;
                self.storeInUseElsewhere = YES;
                return;
            }
            if (error != ENOTSUP && error != EOPNOTSUPP) {
                bsg_log_warn(@"Breadcrumbs will not be persisted: could not lock %@ (%d)", BSGBreadcrumbStoreFileName, error);
                close(fd);
                self.storeState = BSGBreadcrumbStoreStateUnavailable;
                return;
            }
            // A volume without locks: persist without one, as the feature flag store does.
        }

        self.overflowSlots = calloc(self.maxBreadcrumbs, sizeof(*self.overflowSlots));
        self.pendingOverflowNumbers = calloc(self.maxBreadcrumbs, sizeof(*self.pendingOverflowNumbers));
        self.slotBuffer = malloc(BSGBreadcrumbSlotSize);
        if (!self.overflowSlots || !self.pendingOverflowNumbers || !self.slotBuffer) {
            close(fd);
            self.storeState = BSGBreadcrumbStoreStateUnavailable;
            return;
        }

        self.fd = fd;
        self.slotCount = self.maxBreadcrumbs;
        self.storeState = BSGBreadcrumbStoreStateOpen;
        g_openStore = self;
    }
}

/// Opens (creating if needed) breadcrumbs.bin, creating the directory if it has been removed. Returns -1 with errno set.
- (int)openStoreFile {
    NSString *path = [self storePath];
    // As the feature flag store does: NSURL calls (protection class, backup policy) take about a millisecond, so they
    // are only made when the file is created; it keeps both. (BugsnagClient applies a changed backup setting to the
    // existing files at start.)
    int fd = BSGOpenFileWithoutFollowingLinks(path, O_RDWR);
    if (fd != -1 || errno != ENOENT) {
        return fd;
    }
    fd = BSGOpenFileWithoutCompleteProtection(path, O_RDWR | O_CREAT);
    if (fd == -1 && errno == EAGAIN) {
        // The file was replaced while its protection class was being changed
        fd = BSGOpenFileWithoutCompleteProtection(path, O_RDWR | O_CREAT);
    }
    if (fd == -1 && errno == ENOENT && ![BSGFilesystem ensurePathExists:self.breadcrumbsPath]) {
        fd = BSGOpenFileWithoutCompleteProtection(path, O_RDWR | O_CREAT);
    }
    return fd;
}

/// Called when a newer store in this process takes the file over: this store keeps breadcrumbs in memory only.
- (void)closeStoreForHandOver {
    @synchronized (self) {
        if (self.storeState != BSGBreadcrumbStoreStateOpen) {
            return;
        }
        close(self.fd);
        self.fd = -1;
        self.storeState = BSGBreadcrumbStoreStateUnavailable;
        self.storeInUseElsewhere = YES;
    }
}

/// Reads the numbers in the slots, so that breadcrumbs written before -removeAllBreadcrumbs continue the ring after
/// the previous launch's ones; resets the store if the file has no valid header for this number of slots.
/// Must be called under the store's lock (self) with the store open.
- (BOOL)prepareStore {
    if (self.storeReady) {
        return YES;
    }
    struct bsg_breadcrumb_store_header header;
    if (!BSGBreadcrumbStoreReadHeader(self.fd, &header) || header.slotCount != self.slotCount) {
        return [self resetStore];
    }
    self.generation = header.generation;
    memset(self.pendingOverflowNumbers, 0, self.slotCount * sizeof(*self.pendingOverflowNumbers));
    uint64_t newest = 0;
    for (uint32_t slot = 0; slot < self.slotCount; slot++) {
        struct bsg_breadcrumb_slot_header slotHeader;
        self.overflowSlots[slot] = 0;
        if (BSGBreadcrumbStoreRead(self.fd, &slotHeader, sizeof(slotHeader), BSGBreadcrumbSlotOffset(slot)) &&
            BSGBreadcrumbSlotIsValid(&slotHeader, slot, self.slotCount)) {
            self.overflowSlots[slot] = slotHeader.flags == BSGBreadcrumbSlotOverflow;
            newest = MAX(newest, slotHeader.number);
        }
    }
    self.nextNumber = newest + 1;
    self.storeReady = YES;
    return YES;
}

/// Empties the store: writes a new header for this number of slots and deletes overflow files.
/// Must be called under the store's lock (self) with the store open.
- (BOOL)resetStore {
    self.storeReady = NO;
    uint32_t generation;
    do {
        generation = arc4random();
    } while (generation == self.generation);
    const struct bsg_breadcrumb_store_header header = {
        .magic = BSGBreadcrumbStoreMagic,
        .version = BSGBreadcrumbStoreVersion,
        .slotSize = BSGBreadcrumbSlotSize,
        .slotCount = self.slotCount,
        .generation = generation,
    };
    // Truncating first means that a kill before the header is written leaves an empty store, never old slots.
    if (ftruncate(self.fd, 0) != 0 || !BSGBreadcrumbStoreWrite(self.fd, &header, sizeof(header), 0)) {
        bsg_log_warn(@"Could not reset persisted breadcrumbs: %d", errno);
        return NO;
    }
    self.generation = generation;
    memset(self.overflowSlots, 0, self.slotCount * sizeof(*self.overflowSlots));
    // Overflow files being written for the old contents are deleted when they complete (see -completeOverflowFile:)
    memset(self.pendingOverflowNumbers, 0, self.slotCount * sizeof(*self.pendingOverflowNumbers));
    self.nextNumber = 1;
    self.storeReady = YES;
    
    // The old contents' overflow files have other generations, so they can be deleted later
    NSString *directory = self.breadcrumbsPath;
    NSString *currentPrefix = [BSGBreadcrumbOverflowName(generation, 0) substringToIndex:9]; // "<generation>-"
    dispatch_async(BSGBreadcrumbOverflowQueue(), ^{
        NSArray<NSString *> *filenames = [[[NSFileManager alloc] init] contentsOfDirectoryAtPath:directory error:nil];
        for (NSString *file in filenames) {
            if (BSGBreadcrumbIsOverflowName(file) && ![file hasPrefix:currentPrefix]) {
                unlink([directory stringByAppendingPathComponent:file].fileSystemRepresentation);
            }
        }
    });
    return YES;
}

/// Writes a breadcrumb to the next slot. Must be called under the store's lock (self).
- (void)persistBreadcrumbData:(NSData *)data {
    if (self.storeState != BSGBreadcrumbStoreStateOpen || ![self prepareStore]) {
        return;
    }
    if (data.length > UINT32_MAX) {
        bsg_log_warn(@"Breadcrumb of %lu bytes is too large to persist", (unsigned long)data.length);
        return;
    }
    const int fd = self.fd;
    const uint64_t number = self.nextNumber;
    self.nextNumber = number + 1;
    const uint32_t slot = (uint32_t)((number - 1) % self.slotCount);
    const off_t offset = BSGBreadcrumbSlotOffset(slot);
    const BOOL overflow = data.length > BSGBreadcrumbSlotPayloadSize;
    
    // The breadcrumb this one replaces, if its JSON is in an overflow file
    NSString *replacedOverflowPath = nil;
    if (self.overflowSlots[slot] && number > self.slotCount) {
        replacedOverflowPath = [self overflowPathForGeneration:self.generation number:number - self.slotCount];
    }
    self.overflowSlots[slot] = 0;
    // An overflow file still being written for this slot is no longer needed
    self.pendingOverflowNumbers[slot] = 0;
    
    struct bsg_breadcrumb_slot_header *header = (struct bsg_breadcrumb_slot_header *)(void *)self.slotBuffer;
    header->number = 0;
    header->length = (uint32_t)data.length;
    header->flags = overflow ? BSGBreadcrumbSlotOverflow : 0;
    size_t recordLength = sizeof(*header);
    if (!overflow) {
        memcpy(self.slotBuffer + sizeof(*header), data.bytes, data.length);
        recordLength += data.length;
    }
    
    // 1. The record, with number 0 so that the slot is not read until it is complete
    BOOL success = BSGBreadcrumbStoreWrite(fd, self.slotBuffer, recordLength, offset);
    if (success && overflow) {
        // 2. The JSON, in an overflow file, then the number: see -completeOverflowFile:
        self.pendingOverflowNumbers[slot] = number;
        const uint32_t generation = self.generation;
        dispatch_async(BSGBreadcrumbOverflowQueue(), ^{
            [self completeOverflowFile:data generation:generation number:number slot:slot];
        });
    } else if (success) {
        // 2. The number, which makes the slot valid
        success = BSGBreadcrumbStoreWrite(fd, &number, sizeof(number), offset);
    }
    [self recordWriteResult:success error:errno];
    
    if (replacedOverflowPath) {
        // The slot no longer refers to it (or, if the first write failed, is no longer read; see -storedRecords)
        dispatch_async(BSGBreadcrumbOverflowQueue(), ^{
            unlink(replacedOverflowPath.fileSystemRepresentation);
        });
    }
}

/// Called on the overflow queue: writes a large breadcrumb's overflow file, then its slot's number, unless the slot has
/// been reused or the store reset or handed over meanwhile.
- (void)completeOverflowFile:(NSData *)data generation:(uint32_t)generation number:(uint64_t)number slot:(uint32_t)slot {
    @synchronized (self) {
        if (![self isPendingOverflowNumber:number generation:generation slot:slot]) {
            return; // Already replaced: not worth writing
        }
    }
    NSString *path = [self overflowPathForGeneration:generation number:number];
    BOOL success = BSGBreadcrumbWriteOverflowFile(path, data);
    int error = errno;
    @synchronized (self) {
        if (![self isPendingOverflowNumber:number generation:generation slot:slot]) {
            unlink(path.fileSystemRepresentation);
            return;
        }
        self.pendingOverflowNumbers[slot] = 0;
        if (success) {
            success = BSGBreadcrumbStoreWrite(self.fd, &number, sizeof(number), BSGBreadcrumbSlotOffset(slot));
            error = errno;
            if (!success) {
                unlink(path.fileSystemRepresentation);
            }
        }
        self.overflowSlots[slot] = success;
        [self recordWriteResult:success error:error];
    }
}

- (BOOL)isPendingOverflowNumber:(uint64_t)number generation:(uint32_t)generation slot:(uint32_t)slot {
    return (self.storeState == BSGBreadcrumbStoreStateOpen && self.generation == generation &&
            self.pendingOverflowNumbers[slot] == number);
}

/// Logs a failure, once until a write succeeds. Must be called under the store's lock (self).
- (void)recordWriteResult:(BOOL)success error:(int)error {
    if (!success && !self.lastWriteFailed) {
        bsg_log_warn(@"Unable to persist breadcrumb: %d", error);
    }
    self.lastWriteFailed = !success;
}

/// Whether breadcrumbs.bin may have been initialised by a launch with this version of the SDK: YES unless it does not
/// exist or is empty. (If it cannot be checked, legacy files might be older than it, so it is assumed to have been.)
/// For a store that could not open the file for writing (e.g. another process has it locked).
- (BOOL)storeFileMayBeInitialised {
    const int fd = BSGOpenFileWithoutFollowingLinks([self storePath], O_RDONLY);
    if (fd == -1) {
        return errno != ENOENT;
    }
    struct bsg_breadcrumb_store_header header;
    const BOOL initialised = (BSGBreadcrumbStoreReadHeader(fd, &header) ||
                              BSGBreadcrumbStoreWithoutHeaderMayBeInitialised(fd));
    close(fd);
    return initialised;
}

/// The JSON of the breadcrumbs in the store, oldest first, or nil if breadcrumbs.bin has never been initialised (it is
/// missing or empty: no launch with this version of the SDK has reset it).
/// Must be called under the store's lock (self).
/// Each record is referred to only by the array, so that -cachedBreadcrumbs can release it once it has been parsed.
- (nullable NSMutableArray<NSData *> *)storedRecords {
    if (self.storeState != BSGBreadcrumbStoreStateOpen) {
        // Its breadcrumbs cannot be read (another process may be writing them), but if it has been initialised any
        // legacy files are older than it, so none are read
        return [self storeFileMayBeInitialised] ? [NSMutableArray array] : nil;
    }
    const int fd = self.fd;
    struct bsg_breadcrumb_store_header header;
    if (!BSGBreadcrumbStoreReadHeader(fd, &header)) {
        // Its breadcrumbs cannot be read, but if it has been initialised any legacy files are older than it
        return BSGBreadcrumbStoreWithoutHeaderMayBeInitialised(fd) ? [NSMutableArray array] : nil;
    }
    // The file may have been written with a different maxBreadcrumbs, so its own slot count is used
    const uint32_t slotCount = header.slotCount;
    struct bsg_breadcrumb_slot_header *slots = calloc(slotCount, sizeof(*slots));
    if (!slots) {
        return [NSMutableArray array];
    }
    uint64_t newest = 0;
    for (uint32_t slot = 0; slot < slotCount; slot++) {
        if (!BSGBreadcrumbStoreRead(fd, &slots[slot], sizeof(slots[slot]), BSGBreadcrumbSlotOffset(slot)) ||
            !BSGBreadcrumbSlotIsValid(&slots[slot], slot, slotCount)) {
            slots[slot].number = 0;
            continue;
        }
        newest = MAX(newest, slots[slot].number);
    }
    // Only the newest slotCount numbers are current: a slot with an older one could not be overwritten (e.g. a full
    // disk), so its breadcrumb is no longer in the ring.
    const uint64_t oldest = newest > slotCount ? newest - slotCount + 1 : 1;

    NSMutableArray<NSData *> *records = [NSMutableArray arrayWithCapacity:slotCount];
    for (uint64_t number = oldest; newest != 0 && number <= newest; number++) {
        const uint32_t slot = (uint32_t)((number - 1) % slotCount);
        if (slots[slot].number != number) {
            continue;
        }
        @autoreleasepool {
            NSData *data = nil;
            if (slots[slot].flags == BSGBreadcrumbSlotOverflow) {
                data = BSGBreadcrumbReadFile([self overflowPathForGeneration:header.generation number:number],
                                             (off_t)slots[slot].length, 0);
                if (!data) {
                    bsg_log_debug(@"Persisted breadcrumb %llu is missing or incomplete", (unsigned long long)number);
                }
            } else {
                NSMutableData *buffer = [NSMutableData dataWithLength:slots[slot].length];
                if (buffer && BSGBreadcrumbStoreRead(fd, buffer.mutableBytes, buffer.length,
                                                     BSGBreadcrumbSlotOffset(slot) + (off_t)sizeof(slots[slot]))) {
                    data = buffer;
                }
            }
            if (data) {
                [records addObject:data];
            }
        }
    }
    free(slots);
    return records;
}

- (NSArray<BugsnagBreadcrumb *> *)cachedBreadcrumbs {
    // Overflow files being written are completed first
    dispatch_sync(BSGBreadcrumbOverflowQueue(), ^{});
    NSMutableArray<NSData *> *records;
    @synchronized (self) {
        records = [self storedRecords];
        if (!records) {
            // The previous launch may have been made by an earlier version of the SDK. Once a launch has initialised
            // the store, even if it then added no breadcrumbs, any legacy files are older than it: left by a launch
            // killed before -removeAllBreadcrumbs could delete them.
            records = [self legacyBreadcrumbFileContents];
        }
    }

    if (records.count > self.maxBreadcrumbs) {
        // maxBreadcrumbs may have been decreased since they were written
        [records removeObjectsInRange:NSMakeRange(0, records.count - self.maxBreadcrumbs)];
    }

    // Each record is released once parsed, so that the JSON of all of them and all their breadcrumbs are not held at
    // the same time (large breadcrumbs can each be megabytes). The records are reversed so that the oldest, which is
    // parsed first, can be removed from the end.
    for (NSUInteger i = 0, j = records.count; i + 1 < j; i++, j--) {
        [records exchangeObjectAtIndex:i withObjectAtIndex:j - 1];
    }
    NSMutableArray<BugsnagBreadcrumb *> *breadcrumbs = [NSMutableArray arrayWithCapacity:records.count];
    while (records.count) {
        @autoreleasepool {
            NSData *data = records.lastObject;
            [records removeLastObject];
            NSError *error = nil;
            NSDictionary *JSONObject = BSGJSONDictionaryFromData(data, 0, &error);
            if (!JSONObject) {
                bsg_log_err(@"Unable to parse breadcrumb: %@", error);
                continue;
            }
            BugsnagBreadcrumb *breadcrumb = [BugsnagBreadcrumb breadcrumbFromDict:JSONObject];
            if (!breadcrumb) {
                bsg_log_err(@"Unexpected breadcrumb payload in persisted breadcrumbs");
                continue;
            }
            [breadcrumbs addObject:breadcrumb];
        }
    }
    return breadcrumbs;
}

- (NSData *)dataForBreadcrumb:(BugsnagBreadcrumb *)breadcrumb {
    NSData *data = nil;
    NSError *error = nil;
    NSDictionary *json = [breadcrumb objectValue];
    if (!json || !(data = BSGJSONDataFromDictionary(json, &error))) {
        bsg_log_err(@"Unable to serialize breadcrumb: %@", error);
    }
    return data;
}

#pragma mark - File removal

/// Deletes the files written by earlier versions of the SDK and, if `includingStore`, the store and its overflow files.
+ (void)removeFilesInDirectory:(NSString *)directory includingStore:(BOOL)includingStore {
    [self removeFilesInDirectory:directory legacyFiles:YES storeFiles:NO];
    if (!includingStore) {
        return;
    }
    // This runs later than it was asked for, so a store may have opened breadcrumbs.bin meanwhile: its files are kept.
    // The class lock stops a store in this process opening the file while it is being deleted.
    @synchronized ([BugsnagBreadcrumbs class]) {
        if (g_openStore) {
            return;
        }
        // A store in another process holds the file's lock (see -openStore). The lock is taken here too, so that no
        // store can start using the file while it is being deleted. The files are kept unless that is known to be safe.
        NSString *storePath = [directory stringByAppendingPathComponent:BSGBreadcrumbStoreFileName];
        const int fd = BSGOpenFileWithoutFollowingLinks(storePath, O_RDONLY);
        if (fd == -1 && errno != ENOENT && errno != ELOOP) {
            // Without breadcrumbs.bin, no store can be using overflow files, and no store uses a link in its place
            // (stores do not follow links). Otherwise its lock cannot be checked.
            bsg_log_warn(@"Not removing %@: could not open it (%d)", BSGBreadcrumbStoreFileName, errno);
            return;
        }
        if (fd != -1 && flock(fd, LOCK_EX | LOCK_NB) != 0) {
            const int error = errno;
            // A volume without locks is used without one by stores too (see -openStore), so the files are removed
            if (error != ENOTSUP && error != EOPNOTSUPP) {
                if (error == EWOULDBLOCK) {
                    bsg_log_debug(@"Not removing %@ because another Bugsnag client is using it",
                                  BSGBreadcrumbStoreFileName);
                } else {
                    bsg_log_warn(@"Not removing %@: could not lock it (%d)", BSGBreadcrumbStoreFileName, error);
                }
                close(fd);
                return;
            }
        }
        [self removeFilesInDirectory:directory legacyFiles:NO storeFiles:YES];
        if (fd != -1) {
            close(fd);
        }
    }
}

+ (void)removeFilesInDirectory:(NSString *)directory legacyFiles:(BOOL)legacyFiles storeFiles:(BOOL)storeFiles {
    NSArray<NSString *> *filenames = [[[NSFileManager alloc] init] contentsOfDirectoryAtPath:directory error:nil];
    for (NSString *file in filenames) {
        const BOOL isLegacy = BSGBreadcrumbIsLegacyName(file) || BSGBreadcrumbIsLegacyTemporaryName(file);
        const BOOL isStore = [file isEqualToString:BSGBreadcrumbStoreFileName] || BSGBreadcrumbIsOverflowName(file);
        if (!(legacyFiles && isLegacy) && !(storeFiles && isStore)) {
            continue;
        }
        NSString *path = [directory stringByAppendingPathComponent:file];
        if (unlink(path.fileSystemRepresentation) != 0 && errno != ENOENT) {
            bsg_log_err(@"Unable to delete old breadcrumb file %@: %d", file, errno);
        }
    }
}

#pragma mark - Legacy file storage

//
// Earlier versions of the SDK persisted each breadcrumb as a separate file named "<number>.json".
//

- (NSMutableArray<NSData *> *)legacyBreadcrumbFileContents {
    NSArray<NSString *> *filenames = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.breadcrumbsPath error:nil];

    NSMutableArray<NSString *> *legacyFiles = [NSMutableArray array];
    for (NSString *file in filenames) {
        // Only "<number>.json": partially written files, the current store's files and anything else are ignored
        if (BSGBreadcrumbIsLegacyName(file)) {
            [legacyFiles addObject:file];
        }
    }

    // We cannot use NSString's -localizedStandardCompare: because its sorting may vary by locale.
    [legacyFiles sortUsingComparator:^NSComparisonResult(NSString *name1, NSString *name2) {
        long long value1 = [[name1 stringByDeletingPathExtension] longLongValue];
        long long value2 = [[name2 stringByDeletingPathExtension] longLongValue];
        if (value1 < value2) { return NSOrderedAscending; }
        if (value1 > value2) { return NSOrderedDescending; }
        return NSOrderedSame;
    }];

    NSMutableArray<NSData *> *contents = [NSMutableArray arrayWithCapacity:legacyFiles.count];
    for (NSString *file in legacyFiles) {
        @autoreleasepool {
            NSString *path = [self.breadcrumbsPath stringByAppendingPathComponent:file];
            NSData *data = BSGBreadcrumbReadFile(path, -1, BSGBreadcrumbLegacyFileMaxSize);
            if (!data) {
                bsg_log_err(@"Unable to read breadcrumb file %@ (not a regular file, too large or unreadable)", file);
                continue;
            }
            [contents addObject:data];
        }
    }

    return contents;
}

@end

#pragma mark -

void BugsnagBreadcrumbsWriteCrashReport(const BSG_KSCrashReportWriter *writer,
                                        bool __unused requiresAsyncSafety) {
    atomic_store(&g_writing_crash_report, true);

    writer->beginArray(writer, "breadcrumbs");

    struct bsg_breadcrumb_list_item *item = atomic_load(&g_breadcrumbs_head);
    while (item) {
        writer->addJSONElement(writer, NULL, item->jsonData);
        item = item->next;
    }

    writer->endContainer(writer);

    atomic_store(&g_writing_crash_report, false);
}
