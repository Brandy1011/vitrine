// KuWo, line timing for the Chinese songs the word-timed catalogs have nothing for. Searched the
// way the lossless download searches it (Shared/Lossless/SLMultiSources.m): the same parameters,
// which are what make the answer plain JSON instead of single-quoted pseudo-JSON. A recording is
// only taken when its title, singer and length agree with the track's, as KuGou's are. Its lyrics
// come as a list of timed lines (lrclist), read as LRC the way LRCLIB's are; KuWo times no words
// in this answer, so the result is synced, never word timed.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "SGLyricsSimplify.h"

static NSString *const kSearch = @"http://search.kuwo.cn/r.s";
static NSString *const kLyrics = @"https://m.kuwo.cn/newh5/singles/songinfoandlrc";
static const NSInteger kLengthSlack = 8;
static const NSUInteger kTriedSongs = 3;

// KuWo writes its ids and lengths as strings, but either may come as a number.
static NSString *stringIn(id value) {
    return [value isKindOfClass:NSString.class] ? value : [value isKindOfClass:NSNumber.class] ? [value stringValue] : nil;
}

// Names come with "&nbsp;" between the words and a literal \u0026 for an ampersand.
static NSString *cleanName(NSString *name) {
    return [[name stringByReplacingOccurrencesOfString:@"&nbsp;" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"];
}

static NSString *ridIn(NSDictionary *candidate) {
    NSString *rid = stringIn(candidate[@"DC_TARGETID"]);
    if (!rid.length) rid = [stringIn(candidate[@"MUSICRID"]) stringByReplacingOccurrencesOfString:@"MUSIC_" withString:@""];
    return rid.length && [rid rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound ? rid : nil;
}

static NSInteger secondsIn(NSDictionary *candidate) {
    id duration = candidate[@"DURATION"];
    return [duration respondsToSelector:@selector(integerValue)] ? [duration integerValue] : 0;
}

// The lyrics answer as a synced result: data.lrclist, each line's start in seconds and its text,
// turned into the LRC the other line-timed sources are read from. nil when it holds no timed line.
SGLyricsResult *SGKuWoResult(id root) {
    id list = [root isKindOfClass:NSDictionary.class] && [root[@"data"] isKindOfClass:NSDictionary.class]
        ? root[@"data"][@"lrclist"] : nil;
    if (![list isKindOfClass:NSArray.class]) return nil;
    NSMutableString *lrc = [NSMutableString string];
    for (id entry in list) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        id time = entry[@"time"];
        NSString *text = stringIn(entry[@"lineLyric"]);
        if (![time respondsToSelector:@selector(doubleValue)] || !text.length) continue;
        double at = [time doubleValue];
        if (at < 0) continue;
        [lrc appendFormat:@"[%02ld:%05.2f]%@\n", (long)at / 60, fmod(at, 60), text];
    }
    return lrc.length ? SGLyricsLRCResult(lrc) : nil;
}

static void tryLyrics(NSArray<NSDictionary *> *candidates, NSUInteger index, SGLyricsQuery *query,
                      void (^done)(SGLyricsResult *result)) {
    if (index >= candidates.count || index >= kTriedSongs) {
        done(nil);
        return;
    }
    NSString *rid = ridIn(candidates[index]);
    NSURL *url = SGLyricsURL(kLyrics, @{@"musicId": rid, @"httpsStatus": @"1"});
    NSDictionary *headers = @{@"Referer": @"https://m.kuwo.cn/yinyue/", @"User-Agent": SGLyricsBrowserAgent};
    SGLyricsGetJSONThen(url, headers, ^id(id root) {
        // status 200 with the lines; anything else (301 音乐查询失败 among them) is no answer for
        // this recording, and the next fitting one is tried.
        id status = [root isKindOfClass:NSDictionary.class] ? root[@"status"] : nil;
        return [status respondsToSelector:@selector(integerValue)] && [status integerValue] == 200
            ? SGKuWoResult(root) : nil;
    }, ^(SGLyricsResult *result) {
        if (result) {
            SGLog(@"kuwo: lyrics %@ have %lu timed lines", rid, (unsigned long)result.karaokeLines.count);
            done(SGLyricsWithoutCredits(result, query.title, query.artist, NULL));
        } else {
            tryLyrics(candidates, index + 1, query, done);
        }
    });
}

// The songs KuWo's search has under `keyword` whose title, singer and length are the query's,
// nearest in length first.
static void fitting(NSString *keyword, SGLyricsQuery *query, void (^done)(NSArray<NSDictionary *> *songs)) {
    NSString *lead = SGLyricsLeadArtist(query.artist);
    NSDictionary *search = @{@"client": @"kt", @"all": [NSString stringWithFormat:@"%@ %@", lead, keyword],
        @"pn": @"0", @"rn": @"30", @"uid": @"221260053", @"ver": @"kwplayer_ar_99.99.99.99",
        @"vipver": @"1", @"ft": @"music", @"cluster": @"0", @"strategy": @"2012", @"encoding": @"utf8",
        @"rformat": @"json", @"vermerge": @"1", @"mobi": @"1", @"issubtitle": @"1",
        @"show_copyright_off": @"1", @"newver": @"1"};
    NSDictionary *headers = @{@"Referer": @"https://kuwo.cn", @"User-Agent": SGLyricsBrowserAgent,
                              @"csrf": @"ABCDE12345", @"Cookie": @"kw_token=ABCDE12345"};
    SGLyricsGetJSON(SGLyricsURL(kSearch, search), headers, ^(id root) {
        id candidates = [root isKindOfClass:NSDictionary.class] ? root[@"abslist"] : nil;
        done(SGLyricsBestFirst([candidates isKindOfClass:NSArray.class] ? candidates : @[], SGLyricsFitRead,
            ^SGLyricsFit(NSDictionary *candidate) {
                if (![candidate isKindOfClass:NSDictionary.class] || !ridIn(candidate)) return SGLyricsFitNone;
                if (query.seconds > 0 && secondsIn(candidate) > 0
                    && labs(secondsIn(candidate) - query.seconds) > kLengthSlack) return SGLyricsFitNone;
                NSString *song = cleanName(stringIn(candidate[@"SONGNAME"]) ?: stringIn(candidate[@"NAME"]) ?: @"");
                NSString *singer = cleanName(stringIn(candidate[@"ARTIST"]) ?: @"");
                return song.length && singer.length
                    ? SGLyricsRecordFit(@[song], @[singer], query.title, lead) : SGLyricsFitNone;
            }, ^NSInteger(NSDictionary *candidate) { return labs(secondsIn(candidate) - query.seconds); }));
    });
}

SGLyricsAsk SGKuWoAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *lead = SGLyricsLeadArtist(query.artist);
    if (!query.title.length || !SGLyricsMatchKey(lead).length) {
        done(nil);
        return;
    }
    void (^use)(NSArray<NSDictionary *> *) = ^(NSArray<NSDictionary *> *songs) {
        if (!songs.count) SGLog(@"kuwo: no recording of %@ near %lds", SGLyricsLogName(query), (long)query.seconds);
        tryLyrics(songs, 0, query, done);
    };
    // As KuGou's: the title as Spotify has it first, then simplified, which is how KuWo files a
    // Chinese song Spotify names in traditional characters.
    NSString *simplified = SGLyricsSimplified(query.title);
    fitting(query.title, query, ^(NSArray<NSDictionary *> *songs) {
        if (songs.count || [simplified isEqualToString:query.title]) use(songs);
        else fitting(simplified, query, use);
    });
};
