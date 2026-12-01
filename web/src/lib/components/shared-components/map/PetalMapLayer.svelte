<script lang="ts">
  import {
    createPetalCoordinateConverter,
    createPetalRegionPredicate,
  } from '#lib/components/shared-components/map/petal-coordinates.ts';
  import {
    loadPetalMapSdk,
    type PetalMap,
    type PetalPoint,
  } from '#lib/components/shared-components/map/petal-map-sdk.ts';
  import { watchPetalMapTiles } from '#lib/components/shared-components/map/petal-map-tiles.ts';
  import { getPetalMapKey, type MapMarkerResponseDto } from '@immich/sdk';
  import type { Map, ProjectionSpecification } from 'maplibre-gl';
  import { onMount } from 'svelte';

  interface Props {
    map: Map;
    dark: boolean;
    markers?: MapMarkerResponseDto[];
    onPrepare: () => void;
    onReady: (isAligned: (point: PetalPoint) => boolean) => void;
    onFailure: () => void;
  }

  let { map, dark, markers, onPrepare, onReady, onFailure }: Props = $props();
  let container: HTMLDivElement;
  let petal: PetalMap | undefined = $state();
  let verifyMarkers: (() => void) | undefined;

  $effect(() => {
    void markers;
    verifyMarkers?.();
  });

  $effect(() => {
    try {
      petal?.setPresetStyleId(dark ? 'night' : 'standard');
    } catch {
      onFailure();
    }
  });

  onMount(() => {
    const controller = new AbortController();
    let oldProjection: ProjectionSpecification | undefined;
    let oldMaxPitch = map.getMaxPitch();
    let oldPitch = map.getPitch();
    let oldMinZoom = map.getMinZoom();
    let oldMaxZoom = map.getMaxZoom();
    let oldZoom: number | undefined;
    let forcedZoom: number | undefined;
    let changedProjection = false;
    let destroyed = false;
    let rasterLoaded = false;
    let tileLoaded = false;
    let stopWatchingTiles: (() => void) | undefined;
    let verificationTimer: ReturnType<typeof setTimeout> | undefined;
    let zoomOffset = 1;
    let coordinates: ReturnType<typeof createPetalCoordinateConverter> | undefined;
    let needsConversion: ((point: Readonly<PetalPoint>) => boolean) | undefined;

    const constrainMinZoom = () => {
      const { width, height } = map.getContainer().getBoundingClientRect();
      if (Math.min(width, height) < 40) {
        return;
      }
      // Keep a whole MapLibre world at least as wide as the viewport so its
      // repeated copies do not project to a different Petal world.
      const minZoom = Math.max(oldMinZoom, 2 - zoomOffset, Math.log2(width / 512) + 1e-6);
      const previousZoom = map.getZoom();
      map.setMinZoom(minZoom);
      if (previousZoom < minZoom) {
        map.jumpTo({ zoom: minZoom });
      }
      if (map.getZoom() !== previousZoom && (previousZoom === oldZoom || previousZoom === forcedZoom)) {
        forcedZoom = map.getZoom();
      }
    };

    const toPetal = (points: PetalPoint[]) => {
      if (!coordinates) {
        throw new Error('Petal coordinate converter is unavailable');
      }
      return coordinates
        .toDisplay(points)
        .map(({ lat, lng }) => ({ lat, lng: ((((lng + 180) % 360) + 360) % 360) - 180 }));
    };

    const syncCamera = () => {
      if (!petal) {
        return;
      }
      // HWMap.setZoom animates for 250 ms, so it cannot follow MapLibre's camera
      // during a gesture. Use the SDK's view for immediate updates and fail back
      // to the original map if a future SDK no longer exposes it.
      const engine = petal.rMap?.map;
      const view = engine?.getView?.();
      if (!view?.setZoom || !engine?.renderSync) {
        throw new Error('Unable to synchronize Huawei Maps');
      }
      const { lat, lng } = map.getCenter();
      petal.setCenter(toPetal([{ lat, lng }])[0]);
      // MapLibre bearing and the SDK's view rotation use opposite directions.
      petal.setHeading((360 - map.getBearing()) % 360);
      view.setZoom(Math.max(2, Math.min(20, map.getZoom() + zoomOffset)));
      engine.renderSync();
    };

    const scheduleSync = () => {
      clearTimeout(verificationTimer);
      try {
        syncCamera();
      } catch {
        onFailure();
      }
    };

    const resize = () => {
      try {
        constrainMinZoom();
        petal?.resize();
        scheduleSync();
        verifyAlignment();
      } catch {
        onFailure();
      }
    };

    const nextFrame = () =>
      new Promise<void>((resolve) => {
        requestAnimationFrame(() => resolve());
      });

    const alignmentError = (checkMarkers = false) => {
      if (!petal || !needsConversion) {
        return Infinity;
      }
      const { width, height } = map.getContainer().getBoundingClientRect();
      if (Math.min(width, height) < 40) {
        return Infinity;
      }
      const points: { point: PetalPoint; x: number; y: number }[] = [];
      const centerRegion = needsConversion(map.getCenter());
      for (const x of [0.1, 0.3, 0.5, 0.7, 0.9]) {
        for (const y of [0.1, 0.3, 0.5, 0.7, 0.9]) {
          const screenX = width * x;
          const screenY = height * y;
          const point = map.unproject([screenX, screenY]);
          if (needsConversion(point) === centerRegion) {
            points.push({ point, x: screenX, y: screenY });
          }
        }
      }
      if (checkMarkers) {
        for (const marker of markers ?? []) {
          const point = { lat: marker.lat, lng: marker.lon };
          const { x, y } = map.project(point);
          if (x >= 0 && x <= width && y >= 0 && y <= height) {
            points.push({ point, x, y });
          }
        }
      }
      const converted = toPetal(points.map(({ point }) => point));
      let error = 0;
      for (const [index, { x, y }] of points.entries()) {
        const point = petal.toScreenLocation(converted[index]);
        const distance = Math.hypot(point.x - x, point.y - y);
        if (!Number.isFinite(distance)) {
          return Infinity;
        }
        error = Math.max(error, distance);
      }
      return error;
    };

    const calibrate = async () => {
      if (!petal || !needsConversion) {
        return false;
      }
      // Huawei and MapLibre may use different base tile sizes for the same zoom.
      const origin = map.getCenter();
      const center = map.project(origin);
      const centerRegion = needsConversion(origin);
      const offset = [
        [80, 0],
        [-80, 0],
        [0, 80],
        [0, -80],
        [20, 0],
        [-20, 0],
      ].find(([x, y]) => needsConversion!(map.unproject([center.x + x, center.y + y])) === centerRegion);
      if (!offset) {
        return false;
      }
      const [dx, dy] = offset;
      const [targetPoint, originPoint] = toPetal([map.unproject([center.x + dx, center.y + dy]), origin]);
      const target = petal.toScreenLocation(targetPoint);
      const originPixel = petal.toScreenLocation(originPoint);
      const distance = Math.hypot(target.x - originPixel.x, target.y - originPixel.y);
      if (!Number.isFinite(distance) || distance < 1) {
        return false;
      }
      const targetZoom = petal.getZoom() + Math.log2(Math.hypot(dx, dy) / distance);
      if (!Number.isFinite(targetZoom)) {
        return false;
      }
      if (targetZoom < 2 - 1e-6 || targetZoom > 20 + 1e-6) {
        const currentZoom = map.getZoom();
        const newZoom = currentZoom + (targetZoom < 2 ? 2 - targetZoom : 20 - targetZoom);
        if (newZoom < oldMinZoom || newZoom > oldMaxZoom) {
          return false;
        }
        if (targetZoom < 2 && newZoom > map.getMinZoom()) {
          map.setMinZoom(newZoom);
        } else if (targetZoom > 20 && newZoom < map.getMaxZoom()) {
          map.setMaxZoom(newZoom);
        }
        if ((forcedZoom === undefined && currentZoom === oldZoom) || currentZoom === forcedZoom) {
          forcedZoom = map.getZoom();
        }
        return false;
      }
      zoomOffset = Math.max(2, Math.min(20, targetZoom)) - map.getZoom();
      syncCamera();
      await nextFrame();
      return alignmentError() <= 5;
    };

    const verifyAlignment = () => {
      clearTimeout(verificationTimer);
      verificationTimer = setTimeout(() => {
        if (!destroyed && petal) {
          try {
            const { width, height } = map.getContainer().getBoundingClientRect();
            if (Math.min(width, height) < 40) {
              return;
            }
            if (alignmentError(true) > 5) {
              onFailure();
            }
          } catch {
            onFailure();
          }
        }
      }, 400);
    };

    const onRasterLoaded = () => {
      rasterLoaded = true;
    };

    const onMapError = () => {
      if (!destroyed) {
        onFailure();
      }
    };

    const activate = async () => {
      try {
        const { key, coordinateRegion } = await getPetalMapKey({ signal: controller.signal });
        if (!key) {
          throw new Error('Huawei Maps is unavailable');
        }
        const sdk = await loadPetalMapSdk(key);
        if (destroyed) {
          return;
        }
        needsConversion = createPetalRegionPredicate(coordinateRegion);
        coordinates = createPetalCoordinateConverter(sdk.HWCoordinateConverter, needsConversion);

        if (!map.getStyle()) {
          onPrepare();
          for (let attempt = 0; attempt < 50 && !map.getStyle() && !destroyed; attempt++) {
            await new Promise<void>((resolve) => setTimeout(resolve, 100));
          }
          if (destroyed) {
            return;
          }
          if (!map.getStyle()) {
            throw new Error('Unable to initialize the map overlay');
          }
        }

        oldProjection = map.getProjection() ?? { type: 'mercator' };
        oldMaxPitch = map.getMaxPitch();
        oldPitch = map.getPitch();
        oldMinZoom = map.getMinZoom();
        oldMaxZoom = map.getMaxZoom();
        oldZoom = map.getZoom();
        changedProjection = true;
        map.setProjection({ type: 'mercator' });
        map.setMaxPitch(0);
        constrainMinZoom();
        const { lat, lng } = map.getCenter();
        stopWatchingTiles = watchPetalMapTiles(
          controller.signal,
          () => (tileLoaded = true),
          () => {
            if (!destroyed) {
              onFailure();
            }
          },
        );
        petal = new sdk.HWMap(container, {
          center: toPetal([{ lat, lng }])[0],
          zoom: Math.max(2, Math.min(20, map.getZoom() + zoomOffset)),
          minZoom: 2,
          maxZoom: 20,
          language: 'zh',
          sourceType: 'raster',
          presetStyleId: dark ? 'night' : 'standard',
          zoomControl: false,
        });
        // Wait for a successful tile request and raster render before replacing the original map.
        petal.on('rasterloaded', onRasterLoaded);
        petal.on('error', onMapError);

        let aligned = false;
        for (let attempt = 0; attempt < 100 && !destroyed; attempt++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 100));
          if (destroyed) {
            return;
          }
          try {
            syncCamera();
            if ((await calibrate()) && rasterLoaded && tileLoaded && alignmentError(true) <= 5) {
              aligned = true;
              break;
            }
          } catch {
            // The SDK may not be ready to project coordinates yet.
          }
        }
        if (!aligned || destroyed) {
          throw new Error('Huawei Maps is unavailable');
        }

        constrainMinZoom();
        map.setMaxZoom(Math.min(oldMaxZoom, 20 - zoomOffset));
        syncCamera();
        map.on('move', scheduleSync);
        map.on('resize', resize);
        map.on('moveend', verifyAlignment);
        verifyMarkers = verifyAlignment;
        onReady((point) => {
          try {
            const expected = map.project(point);
            const actual = petal!.toScreenLocation(toPetal([point])[0]);
            return Math.hypot(actual.x - expected.x, actual.y - expected.y) <= 5;
          } catch {
            return false;
          }
        });
      } catch {
        if (!destroyed) {
          onFailure();
        }
      }
    };
    void activate();

    return () => {
      destroyed = true;
      verifyMarkers = undefined;
      controller.abort();
      stopWatchingTiles?.();
      clearTimeout(verificationTimer);
      map.off('move', scheduleSync);
      map.off('resize', resize);
      map.off('moveend', verifyAlignment);
      try {
        petal?.un('rasterloaded', onRasterLoaded);
        petal?.un('error', onMapError);
        petal?.destroy();
      } finally {
        if (changedProjection && oldProjection) {
          map.setMinZoom(oldMinZoom);
          map.setMaxZoom(oldMaxZoom);
          if (oldZoom !== undefined && forcedZoom !== undefined && map.getZoom() === forcedZoom) {
            map.setZoom(oldZoom);
          }
          map.setMaxPitch(oldMaxPitch);
          map.setPitch(oldPitch);
          map.setProjection(oldProjection);
        }
      }
    };
  });
</script>

<div bind:this={container} class="pointer-events-none absolute inset-0 -z-10 overflow-hidden" aria-hidden="true"></div>
