#include "HHAdvertisement.h"
#include <string.h>

static bool HHScanNearbyActionTLVs(const uint8_t *bytes,
                                   size_t startPos,
                                   size_t length,
                                   HHRecoveryAdvertisementInfo *info) {
    size_t pos = startPos;
    bool matched = false;
    uint8_t count = 0;

    while (pos < length) {
        if (length - pos < 2) {
            /* Truncated TLV header: reject entire packet to prevent false matches. */
            info->isRecoveryAdvertisement = false;
            return false;
        }
        uint8_t tlvType = bytes[pos++];
        uint8_t tlvLen = bytes[pos++];
        if ((size_t)tlvLen > (length - pos)) {
            /* Declared TLV length exceeds remaining buffer: reject malformed packet. */
            info->isRecoveryAdvertisement = false;
            return false;
        }
        if (count < 255) {
            count++;
        }

        /* Apple Continuity Nearby Action TLV:
         * type = 0x0F
         * value[0] = flags (bit 7 = 0x80 indicates auth tag present -> requires len >= 5)
         * value[1] = actionType (0x25 = 37 = OS Recovery / Nearby Recovery)
         * value[2..] = action data / auth tag
         */
        if (tlvType == 0x0F && tlvLen >= 3) {
            uint8_t flags = bytes[pos];
            uint8_t actionType = bytes[pos + 1];
            if (actionType == 0x25) {
                if ((flags & 0x80u) != 0u && tlvLen < 5) {
                    info->isRecoveryAdvertisement = false;
                    return false;
                }
                matched = true;
                info->actionFlags = flags;
                info->actionType = actionType;
                info->actionLength = tlvLen;
            }
        }
        pos += (size_t)tlvLen;
    }

    info->tlvCount = count;
    info->isRecoveryAdvertisement = matched;
    return matched;
}

bool HHParseRecoveryAdvertisement(const uint8_t *bytes,
                                  size_t length,
                                  HHRecoveryAdvertisementInfo *outInfo) {
    HHRecoveryAdvertisementInfo local;
    memset(&local, 0, sizeof(local));

    if (bytes == NULL || length < 2) {
        if (outInfo != NULL) *outInfo = local;
        return false;
    }

    /* Apple Company Identifier 0x004C in little-endian BLE format */
    if (bytes[0] != 0x4Cu || bytes[1] != 0x00u) {
        if (outInfo != NULL) *outInfo = local;
        return false;
    }

    local.isAppleManufacturer = true;
    bool ok = HHScanNearbyActionTLVs(bytes, 2, length, &local);
    if (outInfo != NULL) {
        *outInfo = local;
    }
    return ok;
}

bool HHParseRecoveryServiceData(const uint8_t *bytes,
                                size_t length,
                                HHRecoveryAdvertisementInfo *outInfo) {
    HHRecoveryAdvertisementInfo local;
    memset(&local, 0, sizeof(local));

    if (bytes == NULL || length < 5) {
        if (outInfo != NULL) *outInfo = local;
        return false;
    }

    /* Try Apple-prefixed ServiceData first, then raw Continuity TLV list */
    bool ok = false;
    if (bytes[0] == 0x4Cu && bytes[1] == 0x00u) {
        local.isAppleManufacturer = true;
        ok = HHScanNearbyActionTLVs(bytes, 2, length, &local);
    } else {
        ok = HHScanNearbyActionTLVs(bytes, 0, length, &local);
    }

    if (outInfo != NULL) {
        *outInfo = local;
    }
    return ok;
}

int HHAdvertisementRunSelfTests(void) {
    typedef struct {
        uint8_t bytes[16];
        size_t len;
        bool expectMatch;
    } TestCase;

    static const TestCase cases[] = {
        /* 1: Valid basic Nearby Recovery (flags=0x40, action=0x25, len=3) */
        {{0x4C, 0x00, 0x0F, 0x03, 0x40, 0x25, 0x10}, 7, true},
        /* 2: Valid with auth tag flag (flags=0x80, action=0x25, len=5) */
        {{0x4C, 0x00, 0x0F, 0x05, 0x80, 0x25, 0x01, 0x02, 0x03}, 9, true},
        /* 3: Valid multi-TLV packet (Nearby Info 0x10 followed by Nearby Action 0x0F) */
        {{0x4C, 0x00, 0x10, 0x02, 0x01, 0x02, 0x0F, 0x03, 0x40, 0x25, 0x00}, 11, true},
        /* 4: Truncated declared TLV length (declares 5, only 3 bytes remain) */
        {{0x4C, 0x00, 0x0F, 0x05, 0x40, 0x25, 0x00}, 7, false},
        /* 5: TLV length too short (< 3) */
        {{0x4C, 0x00, 0x0F, 0x02, 0x40, 0x25}, 6, false},
        /* 6: Wrong Nearby Action type (0x27 instead of 0x25) */
        {{0x4C, 0x00, 0x0F, 0x03, 0x40, 0x27, 0x00}, 7, false},
        /* 7: Trailing dangling single byte after valid TLV (malformed) */
        {{0x4C, 0x00, 0x0F, 0x03, 0x40, 0x25, 0x00, 0x01}, 8, false},
        /* 8: Auth tag bit 0x80 set, but length < 5 */
        {{0x4C, 0x00, 0x0F, 0x03, 0x80, 0x25, 0x00}, 7, false},
        /* 9: Non-Apple company ID (0x004D) */
        {{0x4D, 0x00, 0x0F, 0x03, 0x40, 0x25, 0x00}, 7, false},
        /* 10: Too short (< 2 bytes) */
        {{0x4C}, 1, false},
    };

    const size_t count = sizeof(cases) / sizeof(cases[0]);
    for (size_t i = 0; i < count; i++) {
        HHRecoveryAdvertisementInfo info;
        bool got = HHParseRecoveryAdvertisement(cases[i].bytes, cases[i].len, &info);
        if (got != cases[i].expectMatch) {
            return (int)(i + 1);
        }
    }

    /* Test NULL buffer safety */
    if (HHParseRecoveryAdvertisement(NULL, 0, NULL)) {
        return 101;
    }

    /* Test ServiceData valid & false-positive rejection */
    const uint8_t sdValid[] = {0x0F, 0x03, 0x40, 0x25, 0x00};
    const uint8_t sdFalsePos[] = {0x14, 0xC0, 0x02, 0x0F, 0x25, 0x00};
    if (!HHParseRecoveryServiceData(sdValid, sizeof(sdValid), NULL)) {
        return 102;
    }
    if (HHParseRecoveryServiceData(sdFalsePos, sizeof(sdFalsePos), NULL)) {
        return 103;
    }

    return 0;
}
