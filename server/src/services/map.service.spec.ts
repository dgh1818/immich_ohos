import { ForbiddenException, ServiceUnavailableException } from '@nestjs/common';
import { MapService } from 'src/services/map.service.js';
import { AlbumFactory } from 'test/factories/album.factory.js';
import { AssetFactory } from 'test/factories/asset.factory.js';
import { AuthFactory } from 'test/factories/auth.factory.js';
import { PartnerFactory } from 'test/factories/partner.factory.js';
import { userStub } from 'test/fixtures/user.stub.js';
import { getForPartner } from 'test/mappers.js';
import { ServiceMocks, newTestService } from 'test/utils.js';

describe(MapService.name, () => {
  let sut: MapService;
  let mocks: ServiceMocks;

  beforeEach(() => {
    ({ sut, mocks } = newTestService(MapService));
  });

  describe('getPetalMapKey', () => {
    beforeEach(() => {
      vi.stubEnv('PETALMAP_WEB_KEY', 'test-key');
      vi.stubEnv('PETALMAP_GEOCODE_KEYS', undefined);
      mocks.systemMetadata.get.mockResolvedValue({});
      mocks.map.getPetalMapRegion.mockResolvedValue('[]');
    });

    afterEach(() => {
      vi.unstubAllEnvs();
      vi.restoreAllMocks();
    });

    it('should reject the default configuration', async () => {
      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ForbiddenException);
    });

    it('should reject when the map is disabled even if Petal Maps is enabled', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { enabled: false, webUsePetalMap: true } });

      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ForbiddenException);
    });

    it.each([undefined, '', '   '])('should return 503 when both keys are missing or empty: %s', async (key) => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      vi.stubEnv('PETALMAP_WEB_KEY', key);

      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ServiceUnavailableException);
    });

    it('should use the first non-empty reverse geocoding key when the web key is missing', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      vi.stubEnv('PETALMAP_WEB_KEY', undefined);
      vi.stubEnv('PETALMAP_GEOCODE_KEYS', ' , server-key , other-key ');

      await expect(sut.getPetalMapKey()).resolves.toEqual({ key: 'server-key', coordinateRegion: '[]' });
    });

    it('should prefer the web key when both keys are configured', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      vi.stubEnv('PETALMAP_WEB_KEY', 'web-key');
      vi.stubEnv('PETALMAP_GEOCODE_KEYS', 'server-key');

      await expect(sut.getPetalMapKey()).resolves.toEqual({ key: 'web-key', coordinateRegion: '[]' });
    });

    it('should return 503 if the reverse geocoding list contains only empty keys', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      vi.stubEnv('PETALMAP_WEB_KEY', '');
      vi.stubEnv('PETALMAP_GEOCODE_KEYS', ' , ');

      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ServiceUnavailableException);
    });

    it('should return the trimmed web key without logging it', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      vi.stubEnv('PETALMAP_WEB_KEY', ' web-key  ');

      await expect(sut.getPetalMapKey()).resolves.toEqual({ key: 'web-key', coordinateRegion: '[]' });
      expect(
        JSON.stringify([
          mocks.logger.debug.mock.calls,
          mocks.logger.log.mock.calls,
          mocks.logger.warn.mock.calls,
          mocks.logger.error.mock.calls,
          mocks.logger.verbose.mock.calls,
        ]),
      ).not.toContain('web-key');
    });

    it('should reject immediately after the setting is disabled', async () => {
      mocks.systemMetadata.get
        .mockResolvedValueOnce({ map: { webUsePetalMap: true } })
        .mockResolvedValueOnce({ map: { webUsePetalMap: false } });

      await expect(sut.getPetalMapKey()).resolves.toEqual({ key: 'test-key', coordinateRegion: '[]' });
      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ForbiddenException);
    });

    it('should fall back when the coordinate regions are unavailable', async () => {
      mocks.systemMetadata.get.mockResolvedValue({ map: { webUsePetalMap: true } });
      mocks.map.getPetalMapRegion.mockRejectedValue(new Error('missing geodata'));

      await expect(sut.getPetalMapKey()).rejects.toBeInstanceOf(ServiceUnavailableException);
    });
  });

  describe('getMapMarkers', () => {
    it('should get geo information of assets', async () => {
      const auth = AuthFactory.create();
      const asset = AssetFactory.from()
        .exif({ latitude: 42, longitude: 69, city: 'city', state: 'state', country: 'country' })
        .build();
      const marker = {
        id: asset.id,
        lat: asset.exifInfo.latitude!,
        lon: asset.exifInfo.longitude!,
        city: asset.exifInfo.city,
        state: asset.exifInfo.state,
        country: asset.exifInfo.country,
      };
      mocks.partner.getAll.mockResolvedValue([]);
      mocks.map.getMapMarkers.mockResolvedValue([marker]);

      const markers = await sut.getMapMarkers(auth, {});

      expect(markers).toHaveLength(1);
      expect(markers[0]).toEqual(marker);
    });

    it('should include partner assets', async () => {
      const auth = AuthFactory.create();
      const partner = PartnerFactory.create({ sharedWithId: auth.user.id });

      const asset = AssetFactory.from()
        .exif({ latitude: 42, longitude: 69, city: 'city', state: 'state', country: 'country' })
        .build();
      const marker = {
        id: asset.id,
        lat: asset.exifInfo.latitude!,
        lon: asset.exifInfo.longitude!,
        city: asset.exifInfo.city,
        state: asset.exifInfo.state,
        country: asset.exifInfo.country,
      };
      mocks.partner.getAll.mockResolvedValue([getForPartner(partner)]);
      mocks.map.getMapMarkers.mockResolvedValue([marker]);

      const markers = await sut.getMapMarkers(auth, { withPartners: true });

      expect(mocks.map.getMapMarkers).toHaveBeenCalledWith(
        auth.user.id,
        [auth.user.id, partner.sharedById],
        expect.arrayContaining([]),
        { withPartners: true },
      );
      expect(markers).toHaveLength(1);
      expect(markers[0]).toEqual(marker);
    });

    it('should include assets from shared albums', async () => {
      const auth = AuthFactory.create(userStub.user1);
      const asset = AssetFactory.from()
        .exif({ latitude: 42, longitude: 69, city: 'city', state: 'state', country: 'country' })
        .build();
      const marker = {
        id: asset.id,
        lat: asset.exifInfo.latitude!,
        lon: asset.exifInfo.longitude!,
        city: asset.exifInfo.city,
        state: asset.exifInfo.state,
        country: asset.exifInfo.country,
      };
      mocks.partner.getAll.mockResolvedValue([]);
      mocks.map.getMapMarkers.mockResolvedValue([marker]);
      const album1 = AlbumFactory.create();
      const album2 = AlbumFactory.from().albumUser({ userId: userStub.user1.id }).build();
      mocks.album.getAllIds.mockResolvedValue([album1.id, album2.id]);

      const markers = await sut.getMapMarkers(auth, { withSharedAlbums: true });

      expect(markers).toHaveLength(1);
      expect(markers[0]).toEqual(marker);
      expect(mocks.album.getAllIds).toHaveBeenCalledWith(auth.user.id);
    });
  });

  describe('reverseGeocode', () => {
    it('should reverse geocode a location', async () => {
      mocks.map.reverseGeocode.mockResolvedValue({ city: 'foo', state: 'bar', country: 'baz' });

      await expect(sut.reverseGeocode({ lat: 42, lon: 69 })).resolves.toEqual([
        { city: 'foo', state: 'bar', country: 'baz' },
      ]);

      expect(mocks.map.reverseGeocode).toHaveBeenCalledWith({ latitude: 42, longitude: 69 });
    });
  });
});
