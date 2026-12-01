export interface PetalPoint {
  lat: number;
  lng: number;
}

export interface PetalMap {
  rMap?: {
    map?: {
      getView?: () => { setZoom?: (zoom: number) => void };
      renderSync?: () => void;
    };
  };
  setCenter(point: PetalPoint): void;
  setZoom(zoom: number): void;
  setHeading(heading: number): void;
  setPresetStyleId(style: 'standard' | 'night'): void;
  getZoom(): number;
  toScreenLocation(point: PetalPoint): { x: number; y: number };
  on(event: string, callback: () => void): void;
  un(event: string, callback: () => void): void;
  resize(): void;
  destroy(): void;
}

export interface PetalMapSdk {
  HWCoordinateConverter: {
    convert(locations: PetalPoint[]): readonly PetalPoint[] | null;
  };
  HWMap: new (
    element: HTMLElement,
    options: {
      center: PetalPoint;
      zoom: number;
      minZoom: number;
      maxZoom: number;
      language: string;
      sourceType: 'raster';
      presetStyleId: 'standard' | 'night';
      zoomControl: boolean;
    },
  ) => PetalMap;
}

type PetalWindow = Window &
  typeof globalThis & {
    HWMapJsSDK?: PetalMapSdk;
    [key: `__immichPetalMap${number}`]: ((error?: unknown) => void) | undefined;
  };

let loadPromise: Promise<PetalMapSdk> | undefined;
let nextCallback = 0;

/** Load the official Huawei JavaScript SDK once per page. */
export const loadPetalMapSdk = (apiKey: string): Promise<PetalMapSdk> => {
  const petalWindow = globalThis as PetalWindow;
  if (petalWindow.HWMapJsSDK?.HWMap) {
    return Promise.resolve(petalWindow.HWMapJsSDK);
  }
  if (loadPromise) {
    return loadPromise;
  }

  loadPromise = new Promise<PetalMapSdk>((resolve, reject) => {
    const callback = `__immichPetalMap${++nextCallback}` as const;
    const script = document.createElement('script');
    const url = new URL('https://mapapi.cloud.huawei.com/mapjs/v1/api/js');
    url.searchParams.set('callback', callback);
    url.searchParams.set('key', apiKey);
    script.src = url.href;
    script.async = true;

    const finish = (sdk?: PetalMapSdk) => {
      clearTimeout(timeout);
      delete petalWindow[callback];
      script.remove();
      if (sdk?.HWMap) {
        resolve(sdk);
      } else {
        reject(new Error('Unable to load Huawei Maps'));
      }
    };

    const timeout = setTimeout(() => finish(), 15_000);
    petalWindow[callback] = () => finish(petalWindow.HWMapJsSDK);
    script.addEventListener('error', () => finish(), { once: true });
    document.head.append(script);
  }).catch((error: unknown) => {
    loadPromise = undefined;
    throw error;
  });
  return loadPromise;
};
