// The deciphering itself; SGQRCDecrypt.h says where the tables came from. Three passes of the
// non-standard DES in ECB, decrypting with the third key, encrypting with the second and
// decrypting with the first, over the 24-byte key "!@#)(*$%123ZXC!@!@#)(NHL"; what comes out is a
// zlib stream, zero-padded to a block boundary, of XML carrying the QRC text. Lyrics are a few
// kilobytes, so the block cipher is written out bit by bit rather than through lookup tables.
#import <zlib.h>
#import "SGQRCDecrypt.h"

// Anything that unpacks past this is not lyrics, and is refused (as in KuGou.m).
static const NSUInteger kMostBytes = 1 << 20;

static const uint8_t kSBoxes[8][64] = {
    {  // S-box 1
        14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
        0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
        4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
        15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
    },
    {  // S-box 2
        15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
        3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5,
        0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
        13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
    },
    {  // S-box 3
        10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
        13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
        13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
        1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
    },
    {  // S-box 4
        7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
        13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
        10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
        3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
    },
    {  // S-box 5
        2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
        14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
        4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
        11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
    },
    {  // S-box 6
        12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
        10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
        9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
        4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
    },
    {  // S-box 7
        4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
        13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
        1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
        6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
    },
    {  // S-box 8
        13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
        1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
        7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
        2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
    },
};
// The P-box and E-box permutations, and the initial permutation and its inverse, all 1-based
// source bit positions.
static const uint8_t kPBox[32] = { 16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25 };
static const uint8_t kEBox[48] = { 32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1 };
static const uint8_t kIP[64] = { 34, 42, 50, 58, 2, 10, 18, 26, 36, 44, 52, 60, 4, 12, 20, 28, 38, 46, 54, 62, 6, 14, 22, 30, 40, 48, 56, 64, 8, 16, 24, 32,
    33, 41, 49, 57, 1, 9, 17, 25, 35, 43, 51, 59, 3, 11, 19, 27, 37, 45, 53, 61, 5, 13, 21, 29, 39, 47, 55, 63, 7, 15, 23, 31 };
static const uint8_t kInvIP[64] = { 37, 5, 45, 13, 53, 21, 61, 29, 38, 6, 46, 14, 54, 22, 62, 30, 39, 7, 47, 15, 55, 23, 63, 31, 40, 8, 48, 16, 56, 24, 64, 32,
    33, 1, 41, 9, 49, 17, 57, 25, 34, 2, 42, 10, 50, 18, 58, 26, 35, 3, 43, 11, 51, 19, 59, 27, 36, 4, 44, 12, 52, 20, 60, 28 };
// PC-1's two halves and the PC-2 compression, 0-based, in QQ's key bit order.
static const uint8_t kKeyPermC[28] = { 56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17,
    9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35 };
static const uint8_t kKeyPermD[28] = { 62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21,
    13, 5, 60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3 };
static const uint8_t kKeyCompression[48] = { 13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3, 25, 7, 15, 6, 26, 19, 12, 1,
    40, 51, 30, 36, 46, 54, 29, 39, 50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31 };
static const uint8_t kKeyRoundShift[16] = { 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 };

// Bits picked out of a 64-bit block by a 1-based permutation, the first pick ending up highest.
static uint64_t permute64(uint64_t input, const uint8_t *rule) {
    uint64_t output = 0;
    for (int i = 0; i < 64; i++) {
        if (input >> (64 - rule[i]) & 1) output |= (uint64_t)1 << (63 - i);
    }
    return output;
}

// Bits picked out of an 8-byte key by a 0-based table, high-aligned in 32 bits. QQ reads the key
// as two little-endian words: position 0 is the top bit of key[3], 31 the bottom bit of key[0],
// 32 the top bit of key[7], and so on.
static uint32_t permuteFromKey(const uint8_t *key, const uint8_t *table) {
    uint32_t output = 0;
    for (int i = 0; i < 28; i++) {
        int pos = table[i];
        int byte = (pos >> 5) * 4 + 3 - ((pos & 31) >> 3);
        if (key[byte] >> (7 - (pos & 7)) & 1) output |= (uint32_t)1 << (31 - i);
    }
    return output;
}

// A high-aligned 28-bit half (bits 31...4) turned left.
static uint32_t rotateLeft28(uint32_t value, int amount) {
    uint32_t masked = value & 0xFFFFFFF0;
    return ((masked << amount) | (masked >> (28 - amount))) & 0xFFFFFFF0;
}

// The 16 round subkeys, each as two 24-bit halves. Decrypting stores the rounds in reverse
// order, which is the whole of the difference between the two directions.
static void keySchedule(const uint8_t *key, BOOL decrypt, uint32_t schedule[32]) {
    uint32_t c = permuteFromKey(key, kKeyPermC);
    uint32_t d = permuteFromKey(key, kKeyPermD);
    for (int round = 0; round < 16; round++) {
        c = rotateLeft28(c, kKeyRoundShift[round]);
        d = rotateLeft28(d, kKeyRoundShift[round]);
        uint64_t subkey = 0;
        for (int i = 0; i < 48; i++) {
            int pos = kKeyCompression[i];
            // QQ's quirk: the D half is read at pos - 27, not pos - 28.
            uint32_t bit = pos < 28 ? c >> (31 - pos) & 1 : d >> (31 - (pos - 27)) & 1;
            if (bit) subkey |= (uint64_t)1 << (47 - i);
        }
        int target = decrypt ? 15 - round : round;
        schedule[target * 2] = (uint32_t)(subkey >> 24) & 0xFFFFFF;
        schedule[target * 2 + 1] = (uint32_t)subkey & 0xFFFFFF;
    }
}

// The DES F function with QQ's tables.
static uint32_t fFunction(uint32_t state, uint32_t keyHigh, uint32_t keyLow) {
    uint64_t expanded = 0;
    for (int i = 0; i < 48; i++) {
        if (state >> (32 - kEBox[i]) & 1) expanded |= (uint64_t)1 << (47 - i);
    }
    expanded ^= ((uint64_t)keyHigh << 24) | keyLow;
    uint32_t substituted = 0;
    for (int box = 0; box < 8; box++) {
        int chunk = (int)(expanded >> (42 - box * 6)) & 0x3F;
        // QQ's rearrangement of a chunk's bits before the S-box is read.
        int index = (chunk & 0x20) | ((chunk & 0x1F) >> 1) | ((chunk & 0x01) << 4);
        substituted |= (uint32_t)kSBoxes[box][index] << (28 - box * 4);
    }
    uint32_t output = 0;
    for (int i = 0; i < 32; i++) {
        if (substituted >> (32 - kPBox[i]) & 1) output |= (uint32_t)1 << (31 - i);
    }
    return output;
}

// One 64-bit block through the cipher; the schedule's round order decides the direction.
static void desCrypt(const uint8_t *input, uint8_t *output, const uint32_t schedule[32]) {
    uint64_t block = 0;
    for (int i = 0; i < 8; i++) block = block << 8 | input[i];
    block = permute64(block, kIP);
    uint32_t left = (uint32_t)(block >> 32), right = (uint32_t)block;
    for (int round = 0; round < 15; round++) {
        uint32_t next = left ^ fFunction(right, schedule[round * 2], schedule[round * 2 + 1]);
        left = right;
        right = next;
    }
    left ^= fFunction(right, schedule[30], schedule[31]);
    block = permute64((uint64_t)left << 32 | right, kInvIP);
    for (int i = 0; i < 8; i++) output[i] = (uint8_t)(block >> (56 - i * 8));
}

// A zlib stream as text, nil when it does not inflate to UTF-8.
static NSString *inflatedText(const uint8_t *bytes, NSUInteger length) {
    NSUInteger capacity = MIN(MAX(length * 4, (NSUInteger)64 * 1024), kMostBytes);
    for (;;) {
        NSMutableData *text = [NSMutableData dataWithLength:capacity];
        uLongf written = capacity;
        int status = uncompress(text.mutableBytes, &written, bytes, length);
        if (status == Z_OK) {
            text.length = written;
            return [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
        }
        if (status != Z_BUF_ERROR || capacity >= kMostBytes) return nil;
        capacity = MIN(capacity * 4, kMostBytes);
    }
}

NSString *SGQRCDecryptData(NSData *cipher) {
    if (!cipher.length || cipher.length % 8 || cipher.length > kMostBytes) return nil;
    static const uint8_t keys[3][8] = {
        {'!', '@', '#', ')', '(', '*', '$', '%'},
        {'1', '2', '3', 'Z', 'X', 'C', '!', '@'},
        {'!', '@', '#', ')', '(', 'N', 'H', 'L'},
    };
    // Decrypt with the third key, encrypt with the second, decrypt with the first.
    uint32_t schedules[3][32];
    keySchedule(keys[2], YES, schedules[0]);
    keySchedule(keys[1], NO, schedules[1]);
    keySchedule(keys[0], YES, schedules[2]);
    NSMutableData *decrypted = [NSMutableData dataWithLength:cipher.length];
    const uint8_t *in = cipher.bytes;
    uint8_t *out = decrypted.mutableBytes;
    for (NSUInteger offset = 0; offset < cipher.length; offset += 8) {
        uint8_t first[8], second[8];
        desCrypt(in + offset, first, schedules[0]);
        desCrypt(first, second, schedules[1]);
        desCrypt(second, out + offset, schedules[2]);
    }
    // QQ zero-pads the stream to a block boundary, and the Adler tail has to sit at the very end
    // for it to inflate, so the padding is dropped a byte at a time. The text that looks like the
    // XML asked for wins; the first that inflates at all is kept in case it never turns up.
    NSUInteger zeros = 0;
    while (zeros < decrypted.length && !out[decrypted.length - 1 - zeros]) zeros++;
    NSString *first = nil;
    for (NSUInteger drop = 0; drop <= MIN(zeros, (NSUInteger)7); drop++) {
        NSString *text = inflatedText(out, decrypted.length - drop);
        if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];
        if (![text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) continue;
        if ([text containsString:@"LyricContent"] || [text containsString:@"<QrcInfos"]) return text;
        if (!first) first = text;
    }
    return first;
}

NSString *SGQRCDecryptHex(NSString *hex) {
    if (![hex isKindOfClass:NSString.class]) return nil;
    NSString *compact = [[hex componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        componentsJoinedByString:@""];
    if (!compact.length || compact.length % 2) return nil;
    static NSCharacterSet *notHex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ notHex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet; });
    if ([compact rangeOfCharacterFromSet:notHex].location != NSNotFound) return nil;
    NSMutableData *cipher = [NSMutableData dataWithCapacity:compact.length / 2];
    for (NSUInteger i = 0; i < compact.length; i += 2) {
        unsigned byte;
        NSScanner *scanner = [NSScanner scannerWithString:[compact substringWithRange:NSMakeRange(i, 2)]];
        if (![scanner scanHexInt:&byte] || !scanner.isAtEnd) return nil;
        uint8_t value = (uint8_t)byte;
        [cipher appendBytes:&value length:1];
    }
    return SGQRCDecryptData(cipher);
}
