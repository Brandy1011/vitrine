// Qishui Music （汽水音乐）, real word timing for the Chinese catalog. Its search only answers in
// signed LunaPC form: the unsigned forms come back status 200 with no body at all, a silent
// rejection, so one search request is built exactly as the LunaPC client shapes it, signed by an
// external signer service (X-Helios / X-Medusa), and only then sent. The lyrics themselves need
// no signing, login or cookie: seo_track returns the whole track with word-timed lines in the
// shape KuGou's KRC uses, [start,length]<offset,length,0>word…, so SGLyricsPieceLines reads them.
// A recording is only taken when both its title and its artist are the track's, Traditional
// folded to Simplified before the two are compared, so a namesake by someone else is passed over
// rather than sung along to. Ported from EeveeSpotify's QishuiLyricsRepository.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "SGLyricsSimplify.h"

static NSString *const kSearchBase = @"https://api.qishui.com/luna/pc/search/track";
static NSString *const kSeoTrackBase = @"https://beta-luna.douyin.com/luna/h5/seo_track";
static NSString *const kPCAgent = @"LunaPC/3.3.0(359450208)";
static NSString *const kBrowserAgent = @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";

// The signer service the search is signed by, and the settings that can point it elsewhere. It is
// plain http on a bare address, so the app's ATS exceptions have to let that one host through;
// an override to another http host needs its own exception the same way.
static NSString *const kSignerURLKey = @"spotifyglass.qishui.signerURL";
static NSString *const kSignerTokenKey = @"spotifyglass.qishui.signerToken";
static NSString *const kSignerEnabledKey = @"spotifyglass.qishui.signerEnabled";
static NSString *const kDeviceIDKey = @"spotifyglass.qishui.deviceId";
static NSString *const kInstallIDKey = @"spotifyglass.qishui.installId";
static NSString *const kDefaultSignerURL = @"http://103.236.75.83:8899/sign";
static NSString *const kDefaultSignerToken = @"b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359";

// The whole stage — signing, searching, seo_track, over as many keyword forms as it takes — gets
// this long, so a Qishui that is having a bad day cannot hold the rest of the chain up with it.
static const NSTimeInterval kBudget = 6;
static const NSTimeInterval kSignerTimeout = 3;
static const NSTimeInterval kSearchTimeout = 10;
static const NSTimeInterval kSeoTimeout = 8;
// A signed search answered with an empty body is the silent rejection above; Qishui is then left
// alone this long instead of every track paying for the same refusal. A signer failure does not
// trip it: the search never ran, so nothing was refused.
static const NSTimeInterval kCircuit = 600;

static NSObject *stateLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSDate *sg_blockedUntil;

static NSInteger circuitRemaining(void) {
    @synchronized (stateLock()) {
        NSTimeInterval remaining = sg_blockedUntil.timeIntervalSinceNow;
        if (remaining <= 0) sg_blockedUntil = nil;
        return remaining > 0 ? (NSInteger)ceil(remaining) : 0;
    }
}

static void tripCircuit(void) {
    @synchronized (stateLock()) { sg_blockedUntil = [NSDate dateWithTimeIntervalSinceNow:kCircuit]; }
    SGLog(@"qishui: signed search answered empty, skipping Qishui for %lds", (long)kCircuit);
}

static void clearCircuit(void) {
    @synchronized (stateLock()) { sg_blockedUntil = nil; }
}

// One consistent LunaPC device across requests, generated once and kept: a 16-digit device_id
// and a 15-digit iid, neither starting with 0, as the signer plugin persists its own identity.
static NSString *identity(NSString *key, NSUInteger digits) {
    @synchronized (stateLock()) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *saved = [defaults stringForKey:key];
        BOOL digitsOnly = saved.length == digits && ![saved hasPrefix:@"0"];
        for (NSUInteger i = 0; digitsOnly && i < saved.length; i++)
            digitsOnly = [saved characterAtIndex:i] >= '0' && [saved characterAtIndex:i] <= '9';
        if (digitsOnly) return saved;
        NSMutableString *made = [NSMutableString stringWithFormat:@"%u", 1 + arc4random_uniform(8)];
        while (made.length < digits) [made appendFormat:@"%u", arc4random_uniform(10)];
        NSString *value = [made copy];
        [defaults setObject:value forKey:key];
        return value;
    }
}

// application/x-www-form-urlencoded as the JS URLSearchParams serializer writes it, space as +
// and only [A-Za-z0-9*._-] left literal. The signer signs this exact URL and the search then
// fetches it verbatim, so the encoding must not drift from the plugin's.
static NSString *formEncoded(NSString *value) {
    NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = utf8.bytes;
    NSMutableString *encoded = [NSMutableString stringWithCapacity:utf8.length];
    for (NSUInteger i = 0; i < utf8.length; i++) {
        uint8_t byte = bytes[i];
        if ((byte >= 'A' && byte <= 'Z') || (byte >= 'a' && byte <= 'z') || (byte >= '0' && byte <= '9')
            || byte == '*' || byte == '-' || byte == '.' || byte == '_')
            [encoded appendFormat:@"%c", byte];
        else if (byte == ' ')
            [encoded appendString:@"+"];
        else
            [encoded appendFormat:@"%%%02X", byte];
    }
    return encoded;
}

// The unsigned LunaPC search request, query parameters sorted by key, ready to be signed. The
// headers are part of what is signed, so the search carries exactly these plus the signature,
// nothing extra a session might add.
static BOOL pcSearchRequest(NSString *keyword, NSURL **url, NSDictionary<NSString *, NSString *> **headers) {
    NSString *deviceID = identity(kDeviceIDKey, 16), *installID = identity(kInstallIDKey, 15);
    NSArray<NSArray<NSString *> *> *query = @[
        @[@"ac", @"wifi"], @[@"aid", @"386088"], @[@"app_name", @"luna_pc"], @[@"build_mode", @"master"],
        @[@"cdid", @""], @[@"channel", @"official"], @[@"count", @"20"], @[@"cursor", @"0"],
        @[@"device_id", deviceID], @[@"device_platform", @"windows"], @[@"device_type", @"Windows"],
        @[@"fp", deviceID], @[@"geo_region", @"cn"], @[@"iid", installID], @[@"network_carrier", @""],
        @[@"os_region", @"cn"], @[@"os_version", @"Windows 11"], @[@"q", keyword], @[@"region", @"cn"],
        @[@"resolution", @""], @[@"sim_region", @""], @[@"tz_name", @"Asia/Shanghai"],
        @[@"version_code", @"30030000"], @[@"version_name", @"3.3.0"],
    ];
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    for (NSArray<NSString *> *pair in query)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", formEncoded(pair[0]), formEncoded(pair[1])]];
    *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@?%@", kSearchBase, [pairs componentsJoinedByString:@"&"]]];
    *headers = @{@"User-Agent": kPCAgent, @"x-luna-background-type": @"foreground",
                 @"x-luna-is-background-req": @"0", @"x-luna-is-local-user": @"1"};
    return *url != nil;
}

// The configured signer endpoint. A bare host[:port][/path] gets http:// put in front of it, as
// the plugin takes it; anything that is not a plain http(s) address without credentials in it is
// refused rather than sent a token.
static NSURL *signerEndpoint(NSString *configured) {
    NSString *trimmed = [configured stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    NSString *candidate = [trimmed containsString:@"://"] ? trimmed : [@"http://" stringByAppendingString:trimmed];
    NSURLComponents *components = [NSURLComponents componentsWithString:candidate];
    NSString *scheme = components.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) || !components.host.length
        || components.user || components.password)
        return nil;
    return components.URL;
}

// What a setting holds, or the default where nothing was ever stored. A stored empty string is
// a setting too — a token cleared on purpose stays cleared.
static NSString *settingOr(NSString *key, NSString *fallback) {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:key];
    return [stored isKindOfClass:NSString.class] ? stored : fallback;
}

// One request of this source's own, since the shared helpers hide the body and the status and
// both are the evidence here: an empty body is a refusal, a status says why signing failed.
// Calls back on the main queue; every reply is noted the way the shared requests note theirs, so
// a walk that lost one to the network is not kept as "no lyrics".
static void send(NSURLRequest *request, void (^done)(NSData *data, NSHTTPURLResponse *response, NSError *error)) {
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            SGLyricsNoteReply(response, error);
            NSHTTPURLResponse *reply = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            dispatch_async(dispatch_get_main_queue(), ^{ done(data, reply, error); });
        }] resume];
}

// A status code as a number, 0 where the reply carries none or a null: NSNull does not answer
// doubleValue, and reading one straight off would kill the ask.
static NSInteger numberIn(id value) {
    return [value respondsToSelector:@selector(doubleValue)] ? (NSInteger)[value doubleValue] : 0;
}

static NSDictionary *jsonIn(NSData *data) {
    id root = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [root isKindOfClass:NSDictionary.class] ? root : nil;
}

// Search answers result_groups[].data[], each item holding entity.track with id, name and
// artists; the shapes vary, ids as strings or numbers, artists as objects or plain strings, so
// they are read leniently into the three fields the match needs.
static NSArray<NSDictionary *> *tracksIn(NSData *data) {
    NSDictionary *root = jsonIn(data);
    if (!root || numberIn(root[@"status_code"]) != 0) return @[];
    id groups = [root[@"result_groups"] isKindOfClass:NSArray.class] ? root[@"result_groups"] : root[@"resultGroups"];
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    for (NSDictionary *group in [groups isKindOfClass:NSArray.class] ? groups : @[]) {
        id items = [group isKindOfClass:NSDictionary.class] ? group[@"data"] : nil;
        for (NSDictionary *item in [items isKindOfClass:NSArray.class] ? items : @[]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            id entity = item[@"entity"];
            id track = [entity isKindOfClass:NSDictionary.class] ? entity[@"track"] : nil;
            if (![track isKindOfClass:NSDictionary.class]) track = item[@"track"];
            if (![track isKindOfClass:NSDictionary.class]) continue;
            id name = track[@"name"], trackID = track[@"id"];
            if (![name isKindOfClass:NSString.class] || ![name length]) continue;
            NSString *idString = [trackID isKindOfClass:NSString.class] ? trackID
                : [trackID isKindOfClass:NSNumber.class] ? [trackID stringValue] : nil;
            if (!idString.length) continue;
            NSMutableArray<NSString *> *artists = [NSMutableArray array];
            id credited = track[@"artists"];
            for (id artist in [credited isKindOfClass:NSArray.class] ? credited : @[]) {
                id artistName = [artist isKindOfClass:NSDictionary.class] ? artist[@"name"] : artist;
                if ([artistName isKindOfClass:NSString.class] && [artistName length]) [artists addObject:artistName];
            }
            if (!artists.count && [track[@"artist"] isKindOfClass:NSString.class]) [artists addObject:track[@"artist"]];
            [tracks addObject:@{@"id": idString, @"name": name,
                                @"artists": [artists componentsJoinedByString:@"、"]}];
        }
    }
    return tracks;
}

// Whether a search body is an error payload or not JSON at all, which one re-signed attempt may
// get past, as against a well-formed answer with no tracks in it, which it will not.
static BOOL errorBody(NSData *data) {
    NSDictionary *root = jsonIn(data);
    return !root || numberIn(root[@"status_code"]) != 0;
}

// A title without its parenthetical and its " - …" tail: "兰亭序 (Live)" and "Song - Remix" are
// searched and matched as the song itself.
static NSString *stripped(NSString *text) {
    static NSRegularExpression *parenthetical, *tail;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        parenthetical = [NSRegularExpression regularExpressionWithPattern:@"\\(.*\\)" options:0 error:nil];
        tail = [NSRegularExpression regularExpressionWithPattern:@"- .*" options:0 error:nil];
    });
    NSString *bare = [parenthetical stringByReplacingMatchesInString:text ?: @"" options:0
        range:NSMakeRange(0, text.length) withTemplate:@""];
    bare = [tail stringByReplacingMatchesInString:bare options:0 range:NSMakeRange(0, bare.length) withTemplate:@""];
    return [bare stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

// Traditional folded to Simplified, so 蘭亭序 by 周杰倫 matches 兰亭序 by 周杰伦, then the match
// key the other Chinese sources compare by.
static NSString *normalised(NSString *text) {
    return SGLyricsMatchKey(SGLyricsSimplified(text));
}

static BOOL holds(NSString *text, NSString *part) {
    return part.length && [text containsString:part];
}

// The first recording that is the track: title and artist both, either holding the other, so a
// "(Live)" on one side does not lose it. Title alone is never enough. The two are sometimes
// swapped in the metadata, the result's name the artist and its artist the title, and that is
// taken too. Nothing matching means the next keyword form gets its turn, not a wrong song.
static NSDictionary *bestMatch(NSArray<NSDictionary *> *tracks, NSString *title, NSString *lead, NSString *artist) {
    NSString *wantTitle = normalised(title);
    NSString *wantArtist = normalised(stripped(lead)), *wantFull = normalised(artist);
    if (!wantTitle.length || !(wantArtist.length || wantFull.length)) return nil;
    // Spotify joins a duet's singers into one string ("銀臨, Aki阿杰") while a catalog often credits
    // only one of them, so any single singer holding (or held by) the credit fits; the whole joined
    // string alone would reject every such recording.
    NSMutableArray<NSString *> *singers = [NSMutableArray array];
    for (NSString *part in [artist componentsSeparatedByCharactersInSet:
             [NSCharacterSet characterSetWithCharactersInString:@",、/&"]]) {
        NSString *singer = normalised(stripped(part));
        if (singer.length) [singers addObject:singer];
    }
    NSDictionary *swapped = nil;
    for (NSDictionary *track in tracks) {
        NSString *name = normalised(track[@"name"]), *credited = normalised(track[@"artists"]);
        BOOL titleFits = holds(name, wantTitle) || holds(wantTitle, name);
        BOOL artistFits = holds(credited, wantArtist) || holds(credited, wantFull);
        for (NSString *singer in singers)
            if (holds(credited, singer) || holds(singer, credited)) artistFits = YES;
        if (titleFits && artistFits) return track;
        if (!swapped && (holds(name, wantArtist) || holds(wantArtist, name))
            && (holds(credited, wantTitle) || holds(wantTitle, credited)))
            swapped = track;
    }
    return swapped;
}

// seo_track's lyric.content as lines. The word-timed rows are KRC-shaped and SGLyricsPieceLines
// reads them; a row with no word tags in it is timed by its line alone and kept as such, never
// given invented word times. wordTimed says whether any row carried real word timing.
static NSArray<SGKaraokeLine *> *linesIn(NSString *content, BOOL *wordTimed) {
    static NSRegularExpression *header, *piece;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        header = [NSRegularExpression regularExpressionWithPattern:@"^\\[(\\d+),(\\d+)\\](.*)$" options:0 error:nil];
        piece = [NSRegularExpression regularExpressionWithPattern:@"<\\d+,\\d+,-?\\d+>" options:0 error:nil];
    });
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSString *raw in [content componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *row = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!row.length) continue;
        [rows addObject:row];
        NSTextCheckingResult *head = [header firstMatchInString:row options:0 range:NSMakeRange(0, row.length)];
        if (!head || [piece firstMatchInString:row options:0 range:NSMakeRange(0, row.length)]) continue;
        NSString *text = [[row substringWithRange:[head rangeAtIndex:3]]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (text.length) {
            [starts addObject:@([row substringWithRange:[head rangeAtIndex:1]].integerValue)];
            [texts addObject:text];
        }
    }
    NSArray<SGKaraokeLine *> *timed = SGLyricsPieceLines([rows componentsJoinedByString:@"\n"], YES);
    *wordTimed = timed.count > 0;
    NSMutableArray<SGKaraokeLine *> *lines = [NSMutableArray arrayWithArray:timed ?: @[]];
    [lines addObjectsFromArray:SGKaraokeEstimatedLines(starts, texts) ?: @[]];
    return lines.count ? SGKaraokeInTimeOrder(lines) : nil;
}

static SGLyricsResult *resultIn(NSArray<SGKaraokeLine *> *lines, BOOL wordTimed) {
    SGLyricsResult *result = [SGLyricsResult new];
    result.synced = YES;
    result.wordTimed = wordTimed;
    result.karaokeLines = lines;
    NSArray<NSNumber *> *starts;
    NSArray<NSString *> *texts;
    SGLyricsPageLines(lines, &starts, &texts);
    result.starts = starts;
    result.texts = texts;
    return result;
}

// One ask, walked form by form: title and artist, then title, then artist, a form that found
// nothing not abandoning the rest. Signing failing, the budget running out or an empty search
// body ends the stage at once and the chain moves on; a line-timed answer is held while the
// remaining forms still get their chance at word timing, and only served when none of them had
// it.
@interface SGQishuiWalk : NSObject
@property (nonatomic, copy) NSString *title, *lead, *artist;
@property (nonatomic, copy) NSArray<NSDictionary *> *forms;
@property (nonatomic, strong) NSDate *deadline;
@property (nonatomic, strong) SGLyricsResult *lineOnly;
@property (nonatomic, copy) void (^done)(SGLyricsResult *result);
@property (nonatomic) BOOL finished;
- (void)runForm:(NSUInteger)index;
@end

@implementation SGQishuiWalk

- (NSTimeInterval)remaining {
    return self.deadline.timeIntervalSinceNow;
}

- (void)finish:(SGLyricsResult *)result {
    if (self.finished) return;
    self.finished = YES;
    void (^done)(SGLyricsResult *) = self.done;
    self.done = nil;
    if (NSThread.isMainThread) done(result);
    else dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
}

// The budget is gone: the stage gives up rather than answering late, and what it was holding is
// dropped with it so the sources after it still get their word-timing chance.
- (BOOL)spent:(NSString *)where form:(NSDictionary *)form {
    if (self.remaining > 0) return NO;
    SGLog(@"qishui: %.0fs budget spent %@ form=%@ keyword='%@'", kBudget, where, form[@"label"], form[@"keyword"]);
    [self finish:nil];
    return YES;
}

// Asks the signer service to sign one search request: POST {url, method, body, headers, ts_ms}
// under a Bearer token, expecting {ok, headers: {X-Helios, X-Medusa}, …} and optionally the
// ms_token / a_bogus query values. Any failure answers nil and the stage falls through — no
// unsigned retry, and no circuit, since the search never ran. The token and the signature are
// never logged, only status, elapsed and lengths.
- (void)sign:(NSURL *)url headers:(NSDictionary *)headers form:(NSDictionary *)form
        done:(void (^)(NSDictionary *signature))done {
    NSDate *started = [NSDate date];
    void (^fail)(NSString *) = ^(NSString *reason) {
        SGLog(@"qishui: signer failed form=%@ keyword='%@' reason=%@ elapsed=%ldms",
              form[@"label"], form[@"keyword"], reason,
              (long)(-started.timeIntervalSinceNow * 1000));
        done(nil);
    };
    NSURL *endpoint = signerEndpoint(settingOr(kSignerURLKey, kDefaultSignerURL));
    if (!endpoint) {
        fail(@"invalid signer URL in settings");
        return;
    }
    NSDictionary *payload = @{@"url": url.absoluteString, @"method": @"GET", @"body": @"", @"headers": headers,
                              @"ts_ms": @((long long)(NSDate.date.timeIntervalSince1970 * 1000))};
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!body) {
        fail(@"could not encode sign request");
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
        timeoutInterval:MIN(kSignerTimeout, MAX(self.remaining, 0.1))];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSString *token = [settingOr(kSignerTokenKey, kDefaultSignerToken)
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (token.length) [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    send(request, ^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error) {
            fail([NSString stringWithFormat:@"transport error=%@", error]);
            return;
        }
        if (response.statusCode != 200) {
            fail([NSString stringWithFormat:@"status=%ld bytes=%lu", (long)response.statusCode, (unsigned long)data.length]);
            return;
        }
        NSDictionary *root = jsonIn(data);
        id ok = root[@"ok"];
        if (!root || ([ok respondsToSelector:@selector(boolValue)] && ![ok boolValue])) {
            fail([NSString stringWithFormat:@"malformed signer response bytes=%lu", (unsigned long)data.length]);
            return;
        }
        // The signature headers may sit under "headers" or at the top level, the nested copy
        // winning; their names are case-insensitive either way.
        NSMutableDictionary *merged = [NSMutableDictionary dictionary];
        for (NSString *key in root) merged[key.lowercaseString] = root[key];
        if ([root[@"headers"] isKindOfClass:NSDictionary.class])
            for (NSString *key in root[@"headers"]) merged[key.lowercaseString] = root[@"headers"][key];
        NSString *(^header)(NSString *) = ^NSString *(NSString *name) {
            id value = merged[name];
            return [value isKindOfClass:NSString.class] && [value length]
                && ![value containsString:@"\r"] && ![value containsString:@"\n"] ? value : nil;
        };
        NSString *helios = header(@"x-helios"), *medusa = header(@"x-medusa");
        if (!helios || !medusa) {
            fail([NSString stringWithFormat:@"signer response missing X-Helios/X-Medusa bytes=%lu", (unsigned long)data.length]);
            return;
        }
        SGLog(@"qishui: signer ok form=%@ keyword='%@' elapsed=%ldms heliosLen=%lu medusaLen=%lu",
              form[@"label"], form[@"keyword"],
              (long)(-started.timeIntervalSinceNow * 1000),
              (unsigned long)helios.length, (unsigned long)medusa.length);
        NSMutableDictionary *signature = [NSMutableDictionary dictionary];
        signature[@"headers"] = @{@"X-Helios": helios, @"X-Medusa": medusa};
        for (NSString *key in @[@"ms_token", @"a_bogus"])
            if ([root[key] isKindOfClass:NSString.class] && [root[key] length]) signature[key] = root[key];
        done(signature);
    });
}

- (void)seo:(NSDictionary *)track form:(NSUInteger)index {
    NSDictionary *form = self.forms[index];
    if ([self spent:@"before seo_track" form:form]) return;
    NSURL *url = SGLyricsURL(kSeoTrackBase, @{@"track_id": track[@"id"], @"device_platform": @"web"});
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
        timeoutInterval:MIN(kSeoTimeout, MAX(self.remaining, 0.1))];
    [request setValue:kBrowserAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    send(request, ^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error) {
            // The same block that refuses search, most likely; the stage gives up rather than
            // spending the remaining forms on it.
            // logged: track id and status only
            SGLog(@"qishui: seo_track for %@ failed: status %ld, error %@", track[@"id"], (long)response.statusCode, error);
            [self finish:nil];
            return;
        }
        NSDictionary *root = jsonIn(data);
        id lyric = root[@"lyric"];
        id content = [lyric isKindOfClass:NSDictionary.class] ? lyric[@"content"] : nil;
        BOOL wordTimed = NO;
        NSArray<SGKaraokeLine *> *lines = [content isKindOfClass:NSString.class] && [content length]
            && numberIn(root[@"status_code"]) == 0 ? linesIn(content, &wordTimed) : nil;
        if (!lines.count) {
            SGLog(@"qishui: seo_track for '%@' (%@) has no timed lyrics, trying next form", track[@"name"], track[@"id"]);
            [self runForm:index + 1];
            return;
        }
        SGLog(@"qishui: '%@' by %@ gave %lu %@ lines", track[@"name"], track[@"artists"],
              (unsigned long)lines.count, wordTimed ? @"word timed" : @"line timed");
        if (wordTimed) {
            [self finish:resultIn(lines, YES)];
        } else {
            if (!self.lineOnly) self.lineOnly = resultIn(lines, NO);
            [self runForm:index + 1];
        }
    });
}

- (void)searchForm:(NSUInteger)index attempt:(NSUInteger)attempt {
    NSDictionary *form = self.forms[index];
    if ([self spent:@"before signer" form:form]) return;
    NSURL *unsignedURL;
    NSDictionary<NSString *, NSString *> *headers;
    if (!pcSearchRequest(form[@"keyword"], &unsignedURL, &headers)) {
        SGLog(@"qishui: could not build PC search URL form=%@ keyword='%@'", form[@"label"], form[@"keyword"]);
        [self runForm:index + 1];
        return;
    }
    [self sign:unsignedURL headers:headers form:form done:^(NSDictionary *signature) {
        if (!signature) {
            [self finish:nil];
            return;
        }
        if ([self spent:@"before search" form:form]) return;
        NSMutableString *address = [unsignedURL.absoluteString mutableCopy];
        if (signature[@"ms_token"]) [address appendFormat:@"&msToken=%@", formEncoded(signature[@"ms_token"])];
        if (signature[@"a_bogus"]) [address appendFormat:@"&a_bogus=%@", formEncoded(signature[@"a_bogus"])];
        NSURL *searchURL = [NSURL URLWithString:address];
        if (!searchURL) {
            [self runForm:index + 1];
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:searchURL
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
            timeoutInterval:MIN(kSearchTimeout, MAX(self.remaining, 0.1))];
        for (NSString *name in headers) [request setValue:headers[name] forHTTPHeaderField:name];
        for (NSString *name in signature[@"headers"]) [request setValue:signature[@"headers"][name] forHTTPHeaderField:name];
        NSDate *started = [NSDate date];
        send(request, ^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
            NSArray<NSDictionary *> *tracks = error ? @[] : tracksIn(data);
            SGLog(@"qishui: PC-signed#%lu search form=%@ keyword='%@' status=%ld bytes=%lu tracks=%lu elapsed=%ldms%@",
                  (unsigned long)attempt, form[@"label"], form[@"keyword"], (long)response.statusCode,
                  (unsigned long)data.length, (unsigned long)tracks.count,
                  (long)(-started.timeIntervalSinceNow * 1000),
                  error ? [NSString stringWithFormat:@" error=%@", error] : @"");
            if (tracks.count) {
                clearCircuit();
                NSDictionary *track = bestMatch(tracks, self.title, self.lead, self.artist);
                if (track) [self seo:track form:index];
                else [self runForm:index + 1];
                return;
            }
            if (!error && !data.length) {
                tripCircuit();
                [self finish:nil];
                return;
            }
            if (error || errorBody(data)) {
                // One more attempt, re-signed from scratch; past that the next form.
                if (attempt < 2 && self.remaining > 0.5) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{ [self searchForm:index attempt:attempt + 1]; });
                } else {
                    [self runForm:index + 1];
                }
                return;
            }
            clearCircuit();
            [self runForm:index + 1];
        });
    }];
}

- (void)runForm:(NSUInteger)index {
    if (self.finished) return;
    if (index >= self.forms.count) {
        if (!self.lineOnly)
            SGLog(@"qishui: no recording of %@ by %@", self.title, self.lead);
        [self finish:self.lineOnly];
        return;
    }
    if ([self spent:@"before form" form:self.forms[index]]) return;
    [self searchForm:index attempt:1];
}

@end

SGLyricsAsk SGQishuiAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *title = stripped(query.title), *lead = SGLyricsLeadArtist(query.artist);
    if (!normalised(title).length || !normalised(lead).length) {
        done(nil);
        return;
    }
    id enabled = [NSUserDefaults.standardUserDefaults objectForKey:kSignerEnabledKey];
    if ([enabled respondsToSelector:@selector(boolValue)] && ![enabled boolValue]) {
        // logged: song title for lyrics debugging
        SGLog(@"qishui: signer disabled in settings, skipping Qishui for '%@' by '%@'", title, lead);
        done(nil);
        return;
    }
    NSInteger blocked = circuitRemaining();
    if (blocked > 0) {
        // logged: song title for lyrics debugging
        SGLog(@"qishui: empty-body circuit active (%lds left), skipping Qishui for '%@' by '%@'",
              (long)blocked, title, lead);
        done(nil);
        return;
    }
    NSMutableArray<NSDictionary *> *forms = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *firstSinger = [lead componentsSeparatedByString:@", "].firstObject;
    for (NSArray<NSString *> *form in @[@[@"title+artist", [NSString stringWithFormat:@"%@ %@", title, lead]],
                                        @[@"title+first", [NSString stringWithFormat:@"%@ %@",
                                            SGLyricsSimplified(title), SGLyricsSimplified(firstSinger)]],
                                        @[@"title", title], @[@"artist", lead]]) {
        NSString *keyword = [form[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (keyword.length && ![seen containsObject:keyword]) {
            [seen addObject:keyword];
            [forms addObject:@{@"label": form[0], @"keyword": keyword}];
        }
    }
    SGQishuiWalk *walk = [SGQishuiWalk new];
    walk.title = title;
    walk.lead = lead;
    walk.artist = query.artist;
    walk.forms = forms;
    walk.deadline = [NSDate dateWithTimeIntervalSinceNow:kBudget];
    walk.done = done;
    [walk runForm:0];
};
