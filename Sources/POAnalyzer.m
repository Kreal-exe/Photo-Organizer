#import "POAnalyzer.h"
#import "POStrings.h"
#import "POSettings.h"
#import "POModel.h"
#import "PONudityClassifier.h"
#import "POFaces.h"
#import "POSimilarCopies.h"
#import "POObjectIndex.h"
#import "POPictureText.h"
#import "POKinds.h"
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>
#import <sys/stat.h>
#import <CommonCrypto/CommonDigest.h>

/// Longest side of the picture handed to the models; they work on far smaller inputs than a full photo.
static const NSInteger POAnalysisPixelSize = 512;
/// Faces in a group shot are small, so face grouping looks at a larger version.
static const NSInteger POFacePixelSize = 1280;
/// Labels below this confidence are noise.
static const float POLabelMinimumConfidence = 0.3f;
static const NSInteger POMaximumVideoFrames = 5;

#pragma mark - Remembered results

/// identity of a file → {"l": {label: confidence}, "n": {model id: score}, "f": [face embedding], "b": [face box], "p": people in the photo, "h": visual hash (0 when the picture is too plain to have one), "t": the text written in the picture, lower-cased, "te": whether it is a caption at the top or the bottom, "kv": MobileCLIP's vectors of the picture — its centre and the whole of it — float16 (see POKinds.h)}. The identity survives moving and
/// renaming the file on its volume; the name and size are also kept for finding the same file after a copy to another disk.
@interface POAnalysisCache : NSObject
@property (class, nonatomic, readonly) POAnalysisCache *sharedCache;
+ (nullable NSString *)keyForURL:(NSURL *)url;
- (nullable NSString *)portableKeyForURL:(NSURL *)url;
- (nullable NSDictionary *)recordForKey:(NSString *)key;
- (void)prepareWindowsCacheForRootURL:(NSURL *)rootURL;
- (void)rebuildNameSizeIndex;
- (void)indexRecord:(NSString *)key record:(NSDictionary *)record;
- (void)setLabels:(nullable NSDictionary *)labels nudityScore:(nullable NSNumber *)score model:(nullable NSString *)model
            faces:(nullable NSArray<NSData *> *)faces visualHash:(nullable NSNumber *)visualHash forKey:(NSString *)key;
- (void)setPeopleCount:(NSInteger)count forKey:(NSString *)key;
- (void)setFaceBoxes:(NSArray *)boxes forKey:(NSString *)key;
- (void)setText:(NSString *)text atEdge:(BOOL)atEdge forKey:(NSString *)key;
- (void)setKindVectors:(NSArray<NSData *> *)vectors forKey:(NSString *)key;
- (void)save;
- (void)removeAll;
@end

static NSDictionary *POAnalysisIdentityForKey(NSString *key) {
    NSArray<NSString *> *parts = [key componentsSeparatedByString:@"|"];
    if (parts.count != 2) return nil;
    NSArray<NSString *> *numbers = [parts[0] componentsSeparatedByString:@"-"];
    if (numbers.count != 4) return nil;
    unsigned long long size = 0;
    if (sscanf(numbers[2].UTF8String, "%llu", &size) != 1) return nil;
    NSString *base64 = [parts[1] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    base64 = [base64 stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
    while (base64.length % 4) base64 = [base64 stringByAppendingString:@"="];
    NSData *nameData = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    NSString *name = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
    return name ? @{@"name": name, @"size": @(size)} : nil;
}

static NSString *POAnalysisNameSizeKey(NSString *name, unsigned long long size) {
    return [NSString stringWithFormat:@"%@\x1f%llu", name.lowercaseString, size];
}

@implementation POAnalysisCache {
    NSMutableDictionary<NSString *, NSDictionary *> *_records;
    NSMutableDictionary<NSString *, id> *_recordsByNameAndSize; // cache key, or NSNull when ambiguous
    NSUInteger _unsaved;
    NSURL *_libraryRootURL;
    NSMutableSet<NSString *> *_preparedRoots;
}

+ (POAnalysisCache *)sharedCache {
    static POAnalysisCache *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [POAnalysisCache new]; });
    return shared;
}

+ (NSURL *)fileURL {
    NSURL *support = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask
                                                 appropriateForURL:nil create:YES error:NULL];
    return [support URLByAppendingPathComponent:@"Photo Organizer/analysis.plist"];
}

+ (NSString *)keyForURL:(NSURL *)url {
    return [self.sharedCache portableKeyForURL:url];
}

- (NSString *)portableKeyForURL:(NSURL *)url {
    struct stat info;
    if (stat(url.fileSystemRepresentation, &info) != 0) return nil;
    NSString *legacy = [NSString stringWithFormat:@"%d-%llu-%lld-%ld", info.st_dev, (unsigned long long)info.st_ino,
                        (long long)info.st_size, (long)info.st_mtimespec.tv_sec];
    NSString *name = url.lastPathComponent.lowercaseString;
    NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
    NSString *encodedName = [[nameData base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    encodedName = [[encodedName stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
    NSString *suffix = [NSString stringWithFormat:@"|%@", encodedName];

    @synchronized (self) {
        // Upgrade an exact old key in place. Older macOS releases did not retain the file name in this cache.
        NSMutableDictionary *old = [_records[legacy] mutableCopy];
        NSString *key = [legacy stringByAppendingString:suffix];
        if (old && !_records[key]) {
            old[@"name"] = name;
            old[@"size"] = @(info.st_size);
            _records[key] = old;
            [self indexRecord:key record:old];
            _unsaved++;
        }
        if (_records[key]) return key;

        // Windows recognition records are keyed by this library's relative name and size.
        if (_libraryRootURL && [url.path hasPrefix:[_libraryRootURL.path stringByAppendingString:@"/"]]) {
            NSString *relative = [[url.path substringFromIndex:_libraryRootURL.path.length + 1] lowercaseString];
            NSData *relativeData = [relative dataUsingEncoding:NSUTF8StringEncoding];
            NSString *encodedPath = [[relativeData base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
            encodedPath = [[encodedPath stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
            NSString *windowsKey = [NSString stringWithFormat:@"windows|%@|%llu", encodedPath, (unsigned long long)info.st_size];
            if (_records[windowsKey]) return windowsKey;
        }

        // A name and size can move between folders and volumes. The index is built once, not by walking the whole
        // cache for every photo (which made a 50,000-file library take billions of comparisons).
        id match = _recordsByNameAndSize[POAnalysisNameSizeKey(name, (unsigned long long)info.st_size)];
        if ([match isKindOfClass:NSString.class]) return match;
    }
    return [legacy stringByAppendingString:suffix];
}

- (void)prepareWindowsCacheForRootURL:(NSURL *)rootURL {
    if (!rootURL) return;
    NSString *root = rootURL.URLByStandardizingPath.path;
    NSData *rootData = [root dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(rootData.bytes, (CC_LONG)rootData.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];

    @synchronized (self) {
        if (!_preparedRoots) _preparedRoots = [NSMutableSet set];
        if ([_preparedRoots containsObject:root]) return;
        [_preparedRoots addObject:root];
        _libraryRootURL = [NSURL fileURLWithPath:root isDirectory:YES];
    }

    NSURL *support = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask
                                                 appropriateForURL:nil create:YES error:NULL];
    NSURL *appData = [support URLByAppendingPathComponent:@"Photo Organizer" isDirectory:YES];
    NSURL *imports = [appData URLByAppendingPathComponent:@"recognition-imports" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:imports withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *output = [imports URLByAppendingPathComponent:[hex stringByAppendingPathExtension:@"plist"]];
    NSURL *source = [appData URLByAppendingPathComponent:@"recognition.bin"];
    NSDate *sourceDate = nil, *outputDate = nil;
    [source getResourceValue:&sourceDate forKey:NSURLContentModificationDateKey error:NULL];
    [output getResourceValue:&outputDate forKey:NSURLContentModificationDateKey error:NULL];
    if (!sourceDate) return;

    if (!outputDate || [outputDate compare:sourceDate] == NSOrderedAscending) {
        NSURL *script = [NSBundle.mainBundle URLForResource:@"import_windows_recognition" withExtension:@"py"];
        if (!script) return;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *python = nil;
        for (NSString *directory in @[@"/opt/homebrew/bin", @"/usr/local/bin", @"/Library/Frameworks/Python.framework/Versions/Current/bin", @"/usr/bin"]) {
            for (NSString *name in @[@"python3.15", @"python3.14", @"python3.13", @"python3.12", @"python3.11", @"python3.10", @"python3"]) {
                NSString *candidate = [directory stringByAppendingPathComponent:name];
                if ([fm isExecutableFileAtPath:candidate]) { python = candidate; break; }
            }
            if (python) break;
        }
        if (!python) return;
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:python];
        task.arguments = @[@"-I", script.path, @"--root", root, @"--support", appData.path, @"--output", output.path];
        task.standardInput = NSFileHandle.fileHandleWithNullDevice;
        task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        if (![task launchAndReturnError:NULL]) return;
        [task waitUntilExit];
        if (task.terminationStatus != 0) return;
    }
    NSDictionary *imported = [NSDictionary dictionaryWithContentsOfURL:output];
    if (![imported isKindOfClass:NSDictionary.class]) return;
    @synchronized (self) {
        [imported enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *record, BOOL *stop) {
            if (![record isKindOfClass:NSDictionary.class]) return;
            NSMutableDictionary *merged = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
            [merged addEntriesFromDictionary:record];
            _records[key] = merged;
        }];
        [self rebuildNameSizeIndex];
    }
}

- (instancetype)init {
    if ((self = [super init])) {
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfURL:POAnalysisCache.fileURL];
        _records = [saved isKindOfClass:NSDictionary.class] ? [saved mutableCopy] : [NSMutableDictionary dictionary];
        [self rebuildNameSizeIndex];
    }
    return self;
}

- (void)indexRecord:(NSString *)key record:(NSDictionary *)record {
    NSString *name = record[@"name"];
    NSNumber *size = record[@"size"];
    if (![name isKindOfClass:NSString.class] || ![size isKindOfClass:NSNumber.class]) return;
    NSString *indexKey = POAnalysisNameSizeKey(name, size.unsignedLongLongValue);
    id previous = _recordsByNameAndSize[indexKey];
    if (!previous) _recordsByNameAndSize[indexKey] = key;
    else if (![previous isEqual:key]) _recordsByNameAndSize[indexKey] = NSNull.null;
}

- (void)rebuildNameSizeIndex {
    _recordsByNameAndSize = [NSMutableDictionary dictionaryWithCapacity:_records.count];
    [_records enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *record, BOOL *stop) {
        [self indexRecord:key record:record];
    }];
}

- (NSDictionary *)recordForKey:(NSString *)key {
    @synchronized (self) {
        return _records[key];
    }
}

- (void)setLabels:(NSDictionary *)labels nudityScore:(NSNumber *)score model:(NSString *)model faces:(NSArray<NSData *> *)faces
       visualHash:(NSNumber *)visualHash forKey:(NSString *)key {
    BOOL shouldSave;
    @synchronized (self) {
        NSMutableDictionary *record = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:POAnalysisIdentityForKey(key) ?: @{}];
        if (labels) record[@"l"] = labels;
        if (faces) record[@"f"] = faces;
        if (visualHash) record[@"h"] = visualHash;
        if (score && model) {
            NSMutableDictionary *scores = [record[@"n"] mutableCopy] ?: [NSMutableDictionary dictionary];
            scores[model] = score;
            record[@"n"] = scores;
        }
        _records[key] = record;
        [self indexRecord:key record:record];
        shouldSave = ++_unsaved >= 500;   // a crash or a quit loses at most this many results
    }
    if (shouldSave) [self save];
}

- (void)setText:(NSString *)text atEdge:(BOOL)atEdge forKey:(NSString *)key {
    BOOL shouldSave;
    @synchronized (self) {
        NSMutableDictionary *record = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:POAnalysisIdentityForKey(key) ?: @{}];
        record[@"t"] = text;
        record[@"te"] = @(atEdge);
        _records[key] = record;
        [self indexRecord:key record:record];
        shouldSave = ++_unsaved >= 500;
    }
    if (shouldSave) [self save];
}

- (void)setKindVectors:(NSArray<NSData *> *)vectors forKey:(NSString *)key {
    BOOL shouldSave;
    @synchronized (self) {
        NSMutableDictionary *record = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:POAnalysisIdentityForKey(key) ?: @{}];
        // "k", the centre alone, came first: the two views replace it.
        [record removeObjectForKey:@"k"];
        record[@"kv"] = vectors;
        _records[key] = record;
        [self indexRecord:key record:record];
        shouldSave = ++_unsaved >= 500;
    }
    if (shouldSave) [self save];
}

- (void)setFaceBoxes:(NSArray *)boxes forKey:(NSString *)key {
    @synchronized (self) {
        NSMutableDictionary *record = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:POAnalysisIdentityForKey(key) ?: @{}];
        record[@"b"] = boxes;
        _records[key] = record;
        [self indexRecord:key record:record];
        _unsaved++;
    }
}

- (void)setPeopleCount:(NSInteger)count forKey:(NSString *)key {
    BOOL shouldSave;
    @synchronized (self) {
        NSMutableDictionary *record = [_records[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:POAnalysisIdentityForKey(key) ?: @{}];
        record[@"p"] = @(count);
        _records[key] = record;
        [self indexRecord:key record:record];
        shouldSave = ++_unsaved >= 500;
    }
    if (shouldSave) [self save];
}

- (void)save {
    NSData *data;
    @synchronized (self) {
        if (!_unsaved) return;
        _unsaved = 0;
        data = [NSPropertyListSerialization dataWithPropertyList:_records format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    }
    NSURL *file = POAnalysisCache.fileURL;
    [NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    [data writeToURL:file atomically:YES];
}

- (void)removeAll {
    @synchronized (self) {
        [_records removeAllObjects];
        [_recordsByNameAndSize removeAllObjects];
        _unsaved = 1;
    }
    [self save];
}

@end

#pragma mark - Pictures to analyse

/// Small decoded versions of what the file shows: the photo itself, or frames spread over a video.
static NSArray *POImagesForItem(POPhotoItem *item, NSInteger pixelSize) {
    NSMutableArray *images = [NSMutableArray array];
    if (item.isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:item.url options:nil];
        AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(POAnalysisPixelSize, POAnalysisPixelSize);
        double duration = CMTIME_IS_NUMERIC(asset.duration) ? CMTimeGetSeconds(asset.duration) : 0;
        NSInteger count = MIN(MAX((NSInteger)ceil(duration / 3), 1), POMaximumVideoFrames);
        for (NSInteger frame = 0; frame < count; frame++) {
            CMTime time = CMTimeMakeWithSeconds(duration * (frame + 0.5) / count, 600);
            CGImageRef image = [generator copyCGImageAtTime:time actualTime:NULL error:NULL];
            if (image) [images addObject:CFBridgingRelease(image)];
        }
    } else {
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)item.url, (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
        if (source) {
            NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                      (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                                      (id)kCGImageSourceThumbnailMaxPixelSize: @(pixelSize)};
            CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            if (image) [images addObject:CFBridgingRelease(image)];
            CFRelease(source);
        }
    }
    return images;
}

static NSDictionary<NSString *, NSNumber *> *POLabelsForImages(NSArray *images) {
    NSMutableDictionary<NSString *, NSNumber *> *labels = [NSMutableDictionary dictionary];
    for (id image in images) {
        VNClassifyImageRequest *request = [VNClassifyImageRequest new];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:(__bridge CGImageRef)image options:@{}];
        if (![handler performRequests:@[request] error:NULL]) continue;
        for (VNClassificationObservation *observation in request.results) {
            if (observation.confidence < POLabelMinimumConfidence) continue;
            if (observation.confidence > labels[observation.identifier].floatValue) {
                // Rounded so the property list stays small.
                labels[observation.identifier] = @(round(observation.confidence * 100) / 100);
            }
        }
    }
    return labels;
}

#pragma mark - Analyzer

@implementation POAnalyzer {
    NSArray<POPhotoItem *> *_items;
    atomic_bool _cancelled;
    atomic_uint_fast64_t _done;
}

- (instancetype)initWithItems:(NSArray<POPhotoItem *> *)items {
    if ((self = [super init])) {
        _items = [items copy];
    }
    return self;
}

- (void)cancel {
    atomic_store(&_cancelled, true);
}

+ (NSDictionary<NSString *, NSNumber *> *)labelsForImage:(CGImageRef)image {
    return POLabelsForImages(@[(__bridge id)image]);
}

+ (NSString *)cacheKeyForURL:(NSURL *)url {
    return [POAnalysisCache keyForURL:url];
}

static NSUInteger POResultsGeneration;

+ (void)removeAllCachedResults {
    [POAnalysisCache.sharedCache removeAll];
    // The prints for the search by object too: "Распознать заново" means everything.
    [POObjectIndex.sharedIndex removeAll];
    POResultsGeneration++;
}

+ (NSUInteger)resultsGeneration {
    return POResultsGeneration;
}

- (void)startWithProgress:(void (^)(NSUInteger, NSUInteger))progress completion:(void (^)(NSString *))completion {
    BOOL wantsLabels = POSettings.analyzesObjects;
    POModel *model = POSettings.detectsNudity ? POModel.selectedModel : nil;
    if (!model.isReady) model = nil;
    BOOL wantsFaces = POSettings.groupsFaces && POModel.faceModel.isReady;
    BOOL wantsKinds = POModel.pictureModel.isReady;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        POAnalysisCache *cache = POAnalysisCache.sharedCache;
        [cache prepareWindowsCacheForRootURL:self->_items.firstObject.rootURL];
        POObjectIndex *objectIndex = POObjectIndex.sharedIndex;
        NSString *modelKey = model.identifier;

        // First what is already known, so that searching works straight away on a folder seen before.
        NSMutableArray<POPhotoItem *> *pending = [NSMutableArray array];
        NSMutableArray<NSString *> *pendingKeys = [NSMutableArray array];
        for (POPhotoItem *item in self->_items) {
            if (item.isCloudOnly) continue;   // reading it would download it
            NSString *key = [POAnalysisCache keyForURL:item.url];
            if (!key) continue;
            NSDictionary *record = [cache recordForKey:key];
            NSDictionary *labels = wantsLabels ? record[@"l"] : nil;
            NSNumber *score = modelKey ? record[@"n"][modelKey] : nil;
            NSArray<NSData *> *faces = wantsFaces ? record[@"f"] : nil;
            item.labels = labels;
            item.nudityScore = score;
            item.faces = faces;
            NSArray *boxes = wantsFaces ? record[@"b"] : nil;
            item.faceBoxes = [boxes isKindOfClass:NSArray.class] && boxes.count == faces.count ? boxes : nil;
            item.peopleCount = wantsFaces ? record[@"p"] : nil;
            item.text = record[@"t"];
            item.textAtEdge = record[@"te"];
            NSArray<NSData *> *kindVectors = [record[@"kv"] isKindOfClass:NSArray.class] ? record[@"kv"] : nil;
            POSetKindVectors(item, kindVectors);
            if (kindVectors.count) [objectIndex setMobileCLIPVectors:kindVectors forKey:key];
            // Pictures and collages are told by MobileCLIP once its model is there; nothing to look at in a video.
            BOOL needsKinds = wantsKinds && !item.isVideo && kindVectors.count == 0;
            // Text came later than the rest: files analysed before are completed with it.
            // Where the text lies came later still: text read before is read again for it.
            BOOL needsText = (!item.text || !item.textAtEdge) && POWorthReadingText(item, labels ?: record[@"l"]);
            // Only photos with someone in a group need the count; it came after faces, so older results lack it.
            BOOL needsCount = wantsFaces && faces.count && !item.peopleCount;
            NSNumber *hash = record[@"h"];
            item.visualHash = hash.unsignedLongLongValue ? hash : nil;
            BOOL needsHash = !hash && !item.isVideo;
            BOOL needsObjects = wantsLabels && !item.isVideo && ![objectIndex hasVectorsForKey:key];
            // Face embeddings are image-only. Videos have no `f` entry in older Windows caches; treating that as a
            // cache miss queued every video through the face model on each first Mac scan, despite video faces not
            // being supported.
            if ((wantsLabels && !labels) || (modelKey && !score) || (wantsFaces && !item.isVideo && !faces) || needsCount || needsHash || needsObjects || needsText || needsKinds) {
                [pending addObject:item];
                [pendingKeys addObject:key];
            }
        }

        NSString *errorMessage = nil;
        PONudityClassifier *classifier = nil;
        if (model && pending.count && !atomic_load(&self->_cancelled)) {
            NSError *error = nil;
            classifier = [PONudityClassifier classifierWithModel:model error:&error];
            if (!classifier) errorMessage = error.localizedDescription ?: POL(@"Модель распознавания наготы не запустилась");
        }

        POFaceEmbedder *embedder = nil;
        if (wantsFaces && pending.count && !atomic_load(&self->_cancelled)) {
            NSError *error = nil;
            embedder = [POFaceEmbedder embedderWithError:&error];
            if (!embedder && !errorMessage) errorMessage = error.localizedDescription ?: POL(@"Модель лиц не запустилась");
        }

        POKindEncoder *kindEncoder = nil;
        if (wantsKinds && pending.count && !atomic_load(&self->_cancelled)) {
            NSError *error = nil;
            kindEncoder = [POKindEncoder encoderWithError:&error];
            if (!kindEncoder && !errorMessage) errorMessage = error.localizedDescription ?: POL(@"Модель картинок не запустилась");
        }

        NSUInteger total = pending.count;
        if (total && progress) dispatch_async(dispatch_get_main_queue(), ^{ progress(0, total); });
        dispatch_apply(total, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t index) {
            if (atomic_load(&self->_cancelled)) return;
            @autoreleasepool {
                POPhotoItem *item = pending[index];
                BOOL needsFaces = embedder && !item.isVideo && !item.faces;
                BOOL needsCount = wantsFaces && !item.isVideo && !item.peopleCount && (needsFaces || item.faces.count);
                NSArray *images = POImagesForItem(item, (needsFaces || needsCount) && !item.isVideo ? POFacePixelSize : POAnalysisPixelSize);
                NSDictionary *labels = nil;
                NSNumber *score = nil;
                NSArray<NSData *> *faces = nil;
                if (needsFaces) {
                    // Photos only for now: a video would need its faces tracked across frames.
                    NSInteger people = 0;
                    NSArray<NSArray<NSNumber *> *> *boxes = @[];
                    faces = item.isVideo || !images.count ? @[]
                          : [embedder embeddingsForFacesInImage:(__bridge CGImageRef)images.firstObject peopleCount:&people boxes:&boxes];
                    item.faces = faces;
                    item.faceBoxes = boxes;
                    [cache setFaceBoxes:boxes forKey:pendingKeys[index]];
                    if (needsCount && images.count) {
                        people = MAX(people, (NSInteger)faces.count);
                        item.peopleCount = @(people);
                        [cache setPeopleCount:people forKey:pendingKeys[index]];
                    }
                } else if (needsCount && images.count) {
                    NSInteger people = MAX([POFaceEmbedder peopleCountInImage:(__bridge CGImageRef)images.firstObject], (NSInteger)item.faces.count);
                    item.peopleCount = @(people);
                    [cache setPeopleCount:people forKey:pendingKeys[index]];
                }
                NSNumber *hash = nil;
                if (!item.isVideo && !item.visualHash && ![cache recordForKey:pendingKeys[index]][@"h"]) {
                    NSNumber *computed = images.count ? [POSimilarCopies visualHashOfImage:(__bridge CGImageRef)images.firstObject] : nil;
                    item.visualHash = computed;
                    hash = computed ?: @0;   // remembered either way, so plain pictures are not re-read on every launch
                }
                if (wantsLabels && !item.isVideo && images.count && ![objectIndex hasVectorsForKey:pendingKeys[index]]) {
                    // Prints for "search by object"; from the analysis-sized picture, whatever size faces needed.
                    CGImageRef picture = (__bridge CGImageRef)images.firstObject;
                    CGImageRef small = NULL;
                    if (MAX(CGImageGetWidth(picture), CGImageGetHeight(picture)) > POAnalysisPixelSize) {
                        CGFloat scale = (CGFloat)POAnalysisPixelSize / MAX(CGImageGetWidth(picture), CGImageGetHeight(picture));
                        size_t width = MAX(1, (size_t)(CGImageGetWidth(picture) * scale)), height = MAX(1, (size_t)(CGImageGetHeight(picture) * scale));
                        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                        CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
                        CGColorSpaceRelease(space);
                        CGContextDrawImage(context, CGRectMake(0, 0, width, height), picture);
                        small = CGBitmapContextCreateImage(context);
                        CGContextRelease(context);
                    }
                    [objectIndex setVectors:[POObjectIndex vectorsForImage:small ?: picture] forKey:pendingKeys[index]];
                    if (small) CGImageRelease(small);
                }
                if (kindEncoder && !item.isVideo && !item.pictureScore && images.count) {
                    NSArray<NSData *> *vectors = [kindEncoder vectorsForImage:(__bridge CGImageRef)images.firstObject];
                    if (vectors) {
                        POSetKindVectors(item, vectors);
                        [cache setKindVectors:vectors forKey:pendingKeys[index]];
                    }
                }
                if (wantsLabels && !item.labels) {
                    // Unreadable files get an empty result, so they are not retried on every launch.
                    item.labels = labels = POLabelsForImages(images);
                }
                // Text is read from the picture at a size OCR can work with, only where text is likely.
                if ((!item.text || !item.textAtEdge) && POWorthReadingText(item, item.labels)) {
                    // Two pictures at a time: reading text is the heaviest part, and the rest of the Mac (the grid's
                    // thumbnails among it) must not wait for it.
                    static dispatch_semaphore_t readers;
                    static dispatch_once_t once;
                    dispatch_once(&once, ^{ readers = dispatch_semaphore_create(2); });
                    dispatch_semaphore_wait(readers, DISPATCH_TIME_FOREVER);
                    NSArray *large = POImagesForItem(item, POTextPixelSize);
                    BOOL atEdge = NO;
                    NSString *text = POTextInImage((__bridge CGImageRef)large.firstObject, &atEdge);
                    large = nil;
                    dispatch_semaphore_signal(readers);
                    if (text) {   // nil: Vision failed, tried again next time
                        item.text = text;
                        item.textAtEdge = @(atEdge);
                        [cache setText:text atEdge:atEdge forKey:pendingKeys[index]];
                    }
                }
                if (classifier && !item.nudityScore) {
                    for (id image in images) {
                        NSNumber *frame = [classifier scoreForImage:(__bridge CGImageRef)image];
                        if (frame && frame.doubleValue >= score.doubleValue) score = frame;
                    }
                    if (!images.count) score = @0;
                    item.nudityScore = score;
                }
                if (labels || score || faces || hash) {
                    [cache setLabels:labels nudityScore:score model:modelKey faces:faces visualHash:hash forKey:pendingKeys[index]];
                }
            }
            NSUInteger done = (NSUInteger)atomic_fetch_add(&self->_done, 1) + 1;
            if (progress && (done % 10 == 0 || done == total)) dispatch_async(dispatch_get_main_queue(), ^{ progress(done, total); });
        });
        [classifier invalidate];
        [embedder invalidate];
        [cache save];
        [objectIndex save];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&self->_cancelled)) completion(errorMessage);
        });
    });
}

@end
