import { watchPetalMapTiles } from '#lib/components/shared-components/map/petal-map-tiles.ts';

describe('watchPetalMapTiles', () => {
  let callback: PerformanceObserverCallback;
  const observe = vi.fn();
  const disconnect = vi.fn();
  const tile = (responseStatus?: number) => ({
    name: 'https://maprastertile-drcn.dbankcdn.cn/tile',
    initiatorType: 'xmlhttprequest',
    responseStatus,
  });
  const emit = (...entries: ReturnType<typeof tile>[]) => {
    callback({ getEntries: () => entries } as unknown as PerformanceObserverEntryList, {} as PerformanceObserver);
  };

  beforeEach(() => {
    vi.clearAllMocks();
    vi.stubGlobal(
      'PerformanceObserver',
      class {
        constructor(handler: PerformanceObserverCallback) {
          callback = handler;
        }
        observe = observe;
        disconnect = disconnect;
      },
    );
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  test('waits for a successful tile and ignores unrelated requests', () => {
    const onLoad = vi.fn();
    const onFailure = vi.fn();
    const stop = watchPetalMapTiles(new AbortController().signal, onLoad, onFailure);
    emit({ ...tile(200), name: 'https://example.com/tile' }, { ...tile(200), initiatorType: 'fetch' });
    expect(onLoad).not.toHaveBeenCalled();
    emit(tile(200));
    expect(onLoad).toHaveBeenCalledOnce();
    expect(onFailure).not.toHaveBeenCalled();
    stop();
    expect(disconnect).toHaveBeenCalledOnce();
  });

  test('falls back after repeated failed requests and cancels the fallback after a success', () => {
    vi.useFakeTimers();
    const onLoad = vi.fn();
    const onFailure = vi.fn();
    const stop = watchPetalMapTiles(new AbortController().signal, onLoad, onFailure);
    emit(tile(0), tile(403), tile(403));
    vi.advanceTimersByTime(2000);
    expect(onFailure).not.toHaveBeenCalled();
    emit(tile(200));
    vi.advanceTimersByTime(3000);
    expect(onFailure).not.toHaveBeenCalled();
    emit(tile(0), tile(403), tile(403));
    vi.advanceTimersByTime(3000);
    expect(onFailure).toHaveBeenCalledOnce();
    stop();
  });

  test('checks a tile directly when the browser does not expose response status', async () => {
    const fetchTile = vi.fn().mockResolvedValue({ ok: true });
    vi.stubGlobal('fetch', fetchTile);
    const onLoad = vi.fn();
    const stop = watchPetalMapTiles(new AbortController().signal, onLoad, vi.fn());
    emit(tile());
    await vi.waitFor(() => expect(onLoad).toHaveBeenCalledOnce());
    expect(fetchTile).toHaveBeenCalledOnce();
    stop();
  });

  test('falls back when the content security policy blocks the tile host', () => {
    const onFailure = vi.fn();
    const stop = watchPetalMapTiles(new AbortController().signal, vi.fn(), onFailure);
    const event = new Event('securitypolicyviolation');
    Object.defineProperty(event, 'blockedURI', { value: 'https://maprastertile-drcn.dbankcdn.cn' });
    dispatchEvent(event);
    expect(onFailure).toHaveBeenCalledOnce();
    stop();
  });
});
