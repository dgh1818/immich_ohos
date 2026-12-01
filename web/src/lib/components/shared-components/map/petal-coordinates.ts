import type { PetalMapSdk, PetalPoint } from '#lib/components/shared-components/map/petal-map-sdk.ts';

const MAX_BATCH_SIZE = 512;

interface Bounds {
  minLng: number;
  minLat: number;
  maxLng: number;
  maxLat: number;
}

interface RegionRing {
  bounds: Bounds;
  vertices: [lng: number, lat: number][];
  latitudeBuckets: number[][];
}

function wrapLongitude(lng: number): number {
  const wrapped = lng % 360;
  return wrapped >= 180 ? wrapped - 360 : wrapped < -180 ? wrapped + 360 : wrapped;
}

function isValidPoint(point: Readonly<PetalPoint> | undefined): point is Readonly<PetalPoint> {
  return !!point && Number.isFinite(point.lat) && Math.abs(point.lat) <= 90 && Number.isFinite(point.lng);
}

function emptyBounds(): Bounds {
  return { minLng: Infinity, minLat: Infinity, maxLng: -Infinity, maxLat: -Infinity };
}

function extendBounds(bounds: Bounds, lng: number, lat: number) {
  bounds.minLng = Math.min(bounds.minLng, lng);
  bounds.minLat = Math.min(bounds.minLat, lat);
  bounds.maxLng = Math.max(bounds.maxLng, lng);
  bounds.maxLat = Math.max(bounds.maxLat, lat);
}

function inBounds({ minLng, minLat, maxLng, maxLat }: Bounds, lng: number, lat: number): boolean {
  return lng >= minLng && lng <= maxLng && lat >= minLat && lat <= maxLat;
}

function latitudeBucket({ minLat, maxLat }: Bounds, count: number, lat: number): number {
  return count === 1 ? 0 : Math.min(count - 1, Math.floor(((lat - minLat) / (maxLat - minLat)) * count));
}

function prepareRing(positions: unknown): RegionRing {
  if (!Array.isArray(positions) || positions.length < 4) {
    throw new Error('Invalid Petal region ring');
  }

  const bounds = emptyBounds();
  const vertices = Array.from(positions, (position: unknown): [number, number] => {
    if (!Array.isArray(position)) {
      throw new TypeError('Invalid Petal region position');
    }
    const [lng, lat] = position;
    if (typeof lng !== 'number' || typeof lat !== 'number' || !isValidPoint({ lng, lat }) || Math.abs(lng) > 180) {
      throw new Error('Invalid Petal region position');
    }
    extendBounds(bounds, lng, lat);
    return [lng, lat];
  });
  const [firstLng, firstLat] = vertices[0];
  const last = vertices.at(-1);
  if (firstLng !== last?.[0] || firstLat !== last[1]) {
    throw new Error('Petal region ring must be closed');
  }

  const bucketCount = bounds.minLat === bounds.maxLat ? 1 : Math.min(128, Math.ceil((vertices.length - 1) / 32));
  const latitudeBuckets = Array.from({ length: bucketCount }, (): number[] => []);
  for (let index = 1; index < vertices.length; index++) {
    const start = latitudeBucket(bounds, bucketCount, vertices[index - 1][1]);
    const end = latitudeBucket(bounds, bucketCount, vertices[index][1]);
    // Index both endpoints so edges on a bucket boundary still participate in the boundary check.
    for (let bucket = Math.min(start, end); bucket <= Math.max(start, end); bucket++) {
      latitudeBuckets[bucket].push(index);
    }
  }
  return { bounds, vertices, latitudeBuckets };
}

function locateInRing(
  { bounds, vertices, latitudeBuckets }: RegionRing,
  lng: number,
  lat: number,
): 'outside' | 'inside' | 'boundary' {
  if (!inBounds(bounds, lng, lat)) {
    return 'outside';
  }

  let inside = false;
  for (const index of latitudeBuckets[latitudeBucket(bounds, latitudeBuckets.length, lat)]) {
    const [startLng, startLat] = vertices[index - 1];
    const [endLng, endLat] = vertices[index];
    const maxLat = Math.max(startLat, endLat);
    if (lat < Math.min(startLat, endLat) || lat > maxLat) {
      continue;
    }

    const cross = (endLng - startLng) * (lat - startLat) - (endLat - startLat) * (lng - startLng);
    if (cross === 0 && lng >= Math.min(startLng, endLng) && lng <= Math.max(startLng, endLng)) {
      return 'boundary';
    }
    // Count intersections with an eastward ray. Include only one endpoint of each edge.
    if (lat < maxLat && (endLat > startLat ? cross > 0 : cross < 0)) {
      inside = !inside;
    }
  }
  return inside ? 'inside' : 'outside';
}

/**
Builds a WGS84 predicate from the server's JSON array of GeoJSON Polygon and MultiPolygon geometries.
Exterior and hole boundaries are included. Hole interiors are excluded unless covered
by another polygon. Geometries at the antimeridian must already be split per RFC 7946.
*/
export function createPetalRegionPredicate(coordinateRegion: string): (point: Readonly<PetalPoint>) => boolean {
  const geometries: unknown = JSON.parse(coordinateRegion);
  if (!Array.isArray(geometries) || geometries.length === 0) {
    throw new TypeError('Expected a non-empty array of Petal region geometries');
  }

  const bounds = emptyBounds();
  const polygons: { outer: RegionRing; holes: RegionRing[] }[] = [];
  function addPolygon(rings: unknown) {
    if (!Array.isArray(rings) || rings.length === 0) {
      throw new Error('Petal region polygon must have an exterior ring');
    }
    const [outer, ...holes] = Array.from(rings, prepareRing);
    const { minLng, minLat, maxLng, maxLat } = outer.bounds;
    extendBounds(bounds, minLng, minLat);
    extendBounds(bounds, maxLng, maxLat);
    polygons.push({ outer, holes });
  }

  for (const geometry of geometries as unknown[]) {
    if (!geometry || typeof geometry !== 'object' || !('type' in geometry) || !('coordinates' in geometry)) {
      throw new Error('Invalid Petal region geometry');
    }
    if (geometry.type === 'Polygon') {
      addPolygon(geometry.coordinates);
    } else if (
      geometry.type === 'MultiPolygon' &&
      Array.isArray(geometry.coordinates) &&
      geometry.coordinates.length > 0
    ) {
      for (const rings of geometry.coordinates) {
        addPolygon(rings);
      }
    } else {
      throw new Error('Expected a Petal region Polygon or MultiPolygon');
    }
  }

  function contains(lng: number, lat: number): boolean {
    return (
      inBounds(bounds, lng, lat) &&
      polygons.some(
        ({ outer, holes }) =>
          locateInRing(outer, lng, lat) !== 'outside' &&
          holes.every((hole) => locateInRing(hole, lng, lat) !== 'inside'),
      )
    );
  }

  return (point) => {
    if (!isValidPoint(point)) {
      return false;
    }
    const lng = wrapLongitude(point.lng);
    return contains(lng, point.lat) || (lng === -180 && contains(180, point.lat));
  };
}

/**
Converts WGS84 positions for Petal display using Huawei's official forward converter.
`needsConversion` receives a WGS84 point with canonical longitude in [-180, 180).
Results preserve input order and the nearest longitude world copy. Out-of-region
positions pass through unchanged. Invalid inputs or SDK failures throw before a result
can be used, so the caller can fall back to its WGS84 map.
*/
export function createPetalCoordinateConverter(
  converter: PetalMapSdk['HWCoordinateConverter'],
  needsConversion: (point: Readonly<PetalPoint>) => boolean,
) {
  function toDisplay(locations: readonly Readonly<PetalPoint>[]): PetalPoint[] {
    const pending: { index: number; point: PetalPoint }[] = [];
    const result = Array.from(locations, (location, index) => {
      if (!isValidPoint(location)) {
        throw new RangeError(`Invalid coordinate at index ${index}`);
      }

      const { lat, lng } = location;
      const point = { lat, lng: wrapLongitude(lng) };
      if (needsConversion(point)) {
        pending.push({ index, point });
      }
      return { lat, lng };
    });

    for (let start = 0; start < pending.length; start += MAX_BATCH_SIZE) {
      const batch = pending.slice(start, start + MAX_BATCH_SIZE);
      const converted = converter.convert(batch.map(({ point }) => ({ ...point })));
      if (!Array.isArray(converted) || converted.length !== batch.length) {
        throw new Error('Huawei coordinate converter returned an invalid batch');
      }

      for (const [offset, { index, point }] of batch.entries()) {
        const display = converted[offset];
        if (!isValidPoint(display) || Math.abs(display.lng) > 180) {
          throw new Error('Huawei coordinate converter returned an invalid coordinate');
        }
        result[index] = { lat: display.lat, lng: result[index].lng + wrapLongitude(display.lng - point.lng) };
      }
    }
    return result;
  }

  return { toDisplay };
}
