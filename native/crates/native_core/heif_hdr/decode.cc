#include "ultrahdr_api.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>

extern "C" __attribute__((visibility("default"))) int immich_heif_hdr_decode(
    const uint8_t* input, size_t length, unsigned width, unsigned height, float* output) noexcept {
    try {
        auto decoder = std::unique_ptr<uhdr_codec_private_t, decltype(&uhdr_release_decoder)>(
            uhdr_create_decoder(), uhdr_release_decoder);
        if (!decoder) {
            return -1;
        }

        uhdr_compressed_image_t compressed{const_cast<uint8_t*>(input), length, length,
                                           UHDR_CG_UNSPECIFIED, UHDR_CT_UNSPECIFIED, UHDR_CR_UNSPECIFIED};
        auto* ctx = decoder.get();
        if (uhdr_dec_set_image(ctx, &compressed).error_code != UHDR_CODEC_OK ||
            uhdr_dec_set_out_img_format(ctx, UHDR_IMG_FMT_64bppRGBAHalfFloat).error_code != UHDR_CODEC_OK ||
            uhdr_dec_set_out_color_transfer(ctx, UHDR_CT_LINEAR).error_code != UHDR_CODEC_OK ||
            uhdr_dec_probe(ctx).error_code != UHDR_CODEC_OK) {
            return -1;
        }

        const auto gain_width = uhdr_dec_get_gainmap_width(ctx);
        const auto gain_height = uhdr_dec_get_gainmap_height(ctx);
        const auto* metadata = uhdr_dec_get_gainmap_metadata(ctx);
        if (uhdr_dec_get_image_width(ctx) != static_cast<int>(width) ||
            uhdr_dec_get_image_height(ctx) != static_cast<int>(height) ||
            gain_width <= 0 || gain_height <= 0 ||
            static_cast<uint64_t>(gain_width) * gain_height > static_cast<uint64_t>(width) * height ||
            !metadata || !std::isfinite(metadata->hdr_capacity_min) ||
            !std::isfinite(metadata->hdr_capacity_max) || metadata->hdr_capacity_min < 1.0f ||
            metadata->hdr_capacity_max <= 1.0f || metadata->hdr_capacity_max < metadata->hdr_capacity_min) {
            return -1;
        }
        for (int channel = 0; channel < 3; ++channel) {
            if (!std::isfinite(metadata->min_content_boost[channel]) ||
                !std::isfinite(metadata->max_content_boost[channel]) ||
                !std::isfinite(metadata->gamma[channel]) ||
                !std::isfinite(metadata->offset_sdr[channel]) ||
                !std::isfinite(metadata->offset_hdr[channel]) ||
                metadata->min_content_boost[channel] <= 0.0f ||
                metadata->max_content_boost[channel] < metadata->min_content_boost[channel] ||
                metadata->gamma[channel] <= 0.0f) {
                return -1;
            }
        }

        if (uhdr_decode(ctx).error_code != UHDR_CODEC_OK) {
            return -1;
        }
        const auto* decoded = uhdr_get_decoded_image(ctx);
        if (!decoded || !decoded->planes[0] || decoded->fmt != UHDR_IMG_FMT_64bppRGBAHalfFloat ||
            decoded->ct != UHDR_CT_LINEAR || decoded->w != width || decoded->h != height ||
            decoded->stride[0] < width) {
            return -1;
        }

        for (unsigned y = 0; y < height; ++y) {
            const auto* row = static_cast<const uint16_t*>(decoded->planes[0]) +
                              static_cast<size_t>(y) * decoded->stride[0] * 4;
            for (unsigned x = 0; x < width; ++x) {
                for (unsigned channel = 0; channel < 3; ++channel) {
                    _Float16 value;
                    std::memcpy(&value, &row[x * 4 + channel], sizeof(value));
                    const float sample = value;
                    if (!std::isfinite(sample)) {
                        return -1;
                    }
                    *output++ = sample;
                }
            }
        }
        return decoded->cg;
    } catch (...) {
        return -1;
    }
}
