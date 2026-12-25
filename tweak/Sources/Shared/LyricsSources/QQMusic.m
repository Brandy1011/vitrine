// QQ Music, for the Mandarin, Cantonese and other Asian songs the rest have no timed lyrics for.
// Its own word timing (QRC) is asked for once a recording fits: the reply comes enciphered
// (SGQRCDecrypt.m) as XML carrying lines of words each followed by its own start and length, and a
// song QQ has no QRC for, or one that will not decipher or read, falls back to the plain LRC asked
// for beside its details, read the way LRCLIB's is. The song is looked for in QQ's suggestions by
// title and artist, and a recording is only taken when its title is the track's, one of its singers
// can be the track's artist and its length is about the track's, so a cover or a namesake by someone
// else is passed over. Spotify names many Chinese artists in Latin
// letters ("JJ Lin") where the catalog has 林俊杰: two names in different scripts cannot be compared, so the
// title and the length decide (issue #264).
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "SGQRCDecrypt.h"
#import "SGLyricsSimplify.h"

static NSString *const kAPI = @"https://u.y.qq.com/cgi-bin/musicu.fcg";
static const NSInteger kLengthSlack = 6;
static NSString *const kLyricRequest = @"music.musichallSong.PlayLyricInfo.GetPlayLyricInfo";
static NSString *const kDetailRequest = @"detail";
static const NSInteger kNoSuchLyrics = 24001;   // for a song id that QQ does not know (read 2026-12-23)
static NSString *const kSuggest = @"https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg";
static const NSUInteger kTriedSongs = 3;

NSString *SGLyricsMatchKey(NSString *text) {
    static NSCharacterSet *dropped;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *building = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
        [building formUnionWithCharacterSet:NSCharacterSet.punctuationCharacterSet];
        [building formUnionWithCharacterSet:NSCharacterSet.symbolCharacterSet];
        dropped = [building copy];
    });
    if (![text isKindOfClass:NSString.class]) return @"";
    NSString *lower = text.lowercaseString;
    // Spotify writes a Taiwanese or Hong Kong title in traditional characters, these catalogs in simplified.
    if (![lower canBeConvertedToEncoding:NSASCIIStringEncoding]) lower = SGLyricsSimplified(lower);
    return [[lower componentsSeparatedByCharactersInSet:dropped] componentsJoinedByString:@""];
}

NSString *SGLyricsLeadArtist(NSString *artist) {
    NSRange featuring = [artist rangeOfString:@" feat" options:NSCaseInsensitiveSearch];
    return featuring.location == NSNotFound ? artist : [artist substringToIndex:featuring.location];
}

// Of two match keys: the track's artist is written in a to z (digits allowed beside them) and the credited name in
// another script with none of those letters. One way only: these catalogs name a Chinese artist in Chinese, so a
// Latin name there against a Chinese one from Spotify is somebody else.
static BOOL otherScript(NSString *name, NSString *lead) {
    static NSCharacterSet *letters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ letters = [NSCharacterSet characterSetWithRange:NSMakeRange('a', 26)]; });
    return [lead canBeConvertedToEncoding:NSASCIIStringEncoding] && [lead rangeOfCharacterFromSet:letters].location != NSNotFound
        && ![name canBeConvertedToEncoding:NSASCIIStringEncoding] && [name rangeOfCharacterFromSet:letters].location == NSNotFound;
}

BOOL SGLyricsOtherScript(NSString *credited, NSString *artist) {
    return otherScript(SGLyricsMatchKey(credited), SGLyricsMatchKey(SGLyricsLeadArtist(artist)));
}

BOOL SGLyricsSameArtist(NSString *credited, NSString *artist) {
    NSString *name = SGLyricsMatchKey(credited), *lead = SGLyricsMatchKey(SGLyricsLeadArtist(artist));
    if (!name.length || !lead.length) return NO;
    return [name containsString:lead] || [lead containsString:name] || otherScript(name, lead);
}

static id dig(id root, NSArray<NSString *> *path) {
    for (NSString *key in path) root = [root isKindOfClass:NSDictionary.class] ? root[key] : nil;
    return root;
}

static NSDictionary<NSString *, NSString *> *headers(void) {
    return @{@"Referer": @"https://y.qq.com/", @"User-Agent": SGLyricsBrowserAgent, @"Accept": @"application/json"};
}

// 0 for an answer that went through.
static NSInteger codeIn(id answer) {
    id code = dig(answer, @[@"code"]);
    return [code isKindOfClass:NSNumber.class] ? [code integerValue] : 0;
}

// The songs QQ suggests for `term` that carry the track's title and a singer who can be its artist, in QQ's
// order, kTriedSongs at most. The suggestions are asked because the full search (DoSearchForQQMusicDesktop)
// refuses most requests from one address with code 2001; they name no length, which the song's details give.
static void suggested(NSString *term, SGLyricsQuery *query, void (^done)(NSArray<NSNumber *> *songs)) {
    NSURLComponents *url = [NSURLComponents componentsWithString:kSuggest];
    url.queryItems = @[[NSURLQueryItem queryItemWithName:@"key" value:term], [NSURLQueryItem queryItemWithName:@"format" value:@"json"]];
    SGLyricsGetJSON(url.URL, headers(), ^(id root) {
        NSString *title = SGLyricsMatchKey(query.title);
        NSMutableArray<NSNumber *> *songs = [NSMutableArray array];
        id list = dig(root, @[@"data", @"song", @"itemlist"]);
        if (codeIn(root)) SGLyricsNoteRefusal(@"qqmusic");
        for (NSDictionary *song in [list isKindOfClass:NSArray.class] ? list : @[]) {
            if (songs.count >= kTriedSongs) break;
            if (![song isKindOfClass:NSDictionary.class]) continue;
            if (![SGLyricsMatchKey(song[@"name"]) isEqualToString:title] || !SGLyricsSameArtist(song[@"singer"], query.artist)) continue;
            id number = song[@"id"];
            long long value = [number respondsToSelector:@selector(longLongValue)] ? [number longLongValue] : 0;
            if (value > 0) [songs addObject:@(value)];
        }
        done(songs);
    });
}

// Whether a text already reads as QRC — the XML it is carried in, or a word timed line of it — as
// opposed to the cipher it arrives as.
static BOOL looksLikeQRC(NSString *text) {
    if ([text containsString:@"LyricContent"] || [text containsString:@"<QrcInfos"]) return YES;
    static NSRegularExpression *timed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        timed = [NSRegularExpression regularExpressionWithPattern:@"\\[\\d+,\\d+\\][^\\n]*\\(\\d+,\\d+\\)" options:0 error:nil];
    });
    return [timed firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

// An XML attribute's value as it was written, &amp; undone last so &amp;lt; stays &lt;.
static NSString *unescaped(NSString *text) {
    static NSRegularExpression *numeric;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        numeric = [NSRegularExpression regularExpressionWithPattern:@"&#(x[0-9A-Fa-f]+|\\d+);" options:0 error:nil];
    });
    NSMutableString *result = [text mutableCopy];
    for (NSTextCheckingResult *match in [[numeric matchesInString:text options:0 range:NSMakeRange(0, text.length)] reverseObjectEnumerator]) {
        NSString *token = [text substringWithRange:[match rangeAtIndex:1]];
        BOOL hex = [token hasPrefix:@"x"];
        if (token.length > 7) continue;   // longer than any character there is
        unsigned value = 0;
        NSScanner *scanner = [NSScanner scannerWithString:hex ? [token substringFromIndex:1] : token];
        BOOL read = hex ? [scanner scanHexInt:&value] : [scanner scanInt:(int *)&value];
        if (read && scanner.isAtEnd && value && value < 0x110000 && !(value >= 0xD800 && value < 0xE000)) {
            NSString *character = [[NSString alloc] initWithBytes:&value length:sizeof value
                                                         encoding:NSUTF32LittleEndianStringEncoding];
            if (character) [result replaceCharactersInRange:match.range withString:character];
        }
    }
    NSString *named = [result stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"];
    named = [named stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"];
    named = [named stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
    named = [named stringByReplacingOccurrencesOfString:@"&apos;" withString:@"'"];
    return [named stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
}

// The QRC text a deciphered reply carries: Lyric_1's LyricContent, any LyricContent, a CDATA
// payload, or the text itself where it already reads as QRC. nil for none of those.
static NSString *qrcTextIn(NSString *text) {
    static NSArray<NSRegularExpression *> *attributes;
    static NSRegularExpression *cdata;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        attributes = @[
            [NSRegularExpression regularExpressionWithPattern:@"<Lyric_1\\b[^>]*\\bLyricContent=\"([^\"]*)\"" options:0 error:nil],
            [NSRegularExpression regularExpressionWithPattern:@"\\bLyricContent=\"([^\"]*)\"" options:0 error:nil],
        ];
        cdata = [NSRegularExpression regularExpressionWithPattern:@"<!\\[CDATA\\[(.*?)\\]\\]>"
                                                          options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    });
    for (NSRegularExpression *attribute in attributes) {
        NSTextCheckingResult *match = [attribute firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!match) continue;
        NSString *content = [unescaped([text substringWithRange:[match rangeAtIndex:1]])
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (content.length) return content;
    }
    NSTextCheckingResult *match = [cdata firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (match) {
        NSString *content = [[text substringWithRange:[match rangeAtIndex:1]]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (looksLikeQRC(content)) return content;
    }
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return looksLikeQRC(trimmed) ? trimmed : nil;
}

// A reply's lyric field as QRC text, in every shape it is served in: already text, the hex cipher
// crypt=1 asks for, or that cipher base64'd. nil when none of them reads.
static NSString *qrcTextOf(id lyric) {
    if (![lyric isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [lyric stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    if (looksLikeQRC(trimmed)) return qrcTextIn(trimmed);
    NSString *deciphered = SGQRCDecryptHex(trimmed);
    if (deciphered) return qrcTextIn(deciphered);
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:trimmed options:NSDataBase64DecodingIgnoreUnknownCharacters];
    NSString *text = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
    if (text && looksLikeQRC(text)) return qrcTextIn(text);
    deciphered = decoded ? SGQRCDecryptData(decoded) : nil;
    return deciphered ? qrcTextIn(deciphered) : nil;
}

// [43060,3600]To (43060,120)seize (43180,330)everything(43510,420) …
// QRC writes a piece's start and length after its text, where NetEase's yrc writes them before it,
// so each line is turned around into yrc's shape and read by the same reader (SGLyricsPieceLines),
// which is also what joins the pieces of a word and leaves a Chinese syllable a word of its own.
// A line with no timed piece in it — the credits at the head, a plain line — is left out.
static NSArray<SGKaraokeLine *> *qrcLines(NSString *qrc) {
    static NSRegularExpression *header, *piece;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        header = [NSRegularExpression regularExpressionWithPattern:@"^\\[(\\d+),(\\d+)\\]" options:0 error:nil];
        piece = [NSRegularExpression regularExpressionWithPattern:@"(.*?)\\((\\d+),(\\d+)\\)" options:0 error:nil];
    });
    NSMutableString *yrc = [NSMutableString string];
    for (NSString *row in [qrc componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSTextCheckingResult *head = [header firstMatchInString:row options:0 range:NSMakeRange(0, row.length)];
        if (!head) continue;
        NSRange rest = NSMakeRange(NSMaxRange(head.range), row.length - NSMaxRange(head.range));
        NSArray<NSTextCheckingResult *> *pieces = [piece matchesInString:row options:0 range:rest];
        if (!pieces.count) continue;
        [yrc appendString:[row substringWithRange:head.range]];
        for (NSTextCheckingResult *match in pieces) {
            [yrc appendFormat:@"(%@,%@,0)%@", [row substringWithRange:[match rangeAtIndex:2]],
             [row substringWithRange:[match rangeAtIndex:3]], [row substringWithRange:[match rangeAtIndex:1]]];
        }
        [yrc appendString:@"\n"];
    }
    return yrc.length ? SGKaraokeInTimeOrder(SGLyricsPieceLines(yrc, NO)) : nil;
}

// The word timed answer, lines for Spotify's own page included, as KuGou answers.
static SGLyricsResult *wordResult(NSArray<SGKaraokeLine *> *lines) {
    if (!lines.count) return nil;
    SGLyricsResult *result = [SGLyricsResult new];
    result.wordTimed = result.synced = YES;
    result.karaokeLines = lines;
    NSArray<NSNumber *> *starts;
    NSArray<NSString *> *texts;
    SGLyricsPageLines(lines, &starts, &texts);
    result.starts = starts;
    result.texts = texts;
    return result;
}


// The recording's QRC, asked by its number with crypt and qrc on, as QQ's clients ask it. nil when
// QQ has none for it or what came back will not decipher or read; the caller then serves the LRC.
static void tryQRC(NSNumber *song, void (^done)(SGLyricsResult *result)) {
    NSDictionary *body = @{@"comm": @{@"ct": @"19", @"cv": @"1859", @"uin": @"0"},
        kLyricRequest: @{@"module": @"music.musichallSong.PlayLyricInfo", @"method": @"GetPlayLyricInfo",
                         @"param": @{@"crypt": @1, @"qrc": @1, @"songID": song}}};
    SGLyricsPostJSON([NSURL URLWithString:kAPI], headers(), body, ^(id root) {
        SGLyricsResult *result = wordResult(qrcLines(qrcTextOf(dig(root, @[kLyricRequest, @"data", @"lyric"]))));
        if (result) SGLog(@"qqmusic: song %@ gave %lu word timed lines", song, (unsigned long)result.karaokeLines.count);
        done(result);
    });
}

// One request for a song's lyrics and its details. The song is passed over when its length is not the track's,
// and when the length is unknown while its singers' names cannot be compared with the artist's, as the length
// is then the only thing against a cover.
static void tryLyrics(NSArray<NSNumber *> *songs, NSUInteger index, SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (index >= songs.count) {
        SGLog(@"qqmusic: no recording of %@ near %lds among %lu", SGLyricsLogName(query), (long)query.seconds, (unsigned long)songs.count);
        done(nil);
        return;
    }
    NSNumber *song = songs[index];
    NSDictionary *body = @{@"comm": @{@"ct": @"19", @"cv": @"1859", @"uin": @"0"},
        kLyricRequest: @{@"module": @"music.musichallSong.PlayLyricInfo", @"method": @"GetPlayLyricInfo", @"param": @{@"crypt": @0, @"qrc": @0, @"songID": song}},
        kDetailRequest: @{@"module": @"music.pf_song_detail_svr", @"method": @"get_song_detail_yqq", @"param": @{@"song_id": song}}};
    SGLyricsPostJSON([NSURL URLWithString:kAPI], headers(), body, ^(id root) {
        NSInteger lyricCode = codeIn(dig(root, @[kLyricRequest]));
        if (codeIn(root) || codeIn(dig(root, @[kDetailRequest])) || (lyricCode && lyricCode != kNoSuchLyrics)) SGLyricsNoteRefusal(@"qqmusic");
        id interval = dig(root, @[kDetailRequest, @"data", @"track_info", @"interval"]);
        NSInteger length = [interval isKindOfClass:NSNumber.class] ? [interval integerValue] : 0;
        BOOL timed = query.seconds > 0 && length > 0;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        id singers = dig(root, @[kDetailRequest, @"data", @"track_info", @"singer"]);
        for (NSDictionary *singer in [singers isKindOfClass:NSArray.class] ? singers : @[]) {
            if ([singer isKindOfClass:NSDictionary.class] && [singer[@"name"] isKindOfClass:NSString.class]) [names addObject:singer[@"name"]];
        }
        BOOL fits = timed ? labs(length - query.seconds) <= kLengthSlack : names.count && !SGLyricsOtherScript([names componentsJoinedByString:@"/"], query.artist);
        id lyric = fits ? dig(root, @[kLyricRequest, @"data", @"lyric"]) : nil;
        NSData *decoded = [lyric isKindOfClass:NSString.class]
            ? [[NSData alloc] initWithBase64EncodedString:lyric options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        NSString *lrc = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        SGLyricsResult *result = SGLyricsLRCResult(lrc);
        SGLog(@"qqmusic: song %@ of %lds %@, %lu timed lines", song, (long)length, fits ? @"fits" : @"is passed over", (unsigned long)result.karaokeLines.count);
        if (!fits) {
            tryLyrics(songs, index + 1, query, done);
            return;
        }
        tryQRC(song, ^(SGLyricsResult *wordTimed) {
            if (wordTimed) done(wordTimed);
            else if (result) done(result);
            else tryLyrics(songs, index + 1, query, done);
        });
    });
}

SGLyricsAsk SGQQMusicAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *lead = SGLyricsLeadArtist(query.artist);
    if (!SGLyricsMatchKey(query.title).length || !SGLyricsMatchKey(lead).length) {
        done(nil);
        return;
    }
    suggested([NSString stringWithFormat:@"%@ %@", query.title, lead], query, ^(NSArray<NSNumber *> *songs) {
        if (songs.count) {
            tryLyrics(songs, 0, query, done);
            return;
        }
        // "修煉愛情 JJ Lin" suggests nothing where the title alone suggests the song: QQ does not know the Latin name.
        suggested(query.title, query, ^(NSArray<NSNumber *> *byTitle) { tryLyrics(byTitle, 0, query, done); });
    });
};
