#ifndef PHOTOQR_QUIRC_H
#define PHOTOQR_QUIRC_H

#include "quirc.h"

static inline const uint8_t *photoqr_quirc_payload(const struct quirc_data *data) {
    return data->payload;
}

#endif
