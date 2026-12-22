/**
 * Zero-re-encode QuickTime MOV -> MP4 container swap.
 *
 * Both containers are ISO-BMFF: the media bytes are copied verbatim and only the file header
 * (ftyp + moov) is rewritten, with every chunk offset shifted to match the new layout.
 */

export const CONTAINER_MOV = 'mov';
export const CONTAINER_MP4 = 'mp4';

const QUICKTIME_BRAND = 'qt  ';
// Leading boxes of QuickTime files written before the ftyp box existed.
const LEGACY_QUICKTIME_BOXES: string[] = ['moov', 'mdat', 'wide', 'free', 'skip', 'pnot'];
// Sample entries an MP4 consumer is expected to decode; anything else is left to the transcoder.
const MP4_VIDEO_FORMATS: string[] = ['avc1', 'avc3', 'hvc1', 'hev1', 'dvh1', 'dvhe', 'dva1', 'dvav', 'dvp1', 'vp09', 'av01'];
const MP4_AUDIO_FORMATS: string[] = ['mp4a', 'ac-3', 'ec-3', 'Opus', 'fLaC'];

const TWO_POW_32 = 4294967296;
const UINT32_MAX = 4294967295;
const MAX_MOOV_BYTES = 64 * 1024 * 1024;

/** The file has no track the system would decode from an MP4 container. */
export class UnsupportedCodecError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'UnsupportedCodecError';
  }
}

/** The source video (read) and the converted file (append). */
export interface RemuxFile {
  size(): number;
  // Exactly `length` bytes of the source starting at `offset`.
  read(offset: number, length: number): Promise<Uint8Array>;
  append(bytes: Uint8Array): Promise<void>;
  // Appends `length` source bytes starting at `offset`.
  copy(offset: number, length: number): Promise<void>;
}

export class RemuxStats {
  keptTracks: number = 0;
  droppedTracks: number = 0;
}

class Box {
  type: string = '';
  start: number = 0; // First byte of the box header.
  content: number = 0; // First byte after the header.
  end: number = 0; // One past the last byte.
}

class FileLayout {
  moovOffset: number = 0;
  moovLength: number = 0;
  dataStart: number = -1;
  dataEnd: number = -1;
}

class Track {
  box: Box = new Box();
  id: number = 0;
  handler: string = '';
  format: string = '';
  offsets: Box | null = null;
  keep: boolean = false; // A video or audio track; auxiliary tracks are dropped.
  compatible: boolean = false;
  tref: Box | null = null;
  references: Box[] = []; // tref children that survive.
  rebuild: boolean = false; // trak must be rewritten because its tref shrank.
}

class Plan {
  header: Uint8Array = new Uint8Array(0);
  stats: RemuxStats = new RemuxStats();
}

/** Names the real container from the leading bytes of a video, '' when it is not ISO-BMFF. */
export function detectContainer(head: Uint8Array): string {
  if (head.byteLength < 8) return '';
  const view = viewOf(head);
  const type = readType(view, 4);
  if (type !== 'ftyp') {
    return LEGACY_QUICKTIME_BOXES.indexOf(type) >= 0 ? CONTAINER_MOV : '';
  }
  if (head.byteLength < 12) return CONTAINER_MP4;
  const end = Math.min(view.getUint32(0), head.byteLength);
  if (readType(view, 8) === QUICKTIME_BRAND) return CONTAINER_MOV;
  for (let at = 16; at + 4 <= end; at += 4) {
    if (readType(view, at) === QUICKTIME_BRAND) return CONTAINER_MOV;
  }
  return CONTAINER_MP4;
}

export async function remuxToMp4(file: RemuxFile): Promise<RemuxStats> {
  const fileSize = file.size();
  const layout = await readFileLayout(file, fileSize);
  if (layout.moovLength > MAX_MOOV_BYTES) throw new Error(`moov too large: ${layout.moovLength}`);
  const plan = planHeader(await file.read(layout.moovOffset, layout.moovLength), layout.dataStart, layout.dataEnd);
  const dataLength = layout.dataEnd - layout.dataStart;
  await file.append(plan.header);
  await file.append(mdatHeader(dataLength));
  await file.copy(layout.dataStart, dataLength);
  return plan.stats;
}

async function readFileLayout(file: RemuxFile, fileSize: number): Promise<FileLayout> {
  const layout = new FileLayout();
  let offset = 0;
  while (offset + 8 <= fileSize) {
    const head = await file.read(offset, Math.min(16, fileSize - offset));
    const box = readHeader(viewOf(head), 0, fileSize - offset, true);
    // Boxes are placed relative to their 16-byte header, so move them to where the file has them.
    box.start += offset;
    box.content += offset;
    box.end += offset;
    if (box.type === 'moov') {
      if (layout.moovLength > 0) throw new Error('More than one moov box');
      layout.moovOffset = box.content;
      layout.moovLength = box.end - box.content;
    } else if (box.type === 'mdat') {
      const start = box.content;
      layout.dataStart = layout.dataStart < 0 ? start : Math.min(layout.dataStart, start);
      layout.dataEnd = Math.max(layout.dataEnd, box.end);
    } else if (box.type === 'moof' || box.type === 'mfra') {
      throw new Error('Fragmented files are not supported');
    }
    offset = box.end;
  }
  if (layout.moovLength <= 0 || layout.dataStart < 0 || layout.dataEnd <= layout.dataStart) {
    throw new Error(`No moov or mdat: moovLength=${layout.moovLength}, data=[${layout.dataStart}, ${layout.dataEnd})`);
  }
  return layout;
}

function planHeader(moov: Uint8Array, dataStart: number, dataEnd: number): Plan {
  const view = viewOf(moov);
  const children = childBoxes(view, 0, moov.byteLength);
  const tracks: Track[] = [];
  const keptIds = new Set<number>();
  let videos = 0;
  for (const child of children) {
    if (child.type !== 'trak') continue;
    const track = parseTrack(view, child);
    tracks.push(track);
    if (!track.keep) continue;
    if (!track.compatible) {
      throw new UnsupportedCodecError(`Track ${track.handler}/${track.format || '?'} cannot be copied into an MP4`);
    }
    keptIds.add(track.id);
    if (track.handler === 'vide') videos++;
  }
  if (videos === 0) throw new UnsupportedCodecError('No video track');

  const plan = new Plan();
  let moovLength = 8;
  let index = 0;
  for (const child of children) {
    if (child.type !== 'trak') {
      moovLength += child.end - child.start;
      continue;
    }
    const track = tracks[index++];
    if (!track.keep) {
      plan.stats.droppedTracks++;
      continue;
    }
    plan.stats.keptTracks++;
    dropDanglingReferences(view, track, keptIds);
    moovLength += track.rebuild ? rebuiltTrakLength(view, track) : track.box.end - track.box.start;
  }

  const ftyp = makeFtyp();
  const dataLength = dataEnd - dataStart;
  const mdatHeaderLength = dataLength > UINT32_MAX - 8 ? 16 : 8;
  const shift = ftyp.byteLength + moovLength + mdatHeaderLength - dataStart;
  for (const track of tracks) {
    const offsets = track.offsets;
    if (track.keep && offsets !== null) patchOffsets(view, offsets, dataStart, dataEnd, shift);
  }

  const header = new Uint8Array(ftyp.byteLength + moovLength);
  const out = viewOf(header);
  let at = 0;
  header.set(ftyp, at);
  at += ftyp.byteLength;
  writeBoxHeader(out, at, moovLength, 'moov');
  at += 8;
  index = 0;
  for (const child of children) {
    if (child.type === 'trak') {
      const track = tracks[index++];
      if (!track.keep) continue;
      if (track.rebuild) {
        at = writeRebuiltTrak(moov, header, out, at, view, track);
        continue;
      }
    }
    header.set(moov.subarray(child.start, child.end), at);
    at += child.end - child.start;
  }
  if (at !== header.byteLength) throw new Error(`Header size mismatch: ${at} != ${header.byteLength}`);
  plan.header = header;
  return plan;
}

function parseTrack(view: DataView, trak: Box): Track {
  const track = new Track();
  track.box = trak;
  for (const box of childBoxes(view, trak.content, trak.end)) {
    if (box.type === 'tkhd') {
      const version = view.getUint8(box.content);
      if (box.end - box.content < (version === 1 ? 20 : 12)) throw new Error(`Truncated tkhd at ${box.start}`);
      track.id = view.getUint32(box.content + (version === 1 ? 16 : 8));
    } else if (box.type === 'tref') {
      track.tref = box;
    } else if (box.type === 'mdia') {
      parseMedia(view, box, track);
    }
  }
  const formats = track.handler === 'vide' ? MP4_VIDEO_FORMATS : track.handler === 'soun' ? MP4_AUDIO_FORMATS : [];
  track.keep = track.handler === 'vide' || track.handler === 'soun';
  track.compatible = track.keep && formats.indexOf(track.format) >= 0 && track.offsets !== null;
  return track;
}

function parseMedia(view: DataView, mdia: Box, track: Track): void {
  for (const box of childBoxes(view, mdia.content, mdia.end)) {
    if (box.type === 'hdlr') {
      if (box.end - box.content < 12) throw new Error(`Truncated hdlr at ${box.start}`);
      track.handler = readType(view, box.content + 8);
    } else if (box.type === 'minf') {
      for (const minf of childBoxes(view, box.content, box.end)) {
        if (minf.type !== 'stbl') continue;
        for (const stbl of childBoxes(view, minf.content, minf.end)) {
          if (stbl.type === 'stsd') {
            if (stbl.end - stbl.content < 16 || view.getUint32(stbl.content + 4) === 0) {
              throw new Error(`Track has no sample description at ${stbl.start}`);
            }
            track.format = readType(view, stbl.content + 12);
          } else if (stbl.type === 'stco' || stbl.type === 'co64') {
            track.offsets = stbl;
          }
        }
      }
    }
  }
}

function dropDanglingReferences(view: DataView, track: Track, keptIds: Set<number>): void {
  const tref = track.tref;
  if (tref === null) return;
  const references = childBoxes(view, tref.content, tref.end);
  for (const reference of references) {
    if (referencesKeptTrack(view, reference, keptIds)) track.references.push(reference);
  }
  track.rebuild = track.references.length !== references.length;
}

function referencesKeptTrack(view: DataView, reference: Box, keptIds: Set<number>): boolean {
  if ((reference.end - reference.content) % 4 !== 0) return true;
  for (let at = reference.content; at < reference.end; at += 4) {
    if (keptIds.has(view.getUint32(at))) return true;
  }
  return false;
}

function rebuiltTrakLength(view: DataView, track: Track): number {
  let length = 8;
  for (const child of childBoxes(view, track.box.content, track.box.end)) {
    if (child.type !== 'tref') length += child.end - child.start;
  }
  if (track.references.length > 0) {
    length += 8;
    for (const reference of track.references) length += reference.end - reference.start;
  }
  return length;
}

function patchOffsets(view: DataView, box: Box, dataStart: number, dataEnd: number, shift: number): void {
  const is64 = box.type === 'co64';
  const count = view.getUint32(box.content + 4);
  const first = box.content + 8;
  if (first + count * (is64 ? 8 : 4) > box.end) throw new Error(`Chunk offsets overrun ${box.type} at ${box.start}`);
  for (let i = 0; i < count; i++) {
    const at = first + i * (is64 ? 8 : 4);
    const old = is64 ? view.getUint32(at) * TWO_POW_32 + view.getUint32(at + 4) : view.getUint32(at);
    if (old < dataStart || old >= dataEnd) throw new Error(`Chunk offset ${old} is outside the media data`);
    const value = old + shift;
    if (is64) {
      view.setUint32(at, Math.floor(value / TWO_POW_32));
      view.setUint32(at + 4, value % TWO_POW_32);
    } else {
      if (value > UINT32_MAX) throw new Error(`Chunk offset ${value} does not fit stco`);
      view.setUint32(at, value);
    }
  }
}

function writeRebuiltTrak(moov: Uint8Array, header: Uint8Array, out: DataView, at: number, view: DataView,
  track: Track): number {
  writeBoxHeader(out, at, rebuiltTrakLength(view, track), 'trak');
  at += 8;
  for (const child of childBoxes(view, track.box.content, track.box.end)) {
    if (child.type === 'tref') {
      if (track.references.length === 0) continue;
      let length = 8;
      for (const reference of track.references) length += reference.end - reference.start;
      writeBoxHeader(out, at, length, 'tref');
      at += 8;
      for (const reference of track.references) {
        header.set(moov.subarray(reference.start, reference.end), at);
        at += reference.end - reference.start;
      }
      continue;
    }
    header.set(moov.subarray(child.start, child.end), at);
    at += child.end - child.start;
  }
  return at;
}

function childBoxes(view: DataView, start: number, end: number): Box[] {
  const boxes: Box[] = [];
  let offset = start;
  while (offset + 8 <= end) {
    const box = readHeader(view, offset, end, false);
    boxes.push(box);
    offset = box.end;
  }
  return boxes;
}

function readHeader(view: DataView, at: number, limit: number, topLevel: boolean): Box {
  const box = new Box();
  let size = view.getUint32(at);
  box.type = readType(view, at + 4);
  box.start = at;
  if (size === 1) {
    if (view.byteLength < at + 16) throw new Error(`Truncated 64-bit box header at ${at}`);
    size = view.getUint32(at + 8) * TWO_POW_32 + view.getUint32(at + 12);
    box.content = at + 16;
  } else {
    box.content = at + 8;
    if (size === 0) {
      if (!topLevel) throw new Error(`Box ${box.type} at ${at} has no size`);
      size = limit - at;
    }
  }
  if (!Number.isSafeInteger(size) || size < box.content - at || size > limit - at) {
    throw new Error(`Invalid ${box.type} box at ${at}: size=${size}`);
  }
  box.end = at + size;
  return box;
}

function makeFtyp(): Uint8Array {
  const bytes = new Uint8Array(28);
  const view = viewOf(bytes);
  writeBoxHeader(view, 0, bytes.byteLength, 'ftyp');
  writeType(view, 8, 'isom');
  view.setUint32(12, 0x200);
  writeType(view, 16, 'isom');
  writeType(view, 20, 'iso2');
  writeType(view, 24, 'mp41');
  return bytes;
}

function mdatHeader(dataLength: number): Uint8Array {
  const bytes = new Uint8Array(dataLength > UINT32_MAX - 8 ? 16 : 8);
  const view = viewOf(bytes);
  writeBoxHeader(view, 0, bytes.byteLength === 16 ? 1 : dataLength + 8, 'mdat');
  if (bytes.byteLength === 16) {
    view.setUint32(8, Math.floor(dataLength / TWO_POW_32));
    view.setUint32(12, dataLength % TWO_POW_32);
  }
  return bytes;
}

function viewOf(bytes: Uint8Array): DataView {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
}

function readType(view: DataView, at: number): string {
  return String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3));
}

function writeType(view: DataView, at: number, type: string): void {
  for (let i = 0; i < 4; i++) view.setUint8(at + i, type.charCodeAt(i));
}

function writeBoxHeader(view: DataView, at: number, size: number, type: string): void {
  view.setUint32(at, size);
  writeType(view, at + 4, type);
}
