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
