// Multi-source lossless chain. See SLMultiSources.h. All network work is blocking and runs
// on the operation's own queue; progress and completion go to the main thread.
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/LyricsSources/SGLyricsSimplify.h"
#import "SGLosslessStore.h"
#import "SLMultiSources.h"

static NSString *const kAgent = @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

#pragma mark - small helpers

static NSString *str(id v) {
    return [v isKindOfClass:NSString.class] ? v : [v isKindOfClass:NSNumber.class] ? [v stringValue] : nil;
}
static long long num(id v) { return [v respondsToSelector:@selector(longLongValue)] ? [v longLongValue] : 0; }
// Catalog answers are not trusted to keep their shape: a field that arrives as a string,
// array or NSNull where a dictionary was expected must read as absent, not crash the app
// with an unrecognized-selector exception on a background queue (Astronomia, 2026-12-20).
static NSDictionary *dict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSArray *array(id v) { return [v isKindOfClass:NSArray.class] ? v : nil; }
static id field(id v, NSString *key) { return dict(v)[key]; }

static NSString *md5hex(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char out[CC_MD5_DIGEST_LENGTH];
    // KuGou/Qobuz signing is MD5 by protocol, not a security choice here.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(d.bytes, (CC_LONG)d.length, out);
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", out[i]];
    return hex;
}

static NSString *queryEscape(NSString *s) {
    return [s stringByAddingPercentEncodingWithAllowedCharacters:
            [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
}

static NSString *urlWithParams(NSString *base, NSDictionary<NSString *, NSString *> *params) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *key in [params.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [parts addObject:[NSString stringWithFormat:@"%@=%@", queryEscape(key), queryEscape(params[key] ?: @"")]];
    return [NSString stringWithFormat:@"%@?%@", base, [parts componentsJoinedByString:@"&"]];
}

// Blocking request. Returns body or nil; status/headers out when asked.
static NSData *http(NSString *method, NSString *url, NSDictionary<NSString *, NSString *> *headers,
                    NSData *body, NSInteger *statusOut, NSDictionary **headersOut) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    if (!req.URL) return nil;
    req.HTTPMethod = method;
    req.timeoutInterval = 25;
    [req setValue:kAgent forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];
    req.HTTPBody = body;
    __block NSData *result = nil;
    __block NSInteger status = 0;
    __block NSDictionary *respHeaders = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 25;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!err) {
            result = data;
            if ([resp isKindOfClass:NSHTTPURLResponse.class]) {
                status = ((NSHTTPURLResponse *)resp).statusCode;
                respHeaders = ((NSHTTPURLResponse *)resp).allHeaderFields;
            }
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_SEC)) != 0) {
        // Do not return while the completion can still write result/status: cancel and
        // wait for it, so a late answer never lands in the next source's turn.
        [task cancel];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    }
    [session invalidateAndCancel];
    if (statusOut) *statusOut = status;
    if (headersOut) *headersOut = respHeaders;
    return result;
}

static id httpJSON(NSString *method, NSString *url, NSDictionary<NSString *, NSString *> *headers, NSData *body) {
    NSData *data = http(method, url, headers, body, NULL, NULL);
    if (!data.length) return nil;
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

// Title/artist/length agreement, variants (live, remix, DJ, cover, accompaniment) rejected
// unless the Spotify title itself carries them.
static BOOL variantBad(NSString *candidate, NSString *title) {
    static NSArray<NSString *> *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ words = @[@"live", @"remix", @"dj", @"cover", @"伴奏", @"现场", @"翻唱", @"纯音乐", @"karaoke"]; });
    NSString *c = candidate.lowercaseString, *t = title.lowercaseString;
    for (NSString *w in words)
        if ([c containsString:w] && ![t containsString:w]) return YES;
    return NO;
}

static BOOL fits(NSString *candTitle, NSString *candArtist, double candDuration,
                 NSString *title, NSString *artist, double duration) {
    if (!candTitle.length || variantBad(candTitle, title)) return NO;
    NSString *want = SGLyricsMatchKey(SGLyricsSimplified(title));
    NSString *got = SGLyricsMatchKey(SGLyricsSimplified(candTitle));
    // Some catalogs name a song "Artist - Title"; the title key inside is enough there,
    // with the artist and length still checked below.
    if (![got isEqualToString:want] && ![got containsString:want]) return NO;
    if (artist.length && candArtist.length && !SGLyricsSameArtist(candArtist, artist) &&
        ![SGLyricsMatchKey(candArtist) containsString:SGLyricsMatchKey(SGLyricsLeadArtist(artist))])
        return NO;
    if (duration > 0 && candDuration > 0 && fabs(candDuration - duration) > 8) return NO;
    return YES;
}

static NSString *safeName(NSString *title) {
    NSMutableCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"] mutableCopy];
    [bad formUnionWithCharacterSet:NSCharacterSet.controlCharacterSet];
    NSString *name = [[title componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
    name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return name.length ? name : @"song";
}

static NSString *destinationFor(NSString *title) {
    NSString *dir = SGLosslessStoreDirectory();
    NSString *dest = [dir stringByAppendingPathComponent:[safeName(title) stringByAppendingPathExtension:@"flac"]];
    for (int n = 2; [NSFileManager.defaultManager fileExistsAtPath:dest]; n++)
        dest = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@ %d.flac", safeName(title), n]];
    return dest;
}

// Real FLAC only: fLaC magic, plausible size, header length agreeing with the song.
static BOOL verifyFLAC(NSString *path, double duration, NSString **infoOut) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    NSData *head = [fh readDataOfLength:64];
    [fh closeFile];
    unsigned long long size = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileSize;
    if (head.length < 42 || memcmp(head.bytes, "fLaC", 4) != 0 || size < 1000000) return NO;
    const uint8_t *b = head.bytes;
    long sampleRate = ((long)b[18] << 12) | ((long)b[19] << 4) | (b[20] >> 4);
    long bits = ((((long)b[20] & 1) << 4) | (b[21] >> 4)) + 1;
    unsigned long long samples = ((unsigned long long)(b[21] & 0x0F) << 32) |
        ((unsigned long long)b[22] << 24) | ((unsigned long long)b[23] << 16) |
        ((unsigned long long)b[24] << 8) | b[25];
    if (sampleRate < 8000 || sampleRate > 384000 || bits < 16) return NO;
    if (duration > 0 && samples > 0) {
        double fileDuration = (double)samples / sampleRate;
        if (fabs(fileDuration - duration) > 4) return NO;
    }
    if (infoOut) *infoOut = [NSString stringWithFormat:@"FLAC %ld/%.1f", bits, sampleRate / 1000.0];
    return YES;
}

@interface SLChainOperation : NSOperation <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) NSString *title, *artist;
@property (nonatomic) double duration;
@property (nonatomic, copy) SLDownloadProgress progress;
@property (nonatomic, strong) NSMutableArray *progressBlocks, *completions;
@property (nonatomic, strong) NSURL *result;
@property (nonatomic, copy) NSString *failure;
@end

@implementation SLChainOperation {
    NSTimeInterval _lastProgressReport;
}

- (void)report:(SLDownloadPhase)phase fraction:(double)fraction source:(NSString *)source {
    // Transfer progress can fire per chunk; unthrottled it floods the main queue with
    // toast layout work and the next song stutters or watchdog-kills the app.
    if (phase == SLProgressTransferring && fraction > 0 && fraction < 1) {
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        if (now - _lastProgressReport < 0.25) return;
        _lastProgressReport = now;
    }
    NSArray *blocks;
    @synchronized (self) { blocks = [self.progressBlocks copy]; }
    if (!blocks.count && self.progress) blocks = @[self.progress];
    for (SLDownloadProgress block in blocks)
        dispatch_async(dispatch_get_main_queue(), ^{ block(phase, fraction, source); });
}

// Download url to a .part file, verify it is real FLAC, move it into the store.
- (NSURL *)fetchFLAC:(NSString *)url source:(NSString *)source headers:(NSDictionary *)headers {
    if (self.isCancelled || ![url isKindOfClass:NSString.class] || !url.length) return nil;
    NSString *dest = destinationFor(self.title);
    NSString *part = [dest stringByAppendingPathExtension:@"part"];
    [NSFileManager.defaultManager removeItemAtPath:part error:nil];
    SGLog(@"lossless chain: %@ downloading %@ ", source, self.title);
    [self report:SLProgressTransferring fraction:0 source:source];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    if (!req.URL) return nil;
    req.timeoutInterval = 60;
    [req setValue:kAgent forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];
    // State rides on the task, not the operation: a late delegate callback from a
    // failed source must not signal or mark the next source's download.
    NSMutableDictionary *state = [@{@"part": part, @"source": source ?: @"",
                                    @"sem": dispatch_semaphore_create(0), @"ok": @NO} mutableCopy];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForResource = 600;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    NSURLSessionDownloadTask *task = [session downloadTaskWithRequest:req];
    objc_setAssociatedObject(task, "slState", state, OBJC_ASSOCIATION_RETAIN);
    [task resume];
    dispatch_semaphore_t sem = state[@"sem"];
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0) {
        if (self.isCancelled) {
            [task cancel];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            break;
        }
    }
    [session invalidateAndCancel];
    if (![state[@"ok"] boolValue] || self.isCancelled) {
        [NSFileManager.defaultManager removeItemAtPath:part error:nil];
        return nil;
    }
    NSString *info = nil;
    if (!verifyFLAC(part, self.duration, &info)) {
        SGLog(@"lossless chain: %@ gave a file that is not matching FLAC, discarding", source);
        [NSFileManager.defaultManager removeItemAtPath:part error:nil];
        return nil;
    }
    NSError *err = nil;
    if (![NSFileManager.defaultManager moveItemAtPath:part toPath:dest error:&err]) return nil;
    // logged: downloaded file name only
    SGLog(@"lossless chain: %@ delivered %@ (%@)", source, dest.lastPathComponent, info ?: @"");
    return [NSURL fileURLWithPath:dest];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
    didWriteData:(int64_t)written totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected {
    @try {
        NSDictionary *state = objc_getAssociatedObject(task, "slState");
        if (expected > 0) [self report:SLProgressTransferring fraction:(double)total / expected source:state[@"source"]];
    } @catch (NSException *e) { SGLog(@"lossless chain: progress threw %@", e.name); }
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
    didFinishDownloadingToURL:(NSURL *)location {
    NSMutableDictionary *state = nil;
    @try { state = objc_getAssociatedObject(task, "slState"); } @catch (NSException *e) { state = nil; }
    NSString *part = state[@"part"];
    NSInteger status = [task.response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
    if (status >= 200 && status < 300 && part)
        state[@"ok"] = @([NSFileManager.defaultManager moveItemAtURL:location
            toURL:[NSURL fileURLWithPath:part] error:nil]);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSMutableDictionary *state = objc_getAssociatedObject(task, "slState");
    if (error) state[@"ok"] = @NO;
    dispatch_semaphore_t sem = state[@"sem"];
    if (sem) dispatch_semaphore_signal(sem);
}

#pragma mark KuGou

// Anonymous device registration (dfid), cached in defaults. Lite-client constants are the
// public ones every KuGou lite client carries.
- (NSDictionary *)kugouDevice {
    NSUserDefaults *defs = NSUserDefaults.standardUserDefaults;
    NSString *guid = [defs stringForKey:@"spotifyglass.kugou.guid"];
    if (!guid.length) {
        guid = NSUUID.UUID.UUIDString.lowercaseString;
        [defs setObject:guid forKey:@"spotifyglass.kugou.guid"];
    }
    // mid = decimal of md5(guid) as a big integer; computed in chunks to keep precision.
    NSString *digest = md5hex(guid);
    NSMutableString *mid = [NSMutableString stringWithString:@"0"];
    for (NSUInteger i = 0; i < digest.length; i++) {
        int carry = (int)strtol([[digest substringWithRange:NSMakeRange(i, 1)] UTF8String], NULL, 16);
        for (NSInteger j = (NSInteger)mid.length - 1; j >= 0; j--) {
            int v = ([mid characterAtIndex:(NSUInteger)j] - '0') * 16 + carry;
            [mid replaceCharactersInRange:NSMakeRange((NSUInteger)j, 1)
                               withString:[NSString stringWithFormat:@"%d", v % 10]];
            carry = v / 10;
        }
        while (carry) { [mid insertString:[NSString stringWithFormat:@"%d", carry % 10] atIndex:0]; carry /= 10; }
    }
    return @{@"guid": guid, @"mid": mid, @"dfid": [defs stringForKey:@"spotifyglass.kugou.dfid"] ?: @"-"};
}

- (NSString *)kugouSignature:(NSDictionary<NSString *, NSString *> *)params data:(NSString *)data {
    NSMutableString *joined = [NSMutableString string];
    for (NSString *key in [params.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [joined appendFormat:@"%@=%@", key, params[key]];
    NSString *secret = @"LnT6xpN3khm36zse0QzvmgTZ3waWdRSA";
    return md5hex([NSString stringWithFormat:@"%@%@%@%@", secret, joined, data ?: @"", secret]);
}

- (NSData *)kugouAES:(NSData *)data key:(NSString *)key iv:(NSString *)iv encrypt:(BOOL)encrypt {
    NSMutableData *out = [NSMutableData dataWithLength:data.length + kCCBlockSizeAES128];
    size_t moved = 0;
    CCCryptorStatus st = CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES,
        encrypt ? kCCOptionPKCS7Padding : 0,
        key.UTF8String, kCCKeySizeAES128, iv.UTF8String,
        data.bytes, data.length, out.mutableBytes, out.length, &moved);
    if (st != kCCSuccess) return nil;
    out.length = moved;
    if (!encrypt && out.length) {  // strip PKCS7 by hand (decrypt ran without the option)
        uint8_t pad = ((const uint8_t *)out.bytes)[out.length - 1];
        if (pad > 0 && pad <= 16 && pad <= out.length) out.length -= pad;
    }
    return out;
}

- (NSString *)kugouRegister:(NSDictionary *)device {
    NSString *cached = device[@"dfid"];
    if (cached.length > 1) return cached;
    static NSString *const pubB64 =
        @"MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDECi0Np2UR87scwrvTr72L6oO01rBbbBPriSDFPxr3Z5syug0O24QyQO8bg27+0+4kBzTBTBOZ/WWU0WryL1JSXRTXLgFVxtzIY41Pe7lPOgsfTCn5kZcvKhYKJesKnnJDNr5/abvTGf+rHG3YRwsCHcQ08/q6ifSioBszvb3QiwIDAQAB";
    NSData *pubData = [[NSData alloc] initWithBase64EncodedString:pubB64 options:0];
    NSDictionary *attrs = @{(id)kSecAttrKeyType: (id)kSecAttrKeyTypeRSA,
                            (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
                            (id)kSecAttrKeySizeInBits: @1024};
    SecKeyRef pub = SecKeyCreateWithData((__bridge CFDataRef)pubData, (__bridge CFDictionaryRef)attrs, NULL);
    if (!pub) return nil;
    NSString *aesKey = [[NSUUID.UUID.UUIDString substringToIndex:6] lowercaseString];
    NSString *keyHash = md5hex(aesKey);
    NSString *encKey = [keyHash substringToIndex:16], *encIV = [keyHash substringFromIndex:16];
    NSDictionary *info = @{@"availableRamSize": @4983533568LL, @"availableRomSize": @48114719,
        @"availableSDSize": @48114717, @"basebandVer": @"", @"batteryLevel": @100, @"batteryStatus": @3,
        @"brand": @"Redmi", @"buildSerial": @"unknown", @"device": @"marble",
        @"imei": device[@"guid"], @"imsi": @"", @"manufacturer": @"Xiaomi", @"uuid": device[@"guid"]};
    NSData *raw = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
    NSData *enc = [self kugouAES:raw key:encKey iv:encIV encrypt:YES];
    NSString *pJSON = [NSString stringWithFormat:@"{\"aes\":\"%@\",\"uid\":0,\"token\":\"\"}", aesKey];
    CFErrorRef cfErr = NULL;
    NSData *pEnc = CFBridgingRelease(SecKeyCreateEncryptedData(pub, kSecKeyAlgorithmRSAEncryptionPKCS1,
        (__bridge CFDataRef)[pJSON dataUsingEncoding:NSUTF8StringEncoding], &cfErr));
    CFRelease(pub);
    if (!enc || !pEnc) return nil;
    NSMutableString *pHex = [NSMutableString string];
    const uint8_t *pb = pEnc.bytes;
    for (NSUInteger i = 0; i < pEnc.length; i++) [pHex appendFormat:@"%02x", pb[i]];
    NSString *clienttime = [NSString stringWithFormat:@"%lld", (long long)NSDate.date.timeIntervalSince1970];
    NSMutableDictionary *params = [@{@"dfid": @"-", @"mid": device[@"mid"], @"uuid": @"-",
        @"appid": @"3116", @"clientver": @"11440", @"clienttime": clienttime,
        @"part": @"1", @"platid": @"1", @"p": pHex} mutableCopy];
    NSString *body = [enc base64EncodedStringWithOptions:0];
    params[@"signature"] = [self kugouSignature:params data:body];
    NSDictionary *headers = @{@"User-Agent": @"Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi",
        @"dfid": @"-", @"mid": device[@"mid"], @"clienttime": clienttime,
        @"kg-rc": @"1", @"kg-thash": @"5d816a0", @"kg-rec": @"1",
        @"kg-rf": @"B9EDA08A64250DEFFBCADDEE00F8F25F"};
    NSData *resp = http(@"POST", urlWithParams(@"https://userservice.kugou.com/risk/v2/r_register_dev", params),
                        headers, [body dataUsingEncoding:NSUTF8StringEncoding], NULL, NULL);
    if (!resp.length) return nil;
    NSData *plain = resp;
    if (((const uint8_t *)resp.bytes)[0] != '{')
        plain = [self kugouAES:resp key:encKey iv:encIV encrypt:NO];
    id root = plain ? [NSJSONSerialization JSONObjectWithData:plain options:0 error:nil] : nil;
    NSString *dfid = str(field(field(root, @"data"), @"dfid"));
    if (dfid.length)
        [NSUserDefaults.standardUserDefaults setObject:dfid forKey:@"spotifyglass.kugou.dfid"];
    return dfid;
}

- (NSURL *)tryKuGou {
    NSString *keyword = [NSString stringWithFormat:@"%@ %@", SGLyricsLeadArtist(self.artist ?: @""), self.title];
    NSString *search = urlWithParams(@"http://mobilecdn.kugou.com/api/v3/search/song",
        @{@"format": @"json", @"keyword": keyword, @"page": @"1", @"pagesize": @"30", @"showtype": @"1"});
    id root = httpJSON(@"GET", search, nil, nil);
    NSArray *info = array(field(field(root, @"data"), @"info"));
    if (!info) return nil;
    // Flatten each hit and its other-album versions; free SQ first.
    NSMutableArray<NSDictionary *> *cands = [NSMutableArray array];
    for (NSDictionary *hit in info) {
        if (![hit isKindOfClass:NSDictionary.class]) continue;
        [cands addObject:hit];
        for (NSDictionary *g in ([hit[@"group"] isKindOfClass:NSArray.class] ? hit[@"group"] : @[]))
            if ([g isKindOfClass:NSDictionary.class]) [cands addObject:g];
    }
    [cands sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long pa = num(a[@"pay_type_sq"]), pb = num(b[@"pay_type_sq"]);
        return pa < pb ? NSOrderedAscending : pa > pb ? NSOrderedDescending : NSOrderedSame;
    }];
    NSDictionary *device = nil;
    NSString *dfid = nil;
    int tried = 0;
    for (NSDictionary *cand in cands) {
        if (self.isCancelled || tried >= 4) break;
        if (!str(cand[@"sqhash"]).length || num(cand[@"sqfilesize"]) < 1000000) continue;
        if (!fits(str(cand[@"songname"]), str(cand[@"singername"]), num(cand[@"duration"]),
                  self.title, self.artist, self.duration)) continue;
        if (!device) { device = [self kugouDevice]; dfid = [self kugouRegister:device]; }
        if (!dfid.length) return nil;
        tried++;
        NSString *hash = [str(cand[@"hash"]) lowercaseString];
        NSString *clienttime = [NSString stringWithFormat:@"%lld", (long long)NSDate.date.timeIntervalSince1970];
        NSMutableDictionary *params = [@{@"dfid": dfid, @"mid": device[@"mid"], @"uuid": @"-",
            @"appid": @"3116", @"clientver": @"11440", @"clienttime": clienttime,
            @"album_id": str(cand[@"album_id"]) ?: @"0", @"area_code": @"1", @"hash": hash,
            @"ssa_flag": @"is_fromtrack", @"version": @"11436", @"page_id": @"967177915",
            @"quality": @"flac", @"album_audio_id": str(cand[@"album_audio_id"]) ?: @"0",
            @"behavior": @"play", @"pid": @"411", @"cmd": @"26", @"pidversion": @"3001",
            @"IsFreePart": @"0", @"ppage_id": @"356753938,823673182,967485191",
            @"cdnBackup": @"1", @"kcard": @"0", @"module": @""} mutableCopy];
        params[@"key"] = md5hex([NSString stringWithFormat:@"%@185672dd44712f60bb1736df5a377e82" @"3116%@0",
                                 hash, device[@"mid"]]);
        params[@"signature"] = [self kugouSignature:params data:@""];
        NSDictionary *headers = @{@"User-Agent": @"Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi",
            @"x-router": @"trackercdn.kugou.com", @"dfid": dfid, @"mid": device[@"mid"],
            @"clienttime": clienttime, @"kg-rc": @"1", @"kg-thash": @"5d816a0", @"kg-rec": @"1",
            @"kg-rf": @"B9EDA08A64250DEFFBCADDEE00F8F25F"};
        id got = httpJSON(@"GET", urlWithParams(@"https://gateway.kugou.com/v5/url", params), headers, nil);
        if (![got isKindOfClass:NSDictionary.class] || num(got[@"status"]) != 1) continue;
        if (![str(got[@"extName"]).lowercaseString isEqualToString:@"flac"]) continue;
        NSArray *urls = array(got[@"url"]) ?: @[];
        for (id u in urls) {
            NSURL *file = [self fetchFLAC:str(u) source:@"酷狗 FLAC" headers:nil];
            if (file) return file;
        }
    }
    return nil;
}

#pragma mark Kuwo

- (NSURL *)tryKuwo {
    NSString *keyword = [NSString stringWithFormat:@"%@ %@", SGLyricsLeadArtist(self.artist ?: @""), self.title];
    NSString *search = urlWithParams(@"http://search.kuwo.cn/r.s",
        @{@"client": @"kt", @"all": keyword, @"pn": @"0", @"rn": @"30", @"uid": @"221260053",
          @"ver": @"kwplayer_ar_99.99.99.99", @"vipver": @"1", @"ft": @"music", @"cluster": @"0",
          @"strategy": @"2012", @"encoding": @"utf8", @"rformat": @"json", @"vermerge": @"1",
          @"mobi": @"1", @"issubtitle": @"1", @"show_copyright_off": @"1", @"newver": @"1"});
    NSData *data = http(@"GET", search, nil, nil, NULL, NULL);
    if (!data.length) return nil;
    // The answer used to be single-quoted pseudo-JSON; it is plain JSON now
    // ({"abslist":[{...}]}), verified live 2026-12-20: the old
    // single-quote field regex matched nothing, so Kuwo never offered a candidate and
    // every such song fell through to Soulseek. Read both shapes.
    NSMutableArray<NSDictionary *> *songs = [NSMutableArray array];
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    for (id entry in (array(field(root, @"abslist")) ?: @[])) {
        NSDictionary *song = dict(entry);
        if (!song) continue;
        [songs addObject:@{@"rid": str(song[@"DC_TARGETID"]) ?:
                               [str(song[@"MUSICRID"]) stringByReplacingOccurrencesOfString:@"MUSIC_" withString:@""] ?: @"",
                           @"name": str(song[@"NAME"]) ?: str(song[@"SONGNAME"]) ?: @"",
                           @"artist": [str(song[@"ARTIST"]) stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"] ?: @"",
                           @"duration": @(num(song[@"DURATION"])),
                           @"minfo": str(song[@"MINFO"]) ?: str(song[@"N_MINFO"]) ?: @""}];
    }
    if (!songs.count) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        for (NSString *block in [text componentsSeparatedByString:@"'MUSICRID'"]) {
            NSString *(^fieldOf)(NSString *) = ^NSString *(NSString *name) {
                NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
                    [NSString stringWithFormat:@"'%@':'([^']*)'", name] options:0 error:nil];
                NSTextCheckingResult *m = [re firstMatchInString:block options:0 range:NSMakeRange(0, block.length)];
                return m ? [block substringWithRange:[m rangeAtIndex:1]] : nil;
            };
            NSString *rid = fieldOf(@"DC_TARGETID") ?:
                [fieldOf(@"MUSICRID") stringByReplacingOccurrencesOfString:@"MUSIC_" withString:@""];
            if (!rid.length) continue;
            [songs addObject:@{@"rid": rid,
                               @"name": fieldOf(@"NAME") ?: fieldOf(@"SONGNAME") ?: @"",
                               @"artist": [fieldOf(@"ARTIST") stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"] ?: @"",
                               @"duration": @(fieldOf(@"DURATION").doubleValue),
                               @"minfo": fieldOf(@"MINFO") ?: fieldOf(@"N_MINFO") ?: @""}];
        }
    }
    NSString *user = [NSString stringWithFormat:@"C_APK_guanwang_%lld%u",
                      (long long)(NSDate.date.timeIntervalSince1970 * 1e9), arc4random_uniform(1000000)];
    int tried = 0;
    for (NSDictionary *song in songs) {
        if (self.isCancelled || tried >= 4) break;
        NSString *rid = song[@"rid"], *name = song[@"name"], *artist = song[@"artist"];
        double dur = [song[@"duration"] doubleValue];
        if (!rid.length || ![song[@"minfo"] containsString:@"format:flac"]) continue;
        if (!fits(name, artist, dur, self.title, self.artist, self.duration)) continue;
        tried++;
        for (NSString *br in @[@"2000kflac", @"4000kflac"]) {
            // changenotice is the verified host; mobi.kuwo.cn region-blocks some exits.
            NSString *url = urlWithParams(@"https://changenotice.kuwo.cn/mobi.s",
                @{@"f": @"web", @"source": @"kwplayer_ar_9.2.2.1", @"from": @"PC",
                  @"type": @"convert_url_with_sign", @"surl": @"1", @"br": br, @"rid": rid, @"user": user});
            id got = httpJSON(@"GET", url, nil, nil);
            NSDictionary *d = dict(field(got, @"data"));
            // VIP songs are silently downgraded to one placeholder MP3 (bitrate 1, 11s,
            // another rid): every field must agree before trusting the link.
            if (!d) continue;
            if (![str(d[@"format"]).lowercaseString isEqualToString:@"flac"]) continue;
            if (num(d[@"bitrate"]) < 1000) continue;
            if (str(d[@"rid"]).length && ![str(d[@"rid"]) isEqualToString:rid]) continue;
            if (dur > 0 && num(d[@"duration"]) > 0 && llabs(num(d[@"duration"]) - (long long)dur) > 2) continue;
            NSString *u = str(d[@"surl"]) ?: str(d[@"url"]);
            if (!u.length || [u isEqualToString:@"None"]) continue;
            NSURL *file = [self fetchFLAC:u source:@"酷我 FLAC" headers:nil];
            if (file) return file;
        }
    }
    return nil;
}

#pragma mark Migu

- (NSURL *)tryMigu {
    NSDictionary *headers = @{@"appid": @"h5", @"channel": @"014X031", @"subchannel": @"014X031",
        @"platform": @"H5", @"ua": @"Android_migu", @"version": @"6.8.8",
        @"referer": @"https://music.migu.cn/"};
    NSString *keyword = [NSString stringWithFormat:@"%@ %@", SGLyricsLeadArtist(self.artist ?: @""), self.title];
    NSString *search = urlWithParams(@"https://app.u.nf.migu.cn/pc/resource/song/item/search/v1.0",
        @{@"text": keyword, @"pageNo": @"1", @"pageSize": @"20"});
    id root = httpJSON(@"GET", search, headers, nil);
    NSArray *songs = [root isKindOfClass:NSArray.class] ? root : nil;
    if (!songs) return nil;
    int tried = 0;
    for (NSDictionary *song in songs) {
        if (self.isCancelled || tried >= 4) break;
        if (![song isKindOfClass:NSDictionary.class]) continue;
        BOOL hasSQ = NO;
        for (id f in (array(song[@"audioFormats"]) ?: @[]))
            if ([str(field(f, @"formatType")) isEqualToString:@"SQ"] || [str(field(f, @"formatType")) isEqualToString:@"ZQ24"])
                hasSQ = YES;
        if (!hasSQ) continue;
        NSMutableArray<NSString *> *singers = [NSMutableArray array];
        for (id s in (array(song[@"singerList"]) ?: @[]))
            if (str(field(s, @"name"))) [singers addObject:str(field(s, @"name"))];
        NSString *credited = singers.count ? [singers componentsJoinedByString:@"、"] : str(song[@"songName"]);
        if (!fits(str(song[@"songName"]), credited, num(song[@"duration"]),
                  self.title, self.artist, self.duration)) continue;
        tried++;
        NSString *listen = urlWithParams(@"https://app.c.nf.migu.cn/MIGUM3.0/strategy/pc/listen/v1.0",
            @{@"resourceType": str(song[@"resourceType"]) ?: @"2",
              @"copyrightId": str(song[@"copyrightId"]) ?: @"",
              @"contentId": str(song[@"contentId"]) ?: @"", @"toneFlag": @"PQ"});
        id got = httpJSON(@"GET", listen, headers, nil);
        NSString *pq = str(field(field(got, @"data"), @"url"));
        if (!pq.length) continue;
        // The PQ CDN path names the storage id; the FLAC siblings live beside it.
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
            @"/MP3_128_16_Stero/([^/?]+)\\.mp3" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:pq options:0 range:NSMakeRange(0, pq.length)];
        if (!m) continue;
        NSString *storage = [pq substringWithRange:[m rangeAtIndex:1]];
        NSString *base = [pq substringToIndex:m.range.location];
        base = [base stringByReplacingOccurrencesOfString:@"/标清高清" withString:@""];
        base = [base stringByReplacingOccurrencesOfString:@"%E6%A0%87%E6%B8%85%E9%AB%98%E6%B8%85" withString:@""];
        for (NSString *kind in @[@"flac_24bit", @"flac"]) {
            NSString *u = [NSString stringWithFormat:@"%@/歌曲下载/%@/%@.flac", base, kind, storage];
            u = [u stringByAddingPercentEncodingWithAllowedCharacters:
                 NSCharacterSet.URLQueryAllowedCharacterSet];
            NSURL *file = [self fetchFLAC:u source:@"咪咕 FLAC" headers:headers];
            if (file) return file;
        }
    }
    return nil;
}

#pragma mark Bandcamp

- (NSURL *)tryBandcamp {
    // Search, then only a release the artist gives away (name-your-price, minimum 0, no
    // email gate) can yield FLAC anonymously; paid releases only preview at 128k.
    NSDictionary *payload = @{@"search_text": [NSString stringWithFormat:@"%@ %@",
                                  SGLyricsLeadArtist(self.artist ?: @""), self.title],
                              @"search_filter": @"", @"full_page": @NO};
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    id root = httpJSON(@"POST", @"https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic",
                       @{@"Content-Type": @"application/json"}, body);
    NSArray *results = array(field(field(root, @"auto"), @"results"));
    if (!results) return nil;
    int tried = 0;
    for (NSDictionary *hit in results) {
        if (self.isCancelled || tried >= 3) break;
        if (![hit isKindOfClass:NSDictionary.class]) continue;
        if (![str(hit[@"type"]) isEqualToString:@"t"]) continue;
        if (!fits(str(hit[@"name"]), str(hit[@"band_name"]), 0, self.title, self.artist, 0)) continue;
        NSString *page = str(hit[@"item_url_path"]) ?: str(hit[@"url"]);
        if (!page.length) continue;
        tried++;
        NSData *htmlData = http(@"GET", page, nil, nil, NULL, NULL);
        NSString *html = htmlData ? [[NSString alloc] initWithData:htmlData encoding:NSUTF8StringEncoding] : nil;
        if (!html.length) continue;
        // data-tralbum carries the price and, for a free release, the download entry.
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
            @"data-tralbum=\"([^\"]+)\"" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
        if (!m) continue;
        NSString *jsonText = [[html substringWithRange:[m rangeAtIndex:1]]
            stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
        jsonText = [jsonText stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        id tralbum = [NSJSONSerialization JSONObjectWithData:
                      [jsonText dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![tralbum isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *current = dict(tralbum[@"current"]);
        double minimum = [current[@"minimum_price"] respondsToSelector:@selector(doubleValue)]
            ? [current[@"minimum_price"] doubleValue] : -1;
        BOOL emailGate = ([current[@"require_email"] respondsToSelector:@selector(boolValue)] &&
                          [current[@"require_email"] boolValue]) ||
                         ([tralbum[@"require_email"] respondsToSelector:@selector(boolValue)] &&
                          [tralbum[@"require_email"] boolValue]);
        if (minimum != 0 || emailGate) continue;
        NSString *downloadPage = str(tralbum[@"freeDownloadPage"]) ?: str(current[@"free_download_page"]);
        if (!downloadPage.length) {
            // The free-download button posts to /download; without its page there is no FLAC.
            continue;
        }
        NSData *dlData = http(@"GET", downloadPage, nil, nil, NULL, NULL);
        NSString *dlHTML = dlData ? [[NSString alloc] initWithData:dlData encoding:NSUTF8StringEncoding] : nil;
        if (!dlHTML.length) continue;
        // pagedata data-blob holds digital_items[].downloads.flac.url (a track is a bare
        // FLAC; an album would be a zip, which verifyFLAC rejects and we fall through).
        NSRegularExpression *bre = [NSRegularExpression regularExpressionWithPattern:
            @"data-blob=\"([^\"]+)\"" options:0 error:nil];
        NSTextCheckingResult *bm = [bre firstMatchInString:dlHTML options:0
                                        range:NSMakeRange(0, dlHTML.length)];
        if (!bm) continue;
        NSString *blob = [[dlHTML substringWithRange:[bm rangeAtIndex:1]]
            stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
        blob = [blob stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        id pagedata = [NSJSONSerialization JSONObjectWithData:
                       [blob dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        NSString *u = nil;
        NSArray *items = array(field(pagedata, @"digital_items")) ?:
                         array(field(pagedata, @"download_items"));
        for (id item in (items ?: @[])) {
            u = str(field(field(field(item, @"downloads"), @"flac"), @"url"));
            if (u.length) break;
        }
        if (!u.length) continue;
        u = [u stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
        // The pagedata link is usually expired on arrival; statdownload exchanges it for a
        // live one (JSON download_url, or a JS wrapper whose retry_url is the live link).
        NSString *stat = [u stringByReplacingOccurrencesOfString:@"/download/" withString:@"/statdownload/"];
        stat = [stat stringByAppendingFormat:@"%@.rand=%lld&.vrs=1",
                [stat containsString:@"?"] ? @"&" : @"?",
                (long long)(NSDate.date.timeIntervalSince1970 * 1000)];
        NSData *statData = http(@"GET", stat, nil, nil, NULL, NULL);
        NSString *statText = statData ? [[NSString alloc] initWithData:statData encoding:NSUTF8StringEncoding] : nil;
        NSString *live = nil;
        if (statText.length) {
            NSRegularExpression *lre = [NSRegularExpression regularExpressionWithPattern:
                @"\"(?:download_url|retry_url)\"\\s*:\\s*\"([^\"]+)\"" options:0 error:nil];
            NSTextCheckingResult *lm = [lre firstMatchInString:statText options:0
                                            range:NSMakeRange(0, statText.length)];
            if (lm) live = [[statText substringWithRange:[lm rangeAtIndex:1]]
                stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
        }
        NSURL *file = [self fetchFLAC:live ?: u source:@"Bandcamp FLAC" headers:nil];
        if (file) return file;
    }
    return nil;
}

#pragma mark Qobuz / mora / Melon (token only; no anonymous FLAC)

- (NSURL *)tryQobuz {
    NSString *token = [NSUserDefaults.standardUserDefaults stringForKey:@"spotifyglass.qobuz.token"];
    NSString *appID = [NSUserDefaults.standardUserDefaults stringForKey:@"spotifyglass.qobuz.appid"];
    if (!token.length || !appID.length) {
        SGLog(@"lossless chain: Qobuz skipped, no subscription token saved");
        return nil;
    }
    NSDictionary *headers = @{@"X-App-Id": appID, @"X-User-Auth-Token": token};
    NSString *search = urlWithParams(@"https://www.qobuz.com/api.json/0.2/catalog/search",
        @{@"query": [NSString stringWithFormat:@"%@ %@", self.artist ?: @"", self.title],
          @"type": @"tracks", @"limit": @"10"});
    id root = httpJSON(@"GET", search, headers, nil);
    NSArray *items = array(field(field(root, @"tracks"), @"items"));
    if (!items) return nil;
    for (id rawTrack in items) {
        NSDictionary *track = dict(rawTrack);
        if (!track) continue;
        if (self.isCancelled) break;
        if (!fits(str(track[@"title"]), str(field(track[@"performer"], @"name")), num(track[@"duration"]),
                  self.title, self.artist, self.duration)) continue;
        // format_id 27 is FLAC 24-bit, 6 is FLAC 16-bit; the signature needs the app secret,
        // which the user saves beside the token. Without it Qobuz refuses, and we fall through.
        NSString *secret = [NSUserDefaults.standardUserDefaults stringForKey:@"spotifyglass.qobuz.secret"];
        if (!secret.length) return nil;
        for (NSString *format in @[@"27", @"6"]) {
            NSString *ts = [NSString stringWithFormat:@"%lld", (long long)NSDate.date.timeIntervalSince1970];
            NSString *sig = md5hex([NSString stringWithFormat:@"trackgetFileUrlformat_id%@intentstreamtrack_id%@%@%@",
                                    format, str(track[@"id"]), ts, secret]);
            NSString *url = urlWithParams(@"https://www.qobuz.com/api.json/0.2/track/getFileUrl",
                @{@"track_id": str(track[@"id"]) ?: @"", @"format_id": format, @"intent": @"stream",
                  @"request_ts": ts, @"request_sig": sig});
            id got = httpJSON(@"GET", url, headers, nil);
            NSString *u = [got isKindOfClass:NSDictionary.class] ? str(got[@"url"]) : nil;
            if (!u.length) continue;
            NSURL *file = [self fetchFLAC:u source:@"Qobuz FLAC" headers:nil];
            if (file) return file;
        }
    }
    return nil;
}

- (NSURL *)tryTokenStore:(NSString *)name key:(NSString *)key {
    // mora (Japan-only purchase store) and Melon (Korean paid FLAC) expose no anonymous
    // FLAC and no public download API; a saved token alone does not create one. Log and
    // fall through rather than pretending.
    NSString *token = [NSUserDefaults.standardUserDefaults stringForKey:key];
    SGLog(@"lossless chain: %@ skipped (%@)", name,
          token.length ? @"no public FLAC download API" : @"no account token saved");
    return nil;
}

#pragma mark chain

- (void)main {
    @autoreleasepool {
        if (self.isCancelled) return;
        NSURL *file = nil;
        NSArray<NSURL *(^)(void)> *steps = @[
            ^{ return [self tryKuGou]; }, ^{ return [self tryKuwo]; },
            ^{ return [self tryMigu]; }, ^{ return [self tryBandcamp]; },
            ^{ return [self tryQobuz]; },
        ];
        NSArray<NSString *> *names = @[@"酷狗", @"酷我", @"咪咕", @"Bandcamp", @"Qobuz"];
        for (NSUInteger i = 0; i < steps.count && !file && !self.isCancelled; i++) {
            SGLog(@"lossless chain: trying %@", names[i]);
            // Name the source actually being asked, so the card does not sit on a
            // stale label (it used to read Soulseek for the whole chain).
            [self report:SLProgressSearching fraction:0 source:names[i]];
            // One source answering in an unexpected shape must fall through to the next
            // source, never take Spotify down with it.
            @try { file = steps[i](); }
            @catch (NSException *e) {
                SGLog(@"lossless chain: %@ threw %@ (%@), falling through", names[i], e.name, e.reason);
                file = nil;
            }
        }
        if (!file && !self.isCancelled) {
            [self tryTokenStore:@"mora" key:@"spotifyglass.mora.token"];
            [self tryTokenStore:@"Melon" key:@"spotifyglass.melon.token"];
        }
        if (file) { self.result = file; return; }
        if (self.isCancelled) return;
        // Soulseek fallback, with the same toast progress.
        SGLog(@"lossless chain: falling back to Soulseek");
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSURL *soulseekFile = nil;
        __block NSString *soulseekError = nil;
        NSOperation *op = SLDownloadLossless(self.title, self.artist, self.duration,
            ^(SLDownloadPhase phase, double fraction, NSString *source) {
                // Soulseek reports searching with no source and transferring with
                // "FLAC 16/44.1 · <peer>"; label both as Soulseek, keep the peer
                // detail only while queued.
                NSString *label = phase == SLProgressQueued && source.length
                    ? [@"Soulseek · " stringByAppendingString:source] : @"Soulseek";
                [self report:phase fraction:fraction source:label];
            },
            ^(NSURL *path, NSString *error) {
                soulseekFile = path; soulseekError = error;
                dispatch_semaphore_signal(sem);
            });
        if (!op) { self.failure = @"下载失败。"; return; }
        while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0)
            if (self.isCancelled) [op cancel];
        self.result = soulseekFile;
        if (!soulseekFile && !self.isCancelled)
            self.failure = soulseekError ?: @"各源均未找到此歌曲的真无损版本。";
    }
}
@end

NSOperation *SLDownloadLosslessChain(NSString *title, NSString *artist, double durationSeconds,
                                     SLDownloadProgress progress,
                                     void (^completion)(NSURL *, NSString *)) {
    // One chain at a time, and one chain per song: auto-download starts on play and the
    // manual menu item starts another for the same song, and two chains at once meant two
    // Soulseek logins kicking each other off and two writers on the same .part file.
    static NSMutableDictionary<NSString *, SLChainOperation *> *running;
    static NSLock *lock;
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        running = [NSMutableDictionary dictionary];
        lock = [NSLock new];
        queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 1;
    });
    NSString *key = [NSString stringWithFormat:@"%@\n%@", title ?: @"", artist ?: @""];
    [lock lock];
    SLChainOperation *existing = running[key];
    if (existing && !existing.isFinished && !existing.isCancelled) {
        @synchronized (existing) {
            if (progress) [existing.progressBlocks addObject:[progress copy]];
            if (completion) [existing.completions addObject:[completion copy]];
        }
        [lock unlock];
        SGLog(@"lossless chain: already fetching %@, joining that download", title);
        return existing;
    }
    SLChainOperation *operation = [SLChainOperation new];
    operation.title = title;
    operation.artist = artist;
    operation.duration = durationSeconds;
    operation.progress = progress;
    operation.progressBlocks = [NSMutableArray array];
    operation.completions = [NSMutableArray array];
    if (progress) [operation.progressBlocks addObject:[progress copy]];
    if (completion) [operation.completions addObject:[completion copy]];
    running[key] = operation;
    [lock unlock];
    __weak SLChainOperation *weakOperation = operation;
    operation.completionBlock = ^{
        SLChainOperation *finished = weakOperation;
        if (!finished) return;
        [lock lock];
        if (running[key] == finished) [running removeObjectForKey:key];
        NSArray *completions;
        @synchronized (finished) {
            completions = [finished.completions copy];
            [finished.completions removeAllObjects];
            [finished.progressBlocks removeAllObjects];
        }
        [lock unlock];
        NSURL *result = finished.result;
        NSString *failure = finished.failure;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (result) [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"spotifyglass.lossless"];
            for (void (^done)(NSURL *, NSString *) in completions) done(result, failure);
        });
    };
    [queue addOperation:operation];
    return operation;
}
