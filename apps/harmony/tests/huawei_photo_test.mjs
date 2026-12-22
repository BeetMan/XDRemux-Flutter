import assert from 'node:assert/strict';
import { mergeHuaweiInspection, convertHuaweiHdr, convertHuaweiPortrait, hasNativeHuaweiStyleGraft, livePhotoStylesCompatible, verifyStillExtraction } from '../entry/src/main/ets/queue/HuaweiPhotoModel.ts';
import { QueueController } from '../entry/src/main/ets/queue/QueueController.ts';
import { serializeQueueSnapshot, decodeQueueSnapshot } from '../entry/src/main/ets/queue/QueuePersistence.ts';

const report = (ready) => JSON.stringify({ schema: 'xdremux-huawei-heic-v1', isHuaweiHdr: true,
  hasHuaweiPortrait: true, huaweiPortrait: { detected: true, safeToTransform: ready } });
const details = mergeHuaweiInspection({ success: true, model: 'Mate 70', applePortrait: true }, report(true));
assert.equal(details.huaweiPortraitReady, true);
assert.equal(mergeHuaweiInspection({ success: true }, report('true')).huaweiPortraitReady, false);
assert.equal(mergeHuaweiInspection({ success: true }, report(false)).huaweiPortraitReady, false);
assert.throws(() => mergeHuaweiInspection({ success: true }, 'null'));
assert.throws(() => mergeHuaweiInspection({ success: true }, '{}'));

for (const [styles, styles3, flags] of [[false, false, 0], [true, false, 1], [false, true, 7], [true, true, 7]]) {
  const calls = [];
  const bridge = {
    remux: async (input, output) => { calls.push(['remux', input, output]); return '{"success":true}'; },
    verify: async (path) => { calls.push(['verify', path]); return true; },
    attach: async (...args) => { calls.push(['attach', ...args]); return '{"status":"attached"}'; }
  };
  const output = await convertHuaweiPortrait(bridge, '/original', '/base', '/styled', 123, styles, styles3);
  assert.equal(output, flags === 0 ? '/base' : '/styled');
  assert.deepEqual(calls.slice(0, 2), [['remux', '/original', '/base'], ['verify', '/base']]);
  if (flags) assert.deepEqual(calls.slice(2), [['attach', '/base', '/styled', 123, flags], ['verify', '/styled']]);
  else assert.equal(calls.length, 2);
}
const hdrCalls = [];
const hdrBridge = {
  copy: async (...paths) => { hdrCalls.push(['copy', ...paths]); },
  extractStill: async (...paths) => {
    hdrCalls.push(['still', ...paths]);
    return '{"success":true,"stillBytes":101}';
  },
  attach: async (...args) => {
    hdrCalls.push(['attach', ...args]);
    return '{"status":"attached","added":["styles-native"]}';
  },
  inspect: async () => ({ success: true, huaweiHdr: true, applePhotographicStyles: true })
};
for (const motion of [false, true]) {
  for (const flags of [0, 1, 7]) {
    hdrCalls.length = 0;
    await convertHuaweiHdr(hdrBridge, '/original', '/stage', motion, 123, flags !== 0, flags === 7);
    assert.deepEqual(hdrCalls[0], [motion ? 'still' : 'copy', '/original', '/stage']);
    assert.deepEqual(hdrCalls.slice(1), flags ? [['attach', '/stage', 123, flags]] : []);
  }
}
assert.equal(hasNativeHuaweiStyleGraft('{"status":"already-complete"}'), true);
await assert.rejects(convertHuaweiHdr({ ...hdrBridge, extractStill: async () => '{"success":false}' },
  '/original', '/stage', true, 1, false, false), /提取失败/);
await assert.rejects(convertHuaweiHdr({ ...hdrBridge, attach: async () => '{"status":"error","message":"graft failed"}' },
  '/original', '/stage', false, 1, true, false), /graft failed/);
for (const bad of [{ huaweiHdr: false }, { applePhotographicStyles: false }, { motionPhoto: true }]) {
  await assert.rejects(convertHuaweiHdr({ ...hdrBridge, inspect: async () => ({ ...await hdrBridge.inspect(), ...bad }) },
    '/original', '/stage', false, 1, true, false), /静帧校验失败/);
}
verifyStillExtraction('{"success":true,"stillBytes":1234}');
assert.throws(() => verifyStillExtraction('{"success":false,"errorMessage":"bad range"}'), /bad range/);
assert.throws(() => verifyStillExtraction('{"success":true,"stillBytes":0}'), /提取失败/);
assert.equal(livePhotoStylesCompatible({ applePhotographicStyles: false, applePhotographicStyles3: false }), true);
assert.equal(livePhotoStylesCompatible({ applePhotographicStyles: true, applePhotographicStyles3: true }), true);
assert.equal(livePhotoStylesCompatible({ applePhotographicStyles: true, applePhotographicStyles3: false }), true);
assert.equal(livePhotoStylesCompatible({}), false);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"attached","added":["styles-native","texture"]}'), true);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"attached","added":["texture","mattes"]}'), true);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"attached","added":["styles"]}'), false);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"attached","added":["styles","texture","mattes"]}'), false);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"attached","added":["texture","maker-note-skipped"]}'), false);
assert.equal(hasNativeHuaweiStyleGraft('{"status":"error","added":["styles-native"]}'), false);
let attached = false;
const badBase = { remux: async () => '{"success":true}', verify: async () => false,
  attach: async () => { attached = true; return '{"status":"attached"}'; } };
await assert.rejects(convertHuaweiPortrait(badBase, '/input', '/base', '/styled', 0, true, true), /校验失败/);
assert.equal(attached, false);
await assert.rejects(convertHuaweiPortrait(badBase, '/input', '/input', '/styled', 0, true, true), /独立输出/);
await assert.rejects(convertHuaweiPortrait({ ...badBase, verify: async () => true,
  attach: async () => '{"status":"error","message":"injection failed"}' },
  '/input', '/base', '/styled', 0, true, true), /injection failed/);
await assert.rejects(convertHuaweiPortrait({ ...badBase, verify: async (p) => p === '/base',
  attach: async () => '{"status":"attached"}' }, '/input', '/base', '/styled', 0, true, true), /附加摄影风格/);

const controller = new QueueController({ captureMode: () => ({}), execute: async () => ({}) });
const item = controller.add({ displayName: 'portrait.heic', sourceUri: '/sandbox/original.heic',
  inputPath: '/sandbox/original.heic', details: { ...details, motionPhoto: true } });
const decoded = decodeQueueSnapshot(serializeQueueSnapshot({ nextId: 20, items: controller.items() }));
assert.equal(decoded.corrupt, false);
assert.equal(decoded.snapshot.items[0].details.huaweiPortraitReady, true);
assert.equal(decoded.snapshot.items[0].details.motionPhoto, true);
assert.equal(decoded.snapshot.items[0].details.applePortrait, true);
controller.updatePhotoDetails(item.id, '/different', { success: true });
assert.equal(controller.get(item.id).details.huaweiPortraitReady, true);
console.log('Huawei capability, portrait pipeline, failure and persistence tests passed');
