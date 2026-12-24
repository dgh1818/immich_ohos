import { buffer } from "@kit.ArkTS";
import { sendableContextManager } from "@kit.AbilityKit";
import { dataSharePredicates } from "@kit.ArkData";
import { photoAccessHelper } from "@kit.MediaLibraryKit";
import { image } from "@kit.ImageKit";
import colorSpaceManager from "@ohos.graphics.colorSpaceManager";
import { fileUri } from "@kit.CoreFileKit";
import fs from "@ohos.file.fs";
import nativeBuffer from "../../utils/native_buffer";
import { thumbHashToRGBA } from "./Thumbhash";

export interface LocalBufferResult {
  buffer: ArrayBuffer;
  width: number;
  height: number;
  rowBytes: number;
  isHdr: boolean;
}

@Sendable
export class LocalDecodeFlag {
  cancelled: boolean = false;
}

export interface LocalDecodeResult {
  pointer: number;
  width: number;
  height: number;
  rowBytes: number;
  isHdr: boolean;
  is10Bit: boolean;
  ohosPixelFormat: number;
  colorSpace: number;
}
@Concurrent
export async function decodeThumbhashTask(thumbhash: string): Promise<LocalBufferResult> {
  const inputBuffer = buffer.from(thumbhash, "base64");
  const bytes = new Uint8Array(inputBuffer.buffer);
  const imageOut = thumbHashToRGBA(bytes);
  return {
    buffer: imageOut.pointer,
    width: imageOut.width,
    height: imageOut.height,
    rowBytes: imageOut.stride,
    isHdr: imageOut.isHdr,
  };
}
@Concurrent
export async function readEncodedLocalAssetTask(assetId: string): Promise<ArrayBuffer> {
  const file = fs.openSync(assetId, fs.OpenMode.READ_ONLY);
  try {
    const stat = fs.statSync(file.fd);
    if (stat.size <= 0) {
      throw new Error(`asset is empty: ${assetId}`);
    }

    const buffer = new ArrayBuffer(stat.size);
    const bytesRead = fs.readSync(file.fd, buffer);
    if (bytesRead <= 0) {
      throw new Error(`failed to read asset bytes: ${assetId}`);
    }

    return bytesRead === stat.size ? buffer : buffer.slice(0, bytesRead);
  } finally {
    fs.closeSync(file);
  }
}
@Concurrent
export async function decodeLocalImageTask(
  assetId: string,
  width: number,
  height: number,
  isVideo: boolean,
  allowHdr: boolean,
  sendableUiContext: sendableContextManager.SendableContext,
  flag: LocalDecodeFlag,
): Promise<LocalDecodeResult | undefined> {
  if (flag.cancelled) return undefined;
  const ctx = sendableContextManager.convertToUIAbilityContext(sendableUiContext);
  const makeAspectFitThumbnailSize = (
    requestWidth: number,
    requestHeight: number,
    assetWidth: number,
    assetHeight: number,
    orientation: number,
  ): Size => {
    const orientedWidth =
      orientation === 90 || orientation === 270
        ? assetHeight > 0
          ? assetHeight
          : 1
        : assetWidth > 0
          ? assetWidth
          : 1;
    const orientedHeight =
      orientation === 90 || orientation === 270
        ? assetWidth > 0
          ? assetWidth
          : 1
        : assetHeight > 0
          ? assetHeight
          : 1;

    let boundWidth = requestWidth > 0 ? requestWidth : 0;
    let boundHeight = requestHeight > 0 ? requestHeight : 0;
    if (boundWidth <= 0 && boundHeight <= 0) {
      boundWidth = orientedWidth;
      boundHeight = orientedHeight;
    } else if (boundWidth <= 0) {
      boundWidth = Math.round((boundHeight * orientedWidth) / orientedHeight);
    } else if (boundHeight <= 0) {
      boundHeight = Math.round((boundWidth * orientedHeight) / orientedWidth);
    }

    const scale = Math.min(boundWidth / orientedWidth, boundHeight / orientedHeight);
    return {
      width: Math.max(1, Math.round(orientedWidth * scale)),
      height: Math.max(1, Math.round(orientedHeight * scale)),
    };
  };
  let pixelMap: PixelMap;

  const original = !isVideo && width <= 0 && height <= 0;
  const predicates = new dataSharePredicates.DataSharePredicates();
  predicates.equalTo("uri", assetId);
  const assets = await photoAccessHelper.getPhotoAccessHelper(ctx).getAssets({
    fetchColumns: original ? [photoAccessHelper.PhotoKeys.DYNAMIC_RANGE_TYPE] : ["width", "height", "orientation"],
    predicates: predicates,
  });
  try {
    if (flag.cancelled) return undefined;
    const photoAsset = await assets.getFirstObject();
    if (flag.cancelled) return undefined;
    if (original) {
      const imageSource = image.createImageSource(new fileUri.FileUri(assetId).path);
      const isHdr = photoAsset.get(photoAccessHelper.PhotoKeys.DYNAMIC_RANGE_TYPE) as number;
      try {
        pixelMap = await imageSource.createPixelMap({
          editable: true,
          desiredPixelFormat: isHdr && allowHdr
            ? image.PixelMapFormat.RGBA_1010102
            : image.PixelMapFormat.RGBA_8888,
          desiredDynamicRange: allowHdr ? image.DecodingDynamicRange.AUTO : image.DecodingDynamicRange.SDR,
        });
      } catch (_) {
        pixelMap = await imageSource.createPixelMap({
          editable: true,
          desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
          desiredDynamicRange: allowHdr ? image.DecodingDynamicRange.AUTO : image.DecodingDynamicRange.SDR,
        });
      } finally {
        imageSource.release();
      }
    } else {
      pixelMap = await photoAsset.getThumbnail(makeAspectFitThumbnailSize(
        width,
        height,
        (photoAsset.get(photoAccessHelper.PhotoKeys.WIDTH) as number) || 0,
        (photoAsset.get(photoAccessHelper.PhotoKeys.HEIGHT) as number) || 0,
        (photoAsset.get(photoAccessHelper.PhotoKeys.ORIENTATION) as number) || 0,
      ));
    }
  } finally {
    assets.close();
  }

  try {
    if (flag.cancelled) return undefined;
    let pixelInfo = pixelMap.getImageInfoSync();
    if (pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.BGRA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_1010102) {
      await pixelMap.convertPixelFormat(pixelInfo.isHdr
        ? image.PixelMapFormat.RGBA_1010102
        : image.PixelMapFormat.RGBA_8888);
      pixelInfo = pixelMap.getImageInfoSync();
    }
    if (pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.BGRA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_1010102) {
      throw new Error(`Unsupported local PixelMap format: ${pixelInfo.pixelFormat}`);
    }
    let colorSpace = 0;
    try {
      colorSpace = pixelMap.getColorSpace().getColorSpaceName();
    } catch (_) {
      console.warn("LocalImageTask: PixelMap color space is unavailable");
    }
    const hdrColorSpaces: number[] = [
      colorSpaceManager.ColorSpace.BT2020_HLG, colorSpaceManager.ColorSpace.BT2020_PQ,
      colorSpaceManager.ColorSpace.P3_HLG, colorSpaceManager.ColorSpace.P3_PQ,
      colorSpaceManager.ColorSpace.BT2020_HLG_LIMIT, colorSpaceManager.ColorSpace.BT2020_PQ_LIMIT,
      colorSpaceManager.ColorSpace.P3_HLG_LIMIT, colorSpaceManager.ColorSpace.P3_PQ_LIMIT,
    ];
    // Thumbnails cannot request a dynamic range. Do not guess HLG/PQ if the
    // system says HDR but does not expose a supported transfer function.
    if ((!allowHdr && (pixelInfo.isHdr || hdrColorSpaces.includes(colorSpace))) ||
        (pixelInfo.isHdr && !hdrColorSpaces.includes(colorSpace))) {
      if (allowHdr) {
        console.warn(`LocalImageTask: unsupported HDR color space ${colorSpace}; requesting SDR`);
      }
      await pixelMap.toSdr();
      pixelInfo = pixelMap.getImageInfoSync();
      if (pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_8888 &&
          pixelInfo.pixelFormat !== image.PixelMapFormat.BGRA_8888 &&
          pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_1010102) {
        await pixelMap.convertPixelFormat(image.PixelMapFormat.RGBA_8888);
        pixelInfo = pixelMap.getImageInfoSync();
      }
      colorSpace = 0;
      try {
        colorSpace = pixelMap.getColorSpace().getColorSpaceName();
      } catch (_) {
        console.warn("LocalImageTask: SDR PixelMap color space is unavailable");
      }
      if (pixelInfo.isHdr || hdrColorSpaces.includes(colorSpace)) {
        throw new Error("PixelMap remained HDR after SDR conversion");
      }
    }
    if (pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.BGRA_8888 &&
        pixelInfo.pixelFormat !== image.PixelMapFormat.RGBA_1010102) {
      throw new Error(`Unsupported local PixelMap format: ${pixelInfo.pixelFormat}`);
    }
    const actualWidth = pixelInfo.size.width;
    const actualHeight = pixelInfo.size.height;
    const bytesPerPixel = 4;
    const rowBytes = actualWidth * bytesPerPixel;
    let stride = pixelInfo.stride ?? rowBytes;
    if (stride > 0 && stride < rowBytes) {
      // Some devices may report stride in pixels; normalize to bytes.
      stride = stride >= actualWidth ? stride * bytesPerPixel : rowBytes;
    }
    if (stride <= 0) {
      stride = rowBytes;
    }

    if (flag.cancelled) return undefined;
    if (stride < rowBytes) {
      stride = rowBytes;
    }
    const buffer: ArrayBuffer = new ArrayBuffer(Math.max(stride * actualHeight, pixelMap.getPixelBytesNumber()));
    pixelMap.readPixelsToBufferSync(buffer);
    const length = rowBytes * actualHeight;
    if (length <= 0) {
      throw new Error(
        `decoded local image (${actualWidth}x${actualHeight}, stride=${stride}) buffer is empty`,
      );
    }

    // ImageDescriptor.raw expects premultiplied RGBA/BGRA pixels.
    if (pixelInfo.alphaType === image.AlphaType.OPAQUE) {
      const pixels = new Uint32Array(buffer, 0, actualWidth * actualHeight);
      const alphaMask = pixelInfo.pixelFormat === image.PixelMapFormat.RGBA_1010102
        ? 0xc0000000 : 0xff000000;
      for (let i = 0; i < pixels.length; i++) {
        pixels[i] |= alphaMask;
      }
    } else if (pixelInfo.alphaType === image.AlphaType.UNPREMUL) {
      if (pixelInfo.pixelFormat === image.PixelMapFormat.RGBA_1010102) {
        const pixels = new Uint32Array(buffer, 0, actualWidth * actualHeight);
        for (let i = 0; i < pixels.length; i++) {
          const pixel = pixels[i];
          const alpha = pixel >>> 30;
          const red = Math.round((pixel & 0x3ff) * alpha / 3);
          const green = Math.round(((pixel >>> 10) & 0x3ff) * alpha / 3);
          const blue = Math.round(((pixel >>> 20) & 0x3ff) * alpha / 3);
          pixels[i] = (red | (green << 10) | (blue << 20) | (alpha << 30)) >>> 0;
        }
      } else {
        const pixels = new Uint8Array(buffer, 0, length);
        for (let i = 0; i < length; i += 4) {
          const alpha = pixels[i + 3];
          pixels[i] = Math.round(pixels[i] * alpha / 255);
          pixels[i + 1] = Math.round(pixels[i + 1] * alpha / 255);
          pixels[i + 2] = Math.round(pixels[i + 2] * alpha / 255);
        }
      }
    } else if (pixelInfo.alphaType === image.AlphaType.UNKNOWN) {
      console.warn("LocalImageTask: PixelMap alpha type is unknown; treating pixels as premultiplied");
    }

    if (flag.cancelled) return undefined;
    const pointer = nativeBuffer.allocate(length);
    if (pointer === 0) {
      throw new Error(
        `decoded local image (${actualWidth}x${actualHeight}, stride=${stride}, bytes=${length}) native pointer allocation failed`,
      );
    }

    try {
      const copied = nativeBuffer.copy(buffer, pointer, 0, length);
      if (copied !== length) {
        throw new Error(
          `decoded local image (${actualWidth}x${actualHeight}, stride=${stride}, bytes=${length}) native copy failed`,
        );
      }
    } catch (error) {
      try {
        nativeBuffer.free(pointer);
      } catch (_) {}
      throw error as Error;
    }

    return {
      pointer,
      width: actualWidth,
      height: actualHeight,
      rowBytes: rowBytes,
      isHdr: pixelInfo.isHdr,
      is10Bit: pixelInfo.pixelFormat === image.PixelMapFormat.RGBA_1010102,
      ohosPixelFormat: pixelInfo.pixelFormat,
      colorSpace: colorSpace,
    };
  } finally {
    pixelMap.release();
  }
}
