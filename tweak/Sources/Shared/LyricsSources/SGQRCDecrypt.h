// QQ Music's QRC deciphering, for QQMusic.m. QQ's cipher is DES-shaped but deliberately
// non-standard — the S-boxes, the key-byte bit order and one PC-2 indexing quirk differ from
// textbook DES — so CommonCrypto's 3DES cannot read it. The tables and round structure in
// SGQRCDecrypt.m are ported from EeveeSpotify's QrcDecrypt.swift, itself ported table for table
// from AMLL's packages/lyric/src/formats/eqrc (amll-dev/applemusic-like-lyrics, AGPL-3.0; itself
// migrated from apoint123/qrc-decoder).
#import <Foundation/Foundation.h>

// A hex QRC cipher (the lyric field of a GetPlayLyricInfo reply asked with crypt=1) as the
// inflated UTF-8 XML it carries, nil when it is not one: bad hex, a length that is not a whole
// number of blocks, or nothing that inflates to text.
NSString *SGQRCDecryptHex(NSString *hex);
// The same for cipher bytes already decoded from whatever carried them.
NSString *SGQRCDecryptData(NSData *cipher);
