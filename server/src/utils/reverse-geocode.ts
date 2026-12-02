import type { LoggingRepository } from 'src/repositories/logging.repository.js';
import type { GeoPoint, ReverseGeocodeResult } from 'src/repositories/map.repository.js';

export async function reverseGeocodeWithPetalmap(
  point: GeoPoint,
  logger: LoggingRepository,
): Promise<ReverseGeocodeResult> {
  logger.debug(`Request: ${point.latitude},${point.longitude}`);

  const keys =
    process.env.PETALMAP_GEOCODE_KEYS?.split(',')
      .map((value) => value.trim())
      .filter(Boolean) ?? [];
  const key = keys[Math.floor(Math.random() * keys.length)] ?? process.env.PETALMAP_WEB_KEY?.trim();
  const url = 'https://siteapi.cloud.huawei.com/mapApi/v1/siteService/reverseGeocode';

  const headers = {
    'Content-Type': 'application/json;charset=utf-8',
    Authorization: `Bearer ${key}`,
  };

  const body = JSON.stringify({
    location: {
      lng: point.longitude,
      lat: point.latitude,
    },
    language: 'zh-CN',
    radius: 10,
  });

  const response = await fetch(url, {
    method: 'POST',
    headers,
    body,
  });

  if (!response.ok) {
    logger.error(`Request failed with status ${response.status}`);
    return { country: null, state: null, city: null };
  }

  const data = await response.json();

  if (!data?.sites?.[0]) {
    logger.error('no site found');
    return { country: null, state: null, city: null };
  }
  const location = data.sites[0].address;
  const country = location.country;
  const state = location.adminArea;
  let city = location.city;
  if (city == '' || city == null) {
    city = state;
  }

  let district = location.tertiaryAdminArea;
  let town = location.subLocality;
  const address = data.sites[0].formatAddress;

  if (district == '') {
    district = null;
  }
  if (town == '') {
    town = null;
  }
  logger.log(`country: ${country}`);
  logger.log(`address: ${address}`);
  logger.log(`tertiaryAdminArea: ${district}`);
  logger.log(`subLocality: ${town}`);
  if (country == '中国' && state == city) {
    city = district;
  }

  return { country, state, city };
}

export async function reverseGeocodeWithAmap(
  point: GeoPoint,
  logger: LoggingRepository,
): Promise<ReverseGeocodeResult> {
  logger.debug(`Request: ${point.latitude},${point.longitude}`);

  const keys = process.env.AMAP_GEOCODE_KEYS?.split(',') ?? [];
  const key = keys[Math.floor(Math.random() * keys.length)];
  const url = 'https://restapi.amap.com/v3/geocode/regeo';

  const params = {
    key,
    location: `${point.longitude},${point.latitude}`,
    radius: '1000',
    extensions: 'base',
    roadlevel: '0',
  };

  const response = await fetch(`${url}?${new URLSearchParams(params)}`);
  if (!response.ok) {
    logger.error(`Request failed with status ${response.status}`);
    return { country: null, state: null, city: null };
  }

  const data = await response.json();
  const country = data.regeocode.addressComponent.country;
  const state = data.regeocode.addressComponent.province;
  let city = data.regeocode.addressComponent.city;
  if (city == '' || city == null) {
    city = state;
  }

  const address = data.regeocode.formatted_address;
  logger.log(`address: ${address}`);

  return { country, state, city };
}
