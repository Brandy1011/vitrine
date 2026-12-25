#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Documents/Lossless: FLAC and ALAC files, put there by the user or downloaded. A file goes with the Spotify track
// it was proven against (SGLosslessStoreRemember); until then a file is a candidate when its title tag (or its
// name) is the track's title and its length is within 2 s of the track's. Artists are not compared: a tag can
// name the composer where Spotify names the performer.
NSString *SGLosslessStoreDirectory(void);
// The track's file, always stereo FLAC or ALAC. With `duration` 0 (not known) only one proven before is found.
NSString *_Nullable SGLosslessStoreFile(NSString *uri, NSString *title, double duration);
// Whether a file is there for a track whose length is not known yet (an upcoming one): by the
// index, else by title alone.
BOOL SGLosslessStoreHas(NSString *uri, NSString *title);
// Main thread. The file matched the track's sound: look it up by the track from now on.
void SGLosslessStoreRemember(NSString *uri, NSString *path);
NSDictionary *_Nullable SGLosslessStoreInfo(NSString *fileName);
void SGLosslessStoreSetInfo(NSString *fileName, NSDictionary *info);
NSString *SGLosslessCoversDirectory(void);
void SGLosslessStoreForget(NSString *fileName);
NSDictionary<NSString *, NSString *> *_Nullable SGLosslessReadTags(NSString *path, NSData *_Nullable *_Nullable cover);
NS_ASSUME_NONNULL_END
