import { ForbiddenException, Injectable, ServiceUnavailableException } from '@nestjs/common';
import { AuthDto } from 'src/dtos/auth.dto.js';
import { MapMarkerDto, MapMarkerResponseDto, MapReverseGeocodeDto, PetalMapKeyResponseDto } from 'src/dtos/map.dto.js';
import { BaseService } from 'src/services/base.service.js';
import { getMyPartnerIds } from 'src/utils/asset.util.js';

@Injectable()
export class MapService extends BaseService {
  async getPetalMapKey(): Promise<PetalMapKeyResponseDto> {
    const { map } = await this.getConfig({ withCache: false });
    if (!map.enabled || !map.webUsePetalMap) {
      throw new ForbiddenException('Petal Maps is disabled');
    }

    const key =
      process.env.PETALMAP_WEB_KEY?.trim() ||
      process.env.PETALMAP_GEOCODE_KEYS?.split(',')
        .map((value) => value.trim())
        .find(Boolean);
    if (!key) {
      throw new ServiceUnavailableException('Petal Maps key is not configured');
    }

    try {
      return {
        key,
        coordinateRegion: await this.mapRepository.getPetalMapRegion(),
      };
    } catch {
      throw new ServiceUnavailableException('Petal Maps coordinate region is unavailable');
    }
  }

  async getMapMarkers(auth: AuthDto, options: MapMarkerDto): Promise<MapMarkerResponseDto[]> {
    const userIds = [auth.user.id];
    if (options.withPartners) {
      const partnerIds = await getMyPartnerIds({ userId: auth.user.id, repository: this.partnerRepository });
      userIds.push(...partnerIds);
    }

    const albumIds = options.withSharedAlbums ? await this.albumRepository.getAllIds(auth.user.id) : [];

    return this.mapRepository.getMapMarkers(auth.user.id, userIds, albumIds, options);
  }

  async reverseGeocode(dto: MapReverseGeocodeDto) {
    const { lat: latitude, lon: longitude } = dto;
    // eventually this should probably return an array of results
    const result = await this.mapRepository.reverseGeocode({ latitude, longitude });
    return result ? [result] : [];
  }
}
