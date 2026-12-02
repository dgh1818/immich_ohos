import { ImmichTags } from 'src/repositories/metadata.repository.js';
import { applyVideoFormatTags } from 'src/utils/video-format-tags.js';

describe(applyVideoFormatTags.name, () => {
  it('prefers the QuickTime creation date and falls back to creation_time', () => {
    const quickTimeDate = '2025:10:04 15:56:37';
    const fallbackDate = '2024:09:03 12:34:56';
    const quickTimeTags: Partial<ImmichTags> = {};
    const fallbackTags: Partial<ImmichTags> = {};

    applyVideoFormatTags(quickTimeTags, {
      'com.apple.quicktime.creationdate': quickTimeDate,
      creation_time: fallbackDate,
    });
    applyVideoFormatTags(fallbackTags, { creation_time: fallbackDate });

    expect(quickTimeTags.DateTimeOriginal).toBe(quickTimeDate);
    expect(fallbackTags.DateTimeOriginal).toBe(fallbackDate);
  });

  it('preserves video fields and reads QuickTime metadata before Android alternatives', () => {
    const tags: Partial<ImmichTags> = { ImageWidth: 1920 };
    applyVideoFormatTags(tags, {
      'com.apple.quicktime.location.ISO6709': '+31.2304+121.4737+10.000/',
      'com.apple.quicktime.make': 'DJI',
      'com.apple.quicktime.model': 'Model',
      'com.apple.quicktime.comment': 'description',
      'com.apple.quicktime.keywords': 'one; two; ',
      'com.apple.quicktime.software': 'firmware',
      'com.android.manufacturer': 'HUAWEI',
      'com.android.model': 'Phone',
    });
    expect(tags).toEqual({
      ImageWidth: 1920,
      GPSLatitude: 31.2304,
      GPSLongitude: 121.4737,
      Make: 'DJI',
      Model: 'Model',
      Description: 'description',
      Keywords: ['one', 'two'],
      Software: 'firmware',
    });
  });

  it('falls back to Android camera fields and ignores malformed values', () => {
    const tags: Partial<ImmichTags> = {};
    applyVideoFormatTags(tags, {
      'com.apple.quicktime.location.ISO6709': 'invalid',
      'com.apple.quicktime.creationdate': 'invalid',
      'com.apple.quicktime.model': 123,
      'com.android.manufacturer': 'HUAWEI',
      'com.android.model': 'Phone',
    });
    expect(tags).toEqual({ Make: 'HUAWEI', Model: 'Phone' });
    applyVideoFormatTags(tags);
    expect(tags).toEqual({ Make: 'HUAWEI', Model: 'Phone' });
  });
});
