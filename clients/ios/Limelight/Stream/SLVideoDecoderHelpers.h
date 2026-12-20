#ifndef SLVideoDecoderHelpers_h
#define SLVideoDecoderHelpers_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static inline bool SLVideoShouldResetParameterSets(bool hasFrameNumber,
                                                   int lastFrameNumber,
                                                   int currentFrameNumber) {
    return hasFrameNumber && (lastFrameNumber != currentFrameNumber);
}

static inline bool SLVideoShouldReinitializeDisplayLayer(int oldWidth,
                                                         int oldHeight,
                                                         int newWidth,
                                                         int newHeight,
                                                         bool layerFailed) {
    if (layerFailed) {
        return true;
    }
    return (newWidth > 0 && newHeight > 0) &&
           (oldWidth != newWidth || oldHeight != newHeight);
}

static inline int SLVideoParameterSetStartCodeLength(const uint8_t *data, int length) {
    if (data == NULL || length < 4) {
        return 0;
    }
    if (data[0] == 0x00 && data[1] == 0x00 && data[2] == 0x01) {
        return 3;
    }
    if (length >= 5 && data[0] == 0x00 && data[1] == 0x00 && data[2] == 0x00 && data[3] == 0x01) {
        return 4;
    }
    return 0;
}

static inline bool SLVideoHasParameterSets(size_t count) {
    return count > 0;
}

#endif /* SLVideoDecoderHelpers_h */
