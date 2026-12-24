import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';

// Execute the ArkTS worker and bridge with controllable gallery and TaskPool callbacks.
const source = file => readFileSync(new URL('../../main/ets/plugins/Images/' + file + '.ets', import.meta.url), 'utf8')
  .replace(/^import [\s\S]*?;\r?\n/gm, '').replace(/^@Concurrent|^@Sendable|^export /gm, '');
const code = stripTypeScriptTypes(source('LocalImageTask') + source('LocalImagesImpl'));
const create = new Function('nativeBuffer', 'taskpool', 'photoAccessHelper', 'dataSharePredicates',
  'sendableContextManager', 'LocalImageApiOhos', code + '\nreturn new LocalImagesImpl({});');

for (const [stage, expected] of [
  ['queued', []],
  ['query', ['query', 'close']],
  ['asset', ['query', 'asset', 'close']],
  ['thumb', ['query', 'asset', 'thumb', 'close', 'release']],
  ['late', ['free 42']],
  ['encoded', ['cancel']],
]) {
  test('local image cancellation at ' + stage, async () => {
    const events = [], replies = [];
    const step = name => {
      events.push(name);
      if (name === stage) api.cancelRequest(7);
    };
    const photo = {
      get: () => 128,
      async getThumbnail() {
        step('thumb');
        return { release: () => step('release') };
      },
    };
    const gallery = {
      async getAssets() {
        step('query');
        return { close: () => step('close'), async getFirstObject() { step('asset'); return photo; } };
      },
    };
    const taskpool = {
      Priority: { HIGH: 1 },
      Task: class { constructor(fn, ...args) { this.run = () => fn(...args); } },
      cancel: () => step('cancel'),
      async execute(task) {
        if (stage === 'late' || stage === 'queued' || stage === 'encoded') api.cancelRequest(7);
        if (stage === 'late') return { pointer: 42 };
        if (stage === 'encoded') throw new Error('cancelled');
        return task.run();
      },
    };
    const api = create({ free: p => step('free ' + p) }, taskpool,
      { getPhotoAccessHelper: () => gallery, PhotoKeys: {} },
      { DataSharePredicates: class { equalTo() {} } },
      { convertFromContext() {}, convertToUIAbilityContext() {} }, class {});
    await api.requestImage('photo', 7, 128, 128, false, stage === 'encoded', false, {
      success: value => replies.push(value), error: error => replies.push(error),
    });
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(events, expected);
    assert.deepEqual(replies, [new Map()]);
    assert.equal(api.requestMap.size, 0);
  });
}
