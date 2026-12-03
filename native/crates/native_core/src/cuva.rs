use codecs::color::TransferCharacteristics;
use moxcms::{ColorProfile, DataColorSpace};
use rs_vips::enums::{BandFormat, FailOn, Interpretation};
use rs_vips::voption::{Setter, VOption};
use rs_vips::{VipsImage as Image, VipsInterpolate};

use crate::colour::{self, Linear, Profile};
use crate::vips::{self, Error, Result};

const MAX_JPEG_BYTES: usize = 64 * 1024 * 1024;
const MAX_PAIR_PIXELS: i64 = 32_000_000;
const MIN_GAIN: f64 = 0.5325;
const KERNEL_PEAK_NITS: f64 = 1000.0;
const SRGB_TO_BT2020: [f64; 9] = [
    0.6274039, 0.32928304, 0.04331307, 0.06909729, 0.9195404, 0.01136232, 0.01639144, 0.08801331,
    0.89559525,
];
const P3_TO_BT2020: [f64; 9] = [
    0.75387372,
    0.19866973,
    0.04754675,
    0.04576571,
    0.94169315,
    0.01251143,
    -0.00121094,
    0.01759109,
    0.98356583,
];

pub(crate) fn open_pair(base: &[u8], gainmap: &[u8], strict: bool) -> Result<(Image, Image)> {
    if base.len().saturating_add(gainmap.len()) > MAX_JPEG_BYTES {
        return Err(Error("legacy CUVA JPEG pair exceeds 64 MiB".into()));
    }
    vips::init()?;
    let fail_on = if strict { FailOn::Error } else { FailOn::None };
    let open = |jpeg: &[u8], name| {
        Image::jpegload_buffer_with_opts(
            jpeg,
            VOption::new()
                .set("memory", true)
                .set("autorotate", false)
                .set("unlimited", false)
                .set("fail_on", fail_on as i32),
        )
        .map_err(|error| Error(format!("legacy CUVA {name} JPEG: {}", Error::from(error))))
    };
    let base = open(base, "base")?;
    let gainmap = open(gainmap, "gain map")?;
    let pixels = |image: &Image| i64::from(image.get_width()) * i64::from(image.get_height());
    if pixels(&base) + pixels(&gainmap) > MAX_PAIR_PIXELS {
        return Err(Error("legacy CUVA JPEG pair exceeds 32 megapixels".into()));
    }
    if gainmap.get_width() < 2 || gainmap.get_height() < 2 {
        return Err(Error("legacy CUVA gain map must be at least 2×2".into()));
    }
    if base.get_format()? != BandFormat::Uchar
        || base.get_bands() != 3
        || base.get_interpretation()? != Interpretation::Srgb
    {
        return Err(Error("legacy CUVA base must be an 8-bit RGB JPEG".into()));
    }
    Ok((base, gainmap))
}

fn srgb_eotf(value: f32) -> f32 {
    if value <= 0.04045 {
        value / 12.92
    } else {
        ((value + 0.055) / 1.055).powf(2.4)
    }
}

fn base_gamut(base: &Image) -> Result<Profile> {
    let unsupported =
        || Error("legacy CUVA base requires sRGB or Display P3 with sRGB curves".into());
    if colour::cicp(base)?.is_some() {
        return Err(unsupported());
    }
    if base.get_typeof("icc-profile-data")? == 0 {
        return Ok(Profile::Srgb);
    }
    let icc = colour::matrix_shaper(base)?
        .filter(|icc| icc.color_space == DataColorSpace::Rgb && icc.lut_a_to_b_saturation.is_none())
        .ok_or_else(unsupported)?;
    if icc.cicp.is_some_and(|cicp| {
        !matches!(
            cicp.transfer_characteristics,
            TransferCharacteristics::Srgb | TransferCharacteristics::Unspecified
        )
    }) {
        return Err(unsupported());
    }
    for curve in [&icc.red_trc, &icc.green_trc, &icc.blue_trc] {
        let curve = curve
            .as_ref()
            .and_then(|curve| curve.make_linear_evaluator().ok())
            .ok_or_else(unsupported)?;
        if !(0..=255).all(|code| {
            let value = code as f32 / 255.0;
            (curve.evaluate_value(value) - srgb_eotf(value)).abs() <= 0.002
        }) {
            return Err(unsupported());
        }
    }
    [Profile::Srgb, Profile::P3]
        .into_iter()
        .find(|profile| {
            icc.transform_matrix(&profile.colorimetry())
                .v
                .iter()
                .enumerate()
                .all(|(i, row)| {
                    row.iter()
                        .enumerate()
                        .all(|(j, value)| (value - f64::from(u8::from(i == j))).abs() <= 0.01)
                })
        })
        .ok_or_else(unsupported)
}

fn sample_axis(input: i32, output: i32) -> Vec<f32> {
    let scale = input as f32 / output as f32;
    (0..output)
        .map(|pixel| {
            let position = (pixel as f32 + 0.5) * scale - 0.5;
            let floor = position.floor();
            let anchor = (floor as i32).clamp(0, input - 2);
            let left_weight = 1.0 - (position - floor);
            let exponent = f32::from_bits(left_weight.to_bits() & 0x7f80_0000);
            let half_step = exponent.max(2.0_f32.powi(-14)) / 1024.0;
            let left_weight = (left_weight / half_step).round_ties_even() * half_step;
            anchor as f32 + (1.0 - left_weight)
        })
        .collect()
}

fn sample_gain(map: &Image, width: i32, height: i32) -> Result<Image> {
    let luma = match (
        map.get_format()?,
        map.get_interpretation()?,
        map.get_bands(),
    ) {
        (BandFormat::Uchar, Interpretation::BW, 1) => map.cast(BandFormat::Float)?,
        (BandFormat::Uchar, Interpretation::Srgb, 3) => map
            .recomb(&Image::new_matrix_from_array(3, 1, &[0.299, 0.587, 0.114])?)?
            .linear(&[1.0], &[0.5])?
            .cast(BandFormat::Uchar)?
            .cast(BandFormat::Float)?,
        _ => {
            return Err(Error(
                "legacy CUVA gain map must be an 8-bit gray or RGB JPEG".into(),
            ));
        }
    };
    let x = vips::owned(
        sample_axis(map.get_width(), width),
        width,
        1,
        1,
        BandFormat::Float,
    )?;
    let y = vips::owned(
        sample_axis(map.get_height(), height),
        1,
        height,
        1,
        BandFormat::Float,
    )?;
    let index = Image::bandjoin(&[x.replicate(1, height)?, y.replicate(width, 1)?])?;
    let bilinear = VipsInterpolate::new_from_name("bilinear")?;
    Ok(luma.mapim_with_opts(&index, VOption::new().set("interpolate", &bilinear))?)
}

pub(crate) fn restore(base: &Image, gainmap: &Image) -> Result<Linear> {
    let matrix = match base_gamut(base)? {
        Profile::Srgb => SRGB_TO_BT2020,
        Profile::P3 => P3_TO_BT2020,
    };
    let rgb8_to_rgb16 = f64::from(u16::MAX) / f64::from(u8::MAX);
    let gain = sample_gain(gainmap, base.get_width(), base.get_height())?.linear(
        &[(1.0 - MIN_GAIN) * rgb8_to_rgb16 / f64::from(u8::MAX)],
        &[MIN_GAIN * rgb8_to_rgb16],
    )?;
    let table = (0..=u16::MAX)
        .map(|code| srgb_eotf(f32::from(code) / f32::from(u16::MAX)))
        .collect();
    let eotf = vips::owned(table, 1 << 16, 1, 1, BandFormat::Float)?;
    let restored = base
        .multiply(&gain)?
        .linear(&[1.0], &[0.5])?
        .cast(BandFormat::Ushort)?
        .maplut(&eotf)?
        .recomb(&Image::new_matrix_from_array(3, 3, &matrix)?)?
        .clamp_with_opts(VOption::new().set("min", 0.0).set("max", 1.0))?
        .linear(&[KERNEL_PEAK_NITS / colour::REFERENCE_WHITE_NITS], &[0.0])?
        .copy_with_opts(VOption::new().set("interpretation", Interpretation::Scrgb as i32))?;
    Ok(Linear::with_primaries(restored, ColorProfile::new_bt2020()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cuva_bilinear_keeps_the_fraction_at_both_edges() {
        vips::init().unwrap();
        let map = vips::owned(vec![0_u8, 64, 128, 192], 2, 2, 1, BandFormat::Uchar)
            .unwrap()
            .copy_with_opts(VOption::new().set("interpretation", Interpretation::BW as i32))
            .unwrap();
        let gain = sample_gain(&map, 4, 4).unwrap();
        assert_eq!(gain.getpoint(0, 0).unwrap(), [144.0]);
        assert_eq!(gain.getpoint(3, 3).unwrap(), [48.0]);
    }

    #[test]
    fn cuva_rgb_gain_is_bt601_luma() {
        vips::init().unwrap();
        let map = vips::owned([255_u8, 0, 0].repeat(4), 2, 2, 3, BandFormat::Uchar)
            .unwrap()
            .copy_with_opts(VOption::new().set("interpretation", Interpretation::Srgb as i32))
            .unwrap();
        let gain = sample_gain(&map, 4, 4).unwrap();
        assert_eq!(gain.getpoint(0, 0).unwrap(), [76.0]);
    }

    #[test]
    fn cuva_p3_uses_the_kernel_matrix_and_clips_in_bt2020() {
        vips::init().unwrap();
        let mut base = vips::owned(vec![255_u8, 0, 0], 1, 1, 3, BandFormat::Uchar).unwrap();
        base.set_blob_copy("icc-profile-data", &Image::profile_load("p3").unwrap())
            .unwrap();
        let gain = vips::owned(vec![255_u8; 4], 2, 2, 1, BandFormat::Uchar)
            .unwrap()
            .copy_with_opts(VOption::new().set("interpretation", Interpretation::BW as i32))
            .unwrap();
        let restored = restore(&base, &gain).unwrap();
        let actual = restored.image().getpoint(0, 0).unwrap();
        let expected = [0.75387372, 0.04576571, 0.0];
        for (actual, expected) in actual.iter().zip(expected) {
            assert!((actual - expected * 1000.0 / 203.0).abs() < 0.0001);
        }
    }
}
