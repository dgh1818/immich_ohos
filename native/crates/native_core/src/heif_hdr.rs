use std::fs::File;
use std::io::Read;

use moxcms::ColorProfile;
use rs_vips::VipsImage as Image;
use rs_vips::enums::{BandFormat, Interpretation};
use rs_vips::voption::{Setter, VOption};

use crate::colour::Linear;
use crate::io::Source;
use crate::vips::{self, Result};

const MAX_INPUT_BYTES: u64 = 64 * 1024 * 1024;
const MAX_PIXELS: usize = 32 * 1024 * 1024;

unsafe extern "C" {
    fn immich_heif_hdr_decode(
        input: *const u8,
        length: usize,
        width: u32,
        height: u32,
        output: *mut f32,
    ) -> std::ffi::c_int;
}

pub(crate) fn restore(source: Source, base: &Image) -> Result<Option<Linear>> {
    let Source::File(path) = source else {
        return Ok(None);
    };
    if base.hasalpha() || base.get_string("vips-loader").ok().as_deref() != Some("heifload") {
        return Ok(None);
    }

    let (width, height) = (base.get_width(), base.get_height());
    let Some(pixels) = (width as usize).checked_mul(height as usize) else {
        return Ok(None);
    };
    if width <= 0 || height <= 0 || pixels > MAX_PIXELS {
        return Ok(None);
    }

    let mut input = Vec::new();
    if File::open(path)
        .and_then(|file| file.take(MAX_INPUT_BYTES + 1).read_to_end(&mut input))
        .is_err()
        || input.len() as u64 > MAX_INPUT_BYTES
        || input.get(4..8) != Some(b"ftyp")
    {
        return Ok(None);
    }

    let samples = pixels * 3;
    let mut rgb = Vec::new();
    if rgb.try_reserve_exact(samples).is_err() {
        return Ok(None);
    }
    // SAFETY: input stays alive for the call and rgb has room for exactly width * height * 3 floats.
    let gamut = unsafe {
        immich_heif_hdr_decode(
            input.as_ptr(),
            input.len(),
            width as u32,
            height as u32,
            rgb.as_mut_ptr(),
        )
    };
    let primaries = match gamut {
        0 => ColorProfile::new_srgb(),
        1 => ColorProfile::new_display_p3(),
        2 => ColorProfile::new_bt2020(),
        _ => return Ok(None),
    };
    // SAFETY: a supported gamut return means the decoder initialized all RGB samples.
    unsafe { rgb.set_len(samples) };
    let image = vips::owned(rgb, width, height, 3, BandFormat::Float)?
        .copy_with_opts(VOption::new().set("interpretation", Interpretation::Scrgb as i32))?;
    Ok(Some(Linear::with_primaries(image, primaries)))
}
