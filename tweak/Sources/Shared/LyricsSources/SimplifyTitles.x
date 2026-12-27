// Song titles and artists in Traditional Chinese display as Simplified,
// everywhere Spotify draws them in a label (lists, player, now playing bar).
// Display only: the track's own title is untouched, so matching and the
// lossless file name keep the original and its dual-form matching.
#import <UIKit/UIKit.h>
#import "Shared/LyricsSources/SGLyricsSimplify.h"

static NSString *SGSimplifiedDisplayText(NSString *text) {
    if (!text.length) return text;
    static NSCharacterSet *cjk;
    static NSCache<NSString *, NSString *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cjk = [NSCharacterSet characterSetWithRange:NSMakeRange(0x4E00, 0x9FFF - 0x4E00 + 1)];
        cache = [NSCache new];
        cache.countLimit = 512;
    });
    if ([text rangeOfCharacterFromSet:cjk].location == NSNotFound) return text;
    NSString *hit = [cache objectForKey:text];
    if (hit) return hit;
    NSString *converted = SGLyricsSimplified(text);
    [cache setObject:converted forKey:text];
    return converted;
}

%hook UILabel

- (void)setText:(NSString *)text {
    %orig(SGSimplifiedDisplayText(text));
}

- (void)setAttributedText:(NSAttributedString *)attributedText {
    NSString *plain = attributedText.string;
    NSString *converted = SGSimplifiedDisplayText(plain);
    if (converted == plain || converted.length != plain.length) {
        %orig(attributedText);
        return;
    }
    NSMutableAttributedString *copy = [attributedText mutableCopy];
    for (NSUInteger i = 0; i < plain.length; i++) {
        unichar before = [plain characterAtIndex:i];
        unichar after = [converted characterAtIndex:i];
        if (before != after)
            [copy replaceCharactersInRange:NSMakeRange(i, 1)
                                withString:[NSString stringWithCharacters:&after length:1]];
    }
    %orig(copy);
}

%end
