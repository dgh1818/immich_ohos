import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { fileIo as fs } from '@kit.CoreFileKit';
// Disabled together with the AVTranscoder fallback at the bottom of this file.
// import { media } from '@kit.MediaKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { CONTAINER_MOV, RemuxFile, RemuxStats, detectContainer, remuxToMp4 } from './MovRemux';

const CHANNEL = 'immich/ohos_video_transcoder';
const CONTAINER_HEADER_BYTES = 256;
const COPY_CHUNK_BYTES = 1024 * 1024;

// The downloaded video as the remux source and the converted file as its sink.
class VideoRemuxFile implements RemuxFile {
  private readonly source: number;
  private readonly target: number;
  private readonly bytes: number;

  constructor(source: number, target: number, bytes: number) {
    this.source = source;
    this.target = target;
    this.bytes = bytes;
  }

  size(): number {
    return this.bytes;
  }

  async read(offset: number, length: number): Promise<Uint8Array> {
    if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(length) || offset < 0 || length < 0 ||
      offset + length > this.bytes) {
      throw new Error(`Read out of bounds: offset=${offset}, length=${length}, size=${this.bytes}`);
    }
    const buffer = new ArrayBuffer(length);
    const read = await fs.read(this.source, buffer, { offset: offset, length: length });
    if (read !== length) {
      throw new Error(`Short read at ${offset}: ${read}/${length}`);
    }
    return new Uint8Array(buffer);
  }

  async append(bytes: Uint8Array): Promise<void> {
    if (bytes.byteLength === 0) return;
    // A view may share a larger buffer; only its own bytes belong in the file.
    const written = await fs.write(this.target, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
    if (written !== bytes.byteLength) {
      throw new Error(`Short write: ${written}/${bytes.byteLength}`);
    }
  }

  async copy(offset: number, length: number): Promise<void> {
    let done = 0;
    while (done < length) {
      const buffer = new ArrayBuffer(Math.min(COPY_CHUNK_BYTES, length - done));
      const read = await fs.read(this.source, buffer, { offset: offset + done, length: buffer.byteLength });
      if (read <= 0) {
        throw new Error(`Short read in copy at ${offset + done}`);
      }
      const written = await fs.write(this.target, read === buffer.byteLength ? buffer : buffer.slice(0, read));
      if (written !== read) {
        throw new Error(`Short write in copy: ${written}/${read}`);
      }
      done += read;
    }
  }
}

export default class OhosVideoTranscoderPlugin implements FlutterPlugin, MethodCallHandler {
  private channel?: MethodChannel;

  getUniqueClassName(): string {
    return 'OhosVideoTranscoderPlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
    this.channel.setMethodCallHandler(this);
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(undefined);
    this.channel = undefined;
  }

  async onMethodCall(call: MethodCall, result: MethodResult): Promise<void> {
    if (call.method !== 'convertToMp4') {
      result.notImplemented();
      return;
    }

    const args = call.args as Map<string, string>;
    const inputPath = args.get('inputPath') ?? '';
    if (!inputPath) {
      result.error('INVALID_ARGS', 'inputPath is required', null);
      return;
    }

    try {
      result.success(await this.convertToMp4(inputPath));
    } catch (e) {
      const message = this.errorMessage('OHOS live photo video conversion failed', inputPath, '', e);
      console.error(message);
      result.error('CONVERT_FAILED', message, null);
    }
  }

  // The gallery accepts a moving photo video by its ".mp4" name alone, so downloads are always
  // named that way. Go by the real container: QuickTime gets a true MP4 header without
  // re-encoding, and a file that is already MP4 is saved as downloaded.
  //
  // Not registered in EntryAbility yet: live photos are saved as downloaded until this has been
  // verified on a device.
  private async convertToMp4(inputPath: string): Promise<string> {
    const container = await this.readContainer(inputPath);
    if (container !== CONTAINER_MOV) {
      console.info(`Live photo video container=${container || 'unknown'}, saving as downloaded: path=${inputPath}`);
      return inputPath;
    }

    const outputPath = this.mp4OutputPath(inputPath);
    try {
      const stats = await this.remux(inputPath, outputPath);
      console.info(`Live photo video remuxed MOV to MP4 without re-encoding: path=${outputPath}, ` +
        `keptTracks=${stats.keptTracks}, droppedTracks=${stats.droppedTracks}`);
      return outputPath;
    } catch (e) {
      this.removeFile(outputPath);
      // The system player reads QuickTime bytes as they are; keep them instead of re-encoding.
      console.error(this.errorMessage('Live photo video remux failed, saving as downloaded', inputPath, outputPath, e));
      return inputPath;
    }
  }

  private async readContainer(path: string): Promise<string> {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const buffer = new ArrayBuffer(Math.min(CONTAINER_HEADER_BYTES, fs.statSync(file.fd).size));
      const read = await fs.read(file.fd, buffer);
      return detectContainer(new Uint8Array(buffer, 0, read));
    } finally {
      fs.closeSync(file);
    }
  }

  private async remux(inputPath: string, outputPath: string): Promise<RemuxStats> {
    const source = fs.openSync(inputPath, fs.OpenMode.READ_ONLY);
    try {
      const target = fs.openSync(outputPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        return await remuxToMp4(new VideoRemuxFile(source.fd, target.fd, fs.statSync(source.fd).size));
      } finally {
        fs.closeSync(target);
      }
    } finally {
      fs.closeSync(source);
    }
  }

  private mp4OutputPath(inputPath: string): string {
    return (/\.mp4$/i.test(inputPath) ? inputPath.slice(0, -4) : inputPath) + '.remux.mp4';
  }

  private removeFile(path: string): void {
    try {
      fs.unlinkSync(path);
    } catch (_) {
      // Nothing to clean up when the file was never created.
    }
  }

  // Disabled: this re-encodes to H.264/AAC and turns HDR into SDR, while the gallery takes the
  // original QuickTime bytes by their ".mp4" name. Keep it as the option for codecs an MP4
  // consumer cannot decode.
  // private async transcodeMovToMp4(inputPath: string, outputPath: string): Promise<string> {
  //   let inputFile: fs.File | undefined = undefined;
  //   let outputFile: fs.File | undefined = undefined;
  //   let avTranscoder: media.AVTranscoder | undefined = undefined;
  //
  //   try {
  //     const stat = fs.statSync(inputPath);
  //     inputFile = fs.openSync(inputPath, fs.OpenMode.READ_ONLY);
  //     outputFile = fs.openSync(outputPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  //     fs.truncateSync(outputFile.fd, 0);
  //
  //     avTranscoder = await media.createAVTranscoder();
  //     avTranscoder.fdSrc = { fd: inputFile.fd, offset: 0, length: stat.size };
  //     avTranscoder.fdDst = outputFile.fd;
  //
  //     const config: media.AVTranscoderConfig = {
  //       fileFormat: media.ContainerFormatType.CFT_MPEG_4,
  //       audioCodec: media.CodecMimeType.AUDIO_AAC,
  //       videoCodec: media.CodecMimeType.VIDEO_AVC,
  //     };
  //
  //     await new Promise<void>((resolve, reject) => {
  //       let settled = false;
  //
  //       const finish = async (error?: Error): Promise<void> => {
  //         if (settled) {
  //           return;
  //         }
  //         settled = true;
  //         try {
  //           avTranscoder?.off('complete');
  //           avTranscoder?.off('error');
  //           avTranscoder?.off('progressUpdate');
  //         } catch (_) {}
  //         try {
  //           await avTranscoder?.release();
  //         } catch (releaseError) {
  //           if (!error) {
  //             error = releaseError as Error;
  //           }
  //         }
  //         avTranscoder = undefined;
  //         if (error) {
  //           reject(error);
  //         } else {
  //           resolve();
  //         }
  //       };
  //
  //       avTranscoder!.on('complete', () => {
  //         finish();
  //       });
  //       avTranscoder!.on('error', (err: BusinessError) => {
  //         finish(new Error(this.errorMessage('OHOS AVTranscoder error event', inputPath, outputPath, err)));
  //       });
  //       avTranscoder!.prepare(config)
  //         .then(() => avTranscoder!.start())
  //         .catch((err: Error) => finish(err));
  //     });
  //
  //     const outputStat = fs.statSync(outputPath);
  //     if (outputStat.size <= 0) {
  //       throw new Error(`OHOS AVTranscoder produced empty output: inputPath=${inputPath}, outputPath=${outputPath}`);
  //     }
  //     console.info(`OHOS AVTranscoder success: inputPath=${inputPath}, outputPath=${outputPath}, outputBytes=${outputStat.size}`);
  //     return outputPath;
  //   } finally {
  //     if (avTranscoder) {
  //       try {
  //         await avTranscoder.release();
  //       } catch (_) {}
  //     }
  //     if (inputFile) {
  //       fs.closeSync(inputFile);
  //     }
  //     if (outputFile) {
  //       fs.closeSync(outputFile);
  //     }
  //   }
  // }

  private errorMessage(prefix: string, inputPath: string, outputPath: string, error: Object): string {
    const businessError = error as BusinessError;
    return `${prefix}: inputPath=${inputPath}, outputPath=${outputPath}, code=${businessError.code ?? ''}, message=${businessError.message ?? error}`;
  }
}
