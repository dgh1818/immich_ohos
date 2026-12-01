import PetalMapLayer from '#lib/components/shared-components/map/PetalMapLayer.svelte';
import { loadPetalMapSdk } from '#lib/components/shared-components/map/petal-map-sdk.ts';
import { watchPetalMapTiles } from '#lib/components/shared-components/map/petal-map-tiles.ts';
import { test } from '#test/unit/fixtures.ts';
import type { Mock } from '#test/unit/mocks/mock.ts';
import type { Map } from 'maplibre-gl';
import { render } from 'vitest-browser-svelte';

vi.mock('#lib/components/shared-components/map/petal-map-sdk.ts', () => ({ loadPetalMapSdk: vi.fn() }));
vi.mock('#lib/components/shared-components/map/petal-map-tiles.ts', () => ({ watchPetalMapTiles: vi.fn() }));

describe('PetalMapLayer', () => {
  let offset = 0;
  let nativeScaleOffset = -1;
  let emitRasterLoaded = true;
  let emitTileLoaded = true;
  let coordinateOffset = 0;
  let markerOffset = 0;
  let destroy: ReturnType<typeof vi.fn<() => void>>;
  let setHeading: ReturnType<typeof vi.fn<(heading: number) => void>>;

  const createMap = () => {
    let zoom = 5;
    let minZoom = 0;
    let maxZoom = 18;
    return {
      getProjection: vi.fn(() => undefined),
      getStyle: vi.fn<() => object | undefined>(() => ({ version: 8, sources: {}, layers: [] })),
      getMaxPitch: vi.fn(() => 60),
      getPitch: vi.fn(() => 0),
      getMinZoom: vi.fn(() => minZoom),
      getMaxZoom: vi.fn(() => maxZoom),
      getCenter: vi.fn(() => ({ lat: 0, lng: 0 })),
      getZoom: vi.fn(() => zoom),
      getBearing: vi.fn(() => 0),
      getContainer: vi.fn(() => ({ getBoundingClientRect: () => ({ width: 800, height: 600 }) })),
      project: vi.fn(({ lng, lat }: { lng: number; lat: number }) => ({
        x: 400 + lng * 2 ** zoom,
        y: 300 - lat * 2 ** zoom,
      })),
      unproject: vi.fn(([x, y]: [number, number]) => ({ lng: (x - 400) / 2 ** zoom, lat: (300 - y) / 2 ** zoom })),
      setProjection: vi.fn(),
      setMaxPitch: vi.fn(),
      setPitch: vi.fn(),
      setMinZoom: vi.fn((value: number) => {
        minZoom = value;
        zoom = Math.max(zoom, value);
      }),
      setMaxZoom: vi.fn((value: number) => {
        maxZoom = value;
        zoom = Math.min(zoom, value);
      }),
      setZoom: vi.fn((value: number) => (zoom = value)),
      jumpTo: vi.fn(({ zoom: value }: { zoom: number }) => (zoom = value)),
      on: vi.fn(),
      off: vi.fn(),
    };
  };

  beforeEach<{ api: Mock['api'] }>(({ api }) => {
    vi.clearAllMocks();
    offset = 0;
    nativeScaleOffset = -1;
    emitRasterLoaded = true;
    emitTileLoaded = true;
    coordinateOffset = 0;
    markerOffset = 0;
    destroy = vi.fn<() => void>();
    setHeading = vi.fn<(heading: number) => void>();
    vi.mocked(watchPetalMapTiles).mockImplementation((_signal, onLoad) => {
      if (emitTileLoaded) {
        setTimeout(onLoad, 10);
      }
      return vi.fn();
    });
    api.on({
      getPetalMapKey: () => ({
        json: {
          key: 'test-key',
          coordinateRegion: JSON.stringify([
            {
              type: 'Polygon',
              coordinates: [
                [
                  [-180, -90],
                  [180, -90],
                  [180, 90],
                  [-180, 90],
                  [-180, -90],
                ],
              ],
            },
          ]),
        },
      }),
    });
    vi.mocked(loadPetalMapSdk).mockResolvedValue({
      HWCoordinateConverter: {
        convert: (points) =>
          points.map(({ lat, lng }) => ({ lat, lng: lng + coordinateOffset + (lng === 1 ? markerOffset : 0) })),
      },
      HWMap: class {
        zoom = 6;
        center = { lat: 0, lng: 0 };
        rMap = {
          map: {
            getView: () => ({ setZoom: (zoom: number) => (this.zoom = zoom) }),
            renderSync: () => {},
          },
        };
        setCenter(center: { lat: number; lng: number }) {
          this.center = center;
        }
        setZoom(zoom: number) {
          this.zoom = zoom;
        }
        setHeading(heading: number) {
          setHeading(heading);
        }
        setPresetStyleId() {}
        getZoom() {
          return this.zoom;
        }
        toScreenLocation({ lng, lat }: { lng: number; lat: number }) {
          const scale = 2 ** (this.zoom + nativeScaleOffset);
          return { x: 400 + (lng - this.center.lng) * scale + offset, y: 300 - (lat - this.center.lat) * scale };
        }
        on(event: string, callback: () => void) {
          if (event === 'rasterloaded' && emitRasterLoaded) {
            setTimeout(callback, 10);
          }
        }
        un() {}
        resize() {}
        destroy = destroy;
      },
    });
  });

  test('keeps the original map when key retrieval fails', async ({ api }) => {
    api.on({ getPetalMapKey: () => ({ status: 503 }) });
    const map = createMap();
    const onPrepare = vi.fn();
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare,
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onFailure).toHaveBeenCalledOnce());
    expect(onReady).not.toHaveBeenCalled();
    expect(map.setProjection).not.toHaveBeenCalled();
    await unmount();
  });

  test('keeps the original map if the coordinate regions are missing', async ({ api }) => {
    api.on({ getPetalMapKey: () => ({ json: { key: 'test-key', coordinateRegion: '[]' } }) });
    const map = createMap();
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onFailure).toHaveBeenCalledOnce());
    expect(onReady).not.toHaveBeenCalled();
    expect(map.setProjection).not.toHaveBeenCalled();
    await unmount();
  });

  test('prepares a local overlay when the original map style is unavailable', async () => {
    const map = createMap();
    let prepared = false;
    map.getStyle.mockImplementation(() => (prepared ? {} : undefined));
    const onPrepare = vi.fn(() => (prepared = true));
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare,
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    expect(onPrepare).toHaveBeenCalledOnce();
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
  });

  test('checks clicks against the officially converted display coordinates', async () => {
    coordinateOffset = 0.005;
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: createMap() as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    const isAligned = onReady.mock.calls[0][0] as (point: { lat: number; lng: number }) => boolean;
    expect(isAligned({ lat: 0, lng: 1 })).toBe(true);
    coordinateOffset = 0.5;
    expect(isAligned({ lat: 0, lng: 1 })).toBe(false);
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
  });

  test('projects a marker onto the converted Petal map position', async () => {
    const map = createMap();
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    markerOffset = 0.5;
    const projectMarker = onReady.mock.calls[0][1] as (point: { lat: number; lng: number }) => {
      lat: number;
      lng: number;
    };
    const projected = projectMarker({ lat: 0, lng: 1 });
    expect(projected.lng).toBeCloseTo(1.5);
    expect(projected.lat).toBeCloseTo(0);
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
  });

  test('updates the Petal camera and marker projection when the map moves', async () => {
    const map = createMap();
    const onCamera = vi.fn();
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera,
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    const previousUpdates = onCamera.mock.calls.length;
    map.setZoom(7);
    map.getBearing.mockReturnValue(30);
    const move = map.on.mock.calls.find(([event]) => event === 'move');
    expect(move).toBeDefined();
    (move![1] as () => void)();
    expect(onCamera).toHaveBeenCalledTimes(previousUpdates + 1);
    expect(setHeading).toHaveBeenLastCalledWith(330);
    const isAligned = onReady.mock.calls[0][0] as (point: { lat: number; lng: number }) => boolean;
    expect(isAligned({ lat: 0, lng: 1 })).toBe(true);
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
  });

  test('keeps the map while hidden and rechecks alignment when it is resized', async () => {
    const map = createMap();
    let visible = true;
    map.getContainer.mockImplementation(() => ({
      getBoundingClientRect: () => ({ width: visible ? 800 : 0, height: visible ? 600 : 0 }),
    }));
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    const moveend = map.on.mock.calls.find(([event]) => event === 'moveend');
    const resize = map.on.mock.calls.find(([event]) => event === 'resize');
    expect(moveend).toBeDefined();
    expect(resize).toBeDefined();
    visible = false;
    (moveend![1] as () => void)();
    await new Promise((resolve) => setTimeout(resolve, 450));
    expect(onFailure).not.toHaveBeenCalled();
    visible = true;
    offset = 20;
    (resize![1] as () => void)();
    await vi.waitFor(() => expect(onFailure).toHaveBeenCalledOnce());
    await unmount();
  });

  test('keeps repeated worlds outside the viewport and restores the original zoom', async () => {
    const map = createMap();
    let width = 800;
    map.getContainer.mockImplementation(() => ({ getBoundingClientRect: () => ({ width, height: 600 }) }));
    map.setZoom(0);
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    width = 1600;
    const resize = map.on.mock.calls.find(([event]) => event === 'resize');
    expect(resize).toBeDefined();
    (resize![1] as () => void)();
    expect(map.getZoom()).toBeGreaterThanOrEqual(Math.log2(width / 512));
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
    expect(map.getZoom()).toBe(0);
    expect(map.getMinZoom()).toBe(0);
  });

  test('does not switch to a map before the raster renderer loads', async () => {
    emitRasterLoaded = false;
    const onReady = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: createMap() as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure: vi.fn(),
    });
    await new Promise((resolve) => setTimeout(resolve, 250));
    expect(onReady).not.toHaveBeenCalled();
    await unmount();
  });

  test('does not switch to a map when no tile has loaded', async () => {
    emitTileLoaded = false;
    const onReady = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: createMap() as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure: vi.fn(),
    });
    await new Promise((resolve) => setTimeout(resolve, 250));
    expect(onReady).not.toHaveBeenCalled();
    await unmount();
  });

  test('adjusts the zoom to the provider range and restores the original on fallback', async () => {
    const map = createMap();
    map.setZoom(0);
    nativeScaleOffset = 2;
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare: vi.fn(),
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    expect(map.getZoom()).toBeCloseTo(4);
    expect(onFailure).not.toHaveBeenCalled();
    await unmount();
    expect(map.getZoom()).toBe(0);
    expect(map.getMinZoom()).toBe(0);
    expect(map.getMaxZoom()).toBe(18);
  });

  test('switches only after alignment and falls back when alignment is lost', async () => {
    const map = createMap();
    const onPrepare = vi.fn();
    const onReady = vi.fn();
    const onFailure = vi.fn();
    const { unmount } = await render(PetalMapLayer, {
      map: map as unknown as Map,
      dark: false,
      onCamera: vi.fn(),
      onPrepare,
      onReady,
      onFailure,
    });
    await vi.waitFor(() => expect(onReady).toHaveBeenCalledOnce());
    expect(onFailure).not.toHaveBeenCalled();
    offset = 20;
    const moveend = map.on.mock.calls.find(([event]) => event === 'moveend');
    expect(moveend).toBeDefined();
    (moveend![1] as () => void)();
    await new Promise((resolve) => setTimeout(resolve, 50));
    offset = 0;
    await new Promise((resolve) => setTimeout(resolve, 450));
    expect(onFailure).not.toHaveBeenCalled();
    offset = 20;
    (moveend![1] as () => void)();
    await vi.waitFor(() => expect(onFailure).toHaveBeenCalledOnce());
    await unmount();
    expect(destroy).toHaveBeenCalledOnce();
    expect(map.setProjection).toHaveBeenLastCalledWith({ type: 'mercator' });
    expect(map.setMaxPitch).toHaveBeenLastCalledWith(60);
    expect(map.setMinZoom).toHaveBeenLastCalledWith(0);
  });
});
