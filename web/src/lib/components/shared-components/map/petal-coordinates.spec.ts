import {
  createPetalCoordinateConverter,
  createPetalRegionPredicate,
} from '#lib/components/shared-components/map/petal-coordinates.ts';
import type { PetalPoint } from '#lib/components/shared-components/map/petal-map-sdk.ts';
import { describe, expect, it, vi } from 'vitest';

// Shanghai control pair from eviltransform's WGS84 → GCJ02 reference implementation.
const shanghaiWgs84 = Object.freeze({ lat: 31.2304, lng: 121.4737 });
const shanghaiDisplay = { lat: 31.228457705, lng: 121.478223136 };
const outsideRegion = [
  { lat: 37.5512, lng: 126.9882 }, // Seoul
  { lat: 21.0243, lng: 105.8578 }, // Hanoi
  { lat: 25.0339, lng: 121.5645 }, // Taipei
  { lat: 48.8566, lng: 362.3522 }, // Paris in a wrapped world copy
];

function regionFromGeometries(geometries: object[]) {
  return createPetalRegionPredicate(JSON.stringify(geometries));
}

describe('Petal conversion region', () => {
  const mainland = {
    type: 'Polygon',
    coordinates: [
      [
        [0, 0],
        [10, 0],
        [10, 10],
        [6, 10],
        [6, 6],
        [4, 6],
        [4, 10],
        [0, 10],
        [0, 0],
      ],
      [
        [1, 1],
        [1, 3],
        [3, 3],
        [3, 1],
        [1, 1],
      ],
      [
        [7, 1],
        [9, 1],
        [8, 3],
        [7, 1],
      ],
    ],
  };

  it('respects concavity and excludes hole interiors while including ring edges and vertices', () => {
    const contains = regionFromGeometries([mainland]);

    expect(contains({ lng: 5, lat: 5 })).toBe(true);
    expect(contains({ lng: 5, lat: 8 })).toBe(false); // In the exterior bounding box, between the arms.
    expect(contains({ lng: 2, lat: 2 })).toBe(false);
    expect(contains({ lng: 8, lat: 2 })).toBe(false);
    expect(contains({ lng: 5, lat: 0 })).toBe(true); // Horizontal exterior edge.
    expect(contains({ lng: 4, lat: 6 })).toBe(true); // Exterior vertex.
    expect(contains({ lng: 1, lat: 2 })).toBe(true); // Hole edge.
    expect(contains({ lng: 7.5, lat: 2 })).toBe(true); // Diagonal hole edge.
  });

  it('takes the union of all polygons, including islands and other polygons inside a hole', () => {
    const contains = regionFromGeometries([
      mainland,
      {
        type: 'MultiPolygon',
        coordinates: [
          [
            [
              [1.5, 1.5],
              [2.5, 1.5],
              [2, 2.5],
              [1.5, 1.5],
            ],
          ],
          [
            [
              [20, 0],
              [22, 0],
              [21, 2],
              [20, 0],
            ],
          ],
        ],
      },
    ]);

    expect(contains({ lng: 2, lat: 2 })).toBe(true);
    expect(contains({ lng: 21, lat: 1 })).toBe(true);
    expect(contains({ lng: 381, lat: 1 })).toBe(true);
    expect(contains({ lng: 15, lat: 1 })).toBe(false);
    expect(contains({ lng: 20.25, lat: 1 })).toBe(false); // In the island bounding box, outside the triangle.
    expect(contains({ lng: 21, lat: NaN })).toBe(false);
  });

  it('matches either longitude representation of the antimeridian', () => {
    const contains = regionFromGeometries([
      {
        type: 'Polygon',
        coordinates: [
          [
            [178, 0],
            [180, 0],
            [180, 2],
            [178, 2],
            [178, 0],
          ],
        ],
      },
    ]);

    expect(contains({ lng: 180, lat: 1 })).toBe(true);
    expect(contains({ lng: -180, lat: 1 })).toBe(true);
    expect(contains({ lng: -179.999, lat: 1 })).toBe(false);
  });

  it('rejects invalid and empty regions so the caller can fall back', () => {
    expect(() => createPetalRegionPredicate('[')).toThrow(SyntaxError);
    expect(() => createPetalRegionPredicate('{}')).toThrow(/array/);
    expect(() => createPetalRegionPredicate('[]')).toThrow(/non-empty/);
    expect(() => regionFromGeometries([{ type: 'Point', coordinates: [0, 0] }])).toThrow(/Polygon/);
    expect(() =>
      regionFromGeometries([
        {
          type: 'Polygon',
          coordinates: [
            [
              [0, 0],
              [1, 0],
              [1, 1],
              [0, 1],
            ],
          ],
        },
      ]),
    ).toThrow(/must be closed/);
    expect(() =>
      regionFromGeometries([
        {
          type: 'Polygon',
          coordinates: [
            [
              [0, 0],
              [181, 0],
              [1, 1],
              [0, 0],
            ],
          ],
        },
      ]),
    ).toThrow(/invalid.*position/i);
  });
});

describe('Petal display coordinates', () => {
  it('delegates the Shanghai control point and skips locations outside the caller region', () => {
    // This stand-in would shift every point it receives, including the excluded cities.
    const convert = vi.fn((points: PetalPoint[]) =>
      points.map(({ lat, lng }) => ({
        lat: shanghaiDisplay.lat + (lat - shanghaiWgs84.lat),
        lng: shanghaiDisplay.lng + (lng - shanghaiWgs84.lng),
      })),
    );
    const contains = regionFromGeometries([
      {
        type: 'Polygon',
        coordinates: [
          [
            [120, 30],
            [123, 30],
            [121.5, 32],
            [120, 30],
          ],
        ],
      },
    ]);
    const coordinates = createPetalCoordinateConverter({ convert }, contains);

    expect(coordinates.toDisplay([outsideRegion[0], shanghaiWgs84, ...outsideRegion.slice(1)])).toEqual([
      outsideRegion[0],
      shanghaiDisplay,
      ...outsideRegion.slice(1),
    ]);
    expect(coordinates.toDisplay(outsideRegion)).toEqual(outsideRegion);
    expect(coordinates.toDisplay([])).toEqual([]);
    expect(convert).toHaveBeenCalledExactlyOnceWith([shanghaiWgs84]);
  });

  it('batches conversions while retaining order and skipped points', () => {
    const convert = vi.fn((points: PetalPoint[]) => {
      if (points.length > 512) {
        return null;
      }
      return points.map(({ lat, lng }) => ({ lat, lng: lng + 0.005 }));
    });
    const coordinates = createPetalCoordinateConverter({ convert }, ({ lat }) => lat === 30);
    const points = Array.from({ length: 514 }, (_, index) =>
      index === 200 ? outsideRegion[0] : { lat: 30, lng: 120 + index / 1000 },
    );

    expect(coordinates.toDisplay(points)).toEqual(
      points.map(({ lat, lng }) => ({ lat, lng: lat === 30 ? lng + 0.005 : lng })),
    );
    expect(convert.mock.calls.map(([batch]) => batch.length)).toEqual([512, 1]);
  });

  it('uses canonical longitudes while keeping the world copy across the antimeridian', () => {
    const convert = vi.fn(() => [{ lat: 0, lng: -179.997 }]);
    const needsConversion = vi.fn(() => true);
    const coordinates = createPetalCoordinateConverter({ convert }, needsConversion);
    const [display] = coordinates.toDisplay([{ lat: 0, lng: 539.999 }]);

    expect(display.lng).toBeCloseTo(540.003, 9);
    expect(convert).toHaveBeenCalledExactlyOnceWith([{ lat: 0, lng: expect.closeTo(179.999, 9) }]);
    expect(needsConversion).toHaveBeenCalledExactlyOnceWith({ lat: 0, lng: expect.closeTo(179.999, 9) });
  });

  it.each([
    { lat: 90.001, lng: 0 },
    { lat: -90.001, lng: 0 },
    { lat: NaN, lng: 0 },
    { lat: 0, lng: Infinity },
  ])('rejects invalid coordinates before any SDK call (%j)', (point) => {
    const convert = vi.fn();
    const coordinates = createPetalCoordinateConverter({ convert }, () => true);

    expect(() => coordinates.toDisplay([shanghaiWgs84, point])).toThrow(RangeError);
    expect(convert).not.toHaveBeenCalled();
  });

  it.each([
    { output: null },
    { output: [] },
    { output: [{ lat: NaN, lng: 121 }] },
    { output: [{ lat: 31, lng: 181 }] },
  ])('rejects malformed SDK output ($output)', ({ output }) => {
    const coordinates = createPetalCoordinateConverter({ convert: () => output }, () => true);

    expect(() => coordinates.toDisplay([shanghaiWgs84])).toThrow(/Huawei coordinate converter returned an invalid/);
  });

  it('propagates a thrown SDK error', () => {
    const error = new Error('SDK unavailable');
    const coordinates = createPetalCoordinateConverter(
      {
        convert() {
          throw error;
        },
      },
      () => true,
    );

    expect(() => coordinates.toDisplay([shanghaiWgs84])).toThrow(error);
  });
});
