#ifndef KRDESK_OPUS_H
#define KRDESK_OPUS_H
#include <opus.h>

static inline int krdesk_opus_set_bitrate(OpusEncoder *encoder, int bitrate) {
    return opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
}

static inline int krdesk_opus_packet_samples(const unsigned char *data, int length) {
    return opus_packet_get_nb_samples(data, length, 48000);
}
#endif
