import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';

// Run the ArkTS request code with off-device NetworkKit, taskpool and N-API stand-ins.
const source = (file) => readFileSync(new URL('../../main/ets/' + file + '.ets', import.meta.url), 'utf8')
  .replace(/^import .*|^export default .*|^@Concurrent/gm, '').replace(/^export /gm, '');
const code = stripTypeScriptTypes(source('utils/native_buffer') + source('plugins/Images/RemoteImagesImpl'));
const create = new Function('nativeBuffer', 'http', 'taskpool', 'URLSessionManager', 'RemoteImageApiOhos',
  code + '\nreturn new RemoteImagesImpl({});');

for (const mode of ['jpeg', 'jxl', 'mtls', 'invalid', 'cancel']) {
  test('remote image ' + mode, async () => {
    const data = new ArrayBuffer(128);
    const header = { 'Content-Type': mode === 'jpeg' ? 'image/jpeg' : 'IMAGE/JXL; charset=binary' };
    const request = {
      on(event, listener) { this[event] = listener; },
      async request() { return { responseCode: 200, header, result: data }; },
      async requestInStream() {
        this.headersReceive(header);
        this.dataReceive(data);
        this.dataEnd();
        return 200;
      },
      destroy() {},
    };
    const copies = [], freed = [], cancelled = [];
    let id = 0;
    const native = {
      allocate: () => ++id,
      copy: (_, __, ___, length) => { copies.push(length); return length; },
      free: p => freed.push(p),
      cancelDecode: p => cancelled.push(p),
      decodeImage(input, length, w, h, flag) {
        assert.deepEqual([length, w, h, flag], [128, 16, 8, id]);
        if (mode === 'mtls') assert.equal(input, 1);
        else assert.equal(input.byteLength, 128);
        if (mode === 'cancel') api.cancelRequest(7);
        if (mode !== 'invalid') return { pointer: 99, width: 16, height: 8 };
      },
    };
    const pool = {
      Task: class {
        constructor(fn, ...args) { this.fn = fn; this.args = args; }
        setTransferList(list) { this.transfer = list; }
      },
      execute({ fn, args, transfer }) { return fn(...structuredClone(args, { transfer })); },
    };
    const api = create(native, {
      createHttp: () => request, RequestMethod: {}, HttpDataType: {},
    }, pool, {
      applyToOptions() {}, updateFromResponse() {}, hasCertificate: () => mode === 'mtls',
      extractHeaderValues: headers => [headers['Content-Type']],
    }, class {});
    const replies = [];
    await api.requestImage('https://example.org/photo', 7, true, 16, 8, {
      success: m => replies.push(Object.fromEntries(m)), error: e => replies.push(e.message),
    });
    assert.deepEqual(replies, [mode === 'jpeg' ? { pointer: 1, length: 128 }
      : mode === 'cancel' ? {} : mode === 'invalid' ? 'Failed to decode image/jxl'
      : { pointer: 99, width: 16, height: 8, rowBytes: 64 }]);
    assert.deepEqual(copies, mode === 'jpeg' ? [128] : mode === 'mtls' ? [128, 1] : [1]);
    assert.equal(data.byteLength, mode === 'jpeg' || mode === 'mtls' ? 128 : 0);
    assert.deepEqual(cancelled, mode === 'cancel' ? [1] : []);
    assert.deepEqual(freed, mode === 'jpeg' ? [] : mode === 'mtls' ? [1, 2] : mode === 'cancel' ? [1, 99] : [1]);
  });
}

for (const mtls of [false, true]) {
  test(`JPEG can finish while six JXL decodes are pending (mTLS=${mtls})`, async () => {
    const downloads = Promise.withResolvers();
    const decodes = Promise.withResolvers();
    const started = [], closed = [], replies = [], cancelled = [];
    let id = 0, queued = 0;
    const api = create({
      allocate: () => ++id, copy: (_, __, ___, length) => length, free() {},
      cancelDecode: flag => cancelled.push(flag),
    }, {
      RequestMethod: {}, HttpDataType: {},
      createHttp: () => ({
        on(event, listener) { this[event] = listener; },
        async request(url) {
          this.url = url;
          started.push(url);
          await downloads.promise;
          return { responseCode: 200, header: { 'content-type': url === 'jpeg' ? 'image/jpeg' : 'image/jxl' },
            result: new ArrayBuffer(128) };
        },
        async requestInStream(url) {
          const response = await this.request(url);
          this.headersReceive(response.header);
          this.dataReceive(response.result);
          this.dataEnd();
          return response.responseCode;
        },
        destroy() { closed.push(this.url); },
      }),
    }, {
      Task: class { setTransferList() {} },
      execute() { queued++; return decodes.promise; },
    }, {
      applyToOptions() {}, updateFromResponse() {}, hasCertificate: () => mtls,
    }, class {});
    const urls = ['a', 'b', 'c', 'd', 'e', 'f', 'jpeg'];
    const pending = urls.map((url, i) => api.requestImage(url, i, false, 16, 8, {
      success: m => replies.push([url, m.get('length')]), error: e => replies.push(e.message),
    }));
    await new Promise(setImmediate);
    assert.deepEqual(started, urls.slice(0, 6));
    downloads.resolve();
    await new Promise(setImmediate);
    assert.equal(queued, 1);
    assert.equal(api.pendingDecodes.length, 5);
    assert.deepEqual(started, urls);
    assert.deepEqual(closed, urls);
    assert.deepEqual(replies, [['jpeg', 128]]);
    api.cancelRequest(3);
    await pending[3];
    assert.deepEqual(replies[1], ['d', undefined]);
    assert.equal(api.pendingDecodes.length, 4);
    assert.equal(api.pendingBytes, 4 * (mtls ? 32768 : 128));
    api.cancelRequest(0);
    assert.equal(cancelled.length, 1);
    decodes.reject(new Error('decode failed'));
    await Promise.all(pending);
    assert.deepEqual(closed, urls);
    assert.equal(replies.length, 7);
    assert.deepEqual(replies[2], ['a', undefined]);
    assert.equal(replies.filter(r => r === 'decode failed').length, 4);
    assert.equal(queued, 5);
    assert.equal(api.pendingBytes, 0);
    assert.equal(api.decoding, false);
    assert.equal(api.activeRequests, 0);
    assert.equal(api.requestMap.size, 0);
  });
}

test('HTTP failure and cancellation hand the slot to the next live request exactly once', async () => {
  const gate = Promise.withResolvers();
  let count = 0;
  const started = [], closed = [], replies = [];
  const api = create({ allocate: () => 1, copy: () => 128 }, {
    RequestMethod: {}, HttpDataType: {},
    createHttp() {
      count++;
      let id;
      return {
        async request(url) {
          id = Number(url);
          started.push(id);
          if (id < 6) await gate.promise;
          if (id === 0) throw new Error('network failed');
          return { responseCode: 200, header: { 'content-type': 'image/jpeg' }, result: new ArrayBuffer(128) };
        },
        destroy() { closed.push(id); },
      };
    },
  }, {}, { applyToOptions() {}, updateFromResponse() {}, hasCertificate: () => false }, class {});
  const pending = Array.from({ length: 8 }, (_, id) => api.requestImage(String(id), id, false, 0, 0, {
    success: m => replies.push([id, m.get('length')]), error: e => replies.push([id, e.message]),
  }));
  await new Promise(setImmediate);
  api.cancelRequest(6);
  assert.equal(api.pendingRequests.length, 1);
  api.cancelRequest(1);
  await new Promise(setImmediate);
  assert.deepEqual(started, [0, 1, 2, 3, 4, 5, 7]);
  assert.equal(count, 7);
  assert.equal(replies.length, 3);
  assert.equal(api.activeRequests, 5);
  gate.resolve();
  await Promise.all(pending);
  assert.deepEqual(started, [0, 1, 2, 3, 4, 5, 7]);
  assert.deepEqual(closed.sort(), [0, 1, 2, 3, 4, 5, 7]);
  assert.equal(replies.length, 8);
  assert.deepEqual(Object.fromEntries(replies), {
    0: 'network failed', 1: undefined, 2: 128, 3: 128, 4: 128, 5: 128, 6: undefined, 7: 128,
  });
  assert.equal(api.activeRequests, 0);
  assert.equal(api.pendingRequests.length, 0);
});

for (const mtls of [false, true]) {
  test(`rapid scroll frees all six slots before late transport callbacks (mTLS=${mtls})`, async () => {
    const gate = Promise.withResolvers();
    const started = [], closed = [], replies = [], freed = [];
    let created = 0, allocated = 0;
    const api = create({
      allocate: () => ++allocated, copy: (_, __, ___, n) => n, free: p => freed.push(p),
    }, {
      RequestMethod: {}, HttpDataType: {},
      createHttp() {
        created++;
        return {
          on(event, cb) { this[event] = cb; },
          async request(url, options) {
            assert.equal(options.usingCache, false);
            this.id = Number(url);
            started.push(this.id);
            if (this.id < 6) await gate.promise;
            return { responseCode: 200, header: { 'content-type': 'image/jpeg' }, result: new ArrayBuffer(128) };
          },
          async requestInStream(url, options) {
            this.dataReceive(new ArrayBuffer(16));
            const response = await this.request(url, options);
            this.headersReceive(response.header);
            this.dataReceive(response.result);
            this.dataEnd();
            return 200;
          },
          destroy() { closed.push(this.id); },
        };
      },
    }, {}, { applyToOptions() {}, updateFromResponse() {}, hasCertificate: () => mtls }, class {});
    const jobs = Array.from({ length: 31 }, (_, id) => api.requestImage(String(id), id, false, 0, 0, {
      success: m => replies.push([id, m.get('length')]), error: e => replies.push(e.message),
    }));
    await new Promise(setImmediate);
    assert.equal(created, 6);
    for (let id = 0; id < 30; id++) api.cancelRequest(id);
    await new Promise(setImmediate);
    assert.deepEqual(started, [0, 1, 2, 3, 4, 5, 30]);
    assert.equal(created, 7);
    assert.equal(replies.length, 31);
    assert.deepEqual(replies.filter(([, length]) => length), [[30, mtls ? 144 : 128]]);
    assert.equal(api.activeRequests, 0);
    assert.equal(api.requestMap.size, 0);
    assert.equal(api.pendingRequests.length, 0);
    gate.resolve();
    await Promise.all(jobs);
    await new Promise(setImmediate);
    assert.equal(replies.length, 31);
    assert.deepEqual(closed, started);
    assert.equal(allocated, mtls ? 7 : 1);
    assert.deepEqual(freed, mtls ? [1, 2, 3, 4, 5, 6] : []);
  });
}

test('JXL overflow only re-fetches a still wanted request, once, without blocking JPEG', async () => {
  const first = Promise.withResolvers();
  const calls = [], replies = [], freed = [];
  let id = 0, runs = 0;
  const api = create({
    allocate: () => ++id, copy: (_, __, ___, n) => n, free: p => freed.push(p),
  }, {
    RequestMethod: {}, HttpDataType: {},
    createHttp: () => ({
      on(event, cb) { this[event] = cb; },
      async requestInStream(url) {
        calls.push(url);
        this.headersReceive({ 'Content-Type': url === 'jpeg' ? 'image/jpeg' : 'image/jxl' });
        this.dataReceive(new ArrayBuffer(128));
        this.dataEnd();
        return 200;
      },
      destroy() {},
    }),
  }, {
    Task: class {},
    execute() { return ++runs === 1 ? first.promise : { pointer: 111, width: 10, height: 10 }; },
  }, {
    applyToOptions() {}, updateFromResponse() {}, hasCertificate: () => true,
  }, class {});
  const start = (url, i) => api.requestImage(url, i, true, 10, 10, {
    success: m => replies.push([url, m.size]), error: e => replies.push(e.message),
  });
  const current = start('a', 1);
  await new Promise(setImmediate);
  api.pendingBytes = 64 * 1024 * 1024 - 512; // smaller than the allocated mTLS receive buffer
  const b = start('b', 2), c = start('c', 3);
  await start('jpeg', 4);
  assert.deepEqual(replies, [['jpeg', 2]]);
  assert.deepEqual(freed, [3, 4]);
  api.cancelRequest(2);
  await b;
  assert.deepEqual(replies[1], ['b', 0]);
  assert.equal(api.activeRequests, 0);
  first.resolve({ pointer: 110, width: 10, height: 10 });
  await Promise.all([current, c]);
  assert.deepEqual(calls, ['a', 'b', 'c', 'jpeg', 'c']);
  assert.deepEqual(replies.slice(2), [['a', 4], ['c', 4]]);
  assert.equal(runs, 2);
  assert.equal(api.pendingBytes, 64 * 1024 * 1024 - 512);
  assert.equal(new Set(freed).size, freed.length);
});
