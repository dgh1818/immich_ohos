import { ExifDateTime } from 'exiftool-vendored';
import { ImmichTags } from 'src/repositories/metadata.repository.js';

export function applyVideoFormatTags(tags: Partial<ImmichTags>, formatTags?: Record<string, string | number>) {
  if (!formatTags) {
    return;
  }

  const creationDate = formatTags['com.apple.quicktime.creationdate'] ?? formatTags['creation_time'];
  if (creationDate && typeof creationDate === 'string') {
    const exifDate = ExifDateTime.fromEXIF(creationDate);
    if (exifDate) {
      (tags as Record<string, unknown>)['DateTimeOriginal'] = creationDate;
    }
  }

  const location = formatTags['com.apple.quicktime.location.ISO6709'];
  if (location && typeof location === 'string') {
    const m = location.match(/^([+-]\d{2,3}\.?\d*)([+-]\d{2,3}\.?\d*)/);
    if (m) {
      tags.GPSLatitude = Number.parseFloat(m[1]);
      tags.GPSLongitude = Number.parseFloat(m[2]);
    }
  }

  const make = formatTags['com.apple.quicktime.make'];
  if (make && typeof make === 'string') {
    tags.Make = make;
  }
  const model = formatTags['com.apple.quicktime.model'];
  if (model && typeof model === 'string') {
    tags.Model = model;
  }

  if (!tags.Make) {
    const androidMake = formatTags['com.android.manufacturer'];
    if (androidMake && typeof androidMake === 'string') {
      tags.Make = androidMake;
    }
  }
  if (!tags.Model) {
    const androidModel = formatTags['com.android.model'];
    if (androidModel && typeof androidModel === 'string') {
      tags.Model = androidModel;
    }
  }

  const comment = formatTags['com.apple.quicktime.comment'];
  if (comment && typeof comment === 'string') {
    tags.Description = comment;
  }

  const keywords = formatTags['com.apple.quicktime.keywords'];
  if (keywords && typeof keywords === 'string') {
    tags.Keywords = keywords
      .split(';')
      .map((k) => k.trim())
      .filter(Boolean);
  }

  const software = formatTags['com.apple.quicktime.software'];
  if (software && typeof software === 'string') {
    (tags as Record<string, unknown>)['Software'] = software;
  }
}
