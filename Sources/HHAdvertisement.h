#ifndef HH_ADVERTISEMENT_H
#define HH_ADVERTISEMENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool isAppleManufacturer;
    bool isRecoveryAdvertisement;
    uint8_t actionFlags;
    uint8_t actionType;
    uint8_t actionLength;
    uint8_t tlvCount;
} HHRecoveryAdvertisementInfo;

/// Strictly parses Apple Manufacturer Data (Company ID 0x004C) for Nearby Action
/// TLV 0x0F with Nearby Recovery action type 0x25 (37).
/// Returns true if and only if the payload is a valid Nearby Recovery advertisement.
bool HHParseRecoveryAdvertisement(const uint8_t *bytes,
                                  size_t length,
                                  HHRecoveryAdvertisementInfo *outInfo);

/// Parses raw ServiceData payload bytes for an embedded Apple Nearby Recovery
/// TLV (0x0F, len >= 3, action 0x25) on strict byte boundaries (no hex-string matching).
bool HHParseRecoveryServiceData(const uint8_t *bytes,
                                size_t length,
                                HHRecoveryAdvertisementInfo *outInfo);

/// Runs deterministic offline parser boundary/filter self-tests.
/// Returns 0 on pass, non-zero failing test index on failure.
int HHAdvertisementRunSelfTests(void);

#ifdef __cplusplus
}
#endif

#endif /* HH_ADVERTISEMENT_H */
