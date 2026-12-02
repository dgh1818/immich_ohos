import { Stats, promises as fs } from 'node:fs';
import { AssetType } from 'src/enum.js';

export type OhosLivePhotoCheckResult = {
  hasOhosLivePhoto: number;
  ohosFileSize: number;
  ohosVideoOffset: number;
  ohosExtraDataSize?: number;
  ohosLivePhotoId?: string;
  source?: 'embedded' | 'metadata' | 'xtStyle' | 'videoCoverTime';
};

const OHOS_LIVE_PHOTO_VIDEO_ID_REGEX = /20\d{15}/;

export async function processOhosLivePhoto(
  filePath: string,
  fileSize: number,
  liveSize: number,
  extraDataSize?: number,
): Promise<Buffer> {
  if (liveSize < 0) {
    throw new Error(`Invalid Ohos live photo metadata: liveSize=${liveSize}`);
  }

  const videoStart = fileSize - liveSize - 40;
  const videoEnd = fileSize - (extraDataSize ?? 60);
  if (videoStart < 0 || videoStart >= videoEnd) {
    throw new Error(
      `Invalid Ohos live photo layout: fileSize=${fileSize}, liveSize=${liveSize}, extraDataSize=${extraDataSize}`,
    );
  }

  const videoLength = videoEnd - videoStart;
  const fd = await fs.open(filePath, 'r');

  try {
    const video = Buffer.alloc(videoLength);
    await fd.read(video, 0, videoLength, videoStart);
    return video;
  } finally {
    await fd.close();
  }
}

function findOhosLivePhotoId(buffer: Buffer, marker?: string): string | undefined {
  const text = buffer.toString('latin1');
  const markerIndex = marker ? text.indexOf(marker) : -1;
  const haystack = marker && markerIndex >= 0 ? text.slice(markerIndex) : text;
  return OHOS_LIVE_PHOTO_VIDEO_ID_REGEX.exec(haystack)?.[0];
}

async function readOhosLivePhotoIdFromImage(filePath: string, fileSize: number): Promise<string | undefined> {
  const headLength = Math.min(fileSize, 8 * 1024 * 1024);
  const tailLength = Math.min(fileSize, 2 * 1024 * 1024);
  const fd = await fs.open(filePath, 'r');

  try {
    const head = Buffer.alloc(headLength);
    const { bytesRead: headBytesRead } = await fd.read(head, 0, headLength, 0);
    const headMatch = findOhosLivePhotoId(head.slice(0, headBytesRead));
    if (headMatch) {
      return headMatch;
    }

    if (fileSize <= headLength) {
      return undefined;
    }

    const tail = Buffer.alloc(tailLength);
    const { bytesRead: tailBytesRead } = await fd.read(tail, 0, tailLength, fileSize - tailLength);
    return findOhosLivePhotoId(tail.slice(0, tailBytesRead));
  } finally {
    await fd.close();
  }
}

export async function checkOhosLivePhoto(filePath: string, assetType: AssetType): Promise<OhosLivePhotoCheckResult> {
  let hasOhosLivePhoto = 0;
  const ohosVideoOffset = -1;
  let stats: Stats;
  try {
    stats = await fs.stat(filePath);
  } catch {
    return { hasOhosLivePhoto, ohosFileSize: 0, ohosVideoOffset };
  }

  const ohosFileSize = stats.size;
  const minSize = 61;
  if (ohosFileSize < minSize) {
    return { hasOhosLivePhoto, ohosFileSize, ohosVideoOffset };
  }
  if (assetType === AssetType.Image) {
    const tailLength = Math.min(64, ohosFileSize);
    const tailBuffer = Buffer.alloc(tailLength);
    const fd = await fs.open(filePath, 'r');
    try {
      await fd.read(tailBuffer, 0, tailLength, ohosFileSize - tailLength);
    } finally {
      await fd.close();
    }

    const liveTag = tailBuffer.subarray(tailLength - 20).toString('latin1');
    if (liveTag.startsWith('LIVE_')) {
      const liveSize = Number.parseInt(liveTag.slice(5), 10);
      if (!Number.isNaN(liveSize) && liveSize > 20 && liveSize < ohosFileSize - 40) {
        const versionTag = tailBuffer
          .subarray(tailLength - 60, tailLength - 40)
          .toString('latin1')
          .trim();
        const versionMatch = /^[vV]\d+_[fF]\d+(_c)?$/.exec(versionTag);
        if (versionMatch) {
          let extraDataSize = 60;
          if (versionMatch[1] === '_c') {
            if (tailLength < 64) {
              return { hasOhosLivePhoto, ohosFileSize, ohosVideoOffset };
            }
            const cineLength = tailBuffer.readUInt32BE(tailLength - 64);
            extraDataSize = 60 + 4 + cineLength;
          }
          hasOhosLivePhoto = 1;
          return {
            hasOhosLivePhoto,
            ohosFileSize,
            ohosVideoOffset: liveSize,
            ohosExtraDataSize: extraDataSize,
            source: 'embedded',
          };
        }
      }
    }
  }

  let startPos: number = 0;
  const tailLen_2 = 2 * 1024 * 1024;

  if (!hasOhosLivePhoto && assetType === AssetType.Image) {
    startPos = Math.max(0, ohosFileSize - tailLen_2);
  }

  if (startPos < 0) {
    hasOhosLivePhoto = 0;
    return { hasOhosLivePhoto, ohosFileSize, ohosVideoOffset };
  }

  if (assetType === AssetType.Image) {
    const buffer = Buffer.alloc(tailLen_2);
    const fd_2 = await fs.open(filePath, 'r');
    try {
      const { bytesRead } = await fd_2.read(buffer, 0, tailLen_2, startPos);
      const hay = buffer.slice(0, bytesRead);
      const needle = Buffer.from('MovingPhotoMeta', 'utf8');
      const foundIndex = hay.indexOf(needle);
      const isMatch = foundIndex !== -1;
      hasOhosLivePhoto = isMatch ? 2 : 0;
      if (isMatch) {
        hasOhosLivePhoto = 2;
        return {
          hasOhosLivePhoto,
          ohosFileSize,
          ohosVideoOffset,
          ohosLivePhotoId: await readOhosLivePhotoIdFromImage(filePath, ohosFileSize),
          source: 'metadata',
        };
      }
    } finally {
      await fd_2.close();
    }
  }

  if (!hasOhosLivePhoto && assetType === AssetType.Image) {
    const tailLen3 = 100;
    const startPos3 = Math.max(0, ohosFileSize - tailLen3);

    const buffer3 = Buffer.alloc(tailLen3);
    const fd3 = await fs.open(filePath, 'r');
    try {
      const { bytesRead } = await fd3.read(buffer3, 0, tailLen3, startPos3);
      const hay = buffer3.slice(0, bytesRead);
      const needle = Buffer.from('XtStyle', 'utf8');
      const foundIndex = hay.indexOf(needle);
      if (foundIndex !== -1) {
        hasOhosLivePhoto = 2;
        return {
          hasOhosLivePhoto,
          ohosFileSize,
          ohosVideoOffset,
          ohosLivePhotoId: await readOhosLivePhotoIdFromImage(filePath, ohosFileSize),
          source: 'xtStyle',
        };
      }
    } finally {
      await fd3.close();
    }
  }

  if (assetType === AssetType.Video) {
    const tailLen = 4096;
    const startPos4 = Math.max(0, ohosFileSize - tailLen);

    const buffer4 = Buffer.alloc(tailLen);
    const fd4 = await fs.open(filePath, 'r');
    try {
      const { bytesRead } = await fd4.read(buffer4, 0, tailLen, startPos4);
      const hay = buffer4.slice(0, bytesRead);
      const needle = Buffer.from('mdtacom.openharmony.covertime', 'utf8');
      const foundIndex = hay.indexOf(needle);
      const isMatch = foundIndex !== -1;
      hasOhosLivePhoto = isMatch ? 2 : 0;
      const ohosLivePhotoId = isMatch ? findOhosLivePhotoId(hay, 'com.openharmony.videoId') : undefined;
      return {
        hasOhosLivePhoto,
        ohosFileSize,
        ohosVideoOffset,
        ohosLivePhotoId,
        source: isMatch ? 'videoCoverTime' : undefined,
      };
    } finally {
      await fd4.close();
    }
  }

  return { hasOhosLivePhoto, ohosFileSize, ohosVideoOffset };
}
