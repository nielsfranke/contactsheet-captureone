// SPDX-FileCopyrightText: 2026 Niels Franke
// SPDX-License-Identifier: MIT
//
// ContactSheet — Capture One publish plugin (principal class).
//
// Capture One renders the selected variants to temp JPEGs per -processingSettingsForAction:, then
// hands their paths to -startPublishingTask:…, which multipart-POSTs them to a ContactSheet gallery
// (Authorization: Bearer cs_pat_…). The Plugin-Manager settings (instance URL / API token / gallery)
// are provided via the COSettings protocol and persisted in a private NSUserDefaults suite.

#import <Cocoa/Cocoa.h>
#import <CaptureOnePlugins/CaptureOnePlugins.h>

#ifndef CS_SUITE  // the tests use their own suite, never the user's settings
#define CS_SUITE @"com.nielsfranke.contactsheet.captureone"
#endif
static NSString * const kSuite = CS_SUITE;
static NSString * const kURL = @"instanceURL";
static NSString * const kToken = @"apiToken";
static NSString * const kGalleryId = @"galleryId";
static NSString * const kGalleries = @"galleries"; // cached [{id,name,path,parent,share_token}]
static NSString * const kNewGallery = @"newGalleryName"; // publish-dialog "new gallery" name field
static NSString * const kFilter = @"galleryFilter";     // publish-dialog list filter
static NSString * const kCreate = @"createGalleryNow";  // publish-dialog "Create" checkbox
static NSString * const kMode = @"newGalleryMode";      // mode for a newly created gallery
static NSString * const kParent = @"newGalleryParent";  // gallery a new one is created in ("" = top level)
static NSString * const kTopLevel = @"top";               // its "no parent" list value
static NSString * const kReplaced = @"createdInsteadOf"; // the selection a just-created gallery took over from
static NSString * const kDuplicates = @"duplicates";    // skip | replace | keep_both
static NSString * const kPresets = @"presets";          // [{id,name}] — each is its own publish action
static NSString * const kNewPreset = @"newPresetName";  // Plugin-Manager "add recipe" field

static const NSInteger kNoGalleries = 2;  // error code: the list loaded, but is empty
// One request carries at most this many files / bytes, so a dropped connection costs one batch and
// a big set never sits in memory (or hits a proxy's body limit) as a whole.
static const NSUInteger kBatchFiles = 10;
static const unsigned long long kBatchBytes = 64ULL * 1024 * 1024;

static NSError *CSError(NSString *msg) {
    return [NSError errorWithDomain:@"ContactSheet" code:1 userInfo:@{ NSLocalizedDescriptionKey: msg }];
}

// A settings/dict value arrives typed as id<NSSecureCoding> (no -isKindOfClass:); coerce to NSString.
static NSString *CSStr(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString *)value : nil;
}

// Content-type for a rendered file — Capture One's recipe may produce JPEG/TIFF/PNG/etc. The
// backend magic-byte-validates regardless, but a correct header is tidier.
static NSString *CSMime(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) return @"image/jpeg";
    if ([ext isEqualToString:@"png"]) return @"image/png";
    if ([ext isEqualToString:@"tif"] || [ext isEqualToString:@"tiff"]) return @"image/tiff";
    if ([ext isEqualToString:@"heic"]) return @"image/heic";
    return @"application/octet-stream";
}

// Flatten the gallery tree (children) into a list. `path` ("Client › 2026 › Shoot › Final") is what
// the dropdowns show: sub-galleries often share a name, only the path tells them apart.
static void CSFlatten(NSArray *nodes, NSString *parentPath, NSString *parentId, NSMutableArray *out) {
    for (NSDictionary *g in nodes) {
        if (![g isKindOfClass:NSDictionary.class]) continue;
        NSString *name = CSStr(g[@"name"]) ?: @"(unnamed)";
        NSString *path = parentPath.length ? [NSString stringWithFormat:@"%@ › %@", parentPath, name] : name;
        NSString *gid = CSStr(g[@"id"]);
        if (gid) {
            [out addObject:@{ @"id": gid, @"name": name, @"path": path, @"parent": parentId ?: @"",
                              @"share_token": (CSStr(g[@"share_token"]) ?: @"") }];
        }
        if ([g[@"children"] isKindOfClass:NSArray.class]) CSFlatten(g[@"children"], path, gid, out);
    }
}

// A cached gallery's label. Caches written before 0.8 have no path until galleries are reloaded.
static NSString *CSLabel(NSDictionary *g) {
    return CSStr(g[@"path"]) ?: CSStr(g[@"name"]) ?: @"(unnamed)";
}

// Whether every word of `filter` occurs somewhere in the path, ignoring case and accents.
static BOOL CSMatches(NSDictionary *g, NSString *filter) {
    NSString *label = CSLabel(g);
    for (NSString *word in [filter componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (!word.length) continue;
        if ([label rangeOfString:word options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location == NSNotFound) return NO;
    }
    return YES;
}

// The name a file is uploaded under. Precomposed, because the server compares names byte by byte
// and macOS may hand over "ü" as "u" + "¨"; quotes and backslashes would break the form header.
static NSString *CSUploadName(NSString *path) {
    NSString *n = path.lastPathComponent.precomposedStringWithCanonicalMapping;
    n = [n stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
    return [n stringByReplacingOccurrencesOfString:@"\\" withString:@"_"];
}

#pragma mark - Synchronous upload with progress

@interface CSUploader : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, weak) COPluginTask *task;
@property (nonatomic, copy) COPluginTaskProgress progress;
@property (nonatomic) unsigned long long doneBytes;   // of the batches before this one
@property (nonatomic) unsigned long long batchBytes;  // file bytes in this batch
@property (nonatomic) unsigned long long totalBytes;  // file bytes of the whole task
@end

@implementation CSUploader {
    NSInteger _status;
    NSError *_error;
    dispatch_semaphore_t _sem;
}

// Runs the upload synchronously (startPublishingTask is a synchronous, background call). Returns the
// HTTP status code, or -1 on a transport error (in *error). Reports byte progress along the way.
- (NSInteger)uploadRequest:(NSURLRequest *)req body:(NSData *)body error:(NSError **)error {
    _status = 0;
    _error = nil;
    _sem = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                                          delegate:self delegateQueue:nil];
    NSURLSessionUploadTask *t = [session uploadTaskWithRequest:req fromData:body
                                            completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        self->_status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        self->_error = e;
        dispatch_semaphore_signal(self->_sem);
    }];
    [t resume];
    dispatch_semaphore_wait(_sem, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];
    if (_error) { if (error) *error = _error; return -1; }
    return _status;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)t
   didSendBodyData:(int64_t)bytesSent totalBytesSent:(int64_t)total
totalBytesExpectedToSend:(int64_t)expected {
    if (self.task.cancelled) { [t cancel]; return; }
    if (!self.progress || expected <= 0) return;
    unsigned long long now = self.doneBytes + (unsigned long long)((double)total / expected * self.batchBytes);
    self.progress(self.task, (NSUInteger)now, (NSUInteger)MAX(self.totalBytes, 1), @"Uploading to ContactSheet…");
}
@end

#pragma mark - Plugin

@interface CSContactSheetPlugin : COPluginBase <COPublishingPlugin, COActionSettings, COSettings>
@end

@implementation CSContactSheetPlugin

- (NSUserDefaults *)defaults {
    return [[NSUserDefaults alloc] initWithSuiteName:kSuite];
}

- (NSImage *)icon {
    return [[NSBundle bundleForClass:self.class] imageForResource:@"ContactSheet"];
}

// Export recipes — each is a separate publish action (Capture One persists its render recipe per
// action; we remember its gallery per action). Stored as [{id,name}].
- (NSArray<NSDictionary *> *)presets {
    NSArray *p = [[self defaults] arrayForKey:kPresets];
    return [p isKindOfClass:NSArray.class] ? p : @[];
}

- (void)savePresets:(NSArray *)presets {
    [[self defaults] setObject:presets forKey:kPresets];
}

- (NSString *)baseURL {
    NSString *u = [[[self defaults] stringForKey:kURL] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
    return u ?: @"";
}

- (NSString *)publicURLForGallery:(NSString *)galleryId base:(NSString *)base {
    for (NSDictionary *g in [[self defaults] arrayForKey:kGalleries]) {
        if ([g[@"id"] isEqual:galleryId]) {
            NSString *share = g[@"share_token"];
            if ([share isKindOfClass:NSString.class] && share.length) return [NSString stringWithFormat:@"%@/g/%@", base, share];
        }
    }
    return base;
}

// GET /api/galleries with the token → flattened [{id,name,path,parent,share_token}], or nil + *error.
- (NSArray *)fetchGalleriesWithError:(NSError **)error {
    NSString *base = [self baseURL];
    NSString *token = [[self defaults] stringForKey:kToken];
    if (!base.length || !token.length) { if (error) *error = CSError(@"Enter the instance URL and API token first."); return nil; }
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/api/galleries"]];
    if (!url) { if (error) *error = CSError(@"The instance URL is not valid."); return nil; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    req.timeoutInterval = 20;

    __block NSData *data; __block NSURLResponse *resp; __block NSError *err;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d; resp = r; err = e; dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

    if (err) { if (error) *error = CSError([@"Network error: " stringByAppendingString:err.localizedDescription]); return nil; }
    NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
    if (code == 401) { if (error) *error = CSError(@"Unauthorized — check the API token."); return nil; }
    if (code < 200 || code >= 300) { if (error) *error = CSError([NSString stringWithFormat:@"Server returned HTTP %ld.", (long)code]); return nil; }

    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSArray.class]) { if (error) *error = CSError(@"Unexpected response from the server."); return nil; }
    NSMutableArray *flat = [NSMutableArray array];
    CSFlatten(json, nil, nil, flat);
    if (flat.count == 0) {
        if (error) *error = [NSError errorWithDomain:@"ContactSheet" code:kNoGalleries
                                            userInfo:@{ NSLocalizedDescriptionKey: @"No galleries found for this token." }];
        return nil;
    }
    return flat;
}

// POST /api/galleries → the new gallery's cache entry. `parentId` empty = top level. A gallery of
// that name already in the parent is returned instead of creating a twin. nil + *error on failure.
- (NSDictionary *)createGalleryNamed:(NSString *)name inParent:(NSString *)parentId mode:(NSString *)mode error:(NSError **)error {
    // Ask the server, not the cache: the parent may be gone, or the gallery created elsewhere.
    NSError *fetchErr = nil;
    NSArray *current = [self fetchGalleriesWithError:&fetchErr];
    if (!current && fetchErr.code != kNoGalleries) { if (error) *error = fetchErr; return nil; }
    if (current) [[self defaults] setObject:current forKey:kGalleries];
    NSDictionary *parent = nil;
    for (NSDictionary *g in current) {
        if (parentId.length && [g[@"id"] isEqual:parentId]) parent = g;
        if ([g[@"parent"] isEqual:(parentId ?: @"")] &&
            [CSStr(g[@"name"]) compare:name options:NSCaseInsensitiveSearch] == NSOrderedSame) return g;
    }
    if (parentId.length && !parent) { if (error) *error = CSError(@"The parent gallery no longer exists — pick another one."); return nil; }

    NSString *base = [self baseURL];
    NSString *token = [[self defaults] stringForKey:kToken];
    if (!base.length || !token.length) { if (error) *error = CSError(@"Enter the instance URL and API token first."); return nil; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:@"/api/galleries"]]];
    NSMutableDictionary *payload = [@{ @"name": name, @"mode": (mode.length ? mode : @"presentation") } mutableCopy];
    if (parentId.length) payload[@"parent_id"] = parentId;
    req.HTTPMethod = @"POST";
    [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    req.timeoutInterval = 20;

    __block NSData *data; __block NSURLResponse *resp; __block NSError *err;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d; resp = r; err = e; dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

    if (err) { if (error) *error = CSError([@"Network error: " stringByAppendingString:err.localizedDescription]); return nil; }
    NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
    if (code == 403) { if (error) *error = CSError(@"The token lacks the galleries:write permission."); return nil; }
    if (code < 200 || code >= 300) { if (error) *error = CSError([NSString stringWithFormat:@"Could not create gallery (HTTP %ld).", (long)code]); return nil; }

    NSDictionary *g = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![g isKindOfClass:NSDictionary.class] || ![g[@"id"] isKindOfClass:NSString.class]) {
        if (error) *error = CSError(@"Unexpected response creating the gallery."); return nil;
    }
    NSString *gname = [g[@"name"] isKindOfClass:NSString.class] ? g[@"name"] : name;
    NSDictionary *entry = @{
        @"id": g[@"id"],
        @"name": gname,
        @"share_token": [g[@"share_token"] isKindOfClass:NSString.class] ? g[@"share_token"] : @"",
        @"path": parent ? [NSString stringWithFormat:@"%@ › %@", CSLabel(parent), gname] : gname,
        @"parent": parentId ?: @"",
    };
    NSMutableArray *cache = [[[self defaults] arrayForKey:kGalleries] mutableCopy] ?: [NSMutableArray array];
    // Behind its parent and siblings, as a reload would list it.
    NSUInteger at = cache.count;
    if (parent) {
        NSString *prefix = [CSLabel(parent) stringByAppendingString:@" › "];
        at = [cache indexOfObject:parent];
        at = at == NSNotFound ? cache.count : at + 1;
        while (at < cache.count && [CSLabel(cache[at]) hasPrefix:prefix]) at++;
    }
    [cache insertObject:entry atIndex:at];
    [[self defaults] setObject:cache forKey:kGalleries];
    return entry;
}

// Per-action settings we persist ourselves (keyed by action id): the publish-dialog gallery choice
// (a fallback in case Capture One doesn't echo task.settings) plus the transient filter / new-name.
- (NSString *)actStr:(NSString *)key for:(COPluginAction *)action {
    NSString *v = [[self defaults] stringForKey:[NSString stringWithFormat:@"act.%@.%@", action.identifier, key]];
    return [v isKindOfClass:NSString.class] ? v : nil;
}

- (void)setAct:(NSString *)key for:(COPluginAction *)action to:(NSString *)value {
    NSString *k = [NSString stringWithFormat:@"act.%@.%@", action.identifier, key];
    if (value.length) [[self defaults] setObject:value forKey:k];
    else [[self defaults] removeObjectForKey:k];
}

// The destination: this publish action's choice (Capture One's settings, else our own store), else the
// default gallery. A gallery just created in the dialog wins over the selection it took over from, as
// Capture One may still pass that older one.
- (NSString *)galleryForSettings:(NSDictionary *)settings action:(COPluginAction *)action {
    NSString *picked = CSStr(settings[kGalleryId]);
    NSString *own = [self actStr:kGalleryId for:action];
    NSString *replaced = [self actStr:kReplaced for:action];
    if (own.length && (picked.length == 0 || [picked isEqualToString:replaced])) return own;
    return picked.length ? picked : ([[self defaults] stringForKey:kGalleryId] ?: @"");
}

- (NSString *)duplicatesForSettings:(NSDictionary *)settings action:(COPluginAction *)action {
    NSString *v = CSStr(settings[kDuplicates]) ?: [self actStr:kDuplicates for:action];
    return [@[ @"skip", @"replace", @"keep_both" ] containsObject:v ?: @""] ? v : @"skip";
}

#pragma mark COPublishingPlugin

- (NSArray<COPluginAction *> * _Nullable)publishingActionsFileCount:(NSUInteger)fileCount
                                                             error:(NSError * __autoreleasing *)error {
    NSImage *icon = [self icon];
    NSArray<NSDictionary *> *presets = [self presets];
    NSMutableArray<COPluginAction *> *actions = [NSMutableArray array];

    if (presets.count == 0) {
        // No recipes defined → a single default action.
        COPluginAction *a = [[COPluginAction alloc] initWithDisplayName:@"Upload to ContactSheet"];
        a.identifier = @"com.nielsfranke.contactsheet.captureone.upload";
        if (icon) a.image = icon;
        [actions addObject:a];
    } else {
        // One action per recipe; Capture One persists each action's render recipe separately.
        for (NSDictionary *p in presets) {
            NSString *pid = CSStr(p[@"id"]);
            if (!pid.length) continue;
            NSString *name = CSStr(p[@"name"]);
            NSString *display = name.length ? [@"ContactSheet: " stringByAppendingString:name] : @"Upload to ContactSheet";
            COPluginAction *a = [[COPluginAction alloc] initWithDisplayName:display];
            a.identifier = [@"com.nielsfranke.contactsheet.captureone.preset." stringByAppendingString:pid];
            if (icon) a.image = icon;
            [actions addObject:a];
        }
    }
    return actions;
}

- (NSArray<COFileHandlingPluginTask *> * _Nullable)tasksForAction:(COPluginAction *)action
                                                        forFiles:(NSArray<NSString *> *)files
                                                           error:(NSError * __autoreleasing *)error {
    return @[ [[COFileHandlingPluginTask alloc] initWithAction:action files:files] ];
}

// Tell Capture One to render full-resolution JPEGs before handing the files over.
- (NSDictionary<COProcessSettingsKey, id<NSSecureCoding>> * _Nullable)processingSettingsForAction:(COPluginAction *)action
                                                                                            error:(NSError * __autoreleasing *)error {
    return @{
        COProcessFileFormatKey: @(COProcessFileFormatJPEG),
        COProcessJpegQualityKey: @(92),
    };
}

// Show the full recipe (Format & Size, etc.) in the publish dialog so each recipe is fully editable.
- (COProcessingSettingsVisibilityOptions)processingSettingsVisibilityForAction:(COPluginAction *)action {
    return COProcessingSettingsVisibilityOptionsShowAll;
}

// Capture One calls this before rendering/starting the task. Returning NO (with an error) blocks the
// publish — so a missing implementation stalls it entirely. We use it to require configuration.
- (BOOL)validateSettings:(NSDictionary<NSString *, id<NSSecureCoding>> *)settings
               forAction:(COPluginAction *)action
                   error:(NSError * __autoreleasing *)error {
    NSUserDefaults *d = [self defaults];
    if ([self baseURL].length == 0 || [[d stringForKey:kToken] length] == 0) {
        if (error) *error = CSError(@"Configure ContactSheet first: Preferences → Plugins (instance URL + API token).");
        return NO;
    }
    if ([self galleryForSettings:settings action:action].length == 0) {
        if (error) *error = CSError(@"Choose a destination gallery in the ContactSheet tab.");
        return NO;
    }
    return YES;
}

- (COPluginActionPublishResult * _Nullable)startPublishingTask:(COFileHandlingPluginTask *)task
                                                        error:(NSError * __autoreleasing *)error
                                                     progress:(COPluginTaskProgress)progress {
    NSLog(@"[ContactSheet] startPublishingTask: %lu file(s)", (unsigned long)task.files.count);
    NSString *base = [self baseURL];
    NSString *token = [[self defaults] stringForKey:kToken];
    if (!base.length || !token.length) {
        if (error) *error = CSError(@"Configure the ContactSheet plugin first: Preferences → Plugins → ContactSheet.");
        return nil;
    }

    NSString *galleryId = [self galleryForSettings:task.settings action:task.action];
    if (galleryId.length == 0) { if (error) *error = CSError(@"No destination gallery selected."); return nil; }
    if (task.files.count == 0) { if (error) *error = CSError(@"No files to upload."); return nil; }
    NSString *api = [NSString stringWithFormat:@"%@/api/galleries/%@/images", base, galleryId];

    // Which names does the gallery hold already? Asked in both Unicode forms, as an earlier upload may
    // have stored either; a photo found is then addressed by the name it has there.
    NSString *onDuplicate = [self duplicatesForSettings:task.settings action:task.action];
    NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];  // file path → upload name
    NSMutableSet<NSString *> *ask = [NSMutableSet set];
    for (NSString *path in task.files) {
        names[path] = CSUploadName(path);
        [ask addObject:names[path]];
        [ask addObject:names[path].decomposedStringWithCanonicalMapping];
    }
    NSSet<NSString *> *existing = [self existingNames:ask.allObjects api:api token:token error:error];
    if (!existing) return nil;

    NSMutableArray<NSString *> *queue = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
    NSUInteger skipped = 0, unreadable = 0, uploaded = 0, replaced = 0;
    unsigned long long totalBytes = 0;
    for (NSString *path in task.files) {
        NSString *decomposed = names[path].decomposedStringWithCanonicalMapping;
        if (![existing containsObject:names[path]] && [existing containsObject:decomposed]) names[path] = decomposed;
        if ([onDuplicate isEqualToString:@"skip"] && [existing containsObject:names[path]]) { skipped++; continue; }
        NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileSize];
        if (!size || ![NSFileManager.defaultManager isReadableFileAtPath:path]) { unreadable++; continue; }
        sizes[path] = size;
        totalBytes += size.unsignedLongLongValue;
        [queue addObject:path];
    }

    CSUploader *up = [CSUploader new];
    up.task = task;
    up.progress = progress;
    up.totalBytes = totalBytes;
    NSUInteger next = 0;
    NSError *failure = nil;  // *error is autoreleasing: it must be set outside the pool below
    while (next < queue.count && !failure) {
        if (task.cancelled) return [[COPluginActionPublishResult alloc] initWithURL:nil message:nil];
        @autoreleasepool {
            NSString *boundary = [@"----ContactSheet" stringByAppendingString:NSUUID.UUID.UUIDString];
            NSMutableData *body = [NSMutableData data];
            NSMutableDictionary<NSString *, NSString *> *actions = [NSMutableDictionary dictionary];
            unsigned long long bytes = 0;
            NSUInteger files = 0;
            while (next < queue.count && files < kBatchFiles) {
                NSString *path = queue[next];
                unsigned long long size = sizes[path].unsignedLongLongValue;
                if (files > 0 && bytes + size > kBatchBytes) break;
                next++;
                bytes += size;
                NSData *fileData = [NSData dataWithContentsOfFile:path];
                if (!fileData) { unreadable++; continue; }
                NSString *name = names[path];
                if ([existing containsObject:name]) actions[name] = onDuplicate;
                NSString *part = [NSString stringWithFormat:
                    @"--%@\r\nContent-Disposition: form-data; name=\"files\"; filename=\"%@\"\r\nContent-Type: %@\r\n\r\n",
                    boundary, name, CSMime(path)];
                [body appendData:[part dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:fileData];
                [body appendData:[@"\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
                files++;
            }
            if (files > 0) {
                if (actions.count) {
                    [body appendData:[[NSString stringWithFormat:
                        @"--%@\r\nContent-Disposition: form-data; name=\"duplicate_actions\"\r\n\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
                    [body appendData:[NSJSONSerialization dataWithJSONObject:actions options:0 error:nil]];
                    [body appendData:[@"\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
                }
                [body appendData:[[NSString stringWithFormat:@"--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:api]];
                req.HTTPMethod = @"POST";
                req.timeoutInterval = 300;  // idle time: the server stores the batch before it answers
                [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
                [req setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary] forHTTPHeaderField:@"Content-Type"];

                up.batchBytes = bytes;
                NSError *upErr = nil;
                NSInteger code = [up uploadRequest:req body:body error:&upErr];
                // Rate limited: nothing of this batch was stored, so it can simply be sent again.
                for (int attempt = 0; code == 429 && attempt < 6; attempt++) {
                    for (int i = 0; i < 20 && !task.cancelled; i++) [NSThread sleepForTimeInterval:0.5];
                    if (task.cancelled) break;
                    code = [up uploadRequest:req body:body error:&upErr];
                }
                NSLog(@"[ContactSheet] batch of %lu file(s) → HTTP %ld", (unsigned long)files, (long)code);
                if (task.cancelled) return [[COPluginActionPublishResult alloc] initWithURL:nil message:nil];
                if (code < 200 || code >= 300) {
                    failure = [self uploadError:code transport:upErr uploaded:uploaded of:queue.count];
                } else {
                    uploaded += files;
                    if ([onDuplicate isEqualToString:@"replace"]) replaced += actions.count;
                }
            }
            up.doneBytes += bytes;
        }
    }
    if (failure) { if (error) *error = failure; return nil; }
    if (uploaded == 0 && skipped == 0) { if (error) *error = CSError(@"Could not read the rendered files."); return nil; }

    NSMutableString *msg = [NSMutableString stringWithFormat:@"Uploaded %lu photo%@ to ContactSheet",
                            (unsigned long)uploaded, uploaded == 1 ? @"" : @"s"];
    if (replaced) [msg appendFormat:@", %lu of them replaced", (unsigned long)replaced];
    if (skipped) [msg appendFormat:@" · %lu already there, skipped", (unsigned long)skipped];
    if (unreadable) [msg appendFormat:@" · %lu could not be read", (unsigned long)unreadable];
    [msg appendString:@"."];
    return [[COPluginActionPublishResult alloc] initWithURL:[self publicURLForGallery:galleryId base:base] message:msg];
}

// Which of `names` the gallery already holds (POST …/images/check-duplicates). nil + *error on failure.
- (NSSet<NSString *> *)existingNames:(NSArray<NSString *> *)names api:(NSString *)api token:(NSString *)token
                               error:(NSError **)error {
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    for (NSUInteger at = 0; at < names.count; at += 2000) {  // the server takes up to 5000 at once
        NSArray *some = [names subarrayWithRange:NSMakeRange(at, MIN((NSUInteger)2000, names.count - at))];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[api stringByAppendingString:@"/check-duplicates"]]];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 30;
        [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        NSData *body = [NSJSONSerialization dataWithJSONObject:@{ @"filenames": some } options:0 error:nil];

        __block NSData *data; __block NSInteger code = -1; __block NSError *err;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [[NSURLSession.sharedSession uploadTaskWithRequest:req fromData:body completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            data = d; err = e;
            if ([r isKindOfClass:NSHTTPURLResponse.class]) code = ((NSHTTPURLResponse *)r).statusCode;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *dups = [json isKindOfClass:NSDictionary.class] ? json[@"duplicates"] : nil;
        if (code == 404 || code == 405) {
            if (error) *error = CSError(@"The gallery no longer exists, or this ContactSheet server is too old for the plugin (it must be able to check for duplicates).");
            return nil;
        }
        if (err || code != 200 || ![dups isKindOfClass:NSDictionary.class]) {
            if (error) *error = [self uploadError:(err ? -1 : code) transport:err uploaded:0 of:0];
            return nil;
        }
        [found addObjectsFromArray:dups.allKeys];
    }
    return found;
}

// A failed upload, with what did arrive: the batches before it are in the gallery.
- (NSError *)uploadError:(NSInteger)code transport:(NSError *)transport uploaded:(NSUInteger)uploaded of:(NSUInteger)total {
    NSString *why;
    if (code < 0) why = [@"Upload failed: " stringByAppendingString:(transport.localizedDescription ?: @"network error")];
    else if (code == 401) why = @"Unauthorized — the API token may be invalid or revoked.";
    else if (code == 403) why = @"Forbidden — the token lacks the images:write permission.";
    else if (code == 404) why = @"The gallery no longer exists.";
    else if (code == 413) why = @"A photo is larger than the server accepts.";
    else if (code == 415) why = @"The server does not accept this file type.";
    else if (code == 429) why = @"Rate limited — too many uploads. Try again shortly.";
    else why = [NSString stringWithFormat:@"Server returned HTTP %ld.", (long)code];
    if (total == 0) return CSError(why);
    return CSError([NSString stringWithFormat:@"%@ At least %lu of %lu photos arrived. Publish again with \"Skip\" for existing photos to send only the rest.",
                    why, (unsigned long)uploaded, (unsigned long)total]);
}

#pragma mark COActionSettings (per-publish settings, shown in the Publish dialog)

- (NSArray<COSettingsElementsGroup *> * _Nullable)settingsForAction:(COPluginAction *)action
                                                          settings:(NSDictionary<NSString *, id<NSSecureCoding>> *)settings
                                                             error:(NSError * __autoreleasing *)error {
    NSUserDefaults *d = [self defaults];
    COSettingsElementsGroup *tab = [[COSettingsElementsGroup alloc] initWithIdentifier:@"contactsheet-dest" title:@"ContactSheet"];
    NSArray *galleries = [d arrayForKey:kGalleries];

    // Section 1 — pick an existing gallery.
    COSettingsItemsGroup *destSection = [[COSettingsItemsGroup alloc] initWithIdentifier:@"section-dest" title:@"Upload to"];
    NSMutableArray<COSettingsItem *> *destItems = [NSMutableArray array];

    NSString *filter = nil;
    if (galleries.count > 15) {  // only worth a filter box for large libraries
        filter = [self actStr:kFilter for:action];
        COSettingsTextItem *filterItem = [[COSettingsTextItem alloc] initWithIdentifier:kFilter title:@"Filter"];
        filterItem.value = filter;
        [destItems addObject:filterItem];
    }
    COSettingsListItem *galList = [[COSettingsListItem alloc] initWithIdentifier:kGalleryId title:@"Gallery"];
    NSString *cur = [self galleryForSettings:settings action:action];
    galList.options = [self optionsFrom:galleries filter:filter keeping:cur];
    galList.value = cur;
    [destItems addObject:galList];
    if (!galleries.count) {
        COSettingsLabelItem *empty = [[COSettingsLabelItem alloc] initWithIdentifier:@"emptyHint" title:nil];
        empty.value = @"No galleries yet — load them in Preferences → Plugins → ContactSheet.";
        [destItems addObject:empty];
    }
    COSettingsListItem *dupItem = [[COSettingsListItem alloc] initWithIdentifier:kDuplicates title:@"Existing photos"];
    dupItem.options = @[
        [COSettingsListOption settingsListOptionWithValue:@"skip" title:@"Skip"],
        [COSettingsListOption settingsListOptionWithValue:@"replace" title:@"Replace"],
        [COSettingsListOption settingsListOptionWithValue:@"keep_both" title:@"Keep both"],
    ];
    dupItem.value = [self duplicatesForSettings:settings action:action];
    [destItems addObject:dupItem];
    destSection.items = destItems;

    // Section 2 — or create a new gallery.
    COSettingsItemsGroup *createSection = [[COSettingsItemsGroup alloc] initWithIdentifier:@"section-create" title:@"New gallery"];
    COSettingsTextItem *newGal = [[COSettingsTextItem alloc] initWithIdentifier:kNewGallery title:@"Name"];
    newGal.value = [self actStr:kNewGallery for:action];

    // Same filter as above; "Top level" is always on offer.
    COSettingsListItem *parentItem = [[COSettingsListItem alloc] initWithIdentifier:kParent title:@"Inside"];
    NSString *parentId = [self actStr:kParent for:action] ?: @"";
    NSMutableArray *parents = [NSMutableArray arrayWithObject:[COSettingsListOption settingsListOptionWithValue:kTopLevel title:@"Top level"]];
    [parents addObjectsFromArray:[self optionsFrom:galleries filter:filter keeping:parentId]];
    parentItem.options = parents;
    parentItem.value = parentId.length ? parentId : kTopLevel;

    COSettingsListItem *modeItem = [[COSettingsListItem alloc] initWithIdentifier:kMode title:@"Mode"];
    modeItem.options = @[
        [COSettingsListOption settingsListOptionWithValue:@"presentation" title:@"Showcase"],
        [COSettingsListOption settingsListOptionWithValue:@"collaboration" title:@"Review"],
    ];
    modeItem.value = [self actStr:kMode for:action] ?: @"presentation";

    COSettingsBoolItem *createItem = [[COSettingsBoolItem alloc] initWithIdentifier:kCreate title:@"Create new gallery"];
    createItem.value = NO;  // always rendered unticked; ticking it creates the gallery above

    COSettingsLabelItem *hint = [[COSettingsLabelItem alloc] initWithIdentifier:@"createHint" title:nil];
    hint.value = @"Type a name, choose where it goes and its Mode, then tick \"Create new gallery\" to create it and upload into it. An existing gallery of that name is reused.";
    createSection.items = @[ newGal, parentItem, modeItem, createItem, hint ];

    tab.elements = @[ destSection, createSection ];
    return @[ tab ];
}

// List options for the galleries matching `filter`, plus the selected one: a list that drops its own
// value would show nothing while the upload still goes there.
- (NSArray<COSettingsListOption *> *)optionsFrom:(NSArray *)galleries filter:(NSString *)filter keeping:(NSString *)selected {
    NSMutableArray<COSettingsListOption *> *opts = [NSMutableArray array];
    for (NSDictionary *g in galleries) {
        if (!CSMatches(g, filter ?: @"") && ![g[@"id"] isEqual:selected]) continue;
        [opts addObject:[COSettingsListOption settingsListOptionWithValue:g[@"id"] title:CSLabel(g)]];
    }
    return opts;
}

- (BOOL)didUpdateValue:(id<NSSecureCoding>)value forSetting:(NSString *)identifier
               action:(COPluginAction *)action settings:(NSDictionary<NSString *, id<NSSecureCoding>> *)settings
       callbackAction:(COActionSettingsCallbackAction *)callbackAction error:(NSError * __autoreleasing *)error {
    // Mirror the per-publish gallery choice into our own store (keyed per action), so it survives
    // even if Capture One does not echo it back through task.settings.
    if ([identifier isEqualToString:kGalleryId]) {
        if (CSStr(value)) {
            [self setAct:kGalleryId for:action to:CSStr(value)];
            [self setAct:kReplaced for:action to:@""];  // an explicit choice, even back to the old one
        }
    } else if ([identifier isEqualToString:kDuplicates]) {
        [self setAct:kDuplicates for:action to:(CSStr(value) ?: @"")];
    } else if ([identifier isEqualToString:kParent]) {
        [self setAct:kParent for:action to:([CSStr(value) isEqualToString:kTopLevel] ? @"" : (CSStr(value) ?: @""))];
    } else if ([identifier isEqualToString:kNewGallery]) {
        [self setAct:kNewGallery for:action to:(CSStr(value) ?: @"")];  // remember the name; do NOT create
    } else if ([identifier isEqualToString:kMode]) {
        [self setAct:kMode for:action to:(CSStr(value) ?: @"presentation")];
    } else if ([identifier isEqualToString:kFilter]) {
        [self setAct:kFilter for:action to:(CSStr(value) ?: @"")];
        if (callbackAction) *callbackAction = COActionSettingsCallbackActionRefresh;  // re-filter the list
    } else if ([identifier isEqualToString:kCreate]) {
        BOOL on = [(id)value isKindOfClass:NSNumber.class] && [(NSNumber *)value boolValue];
        if (on) {  // explicit confirmation → create the gallery named above
            NSString *name = [[self actStr:kNewGallery for:action] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (name.length == 0) { if (error) *error = CSError(@"Type a gallery name first."); return NO; }
            NSString *mode = [self actStr:kMode for:action] ?: @"presentation";
            NSError *createErr = nil;
            NSDictionary *created = [self createGalleryNamed:name inParent:[self actStr:kParent for:action] mode:mode error:&createErr];
            if (!created) { if (error) *error = createErr; return NO; }
            [self setAct:kReplaced for:action to:(CSStr(settings[kGalleryId]) ?: @"")];
            [self setAct:kGalleryId for:action to:created[@"id"]];  // select the new gallery
            [self setAct:kNewGallery for:action to:@""];            // clear the name field
            if (callbackAction) *callbackAction = COActionSettingsCallbackActionRefresh;
        }
    }
    return YES;
}

#pragma mark COSettings (Plugin Manager UI)

- (NSArray<COSettingsElementsGroup *> * _Nullable)settingsWithError:(NSError * __autoreleasing *)error {
    NSUserDefaults *d = [self defaults];
    COSettingsElementsGroup *group = [[COSettingsElementsGroup alloc] initWithIdentifier:@"contactsheet" title:@"ContactSheet"];
    NSMutableArray<COSettingsElement *> *els = [NSMutableArray array];

    COSettingsTextItem *urlItem = [[COSettingsTextItem alloc] initWithIdentifier:kURL title:@"Instance URL"];
    urlItem.value = [d stringForKey:kURL];
    urlItem.informativeText = @"Your ContactSheet address, e.g. https://photos.example.com";
    [els addObject:urlItem];

    COSettingsTextItem *tokenItem = [[COSettingsTextItem alloc] initWithIdentifier:kToken title:@"API token"];
    tokenItem.value = [d stringForKey:kToken];
    tokenItem.secure = YES;
    tokenItem.informativeText = @"A cs_pat_… token from Settings → API tokens (needs galleries + images:write).";
    [els addObject:tokenItem];

    COSettingsButtonItem *loadBtn = [[COSettingsButtonItem alloc] initWithIdentifier:@"loadGalleries" title:@"Load galleries"];
    [els addObject:loadBtn];

    COSettingsListItem *galList = [[COSettingsListItem alloc] initWithIdentifier:kGalleryId title:@"Default gallery"];
    NSArray *galleries = [d arrayForKey:kGalleries];
    NSMutableArray<COSettingsListOption *> *opts = [NSMutableArray array];
    for (NSDictionary *g in galleries) {
        [opts addObject:[COSettingsListOption settingsListOptionWithValue:g[@"id"] title:CSLabel(g)]];
    }
    galList.options = opts;
    galList.value = [d stringForKey:kGalleryId];
    galList.informativeText = galleries.count ? @"Default destination — you can pick another (or create one) per export." : @"Enter the URL + token, then click Load galleries.";
    [els addObject:galList];

    group.elements = els;

    // Recipes tab — manage export recipes. Each recipe is a separate "Upload to ContactSheet …"
    // publish action; Capture One persists its render recipe (Format & Size) per action, and the
    // plugin remembers its gallery per action. Add / rename / remove here.
    COSettingsElementsGroup *recipes = [[COSettingsElementsGroup alloc] initWithIdentifier:@"recipes" title:@"Recipes"];
    NSMutableArray<COSettingsElement *> *rels = [NSMutableArray array];
    COSettingsLabelItem *intro = [[COSettingsLabelItem alloc] initWithIdentifier:@"recipesIntro" title:nil];
    intro.value = @"Each recipe is its own \"Upload to ContactSheet\" entry in the Publish menu, with its own export recipe (Format & Size) and gallery.";
    [rels addObject:intro];
    for (NSDictionary *p in [self presets]) {
        NSString *pid = CSStr(p[@"id"]);
        if (!pid.length) continue;
        COSettingsTextItem *nameItem = [[COSettingsTextItem alloc] initWithIdentifier:[@"presetName." stringByAppendingString:pid] title:@"Recipe"];
        nameItem.value = CSStr(p[@"name"]);
        [rels addObject:nameItem];
        COSettingsButtonItem *rm = [[COSettingsButtonItem alloc] initWithIdentifier:[@"presetRemove." stringByAppendingString:pid] title:@"Remove"];
        [rels addObject:rm];
    }
    COSettingsTextItem *newPreset = [[COSettingsTextItem alloc] initWithIdentifier:kNewPreset title:@"New recipe"];
    newPreset.value = [d stringForKey:kNewPreset];
    newPreset.informativeText = @"A recipe is a Publish action with its own export settings + gallery.";
    [rels addObject:newPreset];
    COSettingsButtonItem *addPreset = [[COSettingsButtonItem alloc] initWithIdentifier:@"presetAdd" title:@"Add recipe"];
    [rels addObject:addPreset];
    recipes.elements = rels;

    return @[ group, recipes ];
}

- (BOOL)didUpdateValue:(id<NSSecureCoding>)value forSetting:(NSString *)identifier
                 error:(NSError * __autoreleasing *)error callback:(COSettingsCallback)callback {
    if ([identifier hasPrefix:@"presetName."]) {  // rename a recipe
        NSString *pid = [identifier substringFromIndex:@"presetName.".length];
        NSString *name = CSStr(value) ?: @"";
        NSMutableArray *ps = [NSMutableArray array];
        for (NSDictionary *p in [self presets]) {
            [ps addObject:[CSStr(p[@"id"]) isEqualToString:pid] ? @{ @"id": pid, @"name": name } : p];
        }
        [self savePresets:ps];
    } else {
        [[self defaults] setObject:value forKey:identifier];
    }
    return YES;
}

- (BOOL)handleEvent:(COSettingsEvent)event forSettingsItem:(COSettingsItem *)item
              error:(NSError * __autoreleasing *)error callback:(COSettingsCallback)callback {
    if (event != COSettingsEventButtonClick) return YES;

    if ([item.identifier isEqualToString:@"loadGalleries"]) {
        NSError *fetchErr = nil;
        NSArray *galleries = [self fetchGalleriesWithError:&fetchErr];
        if (!galleries) { if (error) *error = fetchErr; return NO; }
        [[self defaults] setObject:galleries forKey:kGalleries];
        if (callback) callback(COSettingsCallbackActionRefresh, nil);
    } else if ([item.identifier isEqualToString:@"presetAdd"]) {
        NSString *name = [[[self defaults] stringForKey:kNewPreset] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length == 0) { if (error) *error = CSError(@"Type a recipe name first."); return NO; }
        NSMutableArray *ps = [[self presets] mutableCopy];
        [ps addObject:@{ @"id": NSUUID.UUID.UUIDString, @"name": name }];
        [self savePresets:ps];
        [[self defaults] removeObjectForKey:kNewPreset];
        if (callback) callback(COSettingsCallbackActionRefresh, nil);
    } else if ([item.identifier hasPrefix:@"presetRemove."]) {
        NSString *pid = [item.identifier substringFromIndex:@"presetRemove.".length];
        NSMutableArray *ps = [NSMutableArray array];
        for (NSDictionary *p in [self presets]) {
            if (![CSStr(p[@"id"]) isEqualToString:pid]) [ps addObject:p];
        }
        [self savePresets:ps];
        if (callback) callback(COSettingsCallbackActionRefresh, nil);
    }
    return YES;
}

@end
