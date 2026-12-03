import { describe, expect, it } from 'vitest';
import { extractCuvaGainmap, extractLegacyGainmap } from 'src/utils/hdr-gainmap.js';

const marker = (id: number, data: Buffer) => {
  const length = data.length + 2;
  return Buffer.concat([Buffer.from([0xff, id, length >> 8, length & 0xff]), data]);
};

const image = (...segments: Buffer[]) =>
  Buffer.concat([
    Buffer.from([0xff, 0xd8]),
    ...segments,
    Buffer.from([0xff, 0xda, 0, 2, 0x11, 0xff, 0, 0xd9, 0x22, 0xff, 0xd9]),
  ]);

describe('CUVA gain map extraction', () => {
  it('keeps embedded JPEG markers and stuffed scan data inside the correct images', () => {
    const primary = Buffer.alloc(20);
    primary.write('ITUT35');
    primary[11] = 2;
    primary[12] = 1;
    const embedded = marker(0xe1, Buffer.from([0xff, 0xd8, 0xff, 0xd9]));
    const firstLength = image(embedded, marker(0xe5, primary)).length;
    primary.writeUInt32BE(firstLength, 16);
    const first = image(embedded, marker(0xe5, primary));
    const secondary = Buffer.alloc(50);
    secondary.write('ITUT35');
    const second = image(marker(0xe5, secondary));
    const combined = Buffer.concat([first, second]);

    expect(extractCuvaGainmap(combined)).toEqual({ type: 'cuva', sdrImage: first, gainmapImage: second });
    expect(extractLegacyGainmap(combined)).toEqual({ type: 'cuva', sdrImage: first, gainmapImage: second });
  });

  it('rejects a truncated or invalid gain map offset', () => {
    const primary = Buffer.alloc(20);
    primary.write('ITUT35');
    primary[11] = 2;
    primary[12] = 1;
    primary.writeUInt32BE(999, 16);
    expect(extractCuvaGainmap(image(marker(0xe5, primary)))).toBeNull();
    expect(extractCuvaGainmap(Buffer.from([0xff, 0xd8, 0xff, 0xe5, 0, 20]))).toBeNull();
  });
});
