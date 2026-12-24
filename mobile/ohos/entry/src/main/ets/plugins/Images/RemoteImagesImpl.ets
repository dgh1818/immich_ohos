import { RemoteImageApiOhos, Result } from './RemoteImages.g';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { taskpool } from '@kit.ArkTS';
import nativeBuffer, { DecodedImage, INITIAL_BUFFER_SIZE, NativeByteBuffer } from '../../utils/native_buffer';
import { URLSessionManager } from '../core/URLSessionManager';

const MAX_REMOTE_IMAGE_REQUESTS = 6;
const JXL_MIME = /^\s*image\/jxl\s*(;|$)/i;
const MAX_PENDING_JXL_BYTES = 64 * 1024 * 1024;

@Concurrent
function decodeInCore(data: ArrayBuffer | number, length: number, width: number, height: number,
  flag: number): DecodedImage | undefined {
  return nativeBuffer.decodeImage(data, length, width, height, flag);
}

interface RemoteRequestState {
  request?: http.HttpRequest;
  resumeFetch?: (ready: boolean) => void;
  cancelFetch?: () => void;
  cancelled: boolean;
  buffer?: NativeByteBuffer;
  cancelStream?: () => void;
  resumeDecode?: (ready: boolean) => void;
  decodeFlag?: number;
  isJxl?: boolean;
}

export class RemoteImagesImpl extends RemoteImageApiOhos {
  private requestMap = new Map<number, RemoteRequestState>();
  private activeRequests = 0;
  private pendingRequests: RemoteRequestState[] = [];
  // NativeCore parallelizes one image internally. Keep waiting inputs out of TaskPool.
  private decoding = false;
  private pendingDecodes: RemoteRequestState[] = [];
  private pendingBytes = 0;
  private ctx?: common.Context;

  private static toNativeBuffer(buffer: ArrayBuffer, label: string): number {
    const length = buffer.byteLength;
    if (length <= 0) {
      throw new Error(`${label} buffer is empty`);
    }

    const pointer = nativeBuffer.allocate(length);
    if (pointer === 0) {
      throw new Error(`${label} native pointer allocation failed`);
    }

    try {
      const copied = nativeBuffer.copy(buffer, pointer, 0, length);
      if (copied !== length) {
        throw new Error(`${label} native copy failed`);
      }
      return pointer;
    } catch (error) {
      try {
        nativeBuffer.free(pointer);
      } catch (_) {}
      throw error as Error;
    }
  }

  constructor(context?: common.Context) {
    super();
    this.ctx = context;
  }

  override async requestImage(
    url: string,
    requestId: number,
    preferEncoded: boolean,
    width: number | undefined,
    height: number | undefined,
    result: Result<Map<string, Object>>
  ) {
    const state: RemoteRequestState = { cancelled: false };
    this.requestMap.set(requestId, state);

    let acquired = false;
    try {
      let image = await this.fetchImage(url, state);
      if (state.isJxl && !state.cancelled) {
        if (this.decoding) {
          // Overflow keeps only the request. Re-fetch once at its turn if still visible.
          let bytes = (image.get('capacity') ?? image.get('length')) as number;
          if (this.pendingBytes + bytes > MAX_PENDING_JXL_BYTES) {
            const pointer = image.get('pointer') as number | undefined;
            if (pointer) {
              nativeBuffer.free(pointer);
            }
            image.clear();
            bytes = 0;
          }
          this.pendingBytes += bytes;
          acquired = await new Promise<boolean>((resolve) => {
            state.resumeDecode = resolve;
            this.pendingDecodes.push(state);
          });
          this.pendingBytes -= bytes;
          if (acquired && !state.cancelled && image.size === 0) {
            state.isJxl = false;
            image = await this.fetchImage(url, state);
          }
        } else {
          this.decoding = true;
          acquired = true;
        }
      }
      // Flutter cannot decode JPEG XL, including when preferEncoded was requested.
      if (state.isJxl && !state.cancelled) {
        const data = image.get('data') as ArrayBuffer | undefined;
        const pointer = image.get('pointer') as number | undefined;
        try {
          state.decodeFlag = RemoteImagesImpl.toNativeBuffer(new ArrayBuffer(1), 'cancel flag');
          const task = new taskpool.Task(decodeInCore, data ?? (pointer as number), image.get('length') as number,
            width ?? 0, height ?? 0, state.decodeFlag);
          if (data) {
            task.setTransferList([data]);
          }
          const decoded = await taskpool.execute(task) as DecodedImage | undefined;
          if (!decoded) {
            throw new Error('Failed to decode image/jxl');
          }
          image.clear();
          image.set('pointer', decoded.pointer);
          image.set('width', decoded.width);
          image.set('height', decoded.height);
          image.set('rowBytes', decoded.width * 4);
        } finally {
          if (pointer) {
            nativeBuffer.free(pointer);
          }
          if (state.decodeFlag) {
            nativeBuffer.free(state.decodeFlag);
            state.decodeFlag = undefined;
          }
        }
      }
      if (state.cancelled) {
        const pointer = image.get('pointer') as number | undefined;
        if (pointer !== undefined && pointer !== 0) {
          try {
            nativeBuffer.free(pointer);
          } catch (_) {}
        }
        return result.success(new Map<string, Object>());
      }
      return result.success(image);
    } catch (e) {
      if (state.cancelled) {
        this.cleanupBuffer(state);
        return result.success(new Map<string, Object>());
      }
      return result.error(e as BusinessError);
    } finally {
      if (acquired) {
        const next = this.pendingDecodes.shift();
        if (next) {
          next.resumeDecode?.(true);
          next.resumeDecode = undefined;
        } else {
          this.decoding = false;
        }
      }
      if (this.requestMap.get(requestId) === state) {
        this.requestMap.delete(requestId);
      }
    }
  }

  private async fetchImage(url: string, state: RemoteRequestState): Promise<Map<string, Object>> {
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      usingCache: false,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      // allow responses larger than default 5MB limit
      maxLimit: 64 * 1024 * 1024,
    };
    if (!await this.acquireRequestSlot(state)) {
      return new Map<string, Object>();
    }
    try {
      if (state.cancelled) {
        return new Map<string, Object>();
      }
      state.request = http.createHttp();
      URLSessionManager.applyToOptions(this.ctx, options, url);
      return this.usesMtlsFetcher()
        ? await this.requestEncodedInStream(url, state, options)
        : await this.requestEncoded(url, state, options);
    } finally {
      // Like Cronet and URLSession, finish the fetch before queueing CPU work.
      state.cancelFetch = undefined;
      this.closeRequest(state);
      this.releaseRequestSlot();
    }
  }

  // destroy() may leave the NetworkKit promise pending. Race only the raw
  // transport, before allocating or transferring any native result pointer.
  private waitForResponse<T>(state: RemoteRequestState, response: Promise<T>): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      state.cancelFetch = () => reject(new Error('Image request cancelled'));
      response.then(resolve, reject);
    });
  }

  private async requestEncoded(
    url: string,
    state: RemoteRequestState,
    options: http.HttpRequestOptions,
  ): Promise<Map<string, Object>> {
    const response = await this.waitForResponse(state, state.request!.request(url, options));
    const responseCode = response.responseCode;
    if (state.cancelled) {
      return new Map<string, Object>();
    }
    URLSessionManager.updateFromResponse(this.ctx, url, response.header as Object | undefined);
    const resultBuffer = response.result as ArrayBuffer;
    if (responseCode < 200 || responseCode > 299) {
      throw new Error(RemoteImagesImpl.formatHttpError(responseCode, resultBuffer));
    }
    if (!resultBuffer || resultBuffer.byteLength <= 0) {
      throw new Error('HTTP result is empty/detached (byteLength == 0)');
    }

    const encoded = new Map<string, Object>();
    state.isJxl = RemoteImagesImpl.isJxl(response.header);
    if (state.isJxl) {
      encoded.set('data', resultBuffer);
    } else {
      encoded.set('pointer', RemoteImagesImpl.toNativeBuffer(resultBuffer, 'encoded remote image'));
    }
    encoded.set('length', resultBuffer.byteLength);
    return encoded;
  }

  // Mirror upstream Android's OkHttpImageFetcher path for mTLS, which reads
  // the response body incrementally instead of using the normal request().
  private async requestEncodedInStream(
    url: string,
    state: RemoteRequestState,
    options: http.HttpRequestOptions,
  ): Promise<Map<string, Object>> {
    let settled = false;

    const streamDone = new Promise<void>((resolve, reject) => {
      const rejectStream = (error: Error) => {
        if (settled) {
          return;
        }
        settled = true;
        this.closeRequest(state);
        reject(error);
      };

      state.request!.on('headersReceive', (headerObj: Object) => {
        if (settled || state.cancelled) {
          return;
        }
        state.isJxl = RemoteImagesImpl.isJxl(headerObj);
        URLSessionManager.updateFromResponse(this.ctx, url, headerObj);
      });

      state.request!.on('dataReceive', (chunk: ArrayBuffer) => {
        if (settled || state.cancelled) {
          return;
        }
        try {
          if (!chunk || chunk.byteLength === 0) {
            return;
          }
          if (!state.buffer) {
            state.buffer = new NativeByteBuffer(Math.max(chunk.byteLength, INITIAL_BUFFER_SIZE));
          }
          state.buffer.append(chunk, 'encoded remote image');
        } catch (e) {
          rejectStream(e as Error);
        }
      });

      state.cancelStream = () => {
        if (settled) {
          return;
        }
        settled = true;
        resolve();
      };
      state.request!.on('dataEnd', state.cancelStream);
    });
    streamDone.catch(() => {});

    let responseCode = 0;
    try {
      responseCode = await this.waitForResponse(state, state.request!.requestInStream(url, options));
    } catch (error) {
      this.cleanupBuffer(state);
      throw error as Error;
    }

    if (responseCode < 200 || responseCode > 299) {
      this.cleanupBuffer(state);
      throw new Error(RemoteImagesImpl.formatHttpError(responseCode));
    }

    try {
      await streamDone;
    } catch (error) {
      this.cleanupBuffer(state);
      throw error as Error;
    }
    if (state.cancelled) {
      this.cleanupBuffer(state);
      return new Map<string, Object>();
    }

    const buffer = state.buffer;
    state.buffer = undefined;
    if (!buffer || buffer.offset <= 0) {
      try {
        buffer?.free();
      } catch (_) {}
      throw new Error('HTTP result is empty/detached (byteLength == 0)');
    }

    const encoded = new Map<string, Object>();
    encoded.set('pointer', buffer.pointer);
    encoded.set('length', buffer.offset);
    if (state.isJxl) {
      encoded.set('capacity', buffer.capacity);
    }
    buffer.pointer = 0;
    buffer.capacity = 0;
    buffer.offset = 0;
    return encoded;
  }

  override cancelRequest(requestId: number) {
    const state = this.requestMap.get(requestId);
    if (!state) {
      return;
    }
    state.cancelled = true;
    if (state.resumeFetch) {
      this.pendingRequests.splice(this.pendingRequests.indexOf(state), 1);
      state.resumeFetch(false);
      state.resumeFetch = undefined;
    }
    state.cancelFetch?.();
    if (state.resumeDecode) {
      this.pendingDecodes.splice(this.pendingDecodes.indexOf(state), 1);
      state.resumeDecode(false);
      state.resumeDecode = undefined;
    }
    if (state.decodeFlag) {
      nativeBuffer.cancelDecode(state.decodeFlag);
    }
    state.cancelStream?.();
    this.closeRequest(state);
    this.cleanupBuffer(state);
    this.requestMap.delete(requestId);
  }

  private closeRequest(state: RemoteRequestState): void {
    const request = state.request;
    state.request = undefined;
    state.cancelStream = undefined;
    try {
      request?.destroy();
    } catch (_) {}
  }

  override clearCache(result: Result<number>) {
    result.success(0);
  }

  private cleanupBuffer(state: RemoteRequestState) {
    const buffer = state.buffer;
    state.buffer = undefined;
    if (!buffer) {
      return;
    }
    try {
      buffer.free();
    } catch (_) {}
  }

  private acquireRequestSlot(state: RemoteRequestState): Promise<boolean> {
    if (this.activeRequests < MAX_REMOTE_IMAGE_REQUESTS) {
      this.activeRequests += 1;
      return Promise.resolve(true);
    }

    return new Promise<boolean>((resolve) => {
      state.resumeFetch = resolve;
      this.pendingRequests.push(state);
    });
  }

  private releaseRequestSlot(): void {
    const next = this.pendingRequests.shift();
    if (next) {
      next.resumeFetch?.(true);
      next.resumeFetch = undefined;
      return;
    }
    this.activeRequests = Math.max(0, this.activeRequests - 1);
  }

  private static isJxl(headers?: Object): boolean {
    if (!headers) {
      return false;
    }
    const record = headers as Record<string, Object>;
    const type = record['content-type'] ?? record['Content-Type'];
    if (typeof type === 'string') {
      return JXL_MIME.test(type);
    }
    return URLSessionManager.extractHeaderValues(headers, 'content-type')
      .some((value: string) => JXL_MIME.test(value));
  }

  private usesMtlsFetcher(): boolean {
    const ctx = this.ctx;
    return ctx !== undefined && URLSessionManager.hasCertificate(ctx);
  }

  private static formatHttpError(statusCode: number, body?: ArrayBuffer): string {
    return `HTTP ${statusCode} ${RemoteImagesImpl.httpReason(statusCode)}${RemoteImagesImpl.httpBodyPreview(body)}`;
  }

  private static httpReason(statusCode: number): string {
    switch (statusCode) {
      case 400:
        return 'Bad Request';
      case 401:
        return 'Unauthorized';
      case 403:
        return 'Forbidden';
      case 404:
        return 'Not Found: image media is missing, not generated yet, or inaccessible';
      case 408:
        return 'Request Timeout';
      case 429:
        return 'Too Many Requests';
      case 500:
        return 'Internal Server Error';
      case 502:
        return 'Bad Gateway';
      case 503:
        return 'Service Unavailable';
      case 504:
        return 'Gateway Timeout';
      default:
        return 'Error';
    }
  }

  private static httpBodyPreview(body?: ArrayBuffer): string {
    if (!body || body.byteLength <= 0) {
      return '';
    }

    const bytes = new Uint8Array(body);
    const maxLength = Math.min(bytes.length, 512);
    let preview = '';
    for (let i = 0; i < maxLength; i++) {
      const byte = bytes[i];
      if (byte === 9 || byte === 10 || byte === 13) {
        preview += ' ';
      } else if (byte >= 32 && byte <= 126) {
        preview += String.fromCharCode(byte);
      } else {
        preview += '.';
      }
    }

    const trimmed = preview.trim();
    if (trimmed.length === 0) {
      return '';
    }
    return `, body=${trimmed}${bytes.length > maxLength ? '...' : ''}`;
  }
}
