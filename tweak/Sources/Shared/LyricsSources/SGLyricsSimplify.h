// Traditional Chinese -> Simplified Chinese for lyric text, so a Traditional
// title, artist or line displays (and matches) as Simplified. Phrases convert
// before single characters, longest match first, so words whose character
// would map wrongly on its own (the first character of the word for the
// universe, for one) keep the right form.
#import <Foundation/Foundation.h>

// Returns the Simplified form of text. nil and empty text come back as they
// are, and text that needs no conversion comes back unchanged -- the same
// object, with nothing allocated -- so callers may run every line through it.
NSString *SGLyricsSimplified(NSString *text);

// Whether two titles are the same song's, allowing one side to be the Simplified display form of the
// other (the now playing info the system holds is Simplified; the player's own title is not). nil
// matches only nil.
BOOL SGLyricsTitlesMatch(NSString *a, NSString *b);
