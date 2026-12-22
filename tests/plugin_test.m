// SPDX-FileCopyrightText: 2026 Niels Franke
// SPDX-License-Identifier: MIT
//
// Drives the plugin class the way Capture One does, against a real ContactSheet server (see run.sh).
#define CS_SUITE @"com.nielsfranke.contactsheet.captureone.tests"
#import "../Sources/CSContactSheetPlugin.m"

static int failures = 0;
#define CHECK(cond, ...) do { if (cond) printf("ok   %s\n", #cond); \
    else { failures++; printf("FAIL line %d: %s  ", __LINE__, #cond); NSLog(__VA_ARGS__); } } while (0)

static id call(NSString *method, NSString *path, NSDictionary *json) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@(getenv("CS_URL")) stringByAppendingString:path]]];
    r.HTTPMethod = method;
    [r setValue:[@"Bearer " stringByAppendingString:@(getenv("CS_TOKEN"))] forHTTPHeaderField:@"Authorization"];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (json) r.HTTPBody = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    __block id out; dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *x, NSError *e) {
        out = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil; dispatch_semaphore_signal(s); }] resume];
    dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
    return out;
}

static NSArray<NSString *> *namesIn(NSString *share) {
    return [[call(@"GET", [NSString stringWithFormat:@"/api/public/g/%@/images", share], nil) valueForKey:@"original_filename"]
        sortedArrayUsingSelector:@selector(compare:)];
}

static NSString *photo(NSString *dir, NSString *name, NSUInteger side) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:side pixelsHigh:side
        bitsPerSample:8 samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    memset(rep.bitmapData, 90, rep.bytesPerRow * side);
    NSString *path = [dir stringByAppendingPathComponent:name];
    [[rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{}] writeToFile:path atomically:YES];
    return path;
}

static COSettingsListItem *item(CSContactSheetPlugin *p, COPluginAction *a, NSDictionary *settings, NSString *identifier) {
    for (COSettingsElementsGroup *tab in [p settingsForAction:a settings:settings error:nil])
        for (COSettingsItemsGroup *section in tab.elements)
            for (COSettingsItem *i in section.items) if ([i.identifier isEqualToString:identifier]) return (COSettingsListItem *)i;
    return nil;
}

int main(void) { @autoreleasepool {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:CS_SUITE];
    [d removePersistentDomainForName:CS_SUITE];
    [d setObject:@(getenv("CS_URL")) forKey:kURL];
    [d setObject:@(getenv("CS_TOKEN")) forKey:kToken];
    CSContactSheetPlugin *p = [CSContactSheetPlugin new];
    COPluginAction *a = [[COPluginAction alloc] initWithDisplayName:@"t"]; a.identifier = @"t";
    NSError *err = nil;
    BOOL (^set)(NSString *, id, NSDictionary *) = ^BOOL(NSString *k, id v, NSDictionary *s) {
        COActionSettingsCallbackAction c = 0; NSError *e = nil;
        BOOL ok = [p didUpdateValue:v forSetting:k action:a settings:s callbackAction:&c error:&e];
        if (e) printf("     (%s)\n", e.localizedDescription.UTF8String);
        return ok; };

    // The first gallery of an empty server can be created too.
    set(kNewGallery, @"client", @{});
    CHECK(set(kCreate, @YES, @{}), @"first gallery");
    NSString *client = [p actStr:kGalleryId for:a];
    NSString *year = call(@"POST", @"/api/galleries", @{ @"name": @"2026", @"parent_id": client })[@"id"];
    NSMutableDictionary *jobs = [NSMutableDictionary dictionary];
    for (NSString *n in @[ @"Hauptstrasse 4, Füllinsdorf", @"Reigoldswil, 1912" ])
        jobs[n] = call(@"POST", @"/api/galleries", @{ @"name": n, @"parent_id": year })[@"id"];
    NSString *other = call(@"POST", @"/api/galleries", @{ @"name": @"Bearbeitet", @"parent_id": jobs[@"Reigoldswil, 1912"] })[@"id"];
    for (int i = 0; i < 14; i++) call(@"POST", @"/api/galleries", @{ @"name": [NSString stringWithFormat:@"filler %d", i] });
    [d setObject:[p fetchGalleriesWithError:&err] forKey:kGalleries];

    // Filter: whole path, any word order, case and accents ignored; the selection stays listed.
    set(kFilter, @"FULLINSDORF 2026", @{});
    NSDictionary *sel = @{ kGalleryId: other };
    set(kGalleryId, other, @{});
    COSettingsListItem *list = item(p, a, sel, kGalleryId);
    NSArray *titles = [list.options valueForKey:@"title"];
    CHECK(([titles isEqual:@[ @"client › 2026 › Hauptstrasse 4, Füllinsdorf", @"client › 2026 › Reigoldswil, 1912 › Bearbeitet" ]]), @"%@", titles);
    CHECK([(NSString *)list.value isEqual:other], @"%@", list.value);

    // Sub-gallery under the job; it wins over the older selection Capture One still passes.
    set(kParent, jobs[@"Hauptstrasse 4, Füllinsdorf"], sel);
    set(kNewGallery, @"Bearbeitet", sel);
    CHECK(set(kCreate, @YES, sel), @"create");
    NSString *made = [p galleryForSettings:sel action:a];
    NSDictionary *entry = nil;
    for (NSDictionary *g in [d arrayForKey:kGalleries]) if ([g[@"id"] isEqual:made]) entry = g;
    CHECK([entry[@"path"] isEqual:@"client › 2026 › Hauptstrasse 4, Füllinsdorf › Bearbeitet"], @"%@", entry);
    CHECK([(NSString *)item(p, a, sel, kGalleryId).value isEqual:made], @"dialog shows the new gallery");
    NSArray *fresh = [p fetchGalleriesWithError:nil];
    CHECK([fresh isEqual:[d arrayForKey:kGalleries]], @"cache equals a reload\n%@\n%@", fresh, [d arrayForKey:kGalleries]);
    set(kNewGallery, @"bearbeitet", sel);
    CHECK(set(kCreate, @YES, sel), @"again");
    CHECK([[p galleryForSettings:sel action:a] isEqual:made], @"reused, no twin");
    CHECK([[p fetchGalleriesWithError:nil] count] == fresh.count, @"no twin on the server");
    set(kGalleryId, other, @{ kGalleryId: made });
    CHECK([[p galleryForSettings:sel action:a] isEqual:other], @"choosing the old one again works");

    // Upload in batches with progress over the whole set; decomposed names arrive precomposed.
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *files = [NSMutableArray array];
    for (int i = 1; i <= 23; i++)
        [files addObject:photo(dir, [[NSString stringWithFormat:@"Füllinsdorf_%03d.jpg", i] decomposedStringWithCanonicalMapping], 64)];
    __block NSUInteger last = 0, top = 0; __block BOOL monotone = YES;
    COPluginActionPublishResult *(^publish)(NSArray *, NSString *, NSString *) = ^(NSArray *f, NSString *gid, NSString *dup) {
        COFileHandlingPluginTask *t = [[COFileHandlingPluginTask alloc] initWithAction:a files:f];
        t.settings = @{ kGalleryId: gid, kDuplicates: dup };
        NSError *e = nil; last = 0;
        id res = [p startPublishingTask:t error:&e progress:^(COPluginTask *x, NSUInteger done, NSUInteger total, NSString *m) {
            if (done < last) monotone = NO; last = done; top = total; }];
        printf("     → %s\n", [(res ? [res valueForKey:@"message"] : e.localizedDescription) UTF8String]);
        return (COPluginActionPublishResult *)res; };
    NSString *share = entry[@"share_token"];
    CHECK(publish(files, made, @"skip"), @"upload");
    CHECK(namesIn(share).count == 23, @"%@", namesIn(share));
    CHECK([namesIn(share).firstObject isEqualToString:@"Füllinsdorf_001.jpg".precomposedStringWithCanonicalMapping] , @"NFC");
    CHECK(monotone && last == top && top > 0, @"progress %lu/%lu", last, top);

    // Skip sends only what is missing.
    [files addObject:photo(dir, @"new \"24\".jpg", 64)];
    CHECK(publish(files, made, @"skip"), @"skip");
    CHECK(namesIn(share).count == 24, @"%@", namesIn(share));
    // Replace keeps the ids.
    NSString *imgs = [NSString stringWithFormat:@"/api/public/g/%@/images", share];
    NSSet *before = [NSSet setWithArray:[call(@"GET", imgs, nil) valueForKey:@"id"]];
    CHECK(publish(files, made, @"replace"), @"replace");
    CHECK([before isEqual:[NSSet setWithArray:[call(@"GET", imgs, nil) valueForKey:@"id"]]], @"same photos");
    // Keep both renames.
    CHECK(publish(@[ files[0] ], made, @"keep_both"), @"keep both");
    CHECK([namesIn(share) containsObject:@"Füllinsdorf_001_v2.jpg"], @"%@", namesIn(share));
    // A name stored decomposed by an older upload is recognised: no second copy.
    NSString *old = @"Süd.jpg".decomposedStringWithCanonicalMapping;
    NSString *oldPath = photo(dir, old, 64);
    NSMutableData *raw = [[[NSString stringWithFormat:@"--b\r\nContent-Disposition: form-data; name=\"files\"; filename=\"%@\"\r\n\r\n", old]
        dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [raw appendData:[NSData dataWithContentsOfFile:oldPath]];
    [raw appendData:[@"\r\n--b--\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:
        [NSString stringWithFormat:@"%s/api/galleries/%@/images", getenv("CS_URL"), made]]];
    q.HTTPMethod = @"POST";
    [q setValue:[@"Bearer " stringByAppendingString:@(getenv("CS_TOKEN"))] forHTTPHeaderField:@"Authorization"];
    [q setValue:@"multipart/form-data; boundary=b" forHTTPHeaderField:@"Content-Type"];
    CHECK([[CSUploader new] uploadRequest:q body:raw error:nil] == 201, @"raw upload");
    NSUInteger count = namesIn(share).count;
    CHECK(publish(@[ oldPath ], made, @"skip") && namesIn(share).count == count, @"skip finds it");
    CHECK(publish(@[ oldPath ], made, @"replace") && namesIn(share).count == count, @"replace finds it");
    CHECK(publish(@[ files[0], [dir stringByAppendingPathComponent:@"gone.jpg"] ], made, @"skip"), @"unreadable is reported");
    // Errors.
    CHECK(!publish(@[ [dir stringByAppendingPathComponent:@"gone.jpg"] ], other, @"skip"), @"nothing readable is an error");
    [@"no photo" writeToFile:[dir stringByAppendingPathComponent:@"z.jpg"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *bad = [[files subarrayWithRange:NSMakeRange(0, 10)] mutableCopy];
    [bad addObject:[dir stringByAppendingPathComponent:@"z.jpg"]];
    CHECK(!publish(bad, other, @"skip"), @"second batch fails");
    [d setObject:@"cs_pat_wrong" forKey:kToken];
    CHECK(!publish(files, made, @"skip"), @"bad token");

    [d removePersistentDomainForName:CS_SUITE];
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    printf(failures ? "%d FAILED\n" : "all passed\n", failures);
    return failures ? 1 : 0;
} }
