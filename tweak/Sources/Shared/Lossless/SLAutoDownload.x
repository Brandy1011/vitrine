// Soulseek auto-download: as a song starts playing, fetch its lossless file in the background so the
// lossless engine can swap it in mid-song (and every later play). On unless switched off in
// Player settings > Lossless. One attempt per track per launch: a song Soulseek has nothing for is not
// searched again until Spotify restarts, and only one download runs at a time — a track skipped to
// while another downloads waits for its next play. Wi-Fi only (on unless switched off): on mobile
// data or a personal hotspot nothing is fetched and the track is not counted as attempted, so it is
// fetched when Wi-Fi comes back or on a later play. Manual downloads are not gated.
#import <Network/Network.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "SGLossless.h"
#import "SGLosslessStore.h"
#import "SLSoulseek.h"
#import "SLMultiSources.h"
#import "SLDownloadToast.h"
#import "SLDownloadsPage.h"

@interface SLAutoDownloader : NSObject <SGPlayerStateObserver>
@end

@implementation SLAutoDownloader {
    NSMutableSet<NSString *> *_attempted;
    BOOL _busy;
    BOOL _wifi, _wifiKnown;   // unmetered: satisfied, not expensive, not cellular (5G is not always expensive)
    nw_path_monitor_t _monitor;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _monitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(_monitor, dispatch_get_main_queue());
    __weak SLAutoDownloader *weakSelf = self;
    nw_path_monitor_set_update_handler(_monitor, ^(nw_path_t path) {
        SLAutoDownloader *self = weakSelf;
        if (!self) return;
        BOOL wifi = nw_path_get_status(path) == nw_path_status_satisfied && !nw_path_is_expensive(path)
            && !nw_path_uses_interface_type(path, nw_interface_type_cellular);
        BOOL came = wifi && (!self->_wifiKnown || !self->_wifi);
        self->_wifi = wifi;
        self->_wifiKnown = YES;
        // Wi-Fi is back: the song playing now was held, not attempted, so fetch it.
        if (came && SGPlayerState()) [self playerStateDidChange:SGPlayerState()];
    });
    nw_path_monitor_start(_monitor);
    return self;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!SGEnabled(SGKeySoulseekAutoDownload)) return;
    if (SGEnabled(SGKeySoulseekAutoDownloadWifiOnly) && (!_wifiKnown || !_wifi)) return;   // held, not attempted
    if (!state.isPlaying || state.isPaused) return;
    NSString *uri = SGURIString(state.track.URI);
    NSString *title = state.track.trackTitle;
    if (![uri hasPrefix:@"spotify:track:"] || !title.length) return;
    if (!_attempted) _attempted = [NSMutableSet set];
    if (_busy || [_attempted containsObject:uri]) return;
    // KuGou/Kuwo/Migu/Bandcamp need no account; Soulseek is only the fallback when an
    // account is saved, so no account gate here.
    [_attempted addObject:uri];
    _busy = YES;
    NSString *artist = state.track.artistName;
    double duration = state.duration;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *existing = SGLosslessStoreFile(uri, title, duration) ?:
            (SGLosslessStoreHas(uri, title) ? title : nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (existing) {
                self->_busy = NO;
                return;
            }
            // Replacement needs the lossless engine on; auto-download turns it on (live, no restart).
            if (!SGHidden(SGKeyLossless)) {
                [NSUserDefaults.standardUserDefaults setBool:YES forKey:SGKeyLossless];
                SGPrefsChanged();
            }
            SGLog(@"lossless auto: fetching %@ — %@", title, artist ?: @"");
            SLDownloadToast *toast = [SLDownloadToast showForTitle:title artist:artist];
            toast.operation = SLDownloadLosslessChain(title, artist, duration,
                ^(SLDownloadPhase phase, double fraction, NSString *source) {
                    [toast updatePhase:phase fraction:fraction source:source];
                },
                ^(NSURL *path, NSString *error) {
                    self->_busy = NO;
                    // Remember by URI at once: without this, a restart (or a crash) forgets
                    // the download happened and the same song downloads again, because the
                    // title-tag/duration match below is not guaranteed to recognise the file.
                    if (path) {
                        SGLosslessStoreRemember(uri, path.path);
                        SGLosslessStoreSetInfo(path.lastPathComponent,
                            @{@"uri": uri, @"title": title, @"artist": artist ?: @""});
                    }
                    if (path) [toast finishWithTitle:SGL(@"Download lossless") message:path.lastPathComponent failed:NO tap:^{ SLOpenDownloads(); }];
                    else [toast finishWithTitle:SGL(@"Download lossless") message:error ?: @"" failed:YES tap:nil];
                    // The user may have skipped to the next song while this ran: it was
                    // turned away by _busy and no state change will come for it, so
                    // look at what is playing now. Attempted tracks return at once,
                    // so a failure never retries itself.
                    SPTPlayerState *now = SGPlayerState();
                    if (now && ![SGURIString(now.track.URI) isEqualToString:uri])
                        [self playerStateDidChange:now];
                });
            if (!toast.operation) self->_busy = NO;
        });
    });
}
@end

%ctor {
    dispatch_async(dispatch_get_main_queue(), ^{
        static SLAutoDownloader *downloader;
        downloader = [SLAutoDownloader new];
        SGAddPlayerStateObserver(downloader);
        if (SGPlayerState()) [downloader playerStateDidChange:SGPlayerState()];
    });
}
