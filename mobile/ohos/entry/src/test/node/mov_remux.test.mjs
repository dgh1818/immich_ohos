// Off-device regression for MovRemux.ets. Node strips the TypeScript types itself, so the ArkTS
// module runs unchanged. ffmpeg and ffprobe must be on PATH; set MOV_REMUX_SAMPLE to a real phone
// recording to include it as well.
//   node --test mobile/ohos/entry/src/test/node/mov_remux.test.mjs

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import {
  closeSync, copyFileSync, mkdtempSync, openSync, readFileSync, readSync, rmSync, statSync, writeFileSync, writeSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const scratch = mkdtempSync(join(tmpdir(), 'mov-remux-'));
process.on('exit', () => rmSync(scratch, { recursive: true, force: true }));

const moduleFile = join(scratch, 'MovRemux.mts');
copyFileSync(join(dirname(fileURLToPath(import.meta.url)), '../../main/ets/plugins/VideoTranscoder/MovRemux.ets'), moduleFile);
const { detectContainer, remuxToMp4, UnsupportedCodecError } = await import(pathToFileURL(moduleFile).href);

const run = (command, args) => execFileSync(command, args, { stdio: ['ignore', 'pipe', 'pipe'] }).toString();
const hasFfmpeg = (() => {
  try {
    run('ffmpeg', ['-version']);
    return true;
  } catch (_) {
    return false;
  }
})();
const needsFfmpeg = (extra = false) => ({ skip: !hasFfmpeg ? 'ffmpeg is not on PATH' : extra });

const ffmpeg = (...args) => run('ffmpeg', ['-v', 'error', '-y', ...args]);
const ffprobe = (file, entries, ...options) =>
  JSON.parse(run('ffprobe', ['-v', 'error', ...options, '-show_entries', entries, '-of', 'json', file]));
const head = (file, length = 256) => readFileSync(file).subarray(0, length);
// MD5 over the copied packets of one stream, i.e. of the bitstream as stored in the file.
const streamHash = (file, codecType) => run('ffmpeg',
  ['-v', 'error', '-i', file, '-map', `0:${{ video: 'v', audio: 'a' }[codecType]}`, '-c', 'copy', '-f', 'hash', '-hash', 'md5', '-']).trim();
const streams = (file) => ffprobe(file, 'stream=codec_type,codec_name').streams;
const mediaStreams = (file) => streams(file).filter((stream) => stream.codec_type === 'video' || stream.codec_type === 'audio');
// Decoding keeps going after broken frames and still exits cleanly, so any diagnostic is a failure.
const decodeDiagnostics = (file, ...extra) =>
  spawnSync('ffmpeg', ['-v', 'error', '-i', file, ...extra, '-f', 'null', '-'], { encoding: 'utf8' });
const decodes = (file, ...extra) => {
  const result = decodeDiagnostics(file, ...extra);
  assert.equal(result.status, 0, `ffmpeg exited with ${result.status}: ${result.stderr}`);
  assert.equal(result.stderr.trim(), '', 'the decoder reported errors');
};

// An independent box walker, so that the checks do not depend on the code under test.
const boxes = (buf, start = 0, end = buf.length) => {
  const found = [];
  for (let at = start; at + 8 <= end;) {
    let size = buf.readUInt32BE(at);
    let header = 8;
    if (size === 1) {
      size = Number(buf.readBigUInt64BE(at + 8));
      header = 16;
    } else if (size === 0) {
      size = end - at;
    }
    found.push({ type: buf.toString('latin1', at + 4, at + 8), start: at, content: at + header, end: at + size });
    at += size;
  }
  return found;
};
const children = (buf, box) => boxes(buf, box.content, box.end);
const find = (buf, start, path) =>
  path.reduce((current, type) => children(buf, current).find((child) => child.type === type), start);
const topLevel = (file) => boxes(readFileSync(file)).map((box) => box.type);
const brand = (file) => readFileSync(file).toString('latin1', 8, 12);
const mediaBytes = (file) => {
  const mdats = boxes(readFileSync(file)).filter((box) => box.type === 'mdat');
  return readFileSync(file).subarray(mdats[0].content, mdats.at(-1).end);
};

// A copy of `box` in which the children selected by `replace` are swapped for the returned buffers.
const withChildren = (buf, box, replace) => {
  const parts = children(buf, box).map((child) => replace(child) ?? buf.subarray(child.start, child.end));
  const out = Buffer.alloc(8 + parts.reduce((length, part) => length + part.length, 0));
  out.writeUInt32BE(out.length);
  buf.copy(out, 4, box.start + 4, box.start + 8);
  let at = 8;
  for (const part of parts) {
    part.copy(out, at);
    at += part.length;
  }
  return out;
};
// `map` receives every child of the track's sample table.
const mapStbl = (buf, trak, map) => {
  const inside = (current, type, next) =>
    withChildren(buf, current, (child) => (child.type === type ? next(child) : undefined));
  return inside(trak, 'mdia', (mdia) => inside(mdia, 'minf', (minf) =>
    inside(minf, 'stbl', (stbl) => withChildren(buf, stbl, map))));
};
const box = (type, body) => {
  const out = Buffer.alloc(8 + body.length);
  out.writeUInt32BE(out.length);
  out.write(type, 4);
  body.copy(out, 8);
  return out;
};

class FileRemux {
  constructor(source, target) {
    this.source = openSync(source, 'r');
    this.target = openSync(target, 'w');
    this.bytes = statSync(source).size;
  }

  size() {
    return this.bytes;
  }

  async read(offset, length) {
    // Small buffers come from a shared pool, so the returned view can sit inside a larger one.
    const buffer = Buffer.allocUnsafe(length);
    for (let done = 0; done < length;) {
      const read = readSync(this.source, buffer, done, length - done, offset + done);
      assert.ok(read > 0, `short read at ${offset + done}`);
      done += read;
    }
    return new Uint8Array(buffer.buffer, buffer.byteOffset, length);
  }

  async append(bytes) {
    writeSync(this.target, bytes);
  }

  async copy(offset, length) {
    const buffer = Buffer.alloc(1 << 20);
    for (let done = 0; done < length;) {
      const read = readSync(this.source, buffer, 0, Math.min(buffer.length, length - done), offset + done);
      assert.ok(read > 0, `short read at ${offset + done}`);
      writeSync(this.target, buffer.subarray(0, read));
      done += read;
    }
  }

  close() {
    closeSync(this.source);
    closeSync(this.target);
  }
}

const remux = async (source) => {
  // Never next to the source: MOV_REMUX_SAMPLE can point into a photo library.
  const target = join(scratch, `${basename(source)}.out.mp4`);
  const file = new FileRemux(source, target);
  try {
    return { target, stats: await remuxToMp4(file) };
  } finally {
    file.close();
  }
};

const encode = (name, ...args) => {
  const file = join(scratch, name);
  ffmpeg(
    '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30',
    '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100',
    '-t', '3', ...args, file,
  );
  return file;
};

// Every media stream is stored unchanged and the result is a faststart MP4. A real recording can
// carry timestamps the null muxer complains about, so its diagnostics are matched against the
// original's instead of having to be empty.
const assertSameMedia = (input, output, isRecording = false) => {
  assert.deepEqual(topLevel(output), ['ftyp', 'moov', 'mdat']);
  assert.equal(brand(output), 'isom');
  assert.deepEqual(mediaStreams(output), mediaStreams(input));
  for (const stream of mediaStreams(input)) {
    assert.equal(streamHash(output, stream.codec_type), streamHash(input, stream.codec_type), `${stream.codec_type} bitstream`);
  }
  assert.ok(mediaBytes(output).equals(mediaBytes(input)), 'media bytes are copied verbatim');
  if (!isRecording) {
    decodes(output);
    return;
  }
  const remuxed = decodeDiagnostics(output, '-t', '5');
  assert.equal(remuxed.status, 0, remuxed.stderr);
  assert.equal(remuxed.stderr, decodeDiagnostics(input, '-t', '5').stderr, 'the decoder sees the same stream');
};

test('the container is named by the file header, not by the file name', () => {
  const ftyp = (major, ...compatible) => {
    const bytes = Buffer.alloc(16 + compatible.length * 4);
    bytes.writeUInt32BE(bytes.length);
    bytes.write('ftyp', 4);
    bytes.write(major, 8);
    compatible.forEach((entry, index) => bytes.write(entry, 16 + index * 4));
    return bytes;
  };
  assert.equal(detectContainer(ftyp('qt  ', 'qt  ')), 'mov', 'iPhone recording');
  assert.equal(detectContainer(ftyp('isom', 'isom', 'iso2', 'mp41')), 'mp4');
  assert.equal(detectContainer(ftyp('mp42', 'mp42', 'qt  ')), 'mov', 'QuickTime listed as a compatible brand');
  assert.equal(detectContainer(Buffer.concat([Buffer.from([0, 0, 0, 8]), Buffer.from('moov')])), 'mov', 'predates ftyp');
  assert.equal(detectContainer(Buffer.from('RIFF$\x00\x00\x00WEBPVP8 ')), '', 'not ISO-BMFF');
  assert.equal(detectContainer(Buffer.from([0, 0, 0, 4])), '');
});

test('a QuickTime file with a timecode track becomes a faststart MP4 with identical streams', needsFfmpeg(), async () => {
  const input = encode(
    'h264.mov', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '30', '-bf', '2',
    '-c:a', 'aac', '-ac', '2', '-timecode', '00:00:00:00', '-f', 'mov',
  );
  assert.equal(detectContainer(head(input)), 'mov');
  assert.deepEqual(streams(input).map((stream) => stream.codec_type), ['video', 'audio', 'data']);
  assert.ok(topLevel(input).indexOf('mdat') < topLevel(input).indexOf('moov'), 'moov at the end');

  const { target, stats } = await remux(input);
  assert.deepEqual([stats.keptTracks, stats.droppedTracks], [2, 1]);
  assert.deepEqual(mediaStreams(target), mediaStreams(input));
  assertSameMedia(input, target);
  const timing = (file) => ffprobe(file, 'frame=pts_time,pkt_dts_time', '-select_streams', 'v').frames;
  assert.deepEqual(timing(target), timing(input), 'timestamps survive, B-frames included');
});

test('HDR and rotation metadata live in the copied sample entry and survive', needsFfmpeg(), async () => {
  const input = join(scratch, 'hevc.mov');
  ffmpeg(
    '-display_rotation', '90',
    '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30',
    '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100',
    '-t', '3',
    '-c:v', 'libx265', '-pix_fmt', 'yuv420p10le', '-tag:v', 'hvc1',
    '-x265-params', 'hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:' +
      'master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400',
    '-color_primaries', 'bt2020', '-color_trc', 'smpte2084', '-colorspace', 'bt2020nc',
    '-c:a', 'aac', '-f', 'mov', input,
  );
  const { target, stats } = await remux(input);
  assert.deepEqual([stats.keptTracks, stats.droppedTracks], [2, 0]);
  assertSameMedia(input, target);
  const color = 'stream=color_transfer,color_primaries,color_space,pix_fmt:stream_side_data';
  assert.deepEqual(ffprobe(target, color), ffprobe(input, color));
});

test('a codec MP4 consumers cannot decode is reported instead of being dropped silently', needsFfmpeg(), async () => {
  const pcm = encode('pcm.mov', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'pcm_s16le', '-f', 'mov');
  await assert.rejects(remux(pcm), UnsupportedCodecError);
  const audioOnly = join(scratch, 'audio.mov');
  ffmpeg('-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100', '-t', '1', '-c:a', 'aac', '-f', 'mov', audioOnly);
  await assert.rejects(remux(audioOnly), UnsupportedCodecError);
});

test('files that cannot be rewritten are rejected before anything is written', needsFfmpeg(), async () => {
  const plain = encode('plain.mp4', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-f', 'mp4');
  const fragmented = join(scratch, 'fragmented.mp4');
  ffmpeg('-i', plain, '-c', 'copy', '-movflags', 'frag_keyframe+empty_moov', fragmented);
  await assert.rejects(remux(fragmented), /Fragmented/);
  assert.equal(statSync(`${fragmented}.out.mp4`).size, 0);

  const whole = readFileSync(encode('mov.mov', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-f', 'mov'));
  const moov = boxes(whole).find((entry) => entry.type === 'moov');
  const truncated = join(scratch, 'truncated.mov');
  writeFileSync(truncated, whole.subarray(0, moov.content + 40));
  await assert.rejects(remux(truncated));
  assert.equal(statSync(`${truncated}.out.mp4`).size, 0);

  const empty = join(scratch, 'empty.mp4');
  closeSync(openSync(empty, 'w'));
  await assert.rejects(remux(empty));
});

test('64-bit chunk offsets and several mdat boxes keep pointing at the same bytes', needsFfmpeg(), async () => {
  const input = join(scratch, 'faststart.mov');
  ffmpeg('-i', encode('faststart-source.mov', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-f', 'mov'),
    '-c', 'copy', '-movflags', 'faststart', input);
  const buf = readFileSync(input);
  const ftyp = boxes(buf).find((entry) => entry.type === 'ftyp');
  const moov = boxes(buf).find((entry) => entry.type === 'moov');
  const mdat = boxes(buf).find((entry) => entry.type === 'mdat');

  const toCo64 = (stco) => {
    const count = buf.readUInt32BE(stco.content + 4);
    const out = Buffer.alloc(16 + count * 8);
    out.writeUInt32BE(out.length);
    out.write('co64', 4);
    out.writeUInt32BE(count, 12);
    for (let i = 0; i < count; i++) {
      out.writeBigUInt64BE(BigInt(buf.readUInt32BE(stco.content + 8 + i * 4)), 16 + i * 8);
    }
    return out;
  };
  // The media data stays where it is: a free box takes the moov's place and the new moov goes last.
  const co64Moov = withChildren(buf, moov, (trak) => mapStbl(buf, trak, (child) => (child.type === 'stco' ? toCo64(child) : undefined)));
  const co64 = join(scratch, 'co64.mov');
  writeFileSync(co64, Buffer.concat([
    buf.subarray(0, ftyp.end), box('free', Buffer.alloc(mdat.start - ftyp.end - 8)),
    buf.subarray(mdat.start, mdat.end), co64Moov,
  ]));
  const co64Buf = readFileSync(co64);
  assert.ok(find(co64Buf, boxes(co64Buf).find((entry) => entry.type === 'moov'), ['trak', 'mdia', 'minf', 'stbl', 'co64']));

  // The mdat is split at a chunk boundary around a free box: 16 bytes of free plus the 8-byte
  // header of the second mdat move every later chunk by 24 bytes.
  const chunks = children(buf, moov).filter((child) => child.type === 'trak').flatMap((trak) => {
    const table = find(buf, trak, ['mdia', 'minf', 'stbl']);
    if (!table) return [];
    const offsets = children(buf, table).find((child) => child.type === 'stco' || child.type === 'co64');
    const width = offsets.type === 'co64' ? 8 : 4;
    return Array.from({ length: buf.readUInt32BE(offsets.content + 4) }, (_, i) =>
      offsets.type === 'co64' ? Number(buf.readBigUInt64BE(offsets.content + 8 + i * width)) : buf.readUInt32BE(offsets.content + 8 + i * width));
  });
  const middle = Math.min(...chunks.filter((offset) => offset > mdat.content + (mdat.end - mdat.content) / 2));
  const shiftTail = (stco) => {
    const out = Buffer.from(buf.subarray(stco.start, stco.end));
    for (let i = 0; i < out.readUInt32BE(12); i++) {
      const at = 16 + i * 4;
      if (out.readUInt32BE(at) >= middle) {
        out.writeUInt32BE(out.readUInt32BE(at) + 24, at);
      }
    }
    return out;
  };
  const splitMoov = withChildren(buf, moov, (trak) => mapStbl(buf, trak, (child) => (child.type === 'stco' ? shiftTail(child) : undefined)));
  const split = join(scratch, 'split.mov');
  writeFileSync(split, Buffer.concat([
    buf.subarray(0, moov.start), splitMoov, buf.subarray(moov.end, mdat.start),
    box('mdat', buf.subarray(mdat.content, middle)),
    box('free', Buffer.alloc(8)),
    box('mdat', buf.subarray(middle, mdat.end)),
  ]));
  assert.equal(topLevel(split).filter((type) => type === 'mdat').length, 2);

  for (const crafted of [co64, split]) {
    decodes(crafted);
    const { target, stats } = await remux(crafted);
    assert.deepEqual([stats.keptTracks, stats.droppedTracks], [2, 0]);
    assertSameMedia(crafted, target);
  }
});

test('an MP4 is already in the target container and remuxing it changes no stream', needsFfmpeg(), async () => {
  const input = encode('plain.mp4', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-f', 'mp4');
  assert.equal(detectContainer(head(input)), 'mp4');
  const { target } = await remux(input);
  assertSameMedia(input, target);
});

test('a real recording keeps every media stream', needsFfmpeg(!process.env.MOV_REMUX_SAMPLE ? 'MOV_REMUX_SAMPLE is not set' : false),
  async () => {
    const input = process.env.MOV_REMUX_SAMPLE;
    assert.equal(detectContainer(head(input)), 'mov');
    const { target, stats } = await remux(input);
    assertSameMedia(input, target, true);
    const duration = (file) => ffprobe(file, 'format=duration').format.duration;
    assert.equal(Number(duration(target)).toFixed(3), Number(duration(input)).toFixed(3));
    console.log(`sample: kept=${stats.keptTracks} dropped=${stats.droppedTracks} bytes=${statSync(input).size}`);
  });
