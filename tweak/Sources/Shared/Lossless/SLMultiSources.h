#import <Foundation/Foundation.h>
#import "SLSoulseek.h"

NS_ASSUME_NONNULL_BEGIN

// The lossless chain: KuGou, Kuwo, Migu, Bandcamp, Qobuz, mora, Melon, then Soulseek.
// Every source is asked only for a real FLAC file: the bytes must start with fLaC, be a
// plausible size, and (when the length is known) carry that length in the FLAC header.
// A source that would hand back MP3, an encrypted container (.kgm/.mflac/.ncm), a preview
// or a transcode is skipped, never saved. Qobuz/mora/Melon have no anonymous FLAC: they
// are tried only when the user has put a token in defaults
// (spotifyglass.qobuz.token / spotifyglass.mora.token / spotifyglass.melon.token),
// otherwise they are skipped at once and Soulseek remains the fallback.
NSOperation *_Nullable SLDownloadLosslessChain(NSString *title, NSString *_Nullable artist,
                                               double durationSeconds,
                                               SLDownloadProgress _Nullable progress,
                                               void (^_Nullable completion)(NSURL *_Nullable path,
                                                                             NSString *_Nullable error));

NS_ASSUME_NONNULL_END
