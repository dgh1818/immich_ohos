import { afterEach, describe, expect, it, vi } from 'vitest';

describe('Huawei Maps SDK loader', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    vi.resetModules();
  });

  it('reports a generic error and permits retry after a load failure', async () => {
    const append = vi.spyOn(document.head, 'append').mockImplementation(() => {});
    const { loadPetalMapSdk } = await import('./petal-map-sdk.ts');
    const first = loadPetalMapSdk('test-secret');
    const failure = expect(first).rejects.toThrow('Unable to load Huawei Maps');
    (append.mock.calls[0][0] as HTMLScriptElement).dispatchEvent(new Event('error'));
    await failure;
    const second = loadPetalMapSdk('test-secret');
    expect(append).toHaveBeenCalledTimes(2);
    const secondFailure = expect(second).rejects.toThrow('Unable to load Huawei Maps');
    (append.mock.calls[1][0] as HTMLScriptElement).dispatchEvent(new Event('error'));
    await secondFailure;
  });

  it('encodes the supplied key and shares one load between maps', async () => {
    const append = vi.spyOn(document.head, 'append').mockImplementation(() => {});
    const { loadPetalMapSdk } = await import('./petal-map-sdk.ts');
    const first = loadPetalMapSdk('test-key+/=');
    const second = loadPetalMapSdk('test-key+/=');
    expect(append).toHaveBeenCalledOnce();
    const script = append.mock.calls[0][0] as HTMLScriptElement;
    const url = new URL(script.src);
    expect(url.origin).toBe('https://mapapi.cloud.huawei.com');
    expect(url.pathname).toBe('/mapjs/v1/api/js');
    expect(url.searchParams.get('key')).toBe('test-key+/=');
    const sdk = { HWMap: class {} };
    vi.stubGlobal('HWMapJsSDK', sdk);
    const callback = url.searchParams.get('callback')!;
    (globalThis as unknown as Record<string, (event: Event) => void>)[callback](new Event('load'));
    await expect(first).resolves.toBe(sdk);
    await expect(second).resolves.toBe(sdk);
    expect((globalThis as unknown as Record<string, unknown>)[callback]).toBeUndefined();
  });
});
