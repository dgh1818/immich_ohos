#include <array>
#include <cmath>
#include <memory>

#include <lcms2.h>

namespace {

using IccProfile = std::unique_ptr<void, decltype(&cmsCloseProfile)>;

bool matches_rgb_profile(cmsHPROFILE source, cmsHPROFILE reference) {
    constexpr double tolerance = 1.0 / 1024;
    for (const auto tag : {cmsSigRedColorantTag, cmsSigGreenColorantTag, cmsSigBlueColorantTag,
                           cmsSigMediaWhitePointTag}) {
        const auto* a = static_cast<const cmsCIEXYZ*>(cmsReadTag(source, tag));
        const auto* b = static_cast<const cmsCIEXYZ*>(cmsReadTag(reference, tag));
        if (!a || !b || !(std::abs(a->X - b->X) <= tolerance) ||
            !(std::abs(a->Y - b->Y) <= tolerance) || !(std::abs(a->Z - b->Z) <= tolerance)) {
            return false;
        }
    }
    for (const auto tag : {cmsSigRedTRCTag, cmsSigGreenTRCTag, cmsSigBlueTRCTag}) {
        const auto* a = static_cast<const cmsToneCurve*>(cmsReadTag(source, tag));
        const auto* b = static_cast<const cmsToneCurve*>(cmsReadTag(reference, tag));
        if (!a || !b) {
            return false;
        }
        for (int code = 0; code < 256; ++code) {
            const float x = code / 255.0f;
            if (!(std::abs(cmsEvalToneCurveFloat(a, x) - cmsEvalToneCurveFloat(b, x)) <= tolerance)) {
                return false;
            }
        }
    }
    return true;
}

bool heif_icc_gamut(heif_image_handle* base, uhdr_color_gamut_t& gamut) {
    const auto size = heif_image_handle_get_raw_color_profile_size(base);
    if (size == 0) {
        return true;
    }

    std::array<uint8_t, 65536> buffer;
    if (size > buffer.size() ||
        heif_image_handle_get_raw_color_profile(base, buffer.data()).code != heif_error_Ok) {
        return false;
    }

    const IccProfile source(cmsOpenProfileFromMem(buffer.data(), size), cmsCloseProfile);
    if (!source || cmsGetColorSpace(source.get()) != cmsSigRgbData ||
        cmsGetPCS(source.get()) != cmsSigXYZData || !cmsIsMatrixShaper(source.get())) {
        return false;
    }
    for (const auto tag : {cmsSigAToB0Tag, cmsSigAToB1Tag, cmsSigAToB2Tag,
                           cmsSigDToB0Tag, cmsSigDToB1Tag, cmsSigDToB2Tag, cmsSigDToB3Tag}) {
        if (cmsIsTag(source.get(), tag)) {
            return false;
        }
    }

    const IccProfile srgb(cmsCreate_sRGBProfile(), cmsCloseProfile);
    if (!srgb) {
        return false;
    }
    if (matches_rgb_profile(source.get(), srgb.get())) {
        gamut = UHDR_CG_BT_709;
        return true;
    }

    cmsCIExyY white{0.3127, 0.3290, 1.0};
    cmsCIExyYTRIPLE primaries{{0.680, 0.320, 1.0}, {0.265, 0.690, 1.0}, {0.150, 0.060, 1.0}};
    auto* curve = static_cast<cmsToneCurve*>(cmsReadTag(srgb.get(), cmsSigRedTRCTag));
    if (!curve) {
        return false;
    }
    cmsToneCurve* curves[]{curve, curve, curve};
    const IccProfile p3(cmsCreateRGBProfile(&white, &primaries, curves), cmsCloseProfile);
    if (p3 && matches_rgb_profile(source.get(), p3.get())) {
        gamut = UHDR_CG_DISPLAY_P3;
        return true;
    }
    return false;
}

}
