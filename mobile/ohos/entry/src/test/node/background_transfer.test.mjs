import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';

const source = readFileSync(new URL('../../main/ets/plugins/sync/MessagesImplBase.ets', import.meta.url), 'utf8');
const code = source.slice(source.indexOf('  public override async startBackgroundTransfer'),
  source.indexOf('  public override async getAssetsForAlbum')).replaceAll('override ', '');
const create = new Function('backgroundTaskManager', 'notificationManager', 'BackgroundWorkerLog',
  'deviceInfo', 'wantAgent', 'FlutterError', 'BackupUploadLock', 'fs', stripTypeScriptTypes(`
  class Transfer {
    ctx = { abilityInfo: { name: 'EntryAbility' } };
    isUiContext() { return true; }
    liveNotificationId = -1;
    continuousTaskId = -1;
    lastLiveNotificationUpdatedAt = 0;
    ${code}
  }
  `) + 'return new Transfer();');

function setup() {
  const tasks = [], calls = [], listeners = {}, published = [];
  let id = 0;
  const manager = {
    on(name, fn) { listeners[name] = fn; },
    off(name, fn) { assert.equal(listeners[name], fn); delete listeners[name]; },
    ContinuousTaskCancelReason: { USER_CANCEL: 1, USER_CANCEL_REMOVE_NOTIFICATION: 3 },
    async getAllContinuousTasks() { return tasks; },
    async startBackgroundRunning(ctx, modes) {
      calls.push('start');
      const task = { abilityName: 'EntryAbility', backgroundModes: modes, continuousTaskId: ++id,
        notificationId: 100 + id, suspendState: false, contentType: 8 };
      tasks.push(task);
      return task;
    },
    async stopBackgroundRunning() { calls.push('stop'); tasks.length = 0; },
  };
  const notifications = {
    ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 0, NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 8 },
    SlotType: { LIVE_VIEW: 4, OTHER_TYPES: 0 },
    async publish(request) { published.push(request); },
  };
  const api = create(manager, notifications, { info() {}, error() {}, warn() {} }, { sdkApiVersion: 23 },
    { OperationType: {}, WantAgentFlags: {}, async getWantAgent() { return {}; } }, Error,
    { tryLock() { return {}; } }, { closeSync() {} });
  api.observeTransfer(true);
  const invoke = (name, ...args) => new Promise((success, error) => api[name](...args, { success, error }));
  const start = () => invoke('startBackgroundTransfer');
  const stop = () => invoke('stopBackgroundTransfer');
  return { api, tasks, calls, listeners, start, stop, invoke, published, manager };
}

test('serialize hashing and backup requests, replace stale id on foreground', async () => {
  const { api, tasks, calls, start, stop } = setup();
  assert.deepEqual(await Promise.all([start(), start()]), [101, 101]);
  tasks.length = 0;
  api.resumeTransfer();
  await api.transfers;
  assert.equal(api.liveNotificationId, 102);
  await Promise.all([stop(), start()]);
  assert.deepEqual(calls, ['start', 'start', 'stop', 'start']);
});

test('ignore late events, recover system cancellation but respect user cancellation', async () => {
  const { api, tasks, calls, listeners, start } = setup();
  await start();
  for (const reason of [2, 1]) {
    listeners.continuousTaskCancel({ id: tasks.pop().continuousTaskId, reason });
    api.resumeTransfer();
    await api.transfers;
    listeners.continuousTaskCancel({ id: 1, reason: 1 });
    assert.equal(api.liveNotificationId, reason === 2 ? 102 : -1);
  }
  assert.deepEqual(calls, ['start', 'start']);
  api.observeTransfer(false);
  assert.deepEqual(listeners, {});
});

test('suspension blocks updates, resume uses the system notification id and live slot', async () => {
  const { listeners, start, invoke, published } = setup();
  await start();
  listeners.continuousTaskSuspend({ continuousTaskId: 1, suspendReason: 2 });
  const progress = () => invoke('updateBackgroundTransferProgress', 36, 'Backup', 'a.jpg');
  await progress();
  assert.equal(published.length, 0);
  listeners.continuousTaskActive({ id: 1 });
  await progress();
  assert.equal(published[0].id, 101);
  assert.equal(published[0].content.systemLiveView.typeCode, 8);
  assert.equal(published[0].notificationSlotType, 4);
});
