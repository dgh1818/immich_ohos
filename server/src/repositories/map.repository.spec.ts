import { readFile } from 'node:fs/promises';
import { ConfigRepository } from 'src/repositories/config.repository.js';
import { LoggingRepository } from 'src/repositories/logging.repository.js';
import { MapRepository } from 'src/repositories/map.repository.js';
import { SystemMetadataRepository } from 'src/repositories/system-metadata.repository.js';

vi.mock('node:fs/promises', async (importOriginal) => ({
  ...(await importOriginal<typeof import('node:fs/promises')>()),
  readFile: vi.fn(),
}));

describe('Petal Maps coordinate regions', () => {
  const polygon = {
    type: 'Polygon',
    coordinates: [
      [
        [1, 2],
        [3, 4],
        [1, 2],
      ],
    ],
  };
  const feature = (id: string) => ({ properties: { ADM0_A3: id }, geometry: polygon });
  let repository: MapRepository;

  beforeEach(() => {
    vi.resetAllMocks();
    repository = new MapRepository(
      {
        getEnv: () => ({ resourcePaths: { geodata: { naturalEarthCountriesPath: 'countries.json' } } }),
      } as ConfigRepository,
      {} as SystemMetadataRepository,
      { setContext: vi.fn() } as unknown as LoggingRepository,
      {} as never,
    );
  });

  it('returns only the three conversion regions from the existing geodata', async () => {
    vi.mocked(readFile).mockResolvedValue(
      JSON.stringify({ features: ['CHN', 'HKG', 'MAC', 'TWN'].map((id) => feature(id)) }) as never,
    );

    expect(JSON.parse(await repository.getPetalMapRegion())).toEqual([polygon, polygon, polygon]);
    await repository.getPetalMapRegion();
    expect(readFile).toHaveBeenCalledOnce();
  });

  it('rejects incomplete geodata and allows a later retry', async () => {
    vi.mocked(readFile)
      .mockResolvedValueOnce(JSON.stringify({ features: ['CHN', 'HKG'].map((id) => feature(id)) }) as never)
      .mockResolvedValueOnce(JSON.stringify({ features: ['CHN', 'HKG', 'MAC'].map((id) => feature(id)) }) as never);

    await expect(repository.getPetalMapRegion()).rejects.toThrow('coordinate regions are unavailable');
    await expect(repository.getPetalMapRegion()).resolves.toBeDefined();
  });
});

describe('Petal Maps reverse geocoding key', () => {
  let repository: MapRepository;
  let fetchMock: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    vi.stubEnv('GEOCODE_WITH_AMAP', 'false');
    vi.stubEnv('GEOCODE_WITH_PETALMAP', 'true');
    repository = new MapRepository(
      {} as ConfigRepository,
      {} as SystemMetadataRepository,
      { setContext: vi.fn(), debug: vi.fn(), log: vi.fn(), error: vi.fn() } as unknown as LoggingRepository,
      {} as never,
    );
    fetchMock = vi.fn().mockResolvedValue({
      ok: true,
      json: async () => ({ sites: [{ address: { country: 'US', adminArea: 'CA', city: 'SF' } }] }),
    });
    vi.stubGlobal('fetch', fetchMock);
  });

  afterEach(() => {
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it.each([
    { web: 'web-key', geocode: undefined, expected: 'web-key' },
    { web: undefined, geocode: 'geo-key', expected: 'geo-key' },
    { web: 'web-key', geocode: 'geo-key', expected: 'geo-key' },
    { web: 'web-key', geocode: ' , geo-key , ', expected: 'geo-key' },
    { web: ' web-key ', geocode: ' , ', expected: 'web-key' },
  ])('uses the expected key for web=$web and geocode=$geocode', async ({ web, geocode, expected }) => {
    vi.stubEnv('PETALMAP_WEB_KEY', web);
    vi.stubEnv('PETALMAP_GEOCODE_KEYS', geocode);

    await repository.reverseGeocode({ latitude: 1, longitude: 2 });

    expect(fetchMock).toHaveBeenCalledWith(
      expect.any(String),
      expect.objectContaining({ headers: expect.objectContaining({ Authorization: `Bearer ${expected}` }) }),
    );
  });

  it('continues to select from multiple reverse geocoding keys', async () => {
    vi.stubEnv('PETALMAP_WEB_KEY', 'web-key');
    vi.stubEnv('PETALMAP_GEOCODE_KEYS', 'first-key, second-key');
    vi.spyOn(Math, 'random').mockReturnValue(0.75);

    await repository.reverseGeocode({ latitude: 1, longitude: 2 });

    expect(fetchMock).toHaveBeenCalledWith(
      expect.any(String),
      expect.objectContaining({ headers: expect.objectContaining({ Authorization: 'Bearer second-key' }) }),
    );
  });

  it('uses the district for a Chinese municipality', async () => {
    fetchMock.mockResolvedValueOnce({
      ok: true,
      json: () =>
        Promise.resolve({
          sites: [{ address: { country: '中国', adminArea: '上海市', city: '上海市', tertiaryAdminArea: '黄浦区' } }],
        }),
    });
    await expect(repository.reverseGeocode({ latitude: 31.23, longitude: 121.47 })).resolves.toEqual({
      country: '中国',
      state: '上海市',
      city: '黄浦区',
    });
  });

  it('falls back to the administrative area when a city is absent', async () => {
    fetchMock.mockResolvedValueOnce({
      ok: true,
      json: () => Promise.resolve({ sites: [{ address: { country: 'US', adminArea: 'CA', city: '' } }] }),
    });
    await expect(repository.reverseGeocode({ latitude: 1, longitude: 2 })).resolves.toEqual({
      country: 'US',
      state: 'CA',
      city: 'CA',
    });
  });

  it('returns empty location fields when the provider request fails', async () => {
    fetchMock.mockResolvedValueOnce({ ok: false, status: 503 });
    await expect(repository.reverseGeocode({ latitude: 1, longitude: 2 })).resolves.toEqual({
      country: null,
      state: null,
      city: null,
    });
  });

  it.each([{ city: '' }, { city: null }, { city: [] }])(
    'still prioritizes Amap and handles an empty city $city',
    async ({ city }) => {
      vi.stubEnv('GEOCODE_WITH_AMAP', 'true');
      vi.stubEnv('AMAP_GEOCODE_KEYS', 'amap-key');
      fetchMock.mockResolvedValueOnce({
        ok: true,
        json: () =>
          Promise.resolve({
            regeocode: { addressComponent: { country: '中国', province: '上海市', city, district: '黄浦区' } },
          }),
      });
      await expect(repository.reverseGeocode({ latitude: 31.23, longitude: 121.47 })).resolves.toEqual({
        country: '中国',
        state: '上海市',
        city: '上海市',
      });
      expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining('restapi.amap.com'));
    },
  );
});
