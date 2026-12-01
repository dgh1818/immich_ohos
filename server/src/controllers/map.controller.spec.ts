import { ForbiddenException, ServiceUnavailableException } from '@nestjs/common';
import request from 'supertest';
import { MapController } from 'src/controllers/map.controller.js';
import { Permission } from 'src/enum.js';
import { AuthService } from 'src/services/auth.service.js';
import { MapService } from 'src/services/map.service.js';
import { ApiKeyFactory } from 'test/factories/api-key.factory.js';
import { SessionFactory } from 'test/factories/session.factory.js';
import { UserFactory } from 'test/factories/user.factory.js';
import { sharedLinkStub } from 'test/fixtures/shared-link.stub.js';
import { factory } from 'test/small.factory.js';
import { ControllerContext, ServiceMocks, controllerSetup, mockBaseService, newTestService } from 'test/utils.js';

describe(MapController.name, () => {
  let ctx: ControllerContext;
  const service = mockBaseService(MapService);

  beforeAll(async () => {
    ctx = await controllerSetup(MapController, [{ provide: MapService, useValue: service }]);
    return () => ctx.close();
  });

  beforeEach(() => {
    service.resetAllMocks();
    ctx.reset();
  });

  describe('GET /map/petal-map-key', () => {
    let authMocks: ServiceMocks;

    beforeEach(() => {
      const { sut: auth, mocks } = newTestService(AuthService);
      authMocks = mocks;
      ctx.authenticate.mockImplementation((options) => auth.authenticate(options));
    });

    it('should reject anonymous requests before calling the map service', async () => {
      const { status } = await request(ctx.getHttpServer()).get('/map/petal-map-key');

      expect(status).toBe(401);
      expect(service.getPetalMapKey).not.toHaveBeenCalled();
      expect(ctx.authenticate).toHaveBeenCalledWith(
        expect.objectContaining({
          metadata: expect.objectContaining({ permission: Permission.MapRead, sharedLinkRoute: false }),
        }),
      );
    });

    it('should reject a share link', async () => {
      authMocks.sharedLink.getByKey.mockResolvedValue(sharedLinkStub.valid as any);

      const { status } = await request(ctx.getHttpServer())
        .get('/map/petal-map-key')
        .set('x-immich-share-key', 'test-share');

      expect(status).toBe(403);
      expect(service.getPetalMapKey).not.toHaveBeenCalled();
    });

    it('should reject an API key without map read permission', async () => {
      authMocks.apiKey.getKey.mockResolvedValue(ApiKeyFactory.create({ permissions: [] }));

      const { status } = await request(ctx.getHttpServer()).get('/map/petal-map-key').set('x-api-key', 'test-api-key');

      expect(status).toBe(403);
      expect(service.getPetalMapKey).not.toHaveBeenCalled();
    });

    it('should return the key to an authenticated session without caching', async () => {
      const session = SessionFactory.create();
      authMocks.session.getByToken.mockResolvedValue({
        id: session.id,
        updatedAt: session.updatedAt,
        user: UserFactory.create(),
        pinExpiresAt: null,
        appVersion: null,
      });
      service.getPetalMapKey.mockResolvedValue({ key: 'test-petal-key', coordinateRegion: '[]' });

      const { status, body, headers } = await request(ctx.getHttpServer())
        .get('/map/petal-map-key')
        .set('Authorization', 'Bearer test-session');

      expect(status).toBe(200);
      expect(body).toEqual({ key: 'test-petal-key', coordinateRegion: '[]' });
      expect(headers['cache-control']).toBe('private, no-store');
    });

    it.each([
      [new ForbiddenException('Petal Maps is disabled'), 403],
      [new ServiceUnavailableException('Petal Maps key is not configured'), 503],
    ])('should return a non-cacheable error when unavailable', async (error, expectedStatus) => {
      authMocks.apiKey.getKey.mockResolvedValue(ApiKeyFactory.create({ permissions: [Permission.MapRead] }));
      service.getPetalMapKey.mockRejectedValue(error);

      const { status, body, headers } = await request(ctx.getHttpServer())
        .get('/map/petal-map-key')
        .set('x-api-key', 'test-api-key');

      expect(status).toBe(expectedStatus);
      expect(headers['cache-control']).toBe('private, no-store');
      expect(JSON.stringify(body)).not.toContain('test-api-key');
    });
  });

  describe('GET /map/reverse-geocode', () => {
    it('should require a lat', async () => {
      const { status, body } = await request(ctx.getHttpServer()).get('/map/reverse-geocode').query({ lon: 123 });

      expect(status).toBe(400);
      expect(body).toEqual(
        factory.responses.validationError([{ path: ['lat'], message: 'Invalid input: expected number, received NaN' }]),
      );
      expect(service.reverseGeocode).not.toHaveBeenCalled();
    });

    it('should require a lat that is a number', async () => {
      const { status, body } = await request(ctx.getHttpServer())
        .get('/map/reverse-geocode')
        .query({ lat: 'abc', lon: 123.456 });

      expect(status).toBe(400);
      expect(body).toEqual(
        factory.responses.validationError([{ path: ['lat'], message: 'Invalid input: expected number, received NaN' }]),
      );
      expect(service.reverseGeocode).not.toHaveBeenCalled();
    });

    it('should require a lat that is in range', async () => {
      const { status, body } = await request(ctx.getHttpServer())
        .get('/map/reverse-geocode')
        .query({ lat: 91, lon: 123.456 });

      expect(status).toBe(400);
      expect(body).toEqual(
        factory.responses.validationError([{ path: ['lat'], message: 'Too big: expected number to be <=90' }]),
      );
      expect(service.reverseGeocode).not.toHaveBeenCalled();
    });

    it('should require a lon', async () => {
      const { status, body } = await request(ctx.getHttpServer()).get('/map/reverse-geocode').query({ lat: 75 });

      expect(status).toBe(400);
      expect(body).toEqual(
        factory.responses.validationError([{ path: ['lon'], message: 'Invalid input: expected number, received NaN' }]),
      );
      expect(service.reverseGeocode).not.toHaveBeenCalled();
    });
  });
});
