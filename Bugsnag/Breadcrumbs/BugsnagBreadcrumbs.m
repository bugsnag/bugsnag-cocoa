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

#import <fcntl.h>
#import <stdatomic.h>
#import <sys/mman.h>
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

#pragma mark - Persistent buffer

//
// Breadcrumbs are also persisted so that they are accessible at next launch if an
// OOM or thermal kill is detected.
//
// They are stored in a single memory-mapped file that is used as a ring buffer of
// length-prefixed JSON records:
//
//   [header][length|JSON][length|JSON]...[wrap marker][free space]
//
// Records never straddle the end of the buffer; when a record does not fit before
// the end, a wrap marker is written (if there is room for one) and the record is
// written at offset 0. Because the file is mapped with MAP_SHARED, the kernel keeps
// records that have been copied into the mapping even if the process is killed
// immediately afterwards.
//

static const uint32_t BSGBreadcrumbBufferMagic = 0x42534243; // "BSBC"
static const uint32_t BSGBreadcrumbBufferVersion = 1;
static const uint32_t BSGBreadcrumbBufferWrapMarker = UINT32_MAX;

// The number of bytes reserved per breadcrumb when sizing the buffer. Breadcrumbs
// that are larger than this reduce the number of breadcrumbs that can be persisted.
static const size_t BSGBreadcrumbBufferBytesPerBreadcrumb = 512;

static NSString * const BSGBreadcrumbBufferFileName = @"breadcrumbs.bin";

struct bsg_breadcrumb_buffer_header {
    uint32_t magic;
    uint32_t version;
    uint32_t capacity;  // Size of the data region that follows the header
    uint32_t count;     // Number of records; only used to enforce maxBreadcrumbs
    // The offset of the oldest record (low 32 bits) and the offset at which the next
    // record will be written (high 32 bits); head == tail when the buffer is empty.
    // These are updated together with a single store so that the records they refer
    // to are always consistent, even if the process is killed during an update.
    _Atomic(uint64_t) positions;
};

struct bsg_breadcrumb_buffer {
    struct bsg_breadcrumb_buffer_header *header;
    uint8_t *data;
    uint32_t capacity;
    size_t mappedSize;
};

static void BSGBreadcrumbBufferGetPositions(struct bsg_breadcrumb_buffer_header *header, uint32_t *head, uint32_t *tail) {
    const uint64_t positions = atomic_load_explicit(&header->positions, memory_order_acquire);
    *head = (uint32_t)positions;
    *tail = (uint32_t)(positions >> 32);
}

static void BSGBreadcrumbBufferSetPositions(struct bsg_breadcrumb_buffer_header *header, uint32_t head, uint32_t tail) {
    // The release ordering ensures that records are written before they become visible.
    atomic_store_explicit(&header->positions, ((uint64_t)tail << 32) | head, memory_order_release);
}

static BOOL BSGBreadcrumbBufferHeaderIsValid(struct bsg_breadcrumb_buffer_header *header, size_t size) {
    if (size < sizeof(*header) ||
        header->magic != BSGBreadcrumbBufferMagic ||
        header->version != BSGBreadcrumbBufferVersion ||
        header->capacity > size - sizeof(*header)) {
        return NO;
    }
    uint32_t head, tail;
    BSGBreadcrumbBufferGetPositions(header, &head, &tail);
    return head <= header->capacity && tail <= header->capacity;
}

/// Returns the length of the record at `offset`, or the wrap marker if there is no record there.
static uint32_t BSGBreadcrumbBufferLengthAt(const uint8_t *data, uint32_t capacity, uint32_t offset) {
    if (capacity - offset < sizeof(uint32_t)) {
        return BSGBreadcrumbBufferWrapMarker;
    }
    uint32_t length;
    memcpy(&length, data + offset, sizeof(length));
    return length;
}

static void BSGBreadcrumbBufferReset(struct bsg_breadcrumb_buffer_header *header, uint32_t capacity) {
    BSGBreadcrumbBufferSetPositions(header, 0, 0);
    header->count = 0;
    header->capacity = capacity;
    header->version = BSGBreadcrumbBufferVersion;
    header->magic = BSGBreadcrumbBufferMagic;
}

/// Returns the records from oldest to newest, or nil if the buffer is corrupt.
/// The header must have been validated against the size of `data`.
static NSArray<NSData *> * BSGBreadcrumbBufferCopyRecords(struct bsg_breadcrumb_buffer_header *header,
                                                          const uint8_t *data) {
    const uint32_t capacity = header->capacity;
    uint32_t head, tail;
    BSGBreadcrumbBufferGetPositions(header, &head, &tail);
    
    NSMutableArray<NSData *> *records = [NSMutableArray array];
    // Records occupy [head, tail) or, if they have wrapped, [head, wrap marker) and [0, tail)
    BOOL wrapped = NO;
    uint32_t offset = head;
    while (offset != tail) {
        uint32_t length = BSGBreadcrumbBufferLengthAt(data, capacity, offset);
        if (length == BSGBreadcrumbBufferWrapMarker) {
            if (wrapped || head <= tail) {
                return nil;
            }
            wrapped = YES;
            offset = 0;
            continue;
        }
        if (length > capacity - offset - sizeof(uint32_t)) {
            return nil;
        }
        [records addObject:[NSData dataWithBytes:data + offset + sizeof(uint32_t) length:length]];
        offset += sizeof(uint32_t) + length;
        if ((wrapped || head <= tail) && offset > tail) {
            return nil;
        }
    }
    return records;
}

/// Resets the buffer if its header is not valid for this mapping, e.g. if another
/// mapping of the file with a different capacity has reset it.
static void BSGBreadcrumbBufferEnsureValid(struct bsg_breadcrumb_buffer *buffer) {
    if (!BSGBreadcrumbBufferHeaderIsValid(buffer->header, buffer->mappedSize) ||
        buffer->header->capacity != buffer->capacity) {
        BSGBreadcrumbBufferReset(buffer->header, buffer->capacity);
    }
}

static void BSGBreadcrumbBufferRemoveOldest(struct bsg_breadcrumb_buffer *buffer) {
    struct bsg_breadcrumb_buffer_header *header = buffer->header;
    const uint32_t capacity = buffer->capacity;
    uint32_t head, tail;
    BSGBreadcrumbBufferGetPositions(header, &head, &tail);
    if (head == tail) {
        return;
    }
    uint32_t length = BSGBreadcrumbBufferLengthAt(buffer->data, capacity, head);
    if (length == BSGBreadcrumbBufferWrapMarker && tail < head) {
        head = 0;
        length = BSGBreadcrumbBufferLengthAt(buffer->data, capacity, head);
    }
    if (length > capacity - head - sizeof(uint32_t) ||
        (head < tail && head + sizeof(uint32_t) + length > tail)) {
        bsg_log_err(@"Persisted breadcrumbs are corrupt; discarding them");
        BSGBreadcrumbBufferReset(header, capacity);
        return;
    }
    BSGBreadcrumbBufferSetPositions(header, head + (uint32_t)sizeof(uint32_t) + length, tail);
    if (header->count > 0) {
        header->count--;
    }
}

/// Appends a record, removing the oldest records as necessary to make room for it.
/// Returns NO if the record is too large to ever fit in the buffer.
static BOOL BSGBreadcrumbBufferAppend(struct bsg_breadcrumb_buffer *buffer, NSData *record, uint32_t maxCount) {
    BSGBreadcrumbBufferEnsureValid(buffer);
    struct bsg_breadcrumb_buffer_header *header = buffer->header;
    const uint32_t capacity = buffer->capacity;
    if (maxCount == 0 || record.length > capacity - sizeof(uint32_t)) {
        return NO;
    }
    const uint32_t length = (uint32_t)record.length;
    const uint32_t size = (uint32_t)sizeof(uint32_t) + length;
    
    // head == tail means empty, so the buffer must never become exactly full.
    uint32_t head, tail, offset;
    BOOL wrap = NO;
    for (;;) {
        if (header->count >= maxCount) {
            BSGBreadcrumbBufferRemoveOldest(buffer);
            continue;
        }
        BSGBreadcrumbBufferGetPositions(header, &head, &tail);
        if (head == tail) {
            // Empty; start from the beginning to make the most space available.
            header->count = 0;
            if (tail != 0) {
                BSGBreadcrumbBufferSetPositions(header, 0, 0);
                head = tail = 0;
            }
        }
        if (head <= tail) {
            // Free space is [tail, capacity) and [0, head)
            if (capacity - tail >= size) {
                offset = tail;
                break;
            }
            if (head > size) {
                offset = 0;
                wrap = YES;
                break;
            }
        } else if (head - tail > size) {
            // Free space is [tail, head)
            offset = tail;
            break;
        }
        BSGBreadcrumbBufferRemoveOldest(buffer);
    }
    
    // The record (and wrap marker) are written before the positions are updated so
    // that the positions never refer to a partially written record.
    memcpy(buffer->data + offset, &length, sizeof(length));
    memcpy(buffer->data + offset + sizeof(length), record.bytes, length);
    if (wrap && capacity - tail >= sizeof(uint32_t)) {
        memcpy(buffer->data + tail, &BSGBreadcrumbBufferWrapMarker, sizeof(uint32_t));
    }
    BSGBreadcrumbBufferSetPositions(header, head, offset + size);
    header->count++;
    return YES;
}

/// Maps the buffer file into memory, preserving any breadcrumbs it already contains.
static BOOL BSGBreadcrumbBufferOpen(struct bsg_breadcrumb_buffer *buffer, NSString *path, unsigned int maxBreadcrumbs) {
    struct bsg_breadcrumb_buffer_header fileHeader;
    
    const size_t pageSize = (size_t)getpagesize();
    const size_t mappedSize = (sizeof(fileHeader) + maxBreadcrumbs * BSGBreadcrumbBufferBytesPerBreadcrumb
                               + pageSize - 1) / pageSize * pageSize;
    const uint32_t capacity = (uint32_t)(mappedSize - sizeof(fileHeader));
    
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
    if (fd == -1) {
        bsg_log_warn(@"Could not open %@", path);
        return NO;
    }
    // This file is created with low-level APIs for memory mapping, so apply
    // Bugsnag's Apple backup policy here instead of relying on JSON helpers.
    [BSGFilesystem applyFileBackupSupportToPath:path];
    
    // NSFileProtectionComplete invalidates mappings 10 seconds after device is
    // locked, so must be disabled to prevent segfaults when accessing the buffer.
    if (!BSGDisableNSFileProtectionComplete(path)) {
        close(fd);
        return NO;
    }
    
    struct stat st;
    if (fstat(fd, &st) != 0) {
        bsg_log_warn(@"fstat failed: %d", errno);
        close(fd);
        return NO;
    }
    
    // If maxBreadcrumbs has changed since the buffer was written, its records are
    // copied into the resized buffer.
    NSArray<NSData *> *previousRecords = nil;
    if (pread(fd, &fileHeader, sizeof(fileHeader), 0) == sizeof(fileHeader) &&
        BSGBreadcrumbBufferHeaderIsValid(&fileHeader, (size_t)st.st_size) &&
        fileHeader.capacity != capacity) {
        NSMutableData *contents = [NSMutableData dataWithLength:sizeof(fileHeader) + fileHeader.capacity];
        if (pread(fd, contents.mutableBytes, contents.length, 0) == (ssize_t)contents.length) {
            previousRecords = BSGBreadcrumbBufferCopyRecords(contents.mutableBytes,
                                                             (const uint8_t *)contents.bytes + sizeof(fileHeader));
        }
    }
    
    // The file is never shrunk because other mappings of it would crash (SIGBUS)
    // when accessing pages beyond the new end of file.
    if (st.st_size < (off_t)mappedSize && ftruncate(fd, (off_t)mappedSize) != 0) {
        bsg_log_warn(@"ftruncate failed: %d", errno);
        close(fd);
        return NO;
    }
    
    void *ptr = mmap(NULL, mappedSize, PROT_READ | PROT_WRITE, MAP_FILE | MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) {
        bsg_log_warn(@"mmap failed: %d", errno);
        return NO;
    }
    
    buffer->header = ptr;
    buffer->data = (uint8_t *)ptr + sizeof(fileHeader);
    buffer->capacity = capacity;
    buffer->mappedSize = mappedSize;
    
    if (previousRecords) {
        BSGBreadcrumbBufferReset(buffer->header, capacity);
        for (NSData *record in previousRecords) {
            BSGBreadcrumbBufferAppend(buffer, record, maxBreadcrumbs);
        }
    } else {
        BSGBreadcrumbBufferEnsureValid(buffer);
        // The count is not updated atomically with the positions, so recompute it.
        NSArray<NSData *> *records = BSGBreadcrumbBufferCopyRecords(buffer->header, buffer->data);
        if (records) {
            buffer->header->count = (uint32_t)records.count;
        } else {
            bsg_log_err(@"Persisted breadcrumbs are corrupt; discarding them");
            BSGBreadcrumbBufferReset(buffer->header, capacity);
        }
    }
    return YES;
}

#pragma mark -

@interface BugsnagBreadcrumbs ()

@property (readonly, nonatomic) NSString *breadcrumbsPath;

@property (nonatomic) BugsnagConfiguration *config;
@property (nonatomic) unsigned int nextBreadcrumbNumber;
@property (nonatomic) unsigned int maxBreadcrumbs;

/// The persisted buffer, or NULL if breadcrumbs are not being persisted.
@property (readonly, nonatomic) struct bsg_breadcrumb_buffer *buffer;

@end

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
    
    if (_maxBreadcrumbs > 0 && [self shouldWriteToDisk]) {
        _buffer = calloc(1, sizeof(struct bsg_breadcrumb_buffer));
        if (_buffer && !BSGBreadcrumbBufferOpen(_buffer, [self bufferPath], _maxBreadcrumbs)) {
            free(_buffer);
            _buffer = NULL;
        }
        if (_buffer && _buffer->header->count == 0) {
            // Breadcrumbs written by earlier versions of the SDK as individual files
            // are imported so that they can be included in an OOM event.
            for (NSData *record in [self legacyBreadcrumbFileContents]) {
                BSGBreadcrumbBufferAppend(_buffer, record, _maxBreadcrumbs);
            }
        }
    }
    
    return self;
}

- (void)dealloc {
    if (_buffer) {
        munmap(_buffer->header, _buffer->mappedSize);
        free(_buffer);
    }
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
        
        if (writeToDisk && self.buffer) {
            if (!BSGBreadcrumbBufferAppend(self.buffer, data, self.maxBreadcrumbs)) {
                bsg_log_debug(@"Breadcrumb of %lu bytes is too large to persist", (unsigned long)data.length);
            }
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
    @synchronized (self) {
        struct bsg_breadcrumb_list_item *item = atomic_exchange(&g_breadcrumbs_head, NULL);
        while (item) {
            struct bsg_breadcrumb_list_item *next = item->next;
            free(item);
            item = next;
        }
        self.nextBreadcrumbNumber = 0;
        if (self.buffer) {
            BSGBreadcrumbBufferReset(self.buffer->header, self.buffer->capacity);
        }
    }
    const BOOL isPersisting = self.buffer != NULL;
    dispatch_async(BSGGetFileSystemQueue(), ^{
        [self removeLegacyBreadcrumbFiles];
        if (!isPersisting) {
            // Breadcrumbs from an earlier launch must not be reported with an OOM
            // from a later launch that did not persist its own breadcrumbs.
            NSError *error = nil;
            if (![[[NSFileManager alloc] init] removeItemAtPath:[self bufferPath] error:&error] &&
                !([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError)) {
                bsg_log_err(@"Unable to delete persisted breadcrumbs: %@", error);
            }
        }
    });
}

#pragma mark - File storage

- (NSString *)bufferPath {
    return [self.breadcrumbsPath stringByAppendingPathComponent:BSGBreadcrumbBufferFileName];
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

- (NSArray<BugsnagBreadcrumb *> *)cachedBreadcrumbs {
    NSArray<NSData *> *records;
    @synchronized (self) {
        if (!self.buffer) {
            return @[];
        }
        BSGBreadcrumbBufferEnsureValid(self.buffer);
        records = BSGBreadcrumbBufferCopyRecords(self.buffer->header, self.buffer->data);
        if (!records) {
            bsg_log_err(@"Persisted breadcrumbs are corrupt; discarding them");
            BSGBreadcrumbBufferReset(self.buffer->header, self.buffer->capacity);
            return @[];
        }
    }
    
    NSMutableArray<BugsnagBreadcrumb *> *breadcrumbs = [NSMutableArray arrayWithCapacity:records.count];
    for (NSData *data in records) {
        NSError *error = nil;
        NSDictionary *JSONObject = BSGJSONDictionaryFromData(data, 0, &error);
        if (!JSONObject) {
            bsg_log_err(@"Unable to parse breadcrumb: %@", error);
            continue;
        }
        BugsnagBreadcrumb *breadcrumb = [BugsnagBreadcrumb breadcrumbFromDict:JSONObject];
        if (!breadcrumb) {
            bsg_log_err(@"Unexpected breadcrumb payload in persisted buffer");
            continue;
        }
        [breadcrumbs addObject:breadcrumb];
    }
    return breadcrumbs;
}

#pragma mark - Legacy file storage

//
// Earlier versions of the SDK persisted each breadcrumb as a separate file named "<number>.json".
//

- (BOOL)isLegacyBreadcrumbFile:(NSString *)file {
    // Partially written files have names like ".dat.nosync43c9.RZFc3z"
    return [file hasPrefix:@"."] || [file.pathExtension isEqual:@"json"];
}
- (NSArray<NSData *> *)legacyBreadcrumbFileContents {
    NSError *error = nil;
    
    NSArray<NSString *> *filenames = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.breadcrumbsPath error:&error];
    if (!filenames) {
        bsg_log_err(@"Unable to read breadcrumbs: %@", error);
        return @[];
    }
    
    // We cannot use NSString's -localizedStandardCompare: because its sorting may vary by locale.
    filenames = [filenames sortedArrayUsingComparator:^NSComparisonResult(NSString *name1, NSString *name2) {
        long long value1 = [[name1 stringByDeletingPathExtension] longLongValue];
        long long value2 = [[name2 stringByDeletingPathExtension] longLongValue];
        if (value1 < value2) { return NSOrderedAscending; }
        if (value1 > value2) { return NSOrderedDescending; }
        return NSOrderedSame;
    }];
    
    NSMutableArray<NSData *> *contents = [NSMutableArray array];
    
    for (NSString *file in filenames) {
        if ([file hasPrefix:@"."] || ![file.pathExtension isEqual:@"json"]) {
            // Ignore the buffer file and partially written files
            continue;
        }
        NSString *path = [self.breadcrumbsPath stringByAppendingPathComponent:file];
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
        if (!data) {
            bsg_log_err(@"Unable to read breadcrumb: %@", error);
            continue;
        }
        [contents addObject:data];
    }
    
    return contents;
}

- (void)removeLegacyBreadcrumbFiles {
    NSFileManager *fileManager = [[NSFileManager alloc] init];
    NSArray<NSString *> *filenames = [fileManager contentsOfDirectoryAtPath:self.breadcrumbsPath error:nil];
    for (NSString *file in filenames) {
        if (![self isLegacyBreadcrumbFile:file]) {
            continue;
        }
        NSError *error = nil;
        NSString *path = [self.breadcrumbsPath stringByAppendingPathComponent:file];
        if (![fileManager removeItemAtPath:path error:&error] &&
            !([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError)) {
            bsg_log_err(@"Unable to delete old breadcrumb: %@", error);
        }
    }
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
